import Foundation
import Testing
@testable import GlassActCore
import GlassActTransport
import GlassActWire
import GlassActTestSupport

/// Wave 9.1 (§4.9): VIDEO_ARRIVAL stamps a frame's first byte (`WireCaps.videoArrivalFirstByte`),
/// so a frame's own serialization — its bytes over the path's rate — no longer reads as forward
/// queue, and only then does the forward one-way delay steer the video rate.
///
/// Live (Build 8, `B8_r7_w7_w8_full`, 4K full-screen scroll on Wi-Fi): last-byte stamps read
/// `fowd_q` 17–78 ms of 100–160 KB frames while the RTT queue read 3–12 ms with nothing in
/// flight, and the control cut the video from 15.3 to 0.6 Mbit/s at 2–7 fps.
@Suite struct ForwardOWDFirstByteTests {
    // MARK: - The Viewer's stamp

    /// A Viewer past a HELLO with `hostCaps`; `chunks` (each with its arrival time) of the video
    /// stream go in, then a tick at `tickUS` sends the newest frame's VIDEO_ARRIVAL.
    private func reports(hostCaps: UInt32, chunks: [([UInt8], UInt64)], resetAfter: Int? = nil,
                         tickUS: UInt64 = 1_000_000) -> [(captureUS: UInt64, arrivalUS: UInt64)] {
        let capture = CaptureTransport()
        let viewer = ViewerEngine(transport: capture)
        let hello = ControlMessage.hello(ver: WireVersion.current, width: 128, height: 128, tileSize: 64,
                                         pixfmt: PixelFormat.bgra8sRGB, caps: hostCaps)
        viewer.handleControl(Data(hello.encoded()), nowUS: 0)
        for (i, (bytes, atUS)) in chunks.enumerated() {
            viewer.handleVideo(Data(bytes), nowUS: atUS)
            if i == resetAfter { viewer.resetVideoStream() }
        }
        viewer.tick(nowUS: tickUS)
        return controlMessages(capture.sentControl).compactMap {
            if case let .videoArrival(captureUS, arrivalUS) = $0 { (captureUS, arrivalUS) } else { nil }
        }
    }

    private static func frame(captureUS: UInt64, bytes: Int = 3_000) -> [UInt8] {
        VideoMessage.frame(region: 0, generation: 1, seq: 9, sync: true, captureUS: captureUS, claims: .all,
                           data: [UInt8](repeating: 0x5A, count: bytes)).encodedForSend()!
    }

    static let firstByte = WireCaps.videoArrivalReports | WireCaps.videoArrivalFirstByte

    /// A frame split over three chunks: to a host that reads first bytes, its first chunk's time;
    /// to one that doesn't (an older host), its last chunk's, as before.
    @Test func theViewerStampsAFramesFirstByteForAHostThatReadsIt() {
        let f = Self.frame(captureUS: 4_242)
        let chunks = [(Array(f[0..<1_000]), UInt64(100_000)), (Array(f[1_000..<2_000]), 200_000),
                      (Array(f[2_000...]), 300_000)]
        let first = reports(hostCaps: Self.firstByte, chunks: chunks)
        #expect(first.count == 1 && first.first?.captureUS == 4_242)
        #expect(first.first?.arrivalUS == 100_000, "the first byte's chunk")
        let last = reports(hostCaps: WireCaps.videoArrivalReports, chunks: chunks)
        #expect(last.first?.arrivalUS == 300_000, "an older host: the last byte's, as before")
    }

