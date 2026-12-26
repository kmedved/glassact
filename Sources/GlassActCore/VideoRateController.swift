import Foundation

/// Host video send control: how much encoded video may wait in the
/// transport, and what bitrate the encoder should aim for — both from the
/// rate the video stream actually drains at, so a thin link costs framerate
/// and sharpness instead of seconds of lag.
///
/// Why time, not bytes: a byte gate (say 4 MB, 512 KB once SRTT > 50 ms,
/// of unsent video) is not a lag bound — at the 2.5 Mbps an airport Wi-Fi
/// link carries, 512 KB is ~1.6 s, enough for 1.6–2.2 s p50 glass-to-glass
/// for 30 s at a stretch. The transport's backlog count is accurate
/// (VideoSendGateTests: it matches the stream's own
/// sentApplicationByteCount to within a frame); a byte limit is what fails
/// (BENCHMARKS 'Video send gate: time at the drain rate, not bytes').
///
/// - Drain rate: bytes that left the transport per window, i.e. handed −
///   Δbacklog. Only a window that stayed backlogged measures the link (the
///   congestion controller was the limit); an app-limited window is a lower
///   bound and can only raise the estimate. A backlogged window that drained
///   less than `stallDrainBytes` measures nothing: the transport sent nothing
///   for its whole length, its window full of packets no ACK has come back
///   for (a Wi-Fi stall: a 6 GHz LAN went silent for 0.4–1.6 s at a time).
///   Counted, each such window read the link as 0 bit/s: the estimate lost a
///   quarter a window, and the resolution rung's thin-video rule halved a
///   LAN's capture on "video drained 0.0 Mbit/s" (BENCHMARKS, Wave 3). A thin
///   link drains every window (0.3 Mbit/s is ~9 KB of one).
/// - Gate: submit a frame only while the backlog is under
///   `rate × targetQueueUS` (floor `minQueueBytes`, so a link estimated too
///   low still moves) — newest-wins skips the rest. While the LAN headroom
///   unlock holds the time is `lanTargetQueueUS`, for new frames only: what
///   counts as a backed-up link stays `targetQueueUS` (`queueLimitBytes`).
/// - Network queue: the transport's smoothed − minimum RTT. Above
///   `queueHighUS` the link is buffering what we already sent: back the
///   estimate off; below `queueLowUS` on an app-limited window, probe up.
///   Growth (the probe, the startup ramp) reads the standing queue: the
///   minimum over the last `growthQueueFilterUS`, or the tile path's own
///   (`notePathQueue`) when that is lower; cuts read no more than the tile
///   path's either. A queue that stands shows in every reading; Wi-Fi
///   power-save jitter doesn't (BENCHMARKS 'WAN pacing: a burst that scales
///   with the pace, and the rung's evidence').
/// - Send budget: a token bucket at the estimate (burst `burstUS` of it).
///   The backlog limit alone keeps QUIC fed, and QUIC then fills the
///   bottleneck's buffer (relay test: 130–170 ms standing); handing bytes
///   no faster than the link drains them is what lets that queue empty. A
///   burst (an IDR) is paid back by skipped frames, not by queueing.
/// - Encoder bitrate cap: `capFraction` of the estimate, so the encoder
///   aims under the link and the budget rarely binds.
///
/// Engine-queue confined; plain value type, deterministic for tests.
public struct VideoRateController: Sendable {
    public static let windowUS: UInt64 = 250_000
    /// Under two packets in a backlogged window: a stall, not a drain rate.
    public static let stallDrainBytes = 2_400
    public static let targetQueueUS = 60_000
    /// The gate's target while the LAN headroom unlock holds: ~1.5 refreshes
    /// at 60 Hz instead of ~3.6 (94 KB at 30 Mbit/s, 250 KB at 80).
    public static let defaultLanTargetQueueUS: Int = 25_000
    public static let lanTargetQueueRangeUS = 15_000...targetQueueUS
    /// Whole milliseconds, for an A/B without a rebuild (60: the gate as it
    /// is without the LAN target). Read once a process.
    public static let lanTargetQueueVariable = "GLASSACT_LAN_VIDEO_QUEUE_MS"
    private static let configuredLanTargetQueueUS =
        lanTargetQueueUS(environment: ProcessInfo.processInfo.environment[lanTargetQueueVariable])

