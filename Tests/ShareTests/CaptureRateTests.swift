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
        #expect(seconds(60, beatFix: true) == 0.015)
        #expect(seconds(30, beatFix: true) == 0.03)
        #expect(seconds(1, beatFix: true) == 1)
        #expect(seconds(60, beatFix: false) == 1.0 / 60)
        #expect(seconds(1, beatFix: false) == 1)
    }
}
