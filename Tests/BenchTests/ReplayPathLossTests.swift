import Foundation
import GlassActCore
import GlassActTransport
import Testing
@testable import glassact_bench

/// `glassact-bench replay --loss / --burst-loss / --loss-dir` (PathLoss, GilbertElliott, LossDraws),
/// `--uplink-*` (Uplink) on the QUIC model (QUICSenderLink), and `synth --kind flick`: the rig's
/// Wave 11.5 rows (lossy LTE, burst loss, a flick scroll into typing).
@Suite struct ReplayPathLossTests {
    // MARK: The burst-loss chain

    /// Over many packets the chain loses its rate, in runs of its mean length.
    @Test(arguments: [(30_000, 4.0, UInt64(7)), (10_000, 1.5, 11), (30_000, 1.0, 3), (50_000, 12.0, 21)])
    func burstLossHasItsRateAndMeanBurstLength(ppm: Int, length: Double, seed: UInt64) {
        var chain = GilbertElliott(lossPPM: ppm, meanBurstLength: length, seed: seed)
        let n = 4_000_000
        var lost = 0, runs = 0, last = false
        for _ in 0..<n {
            let l = chain.lose()
            if l {
                lost += 1
                if !last { runs += 1 }
            }
            last = l
        }
        let rate = Double(lost) / Double(n), p = Double(ppm) / 1e6
        #expect(abs(rate - p) < p * 0.04, "rate \(rate) for \(p)")
        let mean = Double(lost) / Double(runs)
        #expect(abs(mean - length) < length * 0.04, "mean burst \(mean) for \(length)")
        if length == 1 { #expect(mean == 1) } // (r = 1: a burst is one packet, never two in a row)
    }

    /// The same seed loses the same packets; another seed, others.
    @Test func burstLossIsDeterministic() {
        func pattern(_ seed: UInt64) -> [Bool] {
            var chain = GilbertElliott(lossPPM: 30_000, meanBurstLength: 4, seed: seed)
            return (0..<200_000).map { _ in chain.lose() }
        }
        let a = pattern(42)
        #expect(a == pattern(42))
        #expect(a != pattern(43))
        #expect(a.contains(true) && a.contains(false))
        // pinned: the first losses of seed 42, so a change to the chain shows here
        #expect(Array(a.indices.filter { a[$0] }.prefix(8)) == Self.firstLossesSeed42)
    }

    /// `firstLossesSeed42`: the chain at 3 % in bursts of 4, seed 42 (pinned by the test above).
    static let firstLossesSeed42 = [171, 172, 173, 174, 215, 216, 315, 316]

    @Test func randomLossHasItsRateAndBothDrawsCombine() {
        var random = LossDraws(randomPPM: 10_000, burstPPM: 0, burstMeanLength: 4, seed: 5)
        for _ in 0..<2_000_000 { _ = random.lose() }
        #expect(abs(Double(random.lost) / Double(random.packets) - 0.01) < 0.0005)
        #expect(Double(random.lost) / Double(random.runs) < 1.02) // (independent: runs of ~1)
        var both = LossDraws(randomPPM: 10_000, burstPPM: 30_000, burstMeanLength: 4, seed: 5)
        for _ in 0..<2_000_000 { _ = both.lose() }
        // 1 − (1 − 1 %)(1 − 3 %) = 3.97 %
        #expect(abs(Double(both.lost) / Double(both.packets) - 0.0397) < 0.002)
        #expect(both.summary(of: "packets") == "lost \(both.lost) of 2000000 packets ("
            + String(format: "%.2f %%; %d runs, mean %.1f)", 100 * Double(both.lost) / 2e6, both.runs, Double(both.lost) / Double(both.runs)))
    }

    // MARK: The flags

