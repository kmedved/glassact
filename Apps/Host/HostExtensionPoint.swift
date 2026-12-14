import AppKit
import ApplicationServices
import CoreGraphics
import GlassActCore
import GlassActTransport

// Extension seams for a fork's Host app (DESIGN §15). A fork compiles these
// app sources unchanged and supplies `makeHostExtensions()` in a file of its
// own instead of `HostExtensions+Default.swift`; upstream's project compiles
// the default, which returns none, so every seam below is a no-op there.

// A fork's command line: `handleHostCLI(CommandLine.arguments)`, defined
// beside `makeHostExtensions()`, is the very first thing `HostAppDelegate.main`
// runs, before the build line is printed and before `NSApplication` exists,
// so a command that prints machine-readable output (`--json`) owns stdout. An
// exit code ends the process with it (the app never starts); nil, the Host
// launches as usual. Upstream's default returns nil.

/// App-level hooks. Main thread.
@MainActor
protocol HostExtension: AnyObject {
    /// Once, at the end of `applicationDidFinishLaunching`, after the Host
    /// started listening.
    func hostDidLaunch(_ controller: HostController)
    /// Items for the status menu's Options section, built each time it opens.
    func statusMenuItems() -> [NSMenuItem]
    /// The per-session half, read once at launch.
    var session: (any HostSessionExtension)? { get }
}

extension HostExtension {
    func hostDidLaunch(_ controller: HostController) {}
    func statusMenuItems() -> [NSMenuItem] { [] }
    var session: (any HostSessionExtension)? { nil }
}

/// Per-session hooks, each on the queue it names. `configure` runs for
/// every engine the Host builds: a session's first and each in-session
/// rebuild (resize, display pick, auto-scale), before its HELLO.
protocol HostSessionExtension: AnyObject, Sendable {
    /// encodeQueue, before `start` and after `sessionBegan`: set the engine's
    /// flags and callbacks (they don't carry over from the engine it replaces).
    func configure(engine: HostEngine, transport: QUICTransport, controls: any HostControls)
    /// encodeQueue: each video encoder as the engine makes it (e.g. to cap
    /// its bitrate). Returns the encoder the engine uses.
    func wrapEncoder(_ encoder: any VideoRegionEncoder) -> any VideoRegionEncoder
    /// Main thread: a viewer's session is up — its transport ready, its peer
    /// known (`transport.peerCertificate`, `remoteAddress`) — before its
    /// engine starts (its HELLO). `configure` for that engine comes after.
    @MainActor func sessionBegan(transport: QUICTransport)
    /// Main thread: that session ended.
    @MainActor func sessionEnded()
    /// Main thread: may link pressure halve the capture (§4.9) now?
    @MainActor func allowsAutoScale() -> Bool
    /// Main thread: what capture shows changed (window, display, virtual
    /// display), coalesced per main-queue turn.
    @MainActor func captureTargetChanged(_ target: HostCaptureTarget)
    /// encodeQueue, once per status line (every ~2 s while it encodes):
    /// input the extension dropped since its last answer, by reason, as
    /// `in_drop_<reason>=N` fields (only the non-zero ones; "" for none).
    /// darko-display Wave 11.
    func inputDropFields() -> String
    /// encodeQueue, once per status line: which of the extension's own A/B
    /// features fired since its last answer, as `name=value` fields (only
    /// what fired; "" for none), joined to the line's `ab` group after the
    /// engine's (`HostFeatureActivity`). darko-display Wave 11.
    func featureActivityFields() -> String
}

extension HostSessionExtension {
    func configure(engine: HostEngine, transport: QUICTransport, controls: any HostControls) {}
    func wrapEncoder(_ encoder: any VideoRegionEncoder) -> any VideoRegionEncoder { encoder }
    @MainActor func sessionBegan(transport: QUICTransport) {}
    @MainActor func sessionEnded() {}
    @MainActor func allowsAutoScale() -> Bool { true }
    @MainActor func captureTargetChanged(_ target: HostCaptureTarget) {}
    func inputDropFields() -> String { "" }
    func featureActivityFields() -> String { "" }
}

