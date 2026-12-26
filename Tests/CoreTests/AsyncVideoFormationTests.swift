import Foundation
import GlassActTestSupport
import GlassActTransport
import GlassActWire
import Testing
@testable import GlassActCore

/// A region forming while its encoder starts off the engine's queue (`HostEngine.asyncRegionFormStart`,
/// §4.6 Formation), as VideoToolbox's does: tiles go on meanwhile, the region starts on the newest
/// frame once the encoder answers, and one that answers for nothing is stopped. The mocks everywhere
/// else answer inline, which forms the region within the tick.
@Suite struct AsyncVideoFormationTests {
    /// The starts not answered yet, and what became of the encoders.
    final class Log {
        var hold = true
        var refuse: Set<UInt8> = []
        var pending: [() -> Void] = []
        var syncStarts = 0
        var asyncStarts: [UInt8] = []
        var stopped = 0
        func answer() { pending.removeFirst()() }
    }

    /// The mock codec, its start answered when the test says so (`Log.pending`).
    final class DeferredEncoder: VideoRegionEncoder {
        private let mock: MockVideoEncoder
        private let log: Log
        init(codecID: UInt8, log: Log) {
            mock = MockVideoEncoder(codecID: codecID)
            self.log = log
        }
        var codecID: UInt8 { mock.codecID }
        func start(width: Int, height: Int, onFrame: @escaping ([UInt8], Bool, [UInt8]?) -> Void) -> Bool {
            log.syncStarts += 1
            return !log.refuse.contains(codecID) && mock.start(width: width, height: height, onFrame: onFrame)
        }
        func startAsync(width: Int, height: Int, onFrame: @escaping ([UInt8], Bool, [UInt8]?) -> Void,
                        completion: @escaping (Bool) -> Void) {
            log.asyncStarts.append(codecID)
            let ok = !log.refuse.contains(codecID) && mock.start(width: width, height: height, onFrame: onFrame)
            if log.hold { log.pending.append { completion(ok) } } else { completion(ok) }
        }
        func encode(bgra: UnsafeRawBufferPointer, forceSync: Bool, timeUS: UInt64) {
            mock.encode(bgra: bgra, forceSync: forceSync, timeUS: timeUS)
        }
        func stop() {
            log.stopped += 1
            mock.stop()
        }
    }

    static let (first, second) = (MockVideoEncoder.mockCodecID, MockVideoEncoder.mockAltCodecID)

    static func session(width: Int = 512, height: Int = 512, codecs: [UInt8] = [first], log: Log) -> Harness {
        let h = Harness(width: width, height: height, video: true, hostCodecs: codecs, viewerCodecs: codecs,
                        encoderFactory: { DeferredEncoder(codecID: $0, log: log) }, fastLink: true)
        h.host.twoTickVideoForm = false
        return h
    }

    /// Past a cold start whose region dissolved and settled; from here starts are held.
    static func settled(width: Int = 512, height: Int = 512, codecs: [UInt8] = [first], log: Log,
                        _ rng: inout SplitMix64) -> Harness {
        log.hold = false
        let h = session(width: width, height: height, codecs: codecs, log: log)
        h.frame.fillRandom(&rng)
        h.encodeFrame()
        #expect(h.settle() && h.canvasMatchesFrame(), "setup: settled")
        log.hold = true
        log.asyncStarts = []
        log.stopped = 0
        return h
    }

    static func full(_ h: Harness) -> [DirtyRect] {
        [DirtyRect(x: 0, y: 0, width: h.frame.width, height: h.frame.height)]
    }

    /// 36 tiles (≥ 32 form a region).
    static let box = DirtyRect(x: 64, y: 64, width: 384, height: 384)

    static func moveBox(_ h: Harness, _ rng: inout SplitMix64) {
        h.frame.fillRect(x: box.x, y: box.y, w: box.width, h: box.height, &rng)
        h.encodeFrame(dirtyRects: [box])
    }

    /// Every tile a new flat colour: a whole-screen change whose mock frame fits the wire (noise at this
    /// size is over a video message's limit, which dissolves the region).
    static func repaint(_ h: Harness, _ rng: inout SplitMix64) {
        let (width, cols) = (h.frame.width, (h.frame.width + 63) / 64)
        let colours = (0..<cols * ((h.frame.height + 63) / 64)).map { _ in UInt32(truncatingIfNeeded: rng.next()) }
        h.frame.bytes.withUnsafeMutableBytes { raw in
            let pixels = raw.bindMemory(to: UInt32.self)
            for i in 0..<pixels.count { pixels[i] = colours[i / width / 64 * cols + i % width / 64] }
        }
    }

