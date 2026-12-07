import Foundation
import Testing
@testable import GlassActCore
import GlassActTestSupport
import GlassActTransport
import GlassActWire
import GlassActCodec

/// The skip-to-now generation restart (darko-display Wave 7.4, an A/B: `HostEngine.videoGenerationSkip`,
/// §4.6): after a stall, a video stream head-of-line blocked behind stale frames is abandoned
/// and the live region's next generation starts on a new one from the newest capture.
@Suite struct VideoGenerationSkipTests {
    // MARK: - The judgement (`VideoGenerationSkip`)

    /// A stream with `frames` frames of `frameBytes` handed every `everyUS`, none acknowledged.
    struct Stream {
        var s = VideoGenerationSkip()
        var now: UInt64 = 1_000_000
        var handed: UInt64 = 0
        var acked: UInt64 = 0
        var sent: UInt64 = 0

        mutating func hand(_ bytes: Int) {
            handed += UInt64(bytes)
            s.noteHanded(endOffset: handed, atUS: now)
        }

        mutating func tick(_ us: UInt64 = 10_000) {
            now += us
            s.observe(nowUS: now, handed: handed, unsent: Int(handed - sent), unacked: Int(handed - acked))
        }

        func due(fresh: Bool = true, rate: Int = 5_000_000, syncBytes: Int = 300_000) -> Bool {
            s.due(nowUS: now, unacked: Int(handed - acked), freshWaiting: fresh, rate: rate, syncBytes: syncBytes)
        }

        /// 60 fps of `frameBytes` for `us`, the link carrying `rate` bytes/s (sent and acknowledged as it goes).
        mutating func flow(frameBytes: Int, rate: Int, forUS us: UInt64) {
            let end = now + us
            var nextFrame = now
            while now < end {
                if now >= nextFrame {
                    hand(frameBytes)
                    nextFrame += 16_667
                }
                let carried = UInt64(rate) * 10_000 / 1_000_000
                sent = min(handed, sent + carried)
                acked = min(sent, acked + carried)
                tick()
            }
        }

        /// A stall of `us`: frames go on being handed, nothing leaves or is acknowledged.
        mutating func stall(frameBytes: Int, forUS us: UInt64) {
            let end = now + us
            var nextFrame = now
            while now < end {
                if now >= nextFrame {
                    hand(frameBytes)
                    nextFrame += 16_667
                }
                tick()
            }
        }
    }

    /// A stall, then the first acknowledgement: due — the oldest frame the viewer lacks is
    /// stale, a capture waits, and the backlog outweighs a sync frame. Not during the stall,
    /// and not long after it ended.
    @Test func dueJustAfterAStallNotDuringNorLongAfter() {
        var st = Stream()
        st.flow(frameBytes: 70_000, rate: 5_000_000, forUS: 500_000)
        #expect(!st.due(), "a healthy stream")
        st.stall(frameBytes: 70_000, forUS: 600_000)
        #expect(st.s.stalled(nowUS: st.now))
        #expect(!st.due(), "not while stalled: a reset couldn't get through either")
        st.sent += 50_000
        st.acked += 30_000
        st.tick()
        #expect(st.s.resumedUS == st.now && st.s.stalls == 1)
        #expect(st.due())
        #expect(!st.due(fresh: false), "no fresh capture waiting: nothing gained")
        #expect(!st.due(rate: 900_000), "a thin link never skips")
        #expect(!st.due(rate: 50_000_000, syncBytes: 3_000_000), "a sync frame bigger than the backlog")
        #expect(!st.due(syncBytes: 1_500_000), "a sync frame over 250 ms of the link")
        st.tick(VideoGenerationSkip.resumeWindowUS + 10_000)
        #expect(!st.due(), "long after the stall ended")
    }

