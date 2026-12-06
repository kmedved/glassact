/// The tile path's send-rate policy: follow the link, or never exceed a cap.
public enum RateLimit: Equatable, Sendable {
    /// Send as fast as the path delivers without building a queue.
    case auto
    /// Never exceed this average rate (bytes/s) — a bandwidth budget.
    case capped(bytesPerSecond: Int)

    /// "Limit to N Mbit/s".
    public static func megabits(_ mbit: Int) -> RateLimit {
        .capped(bytesPerSecond: mbit * 125_000)
    }
}

/// Global tile-record send governor (§4.9): a token bucket whose refill rate
/// is the tile path's average send rate. The bucket absorbs bursts in
/// proportion to that rate, up to a full-screen change on a fast path;
/// the transport paces each burst onto the wire
/// (`DatagramPacing`, `PaceController`).
///
/// Admission happens where tiles qualify (HostEngine.encodeTick): a tile
/// that finds the budget spent is NOT queued — it simply fails to qualify
/// this tick and re-qualifies next tick against the CURRENT frame, so
/// overload degrades temporal resolution, never freshness.
///
/// The rate (`RateLimit.auto`) follows the path: a fixed 2.8 MB/s rate
/// (even boosted ×3 on a prompt path) would cap every LAN session — a 17 MB
/// full-screen change would take 1–5 s to settle on loopback. Auto starts
/// low (slow start, below) and then:
///  - grows ×1.25 while the governor is actually limiting (tiles deferred)
///    and the path shows no queue (< 20 ms over its baseline);
///  - drops to 0.9 × the measured delivery rate once a queue builds
///    (> 60 ms) — the bottleneck's own rate is what it just delivered
///    (below: app-limited, it holds unless it's feeding the queue);
///  - halves under a severe queue (> 200 ms) so it drains.
/// "Queue" is STANDING path delay: the minimum path delay (a confirmed
/// datagram's ACK time minus its estimated departure from the transport's
/// pacer) over the last ~200–400 ms, above its 10–20 s minimum. On a long
/// path the handshake seeds that minimum before tiles can queue. A short-
/// window minimum rejects jitter — if even the fastest recent datagram was
/// late, a queue stands; a mean would read 20–80 ms of random latency as
/// 30–60 ms of "queue" and collapse the rate. The per-batch ACK delay can't serve
/// either: measured from hand-off, it grows with our own pacing of a big
/// batch.
/// Encode headroom bounds it too: every byte admitted is a tile encoded,
/// and on a fast link an unbounded Auto stops subsampling heavy churn — an
/// encode-only replay of a 5K scroll trace would send 359–392 MB instead of
/// 55 MB, needing 3–14 cores of encode time. Growth requires encode duty
/// (encode time / capture interval, measured only when the host injects a
/// timer) under 50 %; above 75 % the rate shrinks ×0.85 per decision even
/// without a network signal, but not below `encodeBoundFloor` (2.8 MB/s).
/// Loss is a signal too (e.g. plane Wi-Fi): once a deep buffer holds
/// seconds of datagrams, every ACK lands after its batch timed out
/// (timeouts follow PING SRTT, which rides the uncongested control
/// connection) and is ignored — the delay signal goes silent at exactly
/// the worst moment and, on delay alone, the rate would never move. A
/// sizable batch that times out mostly unconfirmed halves the rate (at most
/// once per `lossHoldUS`), path sample or not.
/// Floor 32 KB/s (256 kbps) and a bucket of a quarter-second of the rate,
/// with room for at least one RAW tile (16 KB). A 64 KB minimum burst alone
/// takes 1.75 s on a 0.3 Mbit/s link. A 1 MB/s floor and fixed 16 MB burst
/// would sit 4× above a 2 Mbps link.
/// Delivery rate only bounds the rate when the governor was limiting: an
/// app-limited sender's delivery rate is just what it sent (draining to it
/// would spiral the rate to the floor). So it's measured only over the
/// governor's limited stretch, the last second at most
/// (`limitedDeliveryRate`), never over a ring of samples that can span
/// minutes of a quiet screen (#143). App-limited, a building queue backs
/// off gently (×0.9) only while the host delivered at least half the rate
/// in the last second; under that the queue isn't ours and the rate holds.
/// The tester's jittery LAN (#143) cut per reading and sat at 0.0–0.2 MB/s
/// for minutes.
///
/// Stored inline in `HostEngine` and confined to its encode queue.
struct SendGovernor {
    /// ACK-delay threshold (send → first confirmation, queue included).
    /// Not the governor's signal (that is standing path delay, above); it
    /// drives auto-scale, which wants the delay the user actually
    /// experiences.
    static let severeAckDelayUS: UInt64 = 700_000
    /// 16 MB, not 2 MB: measured at 5K, a single full-screen transition is
    /// 10–25 MB coded — a 2 MB bucket would turn every window switch into a
    /// multi-second mixed-generation mosaic while the backlog trickles.
    /// Burst ceiling; the live bucket is `bucketSeconds` of the rate,
    /// between `minBucket` and this.
    static let bucketCap = 16_777_216
    static let bucketSeconds = 0.25
    static let minBucket = 16_384
    /// A timed-out batch this large, this unconfirmed, is a loss event.
    static let lossMinDatagrams = 8
    static let lossFraction = 0.5
    static let lossHoldUS: UInt64 = 200_000
    /// No growth until this long after the last loss event: ×1.25 per
    /// 25 ms decision outruns a halving per 200 ms (measured: the rate
    /// climbed straight back to 7.5 MB/s on a 250 KB/s link).
    static let growthQuietAfterLossUS: UInt64 = 1_000_000
    /// The control loop can't outrun its own sensor: the queue estimate is
    /// a 200–400 ms minimum, so growth waits that long between steps and a
    /// decrease is held that long for its effect to show. Growth also waits
    /// at least the measured path delay; 200 ms steps outrun a long RTT.
    /// At one step per 25 ms decision the rate would go 40 KB/s → 900 KB/s
    /// before a 250 KB/s link's queue registered, then halve to the floor
    /// while it drained.
    static let growthIntervalUS: UInt64 = 200_000
    static let decreaseHoldUS: UInt64 = 400_000
    /// Under a congestion-controlled stack pacer (`shareCeiling`), how long
    /// after the last decrease before a clean path well below `shareCap` may
    /// double back up instead of crawling at `growthFactor` per burst.
    static let fastCatchUpQuietUS: UInt64 = 2_000_000

