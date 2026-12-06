import Foundation
import Testing
import GlassActWire
@testable import GlassActCore
import GlassActTransport
import GlassActTestSupport

/// Scroll detection runs on fresh damage only (§4.8, `maybeEmitScroll`).
/// Live (2026-12-06, an idle 4K desktop): owed tiles — a dissolve's cold
/// repaint, governor-starved tiles — qualified on every tick, and with 64 of
/// them the shift search (`probe2DShift`'s memmem, the row signatures) ran
/// at 60 fps: 65 % of `encodeTick`. The same owed tiles fed video
/// formation's demand and churn, re-forming the region on a still screen.
@Suite struct ScrollSearchGateTests {
    /// 1280² is 400 tiles: a search needs 64 qualifying tiles
    /// (`scrollMinQualified`) and 48 settled ones in its box. Settled and
    /// observed (one tick with no damage after the settle).
    private func settled(seed: UInt64, video: Bool = false) -> (Harness, SplitMix64) {
        var rng = SplitMix64(seed: seed)
        let h = Harness(width: 1280, height: 1280, video: video, fastLink: true)
        h.frame.fillRandom(&rng)
        h.encodeFrame()
        #expect(h.settle(maxSimMS: 120_000))
        h.encodeFrame(dirtyRects: [])
        h.run(untilUS: h.now + 20_000)
        return (h, rng)
    }

    /// Every other tile of the 20×20 grid.
    private func checkerboard() -> [UInt16] {
        var tiles: [UInt16] = []
        for idx in 0..<400 where (idx / 20 + idx % 20) % 2 == 0 {
            tiles.append(UInt16(idx))
        }
        return tiles
    }

    /// Owed tiles alone — however many, under no rect, a coalesced rect or a
    /// full scan — are never searched for a shift. Fresh damage on as many
    /// tiles is (the control).
    @Test func owedTilesAloneNeverSearchForAShift() {
        let (h, seeded) = settled(seed: 9101)
        var rng = seeded
        // Every other tile (a checkerboard, 200) the viewer NACKed: cold,
        // owed a repaint and qualifying until re-ACKed, with the settled
        // half between them (a box a search would accept).
        let nack = ControlMessage.deltaNack(frameSeq: h.host.currentFrameSeq &- 1, tiles: checkerboard())
        h.host.handleControl(Data(nack.encoded()), nowUS: h.now)
        #expect(h.host.pendingRepaintTiles >= 200)
        let searches = h.host.stats.scrollSearches
        h.encodeFrame(dirtyRects: [])
        h.encodeFrame(dirtyRects: [DirtyRect(x: 0, y: 0, width: 1280, height: 1280)]) // nothing changed
        h.encodeFrame() // a full scan
        #expect(h.host.stats.scrollSearches == searches, "owed tiles searched for a shift")
        #expect(h.host.stats.scroll2DProbes == 0)
        h.run(untilUS: h.now + 50_000)

        // Fresh damage on 100 settled tiles: searched (nothing explains random pixels).
        h.frame.fillRect(x: 640, y: 640, w: 640, h: 640, &rng)
        h.encodeFrame(dirtyRects: [DirtyRect(x: 640, y: 640, width: 640, height: 640)])
        #expect(h.host.stats.scrollSearches == searches + 1)
        #expect(h.host.stats.scroll2DProbes == 1)
        #expect(h.settle(maxSimMS: 120_000))
        #expect(h.canvasMatchesFrame())
    }

    /// Heavy motion no shift explains backs the 2-D probe off after three
    /// misses, the backoff growing while the misses go on; a new burst of
    /// motion after a pause probes again at once, and so does every tick of
    /// a real drag (a hit resets it).
    @Test func missesBackTheProbeOffAndANewBurstProbesAgain() {
        let (h, seeded) = settled(seed: 9102)
        var rng = seeded
        let box = DirtyRect(x: 0, y: 0, width: 640, height: 640) // 100 tiles
        func churn(_ ticks: Int) {
            for _ in 0..<ticks {
                h.frame.fillRect(x: box.x, y: box.y, w: box.width, h: box.height, &rng)
                h.encodeFrame(dirtyRects: [box])
                h.run(untilUS: h.now + 16_000)
            }
        }
        churn(3)
        #expect(h.host.stats.scroll2DProbes == 3)
        #expect(h.host.stats.scroll2DBackoffSkips == 0)
        churn(5) // 80 ms: inside the first 100 ms backoff
        #expect(h.host.stats.scroll2DProbes == 3)
        #expect(h.host.stats.scroll2DBackoffSkips == 5)
        churn(3) // past it: one probe, a miss, and a 200 ms backoff
        #expect(h.host.stats.scroll2DProbes == 4)

        h.run(untilUS: h.now + 300_000) // a pause: the next motion is a new burst
        churn(1)
        #expect(h.host.stats.scroll2DProbes == 5, "a new burst probes at once")
        #expect(h.settle(maxSimMS: 120_000))
        #expect(h.canvasMatchesFrame())
    }

