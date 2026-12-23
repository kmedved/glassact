import Foundation
import Testing
import GlassActWire
import GlassActCodec
@testable import GlassActCore
import GlassActTransport
import GlassActTestSupport

/// A live region whose motion stops (§4.6, `settleStillRegion`): on a link
/// where settling is costly its still tiles go back to exact by paced handoff
/// records from 1 s of stillness, and the region dissolves at its quiet
/// limit; on a cheap link it only dissolves. Every test drives explicit dirty rects;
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
    /// keyframe each take seconds. A costly still period's records go from 1 s,
    /// there's no re-sharpen, and the region dissolves at its quiet limit
    /// (2.1 s), its repaint finishing what the records started — exact.
    @Test func costlyStillRegionGoesBackByRecordsThenDissolves() {
        var rng = SplitMix64(seed: 7212)
        let h = Harness(width: Self.side, height: Self.side, video: true)
        h.host.rateLimit = .capped(bytesPerSecond: 250_000)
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
        #expect(h.host.stats.videoRegionsDissolved == dissolved + 1, "dissolves at its quiet limit")
        #expect(h.host.stats.videoRefreshes == refreshes, "no re-sharpen for a region counting down")
        driveStill(h, ms: 6_000)
        #expect(h.canvasMatchesFrame())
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
        h.host.twoTickVideoForm = false // (one burst forms the region here)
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
    /// stream's, takes ≥ 0.5 s.
    @Test func settleJudgementKeysOnMeasuredCost() {
        func judge(_ pending: Int, tileBytes: Int, keyframe: Int, tileRate: Int, videoRate: Int) -> Bool {
            HostEngine.settleCost(pendingTiles: pending, tileBytes: tileBytes, keyframeBytes: keyframe,
                                  tileRate: tileRate, videoRate: videoRate).costly
        }
        // A LAN: 500 text tiles at 8.4 MB/s in 0.24 s; a 1.5 MB keyframe at
        // 100 Mbit/s in 0.12 s, or at an unknown rate (not counted).
        #expect(judge(500, tileBytes: 4_000, keyframe: 1_500_000, tileRate: 8_400_000, videoRate: 12_500_000) == false)
        #expect(judge(500, tileBytes: 4_000, keyframe: 1_500_000, tileRate: 8_400_000, videoRate: 0) == false)
        // A LAN whose governor is still in slow start (2 MB/s): a 2.25 MB
        // keyframe rides the video stream, at the link's rate — not costly.
        #expect(judge(200, tileBytes: 4_000, keyframe: 2_250_000, tileRate: 2_000_000, videoRate: 12_500_000) == false)
        // A hotspot, compressible text: records 0.4 s, but a re-formation's
        // keyframe ~1 s at 15 Mbit/s — costly.
        #expect(judge(2_000, tileBytes: 400, keyframe: 2_000_000, tileRate: 2_000_000, videoRate: 1_875_000) == true)
        // A hotspot, real text: records 4 s, a keyframe 0.5 s.
        #expect(judge(2_000, tileBytes: 4_000, keyframe: 1_000_000, tileRate: 2_000_000, videoRate: 1_875_000) == true)
        // A video rate not known yet: no re-formation cost (not costly on that alone).
        #expect(judge(2_000, tileBytes: 400, keyframe: 2_000_000, tileRate: 2_000_000, videoRate: 0) == false)
        #expect(judge(2_000, tileBytes: 4_000, keyframe: 1_000_000, tileRate: 2_000_000, videoRate: 0) == true)
        // A small change on the hotspot: cheap.
        #expect(judge(100, tileBytes: 4_000, keyframe: 200_000, tileRate: 2_000_000, videoRate: 1_875_000) == false)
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
    /// tick (no rects) only while tile work waits, every send ACKed at once.
    /// Returns the host after `stillMS` of stillness.
    private func stillRegion(_ transport: any GlassActTransport, sentDatagrams: @escaping () -> [Data],
                             clearSent: @escaping () -> Void, seed: UInt64, stillMS: Int,
                             onStill: ((HostEngine, Int) -> Void)? = nil) -> HostEngine {
        var rng = SplitMix64(seed: seed)
        let host = HostEngine(width: Self.side, height: Self.side, transport: transport,
                              videoEncoderFactory: { MockVideoEncoder(codecID: $0) },
                              videoCodecPreference: [MockVideoEncoder.mockCodecID])
        host.rateLimit = .capped(bytesPerSecond: 250_000)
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
            for a in fullAcks(for: sentDatagrams()) { host.handleControl(a, nowUS: now) }
            clearSent()
            onStill?(host, (step + 1) * 10)
        }
        return host
    }

    /// The record gate reads the path now, by filters a stale reading can't
    /// fool: with an RTT view stuck 180 ms over its minimum and no capture
    /// coming, the still region's records go from 1 s, none held back (nothing
    /// of ours is queued), and land while the region is live (before its
    /// dissolve's repaint).
    @Test func aStaleRTTViewDoesNotHoldTheRecordsBack() {
        let t = StuckRTTTransport()
        var recordsWhileLive = 0
        var blockedWhileLive = 0
        let host = stillRegion(t, sentDatagrams: { t.sentDatagrams }, clearSent: { t.sentDatagrams.removeAll() },
                               seed: 7213, stillMS: 3_000) { host, _ in
            guard host.activeVideoRegionCount == 1 else { return }
            recordsWhileLive = host.stats.overlayHandoffRecords
            blockedWhileLive = max(blockedWhileLive, host.regionSettle.blocked)
        }
        #expect(host.stats.videoSettlesCostly >= 1, "setup: a costly still period")
        #expect(host.activeVideoRegionCount == 0, "dissolved at its quiet limit")
        #expect(blockedWhileLive == 0, "none held back by the gate")
        #expect(recordsWhileLive > 0, "records landed while the region was live")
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
