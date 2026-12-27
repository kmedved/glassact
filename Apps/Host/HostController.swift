import AppKit
import ApplicationServices
import CoreMedia
import CoreVideo
import ImageIO
import IOKit.pwr_mgt
import ScreenCaptureKit
import UniformTypeIdentifiers
import GlassActCore
import GlassActHybridVideo
import GlassActShare
import GlassActTransport
import GlassActWire
import os

/// Transfer box for framework objects (SCContentFilter, SCWindow, AXUIElement…)
/// that are immutable-in-practice but not marked Sendable, so explicit queue
/// hops compile under Swift 6 strict concurrency.
struct UnsafeSendableBox<T>: @unchecked Sendable {
    let value: T
    init(_ value: T) { self.value = value }
}

/// What the Host is doing at one moment (`HostController.liveSnapshot`): read-only, for status reports.
struct HostLiveSnapshot: Equatable, Sendable {
    /// Viewers can connect.
    var listening: Bool
    /// This Host's key ID (64 hex; "" before the identity loads).
    var identityFingerprint: String
    /// Where the identity is kept (`QUICIdentity.loadForApp`'s source).
    var identityStorage: String
    /// A session is live.
    var inSession: Bool
    /// What capture shows (display or window).
    var captureTarget: HostCaptureTarget
    /// The last status line the Host logged.
    var lastStatusLine: String
    var sessionsSinceLaunch: Int
    var approvedViewerCount: Int
}