    /// The variable's value in µs, held to `lanTargetQueueRangeUS`; the
    /// default when it's unset or not a whole number.
    static func lanTargetQueueUS(environment: String?) -> Int {
        guard let ms = environment.flatMap({ Int($0.trimmingCharacters(in: .whitespaces)) }) else {
            return defaultLanTargetQueueUS
        }
        return clampedLanTarget(min(max(ms, 0), 1_000) * 1_000)
    }

    private static func clampedLanTarget(_ us: Int) -> Int {
        min(max(us, lanTargetQueueRangeUS.lowerBound), lanTargetQueueRangeUS.upperBound)
    }
    public static let minQueueBytes = 16_384
    /// Before a first measurement. Small: it only decides whether the NEXT
    /// frame may go on top of what's queued — any single frame (an IDR)
    /// is submitted whenever the backlog is under it — and whatever it lets
    /// pile up is startup lag on a thin link (256 KB = 0.8 s at 2.5 Mbps).
    public static let initialQueueBytes = 64 << 10
    public static let queueHighUS: UInt64 = 60_000
    public static let queueLowUS: UInt64 = 30_000
    public static let capFraction = 0.85
    public static let burstUS = 100_000
    public static let probeFactor = 1.03
    /// Consecutive clean, in-use probe windows before accelerating from the
    /// gentle `probeFactor` to `cleanProbeFactor`: 8 windows (2 s, 1.03^8 =
    /// 1.27×) exceeds a normal 0.85× saw-tooth cycle (6 windows) so thin links
    /// stay identical while a fast link held well below its capacity climbs to
    /// full speed in ~4 s instead of ~10 s.
    public static let cleanProbeRampWindows = 8
    public static let cleanProbeFactor = 1.12
    /// CUBIC-style recovery: without it, after a brief network hiccup the
    /// cap sits at 0.3 Mbit/s and takes ~60 s to climb back to 2.6 at the
    /// gentle 1.03/window. `pushbackRate` (CUBIC's W_max) is the
    /// rate the link last pushed back at; a cut that lands below
    /// `recoveryEnter` of it (a hiccup — the normal saw-tooth never cuts
    /// that deep) probes at `recoveryProbeFactor` until `recoveryExit` of
    /// it, then gently. (A "best clean rate" memory instead would be inflated
    /// by startup bursts and overshoot every cycle: relay p95 60 → 134–430 ms.)
    public static let recoveryProbeFactor = 1.15
    public static let recoveryEnter = 0.4
    public static let recoveryExit = 0.7
    /// Half-life of the pushback memory, in 250 ms windows (~60 s).
    public static let pushbackDecayPerWindow = 0.9971
    /// Backoff scales with the queue: 0.85× at the threshold, down to 0.5×
    /// (a first estimate can read ~2× the link — it measures QUIC's opening
    /// burst into the bottleneck's buffer — and fixed 0.85 steps would take
    /// 3 s).
    public static let backoffFactor = 0.85
    public static let minBackoffFactor = 0.5
    /// Smoothed RTT trails the queue by a few RTTs: one backoff per this,
    /// or a draining queue would be charged again and again.
    public static let backoffHoldUS: UInt64 = 300_000
    /// 300 kbps: below this HEVC screen content is not worth showing.
    public static let minRate = 37_500
    /// The encoder's high-bitrate ceiling (34 Mbps — 4K scrolling video on
    /// fast Wi-Fi/LAN; startup ramp 3 × 1.25^11 = 34.9 Mbps clears it in 2.75 s).
    /// `headroomMaxRate` while a LAN headroom unlock holds (`headroom`).
    public static let maxRate = 4_250_000
    /// Startup: until the link is measured, the encoder is capped here
    /// instead of running at its 20 Mbps base (on a phone tether, a first
    /// keyframe and the frames behind it sized for 20 Mbps queue in the path
    /// and the first picture shows ~1.5 s behind capture — 3 fps and 262 ms
    /// SRTT for the first seconds; BENCHMARKS 'Video startup: 3 Mbit/s cap
    /// until the link is measured').
    public static let startupCapBps = 3_000_000
    /// While unmeasured, a clean window that actually used the startup cap
    /// raises it by this (3 → 20 Mbps in ~2 s of motion). The first
    /// pushback measures the link and the normal controller takes over; a
    /// link that never pushes back reaches the ceiling and runs uncapped.
    public static let startupProbeFactor = 1.25

