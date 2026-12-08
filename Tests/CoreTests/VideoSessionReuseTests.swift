import Foundation
import Testing
import GlassActWire
@testable import GlassActCore
import GlassActTestSupport
import GlassActTransport
import VideoToolbox

/// darko-display Wave 10B, session reuse (an A/B: `HostEngine.videoSessionReuse`,
/// `RuntimeToggle.hostVideoSessionReuse`, off by default; §4.6 "Session reuse"): a quiet dissolve
/// parks the encoder, the next region of the same codec, size, scale and chroma restarts it, each
/// new stream on a forced IDR under a new generation with its parameter sets in VIDEO_START; an
/// encoder that reported an error is never reused, a reused stream whose first frame fails gets a
/// new encoder at once, and a parked one is let go after `videoSessionParkUS` unused.
@Suite struct VideoSessionReuseTests {
    /// A video session over the in-process link whose encoders are reusable mocks, counted.
    final class Rig {
        let h: Harness
        var rng: SplitMix64

        init(reuse: Bool, seed: UInt64) {
            rng = SplitMix64(seed: seed)
            h = Harness(width: 512, height: 256, video: true, encoderFactory: { codec in
                let e = MockVideoEncoder(codecID: codec)
                e.reusesSession = true
                return e
            })
            h.host.videoSessionReuse = reuse
            h.frame.fillRandom(&rng)
            h.encodeFrame() // the cold start's region
            h.run(untilUS: h.now + 50_000)
        }

        /// Still until the region's quiet limit dissolves it (from `tick`), then the repaint settles.
        func dissolveQuietly() {
            h.run(untilUS: h.now + 3_000_000)
            #expect(h.host.activeVideoRegionCount == 0, "setup: the region dissolved quietly")
            h.settle()
        }

        /// Whole-screen motion until a region forms (past the re-form guard).
        func formAgain() {
            let formed = h.host.stats.videoRegionsFormed
            for _ in 0..<8 where h.host.stats.videoRegionsFormed == formed {
                h.frame.fillRandom(&rng)
                h.encodeFrame()
                h.run(untilUS: h.now + 16_000)
            }
            #expect(h.host.activeVideoRegionCount == 1, "setup: a region formed again")
            h.run(untilUS: h.now + 50_000)
        }
    }

    @Test func offEveryRegionMakesItsOwnEncoder() {
        let rig = Rig(reuse: false, seed: 10_301)
        rig.dissolveQuietly()
        rig.formAgain()
        #expect(rig.h.host.stats.videoSessionsParked == 0 && rig.h.host.stats.videoSessionsReused == 0)
        #expect(rig.h.host.parkedEncoder == nil)
        #expect(rig.h.viewer.stats.videoStarts == 2)
    }

    /// The second region restarts the first one's encoder: a new generation's START with the
    /// parameter sets (the Viewer's decoder starts on them), its first frame a sync frame, and
    /// the picture exact once it settles.
    @Test func theNextRegionRestartsTheParkedSession() {
        let rig = Rig(reuse: true, seed: 10_302)
        let first = rig.h.host.regionGeneration
        let firstEncoder = rig.h.host.regionEncoder as? MockVideoEncoder
        rig.dissolveQuietly()
        #expect(rig.h.host.stats.videoSessionsParked == 1)
        #expect(rig.h.host.parkedEncoder != nil)
        #expect(firstEncoder?.parks == 1 && firstEncoder?.stopped == false, "parked, not stopped")
        rig.formAgain()
        #expect(rig.h.host.stats.videoSessionsReused == 1)
        #expect(rig.h.host.regionEncoder === firstEncoder && firstEncoder?.restarts == 1, "the same encoder, restarted")
        #expect(rig.h.host.parkedEncoder == nil)
        #expect(rig.h.host.regionGeneration != first, "a new generation")
        #expect(rig.h.viewer.stats.videoStarts == 2, "its VIDEO_START reached the Viewer, config and all")
        #expect(rig.h.viewer.stats.videoDecodeFailures == 0)
        #expect(rig.h.viewer.stats.videoFramesApplied > 1)
        rig.h.run(untilUS: rig.h.now + 3_000_000)
        #expect(rig.h.settle())
        #expect(rig.h.canvasMatchesFrame())
    }

