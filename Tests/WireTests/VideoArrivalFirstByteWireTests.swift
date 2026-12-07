import Testing
import GlassActWire

/// Wave 9.1's caps bit (§3.8, §4.9), pinned with the released fixtures' suite (§12): bit 29,
/// apart from every other, carried in HELLO's and HELLO_OK's caps as any bit is. VIDEO_ARRIVAL's
/// bytes are unchanged (`ForwardOWDTests.videoArrivalRoundTripsAndIsAForkType` pins them).
extension WireCompatTests {
    @Test func videoArrivalFirstByteIsPinned() {
        #expect(WireCaps.videoArrivalFirstByte == 1 << 29)
        #expect(0x0E71 & WireCaps.videoArrivalFirstByte == 0 && 0x0011 & WireCaps.videoArrivalFirstByte == 0)
        for bit in [WireCaps.videoHEVC, WireCaps.videoAV1, WireCaps.deliveryReports, WireCaps.smoothnessPreference,
                    WireCaps.cursor, WireCaps.geometryFinal, WireCaps.windowList, WireCaps.videoAV1GlassAct,
                    WireCaps.videoReducedFrames, WireCaps.logUpload, WireCaps.virtualDisplay, WireCaps.agentControl,
                    WireCaps.hostDisplaySize, WireCaps.videoArrivalReports, WireCaps.videoHEVC444,
                    WireCaps.scrollPhases, WireCaps.earlyGeometry, WireCaps.displayList] {
            #expect(bit & WireCaps.videoArrivalFirstByte == 0)
        }
        // The released fixtures' HELLO and HELLO_OK with bits 25 and 29 added: only the caps
        // word's top byte moves (0x22, little-endian last).
        let caps = WireCaps.videoArrivalReports | WireCaps.videoArrivalFirstByte
        let hello = ControlMessage.hello(ver: 4, width: 2940, height: 1912, tileSize: 64, pixfmt: 1, caps: 0x0E71 | caps)
        #expect(hello.encoded() == Self.bytes("010b047c0b78074001710e0022"))
        let ok = ControlMessage.helloOK(ver: 4, caps: 0x0011 | caps, geoMode: 4, geoWidth: 1470, geoHeight: 956, geoScale: 2)
        #expect(ok.encoded() == Self.bytes("020b041100002204be05bc0302"))
        var d = ControlDeframer()
        d.append(hello.encoded() + ok.encoded())
        #expect(d.next() == .message(hello))
        #expect(d.next() == .message(ok))
    }
}
