import CoreMedia
import Foundation
import Testing
import VideoToolbox
import GlassActTransport
import GlassActWire
@testable import GlassActCore
import GlassActTestSupport

/// HEVC 4:4:4 regions (darko-display Wave 7.5, `WireCaps.videoHEVC444`, §4.6, §15): both sides'
/// toggles, off by default; the Viewer's offer gated on its hardware decode; the Host's choice made
/// once, at the region's formation, on the link's proven headroom, falling back to 4:2:0 when the
/// encoder refuses. The rig's mock 0x7F stands in for HEVC (its caps bit), as elsewhere.
@Suite struct HEVC444Tests {
    static let hevc = MockVideoEncoder.mockCodecID

    /// The mock codec, and whether the encoder takes 4:4:4: what the engine asked it, and when.
    final class ChromaEncoder: VideoRegionEncoder {
        let inner: MockVideoEncoder
        let accepts: Bool
        /// The engine's `setChroma444` argument; nil: never asked.
        private(set) var asked: Bool?
        private(set) var askedBeforeStart = false
        private(set) var started = false
        private var active = false

        init(codecID: UInt8, accepts: Bool) {
            inner = MockVideoEncoder(codecID: codecID)
            self.accepts = accepts
        }

        var codecID: UInt8 { inner.codecID }
        func setChroma444(_ wanted: Bool) {
            asked = wanted
            askedBeforeStart = !started
        }
        var chroma444Active: Bool { active }
        func start(width: Int, height: Int, onFrame: @escaping ([UInt8], Bool, [UInt8]?) -> Void) -> Bool {
            started = inner.start(width: width, height: height, onFrame: onFrame)
            active = started && asked == true && accepts
            return started
        }
        func encode(bgra: UnsafeRawBufferPointer, forceSync: Bool, timeUS: UInt64) {
            inner.encode(bgra: bgra, forceSync: forceSync, timeUS: timeUS)
        }
        func stop() { inner.stop() }
    }

    /// A session with the mock codec; `viewerOffers`: the Viewer's HELLO_OK carries bit 26.
    static func session(host: Bool, viewerOffers: Bool, accepts: Bool = true,
                        made: @escaping (ChromaEncoder) -> Void = { _ in }) -> Harness {
        let decoders = ViewerVideoDecoders(caps: WireCaps.bit(forVideoCodec: hevc)
                                           | (viewerOffers ? WireCaps.videoHEVC444 : 0)) { _ in MockVideoDecoder() }
        return Harness(width: 640, height: 384, video: true, hostCodecs: [hevc],
                       encoderFactory: { codec in
                           let e = ChromaEncoder(codecID: codec, accepts: accepts)
                           made(e)
                           return e
                       },
                       viewerDecoders: decoders, hostHEVC444: host)
    }

    /// A fast, clean link: a modeled bottleneck far above video (so the transport has an RTT and the
    /// path no standing queue), the cold start through it and settled (its region, which formed
    /// before any reading, dissolved), then a RECEIVED reading of 80 Mbit/s.
    static func provenFastLink(_ h: Harness, _ rng: inout SplitMix64) {
        h.link.bottleneck = .init(bytesPerSecond: 200_000_000, bufferBytes: 8 << 20)
        h.frame.fillRandom(&rng)
        h.encodeFrame()
        h.settle()
        let t: UInt64 = 1 << 40 // a report clock past the Viewer's own
        h.host.linkEstimate.noteReceived(bytes: 0, viewerTUS: t, nowUS: h.now, queued: false)
        h.host.linkEstimate.noteReceived(bytes: 10_000_000, viewerTUS: t + 1_000_000, nowUS: h.now, queued: false)
    }

    /// Motion that forms the full-screen region.
    static func formRegion(_ h: Harness, _ rng: inout SplitMix64) {
        for _ in 0..<30 where h.host.activeVideoRegionCount == 0 {
            h.frame.fillRandom(&rng)
            h.encodeFrame()
            h.run(untilUS: h.now + 16_667)
        }
        h.run(untilUS: h.now + 100_000)
    }