    @Test func lossFlagsParse() throws {
        #expect(try PathLoss.make(loss: nil, burst: nil, direction: nil) == nil)
        let one = try #require(try PathLoss.make(loss: "1", burst: nil, direction: nil))
        #expect(one.randomPPM == 10_000 && one.burstPPM == 0 && one.direction == .both)
        #expect(one.losesDown && one.losesUp)
        #expect(one.summary == "--loss 1 % · both ways")
        #expect(try PathLoss.make(loss: "0.25", burst: nil, direction: "down")?.randomPPM == 2_500)
        let burst = try #require(try PathLoss.make(loss: nil, burst: "3", direction: "up"))
        #expect(burst.randomPPM == 0 && burst.burstPPM == 30_000 && burst.burstMeanLength == 4)
        #expect(!burst.losesDown && burst.losesUp)
        #expect(burst.summary == "--burst-loss 3 % in bursts of mean 4 · viewer → host only")
        let both = try #require(try PathLoss.make(loss: "1", burst: "3@2.5", direction: nil))
        #expect(both.burstMeanLength == 2.5)
        #expect(both.summary == "--loss 1 % · --burst-loss 3 % in bursts of mean 2.5 · both ways")
        #expect(try PathLoss.make(loss: nil, burst: "50@1", direction: nil)?.burstPPM == 500_000)
    }

    @Test(arguments: [("0", nil), ("-1", nil), ("51", nil), ("x", nil), ("", nil), ("nan", nil), ("0.00001", nil),
                      (nil, "3@0.5"), (nil, "3@"), (nil, "@4"), (nil, "3@4@5"), (nil, "3@x"), (nil, "0@4"), (nil, "60@4")] as [(String?, String?)])
    func malformedLossIsRefused(loss: String?, burst: String?) {
        #expect(throws: BenchError.self) { try PathLoss.make(loss: loss, burst: burst, direction: nil) }
    }

    @Test func theFlagsAreCheckedWithTheCommandLine() throws {
        let base = ["--trace", "t.scap", "--mode", "loop", "--link-mbit", "4"]
        _ = try Options(base + ["--quic-sender", "--loss", "1", "--burst-loss", "3@4", "--loss-dir", "down",
                                "--uplink-mbit", "1", "--uplink-buffer-ms", "200", "--uplink-latency", "50-90"], for: replayCommand)
        _ = try Options(base + ["--quic-sender", "--uplink-kbit", "512"], for: replayCommand)
        _ = try Options(base + ["--quic-sender", "--burst-loss", "3"], for: replayCommand)
        _ = try Options(base + ["--quic-sender", "--uplink-latency", "60-60"], for: replayCommand)
        // only with --quic-sender
        for flags in [["--loss", "1"], ["--burst-loss", "3"], ["--uplink-mbit", "1"], ["--uplink-kbit", "500"],
                      ["--uplink-latency", "50-90"]] {
            #expect(throws: UsageError.self) { try Options(base + flags, for: replayCommand) }
        }
        for flags in [["--loss-dir", "up"], ["--uplink-buffer-ms", "100"], ["--uplink-mbit", "1", "--uplink-kbit", "500"],
                      ["--loss", "0"], ["--loss", "51"], ["--loss", "x"], ["--burst-loss", "3@0.5"], ["--burst-loss", "3@4@5"],
                      ["--loss", "1", "--loss-dir", "sideways"]] {
            #expect(throws: UsageError.self) { try Options(base + ["--quic-sender"] + flags, for: replayCommand) }
        }
        // and loop only
        #expect(throws: UsageError.self) { try Options(["--trace", "t.scap", "--loss", "1"], for: replayCommand) }
        #expect(throws: UsageError.self) { try Options(["--trace", "t.scap", "--uplink-mbit", "1"], for: replayCommand) }
    }

    // MARK: The QUIC model on a lossy path

    static func payload(_ count: Int, _ tag: Int) -> Data {
        Data((0..<count).map { UInt8(truncatingIfNeeded: $0 &* 31 &+ tag &* 7) })
    }

