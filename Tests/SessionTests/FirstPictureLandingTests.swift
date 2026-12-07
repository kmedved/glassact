import Foundation
import GlassActCore
@testable import GlassActSession
import GlassActTestSupport
import GlassActWire
import Testing

/// `first_picture` is the first frame on glass (darko-display Wave 10C-2 review): the Mac view
/// asks for the milestones as a present starts (`firstPictureCandidate`, which takes nothing) and
/// the frame takes them as it lands for the current presenter (`landFirstPicture`), so a GPU pass
/// that fails, or one for a presenter a resize replaced, leaves it for the next frame that shows.
struct FirstPictureLandingTests {
    /// A lossless record for tile 0, in two fragments.
    static func tile(_ engine: ViewerEngine) {
        let half = 64 * 64 * 2
        for frag in 0..<2 {
            var w = ByteWriter()
            DatagramHeader(frameSeq: 1, dgramIdx: 0, dgramCnt: 1, captureTimestampUS: 0).encode(into: &w)
            Datagram.appendRecord(opcode: Opcode.raw, tileIdx: 0, fragIdx: UInt8(frag), fragCnt: 2,
                                  payload: [UInt8](repeating: 0x7F, count: half), into: &w)
            engine.handleDatagram(Data(w.bytes), nowUS: 2_000)
        }
    }

    @Test func aPresentTakesTheFirstPictureOnlyWhenItsFrameLands() {
        let controller = ViewerController(host: "127.0.0.1", port: 9, fingerprint: "", identity: nil)
        let engine = controller.engine
        controller.queue.sync {
            #expect(controller.firstPictureCandidate() == nil, "no content yet")
            let hello = ControlMessage.hello(ver: WireVersion.current, width: 128, height: 64, tileSize: 64,
                                             pixfmt: PixelFormat.bgra8sRGB, caps: 0)
            engine.handleControl(Data(hello.encoded()), nowUS: 1_000)
            Self.tile(engine)
        }
        // A present starts (its candidate), and its frame never lands (a failed pass, a
        // replaced presenter): the next present's frame is still the first picture.
        let failed = controller.queue.sync { controller.firstPictureCandidate() }
        #expect(failed != nil && failed!.firstContentUS > 0, "setup: content applied")
        let next = controller.queue.sync { controller.firstPictureCandidate() }
        #expect(next != nil, "a candidate takes nothing")
        // That one lands: taken, once.
        #expect(controller.claimFirstPicture())
        #expect(!controller.claimFirstPicture(), "logged once")
        #expect(controller.queue.sync { controller.firstPictureCandidate() } == nil)
        #expect(controller.queue.sync { controller.takeFirstPicture() } == nil, "the queue's take sees it taken")
    }

    @Test func theQueuesTakeLeavesNothingToLand() {
        let controller = ViewerController(host: "127.0.0.1", port: 9, fingerprint: "", identity: nil)
        let engine = controller.engine
        let taken = controller.queue.sync {
            let hello = ControlMessage.hello(ver: WireVersion.current, width: 64, height: 64, tileSize: 64,
                                             pixfmt: PixelFormat.bgra8sRGB, caps: 0)
            engine.handleControl(Data(hello.encoded()), nowUS: 1_000)
            Self.tile(engine)
            return controller.takeFirstPicture()
        }
        #expect(taken != nil)
        #expect(!controller.claimFirstPicture(), "the iPad's take and the Mac's landing share the one line")
    }
}