/// Wires capture (`ScreenCapture`) → HostEngine → QUICServer, plus the §7
/// recorder flag.
///
/// Concurrency (§8): queue-confined, not actor-isolated. State is confined to
/// the main thread or `encodeQueue` as documented per property; hops are explicit `DispatchQueue.async`. `@unchecked Sendable`
/// so those hops (and SCK/Network callbacks) compile under Swift 6 strict
/// concurrency without introducing actors into the pixel path.
final class HostController: NSObject, SCContentSharingPickerObserver,
                            @unchecked Sendable {
    static let controlPort: UInt16 = 4433

    /// Pinned full-screen video is simply how the host works.
    /// GLASSACT_TILE_ONLY=1 is a debug-only escape hatch for A/B measuring
    /// against the tile path — not a user-facing mode: no encoder factory,
    /// so no video caps are offered and the session is tiles only.
    static var videoEnabled: Bool {
        ProcessInfo.processInfo.environment["GLASSACT_TILE_ONLY"] == nil
    }

    /// The Host's AV1 encoder (§4.6): Glass Act's own (`HybridRegionEncoder`), on macOS 27 with
    /// an Apple-silicon GPU; elsewhere HEVC only. To switch back to libaom's (`AOMRegionEncoder`,
    /// kept in the package), make this `.libaom`.
    static let av1Encoder: HostVideoEncoders.AV1 = .glassAct

    /// Any thread: the app's status sink. Every line also becomes `liveSnapshot.lastStatusLine`.
    var onStatus: (String) -> Void {
        get {
            let sink = statusSink, last = lastStatus
            return { text in
                last.withLock { $0 = text }
                sink(text)
            }
        }
        set { statusSink = newValue }
    }
    private var statusSink: (String) -> Void = { _ in }
    private let lastStatus = OSAllocatedUnfairLock(initialState: "")

    /// What the menu bar shows: a summary of the session, not the log.
    enum Phase: Equatable {
        case starting, needsScreenRecording, listening, viewerConnected, stopped
    }
    /// Main thread; fires on change only.
    var onPhase: (Phase) -> Void = { _ in }
    /// Main thread.
    private(set) var phase: Phase = .starting {
        didSet { if phase != oldValue { onPhase(phase) } }
    }
    /// Main thread: a permission this session needs is missing (input
    /// without Accessibility, capture revoked) — the app shows setup.
    var onPermissionProblem: () -> Void = {}
    /// Main thread: when the current viewer's transport came up.
    private(set) var viewerConnectedAt: Date?
    private(set) var fingerprint = ""
    /// Where the identity came from (`QUICIdentity.loadForApp`'s source), once loaded.
    private(set) var identityStorage = ""
    /// Main thread: sessions that went live since launch.
    private(set) var sessionsSinceLaunch = 0
    /// Main thread: capture is running. It runs only while something needs frames — a
    /// viewer's session, or a trace being recorded — not merely because the Host is.
    private(set) var isRunning = false {
        didSet { if isRunning != oldValue { captureEpoch &+= 1 } }
    }
    /// Main thread: bumped as capture starts and stops (darko-display, DESIGN §15): a
    /// capture exclusion confirms only against the capture that was running when it began.
    private var captureEpoch = 0
    /// Main thread: viewers can connect. The listener runs from launch (once the identity
    /// and Screen Recording are there) until the Host quits; quitting is how the person
    /// at the Mac stops sharing.
    private(set) var isListening = false
    private(set) var isRecording = false

    /// The engines' queue (also `HostControls.encodeQueue`).
    let encodeQueue = DispatchQueue(label: "glassact.host.encode", qos: .userInteractive)
    /// The Viewer's input goes past `encodeQueue`'s encode ticks, on a queue of its own (on by default;
    /// `GLASSACT_HOST_INPUT_FASTPATH=0` keeps it on `encodeQueue`, to measure against).
    private static let inputFastPath = ProcessInfo.processInfo.environment["GLASSACT_HOST_INPUT_FASTPATH"] != "0"
    /// Which control reads may, and the injector's queue (`HostInputRouter.perform`): that input queue,
    /// or `encodeQueue` with the fast path off. `encodeQueue` waits on it, never it on `encodeQueue`.
    private let inputRouter: HostInputRouter
    private let slot = LatestFrameSlot()
    /// Main thread. Capture and its recovery (§4.1); frames land in `slot`
    /// and are drained on `encodeQueue`.
    private lazy var capture: ScreenCapture<ScreenCaptureKitBackend> = {
        let backend = ScreenCaptureKitBackend(onStatus: { [weak self] in self?.onStatus($0) })
        let capture = ScreenCapture(backend: backend, frames: slot, onFrame: { [weak self] in
            self?.encodeQueue.async { [weak self] in self?.drain() }
        })
        capture.onStatus = { [weak self] in self?.onStatus($0) }
        capture.onEvent = { [weak self] in self?.captureEvent($0) }
        capture.target = { [weak self] in
            guard let self else { return .display(CGMainDisplayID()) }
            return self.singleWindowID != 0 ? .window(self.singleWindowID)
                : .display(self.virtualDisplay?.displayID ?? self.physicalDisplay)
        }
        // A recovered stream leaves them out from its first frame (darko-display, DESIGN §15).
        capture.excludedWindows = { [weak self] in self?.captureExcludedWindowIDs ?? [] }
        return capture
    }()
    private var identity: SecIdentity?
    /// The identity's private key, for `HostControls.signWithHostKey` (any thread).
    private let hostKey = OSAllocatedUnfairLock<UnsafeSendableBox<SecKey>?>(initialState: nil)
    // Session lifecycle (main-thread): the server, the active transport, and
    // its tick timer are created, replaced, and torn down only on main;
    // transport callbacks hop here and are identity-checked, so a late
    // callback from a superseded transport can't touch the live session.
    private var server: QUICServer?
    private var transport: QUICTransport?
    private var tickTimer: DispatchSourceTimer?
    private var engine: HostEngine? { // encodeQueue-confined
        willSet { if newValue !== engine { inputRouter.close() } }
    }
    /// encodeQueue-confined mirror of the transport the engine talks to (for
    /// in-session engine rebuilds, which run on encodeQueue).
    private var sessionTransport: QUICTransport?
    /// encodeQueue: a session whose engine waits for capture's first frame (capture starts
    /// when the viewer connects, and the engine is made at the size it delivers), whether
    /// that session's transport is up already (its HELLO goes as the engine is made), and
    /// since when it waits.
    private var engineAwaitsFrame: QUICTransport?
    private var engineStartPending = false
    private var engineAwaitedSinceUS: UInt64 = 0
    /// encodeQueue: capture has started and not been stopped since. A stopped stream can
    /// still deliver a frame or two; without this they'd set `frameWidth`, and the next
    /// session's engine could be made at a size its own capture doesn't deliver.
    private var acceptsFrames = false
    /// Main thread: stopping capture after a session ended (`scheduleCaptureStop`).
    private var pendingCaptureStop: DispatchWorkItem?
    /// Main thread: the display the person chose to share (Choose Display…), used when the
    /// next session starts capture; nil: the main display.
    private var preferredFilter: SCContentFilter?
    /// Main thread: the session now ending was ended here (Disconnect Viewer, or the
    /// system's own screen-sharing control): someone is at the Mac, so no lock after it.
    private var endedHere = false
    private var pixelScale: CGFloat = 1 { didSet { noteInputMapping() } }
    private var contentOrigin: CGPoint = .zero { didSet { noteInputMapping() } }
    /// main-thread: the physical display a full-display capture shows, set
    /// when capture starts on it (0: not known yet). Geometry follows this
    /// display, not whichever one is main: someone at the Mac can make
    /// another display main mid-share.
    private var sharedDisplayID: CGDirectDisplayID = 0
    /// The viewer's last "Scale" request, to re-fit the capture when the
    /// display changes shape under it (main-thread).
    private var lastScaleRequest: (widthPoints: Int, heightPoints: Int, scale: Int)?
    private var displayReconcilePending = false
    /// Main thread: this viewer asked for display updates. A later pick supersedes a pending switch.
    private var viewerWantsDisplayList = false
    private var displaySwitchRequest: UInt64 = 0
    /// encodeQueue: the answer to the last pick and a fresh list, sent once the rebuilt
    /// session runs (sent before its re-HELLO is answered, the new engine would drop them).
    private var pendingDisplaySelected: WireDisplaySelection?
    private var pendingDisplayListAfterSwitch = false
    // RESIZE support (§3.5): the viewer picks a
    // geometry policy — "Client Resolution" switches the HOST DISPLAY
    // (personal/unattended hosts), "Scale" downsamples the capture.
    private var lastFilter: SCContentFilter? {
        didSet { // HostExtensionPoint.swift
            noteCaptureTargetChanged()
            if lastFilter !== oldValue { noteCaptureFilterChanged() }
        }
    }
    // Capture exclusion (darko-display, DESIGN §15; main thread). Windows a full-display capture
    // leaves out (`setCaptureExcludedWindows`), and the display filter last built against them
    // (`displayFilter`) with whether it leaves every one out (one not listed yet can't be). A
    // display filter from anywhere else — the system picker's, one saved before a window pick
    // or a virtual display, a recovered stream's — is rebuilt with them (`reconcileCaptureExclusion`).
    private var captureExcludedWindowIDs: Set<CGWindowID> = []
    private weak var exclusionFilter: SCContentFilter?
    private var exclusionComplete = true
    /// Bumped by every reconcile: one still enumerating when another begins abandons its
    /// result, and the newer one answers every waiter.
    private var exclusionGeneration = 0
    private var exclusionWaiters: [@MainActor (Bool) -> Void] = []
    private var exclusionReconcilePending = false
    /// Main thread: bumped by every `restartCapture`, so one waiting on a listing to rebuild its
    /// display filter against the excluded windows gives way to any newer one.
    private var restartRequests = 0
    /// Main thread (`HostControls.onCaptureExclusionLost`).
    var onCaptureExclusionLost: (@MainActor () -> Void)?
    /// Main thread (`HostControls.onRemoteInputWhileLocked`).
    var onRemoteInputWhileLocked: (@MainActor () -> Void)?
    /// The injector's queue: an `onRemoteInputWhileLocked` hop to main is queued.
    private var lockedInputNotePending = false
    /// The session half of each `HostExtension` (HostExtensionPoint.swift).
    /// Set once on main at launch, before listening; read-only after (the
    /// encode queue reads it too).
    var sessionExtensions: [any HostSessionExtension] = []
    /// Main thread, set before listening.
    var macCommand: HostCommandHandler?
    /// Main thread: a `captureTargetChanged` is queued.
    private var captureTargetNotePending = false
    /// Main thread: the extensions were told `sessionBegan` (at the
    /// transport's `.ready`) and not yet `sessionEnded`.
    private var extensionSessionBegan = false
    /// encodeQueue: the session's `sessionBegan` went out, so each engine made
    /// from here on is configured as it's made (one made earlier is configured
    /// at the `.ready` hop, before its start).
    private var extensionsConfigureEngines = false
    /// Main thread: `setCaptureScale`'s full size, and the capture it made.
    private var extensionScaled: (full: (width: Int, height: Int, pointScale: CGFloat), width: Int, height: Int)?
    private var captureWidth = 0 { didSet { noteInputMapping() } }
    private var captureHeight = 0 { didSet { noteInputMapping() } }
    /// Main thread. The rate capture runs at, at its current size, while the viewer watches.
    private var configuredCaptureFPS: Int { CaptureRate.framesPerSecond(width: captureWidth) }
    private var originalDisplayMode: CGDisplayMode?
    /// The mode (points) the host switched the display to for a viewer, if
    /// any — checked before a HELLO claims the geometry is final.
    private var appliedDisplaySize: (width: Int, height: Int)?
    /// The mode behind `appliedDisplaySize`, for re-applying it (main-thread).
    private var appliedDisplayMode: CGDisplayMode?
    /// Re-applies of the viewer's mode after macOS moved the display off it
    /// (main-thread), rate-limited so the host never fights the system in a loop.
    private var displayReapplies: [Date] = []
    private var displayReapplyPending = false
    private var geometrySettled = false // one handshake geometry cycle per arm
    private var captureModified = false // display switched OR capture downscaled — restore on disconnect
    /// The Viewer's input into this Mac (`HostInputInjector`, DESIGN §15 "Input injection"): the keys
    /// and buttons this session pressed and hasn't released, the trackpad gesture its phased scrolls
    /// left open, and every post. In `inputRouter.perform` only.
    private lazy var inputInjector = HostInputInjector(retryQueue: inputRouter.injectionQueue, poster: self)
    /// The source of every key event the Host posts: a private one, with its
    /// own key-state table, as macOS Screen Sharing's agent posts from. The
    /// events are what a nil source gives (the keyboard type included), but
    /// the Host's keys don't mix into the session's combined state.
    private let keySource = CGEventSource(stateID: .privateState)
    // The injector's queue (its posts): one-time warnings.
    private var warnedNoAccessibility = false
    private var loggedFirstInject = false // one-time "input works" log line
    // Single-window mode (main-thread). The viewer drives the pick: it asks
    // for the list (windowSelect 0), the host enumerates via SCShareableContent
    // (needs Screen Recording), the viewer picks (windowSelect id), and the host
    // swaps its capture filter to that one window — the pinned-video path is
    // unchanged. `savedDisplayFilter` restores full-display on endSession.
    private var enumeratedWindows: [SCWindow] = []
    private var savedDisplayFilter: SCContentFilter?
    private var singleWindowID: UInt32 = 0 { didSet { noteInputMapping() } } // 0 = full display
    // The shared window's AX element + its original frame, snapshotted at pick
    // BEFORE any resize, so we drive it reliably and restore it on disconnect
    // (like the display-resolution restore). Frame-matching a stale
    // SCWindow.frame after resizes would misfire, hence the cached element.
    private var sharedAXWindow: AXUIElement?
    private var originalWindowFrame: CGRect?
    /// An extension resized or moved the shared window (`sharedWindowGeometryChanged`: per-window
    /// Aa) and puts it back itself: the Host doesn't restore `originalWindowFrame` over it, nor
    /// snapshot the extension's frame as the original, until the next pick (main thread).
    private var sharedWindowFrameOwnedByExtension = false
    /// How long an Accessibility call to the shared window's app may block the main thread: a
    /// hung app answers nothing, and the default timeout is 6 s.
    static let windowAXTimeoutSeconds: Float = 0.5
    // Clipboard sync
    private var clipboardTimer: Timer?
    private var lastClipboardHash = 0
    private var clipboardChangeCount = -1
    private var pendingDisplayRestore: DispatchWorkItem? // main-thread
    /// main-thread: the viewer asked for a virtual display at its size
    /// (geoMode 4); the physical displays mirror it while it exists.
    private var virtualDisplay: VirtualDisplay?
    /// main-thread: the physical display's capture filter, for teardown.
    private var physicalFilter: SCContentFilter?
    /// Lock-on-disconnect timer (main thread), and whether a viewer transport
    /// is up right now.
    private var pendingLock: DispatchWorkItem?
    private var viewerSessionLive = false
    /// Keeps this Mac's Wi-Fi radio out of power save while a session is live, by
    /// 28-byte datagrams to the router every 10 ms (`GatewayKeepAwake`).
    /// One for the app's life (touched from main, capture and engine
    /// queues; thread-safe); each session turns it on and off.
    private let keepAwake = GatewayKeepAwake()
    /// main-thread: the current session's VIEWER_BYE reason, if it said one.
    private var viewerBye: UInt8?
    /// main-thread: the screen was locked when the current run of viewer
    /// sessions began. Lock When Viewer Leaves only puts back a lock that
    /// was there: a Mac someone left unlocked stays unlocked. A reconnect
    /// within the lock grace keeps the first session's answer (the remote
    /// user has unlocked it since).
    private var lockedWhenViewerArrived = false
    // Auto-scale (airplane story, main-thread): sustained severe link
    // pressure halves the capture; once the link shows room for the full
    // capture again it comes back (`ScaleRecovery`), and native also
    // restores on disconnect (via the captureModified restore path) or stop.
    private var autoScaledDown = false
    /// The capture the rung halved, to come back to (main thread).
    private var autoScaleFull: (width: Int, height: Int, pointScale: CGFloat)?
    /// How long a halved capture waits before it may come back; doubles each
    /// time the rung comes down again after a recovery (main thread).
    private var autoScaleRecoverHoldS: UInt64 = 60
    private var autoScaleRecovered = false
    /// encodeQueue copy of the above, for engines built in-session at the
    /// halved size: (full pixel count, hold µs), nil at full size.
    private var autoScaleRecovery: (pixels: Int, holdUS: UInt64)?
    private var recordingArmed = false // encodeQueue-confined
    // Video telemetry snapshot (encodeQueue-confined): transition lines fire
    // the moment a region forms or dissolves; rates ride the 2 s heartbeat.
    private var telePrevStats = HostStats()
    /// The injector's drops at the last status line (encodeQueue).
    private var telePrevInjectorDrops = HostInputInjector.Drops()
    /// The shared picture as the next input should land on it (`noteInputMapping`), for the
    /// injector's queue.
    private let inputMapping = OSAllocatedUnfairLock(initialState: HostInputInjector.Mapping(
        originX: 0, originY: 0, width: 0, height: 0, singleWindow: false, fallbackScale: 1))
    /// Main thread: while `restartCapture(..., inSession: true)` updates geometry, defer publishing
    /// `inputMapping` until `reconfigureEngineInSession` closes `inputRouter` on `encodeQueue`.
    private var deferInputMapping = false
    /// The immediate input-drop line's rate limit (any queue: the injector's, `encodeQueue`).
    private let inputDropLimiter = OSAllocatedUnfairLock(initialState: InputDropLineLimiter())
    /// The QUIC path's cumulative loss/send counts at the last telemetry line.
    private var telePrevPath: QUICPathStats?
    private var telePrevUS: UInt64 = 0
    /// `supersededFrames` at the last telemetry line: ScreenCaptureKit frames the latest slot
    /// replaced before the encode queue took them (real capture drops, not the engine's
    /// send-busy skips).
    private var telePrevSuperseded = 0
    /// The engine `telePrevStats` came from: a new session's engine starts
    /// its counters at 0, and diffing against the old one's would print
    /// negative rates (`bw -5675 Kbps · tiles -16974`).
    private var telePrevEngine: ObjectIdentifier?
    /// Where the screen changes (SCK dirty rects), per status interval —
    /// names what keeps an "idle" session sending. encodeQueue only.
    private var changeHotspots = ChangeHotspots()
    private var recorder: ScapRawWriter?
    private var recordName = ""
    /// encodeQueue only: the raw file `recorder` writes.
    private var recordRaw: URL?
    /// Compresses finished captures, off the capture's way.
    private let traceQueue = DispatchQueue(label: "glassact.host.traces", qos: .utility)
    private var frameCount = 0 // encodeQueue-confined
    // Static-screen drain (encodeQueue-confined): SCK stops delivering frames
    // the moment the host screen goes quiet, but governor-deferred tiles,
    // post-dissolve repaints, and open batches only make progress on encode
    // ticks — without them the viewer would sit on a mixed-generation
    // mosaic until the screen next changes. Keep the last frame and
    // self-tick from it while work remains.
    private var lastFrame: (buffer: CMSampleBuffer, generation: UInt64)?
    /// When `lastFrame` was captured: what a drain of it stamps, so glass-to-glass reads its real age.
    private var lastFrameCaptureUS: UInt64 = 0
    private var lastCaptureUS: UInt64 = 0
    private var lastSyntheticTickUS: UInt64 = 0
    private var lastEncodeTickUS: UInt64 = 0
    /// The engine's last encode tick left work a later one can do from the same frame: it came before
    /// HELLO_OK, was skipped whole (INV-4: both batches open), or held tiles back (the governor's
    /// budget, a batch's cap). Not `lastTickQualifiedTiles` alone, which a tick that sent everything
    /// leaves above 0 too: every batch's ACK would then re-scan the whole frame for nothing.
    private var tickLeftWork = false
    /// `wakeDrain`'s drain is on its way.
    private var drainWakePending = false
    /// encodeQueue: when the control read being handled arrived.
    private var currentControlArrivedUS: UInt64 = 0
    /// Input timing for the status line, since the last one (the injector's queue notes, encodeQueue reads).
    private let inputTiming = OSAllocatedUnfairLock(initialState: InputTiming())
    // Cursor as metadata (encodeQueue-confined except where noted)
    private var lastCursorX = Int.min
    private var lastCursorY = Int.min
    private var lastCursorVisible = false
    private var lastPointerMoveUS: UInt64 = 0
    /// A UI tree read is running (encode queue).
    private var uiTreeBusy = false
    private var cursorModeChosen = false // this engine's session has its pointer: metadata, or in the pixels
    private var cursorImageTimer: Timer? // main-thread
    private var lastCursorImageHash = 0 // main-thread
    private var lastCursorImageSend = Date.distantPast // main-thread
    private var framesWithRects = 0 // encodeQueue-confined
    private var supersededFrames = 0 // encodeQueue-confined: slot drops whose rects were merged
    private var viewerConnectedUS: UInt64 = 0 // encodeQueue-confined: this connection's start
    private var frameWidth = 0 // encodeQueue: size of the latest captured frame
    private var frameHeight = 0
    private var frameGeneration: UInt64 = 0
    // Fast cold connect (DESIGN §4.10). encodeQueue unless noted. A cold session invites the
    // viewer's EARLY_GEOMETRY, holds its first engine (its HELLO) for it (`earlyGate`), keeps
    // the control bytes that come ahead of that engine (`earlyInbox`), and starts capture at the
    // hinted geometry, so its one HELLO is final.
    private var fastSession = false
    private var earlyInbox: EarlyControlInbox?
    private var earlyGate = EarlyGeometryGate(enabled: false)
    /// The latest frame the gate held back, and when it came: it makes the engine once the gate
    /// opens on a still screen (no frame after it).
    private var heldFrame: (buffer: CMSampleBuffer, generation: UInt64)?
    private var heldFrameUS: UInt64 = 0
    private var heldFrameCaptureUS: UInt64 = 0
    /// The next HELLO answers the viewer's hint (`WireCaps.earlyGeometry`), until the session runs.
    private var helloAnswersEarlyGeometry = false
    /// Where this session's connect time went.
    private var coldStages = ColdConnectStages(startUS: 0)
    /// Viewer keys known to send EARLY_GEOMETRY (their invitation waits up to 350 ms,
    /// `FastColdConnect.hintWaitUS`), loaded at the first invitation; each session's handshake
    /// updates it from its HELLO_OK.
    private var earlyGeometryPeers: EarlyGeometryPeers?
    /// Main thread: a hint that came before capture started, for `start`.
    private var pendingEarlyGeometry: EarlyGeometryHint?

    override init() {
        inputRouter = HostInputRouter(engineQueue: encodeQueue, inputQueue: Self.inputFastPath
            ? DispatchQueue(label: "glassact.host.input", qos: .userInteractive) : nil)
        super.init()
    }

    // MARK: - Identity (self-signed, made on first run; §13)

    func loadIdentity() throws {
        let (loaded, source) = try QUICIdentity.loadForApp(directory: Self.dataDirectory, name: "identity",
                                                           commonName: "glassact-host")
        identity = loaded
        var key: SecKey?
        if SecIdentityCopyPrivateKey(loaded, &key) == errSecSuccess, let key {
            let box = UnsafeSendableBox(key)
            hostKey.withLock { $0 = box }
        }
        fingerprint = try QUICIdentity.fingerprint(of: loaded)
        identityStorage = source.description
        print("glassact-host key: \(QUICIdentity.keyString(fingerprint))")
        onStatus("identity: \(source.description)")
        onStatus("ready (port \(Self.controlPort))")
    }

    /// ~/Library/Application Support/Glass Act (see AppPaths).
    static var dataDirectory: URL { AppPaths.dataDirectory }

    // MARK: - Viewer authorization (mutual TLS)

    /// Viewer certificate fingerprints the user approved. The listener
    /// requires a client certificate and admits only these — an unapproved
    /// viewer is refused during the TLS handshake, before it sees a pixel or
    /// can inject input.
    let authorizedViewers = AuthorizedViewers(
        url: HostController.dataDirectory.appendingPathComponent(IdentityFiles.approvedViewers))
    /// What agents may do here, and the record of what they did.
    let agentAccess = AgentAccess()
    let agentAudit = AgentAudit(directory: HostController.dataDirectory)
    /// Main: the approved-viewers list changed (its window follows).
    var onApprovalsChanged: (() -> Void)?
    /// Main: extensions' approval observers (`HostControls.addApprovalsObserver`).
    private var approvalsObservers: [@MainActor () -> Void] = []
    /// Main: extensions' agent observers (`HostControls.addAgentAccessObserver`).
    private var agentAccessObservers: [@MainActor () -> Void] = []

    private func approvalsChanged() {
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            self.onApprovalsChanged?()
            let observers = self.approvalsObservers
            MainActor.assumeIsolated { for observer in observers { observer() } }
        }
    }
    private var approvalsPending: Set<String> = [] // main-thread
    private var deniedThisRun: Set<String> = []   // main-thread
    /// One prompt at a time, quiet after a denial (§13). Main thread.
    private var promptGate = ApprovalPromptGate()

    /// Listener queue (TLS verify block): must answer immediately. Unknown
    /// keys are refused now. Under "Ask Me" (and always for agents, unless
    /// new viewers are closed) the user is asked, and approval takes effect
    /// on the viewer's automatic redial. Under "Sign In" a viewer is refused
    /// without a dialog: it signs in with this Mac's account instead (§13).
    private func authorize(peer: QUICTransport.PeerCertificate) -> Bool {
        if authorizedViewers.admits(peer.fingerprint, asAgent: peer.isAgent) { return true }
        let policy = newViewerPolicy
        if policy == .ask || (peer.isAgent && policy != .closed) {
            DispatchQueue.main.async { [weak self] in self?.requestApproval(peer) }
        }
        return false
    }

    /// Listener queue (TLS verify block). A nearby link's path (`attachLocalPath`:
    /// peer-to-peer Wi-Fi while the pairing window is open, or USB) under the local
    /// policy, but an unknown key gets the approval prompt whenever new viewers
    /// aren't closed, under "Sign In" too (darko-display, §13): the sign-in exchange
    /// is a dial of the Host's address, which a viewer can't make over a peer-to-peer
    /// or USB link, so "Sign In" alone would leave it no way in. Answers at once
    /// (refused now; approval takes effect on the redial), as `authorize` does.
    private func authorizeLocalPath(peer: QUICTransport.PeerCertificate, path: PacketPathInfo) -> Bool {
        guard path.kind == .peerToPeer || path.kind == .usb else { return authorize(peer: peer) }
        if authorizedViewers.admits(peer.fingerprint, asAgent: peer.isAgent) { return true }
        if newViewerPolicy != .closed {
            DispatchQueue.main.async { [weak self] in self?.requestApproval(peer) }
        }
        return false
    }

    /// Listener queue (TLS verify block). Remote paths (ICE; public source
    /// addresses, DESIGN §13): approved viewer keys only, whatever
    /// `newViewerPolicy` says. Never prompts and never offers sign-in, so a
    /// stranger on the internet can neither raise a dialog nor try a
    /// password. Agents are refused remotely.
    private func authorizeRemote(peer: QUICTransport.PeerCertificate) -> Bool {
        !peer.isAgent && authorizedViewers.admits(peer.fingerprint, asAgent: false)
    }

    // MARK: - New viewers: sign in with this Mac's account

    static let newViewerPolicyKey = "glassact.host.newViewers"

    /// Any thread. What happens to a viewer key this Mac hasn't approved.
    var newViewerPolicy: NewViewerPolicy {
        get {
            UserDefaults.standard.string(forKey: Self.newViewerPolicyKey)
                .flatMap(NewViewerPolicy.init(rawValue:)) ?? .signIn
        }
        set {
            UserDefaults.standard.set(newValue.rawValue, forKey: Self.newViewerPolicyKey)
            onStatus("new viewers: \(newValue.rawValue)")
        }
    }

    /// Wrong passwords since launch, for the menu (main thread).
    private(set) var failedSignIns = 0
    private(set) var lastFailedSignInAddress = ""

    private lazy var signInGate = SignInGate(
        verifier: LocalAccountVerifier(),
        policy: { [weak self] in self?.newViewerPolicy ?? .closed },
        isApproved: { [weak self] fingerprint in self?.authorizedViewers.admits(fingerprint, asAgent: false) ?? false },
        approve: { [weak self] approval in self?.approveSignedIn(approval) ?? false },
        onEvent: { [weak self] event in
            DispatchQueue.main.async { self?.signInEvent(event) }
        })

    /// The sign-in gate's queue. The key that signed in becomes an approved
    /// viewer with full control, like Allow in the dialog.
    private func approveSignedIn(_ approval: SignInGate.Approval) -> Bool {
        do {
            try authorizedViewers.add(approval.fingerprint, viewOnly: false, kind: .viewer)
            authorizedViewers.noteDevice(approval.fingerprint, device: approval.device)
            approvalsChanged()
            return true
        } catch {
            onStatus("couldn't save a signed-in viewer: \(error.localizedDescription)")
            return false
        }
    }

    /// Main thread.
    private func signInEvent(_ event: SignInGate.Event) {
        switch event {
        case let .signedIn(approval):
            let who = approval.device.isEmpty ? "A new viewer" : "“\(approval.device)”"
            onStatus("viewer \(QUICIdentity.abbreviatedKeyString(approval.fingerprint)) signed in from \(approval.address)")
            HostNotifications.post(title: "New viewer signed in",
                                   body: "\(who) can now connect to this Mac. Forget it in Approved Viewers if that wasn’t you.")
        case let .wrongPassword(address):
            failedSignIns += 1
            lastFailedSignInAddress = address
            onStatus("wrong password from \(address) (\(failedSignIns) since launch)")
        case let .throttled(seconds):
            onStatus("viewer sign-in paused for \(seconds / 60 + 1) min after repeated wrong passwords")
            HostNotifications.post(title: "Viewer sign-in paused",
                                   body: "Someone entered the wrong password \(SignInThrottle.maxFailuresPerWindow) times. "
                                       + "Sign-in resumes in \(seconds / 60 + 1) minutes.")
        }
    }


    /// Main thread.
    private func requestApproval(_ peer: QUICTransport.PeerCertificate) {
        let fingerprint = peer.fingerprint
        guard isListening, !approvalsPending.contains(fingerprint),
              !deniedThisRun.contains(fingerprint),
              !authorizedViewers.admits(fingerprint, asAgent: peer.isAgent) else { return }
        // A prompt is up, or one was just denied: this key is refused like
        // any other for now, and its dialer's next retry asks again.
        guard promptGate.begin(now: ProcessInfo.processInfo.systemUptime) else { return }
        approvalsPending.insert(fingerprint)
        defer { approvalsPending.remove(fingerprint) }
        let code = QUICIdentity.verificationCode(hostFingerprint: self.fingerprint,
                                                 viewerFingerprint: fingerprint)
        let who = peer.isAgent ? "agent" : "viewer"
        onStatus("\(who) \(QUICIdentity.abbreviatedKeyString(fingerprint)) is asking to connect (code \(code))")
        let decision = MainActor.assumeIsolated {
            ApprovalAlert.run(code: code, viewerFingerprint: fingerprint, isAgent: peer.isAgent)
        }
        promptGate.end(allowed: decision != .deny, now: ProcessInfo.processInfo.systemUptime)
        guard decision != .deny else {
            deniedThisRun.insert(fingerprint)
            onStatus("\(who) \(QUICIdentity.abbreviatedKeyString(fingerprint)) denied")
            if peer.isAgent { agentAudit.log("approval denied for agent key \(QUICIdentity.abbreviatedKeyString(fingerprint))") }
            return
        }
        do {
            try authorizedViewers.add(fingerprint, viewOnly: decision == .viewOnly,
                                      kind: peer.isAgent ? .agent : .viewer)
            onStatus("\(who) \(QUICIdentity.abbreviatedKeyString(fingerprint)) approved\(decision == .viewOnly ? " (view only)" : "") "
                     + "— connecting on its next retry")
            if peer.isAgent {
                agentAudit.log("approved agent key \(QUICIdentity.abbreviatedKeyString(fingerprint)) for \(decision == .viewOnly ? "viewing only" : "control")")
            }
            approvalsChanged()
        } catch {
            onStatus("couldn't save the approval: \(error.localizedDescription)")
        }
    }

    /// The key of the viewer connected right now, if any (main thread).
    var connectedViewerFingerprint: String? {
        viewerSessionLive ? transport?.peerCertificate?.fingerprint : nil
    }

    /// Main thread. Revokes one approval; if that key is connected now, its
    /// session ends (it would otherwise keep going until it next redials).
    func forgetViewer(_ fingerprint: String) {
        let entry = authorizedViewers.all.first { $0.fingerprint == fingerprint }
        do {
            guard try authorizedViewers.remove(fingerprint) else { return }
        } catch {
            onStatus("couldn't forget that viewer: \(error.localizedDescription)")
            return
        }
        deniedThisRun.remove(fingerprint)
        let what = entry?.kind == .agent ? "agent" : "viewer"
        if entry?.kind == .agent { agentAudit.log("forgot agent key \(QUICIdentity.abbreviatedKeyString(fingerprint))") }
        if connectedViewerFingerprint == fingerprint, transport != nil {
            disconnectViewer(status: "forgetting the connected \(what)")
            onStatus("\(what) \(QUICIdentity.abbreviatedKeyString(fingerprint)) forgotten and disconnected")
        } else {
            onStatus("\(what) \(QUICIdentity.abbreviatedKeyString(fingerprint)) forgotten")
        }
        approvalsChanged()
    }

    /// Main thread. The user's own name for an approved key ("" = default).
    func renameViewer(_ fingerprint: String, to name: String) {
        do {
            try authorizedViewers.rename(fingerprint, to: name)
        } catch {
            onStatus("couldn't rename: \(error.localizedDescription)")
        }
        approvalsChanged()
    }

    /// Main thread. Switch an approved key between control and view only;
    /// a connected one changes at once (an agent hears AGENT_SCOPE). Made
    /// view only mid-press, it lets go of what it holds here: from now on
    /// its key-ups and mouse-ups are refused like the rest of its input, so a
    /// key or drag held at that moment would otherwise stay down.
    func setViewerViewOnly(_ fingerprint: String, _ viewOnly: Bool) {
        do {
            try authorizedViewers.setViewOnly(fingerprint, viewOnly)
        } catch {
            onStatus("couldn't change access: \(error.localizedDescription)")
            return
        }
        agentAudit.log("key \(QUICIdentity.abbreviatedKeyString(fingerprint)) set to \(viewOnly ? "view only" : "control") at this Mac")
        if connectedViewerFingerprint == fingerprint {
            agentAccess.setViewOnly(viewOnly) // refuses its input from here on
            if viewOnly {
                viewerWantsDisplayList = false
                displaySwitchRequest &+= 1
                encodeQueue.async { [weak self] in self?.releaseHeldInput(because: "the viewer was made view only") }
            }
        }
        approvalsChanged()
    }

    /// Main thread. Another process changed the approvals file (darko-display's command line): this Host takes
    /// the file's list as it is now (`AuthorizedViewers.reloadFromDisk`, under the file's lock). A connected or
    /// handshaking viewer whose key is gone is disconnected; a connected key switched to or from view only
    /// changes at once, as `setViewerViewOnly` does. Removed keys may be asked about again. Observers always
    /// hear it (`approvalsChanged`), so the relay publishes the new allowlist even when nothing was connected.
    ///
    /// Not `forgetViewer`: the file no longer holds the key, so its `remove` finds nothing and returns before
    /// the disconnect. Nor `disconnectViewer`: nobody is at the Mac, so the lock after a session stays, and the
    /// transport closes now, before the command line hears it applied (`disconnectRevokedViewer`).
    ///
    /// Throws when the file is there but can't be read: nothing changed, and the caller must not confirm it.
    @MainActor @discardableResult
    func reconcileExternalApprovalsChange() throws -> (removed: [String], disconnectedSessions: Int) {
        let peer = transport?.peerCertificate
        let removed = try authorizedViewers.reloadFromDisk().removed.sorted()
        for key in removed { deniedThisRun.remove(key) }
        var disconnected = 0
        if let peer {
            let short = QUICIdentity.abbreviatedKeyString(peer.fingerprint)
            let what = peer.isAgent ? "agent" : "viewer"
            // The file's flag against the session's live one, not against this list before the reload: a
            // `noteSeen` or `noteDevice` meanwhile may already have taken the new flag into the list.
            let viewOnly = authorizedViewers.isViewOnly(peer.fingerprint)
            if !authorizedViewers.admits(peer.fingerprint, asAgent: peer.isAgent) {
                if peer.isAgent { agentAudit.log("agent key \(short) revoked outside the Host") }
                disconnectRevokedViewer(status: "the connected \(what)'s approval was revoked")
                onStatus("\(what) \(short) revoked and disconnected")
                disconnected = 1
            } else if connectedViewerFingerprint != nil, agentAccess.snapshot.viewOnly != viewOnly {
                agentAudit.log("key \(short) set to \(viewOnly ? "view only" : "control") outside the Host")
                agentAccess.setViewOnly(viewOnly)
                if viewOnly {
                    viewerWantsDisplayList = false
                    displaySwitchRequest &+= 1
                    encodeQueue.async { [weak self] in self?.releaseHeldInput(because: "the viewer was made view only") }
                }
            }
        }
        if !removed.isEmpty { onStatus("approvals changed outside the Host: \(removed.count) removed") }
        approvalsChanged()
        return (removed, disconnected)
    }

    /// Main thread. Revokes every approval and drops the current session.
    func forgetApprovedViewers() {
        do {
            try authorizedViewers.removeAll()
        } catch {
            onStatus("couldn't clear approvals: \(error.localizedDescription)")
            return
        }
        deniedThisRun.removeAll()
        if transport != nil { disconnectViewer(status: "forgetting the connected viewer") }
        onStatus("approved viewers forgotten")
        approvalsChanged()
    }

    // MARK: - Capture lifecycle

    /// Viewer logs sent over the session (Session › Send Logs to Host).
    private let logInbox = ViewerLogInbox(directory: AppPaths.logsDirectory.appendingPathComponent("from-viewer"))

    private var displayWatchRegistered = false
    /// Guards `sessionOffScreen` and `screenLock`, which are mutated on main
    /// and read on `encodeQueue` (`makeEngine`, window/UI-tree/window-control
    /// handlers).
    private let lockStateLock = NSLock()
    /// This login session is off the screen (fast user switching: another
    /// user, or the login window for one, has it). Capture can't see the
    /// screen meanwhile, so the viewer is told why its picture froze
    /// (HOST_NOTICE). Guarded by `lockStateLock`; mutated on main.
    private var sessionOffScreen = false
    /// Live macOS screen-lock state (distributed notifications backed up by
    /// `CGSessionCopyCurrentDictionary`). Guarded by `lockStateLock`; mutated
    /// on main.
    private var screenLock = ScreenLockState(systemLocked: HostController.screenIsLocked)
    /// Main thread: short re-poll after `com.apple.screenIsUnlocked` if
    /// `CGSessionCopyCurrentDictionary` briefly still reports locked.
    private var unlockRecheckWork: DispatchWorkItem?

    /// Any thread: true whenever either our live lock tracker or
    /// `CGSessionCopyCurrentDictionary` reports the screen locked.
    private var isScreenLockedNow: Bool {
        lockStateLock.withLock { screenLock.isLocked } || Self.screenIsLocked
    }

    /// Any thread: `sessionOffScreen` > `screenLocked` > `none`.
    private func effectiveHostNotice(locked: Bool? = nil) -> UInt8 {
        let (offScreen, trackedLocked) = lockStateLock.withLock { (sessionOffScreen, screenLock.isLocked) }
        return HostNotice.effective(sessionOffScreen: offScreen,
                                    screenLocked: locked ?? (trackedLocked || Self.screenIsLocked))
    }

    /// The physical display the Host shares: the one capture started on,
    /// or the main display before that (main-thread).
    private var physicalDisplay: CGDirectDisplayID {
        sharedDisplayID != 0 && CGDisplayIsOnline(sharedDisplayID) != 0 ? sharedDisplayID : CGMainDisplayID()
    }

    /// Log every display mode change with its new size — the host's own
    /// switches log just before theirs, so an unannounced one is external
    /// (e.g. macOS putting the display back to native between reconnects).
    private func watchDisplayReconfiguration() {
        guard !displayWatchRegistered else { return }
        displayWatchRegistered = true
        refreshScreenLockState()
        CGDisplayRegisterReconfigurationCallback({ display, flags, info in
            guard let info, !flags.contains(.beginConfigurationFlag) else { return }
            let controller = Unmanaged<HostController>.fromOpaque(info).takeUnretainedValue()
            DispatchQueue.main.async { controller.displayReconfigured(display, flags: flags) }
        }, Unmanaged.passUnretained(self).toOpaque())
        // Waking from display sleep isn't always a reconfiguration.
        NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.screensDidWakeNotification, object: nil, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.refreshScreenLockState()
                self?.capture.displayMayBeBack()
            }
        }
        for (name, offScreen) in [(NSWorkspace.sessionDidResignActiveNotification, true),
                                  (NSWorkspace.sessionDidBecomeActiveNotification, false)] {
            NSWorkspace.shared.notificationCenter.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated { self?.sessionOffScreenChanged(offScreen) }
            }
        }
        let distributed = DistributedNotificationCenter.default()
        for (name, locked) in [(NSNotification.Name("com.apple.screenIsLocked"), true),
                               (NSNotification.Name("com.apple.screenIsUnlocked"), false)] {
            distributed.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated { self?.screenLockNotification(locked: locked) }
            }
        }
    }

    /// Main thread. Fast user switching took this session off the screen, or
    /// gave it back.
    private func sessionOffScreenChanged(_ offScreen: Bool) {
        let changed = lockStateLock.withLock { () -> Bool in
            guard offScreen != sessionOffScreen else { return false }
            sessionOffScreen = offScreen
            return true
        }
        guard changed else { return }
        onStatus(offScreen ? "this session went off the screen (another user) — telling the viewer"
                           : "this session is back on the screen")
        if !offScreen {
            refreshScreenLockState()
            capture.displayMayBeBack()
        }
        let code = effectiveHostNotice()
        encodeQueue.async { [weak self] in self?.engine?.setHostNotice(code) }
    }

    /// Main thread. `com.apple.screenIsLocked` / `com.apple.screenIsUnlocked`.
    private func screenLockNotification(locked: Bool) {
        let systemLocked = Self.screenIsLocked
        if locked {
            unlockRecheckWork?.cancel()
            unlockRecheckWork = nil
            let changed = lockStateLock.withLock {
                screenLock.noteLockNotification(systemLocked: systemLocked, nowUS: MonotonicClock.nowUS)
            }
            if changed { handleScreenLockChanged(locked: true) }
        } else {
            let result = lockStateLock.withLock {
                screenLock.noteUnlockNotification(systemLocked: systemLocked)
            }
            if result.changed {
                unlockRecheckWork?.cancel()
                unlockRecheckWork = nil
                handleScreenLockChanged(locked: false)
            } else if result.needsRecheck {
                scheduleUnlockRecheck(remaining: 20)
            }
        }
    }

    /// Main thread: briefly re-poll `Self.screenIsLocked` after
    /// `com.apple.screenIsUnlocked` until WindowServer clears
    /// `CGSSessionScreenIsLocked`, so `HOST_NOTICE(none)` doesn't race a
    /// follow-up `WINDOW_SELECT(0)` that still sees locked.
    private func scheduleUnlockRecheck(remaining: Int) {
        unlockRecheckWork?.cancel()
        unlockRecheckWork = nil
        guard remaining > 0 else { return }
        let work = DispatchWorkItem { [weak self] in
            guard let self else { return }
            self.unlockRecheckWork = nil
            self.refreshScreenLockState()
            if self.lockStateLock.withLock({ self.screenLock.isLocked }) {
                self.scheduleUnlockRecheck(remaining: remaining - 1)
            }
        }
        unlockRecheckWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.1, execute: work)
    }

    /// Main thread: reconcile `screenLock` against `CGSessionCopyCurrentDictionary`.
    private func refreshScreenLockState() {
        let systemLocked = Self.screenIsLocked
        let nowUS = MonotonicClock.nowUS
        let (changed, nowLocked) = lockStateLock.withLock { () -> (Bool, Bool) in
            let changed = screenLock.sync(systemLocked: systemLocked, nowUS: nowUS)
            return (changed, screenLock.isLocked)
        }
        guard changed else { return }
        if !nowLocked {
            unlockRecheckWork?.cancel()
            unlockRecheckWork = nil
        }
        handleScreenLockChanged(locked: nowLocked)
    }

    /// Main thread. The screen locked or unlocked: tell the viewer, drop any
    /// cached window list and revert single-window capture on lock, and sync
    /// the pasteboard counter on unlock.
    private func handleScreenLockChanged(locked: Bool) {
        onStatus(locked ? "screen locked" : "screen unlocked")
        let notice = effectiveHostNotice(locked: locked)
        encodeQueue.async { [weak self] in self?.engine?.setHostNotice(notice) }
        if locked {
            enumeratedWindows.removeAll()
            if singleWindowID != 0 {
                revertToDisplay(reason: "screen locked while sharing a single window — reverting to full display")
            }
        } else {
            clipboardChangeCount = NSPasteboard.general.changeCount
        }
    }

    /// Main thread. One display's reconfiguration finished.
    private func displayReconfigured(_ display: CGDirectDisplayID, flags: CGDisplayChangeSummaryFlags) {
        capture.displayMayBeBack()
        if flags.contains(.unMirrorFlag) || flags.contains(.mirrorFlag) {
            // A virtual display's mirroring can be undone by the system.
            reapplyViewerModeIfReverted()
        }
        if flags.contains(.setModeFlag), display == physicalDisplay {
            let b = CGDisplayBounds(display)
            onStatus("display mode changed → \(Int(b.width))×\(Int(b.height)) pt")
            if let d = sharedDisplayPixelSize() {
                encodeQueue.async { [weak self] in self?.engine?.setHostDisplaySize(width: d.width, height: d.height) }
            }
            reapplyViewerModeIfReverted()
        }
        // One reconcile per burst: a rearrangement reports every display,
        // and a mode switch reports itself and each display it moves.
        guard !displayReconcilePending else { return }
        displayReconcilePending = true
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { [weak self] in
            guard let self else { return }
            self.displayReconcilePending = false
            self.reconcileSharedDisplay()
            if self.viewerWantsDisplayList, let transport = self.transport {
                self.onStatus("displays changed — sending the viewer a fresh list")
                self.sendDisplayList(for: transport)
            }
        }
    }

    /// Main thread. Brings a full-display capture back in line with its
    /// display after a change the Host didn't make: someone at the Mac
    /// picks another resolution, rearranges displays or makes another one
    /// main. Left alone, input and the cursor map through the old origin
    /// and size, so clicks land in the wrong place. The Host's own switches
    /// rebuild the capture as they make them, so by the time this runs
    /// those already match and nothing happens. Client Resolution is
    /// `reapplyViewerModeIfReverted`'s, and a virtual display is the
    /// Host's own.
    private func reconcileSharedDisplay() {
        guard isRunning, singleWindowID == 0, virtualDisplay == nil, capture.isCapturing,
              pendingDisplayRestore == nil else { return }
        let display = physicalDisplay
        let bounds = CGDisplayBounds(display)
        guard bounds.width > 0 else { return }
        if bounds.origin != contentOrigin {
            contentOrigin = bounds.origin
            onStatus("shared display moved to \(Int(bounds.minX)),\(Int(bounds.minY)) — input follows it")
        }
        guard appliedDisplayMode == nil else { return }
        if captureModified {
            // Scale: re-fit the downscaled capture to the display's new shape.
            guard let request = lastScaleRequest else { return }
            let size = CaptureGeometry.scaledSize(of: bounds.size, toFit: request,
                                                  maxPixelsPerPoint: Self.pixelsPerPoint(display))
            let clamped = CaptureGeometry.clamp(size.w, size.h)
            guard clamped.w != captureWidth || clamped.h != captureHeight else { return }
            onStatus("display changed to \(Int(bounds.width))×\(Int(bounds.height)) — capture re-fit to \(size.w)×\(size.h) px")
            restartCapture(pixelWidth: size.w, pixelHeight: size.h, pointScale: CGFloat(size.w) / bounds.width,
                           origin: bounds.origin, inSession: true)
        } else {
            guard let mode = CGDisplayCopyDisplayMode(display) else { return }
            let clamped = CaptureGeometry.clamp(mode.pixelWidth, mode.pixelHeight)
            guard clamped.w != captureWidth || clamped.h != captureHeight else { return }
            onStatus("display changed to \(Int(bounds.width))×\(Int(bounds.height)) — capture follows "
                     + "(\(mode.pixelWidth)×\(mode.pixelHeight) px)")
            restartCapture(pixelWidth: mode.pixelWidth, pixelHeight: mode.pixelHeight,
                           pointScale: CGFloat(mode.pixelWidth) / bounds.width,
                           origin: bounds.origin, inSession: true)
        }
    }

    /// Main thread. macOS can move the display off the viewer's Client
    /// Resolution mid-session (e.g. back to native 60 ms after a switch made
    /// on a connect right after display wake). Left alone, the viewer gets
    /// the whole native desktop scaled down for the session (the HELLO-time
    /// check only runs on a reconnect). Put it back after a short
    /// settle (0.15 s: every frame in the wrong mode is a full-screen change
    /// on a link still warming up); at most 3 times a minute, so a system
    /// that insists wins.
    private func reapplyViewerModeIfReverted() {
        if let vd = virtualDisplay {
            // Virtual display: what can be lost is the mirroring, or its 2×
            // mode (macOS picks the same-pixel 1× variant after a wake).
            guard vd.isOnline, !vd.isMirrored || !vd.isInMode, !displayReapplyPending else { return }
            displayReapplyPending = true
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.15) { [weak self] in
                guard let self else { return }
                self.displayReapplyPending = false
                guard self.virtualDisplay === vd, vd.isOnline, !vd.isMirrored || !vd.isInMode else { return }
                let cutoff = Date().addingTimeInterval(-60)
                self.displayReapplies.removeAll { $0 < cutoff }
                guard self.displayReapplies.count < 3 else { return }
                self.displayReapplies.append(Date())
                if !vd.isInMode {
                    vd.selectMode()
                    self.onStatus("virtual display left \(vd.widthPoints)×\(vd.heightPoints) @\(vd.scale)x — restored")
                }
                if !vd.isMirrored {
                    self.onStatus(vd.mirror(true) ? "mirroring to the virtual display was lost — restored"
                                                  : "mirroring to the virtual display was lost — re-mirror refused")
                }
            }
            return
        }
        guard let applied = appliedDisplaySize, appliedDisplayMode != nil, !displayReapplyPending else { return }
        let now = CGDisplayBounds(physicalDisplay).size
        guard Int(now.width) != applied.width || Int(now.height) != applied.height else { return }
        displayReapplyPending = true
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.15) { [weak self] in
            guard let self else { return }
            self.displayReapplyPending = false
            guard let applied = self.appliedDisplaySize, let mode = self.appliedDisplayMode else { return }
            let display = self.physicalDisplay
            let now = CGDisplayBounds(display).size
            guard Int(now.width) != applied.width || Int(now.height) != applied.height else { return }
            let cutoff = Date().addingTimeInterval(-60)
            self.displayReapplies.removeAll { $0 < cutoff }
            guard self.displayReapplies.count < 3 else {
                self.onStatus("display left \(applied.width)×\(applied.height) again — leaving it at "
                              + "\(Int(now.width))×\(Int(now.height)) (3 re-applies this minute)")
                return
            }
            self.displayReapplies.append(Date())
            let ok = self.setDisplayMode(mode, on: display)
            let after = CGDisplayBounds(display).size
            self.onStatus(ok && Int(after.width) == applied.width
                          ? "display reverted to \(Int(now.width))×\(Int(now.height)) — re-applied \(applied.width)×\(applied.height) for the viewer"
                          : "display reverted to \(Int(now.width))×\(Int(now.height)) — re-applying \(applied.width)×\(applied.height) refused")
        }
    }

    /// Main thread. Let viewers connect, from now until the Host quits: the listener
    /// runs, and the screen isn't captured until a viewer connects (`beginCapture`).
    /// Needs the identity, and Screen Recording: a viewer let into a Host that can't
    /// capture would see nothing.
    func startListening() {
        watchDisplayReconfiguration()
        guard !isListening, identity != nil else { return }
        // Preflight, not request: asking is the setup window's job (one
        // place, with context), not a bare system alert at launch.
        guard CGPreflightScreenCaptureAccess() else {
            onStatus("needs Screen Recording — grant Glass Act in System Settings › Privacy, then reopen")
            phase = .needsScreenRecording
            onPermissionProblem()
            return
        }
        isListening = true
        // (Glass Act's AV1 encoder compiles its kernels once; before they have, regions use HEVC)
        if Self.videoEnabled {
            HostVideoEncoders.prepare(Self.av1Encoder) { [weak self] ready in
                DispatchQueue.main.async {
                    self?.onStatus(ready ? "AV1: Glass Act's encoder ready"
                                   : "AV1: Glass Act's encoder didn't start (its kernels didn't compile) — video is HEVC only")
                }
            }
        }
        phase = .starting
        ensureServer()
    }

    /// Main thread: something needs frames — a viewer's session (from the moment its
    /// transport is adopted), or a trace being recorded.
    private var captureWanted: Bool { transport != nil || isRecording }

    /// Main thread. Capture the display to share: the one chosen with Choose Display…,
    /// else the main display, with no picker step. Single-window mode ignores this (the
    /// viewer's pick swaps the filter to a single window).
    private func beginCapture() {
        pendingCaptureStop?.cancel()
        pendingCaptureStop = nil
        guard !isRunning, identity != nil else { return }
        guard CGPreflightScreenCaptureAccess() else {
            onStatus("can't capture: Screen Recording is off")
            phase = .needsScreenRecording
            onPermissionProblem()
            return
        }
        if let preferredFilter {
            start(filter: preferredFilter)
            return
        }
        Task {
            do {
                let content = try await SCShareableContent.excludingDesktopWindows(
                    false, onScreenWindowsOnly: false)
                guard let display = CaptureTarget.pick(content.displays, wanted: CGMainDisplayID(), id: \.displayID) else {
                    // Asleep (or locked), or not listed yet: nothing to capture.
                    // Wake it and try again while the viewer (or the recording)
                    // waits. Never another display in its place (`pick`).
                    self.retryDefaultDisplay(after: 2, reason: "no display available to capture")
                    return
                }
                let displayID = display.displayID
                let listed = UnsafeSendableBox((display, content))
                DispatchQueue.main.async {
                    guard self.captureWanted else { return } // the viewer left meanwhile
                    self.start(filter: self.displayFilter(listed.value.0, content: listed.value.1), displayID: displayID)
                }
            } catch {
                self.retryDefaultDisplay(after: 5, reason: "display enumeration failed: \(error.localizedDescription)")
            }
        }
    }

    private var defaultDisplayRetries = 0

    /// Any thread. Declare user activity (wakes a sleeping display — the
    /// same as a key press) and retry `beginCapture` until it runs, while
    /// something still wants frames.
    private func retryDefaultDisplay(after seconds: Double, reason: String) {
        DispatchQueue.main.async { [weak self] in
            guard let self, !self.isRunning, self.captureWanted else { return }
            self.defaultDisplayRetries += 1
            if self.defaultDisplayRetries == 1 || self.defaultDisplayRetries % 30 == 0 {
                self.onStatus("\(reason) — waking the display, retrying (attempt \(self.defaultDisplayRetries))")
            }
            var activity: IOPMAssertionID = 0
            IOPMAssertionDeclareUserActivity("Glass Act host starting" as CFString, kIOPMUserActiveLocal, &activity)
            DispatchQueue.main.asyncAfter(deadline: .now() + seconds) { [weak self] in
                guard let self, !self.isRunning, self.captureWanted else { return }
                self.beginCapture()
            }
        }
    }

    /// Choose the display the next session shares (not while one runs).
    func presentPicker() {
        guard !isRunning, identity != nil else { return }
        // Accessory (menu-bar) apps are never active; without this the system
        // picker panel can appear behind other windows. (Menu action: main.)
        MainActor.assumeIsolated { NSApp.activate() }
        let picker = SCContentSharingPicker.shared
        var configuration = SCContentSharingPickerConfiguration()
        configuration.allowedPickerModes = [.singleDisplay]
        picker.configuration = configuration
        picker.add(self)
        picker.isActive = true
        picker.present(using: .display)
        onStatus("choose the display to share in the picker…")
    }

    // SCContentSharingPickerObserver (callbacks arrive off-main)

    func contentSharingPicker(_ picker: SCContentSharingPicker, didUpdateWith filter: SCContentFilter, for stream: SCStream?) {
        guard stream == nil else { return } // no live re-picking of a running stream
        let boxed = UnsafeSendableBox(filter)
        DispatchQueue.main.async { [self] in
            let picker = SCContentSharingPicker.shared
            picker.isActive = false
            picker.remove(self)
            preferredFilter = boxed.value
            onStatus("display chosen — shared when a viewer connects")
            if captureWanted && !isRunning { start(filter: boxed.value) }
        }
    }

    func contentSharingPicker(_ picker: SCContentSharingPicker, didCancelFor stream: SCStream?) {
        DispatchQueue.main.async { [self] in
            if !isRunning {
                let picker = SCContentSharingPicker.shared
                picker.isActive = false
                picker.remove(self)
                onStatus("picker cancelled")
            }
        }
    }

    func contentSharingPickerStartDidFailWithError(_ error: Error) {
        DispatchQueue.main.async { [self] in
            onStatus("picker failed: \(error.localizedDescription)")
        }
    }

    /// `displayID`: the display `filter` shows, when the caller knows it
    /// (the picker's filter doesn't say; it's found from the filter's rect).
    private func start(filter: SCContentFilter, displayID: CGDirectDisplayID? = nil) {
        guard !isRunning, identity != nil else { return }
        isRunning = true
        let scale = CGFloat(filter.pointPixelScale)
        var size = CaptureGeometry.clamp(Int(filter.contentRect.width * scale),
                                         Int(filter.contentRect.height * scale))
        pixelScale = scale * size.factor
        let shared = displayID ?? Self.display(containing: filter.contentRect)
        // The viewer's geometry came before capture did: switch the display first if
        // it asks that, and start capture once, at that geometry (the first engine waits for it).
        if let hint = pendingEarlyGeometry {
            pendingEarlyGeometry = nil
            if let planned = earlyCaptureSize(for: hint, display: shared != 0 ? shared : CGMainDisplayID()) {
                size = CaptureGeometry.clamp(planned.w, planned.h)
                pixelScale = planned.pointScale * size.factor
            }
            let (w, h) = (size.w, size.h)
            encodeQueue.async { [weak self] in self?.earlyGate.applied(width: w, height: h, nowUS: MonotonicClock.nowUS) }
        }
        captureWidth = size.w
        captureHeight = size.h
        encodeQueue.async { [weak self] in self?.acceptsFrames = true } // ahead of its frames' drains
        sharedDisplayID = shared
        contentOrigin = shared != 0 ? CGDisplayBounds(shared).origin : filter.contentRect.origin
        lastFilter = filter
        let startedUS = MonotonicClock.nowUS
        encodeQueue.async { [weak self] in self?.coldStages.note(\.captureStartUS, atUS: startedUS) }
        // For a session, without the pointer until its HELLO_OK says who draws it (`publishCursorState`):
        // a frame ahead of that would burn one in under the viewer's own. A trace keeps it.
        capture.start(filter: filter, settings: CaptureSettings(width: size.w, height: size.h,
                                                                framesPerSecond: configuredCaptureFPS,
                                                                showsCursor: transport == nil))
    }

    /// Main thread. What capture reports (`ScreenCapture.Event`).
    private func captureEvent(_ event: ScreenCapture<ScreenCaptureKitBackend>.Event) {
        switch event {
        case .started:
            break
        case let .startFailed(reason):
            isRunning = false
            if !CGPreflightScreenCaptureAccess() { phase = .needsScreenRecording }
            onStatus("capture failed: \(reason)")
            // A session can't go on without frames.
            if transport != nil { disconnectViewer(status: "capture failed — ending the session") }
        case .stoppedFromMenuBar:
            // The system's own control: the person at the Mac stopped the share.
            disconnectViewer(status: "sharing stopped from the menu bar — viewer disconnected")
            if isRecording { toggleRecording() }
            stopCaptureIfIdle(force: true)
        case .screenRecordingRevoked:
            phase = .needsScreenRecording
            onPermissionProblem()
        case let .recovered(_, filter, displayID):
            lastFilter = filter
            if virtualDisplay == nil, let displayID {
                // The shared display may have gone (unplugged): follow the
                // one capture fell back to.
                sharedDisplayID = displayID
                contentOrigin = CGDisplayBounds(displayID).origin
            }
            reconcileSharedDisplay()
        case .sharedWindowClosed:
            endSessionForClosedWindow()
        }
    }

    /// The display's current mode, pixels per point (2 for a Retina mode).
    private static func pixelsPerPoint(_ display: CGDirectDisplayID) -> CGFloat {
        guard let mode = CGDisplayCopyDisplayMode(display), mode.width > 0 else { return 2 }
        return CGFloat(mode.pixelWidth) / CGFloat(mode.width)
    }

    /// The display under the middle of `rect` (global points), or 0.
    private static func display(containing rect: CGRect) -> CGDirectDisplayID {
        var display: CGDirectDisplayID = 0
        var count: UInt32 = 0
        guard CGGetDisplaysWithPoint(CGPoint(x: rect.midX, y: rect.midY), 1, &display, &count) == .success,
              count > 0 else { return 0 }
        return display
    }

    /// Main thread. The shared window closed, or its app quit: end the
    /// session. Falling back to the whole display would suddenly show the
    /// viewer the entire desktop.
    private func endSessionForClosedWindow() {
        guard isRunning, singleWindowID != 0 else { return }
        let closing = transport
        onStatus("shared window closed on the host — ending the session")
        if let closing { revokeSessionControl(on: closing) }
        // Restore the display for whoever connects next, with the old engine dropped.
        singleWindowID = 0
        sharedAXWindow = nil
        originalWindowFrame = nil
        if let display = savedDisplayFilter {
            savedDisplayFilter = nil
            lastFilter = display
            let scale = CGFloat(display.pointPixelScale)
            let pw = max(2, Int(display.contentRect.width * scale)) & ~1
            let ph = max(2, Int(display.contentRect.height * scale)) & ~1
            restartCapture(pixelWidth: pw, pixelHeight: ph, pointScale: scale,
                           origin: display.contentRect.origin)
        }
        if let closing {
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { closing.cancel() }
        }
    }

    /// Main thread, 1 Hz (`ScreenCapture.checkHealth`).
    func checkCaptureHealth() {
        refreshScreenLockState()
        capture.checkHealth()
    }

    // MARK: - Display awake while a viewer watches

    private var displayAwakeAssertion: IOPMAssertionID = 0

    /// Main thread. A connected viewer needs a lit display (capture fails
    /// while it sleeps): wake it now and hold it awake until the viewer
    /// leaves — then idle sleep is the system's again.
    private func holdDisplayAwake(_ hold: Bool) {
        if hold {
            var activity: IOPMAssertionID = 0
            IOPMAssertionDeclareUserActivity("Glass Act viewer connected" as CFString, kIOPMUserActiveLocal, &activity)
            guard displayAwakeAssertion == 0 else { return }
            IOPMAssertionCreateWithName(kIOPMAssertionTypePreventUserIdleDisplaySleep as CFString,
                                        IOPMAssertionLevel(kIOPMAssertionLevelOn),
                                        "Glass Act viewer connected" as CFString, &displayAwakeAssertion)
        } else if displayAwakeAssertion != 0 {
            IOPMAssertionRelease(displayAwakeAssertion)
            displayAwakeAssertion = 0
        }
    }

    /// Main thread. Everything off — capture, any session, the listener: the Host is
    /// quitting.
    func stop() {
        isRunning = false
        isListening = false
        pendingCaptureStop?.cancel()
        pendingCaptureStop = nil
        phase = .stopped
        viewerConnectedAt = nil
        pendingLock?.cancel() // stopped locally: someone is at the Mac
        pendingLock = nil
        unlockRecheckWork?.cancel()
        unlockRecheckWork = nil
        pendingDisplayRestore?.cancel() // a queued restore would restart capture
        pendingDisplayRestore = nil
        pendingEarlyGeometry = nil
        lastFilter = nil
        captureModified = false
        lastScaleRequest = nil
        autoScaledDown = false
        extensionScaled = nil
        autoScaleFull = nil
        autoScaleRecoverHoldS = 60
        autoScaleRecovered = false
        encodeQueue.async { [weak self] in self?.autoScaleRecovery = nil }
        clipboardTimer?.invalidate(); clipboardTimer = nil
        cursorImageTimer?.invalidate(); cursorImageTimer = nil
        restoreSharedWindowFrame()
        singleWindowID = 0
        savedDisplayFilter = nil
        sharedAXWindow = nil
        originalWindowFrame = nil
        restoreDisplayMode()
        SCContentSharingPicker.shared.isActive = false
        SCContentSharingPicker.shared.remove(self)
        capture.stop()
        holdDisplayAwake(false)
        server?.cancel()
        server = nil
        let ending = transport
        transport = nil // before cancel: its .cancelled is then not "ours"
        ending?.cancel()
        tickTimer?.cancel()
        tickTimer = nil
        encodeQueue.async { [self] in
            engine = nil
            sessionTransport = nil
            engineAwaitsFrame = nil
            engineStartPending = false
            endFastColdConnect()
            acceptsFrames = false
            lastFrame = nil
            frameWidth = 0
            frameHeight = 0
            if recordingArmed || recorder != nil {
                recordingArmed = false
                DispatchQueue.main.async { self.isRecording = false }
                closeRecorder(status: recorder != nil ? "stopped — trace saved: \(recordName)" : "stopped")
            } else {
                onStatus("stopped")
            }
        }
    }

    /// Main thread. Stop capturing once nothing needs frames — no session, no trace being
    /// recorded (`force`: the system stopped the stream itself) — and put back what a
    /// session changed: the display's mode, a shared window's frame. The listener stays.
    private func stopCaptureIfIdle(force: Bool = false) {
        pendingCaptureStop?.cancel()
        pendingCaptureStop = nil
        guard isRunning, force || !captureWanted else { return }
        isRunning = false
        pendingDisplayRestore?.cancel()
        pendingDisplayRestore = nil
        lastFilter = nil
        captureModified = false
        lastScaleRequest = nil
        autoScaledDown = false
        extensionScaled = nil
        autoScaleFull = nil
        autoScaleRecoverHoldS = 60
        autoScaleRecovered = false
        captureWidth = 0
        captureHeight = 0
        clipboardTimer?.invalidate(); clipboardTimer = nil
        cursorImageTimer?.invalidate(); cursorImageTimer = nil
        restoreSharedWindowFrame()
        singleWindowID = 0
        savedDisplayFilter = nil
        sharedAXWindow = nil
        originalWindowFrame = nil
        restoreDisplayMode()
        capture.stop()
        encodeQueue.async { [weak self] in
            guard let self else { return }
            self.acceptsFrames = false
            self.autoScaleRecovery = nil
            self.lastFrame = nil
            self.heldFrame = nil // a stopped stream's frame makes no engine
            self.frameWidth = 0
            self.frameHeight = 0
        }
        onStatus("capture stopped — nobody watching; still listening")
    }

    /// Main thread. A session ended: stop capturing once the viewer isn't coming straight
    /// back — a moment after one that left on purpose (its display restore runs first),
    /// `lockGraceSeconds` after a dropped connection, whose reconnect then resumes without
    /// restarting capture. A new session cancels it (`beginCapture`, `adopt`).
    private func scheduleCaptureStop(clean: Bool) {
        pendingCaptureStop?.cancel()
        let work = DispatchWorkItem { [weak self] in self?.stopCaptureIfIdle() }
        pendingCaptureStop = work
        DispatchQueue.main.asyncAfter(deadline: .now() + (clean ? 1 : Double(Self.lockGraceSeconds)), execute: work)
    }

    /// Main thread. The person at the Mac ends the session (the menu, or the system's own
    /// screen-sharing control): no lock after it — someone is here. Capture stops a moment
    /// later, as after a viewer that left on purpose.
    func disconnectViewer(status: String = "viewer disconnected from this Mac") {
        // Someone is at the Mac: no lock, also not one pending from a viewer that dropped.
        pendingLock?.cancel()
        pendingLock = nil
        guard let transport else { return }
        endedHere = true
        onStatus(status)
        // Over, not interrupted: the viewer doesn't redial (WindowAction.endSession, the
        // message a closed shared window sends). Then close, once it has had time to land;
        // its .cancelled runs the usual teardown (transportStateChanged).
        revokeSessionControl(on: transport)
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { transport.cancel() }
    }

    /// Main thread. The connected key was revoked outside the Host (`reconcileExternalApprovalsChange`): unlike
    /// `disconnectViewer`, nobody is known to be at the Mac, so a lock after the session isn't suppressed (no
    /// `endedHere`, `pendingLock` left alone), and the transport closes now rather than after 500 ms. The
    /// end-of-session message is queued first; it goes if it can.
    private func disconnectRevokedViewer(status: String) {
        guard let transport else { return }
        onStatus(status)
        revokeSessionControl(on: transport)
        transport.cancel()
    }

    /// Main thread. Revoke access before the courtesy close, including the extensions' pending work.
    private func revokeSessionControl(on transport: QUICTransport) {
        agentAccess.revokeSession()
        viewerWantsDisplayList = false
        noteSessionEnded()
        encodeQueue.async {
            guard self.sessionTransport === transport else { return }
            self.releaseHeldInput()
            self.engine?.sendSharedWindowClosed()
        }
    }

    /// Main thread: a session is up (Disconnect Viewer is offered).
    var hasViewer: Bool { viewerSessionLive }

    /// Main thread: what this Host is doing now, read-only (darko-display's status report).
    @MainActor var liveSnapshot: HostLiveSnapshot {
        HostLiveSnapshot(listening: isListening,
                         identityFingerprint: fingerprint,
                         identityStorage: identityStorage,
                         inSession: viewerSessionLive,
                         captureTarget: captureTarget,
                         lastStatusLine: lastStatus.withLock { $0 },
                         sessionsSinceLaunch: sessionsSinceLaunch,
                         approvedViewerCount: authorizedViewers.count)
    }

    // MARK: - Clipboard sync (main thread)

    private func startClipboardSync(_ send: @escaping @Sendable (UInt8, [UInt8]) -> Void) {
        clipboardChangeCount = NSPasteboard.general.changeCount
        clipboardTimer?.invalidate()
        clipboardTimer = Timer.scheduledTimer(withTimeInterval: 0.4, repeats: true) { [weak self] _ in
            guard let self else { return }
            guard !self.isScreenLockedNow else { return }
            let pb = NSPasteboard.general
            guard pb.changeCount != self.clipboardChangeCount else { return }
            self.clipboardChangeCount = pb.changeCount
            // Not a password manager's concealed or one-time item (§13).
            guard ClipboardSync.mayShare(types: pb.types?.map(\.rawValue) ?? []),
                  let str = pb.string(forType: .string) else { return }
            let bytes = Array(str.utf8)
            var h = Hasher(); h.combine(bytes); let hash = h.finalize()
            guard hash != self.lastClipboardHash else { return } // echo of an inbound apply
            self.lastClipboardHash = hash
            send(1, bytes)
        }
    }

    private func applyInboundClipboard(_ format: UInt8, _ data: [UInt8]) {
        guard format == 1, let str = String(bytes: data, encoding: .utf8) else { return }
        var h = Hasher(); h.combine(data); let hash = h.finalize()
        guard hash != lastClipboardHash else { return }
        lastClipboardHash = hash
        let pb = NSPasteboard.general
        pb.clearContents()
        pb.setString(str, forType: .string)
        clipboardChangeCount = pb.changeCount // our own apply must not re-send
    }

    /// Inject a remote input event (engineQueue → CGEvent). Canvas pixels map
    /// to a global display point via the same origin/scale the cursor uses.
    /// Requires Accessibility (TCC): CGEventPost is silently ignored without
    /// it, so we prompt once.
    /// Canvas pixels per display point, for input, cursor reports and dirty
    /// rects. Full-display capture: measured from the display's CURRENT
    /// size every time — the configured scale assumes a display-mode switch
    /// happened, and when macOS refuses one (at the lock screen) clicks
    /// would land 78 % off (2.0 used where the native display needs 1.125).
    /// Window capture: the stored scale (the window, not the display).
    private var mappingScale: CGFloat {
        guard singleWindowID == 0, captureWidth > 0 else { return pixelScale }
        var display = CGMainDisplayID()
        var count: UInt32 = 0
        let probe = CGPoint(x: contentOrigin.x + 1, y: contentOrigin.y + 1)
        if CGGetDisplaysWithPoint(probe, 1, &display, &count) != .success || count == 0 {
            display = CGMainDisplayID()
        }
        let w = CGDisplayBounds(display).width
        return w > 0 ? CGFloat(captureWidth) / w : pixelScale
    }

    /// The pixel size of the display a full-display session shares (its current mode's: a 5K
    /// display at 5120 × 2880 however the picture is scaled), for HOST_DISPLAY; nil while one window
    /// is shared.
    private func sharedDisplayPixelSize() -> (width: Int, height: Int)? {
        guard singleWindowID == 0 else { return nil }
        var display = physicalDisplay
        var count: UInt32 = 0
        let probe = CGPoint(x: contentOrigin.x + 1, y: contentOrigin.y + 1)
        if CGGetDisplaysWithPoint(probe, 1, &display, &count) != .success || count == 0 { display = physicalDisplay }
        guard let mode = CGDisplayCopyDisplayMode(display), mode.pixelWidth > 0 else { return nil }
        return (mode.pixelWidth, mode.pixelHeight)
    }

    /// Main thread: what input maps through right now.
    private func currentInputMapping() -> HostInputInjector.Mapping {
        HostInputInjector.Mapping(originX: Double(contentOrigin.x), originY: Double(contentOrigin.y),
                                  width: captureWidth, height: captureHeight,
                                  singleWindow: singleWindowID != 0, fallbackScale: Double(pixelScale))
    }

    /// Main thread: what input maps through changed.
    private func noteInputMapping() {
        guard !deferInputMapping else { return }
        let mapping = currentInputMapping()
        inputMapping.withLock { $0 = mapping }
    }

    /// A remote input event that arrived at `arrivedUS`, to the injector (in arrival order). From
    /// encodeQueue, or the input queue (`inputRouter`).
    private func injectInput(kind rawKind: Int, canvasX: Int, canvasY: Int, a: Int, b: Int, arrivedUS: UInt64) {
        keepAwake.noteActivity()
        inputRouter.perform {
            let startUS = MonotonicClock.nowUS
            inputInjector.input(kind: rawKind, x: canvasX, y: canvasY, a: a, b: b, mapping: inputMapping.withLock { $0 })
            let postedUS = MonotonicClock.nowUS
            inputTiming.withLock { $0.note(queueUS: startUS &- arrivedUS, postUS: postedUS &- startUS) }
        }
    }

    /// How long each input waited for its queue (arrival → injection) and took to post, the newest
    /// `maxSamples` of them until the next status line.
    private struct InputTiming: Sendable {
        var queueUS: [UInt64] = []
        var postUS: [UInt64] = []
        static let maxSamples = 1024

        mutating func note(queueUS queue: UInt64, postUS post: UInt64) {
            if queueUS.count == Self.maxSamples {
                queueUS.removeFirst(Self.maxSamples / 2)
                postUS.removeFirst(Self.maxSamples / 2)
            }
            queueUS.append(queue)
            postUS.append(post)
        }
    }

    /// Main: agent policy changed (toggle, pause, time limit, session) —
    /// tell an active agent whether its input is accepted now, and the
    /// extensions either way.
    func agentPolicyChanged() {
        let observers = agentAccessObservers
        MainActor.assumeIsolated { for observer in observers { observer() } }
        let snap = agentAccess.snapshot
        guard snap.agentActive else { return }
        let scope = agentAccess.scope()
        encodeQueue.async { [weak self] in self?.engine?.sendAgentScope(control: scope.control, reason: scope.reason) }
    }

    /// Main: the person here paused or resumed the agent from the menu.
    func pauseAgent() {
        agentAccess.pause("paused from the Glass Act Host menu")
        agentAudit.log("\(agentTag) paused by the person at this Mac")
    }

    func resumeAgent() {
        agentAccess.resume()
        agentAudit.log("\(agentTag) resumed by the person at this Mac")
    }

    func pauseAgentFromViewer(reason: String) {
        guard agentAccess.setPausedByViewer(reason), let transport = sessionTransport else { return }
        onMain(forSessionOn: transport) {
            self.agentAudit.log("\(self.agentTag) paused by the person watching (\(self.sessionPeerSummary))")
        }
    }

    func resumeAgentFromViewer() {
        guard agentAccess.setPausedByViewer(nil), let transport = sessionTransport else { return }
        onMain(forSessionOn: transport) {
            self.agentAudit.log("\(self.agentTag) resumed by the person watching (\(self.sessionPeerSummary))")
        }
    }

    static func inputName(_ kind: Int) -> String {
        switch kind {
        case 1: "move"
        case 2: "mouse down"
        case 3: "mouse up"
        case 4, 7, 8: "scroll"
        case 5: "key down"
        case 6: "key up"
        default: "input \(kind)"
        }
    }

    /// "agent claude" — how the audit log names whoever is driving.
    var agentTag: String {
        let label = agentAccess.snapshot.label
        return label.isEmpty || label == "agent" ? "agent" : "agent \(label)"
    }

    var sessionPeerSummary: String {
        guard let peer = transport?.peerCertificate ?? sessionTransport?.peerCertificate else { return "viewer key unknown" }
        return "\(peer.isAgent ? "agent" : "viewer") key \(QUICIdentity.abbreviatedKeyString(peer.fingerprint))"
    }

    /// TEXT_INPUT → Unicode key events (20 UTF-16 units per event, the most
    /// apps take at once; never splitting a surrogate pair). Newlines and
    /// tabs press Return and Tab, so forms submit and fields advance the way
    /// typing does.
    func postText(_ text: String) {
        guard ensureAccessibility() else { return }
        noteRemoteInputIfLocked()
        func press(_ code: CGKeyCode) {
            for down in [true, false] {
                CGEvent(keyboardEventSource: keySource, virtualKey: code, keyDown: down)?.post(tap: .cghidEventTap)
            }
        }
        func type(_ run: Substring) {
            let units = Array(run.utf16)
            var i = 0
            while i < units.count {
                var end = min(i + 20, units.count)
                if end < units.count, UTF16.isTrailSurrogate(units[end]) { end -= 1 }
                let chunk = Array(units[i..<end])
                for down in [true, false] {
                    guard let ev = CGEvent(keyboardEventSource: keySource, virtualKey: 0, keyDown: down) else { continue }
                    ev.flags = []
                    ev.keyboardSetUnicodeString(stringLength: chunk.count, unicodeString: chunk)
                    ev.post(tap: .cghidEventTap)
                }
                i = end
            }
        }
        var run = text[...]
        while let idx = run.firstIndex(where: { $0 == "\n" || $0 == "\r" || $0 == "\r\n" || $0 == "\t" }) {
            type(run[..<idx])
            press(run[idx] == "\t" ? 48 : 36)
            run = run[run.index(after: idx)...]
        }
        type(run)
    }

    /// Encode queue. The session ended (a dropped connection never sends the
    /// ups), or its key was made view only (its ups are refused): let go of
    /// every key and button it still held, so nothing, a ⌘ above all, stays
    /// down for the person here or the next session. A trackpad gesture its
    /// phased scrolls left open is ended too, so no app keeps tracking it.
    private func releaseHeldInput(because reason: String = "session ended") {
        dispatchPrecondition(condition: .onQueue(encodeQueue))
        inputRouter.perform {
            inputInjector.releaseAll(reason: reason, mayPost: { AXIsProcessTrusted() }, pointer: {
                let at = CGEvent(source: nil)?.location ?? .zero
                return (Double(at.x), Double(at.y))
            })
        }
    }

    /// False when Quartz couldn't make the event (nothing posted).
    private func post(mouse type: CGEventType, at pt: CGPoint,
                      button: CGMouseButton, clickState: Int64 = 0) -> Bool {
        guard let ev = CGEvent(mouseEventSource: nil, mouseType: type,
                               mouseCursorPosition: pt, mouseButton: button) else { return false }
        if clickState > 0 { ev.setIntegerValueField(.mouseEventClickState, value: clickState) }
        ev.post(tap: .cghidEventTap)
        return true
    }

    /// A key-down for the audit log: shortcuts (⌘, ⌃ or ⌥ held) by key code;
    /// anything else typed is only counted, since the codes in order spell
    /// out what was typed, which may be a password (§14).
    static func auditKey(code: Int, flags: Int) -> String {
        let raw = CGEventFlags(rawValue: UInt64(UInt32(bitPattern: Int32(truncatingIfNeeded: flags))))
        guard !raw.isDisjoint(with: [.maskCommand, .maskControl, .maskAlternate]) else { return "(typing: key not recorded)" }
        return "key \(code) flags \(String(raw.rawValue, radix: 16))"
    }

    /// Accessibility (TCC) is required for CGEventPost. Checked SILENTLY
    /// (AXIsProcessTrusted, never the prompting variant) so no system dialog
    /// pops on the first stray event — instead, once per session, log it and
    /// tell the app, which shows the setup window (asking happens there).
    /// Injection no-ops until granted, then works without a relaunch.
    private func ensureAccessibility() -> Bool {
        if AXIsProcessTrusted() { return true }
        if !warnedNoAccessibility {
            warnedNoAccessibility = true
            onStatus("remote input needs \(HostPermissions.PaneName.deviceControl) — allow \(HostPermissions.PaneName.thisApp) in System Settings › Privacy & Security")
            DispatchQueue.main.async { [weak self] in self?.onPermissionProblem() }
        }
        return false
    }

    /// Main thread. Apply a viewer RESIZE request, then reset the session —
    /// the viewer's auto-reconnect lands on a fresh HELLO with new geometry.
    private func applyResize(mode: Int, widthPoints: Int, heightPoints: Int, scale: Int) {
        geometrySettled = true // whatever happens, the next HELLO is final
        if mode != Int(GeometryMode.scale) { lastScaleRequest = nil }
        guard isRunning else { onStatus("resize: ignored (not running)"); return }
        guard lastFilter != nil else { onStatus("resize: ignored (no capture filter)"); return }
        if mode == Int(GeometryMode.virtualDisplay) {
            applyVirtualDisplay(widthPoints: widthPoints, heightPoints: heightPoints, scale: scale)
            return
        }
        if virtualDisplay != nil {
            // Back to the physical display first; its mode list and bounds
            // settle a moment after the virtual display goes away.
            tearDownVirtualDisplay()
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { [weak self] in
                self?.applyResize(mode: mode, widthPoints: widthPoints, heightPoints: heightPoints, scale: scale)
            }
            return
        }
        if mode == 3 {
            // Explicit native: undo any display switch / capture downscale.
            restoreDisplayMode()
            captureModified = false
            let display = physicalDisplay
            let bounds = CGDisplayBounds(display)
            onStatus("resize: restored to native")
            if let m = CGDisplayCopyDisplayMode(display) {
                restartCapture(pixelWidth: m.pixelWidth, pixelHeight: m.pixelHeight,
                               pointScale: CGFloat(m.pixelWidth) / bounds.width,
                               inSession: true)
            } else {
                reofferGeometryFinal()
            }
            return
        }
        captureModified = true // a display switch or a capture downscale
        let display = physicalDisplay
        if mode == 1 {
            // "Client Resolution": switch the host display to the viewer's
            // logical size (prefer a HiDPI mode at its backing factor). The
            // viewer's panel geometry (e.g. a MacBook's 3:2-ish 1470×956)
            // rarely exists in a monitor's mode list — pick the LARGEST host
            // mode fitting WITHIN the viewer's logical size (the viewer then
            // shows it near-1:1, letterboxed by the aspect difference),
            // preferring HiDPI at the viewer's backing factor.
            let target: CGDisplayMode
            switch pickClientResolutionMode(on: display, widthPoints: widthPoints, heightPoints: heightPoints) {
            case .noModes:
                onStatus("resize: no display modes")
                reofferGeometryFinal()
                return
            case .noneFits:
                onStatus("resize: no mode fits \(widthPoints)×\(heightPoints) — staying native")
                reofferGeometryFinal()
                return
            case let .mode(mode):
                target = mode
            }
            // Requested mode is what we're already capturing (the loopback /
            // same-geometry case): no display switch, no capture rebuild —
            // just finalize the handshake on the live connection.
            // The DISPLAY must be in that mode too, not just the capture at
            // that size: if macOS reverted the display to native (as it can
            // between two quick reconnects), a 2880×1620 capture of the
            // native 5120 display would match here and skip the switch — the
            // viewer would get the whole host desktop scaled down, not
            // Client Resolution.
            let current = CGDisplayCopyDisplayMode(display)
            // A display already in the mode skips the WindowServer switch even when capture must
            // rebuild.
            let plan = ClientResolutionFit.plan(target: Self.modeSize(target), current: current.map(Self.modeSize),
                                                captureWidth: captureWidth, captureHeight: captureHeight)
            if !plan.switchDisplay && !plan.rebuildCapture {
                // Still switched if this is a kept Client Resolution (a
                // reconnect behind the lock): restore must stay armed.
                captureModified = originalDisplayMode != nil
                onStatus("resize: already at \(target.width)×\(target.height) — re-offering final")
                encodeQueue.async { [weak self] in self?.coldStages.modeSwitchSkipped = true }
                reofferGeometryFinal()
                return
            }
            let pw = target.pixelWidth
            let ph = target.pixelHeight
            if !plan.switchDisplay {
                captureModified = originalDisplayMode != nil
                onStatus("resize: display already \(target.width)×\(target.height) — capture → \(pw)×\(ph) px, "
                         + "no mode switch")
                encodeQueue.async { [weak self] in self?.coldStages.modeSwitchSkipped = true }
                let bounds = CGDisplayBounds(display)
                restartCapture(pixelWidth: pw, pixelHeight: ph, pointScale: CGFloat(pw) / max(1, bounds.width),
                               inSession: true)
                return
            }
            onStatus("resize: best fit \(target.width)×\(target.height) (\(target.pixelWidth)×\(target.pixelHeight) px)")
            let now = switchDisplayForViewer(display, to: target)
            restartCapture(pixelWidth: pw, pixelHeight: ph,
                           pointScale: CGFloat(pw) / max(1, now.width),
                           inSession: true)
        } else {
            // "Scale": display stays native; capture downsamples to the
            // viewer's pixel size — ASPECT-FIT of the host content, not a
            // stretch (a 16:9 host into a 3:2 viewer request).
            let bounds = CGDisplayBounds(display)
            lastScaleRequest = (widthPoints, heightPoints, scale)
            let (pw, ph) = CaptureGeometry.scaledSize(of: bounds.size, toFit: (widthPoints, heightPoints, scale),
                                                      maxPixelsPerPoint: Self.pixelsPerPoint(display))
            if pw == captureWidth && ph == captureHeight {
                // Still downscaled vs the display (a reconnect within the
                // grace): restore must stay armed.
                captureModified = CGDisplayCopyDisplayMode(display).map { $0.pixelWidth != pw } ?? false
                onStatus("resize: capture already \(pw)×\(ph) — re-offering final")
                reofferGeometryFinal()
                return
            }
            onStatus("resize: capture scaled → \(pw)×\(ph) px (display native)")
            restartCapture(pixelWidth: pw, pixelHeight: ph,
                           pointScale: CGFloat(pw) / bounds.width,
                           inSession: true)
        }
    }

    /// Main thread. Rebuild the SCK stream at a new output size and reset
    /// the session so the next HELLO carries the new dimensions.
    /// `atRung`: this is auto-scale's own halving (the size is already half).
    ///
    /// darko-display (DESIGN §15): a full-display filter not built against the windows capture
    /// leaves out — one kept from before them across a window pick or a virtual display
    /// (`savedDisplayFilter`, `physicalFilter`) — never goes back into a stream: it's rebuilt
    /// through `displayFilter` from a fresh listing first, and the restart follows (true: under
    /// way), unless a newer restart or a capture change overtook it meanwhile. A listing that
    /// fails (or doesn't list the display) restarts with the filter as it is; the reconcile its
    /// `lastFilter` starts retries, and reports a failure (`onCaptureExclusionLost`).
    @discardableResult
    private func restartCapture(pixelWidth: Int, pixelHeight: Int, pointScale: CGFloat,
                                origin: CGPoint? = nil, inSession: Bool = false, atRung: Bool = false,
                                exclusionChecked: Bool = false) -> Bool {
        guard isRunning, let filter = lastFilter else { return false }
        restartRequests &+= 1
        if !exclusionChecked, needsExclusionRebuild(filter) {
            let request = restartRequests, epoch = captureEpoch, displayID = filteredDisplayID
            let stale = UnsafeSendableBox(filter)
            Task { @MainActor in
                let content = try? await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: false)
                // A newer restart, a window pick or a stop overtook this one: it rules.
                guard request == self.restartRequests, self.isRunning, self.captureEpoch == epoch,
                      self.singleWindowID == 0 else { return }
                if self.lastFilter === stale.value {
                    if let display = content?.displays.first(where: { $0.displayID == displayID }) {
                        self.lastFilter = self.displayFilter(display, content: content)
                    } else {
                        self.onStatus("capture exclusion: display \(displayID) isn't listed — restarting as it was")
                    }
                }
                self.restartCapture(pixelWidth: pixelWidth, pixelHeight: pixelHeight, pointScale: pointScale,
                                    origin: origin, inSession: inSession, atRung: atRung, exclusionChecked: true)
            }
            return true
        }
        var (pixelWidth, pixelHeight, pointScale) = (pixelWidth, pixelHeight, pointScale)
        // Auto-scale's rung holds through the Viewer's geometry changes: a resize while the
        // capture is halved is captured halved too, and the size the rung comes back to
        // follows it. Before, the resize's full-size capture undid the rung while it stayed
        // latched, so it could never come down again (#165: down at 21:00:00, back to 2x a
        // second later on the Viewer's next geometry request).
        if autoScaledDown, !atRung, singleWindowID == 0 {
            autoScaleFull = (pixelWidth, pixelHeight, pointScale)
            captureModified = true
            let full = pixelWidth * pixelHeight
            encodeQueue.async { [weak self] in
                if let self, self.autoScaleRecovery != nil { self.autoScaleRecovery?.pixels = full }
            }
            (pixelWidth, pixelHeight, pointScale) = ((pixelWidth / 2) & ~1, (pixelHeight / 2) & ~1, pointScale / 2)
        }
        let size = CaptureGeometry.clamp(pixelWidth, pixelHeight)
        (pixelWidth, pixelHeight) = (size.w, size.h)
        if inSession { deferInputMapping = true }
        pixelScale = pointScale * size.factor
        contentOrigin = origin ?? CGDisplayBounds(physicalDisplay).origin
        captureWidth = pixelWidth
        captureHeight = pixelHeight
        let nextMapping = currentInputMapping()
        deferInputMapping = false
        guard capture.restart(filter: filter, width: pixelWidth, height: pixelHeight,
                              framesPerSecond: configuredCaptureFPS) else {
            if inSession { noteInputMapping() }
            return false
        }
        encodeQueue.async { [weak self, pixelWidth, pixelHeight, nextMapping] in
            guard let self else { return }
            self.lastFrame = nil
            if inSession {
                // In-session geometry change (§4.10): swap the engine on the
                // live connection — re-HELLO the viewer at the new size, no
                // QUIC reconnect. New-dim frames from the fresh SCStream feed
                // the new engine; old-dim stragglers are dropped by drain()'s
                // grid guard.
                self.reconfigureEngineInSession(width: pixelWidth, height: pixelHeight, mapping: nextMapping)
            } else {
                // The reset is fenced to this session's transport: a takeover (§6.10) may have
                // handed the server its successor already.
                let ended = self.sessionTransport
                self.engine = nil
                if let ended { DispatchQueue.main.async { self.server?.resetSession(matching: ended) } }
            }
        }
        return true
    }

    /// A geometry request must always end with a re-offered HELLO — even a
    /// refused one — or the handshake wedges (the host is holding pixels).
    /// The re-offer carries geometryFinal on the SAME connection, so the
    /// viewer proceeds at the current dims with no reconnect blink.
    private func reofferGeometryFinal() {
        encodeQueue.async { [weak self] in
            guard let self else { return }
            if self.engine != nil {
                self.reofferHelloFinal()
            } else if self.fastSession, self.earlyGate.isHolding {
                // The viewer's hint left capture as it was: no HELLO is out yet, so the
                // first engine's own HELLO is the final one, from the frames capture has.
                self.releaseEarlyGate(nowUS: MonotonicClock.nowUS)
            }
        }
    }

    /// encodeQueue: the live engine's HELLO again, final; its input waits on encodeQueue for the answer.
    private func reofferHelloFinal() {
        guard let engine, let transport = sessionTransport else { return }
        engine.reofferHelloFinal(nowUS: MonotonicClock.nowUS)
        inputRouter.follow(engine, stream: transport)
    }

    // MARK: - Single-window mode

    /// Viewer picked (main thread). id 0 = "show me the list"; a real id swaps
    /// the capture filter to that one window.
    private func handleWindowSelect(_ id: UInt32, transport: QUICTransport) {
        guard isRunning, agentAccess.admitShare() == nil else { return }
        refreshScreenLockState()
        if isScreenLockedNow {
            enumeratedWindows.removeAll()
            if id == 0 {
                onStatus("window list refused: the screen is locked")
                sendWindowList([], to: transport)
            } else {
                onStatus("window select \(id) refused: the screen is locked")
            }
            return
        }
        if id == 0 {
            enumerateAndSendWindows(for: transport)
        } else if agentAccess.admit(agentInput: agentAccess.agentDriving) != nil {
            return
        } else if let window = enumeratedWindows.first(where: { $0.windowID == id }), Self.windowExists(id) {
            captureWindow(window)
        } else {
            onStatus("window \(id) not found — re-enumerating")
            enumerateAndSendWindows(for: transport)
        }
    }

    /// The window server still has this window: a pick from a list the viewer kept a while may name one
    /// closed since, and capturing that would end the session (`endSessionForClosedWindow`).
    private static func windowExists(_ id: CGWindowID) -> Bool {
        (CGWindowListCopyWindowInfo(.optionIncludingWindow, id) as? [Any])?.isEmpty == false
    }

    /// Enumerate on-screen app windows (needs Screen Recording), grab a small
    /// thumbnail each, and push the list to the viewer's picker. Best-effort:
    /// a window whose thumbnail fails ships with no image, still pickable by
    /// name.
    private func enumerateAndSendWindows(for transport: QUICTransport) {
        guard CGPreflightScreenCaptureAccess() else {
            // Not granted (and a grant takes effect on relaunch). Send an
            // empty list so the viewer's picker gives feedback instead of
            // hanging on "loading…", and show setup here.
            onStatus("single-window needs Screen Recording — grant Glass Act in System Settings › Privacy, then reconnect")
            onPermissionProblem()
            sendWindowList([], to: transport)
            return
        }
        Task {
            do {
                let content = try await SCShareableContent.excludingDesktopWindows(
                    true, onScreenWindowsOnly: false)
                let ownPID = ProcessInfo.processInfo.processIdentifier
                let candidates = content.windows.filter { w in
                    guard let app = w.owningApplication else { return false }
                    if app.processID == ownPID { return false } // never share ourselves
                    // Layer 0 = real app windows. Everything else is system
                    // chrome — Dock, menu bar, Control Center, overlays.
                    guard w.windowLayer == 0 else { return false }
                    guard w.frame.width >= 80 && w.frame.height >= 80 else { return false }
                    // Off-screen windows (hidden apps, minimized, other
                    // Spaces) are shareable too — but only titled ones;
                    // untitled off-screen windows are app plumbing.
                    return w.isOnScreen || !(w.title ?? "").isEmpty
                }.sorted {
                    if $0.isOnScreen != $1.isOnScreen { return $0.isOnScreen }
                    return $0.frame.width * $0.frame.height > $1.frame.width * $1.frame.height
                }
                let capped = Array(candidates.prefix(24)) // bounds the TLV under maxBodyLength
                var wire: [WireWindow] = []
                wire.reserveCapacity(capped.count)
                for w in capped {
                    guard !self.isScreenLockedNow else { break }
                    let thumb = (try? await self.thumbnail(for: w)) ?? nil
                    wire.append(WireWindow(
                        windowID: w.windowID,
                        appName: w.owningApplication?.applicationName ?? "",
                        title: w.title ?? "",
                        thumbFormat: thumb?.format ?? WindowThumbFormat.none,
                        thumbWidth: UInt16(clamping: thumb?.width ?? 0),
                        thumbHeight: UInt16(clamping: thumb?.height ?? 0),
                        thumb: thumb?.bytes ?? []))
                }
                let boxed = UnsafeSendableBox(capped)
                await MainActor.run { [wire] in
                    guard self.transport === transport, self.isRunning,
                          self.agentAccess.admitShare() == nil else { return }
                    self.refreshScreenLockState()
                    if self.isScreenLockedNow {
                        self.sendWindowList([], to: transport)
                    } else {
                        self.enumeratedWindows = boxed.value
                        self.sendWindowList(wire, to: transport)
                    }
                }
            } catch {
                self.onStatus("window enumeration failed: \(error.localizedDescription)")
                self.sendWindowList([], to: transport)
            }
        }
    }

    private func sendWindowList(_ windows: [WireWindow], to transport: QUICTransport) {
        encodeQueue.async { [weak self] in
            guard let self, self.sessionTransport === transport, self.agentAccess.admitShare() == nil else { return }
            self.engine?.sendWindowList(windows, maySend: { [weak self] in
                guard let self, self.sessionTransport === transport, self.agentAccess.admitShare() == nil else {
                    return false
                }
                return windows.isEmpty || !self.isScreenLockedNow
            })
        }
    }

    /// A one-shot small thumbnail for a window, encoded as WebP (preferred) or
    /// AVIF — both decode via NSImage on the viewer. Format is advisory only.
    private func thumbnail(for window: SCWindow) async throws
        -> (format: UInt8, width: Int, height: Int, bytes: [UInt8])? {
        let fw = max(window.frame.width, 1), fh = max(window.frame.height, 1)
        let f = min(320.0 / fw, 200.0 / fh, 1.0)
        let tw = max(2, Int(fw * f)) & ~1
        let th = max(2, Int(fh * f)) & ~1
        let filter = SCContentFilter(desktopIndependentWindow: window)
        let config = SCStreamConfiguration()
        config.width = tw
        config.height = th
        config.pixelFormat = kCVPixelFormatType_32BGRA
        config.colorSpaceName = CGColorSpace.sRGB
        config.showsCursor = false
        let cg = try await SCScreenshotManager.captureImage(contentFilter: filter, configuration: config)
        guard let encoded = Self.encodeThumbnail(cg) else { return nil }
        return (encoded.format, cg.width, cg.height, encoded.bytes)
    }

    /// Encode a CGImage as a compact still. Tries WebP then AVIF (both natively
    /// decodable by NSImage on macOS); returns nil if neither is writable.
    private static func encodeThumbnail(_ image: CGImage) -> (format: UInt8, bytes: [UInt8])? {
        let attempts: [(UTType, UInt8)] = [(.webP, WindowThumbFormat.webpLossy),
                                           (UTType("public.avif") ?? .heic, WindowThumbFormat.avif)]
        for (type, format) in attempts {
            let data = NSMutableData()
            guard let dst = CGImageDestinationCreateWithData(
                data, type.identifier as CFString, 1, nil) else { continue }
            CGImageDestinationAddImage(dst, image, [kCGImageDestinationLossyCompressionQuality: 0.7] as CFDictionary)
            guard CGImageDestinationFinalize(dst), data.length > 0 else { continue }
            return (format, [UInt8](data as Data))
        }
        return nil
    }

    // MARK: - Display choice (§4.10)

    /// Main thread. DISPLAY_SELECT: 0 sends the list; any other shares that display, in session
    /// (re-HELLO, no reconnect), puts the pointer on it, and answers with DISPLAY_SELECTED once the
    /// new session runs, or a refusal at once. Picks are for a whole physical display, at its own
    /// pixels or Scale: a virtual display mirrors every display into one, so there's nothing to
    /// pick, and Client Resolution has switched the shared display's own mode.
    private func handleDisplaySelect(_ id: UInt32, pointer asked: CGPoint?, transport: QUICTransport) {
        if id == 0 {
            guard agentAccess.admitShare() == nil else { return }
            viewerWantsDisplayList = true
            sendDisplayList(for: transport)
            return
        }
        func reply(_ answer: WireDisplaySelection) {
            encodeQueue.async { [weak self] in
                guard let self, self.sessionTransport === transport else { return }
                self.engine?.sendDisplaySelected(answer)
            }
        }
        func refuse(_ status: WireDisplaySelection.Status, _ why: String) {
            let shown = physicalDisplay, b = CGDisplayBounds(shown)
            let answer = WireDisplaySelection(requestedID: id, status: status, displayID: shown,
                                              x: Int32(b.minX), y: Int32(b.minY),
                                              width: UInt16(clamping: Int(b.width)), height: UInt16(clamping: Int(b.height)),
                                              pictureWidth: UInt16(clamping: captureWidth),
                                              pictureHeight: UInt16(clamping: captureHeight))
            onStatus("display pick \(id) refused: \(why)")
            reply(answer)
        }
        let denied = WireDisplaySelection(requestedID: id, status: .notOffered, displayID: 0)
        guard agentAccess.admitShare() == nil else { reply(denied); return }
        guard isRunning, lastFilter != nil, singleWindowID == 0 else {
            refuse(.notNow, "not sharing a whole display")
            return
        }
        guard virtualDisplay == nil, appliedDisplayMode == nil else {
            refuse(.notNow, virtualDisplay != nil ? "a virtual display mirrors every display into one"
                                                  : "Client Resolution has switched the shared display's mode")
            return
        }
        displaySwitchRequest &+= 1
        let request = displaySwitchRequest
        Task {
            let content = try? await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: false)
            await MainActor.run {
                guard self.transport === transport else { return }
                guard self.agentAccess.admitShare() == nil else { reply(denied); return }
                guard self.displaySwitchRequest == request, self.isRunning, self.lastFilter != nil,
                      self.singleWindowID == 0, self.virtualDisplay == nil, self.appliedDisplayMode == nil,
                      self.agentAccess.admit(agentInput: self.agentAccess.agentDriving) == nil else {
                    refuse(.notNow, "the sharing choice or access changed")
                    return
                }
                let offered = (content?.displays ?? []).map(\.displayID)
                guard DisplayChoice.displayToShare(requested: id, offered: offered, fallback: 0) == id,
                      let display = content?.displays.first(where: { $0.displayID == id }) else {
                    refuse(.notOffered, "display \(id) isn't offered (offered: \(offered))")
                    return
                }
                self.switchDisplay(to: display, requested: id, pointer: asked, content: content, transport: transport)
            }
        }
    }

    /// Main thread. `content`: the listing `display` came from (the windows capture leaves out).
    private func switchDisplay(to display: SCDisplay, requested id: UInt32, pointer asked: CGPoint?,
                               content: SCShareableContent?, transport: QUICTransport) {
        let did = display.displayID
        let bounds = CGDisplayBounds(did)
        let rect = DisplayChoice.Rect(x: bounds.minX, y: bounds.minY, width: bounds.width, height: bounds.height)
        let placed = DisplayChoice.pointerPlacement(asked: asked.map { (Double($0.x), Double($0.y)) }, on: rect)
        let point = CGPoint(x: placed.x, y: placed.y)
        func answer() -> WireDisplaySelection {
            WireDisplaySelection(requestedID: id, status: .ok, displayID: did, x: Int32(bounds.minX), y: Int32(bounds.minY),
                                 width: UInt16(clamping: Int(bounds.width)), height: UInt16(clamping: Int(bounds.height)),
                                 pictureWidth: UInt16(clamping: captureWidth), pictureHeight: UInt16(clamping: captureHeight),
                                 pointerPlaced: true, pointerX: Int32(placed.x.rounded()), pointerY: Int32(placed.y.rounded()))
        }
        if did == physicalDisplay {
            // Already shown: the pointer moves, and the answer goes now.
            let result = answer()
            encodeQueue.async { [weak self] in
                guard let self, self.sessionTransport === transport else { return }
                guard self.agentAccess.admitShare() == nil else {
                    self.engine?.sendDisplaySelected(WireDisplaySelection(requestedID: id, status: .notOffered, displayID: 0))
                    return
                }
                self.placePointer(at: point)
                self.engine?.sendDisplaySelected(result)
            }
            return
        }
        let previous = (filter: lastFilter, display: sharedDisplayID)
        lastFilter = displayFilter(display, content: content)
        sharedDisplayID = did
        // The size: Scale fits this display into the viewer's request; else its own pixels. A
        // halved capture (auto-scale's rung) stays halved: `restartCapture` keeps the rung.
        var (pw, ph) = (Int(bounds.width), Int(bounds.height))
        if let request = lastScaleRequest {
            (pw, ph) = CaptureGeometry.scaledSize(of: bounds.size, toFit: request,
                                                  maxPixelsPerPoint: Self.pixelsPerPoint(did))
        } else if let mode = CGDisplayCopyDisplayMode(did) {
            (pw, ph) = (mode.pixelWidth, mode.pixelHeight)
        }
        onStatus("display pick \(id): sharing display \(did) at \(Int(bounds.minX)),\(Int(bounds.minY)) "
                 + "\(Int(bounds.width))×\(Int(bounds.height)) pt")
        guard restartCapture(pixelWidth: pw, pixelHeight: ph, pointScale: CGFloat(pw) / max(1, bounds.width),
                             origin: bounds.origin, inSession: true) else {
            lastFilter = previous.filter
            sharedDisplayID = previous.display
            let failed = WireDisplaySelection(requestedID: id, status: .failed, displayID: physicalDisplay)
            encodeQueue.async { [weak self] in
                guard let self, self.sessionTransport === transport else { return }
                self.engine?.sendDisplaySelected(failed)
            }
            disconnectViewer(status: "display pick \(id): the capture couldn't be rebuilt — viewer disconnected")
            return
        }
        // (queued after restartCapture's engine swap: the pointer, then the answer for the
        // rebuilt session once its re-HELLO is answered)
        let result = answer()
        encodeQueue.async { [weak self] in
            guard let self, self.sessionTransport === transport else { return }
            self.pendingDisplaySelected = result
            guard self.agentAccess.admitShare() == nil else { return }
            self.placePointer(at: point)
            self.pendingDisplayListAfterSwitch = true
        }
    }

    /// encodeQueue. Puts the pointer at `point` (global points) after a display pick: a drag
    /// if the viewer holds a button, so a drag can carry a window to the other display.
    private func placePointer(at point: CGPoint) {
        inputRouter.perform {
            inputInjector.placePointer(x: Double(point.x), y: Double(point.y), mayPost: { AXIsProcessTrusted() })
        }
    }

    /// Main thread. DISPLAY_LIST: every display capture can see but the Host's own virtual
    /// one, with its place, size, scale and a small picture, the shown one marked.
    private func sendDisplayList(for transport: QUICTransport) {
        guard agentAccess.admitShare() == nil else { return }
        let shown = physicalDisplay, main = CGMainDisplayID(), own = virtualDisplay?.displayID
        var names: [CGDirectDisplayID: String] = [:]
        for screen in NSScreen.screens {
            if let n = screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber {
                names[CGDirectDisplayID(n.uint32Value)] = screen.localizedName
            }
        }
        let excludedIDs = captureExcludedWindowIDs
        Task {
            guard let content = try? await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: false)
            else { return }
            let excluded = Self.windows(excludedIDs, in: content)
            var list: [WireDisplay] = []
            for d in content.displays.prefix(16) where d.displayID != own {
                let id = d.displayID
                let b = CGDisplayBounds(id)
                let thumb = await Self.displayThumbnail(d, excluding: excluded)
                list.append(WireDisplay(displayID: id, name: names[id] ?? "Display \(id)",
                                        x: Int32(b.minX), y: Int32(b.minY),
                                        width: UInt16(clamping: Int(b.width)), height: UInt16(clamping: Int(b.height)),
                                        pixelsPerPoint100: UInt16(clamping: Int((Self.pixelsPerPoint(id) * 100).rounded())),
                                        rotation: UInt16(Int(CGDisplayRotation(id)) % 360),
                                        isMain: id == main, isShown: id == shown,
                                        thumbFormat: thumb?.format ?? WindowThumbFormat.none,
                                        thumbWidth: UInt16(clamping: thumb?.width ?? 0),
                                        thumbHeight: UInt16(clamping: thumb?.height ?? 0),
                                        thumb: thumb?.bytes ?? []))
            }
            self.encodeQueue.async { [list] in
                guard self.sessionTransport === transport, self.agentAccess.admitShare() == nil else { return }
                self.engine?.sendDisplayList(list)
                self.onStatus("sent the viewer \(list.count) display(s): " + list.map {
                    "\($0.displayID) \($0.width)×\($0.height) at \($0.x),\($0.y)\($0.isMain ? " main" : "")\($0.isShown ? " shown" : "")"
                }.joined(separator: "; "))
            }
        }
    }

    /// A small still of a whole display (at most 320 × 200), as the window list's pictures,
    /// without the windows capture leaves out.
    private static func displayThumbnail(_ display: SCDisplay, excluding excluded: [SCWindow])
        async -> (format: UInt8, width: Int, height: Int, bytes: [UInt8])? {
        let fw = max(CGFloat(display.width), 1), fh = max(CGFloat(display.height), 1)
        let f = min(320 / fw, 200 / fh, 1)
        let config = SCStreamConfiguration()
        config.width = max(2, Int(fw * f)) & ~1
        config.height = max(2, Int(fh * f)) & ~1
        config.pixelFormat = kCVPixelFormatType_32BGRA
        config.colorSpaceName = CGColorSpace.sRGB
        config.showsCursor = false
        guard let cg = try? await SCScreenshotManager.captureImage(
                contentFilter: SCContentFilter(display: display, excludingWindows: excluded), configuration: config),
              let encoded = encodeThumbnail(cg) else { return nil }
        return (encoded.format, cg.width, cg.height, encoded.bytes)
    }

    /// Swap the capture filter to a single window (main thread). Rebuilds the
    /// stream at the window's native pixel size and resets the session so the
    /// viewer re-HELLOs at the window dimensions and switches to its borderless
    /// presentation. `savedDisplayFilter` restores full-display on endSession.
    private func captureWindow(_ window: SCWindow) {
        guard !isScreenLockedNow else {
            onStatus("window select \(window.windowID) refused: the screen is locked")
            return
        }
        let filter = SCContentFilter(desktopIndependentWindow: window)
        displaySwitchRequest &+= 1
        if savedDisplayFilter == nil { savedDisplayFilter = lastFilter }
        if singleWindowID != window.windowID {
            sharedWindowFrameOwnedByExtension = false // a new pick: the Host snapshots its frame
            originalWindowFrame = nil
        } // the same one again (a redial): its own size is the one from before the first pick
        singleWindowID = window.windowID
        sharedAXWindow = nil
        var frame: CGRect?
        // The pick must be the frontmost window, whatever ScreenCaptureKit
        // says: input maps through SCREEN coordinates, so a window that is
        // hidden, minimized or only covered would stream pixels (the
        // desktop-independent filter captures it anyway) while routing clicks
        // and scrolls to whatever sits over its frame. `isOnScreen` is true
        // for a window wholly behind another (live: ChatGPT picked
        // behind another window streamed while every tap, click and scroll
        // went to the window in front, 0 Kbps for 24 s). Unhide/activate
        // before AX resolution so the element lookup and frame snapshot see
        // the live window.
        if let pid = window.owningApplication?.processID,
           let app = NSRunningApplication(processIdentifier: pid) {
            if app.isHidden { app.unhide() }
            app.activate(options: [])
        }
        // Cache the AX element + snapshot the original frame ONCE, before any
        // resize (for restoring it on disconnect and for reliable later drives).
        sharedAXWindow = axWindow(for: window)
        if let ax = sharedAXWindow {
            var minimized: CFTypeRef?
            if AXUIElementCopyAttributeValue(ax, kAXMinimizedAttribute as CFString, &minimized) == .success,
               (minimized as? Bool) == true {
                AXUIElementSetAttributeValue(ax, kAXMinimizedAttribute as CFString, kCFBooleanFalse)
            }
            AXUIElementPerformAction(ax, kAXRaiseAction as CFString)
            frame = axFrame(ax)
            if originalWindowFrame == nil, !sharedWindowFrameOwnedByExtension { originalWindowFrame = frame }
        }
        let scale = CGFloat(filter.pointPixelScale)
        let pw = max(2, Int(filter.contentRect.width * scale)) & ~1
        let ph = max(2, Int(filter.contentRect.height * scale)) & ~1
        lastFilter = filter
        // Input/cursor map through the window's SCREEN origin. A desktop-
        // independent window filter's contentRect.origin is content-relative
        // (~0,0), which would send clicks to the screen corner and keep the
        // cursor out of frame — use the AX (or SCWindow) screen frame instead.
        let origin = frame?.origin ?? window.frame.origin
        onStatus("sharing window \(window.windowID)")
        restartCapture(pixelWidth: pw, pixelHeight: ph, pointScale: scale,
                       origin: origin, inSession: true)
    }

    /// Viewer window-chrome action (main thread). Fullscreen/resize drive the
    /// real host window via Accessibility; endSession reverts to full display.
    private func handleWindowControl(_ action: UInt8, width: Int, height: Int) {
        // Home is the person's own, also while their agent is paused: only a viewer that may just watch loses it.
        let agentAsks = action == WindowAction.endSession ? agentAccess.sessionIsAgent : agentAccess.agentDriving
        if let denial = agentAccess.admit(agentInput: agentAsks) {
            agentAudit.denied("window control", denial.reason)
            if action == WindowAction.endSession, singleWindowID != 0, denial == .viewOnly {
                disconnectRevokedViewer(status: "viewer disconnected after leaving a shared window")
            }
            return
        }
        if action == WindowAction.endSession { revertToDisplay(); return }
        refreshScreenLockState()
        guard !isScreenLockedNow else { return }
        guard singleWindowID != 0,
              let window = enumeratedWindows.first(where: { $0.windowID == singleWindowID }) else { return }
        switch action {
        case WindowAction.fullscreen: toggleFullscreen(window)
        case WindowAction.resize: resizeHostWindow(window, toPoints: CGSize(width: width, height: height))
        default: break
        }
    }

    private func revertToDisplay(reason: String = "returned to full display") {
        guard singleWindowID != 0 || savedDisplayFilter != nil else { return }
        restoreSharedWindowFrame() // put the host window back the way we found it
        singleWindowID = 0
        sharedAXWindow = nil
        originalWindowFrame = nil
        guard let display = savedDisplayFilter else {
            onStatus(reason)
            noteCaptureTargetChanged() // `lastFilter` stays, and the extensions must hear the window was let go of
            if isRunning { capture.retryNow() }
            return
        }
        savedDisplayFilter = nil
        lastFilter = display
        let scale = CGFloat(display.pointPixelScale)
        let pw = max(2, Int(display.contentRect.width * scale)) & ~1
        let ph = max(2, Int(display.contentRect.height * scale)) & ~1
        onStatus(reason)
        restartCapture(pixelWidth: pw, pixelHeight: ph, pointScale: scale,
                       origin: display.contentRect.origin, inSession: true)
    }

    /// Toggle the shared window's full-screen state via Accessibility, then
    /// re-capture at the settled geometry (fullscreen animates, so read the AX
    /// frame after a short delay). Best-effort — some windows have no
    /// AXFullScreen.
    private func toggleFullscreen(_ window: SCWindow) {
        guard ensureAccessibility(), let ax = sharedAX(for: window) else {
            onStatus("fullscreen: no accessible window"); return
        }
        var cur: AnyObject?
        let has = AXUIElementCopyAttributeValue(ax, "AXFullScreen" as CFString, &cur) == .success
        let target = !((cur as? Bool) ?? false)
        let r = AXUIElementSetAttributeValue(ax, "AXFullScreen" as CFString, target as CFTypeRef)
        onStatus(r == .success && has ? "window fullscreen → \(target)" : "window does not support fullscreen")
        let boxed = UnsafeSendableBox((window, ax))
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.6) { [weak self] in
            self?.recaptureShared(boxed.value.0, ax: boxed.value.1)
        }
    }

    private func resizeHostWindow(_ window: SCWindow, toPoints size: CGSize) {
        guard size.width >= 1, size.height >= 1 else { return }
        guard ensureAccessibility() else {
            onStatus("resize needs \(HostPermissions.PaneName.deviceControl) — allow \(HostPermissions.PaneName.thisApp) in System Settings › Privacy & Security"); return
        }
        guard let ax = sharedAX(for: window) else {
            onStatus("resize: couldn't locate the window via Accessibility"); return
        }
        var s = size
        guard let v = AXValueCreate(.cgSize, &s) else { return }
        AXUIElementSetAttributeValue(ax, kAXSizeAttribute as CFString, v)
        onStatus("window resize → \(Int(size.width))×\(Int(size.height)) pt")
        let boxed = UnsafeSendableBox((window, ax))
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.05) { [weak self] in
            self?.recaptureShared(boxed.value.0, ax: boxed.value.1)
        }
    }

    /// Rebuild the window capture at the window's current AX geometry (after a
    /// fullscreen/resize) so the streamed pixels stay 1:1, not scaled into a
    /// stale output size.
    private func recaptureShared(_ window: SCWindow, ax: AXUIElement) {
        guard !isScreenLockedNow, singleWindowID == window.windowID, let f = axFrame(ax) else { return }
        let scale = CGFloat(SCContentFilter(desktopIndependentWindow: window).pointPixelScale)
        let pw = max(2, Int(f.size.width * scale)) & ~1
        let ph = max(2, Int(f.size.height * scale)) & ~1
        guard pw != captureWidth || ph != captureHeight else { return }
        restartCapture(pixelWidth: pw, pixelHeight: ph, pointScale: scale, origin: f.origin, inSession: true)
    }

    /// Cached AX element for the shared window (re-matches once if we didn't
    /// have Accessibility at pick time). AXUIElement refs stay valid for the
    /// window's lifetime, so caching survives resizes that stale the frame.
    private func sharedAX(for window: SCWindow) -> AXUIElement? {
        if sharedAXWindow == nil {
            sharedAXWindow = axWindow(for: window)
            // Not once an extension sized it: that frame isn't the window's own.
            if originalWindowFrame == nil, !sharedWindowFrameOwnedByExtension, let ax = sharedAXWindow {
                originalWindowFrame = axFrame(ax)
            }
        }
        return sharedAXWindow
    }

    /// Restore the shared window to the size/position it had before we
    /// resized it, on disconnect/endSession (mirrors the display-mode restore).
    private func restoreSharedWindowFrame() {
        sharedWindowFrameOwnedByExtension = false
        guard let ax = sharedAXWindow, let frame = originalWindowFrame else { return }
        var pos = frame.origin
        var size = frame.size
        if let p = AXValueCreate(.cgPoint, &pos) {
            AXUIElementSetAttributeValue(ax, kAXPositionAttribute as CFString, p)
        }
        if let s = AXValueCreate(.cgSize, &size) {
            AXUIElementSetAttributeValue(ax, kAXSizeAttribute as CFString, s)
        }
        onStatus("restored window to \(Int(size.width))×\(Int(size.height)) pt")
        sharedAXWindow = nil
        originalWindowFrame = nil
    }

    /// Best AX window match for an SCWindow: same owning app, frame closest to
    /// the SCWindow's (no private CGWindowID→AX bridge; frame match is stable
    /// enough for the chrome actions).
    private func axWindow(for window: SCWindow) -> AXUIElement? {
        guard let pid = window.owningApplication?.processID else { return nil }
        let app = AXUIElementCreateApplication(pid)
        // A hung app must not stall main: every later call on the element it gives back
        // (the cached shared window's) keeps its own timeout too.
        AXUIElementSetMessagingTimeout(app, Self.windowAXTimeoutSeconds)
        var value: AnyObject?
        guard AXUIElementCopyAttributeValue(app, kAXWindowsAttribute as CFString, &value) == .success,
              let axWindows = value as? [AXUIElement] else { return nil }
        let target = window.frame
        var best: AXUIElement?
        var bestDist = CGFloat.greatestFiniteMagnitude
        for candidate in axWindows {
            AXUIElementSetMessagingTimeout(candidate, Self.windowAXTimeoutSeconds)
            guard let frame = axFrame(candidate) else { continue }
            let d = abs(frame.origin.x - target.origin.x) + abs(frame.origin.y - target.origin.y)
                  + abs(frame.size.width - target.size.width) + abs(frame.size.height - target.size.height)
            if d < bestDist { bestDist = d; best = candidate }
        }
        return best
    }

    private func axFrame(_ ax: AXUIElement) -> CGRect? {
        var posVal: AnyObject?
        var sizeVal: AnyObject?
        guard AXUIElementCopyAttributeValue(ax, kAXPositionAttribute as CFString, &posVal) == .success,
              AXUIElementCopyAttributeValue(ax, kAXSizeAttribute as CFString, &sizeVal) == .success,
              let pv = posVal, CFGetTypeID(pv) == AXValueGetTypeID(),
              let sv = sizeVal, CFGetTypeID(sv) == AXValueGetTypeID()
        else { return nil }
        var pos = CGPoint.zero
        var size = CGSize.zero
        AXValueGetValue(pv as! AXValue, .cgPoint, &pos)
        AXValueGetValue(sv as! AXValue, .cgSize, &size)
        return CGRect(origin: pos, size: size)
    }

    /// A switched display restores 10 s after the last viewer leaves — the
    /// grace covers geometry-negotiation and flaky-radio reconnect cycles
    /// (an eager restore would undo the switch mid-handshake). Restoring
    /// also re-opens geometry negotiation for the next session.
    /// Main thread. Puts the display (or the shared window) back the way it
    /// was: at once when the viewer left on purpose (`clean`), else after a
    /// grace in which a dropped connection can come back.
    private func scheduleDisplayRestore(clean: Bool) {
        let grace = clean ? 0 : 5
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            // Single-window mode: after the grace (a transient reconnect cancels
            // it), put the shared window back to its original frame and revert
            // capture to the full display for the next session.
            if self.singleWindowID != 0 || self.originalWindowFrame != nil {
                self.pendingDisplayRestore?.cancel()
                self.onStatus(grace == 0 ? "viewer gone — restoring window" : "viewer gone — restoring window in \(grace)s")
                let work = DispatchWorkItem { [weak self] in
                    guard let self else { return }
                    self.restoreSharedWindowFrame()
                    if let display = self.savedDisplayFilter {
                        self.singleWindowID = 0
                        self.savedDisplayFilter = nil
                        self.lastFilter = display
                        let scale = CGFloat(display.pointPixelScale)
                        let pw = max(2, Int(display.contentRect.width * scale)) & ~1
                        let ph = max(2, Int(display.contentRect.height * scale)) & ~1
                        self.restartCapture(pixelWidth: pw, pixelHeight: ph, pointScale: scale,
                                            origin: display.contentRect.origin)
                    }
                }
                self.pendingDisplayRestore = work
                DispatchQueue.main.asyncAfter(deadline: .now() + Double(grace), execute: work)
                return
            }
            // Restore after ANY geometry change — a display switch (Client
            // Resolution) OR a capture downscale (Scale). The latter leaves no
            // originalDisplayMode but still needs the capture rebuilt at native
            // (otherwise a Scale session leaves the capture at, say, 2940×1652
            // for the next Native session to inherit).
            guard self.captureModified else { return }
            self.pendingDisplayRestore?.cancel()
            self.pendingDisplayRestore = nil
            if grace == 0 {
                self.restoreToNative(status: "viewer gone — display/capture restored to native")
                return
            }
            self.onStatus("viewer gone — restoring in \(grace)s")
            let work = DispatchWorkItem { [weak self] in
                self?.restoreToNative(status: "display/capture restored to native")
            }
            self.pendingDisplayRestore = work
            DispatchQueue.main.asyncAfter(deadline: .now() + Double(grace), execute: work)
        }
    }

    /// Main thread. Undo a display switch / capture downscale and rebuild
    /// the capture at the native display size.
    private func restoreToNative(status: String) {
        pendingDisplayRestore?.cancel()
        pendingDisplayRestore = nil
        guard isRunning, captureModified else { return }
        let hadVirtual = virtualDisplay != nil
        restoreDisplayMode()      // no-op if only the capture was scaled
        geometrySettled = false
        captureModified = false
        lastScaleRequest = nil
        autoScaledDown = false    // native rebuild clears the rung
        extensionScaled = nil     // and a `setCaptureScale` scale
        autoScaleFull = nil
        encodeQueue.async { [weak self] in self?.autoScaleRecovery = nil }
        onStatus(status)
        // The physical display's mode and bounds settle a moment after a
        // virtual display goes away.
        if hadVirtual {
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { [weak self] in
                self?.restartCaptureAtNativeSize()
            }
        } else {
            restartCaptureAtNativeSize()
        }
    }

    /// Main thread. Rebuild the capture at the shared display's current mode.
    private func restartCaptureAtNativeSize() {
        guard isRunning else { return }
        let display = physicalDisplay
        let bounds = CGDisplayBounds(display)
        guard let mode = CGDisplayCopyDisplayMode(display) else { return }
        restartCapture(pixelWidth: mode.pixelWidth,
                       pixelHeight: mode.pixelHeight,
                       pointScale: CGFloat(mode.pixelWidth) / bounds.width,
                       origin: bounds.origin)
    }

    // MARK: - Virtual display (viewer's "Virtual Display" connect option)

    /// Main thread. geoMode 4: share a display made at the viewer's size.
    private func applyVirtualDisplay(widthPoints: Int, heightPoints: Int, scale: Int) {
        let s = max(1, min(2, scale))
        // Points may be odd at 2× (pixels are even either way): rounding a
        // 1470×923 full screen down to 922 would leave a 1 pt gap.
        var w = max(320, min(widthPoints, TileGrid.maxDimension / s))
        var h = max(200, min(heightPoints, TileGrid.maxDimension / s))
        if s == 1 { w &= ~1; h &= ~1 }
        if let vd = virtualDisplay, vd.widthPoints == w, vd.heightPoints == h, vd.scale == s,
           vd.isMirrored, vd.isInMode, captureWidth == w * s, captureHeight == h * s {
            captureModified = true
            onStatus("resize: virtual display already \(w)×\(h) — re-offering final")
            reofferGeometryFinal()
            return
        }
        // The viewer's window changed size: resize in place — same display,
        // mirroring kept, no teardown blink.
        if let vd = virtualDisplay, vd.scale == s, vd.resize(widthPoints: w, heightPoints: h) {
            captureModified = true
            appliedDisplaySize = (w, h)
            // Mirroring set up for the old size keeps the physical display
            // at it, and the desktop with it: the Dock would stay laid out
            // for 1470×923 on a 1382×763 display — below its bottom edge.
            // Un-mirror now; sharing re-mirrors once the new mode is in.
            vd.mirror(false)
            onStatus("virtual display → \(w)×\(h)")
            shareVirtualDisplayWhenReady(vd, attempt: 0)
            return
        }
        // Start from the plain physical display: undo a Client Resolution
        // switch or an older virtual display.
        let hadVirtual = virtualDisplay != nil
        restoreDisplayMode()
        if hadVirtual {
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { [weak self] in
                self?.applyVirtualDisplay(widthPoints: widthPoints, heightPoints: heightPoints, scale: scale)
            }
            return
        }
        guard let vd = VirtualDisplay.make(widthPoints: w, heightPoints: h, scale: s) else {
            onStatus("virtual display unavailable — using Client Resolution")
            applyResize(mode: Int(GeometryMode.clientResolution), widthPoints: widthPoints,
                        heightPoints: heightPoints, scale: scale)
            return
        }
        if physicalFilter == nil { physicalFilter = lastFilter }
        virtualDisplay = vd
        captureModified = true
        appliedDisplaySize = (w, h)
        appliedDisplayMode = nil
        onStatus("virtual display \(w)×\(h) @\(s)x created (id \(vd.displayID))")
        shareVirtualDisplayWhenReady(vd, attempt: 0)
    }

    /// Main thread: once the display is online, mirror the physical
    /// displays to it and move the capture onto it.
    private func shareVirtualDisplayWhenReady(_ vd: VirtualDisplay, attempt: Int) {
        guard isRunning, virtualDisplay === vd else { return }
        let retry = { [weak self] in
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.1) {
                self?.shareVirtualDisplayWhenReady(vd, attempt: attempt + 1)
            }
        }
        guard attempt < 30 else { // ~3 s
            onStatus("virtual display never came up — using Client Resolution")
            tearDownVirtualDisplay()
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { [weak self] in
                self?.applyResize(mode: Int(GeometryMode.clientResolution), widthPoints: vd.widthPoints,
                                  heightPoints: vd.heightPoints, scale: vd.scale)
            }
            return
        }
        guard vd.isOnline, vd.selectMode() else { retry(); return }
        if !vd.isMirrored { vd.mirror(true) }
        Task { @MainActor in
            let content = try? await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: false)
            guard self.isRunning, self.virtualDisplay === vd else { return }
            guard let display = content?.displays.first(where: { $0.displayID == vd.displayID }) else {
                // ScreenCaptureKit lists a new display a beat later.
                try? await Task.sleep(for: .milliseconds(100))
                self.shareVirtualDisplayWhenReady(vd, attempt: attempt + 1)
                return
            }
            self.lastFilter = self.displayFilter(display, content: content)
            let bounds = CGDisplayBounds(vd.displayID)
            self.onStatus("virtual display \(vd.widthPoints)×\(vd.heightPoints) online"
                          + (vd.isMirrored ? ", desktop mirrored to it" : " (mirroring refused)") + " — sharing it")
            self.restartCapture(pixelWidth: vd.widthPoints * vd.scale, pixelHeight: vd.heightPoints * vd.scale,
                                pointScale: CGFloat(vd.scale), origin: bounds.origin, inSession: true)
            self.onStatus("virtual display active \(vd.widthPoints)×\(vd.heightPoints)@\(vd.scale)x "
                          + "@ \(Int(vd.activeRefreshRate.rounded())) Hz (capture \(self.configuredCaptureFPS) fps)")
        }
    }

    /// Main thread. Unmirror, drop the display, point capture back at the
    /// physical display (the caller rebuilds the capture).
    private func tearDownVirtualDisplay() {
        guard let vd = virtualDisplay else { return }
        vd.mirror(false)
        virtualDisplay = nil // releasing it removes the display
        if let physicalFilter { lastFilter = physicalFilter }
        physicalFilter = nil
        appliedDisplaySize = nil
        onStatus("virtual display removed")
    }

    private func restoreDisplayMode() {
        tearDownVirtualDisplay()
        appliedDisplaySize = nil
        appliedDisplayMode = nil
        if let original = originalDisplayMode {
            setDisplayMode(original, on: physicalDisplay)
            originalDisplayMode = nil
        }
    }

    /// Reliable display-mode switch via a configuration transaction. Bare
    /// CGDisplaySetDisplayMode silently no-ops in some contexts (a
    /// down-switch can take while the delayed restore does not); the
    /// begin/configure/complete transaction applies deterministically.
    @discardableResult
    private func setDisplayMode(_ mode: CGDisplayMode, on display: CGDirectDisplayID) -> Bool {
        var config: CGDisplayConfigRef?
        guard CGBeginDisplayConfiguration(&config) == .success, let config else { return false }
        CGConfigureDisplayWithDisplayMode(config, display, mode, nil)
        // .forAppOnly: the system reverts the mode when this process exits —
        // including a crash or force-quit. `.permanently` would leave the
        // user's monitor at the viewer's resolution across logout and
        // reboot whenever the graceful restore path didn't run.
        return CGCompleteDisplayConfiguration(config, .forAppOnly) == .success
    }

    /// Follow the viewer's pause/resume hint (called on encodeQueue via the
    /// engine hook): 1 fps while paused, `configuredCaptureFPS` otherwise.
    private func applyCaptureRate(paused: Bool) {
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            self.capture.setFrameRate(paused ? CaptureRate.occluded : self.configuredCaptureFPS)
        }
    }

    /// Clean-benchmark recording: arm after `delay` (menu closed, screen
    /// settled), auto-stop after `duration` — the recorder never captures
    /// its own UI being operated (the stop menu's vibrancy blur can be 71 %
    /// of a typing trace's changes).
    func timedRecording(delaySeconds: Double = 5, durationSeconds: Double = 30) {
        onStatus("timed recording: starts in \(Int(delaySeconds)) s, runs \(Int(durationSeconds)) s — hands off the menu bar")
        encodeQueue.asyncAfter(deadline: .now() + delaySeconds) { [weak self] in
            guard let self else { return }
            self.recordingArmed = true
            DispatchQueue.main.async {
                self.isRecording = true
                if self.isListening && !self.isRunning { self.beginCapture() }
            }
            self.onStatus("⏺ timed recording started")
            self.encodeQueue.asyncAfter(deadline: .now() + durationSeconds) { [weak self] in
                guard let self, self.recordingArmed || self.recorder != nil else { return }
                self.recordingArmed = false
                DispatchQueue.main.async {
                    self.isRecording = false
                    self.stopCaptureIfIdle()
                }
                self.closeRecorder(status: self.recorder != nil
                    ? "⏹ timed recording done — trace saved: \(self.recordName)"
                    : "⏹ timed recording done (no frames)")
            }
        }
    }

    func toggleRecording() {
        let arming = !isRecording
        isRecording = arming
        if arming && isListening && !isRunning { beginCapture() } // a trace needs frames, viewer or not
        encodeQueue.async { [self] in
            recordingArmed = arming
            if arming {
                onStatus("recording armed — waiting for frames (move the cursor)")
            } else {
                closeRecorder(status: recorder != nil ? "trace saved: \(recordName)" : "recording cancelled")
            }
        }
        if !arming && transport == nil { stopCaptureIfIdle() }
    }

    /// encodeQueue only. `status` once the capture is compressed into its trace.
    private func closeRecorder(status: String) {
        guard let recorder, let raw = recordRaw else {
            onStatus(status)
            return
        }
        onStatus("compressing \(recordName) (\(recorder.frameCount) frames)")
        self.recorder = nil
        recordRaw = nil
        compressTrace(raw, status: status)
    }

    /// A raw capture into its trace, on `traceQueue`.
    private func compressTrace(_ raw: URL, status: String) {
        let encodeQueue = encodeQueue
        traceQueue.async { [self] in
            let trace = raw.deletingPathExtension().appendingPathExtension("scap")
            let result = Result { try ScapRaw.finish(raw: raw, to: trace) }
            encodeQueue.async { [self] in
                switch result {
                case .success: onStatus(status)
                case let .failure(error): onStatus("trace compression failed, raw capture kept (\(raw.lastPathComponent)): \(error)")
                }
            }
        }
    }

    /// Finishes the captures an earlier run was stopped in the middle of (a quit while compressing,
    /// a crash): they're in the traces folder as raw files.
    func recoverInterruptedTraces() {
        for raw in ScapRaw.leftovers(in: AppPaths.dataDirectory.appendingPathComponent("traces")) {
            onStatus("compressing \(raw.lastPathComponent), left from an earlier run")
            compressTrace(raw, status: "trace saved: \(raw.deletingPathExtension().lastPathComponent).scap")
        }
    }

    // MARK: - Frames (capture's latest slot → encodeQueue)

    private func drain() {
        guard let taken = slot.take(), acceptsFrames else { return }
        let sampleBuffer = taken.buffer
        guard let pixelBuffer = CMSampleBufferGetImageBuffer(sampleBuffer) else { return }
        CVPixelBufferLockBaseAddress(pixelBuffer, .readOnly)
        defer { CVPixelBufferUnlockBaseAddress(pixelBuffer, .readOnly) }
        guard let base = CVPixelBufferGetBaseAddress(pixelBuffer) else { return }
        let width = CVPixelBufferGetWidth(pixelBuffer)
        let height = CVPixelBufferGetHeight(pixelBuffer)
        let bytesPerRow = CVPixelBufferGetBytesPerRow(pixelBuffer) // padded — stride-aware everywhere
        let frame = UnsafeRawBufferPointer(start: base, count: bytesPerRow * height)
        var rects = dirtyRects(from: sampleBuffer, width: width, height: height)
        if taken.overflowed || taken.generation != frameGeneration {
            // The new stream's damage does not describe the previous stream's picture.
            rects = nil
        } else if rects != nil {
            for attachments in taken.superseded {
                guard let more = dirtyRects(attachments: attachments, width: width, height: height) else {
                    rects = nil
                    break
                }
                rects! += more
            }
        }
        supersededFrames += taken.superseded.count
        let nowUS = MonotonicClock.nowUS
        // capture_ts (§3.3): SCK's presentation timestamp rides the host-time
        // clock — the same monotonic domain as MonotonicClock — so loopback
        // glass-to-glass includes SCK-internal and latest-slot latency.
        let pts = sampleBuffer.presentationTimeStamp
        let captureUS = pts.isValid && pts.seconds > 0 ? UInt64(pts.seconds * 1_000_000) : nowUS

        // Heartbeat: makes "is capture alive?" and rect-hint health visible.
        frameCount += 1
        if rects != nil { framesWithRects += 1 }
        // Damage keeps the gateway keep-awake from its idle sleep.
        if let rects, !rects.isEmpty { keepAwake.noteActivity() }
        if frameCount == 1 || frameCount % 120 == 0 {
            let recording = recorder != nil ? ", recording \(recordName) (\(recorder!.frameCount) frames)" : ""
            onStatus("capturing \(width)×\(height) — \(frameCount) frames, rects on \(framesWithRects), "
                     + "superseded \(supersededFrames)\(recording)")
        }

        guard slot.isCurrent(taken.generation) else { return }
        frameWidth = width
        frameHeight = height
        frameGeneration = taken.generation
        if engineAwaitsFrame != nil, engine == nil {
            // The session's first frame (capture started as its viewer connected): the
            // engine at the size capture delivers, its HELLO now if the transport is up —
            // unless a fast cold connect holds it for the viewer's geometry, which
            // keeps the frame in case the screen then goes still.
            if earlyGate.admits(width: width, height: height, nowUS: nowUS) {
                makeAwaitedEngine(width: width, height: height)
            } else {
                heldFrame = (sampleBuffer, taken.generation)
                heldFrameUS = nowUS
                heldFrameCaptureUS = captureUS
            }
        }
        record(frame: frame, bytesPerRow: bytesPerRow, width: width, height: height,
               rects: rects ?? [], nowUS: captureUS)
        guard let engine, engine.grid.width == width, engine.grid.height == height,
              slot.isCurrent(taken.generation) else { return }
        changeHotspots.note(rects, verdict: lastRectsVerdict) // only while a session reports (bounded tally)
        // Before the tick, so the previous surface is ScreenCaptureKit's again meanwhile: a tick
        // longer than a frame would otherwise leave it one free buffer of three.
        lastFrame = (sampleBuffer, taken.generation)
        lastFrameCaptureUS = captureUS
        encodeTick(engine, frame: frame, bytesPerRow: bytesPerRow, dirtyRects: rects, nowUS: nowUS)
        lastCaptureUS = nowUS
    }

    /// encodeQueue: an encode tick of `lastFrame`'s pixels, and whether it left work (`tickLeftWork`).
    /// `retained`: they were ticked before (`HostEngine.encodeTick`'s `retainedFrameDrain`).
    private func encodeTick(_ engine: HostEngine, frame: UnsafeRawBufferPointer, bytesPerRow: Int,
                            dirtyRects: [DirtyRect]?, nowUS: UInt64, retained: Bool = false) {
        let skipped = engine.stats.batchesDropped, sent = engine.stats.tilesSent
        engine.encodeTick(frame: frame, bytesPerRow: bytesPerRow, dirtyRects: dirtyRects,
                          captureTimestampUS: lastFrameCaptureUS, nowUS: nowUS, retainedFrameDrain: retained)
        tickLeftWork = engine.state != .running || engine.stats.batchesDropped != skipped
            || engine.stats.lastTickQualifiedTiles > engine.stats.tilesSent - sent
        lastEncodeTickUS = nowUS
        reportTelemetry(engine, nowUS: nowUS)
    }

    /// encodeQueue only (the session's timer). Position rides the control tunnel —
    /// measured to stay snappy even with the datagram path saturated — so
    /// the composited pointer moves at control latency, ahead of frames.
    /// The first time after HELLO_OK it settles who draws the pointer: a viewer that didn't take the
    /// `cursor` cap (an older one, an agent, `--burned-cursor`) gets it in the pixels.
    private func publishCursorState(_ engine: HostEngine, nowUS: UInt64) {
        guard engine.state == .running, let transport = sessionTransport else { return }
        if !cursorModeChosen {
            cursorModeChosen = true
            let metadata = engine.cursorNegotiated
            onMain(forSessionOn: transport) { metadata ? self.enableCursorMetadata() : self.burnInCursor() }
        }
        guard engine.cursorNegotiated else { return }
        guard let loc = CGEvent(source: nil)?.location else { return }
        let scale = mappingScale
        let x = Int((loc.x - contentOrigin.x) * scale)
        let y = Int((loc.y - contentOrigin.y) * scale)
        let visible = x >= 0 && y >= 0
            && x < frameWidth && y < frameHeight
        if x != lastCursorX || y != lastCursorY || visible != lastCursorVisible {
            lastCursorX = x
            lastCursorY = y
            lastCursorVisible = visible
            lastPointerMoveUS = nowUS
            engine.publishCursor(x: max(0, x), y: max(0, y), visible: visible)
        }
    }

    /// Main thread: whether the pointer is drawn into the pixels. A change drops the still screen's
    /// frame (`lastFrame`), whose pixels have it the old way; the stream's next one replaces it.
    private func setCaptureShowsCursor(_ shows: Bool) {
        guard capture.setShowsCursor(shows) else { return }
        encodeQueue.async { [weak self] in self?.lastFrame = nil }
    }

    /// Main thread: the viewer draws no pointer of its own.
    private func burnInCursor() {
        cursorImageTimer?.invalidate(); cursorImageTimer = nil
        setCaptureShowsCursor(true)
        onStatus("cursor in the pixels (the viewer takes no cursor metadata)")
    }

    /// Main thread: keep the pointer out of the pixels and start following
    /// the system cursor image (30 Hz + dedupe — shape changes are rare).
    private func enableCursorMetadata() {
        setCaptureShowsCursor(false)
        onStatus("cursor-as-metadata active (showsCursor off"
                 + (NSCursor.currentSystem == nil ? "; no system cursor image, sending the arrow)" : ")"))
        // Fresh session: forget the last-sent shape so the initial publish
        // below actually ships (the hash dedupe is per-connection state).
        lastCursorImageHash = 0
        lastCursorImageSend = .distantPast
        // 30 Hz poll, send-on-change: frequency costs only a tiny hash check —
        // bytes ship solely when the shape changes, so shape latency drops to
        // ≤33 ms with ~zero steady-state bandwidth. The min-send interval is
        // the safety valve against a pathologically flapping shape.
        cursorImageTimer?.invalidate()
        cursorImageTimer = Timer.scheduledTimer(withTimeInterval: 1.0 / 30.0, repeats: true) { [weak self] _ in
            self?.publishCursorImageIfChanged()
        }
        publishCursorImageIfChanged()
    }

    /// Main thread. NSCursor.currentSystem tracks the system-wide pointer.
    private func publishCursorImageIfChanged() {
        // NSCursor.currentSystem is on its way out ("will always be nil in a
        // future version of macOS", SDK 27) with no replacement for reading
        // the system cursor's image. Without one the viewer gets the standard
        // arrow, once: it draws the pointer, and has no shape for it yet.
        // (Not NSCursor.current: that is THIS app's cursor, not the one on
        // screen.)
        guard let cursor = NSCursor.currentSystem ?? (lastCursorImageHash == 0 ? .arrow : nil) else { return }
        let image = cursor.image
        guard image.size.width > 0, image.size.height > 0 else { return }
        // Pick the sharpest wire-valid bitmap up to 2× (system cursors also carry
        // 5×/10× Accessibility-zoom reps that exceed CURSOR_IMAGE's scale ≤ 4 bound).
        let bitmapReps = image.representations.compactMap { $0 as? NSBitmapImageRep }
        let rep: NSBitmapImageRep
        let w: Int
        let h: Int
        let scale: Int
        if let choice = CursorImageSelection.pick(
            pointWidth: image.size.width,
            representations: bitmapReps.map { ($0.pixelsWide, $0.pixelsHigh) }
        ) {
            rep = bitmapReps[choice.index]
            w = choice.width
            h = choice.height
            scale = choice.scale
        } else if let fallback = bitmapReps.max(by: { $0.pixelsWide < $1.pixelsWide }) ?? tiffRep(of: image),
                  let target = CursorImageSelection.fallbackTargetSize(pointSize: image.size) {
            rep = fallback
            w = target.width
            h = target.height
            scale = target.scale
        } else {
            return
        }
        var bgra = [UInt8](repeating: 0, count: w * h * 4)
        let ok = bgra.withUnsafeMutableBytes { buf -> Bool in
            guard let ctx = CGContext(data: buf.baseAddress, width: w, height: h,
                                      bitsPerComponent: 8, bytesPerRow: w * 4,
                                      space: CGColorSpace(name: CGColorSpace.sRGB)!,
                                      bitmapInfo: CGImageAlphaInfo.premultipliedFirst.rawValue
                                        | CGBitmapInfo.byteOrder32Little.rawValue),
                  let cg = rep.cgImage else { return false }
            ctx.draw(cg, in: CGRect(x: 0, y: 0, width: w, height: h))
            return true
        }
        guard ok else { return }
        let hx = Int((cursor.hotSpot.x * CGFloat(w) / image.size.width).rounded())
        let hy = Int((cursor.hotSpot.y * CGFloat(h) / image.size.height).rounded())
        var hasher = Hasher()
        hasher.combine(w)
        hasher.combine(h)
        hasher.combine(scale)
        hasher.combine(hx)
        hasher.combine(hy)
        hasher.combine(bgra)
        let hash = hasher.finalize()
        guard hash != lastCursorImageHash,
              Date().timeIntervalSince(lastCursorImageSend) > 0.05 else { return }
        lastCursorImageHash = hash
        lastCursorImageSend = Date()
        encodeQueue.async { [weak self, bgra] in
            self?.engine?.publishCursorImage(width: w, height: h, hotspotX: hx, hotspotY: hy,
                                             scale: scale, bgra: bgra)
        }
    }

    private func tiffRep(of image: NSImage) -> NSBitmapImageRep? {
        guard let tiff = image.tiffRepresentation else { return nil }
        return NSBitmapImageRep(data: tiff)
    }

    /// encodeQueue only. Synthetic encode tick from the retained frame while
    /// captures are quiet but the engine still has deliverable work. A full
    /// scan (`dirtyRects: nil`) on purpose: `[]` (no damage since the last
    /// capture) would be as true of the retained frame, but the scan also
    /// re-volunteers any differing tile no owed queue holds.
    private func drainPendingWhileStatic(nowUS: UInt64) {
        guard let engine, engine.state == .running,
              nowUS &- lastCaptureUS > 100_000,          // captures have gone quiet
              nowUS &- lastSyntheticTickUS > 33_000,     // ~30 Hz drain cadence
              engine.stats.lastTickQualifiedTiles > 0
                || engine.pendingRepaintTiles > 0
                || engine.openBatchCount > 0 else { return }
        drainRetainedFrame(engine, nowUS: nowUS)
    }

    /// encodeQueue: an ACK just freed a batch slot. What was waiting for one — the capture the last
    /// tick skipped, tiles it held back, owed repaints — goes now from the retained frame, not with
    /// the next capture or, the screen gone still, after `drainPendingWhileStatic`'s 100 ms.
    ///
    /// One wake at a time, behind whatever control came with the ACK, and never within
    /// `eventDrainSpacingUS` of the last tick: a storm of ACKs costs one scan, and the governor
    /// (encode duty: a tick's time over the interval before it) doesn't read a scan right behind
    /// another tick as a Host out of CPU. Not while a video region is live: it carried a skipped
    /// tick's damage itself, and counts its quiet in ticks.
    private func wakeDrain(_ engine: HostEngine) {
        guard Self.eventDrain, !drainWakePending, drainAwaitsSlot(engine) else { return }
        drainWakePending = true
        let sinceUS = MonotonicClock.nowUS &- lastEncodeTickUS
        let waitUS = sinceUS < Self.eventDrainSpacingUS ? Self.eventDrainSpacingUS - sinceUS : 0
        encodeQueue.asyncAfter(deadline: .now() + .microseconds(Int(waitUS))) { [weak self] in
            guard let self else { return }
            self.drainWakePending = false
            // (a capture may have taken the work, or the slot, meanwhile)
            guard let engine = self.engine, self.drainAwaitsSlot(engine) else { return }
            self.drainRetainedFrame(engine, nowUS: MonotonicClock.nowUS)
        }
    }

    /// Off with `GLASSACT_EVENT_DRAIN=0`, for an A/B.
    private static let eventDrain = ProcessInfo.processInfo.environment["GLASSACT_EVENT_DRAIN"] != "0"
    private static let eventDrainSpacingUS: UInt64 = 4_000

    /// encodeQueue: work waits (`wakeDrain`) and a batch slot is free for it.
    private func drainAwaitsSlot(_ engine: HostEngine) -> Bool {
        engine.state == .running && engine.openBatchCount < 2 && engine.activeVideoRegionCount == 0
            && (tickLeftWork || engine.pendingRepaintTiles > 0)
    }

    /// encodeQueue: an encode tick from the retained frame, stamped with its own capture time.
    private func drainRetainedFrame(_ engine: HostEngine, nowUS: UInt64) {
        guard let retained = lastFrame, slot.isCurrent(retained.generation),
              let pixelBuffer = CMSampleBufferGetImageBuffer(retained.buffer) else { return }
        lastSyntheticTickUS = nowUS
        CVPixelBufferLockBaseAddress(pixelBuffer, .readOnly)
        defer { CVPixelBufferUnlockBaseAddress(pixelBuffer, .readOnly) }
        guard let base = CVPixelBufferGetBaseAddress(pixelBuffer) else { return }
        let height = CVPixelBufferGetHeight(pixelBuffer)
        let bytesPerRow = CVPixelBufferGetBytesPerRow(pixelBuffer)
        let frame = UnsafeRawBufferPointer(start: base, count: bytesPerRow * height)
        encodeTick(engine, frame: frame, bytesPerRow: bytesPerRow, dirtyRects: nil, nowUS: nowUS, retained: true)
    }

    /// encodeQueue only. Instant lines on lifecycle transitions; rolling
    /// rates every ~2 s alongside the capture heartbeat.
    private func reportTelemetry(_ engine: HostEngine, nowUS: UInt64) {
        let s = engine.stats
        // New session's engine: its counters restart at 0. Identity alone
        // misses it when the new engine reuses the old one's address (a
        // `bw -143711 Kbps` line); counters going backwards can't lie.
        let p0 = telePrevStats
        if telePrevEngine != ObjectIdentifier(engine) || s.bytesOut < p0.bytesOut
            || s.tilesSent < p0.tilesSent || s.videoFramesSent < p0.videoFramesSent {
            telePrevEngine = ObjectIdentifier(engine)
            telePrevStats = HostStats()
            telePrevPath = nil
            telePrevUS = nowUS
            inputTiming.withLock { $0 = InputTiming() }
        }
        let p = telePrevStats
        if s.videoRegionsFormed != p.videoRegionsFormed {
            let saturated = s.videoSaturatedForms > p.videoSaturatedForms ? " (both batches open)" : ""
            onStatus("▶ video region FORMED — codec \(VideoCodec.name(engine.activeVideoCodec))\(saturated)")
        }
        if s.videoRegionsDissolved != p.videoRegionsDissolved {
            let repaint = s.videoDissolveRepaintTiles - p.videoDissolveRepaintTiles
            onStatus("■ video region DISSOLVED — \(repaint) tile\(repaint == 1 ? "" : "s") repainted")
        }
        if s.videoSettlesCostly != p.videoSettlesCostly {
            // A still region whose settle costs ≥ 0.5 s at the rates the host
            // reads now (§4.6): its tiles go exact by paced handoff records
            // instead of waiting for the dissolve's repaint. The cost is the
            // governor's and video's rate, not the link's, so a governor cut
            // on a LAN reads as costly too.
            let j = engine.lastSettleJudgement
            let reform = j.reformUS > 0 ? String(format: ", re-forming %.1f s", Double(j.reformUS) / 1e6) : ""
            onStatus(String(format: "◆ video region still — handing tiles back by records (repaint %.1f s at the tile rate %.2f MB/s%@)",
                            Double(j.repaintUS) / 1e6, Double(j.tileRate) / 1e6, reform))
        }
        if s.videoRefreshes != p.videoRefreshes {
            // Soft text that never sharpens while this never shows = the
            // re-sharpen isn't triggering; soft right after it = the
            // keyframe itself is starved (vcap).
            let cap = engine.videoRate.bitrateCap.map { String(format: "%.2f Mbps", Double($0) / 1e6) } ?? "none"
            onStatus("◆ video RE-SHARPENED — keyframe after the screen settled (vcap \(cap))")
        }
        if telePrevUS == 0 { telePrevUS = nowUS }
        let dtUS = nowUS &- telePrevUS
        if dtUS >= 2_000_000 {
            let dt = Double(dtUS) / 1_000_000
            // Bitrate (not byterate): Kbps/Mbps, decimal kilo like every
            // network tool.
            let kbps = Double(s.bytesOut - p.bytesOut) * 8 / dt / 1000
            let videoKbps = Double(s.videoBytesSent - p.videoBytesSent) * 8 / dt / 1000
            let tiles = s.tilesSent - p.tilesSent
            let refs = s.cacheRefsSent - p.cacheRefsSent
            let scrolls = s.scrollsSent - p.scrollsSent
            let dropped = s.batchesDropped - p.batchesDropped
            var line = kbps >= 1000
                ? String(format: "bw %.1f Mbps", kbps / 1000)
                : String(format: "bw %.0f Kbps", kbps)
            if engine.activeVideoRegionCount > 0 {
                let fps = Double(s.videoFramesSent - p.videoFramesSent) / dt
                let video = videoKbps >= 1000
                    ? String(format: "%.1f Mbps", videoKbps / 1000)
                    : String(format: "%.0f Kbps", videoKbps)
                line += String(format: " (video %@, %.0f fps, %@)",
                               video, fps, VideoCodec.name(engine.activeVideoCodec))
            }
            line += " · tiles \(tiles)"
            if refs > 0 { line += " · cache-refs \(refs)" }
            if scrolls > 0 { line += " · scrolls \(scrolls)" }
            // Shift searches on heavy ticks of fresh damage, the 2-D probes
            // among them, and probes its miss backoff skipped (§4.8).
            let searches = s.scrollSearches - p.scrollSearches
            if searches > 0 {
                line += " · scroll-search \(searches) (2d \(s.scroll2DProbes - p.scroll2DProbes),"
                    + " backoff \(s.scroll2DBackoffSkips - p.scroll2DBackoffSkips))"
            }
            // INV-4's skips while sending was busy (both batches open, or the pacer backed up;
            // the engine's `batchesDropped`), and apart from them the captures ScreenCaptureKit's
            // latest slot superseded.
            if dropped > 0 { line += " · send-busy-skips \(dropped)" }
            let superseded = supersededFrames - min(telePrevSuperseded, supersededFrames)
            if superseded > 0 { line += " · superseded \(superseded)" }
            let qdown = s.qualityDowngrades - p.qualityDowngrades
            let qup = s.qualityUpgrades - p.qualityUpgrades
            if qdown > 0 { line += " · quality↓\(qdown)" }
            if qup > 0 { line += " · quality↑\(qup)" }
            let sharpOn = s.sharpCeilingOn - p.sharpCeilingOn
            let sharpOff = s.sharpCeilingOff - p.sharpCeilingOff
            if sharpOn > 0 { line += " · sharp on" }
            let inputs = s.inputUpdateCount - p.inputUpdateCount
            if inputs > 0 {
                let avgMS = Double(s.inputUpdateUSSum &- p.inputUpdateUSSum) / Double(inputs) / 1000
                line += String(format: " · input→update %.0f ms (%d", avgMS, inputs)
                // By the path the first update took: tiles, a region's formation, a live region.
                for (name, n, sum) in [("tiles", s.inputUpdateLosslessCount - p.inputUpdateLosslessCount,
                                        s.inputUpdateLosslessUSSum &- p.inputUpdateLosslessUSSum),
                                       ("form", s.inputUpdateVideoFormCount - p.inputUpdateVideoFormCount,
                                        s.inputUpdateVideoFormUSSum &- p.inputUpdateVideoFormUSSum),
                                       ("live", s.inputUpdateVideoLiveCount - p.inputUpdateVideoLiveCount,
                                        s.inputUpdateVideoLiveUSSum &- p.inputUpdateVideoLiveUSSum)] where n > 0 {
                    line += String(format: ": %@ %.0f ms ×%d", name, Double(sum) / Double(n) / 1000, n)
                }
                line += ")"
            }
            if sharpOff > 0 { line += " · sharp off (pressure)" }
            if s.smoothFloorOn > p.smoothFloorOn { line += " · smooth on (thin link)" }
            if s.smoothFloorOff > p.smoothFloorOff { line += " · smooth off (link has room)" }
            // The LAN headroom unlock (§4.9): 80 Mbit/s and QP 27 on, back off on a spike.
            if s.videoHeadroomOn > p.videoHeadroomOn { line += " · headroom on" }
            if s.videoHeadroomOff > p.videoHeadroomOff { line += " · headroom off (queue/pressure)" }
            // Still region tiles handed back to exact pixels while video runs
            // (free reveals, lossless records) — soft text with neither
            // showing means the handoff isn't firing.
            let reveals = s.overlayHandoffReveals - p.overlayHandoffReveals
            let records = s.overlayHandoffRecords - p.overlayHandoffRecords
            if reveals > 0 || records > 0 { line += " · handoff reveal \(reveals) record \(records)" }
            let nacks = s.deltaNacksRepaired - p.deltaNacksRepaired
            let digests = s.scrollDigestRepairs - p.scrollDigestRepairs
            let deferred = s.governorDeferredTiles - p.governorDeferredTiles
            if nacks > 0 { line += " · nack-repairs \(nacks)" }
            if digests > 0 { line += " · digest-repairs \(digests)" }
            if deferred > 0 { line += " · gov-deferred \(deferred)" }
            // The governor's cuts since the last line (queue, severe, loss),
            // and RECEIVED spans not read as capacity because the stack's
            // window stood mostly empty (`receivedSpanQueued`).
            let cuts = (s.governorQueueCuts - p.governorQueueCuts, s.governorSevereCuts - p.governorSevereCuts,
                        s.governorLossCuts - p.governorLossCuts)
            if cuts.0 + cuts.1 + cuts.2 > 0 { line += " · gov-cuts q\(cuts.0) s\(cuts.1) l\(cuts.2)" }
            let underUsed = s.receivedSpansUnderUsed - p.receivedSpansUnderUsed
            if underUsed > 0 { line += " · spans-underused \(underUsed)" }
            // Stalls (§4.9): silences from the viewer while its re-ACKs were
            // due, and batches the pace held because the stack lost nothing.
            let stalls = s.pathStalls - p.pathStalls
            let paceStalls = s.paceStalls - p.paceStalls
            if stalls > 0 || paceStalls > 0 { line += " · stalls \(stalls) (pace held \(paceStalls))" }
            line += String(format: " · srtt %.1f ms · path %.0f ms · pace %.0f MB/s · rate %.1f MB/s · encode %d%%",
                           Double(engine.srttUS) / 1000, Double(engine.ackDelayUS) / 1000,
                           Double(s.datagramPaceRate) / 1e6, Double(s.governorRate) / 1e6, s.encodeDutyPercent)
            // The QUIC stack's side (rust/quic): its pacer, window and packet
            // loss since the last line — burst loss at a thin path's
            // bottleneck shows here first.
            if let q = sessionTransport?.pathStats {
                let prev = telePrevPath.flatMap { $0.packetsSent <= q.packetsSent ? $0 : nil }
                let sent = q.packetsSent - (prev?.packetsSent ?? 0)
                let lost = q.lostPackets - (prev?.lostPackets ?? 0)
                let lossPct = sent > 0 ? Double(lost) * 100 / Double(sent) : 0
                line += String(format: " · qpace %.2f MB/s burst %.1f KB · qbw %.2f MB/s · cwnd %d KB · inflight %d KB · qloss %d/%d (%.1f%%)",
                               Double(q.pacingRate) / 1e6, Double(q.pacingBurst) / 1024, Double(q.bandwidth) / 1e6,
                               q.cwnd / 1024, q.bytesInFlight / 1024, lost, sent, lossPct)
                // Sends the UDP socket refused since the last line (each a
                // packet the stack will think the path lost).
                // Path MTU probing: the size packets go out at.
                if q.mtuState != 0 {
                    let state = ["", "probing", "validated", "failed"][min(q.mtuState, 3)]
                    line += " · mtu \(q.maxPacket) (\(state))"
                }
                let e = q.sendErrors, pe = prev?.sendErrors ?? UDPSendErrors()
                if e.total > pe.total {
                    line += " · send-err EAGAIN \(e.wouldBlock - pe.wouldBlock) ENOBUFS \(e.noBuffers - pe.noBuffers)"
                        + " EMSGSIZE \(e.messageTooBig - pe.messageTooBig) other \(e.other - pe.other) (errno \(e.lastErrno))"
                }
                telePrevPath = q
            }
            // The link as the viewer reports it (RECEIVED, §4.9): the most
            // it delivered in ~10 s (a lower bound: a quiet screen sends
            // little), and its capacity, what arrived while the path was
            // queued in ~10 s / ~60 s ("—" until a span queues).
            let reading = engine.linkReading(nowUS: nowUS)
            if reading.reports > 0 {
                func mbps(_ v: Int) -> String { v == 0 ? "—" : String(format: "%.2f", Double(v) * 8 / 1e6) }
                line += " · link rx \(mbps(reading.delivered)) cap \(mbps(reading.recentCapacity))/\(mbps(reading.capacity)) Mbps"
            }
            if engine.activeVideoRegionCount > 0 {
                // Video send control (VideoRateController): link estimate,
                // encoder cap, network queue, frames skipped by the gate.
                let skips = s.videoBacklogSkips - p.videoBacklogSkips
                // vlink/vcap stay unmeasured until the video stream first
                // backs up — a link that keeps up is never capped.
                let link = engine.videoRate.rate == 0 ? "unmeasured"
                    : String(format: "%.2f Mbps", Double(engine.videoRate.rate * 8) / 1e6)
                let cap = engine.videoRate.bitrateCap.map { String(format: "%.2f Mbps", Double($0) / 1e6) } ?? "none"
                line += " · vlink \(link) · vcap \(cap)"
                // The motion scale and thin-link relief (darko-display): the live region
                // coded below full size, and the looser ceiling and stamp cap in force.
                if engine.regionMotionScalePercent < 100 { line += " · vscale \(engine.regionMotionScalePercent) %" }
                if engine.motionReliefActive { line += " · vrelief on" }
                line += String(format: " · netq %.0f ms · vskips %d",
                               Double(engine.videoNetworkQueueUS ?? 0) / 1000, skips)
                // The encoder's side: frames skipped because it was still
                // busy, and its mean submit → delivery time.
                let encoded = s.videoEncodeCount - p.videoEncodeCount
                let encodeMS = encoded > 0
                    ? Double(s.videoEncodeUSSum &- p.videoEncodeUSSum) / Double(encoded) / 1000 : 0
                line += String(format: " · vfull %d · venc %.1f ms",
                               s.videoEncoderFullSkips - p.videoEncoderFullSkips, encodeMS)
                // Capture → handed to the transport, per frame: the Host's
                // share of glass-to-glass (capture wait, extract, encode).
                let aged = s.videoFrameAgeCount - p.videoFrameAgeCount
                if aged > 0 {
                    line += String(format: " · vage %.1f ms",
                                   Double(s.videoFrameAgeUSSum &- p.videoFrameAgeUSSum) / Double(aged) / 1000)
                }
            }
            // Input's own wait here: for its queue (this one's encode ticks, off the fast path), and in the post.
            let timing = inputTiming.withLock { timing in
                defer { timing = InputTiming() }
                return timing
            }
            if let queue = LatencySummary(timing.queueUS), let post = LatencySummary(timing.postUS) {
                line += String(format: " · in_q_p50_ms=%.2f in_q_p95_ms=%.2f in_post_p95_ms=%.2f",
                               Double(queue.p50US) / 1000, Double(queue.p95US) / 1000, Double(post.p95US) / 1000)
            }
            // Input that never reached this Mac (darko-display), this interval's, by reason,
            // only the non-zero ones: the handshake gate's, the injector's (the policy, Quartz) and each extension's (darko-display's input lease).
            var drops = TelemetryFields()
            drops.drop("pre_handshake", s.inputsDroppedBeforeHandshake, p.inputsDroppedBeforeHandshake)
            let injected = inputRouter.perform { inputInjector.drops }
            drops.drop("refused", injected.refused, telePrevInjectorDrops.refused)
            drops.drop("post_failed", injected.postFailed, telePrevInjectorDrops.postFailed)
            telePrevInjectorDrops = injected
            for e in sessionExtensions { drops.append(e.inputDropFields()) }
            if !drops.isEmpty { line += " · " + drops.text }
            // Which A/B features fired this interval (the `ab` group).
            let activity = HostFeatureActivity.fields(now: s, before: p,
                                                      motionScalePercent: engine.regionMotionScalePercent,
                                                      motionReliefActive: engine.motionReliefActive)
            if !activity.isEmpty { line += " · ab " + activity }
            line += " · " + changeHotspots.summaryAndReset()
            onStatus(line)
            telePrevStats = s
            telePrevSuperseded = supersededFrames
            telePrevUS = nowUS
        } else {
            // Transition detection must not wait for the heartbeat window.
            telePrevStats.videoRegionsFormed = s.videoRegionsFormed
            telePrevStats.videoSaturatedForms = s.videoSaturatedForms
            telePrevStats.videoRegionsDissolved = s.videoRegionsDissolved
            telePrevStats.videoDissolveRepaintTiles = s.videoDissolveRepaintTiles
            telePrevStats.videoSettlesCostly = s.videoSettlesCostly
            telePrevStats.videoRefreshes = s.videoRefreshes
        }
    }

    /// Dirty rects are hints only (§4.3); on any parse doubt return nil (full
    /// scan — the hash gate keeps it correct either way).
    private func dirtyRects(from sampleBuffer: CMSampleBuffer, width: Int, height: Int) -> [DirtyRect]? {
        guard let attachments = FrameInfo.attachments(of: sampleBuffer) else {
            lastRectsVerdict = .noAttachments
            return nil
        }
        return dirtyRects(attachments: attachments, width: width, height: height)
    }

    private func dirtyRects(attachments: [SCStreamFrameInfo: Any], width: Int, height: Int) -> [DirtyRect]? {
        if frameCount < 3 {
            // One-shot shape dump: what does the attachment actually look like?
            let value = attachments[.dirtyRects]
            print("glassact-host: dirtyRects attachment type=\(value.map { String(describing: type(of: $0)) } ?? "ABSENT") "
                + "value=\(String(describing: value).prefix(400))")
        }
        let read = FrameInfo.dirtyRects(attachments, frameWidth: width, frameHeight: height)
        lastRectsVerdict = read.verdict
        return read.rects
    }

    private var lastRectsVerdict = FrameInfo.DirtyRectVerdict.ok

    // MARK: - Transport wiring

    /// Main thread. Creates the listener if listening and none exists; a
    /// listener failure (port in use, interface loss) retries every 2 s.
    private func ensureServer() {
        guard isListening, server == nil, let identity else { return }
        do {
            let gate = signInGate
            let command = macCommand.map { run in
                QUICServer.CommandHandler(approval: { [authorizedViewers] in authorizedViewers.entry($0) },
                                          run: { [weak self] operation, device, reply in
                    DispatchQueue.main.async {
                        guard let self else { return reply(.failed) }
                        run(operation, device, self, reply)
                    }
                })
            }
            let srv = try QUICServer(port: Self.controlPort, identity: identity,
                                     authorizePeer: { [weak self] peer in
                                         self?.authorize(peer: peer) ?? false
                                     },
                                     authorizeRemotePeer: { [weak self] peer in
                                         self?.authorizeRemote(peer: peer) ?? false
                                     },
                                     authorizeLocalPathPeer: { [weak self] peer, path in
                                         self?.authorizeLocalPath(peer: peer, path: path) ?? false
                                     },
                                     signIn: { request, peer, address, reply in
                                         gate.handle(request, peer: peer, address: address, reply: reply)
                                     }, command: command)
            srv.onTransport = { [weak self] transport in
                DispatchQueue.main.async { self?.adopt(transport) }
            }
            srv.onReady = { [weak self] in
                self?.onStatus("listening on \(Self.controlPort) — capturing only while a viewer is connected")
                DispatchQueue.main.async {
                    guard let self, self.isListening, !self.viewerSessionLive else { return }
                    self.phase = .listening
                }
            }
            srv.onFailed = { [weak self, weak srv] reason in
                DispatchQueue.main.async {
                    guard let self, let srv, self.server === srv else { return }
                    self.server = nil
                    self.onStatus("\(reason) — retrying in 2 s")
                    self.retryServer()
                }
            }
            srv.start()
            server = srv
        } catch {
            onStatus("listen failed: \(error) — retrying in 2 s")
            retryServer()
        }
    }

    private func retryServer() {
        DispatchQueue.main.asyncAfter(deadline: .now() + 2) { [weak self] in
            guard let self, self.isListening, self.server == nil else { return }
            self.ensureServer()
        }
    }

    // MARK: - Lock screen on disconnect

    static let lockOnDisconnectKey = "glassact.lockOnDisconnect"
    /// A viewer that isn't back within this long is gone, not a Wi-Fi blip
    /// (the viewer's reconnect policy retries within seconds).
    static let lockGraceSeconds = 30

    /// Main thread. Persisted; default on — a remote session must not leave
    /// the Mac unlocked and unattended when the viewer drops.
    var lockOnDisconnect: Bool {
        get { UserDefaults.standard.object(forKey: Self.lockOnDisconnectKey) as? Bool ?? true }
        set {
            UserDefaults.standard.set(newValue, forKey: Self.lockOnDisconnectKey)
            if !newValue {
                pendingLock?.cancel(); pendingLock = nil
            }
            onStatus(newValue ? "lock on disconnect: on" : "lock on disconnect: off")
        }
    }

    /// Main thread: lock unless a viewer is back or sharing was stopped
    /// locally (someone is at the Mac). A viewer that left on purpose
    /// (`clean`) gets it a second later, once the display restore has
    /// settled (macOS refuses mode changes at the lock screen); a dropped
    /// connection gets `lockGraceSeconds` to come back.
    private func scheduleLockAfterDisconnect(clean: Bool) {
        guard lockOnDisconnect else { return }
        guard lockedWhenViewerArrived else {
            onStatus("viewer gone — leaving the screen unlocked, as it was when the viewer connected")
            return
        }
        pendingLock?.cancel()
        let delay = clean ? 1 : Self.lockGraceSeconds
        onStatus(clean ? "viewer left — locking the screen"
                       : "viewer gone — locking the screen in \(delay)s unless it reconnects")
        let work = DispatchWorkItem { [weak self] in
            guard let self, self.isListening, self.lockOnDisconnect, !self.viewerSessionLive else { return }
            self.pendingLock = nil
            MainActor.assumeIsolated { self.lockScreen { locked in
                if locked {
                    self.onStatus("screen locked (viewer disconnected)")
                } else {
                    self.onStatus("couldn't lock the screen — neither login.framework's lock nor ⌃⌘Q locked it "
                                  + "within 3 s (does \(HostPermissions.PaneName.thisApp) have \(HostPermissions.PaneName.deviceControl)?)")
                }
            } }
        }
        pendingLock = work
        DispatchQueue.main.asyncAfter(deadline: .now() + Double(delay), execute: work)
    }

    /// Main thread. Locks the session with login.framework's private
    /// `SACLockScreenImmediate`, what the Apple menu's Lock Screen calls (present
    /// since 10.13): no shortcut setting, remapper or keyboard layout changes it.
    /// ⌃⌘Q, the shortcut, posted as keystrokes, is the fallback: where the call is
    /// missing, or hasn't locked within a second. A shortcut alone was fragile: it
    /// can be remapped in App Shortcuts, a remapper can take it, the key posted is
    /// Q's position (A on AZERTY), and on a macOS 14.8 Host it didn't lock (#166).
    /// `done` gets whether the screen actually locked: the session's state
    /// (`screenIsLocked`) within 3 s, looked at on the system's
    /// `com.apple.screenIsLocked` notification too, never the notification alone.
    @MainActor private func lockScreen(then done: @escaping @MainActor (Bool) -> Void) {
        if Self.screenIsLocked { done(true); return }
        let center = DistributedNotificationCenter.default()
        let state = LockAttempt()
        state.observer = center.addObserver(forName: NSNotification.Name("com.apple.screenIsLocked"),
                                            object: nil, queue: .main) { _ in
            // Any process can post a distributed notification: it only prompts a look at the
            // session's own state, which may lag it by a moment.
            MainActor.assumeIsolated {
                state.notified = true
                if Self.screenIsLocked { state.finish(true, done) }
            }
        }
        let postShortcut = {
            let q: CGKeyCode = 12
            if let down = CGEvent(keyboardEventSource: nil, virtualKey: q, keyDown: true),
               let up = CGEvent(keyboardEventSource: nil, virtualKey: q, keyDown: false) {
                down.flags = [.maskControl, .maskCommand]
                up.flags = [.maskControl, .maskCommand]
                down.post(tap: .cghidEventTap)
                up.post(tap: .cghidEventTap)
            }
        }
        if let lockNow = Self.lockScreenImmediate {
            _ = lockNow()
        } else {
            onStatus("login.framework's lock isn't there — posting ⌃⌘Q")
            postShortcut()
        }
        // (the notification can come before the session's state says locked, or
        // not at all: also look at the state every quarter second)
        for tick in 1...12 {
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.25 * Double(tick)) { [weak self] in
                MainActor.assumeIsolated {
                    if Self.screenIsLocked {
                        state.finish(true, done)
                    } else if tick == 4, Self.lockScreenImmediate != nil, !state.answered {
                        self?.onStatus("login.framework's lock didn't lock within 1 s — posting ⌃⌘Q")
                        postShortcut()
                    } else if tick == 12 {
                        guard state.notified, !state.answered else { return state.finish(false, done) }
                        // Notified, and the state hasn't caught up: one last look.
                        DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) {
                            MainActor.assumeIsolated { state.finish(Self.screenIsLocked, done) }
                        }
                    }
                }
            }
        }
    }

    /// login.framework's `SACLockScreenImmediate`, looked up at run time (private
    /// API: nil if a macOS release drops it).
    private static let lockScreenImmediate: (@convention(c) () -> Int32)? = {
        guard let handle = dlopen("/System/Library/PrivateFrameworks/login.framework/Versions/Current/login", RTLD_LAZY),
              let symbol = dlsym(handle, "SACLockScreenImmediate") else { return nil }
        return unsafeBitCast(symbol, to: (@convention(c) () -> Int32).self)
    }()

    /// One lock attempt: answers once, then stops listening (main thread).
    @MainActor private final class LockAttempt {
        var observer: (any NSObjectProtocol)?
        /// `com.apple.screenIsLocked` came (unverified until `screenIsLocked` says so).
        var notified = false
        private(set) var answered = false
        func finish(_ locked: Bool, _ done: @MainActor (Bool) -> Void) {
            guard !answered else { return }
            answered = true
            if let observer { DistributedNotificationCenter.default().removeObserver(observer) }
            done(locked)
        }
    }

    /// The session's screen is locked (CGSessionCopyCurrentDictionary).
    static var screenIsLocked: Bool {
        guard let info = CGSessionCopyCurrentDictionary() as? [String: Any] else { return false }
        return (info["CGSSessionScreenIsLocked"] as? Bool) ?? false
    }

    // MARK: - Bandwidth setting

    static let bandwidthDefaultsKey = "glassact.bandwidthLimitMbit"
    /// 0 = Auto (follow the link). Choices offered in the menu.
    static let bandwidthChoicesMbit = [0, 25, 50, 100]

    /// Main thread. Persisted; the default (nothing stored) is Auto.
    var bandwidthLimitMbit: Int {
        get { UserDefaults.standard.integer(forKey: Self.bandwidthDefaultsKey) }
        set {
            UserDefaults.standard.set(newValue, forKey: Self.bandwidthDefaultsKey)
            let limit = Self.rateLimit(forMbit: newValue)
            encodeQueue.async { [weak self] in self?.engine?.rateLimit = limit } // live session too
            onStatus(newValue == 0 ? "bandwidth: auto (follows the link)" : "bandwidth: limited to \(newValue) Mbit/s")
        }
    }

    static func rateLimit(forMbit mbit: Int) -> RateLimit {
        mbit > 0 ? .megabits(mbit) : .auto
    }

    /// Build + wire a HostEngine (all engine.onX callbacks + caps). Shared by
    /// the initial session and in-session geometry rebuilds (§4.10). Transport
    /// handlers route through `self.engine`, so swapping `self.engine` to the
    /// engine returned here is all a rebuild needs.
    private func makeEngine(on transport: QUICTransport, width: Int, height: Int,
                            startFrameSeq: UInt32) -> HostEngine {
        let encodeQueue = self.encodeQueue
        // Video (§4.6): pinned full-screen hardware HEVC, or AV1 when the
        // Viewer opted in (it advertises AV1 only then). AV1 comes first, so a
        // Viewer that asks for it gets it; where `av1Encoder` can't run, only
        // HEVC is offered.
        let video = Self.videoEnabled
        let encoders = HostVideoEncoders(choice: Self.av1Encoder, callbackQueue: encodeQueue)
        let engine = HostEngine(
            width: width, height: height, transport: transport,
            videoEncoderFactory: video ? { encoders.encoder(forCodec: $0) } : nil,
            videoCodecPreference: encoders.preference,
            videoAV1FromGlassAct: encoders.av1FromGlassAct,
            startFrameSeq: startFrameSeq,
            clock: { MonotonicClock.nowUS })
        let locked = isScreenLockedNow
        let notice = effectiveHostNotice(locked: locked)
        if notice != HostNotice.none { engine.setHostNotice(notice) }
        if locked, !lockStateLock.withLock({ screenLock.isLocked }) {
            DispatchQueue.main.async { [weak self] in self?.refreshScreenLockState() }
        }
        if let d = sharedDisplayPixelSize() { engine.setHostDisplaySize(width: d.width, height: d.height) }
        // Advertise single-window support unless the screen is locked (while
        // locked, omitting the cap makes older Viewers fall straight back to
        // the full-display Lock Screen instead of an empty picker).
        // A settled geometry is only final while the display is still in the
        // mode it settled on: if the display left it (macOS can revert it
        // between reconnects), let the viewer's request through.
        if geometrySettled, let applied = appliedDisplaySize {
            let now = CGDisplayBounds(physicalDisplay).size
            if Int(now.width) != applied.width || Int(now.height) != applied.height {
                onStatus("display is \(Int(now.width))×\(Int(now.height)), not the \(applied.width)×\(applied.height) "
                         + "set for the viewer — renegotiating geometry")
                geometrySettled = false
            }
        }
        engine.extraHelloCaps = (geometrySettled ? WireCaps.geometryFinal : 0)
            | (helloAnswersEarlyGeometry ? WireCaps.earlyGeometry : 0) // Wave 8.3
            | (locked ? 0 : WireCaps.windowList)
            | WireCaps.logUpload
            | WireCaps.agentControl | WireCaps.displayList
            | (VirtualDisplay.isAvailable ? WireCaps.virtualDisplay : 0)
            // (always: posting kind 8 is this Host's; a viewer sends it only with its own toggle on)
            | WireCaps.scrollPhases
        engine.rateLimit = Self.rateLimit(forMbit: bandwidthLimitMbit)
        if !video {
            onStatus("GLASSACT_TILE_ONLY: video off — lossless tiles only")
        } else {
            onStatus("video encoders: \(encoders.summary)")
        }
        // First-picture timing, host half (the viewer logs `first_picture`):
        // the first video frame's size and encode time, and how long after
        // the connection it left.
        engine.onFirstVideoFrame = { [weak self] bytes, sync, encodeUS in
            guard let self else { return }
            let sinceConnect = self.viewerConnectedUS == 0 ? "-"
                : String((MonotonicClock.nowUS &- self.viewerConnectedUS) / 1000)
            self.onStatus("first video frame: \(bytes / 1024) KB \(sync ? "keyframe" : "delta"), encode "
                          + "\(encodeUS / 1000) ms, handed \(sinceConnect) ms after connect")
        }
        engine.onVideoCodecChanged = { [weak self] codec in
            self?.onStatus(codec.map { "video codec: \(VideoCodec.name($0))" }
                           ?? "video off — lossless tiles")
        }
        // Cursor state is SESSION-scoped, but lives on the controller: without
        // this reset, only the first session after app launch would receive
        // the cursor image (the metadata latch stays set and the image
        // resends only on a shape-hash change): hover works, but no cursor
        // shows after a reconnect.
        cursorModeChosen = false
        tickLeftWork = false // (this engine has ticked nothing yet)
        lastCursorX = Int.min
        lastCursorY = Int.min
        lastCursorVisible = false
        engine.onInput = { [weak self] kind, cx, cy, a, b in
            guard let self else { return }
            self.injectInput(kind: kind, canvasX: cx, canvasY: cy, a: a, b: b, arrivedUS: self.currentControlArrivedUS)
        }
        // A click that came before this engine's session opened (an in-session rebuild's new engine,
        // before the Viewer's HELLO_OK): the handshake gate drops it (`inputsDroppedBeforeHandshake`).
        engine.onInputDroppedBeforeHandshake = { [weak self] kind, b in
            self?.logInputDrop(kind: kind, button: Int(b), reason: "pre_handshake")
        }
        engine.onClipboard = { [weak self] format, data in
            guard let self else { return }
            let agent = self.agentAccess.agentDriving
            if let denial = self.agentAccess.admit(agentInput: agent) {
                self.agentAudit.denied("clipboard", denial.reason)
                return
            }
            if agent { self.agentAudit.log("\(self.agentTag) set the clipboard (\(data.count) bytes)") }
            DispatchQueue.main.async { self.applyInboundClipboard(format, data) }
        }
        engine.onTextInput = { [weak self] text in
            // (admitted in its turn, right before it types: `admitText`)
            guard let self else { return }
            self.inputRouter.perform { self.inputInjector.text(text) }
        }
        engine.onAgentState = { [weak self, weak engine] active, rawLabel in
            guard let self else { return }
            // The label goes into status and audit lines: no line breaks or
            // direction overrides to forge one with.
            let label = String(String.UnicodeScalarView(rawLabel.unicodeScalars.filter {
                !CharacterSet.controlCharacters.contains($0)
            }))
            // A headless agent's name goes on its approval (a person's viewer
            // keeps its own identity even while an agent borrows it).
            if let peer = self.sessionTransport?.peerCertificate, peer.isAgent {
                self.authorizedViewers.noteLabel(peer.fingerprint, label: label)
                self.approvalsChanged()
            }
            if self.agentAccess.agentState(active: active, label: label) {
                self.agentAudit.log(active ? "\(self.agentTag) started driving (\(self.sessionPeerSummary))"
                                           : "agent \(label) stopped driving")
                self.onStatus(active ? "an agent (\(label)) is driving this Mac" : "the agent stopped driving")
            }
            let scope = self.agentAccess.scope()
            engine?.sendAgentScope(control: scope.control, reason: scope.reason)
        }
        engine.onViewerBye = { [weak self, weak transport] reason in
            DispatchQueue.main.async {
                // Read by this session's own teardown, which may already have let `transport`
                // go (`.cancelled`); never left for a successor (§6.10) to read as its own.
                guard let self, self.transport == nil || self.transport === transport else { return }
                self.viewerBye = reason
                self.onStatus("viewer leaving — \(ViewerBye.describe(reason))")
            }
        }
        engine.onViewerInfo = { [weak self] name in
            guard let self, let peer = self.sessionTransport?.peerCertificate else { return }
            self.authorizedViewers.noteDevice(peer.fingerprint, device: name)
            self.approvalsChanged()
        }
        engine.onUITreeRequest = { [weak self, weak engine] requestID, windowID, maxNodes in
            guard let self else { return }
            if self.isScreenLockedNow {
                self.agentAudit.denied("UI tree", "the screen is locked")
                engine?.sendUITree(requestID: requestID, status: UITreeStatus.refused, json: [])
                DispatchQueue.main.async { self.refreshScreenLockState() }
                return
            }
            if let denial = self.agentAccess.admitRead() {
                self.agentAudit.denied("UI tree", denial.reason)
                engine?.sendUITree(requestID: requestID, status: UITreeStatus.refused, json: [])
                return
            }
            // One read at a time: each walks another app's accessibility
            // tree, which blocks that app while it answers. A viewer asks
            // once and waits for the answer, so another while one runs is
            // dropped (its asker times out).
            guard !self.uiTreeBusy else {
                self.agentAudit.denied("UI tree", "another read is still running")
                return
            }
            self.uiTreeBusy = true
            self.agentAudit.log("\(self.agentTag) read the UI tree\(windowID == 0 ? "" : " of window \(windowID)")")
            let scale = self.mappingScale, origin = self.contentOrigin
            let engineQueue = self.encodeQueue
            DispatchQueue.global(qos: .userInitiated).async { [weak self] in
                let answer = UITreeBuilder.build(windowID: windowID, maxNodes: maxNodes) { rect in
                    CGRect(x: (rect.minX - origin.x) * scale, y: (rect.minY - origin.y) * scale,
                           width: rect.width * scale, height: rect.height * scale)
                }
                // The live engine (an in-session geometry rebuild may have replaced it), of
                // this session only: never another viewer's after a reconnect or takeover.
                engineQueue.async { [weak self] in
                    guard let self else { return }
                    self.uiTreeBusy = false
                    guard self.sessionTransport === transport else { return }
                    if self.isScreenLockedNow {
                        self.agentAudit.denied("UI tree", "the screen locked while reading")
                        self.engine?.sendUITree(requestID: requestID, status: UITreeStatus.refused, json: [])
                        DispatchQueue.main.async { self.refreshScreenLockState() }
                        return
                    }
                    self.engine?.sendUITree(requestID: requestID, status: answer.status, json: answer.json)
                }
            }
        }
        engine.onResizeRequested = { [weak self] requested, w, h, scale in
            guard let self else { return }
            // Switching this Mac's display, or adding a virtual one, changes
            // it for the person here: not for a View Only key, nor an agent
            // whose control is off. They get native; scaling the capture
            // changes only what they're sent.
            var mode = requested
            if mode == Int(GeometryMode.clientResolution) || mode == Int(GeometryMode.virtualDisplay),
               let denial = self.agentAccess.admitShare() {
                self.onStatus("geometry mode \(mode) refused (\(denial.reason)) — native instead")
                mode = Int(GeometryMode.native)
            }
            self.onStatus("geometry requested: mode \(mode) \(w)×\(h) @\(scale)x")
            let granted = mode
            self.onMain(forSessionOn: transport) {
                if granted == 3 && !self.captureModified {
                    self.onStatus("already native — proceeding")
                    self.encodeQueue.async { self.reofferHelloFinal() }
                } else {
                    self.applyResize(mode: granted, widthPoints: w, heightPoints: h, scale: scale)
                }
            }
        }
        engine.onPausedChanged = { [weak self] paused in
            self?.keepAwake.setPaused(paused)
            self?.applyCaptureRate(paused: paused)
            self?.onStatus(paused ? "viewer occluded — content paused (keep-alives only)"
                                  : "viewer visible — capture at full rate")
        }
        engine.onWindowSelect = { [weak self] windowID in
            guard let self else { return }
            if self.isScreenLockedNow {
                if windowID == 0 {
                    self.onStatus("window list refused: the screen is locked")
                    self.engine?.sendWindowList([])
                } else {
                    self.onStatus("window select \(windowID) refused: the screen is locked")
                }
                DispatchQueue.main.async { self.refreshScreenLockState() }
                return
            }
            // Listing windows (id 0) shows every window, hidden ones too, so
            // only a session that could pick one gets the list (an empty one
            // otherwise, so the picker doesn't wait); picking changes what's
            // shared.
            if windowID == 0, let denial = self.agentAccess.admitShare() {
                self.agentAudit.denied("window list", denial.reason)
                self.engine?.sendWindowList([])
                return
            }
            if windowID != 0, let denial = self.agentAccess.admit(agentInput: self.agentAccess.agentDriving) {
                self.agentAudit.denied("window select", denial.reason)
                return
            }
            self.onMain(forSessionOn: transport) { self.handleWindowSelect(windowID, transport: transport) }
        }
        engine.onDisplaySelect = { [weak self] displayID, place, x, y in
            guard let self else { return }
            // The list shows, and a pick shares, displays the person at the Mac didn't choose
            // to share: not for a View Only key, nor an agent whose control is off.
            if let denial = self.agentAccess.admitShare() {
                self.agentAudit.denied(displayID == 0 ? "display list" : "display select", denial.reason)
                if displayID == 0 {
                    self.engine?.sendDisplayList([])
                } else {
                    self.engine?.sendDisplaySelected(WireDisplaySelection(requestedID: displayID, status: .notOffered,
                                                                          displayID: 0))
                }
                return
            }
            if displayID != 0, let denial = self.agentAccess.admit(agentInput: self.agentAccess.agentDriving) {
                self.agentAudit.denied("display select", denial.reason)
                return
            }
            self.onMain(forSessionOn: transport) {
                self.handleDisplaySelect(displayID, pointer: place ? CGPoint(x: Int(x), y: Int(y)) : nil, transport: transport)
            }
        }
        engine.onWindowControl = { [weak self] action, width, height in
            guard let self else { return }
            if action != WindowAction.endSession, self.isScreenLockedNow {
                self.onStatus("window control \(action) ignored: the screen is locked")
                DispatchQueue.main.async { self.refreshScreenLockState() }
                return
            }
            if action != WindowAction.endSession,
               let denial = self.agentAccess.admit(agentInput: self.agentAccess.agentDriving) {
                self.agentAudit.denied("window control", denial.reason)
                return
            }
            self.onMain(forSessionOn: transport) { self.handleWindowControl(action, width: Int(width), height: Int(height)) }
        }
        engine.onViewerLog = { [weak self] name, offset, total, data in
            self?.logInbox.receive(name: name, offset: Int(offset), total: Int(total), data: data) { [weak self] text in
                self?.onStatus(text)
            }
        }
        engine.onScalePressureConstrained = { [weak self, weak engine] in
            guard let self else { return }
            let why = engine?.scaleReason ?? ""
            self.onMain(forSessionOn: transport) { self.handleScalePressureConstrained(why: why) }
        }
        engine.onLinkRoomForFullResolution = { [weak self, weak engine] in
            guard let self else { return }
            let why = engine?.scaleReason ?? ""
            self.onMain(forSessionOn: transport) { self.handleScaleRecovery(why: why) }
        }
        if let recovery = autoScaleRecovery {
            engine.armScaleRecovery(fullPixels: recovery.pixels, holdUS: recovery.holdUS)
        }
        engine.onVideoEncoderStalled = { [weak self] codec, continues in
            let name = VideoCodec.name(codec)
            DispatchQueue.main.async {
                self?.onStatus(continues
                    ? "\(name) encoder stopped answering — other video codecs for the rest of this session"
                    : "\(name) encoder stopped answering — lossless tiles for the rest of this session")
            }
        }
        // Terminal engine failure: end the transport; its terminal state
        // (identity-checked on main) tears the session down.
        engine.onFailed = { [weak self, weak transport] reason in
            self?.onStatus("session failed — \(reason)")
            transport?.cancel()
        }
        if extensionsConfigureEngines { configureExtensions(engine, transport: transport) }
        return engine
    }

    /// Auto-scale (main thread): halve the capture under sustained severe
    /// link pressure — fewer pixels shrink video bitrate and settle size
    /// together. One rung, latched for the session: native
    /// restores on disconnect (the captureModified grace path), never
    /// mid-session. Uses the in-session renegotiation (re-HELLO, no
    /// reconnect). Full-display sessions only (window sessions are already
    /// small and host-authoritative over their geometry).
    private func handleScalePressureConstrained(why: String) {
        guard isRunning, singleWindowID == 0 else { return }
        guard !autoScaledDown else { return }          // already down a rung
        guard extensionsAllowAutoScale else { return }
        guard captureWidth >= 1920 else { return }     // too small to be worth halving
        autoScaledDown = true
        captureModified = true // disconnect grace restores to native
        if autoScaleRecovered { autoScaleRecoverHoldS = min(autoScaleRecoverHoldS * 2, 960) } // it flapped
        autoScaleFull = (captureWidth, captureHeight, pixelScale)
        let recovery = (pixels: captureWidth * captureHeight, holdUS: autoScaleRecoverHoldS * 1_000_000)
        encodeQueue.async { [weak self] in self?.autoScaleRecovery = recovery }
        let pw = (captureWidth / 2) & ~1
        let ph = (captureHeight / 2) & ~1
        onStatus("link constrained (\(why)) — auto-scaling capture to \(pw)×\(ph) (back up unless the link "
                 + "shows it's thin, after \(autoScaleRecoverHoldS) s at least)")
        restartCapture(pixelWidth: pw, pixelHeight: ph, pointScale: pixelScale / 2,
                       origin: contentOrigin, inSession: true, atRung: true)
    }

    /// Main thread. The halved capture's engine saw nothing saying the link
    /// is too thin for the full capture (§4.9, `ScaleRecovery`): back to
    /// it, in session. If it is, the rung comes down again, held longer.
    private func handleScaleRecovery(why: String) {
        guard isRunning, autoScaledDown, singleWindowID == 0, let full = autoScaleFull else { return }
        autoScaledDown = false
        autoScaleFull = nil
        autoScaleRecovered = true
        encodeQueue.async { [weak self] in self?.autoScaleRecovery = nil }
        onStatus("no sign of a thin link (\(why)) — capture back to \(full.width)×\(full.height)")
        restartCapture(pixelWidth: full.width, pixelHeight: full.height, pointScale: full.pointScale,
                       origin: contentOrigin, inSession: true)
    }

    /// In-session geometry change (§4.10): rebuild the engine at new
    /// dimensions on the SAME transport (no reconnect). Seeds nextFrameSeq
    /// from the outgoing engine so the LWW domain stays monotonic across the
    /// swap, then re-HELLOs the viewer with the new size (it reconfigures its
    /// canvas in place). encodeQueue only.
    private func reconfigureEngineInSession(width: Int, height: Int, mapping: HostInputInjector.Mapping? = nil) {
        guard let transport = sessionTransport else { return }
        inputRouter.close() // (ahead of the new engine's `configure`, which moves the input lease on)
        if let mapping { inputMapping.withLock { $0 = mapping } }
        let seed = engine?.currentFrameSeq ?? 1
        let newEngine = makeEngine(on: transport, width: width, height: height, startFrameSeq: seed)
        if let engine {
            newEngine.continueSession(from: engine)
            coldStages.priorHellos += engine.hellosSent
        } else if fastSession, engineAwaitsFrame != nil {
            // The viewer's hint restarted capture before any HELLO: this is the
            // session's first engine, and its HELLO (below) the only one.
            engineAwaitsFrame = nil
            engineStartPending = false
            coldStages.captureStartUS = max(MonotonicClock.nowUS, 1)
            firstEngineMade(newEngine)
        }
        engine = newEngine
        DispatchQueue.main.async { [weak self] in
            self?.captureWidth = width
            self?.captureHeight = height
        }
        newEngine.start(nowUS: MonotonicClock.nowUS) // HELLO at the new dims
        coldStages.note(\.firstHelloUS, atUS: MonotonicClock.nowUS)
        onStatus("in-session geometry → \(width)×\(height) (seq \(seed))")
    }

    /// Main thread. A new viewer session. Anything left of a previous one
    /// is torn down first — the server only hands us a new transport after
    /// the old one ended (or was superseded while still establishing, or its
    /// own viewer key redialed: §6.10's same-key takeover), so
    /// this also cancels its tick timer, which would otherwise pile up (one
    /// more 10 ms timer per reconnect, all ticking the engine).
    private func adopt(_ transport: QUICTransport) {
        guard isListening else {
            transport.cancel()
            return
        }
        endSession()
        refreshScreenLockState()
        self.transport = transport
        endedHere = false
        // At the session's adoption, before the engine's HELLO: a radio
        // dozing through the first round trips made a cold LAN connect read
        // as a thin link (Diag 4, 2026-12-06).
        onStatus("darko: experiments \(RuntimeToggle.logLine(RuntimeToggle.hostExperiments)) "
                 + "GLASSACT_HOST_INPUT_FASTPATH=\(Self.inputFastPath ? "on" : "off")")
        keepAwake.setStatusHandler { [weak self] line in self?.onStatus("darko: \(line)") }
        keepAwake.setTrafficSource { [weak transport] in transport?.lastPacketSentUS ?? 0 }
        keepAwake.setPaused(false)
        keepAwake.start()
        keepAwake.setSessionLive(true)
        keepAwake.noteActivity()
        pendingEarlyGeometry = nil
        // The connect stages are timed from here (ahead of a capture that starts at once, which
        // notes its start).
        let adoptedUS = MonotonicClock.nowUS
        encodeQueue.async { [weak self] in
            self?.coldStages = ColdConnectStages(startUS: adoptedUS)
        }
        // Capture starts with the session (it's idle while nobody watches); a viewer back
        // within the grace finds it still running.
        pendingCaptureStop?.cancel()
        pendingCaptureStop = nil
        if isRunning {
            setCaptureShowsCursor(false) // (as `start`: until HELLO_OK)
        } else {
            beginCapture()
        }
        encodeQueue.async { [weak self] in
            guard let self else { return }
            self.sessionTransport = transport
            self.heldFrame = nil
            self.helloAnswersEarlyGeometry = false
            if self.frameWidth > 0, self.slot.isCurrent(self.frameGeneration) {
                // The engine must match the frames actually arriving.
                self.engine = self.makeEngine(on: transport, width: self.frameWidth, height: self.frameHeight,
                                              startFrameSeq: 1)
                // (warm: the HELLO goes at `.ready`, uninvited; a hint reaches the engine late)
                self.fastSession = false
                self.earlyInbox = nil
                self.earlyGate = EarlyGeometryGate(enabled: false)
                self.coldStages.earlyGeometry = .warm
            } else {
                // Capture is starting: the engine is made at its first frame (drain).
                self.engineAwaitsFrame = transport
                self.engineStartPending = false
                self.engineAwaitedSinceUS = MonotonicClock.nowUS
                self.fastSession = true
                self.earlyInbox = EarlyControlInbox()
                self.earlyGate = EarlyGeometryGate(enabled: true)
            }
        }
        // Clipboard sync is session-scoped (one timer), not per engine rebuild.
        startClipboardSync { [weak self, weak transport] fmt, data in
            guard let self, let transport else { return }
            // Not to a View Only key, nor an agent whose control is off.
            guard self.agentAccess.admitShare() == nil else { return }
            self.encodeQueue.async {
                guard self.sessionTransport === transport else { return } // this session's engine only
                self.engine?.sendClipboard(format: fmt, data: data)
            }
        }
        // Every hop below is fenced to this transport's session (`sessionTransport` on
        // encodeQueue, `transport` on main): a takeover (§6.10) or a reconnect adopts the
        // next transport while this one's hops may still be queued, and they must not reach
        // the successor's engine or session state.
        // Route control through self.engine (not a captured engine) so an
        // in-session geometry rebuild (§4.10) swaps the engine transparently.
        // Input alone goes past encodeQueue (`HostInputRouter`).
        var scanner = HostControlScanner() // the transport's queue
        transport.onControl = { [weak self, weak transport] data in
            guard let self, let transport else { return }
            // Stamp ARRIVAL, on the transport queue: read after the hop, a
            // message that lands during a slow encode tick (a cold start,
            // a keyframe) would be timed at the tick's end — ACK delay and
            // SRTT samples inflated by host CPU time, which the governor and
            // auto-scale read as a congested path.
            let arrivedUS = MonotonicClock.nowUS
            self.inputRouter.route(data, stream: transport, scanner: &scanner, arrivedUS: arrivedUS,
                                   inject: { kind, x, y, a, b in
                self.injectInput(kind: kind, canvasX: x, canvasY: y, a: a, b: b, arrivedUS: arrivedUS)
            }, handle: {
                guard self.sessionTransport === transport else { return }
                guard let engine = self.engine else {
                    // Ahead of the first engine: a fast session reads the viewer's hint out of
                    // these and keeps them for the engine; otherwise they're dropped, as before.
                    self.earlyControl(data, nowUS: arrivedUS, transport: transport)
                    return
                }
                let wasRunning = engine.state == .running
                let openBatches = engine.openBatchCount
                self.currentControlArrivedUS = arrivedUS
                engine.handleControl(data, nowUS: arrivedUS)
                self.inputRouter.follow(engine, stream: transport)
                if engine.openBatchCount < openBatches { self.wakeDrain(engine) }
                if !wasRunning && engine.state == .running {
                    // The frames ahead of HELLO_OK went nowhere, and a still screen may send no more
                    // (switching the pointer off here used to make it): the newest is the first picture.
                    if self.tickLeftWork { self.drainRetainedFrame(engine, nowUS: MonotonicClock.nowUS) }
                    self.publishCursorState(engine, nowUS: MonotonicClock.nowUS)
                    self.onStatus("handshake complete — streaming to viewer")
                    if let stages = self.coldStages.line(runningUS: arrivedUS, hellos: engine.hellosSent,
                                                         viewerSentHint: engine.viewerSentEarlyGeometry) {
                        self.onStatus(stages)
                        // Once a session: whether this viewer's key sends the hint;
                        // a session not invited to send one leaves what's known as it is.
                        if let viewer = transport.peerCertificate?.fingerprint {
                            self.noteEarlyGeometryPeer(viewer, sentHint: engine.viewerSentEarlyGeometry,
                                                       invited: self.coldStages.invitedHint)
                        }
                    }
                    self.helloAnswersEarlyGeometry = false
                    // a display pick's answer, then the list, once its rebuilt session runs
                    if let answer = self.pendingDisplaySelected {
                        self.pendingDisplaySelected = nil
                        if self.agentAccess.admitShare() == nil {
                            engine.sendDisplaySelected(answer)
                            self.onStatus("display pick \(answer.requestedID) answered: sharing display \(answer.displayID) "
                                          + "at \(answer.x),\(answer.y) \(answer.width)×\(answer.height) pt, picture "
                                          + "\(answer.pictureWidth)×\(answer.pictureHeight)")
                        } else {
                            engine.sendDisplaySelected(WireDisplaySelection(requestedID: answer.requestedID,
                                                                            status: .notOffered, displayID: 0))
                        }
                    }
                    if self.pendingDisplayListAfterSwitch {
                        self.pendingDisplayListAfterSwitch = false
                        self.onMain(forSessionOn: transport) { self.sendDisplayList(for: transport) }
                    }
                }
            })
        }
        transport.onVideoReset = { [weak self, weak transport] in
            guard let self, let transport else { return }
            self.encodeQueue.async {
                guard self.sessionTransport === transport else { return }
                self.engine?.videoChannelReset()
            }
        }
        transport.onState = { [weak self, weak transport] state in
            DispatchQueue.main.async {
                guard let self, let transport, self.transport === transport else { return }
                self.transportStateChanged(state)
            }
        }
        transport.start()

        let timer = DispatchSource.makeTimerSource(queue: encodeQueue)
        var intervalMS = 10
        timer.schedule(deadline: .now(), repeating: .milliseconds(intervalMS), leeway: .milliseconds(1))
        // Handshake deadline + PONG liveness (package logic, tested there);
        // timer handler only, i.e. encodeQueue.
        var watchdog = HostSessionWatchdog()
        timer.setEventHandler { [weak self, weak transport, weak timer] in
            guard let self, let transport, self.sessionTransport === transport else { return }
            // The gate's wait ran out on a still screen: the frame it held makes the engine.
            if self.engine == nil, self.fastSession { self.ingestHeldFrameIfAdmitted(nowUS: MonotonicClock.nowUS) }
            guard let engine = self.engine else {
                // Capture hasn't delivered a frame for this session (the display won't
                // wake, capture failed): end it under the viewer's own handshake deadline.
                if self.engineAwaitsFrame != nil,
                   MonotonicClock.nowUS &- self.engineAwaitedSinceUS > Self.firstFrameDeadlineUS {
                    self.engineAwaitsFrame = nil
                    self.engineStartPending = false
                    self.resetSessionFromTimer("no frame from capture in \(Self.firstFrameDeadlineUS / 1_000_000) s — session reset",
                                               transport: transport)
                }
                return
            }
            let now = MonotonicClock.nowUS
            engine.tick(nowUS: now)
            self.drainPendingWhileStatic(nowUS: now)
            self.publishCursorState(engine, nowUS: now)
            if case let .reset(reason) = watchdog.check(engine, nowUS: now) {
                self.resetSessionFromTimer("\(reason) — session reset", transport: transport)
            }
            let wanted = self.tickIntervalMS(engine, nowUS: now)
            if wanted != intervalMS {
                intervalMS = wanted
                timer?.schedule(deadline: .now() + .milliseconds(wanted), repeating: .milliseconds(wanted),
                                leeway: .milliseconds(wanted == 10 ? 1 : 5))
            }
        }
        timer.resume()
        tickTimer = timer
    }

    /// encodeQueue: how often the session's timer need fire. 10 ms (batch timeouts, the pointer's
    /// position) while anything is in flight or moved in the last 2 s; else 33 ms, and 100 ms while
    /// the viewer is hidden.
    private func tickIntervalMS(_ engine: HostEngine, nowUS: UInt64) -> Int {
        guard engine.state == .running else { return 10 }
        if engine.contentPaused { return 100 }
        let busy = engine.openBatchCount > 0 || engine.pendingRepaintTiles > 0 || engine.activeVideoRegionCount > 0
            || nowUS &- max(lastCaptureUS, lastPointerMoveUS) < 2_000_000
        return busy ? 10 : 33
    }

    /// How long a new session waits for capture's first frame (under the viewer's 15 s
    /// handshake deadline, `Session.handshakeTimeoutUS`).
    static let firstFrameDeadlineUS: UInt64 = 10_000_000

    /// encodeQueue (tick timer of `transport`'s session). The transport's
    /// resulting terminal state runs the normal teardown on main.
    private func resetSessionFromTimer(_ status: String, transport: QUICTransport) {
        engine = nil
        // The server resets its current session: not one a takeover (§6.10) already gave
        // to this one's successor.
        onMain(forSessionOn: transport) { [weak self] in
            self?.server?.resetSession(matching: transport)
            self?.onStatus(status)
        }
    }

    /// Any thread: `body` on main, only while `transport` still carries the session
    /// there. A takeover (§6.10) or a reconnect adopts the next transport before main
    /// reaches a hop the superseded session queued: its resize, pick or reset must not
    /// land on the new session, nor on none.
    private func onMain(forSessionOn transport: QUICTransport, _ body: @escaping @Sendable () -> Void) {
        DispatchQueue.main.async { [weak self, weak transport] in
            guard let self, let transport, self.transport === transport else { return }
            body()
        }
    }

    /// Main thread; identity-checked by the caller (the live transport).
    private func transportStateChanged(_ state: TransportState) {
        switch state {
        case .ready:
            // A handshake that passed before its key was revoked (`reconcileExternalApprovalsChange`) ends here,
            // before a session, capture or a frame.
            if let peer = transport?.peerCertificate,
               !authorizedViewers.admits(peer.fingerprint, asAgent: peer.isAgent) {
                endedHere = true
                onStatus("\(peer.isAgent ? "agent" : "viewer") \(QUICIdentity.abbreviatedKeyString(peer.fingerprint)) "
                         + "is no longer approved: closing its connection")
                transport?.cancel()
                return
            }
            refreshScreenLockState()
            if pendingLock == nil {
                lockedWhenViewerArrived = isScreenLockedNow
            }
            pendingDisplayRestore?.cancel()
            pendingDisplayRestore = nil
            pendingLock?.cancel()
            pendingLock = nil
            viewerSessionLive = true
            sessionsSinceLaunch += 1
            viewerBye = nil
            holdDisplayAwake(true)
            // Capture died while nobody watched (display slept, screen
            // locked): the display is waking now — try again right away.
            if isRunning { capture.retryNow() }
            // The session's policy is in place before the engine starts: the
            // engine acts on input only after the HELLO it is about to send
            // is answered, and finds the policy loaded.
            let peer = transport?.peerCertificate
            agentAccess.beginSession(peer: peer, viewOnly: peer.map { authorizedViewers.isViewOnly($0.fingerprint) } ?? false)
            if let transport { noteSessionBegan(transport) }
            let connectedUS = MonotonicClock.nowUS
            encodeQueue.async { [weak self] in
                guard let self else { return }
                self.viewerConnectedUS = connectedUS
                self.coldStages.note(\.readyUS, atUS: connectedUS)
                self.extensionsConfigureEngines = true
                if let engine = self.engine, let transport = self.sessionTransport {
                    self.configureExtensions(engine, transport: transport)
                }
                if let engine = self.engine {
                    let locked = self.isScreenLockedNow
                    engine.setHostNotice(self.effectiveHostNotice(locked: locked))
                    if locked {
                        engine.extraHelloCaps &= ~WireCaps.windowList
                    } else {
                        engine.extraHelloCaps |= WireCaps.windowList
                    }
                    engine.start(nowUS: MonotonicClock.nowUS)
                    self.coldStages.note(\.firstHelloUS, atUS: MonotonicClock.nowUS)
                } else if self.engineAwaitsFrame != nil {
                    self.engineStartPending = true // HELLO as the first frame makes the engine
                    // Open the control stream now, ahead of the HELLO capture's frame
                    // will make, so the viewer's hint can come; the first engine waits on it.
                    if self.fastSession, case .awaitingHint(nil) = self.earlyGate.phase,
                       let transport = self.sessionTransport {
                        transport.sendControl(Data(FastColdConnect.invitation.encoded()))
                        // A viewer whose verified key sent the hint before gets a longer wait.
                        let known = peer.map { self.loadedEarlyGeometryPeers().contains($0.fingerprint) } ?? false
                        let waitUS = FastColdConnect.hintWaitUS(smoothedRTTUS: transport.transportRTT?.smoothedUS,
                                                                knownHintPeer: known)
                        self.coldStages.hintWaitUS = waitUS
                        self.coldStages.knownHintPeer = known
                        self.earlyGate.invitationSent(nowUS: MonotonicClock.nowUS, waitUS: waitUS)
                    }
                }
            }
            viewerConnectedAt = Date()
            phase = .viewerConnected
            if let peer {
                authorizedViewers.noteSeen(peer.fingerprint, kind: peer.isAgent ? .agent : .viewer,
                                           address: transport?.remoteAddress ?? "")
                approvalsChanged()
            }
            if peer?.isAgent == true { agentAudit.log("agent connected (\(sessionPeerSummary))") }
            onStatus(peer?.isAgent == true ? "agent connected" : "viewer connected")
        case .failed, .cancelled:
            let reason = transport?.lastFailReason ?? ""
            let closedCleanly = transport?.peerClosedCleanly ?? false
            let hadSession = viewerSessionLive
            let here = endedHere
            endedHere = false
            viewerSessionLive = false
            viewerConnectedAt = nil
            if agentAccess.snapshot.agentActive { agentAudit.log("\(agentTag) disconnected") }
            // A headless agent leaving isn't the person walking away: no lock.
            let agentLeft = agentAccess.sessionIsAgent
            agentAccess.endSession()
            if isListening { phase = .listening }
            holdDisplayAwake(false)
            let ended = transport
            endSession()
            // Fenced: by the time this hop reached main, the server may have adopted this
            // session's successor (a same-key takeover, §6.10), handshake done.
            if let ended { server?.resetSession(matching: ended) }
            onStatus("viewer disconnected" + (reason.isEmpty ? "" : " — \(reason)"))
            // Decide after the engine has read everything that arrived: its
            // VIEWER_BYE travels transport → encodeQueue → main, while this
            // state came straight to main, so hop the same way to follow it.
            encodeQueue.async { [weak self] in
                DispatchQueue.main.async {
                    // A viewer back meanwhile cancels both anyway.
                    guard let self, !self.viewerSessionLive else { return }
                    let bye = self.viewerBye
                    self.viewerBye = nil
                    let onPurpose = here || ViewerBye.leftOnPurpose(bye: bye, closedCleanly: closedCleanly)
                    if self.isRunning { self.scheduleDisplayRestore(clean: onPurpose) }
                    if self.isListening && hadSession && !agentLeft && !here {
                        self.scheduleLockAfterDisconnect(clean: onPurpose)
                    }
                    // Nobody watching: capture stops (unless a trace is being recorded).
                    if self.isRunning { self.scheduleCaptureStop(clean: onPurpose) }
                }
            }
        case .connecting:
            break
        }
    }

    /// Main thread. Drop the current session's transport, timer, and engine.
    private func endSession() {
        keepAwake.stop()
        viewerWantsDisplayList = false
        displaySwitchRequest &+= 1
        tickTimer?.cancel()
        tickTimer = nil
        logInbox.endSession()
        let ending = transport
        transport = nil
        ending?.cancel() // no-op if it already ended
        noteSessionEnded()
        pendingEarlyGeometry = nil
        encodeQueue.async { [weak self] in
            self?.extensionsConfigureEngines = false
            self?.inputRouter.close() // (no press after the releases)
            self?.releaseHeldInput()
            self?.engine = nil
            self?.sessionTransport = nil
            self?.engineAwaitsFrame = nil
            self?.engineStartPending = false
            self?.pendingDisplaySelected = nil
            self?.pendingDisplayListAfterSwitch = false
            self?.endFastColdConnect()
        }
    }

    // MARK: - Fast cold connect (DESIGN §4.10)

    /// encodeQueue: the viewer keys known to send EARLY_GEOMETRY, read from the defaults once.
    private func loadedEarlyGeometryPeers() -> EarlyGeometryPeers {
        if let peers = earlyGeometryPeers { return peers }
        let peers = EarlyGeometryPeers.load(from: .standard)
        earlyGeometryPeers = peers
        return peers
    }

    /// encodeQueue: a session's handshake said whether its viewer (by verified key) sent the
    /// hint, and whether it was invited to; saved when that changes what the Host knows.
    private func noteEarlyGeometryPeer(_ fingerprint: String, sentHint: Bool, invited: Bool) {
        var peers = loadedEarlyGeometryPeers()
        guard peers.note(fingerprint, sentHint: sentHint, invited: invited) else { return }
        earlyGeometryPeers = peers
        peers.save(to: .standard)
    }

    /// encodeQueue: the session's fast cold connect state goes with it.
    private func endFastColdConnect() {
        fastSession = false
        earlyInbox = nil
        earlyGate = EarlyGeometryGate(enabled: false)
        heldFrame = nil
        helloAnswersEarlyGeometry = false
    }

    /// encodeQueue: control bytes ahead of the session's first engine. A fast session keeps them
    /// for that engine and reads the viewer's EARLY_GEOMETRY out of them: in time (no HELLO out
    /// yet) and one the Host starts capture from, it's applied on main; otherwise the gate opens.
    private func earlyControl(_ data: Data, nowUS: UInt64, transport: QUICTransport) {
        guard var inbox = earlyInbox else { return }
        let hint = inbox.receive(data)
        earlyInbox = inbox
        guard let hint else { return }
        coldStages.note(\.hintUS, atUS: nowUS)
        guard earlyGate.takeHint(nowUS: nowUS) else {
            coldStages.earlyGeometry = .late
            return
        }
        guard hint.isTaken else {
            coldStages.earlyGeometry = .notTaken
            onStatus("early geometry: mode \(hint.mode) — not one capture starts from; HELLO_OK decides")
            releaseEarlyGate(nowUS: nowUS)
            return
        }
        onMain(forSessionOn: transport) { [weak self] in self?.applyEarlyGeometry(hint) }
    }

    /// encodeQueue: nothing more to wait for; a frame the gate held makes the engine now.
    private func releaseEarlyGate(nowUS: UInt64) {
        earlyGate.release()
        ingestHeldFrameIfAdmitted(nowUS: nowUS)
    }

    /// encodeQueue: the session's first engine from the frame the gate held, once the gate admits
    /// it, encoded as `drain` would have (before HELLO_OK that only resolves timeouts) and kept as
    /// the still screen's frame.
    private func ingestHeldFrameIfAdmitted(nowUS: UInt64) {
        guard engine == nil, engineAwaitsFrame != nil, let held = heldFrame, slot.isCurrent(held.generation),
              let pixelBuffer = CMSampleBufferGetImageBuffer(held.buffer) else { return }
        let width = CVPixelBufferGetWidth(pixelBuffer)
        let height = CVPixelBufferGetHeight(pixelBuffer)
        guard earlyGate.admits(width: width, height: height, nowUS: nowUS) else { return }
        heldFrame = nil
        makeAwaitedEngine(width: width, height: height)
        guard let engine, engine.grid.width == width, engine.grid.height == height else { return }
        lastFrame = held
        lastFrameCaptureUS = heldFrameCaptureUS
        lastCaptureUS = heldFrameUS
        drainRetainedFrame(engine, nowUS: nowUS)
    }

    /// encodeQueue: the session's first engine, at the size capture delivers, its HELLO now if
    /// the transport is up (`drain`'s first frame, or one the cold connect's gate held).
    private func makeAwaitedEngine(width: Int, height: Int) {
        guard let waiting = engineAwaitsFrame, engine == nil else { return }
        engineAwaitsFrame = nil
        let made = makeEngine(on: waiting, width: width, height: height, startFrameSeq: 1)
        engine = made
        firstEngineMade(made)
        if engineStartPending {
            engineStartPending = false
            made.start(nowUS: MonotonicClock.nowUS)
            coldStages.note(\.firstHelloUS, atUS: MonotonicClock.nowUS)
        }
    }

    /// encodeQueue: a fast session's first engine reads, in order, what came ahead of it.
    private func firstEngineMade(_ made: HostEngine) {
        heldFrame = nil
        guard fastSession else { return }
        earlyGate.engineMade()
        guard var inbox = earlyInbox else { return }
        earlyInbox = nil
        let early = inbox.takeBuffered()
        if !early.isEmpty { made.handleControl(Data(early), nowUS: MonotonicClock.nowUS) }
    }

    /// Main thread: the viewer's geometry, before any HELLO went. Capture not started yet: it
    /// starts at this geometry (`start`). Started at the display's own size: applied as a
    /// HELLO_OK request is (`applyResize`), and the restart makes the first engine at the new
    /// size, its one HELLO final.
    private func applyEarlyGeometry(_ received: EarlyGeometryHint) {
        var hint = received
        // As for a HELLO_OK request (`onResizeRequested`): switching this Mac's display isn't for
        // a View Only key, nor an agent whose control is off.
        if hint.mode == GeometryMode.clientResolution, let denial = agentAccess.admitShare() {
            onStatus("early geometry: Client Resolution refused (\(denial.reason)) — native instead")
            hint.mode = GeometryMode.native
        }
        // Only from a plain physical display (a cold start's): anything else is HELLO_OK's.
        guard virtualDisplay == nil, singleWindowID == 0 else {
            onStatus("early geometry: capture isn't the plain display — HELLO_OK decides")
            encodeQueue.async { [weak self] in
                self?.coldStages.earlyGeometry = .notTaken
                self?.releaseEarlyGate(nowUS: MonotonicClock.nowUS)
            }
            return
        }
        onStatus("early geometry: mode \(hint.mode) \(hint.widthPoints)×\(hint.heightPoints) @\(hint.scale)x"
                 + (isRunning ? " — capture runs, applying" : " — capture starts at it"))
        encodeQueue.async { [weak self] in
            self?.helloAnswersEarlyGeometry = true
            self?.coldStages.earlyGeometry = .used
        }
        guard isRunning, lastFilter != nil else {
            pendingEarlyGeometry = hint
            return
        }
        if hint.mode == GeometryMode.native && !captureModified {
            geometrySettled = true
            onStatus("early geometry: already native — proceeding")
            encodeQueue.async { [weak self] in self?.releaseEarlyGate(nowUS: MonotonicClock.nowUS) }
            return
        }
        applyResize(mode: Int(hint.mode), widthPoints: hint.widthPoints, heightPoints: hint.heightPoints,
                    scale: hint.scale)
    }

    /// Main thread: a hint that came before capture started, applied as capture starts on
    /// `display` (`start`): what `applyResize` does for the mode, ahead of the stream, so capture
    /// starts once, at the viewer's geometry. The size (pixels) and points→pixels scale to
    /// capture at; nil: the display's own size.
    private func earlyCaptureSize(for hint: EarlyGeometryHint,
                                  display: CGDirectDisplayID) -> (w: Int, h: Int, pointScale: CGFloat)? {
        geometrySettled = true // as for a HELLO_OK request: the next HELLO is final
        switch hint.mode {
        case GeometryMode.clientResolution:
            lastScaleRequest = nil
            switch pickClientResolutionMode(on: display, widthPoints: hint.widthPoints, heightPoints: hint.heightPoints) {
            case .noModes:
                onStatus("early geometry: no display modes — native")
                return nil
            case .noneFits:
                onStatus("early geometry: no mode fits \(hint.widthPoints)×\(hint.heightPoints) — staying native")
                return nil
            case let .mode(target):
                let plan = ClientResolutionFit.plan(target: Self.modeSize(target),
                                                    current: CGDisplayCopyDisplayMode(display).map(Self.modeSize),
                                                    captureWidth: 0, captureHeight: 0)
                let bounds: CGRect
                if plan.switchDisplay {
                    captureModified = true
                    onStatus("early geometry: best fit \(target.width)×\(target.height) (\(target.pixelWidth)×\(target.pixelHeight) px)")
                    bounds = switchDisplayForViewer(display, to: target)
                } else {
                    // Already in the mode (a reconnect behind the restore, or the person's own
                    // choice): no WindowServer switch, restore armed only if the Host made it.
                    captureModified = originalDisplayMode != nil
                    bounds = CGDisplayBounds(display)
                    onStatus("early geometry: display already \(target.width)×\(target.height) — no mode switch")
                    encodeQueue.async { [weak self] in self?.coldStages.modeSwitchSkipped = true }
                }
                return (target.pixelWidth, target.pixelHeight, CGFloat(target.pixelWidth) / max(1, bounds.width))
            }
        case GeometryMode.scale:
            let bounds = CGDisplayBounds(display)
            lastScaleRequest = (hint.widthPoints, hint.heightPoints, hint.scale)
            let (pw, ph) = CaptureGeometry.scaledSize(of: bounds.size,
                                                      toFit: (hint.widthPoints, hint.heightPoints, hint.scale),
                                                      maxPixelsPerPoint: Self.pixelsPerPoint(display))
            captureModified = CGDisplayCopyDisplayMode(display).map { $0.pixelWidth != pw } ?? true
            onStatus("early geometry: capture scaled → \(pw)×\(ph) px (display native)")
            return (pw, ph, CGFloat(pw) / max(1, bounds.width))
        default:
            lastScaleRequest = nil
            if originalDisplayMode == nil { captureModified = false }
            return nil
        }
    }

    private enum ClientResolutionPick {
        case noModes, noneFits
        case mode(CGDisplayMode)
    }

    /// Main thread: Client Resolution's mode for the viewer's points (`ClientResolutionFit.bestFit`).
    private func pickClientResolutionMode(on display: CGDirectDisplayID, widthPoints: Int,
                                          heightPoints: Int) -> ClientResolutionPick {
        guard let modes = CGDisplayCopyAllDisplayModes(
            display, [kCGDisplayShowDuplicateLowResolutionModes: true] as CFDictionary) as? [CGDisplayMode] else {
            return .noModes
        }
        guard let index = ClientResolutionFit.bestFit(modes.map(Self.modeSize), widthPoints: widthPoints,
                                                      heightPoints: heightPoints) else { return .noneFits }
        return .mode(modes[index])
    }

    private static func modeSize(_ mode: CGDisplayMode) -> DisplayModeSize {
        DisplayModeSize(width: mode.width, height: mode.height, pixelWidth: mode.pixelWidth,
                        pixelHeight: mode.pixelHeight, usableForDesktopGUI: mode.isUsableForDesktopGUI())
    }

    /// Main thread: Client Resolution's switch of `display` to `target`, keeping what puts it
    /// back; the display's bounds after (macOS refuses a switch at the lock screen). Timed for
    /// the session's connect stages.
    private func switchDisplayForViewer(_ display: CGDirectDisplayID, to target: CGDisplayMode) -> CGRect {
        if originalDisplayMode == nil {
            originalDisplayMode = CGDisplayCopyDisplayMode(display)
        }
        let startUS = MonotonicClock.nowUS
        let switched = setDisplayMode(target, on: display)
        let tookUS = MonotonicClock.nowUS &- startUS
        encodeQueue.async { [weak self] in
            guard let self, self.coldStages.modeSwitchUS == nil else { return }
            self.coldStages.modeSwitchUS = tookUS
        }
        appliedDisplaySize = switched ? (target.width, target.height) : nil
        appliedDisplayMode = switched ? target : nil
        // Report what the display IS, not what was asked: macOS refuses
        // a mode change at the lock screen. (Input mapping measures the
        // live display either way — see mappingScale.)
        let now = CGDisplayBounds(display)
        if switched && Int(now.width) == target.width {
            onStatus("resize: host display → \(target.width)×\(target.height) (\(target.pixelWidth)×\(target.pixelHeight) px)")
        } else {
            onStatus("resize: display switch to \(target.width)×\(target.height) refused — display stays "
                     + "\(Int(now.width))×\(Int(now.height)), capture scaled to \(target.pixelWidth)×\(target.pixelHeight) px")
        }
        return now
    }

    // MARK: - §7 recorder (host-side flag)

    private func record(frame: UnsafeRawBufferPointer, bytesPerRow: Int,
                        width: Int, height: Int, rects: [DirtyRect], nowUS: UInt64) {
        guard recordingArmed else { return }
        // The trace format has one geometry per file: on a geometry change
        // mid-recording (RESIZE, window pick, auto-scale, native restore),
        // close this file and continue in a new one.
        if let current = recorder, current.header.width != width || current.header.height != height {
            closeRecorder(status: "geometry changed — trace saved: \(recordName); continuing in a new file")
        }
        if recorder == nil {
            // Application Support/Glass Act/traces avoids the Desktop/Documents folder-access TCC
            // prompts that silently eat writes from Xcode-launched builds.
            let dir = AppPaths.dataDirectory.appendingPathComponent("traces")
            let name = "glassact-\(Int(Date().timeIntervalSince1970)).scap"
            do {
                try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
                // raw to disk, compressed once the capture stops: a 5K frame of video takes ~55 ms of
                // LZ4, and this queue dropping frames meanwhile would thin the trace to ~15 a second
                let raw = dir.appendingPathComponent(name).deletingPathExtension()
                    .appendingPathExtension(ScapRawWriter.fileExtension)
                recorder = try ScapRawWriter(url: raw, width: width, height: height)
                recordRaw = raw
                recordName = name
                onStatus("recording \(name)")
            } catch {
                disarmRecording(reason: "recording failed to start: \(error)")
                return
            }
        }
        guard let recorder else { return }
        if recorder.frameCount % 60 == 59, !recorder.hasRoomToFinish {
            disarmRecording(reason: "recording stopped, the disk is nearly full — trace saved: \(recordName)")
            return
        }
        do {
            try recorder.appendFrame(timestampUS: nowUS, dirtyRects: rects, frame: frame, bytesPerRow: bytesPerRow)
        } catch {
            disarmRecording(reason: "recording failed mid-trace (frame \(recorder.frameCount)): \(error)")
        }
    }

    /// encodeQueue only.
    private func disarmRecording(reason: String) {
        recordingArmed = false
        DispatchQueue.main.async {
            self.isRecording = false
            self.stopCaptureIfIdle() // the recording may have been all that wanted frames
        }
        closeRecorder(status: reason)
    }
}

