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

    /// An exact canvas, then a 64 Mbit/s path with a 1 MB buffer the stalls hold. `encoders`: the
    /// host's encoders are theirs (`GatedEncoder`), else the plain mock.
    static func session(skip: Bool, bytesPerSecond: Int = 8_000_000, seed: UInt64 = 7420,
                        encoders: Encoders? = nil, factory: ((UInt8) -> any VideoRegionEncoder?)? = nil,
                        selective: Bool = true) -> Harness {
        var rng = SplitMix64(seed: seed)
        let h = Harness(width: width, height: height, video: true,
                        encoderFactory: factory ?? encoders.map { e in { e.make($0) } })
        h.host.selectiveInitialClaims = selective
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

    // MARK: - The replacement encoder (Wave 7.4B review)

    /// The host's encoders for a test: each the mock codec, made by the session's factory. Set
    /// before the encoder is made: `holdStarts` keeps its `startAsync` from answering until
    /// `releaseStart` (as VideoToolbox answers from its own queue, up to 2 s later; `start` itself
    /// never waits); `holdFrames` keeps its frames in it until `flush` (an encoder still working);
    /// `accepts444`: it takes 4:4:4 when asked.
    final class Encoders {
        var holdStarts = false
        var holdFrames = false
        var accepts444 = false
        private(set) var made: [GatedEncoder] = []

        func make(_ codec: UInt8) -> GatedEncoder {
            let e = GatedEncoder(codecID: codec, holdStart: holdStarts, holdFrames: holdFrames, accepts444: accepts444)
            made.append(e)
            return e
        }
    }

    final class GatedEncoder: VideoRegionEncoder {
        let inner: MockVideoEncoder
        let holdStart: Bool
        /// Its frames wait in it (until `flush`).
        private(set) var holdFrames: Bool
        let accepts444: Bool
        /// The engine's `setChroma444` argument (nil: never asked), and whether it came before `start`.
        private(set) var asked444: Bool?
        private(set) var askedBeforeStart = false
        private(set) var started = false
        private(set) var stopped = false
        private var active444 = false
        private var pendingStart: (() -> Void)?
        private var held: [() -> Void] = []

        init(codecID: UInt8, holdStart: Bool, holdFrames: Bool, accepts444: Bool) {
            inner = MockVideoEncoder(codecID: codecID)
            self.holdStart = holdStart
            self.holdFrames = holdFrames
            self.accepts444 = accepts444
        }

        var startPending: Bool { pendingStart != nil }
        var codecID: UInt8 { inner.codecID }
        var chroma444Active: Bool { active444 }
        func setChroma444(_ wanted: Bool) {
            asked444 = wanted
            askedBeforeStart = !started
        }

        func start(width: Int, height: Int, onFrame: @escaping ([UInt8], Bool, [UInt8]?) -> Void) -> Bool {
            started = inner.start(width: width, height: height, onFrame: { [weak self] data, sync, config in
                guard let self, self.holdFrames else { return onFrame(data, sync, config) }
                self.held.append { onFrame(data, sync, config) }
            })
            active444 = started && asked444 == true && accepts444
            return started
        }

        func startAsync(width: Int, height: Int, onFrame: @escaping ([UInt8], Bool, [UInt8]?) -> Void,
                        completion: @escaping (Bool) -> Void) {
            guard holdStart else {
                completion(start(width: width, height: height, onFrame: onFrame))
                return
            }
            pendingStart = { [unowned self] in completion(self.start(width: width, height: height, onFrame: onFrame)) }
        }

        /// The start answers now (on the test's thread: the engine's queue).
        func releaseStart() {
            let answer = pendingStart
            pendingStart = nil
            answer?()
        }

        /// Its frames held so far come out, and the next ones as they come.
        func flush() {
            holdFrames = false
            let frames = held
            held = []
            for f in frames { f() }
        }

        func encode(bgra: UnsafeRawBufferPointer, forceSync: Bool, timeUS: UInt64) {
            inner.encode(bgra: bgra, forceSync: forceSync, timeUS: timeUS)
        }

        func stop() {
            stopped = true
            held = []
            inner.stop()
        }
    }

    /// A 700 ms stall with the strip moving (a capture every 50 ms), then 1 ms steps until
    /// `until` holds (or 1.7 s pass): returns whether it did. Stops on the tick it first holds.
    @discardableResult
    static func stallThen(_ h: Harness, _ rng: inout SplitMix64, until: () -> Bool) -> Bool {
        patch(h, cols: strip, &rng)
        h.encodeFrame(dirtyRects: [stripRect])
        h.link.stallPath(untilUS: h.now + 700_000)
        let end = h.now + 1_700_000
        var nextCapture = h.now + 50_000
        while h.now < end {
            if h.now >= nextCapture {
                patch(h, cols: strip, &rng)
                h.encodeFrame(dirtyRects: [stripRect])
                nextCapture += 50_000
            }
            h.run(untilUS: h.now + 1_000)
            if until() { return true }
        }
        return false
    }

    /// The replacement encoder's start doesn't hold the engine: the skip asks for it
    /// (`startAsync`) and nothing of the skip happens until it answers. Meanwhile the engine goes
    /// on — the old generation's frames still go out — and doesn't ask for a second one. Its
    /// answer, still due, skips.
    @Test func aSlowReplacementStartHoldsNothing() {
        var rng = SplitMix64(seed: 7427)
        let encoders = Encoders()
        let h = Self.session(skip: true, encoders: encoders)
        Self.animate(h, &rng, forUS: 1_500_000)
        #expect(h.host.activeVideoRegionCount == 1, "setup: the strip's region")
        let generation = h.host.regionGeneration
        encoders.holdStarts = true
        let before = encoders.made.count
        let asked = Self.stallThen(h, &rng) { encoders.made.count > before }
        #expect(asked, "setup: the skip came due and asked for a replacement")
        guard asked, let replacement = encoders.made.last else { return }
        #expect(replacement.startPending && !replacement.started, "the engine didn't start it itself")
        #expect(h.host.genSkipPrep != nil)
        #expect(h.link.videoRestarts == 0 && h.host.stats.videoGenerationSkips == 0, "nothing of the skip yet")
        #expect(h.host.regionGeneration == generation && h.host.regionEncoder !== replacement)
        // The engine goes on: a capture goes to the old generation's encoder (or the gate skips
        // it, the backlog still draining); no second start.
        let serviced = h.host.stats.videoFramesSent + h.host.stats.videoBacklogSkips
        Self.patch(h, cols: Self.strip, &rng)
        h.encodeFrame(dirtyRects: [Self.stripRect])
        h.run(untilUS: h.now + 5_000)
        #expect(h.host.stats.videoFramesSent + h.host.stats.videoBacklogSkips > serviced, "the old stream went on")
        #expect(encoders.made.count == before + 1, "at most one replacement at a time")
        replacement.releaseStart()
        #expect(h.host.genSkipPrep == nil)
        #expect(h.host.stats.videoGenerationSkips == 1 && h.link.videoRestarts == 1, "its answer, still due, skipped")
        #expect(h.host.regionGeneration == generation + 1 && h.host.regionEncoder === replacement)
        #expect(!replacement.stopped)
        Self.animate(h, &rng, forUS: 1_000_000)
        #expect(h.viewer.stats.videoDecodeFailures == 0)
        Self.still(h)
        #expect(h.canvasMatchesFrame())
    }

    enum Supersede: CaseIterable { case reformed, paused, drained }

    /// A replacement that answers after the skip stopped being due — the region dissolved and
    /// formed again (its generation moved on), the viewer paused, or the stall's backlog drained
    /// past the resume window — is stopped and changes nothing: no restart, no new generation, no
    /// credit spent.
    @Test(arguments: Supersede.allCases)
    func aStaleReplacementIsStoppedAndChangesNothing(_ supersede: Supersede) {
        var rng = SplitMix64(seed: 7428)
        let encoders = Encoders()
        let h = Self.session(skip: true, encoders: encoders)
        Self.animate(h, &rng, forUS: 1_500_000)
        encoders.holdStarts = true
        let before = encoders.made.count
        let asked = Self.stallThen(h, &rng) { encoders.made.count > before }
        #expect(asked, "setup: the skip came due and asked for a replacement")
        guard asked, let replacement = encoders.made.last else { return }
        #expect(h.link.videoRestarts == 0, "nothing of the skip before it answers")
        switch supersede {
        case .reformed:
            h.host.videoSuppressed = true
            h.host.videoSuppressed = false
            Self.animate(h, &rng, forUS: 300_000)
            #expect(h.host.activeVideoRegionCount == 1, "setup: a new region formed")
        case .paused:
            h.viewer.setContentPaused(true)
            h.run(untilUS: h.now + 100_000)
            #expect(h.host.contentPaused, "setup: the pause reached the Host")
        case .drained:
            Self.animate(h, &rng, forUS: VideoGenerationSkip.resumeWindowUS + 200_000)
        }
        let generation = h.host.regionGeneration
        replacement.releaseStart()
        #expect(replacement.started && replacement.stopped, "started, then stopped")
        #expect(h.host.genSkipPrep == nil)
        #expect(h.host.stats.videoGenerationSkipsAbandoned == 1)
        #expect(h.link.videoRestarts == 0 && h.host.stats.videoGenerationSkips == 0)
        #expect(h.host.genSkip.lastSkipUS == 0, "no credit spent")
        #expect(h.host.regionGeneration == generation && h.host.regionEncoder !== replacement)
        if supersede == .paused {
            h.viewer.setContentPaused(false)
            h.run(untilUS: h.now + 100_000)
        }
        Self.animate(h, &rng, forUS: 500_000)
        Self.still(h)
        #expect(h.canvasMatchesFrame())
    }

    /// The skip and the region's quiet dissolve due on the same tick: the dissolve goes first and
    /// the skip doesn't (no restart, no credit spent on a region torn down that tick). Found by
    /// running the same session once to the tick the skip falls on, then again with the region's
    /// last change put back so that its quiet limit runs out on that tick.
    @Test func noSkipOnATickThatDissolves() {
        func run(quietOn tick: UInt64?) -> (h: Harness, skipTick: UInt64?) {
            var rng = SplitMix64(seed: 7429)
            let h = Self.session(skip: true)
            // (Still first: the skip's tick then lies past any quiet limit, 6.3 s at most.)
            h.run(untilUS: h.now + 7_000_000)
            Self.animate(h, &rng, forUS: 1_500_000)
            Self.patch(h, cols: Self.strip, &rng)
            h.encodeFrame(dirtyRects: [Self.stripRect])
            h.link.stallPath(untilUS: h.now + 700_000)
            let end = h.now + 1_700_000
            var nextCapture = h.now + 50_000
            while h.now < end {
                if h.now >= nextCapture {
                    Self.patch(h, cols: Self.strip, &rng)
                    h.encodeFrame(dirtyRects: [Self.stripRect])
                    nextCapture += 50_000
                }
                if let tick, h.now + 1_000 == tick {
                    let quietUS = HostEngine.videoQuietUSLimit &* UInt64(h.host.regionQuietLimit)
                        / UInt64(HostEngine.videoQuietTicksLimit)
                    #expect(tick > quietUS)
                    h.host.regionLastChangeUS = tick - min(tick, quietUS)
                }
                h.run(untilUS: h.now + 1_000)
                if tick == nil, h.host.stats.videoGenerationSkips > 0 { return (h, h.now) }
                if let tick, h.now >= tick { return (h, nil) }
            }
            return (h, nil)
        }
        let probe = run(quietOn: nil)
        #expect(probe.skipTick != nil, "setup: the stall's skip, on its tick")
        guard let tick = probe.skipTick else { return }
        let h = run(quietOn: tick).h
        #expect(h.now == tick)
        #expect(h.host.stats.videoRegionsDissolved == probe.h.host.stats.videoRegionsDissolved + 1
                && h.host.activeVideoRegionCount == 0, "setup: the quiet dissolve on that tick")
        #expect(h.host.stats.videoGenerationSkips == 0 && h.link.videoRestarts == 0, "no skip on it")
        #expect(h.host.genSkip.lastSkipUS == 0, "no credit spent")
        Self.still(h)
        #expect(h.canvasMatchesFrame())
    }

    /// The right half's REVEAL goes out in the stall, onto the stream the skip then abandons
    /// (`aRevealLostWithTheStreamIsClaimedAgain`'s setup): changed once and back, then still.
    static func revealIntoTheStall(_ h: Harness, _ rng: inout SplitMix64) {
        let original = h.frame
        patch(h, cols: right, &rng)
        step(h, &rng)
        for row in 0..<4 {
            for col in right {
                h.frame.bytes.withUnsafeMutableBytes { dst in
                    original.bytes.withUnsafeBytes { src in
                        for y in (row * 64)..<(row * 64 + 32) {
                            let off = (y * width + col * 64) * 4
                            dst.baseAddress!.advanced(by: off).copyMemory(from: src.baseAddress! + off, byteCount: 32 * 4)
                        }
                    }
                }
            }
        }
        h.encodeFrame(dirtyRects: [DirtyRect(x: 0, y: 0, width: width, height: height)])
        h.run(untilUS: h.now + 50_000)
    }

    /// Tiles whose REVEAL went with the abandoned stream are unrevealed again at the skip
    /// (`overlayUnrevealed`, INV-3), before the new generation's first frame — with or without
    /// selective claims — and that frame claims them.
    @Test(arguments: [true, false])
    func abandonedRevealsAreUnrevealedAtTheSkip(selective: Bool) {
        var rng = SplitMix64(seed: 7430)
        let encoders = Encoders()
        let h = Self.session(skip: true, encoders: encoders, selective: selective)
        let grid = TileGrid(width: Self.width, height: Self.height)
        let rightTiles = (0..<grid.count).filter { Self.right.contains($0 % grid.cols) }
        Self.animate(h, &rng, forUS: 1_500_000)
        Self.revealIntoTheStall(h, &rng)
        #expect(rightTiles.allSatisfy { h.viewer.tileShowsVideo($0) }, "setup: the right half on video")
        encoders.holdFrames = true
        let reveals = h.host.stats.overlayHandoffReveals
        let skipped = Self.stallThen(h, &rng) { h.host.stats.videoGenerationSkips > 0 }
        #expect(skipped, "setup: the stall's skip")
        #expect(h.host.stats.overlayHandoffReveals - reveals >= rightTiles.count, "setup: revealed in the stall")
        guard skipped, let replacement = encoders.made.last else { return }
        #expect(h.host.regionEncoder === replacement && !h.host.regionStartSent, "setup: its first frame not out")
        let unmarked = rightTiles.filter { !h.host.overlayUnrevealed[$0] }
        #expect(unmarked.isEmpty, "abandoned REVEALs not unrevealed at the skip: \(unmarked)")
        #expect(h.host.stats.videoGenerationSkipReclaims >= rightTiles.count)
        encoders.holdFrames = false
        replacement.flush()
        #expect(h.host.regionStartSent, "setup: the new generation's first frame went")
        let unclaimed = rightTiles.filter { !h.host.videoShown[$0] }
        #expect(unclaimed.isEmpty, "not claimed by the new generation: \(unclaimed)")
        Self.animate(h, &rng, forUS: 300_000)
        Self.still(h)
        #expect(h.canvasMatchesFrame())
    }

    /// The region dissolves after the skip, before the new generation's first frame went: a tile
    /// whose REVEAL went with the old stream, changed under the video at the dissolve (so not
    /// revealed by its STOP) and back before its repaint went, is still repainted
    /// (`reclaimOverlaidTile`): it doesn't keep the old generation's video.
    @Test(arguments: [true, false])
    func aDissolveBeforeTheNewGenerationsFirstFrameRepaintsThem(selective: Bool) {
        var rng = SplitMix64(seed: 7431)
        let encoders = Encoders()
        let h = Self.session(skip: true, encoders: encoders, selective: selective)
        Self.animate(h, &rng, forUS: 1_500_000)
        Self.revealIntoTheStall(h, &rng)
        encoders.holdFrames = true
        let skipped = Self.stallThen(h, &rng) { h.host.stats.videoGenerationSkips > 0 }
        #expect(skipped && !h.host.regionStartSent, "setup: the skip, its first frame not out")
        // One right tile changes under the video, the region dissolves, the tile changes back.
        let tile = Self.right.lowerBound
        let original = h.frame.tightTile(tile)
        h.frame.fillRect(x: tile * 64, y: 0, w: 32, h: 32, &rng)
        let rect = DirtyRect(x: tile * 64, y: 0, width: 64, height: 64)
        h.encodeFrame(dirtyRects: [rect])
        h.run(untilUS: h.now + 1_000)
        #expect(h.host.activeVideoRegionCount == 1, "setup: still the region")
        let reverts = h.host.stats.overlayRevertRepaints
        h.host.videoSuppressed = true
        #expect(h.host.activeVideoRegionCount == 0, "setup: dissolved")
        #expect(h.viewer.tileShowsVideo(tile), "setup: on video at the Viewer")
        h.frame.bytes.withUnsafeMutableBytes { dst in
            original.withUnsafeBytes { src in
                for y in 0..<64 {
                    dst.baseAddress!.advanced(by: (y * Self.width + tile * 64) * 4)
                        .copyMemory(from: src.baseAddress! + y * 64 * 4, byteCount: 64 * 4)
                }
            }
        }
        h.encodeFrame(dirtyRects: [rect])
        h.run(untilUS: h.now + 50_000)
        #expect(h.host.stats.overlayRevertRepaints > reverts, "the reverted tile went out again")
        Self.still(h)
        #expect(!h.viewer.tileShowsVideo(tile), "the tile kept the old generation's video")
        #expect(canvasTile(h.viewer, tile) == h.frame.tightTile(tile))
        #expect(h.canvasMatchesFrame())
    }

    /// A 4:4:4 region keeps its chroma across a skip: the new encoder is asked for 4:4:4 before
    /// its start, and `regionChroma` says what it took — refused, 4:2:0 (`encoderRefused`), with
    /// `onVideoCodecChanged` again for the status line. (`regionChroma` set by hand stands in for
    /// a region formed 4:4:4: `HEVC444Tests` covers the formation.)
    @Test(arguments: [true, false])
    func aSkipKeepsTheRegionsChroma(accepts: Bool) {
        var rng = SplitMix64(seed: 7432)
        let encoders = Encoders()
        encoders.accepts444 = accepts
        let h = Self.session(skip: true, encoders: encoders)
        Self.animate(h, &rng, forUS: 1_500_000)
        #expect(h.host.activeVideoRegionCount == 1, "setup: the strip's region")
        h.host.regionChroma = .full
        var changes: [UInt8?] = []
        h.host.onVideoCodecChanged = { changes.append($0) }
        let skipped = Self.stallThen(h, &rng) { h.host.stats.videoGenerationSkips > 0 }
        #expect(skipped, "setup: the stall's skip")
        guard skipped, let replacement = h.host.regionEncoder as? GatedEncoder else { return }
        #expect(replacement.asked444 == true && replacement.askedBeforeStart, "asked for 4:4:4 before its start")
        #expect(h.host.regionChroma == (accepts ? .full : .encoderRefused))
        #expect(h.host.regionChroma.isFull == replacement.chroma444Active)
        #expect(changes == (accepts ? [] : [MockVideoEncoder.mockCodecID]), "the status line hears of a change")
    }

    // MARK: - An encoder that can't run beside its replacement (Wave 7.4B review)

    /// Glass Act's AV1 (`HybridRegionEncoder`) as a skip meets it: the process's one encoder,
    /// which each `start` takes over (`Shared.claim`), and a stream that lost it delivers nothing
    /// (an empty frame a submit). `shares` false: each encoder has its own, as VideoToolbox's
    /// and libaom's do.
    final class OneEncoder {
        let shares: Bool
        private(set) var owner = 0
        private var tokens = 0
        private(set) var made: [OwnedEncoder] = []

        init(shares: Bool) { self.shares = shares }

        func make(_ codec: UInt8) -> OwnedEncoder {
            let e = OwnedEncoder(codecID: codec, process: self)
            made.append(e)
            return e
        }

        func claim() -> Int {
            tokens += 1
            owner = tokens
            return tokens
        }
    }

    final class OwnedEncoder: VideoRegionEncoder {
        let inner: MockVideoEncoder
        unowned let process: OneEncoder
        private(set) var token = 0
        private(set) var started = false
        private(set) var stopped = false
        /// Frames out, and deliveries empty because a later start took the encoder.
        private(set) var frames = 0
        private(set) var lost = 0

        init(codecID: UInt8, process: OneEncoder) {
            inner = MockVideoEncoder(codecID: codecID)
            self.process = process
        }

        var codecID: UInt8 { inner.codecID }
        var supportsConcurrentReplacement: Bool { !process.shares }
        var owns: Bool { !process.shares || process.owner == token }

        func start(width: Int, height: Int, onFrame: @escaping ([UInt8], Bool, [UInt8]?) -> Void) -> Bool {
            token = process.claim()
            started = inner.start(width: width, height: height) { [weak self] data, sync, config in
                guard let self, self.owns else {
                    self?.lost += 1
                    return onFrame([], false, nil)
                }
                self.frames += 1
                onFrame(data, sync, config)
            }
            return started
        }

        func encode(bgra: UnsafeRawBufferPointer, forceSync: Bool, timeUS: UInt64) {
            inner.encode(bgra: bgra, forceSync: forceSync, timeUS: timeUS)
        }

        /// (As Glass Act's AV1: stopping doesn't give the encoder back to the stream it was taken from.)
        func stop() {
            stopped = true
            inner.stop()
        }
    }

    /// A region on an encoder that can't run beside its replacement (Glass Act's AV1) is never
    /// skipped. Its replacement's start would take the encoder from the region's stream, and a
    /// skip that then didn't happen (here a transport whose restarts are spent, as QUIC's 16 a
    /// connection) would leave the region delivering nothing until it dissolved. With encoders
    /// of their own (`shares` false) the same stall does ask for a replacement, the transport
    /// refuses, and the region's stream goes on as before.
    @Test(arguments: [true, false])
    func aRegionOnAnEncoderThatCantRunBesideItsReplacementIsNeverSkipped(shares: Bool) {
        var rng = SplitMix64(seed: 7433)
        let process = OneEncoder(shares: shares)
        let h = Self.session(skip: true, factory: { process.make($0) })
        Self.animate(h, &rng, forUS: 1_500_000)
        #expect(h.host.activeVideoRegionCount == 1, "setup: the strip's region")
        guard let region = h.host.regionEncoder as? OwnedEncoder else {
            Issue.record("setup: the region's encoder")
            return
        }
        #expect(region.supportsConcurrentReplacement == !shares)
        h.link.videoRestartsLeft = 0
        let (made, generation, dissolved, frames) = (process.made.count, h.host.regionGeneration,
                                                     h.host.stats.videoRegionsDissolved, region.frames)
        let asked = Self.stallThen(h, &rng) { process.made.count > made }
        Self.animate(h, &rng, forUS: 1_000_000)
        if shares {
            #expect(!asked && process.made.count == made, "no replacement made, so none started")
            #expect(h.host.stats.videoGenerationSkipsRefused == 0)
        } else {
            #expect(asked, "setup: the stall's skip came due and asked for a replacement")
            #expect(process.made.count == made + 1 && process.made.last!.started && process.made.last!.stopped,
                    "setup: started, then stopped at the refusal")
            #expect(h.host.stats.videoGenerationSkipsRefused == 1, "setup: the transport refused")
        }
        #expect(h.link.videoRestarts == 0 && h.host.stats.videoGenerationSkips == 0)
        #expect(region.lost == 0, "the region's stream lost the encoder to a replacement")
        #expect(region.frames > frames, "the region's stream went on after the stall")
        #expect(h.host.regionEncoder === region && h.host.regionGeneration == generation)
        #expect(h.host.activeVideoRegionCount == 1 && h.host.stats.videoRegionsDissolved == dissolved)
        Self.still(h)
        #expect(h.canvasMatchesFrame())
    }
}
