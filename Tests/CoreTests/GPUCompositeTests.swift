import CoreMedia
import CoreVideo
import Foundation
import IOSurface
import Metal
import Testing
import VideoToolbox
import GlassActSync
import GlassActWire
@testable import GlassActCore
import GlassActTestSupport

/// The zero-copy GPU composite (§5 "Zero-copy GPU composite", darko-display Wave 10C-2): a native
/// region's '420v' frames, retained as decoded, are converted, scaled and composited by one Metal
/// pass a present. Every presented surface is held to the CPU composite of the same canvas, overlay
/// and frames: lossless tiles exactly; video tiles within `tolerance` of the CPU's conversion at full
/// scale, and of a reference bilinear upscale for reduced streams. Which tiles show video is the
/// CPU composite's decision exactly (INV-8): partial claims, a dissolve's repaint taking tiles back,
/// REVEAL, STOP, a new generation over a stopped one's lingering frame. Each way it can fail falls
/// back to the CPU composite, once.
@Suite(.serialized) struct GPUCompositeTests {
    /// A real GPU composites here (not a VM's paravirtual one, whose arithmetic isn't trusted).
    static let gpuComposites: Bool = {
        guard let kernel = MetalCompositeKernel.loadNow() else { return false }
        return !kernel.device.name.localizedCaseInsensitiveContains("paravirtual")
    }()

    /// Video tiles: |Δ| per channel against the CPU composite (Q11 against float arithmetic, the
    /// sampler's 8-bit filter weights, and at full scale chroma interpolated where the CPU repeats it).
    static let tolerance = 2

    // MARK: - Frames

    enum Chroma { case smooth, sharp }

    /// A '420v' IOSurface buffer: luma noise; chroma gentle gradients (`smooth`: at most a level a
    /// sample, so repeated over its 2×2 or interpolated it shows the same) or noise (`sharp`).
    static func yuvFrame(width: Int, height: Int, seed: UInt64, chroma: Chroma, bt601: Bool = false) -> CVPixelBuffer {
        var pb: CVPixelBuffer?
        let attrs: [CFString: Any] = [kCVPixelBufferIOSurfacePropertiesKey: [:] as CFDictionary,
                                      kCVPixelBufferMetalCompatibilityKey: true]
        precondition(CVPixelBufferCreate(nil, width, height, kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange,
                                         attrs as CFDictionary, &pb) == kCVReturnSuccess)
        let buffer = pb!
        var rng = SplitMix64(seed: seed)
        CVPixelBufferLockBaseAddress(buffer, [])
        let y = CVPixelBufferGetBaseAddressOfPlane(buffer, 0)!.assumingMemoryBound(to: UInt8.self)
        let ys = CVPixelBufferGetBytesPerRowOfPlane(buffer, 0)
        for r in 0..<height {
            for x in 0..<width { y[r * ys + x] = UInt8(truncatingIfNeeded: rng.next()) }
        }
        let c = CVPixelBufferGetBaseAddressOfPlane(buffer, 1)!.assumingMemoryBound(to: UInt8.self)
        let cs = CVPixelBufferGetBytesPerRowOfPlane(buffer, 1)
        let phase = Double(seed % 97)
        for r in 0..<(height / 2) {
            for x in 0..<(width / 2) {
                switch chroma {
                case .smooth:
                    c[r * cs + 2 * x] = UInt8(128 + 60 * sin((Double(x) + phase) / 60))
                    c[r * cs + 2 * x + 1] = UInt8(128 + 60 * cos((Double(r) + phase) / 60))
                case .sharp:
                    let v = rng.next()
                    c[r * cs + 2 * x] = UInt8(truncatingIfNeeded: v)
                    c[r * cs + 2 * x + 1] = UInt8(truncatingIfNeeded: v >> 8)
                }
            }
        }
        CVPixelBufferUnlockBaseAddress(buffer, [])
        CVBufferSetAttachment(buffer, kCVImageBufferYCbCrMatrixKey,
                              bt601 ? kCVImageBufferYCbCrMatrix_ITU_R_601_4 : kCVImageBufferYCbCrMatrix_ITU_R_709_2,
                              .shouldPropagate)
        return buffer
    }

    /// `buffer` as the composite shows it at `width`×`height`, computed on the CPU: each pixel's
    /// centre in the frame's normalized coordinates, both planes bilinear with clamped edges (each
    /// at its own size), video range, the buffer's matrix, rounded. Packed BGRA.
    static func reference(_ buffer: CVPixelBuffer, width: Int, height: Int) -> [UInt8] {
        CVPixelBufferLockBaseAddress(buffer, .readOnly)
        defer { CVPixelBufferUnlockBaseAddress(buffer, .readOnly) }
        let y = CVPixelBufferGetBaseAddressOfPlane(buffer, 0)!.assumingMemoryBound(to: UInt8.self)
        let c = CVPixelBufferGetBaseAddressOfPlane(buffer, 1)!.assumingMemoryBound(to: UInt8.self)
        let (yw, yh, ys) = (CVPixelBufferGetWidthOfPlane(buffer, 0), CVPixelBufferGetHeightOfPlane(buffer, 0),
                            CVPixelBufferGetBytesPerRowOfPlane(buffer, 0))
        let (cw, ch, cs) = (CVPixelBufferGetWidthOfPlane(buffer, 1), CVPixelBufferGetHeightOfPlane(buffer, 1),
                            CVPixelBufferGetBytesPerRowOfPlane(buffer, 1))
        let m = MetalCompositeKernel.matrix(bt601: NativeYUVConverter.isBT601(buffer))
        func sample(_ base: UnsafePointer<UInt8>, _ stride: Int, _ pw: Int, _ ph: Int, _ channels: Int, _ k: Int,
                    _ u: Double, _ v: Double) -> Double {
            let x = u * Double(pw) - 0.5, yy = v * Double(ph) - 0.5
            let x0 = Int(x.rounded(.down)), y0 = Int(yy.rounded(.down))
            let fx = x - Double(x0), fy = yy - Double(y0)
            func at(_ xi: Int, _ yi: Int) -> Double {
                Double(base[min(max(yi, 0), ph - 1) * stride + min(max(xi, 0), pw - 1) * channels + k])
            }
            let top = at(x0, y0) * (1 - fx) + at(x0 + 1, y0) * fx
            let bottom = at(x0, y0 + 1) * (1 - fx) + at(x0 + 1, y0 + 1) * fx
            return top * (1 - fy) + bottom * fy
        }
        func px(_ v: Double) -> UInt8 { UInt8(min(255, max(0, v.rounded()))) }
        var out = [UInt8](repeating: 255, count: width * height * 4)
        for py in 0..<height {
            let v = (Double(py) + 0.5) / Double(height)
            for pxl in 0..<width {
                let u = (Double(pxl) + 0.5) / Double(width)
                let lum = (sample(y, ys, yw, yh, 1, 0, u, v) - 16) * 255 / 219
                let cb = (sample(c, cs, cw, ch, 2, 0, u, v) - 128) * 255 / 224
                let cr = (sample(c, cs, cw, ch, 2, 1, u, v) - 128) * 255 / 224
                let o = (py * width + pxl) * 4
                out[o] = px(lum + Double(m.cbB) * cb)
                out[o + 1] = px(lum + Double(m.cbG) * cb + Double(m.crG) * cr)
                out[o + 2] = px(lum + Double(m.crR) * cr)
            }
        }
        return out
    }

    /// A region decoder whose frames are the test's '420v' buffers (`frames[data[0]]`): native
    /// when asked for (and HEVC), else BGRA at the region's size — the product's CPU conversion
    /// (vImage, `NativeYUVConverter`) where the frame is the region's size, the reference
    /// bilinear otherwise (or always, with `bgra: .reference`).
    final class SyntheticDecoder: VideoRegionDecoder {
        enum BGRA { case product, reference }
        let frames: FrameBank
        let bgra: BGRA
        private var asked = false
        private(set) var native = false
        private(set) var width = 0, height = 0
        private(set) var ended = 0
        /// The next native frame is one the composite can't read: back to BGRA, that frame lost
        /// (what `VTRegionDecoder` does when VideoToolbox hands over another size or format).
        var leavesNativeFrames = false