/// Where the screen changes: SCK dirty rects over a status interval,
/// tallied by tile-aligned box, so a status line can say "the 128×64 box at
/// (2752,40) changed 60 times" — a clock, a spinner, a blinking caret —
/// instead of leaving an idle session's traffic unexplained. Telemetry
/// only, off the pixel path (a few rects per frame). encodeQueue only.
struct ChangeHotspots {
    private var counts: [UInt64: Int] = [:]
    private var framesChanged = 0
    private var framesTotal = 0
    private var framesNoRects = 0
    private var verdicts: [String: Int] = [:]

    mutating func note(_ rects: [DirtyRect]?, verdict: FrameInfo.DirtyRectVerdict) {
        framesTotal += 1
        guard let rects else {
            framesNoRects += 1
            verdicts[verdict.rawValue, default: 0] += 1
            return
        }
        guard !rects.isEmpty else { return }
        framesChanged += 1
        for r in rects where r.width > 0 && r.height > 0 {
            let ts = TileGrid.tileSize
            let c0 = UInt64(max(0, r.x) / ts), r0 = UInt64(max(0, r.y) / ts)
            let c1 = UInt64(max(0, r.x + r.width - 1) / ts), r1 = UInt64(max(0, r.y + r.height - 1) / ts)
            counts[c0 | r0 << 16 | c1 << 32 | r1 << 48, default: 0] += 1
        }
    }

