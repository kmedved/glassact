import Foundation
import Testing
import GlassActWire
import GlassActCodec
@testable import GlassActCore
import GlassActTransport
import GlassActTestSupport

/// A live region whose motion stops (§4.6, `settleStillRegion`): on a link
/// where settling is costly its still tiles go back to exact by paced handoff
/// records from 1 s of stillness, and the region dissolves at its quiet limit
/// — or, with the hold on (`settleHold`, off by default; the tests that name
/// a hold turn it on), is held, so its eventual dissolve costs nothing; on a
/// cheap link it dissolves as before. Every test drives explicit dirty rects;
/// the still screen sends no captures, only the app's drain ticks — here with
/// no rects at all, stricter than the app's full scan (only owed tiles are
/// candidates; see StrandedTileTests).
@Suite struct StillRegionSettleTests {
    /// 512×512: 64 tiles; the box (tiles 1–6 × 1–6) is 36 of them.
    static let side = 512
    static let box = DirtyRect(x: 64, y: 64, width: 384, height: 384)
    static let tile0 = DirtyRect(x: 0, y: 0, width: 64, height: 64)

    /// A still screen as the Host app drives it: `tick` every millisecond
    /// (`Harness.run`) and, at ~30 Hz while the engine has work, a drain
    /// tick on the last frame.
    private func driveStill(_ h: Harness, ms: Int) {
        var sinceDrain = 33
        for _ in 0..<ms {
            h.run(untilUS: h.now + 1_000)
            sinceDrain += 1
            if sinceDrain >= 33, h.host.pendingRepaintTiles > 0 || h.host.openBatchCount > 0
                || h.host.stats.lastTickQualifiedTiles > 0 {
                h.encodeFrame(dirtyRects: [])
                sinceDrain = 0
            }
        }
    }

    /// A session whose cold start's region is still live, the box churning.
    private func moving(_ h: Harness, _ rng: inout SplitMix64, ticks: Int = 20) {
        let b = Self.box
        for _ in 0..<ticks {
            h.frame.fillRect(x: b.x, y: b.y, w: b.width, h: b.height, &rng)
            h.encodeFrame(dirtyRects: [b])
            h.run(untilUS: h.now + 20_000)
        }
    }

    /// A thin link (250 KB/s for tiles): the still tiles' repaint and a
    /// keyframe each take seconds. From 1 s of stillness the tiles go back by
    /// records, the region outlives both of today's quiet limits (2.1 s,
    /// 6.3 s) — held — and is exact meanwhile; a small change then ends the
    /// hold and the dissolve costs nothing.
    @Test func costlyStillRegionGoesExactByRecordsWhileHeld() {
        var rng = SplitMix64(seed: 7201)
        let h = Harness(width: Self.side, height: Self.side, video: true)
        h.host.rateLimit = .capped(bytesPerSecond: 250_000)
        h.host.settleHold = true
        h.frame.fillRandom(&rng)
        h.encodeFrame() // cold start: the region carries the first picture
        h.run(untilUS: h.now + 100_000)
        moving(h, &rng)
        #expect(h.host.activeVideoRegionCount == 1, "setup: the region is live")
        let formed = h.host.stats.videoRegionsFormed
        let dissolved = h.host.stats.videoRegionsDissolved

        driveStill(h, ms: 1_300)
        #expect(h.host.stats.overlayHandoffRecords > 0 || h.host.pendingRepaintTiles > 0
                || h.host.openBatchCount > 0, "records start at ~1 s of stillness")
        driveStill(h, ms: 8_000)
        #expect(h.host.activeVideoRegionCount == 1, "held past today's quiet limits")
        #expect(h.host.stats.videoRegionsDissolved == dissolved)
        #expect(h.host.stats.overlayHandoffRecords > 0)
        #expect(h.canvasMatchesFrame(), "exact while held: every tile handed back")

        // INV-10 under a held, exact region: nothing more goes out.
        let bytes = h.host.stats.bytesOut
        driveStill(h, ms: 2_000)
        #expect(h.host.stats.bytesOut == bytes, "a held exact region sends nothing")

