import CryptoKit
public import Foundation
import GlassActQUICC
import GlassActSync
public import GlassActWire
import Network
public import Security

// ## Deviations
//
// Glass Act runs its own sans-IO QUIC v1 + TLS 1.3 transport (`rust/quic`,
// linked via `GlassActQUICC` / `libglassact_rust.a`) over POSIX UDP sockets,
// keeping asymmetric P-256 ECDH/ECDSA on Apple CryptoKit + Security.framework
// (so Secure Enclave and keychain identities stay native).
//
// Negotiation is additive (DESIGN §12):
//   - New peers negotiate ALPN `glassact-2` on `port`: **one QUIC connection**
//     carrying control (stream 1, priority Control), video (stream 5+, priority
//     Normal, 0x56 'V' preamble), and RFC 9221 datagrams together, with
//     `DeliveryRate` congestion control and control-stream cwnd reservation.
//   - Legacy peers (older releases on Apple `Network.framework`) negotiate ALPN
//     `glassact`: two QUIC tunnels (`port` for control + video streams,
//     `port + 1` for datagrams), paired by host address or mutual-TLS viewer key.
//   - Sign-in (`glassact-signin`, §3.9) rides the same `port` on its own short
//     connection; `SignInClient` continues to interoperate directly with it.
//
// The *video stream* (§3.7) is a host-opened bidirectional stream prefixed with
// `0x56` ('V') before its first TLV (bidirectional so older Apple
// `NWConnectionGroup` viewers, which advertise 0 unidirectional streams, accept
// it too). Control speaks HELLO (TLV 0x01) first, so the first byte demuxes.

public enum QUICError: Error {
    case identityImportFailed
    /// A file identity (`QUICIdentity.loadOrCreate`) needs macOS 15: before
    /// it, importing the PKCS#12 would add the key to the login keychain
    /// (no memory-only import). Team-signed apps use the keychain identity.
    case fileIdentityNeedsMacOS15
    case invalidPort
    case invalidFingerprint
}

/// Monotonic wall-clock microseconds for real-transport wiring (engines take
/// injected time; the trace rig injects virtual time instead).
public enum MonotonicClock {
    @inline(__always)
    public static var nowUS: UInt64 {
        DispatchTime.now().uptimeNanoseconds / 1_000
    }
}

private let quicDebugEnabled = ProcessInfo.processInfo.environment["GLASSACT_QUIC_DEBUG"] != nil

func quicDebug(_ message: @autoclosure () -> String) {
    if quicDebugEnabled {
        FileHandle.standardError.write(Data(("[quic] " + message() + "\n").utf8))
    }
}

/// §6 — QUIC v1 transport backed by `rust/quic` (`GlassActQUICC`).
///
/// Threading: all callbacks (`onControl`/`onDatagram`/`onVideo`/`onState`) fire
/// on the `queue` passed at construction — the app hops to engine queues from
/// there. Obtain via `QUICServer` (host) or `connect` (viewer), set callbacks,
/// then call `start()`.
public final class QUICTransport: GlassActTransport, @unchecked Sendable {
    /// One-connection ALPN: control + video streams + RFC 9221 datagrams on `port`.
    static let oneConnALPN = "glassact-2"
    /// Legacy two-tunnel ALPN (interop with released Apple Network.framework peers).
    static let alpn = "glassact"
    /// §3.9 — the sign-in connection's ALPN (same port as the session port).
    static let signInALPN = "glassact-signin"
    static let requestedDatagramFrameSize = 1452
    /// The largest UDP payload this end accepts (`max_udp_payload_size`, advertised): a 1500-byte
    /// link's for IPv6 and IPv4. What it sends stays at the path's base size (1232 direct) unless a
    /// path MTU probe proves more (`RuntimeToggle.probedPMTU1452`); a peer never sends past this.
    static let receiveMaxUDPPayload = 1452

    enum Role { case host, viewer }

    static let videoPreamble: UInt8 = 0x56 // 'V'

    public var onControl: (Data) -> Void = { _ in }
    public var onDatagram: (Data) -> Void = { _ in }
    public var onVideo: (Data) -> Void = { _ in }
    public var onState: (TransportState) -> Void = { _ in }
    /// The video stream was lost or replaced mid-session (either side). Any
    /// partially received video TLV is garbage and in-flight video/keyframes
    /// are gone: the viewer resets its video deframer, the host dissolves its
    /// region (fresh START + sync frame on re-formation). Fires on `queue`.
    public var onVideoReset: () -> Void = {}

    // darko-display stream (DESIGN §15): one long-lived host-opened
    // bidirectional stream at real-time priority (after control, ahead of
    // video and tiles; it carries audio only), prefixed with `0xDA`. Never
    // control's first byte (HELLO, 0x01) nor video's (0x56). A viewer that
    // leaves `onDarkoStream` unset still reads (and drains) it, so a darko
    // stream never stalls the connection.
    public static let darkoPreamble: UInt8 = 0xDA
    /// Darko streams a host opens per connection: every host-opened stream
    /// counts against the viewer's 64 (rust/quic never raises it), shared
    /// with control and video-stream replacements.
    public static let maxDarkoStreams = 4
    /// Viewer: the darko stream's bytes (preamble stripped), in order, on `queue`.
    public var onDarkoStream: (Data) -> Void = { _ in }
    /// Either side: the darko stream ended mid-session; a partial message on
    /// it is garbage. The host reopens on the next `sendDarkoStream`. Fires on
    /// `queue` (not at teardown: the terminal state ends it).
    public var onDarkoStreamReset: () -> Void = {}
    private var darkoStreamID: UInt64?
    private var darkoStreamsOpened = 0
    /// A `maxUnsentBytes` for audio on the darko stream: about a second of
    /// AAC-ELD at 128 kbit/s. Past it the link is stalled, and queueing more
    /// would only play late; a fresh packet is better dropped (the Viewer
    /// conceals the gap) than heard seconds behind the picture.
    public static let defaultDarkoAudioMaxUnsentBytes = 16_384
    /// Darko-stream bytes handed to `sendDarkoStream` and not yet on the wire:
    /// queued for `queue`, plus QUIC's unsent and awaiting-retransmit bytes
    /// (not those in flight). Any thread.
    public var darkoStreamBacklogBytes: Int {
        max(0, pendingDarkoBytesAtomic.load(ordering: .relaxed) + streamUnsentDarkoAtomic.load(ordering: .relaxed))
    }
    /// When the connection last put a packet on the wire (any thread; read
    /// after each step, so per step, not per packet) and the count it saw.
    private let lastPacketSentAtomic = Atomic<UInt64>(0)
    private var packetsSentSeen: UInt64 = 0 // queue
    public var lastPacketSentUS: UInt64 { lastPacketSentAtomic.load(ordering: .relaxed) }
    private let pendingDarkoBytesAtomic = Atomic<Int>(0)
    private let streamUnsentDarkoAtomic = Atomic<Int>(0)

    // darko-display bulk stream (DESIGN §15): a second long-lived
    // host-opened bidirectional stream, prefixed with `0xDB`, at bulk
    // priority (video's, not control's): Overview thumbnails and other bulk
    // bytes there never hold up control or the darko stream's audio. Demuxed
    // and drained like the darko stream; `0xDB` is never control's first
    // byte (HELLO, 0x01), video's (0x56) or the darko stream's (0xDA).
    public static let darkoBulkPreamble: UInt8 = 0xDB
    /// Bulk streams a host opens per connection, from the same budget of
    /// the viewer's 64 host-opened streams as `maxDarkoStreams`.
    public static let maxDarkoBulkStreams = 4
    /// Viewer: the bulk stream's bytes (preamble stripped), in order, on `queue`.
    public var onDarkoBulkStream: (Data) -> Void = { _ in }
    /// Either side: the bulk stream ended mid-session; a partial message on
    /// it is garbage. The host reopens on the next `sendDarkoBulkStream`.
    /// Fires on `queue` (not at teardown).
    public var onDarkoBulkStreamReset: () -> Void = {}
    private var darkoBulkStreamID: UInt64?
    private var darkoBulkStreamsOpened = 0
    /// Bulk-stream bytes not yet on the wire, as `darkoStreamBacklogBytes`. Any thread.
    public var darkoBulkBacklogBytes: Int {
        max(0, pendingBulkBytesAtomic.load(ordering: .relaxed) + streamUnsentBulkAtomic.load(ordering: .relaxed))
    }
    private let pendingBulkBytesAtomic = Atomic<Int>(0)
    private let streamUnsentBulkAtomic = Atomic<Int>(0)

    /// Lifecycle contract: `onState(.ready)` at most once, then exactly one
    /// terminal `.failed`/`.cancelled` — whether the peer, the network, the
    /// establishment deadline, or a local `cancel()` ended it. After the
    /// terminal state every callback is released (breaking owner → transport
    /// → closure → owner cycles) and nothing fires again.
    static let establishTimeoutS = 10.0
    /// QUIC idle timeout with keepalives every `keepAliveS`: a dead peer, a
    /// dead path, or a half-open legacy session fails within ~idleTimeout
    /// instead of lingering.
    public static let idleTimeoutMS = 30_000
    static let keepAliveS = 5

    /// Effective QUIC datagram payload size, updated from the peer's negotiated
    /// transport parameters once ready; conservative until then.
    public var maxDatagramSize: Int {
        maxDatagramSizeAtomic.load(ordering: .relaxed)
    }
    private let maxDatagramSizeAtomic = Atomic<Int>(1200)

    private let role: Role
    private let queue: DispatchQueue
    private var started = false
    private var finished = false
    /// `close(after:)` ended the control stream: nothing more goes on it.
    private var closing = false

    // Primary QUIC connection (`glassact-2` carries everything; legacy `glassact` carries control + video).
    private var controlConn: RustQUICConnection?
    /// The control connection's packet path (§6.10): the viewer's dialed
    /// socket or injected path, or a host session's attached path. Owned:
    /// cancelled at teardown. nil for a host session on the listener.
    private var controlPath: (any PacketTransport)?
    /// Viewer: the path `connect(path:)` handed over, until `start` dials it.
    private var injectedPath: (any PacketTransport)?
    private var controlCleanup: (@Sendable () -> Void)?
    private var controlConnConfirmed = false
    private var controlStreamID: UInt64?
    private var controlReady = false
    private var pendingControl: [Data] = []
    private var ignoredStreams: Set<UInt64> = []
    private(set) var oneConnection = false

    /// Negotiated ALPN once established (`queue` only; internal for tests).
    var negotiatedALPN: String? { controlConn?.negotiatedALPN }

    // Path RTT updated on every ACK from `rust/quic`'s RFC 9002 recovery estimator.
    private let rttSmoothedUS = Atomic<UInt64>(0)
    private let rttMinUS = Atomic<UInt64>(0)
    private let rttLatestUS = Atomic<UInt64>(0)
    private let pathStatsState = Mutex<QUICPathStats?>(nil)
    /// `stackLostPackets` (−1: none to report).
    private let stackLostAtomic = Atomic<Int>(-1)

    // Video stream (§3.7): opened lazily by the host on first sendVideo; the
    // viewer adopts the inbound stream whose first byte is the preamble.
    private var videoStreamID: UInt64?
    private let pendingVideoBytesAtomic = Atomic<Int>(0)
    private let streamUnsentVideoAtomic = Atomic<Int>(0)
    /// The video stream's bytes written and not yet acknowledged from its first gap
    /// (`videoUnackedBytes`), as of the last step.
    private let streamUnackedVideoAtomic = Atomic<Int>(0)
    /// Host, one connection: video stream restarts left (`restartVideoStream`); 0 otherwise.
    /// Every host-opened stream counts against the viewer's 64 (rust/quic never raises it),
    /// shared with control and the darko streams.
    private let videoRestartsLeft = Atomic<Int>(0)
    public static let maxVideoStreamRestarts = 16
    /// The application error a restart resets the old stream with.
    static let videoStreamRestartError: UInt64 = 2
    /// Restarts asked for (any thread) and carried out (`queue`): while they differ, the
    /// per-stream counts read the stream being abandoned, and aren't published.
    private let videoRestartsRequested = Atomic<Int>(0)
    private var videoRestartsApplied = 0

    // Legacy datagram tunnel (`glassact` fallback only; nil when `oneConnection == true`).
    private var datagramConn: RustQUICConnection?
    private var datagramSocket: UDPSocket?
    private var datagramCleanup: (@Sendable () -> Void)?
    private var datagramReady = false

