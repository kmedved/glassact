import Foundation
import Testing
@testable import GlassActTransport

@Suite struct InProcTransportTests {
    private func faultyConfig(seed: UInt64) -> FaultConfig {
        var f = FaultConfig()
        f.dropPermille = 100
        f.dupPermille = 50
        f.reorderPermille = 200
        f.latencyMinUS = 5_000
        f.latencyMaxUS = 20_000
        f.seed = seed
        return f
    }

    private func deliveryLog(seed: UInt64) -> (bytes: [UInt8], times: [UInt64]) {
        let link = InProcLink(faults: faultyConfig(seed: seed))
        var bytes: [UInt8] = []
        var times: [UInt64] = []
        link.b.onDatagram = { data in
            bytes.append(data[0])
            times.append(link.nowUS)
        }
        for i in 0..<300 {
            link.a.sendDatagram(Data([UInt8(i & 0xFF)]))
            link.advance(toUS: UInt64(i) * 700)
        }
        link.advance(toUS: 10_000_000)
        return (bytes, times)
    }

    @Test func sameSeedReproducesTheSameDeliverySequence() {
        let first = deliveryLog(seed: 7)
        let second = deliveryLog(seed: 7)
        #expect(first.bytes == second.bytes)
        #expect(first.times == second.times)
        let other = deliveryLog(seed: 8)
        #expect(first.bytes != other.bytes || first.times != other.times)
    }

    @Test func dropRateIsApproximatelyConfigured() {
        var f = FaultConfig()
        f.dropPermille = 100
        f.seed = 3
        let link = InProcLink(faults: f)
        for _ in 0..<2000 {
            link.a.sendDatagram(Data([0]))
        }
        link.advance(toUS: 1_000_000)
        #expect(link.droppedDatagrams > 140 && link.droppedDatagrams < 260,
                "dropped \(link.droppedDatagrams)/2000 at 10%")
        #expect(link.deliveredDatagrams == 2000 - link.droppedDatagrams)
    }

    @Test func controlIsReliableOrderedUnderJitter() {
        let link = InProcLink(faults: faultyConfig(seed: 5))
        var received: [UInt8] = []
        link.b.onControl = { received.append($0[0]) }
        for i in 0..<100 {
            link.a.sendControl(Data([UInt8(i)]))
            link.advance(toUS: UInt64(i) * 300)
        }
        link.advance(toUS: 10_000_000)
        #expect(received == (0..<100).map { UInt8($0) }) // no loss, no reorder
    }

    @Test func datagramsDoReorderUnderJitter() {
        let link = InProcLink(faults: faultyConfig(seed: 11))
        var received: [UInt8] = []
        link.b.onDatagram = { received.append($0[0]) }
        for i in 0..<200 {
            link.a.sendDatagram(Data([UInt8(i & 0xFF)]))
            link.advance(toUS: UInt64(i) * 200)
        }
        link.advance(toUS: 10_000_000)
        var inversions = 0
        for i in 1..<received.count where received[i - 1] > received[i] {
            inversions += 1
        }
        #expect(inversions > 0, "expected at least one reordered delivery")
    }

    @Test func zeroFaultsDeliversEverythingInOrder() {
        let link = InProcLink()
        var received: [UInt8] = []
        link.b.onDatagram = { received.append($0[0]) }
        for i in 0..<50 {
            link.a.sendDatagram(Data([UInt8(i)]))
        }
        link.advance(toUS: 1)
        #expect(received == (0..<50).map { UInt8($0) })
        #expect(link.pendingEventCount == 0)
    }
}

@Suite struct InProcVideoTests {
    /// The video channel is reliable and FIFO within itself, independent of
    /// control, and never subject to datagram faults.
    @Test func videoChannelIsOrderedAndLossless() {
        var faults = FaultConfig()
        faults.dropPermille = 500 // datagram-only faults must not touch video
        faults.latencyMinUS = 1_000
        faults.latencyMaxUS = 1_000
        faults.seed = 5
        let link = InProcLink(faults: faults)
        var videoSeen: [Data] = []
        var controlSeen: [Data] = []
        link.b.onVideo = { videoSeen.append($0) }
        link.b.onControl = { controlSeen.append($0) }

        for i in 0..<50 {
            link.a.sendVideo(Data([UInt8(i)]))
        }
        link.a.sendControl(Data("ctl".utf8))
        link.advance(toUS: 10_000)
        #expect(videoSeen.count == 50)
        #expect(videoSeen == (0..<50).map { Data([UInt8($0)]) })
        #expect(controlSeen.count == 1)
        #expect(link.a.videoBacklogBytes == 0)
    }