    // MARK: Wire and toggles

    @Test func bit26IsTheForksAndFree() {
        #expect(WireCaps.videoHEVC444 == 1 << 26)
        let others: [UInt32] = [WireCaps.videoHEVC, WireCaps.videoAV1, WireCaps.deliveryReports,
                                WireCaps.smoothnessPreference, WireCaps.cursor, WireCaps.geometryFinal,
                                WireCaps.windowList, WireCaps.videoAV1GlassAct, WireCaps.videoReducedFrames,
                                WireCaps.logUpload, WireCaps.virtualDisplay, WireCaps.agentControl,
                                WireCaps.hostDisplaySize, WireCaps.displayList, 1 << 24]
        #expect(others.allSatisfy { $0 & WireCaps.videoHEVC444 == 0 })
    }

    @Test func bothTogglesAreOffByDefaultAndLogged() {
        #expect(RuntimeToggle.hostVideoHEVC444.defaultsKey == "glassact.host.videoHEVC444")
        #expect(RuntimeToggle.hostVideoHEVC444.environmentVariable == "GLASSACT_HOST_VIDEO_HEVC_444")
        #expect(RuntimeToggle.viewerVideoHEVC444.defaultsKey == "glassact.viewer.videoHEVC444")
        #expect(RuntimeToggle.viewerVideoHEVC444.environmentVariable == "GLASSACT_VIEWER_VIDEO_HEVC_444")
        #expect(!RuntimeToggle.hostVideoHEVC444.defaultOn && !RuntimeToggle.viewerVideoHEVC444.defaultOn)
        #expect(RuntimeToggle.hostExperiments.contains(RuntimeToggle.hostVideoHEVC444))
        #expect(RuntimeToggle.viewerExperiments.contains(RuntimeToggle.viewerVideoHEVC444))
    }

    // MARK: The Viewer's offer

    /// Bit 26 only with the toggle and the hardware's 4:4:4 decode; the probe isn't run with the
    /// toggle off.
    @Test func theViewerOffersItOnlyOptedInAndWhereItDecodesIt() {
        var probed = 0
        func probe(_ answer: Bool) -> Bool {
            probed += 1
            return answer
        }
        // (outside #expect, which evaluates a call's arguments itself to show them)
        let off = ViewerVideoDecoders.offersHEVC444(optIn: false, canDecode: probe(true))
        #expect(!off)
        #expect(probed == 0, "off: no probe session at all")
        let noHardware = ViewerVideoDecoders.offersHEVC444(optIn: true, canDecode: probe(false))
        let on = ViewerVideoDecoders.offersHEVC444(optIn: true, canDecode: probe(true))
        #expect(!noHardware && on)
        #expect(probed == 2)

        let hardware: @Sendable () -> any VideoRegionDecoder = { VTRegionDecoder() }
        for av1 in [false, true] {
            let with = ViewerVideoDecoders.offer(av1: av1, hardwareAV1: true, hardware: hardware, glassActAV1: nil,
                                                 hevc444: true)
            let without = ViewerVideoDecoders.offer(av1: av1, hardwareAV1: true, hardware: hardware, glassActAV1: nil)
            #expect(with.caps & WireCaps.videoHEVC444 != 0)
            #expect(without.caps & WireCaps.videoHEVC444 == 0)
            #expect(with.caps & ~WireCaps.videoHEVC444 == without.caps, "nothing else changes")
            #expect(with.decoder(forCodec: VideoCodec.hevc) is VTRegionDecoder, "the same HEVC decoder takes 4:4:4")
        }
        // The toggle is off in the test process: the stock offer is unchanged.
        #expect(!ViewerVideoDecoders.offerHEVC444)
        #expect(ViewerVideoDecoders.videoToolbox(av1: false).caps & WireCaps.videoHEVC444 == 0)
    }

    // MARK: Negotiation

