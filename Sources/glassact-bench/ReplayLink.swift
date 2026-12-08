// replay --mode loop's links: what the engines talk through. `InProcLink` (GlassActTransport's
// rig, the default) and `QUICSenderLink` (--quic-sender), the Host's sends shaped as the shipping
// QUIC stack shapes them.
import Foundation
import GlassActTransport

/// What the loop needs of a link.
protocol ReplayLink: AnyObject {
    var nowUS: UInt64 { get }
    func advance(toUS: UInt64)
    var hostTransport: any GlassActTransport { get }
    var viewerTransport: any GlassActTransport { get }
    func setHandlers(hostControl: @escaping (Data) -> Void, viewerControl: @escaping (Data) -> Void,
                     viewerDatagram: @escaping (Data) -> Void, viewerVideo: @escaping (Data) -> Void)
    /// The modeled bottleneck (bytes/s, buffer bytes); nil without one.
    var bottleneckShape: (bytesPerSecond: Int, bufferBytes: Int)? { get }
    var bottleneckBacklogUS: UInt64 { get }
    var droppedDatagrams: Int { get }
    var duplicatedDatagrams: Int { get }
    var pendingDatagramCount: Int { get }
    var bottleneckDroppedDatagrams: Int { get }
    var powerSaveWakes: Int { get }
    @discardableResult func dropVideoInFlight() -> Int
    /// The datagram pace the Host last set (bytes/s).
    var datagramPaceRate: Int { get }
    /// The model's own summary lines (nil: none).
    var modelSummary: String? { get }
}

extension InProcLink: ReplayLink {
    var hostTransport: any GlassActTransport { a }
    var viewerTransport: any GlassActTransport { b }
    func setHandlers(hostControl: @escaping (Data) -> Void, viewerControl: @escaping (Data) -> Void,
                     viewerDatagram: @escaping (Data) -> Void, viewerVideo: @escaping (Data) -> Void) {
        a.onControl = hostControl
        b.onControl = viewerControl
        b.onDatagram = viewerDatagram
        b.onVideo = viewerVideo
    }
    var bottleneckShape: (bytesPerSecond: Int, bufferBytes: Int)? {
        bottleneck.map { ($0.bytesPerSecond, $0.bufferBytes) }
    }
    var datagramPaceRate: Int { paceRate }
    var modelSummary: String? { nil }
}

/// `--quic-sender`: the Host's sends as the shipping stack makes them — rust/quic's
/// `Connection<DeliveryRate>` behind QUICTransport's datagram pacer — into `--link-mbit`'s
/// bottleneck. `InProcLink` lets reliable video wait in a send buffer until the bottleneck has
/// room (so it never drops, and the waiting reads as `videoBacklogBytes`), and gives datagrams
/// no congestion window at all. Live on a phone hotspot (2026-12-04) the stack's unpaced video
/// burst into a ~128 KB buffer, and video in flight never read as backlog. Here:
///
/// - One congestion window for everything the Host sends: rust/quic's `DeliveryRate`, ported
///   (2.89 × max_bw × min_rtt in startup, 2 × once the rate stopped growing; max_bw the largest
///   delivery-rate sample over 10 window-limited rounds; loss doesn't shrink it), or a fixed one
///   (`--quic-cwnd-kb`). Control goes first and may use the whole window; video and
///   datagrams keep the control reserve (min(2 packets, window / 4)) free, and take turns a
///   packet each while both wait (rust/quic since Wave 1b).
/// - No pacing in the stack: a packet leaves the moment the window has room, so a video frame,
///   or the window a run of ACKs frees, enters the bottleneck as one burst.
/// - Datagrams reach the stack through QUICTransport's pacer: a token bucket at the engine's
///   pace rate with its burst (`TransportPacer`, as this tree's QUICTransport has it), released
///   only while the window has room.
/// - `--quic-pacer`: the stack paces too, as rust/quic's `Pacer` does in Wave 1 (2026-12-04):
///   a token bucket at 1.25 × max_bw (2.89 × in startup; before a reading, 2 or 1.25 × window /
///   srtt; never under window / 2 srtt), a burst of 4 ms of it within 16–256 KB; video and
///   datagrams wait for tokens, control may run a burst into debt. QUICTransport's own bucket
///   then steps aside, as it does on one connection (Wave 1b): datagrams leave its ring as the
///   stack has room, and it stamps when each did (`datagramHandoffUS`); the engine's pace is the
///   stack's ceiling (`gq_set_max_pacing_rate`).
/// - The bottleneck is drop-tail in bytes for every packet. Stream packets it drops are lost too:
///   found lost as RFC 9002 finds them (3 packets later, or 9/8 RTT; a PTO for a lost tail) and
///   sent again. Stream bytes reach the Viewer in order (head-of-line blocking): control a whole
///   message at a time, video packet by packet as QUICTransport hands rust/quic's stream reads
///   over (`viewerReceiveStreamData`), so the Viewer's RECEIVED count moves as bytes arrive. Whole
///   messages, a 650 KB frame landed in one RECEIVED report or the next on a 2 ms shift, and one
///   1 s span read the 15 Mbit/s link as 9.3: video capped at 8.4 Mbit/s for the session.
/// - `videoBacklogBytes` is the video the stack hasn't sent (new, or waiting to be sent again),
///   as QUICTransport counts it: video in flight isn't backlog.
/// - `transportRTT` is QUIC's smoothed and minimum RTT, from per-packet ACKs.
/// - ACKs (one per packet, no delay) and the Viewer's control cross back at the mean one-way
///   latency with no bottleneck; `--power-save` delays what reaches the Viewer as in
///   `InProcLink`; `--power-save-host` holds what reaches the Host for its radio (Wi-Fi power
///   save on the Host's downlink: after `--power-save-idle-ms` with nothing sent or received,
///   the next packet in waits lo-hi ms).
/// - The path after the bottleneck is FIFO: `--latency`'s spread delays a datagram but keeps
///   its order (`InProcLink` draws each datagram's latency on its own, which at 15 Mbit/s
///   reorders them by several packets and would set off QUIC's 3-packet loss threshold);
///   `--reorder` still reorders, and `--drop` and `--dup` apply to datagrams as in `InProcLink`:
///   Host → Viewer datagrams that got through the bottleneck, never a stream packet, an ACK or
///   the Viewer's control. Streams cross at the mean latency.
/// - `--loss` / `--burst-loss` (`PathLoss`, ReplayPathLoss.swift): a lossy path. Host → Viewer,
///   every packet that got through the bottleneck, stream (control, video) and datagram alike,
///   is lost at the rate given (independent draws, and/or a Gilbert chain's bursts), and the
///   stack finds and sends again a lost stream packet as it finds the bottleneck's drops (3
///   packets later, 9/8 RTT, or a PTO); the window doesn't shrink for it (`DeliveryRate`'s loss
///   response is nothing). Viewer → Host (`--loss-dir`, both by default), the same draws on its
///   own streams: a lost ACK is covered by the next one that gets through (QUIC's ACK ranges:
///   it acknowledges everything that had arrived) or, if none comes, by the probes' ACK at the
///   next PTO; a lost packet of the Viewer's control is sent again when the Viewer's stack finds
///   it lost — an RTT after a later one of its packets got through (no sooner than 9/8 RTT
///   after it), else a PTO on (doubling while it keeps being lost) — and the control after it
///   waits for it (the stream is ordered).
/// - `--uplink-mbit` / `--uplink-kbit` (`Uplink`): the Viewer → Host direction gets its own
///   drop-tail bottleneck (`--uplink-buffer-ms`), which ACKs (`Uplink.ackBytesPerPacket`) and
///   the Viewer's control share, a dropped one handled as a lost one; `--uplink-latency` its
///   own one-way latency, drawn per packet and kept in order. Without these flags the Viewer's
///   side crosses as before: no bottleneck, `--latency`'s midpoint.
/// - `--stall-ms lo-hi` (with `--stall-every-ms lo-hi`): Wi-Fi stalls, both ways at once. What
///   would reach either side during one waits for its end and arrives then, in order; nothing is
///   lost (a 6 GHz LAN, 2026-12-05: the Host heard nothing from the Viewer for 0.4–1.6 s at a
///   time, often in a session's first seconds, while the stack lost no packets).
/// - `--link-steps` (`LinkSteps`): the bottleneck's rate steps over virtual time, its buffer the
///   same bytes; an entry of 0 is a blackout, a fixed stall as above.
/// - A PTO declares lost only the packets the path dropped, at once (rust/quic's probes' ACK
///   would show them missing a round trip later); what a stall or a queue holds stays in flight.
///   Until Wave 3 a PTO declared everything it waited for lost, which freed the window and sent
///   it again into every stall.
/// - `stackLostPackets` counts what rust/quic would declare lost (`gq_path_stats`): what its loss
///   detection (3 packets later, or 9/8 RTT) and a PTO find.
///
/// Not modeled: QUIC's per-packet overhead, ACK frequency (every packet is acknowledged at
/// once), the PTO's probe packets themselves, the Host's ACKs of the Viewer's packets, flow
/// control, rust/quic's aggregation allowance (`DeliveryRate` as ported is the pre-allowance
/// one). Virtual time, single-threaded, deterministic.
final class QUICSenderLink: ReplayLink, @unchecked Sendable {
    final class Side: GlassActTransport, @unchecked Sendable {
        weak var link: QUICSenderLink?
        let isHost: Bool
        var onControl: (Data) -> Void = { _ in }
        var onDatagram: (Data) -> Void = { _ in }
        var onVideo: (Data) -> Void = { _ in }