    /// Drain estimate, bytes/s; 0 until the first backlogged window.
    public private(set) var rate = 0
    /// Backlogged windows so far: each is a reading of what the link itself
    /// carries (the send queue never emptied, so the link, not the screen,
    /// set the pace). `rate` alone isn't that evidence: a backoff from the
    /// startup cap sets it with no backlog at all.
    public private(set) var linkMeasurements = 0
    /// The last backlogged window's drain, bytes/s.
    public private(set) var lastLinkDrain = 0
    /// Backlogged windows that drained under `stallDrainBytes` (not counted
    /// as link measurements).
    public private(set) var stalledWindows = 0
    public private(set) var backoffs = 0
    /// The rate the link last pushed back at (bytes/s, decaying).
    public private(set) var pushbackRate = 0.0
    public private(set) var recovering = false
    /// The rate grew (a probe) since the last backoff — so a backoff now is
    /// the link pushing back on a probe, not the old queue still draining.
    private var grewSinceBackoff = false
    /// Consecutive clean (`growthQueue < queueLowUS`), in-use probe windows.
    private var cleanProbeWindows = 0
    /// What was being sent in the last app-limited window (bytes/s).
    private var lastSentRate = 0
    /// Encoder cap before the first measurement (bits/s); nil once the
    /// ramp reaches the encoder's ceiling.
    public private(set) var startupCap: Int? = VideoRateController.startupCapBps

    /// Over the link's proven capacity (`LinkEstimate`, what the viewer
    /// received while the path was queued), the most the estimate may
    /// reach. Under 1: the encoder aims at `capFraction` of it, and tiles
    /// share the link (BENCHMARKS "Link estimate from the viewer: a fresh
    /// queue and a capacity ceiling"; 0.8 cost frames for little latency).
    public static let linkHeadroom = 0.9

    /// Bytes/s handed in each of the last 4 windows (~1 s).
    private var offeredRing = [Int](repeating: 0, count: 4)
    private var offeredRingNext = 0
    private var windowStartUS: UInt64 = 0
    private var windowStartBacklog = 0
    private var windowHanded = 0
    private var windowAlwaysBacklogged = true
    private var lastBackoffUS: UInt64 = 0
    private var tokens = 0
    private var tokensAtUS: UInt64 = 0
    /// Recent network-queue readings (time, µs) for the jitter filter.
    private var queueRing = [(UInt64, UInt64)](repeating: (0, 0), count: 64) // ~1 s of 60 Hz ticks
    private var queueRingNext = 0
    /// The queue signal is the MINIMUM reading over this window: a queue
    /// that stands shows in every sample; cellular jitter doesn't (the
    /// tile governor filters the same way). Used before the link is
    /// measured — a raw spike must not install a cap on a fast link.
    public static let queueFilterUS: UInt64 = 1_000_000
    /// The same filter while the startup ramp probes: ~6 readings.
    public static let rampQueueFilterUS: UInt64 = 100_000
    /// Growth's filter: the tile governor's standing-queue window (two
    /// 200 ms windows, `SendGovernor.recentWindowUS`), ~18 readings. Growth
    /// on the raw reading never happened on a phone hotspot's path: its
    /// Host's Wi-Fi power save put the smoothed RTT 20–130 ms over the
    /// minimum in bursts, so the startup cap sat at 3 Mbit/s on a 15 Mbit/s
    /// link (under the rung's 4 Mbit/s bar). A queue our probe builds stands
    /// for the whole window and stops growth; cuts still act on the raw
    /// (measured) or short-filtered (ramping) reading, bounded only by the
    /// tile path's (`notePathQueue`).
    public static let growthQueueFilterUS: UInt64 = 300_000
    /// A power-save wake adds 20–130 ms to an RTT sample, and the smoothed
    /// RTT averages it with its neighbours: a raw reading over this is a
    /// queue, whatever the filters say. Growth stops, and the tile path's
    /// reading doesn't veto a cut. (On a 1 Mbit/s link the ramp stepped
    /// with 1.9 s raw: the tile path's last sample, from before video filled
    /// the link, was still current.)
    public static let jitterCeilingUS: UInt64 = 150_000
    /// The tile governor's standing queue (`SendGovernor.standingQueueUS`:
    /// the minimum per-datagram path delay over its last 200–400 ms, above
    /// its baseline) and when it was read; ignored once older than
    /// `growthQueueFilterUS`. Growth and cuts both read no more queue than
    /// it. The smoothed RTT the ring holds averages every sample, so jitter
    /// whose mean is itself over 30 ms (a radio dozing between packets)
    /// stands in its minimum too, and over 60 ms cuts a measured link on
    /// every hold: the fastest datagram of a window doesn't wait for the
    /// radio.
    private var pathQueueUS: UInt64 = 0
    private var pathQueueAtUS: UInt64 = 0

