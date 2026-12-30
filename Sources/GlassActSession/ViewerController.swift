public import CoreGraphics
public import Foundation
public import GlassActCore
import GlassActSync
public import GlassActTransport
public import GlassActWire
public import IOSurface
import os
public import Security

/// An app's side of a viewer session: presenting telemetry, clipboard sync,
/// pausing while occluded, and log upload around a `ViewerSession`
/// (transport → engine, tick, watchdog — shared with the headless agent).
/// The engine is confined to `queue` (the session's apply queue). Shared by
/// the Mac and iPad Viewers; each brings its own pasteboard
/// (`ViewerPasteboard`) and presenting view.
///
/// Concurrency (§8): queue-confined, not actor-isolated — state lives on
/// `queue` or the main thread as documented per property; hops are explicit
/// `DispatchQueue.async`. `@unchecked Sendable` so those hops compile under
/// Swift 6 strict concurrency without actors in the apply/present path.
public final class ViewerController: @unchecked Sendable {
    static let log = Logger(subsystem: "app.glassact.viewer", category: "diag")
    /// Transport → engine, tick and watchdog (package; also drives agents).
    public let session: ViewerSession
    public var queue: DispatchQueue { session.queue }
    public var engine: ViewerEngine { session.engine }
    public var onStatus: (String) -> Void = { _ in }

    /// A fork's live report of the person's access to this session.
    @MainActor public var viewOnly = false {
        didSet {
            if viewOnly != oldValue { onViewOnlyChanged?(viewOnly) }
        }
    }
    @MainActor public var onViewOnlyChanged: ((Bool) -> Void)?

    /// The host key this dial saw (for trust-on-first-use and for reporting
    /// a changed key). Any thread.
    public var observedHostFingerprint: String? { session.observedHostFingerprint }

    /// Main thread: a pinned host presented a different key. The session is
    /// over; onConnectionFailed does NOT fire (redialing can't help).
    public var onHostKeyChanged: ((_ expected: String, _ presented: String) -> Void)?

    /// Main thread, valid inside onConnectionFailed: why the dial ended, and
    /// whether it looked like a host waiting on its user to approve this
    /// viewer (it refuses the handshake until then).
    public var lastFailureReason: String { session.lastFailureReason }
    public var lastFailureAwaitsApproval: Bool { session.lastFailureAwaitsApproval }

    /// The short code both screens show for this host/viewer pair, once the
    /// host's key is known.
    public func verificationCode() -> String? { session.verificationCode() }
    // Client quality policy (QUALITY)
    public private(set) var qualityFloor = 0        // QualityFloor: 0 = automatic
    public private(set) var qualityMotionPreference = 0 // ViewerSettings.motionPreference
    private var lastSentScalePct = -1
    public func setQualityPrefs(floor: Int, motionPreference: Int) {
        qualityFloor = floor; qualityMotionPreference = motionPreference
        queue.async { [engine] in
            engine.initialQualityPolicy = (floor, motionPreference == 1, motionPreference == 2)
        }
    }
    /// Main thread: the presented scale last sent with `updatePresentedScale`
    /// (percent, clamped to a byte), 0 before any.
    public var currentPresentedScalePct: UInt8 { lastSentScalePct < 0 ? 0 : UInt8(clamping: lastSentScalePct) }
    /// Any thread: QUIC's smoothed RTT (RFC 9002's running estimate — the
    /// transport keeps no true median), µs; nil until the first ACK. The real
    /// path's RTT (LAN, WAN, relay), for audio's jitter target.
    public var transportRTTMedianUS: UInt64? { session.transportRTT?.smoothedUS }
    /// Any thread, lock-free: the engine has changes for the present path
    /// (`ViewerEngine.hasPendingPresent`). A display link asks
    /// `SurfacePresenter.wantsBlit(from:)`, which adds the presenter's own debt.
    public var hasPendingPresent: Bool { engine.hasPendingPresent }
    /// `change` runs on main each time the engine tells of the change a canvas armed it for
    /// (`ViewerEngine.armPresentPending`, `PresentIdle`).
    public func onPresentPending(_ change: @escaping @MainActor @Sendable () -> Void) {
        queue.async { [engine] in
            engine.onPresentPending = { DispatchQueue.main.async(execute: change) }
        }
    }
    /// Send the policy (presented scale + stored floor/preference). Throttled
    /// on scale so a resize storm doesn't flood the control stream.
    public func updatePresentedScale(_ pct: Int) {
        guard pct != lastSentScalePct else { return }
        lastSentScalePct = pct
        queue.async { [weak self] in
            guard let self else { return }
            self.engine.sendQualityPolicy(presentedScalePct: pct,
                                          floor: self.qualityFloor,
                                          preferSharpness: self.qualityMotionPreference == 1,
                                          preferSmoothness: self.qualityMotionPreference == 2)
        }
    }
    // Clipboard sync (main thread)
    private var clipboardTimer: Timer?
    private var lastClipboardHash = 0
    private var clipboardChangeCount = -1
    // Session-scoped App Nap exemption: held only while a session is live —
    // the ACK/PONG cadence has millisecond deadlines then (App Nap throttling
    // a hidden viewer's timers runs SRTT up to seconds). Outside a session
    // the app naps normally. Deliberately no display/system-sleep
    // assertions.
    private var sessionActivity: (any NSObjectProtocol)?
    // Occlusion-aware pausing. Hidden/occluded ≥ 3 s → ask the host to
    // pause content and release the activity assertion (App Nap becomes
    // safe: only keep-alives flow). Visible → resume + assertion,
    // immediately. --no-pause (demo flag) disables this: a hidden-but-live
    // viewer is the demo posture, not a real one.
    private var pauseEnabled = true
    private var occluded = false
    private var pausePending: DispatchWorkItem?
    private var pausedNow = false
    public static let occlusionDebounceS = 3.0

    // Glass-to-glass (capture_ts → present) sliding window. Same-machine
    // loopback only — the timestamps are the host's monotonic clock (§10.1).
    private var g2gSamplesUS: [UInt64] = []
    // Session-log telemetry, main thread only.
    private let sessionTarget: String
    private let cursorMode: String
    /// A main-queue timer source, not a run-loop `Timer`: it fires in every
    /// run-loop mode (a menu's tracking, a modal panel), so an open menu is
    /// no gap in the telemetry, and it cancels safely.
    private var telemetryTimer: (any DispatchSourceTimer)?
    private var stallObserver: CFRunLoopObserver?
    /// Since when main's run loop has been in this pass (nil: it sleeps).
    private var mainBusySinceUS: UInt64?
    private var telemetryLastUS: UInt64 = 0
    private var telemetryStallMaxUS: UInt64 = 0
    private var telemetryStalls50 = 0
    private var telemetryStalls250 = 0
    private var telemetryG2G: [UInt64] = []
    /// The same flips without the network's baseline one-way delay (`c2f_pipe`).
    private var telemetryPipeline: [UInt64] = []
    /// Input's wait for the engine queue and its send (`InputWaits`), any thread.
    private let inputWaits = InputWaits()
    private var telemetryBlits: [UInt64] = []
    /// The GPU composite's pass times this interval.
    private var telemetryGPUComposite: [UInt64] = []
    private var telemetryFlipDelays: [UInt64] = []
    /// Flip → on the display, where the flip can tell (`recordFlipToGlass`).
    private var telemetryFlipToGlass: [UInt64] = []
    /// The highest `metalDirectMode` this interval.
    private var telemetryMetalDirect = 0
    /// The opt-in input → changed pixel probe (`InputProbe`): nil unless the
    /// Viewer was launched with `--input-probe` / `GLASSACT_INPUT_PROBE`. Main thread.
    private var inputProbe: InputProbe?
    /// Present-to-present gaps within runs of presents (`PresentGapTracker`).
    private var telemetryPresentGaps: [UInt64] = []
    private var presentGaps = PresentGapTracker()
    private var telemetryPrevStats: ViewerStats?
    /// Input drops at the last stats line (darko-display): the app's off-picture buttons and
    /// `leftGridDrops`, main thread; the immediate line's rate limit.
    private var telemetryPrevOffPicture = 0
    private var telemetryPrevLeftGrid = 0
    private var offPictureDrops = 0
    private var inputDropLimiter = InputDropLineLimiter()
    private var g2gLock = NSLock()
    private var lastG2GPrint = Date()

    public func setPauseEnabled(_ enabled: Bool) {
        queue.async { self.pauseEnabled = enabled }
    }

