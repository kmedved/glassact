import Foundation
import Testing
@testable import GlassActCore
import GlassActTestSupport
import GlassActWire

/// Input → update latency (HostStats.inputUpdate*): from a key, click,
/// scroll or text arriving to the first update that leaves after it.
@Suite struct InputLatencyTests {
    private func input(_ host: HostEngine, kind: UInt8, at nowUS: UInt64) {
        host.handleControl(Data(ControlMessage.input(kind: kind, x: 10, y: 10, a: 0, b: 0).encoded()), nowUS: nowUS)
    }

    @Test func aKeyThenAnUpdateMeasuresTheGap() {
        var rng = SplitMix64(seed: 7301)
        let (host, _) = makeRunningHost(width: 256, height: 192)
        var frame = TestFrame(width: 256, height: 192)
        frame.fillRandom(&rng)
        frame.encode(host: host, dirtyRects: nil, nowUS: 10_000)
        input(host, kind: 5, at: 100_000) // keyDown
        frame.fillRect(x: 0, y: 0, w: 64, h: 64, &rng)
        frame.encode(host: host, dirtyRects: nil, nowUS: 140_000)
        #expect(host.stats.inputUpdateCount == 1)
        #expect(host.stats.inputUpdateUSSum == 40_000)
    }

    @Test func movesDontCountAndAnInputNothingFollowsIsDropped() {
        var rng = SplitMix64(seed: 7302)
        let (host, _) = makeRunningHost(width: 256, height: 192)
        var frame = TestFrame(width: 256, height: 192)
        frame.fillRandom(&rng)
        frame.encode(host: host, dirtyRects: nil, nowUS: 10_000)
        input(host, kind: 1, at: 100_000) // a move
        frame.fillRect(x: 0, y: 0, w: 64, h: 64, &rng)
        frame.encode(host: host, dirtyRects: nil, nowUS: 140_000)
        #expect(host.stats.inputUpdateCount == 0, "a move")
        input(host, kind: 5, at: 200_000)
        host.tick(nowUS: 200_000 + HostEngine.inputUpdateGiveUpUS + 1)
        frame.fillRect(x: 64, y: 0, w: 64, h: 64, &rng)
        frame.encode(host: host, dirtyRects: nil, nowUS: 200_000 + HostEngine.inputUpdateGiveUpUS + 10_000)
        #expect(host.stats.inputUpdateCount == 0, "nothing followed within the give-up time")
    }

    /// darko-display Wave 11: an engine that isn't running sends no input, plain or prefixed, and
    /// counts each (`inputsDroppedNotRunning`, the Viewer's `in_drop_not_running`); running, none.
    @Test func inputBeforeTheEngineRunsCountsAsDropped() {
        let capture = CaptureTransport()
        let viewer = ViewerEngine(transport: capture)
        #expect(viewer.state != .running)
        #expect(!viewer.sendInput(kind: 2, x: 1, y: 1, a: 1, b: 0))
        #expect(!viewer.sendInput(kind: 3, x: 1, y: 1, a: 1, b: 0, afterDarkoExtension: 0x21, body: [1]))
        #expect(viewer.stats.inputsDroppedNotRunning == 2 && capture.sentControl.isEmpty)
        let (running, _) = makeRunningViewer(width: 256, height: 192)
        #expect(running.sendInput(kind: 2, x: 1, y: 1, a: 1, b: 0))
        #expect(running.sendInput(kind: 3, x: 1, y: 1, a: 1, b: 0, afterDarkoExtension: 0x21, body: [1]))
        #expect(running.stats.inputsDroppedNotRunning == 0)
    }

    /// An input and the Darko extension that prefixes it go out as one
    /// control write (one transport send, so one flush and one packet), the
    /// prefix first; a prefix too big to send leaves the input to go alone.
    @Test func aPrefixedInputIsOneControlWrite() {
        let (viewer, capture) = makeRunningViewer(width: 256, height: 192)
        #expect(viewer.state == .running)
        let sends = capture.sentControl.count
        viewer.sendInput(kind: 4, x: 12, y: 34, a: 0x61, b: 1, afterDarkoExtension: 0x21, body: [1, 2, 3])
        #expect(capture.sentControl.count == sends + 1, "one write for the prefix and its input")
        let messages = controlMessages(Array(capture.sentControl[sends...]))
        #expect(messages.count == 2)
        if case let .darkoExtension(sub, body) = messages.first {
            #expect(sub == 0x21 && body == [1, 2, 3])
        } else {
            Issue.record("the prefix must come first: \(messages)")
        }
        if case let .input(kind, x, y, a, b) = messages.last {
            #expect(kind == 4 && x == 12 && y == 34 && a == 0x61 && b == 1)
        } else {
            Issue.record("the input must follow its prefix: \(messages)")
        }

        let oversize = [UInt8](repeating: 0, count: Int(ControlMessage.maxBodyLength) + 1)
        viewer.sendInput(kind: 4, x: 1, y: 1, a: 0x62, b: 1, afterDarkoExtension: 0x21, body: oversize)
        let alone = controlMessages([capture.sentControl.last!])
        #expect(capture.sentControl.count == sends + 2 && alone.count == 1)
        if case .input = alone.first {} else { Issue.record("an unsendable prefix leaves the input alone") }
    }
}
