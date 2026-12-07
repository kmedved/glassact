import Foundation
import Testing
@testable import GlassActCore
import GlassActTestSupport
import GlassActTransport

/// The LAN headroom unlock (darko-display Wave 7.4, an A/B: `HostEngine.lanHeadroomUnlock`,
/// §4.9): on a clean link carrying video at `VideoRateController.maxRate`, the ceiling rises to
/// 80 Mbit/s, HEVC's base bitrate with it, and the frame-QP ceiling tightens to 27; the first
/// queue spike or pressure drops all three back at once, and each drop doubles the clean run the
/// next unlock needs.
@Suite struct LANHeadroomTests {
    static let tickUS: UInt64 = 16_667

    /// A controller drives windows of 60 Hz ticks, each handing `perTick` bytes.
    struct Drive {
        var c = VideoRateController()
        var now: UInt64 = 1_000_000

        init(enabled: Bool) {
            c.headroomUnlockEnabled = enabled
        }

        @discardableResult
        mutating func tick(handed: Int, backlog: Int = 0, queueUS: UInt64?, freshUS: UInt64? = nil) -> Bool {
            now += LANHeadroomTests.tickUS
            c.noteHanded(handed)
            return c.observe(nowUS: now, backlogBytes: backlog, networkQueueUS: queueUS, freshQueueUS: freshUS)
        }

        /// `windows` × 250 ms of app-limited sending at `bytesPerSecond`.
        mutating func windows(_ windows: Int, bytesPerSecond: Int, queueUS: UInt64?) {
            let perTick = bytesPerSecond / 60
            for _ in 0..<(windows * 15) { tick(handed: perTick, queueUS: queueUS) }
        }

        /// One backlogged window draining 5 MB/s: the link measured, the estimate at the ceiling.
        mutating func measureAtTheCeiling() {
            c.observe(nowUS: now, backlogBytes: 50_000, networkQueueUS: 5_000)
            for _ in 0..<16 { tick(handed: 83_333, backlog: 50_000, queueUS: 5_000) }
        }
    }