    @Test func itNegotiatesOnlyWhenBothSidesOfferIt() {
        let mockHEVC = [Self.hevc], av1Only = [MockVideoEncoder.mockAltCodecID]
        #expect(HostEngine.negotiatesHEVC444(hostOffers: true, viewerCaps: WireCaps.videoHEVC444, negotiatedCodecs: mockHEVC))
        #expect(!HostEngine.negotiatesHEVC444(hostOffers: false, viewerCaps: WireCaps.videoHEVC444, negotiatedCodecs: mockHEVC))
        #expect(!HostEngine.negotiatesHEVC444(hostOffers: true, viewerCaps: WireCaps.videoHEVC, negotiatedCodecs: mockHEVC))
        #expect(!HostEngine.negotiatesHEVC444(hostOffers: true, viewerCaps: WireCaps.videoHEVC444, negotiatedCodecs: av1Only),
                "no HEVC, no HEVC 4:4:4")

        for (host, viewer) in [(true, true), (true, false), (false, true), (false, false)] {
            let h = Self.session(host: host, viewerOffers: viewer)
            #expect(h.viewer.state == .running)
            #expect((h.viewer.hostCaps & WireCaps.videoHEVC444 != 0) == host, "HELLO carries the Host's bit")
            #expect(h.host.hevc444Negotiated == (host && viewer), "host \(host) viewer \(viewer)")
        }
    }

    // MARK: The Host's choice, at formation

    /// Both sides, a proven fast link: the region's encoder is asked for 4:4:4 before it starts,
    /// takes it, and the region runs; the canvas still settles exact.
    @Test func aRegionFormsFourFourFourWithBothSidesAndHeadroom() {
        var rng = SplitMix64(seed: 75)
        var encoders: [ChromaEncoder] = []
        let h = Self.session(host: true, viewerOffers: true) { encoders.append($0) }
        Self.provenFastLink(h, &rng)
        #expect(h.host.hevc444Headroom(nowUS: h.now).proven, "setup: the link proved its headroom")
        var logged: [String] = []
        h.host.onVideoCodecChanged = { if $0 != nil { logged.append(h.host.regionChroma.logField) } }
        let starts = h.viewer.stats.videoStarts
        Self.formRegion(h, &rng)
        #expect(h.host.activeVideoCodec == Self.hevc)
        #expect(encoders.last?.asked == true && encoders.last?.askedBeforeStart == true)
        #expect(h.host.regionChroma == .full)
        #expect(logged == ["chroma=4:4:4"])
        #expect(h.host.stats.videoRegionsHEVC444 == 1)
        #expect(h.viewer.stats.videoStarts == starts + 1 && h.viewer.stats.videoDecodeFailures == 0)
        #expect(h.settle())
        #expect(h.canvasMatchesFrame())
    }

    /// The encoder refuses the profile: the region runs 4:2:0, as before, and says why.
    @Test func aRefusingEncoderFallsBackToFourTwoZero() {
        var rng = SplitMix64(seed: 76)
        var encoders: [ChromaEncoder] = []
        let h = Self.session(host: true, viewerOffers: true, accepts: false) { encoders.append($0) }
        Self.provenFastLink(h, &rng)
        Self.formRegion(h, &rng)
        #expect(h.host.activeVideoCodec == Self.hevc, "the region formed anyway")
        #expect(encoders.last?.asked == true && encoders.last?.chroma444Active == false)
        #expect(h.host.regionChroma == .encoderRefused)
        #expect(h.host.regionChroma.logField == "chroma=4:2:0 (encoder refused 4:4:4)")
        #expect(h.host.stats.videoRegionsHEVC444 == 0)
        #expect(h.viewer.stats.videoDecodeFailures == 0)
        #expect(h.settle())
        #expect(h.canvasMatchesFrame())
    }

    /// Without the headroom (the cold start, before any RECEIVED report) the encoder is never asked.
    @Test func withoutHeadroomTheEncoderIsNeverAsked() {
        var rng = SplitMix64(seed: 77)
        var encoders: [ChromaEncoder] = []
        let h = Self.session(host: true, viewerOffers: true) { encoders.append($0) }
        #expect(h.host.hevc444Negotiated)
        Self.formRegion(h, &rng)
        #expect(h.host.activeVideoCodec == Self.hevc)
        #expect(!encoders.isEmpty && encoders.allSatisfy { $0.asked == nil })
        guard case let .noHeadroom(reading) = h.host.regionChroma else {
            Issue.record("expected noHeadroom, got \(h.host.regionChroma)")
            return
        }
        #expect(!reading.proven)
        #expect(h.host.regionChroma.logField.hasPrefix("chroma=4:2:0 (headroom: rx "))
    }

    /// Either side without it: never asked, whatever the link.
    @Test func eitherSideMissingKeepsFourTwoZero() {
        for (host, viewer) in [(true, false), (false, true)] {
            var rng = SplitMix64(seed: 78)
            var encoders: [ChromaEncoder] = []
            let h = Self.session(host: host, viewerOffers: viewer) { encoders.append($0) }
            Self.provenFastLink(h, &rng)
            Self.formRegion(h, &rng)
            #expect(h.host.activeVideoCodec == Self.hevc)
            #expect(!encoders.isEmpty && encoders.allSatisfy { $0.asked == nil }, "host \(host) viewer \(viewer)")
            #expect(h.host.regionChroma == (host ? .notNegotiated : .off))
            #expect(h.host.regionChroma.logField == (host ? "chroma=4:2:0 (viewer didn't offer 4:4:4)" : ""))
        }
    }

    // MARK: The headroom gate

    @Test func theHeadroomGateNeedsSixtyMegabitsAndACleanPath() {
        let mbit60 = HEVC444Headroom.minBitsPerSecond / 8
        func gate(_ delivered: Int, _ capacity: Int = 0, _ queueUS: UInt64? = 5_000) -> Bool {
            HEVC444Headroom(deliveredBytesPerSecond: delivered, capacityBytesPerSecond: capacity,
                            standingQueueUS: queueUS).proven
        }
        #expect(HEVC444Headroom.minBitsPerSecond == 60_000_000)
        #expect(gate(mbit60), "60 Mbit/s delivered, no ceiling, no queue")
        #expect(!gate(mbit60 - 1), "under 60")
        #expect(!gate(0), "no reading")
        #expect(gate(mbit60, mbit60), "a ceiling at 60 is room")
        #expect(!gate(2 * mbit60, mbit60 - 1), "a queued reading under 60 in the last minute")
        #expect(!gate(mbit60, 0, nil), "no queue reading: unproven")
        #expect(gate(mbit60, 0, HEVC444Headroom.maxQueueUS - 1))
        #expect(!gate(mbit60, 0, HEVC444Headroom.maxQueueUS), "a standing queue")
        #expect(HEVC444Headroom.maxQueueUS == 30_000)
    }

    /// The choice, case by case, and its log field.
    @Test func theChoiceSaysWhy() {
        let proven = HEVC444Headroom(deliveredBytesPerSecond: 10_000_000, capacityBytesPerSecond: 0, standingQueueUS: 2_000)
        let thin = HEVC444Headroom(deliveredBytesPerSecond: 5_000_000, capacityBytesPerSecond: 4_000_000,
                                   standingQueueUS: 41_000)
        func choice(toggle: Bool = true, negotiated: Bool = true, hevc: Bool = true, headroom: HEVC444Headroom?,
                    asked: Bool = true, active: Bool = true) -> HEVC444Choice {
            HostEngine.hevc444Choice(toggle: toggle, negotiated: negotiated, hevc: hevc, headroom: headroom,
                                     asked: asked, active: active)
        }
        #expect(choice(headroom: proven) == .full)
        #expect(choice(toggle: false, headroom: proven) == .off)
        #expect(choice(hevc: false, headroom: proven, asked: false, active: false) == .off, "AV1")
        #expect(choice(negotiated: false, headroom: nil, asked: false, active: false) == .notNegotiated)
        #expect(choice(headroom: thin, asked: false, active: false) == .noHeadroom(thin))
        #expect(choice(headroom: proven, active: false) == .encoderRefused)
        #expect(HEVC444Choice.full.logField == "chroma=4:4:4")
        #expect(HEVC444Choice.off.logField.isEmpty)
        #expect(HEVC444Choice.noHeadroom(thin).logField
                == "chroma=4:2:0 (headroom: rx 40.0 cap 32.0 Mbit/s, queue 41 ms; needs 60 Mbit/s, queue < 30 ms)")
    }
}

