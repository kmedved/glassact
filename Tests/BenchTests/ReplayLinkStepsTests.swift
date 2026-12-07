import Testing
@testable import glassact_bench

/// `glassact-bench replay --link-steps` (LinkSteps, QUICSenderLink.Stalls' fixed windows) and the
/// dissolve-burst metric (DissolveBursts): the rig's Wave 10 cellular rows.
@Suite struct ReplayLinkStepsTests {
    static let mbit5 = 625_000, mbit4 = 500_000

    @Test func stepsParseToRatesFromTheirSecond() throws {
        let s = try LinkSteps("5@0,3@8,1.5@16,5@24", baseBytesPerSecond: Self.mbit4)
        #expect(s.startsUS == [0, 8_000_000, 16_000_000, 24_000_000])
        #expect(s.rates == [625_000, 375_000, 187_500, 625_000])
        #expect(s.blackoutsUS.isEmpty)
        #expect(s.rate(atUS: 0) == 625_000)
        #expect(s.rate(atUS: 7_999_999) == 625_000)
        #expect(s.rate(atUS: 8_000_000) == 375_000)
        #expect(s.rate(atUS: 20_000_000) == 187_500)
        #expect(s.rate(atUS: 3_600_000_000) == 625_000) // (the last holds)
    }

    @Test func beforeTheFirstEntryTheLinksOwnRate() throws {
        let s = try LinkSteps("3@8", baseBytesPerSecond: Self.mbit5)
        #expect(s.startsUS == [0, 8_000_000])
        #expect(s.rates == [Self.mbit5, 375_000])
        #expect(s.rate(atUS: 1_000_000) == Self.mbit5)
    }

    @Test func aZeroIsABlackoutThatKeepsTheRateBeforeIt() throws {
        let s = try LinkSteps("5@0,1.5@16,0@28,5@31", baseBytesPerSecond: Self.mbit4)
        #expect(s.blackoutsUS == [LinkSteps.Window(start: 28_000_000, end: 31_000_000)])
        #expect(s.rate(atUS: 29_000_000) == 187_500)
        #expect(s.rate(atUS: 31_000_000) == 625_000)
        #expect(s.summary == "link steps 5@0,1.5@16,0@28,5@31 (Mbit/s@s), blackouts 28.0–31.0 s")
    }

    @Test(arguments: ["", "5", "5@", "@3", "x@0", "5@x", "-1@0", "5@-1", "5@8,3@8", "5@8,3@2", "5@0,0@28",
                      "0.01@0", "5@0,,3@8", "5@0@1", "inf@0", "nan@0",
                      // the seconds rise strictly: equal (also once rounded to the µs), falling, and among zeros
                      "5@0,3@0", "5@0,3@8,2@8.0000001", "5@0,0@28,0@28,5@31", "5@0,0@29,0@28,5@31", "5@0,0@28,5@27",
                      // zeros in a row still need a non-zero entry to end them
                      "5@0,0@28,0@29"])
    func malformedStepsAreRefused(_ text: String) {
        #expect(throws: BenchError.self) { try LinkSteps(text, baseBytesPerSecond: Self.mbit4) }
    }

    /// The refusal names the two entries out of order.
    @Test func timesThatDontRiseNameTheirEntries() {
        do {
            _ = try LinkSteps("5@0, 3@8,2@8", baseBytesPerSecond: Self.mbit4)
            Issue.record("accepted")
        } catch {
            #expect(String(describing: error) == "--link-steps: '2@8' must come after '3@8': the seconds must rise strictly (5@0, 3@8,2@8)")
        }
    }