    /// Slow start: 2 MB/s, doubling per growth step until the first
    /// backoff, then ×`growthFactor`. Starting at 8.4 MB/s with a full 16 MB
    /// bucket could put 10+ s of data in a plane-Wi-Fi queue before the
    /// first ACK comes back: missed PONGs, a reset, and the reconnect's cold
    /// start does it again (BENCHMARKS 'Tile governor on thin links: late
    /// ACKs, loss, slow start'). A LAN still reaches 100 MB/s in ~1.2 s.
    /// At ≥ 150 ms handshake RTT, start with 32 KB per round trip instead;
    /// latency isn't a capacity measurement, so retain slow start to probe.
    static let initialAutoRate = 2_000_000
    static let highRTTUS: UInt64 = 150_000
    static let initialWindowBytes = 32_000
    static let slowStartFactor = 2.0
    /// `fastLinkStart`: a fast-link start (8.4 MB/s, a full 16 MB
    /// bucket at every rate) for unit tests of logic that assumes one tick
    /// ships a whole frame — scrolls, webp budgets — over a capture
    /// transport with no path at all.
    static let fastStartRate = 8_400_000
    static let minAutoRate = 32_000        // 256 kbps
    static let maxAutoRate = 125_000_000     // ~gigabit
    static let growthFactor = 1.25
    static let drainFactor = 0.9
    static let queueHealthyUS: UInt64 = 20_000
    static let queueBuildingUS: UInt64 = 60_000
    static let queueSevereUS: UInt64 = 200_000
    static let dutyGrowthCeiling = 0.5
    static let dutyOverload = 0.75
    static let dutyShrinkFactor = 0.85
    static let encodeBoundFloor = 2_800_000   // encode overload never sheds below this
    /// Minimum spacing between rate decisions (one ACK round, roughly).
    static let adaptIntervalUS: UInt64 = 25_000
    /// The path-delay baseline is the minimum over a window this long (the
    /// previous window's minimum is kept too, so a route change is learned
    /// within two windows rather than never).
    static let baselineWindowUS: UInt64 = 10_000_000
    /// Standing-queue window: the queue estimate is the path-delay minimum
    /// over this window and the previous one.
    static let recentWindowUS: UInt64 = 200_000
    /// `limitedDeliveryRate` reads at most this much of the limited stretch.
    static let deliveryWindowUS: UInt64 = 1_000_000

