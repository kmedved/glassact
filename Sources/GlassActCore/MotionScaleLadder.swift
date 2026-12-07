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
/// The judgement, once a `windowUS` of motion (a window in which captures came: frames went to
/// the encoder or the gate skipped them; one the gate starved runs on until it has `minFrames`, up
/// to `maxWindowUS`):
/// - **Over budget**: what the encoder made, at `targetFPS`, is more than `overBudgetFactor` × the
///   rate controller's cap, and the gate skipped more than `skipShareMin` of the captures for the
///   network (the backlog or the send budget, not a busy encoder). Only on a link with a measured
///   cap (not the startup ramp's), no room (`LinkRoomPolicy`), and a cap no more than `maxCapBps`:
///   a fast link never steps down, whatever a moment's estimate says.
/// - **Step down** one level after `downWindows` over-budget windows in a row (one, when the frames
///   want over `severeFactor` × the cap), at least `dwellUS` after the last change. The smallest
///   level, a third, only on a cap of `thirdMaxCapBps` or less.
/// - **Step up** one level after `upCleanWindows` clean windows in a row (few skips, and the frames
///   at the next level's pixel count would still fit under `upHeadroom` × the cap — or, once the
///   link has room, few skips alone), at least `upDwellUS` after the last change.
/// - Over budget needs a fresh observation of the link in the window (`evaluate`'s `evidence`: a
///   backlogged video window's drain, or a receiver-reported queued span), never a queue-delay cut
///   alone (a Wi-Fi radio's doze).
///
/// Plain value type, engine-queue confined, deterministic for tests. The engine acts on it only
/// with `HostEngine.motionScaleLadder` (the scale) or `thinLinkMotionRelief` (the stamp-gap cap
/// and the frame-QP relief); the judgement runs either way and costs a few additions a frame.
struct MotionScaleLadder: Sendable {
    /// Percent of the region each way.
    static let levels = [100, 67, 50, 33]
    static let windowUS: UInt64 = 1_000_000
    static let targetFPS = 24
    static let overBudgetFactor = 1.3
    static let skipShareMin = 0.3
    static let downWindows = 2
    static let upCleanWindows = 5
    static let upHeadroom = 0.7
    static let cleanSkipShareMax = 0.05
    static let dwellUS: UInt64 = 3_000_000
    static let upDwellUS: UInt64 = 8_000_000
    /// Frames delivered in a window before it judges anything; a window with fewer runs on, up to
    /// `maxWindowUS`, and is judged on what it has (or the last window's frame size).
    static let minFrames = 3
    static let maxWindowUS: UInt64 = 4_000_000
    /// What the encoder made over this × the cap is over budget in one window.
    static let severeFactor = 4.0
    static let thirdMaxCapBps = 1_500_000
    static let maxCapBps = 12_000_000

    private(set) var level = 0
    var percent: Int { Self.levels[level] }
    /// The last judged window was over budget.
    private(set) var overBudget = false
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

    /// Once a video tick. `capBps`: the encoder cap the rate controller sets (nil: none);
    /// `measured`: the cap is from a measured drain rate, not the startup ramp; `hasRoom`:
    /// `LinkRoomPolicy`; `steps`: the ladder may move (false: only `overBudget` is judged, the
    /// level stays at full size). Returns the new level's percent when it changed.
    mutating func evaluate(nowUS: UInt64, capBps: Int?, measured: Bool, hasRoom: Bool, evidence: Int = 0,
                           steps: Bool = true) -> Int? {
        if windowStartUS == 0 {
            startWindow(nowUS)
            lastEvidence = evidence
            return nil
        }
        let elapsed = nowUS &- windowStartUS
        guard elapsed >= Self.windowUS else { return nil }
        // A window the gate starved (frames seconds apart on a thin link) runs on until it has a
        // frame to size, up to `maxWindowUS`.
        guard frames >= Self.minFrames || elapsed >= Self.maxWindowUS || hasRoom else { return nil }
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
        if hasRoom {
            // Room: never over budget; clean once the frames go out without skips (a room reading
            // while the gate still skips is a blip, not headroom).
            overBudget = false
            overStreak = 0
            cleanStreak = lowSkips ? cleanStreak + 1 : 0
        } else {
            guard lastBytesPerFrame > 0 else {
                cleanStreak = 0
                return nil
            }
            let demand = Double(lastBytesPerFrame) * 8 * Double(Self.targetFPS)
            let eligible = measured && fresh && (capBps ?? 0) > 0 && (capBps ?? .max) <= Self.maxCapBps
            let cap = Double(capBps ?? .max)
            overBudget = eligible && demand > Self.overBudgetFactor * cap && skipShare > Self.skipShareMin
            if overBudget {
                // Far over (a frame worth seconds of the link): one window is evidence enough.
                overStreak = demand > Self.severeFactor * cap ? max(overStreak + 1, Self.downWindows) : overStreak + 1
                cleanStreak = 0
            } else {
                overStreak = 0
                let next = level > 0 ? Self.levels[level - 1] : percent
                let nextDemand = demand * Self.area(next) / Self.area(percent)
                cleanStreak = lowSkips && nextDemand < Self.upHeadroom * cap ? cleanStreak + 1 : 0
            }
        }
        guard steps else { return nil }
        if overStreak >= Self.downWindows, level < maxLevel(capBps: capBps),
           lastChangeUS == 0 || nowUS &- lastChangeUS >= Self.dwellUS {
            return step(1, nowUS: nowUS)
        }
        if level > 0, cleanStreak >= Self.upCleanWindows, nowUS &- lastChangeUS >= Self.upDwellUS {
            return step(-1, nowUS: nowUS)
        }
        return nil
    }

    /// The deepest level this cap allows: a third only on the thinnest links.
    func maxLevel(capBps: Int?) -> Int {
        (capBps ?? .max) <= Self.thirdMaxCapBps ? Self.levels.count - 1 : Self.levels.count - 2
    }

    private mutating func step(_ by: Int, nowUS: UInt64) -> Int {
        level = min(Self.levels.count - 1, max(0, level + by))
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
