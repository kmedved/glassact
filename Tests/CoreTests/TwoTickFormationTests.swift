import Foundation
import Testing
import GlassActWire
@testable import GlassActCore
import GlassActTestSupport
import GlassActCodec

/// darko-display Wave 10B, two ticks of churn before a region forms (an A/B:
/// `HostEngine.twoTickVideoForm`, `RuntimeToggle.hostTwoTickVideoForm`, off by default; §4.6
/// Formation): the first tick's tiles go out as lossless records at once, the second consecutive
/// churning tick forms, on a normal tick and a saturated one; large fresh churn and the cold start
/// still form at once. Explicit dirty rects throughout.
@Suite struct TwoTickFormationTests {
    typealias Rig = SaturatedFormationTests.Rig
    static let box = SaturatedFormationTests.box

    /// Settled (nothing open), the box (36 tiles) changes on one normal tick: no region, and its
    /// tiles went out in that tick's batch. The same motion on the next tick forms. Off: the first
    /// tick forms.
    @Test(arguments: [true, false])
    func aNormalTickFormsOnTheSecondChurningTick(_ on: Bool) {
        let rig = Rig(seed: 10_201)
        rig.host.twoTickVideoForm = on
        rig.host.assumeFastLinkForTests() // (every changed tile admitted on its tick)
        rig.ackAll()
        #expect(rig.host.openBatchCount == 0, "setup: nothing open")
        let formed = rig.host.stats.videoRegionsFormed
        let tiles = rig.host.stats.tilesSent
        rig.moveBox()
        rig.encode([Self.box])
        #expect(rig.host.stats.tilesSent - tiles == 36, "the first tick's tiles go out as records at once")
        guard on else {
            #expect(rig.host.stats.videoRegionsFormed == formed + 1, "off: the first churning tick forms")
            return
        }
        #expect(rig.host.stats.videoRegionsFormed == formed && rig.host.activeVideoRegionCount == 0)
        #expect(rig.host.stats.videoFormsDeferred == 1)
        rig.ackAll()
        rig.moveBox()
        rig.encode([Self.box])
        #expect(rig.host.stats.videoRegionsFormed == formed + 1, "the second churning tick in a row forms")
    }

    /// A tick without churn between two churning ones breaks the run: the third tick is a first
    /// again, the fourth forms.
    @Test func aQuietTickInBetweenStartsOver() {
        let rig = Rig(seed: 10_202)
        rig.host.twoTickVideoForm = true
        let formed = rig.host.stats.videoRegionsFormed
        rig.moveBox()
        rig.encode([Self.box])
        rig.ackAll()
        rig.frame.fillRect(x: 0, y: 0, w: 64, h: 64, &rig.rng) // a keystroke's tile: no churn to speak of
        rig.encode([SaturatedFormationTests.tile0])
        rig.ackAll()
        rig.moveBox()
        rig.encode([Self.box])
        rig.ackAll()
        #expect(rig.host.stats.videoRegionsFormed == formed, "not consecutive")
        #expect(rig.host.stats.videoFormsDeferred == 2)
        rig.moveBox()
        rig.encode([Self.box])
        #expect(rig.host.stats.videoRegionsFormed == formed + 1)
    }

    /// Both batches open: the saturated look follows the same rule (its tiles wait for a slot, as
    /// every saturated tick's, INV-4).
    @Test func aSaturatedTickFormsOnTheSecondChurningTick() {
        let rig = Rig(seed: 10_203)
        rig.host.twoTickVideoForm = true
        rig.openTwoBatches()
        let formed = rig.host.stats.videoRegionsFormed
        let datagrams = rig.capture.sentDatagrams.count
        rig.moveBox()
        rig.encode([Self.box], stepUS: 2_000)
        #expect(rig.host.stats.videoRegionsFormed == formed && rig.host.stats.videoFormsDeferred == 1)
        rig.moveBox()
        rig.encode([Self.box], stepUS: 2_000)
        #expect(rig.host.stats.videoRegionsFormed == formed + 1 && rig.host.stats.videoSaturatedForms == 1)
        #expect(rig.capture.sentDatagrams.count == datagrams, "INV-4: no third batch")
    }