    /// "changes 57/120 frames: 60× 128×64@2752,40 · 12× 64×64@320,1600" — the
    /// three most frequent boxes (canvas px) — then clears the tally.
    mutating func summaryAndReset() -> String {
        defer {
            counts.removeAll(keepingCapacity: true)
            framesChanged = 0
            framesTotal = 0
            framesNoRects = 0
            verdicts.removeAll(keepingCapacity: true)
        }
        guard framesTotal > 0 else { return "changes: no frames" }
        let why = verdicts.sorted { $0.value > $1.value }.map { "\($0.key) \($0.value)" }.joined(separator: ", ")
        if framesNoRects == framesTotal { return "changes: no dirty rects (\(why))" }
        let noRects = framesNoRects > 0 ? " · no-rect frames: \(why)" : ""
        guard framesChanged > 0 else { return "changes: none" + noRects }
        let ts = TileGrid.tileSize
        let top = counts.sorted { $0.value > $1.value }.prefix(3).map { key, n -> String in
            let c0 = Int(key & 0xFFFF), r0 = Int(key >> 16 & 0xFFFF)
            let c1 = Int(key >> 32 & 0xFFFF), r1 = Int(key >> 48 & 0xFFFF)
            return "\(n)× \((c1 - c0 + 1) * ts)×\((r1 - r0 + 1) * ts)@\(c0 * ts),\(r0 * ts)"
        }
        return "changes \(framesChanged)/\(framesTotal) frames: " + top.joined(separator: " · ") + noRects
    }
}

