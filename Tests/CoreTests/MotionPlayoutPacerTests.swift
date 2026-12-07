import Testing
import GlassActCore
import GlassActTestSupport

/// `MotionPlayoutPacer` (§5 "Pre-tick prep", Wave 8.2): no delay unless video
/// has moved steadily and jittered for a while, never more than a frame, and
/// back to none at once on input or an idle gap.
@Suite struct MotionPlayoutPacerTests {
    static let frame: UInt64 = 16_667
    /// The Host's clock runs this far from the Viewer's (cancels in the spread).
    static let clockOffset: UInt64 = 7_000_000_000
    static let baseTransit: UInt64 = 20_000

    /// A 60 fps stream from `startUS` with per-frame extra transit `jitter(i)`:
    /// (arrival, capture) pairs.
    static func stream(count: Int, startUS: UInt64 = 1_000_000, intervalUS: UInt64 = frame,
                       jitter: (Int) -> UInt64) -> [(arrival: UInt64, capture: UInt64)] {
        (0..<count).map { i in
            let capture = clockOffset + startUS + UInt64(i) * intervalUS
            return (startUS + UInt64(i) * intervalUS + baseTransit + jitter(i), capture)
        }
    }

    /// Alternating early/late frames: 8 ms of spread.
    static func jittery(_ i: Int) -> UInt64 { i % 2 == 0 ? 0 : 8_000 }

    @Test func losslessOnlyUpdatesNeverWait() {
        var pacer = MotionPlayoutPacer()
        // Typing echoes (~8 a second) and a 60 fps lossless churn, both jittery.
        for (arrival, capture) in Self.stream(count: 40, intervalUS: 125_000, jitter: Self.jittery) {
            #expect(pacer.arrival(nowUS: arrival, video: false, captureUS: capture, lastInputUS: 0) == 0)
        }
        for (arrival, capture) in Self.stream(count: 120, startUS: 9_000_000, jitter: Self.jittery) {
            #expect(pacer.arrival(nowUS: arrival, video: false, captureUS: capture, lastInputUS: 0) == 0)
        }
        #expect(!pacer.isEngaged)
    }

    /// Clicks: input, then the echo lands (a burst of video frames, say a
    /// menu fading in). The input keeps the pacer at zero throughout.
    @Test func sparseClicksNeverWait() {
        var pacer = MotionPlayoutPacer()
        var t: UInt64 = 2_000_000
        for _ in 0..<10 {
            let input = t
            for (arrival, capture) in Self.stream(count: 12, startUS: t + 30_000, jitter: Self.jittery) {
                #expect(pacer.arrival(nowUS: arrival, video: true, captureUS: capture, lastInputUS: input) == 0)
            }
            t += 900_000 // a click every 0.9 s
        }
        #expect(!pacer.isEngaged)
    }