        init(isHost: Bool) { self.isHost = isHost }

        var maxDatagramSize: Int { 1452 } // as InProcTransport, so tile bytes compare
        func sendControl(_ data: Data) { link?.send(.control, fromHost: isHost, data) }
        func sendDatagram(_ data: Data) { link?.send(.datagram, fromHost: isHost, data) }
        func sendVideo(_ data: Data) { link?.send(.video, fromHost: isHost, data) }
        var videoBacklogBytes: Int { isHost ? link?.video.unsentBytes ?? 0 : 0 }
        var queuedDatagramBytes: Int { isHost ? link?.pacerQueuedBytes ?? 0 : 0 }
        var pacesDatagrams: Bool { isHost }
        func setDatagramPaceRate(bytesPerSecond: Int) {
            if isHost { link?.setPaceRate(bytesPerSecond) }
        }
        var transportRTT: (smoothedUS: UInt64, minUS: UInt64)? { isHost ? link?.rttView : nil }
        /// The stack pacer's rate (`--quic-pacer`), as QUICTransport reports rust/quic's.
        var stackPacingRate: Int? { isHost ? link?.stackPacingRate : nil }
        /// When the datagram left QUICTransport's ring for the stack, as QUICTransport stamps it.
        func datagramHandoffUS(index: UInt64) -> UInt64? { isHost ? link?.handoffLog.handoffUS(index: index) : nil }
        /// Packets the stack has declared lost so far, as QUICTransport reports rust/quic's.
        var stackLostPackets: Int? { isHost ? link?.stackLostPackets : nil }
        /// The stack's window and bytes in flight, as QUICTransport reports rust/quic's.
        var stackWindow: (cwnd: Int, bytesInFlight: Int)? { isHost ? link?.stackWindow : nil }
    }

    /// `--stall-ms` / `--stall-every-ms`: when the path stalls (host time, µs). Stalls follow
    /// each other `gap` apart, end to start (the first that far from 0), each lasting `length`;
    /// drawn from their own seeded stream, so the other faults' sequences don't change. Or fixed
    /// (`--link-steps`' blackouts): these and no others, no draws.
    struct Stalls {
        let lengthUS: (lo: UInt64, hi: UInt64), gapUS: (lo: UInt64, hi: UInt64)
        var rng: BenchRNG
        private(set) var starts: [UInt64] = [], ends: [UInt64] = []
        /// Stalls that held something back, and how many arrivals they held.
        private(set) var hit: [Bool] = []
        private(set) var held = 0
        private var fixed = false

        init(lengthUS: (lo: UInt64, hi: UInt64), gapUS: (lo: UInt64, hi: UInt64), seed: UInt64) {
            self.lengthUS = lengthUS
            self.gapUS = gapUS
            rng = BenchRNG(seed: seed ^ 0x5354_414C_4C53_3031)
        }

        /// Exactly these stalls ([start, end) µs, in order, apart).
        init(windowsUS: [LinkSteps.Window]) {
            lengthUS = (0, 0)
            gapUS = (0, 0)
            rng = BenchRNG(seed: 0)
            starts = windowsUS.map(\.start)
            ends = windowsUS.map(\.end)
            hit = Array(repeating: false, count: windowsUS.count)
            fixed = true
        }

        private mutating func draw(_ r: (lo: UInt64, hi: UInt64)) -> UInt64 {
            r.hi > r.lo ? r.lo &+ rng.next() % (r.hi &- r.lo &+ 1) : r.lo
        }

        /// When something due at `t` gets through: the end of the stall `t` falls in, else `t`.
        mutating func release(_ t: UInt64) -> UInt64 {
            while !fixed, ends.last.map({ $0 <= t }) ?? true {
                let start = (ends.last ?? 0) &+ draw(gapUS)
                starts.append(start)
                ends.append(start &+ draw(lengthUS))
                hit.append(false)
            }
            var i = starts.count - 1
            while i >= 0 && starts[i] > t { i -= 1 }
            guard i >= 0, t < ends[i] else { return t }
            hit[i] = true
            held += 1
            return ends[i]
        }

        /// The stalls that held something back: count and lengths (ms).
        var summary: String {
            let lengths = zip(starts, ends).enumerated().filter { hit[$0.offset] }.map { Int(($0.element.1 - $0.element.0) / 1000) }
            guard !lengths.isEmpty else { return "stalls 0" }
            return "stalls \(lengths.count) (\(lengths.min()!)–\(lengths.max()!) ms; first at "
                + String(format: "%.1f s", Double(starts[hit.firstIndex(of: true)!]) / 1e6) + ", \(held) arrivals held)"
        }
    }

    enum Kind: UInt8 { case datagram, control, video }

    /// rust/quic's `DeliveryRate` (recovery.rs), bytes and µs.
    struct DeliveryRate {
        let mds: Int
        var cwnd: Int
        let initial: Int
        var bw = [(round: UInt64, bps: Int)](repeating: (0, 0), count: 10)
        var bwRound: UInt64 = 0
        var nextRoundDelivered = 0
        var delivered = 0
        var fullBW = 0, fullBWRounds = 0
        var filled = false
        var minRTT: UInt64 = 0

        init(mds: Int) {
            self.mds = mds
            initial = min(10 * mds, max(14_720, 2 * mds))
            cwnd = initial
        }

        var maxBW: Int { bw.filter { $0.round + 10 > bwRound }.map(\.bps).max() ?? 0 }

        var target: Int {
            let (num, den) = filled ? (2, 1) : (289, 100)
            return max(maxBW * Int(minRTT) / 1_000_000 * num / den, 4 * mds)
        }

        mutating func onAcked(_ size: Int) {
            guard size > 0 else { return }
            delivered += size
            let t = target
            if filled {
                cwnd = min(cwnd + size, t)
            } else if cwnd < t || delivered < initial {
                cwnd += size
            }
            cwnd = max(cwnd, 4 * mds)
        }

        mutating func onRateSample(bps: Int, minRTTUS: UInt64, appLimited: Bool, delivered: Int, priorDelivered: Int) {
            minRTT = minRTT == 0 ? minRTTUS : min(minRTT, minRTTUS)
            let newRound = priorDelivered >= nextRoundDelivered
            if newRound {
                nextRoundDelivered = delivered
                if !appLimited { bwRound += 1 }
            }
            if !appLimited || bps > maxBW {
                let i = Int(bwRound % 10)
                if bw[i].round != bwRound { bw[i] = (bwRound, 0) }
                bw[i].bps = max(bw[i].bps, bps)
            }
            if newRound && !filled && !appLimited {
                let b = maxBW
                if b >= fullBW + fullBW / 4 {
                    fullBW = b
                    fullBWRounds = 0
                } else {
                    fullBWRounds += 1
                    filled = fullBWRounds >= 3
                }
            }
        }
    }

    /// One Host → Viewer stream (control or video): its messages, and the chunks it cut them into.
    final class Stream {
        var data: [Data] = []
        var size: [Int] = []
        var enqueuedUS: [UInt64] = []
        var received: [Int] = []
        /// The next message with bytes never sent, and how many of its bytes have gone.
        var nextUnsent = 0, sentOfNext = 0
        /// Chunks found lost, to send again (oldest first).
        var retransmit: [Int] = []
        var retransmitHead = 0
        /// Per chunk: its message, size and offset in it, whether it arrived, whether the Host saw
        /// it acknowledged.
        var chunkMessage: [Int] = [], chunkBytes: [Int] = [], chunkOffset: [Int] = []
        var chunkArrived: [Bool] = [], chunkAcked: [Bool] = []
        var nextDeliver = 0
        /// Video: the next chunk to hand the Viewer (chunks are cut in stream order).
        var nextDeliverChunk = 0
        /// New bytes plus bytes waiting to be sent again (QUICTransport's unsent count).
        var unsentBytes = 0

        var hasData: Bool { retransmitHead < retransmit.count || nextUnsent < size.count }