    /// Large fresh churn (over `webpTileLimit` fresh tiles) still forms on its own tick:
    /// 1472 × 1024 is 23 × 16 = 368 tiles.
    @Test func largeFreshChurnStillFormsAtOnce() {
        let rig = Rig(side: 1472, seed: 10_204)
        rig.host.twoTickVideoForm = true
        rig.ackAll()
        let formed = rig.host.stats.videoRegionsFormed
        let all = DirtyRect(x: 0, y: 0, width: 1472, height: 1472)
        rig.frame.fillRandom(&rig.rng)
        rig.encode([all])
        #expect(rig.host.stats.videoRegionsFormed == formed + 1, "a page swap forms on its tick")
        #expect(rig.host.stats.videoFormsDeferred == 0)
    }
}

/// darko-display Wave 10B, small changes to an idle region (an A/B: `HostEngine.idleRegionLossless`,
/// `RuntimeToggle.hostIdleRegionLossless`, off by default; §4.6): a capture touching fewer than 32
/// tiles of a live region no frame went to for 200 ms sends them as that tick's records, and no
/// frame. The Viewer shows them exactly at once (no video over them: INV-3, INV-8), and the
/// region's next frame, which carries them to the encoder, doesn't claim them.
@Suite struct IdleRegionLosslessTests {
    /// A live region (whole-screen motion, then still), its handoff slow (no fast settle), over
    /// the in-process link.
    final class Rig {
        let h = Harness(width: 1024, height: 512, video: true) // 16 × 8 tiles
        var rng: SplitMix64
        init(on: Bool, seed: UInt64) {
            rng = SplitMix64(seed: seed)
            h.host.idleRegionLossless = on
            h.host.fastFocusSettle = false
            for _ in 0..<6 {
                h.frame.fillRandom(&rng)
                h.encodeFrame()
                h.run(untilUS: h.now + 16_000)
            }
            h.run(untilUS: h.now + 300_000) // still: no frame to the encoder for 300 ms
        }

        /// Tiles 17 and 18 (row 1): a keystroke's change.
        static let keys = DirtyRect(x: 64, y: 64, width: 128, height: 64)
        func type() {
            h.frame.fillRect(x: Self.keys.x, y: Self.keys.y, w: Self.keys.width, h: Self.keys.height, &rng)
            h.encodeFrame(dirtyRects: [Self.keys])
        }

        func canvasTileIsExact(_ idx: Int) -> Bool {
            let want = h.frame.tightTile(idx)
            let grid = TileGrid(width: 1024, height: 512)
            let (x, y, tw, th) = grid.rect(of: idx)
            var got = [UInt8](repeating: 0, count: tw * th * 4)
            h.viewer.withCanvas { canvas in
                got.withUnsafeMutableBytes { dst in
                    _ = TileOps.extract(src: canvas, bytesPerRow: 1024 * 4, x: x, y: y, tw: tw, th: th, into: dst)
                }
            }
            return got == want
        }
    }

    @Test func aKeystrokeOnAnIdleRegionGoesAsRecordsAtOnce() {
        let rig = Rig(on: true, seed: 10_211)
        let h = rig.h
        #expect(h.host.activeVideoRegionCount == 1, "setup: the region is live")
        #expect(h.viewer.tileShowsVideo(17) && h.viewer.tileShowsVideo(18), "setup: video shows there")
        let frames = h.host.stats.videoFramesSent
        let tiles = h.host.stats.tilesSent
        rig.type()
        #expect(h.host.stats.idleRegionLosslessTicks == 1 && h.host.stats.idleRegionFramesSaved == 1)
        #expect(h.host.stats.tilesSent - tiles == 2, "both tiles in this tick's batch")
        #expect(h.host.stats.videoFramesSent == frames, "no frame from the idle encoder")
        #expect(h.host.stats.idleRegionLosslessTiles == 2)
        h.run(untilUS: h.now + 30_000)
        for idx in [17, 18] {
            #expect(!h.viewer.tileShowsVideo(idx), "tile \(idx): the record beats the overlay")
            #expect(rig.canvasTileIsExact(idx), "tile \(idx): exactly the new content (INV-8)")
        }
        #expect(h.viewer.tileShowsVideo(0), "the rest of the region still shows its video")

        // Motion resumes: the next frame carries the change to the encoder but leaves those tiles
        // on their exact copies; later changes to them are video's again.
        let half = DirtyRect(x: 512, y: 0, width: 512, height: 256) // 32 tiles
        h.frame.fillRect(x: half.x, y: half.y, w: half.width, h: half.height, &rig.rng)
        h.encodeFrame(dirtyRects: [half])
        h.run(untilUS: h.now + 30_000)
        #expect(h.host.stats.videoFramesSent > frames)
        #expect(!h.viewer.tileShowsVideo(17) && rig.canvasTileIsExact(17), "unclaimed: still the exact record")
        h.run(untilUS: h.now + 4_000_000)
        #expect(h.settle())
        #expect(h.canvasMatchesFrame(), "exact once settled")
    }