    /// The region's pixels are the frame's (it covers all of it here).
    static func regionHoldsNewest(_ h: Harness) -> Bool {
        guard let pixels = h.host.regionPixels, pixels.count == h.frame.bytes.count else { return false }
        return h.frame.bytes.withUnsafeBytes { memcmp($0.baseAddress!, pixels.baseAddress!, pixels.count) == 0 }
    }

    /// Off (`GLASSACT_ASYNC_FORM_START=0`): `start`, within the tick.
    @Test func offStartsWithinTheTick() {
        let log = Log()
        var rng = SplitMix64(seed: 12_001)
        let h = Self.session(log: log)
        h.host.asyncRegionFormStart = false
        h.frame.fillRandom(&rng)
        h.encodeFrame()
        #expect(h.host.activeVideoRegionCount == 1 && log.syncStarts == 1 && log.asyncStarts.isEmpty)
        #expect(h.host.stats.videoColdStarts == 1 && h.host.stats.videoFormsAsync == 0)
        #expect(h.settle() && h.canvasMatchesFrame())
    }

    /// The first picture is the region's: nothing goes ahead of it, one encoder starts however many
    /// captures come meanwhile, and its first frame shows the last of them.
    @Test func theColdStartWaitsForItsEncoderAndShowsTheNewestFrame() {
        let log = Log()
        var rng = SplitMix64(seed: 12_002)
        let h = Self.session(log: log)
        let bytes = h.host.stats.bytesOut
        for _ in 0..<3 {
            h.frame.fillRandom(&rng)
            h.encodeFrame(dirtyRects: Self.full(h))
            #expect(h.host.stats.lastTickQualifiedTiles > 0, "still pending: the app keeps ticking a still screen")
        }
        #expect(log.asyncStarts == [Self.first] && log.syncStarts == 0, "one at a time")
        #expect(h.host.activeVideoRegionCount == 0 && h.host.regionTileBox == (0, 0, 0, 0))
        #expect(h.host.stats.bytesOut == bytes && h.host.stats.keyframesSent == 0, "no keyframe, no tiles")
        log.answer()
        #expect(h.host.activeVideoRegionCount == 1 && h.host.regionFormPrep == nil)
        #expect(h.host.stats.videoColdStarts == 1 && h.host.stats.videoFormsAsync == 1)
        #expect(h.host.stats.videoFramesSent == 1, "its first frame goes at once, no capture needed")
        #expect(Self.regionHoldsNewest(h))
        h.run(untilUS: h.now + 200_000)
        #expect(h.viewer.stats.videoFramesApplied == 1 && h.viewer.overlayVisibleTileCount == h.host.grid.count)
        #expect(h.settle() && h.canvasMatchesFrame())
    }

    /// An encoder that refuses late leaves the first picture to the lossless keyframe, on the next
    /// tick, without a new try ahead of it.
    @Test func aColdStartRefusedLateSendsTheKeyframe() {
        let log = Log()
        log.refuse = [Self.first]
        var rng = SplitMix64(seed: 12_003)
        let h = Self.session(log: log)
        h.frame.fillRect(x: 0, y: 0, w: 200, h: 200, &rng)
        h.encodeFrame()
        log.answer()
        #expect(h.host.activeVideoRegionCount == 0 && h.host.regionFormPrep == nil)
        h.encodeFrame()
        #expect(h.host.stats.keyframesSent == 1 && log.asyncStarts.count == 1)
        #expect(h.settle() && h.canvasMatchesFrame())
    }

    /// A codec whose encoder refuses late yields to the next, as one that refuses inline does.
    @Test func aCodecRefusedLateYieldsToTheNext() {
        let log = Log()
        log.refuse = [Self.first]
        var rng = SplitMix64(seed: 12_004)
        // (0x7E is AV1's stand-in: governed by the link's room, so ahead of it here)
        let h = Self.session(codecs: [Self.first, Self.second], log: log)
        h.host.linkRoom = LinkRoomPolicy()
        _ = h.host.linkRoom.noteSecond(deliveredBytesPerSecond: LinkRoomPolicy.roomyBitsPerSecond / 8,
                                      recentCapacityBytesPerSecond: 0, reports: 1)
        h.frame.fillRandom(&rng)
        h.encodeFrame()
        #expect(log.asyncStarts == [Self.first])
        log.answer()
        #expect(log.asyncStarts == [Self.first, Self.second] && h.host.regionFormPrep != nil)
        log.answer()
        #expect(h.host.activeVideoCodec == Self.second && h.host.stats.videoFramesSent == 1)
        #expect(h.settle() && h.canvasMatchesFrame())
    }

