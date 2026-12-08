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
/// `RuntimeToggle.hostIdleRegionLossless`, off by default; §4.6): a capture touching a few tiles of
/// a live region no frame went to for 200 ms sends them as that tick's records, and no frame
/// (Wave 11's byte bound on how many: `IdleRegionByteBoundTests`). The Viewer shows them exactly
/// at once (no video over them: INV-3, INV-8), and the region's next frame, which carries them to
/// the encoder, doesn't claim them.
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

    /// Not idle (a frame went within 200 ms), or not small (32 noisy tiles, at a RAW-sized estimate,
    /// are over 100 ms of the governor's starting rate): a frame, as before.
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
        #expect(32 * h.host.governor.admissionEstimate
                > h.host.governor.rate(h.host.rateLimit) * Int(HostEngine.idleRegionLosslessBudgetUS) / 1_000_000,
                "setup: 32 RAW-sized tiles are over the budget")
        let over = h.host.stats.idleRegionOverBudget
        h.encodeFrame(dirtyRects: [DirtyRect(x: 0, y: 0, width: 512, height: 256)]) // 32 tiles
        #expect(h.host.stats.idleRegionLosslessTicks == 0, "32 noisy tiles are over the budget")
        #expect(h.host.stats.idleRegionOverBudget == over + 1)
        #expect(h.host.stats.videoFramesSent == frames + 2)
    }
}

/// darko-display Wave 11, the byte-bounded change to an idle region (`HostEngine.idleRegionLossless`;
/// §4.6): a change of up to 256 tiles whose records, at the governor's per-tile estimate, leave
/// within 100 ms of its rate goes as that tick's records and no frame — a menu, a popup, a click
/// box; one over the budget (costly tiles, a thin link) or over the ceiling, and a second large
/// one within 200 ms (motion), stays on video. Explicit dirty rects throughout.
@Suite struct IdleRegionByteBoundTests {
    /// 1536 × 1024 (24 × 16 tiles) of ordinary UI — flat panels and text strokes — over the
    /// in-process link: settled, the governor's per-tile estimate learned from UI records (typing),
    /// then a full-screen region formed by UI motion and left still for 300 ms.
    final class Rig {
        static let width = 1536, height = 1024
        let h = Harness(width: Rig.width, height: Rig.height, video: true, fastLink: true)
        var rng: SplitMix64
        let grid = TileGrid(width: Rig.width, height: Rig.height)

        /// `costlyTiles`: what the tile path learns from is noise (photos, video in a page), each
        /// record RAW-sized, not text.
        init(seed: UInt64, costlyTiles: Bool = false, on: Bool = true) {
            rng = SplitMix64(seed: seed)
            h.host.idleRegionLossless = on
            h.host.fastFocusSettle = false
            paintUI(DirtyRect(x: 0, y: 0, width: Self.width, height: Self.height), variant: 0)
            _ = h.settle() // (setup only: the cold start's region dissolves, its repaint goes by records)
            // Typing: one tile a tick, each its own batch, so the estimate learns what records cost.
            for i in 0..<40 {
                let key = DirtyRect(x: 64 * (i % 24), y: 64 * (15 - i / 24), width: 64, height: 64)
                if costlyTiles { noise(key) } else { paintUI(key, variant: 1 + i % 2) }
                h.encodeFrame(dirtyRects: [key])
                h.run(untilUS: h.now + 20_000)
            }
            // Whole-screen UI motion forms the region; then still.
            let all = DirtyRect(x: 0, y: 0, width: Self.width, height: Self.height)
            for v in 3..<7 {
                paintUI(all, variant: v)
                h.encodeFrame(dirtyRects: [all])
                h.run(untilUS: h.now + 16_000)
            }
            h.run(untilUS: h.now + 300_000) // no frame to the encoder for 300 ms
        }

