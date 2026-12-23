import Foundation
import Testing
import GlassActWire
@testable import GlassActCore
import GlassActTransport
import GlassActTestSupport

/// Video formation on INV-4-dropped ticks (§4.6, `formOnSaturatedTick`): on a
/// jittery path both batch slots stay open for seconds (ACKs wait for radio
/// wakes), and motion there must still go to video — but only motion, by the
/// normal tick's churn rule, and never a third batch. Every test drives
/// explicit dirty rects (nil only where a full scan is the point).
@Suite struct SaturatedFormationTests {
    /// 512×512: 64 tiles. The box (64, 64, 384², tiles 1–6 × 1–6) is 36
    /// tiles — enough to form a region (≥ 32); tile 0 lies outside it.
    static let side = 512
    static let box = DirtyRect(x: 64, y: 64, width: 384, height: 384)
    static let tile0 = DirtyRect(x: 0, y: 0, width: 64, height: 64)
    static let fullFrame = DirtyRect(x: 0, y: 0, width: side, height: side)

    /// A host over a capture transport (ACKs by hand), past a cold start
    /// whose region dissolved and whose repaint is ACKed: settled, every
    /// tile observed, nothing open.
    final class Rig {
        let capture = CaptureTransport()
        let host: HostEngine
        var frame: TestFrame
        var now: UInt64 = 0
        var rng: SplitMix64

        init(side: Int = SaturatedFormationTests.side, seed: UInt64) {
            rng = SplitMix64(seed: seed)
            frame = TestFrame(width: side, height: side)
            host = HostEngine(width: side, height: side, transport: capture,
                              videoEncoderFactory: { MockVideoEncoder(codecID: $0) },
                              videoCodecPreference: [MockVideoEncoder.mockCodecID])
            host.start(nowUS: 0)
            // A slow handshake seeds a long SRTT, so batches held open by
            // withheld ACKs don't time out (3 × SRTT) while a test runs.
            now = 1_000_000
            host.handleControl(Data(ControlMessage.helloOK(
                ver: WireVersion.current,
                caps: WireCaps.bit(forVideoCodec: MockVideoEncoder.mockCodecID),
                geoMode: 0, geoWidth: 0, geoHeight: 0, geoScale: 0).encoded()), nowUS: now)
            now += 10_000
            frame.fillRandom(&rng)
            encode(nil) // cold start: the region carries the first picture
            // Dissolve it now: on this slow handshake (the governor starts at
            // 32 KB/s) its settle is costly, and a still region is held
            // instead (`settleStillRegion`).
            host.videoSuppressed = true
            host.videoSuppressed = false
            now += 100_000
            for _ in 0..<400 {
                encode(nil)
                ackAll()
                if host.openBatchCount == 0 && host.pendingRepaintTiles == 0
                    && host.stats.lastTickQualifiedTiles == 0 { break }
            }
        }

        func encode(_ rects: [DirtyRect]?, stepUS: UInt64 = 16_000) {
            frame.encode(host: host, dirtyRects: rects, nowUS: now)
            now += stepUS
        }

        func ackAll() {
            for ack in fullAcks(for: capture.sentDatagrams) { host.handleControl(ack, nowUS: now) }
            capture.sentDatagrams.removeAll()
        }

        /// Two small tile-0 batches, never ACKed: both slots open.
        func openTwoBatches() {
            for _ in 0..<2 {
                frame.fillRect(x: 0, y: 0, w: 64, h: 64, &rng)
                encode([SaturatedFormationTests.tile0], stepUS: 2_000)
            }
        }

        func moveBox() {
            let b = SaturatedFormationTests.box
            frame.fillRect(x: b.x, y: b.y, w: b.width, h: b.height, &rng)
        }
    }

    private func settled(_ rig: Rig) -> Bool {
        rig.host.activeVideoRegionCount == 0 && rig.host.openBatchCount == 0
            && rig.host.pendingRepaintTiles == 0 && rig.host.stats.videoRegionsDissolved == 1
    }

