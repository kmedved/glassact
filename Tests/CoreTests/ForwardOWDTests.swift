import Foundation
import Testing
@testable import GlassActCore
import GlassActTransport
import GlassActWire
import GlassActTestSupport

/// The forward one-way delay's queue (Wave 7.2, §4.9): VIDEO_ARRIVAL reports matched to each video
/// frame's hand-off, on two unrelated clocks.
@Suite struct ForwardOWDTests {
    /// Frames every 16 ms for `seconds`, each arriving after `delay(t)` (µs), the Viewer's clock at
    /// `offset` from the Host's and running `ppm` fast; the Viewer reports every frame. Returns the
    /// estimator and the standing queue read after each frame.
    private func run(seconds: Double, offset: UInt64, ppm: Double = 0,
                     delay: (UInt64) -> UInt64) -> (ForwardOWDEstimator, [UInt64]) {
        var e = ForwardOWDEstimator()
        var standing: [UInt64] = []
        let frames = Int(seconds * 60)
        for k in 0..<frames {
            let handed = 1_000_000 + UInt64(k) * 16_667
            let capture = handed - 9_000
            e.noteSent(captureUS: capture, handedUS: handed)
            let arrivedHost = handed + delay(handed)
            let drift = Int64(Double(arrivedHost) * ppm / 1e6)
            let arrivalViewer = UInt64(bitPattern: Int64(bitPattern: arrivedHost &+ offset) &+ drift)
            let matched = e.noteArrival(captureUS: capture, arrivalUS: arrivalViewer, nowUS: arrivedHost)
            #expect(matched)
            standing.append(e.standingQueueUS(nowUS: arrivedHost) ?? .max)
        }
        return (e, standing)
    }

    /// Any clock offset — the Viewer's clock far ahead, or "behind" so the delta wraps negative —
    /// reads the same queue: none on a steady path.
    @Test func anyClockOffsetReadsTheSameQueue() {
        for offset: UInt64 in [0, 7_777_000_000_000, UInt64.max - 123_456_789] {
            let (_, standing) = run(seconds: 2, offset: offset) { _ in 4_000 }
            #expect(standing.allSatisfy { $0 == 0 }, "offset \(offset): \(standing.max() ?? 0) µs")
        }
    }

    /// The clocks drifting apart either way at 50 ppm for five minutes: a steady path stays under
    /// 4 ms of apparent queue, because the baseline's buckets follow the drift. (A baseline fixed at
    /// the first frame would read 15 ms by then.)
    @Test func clockDriftEitherWayStaysSmall() {
        for ppm in [50.0, -50.0] {
            let (_, standing) = run(seconds: 300, offset: 5_000_000_000, ppm: ppm) { _ in 3_000 }
            let worst = standing.max() ?? 0
            #expect(worst < 4_000, "\(ppm) ppm: \(worst) µs")
        }
    }

    /// A forward queue building to 30 ms over 300 ms reads as it builds; one late frame (Wi-Fi
    /// jitter) doesn't; it drains back to 0.
    @Test func aForwardQueueBuildsAndDrainsButJitterDoesnt() {
        let start: UInt64 = 3_000_000
        let (e, standing) = run(seconds: 5, offset: 42) { t in
            if t == 1_000_000 + 66 * 16_667 { return 3_000 + 25_000 } // one late frame (frame 66), before the queue
            guard t >= start, t < start + 600_000 else { return 3_000 }
            let into = t - start
            return 3_000 + (into < 300_000 ? into / 10 : 30_000) // +30 ms over 300 ms, held 300 ms
        }
        let frameAt = { (t: UInt64) in Int((t - 1_000_000) / 16_667) }
        #expect(standing[66] == 0, "the late frame itself: jitter, not a queue")
        #expect(standing[frameAt(start + 550_000)] >= 25_000, "\(standing[frameAt(start + 550_000)]) µs")
        #expect(standing.last == 0, "drained")
        #expect(e.unmatched == 0 && e.samples == standing.count)
    }

