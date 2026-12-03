import AppKit
import ApplicationServices
import CoreGraphics
import GlassActCore
import GlassActTransport

// Extension seams for a fork's Host app (DESIGN §15). A fork compiles these
// app sources unchanged and supplies `makeHostExtensions()` in a file of its
// own instead of `HostExtensions+Default.swift`; upstream's project compiles
// the default, which returns none, so every seam below is a no-op there.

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
}

extension HostSessionExtension {
    func configure(engine: HostEngine, transport: QUICTransport, controls: any HostControls) {}
    func wrapEncoder(_ encoder: any VideoRegionEncoder) -> any VideoRegionEncoder { encoder }
    @MainActor func sessionBegan(transport: QUICTransport) {}
    @MainActor func sessionEnded() {}
    @MainActor func allowsAutoScale() -> Bool { true }
    @MainActor func captureTargetChanged(_ target: HostCaptureTarget) {}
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

    // Remote paths (DESIGN §6.10, §13).

    /// Main thread: hand an ICE path (a viewer that arrived through internet
    /// signaling) to the listener's server, admitted under the remote policy:
    /// approved non-agent keys only, the one-connection ALPN only, never a
    /// prompt or sign-in. The server owns the path from here; without a
    /// server (not listening) it's cancelled.
    @MainActor func attachRemotePath(_ path: any PacketTransport)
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
    @MainActor func sharedWindowGeometryChanged()
}