/// The real thing (VideoToolbox): the decoder probe's stream, the probe itself, and the encoder's
/// 4:4:4 against 4:2:0 on coloured detail.
@Suite struct HEVC444VideoToolboxTests {
    /// (profile_idc, chroma_format_idc) of the SPS in a config record (`{count, {len u16 LE, NAL}}`),
    /// for an SPS with one sub-layer (VideoToolbox's).
    static func spsChroma(_ config: [UInt8]) -> (profile: Int, chroma: Int)? {
        var i = 1
        for _ in 0..<Int(config.first ?? 0) {
            guard i + 2 <= config.count else { return nil }
            let len = Int(config[i]) | Int(config[i + 1]) << 8
            i += 2
            guard i + len <= config.count else { return nil }
            let nal = Array(config[i..<(i + len)])
            i += len
            guard nal.count > 2, (nal[0] >> 1) & 0x3F == 33 else { continue }
            var rbsp: [UInt8] = []
            var zeros = 0
            for b in nal[2...] {
                if zeros >= 2 && b == 3 { zeros = 0; continue }
                zeros = b == 0 ? zeros + 1 : 0
                rbsp.append(b)
            }
            var bit = 0
            func read(_ n: Int) -> Int {
                var v = 0
                for _ in 0..<n {
                    v = v << 1 | Int(rbsp[bit / 8] >> (7 - bit % 8) & 1)
                    bit += 1
                }
                return v
            }
            func ue() -> Int {
                var lz = 0
                while read(1) == 0 { lz += 1 }
                return (1 << lz) - 1 + read(lz)
            }
            _ = read(4)
            guard read(3) == 0 else { return nil } // sps_max_sub_layers_minus1
            _ = read(1)
            _ = read(3)                            // profile space, tier
            let profile = read(5)
            _ = read(32 + 4 + 43 + 1 + 8)          // compatibility flags … level
            _ = ue()                               // sps_seq_parameter_set_id
            return (profile, ue())
        }
        return nil
    }