    /// Spendable bytes; may go negative (bounded debt) after an overshoot.
    private(set) var tokens = Int(Double(SendGovernor.initialAutoRate) * SendGovernor.bucketSeconds)
    /// Until the first backoff (queue or loss), growth doubles.
    private(set) var slowStart = true
    private var fastLinkStart = false

    init() {}

    init(fastLinkStart: Bool) {
        guard fastLinkStart else { return }
        self.fastLinkStart = true
        autoRate = Self.fastStartRate
        tokens = Self.bucketCap
        slowStart = false
    }
    private var lastRefillUS: UInt64 = 0
    /// EWMA of encoded bytes per sent tile. Starts RAW-sized (conservative):
    /// admission arithmetic must bound the very first flood tick, before any
    /// learning — a low start would let a 9.7 MB cold flood through whole. For
    /// compressed workloads the EWMA falls within a few ticks and admission
    /// widens to match.
    private(set) var tileEstimate = 16_384.0
    /// Rotating admission start (a tile index): the worklist is row-major,
    /// so a fixed scan start starves the bottom of the screen under deferral
    /// pressure — measured as "the top strip of a dragged window stays
    /// fresh, everything below stays ancient". Admission starts where the
    /// last tick's budget ran out and wraps. 0 = start at the top.
    var rotor = 0

    // Auto-rate state.
    private(set) var autoRate = SendGovernor.initialAutoRate
    private(set) var pathDelayUS: UInt64 = 0 // EWMA — telemetry
    private var pathSampleFresh = false
    private var lossPending = false
    private var lastLossCutUS: UInt64 = 0
    private var lastLossEventUS: UInt64 = 0
    private var lastGrowthUS: UInt64 = 0
    private var lastDecreaseUS: UInt64 = 0
    private(set) var lossCuts = 0
    /// Delay-based decreases (telemetry): a building queue, a severe one.
    private(set) var queueCuts = 0
    private(set) var severeCuts = 0
    private var recentMinUS = UInt64.max
    private var previousRecentMinUS = UInt64.max
    private var recentWindowStartUS: UInt64 = 0
    private var lastPathSampleUS: UInt64 = 0
    /// Samples in the recent window and the previous one, and each one's first.
    private var recentCount = 0, previousRecentCount = 0
    private var recentFirstUS: UInt64 = 0, previousRecentFirstUS: UInt64 = 0
    /// Started for a long path (`start`), still in that slow start: a path
    /// sample under `highRTTUS` lifts it to the usual start. With both ends
    /// in power save the handshake's round trips each carried a wake (~200
    /// ms on a 37 ms path) and the governor opened at 0.16 MB/s on a LAN.
    private var highRTTStart = false
    /// Path samples that weren't queue evidence (`notePathDelay`): telemetry.
    private(set) var idleSamplesIgnored = 0
    /// The recent window, or the previous one, ignored a sample that trailed
    /// a counted one of its busy stretch (`notePathDelay`'s `trailing`): a
    /// queue building behind a clean head. Slow start doesn't double past
    /// it: the clean samples left would be a first flight's earliest, and on
    /// a 175 ms path it doubled into its own queue (0.53 → 1.33 s). A wake
    /// delays a stretch's head instead, and holding on those kept a LAN in
    /// power save at its 4 MB/s start for a whole session of typing (every
    /// sparse batch a stretch of its own). After slow start, ×1.25 steps grow
    /// on clean samples as before (held, a governor cut on a power-save path
    /// never won its rate back).
    private var recentUnproven = false, previousRecentUnproven = false
    /// The most a proven sample read over the baseline, this 2 s window and
    /// the last (`notePathDelay`): an unproven one no higher counts.
    private var awakeSpreadUS: UInt64 = 0, previousAwakeSpreadUS: UInt64 = 0
    private var awakeWindowStartUS: UInt64 = 0
    static let awakeSpreadWindowUS: UInt64 = 2_000_000
    private var baselineMinUS = UInt64.max
    private var previousBaselineMinUS = UInt64.max
    private var baselineWindowStartUS: UInt64 = 0
    private var deferredSinceAdapt = false
    /// EWMA of encode duty (0 = idle, 1 = encoding the whole interval);
    /// nil until the host measures it.
    private(set) var encodeDuty: Double?
    private var lastAdaptUS: UInt64 = 0
    private var deliveredBytes = 0
    /// ≥ 20 ms apart, so 64 hold at least the last 1.3 s.
    private var deliveryRing = [(timeUS: UInt64, bytes: Int)](repeating: (0, 0), count: 64)
    private var deliveryHead = 0
    private var deliveryCount = 0
    /// The decision before the governor became the limit (a tick deferred
    /// tiles at every decision since); 0 while it isn't.
    private var limitedSinceUS: UInt64 = 0
    /// Building-queue readings held as not ours (telemetry).
    private(set) var queueHolds = 0