    // MARK: LAN headroom unlock

    /// The LAN headroom unlock: once the video stream has
    /// carried at least half of `maxRate` with the estimate at it for `headroomEnterWindows`
    /// clean windows in a row (no backlog, cut, stall or recovery; the standing queue — growth's
    /// 300 ms minimum — at most `headroomQueueUS`; no pressure from the engine), the ceiling
    /// rises to `headroomMaxRate`, and the engine raises the encoder's base
    /// bitrate and tightens its frame-QP ceiling with it. It ends at once — on the `observe`
    /// that sees it, not at the window's end — on a queue reading over `headroomQueueUS` (the
    /// reading cuts act on: the smoothed one, under the fresh one and the tile path's while
    /// current; one past `jitterCeilingUS` whatever they say), the send gate's backlog at its
    /// limit, engine pressure (`noteHeadroomPressure`), or a cut or stall: the rate drops back
    /// to `maxRate`. Each end doubles the clean run the next unlock needs (up to
    /// `headroomEnterWindowsMax`), so a link that can't hold it settles at the normal ceiling
    /// instead of flapping (`HostEngine.updateSharpCeiling`'s rule).
    /// The ceiling is `headroomMaxRate` now.
    public private(set) var headroom = false
    /// 80 Mbit/s.
    public static let headroomMaxRate = 10_000_000
    public static let headroomQueueUS: UInt64 = 15_000
    /// 2 s of clean windows at the ceiling, doubling with each end up to 32 s.
    public static let headroomEnterWindowsMin = 8
    public static let headroomEnterWindowsMax = 128
    public private(set) var headroomEnterWindows = VideoRateController.headroomEnterWindowsMin
    /// How much video a new frame may be queued behind while the unlock
    /// holds, µs (`gateLimitBytes`), held to `lanTargetQueueRangeUS`.
    public var lanTargetQueueUS: Int = VideoRateController.configuredLanTargetQueueUS {
        didSet { lanTargetQueueUS = Self.clampedLanTarget(lanTargetQueueUS) }
    }
    /// Frames the gate refused that `targetQueueUS` would have let through:
    /// what the LAN target costs in frames (`noteGateSkip`).
    public private(set) var lanGateSkips = 0
    /// Unlocks, and their ends.
    public private(set) var headroomEntries = 0
    public private(set) var headroomExits = 0
    private var headroomCleanWindows = 0
    /// Since this window started: the engine saw bandwidth pressure, a reading spiked
    /// (`headroomSpike`), or an unlock ended. The window isn't clean.
    private var headroomPressure = false

    /// The most `rate` may reach now.
    public var ceilingRate: Int { headroom ? Self.headroomMaxRate : Self.maxRate }