        func enqueue(_ d: Data, nowUS: UInt64) {
            data.append(d)
            size.append(d.count)
            enqueuedUS.append(nowUS)
            received.append(0)
            unsentBytes += d.count
            // (an empty message is whole at once)
        }

        /// The next chunk to send (at most `payload` bytes): a lost one first.
        func nextChunk(payload: Int) -> Int? {
            while retransmitHead < retransmit.count {
                let c = retransmit[retransmitHead]
                retransmitHead += 1
                if retransmitHead > 4096 && retransmitHead * 2 > retransmit.count {
                    retransmit.removeFirst(retransmitHead)
                    retransmitHead = 0
                }
                unsentBytes -= chunkBytes[c]
                if chunkAcked[c] { continue } // (acknowledged after all: a spurious loss)
                return c
            }
            guard nextUnsent < size.count else { return nil }
            let take = min(payload, size[nextUnsent] - sentOfNext)
            let c = chunkMessage.count
            chunkMessage.append(nextUnsent)
            chunkBytes.append(take)
            chunkOffset.append(sentOfNext)
            chunkArrived.append(false)
            chunkAcked.append(false)
            unsentBytes -= take
            sentOfNext += take
            if sentOfNext >= size[nextUnsent] {
                nextUnsent += 1
                sentOfNext = 0
            }
            return c
        }

        func lost(_ chunk: Int) {
            retransmit.append(chunk)
            unsentBytes += chunkBytes[chunk]
        }
    }

    /// rust/quic's `Pacer` (recovery.rs, Wave 1): bytes × 10⁶ tokens.
    struct StackPacer {
        static let burstUS = 4_000, minBurst = 16 * 1024, maxBurst = 256 * 1024
        static let micro: Int64 = 1_000_000
        /// rust/quic's `PACE_THIN_BURST_US`, `PACE_THIN_RATE` (8 Mbit/s), `PACE_THIN_FULL_RATE`
        /// (11 Mbit/s) and `PACE_THIN_MIN_PACKETS` (Wave 10A).
        static let thinBurstUS = 6_000, thinRate = 1_000_000, thinFullRate = 1_375_000, thinMinPackets = 2
        var tokens = Int64(minBurst) * micro
        var last: UInt64 = 0
        var rate = 0
        var burst = minBurst
        /// `Pacer::set_max_burst` (Wave 7.1, `--quic-pace-burst-kb`): 0 for none; applies past startup.
        var maxBurstCap = 0
        /// `Pacer::set_thin_link_burst` (Wave 10A, `--quic-pace-burst-adaptive`): past startup, the
        /// smallest burst is `thinLinkMinBurst` of the controller's rate, not `minBurst`.
        var thinLink = false
        /// The connection's largest packet (`Pacer::set_packet`), for the thin-link floor.
        var packet = 1452
        /// The smallest burst the last update allowed: `minBurst`, or with `thinLink` past startup
        /// `thinLinkMinBurst` (`ThinBurstLog`).
        private(set) var activeMinBurst = minBurst

        /// rust/quic's `thin_link_min_burst`: 16 KB from 11 Mbit/s; 6 ms of `rate` at 8 Mbit/s and
        /// under; linear in bytes between; never under 2 packets nor over 16 KB.
        static func thinLinkMinBurst(rate: Int, packet: Int) -> Int {
            let thin = thinRate * thinBurstUS / 1_000_000
            let bytes = rate >= thinFullRate ? minBurst
                : rate <= thinRate ? rate * thinBurstUS / 1_000_000
                : thin + (rate - thinRate) * (minBurst - thin) / (thinFullRate - thinRate)
            return min(max(bytes, thinMinPackets * packet), minBurst)
        }

        /// `rate`: what it paces at (under the application's ceiling); `controllerRate`: the
        /// controller's, before the ceiling, which the thin-link burst reads (as `Pacer::update`).
        mutating func update(nowUS: UInt64, rate newRate: Int, controllerRate: Int? = nil, startup: Bool = false) {
            if rate > 0 && nowUS > last { tokens += Int64(min(nowUS - last, 10_000_000)) * Int64(rate) }
            last = max(last, nowUS)
            rate = min(max(newRate, 1), 10_000_000_000)
            let floor = thinLink && !startup
                ? Self.thinLinkMinBurst(rate: max(controllerRate ?? newRate, 0), packet: packet) : Self.minBurst
            activeMinBurst = floor
            burst = min(max(rate * Self.burstUS / 1_000_000, floor), Self.maxBurst)
            if maxBurstCap > 0 && !startup { burst = min(burst, maxBurstCap) }
            tokens = min(tokens, Int64(burst) * Self.micro)
        }
        var ready: Bool { tokens > 0 }
        var controlReady: Bool { tokens > -Int64(burst) * Self.micro }
        mutating func onSent(_ bytes: Int) {
            tokens = max(tokens - Int64(bytes) * Self.micro, -2 * Int64(burst) * Self.micro)
        }
        /// When it next holds half a burst, while it holds less.
        var releaseAtUS: UInt64? {
            let half = Int64(burst / 2) * Self.micro
            guard tokens < half else { return nil }
            let r = UInt64(max(rate, 1))
            return last + (UInt64(half - tokens) + r - 1) / r
        }
    }

    struct Packet {
        var size: Int
        var sentUS: UInt64
        var kind: Kind
        /// Stream packets: the chunk; datagrams: index into `datagramPayloads`.
        var item: Int
        var epoch: Int
        var delivered: Int
        var deliveredTimeUS: UInt64
        var firstSentUS: UInt64
        var cwndLimited: Bool
        /// 0 in flight, 1 acknowledged, 2 declared lost.
        var state: UInt8 = 0
        /// The path dropped it (the bottleneck, or `--drop`).
        var dropped = false
    }

    private enum EventKind { case arrive, arriveCopy, ack, toHost, pacer, timer, upResend, probeAck }
    private struct Event {
        var t: UInt64
        var seq: UInt64
        var kind: EventKind
        var pn: Int
        var data: Data?
        var channel: Kind
    }

    // MARK: Configuration

    let host = Side(isHost: true)
    let viewer = Side(isHost: false)
    let faults: FaultConfig
    let rate: Int
    let bufferBytes: Int
    let fixedCwnd: Int?
    let hostPowerSave: (minUS: UInt64, maxUS: UInt64)?
    private var stalls: Stalls?
    /// `--link-steps`: the bottleneck's rate over time (nil: `rate` throughout).
    let steps: LinkSteps?
    /// `--loss` / `--burst-loss` / `--loss-dir` (nil: the path loses nothing of its own).
    let pathLoss: PathLoss?
    /// `--uplink-*` (nil: the Viewer → Host direction as before).
    let uplink: Uplink?
    static let mds = 1452
    static let streamPayload = 1200
    static let maxAckDelayUS: UInt64 = 25_000
    static let maxQueuedDatagrams = 32_768

    // MARK: State

    private(set) var nowUS: UInt64 = 0
    private var heap: [Event] = []
    private var seq: UInt64 = 0
    private var rng: BenchRNG
    private var powerSaveRNG: BenchRNG
    private var hostPowerSaveRNG: BenchRNG

    private var cc: DeliveryRate
    private var packets: [Packet] = []
    private var firstOutstanding = 0
    private var inFlight = 0
    private var delivered = 0
    private var deliveredTimeUS: UInt64 = 0
    private var firstSentUS: UInt64 = 0
    private var largestAcked: Int?
    private var blockedAtUS: UInt64?
    private var lastAckElicitingUS: UInt64 = 0
    private var lossTimeUS: UInt64?
    private var ptoCount = 0
    private var timerDueUS: UInt64?
    private var pacerDueUS: UInt64?

    private(set) var hasRTT = false
    private var latestRTT: UInt64 = 0, smoothedRTT: UInt64 = 0, rttVar: UInt64 = 0, minRTT: UInt64 = 0
    var rttView: (smoothedUS: UInt64, minUS: UInt64)? { hasRTT ? (smoothedRTT, minRTT) : nil }

    let control = Stream()
    private(set) var video = Stream()
    private var videoEpoch = 0

    // QUICTransport's pacer: a token bucket over a FIFO of datagrams.
    private var paceRate = DatagramPacing.bytesPerSecond
    private var tokens = DatagramPacing.burstBytes
    private var tokenCredit = 0
    private var tokensAtUS: UInt64 = 0
    private var stackPacer: StackPacer?
    /// `--quic-pace-burst-adaptive`: where the stack pacer's thin-link burst sat.
    private var thinBurstLog: ThinBurstLog?
    private var lastWasVideo = false
    /// What the stack pacer meters packets at now (nil: `--quic-pacer` off).
    var stackPacingRate: Int? { stackPacer == nil ? nil : stackRateNow() }
    private var datagramRing: [Data] = []
    /// Each ring entry's datagram index, how many the Host has handed over, and when each left
    /// for the stack (`datagramHandoffUS`).
    private var datagramRingIndex: [UInt64] = []
    private var datagramsHanded: UInt64 = 0
    fileprivate var handoffLog = DatagramHandoffLog()
    private var datagramRingHead = 0
    private(set) var pacerQueuedBytes = 0
    /// Datagrams sent and not yet landed: payload, and copies still to land.
    private var datagramPayloads: [Int: (data: Data, copies: Int)] = [:]
    private var nextDatagramID = 0

