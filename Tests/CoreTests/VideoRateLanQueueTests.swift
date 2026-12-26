import Foundation
import Testing
@testable import GlassActCore

/// The send gate's LAN target (§4.9): while the headroom unlock holds, a new frame may wait behind
/// `lanTargetQueueUS` of video instead of `targetQueueUS`. Everywhere else the gate is 60 ms, and
/// what ends the unlock is 60 ms of backlog whatever the target.
@Suite struct VideoRateLanQueueTests {
    typealias Drive = LANHeadroomTests.Drive

    /// Measured at the ceiling, unlocked, and grown to 80 Mbit/s.
    static func unlocked(lanTargetUS: Int) -> Drive {
        var d = Drive()
        d.c.lanTargetQueueUS = lanTargetUS
        d.measureAtTheCeiling()
        d.windows(60, bytesPerSecond: VideoRateController.headroomMaxRate, queueUS: 5_000)
        d.windows(8, bytesPerSecond: 0, queueUS: 5_000)  // (the send budget back: `Drive` sends past the gate)
        #expect(d.c.headroom && d.c.rate == VideoRateController.headroomMaxRate, "setup: unlocked at 80 Mbit/s")
        return d
    }

    /// No unlock (startup, a thin link, a fast one not yet proven clean): 60 ms, or the startup and
    /// floor byte limits, whatever the LAN target.
    @Test(arguments: [15_000, 25_000, 60_000])
    func withoutHeadroomTheGateIsSixtyMilliseconds(lanTargetUS: Int) {
        var d = Drive()
        d.c.lanTargetQueueUS = lanTargetUS
        #expect(d.c.gateLimitBytes == VideoRateController.initialQueueBytes, "startup")

        d.measureAtTheCeiling()
        d.windows(8, bytesPerSecond: 0, queueUS: 5_000)  // (the send budget back)
        #expect(!d.c.headroom && d.c.rate == VideoRateController.maxRate, "setup: measured, not unlocked")
        let sixtyMS = VideoRateController.maxRate * 60 / 1_000
        #expect(d.c.effectiveTargetQueueUS == VideoRateController.targetQueueUS)
        #expect(d.c.gateLimitBytes == sixtyMS)
        #expect(d.c.allowsFrame(backlogBytes: sixtyMS - 1))
        #expect(!d.c.allowsFrame(backlogBytes: sixtyMS))

        // A thin link: 2.5 Mbit/s, then the 16 KB floor.
        for (link, limit) in [(312_500, 18_700...19_500), (50_000, 16_384...16_384)] {
            var t = Drive()
            t.c.lanTargetQueueUS = lanTargetUS
            t.c.observe(nowUS: t.now, backlogBytes: 10_000, networkQueueUS: 5_000)
            for _ in 0..<16 { t.tick(handed: link / 60, backlog: 10_000, queueUS: 5_000) }
            #expect(t.c.rate > 0 && !t.c.headroom, "setup: measured thin")
            #expect(limit.contains(t.c.gateLimitBytes), "\(link) B/s: limit \(t.c.gateLimitBytes)")
        }

        // An unlock that ended: 60 ms again.
        var e = Self.unlocked(lanTargetUS: lanTargetUS)
        e.c.noteHeadroomPressure()
        #expect(e.c.gateLimitBytes == VideoRateController.maxRate * 60 / 1_000)
    }

    /// Unlocked: frames wait behind 25 ms at most, 94 KB at 30 Mbit/s to 250 KB at 80. Holding one
    /// back between 25 and 60 ms leaves the unlock on; 60 ms of backlog still ends it.
    @Test func underHeadroomTheGateIsTheLanTarget() {
        var d = Self.unlocked(lanTargetUS: 25_000)
        #expect(d.c.effectiveTargetQueueUS == 25_000)
        #expect(d.c.gateLimitBytes == 250_000)
        #expect(d.c.allowsFrame(backlogBytes: 0))
        #expect(d.c.allowsFrame(backlogBytes: 249_999))
        #expect(!d.c.allowsFrame(backlogBytes: 250_000))
        #expect(!d.c.allowsFrame(backlogBytes: 599_999), "the 60 ms gate would let it through")

        for _ in 0..<3 { d.tick(handed: 0, backlog: 400_000, queueUS: 5_000) }
        #expect(d.c.headroom && d.c.headroomExits == 0, "a held frame isn't a backed-up link")
        #expect(!d.c.allowsFrame(backlogBytes: 400_000))
        d.tick(handed: 0, backlog: 100_000, queueUS: 5_000)
        #expect(d.c.allowsFrame(backlogBytes: 100_000), "drained: the next one goes")

        #expect(d.c.queueLimitBytes == d.c.rate * 60 / 1_000)
        d.tick(handed: 0, backlog: d.c.queueLimitBytes, queueUS: 5_000)
        #expect(!d.c.headroom && d.c.headroomExits == 1, "the unlock's own limit hasn't moved")

        // The estimate settling at 30 Mbit/s, still unlocked.
        var s = Self.unlocked(lanTargetUS: 25_000)
        for _ in 0..<(60 * 15) { s.tick(handed: 62_500, backlog: 50_000, queueUS: 5_000) }
        #expect(s.c.headroom, "setup")
        #expect((93_000...95_000).contains(s.c.gateLimitBytes), "limit \(s.c.gateLimitBytes)")
    }