    /// An encoder that reported an error mid-stream (it delivered again after) isn't parked.
    @Test func anEncoderThatFailedIsNeverReused() {
        let rig = Rig(reuse: true, seed: 10_303)
        guard let encoder = rig.h.host.regionEncoder as? MockVideoEncoder else {
            Issue.record("setup: the mock")
            return
        }
        encoder.failsNextEncodes = 1
        for _ in 0..<3 {
            rig.h.frame.fillRandom(&rig.rng)
            rig.h.encodeFrame()
            rig.h.run(untilUS: rig.h.now + 16_000)
        }
        #expect(encoder.encodeErrors == 1 && !encoder.canReuseSession)
        rig.dissolveQuietly()
        #expect(rig.h.host.stats.videoSessionsParked == 0 && rig.h.host.parkedEncoder == nil)
    }

    /// The parked session died (a sleep's `kVTInvalidSessionErr`): the reused stream's first frame
    /// fails, and a new encoder takes the region at once, under the same generation, its START
    /// and sync frame going instead.
    @Test func aReusedStreamWhoseFirstFrameFailsGetsANewEncoderAtOnce() {
        let rig = Rig(reuse: true, seed: 10_304)
        rig.dissolveQuietly()
        guard let parked = rig.h.host.parkedEncoder?.encoder as? MockVideoEncoder else {
            Issue.record("setup: parked")
            return
        }
        parked.failsNextEncodes = 1
        let failures = rig.h.host.stats.videoEncoderFailures
        rig.formAgain()
        #expect(rig.h.host.stats.videoSessionsReused == 1 && rig.h.host.stats.videoSessionReuseRecreated == 1)
        #expect(rig.h.host.regionEncoder !== parked, "a new encoder")
        #expect(rig.h.host.stats.videoEncoderFailures == failures, "no dissolve")
        #expect(rig.h.viewer.stats.videoStarts == 2 && rig.h.viewer.stats.videoDecodeFailures == 0)
        #expect(rig.h.host.activeVideoRegionCount == 1)
    }

    /// What the Viewer got: each START's generation, and whether the first frame after it was a sync
    /// frame (nil: none yet).
    static func streamOpenings(_ sent: [Data]) -> [(generation: UInt32, firstSync: Bool?)] {
        var deframer = VideoDeframer()
        for data in sent { deframer.append(data) }
        var openings: [(generation: UInt32, firstSync: Bool?)] = []
        while let event = deframer.next() {
            guard case let .message(message) = event else { continue }
            switch message {
            case let .start(_, generation, _, _, _, _, _, _):
                openings.append((generation, nil))
            case let .frame(_, generation, _, sync, _, _, _):
                if let last = openings.last, last.generation == generation, last.firstSync == nil {
                    openings[openings.count - 1].firstSync = sync
                }
            default:
                break
            }
        }
        return openings
    }

    /// The send gate refuses the restarted stream's first (forced) submit: the sync frame stays
    /// owed, so the next submit is forced too, and the stream the Viewer gets opens on a sync frame
    /// (a restarted session codes an unforced frame from the last stream's pictures).
    @Test func aReusedStreamOpensOnASyncFrameWhenTheGateRefusedItsFirst() {
        let rig = Rig(reuse: true, seed: 10_307)
        let h = rig.h
        var sent: [Data] = []
        let deliver = h.link.b.onVideo
        h.link.b.onVideo = { data in
            sent.append(data)
            deliver(data)
        }
        rig.dissolveQuietly()
        guard let parked = h.host.parkedEncoder?.encoder as? MockVideoEncoder else {
            Issue.record("setup: parked")
            return
        }
        h.link.heldVideoBacklogBytes = 1 << 30 // the gate refuses every frame
        let formed = h.host.stats.videoRegionsFormed
        let skips = h.host.stats.videoBacklogSkips
        for _ in 0..<8 where h.host.stats.videoRegionsFormed == formed {
            h.frame.fillRandom(&rig.rng)
            h.encodeFrame()
            h.run(untilUS: h.now + 16_000)
        }
        #expect(h.host.stats.videoSessionsReused == 1 && h.host.regionEncoder === parked, "setup: restarted")
        #expect(!h.host.regionStartSent && h.host.stats.videoBacklogSkips > skips, "setup: its first submit refused")
        #expect(parked.firstAfterRestartForced == nil, "nothing encoded yet")
        h.link.heldVideoBacklogBytes = 0
        h.frame.fillRandom(&rig.rng)
        h.encodeFrame()
        h.run(untilUS: h.now + 50_000)
        #expect(parked.firstAfterRestartForced == true, "the stream's first encode was forced")
        #expect(h.host.regionStartSent)
        let openings = Self.streamOpenings(sent)
        #expect(openings.count == 1 && openings.last?.generation == h.host.regionGeneration)
        #expect(openings.last?.firstSync == true, "the restarted stream opens on a sync frame")
        #expect(h.host.stats.videoSessionReuseRecreated == 0, "no first frame failed")
        #expect(h.viewer.stats.videoDecodeFailures == 0)
    }

