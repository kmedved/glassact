/// darko-display Wave 10A (§4.6): whether a moving region's video fits the link at the size it's
/// coded at, and the motion scale's ladder — the share of the region, each way, its HEVC is coded
/// at (`VTHEVCRegionEncoder.setMotionScale`, `WireCaps.videoReducedHEVC`).
///
/// Live on an iPhone hotspot (2026-12-07, 2.5–4.8 Mbit/s): a full-width 4K scroll coded at the
/// frame-QP ceiling (`VTHEVCRegionEncoder.defaultMaxFrameQP`) came out at 19–29 KB a frame,
/// where 30 frames a second on 3 Mbit/s leave 12.5. The ceiling is a quality floor the average
/// bitrate can't override, so the bytes over the cap came out of frame rate through the send gate
/// (`VideoRateController.allowsFrame`): 15–23 frames a second, 41–63 skipped every 2 s, glass to
/// glass p50 93 / p95 353 ms. Fewer pixels a frame is what fits ~24 frames a second on such a link.
///
/// Wave 11 (live, Studio ↔ Air on 5G, 6.75–12 Mbit/s, 2026-12-07): the ladder never stepped in
/// Hybrid Auto. It judged only a link with no room (`LinkRoomPolicy`), and a 5G link delivers 6
/// Mbit/s in some second of any ten, so it always had room, while 4K motion at the QP floor wants
/// 30–50 Mbit/s. Compressed, whose caps keep delivery under 6 Mbit/s, never had room, so its ladder
/// stepped (75 → 67 %) and ran at 56 fps, 53 ms glass to glass. The judgement is now whether the
/// motion fits the link it measured, whatever the room bit says.
///
/// The judgement, once a `windowUS` of motion (a window in which captures came: frames went to
/// the encoder or the gate skipped them; one the gate starved runs on until it has `minFrames`, up
/// to `maxWindowUS`), against the link's measured capacity (`evaluate`'s `capacityBps`: the lower
/// of the rate controller's cap and the link's recent queued capacity; nil on a fast link, below):
/// - **Over budget**: what the encoder made, at the frame rate the captures came at (at least
///   `targetFPS`, at most `maxDemandFPS`: a 60 fps scroll's bottleneck isn't hidden by a 24 fps
///   floor), is more than `overBudgetFactor` × the capacity, and the gate skipped more than
///   `skipShareMin` of the captures for the network (the backlog or the send budget, not a busy
///   encoder). Only with a cap measured from the link's drain (not the startup ramp's) and a
///   capacity no more than `maxCapBps`.
/// - **A fast link never steps down** (the LAN guard): no capacity (nil — no cap at all, the LAN
///   headroom unlock in force, the controller at its ceiling, or a measured capacity over
///   `maxCapBps`, which the engine decides) is never over budget, whatever a moment's skips say; a
///   ping spike on quiet Wi-Fi moves nothing. RTT and the path's kind play no part.
/// - **Step down** after `downWindows` over-budget windows in a row (one, when the frames want over
///   `severeFactor` × the capacity), at least `dwellUS` after the last change, straight to the
///   largest level whose frames would fit `fitTarget` × the capacity (`fitLevel`), not one level a
///   dwell, when the Viewer measured the link (one level a dwell on the rate controller's cap
///   alone). 50 % only on a capacity of `halfMaxCapBps` or less, a third only on `thirdMaxCapBps`
///   or less (`maxLevel`): 5G stays at 75 or 67 %.
/// - **Step up** one level after `upCleanWindows` clean windows in a row (few skips, and the frames
///   at the next level's pixel count would fit under `upHeadroom` × the capacity — or, on a fast
///   link, few skips alone), at least `upDwellUS` after the last change: no 75 ↔ 100 oscillation.
/// - Over budget needs a fresh observation of the link in the window (`evaluate`'s `evidence`: a
///   backlogged video window's drain, or a receiver-reported queued span), never a queue-delay cut
///   alone (a Wi-Fi radio's doze).
///
/// Plain value type, engine-queue confined, deterministic for tests. The engine acts on it only
/// with `HostEngine.motionScaleLadder` (the scale) or `thinLinkMotionRelief` (the stamp-gap cap
/// and the frame-QP relief); the judgement runs either way and costs a few additions a frame.
struct MotionScaleLadder: Sendable {
    /// Percent of the region each way: 75 % first (Wave 11), then 67, 50 and a third.
    static let levels = [100, 75, 67, 50, 33]
    static let windowUS: UInt64 = 1_000_000
    static let targetFPS = 24
    /// The frame rate demand is judged at, at most: the captures' own rate, up to 60.
    static let maxDemandFPS = 60
    static let overBudgetFactor = 1.3
    static let skipShareMin = 0.3
    static let downWindows = 2
    static let upCleanWindows = 5
    static let upHeadroom = 0.75
    /// A step down goes to the largest level whose frames would fit this share of the capacity.
    /// (0.8, not 0.7: over budget starts at 1.3 × the capacity and 75 % keeps 56 % of the pixels, so
    /// at 0.7 a step would always skip 75 %; the prediction scales bytes with the pixel count, which
    /// overstates them — HEVC's bytes shrink slower than the area.)
    static let fitTarget = 0.8
    static let cleanSkipShareMax = 0.05
    static let dwellUS: UInt64 = 3_000_000
    static let upDwellUS: UInt64 = 8_000_000
    /// Frames delivered in a window before it judges anything; a window with fewer runs on, up to
    /// `maxWindowUS`, and is judged on what it has (or the last window's frame size).
    static let minFrames = 3
    static let maxWindowUS: UInt64 = 4_000_000
    /// What the encoder made over this × the capacity is over budget in one window.
    static let severeFactor = 4.0
    static let thirdMaxCapBps = 1_500_000
    static let halfMaxCapBps = 5_000_000
    /// A capacity over this is a fast link (LAN, good Wi-Fi): never judged. 4K HEVC motion at the
    /// QP floor wants 30–50 Mbit/s; the rate controller at its ceiling caps 28.9 Mbit/s.
    static let maxCapBps = 28_000_000