    /// One session's sends both ways over a lossy path with a thin uplink: what each side got, and
    /// the link.
    static func lossyRun(seed: UInt64, loss: PathLoss?, uplink: Uplink?)
        -> (sentControl: [Data], sentVideo: Data, sentUp: [Data], gotControl: [Data], gotVideo: Data, gotUp: [Data], link: QUICSenderLink) {
        var faults = FaultConfig()
        faults.seed = seed
        faults.latencyMinUS = 20_000
        faults.latencyMaxUS = 30_000
        // 4 Mbit/s, a 250 ms buffer
        let link = QUICSenderLink(faults: faults, bytesPerSecond: 500_000, bufferBytes: 125_000, fixedCwnd: nil,
                                  hostPowerSave: nil, pathLoss: loss, uplink: uplink)
        final class Got {
            var control: [Data] = [], video = Data(), up: [Data] = []
        }
        let got = Got()
        link.setHandlers(hostControl: { got.up.append($0) }, viewerControl: { got.control.append($0) },
                         viewerDatagram: { _ in }, viewerVideo: { got.video.append($0) })
        var sentControl: [Data] = [], sentVideo = Data(), sentUp: [Data] = []
        for i in 0..<200 {
            link.advance(toUS: UInt64(i) * 30_000)
            if i % 4 == 0 {
                let c = payload(300, i)
                sentControl.append(c)
                link.hostTransport.sendControl(c)
            }
            let v = payload(20_000, i) // (more than the link carries: it queues and drops)
            sentVideo.append(v)
            link.hostTransport.sendVideo(v)
            let u = payload(i == 100 ? 3_000 : 100, i) // (one message of 3 packets)
            sentUp.append(u)
            link.viewerTransport.sendControl(u)
        }
        link.advance(toUS: 60_000_000)
        return (sentControl, sentVideo, sentUp, got.control, got.video, got.up, link)
    }

    /// Stream packets the path lost are found and sent again, lost ACKs are covered by later ones,
    /// and lost control from the Viewer is sent again: everything arrives, in order, and nothing is
    /// left in flight.
    @Test func aLossyPathDeliversEverythingInOrder() throws {
        let loss = try #require(try PathLoss.make(loss: "2", burst: "3@4", direction: nil))
        let uplink = Uplink(bytesPerSecond: 125_000, bufferBytes: 125_000 / 20, latencyUS: .init(lo: 30_000, hi: 50_000))
        let r = Self.lossyRun(seed: 5, loss: loss, uplink: uplink)
        #expect(r.gotControl == r.sentControl)
        #expect(r.gotVideo == r.sentVideo)
        #expect(r.gotUp == r.sentUp)
        let link = r.link
        #expect(link.pathLostStreamPackets > 20)
        #expect(link.streamRetransmitted >= link.pathLostStreamPackets)
        #expect(link.acksLost > 20 && link.acksCarried + link.acksCarriedByPTO >= link.acksLost)
        #expect(link.upControlLost > 0)
        #expect(link.upControlResent == link.upControlLost + link.upBottleneckDroppedControl)
        #expect(link.stackWindow?.bytesInFlight == 0)
        let summary = try #require(link.modelSummary)
        #expect(summary.contains("\n  path loss (--loss 2 % · --burst-loss 3 % in bursts of mean 4 · both ways): host → viewer lost "))
        #expect(summary.contains("\n  viewer → host: 1.00 Mbit/s, buffer 6.1 KB, queue (ms) p95 "))
        #expect(!summary.contains("link: ")) // (the rig's summarizer reads the bottleneck's "link:" line)
        // deterministic: the same seed, the same session
        #expect(Self.lossyRun(seed: 5, loss: loss, uplink: uplink).link.modelSummary == summary)
    }

    /// Down only: the Viewer's side crosses as without the flags (no uplink lines, nothing lost
    /// that way), and the Host's lost stream packets are still sent again.
    @Test func lossDownOnlyLeavesTheViewersSideAlone() throws {
        let loss = try #require(try PathLoss.make(loss: "2", burst: nil, direction: "down"))
        let r = Self.lossyRun(seed: 2, loss: loss, uplink: nil)
        #expect(r.gotVideo == r.sentVideo && r.gotControl == r.sentControl && r.gotUp == r.sentUp)
        #expect(r.link.pathLostStreamPackets > 0 && r.link.acksSent == 0 && r.link.upControlPackets == 0)
        let summary = try #require(r.link.modelSummary)
        #expect(summary.contains("path loss (--loss 2 % · host → viewer only): host → viewer lost "))
        #expect(!summary.contains("viewer → host"))
    }

