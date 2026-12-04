public import Foundation

// darko-display fork (DESIGN §6.10): the packet path beneath glassact-quic.
// The direct UDP socket is the default path; an ICE agent (M2) or a
// Network.framework peer-to-peer / USB link (M3) supplies another, and QUIC
// runs over it unchanged.

/// What a packet path is (DESIGN §6.10).
public struct PacketPathInfo: Sendable, Equatable {
    public enum Kind: UInt8, Sendable {
        /// A direct UDP socket (LAN, Tailscale, a port forward).
        case udp
        /// An ICE agent's selected pair (host, server-reflexive or relayed).
        case ice
        /// A Network.framework peer-to-peer link (AWDL).
        case peerToPeer
        /// A USB wired link (CDC NCM IPv6 link-local).
        case usb
    }

    public enum Route: UInt8, Sendable {
        /// Packets go straight to the peer (ICE host, srflx or prflx pairs included).
        case direct
        /// Packets go through a relay (TURN).
        case relayed
    }

    /// How a relayed path reaches its relay.
    public enum RelayProtocol: UInt8, Sendable { case none, udp, tcp, tls, dtls }

    public var kind: Kind
    public var route: Route
    public var relayProtocol: RelayProtocol
    /// The peer arrived through internet signaling or from a public source
    /// address: the Host admits it under its remote policy (approved keys
    /// only; never a prompt, never sign-in; §13).
    public var isRemotePath: Bool

    public init(kind: Kind, route: Route = .direct, relayProtocol: RelayProtocol = .none, isRemotePath: Bool) {
        self.kind = kind
        self.route = route
        self.relayProtocol = relayProtocol
        self.isRemotePath = isRemotePath
    }

    /// The listener's and a dialed socket's path: direct UDP, local.
    public static let directUDP = PacketPathInfo(kind: .udp, isRemotePath: false)
}

/// One connected datagram path beneath glassact-quic (DESIGN §6.10): every
/// packet it delivers comes from one peer, and everything sent goes to that
/// peer. Confined to the queue passed to `start(on:)`: every callback fires
/// there and every call after `start` comes from there. Set the callbacks
/// before `start`.
public protocol PacketTransport: AnyObject, Sendable {
    /// The largest UDP payload glassact-quic may emit on this path
    /// (`gq_config_t.max_packet`, at least 1200): 1232 direct, 1200 over ICE/TURN.
    var maxPacket: Int { get }
    /// What the path is now (it can change mid-session: `onPathChange`).
    var pathInfo: PacketPathInfo { get }
    /// The peer, for logs and the Host's `QUICTransport.remoteAddress`.
    var peerDescription: String { get }
    /// One received packet, valid for the call. `nowUS` is `MonotonicClock`
    /// time, read once per batch.
    var onPacket: ((_ bytes: UnsafeMutablePointer<UInt8>, _ count: Int, _ nowUS: UInt64) -> Void)? { get set }
    /// After a batch of `onPacket`s (at least one).
    var onDrainComplete: ((_ nowUS: UInt64) -> Void)? { get set }
    /// The path changed (an ICE pair was re-selected, a relay took over).
    var onPathChange: ((PacketPathInfo) -> Void)? { get set }
    /// The path is gone (ICE failed, the link dropped). Never after `cancel()`.
    var onFailure: ((_ reason: String) -> Void)? { get set }
    /// Starts delivering packets on `queue`.
    func start(on queue: DispatchQueue)
    /// Sends one packet to the peer. Never blocks: a full path drops it
    /// (QUIC's loss recovery repairs what matters).
    func send(_ bytes: UnsafePointer<UInt8>, count: Int)
    /// Stops the path and releases its callbacks. Idempotent; nothing fires after it.
    func cancel()
}

/// How the Host admits connections arriving on a path (DESIGN §6.10, §13).
public enum PacketAdmission: Sendable {
    /// Under the Host's own policy: approved keys, the approval prompt, sign-in.
    case local
    /// Approved non-agent keys only, checked by `QUICServer`'s
    /// `authorizeRemotePeer` (nil refuses all): the one-connection ALPN only,
    /// no sign-in, no legacy two-tunnel ALPN, no prompt.
    case remotePinnedOnly
}