    /// Main thread (AppKit) → engine queue. Debounced on hide, instant on show.
    public func windowVisibilityChanged(visible: Bool) {
        queue.async { [self] in
            let newOccluded = !visible
            guard pauseEnabled, occluded != newOccluded else { return }
            occluded = newOccluded
            pausePending?.cancel()
            pausePending = nil
            if visible {
                if pausedNow {
                    pausedNow = false
                    engine.setContentPaused(false)
                    if sessionActivity == nil {
                        sessionActivity = ProcessInfo.processInfo.beginActivity(
                            options: [.userInitiated, .latencyCritical],
                            reason: "glassact session active")
                    }
                    onStatus("visible — content resumed")
                }
            } else {
                let work = DispatchWorkItem { [weak self] in
                    guard let self, self.occluded, !self.pausedNow else { return }
                    self.pausedNow = true
                    self.engine.setContentPaused(true)
                    if let token = self.sessionActivity {
                        ProcessInfo.processInfo.endActivity(token)
                        self.sessionActivity = nil
                    }
                    self.onStatus("occluded — content paused (keep-alives only, App Nap allowed)")
                }
                pausePending = work
                queue.asyncAfter(deadline: .now() + Self.occlusionDebounceS, execute: work)
            }
        }
    }

    /// `identity`: this viewer's certificate, presented to the host (mutual
    /// TLS). The host admits only viewer fingerprints its user approved.
    /// `fingerprint` pins the host; empty = trust on first use.
    /// `videoDecoders`: what video is decoded with and offered (the apps:
    /// `ViewerVideoDecoders.glassAct(av1:)`, the user's AV1 opt-in).
    /// `deviceName`: what the host's approved-viewers list calls this device.
    public convenience init(host: String, port: UInt16, fingerprint: String, identity: SecIdentity?,
                            cursorMetadata: Bool = true, videoDecoders: ViewerVideoDecoders = .videoToolbox(av1: false),
                            deviceName: String = ViewerSession.computerName) {
        self.init(session: ViewerSession(host: host, port: port, fingerprint: fingerprint, identity: identity,
                                         options: .init(cursorMetadata: cursorMetadata, video: true,
                                                        videoDecoders: videoDecoders, deviceName: deviceName)),
                  cursorMetadata: cursorMetadata)
    }

    /// Over an already-connected packet path (DESIGN §6.10), which the
    /// session owns from here; otherwise as `init(host:…)`.
    public convenience init(path: any PacketTransport, fingerprint: String, identity: SecIdentity?,
                            cursorMetadata: Bool = true, videoDecoders: ViewerVideoDecoders = .videoToolbox(av1: false),
                            deviceName: String = ViewerSession.computerName) {
        self.init(session: ViewerSession(path: path, fingerprint: fingerprint, identity: identity,
                                         options: .init(cursorMetadata: cursorMetadata, video: true,
                                                        videoDecoders: videoDecoders, deviceName: deviceName)),
                  cursorMetadata: cursorMetadata)
    }

    private init(session: ViewerSession, cursorMetadata: Bool) {
        self.session = session
        sessionTarget = session.target
        cursorMode = cursorMetadata ? "metadata" : "burned"
        engine.onVideoCodecChanged = { [weak self] codec in
            let msg = codec.map { "video codec: \(VideoCodec.name($0))" }
                ?? "video off — lossless tiles"
            DispatchQueue.main.async { self?.onStatus(msg) }
        }
        engine.onHostDisplay = { [weak self] width, height in
            DispatchQueue.main.async {
                self?.hostDisplaySize = (width, height)
                self?.onHostDisplayChanged?()
            }
        }
        engine.onHostNotice = { [weak self] code in
            DispatchQueue.main.async { self?.onHostNotice?(code) }
        }
        // The zero-copy GPU composite gave up mid-session (once).
        engine.onGPUCompositeFallback = { reason in
            SessionLog.shared.write("gpu_composite", "fallback=\(reason)")
        }
        // (here, not in `start`: what the app maps input with is known however the session was started)
        session.onGridAnnounced = { [weak self] _, epoch in self?.announcedGridEpoch = epoch }
    }

    /// What the session's packet path is now (DESIGN §6.10). Any thread.
    public var pathInfo: PacketPathInfo { session.pathInfo }
    /// Main thread: the session's packet path changed (an ICE pair was
    /// re-selected, a relay took over).
    public var onPathChange: ((PacketPathInfo) -> Void)? {
        get { session.onPathChange }
        set { session.onPathChange = newValue }
    }

    /// Auto-reconnect hook (main thread): fired when the transport dies.
    public var onConnectionFailed: (() -> Void)?
    /// The host's HOST_NOTICE changed (main thread).
    public var onHostNotice: ((UInt8) -> Void)?
    /// Main thread: the pixel size of the display the host shares (HOST_DISPLAY), or nil (a host
    /// without it, or none heard yet).
    public private(set) var hostDisplaySize: (width: Int, height: Int)?
    public var onHostDisplayChanged: (() -> Void)?

    // MARK: - Clipboard sync (main thread)

    /// This device's clipboard, synced with the host's while a session
    /// runs (main thread). Set before `start`; nil syncs nothing.
    public var pasteboard: (any ViewerPasteboard)?

    private func startClipboardSync(_ send: @escaping @Sendable (UInt8, [UInt8]) -> Void) {
        guard let pasteboard, pasteboard.sharesTextOutward else { return }
        clipboardChangeCount = pasteboard.changeCount
        clipboardTimer?.invalidate()
        // Common modes: a copy made while a menu is open still reaches the host.
        let timer = Timer(timeInterval: 0.4, repeats: true) { [weak self] _ in
            guard let self, let pasteboard = self.pasteboard else { return }
            guard pasteboard.changeCount != self.clipboardChangeCount else { return }
            self.clipboardChangeCount = pasteboard.changeCount
            guard let str = pasteboard.shareableText() else { return }
            let bytes = Array(str.utf8)
            var h = Hasher(); h.combine(bytes); let hash = h.finalize()
            guard hash != self.lastClipboardHash else { return }
            self.lastClipboardHash = hash
            send(1, bytes)
        }
        RunLoop.main.add(timer, forMode: .common)
        clipboardTimer = timer
    }

    private func applyInboundClipboard(_ format: UInt8, _ data: [UInt8]) {
        guard format == 1, let str = String(bytes: data, encoding: .utf8) else { return }
        var h = Hasher(); h.combine(data); let hash = h.finalize()
        guard hash != lastClipboardHash, let pasteboard else { return }
        lastClipboardHash = hash
        pasteboard.setText(str)
        clipboardChangeCount = pasteboard.changeCount
    }

    /// Remote input (main thread → engine queue, reliable). Also the person
    /// at this viewer touching the session — an attached agent yields.
    public func sendInput(kind: UInt8, x: Int, y: Int, a: Int, b: Int) {
        sendInputIfAccepted(kind: kind, x: x, y: y, a: a, b: b)
    }

    /// The person at this viewer touched the session (an attached agent yields).
    public func noteHumanInput() {
        agentDriver?.noteHumanInput()
    }

    /// The same input, reporting whether it passed the synchronous input check.
    @discardableResult
    public func sendInputIfAccepted(kind: UInt8, x: Int, y: Int, a: Int, b: Int) -> Bool {
        noteHumanInput()
        guard prepareAndSend(HeldInput.Event(kind: kind, x: x, y: y, a: a, b: b)) else { return false }
        held.sent(kind: kind, x: x, y: y, b: b)
        return true
    }

    /// Main thread: what this Viewer's person has pressed on the Host and not released (`HeldInput`).
    public private(set) var held = HeldInput()

    /// Main thread: release every key and button this Viewer holds on the Host. The app calls it as
    /// its canvas stops taking input (its window resigns key: another app or window has the
    /// keyboard, and would get the releases).
    public func releaseHeldInput() {
        for e in held.releaseAll() { prepareAndSend(e) }
    }

    /// What `onPrepareInput` decides for one input (DESIGN §15).
    public enum PreparedInputAction: Sendable {
        /// Send it unchanged.
        case allow
        /// Send DARKO_EXT (`sub`, `body`) immediately before it, in the same
        /// engine-queue turn, so the two are adjacent on the ordered control stream.
        case allowWithPrefixExtension(sub: UInt8, body: [UInt8])
        /// Send nothing (and `held` doesn't count it).
        case drop
    }

    /// Called synchronously on the caller's thread (main) at gesture/key recognition BEFORE
    /// enqueueing onto `queue` (never re-stamped on async queues), for every input this Viewer's
    /// person sends: `sendInput` and `releaseHeldInput`'s releases (an agent's go through
    /// `session`). Wire values: x and y canvas pixels, a and b as `sendInput`'s. Default nil allows
    /// all inputs unchanged.
    public var onPrepareInput: ((_ kind: UInt8, _ x: Int32, _ y: Int32, _ a: Int32, _ b: Int32) -> PreparedInputAction)?