    /// The last packet's ACK lost with nothing after it: the PTO's probes acknowledge it.
    @Test func aLostLastACKIsCoveredByThePTO() throws {
        let loss = try #require(try PathLoss.make(loss: "50", burst: nil, direction: "up"))
        var covered = 0
        for seed in UInt64(1)...40 {
            var faults = FaultConfig()
            faults.seed = seed
            faults.latencyMinUS = 20_000
            faults.latencyMaxUS = 20_000
            let link = QUICSenderLink(faults: faults, bytesPerSecond: 500_000, bufferBytes: 125_000, fixedCwnd: nil,
                                      hostPowerSave: nil, pathLoss: loss)
            final class Got { var control: [Data] = [] }
            let got = Got()
            link.setHandlers(hostControl: { _ in }, viewerControl: { got.control.append($0) },
                             viewerDatagram: { _ in }, viewerVideo: { _ in })
            link.hostTransport.sendControl(Self.payload(200, 1))
            link.advance(toUS: 10_000_000)
            #expect(got.control == [Self.payload(200, 1)])
            #expect(link.stackWindow?.bytesInFlight == 0)
            if link.acksLost == 1 {
                #expect(link.acksCarriedByPTO == 1 && link.ptos >= 1)
                covered += 1
            }
        }
        #expect(covered > 5)
    }

    /// A link whose uplink (Viewer → Host) loses every packet (Wave 11.5 review, Astra).
    static func deadUplink(_ seed: UInt64, uplink: Uplink? = nil, ppm: Int = 1_000_000)
        -> (link: QUICSenderLink, up: () -> [Data]) {
        var faults = FaultConfig()
        faults.seed = seed
        faults.latencyMinUS = 20_000
        faults.latencyMaxUS = 20_000
        let loss = PathLoss(randomPPM: ppm, burstPPM: 0, burstMeanLength: 4, direction: .up)
        let link = QUICSenderLink(faults: faults, bytesPerSecond: 500_000, bufferBytes: 125_000, fixedCwnd: nil,
                                  hostPowerSave: nil, pathLoss: loss, uplink: uplink)
        final class Got { var up: [Data] = [] }
        let got = Got()
        link.setHandlers(hostControl: { got.up.append($0) }, viewerControl: { _ in }, viewerDatagram: { _ in },
                         viewerVideo: { _ in })
        return (link, { got.up })
    }

    /// Astra: a PTO's probes acknowledge what arrived only if their own ACK gets back. With every
    /// Viewer → Host packet lost, the packet stays in flight, PTO after PTO.
    @Test func aPTOCreditsNothingItsACKDidntBringBack() throws {
        let (link, _) = Self.deadUplink(1)
        link.hostTransport.sendControl(Self.payload(200, 1))
        link.advance(toUS: 10_000_000)
        #expect(link.acksLost >= 3 && link.ptos >= 3, "lost \(link.acksLost), PTOs \(link.ptos)")
        #expect(link.acksCarriedByPTO == 0)
        #expect((link.stackWindow?.bytesInFlight ?? 0) > 0, "still owed its ACK")
    }

    /// Astra: the Viewer's control lost over and over is sent again backed off up to max(500 ms,
    /// the PTO), as rust/quic's application-space PTO (not 64 × it); and a lost packet found by a
    /// later one's ACK is found once that packet has crossed a congested uplink and its ACK come
    /// back, not an RTT after it was sent.
    @Test func theViewersLostControlIsSentAgainOnTime() throws {
        let (dead, _) = Self.deadUplink(2)
        dead.viewerTransport.sendControl(Self.payload(100, 1))
        dead.advance(toUS: 10_000_000)
        // first at 358 ms (333 ms + max_ack_delay before an RTT), then every 500 ms
        #expect((19...21).contains(dead.upControlPackets), "\(dead.upControlPackets) tries in 10 s")

        // 10 KB/s up: a 24 KB message's packets queue for seconds; 30 % of them lost.
        let (link, up) = Self.deadUplink(3, uplink: Uplink(bytesPerSecond: 10_000, bufferBytes: 100_000,
                                                          latencyUS: .init(lo: 20_000, hi: 20_000)),
                                         ppm: 300_000)
        let message = Self.payload(24_000, 2)
        link.viewerTransport.sendControl(message)
        link.advance(toUS: 60_000_000)
        #expect(up() == [message])
        #expect(link.upGapFound.contains { $0.laterAtHostUS > 1_000_000 }, "setup: a gap found behind the queue")
        #expect(link.upGapFound.allSatisfy { $0.resendUS > $0.laterAtHostUS }, "found once the later packet arrived")
    }