    /// Per-tile admission charge for this tick.
    var admissionEstimate: Int { max(256, Int(tileEstimate)) }

    /// Standing path queue over the baseline (0 until measured).
    var queueDelayUS: UInt64 {
        let base = min(baselineMinUS, previousBaselineMinUS)
        let recent = min(recentMinUS, previousRecentMinUS)
        guard base != .max, recent != .max, recent > base else { return 0 }
        return recent - base
    }

    /// `queueDelayUS` and when its newest sample was taken, while it's a
    /// reading: the newest sample at most two recent windows before `nowUS`
    /// (the caller's clock, not the last ACK's: the windows only rotate on a
    /// sample, so after the tiles go quiet the last estimate would otherwise
    /// stand for as long as they stay quiet), and at least
    /// `standingMinSamples` samples spanning `standingMinSpanUS` (one sample
    /// is no minimum). Nil otherwise.
    func standingQueue(nowUS: UInt64) -> (queueUS: UInt64, sampledAtUS: UInt64)? {
        guard lastPathSampleUS != 0,
              nowUS <= lastPathSampleUS || nowUS - lastPathSampleUS <= Self.recentWindowUS * 2 else { return nil }
        let withPrevious = previousRecentMinUS != .max && previousRecentCount > 0
        let count = recentCount + (withPrevious ? previousRecentCount : 0)
        let firstUS = withPrevious ? previousRecentFirstUS : recentFirstUS
        guard count >= Self.standingMinSamples, lastPathSampleUS &- firstUS >= Self.standingMinSpanUS else { return nil }
        return (queueDelayUS, lastPathSampleUS)
    }
    static let standingMinSamples = 4
    static let idleQueueSevereUS: UInt64 = 400_000
    static let standingMinSpanUS: UInt64 = 150_000

    /// The rate the bucket refills at under `limit`.
    func rate(_ limit: RateLimit) -> Int {
        switch limit {
        case .auto: min(autoRate, shareCap)
        case let .capped(cap): min(autoRate, shareCap, cap)
        }
    }

    /// Datagrams' share of a stack that paces its own packets
    /// (`HostEngine.datagramPace`: what video, as it sends now, leaves of the
    /// stack's rate); `Int.max` without one. It caps the rate, not the
    /// governor's own estimate (`autoRate`): video comes and goes in
    /// seconds, and the estimate clamped to its quarter left a dissolve's
    /// repaint to regrow from it ×1.25 a step once video went quiet.
    /// Decreases act on the rate it caps; growth only while the estimate is
    /// what binds.
    var shareCeiling = Int.max
    /// `shareCeiling`, never under the floor: before its first estimate the
    /// stack paces at a few tens of KB/s.
    private var shareCap: Int { max(shareCeiling, Self.minAutoRate) }

    // MARK: Signals

    /// The HELLO round trip is known before the first tile batch. On a
    /// long path, start with 32 KB per round trip instead of a LAN's rate,
    /// and seed the baseline before a congested first ACK can define it.
    mutating func start(roundTripUS: UInt64, nowUS: UInt64) {
        guard !fastLinkStart, roundTripUS >= Self.highRTTUS else { return }
        highRTTStart = true
        autoRate = max(Self.minAutoRate, min(Self.initialAutoRate,
            Int(UInt64(Self.initialWindowBytes) * 1_000_000 / roundTripUS)))
        tokens = min(tokens, bucketCapacity(.auto))
        baselineMinUS = roundTripUS
        baselineWindowStartUS = nowUS
    }

