import Foundation
import Testing
@testable import GlassActCore
import GlassActTransport
import GlassActTestSupport

/// Adaptive datagram pacing: the controller's rules in isolation, then the
/// whole loop against a modeled receiver (InProcLink.Bottleneck — a drain
/// rate behind a finite buffer, like the viewer's UDP socket).
@Suite struct PaceControllerTests {
    private let big = PaceController.probeMinBytes
    /// A LAN's governor: the coupled floor is the old fixed 10 MB/s.
    private static let lanGovernor = 20_000_000

    /// A batch paced at the controller's own rate (a LAN: the governor is
    /// fast, so the pace is `rate`).
    @discardableResult
    private func lan(_ pace: inout PaceController, datagrams: Int = 1000, bytes: Int, lost: Int,
                     generation: Int? = nil) -> Bool {
        pace.observe(generation: generation ?? pace.generation, pacedAt: pace.rate, datagrams: datagrams,
                     bytes: bytes, lost: lost, governorRate: Self.lanGovernor)
    }

    @Test func heavyLossMovesTowardTheDrainRateButAtMostHalves() {
        var pace = PaceController()
        let start = pace.rate
        // 30 % lost: the receiver took ~70 % → 0.7 × 0.9 = 0.63 of the rate.
        let cut = lan(&pace, bytes: big, lost: 300)
        #expect(cut)
        #expect(pace.rate == Int(Double(start) * 0.63))
        // 90 % lost: the estimate says 0.09×, but one batch may only halve.
        let second = pace.rate
        let halved = lan(&pace, bytes: big, lost: 900)
        #expect(halved)
        #expect(pace.rate == second / 2)
        #expect(pace.decreases == 2)
    }

    @Test func batchesSentAtAnOlderRateAreIgnored() {
        var pace = PaceController()
        let sent = pace.generation
        let cut = lan(&pace, bytes: big, lost: 500, generation: sent)
        #expect(cut)
        // The next batch was already in flight at the old rate: same
        // overflow, already accounted for — no second cut.
        let again = lan(&pace, bytes: big, lost: 500, generation: sent)
        #expect(!again)
        #expect(pace.decreases == 1)
    }

    @Test func randomLossBandHoldsAndCleanBatchesProbeUp() {
        var pace = PaceController()
        let start = pace.rate
        let held = lan(&pace, bytes: big, lost: 50) // 5 %
        #expect(!held)
        #expect(pace.rate == start)
        let probed = lan(&pace, bytes: big, lost: 0)
        #expect(probed)
        #expect(pace.rate == start + start / 16)
    }