        init(frames: FrameBank, bgra: BGRA = .product) {
            self.frames = frames
            self.bgra = bgra
        }

        func requestNativeFrames() { asked = true }
        var deliversNativeFrames: Bool { native }
        func endNativeFrames() {
            ended += 1
            asked = false
            native = false
        }

        func start(codec: UInt8, config: [UInt8], width: Int, height: Int) -> Bool {
            (self.width, self.height) = (width, height)
            native = asked && codec == VideoCodec.hevc
            return true
        }

        func decode(_ data: [UInt8], sync: Bool,
                    onPixels: (_ pixels: UnsafeRawBufferPointer, _ bytesPerRow: Int) -> Void) -> Bool {
            decode(data, sync: sync, onPixels: onPixels, onNativeFrame: { _ in })
        }

        func decode(_ data: [UInt8], sync: Bool,
                    onPixels: (_ pixels: UnsafeRawBufferPointer, _ bytesPerRow: Int) -> Void,
                    onNativeFrame: (_ frame: CVPixelBuffer) -> Void) -> Bool {
            guard let id = data.first, let frame = frames.buffers[id] else { return false }
            if native, leavesNativeFrames {
                (native, asked, leavesNativeFrames) = (false, false, false)
                return false
            }
            if native {
                onNativeFrame(frame)
                return true
            }
            frames.bgra(id, width: width, height: height, product: bgra == .product).withUnsafeBytes { onPixels($0, width * 4) }
            return true
        }

        func stop() {}
    }

    /// The test's frames by id, and their BGRA as each decoder converts them (made once).
    final class FrameBank {
        var buffers: [UInt8: CVPixelBuffer] = [:]
        private var converted: [String: [UInt8]] = [:]

        func bgra(_ id: UInt8, width: Int, height: Int, product: Bool) -> [UInt8] {
            let key = "\(id) \(width) \(height) \(product)"
            if let done = converted[key] { return done }
            let buffer = buffers[id]!
            var out: [UInt8]
            if product, CVPixelBufferGetWidth(buffer) == width, CVPixelBufferGetHeight(buffer) == height,
               let converter = NativeYUVConverter(width: width, height: height, conversion: .vImage),
               converter.convert(buffer) == .vImage {
                out = Array(converter.output)
            } else {
                out = GPUCompositeTests.reference(buffer, width: width, height: height)
            }
            converted[key] = out
            return out
        }
    }

    // MARK: - A viewer pair

    /// Two viewers fed the same messages: `gpu` (made with `gpuComposite`, its HEVC regions
    /// native) and `cpu` (the CPU composite), each with its presenter; `check` presents on both and
    /// holds every surface the GPU presenter hands back to the CPU viewer's composite.
    final class Pair {
        let width: Int, height: Int
        let grid: TileGrid
        let frames = FrameBank()
        let gpu: ViewerEngine
        let cpu: ViewerEngine
        let gpuDecoders: Box<[SyntheticDecoder]> = Box([])
        let gpuPresenter: SurfacePresenter
        let cpuPresenter: SurfacePresenter
        var fallbacks: [String] = []
        var rng = SplitMix64(seed: 0xC0FF)
        var presented = 0

        final class Box<T> { var value: T; init(_ v: T) { value = v } }

        init(width: Int, height: Int, cpuBGRA: SyntheticDecoder.BGRA = .product, gpuFaults: GPUCompositeFaults = []) {
            (self.width, self.height) = (width, height)
            grid = TileGrid(width: width, height: height)
            let frames = self.frames, decoders = gpuDecoders
            gpu = ViewerEngine(transport: CaptureTransport(), videoDecoderFactory: {
                let d = SyntheticDecoder(frames: frames)
                decoders.value.append(d)
                return d
            }, supportedVideoCodecs: [VideoCodec.hevc, VideoCodec.av1], gpuComposite: true)
            gpu.gpuFaults = gpuFaults
            cpu = ViewerEngine(transport: CaptureTransport(), videoDecoderFactory: { SyntheticDecoder(frames: frames, bgra: cpuBGRA) },
                               supportedVideoCodecs: [VideoCodec.hevc, VideoCodec.av1])
            for v in [gpu, cpu] {
                let hello = ControlMessage.hello(ver: WireVersion.current, width: UInt16(width), height: UInt16(height),
                                                 tileSize: 64, pixfmt: PixelFormat.bgra8sRGB, caps: 0)
                v.handleControl(Data(hello.encoded()), nowUS: 0)
            }
            gpuPresenter = SurfacePresenter(grid: grid, gpuComposite: true)
            cpuPresenter = SurfacePresenter(grid: grid)
            gpu.onGPUCompositeFallback = { [unowned self] in self.fallbacks.append($0) }
        }

        func video(_ m: VideoMessage) {
            for v in [gpu, cpu] { v.handleVideo(Data(m.encoded()), nowUS: 1_000) }
        }

        /// Lossless records at `seq`: fresh noise in each of `tiles`.
        func lossless(seq: UInt32, tiles: [Int]) {
            for t in tiles {
                let (_, _, tw, th) = grid.rect(of: t)
                let bytes = rng.bytes(tw * th * 4)
                let half = bytes.count / 2
                for (frag, part) in [bytes[0..<half], bytes[half...]].enumerated() {
                    var w = ByteWriter()
                    DatagramHeader(frameSeq: seq, dgramIdx: 0, dgramCnt: 1, captureTimestampUS: 0).encode(into: &w)
                    Datagram.appendRecord(opcode: Opcode.raw, tileIdx: UInt16(t), fragIdx: UInt8(frag), fragCnt: 2,
                                          payload: Array(part), into: &w)
                    for v in [gpu, cpu] { v.handleDatagram(Data(w.bytes), nowUS: 1_000) }
                }
            }
        }

        func frame(region: UInt8 = 0, generation: UInt32 = 1, stamp: UInt32, claims: VideoClaims = .all, id: UInt8) {
            video(.frame(region: region, generation: generation, seq: stamp, sync: true, captureUS: 0, claims: claims,
                         data: [id]))
        }

        /// Presents on both until neither has anything new, holding each GPU surface to the CPU
        /// viewer's composite (and the CPU presenter's to it exactly). Returns the GPU frames.
        @discardableResult
        func check(_ step: String, async: Bool = false) -> Int {
            #expect(gpu.withCanvas { Array($0) } == cpu.withCanvas { Array($0) }, "\(step): the canvases differ (INV-8)")
            for t in 0..<grid.count where gpu.tileShowsVideo(t) != cpu.tileShowsVideo(t) {
                Issue.record("\(step): tile \(t) shows video on one viewer only")
            }
            var frames = 0
            for _ in 0..<4 {
                let frame = async ? presentAsync() : gpuPresenter.blit(from: gpu)
                if let frame {
                    frames += 1
                    presented += 1
                    expectComposite(frame.surface, step: "\(step) (GPU present \(frames))")
                }
                if let c = cpuPresenter.blit(from: cpu) { expectComposite(c.surface, step: "\(step) (CPU)", exact: true) }
            }
            // Every tile, not just the changed ones: a new presenter's first surface (the ring is
            // idle now, so it drains nothing the ring needed).
            if let full = SurfacePresenter(grid: grid, gpuComposite: true).blit(from: gpu) {
                expectComposite(full.surface, step: "\(step) (a new presenter's full composite)")
            } else {
                Issue.record("\(step): a new presenter had nothing to present")
            }
            return frames
        }

        func presentAsync() -> SurfacePresenter.Frame? {
            let landed = DispatchSemaphore(value: 0)
            let box = Mutex<SurfacePresenter.Frame?>(nil)
            let started = gpuPresenter.present(from: gpu) { frame in
                box.withLock { $0 = frame }
                landed.signal()
            }
            guard started else { return nil }
            #expect(landed.wait(timeout: .now() + 5) == .success, "the frame landed")
            return box.withLock { $0 }
        }