        // A change too small to keep a region (a keystroke) ends the hold: the
        // region dissolves at once, revealing what is already exact.
        let tiles = h.host.stats.tilesSent
        h.frame.fillRect(x: 0, y: 0, w: 64, h: 64, &rng)
        h.encodeFrame(dirtyRects: [Self.tile0])
        driveStill(h, ms: 1_000)
        #expect(h.host.activeVideoRegionCount == 0, "the keystroke ends the hold")
        #expect(h.host.stats.tilesSent - tiles <= 1, "the dissolve repaints only the keystroke's tile")
        #expect(h.host.stats.videoRegionsFormed == formed)
        #expect(h.canvasMatchesFrame())
    }

    /// The default (`settleHold` off): the same costly still period's records
    /// go from 1 s, there's no re-sharpen, and the region dissolves at its
    /// quiet limit (2.1 s) as before, its repaint finishing what the records
    /// started — exact.
    @Test func costlyStillRegionGoesBackByRecordsThenDissolves() {
        var rng = SplitMix64(seed: 7212)
        let h = Harness(width: Self.side, height: Self.side, video: true)
        h.host.rateLimit = .capped(bytesPerSecond: 250_000)
        #expect(!h.host.settleHold, "off by default")
        h.frame.fillRandom(&rng)
        h.encodeFrame()
        h.run(untilUS: h.now + 100_000)
        moving(h, &rng)
        #expect(h.host.activeVideoRegionCount == 1, "setup: the region is live")
        let dissolved = h.host.stats.videoRegionsDissolved
        let refreshes = h.host.stats.videoRefreshes
        driveStill(h, ms: 1_300)
        #expect(h.host.stats.videoSettlesCostly >= 1, "setup: a costly still period")
        #expect(h.host.stats.overlayHandoffRecords > 0 || h.host.pendingRepaintTiles > 0
                || h.host.openBatchCount > 0, "records start at ~1 s of stillness")
        #expect(h.host.activeVideoRegionCount == 1, "not yet: the quiet limit is 2.1 s")
        driveStill(h, ms: 1_500)
        #expect(h.host.stats.videoRegionsDissolved == dissolved + 1, "not held: dissolves at its quiet limit")
        #expect(h.host.stats.videoRefreshes == refreshes, "no re-sharpen for a region counting down")
        driveStill(h, ms: 6_000)
        #expect(h.canvasMatchesFrame())
    }

    /// The anti-thrash: motion again inside the hold continues the same
    /// region (no re-formation, no keyframe), and its next still period goes
    /// exact the same way.
    @Test func motionAfterAHeldStillContinuesTheRegion() {
        var rng = SplitMix64(seed: 7202)
        let h = Harness(width: Self.side, height: Self.side, video: true)
        h.host.rateLimit = .capped(bytesPerSecond: 250_000)
        h.host.settleHold = true
        h.frame.fillRandom(&rng)
        h.encodeFrame()
        h.run(untilUS: h.now + 100_000)
        moving(h, &rng)
        let formed = h.host.stats.videoRegionsFormed
        driveStill(h, ms: 9_000)
        #expect(h.canvasMatchesFrame())
        moving(h, &rng)
        #expect(h.host.stats.videoRegionsFormed == formed, "the held region carries the motion")
        driveStill(h, ms: 9_000)
        #expect(h.host.activeVideoRegionCount == 1)
        #expect(h.canvasMatchesFrame(), "the second still period goes exact too")
    }

    /// Scroll, read, scroll under one held region: each still period's tiles
    /// go back at 1 s again. A record that kept its tile exact for seconds
    /// isn't counted as thrown away (no per-tile backoff, which would push
    /// each later still period's records out 2 s, 4 s, 8 s…).
    @Test func readingPausesDoNotBackOffTheHandoff() {
        var rng = SplitMix64(seed: 7208)
        let h = Harness(width: Self.side, height: Self.side, video: true)
        h.host.rateLimit = .capped(bytesPerSecond: 300_000)
        h.host.settleHold = true
        h.frame.fillRandom(&rng)
        h.encodeFrame()
        h.run(untilUS: h.now + 100_000)
        moving(h, &rng)
        driveStill(h, ms: 9_000) // the cold start's tiles land
        let formed = h.host.stats.videoRegionsFormed
        for round in 0..<3 { // the box's 36 RAW tiles take ~2 s at 300 KB/s
            moving(h, &rng)
            driveStill(h, ms: 3_600)
            #expect(h.canvasMatchesFrame(), "round \(round): exact 3.6 s after the motion")
            driveStill(h, ms: 3_400)
        }
        #expect(h.host.stats.videoRegionsFormed == formed, "one held region throughout")
    }

    /// A fast link without fast focus settle: settling is cheap, so nothing changes — no records
    /// while the motion has just stopped, and the region dissolves at its quiet limit (2.1 s), its
    /// repaint making the screen exact.
    @Test func cheapStillRegionDissolvesAsBefore() {
        var rng = SplitMix64(seed: 7203)
        let h = Harness(width: Self.side, height: Self.side, video: true, fastLink: true)
        h.host.fastFocusSettle = false
        h.frame.fillRandom(&rng)
        h.encodeFrame()
        h.run(untilUS: h.now + 100_000)
        moving(h, &rng)
        let dissolved = h.host.stats.videoRegionsDissolved
        driveStill(h, ms: 1_800)
        #expect(h.host.stats.overlayHandoffRecords == 0, "no records on a cheap link")
        #expect(h.host.activeVideoRegionCount == 1, "not yet: the quiet limit is 2.1 s")
        driveStill(h, ms: 2_000)
        #expect(h.host.stats.videoRegionsDissolved == dissolved + 1, "dissolves at its quiet limit")
        #expect(h.canvasMatchesFrame())
    }

    /// Typing returns to tiles at the first keystroke once every tile of the
    /// region is back on its exact copy: the dissolve costs only that
    /// keystroke's tile, which goes lossless instead of as a video frame.
    @Test func exactRegionEndsAtTheFirstKeystroke() {
        var rng = SplitMix64(seed: 7207)
        let h = Harness(width: Self.side, height: Self.side, video: true, fastLink: true)
        h.frame.fillRandom(&rng)
        h.encodeFrame()
        h.run(untilUS: h.now + 100_000)
        driveStill(h, ms: 3_000) // the cold start's region dissolves; its repaint lands
        #expect(h.host.activeVideoRegionCount == 0, "setup")
        // A full-screen change: its tiles go in the forming tick, and once
        // ACKed they hand the region's tiles back (records win the tie).
        h.frame.fillRandom(&rng)
        h.encodeFrame(dirtyRects: [DirtyRect(x: 0, y: 0, width: Self.side, height: Self.side)])
        #expect(h.host.activeVideoRegionCount == 1, "setup: the change forms a region")
        driveStill(h, ms: 1_200)
        #expect(h.host.activeVideoRegionCount == 1)
        #expect(h.viewer.overlayVisibleTileCount == 0, "setup: every tile exact")
        let frames = h.host.stats.videoFramesSent
        h.frame.fillRect(x: 0, y: 0, w: 64, h: 64, &rng)
        h.encodeFrame(dirtyRects: [Self.tile0])
        #expect(h.host.activeVideoRegionCount == 0, "the keystroke ends the region")
        #expect(h.host.stats.videoFramesSent == frames, "…and goes lossless, not as video")
        driveStill(h, ms: 500)
        #expect(h.canvasMatchesFrame())
    }

    /// The judgement (`settleCost`): costly when the still tiles' repaint at
    /// the tile path's rate, or a re-formation's keyframe at the video
    /// stream's, takes ≥ 0.5 s; a re-sharpen only when the records take
    /// ≥ 1 s and longer than a keyframe, on measured tile sizes.
    @Test func settleJudgementKeysOnMeasuredCost() {
        func judge(_ pending: Int, tileBytes: Int, keyframe: Int, tileRate: Int, videoRate: Int,
                   measured: Bool = true) -> (Bool, Bool) {
            let c = HostEngine.settleCost(pendingTiles: pending, tileBytes: tileBytes, keyframeBytes: keyframe,
                                          tileRate: tileRate, videoRate: videoRate, tilesMeasured: measured)
            return (c.costly, c.resharpen)
        }
        // A LAN: 500 text tiles at 8.4 MB/s in 0.24 s; a 1.5 MB keyframe at
        // 100 Mbit/s in 0.12 s, or at an unknown rate (not counted).
        #expect(judge(500, tileBytes: 4_000, keyframe: 1_500_000, tileRate: 8_400_000, videoRate: 12_500_000) == (false, false))
        #expect(judge(500, tileBytes: 4_000, keyframe: 1_500_000, tileRate: 8_400_000, videoRate: 0) == (false, false))
        // A LAN whose governor is still in slow start (2 MB/s): a 2.25 MB
        // keyframe rides the video stream, at the link's rate — not costly.
        #expect(judge(200, tileBytes: 4_000, keyframe: 2_250_000, tileRate: 2_000_000, videoRate: 12_500_000) == (false, false))
        // A hotspot, compressible text: records 0.4 s, but a re-formation's
        // keyframe ~1 s at 15 Mbit/s — costly; the records beat a keyframe.
        #expect(judge(2_000, tileBytes: 400, keyframe: 2_000_000, tileRate: 2_000_000, videoRate: 1_875_000) == (true, false))
        // A hotspot, real text: records 4 s, a keyframe 0.5 s — re-sharpen first…
        #expect(judge(2_000, tileBytes: 4_000, keyframe: 1_000_000, tileRate: 2_000_000, videoRate: 1_875_000) == (true, true))
        // A video rate not known yet: no re-formation cost (not costly on that
        // alone), and the re-sharpen weighs the keyframe at the tile rate.
        #expect(judge(2_000, tileBytes: 400, keyframe: 2_000_000, tileRate: 2_000_000, videoRate: 0) == (false, false))
        #expect(judge(2_000, tileBytes: 4_000, keyframe: 1_000_000, tileRate: 2_000_000, videoRate: 0) == (true, true))
        #expect(judge(2_000, tileBytes: 4_000, keyframe: 9_000_000, tileRate: 2_000_000, videoRate: 0) == (true, false))
        // …but not on a tile size the session hasn't measured.
        #expect(judge(2_000, tileBytes: 4_000, keyframe: 1_000_000, tileRate: 2_000_000, videoRate: 1_875_000,
                      measured: false) == (true, false))
        // A small change on the hotspot: cheap.
        #expect(judge(100, tileBytes: 4_000, keyframe: 200_000, tileRate: 2_000_000, videoRate: 1_875_000) == (false, false))
    }

    /// Where the records take longer than a keyframe, one re-sharpening
    /// keyframe goes at ~1 s of stillness — once per still period, although
    /// the region is held and nothing keeps it alive.
    @Test func costlyStillPeriodGetsOneResharpen() {
        var rng = SplitMix64(seed: 7204)
        let h = Harness(width: Self.side, height: Self.side, video: true)
        h.host.rateLimit = .capped(bytesPerSecond: 100_000)
        h.host.settleHold = true
        h.frame.fillRandom(&rng)
        h.encodeFrame()
        h.run(untilUS: h.now + 100_000)
        moving(h, &rng)
        // The session's keyframes as a real codec's: small beside 64 RAW
        // tiles at 100 KB/s; and its tile records measured (`judgeSettle`
        // reads both means, and re-sharpens only on a measured tile size).
        h.host.stats.videoSyncBytesSent = 20_000 * h.host.stats.videoRegionsFormed
        h.host.stats.tilesSent = 64
        h.host.stats.tileBytesOut = 64 * 16_400
        let refreshes = h.host.stats.videoRefreshes
        driveStill(h, ms: 900)
        #expect(h.host.stats.videoRefreshes == refreshes, "not before 1 s of stillness")
        driveStill(h, ms: 600)
        #expect(h.host.stats.videoRefreshes == refreshes + 1, "one re-sharpen at ~1 s")
        driveStill(h, ms: 6_000)
        #expect(h.host.stats.videoRefreshes == refreshes + 1, "only one")
        #expect(h.host.activeVideoRegionCount == 1)
    }

    /// Mock video whose every frame after a region's first fails to encode
    /// (an empty delivery): those frames' claims go back to pending, the
    /// stand-in for frames held behind the send gate when the motion stops.
    final class FirstFrameOnlyEncoder: VideoRegionEncoder {
        let inner = MockVideoEncoder(codecID: MockVideoEncoder.mockCodecID)
        var onFrame: (([UInt8], Bool, [UInt8]?) -> Void)?
        var frames = 0
        var codecID: UInt8 { inner.codecID }
        func start(width: Int, height: Int,
                   onFrame: @escaping ([UInt8], Bool, [UInt8]?) -> Void) -> Bool {
            self.onFrame = onFrame
            return inner.start(width: width, height: height, onFrame: onFrame)
        }
        func encode(bgra: UnsafeRawBufferPointer, forceSync: Bool, timeUS: UInt64) {
            frames += 1
            if frames == 1 { inner.encode(bgra: bgra, forceSync: forceSync, timeUS: timeUS) } else { onFrame?([], false, nil) }
        }
        func stop() { inner.stop() }
    }

    /// Tiles that went back to exact and then changed while no frame reached
    /// the viewer show their (now stale) canvas copies with their claims
    /// still pending: once the motion stops they are handed off by records
    /// too, not left stale under the held region.
    @Test func changesNoFrameCarriedAreHandedOffToo() {
        var rng = SplitMix64(seed: 7206)
        let h = Harness(width: Self.side, height: Self.side, video: true,
                        encoderFactory: { _ in FirstFrameOnlyEncoder() })
        h.host.rateLimit = .capped(bytesPerSecond: 250_000)
        h.host.settleHold = true
        h.frame.fillRandom(&rng)
        h.encodeFrame() // cold start: the one frame that encodes claims every tile
        h.run(untilUS: h.now + 100_000)
        driveStill(h, ms: 9_000)
        #expect(h.host.activeVideoRegionCount == 1)
        #expect(h.canvasMatchesFrame(), "setup: every tile back on its exact copy")
        moving(h, &rng, ticks: 8) // these frames fail: the box's claims stay pending
        #expect(h.host.activeVideoRegionCount == 1)
        #expect(!h.canvasMatchesFrame(), "setup: the box is stale on the viewer")
        driveStill(h, ms: 9_000)
        #expect(h.host.activeVideoRegionCount == 1, "held")
        #expect(h.canvasMatchesFrame(), "the stale box is handed off by records")
    }

    /// A transport whose RTT view stands 180 ms over its minimum — a
    /// power-save path's smoothed reading on a still screen, with nothing
    /// queued — and captures what's sent (ACKs by hand).
    final class StuckRTTTransport: GlassActTransport {
        var maxDatagramSize: Int = 1452
        var videoBacklogBytes: Int { 0 }
        var sentDatagrams: [Data] = []
        var transportRTT: (smoothedUS: UInt64, minUS: UInt64)? { (200_000, 20_000) }
        func sendControl(_ data: Data) {}
        func sendDatagram(_ data: Data) { sentDatagrams.append(data) }
        func sendVideo(_ data: Data) {}
    }

    /// A host driven as the app drives it, over `transport` with ACKs by hand:
    /// a slow handshake (a long SRTT: withheld ACKs don't time out), a thin
    /// tile path (250 KB/s, so settling is costly), the cold start's region
    /// churned in the box, then a still screen — `tick` every 10 ms, a drain
    /// tick (no rects) only while tile work waits, every send ACKed at once
    /// unless `ack` is false. Returns the host after `stillMS` of stillness.
    private func stillRegion(_ transport: any GlassActTransport, sentDatagrams: @escaping () -> [Data],
                             clearSent: @escaping () -> Void, seed: UInt64, ack: Bool, stillMS: Int,
                             hold: Bool = true, onStill: ((HostEngine, Int) -> Void)? = nil) -> HostEngine {
        var rng = SplitMix64(seed: seed)
        let host = HostEngine(width: Self.side, height: Self.side, transport: transport,
                              videoEncoderFactory: { MockVideoEncoder(codecID: $0) },
                              videoCodecPreference: [MockVideoEncoder.mockCodecID])
        host.rateLimit = .capped(bytesPerSecond: 250_000)
        host.settleHold = hold
        host.start(nowUS: 0)
        var now: UInt64 = 1_000_000
        host.handleControl(Data(ControlMessage.helloOK(
            ver: WireVersion.current, caps: WireCaps.bit(forVideoCodec: MockVideoEncoder.mockCodecID),
            geoMode: 0, geoWidth: 0, geoHeight: 0, geoScale: 0).encoded()), nowUS: now)
        var frame = TestFrame(width: Self.side, height: Self.side)
        now += 10_000
        frame.fillRandom(&rng)
        frame.encode(host: host, dirtyRects: nil, nowUS: now) // cold start: the region
        for _ in 0..<10 {
            now += 20_000
            frame.fillRect(x: Self.box.x, y: Self.box.y, w: Self.box.width, h: Self.box.height, &rng)
            frame.encode(host: host, dirtyRects: [Self.box], nowUS: now)
        }
        for step in 0..<(stillMS / 10) {
            now += 10_000
            host.tick(nowUS: now)
            if host.pendingRepaintTiles > 0 || host.openBatchCount > 0 || host.stats.lastTickQualifiedTiles > 0 {
                frame.encode(host: host, dirtyRects: [], nowUS: now)
            }
            if ack {
                for a in fullAcks(for: sentDatagrams()) { host.handleControl(a, nowUS: now) }
                clearSent()
            }
            onStill?(host, (step + 1) * 10)
        }
        return host
    }

    /// The record gate reads the path now, by filters a stale reading can't
    /// fool: with an RTT view stuck 180 ms over its minimum and no capture
    /// coming, the still region's records still go — nothing of ours is
    /// queued — from 1 s, and it is exact once they land (64 RAW cold-start
    /// tiles at 250 KB/s: ~4.2 s), long before the hold ends. (The old gate read video's
    /// queue as of the last capture, held every record back, owed no tile
    /// work, so no drain tick ever moved it: non-exact for the whole hold.)
    @Test func aStaleRTTViewDoesNotHoldTheRecordsBack() {
        let t = StuckRTTTransport()
        let host = stillRegion(t, sentDatagrams: { t.sentDatagrams }, clearSent: { t.sentDatagrams.removeAll() },
                               seed: 7209, ack: true, stillMS: 7_000)
        #expect(host.stats.videoSettlesCostly >= 1, "setup: a costly still period")
        #expect(host.activeVideoRegionCount == 1, "held")
        #expect(host.regionExact(besidesChangesAt: .max), "exact within 7 s")
    }

    /// With the hold off (the default) the gate is the same: under the stuck
    /// RTT view the still region's records go from 1 s, none held back, and
    /// land while the region is live (before its dissolve's repaint).
    @Test func withTheHoldOffTheRecordsStillGo() {
        let t = StuckRTTTransport()
        var recordsWhileLive = 0
        var blockedWhileLive = 0
        let host = stillRegion(t, sentDatagrams: { t.sentDatagrams }, clearSent: { t.sentDatagrams.removeAll() },
                               seed: 7213, ack: true, stillMS: 3_000, hold: false) { host, _ in
            guard host.activeVideoRegionCount == 1 else { return }
            recordsWhileLive = host.stats.overlayHandoffRecords
            blockedWhileLive = max(blockedWhileLive, host.regionSettle.blocked)
        }
        #expect(host.stats.videoSettlesCostly >= 1, "setup: a costly still period")
        #expect(host.activeVideoRegionCount == 0, "not held: dissolved at its quiet limit")
        #expect(blockedWhileLive == 0, "none held back by the gate")
        #expect(recordsWhileLive > 0, "records landed while the region was live")
    }

    /// A hold whose records never land (nothing ever ACKed): it stops
    /// converging, and is released within the quiet limit it replaced — the
    /// region then dissolves as it would have without it, not 30 s later.
    @Test func aHoldWhoseRecordsNeverLandIsReleased() {
        let t = CaptureTransport()
        var heldAt2s = false
        let host = stillRegion(t, sentDatagrams: { t.sentDatagrams }, clearSent: { t.sentDatagrams.removeAll() },
                               seed: 7210, ack: false, stillMS: 5_000) { host, ms in
            if ms == 2_000 { heldAt2s = host.activeVideoRegionCount == 1 }
        }
        #expect(host.stats.videoSettlesCostly >= 1, "setup: a costly still period")
        #expect(heldAt2s, "held while its records might still land")
        #expect(host.activeVideoRegionCount == 0, "released and dissolved within ~1 s + 2.1 s of no progress")
    }

    /// Tiles re-claimed again and again soon after their records landed (so
    /// their backoff doubles, to 16 s) and then left still go exact within
    /// the quiet limit the hold replaced (here a quick re-form's 6.3 s: when
    /// the dissolve would have repainted them) — not after their backoff,
    /// nor the hold's 30 s.
    @Test func reclaimedTilesGoExactWithinTheBound() {
        var rng = SplitMix64(seed: 7211)
        let h = Harness(width: Self.side, height: Self.side, video: true)
        h.host.rateLimit = .capped(bytesPerSecond: 1_200_000)
        h.host.settleHold = true
        h.frame.fillRandom(&rng)
        h.encodeFrame()
        h.run(untilUS: h.now + 100_000)
        driveStill(h, ms: 3_500)
        let full = DirtyRect(x: 0, y: 0, width: Self.side, height: Self.side)
        // Records at 1 s, then at the backoff (≤ the bound), landed ~0.9 s
        // later, re-claimed within 3 s of landing: 2, 4, 8, 16 s.
        for ms in [3_500, 4_500, 6_000, 8_000] {
            h.frame.fillRandom(&rng)
            h.encodeFrame(dirtyRects: [full])
            driveStill(h, ms: ms)
        }
        h.frame.fillRandom(&rng)
        h.encodeFrame(dirtyRects: [full])
        #expect(h.host.handoffBackoffUS.max() ?? 0 >= 16_000_000, "setup: the backoff has grown to its max")
        #expect(h.host.regionSettle.heldFromLimit != 0, "setup: held")
        let boundMS = Int(h.host.quietWallUS(limit: h.host.regionSettle.heldFromLimit) / 1000)
        driveStill(h, ms: boundMS + 1_500)
        #expect(h.canvasMatchesFrame(), "exact within the bound and the records' ~0.9 s")
        #expect(h.host.activeVideoRegionCount == 1, "by its records, the hold kept: not the liveness release")
    }

    /// A dissolve while handoff records are in flight doesn't send them again:
    /// each is newer than every frame that claimed its tile, so it hands the
    /// tile back when it lands.
    @Test func dissolveKeepsHandoffRecordsInFlight() {
        var rng = SplitMix64(seed: 7205)
        let capture = CaptureTransport()
        let side = Self.side
        let host = HostEngine(width: side, height: side, transport: capture,
                              videoEncoderFactory: { MockVideoEncoder(codecID: $0) },
                              videoCodecPreference: [MockVideoEncoder.mockCodecID])
        host.rateLimit = .capped(bytesPerSecond: 250_000)
        host.start(nowUS: 0)
        // A slow handshake: a long SRTT, so withheld ACKs don't time out.
        var now: UInt64 = 1_000_000
        host.handleControl(Data(ControlMessage.helloOK(
            ver: WireVersion.current, caps: WireCaps.bit(forVideoCodec: MockVideoEncoder.mockCodecID),
            geoMode: 0, geoWidth: 0, geoHeight: 0, geoScale: 0).encoded()), nowUS: now)
        var frame = TestFrame(width: side, height: side)
        func encode(_ rects: [DirtyRect]?) {
            frame.encode(host: host, dirtyRects: rects, nowUS: now)
        }
        func ackAll() {
            for ack in fullAcks(for: capture.sentDatagrams) { host.handleControl(ack, nowUS: now) }
            capture.sentDatagrams.removeAll()
        }
        now += 10_000
        frame.fillRandom(&rng)
        encode(nil) // cold start: the region
        for _ in 0..<10 {
            now += 20_000
            frame.fillRect(x: Self.box.x, y: Self.box.y, w: Self.box.width, h: Self.box.height, &rng)
            encode([Self.box])
        }
        #expect(host.activeVideoRegionCount == 1)
        // Still: past 1 s the settle schedules records; drain ticks send them.
        for _ in 0..<200 {
            now += 10_000
            host.tick(nowUS: now)
            if host.pendingRepaintTiles > 0 || host.openBatchCount > 0 { encode([]) }
            if !capture.sentDatagrams.isEmpty { break }
        }
        let records = capture.sentDatagrams
        let sent = decodeTilePayloads(records)
        #expect(!sent.isEmpty, "setup: records went out")
        let inflight = sent.keys.map { Int($0) }.filter { host.inflight(forTile: $0).seq != 0 }
        #expect(!inflight.isEmpty)
        let seqs = inflight.map { host.inflight(forTile: $0).seq }

        host.videoSuppressed = true // dissolve now, the records still in flight
        #expect(host.activeVideoRegionCount == 0)
        #expect(inflight.map { host.inflight(forTile: $0).seq } == seqs, "kept in flight, not gone cold")
        capture.sentDatagrams.removeAll()
        now += 10_000
        encode([])
        let resent = Set(decodeTilePayloads(capture.sentDatagrams).keys.map { Int($0) })
        #expect(resent.isDisjoint(with: inflight), "not sent again")
        capture.sentDatagrams += records
        ackAll()
        for idx in inflight {
            #expect(host.ackedHash(forTile: idx) == XXH64.hash(frame.tightTile(idx)), "landed exact")
        }
    }
}
