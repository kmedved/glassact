import CoreMedia
import Foundation
import Testing
@testable import GlassActCore
import GlassActTestSupport
import GlassActTransport
import GlassActWire

/// The motion scale and thin-link motion relief (darko-display Wave 10A, §4.6): a moving region
/// whose HEVC overshoots a thin link's cap is coded at a fraction of its size
/// (`MotionScaleLadder`, `HostEngine.motionScaleLadder`, `WireCaps.videoReducedHEVC`), and while it
/// is over budget its encoder gets a stamp-gap cap and a looser frame-QP ceiling
/// (`HostEngine.thinLinkMotionRelief`).
@Suite struct MotionScaleTests {
    // MARK: - The ladder (a value type)

    /// One second of motion: `frames` delivered of `bytes` each, `skips` captures the gate skipped.
    static func window(_ l: inout MotionScaleLadder, at t: UInt64, frames: Int, bytes: Int, skips: Int,
                       cap: Int?, measured: Bool = true, hasRoom: Bool = false, steps: Bool = true) -> Int? {
        for _ in 0..<frames {
            l.noteSubmitted()
            l.noteFrame(bytes: bytes)
        }
        for _ in 0..<skips { l.noteNetworkSkip() }
        return l.evaluate(nowUS: t, capBps: cap, measured: measured, hasRoom: hasRoom, steps: steps)
    }

    /// The hotspot's numbers: 25 KB frames at 15 a second with 15 skipped, on a 3 Mbit/s cap (24 fps
    /// would want 4.8 Mbit/s): two over-budget windows step down to 67 %, the dwell holds the next
    /// step 3 s, then 50 %; a third only on a cap of 1.5 Mbit/s or less.
    @Test func overBudgetStepsDownWithDwellAndAThirdOnlyOnTheThinnest() {
        var l = MotionScaleLadder()
        #expect(l.evaluate(nowUS: 1, capBps: 3_000_000, measured: true, hasRoom: false) == nil, "the first window starts")
        var t: UInt64 = 1
        var moves: [(UInt64, Int)] = []
        for _ in 0..<12 {
            t += MotionScaleLadder.windowUS
            if let p = Self.window(&l, at: t, frames: 15, bytes: 25_000, skips: 15, cap: 3_000_000) { moves.append((t, p)) }
        }
        #expect(moves.map(\.1) == [67, 50], "two steps, never a third at 3 Mbit/s: \(moves)")
        #expect(moves[0].0 == 1 + 2 * MotionScaleLadder.windowUS, "after two over-budget windows")
        #expect(moves[1].0 - moves[0].0 >= MotionScaleLadder.dwellUS, "the dwell between steps")
        #expect(l.overBudget)

        var thin = MotionScaleLadder()
        _ = thin.evaluate(nowUS: 1, capBps: 1_000_000, measured: true, hasRoom: false)
        var levels: [Int] = []
        t = 1
        for _ in 0..<20 {
            t += MotionScaleLadder.windowUS
            if let p = Self.window(&thin, at: t, frames: 10, bytes: 20_000, skips: 20, cap: 1_000_000) { levels.append(p) }
        }
        #expect(levels == [67, 50, 33], "a third at 1 Mbit/s: \(levels)")
    }