    /// The engine saw bandwidth pressure (its send gate backed up, or its queue reading over
    /// the quality ladder's bar): the window isn't clean, and a headroom unlock ends now.
    /// True when it ended one (the rate may have dropped: re-apply the encoder's cap).
    @discardableResult
    public mutating func noteHeadroomPressure() -> Bool {
        headroomPressure = true
        guard headroom else { return false }
        endHeadroom()
        return true
    }

    private mutating func endHeadroom() {
        headroom = false
        headroomCleanWindows = 0
        headroomPressure = true  // (nor is the window it ended in clean)
        headroomExits += 1
        headroomEnterWindows = min(headroomEnterWindows * 2, Self.headroomEnterWindowsMax)
        if rate > Self.maxRate { rate = Self.maxRate }
    }

    /// A reading that ends a headroom unlock now.
    private func headroomSpike(nowUS: UInt64, backlogBytes: Int, networkQueueUS: UInt64?,
                               freshQueueUS: UInt64?) -> Bool {
        if headroomPressure || backlogBytes >= queueLimitBytes { return true }
        let raw = networkQueueUS ?? 0
        if raw >= Self.jitterCeilingUS { return true }
        var queue = freshQueueUS.map { min(raw, $0) } ?? raw
        if pathQueueAtUS != 0, nowUS <= pathQueueAtUS || nowUS - pathQueueAtUS <= Self.growthQueueFilterUS {
            queue = min(queue, pathQueueUS)
        }
        return queue > Self.headroomQueueUS
    }

    /// The tile path's standing queue, as of its newest sample (taken at
    /// `sampledAtUS`, this controller's clock): it goes stale by that, not
    /// by when it's passed in.
    public mutating func notePathQueue(_ queueUS: UInt64, sampledAtUS: UInt64) {
        pathQueueUS = queueUS
        pathQueueAtUS = max(sampledAtUS, 1)
    }


    public init() {}

    /// Bytes just handed to the transport's video channel.
    public mutating func noteHanded(_ bytes: Int) {
        windowHanded += bytes
        tokens -= bytes
    }