    private var bottleneckFreeUS: UInt64 = 0
    private var lastAckToHostUS: UInt64 = 0
    private var lastControlToHostUS: UInt64 = 0
    /// The path is FIFO: when the last packet reached the Viewer's side (before power save).
    private var lastPathArrivalUS: UInt64 = 0
    // Wi-Fi power save, the Viewer's station (InProcLink's model) and the Host's.
    private var viewerAwakeUntilUS: UInt64 = 0, viewerWakeUS: UInt64 = 0
    private var hostAwakeUntilUS: UInt64 = 0, hostWakeUS: UInt64 = 0

    // The lossy path and the Viewer → Host direction (`pathLoss`, `uplink`; ReplayPathLoss.swift).
    /// Each direction's loss draws (nil: that way loses nothing of its own).
    private var downLoss: LossDraws?, upLoss: LossDraws?
    /// The Viewer → Host direction goes through `uplinkSend` (else as before: no bottleneck, the
    /// mean latency, nothing lost).
    private let uplinkModeled: Bool
    private var upLatencyRNG: BenchRNG
    private var upFreeUS: UInt64 = 0
    /// The Viewer → Host path is FIFO: when its last packet reached the Host's side.
    private var lastUplinkPathUS: UInt64 = 0
    /// Packets that reached the Viewer whose ACK the path lost, oldest first: the next ACK that
    /// gets through carries them (`ackCarry`, by the packet it acknowledges), or a PTO's probes.
    private var ackLost: [Int] = []
    private var ackCarry: [Int: [Int]] = [:]
    /// What a PTO's probes' ACK carries back (by its `.probeAck` event): `ackLost` as the PTO found it.
    private var probeAcks: [[Int]] = []
    /// The Viewer's control messages on the modeled uplink: each one's bytes, packets still to
    /// get through, when its last packet reached the Host's side, and when it was sent; the next
    /// to hand the Host (in order).
    private var upMessages: [Data] = []
    private var upPacketsLeft: [Int] = [], upArriveUS: [UInt64] = [], upSentUS: [UInt64] = []
    private var upResentMessage: [Bool] = []
    private var upNextDeliver = 0
    /// Control packets the path lost: message, bytes, the attempt that sends it again, when it
    /// was lost, whether it has been sent again; and those the Viewer's stack hasn't yet seen a
    /// later packet acknowledged after (oldest first).
    private var upResends: [(message: Int, bytes: Int, attempt: Int, lostUS: UInt64, done: Bool)] = []
    private var upAwaitingLater: [Int] = []
    /// Tests: each gap-found resend, when it was scheduled for and when the later packet that showed
    /// the gap reached the Host.
    private(set) var upGapFound: [(resendUS: UInt64, laterAtHostUS: UInt64)] = []

    // MARK: Statistics

    private(set) var droppedDatagrams = 0
    private(set) var duplicatedDatagrams = 0
    private(set) var bottleneckDroppedDatagrams = 0
    private(set) var powerSaveWakes = 0
    private(set) var hostPowerSaveWakes = 0
    private var datagramPacketsSent = 0
    private var streamPacketsSent = 0, streamBytesSent = 0
    private var bottleneckDroppedStreamPackets = 0
    private(set) var streamPacketsLost = 0, streamRetransmitted = 0, spuriousLosses = 0, ptos = 0
    private var pacingDroppedDatagrams = 0
    /// What rust/quic would have declared lost (`gq_path_stats`' `lost_packets`).
    private(set) var stackLostPackets = 0
    private var maxCwnd = 0, maxBurst = 0, burstAtUS: UInt64 = .max, burst = 0
    private var maxSmoothedRTT: UInt64 = 0
    private var oneWayMS: [Int] = []
    private var videoDelayMS: [Int] = []
    private var pendingDatagramArrivals = 0
    // The lossy path and the uplink (summary only with them).
    private(set) var pathLostStreamPackets = 0, pathLostDatagrams = 0
    private(set) var acksSent = 0, acksLost = 0, acksCarried = 0, acksCarriedByPTO = 0
    private(set) var upControlPackets = 0, upControlLost = 0, upControlResent = 0
    private(set) var upBottleneckDroppedAcks = 0, upBottleneckDroppedControl = 0
    private var upQueueUS: [UInt64] = []
    /// Control messages a resend held up (sent → handed the Host, ms).
    private var upHeldMessageMS: [Int] = []

    init(faults: FaultConfig, bytesPerSecond: Int, bufferBytes: Int, fixedCwnd: Int?,
         hostPowerSave: (minUS: UInt64, maxUS: UInt64)?, stackPaces: Bool = false, stackMaxBurst: Int = 0,
         stackThinLinkBurst: Bool = false, stalls: Stalls? = nil, steps: LinkSteps? = nil,
         pathLoss: PathLoss? = nil, uplink: Uplink? = nil) {
        self.faults = faults
        self.stalls = stalls
        self.steps = steps
        self.pathLoss = pathLoss
        self.uplink = uplink
        // (their own streams: the other draws' sequences don't move)
        if let pathLoss {
            if pathLoss.losesDown { downLoss = pathLoss.draws(seed: faults.seed, salt: 0x444F_574E_4C4F_5353) }
            if pathLoss.losesUp { upLoss = pathLoss.draws(seed: faults.seed, salt: 0x5550_4C49_4E4B_4C53) }
        }
        uplinkModeled = uplink != nil || upLoss != nil
        upLatencyRNG = BenchRNG(seed: faults.seed ^ 0x5550_4C41_5445_4E43)
        rate = bytesPerSecond
        self.bufferBytes = bufferBytes
        self.fixedCwnd = fixedCwnd
        self.hostPowerSave = hostPowerSave
        rng = BenchRNG(seed: faults.seed)
        powerSaveRNG = BenchRNG(seed: faults.seed ^ 0x5057_5253_4156_4531)
        hostPowerSaveRNG = BenchRNG(seed: faults.seed ^ 0x4850_5253_4156_4531)
        cc = DeliveryRate(mds: Self.mds)
        if let fixedCwnd { cc.cwnd = fixedCwnd }
        if stackPaces {
            stackPacer = StackPacer()
            stackPacer!.maxBurstCap = stackMaxBurst > 0 ? min(max(stackMaxBurst, StackPacer.minBurst), StackPacer.maxBurst) : 0
            stackPacer!.thinLink = stackThinLinkBurst
            stackPacer!.packet = Self.mds
            if stackThinLinkBurst { thinBurstLog = ThinBurstLog() }
        }
        host.link = self
        viewer.link = self
    }

    private var cwnd: Int { fixedCwnd ?? cc.cwnd }
    /// The sender's congestion window and bytes in flight (`stackWindow`).
    var stackWindow: (cwnd: Int, bytesInFlight: Int)? { (cwnd, inFlight) }
    private var meanLatencyUS: UInt64 { (faults.latencyMinUS + faults.latencyMaxUS) / 2 }

    // MARK: ReplayLink

    var hostTransport: any GlassActTransport { host }
    var viewerTransport: any GlassActTransport { viewer }
    func setHandlers(hostControl: @escaping (Data) -> Void, viewerControl: @escaping (Data) -> Void,
                     viewerDatagram: @escaping (Data) -> Void, viewerVideo: @escaping (Data) -> Void) {
        host.onControl = hostControl
        viewer.onControl = viewerControl
        viewer.onDatagram = viewerDatagram
        viewer.onVideo = viewerVideo
    }
    var bottleneckShape: (bytesPerSecond: Int, bufferBytes: Int)? { (rate, bufferBytes) }
    var bottleneckBacklogUS: UInt64 { bottleneckFreeUS > nowUS ? bottleneckFreeUS - nowUS : 0 }
    var pendingDatagramCount: Int { pendingDatagramArrivals + (datagramRing.count - datagramRingHead) }
    var datagramPaceRate: Int { paceRate }

    @discardableResult
    func dropVideoInFlight() -> Int {
        let lost = video.size.count - video.nextDeliver
        video = Stream()
        videoEpoch += 1
        return lost
    }

    func advance(toUS: UInt64) {
        while let top = heap.first, top.t <= toUS {
            let e = popEvent()
            nowUS = max(nowUS, e.t)
            handle(e)
        }
        nowUS = max(nowUS, toUS)
    }

    // MARK: Sending