    /// Under a stack that counts its own losses, only the unconfirmed
    /// datagrams it declared lost count. A Wi-Fi stall (70–80 % unconfirmed,
    /// none declared) holds the pace: no cut, and no probe either; six of
    /// them leave it where it was (live, stall after stall took it from 50 to
    /// 2–3 MB/s). Loss the stack corroborates cuts by what it corroborates;
    /// with no count (nil: InProc, the legacy tunnel) every unconfirmed
    /// datagram is loss, as before.
    @Test func aStallHoldsThePaceRealLossStillCuts() {
        func batch(_ pace: inout PaceController, lost: Int, stackLost: Int?) -> Bool {
            pace.observe(generation: pace.generation, pacedAt: pace.rate, datagrams: 1000, bytes: big,
                         lost: lost, stackLost: stackLost, governorRate: Self.lanGovernor)
        }
        var pace = PaceController()
        let start = pace.rate
        #expect(!batch(&pace, lost: 700, stackLost: 0))
        for _ in 0..<5 { #expect(!batch(&pace, lost: 800, stackLost: 40)) } // 4 % corroborated
        #expect(pace.rate == start && pace.stalls == 6 && pace.decreases == 0 && pace.increases == 0)

        var real = PaceController()
        #expect(batch(&real, lost: 600, stackLost: 600))
        #expect(real.rate == start / 2, "60 % lost: halved, as before")
        var partly = PaceController()
        #expect(batch(&partly, lost: 600, stackLost: 200))
        #expect(partly.rate == Int(Double(start) * 0.8 * 0.9), "only the 20 % the stack declared")
        var uncounted = PaceController()
        #expect(batch(&uncounted, lost: 700, stackLost: nil) && uncounted.rate == start / 2 && uncounted.stalls == 0)

        // A clean batch still probes, whatever the stack's count.
        var clean = PaceController()
        #expect(batch(&clean, lost: 0, stackLost: 0) && clean.rate == start + start / 16)
        #expect(PaceController.corroboratedLoss(unconfirmed: 50, stackLost: nil) == 50)
        #expect(PaceController.corroboratedLoss(unconfirmed: 50, stackLost: 7) == 7)
        #expect(PaceController.corroboratedLoss(unconfirmed: 50, stackLost: 90) == 50)
    }

    @Test func unpacedBatchesSayNothing() {
        var pace = PaceController()
        let start = pace.rate
        // Within the instant burst, or too few datagrams for a fraction.
        let burst = lan(&pace, bytes: DatagramPacing.burstBytes(bytesPerSecond: start), lost: 900)
        let tiny = lan(&pace, datagrams: PaceController.minDatagrams - 1, bytes: big, lost: 40)
        #expect(!burst && !tiny)
        #expect(pace.rate == start)
        // Clean but small enough to fit a receive buffer at any pace: no probe.
        let small = lan(&pace, bytes: PaceController.probeMinBytes - 1, lost: 0)
        #expect(!small)
        // …while heavy loss on it still counts.
        let lossy = lan(&pace, bytes: PaceController.probeMinBytes - 1, lost: 500)
        #expect(lossy && pace.rate < start)
    }

    @Test func rateStaysWithinBounds() {
        var pace = PaceController()
        for _ in 0..<64 { lan(&pace, bytes: big, lost: 1000) }
        #expect(pace.rate == PaceController.lanFloor, "a LAN's floor is the old fixed 10 MB/s")
        for _ in 0..<256 { lan(&pace, bytes: big, lost: 0) }
        #expect(pace.rate == PaceController.maxRate)
        // No governor at all: down to the absolute floor.
        for _ in 0..<64 {
            pace.observe(generation: pace.generation, pacedAt: pace.rate, datagrams: 1000, bytes: big,
                         lost: 1000, governorRate: 0)
        }
        #expect(pace.rate == PaceController.minRate)
    }

    /// The instant burst is ~5 ms of the pace: 256 KB at the 50 MB/s start
    /// (a LAN, unchanged), 32 KB on a 2 MB/s path, never more than 256 KB.
    @Test func theBurstScalesWithThePace() {
        #expect(DatagramPacing.burstBytes(bytesPerSecond: DatagramPacing.bytesPerSecond) == 256 * 1024)
        #expect(DatagramPacing.burstBytes(bytesPerSecond: PaceController.maxRate) == 256 * 1024)
        #expect(DatagramPacing.burstBytes(bytesPerSecond: 2_000_000) == 32 * 1024)
        #expect(DatagramPacing.burstBytes(bytesPerSecond: DatagramPacing.minBytesPerSecond) == 32 * 1024)
        #expect(DatagramPacing.burstBytes(bytesPerSecond: 0) == 32 * 1024)
        let ten = DatagramPacing.burstBytes(bytesPerSecond: 10_000_000)
        #expect(ten > 32 * 1024 && ten < 256 * 1024 && ten == 10_000_000 * 256 * 1024 / 50_000_000)
        var last = 0
        for rate in stride(from: 0, through: 130_000_000, by: 250_000) {
            let b = DatagramPacing.burstBytes(bytesPerSecond: rate)
            #expect(b >= last)
            last = b
        }
    }

    /// The encoder's pacer-backlog gate (`HostEngine.pacerBacklogLimitBytes`):
    /// 20 ms at the pace, multiplied before divided, never under one burst.
    /// `rate / 1_000_000 * 20_000` was 0 for every pace under 1 MB/s, so every
    /// tick behind any queued byte was skipped.
    @Test func thePacerBacklogLimitNeverTruncatesToZero() {
        for pace in [250_000, 900_000, 999_999, 1_875_000, 3_750_000, 50_000_000, 120_000_000] {
            let limit = HostEngine.pacerBacklogLimitBytes(pace: pace)
            #expect(limit >= DatagramPacing.burstBytes(bytesPerSecond: pace), "pace \(pace): \(limit)")
            #expect(limit >= pace / 1_000 * 20, "pace \(pace): \(limit)")
        }
        #expect(HostEngine.pacerBacklogLimitBytes(pace: 50_000_000) == 1_000_000)
        #expect(HostEngine.pacerBacklogLimitBytes(pace: 900_000) == 32 * 1024)
    }

    /// The floor follows the tile governor: on a 15 Mbit/s path (governor
    /// ~1.5 MB/s) lossy bursts walk the pace from its 50 MB/s start down to
    /// 2× the governor — no longer stopping at a fixed 10 MB/s, 5× the link —
    /// at most halving per batch; a stall can't take it lower; and clean
    /// batches of a WAN's size (~42 ms of the pace, not 2 MB) probe it back
    /// up, where a fixed 2 MB threshold left any cut in place for good.
    @Test func thePaceFollowsTheGovernorDownAndProbesBackUp() {
        var pace = PaceController()
        let governor = 1_500_000
        pace.follow(governorRate: governor)
        #expect(pace.pace(governorRate: governor) == PaceController.initialRate)
        // Full buckets (0.25 s of the governor) overflowing the bottleneck.
        let bucket = governor / 4
        var paces: [Int] = []
        for _ in 0..<8 {
            let p = pace.pace(governorRate: governor)
            pace.observe(generation: pace.generation, pacedAt: p, datagrams: 300, bytes: bucket, lost: 210,
                         governorRate: governor)
            paces.append(pace.pace(governorRate: governor))
        }
        #expect(paces == [25_000_000, 12_500_000, 6_250_000, 3_125_000, 3_000_000, 3_000_000, 3_000_000, 3_000_000],
                "halving to the governor-coupled floor: \(paces)")
        #expect(DatagramPacing.burstBytes(bytesPerSecond: pace.pace(governorRate: governor)) == 32 * 1024)
        // A stall: everything lost, again and again — never under 2× the governor.
        for _ in 0..<8 {
            pace.observe(generation: pace.generation, pacedAt: pace.pace(governorRate: governor), datagrams: 300,
                         bytes: 300 * 1150, lost: 300, governorRate: governor)
        }
        #expect(pace.rate == 2 * governor)
        // Clean full buckets probe back up: 375 KB is over the probe threshold
        // at this pace (~42 ms of 3 MB/s, 126 KB), which 2 MB never was.
        #expect(PaceController.probeMinBytes(pace: 2 * governor) < bucket)
        #expect(PaceController.probeMinBytes(pace: PaceController.initialRate) == PaceController.probeMinBytes)
        for _ in 0..<12 {
            let probed = pace.observe(generation: pace.generation, pacedAt: pace.pace(governorRate: governor),
                                      datagrams: bucket / 1150, bytes: bucket, lost: 0, governorRate: governor)
            #expect(probed)
        }
        #expect(pace.rate > 4 * governor, "12 clean buckets: \(pace.rate)")
    }