    /// Mid-session, while the encoder starts: the forming tick's tiles and small changes go as
    /// records, no second encoder starts, and the region (its motion over by then) starts on the
    /// newest frame with the still tiles left exact.
    @Test func tilesGoOnWhileTheEncoderStarts() {
        let log = Log()
        var rng = SplitMix64(seed: 12_005)
        let h = Self.settled(log: log, &rng)
        let formed = h.host.stats.videoRegionsFormed
        let tiles = h.host.stats.tilesSent
        Self.moveBox(h, &rng)
        #expect(log.asyncStarts.count == 1 && h.host.activeVideoRegionCount == 0)
        #expect(h.host.stats.tilesSent == tiles + 36, "the motion's tiles go as records")
        h.run(untilUS: h.now + 100_000)
        Self.moveBox(h, &rng)
        h.run(untilUS: h.now + 100_000)
        h.frame.fillRect(x: 0, y: 0, w: 64, h: 64, &rng)
        h.encodeFrame(dirtyRects: [DirtyRect(x: 0, y: 0, width: 64, height: 64)])
        #expect(h.host.stats.tilesSent == tiles + 73, "so does a keystroke's")
        #expect(log.asyncStarts.count == 1, "one at a time")
        #expect(h.host.stats.videoRegionsFormed == formed)
        log.answer()
        #expect(h.host.stats.videoRegionsFormed == formed + 1 && h.host.stats.videoFormsAsync == 1)
        #expect(Self.regionHoldsNewest(h), "the captures' dirty rects brought it up to the last one")
        #expect(h.host.stats.formationTilesLeftExact >= 27, "tiles that never moved stay exact")
        #expect(h.settle() && h.canvasMatchesFrame())
    }

    /// Large fresh churn (over `webpTileLimit`) waits for the region it forms instead of going out
    /// as LZ4 ahead of its first frame, and stops waiting for an encoder service that is slow.
    @Test func largeChurnWaitsForTheRegionButNotForLong() {
        for slow in [false, true] {
            let log = Log()
            var rng = SplitMix64(seed: 12_006)
            // 23 × 23 tiles
            let h = Self.settled(width: 1472, height: 1472, log: log, &rng)
            let tiles = h.host.stats.tilesSent
            for _ in 0..<2 {
                Self.repaint(h, &rng)
                h.encodeFrame(dirtyRects: Self.full(h))
                h.run(untilUS: h.now + 16_000)
            }
            #expect(h.host.regionFormPrep != nil && h.host.stats.tilesSent == tiles, "held")
            #expect(h.host.stats.lastTickQualifiedTiles == h.host.grid.count, "and still pending")
            if slow {
                h.run(untilUS: h.now + HostEngine.regionFormHoldUS)
                Self.repaint(h, &rng)
                h.encodeFrame(dirtyRects: Self.full(h))
                #expect(h.host.stats.tilesSent > tiles, "no longer: the tiles go")
            }
            log.answer()
            #expect(h.host.activeVideoRegionCount == 1)
            #expect(Self.regionHoldsNewest(h))
            #expect(h.settle() && h.canvasMatchesFrame(), "slow \(slow)")
        }
    }

    /// After a formation that found no encoder, large churn doesn't wait for the next try: with
    /// every try refused, the screen still gets through.
    @Test func largeChurnDoesNotWaitAfterARefusal() {
        let log = Log()
        var rng = SplitMix64(seed: 12_007)
        let h = Self.settled(width: 1472, height: 1472, log: log, &rng)
        log.refuse = [Self.first]
        Self.repaint(h, &rng)
        h.encodeFrame(dirtyRects: Self.full(h))
        log.answer()
        h.run(untilUS: h.now + 16_000)
        let tiles = h.host.stats.tilesSent
        Self.repaint(h, &rng)
        h.encodeFrame(dirtyRects: Self.full(h))
        #expect(log.asyncStarts.count == 2 && h.host.stats.tilesSent > tiles)
        log.refuse = []
        log.pending.removeAll()
        h.host.abandonRegionForm()
        log.hold = false
        #expect(h.settle() && h.canvasMatchesFrame())
    }

    enum End: CaseIterable { case videoHeldOff, streamReset, resized }

