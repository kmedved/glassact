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
    /// `fresh`: the window saw a new observation of the link (the evidence counter moved).
    static func window(_ l: inout MotionScaleLadder, at t: UInt64, frames: Int, bytes: Int, skips: Int,
                       cap: Int?, measured: Bool = true, hasRoom: Bool = false, fresh: Bool = true,
                       steps: Bool = true) -> Int? {
        for _ in 0..<frames {
            l.noteSubmitted()
            l.noteFrame(bytes: bytes)
        }
        for _ in 0..<skips { l.noteNetworkSkip() }
        // (A distinct reading each fresh window; a run without fresh ones reads the same 0 throughout.)
        return l.evaluate(nowUS: t, capBps: cap, measured: measured, hasRoom: hasRoom, evidence: fresh ? Int(t) : 0,
                          steps: steps)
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
        func run(cap: Int?, measured: Bool = true, hasRoom: Bool = false, skips: Int = 15, fresh: Bool = true,
                 steps: Bool = true) -> (moves: Int, over: Bool) {
            var l = MotionScaleLadder()
            _ = l.evaluate(nowUS: 1, capBps: cap, measured: measured, hasRoom: hasRoom, steps: steps)
            var moves = 0
            var t: UInt64 = 1
            for _ in 0..<10 {
                t += MotionScaleLadder.windowUS
                if Self.window(&l, at: t, frames: 15, bytes: 120_000, skips: skips, cap: cap, measured: measured,
                               hasRoom: hasRoom, fresh: fresh, steps: steps) != nil { moves += 1 }
            }
            return (moves, l.overBudget)
        }
        #expect(run(cap: 3_000_000).moves == 2, "setup: the thin link steps")
        #expect(run(cap: 20_000_000).moves == 0, "a fast link never steps (cap over 12 Mbit/s)")
        #expect(run(cap: nil).moves == 0, "uncapped")
        #expect(run(cap: 3_000_000, measured: false).moves == 0, "the startup ramp's cap")
        #expect(run(cap: 3_000_000, hasRoom: true).moves == 0, "a link with room")
        #expect(run(cap: 3_000_000, skips: 2).moves == 0, "the gate keeps up")
        #expect(run(cap: 3_000_000, fresh: false).moves == 0, "no fresh observation of the link (a queue-delay cut alone)")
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
        // Room, but the gate still skips (a blip, not headroom): no step up.
        var roomMoves = 0
        for _ in 0..<12 {
            t += MotionScaleLadder.windowUS
            if Self.window(&room, at: t, frames: 12, bytes: 11_000, skips: 12, cap: 3_000_000, hasRoom: true) != nil { roomMoves += 1 }
        }
        #expect(room.percent == 67 && roomMoves == 0, "room while skips go on: it stays")
        // Room, and the frames go out without skips: up after five clean windows.
        for _ in 0..<12 {
            t += MotionScaleLadder.windowUS
            if Self.window(&room, at: t, frames: 24, bytes: 11_000, skips: 0, cap: 3_000_000, hasRoom: true) != nil { roomMoves += 1 }
        }
        #expect(room.percent == 100 && roomMoves == 1, "room and clean windows: up after the dwell")
    }

    // MARK: - The encoder and decoder

    @Test func codedSizes() {
        #expect(VTHEVCRegionEncoder.codedSize(width: 3840, height: 2048, percent: 100) == (3840, 2048))
        #expect(VTHEVCRegionEncoder.codedSize(width: 3840, height: 2048, percent: 67) == (2572, 1372))
        #expect(VTHEVCRegionEncoder.codedSize(width: 3840, height: 2048, percent: 50) == (1920, 1024))
        #expect(VTHEVCRegionEncoder.codedSize(width: 3840, height: 2048, percent: 33) == (1266, 676))
        #expect(VTHEVCRegionEncoder.codedSize(width: 128, height: 64, percent: 33) == (64, 64))
        #expect(VTRegionDecoder.isReducedHEVC(codedWidth: 1920, codedHeight: 1024, width: 3840, height: 2048))
        #expect(VTRegionDecoder.isReducedHEVC(codedWidth: 64, codedHeight: 64, width: 80, height: 80),
                "a reduction under 16 px is still one (80 × 80 at 50 % codes the 64 × 64 floor)")
        #expect(VTRegionDecoder.isReducedHEVC(codedWidth: 144, codedHeight: 108, width: 160, height: 120))
        #expect(!VTRegionDecoder.isReducedHEVC(codedWidth: 3840, codedHeight: 2048, width: 3840, height: 2048))
        #expect(!VTRegionDecoder.isReducedHEVC(codedWidth: 3840, codedHeight: 2176, width: 3840, height: 2160),
                "an encoder's padding is not a reduced stream")
        #expect(WireCaps.videoReducedHEVC == 1 << 30)
    }

    struct RoundTrip: Sendable, CustomStringConvertible {
        let width: Int, height: Int, percent: Int, nativeYUV: Bool, gpu: Bool
        var description: String { "\(width)×\(height) @ \(percent) % \(nativeYUV ? (gpu ? "420v metal" : "420v vImage") : "BGRA")" }
    }

    /// The real thing, end to end: VideoToolbox's HEVC coded smaller than its region, decoded by the
    /// Viewer's decoder at the region's size — BGRA, native 4:2:0 through vImage, and native 4:2:0 on
    /// the GPU (the product's path, where Metal runs) — close to the source: a smooth picture a
    /// downscale round trip keeps. Sizes that aren't multiples of 16, and one whose reduction is
    /// under 16 px (80 × 80 at 50 % codes the 64 × 64 floor).
    @Test(arguments: [
        RoundTrip(width: 512, height: 256, percent: 50, nativeYUV: false, gpu: false),
        RoundTrip(width: 512, height: 256, percent: 50, nativeYUV: true, gpu: false),
        RoundTrip(width: 512, height: 256, percent: 50, nativeYUV: true, gpu: true),
        RoundTrip(width: 510, height: 254, percent: 67, nativeYUV: true, gpu: true),
        RoundTrip(width: 510, height: 254, percent: 67, nativeYUV: false, gpu: false),
        RoundTrip(width: 80, height: 80, percent: 50, nativeYUV: true, gpu: true),
        RoundTrip(width: 80, height: 80, percent: 50, nativeYUV: false, gpu: false),
    ])
    func aReducedStreamDecodesAtTheRegionsSize(_ c: RoundTrip) throws {
        let (width, height) = (c.width, c.height)
        let gpuHere = c.gpu && NativeYUVConverter.loadKernel()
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
        encoder.setMotionScale(c.percent)
        var frames: [([UInt8], Bool, [UInt8]?)] = []
        let done = DispatchSemaphore(value: 0)
        #expect(encoder.start(width: width, height: height) { data, sync, config in
            frames.append((data, sync, config))
            done.signal()
        })
        let coded = VTHEVCRegionEncoder.codedSize(width: width, height: height, percent: c.percent)
        #expect(encoder.motionScalePercent == c.percent && encoder.codedWidth == coded.width
                    && encoder.codedHeight == coded.height)
        #expect(coded.width < width && coded.height < height, "setup: a reduced stream")
        for i in 0..<3 {
            source.withUnsafeBytes { encoder.encode(bgra: $0, forceSync: i == 0, timeUS: UInt64(i) * 33_333) }
            #expect(done.wait(timeout: .now() + 5) == .success)
        }
        encoder.stop()
        let first = try #require(queue.sync { frames.first })
        let config = try #require(first.2)
        #expect(first.1, "a sync frame first")

        let decoder = VTRegionDecoder(nativeYUV: c.nativeYUV, conversion: c.gpu ? .automatic : .vImage)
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
        if c.nativeYUV {
            #expect(decoder.lastConversion == (gpuHere ? .metal : .vImage), "\(String(describing: decoder.lastConversion))")
        } else {
            #expect(decoder.lastConversion == .bgra)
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
            /// Each frame-QP ceiling asked for, with the scale of the encoder it went to.
            var qpsByScale: [(scale: Int, qp: Int?)] = []
            var gapCaps: [UInt64?] = []
            /// Starts answer only when the test says (`pendingStarts`), as VideoToolbox's do later.
            var deferStarts = false
            var pendingStarts: [() -> Void] = []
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
        func startAsync(width: Int, height: Int, onFrame: @escaping ([UInt8], Bool, [UInt8]?) -> Void,
                        completion: @escaping (Bool) -> Void) {
            let ok = start(width: width, height: height, onFrame: onFrame)
            if log.deferStarts { log.pendingStarts.append { completion(ok) } } else { completion(ok) }
        }
        func setMaxFrameQP(_ qp: Int?) {
            log.qps.append(qp)
            log.qpsByScale.append((scale, qp))
        }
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

    /// The thin-link rig: a 1024 × 512 screen on HEVC-id `SizedEncoder`s, over a 3 Mbit/s bottleneck.
    static func makeThin(ladder: Bool, relief: Bool, viewerOffers: Bool, bottleneck: Bool = true,
                         ceiling: Int? = nil, log: SizedEncoder.Log) -> Harness {
        let caps = WireCaps.videoHEVC | (viewerOffers ? WireCaps.videoReducedHEVC : 0)
        let h = Harness(width: 1024, height: 512, video: true, hostCodecs: [VideoCodec.hevc],
                        encoderFactory: { _ in SizedEncoder(log: log, fullBytes: 30_000) },
                        viewerDecoders: ViewerVideoDecoders(caps: caps) { _ in FlatDecoder() },
                        sendClock: true)
        h.host.motionScaleLadder = ladder
        h.host.thinLinkMotionRelief = relief
        h.host.motionScaleCeilingPercent = ceiling
        if bottleneck { h.link.bottleneck = InProcLink.Bottleneck(bytesPerSecond: 375_000, bufferBytes: 120_000) }
        return h
    }

    /// `ticks` whole-screen random changes, 25 a second.
    static func move(_ h: Harness, _ rng: inout SplitMix64, ticks: Int) {
        for _ in 0..<ticks {
            h.frame.fillRandom(&rng)
            h.encodeFrame()
            h.run(untilUS: h.now + 40_000)
        }
    }

    /// A whole-screen random change at 25 captures a second, over a 3 Mbit/s bottleneck, for `seconds`.
    static func runThin(ladder: Bool, relief: Bool, viewerOffers: Bool, bottleneck: Bool = true,
                        seconds: Int = 14, ceiling: Int? = nil, log: SizedEncoder.Log = .init()) -> Harness {
        var rng = SplitMix64(seed: 10_01)
        let h = makeThin(ladder: ladder, relief: relief, viewerOffers: viewerOffers, bottleneck: bottleneck,
                         ceiling: ceiling, log: log)
        move(h, &rng, ticks: seconds * 25)
        return h
    }

    /// The rescale's encoder starts off the engine's queue (VideoToolbox's answer comes later): the
    /// old stream serves meanwhile, and when the answer comes after the motion stopped, the new
    /// generation still gets its sync frame (now, or owed) and the screen settles exact. One that
    /// answers after the region dissolved is stopped, nothing changed.
    @Test func anAsyncRescaleAfterTheMotionStoppedStillSettles() {
        for answerAfterDissolve in [false, true] {
            let log = SizedEncoder.Log()
            var rng = SplitMix64(seed: 10_02)
            let h = Self.makeThin(ladder: true, relief: false, viewerOffers: true, log: log)
            Self.move(h, &rng, ticks: 25)
            log.deferStarts = true
            var ticks = 0
            while log.pendingStarts.isEmpty && ticks < 25 * 14 {
                Self.move(h, &rng, ticks: 1)
                ticks += 1
            }
            #expect(log.pendingStarts.count == 1 && h.host.rescalePrep != nil, "setup: a step's encoder is starting")
            let generation = h.host.regionGeneration
            // The motion stops; the old stream serves the region meanwhile.
            h.run(untilUS: h.now + (answerAfterDissolve ? 12_000_000 : 300_000))
            if answerAfterDissolve { #expect(h.host.activeVideoRegionCount == 0, "setup: dissolved meanwhile") }
            log.pendingStarts.removeFirst()()
            if answerAfterDissolve {
                #expect(h.host.stats.videoMotionRescalesAbandoned == 1 && h.host.stats.videoMotionRescales == 0)
            } else {
                #expect(h.host.stats.videoMotionRescales == 1 && h.host.regionGeneration == generation &+ 1)
                #expect(h.host.regionMotionScalePercent < 100)
                // The screen is still: no capture comes, yet the new generation's START and sync
                // frame go once the gate allows (the tick sends what's owed).
                var waited = 0
                while !h.host.regionStartSent && h.host.activeVideoRegionCount == 1 && waited < 40 {
                    h.run(untilUS: h.now + 50_000)
                    h.host.tick(nowUS: h.now)
                    waited += 1
                }
                #expect(h.host.regionStartSent || h.host.activeVideoRegionCount == 0)
                #expect(h.host.regionStartSent, "the new generation started on a still screen (\(waited) × 50 ms)")
            }
            #expect(h.host.rescalePrep == nil)
            #expect(h.settle(maxSimMS: 120_000), "answer after dissolve \(answerAfterDissolve)")
            #expect(h.canvasMatchesFrame())
        }
    }

    /// A step whose encoder answers after the scale wanted moved on (75 % starting, then 50 % wanted)
    /// is dropped, and the latest target starts at once, not at the ladder's next step. One that
    /// answers while the Viewer is paused (PAUSE_HINT) sends nothing then; its sync frame is owed,
    /// and goes on resume.
    @Test func aSupersededRescaleStartsTheLatestTargetAndAPausedOneWaits() {
        let log = SizedEncoder.Log()
        var rng = SplitMix64(seed: 10_06)
        let h = Self.makeThin(ladder: false, relief: false, viewerOffers: true, bottleneck: false, log: log)
        Self.move(h, &rng, ticks: 10)
        #expect(h.host.activeVideoRegionCount == 1 && log.scales == [100], "setup: a full-size region")
        log.deferStarts = true
        h.host.motionScaleCeilingPercent = 75
        #expect(log.pendingStarts.count == 1 && log.scales.last == 75, "setup: 75 % starting")
        h.host.motionScaleCeilingPercent = 50  // (the scale wanted moves on while it starts)
        #expect(log.pendingStarts.count == 1, "one at a time")
        log.pendingStarts.removeFirst()()
        #expect(h.host.stats.videoMotionRescalesAbandoned == 1)
        #expect(log.pendingStarts.count == 1 && log.scales.last == 50, "the latest target starts at once: \(log.scales)")

        h.viewer.setContentPaused(true)
        h.run(untilUS: h.now + 100_000)
        #expect(h.host.contentPaused, "setup: paused")
        let framesBefore = h.host.stats.videoFramesSent
        log.pendingStarts.removeFirst()()
        #expect(h.host.stats.videoMotionRescales == 1 && h.host.regionMotionScalePercent == 50)
        h.run(untilUS: h.now + 600_000)
        #expect(h.host.stats.videoFramesSent == framesBefore, "nothing sent while paused")
        #expect(h.host.generationSkipSyncOwed && !h.host.regionStartSent, "the sync frame is owed")
        h.viewer.setContentPaused(false)
        h.run(untilUS: h.now + 100_000)
        Self.move(h, &rng, ticks: 2)
        #expect(h.host.regionStartSent && h.host.stats.videoFramesSent > framesBefore, "sent on resume")
    }

    /// A generation skip's new encoder keeps the motion scale the region runs at.
    @Test func aGenerationSkipKeepsTheMotionScale() {
        let log = SizedEncoder.Log()
        var rng = SplitMix64(seed: 10_03)
        let h = Self.makeThin(ladder: false, relief: false, viewerOffers: true, bottleneck: false, ceiling: 50, log: log)
        Self.move(h, &rng, ticks: 10)
        #expect(h.host.activeVideoRegionCount == 1 && log.scales == [50], "setup: the region at 50 %: \(log.scales)")
        h.host.beginGenerationSkip(nowUS: h.now)
        #expect(log.scales == [50, 50], "the skip's encoder starts at 50 % too: \(log.scales)")
        h.host.genSkipPrep = nil
    }

    /// A region forming 10 s after the last one ended starts the ladder over at full size.
    @Test func theLadderStartsOverAfterALongGap() {
        let log = SizedEncoder.Log()
        var rng = SplitMix64(seed: 10_04)
        let h = Self.makeThin(ladder: true, relief: false, viewerOffers: true, log: log)
        Self.move(h, &rng, ticks: 25 * 14)
        #expect(h.host.motionScaleLevelPercent < 100, "setup: stepped down")
        h.run(untilUS: h.now + 14_000_000)
        #expect(h.host.activeVideoRegionCount == 0, "setup: dissolved, then 10 s without a region")
        let before = log.scales.count
        Self.move(h, &rng, ticks: 5)
        #expect(log.scales.count > before && log.scales[before] == 100, "the next region forms at full size: \(log.scales)")
    }

    /// With the motion scale stepped down, the relief's looser ceiling is lifted (50 % and QP 38
    /// together would soften twice); its stamp cap stays.
    @Test func reliefDoesntSoftenAScaledRegionTwice() {
        let log = SizedEncoder.Log()
        let h = Self.runThin(ladder: true, relief: true, viewerOffers: true, seconds: 14, log: log)
        #expect(h.host.regionMotionScalePercent < 100 && h.host.motionReliefActive, "setup: scaled, relief on")
        #expect(log.gapCaps.contains(HostEngine.motionReliefPTSGapCapUS), "the relief's stamp cap stays")
        #expect(!log.qpsByScale.contains { $0.scale < 100 && $0.qp == HostEngine.motionReliefMaxFrameQP },
                "\(log.qpsByScale)")
        #expect(h.host.regionMaxFrameQP == nil)

        let full = MotionScaleTests.SizedEncoder.Log()
        let unscaled = Self.runThin(ladder: false, relief: true, viewerOffers: true, seconds: 6, log: full)
        #expect(unscaled.host.regionMaxFrameQP == HostEngine.motionReliefMaxFrameQP, "unscaled: the relief's ceiling")
    }

    /// darko-display's Compressed hold (`regionQuietFloorTicks` 215, Wave 10A): ~5 s of stillness by the
    /// wall-time rule (2.1 s × 215 / 90). A 2.5 s pause keeps the region; 6 s dissolves it; without
    /// the floor, 2.5 s dissolves it.
    @Test func compressedsHoldKeepsARegionThroughAPauseOfAFewSeconds() {
        func run(floor: Int?, pauseUS: UInt64) -> Int {
            let log = SizedEncoder.Log()
            var rng = SplitMix64(seed: 10_05)
            let h = Self.makeThin(ladder: false, relief: false, viewerOffers: true, bottleneck: false, log: log)
            h.host.regionQuietFloorTicks = floor
            Self.move(h, &rng, ticks: 25)
            #expect(h.host.activeVideoRegionCount == 1, "setup: a region")
            h.run(untilUS: h.now + pauseUS)
            Self.move(h, &rng, ticks: 2)
            return h.host.stats.videoRegionsDissolved
        }
        #expect(h0QuietWallUS(215) > 4_900_000 && h0QuietWallUS(215) < 5_100_000)
        #expect(run(floor: 215, pauseUS: 2_500_000) == 0, "the hold keeps it through 2.5 s")
        #expect(run(floor: 215, pauseUS: 6_000_000) == 1, "6 s: gone")
        #expect(run(floor: nil, pauseUS: 2_500_000) == 1, "no hold: 2.1 s")
    }

    func h0QuietWallUS(_ ticks: Int) -> UInt64 {
        HostEngine.videoQuietUSLimit &* UInt64(ticks) / UInt64(HostEngine.videoQuietTicksLimit)
    }

    /// The resolution rung's capacity rules wait while a motion-scale step takes effect; its ACK-delay
    /// rule (the severe safeguard) doesn't.
    @Test func theRungWaitsForAMotionScaleStep() {
        func thinSecond(_ p: inout ScalePressure, _ i: Int, held: Bool, ackDelayUS: UInt64 = 0) -> Bool {
            p.noteSecond(ackSampleUS: UInt64(i), ackDelayUS: ackDelayUS, severeAckDelayUS: 500_000,
                         videoLinkMeasurements: i, videoRateBytesPerSecond: 100_000, videoLastDrainBytesPerSecond: 100_000,
                         linkCapacityBytesPerSecond: 100_000, linkCapacityReadings: i, pixels: 3840 * 2160,
                         capacityRulesHeld: held)
        }
        var p = ScalePressure()
        var fired = false
        for i in 1...4 { fired = fired || thinSecond(&p, i, held: false) }
        fired = fired || thinSecond(&p, 5, held: true)
        for i in 6...9 { fired = fired || thinSecond(&p, i, held: false) }
        #expect(!fired, "the held second started the thin streaks over")
        #expect(thinSecond(&p, 10, held: false), "five thin seconds after the step: the rung")

        var severe = ScalePressure()
        var slow = false
        for i in 1...ScalePressure.severeSeconds { slow = slow || thinSecond(&severe, i, held: true, ackDelayUS: 900_000) }
        #expect(slow && severe.firedBy == .slowAcks, "the ACK-delay rule counts on")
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