    // Sender-side datagram pacing ring (32,768 slots; overflow drops oldest per INV-5).
    static let maxQueuedDatagrams = 32_768
    private var datagramRing = [Data?](repeating: nil, count: QUICTransport.maxQueuedDatagrams)
    /// Each ring slot's datagram index (`datagramHandoffUS`), and how many
    /// datagrams this transport has been handed. `queue` only.
    private var datagramRingIndex = [UInt64](repeating: 0, count: QUICTransport.maxQueuedDatagrams)
    private var datagramsHanded: UInt64 = 0
    private let handoffLog = Mutex(DatagramHandoffLog())
    private var datagramRingHead = 0
    private var datagramRingCount = 0
    private let queuedDatagramBytesAtomic = Atomic<Int>(0)
    public var queuedDatagramBytes: Int { queuedDatagramBytesAtomic.load(ordering: .relaxed) }
    private var paceTokens = DatagramPacing.maxBurstBytes
    /// Earned but not yet whole bytes, in byte·ns (< 1e9): a pump every few
    /// µs at a thin pace would otherwise truncate away most of what it earned.
    private var paceCreditByteNS = 0
    private let paceRateAtomic = Atomic<Int>(DatagramPacing.bytesPerSecond)
    public var pacesDatagrams: Bool { true }
    /// Sets this transport's own pacer, and on one connection the stack's
    /// pacing ceiling too (`gq_set_max_pacing_rate`): while rust/quic paces
    /// its packets this transport's bucket steps aside (`pumpDatagrams`), and
    /// the host's loss-based pace bounds the stack's instead.
    public func setDatagramPaceRate(bytesPerSecond: Int) {
        let rate = max(DatagramPacing.minBytesPerSecond, bytesPerSecond)
        paceRateAtomic.store(rate, ordering: .relaxed)
        queue.async { [self] in
            guard !finished, oneConnection, let conn = controlConn else { return }
            conn.setMaxPacingRate(bytesPerSecond: UInt64(rate))
        }
    }
    private var paceRefillNS: UInt64 = 0
    private var paceTimer: (any DispatchSourceTimer)?
    private var paceTimerArmed = false
    /// Datagrams dropped by the pacing queue (overflow). `queue` only.
    public private(set) var pacingDroppedDatagrams = 0

    private var announcedReady = false
    /// What the control connection's path is (§6.10): `.directUDP` for a
    /// dialed socket or the listener; a host session admitted under the
    /// remote policy (an attached remote path, or a public source on the
    /// listener) has `isRemotePath`. Any thread.
    public var pathInfo: PacketPathInfo { pathInfoState.withLock { $0 } }
    private let pathInfoState = Mutex<PacketPathInfo>(.directUDP)
    /// The path changed mid-session (an ICE pair re-selected, a relay took
    /// over). Fires on `queue`; released at teardown.
    public var onPathChange: (PacketPathInfo) -> Void = { _ in }

    /// Server pairing: remote host string of the control connection (host role).
    var remoteHostString: String = ""
    /// Host side: viewer SPKI key ID from the control connection, for legacy two-tunnel pairing.
    var pairingKey: String?
    /// Host side: the viewer's address as dialed from ("100.64.0.7", "fe80::…").
    public var remoteAddress: String { remoteHostString }

    /// Server bookkeeping hook (internal): fires once, after the terminal state.
    var onTeardown: ((QUICTransport) -> Void)?
    /// `queue` only.
    var isEstablished: Bool { announcedReady }
    /// `queue` only.
    var isFinished: Bool { finished }
    /// Why the session ended — set at the fail site, for the app's log.
    public private(set) var lastFailReason = ""
    /// The peer ended the session on purpose: it closed the control stream
    /// cleanly (Disconnect, or quitting), rather than the connection failing
    /// or timing out.
    public private(set) var peerClosedCleanly = false

    // Viewer dial target
    private var dialHost: String = ""
    private var dialControlPort: UInt16 = 0
    private var dialDatagramPort: UInt16 = 0
    /// Tests: dial the legacy datagram tunnel at another address than the control
    /// tunnel (`dialHost`), forcing legacy two-tunnel ALPN `"glassact"`.
    var dialDatagramHost: String?
    /// Tests: force legacy two-tunnel ALPN `"glassact"` even when the peer supports `"glassact-2"`.
    var forceLegacyTwoTunnel = false
    private var pinnedFingerprint: String = ""
    private var clientIdentity: SecIdentity?
    private let observedHost = ObservedFingerprint()

    /// The certificate fingerprint the host actually presented on this dial
    /// (nil until its TLS handshake got that far).
    public var observedHostFingerprint: String? { observedHost.value.withLock { $0 } }

    private final class ObservedFingerprint: Sendable {
        let value = Mutex<String?>(nil)
    }

    /// Host side: the certificate the viewer presented on the control
    /// connection (mutual TLS) — its SHA-256 SPKI fingerprint and subject CN.
    public var peerCertificate: PeerCertificate? { peer.withLock { $0 } }
    private let peer = Mutex<PeerCertificate?>(nil)

    public struct PeerCertificate: Sendable, Equatable {
        public let fingerprint: String
        public let commonName: String
        public init(fingerprint: String, commonName: String) {
            self.fingerprint = fingerprint
            self.commonName = commonName
        }
        /// Headless Glass Act agents present this common name.
        public var isAgent: Bool { commonName == "glassact-agent" }
    }

    // MARK: - Construction

    /// Viewer side: dial `host:port` offering `glassact-2` (one connection) with
    /// automatic fallback to legacy `glassact` + `datagramPort` (`port + 1`),
    /// pinning the host's certificate fingerprint. Set callbacks, then `start()`.
    public static func connect(
        host: String, port: UInt16, fingerprint: String,
        datagramPort: UInt16? = nil, identity: SecIdentity? = nil,
        queue: DispatchQueue = DispatchQueue(label: "glassact.quic.client")
    ) -> QUICTransport {
        let transport = QUICTransport(role: .viewer, queue: queue)
        transport.clientIdentity = identity
        transport.dialHost = host
        transport.dialControlPort = port
        transport.dialDatagramPort = datagramPort ?? port &+ 1
        transport.pinnedFingerprint = QUICIdentity.normalize(fingerprint)
        return transport
    }

    /// Viewer side: dial over an already-connected packet path (§6.10: an ICE
    /// agent's, or in time a peer-to-peer or USB link), pinning the host's
    /// certificate fingerprint. One-connection ALPN only (a path has no
    /// `port + 1` for the legacy datagram tunnel), no SNI. The transport owns
    /// `path` from here (it cancels it at teardown) and sets its callbacks;
    /// set this transport's callbacks, then `start()`.
    public static func connect(
        path: any PacketTransport, fingerprint: String, identity: SecIdentity? = nil,
        queue: DispatchQueue = DispatchQueue(label: "glassact.quic.client")
    ) -> QUICTransport {
        let transport = QUICTransport(role: .viewer, queue: queue)
        transport.clientIdentity = identity
        transport.injectedPath = path
        transport.dialHost = path.peerDescription
        transport.pinnedFingerprint = QUICIdentity.normalize(fingerprint)
        transport.pathInfoState.withLock { $0 = path.pathInfo }
        return transport
    }

    init(role: Role, queue: DispatchQueue) {
        self.role = role
        self.queue = queue
    }

    /// Host side (called by QUICServer, on `queue`): adopt the established
    /// control connection. `path`: the attached path it arrived on (nil: the
    /// listener), owned from here and cancelled at teardown; its path changes
    /// and failure become this transport's. `pathInfo`: what the session's
    /// path is, as admitted.
    func attachControl(_ conn: RustQUICConnection, oneConnection: Bool, pathInfo: PacketPathInfo = .directUDP,
                       path: (any PacketTransport)? = nil, cleanup: @escaping @Sendable () -> Void) {
        self.controlConn = conn
        self.oneConnection = oneConnection
        // Only a one-connection Viewer (rust/quic, glassact-2) is known to adopt a replacement.
        videoRestartsLeft.store(oneConnection ? Self.maxVideoStreamRestarts : 0, ordering: .relaxed)
        self.controlCleanup = cleanup
        pathInfoState.withLock { $0 = pathInfo }
        if let path {
            controlPath = path
            observe(path, remote: pathInfo.isRemotePath)
        }
    }

    /// `queue`: `path`'s changes and failure become this transport's.
    /// `remote`: the session was admitted as remote, whatever the path says later.
    private func observe(_ path: any PacketTransport, remote: Bool) {
        path.onPathChange = { [weak self] info in
            guard let self, !self.finished else { return }
            var info = info
            if remote { info.isRemotePath = true }
            self.pathInfoState.withLock { $0 = info }
            self.onPathChange(info)
        }
        path.onFailure = { [weak self] reason in
            self?.fail("path failed: \(reason)")
        }
    }

    /// Host side (server, `queue`): an establishing legacy session hands its
    /// datagram tunnel to a newer dial replacing it from the same host.
    func takeDatagramForHandoff() -> (RustQUICConnection, @Sendable () -> Void)? {
        guard !announcedReady, !oneConnection, let conn = datagramConn, let cleanup = datagramCleanup else {
            return nil
        }
        datagramConn = nil
        datagramCleanup = nil
        datagramReady = false
        conn.onClosed = nil
        conn.onDatagram = nil
        conn.onAfterStep = nil
        conn.onBeforeFlush = nil
        return (conn, cleanup)
    }

    /// Host side (called by QUICServer): adopt an established legacy datagram tunnel.
    func attachDatagram(_ conn: RustQUICConnection, cleanup: @escaping @Sendable () -> Void) {
        queue.async { [self] in
            guard !finished, !oneConnection else {
                conn.closeAndFlush(app: true, error: 0)
                conn.invalidate()
                cleanup()
                return
            }
            if let existing = datagramConn {
                guard !announcedReady, existing !== conn else {
                    conn.closeAndFlush(app: true, error: 0)
                    conn.invalidate()
                    cleanup()
                    return
                }
                existing.onClosed = nil
                existing.closeAndFlush(app: true, error: 0)
                existing.invalidate()
                datagramCleanup?()
                datagramCleanup = nil
                datagramReady = false
            }
            datagramConn = conn
            datagramCleanup = cleanup
            if started {
                configureHostDatagram(conn)
            }
        }
    }

    public func start() {
        queue.async { [self] in
            guard !started else { return }
            started = true
            switch role {
            case .host:
                startHost()
            case .viewer:
                startViewer()
            }
            queue.asyncAfter(deadline: .now() + Self.establishTimeoutS) { [weak self] in
                guard let self, !self.finished, !self.announcedReady else { return }
                self.fail("not established within \(Int(Self.establishTimeoutS)) s")
            }
        }
    }

    /// Local teardown. Emits `.cancelled` exactly once (unless already ended).
    public func cancel() {
        queue.async { [self] in
            if lastFailReason.isEmpty { lastFailReason = "cancelled locally" }
            teardown(.cancelled)
        }
    }

    /// `queue` only (the server's: darko-display, DESIGN §6.10). A newer
    /// dial replaced this session. It goes quiet now, before the successor's
    /// `onTransport`: work already queued ahead of its teardown (its packets,
    /// a stream's end) reaches no control, video, darko or path callback.
    /// Then it ends as `cancel()` does, with `.cancelled` coming after the
    /// successor is handed over, so the owner sees the new session first.
    func supersede() {
        guard !finished else { return }
        releaseDeliveryCallbacks()
        if lastFailReason.isEmpty { lastFailReason = "replaced by a newer dial" }
        cancel()
    }

    /// Graceful local end: `last` goes out as the control stream's final bytes,
    /// then the stream ends (FIN), giving the peer `grace` to hang up cleanly.
    public func close(after last: Data, grace: TimeInterval = 1) {
        queue.async { [self] in
            guard !finished, !closing else { return }
            guard controlReady, let ctlID = controlStreamID, let conn = controlConn else { return cancel() }
            closing = true
            if lastFailReason.isEmpty { lastFailReason = "closed locally" }
            if !last.isEmpty {
                conn.writeStream(ctlID, data: last)
            }
            conn.finishStream(ctlID)
            conn.flush()
            // Strong: the owner may drop this transport now; it lives out the grace.
            queue.asyncAfter(deadline: .now() + grace) { [self] in teardown(.cancelled) }
        }
    }

    // MARK: - GlassActTransport

    public func sendControl(_ data: Data) {
        queue.async { [self] in
            guard !finished, !closing else { return }
            if controlReady, let ctlID = controlStreamID, let conn = controlConn {
                conn.writeStream(ctlID, data: data)
                conn.flush()
                quicDebug("\(role) control send \(data.count) B")
            } else {
                pendingControl.append(data)
                quicDebug("\(role) control send \(data.count) B -> pending (stream not ready)")
            }
        }
    }