    /// Main thread: one input through `onPrepareInput` onto the engine queue; false if dropped here. (One
    /// `dropsInputMappedInLeftGrid` drops on the queue counts as sent: a press `held` then keeps has its release sent
    /// later, which the host finds it doesn't hold.)
    @discardableResult
    private func prepareAndSend(_ e: HeldInput.Event) -> Bool {
        let action = onPrepareInput?(e.kind, Int32(clamping: e.x), Int32(clamping: e.y),
                                     Int32(clamping: e.a), Int32(clamping: e.b)) ?? .allow
        // The grid this input was mapped in, rechecked on `queue` right before the send.
        let epoch = dropsInputMappedInLeftGrid ? announcedGridEpoch : nil
        let prefix: (sub: UInt8, body: [UInt8])?
        switch action {
        case .drop:
            // (the hook's own reasons are its to count and log: `telemetryExtraFields`, `logInputDrop`)
            return false
        case .allow:
            prefix = nil
        case let .allowWithPrefixExtension(sub, body):
            prefix = (sub, body)
        }
        let drops = leftGridDrops
        let waits = inputWaits
        let enqueuedUS = SurfacePresenter.uptimeUS()
        queue.async { [weak self] in
            guard let self else { return }
            let engine = self.engine
            // Not running first (the engine's own drop, `ViewerStats.inputsDroppedNotRunning`), then the grid.
            if engine.state == .running,
               !Self.queuedInputStillMaps(kind: e.kind, mappedInGridEpoch: epoch, engineGridEpoch: engine.gridEpoch) {
                drops.add(1, ordering: .relaxed)
                self.queueDropped(e, reason: "left_grid")
                return
            }
            let dequeuedUS = SurfacePresenter.uptimeUS()
            let sent = if let prefix {
                // One control write: the prefix and its input leave in one packet.
                engine.sendInput(kind: e.kind, x: e.x, y: e.y, a: e.a, b: e.b,
                                 afterDarkoExtension: prefix.sub, body: prefix.body)
            } else {
                engine.sendInput(kind: e.kind, x: e.x, y: e.y, a: e.a, b: e.b)
            }
            if sent {
                waits.note(enqueuedUS: enqueuedUS, dequeuedUS: dequeuedUS, sentUS: SurfacePresenter.uptimeUS())
            } else {
                self.queueDropped(e, reason: "not_running")
            }
        }
        return true
    }

    /// `queue`: `e` was dropped there; a button's down or up gets its immediate line, on main.
    private func queueDropped(_ e: HeldInput.Event, reason: String) {
        guard InputDropLine.isButton(e.kind) else { return }
        DispatchQueue.main.async { [weak self] in
            self?.logInputDrop(kind: e.kind, b: e.b, reason: reason)
        }
    }

    // MARK: - Input drops (DESIGN §15)

    /// Main thread, at each 5 s stats line: fields a fork adds to it (`key=value`, space-separated,
    /// only the non-zero ones; "" for none), such as the input its `onPrepareInput` dropped by reason
    /// (`in_drop_<reason>=N`) since the last line. Nil: none.
    public var telemetryExtraFields: (() -> String)?

    /// Main thread: the app dropped a mouse button's down or up the person made outside the picture
    /// (nothing to map it to, and no position sent yet for a release): counted (`in_drop_off_picture`)
    /// and logged as it happens. Other kinds aren't counted (a move off the picture is no input).
    public func noteInputOffPicture(kind: UInt8, b: Int) {
        guard InputDropLine.isButton(kind) else { return }
        offPictureDrops += 1
        logInputDrop(kind: kind, b: b, reason: "off_picture")
    }

    /// Main thread: the immediate session-log line for a mouse button's down or up dropped on this
    /// Viewer (`input_drop side=viewer kind=down button=0 reason=… …`), at most
    /// `InputDropLineLimiter.linesPerWindow` a second (the rest are counted into the next line's
    /// `suppressed`). Other kinds log nothing. `detail` (`key=value`) is built only for a line written.
    /// The caller counts the drop itself.
    public func logInputDrop(kind: UInt8, b: Int, reason: String, detail: @autoclosure () -> String = "") {
        guard InputDropLine.isButton(kind),
              let suppressed = inputDropLimiter.admit(nowUS: SurfacePresenter.uptimeUS()) else { return }
        SessionLog.shared.write("input_drop", "side=viewer " + InputDropLine.fields(
            kind: kind, button: b, reason: reason, detail: detail(), suppressed: suppressed))
    }

    /// Main thread: a mouse button's release where the pointer has left the picture: at the last
    /// position sent, so the Host doesn't keep the button down (nil: none sent yet).
    public var lastInputPosition: (x: Int, y: Int)? { held.position }
    /// An agent using this session (Settings › Agents), if any. It sends
    /// through `session` directly, so its input never counts as the person's.
    public var agentDriver: AgentDriver?

    /// Handshake geometry (main thread → engine queue, BEFORE HELLO lands).
    public func setRequestedGeometry(mode: UInt8, widthPoints: Int, heightPoints: Int, scale: Int) {
        session.setRequestedGeometry(mode: mode, widthPoints: widthPoints, heightPoints: heightPoints, scale: scale)
        noteGeometryRequest(mode)
        // The picture this geometry asks for, if the host makes it exactly (a virtual
        // display does; a mode or a fit may come out smaller, and the HELLO's grid replaces it).
        if widthPoints > 0, heightPoints > 0, scale > 0 {
            let m = TileGrid.maxDimension
            prepareSurfaces(for: TileGrid(width: min(m, widthPoints * scale), height: min(m, heightPoints * scale)))
        }
    }

    // MARK: - Present surfaces made during the handshake

    /// Any thread: the presenter's surfaces being made (or made) ahead of the session window.
    private let preparedSurfaces = Mutex(PreparedSlot<SurfacePresenter.PreparedSurfaces>())
    /// Main thread: what the session window's presenter got (`first_picture`'s `surfaces=`).
    private var presenterSurfaces = "-"