    /// A thin link drains all the time: frames take long to arrive and the oldest goes stale,
    /// but nothing ever stalls, so nothing is ever due.
    @Test func aThinLinkNeverStalls() {
        var st = Stream()
        st.flow(frameBytes: 40_000, rate: 250_000, forUS: 5_000_000)
        #expect(st.s.stalls == 0 && st.s.resumedUS == 0)
        #expect(st.s.oldestUndeliveredUS.map { st.now - $0 >= VideoGenerationSkip.staleUS } == true,
                "setup: the oldest frame is stale")
        #expect(!st.due(rate: 5_000_000), "never due, whatever the rate says")
    }

    /// The cooldown: none within 2 s of a skip; a skip within 30 s of the last doubles it, up to
    /// 16 s; one after a long quiet starts over at 2 s.
    @Test func theCooldownHoldsAndDoubles() {
        var st = Stream()
        st.flow(frameBytes: 70_000, rate: 5_000_000, forUS: 300_000)
        func stallAndResume() {
            st.stall(frameBytes: 70_000, forUS: 500_000)
            st.sent += 10_000
            st.acked += 10_000
            st.tick()
        }
        stallAndResume()
        #expect(st.due())
        st.s.noteSkip(nowUS: st.now, offset: st.handed)
        st.acked = st.handed
        st.sent = st.handed
        #expect(st.s.cooldown == VideoGenerationSkip.cooldownUS)
        stallAndResume()
        #expect(!st.due(), "within the cooldown")
        st.flow(frameBytes: 70_000, rate: 50_000_000, forUS: 1_500_000)
        stallAndResume()
        #expect(st.due(), "past it")
        st.s.noteSkip(nowUS: st.now, offset: st.handed)
        #expect(st.s.cooldown == 2 * VideoGenerationSkip.cooldownUS, "a skip soon after the last doubles it")
        for _ in 0..<5 { st.s.noteSkip(nowUS: st.now + 1, offset: st.handed) }
        #expect(st.s.cooldown == VideoGenerationSkip.maxCooldownUS)
        st.s.noteSkip(nowUS: st.now + VideoGenerationSkip.cooldownResetUS + 1, offset: st.handed)
        #expect(st.s.cooldown == VideoGenerationSkip.cooldownUS, "a long quiet starts it over")
    }

    @Test func theToggleIsAHostExperimentOffByDefault() {
        let toggle = RuntimeToggle.hostVideoGenerationSkip
        #expect(toggle.defaultsKey == "glassact.host.videoGenerationSkip")
        #expect(toggle.environmentVariable == "GLASSACT_HOST_VIDEO_GENERATION_SKIP")
        #expect(!toggle.defaultOn)
        #expect(RuntimeToggle.hostExperiments.contains(toggle))
    }

    // MARK: - Through the engine

    /// 768×256: a 32-tile strip on the left (`strip`, 512×256) keeps the full-screen region up;
    /// the right 16 tiles (`right`) hold still unless a test moves them. Content: black with a
    /// 32×32 random patch a tile (~200 KB mock frames: at 20 a second the startup ramp runs to
    /// uncapped, as a LAN's at the ceiling).
    static let width = 768, height = 256
    static let strip = 0..<8, right = 8..<12
    static let stripRect = DirtyRect(x: 0, y: 0, width: 512, height: 256)

    static func patch(_ h: Harness, cols: Range<Int>, _ rng: inout SplitMix64) {
        for row in 0..<4 {
            for col in cols { h.frame.fillRect(x: col * 64, y: row * 64, w: 32, h: 32, &rng) }
        }
    }

    /// An exact canvas, then a 64 Mbit/s path with a 1 MB buffer the stalls hold.
    static func session(skip: Bool, bytesPerSecond: Int = 8_000_000, seed: UInt64 = 7420) -> Harness {
        var rng = SplitMix64(seed: seed)
        let h = Harness(width: width, height: height, video: true)
        h.host.videoGenerationSkip = skip
        h.host.handoffStillUS = 200_000
        patch(h, cols: 0..<12, &rng)
        h.encodeFrame()
        #expect(h.settle(maxSimMS: 120_000), "setup: an exact canvas to start from")
        h.link.bottleneck = InProcLink.Bottleneck(bytesPerSecond: bytesPerSecond, bufferBytes: 1_000_000)
        return h
    }

    /// The strip moves at 20 frames a second for `us`.
    static func animate(_ h: Harness, _ rng: inout SplitMix64, forUS us: UInt64) {
        let end = h.now + us
        while h.now < end { step(h, &rng) }
    }

    static func step(_ h: Harness, _ rng: inout SplitMix64, stallUS: UInt64 = 0) {
        patch(h, cols: strip, &rng)
        h.encodeFrame(dirtyRects: [stripRect])
        // (with the frame just sent still on its way)
        if stallUS > 0 { h.link.stallPath(untilUS: h.now + stallUS) }
        h.run(untilUS: h.now + 50_000)
    }

    /// Nothing moves (explicit, empty dirty rects: a forgotten tile isn't re-volunteered), until
    /// the region has dissolved and its repaint landed.
    static func still(_ h: Harness, seconds: Int = 10) {
        for _ in 0..<(seconds * 20) {
            h.encodeFrame(dirtyRects: [])
            h.run(untilUS: h.now + 50_000)
        }
    }

    /// A 700 ms stall with video moving: on, the stream is abandoned once, the region goes on
    /// under its next generation (a second START the Viewer decodes, no dissolve, no repaint),
    /// and the session ends byte-exact. Off: nothing of it.
    @Test(arguments: [true, false])
    func aStallSkipsToNowOnceAndTheSessionEndsExact(_ on: Bool) {
        var rng = SplitMix64(seed: 7421)
        let h = Self.session(skip: on)
        Self.animate(h, &rng, forUS: 1_500_000)
        #expect(h.host.activeVideoRegionCount == 1, "setup: the strip's region")
        let (starts, generation, dissolved) = (h.viewer.stats.videoStarts, h.host.regionGeneration,
                                               h.host.stats.videoRegionsDissolved)
        Self.step(h, &rng, stallUS: 700_000)
        Self.animate(h, &rng, forUS: 1_700_000)
        let skips = on ? 1 : 0
        #expect(h.host.stats.videoGenerationSkips == skips)
        #expect(h.link.videoRestarts == skips)
        #expect(h.host.regionGeneration == generation + UInt32(skips))
        #expect(h.viewer.stats.videoStarts == starts + skips, "the new generation's START reached the Viewer")
        #expect(h.host.activeVideoRegionCount == 1 && h.host.stats.videoRegionsDissolved == dissolved,
                "in place: no dissolve, no repaint")
        #expect(h.host.stats.videoChannelResets == 0)
        #expect(h.viewer.stats.videoDecodeFailures == 0)
        #expect(h.viewer.state == .running)
        Self.still(h)
        #expect(h.host.activeVideoRegionCount == 0)
        #expect(h.canvasMatchesFrame())
    }

    /// Without a stall the toggle changes nothing: the same bytes, frames and STARTs.
    @Test func withoutAStallItChangesNothing() {
        func run(_ on: Bool) -> [Int] {
            var rng = SplitMix64(seed: 7422)
            let h = Self.session(skip: on)
            Self.animate(h, &rng, forUS: 3_000_000)
            return [h.host.stats.bytesOut, h.host.stats.videoBytesSent, h.host.stats.videoFramesSent,
                    h.host.stats.videoBacklogSkips, h.viewer.stats.videoStarts, h.viewer.stats.videoFramesApplied,
                    h.host.stats.videoGenerationSkips]
        }
        #expect(run(true) == run(false))
    }

    /// The cooldown: a second stall a second after the first skip doesn't skip; a third, past
    /// 2 s, does, and the cooldown doubles.
    @Test func theCooldownHolds() {
        var rng = SplitMix64(seed: 7423)
        let h = Self.session(skip: true)
        Self.animate(h, &rng, forUS: 1_500_000)
        Self.step(h, &rng, stallUS: 600_000)
        Self.animate(h, &rng, forUS: 1_000_000)
        #expect(h.host.stats.videoGenerationSkips == 1, "setup: the first stall's skip")
        let first = h.host.genSkip.lastSkipUS
        Self.step(h, &rng, stallUS: 500_000)
        Self.animate(h, &rng, forUS: 800_000)
        #expect(h.host.genSkip.stalls >= 2, "setup: the second stall was seen")
        #expect(h.host.stats.videoGenerationSkips == 1, "within the cooldown")
        while h.now < first + 2_600_000 { Self.step(h, &rng) }
        Self.step(h, &rng, stallUS: 500_000)
        Self.animate(h, &rng, forUS: 800_000)
        #expect(h.host.stats.videoGenerationSkips == 2, "past it")
        #expect(h.host.genSkip.cooldown == 2 * VideoGenerationSkip.cooldownUS)
        #expect(h.link.videoRestarts == 2)
        Self.still(h)
        #expect(h.canvasMatchesFrame())
    }

    /// A thin link (4.8 Mbit/s, video backed up behind it) never skips, stall or not: no
    /// thrash, and the session ends exact.
    @Test func aThinLinkNeverSkips() {
        var rng = SplitMix64(seed: 7424)
        let h = Self.session(skip: true, bytesPerSecond: 600_000)
        Self.animate(h, &rng, forUS: 2_000_000)
        for _ in 0..<3 {
            Self.step(h, &rng, stallUS: 700_000)
            Self.animate(h, &rng, forUS: 1_500_000)
        }
        #expect(h.host.genSkip.stalls >= 3, "setup: the stalls were seen")
        #expect(h.host.stats.videoGenerationSkips == 0 && h.link.videoRestarts == 0)
        Self.still(h, seconds: 20)
        #expect(h.canvasMatchesFrame())
    }

    /// The Viewer keeps the picture it shows from its reset until the new generation's sync
    /// frame decodes over it — not a blank, not the canvas under the video — and then shows the
    /// new frame.
    @Test func theViewerKeepsItsPictureUntilTheSyncFrame() {
        var rng = SplitMix64(seed: 7425)
        let h = Self.session(skip: true)
        let viewer = h.viewer
        let grid = TileGrid(width: Self.width, height: Self.height)
        func presented(_ tiles: [Int]) -> [[UInt8]] {
            viewer.withPresentSources { canvas, overlay, showsOverlay in
                tiles.map { idx -> [UInt8] in
                    let (x, y, tw, th) = grid.rect(of: idx)
                    let src = showsOverlay(idx) ? overlay! : canvas
                    var out = [UInt8](repeating: 0, count: tw * th * 4)
                    _ = out.withUnsafeMutableBytes { dst in
                        TileOps.extract(src: src, bytesPerRow: grid.width * 4, x: x, y: y, tw: tw, th: th, into: dst)
                    }
                    return out
                }
            } ?? []
        }
        var shownAtReset: [Int] = []
        var pictureAtReset: [[UInt8]] = []
        var startsAtReset = 0, framesAtReset = 0
        var resets = 0, comparedBeforeSync = 0, changedBeforeSync = 0, synced = false
        var syncChangedThePicture = false
        h.link.b.onVideoReset = {
            viewer.resetVideoStream()
            resets += 1
            shownAtReset = (0..<grid.count).filter { viewer.tileShowsVideo($0) }
            pictureAtReset = presented(shownAtReset)
            startsAtReset = viewer.stats.videoStarts
            framesAtReset = viewer.stats.videoFramesApplied
        }
        h.link.b.onVideo = { [weak link = h.link] data in
            let watching = resets > 0 && !synced
            if watching {
                comparedBeforeSync += 1
                if presented(shownAtReset) != pictureAtReset { changedBeforeSync += 1 }
            }
            viewer.handleVideo(data, nowUS: link?.nowUS ?? 0)
            if watching, viewer.stats.videoStarts > startsAtReset, viewer.stats.videoFramesApplied > framesAtReset {
                synced = true
                syncChangedThePicture = presented(shownAtReset) != pictureAtReset
            }
        }
        Self.animate(h, &rng, forUS: 1_500_000)
        Self.step(h, &rng, stallUS: 700_000)
        Self.animate(h, &rng, forUS: 1_700_000)
        #expect(h.host.stats.videoGenerationSkips == 1 && resets == 1, "setup: one skip, one reset at the Viewer")
        #expect(shownAtReset.count >= Self.strip.count * 4, "setup: the strip was on video at the reset")
        #expect(comparedBeforeSync >= 1, "the new START came before its sync frame")
        #expect(changedBeforeSync == 0, "the picture held from the reset to the sync frame")
        #expect(synced && syncChangedThePicture, "the sync frame decoded, showing the newer capture")
        #expect(viewer.stats.videoDecodeFailures == 0)
    }

    /// A REVEAL the Viewer never got (it went out during the stall, on the stream the skip
    /// abandoned): its tiles still show the old generation's video there, so the new
    /// generation's first frame claims them again (`revealStreamOffset`), and the handoff
    /// reveals them again on the new stream. While the region still runs, no tile shows video on
    /// the Viewer that the Host believes is back on its canvas, and every still tile is exact.
    @Test func aRevealLostWithTheStreamIsClaimedAgain() {
        var rng = SplitMix64(seed: 7426)
        let h = Self.session(skip: true)
        let grid = TileGrid(width: Self.width, height: Self.height)
        let rightTiles = (0..<grid.count).filter { Self.right.contains($0 % grid.cols) }
        Self.animate(h, &rng, forUS: 1_500_000)
        // The right half changes once and comes back: claimed by the frames that carried it,
        // then still, and back on its ACKed content (a free REVEAL once still for 200 ms).
        let original = h.frame
        Self.patch(h, cols: Self.right, &rng)
        Self.step(h, &rng)
        for row in 0..<4 {
            for col in Self.right {
                h.frame.bytes.withUnsafeMutableBytes { dst in
                    original.bytes.withUnsafeBytes { src in
                        for y in (row * 64)..<(row * 64 + 32) {
                            let off = (y * Self.width + col * 64) * 4
                            dst.baseAddress!.advanced(by: off).copyMemory(from: src.baseAddress! + off, byteCount: 32 * 4)
                        }
                    }
                }
            }
        }
        h.encodeFrame(dirtyRects: [DirtyRect(x: 0, y: 0, width: Self.width, height: Self.height)])
        h.run(untilUS: h.now + 50_000)
        #expect(rightTiles.allSatisfy { h.viewer.tileShowsVideo($0) }, "setup: the right half on video")
        let reveals = h.host.stats.overlayHandoffReveals
        Self.step(h, &rng, stallUS: 700_000)  // the REVEAL goes out in it, onto the stalled stream
        Self.animate(h, &rng, forUS: 1_500_000)
        #expect(h.host.stats.videoGenerationSkips == 1, "setup: the stall's skip")
        #expect(h.host.stats.overlayHandoffReveals - reveals >= 2 * rightTiles.count,
                "setup: revealed in the stall, and again after the skip")
        #expect(h.host.stats.videoGenerationSkipReclaims >= rightTiles.count)
        #expect(h.host.activeVideoRegionCount == 1, "the strip keeps the region up")
        let misled = rightTiles.filter { h.viewer.tileShowsVideo($0) && !h.host.videoShown[$0] && !h.host.overlayUnrevealed[$0] }
        #expect(misled.isEmpty, "tiles on video the Host believes are on their canvas: \(misled)")
        let inexact = rightTiles.filter { h.viewer.tileShowsVideo($0) || canvasTile(h.viewer, $0) != h.frame.tightTile($0) }
        #expect(inexact.isEmpty, "still tiles not back on exact pixels: \(inexact)")
        Self.still(h)
        #expect(h.canvasMatchesFrame())
    }
}