        /// Flat panels and dark text strokes, their colours and lines by `variant`, the page
        /// scrolled `dy` rows up: LZBITMAP / VP8L territory, as a menu, a dialog or a page of text is.
        func paintUI(_ r: DirtyRect, variant: Int, dy: Int = 0) {
            let w = Self.width
            for row in r.y..<min(r.y + r.height, Self.height) {
                let y = row + dy
                for x in r.x..<min(r.x + r.width, w) {
                    let i = (row * w + x) * 4
                    let panel = UInt8(truncatingIfNeeded: ((x / 96) + (y / 80) + variant) % 3 * 60 + 40 + variant * 7)
                    let ink = ((y + variant * 3) % 14 < 2 && ((x + variant) / 5) % 3 != 0)
                        || ((x + variant * 5) % 23 == 0 && (y + variant * 3) % 14 < 9)
                    h.frame.bytes[i] = ink ? 20 : panel
                    h.frame.bytes[i + 1] = ink ? 20 : panel &+ 30
                    h.frame.bytes[i + 2] = ink ? 20 : panel &+ 60
                    h.frame.bytes[i + 3] = 255
                }
            }
        }

        func noise(_ r: DirtyRect) {
            h.frame.fillRect(x: r.x, y: r.y, w: r.width, h: r.height, &rng)
        }

        /// The tiles `r` covers.
        func tiles(_ r: DirtyRect) -> [Int] {
            var out: [Int] = []
            for row in r.y / 64...(r.y + r.height - 1) / 64 {
                for col in r.x / 64...(r.x + r.width - 1) / 64 { out.append(row * grid.cols + col) }
            }
            return out
        }

        /// What `idleRegionRecordsFit` allows now: the governor's rate × 100 ms, its per-tile charge.
        var budget: Int {
            h.host.governor.rate(h.host.rateLimit) * Int(HostEngine.idleRegionLosslessBudgetUS) / 1_000_000
        }
        var estimate: Int { h.host.governor.admissionEstimate }
        /// What it charges a tile now: `estimate`, at least the thin-link floor on a constrained link.
        var charge: Int { h.host.idleRegionTileCharge }

        func canvasTileIsExact(_ idx: Int) -> Bool {
            let want = h.frame.tightTile(idx)
            let (x, y, tw, th) = grid.rect(of: idx)
            var got = [UInt8](repeating: 0, count: tw * th * 4)
            h.viewer.withCanvas { canvas in
                got.withUnsafeMutableBytes { dst in
                    _ = TileOps.extract(src: canvas, bytesPerRow: Self.width * 4, x: x, y: y, tw: tw, th: th, into: dst)
                }
            }
            return got == want
        }

        /// `box` (UI) goes as this tick's records, all of it, and no frame: the Viewer shows it
        /// exactly at once, no video over it (INV-3, INV-8), and the rest of the region still on
        /// video.
        func expectRecords(_ box: DirtyRect, variant: Int, _ comment: Comment) {
            let s = h.host.stats
            let n = tiles(box).count
            #expect(h.host.activeVideoRegionCount == 1, "setup: the region is live")
            #expect(n * charge <= budget, "setup: \(n) UI tiles fit 100 ms of the rate")
            paintUI(box, variant: variant)
            h.encodeFrame(dirtyRects: [box])
            #expect(h.host.stats.idleRegionLosslessTicks == s.idleRegionLosslessTicks + 1, comment)
            #expect(h.host.stats.idleRegionLosslessTiles == s.idleRegionLosslessTiles + n, "every tile a record")
            #expect(h.host.stats.idleRegionFramesSaved == s.idleRegionFramesSaved + 1)
            #expect(h.host.stats.videoFramesSent == s.videoFramesSent, "no frame from the idle encoder")
            h.run(untilUS: h.now + 30_000)
            for idx in tiles(box) {
                #expect(!h.viewer.tileShowsVideo(idx) && canvasTileIsExact(idx), "tile \(idx): the exact record")
            }
            let outside = (0..<grid.count).first { !tiles(box).contains($0) } ?? 0
            #expect(h.viewer.tileShowsVideo(outside), "the rest of the region still shows its video")
        }
    }

