public import CoreGraphics
public import Foundation
#if os(macOS)
import SystemConfiguration
#endif
public import GlassActCore
import GlassActSync
public import GlassActTransport
public import Security
public import GlassActWire

/// One viewer's connection to a host: QUICTransport → ViewerEngine, the 4 ms
/// tick, the connect/liveness watchdog, and how the session ended. Shared by
/// the Viewer app (which adds presenting, telemetry and clipboard sync) and
/// the headless `glassact` agent daemon (which adds nothing visible at all).
///
/// Concurrency (§8): queue-confined, not actor-isolated. The engine lives on
/// `queue` (the transport callback queue doubles as the §5 applyQueue);
/// callbacks documented "main" hop there explicitly. `@unchecked Sendable`
/// so those hops compile under Swift 6 without actors in the apply path.
public final class ViewerSession: @unchecked Sendable {
    public struct Options: Sendable {
        /// Advertise WireCaps.cursor: the host sends the pointer as metadata
        /// instead of burning it into pixels.
        public var cursorMetadata: Bool
        /// Advertise video regions. Off, the host sends only lossless tiles —
        /// every settled pixel is exact (what an agent wants).
        public var video: Bool
        /// What video is decoded with and offered (§4.6): HEVC, and AV1 when
        /// the user opted in. The Host prefers AV1 whenever it's offered. The
        /// apps pass `ViewerVideoDecoders.glassAct(av1:)` (GlassActAV1Decode),
        /// with Glass Act's own AV1 decoder where VideoToolbox has none; this
        /// target doesn't link it.
        public var videoDecoders: ViewerVideoDecoders

        /// Sent to the host (VIEWER_INFO) so its approved-viewers list can
        /// name this computer. Empty = say nothing.
        public var deviceName: String

        public init(cursorMetadata: Bool = true, video: Bool = true,
                    videoDecoders: ViewerVideoDecoders = .videoToolbox(av1: false),
                    deviceName: String = ViewerSession.computerName) {
            self.cursorMetadata = cursorMetadata
            self.video = video
            self.videoDecoders = videoDecoders
            self.deviceName = deviceName
        }
    }

    /// "Alex’s MacBook Air" — this Mac's name from Sharing settings. Empty
    /// on iPadOS, where the device's name is UIKit's (the app passes it).
    public static var computerName: String {
        #if os(macOS)
        (SCDynamicStoreCopyComputerName(nil, nil) as String?) ?? Host.current().localizedName ?? ""
        #else
        ""
        #endif
    }

    public let queue = DispatchQueue(label: "glassact.viewer.apply", qos: .userInteractive)
    public let engine: ViewerEngine

