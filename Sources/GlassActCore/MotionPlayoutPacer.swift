/// §5 "Pre-tick prep" (Wave 8.2, `RuntimeToggle.viewerMotionPlayoutDelay`):
/// how long the pre-tick ring holds a prepared frame before a display tick
/// may flip it. Zero, except during sustained, jittery video motion, where up
/// to one frame of delay puts each frame back on its capture cadence: a frame
/// that arrived early waits for the phase of the latest arrivals, so a jittery
/// 60 fps stream shows one frame per tick instead of two on one tick (one of
/// them never seen) and none on the next.
///
/// Strictly no delay for lossless-only updates (typing, clicks, a settle),
/// the start of motion (fewer than `minStreak` video frames in a row), video
/// slower than one frame per `maxGapUS` (25 fps), steady arrivals (transit
/// spread ≤ `engageJitterUS`), and for `inputHoldoffUS` after the person's
/// input. Back to none at once on input or an idle gap. Never more than
/// `frameIntervalUS`.
///
/// Jitter is the spread of transit times (arrival on this Viewer's clock
/// minus capture on the Host's: the clocks' offset cancels in the spread)
/// over the last `window` video frames. A frame's hold is that spread
/// (capped at a frame) less how late it came against the window's earliest:
/// the latest arrivals flip as soon as they're ready, earlier ones wait for
/// their phase. Pure and deterministic, no allocation; engine queue (the
/// ring's `prepare`).
public struct MotionPlayoutPacer: Sendable, Equatable {
    public static let window = 8

    /// The display's frame: the most a frame is ever held.
    public var frameIntervalUS: UInt64
    /// Video frames in a row (each within `maxGapUS` of the last) before any delay.
    public var minStreak: Int
    /// Longer than this between video frames ends the motion (25 fps).
    public var maxGapUS: UInt64
    /// Transit spread at or under this is steady: no delay.
    public var engageJitterUS: UInt64
    /// No delay for this long after the person's input.
    public var inputHoldoffUS: UInt64

    private var transits = SIMD8<Int64>(repeating: 0)
    private var filled = 0
    private var next = 0
    private var streak = 0
    private var lastVideoUS: UInt64 = 0
    /// The delay the motion currently earns (0: not engaged).
    public private(set) var delayUS: UInt64 = 0

    public init(frameIntervalUS: UInt64 = 16_667, minStreak: Int = 6, maxGapUS: UInt64 = 40_000,
                engageJitterUS: UInt64 = 4_000, inputHoldoffUS: UInt64 = 500_000) {
        self.frameIntervalUS = frameIntervalUS
        self.minStreak = max(1, minStreak)
        self.maxGapUS = maxGapUS
        self.engageJitterUS = engageJitterUS
        self.inputHoldoffUS = inputHoldoffUS
    }

    /// Smoothing sustained jittery motion now: frames get a hold.
    public var isEngaged: Bool { delayUS > 0 }

    /// Changes landed at `nowUS` (the Viewer's clock, µs): `video` when they
    /// include decoded video, `captureUS` the newest capture time among them
    /// (the Host's clock; 0 = unknown), `lastInputUS` the person's latest
    /// input (the Viewer's clock; 0 = none). Returns how long to hold them
    /// before a tick may flip them, 0 ... `frameIntervalUS`.
    @discardableResult
    public mutating func arrival(nowUS: UInt64, video: Bool, captureUS: UInt64, lastInputUS: UInt64) -> UInt64 {
        // Input: back to none at once, and for the hold-off after it (an
        // input noted just after `nowUS` was read counts as now).
        if lastInputUS != 0, lastInputUS >= nowUS || nowUS - lastInputUS < inputHoldoffUS {
            reset()
            return 0
        }
        // An idle gap ends the motion, whatever landed after it.
        if lastVideoUS != 0, nowUS > lastVideoUS, nowUS - lastVideoUS > maxGapUS { reset() }
        guard video else { return 0 }
        guard captureUS != 0 else { // nothing to place it on the cadence by
            reset()
            return 0
        }
        lastVideoUS = nowUS
        let transit = Int64(bitPattern: nowUS) &- Int64(bitPattern: captureUS)
        transits[next] = transit
        next = (next + 1) % Self.window
        filled = min(filled + 1, Self.window)
        streak += 1
        guard streak >= minStreak else {
            delayUS = 0
            return 0
        }
        var lo = transits[0], hi = transits[0]
        for i in 1..<filled {
            lo = min(lo, transits[i])
            hi = max(hi, transits[i])
        }
        let spread = UInt64(clamping: hi &- lo)
        guard spread > engageJitterUS else {
            delayUS = 0
            return 0
        }
        delayUS = min(spread, frameIntervalUS)
        let late = UInt64(clamping: transit &- lo)
        return late >= delayUS ? 0 : delayUS - late
    }

    /// Back to no delay: the motion has to build up again.
    public mutating func reset() {
        transits = SIMD8(repeating: 0)
        filled = 0
        next = 0
        streak = 0
        lastVideoUS = 0
        delayUS = 0
    }
}