    /// The floor follows the governor both ways (a LAN's stops at the old
    /// 10 MB/s, so a LAN's pace is the loss controller's, exactly as before),
    /// and following it is no loss decision.
    @Test func theFloorFollowsTheGovernor() {
        #expect(PaceController.floor(governorRate: 1_500_000) == 3_000_000)
        #expect(PaceController.floor(governorRate: 100_000) == PaceController.minRate)
        #expect(PaceController.floor(governorRate: 8_400_000) == PaceController.lanFloor)
        #expect(PaceController.floor(governorRate: 125_000_000) == PaceController.lanFloor)
        var pace = PaceController()
        for governor in [2_000_000, 8_000_000, 50_000_000, 125_000_000] {
            pace.follow(governorRate: governor)
            #expect(pace.pace(governorRate: governor) == PaceController.initialRate)
        }
        #expect(pace.generation == 0, "following the governor is no loss decision")
        // Cut on a thin path to its floor; the governor grows: the floor lifts it.
        for _ in 0..<16 {
            pace.observe(generation: pace.generation, pacedAt: pace.rate, datagrams: 300, bytes: 300 * 1150,
                         lost: 300, governorRate: 500_000)
        }
        #expect(pace.rate == 1_000_000)
        let generation = pace.generation
        pace.follow(governorRate: 2_000_000)
        #expect(pace.rate == 4_000_000 && pace.generation == generation)
        #expect(pace.pace(governorRate: 4_000_000) == 8_000_000, "the floor, ahead of a follow")
    }
}