    /// 60 fps of 150 KB frames (72 Mbit/s) with a 500 KB keyframe in the middle, on an 80 Mbit/s LAN.
    /// The keyframe goes either way. At 60 ms its backlog stays in front of the frames after it; at
    /// 25 a frame or two is skipped and the queue is gone.
    @Test func aKeyframeGoesAndItsQueueDrains() {
        struct Run { var sent = 0, skips = 0, keyframeSent = false, worstAhead = 0, ahead = 0, lanSkips = 0 }
        func run(lanTargetUS: Int) -> Run {
            var d = Self.unlocked(lanTargetUS: lanTargetUS)
            var r = Run()
            var backlog = 0
            for i in 0..<60 {
                d.now += LANHeadroomTests.tickUS
                backlog = max(0, backlog - VideoRateController.headroomMaxRate / 60)
                d.c.observe(nowUS: d.now, backlogBytes: backlog, networkQueueUS: 5_000)
                guard d.c.allowsFrame(backlogBytes: backlog) else {
                    d.c.noteGateSkip(backlogBytes: backlog)
                    r.skips += 1
                    continue
                }
                if i == 20 { r.keyframeSent = true }
                if i > 20 {
                    r.worstAhead = max(r.worstAhead, backlog)
                    r.ahead += backlog
                }
                let bytes = i == 20 ? 500_000 : 150_000
                d.c.noteHanded(bytes)
                backlog += bytes
                r.sent += 1
            }
            #expect(d.c.headroom, "\(lanTargetUS) µs: the unlock held throughout")
            r.lanSkips = d.c.lanGateSkips
            return r
        }
        let base = run(lanTargetUS: 60_000), lan = run(lanTargetUS: 25_000)
        #expect(base.keyframeSent && lan.keyframeSent)
        #expect(base.skips == 0 && base.lanSkips == 0)
        #expect(base.worstAhead > 250_000, "setup: the keyframe's queue is over 25 ms (\(base.worstAhead) B)")
        #expect(lan.worstAhead < 250_000, "\(lan.worstAhead) B")
        #expect((1...2).contains(lan.skips) && lan.lanSkips == lan.skips, "\(lan.skips) skips, \(lan.lanSkips) the target's")
        #expect(lan.sent + lan.skips == 60)
        #expect(lan.ahead * 2 < base.ahead, "bytes in front of the later frames: \(lan.ahead) against \(base.ahead)")
    }

    /// `lanGateSkips` counts the refusals the 60 ms gate wouldn't have made, and only those.
    @Test func countsTheRefusalsTheTargetCost() {
        var d = Self.unlocked(lanTargetUS: 25_000)
        let skips = [249_999, 250_000, 599_999, 600_000].map { d.c.noteGateSkip(backlogBytes: $0) }
        #expect(skips == [false, true, true, false])
        #expect(d.c.lanGateSkips == 2)

        var base = Self.unlocked(lanTargetUS: 60_000)
        #expect(base.c.gateLimitBytes == base.c.queueLimitBytes, "60: the gate without the LAN target")
        let baseSkip = base.c.noteGateSkip(backlogBytes: 599_999)
        #expect(!baseSkip && base.c.lanGateSkips == 0)

        d.c.noteHeadroomPressure()
        let lockedSkip = d.c.noteGateSkip(backlogBytes: 200_000)
        #expect(!lockedSkip && d.c.lanGateSkips == 2)
    }

    /// `GLASSACT_LAN_VIDEO_QUEUE_MS`: whole milliseconds held to 15...60; anything else is the default.
    @Test func parsesAndClampsTheTarget() {
        #expect(VideoRateController.defaultLanTargetQueueUS == 25_000)
        for (value, us) in [(nil, 25_000), ("", 25_000), ("fast", 25_000), ("22.5", 25_000), ("20", 20_000),
                            (" 30 ", 30_000), ("15", 15_000), ("60", 60_000), ("14", 15_000), ("61", 60_000),
                            ("0", 15_000), ("-5", 15_000), ("\(Int.max)", 60_000)] as [(String?, Int)] {
            #expect(VideoRateController.lanTargetQueueUS(environment: value) == us, "\(value ?? "unset")")
        }
        var c = VideoRateController()
        let variable = ProcessInfo.processInfo.environment[VideoRateController.lanTargetQueueVariable]
        #expect(c.lanTargetQueueUS == VideoRateController.lanTargetQueueUS(environment: variable), "a new controller's")
        c.lanTargetQueueUS = 5_000
        #expect(c.lanTargetQueueUS == 15_000)
        c.lanTargetQueueUS = 90_000
        #expect(c.lanTargetQueueUS == 60_000)
        c.lanTargetQueueUS = 20_000
        #expect(c.lanTargetQueueUS == 20_000)
    }
}
