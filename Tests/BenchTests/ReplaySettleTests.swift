import Testing
@testable import glassact_bench

/// The replay loop's settle episodes (SettleEpisodes), the video frames the Viewer never showed
/// (ReplayVideoScore.framesSummary), and where the --quic-sender model's stack pacer took its
/// thin-link burst (StackPacer.activeMinBurst, ThinBurstLog).
@Suite struct ReplaySettleTests {
    typealias Counters = SettleEpisodes.Counters

    @Test func anEpisodeRunsFromMotionStoppingToExact() {
        var s = SettleEpisodes()
        // exact after 150 ms: 50 KB of tiles and a 4 KB keyframe; the queue sampled 100 times
        s.begin(startUS: 2_000_000, counters: Counters(tileBytes: 1_000, tiles: 10, keyframeBytes: 0), queueUS: 100_000, afterLastFrame: false)
        for q in stride(from: UInt64(1_000), through: 99_000, by: 1_000) { s.sample(queueUS: q) }
        s.end(nowUS: 2_150_000, counters: Counters(tileBytes: 51_000, tiles: 60, keyframeBytes: 4_000), exact: true)
        s.sample(queueUS: 999_000) // (between episodes: not counted)
        // never exact within its 800 ms
        s.begin(startUS: 3_000_000, counters: Counters(tileBytes: 51_000, tiles: 60, keyframeBytes: 4_000), queueUS: 5_000, afterLastFrame: false)
        s.sample(queueUS: 7_000)
        s.end(nowUS: 3_800_000, counters: Counters(tileBytes: 151_000, tiles: 160, keyframeBytes: 4_000), exact: false)
        s.end(nowUS: 3_900_000, counters: Counters(), exact: true) // (none open: nothing)
        // the settle after the last frame
        s.begin(startUS: 9_000_000, counters: Counters(tileBytes: 151_000, tiles: 160, keyframeBytes: 4_000), queueUS: 0, afterLastFrame: true)
        s.end(nowUS: 10_600_000, counters: Counters(tileBytes: 171_000, tiles: 170, keyframeBytes: 4_000), exact: true)

        #expect(s.episodes.count == 3)
        let first = s.episodes[0]
        #expect(first.number == 1 && first.exactUS == 150_000 && first.spanUS == 150_000)
        #expect(first.tileBytes == 50_000 && first.tiles == 50 && first.keyframeBytes == 4_000 && first.repairBytes == 54_000)
        #expect(first.queueP95US == 96_000 && first.queueMaxUS == 100_000)
        #expect(s.episodes[1].exactUS == nil && s.episodes[1].spanUS == 800_000 && s.episodes[1].queueMaxUS == 7_000)
        #expect(s.episodes[2].afterLastFrame && s.episodes[2].exactUS == 1_600_000)
        #expect(s.lines == [
            "  settle (motion stops → exact): 3 episodes, 2 exact, 1 never · worst repair 100000 B (#2) · worst queue p95 96 ms (#1) · worst queue max 100 ms (#1) · worst exact 1600 ms (#3)",
            "  settle #1 at 2.000 s: repair 54000 B (tiles 50000 B, 50 tiles; keyframes 4000 B) · queue p95 96 ms max 100 ms · exact 150 ms",
            "  settle #2 at 3.000 s: repair 100000 B (tiles 100000 B, 100 tiles; keyframes 0 B) · queue p95 7 ms max 7 ms · exact never (over 800 ms)",
            "  settle #3 (after the last frame) at 9.000 s: repair 20000 B (tiles 20000 B, 10 tiles; keyframes 0 B) · queue p95 0 ms max 0 ms · exact 1600 ms",
        ])
    }

    @Test func withoutABottleneckNoQueue() {
        var s = SettleEpisodes()
        #expect(s.lines == ["  settle (motion stops → exact): 0 episodes, 0 exact, 0 never · worst repair - · worst queue p95 - · worst queue max - · worst exact -"])
        s.begin(startUS: 1_000_000, counters: Counters(), queueUS: nil, afterLastFrame: true)
        s.end(nowUS: 1_050_000, counters: Counters(tileBytes: 0, tiles: 0, keyframeBytes: 0), exact: false)
        #expect(s.lines == [
            "  settle (motion stops → exact): 1 episodes, 0 exact, 1 never · worst repair 0 B (#1) · worst queue p95 - · worst queue max - · worst exact -",
            "  settle #1 (after the last frame) at 1.000 s: repair 0 B (tiles 0 B, 0 tiles; keyframes 0 B) · queue - · exact never (over 50 ms)",
        ])
    }

    /// The worst of each is the first episode with the most.
    @Test func theWorstIsTheFirstOfEquals() {
        var s = SettleEpisodes()
        for (i, bytes) in [300, 500, 500].enumerated() {
            let t = UInt64(i + 1) * 1_000_000
            s.begin(startUS: t, counters: Counters(), queueUS: 10_000, afterLastFrame: false)
            s.end(nowUS: t + 100_000, counters: Counters(tileBytes: bytes, tiles: 1, keyframeBytes: 0), exact: true)
        }
        #expect(s.lines[0] == "  settle (motion stops → exact): 3 episodes, 3 exact, 0 never · worst repair 500 B (#2) · worst queue p95 10 ms (#1) · worst queue max 10 ms (#1) · worst exact 100 ms (#1)")
    }

    // MARK: Video frames never shown

    final class Clock: @unchecked Sendable { var us: UInt64 = 0 }

    private func score(_ clock: Clock) -> ReplayVideoScore {
        let s = ReplayVideoScore()
        s.scoreEvery = 0
        s.now = { clock.us }
        return s
    }

    private func submit(_ s: ReplayVideoScore) {
        let pixels = [UInt8](repeating: 0, count: 16)
        pixels.withUnsafeBytes { s.submitted(bgra: $0, width: 2, height: 2, timeUS: 0, target: 0) }
    }

    @Test func framesSubmittedAndNeverShown() {
        let clock = Clock()
        let s = score(clock)
        submit(s); s.delivered([1], latency: 0.01)
        submit(s); s.delivered([2], latency: 0.01)
        submit(s); s.delivered([], latency: 0) // a failed encode
        submit(s); s.delivered([3], latency: 0.01)
        submit(s); s.dropped() // the encoder stopped with it pending
        submit(s) // never delivered
        clock.us = 40_000
        s.decoded([1], pixels: nil, bytesPerRow: 0, decoder: "test")
        s.decoded([3], pixels: nil, bytesPerRow: 0, decoder: "test")
        s.decoded([9], pixels: nil, bytesPerRow: 0, decoder: "test") // (not a frame submitted)
        s.decoded([1], pixels: nil, bytesPerRow: 0, decoder: "test") // (shown once)
        #expect(s.submits == 6 && s.shownFrames == 2 && s.g2g.count == 2)
        #expect(s.framesSummary == "  video frames: submitted 6 · shown 2 (timed 2) · never shown 4 "
            + "(failed encodes 1, dropped at stop 1, never delivered 1, encoded but never decoded 1)")
    }

    /// The g2g keeps the latest 240 frames delivered; one decoded after that is shown, not timed.
    @Test func aFrameDecodedLateIsShownButNotTimed() {
        let clock = Clock()
        let s = score(clock)
        for i in 0..<241 {
            submit(s)
            s.delivered([UInt8(i & 0xff), UInt8(i >> 8)], latency: 0.01)
        }
        s.decoded([0, 0], pixels: nil, bytesPerRow: 0, decoder: "test")
        s.decoded([240, 0], pixels: nil, bytesPerRow: 0, decoder: "test")
        #expect(s.framesSummary == "  video frames: submitted 241 · shown 2 (timed 1) · never shown 239 "
            + "(failed encodes 0, dropped at stop 0, never delivered 0, encoded but never decoded 239)")
    }

    // MARK: The stack pacer's thin-link burst

    @Test func theActiveMinimumBurstIsTheThinLinkOnesPastStartup() {
        var p = QUICSenderLink.StackPacer()
        p.thinLink = true
        p.update(nowUS: 0, rate: 500_000, controllerRate: 500_000, startup: true)
        #expect(p.activeMinBurst == 16 * 1024)
        p.update(nowUS: 1_000, rate: 500_000, controllerRate: 500_000, startup: false) // 4 Mbit/s: 6 ms of it
        #expect(p.activeMinBurst == 3_000)
        p.update(nowUS: 2_000, rate: 500_000, controllerRate: 2_000_000, startup: false) // (the controller's rate, not the paced one)
        #expect(p.activeMinBurst == 16 * 1024)
        var off = QUICSenderLink.StackPacer()
        off.update(nowUS: 1_000, rate: 500_000, controllerRate: 500_000, startup: false)
        #expect(off.activeMinBurst == 16 * 1024)
    }

    @Test func theLogKeepsEachCrossingAndTheTimeThin() {
        var log = ThinBurstLog()
        let fast = 16 * 1024
        log.note(nowUS: 0, startup: true, minBurst: fast, pacingRate: 88_000) // the first look
        log.note(nowUS: 500_000, startup: true, minBurst: fast, pacingRate: 1_500_000) // the rate goes fast
        log.note(nowUS: 1_000_000, startup: false, minBurst: 3_000, pacingRate: 600_000) // out of startup: both thin
        log.note(nowUS: 3_000_000, startup: false, minBurst: 3_000, pacingRate: 500_000) // (no crossing)
        log.note(nowUS: 4_000_000, startup: false, minBurst: fast, pacingRate: 1_400_000) // both fast
        #expect(log.engaged)
        #expect(log.crossingCount == 3 && log.crossings.count == 4)
        #expect(log.summary(nowUS: 5_000_000) == "  stack pacer thin-link burst: engaged yes · thin 3.0 s of 4.0 s past startup (left it at 1.0 s) · "
            + "min burst 2.9–16.0 KB · pacing rate 4.00–11.20 Mbit/s past startup · 3 crossings: "
            + "0.0 s min burst 16.0 KB fast, rate 0.70 Mbit/s thin → 0.5 s min burst 16.0 KB fast, rate 12.00 Mbit/s fast → "
            + "1.0 s min burst 2.9 KB thin, rate 4.80 Mbit/s thin → 4.0 s min burst 16.0 KB fast, rate 11.20 Mbit/s fast")
    }

    @Test func aFastLinkNeverEngages() {
        var log = ThinBurstLog()
        log.note(nowUS: 0, startup: true, minBurst: 16 * 1024, pacingRate: 2_000_000)
        log.note(nowUS: 1_000_000, startup: false, minBurst: 16 * 1024, pacingRate: 2_000_000)
        #expect(!log.engaged)
        #expect(log.summary(nowUS: 2_000_000) == "  stack pacer thin-link burst: engaged no · thin 0.0 s of 1.0 s past startup (left it at 1.0 s) · "
            + "min burst 16.0–16.0 KB · pacing rate 16.00–16.00 Mbit/s past startup · 0 crossings: 0.0 s min burst 16.0 KB fast, rate 16.00 Mbit/s fast")
        var never = ThinBurstLog()
        never.note(nowUS: 0, startup: true, minBurst: 16 * 1024, pacingRate: 88_000)
        #expect(never.summary(nowUS: 1_000_000) == "  stack pacer thin-link burst: engaged no · thin 0.0 s of 0.0 s past startup (never left it) · "
            + "min burst - · pacing rate - past startup · 0 crossings: 0.0 s min burst 16.0 KB fast, rate 0.70 Mbit/s thin")
    }

    @Test func theLogKeepsTheFirstCrossings() {
        var log = ThinBurstLog()
        for i in 0..<40 {
            log.note(nowUS: UInt64(i) * 100_000, startup: false, minBurst: i % 2 == 0 ? 3_000 : 16 * 1024, pacingRate: 500_000)
        }
        #expect(log.crossingCount == 39 && log.crossings.count == ThinBurstLog.keep)
        #expect(log.summary(nowUS: 4_000_000).hasSuffix(" → …"))
        #expect(log.summary(nowUS: 4_000_000).contains("thin 2.0 s of 4.0 s past startup"))
    }
}