    /// Once per video tick. `networkQueueUS` = transport smoothed − min RTT
    /// (nil if the transport has no RTT view); `freshQueueUS`, the latest
    /// PING's reading, for cuts only (nil: none). `linkCapacity`: what the
    /// link has proven it delivers (bytes/s, `LinkEstimate`; 0 unknown).
    /// Returns true when `rate` changed (the caller re-applies the encoder
    /// cap).
    @discardableResult
    public mutating func observe(nowUS: UInt64, backlogBytes: Int, networkQueueUS: UInt64?,
                                 freshQueueUS: UInt64? = nil, linkCapacity: Int = 0) -> Bool {
        if rate > 0, nowUS > tokensAtUS {
            let burst = max(Self.minQueueBytes, rate * Self.burstUS / 1_000_000)
            tokens = min(burst, tokens + Int((nowUS - tokensAtUS) * UInt64(rate) / 1_000_000))
        }
        tokensAtUS = nowUS
        if let q = networkQueueUS {
            queueRing[queueRingNext] = (max(nowUS, 1), q)
            queueRingNext = (queueRingNext + 1) % queueRing.count
        }
        let rateBefore = rate
        if headroomSpike(nowUS: nowUS, backlogBytes: backlogBytes,
                         networkQueueUS: networkQueueUS, freshQueueUS: freshQueueUS) {
            // Ends an unlock now; while counting toward one, the window isn't clean either.
            if headroom { endHeadroom() } else { headroomPressure = true }
        }
        if windowStartUS == 0 {
            startWindow(nowUS, backlogBytes)
            return rate != rateBefore
        }
        if backlogBytes == 0 { windowAlwaysBacklogged = false }
        guard nowUS &- windowStartUS >= Self.windowUS else { return rate != rateBefore }
        let elapsed = nowUS &- windowStartUS
        let drained = max(0, windowHanded - (backlogBytes - windowStartBacklog))
        let sample = Int(UInt64(drained) &* 1_000_000 / max(elapsed, 1))
        let backlogged = windowAlwaysBacklogged && windowStartBacklog > 0 && backlogBytes > 0
        // Backlogged and next to nothing left: the transport was stalled, not
        // the link thin. It neither measures nor counts.
        let stalled = backlogged && drained < Self.stallDrainBytes
        let old = rate
        let oldStartup = startupCap
        // Measured link: the raw reading — any filter delays the backoff
        // (relay rig p95 54 → 156–475 ms even at a 300 ms window).
        // Unmeasured: the jitter-filtered one, since acting on it installs
        // the first cap at all.
        // Startup ramp in progress (grown past its first step): a queue that
        // stands now is the link pushing back on the ramp's own probe — the
        // 1 s filter's lag would let the ramp fill the bottleneck's buffer (relay
        // rig p95 57–67 → 422–486 ms). A short filter still ignores
        // single-reading jitter spikes.
        let ramping = rate == 0 && startupCap.map { $0 > Self.startupCapBps } ?? true
        let queue = rate > 0 ? (networkQueueUS ?? 0)
            : standingQueueUS(nowUS: nowUS, window: ramping ? Self.rampQueueFilterUS : Self.queueFilterUS)
        // Cuts on the fresher reading too: the smoothed one stays high for
        // ~20 s after a burst drains and keeps cutting a starved stream.
        // Growth keeps the smoothed one alone: a PING can land between
        // bursts and read an empty queue the link is filling (10 Mbit/s
        // scroll-win: the startup ramp ran to 17.9 Mbit/s on it).
        var cutQueue = freshQueueUS.map { min(queue, $0) } ?? queue
        var growthQueue = standingQueueUS(nowUS: nowUS, window: Self.growthQueueFilterUS)
        // The tile path's standing queue, while current, bounds both: a
        // queue that stands holds its fastest datagram too; a dozing radio's
        // wake doesn't. (Video alone, cuts keep the raw reading: a 300 ms
        // filter there let the relay rig's queue run to 156–475 ms.) Past
        // what jitter makes, the raw reading stands.
        let rawQueue = networkQueueUS ?? 0
        if rawQueue >= Self.jitterCeilingUS {
            growthQueue = max(growthQueue, rawQueue)
        } else if pathQueueAtUS != 0,
                  nowUS <= pathQueueAtUS || nowUS - pathQueueAtUS <= Self.growthQueueFilterUS {
            growthQueue = min(growthQueue, pathQueueUS)
            cutQueue = min(cutQueue, pathQueueUS)
        }
        // A queue we aren't feeding isn't ours to drain: with nothing backed
        // up here and well under half the rate handed, cutting again only
        // walks the cap to the floor (measured: a 6 s queue at a quiet connect)
        // — hold instead. A burst that does queue backs up and cuts.
        // Over the last second, not this window: a queue in the path holds
        // what was sent up to its own depth ago, and right after a cut the
        // gate makes the current window look quiet (relay rig p95 59–64 →
        // 79–137 ms judging by one window).
        let offered = Int(UInt64(max(0, windowHanded)) &* 1_000_000 / max(elapsed, 1))
        offeredRing[offeredRingNext] = offered
        offeredRingNext = (offeredRingNext + 1) % offeredRing.count
        let notOurs = rate > 0 && !backlogged && offeredRing.max()! * 2 < rate
        var cleanProbe = false
        var cut = false
        if cutQueue > Self.queueHighUS, rate > 0 || sample > 0, !notOurs {
            guard nowUS &- lastBackoffUS >= Self.backoffHoldUS else {
                headroomCleanWindows = 0
                headroomPressure = false
                startWindow(nowUS, backlogBytes)
                return rate != rateBefore
            }
            lastBackoffUS = nowUS
            // The network is holding what we sent: whatever the drain says,
            // deliver less until it empties. Unmeasured (the host's send
            // queue never backed up — e.g. a 150 ms tether: `vlink
            // unmeasured`, queue standing at 80–100 ms): start from what is
            // being sent, so the encoder gets a cap at all.
            let excess = Double(cutQueue - Self.queueHighUS) / 1_000_000
            // With a startup cap in force, cut from the cap: a quiet screen
            // sends far less than it allows, and cutting from that (~27 KB/s
            // at a connect with a 200 ms queue) would land on the 0.3 Mbit/s
            // floor and take minutes to probe back.
            let base = rate > 0 ? rate : max(sample, (startupCap ?? 0) / 8)
            // A pushback on a probe (or the first one) sets W_max. Repeated
            // cuts while a hiccup's queue drains don't: they would erase the
            // memory the recovery needs.
            if grewSinceBackoff || pushbackRate == 0 { pushbackRate = Double(base) }
            grewSinceBackoff = false
            cleanProbeWindows = 0
            rate = Int(Double(base) * max(Self.minBackoffFactor, Self.backoffFactor - excess * 2))
            if old == 0 { tokens = 0 }
            backoffs += 1
            cut = true
        } else if stalled {
            stalledWindows += 1
            cleanProbeWindows = 0
        } else if backlogged {
            linkMeasurements += 1
            lastLinkDrain = sample
            cleanProbeWindows = 0
            rate = rate == 0 ? sample : (rate * 3 + sample) / 4
            if old == 0 { tokens = 0 }
            // A first measurement (or a drain that halves the rate) taken in
            // a stall: remember what was being sent before it.
            if old == 0 || rate * 2 < old {
                pushbackRate = max(pushbackRate, Double(max(old, lastSentRate)))
            }
        } else if rate > 0 {
            // App-limited: the link carried everything offered. A lower
            // bound — raise to it, and probe past it while the path is clean
            // and actually in use (an idle screen proves nothing). Never the
            // first estimate: until a backlogged window measures the link,
            // there is nothing to gate against (a link that never backlogs
            // is never throttled).
            let used = sample * 2 >= rate
            rate = max(rate, sample)
            lastSentRate = sample
            if used, growthQueue < Self.queueLowUS {
                cleanProbeWindows += 1
                let factor: Double
                if recovering {
                    factor = Self.recoveryProbeFactor
                } else if cleanProbeWindows > Self.cleanProbeRampWindows {
                    factor = Self.cleanProbeFactor
                } else {
                    factor = Self.probeFactor
                }
                rate = Int(Double(rate) * factor)
                grewSinceBackoff = true
                cleanProbe = true
            } else if growthQueue >= Self.queueLowUS {
                cleanProbeWindows = 0
            }
        }
        // What the viewer has actually received bounds every reading taken
        // here: on a deep buffer, bytes leave the host faster than the link
        // carries them. Do not clamp during a clean app-limited probe or a
        // quiet, queue-free window, or a stale 60 s queued span holds video
        // below 0.9× itself for a full minute (or snaps a 34 Mbit/s Wi-Fi
        // stream down to 5 Mbit/s on a 250 ms pause) even when the path is
        // empty.
        if rate > 0, linkCapacity > 0, !cleanProbe, (backlogged || growthQueue >= Self.queueLowUS) {
            rate = min(rate, Int(Double(linkCapacity) * Self.linkHeadroom))
        }
        if rate == 0, linkCapacity > 0 {
            // The startup ramp too: on clean readings it grows to uncapped,
            // past a link that has shown its size.
            let startupClean = !backlogged && growthQueue < Self.queueLowUS
                && (startupCap.map { sample * 8 * 2 >= $0 } ?? false)
            if !startupClean {
                startupCap = min(startupCap ?? Int.max, Int(Double(linkCapacity * 8) * Self.linkHeadroom))
            }
        }
        if headroom {
            if cut || stalled { endHeadroom() }
        } else {
            // Clean, with the estimate at the ceiling (or the startup ramp past it, uncapped)
            // and the stream carrying at least half of it.
            let atCeiling = rate > 0 ? rate >= Self.maxRate : startupCap == nil
            let clean = !backlogged && !stalled && !cut && !recovering && !headroomPressure
                && growthQueue <= Self.headroomQueueUS && rawQueue < Self.jitterCeilingUS
                && backlogBytes < queueLimitBytes
            headroomCleanWindows = clean && atCeiling && sample * 2 >= Self.maxRate ? headroomCleanWindows + 1 : 0
            if headroomCleanWindows >= headroomEnterWindows {
                headroom = true
                headroomCleanWindows = 0
                headroomEntries += 1
            }
        }
        headroomPressure = false
        if rate > 0 { rate = min(ceilingRate, max(Self.minRate, rate)) }
        // Recovery mode: entered by a cut deep below the pushback rate (a
        // hiccup), left once most of the way back.
        pushbackRate *= Self.pushbackDecayPerWindow
        if rate > 0 && pushbackRate > 0 {
            if Double(rate) < pushbackRate * Self.recoveryEnter && rate < old { recovering = true }
            if Double(rate) >= pushbackRate * Self.recoveryExit { recovering = false }
        }
        if rate == 0 && !stalled {
            lastSentRate = sample
            // Startup ramp: a clean path carrying at least half the cap.
            // Clean is the growth filter's reading (its minimum over 300 ms),
            // not the raw one: jitter blocked the ramp for good; a queue the
            // ramp builds stands through the window and stops it there.
            if let cap = startupCap, !backlogged, growthQueue < Self.queueLowUS,
               sample * 8 * 2 >= cap {
                let next = Int(Double(cap) * Self.startupProbeFactor)
                startupCap = next >= Self.maxRate * 8 ? nil : next
            }
        }
        startWindow(nowUS, backlogBytes)
        return rate != rateBefore || (rate == 0 && startupCap != oldStartup)
    }