    /// Stale after a second without a matched arrival; an unknown frame counts as unmatched.
    @Test func itGoesStaleAndCountsUnmatched() {
        var e = ForwardOWDEstimator()
        e.noteSent(captureUS: 500, handedUS: 1_000)
        let first = e.noteArrival(captureUS: 500, arrivalUS: 9_000, nowUS: 2_000)
        #expect(first)
        #expect(e.standingQueueUS(nowUS: 2_000) == 0)
        #expect(e.standingQueueUS(nowUS: 1_002_001) == nil, "stale")
        let unknown = e.noteArrival(captureUS: 777, arrivalUS: 1, nowUS: 3_000)
        #expect(!unknown)
        #expect(e.unmatched == 1)
    }

    /// A re-sharpen re-codes a still capture 500 ms later; the first send's arrival is reported
    /// only after the second went. Matched to the second, it would read 490 ms short and drag the
    /// baseline down for a minute (every later frame +490 ms of queue): it's skipped instead.
    @Test func aCaptureSentTwiceDoesntDragTheBaseline() {
        var e = ForwardOWDEstimator()
        var now: UInt64 = 1_000_000
        for k in 0..<30 { // a steady path: 4 ms
            let capture = 500_000 + UInt64(k) * 16_667
            e.noteSent(captureUS: capture, handedUS: now)
            e.noteArrival(captureUS: capture, arrivalUS: now + 4_000 + 9_000_000, nowUS: now + 4_000)
            now += 16_667
        }
        let still: UInt64 = 777_777
        e.noteSent(captureUS: still, handedUS: now)            // the frame
        e.noteSent(captureUS: still, handedUS: now + 500_000)  // its re-sharpen
        let skipped = e.noteArrival(captureUS: still, arrivalUS: now + 4_000 + 9_000_000, nowUS: now + 510_000)
        #expect(!skipped && e.ambiguous == 1)
        now += 520_000
        for k in 0..<10 { // the path as before
            let capture = 900_000 + UInt64(k) * 16_667
            e.noteSent(captureUS: capture, handedUS: now)
            e.noteArrival(captureUS: capture, arrivalUS: now + 4_000 + 9_000_000, nowUS: now + 4_000)
            #expect(e.standingQueueUS(nowUS: now + 4_000) == 0, "\(e.standingQueueUS(nowUS: now + 4_000) ?? 0) µs")
            now += 16_667
        }
    }

    /// Asked at a time behind its newest match — an encode tick's capture time, with a report
    /// handled since (the engine's telemetry passes the last encode's or ACK's time) — the
    /// reading is current, not stale: it read nil (wrapped, its age past `staleUS`), so the
    /// status line showed `fowd_min 0.0 ms` beside a 117 ms `fowd_q`, and a tick fell back to
    /// the RTT signal.
    @Test func aReadingAskedJustBeforeItsMatchIsCurrent() {
        var e = ForwardOWDEstimator()
        for k in 0..<5 {
            let handed = 1_000_000 + UInt64(k) * 50_000
            e.noteSent(captureUS: handed, handedUS: handed)
            e.noteArrival(captureUS: handed, arrivalUS: handed + 3_000 + (k == 4 ? 30_000 : 0), nowUS: handed + 3_000)
        }
        let matched: UInt64 = 1_000_000 + 4 * 50_000 + 3_000
        #expect(e.standingQueueUS(nowUS: matched - 2_000) == 0, "the window's minimum, as at the match")
        #expect(e.standingQueueUS(nowUS: matched) == 0)
        #expect(e.latestQueueUS == 30_000)
    }

    /// After two idle minutes (no video) with the clocks drifting 100 ppm apart (12 ms), the old
    /// buckets are gone: the first frames back read no queue, not the drift.
    @Test func anIdleGapExpiresTheOldBaseline() {
        var e = ForwardOWDEstimator()
        func frame(_ k: Int, at host: UInt64, viewerAhead: UInt64) {
            let capture = UInt64(k) * 1_000 + 1
            e.noteSent(captureUS: capture, handedUS: host)
            e.noteArrival(captureUS: capture, arrivalUS: host + 3_000 + viewerAhead, nowUS: host + 3_000)
        }
        for k in 0..<60 { frame(k, at: 1_000_000 + UInt64(k) * 16_667, viewerAhead: 0) }
        let back: UInt64 = 1_000_000 + 120_000_000
        for k in 0..<10 { frame(1_000 + k, at: back + UInt64(k) * 16_667, viewerAhead: 12_000) }
        let standing = e.standingQueueUS(nowUS: back + 10 * 16_667) ?? .max
        #expect(standing == 0, "\(standing) µs: an old bucket's baseline survived the idle gap")
    }

