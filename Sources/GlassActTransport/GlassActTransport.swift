public import Foundation

/// Connection lifecycle as reported by a transport.
public enum TransportState: Equatable, Sendable {
    case connecting
    case ready
    case failed
    case cancelled
}

/// §6 — transport abstraction. Control is reliable and ordered (handshake, ACKs,
/// PING/PONG); datagrams are unreliable and carry pixels (INV-5). Conformers:
/// InProcTransport with seeded fault injection (tests, bench) and
/// QUICTransport.
///
/// The *video channel* (§3.7): reliable and ordered like control, but a
/// separate stream so multi-megabyte video frames never head-of-line block
/// ACKs. Host → viewer only. `videoBacklogBytes` reports bytes handed to the
/// transport but not yet accepted by the network — the host engine's
/// newest-wins pacing gate (a growing backlog means the link can't keep up,
/// and the correct response is to skip encoding new video frames, not queue).
public protocol GlassActTransport: AnyObject {
    var maxDatagramSize: Int { get }
    func sendControl(_ data: Data)
    func sendDatagram(_ data: Data)
    func sendVideo(_ data: Data)
    var videoBacklogBytes: Int { get }
    /// A batch's datagrams in order — one handoff instead of one per datagram.
    func sendDatagrams(_ batch: [Data])
    /// Datagram bytes handed over but still waiting in the transport's pacer
    /// — a batch sent now leaves only after these. Readable from any queue.
    var queuedDatagramBytes: Int { get }
    /// True if the transport paces datagrams itself; the host engine then
    /// adapts the rate (`setDatagramPaceRate`) and times batches out against it.
    var pacesDatagrams: Bool { get }
    /// Sets the pace for datagrams sent from now on. Callable from any queue.
    func setDatagramPaceRate(bytesPerSecond: Int)
    /// The transport's own RTT view of the path (QUIC's per-ACK smoothed
    /// RTT and the connection's minimum), or nil if it has none. Smoothed −
    /// minimum is the standing queue in the network — the signal PING (1/s,
    /// EWMA over 8 samples) sees ~8 s late. Readable from any queue.
    var transportRTT: (smoothedUS: UInt64, minUS: UInt64)? { get }
    /// The transport's most recent unsmoothed RTT sample (µs), or nil if
    /// unavailable. Drops back to baseline on the first post-stall ACK
    /// instead of lagging behind the smoothed EWMA. Readable from any queue.
    var transportLatestRTTUS: UInt64? { get }
    /// What the transport's stack meters its own 1-RTT packets at now
    /// (bytes/s; video, control and datagrams alike), or nil if it doesn't
    /// pace them. Datagrams leave no faster than this, whatever
    /// `setDatagramPaceRate` says: the host engine models their departures
    /// at the lower of the two (§4.9). Readable from any queue.
    var stackPacingRate: Int? { get }
    /// When the datagram this transport was handed `index`-th (from 0,
    /// counting every `sendDatagram`, dropped ones included) left it for
    /// the wire: handed to the stack, or released by its pacer. Nil while
    /// it still waits, if it was dropped, if it's too old, or if the
    /// transport doesn't say. The engine's clock. Readable from any queue.
    func datagramHandoffUS(index: UInt64) -> UInt64?
    /// Packets the transport's stack has declared lost on the connection
    /// that carries the datagrams, so far (any packet: datagrams, streams,
    /// control), or nil if it has no loss detection of its own. A datagram
    /// the viewer never confirmed either was lost (the stack finds it so,
    /// within a round trip or two) or is late (a stall), which the stack
    /// doesn't count. Readable from any queue.
    var stackLostPackets: Int? { get }
    /// The stack's congestion window and the bytes it has in flight on the
    /// connection now (bytes), or nil if it keeps none. Readable from any queue.
    var stackWindow: (cwnd: Int, bytesInFlight: Int)? { get }
    /// Host: bytes handed to `sendVideo` (on the current video stream) that the peer's transport
    /// hasn't acknowledged yet — waiting, unsent, or in flight — counted from the first one it
    /// lacks, so bytes past a hole it holds but can't deliver count too. What the peer has
    /// acknowledged it has delivered, in order. Nil: the transport doesn't know (no generation
    /// skip, §4.6). Readable from any queue.
    var videoUnackedBytes: Int? { get }
    /// Host: abandon the video stream now (§3.7, the generation skip of §4.6): reset it, so its
    /// unsent bytes and retransmissions are dropped and the peer discards what it hasn't
    /// delivered, and open a new one on the next `sendVideo`, whose arrival the peer takes as
    /// a reset (its `onVideoReset`). This side's `onVideoReset` doesn't fire. Its backlog and
    /// unacknowledged counts restart from what's handed after. False, with nothing done: not
    /// supported, or the connection's budget of streams for it is spent. The sender's queue.
    func restartVideoStream() -> Bool
}

