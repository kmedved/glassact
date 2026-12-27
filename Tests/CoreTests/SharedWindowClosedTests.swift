import Foundation
import Testing
import GlassActCore
import GlassActTransport
import GlassActWire

/// Single-window mode: when the shared window closes on the host, the
/// host tells the viewer the session is over (WINDOW_CONTROL endSession,
/// host → viewer) so it can show why instead of redialing.
@Suite struct SharedWindowClosedTests {
    @Test func hostEndingTheSessionReachesTheViewer() {
        let h = Harness(width: 320, height: 240)
        var reasons: [String] = []
        h.viewer.onHostEndedSession = { reasons.append($0) }
        h.host.sendSharedWindowClosed()
        h.run(untilUS: h.now + 100_000)
        #expect(reasons.count == 1)
        #expect(h.viewer.state == .running, "the viewer decides what to do; the engine doesn't fail")
    }

    /// A resize between two reads of one long message: the new engine hears it whole.
    @Test func aRebuiltEngineFinishesTheMessageItsPredecessorBegan() {
        let h = Harness(width: 320, height: 240)
        let bytes = Data(ControlMessage.darkoExtension(sub: 0xA2, body: [UInt8](repeating: 7, count: 5_000)).encoded())
        h.host.handleControl(bytes.prefix(1_200), nowUS: h.now)
        let next = HostEngine(width: 640, height: 480, transport: h.link.a, startFrameSeq: h.host.currentFrameSeq)
        var heard: [Int] = []
        next.onDarkoExtensionAt = { _, body, _ in heard.append(body.count) }
        next.continueSession(from: h.host)
        next.handleControl(Data(bytes.dropFirst(1_200)), nowUS: h.now)
        #expect(heard == [5_000])
    }
}
