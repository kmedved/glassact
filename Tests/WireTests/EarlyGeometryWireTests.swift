import Testing
import GlassActWire

/// EARLY_GEOMETRY (0xD1, Wave 8.3 fast cold connect, DESIGN §3.5, §15): the fork's allocation,
/// additive — a released peer skips it by its length — and parsed for structure only, so a newer
/// peer's mode can't latch the stream.
@Suite struct EarlyGeometryWireTests {
    @Test func roundTrips() {
        for m in [ControlMessage.earlyGeometry(mode: GeometryMode.clientResolution, width: 1470, height: 956, scale: 2),
                  .earlyGeometry(mode: GeometryMode.none, width: 0, height: 0, scale: 0),
                  .earlyGeometry(mode: 0xFF, width: 0xFFFF, height: 0xFFFF, scale: 0xFF)] {
            var d = ControlDeframer()
            d.append(m.encoded())
            #expect(d.next() == .message(m))
            #expect(d.next() == nil)
            #expect(!d.isMalformed)
        }
    }

    /// Type, varint length, then RESIZE's layout: mode u8, w u16, h u16, scale u8 (little-endian).
    @Test func bytesArePinned() {
        let m = ControlMessage.earlyGeometry(mode: GeometryMode.clientResolution, width: 1470, height: 956, scale: 2)
        #expect(m.tlvType == 0xD1)
        #expect(m.encoded() == [0xD1, 0x06, 0x01, 0xBE, 0x05, 0xBC, 0x03, 0x02])
        #expect(m.encodedForSend() == m.encoded())
        // The host's invitation: nothing in it.
        #expect(ControlMessage.earlyGeometry(mode: 0, width: 0, height: 0, scale: 0).encoded()
                == [0xD1, 0x06, 0, 0, 0, 0, 0, 0])
    }

    /// A known type: a short body is malformed and latches the stream (INV-6); appended bytes
    /// are a newer peer's fields, ignored (§3.5).
    @Test func aShortBodyIsMalformed() {
        #expect(ControlMessage.isKnownType(0xD1))
        #expect([UInt8](repeating: 1, count: 5).withUnsafeBytes { ControlMessage.parseBody(type: 0xD1, $0) } == nil)
        var d = ControlDeframer()
        d.append([0xD1, 0x05, 1, 2, 3, 4, 5])
        #expect(d.next() == nil)
        #expect(d.isMalformed)
        var longer = ControlDeframer()
        longer.append([0xD1, 0x07, 3, 0x80, 0x07, 0x38, 0x04, 1, 0xEE])
        #expect(longer.next() == .message(.earlyGeometry(mode: 3, width: 1920, height: 1080, scale: 1)))
    }

    /// What a released peer does with it: its parser knows only the stock types, so it skips
    /// 0xD1 by its declared length and reads on — the HELLO behind it included.
    @Test func aReleasedPeerSkipsIt() {
        var d = TLVDeframer<ReleasedControl>()
        d.append(ControlMessage.earlyGeometry(mode: 0, width: 0, height: 0, scale: 0).encoded())
        let hello = ControlMessage.hello(ver: 4, width: 3840, height: 2160, tileSize: 64, pixfmt: 1, caps: 0x21)
        d.append(hello.encoded())
        #expect(d.next() == .skippedUnknown(type: 0xD1))
        #expect(d.next() == .message(ReleasedControl(hello)))
        #expect(d.next() == nil)
        #expect(!d.isMalformed)
    }

    /// Never a stream preamble the viewer's transport demuxes on (video 0x56, the darko
    /// streams 0xDA and 0xDB), so the invitation opens the control stream like a HELLO does.
    @Test func theTypeIsNoStreamPreamble() {
        #expect(![UInt8(0x56), 0xDA, 0xDB].contains(ControlMessage.earlyGeometry(mode: 0, width: 0, height: 0, scale: 0).tlvType))
    }
}

/// Wave 8.3's wire, pinned with the released fixtures' suite (§3.8, §12).
extension WireCompatTests {
    @Test func earlyGeometryIsPinned() {
        #expect(WireCaps.earlyGeometry == 1 << 28)
        // a bit no released fixture, nor any other cap, uses
        #expect(0x0E71 & WireCaps.earlyGeometry == 0 && 0x0011 & WireCaps.earlyGeometry == 0)
        for bit in [WireCaps.videoHEVC, WireCaps.videoAV1, WireCaps.deliveryReports, WireCaps.smoothnessPreference,
                    WireCaps.cursor, WireCaps.geometryFinal, WireCaps.windowList, WireCaps.videoAV1GlassAct,
                    WireCaps.videoReducedFrames, WireCaps.logUpload, WireCaps.virtualDisplay, WireCaps.agentControl,
                    WireCaps.hostDisplaySize, WireCaps.displayList] {
            #expect(bit & WireCaps.earlyGeometry == 0)
        }
        #expect(ControlMessage.earlyGeometry(mode: 2, width: 1512, height: 982, scale: 2).encoded()
                == Self.bytes("d10602e805d60302"))
        // The HELLO and HELLO_OK that carry the bit keep their released layout.
        let hello = ControlMessage.hello(ver: 4, width: 3840, height: 2160, tileSize: 64, pixfmt: 1,
                                         caps: WireCaps.geometryFinal | WireCaps.earlyGeometry)
        #expect(hello.encoded() == Self.bytes("010b04000f7008400120000010"))
    }
}

/// The control family as released builds parse it: the stock types only.
private struct ReleasedControl: TLVMessage {
    let message: ControlMessage
    init(_ message: ControlMessage) { self.message = message }

    static func parseBody(type: UInt8, _ buf: UnsafeRawBufferPointer) -> ReleasedControl? {
        guard isKnownType(type) else { return nil }
        return ControlMessage.parseBody(type: type, buf).map(ReleasedControl.init)
    }

    static func isKnownType(_ t: UInt8) -> Bool {
        (0x01...0x1E).contains(t) || (0x60...0x62).contains(t)
    }

    static var maxBodyLength: UInt32 { ControlMessage.maxBodyLength }
}
