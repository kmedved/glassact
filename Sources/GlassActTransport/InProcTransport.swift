public import Foundation

/// Seeded fault model for `InProcLink` (§6). All tests that involve loss use
/// fixed seeds; the same seed and send schedule reproduce the same delivery
/// sequence exactly.
public struct FaultConfig: Sendable {
    /// Datagram drop probability, per mille (0–1000).
    public var dropPermille = 0
    /// Datagram duplication probability, per mille.
    public var dupPermille = 0
    /// Probability a datagram gets extra reorder latency, per mille.
    public var reorderPermille = 0
    public var reorderExtraMaxUS: UInt64 = 30_000
    /// Uniform per-datagram latency range. Control uses the midpoint, FIFO.
    public var latencyMinUS: UInt64 = 0
    public var latencyMaxUS: UInt64 = 0
    /// Wi-Fi power save on the viewer's downlink (host → viewer: datagrams,
    /// video and control alike): once nothing has reached the viewer for
    /// `powerSaveIdleUS`, its radio sleeps, and the next packet for it waits
    /// at the access point until it wakes, a uniform `powerSaveWakeMinUS`–
    /// `powerSaveWakeMaxUS` later; everything that arrives meanwhile goes
    /// with it. An idle path's latency swings while a busy one stays fast:
    /// a jittery LAN with no bottleneck. The modeled transport RTT
    /// (`InProcTransport.transportRTT`) sees the wait. 0: off. Its own RNG
    /// stream (from `seed`), so the other faults' sequences don't move.
    public var powerSaveWakeMinUS: UInt64 = 0
    public var powerSaveWakeMaxUS: UInt64 = 0
    public var powerSaveIdleUS: UInt64 = 50_000
    public var seed: UInt64 = 1

    public init() {}
    public static let none = FaultConfig()
}

struct SeededRNG {
    var state: UInt64

    init(seed: UInt64) {
        state = seed == 0 ? 0x9E37_79B9_7F4A_7C15 : seed
    }

    mutating func next() -> UInt64 {
        state &+= 0x9E37_79B9_7F4A_7C15
        var z = state
        z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
        z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
        return z ^ (z >> 31)
    }

    mutating func permille() -> Int {
        Int(next() % 1000)
    }

    mutating func uniform(_ lo: UInt64, _ hi: UInt64) -> UInt64 {
        hi > lo ? lo &+ next() % (hi &- lo &+ 1) : lo
    }
}

/// One endpoint of an `InProcLink`. Delivery callbacks fire synchronously
/// inside `InProcLink.advance(toUS:)` on the caller's thread — the whole rig
/// is single-threaded and driven by virtual time for determinism.
public final class InProcTransport: GlassActTransport, @unchecked Sendable {
    public var maxDatagramSize: Int { 1452 }
    /// Video not yet in the network: without a bottleneck delivery inside
    /// `advance` is synchronous and nothing ever sits queued; with one, the
    /// host's video waits for room in the bottleneck (`InProcLink.Bottleneck`).
    public var videoBacklogBytes: Int {
        guard isA, let link else { return 0 }
        return max(link.videoSendBufferBytes, link.heldVideoBacklogBytes)
    }
    public var onControl: (Data) -> Void = { _ in }
    public var onDatagram: (Data) -> Void = { _ in }
    public var onVideo: (Data) -> Void = { _ in }
    public var onState: (TransportState) -> Void = { _ in }
    /// Viewer side: the host abandoned its video stream (`restartVideoStream`), delivered in
    /// order with the video channel, as QUICTransport's `onVideoReset` reports the reset or
    /// the new stream. (A lost stream, `InProcLink.dropVideoInFlight`, still tells no one.)
    public var onVideoReset: () -> Void = {}

    weak var link: InProcLink?
    let isA: Bool
    /// Lifecycle, like QUICTransport's contract: `.ready` at most once, then
    /// exactly one terminal state (`.cancelled` locally, `.failed` when the
    /// peer or the link ended it).
    public private(set) var state: TransportState = .connecting

    init(isA: Bool) {
        self.isA = isA
    }

    func emit(_ next: TransportState) {
        switch (state, next) {
        case (.connecting, .ready), (.connecting, .failed), (.connecting, .cancelled),
             (.ready, .failed), (.ready, .cancelled):
            state = next
            onState(next)
        default:
            break // after a terminal state nothing more is reported
        }
    }

