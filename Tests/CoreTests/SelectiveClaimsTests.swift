import Foundation
import Testing
@testable import GlassActCore
import GlassActTransport
import GlassActCodec
import GlassActTestSupport

/// Selective initial claims (§4.6, Wave 6B): motion in part of the screen forms the full-screen region, and its
/// first frame used to claim every tile — the still text and code around the motion flipped to lossy video for
/// as long as the region lived. Mid-session, the first frame claims only the tiles not exact on the canvas.
@Suite struct SelectiveClaimsTests {
    static let side = 1280 // 20×20 = 400 tiles
    static let box = DirtyRect(x: 128, y: 128, width: 384, height: 384) // 36 tiles

    /// Settled, observed, video negotiated.
    private func settled(seed: UInt64, faults: FaultConfig = .none) -> (Harness, SplitMix64) {
        var rng = SplitMix64(seed: seed)
        let h = Harness(width: Self.side, height: Self.side, faults: faults, video: true, fastLink: true)
        h.run(untilUS: 1_000_000)
        h.frame.fillRandom(&rng)
        h.encodeFrame()
        #expect(h.settle(maxSimMS: 120_000))
        h.encodeFrame(dirtyRects: [])
        h.run(untilUS: h.now + 20_000)
        #expect(h.host.activeVideoRegionCount == 0)
        return (h, rng)
    }

    private func moveBox(_ h: Harness, _ rng: inout SplitMix64, extra: [DirtyRect] = []) {
        h.frame.fillRect(x: Self.box.x, y: Self.box.y, w: Self.box.width, h: Self.box.height, &rng)
        h.encodeFrame(dirtyRects: [Self.box] + extra)
    }

    private func shownCount(_ h: Harness) -> Int {
        (0..<(Self.side / 64 * Self.side / 64)).filter { h.host.videoShown[$0] }.count
    }

    /// Motion on 36 tiles forms the region: those 36 go to video; the 364 still, exact tiles stay on their
    /// canvas copy (no overlay) and the screen settles byte-exact.
    @Test func stillTilesStayOffVideoWhenMotionFormsTheRegion() {
        var (h, rng) = settled(seed: 6301)
        h.host.twoTickVideoForm = false // (one burst forms the region here)
        let formed = h.host.stats.videoRegionsFormed
        moveBox(h, &rng) // (its tiles also go as records on this tick, which beat the first frame)
        #expect(h.host.stats.videoRegionsFormed == formed + 1, "the motion formed the region")
        #expect(h.host.stats.formationTilesLeftExact == 364)
        for _ in 0..<4 { // the motion goes on, on video
            h.run(untilUS: h.now + 16_000)
            moveBox(h, &rng)
        }
        h.run(untilUS: h.now + 30_000)
        #expect(h.host.activeVideoRegionCount == 1 && h.host.stats.videoRegionsFormed == formed + 1)
        #expect(shownCount(h) == 36)
        #expect(h.viewer.overlayVisibleTileCount == 36, "\(h.viewer.overlayVisibleTileCount) tiles on video")
        #expect(!h.viewer.tileShowsVideo(0) && !h.viewer.tileShowsVideo(399), "a still corner stays exact")
        #expect(h.viewer.tileShowsVideo(3 * 20 + 3), "a moving tile shows video")
        #expect(h.settle(maxSimMS: 120_000))
        #expect(h.canvasMatchesFrame())
    }

    /// The A→B→A race: a tile ACKed at A, sent B (still in flight), back at A when the region forms. Its content
    /// equals the ACKed copy, but B may land after it: it's claimed, so the video shows A whatever lands.
    @Test func aTileWithASendInFlightIsClaimed() {
        var faults = FaultConfig()
        faults.latencyMinUS = 100_000
        faults.latencyMaxUS = 100_000
        var (h, rng) = settled(seed: 6302, faults: faults)
        h.host.twoTickVideoForm = false // (one burst forms the region here)
        let corner = DirtyRect(x: 1216, y: 1216, width: 64, height: 64) // tile 399
        let a = h.frame.tightTile(399)
        h.frame.fillRect(x: corner.x, y: corner.y, w: corner.width, h: corner.height, &rng) // B
        h.encodeFrame(dirtyRects: [corner])
        #expect(h.host.inflight(forTile: 399).seq != 0, "B in flight")
        h.run(untilUS: h.now + 16_000)
        for row in 0..<64 { // back to A
            let o = ((1216 + row) * Self.side + 1216) * 4
            h.frame.bytes.replaceSubrange(o..<(o + 256), with: a[(row * 256)..<(row * 256 + 256)])
        }
        moveBox(h, &rng, extra: [corner])
        #expect(h.host.activeVideoRegionCount == 1)
        #expect(h.host.inflight(forTile: 399).seq != 0, "B still in flight at the formation")
        #expect(h.host.ackedHash(forTile: 399) == XXH64.hash(a), "and A the ACKed copy")
        h.run(untilUS: h.now + 5_000)
        #expect(h.host.videoShown[399], "claimed: whatever lands, the video shows A")
        #expect(shownCount(h) == 37)
        #expect(h.settle(maxSimMS: 120_000))
        #expect(h.canvasMatchesFrame())
    }

    /// Cold start: nothing on the canvas is exact, so the first frame claims every tile.
    @Test func aColdStartClaimsEveryTile() {
        var rng = SplitMix64(seed: 6303)
        let h = Harness(width: Self.side, height: Self.side, video: true, fastLink: true)
        h.frame.fillRandom(&rng)
        h.encodeFrame()
        h.run(untilUS: h.now + 30_000)
        #expect(h.host.activeVideoRegionCount == 1)
        #expect(h.host.stats.selectiveFormations == 0)
        #expect(shownCount(h) == 400)
        #expect(h.viewer.overlayVisibleTileCount == 400)
    }

    /// Off (`selectiveInitialClaims`), a mid-session formation claims the whole region, as before.
    @Test func offClaimsTheWholeRegionAsBefore() {
        var (h, rng) = settled(seed: 6304)
        h.host.selectiveInitialClaims = false
        moveBox(h, &rng)
        for _ in 0..<4 {
            h.run(untilUS: h.now + 16_000)
            moveBox(h, &rng)
        }
        h.run(untilUS: h.now + 30_000)
        #expect(h.host.activeVideoRegionCount == 1)
        #expect(shownCount(h) == 400)
        #expect(h.viewer.overlayVisibleTileCount == 400)
    }
}
