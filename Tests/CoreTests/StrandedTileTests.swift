import Foundation
import Testing
import GlassActWire
import GlassActCore
import GlassActTransport
import GlassActTestSupport

/// Stranded tiles: states where the host believes the viewer is
/// wrong (or right) and nothing ever re-sends the tile. `Harness.settle()`
/// full-scans every tick, which re-volunteers every tile and so masks all
/// of these — each test here drives explicit dirty rects, the way live SCK
/// capture does, and only checks convergence after the capture goes quiet.
@Suite struct StrandedTileTests {
    /// Ticks with dirty rects confined to `busy` (content animating
    /// elsewhere), then quiet ticks that report no dirty rects at all.
    private func driveBusyThenQuiet(_ h: Harness, _ rng: inout SplitMix64,
                                    busy: DirtyRect, busyMS: Int, quietMS: Int) {
        var elapsed = 0
        while elapsed < busyMS {
            h.frame.fillRect(x: busy.x, y: busy.y, w: busy.width, h: busy.height, &rng)
            h.encodeFrame(dirtyRects: [busy])
            h.run(untilUS: h.now + 16_000)
            elapsed += 16
        }
        elapsed = 0
        while elapsed < quietMS {
            h.encodeFrame(dirtyRects: [])
            h.run(untilUS: h.now + 16_000)
            elapsed += 16
        }
    }

