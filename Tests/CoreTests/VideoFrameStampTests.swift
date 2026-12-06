import Foundation
import Testing
import GlassActWire
@testable import GlassActCore
import GlassActTransport
import GlassActTestSupport

/// A VIDEO_FRAME carries the capture its pixels came from (§4.6). Encodes
/// are asynchronous: one delivered after a newer tick began was stamped
/// with that tick's capture (`currentCaptureUS` at delivery), which read an
/// encode-straddled frame as up to a tick younger in the Viewer's g2g.
@Suite struct VideoFrameStampTests {
    /// The mock codec's frames, held until `releaseOne()` (in order).
    final class HeldMockEncoder: VideoRegionEncoder {
        let codecID = MockVideoEncoder.mockCodecID
        let maxPendingFrames = 3
        private let inner = MockVideoEncoder()
        private var onFrame: (([UInt8], Bool, [UInt8]?) -> Void)?
        private var held: [(data: [UInt8], sync: Bool, config: [UInt8]?)] = []
        var heldCount: Int { held.count }

        func start(width: Int, height: Int, onFrame: @escaping ([UInt8], Bool, [UInt8]?) -> Void) -> Bool {
            self.onFrame = onFrame
            return inner.start(width: width, height: height) { [unowned self] data, sync, config in
                self.held.append((data, sync, config))
            }
        }

        func encode(bgra: UnsafeRawBufferPointer, forceSync: Bool, timeUS: UInt64) {
            inner.encode(bgra: bgra, forceSync: forceSync, timeUS: timeUS)
        }

        func releaseOne() {
            guard !held.isEmpty else { return }
            let frame = held.removeFirst()
            onFrame?(frame.data, frame.sync, frame.config)
        }

        func stop() { inner.stop() }
    }

    @Test func anEncodeDeliveredAfterNewerTicksCarriesItsOwnCapture() {
        var rng = SplitMix64(seed: 7401)
        let encoder = HeldMockEncoder()
        let h = Harness(width: 640, height: 384, video: true, encoderFactory: { _ in encoder })
        var sent: [Data] = []
        let deliver = h.link.b.onVideo
        h.link.b.onVideo = { data in
            sent.append(data)
            deliver(data)
        }
        // Three captures, each submitted before the one before it is delivered.
        var captures: [UInt64] = []
        h.frame.fillRandom(&rng)
        captures.append(h.now)
        h.encodeFrame() // the cold start forms the region and submits its sync frame
        #expect(h.host.activeVideoRegionCount == 1)
        for _ in 0..<2 {
            h.run(untilUS: h.now + 16_667)
            h.frame.fillRect(x: 0, y: 0, w: 640, h: 256, &rng)
            captures.append(h.now)
            h.encodeFrame()
        }
        #expect(encoder.heldCount == 3, "three frames waiting")
        for _ in 0..<3 { encoder.releaseOne() }
        h.run(untilUS: h.now + 5_000)

        var deframer = VideoDeframer()
        for data in sent { deframer.append(data) }
        var stamps: [UInt64] = []
        while let event = deframer.next() {
            if case let .message(.frame(_, _, _, _, captureUS, _, _)) = event { stamps.append(captureUS) }
        }
        #expect(stamps == captures, "frames stamped \(stamps), captured \(captures)")
        #expect(h.host.lastVideoFrameStages.captureUS == captures[2])
    }
}