/// What capture shows.
struct HostCaptureTarget: Equatable, Sendable {
    /// The shared window in single-window mode, else 0 (the full display).
    var windowID: UInt32
    /// The physical display shared, nil while nothing is captured.
    var sharedDisplayID: CGDirectDisplayID?
    /// The virtual display made for the viewer (geoMode 4), if one exists:
    /// the physical displays mirror it while it does.
    var virtualDisplayID: CGDirectDisplayID?
    /// The shared window's app in single-window mode (the window the viewer
    /// picked), else nil.
    var windowOwnerPID: pid_t?
    var windowOwnerName: String?
}

/// What an extension may ask of the Host. `HostController` conforms.
protocol HostControls: AnyObject, Sendable {
    /// Any thread: the queue the engines are confined to, where `configure`
    /// and `wrapEncoder` run.
    var encodeQueue: DispatchQueue { get }
    /// Any thread: the Host's own bandwidth setting (Options › Bandwidth) as
    /// an engine rate limit; each engine has it before `configure`.
    var baseRateLimit: RateLimit { get }
    /// Main thread: capture at `pct` % (50–99) of the full size, or at the
    /// full size (nil or 100). Clears auto-scale's rung first, so a halved
    /// capture comes back too. In session; full-display sessions only. A
    /// later geometry change (a Viewer resize, a display pick) captures at
    /// its own size.
    @MainActor func setCaptureScale(_ pct: Int?)
    /// Main thread: the capture is smaller than its full size by the Host's
    /// own doing — auto-scale's rung (§4.9) or `setCaptureScale` — including
    /// one a session left behind that a reconnect within the disconnect
    /// grace inherits. Full-display captures only (a window's never is).
    /// Each change is followed by an engine rebuild (`configure`).
    @MainActor var captureIsReduced: Bool { get }

    // Input.

    /// encodeQueue (where `HostEngine.onFilterInput` runs), synchronously:
    /// release one key (kind 6, `x` its key code, `a` its flags) or mouse
    /// button (kind 3, `b` the button, at canvas `(x, y)`, `a` the click
    /// count) that this session's input pressed and hasn't released, as the
    /// Viewer's own release would, past `onFilterInput`. Anything else (another
    /// kind, or what the session doesn't hold) is a no-op, so nothing the
    /// person here holds is lifted.
    func injectSyntheticRelease(kind: UInt8, x: Int32, y: Int32, a: Int32, b: Int32)
    /// encodeQueue: the session's input generation changed (an input lease's new generation: a
    /// display or window switch, an engine rebuild, a wake, a blackout). Input already asked to
    /// post (`HostInputInjector`) and not posted yet posts nothing when its turn comes, except a
    /// release of what this session holds; releases asked after this (`injectSyntheticRelease`)
    /// go in order after it.
    func invalidateQueuedInput()

    // Remote paths (DESIGN §6.10, §13).

    /// Main thread: hand an ICE path (a viewer that arrived through internet
    /// signaling) to the listener's server, admitted under the remote policy:
    /// approved non-agent keys only, the one-connection ALPN only, never a
    /// prompt or sign-in. The server owns the path from here; without a
    /// server (not listening) it's cancelled.
    @MainActor func attachRemotePath(_ path: any PacketTransport)
    /// Main thread: hand a nearby link's path (peer-to-peer Wi-Fi while the
    /// Host's pairing window is open) to the listener's server, admitted
    /// under the LOCAL policy (§13): approved keys, the approval prompt and
    /// sign-in, the one-connection ALPN only (a path has no legacy tunnel).
    /// It shares `QUICServer.maxPaths` with ICE. The server owns the path from
    /// here; without a server (not listening) it's cancelled.
    @MainActor func attachLocalPath(_ path: any PacketTransport)
    /// Any thread: `message` signed with this Host's identity key (ECDSA
    /// P-256 over SHA-256, an X9.62 DER signature), or nil (no identity yet,
    /// or the key refused). The key never leaves the Host.
    func signWithHostKey(_ message: Data) -> Data?
    /// Any thread: this Host's identity public key, X9.63 (65 bytes,
    /// uncompressed P-256); its fingerprint is the Host's key fingerprint.
    var hostPublicKeyX963: Data? { get }
    /// Main thread: the approved keys a remote path may admit (non-agent).
    @MainActor var remoteViewerFingerprints: [String] { get }
    /// Main thread: `observer` runs on main after every change to the
    /// approved viewers (an approval, a sign-in, forget, rename, view-only,
    /// and last-seen notes: it can run without a change to the set). Kept
    /// for the Host's lifetime, beside the app's own `onApprovalsChanged`.
    @MainActor func addApprovalsObserver(_ observer: @escaping @MainActor () -> Void)