    /// Bytes handed to the video stream but not yet sent onto the wire
    /// (queued before dispatch + unsent/retransmit bytes waiting on QUIC's
    /// congestion window). Excludes bytes already in flight awaiting peer ACK
    /// so `VideoRateController` does not mistake propagation BDP for backlog.
    public var videoBacklogBytes: Int {
        max(0, pendingVideoBytesAtomic.load(ordering: .relaxed)
            + streamUnsentVideoAtomic.load(ordering: .relaxed))
    }

    /// Host: queued for `queue`, plus the stream's bytes not acknowledged from its first gap
    /// (rust/quic's `unacked`: written − the acknowledged prefix). Its preamble counts until
    /// acknowledged. Viewer: nil.
    public var videoUnackedBytes: Int? {
        guard role == .host else { return nil }
        return max(0, pendingVideoBytesAtomic.load(ordering: .relaxed)
            + streamUnackedVideoAtomic.load(ordering: .relaxed))
    }

    /// `queue` only: the video stream's unsent and unacknowledged counts, unless a restart is
    /// on its way (`restartVideoStream` zeroed them for the stream it abandons).
    private func publishVideoStreamCounts(_ conn: RustQUICConnection, _ vidID: UInt64) {
        guard videoRestartsRequested.load(ordering: .relaxed) == videoRestartsApplied else { return }
        streamUnsentVideoAtomic.store(Int(conn.streamUnsent(vidID)), ordering: .relaxed)
        streamUnackedVideoAtomic.store(Int(conn.streamUnacked(vidID)), ordering: .relaxed)
    }

    /// Host, one connection: the generation skip's restart (§4.6). On `queue`, in order with
    /// `sendVideo`: video handed before it goes to the old stream, which is then reset
    /// (`videoStreamRestartError`; rust/quic drops its unsent bytes and retransmissions), and
    /// video handed after opens a new stream (preamble first) the Viewer adopts — which, or the
    /// reset, is its `onVideoReset`. This side's isn't called: the engine started it. The
    /// backlog and unacknowledged counts drop the old stream's at once, so the caller's next
    /// reading is of what it hands from here. At most `maxVideoStreamRestarts` a connection.
    public func restartVideoStream() -> Bool {
        guard role == .host else { return false }
        guard videoRestartsLeft.subtract(1, ordering: .relaxed).oldValue > 0 else {
            videoRestartsLeft.add(1, ordering: .relaxed)
            return false
        }
        videoRestartsRequested.add(1, ordering: .relaxed)
        streamUnsentVideoAtomic.store(0, ordering: .relaxed)
        streamUnackedVideoAtomic.store(0, ordering: .relaxed)
        queue.async { [self] in
            videoRestartsApplied += 1
            guard !finished, let conn = controlConn, let vidID = videoStreamID else { return }
            videoStreamID = nil
            conn.resetStream(vidID, error: Self.videoStreamRestartError)
            conn.flush()
            quicDebug("host: video stream \(vidID) abandoned (restart)")
        }
        return true
    }

    public func sendVideo(_ data: Data) {
        pendingVideoBytesAtomic.add(data.count, ordering: .relaxed)
        queue.async { [self] in
            guard !finished, role == .host, let conn = controlConn else {
                pendingVideoBytesAtomic.subtract(data.count, ordering: .relaxed)
                return
            }
            if videoStreamID == nil {
                // Bidirectional so older Apple NWConnectionGroup viewers (which advertise
                // 0 unidirectional streams) accept the stream too.
                guard let vidID = conn.openStream(bidi: true, controlPriority: false) else {
                    pendingVideoBytesAtomic.subtract(data.count, ordering: .relaxed)
                    quicDebug("host: video stream open failed")
                    return
                }
                videoStreamID = vidID
                conn.writeStream(vidID, data: Data([Self.videoPreamble]))
            }
            if let vidID = videoStreamID {
                conn.writeStream(vidID, data: data)
                conn.flush()
                // Update unsent BEFORE clearing pending so a concurrent reader never
                // sees a transient zero dip when bytes remain queued behind cwnd.
                publishVideoStreamCounts(conn, vidID)
                pendingVideoBytesAtomic.subtract(data.count, ordering: .relaxed)
            } else {
                pendingVideoBytesAtomic.subtract(data.count, ordering: .relaxed)
            }
        }
    }

    /// Host: `data` onto the darko stream (§15), opened lazily like the video
    /// stream. Dropped once `maxDarkoStreams` have been opened.
    public func sendDarkoStream(_ data: Data) {
        pendingDarkoBytesAtomic.add(data.count, ordering: .relaxed)
        queue.async { [self] in
            defer { pendingDarkoBytesAtomic.subtract(data.count, ordering: .relaxed) }
            guard !finished, !closing, role == .host, let conn = controlConn else { return }
            guard let id = writeDarkoLane(&darkoStreamID, opened: &darkoStreamsOpened, limit: Self.maxDarkoStreams,
                                          preamble: Self.darkoPreamble, priority: .realTime,
                                          data: data, conn: conn) else { return }
            streamUnsentDarkoAtomic.store(Int(conn.streamUnsent(id)), ordering: .relaxed)
        }
    }

    /// Host: `data` onto the darko stream unless its backlog
    /// (`darkoStreamBacklogBytes`) is already past `maxUnsentBytes`: then
    /// it is dropped whole, and the result is false. For audio
    /// (`defaultDarkoAudioMaxUnsentBytes`): a stalled link sheds fresh
    /// packets instead of queueing seconds of stale sound ahead of video. `data` must be whole messages, since a drop takes all of it.
    @discardableResult
    public func sendDarkoStream(_ data: Data, maxUnsentBytes: Int) -> Bool {
        guard darkoStreamBacklogBytes <= maxUnsentBytes else { return false }
        sendDarkoStream(data)
        return true
    }

    /// Host: `data` onto the bulk stream (§15), opened lazily at bulk
    /// priority, so its bytes queue behind control and the darko stream, never
    /// ahead of them. Dropped once `maxDarkoBulkStreams` have been opened.
    public func sendDarkoBulkStream(_ data: Data) {
        pendingBulkBytesAtomic.add(data.count, ordering: .relaxed)
        queue.async { [self] in
            defer { pendingBulkBytesAtomic.subtract(data.count, ordering: .relaxed) }
            guard !finished, !closing, role == .host, let conn = controlConn else { return }
            guard let id = writeDarkoLane(&darkoBulkStreamID, opened: &darkoBulkStreamsOpened,
                                          limit: Self.maxDarkoBulkStreams, preamble: Self.darkoBulkPreamble,
                                          priority: .normal, data: data, conn: conn) else { return }
            streamUnsentBulkAtomic.store(Int(conn.streamUnsent(id)), ordering: .relaxed)
        }
    }

    /// `queue` only: `data` onto the lane whose stream is `streamID`, opening
    /// it first (preamble, then `data`) while fewer than `limit` have been.
    /// The stream written, or nil.
    private func writeDarkoLane(_ streamID: inout UInt64?, opened: inout Int, limit: Int, preamble: UInt8,
                                priority: RustQUICConnection.StreamPriority, data: Data,
                                conn: RustQUICConnection) -> UInt64? {
        if streamID == nil {
            guard opened < limit, let id = conn.openStream(bidi: true, priority: priority) else {
                quicDebug("host: darko stream 0x\(String(preamble, radix: 16)) not opened (\(opened) opened)")
                return nil
            }
            opened += 1
            streamID = id
            conn.writeStream(id, data: Data([preamble]))
        }
        guard let id = streamID else { return nil }
        conn.writeStream(id, data: data)
        conn.flush()
        return id
    }

    /// Any thread: sets `onDarkoStreamReset` on `queue`, where it fires, for
    /// an owner that attaches once the transport runs (a darko session at
    /// `.ready`). Setting the property from another thread then would race
    /// its reads. After the terminal state it does nothing.
    public func setOnDarkoStreamReset(_ handler: @escaping @Sendable () -> Void) {
        queue.async { [self] in
            guard !finished else { return }
            onDarkoStreamReset = handler
        }
    }

    /// Any thread: sets `onDarkoBulkStreamReset` on `queue`, as
    /// `setOnDarkoStreamReset` does for the darko stream.
    public func setOnDarkoBulkStreamReset(_ handler: @escaping @Sendable () -> Void) {
        queue.async { [self] in
            guard !finished else { return }
            onDarkoBulkStreamReset = handler
        }
    }

    /// Tests only: reset the host's darko stream as a mid-session stream failure would.
    func testKillDarkoStream() {
        queue.async { [self] in
            guard !finished, let conn = controlConn, let id = darkoStreamID else { return }
            darkoStreamID = nil
            streamUnsentDarkoAtomic.store(0, ordering: .relaxed)
            conn.resetStream(id, error: 1)
            conn.flush()
            onDarkoStreamReset()
        }
    }

    /// Tests only: reset the host's bulk stream as a mid-session stream failure would.
    func testKillDarkoBulkStream() {
        queue.async { [self] in
            guard !finished, let conn = controlConn, let id = darkoBulkStreamID else { return }
            darkoBulkStreamID = nil
            streamUnsentBulkAtomic.store(0, ordering: .relaxed)
            conn.resetStream(id, error: 1)
            conn.flush()
            onDarkoBulkStreamReset()
        }
    }

    /// The one-connection path's congestion and pacing state as of the
    /// last step (nil before one, and on the legacy two-tunnel path's
    /// datagram side). Any thread.
    public var pathStats: QUICPathStats? { pathStatsState.withLock { $0 } }
    /// rust/quic's pacer rate (`gq_path_stats`), as of the last step.
    public var stackPacingRate: Int? { pathStats.flatMap { $0.pacingRate > 0 ? $0.pacingRate : nil } }
    public var stackWindow: (cwnd: Int, bytesInFlight: Int)? {
        pathStats.flatMap { $0.cwnd > 0 ? ($0.cwnd, $0.bytesInFlight) : nil }
    }
    public func datagramHandoffUS(index: UInt64) -> UInt64? { handoffLog.withLock { $0.handoffUS(index: index) } }
    /// rust/quic's declared-lost count (`gq_path_stats`), as of the last
    /// step: on one connection only, where it is the datagrams' own (the
    /// legacy tunnel's stats are its control connection's).
    public var stackLostPackets: Int? {
        let lost = stackLostAtomic.load(ordering: .relaxed)
        return lost >= 0 ? lost : nil
    }

    public var transportRTT: (smoothedUS: UInt64, minUS: UInt64)? {
        let smoothed = rttSmoothedUS.load(ordering: .relaxed)
        guard smoothed > 0 else { return nil }
        return (smoothed, rttMinUS.load(ordering: .relaxed))
    }

    public var transportLatestRTTUS: UInt64? {
        let latest = rttLatestUS.load(ordering: .relaxed)
        return latest > 0 ? latest : nil
    }

    /// Tests only: reset the host's video stream as a mid-session stream failure would.
    func testKillVideoStream() {
        queue.async { [self] in
            guard !finished, let conn = controlConn, let vidID = videoStreamID else { return }
            videoStreamID = nil
            streamUnsentVideoAtomic.store(0, ordering: .relaxed)
            streamUnackedVideoAtomic.store(0, ordering: .relaxed)
            conn.resetStream(vidID, error: 1)
            conn.flush()
            onVideoReset()
        }
    }

    public func sendDatagram(_ data: Data) {
        queue.async { [self] in
            enqueueDatagram(data)
            pumpDatagrams()
        }
    }

    /// One hop onto the transport queue for a whole batch; the pacer + QUIC
    /// congestion window release it without overflowing UDP receive buffers.
    public func sendDatagrams(_ batch: [Data]) {
        guard !batch.isEmpty else { return }
        queue.async { [self] in
            for data in batch { enqueueDatagram(data) }
            pumpDatagrams()
        }
    }

    /// `queue` only.
    private var activeDatagramConn: RustQUICConnection? {
        oneConnection ? controlConn : datagramConn
    }

    /// `queue` only.
    private func enqueueDatagram(_ data: Data) {
        let index = datagramsHanded
        datagramsHanded &+= 1
        guard !finished, datagramReady, activeDatagramConn != nil else { return }
        if datagramRingCount == Self.maxQueuedDatagrams { // full: drop the oldest (INV-5)
            let dropped = datagramRing[datagramRingHead]!
            datagramRing[datagramRingHead] = nil
            datagramRingHead = (datagramRingHead + 1) % Self.maxQueuedDatagrams
            datagramRingCount -= 1
            queuedDatagramBytesAtomic.subtract(dropped.count, ordering: .relaxed)
            pacingDroppedDatagrams += 1
        }
        datagramRing[(datagramRingHead + datagramRingCount) % Self.maxQueuedDatagrams] = data
        datagramRingIndex[(datagramRingHead + datagramRingCount) % Self.maxQueuedDatagrams] = index
        datagramRingCount += 1
        queuedDatagramBytesAtomic.add(data.count, ordering: .relaxed)
    }