// MARK: - Extensions (HostExtensionPoint.swift, DESIGN §15)

extension HostController: HostControls {
    /// Main thread: what capture shows now.
    var captureTarget: HostCaptureTarget {
        let owner = singleWindowID == 0 ? nil
            : enumeratedWindows.first(where: { $0.windowID == singleWindowID })?.owningApplication
        return HostCaptureTarget(windowID: singleWindowID,
                                 sharedDisplayID: lastFilter == nil ? nil : physicalDisplay,
                                 virtualDisplayID: virtualDisplay?.displayID,
                                 windowOwnerPID: owner?.processID,
                                 windowOwnerName: owner?.applicationName)
    }

    /// Any thread (UserDefaults).
    var baseRateLimit: RateLimit { Self.rateLimit(forMbit: bandwidthLimitMbit) }

    /// encodeQueue: `engine` is about to start on `transport`, or was made in
    /// a session whose `sessionBegan` went out.
    private func configureExtensions(_ engine: HostEngine, transport: QUICTransport) {
        for e in sessionExtensions { e.configure(engine: engine, transport: transport, controls: self) }
    }

    /// Main thread (`lastFilter`'s didSet). Told a main-queue turn later:
    /// the sites set the window, display and filter in either order.
    private func noteCaptureTargetChanged() {
        guard !sessionExtensions.isEmpty, !captureTargetNotePending else { return }
        captureTargetNotePending = true
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            self.captureTargetNotePending = false
            let target = self.captureTarget
            for e in self.sessionExtensions { e.captureTargetChanged(target) }
        }
    }

    /// Main thread.
    private var extensionsAllowAutoScale: Bool {
        MainActor.assumeIsolated { sessionExtensions.allSatisfy { $0.allowsAutoScale() } }
    }

    /// Main thread: the transport is ready (`.ready`), before the engine's
    /// start is queued.
    private func noteSessionBegan(_ transport: QUICTransport) {
        extensionSessionBegan = true
        MainActor.assumeIsolated { for e in sessionExtensions { e.sessionBegan(transport: transport) } }
    }

    /// Main thread: the session `noteSessionBegan` told of ended.
    private func noteSessionEnded() {
        guard extensionSessionBegan else { return }
        extensionSessionBegan = false
        MainActor.assumeIsolated { for e in sessionExtensions { e.sessionEnded() } }
    }

    @MainActor func setCaptureScale(_ pct: Int?) {
        guard isRunning, singleWindowID == 0 else { return }
        // The full size. Restoring (nil) on the physical display: its own
        // pixels, which Scale Down and a refused Client Resolution switch
        // capture below (the capture's own size would keep their reduction).
        // Else the one auto-scale's rung halved, else the one a scale here came
        // from (if the capture is still that scale's), else the capture's own.
        let current = (width: captureWidth, height: captureHeight, pointScale: pixelScale)
        let scaled = extensionScaled.flatMap { $0.width == captureWidth && $0.height == captureHeight ? $0.full : nil }
        let native = pct == nil && virtualDisplay == nil ? physicalNativeCapture : nil
        let full = native ?? autoScaleFull ?? scaled ?? current
        autoScaledDown = false
        autoScaleFull = nil
        encodeQueue.async { [weak self] in self?.autoScaleRecovery = nil }
        if native != nil {
            // The display's own size from here: Scale Down no longer re-fits a
            // display change, and only a display switch still in place needs
            // the disconnect grace's restore.
            lastScaleRequest = nil
            captureModified = originalDisplayMode != nil
        }
        let p = min(max(pct ?? 100, 50), 100)
        let pw = (full.width * p / 100) & ~1
        let ph = (full.height * p / 100) & ~1
        extensionScaled = nil
        if p < 100 { extensionScaled = (full: full, width: pw, height: ph) }
        guard pw != captureWidth || ph != captureHeight else { return }
        if p < 100 { captureModified = true } // disconnect grace restores to native
        onStatus("capture scale \(p) % — \(pw)×\(ph)")
        restartCapture(pixelWidth: pw, pixelHeight: ph, pointScale: full.pointScale * CGFloat(p) / 100,
                       origin: contentOrigin, inSession: true)
    }

    @MainActor var captureIsReduced: Bool {
        guard isRunning, singleWindowID == 0 else { return false }
        if autoScaledDown { return true }
        // A scale here, if the capture is still that scale's (a later
        // geometry change captures at its own size).
        if extensionScaled.map({ $0.width == captureWidth && $0.height == captureHeight }) == true { return true }
        // The physical display (a virtual display's capture is its own
        // pixels): below its mode's pixels is reduced, whatever made it so —
        // Scale Down, a refused Client Resolution switch, the wire's size cap.
        guard virtualDisplay == nil, let mode = CGDisplayCopyDisplayMode(physicalDisplay) else { return false }
        return captureWidth < mode.pixelWidth || captureHeight < mode.pixelHeight
    }

    /// Main thread: the physical display's capture at its current mode's own
    /// pixels (within the wire's largest canvas), as `restartCaptureAtNativeSize`
    /// captures it; nil without a mode.
    private var physicalNativeCapture: (width: Int, height: Int, pointScale: CGFloat)? {
        let display = physicalDisplay
        guard let mode = CGDisplayCopyDisplayMode(display), mode.pixelWidth > 0 else { return nil }
        let size = CaptureGeometry.clamp(mode.pixelWidth, mode.pixelHeight)
        return (size.w, size.h, CGFloat(size.w) / max(1, CGDisplayBounds(display).width))
    }

    // MARK: Input

    /// The injector's queue: the Viewer's input (a click, a scroll, a key down, typed text) is going to
    /// this Mac while its screen is locked. `onRemoteInputWhileLocked` hears of it on main, one
    /// hop at a time: at the password prompt loginwindow turns on Secure Event Input, which hides
    /// these keystrokes from every other process's event monitors (darko-display: the Privacy
    /// Curtain's, which must know the unlock that follows was the Viewer's).
    private func noteRemoteInputIfLocked() {
        guard !lockedInputNotePending, lockStateLock.withLock({ screenLock.isLocked }) else { return }
        lockedInputNotePending = true
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            self.inputRouter.injectionQueue.async { self.lockedInputNotePending = false }
            guard let note = self.onRemoteInputWhileLocked else { return }
            MainActor.assumeIsolated { note() }
        }
    }

    func injectSyntheticRelease(kind: UInt8, x: Int32, y: Int32, a: Int32, b: Int32) {
        inputRouter.perform {
            inputInjector.syntheticRelease(kind: kind, x: x, y: y, a: a, b: b, mapping: inputMapping.withLock { $0 })
        }
    }

    // MARK: Remote paths (DESIGN §6.10, §13)

    @MainActor func attachRemotePath(_ path: any PacketTransport) {
        guard let server else {
            onStatus("remote path from \(path.peerDescription) refused — not listening")
            path.cancel()
            return
        }
        onStatus("remote path from \(path.peerDescription) attached")
        server.attach(path: path, admission: .remotePinnedOnly)
    }

    @MainActor func attachLocalPath(_ path: any PacketTransport) {
        guard let server else {
            onStatus("local path from \(path.peerDescription) refused — not listening")
            path.cancel()
            return
        }
        onStatus("local path from \(path.peerDescription) attached")
        server.attach(path: path, admission: .local)
    }

    func signWithHostKey(_ message: Data) -> Data? {
        guard let key = hostKey.withLock({ $0 })?.value else { return nil }
        return SecKeyCreateSignature(key, .ecdsaSignatureMessageX962SHA256, message as CFData, nil) as Data?
    }

    var hostPublicKeyX963: Data? {
        guard let key = hostKey.withLock({ $0 })?.value, let pub = SecKeyCopyPublicKey(key) else { return nil }
        return SecKeyCopyExternalRepresentation(pub, nil) as Data?
    }

    @MainActor var remoteViewerFingerprints: [String] {
        authorizedViewers.all.filter { $0.kind != .agent }.map(\.fingerprint)
    }

    @MainActor func addApprovalsObserver(_ observer: @escaping @MainActor () -> Void) {
        approvalsObservers.append(observer)
    }

    @MainActor func addAgentAccessObserver(_ observer: @escaping @MainActor () -> Void) {
        agentAccessObservers.append(observer)
    }

    // MARK: The shared window

    @MainActor var sharedWindowElement: AXUIElement? {
        guard singleWindowID != 0,
              let window = enumeratedWindows.first(where: { $0.windowID == singleWindowID }) else { return nil }
        return sharedAX(for: window) // snapshots originalWindowFrame first, if not yet
    }

    @MainActor func sharedWindowGeometryChanged() {
        if singleWindowID != 0 {
            // The extension owns the frame from here: the Host's restore stands down.
            sharedWindowFrameOwnedByExtension = true
            originalWindowFrame = nil
        }
        guard isRunning, singleWindowID != 0, !isScreenLockedNow, let ax = sharedAXWindow,
              let window = enumeratedWindows.first(where: { $0.windowID == singleWindowID }),
              let frame = axFrame(ax) else { return }
        contentOrigin = frame.origin   // a move alone: recaptureShared returns early at the same size
        recaptureShared(window, ax: ax) // a new size: restarts capture at the new frame
    }

    @MainActor func shareWindowByID(_ windowID: UInt32, stillAllowed: @MainActor () -> Bool) async -> Bool {
        guard let transport, mayShareWindow, let content = try? await SCShareableContent.excludingDesktopWindows(
            true, onScreenWindowsOnly: false) else { return false }
        // The listing took a moment: the session, the lock and the policy as they are now.
        refreshScreenLockState()
        guard !Task.isCancelled, self.transport === transport, mayShareWindow, stillAllowed(),
              let window = content.windows.first(where: { $0.windowID == windowID }),
              window.owningApplication?.processID != ProcessInfo.processInfo.processIdentifier else { return false }
        enumeratedWindows.removeAll { $0.windowID == windowID }
        enumeratedWindows.append(window)
        captureWindow(window)
        return singleWindowID == windowID
    }

    /// Main thread: a live session's plain input could pick a window now (`onWindowSelect`'s rules).
    private var mayShareWindow: Bool {
        isRunning && viewerSessionLive && !isScreenLockedNow && CGPreflightScreenCaptureAccess()
            && agentAccess.admit(agentInput: agentAccess.agentDriving) == nil
    }

    // MARK: Typing for the person at the viewer (darko-display)

    var isScreenLocked: Bool { isScreenLockedNow }

    func postHumanText(_ text: String, pressReturn: Bool) -> Bool {
        dispatchPrecondition(condition: .onQueue(encodeQueue))
        return inputRouter.perform {
            guard agentAccess.admit(agentInput: false) == nil, !agentAccess.sessionIsAgent, !isScreenLockedNow,
                  ensureAccessibility() else { return false }
            postText(text)
            if pressReturn { postText("\n") } // Return (0x24)
            return true
        }
    }

    // MARK: Capture exclusion and the lock (darko-display)

    @MainActor func setCaptureExcludedWindows(_ ids: Set<CGWindowID>, done: @escaping @MainActor (Bool) -> Void) {
        // A new set, or one the last listing missed some of, is built afresh.
        if ids != captureExcludedWindowIDs || !exclusionComplete { exclusionFilter = nil }
        captureExcludedWindowIDs = ids
        exclusionWaiters.append(done)
        reconcileCaptureExclusion()
    }

    @MainActor func lockScreenNow(_ done: @escaping @MainActor (Bool) -> Void) {
        lockScreen(then: done)
    }

    /// Main thread. A full-display filter of `display` leaving out the excluded windows that
    /// `content` lists (none without a listing): the one built against them from now on.
    private func displayFilter(_ display: SCDisplay, content: SCShareableContent?) -> SCContentFilter {
        let excluded = Self.windows(captureExcludedWindowIDs, in: content)
        let filter = SCContentFilter(display: display, excludingWindows: excluded)
        exclusionFilter = filter
        exclusionComplete = excluded.count == captureExcludedWindowIDs.count
        return filter
    }

    /// Main thread: `filter`, about to go into a full-display stream, isn't the one built
    /// against the windows capture leaves out (nor the system picker's, which can't take them).
    private func needsExclusionRebuild(_ filter: SCContentFilter) -> Bool {
        !captureExcludedWindowIDs.isEmpty && singleWindowID == 0 && filter !== exclusionFilter
            && filter !== preferredFilter
    }

    /// The windows `content` lists among `ids`.
    private static func windows(_ ids: Set<CGWindowID>, in content: SCShareableContent?) -> [SCWindow] {
        guard !ids.isEmpty, let content else { return [] }
        return content.windows.filter { ids.contains($0.windowID) }
    }

    /// Main thread: the display the full-display capture's filter shows: the virtual display
    /// once capture moved onto it (until then it's still the physical display's), else the
    /// physical one.
    private var filteredDisplayID: CGDirectDisplayID {
        if let vd = virtualDisplay, lastFilter !== physicalFilter { return vd.displayID }
        return physicalDisplay
    }

    /// Main thread (`lastFilter`'s didSet): capture took another filter. Brought in line once
    /// the main queue turns: the sites set the filter, display and size in either order.
    private func noteCaptureFilterChanged() {
        guard !captureExcludedWindowIDs.isEmpty, !exclusionReconcilePending else { return }
        exclusionReconcilePending = true
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            self.exclusionReconcilePending = false
            self.reconcileCaptureExclusion()
        }
    }

    /// Main thread. The full-display capture's filter brought in line with
    /// `captureExcludedWindowIDs`: rebuilt from a fresh listing and applied live, else by a
    /// restart at the same size (no engine rebuild). Then every waiting
    /// `setCaptureExcludedWindows` is answered. A newer reconcile supersedes one still under
    /// way, and one that finds the capture moved meanwhile starts over.
    private func reconcileCaptureExclusion() {
        exclusionGeneration += 1
        let generation = exclusionGeneration
        guard isRunning, let current = lastFilter else {
            // No capture, so no filter to confirm them in. They're kept: the next start
            // builds them in (`displayFilter`) and reconciles again as it sets `lastFilter`,
            // and `captureTargetChanged` tells the extension to re-check. Leaving out nothing
            // holds now.
            answerExclusion(captureExcludedWindowIDs.isEmpty)
            return
        }
        if singleWindowID != 0 { // a running window capture's filter shows nothing else
            answerExclusion(true)
            return
        }
        if current === preferredFilter {
            // The system picker's filter can't take an exclusion (and never had one).
            answerExclusion(captureExcludedWindowIDs.isEmpty)
            return
        }
        if current === exclusionFilter { // the running capture's, built against these ids
            answerExclusion(exclusionComplete)
            return
        }
        let displayID = filteredDisplayID
        let epoch = captureEpoch
        let boxed = UnsafeSendableBox(current)
        Task { @MainActor in
            let content = try? await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: false)
            guard generation == self.exclusionGeneration else { return } // the newer one answers
            guard self.isRunning, self.captureEpoch == epoch, self.singleWindowID == 0,
                  self.lastFilter === boxed.value, self.filteredDisplayID == displayID else {
                self.reconcileCaptureExclusion() // capture moved meanwhile
                return
            }
            guard let display = content?.displays.first(where: { $0.displayID == displayID }) else {
                self.onStatus("capture exclusion: display \(displayID) isn't listed")
                self.answerExclusion(false)
                return
            }
            let filter = self.displayFilter(display, content: content)
            let complete = self.exclusionComplete
            // Confirmed only by this capture taking the filter: live, else by a restart.
            var applied = await self.capture.update(filter: filter)
            guard generation == self.exclusionGeneration else { return }
            guard self.isRunning, self.captureEpoch == epoch, self.lastFilter === boxed.value else {
                self.reconcileCaptureExclusion() // stopped, restarted or moved meanwhile
                return
            }
            if !applied {
                applied = self.capture.restart(filter: filter, width: self.captureWidth, height: self.captureHeight)
                if !applied { self.capture.retryNow() } // the old stream is gone: recovery rebuilds it
            }
            if applied { self.lastFilter = filter }
            self.onStatus("capture exclusion: \(self.captureExcludedWindowIDs.count) window(s)"
                          + (applied ? (complete ? " left out" : ", some not listed") : " — the capture couldn't take it"))
            self.answerExclusion(applied && complete)
        }
    }

    /// Main thread: every waiting `setCaptureExcludedWindows` gets `ok`. With none waiting (a
    /// reconcile of the Host's own: a recovered stream, a restored or rebuilt filter, any capture
    /// change), a running capture that can't leave out every window set is reported to
    /// `onCaptureExclusionLost`.
    private func answerExclusion(_ ok: Bool) {
        guard !exclusionWaiters.isEmpty else {
            if !ok, isRunning, !captureExcludedWindowIDs.isEmpty, let lost = onCaptureExclusionLost {
                MainActor.assumeIsolated { lost() }
            }
            return
        }
        let waiters = exclusionWaiters
        exclusionWaiters = []
        MainActor.assumeIsolated { for done in waiters { done(ok) } }
    }
}