    // MARK: - The rate controller's forward bands

    /// 20 ms of forward queue is over its 15 ms band: a cut. The same 20 ms as an RTT queue is
    /// under 30 ms: growth, not a cut.
    @Test func theForwardBandsCutAtAQuarterOfTheRTTQueue() {
        func rateAfter(queue: UInt64, forward: Bool) -> Int {
            var c = VideoRateController()
            var now: UInt64 = 1_000_000
            for _ in 0..<40 { // 10 s of 250 ms windows, busy, backlogged
                c.noteHanded(600_000)
                now += 250_000
                c.observe(nowUS: now, backlogBytes: 100_000, networkQueueUS: queue, linkCapacity: 2_400_000,
                          forwardQueue: forward)
            }
            return c.rate
        }
        let forward = rateAfter(queue: 20_000, forward: true)
        let rtt = rateAfter(queue: 20_000, forward: false)
        #expect(forward > 0 && rtt > 0)
        #expect(forward < rtt, "forward \(forward) B/s vs rtt \(rtt) B/s")
    }

    // MARK: - The engine's choice

    /// A transport whose RTT reads a standing queue the forward path doesn't have: the Viewer's
    /// ACKs wait on its own radio (the reverse path).
    final class ReverseDelayTransport: GlassActTransport {
        var maxDatagramSize: Int = 1452
        var videoBacklogBytes: Int { 0 }
        var transportRTT: (smoothedUS: UInt64, minUS: UInt64)? { (200_000, 20_000) }
        func sendControl(_ data: Data) {}
        func sendDatagram(_ data: Data) {}
        func sendVideo(_ data: Data) {}
    }

