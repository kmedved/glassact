import Testing
import GlassActWire

/// DARKO_EXT (0xDA, DESIGN §15): the fork's one control type. Additive —
/// a stock peer skips it by its length — and parsed strictly here (INV-6).
@Suite struct DarkoWireTests {
    @Test func roundTrips() {
        for m in [ControlMessage.darkoExtension(sub: 2, body: [1, 0]),
                  .darkoExtension(sub: 0x11, body: []),
                  .darkoExtension(sub: 0xFF, body: [UInt8](repeating: 0xAB, count: 300))] {
            var d = ControlDeframer()
            d.append(m.encoded())
            #expect(d.next() == .message(m))
            #expect(d.next() == nil)
            #expect(!d.isMalformed)
        }
    }

    /// Type, varint length, sub-op, payload.
    @Test func bytesArePinned() {
        let m = ControlMessage.darkoExtension(sub: 2, body: [1, 0])
        #expect(m.tlvType == 0xDA)
        #expect(m.encoded() == [0xDA, 0x03, 0x02, 0x01, 0x00])
        #expect(m.encodedForSend() == [0xDA, 0x03, 0x02, 0x01, 0x00])
    }

    /// The sub-op is required: a body without it is malformed, and a known
    /// type with a malformed body latches the stream (INV-6).
    @Test func emptyBodyIsMalformed() {
        #expect(ControlMessage.isKnownType(0xDA))
        #expect([UInt8]().withUnsafeBytes { ControlMessage.parseBody(type: 0xDA, $0) } == nil)
        var d = ControlDeframer()
        d.append([0xDA, 0x00])
        #expect(d.next() == nil)
        #expect(d.isMalformed)
    }

    /// What a released peer does with it: its parser knows only the stock
    /// types, so it skips 0xDA by its declared length and reads on.
    @Test func stockPeerSkipsIt() {
        var d = TLVDeframer<StockControl>()
        d.append(ControlMessage.darkoExtension(sub: 1, body: [1, 0, 0, 0, 0, 1, 0, 1]).encoded())
        d.append(ControlMessage.ping(nonce: 7, tUS: 9).encoded())
        #expect(d.next() == .skippedUnknown(type: 0xDA))
        #expect(d.next() == .message(StockControl(ControlMessage.ping(nonce: 7, tUS: 9))))
        #expect(d.next() == nil)
        #expect(!d.isMalformed)
    }
}

/// The control family as released builds parse it: the stock types only.
private struct StockControl: TLVMessage {
    let message: ControlMessage
    init(_ message: ControlMessage) { self.message = message }

    static func parseBody(type: UInt8, _ buf: UnsafeRawBufferPointer) -> StockControl? {
        guard isKnownType(type) else { return nil }
        return ControlMessage.parseBody(type: type, buf).map(StockControl.init)
    }

    static func isKnownType(_ t: UInt8) -> Bool {
        (0x01...0x1E).contains(t) || (0x60...0x62).contains(t)
    }

    static var maxBodyLength: UInt32 { ControlMessage.maxBodyLength }
}
