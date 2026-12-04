import Foundation
import Testing
import GlassActCore
import GlassActTestSupport
import GlassActWire

/// DESIGN §15 — `HostEngine.onFilterInput`: the Host's one input boundary a
/// fork may guard (darko-display's input freshness lease). Nil passes every
/// input as upstream does; false drops one before `onInput` injects it.
@Suite struct DarkoInputFilterTests {
    private func openHost() -> HostEngine {
        let host = HostEngine(width: 128, height: 128, transport: CaptureTransport())
        host.start(nowUS: 0)
        let helloOK = ControlMessage.helloOK(ver: WireVersion.current, caps: 0, geoMode: 0,
                                             geoWidth: 0, geoHeight: 0, geoScale: 0)
        host.handleControl(Data(helloOK.encoded()), nowUS: 1_000)
        return host
    }

    private static let inputs: [ControlMessage] = [
        .input(kind: 1, x: 10, y: 20, a: 0, b: 0),
        .input(kind: 2, x: 10, y: 20, a: 1, b: 0),
        .input(kind: 3, x: 11, y: 21, a: 1, b: 0),
        .input(kind: 5 | InputFlags.agent, x: 55, y: 0, a: -7, b: 0),
        .input(kind: 7, x: 65_535, y: 3, a: Int32.min, b: Int32.max),
    ]

    @Test func nilFilterPassesEveryInput() {
        let host = openHost()
        var injected: [Int] = []
        host.onInput = { kind, _, _, _, _ in injected.append(kind) }
        for m in Self.inputs { host.handleControl(Data(m.encoded()), nowUS: 2_000) }
        #expect(injected == [1, 2, 3, 0x85, 7])
    }

    @Test func filterSeesWireValuesAndDropsBeforeOnInput() {
        let host = openHost()
        var seen: [[Int64]] = []
        var injected: [Int] = []
        host.onFilterInput = { kind, x, y, a, b in
            seen.append([Int64(kind), Int64(x), Int64(y), Int64(a), Int64(b)])
            return kind & InputFlags.kindMask != 2 && kind & InputFlags.kindMask != 5 // drop downs
        }
        host.onInput = { kind, _, _, _, _ in injected.append(kind) }
        for m in Self.inputs { host.handleControl(Data(m.encoded()), nowUS: 2_000) }
        #expect(seen == [[1, 10, 20, 0, 0], [2, 10, 20, 1, 0], [3, 11, 21, 1, 0], [0x85, 55, 0, -7, 0],
                         [7, 65_535, 3, Int64(Int32.min), Int64(Int32.max)]])
        #expect(injected == [1, 3, 7], "the dropped downs never reach onInput")
    }

    /// A Viewer's `allowWithPrefixExtension` puts DARKO_EXT and its input
    /// adjacent on the ordered control stream: the Host hears the extension
    /// first, so the filter judges the input by it.
    @Test func prefixExtensionIsHeardBeforeItsInput() {
        let host = openHost()
        var events: [String] = []
        var lease: UInt8 = 0
        host.onDarkoExtension = { sub, body in
            events.append("ext \(sub)")
            lease = body.first ?? 0
        }
        host.onFilterInput = { kind, _, _, _, _ in
            events.append("filter \(kind) lease \(lease)")
            return lease == 9
        }
        host.onInput = { kind, _, _, _, _ in events.append("inject \(kind)") }
        var bytes = ControlMessage.input(kind: 2, x: 1, y: 1, a: 1, b: 0).encoded() // no lease yet
        bytes += ControlMessage.darkoExtension(sub: 0x40, body: [9]).encoded()
        bytes += ControlMessage.input(kind: 2, x: 1, y: 1, a: 1, b: 0).encoded()
        host.handleControl(Data(bytes), nowUS: 2_000)
        #expect(events == ["filter 2 lease 0", "ext 64", "filter 2 lease 9", "inject 2"])
    }

    /// The `…At` hooks get each message's arrival (`handleControl`'s `nowUS`, the owner's stamp
    /// on the transport queue), not the time the engine queue reached it. Set, they're asked
    /// instead of the plain hooks; the plain ones are untouched when they're nil.
    @Test func timestampedHooksSeeArrivalAndReplaceThePlainOnes() {
        let host = openHost()
        var events: [String] = []
        host.onDarkoExtension = { sub, _ in events.append("plain ext \(sub)") }
        host.onFilterInput = { kind, _, _, _, _ in events.append("plain filter \(kind)"); return true }
        host.onDarkoExtensionAt = { sub, body, arrivedUS in events.append("ext \(sub) \(body) at \(arrivedUS)") }
        host.onFilterInputAt = { kind, x, _, _, _, arrivedUS in
            events.append("filter \(kind) x \(x) at \(arrivedUS)")
            return kind != 2
        }
        host.onInput = { kind, _, _, _, _ in events.append("inject \(kind)") }
        var bytes = ControlMessage.darkoExtension(sub: 0x40, body: [9]).encoded()
        bytes += ControlMessage.input(kind: 2, x: 4, y: 1, a: 1, b: 0).encoded()
        host.handleControl(Data(bytes), nowUS: 7_000)
        host.handleControl(Data(ControlMessage.input(kind: 3, x: 5, y: 1, a: 1, b: 0).encoded()), nowUS: 9_000)
        #expect(events == ["ext 64 [9] at 7000", "filter 2 x 4 at 7000", "filter 3 x 5 at 9000", "inject 3"])

        host.onDarkoExtensionAt = nil
        host.onFilterInputAt = nil
        events = []
        bytes = ControlMessage.darkoExtension(sub: 0x41, body: []).encoded()
        bytes += ControlMessage.input(kind: 2, x: 4, y: 1, a: 1, b: 0).encoded()
        host.handleControl(Data(bytes), nowUS: 11_000)
        #expect(events == ["plain ext 65", "plain filter 2", "inject 2"], "nil falls back to the plain hooks")
    }
}