    /// Never on a fast link, the startup ramp's cap, a link with room, too few skips, or `steps` false
    /// (which still judges `overBudget`, for the relief).
    @Test func noStepWithoutEvidence() {
        func run(cap: Int?, measured: Bool = true, hasRoom: Bool = false, skips: Int = 15,
                 steps: Bool = true) -> (moves: Int, over: Bool) {
            var l = MotionScaleLadder()
            _ = l.evaluate(nowUS: 1, capBps: cap, measured: measured, hasRoom: hasRoom, steps: steps)
            var moves = 0
            var t: UInt64 = 1
            for _ in 0..<10 {
                t += MotionScaleLadder.windowUS
                if Self.window(&l, at: t, frames: 15, bytes: 120_000, skips: skips, cap: cap, measured: measured,
                               hasRoom: hasRoom, steps: steps) != nil { moves += 1 }
            }
            return (moves, l.overBudget)
        }
        #expect(run(cap: 3_000_000).moves == 2, "setup: the thin link steps")
        #expect(run(cap: 20_000_000).moves == 0, "a fast link never steps (cap over 12 Mbit/s)")
        #expect(run(cap: nil).moves == 0, "uncapped")
        #expect(run(cap: 3_000_000, measured: false).moves == 0, "the startup ramp's cap")
        #expect(run(cap: 3_000_000, hasRoom: true).moves == 0, "a link with room")
        #expect(run(cap: 3_000_000, skips: 2).moves == 0, "the gate keeps up")
        let judged = run(cap: 3_000_000, steps: false)
        #expect(judged.moves == 0 && judged.over, "steps off: judged over budget, the level stays")
    }

    /// Back up: once a lower level's frames fit with room to spare (the next level's would still fit
    /// under 70 % of the cap) for 5 windows, at least 8 s after the last step; or once the link has
    /// room. A level whose frames fit only there never climbs (no oscillation).
    @Test func stepsUpOnlyWithHeadroomAndNeverOscillates() {
        var l = MotionScaleLadder()
        _ = l.evaluate(nowUS: 1, capBps: 3_000_000, measured: true, hasRoom: false)
        var t: UInt64 = 1
        for _ in 0..<3 {
            t += MotionScaleLadder.windowUS
            _ = Self.window(&l, at: t, frames: 15, bytes: 25_000, skips: 15, cap: 3_000_000)
        }
        #expect(l.percent == 67, "setup: one step down")
        // At 67 % the frames are 11 KB: 2.1 Mbit/s at 24 fps, under the cap, but the full size's
        // 25 KB would be 4.8: never back up.
        var ups = 0
        for _ in 0..<30 {
            t += MotionScaleLadder.windowUS
            if Self.window(&l, at: t, frames: 24, bytes: 11_000, skips: 0, cap: 3_000_000) != nil { ups += 1 }
        }
        #expect(ups == 0 && l.percent == 67, "fits only at this level: it stays")
        // The link grew: the full size's frames now fit under 70 % of the cap.
        var moved: [UInt64] = []
        let from = t
        for _ in 0..<12 {
            t += MotionScaleLadder.windowUS
            if Self.window(&l, at: t, frames: 24, bytes: 11_000, skips: 0, cap: 10_000_000) != nil { moved.append(t) }
        }
        #expect(l.percent == 100 && moved.count == 1, "back to full size once")
        #expect(moved[0] - from >= UInt64(MotionScaleLadder.upCleanWindows) * MotionScaleLadder.windowUS)

        var room = MotionScaleLadder()
        _ = room.evaluate(nowUS: 1, capBps: 3_000_000, measured: true, hasRoom: false)
        t = 1
        for _ in 0..<3 {
            t += MotionScaleLadder.windowUS
            _ = Self.window(&room, at: t, frames: 15, bytes: 25_000, skips: 15, cap: 3_000_000)
        }
        #expect(room.percent == 67)
        var roomMoves = 0
        for _ in 0..<12 {
            t += MotionScaleLadder.windowUS
            if Self.window(&room, at: t, frames: 0, bytes: 0, skips: 0, cap: 3_000_000, hasRoom: true) != nil { roomMoves += 1 }
        }
        #expect(room.percent == 100 && roomMoves == 1, "room: up after the dwell")
    }

    // MARK: - The encoder and decoder

