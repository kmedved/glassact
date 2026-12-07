import Foundation
import Testing
@testable import GlassActCore
import GlassActTransport
import GlassActWire

/// Wave 8.3 fast cold connect, the handshake (DESIGN §4.10): the viewer's EARLY_GEOMETRY, a
/// host that starts capture at it and HELLOs once, final; and every way back to the old flow.
/// `HostSim` is the Host app's part (`HostController`'s inbox, gate and first engine), driven
/// as the app drives it.
@Suite struct HandshakeFastColdConnectTests {
    typealias Geo = (mode: UInt8, widthPoints: Int, heightPoints: Int, scale: Int)

    static func messages(_ sent: [Data]) -> [ControlMessage] {
        var d = ControlDeframer()
        for chunk in sent { d.append(chunk) }
        var out: [ControlMessage] = []
        while let event = d.next() {
            if case let .message(m) = event { out.append(m) }
        }
        return out
    }

    static func hello(_ w: Int, _ h: Int, caps: UInt32) -> Data {
        Data(ControlMessage.hello(ver: WireVersion.current, width: UInt16(w), height: UInt16(h),
                                  tileSize: 64, pixfmt: PixelFormat.bgra8sRGB, caps: caps).encoded())
    }

    /// The Host app's part of the handshake, as `HostController` runs it on its encode queue.
    final class HostSim {
        let link: InProcLink
        let native: (w: Int, h: Int)
        let fast: Bool
        var inbox = EarlyControlInbox()
        var gate: EarlyGeometryGate
        var engine: HostEngine?
        var resizeRequests: [[Int]] = []
        /// Everything the viewer sent.
        var received: [Data] = []
        var notTaken: [EarlyGeometryHint] = []
        /// Settled geometry from an earlier session (the app's `geometrySettled`).
        var settled = false

        init(link: InProcLink, native: (w: Int, h: Int), fast: Bool = true) {
            self.link = link
            self.native = native
            self.fast = fast
            gate = EarlyGeometryGate(enabled: fast)
        }

        /// `.ready`: the invitation opens the control stream; the wait starts.
        func ready(nowUS: UInt64) {
            guard fast else { return }
            link.a.sendControl(Data(FastColdConnect.invitation.encoded()))
            gate.invitationSent(nowUS: nowUS, waitUS: FastColdConnect.hintWaitUS(smoothedRTTUS: nil))
        }

        /// `transport.onControl` → `earlyControl` until there's an engine.
        func control(_ data: Data, nowUS: UInt64) {
            received.append(data)
            if let engine {
                engine.handleControl(data, nowUS: nowUS)
                return
            }
            guard fast, let hint = inbox.receive(data), gate.takeHint(nowUS: nowUS) else { return }
            guard hint.isTaken else {
                notTaken.append(hint)
                gate.release()
                return
            }
            // `start(filter:)` with the hint: capture starts once, at the viewer's size; its
            // first frame (at that size) makes the engine, final, answering the hint.
            let size = (hint.widthPoints * hint.scale, hint.heightPoints * hint.scale)
            gate.applied(width: size.0, height: size.1, nowUS: nowUS)
            frame(size.0, size.1, nowUS: nowUS, caps: WireCaps.geometryFinal | WireCaps.earlyGeometry)
        }

        /// `drain`: capture's frame makes the first engine once the gate admits it.
        func frame(_ w: Int, _ h: Int, nowUS: UInt64, caps: UInt32? = nil) {
            guard engine == nil, gate.admits(width: w, height: h, nowUS: nowUS) else { return }
            let made = HostEngine(width: w, height: h, transport: link.a)
            made.extraHelloCaps = caps ?? (settled ? WireCaps.geometryFinal : 0)
            made.onResizeRequested = { [weak self] m, gw, gh, s in self?.resizeRequests.append([m, gw, gh, s]) }
            engine = made
            gate.engineMade()
            let early = inbox.takeBuffered()
            if !early.isEmpty { made.handleControl(Data(early), nowUS: nowUS) }
            made.start(nowUS: nowUS)
        }
    }

    /// Runs `link` to `untilUS` in 1 ms steps, ticking both engines; `each` runs every step.
    static func run(_ link: InProcLink, viewer: ViewerEngine, host: HostSim, untilUS: UInt64,
                    each: (UInt64) -> Void = { _ in }) {
        var t = link.nowUS
        while t < untilUS {
            t += 1_000
            link.advance(toUS: t)
            each(t)
            viewer.tick(nowUS: t)
            host.engine?.tick(nowUS: t)
        }
    }