/// Wave 1b: the engine's pace under a stack that paces its own packets
/// (rust/quic), and the transport's handoff stamps.
@Suite struct StackPacingTests {
    /// Datagrams leave at the lower of the loss controller's pace and what
    /// video leaves them of the stack's rate (at least a quarter of it). No
    /// stack pacer: the loss controller's pace, as before.
    @Test func datagramsGetTheStacksShare() {
        #expect(HostEngine.datagramPace(lossPace: 50_000_000, stackPacingRate: nil, videoSendRate: 0) == 50_000_000)
        #expect(HostEngine.datagramPace(lossPace: 50_000_000, stackPacingRate: 2_400_000, videoSendRate: 0) == 2_400_000)
        #expect(HostEngine.datagramPace(lossPace: 50_000_000, stackPacingRate: 2_400_000, videoSendRate: 1_400_000) == 1_000_000)
        #expect(HostEngine.datagramPace(lossPace: 50_000_000, stackPacingRate: 2_400_000, videoSendRate: 9_000_000) == 600_000)
        #expect(HostEngine.datagramPace(lossPace: 3_000_000, stackPacingRate: 80_000_000, videoSendRate: 0) == 3_000_000)
    }

    /// When each datagram left (`DatagramHandoffLog`): runs at one time
    /// merge, gaps (a ring's drop-oldest) read as unknown, and the oldest
    /// runs go once the log is full.
    @Test func theHandoffLogKeepsRuns() {
        var log = DatagramHandoffLog(capacity: 4)
        log.record(first: 0, last: 9, atUS: 100)
        log.record(first: 10, last: 19, atUS: 100) // merges
        log.record(first: 25, last: 30, atUS: 200) // 20...24 dropped
        #expect(log.handoffUS(index: 0) == 100 && log.handoffUS(index: 19) == 100)
        #expect(log.handoffUS(index: 22) == nil)
        #expect(log.handoffUS(index: 27) == 200)
        #expect(log.handoffUS(index: 31) == nil)
        for k in 0..<4 { log.record(first: 31 + UInt64(k), last: 31 + UInt64(k), atUS: 300 + UInt64(k)) }
        #expect(log.handoffUS(index: 5) == nil, "the oldest runs are gone")
        #expect(log.handoffUS(index: 33) == 302)
    }
}