    /// Status lines for logs and UI. Called on `queue` or main.
    public var onStatus: @Sendable (String) -> Void = { _ in }
    /// `queue`: the transport came up (each dial).
    public var onTransportReady: (() -> Void)?
    /// `queue`: the transport ended (failed, cancelled, or stopped).
    public var onTransportEnded: (() -> Void)?
    /// Main: the dial or session was lost — the owner decides whether to redial.
    public var onConnectionFailed: (() -> Void)?
    /// Main: a pinned host presented a different key. The session is over;
    /// onConnectionFailed does NOT fire (redialing can't help).
    public var onHostKeyChanged: ((_ expected: String, _ presented: String) -> Void)?
    /// Main: the host's pickable-window snapshot.
    public var onWindowList: (([WireWindow]) -> Void)?
    /// The host's screen list (main thread).
    public var onDisplayList: (([WireDisplay]) -> Void)?
    /// The answer to each screen choice (main
    /// thread), in order. A choice still waiting when the connection ends is
    /// answered `.connectionLost`.
    public var onDisplaySelected: ((WireDisplaySelection) -> Void)?
    /// Main thread: the session runs (once a connection), with the host's caps.
    public var onRunning: ((_ hostCaps: UInt32) -> Void)?
    /// `queue`: the choice sent and not yet answered, and the one waiting behind
    /// it (a newer one replaces an older waiting one). Selections are serialized.
    private var displaySelectInFlight: (id: UInt32, point: (x: Int32, y: Int32)?)?
    private var displaySelectQueued: (id: UInt32, point: (x: Int32, y: Int32)?)?
    /// Main: the host ended the session on purpose — show why, don't redial.
    public var onHostEndedSession: ((String) -> Void)?
    /// Main thread: the host runs a different build (its wire version);
    /// redialing can't help until one side updates.
    public var onIncompatibleHost: ((_ hostVersion: UInt8) -> Void)?
    /// Main: in-session geometry change (the canvas was reconfigured), with
    /// the grid it was reconfigured to.
    public var onGeometryChanged: ((_ grid: TileGrid) -> Void)?
    /// `queue`: the canvas grid was configured (the HELLO that starts the
    /// session, and each in-session re-HELLO), before `onConfigured` /
    /// `onGeometryChanged` hop to main: work for the new grid that needs no
    /// main thread (its present surfaces, say) can start here.
    public var onGridConfigured: ((TileGrid) -> Void)?
    /// Main: the HELLO configured the canvas (once a connection, just after
    /// `onRunning`), with its grid.
    public var onConfigured: ((TileGrid) -> Void)?
    /// Main: right after `onConfigured` or `onGeometryChanged` has run, the
    /// grid it announced and that grid's `ViewerEngine.gridEpoch`: from here
    /// the app maps input in it (`ViewerController.announcedGridEpoch`).
    public var onGridAnnounced: ((_ grid: TileGrid, _ epoch: UInt64) -> Void)?
    /// Main: real content (a tile, keyframe or video frame) reached the
    /// canvas — first after it was configured, and again after each
    /// in-session reconfigure — with the grid it reached (`hasPicture`'s
    /// answer turning true).
    public var onPictureReady: ((TileGrid) -> Void)?
    /// Main: pointer position (canvas pixels) and visibility, metadata mode.
    public var onCursorPos: ((_ x: Int, _ y: Int, _ visible: Bool) -> Void)?
    /// Main: pointer image and hotspot (image pixels), metadata mode.
    /// `scale`: the image's pixels per point on the host (CURSOR_IMAGE's), so the pointer can be
    /// drawn at its own size.
    public var onCursorImage: ((_ image: CGImage, _ hotspot: CGPoint, _ scale: Int) -> Void)?
    /// Main: the host's clipboard changed (format 1 = UTF-8 text).
    public var onClipboard: ((_ format: UInt8, _ data: [UInt8]) -> Void)?
    /// `queue`: bytes from the host's darko stream (DESIGN §15), in order, with
    /// their `MonotonicClock` arrival time, stamped before any hop. Set before
    /// `start`. A consumer hops off `queue` at once (it is the apply queue).
    public var onDarkoStream: ((_ data: Data, _ arrivalUS: UInt64) -> Void)?
    /// `queue`: the darko stream ended mid-session (a partial message is garbage).
    public var onDarkoStreamReset: (() -> Void)?
    /// `queue`: bytes from the host's bulk stream (`0xDB`, DESIGN §15), as
    /// `onDarkoStream`. Set before `start`.
    public var onDarkoBulkStream: ((_ data: Data, _ arrivalUS: UInt64) -> Void)?
    /// `queue`: the bulk stream ended mid-session (a partial message is garbage).
    public var onDarkoBulkStreamReset: (() -> Void)?
    /// QUIC's RTT estimate (RFC 9002): smoothed and minimum, µs; nil until
    /// the first ACK. Any thread.
    public var transportRTT: (smoothedUS: UInt64, minUS: UInt64)? { transport.transportRTT }
    /// Main: the session's packet path changed (DESIGN §6.10): an ICE pair was
    /// re-selected, a relay took over.
    public var onPathChange: ((PacketPathInfo) -> Void)?
    /// What the session's packet path is now (`.directUDP` for a dialed host). Any thread.
    public var pathInfo: PacketPathInfo { transport.pathInfo }

    /// Main, valid inside onConnectionFailed: why the dial ended, and whether
    /// it looked like a host waiting on its user to approve this viewer.
    public private(set) var lastFailureReason = ""
    public private(set) var lastFailureAwaitsApproval = false

    /// The host key this dial saw (trust on first use, changed-key reports).
    public var observedHostFingerprint: String? { transport.observedHostFingerprint }
    public let pinnedHostFingerprint: String
    public let viewerFingerprint: String
    public let target: String