    /// Ends the session: this side reports `.cancelled`, the peer `.failed`
    /// (a QUIC close), and nothing more is delivered either way.
    public func cancel() {
        link?.sever(cancelledByA: isA)
    }

    public func sendControl(_ data: Data) {
        link?.enqueueControl(fromA: isA, data)
    }

    public func sendDatagram(_ data: Data) {
        link?.enqueueDatagram(fromA: isA, data)
    }

    public func sendVideo(_ data: Data) {
        link?.enqueueVideo(fromA: isA, data)
    }

    /// Pacing is modeled only when the link has a bottleneck (host → viewer),
    /// so every other test gets instant, unpaced datagrams.
    public var pacesDatagrams: Bool { isA && link?.bottleneck != nil }
    public var queuedDatagramBytes: Int { isA ? link?.pacerQueuedBytes ?? 0 : 0 }
    public func setDatagramPaceRate(bytesPerSecond: Int) {
        if isA { link?.paceRate = max(DatagramPacing.minBytesPerSecond, bytesPerSecond) }
    }
    /// The host's QUIC RTT view, modeled only with a bottleneck.
    public var transportRTT: (smoothedUS: UInt64, minUS: UInt64)? { isA ? link?.modeledRTT : nil }
    /// Host: video waiting for the bottleneck plus video on its way (delivered is acknowledged).
    public var videoUnackedBytes: Int? {
        guard isA, let link else { return nil }
        return link.videoSendBufferBytes + link.videoInFlightToBBytes
    }
    /// Host: `InProcLink.restartVideo`.
    public func restartVideoStream() -> Bool {
        guard isA, let link else { return false }
        return link.restartVideo()
    }
    /// When the modeled pacer released the datagram (with a bottleneck).
    public func datagramHandoffUS(index: UInt64) -> UInt64? { isA ? link?.handoffLog.handoffUS(index: index) : nil }
}

/// In-process pair of transports joined by a virtual-time event queue with
/// deterministic seeded fault injection on the datagram path (§6). Control is
/// reliable and ordered: fixed latency, never dropped, FIFO per direction.
public final class InProcLink: @unchecked Sendable {
    /// Host side by convention.
    public let a: InProcTransport
    /// Viewer side by convention.
    public let b: InProcTransport

    enum Channel { case control, datagram, video, videoReset }

    private struct Event {
        var deliverUS: UInt64
        var seq: UInt64
        var channel: Channel
        var toA: Bool
        var data: Data
        /// Video: this event ends its message (behind a bottleneck a message's
        /// bytes arrive in packet-sized pieces, `pumpVideo`).
        var last = true
    }

    /// Mutable so tests can change link conditions MID-RUN (e.g. severe →
    /// healthy for auto-scale recovery); sampled per send, RNG unaffected.
    public var faults: FaultConfig
    public private(set) var nowUS: UInt64 = 0
    public private(set) var droppedDatagrams = 0
    public private(set) var duplicatedDatagrams = 0
    public private(set) var deliveredDatagrams = 0

    // MARK: Lifecycle faults (session-logic tests)

    /// Everything sent in that direction vanishes silently — no state
    /// change on either side (a half-open path: sleeping host, dead NAT
    /// binding, crashed process whose socket the OS hasn't closed).
    public var silenceAToB = false
    public var silenceBToA = false
    public private(set) var severed = false
    /// The host's video send buffer reads at least this many bytes (`videoBacklogBytes`): a
    /// backlog the host's video send gate refuses a frame on, with nothing actually waiting.
    public var heldVideoBacklogBytes = 0

    /// Both transports report `.ready` (the rig's "handshake done").
    public func establish() {
        guard !severed else { return }
        a.emit(.ready)
        b.emit(.ready)
    }

    /// The path dies abruptly: both sides report `.failed`, pending
    /// deliveries are discarded, later sends go nowhere.
    public func sever() {
        guard !severed else { return }
        severed = true
        pending.removeAll()
        videoSendQueue.removeAll()
        videoSendBufferBytes = 0
        videoInFlightToBBytes = 0
        a.emit(.failed)
        b.emit(.failed)
    }

    func sever(cancelledByA: Bool) {
        guard !severed else { return }
        severed = true
        pending.removeAll()
        videoSendQueue.removeAll()
        videoSendBufferBytes = 0
        videoInFlightToBBytes = 0
        (cancelledByA ? a : b).emit(.cancelled)
        (cancelledByA ? b : a).emit(.failed)
    }