    /// Behind a bottleneck, host video waits for room instead of dropping:
    /// it backs up in the send buffer (`videoBacklogBytes`), shares the
    /// queue with datagrams (which drop when it's full), arrives byte for
    /// byte and in order at the link's rate, and shows up in the modeled RTT.
    @Test func videoSharesTheBottleneck() {
        var faults = FaultConfig()
        faults.latencyMinUS = 50_000
        faults.latencyMaxUS = 50_000
        let link = InProcLink(faults: faults)
        let rate = 250_000 // 2 Mbit/s
        link.bottleneck = .init(bytesPerSecond: rate, bufferBytes: rate / 2) // 500 ms deep
        var stream: [UInt8] = []
        var lastArrival: UInt64 = 0
        link.b.onVideo = {
            stream.append(contentsOf: $0)
            lastArrival = link.nowUS
        }
        var datagramsSeen = 0
        link.b.onDatagram = { _ in datagramsSeen += 1 }

        let frame = 50_000 // 4 frames = 200 KB, 800 ms at the link's rate
        var sent: [UInt8] = []
        for i in 0..<4 {
            let message = [UInt8(i)] + (1..<frame).map { UInt8(truncatingIfNeeded: $0 &* 31 &+ i) }
            sent += message
            link.a.sendVideo(Data(message))
        }
        #expect(link.a.videoBacklogBytes == 4 * frame - rate / 2, "only the buffer's worth is in the network")
        for _ in 0..<20 { link.a.sendDatagram(Data(repeating: 0, count: 1000)) }
        #expect(link.bottleneckDroppedDatagrams == 20, "a buffer full of video leaves datagrams no room")

        link.advance(toUS: 2_000_000)
        #expect(stream == sent, "the same bytes, in order")
        #expect(link.a.videoBacklogBytes == 0)
        #expect(lastArrival >= 800_000 + 50_000 && lastArrival <= 900_000, "drained at the link's rate: \(lastArrival)")
        let rtt = link.a.transportRTT
        #expect(rtt.map { $0.smoothedUS > $0.minUS } == true, "queueing shows in the RTT: \(String(describing: rtt))")
        #expect(rtt?.minUS == 100_000, "minimum RTT is the path's: \(String(describing: rtt))")
    }

    /// Wave 9.1: behind a bottleneck a message reaches the viewer a packet at a time, each as it
    /// leaves the bottleneck (QUIC hands a stream's bytes up as they arrive): a 100 KB frame on
    /// an idle 40 Mbit/s link lands its first byte one packet's time after it's sent and its
    /// last 20 ms after — when the whole message used to land. Behind a backlog its first byte
    /// waits for the backlog. Without a bottleneck a message still arrives in one piece. A
    /// message counts as in flight until its last piece lands, and once lost with its stream.
    @Test func aMessagesFirstByteLandsAheadOfItsLast() {
        func run(backlogBytes: Int) -> (pieces: [(Int, UInt64)], stream: [UInt8], sent: [UInt8], link: InProcLink) {
            var faults = FaultConfig()
            faults.latencyMinUS = 2_000
            faults.latencyMaxUS = 2_000
            let link = InProcLink(faults: faults)
            link.bottleneck = .init(bytesPerSecond: 5_000_000, bufferBytes: 1 << 20) // 40 Mbit/s
            var pieces: [(Int, UInt64)] = []
            var stream: [UInt8] = []
            link.b.onVideo = {
                pieces.append(($0.count, link.nowUS))
                stream.append(contentsOf: $0)
            }
            link.advance(toUS: 1_000_000)
            if backlogBytes > 0 { link.a.sendVideo(Data(repeating: 0xEE, count: backlogBytes)) }
            let frame = (0..<100_000).map { UInt8(truncatingIfNeeded: $0 &* 7) }
            link.a.sendVideo(Data(frame))
            link.advance(toUS: 2_000_000)
            return (pieces, stream, [UInt8](repeating: 0xEE, count: backlogBytes) + frame, link)
        }
        let idle = run(backlogBytes: 0)
        #expect(idle.stream == idle.sent)
        #expect(idle.pieces.allSatisfy { $0.0 <= 1200 } && idle.pieces.count == (100_000 + 1199) / 1200)
        let first = idle.pieces.first?.1 ?? 0, last = idle.pieces.last?.1 ?? 0
        #expect(first <= 1_000_000 + 2_000 + 300, "first byte: latency + one packet, \(first)")
        #expect(last == 1_000_000 + 2_000 + 20_000, "last byte: latency + 100 KB at 5 MB/s, \(last)")

        // 100 KB already in the bottleneck: the frame's first byte waits 20 ms behind it.
        let queued = run(backlogBytes: 100_000)
        #expect(queued.stream == queued.sent)
        let frameFirst = queued.pieces.dropFirst(84).first?.1 ?? 0 // (pieces 0–83: the backlog)
        #expect(frameFirst >= 1_000_000 + 2_000 + 20_000 && frameFirst <= 1_000_000 + 2_000 + 20_300,
                "the backlog's 20 ms, \(frameFirst)")

