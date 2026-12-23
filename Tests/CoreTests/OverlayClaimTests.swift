import Foundation
import Testing
@testable import GlassActCore
import GlassActTransport
import GlassActCodec
import GlassActTestSupport

/// What the viewer may still show video on, across regions (Wave 6 sign-off fixes, §4.6): a dissolve
/// leaves a tile that changed under the video on its last frame until a newer record lands
/// (`overlayUnrevealed`); a codec upgrade's new stream claims only what the old one still shows; a
/// SCROLL not yet acknowledged, or its repair, never leaves a region tile unclaimed and unknown, and
/// no REVEAL or STOP uncovers a tile whose SCROLL hasn't landed (`scrollUnconfirmed`).
@Suite struct OverlayClaimTests {
    static let side = 1280 // 20×20 = 400 tiles
    static let box = DirtyRect(x: 128, y: 128, width: 384, height: 384) // 36 tiles

    private func settled(seed: UInt64, width: Int = side, height: Int = side, faults: FaultConfig = .none,
                         codecs: [UInt8] = [MockVideoEncoder.mockCodecID]) -> (Harness, SplitMix64) {
        var rng = SplitMix64(seed: seed)
        let h = Harness(width: width, height: height, faults: faults, video: true,
                        hostCodecs: codecs, viewerCodecs: codecs, fastLink: true)
        h.run(untilUS: 1_000_000)
        h.frame.fillRandom(&rng)
        h.encodeFrame()
        #expect(h.settle(maxSimMS: 120_000))
        h.encodeFrame(dirtyRects: [])
        h.run(untilUS: h.now + 20_000)
        #expect(h.host.activeVideoRegionCount == 0)
        return (h, rng)
    }

    private func tiles(_ r: DirtyRect, cols: Int) -> [Int] {
        var out: [Int] = []
        for row in Int(r.y) / 64..<(Int(r.y) + Int(r.height)) / 64 {
            for col in Int(r.x) / 64..<(Int(r.x) + Int(r.width)) / 64 { out.append(row * cols + col) }
        }
        return out
    }

    private func move(_ h: Harness, _ r: DirtyRect, _ rng: inout SplitMix64, extra: [DirtyRect] = []) {
        h.frame.fillRect(x: Int(r.x), y: Int(r.y), w: Int(r.width), h: Int(r.height), &rng)
        h.encodeFrame(dirtyRects: [r] + extra)
    }

    private func still(_ h: Harness, ms: Int) {
        for _ in 0..<(ms / 16) {
            h.encodeFrame(dirtyRects: [])
            h.run(untilUS: h.now + 16_000)
        }
    }

    // MARK: - A dissolve's unrevealed tiles (Carbon B1)