    /// A confirmed datagram's path delay: its ACK time minus its estimated
    /// departure from the pacer. `evidence`: whether it can show a queue
    /// we're feeding (`HostEngine.samplePathDelay`): its datagram left once
    /// the path was proven awake. One that can't still reads a clean path
    /// (a radio's wake only ever adds delay), a queue past
    /// `idleQueueSevereUS` (no two radios' wakes make one: Viewer and Host
    /// both in power save stacked 20–130 ms each to 250 ms), or anything no
    /// higher than the proven samples of the last 2–4 s read (a path's
    /// jitter: 20–80 ms per datagram reads the same awake or not). Above
    /// that, in between, it is ignored: a wake stands out. `trailing`: its
    /// datagram left behind one of the same busy stretch whose sample
    /// counted; ignored, it holds slow start (`recentUnproven`). `stalled`:
    /// its datagram was in flight across a stall of the path (`HostEngine`'s
    /// `stallEndedUS`), so its delay is the stall's: ignored outright. Every
    /// sample of a stall's burst reads its whole length (0.4–1.6 s, past
    /// `idleQueueSevereUS`), and on a sparse screen they were the only ones
    /// in the windows: each stall a severe queue, and a LAN with one every
    /// few seconds sat at 0.03–0.2 MB/s (BENCHMARKS, Wave 3). Returns whether
    /// it counted.
    @discardableResult
    mutating func notePathDelay(_ sampleUS: UInt64, nowUS: UInt64, evidence: Bool = true,
                                trailing: Bool = true, stalled: Bool = false) -> Bool {
        var counts = !stalled
        let base = min(baselineMinUS, previousBaselineMinUS)
        if evidence, !stalled, base != .max {
            // The awake path's spread: the most a proven sample read over the
            // baseline in the last 2–4 s (jitter, or a queue that stands).
            if awakeWindowStartUS == 0 || nowUS &- awakeWindowStartUS > Self.awakeSpreadWindowUS {
                let quiet = nowUS &- awakeWindowStartUS > Self.awakeSpreadWindowUS * 2
                previousAwakeSpreadUS = quiet ? 0 : awakeSpreadUS
                awakeSpreadUS = 0
                awakeWindowStartUS = max(nowUS, 1)
            }
            awakeSpreadUS = max(awakeSpreadUS, sampleUS > base ? sampleUS - base : 0)
        }
        if !evidence, !stalled, base != .max {
            let excess = sampleUS > base ? sampleUS - base : 0
            // Unremarkable next to what the path reads awake (per-datagram
            // jitter, a standing queue): it counts. A wake stands out. The
            // windows move only on a proven sample, so age them here: after
            // 20 s without one, a 150 ms reading from the last busy spell let
            // every wake count (a cut, and the rung on a mock row).
            let age = nowUS > awakeWindowStartUS ? nowUS - awakeWindowStartUS : 0
            let spread = age > Self.awakeSpreadWindowUS * 2 ? 0
                : age > Self.awakeSpreadWindowUS ? awakeSpreadUS
                : max(awakeSpreadUS, previousAwakeSpreadUS)
            if excess >= Self.queueHealthyUS, excess <= Self.idleQueueSevereUS, excess > spread {
                idleSamplesIgnored += 1
                counts = false
            }
        }
        if highRTTStart {
            if !slowStart {
                highRTTStart = false
            } else if sampleUS < Self.highRTTUS {
                highRTTStart = false
                autoRate = max(autoRate, Self.initialAutoRate)
            }
        }
        if counts {
            pathDelayUS = pathDelayUS == 0 ? sampleUS : (pathDelayUS &* 3 &+ sampleUS) / 4
            pathSampleFresh = true
            lastPathSampleUS = max(nowUS, 1)
            if baselineWindowStartUS == 0 || nowUS &- baselineWindowStartUS > Self.baselineWindowUS {
                previousBaselineMinUS = baselineMinUS
                baselineMinUS = .max
                baselineWindowStartUS = nowUS
            }
            baselineMinUS = min(baselineMinUS, sampleUS)
        }
        // The recent windows move with every sample, ignored or not: else an
        // early clean minimum would outlive its window while the samples after
        // it are ignored, and slow start grow on it.
        if recentWindowStartUS == 0 || nowUS &- recentWindowStartUS > Self.recentWindowUS {
            // A quiet gap expires BOTH windows. Keeping the old clean
            // minimum would let the first queued ACK after idle grow Auto.
            let quietGap = nowUS &- recentWindowStartUS > Self.recentWindowUS * 2
            previousRecentMinUS = quietGap ? .max : recentMinUS
            previousRecentUnproven = quietGap ? false : recentUnproven
            recentUnproven = false
            previousRecentCount = recentCount
            previousRecentFirstUS = recentFirstUS
            recentMinUS = .max
            recentWindowStartUS = nowUS
            recentCount = 0
            recentFirstUS = max(nowUS, 1)
        }
        guard counts else {
            if trailing && !stalled { recentUnproven = true }
            return false
        }
        recentMinUS = min(recentMinUS, sampleUS)
        recentCount += 1
        return true
    }