        // Without a bottleneck: one piece.
        let plain = InProcLink()
        var plainPieces = 0
        plain.b.onVideo = { _ in plainPieces += 1 }
        plain.a.sendVideo(Data(repeating: 1, count: 100_000))
        plain.advance(toUS: 10_000)
        #expect(plainPieces == 1)

        // Half delivered: one message in flight, one lost with the stream.
        let half = InProcLink()
        half.bottleneck = .init(bytesPerSecond: 5_000_000, bufferBytes: 1 << 20)
        var halfBytes = 0
        half.b.onVideo = { halfBytes += $0.count }
        half.a.sendVideo(Data(repeating: 2, count: 100_000))
        half.advance(toUS: 10_000)
        #expect(halfBytes > 0 && halfBytes < 100_000)
        #expect(half.pendingVideoCount == 1)
        #expect(half.dropVideoInFlight() == 1)
        #expect(half.pendingVideoCount == 0)
    }

    /// Wi-Fi power save (#143, #144): a packet for an idle viewer waits for
    /// its radio to wake, and everything arriving meanwhile goes with it; a
    /// busy path stays fast. The modeled RTT sees the waits, with no
    /// bottleneck. Seeded: the same run delivers at the same times.
    @Test func powerSaveDelaysAnIdlePath() {
        func run(seed: UInt64) -> [UInt64] {
            var faults = FaultConfig()
            faults.latencyMinUS = 2_000
            faults.latencyMaxUS = 2_000
            faults.powerSaveWakeMinUS = 10_000
            faults.powerSaveWakeMaxUS = 120_000
            faults.seed = seed
            let link = InProcLink(faults: faults)
            var arrivals: [UInt64] = []
            link.b.onDatagram = { _ in arrivals.append(link.nowUS) }
            for burst in 0..<10 { // a 1 s gap, then 20 datagrams 5 ms apart
                let start = UInt64(burst) * 1_000_000
                link.advance(toUS: start)
                link.a.sendControl(Data([0])) // a reliable send to a sleeping radio: an RTT sample
                for i in 0..<20 {
                    link.advance(toUS: start + UInt64(i) * 5_000)
                    link.a.sendDatagram(Data([UInt8(i)]))
                }
            }
            link.advance(toUS: 11_000_000)
            #expect(link.powerSaveWakes == 10, "one wake per burst after a gap: \(link.powerSaveWakes)")
            let rtt = link.a.transportRTT
            #expect(rtt.map { $0.smoothedUS > $0.minUS } == true, "the RTT swings: \(String(describing: rtt))")
            return arrivals
        }
        let arrivals = run(seed: 3)
        #expect(arrivals.count == 200)
        for burst in 0..<10 {
            let sent = UInt64(burst) * 1_000_000
            let first = arrivals[burst * 20], last = arrivals[burst * 20 + 19]
            #expect(first >= sent + 12_000 && first <= sent + 122_000, "the first waits for the wake: \(first - sent) µs")
            #expect(last == sent + 95_000 + 2_000 || last == arrivals[burst * 20 + 18],
                    "awake, the rest arrive at the path's latency (or with the wake)")
        }
        #expect(run(seed: 3) == arrivals, "deterministic")
    }

    /// Without a bottleneck nothing models an RTT: the engine falls back to
    /// PING, as before.
    @Test func noBottleneckNoTransportRTT() {
        let link = InProcLink()
        link.a.sendVideo(Data([1]))
        link.advance(toUS: 1_000)
        #expect(link.a.transportRTT == nil)
    }
}