    // The shared window (single-window mode).

    /// Main thread: the shared window's Accessibility element in
    /// single-window mode (the one the Host restores on revert); nil for a
    /// full display or without Accessibility.
    @MainActor var sharedWindowElement: AXUIElement? { get }
    /// Main thread: an extension moved or resized the shared window. The Host
    /// re-reads its frame: capture follows a new size, and input maps through
    /// its new origin (a move alone included). Single-window sessions only.
    /// From then until the next pick the extension owns the window's frame:
    /// the Host never puts back the frame it snapshotted at the pick over it
    /// (nor takes the extension's for the original); the extension puts the
    /// window back itself.
    @MainActor func sharedWindowGeometryChanged()

    // Capture exclusion and the lock.

    /// Main thread: a full-display capture leaves out these windows from
    /// now on (replacing the last set; empty leaves out nothing), and every
    /// display filter the Host makes later keeps them out (a display pick,
    /// a virtual display, a recovered stream, the return from single-window
    /// mode, DISPLAY_LIST's pictures). A running capture takes them live
    /// (`ScreenCapture.update(filter:)`), else restarts at the same size.
    /// `done` (main) gets whether the running capture now leaves every one
    /// out: true at once for a running single-window capture (its filter
    /// shows nothing else), else only once that capture took a filter built
    /// against them (live, or by the restart). With no capture running, true
    /// for an empty set and false otherwise (nothing to confirm yet: the next
    /// start leaves them out, then `captureTargetChanged`). False while the
    /// capture is, or the next one will be, the system picker's filter
    /// (Choose Display…, which can't take an exclusion), for a window
    /// ScreenCaptureKit doesn't list yet, or when the update and restart both
    /// failed. A call superseded by a newer one, or by a capture change
    /// mid-update (a stop or restart included), is answered with the newer
    /// outcome. Re-check after `captureTargetChanged`.
    @MainActor func setCaptureExcludedWindows(_ ids: Set<CGWindowID>, done: @escaping @MainActor (Bool) -> Void)
    /// Main thread: lock this Mac now, as the Host's own lock after a
    /// session does (login.framework's `SACLockScreenImmediate`, ⌃⌘Q as the
    /// fallback). `done` (main) gets whether the screen locked within 3 s, by
    /// the session's own state (`CGSessionCopyCurrentDictionary`), never by a
    /// `com.apple.screenIsLocked` notification alone (any process can post one).
    @MainActor func lockScreenNow(_ done: @escaping @MainActor (Bool) -> Void)
    /// Main thread: set once; runs on main when a reconcile of the Host's own
    /// (no `setCaptureExcludedWindows` call waiting on it: a recovered stream,
    /// a display filter restored or rebuilt, any capture change) finds the
    /// running capture can't leave out every window set: the system picker's
    /// filter, a window ScreenCaptureKit doesn't list, an update and restart
    /// that both failed. Those windows show in the stream until a later
    /// reconcile succeeds; the extension decides what to do instead (lift the
    /// windows, report it). Every display filter the Host builds, a recovered
    /// stream's included, leaves the windows out from its first frame; this is
    /// for when it can't.
    @MainActor var onCaptureExclusionLost: (@MainActor () -> Void)? { get set }

    // Input at the lock screen.

    /// Main thread: set once; runs on main (coalesced) as the Viewer's input
    /// (a click, a scroll, a key down, typed text; never a move or a release)
    /// goes to this Mac while its screen is locked. At the password prompt
    /// loginwindow turns on Secure Event Input, which hides those keystrokes
    /// from every other process's event monitors: this is how an extension
    /// learns that a password was typed from the Viewer, not at the Mac.
    @MainActor var onRemoteInputWhileLocked: (@MainActor () -> Void)? { get set }
}