    /// An encoder whose restarted stream's first frame comes back no sync frame (it didn't honour the
    /// forced one), its parameter sets with it: a failed delivery, never a START with it; a new
    /// encoder takes the region at once, under the same generation, and its sync frame opens the
    /// stream.
    @Test func aReusedStreamsFirstFrameThatIsNoSyncFrameIsRefused() {
        let rig = Rig(reuse: true, seed: 10_308)
        let h = rig.h
        var sent: [Data] = []
        let deliver = h.link.b.onVideo
        h.link.b.onVideo = { data in
            sent.append(data)
            deliver(data)
        }
        rig.dissolveQuietly()
        guard let parked = h.host.parkedEncoder?.encoder as? MockVideoEncoder else {
            Issue.record("setup: parked")
            return
        }
        parked.ignoresNextForceSync = true
        rig.formAgain()
        h.frame.fillRandom(&rig.rng)
        h.encodeFrame()
        h.run(untilUS: h.now + 50_000)
        #expect(h.host.stats.videoSessionsReused == 1, "setup: restarted")
        #expect(parked.firstAfterRestartForced == false, "setup: its first frame no sync frame")
        #expect(h.host.stats.videoSessionReuseRecreated == 1 && h.host.regionEncoder !== parked, "a new encoder")
        #expect(h.host.regionStartSent && h.host.activeVideoRegionCount == 1)
        let openings = Self.streamOpenings(sent)
        #expect(openings.count == 1 && openings.last?.generation == h.host.regionGeneration)
        #expect(openings.last?.firstSync == true, "the stream opens on a sync frame")
        #expect(h.viewer.stats.videoDecodeFailures == 0)
    }

    /// The parked stream's DataRateLimits are lifted on VideoToolbox's queue as it parks, never
    /// waited for (Astra: a stalled session would wedge the encode queue): a lift not answered yet,
    /// or one VideoToolbox refused, means no restart (the engine makes a new session) with the
    /// limit still known to be set; once a lift took, the stream restarts.
    @Test func aRestartNeverWaitsForTheBurstLimitLift() {
        let queue = DispatchQueue(label: "vt.reuse.lift.test")
        let encoder = VTHEVCRegionEncoder(callbackQueue: queue)
        #expect(queue.sync { encoder.start(width: 640, height: 360) { _, _, _ in } })
        queue.sync { encoder.setBitrateCap(1_000_000) }
        #expect(queue.sync { encoder.dataRateLimitsSet }, "setup: the stream's limit")
        // VideoToolbox stalls: the lift waits behind it, and the restart doesn't.
        let gate = DispatchSemaphore(value: 0)
        encoder.holdVTQueueForTests(gate)
        queue.sync { encoder.parkStream() }
        let start = DispatchTime.now().uptimeNanoseconds
        #expect(!queue.sync { encoder.restartStream { _, _, _ in } }, "not lifted yet: no restart")
        #expect(DispatchTime.now().uptimeNanoseconds - start < 100_000_000, "and no wait for it")
        gate.signal()
        encoder.drainVTQueueForTests()
        #expect(queue.sync { encoder.restartStream { _, _, _ in } }, "lifted: it restarts")
        #expect(!queue.sync { encoder.dataRateLimitsSet }, "lifted")
        // VideoToolbox refuses the next lift.
        queue.sync { encoder.setBitrateCap(500_000) }
        encoder.dataRateLimitsLiftStatusForTests = OSStatus(kVTParameterErr)
        queue.sync { encoder.parkStream() }
        encoder.drainVTQueueForTests()
        #expect(!queue.sync { encoder.restartStream { _, _, _ in } }, "the lift failed: no restart")
        #expect(queue.sync { encoder.dataRateLimitsSet }, "still set")
        // A new limit while parked is lifted again.
        encoder.dataRateLimitsLiftStatusForTests = nil
        queue.sync { encoder.setBitrateCap(300_000) }
        encoder.drainVTQueueForTests()
        #expect(queue.sync { encoder.restartStream { _, _, _ in } })
        queue.sync { encoder.stop() }
    }