    /// The video stream fails, as QUICTransport's can mid-session: host →
    /// viewer video still in flight or waiting for the bottleneck is lost;
    /// later sends go out on its replacement. Neither side is told: the
    /// caller tells each one (`ViewerEngine.resetVideoStream`,
    /// `HostEngine.videoChannelReset`), as QUICTransport's `onVideoReset`
    /// would, when it chooses. Returns the messages lost (one whose first
    /// bytes already arrived included: the viewer must drop that start).
    @discardableResult
    public func dropVideoInFlight() -> Int {
        let lost = pending.reduce(0) { $0 + ($1.channel == .video && !$1.toA && $1.last ? 1 : 0) } + videoSendQueue.count
        pending.removeAll { $0.channel == .video && !$0.toA }
        videoSendQueue.removeAll()
        videoSendBufferBytes = 0
        videoInFlightToBBytes = 0
        return lost
    }

    /// Host → viewer video on its way (in `pending`), bytes.
    private(set) var videoInFlightToBBytes = 0
    /// Host video stream restarts (`InProcTransport.restartVideoStream`).
    public private(set) var videoRestarts = 0
    /// Restarts still allowed (`restartVideo`); nil: any number. QUICTransport allows
    /// `maxVideoStreamRestarts` a connection and then refuses.
    public var videoRestartsLeft: Int?

    /// The host abandons its video stream (`InProcTransport.restartVideoStream`), as
    /// QUICTransport's restart resets it: video still waiting for the bottleneck or on its way
    /// is gone, and the viewer is told (`onVideoReset`) at the latency the video channel has,
    /// ahead of anything sent after. Sends from now on don't queue behind the old stream's
    /// deliveries (the bottleneck still holds whatever had entered it). Not while severed or
    /// silenced, nor once `videoRestartsLeft` runs out.
    func restartVideo() -> Bool {
        guard !blocked(fromA: true), (videoRestartsLeft ?? 1) > 0 else { return false }
        videoRestartsLeft = videoRestartsLeft.map { $0 - 1 }
        videoRestarts += 1
        pending.removeAll { $0.channel == .video && !$0.toA }
        videoInFlightToBBytes = 0
        videoSendQueue.removeAll()
        videoSendBufferBytes = 0
        let latency = (faults.latencyMinUS + faults.latencyMaxUS) / 2
        let deliver = powerSaveDeliver(nowUS &+ latency)
        lastVideoDeliverToB = deliver
        seqNo &+= 1
        pending.append(Event(deliverUS: deliver, seq: seqNo, channel: .videoReset, toA: false, data: Data()))
        return true
    }

    /// The path to the viewer stalls until `untilUS` (a Wi-Fi outage its reliable streams ride
    /// out), with a bottleneck only: what is on its way to the viewer arrives that much later,
    /// in order, and the bottleneck holds what it has until then, so video sent meanwhile waits
    /// in the send buffer (`videoBacklogBytes`) for room, and datagrams that don't fit are
    /// dropped. Afterwards it all drains at the bottleneck's rate. Nothing reliable is lost.
    /// (Nothing leaves the bottleneck until then, so it has no more room at the stall's end
    /// than at its start: `bottleneckBacklogBytes` reads it as of `stallEndUS`. Read as of
    /// now, its room grew at its rate through the stall, admitting video that should have
    /// waited — a sender that saw its bytes leave mid-outage.)
    public func stallPath(untilUS: UInt64) {
        guard bottleneck != nil, untilUS > nowUS else { return }
        let d = untilUS - nowUS
        for i in pending.indices where !pending[i].toA && pending[i].deliverUS > nowUS {
            pending[i].deliverUS &+= d
        }
        stallEndUS = max(stallEndUS, untilUS)
        bottleneckFreeUS = max(bottleneckFreeUS, nowUS) &+ d
        if lastVideoDeliverToB > nowUS { lastVideoDeliverToB &+= d }
        if lastControlDeliverToB > nowUS { lastControlDeliverToB &+= d }
        pumpVideo()
    }

    /// True if a send from this side must be dropped (severed or silenced).
    private func blocked(fromA: Bool) -> Bool {
        severed || (fromA ? silenceAToB : silenceBToA)
    }

