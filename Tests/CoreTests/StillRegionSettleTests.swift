import Foundation
import Testing
import GlassActWire
import GlassActCodec
@testable import GlassActCore
import GlassActTransport
import GlassActTestSupport

/// A live region whose motion stops (§4.6, `settleStillRegion`): on a link
/// where settling is costly its still tiles go back to exact by paced handoff
/// records from 1 s of stillness while the region is held, so its eventual
/// dissolve costs nothing; on a cheap link it dissolves as before. Every test
/// drives explicit dirty rects; the still screen sends no captures, only the
/// app's drain ticks — here with no rects at all, stricter than the app's
/// full scan (only owed tiles are candidates; see StrandedTileTests).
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

    /// The anti-thrash: motion again inside the hold continues the same
    /// region (no re-formation, no keyframe), and its next still period goes
    /// exact the same way.
    @Test func motionAfterAHeldStillContinuesTheRegion() {
        var rng = SplitMix64(seed: 7202)
        let h = Harness(width: Self.side, height: Self.side, video: true)
        h.host.rateLimit = .capped(bytesPerSecond: 250_000)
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
        h.host.rateLimit = .capped(bytesPerSecond: 600_000)
        h.frame.fillRandom(&rng)
        h.encodeFrame()
        h.run(untilUS: h.now + 100_000)
        let formed = h.host.stats.videoRegionsFormed
        for round in 0..<3 {
            moving(h, &rng)
            driveStill(h, ms: 3_000)
            #expect(h.canvasMatchesFrame(), "round \(round): exact 3 s after the motion")
            driveStill(h, ms: 4_000)
        }
        #expect(h.host.stats.videoRegionsFormed == formed, "one held region throughout")
    }

    /// A fast link: settling is cheap, so nothing changes — no records while
    /// the motion has just stopped, and the region dissolves at its quiet
    /// limit (2.1 s), its repaint making the screen exact.
    @Test func cheapStillRegionDissolvesAsBefore() {
        var rng = SplitMix64(seed: 7203)
        let h = Harness(width: Self.side, height: Self.side, video: true, fastLink: true)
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

    /// The judgement (`judgeSettle`): costly when the still tiles' repaint or
    /// a re-formation's keyframe takes ≥ 0.5 s at the governor's rate; a
    /// re-sharpen only when the records take ≥ 1 s and longer than a keyframe.
    @Test func settleJudgementKeysOnMeasuredCost() {
        let (host, _) = makeRunningHost(width: 256, height: 256)
        func judge(rate: Int, tileBytes: Int, keyframeBytes: Int, pending: Int) -> (Bool, Bool) {
            host.rateLimit = .capped(bytesPerSecond: rate)
            host.stats.tilesSent = 1_000
            host.stats.tileBytesOut = 1_000 * tileBytes
            host.stats.videoRegionsFormed = 1
            host.stats.videoRefreshes = 0
            host.stats.videoSyncBytesSent = keyframeBytes
            host.judgeSettle(pendingTiles: pending)
            host.releaseSettleHold()
            return (host.regionSettle.costly, host.regionSettle.resharpen)
        }
        // A LAN (the fast-link governor, 8.4 MB/s): 500 text tiles in
        // 0.24 s, a keyframe in 0.18 s.
        #expect(judge(rate: 8_400_000, tileBytes: 4_000, keyframeBytes: 1_500_000, pending: 500) == (false, false))
        // A hotspot, compressible text: records 0.4 s, but a re-formation's
        // keyframe 1 s — costly; the records beat a keyframe, no re-sharpen.
        #expect(judge(rate: 2_000_000, tileBytes: 400, keyframeBytes: 2_000_000, pending: 2_000) == (true, false))
        // A hotspot, real text: records 4 s, a keyframe 0.5 s — re-sharpen first.
        #expect(judge(rate: 2_000_000, tileBytes: 4_000, keyframeBytes: 1_000_000, pending: 2_000) == (true, true))
        // A small change on the hotspot: cheap.
        #expect(judge(rate: 2_000_000, tileBytes: 4_000, keyframeBytes: 200_000, pending: 100) == (false, false))
    }

    /// Where the records take longer than a keyframe, one re-sharpening
    /// keyframe goes at ~1 s of stillness — once per still period, although
    /// the region is held and nothing keeps it alive.
    @Test func costlyStillPeriodGetsOneResharpen() {
        var rng = SplitMix64(seed: 7204)
        let h = Harness(width: Self.side, height: Self.side, video: true)
        h.host.rateLimit = .capped(bytesPerSecond: 100_000)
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