    private let transport: QUICTransport
    private var tickTimer: (any DispatchSourceTimer)?
    private var ticksFast = true // queue
    /// Connect deadline + host liveness. `queue`.
    private var watchdog = ViewerSessionWatchdog(dialStartUS: MonotonicClock.nowUS)
    // `queue`. `stopped` is set by a deliberate stop(), ahead of the
    // transport's own teardown block, so its `.cancelled` isn't mistaken for
    // a lost connection; `failureReported` makes onConnectionFailed fire once.
    private var stopped = false
    private var failureReported = false
    private var everReady = false
    /// Signalled when the transport reaches its terminal state.
    private let closed = DispatchSemaphore(value: 0)

    // What the main thread reads of the engine without waiting on `queue`
    // (§8: no `queue.sync` from main). Each is written on `queue` the moment
    // the engine's caps, grid or picture change, before that change's
    // callback hops to main, so a read in `onRunning`, `onConfigured`,
    // `onGeometryChanged` or `onPictureReady` (or any time after) sees at
    // least what the callback announced.
    /// The host's caps from its last HELLO.
    private let hostCapsSnapshot = Atomic<UInt32>(0)
    /// The canvas grid, its `ViewerEngine.gridEpoch`, and whether real
    /// content has reached it.
    private struct PictureSnapshot {
        var grid: TileGrid?
        var gridEpoch: UInt64 = 0
        var hasPicture = false
    }
    private let pictureSnapshot = Mutex(PictureSnapshot())
    /// A screen choice is in flight or queued behind one.
    private let displaySelectBusy = Atomic<Bool>(false)

    /// `queue`: the engine's caps, grid and picture as they are now.
    private func publishSnapshot(_ engine: ViewerEngine) {
        hostCapsSnapshot.store(engine.hostCaps, ordering: .sequentiallyConsistent)
        let grid = engine.grid, epoch = engine.gridEpoch, hasPicture = engine.hasCurrentPicture
        pictureSnapshot.withLock { $0 = PictureSnapshot(grid: grid, gridEpoch: epoch, hasPicture: hasPicture) }
    }

    /// `queue`: after any change to the pending screen choices.
    private func publishDisplaySelectBusy() {
        displaySelectBusy.store(displaySelectInFlight != nil || displaySelectQueued != nil,
                                ordering: .sequentiallyConsistent)
    }

    /// `identity`: this viewer's certificate (mutual TLS) — the host admits
    /// only fingerprints its user approved. `fingerprint` pins the host;
    /// empty = trust on first use.
    /// `datagramPort`: the host's datagram listener when it isn't `port + 1`
    /// (tests bind both to random ports).
    public convenience init(host: String, port: UInt16, fingerprint: String, identity: SecIdentity?,
                            datagramPort: UInt16? = nil, options: Options = Options()) {
        self.init(target: "host=\(host) port=\(port)", fingerprint: fingerprint, identity: identity,
                  options: options) { queue in
            QUICTransport.connect(host: host, port: port, fingerprint: fingerprint,
                                  datagramPort: datagramPort, identity: identity, queue: queue)
        }
    }

    /// Over an already-connected packet path (DESIGN §6.10: an ICE agent's,
    /// in time a peer-to-peer or USB link), which the session owns from here
    /// (it's cancelled with the session). `fingerprint` pins the host as in
    /// `init(host:…)`; a path's host is always pinned in practice.
    public convenience init(path: any PacketTransport, fingerprint: String, identity: SecIdentity?,
                            options: Options = Options()) {
        self.init(target: "path=\(path.peerDescription)", fingerprint: fingerprint, identity: identity,
                  options: options) { queue in
            QUICTransport.connect(path: path, fingerprint: fingerprint, identity: identity, queue: queue)
        }
    }

    private init(target: String, fingerprint: String, identity: SecIdentity?, options: Options,
                 transport makeTransport: (DispatchQueue) -> QUICTransport) {
        pinnedHostFingerprint = QUICIdentity.normalize(fingerprint)
        viewerFingerprint = identity.flatMap { try? QUICIdentity.fingerprint(of: $0) } ?? ""
        self.target = target
        transport = makeTransport(queue)
        engine = ViewerEngine(transport: transport, videoDecoders: options.video ? options.videoDecoders : nil,
                              advertiseCursor: options.cursorMetadata)
        engine.deviceName = options.deviceName
    }