    /// A 512 × 384 click box (48 tiles; Wave 10B's cap was 32): records, no frame — 100 ms after a
    /// keystroke too (a small change is no motion).
    @Test func aClickBoxGoesAsRecords() {
        let rig = Rig(seed: 11_001)
        rig.expectRecords(DirtyRect(x: 1280, y: 896, width: 128, height: 64), variant: 9, "a keystroke")
        rig.h.run(untilUS: rig.h.now + 100_000)
        rig.expectRecords(DirtyRect(x: 320, y: 256, width: 512, height: 384), variant: 8, "48 tiles: records")
        rig.h.run(untilUS: rig.h.now + 4_000_000)
        #expect(rig.h.settle())
        #expect(rig.h.canvasMatchesFrame(), "exact once settled")
    }

    /// A dialog of ordinary UI, 960 × 640 (150 tiles): records, no frame; a keystroke 50 ms later
    /// too (only a second large change is motion), and a second dialog a second later.
    @Test func aDialogOfOrdinaryUIGoesAsRecords() {
        let rig = Rig(seed: 11_002)
        rig.expectRecords(DirtyRect(x: 192, y: 128, width: 960, height: 640), variant: 8, "150 tiles: records")
        rig.h.run(untilUS: rig.h.now + 50_000)
        rig.expectRecords(DirtyRect(x: 1280, y: 896, width: 128, height: 64), variant: 9, "a keystroke after it")
        rig.h.run(untilUS: rig.h.now + 1_000_000)
        rig.expectRecords(DirtyRect(x: 256, y: 192, width: 960, height: 640), variant: 9, "a second click later")
    }

    /// Sol: the 200 ms motion check starts from what the records carried, not a damage rect's box:
    /// a coarse rect over 150 tiles with two changed in it doesn't start it, so a real 150-tile dialog
    /// 50 ms later still goes as records.
    @Test func aCoarseRectWithFewChangesIsNoMotion() {
        let rig = Rig(seed: 11_009)
        let h = rig.h
        let s = h.host.stats
        let before = h.host.lastLargeIdleRouteUS
        rig.paintUI(DirtyRect(x: 192, y: 128, width: 128, height: 64), variant: 8) // two tiles change
        h.encodeFrame(dirtyRects: [DirtyRect(x: 192, y: 128, width: 960, height: 640)])
        #expect(h.host.stats.idleRegionLosslessTicks == s.idleRegionLosslessTicks + 1, "setup: routed")
        #expect(h.host.stats.idleRegionLosslessTiles == s.idleRegionLosslessTiles + 2, "two changed tiles as records")
        #expect(h.host.lastLargeIdleRouteUS == before, "no large change went: no motion window")
        h.run(untilUS: h.now + 50_000)
        rig.expectRecords(DirtyRect(x: 256, y: 192, width: 960, height: 640), variant: 9, "a dialog right after: records")
        #expect(h.host.lastLargeIdleRouteUS != before, "150 changed tiles did start it")
    }