    /// Any thread: make `SurfacePresenter`'s surfaces for `grid` off main, in the handshake's
    /// shadow, replacing a set made (or being made) for another grid. Nothing waits on it: a window
    /// that comes first makes its own. Started on `queue` the moment the engine configures a grid
    /// (`ViewerSession.onGridConfigured`), the first and each in-session one, so the new grid's set
    /// is under way before main hears of it.
    public func prepareSurfaces(for grid: TileGrid) {
        guard let generation = preparedSurfaces.withLock({ $0.begin(grid: grid) }) else { return }
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            guard let self else { return }
            let made = SurfacePresenter.PreparedSurfaces(grid: grid)
            self.preparedSurfaces.withLock { $0.finish(generation: generation, made) }
        }
    }

    /// Main thread: the surfaces made ahead for `grid`, once, or nil (none, not made yet, or for
    /// another size: the presenter then makes its own, as it always did). Either way the slot is
    /// done: a set still being made is dropped when it finishes, not held.
    public func takePreparedSurfaces(for grid: TileGrid) -> SurfacePresenter.PreparedSurfaces? {
        let made = preparedSurfaces.withLock { $0.take(grid: grid) }
        presenterSurfaces = made != nil ? "prepared" : "allocated"
        return made
    }

    /// RESIZE request (main thread → engine queue).
    public func requestResize(mode: UInt8, widthPoints: Int, heightPoints: Int, scale: Int) {
        session.requestResize(mode: mode, widthPoints: widthPoints, heightPoints: heightPoints, scale: scale)
        noteGeometryRequest(mode)
    }

    /// Main thread: a geometry that lets a pick take effect asks for the list, if it hasn't one.
    private func noteGeometryRequest(_ mode: UInt8) {
        let before = displayPicker
        if displayPicker.geometryRequested(mode: mode, singleWindow: singleWindow), sessionRunning {
            session.selectDisplay(0)
        }
        if displayPicker != before { onDisplayPickerChanged?() }
    }

    // MARK: - Single-window mode (main thread → engine queue)

    /// Fired when the host's pickable-window snapshot arrives.
    public var onWindowList: (([WireWindow]) -> Void)?
    /// The host's screen list (main thread).
    public var onDisplayList: (([WireDisplay]) -> Void)?
    /// The host's answer to each screen choice
    /// (main thread): the screen now shared, its place, the picture size, the
    /// pointer it placed, or a refusal. Choices are serialized until each answer.
    public var onDisplaySelected: ((WireDisplaySelection) -> Void)?
    /// Display choice (§4.10), main thread: the host's displays and when to show the picker.
    /// The controller asks for the list itself, once the session runs and whenever the
    /// geometry asked for lets a pick take effect; `selectDisplay` picks.
    public private(set) var displayPicker = DisplayPicker()
    /// Main thread: `displayPicker` changed.
    public var onDisplayPickerChanged: (() -> Void)?
    /// Single-window mode (no display to pick): set by the app before `start`, and cleared if
    /// it falls back to the whole display.
    public var singleWindow = false {
        didSet { if singleWindow != oldValue { noteGeometryRequest(displayPicker.geometryMode) } }
    }
    private var sessionRunning = false
    /// Main thread: this session sends a trackpad's scrolls with their phases (INPUT kind 8,
    /// `ScrollForwarder`): the Host's HELLO carries `WireCaps.scrollPhases`. False otherwise, and
    /// between sessions.
    public private(set) var sendsScrollPhases = false
    /// Main thread: the host ended the session on purpose (shared window
    /// closed) — show why, don't redial.
    public var onHostEndedSession: ((String) -> Void)?
    /// Main thread: the host runs a different build; don't redial.
    public var onIncompatibleHost: ((_ hostVersion: UInt8) -> Void)?
    /// Host advertised single-window support (has Screen Recording).
    /// Which host the upload ledger is kept for (the pinned or observed key).
    /// How `session_start` names this session's host in the log.
    public var logTarget: String { sessionTarget }

    public var uploadHostKey: String {
        String((observedHostFingerprint ?? session.pinnedHostFingerprint).prefix(16))
    }

    /// Upload log files to the host over the control stream, paced: 2 KB
    /// every 125 ms (~16 KB/s). The stream also carries ACKs and PINGs: at
    /// 8 KB / 100 ms (~640 kbit/s) a 2.7 MB upload on a phone tether queues
    /// them for seconds, which the host reads as a collapsing link (SRTT 44
    /// → 320 ms, tile and video rates to their floors, viewer g2g p50 3 s).
    /// `onFileSent` (main) fires per completed file; `onProgress` runs on
    /// main.
    public func sendLogs(_ files: [URL], onFileSent: @escaping @Sendable (_ name: String, _ size: Int) -> Void = { _, _ in },
                  onProgress: @escaping @Sendable (String) -> Void) {
        queue.async { [weak self] in
            guard let self else { return }
            guard self.engine.hostAcceptsLogs else {
                DispatchQueue.main.async { onProgress("this host can't receive logs (update the host)") }
                return
            }
            // One upload at a time: a second would interleave its chunks
            // with the first's on the same stream.
            guard self.logUpload == nil else {
                DispatchQueue.main.async { onProgress("already sending logs to the host") }
                return
            }
            var jobs: [LogUpload.Job] = []
            for url in files {
                guard let data = try? Data(contentsOf: url), data.count <= Int(ControlMessage.maxViewerLogTotal),
                      ControlMessage.isSafeLogName(url.lastPathComponent) else { continue }
                jobs.append(.init(name: url.lastPathComponent, bytes: [UInt8](data)))
            }
            self.logUpload = LogUpload(jobs: jobs, onFileSent: onFileSent, onProgress: onProgress)
            self.sendNextLogChunk()
        }
    }

    /// An upload in progress (`queue`-confined, like everything it touches).
    private struct LogUpload {
        struct Job { let name: String; let bytes: [UInt8] }
        let jobs: [Job]
        let totalBytes: Int
        let onFileSent: @Sendable (_ name: String, _ size: Int) -> Void
        let onProgress: @Sendable (String) -> Void
        var job = 0, offset = 0, sent = 0

        init(jobs: [Job], onFileSent: @escaping @Sendable (String, Int) -> Void,
             onProgress: @escaping @Sendable (String) -> Void) {
            self.jobs = jobs
            self.totalBytes = jobs.reduce(0) { $0 + $1.bytes.count }
            self.onFileSent = onFileSent
            self.onProgress = onProgress
        }
    }

    /// `queue`.
    private var logUpload: LogUpload?
    private static let logChunkBytes = 2 << 10
    private static let logChunkInterval = 0.125

    /// `queue`. Send the next chunk of `logUpload` and schedule the one after.
    private func sendNextLogChunk() {
        guard var upload = logUpload else { return }
        let report = upload.onProgress
        guard upload.job < upload.jobs.count else {
            let done = "sent \(upload.jobs.count) log(s), \(upload.totalBytes / 1024) KB, to the host"
            logUpload = nil
            DispatchQueue.main.async { report(done) }
            return
        }
        let current = upload.jobs[upload.job]
        let end = min(current.bytes.count, upload.offset + Self.logChunkBytes)
        guard engine.sendViewerLogChunk(name: current.name, offset: UInt32(upload.offset),
                                        total: UInt32(current.bytes.count),
                                        data: Array(current.bytes[upload.offset..<end])) else {
            logUpload = nil
            DispatchQueue.main.async { report("log upload stopped — session ended") }
            return
        }
        upload.sent += end - upload.offset
        upload.offset = end
        if upload.offset >= current.bytes.count {
            let fileSent = upload.onFileSent, size = current.bytes.count
            DispatchQueue.main.async { fileSent(current.name, size) }
            upload.job += 1
            upload.offset = 0
        }
        if upload.sent % (32 << 10) < Self.logChunkBytes || upload.job == upload.jobs.count {
            let pct = upload.totalBytes == 0 ? 100 : upload.sent * 100 / upload.totalBytes
            DispatchQueue.main.async { report("sending logs to the host… \(pct)%") }
        }
        logUpload = upload
        queue.asyncAfter(deadline: .now() + Self.logChunkInterval) { [weak self] in
            self?.sendNextLogChunk()
        }
    }

    public func hostSupportsVirtualDisplay() -> Bool { session.hostSupportsVirtualDisplay() }

    public func hostSupportsWindowList() -> Bool { session.hostSupportsWindowList() }
    /// Ask the host to enumerate + send its window list.
    public func requestWindowList() { session.requestWindowList() }
    /// Pick a window (the host swaps its capture filter and re-HELLOs in
    /// place — see onGeometryChanged).
    public func selectWindow(_ id: UInt32) { session.selectWindow(id) }
    /// Display choice (§4.10): True when the host lists screens.
    public func hostSupportsDisplayList() -> Bool { session.hostSupportsDisplayList() }
    /// A screen choice is waiting for its answer.
    public func displaySelectPending() -> Bool { session.displaySelectPending() }
    /// 0 = ask for the list; else share that screen,
    /// with the host placing the pointer at `pointerAt` (global points) if given.
    public func selectDisplay(_ id: UInt32, pointerAt point: (x: Int32, y: Int32)? = nil) {
        if id != 0 {
            guard displayPicker.pick(id) else { return }
            onDisplayPickerChanged?()
        }
        session.selectDisplay(id, pointerAt: point)
    }
    /// A window-chrome action (fullscreen / resize / endSession).
    public func windowControl(action: UInt8, width: Int = 0, height: Int = 0) {
        session.windowControl(action: action, width: width, height: height)
    }

    /// In-session geometry change (re-HELLO on the live connection): the canvas
    /// was reconfigured to `grid` without a reconnect. Fired on the main
    /// thread; the app opens or rebuilds the present surfaces to the new grid.
    public var onGeometryChanged: ((_ grid: TileGrid) -> Void)?
    /// Main thread: the HELLO configured the canvas (once a connection), with
    /// its grid — what an app polled `configuredGrid` for.
    public var onConfigured: ((TileGrid) -> Void)?
    /// Main thread: the `ViewerEngine.gridEpoch` of the canvas grid the app
    /// was last handed (`onConfigured`, `onGeometryChanged`), set once its
    /// handler has run: the grid each input the person sends is mapped in.
    /// Nil before the first.
    public private(set) var announcedGridEpoch: UInt64?
    /// Main thread: the app maps input with the engine's grid. False from an
    /// in-session reconfigure on the apply queue (whose HELLO_OK lets the host
    /// admit input at the new size) until its hop here: input the app maps
    /// meanwhile is in the old grid's pixels.
    public var inputGridIsCurrent: Bool {
        Self.inputGridIsCurrent(announcedEpoch: announcedGridEpoch, configuredEpoch: session.configuredGridEpoch)
    }

    /// `inputGridIsCurrent` for an app told of the grid of `announcedEpoch` while the engine has the grid of
    /// `configuredEpoch`: nothing told yet (no canvas maps input), or the same grid installed once (a re-HELLO at
    /// the same size is another grid).
    public static func inputGridIsCurrent(announcedEpoch: UInt64?, configuredEpoch: UInt64) -> Bool {
        guard let announcedEpoch else { return true }
        return announcedEpoch == configuredEpoch
    }

    /// Main thread: input the person maps in a grid the engine has left by
    /// the time its send runs on `queue` is dropped there (a move or a press;
    /// `inputNeedsItsGrid`). Between the check at recognition
    /// (`inputGridIsCurrent`) and that send, a HELLO already queued can
    /// install a new grid and answer HELLO_OK, after which the host admits
    /// input at the new grid's pixels. Off by default (upstream's behaviour);
    /// a fork whose host keeps input flowing across an in-session reconfigure
    /// turns it on. Releases, keys and scrolls always go.
    public var dropsInputMappedInLeftGrid = false

    /// Inputs `dropsInputMappedInLeftGrid` dropped on `queue`. Any thread.
    public var inputsDroppedForLeftGrid: Int { leftGridDrops.load(ordering: .relaxed) }
    private let leftGridDrops = Atomic<Int>(0)

    /// An input whose canvas position is what it does: a move (a drag, with a button held) or a button press. A
    /// release goes wherever it was mapped (nothing may stay held on the host), a key has no position, and the
    /// host scrolls at its own pointer.
    public static func inputNeedsItsGrid(kind: UInt8) -> Bool {
        let base = kind & InputFlags.kindMask
        return base == 1 || base == 2
    }

    /// Whether an input mapped in the grid of `mappedInGridEpoch` (nil: unknown, unchecked) may still go once the
    /// engine has the grid of `engineGridEpoch` (`queue`, right before the send).
    public static func queuedInputStillMaps(kind: UInt8, mappedInGridEpoch: UInt64?, engineGridEpoch: UInt64) -> Bool {
        guard let mappedInGridEpoch, inputNeedsItsGrid(kind: kind) else { return true }
        return mappedInGridEpoch == engineGridEpoch
    }

    /// Main thread: real content reached the canvas grid it carries (first
    /// after configuring, and again after each in-session reconfigure) —
    /// what an app polled `hasPicture` for. A wait that begins later checks
    /// `hasPicture` once, since the content may already be there.
    public var onPictureReady: ((TileGrid) -> Void)?

    /// Cursor as metadata: cursor state for the present-time composite (main thread).
    public var onCursorUpdate: (() -> Void)? // main thread
    public private(set) var cursorX = 0
    public private(set) var cursorY = 0
    public private(set) var cursorVisible = false
    public private(set) var cursorImage: CGImage?
    public private(set) var cursorHotspot = CGPoint.zero // image pixels
    /// The pointer image's pixels per point on the host (1 or 2): its size on screen is
    /// `cursorImage`'s pixels divided by this, whatever the picture's zoom.
    public private(set) var cursorScale: CGFloat = 1

    /// First-picture timing (see SessionMilestones): session start and
    /// transport-ready times (MonotonicClock µs), and whether the one-time
    /// `first_picture` line was taken (non-zero: taken; any thread — the
    /// present path's queue hop takes it, or a landed frame on main).
    private var sessionStartUS: UInt64 = 0
    private var transportReadyUS: UInt64 = 0 // queue
    private let firstPictureTaken = Atomic<Int>(0)

    /// Queue only (the present path's blit hop). The engine's milestones the
    /// first time a blit carries content; nil afterwards.
    public func takeFirstPicture() -> SessionMilestones? {
        guard firstPictureTaken.load(ordering: .relaxed) == 0, engine.milestones.firstContentUS != 0,
              firstPictureTaken.add(1, ordering: .sequentiallyConsistent).oldValue == 0 else { return nil }
        return engine.milestones
    }

    /// Queue only, as a present starts: the engine's milestones if its frame would be the first
    /// picture, not taken — the frame takes them as it lands on glass (`landFirstPicture`), so a
    /// present whose frame never shows (a failed GPU pass, one for a replaced presenter) doesn't.
    public func firstPictureCandidate() -> SessionMilestones? {
        guard firstPictureTaken.load(ordering: .relaxed) == 0, engine.milestones.firstContentUS != 0 else { return nil }
        return engine.milestones
    }

    /// Main thread: a frame `firstPictureCandidate` gave `m` to is on glass. Logs `first_picture`
    /// the first time (later candidates, and frames after `takeFirstPicture`, log nothing).
    public func landFirstPicture(_ m: SessionMilestones, presentedUS: UInt64) {
        guard claimFirstPicture() else { return }
        logFirstPicture(m, presentedUS: presentedUS)
    }

    /// Takes the one-time `first_picture`: true the first time only. Any thread.
    func claimFirstPicture() -> Bool {
        firstPictureTaken.add(1, ordering: .sequentiallyConsistent).oldValue == 0
    }

    /// Main thread: that blit is on glass. One line per session, every time
    /// in ms after session_start ("-" = never happened).
    public func logFirstPicture(_ m: SessionMilestones, presentedUS: UInt64) {
        let t0 = sessionStartUS
        func ms(_ us: UInt64) -> String { us == 0 || us < t0 ? "-" : String((us - t0) / 1000) }
        SessionLog.shared.write("first_picture",
            "presented_ms=\(ms(presentedUS)) ready_ms=\(ms(transportReadyUS)) hello_ms=\(ms(m.firstHelloUS))"
            + " hellos=\(m.hellos) configured_ms=\(ms(m.runningUS)) video_start_ms=\(ms(m.videoStartUS))"
            + " video_rx_ms=\(ms(m.firstVideoRxUS)) video_bytes=\(m.firstVideoBytes) video_sync=\(m.firstVideoSync ? 1 : 0)"
            + " video_decoded_ms=\(ms(m.firstVideoAppliedUS)) tile_ms=\(ms(m.firstTileUS)) keyframe_ms=\(ms(m.firstKeyframeUS))"
            + " early_geo=\(m.earlyGeometryField) surfaces=\(presenterSurfaces)")
    }

    public func start() {
        sessionStartUS = MonotonicClock.nowUS
        SessionLog.shared.write("session_start", "\(sessionTarget)"
            + " host_fp=\(session.pinnedHostFingerprint.isEmpty ? "tofu" : String(session.pinnedHostFingerprint.prefix(16)))"
            + " viewer_fp=\(session.viewerFingerprint.prefix(16))"
            + " cursor=\(cursorMode)")
        startTelemetry()
        queue.async { [engine] in // where the GPU composite stands as the session starts
            let state = switch engine.gpuCompositeState {
            case .off: "off"
            case .pending: "pending"
            case .active: "active"
            case let .failed(reason): "failed fallback=\(reason)"
            }
            SessionLog.shared.write("gpu_composite", "state=\(state)")
        }
        if let point = InputProbe.configured() {
            inputProbe = InputProbe(
                point: point,
                clock: { SurfacePresenter.uptimeUS() },
                after: { delayUS, work in
                    nonisolated(unsafe) let work = work
                    DispatchQueue.main.asyncAfter(deadline: .now() + .microseconds(Int(delayUS))) { work() }
                },
                send: { [weak self] kind, x, y, a, b in self?.sendInput(kind: kind, x: x, y: y, a: a, b: b) },
                log: { kind, fields in SessionLog.shared.write(kind, fields) })
        }
        session.onStatus = { [weak self] text in self?.onStatus(text) }
        session.onTransportReady = { [weak self] in // queue
            guard let self else { return }
            if self.transportReadyUS == 0 { self.transportReadyUS = MonotonicClock.nowUS }
            if self.sessionActivity == nil, !self.pausedNow {
                self.sessionActivity = ProcessInfo.processInfo.beginActivity(
                    options: [.userInitiated, .latencyCritical],
                    reason: "glassact session active")
            }
        }
        session.onTransportEnded = { [weak self] in // queue
            // Nothing for the input probe to click at: its summary goes out now.
            DispatchQueue.main.async { [weak self] in // nothing to pick until the next session's list
                guard let self else { return }
                self.sessionRunning = false
                self.sendsScrollPhases = false
                self.displayPicker.sessionEnded()
                self.onDisplayPickerChanged?()
                self.inputProbe?.stop()
            }
            guard let self, let token = self.sessionActivity else { return }
            ProcessInfo.processInfo.endActivity(token)
            self.sessionActivity = nil
        }
        session.onCursorPos = { [weak self] x, y, visible in
            guard let self else { return }
            self.cursorX = x
            self.cursorY = y
            self.cursorVisible = visible
            self.onCursorUpdate?()
        }
        session.onCursorImage = { [weak self] image, hotspot, scale in
            guard let self else { return }
            self.cursorImage = image
            self.cursorHotspot = hotspot
            self.cursorScale = CGFloat(scale)
            self.onCursorUpdate?()
        }
        session.onClipboard = { [weak self] format, data in
            self?.agentDriver?.noteHostClipboard(format: format, data: data)
            self?.applyInboundClipboard(format, data)
        }
        session.onDisplayList = { [weak self] displays in
            guard let self else { return }
            self.displayPicker.received(displays)
            SessionLog.shared.write("display_list", "count=\(displays.count) shown=\(self.displayPicker.shownID)"
                + " visible=\(self.displayPicker.isVisible ? 1 : 0)")
            self.onDisplayList?(displays)
            self.onDisplayPickerChanged?()
        }
        session.onDisplaySelected = { [weak self] result in
            guard let self else { return }
            self.displayPicker.received(result)
            SessionLog.shared.write("display_selected", "requested=\(result.requestedID) status=\(result.status.rawValue)"
                + " shown=\(result.displayID) picture=\(result.pictureWidth)x\(result.pictureHeight)")
            self.onDisplaySelected?(result)
            self.onDisplayPickerChanged?()
        }
        session.onRunning = { [weak self] caps in
            guard let self else { return }
            self.sessionRunning = true
            self.sendsScrollPhases = ScrollForwarder.sendsPhases(hostCaps: caps)
            SessionLog.shared.write("scroll_phases", "sending=\(self.sendsScrollPhases ? 1 : 0)")
            if self.displayPicker.sessionStarted(hostLists: caps & WireCaps.displayList != 0) {
                self.session.selectDisplay(0)
            }
        }
        session.onWindowList = { [weak self] windows in
            self?.agentDriver?.noteWindowList(windows)
            self?.onWindowList?(windows)
        }
        session.onHostEndedSession = { [weak self] reason in self?.onHostEndedSession?(reason) }
        session.onIncompatibleHost = { [weak self] version in self?.onIncompatibleHost?(version) }
        session.onGeometryChanged = { [weak self] grid in self?.onGeometryChanged?(grid) }
        // The grid is known now; the first picture is still a round trip and a
        // keyframe away, so its surfaces are made meanwhile (kept if the guess was right). On
        // `queue`, before the main-thread callbacks: an in-session reconfigure's pair is then
        // under way while the hop to main (and the canvas's rebuild there) is still to come.
        session.onGridConfigured = { [weak self] grid in
            self?.prepareSurfaces(for: grid)
        }
        session.onConfigured = { [weak self] grid in self?.onConfigured?(grid) }
        session.onPictureReady = { [weak self] grid in self?.onPictureReady?(grid) }
        session.onConnectionFailed = { [weak self] in self?.onConnectionFailed?() }
        session.onHostKeyChanged = { [weak self] expected, presented in self?.onHostKeyChanged?(expected, presented) }
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            self.startClipboardSync { [weak self] fmt, data in
                self?.session.sendClipboard(format: fmt, data: data)
            }
        }
        session.start()
    }

    /// Main thread. Deliberate end of the session: no onConnectionFailed.
    /// `bye`: why, for the host (`ViewerBye`).
    public func stop(bye: UInt8 = ViewerBye.disconnected) {
        inputProbe?.stop()
        stopTelemetry(reason: "stopped")
        clipboardTimer?.invalidate(); clipboardTimer = nil
        queue.async { [self] in
            if let token = sessionActivity {
                ProcessInfo.processInfo.endActivity(token)
                sessionActivity = nil
            }
        }
        session.stop(bye: bye)
    }

    /// Blocks (at most `timeout` s) until the connection has closed: lets a
    /// quitting Viewer's goodbye reach the host.
    public func waitUntilClosed(timeout: Double) { session.waitUntilClosed(timeout: timeout) }

    /// The configured canvas grid (any thread; a snapshot, never a wait on
    /// the apply queue).
    public func configuredGrid() -> TileGrid? { session.configuredGrid() }

    /// Real content has reached the current canvas grid (any thread; a snapshot).
    public var hasPictureNow: Bool { session.hasPictureNow }

    /// The host's caps from its last HELLO (any thread; a snapshot).
    public var hostCaps: UInt32 { session.hostCaps }

    /// Main-thread poll: non-nil once the HELLO has configured the canvas.
    public func configuredGrid(_ done: @escaping @MainActor (TileGrid?) -> Void) { session.configuredGrid(done) }

    /// Main-thread poll: true once the canvas has any content.
    public func hasPicture(_ done: @escaping @MainActor (Bool) -> Void) { session.hasPicture(done) }

    /// Main-thread cache of the engine's PING-derived clock offset (the
    /// engine is queue-confined; the present path must not hop queues). Nil
    /// until the engine has one: a frame's capture time rides the Host's
    /// clock, so without it a latency sample is the two Macs' clock difference
    /// (days of uptime apart, which the window title showed for the first
    /// second or two of a session). It has the fastest recent PING's one-way delay in it
    /// (`ViewerEngine.hostClockOffsetEstimateUS`): a latency taken with it is the pipeline's alone.
    public private(set) var hostClockOffsetUS: Int64?
    /// Main thread: that offset without the one-way delay
    /// (`ViewerEngine.hostClockTrueOffsetEstimateUS`), for a latency that includes the network's.
    /// Set with `hostClockOffsetUS`.
    public private(set) var hostClockTrueOffsetUS: Int64?
    /// Main thread: an offset fetch is on its way back from the engine's queue.
    private var offsetFetchPending = false

    /// Main thread: every flip the present path reports to `recordGlassToGlass`
    /// — its capture timestamps (the Host's clock, raw) and the Viewer's
    /// `MonotonicClock` at the flip (DESIGN §15: audio lip sync).
    public var onPicturePresented: ((_ captureTimestampsUS: [UInt64], _ presentedUS: UInt64) -> Void)?

    /// Called by the present path (main thread) as a frame flips, with its
    /// capture timestamps (the Host's clock) and the Viewer's `MonotonicClock`
    /// at the flip. Dropped until the clock offset is known, which this then
    /// fetches at once rather than at the next 2 s refresh.
    ///
    /// Two figures: `g2g`, from the capture to the layer flip, the network's estimated baseline
    /// one-way delay included (the display's scan-out after the flip isn't); and `c2f_pipe`, the
    /// same without that baseline, which is what `g2g` was in older logs.
    public func recordGlassToGlass(captureTimestampsUS: [UInt64], presentedUS: UInt64) {
        onPicturePresented?(captureTimestampsUS, presentedUS)
        guard !captureTimestampsUS.isEmpty else { return }
        guard let offset = hostClockOffsetUS, let trueOffset = hostClockTrueOffsetUS else {
            fetchHostClockOffset()
            return
        }
        telemetryPipeline.append(contentsOf: Self.glassToGlassUS(
            captureTimestampsUS: captureTimestampsUS, presentedUS: presentedUS, hostClockOffsetUS: offset))
        recordGlassToGlass(Self.glassToGlassUS(captureTimestampsUS: captureTimestampsUS, presentedUS: presentedUS,
                                               hostClockOffsetUS: trueOffset))
    }

    /// Capture → present latency per timestamp: the Viewer's time at the
    /// present minus the capture time moved onto the Viewer's clock (0 where
    /// the offset's error puts it before the capture).
    static func glassToGlassUS(captureTimestampsUS: [UInt64], presentedUS: UInt64, hostClockOffsetUS offset: Int64) -> [UInt64] {
        let now = Int64(bitPattern: presentedUS)
        return captureTimestampsUS.map {
            let g2g = now &- (Int64(bitPattern: $0) &+ offset)
            return g2g > 0 ? UInt64(g2g) : 0
        }
    }

    private func fetchHostClockOffset() {
        guard !offsetFetchPending else { return }
        offsetFetchPending = true
        queue.async { [weak self] in
            guard let self else { return }
            let offsets = self.hostClockOffsetsOnQueue()
            DispatchQueue.main.async {
                self.offsetFetchPending = false
                self.setHostClockOffsets(offsets)
            }
        }
    }

    /// `queue`: the engine's two clock offsets, nil before its first PING.
    private func hostClockOffsetsOnQueue() -> (offset: Int64, trueOffset: Int64)? {
        guard let offset = engine.hostClockOffsetEstimateUS,
              let trueOffset = engine.hostClockTrueOffsetEstimateUS else { return nil }
        return (offset, trueOffset)
    }

    /// Main thread.
    private func setHostClockOffsets(_ offsets: (offset: Int64, trueOffset: Int64)?) {
        guard let offsets else { return }
        hostClockOffsetUS = offsets.offset
        hostClockTrueOffsetUS = offsets.trueOffset
    }

    /// Capture→present latency samples (µs). Main thread. No sorting or formatting here:
    /// the session log's 5 s `stats` line carries this interval's percentiles (`g2g_p50_ms` …),
    /// `session_end` the session's, and the title bar its median.
    func recordGlassToGlass(_ samples: [UInt64]) {
        telemetryG2G.append(contentsOf: samples)
        g2gLock.lock()
        g2gSamplesUS.append(contentsOf: samples)
        if g2gSamplesUS.count > 5000 {
            g2gSamplesUS.removeFirst(g2gSamplesUS.count - 5000)
        }
        g2gLock.unlock()
        if Date().timeIntervalSince(lastG2GPrint) >= 2 {
            lastG2GPrint = Date()
            // Snapshot engine state on its queue: offset for the next g2g
            // window, stats for the diagnostic line.
            queue.async { [weak self] in
                guard let self else { return }
                let offsets = self.hostClockOffsetsOnQueue()
                let s = self.engine.stats
                DispatchQueue.main.async { self.setHostClockOffsets(offsets) }
                let codec = self.engine.activeVideoCodec.map(VideoCodec.name) ?? "off"
                let diag = "applied \(s.recordsApplied) · stale \(s.recordsStale)"
                    + " · deltas \(s.deltasApplied)/\(s.deltaBaseMisses) miss"
                    + " · reasm-exp \(s.reasmExpired) · scrolls \(s.scrollsApplied)"
                    + " · video \(s.videoFramesApplied) [\(codec)] · kf \(s.keyframesApplied)"
                    + " · cache \(s.cacheRefsApplied)/\(s.cacheRefMisses) miss"
                print("glassact-viewer: \(diag)")
                Self.log.notice("\(diag, privacy: .public)")
            }
        }
    }

    // Title-bar bandwidth/framerate: rates between consecutive samples of
    // the engine's counters. State is only touched on `queue`.
    private var bwLastBytes = 0
    private var bwLastVideoFrames = 0
    private var bwLastSampleUS: UInt64 = 0

    /// Received bandwidth + video framerate, plus the active codec — e.g.
    /// "623 KB/s · 42 fps (HEVC)". Computed on the apply queue, delivered on
    /// main: a `queue.sync` from the 1 s title poll would block the main
    /// thread on apply work up to 33 % of the time.
    public func bandwidthSummary(_ done: @escaping @MainActor (String?) -> Void) {
        queue.async { [self] in
            let line = bandwidthSummaryOnQueue()
            DispatchQueue.main.async { MainActor.assumeIsolated { done(line) } }
        }
    }

    /// `queue` only.
    private func bandwidthSummaryOnQueue() -> String? {
        do {
            let now = MonotonicClock.nowUS
            let bytes = engine.stats.bytesIn
            let frames = engine.stats.videoFramesApplied
            defer { bwLastBytes = bytes; bwLastVideoFrames = frames; bwLastSampleUS = now }
            guard bwLastSampleUS > 0, now > bwLastSampleUS, bytes >= bwLastBytes else { return nil }
            let dt = Double(now - bwLastSampleUS) / 1_000_000
            let kbps = Double(bytes - bwLastBytes) * 8 / dt / 1000
            var line = kbps >= 1000
                ? String(format: "%.1f Mbps", kbps / 1000)
                : String(format: "%.0f Kbps", kbps)
            guard let codec = engine.activeVideoCodec else { return line }
            let fps = Double(frames - bwLastVideoFrames) / dt
            line += String(format: " · %.0f fps (%@)", fps.rounded(), VideoCodec.name(codec))
            return line
        }
    }

    /// Median glass-to-glass latency, once there are enough samples.
    public func glassToGlassMedianMS() -> Double? {
        g2gLock.lock()
        let sorted = g2gSamplesUS.sorted()
        g2gLock.unlock()
        guard sorted.count >= 20 else { return nil }
        return Double(sorted[sorted.count / 2]) / 1000.0
    }

    // MARK: - Session log telemetry (main thread)

    /// Main thread: whether the input probe runs (`InputProbe`) — the canvas
    /// view then hands each landed present's surface to `probePresented`.
    public var inputProbeActive: Bool { inputProbe != nil }

    /// Main thread, only while `inputProbeActive`: a present landed on
    /// `surface` (the canvas's size, BGRA); the probe reads its one pixel.
    public func probePresented(surface: IOSurface) {
        guard let probe = inputProbe, !probe.isFinished else { return }
        let width = IOSurfaceGetWidth(surface), height = IOSurfaceGetHeight(surface)
        guard width > 0, height > 0 else { return }
        let x = min(width - 1, Int(probe.point.nx * Double(width)))
        let y = min(height - 1, Int(probe.point.ny * Double(height)))
        IOSurfaceLock(surface, .readOnly, nil)
        let base = IOSurfaceGetBaseAddress(surface)
        let pixel = base.advanced(by: y * IOSurfaceGetBytesPerRow(surface) + x * 4).loadUnaligned(as: UInt32.self)
        IOSurfaceUnlock(surface, .readOnly, nil)
        probe.presented(pixelValue: pixel, width: width, height: height)
    }

    /// Main thread: a landed present — its blit cost and blit→flip delay,
    /// and the gap since the previous present (judder, `present_gap`).
    /// `gpuUS`: the GPU composite's pass, when it had one.
    public func recordPresent(blitUS: UInt64, flipDelayUS: UInt64, gpuUS: UInt64 = 0) {
        telemetryBlits.append(blitUS)
        telemetryFlipDelays.append(flipDelayUS)
        if gpuUS > 0 { telemetryGPUComposite.append(gpuUS) }
        if let gap = presentGaps.note(nowUS: SurfacePresenter.uptimeUS()) {
            telemetryPresentGaps.append(gap)
        }
    }

    /// Main thread: how the picture reaches the display now — 0, the canvas's layer; 1 or 2, a Metal
    /// layer of its own (the Mac canvas's `MetalDirectMode`).
    public var metalDirectMode = 0 {
        didSet { telemetryMetalDirect = max(telemetryMetalDirect, metalDirectMode) }
    }

    /// Main thread: a Metal layer's present reached the display (`MTLDrawable.presentedTime`) this
    /// long after its frame landed: what `g2g`, which ends at the flip, leaves out.
    public func recordFlipToGlass(us: UInt64, metalDirectMode: Int) {
        telemetryFlipToGlass.append(us)
        telemetryMetalDirect = max(telemetryMetalDirect, metalDirectMode)
    }

    /// A repeating timer on the main queue (`DispatchSource`): it fires in
    /// every run-loop mode, unlike a `Timer` scheduled in the default mode,
    /// which an open menu holds back (a 2 s "stall" that was a menu).
    public static func mainQueueTimer(every interval: DispatchTimeInterval,
                                      _ handler: @escaping @Sendable () -> Void) -> any DispatchSourceTimer {
        let timer = DispatchSource.makeTimerSource(queue: .main)
        timer.schedule(deadline: .now() + interval, repeating: interval)
        timer.setEventHandler(handler: handler)
        timer.resume()
        return timer
    }

    private func startTelemetry() {
        // Main-thread stalls: how long each of main's run-loop passes ran before the next began or
        // the loop slept. The common modes include a menu's tracking and a modal panel, whose
        // nested passes count as their own, so an open menu isn't a stall.
        let activities: CFRunLoopActivity = [.beforeTimers, .beforeWaiting, .afterWaiting]
        let observer = CFRunLoopObserverCreateWithHandler(nil, activities.rawValue, true, 0) { [weak self] _, activity in
            guard let self else { return }
            let now = SurfacePresenter.uptimeUS()
            if let since = self.mainBusySinceUS {
                let busy = now - since
                self.telemetryStallMaxUS = max(self.telemetryStallMaxUS, busy)
                if busy > 50_000 { self.telemetryStalls50 += 1 }
                if busy > 250_000 { self.telemetryStalls250 += 1 }
            }
            self.mainBusySinceUS = activity == .beforeWaiting ? nil : now
        }
        CFRunLoopAddObserver(CFRunLoopGetMain(), observer, .commonModes)
        stallObserver = observer
        telemetryTimer = Self.mainQueueTimer(every: .seconds(5)) { [weak self] in
            self?.writeTelemetryLine()
        }
        telemetryLastUS = SurfacePresenter.uptimeUS()
    }

    private func stopTelemetry(reason: String) {
        guard telemetryTimer != nil else { return }
        writeTelemetryLine()
        if let stallObserver { CFRunLoopObserverInvalidate(stallObserver) }
        stallObserver = nil
        telemetryTimer?.cancel(); telemetryTimer = nil
        g2gLock.lock()
        let all = g2gSamplesUS
        g2gLock.unlock()
        let g2g = LatencySummary(all)?.fields("g2g_session") ?? "g2g_session_n=0"
        // The engine's totals, read on its queue: main never waits on apply
        // work. Ahead of the stop's own blocks on that queue, so a quitting
        // Viewer's `waitUntilClosed` covers this line too.
        queue.async { [engine] in
            let s = engine.stats
            SessionLog.shared.write("session_end", "reason=\(reason)"
                + " rx_bytes=\(s.bytesIn) dgrams=\(s.datagramsReceived) records_applied=\(s.recordsApplied)"
                + " video_frames=\(s.videoFramesApplied) keyframes=\(s.keyframesApplied)"
                + " malformed=\(s.malformedDatagrams) records_nacked=\(s.recordsRejectedNacked)"
                + " " + g2g)
        }
    }

    /// Main thread, every 5 s: engine deltas (snapshotted on the apply
    /// queue) + this interval's present / latency / stall numbers.
    private func writeTelemetryLine() {
        let now = SurfacePresenter.uptimeUS()
        let seconds = Double(now - telemetryLastUS) / 1_000_000
        telemetryLastUS = now
        // (`c2f_pipe_*` has `g2g`'s samples less the network's baseline: none without them)
        let g2g = (LatencySummary(telemetryG2G)?.fields("g2g") ?? "g2g_n=0")
            + (LatencySummary(telemetryPipeline).map { " " + $0.fields("c2f_pipe") } ?? "")
        let blit = LatencySummary(telemetryBlits)?.fields("blit") ?? "blit_n=0"
        let flip = LatencySummary(telemetryFlipDelays)?.fields("blit_to_flip") ?? "blit_to_flip_n=0"
        let glass = telemetryMetalDirect > 0 || !telemetryFlipToGlass.isEmpty
            ? " " + (LatencySummary(telemetryFlipToGlass)?.fields("flip_to_glass") ?? "flip_to_glass_n=0")
                + " metal_direct=\(telemetryMetalDirect)"
            : ""
        let gaps = LatencySummary(telemetryPresentGaps)?.fields("present_gap") ?? "present_gap_n=0"
        let stall = String(format: "main_stall_max_ms=%.1f main_stalls_50ms=%d main_stalls_250ms=%d",
                           Double(telemetryStallMaxUS) / 1000, telemetryStalls50, telemetryStalls250)
        let presents = telemetryBlits.count
        let gpuComposite = LatencySummary(telemetryGPUComposite)?.fields("gpu_composite") ?? "gpu_composite_n=0"
        telemetryGPUComposite.removeAll(keepingCapacity: true)
        telemetryG2G.removeAll(keepingCapacity: true)
        telemetryPipeline.removeAll(keepingCapacity: true)
        telemetryBlits.removeAll(keepingCapacity: true)
        telemetryFlipDelays.removeAll(keepingCapacity: true)
        telemetryFlipToGlass.removeAll(keepingCapacity: true)
        telemetryMetalDirect = metalDirectMode
        telemetryPresentGaps.removeAll(keepingCapacity: true)
        telemetryStallMaxUS = 0; telemetryStalls50 = 0; telemetryStalls250 = 0
        let local = "presents=\(presents) \(g2g) \(blit) \(flip)\(glass) \(gaps) \(stall)"
            + " occluded=\(occluded ? 1 : 0) paused=\(pausedNow ? 1 : 0) presented_scale_pct=\(lastSentScalePct)"
            + " \(gpuComposite)" + (inputWaits.takeFields().map { " " + $0 } ?? "")
        // Input the person made that never left (darko-display): this interval's, by reason,
        // only the non-zero ones — the app's (off the picture), the queue's (a grid left; not
        // running, below, from the engine's stats) and the fork's (`telemetryExtraFields`).
        var drops = TelemetryFields()
        drops.drop("off_picture", offPictureDrops, telemetryPrevOffPicture)
        telemetryPrevOffPicture = offPictureDrops
        let leftGrid = leftGridDrops.load(ordering: .relaxed)
        drops.drop("left_grid", leftGrid, telemetryPrevLeftGrid)
        telemetryPrevLeftGrid = leftGrid
        let extraFields = telemetryExtraFields?() ?? ""
        let mainDrops = drops
        let previous = telemetryPrevStats
        queue.async { [weak self] in
            guard let self else { return }
            let stats = self.engine.stats
            let offset = self.engine.hostClockOffsetEstimateUS.map { String(format: "%.1f", Double($0) / 1000) } ?? "na"
            let oneWay = String(format: "%.1f", Double(self.engine.hostClockMinOneWayEstimateUS ?? 0) / 1000)
            let codec = self.engine.activeVideoCodec.map(VideoCodec.name) ?? "off"
            let grid = self.engine.grid.map { "\($0.width)x\($0.height)" } ?? "none"
            let engineFields = stats.intervalFields(since: previous ?? stats, seconds: seconds)
            var inputFields = mainDrops
            // (since the engine began, on the first line: drops before the first HELLO count)
            inputFields.drop("not_running", stats.inputsDroppedNotRunning, previous?.inputsDroppedNotRunning ?? 0)
            inputFields.append(extraFields)
            let input = inputFields.isEmpty ? "" : " " + inputFields.text
            DispatchQueue.main.async {
                self.telemetryPrevStats = stats
                SessionLog.shared.write("stats", String(format: "interval_s=%.1f", seconds)
                    + " \(engineFields) \(local) codec=\(codec) canvas=\(grid) host_offset_ms=\(offset) one_way_ms=\(oneWay)"
                    + input)
            }
        }
    }
}