    /// The short code both screens show for this host/viewer pair, once the
    /// host's key is known.
    public func verificationCode() -> String? {
        let host = observedHostFingerprint ?? (pinnedHostFingerprint.isEmpty ? nil : pinnedHostFingerprint)
        guard let host, !viewerFingerprint.isEmpty else { return nil }
        return QUICIdentity.verificationCode(hostFingerprint: host, viewerFingerprint: viewerFingerprint)
    }

    public func transportFailReason() -> String { transport.lastFailReason }

    public func start() {
        let engine = self.engine
        engine.onFailed = { [weak self] reason in
            // Terminal engine failure (engine queue): tear the transport
            // down; its terminal state drives the owner's reconnect.
            self?.onStatus("session failed — \(reason)")
            self?.closeTransport(bye: ViewerBye.sessionFailed)
        }
        engine.onCursorPos = { [weak self] x, y, visible in
            DispatchQueue.main.async { self?.onCursorPos?(x, y, visible) }
        }
        engine.onCursorImage = { [weak self] w, h, hx, hy, scale, bgra in
            var bytes = bgra
            let image: CGImage? = bytes.withUnsafeMutableBytes { buf in
                guard let ctx = CGContext(data: buf.baseAddress, width: w, height: h,
                                          bitsPerComponent: 8, bytesPerRow: w * 4,
                                          space: CGColorSpace(name: CGColorSpace.sRGB)!,
                                          bitmapInfo: CGImageAlphaInfo.premultipliedFirst.rawValue
                                            | CGBitmapInfo.byteOrder32Little.rawValue)
                else { return nil }
                return ctx.makeImage()
            }
            guard let image else { return }
            let box = UnsafeSendable(image)
            DispatchQueue.main.async { self?.onCursorImage?(box.value, CGPoint(x: hx, y: hy), max(1, scale)) }
        }
        engine.onClipboard = { [weak self] format, data in
            DispatchQueue.main.async { self?.onClipboard?(format, data) }
        }
        engine.onDisplayList = { [weak self] displays in
            DispatchQueue.main.async { self?.onDisplayList?(displays) }
        }
        engine.onRunning = { [weak self, weak engine] caps in
            guard let self, let engine else { return }
            // Caps and grid first, on this queue: `onRunning` and `onConfigured`
            // read them in either order without a race.
            self.publishSnapshot(engine)
            let grid = engine.grid, epoch = engine.gridEpoch
            if let grid { self.onGridConfigured?(grid) }
            DispatchQueue.main.async {
                self.onRunning?(caps)
                if let grid {
                    self.onConfigured?(grid)
                    self.onGridAnnounced?(grid, epoch)
                }
            }
        }
        engine.onPictureReady = { [weak self, weak engine] in
            guard let self, let engine, let grid = engine.grid else { return }
            self.publishSnapshot(engine)
            DispatchQueue.main.async { self.onPictureReady?(grid) }
        }
        engine.onDisplaySelected = { [weak self] result in // engine queue = `queue`
            guard let self else { return }
            self.displaySelectInFlight = nil
            self.publishDisplaySelectBusy()
            DispatchQueue.main.async { self.onDisplaySelected?(result) }
            if let next = self.displaySelectQueued {
                self.displaySelectQueued = nil
                self.sendDisplaySelectNow(next.id, next.point)
                self.publishDisplaySelectBusy()
            }
        }
        engine.onWindowList = { [weak self] windows in
            DispatchQueue.main.async { self?.onWindowList?(windows) }
        }
        engine.onHostEndedSession = { [weak self] reason in
            DispatchQueue.main.async { self?.onHostEndedSession?(reason) }
        }
        engine.onIncompatibleHost = { [weak self] version in
            DispatchQueue.main.async { self?.onIncompatibleHost?(version) }
        }
        engine.onGeometryChanged = { [weak self, weak engine] _, _ in
            // The canvas is reallocated (and its picture gone) before this fires.
            guard let self, let engine, let grid = engine.grid else { return }
            self.publishSnapshot(engine)
            self.onGridConfigured?(grid)
            let epoch = engine.gridEpoch
            DispatchQueue.main.async {
                self.onGeometryChanged?(grid)
                self.onGridAnnounced?(grid, epoch)
            }
        }
        // Weak: the engine holds the transport, so strong captures here would
        // form an engine ↔ transport cycle that leaks a whole session (canvas,
        // cache, VT session) per reconnect. (The transport also drops its
        // callbacks at teardown.)
        transport.onControl = { [weak engine] data in
            engine?.handleControl(data, nowUS: MonotonicClock.nowUS)
        }
        transport.onDatagram = { [weak self, weak engine] data in
            engine?.handleDatagram(data, nowUS: MonotonicClock.nowUS)
            if engine?.needsFastTick == true { self?.setTicksFast(true) }
        }
        transport.onVideo = { [weak self, weak engine] data in
            engine?.handleVideo(data, nowUS: MonotonicClock.nowUS)
            if engine?.needsFastTick == true { self?.setTicksFast(true) }
        }
        transport.onVideoReset = { [weak engine] in
            engine?.resetVideoStream()
        }
        transport.onDarkoStream = { [weak self] data in
            let arrivalUS = MonotonicClock.nowUS
            self?.onDarkoStream?(data, arrivalUS)
        }
        transport.onDarkoStreamReset = { [weak self] in
            self?.onDarkoStreamReset?()
        }
        transport.onDarkoBulkStream = { [weak self] data in
            let arrivalUS = MonotonicClock.nowUS
            self?.onDarkoBulkStream?(data, arrivalUS)
        }
        transport.onDarkoBulkStreamReset = { [weak self] in
            self?.onDarkoBulkStreamReset?()
        }
        transport.onPathChange = { [weak self] info in
            DispatchQueue.main.async { self?.onPathChange?(info) }
        }
        // The handshake geometry goes out as EARLY_GEOMETRY as soon as it's set (before `start`,
        // or after it as the iPad sets it), held by the transport until the host opens the
        // control stream.
        queue.async { [weak engine] in engine?.sendsEarlyGeometry = true }
        // All transport callbacks fire on `queue`.
        transport.onState = { [weak self] state in
            guard let self else { return }
            switch state {
            case .connecting:
                self.onStatus("connecting…")
            case .ready:
                self.watchdog.transportReady(nowUS: MonotonicClock.nowUS)
                self.everReady = true
                self.onTransportReady?()
                self.onStatus("connected — waiting for HELLO")
            case .failed, .cancelled:
                self.closed.signal()
                self.tickTimer?.cancel()
                self.tickTimer = nil
                self.onTransportEnded?()
                self.failPendingDisplaySelects()
                guard !self.failureReported else { return }
                self.failureReported = true
                switch ViewerSessionEnd.classify(
                    stopped: self.stopped, everReady: self.everReady,
                    pinnedHostFingerprint: self.pinnedHostFingerprint,
                    observedHostFingerprint: self.observedHostFingerprint,
                    failReason: self.transportFailReason(), verificationCode: self.verificationCode()) {
                case .stopped:
                    break
                case let .hostKeyChanged(expected, presented):
                    self.onStatus("host key changed — expected \(expected.prefix(12))…, got \(presented.prefix(12))…")
                    DispatchQueue.main.async { self.onHostKeyChanged?(expected, presented) }
                case let .lost(reason, hint):
                    self.onStatus("connection failed" + (reason.isEmpty ? "" : " — \(reason)")
                                  + (hint.map { " — \($0)" } ?? ""))
                    DispatchQueue.main.async {
                        self.lastFailureReason = reason
                        self.lastFailureAwaitsApproval = hint != nil
                        self.onConnectionFailed?()
                    }
                }
            }
        }
        transport.start()

        let timer = DispatchSource.makeTimerSource(queue: queue)
        timer.schedule(deadline: .now(), repeating: .milliseconds(4))
        timer.setEventHandler { [weak self] in
            guard let self else { return }
            let now = MonotonicClock.nowUS
            self.engine.tick(nowUS: now)
            // Each ends the dial/session via cancel → .cancelled → redial.
            switch self.watchdog.check(self.engine, nowUS: now) {
            case .ok:
                break
            case .connectTimedOut:
                self.onStatus("connect timed out — retrying")
                self.transport.cancel()
            case .hostUnresponsive:
                self.onStatus("host unresponsive (nothing for "
                              + "\(ViewerSessionWatchdog.livenessTimeoutUS / 1_000_000) s) — reconnecting")
                self.closeTransport(bye: ViewerBye.hostUnresponsive)
            }
            self.setTicksFast(self.engine.needsFastTick)
        }
        tickTimer = timer
        timer.resume()
    }