/// A UDP socket's refused sends, by `errno` (`UDPSocket.sendErrors`).
@Suite struct UDPSendErrorsTests {
    @Test func refusalsCountByKind() {
        var e = UDPSendErrors()
        #expect(e.total == 0 && e.lastErrno == 0)
        e.note(EAGAIN)
        e.note(EWOULDBLOCK) // the same errno on Darwin
        e.note(ENOBUFS)
        e.note(EMSGSIZE)
        e.note(EHOSTUNREACH)
        #expect(e.wouldBlock == 2 && e.noBuffers == 1 && e.messageTooBig == 1 && e.other == 1 && e.total == 5)
        #expect(e.lastErrno == EHOSTUNREACH)
    }
}

/// Wave 6's A/B knobs: a UserDefaults bool the environment overrides.
@Suite struct RuntimeToggleTests {
    @Test func theEnvironmentWinsWhenItSaysSomething() {
        for word in ["1", "true", "YES", " on "] {
            #expect(RuntimeToggle.resolve(environment: word, defaults: false), "\(word)")
        }
        for word in ["0", "false", "No", "off"] {
            #expect(!RuntimeToggle.resolve(environment: word, defaults: true), "\(word)")
        }
        #expect(RuntimeToggle.resolve(environment: nil, defaults: true))
        #expect(!RuntimeToggle.resolve(environment: nil, defaults: false))
        #expect(RuntimeToggle.resolve(environment: "maybe", defaults: true), "an unknown word is ignored")
    }

    /// Every Host toggle is in its session's `experiments` line, the Wave 7 ones included.
    @Test func theHostExperimentsLineNamesEveryToggle() {
        let line = RuntimeToggle.logLine(RuntimeToggle.hostExperiments)
        #expect(line.contains("glassact.transport.wifiTightPacerBurst=\(RuntimeToggle.wifiTightPacerBurst.isOn ? "on" : "off")"))
        #expect(RuntimeToggle.wifiTightPacerBurst.environmentVariable == "GLASSACT_WIFI_TIGHT_PACER_BURST")
        #expect(line.split(separator: " ").count == RuntimeToggle.hostExperiments.count)
        let viewer = RuntimeToggle.logLine(RuntimeToggle.viewerExperiments)
        #expect(viewer.contains("glassact.viewer.gatewayKeepAwake=off"))
        #expect(viewer.split(separator: " ").count == RuntimeToggle.viewerExperiments.count)
    }

    /// Wave 10A's thin-link pacer burst: a transport toggle each side reads for its own connection,
    /// named as documented, off by default, in both sides' `experiments` lines.
    @Test func theThinLinkPacerBurstIsInBothExperimentsLines() {
        let toggle = RuntimeToggle.thinLinkPacerBurst
        #expect(toggle.defaultsKey == "glassact.transport.thinLinkPacerBurst")
        #expect(toggle.environmentVariable == "GLASSACT_THIN_LINK_PACER_BURST")
        #expect(!toggle.defaultOn)
        #expect(RuntimeToggle.hostExperiments.contains(toggle) && RuntimeToggle.viewerExperiments.contains(toggle))
        let field = "glassact.transport.thinLinkPacerBurst=\(toggle.isOn ? "on" : "off")"
        #expect(RuntimeToggle.logLine(RuntimeToggle.hostExperiments).contains(field))
        #expect(RuntimeToggle.logLine(RuntimeToggle.viewerExperiments).contains(field))
    }