    /// The record is lost: it times out, and its tile's cold repaint goes by the tile path at once,
    /// newer than any claim, while the region lives (no frame carried the change; nothing else
    /// would send it before the dissolve). ACKs by hand over a capture transport.
    @Test func aLostRecordIsRepaintedWhileTheRegionLives() {
        let rig = SaturatedFormationTests.Rig(seed: 10_214)
        rig.host.idleRegionLossless = true
        rig.host.fastFocusSettle = false
        rig.host.assumeFastLinkForTests()
        let all = DirtyRect(x: 0, y: 0, width: 512, height: 512)
        for _ in 0..<3 {
            rig.frame.fillRandom(&rig.rng)
            rig.encode([all])
            rig.ackAll()
        }
        #expect(rig.host.activeVideoRegionCount == 1, "setup: a live region")
        rig.now += 300_000
        rig.frame.fillRect(x: 0, y: 0, w: 64, h: 64, &rig.rng)
        rig.encode([SaturatedFormationTests.tile0])
        #expect(rig.host.stats.idleRegionLosslessTicks == 1 && rig.host.stats.idleRegionLosslessTiles == 1)
        let lost = rig.host.inflight(forTile: 0)
        #expect(lost.seq != 0)
        rig.capture.sentDatagrams.removeAll() // lost
        rig.now += 2 * rig.host.timeoutUS(serializationUS: 0) + 100_000
        rig.encode([])
        let again = rig.host.inflight(forTile: 0)
        #expect(again.seq != 0 && Serial.newer(again.seq, than: lost.seq), "repainted now, newer")
        #expect(again.hash == lost.hash, "the same content, absolute")
        #expect(rig.host.activeVideoRegionCount == 1, "while the region lives")
        rig.ackAll()
        #expect(rig.host.ackedHash(forTile: 0) == again.hash)
    }

    @Test func offAKeystrokeIsAFrame() {
        let rig = Rig(on: false, seed: 10_212)
        let frames = rig.h.host.stats.videoFramesSent
        let tiles = rig.h.host.stats.tilesSent
        rig.type()
        #expect(rig.h.host.stats.videoFramesSent == frames + 1)
        #expect(rig.h.host.stats.tilesSent == tiles)
        #expect(rig.h.host.stats.idleRegionLosslessTicks == 0)
    }

    /// Not idle (a frame went within 200 ms), or not small (32 tiles or more): a frame, as before.
    @Test func aBusyRegionOrALargeChangeStaysOnVideo() {
        let rig = Rig(on: true, seed: 10_213)
        let h = rig.h
        let half = DirtyRect(x: 512, y: 0, width: 512, height: 256) // 32 tiles: a frame
        h.frame.fillRect(x: half.x, y: half.y, w: half.width, h: half.height, &rig.rng)
        h.encodeFrame(dirtyRects: [half])
        h.run(untilUS: h.now + 50_000)
        let frames = h.host.stats.videoFramesSent
        rig.type()
        #expect(h.host.stats.idleRegionLosslessTicks == 0, "a frame went 50 ms ago")
        #expect(h.host.stats.videoFramesSent == frames + 1)

        h.run(untilUS: h.now + 300_000)
        h.frame.fillRect(x: 0, y: 0, w: 512, h: 256, &rig.rng)
        h.encodeFrame(dirtyRects: [DirtyRect(x: 0, y: 0, width: 512, height: 256)]) // 32 tiles
        #expect(h.host.stats.idleRegionLosslessTicks == 0, "32 tiles is a region's motion")
        #expect(h.host.stats.videoFramesSent == frames + 2)
    }
}