    /// `queue`: the tick at the ACK cadence's resolution (§3.5, 4 ms) while the engine has something
    /// due that soon, else every 40 ms, which keeps its 100 ms re-ACK under 150: a still picture, or
    /// one that is all video, wakes the device 25 times a second, not 250.
    private func setTicksFast(_ fast: Bool) {
        guard fast != ticksFast, let tickTimer else { return }
        ticksFast = fast
        let interval = DispatchTimeInterval.milliseconds(fast ? 4 : 40)
        tickTimer.schedule(deadline: .now() + interval, repeating: interval, leeway: .milliseconds(fast ? 0 : 5))
    }

    /// Deliberate end of the session: no onConnectionFailed. Any thread.
    /// `bye`: why, for the host (`ViewerBye`) — its user left, not a drop.
    public func stop(bye: UInt8 = ViewerBye.disconnected) {
        queue.async { [self] in
            // Ordered ahead of the transport's teardown block (same queue),
            // so its .cancelled sees `stopped`.
            stopped = true
            tickTimer?.cancel()
            tickTimer = nil
        }
        closeTransport(bye: bye)
    }

    /// Blocks until the connection has closed, at most `timeout` seconds:
    /// lets a quitting app's VIEWER_BYE reach the host. Not on `queue`.
    @discardableResult
    public func waitUntilClosed(timeout: Double) -> Bool {
        closed.wait(timeout: .now() + timeout) == .success
    }