    /// A receiver that drains host → viewer datagrams at `bytesPerSecond`
    /// through a `bufferBytes` queue (the viewer's UDP receive buffer, or a
    /// bottleneck link) — overflow drops. With one set, the host side also
    /// paces like QUICTransport: a GCRA token bucket at `paceRate` with a
    /// `DatagramPacing.burstBytes(bytesPerSecond:)` instant burst (the same
    /// ~5 ms of the pace, 32–256 KB). Virtual time, deterministic.
    ///
    /// The host's control and video streams share the same FIFO (one path
    /// out of the host's network). They are reliable, so they never drop:
    /// control joins the queue whatever its depth (it is small), and video
    /// waits in a send buffer — `videoBacklogBytes` — until the bottleneck
    /// has room for its next packet. Their queueing feeds `transportRTT`,
    /// QUIC's smoothed and minimum RTT.
    ///
    /// Deviations from QUICTransport: the video stream's congestion window
    /// is the whole buffer (a loss-based controller on a deep buffer that
    /// never drops a stream packet, so the worst case for standing queue),
    /// and the RTT is sampled per send rather than from Network.framework's
    /// periodic data-transfer reports.
    public struct Bottleneck: Sendable {
        public var bytesPerSecond: Int
        public var bufferBytes: Int
        public init(bytesPerSecond: Int, bufferBytes: Int) {
            self.bytesPerSecond = bytesPerSecond
            self.bufferBytes = bufferBytes
        }
    }
    public var bottleneck: Bottleneck?
    public internal(set) var paceRate = DatagramPacing.bytesPerSecond
    public private(set) var bottleneckDroppedDatagrams = 0
    private var paceTATUS: UInt64 = 0 // GCRA theoretical arrival time
    /// Datagrams the host side has been handed, and when the pacer released
    /// each (`datagramHandoffUS`).
    private var datagramsFromA: UInt64 = 0
    var handoffLog = DatagramHandoffLog()
    private var bottleneckFreeUS: UInt64 = 0
    /// Host video waiting for room in the bottleneck, oldest first, with
    /// the bytes of each not yet admitted.
    private var videoSendQueue: [(data: Data, unadmitted: Int)] = []
    private(set) var videoSendBufferBytes = 0
    private var nextVideoAdmitUS: UInt64 = 0
    /// Video enters the bottleneck a packet at a time.
    static let videoPacketBytes = 1200
    private var rttSampled = false
    private var rttSmoothedUS: UInt64 = 0
    private var rttMinUS: UInt64 = 0
    var modeledRTT: (smoothedUS: UInt64, minUS: UInt64)? {
        (bottleneck != nil || powerSaves) && rttSampled ? (rttSmoothedUS, rttMinUS) : nil
    }

    // Wi-Fi power save (`FaultConfig.powerSaveWakeMinUS`).
    private var powerSaveRNG: SeededRNG
    private var stationAwakeUntilUS: UInt64 = 0
    private var stationWakeUS: UInt64 = 0
    private var powerSaves: Bool { faults.powerSaveWakeMaxUS > 0 }
    /// Wakes the modeled station made (each held what arrived while it slept).
    public private(set) var powerSaveWakes = 0

    /// When a host → viewer packet that reaches the viewer's access point
    /// at `arriveUS` is delivered: with a wake pending, at that wake; at once
    /// while the station is awake; else at a new wake.
    private func powerSaveDeliver(_ arriveUS: UInt64) -> UInt64 {
        guard powerSaves else { return arriveUS }
        var deliver = arriveUS
        if stationWakeUS > arriveUS {
            deliver = stationWakeUS
        } else if arriveUS > stationAwakeUntilUS {
            stationWakeUS = arriveUS &+ powerSaveRNG.uniform(faults.powerSaveWakeMinUS, faults.powerSaveWakeMaxUS)
            powerSaveWakes += 1
            deliver = stationWakeUS
        }
        stationAwakeUntilUS = max(stationAwakeUntilUS, deliver &+ faults.powerSaveIdleUS)
        return deliver
    }

    private func noteRTT(_ sample: UInt64) {
        if rttSampled {
            rttSmoothedUS = (rttSmoothedUS &* 7 &+ sample) / 8
            rttMinUS = min(rttMinUS, sample)
        } else {
            rttSampled = true
            rttSmoothedUS = sample
            rttMinUS = sample
        }
    }