    // MARK: synth --kind flick

    @Test func flickScrollsThenTypesOnTheScrolledPage() throws {
        let (w, h) = (320, 180)
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("glassact-flick-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let url = dir.appendingPathComponent("flick.scap")
        try cmdSynth(Options(["--out", url.path, "--width", "\(w)", "--height", "\(h)", "--frames", "139", "--kind", "flick"],
                             for: synthCommand))
        // deterministic
        let again = dir.appendingPathComponent("again.scap")
        try cmdSynth(Options(["--out", again.path, "--width", "\(w)", "--height", "\(h)", "--frames", "139", "--kind", "flick"],
                             for: synthCommand))
        #expect(try Data(contentsOf: url) == Data(contentsOf: again))

        let reader = try ScapReader(url: url)
        let bytes = w * h * 4, rowBytes = w * 4
        let buf = UnsafeMutableRawBufferPointer.allocate(byteCount: bytes, alignment: 64)
        defer { buf.deallocate() }
        var rects: [DirtyRect] = []
        var stamps: [UInt64] = [], allRects: [[DirtyRect]] = []
        var previous: [UInt8] = []
        let scene = SynthScene(kind: "flick", width: w, height: h, frame: [], rng: BenchRNG(seed: 1))
        let steps = scene.flickSteps
        let full = DirtyRect(x: 0, y: 0, width: w, height: h)
        while let meta = try reader.readFrame(rects: &rects, into: buf) {
            let i = stamps.count
            let frame = [UInt8](buf)
            #expect(stride(from: 3, to: bytes, by: 4).allSatisfy { frame[$0] == 0xFF }, "frame \(i): every pixel painted")
            if (1...90).contains(i) {
                // a scroll frame: the page moved up by its step
                let s = steps[i - 1]
                #expect(frame[0..<((h - s) * rowBytes)] == previous[(s * rowBytes)..<bytes], "frame \(i) moves \(s) px")
                // and its text lines keep their 16 px rhythm (the lines brought in run on unbroken)
                var inked = Set<Int>()
                for y in 0..<h where stride(from: y * rowBytes, to: (y + 1) * rowBytes, by: 4).contains(where: { frame[$0] == 0x30 }) {
                    inked.insert(y % 16)
                }
                let phases = (0..<16).filter { p in (0..<6).allSatisfy { !inked.contains((p + $0) % 16) } }
                #expect(!phases.isEmpty, "frame \(i): text rows at \(inked.sorted())")
            }
            stamps.append(meta.timestampUS)
            allRects.append(rects)
            previous = frame
        }
        #expect(stamps.count == 139)
        func gap(_ i: Int) -> UInt64 { stamps[i + 1] - stamps[i] }
        #expect(gap(0) == 2_000_000) // the still page
        #expect((1...89).allSatisfy { gap($0) == 16_667 }) // the scroll's 1.5 s
        #expect(gap(90) == 500_000) // still, then typing
        #expect((91...134).allSatisfy { gap($0) == 100_000 }) // 10 keys a second
        #expect(gap(135) == 2_000_000) // still, then the next flick
        #expect(gap(136) == 16_667)
        #expect(allRects[0] == [full] && (1...90).allSatisfy { allRects[$0] == [full] } && allRects[136] == [full])
        // the first key opens a line mid-page; each after is its glyph and the caret
        let cellW = 4, cellH = 8, caretY = h * 3 / 5 / 16 * 16
        #expect(allRects[91] == [DirtyRect(x: 0, y: caretY, width: min(w, 8 + cellW * 81), height: cellH)])
        #expect((92...135).allSatisfy { allRects[$0] == [DirtyRect(x: 8 + ($0 - 91) * cellW, y: caretY, width: 2 * cellW, height: cellH)] })
        // a momentum scroll: fast to slow, about a screen in all
        #expect(steps.first == 5 && steps.last == 1 && zip(steps, steps.dropFirst()).allSatisfy { $0 >= $1 })
        #expect(steps.reduce(0, +) > h * 3 / 4)
    }
}