// MARK: - Input posting (`HostInputInjector`'s poster)

/// Quartz posting for `HostInputInjector`, on its queue (`HostInputRouter.injectionQueue`). The decisions — held keys and buttons, drags, repeats, modifier sides, releases — are the
/// injector's; the policy (agents, Accessibility, the locked-screen note) and Quartz are here.
extension HostController: HostInputPoster {
    func admit(rawKind raw: UInt8, kind: Int, x canvasX: Int, y canvasY: Int, a: Int, b: Int,
               release: Bool, gestureEnd: Bool) -> Bool {
        let agentInput = raw & InputFlags.agent != 0 || agentAccess.sessionIsAgent
        // Releasing what this session holds always goes through (a denied
        // mouse-up would leave a button stuck down), except for a key that
        // may only watch. A release of something it doesn't hold is input
        // like any other: it would end the person's own drag, or lift
        // their modifier.
        if let denial = agentAccess.admit(agentInput: agentInput && !release) {
            if kind != 1 { agentAudit.denied(Self.inputName(kind), denial.reason) }
            return false
        }
        if agentInput, kind == 2 || kind == 4 || kind == 5 || kind == 7 || kind == 8 {
            let phased = PhasedScroll(a: Int32(truncatingIfNeeded: a), b: Int32(truncatingIfNeeded: b))
            let by = kind == 8 ? "\(phased.dx),\(phased.dy)" : "\(a),\(b)"
            agentAudit.log("\(agentTag) \(Self.inputName(kind)) \(kind == 5 ? Self.auditKey(code: canvasX, flags: a) : "at \(canvasX),\(canvasY)")"
                           + (kind == 2 ? " button \(b) count \(max(1, a))" : "") + (kind == 4 || kind == 7 || kind == 8 ? " by \(by)" : ""))
        }
        guard ensureAccessibility() else { return false }
        if kind == 2 || kind == 4 || kind == 5 || kind == 7 || (kind == 8 && !gestureEnd) { noteRemoteInputIfLocked() }
        if !loggedFirstInject {
            loggedFirstInject = true
            onStatus("remote input active (first event kind \(kind))")
        }
        return true
    }