        /// The surface against the CPU viewer's composite: tile by tile, exact where the tile shows
        /// the canvas (or `exact`), within `tolerance` where it shows video.
        func expectComposite(_ s: IOSurface, step: String, exact: Bool = false) {
            s.lock(options: .readOnly, seed: nil)
            defer { s.unlock(options: .readOnly, seed: nil) }
            var worst = 0, worstTile = -1, mismatchedExact = -1
            cpu.withPresentSources { canvas, overlay, shows in
                for t in 0..<grid.count {
                    let (x, y, tw, th) = grid.rect(of: t)
                    let video = overlay != nil && shows(t)
                    let src = video ? overlay! : canvas
                    for r in y..<(y + th) {
                        let a = s.baseAddress.advanced(by: r * s.bytesPerRow + x * 4).assumingMemoryBound(to: UInt8.self)
                        let b = src.baseAddress!.advanced(by: (r * grid.width + x) * 4).assumingMemoryBound(to: UInt8.self)
                        if !video || exact {
                            if memcmp(a, b, tw * 4) != 0, mismatchedExact < 0 { mismatchedExact = t }
                            continue
                        }
                        for i in 0..<(tw * 4) where abs(Int(a[i]) - Int(b[i])) > worst {
                            worst = abs(Int(a[i]) - Int(b[i]))
                            worstTile = t
                        }
                    }
                }
            }
            #expect(mismatchedExact < 0, "\(step): tile \(mismatchedExact) isn't its exact copy")
            #expect(worst <= GPUCompositeTests.tolerance, "\(step): video tile \(worstTile) off by \(worst)")
        }
    }

    // MARK: - Parity with the CPU composite