    /// With power save, a reliable host → viewer send's RTT sample, once its
    /// delivery is known: there and back (the reply at control's latency).
    private func notePowerSaveRTT(deliverUS: UInt64) {
        guard powerSaves else { return }
        noteRTT((deliverUS > nowUS ? deliverUS - nowUS : 0) &+ (faults.latencyMinUS + faults.latencyMaxUS) / 2)
    }
    /// Time the modeled bottleneck still needs to drain what it holds (its
    /// queueing delay right now; 0 when idle or unmodeled).
    public var bottleneckBacklogUS: UInt64 { bottleneckFreeUS > nowUS ? bottleneckFreeUS - nowUS : 0 }
    /// Bytes the modeled pacer has accepted but not yet released.
    var pacerQueuedBytes: Int {
        let burstUS = UInt64(DatagramPacing.burstBytes(bytesPerSecond: paceRate)) * 1_000_000 / UInt64(paceRate)
        guard paceTATUS > nowUS &+ burstUS else { return 0 }
        return Int((paceTATUS - nowUS - burstUS) * UInt64(paceRate) / 1_000_000)
    }

    private var pending: [Event] = []
    private var seqNo: UInt64 = 0
    private var rng: SeededRNG
    private var lastControlDeliverToA: UInt64 = 0
    private var lastControlDeliverToB: UInt64 = 0
    // The video channel is ordered within itself but NOT relative to control —
    // exactly two independent QUIC streams.
    private var lastVideoDeliverToA: UInt64 = 0
    private var lastVideoDeliverToB: UInt64 = 0

    public var pendingEventCount: Int { pending.count }

    public var pendingDatagramCount: Int {
        pending.reduce(0) { $0 + ($1.channel == .datagram ? 1 : 0) }
    }

    /// Video-channel messages still in flight (a STOP's reveal bitmap can be
    /// the last thing a settle is waiting on — no batch tracks it): one whose
    /// last piece hasn't arrived counts once.
    public var pendingVideoCount: Int {
        pending.reduce(0) { $0 + (($1.channel == .video && $1.last) || $1.channel == .videoReset ? 1 : 0) }
            + videoSendQueue.count
    }

    public init(faults: FaultConfig = .none) {
        self.faults = faults
        rng = SeededRNG(seed: faults.seed)
        powerSaveRNG = SeededRNG(seed: faults.seed ^ 0x5057_5253_4156_4531)
        a = InProcTransport(isA: true)
        b = InProcTransport(isA: false)
        a.link = self
        b.link = self
    }

    func enqueueControl(fromA: Bool, _ data: Data) {
        guard !blocked(fromA: fromA) else { return }
        let latency = (faults.latencyMinUS + faults.latencyMaxUS) / 2
        var departUS = nowUS
        if fromA, let bottleneck { departUS = bottleneckAdmit(data.count, bottleneck) }
        var deliver = departUS &+ latency
        if fromA {
            deliver = max(powerSaveDeliver(deliver), lastControlDeliverToB)
            lastControlDeliverToB = deliver
            notePowerSaveRTT(deliverUS: deliver)
        } else {
            deliver = max(deliver, lastControlDeliverToA)
            lastControlDeliverToA = deliver
        }
        seqNo &+= 1
        pending.append(Event(deliverUS: deliver, seq: seqNo, channel: .control, toA: !fromA, data: data))
    }

    /// Reliable, ordered, never dropped — same latency model as control but an
    /// independent FIFO (its own stream).
    func enqueueVideo(fromA: Bool, _ data: Data) {
        guard !blocked(fromA: fromA) else { return }
        if fromA, bottleneck != nil {
            videoSendQueue.append((data, data.count))
            videoSendBufferBytes += data.count
            pumpVideo()
            return
        }
        let latency = (faults.latencyMinUS + faults.latencyMaxUS) / 2
        var deliver = nowUS &+ latency
        if fromA {
            deliver = max(powerSaveDeliver(deliver), lastVideoDeliverToB)
            lastVideoDeliverToB = deliver
            notePowerSaveRTT(deliverUS: deliver)
        } else {
            deliver = max(deliver, lastVideoDeliverToA)
            lastVideoDeliverToA = deliver
        }
        seqNo &+= 1
        if fromA { videoInFlightToBBytes += data.count }
        pending.append(Event(deliverUS: deliver, seq: seqNo, channel: .video, toA: !fromA, data: data))
    }