    /// A formation dropped before its encoder answers: the late one is stopped, nothing goes out,
    /// and a later one works.
    @Test(arguments: End.allCases)
    func aLateEncoderIsStopped(_ end: End) {
        let log = Log()
        var rng = SplitMix64(seed: 12_008)
        let h = Self.settled(log: log, &rng)
        Self.moveBox(h, &rng)
        #expect(log.pending.count == 1, "setup: the encoder is starting")
        let old = h.host
        switch end {
        case .videoHeldOff:
            h.host.videoSuppressed = true
            h.host.videoSuppressed = false
        case .streamReset: h.host.videoChannelReset()
        case .resized:
            log.hold = false
            h.reconfigure(width: 576, height: 512)
        }
        #expect(old.regionFormPrep == nil && old.stats.videoFormsAbandoned == 1)
        let (frames, stopped) = (old.stats.videoFramesSent, log.stopped)
        log.answer()
        #expect(log.stopped == stopped + 1 && old.activeVideoRegionCount == 0)
        #expect(old.stats.videoFramesSent == frames && old.stats.videoFormsAsync == 0)
        log.hold = false
        h.frame.fillRandom(&rng)
        #expect(h.settle() && h.canvasMatchesFrame())
    }

    /// An encoder that answers once its engine is gone is stopped too.
    @Test func anEncoderOutlivingItsEngineIsStopped() {
        let log = Log()
        let capture = CaptureTransport()
        var host: HostEngine? = HostEngine(width: 512, height: 512, transport: capture,
                                           videoEncoderFactory: { DeferredEncoder(codecID: $0, log: log) },
                                           videoCodecPreference: [Self.first])
        host!.start(nowUS: 0)
        host!.handleControl(Data(ControlMessage.helloOK(
            ver: WireVersion.current, caps: WireCaps.bit(forVideoCodec: Self.first),
            geoMode: 0, geoWidth: 0, geoHeight: 0, geoScale: 0).encoded()), nowUS: 1_000)
        TestFrame(width: 512, height: 512).encode(host: host!, nowUS: 2_000)
        #expect(log.pending.count == 1, "setup: the encoder is starting")
        host = nil
        log.answer()
        #expect(log.stopped == 1 && capture.sentVideo.isEmpty)
    }

    /// One that answers while the Viewer is paused (PAUSE_HINT) sends nothing then; on resume its
    /// first frame goes though the screen is still.
    @Test func aPausedViewerGetsTheRegionOnResume() {
        let log = Log()
        var rng = SplitMix64(seed: 12_009)
        let h = Self.settled(log: log, &rng)
        Self.moveBox(h, &rng)
        h.viewer.setContentPaused(true)
        h.run(untilUS: h.now + 100_000)
        #expect(h.host.contentPaused, "setup: paused")
        let frames = h.host.stats.videoFramesSent
        log.answer()
        h.run(untilUS: h.now + 500_000)
        #expect(h.host.activeVideoRegionCount == 1 && h.host.stats.videoFramesSent == frames)
        h.viewer.setContentPaused(false)
        h.run(untilUS: h.now + 400_000)
        #expect(h.host.stats.videoFramesSent == frames + 1)
        #expect(h.settle() && h.canvasMatchesFrame())
    }

    /// VideoToolbox itself, the engine on a queue as in the Host: the tick that wants the region
    /// returns with the encoder still starting, and the region forms and streams when it answers.
    @Test func videoToolboxStartsOffTheEnginesQueue() throws {
        let queue = DispatchQueue(label: "test.async.form")
        let capture = CaptureTransport()
        let host = HostEngine(width: 1024, height: 512, transport: capture,
                              videoEncoderFactory: { _ in VTHEVCRegionEncoder(callbackQueue: queue) },
                              videoCodecPreference: [VideoCodec.hevc])
        let framed = DispatchSemaphore(value: 0)
        host.onFirstVideoFrame = { _, _, _ in framed.signal() }
        var frame = TestFrame(width: 1024, height: 512)
        var rng = SplitMix64(seed: 12_010)
        frame.fillRandom(&rng)
        queue.sync {
            host.start(nowUS: 0)
            host.handleControl(Data(ControlMessage.helloOK(
                ver: WireVersion.current, caps: WireCaps.videoHEVC,
                geoMode: 0, geoWidth: 0, geoHeight: 0, geoScale: 0).encoded()), nowUS: 1_000)
            frame.encode(host: host, nowUS: 2_000)
            #expect(host.regionFormPrep != nil && host.activeVideoRegionCount == 0 && capture.sentVideo.isEmpty)
        }
        #expect(framed.wait(timeout: .now() + 5) == .success, "the region's first frame")
        queue.sync {
            #expect(host.activeVideoCodec == VideoCodec.hevc && host.regionFormPrep == nil)
            #expect(host.stats.videoFormsAsync == 1 && host.stats.videoColdStarts == 1)
            #expect(capture.sentVideo.count >= 2 && capture.sentDatagrams.isEmpty, "VIDEO_START and the frame")
            host.videoSuppressed = true // (stops the encoder)
        }
    }
}