    @Test func theStartOfMotionNeverWaits() {
        var pacer = MotionPlayoutPacer()
        let frames = Self.stream(count: 30, jitter: Self.jittery)
        for (i, (arrival, capture)) in frames.enumerated() {
            let hold = pacer.arrival(nowUS: arrival, video: true, captureUS: capture, lastInputUS: 0)
            if i < 5 { #expect(hold == 0, "frame \(i) of the motion's start waited \(hold) µs") }
        }
        #expect(pacer.isEngaged, "six jittery frames in a row engage it")
    }

    /// Sustained jittery 60 fps video: engaged, every hold within a frame,
    /// and each frame's playout time (arrival + hold) on its capture cadence.
    @Test func sustainedJitteryVideoWaitsAtMostAFrame() {
        var pacer = MotionPlayoutPacer()
        var rng = SplitMix64(seed: 82)
        var playoutLessCapture: [Int64] = []
        var held = 0
        for (i, (arrival, capture)) in Self.stream(count: 300, jitter: { _ in UInt64(rng.int(0..<12_000)) }).enumerated() {
            let hold = pacer.arrival(nowUS: arrival, video: true, captureUS: capture, lastInputUS: 0)
            #expect(hold <= Self.frame)
            #expect(hold <= pacer.delayUS)
            if hold > 0 { held += 1 }
            if i >= 20 { playoutLessCapture.append(Int64(arrival + hold) - Int64(capture - Self.clockOffset)) }
        }
        #expect(pacer.isEngaged)
        #expect(held > 100, "most frames that came early waited for their phase (\(held))")
        // The playout phase moves only as the window's earliest transit and
        // spread do, by far less than the 12 ms of arrival jitter.
        let spread = (playoutLessCapture.max() ?? 0) - (playoutLessCapture.min() ?? 0)
        #expect(spread < 9_000)
        // Against no pacer: the arrival phase spreads over the full jitter.
        let arrivals = Self.stream(count: 300, jitter: { _ in UInt64(rng.int(0..<12_000)) })
            .map { Int64($0.arrival) - Int64($0.capture - Self.clockOffset) }
        #expect(spread < (arrivals.max()! - arrivals.min()!))
    }

    /// Two-phase jitter (early, late, early, ...): the early frames wait
    /// exactly the spread, so every frame plays out on the late phase.
    @Test func alternatingJitterLinesFramesUpOnTheLatePhase() {
        var pacer = MotionPlayoutPacer()
        for (i, (arrival, capture)) in Self.stream(count: 40, jitter: Self.jittery).enumerated() {
            let hold = pacer.arrival(nowUS: arrival, video: true, captureUS: capture, lastInputUS: 0)
            guard i >= 8 else { continue }
            #expect(hold == (i % 2 == 0 ? 8_000 : 0), "frame \(i)")
            #expect(arrival + hold - (capture - Self.clockOffset) == Self.baseTransit + 8_000)
        }
    }

    @Test func steadyVideoNeverWaits() {
        var pacer = MotionPlayoutPacer()
        for (arrival, capture) in Self.stream(count: 200, jitter: { $0 % 3 == 0 ? 3_500 : 0 }) {
            #expect(pacer.arrival(nowUS: arrival, video: true, captureUS: capture, lastInputUS: 0) == 0)
        }
        #expect(!pacer.isEngaged)
    }

    @Test func videoUnderTwentyFiveFramesASecondNeverWaits() {
        var pacer = MotionPlayoutPacer()
        for (arrival, capture) in Self.stream(count: 100, intervalUS: 45_000, jitter: Self.jittery) {
            #expect(pacer.arrival(nowUS: arrival, video: true, captureUS: capture, lastInputUS: 0) == 0)
        }
        #expect(!pacer.isEngaged)
    }

    @Test func inputResetsAtOnce() {
        var pacer = MotionPlayoutPacer()
        let frames = Self.stream(count: 120, jitter: Self.jittery)
        var engagedBefore = false
        let inputAt = frames[40].arrival - 1_000
        for (i, (arrival, capture)) in frames.enumerated() {
            let input: UInt64 = i >= 40 ? inputAt : 0
            let hold = pacer.arrival(nowUS: arrival, video: true, captureUS: capture, lastInputUS: input)
            if i == 39 { engagedBefore = pacer.isEngaged }
            if i >= 40 && arrival < inputAt + pacer.inputHoldoffUS {
                #expect(hold == 0 && !pacer.isEngaged, "frame \(i): within the input hold-off")
            }
            if i >= 40 && arrival >= inputAt + pacer.inputHoldoffUS && arrival < inputAt + pacer.inputHoldoffUS + 5 * Self.frame {
                #expect(hold == 0, "frame \(i): the motion builds up again after the hold-off")
            }
        }
        #expect(engagedBefore)
        #expect(pacer.isEngaged, "engaged again once the hold-off passed and the motion built up")
        // An input noted just after the arrival time was read counts too.
        var p2 = MotionPlayoutPacer()
        for (arrival, capture) in frames.prefix(30) { p2.arrival(nowUS: arrival, video: true, captureUS: capture, lastInputUS: 0) }
        #expect(p2.isEngaged)
        let (arrival, capture) = frames[30]
        #expect(p2.arrival(nowUS: arrival, video: true, captureUS: capture, lastInputUS: arrival + 50) == 0)
        #expect(!p2.isEngaged)
    }

    @Test func idleResetsAtOnce() {
        var pacer = MotionPlayoutPacer()
        for (arrival, capture) in Self.stream(count: 30, jitter: Self.jittery) {
            pacer.arrival(nowUS: arrival, video: true, captureUS: capture, lastInputUS: 0)
        }
        #expect(pacer.isEngaged)
        // 200 ms without video: the next frames are a new motion's start.
        let resumed = Self.stream(count: 12, startUS: 1_000_000 + 30 * Self.frame + 200_000, jitter: Self.jittery)
        for (i, (arrival, capture)) in resumed.enumerated() {
            let hold = pacer.arrival(nowUS: arrival, video: true, captureUS: capture, lastInputUS: 0)
            if i < 5 { #expect(hold == 0, "frame \(i) after the idle gap") }
        }
        // A lossless update after an idle gap resets it as well.
        var p2 = MotionPlayoutPacer()
        for (arrival, capture) in Self.stream(count: 30, jitter: Self.jittery) {
            p2.arrival(nowUS: arrival, video: true, captureUS: capture, lastInputUS: 0)
        }
        p2.arrival(nowUS: 1_000_000 + 30 * Self.frame + 100_000, video: false, captureUS: 1, lastInputUS: 0)
        #expect(!p2.isEngaged)
    }

    @Test func noCaptureTimeNeverWaits() {
        var pacer = MotionPlayoutPacer()
        for (arrival, _) in Self.stream(count: 60, jitter: Self.jittery) {
            #expect(pacer.arrival(nowUS: arrival, video: true, captureUS: 0, lastInputUS: 0) == 0)
        }
        #expect(!pacer.isEngaged)
    }

    /// Anything at all: never more than a frame.
    @Test func holdsAreBoundedByAFrame() {
        var rng = SplitMix64(seed: 8_2)
        var pacer = MotionPlayoutPacer()
        var now: UInt64 = 1_000_000
        var capture: UInt64 = 50_000_000
        var input: UInt64 = 0
        var engaged = 0
        for _ in 0..<20_000 {
            now += UInt64(rng.int(0..<60_000))
            capture += UInt64(rng.int(0..<40_000))
            if rng.int(0..<200) == 0 { input = now - UInt64(rng.int(0..<2_000)) }
            let hold = pacer.arrival(nowUS: now, video: rng.int(0..<10) != 0, captureUS: capture &+ UInt64(rng.int(0..<200_000)),
                                     lastInputUS: input)
            #expect(hold <= Self.frame)
            if pacer.isEngaged { engaged += 1 }
        }
        #expect(engaged > 0, "the fuzz reached the engaged state")
    }
}