    func setPaceRate(_ bytesPerSecond: Int) {
        refillTokens()
        paceRate = max(TransportPacer.minRate, bytesPerSecond) // (as QUICTransport)
        pump()
    }

    fileprivate func send(_ kind: Kind, fromHost: Bool, _ data: Data) {
        guard fromHost else {
            if uplinkModeled {
                uplinkSendMessage(kind, data)
                return
            }
            // The Viewer's control (and anything else it sends) crosses back unthrottled.
            var t = stalled(hostArrival(nowUS &+ meanLatencyUS))
            t = max(t, lastControlToHostUS)
            lastControlToHostUS = t
            schedule(Event(t: t, seq: 0, kind: .toHost, pn: -1, data: data, channel: kind))
            return
        }
        switch kind {
        case .control: control.enqueue(data, nowUS: nowUS)
        case .video: video.enqueue(data, nowUS: nowUS)
        case .datagram:
            if datagramRing.count - datagramRingHead == Self.maxQueuedDatagrams {
                pacerQueuedBytes -= datagramRing[datagramRingHead].count // full: drop the oldest (INV-5)
                datagramRingHead += 1
                pacingDroppedDatagrams += 1
            }
            datagramRing.append(data)
            datagramRingIndex.append(datagramsHanded)
            datagramsHanded &+= 1
            pacerQueuedBytes += data.count
        }
        pump()
    }

    private func refillTokens() {
        TransportPacer.refill(tokens: &tokens, credit: &tokenCredit, elapsedUS: nowUS &- tokensAtUS, rate: paceRate)
        tokensAtUS = nowUS
    }

    /// rust/quic's `pace_update`: the stack pacer's rate from the controller, refilled to now.
    private func stackPacerUpdate() {
        guard stackPacer != nil else { return }
        let controller = stackControllerRate()
        let startup = !cc.filled && fixedCwnd == nil
        stackPacer!.update(nowUS: nowUS, rate: min(controller, stackCeiling), controllerRate: controller, startup: startup)
        thinBurstLog?.note(nowUS: nowUS, startup: startup, minBurst: stackPacer!.activeMinBurst, pacingRate: stackPacer!.rate)
    }

    /// The ceiling QUICTransport sets on the stack's pacer (`gq_set_max_pacing_rate`): the
    /// engine's pace, at least 16 KB/s.
    private var stackCeiling: Int { max(paceRate, 16 * 1024) }

    /// The rate `pace_update` sets from the controller now, under QUICTransport's ceiling.
    private func stackRateNow() -> Int { min(stackControllerRate(), stackCeiling) }

    /// The controller's rate before the ceiling (what `Pacer::update` is given).
    private func stackControllerRate() -> Int {
        let srtt = Int(max(hasRTT ? smoothedRTT : 333_000, 1000))
        let w = cwnd
        let floor = w * 1_000_000 / (2 * srtt)
        let bw = cc.maxBW
        let rate = bw > 0 ? (cc.filled ? bw * 5 / 4 : bw * 289 / 100)
            : (cc.filled ? w * 1_000_000 * 5 / 4 / srtt : w * 1_000_000 * 2 / srtt)
        return min(max(max(rate, floor), 1), 10_000_000_000)
    }

    private var paceReady: Bool { stackPacer?.ready ?? true }
    /// QUICTransport's own bucket allows a datagram: with the stack pacing (`--quic-pacer`) it
    /// steps aside, as QUICTransport's does on one connection.
    private var swiftTokensReady: Bool { stackPacer != nil || tokens > 0 }

    /// A `.pacer` wake at `due` (the earliest one pending wins).
    private func wake(at due: UInt64) {
        if pacerDueUS.map({ due < $0 || $0 < nowUS }) ?? true {
            pacerDueUS = due
            schedule(Event(t: max(due, nowUS), seq: 0, kind: .pacer, pn: -1, data: nil, channel: .datagram))
        }
    }

    /// Sends whatever the window has room for: control, then video, then paced datagrams.
    private func pump() {
        refillTokens()
        stackPacerUpdate()
        while true {
            let room = cwnd - inFlight
            let reserve = min(2 * Self.mds, cwnd / 4)
            if room > 0, control.hasData, stackPacer?.controlReady ?? true,
               let c = control.nextChunk(payload: Self.streamPayload) {
                sendPacket(.control, item: c, size: control.chunkBytes[c])
                continue
            }
            guard room > reserve, paceReady else { break }
            // While video and datagrams both wait, they take turns a packet each (rust/quic's
            // poll_transmit_app since Wave 1b).
            let datagramReady = datagramRingHead < datagramRing.count && swiftTokensReady
            if video.hasData, !(datagramReady && lastWasVideo), let c = video.nextChunk(payload: Self.streamPayload) {
                sendPacket(.video, item: c, size: video.chunkBytes[c])
                lastWasVideo = true
                continue
            }
            lastWasVideo = false
            if datagramRingHead < datagramRing.count, swiftTokensReady {
                let d = datagramRing[datagramRingHead]
                let index = datagramRingIndex[datagramRingHead]
                datagramRingHead += 1
                if datagramRingHead > 4096 && datagramRingHead * 2 > datagramRing.count {
                    datagramRing.removeFirst(datagramRingHead)
                    datagramRingIndex.removeFirst(datagramRingHead)
                    datagramRingHead = 0
                }
                handoffLog.record(first: index, last: index, atUS: nowUS)
                pacerQueuedBytes -= d.count
                if stackPacer == nil { tokens -= d.count }
                let id = nextDatagramID
                nextDatagramID += 1
                datagramPayloads[id] = (d, 1)
                sendPacket(.datagram, item: id, size: d.count)
                continue
            }
            break
        }
        let room = cwnd - inFlight, reserve = min(2 * Self.mds, cwnd / 4)
        let datagramsWaiting = datagramRingHead < datagramRing.count
        if (control.hasData && room <= 0) || ((video.hasData || (datagramsWaiting && swiftTokensReady)) && room <= reserve) {
            blockedAtUS = nowUS
        }
        if datagramsWaiting && !swiftTokensReady {
            wake(at: nowUS &+ max(1, UInt64(1 - tokens) * 1_000_000 / UInt64(paceRate)))
        }
        if let p = stackPacer, let due = p.releaseAtUS,
           (control.hasData && room > 0 && !p.controlReady)
            || ((video.hasData || (datagramsWaiting && swiftTokensReady)) && room > reserve && !p.ready) {
            wake(at: due)
        }
        armTimer()
    }

    private func sendPacket(_ kind: Kind, item: Int, size: Int) {
        if inFlight == 0 {
            firstSentUS = nowUS
            deliveredTimeUS = nowUS
        }
        inFlight += size
        stackPacer?.onSent(size)
        let limited = 2 * inFlight >= cwnd || (blockedAtUS.map { nowUS &- $0 <= smoothedRTT } ?? false)
        let pn = packets.count
        packets.append(Packet(size: size, sentUS: nowUS, kind: kind, item: item, epoch: videoEpoch,
                              delivered: delivered, deliveredTimeUS: deliveredTimeUS, firstSentUS: firstSentUS,
                              cwndLimited: limited))
        lastAckElicitingUS = nowUS
        noteHostRadio(active: nowUS)
        if burstAtUS == nowUS { burst += size } else { burstAtUS = nowUS; burst = size }
        maxBurst = max(maxBurst, burst)
        if kind == .datagram { datagramPacketsSent += 1 } else {
            streamPacketsSent += 1
            streamBytesSent += size
        }
        // The bottleneck: drop-tail in bytes.
        let backlogUS = bottleneckFreeUS > nowUS ? bottleneckFreeUS - nowUS : 0
        let backlogBytes = steps.map { $0.sentBytes(fromUS: nowUS, toUS: nowUS &+ backlogUS) }
            ?? Int(backlogUS * UInt64(rate) / 1_000_000)
        guard backlogBytes + size <= bufferBytes else {
            if kind == .datagram {
                bottleneckDroppedDatagrams += 1
                datagramPayloads[item] = nil
            } else {
                bottleneckDroppedStreamPackets += 1
            }
            packets[pn].dropped = true
            return
        }
        bottleneckFreeUS = steps.map { $0.finishUS(startUS: max(nowUS, bottleneckFreeUS), bytes: size) }
            ?? max(nowUS, bottleneckFreeUS) &+ UInt64(size) * 1_000_000 / UInt64(rate)
        // `--loss` / `--burst-loss`: the path past the bottleneck loses it (it took its time there).
        if downLoss?.lose() == true {
            if kind == .datagram {
                pathLostDatagrams += 1
                datagramPayloads[item] = nil
            } else {
                pathLostStreamPackets += 1
            }
            packets[pn].dropped = true
            return
        }
        if kind != .datagram {
            let t = max(bottleneckFreeUS &+ meanLatencyUS, lastPathArrivalUS)
            lastPathArrivalUS = t
            let arrive = stalled(viewerArrival(t))
            schedule(Event(t: arrive, seq: 0, kind: .arrive, pn: pn, data: nil, channel: kind))
            return
        }
        // Datagram faults, as InProcLink draws them.
        if faults.dropPermille > 0 && Int(rng.next() % 1000) < faults.dropPermille {
            droppedDatagrams += 1
            datagramPayloads[item] = nil
            packets[pn].dropped = true
            return
        }
        var copies = 1
        if faults.dupPermille > 0 && Int(rng.next() % 1000) < faults.dupPermille {
            copies = 2
            duplicatedDatagrams += 1
            datagramPayloads[item]?.copies = 2
        }
        for copy in 0..<copies {
            var t = max(bottleneckFreeUS &+ uniform(&rng, faults.latencyMinUS, faults.latencyMaxUS), lastPathArrivalUS)
            lastPathArrivalUS = t
            if faults.reorderPermille > 0 && Int(rng.next() % 1000) < faults.reorderPermille {
                t &+= uniform(&rng, 0, faults.reorderExtraMaxUS)
            }
            t = stalled(viewerArrival(t))
            pendingDatagramArrivals += 1
            schedule(Event(t: t, seq: 0, kind: copy == 0 ? .arrive : .arriveCopy, pn: pn, data: nil, channel: .datagram))
        }
    }