/// How long this Viewer's input waited between the 5 s stats lines: from main handing an event to
/// the engine queue until its turn there (`in_q`), and then in the engine's send (`in_send`).
/// Locked, not hopped to main: a mouse moves over a hundred times a second.
final class InputWaits: Sendable {
    private struct Samples {
        var queueUS: [UInt64] = []
        var sendUS: [UInt64] = []
    }
    private let samples = Mutex(Samples())

    func note(enqueuedUS: UInt64, dequeuedUS: UInt64, sentUS: UInt64) {
        samples.withLock {
            $0.queueUS.append(dequeuedUS > enqueuedUS ? dequeuedUS - enqueuedUS : 0)
            $0.sendUS.append(sentUS > dequeuedUS ? sentUS - dequeuedUS : 0)
        }
    }

    /// The samples since the last call as stats-line fields (0.01 ms: a send takes microseconds),
    /// and starts over; nil when no input was sent.
    func takeFields() -> String? {
        let taken = samples.withLock { held in
            defer { held = Samples() }
            return held
        }
        guard let queue = LatencySummary(taken.queueUS), let send = LatencySummary(taken.sendUS) else { return nil }
        func ms(_ us: UInt64) -> String { String(format: "%.2f", Double(us) / 1000) }
        return "in_q_n=\(queue.count) in_q_p50_ms=\(ms(queue.p50US)) in_q_p95_ms=\(ms(queue.p95US))"
            + " in_q_max_ms=\(ms(queue.maxUS)) in_send_p95_ms=\(ms(send.p95US))"
    }
}