    /// Releases queued datagrams as far as the token bucket and QUIC congestion
    /// window room (above the control-stream reserve) allow. `queue` only.
    ///
    /// The bucket earns `rate` bytes/s and holds at most one burst at that
    /// rate (`DatagramPacing.burstBytes`, ~5 ms of it): a pause refills it to
    /// one burst, never more. The timer's 1 ms minimum wait can't throttle
    /// the pace: a burst holds ≥ 2.2 ms of any rate up to `maxRate` (5.2 ms
    /// at 50 MB/s), so a wake never finds the bucket already capped.
    ///
    /// One connection with rust/quic pacing its own packets: its pacer is the
    /// one, and this bucket steps aside (the ring drains as `datagramRoom`,
    /// bounded by the stack's pacer, allows). Two buckets in series beat: a
    /// stack wake with room found this one empty and armed its timer ~1–2 ms
    /// on, while video took the room. The stack's timer fires whenever its
    /// pacer refills half a burst, whatever it holds, and `onAfterStep`
    /// pumps again.
    private func pumpDatagrams(flush: Bool = true) {
        guard !finished, datagramRingCount > 0, let dgConn = activeDatagramConn else { return }
        let now = DispatchTime.now().uptimeNanoseconds
        if oneConnection && stackPacingRate != nil {
            drainDatagrams(dgConn, nowUS: now / 1_000, tokens: nil, flush: flush)
            return
        }
        let rate = paceRateAtomic.load(ordering: .relaxed)
        let cap = DatagramPacing.burstBytes(bytesPerSecond: rate)
        if paceRefillNS != 0 {
            let credit = paceCreditByteNS + Int(min(now &- paceRefillNS, 1_000_000_000)) * rate
            paceCreditByteNS = credit % 1_000_000_000
            paceTokens = min(paceTokens + credit / 1_000_000_000, cap)
            if paceTokens == cap { paceCreditByteNS = 0 }
        } else {
            paceTokens = min(paceTokens, cap)
        }
        paceRefillNS = now
        guard paceTokens > 0 else {
            armPaceTimer()
            return
        }
        drainDatagrams(dgConn, nowUS: now / 1_000, tokens: &paceTokens, flush: flush)
        if datagramRingCount > 0 && paceTokens <= 0 {
            armPaceTimer()
        }
        // (A pump stopped on `datagramRoom == 0` — the window or the stack's
        // pacer — resumes at the next step: before its flush via
        // `onBeforeFlush`, and after it via `onAfterStep`.)
    }

    /// Hands the ring's datagrams to the stack while it has room (and
    /// `tokens`, when this transport paces), stamping when each left
    /// (`datagramHandoffUS`). `queue` only.
    private func drainDatagrams(_ dgConn: RustQUICConnection, nowUS: UInt64, tokens: UnsafeMutablePointer<Int>?,
                                flush: Bool = true) {
        var firstSent: UInt64?, lastSent: UInt64 = 0
        while tokens.map({ $0.pointee > 0 }) ?? true, datagramRingCount > 0, dgConn.datagramRoom > 0 {
            let next = datagramRing[datagramRingHead]!
            datagramRing[datagramRingHead] = nil
            lastSent = datagramRingIndex[datagramRingHead]
            if firstSent == nil { firstSent = lastSent }
            datagramRingHead = (datagramRingHead + 1) % Self.maxQueuedDatagrams
            datagramRingCount -= 1
            queuedDatagramBytesAtomic.subtract(next.count, ordering: .relaxed)
            tokens?.pointee -= next.count // may dip below zero by one datagram
            _ = dgConn.sendDatagram(next, nowUS: nowUS)
        }
        if let firstSent {
            if flush { dgConn.flush(nowUS: nowUS) }
            handoffLog.withLock { $0.record(first: firstSent, last: lastSent, atUS: nowUS) }
        }
    }

    /// `queue` only.
    private func armPaceTimer() {
        guard !paceTimerArmed, !finished, paceTokens <= 0 else { return }
        let timer: any DispatchSourceTimer
        if let paceTimer {
            timer = paceTimer
        } else {
            timer = DispatchSource.makeTimerSource(queue: queue)
            timer.setEventHandler { [weak self] in
                guard let self else { return }
                self.paceTimerArmed = false
                self.pumpDatagrams()
            }
            timer.schedule(deadline: .distantFuture)
            timer.resume()
            paceTimer = timer
        }
        let deficit = 1 - paceTokens + 1200
        let waitNS = max(1_000_000, deficit * 1_000_000_000 / paceRateAtomic.load(ordering: .relaxed))
        paceTimerArmed = true
        timer.schedule(deadline: .now() + .nanoseconds(waitNS), leeway: .microseconds(250))
    }

    // MARK: - Host

    private func startHost() {
        guard let conn = controlConn else {
            fail("host: no control connection")
            return
        }
        if conn.isClosed {
            fail("host: control connection closed before start")
            return
        }
        self.peer.withLock { $0 = conn.peerCertificate }
        conn.enableKeepAlive()
        controlConnConfirmed = true

        guard let ctlID = conn.openStream(bidi: true, controlPriority: true) else {
            fail("host: control stream open failed")
            return
        }
        controlStreamID = ctlID
        controlReady = true

        conn.onStreamData = { [weak self] streamID, data in
            guard let self, !self.finished else { return }
            if streamID == self.controlStreamID {
                self.onControl(data)
            }
        }
        conn.onStreamFinished = { [weak self] streamID, wasReset in
            guard let self, !self.finished else { return }
            if streamID == self.controlStreamID {
                if !wasReset { self.peerClosedCleanly = true }
                self.fail("control stream ended (reset=\(wasReset))")
            } else if streamID == self.videoStreamID {
                self.videoStreamID = nil
                self.streamUnsentVideoAtomic.store(0, ordering: .relaxed)
                self.streamUnackedVideoAtomic.store(0, ordering: .relaxed)
                self.onVideoReset()
            } else if streamID == self.darkoStreamID {
                self.darkoStreamID = nil
                self.streamUnsentDarkoAtomic.store(0, ordering: .relaxed)
                self.onDarkoStreamReset()
            } else if streamID == self.darkoBulkStreamID {
                self.darkoBulkStreamID = nil
                self.streamUnsentBulkAtomic.store(0, ordering: .relaxed)
                self.onDarkoBulkStreamReset()
            }
        }
        conn.onClosed = { [weak self] info, reason in
            self?.fail("control connection closed (kind=\(info.kind) err=\(info.error) \(reason))")
        }
        conn.onAfterStep = { [weak self] in
            self?.refreshAfterStep()
        }
        // Before each flush the stack makes on its own (a timer, a received
        // batch): the ring's datagrams take their turn with the streams (rust/quic
        // alternates them) instead of waiting for the flush's after-step.
        conn.onBeforeFlush = { [weak self] in
            guard let self, self.oneConnection, !self.finished, self.datagramRingCount > 0, !self.paceTimerArmed else { return }
            self.pumpDatagrams(flush: false)
        }

        if oneConnection {
            conn.onDatagram = { [weak self] data in
                guard let self, !self.finished else { return }
                self.onDatagram(data)
            }
            let maxDg = conn.maxDatagramPayload
            if maxDg > 0 {
                maxDatagramSizeAtomic.store(maxDg, ordering: .relaxed)
            }
            datagramReady = true
        } else if let dgConn = datagramConn {
            configureHostDatagram(dgConn)
        }

        flushPendingControl()
        conn.drainPendingAppEvents()
        conn.flush()
        announceReadyIfComplete()
    }

    private func configureHostDatagram(_ conn: RustQUICConnection) {
        guard !finished, datagramConn === conn else { return }
        if conn.isClosed {
            fail("host: datagram connection already closed")
            return
        }
        conn.enableKeepAlive()
        conn.onDatagram = { [weak self] data in
            guard let self, !self.finished else { return }
            self.onDatagram(data)
        }
        conn.onClosed = { [weak self] info, reason in
            guard let self, self.datagramConn === conn else { return }
            self.fail("datagram connection closed (kind=\(info.kind) err=\(info.error) \(reason))")
        }
        conn.onAfterStep = { [weak self] in
            guard let self, !self.finished else { return }
            if self.datagramRingCount > 0 && !self.paceTimerArmed {
                self.pumpDatagrams()
            }
        }
        conn.onBeforeFlush = { [weak self] in
            guard let self, !self.finished, self.datagramRingCount > 0, !self.paceTimerArmed else { return }
            self.pumpDatagrams(flush: false)
        }
        let maxDg = conn.maxDatagramPayload
        if maxDg > 0 {
            maxDatagramSizeAtomic.store(maxDg, ordering: .relaxed)
        }
        datagramReady = true
        conn.drainPendingAppEvents()
        announceReadyIfComplete()
    }

    // MARK: - Viewer

    private func startViewer() {
        onState(.connecting)
        if let path = injectedPath {
            injectedPath = nil
            dialViewerControl(over: path, alpns: [Self.oneConnALPN], sni: nil)
            return
        }
        let host = dialHost
        let port = dialControlPort
        UDPAddress.resolve(host: host, port: port, queue: queue) { [weak self] address in
            guard let self, !self.finished else { return }
            guard let address else {
                self.fail("failed to resolve \(host):\(port)")
                return
            }
            self.dialViewerControl(to: address)
        }
    }

    private func dialViewerControl(to address: UDPAddress) {
        let socket: UDPSocket
        do {
            socket = try UDPSocket.dial(to: address, queue: queue)
        } catch {
            fail("viewer control socket failed: \(error)")
            return
        }
        let useLegacyOnly = forceLegacyTwoTunnel || dialDatagramHost != nil
        let alpns = useLegacyOnly ? [Self.alpn] : [Self.oneConnALPN, Self.alpn]
        let sni = UDPAddress.parseLiteral(host: dialHost, port: 0) == nil ? dialHost : nil
        dialViewerControl(over: socket, alpns: alpns, sni: sni)
    }

    /// `queue`: the control connection over `path` (a dialed socket, or an
    /// injected path), which this transport owns from here.
    private func dialViewerControl(over path: any PacketTransport, alpns: [String], sni: String?) {
        let expected = pinnedFingerprint
        let observed = observedHost

        guard let conn = RustQUICConnection.makeClient(
            alpns: alpns,
            identity: clientIdentity,
            serverName: sni,
            maxPacket: path.maxPacket,
            path: path,
            queue: queue,
            verifyPeer: { keyID, _, _ in
                observed.value.withLock { $0 = keyID }
                return expected.isEmpty || keyID == expected
            }
        ) else {
            path.cancel()
            fail("viewer QUIC client init failed (AES hardware required)")
            return
        }
        controlPath = path
        controlConn = conn

        conn.onEstablished = { [weak self] in
            guard let self, !self.finished else { return }
            let alpn = conn.negotiatedALPN
            quicDebug("viewer control established, alpn=\(alpn ?? "none")")
            if alpn == Self.oneConnALPN {
                self.oneConnection = true
                let maxDg = conn.maxDatagramPayload
                if maxDg > 0 {
                    self.maxDatagramSizeAtomic.store(maxDg, ordering: .relaxed)
                }
                conn.onDatagram = { [weak self] data in
                    guard let self, !self.finished else { return }
                    self.onDatagram(data)
                }
            } else {
                self.oneConnection = false
                self.startViewerLegacyDatagram()
            }
        }
        conn.onConfirmed = { [weak self] in
            guard let self, !self.finished else { return }
            self.controlConnConfirmed = true
            conn.enableKeepAlive()
            if self.oneConnection {
                let maxDg = conn.maxDatagramPayload
                if maxDg > 0 {
                    self.maxDatagramSizeAtomic.store(maxDg, ordering: .relaxed)
                }
                self.datagramReady = true
            }
            self.announceReadyIfComplete()
        }
        conn.onStreamData = { [weak self] streamID, data in
            self?.viewerReceiveStreamData(streamID, data)
        }
        conn.onStreamFinished = { [weak self] streamID, wasReset in
            self?.viewerReceiveStreamFinished(streamID, wasReset: wasReset)
        }
        conn.onClosed = { [weak self] info, reason in
            self?.fail("viewer control closed (kind=\(info.kind) err=\(info.error) \(reason))")
        }
        conn.onAfterStep = { [weak self] in
            self?.refreshAfterStep()
        }
        // Before each flush the stack makes on its own (a timer, a received
        // batch): the ring's datagrams take their turn with the streams (rust/quic
        // alternates them) instead of waiting for the flush's after-step.
        conn.onBeforeFlush = { [weak self] in
            guard let self, self.oneConnection, !self.finished, self.datagramRingCount > 0, !self.paceTimerArmed else { return }
            self.pumpDatagrams(flush: false)
        }

        path.onPacket = { [weak conn] ptr, count, nowUS in
            conn?.receiveOnly(ptr, count: count, nowUS: nowUS)
        }
        path.onDrainComplete = { [weak conn] nowUS in
            conn?.finishReceiveBatch(nowUS: nowUS)
        }
        observe(path, remote: false)
        path.start(on: queue)
        conn.flush()
    }