    private func uniform(_ r: inout BenchRNG, _ lo: UInt64, _ hi: UInt64) -> UInt64 {
        hi > lo ? lo &+ r.next() % (hi &- lo &+ 1) : lo
    }

    /// `--stall-ms`: what is due at either side during a stall arrives at its end.
    private func stalled(_ t: UInt64) -> UInt64 {
        stalls == nil ? t : stalls!.release(t)
    }

    // MARK: Viewer → Host (`--uplink-*`, `--loss` that way)

    /// A Viewer → Host packet of `bytes` sent now: when it reaches the Host's side (before its
    /// radio and any stall), or nil when the uplink's bottleneck drops it or the path loses it.
    private func uplinkSend(bytes: Int, isAck: Bool) -> UInt64? {
        var leaveUS = nowUS
        if let up = uplink, let upRate = up.bytesPerSecond {
            let backlogUS = upFreeUS > nowUS ? upFreeUS - nowUS : 0
            upQueueUS.append(backlogUS)
            guard Int(backlogUS * UInt64(upRate) / 1_000_000) + bytes <= up.bufferBytes else {
                if isAck { upBottleneckDroppedAcks += 1 } else { upBottleneckDroppedControl += 1 }
                return nil
            }
            upFreeUS = max(nowUS, upFreeUS) &+ UInt64(bytes) * 1_000_000 / UInt64(upRate)
            leaveUS = upFreeUS
        }
        if upLoss?.lose() == true {
            if isAck { acksLost += 1 } else { upControlLost += 1 }
            return nil
        }
        var latency = meanLatencyUS
        if let span = uplink?.latencyUS { latency = uniform(&upLatencyRNG, span.lo, span.hi) }
        let t = max(leaveUS &+ latency, lastUplinkPathUS)
        lastUplinkPathUS = t
        return t
    }

    /// The Viewer's send on the modeled uplink. Control goes in packets of `streamPayload`
    /// bytes, a lost one sent again (`uplinkControlPacket`), and reaches the Host in order once
    /// all of it has arrived. Anything else (the Viewer sends none) is one packet, gone if lost.
    private func uplinkSendMessage(_ kind: Kind, _ data: Data) {
        guard kind == .control else {
            guard let path = uplinkSend(bytes: data.count, isAck: false) else { return }
            var t = stalled(hostArrival(path))
            t = max(t, lastControlToHostUS)
            lastControlToHostUS = t
            schedule(Event(t: t, seq: 0, kind: .toHost, pn: -1, data: data, channel: kind))
            return
        }
        let id = upMessages.count
        let n = max(1, (data.count + Self.streamPayload - 1) / Self.streamPayload)
        upMessages.append(data)
        upPacketsLeft.append(n)
        upArriveUS.append(0)
        upSentUS.append(nowUS)
        upResentMessage.append(false)
        var left = data.count
        for _ in 0..<n {
            let size = min(left, Self.streamPayload)
            left -= size
            uplinkControlPacket(message: id, bytes: size, attempt: 0)
        }
    }

    /// One packet of the Viewer's control message `message` (sent again: `attempt` > 0).
    private func uplinkControlPacket(message: Int, bytes: Int, attempt: Int) {
        upControlPackets += 1
        if attempt > 0 {
            upControlResent += 1
            upResentMessage[message] = true
        }
        guard let path = uplinkSend(bytes: bytes, isAck: false) else {
            // The Viewer's stack sends it again once it finds it lost: a PTO on (doubling while it
            // keeps being lost) unless a later packet gets through first (below). The Host's view
            // of the RTT stands for the Viewer's: the same path.
            upResends.append((message, bytes, attempt + 1, nowUS, false))
            upAwaitingLater.append(upResends.count - 1)
            // (backed off up to max(500 ms, the PTO), as rust/quic's application-space PTO:
            // `recovery.rs`, MAX_APP_PTO_US)
            let delay = min(ptoBaseUS << UInt64(min(attempt, 16)), max(ptoBaseUS, 500_000))
            schedule(Event(t: nowUS &+ delay, seq: 0, kind: .upResend, pn: upResends.count - 1, data: nil, channel: .control))
            return
        }
        // A packet after lost ones got through: the Host acknowledges it at once (control) as it
        // arrives (behind the uplink's queue), and its ACK shows the Viewer the gap (its ACK-only
        // packets in between make it 3 packets) half an RTT later, and no sooner than 9/8 RTT after
        // the lost one (RFC 9002's time threshold).
        if !upAwaitingLater.isEmpty {
            let srtt = hasRTT ? smoothedRTT : 333_000
            let atHost = stalled(hostArrival(path))
            for r in upAwaitingLater where !upResends[r].done {
                let found = max(atHost &+ srtt / 2, upResends[r].lostUS &+ 9 * srtt / 8)
                upGapFound.append((found, atHost))
                schedule(Event(t: found, seq: 0, kind: .upResend, pn: r, data: nil, channel: .control))
            }
            upAwaitingLater.removeAll()
        }
        upArriveUS[message] = max(upArriveUS[message], path)
        upPacketsLeft[message] -= 1
        guard upPacketsLeft[message] == 0 else { return }
        // In order: a message waits for every one before it (head-of-line).
        var held = false
        while upNextDeliver < upMessages.count && upPacketsLeft[upNextDeliver] == 0 {
            let i = upNextDeliver
            upNextDeliver += 1
            var t = stalled(hostArrival(upArriveUS[i]))
            t = max(t, lastControlToHostUS)
            lastControlToHostUS = t
            held = held || upResentMessage[i]
            if held { upHeldMessageMS.append(Int((t &- upSentUS[i]) / 1000)) }
            schedule(Event(t: t, seq: 0, kind: .toHost, pn: -1, data: upMessages[i], channel: .control))
            upMessages[i] = Data()
        }
    }

    // MARK: Power save

    /// The Viewer's station (`FaultConfig.powerSaveWakeMinUS`, as InProcLink models it).
    private func viewerArrival(_ arriveUS: UInt64) -> UInt64 {
        guard faults.powerSaveWakeMaxUS > 0 else { return arriveUS }
        var deliver = arriveUS
        if viewerWakeUS > arriveUS {
            deliver = viewerWakeUS
        } else if arriveUS > viewerAwakeUntilUS {
            viewerWakeUS = arriveUS &+ uniform(&powerSaveRNG, faults.powerSaveWakeMinUS, faults.powerSaveWakeMaxUS)
            powerSaveWakes += 1
            deliver = viewerWakeUS
        }
        viewerAwakeUntilUS = max(viewerAwakeUntilUS, deliver &+ faults.powerSaveIdleUS)
        return deliver
    }

    /// The Host's station (`--power-save-host`): what reaches it waits for a wake once it has
    /// neither sent nor received for the idle time.
    private func hostArrival(_ arriveUS: UInt64) -> UInt64 {
        guard let ps = hostPowerSave else { return arriveUS }
        var deliver = arriveUS
        if hostWakeUS > arriveUS {
            deliver = hostWakeUS
        } else if arriveUS > hostAwakeUntilUS {
            hostWakeUS = arriveUS &+ uniform(&hostPowerSaveRNG, ps.minUS, ps.maxUS)
            hostPowerSaveWakes += 1
            deliver = hostWakeUS
        }
        hostAwakeUntilUS = max(hostAwakeUntilUS, deliver &+ faults.powerSaveIdleUS)
        return deliver
    }

