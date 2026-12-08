import Testing
@testable import GlassActCore

@Suite struct SessionTelemetryTests {
    @Test func percentilesAndFormatting() {
        let s = LatencySummary((1...100).map { UInt64($0) * 1_000 })!
        #expect(s.count == 100 && s.p50US == 51_000 && s.p95US == 96_000 && s.p99US == 100_000 && s.maxUS == 100_000)
        #expect(s.fields("g2g") == "g2g_n=100 g2g_p50_ms=51.0 g2g_p95_ms=96.0 g2g_p99_ms=100.0 g2g_max_ms=100.0")
        #expect(LatencySummary([]) == nil)
        #expect(LatencySummary([1_234])!.fields("x").contains("x_p50_ms=1.2"))
    }

    @Test func intervalFieldsAreDeltas() {
        var a = ViewerStats()
        a.bytesIn = 1_000_000
        a.recordsApplied = 10
        var b = a
        b.bytesIn += 2_500_000 // 2.5 MB in 2 s = 10 Mbit/s
        b.recordsApplied += 7
        b.videoFramesApplied = 120
        let line = b.intervalFields(since: a, seconds: 2)
        #expect(line.hasPrefix("rx_mbps=10.0 rx_bytes=2500000"))
        #expect(line.contains("records_applied=7") && line.contains("video_frames=120") && line.contains("malformed=0"))
    }

    /// darko-display Wave 11: a log line's fields are only the non-zero ones, in order; a drop is
    /// `in_drop_<reason>`, a delta only what grew (a counter that went backwards says nothing).
    @Test func telemetryFieldsKeepOnlyWhatHappened() {
        var f = TelemetryFields()
        f.drop("stale", 7, 7)
        f.delta("two_tick", 3, 5)
        f.add("vscale", 0)
        #expect(f.isEmpty && f.text == "")
        f.drop("stale", 9, 7)
        f.add("vscale", 75)
        f.delta("reuse", 4, 1)
        f.append("")
        f.append("in_drop_expired=2")
        #expect(f.text == "in_drop_stale=2 vscale=75 reuse=3 in_drop_expired=2")
    }

    /// The immediate drop line names a button's down or up, its reason and what the side knows,
    /// and how many lines were held back; other kinds aren't buttons.
    @Test func inputDropLineFields() {
        #expect(InputDropLine.isButton(2) && InputDropLine.isButton(3) && InputDropLine.isButton(0x82))
        #expect(!InputDropLine.isButton(1) && !InputDropLine.isButton(5) && !InputDropLine.isButton(8))
        #expect(InputDropLine.fields(kind: 2, button: 0, reason: "expired", detail: "gen=4 token_age_ms=812",
                                     suppressed: 0) == "kind=down button=0 reason=expired gen=4 token_age_ms=812")
        #expect(InputDropLine.fields(kind: 0x83, button: 1, reason: "stale", detail: "", suppressed: 3)
                    == "kind=up button=1 reason=stale suppressed=3")
    }

    /// At most `linesPerWindow` lines a window; the drops past it write nothing, and the next line
    /// written carries how many were held back, then the count starts over.
    @Test func theDropLineIsRateLimited() {
        var limiter = InputDropLineLimiter()
        let n = InputDropLineLimiter.linesPerWindow
        for i in 0..<n { #expect(limiter.admit(nowUS: 1_000_000 + UInt64(i) * 1_000) == 0) }
        for i in 0..<10 { #expect(limiter.admit(nowUS: 1_100_000 + UInt64(i) * 1_000) == nil, "a flood is held back") }
        #expect(limiter.suppressed == 10)
        #expect(limiter.admit(nowUS: 1_000_000 + InputDropLineLimiter.windowUS - 1) == nil, "still the same window")
        #expect(limiter.admit(nowUS: 1_000_000 + InputDropLineLimiter.windowUS) == 11, "the next window's first line")
        #expect(limiter.suppressed == 0)
        #expect(limiter.admit(nowUS: 1_000_000 + InputDropLineLimiter.windowUS + 1) == 0)
        // A clock that steps back starts a window rather than holding everything back.
        #expect(limiter.admit(nowUS: 10) == 0)
    }

    /// The Host's `ab` group: nothing when no feature fired; each fired feature's delta, and the
    /// states read at the line (the motion scale below full size, relief in force).
    @Test func featureActivityIsOnlyWhatFired() {
        let before = HostStats()
        #expect(HostFeatureActivity.fields(now: before, before: before, motionScalePercent: 100,
                                           motionReliefActive: false) == "")
        var now = before
        now.videoMotionScaleDowns = 2
        now.idleRegionLosslessTicks = 3
        now.idleRegionLosslessTiles = 12
        now.idleRegionLosslessBytes = 9_640
        now.videoFormsDeferred = 1
        now.videoSessionsReused = 1
        now.expressBatches = 4
        now.expressTiles = 37
        now.videoHeadroomWithheld = 1
        now.thinLinkDeferredTiles = 120
        now.videoDrainVotesIgnored = 5
        now.videoMotionOverBudgetWindows = 3
        now.thinLinkHoldVideoRegions = 1
        now.thinLinkHoldVideoOn = 1
        now.idleRegionOverBudget = 2
        now.idleRegionMotionOnVideo = 1
        #expect(HostFeatureActivity.fields(now: now, before: before, motionScalePercent: 75, motionReliefActive: true)
                    == "vscale=75 vscale_dn=2 vscale_fit=3 relief=1 idle_ll=3 idle_ll_tiles=12 idle_ll_bytes=9640 idle_ll_over=2"
                        + " idle_ll_motion=1 two_tick=1 reuse=1"
                        + " express=4 express_tiles=37 burst_bound=1 settle_deferred=120 hold_video=1 hold_video_on=1"
                        + " drain_ignored=5")
        // The next interval with nothing new: only the states still in force.
        #expect(HostFeatureActivity.fields(now: now, before: now, motionScalePercent: 75, motionReliefActive: false)
                    == "vscale=75")
    }

    /// Present gaps count within a run of presents only: a pause longer than
    /// `activeGapUS` is a still screen, not a late frame.
    @Test func presentGapsWithinARunOnly() {
        var t = PresentGapTracker()
        #expect(t.note(nowUS: 1_000_000) == nil, "the first present has no gap")
        #expect(t.note(nowUS: 1_016_667) == 16_667)
        #expect(t.note(nowUS: 1_100_000) == 83_333, "a late frame is a gap")
        #expect(t.note(nowUS: 3_000_000) == nil, "a pause starts a new run")
        #expect(t.note(nowUS: 3_016_000) == 16_000)
        #expect(t.note(nowUS: 3_016_000) == nil, "no time passed")
    }
}