    /// A batch resolved by timeout with `lost` of its `datagrams` never
    /// confirmed.
    /// Only batches sent after the last cut count: the ones already queued
    /// when the rate dropped describe the old rate, and charging each of
    /// them would collapse Auto to its floor while the old queue drains.
    /// (Still losing at all — even on those — holds growth off.)
    mutating func noteTimeout(datagrams: Int, lost: Int, sentUS: UInt64, nowUS: UInt64) {
        guard datagrams >= Self.lossMinDatagrams,
              Double(lost) >= Double(datagrams) * Self.lossFraction else { return }
        lastLossEventUS = nowUS
        if sentUS > lastLossCutUS { lossPending = true }
    }

    /// Bytes the viewer just confirmed.
    mutating func noteDelivered(_ bytes: Int, nowUS: UInt64) {
        deliveredBytes += bytes
        let newest = deliveryCount == 0 ? 0 : deliveryRing[(deliveryHead + deliveryCount - 1) % deliveryRing.count].timeUS
        guard deliveryCount == 0 || nowUS &- newest >= 20_000 else { return }
        if deliveryCount == deliveryRing.count {
            deliveryHead = (deliveryHead + 1) % deliveryRing.count
            deliveryCount -= 1
        }
        deliveryRing[(deliveryHead + deliveryCount) % deliveryRing.count] = (nowUS, deliveredBytes)
        deliveryCount += 1
    }

    /// Confirmed bytes/s over the samples kept (≥ 100 ms of them), however
    /// old: telemetry. The rate decisions use `limitedDeliveryRate`.
    var deliveryRate: Int? { deliveryRate(sinceUS: 0) }

    /// Confirmed bytes/s since the governor became the limit, over at most
    /// the last `deliveryWindowUS` (≥ 100 ms of samples); nil while it isn't
    /// the limit. Only then is delivery a reading of the link: an
    /// app-limited sender's delivery is just what it chose to send, and the
    /// ring's samples can span minutes of a quiet screen. A burst after
    /// one measured 0.9 × that and took the rate to its floor (#143).
    func limitedDeliveryRate(nowUS: UInt64) -> Int? {
        guard limitedSinceUS != 0 else { return nil }
        return deliveryRate(sinceUS: max(limitedSinceUS, nowUS > Self.deliveryWindowUS ? nowUS - Self.deliveryWindowUS : 0))
    }

    private func deliveryRate(sinceUS: UInt64) -> Int? {
        guard deliveryCount >= 2 else { return nil }
        let newest = deliveryRing[(deliveryHead + deliveryCount - 1) % deliveryRing.count]
        for i in 0..<(deliveryCount - 1) {
            let oldest = deliveryRing[(deliveryHead + i) % deliveryRing.count]
            guard oldest.timeUS >= sinceUS else { continue }
            let span = newest.timeUS &- oldest.timeUS
            guard span >= 100_000 else { return nil }
            return Int(UInt64(newest.bytes - oldest.bytes) &* 1_000_000 / span)
        }
        return nil
    }