    /// Wave 10C-2's zero-copy GPU composite: a Viewer toggle, named as documented, on by default on
    /// Apple-silicon Macs since Wave 11 and physical iPhones and iPads since Wave 13A (as
    /// `viewerNativeYUVDecode`; not Intel Macs or the iOS Simulator), in the Viewer's `experiments`
    /// line only.
    @Test func theZeroCopyGPUCompositeIsAViewerToggleOnByDefaultOnAppleSilicon() {
        let toggle = RuntimeToggle.viewerZeroCopyGPUComposite
        #expect(toggle.defaultsKey == "glassact.viewer.zeroCopyGPUComposite")
        #expect(toggle.environmentVariable == "GLASSACT_VIEWER_ZERO_COPY_GPU_COMPOSITE")
        #if (os(macOS) || (os(iOS) && !targetEnvironment(simulator))) && arch(arm64)
        #expect(toggle.defaultOn)
        #else
        #expect(!toggle.defaultOn)
        #endif
        #expect(toggle.defaultOn == RuntimeToggle.viewerNativeYUVDecode.defaultOn, "the same platforms")
        #expect(RuntimeToggle.viewerExperiments.contains(toggle) && !RuntimeToggle.hostExperiments.contains(toggle))
        #expect(RuntimeToggle.logLine(RuntimeToggle.viewerExperiments)
            .contains("glassact.viewer.zeroCopyGPUComposite=\(toggle.isOn ? "on" : "off")"))
    }

    /// Wave 9's defaults: the macOS live-proven toggles are on; forward-OWD steering and telemetry
    /// stay off until sparse/stall/ambient-delay qualification passes, and Wave 10A's thin-link
    /// pacer burst until it's benched. Wave 11 turns Wave 10C-2's zero-copy GPU composite on where
    /// `viewerNativeYUVDecode` is (Apple-silicon Macs); Intel Macs hold those two opt-in. Wave 11.6
    /// turns the motion scale and thin-link motion relief on everywhere (live Wi-Fi and 5G Slice 3).
    /// Wave 13A turns `fastColdConnect` and `viewerScrollPhases` on on iOS/iPadOS (scroll phases stay
    /// off on macOS), and native 4:2:0 decode and the GPU composite on physical iPhones and iPads (the
    /// Simulator holds them opt-in). Either way the environment or UserDefaults still turns each one
    /// off or on for an A/B.
    @Test func theLiveProvenTogglesAreOnByDefaultAndTheRestOff() {
        #if os(macOS) && arch(arm64)
        let on: [RuntimeToggle] = [.hostGatewayKeepAwake, .probedPMTU1452, .wifiTightPacerBurst, .hostFastFocusSettle,
                                   .hostLANHeadroomUnlock, .fastColdConnect, .hostHotTileFastCodec,
                                   .viewerNativeYUVDecode, .viewerZeroCopyGPUComposite,
                                   .hostMotionScaleLadder, .hostThinLinkMotionRelief]
        let off: [RuntimeToggle] = [.viewerGatewayKeepAwake, .wifiVideoServiceType, .hostLosslessScrollLease,
                                    .hostVideoGenerationSkip, .hostForwardOWDQueueControl, .hostForwardOWDTelemetry,
                                    .hostVideoHEVC444, .viewerVideoHEVC444, .viewerScrollPhases, .thinLinkPacerBurst,
                                    .hostThinLinkSettleBudget, .hostThinLinkHoldVideo,
                                    .hostVideoBurstBound,
                                    .hostVideoSessionReuse,
                                    .hostTwoTickVideoForm, .hostIdleRegionLossless,
                                    .hostExpressTileSlot,
                                    .hostInputInjectionQueue, .hostVideoIdleStamps]
        #elseif os(macOS)
        let on: [RuntimeToggle] = [.hostGatewayKeepAwake, .probedPMTU1452, .wifiTightPacerBurst, .hostFastFocusSettle,
                                   .hostLANHeadroomUnlock, .fastColdConnect, .hostHotTileFastCodec,
                                   .hostMotionScaleLadder, .hostThinLinkMotionRelief]
        let off: [RuntimeToggle] = [.viewerGatewayKeepAwake, .wifiVideoServiceType, .hostLosslessScrollLease,
                                    .hostVideoGenerationSkip, .hostForwardOWDQueueControl, .hostForwardOWDTelemetry,
                                    .hostVideoHEVC444, .viewerVideoHEVC444, .viewerScrollPhases,
                                    .viewerNativeYUVDecode, .thinLinkPacerBurst, .hostThinLinkSettleBudget, .hostThinLinkHoldVideo,
                                    .viewerZeroCopyGPUComposite,
                                    .hostVideoBurstBound,
                                    .hostVideoSessionReuse,
                                    .hostTwoTickVideoForm, .hostIdleRegionLossless,
                                    .hostExpressTileSlot,
                                    .hostInputInjectionQueue, .hostVideoIdleStamps]
        #elseif os(iOS) && !targetEnvironment(simulator) && arch(arm64)
        let on: [RuntimeToggle] = [.hostGatewayKeepAwake, .probedPMTU1452, .wifiTightPacerBurst, .hostFastFocusSettle,
                                   .hostLANHeadroomUnlock, .fastColdConnect, .hostHotTileFastCodec,
                                   .viewerNativeYUVDecode, .viewerZeroCopyGPUComposite, .viewerScrollPhases,
                                   .hostMotionScaleLadder, .hostThinLinkMotionRelief]
        let off: [RuntimeToggle] = [.viewerGatewayKeepAwake, .wifiVideoServiceType, .hostLosslessScrollLease,
                                    .hostVideoGenerationSkip, .hostForwardOWDQueueControl, .hostForwardOWDTelemetry,
                                    .hostVideoHEVC444, .viewerVideoHEVC444, .thinLinkPacerBurst,
                                    .hostThinLinkSettleBudget, .hostThinLinkHoldVideo,
                                    .hostVideoBurstBound,
                                    .hostVideoSessionReuse,
                                    .hostTwoTickVideoForm, .hostIdleRegionLossless,
                                    .hostExpressTileSlot,
                                    .hostInputInjectionQueue, .hostVideoIdleStamps]
        #else  // the iOS Simulator
        let on: [RuntimeToggle] = [.hostGatewayKeepAwake, .probedPMTU1452, .wifiTightPacerBurst, .hostFastFocusSettle,
                                   .hostLANHeadroomUnlock, .fastColdConnect, .hostHotTileFastCodec, .viewerScrollPhases,
                                   .hostMotionScaleLadder, .hostThinLinkMotionRelief]
        let off: [RuntimeToggle] = [.viewerGatewayKeepAwake, .wifiVideoServiceType, .hostLosslessScrollLease,
                                    .hostVideoGenerationSkip, .hostForwardOWDQueueControl, .hostForwardOWDTelemetry,
                                    .hostVideoHEVC444, .viewerVideoHEVC444,
                                    .viewerNativeYUVDecode, .thinLinkPacerBurst, .hostThinLinkSettleBudget, .hostThinLinkHoldVideo,
                                    .viewerZeroCopyGPUComposite,
                                    .hostVideoBurstBound,
                                    .hostVideoSessionReuse,
                                    .hostTwoTickVideoForm, .hostIdleRegionLossless,
                                    .hostExpressTileSlot,
                                    .hostInputInjectionQueue, .hostVideoIdleStamps]
        #endif
        for toggle in on { #expect(toggle.defaultOn, "\(toggle.defaultsKey)") }
        for toggle in off { #expect(!toggle.defaultOn, "\(toggle.defaultsKey)") }
        let listed = Set((RuntimeToggle.hostExperiments + RuntimeToggle.viewerExperiments).map(\.defaultsKey))
        #expect(listed == Set((on + off).map(\.defaultsKey)), "every A/B toggle has its default decided here")
    }

    /// Wave 8.2 + 9.2's Viewer toggle: on by default on Apple-silicon Macs and (Wave 13A) physical
    /// iPhones and iPads (off on Intel Macs and the iOS Simulator), named as documented, and in the
    /// Viewer's `experiments` line. (Wave 9 removed the other two, pre-tick prep and the playout pacer.)
    @Test func theViewerExperimentsLineNamesTheWave82Toggles() {
        let viewer = RuntimeToggle.logLine(RuntimeToggle.viewerExperiments)
        let toggles: [(RuntimeToggle, String, String)] = [
            (.viewerNativeYUVDecode, "glassact.viewer.nativeYUVDecode", "GLASSACT_VIEWER_NATIVE_YUV_DECODE"),
        ]
        #if (os(macOS) || (os(iOS) && !targetEnvironment(simulator))) && arch(arm64)
        let expectedDefault = true
        let expectedField = "on"
        #else
        let expectedDefault = false
        let expectedField = "off"
        #endif
        for (toggle, key, variable) in toggles {
            #expect(toggle.defaultsKey == key && toggle.environmentVariable == variable && toggle.defaultOn == expectedDefault)
            #expect(viewer.contains("\(key)=\(expectedField)"))
        }
        #expect(!viewer.contains("preTickPrep") && !viewer.contains("motionPlayoutDelay"))
    }

    /// Wave 7.1's timer: under the tight burst a pacing wake a few ms out keeps a 200 µs slide and at
    /// most 250 µs of leeway; anything else (or the toggle off) as before.
    @Test func theTightBurstKeepsShortPacingWakesApart() {
        #expect(RustQUICConnection.timerSlack(deltaUS: 900, tightBurst: false) == (2_000, 225))
        #expect(RustQUICConnection.timerSlack(deltaUS: 900, tightBurst: true) == (200, 112))
        #expect(RustQUICConnection.timerSlack(deltaUS: 3_999, tightBurst: true) == (200, 250))
        #expect(RustQUICConnection.timerSlack(deltaUS: 400, tightBurst: true) == (200, 100))
        #expect(RustQUICConnection.timerSlack(deltaUS: 4_000, tightBurst: true) == (2_000, 1_000),
                "a PTO or idle deadline: as before")
        #expect(RustQUICConnection.timerSlack(deltaUS: 50_000_000, tightBurst: true) == (2_000, 1_000))
    }

    @Test func theVideoServiceTypeMarksASocket() {
        let fd = socket(AF_INET6, SOCK_DGRAM, IPPROTO_UDP)
        #expect(fd >= 0)
        defer { close(fd) }
        #expect(UDPSocket.serviceType(of: fd) == NET_SERVICE_TYPE_BE, "best effort unless marked")
        #expect(UDPSocket.markVideoServiceType(fd))
        #expect(UDPSocket.serviceType(of: fd) == NET_SERVICE_TYPE_VI)
    }
}