    /// Full scale, smooth chroma: the GPU composite matches the CPU's through partial claims, a
    /// dissolve's repaint, a frame that loses the stamp gate, REVEAL, STOP's lingering frame, a new
    /// generation over it, and a BGRA (AV1) region composited on the CPU in the same presents. The
    /// canvas is odd-sized (edge tiles 8 and 42 pixels), the regions tile-aligned.
    @Test(.enabled(if: GPUCompositeTests.gpuComposites, "needs a Metal GPU that shares memory (not a VM's)"))
    func matchesTheCPUCompositeThroughTheRevealSemantics() throws {
        let p = Pair(width: 456, height: 298) // 8 × 5 tiles
        for id: UInt8 in 1...3 { p.frames.buffers[id] = Self.yuvFrame(width: 320, height: 192, seed: UInt64(id), chroma: .smooth) }
        for id: UInt8 in 4...6 { p.frames.buffers[id] = Self.yuvFrame(width: 192, height: 128, seed: UInt64(id), chroma: .smooth) }
        p.frames.buffers[9] = Self.yuvFrame(width: 136, height: 106, seed: 9, chroma: .smooth)
        p.lossless(seq: 1, tiles: Array(0..<p.grid.count))
        p.check("lossless")
        // Region 0: HEVC, tile columns 1–5 of rows 0–2 (native); region 1: AV1 below it, not
        // tile-aligned (BGRA into the overlay, its edge tiles part video).
        p.video(.start(region: 0, generation: 1, x: 64, y: 0, width: 320, height: 192, codec: VideoCodec.hevc, config: []))
        p.video(.start(region: 1, generation: 1, x: 0, y: 192, width: 136, height: 106, codec: VideoCodec.av1, config: []))
        #expect(p.gpu.gpuCompositeState == .active)
        // Claims: the box's first nine tiles (raster in the 5×3 box), so part of the region stays canvas.
        p.frame(stamp: 50, claims: .runs([VideoClaims.TileRun(start: 0, count: 9)]), id: 1)
        p.frame(region: 1, stamp: 50, id: 9)
        #expect(p.check("partial claims") > 0)
        #expect(p.gpuPresenter.compositeStats.gpuTiles > 0, "region 0 composited on the GPU")
        // A dissolve's repaint, newer than the video, takes tiles back.
        p.lossless(seq: 60, tiles: [1, 3, 10])
        p.check("repaint takes tiles back")
        // An older frame loses the gate on those, wins the rest (claims all).
        p.frame(stamp: 55, id: 2)
        p.check("stale frame")
        p.video(.reveal(region: 0, generation: 1, tiles: [0b0001_0100])) // tiles 2, 4
        p.check("reveal")
        p.frame(stamp: 70, id: 3)
        p.check("frame after reveal")
        // STOP: tile 5 revealed; the rest keep frame 3 until repainted.
        p.video(.stop(region: 0, generation: 1, reveal: [0b0010_0000]))
        p.check("stop")
        p.lossless(seq: 80, tiles: [9, 11])
        p.check("repaint after stop")
        // A new generation in the same slot, smaller (tile columns 1–3 of rows 0–1): its first
        // frame claims only some of its tiles, and the tiles outside it still show generation 1's
        // last frame (another entry) until they're repainted.
        p.video(.start(region: 0, generation: 2, x: 64, y: 0, width: 192, height: 128, codec: VideoCodec.hevc, config: []))
        p.frame(generation: 2, stamp: 90, claims: .runs([VideoClaims.TileRun(start: 2, count: 4)]), id: 4)
        #expect((0..<p.grid.count).contains { t in t % 8 >= 4 && p.gpu.tileShowsVideo(t) },
                "setup: tiles outside the new region still show generation 1's frame")
        p.check("new generation over a lingering frame")
        p.frame(generation: 2, stamp: 95, id: 5)
        p.check("new generation, every tile", async: true)
        p.frame(region: 1, stamp: 96, id: 9)
        p.frame(generation: 2, stamp: 97, id: 6)
        p.check("both regions", async: true)
        #expect(p.gpuPresenter.blit(from: p.gpu) == nil, "idle: nothing to present")
        #expect(p.fallbacks.isEmpty)
        #expect(p.presented > 20)
        let stats = p.gpuPresenter.compositeStats
        #expect(stats.gpuPresents > 0 && stats.fallbacks == 0)
    }

    /// Reduced streams (Wave 10A's 67 / 50 / 33 %), and full scale with sharp chroma: the GPU's
    /// sampler scales the coded frame up as a reference bilinear does, to within `tolerance`.
    @Test(.enabled(if: GPUCompositeTests.gpuComposites, "needs a Metal GPU that shares memory (not a VM's)"),
          arguments: [100, 67, 50, 33])
    func reducedStreamsScaleBilinearlyInTheSampler(percent: Int) throws {
        let p = Pair(width: 456, height: 298, cpuBGRA: .reference)
        let coded = VTHEVCRegionEncoder.codedSize(width: 456, height: 298, percent: percent)
        p.frames.buffers[1] = Self.yuvFrame(width: coded.width, height: coded.height, seed: 11, chroma: .sharp)
        p.frames.buffers[2] = Self.yuvFrame(width: coded.width, height: coded.height, seed: 12, chroma: .sharp, bt601: true)
        p.lossless(seq: 1, tiles: Array(0..<p.grid.count))
        p.video(.start(region: 0, generation: 1, x: 0, y: 0, width: 456, height: 298, codec: VideoCodec.hevc, config: []))
        p.frame(stamp: 10, id: 1)
        #expect(p.check("\(percent) %") > 0)
        p.frame(stamp: 11, claims: .runs([VideoClaims.TileRun(start: 0, count: 20)]), id: 2)
        p.lossless(seq: 12, tiles: [3, 30])
        #expect(p.check("\(percent) %, BT.601, partial", async: true) > 0)
        #expect(p.gpuPresenter.compositeStats.gpuTiles >= p.grid.count)
    }

    /// A region that isn't tile-aligned stays on the CPU composite (each tile must show one frame).
    @Test(.enabled(if: GPUCompositeTests.gpuComposites, "needs a Metal GPU that shares memory (not a VM's)"))
    func unalignedRegionsStayOnTheCPU() throws {
        let p = Pair(width: 256, height: 192)
        p.frames.buffers[1] = Self.yuvFrame(width: 100, height: 70, seed: 1, chroma: .smooth)
        p.lossless(seq: 1, tiles: Array(0..<p.grid.count))
        p.video(.start(region: 0, generation: 1, x: 30, y: 20, width: 100, height: 70, codec: VideoCodec.hevc, config: []))
        p.frame(stamp: 5, id: 1)
        p.check("unaligned")
        #expect(p.gpuDecoders.value.allSatisfy { !$0.native })
        #expect(p.gpuPresenter.compositeStats.gpuTiles == 0)
        #expect(ViewerEngine.isTileAligned(x: 0, y: 64, w: 456, h: 234, grid: TileGrid(width: 456, height: 298)))
        #expect(!ViewerEngine.isTileAligned(x: 0, y: 64, w: 448, h: 100, grid: TileGrid(width: 456, height: 298)))
    }

    /// A START lets go of every frame nothing shows any more (a stopped region's, once revealed
    /// or repainted), and keeps the one a lingering tile still shows.
    @Test(.enabled(if: GPUCompositeTests.gpuComposites, "needs a Metal GPU that shares memory (not a VM's)"))
    func aStartLetsGoOfFramesNothingShows() throws {
        let p = Pair(width: 256, height: 192) // 4 × 3 tiles
        for id: UInt8 in 1...3 { p.frames.buffers[id] = Self.yuvFrame(width: 256, height: 192, seed: UInt64(id), chroma: .smooth) }
        p.lossless(seq: 1, tiles: Array(0..<p.grid.count))
        p.video(.start(region: 0, generation: 1, x: 0, y: 0, width: 256, height: 192, codec: VideoCodec.hevc, config: []))
        p.frame(stamp: 10, id: 1)
        #expect(p.gpu.gpuFramesHeld == 1)
        // STOP revealing all but tile 0: generation 1's frame still shows there.
        p.video(.stop(region: 0, generation: 1, reveal: [0b1111_1110, 0b1111]))
        p.video(.start(region: 0, generation: 2, x: 0, y: 0, width: 256, height: 192, codec: VideoCodec.hevc, config: []))
        #expect(p.gpu.gpuFramesHeld == 1, "tile 0 still shows generation 1's frame")
        p.frame(generation: 2, stamp: 20, id: 2)
        p.check("generation 2")
        #expect(p.gpu.gpuFramesHeld == 2, "generation 2's frame took tile 0 too; generation 1's holds on until a START")
        // Every tile revealed: a new START keeps nothing but its own (empty) entry.
        p.video(.stop(region: 0, generation: 2, reveal: [0xFF, 0x0F]))
        p.video(.start(region: 0, generation: 3, x: 0, y: 0, width: 256, height: 192, codec: VideoCodec.hevc, config: []))
        #expect(p.gpu.gpuFramesHeld == 0, "nothing shows a native frame: none held")
        p.frame(generation: 3, stamp: 30, id: 3)
        p.check("generation 3")
        #expect(p.gpu.gpuFramesHeld == 1)
    }

    // MARK: - What a session without the GPU's own frames does

    /// A session whose video is all native frames never makes the CPU overlay (33–59 MB at 4K–5K);
    /// a region whose decoder goes back to BGRA mid-stream (VideoToolbox handed over a frame the
    /// composite can't read) loses that frame, frees its entry, and goes on in the overlay, made then.
    @Test(.enabled(if: GPUCompositeTests.gpuComposites, "needs a Metal GPU that shares memory (not a VM's)"))
    func aRegionWhoseDecoderLeavesNativeFramesGoesOnInTheOverlay() throws {
        let p = Pair(width: 256, height: 192)
        for id: UInt8 in 1...3 { p.frames.buffers[id] = Self.yuvFrame(width: 256, height: 192, seed: UInt64(id), chroma: .smooth) }
        p.lossless(seq: 1, tiles: Array(0..<p.grid.count))
        p.video(.start(region: 0, generation: 1, x: 0, y: 0, width: 256, height: 192, codec: VideoCodec.hevc, config: []))
        p.frame(stamp: 10, id: 1)
        p.check("native")
        #expect(!p.gpu.hasCPUOverlay, "all video native: no CPU overlay")
        let entry = p.gpu.nativeEntryForTesting(region: 0)
        #expect(entry != 0)
        // VideoToolbox's next frame isn't one the composite reads: the decoder goes back to BGRA.
        p.gpuDecoders.value[0].leavesNativeFrames = true
        p.gpu.handleVideo(Data(VideoMessage.frame(region: 0, generation: 1, seq: 11, sync: true, captureUS: 0,
                                                  claims: .all, data: [2]).encoded()), nowUS: 1_000)
        #expect(p.gpu.stats.videoDecodeFailures == 1 && p.gpu.stats.videoSyncRequests == 1, "lost; a sync frame asked for")
        #expect(p.gpu.nativeEntryForTesting(region: 0) == 0, "its entry freed")
        #expect(p.gpu.gpuCompositeState == .active, "the composite goes on for other regions")
        #expect(!p.gpu.hasCPUOverlay)
        // The sync frame: BGRA into the overlay, made now.
        p.frame(stamp: 12, id: 3)
        #expect(p.gpu.hasCPUOverlay)
        #expect(p.gpu.gpuFramesHeld == 1, "frame 1 held until a START lets it go")
        p.check("BGRA after native")
        #expect(p.gpuPresenter.compositeStats.lastGPUTiles == 0)
        #expect(p.fallbacks.isEmpty)
    }

    /// A tile naming an entry with no frame the pass can sample (none should) shows its exact
    /// canvas copy, rather than being skipped and keeping whatever its surface held.
    @Test(.enabled(if: GPUCompositeTests.gpuComposites, "needs a Metal GPU that shares memory (not a VM's)"))
    func aTileWhoseEntryHasNoFrameShowsItsCanvas() throws {
        let p = Pair(width: 256, height: 192)
        p.frames.buffers[1] = Self.yuvFrame(width: 256, height: 192, seed: 1, chroma: .smooth)
        p.lossless(seq: 1, tiles: Array(0..<p.grid.count))
        p.video(.start(region: 0, generation: 1, x: 0, y: 0, width: 256, height: 192, codec: VideoCodec.hevc, config: []))
        p.frame(stamp: 10, id: 1)
        p.check("native")
        let sources = try #require(p.gpu.gpuSourcesForTesting)
        let entry = p.gpu.nativeEntryForTesting(region: 0)
        #expect(sources.isSampleable(entry))
        sources.release(entry)
        #expect(!sources.isSampleable(entry))
        #expect((0..<p.grid.count).allSatisfy { p.gpu.tileShowsVideo($0) }, "setup: every tile still shows video")
        let presenter = SurfacePresenter(grid: p.grid, gpuComposite: true)
        let frame = try #require(presenter.blit(from: p.gpu))
        #expect(presenter.compositeStats.lastGPUTiles == 0, "no tile handed to the pass")
        let s = frame.surface
        s.lock(options: .readOnly, seed: nil)
        defer { s.unlock(options: .readOnly, seed: nil) }
        let canvas = try #require(p.gpu.withCanvas { Array($0) })
        var mismatched = -1
        for t in 0..<p.grid.count where mismatched < 0 {
            let (x, y, tw, th) = p.grid.rect(of: t)
            for r in y..<(y + th) where memcmp(s.baseAddress.advanced(by: r * s.bytesPerRow + x * 4),
                                               canvas.withUnsafeBytes { $0.baseAddress! + (r * p.width + x) * 4 }, tw * 4) != 0 {
                mismatched = t
                break
            }
        }
        #expect(mismatched < 0, "tile \(mismatched) isn't its canvas copy")
    }

    /// A screenshot (`compositeScreen`, `ScreenFrame.capture`) shows what the GPU composite shows:
    /// native frames' tiles converted on the CPU, not the overlay's stale pixels or the canvas
    /// under them; with no GPU composite, byte for byte what the overlay-on-canvas capture was.
    @Test(.enabled(if: GPUCompositeTests.gpuComposites, "needs a Metal GPU that shares memory (not a VM's)"))
    func aScreenshotShowsTheNativeFrames() throws {
        // Mixed: a native HEVC region (partial claims) and a BGRA AV1 one.
        let p = Pair(width: 456, height: 298)
        p.frames.buffers[1] = Self.yuvFrame(width: 320, height: 192, seed: 1, chroma: .smooth)
        p.frames.buffers[9] = Self.yuvFrame(width: 136, height: 106, seed: 9, chroma: .smooth)
        p.lossless(seq: 1, tiles: Array(0..<p.grid.count))
        p.video(.start(region: 0, generation: 1, x: 64, y: 0, width: 320, height: 192, codec: VideoCodec.hevc, config: []))
        p.video(.start(region: 1, generation: 1, x: 0, y: 192, width: 136, height: 106, codec: VideoCodec.av1, config: []))
        p.frame(stamp: 50, claims: .runs([VideoClaims.TileRun(start: 0, count: 9)]), id: 1)
        p.frame(region: 1, stamp: 50, id: 9)
        p.check("mixed")
        expectScreenshots(p, step: "mixed")
        // All native, no overlay.
        let q = Pair(width: 256, height: 192)
        q.frames.buffers[1] = Self.yuvFrame(width: 256, height: 192, seed: 3, chroma: .smooth)
        q.lossless(seq: 1, tiles: Array(0..<q.grid.count))
        q.video(.start(region: 0, generation: 1, x: 0, y: 0, width: 256, height: 192, codec: VideoCodec.hevc, config: []))
        q.frame(stamp: 10, id: 1)
        #expect(!q.gpu.hasCPUOverlay)
        expectScreenshots(q, step: "all native")
        #expect(!q.gpu.hasCPUOverlay, "a screenshot doesn't make the overlay")
    }

    /// The GPU viewer's screenshot against the CPU viewer's (exact on canvas tiles, within
    /// `tolerance` on video tiles), and the CPU viewer's against the capture as it was.
    func expectScreenshots(_ p: Pair, step: String) {
        let count = p.width * p.height * 4
        var gpu = [UInt8](repeating: 0, count: count), cpu = gpu
        #expect(gpu.withUnsafeMutableBytes { p.gpu.compositeScreen(into: $0) })
        #expect(cpu.withUnsafeMutableBytes { p.cpu.compositeScreen(into: $0) })
        // The capture before the GPU composite: canvas, then each overlay tile that shows.
        let before: [UInt8] = p.cpu.withPresentSources { canvas, overlay, shows in
            var out = Array(canvas)
            guard let overlay else { return out }
            for t in 0..<p.grid.count where shows(t) {
                let (x, y, tw, th) = p.grid.rect(of: t)
                for r in y..<(y + th) {
                    let o = (r * p.width + x) * 4
                    out.replaceSubrange(o..<(o + tw * 4), with: overlay[o..<(o + tw * 4)])
                }
            }
            return out
        } ?? []
        #expect(cpu == before, "\(step): no GPU composite, the capture as it was")
        var worst = 0, mismatchedExact = -1, videoTiles = 0
        for t in 0..<p.grid.count {
            let (x, y, tw, th) = p.grid.rect(of: t)
            let video = p.cpu.tileShowsVideo(t)
            if video { videoTiles += 1 }
            for r in y..<(y + th) {
                for i in ((r * p.width + x) * 4)..<((r * p.width + x + tw) * 4) where gpu[i] != cpu[i] {
                    if !video, mismatchedExact < 0 { mismatchedExact = t }
                    worst = max(worst, abs(Int(gpu[i]) - Int(cpu[i])))
                }
            }
        }
        #expect(videoTiles > 0, "\(step): setup: video shows")
        #expect(mismatchedExact < 0, "\(step): tile \(mismatchedExact) isn't its canvas copy")
        #expect(worst <= Self.tolerance, "\(step): a video tile off by \(worst)")
    }

    /// A BGRA frame of a region that isn't tile-aligned, over tiles still showing a native frame
    /// (a stopped region's lingering last frame): the edge tiles it only partly covers keep that
    /// frame around its new pixels, as on the CPU composite, not the overlay's black.
    @Test(.enabled(if: GPUCompositeTests.gpuComposites, "needs a Metal GPU that shares memory (not a VM's)"))
    func anUnalignedFrameOverANativeTileKeepsTheRestOfIt() throws {
        let p = Pair(width: 256, height: 192) // 4 × 3 tiles
        p.frames.buffers[1] = Self.yuvFrame(width: 256, height: 192, seed: 1, chroma: .smooth)
        p.frames.buffers[2] = Self.yuvFrame(width: 100, height: 70, seed: 2, chroma: .smooth)
        p.lossless(seq: 1, tiles: Array(0..<p.grid.count))
        p.video(.start(region: 0, generation: 1, x: 0, y: 0, width: 256, height: 192, codec: VideoCodec.hevc, config: []))
        p.frame(stamp: 10, id: 1)
        p.check("native")
        #expect(!p.gpu.hasCPUOverlay)
        // STOP with nothing revealed: every tile keeps frame 1. Then an unaligned region over
        // part of tiles 0–2 and 4–6.
        p.video(.stop(region: 0, generation: 1, reveal: [0, 0]))
        p.video(.start(region: 0, generation: 2, x: 32, y: 32, width: 100, height: 70, codec: VideoCodec.hevc, config: []))
        p.frame(generation: 2, stamp: 20, id: 2)
        #expect(p.gpuDecoders.value.last.map { !$0.native } == true, "setup: the unaligned region is BGRA")
        p.check("unaligned over native")
    }

    // MARK: - A pass outlives its presenter

    /// Lives as long as the buffer it's attached to (a CVBuffer releases its attachments as it goes).
    final class Sentinel {}

    /// A presenter dropped while its pass runs (the Mac view's `reconfigure`, an in-session resize):
    /// it lives until the pass completes, so the frame still lands (the view's `blitInFlight`
    /// clears), and the frame the pass samples stays held until then though nothing else holds it
    /// (VideoToolbox would otherwise decode into it under the GPU). After the landing it goes.
    @Test(.enabled(if: GPUCompositeTests.gpuComposites, "needs a Metal GPU that shares memory (not a VM's)"))
    func aPresenterOutlivesItsPass() throws {
        let (width, height) = (256, 192)
        let frames = FrameBank()
        frames.buffers[1] = Self.yuvFrame(width: width, height: height, seed: 1, chroma: .smooth)
        frames.buffers[2] = Self.yuvFrame(width: width, height: height, seed: 2, chroma: .smooth)
        weak var sentinel: Sentinel?
        do {
            let s = Sentinel()
            sentinel = s
            CVBufferSetAttachment(frames.buffers[1]!, "glassact.test.sentinel" as CFString, s, .shouldNotPropagate)
        }
        let engine = ViewerEngine(transport: CaptureTransport(), videoDecoderFactory: { SyntheticDecoder(frames: frames) },
                                  gpuComposite: true)
        let hello = ControlMessage.hello(ver: WireVersion.current, width: UInt16(width), height: UInt16(height),
                                         tileSize: 64, pixfmt: PixelFormat.bgra8sRGB, caps: 0)
        engine.handleControl(Data(hello.encoded()), nowUS: 0)
        engine.handleVideo(Data(VideoMessage.start(region: 0, generation: 1, x: 0, y: 0, width: UInt16(width),
                                                   height: UInt16(height), codec: VideoCodec.hevc, config: []).encoded()),
                           nowUS: 0)
        func frame(_ stamp: UInt32, id: UInt8) {
            engine.handleVideo(Data(VideoMessage.frame(region: 0, generation: 1, seq: stamp, sync: true, captureUS: 0,
                                                       data: [id]).encoded()), nowUS: 0)
        }
        frame(10, id: 1)
        #expect(engine.gpuCompositeState == .active)
        let kernel = try #require(MetalCompositeKernel.loadNow())
        let gate = try #require(kernel.device.makeSharedEvent())
        var presenter: SurfacePresenter? = SurfacePresenter(grid: TileGrid(width: width, height: height), gpuComposite: true)
        weak let held = presenter
        presenter!.passGate = (gate, 1)
        let landing = DispatchSemaphore(value: 0)
        let landed = Mutex<(count: Int, frame: SurfacePresenter.Frame?)>((0, nil))
        let started = presenter!.present(from: engine) { frame in
            landed.withLock { $0 = ($0.count + 1, frame) }
            landing.signal()
        }
        #expect(started)
        // Frame 2 replaces frame 1 in the engine's entry, the test lets go of it, and the view of
        // the presenter: only the pass holds frame 1 now.
        frame(11, id: 2)
        frames.buffers[1] = nil
        presenter = nil
        #expect(held != nil, "the presenter lives while its pass runs")
        #expect(sentinel != nil, "the frame the pass samples is held until it completes")
        #expect(landing.wait(timeout: .now() + 0.2) == .timedOut, "setup: the gated pass hasn't run")
        gate.signaledValue = 1
        #expect(landing.wait(timeout: .now() + 5) == .success, "the frame landed")
        #expect(landed.withLock { $0.count } == 1)
        #expect(landed.withLock { $0.frame } != nil, "a completed pass's frame")
        // Then the presenter goes (its one hold let go: no leak).
        let deadline = Date().addingTimeInterval(2)
        while held != nil, Date() < deadline { Thread.sleep(forTimeInterval: 0.005) }
        #expect(held == nil, "the presenter goes once its pass has landed")
    }

    /// The engine goes too while a pass it fed runs (a session torn down mid-pass): the pass's frames
    /// keep the sources they came from (their textures' `CVMetalTextureCache`) until it completes,
    /// and the presenter, let go of on Metal's completion queue, releases the textures before the
    /// cache. It crashed in the full suite: textures released into a cache already freed.
    @Test(.enabled(if: GPUCompositeTests.gpuComposites, "needs a Metal GPU that shares memory (not a VM's)"))
    func aPassOutlivesItsEngine() throws {
        let (width, height) = (256, 192)
        let frames = FrameBank()
        frames.buffers[1] = Self.yuvFrame(width: width, height: height, seed: 3, chroma: .smooth)
        var engine: ViewerEngine? = ViewerEngine(transport: CaptureTransport(),
                                                 videoDecoderFactory: { SyntheticDecoder(frames: frames) },
                                                 gpuComposite: true)
        let hello = ControlMessage.hello(ver: WireVersion.current, width: UInt16(width), height: UInt16(height),
                                         tileSize: 64, pixfmt: PixelFormat.bgra8sRGB, caps: 0)
        engine!.handleControl(Data(hello.encoded()), nowUS: 0)
        engine!.handleVideo(Data(VideoMessage.start(region: 0, generation: 1, x: 0, y: 0, width: UInt16(width),
                                                    height: UInt16(height), codec: VideoCodec.hevc,
                                                    config: []).encoded()), nowUS: 0)
        engine!.handleVideo(Data(VideoMessage.frame(region: 0, generation: 1, seq: 10, sync: true, captureUS: 0,
                                                    data: [1]).encoded()), nowUS: 0)
        #expect(engine!.gpuCompositeState == .active)
        weak let sources = engine!.gpuSourcesForTesting
        #expect(sources != nil, "setup: the engine's native-frame sources")
        let kernel = try #require(MetalCompositeKernel.loadNow())
        let gate = try #require(kernel.device.makeSharedEvent())
        var presenter: SurfacePresenter? = SurfacePresenter(grid: TileGrid(width: width, height: height), gpuComposite: true)
        weak let held = presenter
        presenter!.passGate = (gate, 1)
        let landing = DispatchSemaphore(value: 0)
        let started = presenter!.present(from: engine!) { _ in landing.signal() }
        #expect(started)
        // The view lets go of the presenter and the session of its engine, the pass still to run.
        presenter = nil
        engine = nil
        frames.buffers[1] = nil
        #expect(held != nil && sources != nil, "the pass holds the presenter, and the presenter the sources")
        gate.signaledValue = 1
        #expect(landing.wait(timeout: .now() + 5) == .success, "the frame landed")
        let deadline = Date().addingTimeInterval(2)
        while held != nil || sources != nil, Date() < deadline { Thread.sleep(forTimeInterval: 0.005) }
        #expect(held == nil && sources == nil, "both go once the pass has landed, the textures first")
    }

    // MARK: - Fallback

    /// A GPU pass that fails: its frame isn't shown (nil), and the next present composites on the
    /// CPU — what the GPU showed materialized into the overlay, every surface repainted, the native
    /// decoders back to BGRA — once, for the rest of the session.
    @Test(.enabled(if: GPUCompositeTests.gpuComposites, "needs a Metal GPU that shares memory (not a VM's)"),
          arguments: [false, true])
    func aFailedPassFallsBackToTheCPUCompositeOnce(async: Bool) throws {
        let p = Pair(width: 456, height: 298)
        for id: UInt8 in 1...3 { p.frames.buffers[id] = Self.yuvFrame(width: 456, height: 298, seed: UInt64(id), chroma: .smooth) }
        p.lossless(seq: 1, tiles: Array(0..<p.grid.count))
        p.video(.start(region: 0, generation: 1, x: 0, y: 0, width: 456, height: 298, codec: VideoCodec.hevc, config: []))
        p.frame(stamp: 10, id: 1)
        p.check("before")
        #expect(!p.gpu.hasCPUOverlay, "all video native: no CPU overlay")
        p.gpuPresenter.gpuFaults = [.gpu]
        p.frame(stamp: 11, id: 2)
        let failed = async ? p.presentAsync() : p.gpuPresenter.blit(from: p.gpu)
        #expect(failed == nil, "the failed pass's frame isn't presented")
        #expect(p.gpu.wantsBlitAfterFailure(p.gpuPresenter))
        p.gpuPresenter.gpuFaults = []
        #expect(p.check("fallback", async: async) == 3, "every surface repainted")
        #expect(p.gpu.hasCPUOverlay, "made by the fallback, for what the GPU showed")
        #expect(p.gpu.gpuCompositeState == .failed("gpu_error"))
        #expect(p.fallbacks == ["gpu_error"], "logged once")
        #expect(p.gpuDecoders.value.map(\.ended) == [1], "the native decoder back to BGRA")
        #expect(p.gpuPresenter.compositeStats.fallbacks == 1)
        // From here, BGRA into the overlay and the CPU composite.
        let gpuPresents = p.gpuPresenter.compositeStats.gpuPresents
        p.frame(stamp: 12, id: 3)
        p.check("after")
        #expect(p.gpuPresenter.compositeStats.gpuPresents == gpuPresents)
        #expect(p.fallbacks.count == 1)
    }

    /// No device, no kernel, no texture cache, frames that won't wrap, surfaces that won't wrap:
    /// each leaves the session on the CPU composite, showing what the CPU viewer shows.
    @Test(arguments: [GPUCompositeFaults.noDevice, .pipeline, .textureCache, .texture, .surfaceTexture])
    func eachFailureLeavesTheCPUComposite(fault: GPUCompositeFaults) throws {
        guard MetalCompositeKernel.loadNow() != nil || fault == .noDevice || fault == .pipeline else { return }
        let p = Pair(width: 256, height: 192, gpuFaults: fault == .surfaceTexture ? [] : fault)
        p.gpuPresenter.gpuFaults = fault == .surfaceTexture ? fault : []
        p.frames.buffers[1] = Self.yuvFrame(width: 256, height: 192, seed: 1, chroma: .smooth)
        p.frames.buffers[2] = Self.yuvFrame(width: 256, height: 192, seed: 2, chroma: .smooth)
        p.lossless(seq: 1, tiles: Array(0..<p.grid.count))
        p.video(.start(region: 0, generation: 1, x: 0, y: 0, width: 256, height: 192, codec: VideoCodec.hevc, config: []))
        p.frame(stamp: 5, id: 1)
        // (frames that won't wrap: that frame is lost, like an undecodable one, and the next —
        // the sync frame it asked for — comes as BGRA)
        if fault != .texture { p.check("\(fault.rawValue)") }
        p.frame(stamp: 6, id: 2)
        p.check("\(fault.rawValue), next frame")
        guard case let .failed(reason) = p.gpu.gpuCompositeState else {
            Issue.record("still \(p.gpu.gpuCompositeState)")
            return
        }
        let expected = [(GPUCompositeFaults.noDevice, "no_device"), (.pipeline, "kernel"), (.textureCache, "texture_cache"),
                        (.texture, "texture"), (.surfaceTexture, "surface_texture")].first { $0.0 == fault }?.1
        #expect(reason == expected)
        // A failure before any region ran natively isn't a mid-session fallback.
        #expect(p.fallbacks == ((fault == .texture || fault == .surfaceTexture) ? [reason] : []))
        #expect(p.gpuPresenter.compositeStats.gpuPresents == 0)
    }

    // MARK: - Real VideoToolbox frames

    /// A native frame VideoToolbox hands over that the composite can't read (another size or
    /// format) ends native frames for the region, once: that frame is lost, the rebuilt session
    /// waits for a sync frame and decodes BGRA at the region's size, and stays BGRA — not a native
    /// session rebuilt each frame until the region fails at 2 s.
    @Test(.enabled(if: VTIsHardwareDecodeSupported(kCMVideoCodecType_HEVC), "needs hardware HEVC"))
    func aNativeFrameTheCompositeCantReadEndsNativeFramesOnce() throws {
        let (width, height, count) = (256, 192, 4)
        let encoder = VTHEVCRegionEncoder(callbackQueue: DispatchQueue(label: "test.gpu.composite.mismatch"))
        let delivered = Mutex<[([UInt8], Bool, [UInt8]?)]>([])
        let all = DispatchSemaphore(value: 0)
        #expect(encoder.start(width: width, height: height) { data, sync, config in
            if delivered.withLock({ $0.append((data, sync, config)); return $0.count }) == count { all.signal() }
        })
        for (i, frame) in VTVideoTests.makeFrames(width: width, height: height, count: count).enumerated() {
            frame.withUnsafeBytes { encoder.encode(bgra: $0, forceSync: i == 0 || i == 2, timeUS: UInt64(i) * 16_667) }
        }
        try #require(all.wait(timeout: .now() + 15) == .success)
        encoder.stop()
        let stream = delivered.withLock { $0 }
        let config = try #require(stream.first?.2)
        try #require(stream[0].1 && !stream[1].1 && stream[2].1, "setup: sync frames at 0 and 2")

        let decoder = VTRegionDecoder(nativeYUV: false)
        decoder.requestNativeFrames()
        #expect(decoder.start(codec: VideoCodec.hevc, config: config, width: width, height: height))
        #expect(decoder.deliversNativeFrames)
        decoder.nativeFrameMismatch = true
        var pixels = 0, natives = 0
        func decode(_ i: Int) -> Bool {
            decoder.decode(stream[i].0, sync: stream[i].1, onPixels: { buffer, rowBytes in
                pixels += 1
                #expect(rowBytes >= width * 4 && buffer.count >= (height - 1) * rowBytes + width * 4, "BGRA at the region's size")
            }, onNativeFrame: { _ in natives += 1 })
        }
        #expect(!decode(0), "the frame the composite can't read is lost")
        #expect(!decoder.deliversNativeFrames, "native frames end at once")
        #expect(!decode(1), "the rebuilt session waits for a sync frame")
        #expect(decode(2), "the next sync frame decodes")
        #expect(decode(3))
        #expect(pixels == 2 && natives == 0, "as BGRA")
        #expect(!decoder.deliversNativeFrames, "and stays BGRA")
        decoder.stop()
    }

    /// VideoToolbox in native-frame mode delivers '420v' at the stream's picture size — a reduced
    /// stream not scaled up, a block-padded one cropped — and the GPU composite of those frames
    /// shows what the CPU composite of VideoToolbox's own region-size output shows (its scaling
    /// for the reduced stream), to within the filters' difference.
    @Test(.enabled(if: GPUCompositeTests.gpuComposites && VTIsHardwareDecodeSupported(kCMVideoCodecType_HEVC),
                   "needs hardware HEVC and a Metal GPU that shares memory"),
          arguments: [100, 50])
    func videoToolboxNativeFramesComposite(percent: Int) throws {
        let (width, height, count) = (640, 360, 6) // 360: coded 368 tall, cropped
        let encoder = VTHEVCRegionEncoder(callbackQueue: DispatchQueue(label: "test.gpu.composite"))
        encoder.setMotionScale(percent)
        let delivered = Mutex<[([UInt8], Bool, [UInt8]?)]>([])
        let all = DispatchSemaphore(value: 0)
        #expect(encoder.start(width: width, height: height) { data, sync, config in
            if delivered.withLock({ $0.append((data, sync, config)); return $0.count }) == count { all.signal() }
        })
        let pictures = VTVideoTests.makeFrames(width: width, height: height, count: count)
        for (i, frame) in pictures.enumerated() {
            frame.withUnsafeBytes { encoder.encode(bgra: $0, forceSync: i == 0, timeUS: UInt64(i) * 16_667) }
        }
        try #require(all.wait(timeout: .now() + 15) == .success)
        encoder.stop()
        let stream = delivered.withLock { $0 }
        let config = try #require(stream.first?.2)
        let coded = VTHEVCRegionEncoder.codedSize(width: width, height: height, percent: percent)

        let native = VTRegionDecoder(nativeYUV: true)
        native.requestNativeFrames()
        #expect(native.start(codec: VideoCodec.hevc, config: config, width: width, height: height))
        #expect(native.deliversNativeFrames)
        var sizes: Set<String> = []
        var formats: Set<OSType> = []
        var decodedNative = 0
        for (data, sync, _) in stream {
            let ok = native.decode(data, sync: sync, onPixels: { _, _ in Issue.record("BGRA from a native session") },
                                   onNativeFrame: { frame in
                                       formats.insert(CVPixelBufferGetPixelFormatType(frame))
                                       sizes.insert("\(CVPixelBufferGetWidth(frame))x\(CVPixelBufferGetHeight(frame))")
                                   })
            if ok { decodedNative += 1 }
        }
        #expect(decodedNative == stream.count)
        #expect(formats == [kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange])
        #expect(sizes == ["\(coded.width)x\(coded.height)"], "native frames at the picture size")
        native.endNativeFrames()
        #expect(!native.deliversNativeFrames)
        let rebuilt = native.decode(stream[1].0, sync: false) { _, _ in }
        #expect(!rebuilt, "a rebuilt session waits for a sync frame")
        native.stop()

        // Through two viewers: VideoToolbox's decoder in each, one native with the GPU composite.
        let gpu = ViewerEngine(transport: CaptureTransport(), videoDecoderFactory: { VTRegionDecoder() },
                               extraVideoCaps: WireCaps.videoReducedHEVC, gpuComposite: true)
        let cpu = ViewerEngine(transport: CaptureTransport(), videoDecoderFactory: { VTRegionDecoder() },
                               extraVideoCaps: WireCaps.videoReducedHEVC)
        let grid = TileGrid(width: width, height: height)
        let gpuPresenter = SurfacePresenter(grid: grid, gpuComposite: true), cpuPresenter = SurfacePresenter(grid: grid)
        for v in [gpu, cpu] {
            let hello = ControlMessage.hello(ver: WireVersion.current, width: UInt16(width), height: UInt16(height),
                                             tileSize: 64, pixfmt: PixelFormat.bgra8sRGB, caps: 0)
            v.handleControl(Data(hello.encoded()), nowUS: 0)
            v.handleVideo(Data(VideoMessage.start(region: 0, generation: 1, x: 0, y: 0, width: UInt16(width),
                                                  height: UInt16(height), codec: VideoCodec.hevc, config: config).encoded()),
                          nowUS: 0)
            for (i, (data, sync, _)) in stream.enumerated() {
                v.handleVideo(Data(VideoMessage.frame(region: 0, generation: 1, seq: UInt32(10 + i), sync: sync,
                                                      captureUS: 0, data: data).encoded()), nowUS: 0)
            }
        }
        #expect(gpu.gpuCompositeState == .active)
        let g = try #require(gpuPresenter.blit(from: gpu)), c = try #require(cpuPresenter.blit(from: cpu))
        #expect(gpuPresenter.compositeStats.lastGPUTiles == grid.count && gpuPresenter.compositeStats.lastCPUCopyBytes == 0,
                "full-screen video: every tile on the GPU, no CPU copy")
        g.surface.lock(options: .readOnly, seed: nil)
        c.surface.lock(options: .readOnly, seed: nil)
        defer {
            g.surface.unlock(options: .readOnly, seed: nil)
            c.surface.unlock(options: .readOnly, seed: nil)
        }
        var sum = 0, n = 0
        for y in 0..<height {
            let a = g.surface.baseAddress.advanced(by: y * g.surface.bytesPerRow).assumingMemoryBound(to: UInt8.self)
            let b = c.surface.baseAddress.advanced(by: y * c.surface.bytesPerRow).assumingMemoryBound(to: UInt8.self)
            for x in 0..<width {
                for k in 0..<3 { sum += abs(Int(a[x * 4 + k]) - Int(b[x * 4 + k])) }
                n += 3
            }
        }
        let mean = Double(sum) / Double(n)
        print(String(format: "GPU composite of VideoToolbox's frames at %d %%: mean |Δ| %.3f against the CPU composite", percent, mean))
        #expect(mean < (percent == 100 ? 1.5 : 4.0), "mean |Δ| \(mean) against the CPU composite of VideoToolbox's frames")
    }
}