    /// The network queue that stands (µs): the minimum reading in the last
    /// `growthQueueFilterUS`, nil with none (no video ticks, or no RTT view).
    public func standingQueueUS(nowUS: UInt64) -> UInt64? {
        var m = UInt64.max
        for (t, q) in queueRing where t != 0 && nowUS &- t <= Self.growthQueueFilterUS { m = min(m, q) }
        return m == .max ? nil : m
    }

    /// Min of the readings in the last `window` µs (0 with none).
    private func standingQueueUS(nowUS: UInt64, window: UInt64) -> UInt64 {
        var m = UInt64.max
        for (t, q) in queueRing where t != 0 && nowUS &- t <= window { m = min(m, q) }
        return m == .max ? 0 : m
    }

    /// May a new frame be submitted with `backlogBytes` still unsent? Any
    /// single frame (an IDR) may, whatever its size, once the backlog is
    /// under the limit.
    public func allowsFrame(backlogBytes: Int) -> Bool {
        backlogBytes < gateLimitBytes && hasSendBudget
    }

    private var hasSendBudget: Bool { rate == 0 || tokens > 0 }

    /// `allowsFrame` refused a frame at this backlog. True when only the LAN
    /// target did.
    @discardableResult
    public mutating func noteGateSkip(backlogBytes: Int) -> Bool {
        guard hasSendBudget, backlogBytes >= gateLimitBytes, backlogBytes < queueLimitBytes else { return false }
        lanGateSkips += 1
        return true
    }