    /// DELTA_NACK repair must schedule the tile, not just forget its ACKed
    /// hash: dirty rects never report a tile whose pixels did not change,
    /// so a cold-but-unscheduled tile stays wrong on the viewer forever.
    @Test func deltaNackRepairResendsOnStaticScreen() {
        var rng = SplitMix64(seed: 2102)
        let h = Harness(width: 320, height: 240)
        h.frame.fillRandom(&rng)
        h.encodeFrame()
        #expect(h.settle())
        #expect(h.canvasMatchesFrame())

        // The viewer failed to apply tile 0 (e.g. a DELTA whose base it no
        // longer had) and NACKed it: its canvas there is garbage.
        let tile = 0
        _ = h.viewer.withCanvas { canvas in
            UnsafeMutableRawPointer(mutating: canvas.baseAddress!)
                .initializeMemory(as: UInt8.self, repeating: 0xA5, count: 64 * 4)
        }
        #expect(canvasTile(h.viewer, tile) != h.frame.tightTile(tile))
        let nack = ControlMessage.deltaNack(frameSeq: h.host.currentFrameSeq &- 1,
                                            tiles: [UInt16(tile)])
        h.host.handleControl(Data(nack.encoded()), nowUS: h.now)

        // Content animates far from tile 0, then the capture goes quiet.
        driveBusyThenQuiet(h, &rng, busy: DirtyRect(x: 256, y: 192, width: 48, height: 40),
                           busyMS: 500, quietMS: 500)
        #expect(canvasTile(h.viewer, tile) == h.frame.tightTile(tile),
                "NACKed tile must be re-sent without any dirty rect covering it")
    }

    /// A WARM tile (previously ACKed) that changed once and lost the
    /// governor's budget must still ship later, even while dirty rects keep
    /// reporting activity only elsewhere.
    @Test(.tags(.slow), .notInFastLane) func governorDeferredWarmTilesAreNotStranded() {
        var rng = SplitMix64(seed: 2103)
        let h = Harness(width: 2560, height: 2560) // full-frame change ≫ burst bucket
        h.encodeFrame() // flat frame: a cheap cold start, every tile warm after
        #expect(h.settle(maxSimMS: 120_000))
        h.run(untilUS: h.now + 7_000_000) // refill the bucket to its cap

        // One full-frame change, reported once: every tile is warm and
        // qualifies; ~26 MB of RAW-ish records against a 16 MB bucket, so
        // ~10 MB is deferred — which drains at the base rate in ~4 s.
        let deferredBefore = h.host.stats.governorDeferredTiles
        h.frame.fillRandom(&rng)
        h.encodeFrame(dirtyRects: [DirtyRect(x: 0, y: 0, width: 2560, height: 2560)])
        #expect(h.host.stats.governorDeferredTiles > deferredBefore,
                "the change must exceed the bucket for this test to mean anything")

        driveBusyThenQuiet(h, &rng, busy: DirtyRect(x: 0, y: 0, width: 32, height: 32),
                           busyMS: 8_000, quietMS: 1_000)
        #expect(h.canvasMatchesFrame(),
                "deferred warm tiles must re-volunteer without new dirty rects")
    }

    /// A region formed on INV-4-saturated ticks (both batch slots held open by
    /// a 150–180 ms path) and dissolved with both still open: the dissolve's
    /// repaint, and changes inside the old region and outside it meanwhile,
    /// converge from explicit dirty rects alone (Fable's review of Wave 1:
    /// a dissolve right after a saturated formation must strand nothing).
    @Test func aSaturatedFormationDissolvedUnderTwoOpenBatchesConverges() {
        var faults = FaultConfig()
        faults.latencyMinUS = 150_000
        faults.latencyMaxUS = 180_000
        faults.seed = 2111
        var rng = SplitMix64(seed: 2111)
        let side = 512
        let box = DirtyRect(x: 64, y: 64, width: 384, height: 384)
        let corner = DirtyRect(x: 0, y: 0, width: 64, height: 64)
        let h = Harness(width: side, height: side, faults: faults, video: true)
        h.run(untilUS: 1_000_000)
        h.frame.fillRandom(&rng)
        h.encodeFrame()
        #expect(h.settle(maxSimMS: 120_000), "setup: the cold start settles")
        let formed = h.host.stats.videoRegionsFormed
        for _ in 0..<2 { // two small batches open both slots
            h.frame.fillRect(x: 0, y: 0, w: 64, h: 64, &rng)
            h.encodeFrame(dirtyRects: [corner])
            h.run(untilUS: h.now + 8_000)
        }
        #expect(h.host.openBatchCount == 2)
        for _ in 0..<30 where h.host.stats.videoRegionsFormed == formed {
            h.frame.fillRect(x: box.x, y: box.y, w: box.width, h: box.height, &rng)
            h.encodeFrame(dirtyRects: [box])
            h.run(untilUS: h.now + 16_000)
        }
        #expect(h.host.stats.videoRegionsFormed == formed + 1, "the motion formed a region on a saturated tick")
        for _ in 0..<2 { // both slots open again, then the region goes
            h.frame.fillRect(x: 0, y: 0, w: 64, h: 64, &rng)
            h.encodeFrame(dirtyRects: [corner])
            h.run(untilUS: h.now + 4_000)
        }
        #expect(h.host.openBatchCount == 2)
        h.host.videoChannelReset() // a dissolve with both batches open
        #expect(h.host.activeVideoRegionCount == 0)
        // Small changes after it, inside the old region and outside: never
        // enough to re-form one.
        for k in 0..<10 {
            let inside = DirtyRect(x: 128 + (k % 4) * 64, y: 192, width: 64, height: 64)
            h.frame.fillRect(x: inside.x, y: inside.y, w: 64, h: 64, &rng)
            h.frame.fillRect(x: 0, y: 448, w: 64, h: 64, &rng)
            h.encodeFrame(dirtyRects: [inside, DirtyRect(x: 0, y: 448, width: 64, height: 64)])
            h.run(untilUS: h.now + 16_000)
        }
        // Still: a capture that reports nothing changed.
        for _ in 0..<300 {
            h.encodeFrame(dirtyRects: [])
            h.run(untilUS: h.now + 16_000)
        }
        #expect(h.host.activeVideoRegionCount == 0)
        #expect(h.canvasMatchesFrame(), "a tile stranded after the dissolve")
    }

    /// Scroll detection reads fresh damage only (`maybeEmitScroll`): a
    /// scroll whose frames were skipped — INV-4-dropped on a slow path
    /// (both batch slots open), or superseded before the engine saw them,
    /// their rects folded into the next capture's as the app does — still
    /// converges byte-exact, by ops and tiles, under explicit rects alone.
    @Test func aScrollAcrossSkippedFramesConvergesUnderRectsAlone() {
        var faults = FaultConfig()
        faults.latencyMinUS = 60_000
        faults.latencyMaxUS = 90_000
        faults.seed = 2121
        var rng = SplitMix64(seed: 2121)
        let side = 640
        let h = Harness(width: side, height: side, faults: faults)
        h.frame.fillRandom(&rng)
        h.encodeFrame()
        #expect(h.settle(maxSimMS: 120_000), "setup: the cold start settles")
        h.encodeFrame(dirtyRects: [])
        h.run(untilUS: h.now + 16_000)

        // A window's content scrolls up 24 px a frame (not tile-aligned),
        // new rows below; every third frame is superseded.
        let win = DirtyRect(x: 64, y: 64, width: 448, height: 512)
        let dropped = h.host.stats.batchesDropped
        for frame in 0..<36 {
            var next = h.frame.bytes
            let dy = 24
            for row in win.y..<(win.y + win.height - dy) {
                let dst = (row * side + win.x) * 4, src = ((row + dy) * side + win.x) * 4
                next.replaceSubrange(dst..<(dst + win.width * 4), with: h.frame.bytes[src..<(src + win.width * 4)])
            }
            h.frame.bytes = next
            h.frame.fillRect(x: win.x, y: win.y + win.height - dy, w: win.width, h: dy, &rng)
            if frame % 3 != 2 { h.encodeFrame(dirtyRects: [win]) } // (superseded: its rect is the next one's)
            h.run(untilUS: h.now + 16_000)
        }
        #expect(h.host.stats.batchesDropped > dropped, "the slow path must skip ticks for this test to mean anything")
        for _ in 0..<400 { // still: captures that report nothing changed
            h.encodeFrame(dirtyRects: [])
            h.run(untilUS: h.now + 16_000)
        }
        #expect(h.canvasMatchesFrame(), "a scrolled tile stranded")
    }

    /// A live region looks at a capture only where its dirty rects say. One
    /// that came while the viewer was paused never reached it: the first
    /// capture after looks at all of it, whatever its rects.
    @Test func aRegionTileChangedWhilePausedIsNotStranded() {
        var rng = SplitMix64(seed: 2131)
        let box = DirtyRect(x: 64, y: 64, width: 384, height: 384)
        let corner = DirtyRect(x: 0, y: 448, width: 64, height: 64)
        let h = Harness(width: 512, height: 512, video: true)
        h.frame.fillRandom(&rng)
        h.encodeFrame()
        #expect(h.settle(maxSimMS: 120_000), "setup: the cold start settles")
        func moveBox(_ ticks: Int) {
            for _ in 0..<ticks {
                h.frame.fillRect(x: box.x, y: box.y, w: box.width, h: box.height, &rng)
                h.encodeFrame(dirtyRects: [box])
                h.run(untilUS: h.now + 16_000)
            }
        }
        moveBox(20)
        #expect(h.host.activeVideoRegionCount == 1, "setup: the motion formed a region")
        h.viewer.setContentPaused(true)
        h.run(untilUS: h.now + 100_000)
        #expect(h.host.contentPaused)
        h.frame.fillRect(x: corner.x, y: corner.y, w: corner.width, h: corner.height, &rng)
        h.encodeFrame(dirtyRects: [corner])
        h.viewer.setContentPaused(false)
        h.run(untilUS: h.now + 100_000)
        #expect(h.host.activeVideoRegionCount == 1 && !h.host.contentPaused)
        moveBox(5)
        for _ in 0..<300 { // still: captures that report nothing changed
            h.encodeFrame(dirtyRects: [])
            h.run(untilUS: h.now + 16_000)
        }
        #expect(h.host.activeVideoRegionCount == 0)
        #expect(h.canvasMatchesFrame(), "the paused capture's tile stranded")
    }

    /// A drain takes the hashes an earlier one got of the same retained frame;
    /// a capture in between is a new frame, and the drain is what finds a
    /// change its dirty rects left out.
    @Test func aDrainAfterACaptureHashesTheNewFrame() {
        var rng = SplitMix64(seed: 2132)
        let h = Harness(width: 512, height: 512)
        func drain() {
            h.frame.encode(host: h.host, nowUS: h.now, retainedFrameDrain: true)
            h.run(untilUS: h.now + 33_000)
        }
        h.frame.fillRandom(&rng)
        h.encodeFrame()
        #expect(h.settle(maxSimMS: 120_000), "setup: the cold start settles")
        drain()
        h.frame.fillRect(x: 128, y: 128, w: 64, h: 64, &rng)
        h.encodeFrame(dirtyRects: [])
        h.run(untilUS: h.now + 16_000)
        #expect(!h.canvasMatchesFrame(), "setup: no rect told of the change")
        drain()
        #expect(h.canvasMatchesFrame())
    }
}
