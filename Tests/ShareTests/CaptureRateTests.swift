import CoreMedia
import Testing
@testable import GlassActShare

@Suite struct CaptureRateTests {
    /// From 30 fps up the interval is 0.9 of a frame, so a refresh a hair
    /// early isn't dropped; the occluded viewer's 1 fps stays exact.
    @Test func theCaptureIntervalLeavesRoomForAnEarlyRefresh() {
        func seconds(_ fps: Int, beatFix: Bool) -> Double {
            SCKCaptureStream.minimumFrameInterval(framesPerSecond: fps, beatFix: beatFix).seconds
        }
        #expect(seconds(120, beatFix: true) == 0.0075)
        #expect(seconds(60, beatFix: true) == 0.015)
        #expect(seconds(30, beatFix: true) == 0.03)
        #expect(seconds(1, beatFix: true) == 1)
        #expect(seconds(60, beatFix: false) == 1.0 / 60)
        #expect(seconds(1, beatFix: false) == 1)
    }

    /// 60 fps unless `GLASSACT_CAPTURE_FPS` says exactly 120.
    @Test func theRequestedRateIs60Or120() {
        #expect(CaptureRate.requested(from: "120") == 120)
        for value in [nil, "", "60", "90", "240", "fast"] { #expect(CaptureRate.requested(from: value) == 60) }
    }

    /// 120 fps only up to 3072 pixels wide: 4K, 5K and 6K captures stay at 60.
    @Test func wideCapturesStayAt60() {
        #expect([2940, 3072].map { CaptureRate.framesPerSecond(width: $0, requested: 120) } == [120, 120])
        #expect([3074, 3840, 5120, 6016].map { CaptureRate.framesPerSecond(width: $0, requested: 120) }
                == [60, 60, 60, 60])
        #expect(CaptureRate.framesPerSecond(width: 2940, requested: 60) == 60)
    }
}