    /// The gate's target now, µs.
    public var effectiveTargetQueueUS: Int { headroom ? lanTargetQueueUS : Self.targetQueueUS }

    /// The most backlog a new frame may be queued behind.
    public var gateLimitBytes: Int { limitBytes(targetUS: effectiveTargetQueueUS) }

    /// The backlog that says the link is backed up: it ends a headroom unlock
    /// (or keeps one from starting) and counts as bandwidth pressure.
    /// `targetQueueUS` always, not the gate's target: at that, the first
    /// frame the LAN target held back would end the unlock it depends on.
    public var queueLimitBytes: Int { limitBytes(targetUS: Self.targetQueueUS) }

    private func limitBytes(targetUS: Int) -> Int {
        rate == 0 ? Self.initialQueueBytes : max(Self.minQueueBytes, rate * targetUS / 1_000_000)
    }

    /// Encoder average-bitrate cap in bits/s: from the measured rate, else
    /// the startup ramp (nil = uncapped: the ramp reached the ceiling).
    public var bitrateCap: Int? {
        rate == 0 ? startupCap : Int(Double(rate * 8) * Self.capFraction)
    }

    private mutating func startWindow(_ nowUS: UInt64, _ backlog: Int) {
        windowStartUS = nowUS
        windowStartBacklog = backlog
        windowHanded = 0
        windowAlwaysBacklogged = backlog > 0
    }
}
