import Foundation
import Testing
import GlassActWire
@testable import GlassActCore
import GlassActTestSupport
import GlassActCodec

/// darko-display Wave 10B, two ticks of churn before a region forms (an A/B:
/// `HostEngine.twoTickVideoForm`, `RuntimeToggle.hostTwoTickVideoForm`, off by default; §4.6
/// Formation): the first tick's tiles go out as lossless records at once, the second churning
/// capture in a row (within 150 ms; a drain tick between doesn't count) forms, on a normal tick and
/// a saturated one; large fresh churn and the cold start still form at once. Explicit dirty rects
/// throughout.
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

    /// Two clicks that each open a menu (one capture of 36 tiles), apart on a quiet screen (no
    /// capture between them: consecutive video ticks): never a region, 250 ms or seconds apart.
    /// Within `twoTickFormWindowUS` of each other they form, as two captures of motion do.
    @Test func isolatedClicksApartNeverForm() {
        let rig = Rig(seed: 10_205)
        rig.host.twoTickVideoForm = true
        rig.host.assumeFastLinkForTests()
        rig.ackAll()
        let formed = rig.host.stats.videoRegionsFormed
        for gapUS: UInt64 in [250_000, 3_000_000, 10_000_000] {
            rig.now += gapUS
            rig.moveBox()
            rig.encode([Self.box])
            rig.ackAll()
        }
        #expect(rig.host.stats.videoRegionsFormed == formed && rig.host.activeVideoRegionCount == 0,
                "each click a first capture")
        #expect(rig.host.stats.videoFormsDeferred == 3)
        rig.now += HostEngine.twoTickFormWindowUS - 16_000 - 1_000 // (the rig steps 16 ms after each capture)
        rig.moveBox()
        rig.encode([Self.box])
        #expect(rig.host.stats.videoRegionsFormed == formed + 1, "the second within the window forms")
    }

    /// Slow motion (two captures 100 ms apart) with a full-scan drain tick between them (nil
    /// rects, nothing changed): the drain doesn't break the run, the second capture forms. On a
    /// saturated tick the same.
    @Test(arguments: [false, true])
    func aDrainTickBetweenTwoChurningCapturesKeepsTheRun(_ saturated: Bool) {
        let rig = Rig(seed: 10_206)
        rig.host.twoTickVideoForm = true
        rig.host.assumeFastLinkForTests()
        rig.ackAll()
        if saturated { rig.openTwoBatches() }
        let formed = rig.host.stats.videoRegionsFormed
        rig.moveBox()
        rig.encode([Self.box], stepUS: 50_000)
        if !saturated { rig.ackAll() }
        rig.encode(nil, stepUS: 50_000) // the drain: a full scan, nothing changed
        #expect(rig.host.stats.videoRegionsFormed == formed && rig.host.stats.videoFormsDeferred == 1)
        rig.moveBox()
        rig.encode([Self.box])
        #expect(rig.host.stats.videoRegionsFormed == formed + 1, "the second churning capture, 100 ms on, forms")
    }

    /// A large change on a saturated tick (its sample's demand over `webpTileLimit`: a page swap
    /// under two open batches) still forms at once, as on a normal tick. 1472² is 23 × 23 tiles.
    @Test func aLargeChangeOnASaturatedTickStillFormsAtOnce() {
        let rig = Rig(side: 1472, seed: 10_207)
        rig.host.twoTickVideoForm = true
        rig.host.assumeFastLinkForTests()
        rig.openTwoBatches()
        #expect(rig.host.openBatchCount == 2, "setup: both slots open")
        let formed = rig.host.stats.videoRegionsFormed
        let dropped = rig.host.stats.batchesDropped
        rig.frame.fillRandom(&rig.rng)
        rig.encode([DirtyRect(x: 0, y: 0, width: 1472, height: 1472)], stepUS: 2_000)
        #expect(rig.host.stats.batchesDropped == dropped + 1, "an INV-4 skip: the saturated tick's look formed it")
        // (the mock's random 1472² frame is too big for one video message: the region then
        // dissolves to tiles at once, which `videoSaturatedForms` doesn't count)
        #expect(rig.host.stats.videoRegionsFormed == formed + 1, "formed on its capture")
        #expect(rig.host.stats.videoFormsDeferred == 0)
    }

    /// The thin-link re-form hold and two ticks both look at every churning capture: heavy motion
    /// (a full scan's 529 fresh tiles, no rects for `encodeTick`'s large-churn path) under a hold
    /// forms on its second capture — the second in a row, and the hold's second heavy one — not a
    /// third.
    @Test func aThinLinkHoldAndTwoTicksBothEndOnTheSecondCapture() {
        let rig = Rig(side: 1472, seed: 10_208)
        rig.host.twoTickVideoForm = true
        rig.host.assumeFastLinkForTests()
        rig.ackAll()
        rig.host.thinReformHoldUntilUS = rig.now + 10_000_000 // (a costly dissolve's hold, its repaint owed)
        rig.host.thinBackgroundCount = 1
        let formed = rig.host.stats.videoRegionsFormed
        rig.frame.fillRandom(&rig.rng)
        rig.encode(nil)
        #expect(rig.host.stats.videoRegionsFormed == formed && rig.host.stats.videoFormsDeferred == 1)
        rig.frame.fillRandom(&rig.rng)
        rig.encode(nil)
        #expect(rig.host.stats.thinLinkHoldsBroken == 1, "the hold's second heavy capture")
        #expect(rig.host.stats.videoRegionsFormed == formed + 1, "forms on the second capture")
    }

    /// Astra: the thin-link hold's heavy streak counts captures, not video ticks. Two heavy captures
    /// 125 ms apart with a 100 ms drain between them (a full scan, nothing changed) end the hold on
    /// the second, as two in a row do; a light capture between them (a keystroke's tile) still
    /// breaks the streak.
    @Test(arguments: [false, true])
    func aDrainBetweenTwoHeavyCapturesKeepsTheHoldsStreak(_ lightBetween: Bool) {
        let rig = Rig(side: 1472, seed: 10_209)
        rig.host.assumeFastLinkForTests()
        rig.ackAll()
        rig.host.thinReformHoldUntilUS = rig.now + 10_000_000 // (a costly dissolve's hold, its repaint owed)
        rig.host.thinBackgroundCount = 1
        let formed = rig.host.stats.videoRegionsFormed
        let all = DirtyRect(x: 0, y: 0, width: 1472, height: 1472)
        rig.frame.fillRandom(&rig.rng)
        rig.encode([all], stepUS: 25_000)
        #expect(rig.host.stats.videoRegionsFormed == formed && rig.host.stats.thinLinkReformsHeld == 1,
                "setup: the first heavy capture held")
        rig.encode(nil, stepUS: 100_000) // the drain: a full scan, nothing changed
        if lightBetween {
            rig.frame.fillRect(x: 0, y: 0, w: 64, h: 64, &rig.rng)
            rig.encode([SaturatedFormationTests.tile0])
        }
        rig.frame.fillRandom(&rig.rng)
        rig.encode([all])
        if lightBetween {
            #expect(rig.host.stats.thinLinkHoldsBroken == 0 && rig.host.stats.videoRegionsFormed == formed,
                    "a light capture between: not two heavy in a row")
        } else {
            #expect(rig.host.stats.thinLinkHoldsBroken == 1, "the drain neither counts nor breaks the streak")
            #expect(rig.host.stats.videoRegionsFormed == formed + 1, "forms on the second heavy capture")
        }
    }

    /// Astra: one page change is one capture. Under two open batches a saturated capture hashes only a
    /// 256-tile sample; once an ACK frees a slot, the drain of the retained frame (a full scan of the
    /// same frame) finds the unsampled rest changed. Marked as a drain it is no capture and no motion
    /// vote: the hold stands and nothing forms on the still screen. Unmarked (a plain full scan, as
    /// before), it would count as the second heavy capture and form.
    @Test(arguments: [true, false])
    func aRetainedFrameDrainIsNoSecondCapture(_ marked: Bool) {
        let rig = Rig(side: 1472, seed: 10_210)
        rig.host.assumeFastLinkForTests()
        rig.ackAll()
        rig.openTwoBatches()
        rig.host.thinReformHoldUntilUS = rig.now + 10_000_000 // (a costly dissolve's hold, its repaint owed)
        rig.host.thinBackgroundCount = 1
        let formed = rig.host.stats.videoRegionsFormed
        rig.frame.fillRandom(&rig.rng)
        rig.encode([DirtyRect(x: 0, y: 0, width: 1472, height: 1472)], stepUS: 25_000)
        #expect(rig.host.stats.videoRegionsFormed == formed && rig.host.stats.thinLinkReformsHeld == 1,
                "setup: the saturated capture's sample, held")
        let captures = rig.host.freshCaptureCounter
        rig.ackAll() // a slot frees
        rig.frame.encode(host: rig.host, dirtyRects: nil, nowUS: rig.now, retainedFrameDrain: marked)
        rig.now += 100_000
        if marked {
            #expect(rig.host.freshCaptureCounter == captures, "a drain is no capture")
            #expect(rig.host.stats.videoDrainVotesIgnored == 1)
            #expect(rig.host.stats.thinLinkHoldsBroken == 0 && rig.host.stats.videoRegionsFormed == formed,
                    "the still screen stays off video")
        } else {
            #expect(rig.host.stats.thinLinkHoldsBroken == 1 && rig.host.stats.videoRegionsFormed == formed + 1,
                    "unmarked, the rescan was a second heavy capture (the bug)")
        }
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

    /// The record arrived but wasn't applied (DELTA_NACK: its base didn't match the canvas), before
    /// or after its batch's ACK: its tile's repaint goes by the tile path at once, absolute and
    /// newer, while the region lives, as a lost one's does.
    @Test(arguments: [false, true])
    func aNackedRecordIsRepaintedWhileTheRegionLives(_ ackFirst: Bool) {
        let rig = SaturatedFormationTests.Rig(seed: 10_215)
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
        #expect(rig.host.stats.idleRegionLosslessTiles == 1)
        let record = rig.host.inflight(forTile: 0)
        #expect(record.seq != 0)
        let nack = Data(ControlMessage.deltaNack(frameSeq: record.seq, tiles: [0]).encoded())
        if ackFirst { rig.ackAll() }
        rig.host.handleControl(nack, nowUS: rig.now)
        if !ackFirst { rig.ackAll() } // (received, not applied: stale under the NACK)
        #expect(rig.host.ackedHash(forTile: 0) == 0, "the Viewer's copy unknown")
        rig.encode([])
        let again = rig.host.inflight(forTile: 0)
        #expect(again.seq != 0 && Serial.newer(again.seq, than: record.seq), "repainted now, newer")
        #expect(again.hash == record.hash, "the same content")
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