    /// Zeros in a row are one blackout, to the next non-zero entry: as two windows that touch,
    /// what the first released at its end would land inside the second.
    @Test func zerosInARowAreOneBlackout() throws {
        let s = try LinkSteps("5@0,0@28,0@29,5@31", baseBytesPerSecond: Self.mbit4)
        #expect(s.blackoutsUS == [LinkSteps.Window(start: 28_000_000, end: 31_000_000)])
        #expect(s.startsUS == [0, 31_000_000])
        #expect(s.rates == [625_000, 625_000])
        #expect(s.rate(atUS: 29_500_000) == 625_000) // (the rate before the blackout holds)
        #expect(s.summary == "link steps 5@0,0@28,0@29,5@31 (Mbit/s@s), blackouts 28.0–31.0 s")
        var stalls = QUICSenderLink.Stalls(windowsUS: s.blackoutsUS)
        #expect(stalls.release(28_500_000) == 31_000_000) // (not 29 s, inside the second zero)
        #expect(stalls.release(29_000_000) == 31_000_000)
        #expect(stalls.release(30_999_999) == 31_000_000)
        #expect(stalls.release(31_000_000) == 31_000_000)
        // three, and a step after; the rate between two blackouts splits them
        let three = try LinkSteps("3@0,0@10,0@11,0@12,4@13", baseBytesPerSecond: Self.mbit4)
        #expect(three.blackoutsUS == [LinkSteps.Window(start: 10_000_000, end: 13_000_000)])
        #expect(three.rates == [375_000, 500_000])
        let split = try LinkSteps("5@0,0@10,4@11,0@12,5@13", baseBytesPerSecond: Self.mbit4)
        #expect(split.blackoutsUS == [LinkSteps.Window(start: 10_000_000, end: 11_000_000),
                                      LinkSteps.Window(start: 12_000_000, end: 13_000_000)])
        #expect(split.rate(atUS: 12_500_000) == 500_000)
    }

    /// One rate: what the fixed-rate bottleneck computes (QUICSenderLink without --link-steps).
    @Test func oneRateMatchesTheFixedRateLink() throws {
        let s = try LinkSteps("4@0", baseBytesPerSecond: Self.mbit5)
        for (start, size) in [(UInt64(0), 1452), (1_000, 1452), (7_777_777, 1200), (5, 1), (123_456_789, 65_536)] {
            #expect(s.finishUS(startUS: start, bytes: size) == start + UInt64(size) * 1_000_000 / UInt64(Self.mbit4))
        }
        for (from, span) in [(UInt64(0), UInt64(250_000)), (3_333, 17), (9_000_000, 1_234_567)] {
            #expect(s.sentBytes(fromUS: from, toUS: from + span) == Int(span * UInt64(Self.mbit4) / 1_000_000))
        }
        #expect(s.sentBytes(fromUS: 10, toUS: 10) == 0)
        #expect(s.sentBytes(fromUS: 10, toUS: 5) == 0)
    }

    @Test func aBacklogDrainsAcrossAStep() throws {
        let s = try LinkSteps("8@0,4@1", baseBytesPerSecond: Self.mbit5) // 1 MB/s, then 0.5 MB/s
        // 200 KB from 0.9 s: 100 KB by 1 s, the rest at half the rate, 0.2 s more
        #expect(s.finishUS(startUS: 900_000, bytes: 200_000) == 1_200_000)
        #expect(s.sentBytes(fromUS: 900_000, toUS: 1_200_000) == 200_000)
        // and up again: from 0.5 MB/s to 1 MB/s at 2 s
        let up = try LinkSteps("4@0,8@2", baseBytesPerSecond: Self.mbit5)
        #expect(up.finishUS(startUS: 1_900_000, bytes: 150_000) == 2_100_000)
        #expect(up.sentBytes(fromUS: 1_900_000, toUS: 2_100_000) == 150_000)
        // several steps at once: 0.5 + 0.5 + 1 MB by 3 s, the last 0.5 MB at 0.5 MB/s
        let many = try LinkSteps("8@0,4@1,8@2,4@3", baseBytesPerSecond: Self.mbit5)
        #expect(many.finishUS(startUS: 500_000, bytes: 2_500_000) == 4_000_000)
        #expect(many.sentBytes(fromUS: 500_000, toUS: 4_000_000) == 2_500_000)
    }

    @Test func blackoutsAreFixedStallsAndNoOthers() throws {
        let s = try LinkSteps("5@0,0@28,5@31", baseBytesPerSecond: Self.mbit4)
        var stalls = QUICSenderLink.Stalls(windowsUS: s.blackoutsUS)
        #expect(stalls.release(1_000_000) == 1_000_000)
        #expect(stalls.release(27_999_999) == 27_999_999)
        #expect(stalls.release(28_000_000) == 31_000_000)
        #expect(stalls.release(30_500_000) == 31_000_000)
        #expect(stalls.release(31_000_000) == 31_000_000)
        #expect(stalls.release(600_000_000) == 600_000_000) // (none drawn after)
        #expect(stalls.held == 2)
        #expect(stalls.summary == "stalls 1 (3000–3000 ms; first at 28.0 s, 2 arrivals held)")
        var none = QUICSenderLink.Stalls(windowsUS: [])
        #expect(none.release(5_000_000) == 5_000_000)
    }

    @Test func theFlagIsCheckedWithTheCommandLine() throws {
        let base = ["--trace", "t.scap", "--mode", "loop", "--link-mbit", "5"]
        _ = try Options(base + ["--quic-sender", "--link-steps", "5@0,3@8,1.5@16,5@24,0@28,5@31"], for: replayCommand)
        _ = try Options(base + ["--quic-sender", "--link-steps", "3@8", "--stall-ms", "400-1600"], for: replayCommand)
        _ = try Options(base + ["--quic-sender", "--link-steps", "5@0,0@28,0@29,5@31"], for: replayCommand)
        #expect(throws: UsageError.self) { try Options(base + ["--quic-sender", "--link-steps", "5@0,0@28,0@28,5@31"], for: replayCommand) }
        #expect(throws: UsageError.self) { try Options(base + ["--quic-sender", "--link-steps", "5@0,3@0"], for: replayCommand) }
        #expect(throws: UsageError.self) { try Options(base + ["--link-steps", "3@8"], for: replayCommand) }
        #expect(throws: UsageError.self) { try Options(base + ["--quic-sender", "--link-steps", "3@8,2@4"], for: replayCommand) }
        #expect(throws: UsageError.self) {
            try Options(base + ["--quic-sender", "--link-steps", "5@0,0@28,5@31", "--stall-ms", "3000-3000"], for: replayCommand)
        }
        #expect(throws: UsageError.self) { try Options(["--trace", "t.scap", "--link-steps", "3@8"], for: replayCommand) }
    }

    @Test func aDissolveBurstCountsTheSecondAfterIt() {
        var b = DissolveBursts()
        b.observe(nowUS: 0, dissolved: 0, tileBytes: 0, tiles: 0)
        b.observe(nowUS: 1_000, dissolved: 0, tileBytes: 100, tiles: 1)
        // the dissolving tick sent its repaint before this look: counted from the look before
        b.observe(nowUS: 2_000, dissolved: 1, tileBytes: 5_100, tiles: 51)
        b.observe(nowUS: 500_000, dissolved: 1, tileBytes: 8_100, tiles: 81)
        b.observe(nowUS: 1_000_999, dissolved: 1, tileBytes: 9_100, tiles: 91)
        #expect(b.bursts.isEmpty)
        b.observe(nowUS: 1_001_000, dissolved: 1, tileBytes: 9_200, tiles: 92) // 1 s after the look at 1 ms
        #expect(b.bursts.map(\.bytes) == [9_100])
        #expect(b.bursts.map(\.tiles) == [91])
        // a second, smaller one, which the run ends inside
        b.observe(nowUS: 3_000_000, dissolved: 1, tileBytes: 10_000, tiles: 100)
        b.observe(nowUS: 3_001_000, dissolved: 2, tileBytes: 12_000, tiles: 120)
        b.observe(nowUS: 3_400_000, dissolved: 2, tileBytes: 13_000, tiles: 130)
        b.finish()
        #expect(b.dissolves == 2)
        #expect(b.bursts.map(\.bytes) == [9_100, 3_000])
        #expect(b.largest?.bytes == 9_100)
        #expect(b.summary == "  dissolve bursts: 2 dissolves; tile bytes sent in the 1 s after one: max 8.9 KB (91 tiles) p50 8.9 KB")
    }

    /// The settle's last tick may dissolve a region with nothing left to repaint: the rig's last
    /// look, at the same instant, still counts it.
    @Test func aDissolveAtTheLastLookCounts() {
        var b = DissolveBursts()
        b.observe(nowUS: 9_000_000, dissolved: 0, tileBytes: 4_000, tiles: 40)
        b.observe(nowUS: 9_000_000, dissolved: 1, tileBytes: 4_000, tiles: 40)
        b.finish()
        #expect(b.dissolves == 1)
        #expect(b.bursts.map(\.bytes) == [0])
        #expect(b.summary == "  dissolve bursts: 1 dissolves; tile bytes sent in the 1 s after one: max 0 B (0 tiles) p50 0 B")
    }

    @Test func noDissolveNoBurst() {
        var b = DissolveBursts()
        b.observe(nowUS: 0, dissolved: 0, tileBytes: 0, tiles: 0)
        b.observe(nowUS: 5_000_000, dissolved: 0, tileBytes: 1_000_000, tiles: 900)
        b.finish()
        #expect(b.largest == nil)
        #expect(b.summary == "  dissolve bursts: 0 dissolves")
    }
}