    /// With the A/B on, first bytes negotiated (Wave 9.1) and fresh forward samples, the forward
    /// queue (flat) is the signal; the RTT's 180 ms of reverse-path delay doesn't reach the rate.
    /// Off, unnegotiated (an older viewer's last bytes), or stale: the RTT queue, as before.
    @Test func reversePathDelayDoesntReachTheRateWithTheForwardSignal() {
        let host = HostEngine(width: 640, height: 384, transport: ReverseDelayTransport())
        host.forwardOWDQueueControl = false
        host.arrivalFirstByteNegotiated = true
        host.forwardOWD.noteSent(captureUS: 10_000, handedUS: 20_000)
        host.forwardOWD.noteArrival(captureUS: 10_000, arrivalUS: 5_000_020_000, nowUS: 24_000)
        #expect(host.videoQueueSignals(nowUS: 30_000).network == 180_000 && !host.videoQueueSignals(nowUS: 30_000).forward,
                "off: the RTT queue")
        host.forwardOWDQueueControl = true
        host.arrivalFirstByteNegotiated = false
        let lastBytes = host.videoQueueSignals(nowUS: 30_000)
        #expect(lastBytes.network == 180_000 && !lastBytes.forward, "last bytes: the RTT queue")
        host.arrivalFirstByteNegotiated = true
        let on = host.videoQueueSignals(nowUS: 30_000)
        #expect(on.network == 0 && on.fresh == 0 && on.forward, "on: the forward queue")
        let stale = host.videoQueueSignals(nowUS: 30_000 + ForwardOWDEstimator.staleUS + 10_000)
        #expect(stale.network == 180_000 && !stale.forward, "stale: back to the RTT queue")
    }

    // MARK: - The wire, and who reports

    @Test func videoArrivalRoundTripsAndIsAForkType() throws {
        let m = ControlMessage.videoArrival(captureUS: 0x0102_0304_0506_0708, arrivalUS: 0xA0B0_C0D0_E0F0_0011)
        let bytes = m.encoded()
        #expect(bytes.first == 0xD0)
        // Little-endian, as every field on the wire: type, length 16, captureUS, arrivalUS.
        #expect(bytes == [0xD0, 16, 8, 7, 6, 5, 4, 3, 2, 1, 0x11, 0x00, 0xF0, 0xE0, 0xD0, 0xC0, 0xB0, 0xA0])
        var d = ControlDeframer()
        d.append(bytes)
        guard case let .message(back)? = d.next() else {
            Issue.record("didn't parse")
            return
        }
        #expect(back == m)
        #expect(ControlMessage.isKnownType(0xD0))
        #expect(WireCaps.videoArrivalReports == 1 << 25)
    }

    /// End to end: the Host asks (its telemetry on), the Viewer reports its frames' arrivals (at
    /// most every 50 ms), and the Host matches them.
    @Test func theViewerReportsAndTheHostMatches() {
        var rng = SplitMix64(seed: 7201)
        let h = Harness(width: 640, height: 384, video: true, fastLink: true, hostForwardOWD: true)
        h.frame.fillRandom(&rng)
        h.encodeFrame()
        _ = h.settle()
        let samples = h.host.forwardOWDSamples
        for _ in 0..<60 { // 1 s of motion: a region, ~60 frames
            h.frame.fillRect(x: 0, y: 0, w: 384, h: 384, &rng)
            h.encodeFrame(dirtyRects: [DirtyRect(x: 0, y: 0, width: 384, height: 384)])
            h.run(untilUS: h.now + 16_667)
        }
        let reports = h.host.forwardOWDSamples - samples
        #expect(reports >= 12 && reports <= 22, "\(reports) reports in 1 s (≤ 20 at 50 ms)")
        #expect(h.host.forwardOWD.unmatched == 0)
        #expect(h.host.forwardOWDStandingUS != nil)
    }

    /// With both forward-OWD toggles turned off, a Host doesn't ask, so a session's video carries
    /// no VIDEO_ARRIVAL at all.
    @Test func theBaselineAsksForNoReports() {
        var rng = SplitMix64(seed: 7203)
        let h = Harness(width: 640, height: 384, video: true, fastLink: true, hostForwardOWD: false, hostForwardOWDControl: false)
        #expect(!h.host.forwardOWDTelemetry && !h.host.forwardOWDQueueControl, "setup: both toggles off")
        #expect(h.viewer.hostCaps & WireCaps.videoArrivalReports == 0, "HELLO doesn't ask")
        h.frame.fillRandom(&rng)
        h.encodeFrame()
        _ = h.settle()
        for _ in 0..<40 {
            h.frame.fillRect(x: 0, y: 0, w: 384, h: 384, &rng)
            h.encodeFrame(dirtyRects: [DirtyRect(x: 0, y: 0, width: 384, height: 384)])
            h.run(untilUS: h.now + 16_667)
        }
        #expect(h.host.stats.videoFramesSent > 10, "setup: video flowed")
        #expect(h.host.forwardOWDSamples == 0 && h.host.forwardOWD.unmatched == 0, "no VIDEO_ARRIVAL reached it")
    }

    /// A Viewer whose host's HELLO has the bit reports a frame's arrival; one whose host's doesn't (an
    /// older host) doesn't, though the frame arrives the same.
    @Test func onlyAHostWithTheBitGetsReports() {
        func reports(hostCaps: UInt32) -> [Data] {
            let capture = CaptureTransport()
            let viewer = ViewerEngine(transport: capture)
            let hello = ControlMessage.hello(ver: WireVersion.current, width: 128, height: 128, tileSize: 64,
                                             pixfmt: PixelFormat.bgra8sRGB, caps: hostCaps)
            viewer.handleControl(Data(hello.encoded()), nowUS: 0)
            let frame = VideoMessage.frame(region: 0, generation: 1, seq: 9, sync: true, captureUS: 4_242,
                                           claims: .all, data: [0, 0, 0, 1])
            viewer.handleVideo(Data(frame.encodedForSend()!), nowUS: 100_000)
            viewer.tick(nowUS: 200_000)
            return capture.sentControl.filter { $0.first == 0xD0 }
        }
        let sent = reports(hostCaps: WireCaps.videoArrivalReports)
        #expect(sent.count == 1)
        var d = ControlDeframer()
        d.append(Array(sent.first ?? Data()))
        if case let .message(.videoArrival(captureUS, arrivalUS))? = d.next() {
            #expect(captureUS == 4_242 && arrivalUS == 100_000, "the frame's capture, this clock's arrival")
        } else {
            Issue.record("no VIDEO_ARRIVAL")
        }
        #expect(reports(hostCaps: 0).isEmpty, "an older host: none")
    }
}