    /// TEXT_INPUT (an agent's, always): refused for a key that may only watch, a
    /// session that ended, or agent control off or paused, as when it arrived; audited.
    func admitText(_ text: String) -> Bool {
        if let denial = agentAccess.admit(agentInput: true) {
            agentAudit.denied("typing", denial.reason)
            return false
        }
        agentAudit.log("\(agentTag) typed \(text.count) characters")
        return true
    }

    /// Canvas pixels per display point (`mappingScale` for `mapping`): a full display's measured
    /// from its current size, so a refused display-mode switch can't put clicks off. Asked on
    /// the injector's queue as a pointer input arrives (its whole transform is the arrival's).
    func scale(for mapping: HostInputInjector.Mapping) -> Double {
        guard !mapping.singleWindow, mapping.width > 0 else { return mapping.fallbackScale }
        var display = CGMainDisplayID()
        var count: UInt32 = 0
        let probe = CGPoint(x: mapping.originX + 1, y: mapping.originY + 1)
        if CGGetDisplaysWithPoint(probe, 1, &display, &count) != .success || count == 0 {
            display = CGMainDisplayID()
        }
        let w = CGDisplayBounds(display).width
        return w > 0 ? Double(mapping.width) / Double(w) : mapping.fallbackScale
    }

    func postMouse(_ event: HostInputInjector.MouseEvent, button: Int, x: Double, y: Double, clickState: Int64) -> Bool {
        let mouse: CGMouseButton = button == 1 ? .right : (button == 2 ? .center : .left)
        let type: CGEventType
        switch (event, mouse) {
        case (.moved, _): type = .mouseMoved
        case (.dragged, .right): type = .rightMouseDragged
        case (.dragged, .center): type = .otherMouseDragged
        case (.dragged, _): type = .leftMouseDragged
        case (.down, .left): type = .leftMouseDown
        case (.down, .right): type = .rightMouseDown
        case (.down, _): type = .otherMouseDown
        case (.up, .left): type = .leftMouseUp
        case (.up, .right): type = .rightMouseUp
        case (.up, _): type = .otherMouseUp
        }
        return post(mouse: type, at: CGPoint(x: x, y: y), button: event == .moved ? .left : mouse, clickState: clickState)
    }