    /// The box moves: its first change forms the region and also goes as lossless records (they
    /// win the tiles until the next frame claims them), so those become its ACKed content —
    /// returned. Later changes claim the box for video.
    private func formOnTheBox(_ h: Harness, _ rng: inout SplitMix64, boxTiles: [Int]) -> [UInt8] {
        move(h, Self.box, &rng)
        let first = h.frame.bytes
        h.run(untilUS: h.now + 30_000)
        for _ in 0..<4 {
            move(h, Self.box, &rng)
            h.run(untilUS: h.now + 16_000)
        }
        h.run(untilUS: h.now + 30_000)
        #expect(h.host.activeVideoRegionCount == 1, "setup: the box formed a region")
        #expect(boxTiles.allSatisfy { h.viewer.tileShowsVideo($0) }, "setup: the box on video")
        #expect(boxTiles.allSatisfy { h.host.ledger[$0].ackedHash == XXH64.hash(tile(first, $0, width: h.frame.width)) },
                "setup: the first change is the box's ACKed content")
        return first
    }

    private func tile(_ bytes: [UInt8], _ idx: Int, width: Int) -> [UInt8] {
        var f = TestFrame(width: width, height: bytes.count / 4 / width)
        f.bytes = bytes
        return f.tightTile(idx)
    }

    /// The box moves on video; the region dissolves with its tiles changed under the video (STOP,
    /// not revealed: the viewer keeps their last frame until a newer record lands); before that
    /// repaint goes, they revert to their ACKed content. They no longer qualify — before
    /// `reclaimOverlaidTile`, nothing ever replaced the video there.
    @Test func tilesThatRevertAfterTheDissolveLeaveTheVideo() {
        var (h, rng) = settled(seed: 6601)
        h.host.twoTickVideoForm = false // (one burst forms the region here)
        let boxTiles = tiles(Self.box, cols: 20)
        let acked = formOnTheBox(h, &rng, boxTiles: boxTiles)
        h.host.dissolveRegion(nowUS: h.now)
        h.frame.bytes = acked // back to the ACKed content, before the repaint went
        h.encodeFrame(dirtyRects: [Self.box])
        h.run(untilUS: h.now + 16_000)
        still(h, ms: 2_000)
        #expect(h.host.stats.overlayRevertRepaints >= boxTiles.count, "\(h.host.stats.overlayRevertRepaints) revert repaints, revealed \(h.host.stats.overlayTilesRevealed)")
        #expect(h.viewer.overlayVisibleTileCount == 0, "\(h.viewer.overlayVisibleTileCount) tiles left on old video")
        #expect(h.canvasMatchesFrame())
    }

    /// The same tile, a large change elsewhere forming the next region on that tick (before the tile
    /// path runs: a dissolve's repaint carried past the re-form guard). The tile's content equals its
    /// ACKed copy, but the viewer still shows the first region's video there: the formation claims it,
    /// so the region's handoff — not nothing — hands it back.
    @Test func theNextRegionClaimsATileTheLastLeftOnVideo() {
        // Everything but the box (rows 2–7, columns 2–7): 336 tiles, over the VP8L tick limit.
        let motion = [DirtyRect(x: 0, y: 512, width: 1280, height: 768), DirtyRect(x: 512, y: 0, width: 768, height: 512)]
        var (h, rng) = settled(seed: 6602)
        h.host.twoTickVideoForm = false // (one burst forms the region here)
        let boxTiles = tiles(Self.box, cols: 20)
        let acked = formOnTheBox(h, &rng, boxTiles: boxTiles)
        h.host.dissolveRegion(nowUS: h.now)
        h.host.lastDissolveTick -= HostEngine.videoReformGuardTicks // (past the re-form guard)
        h.frame.bytes = acked
        for r in motion { h.frame.fillRect(x: Int(r.x), y: Int(r.y), w: Int(r.width), h: Int(r.height), &rng) }
        h.encodeFrame(dirtyRects: [Self.box] + motion)
        #expect(h.host.activeVideoRegionCount == 1, "setup: the large change formed the next region")
        #expect(h.host.stats.formationClaimsForced >= boxTiles.count)
        for _ in 0..<3 {
            h.run(untilUS: h.now + 16_000)
            for r in motion { h.frame.fillRect(x: Int(r.x), y: Int(r.y), w: Int(r.width), h: Int(r.height), &rng) }
            h.encodeFrame(dirtyRects: motion)
        }
        h.run(untilUS: h.now + 30_000)
        for t in boxTiles {
            #expect(!h.viewer.tileShowsVideo(t) || h.host.videoShown[t],
                    "tile \(t): the viewer shows video the host doesn't know of")
        }
        still(h, ms: 6_000)
        #expect(h.viewer.overlayVisibleTileCount == 0)
        #expect(h.canvasMatchesFrame())
    }

    // MARK: - A live codec upgrade (Carbon B2)

    /// A selective formation on HEVC leaves the still tiles exact; the upgrade to AV1 starts a new
    /// stream, whose first frame claimed the whole region before (`collectUpgradeClaims`): every
    /// still tile softened a second after the formation spared it.
    @Test func aCodecUpgradeKeepsStillTilesOffVideo() {
        let (av1, hevc) = (MockVideoEncoder.mockAltCodecID, MockVideoEncoder.mockCodecID)
        var (h, rng) = settled(seed: 6603, codecs: [av1, hevc])
        h.host.linkRoom = LinkRoomPolicy() // no room: the region forms on HEVC
        for _ in 0..<4 {
            move(h, Self.box, &rng)
            h.run(untilUS: h.now + 16_000)
        }
        #expect(h.host.activeVideoCodec == hevc, "setup: HEVC")
        let starts = h.viewer.stats.videoStarts // (the cold start's region counted too)
        _ = h.host.linkRoom.noteSecond(deliveredBytesPerSecond: LinkRoomPolicy.roomyBitsPerSecond / 8,
                                       recentCapacityBytesPerSecond: 0, reports: 1)
        h.host.upgradeRegionCodec(nowUS: h.now)
        #expect(h.host.activeVideoCodec == av1 && h.host.stats.videoCodecUpgrades == 1)
        #expect(h.host.stats.selectiveCodecUpgrades == 1)
        for _ in 0..<4 {
            move(h, Self.box, &rng)
            h.run(untilUS: h.now + 16_000)
        }
        h.run(untilUS: h.now + 30_000)
        #expect(h.viewer.activeVideoCodec == av1 && h.viewer.stats.videoStarts == starts + 1)
        #expect(h.viewer.overlayVisibleTileCount == 36, "\(h.viewer.overlayVisibleTileCount) tiles on video")
        #expect(!h.viewer.tileShowsVideo(0) && !h.viewer.tileShowsVideo(399), "a still corner stays exact")
        still(h, ms: 6_000)
        #expect(h.viewer.overlayVisibleTileCount == 0)
        #expect(h.canvasMatchesFrame())
    }

    // MARK: - SCROLL and formation (Astra B1)

    /// Rows that differ (a findable shift) and compress (as text's background does).
    private func paint(_ h: Harness, offset: Int) {
        let w = h.frame.width
        for y in 0..<h.frame.height {
            let row = y + offset
            for x in 0..<w {
                let o = (y * w + x) * 4
                h.frame.bytes[o] = UInt8(truncatingIfNeeded: row &* 7)
                h.frame.bytes[o + 1] = UInt8(truncatingIfNeeded: row &* 13 &+ x / 64)
                h.frame.bytes[o + 2] = UInt8(truncatingIfNeeded: (x / 256) * 30 + (row / 18) % 4 * 20)
                h.frame.bytes[o + 3] = 0xFF
            }
        }
    }

    /// A scroll whose uncovered strip forms the region on the same tick, its SCROLL_ACK not back:
    /// the scrolled tiles' ACKed hashes are the host's mirror of the op, so the formation claims
    /// them rather than trusting them; a SCROLL_ACK that then fails its digest leaves no region
    /// tile both unclaimed and unknown (the region would hold its repaint off until the dissolve).
    @Test func aFormationClaimsTheTilesOfAnUnacknowledgedScroll() {
        var faults = FaultConfig()
        faults.latencyMinUS = 60_000
        faults.latencyMaxUS = 60_000
        var rng = SplitMix64(seed: 6605)
        let h = Harness(width: 2048, height: 1024, faults: faults, video: true, fastLink: true)
        h.host.twoTickVideoForm = false // (one burst forms the region here)
        paint(h, offset: 0)
        h.encodeFrame()
        #expect(h.settle(maxSimMS: 120_000))
        still(h, ms: 200)
        let full = DirtyRect(x: 0, y: 0, width: 2048, height: 1024)
        paint(h, offset: 64)
        h.encodeFrame(dirtyRects: [full])
        #expect(h.host.stats.scrollsSent == 1, "setup: a SCROLL")
        #expect(h.host.activeVideoRegionCount == 1, "setup: its strip formed the region on the same tick")
        guard let scroll = h.host.recentScrolls.last else {
            Issue.record("the scroll's ACK is already back")
            return
        }
        let ts = 64
        var scrolled: [Int] = []
        for tr in scroll.rectY / ts...(scroll.rectY + scroll.rectH - 1) / ts {
            for tc in scroll.rectX / ts...(scroll.rectX + scroll.rectW - 1) / ts { scrolled.append(tr * 32 + tc) }
        }
        let claims = Set(h.host.formationClaims.map(Int.init))
        #expect(scrolled.allSatisfy { claims.contains($0) }, "every tile the unacknowledged scroll wrote is claimed")
        // The SCROLL_ACK disagrees: every tile of the rect is unknown now.
        h.host.repairAfterScrollAck(frameSeq: scroll.frameSeq, skipped: [], digest: 0x00BA_D00D)
        for _ in 0..<3 {
            h.run(untilUS: h.now + 16_000)
            paint(h, offset: 64)
            h.frame.fillRect(x: 1024, y: 512, w: 256, h: 256, &rng)
            h.encodeFrame(dirtyRects: [DirtyRect(x: 1024, y: 512, width: 256, height: 256)])
        }
        if h.host.activeVideoRegionCount == 1 {
            for idx in 0..<(32 * 16) where h.host.inRegion[idx] {
                #expect(h.host.videoShown[idx] || h.host.claimPending[idx] || h.host.ledger[idx].ackedHash != 0,
                        "tile \(idx): unknown, unclaimed, held off by the region")
            }
        }
        still(h, ms: 6_000)
        #expect(h.viewer.overlayVisibleTileCount == 0)
        #expect(h.canvasMatchesFrame())
    }

    /// A repair arriving for a region tile left unclaimed (exact at formation): claimed, so video
    /// shows it until its handoff; the region doesn't hold its cold repaint off unclaimed.
    @Test func aScrollRepairClaimsAnUnclaimedRegionTile() {
        var (h, rng) = settled(seed: 6604)
        h.host.twoTickVideoForm = false // (one burst forms the region here)
        move(h, Self.box, &rng)
        h.run(untilUS: h.now + 30_000)
        #expect(h.host.activeVideoRegionCount == 1 && !h.host.videoShown[0], "setup: tile 0 still, unclaimed")
        // A scroll of the top-left 2×2 tiles, its every source skipped by the viewer.
        let corner = [0, 1, 20, 21]
        h.host.recentScrolls.append(HostEngine.RecentScroll(
            frameSeq: 0xFFFF_0000, dx: 0, dy: 0, rectX: 0, rectY: 0, rectW: 128, rectH: 128,
            marks: ContiguousArray(repeating: 0, count: 4)))
        h.host.repairAfterScrollAck(frameSeq: 0xFFFF_0000, skipped: corner.map(UInt16.init), digest: 0)
        #expect(h.host.stats.scrollRepairClaims == 4)
        #expect(corner.allSatisfy { h.host.claimPending[$0] })
        move(h, Self.box, &rng)
        h.run(untilUS: h.now + 30_000)
        #expect(corner.allSatisfy { h.host.videoShown[$0] || h.host.ledger[$0].ackedHash != 0 })
        still(h, ms: 6_000)
        #expect(h.viewer.overlayVisibleTileCount == 0)
        #expect(h.canvasMatchesFrame())
    }

    // MARK: - A SCROLL late on the control stream (Astra, delta re-review)

    /// The viewer's canvas tile `idx` holds the current frame's pixels there.
    private func canvasHolds(_ h: Harness, tile idx: Int) -> Bool {
        let w = h.frame.width
        let (x, y, tw, th) = TileGrid(width: w, height: h.frame.height).rect(of: idx)
        return h.viewer.withCanvas { canvas in
            h.frame.bytes.withUnsafeBytes { f in
                (0..<th).allSatisfy { r in
                    let o = ((y + r) * w + x) * 4
                    return memcmp(canvas.baseAddress! + o, f.baseAddress! + o, tw * 4) == 0
                }
            }
        } ?? false
    }

    /// A page settled; then a 64 px scroll whose SCROLL the viewer's control stream holds back
    /// (`release` hands it over), and whose strip forms the region on the same tick. Returns the
    /// rect tiles the SCROLL wrote.
    private func scrollHeldBack(_ h: Harness) -> (tiles: [Int], release: () -> Void) {
        paint(h, offset: 0)
        h.encodeFrame()
        #expect(h.settle(maxSimMS: 120_000))
        still(h, ms: 200)
        let deliver = h.link.b.onControl
        nonisolated(unsafe) var held: [Data] = []
        h.link.b.onControl = { data in
            if data.first == 0x06 { held.append(data) } else { deliver(data) } // SCROLL
        }
        paint(h, offset: 64)
        h.encodeFrame(dirtyRects: [DirtyRect(x: 0, y: 0, width: 2048, height: 1024)])
        #expect(h.host.stats.scrollsSent == 1, "setup: a SCROLL")
        #expect(h.host.activeVideoRegionCount == 1, "setup: its strip formed the region")
        var scrolled: [Int] = []
        if let s = h.host.recentScrolls.last {
            for tr in s.rectY / 64...(s.rectY + s.rectH - 1) / 64 {
                for tc in s.rectX / 64...(s.rectX + s.rectW - 1) / 64 { scrolled.append(tr * 32 + tc) }
            }
        }
        return (scrolled, {
            h.link.b.onControl = deliver
            for data in held { deliver(data) }
            held.removeAll()
        })
    }

    /// No tile the SCROLL wrote presents the pre-scroll canvas: it shows video, or a canvas copy
    /// of the current pixels.
    private func noneJumpsBack(_ h: Harness, _ tiles: [Int], _ when: String) {
        let back = tiles.filter { !h.viewer.tileShowsVideo($0) && !canvasHolds(h, tile: $0) }
        #expect(back.isEmpty, "\(when): \(back.count) scrolled tiles show the pre-scroll canvas")
    }

    /// The SCROLL is held past the handoff's 1 s while motion elsewhere keeps the region alive. The
    /// scrolled tiles' ACKed hashes are the host's prediction, so their free REVEAL would show the
    /// viewer's pre-scroll canvas: they stay on video until the SCROLL lands and is acknowledged.
    @Test func aLateScrollKeepsItsTilesOnVideoThroughTheHandoff() {
        var rng = SplitMix64(seed: 6606)
        let h = Harness(width: 2048, height: 1024, video: true, fastLink: true)
        h.host.twoTickVideoForm = false // (one burst forms the region here)
        let (scrolled, release) = scrollHeldBack(h)
        #expect(!scrolled.isEmpty)
        // 64 tiles: enough motion to keep the full-screen region (under 32 changed tiles a frame counts
        // as quiet, typing's rule).
        let box = DirtyRect(x: 1024, y: 256, width: 512, height: 512)
        for k in 0..<100 { // 1.6 s of motion in the box
            h.frame.fillRect(x: 1024, y: 256, w: 512, h: 512, &rng)
            h.encodeFrame(dirtyRects: [box])
            h.run(untilUS: h.now + 16_000)
            if k >= 4 && k % 10 == 0 { noneJumpsBack(h, scrolled, "tick \(k)") }
        }
        noneJumpsBack(h, scrolled, "1.6 s in")
        #expect(h.host.activeVideoRegionCount == 1, "setup: the motion kept the region alive")
        #expect(h.host.stats.scrollUnconfirmedHandoffWaits > 0, "the handoff held reveals back")
        release()
        still(h, ms: 6_000)
        #expect(h.viewer.overlayVisibleTileCount == 0)
        #expect(h.canvasMatchesFrame())
    }

    /// The region dissolves before the SCROLL lands: its STOP must not reveal the scrolled tiles
    /// (the canvas under them is pre-scroll); they are repainted absolutely, which wins over the
    /// SCROLL whenever it arrives.
    @Test func aDissolveBeforeTheScrollLandsRepaintsItsTiles() {
        let h = Harness(width: 2048, height: 1024, video: true, fastLink: true)
        h.host.twoTickVideoForm = false // (one burst forms the region here)
        let (scrolled, release) = scrollHeldBack(h)
        #expect(!scrolled.isEmpty)
        h.run(untilUS: h.now + 50_000)
        h.host.dissolveRegion(nowUS: h.now)
        #expect(h.host.stats.scrollUnconfirmedDissolveRepaints > 0)
        for k in 0..<10 {
            h.encodeFrame(dirtyRects: [])
            h.run(untilUS: h.now + 16_000)
            noneJumpsBack(h, scrolled, "tick \(k) after the dissolve")
        }
        release()
        still(h, ms: 6_000)
        #expect(h.viewer.overlayVisibleTileCount == 0)
        #expect(h.canvasMatchesFrame())
    }
}