@Suite struct AdaptivePacingTests {
    /// Full-screen changes separated by idle (so the governor's bucket
    /// refills and each change goes out as one big paced batch), every
    /// round settled byte-exactly. Returns bottleneck drops per round.
    private func rounds(_ h: Harness, count: Int, seed: UInt64) -> [Int] {
        var rng = SplitMix64(seed: seed)
        var drops: [Int] = []
        for round in 0..<count {
            let before = h.link.bottleneckDroppedDatagrams
            h.frame.fillRandom(&rng)
            #expect(h.settle(maxSimMS: 60_000), "round \(round) must converge")
            #expect(h.canvasMatchesFrame(), "round \(round) must be byte-exact")
            drops.append(h.link.bottleneckDroppedDatagrams - before)
            h.run(untilUS: h.now + 3_000_000) // idle: the governor bucket refills
        }
        return drops
    }

    /// INV-4 extended to the pacer: while a full-screen batch is still
    /// leaving (well over 20 ms of backlog), the next capture is skipped
    /// instead of queued behind it — over QUIC, a queued second batch would
    /// overflow the pacer queue at cold start and drop the first batch's
    /// head.
    @Test func encoderWaitsOutThePacerBacklog() {
        var rng = SplitMix64(seed: 5105)
        let h = Harness(width: 1280, height: 1280, fastLink: true) // ~6.5 MB in one burst: ~130 ms at 50 MB/s
        h.link.bottleneck = .init(bytesPerSecond: 500_000_000, bufferBytes: 64 << 20)
        h.frame.fillRandom(&rng)
        h.encodeFrame()
        #expect(h.link.a.queuedDatagramBytes > 4 << 20, "the batch must still be leaving")
        h.frame.fillRandom(&rng) // every tile qualifies again
        h.run(untilUS: h.now + 16_000)
        h.encodeFrame()
        #expect(h.host.stats.pacerBacklogSkips == 1)
        #expect(h.host.openBatchCount == 1, "nothing may queue behind the backlog")
        #expect(h.settle(maxSimMS: 60_000) && h.canvasMatchesFrame())
    }

    /// A viewer that drains at 15 MB/s behind a 768 KB buffer, fed at the
    /// initial 50 MB/s pace: the first full-screen batch mostly overflows.
    /// The pace must come down to the drain rate and the overflow with it.
    @Test func slowViewerPullsThePaceDown() {
        let h = Harness(width: 1280, height: 1280, fastLink: true) // 400 tiles, ~6.5 MB RAW per change, one burst each
        let drain = 15_000_000
        h.link.bottleneck = .init(bytesPerSecond: drain, bufferBytes: 786_896)
        let drops = rounds(h, count: 6, seed: 5101)
        let rate = h.host.stats.datagramPaceRate
        #expect(h.host.stats.paceDecreases > 0)
        #expect(rate < drain * 3 / 2 && rate >= PaceController.minRate,
                "pace \(rate) should settle near the \(drain) B/s drain")
        let late = drops.suffix(3).reduce(0, +)
        #expect(late * 4 < drops[0], "overflow must fall well below the first round's: \(drops)")
    }

    /// 5 % random loss on a fast path is noise, not overflow: the pace holds.
    @Test func randomLossDoesNotCollapseThePace() {
        var faults = FaultConfig()
        faults.dropPermille = 50
        faults.seed = 5102
        let h = Harness(width: 1280, height: 1280, faults: faults)
        h.link.bottleneck = .init(bytesPerSecond: 500_000_000, bufferBytes: 64 << 20)
        _ = rounds(h, count: 3, seed: 5103)
        #expect(h.host.stats.paceDecreases == 0)
        #expect(h.host.stats.datagramPaceRate >= PaceController.initialRate)
    }

    /// A receiver faster than the initial pace: clean big batches probe up.
    @Test func fastViewerLetsThePaceRise() {
        let h = Harness(width: 1280, height: 1280)
        h.link.bottleneck = .init(bytesPerSecond: 500_000_000, bufferBytes: 64 << 20)
        _ = rounds(h, count: 3, seed: 5104)
        #expect(h.host.stats.paceDecreases == 0)
        #expect(h.host.stats.paceIncreases > 0)
        #expect(h.host.stats.datagramPaceRate > PaceController.initialRate)
    }
}