    /// The next frame's first byte rides the chunk that ends the one before it (only its type
    /// byte, even); one that starts a chunk takes that chunk's time; a reset drops a partial
    /// message's start with its bytes.
    @Test func aFrameStartsInTheChunkThatCarriesItsFirstByte() {
        let a = Self.frame(captureUS: 1), b = Self.frame(captureUS: 2)
        // A whole and B's type byte at 100 ms, the rest of B at 200 ms.
        let shared = reports(hostCaps: Self.firstByte,
                             chunks: [(a + [b[0]], 100_000), (Array(b[1...]), 200_000)])
        #expect(shared.first?.captureUS == 2 && shared.first?.arrivalUS == 100_000)
        // B's header split mid-varint.
        let split = reports(hostCaps: Self.firstByte,
                            chunks: [(a + Array(b[0..<2]), 100_000), (Array(b[2...]), 200_000)])
        #expect(split.first?.captureUS == 2 && split.first?.arrivalUS == 100_000)
        // A spans the first two chunks, and B begins in the second: B began at 200 ms, not A's 100.
        let spans = reports(hostCaps: Self.firstByte,
                            chunks: [(Array(a[0..<1_000]), 100_000), (Array(a[1_000...]) + Array(b[0..<10]), 200_000),
                                     (Array(b[10...]), 300_000)])
        #expect(spans.first?.captureUS == 2 && spans.first?.arrivalUS == 200_000)
        // B starts its own chunk.
        let own = reports(hostCaps: Self.firstByte, chunks: [(a, 100_000), (b, 200_000)])
        #expect(own.first?.captureUS == 2 && own.first?.arrivalUS == 200_000)
        // Half of A, the stream reset, then B whole: B began at 200 ms, not at A's 100.
        let reset = reports(hostCaps: Self.firstByte,
                            chunks: [(Array(a[0..<1_500]), 100_000), (b, 200_000)], resetAfter: 0)
        #expect(reset.first?.captureUS == 2 && reset.first?.arrivalUS == 200_000)
    }

    // MARK: - The reading, over a link that serializes

    /// A Viewer behind a 40 Mbit/s bottleneck (2 ms each way) and a Host-side estimator fed by its
    /// VIDEO_ARRIVAL reports, which records each frame's queue reading as it's matched.
    final class ArrivalRig {
        let link: InProcLink
        let viewer: ViewerEngine
        var owd = ForwardOWDEstimator()
        var queueUS: [UInt64: UInt64] = [:]
        private var deframer = ControlDeframer()
        static let bytesPerSecond = 5_000_000

        init(hostCaps: UInt32) {
            var f = FaultConfig()
            f.latencyMinUS = 2_000
            f.latencyMaxUS = 2_000
            link = InProcLink(faults: f)
            link.bottleneck = .init(bytesPerSecond: Self.bytesPerSecond, bufferBytes: 4 << 20)
            viewer = ViewerEngine(transport: link.b)
            link.b.onVideo = { [unowned self] in self.viewer.handleVideo($0, nowUS: self.link.nowUS) }
            link.b.onControl = { [unowned self] in self.viewer.handleControl($0, nowUS: self.link.nowUS) }
            link.a.onControl = { [unowned self] data in
                self.deframer.append(data)
                while let event = self.deframer.next() {
                    guard case let .message(.videoArrival(captureUS, arrivalUS)) = event else { continue }
                    if self.owd.noteArrival(captureUS: captureUS, arrivalUS: arrivalUS, nowUS: self.link.nowUS) {
                        self.queueUS[captureUS] = self.owd.latestQueueUS
                    }
                }
            }
            link.a.sendControl(Data(ControlMessage.hello(ver: WireVersion.current, width: 128, height: 128,
                                                         tileSize: 64, pixfmt: PixelFormat.bgra8sRGB,
                                                         caps: hostCaps).encoded()))
            run(untilUS: 100_000)
        }

        func run(untilUS: UInt64) {
            while link.nowUS < untilUS {
                link.advance(toUS: link.nowUS + 1_000)
                viewer.tick(nowUS: link.nowUS)
            }
        }

        /// A FRAME of about `bytes`, handed now (its capture: now).
        func send(bytes: Int) {
            let capture = link.nowUS
            owd.noteSent(captureUS: capture, handedUS: link.nowUS)
            link.a.sendVideo(Data(ForwardOWDFirstByteTests.frame(captureUS: capture, bytes: bytes)))
        }