    /// Bytes confirmed in about the last second: from the newest sample a
    /// second old, else the oldest kept.
    func deliveredInLastSecond(nowUS: UInt64) -> Int {
        guard deliveryCount > 0 else { return 0 }
        var base = deliveryRing[deliveryHead]
        for i in 1..<max(1, deliveryCount) {
            let s = deliveryRing[(deliveryHead + i) % deliveryRing.count]
            guard s.timeUS &+ 1_000_000 <= nowUS else { break }
            base = s
        }
        return deliveredBytes - base.bytes
    }

    /// One encode tick took `durationUS` of real time out of a capture
    /// interval of `intervalUS`.
    mutating func noteEncode(durationUS: UInt64, intervalUS: UInt64) {
        guard intervalUS > 0 else { return }
        let sample = min(Double(durationUS) / Double(intervalUS), 4)
        encodeDuty = encodeDuty.map { $0 * 7 / 8 + sample / 8 } ?? sample
    }

    /// Admission held tiles back this tick: the rate is binding.
    mutating func noteDeferred() {
        deferredSinceAdapt = true
    }

    // MARK: Rate + bucket

    /// Auto-rate decision on a fresh path sample, at most once per
    /// `adaptIntervalUS`; `ceiling` is the transport's pace (sending faster
    /// than the pacer releases only queues on the host).
    mutating func adapt(nowUS: UInt64, ceiling: Int) {
        let overloaded = (encodeDuty ?? 0) > Self.dutyOverload
        guard pathSampleFresh || overloaded || lossPending,
              nowUS &- lastAdaptUS >= Self.adaptIntervalUS else { return }
        pathSampleFresh = false
        // The limited stretch: from the decision before the first one with
        // a deferral behind it, until a decision without.
        if !deferredSinceAdapt {
            limitedSinceUS = 0
        } else if limitedSinceUS == 0 {
            limitedSinceUS = max(lastAdaptUS, 1)
        }
        lastAdaptUS = nowUS
        if lossPending {
            lossPending = false
            if (lastLossCutUS == 0 || nowUS &- lastLossCutUS >= Self.lossHoldUS)
                && (lastDecreaseUS == 0 || nowUS &- lastDecreaseUS >= Self.decreaseHoldUS) {
                lastLossCutUS = nowUS
                lastDecreaseUS = nowUS
                lossCuts += 1
                slowStart = false
                autoRate = max(Self.minAutoRate, min(autoRate, shareCap) / 2)
                deferredSinceAdapt = false
                return
            }
        }
        let queue = queueDelayUS
        let cap = max(Self.minAutoRate, min(Self.maxAutoRate, ceiling))
        // What the governor admits now: its estimate under the share.
        let effective = min(autoRate, shareCap)
        if overloaded {
            // The host can't encode what it admits: shrink, but never below
            // `encodeBoundFloor` (2.8 MB/s).
            let floor = min(effective, Self.encodeBoundFloor)
            autoRate = max(floor, Int(Double(effective) * Self.dutyShrinkFactor))
            deferredSinceAdapt = false
            return
        }
        let encodeHeadroom = (encodeDuty ?? 0) < Self.dutyGrowthCeiling
        let decreaseHeld = lastDecreaseUS != 0 && nowUS &- lastDecreaseUS < Self.decreaseHoldUS
        if queue > Self.queueSevereUS {
            if !decreaseHeld {
                // Halve, or straight to what the link just delivered if
                // that's lower (late ACKs keep it honest under a deep queue)
                // — a reading only while the governor is the limit.
                var next = effective / 2
                if let delivered = limitedDeliveryRate(nowUS: nowUS), delivered > 0 {
                    next = min(next, Int(Double(delivered) * Self.drainFactor))
                }
                autoRate = next
                lastDecreaseUS = nowUS
                slowStart = false
                severeCuts += 1
            }
        } else if queue > Self.queueBuildingUS {
            if !decreaseHeld {
                slowStart = false
                let delivered = deferredSinceAdapt ? limitedDeliveryRate(nowUS: nowUS) : nil
                let recentLoss = lastLossEventUS != 0 && nowUS &- lastLossEventUS < Self.growthQuietAfterLossUS
                if deferredSinceAdapt, let delivered, delivered >= effective, !recentLoss {
                    // The link carried the whole rate while the governor was
                    // the limit: the queue isn't this rate's doing, and
                    // cutting to 0.9 × delivery took 10 % a reading anyway.
                    // (At 0.9 × the rate, a deep thin link's governor sat 12 %
                    // over it and its queue grew: GovernorTests' thin link.)
                    queueHolds += 1
                } else if deferredSinceAdapt {
                    if let delivered {
                        autoRate = min(effective, Int(Double(delivered) * Self.drainFactor))
                    } else {
                        autoRate = Int(Double(effective) * Self.drainFactor)
                    }
                    lastDecreaseUS = nowUS
                    queueCuts += 1
                } else if deliveredInLastSecond(nowUS: nowUS) * 2 >= effective {
                    // App-limited, but sending enough to fill the path.
                    autoRate = Int(Double(effective) * Self.drainFactor)
                    lastDecreaseUS = nowUS
                    queueCuts += 1
                } else {
                    // A queue we aren't feeding isn't ours to drain: under
                    // half the rate delivered in the last second, cutting a
                    // rate we don't use only lowers the next burst's budget,
                    // and on a jittery path (Wi-Fi power save: an idle
                    // path's latency swings 15–130 ms) growth rarely sees the
                    // clean < 20 ms it needs to win it back. Cut per reading,
                    // a quiet screen walked the rate to its floor in minutes
                    // and a menu then went out over many ticks, torn (#143).
                    // A queue our bursts do build is severe soon enough.
                    queueHolds += 1
                }
            }
        } else if queue < Self.queueHealthyUS && deferredSinceAdapt && encodeHeadroom && !decreaseHeld
                    && autoRate <= shareCap // (deferred under the share: no reading of the estimate)
                    && !(slowStart && (recentUnproven || previousRecentUnproven))
                    && (lastLossEventUS == 0 || nowUS &- lastLossEventUS >= Self.growthQuietAfterLossUS)
                    && (lastGrowthUS == 0 || nowUS &- lastGrowthUS >= max(Self.growthIntervalUS, pathDelayUS)) {
            let fastCatchUp = shareCeiling != Int.max
                && autoRate <= shareCap / 2
                && (lastDecreaseUS == 0 || nowUS &- lastDecreaseUS >= Self.fastCatchUpQuietUS)
                && !(recentUnproven || previousRecentUnproven)
            let factor = (slowStart || fastCatchUp) ? Self.slowStartFactor : Self.growthFactor
            let grown = Int(Double(autoRate) * factor)
            autoRate = fastCatchUp && !slowStart ? min(grown, shareCap) : grown
            lastGrowthUS = nowUS
        }
        autoRate = max(Self.minAutoRate, min(cap, autoRate))
        deferredSinceAdapt = false
    }