    private(set) var level = 0
    var percent: Int { Self.levels[level] }
    /// The last judged window was over budget.
    private(set) var overBudget = false
    /// Windows judged over budget, session-long (the Host's activity line).
    private(set) var overBudgetWindows = 0
    private var windowStartUS: UInt64 = 0
    private var frames = 0
    private var bytes = 0
    private var submits = 0
    private var networkSkips = 0
    private var overStreak = 0
    private var cleanStreak = 0
    private var lastChangeUS: UInt64 = 0
    /// The last judged window's mean frame size (bytes).
    private var lastBytesPerFrame = 0
    /// `evaluate`'s `evidence` at the last window's close.
    private var lastEvidence = 0
    /// The last judged window's demand (bit/s at its frame rate), for the step down's fit.
    private(set) var lastDemandBps = 0.0

    /// A frame went to the encoder.
    mutating func noteSubmitted() { submits += 1 }
    /// The send gate skipped a capture for the network.
    mutating func noteNetworkSkip() { networkSkips += 1 }
    /// A delivered frame that wasn't a sync frame (a keyframe's size says nothing of motion).
    mutating func noteFrame(bytes count: Int) {
        frames += 1
        bytes += count
    }

    /// Back to full size (the link has room again, or a test): the next region forms at it.
    mutating func reset(nowUS: UInt64) {
        if level != 0 { lastChangeUS = nowUS }
        level = 0
        overBudget = false
        overStreak = 0
        cleanStreak = 0
        startWindow(nowUS)
    }

    /// The pixels a frame at `percent` each way, relative to full size.
    static func area(_ percent: Int) -> Double { Double(percent * percent) / 10_000 }