public extension GlassActTransport {
    func sendDatagrams(_ batch: [Data]) {
        for data in batch { sendDatagram(data) }
    }

    var queuedDatagramBytes: Int { 0 }
    var pacesDatagrams: Bool { false }
    func setDatagramPaceRate(bytesPerSecond: Int) {}
    var transportRTT: (smoothedUS: UInt64, minUS: UInt64)? { nil }
    var transportLatestRTTUS: UInt64? { nil }
    var stackPacingRate: Int? { nil }
    func datagramHandoffUS(index: UInt64) -> UInt64? { nil }
    var stackLostPackets: Int? { nil }
    var stackWindow: (cwnd: Int, bytesInFlight: Int)? { nil }
    var videoUnackedBytes: Int? { nil }
    func restartVideoStream() -> Bool { false }
}

/// When datagrams left a transport for the wire (`datagramHandoffUS`), as
/// runs of consecutive indices sent at one time. Fixed capacity, oldest
/// runs dropped; indices only grow.
public struct DatagramHandoffLog: Sendable {
    private var first: [UInt64]
    private var last: [UInt64]
    private var at: [UInt64]
    private var head = 0, count = 0

    public init(capacity: Int = 32_768) {
        first = [UInt64](repeating: 0, count: capacity)
        last = first
        at = first
    }

    /// Datagrams `first...last` left at `atUS`.
    public mutating func record(first f: UInt64, last l: UInt64, atUS: UInt64) {
        let cap = first.count
        if count > 0 {
            let n = (head + count - 1) % cap
            if at[n] == atUS && last[n] &+ 1 == f {
                last[n] = l
                return
            }
        }
        if count == cap {
            head = (head + 1) % cap
            count -= 1
        }
        let i = (head + count) % cap
        first[i] = f
        last[i] = l
        at[i] = atUS
        count += 1
    }

    public func handoffUS(index: UInt64) -> UInt64? {
        let cap = first.count
        guard count > 0, index >= first[head], index <= last[(head + count - 1) % cap] else { return nil }
        var lo = 0, hi = count - 1
        while lo < hi {
            let mid = (lo + hi + 1) / 2
            if first[(head + mid) % cap] <= index { lo = mid } else { hi = mid - 1 }
        }
        let i = (head + lo) % cap
        return index <= last[i] ? at[i] : nil
    }
}

/// Sender-side datagram pacing (QUICTransport; the host engine adapts the
/// rate from loss, see `PaceController`). An unpaced batch leaves the
/// host in microseconds and overflows the viewer's UDP receive buffer
/// (~768 KB on macOS): measured on loopback, 83 % of a 4000-datagram burst
/// never arrived. Paced at this rate, 12k datagrams arrive whole. The host's
/// batch timeout grants serialization time at this same rate, so a paced
/// batch is never timed out while it is still leaving.
public enum DatagramPacing {
    /// The starting pace, and the serialization rate assumed for transports
    /// that don't pace. Below the ~50k datagrams/s a viewer drains on
    /// loopback (~57 MB/s at 1150 B; 256 per 2 ms already lost up to 67 %).
    public static let bytesPerSecond = 50_000_000
    /// The lowest pace a transport accepts (2 Mbit/s): twice a 1 Mbit/s
    /// link, so the pacer never becomes the bottleneck on the thinnest
    /// links the host serves.
    public static let minBytesPerSecond = 250_000
    /// The instant burst at the starting pace and above. Sent immediately
    /// from a full bucket: interactive batches (typing, a cursor blink)
    /// never wait on the pacer. Well under the receive buffer.
    public static let maxBurstBytes = 256 * 1024
    /// The instant burst on a thin pace: still one keystroke's batch
    /// (~27 datagrams), and a quarter of the ~128 KB a cellular
    /// bottleneck buffers (BENCHMARKS 'WAN pacing: a burst that scales
    /// with the pace').
    public static let minBurstBytes = 32 * 1024
    /// The burst's ceiling, under its old name (the burst was this at every
    /// pace). A pacer's burst is `burstBytes(bytesPerSecond:)`.
    public static let burstBytes = maxBurstBytes

    /// The instant burst at `rate` (bytes/s): ~5.2 ms of it (exactly
    /// `maxBurstBytes` at the starting pace), between `minBurstBytes` and
    /// `maxBurstBytes`. A fixed 256 KB burst is ~140 ms of a 15 Mbit/s link,
    /// twice the ~128 KB its bottleneck buffers: live on a phone hotspot,
    /// every burst overflowed it.
    @inline(__always)
    public static func burstBytes(bytesPerSecond rate: Int) -> Int {
        min(maxBurstBytes, max(minBurstBytes, min(max(rate, 0), 1 << 40) * maxBurstBytes / bytesPerSecond))
    }
}