    static func makeLink() -> InProcLink {
        var faults = FaultConfig()
        faults.latencyMinUS = 4_000 // a LAN's one-way delay
        faults.latencyMaxUS = 4_000
        return InProcLink(faults: faults)
    }

    // MARK: - The fast path

    /// Both ends on: the hint arrives before capture has a frame, the host's first (and only)
    /// HELLO is at the hinted size and final, and the viewer configures from it at once.
    @Test func aHintedColdConnectHellosOnce() {
        let link = Self.makeLink()
        let viewer = ViewerEngine(transport: link.b)
        let host = HostSim(link: link, native: (6016, 3384))
        link.a.onControl = { host.control($0, nowUS: link.nowUS) }
        link.b.onControl = { viewer.handleControl($0, nowUS: link.nowUS) }
        viewer.requestedGeometry = (GeometryMode.clientResolution, 1920, 1080, 2)
        viewer.sendsEarlyGeometry = true
        host.ready(nowUS: 0)
        Self.run(link, viewer: viewer, host: host, untilUS: 300_000) { t in
            // capture's frames at the display's own size, had it started there
            if t == 60_000 { host.frame(host.native.w, host.native.h, nowUS: t) }
        }
        #expect(viewer.milestones.hellos == 1)
        #expect(viewer.state == .running)
        #expect(viewer.grid?.width == 3840 && viewer.grid?.height == 2160)
        #expect(viewer.milestones.earlyGeometryField == "used")
        #expect(host.resizeRequests.isEmpty, "no geometry asked in HELLO_OK")
        #expect(host.engine?.state == .running)
        #expect(host.engine?.hellosSent == 1)
        #expect(host.engine?.viewerSentEarlyGeometry == true)
    }