    /// Fallback when dialing an older Host that only supports legacy ALPN `"glassact"`.
    private func startViewerLegacyDatagram() {
        guard !finished, datagramConn == nil else { return }
        let host = dialDatagramHost ?? dialHost
        let port = dialDatagramPort
        UDPAddress.resolve(host: host, port: port, queue: queue) { [weak self] address in
            guard let self, !self.finished else { return }
            guard let address else {
                self.fail("failed to resolve datagram host \(host):\(port)")
                return
            }
            self.dialViewerLegacyDatagram(to: address)
        }
    }

    private func dialViewerLegacyDatagram(to address: UDPAddress) {
        let socket: UDPSocket
        do {
            socket = try UDPSocket.dial(to: address, queue: queue)
        } catch {
            fail("viewer datagram socket failed: \(error)")
            return
        }
        let expected = pinnedFingerprint
        let observed = observedHost
        let dgHost = dialDatagramHost ?? dialHost
        let sni = UDPAddress.parseLiteral(host: dgHost, port: 0) == nil ? dgHost : nil

        guard let conn = RustQUICConnection.makeClient(
            alpns: [Self.alpn],
            identity: clientIdentity,
            serverName: sni,
            path: socket,
            queue: queue,
            verifyPeer: { keyID, _, _ in
                observed.value.withLock { if $0 == nil { $0 = keyID } }
                return expected.isEmpty || keyID == expected
            }
        ) else {
            socket.cancel()
            fail("viewer datagram QUIC client init failed")
            return
        }
        datagramSocket = socket
        datagramConn = conn

        conn.onConfirmed = { [weak self] in
            guard let self, !self.finished else { return }
            conn.enableKeepAlive()
            let maxDg = conn.maxDatagramPayload
            if maxDg > 0 {
                self.maxDatagramSizeAtomic.store(maxDg, ordering: .relaxed)
            }
            self.datagramReady = true
            self.announceReadyIfComplete()
        }
        conn.onDatagram = { [weak self] data in
            guard let self, !self.finished else { return }
            self.onDatagram(data)
        }
        conn.onClosed = { [weak self] info, reason in
            self?.fail("viewer datagram closed (kind=\(info.kind) err=\(info.error) \(reason))")
        }
        conn.onAfterStep = { [weak self] in
            guard let self, !self.finished else { return }
            if self.datagramRingCount > 0 && !self.paceTimerArmed {
                self.pumpDatagrams()
            }
        }
        conn.onBeforeFlush = { [weak self] in
            guard let self, !self.finished, self.datagramRingCount > 0, !self.paceTimerArmed else { return }
            self.pumpDatagrams(flush: false)
        }

        socket.onPacket = { [weak conn] ptr, count, nowUS in
            conn?.receiveOnly(ptr, count: count, nowUS: nowUS)
        }
        socket.onDrainComplete = { [weak conn] nowUS in
            conn?.finishReceiveBatch(nowUS: nowUS)
        }
        socket.start()
        conn.flush()
    }

    /// `queue` only. First byte on a host-opened stream demuxes video (`0x56`) vs control.
    private func viewerReceiveStreamData(_ streamID: UInt64, _ data: Data) {
        guard !finished, !data.isEmpty else { return }
        if streamID == controlStreamID {
            onControl(data)
            return
        }
        if streamID == videoStreamID {
            onVideo(data)
            return
        }
        if streamID == darkoStreamID {
            onDarkoStream(data)
            return
        }
        if streamID == darkoBulkStreamID {
            onDarkoBulkStream(data)
            return
        }
        if ignoredStreams.contains(streamID) {
            return
        }
        // A darko stream (§15). Demuxed like video, ahead of control
        // adoption: control speaks HELLO (0x01) first, so a 0xDA stream is
        // never control, whichever stream's bytes arrive first.
        if data[data.startIndex] == Self.darkoPreamble {
            quicDebug("viewer: adopted darko stream \(streamID)")
            if let old = darkoStreamID, old != streamID {
                ignoredStreams.insert(old)
                onDarkoStreamReset()
            }
            darkoStreamID = streamID
            let rest = data.dropFirst()
            if !rest.isEmpty { onDarkoStream(Data(rest)) }
            return
        }
        // The bulk stream (§15), likewise: 0xDB is never control's first byte.
        if data[data.startIndex] == Self.darkoBulkPreamble {
            quicDebug("viewer: adopted darko bulk stream \(streamID)")
            if let old = darkoBulkStreamID, old != streamID {
                ignoredStreams.insert(old)
                onDarkoBulkStreamReset()
            }
            darkoBulkStreamID = streamID
            let rest = data.dropFirst()
            if !rest.isEmpty { onDarkoBulkStream(Data(rest)) }
            return
        }
        if data[data.startIndex] == Self.videoPreamble {
            quicDebug("viewer: adopted video stream \(streamID)")
            if let old = videoStreamID, old != streamID {
                ignoredStreams.insert(old)
                onVideoReset()
            }
            videoStreamID = streamID
            let rest = data.dropFirst()
            if !rest.isEmpty { onVideo(Data(rest)) }
            return
        }
        if controlStreamID == nil {
            quicDebug("viewer: adopted control stream \(streamID)")
            controlStreamID = streamID
            controlConn?.setStreamPriority(streamID, controlPriority: true)
            controlReady = true
            flushPendingControl()
            onControl(data)
            return
        }
        ignoredStreams.insert(streamID)
    }

    private func viewerReceiveStreamFinished(_ streamID: UInt64, wasReset: Bool) {
        guard !finished else { return }
        if streamID == controlStreamID {
            if !wasReset { peerClosedCleanly = true }
            fail("control stream ended (reset=\(wasReset))")
        } else if streamID == videoStreamID {
            quicDebug("viewer video stream \(streamID) ended (reset=\(wasReset))")
            ignoredStreams.insert(streamID)
            videoStreamID = nil
            onVideoReset()
        } else if streamID == darkoStreamID {
            quicDebug("viewer darko stream \(streamID) ended (reset=\(wasReset))")
            ignoredStreams.insert(streamID)
            darkoStreamID = nil
            onDarkoStreamReset()
        } else if streamID == darkoBulkStreamID {
            quicDebug("viewer darko bulk stream \(streamID) ended (reset=\(wasReset))")
            ignoredStreams.insert(streamID)
            darkoBulkStreamID = nil
            onDarkoBulkStreamReset()
        }
    }

    // MARK: - Shared plumbing

    /// §3.9 — sign-in options used by `SignInClient` (`NWConnection`).
    static func signInOptions() -> NWProtocolQUIC.Options {
        let options = NWProtocolQUIC.Options(alpn: [signInALPN])
        options.idleTimeout = 15_000
        options.initialMaxStreamsBidirectional = 1
        options.initialMaxData = 16 * 1024
        options.initialMaxStreamDataBidirectionalLocal = 8 * 1024
        options.initialMaxStreamDataBidirectionalRemote = 8 * 1024
        return options
    }

    /// The control connection's RTT, as of now, into what `transportRTT` and
    /// `transportLatestRTTUS` read (after every step, and once more at ready).
    private func publishRTT(_ conn: RustQUICConnection) {
        if let rtt = conn.rtt {
            rttSmoothedUS.store(rtt.smoothedUS, ordering: .relaxed)
            rttMinUS.store(rtt.minUS, ordering: .relaxed)
        }
        if let latest = conn.latestRTTUS {
            rttLatestUS.store(latest, ordering: .relaxed)
        }
    }

    private func refreshAfterStep() {
        guard !finished, let conn = controlConn else { return }
        publishRTT(conn)
        if let p = conn.pathStats {
            if p.packets_sent != packetsSentSeen {
                packetsSentSeen = p.packets_sent
                lastPacketSentAtomic.store(MonotonicClock.nowUS, ordering: .relaxed)
            }
            let stats = QUICPathStats(pacingRate: Int(p.pacing_rate), pacingBurst: Int(p.pacing_burst),
                                      pacedPolls: Int(p.paced), bandwidth: Int(p.bandwidth),
                                      cwnd: Int(p.cwnd), bytesInFlight: Int(p.bytes_in_flight),
                                      lostPackets: Int(p.lost_packets), packetsSent: Int(p.packets_sent),
                                      sendErrors: conn.socketSendErrors ?? UDPSendErrors(),
                                      maxPacket: Int(p.max_packet), mtuState: Int(p.mtu_state))
            pathStatsState.withLock { $0 = stats }
            stackLostAtomic.store(oneConnection ? stats.lostPackets : -1, ordering: .relaxed)
        }
        if let vidID = videoStreamID {
            publishVideoStreamCounts(conn, vidID)
        }
        if let id = darkoStreamID, role == .host {
            streamUnsentDarkoAtomic.store(Int(conn.streamUnsent(id)), ordering: .relaxed)
        }
        if let id = darkoBulkStreamID, role == .host {
            streamUnsentBulkAtomic.store(Int(conn.streamUnsent(id)), ordering: .relaxed)
        }
        if oneConnection && datagramRingCount > 0 && !paceTimerArmed {
            pumpDatagrams()
        }
    }

    private func flushPendingControl() {
        guard controlReady, let ctlID = controlStreamID, let conn = controlConn, !pendingControl.isEmpty else {
            return
        }
        for data in pendingControl {
            quicDebug("\(role) control flush \(data.count) B")
            conn.writeStream(ctlID, data: data)
        }
        pendingControl.removeAll()
        conn.flush()
    }

    private func announceReadyIfComplete() {
        guard !announcedReady, datagramReady else { return }
        switch role {
        case .host:
            guard controlReady else { return }
        case .viewer:
            guard controlConnConfirmed else { return }
        }
        announcedReady = true
        // The handshake's RTT, before anyone reads it at ready (Wave 10B-2 review): the step that
        // completed the handshake publishes it only after this, and the Host sizes its
        // EARLY_GEOMETRY wait from it at ready (`FastColdConnect.hintWaitUS`; without it, 100 ms).
        if let conn = controlConn { publishRTT(conn) }
        onState(.ready)
    }

    private func fail(_ reason: String) {
        guard !finished else { return }
        if lastFailReason.isEmpty { lastFailReason = reason }
        quicDebug("\(role) FAIL: \(reason)")
        teardown(closing ? .cancelled : (announcedReady ? .failed : .cancelled))
    }

    /// `queue` only. Single end-of-session path: emit terminal state once,
    /// flush QUIC `CONNECTION_CLOSE`, invalidate connections & sockets, release callbacks.
    private func teardown(_ terminal: TransportState) {
        guard !finished else { return }
        finished = true
        onState(terminal)

        if let conn = controlConn {
            conn.closeAndFlush(app: true, error: 0)
            conn.invalidate()
        }
        controlConn = nil
        controlCleanup?()
        controlCleanup = nil
        controlPath?.cancel()
        controlPath = nil
        injectedPath?.cancel()
        injectedPath = nil

        if let dg = datagramConn {
            dg.closeAndFlush(app: true, error: 0)
            dg.invalidate()
        }
        datagramConn = nil
        datagramCleanup?()
        datagramCleanup = nil
        datagramSocket?.cancel()
        datagramSocket = nil

        videoStreamID = nil
        darkoStreamID = nil
        darkoBulkStreamID = nil
        pendingVideoBytesAtomic.store(0, ordering: .relaxed)
        streamUnsentVideoAtomic.store(0, ordering: .relaxed)
        streamUnackedVideoAtomic.store(0, ordering: .relaxed)
        streamUnsentDarkoAtomic.store(0, ordering: .relaxed)
        streamUnsentBulkAtomic.store(0, ordering: .relaxed)
        pendingControl.removeAll()
        ignoredStreams.removeAll()
        for i in datagramRing.indices { datagramRing[i] = nil }
        datagramRingHead = 0
        datagramRingCount = 0
        queuedDatagramBytesAtomic.store(0, ordering: .relaxed)
        paceTimer?.cancel()
        paceTimer = nil
        releaseDeliveryCallbacks()
        onState = { _ in }
        let hook = onTeardown
        onTeardown = nil
        hook?(self)
    }