    /// Motion under two open batches forms the region on the saturated tick
    /// itself (before: never — no hashes, no evidence), and INV-4 holds: no
    /// datagram goes out while both slots are open.
    @Test func motionUnderTwoOpenBatchesFormsARegion() {
        let rig = Rig(seed: 7101)
        rig.host.twoTickVideoForm = false // (one burst forms the region here)
        #expect(settled(rig), "setup: the cold start's region dissolved and its repaint settled")
        rig.openTwoBatches()
        #expect(rig.host.openBatchCount == 2)
        let datagrams = rig.capture.sentDatagrams.count
        let dropped = rig.host.stats.batchesDropped
        let formed = rig.host.stats.videoRegionsFormed
        let videoMessages = rig.capture.sentVideo.count

        rig.moveBox()
        rig.encode([Self.box], stepUS: 2_000)
        #expect(rig.host.stats.batchesDropped == dropped + 1, "the tick is INV-4-dropped")
        #expect(rig.host.stats.videoRegionsFormed == formed + 1, "motion on 36 tiles forms the region")
        #expect(rig.host.activeVideoRegionCount == 1)
        #expect(rig.capture.sentVideo.count > videoMessages, "its START and sync frame go out")
        for _ in 0..<5 {
            rig.moveBox()
            rig.encode([Self.box], stepUS: 2_000)
        }
        #expect(rig.host.openBatchCount == 2)
        #expect(rig.capture.sentDatagrams.count == datagrams, "INV-4: no third batch")
        #expect(rig.host.stats.videoRegionsFormed == formed + 1)
    }

    /// A screen at rest doesn't form one, whatever the rects say: a
    /// full-frame rect or a full scan with nothing changed.
    @Test func staticScreenWithFullFrameRectsDoesNotForm() {
        let rig = Rig(seed: 7102)
        #expect(settled(rig))
        rig.openTwoBatches()
        let formed = rig.host.stats.videoRegionsFormed
        let dropped = rig.host.stats.batchesDropped
        for i in 0..<20 {
            rig.encode(i % 2 == 0 ? [Self.fullFrame] : nil, stepUS: 2_000)
        }
        #expect(rig.host.stats.batchesDropped == dropped + 20, "every tick is INV-4-dropped")
        #expect(rig.host.stats.videoRegionsFormed == formed)
    }

    /// Tiles waiting only for their repaint aren't motion: a dissolve with
    /// both slots open leaves every tile that changed under the video owed
    /// and different from its ACKed copy, and then the saturated ticks see
    /// full-frame rects over a static screen. The dissolve's own observation
    /// of the last region frame is what keeps those tiles from reading as
    /// churn (`dissolveRegion`).
    @Test func pendingRepaintUnderFullFrameRectsDoesNotForm() {
        let rig = Rig(seed: 7103)
        #expect(settled(rig))
        rig.openTwoBatches()
        rig.moveBox()
        rig.encode([Self.box], stepUS: 2_000) // forms on the saturated tick
        for _ in 0..<4 {
            rig.moveBox()
            rig.encode([Self.box], stepUS: 2_000)
        }
        #expect(rig.host.activeVideoRegionCount == 1, "setup: the region formed under saturation")
        let formed = rig.host.stats.videoRegionsFormed
        rig.host.videoChannelReset() // dissolve now: every region tile cold and owed
        #expect(rig.host.activeVideoRegionCount == 0)
        let owed = rig.host.pendingRepaintTiles
        #expect(owed > 0, "the dissolve owes a repaint")
        for i in 0..<20 {
            rig.encode(i % 2 == 0 ? [Self.fullFrame] : nil, stepUS: 2_000)
        }
        #expect(rig.host.openBatchCount == 2, "the window stays saturated")
        #expect(rig.host.stats.videoRegionsFormed == formed, "a static repaint must not re-form the region")
        #expect(rig.host.pendingRepaintTiles == owed, "a saturated tick never drains the repaint")
    }

    /// Anti-thrash: a dissolve followed at once by saturated motion waits out
    /// the re-form guard, then forms.
    @Test func dissolveThenSaturatedMotionWaitsOutTheGuard() {
        let rig = Rig(seed: 7104)
        rig.host.twoTickVideoForm = false // (one burst forms the region here)
        #expect(settled(rig))
        rig.openTwoBatches()
        rig.moveBox()
        rig.encode([Self.box], stepUS: 2_000)
        #expect(rig.host.activeVideoRegionCount == 1, "setup: the region formed under saturation")
        let formed = rig.host.stats.videoRegionsFormed
        rig.host.videoChannelReset()
        for _ in 1..<HostEngine.videoReformGuardTicks {
            rig.moveBox()
            rig.encode([Self.box], stepUS: 2_000)
            #expect(rig.host.stats.videoRegionsFormed == formed, "no re-form within the guard")
        }
        rig.moveBox()
        rig.encode([Self.box], stepUS: 2_000)
        #expect(rig.host.openBatchCount == 2)
        #expect(rig.host.stats.videoRegionsFormed == formed + 1, "motion past the guard re-forms")
    }