    /// Bytes the bottleneck holds at `t` (through a stall, what it held when the stall began:
    /// none of it leaves until `stallEndUS`).
    private func bottleneckBacklogBytes(at t: UInt64, _ b: Bottleneck) -> Int {
        let from = max(t, stallEndUS)
        let us = bottleneckFreeUS > from ? bottleneckFreeUS - from : 0
        return Int(us * UInt64(b.bytesPerSecond) / 1_000_000)
    }
    /// The end of the last `stallPath`.
    private var stallEndUS: UInt64 = 0

    /// Puts `bytes` of a reliable stream into the bottleneck now; returns when
    /// they have left it. The queue ahead of them is this send's RTT sample.
    private func bottleneckAdmit(_ bytes: Int, _ b: Bottleneck) -> UInt64 {
        let aheadUS = bottleneckFreeUS > nowUS ? bottleneckFreeUS - nowUS : 0
        // (with power save, the caller samples once the delivery is known)
        if !powerSaves { noteRTT(faults.latencyMinUS &+ faults.latencyMaxUS &+ aheadUS) } // 2 × one way + queue
        bottleneckFreeUS = max(nowUS, bottleneckFreeUS) &+ UInt64(bytes) * 1_000_000 / UInt64(b.bytesPerSecond)
        return bottleneckFreeUS
    }

    /// Moves queued host video into the bottleneck while it has room.
    /// Otherwise notes when the next packet will fit (`advance` pumps again
    /// then). What enters reaches the viewer a packet
    /// (`videoPacketBytes`) at a time, each as its last byte leaves the
    /// bottleneck, as QUIC hands a stream's bytes up as they arrive: a
    /// message's first byte lands its own bytes over the link's rate ahead of
    /// its last, which lands when it did whole (Wave 9.1). The bytes are the
    /// same, in order; only where a delivery splits them moves.
    private func pumpVideo() {
        let latency = (faults.latencyMinUS + faults.latencyMaxUS) / 2
        guard let b = bottleneck else {
            // The bottleneck was lifted with video still waiting for it:
            // all of it goes now (else `advance` waits forever for room) —
            // of a message partly admitted, what it hadn't yet.
            for queued in videoSendQueue {
                let deliver = max(powerSaveDeliver(nowUS &+ latency), lastVideoDeliverToB)
                lastVideoDeliverToB = deliver
                seqNo &+= 1
                videoInFlightToBBytes += queued.unadmitted
                let data = queued.unadmitted == queued.data.count ? queued.data
                    : queued.data.subdata(in: (queued.data.endIndex - queued.unadmitted)..<queued.data.endIndex)
                pending.append(Event(deliverUS: deliver, seq: seqNo, channel: .video, toA: false, data: data))
            }
            videoSendQueue.removeAll()
            videoSendBufferBytes = 0
            return
        }
        while !videoSendQueue.isEmpty {
            let room = b.bufferBytes - bottleneckBacklogBytes(at: nowUS, b)
            let need = min(Self.videoPacketBytes, videoSendQueue[0].unadmitted)
            guard room >= need else {
                let waitUS = UInt64(need - room) * 1_000_000 / UInt64(b.bytesPerSecond)
                nextVideoAdmitUS = nowUS &+ max(1, waitUS)
                return
            }
            let take = min(room, videoSendQueue[0].unadmitted)
            let enterUS = max(nowUS, bottleneckFreeUS)
            let departUS = bottleneckAdmit(take, b)
            let data = videoSendQueue[0].data
            let start = data.endIndex - videoSendQueue[0].unadmitted
            videoSendQueue[0].unadmitted -= take
            videoSendBufferBytes -= take
            let whole = videoSendQueue[0].unadmitted == 0
            if whole { videoSendQueue.removeFirst() }
            var sent = 0
            while sent < take {
                let n = min(Self.videoPacketBytes, take - sent)
                sent += n
                let last = whole && sent == take
                // (the take's last piece leaves at `departUS`, as the whole take did)
                let leavesUS = enterUS &+ UInt64(sent) * 1_000_000 / UInt64(b.bytesPerSecond)
                assert(sent < take || leavesUS == departUS)
                let deliver = max(powerSaveDeliver(leavesUS &+ latency), lastVideoDeliverToB)
                lastVideoDeliverToB = deliver
                if last { notePowerSaveRTT(deliverUS: deliver) }
                seqNo &+= 1
                videoInFlightToBBytes += n
                let piece = n == data.count ? data : data.subdata(in: (start + sent - n)..<(start + sent))
                pending.append(Event(deliverUS: deliver, seq: seqNo, channel: .video, toA: false, data: piece, last: last))
            }
        }
    }