    /// `queue` only: every delivery callback back to a no-op (`onState`
    /// still reports the end).
    private func releaseDeliveryCallbacks() {
        onControl = { _ in }
        onDatagram = { _ in }
        onVideo = { _ in }
        onVideoReset = {}
        onDarkoStream = { _ in }
        onDarkoStreamReset = {}
        onDarkoBulkStream = { _ in }
        onDarkoBulkStreamReset = {}
        onPathChange = { _ in }
    }
}

// MARK: - Sign-in exchange (Host side)

/// Host side of one sign-in connection (§3.9) over `RustQUICConnection`.
private final class SignInExchange: @unchecked Sendable {
    typealias Handler = (SignInRequest, @escaping @Sendable (SignInResponse) -> Void) -> Void

    private let conn: RustQUICConnection
    private let queue: DispatchQueue
    private let onEnd: () -> Void
    private var handle: Handler?
    private var streamID: UInt64?
    private var received: [UInt8] = []
    private var ended = false

    init(conn: RustQUICConnection, queue: DispatchQueue, handle: @escaping Handler, onEnd: @escaping () -> Void) {
        self.conn = conn
        self.queue = queue
        self.handle = handle
        self.onEnd = onEnd
    }

    func start() {
        conn.onStreamData = { [weak self] id, data in
            self?.receiveData(streamID: id, data: data)
        }
        conn.onStreamFinished = { [weak self] id, wasReset in
            self?.receiveFinished(streamID: id, wasReset: wasReset)
        }
        conn.onClosed = { [weak self] _, _ in
            self?.end()
        }
        conn.drainPendingAppEvents()
    }

    private func receiveData(streamID id: UInt64, data: Data) {
        guard !ended else { return }
        if streamID == nil { streamID = id }
        guard streamID == id else { return }
        received.append(contentsOf: data)
        if received.count > SignInRequest.maxEncodedBytes {
            end()
        }
    }

    private func receiveFinished(streamID id: UInt64, wasReset: Bool) {
        guard !ended else { return }
        if streamID == nil { streamID = id }
        guard streamID == id else { return }
        guard !wasReset, received.count <= SignInRequest.maxEncodedBytes else { return end() }
        let request = SignInRequest.parse(received)
        received = [] // don't keep the password around
        guard let request, let handle else { return end() }
        self.handle = nil
        handle(request) { [self] response in
            queue.async { [self] in send(response) }
        }
    }

    private func send(_ response: SignInResponse) {
        guard !ended, let streamID else { return }
        conn.writeStream(streamID, data: Data(response.encoded()))
        conn.finishStream(streamID)
        conn.flush()
        // Give the answer time to reach the viewer before closing.
        queue.asyncAfter(deadline: .now() + 1) { [self] in end() }
    }

    func end() {
        guard !ended else { return }
        ended = true
        handle = nil
        conn.closeAndFlush(app: true, error: 0)
        conn.invalidate()
        onEnd()
    }
}

// MARK: - Host server

/// Host-side QUIC listener (`port` for `glassact-2`, legacy `glassact` control,
/// and `glassact-signin`; `port + 1` for legacy `glassact` datagram tunnels).
/// With `port == 0`, both are ephemeral — read `port` / `datagramPort` once
/// `onReady` fires.
///
/// One server, many ingresses (§6.10): beside the listener it demuxes
/// attached packet paths (`attach(path:admission:)`), and one session
/// (`current`) is arbitrated across all of them. Each connection is admitted
/// under its ingress's policy (§13): a path's `PacketAdmission`, and on the
/// listener `LocalScope` (a public source address is remote).
public final class QUICServer: @unchecked Sendable {
    public typealias SignInHandler = @Sendable (
        _ request: SignInRequest, _ peer: QUICTransport.PeerCertificate, _ address: String,
        _ reply: @escaping @Sendable (SignInResponse) -> Void) -> Void

    public var onTransport: (QUICTransport) -> Void = { _ in }
    public var onReady: () -> Void = {}
    public var onFailed: (String) -> Void = { _ in }

    public var port: UInt16? {
        let p = boundControlPort.load(ordering: .relaxed)
        return p == 0 ? nil : UInt16(p)
    }
    public var datagramPort: UInt16? {
        let p = boundDatagramPort.load(ordering: .relaxed)
        return p == 0 ? nil : UInt16(p)
    }

    /// Where a connection's packets arrive: the listener, or one attached path.
    enum Ingress: Equatable {
        case listener
        case path(ObjectIdentifier)
    }

    /// Which peer or attached path owns a classifying handshake slot, so one
    /// unauthenticated sender cannot consume all `maxClassifying` slots.
    enum ClassifySource: Hashable {
        /// Port-stripped normalized host string on the UDP listener.
        case listenerHost(String)
        /// One attached `PacketTransport` (AWDL, USB, or ICE).
        case path(ObjectIdentifier)
    }

    private final class ConnEntry: @unchecked Sendable {
        let conn: RustQUICConnection
        let cids: [Data]
        let ingress: Ingress
        let admission: PacketAdmission
        let classifySource: ClassifySource
        init(conn: RustQUICConnection, cids: [Data], ingress: Ingress = .listener, admission: PacketAdmission = .local,
             classifySource: ClassifySource = .listenerHost("")) {
            self.conn = conn
            self.cids = cids
            self.ingress = ingress
            self.admission = admission
            self.classifySource = classifySource
        }
    }

    /// An attached path and whether a session was adopted on it. `queue` only.
    private final class PathSlot {
        let path: any PacketTransport
        let admission: PacketAdmission
        var adopted = false
        init(path: any PacketTransport, admission: PacketAdmission) {
            self.path = path
            self.admission = admission
        }
    }

    private let requestedPort: UInt16
    private let identity: SecIdentity
    private let queue: DispatchQueue
    private let authorize: (@Sendable (QUICTransport.PeerCertificate) -> Bool)?
    private let authorizeRemote: (@Sendable (QUICTransport.PeerCertificate) -> Bool)?
    private let authorizeLocalPath: (@Sendable (QUICTransport.PeerCertificate, PacketPathInfo) -> Bool)?
    private let signIn: SignInHandler?

    private let boundControlPort = Atomic<Int>(0)
    private let boundDatagramPort = Atomic<Int>(0)
    private var controlSocket: UDPSocket?
    private var datagramSocket: UDPSocket?
    private var started = false
    private var failed = false

    private var controlConnsByCID: [Data: ConnEntry] = [:]
    private var datagramConnsByCID: [Data: ConnEntry] = [:]
    private var fastControlCID: UInt64 = 0
    private var fastControlConn: RustQUICConnection?
    private var fastDatagramCID: UInt64 = 0
    private var fastDatagramConn: RustQUICConnection?
    private var pendingControlBatch: RustQUICConnection?
    private var pendingDatagramBatch: RustQUICConnection?
    private var pendingPathBatch: RustQUICConnection?
    private var classifying: [ObjectIdentifier: ConnEntry] = [:]
    private var signIns: [ObjectIdentifier: SignInExchange] = [:]
    private var current: QUICTransport?
    private var pendingDatagram: ConnEntry?
    private var paths: [ObjectIdentifier: PathSlot] = [:]
    /// Packets dropped for carrying a connection ID from another ingress.
    private var crossIngressDrops = 0

    static let maxClassifying = 16
    /// Per-source cap on the UDP listener (by port-stripped IP), so one peer
    /// rotating UDP ports cannot starve other viewers.
    static let maxClassifyingPerSource = 4
    /// Per-attached-path cap (AWDL, USB, or ICE).
    static let maxClassifyingPerPath = 2
    /// Combined cap across all attached paths, reserving the remaining slots
    /// for the UDP listener (LAN / Tailscale).
    static let maxClassifyingAttached = 8
    static let maxSignIns = 4
    /// Attached paths at once (§6.10).
    static let maxPaths = 4
    static let classifyTimeoutS = 10.0
    static let signInTimeoutS = 15.0

    /// Whether a new handshake from `incoming` fits within `maxClassifying` and
    /// its per-source / attached-path shares.
    static func canAcceptClassifying(existing: [ClassifySource], incoming: ClassifySource) -> Bool {
        guard existing.count < maxClassifying else { return false }
        var sameSource = 0
        var attachedTotal = 0
        for source in existing {
            if source == incoming { sameSource += 1 }
            if case .path = source { attachedTotal += 1 }
        }
        switch incoming {
        case .listenerHost:
            return sameSource < maxClassifyingPerSource
        case .path:
            return sameSource < maxClassifyingPerPath && attachedTotal < maxClassifyingAttached
        }
    }

    /// `authorizePeer` (or `authorizeViewer`) admits viewers under the local
    /// policy; nil admits any. `authorizeRemotePeer` admits viewers on remote
    /// ingresses (§13: an attached `.remotePinnedOnly` path, or a public
    /// source address on the listener): it must answer at once, from approved
    /// keys only, and **nil refuses every remote connection**.
    /// `authorizeLocalPathPeer` (darko-display, §13), when set with a local
    /// policy, is asked instead of it for a connection on an attached `.local`
    /// path, with the path's `pathInfo` (a nearby link: peer-to-peer Wi-Fi, USB),
    /// where a viewer can't reach the sign-in exchange the listener offers.
    public init(
        port: UInt16, identity: SecIdentity,
        queue: DispatchQueue = DispatchQueue(label: "glassact.quic.server", qos: .userInteractive),
        authorizeViewer: (@Sendable (String) -> Bool)? = nil,
        authorizePeer: (@Sendable (QUICTransport.PeerCertificate) -> Bool)? = nil,
        authorizeRemotePeer: (@Sendable (QUICTransport.PeerCertificate) -> Bool)? = nil,
        authorizeLocalPathPeer: (@Sendable (QUICTransport.PeerCertificate, PacketPathInfo) -> Bool)? = nil,
        signIn: SignInHandler? = nil
    ) throws {
        guard port < UInt16.max else { throw QUICError.invalidPort }
        guard !QUICCryptoContext.certificateDER(of: identity).isEmpty else {
            throw QUICError.identityImportFailed
        }
        let authorize: (@Sendable (QUICTransport.PeerCertificate) -> Bool)? =
            authorizePeer ?? authorizeViewer.map { check in { @Sendable peer in check(peer.fingerprint) } }
        self.requestedPort = port
        self.identity = identity
        self.queue = queue
        self.authorize = authorize
        self.authorizeRemote = authorizeRemotePeer
        self.authorizeLocalPath = authorize == nil ? nil : authorizeLocalPathPeer
        self.signIn = authorize == nil ? nil : signIn
    }

    public func start() {
        queue.async { [self] in
            guard !started, !failed else { return }
            started = true
            do {
                let ctl = try UDPSocket.listen(port: requestedPort, queue: queue)
                let dgPort: UInt16 = requestedPort == 0 ? 0 : requestedPort + 1
                let dg: UDPSocket
                do {
                    dg = try UDPSocket.listen(port: dgPort, queue: queue)
                } catch {
                    ctl.cancel()
                    throw error
                }
                controlSocket = ctl
                datagramSocket = dg
                boundControlPort.store(Int(ctl.boundPort), ordering: .relaxed)
                boundDatagramPort.store(Int(dg.boundPort), ordering: .relaxed)

                ctl.onServerPacket = { [weak self] ptr, count, from, fromLen, nowUS in
                    self?.handlePacket(ptr, count: count, from: from, fromLen: fromLen, nowUS: nowUS, isDatagramPort: false)
                }
                ctl.onDrainComplete = { [weak self] nowUS in
                    guard let self, let conn = self.pendingControlBatch else { return }
                    self.pendingControlBatch = nil
                    conn.finishReceiveBatch(nowUS: nowUS)
                }
                dg.onServerPacket = { [weak self] ptr, count, from, fromLen, nowUS in
                    self?.handlePacket(ptr, count: count, from: from, fromLen: fromLen, nowUS: nowUS, isDatagramPort: true)
                }
                dg.onDrainComplete = { [weak self] nowUS in
                    guard let self, let conn = self.pendingDatagramBatch else { return }
                    self.pendingDatagramBatch = nil
                    conn.finishReceiveBatch(nowUS: nowUS)
                }
                ctl.start()
                dg.start()
                onReady()
            } catch {
                failed = true
                onFailed("listener failed: \(error)")
            }
        }
    }

    /// Ends the current session (and a legacy datagram tunnel waiting for
    /// its pair), whichever it is by the time this runs on the server's queue.
    /// An owner ending one session it knows uses `resetSession(matching:)`.
    public func resetSession() {
        queue.async { [self] in resetCurrentSession() }
    }