    /// Clean (a 5 ms queue), at the ceiling and in use: the unlock goes on after
    /// `headroomEnterWindowsMin` windows and the estimate grows past `maxRate`, never past
    /// `headroomMaxRate`. Not clean (a 20 ms standing queue — growth still probes under 30), not
    /// in use, or off: it never does, and the estimate stays at `maxRate`.
    @Test func raisesTheCeilingOnlyWhenClean() {
        var d = Drive(enabled: true)
        d.measureAtTheCeiling()
        #expect(d.c.rate == VideoRateController.maxRate && d.c.linkMeasurements == 1, "setup: measured at the ceiling")
        d.windows(VideoRateController.headroomEnterWindowsMin - 2, bytesPerSecond: 5_000_000, queueUS: 5_000)
        #expect(!d.c.headroom, "not before enough clean windows")
        d.windows(2, bytesPerSecond: 5_000_000, queueUS: 5_000)
        #expect(d.c.headroom && d.c.headroomEntries == 1)
        d.windows(40, bytesPerSecond: 9_000_000, queueUS: 5_000)
        #expect(d.c.headroom)
        #expect(d.c.rate > VideoRateController.maxRate, "the estimate grows past the normal ceiling")
        #expect(d.c.rate <= VideoRateController.headroomMaxRate)
        #expect((d.c.bitrateCap ?? 0) > VideoRateController.maxRate * 8)

        for (enabled, queueUS, bytesPerSecond) in [(true, UInt64(20_000), 5_000_000), (true, UInt64(5_000), 1_500_000),
                                                   (false, UInt64(5_000), 5_000_000)] {
            var n = Drive(enabled: enabled)
            n.measureAtTheCeiling()
            n.windows(60, bytesPerSecond: bytesPerSecond, queueUS: queueUS)
            #expect(!n.c.headroom && n.c.headroomEntries == 0,
                    "enabled \(enabled), queue \(queueUS / 1000) ms, \(bytesPerSecond * 8 / 1_000_000) Mbit/s: no unlock")
            #expect(n.c.rate <= VideoRateController.maxRate)
        }
    }

    /// One reading over 15 ms — mid-window, not at its end — ends the unlock on that `observe`:
    /// the estimate is back at `maxRate` at once, and the next unlock needs twice the clean run.
    @Test func aQueueSpikeDropsItBackAtOnce() {
        var d = Drive(enabled: true)
        d.measureAtTheCeiling()
        d.windows(VideoRateController.headroomEnterWindowsMin + 20, bytesPerSecond: 9_000_000, queueUS: 5_000)
        #expect(d.c.headroom && d.c.rate > VideoRateController.maxRate, "setup: unlocked, above the normal ceiling")
        let changed = d.tick(handed: 150_000, queueUS: 40_000)
        #expect(changed, "the rate changed: the engine re-applies the encoder's cap now")
        #expect(!d.c.headroom && d.c.headroomExits == 1)
        #expect(d.c.rate == VideoRateController.maxRate)
        #expect(d.c.headroomEnterWindows == 2 * VideoRateController.headroomEnterWindowsMin)

        // Hysteresis: the old clean run isn't enough any more; the doubled one is.
        d.windows(VideoRateController.headroomEnterWindowsMin + 1, bytesPerSecond: 9_000_000, queueUS: 5_000)
        #expect(!d.c.headroom, "not after the first run's length")
        d.windows(VideoRateController.headroomEnterWindowsMin, bytesPerSecond: 9_000_000, queueUS: 5_000)
        #expect(d.c.headroom && d.c.headroomEntries == 2)
    }

    /// Engine pressure, the send gate's backlog at its limit, and a raw reading past the jitter
    /// ceiling each end it at once. A spike the tile path's fastest datagram didn't see (Wi-Fi
    /// power save) doesn't.
    @Test func pressureAndBacklogEndItAJitterSpikeDoesNot() {
        func unlocked() -> Drive {
            var d = Drive(enabled: true)
            d.measureAtTheCeiling()
            d.windows(VideoRateController.headroomEnterWindowsMin + 4, bytesPerSecond: 9_000_000, queueUS: 5_000)
            #expect(d.c.headroom, "setup")
            return d
        }
        var p = unlocked()
        let ended = p.c.noteHeadroomPressure()
        #expect(ended)
        #expect(!p.c.headroom && p.c.rate <= VideoRateController.maxRate)
        let endedAgain = p.c.noteHeadroomPressure()
        #expect(!endedAgain, "nothing left to end")

        var b = unlocked()
        b.tick(handed: 150_000, backlog: b.c.queueLimitBytes, queueUS: 5_000)
        #expect(!b.c.headroom)

        var r = unlocked()
        r.c.notePathQueue(1_000, sampledAtUS: r.now)
        r.tick(handed: 150_000, queueUS: VideoRateController.jitterCeilingUS)
        #expect(!r.c.headroom, "past the jitter ceiling it is a queue, whatever the tile path says")

        var j = unlocked()
        j.c.notePathQueue(1_000, sampledAtUS: j.now)
        j.tick(handed: 150_000, queueUS: 40_000)
        #expect(j.c.headroom, "a radio's wake the tile path's fastest datagram didn't wait for")

        var off = VideoRateController()
        let offEnded = off.noteHeadroomPressure()
        #expect(!offEnded, "off: pressure notes nothing")
    }

    /// Records the base-bitrate and frame-QP ceilings the host asks for.
    final class Recording: VideoRegionEncoder {
        let inner = MockVideoEncoder(codecID: MockVideoEncoder.mockCodecID)
        var bitrateCeilings: [Int?] = []
        var qpCeilings: [Int?] = []
        var codecID: UInt8 { inner.codecID }
        func start(width: Int, height: Int, onFrame: @escaping ([UInt8], Bool, [UInt8]?) -> Void) -> Bool {
            inner.start(width: width, height: height, onFrame: onFrame)
        }
        func encode(bgra: UnsafeRawBufferPointer, forceSync: Bool, timeUS: UInt64) {
            inner.encode(bgra: bgra, forceSync: forceSync, timeUS: timeUS)
        }
        func setBitrateCeiling(_ bitsPerSecond: Int?) { bitrateCeilings.append(bitsPerSecond) }
        func setMaxFrameQP(_ qp: Int?) { qpCeilings.append(qp) }
        func stop() { inner.stop() }
    }

    /// Through the engine: an unmeasured clean link (the in-process one: no RTT, no backlog)
    /// ramps to uncapped, and the unlock goes on: the live encoder gets the 80 Mbit/s base and
    /// QP 27. A bottleneck that backs video up drops both back. Off, the encoder hears neither.
    /// (8 frames a second of a whole-screen random change: ~0.5 MB each, enough bytes a window
    /// for the ramp and the unlock, at an eighth of a 60 Hz run's mock encodes.)
    @Test(arguments: [true, false])
    func theEngineAppliesItAndDropsItBack(_ on: Bool) {
        var rng = SplitMix64(seed: 7401)
        let encoder = Recording()
        let h = Harness(width: 512, height: 256, video: true, encoderFactory: { _ in encoder })
        h.host.lanHeadroomUnlock = on
        func frame() {
            h.frame.fillRandom(&rng)
            h.encodeFrame()
            h.run(untilUS: h.now + 125_000)
        }
        frame()
        var frames = 0
        while h.host.stats.videoHeadroomOn == 0 && frames < 7 * 8 {
            frame()
            frames += 1
        }
        #expect(h.host.activeVideoRegionCount == 1 && h.host.stats.videoRegionsDissolved == 0, "setup: one live region")
        #expect(h.host.videoRate.startupCap == nil, "setup: the startup ramp ran to uncapped")
        guard on else {
            #expect(h.host.stats.videoHeadroomOn == 0 && !h.host.videoRate.headroom)
            #expect(encoder.bitrateCeilings.isEmpty && encoder.qpCeilings.isEmpty, "off: the encoder hears nothing")
            return
        }
        #expect(h.host.stats.videoHeadroomOn == 1)
        #expect(encoder.bitrateCeilings == [HostEngine.headroomBitrateCeiling])
        #expect(encoder.qpCeilings == [HostEngine.headroomMaxFrameQP])
        #expect(h.host.regionMaxFrameQP == HostEngine.headroomMaxFrameQP)

        h.link.bottleneck = InProcLink.Bottleneck(bytesPerSecond: 1_000_000, bufferBytes: 200_000)
        for _ in 0..<3 { frame() }
        #expect(h.host.stats.videoHeadroomOff == 1 && !h.host.videoRate.headroom)
        #expect(encoder.bitrateCeilings == [HostEngine.headroomBitrateCeiling, nil], "the normal base again")
        #expect(encoder.qpCeilings == [HostEngine.headroomMaxFrameQP, nil], "the default frame-QP ceiling again")
        #expect(h.host.regionMaxFrameQP == nil)
    }

    /// HEVC's base bitrate: 36 Mbit/s for 4K by default, 80 under the unlock's ceiling, back on
    /// nil; a small region keeps its pixel-scaled rate either way. The real encoder takes the
    /// change mid-session.
    @Test func hevcBaseBitrateFollowsTheCeiling() {
        #expect(VTHEVCRegionEncoder.baseBitrate(width: 3840, height: 2160, ceiling: nil) == 36_000_000)
        #expect(VTHEVCRegionEncoder.baseBitrate(width: 3840, height: 2160, ceiling: HostEngine.headroomBitrateCeiling)
                == 80_000_000)
        #expect(VTHEVCRegionEncoder.baseBitrate(width: 640, height: 360, ceiling: HostEngine.headroomBitrateCeiling)
                == 640 * 360 * 12)
        let encoder = VTHEVCRegionEncoder(callbackQueue: DispatchQueue(label: "vt.headroom.test"))
        encoder.setBitrateCeiling(HostEngine.headroomBitrateCeiling)  // before start: applied at start
        #expect(encoder.start(width: 3840, height: 2160) { _, _, _ in })
        #expect(encoder.baseBitrate == 80_000_000)
        encoder.setBitrateCeiling(nil)
        #expect(encoder.baseBitrate == 36_000_000)
        encoder.setBitrateCeiling(HostEngine.headroomBitrateCeiling)
        #expect(encoder.baseBitrate == 80_000_000)
        encoder.stop()
    }

    /// On by default since Wave 9 (live-proven in Build 8).
    @Test func theToggleIsAHostExperimentOnByDefault() {
        let toggle = RuntimeToggle.hostLANHeadroomUnlock
        #expect(toggle.defaultsKey == "glassact.host.lanHeadroomUnlock")
        #expect(toggle.environmentVariable == "GLASSACT_HOST_LAN_HEADROOM_UNLOCK")
        #expect(toggle.defaultOn)
        #expect(RuntimeToggle.hostExperiments.contains(toggle))
    }
}