/// A device's clipboard as the session syncs it (main thread). The Mac's
/// leaves a password manager's concealed items out (§13); an iPad's shares
/// nothing outward, since reading the clipboard there asks the person
/// each time.
public protocol ViewerPasteboard: AnyObject {
    /// Whether polling can find text to send. Receiving copies does not require polling.
    var sharesTextOutward: Bool { get }
    /// Bumped by every change, this app's own writes included.
    var changeCount: Int { get }
    /// The text to send the host, or nil: none, or not to be shared.
    func shareableText() -> String?
    /// The host's clipboard text, replacing this device's.
    func setText(_ text: String)
}

public extension ViewerPasteboard {
    var sharesTextOutward: Bool { true }
}

/// Something made ahead for a grid, off the thread that takes it (the Viewer's present surfaces,
/// made during the handshake). `begin` starts one for a grid (nil: one for it is already under way
/// or made); `finish` keeps what `begin`'s generation made, unless something moved the slot on since;
/// `take` hands it over once, when it's for the grid asked, and either way moves the slot on, so a
/// thing still being made is dropped when it finishes instead of held for a window that never asks
/// again (at 4K, three canvas-sized IOSurfaces). Value type; the caller keeps it under its lock.
struct PreparedSlot<Payload> {
    private(set) var generation = 0
    private(set) var grid: TileGrid?
    private(set) var made: Payload?

    mutating func begin(grid: TileGrid) -> Int? {
        guard self.grid != grid else { return nil }
        generation += 1
        self.grid = grid
        made = nil
        return generation
    }

    mutating func finish(generation: Int, _ payload: Payload) {
        if generation == self.generation, grid != nil { made = payload }
    }

    mutating func take(grid: TileGrid) -> Payload? {
        let hit = self.grid == grid ? made : nil
        generation += 1
        self.grid = nil
        made = nil
        return hit
    }
}

extension PreparedSlot: Sendable where Payload: Sendable {}