    private func noteHostRadio(active t: UInt64) {
        guard hostPowerSave != nil, t >= hostWakeUS else { return }
        hostAwakeUntilUS = max(hostAwakeUntilUS, t &+ faults.powerSaveIdleUS)
    }

    // MARK: Events

    private func handle(_ e: Event) {
        switch e.kind {
        case .arrive, .arriveCopy: arrive(e)
        case .ack:
            // An ACK that got through after lost ones acknowledges what they did too (its
            // ranges), before its own packet; the RTT is sampled on its own packet.
            if !ackCarry.isEmpty, let carried = ackCarry.removeValue(forKey: e.pn) {
                var newly = false
                for pn in carried { newly = acked(pn, sampleRTT: false, finish: false) || newly }
                newly = acked(e.pn, finish: false) || newly
                if newly { finishAck() }
            } else {
                acked(e.pn)
            }
        case .upResend:
            // (the earlier of its PTO and a later packet's ACK; the other finds it sent)
            guard !upResends[e.pn].done else { break }
            upResends[e.pn].done = true
            upAwaitingLater.removeAll { $0 == e.pn }
            let r = upResends[e.pn]
            uplinkControlPacket(message: r.message, bytes: r.bytes, attempt: r.attempt)
        case .probeAck:
            // A PTO's probes' ACK got back: what arrived but whose ACKs the path lost.
            let carried = probeAcks[e.pn]
            probeAcks[e.pn] = []
            acksCarriedByPTO += carried.count
            var newly = false
            for pn in carried { newly = acked(pn, sampleRTT: false, finish: false) || newly }
            if newly { finishAck() }
        case .toHost:
            switch e.channel {
            case .control: host.onControl(e.data!)
            case .datagram: host.onDatagram(e.data!)
            case .video: host.onVideo(e.data!)
            }
        case .pacer:
            if pacerDueUS == e.t { pacerDueUS = nil }
            pump()
        case .timer:
            if timerDueUS == e.t { timerDueUS = nil }
            onTimer()
        }
    }

    private func arrive(_ e: Event) {
        let p = packets[e.pn]
        oneWayMS.append(Int((nowUS &- p.sentUS) / 1000))
        switch p.kind {
        case .datagram:
            pendingDatagramArrivals -= 1
            if var entry = datagramPayloads[p.item] {
                entry.copies -= 1
                datagramPayloads[p.item] = entry.copies > 0 ? entry : nil
                viewer.onDatagram(entry.data)
            }
            if e.kind == .arriveCopy { return } // (a duplicate isn't acknowledged twice)
        case .control, .video:
            let s = p.kind == .control ? control : video
            if p.kind == .control || p.epoch == videoEpoch {
                if !s.chunkArrived[p.item] {
                    s.chunkArrived[p.item] = true
                    s.received[s.chunkMessage[p.item]] += s.chunkBytes[p.item]
                }
                deliverInOrder(p.kind)
            }
        }
        var up = nowUS &+ meanLatencyUS
        if uplinkModeled {
            acksSent += 1
            guard let t = uplinkSend(bytes: Uplink.ackBytesPerPacket, isAck: true) else {
                ackLost.append(e.pn) // (the next ACK through acknowledges it too)
                return
            }
            up = t
            if !ackLost.isEmpty {
                acksCarried += ackLost.count
                ackCarry[e.pn] = ackLost
                ackLost.removeAll()
            }
        }
        var t = stalled(hostArrival(up))
        t = max(t, lastAckToHostUS)
        lastAckToHostUS = t
        schedule(Event(t: t, seq: 0, kind: .ack, pn: e.pn, data: nil, channel: p.kind))
    }

    private func deliverInOrder(_ kind: Kind) {
        if kind == .video {
            deliverVideoInOrder()
            return
        }
        let s = kind == .control ? control : video
        let epoch = videoEpoch
        while s.nextDeliver < s.size.count, s.received[s.nextDeliver] >= s.size[s.nextDeliver] {
            let i = s.nextDeliver
            let d = s.data[i]
            s.data[i] = Data()
            s.nextDeliver += 1
            if kind == .control {
                viewer.onControl(d)
            } else {
                videoDelayMS.append(Int((nowUS &- s.enqueuedUS[i]) / 1000))
                viewer.onVideo(d)
                if videoEpoch != epoch { return } // (a callback reset the stream)
            }
        }
    }

    /// Video bytes to the Viewer as they arrive in order, a chunk at a time; a message's delay
    /// is taken when its last byte lands.
    private func deliverVideoInOrder() {
        let s = video
        let epoch = videoEpoch
        while s.nextDeliverChunk < s.chunkArrived.count, s.chunkArrived[s.nextDeliverChunk] {
            let c = s.nextDeliverChunk
            s.nextDeliverChunk += 1
            let m = s.chunkMessage[c], off = s.chunkOffset[c], n = s.chunkBytes[c]
            let d = s.data[m]
            let whole = off + n >= s.size[m]
            if whole {
                s.data[m] = Data()
                s.nextDeliver = m + 1
                videoDelayMS.append(Int((nowUS &- s.enqueuedUS[m]) / 1000))
            }
            if n > 0 {
                viewer.onVideo(d.subdata(in: (d.startIndex + off)..<(d.startIndex + off + n)))
                if videoEpoch != epoch { return } // (a callback reset the stream)
            }
        }
    }

    /// `sampleRTT` false: acknowledged by a later packet's ACK (its RTT would include the lost
    /// ACK's wait); `finish` false: more of the same ACK follows (loss detection and sending wait
    /// for its end, `finishAck`). True if it newly acknowledged the packet.
    @discardableResult
    private func acked(_ pn: Int, sampleRTT: Bool = true, finish: Bool = true) -> Bool {
        let p = packets[pn]
        if p.kind == .control || (p.kind == .video && p.epoch == videoEpoch) {
            (p.kind == .control ? control : video).chunkAcked[p.item] = true
        }
        guard p.state == 0 else {
            if p.state == 2 { spuriousLosses += 1 }
            return false
        }
        packets[pn].state = 1
        inFlight -= p.size
        delivered += p.size
        deliveredTimeUS = nowUS
        cc.onAcked(p.size)
        if fixedCwnd == nil { maxCwnd = max(maxCwnd, cc.cwnd) }
        if largestAcked.map({ pn > $0 }) ?? true {
            largestAcked = pn
            if sampleRTT { updateRTT(nowUS &- p.sentUS) }
        }
        firstSentUS = p.sentUS
        let sendElapsed = p.sentUS &- p.firstSentUS
        let ackElapsed = deliveredTimeUS &- p.deliveredTimeUS
        let interval = max(sendElapsed, ackElapsed)
        if interval > 0 && hasRTT {
            cc.onRateSample(bps: Int(UInt64(delivered - p.delivered) * 1_000_000 / interval), minRTTUS: minRTT,
                            appLimited: !p.cwndLimited, delivered: delivered, priorDelivered: p.delivered)
        }
        if finish { finishAck() }
        return true
    }

    /// The end of an ACK that newly acknowledged something.
    private func finishAck() {
        ptoCount = 0
        detectLost()
        pump()
    }

    private func updateRTT(_ latest: UInt64) {
        latestRTT = latest
        if !hasRTT {
            hasRTT = true
            minRTT = latest
            smoothedRTT = latest
            rttVar = latest / 2
        } else {
            minRTT = min(minRTT, latest)
            rttVar = (3 * rttVar + (smoothedRTT > latest ? smoothedRTT - latest : latest - smoothedRTT)) / 4
            smoothedRTT = (7 * smoothedRTT + latest) / 8
        }
        maxSmoothedRTT = max(maxSmoothedRTT, smoothedRTT)
    }

    private func detectLost() {
        lossTimeUS = nil
        guard let largest = largestAcked else { return }
        let delay = max(9 * max(latestRTT, smoothedRTT) / 8, 1000)
        let lostBefore = nowUS > delay ? nowUS - delay : 0
        while firstOutstanding < packets.count && packets[firstOutstanding].state != 0 { firstOutstanding += 1 }
        var i = firstOutstanding
        while i < largest {
            if packets[i].state == 0 {
                if packets[i].sentUS <= lostBefore || largest >= i + 3 {
                    stackLostPackets += 1
                    declareLost(i)
                } else {
                    let t = packets[i].sentUS &+ delay
                    lossTimeUS = min(lossTimeUS ?? t, t)
                }
            }
            i += 1
        }
    }

    private func declareLost(_ pn: Int) {
        let p = packets[pn]
        packets[pn].state = 2
        inFlight -= p.size
        guard p.kind != .datagram else { return } // (not sent again, RFC 9221; it may still land)
        streamPacketsLost += 1
        guard p.kind == .control || p.epoch == videoEpoch else { return }
        let s = p.kind == .control ? control : video
        if !s.chunkAcked[p.item] {
            s.lost(p.item)
            streamRetransmitted += 1
        }
    }

