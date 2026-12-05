import Foundation
import Testing
@testable import GlassActCore
import GlassActTestSupport

/// The video encoder's stamp-gap cap (§4.6): on a link with room a frame is
/// stamped at most `HostEngine.videoPTSGapCapUS` past the last, so one after a
/// run of gate skips can't spend the whole run's bits; a thin link keeps
/// capture time, where frames seconds apart need their time's bits.
@Suite struct VideoPTSGapCapTests {
    /// Records every stamp-gap cap the host hands it.
    final class CapRecordingEncoder: VideoRegionEncoder {
        let inner = MockVideoEncoder(codecID: MockVideoEncoder.mockCodecID)
        var caps: [UInt64?] = []
        var codecID: UInt8 { inner.codecID }
        func start(width: Int, height: Int,
                   onFrame: @escaping ([UInt8], Bool, [UInt8]?) -> Void) -> Bool {
            inner.start(width: width, height: height, onFrame: onFrame)
        }
        func encode(bgra: UnsafeRawBufferPointer, forceSync: Bool, timeUS: UInt64) {
            inner.encode(bgra: bgra, forceSync: forceSync, timeUS: timeUS)
        }
        func setPTSGapCap(_ us: UInt64?) { caps.append(us) }
        func stop() { inner.stop() }
    }

    @Test func theCapFollowsTheLinksRoom() {
        let encoder = CapRecordingEncoder()
        var rng = SplitMix64(seed: 4402)
        let h = Harness(width: 1280, height: 640, video: true, encoderFactory: { _ in encoder })
        h.frame.fillRandom(&rng)
        h.encodeFrame() // pinned cold start: the region forms on the first frame
        h.run(untilUS: h.now + 100_000)
        #expect(h.host.activeVideoRegionCount == 1, "setup: pinned region")
        #expect(!h.host.linkRoom.hasRoom && encoder.caps.allSatisfy { $0 == nil },
                "before the link showed room: capture time (\(encoder.caps))")

        _ = h.host.linkRoom.noteSecond(deliveredBytesPerSecond: LinkRoomPolicy.roomyBitsPerSecond / 8,
                                      recentCapacityBytesPerSecond: 0, reports: 1)
        h.host.tick(nowUS: h.now)
        #expect(encoder.caps.last == .some(HostEngine.videoPTSGapCapUS), "room: the cap")
        #expect(h.host.stats.videoPTSGapCapOn == 1)
        let calls = encoder.caps.count
        h.host.tick(nowUS: h.now)
        #expect(encoder.caps.count == calls, "nothing moved: no call")

        for _ in 0..<LinkRoomPolicy.thinSeconds {
            _ = h.host.linkRoom.noteSecond(deliveredBytesPerSecond: LinkRoomPolicy.thinBitsPerSecond / 16,
                                          recentCapacityBytesPerSecond: LinkRoomPolicy.thinBitsPerSecond / 16, reports: 2)
        }
        #expect(!h.host.linkRoom.hasRoom, "setup: thin again")
        h.host.tick(nowUS: h.now)
        #expect(encoder.caps.last == .some(nil), "a thin link: capture time again")
    }

    /// A capped gap shortens that one frame's stamp step; the frames after it
    /// keep their real spacing (no catching up at the cap's pace), and stamps
    /// stay strictly increasing with or without the cap.
    @Test func aCappedGapLeavesTheFramesAfterItTheirSpacing() {
        var clock = VideoPTSClock()
        let first = clock.stamp(captureUS: 1_000_000), second = clock.stamp(captureUS: 2_000_000)
        #expect(first == 1_000_000 && second == 2_000_000, "no cap: capture time")

        clock.gapCapUS = 100_000
        var steps: [Int64] = []
        var last = clock.lastUS
        for capture in [UInt64(3_000_000), 3_033_000, 3_066_000, 3_099_000, 3_250_000, 3_283_000] {
            let us = clock.stamp(captureUS: capture)
            steps.append(us - last)
            last = us
        }
        #expect(steps == [100_000, 33_000, 33_000, 33_000, 100_000, 33_000],
                "each gap capped once; the cadence after it real (\(steps))")

        clock.gapCapUS = nil
        let before = clock.lastUS
        let uncapped = clock.stamp(captureUS: 4_283_000), repeated = clock.stamp(captureUS: 4_283_000)
        #expect(uncapped - before == 1_000_000 && uncapped < 4_283_000,
                "cap lifted: a gap's full time again, still behind capture time")
        #expect(repeated == uncapped + 1, "a repeated capture time still steps forward")
    }
}