        /// Small frames every 60 ms (each reported): the baseline, the path with nothing queued.
        func baseline() {
            for _ in 0..<20 {
                send(bytes: 1_500)
                run(untilUS: link.nowUS + 60_000)
            }
        }
    }

    /// A 120 KB frame on an otherwise idle 40 Mbit/s link takes 24 ms to cross it. Stamped at its
    /// first byte it reads no queue (≤ 0.5 ms: under one packet's time); stamped at its last, the
    /// 24 ms of its own bytes read as queue — over the 15 ms cut band. A real queue — a 100 KB
    /// frame still in the bottleneck when the next is handed, 19 ms of it — reads its full depth
    /// (± 0.5 ms) at the first byte.
    @Test func aBigFrameOnAnIdleLinkReadsNoQueueButABacklogReadsItsDepth() {
        let rig = ArrivalRig(hostCaps: Self.firstByte)
        rig.baseline()
        let big = rig.link.nowUS
        rig.send(bytes: 120_000)
        rig.run(untilUS: rig.link.nowUS + 200_000)
        let idle = rig.queueUS[big]
        #expect(idle.map { $0 <= 500 } == true, "a big frame, idle link: \(String(describing: idle)) µs")

        rig.send(bytes: 100_000) // the backlog: a frame the link is still carrying…
        rig.run(untilUS: rig.link.nowUS + 1)
        let behind = rig.link.nowUS
        let depth = rig.link.bottleneckBacklogUS
        #expect(depth >= 18_500 && depth <= 19_500, "setup: 1 ms into 20 ms of backlog, \(depth) µs")
        rig.send(bytes: 120_000) // …when this one is handed
        rig.run(untilUS: rig.link.nowUS + 300_000)
        let queued = rig.queueUS[behind]
        #expect(queued.map { $0 + 500 >= depth && $0 <= depth + 500 } == true,
                "behind \(depth) µs of backlog: \(String(describing: queued)) µs")