    /// The PTO before backoff: srtt + max(4 rttvar, 1 ms) + max_ack_delay (333 ms before an RTT).
    private var ptoBaseUS: UInt64 {
        (hasRTT ? smoothedRTT + max(4 * rttVar, 1000) : 333_000) + Self.maxAckDelayUS
    }

    private var ptoUS: UInt64 {
        let base = ptoBaseUS
        return min(base << UInt64(min(ptoCount, 16)), max(base, 500_000))
    }

    private func armTimer() {
        var due = lossTimeUS
        if inFlight > 0 {
            let pto = lastAckElicitingUS &+ ptoUS
            due = min(due ?? pto, pto)
        }
        guard let due else { return }
        if timerDueUS.map({ due < $0 }) ?? true {
            timerDueUS = due
            schedule(Event(t: max(due, nowUS), seq: 0, kind: .timer, pn: -1, data: nil, channel: .control))
        }
    }

    private func onTimer() {
        if let t = lossTimeUS, nowUS >= t {
            detectLost()
        } else if inFlight > 0, nowUS >= lastAckElicitingUS &+ ptoUS {
            // PTO: rust/quic sends two probes past the window and declares nothing lost; their
            // ACK then shows what the path dropped, declared lost here at once (and sent again).
            // What a stall or a queue holds stays in flight, the window full: declared lost too, a
            // 1 s stall freed the window every PTO and the model sent ~2 windows into each stall
            // (the pre-Wave 3 model; its spurious losses).
            ptos += 1
            // The probes' ACK also acknowledges what arrived but whose ACKs the path lost
            // (`--loss` Viewer → Host, when no later ACK got through) — once it gets back through
            // the same uplink (`.probeAck`); lost or dropped too, they stay owed and the next PTO
            // tries again. (The probes' way down isn't modeled: their ACK leaves now.)
            if !ackLost.isEmpty {
                acksSent += 1
                if let path = uplinkSend(bytes: Uplink.ackBytesPerPacket, isAck: true) {
                    probeAcks.append(ackLost)
                    ackLost.removeAll()
                    var t = stalled(hostArrival(path))
                    t = max(t, lastAckToHostUS)
                    lastAckToHostUS = t
                    schedule(Event(t: t, seq: 0, kind: .probeAck, pn: probeAcks.count - 1, data: nil, channel: .control))
                }
            }
            let cutoff = nowUS &- ptoUS
            var i = firstOutstanding
            while i < packets.count && packets[i].sentUS <= cutoff {
                if packets[i].state == 0 && packets[i].dropped {
                    stackLostPackets += 1
                    declareLost(i)
                }
                i += 1
            }
            ptoCount += 1
            lastAckElicitingUS = nowUS // (the probes went now: the next PTO counts from them)
        }
        pump()
    }

    // MARK: Event heap (by time, then scheduling order)

    private func schedule(_ e: Event) {
        var e = e
        seq &+= 1
        e.seq = seq
        heap.append(e)
        var i = heap.count - 1
        while i > 0 {
            let parent = (i - 1) / 2
            guard before(heap[i], heap[parent]) else { break }
            heap.swapAt(i, parent)
            i = parent
        }
    }

    private func popEvent() -> Event {
        let top = heap[0]
        let last = heap.removeLast()
        if !heap.isEmpty {
            heap[0] = last
            var i = 0
            while true {
                let l = 2 * i + 1, r = l + 1
                var m = i
                if l < heap.count && before(heap[l], heap[m]) { m = l }
                if r < heap.count && before(heap[r], heap[m]) { m = r }
                guard m != i else { break }
                heap.swapAt(i, m)
                i = m
            }
        }
        return top
    }

    private func before(_ a: Event, _ b: Event) -> Bool { (a.t, a.seq) < (b.t, b.seq) }

    // MARK: Summary

    var modelSummary: String? {
        func pct(_ xs: [Int], _ p: Double) -> String {
            guard !xs.isEmpty else { return "-" }
            let s = xs.sorted()
            return "\(s[min(s.count - 1, Int(Double(s.count) * p))])"
        }
        let packetsSent = datagramPacketsSent + streamPacketsSent
        let drops = bottleneckDroppedDatagrams + bottleneckDroppedStreamPackets
        let lossPct = packetsSent == 0 ? 0 : 100 * Double(drops) / Double(packetsSent)
        return "  quic sender: \(packetsSent) packets (\(streamPacketsSent) stream, \(formatBytes(streamBytesSent)); "
            + "\(datagramPacketsSent) datagram), bottleneck dropped \(drops) "
            + String(format: "(%.1f %%: ", lossPct)
            + "\(bottleneckDroppedStreamPackets) stream, \(bottleneckDroppedDatagrams) datagram)  "
            + "stream packets lost \(streamPacketsLost), sent again \(streamRetransmitted), spurious \(spuriousLosses), PTOs \(ptos)  "
            + "pacer dropped \(pacingDroppedDatagrams)  stack declared lost \(stackLostPackets)\n"
            + "  quic window: " + (fixedCwnd.map { "fixed \(formatBytes($0))" }
                ?? "DeliveryRate end \(formatBytes(cc.cwnd)) max \(formatBytes(maxCwnd)), max_bw "
                + String(format: "%.1f Mbit/s", Double(cc.maxBW * 8) / 1e6) + ", \(cc.filled ? "filled" : "startup")")
            + "  largest burst \(formatBytes(maxBurst))  srtt end \(smoothedRTT / 1000) ms max \(maxSmoothedRTT / 1000) ms, min rtt \(minRTT / 1000) ms"
            + (hostPowerSave != nil ? "  host power-save wakes \(hostPowerSaveWakes)" : "")
            + (stackPacer.map { String(format: "  stack pacer: rate end %.1f Mbit/s, burst ", Double($0.rate * 8) / 1e6) + formatBytes($0.burst) } ?? "")
            + "\n  one-way packet delay (ms): p50 \(pct(oneWayMS, 0.5)) p95 \(pct(oneWayMS, 0.95)) max \(pct(oneWayMS, 1))  "
            + "video message delay, handed to delivered (ms): p50 \(pct(videoDelayMS, 0.5)) p95 \(pct(videoDelayMS, 0.95)) max \(pct(videoDelayMS, 1)) (\(videoDelayMS.count) messages)"
            + (stalls.map { "\n  path " + $0.summary } ?? "")
            + (steps.map { "\n  " + $0.summary } ?? "")
            + (thinBurstLog.map { "\n" + $0.summary(nowUS: nowUS) } ?? "")
            + pathSummary
    }

    /// `--loss` / `--burst-loss` and `--uplink-*`: what the path lost and the Viewer → Host
    /// direction ("" without them).
    private var pathSummary: String {
        func pct(_ xs: [Int], _ p: Double) -> String {
            guard !xs.isEmpty else { return "-" }
            let s = xs.sorted()
            return "\(s[min(s.count - 1, Int(Double(s.count) * p))])"
        }
        var s = ""
        if let pathLoss {
            s += "\n  path loss (" + pathLoss.summary + "):"
            if let d = downLoss {
                s += " host → viewer " + d.summary(of: "packets past the bottleneck")
                    + ": \(pathLostStreamPackets) stream, \(pathLostDatagrams) datagram"
            }
            if let u = upLoss {
                s += (downLoss == nil ? " " : "  ") + "viewer → host " + u.summary(of: "packets")
                    + ": ACKs \(acksLost) of \(acksSent), control packets \(upControlLost) of \(upControlPackets)"
            }
        }
        guard uplinkModeled else { return s }
        s += "\n  viewer → host: "
        if let up = uplink, let upRate = up.bytesPerSecond {
            let q = upQueueUS.map { Int($0 / 1000) }
            s += String(format: "%.2f Mbit/s, buffer ", Double(upRate) * 8 / 1e6) + formatBytes(up.bufferBytes)
                + ", queue (ms) p95 \(pct(q, 0.95)) max \(pct(q, 1)), dropped \(upBottleneckDroppedAcks) ACKs \(upBottleneckDroppedControl) control packets"
        } else {
            s += "no bottleneck"
        }
        s += uplink?.latencyUS.map { ", one-way \($0.lo / 1000)-\($0.hi / 1000) ms" } ?? ", one-way \(meanLatencyUS / 1000) ms (--latency's midpoint)"
        s += "  ACKs lost and acknowledged by a later ACK \(acksCarried), by a PTO's probes \(acksCarriedByPTO)"
            + "  control packets sent again \(upControlResent), messages held up \(upHeldMessageMS.count)"
            + (upHeldMessageMS.isEmpty ? "" : " (sent → handed the host, ms: p50 \(pct(upHeldMessageMS, 0.5)) max \(pct(upHeldMessageMS, 1)))")
        return s
    }
}
