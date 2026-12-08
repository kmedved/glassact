import Foundation
import Testing
@testable import GlassActCore
import GlassActTestSupport
import GlassActTransport

/// darko-display Wave 10B, Wi-Fi typing over video (an A/B: `HostEngine.videoBurstBound`,
/// `RuntimeToggle.hostVideoBurstBound`, off by default): HEVC bounds its bursts with no link cap
/// too, and the LAN headroom unlock's encoder side (80 Mbit/s, frame-QP 27) goes only to a region
/// with large sustained motion.
@Suite struct VideoBurstBoundTests {
    /// The windows: capped as before (1.5 × over 1 s); uncapped none, or 1.5 × over 100 ms bounded.
    @Test func dataRateLimitsBoundUncappedBurstsPer100ms() {
        let capped = VTHEVCRegionEncoder.dataRateLimits(rate: 8_000_000, capped: true, boundsUncapped: false)
        #expect(capped?.bytes == 1_500_000 && capped?.seconds == 1.0)
        #expect(VTHEVCRegionEncoder.dataRateLimits(rate: 8_000_000, capped: true, boundsUncapped: true)?.seconds == 1.0,
                "a link cap keeps its 1 s window")
        #expect(VTHEVCRegionEncoder.dataRateLimits(rate: 36_000_000, capped: false, boundsUncapped: false) == nil,
                "off: an average alone, as before")
        let bounded = VTHEVCRegionEncoder.dataRateLimits(rate: 36_000_000, capped: false, boundsUncapped: true)
        #expect(bounded?.bytes == 675_000 && bounded?.seconds == 0.1, "1.5 × 36 Mbit/s / 8 / 10 bytes per 0.1 s")
    }

    /// The real encoder starts and codes under the 100 ms window with no cap.
    @Test func theRealEncoderTakesTheWindow() {
        let encoder = VTHEVCRegionEncoder(callbackQueue: DispatchQueue(label: "vt.burstbound.test"))
        encoder.boundsUncappedBursts = true
        #expect(encoder.start(width: 640, height: 360) { _, _, _ in })
        encoder.setBitrateCap(nil)
        encoder.setBitrateCap(4_000_000)
        encoder.setBitrateCap(nil)
        encoder.stop()
    }

    /// The share: time-weighted over half a second, on at a half with two large changes within
    /// it (one redraw, after a pause or not, never unlocks), off under 35 %; a still window
    /// expires the evidence.
    @Test func largeMotionFollowsTheShareWithHysteresis() {
        let (host, _) = makeRunningHost(width: 640, height: 640) // 100 tiles
        host.regionTileBox = (0, 0, 9, 9)
        host.videoBurstBound = true
        var now: UInt64 = 1_000_000
        host.noteRegionMotion(changedTiles: 100, nowUS: now)
        #expect(!host.largeMotion && host.regionMotionShare == 1.0, "one large change isn't sustained motion")
        now += 16_667
        host.noteRegionMotion(changedTiles: 100, nowUS: now)
        #expect(host.largeMotion, "the second within the window is")
        for _ in 0..<60 { // a quarter of the screen at 60 fps: a second
            now += 16_667
            host.noteRegionMotion(changedTiles: 25, nowUS: now)
        }
        #expect(!host.largeMotion, "a window's worth of a quarter: off")
        for _ in 0..<10 {
            now += 16_667
            host.noteRegionMotion(changedTiles: 45, nowUS: now)
        }
        #expect(!host.largeMotion, "45 % isn't a half")
        now += 2_000_000 // a pause, then a full-screen redraw
        host.noteRegionMotion(changedTiles: 100, nowUS: now)
        #expect(!host.largeMotion, "one redraw after a pause doesn't unlock")
        now += 16_667
        host.noteRegionMotion(changedTiles: 100, nowUS: now)
        #expect(host.largeMotion, "a scroll's second capture does")
        now += 16_667
        host.noteRegionMotion(changedTiles: 40, nowUS: now)
        #expect(host.largeMotion, "hysteresis: 40 % keeps it")
        host.expireRegionMotion(nowUS: now + HostEngine.largeMotionWindowUS)
        #expect(host.largeMotion, "within the window: kept")
        host.expireRegionMotion(nowUS: now + HostEngine.largeMotionWindowUS + 1)
        #expect(!host.largeMotion && host.regionMotionShare == 0 && host.regionLargeChangeUS == 0,
                "still past the window: the evidence expired")
    }

    /// An encoder that notes the ceilings each forced (sync) frame was coded under.
    final class SyncCeilings: VideoRegionEncoder {
        let inner = MockVideoEncoder(codecID: MockVideoEncoder.mockCodecID)
        var ceiling: Int?, qp: Int?
        var syncs: [(ceiling: Int?, qp: Int?)] = []
        var codecID: UInt8 { inner.codecID }
        func start(width: Int, height: Int, onFrame: @escaping ([UInt8], Bool, [UInt8]?) -> Void) -> Bool {
            (ceiling, qp) = (nil, nil) // (a new session: the defaults)
            return inner.start(width: width, height: height, onFrame: onFrame)
        }
        func encode(bgra: UnsafeRawBufferPointer, forceSync: Bool, timeUS: UInt64) {
            if forceSync { syncs.append((ceiling, qp)) }
            inner.encode(bgra: bgra, forceSync: forceSync, timeUS: timeUS)
        }
        func setBitrateCeiling(_ bitsPerSecond: Int?) { ceiling = bitsPerSecond }
        func setMaxFrameQP(_ qp: Int?) { self.qp = qp }
        func stop() { inner.stop() }
    }

    /// The unlock earned by a whole-screen scroll doesn't outlive a still screen: the region
    /// dissolves, and the next region's sync frame codes under the normal ceilings, the rate
    /// controller's unlock still holding.
    @Test func aNewRegionsSyncFrameDoesntInheritAStaleUnlock() {
        var rng = SplitMix64(seed: 10_603)
        let encoder = SyncCeilings()
        let h = Harness(width: 512, height: 256, video: true, encoderFactory: { _ in encoder })
        h.host.lanHeadroomUnlock = true
        h.host.videoBurstBound = true
        func whole() {
            h.frame.fillRandom(&rng)
            h.encodeFrame()
            h.run(untilUS: h.now + 125_000)
        }
        whole()
        var frames = 0
        while h.host.stats.videoHeadroomOn == 0 && frames < 7 * 8 {
            whole()
            frames += 1
        }
        #expect(h.host.stats.videoHeadroomOn == 1 && h.host.largeMotion, "setup: unlocked by large motion")
        h.run(untilUS: h.now + 3_000_000)
        #expect(h.host.activeVideoRegionCount == 0, "setup: the still region dissolved")
        let formed = h.host.stats.videoRegionsFormed
        encoder.syncs.removeAll()
        for _ in 0..<6 where h.host.stats.videoRegionsFormed == formed { whole() } // (past the re-form guard)
        #expect(h.host.stats.videoRegionsFormed == formed + 1, "setup: a new region")
        #expect(h.host.videoRate.headroom, "setup: the rate controller's unlock still holds")
        #expect(!h.host.largeMotion && !h.host.headroomApplied)
        #expect(encoder.syncs.first?.ceiling == nil && encoder.syncs.first?.qp == nil,
                "its sync frame under the normal ceilings: \(encoder.syncs)")
    }

    /// Through the engine (the LAN headroom test's rig): whole-screen motion unlocks the encoder's
    /// side as before; motion on an eighth of the screen takes it back to the normal ceilings
    /// while the rate controller's unlock still holds, and whole-screen motion gives it back.
    @Test func theUnlockFollowsLargeMotion() {
        var rng = SplitMix64(seed: 10_601)
        let encoder = LANHeadroomTests.Recording()
        let h = Harness(width: 512, height: 256, video: true, encoderFactory: { _ in encoder })
        h.host.lanHeadroomUnlock = true
        h.host.videoBurstBound = true
        func whole() {
            h.frame.fillRandom(&rng)
            h.encodeFrame()
            h.run(untilUS: h.now + 125_000)
        }
        func small() { // tiles 0–3 of 32
            h.frame.fillRect(x: 0, y: 0, w: 256, h: 64, &rng)
            h.encodeFrame()
            h.run(untilUS: h.now + 125_000)
        }
        whole()
        var frames = 0
        while h.host.stats.videoHeadroomOn == 0 && frames < 7 * 8 {
            whole()
            frames += 1
        }
        #expect(h.host.activeVideoRegionCount == 1 && h.host.stats.videoRegionsDissolved == 0, "setup: one live region")
        #expect(h.host.stats.videoHeadroomOn == 1 && h.host.largeMotion)
        #expect(encoder.bitrateCeilings == [HostEngine.headroomBitrateCeiling])
        #expect(encoder.qpCeilings == [HostEngine.headroomMaxFrameQP])

        for _ in 0..<8 { small() }
        #expect(h.host.videoRate.headroom, "the rate controller's unlock still holds")
        #expect(!h.host.largeMotion)
        #expect(h.host.stats.videoHeadroomOff == 1 && h.host.stats.videoHeadroomWithheld == 1)
        #expect(encoder.bitrateCeilings == [HostEngine.headroomBitrateCeiling, nil], "the normal base")
        #expect(encoder.qpCeilings == [HostEngine.headroomMaxFrameQP, nil], "the default frame-QP ceiling")
        #expect(h.host.regionMaxFrameQP == nil)

        whole()
        whole()
        #expect(h.host.largeMotion && h.host.stats.videoHeadroomOn == 2)
        #expect(encoder.bitrateCeilings.last == HostEngine.headroomBitrateCeiling)
        #expect(h.host.regionMaxFrameQP == HostEngine.headroomMaxFrameQP)
    }

    /// Off: small motion keeps the unlock's encoder side, as before.
    @Test func offTheUnlockIgnoresTheMotionShare() {
        var rng = SplitMix64(seed: 10_602)
        let encoder = LANHeadroomTests.Recording()
        let h = Harness(width: 512, height: 256, video: true, encoderFactory: { _ in encoder })
        h.host.lanHeadroomUnlock = true
        h.host.videoBurstBound = false
        var frames = 0
        repeat {
            h.frame.fillRandom(&rng)
            h.encodeFrame()
            h.run(untilUS: h.now + 125_000)
            frames += 1
        } while h.host.stats.videoHeadroomOn == 0 && frames < 7 * 8 + 1
        #expect(h.host.stats.videoHeadroomOn == 1)
        for _ in 0..<8 {
            h.frame.fillRect(x: 0, y: 0, w: 256, h: 64, &rng)
            h.encodeFrame()
            h.run(untilUS: h.now + 125_000)
        }
        #expect(h.host.stats.videoHeadroomOff == 0 && h.host.stats.videoHeadroomWithheld == 0)
        #expect(h.host.regionMaxFrameQP == HostEngine.headroomMaxFrameQP)
    }
}