    /// Once a video tick. `capacityBps`: the link's measured capacity the motion is judged against
    /// (bit/s; nil: a fast link, never over budget); `measured`: the cap is from a measured drain,
    /// not the startup ramp; `linkMeasured`: the capacity is the Viewer's measurement of the link,
    /// not only the rate controller's cap (backed off under congestion, early in a session far
    /// below the link) — a step down jumps levels only on that, else it goes one level; `steps`:
    /// the ladder may move (false: only `overBudget` is judged, the level stays at full size).
    /// Returns the new level's percent when it changed.
    mutating func evaluate(nowUS: UInt64, capacityBps: Int?, measured: Bool, linkMeasured: Bool = true,
                           evidence: Int = 0, steps: Bool = true) -> Int? {
        if windowStartUS == 0 {
            startWindow(nowUS)
            lastEvidence = evidence
            return nil
        }
        let elapsed = nowUS &- windowStartUS
        guard elapsed >= Self.windowUS else { return nil }
        let fast = capacityBps.map { $0 <= 0 || $0 > Self.maxCapBps } ?? true
        // A window the gate starved (frames seconds apart on a thin link) runs on until it has a
        // frame to size, up to `maxWindowUS`.
        guard frames >= Self.minFrames || elapsed >= Self.maxWindowUS || fast else { return nil }
        defer { startWindow(nowUS) }
        // A fresh observation of the link in this window: a backlogged video window that measured
        // the drain, or a receiver-reported queued span (`evidence` moved). A queue-delay cut alone
        // (a Wi-Fi radio's doze) never steps the scale down.
        let fresh = evidence != lastEvidence
        lastEvidence = evidence
        let captures = submits + networkSkips
        guard captures > 0 else { return nil }  // no motion: the streaks hold
        if frames > 0 { lastBytesPerFrame = bytes / frames }
        let skipShare = Double(networkSkips) / Double(captures)
        let lowSkips = frames >= Self.minFrames && skipShare < Self.cleanSkipShareMax
        let capacity = Double(capacityBps ?? 0)
        if fast {
            // A fast link: never over budget; clean once the frames go out without skips.
            overBudget = false
            overStreak = 0
            cleanStreak = lowSkips ? cleanStreak + 1 : 0
        } else {
            guard lastBytesPerFrame > 0 else {
                cleanStreak = 0
                return nil
            }
            let fps = min(Double(Self.maxDemandFPS),
                          max(Double(Self.targetFPS), Double(captures) * 1_000_000 / Double(elapsed)))
            let demand = Double(lastBytesPerFrame) * 8 * fps
            overBudget = measured && fresh && demand > Self.overBudgetFactor * capacity
                && skipShare > Self.skipShareMin
            lastDemandBps = demand
            if overBudget {
                overBudgetWindows += 1
                // Far over (a frame worth seconds of the link): one window is evidence enough.
                overStreak = demand > Self.severeFactor * capacity ? max(overStreak + 1, Self.downWindows)
                    : overStreak + 1
                cleanStreak = 0
            } else {
                overStreak = 0
                let next = level > 0 ? Self.levels[level - 1] : percent
                let nextDemand = demand * Self.area(next) / Self.area(percent)
                cleanStreak = lowSkips && nextDemand <= Self.upHeadroom * capacity ? cleanStreak + 1 : 0
            }
        }
        guard steps else { return nil }
        let deepest = maxLevel(capacityBps: capacityBps)
        if overStreak >= Self.downWindows, level < deepest,
           lastChangeUS == 0 || nowUS &- lastChangeUS >= Self.dwellUS {
            let target = linkMeasured ? fitLevel(demandBps: lastDemandBps, capacityBps: capacity, deepest: deepest)
                : level + 1
            return step(to: target, nowUS: nowUS)
        }
        if level > 0, cleanStreak >= Self.upCleanWindows, nowUS &- lastChangeUS >= Self.upDwellUS {
            return step(to: level - 1, nowUS: nowUS)
        }
        return nil
    }

    /// The deepest level this capacity allows: 50 % only on the weakest links, a third only on the
    /// thinnest; anything faster (5G) stops at 67 %.
    func maxLevel(capacityBps: Int?) -> Int {
        guard let capacity = capacityBps, capacity > 0 else { return 0 }
        if capacity <= Self.thirdMaxCapBps { return Self.levels.count - 1 }
        if capacity <= Self.halfMaxCapBps { return Self.levels.count - 2 }
        return Self.levels.count - 3
    }

    /// The level a step down goes to: the largest (from the next one down) whose frames, at the
    /// demand measured at this level, would fit `fitTarget` × the capacity; else the deepest.
    func fitLevel(demandBps: Double, capacityBps: Double, deepest: Int) -> Int {
        let here = Self.area(percent)
        var candidate = min(level + 1, deepest)
        while candidate < deepest, demandBps * Self.area(Self.levels[candidate]) / here > Self.fitTarget * capacityBps {
            candidate += 1
        }
        return candidate
    }

    private mutating func step(to target: Int, nowUS: UInt64) -> Int {
        level = min(Self.levels.count - 1, max(0, target))
        lastChangeUS = nowUS
        overStreak = 0
        cleanStreak = 0
        return percent
    }

    private mutating func startWindow(_ nowUS: UInt64) {
        windowStartUS = max(nowUS, 1)
        frames = 0
        bytes = 0
        submits = 0
        networkSkips = 0
    }
}