    @Test func codedSizes() {
        #expect(VTHEVCRegionEncoder.codedSize(width: 3840, height: 2048, percent: 100) == (3840, 2048))
        #expect(VTHEVCRegionEncoder.codedSize(width: 3840, height: 2048, percent: 67) == (2572, 1372))
        #expect(VTHEVCRegionEncoder.codedSize(width: 3840, height: 2048, percent: 50) == (1920, 1024))
        #expect(VTHEVCRegionEncoder.codedSize(width: 3840, height: 2048, percent: 33) == (1266, 676))
        #expect(VTHEVCRegionEncoder.codedSize(width: 128, height: 64, percent: 33) == (64, 64))
        #expect(VTRegionDecoder.isReducedHEVC(codedWidth: 1920, codedHeight: 1024, width: 3840, height: 2048))
        #expect(!VTRegionDecoder.isReducedHEVC(codedWidth: 3840, codedHeight: 2048, width: 3840, height: 2048))
        #expect(!VTRegionDecoder.isReducedHEVC(codedWidth: 3840, codedHeight: 2176, width: 3840, height: 2160),
                "an encoder's padding is not a reduced stream")
        #expect(WireCaps.videoReducedHEVC == 1 << 30)
    }

    /// The real thing, end to end: VideoToolbox's HEVC coded at half size each way, decoded by the
    /// Viewer's decoder at the region's size (BGRA, and native 4:2:0 through vImage), close to the
    /// source — a smooth picture a downscale round trip keeps.
    @Test(arguments: [false, true])
    func aHalfSizeStreamDecodesAtTheRegionsSize(nativeYUV: Bool) throws {
        let (width, height) = (512, 256)
        var source = [UInt8](repeating: 0, count: width * height * 4)
        for y in 0..<height {
            for x in 0..<width {
                let o = (y * width + x) * 4
                source[o] = UInt8(x / 2)
                source[o + 1] = UInt8(y)
                source[o + 2] = UInt8((x + y) / 3)
                source[o + 3] = 255
            }
        }
        let queue = DispatchQueue(label: "motion.scale.test")
        let encoder = VTHEVCRegionEncoder(callbackQueue: queue)
        encoder.setMotionScale(50)
        var frames: [([UInt8], Bool, [UInt8]?)] = []
        let done = DispatchSemaphore(value: 0)
        #expect(encoder.start(width: width, height: height) { data, sync, config in
            frames.append((data, sync, config))
            done.signal()
        })
        #expect(encoder.motionScalePercent == 50 && encoder.codedWidth == 256 && encoder.codedHeight == 128)
        for i in 0..<3 {
            source.withUnsafeBytes { encoder.encode(bgra: $0, forceSync: i == 0, timeUS: UInt64(i) * 33_333) }
            #expect(done.wait(timeout: .now() + 5) == .success)
        }
        encoder.stop()
        let first = try #require(queue.sync { frames.first })
        let config = try #require(first.2)
        #expect(first.1, "a sync frame first")

        let decoder = VTRegionDecoder(nativeYUV: nativeYUV, conversion: .vImage)
        #expect(decoder.start(codec: VideoCodec.hevc, config: config, width: width, height: height))
        #expect(decoder.scalesToRegion, "coded at half size: the session outputs the region's size")
        var worst = 0.0
        var delivered = 0
        for (data, sync, _) in queue.sync(execute: { frames }) {
            var wellFormed = true
            let ok = decoder.decode(data, sync: sync) { pixels, rowBytes in
                delivered += 1
                wellFormed = rowBytes >= width * 4 && pixels.count >= (height - 1) * rowBytes + width * 4
                var se = 0.0
                for y in stride(from: 8, to: height - 8, by: 4) {
                    for x in stride(from: 8, to: width - 8, by: 4) {
                        for c in 0..<3 {
                            let d = Double(pixels[y * rowBytes + x * 4 + c]) - Double(source[(y * width + x) * 4 + c])
                            se += d * d
                        }
                    }
                }
                let n = Double(((height - 16) / 4) * ((width - 16) / 4) * 3)
                worst = max(worst, se / n)
            }
            #expect(ok && wellFormed)
        }
        decoder.stop()
        #expect(delivered == 3)
        let psnr = 10 * log10(255 * 255 / max(worst, 1e-9))
        #expect(psnr > 26, "a smooth picture survives half size: \(psnr) dB (garbage reads ~10)")
    }

    // MARK: - Through the engine

    /// An HEVC-id encoder whose frames cost `fullBytes` at full size and the coded area's share of it
    /// scaled, recording the scale it was given and the ceilings and stamp caps the host asks for.
    final class SizedEncoder: VideoRegionEncoder {
        final class Log {
            var scales: [Int] = []
            var qps: [Int?] = []
            var gapCaps: [UInt64?] = []
        }
        let log: Log
        let fullBytes: Int
        private var scale = 100
        private var width = 0, height = 0
        private var sent = false
        private var onFrame: (([UInt8], Bool, [UInt8]?) -> Void)?
        init(log: Log, fullBytes: Int) {
            self.log = log
            self.fullBytes = fullBytes
        }
        var codecID: UInt8 { VideoCodec.hevc }
        func setMotionScale(_ percent: Int) { scale = percent }
        var motionScalePercent: Int { scale }
        func start(width: Int, height: Int, onFrame: @escaping ([UInt8], Bool, [UInt8]?) -> Void) -> Bool {
            (self.width, self.height, self.onFrame) = (width, height, onFrame)
            log.scales.append(scale)
            return true
        }
        func encode(bgra: UnsafeRawBufferPointer, forceSync: Bool, timeUS: UInt64) {
            let sync = !sent || forceSync
            let n = max(64, fullBytes * scale * scale / 10_000) * (sync ? 3 : 1)
            let config: [UInt8]? = sent ? nil : [UInt8(scale), 1, 2, 3]
            sent = true
            onFrame?([UInt8](repeating: 0x5A, count: n), sync, config)
        }
        func setMaxFrameQP(_ qp: Int?) { log.qps.append(qp) }
        func setPTSGapCap(_ us: UInt64?) { log.gapCaps.append(us) }
        func stop() { onFrame = nil }
    }

    /// Takes any HEVC-id stream and shows a flat region-size picture.
    final class FlatDecoder: VideoRegionDecoder {
        private var buffer: [UInt8] = []
        private var width = 0
        func start(codec: UInt8, config: [UInt8], width: Int, height: Int) -> Bool {
            self.width = width
            buffer = [UInt8](repeating: 0x40, count: width * height * 4)
            return true
        }
        func decode(_ data: [UInt8], sync: Bool,
                    onPixels: (_ pixels: UnsafeRawBufferPointer, _ bytesPerRow: Int) -> Void) -> Bool {
            buffer.withUnsafeBytes { onPixels($0, width * 4) }
            return true
        }
        func stop() {}
    }

    /// A whole-screen random change at 25 captures a second, over a 3 Mbit/s bottleneck, for `seconds`.
    static func runThin(ladder: Bool, relief: Bool, viewerOffers: Bool, bottleneck: Bool = true,
                        seconds: Int = 14, ceiling: Int? = nil, log: SizedEncoder.Log = .init()) -> Harness {
        var rng = SplitMix64(seed: 10_01)
        let caps = WireCaps.videoHEVC | (viewerOffers ? WireCaps.videoReducedHEVC : 0)
        let h = Harness(width: 1024, height: 512, video: true, hostCodecs: [VideoCodec.hevc],
                        encoderFactory: { _ in SizedEncoder(log: log, fullBytes: 30_000) },
                        viewerDecoders: ViewerVideoDecoders(caps: caps) { _ in FlatDecoder() },
                        sendClock: true)
        h.host.motionScaleLadder = ladder
        h.host.thinLinkMotionRelief = relief
        h.host.motionScaleCeilingPercent = ceiling
        if bottleneck { h.link.bottleneck = InProcLink.Bottleneck(bytesPerSecond: 375_000, bufferBytes: 120_000) }
        for _ in 0..<(seconds * 25) {
            h.frame.fillRandom(&rng)
            h.encodeFrame()
            h.run(untilUS: h.now + 40_000)
        }
        return h
    }

    /// An app's ceiling (darko-display's Compressed mode) with the Viewer's bit: every region at it,
    /// with the ladder off.
    @Test func anAppsCeilingCodesEveryRegionAtIt() {
        let log = SizedEncoder.Log()
        let h = Self.runThin(ladder: false, relief: false, viewerOffers: true, bottleneck: false, seconds: 3,
                             ceiling: 75, log: log)
        #expect(!log.scales.isEmpty && log.scales.allSatisfy { $0 == 75 }, "\(log.scales)")
        #expect(h.host.regionMotionScalePercent == 75 || h.host.activeVideoRegionCount == 0)
    }

    @Test func aThinLinkStepsTheRegionDownInPlace() {
        let log = SizedEncoder.Log()
        let h = Self.runThin(ladder: true, relief: false, viewerOffers: true, log: log)
        #expect(h.host.reducedHEVCNegotiated)
        #expect(h.host.activeVideoRegionCount == 1, "one live region throughout")
        #expect(h.host.stats.videoMotionScaleDowns >= 1 && h.host.stats.videoMotionRescales >= 1,
                "downs \(h.host.stats.videoMotionScaleDowns) rescales \(h.host.stats.videoMotionRescales)")
        #expect(log.scales.first == 100 && log.scales.dropFirst().allSatisfy { $0 < 100 }, "\(log.scales)")
        #expect(h.host.regionMotionScalePercent < 100)
        #expect(h.host.stats.videoMotionScaleUps == 0, "no oscillation")
        // The motion stops: the region settles to the exact canvas as ever.
        #expect(h.settle(maxSimMS: 120_000))
        #expect(h.canvasMatchesFrame())
    }

    /// Off, without the Viewer's bit (even with an app's ceiling: an older Viewer would show a reduced
    /// stream at its coded size), or on a link without a bottleneck: every region at full size.
    @Test func neverWithoutTheToggleTheViewersBitOrAThinLink() {
        for (ladder, offers, bottleneck) in [(false, true, true), (true, false, true), (true, true, false)] {
            let log = SizedEncoder.Log()
            let h = Self.runThin(ladder: ladder, relief: false, viewerOffers: offers, bottleneck: bottleneck,
                                 seconds: 10, ceiling: offers ? nil : 50, log: log)
            #expect(log.scales.allSatisfy { $0 == 100 }, "ladder \(ladder) offers \(offers) bottleneck \(bottleneck): \(log.scales)")
            #expect(h.host.stats.videoMotionRescales == 0 && h.host.regionMotionScalePercent == 100)
        }
    }

    /// Relief: over budget on a link with no room, the encoder gets the 50 ms stamp-gap cap and QP 38;
    /// once the motion stops (1 s still) both go back. Off: neither.
    @Test(arguments: [true, false])
    func reliefWhileOverBudgetAndBackOnceStill(_ on: Bool) {
        let log = SizedEncoder.Log()
        let h = Self.runThin(ladder: false, relief: on, viewerOffers: true, seconds: 6, log: log)
        guard on else {
            #expect(h.host.stats.videoMotionReliefOn == 0 && !h.host.motionReliefActive)
            #expect(!log.qps.contains(HostEngine.motionReliefMaxFrameQP))
            #expect(!log.gapCaps.contains(HostEngine.motionReliefPTSGapCapUS))
            return
        }
        #expect(h.host.motionReliefActive && h.host.stats.videoMotionReliefOn == 1)
        #expect(log.qps.last == HostEngine.motionReliefMaxFrameQP, "\(log.qps)")
        #expect(log.gapCaps.last == HostEngine.motionReliefPTSGapCapUS, "\(log.gapCaps)")
        // Still: no new captures.
        h.run(untilUS: h.now + 1_500_000)
        h.host.tick(nowUS: h.now)
        #expect(!h.host.motionReliefActive && h.host.stats.videoMotionReliefOff == 1)
        #expect(log.qps.last == .some(nil) || h.host.activeVideoRegionCount == 0, "\(log.qps)")
        #expect(log.gapCaps.last == .some(nil) || h.host.activeVideoRegionCount == 0, "\(log.gapCaps)")
    }
}