    @Test func theProbeStreamIsMainFourFourFour() {
        let sps = Self.spsChroma(VTRegionDecoder.probeHEVC444Config)
        #expect(sps?.profile == 4, "format range extensions")
        #expect(sps?.chroma == 3, "4:4:4")
    }

    /// The cached answer is the probe's; a stream whose frame doesn't decode to the four colours
    /// is no proof (the colour check, not just a session that opens).
    @Test func theProbeNeedsTheFourColoursBack() {
        #expect(VTRegionDecoder.canDecodeHEVC444 == VTRegionDecoder.probeHEVC444())
        let rotated = Array(VTRegionDecoder.probeHEVC444Colors[1...] + VTRegionDecoder.probeHEVC444Colors[..<1])
        #expect(!VTRegionDecoder.probeHEVC444(colors: rotated), "decodes, to other colours than expected")
        var corrupt = VTRegionDecoder.probeHEVC444Frame
        for i in stride(from: 24, to: corrupt.count, by: 3) { corrupt[i] ^= 0x5A }
        #expect(!VTRegionDecoder.probeHEVC444(frame: corrupt))
        #expect(!VTRegionDecoder.probeHEVC444(frame: []))
        #expect(!VTRegionDecoder.probeHEVC444(config: [0x01, 0x02, 0x00, 0x40, 0x01]))
    }

    /// The engine's ask, through the protocol, reaches VideoToolbox's encoder (not the protocol's
    /// no-op default), and its answer comes back the same way.
    @Test func theSeamReachesVideoToolboxsEncoder() {
        let vt = VTHEVCRegionEncoder(callbackQueue: DispatchQueue(label: "hevc444.seam"))
        let encoder: any VideoRegionEncoder = vt
        #expect(!vt.chroma444 && !encoder.chroma444Active, "off unless asked")
        encoder.setChroma444(true)
        #expect(vt.chroma444)
        #expect(!encoder.chroma444Active, "not before a start")
        let mock: any VideoRegionEncoder = MockVideoEncoder()
        mock.setChroma444(true)
        #expect(!mock.chroma444Active, "the default: never 4:4:4")
    }