    /// A lossless-only peer (no video negotiated) keeps the per-tile
    /// observations the gate reads, and real scrolls still ship as one op.
    @Test func aLosslessPeerObservesAndStillShipsScrolls() {
        let (h, seeded) = settled(seed: 9103)
        var rng = seeded
        for idx in [0, 199, 399] {
            #expect(h.host.lastObservedHash[idx] != 0, "tile \(idx) never observed")
        }
        // The whole screen scrolls up 128 px; a strip of new content below.
        let rowBytes = h.frame.width * 4
        let dy = 128
        let keep = (h.frame.height - dy) * rowBytes
        let snapshot = h.frame.bytes
        h.frame.bytes.withUnsafeMutableBytes { dst in
            snapshot.withUnsafeBytes { src in
                dst.baseAddress!.copyMemory(from: src.baseAddress!.advanced(by: dy * rowBytes), byteCount: keep)
            }
        }
        h.frame.fillRect(x: 0, y: h.frame.height - dy, w: h.frame.width, h: dy, &rng)
        let scrolls = h.host.stats.scrollsSent
        h.encodeFrame(dirtyRects: [DirtyRect(x: 0, y: 0, width: 1280, height: 1280)])
        #expect(h.host.stats.scrollsSent == scrolls + 1, "a real scroll ships as one op")
        #expect(h.settle(maxSimMS: 120_000))
        #expect(h.canvasMatchesFrame())
        #expect(h.host.stats.scrollDigestRepairs == 0)
    }

    /// Owed tiles never observed (a tick that forms a region returns before
    /// observing, and a dissolve leaves tiles it can't reveal unknown) are no
    /// churn: under a coalesced full-screen rect or a full scan of a still
    /// screen, 200 of them don't form video. Counted (their hash differs
    /// from the 0 of "never observed" and from a cold ACKed hash), they did,
    /// and the region's own repaint could re-form it.
    @Test func neverObservedOwedTilesDontFormVideo() {
        let (h, _) = settled(seed: 9106, video: true)
        #expect(h.host.activeVideoRegionCount == 0)
        let formed = h.host.stats.videoRegionsFormed
        let tiles = checkerboard()
        for t in tiles { h.host.lastObservedHash[Int(t)] = 0 }
        let nack = ControlMessage.deltaNack(frameSeq: h.host.currentFrameSeq &- 1, tiles: tiles)
        h.host.handleControl(Data(nack.encoded()), nowUS: h.now)
        for tick in 0..<10 {
            h.encodeFrame(dirtyRects: tick % 2 == 0 ? [DirtyRect(x: 0, y: 0, width: 1280, height: 1280)] : nil)
            h.run(untilUS: h.now + 16_000)
        }
        #expect(h.host.stats.videoRegionsFormed == formed, "a still screen's owed tiles formed video")
        #expect(h.settle(maxSimMS: 120_000))
        #expect(h.canvasMatchesFrame())
    }

    /// End to end on a slow path: a video cold start (no tile observed)
    /// whose region dissolves into a repaint that stays owed for its round
    /// trips, under a still screen's coalesced full-screen rects (or full
    /// scans), never re-forms video, never probes for a drag, and converges.
    /// (A regression check: the first tick after the dissolve observes what
    /// it volunteers, so this held before the rule changed too;
    /// `neverObservedOwedTilesDontFormVideo` pins the rule itself.)
    @Test(arguments: [true, false])
    func aStillScreensOwedRepaintDoesntReformVideo(coalescedRects: Bool) {
        var faults = FaultConfig()
        faults.latencyMinUS = 150_000
        faults.latencyMaxUS = 200_000
        faults.seed = 4
        var rng = SplitMix64(seed: coalescedRects ? 9104 : 9105)
        let h = Harness(width: 1280, height: 1280, faults: faults, video: true)
        let full = DirtyRect(x: 0, y: 0, width: 1280, height: 1280)
        h.run(untilUS: 1_000_000) // the handshake, over the slow path
        h.frame.fillRandom(&rng)
        h.encodeFrame() // the cold start forms the region: no tile is observed
        #expect(h.host.activeVideoRegionCount == 1)
        var formed = h.host.stats.videoRegionsFormed
        var dissolved = false
        for _ in 0..<400 { // 6.4 s of a still screen
            h.encodeFrame(dirtyRects: coalescedRects ? [full] : nil)
            h.run(untilUS: h.now + 16_000)
            if !dissolved && h.host.activeVideoRegionCount == 0 {
                dissolved = true
                formed = h.host.stats.videoRegionsFormed
            }
        }
        #expect(dissolved, "the still region must dissolve")
        #expect(h.host.stats.videoRegionsFormed == formed,
                "re-formed \(h.host.stats.videoRegionsFormed - formed)× from its own repaint")
        #expect(h.host.stats.scroll2DProbes == 0)
        #expect(h.settle(maxSimMS: 240_000))
        #expect(h.canvasMatchesFrame())
    }
}