extension ViewerEngine {
    /// Test hook: the presenter owes a present after a failed pass (the display link asks).
    func wantsBlitAfterFailure(_ presenter: SurfacePresenter) -> Bool { presenter.wantsBlit(from: self) }
}

// MARK: - INV-7: a steady-state present allocates nothing of its own

extension GPUCompositeTests {
    /// INV-7 on the GPU composite's present (§8.1): with full-screen native video, a frame a
    /// present, the apply queue's part of a present — drain, union, copies, tile list, encoding,
    /// commit — allocates only what any Metal submission does (the command buffer, its encoder, the
    /// completion handler's block: measured here on a bare pass with the same calls), as a SCROLL's
    /// one allocation is the Data every control frame takes. No per-present textures, buffers or
    /// Swift allocations. Counted on the calling thread (`MallocCounter`), asserted in optimized
    /// builds only (`ScrollAllocationTests.assertsCounts`).
    @Test(.enabled(if: GPUCompositeTests.gpuComposites, "needs a Metal GPU that shares memory (not a VM's)"),
          arguments: [true, false])
    func INV_7_steadyStatePresentAllocatesOnlyMetalsSubmission(async: Bool) throws {
        switch MallocCounter.install() {
        case .installed: break
        case .missing:
            Issue.record("libmalloc exports no malloc_logger")
            return
        case .busy: return // another suite, MallocStackLogging or Instruments owns the hook
        }
        defer { MallocCounter.uninstall() }
        let (width, height) = (1280, 768)
        let frames = FrameBank()
        for id: UInt8 in 1...4 { frames.buffers[id] = Self.yuvFrame(width: 640, height: 384, seed: UInt64(id), chroma: .smooth) }
        let engine = ViewerEngine(transport: CaptureTransport(), videoDecoderFactory: { SyntheticDecoder(frames: frames) },
                                  gpuComposite: true)
        let hello = ControlMessage.hello(ver: WireVersion.current, width: UInt16(width), height: UInt16(height),
                                         tileSize: 64, pixfmt: PixelFormat.bgra8sRGB, caps: 0)
        engine.handleControl(Data(hello.encoded()), nowUS: 0)
        engine.handleVideo(Data(VideoMessage.start(region: 0, generation: 1, x: 0, y: 0, width: UInt16(width),
                                                   height: UInt16(height), codec: VideoCodec.hevc, config: []).encoded()),
                           nowUS: 0)
        let presenter = SurfacePresenter(grid: TileGrid(width: width, height: height), gpuComposite: true)
        let landedSignal = DispatchSemaphore(value: 0)
        let landed: @Sendable (SurfacePresenter.Frame?) -> Void = { _ in landedSignal.signal() }
        var stamp: UInt32 = 10
        // One present: a new frame first (outside the count), then the present counted.
        func present() -> Int? {
            stamp += 1
            engine.handleVideo(Data(VideoMessage.frame(region: 0, generation: 1, seq: stamp, sync: true, captureUS: 0,
                                                       data: [UInt8(1 + stamp % 4)]).encoded()), nowUS: 0)
            if async {
                var started = false
                let n = MallocCounter.count { started = presenter.present(from: engine, landed: landed) }
                #expect(started)
                #expect(landedSignal.wait(timeout: .now() + 5) == .success)
                return n
            }
            var frame: SurfacePresenter.Frame?
            let n = MallocCounter.count { frame = presenter.blit(from: engine) }
            #expect(frame != nil)
            return n
        }
        for _ in 0..<12 { _ = present() } // warm: every surface's texture, the caches, Metal's pools
        // The boundary: a bare pass with the presenter's calls (its pipeline, three textures, a
        // buffer, its bytes, one dispatch, a stored completion handler), on the same queue.
        let kernel = try #require(MetalCompositeKernel.loadNow())
        let target = try #require(kernel.device.makeTexture(descriptor: {
            let d = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .bgra8Unorm, width: 64, height: 64, mipmapped: false)
            d.usage = [.shaderWrite, .shaderRead]
            return d
        }()))
        let list = try #require(kernel.device.makeBuffer(length: 4, options: .storageModeShared))
        let done = DispatchSemaphore(value: 0)
        let handler: @Sendable (any MTLCommandBuffer) -> Void = { _ in done.signal() }
        var params = MetalCompositeKernel.Params(originX: 0, originY: 0, invWidth: 1 / 64, invHeight: 1 / 64, crR: 0, cbG: 0,
                                                 crG: 0, cbB: 0, offset: 0, cols: 1, canvasWidth: 64, canvasHeight: 64)
        func bare() -> Int? {
            let n = MallocCounter.count {
                guard let commands = kernel.queue.makeCommandBuffer(), let encoder = commands.makeComputeCommandEncoder() else {
                    return
                }
                encoder.setComputePipelineState(kernel.pipeline)
                encoder.setTexture(target, index: 2)
                encoder.setBuffer(list, offset: 0, index: 0)
                encoder.setTexture(target, index: 0)
                encoder.setTexture(target, index: 1)
                encoder.setBytes(&params, length: MemoryLayout<MetalCompositeKernel.Params>.stride, index: 1)
                encoder.dispatchThreadgroups(MTLSize(width: 1, height: 1, depth: 0), threadsPerThreadgroup: MTLSize(width: 1, height: 1, depth: 1))
                encoder.endEncoding()
                if async { commands.addCompletedHandler(handler) }
                commands.commit()
                if !async { commands.waitUntilCompleted() }
            }
            if async { _ = done.wait(timeout: .now() + 5) }
            return n
        }
        for _ in 0..<12 { _ = bare() }
        var boundaries: [Int] = [], presents: [Int] = []
        for _ in 0..<8 {
            boundaries.append(try #require(bare()))
            presents.append(try #require(present()))
        }
        #expect(presenter.compositeStats.lastGPUTiles == TileGrid(width: width, height: height).count)
        #expect(presenter.compositeStats.lastCPUCopyBytes == 0, "full-screen video: no CPU copy")
        print("GPU composite present allocations (\(async ? "async" : "sync")): \(presents), a bare Metal pass: \(boundaries)")
        if ScrollAllocationTests.assertsCounts, let boundary = boundaries.min(), boundary > 0 {
            #expect(presents.min()! <= boundary, "a present allocated \(presents) against Metal's \(boundaries)")
            #expect(presents.max()! <= boundaries.max()!, "a present allocated \(presents) against Metal's \(boundaries)")
        }
    }
}