    /// One frame of `width`×`height` through VideoToolbox's HEVC, `chroma444` asked or not:
    /// (the config, whether the encoder took 4:4:4, the decoded BGRA or nil).
    static func roundTrip(_ frame: [UInt8], width: Int, height: Int,
                          chroma444: Bool) -> (config: [UInt8]?, active: Bool, decoded: [UInt8]?) {
        let queue = DispatchQueue(label: "hevc444.test")
        let encoder = VTHEVCRegionEncoder(callbackQueue: queue)
        encoder.pinnedFrameQP = 18
        if chroma444 { encoder.setChroma444(true) }
        let got = DispatchSemaphore(value: 0)
        nonisolated(unsafe) var out: (data: [UInt8], config: [UInt8]?)?
        guard encoder.start(width: width, height: height, onFrame: { data, _, config in
            if out == nil { out = (data, config) }
            got.signal()
        }) else { return (nil, false, nil) }
        defer { encoder.stop() }
        frame.withUnsafeBytes { encoder.encode(bgra: $0, forceSync: true, timeUS: 1_000) }
        guard got.wait(timeout: .now() + 5) == .success, let (data, config) = queue.sync(execute: { out }),
              let config else { return (nil, encoder.chroma444Active, nil) }
        let decoder = VTRegionDecoder()
        defer { decoder.stop() }
        var decoded: [UInt8]?
        if decoder.start(codec: VideoCodec.hevc, config: config, width: width, height: height) {
            decoder.decode(data, sync: true) { px, stride in
                decoded = tightPixels(px, bytesPerRow: stride, width: width, height: height)
            }
        }
        return (config, encoder.chroma444Active, decoded)
    }

    /// Coloured 1-pixel detail (red and blue columns, the coloured-text case): asked for 4:4:4 the
    /// encoder says so and its SPS agrees; decoded, it keeps the colours 4:2:0 smears.
    @Test(.enabled(if: VTIsHardwareDecodeSupported(kCMVideoCodecType_HEVC)))
    func fourFourFourKeepsColouredDetail() {
        let (w, h) = (256, 128)
        var frame = [UInt8](repeating: 255, count: w * h * 4)
        for y in 0..<h {
            for x in 0..<w {
                let o = (y * w + x) * 4
                let red = x % 2 == 0
                (frame[o], frame[o + 1], frame[o + 2]) = red ? (0, 0, 255) : (255, 0, 0)
            }
        }
        func chromaError(_ decoded: [UInt8]) -> Double {
            var sum = 0
            for i in stride(from: 0, to: decoded.count, by: 4) {
                sum += abs(Int(decoded[i]) - Int(frame[i])) + abs(Int(decoded[i + 2]) - Int(frame[i + 2]))
            }
            return Double(sum) / Double(w * h)
        }
        let plain = Self.roundTrip(frame, width: w, height: h, chroma444: false)
        #expect(!plain.active)
        #expect(plain.config.flatMap(Self.spsChroma)?.chroma == 1, "4:2:0 unless asked")
        let full = Self.roundTrip(frame, width: w, height: h, chroma444: true)
        guard full.active else { return } // (an encoder without the profile: refused, as above)
        #expect(full.config.flatMap(Self.spsChroma)?.profile == 4)
        #expect(full.config.flatMap(Self.spsChroma)?.chroma == 3, "chroma444Active means a 4:4:4 stream")
        guard VTRegionDecoder.canDecodeHEVC444, let a = plain.decoded, let b = full.decoded else { return }
        let (e420, e444) = (chromaError(a), chromaError(b))
        #expect(e444 * 4 < e420, "4:4:4 \(e444) against 4:2:0 \(e420) per pixel (|dB| + |dR|)")
    }
}