/// Path MTU probing's socket side (`RuntimeToggle.probedPMTU1452`): "don't fragment", so a probe too
/// big for the route fails to send instead of leaving in fragments.
@Suite struct DontFragmentTests {
    @Test func bothFamiliesTakeIt() {
        for family in [AF_INET6, AF_INET] {
            let fd = socket(family, SOCK_DGRAM, IPPROTO_UDP)
            #expect(fd >= 0)
            defer { close(fd) }
            #expect(!UDPSocket.dontFragment(of: fd, family: family), "off by default")
            #expect(UDPSocket.setDontFragment(fd, family: family))
            #expect(UDPSocket.dontFragment(of: fd, family: family))
        }
    }

    /// A dual-stack listener's IPv4-mapped packets honor it too: an oversize send fails (on loopback,
    /// whose MTU is 16 KB, a 20 KB datagram).
    @Test func aDualStackSocketRefusesAnOversizeMappedSend() {
        let fd = socket(AF_INET6, SOCK_DGRAM, IPPROTO_UDP)
        defer { close(fd) }
        var zero: Int32 = 0
        _ = setsockopt(fd, IPPROTO_IPV6, IPV6_V6ONLY, &zero, socklen_t(MemoryLayout<Int32>.size))
        #expect(UDPSocket.setDontFragment(fd, family: AF_INET6))
        var addr = sockaddr_in6()
        addr.sin6_len = UInt8(MemoryLayout<sockaddr_in6>.size)
        addr.sin6_family = sa_family_t(AF_INET6)
        addr.sin6_port = UInt16(9).bigEndian
        _ = inet_pton(AF_INET6, "::ffff:127.0.0.1", &addr.sin6_addr)
        let big = [UInt8](repeating: 0, count: 20_000)
        let sent = withUnsafePointer(to: &addr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                sendto(fd, big, big.count, 0, $0, socklen_t(MemoryLayout<sockaddr_in6>.size))
            }
        }
        #expect(sent < 0 && errno == EMSGSIZE, "sent \(sent), errno \(errno)")
    }
}