    func postScroll(pixels: Bool, wheel1: Int32, wheel2: Int32) -> Bool {
        guard let ev = CGEvent(scrollWheelEvent2Source: nil, units: pixels ? .pixel : .line,
                               wheelCount: 2, wheel1: wheel1, wheel2: wheel2, wheel3: 0) else { return false }
        // Kind 7's pixels are a trackpad's or a touch's: continuous, as a phased
        // scroll's (`PhasedScroll.makeCGEvent`), so apps take them as precise deltas, not a
        // wheel's clicks. Kind 4's lines stay a wheel's.
        if pixels { ev.setIntegerValueField(.scrollWheelEventIsContinuous, value: 1) }
        ev.post(tap: .cghidEventTap)
        return true
    }

    func postPhasedScroll(_ scroll: PhasedScroll) -> Bool {
        guard let event = scroll.makeCGEvent() else { return false }
        event.post(tap: .cghidEventTap)
        return true
    }

    func postKey(code: Int, down: Bool, repeated: Bool, modifiers: UInt32) -> Bool {
        guard let ev = CGEvent(keyboardEventSource: keySource, virtualKey: CGKeyCode(code), keyDown: down) else { return false }
        if repeated { ev.setIntegerValueField(.keyboardEventAutorepeat, value: 1) }
        // Keep the flags a key carries itself (numeric pad and
        // function on arrows and the like), which an agent's flags
        // may leave out; replacing them made a ← unlike a real one.
        // Not for modifier keys (54–63): fn's own flag would keep fn
        // held through its key-up.
        let own = (54...63).contains(code) ? []
            : ev.flags.intersection([.maskNumericPad, .maskSecondaryFn])
        // And each held modifier's side, as a keyboard's events carry
        // it: a virtual machine's view goes by those bits (⌘V reached a
        // VM as V without them).
        ev.flags = CGEventFlags(rawValue: UInt64(modifiers)).union(own)
        ev.post(tap: .cghidEventTap)
        return true
    }

    func postKeyRelease(code: Int) -> Bool {
        guard let ev = CGEvent(keyboardEventSource: keySource, virtualKey: CGKeyCode(code), keyDown: false) else { return false }
        ev.flags = []
        ev.post(tap: .cghidEventTap)
        return true
    }

    func releasedHeldInput(keys: [Int], mouseButtons: Int, gestureEvents: Int, reason: String) {
        if gestureEvents > 0 { onStatus("\(reason) mid-scroll — ended the trackpad gesture") }
        guard !keys.isEmpty || mouseButtons != 0 else { return }
        onStatus("\(reason) with input held — released \(keys.count) key(s)" + (mouseButtons != 0 ? " and the mouse" : ""))
    }

    /// A click's down or up the injector dropped (counted there, `drops`): the immediate line.
    func buttonDropped(down: Bool, button: Int, reason: HostInputInjector.DropReason) {
        logInputDrop(kind: down ? 2 : 3, button: button, reason: reason.logName)
    }

    /// The Host's immediate line for a mouse button's down or up it dropped (darko-display):
    /// `input_drop side=host kind=down button=0 reason=… …`, at most
    /// `InputDropLineLimiter.linesPerWindow` a second (the rest go into the next line's
    /// `suppressed`). Any queue (the injector's, `encodeQueue`).
    func logInputDrop(kind: UInt8, button: Int, reason: String) {
        guard let suppressed = inputDropLimiter.withLock({ $0.admit(nowUS: MonotonicClock.nowUS) }) else { return }
        onStatus("input_drop side=host " + InputDropLine.fields(kind: kind, button: button, reason: reason,
                                                                detail: "", suppressed: suppressed))
    }
}