    func enqueueDatagram(fromA: Bool, _ data: Data) {
        let index = datagramsFromA
        if fromA { datagramsFromA &+= 1 }
        guard !blocked(fromA: fromA) else { return }
        var departUS = nowUS
        if fromA && bottleneck == nil { handoffLog.record(first: index, last: index, atUS: nowUS) }
        if fromA, let bottleneck {
            // Pacer (GCRA): released at once while within the burst window.
            let costUS = UInt64(data.count) * 1_000_000 / UInt64(paceRate)
            let burstUS = UInt64(DatagramPacing.burstBytes(bytesPerSecond: paceRate)) * 1_000_000 / UInt64(paceRate)
            paceTATUS = max(paceTATUS, nowUS)
            let sendUS = max(nowUS, paceTATUS > burstUS ? paceTATUS - burstUS : 0)
            paceTATUS &+= costUS
            handoffLog.record(first: index, last: index, atUS: sendUS)
            // Receiver/bottleneck FIFO: drop what doesn't fit its buffer.
            let backlogBytes = bottleneckBacklogBytes(at: sendUS, bottleneck)
            guard backlogBytes + data.count <= bottleneck.bufferBytes else {
                bottleneckDroppedDatagrams += 1
                return
            }
            bottleneckFreeUS = max(sendUS, bottleneckFreeUS)
                &+ UInt64(data.count) * 1_000_000 / UInt64(bottleneck.bytesPerSecond)
            departUS = bottleneckFreeUS
        }
        if faults.dropPermille > 0 && rng.permille() < faults.dropPermille {
            droppedDatagrams += 1
            return
        }
        var copies = 1
        if faults.dupPermille > 0 && rng.permille() < faults.dupPermille {
            copies = 2
            duplicatedDatagrams += 1
        }
        for _ in 0..<copies {
            var deliver = departUS &+ rng.uniform(faults.latencyMinUS, faults.latencyMaxUS)
            if faults.reorderPermille > 0 && rng.permille() < faults.reorderPermille {
                deliver &+= rng.uniform(0, faults.reorderExtraMaxUS)
            }
            if fromA { deliver = powerSaveDeliver(deliver) }
            seqNo &+= 1
            pending.append(Event(deliverUS: deliver, seq: seqNo, channel: .datagram, toA: !fromA, data: data))
        }
    }

    /// Advances virtual time to `toUS`, delivering every due event in
    /// deterministic (deliverUS, enqueue-order) order. Deliveries may enqueue
    /// new events (e.g. an ACK in response to a datagram); the outer loop
    /// picks those up if they fall due within this advance. Batch extraction +
    /// sort keeps large in-flight queues (heavy traces) O(k log k) per step
    /// while preserving exactly the order the per-event min-scan produced.
    public func advance(toUS: UInt64) {
        // Host video waiting on the bottleneck enters it as room frees up,
        // interleaved with deliveries in time order.
        while !severed, !videoSendQueue.isEmpty, nextVideoAdmitUS <= toUS {
            deliverDue(upTo: nextVideoAdmitUS)
            nowUS = max(nowUS, nextVideoAdmitUS)
            pumpVideo()
        }
        deliverDue(upTo: toUS)
        nowUS = max(nowUS, toUS)
    }

    private func deliverDue(upTo toUS: UInt64) {
        while true {
            var due: [Event] = []
            due.reserveCapacity(64)
            var kept = 0
            for i in 0..<pending.count {
                if pending[i].deliverUS <= toUS {
                    due.append(pending[i])
                } else {
                    pending[kept] = pending[i]
                    kept += 1
                }
            }
            pending.removeLast(pending.count - kept)
            guard !due.isEmpty else { break }
            due.sort { ($0.deliverUS, $0.seq) < ($1.deliverUS, $1.seq) }
            for event in due {
                guard !severed else { break } // a callback ended the session
                nowUS = max(nowUS, event.deliverUS)
                let target = event.toA ? a : b
                switch event.channel {
                case .control:
                    target.onControl(event.data)
                case .video:
                    if !event.toA { videoInFlightToBBytes -= event.data.count }
                    target.onVideo(event.data)
                case .videoReset:
                    target.onVideoReset()
                case .datagram:
                    deliveredDatagrams += 1
                    target.onDatagram(event.data)
                }
            }
        }
    }
}