    /// Tells the host why (VIEWER_BYE, the control stream's last message),
    /// then closes, giving the host a moment to hang up first.
    private func closeTransport(bye: UInt8) {
        transport.close(after: Data(ControlMessage.viewerBye(reason: bye).encoded()))
    }

    // MARK: - Viewer → host (any thread → engine queue)

    /// Remote input, canvas pixels (see ControlMessage.input).
    public func sendInput(kind: UInt8, x: Int, y: Int, a: Int, b: Int) {
        queue.async { [weak self] in
            self?.engine.sendInput(kind: kind, x: x, y: y, a: a, b: b)
        }
    }

    /// Handshake geometry — set BEFORE the HELLO lands.
    public func setRequestedGeometry(mode: UInt8, widthPoints: Int, heightPoints: Int, scale: Int) {
        queue.async { [weak self] in
            self?.engine.requestedGeometry = (mode, widthPoints, heightPoints, scale)
        }
    }

    /// In-session RESIZE request.
    public func requestResize(mode: UInt8, widthPoints: Int, heightPoints: Int, scale: Int) {
        queue.async { [weak self] in
            self?.engine.requestResize(mode: mode, widthPoints: widthPoints,
                                       heightPoints: heightPoints, scale: scale)
        }
    }

    public func sendClipboard(format: UInt8, data: [UInt8]) {
        queue.async { [weak self] in self?.engine.sendClipboard(format: format, data: data) }
    }

    /// Ask the host to enumerate and send its window list.
    public func requestWindowList() {
        queue.async { [weak self] in self?.engine.sendWindowSelect(windowID: 0) }
    }

    /// Share this screen (0 = just send the
    /// list); with a point, the host places the pointer there (global points).
    /// A real screen choice is serialized: while one waits for its
    /// DISPLAY_SELECTED, the next waits (only the newest), then goes.
    public func selectDisplay(_ id: UInt32, pointerAt point: (x: Int32, y: Int32)? = nil) {
        queue.async { [weak self] in
            guard let self else { return }
            if id == 0 {
                self.engine.sendDisplaySelect(displayID: 0)
            } else if let waiting = self.displaySelectInFlight {
                if let dropped = self.displaySelectQueued {
                    self.onStatus("screen choice \(dropped.id) replaced by \(id) while \(waiting.id) is pending")
                }
                self.displaySelectQueued = (id, point)
                self.publishDisplaySelectBusy()
            } else {
                self.sendDisplaySelectNow(id, point)
            }
        }
    }