    /// Refill for the time since the last call (at most 2 s' worth).
    mutating func refill(nowUS: UInt64, limit: RateLimit) {
        if lastRefillUS == 0 {
            lastRefillUS = nowUS
            return
        }
        let dt = nowUS &- lastRefillUS
        lastRefillUS = nowUS
        guard dt > 0 else { return }
        let refill = Int(min(dt, 2_000_000)) * rate(limit) / 1_000_000
        tokens = min(tokens + refill, bucketCapacity(limit))
    }

    /// A quarter-second of the current rate: a LAN (rate climbs within
    /// ~0.5 s) still takes a full-screen change in one burst; a thin link
    /// gets paced instead of seconds of network queue.
    func bucketCapacity(_ limit: RateLimit) -> Int {
        if fastLinkStart { return Self.bucketCap }
        return min(Self.bucketCap, max(Self.minBucket, Int(Double(rate(limit)) * Self.bucketSeconds)))
    }

    /// Settlement: admission deducted estimates from a scratch budget; the
    /// real spend is the packed batch. Debt is allowed (an overshooting
    /// batch borrows from future refill) but bounded, and the per-tile
    /// estimate tracks reality so admission counts stay honest across codec
    /// mixes (RAW vs delta/REF).
    mutating func settle(batchBytes: Int, tilesSent: Int) {
        tokens = max(tokens - batchBytes, -Self.bucketCap)
        // (Debt stays bounded by the ceiling: an overshooting batch is paid
        // back at the rate, however low.)
        if tilesSent > 0 {
            tileEstimate = 0.9 * tileEstimate + 0.1 * Double(batchBytes) / Double(tilesSent)
        }
    }
}