    /// Unused for `videoSessionParkUS`, the parked encoder goes; a region of another size never
    /// takes it.
    @Test func aParkedSessionIsLetGoUnusedOrMismatched() {
        let rig = Rig(reuse: true, seed: 10_305)
        rig.dissolveQuietly()
        #expect(rig.h.host.parkedEncoder != nil)
        rig.h.run(untilUS: rig.h.now + HostEngine.videoSessionParkUS + 100_000)
        #expect(rig.h.host.parkedEncoder == nil && rig.h.host.stats.videoSessionsReleased == 1)

        let other = Rig(reuse: true, seed: 10_306)
        other.dissolveQuietly()
        guard let parked = other.h.host.parkedEncoder else {
            Issue.record("setup: parked")
            return
        }
        other.h.host.parkedEncoder = HostEngine.ParkedEncoder(encoder: parked.encoder, codec: parked.codec,
                                                              width: parked.width - 64, height: parked.height,
                                                              scale: parked.scale, chroma444: parked.chroma444,
                                                              sinceUS: parked.sinceUS)
        other.formAgain()
        #expect(other.h.host.stats.videoSessionsReused == 0, "another size: a new encoder")
        #expect(other.h.host.parkedEncoder == nil && other.h.host.stats.videoSessionsReleased == 1,
                "and the stale one let go")
    }

    /// The stamp clock of a restarted stream: one frame past the last stream's last stamp, then
    /// real spacing; no gap cap.
    @Test func aRestartedStreamsStampsRunOnFromTheLast() {
        var clock = VideoPTSClock()
        clock.gapCapUS = 70_000
        #expect(clock.stamp(captureUS: 1_000_000) == 1_000_000)
        #expect(clock.stamp(captureUS: 1_016_667) == 1_016_667)
        clock.restart(gapUS: VTHEVCRegionEncoder.restartStampGapUS)
        #expect(clock.gapCapUS == nil)
        #expect(clock.stamp(captureUS: 9_000_000) == 1_033_334, "the 8 s between regions isn't the IDR's budget")
        #expect(clock.stamp(captureUS: 9_016_667) == 1_050_001, "then the real spacing")
        #expect(clock.stamp(captureUS: 12_000_000) == 4_033_334, "no gap cap since")
    }

    /// VideoToolbox: a parked stream's frame in flight never delivers; the restarted stream's
    /// first frame is a sync frame with the parameter sets again; an encoder that never started
    /// can't be reused.
    @Test func theRealEncoderRestartsItsSession() {
        let queue = DispatchQueue(label: "vt.reuse.test")
        let encoder = VTHEVCRegionEncoder(callbackQueue: queue)
        #expect(!encoder.canReuseSession, "not started")
        let w = 640, h = 360
        let pixels = [UInt8](repeating: 0x80, count: w * h * 4)
        final class Got: @unchecked Sendable {
            let lock = NSLock()
            var first: [(Bool, Bool)] = [], second: [(Bool, Bool)] = []
        }
        let got = Got()
        let ok = queue.sync { encoder.start(width: w, height: h) { _, sync, config in
            got.lock.withLock { got.first.append((sync, config != nil)) }
        } }
        #expect(ok)
        queue.sync { pixels.withUnsafeBytes { encoder.encode(bgra: $0, forceSync: true, timeUS: 1_000_000) } }
        queue.sync { encoder.parkStream() } // before its delivery: dropped
        #expect(queue.sync { encoder.canReuseSession })
        queue.sync { encoder.setBitrateCap(1_000_000) } // (the parked stream's limit: a cap under the base)
        #expect(queue.sync { encoder.dataRateLimitsSet })
        encoder.drainVTQueueForTests() // its lift, asked for as it parked, has run (ticks pass first)
        let restarted = queue.sync { encoder.restartStream { _, sync, config in
            got.lock.withLock { got.second.append((sync, config != nil)) }
        } }
        #expect(restarted)
        #expect(!queue.sync { encoder.dataRateLimitsSet }, "the last stream's burst limit lifted")
        queue.sync { pixels.withUnsafeBytes { encoder.encode(bgra: $0, forceSync: true, timeUS: 5_000_000) } }
        let deadline = Date().addingTimeInterval(5)
        while got.lock.withLock({ got.second.isEmpty }) && Date() < deadline { Thread.sleep(forTimeInterval: 0.01) }
        queue.sync {}
        got.lock.withLock {
            #expect(got.second.count == 1)
            #expect(got.second.first?.0 == true && got.second.first?.1 == true, "an IDR with its parameter sets")
            #expect(got.first.isEmpty, "the parked stream's frame never delivered")
        }
        queue.sync { encoder.stop() }
    }
}