    /// darko-display (DESIGN §6.10): `resetSession()` fenced to `transport`'s
    /// session. The owner tears a session down on its own queue (main), which
    /// can run after a same-key takeover already adopted its successor here,
    /// handshake done: an unfenced reset would cancel that successor. This
    /// resets only while `transport` is still `current`; otherwise it cancels
    /// `transport` alone (a no-op once it ended), and the successor carries on.
    public func resetSession(matching transport: QUICTransport) {
        queue.async { [self] in
            guard current === transport else {
                transport.cancel()
                return
            }
            resetCurrentSession()
        }
    }

    /// `queue` only.
    private func resetCurrentSession() {
        current?.cancel()
        current = nil
        if let pending = pendingDatagram {
            pendingDatagram = nil
            removeDatagramEntry(pending)
            pending.conn.closeAndFlush(app: true, error: 0)
            pending.conn.invalidate()
        }
    }

    public func cancel() {
        queue.async { [self] in
            failed = true
            controlSocket?.cancel()
            controlSocket = nil
            datagramSocket?.cancel()
            datagramSocket = nil
            boundControlPort.store(0, ordering: .relaxed)
            boundDatagramPort.store(0, ordering: .relaxed)

            signIns.values.forEach { $0.end() }
            signIns.removeAll()
            for entry in classifying.values {
                entry.conn.invalidate()
            }
            classifying.removeAll()
            current?.cancel()
            current = nil
            if let pending = pendingDatagram {
                pendingDatagram = nil
                pending.conn.invalidate()
            }
            for slot in paths.values { slot.path.cancel() }
            paths.removeAll()
            controlConnsByCID.removeAll()
            datagramConnsByCID.removeAll()
            fastControlConn = nil
            fastControlCID = 0
            fastDatagramConn = nil
            fastDatagramCID = 0
            pendingControlBatch = nil
            pendingDatagramBatch = nil
            pendingPathBatch = nil
        }
    }

    // MARK: - Attached packet paths (§6.10)

    /// Host: demux `path`'s packets like the listener's (§6.10); connections
    /// on it are admitted under `admission` (an ICE path: `.remotePinnedOnly`;
    /// a peer-to-peer or USB link: `.local`). Any thread. The server owns the
    /// path from here: it sets its callbacks and starts it on the server's
    /// queue, hands it to the session it carries (which cancels it at
    /// teardown), and cancels it when no session came of it within
    /// `classifyTimeoutS`, when it fails first, past `maxPaths`, or with the
    /// server. Its steady-state packets go straight to the session's
    /// connection (no connection-ID lookup).
    public func attach(path: any PacketTransport, admission: PacketAdmission) {
        queue.async { [self] in
            let pid = ObjectIdentifier(path)
            guard paths[pid] == nil else { return }
            guard !failed, paths.count < Self.maxPaths else {
                quicDebug("server: path \(path.peerDescription) refused (\(paths.count) attached)")
                path.cancel()
                return
            }
            paths[pid] = PathSlot(path: path, admission: admission)
            path.onPacket = { [weak self] ptr, count, nowUS in
                self?.handlePathPacket(ptr, count: count, nowUS: nowUS, pid: pid)
            }
            path.onDrainComplete = { [weak self] nowUS in
                guard let self, let conn = self.pendingPathBatch else { return }
                self.pendingPathBatch = nil
                conn.finishReceiveBatch(nowUS: nowUS)
            }
            path.onPathChange = nil
            path.onFailure = { [weak self] reason in
                guard let self, let slot = self.paths[pid], !slot.adopted else { return }
                quicDebug("server: path \(slot.path.peerDescription) failed before a session: \(reason)")
                self.dropPath(pid)
            }
            path.start(on: queue)
            queue.asyncAfter(deadline: .now() + Self.classifyTimeoutS) { [weak self] in
                guard let self, let slot = self.paths[pid], !slot.adopted else { return }
                quicDebug("server: path \(slot.path.peerDescription) carried no session")
                self.dropPath(pid)
            }
        }
    }

    /// `queue`: a path's packet before its session was adopted (after, the
    /// path delivers to the connection directly).
    private func handlePathPacket(_ ptr: UnsafeMutablePointer<UInt8>, count: Int, nowUS: UInt64, pid: ObjectIdentifier) {
        guard !failed, let slot = paths[pid],
              let (dcid, isInitial) = RustQUICConnection.peekDCID(ptr, count: count) else { return }
        if let entry = controlConnsByCID[dcid] {
            guard entry.ingress == .path(pid) else {
                crossIngressDrops += 1
                return
            }
            if let prev = pendingPathBatch, prev !== entry.conn {
                pendingPathBatch = nil
                prev.finishReceiveBatch(nowUS: nowUS)
            }
            pendingPathBatch = entry.conn
            _ = entry.conn.receiveOnly(ptr, count: count, nowUS: nowUS)
            return
        }
        guard isInitial, count >= 1200, dcid.count >= 8, !slot.adopted else { return }
        acceptNewControlConnection(
            initialPacket: ptr, count: count, clientDCID: dcid,
            egress: .path(slot.path), ingress: .path(pid), admission: slot.admission,
            classifySource: .path(pid),
            maxPacket: slot.path.maxPacket, nowUS: nowUS
        )
    }

    /// `queue`: forget an attached path that carries no session, ending any
    /// handshake on it, and cancel it.
    private func dropPath(_ pid: ObjectIdentifier) {
        guard let slot = paths.removeValue(forKey: pid) else { return }
        for (id, entry) in classifying where entry.ingress == .path(pid) {
            classifying[id] = nil
            removeControlEntry(entry)
            entry.conn.closeAndFlush(app: true, error: 0)
            entry.conn.invalidate()
        }
        slot.path.cancel()
    }

    // MARK: - Tests

    /// Tests: the listener session's connection ID, and where its packets go.
    func testCurrentPeer() -> (cid: Data, host: String, port: UInt16)? {
        queue.sync {
            fastControlConn.map { ($0.localCID, $0.peerAddress.hostString, $0.peerAddress.port) }
        }
    }

    /// Tests: packets dropped for carrying another ingress's connection ID.
    func testCrossIngressDrops() -> Int { queue.sync { crossIngressDrops } }

    /// Tests: paths attached and not yet forgotten.
    func testAttachedPaths() -> Int { queue.sync { paths.count } }

    // MARK: - Packet demux & handshake classification

    private func handlePacket(
        _ ptr: UnsafeMutablePointer<UInt8>, count: Int,
        from: UnsafePointer<sockaddr_storage>, fromLen: socklen_t,
        nowUS: UInt64, isDatagramPort: Bool
    ) {
        guard !failed else { return }

        // Steady-state fast path: 1-RTT short header (`0x40` set, `0x80` clear) with our
        // 8-byte local CID at offset 1. Zero allocation, zero FFI peek, zero dictionary lookup.
        // (Only a listener session takes it: a path session's CID never matches here.)
        // The source address moves only as `receiveOnly(…from:)` authenticates it (§13).
        if count >= 9 && (ptr[0] & 0xC0) == 0x40 {
            let cid64 = UnsafeRawPointer(ptr).loadUnaligned(fromByteOffset: 1, as: UInt64.self)
            if !isDatagramPort {
                if let fast = fastControlConn, cid64 == fastControlCID {
                    if let prev = pendingControlBatch, prev !== fast {
                        pendingControlBatch = nil
                        prev.finishReceiveBatch(nowUS: nowUS)
                    }
                    pendingControlBatch = fast
                    _ = fast.receiveOnly(ptr, count: count, nowUS: nowUS, from: from, fromLen: fromLen)
                    return
                }
            } else if let fast = fastDatagramConn, cid64 == fastDatagramCID {
                if let prev = pendingDatagramBatch, prev !== fast {
                    pendingDatagramBatch = nil
                    prev.finishReceiveBatch(nowUS: nowUS)
                }
                pendingDatagramBatch = fast
                _ = fast.receiveOnly(ptr, count: count, nowUS: nowUS, from: from, fromLen: fromLen)
                return
            }
        }

        guard let (dcid, isInitial) = RustQUICConnection.peekDCID(ptr, count: count) else { return }

        if isDatagramPort {
            if let entry = datagramConnsByCID[dcid] {
                if let prev = pendingDatagramBatch, prev !== entry.conn {
                    pendingDatagramBatch = nil
                    prev.finishReceiveBatch(nowUS: nowUS)
                }
                pendingDatagramBatch = entry.conn
                _ = entry.conn.receiveOnly(ptr, count: count, nowUS: nowUS, from: from, fromLen: fromLen)
                return
            }
            guard isInitial, count >= 1200, dcid.count >= 8 else { return }
            let address = UDPAddress(storage: from.pointee, length: fromLen)
            // The legacy two-tunnel ALPN is local only (§13): a public source never gets one.
            guard LocalScope.contains(address, arrivalInterface: datagramSocket?.arrivalInterface ?? 0) else { return }
            acceptNewDatagramConnection(
                initialPacket: ptr, count: count, clientDCID: dcid,
                from: address, nowUS: nowUS
            )
        } else {
            if let entry = controlConnsByCID[dcid] {
                // Cross-ingress guard: a path session's packets arrive on its path only.
                guard entry.ingress == .listener else {
                    crossIngressDrops += 1
                    return
                }
                if let prev = pendingControlBatch, prev !== entry.conn {
                    pendingControlBatch = nil
                    prev.finishReceiveBatch(nowUS: nowUS)
                }
                pendingControlBatch = entry.conn
                _ = entry.conn.receiveOnly(ptr, count: count, nowUS: nowUS, from: from, fromLen: fromLen)
                return
            }
            guard isInitial, count >= 1200, dcid.count >= 8, let socket = controlSocket else { return }
            let address = UDPAddress(storage: from.pointee, length: fromLen)
            acceptNewControlConnection(
                initialPacket: ptr, count: count, clientDCID: dcid,
                egress: .listener(socket, address), ingress: .listener,
                admission: LocalScope.contains(address, arrivalInterface: socket.arrivalInterface) ? .local : .remotePinnedOnly,
                classifySource: .listenerHost(address.hostString),
                maxPacket: RustQUICConnection.defaultMaxPacket, nowUS: nowUS
            )
        }
    }

    private func acceptNewControlConnection(
        initialPacket: UnsafeMutablePointer<UInt8>, count: Int, clientDCID: Data,
        egress: RustQUICConnection.Egress, ingress: Ingress, admission: PacketAdmission,
        classifySource: ClassifySource,
        maxPacket: Int, nowUS: UInt64
    ) {
        guard Self.canAcceptClassifying(existing: classifying.values.map(\.classifySource),
                                        incoming: classifySource) else { return }
        let alpns: [String]
        let requireClientAuth: Bool
        let verifyPeer: (_ keyIDHex: String, _ commonName: String, _ alpn: String) -> Bool
        switch admission {
        case .remotePinnedOnly:
            // §13: approved keys only, on the one-connection ALPN only — no
            // sign-in exchange, no legacy two-tunnel ALPN, no approval prompt
            // (the local `authorize` is never asked). nil refuses everyone.
            let authorizeRemote = self.authorizeRemote
            alpns = [QUICTransport.oneConnALPN]
            requireClientAuth = true
            verifyPeer = { keyID, commonName, alpn in
                guard alpn == QUICTransport.oneConnALPN, let authorizeRemote else { return false }
                return authorizeRemote(QUICTransport.PeerCertificate(fingerprint: keyID, commonName: commonName))
            }
        case .local:
            let acceptsSignIn = signIn != nil
            // An attached nearby link asks its own policy, told which link it is.
            let authorize: (@Sendable (QUICTransport.PeerCertificate) -> Bool)?
            if case let .path(pid) = ingress, let authorizeLocalPath, let info = paths[pid]?.path.pathInfo {
                authorize = { @Sendable peer in authorizeLocalPath(peer, info) }
            } else {
                authorize = self.authorize
            }
            // A path has no `port + 1`, so no legacy two-tunnel session.
            let legacy = ingress == .listener ? [QUICTransport.alpn] : []
            alpns = [QUICTransport.oneConnALPN] + legacy + (acceptsSignIn ? [QUICTransport.signInALPN] : [])
            requireClientAuth = authorize != nil
            verifyPeer = { keyID, commonName, alpn in
                guard let authorize else { return true }
                if acceptsSignIn && alpn == QUICTransport.signInALPN {
                    return true
                }
                return authorize(QUICTransport.PeerCertificate(fingerprint: keyID, commonName: commonName))
            }
        }

        guard let conn = RustQUICConnection.makeServer(
            alpns: alpns,
            identity: identity,
            requireClientAuth: requireClientAuth,
            maxPacket: maxPacket,
            egress: egress,
            queue: queue,
            verifyPeer: verifyPeer
        ) else { return }

        let entry = ConnEntry(conn: conn, cids: [conn.localCID, clientDCID], ingress: ingress, admission: admission,
                              classifySource: classifySource)
        let id = ObjectIdentifier(conn)
        for cid in entry.cids { controlConnsByCID[cid] = entry }
        classifying[id] = entry

        conn.onEstablished = { [weak self] in
            guard let self, let readyEntry = self.classifying.removeValue(forKey: id) else { return }
            let alpn = conn.negotiatedALPN
            quicDebug("server: control connection established, alpn=\(alpn ?? "none")")
            switch alpn {
            case QUICTransport.oneConnALPN?:
                self.adoptSession(readyEntry, oneConnection: true)
            case QUICTransport.alpn? where admission == .local && ingress == .listener:
                self.adoptSession(readyEntry, oneConnection: false)
            case QUICTransport.signInALPN? where self.signIn != nil && admission == .local:
                self.answerSignIn(readyEntry)
            default:
                self.removeControlEntry(readyEntry)
                conn.closeAndFlush(app: true, error: 0)
                conn.invalidate()
            }
        }
        conn.onClosed = { [weak self] _, _ in
            guard let self else { return }
            if let stale = self.classifying.removeValue(forKey: id) {
                self.removeControlEntry(stale)
                stale.conn.invalidate()
            }
        }

        let accepted = conn.receive(initialPacket, count: count, nowUS: nowUS)
        if !accepted {
            if let stale = classifying.removeValue(forKey: id) {
                removeControlEntry(stale)
                stale.conn.invalidate()
            }
            return
        }

        queue.asyncAfter(deadline: .now() + Self.classifyTimeoutS) { [weak self] in
            guard let self, let stale = self.classifying.removeValue(forKey: id) else { return }
            self.removeControlEntry(stale)
            stale.conn.closeAndFlush(app: true, error: 0)
            stale.conn.invalidate()
        }
    }

