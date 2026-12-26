import Foundation
import GlassActTransport
import GlassActWire
import Testing
@testable import GlassActCore

/// The Viewer's estimate of the Host's clock from PINGs, for the latency telemetry: a minimum over the
/// last one to two minutes, and the network's baseline one-way delay told apart from the clocks'
/// offset by the transport's minimum RTT.
struct HostClockOffsetTests {
    /// A transport with an RTT of its own (QUIC's); `CaptureTransport` has none.
    final class RTTTransport: GlassActTransport {
        var maxDatagramSize = 1452
        var videoBacklogBytes: Int { 0 }
        var transportRTT: (smoothedUS: UInt64, minUS: UInt64)?
        func sendControl(_ data: Data) {}
        func sendDatagram(_ data: Data) {}
        func sendVideo(_ data: Data) {}
    }

    private static func viewer(_ transport: any GlassActTransport) -> ViewerEngine {
        let viewer = ViewerEngine(transport: transport)
        viewer.handleControl(Data(ControlMessage.hello(ver: WireVersion.current, width: 128, height: 64, tileSize: 64,
                                                       pixfmt: PixelFormat.bgra8sRGB, caps: 0).encoded()), nowUS: 0)
        return viewer
    }

    /// A PING sent at `hostUS` (the Host's clock), handed over at `nowUS` (the Viewer's).
    private static func ping(_ viewer: ViewerEngine, hostUS: UInt64, nowUS: UInt64) {
        viewer.handleControl(Data(ControlMessage.ping(nonce: 1, tUS: hostUS).encoded()), nowUS: nowUS)
    }

    @Test func theWindowKeepsTheLeastAndLetsItExpire() {
        var least = WindowedMinimum(windowUS: 60)
        #expect(least.value == nil)
        least.note(10, nowUS: 1_000)
        least.note(30, nowUS: 1_030)
        #expect(least.value == 10)
        least.note(30, nowUS: 1_060)
        #expect(least.value == 10, "the window before still counts")
        least.note(25, nowUS: 1_119)
        #expect(least.value == 10)
        least.note(40, nowUS: 1_120)
        #expect(least.value == 25, "10 is two windows old")
        least.note(50, nowUS: 1_240)
        #expect(least.value == 50, "nothing came for two windows: all of it is old")
        least.note(-5, nowUS: 1_241)
        #expect(least.value == -5)
    }

    /// Clocks that drift apart by 50 ppm: after an hour a lifetime minimum would be 180 ms off.
    @Test func theOffsetFollowsClockSkew() throws {
        let transport = RTTTransport()
        let viewer = Self.viewer(transport)
        #expect(viewer.hostClockOffsetEstimateUS == nil && viewer.hostClockTrueOffsetEstimateUS == nil)
        for second in 1...3_600 {
            let hostUS = UInt64(second) * 1_000_000
            let skewUS = hostUS / 20_000
            let jitterUS = UInt64(second % 7) * 3_000
            Self.ping(viewer, hostUS: hostUS, nowUS: hostUS + 5_000_000 + skewUS + 20_000 + jitterUS)
        }
        let trueOffset: Int64 = 5_000_000 + 180_000 + 20_000
        let estimate = try #require(viewer.hostClockOffsetEstimateUS)
        #expect(abs(estimate - trueOffset) <= 6_500, "within two windows' drift, jitter left out: \(estimate)")
    }

    /// A 70 ms round trip: the raw offset has the 35 ms one-way delay in it, the true one doesn't.
    @Test func theOneWayDelayIsToldApart() {
        let transport = RTTTransport()
        let viewer = Self.viewer(transport)
        Self.ping(viewer, hostUS: 1_000_000, nowUS: 9_035_000)
        #expect(viewer.hostClockOffsetEstimateUS == 8_035_000)
        #expect(viewer.hostClockMinOneWayEstimateUS == 0 && viewer.hostClockTrueOffsetEstimateUS == 8_035_000,
                "no RTT (loopback, or none yet): nothing to tell apart")
        transport.transportRTT = (90_000, 70_000)
        #expect(viewer.hostClockMinOneWayEstimateUS == 35_000)
        #expect(viewer.hostClockOffsetEstimateUS == 8_035_000)
        #expect(viewer.hostClockTrueOffsetEstimateUS == 8_000_000)
    }
}