        // The same, to a host that reads last bytes: the frame's own bytes are its queue.
        let old = ArrivalRig(hostCaps: WireCaps.videoArrivalReports)
        old.baseline()
        let oldBig = old.link.nowUS
        old.send(bytes: 120_000)
        old.run(untilUS: old.link.nowUS + 200_000)
        let serialization = old.queueUS[oldBig]
        #expect(serialization.map { $0 >= 23_000 && $0 <= 24_500 } == true,
                "last byte: 120 KB at 5 MB/s, \(String(describing: serialization)) µs")
    }

    // MARK: - The session: a full-width scroll on a fast link

    /// 1024×256 (flat), the top two tile rows a full-width region at 20 frames a second through a
    /// 40 Mbit/s (5 MB/s) bottleneck, 2 ms each way. First 2 s of light frames (each repaints a
    /// 16-pixel strip of every one of the region's 32 tiles in one new colour: ~21 KB of mock
    /// video), which set the forward delay's baseline as the session's lighter moments do live.
    /// Then `seconds` of the scroll: the same strips in noise, ~131 KB of incompressible video a
    /// frame (2.6 MB/s, half the link: no queue; 26 ms on the wire each). Returns the frames the
    /// host sent per second over the last 3 s, its rate controller, and the forward signal's
    /// readings during the scroll.
    struct ScrollRun {
        var fps: Double
        var rate: Int
        var backoffs: Int
        var negotiated: Bool
        var standingMaxUS: UInt64
        var forwardSteered: Bool
        var samples: Int
        var fingerprint: [Int]
    }

    static func scroll(control: Bool, viewerUnaware: UInt32 = 0, seconds: Int = 6) -> ScrollRun {
        var f = FaultConfig()
        f.latencyMinUS = 2_000
        f.latencyMaxUS = 2_000
        var rng = SplitMix64(seed: 9_101)
        let h = Harness(width: 1024, height: 256, faults: f, video: true, hostForwardOWD: true,
                        viewerUnawareOfHostCaps: viewerUnaware)
        h.host.forwardOWDQueueControl = control
        h.encodeFrame()
        _ = h.settle()
        h.link.bottleneck = .init(bytesPerSecond: 5_000_000, bufferBytes: 1 << 20)
        let rows = DirtyRect(x: 0, y: 0, width: 1024, height: 128)
        var steered = false
        var standingMax: UInt64 = 0
        var sentAt3s = 0
        let light = 40
        for k in 0..<(light + seconds * 20) {
            if k == light + (seconds - 3) * 20 { sentAt3s = h.host.stats.videoFramesSent }
            for row in 0..<2 {
                for col in 0..<16 {
                    if k < light {
                        let colour = UInt8(truncatingIfNeeded: k &* 8 &+ 8)
                        for y in row * 64..<(row * 64 + 64) {
                            let at = (y * 1024 + col * 64 + 24) * 4
                            h.frame.bytes.replaceSubrange(at..<(at + 64), with: repeatElement(colour, count: 64))
                        }
                    } else {
                        h.frame.fillRect(x: col * 64 + 24, y: row * 64, w: 16, h: 64, &rng)
                    }
                }
            }
            h.encodeFrame(dirtyRects: [rows])
            h.run(untilUS: h.now + 50_000)
            guard k >= light + 10 else { continue }
            steered = steered || h.host.videoQueueSignals(nowUS: h.now).forward
            standingMax = max(standingMax, h.host.forwardOWD.standingQueueUS(nowUS: h.now) ?? 0)
        }
        return ScrollRun(fps: Double(h.host.stats.videoFramesSent - sentAt3s) / 3, rate: h.host.videoRate.rate,
                         backoffs: h.host.videoRate.backoffs, negotiated: h.host.arrivalFirstByteNegotiated,
                         standingMaxUS: standingMax, forwardSteered: steered, samples: h.host.forwardOWDSamples,
                         fingerprint: [h.host.stats.videoFramesSent, h.host.stats.videoBytesSent,
                                       h.host.stats.videoBacklogSkips, h.host.videoRate.rate,
                                       h.host.videoRate.backoffs, h.host.stats.bytesOut])
    }

    /// The live collapse, reproduced and fixed: with the control on and first bytes negotiated,
    /// the forward signal steers (fresh all along) and reads no queue (≤ 1 ms), so the rate
    /// never cuts and the scroll keeps ≥ 18 of its 20 frames a second. Stamped at the last
    /// byte, every frame's 26 ms of its own bytes reads over the 15 ms band, and the rate cuts
    /// toward its floor: 2–7 fps live.
    @Test(.tags(.slow)) func aFullWidthScrollKeepsItsRate() {
        let run = Self.scroll(control: true)
        #expect(run.negotiated, "setup: first bytes negotiated")
        #expect(run.forwardSteered && run.samples > 50, "setup: the forward signal steered")
        #expect(run.standingMaxUS <= 1_000, "standing forward queue \(run.standingMaxUS) µs")
        #expect(run.backoffs == 0, "\(run.backoffs) cuts, rate \(run.rate) B/s")
        #expect(run.fps >= 18, "\(run.fps) fps over the last 3 s")
    }

    /// A Viewer without the bit (an older one): it stamps last bytes and doesn't echo, so the
    /// Host's control doesn't steer by them — the session runs exactly as with the control off
    /// (the RTT signal), though the reports still come and read the frames' own bytes as queue.
    @Test(.tags(.slow)) func aViewerWithoutTheBitLeavesTheRateOnTheRTT() {
        let on = Self.scroll(control: true, viewerUnaware: WireCaps.videoArrivalFirstByte)
        let off = Self.scroll(control: false, viewerUnaware: WireCaps.videoArrivalFirstByte)
        #expect(!on.negotiated && !on.forwardSteered)
        #expect(on.samples > 50, "the reports still come (telemetry)")
        #expect(on.standingMaxUS >= 20_000, "last bytes: a frame's own 26 ms, \(on.standingMaxUS) µs")
        #expect(on.fingerprint == off.fingerprint, "the control changed nothing")
        #expect(on.backoffs == 0 && on.fps >= 18)
    }

    // MARK: - The handshake

    /// The Host offers the bit with `videoArrivalReports` (whenever it asks for the reports) and
    /// counts it negotiated only on the Viewer's echo; the Viewer echoes it only to a Host whose
    /// HELLO carries it, at the handshake and an in-session re-HELLO alike.
    @Test func theBitIsOfferedWithTheReportsAndNegotiatedOnTheEcho() {
        func helloCaps(telemetry: Bool, control: Bool) -> UInt32? {
            let capture = CaptureTransport()
            let host = HostEngine(width: 128, height: 128, transport: capture)
            host.forwardOWDTelemetry = telemetry
            host.forwardOWDQueueControl = control
            host.start(nowUS: 0)
            if case let .hello(_, _, _, _, _, caps)? = controlMessages(capture.sentControl).first { return caps }
            return nil
        }
        for (telemetry, control) in [(true, false), (false, true), (true, true)] {
            let caps = helloCaps(telemetry: telemetry, control: control) ?? 0
            #expect(caps & Self.firstByte == Self.firstByte, "telemetry \(telemetry), control \(control)")
        }
        #expect((helloCaps(telemetry: false, control: false) ?? .max) & Self.firstByte == 0, "the baseline asks for neither")

        func negotiated(offers: Bool, echo: Bool) -> Bool {
            let host = HostEngine(width: 128, height: 128, transport: CaptureTransport())
            host.forwardOWDTelemetry = offers
            host.forwardOWDQueueControl = false
            host.start(nowUS: 0)
            let ok = ControlMessage.helloOK(ver: WireVersion.current,
                                            caps: WireCaps.videoArrivalReports | (echo ? WireCaps.videoArrivalFirstByte : 0),
                                            geoMode: 0, geoWidth: 0, geoHeight: 0, geoScale: 0)
            host.handleControl(Data(ok.encoded()), nowUS: 10_000)
            #expect(host.state == .running)
            return host.arrivalFirstByteNegotiated
        }
        #expect(negotiated(offers: true, echo: true))
        #expect(!negotiated(offers: true, echo: false), "an older viewer")
        #expect(!negotiated(offers: false, echo: true), "not offered")

        func echoes(_ hostCaps: UInt32, inSession: Bool) -> Bool {
            let capture = CaptureTransport()
            let viewer = ViewerEngine(transport: capture)
            let hello = { (caps: UInt32) in
                Data(ControlMessage.hello(ver: WireVersion.current, width: 128, height: 128, tileSize: 64,
                                          pixfmt: PixelFormat.bgra8sRGB, caps: caps).encoded())
            }
            if inSession {
                viewer.handleControl(hello(Self.firstByte), nowUS: 0) // the session's first HELLO
                #expect(viewer.state == .running)
                capture.sentControl.removeAll()
            }
            viewer.handleControl(hello(hostCaps), nowUS: 1_000)
            guard case let .helloOK(_, caps, _, _, _, _)? = controlMessages(capture.sentControl).first(where: {
                if case .helloOK = $0 { true } else { false }
            }) else {
                Issue.record("no HELLO_OK")
                return false
            }
            #expect(caps & WireCaps.videoArrivalReports != 0)
            return caps & WireCaps.videoArrivalFirstByte != 0
        }
        for inSession in [false, true] {
            #expect(echoes(Self.firstByte, inSession: inSession), "in session \(inSession)")
            #expect(!echoes(WireCaps.videoArrivalReports, inSession: inSession), "an older host, in session \(inSession)")
            #expect(!echoes(0, inSession: inSession))
        }

        // Over a session: negotiated with both new; not with an older Viewer.
        let both = Harness(width: 128, height: 128, hostForwardOWD: true)
        #expect(both.host.arrivalFirstByteNegotiated)
        let older = Harness(width: 128, height: 128, hostForwardOWD: true,
                            viewerUnawareOfHostCaps: WireCaps.videoArrivalFirstByte)
        #expect(!older.host.arrivalFirstByteNegotiated)
        #expect(older.viewer.state == .running)
    }
}
