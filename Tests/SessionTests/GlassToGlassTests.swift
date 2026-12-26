@testable import GlassActSession
import Testing

/// Glass-to-glass latency samples: a frame's capture time rides the Host's clock and its present
/// the Viewer's, so a sample needs the PING-derived offset between them. Until the engine has one
/// the controller drops samples (with none, a sample was the two Macs' clock difference: the window
/// title read "593806874 ms latency" for a session's first second or two).
struct GlassToGlassTests {
    @Test func samplesMoveTheCaptureOntoTheViewersClock() {
        // the Viewer's clock 6.9 days ahead of the Host's
        let offset: Int64 = 593_806_763_800
        let captured: [UInt64] = [1_000_000, 1_010_000]
        let presented = UInt64(1_030_000 + offset)
        #expect(ViewerController.glassToGlassUS(captureTimestampsUS: captured, presentedUS: presented,
                                                hostClockOffsetUS: offset) == [30_000, 20_000])
    }

    @Test func aCaptureTheOffsetPutsAfterThePresentIsZero() {
        // (the offset is a minimum over PINGs: off by up to a one-way delay)
        #expect(ViewerController.glassToGlassUS(captureTimestampsUS: [5_000], presentedUS: 4_000,
                                                hostClockOffsetUS: 0) == [0])
    }

    @Test func aHostClockAheadOfTheViewersGivesANegativeOffset() {
        let offset: Int64 = -2_000_000_000
        let presented = UInt64(Int64(3_000_000_000) + offset + 25_000)
        #expect(ViewerController.glassToGlassUS(captureTimestampsUS: [3_000_000_000], presentedUS: presented,
                                                hostClockOffsetUS: offset) == [25_000])
    }

    /// A 15 ms pipeline over a 35 ms one-way link: with the PINGs' offset (that delay in it) the sample
    /// is the pipeline's alone, with the true one the network counts too.
    @Test func theTrueOffsetCountsTheNetworksBaseline() {
        let clocks: Int64 = 8_000_000
        let presented = UInt64(1_000_000 + clocks + 35_000 + 15_000)
        #expect(ViewerController.glassToGlassUS(captureTimestampsUS: [1_000_000], presentedUS: presented,
                                                hostClockOffsetUS: clocks + 35_000) == [15_000])
        #expect(ViewerController.glassToGlassUS(captureTimestampsUS: [1_000_000], presentedUS: presented,
                                                hostClockOffsetUS: clocks) == [50_000])
    }
}

/// The stats line's input fields (`InputWaits`).
struct InputWaitsTests {
    @Test func theFieldsCoverOneIntervalAndAnIdleOneHasNone() {
        let waits = InputWaits()
        #expect(waits.takeFields() == nil)
        for ms: UInt64 in 1...20 {
            waits.note(enqueuedUS: 1_000, dequeuedUS: 1_000 + ms * 1_000, sentUS: 1_000 + ms * 1_000 + 40)
        }
        #expect(waits.takeFields()
            == "in_q_n=20 in_q_p50_ms=11.00 in_q_p95_ms=20.00 in_q_max_ms=20.00 in_send_p95_ms=0.04")
        #expect(waits.takeFields() == nil, "taken")
        waits.note(enqueuedUS: 9_000, dequeuedUS: 8_000, sentUS: 7_000)
        #expect(waits.takeFields()
            == "in_q_n=1 in_q_p50_ms=0.00 in_q_p95_ms=0.00 in_q_max_ms=0.00 in_send_p95_ms=0.00")
    }
}