    /// Off: the click box is a frame, as before the toggle.
    @Test func offTheClickBoxIsAFrame() {
        let rig = Rig(seed: 11_008, on: false)
        let h = rig.h
        let s = h.host.stats
        #expect(h.host.activeVideoRegionCount == 1, "setup: the region is live")
        let box = DirtyRect(x: 320, y: 256, width: 512, height: 384)
        rig.paintUI(box, variant: 8)
        h.encodeFrame(dirtyRects: [box])
        #expect(h.host.stats.videoFramesSent == s.videoFramesSent + 1)
        #expect(h.host.stats.tilesSent == s.tilesSent)
        #expect(h.host.stats.idleRegionLosslessTicks == 0 && h.host.stats.idleRegionOverBudget == 0
                && h.host.stats.idleRegionMotionOnVideo == 0)
    }

    /// The ceiling: 256 tiles (1024 × 1024) go as records; 257 (one tile more, in a second rect)
    /// are a frame, the budget notwithstanding.
    @Test func theCeilingIs256Tiles() {
        let rig = Rig(seed: 11_003)
        rig.expectRecords(DirtyRect(x: 0, y: 0, width: 1024, height: 1024), variant: 8, "256 tiles: records")

        let other = Rig(seed: 11_004)
        let h = other.h
        let s = h.host.stats
        let box = DirtyRect(x: 0, y: 0, width: 1024, height: 1024)
        let one = DirtyRect(x: 1088, y: 0, width: 64, height: 64)
        #expect(257 * other.estimate <= other.budget, "setup: within the budget")
        other.paintUI(box, variant: 8)
        other.paintUI(one, variant: 8)
        h.encodeFrame(dirtyRects: [box, one])
        #expect(h.host.stats.idleRegionLosslessTicks == s.idleRegionLosslessTicks, "257 tiles: a frame")
        #expect(h.host.stats.videoFramesSent == s.videoFramesSent + 1)
        #expect(h.host.stats.tilesSent == s.tilesSent, "no records")
    }

    /// Motion within the ceiling — an animation (noise), a scroll (a page of UI moving up 16 rows a
    /// capture) — over 150 tiles: its first capture went by records (the region was idle), the second and on
    /// are frames, and video shows there.
    @Test(arguments: [false, true])
    func motionStaysOnVideo(_ scroll: Bool) {
        let rig = Rig(seed: 11_005)
        let h = rig.h
        let s = h.host.stats
        let area = DirtyRect(x: 192, y: 128, width: 960, height: 640)
        for step in 0..<6 {
            if scroll { rig.paintUI(area, variant: 0, dy: 16 * (step + 1)) } else { rig.noise(area) }
            h.encodeFrame(dirtyRects: [area])
            h.run(untilUS: h.now + 16_000)
        }
        #expect(h.host.stats.idleRegionLosslessTicks == s.idleRegionLosslessTicks + 1, "the first capture only")
        #expect(h.host.stats.idleRegionMotionOnVideo == s.idleRegionMotionOnVideo + 1, "the second: motion")
        #expect(h.host.stats.videoFramesSent >= s.videoFramesSent + 5, "frames from the second on")
        h.run(untilUS: h.now + 30_000)
        for idx in rig.tiles(area) { #expect(h.viewer.tileShowsVideo(idx), "tile \(idx): video carries the motion") }
        h.run(untilUS: h.now + 4_000_000)
        #expect(h.settle())
        #expect(h.canvasMatchesFrame(), "exact once settled")
    }

    /// The tile path's records have been costly (noise: RAW-sized): a 150-tile change is over the
    /// budget and a frame; a keystroke still goes as records.
    @Test func aChangeOverTheBudgetStaysOnVideo() {
        let rig = Rig(seed: 11_006, costlyTiles: true)
        let h = rig.h
        let s = h.host.stats
        let box = DirtyRect(x: 192, y: 128, width: 960, height: 640)
        #expect(h.host.activeVideoRegionCount == 1, "setup: the region is live")
        #expect(150 * rig.estimate > rig.budget, "setup: 150 costly tiles are over 100 ms of the rate")
        rig.paintUI(box, variant: 8)
        h.encodeFrame(dirtyRects: [box])
        #expect(h.host.stats.idleRegionOverBudget == s.idleRegionOverBudget + 1, "over the budget")
        #expect(h.host.stats.idleRegionLosslessTicks == s.idleRegionLosslessTicks)
        #expect(h.host.stats.videoFramesSent == s.videoFramesSent + 1, "a frame")
        #expect(h.host.stats.tilesSent == s.tilesSent, "no records")

        h.run(untilUS: h.now + 300_000)
        rig.expectRecords(DirtyRect(x: 1280, y: 896, width: 128, height: 64), variant: 9, "a keystroke fits")
    }

    /// A thin link (a 0.5 Mbit/s cap: 6.25 KB in 100 ms): the 48-tile box is a frame however cheap
    /// its tiles, a keystroke still records.
    @Test func aThinLinkKeepsTheClickBoxOnVideo() {
        let rig = Rig(seed: 11_007)
        let h = rig.h
        h.host.rateLimit = .capped(bytesPerSecond: 62_500)
        let s = h.host.stats
        let box = DirtyRect(x: 320, y: 256, width: 512, height: 384)
        #expect(rig.budget == 6_250, "setup: 100 ms of the cap")
        #expect(48 * rig.estimate > rig.budget, "setup: 48 tiles, even at the 256-byte floor, are over it")
        rig.paintUI(box, variant: 8)
        h.encodeFrame(dirtyRects: [box])
        #expect(h.host.stats.idleRegionOverBudget == s.idleRegionOverBudget + 1, "over the thin link's budget")
        #expect(h.host.stats.idleRegionLosslessTicks == s.idleRegionLosslessTicks)
        #expect(h.host.stats.videoFramesSent == s.videoFramesSent + 1, "a frame")
        #expect(h.host.stats.tilesSent == s.tilesSent, "no records")

        h.run(untilUS: h.now + 300_000)
        rig.expectRecords(DirtyRect(x: 1280, y: 896, width: 128, height: 64), variant: 9, "a keystroke fits")
    }

    /// Wave 11.5 (Fable, Sol): on a constrained link (16 Mbit/s: 200 KB in 100 ms), right after
    /// typing, the governor's estimate is what text costs, and a noisy 150-tile popup would pass at
    /// it and burst its RAW records (~2.4 MB, 1.2 s of the link); at the thin-link floor (2 KB a
    /// tile: 300 KB) it's a frame. A keystroke, a click's four tiles and a 48-tile box (96 KB at
    /// the floor) still go as records, and a keystroke after the popup too.
    @Test func aThinLinkAfterTypingKeepsANoisyPopupOnVideo() {
        let rig = Rig(seed: 11_010)
        let h = rig.h
        h.host.rateLimit = .megabits(16)
        #expect(rig.budget == 200_000, "setup: 100 ms of 16 Mbit/s")
        rig.expectRecords(DirtyRect(x: 1280, y: 896, width: 128, height: 64), variant: 9, "a keystroke")
        h.run(untilUS: h.now + 50_000)
        rig.expectRecords(DirtyRect(x: 1152, y: 832, width: 128, height: 128), variant: 9, "a click's four tiles")
        h.run(untilUS: h.now + 100_000)
        rig.expectRecords(DirtyRect(x: 320, y: 256, width: 512, height: 384), variant: 8, "48 tiles at the floor fit")
        h.run(untilUS: h.now + 300_000) // (past the 200 ms motion check)

        let s = h.host.stats
        let popup = DirtyRect(x: 192, y: 128, width: 960, height: 640) // 150 tiles
        #expect(150 * rig.estimate <= rig.budget, "setup: at what the typing taught, 150 tiles would pass")
        #expect(150 * HostEngine.idleRegionThinLinkTileFloor > rig.budget, "setup: at the floor they don't")
        rig.noise(popup)
        h.encodeFrame(dirtyRects: [popup])
        #expect(h.host.stats.idleRegionOverBudget == s.idleRegionOverBudget + 1, "over the floor's budget")
        #expect(h.host.stats.idleRegionLosslessTicks == s.idleRegionLosslessTicks)
        #expect(h.host.stats.videoFramesSent == s.videoFramesSent + 1, "a frame")
        #expect(h.host.stats.tilesSent == s.tilesSent, "no records")

        h.run(untilUS: h.now + 300_000)
        rig.expectRecords(DirtyRect(x: 1280, y: 896, width: 128, height: 64), variant: 8, "a keystroke still fits")
    }

    /// The floor is a constrained link's only (under 20 Mbit/s): at 20 Mbit/s (250 KB in 100 ms) a
    /// 150-tile dialog of UI goes as records at the learned estimate, though the floor would put it
    /// over (300 KB); at 19 Mbit/s the floor holds, and the same dialog is a frame.
    @Test func theFloorIsAConstrainedLinksOnly() {
        let dialog = DirtyRect(x: 192, y: 128, width: 960, height: 640) // 150 tiles
        let fast = Rig(seed: 11_011)
        fast.h.host.rateLimit = .megabits(20)
        #expect(fast.budget == 250_000, "setup: 100 ms of 20 Mbit/s")
        #expect(150 * HostEngine.idleRegionThinLinkTileFloor > fast.budget, "setup: the floor would put it over")
        fast.expectRecords(dialog, variant: 8, "20 Mbit/s: the learned estimate stands")

        let thin = Rig(seed: 11_012)
        let h = thin.h
        h.host.rateLimit = .megabits(19)
        let s = h.host.stats
        #expect(150 * thin.estimate <= thin.budget, "setup: at the learned estimate it would fit")
        thin.paintUI(dialog, variant: 8)
        h.encodeFrame(dirtyRects: [dialog])
        #expect(h.host.stats.idleRegionOverBudget == s.idleRegionOverBudget + 1, "19 Mbit/s: over the floor's budget")
        #expect(h.host.stats.idleRegionLosslessTicks == s.idleRegionLosslessTicks)
        #expect(h.host.stats.videoFramesSent == s.videoFramesSent + 1, "a frame")
        #expect(h.host.stats.tilesSent == s.tilesSent, "no records")
    }

    /// Wave 11.5: `idleRegionLosslessBytes` (the `ab` group's `idle_ll_bytes`) is what the routed
    /// records took on the wire: the tick's batch, which carried only them, less its datagram
    /// headers.
    @Test func theRoutedBytesAreWhatWasSent() {
        let rig = Rig(seed: 11_013)
        let h = rig.h
        let s = h.host.stats
        let box = DirtyRect(x: 320, y: 256, width: 512, height: 384) // 48 tiles
        #expect(h.host.activeVideoRegionCount == 1, "setup: the region is live")
        rig.paintUI(box, variant: 8)
        h.encodeFrame(dirtyRects: [box])
        let n = h.host.stats
        #expect(n.idleRegionLosslessTiles == s.idleRegionLosslessTiles + 48, "setup: routed")
        #expect(n.tilesSent == s.tilesSent + 48 && n.expressBatches == s.expressBatches,
                "setup: one batch, the routed tiles only")
        let bytes = n.idleRegionLosslessBytes - s.idleRegionLosslessBytes
        let wire = (n.tileBytesOut - s.tileBytesOut) - (n.datagramsSent - s.datagramsSent) * DatagramHeader.byteSize
        #expect(bytes > 0 && bytes == wire, "the records' bytes as sent: \(bytes) vs \(wire)")
        #expect(bytes < 48 * 4_096, "UI, not RAW")
        let line = HostFeatureActivity.fields(now: n, before: s, motionScalePercent: 100, motionReliefActive: false)
        #expect(line.contains("idle_ll_tiles=48 idle_ll_bytes=\(bytes)"), "\(line)")

        // Off: nothing routed, nothing counted.
        let off = Rig(seed: 11_014, on: false)
        let o = off.h.host.stats
        off.paintUI(box, variant: 8)
        off.h.encodeFrame(dirtyRects: [box])
        #expect(off.h.host.stats.idleRegionLosslessBytes == o.idleRegionLosslessBytes)
    }
}