    /// `queue`.
    private func sendDisplaySelectNow(_ id: UInt32, _ point: (x: Int32, y: Int32)?) {
        guard engine.state == .running else {
            let result = WireDisplaySelection(requestedID: id, status: .connectionLost, displayID: 0)
            DispatchQueue.main.async { self.onDisplaySelected?(result) }
            return
        }
        displaySelectInFlight = (id, point)
        publishDisplaySelectBusy()
        engine.sendDisplaySelect(displayID: id, placePointer: point != nil, x: point?.x ?? 0, y: point?.y ?? 0)
    }

    /// `queue`: the connection ended; answer what was waiting.
    private func failPendingDisplaySelects() {
        let ids = [displaySelectInFlight?.id, displaySelectQueued?.id].compactMap { $0 }
        displaySelectInFlight = nil
        displaySelectQueued = nil
        publishDisplaySelectBusy()
        guard !ids.isEmpty else { return }
        DispatchQueue.main.async {
            for id in ids {
                self.onDisplaySelected?(WireDisplaySelection(requestedID: id, status: .connectionLost, displayID: 0))
            }
        }
    }

    /// True while a screen choice waits for its answer. Any thread, without
    /// waiting on `queue`.
    public func displaySelectPending() -> Bool {
        displaySelectBusy.load(ordering: .sequentiallyConsistent)
    }

    public func hostSupportsDisplayList() -> Bool { hostCaps & WireCaps.displayList != 0 }

    /// Share one window (0 = back to the whole display).
    public func selectWindow(_ id: UInt32) {
        queue.async { [weak self] in self?.engine.sendWindowSelect(windowID: id) }
    }

    /// A window-chrome action (fullscreen / resize / endSession).
    public func windowControl(action: UInt8, width: Int = 0, height: Int = 0) {
        queue.async { [weak self] in
            self?.engine.sendWindowControl(action: action,
                                           width: UInt16(clamping: width),
                                           height: UInt16(clamping: height))
        }
    }

    // MARK: - Reads (any thread; snapshots, never a wait on `queue`)

    /// The host's caps from its last HELLO (0 before the session runs).
    public var hostCaps: UInt32 { hostCapsSnapshot.load(ordering: .sequentiallyConsistent) }

    public func hostSupportsVirtualDisplay() -> Bool { hostCaps & WireCaps.virtualDisplay != 0 }

    public func hostSupportsWindowList() -> Bool { hostCaps & WireCaps.windowList != 0 }

    /// The configured canvas grid (nil until the HELLO configures it).
    public func configuredGrid() -> TileGrid? {
        pictureSnapshot.withLock { $0.grid }
    }

    /// The configured grid's `ViewerEngine.gridEpoch` (0 until the HELLO
    /// configures the canvas).
    public var configuredGridEpoch: UInt64 {
        pictureSnapshot.withLock { $0.gridEpoch }
    }

    /// True once real content (a tile, keyframe or video frame) has reached
    /// the current canvas grid, so a window shown now isn't black or a stale
    /// placeholder from before an in-session reconfigure.
    public var hasPictureNow: Bool {
        pictureSnapshot.withLock { $0.hasPicture }
    }

    /// Main-thread poll: non-nil once the HELLO has configured the canvas.
    /// Delivered on main.
    public func configuredGrid(_ done: @escaping @MainActor (TileGrid?) -> Void) {
        let grid = configuredGrid()
        DispatchQueue.main.async { MainActor.assumeIsolated { done(grid) } }
    }

    /// Main-thread poll: `hasPictureNow`, delivered on main.
    public func hasPicture(_ done: @escaping @MainActor (Bool) -> Void) {
        let ready = hasPictureNow
        DispatchQueue.main.async { MainActor.assumeIsolated { done(ready) } }
    }
}

/// Carries a non-Sendable value across a queue hop the code has proven safe
/// (immutable after the hop, single consumer).
struct UnsafeSendable<T>: @unchecked Sendable {
    let value: T
    init(_ value: T) { self.value = value }
}