    private func acceptNewDatagramConnection(
        initialPacket: UnsafeMutablePointer<UInt8>, count: Int,
        clientDCID: Data, from: UDPAddress, nowUS: UInt64
    ) {
        let classifySource = ClassifySource.listenerHost(from.hostString)
        guard Self.canAcceptClassifying(existing: classifying.values.map(\.classifySource),
                                        incoming: classifySource),
              let socket = datagramSocket else { return }
        let authorize = self.authorize

        guard let conn = RustQUICConnection.makeServer(
            alpns: [QUICTransport.alpn],
            identity: identity,
            requireClientAuth: authorize != nil,
            egress: .listener(socket, from),
            queue: queue,
            verifyPeer: { keyID, commonName, _ in
                guard let authorize else { return true }
                return authorize(QUICTransport.PeerCertificate(fingerprint: keyID, commonName: commonName))
            }
        ) else { return }

        let entry = ConnEntry(conn: conn, cids: [conn.localCID, clientDCID], classifySource: classifySource)
        let id = ObjectIdentifier(conn)
        for cid in entry.cids { datagramConnsByCID[cid] = entry }
        classifying[id] = entry

        conn.onEstablished = { [weak self] in
            guard let self, let readyEntry = self.classifying.removeValue(forKey: id) else { return }
            self.acceptEstablishedDatagram(readyEntry)
        }
        conn.onClosed = { [weak self] _, _ in
            guard let self else { return }
            if let stale = self.classifying.removeValue(forKey: id) {
                self.removeDatagramEntry(stale)
                stale.conn.invalidate()
            }
        }

        let accepted = conn.receive(initialPacket, count: count, nowUS: nowUS)
        if !accepted {
            if let stale = classifying.removeValue(forKey: id) {
                removeDatagramEntry(stale)
                stale.conn.invalidate()
            }
            return
        }

        queue.asyncAfter(deadline: .now() + Self.classifyTimeoutS) { [weak self] in
            guard let self, let stale = self.classifying.removeValue(forKey: id) else { return }
            self.removeDatagramEntry(stale)
            stale.conn.closeAndFlush(app: true, error: 0)
            stale.conn.invalidate()
        }
    }

    // MARK: - Session adoption & legacy pairing

    private static func sameHost(_ a: String, _ b: String) -> Bool {
        if a.isEmpty || b.isEmpty { return true }
        return a == b
    }

    private static func pairs(_ entry: ConnEntry, with transport: QUICTransport) -> Bool {
        if sameHost(entry.conn.peerAddress.hostString, transport.remoteHostString) {
            return true
        }
        if let key = transport.pairingKey, let peerKey = entry.conn.peerCertificate?.fingerprint {
            return key == peerKey
        }
        return false
    }

    /// The attached path an entry arrived on (nil: the listener).
    private func pathSlot(of entry: ConnEntry) -> PathSlot? {
        guard case let .path(pid) = entry.ingress else { return nil }
        return paths[pid]
    }

    /// Where an entry's peer is, for logs, sign-in throttling and pairing.
    private func remoteHost(of entry: ConnEntry) -> String {
        pathSlot(of: entry)?.path.peerDescription ?? entry.conn.peerAddress.hostString
    }

    private func adoptSession(_ entry: ConnEntry, oneConnection: Bool) {
        let slot = pathSlot(of: entry)
        if case .path = entry.ingress, slot == nil { // its path was dropped meanwhile
            removeControlEntry(entry)
            entry.conn.closeAndFlush(app: true, error: 0)
            entry.conn.invalidate()
            return
        }
        let remoteHost = remoteHost(of: entry)
        var handoff: (RustQUICConnection, @Sendable () -> Void)?
        if let current, !current.isFinished {
            // darko-display (DESIGN §6.10, §13): the same viewer key redialing on one connection
            // (a cable pulled or plugged, Wi-Fi ↔ cellular) replaces its own established session
            // now, instead of being refused until the dead path's idle timeout. The key is the
            // client certificate this handshake just proved; legacy two-tunnel sessions, sign-in
            // and viewers without one (`pairingKey == nil`) never take over.
            let sameViewer = oneConnection && current.oneConnection && current.pairingKey != nil
                && current.pairingKey == entry.conn.peerCertificate?.fingerprint
            guard !current.isEstablished || sameViewer else {
                removeControlEntry(entry)
                entry.conn.closeAndFlush(app: true, error: 0)
                entry.conn.invalidate()
                return
            }
            quicDebug(current.isEstablished ? "server: the same viewer redialed; its new connection replaces the session"
                                            : "server: newer dial supersedes a session still establishing")
            if !oneConnection, Self.sameHost(current.remoteHostString, remoteHost) {
                handoff = current.takeDatagramForHandoff()
            }
            current.supersede() // quiet before `onTransport` hands over its successor
        }

        let transport = QUICTransport(role: .host, queue: queue)
        transport.remoteHostString = remoteHost
        transport.pairingKey = entry.conn.peerCertificate?.fingerprint
        var pathInfo = slot?.path.pathInfo ?? .directUDP
        if entry.admission == .remotePinnedOnly { pathInfo.isRemotePath = true }
        if let slot {
            // Zero-alloc steady state: the path delivers to the connection
            // directly, as a viewer's does — no CID lookup, no `Data`.
            slot.adopted = true
            let conn = entry.conn
            slot.path.onPacket = { [weak conn] ptr, count, nowUS in
                conn?.receiveOnly(ptr, count: count, nowUS: nowUS)
            }
            slot.path.onDrainComplete = { [weak conn] nowUS in
                conn?.finishReceiveBatch(nowUS: nowUS)
            }
            if pendingPathBatch === conn { pendingPathBatch = nil }
        } else {
            fastControlCID = entry.conn.localCID64
            fastControlConn = entry.conn
        }
        transport.attachControl(entry.conn, oneConnection: oneConnection, pathInfo: pathInfo,
                                path: slot?.path) { [weak self] in
            self?.removeControlEntry(entry)
            // The transport cancels the path at teardown.
            if case let .path(pid) = entry.ingress { self?.paths[pid] = nil }
        }

        if !oneConnection {
            if let pending = pendingDatagram, Self.pairs(pending, with: transport) {
                pendingDatagram = nil
                if let (oldConn, oldCleanup) = handoff {
                    oldConn.closeAndFlush(app: true, error: 0)
                    oldConn.invalidate()
                    oldCleanup()
                }
                fastDatagramCID = pending.conn.localCID64
                fastDatagramConn = pending.conn
                transport.attachDatagram(pending.conn) { [weak self] in
                    self?.removeDatagramEntry(pending)
                }
            } else if let (hConn, hCleanup) = handoff {
                fastDatagramCID = hConn.localCID64
                fastDatagramConn = hConn
                transport.attachDatagram(hConn, cleanup: hCleanup)
            }
        }

        transport.onTeardown = { [weak self] finished in
            if self?.current === finished { self?.current = nil }
        }
        current = transport
        onTransport(transport)
    }

    private func acceptEstablishedDatagram(_ entry: ConnEntry) {
        if let current, !current.isFinished, !current.isEstablished, !current.oneConnection,
           Self.pairs(entry, with: current) {
            quicDebug("server: legacy datagram tunnel paired")
            fastDatagramCID = entry.conn.localCID64
            fastDatagramConn = entry.conn
            current.attachDatagram(entry.conn) { [weak self] in
                self?.removeDatagramEntry(entry)
            }
            return
        }
        if let old = pendingDatagram {
            removeDatagramEntry(old)
            old.conn.closeAndFlush(app: true, error: 0)
            old.conn.invalidate()
        }
        pendingDatagram = entry
        entry.conn.onClosed = { [weak self] _, _ in
            guard let self, self.pendingDatagram === entry else { return }
            self.pendingDatagram = nil
            self.removeDatagramEntry(entry)
            entry.conn.invalidate()
        }
    }

    private func answerSignIn(_ entry: ConnEntry) {
        guard let signIn, signIns.count < Self.maxSignIns,
              let peer = entry.conn.peerCertificate
        else {
            removeControlEntry(entry)
            entry.conn.closeAndFlush(app: true, error: 0)
            entry.conn.invalidate()
            return
        }
        let id = ObjectIdentifier(entry.conn)
        let address = remoteHost(of: entry)
        let exchange = SignInExchange(conn: entry.conn, queue: queue, handle: { request, reply in
            signIn(request, peer, address, reply)
        }, onEnd: { [weak self] in
            self?.signIns[id] = nil
            self?.removeControlEntry(entry)
        })
        signIns[id] = exchange
        exchange.start()
        queue.asyncAfter(deadline: .now() + Self.signInTimeoutS) { [weak exchange] in
            exchange?.end()
        }
    }

    private func removeControlEntry(_ entry: ConnEntry) {
        if fastControlConn === entry.conn {
            fastControlConn = nil
            fastControlCID = 0
        }
        if pendingControlBatch === entry.conn {
            pendingControlBatch = nil
        }
        if pendingPathBatch === entry.conn {
            pendingPathBatch = nil
        }
        for cid in entry.cids where controlConnsByCID[cid] === entry {
            controlConnsByCID[cid] = nil
        }
    }

    private func removeDatagramEntry(_ entry: ConnEntry) {
        if fastDatagramConn === entry.conn {
            fastDatagramConn = nil
            fastDatagramCID = 0
        }
        if pendingDatagramBatch === entry.conn {
            pendingDatagramBatch = nil
        }
        for cid in entry.cids where datagramConnsByCID[cid] === entry {
            datagramConnsByCID[cid] = nil
        }
    }
}

/// The QUIC stack's view of the path (`gq_path_stats`): its pacer, its
/// congestion window and its loss count. Bytes and bytes per second; the
/// counts are cumulative over the connection.
public struct QUICPathStats: Sendable, Equatable {
    /// What 1-RTT packets are paced at now (0: pacing off).
    public var pacingRate: Int
    /// The most the pacer lets out at once.
    public var pacingBurst: Int
    /// Sends the pacer held back.
    public var pacedPolls: Int
    /// The congestion controller's bandwidth estimate (0 before one).
    public var bandwidth: Int
    public var cwnd: Int
    public var bytesInFlight: Int
    public var lostPackets: Int
    public var packetsSent: Int
    /// Sends the UDP socket refused (cumulative over the socket; a listener
    /// shared by connections counts them all). Zero on a path with no count.
    public var sendErrors = UDPSendErrors()
    /// The largest packet the connection sends now, and its path MTU probe: 0 not probed, 1 probing,
    /// 2 validated, 3 failed.
    public var maxPacket = 0
    public var mtuState = 0
}