    /// Below the threshold stays on tiles: 9 tiles of motion a tick, even
    /// for many saturated ticks.
    @Test func smallMotionUnderSaturationDoesNotForm() {
        let rig = Rig(seed: 7105)
        #expect(settled(rig))
        rig.openTwoBatches()
        let formed = rig.host.stats.videoRegionsFormed
        let small = DirtyRect(x: 64, y: 64, width: 192, height: 192)
        for _ in 0..<20 {
            rig.frame.fillRect(x: small.x, y: small.y, w: small.width, h: small.height, &rig.rng)
            rig.encode([small], stepUS: 2_000)
        }
        #expect(rig.host.openBatchCount == 2)
        #expect(rig.host.stats.videoRegionsFormed == formed)
    }

    /// More rect tiles than a saturated tick hashes (289 > 256): the evenly
    /// sampled ones carry the evidence of full-screen motion.
    @Test func fullScreenMotionPastTheHashCapForms() {
        let side = 1088
        let rig = Rig(side: side, seed: 7106)
        rig.host.twoTickVideoForm = false // (one burst forms the region here)
        #expect(settled(rig))
        rig.openTwoBatches()
        let formed = rig.host.stats.videoRegionsFormed
        rig.frame.fillRandom(&rig.rng)
        rig.encode([DirtyRect(x: 0, y: 0, width: side, height: side)], stepUS: 2_000)
        #expect(rig.host.openBatchCount == 2)
        #expect(rig.host.stats.videoRegionsFormed == formed + 1)
    }

    /// End to end with explicit rects (StrandedTileTests' rule): a region
    /// formed on a saturated tick still ends byte-exact once the motion
    /// stops — nothing it took over is stranded — with captures reporting
    /// nothing at all after the motion.
    @Test func regionFormedUnderSaturationConvergesWithoutAFullScan() {
        var faults = FaultConfig()
        faults.latencyMinUS = 150_000 // one-way: batches stay open ~300 ms
        faults.latencyMaxUS = 180_000
        faults.seed = 7107
        var rng = SplitMix64(seed: 7107)
        let h = Harness(width: Self.side, height: Self.side, faults: faults, video: true)
        h.run(untilUS: 1_000_000) // the handshake's round trip is longer than the Harness waits
        h.frame.fillRandom(&rng)
        h.encodeFrame()
        #expect(h.settle(maxSimMS: 120_000), "cold start must settle")
        #expect(h.host.stats.videoColdStarts == 1)
        let formed = h.host.stats.videoRegionsFormed

        // Two small batches open both slots; the motion right behind them
        // lands on saturated ticks.
        for _ in 0..<2 {
            h.frame.fillRect(x: 0, y: 0, w: 64, h: 64, &rng)
            h.encodeFrame(dirtyRects: [Self.tile0])
            h.run(untilUS: h.now + 8_000)
        }
        #expect(h.host.openBatchCount == 2)
        let box = Self.box
        var formedOnDroppedTick = false
        for _ in 0..<30 {
            let dropped = h.host.stats.batchesDropped
            h.frame.fillRect(x: box.x, y: box.y, w: box.width, h: box.height, &rng)
            h.encodeFrame(dirtyRects: [box])
            if h.host.stats.videoRegionsFormed > formed {
                formedOnDroppedTick = h.host.stats.batchesDropped == dropped + 1
                break
            }
            h.run(untilUS: h.now + 16_000)
        }
        #expect(h.host.stats.videoRegionsFormed == formed + 1, "motion forms the region")
        #expect(formedOnDroppedTick, "…on an INV-4-dropped tick")
        for _ in 0..<40 {
            h.frame.fillRect(x: box.x, y: box.y, w: box.width, h: box.height, &rng)
            // The corner keeps changing under the region too.
            h.frame.fillRect(x: 0, y: 0, w: 64, h: 64, &rng)
            h.encodeFrame(dirtyRects: [box, Self.tile0])
            h.run(untilUS: h.now + 16_000)
        }
        // Motion stops; captures report nothing from here on.
        for _ in 0..<500 {
            h.encodeFrame(dirtyRects: [])
            h.run(untilUS: h.now + 16_000)
        }
        // (At this RTT settling is costly: the still region is held, its
        // tiles handed back by records — exact all the same, §4.6.)
        #expect(h.canvasMatchesFrame(), "byte-exact without a full scan")
    }
}