    /// The viewer sends the hint once, ahead of any HELLO, as soon as it has a geometry, and
    /// never again: a later change rides HELLO_OK as before.
    @Test func theHintGoesOnceAheadOfTheHello() {
        let capture = CaptureTransport()
        let viewer = ViewerEngine(transport: capture)
        viewer.sendsEarlyGeometry = true
        #expect(capture.sentControl.isEmpty, "no geometry yet, no invitation: nothing")
        viewer.requestedGeometry = (GeometryMode.clientResolution, 1470, 956, 2)
        viewer.requestedGeometry = (GeometryMode.clientResolution, 1512, 982, 2)
        #expect(Self.messages(capture.sentControl)
                == [.earlyGeometry(mode: GeometryMode.clientResolution, width: 1470, height: 956, scale: 2)])
        // An older host (no `earlyGeometry` bit): today's flow, asking for what it wants now.
        viewer.handleControl(Self.hello(6016, 3384, caps: 0), nowUS: 1)
        #expect(Self.messages(capture.sentControl).last
                == .helloOK(ver: WireVersion.current, caps: WireCaps.cursor | WireCaps.hostDisplaySize | WireCaps.videoArrivalReports | WireCaps.earlyGeometry,
                            geoMode: GeometryMode.clientResolution, geoWidth: 1512, geoHeight: 982, geoScale: 2))
        #expect(viewer.state == .awaitingHello)
        #expect(viewer.milestones.earlyGeometryField == "sent")
        viewer.requestedGeometry = (GeometryMode.scale, 1, 1, 1)
        #expect(Self.messages(capture.sentControl).count == 2, "nothing after the first HELLO")
    }

    /// A viewer with no geometry (single-window mode) answers the invitation with mode 0, which
    /// the host doesn't start capture from: it stops waiting at once.
    @Test func anInvitationWithoutAGeometryIsAnsweredWithNone() {
        let capture = CaptureTransport()
        let viewer = ViewerEngine(transport: capture)
        viewer.sendsEarlyGeometry = true
        viewer.handleControl(Data(FastColdConnect.invitation.encoded()), nowUS: 5)
        viewer.handleControl(Data(FastColdConnect.invitation.encoded()), nowUS: 6)
        #expect(Self.messages(capture.sentControl) == [.earlyGeometry(mode: 0, width: 0, height: 0, scale: 0)])
        #expect(!EarlyGeometryHint(mode: 0, widthPoints: 0, heightPoints: 0, scale: 0).isTaken)

        // …and the host doesn't hold its HELLO for the wait.
        let link = Self.makeLink()
        let v = ViewerEngine(transport: link.b)
        let host = HostSim(link: link, native: (2048, 1152))
        link.a.onControl = { host.control($0, nowUS: link.nowUS) }
        link.b.onControl = { v.handleControl($0, nowUS: link.nowUS) }
        v.sendsEarlyGeometry = true
        host.ready(nowUS: 0)
        host.frame(2048, 1152, nowUS: 1_000) // held: the hint isn't in yet
        #expect(host.engine == nil)
        Self.run(link, viewer: v, host: host, untilUS: 20_000) { t in host.frame(2048, 1152, nowUS: t) }
        #expect(host.notTaken.count == 1)
        #expect(host.engine != nil, "made from the next frame, well before the 100 ms wait")
        #expect(v.state == .running)
    }

    // MARK: - Back to the old flow

    /// The hint no longer matches what the viewer wants by the HELLO that answers it: the viewer
    /// asks in HELLO_OK as if that HELLO weren't final, and the host applies it as before.
    @Test func aStaleHintFallsBackToHelloOK() {
        let link = Self.makeLink()
        let viewer = ViewerEngine(transport: link.b)
        let host = HostSim(link: link, native: (6016, 3384))
        link.a.onControl = { host.control($0, nowUS: link.nowUS) }
        link.b.onControl = { viewer.handleControl($0, nowUS: link.nowUS) }
        viewer.requestedGeometry = (GeometryMode.clientResolution, 1470, 956, 2)
        viewer.sendsEarlyGeometry = true
        viewer.requestedGeometry = (GeometryMode.scale, 1470, 956, 2) // changed its mind
        host.ready(nowUS: 0)
        Self.run(link, viewer: viewer, host: host, untilUS: 100_000)
        #expect(host.resizeRequests == [[Int(GeometryMode.scale), 1470, 956, 2]])
        #expect(viewer.state == .awaitingHello, "waits for the host's re-offer")
        #expect(viewer.milestones.earlyGeometryField == "stale")
    }

    /// A final HELLO that doesn't answer a hint (a geometry settled by an earlier session) is
    /// taken as it always was, whatever the viewer hinted.
    @Test func aFinalHelloWithoutTheBitStands() {
        let capture = CaptureTransport()
        let viewer = ViewerEngine(transport: capture)
        viewer.requestedGeometry = (GeometryMode.clientResolution, 1470, 956, 2)
        viewer.sendsEarlyGeometry = true
        viewer.requestedGeometry = (GeometryMode.scale, 1470, 956, 2)
        viewer.handleControl(Self.hello(3840, 2160, caps: WireCaps.geometryFinal), nowUS: 1)
        #expect(viewer.state == .running)
        #expect(Self.messages(capture.sentControl).last
                == .helloOK(ver: WireVersion.current, caps: WireCaps.cursor | WireCaps.hostDisplaySize | WireCaps.videoArrivalReports | WireCaps.earlyGeometry,
                            geoMode: 0, geoWidth: 0, geoHeight: 0, geoScale: 0))
        #expect(viewer.milestones.earlyGeometryField == "sent")
    }

    /// Off (the default), the viewer's handshake is byte for byte what it was: no hint, the
    /// invitation ignored, HELLO_OK's caps without the bit.
    @Test func offTheViewerHandshakeIsByteForByteAsBefore() {
        let capture = CaptureTransport()
        let viewer = ViewerEngine(transport: capture)
        viewer.requestedGeometry = (GeometryMode.clientResolution, 1470, 956, 2)
        viewer.handleControl(Data(FastColdConnect.invitation.encoded()), nowUS: 1)
        #expect(capture.sentControl.isEmpty)
        viewer.handleControl(Self.hello(6016, 3384, caps: 0), nowUS: 2)
        let expected = ControlMessage.helloOK(ver: WireVersion.current, caps: WireCaps.cursor | WireCaps.hostDisplaySize | WireCaps.videoArrivalReports,
                                              geoMode: GeometryMode.clientResolution, geoWidth: 1470, geoHeight: 956,
                                              geoScale: 2).encoded()
        #expect(capture.sentControl.map { [UInt8]($0) } == [expected])
        #expect(viewer.milestones.earlyGeometryField == "off")
    }

    /// A viewer without the hint (an older one, or one with it off) and a host with it on: the
    /// invitation is skipped, the host's wait runs out, and the session runs today's flow —
    /// a native HELLO, the geometry in HELLO_OK.
    @Test func anOlderViewerGetsTodaysFlowAfterTheWait() {
        let link = Self.makeLink()
        let viewer = ViewerEngine(transport: link.b)
        let host = HostSim(link: link, native: (6016, 3384))
        link.a.onControl = { host.control($0, nowUS: link.nowUS) }
        link.b.onControl = { viewer.handleControl($0, nowUS: link.nowUS) }
        viewer.requestedGeometry = (GeometryMode.clientResolution, 1920, 1080, 2)
        host.ready(nowUS: 0)
        var madeAt: UInt64 = 0
        Self.run(link, viewer: viewer, host: host, untilUS: 400_000) { t in
            if t >= 20_000, t % 16_000 == 0 { host.frame(6016, 3384, nowUS: t) }
            if madeAt == 0, host.engine != nil { madeAt = t }
        }
        #expect(madeAt >= FastColdConnect.hintWaitUS(smoothedRTTUS: nil), "held for the wait, then made")
        #expect(host.resizeRequests == [[Int(GeometryMode.clientResolution), 1920, 1080, 2]])
        #expect(host.engine?.grid.width == 6016)
        #expect(viewer.milestones.earlyGeometryField == "off")
        #expect(!Self.messages(host.received).contains { if case .earlyGeometry = $0 { true } else { false } },
                "nothing new on the wire from it")
    }

    /// A hint that reaches an engine came after its HELLO: it changes nothing there.
    @Test func aLateHintChangesNothingInTheEngine() {
        let capture = CaptureTransport()
        let host = HostEngine(width: 640, height: 480, transport: capture)
        var asked = false
        host.onResizeRequested = { _, _, _, _ in asked = true }
        host.start(nowUS: 0)
        let before = capture.sentControl.count
        host.handleControl(Data(ControlMessage.earlyGeometry(mode: 1, width: 1920, height: 1080, scale: 2).encoded()),
                           nowUS: 1_000)
        #expect(host.state == .helloSent)
        #expect(!asked)
        #expect(capture.sentControl.count == before)
        #expect(host.hellosSent == 1)
        // and the HELLO the app didn't mark carries no bit
        #expect(Self.messages(capture.sentControl).first.map {
            if case let .hello(_, _, _, _, _, caps) = $0 { caps & WireCaps.earlyGeometry == 0 } else { false }
        } == true)
    }

    /// `handshakeGeometryRequest`: what HELLO_OK asks, for every kind of first HELLO.
    @Test func theHelloOKRequest() {
        let want: Geo = (GeometryMode.clientResolution, 1470, 956, 2)
        let other: Geo = (GeometryMode.scale, 1470, 956, 2)
        func ask(_ want: Geo?, _ caps: UInt32, _ hint: Geo?) -> Geo? {
            ViewerEngine.handshakeGeometryRequest(want: want, hostCaps: caps, sentHint: hint)
        }
        #expect(ask(nil, 0, nil) == nil)
        #expect(ask(want, 0, nil).map { $0 == want } == true, "not final: ask")
        #expect(ask(want, WireCaps.geometryFinal, nil) == nil, "final: take it")
        #expect(ask(want, WireCaps.geometryFinal, other) == nil, "final, not an answer to the hint: take it")
        #expect(ask(want, WireCaps.geometryFinal | WireCaps.earlyGeometry, want) == nil, "answers the hint we still want")
        #expect(ask(want, WireCaps.geometryFinal | WireCaps.earlyGeometry, other).map { $0 == want } == true,
                "answers a hint we've moved on from: ask")
        #expect(ask(want, WireCaps.geometryFinal | WireCaps.earlyGeometry, nil) == nil, "no hint of ours: take it")
        let vd: Geo = (GeometryMode.virtualDisplay, 1470, 918, 2)
        #expect(ask(vd, 0, nil)?.mode == GeometryMode.clientResolution)
        #expect(ask(vd, WireCaps.virtualDisplay, nil)?.mode == GeometryMode.virtualDisplay)
    }
}
