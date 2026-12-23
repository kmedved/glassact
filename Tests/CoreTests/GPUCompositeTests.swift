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
/// scale, and of a reference upscale for reduced streams (luma by a clamped Catmull-Rom, chroma
/// bilinear: Wave 11; full scale stays Wave 10C-2's kernel bit for bit). Which tiles show video is the
/// CPU composite's decision exactly (INV-8): partial claims, a dissolve's repaint taking tiles back,
/// REVEAL, STOP, a new generation over a stopped one's lingering frame. Each way it can fail falls
/// back to the CPU composite, once.
@Suite(.serialized) struct GPUCompositeTests {
    /// A real GPU composites here (not a VM's paravirtual one, whose arithmetic isn't trusted).
    static let gpuComposites: Bool = {
        guard MetalCompositeKernel.hasUnifiedMemoryDevice, let kernel = MetalCompositeKernel.loadNow() else { return false }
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
    /// at its own size), video range, the buffer's matrix, rounded. Packed BGRA. A reduced frame
    /// (smaller either way, Wave 11): luma by the clamped Catmull-Rom instead (`clampedCatmullRom`),
    /// unless `luma` is `.bilinear`.
    static func reference(_ buffer: CVPixelBuffer, width: Int, height: Int,
                          luma: CompositeLumaUpscale = .clampedCatmullRom) -> [UInt8] {
        CVPixelBufferLockBaseAddress(buffer, .readOnly)
        defer { CVPixelBufferUnlockBaseAddress(buffer, .readOnly) }
        let y = CVPixelBufferGetBaseAddressOfPlane(buffer, 0)!.assumingMemoryBound(to: UInt8.self)
        let c = CVPixelBufferGetBaseAddressOfPlane(buffer, 1)!.assumingMemoryBound(to: UInt8.self)
        let (yw, yh, ys) = (CVPixelBufferGetWidthOfPlane(buffer, 0), CVPixelBufferGetHeightOfPlane(buffer, 0),
                            CVPixelBufferGetBytesPerRowOfPlane(buffer, 0))
        let (cw, ch, cs) = (CVPixelBufferGetWidthOfPlane(buffer, 1), CVPixelBufferGetHeightOfPlane(buffer, 1),
                            CVPixelBufferGetBytesPerRowOfPlane(buffer, 1))
        let m = MetalCompositeKernel.matrix(bt601: VideoGPUSources.isBT601(buffer))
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
        let scaled = luma == .clampedCatmullRom && (yw < width || yh < height)
        func px(_ v: Double) -> UInt8 { UInt8(min(255, max(0, v.rounded()))) }
        var out = [UInt8](repeating: 255, count: width * height * 4)
        for py in 0..<height {
            let v = (Double(py) + 0.5) / Double(height)
            for pxl in 0..<width {
                let u = (Double(pxl) + 0.5) / Double(width)
                let lum = ((scaled ? clampedCatmullRom(y, ys, yw, yh, u, v) : sample(y, ys, yw, yh, 1, 0, u, v)) - 16) * 255 / 219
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

    /// Catmull-Rom's weights (B = 0, C = ½) for the four texels around a point `f` past the second.
    static func catmullRom(_ f: Double) -> [Double] {
        let f2 = f * f, f3 = f2 * f
        return [0.5 * (-f + 2 * f2 - f3), 0.5 * (2 - 5 * f2 + 3 * f3), 0.5 * (f + 4 * f2 - 3 * f3), 0.5 * (f3 - f2)]
    }

    /// A luma plane at (`u`, `v`) as the scaled kernel reads it: Catmull-Rom over the 4×4 texels
    /// around the point (edges clamped), clamped to the min and max of the bilinear 2×2.
    static func clampedCatmullRom(_ base: UnsafePointer<UInt8>, _ stride: Int, _ pw: Int, _ ph: Int,
                                  _ u: Double, _ v: Double) -> Double {
        let x = u * Double(pw) - 0.5, y = v * Double(ph) - 0.5
        let x0 = Int(x.rounded(.down)), y0 = Int(y.rounded(.down))
        let wx = catmullRom(x - Double(x0)), wy = catmullRom(y - Double(y0))
        func at(_ xi: Int, _ yi: Int) -> Double { Double(base[min(max(yi, 0), ph - 1) * stride + min(max(xi, 0), pw - 1)]) }
        var sum = 0.0
        for j in 0..<4 {
            var row = 0.0
            for i in 0..<4 { row += wx[i] * at(x0 - 1 + i, y0 - 1 + j) }
            sum += wy[j] * row
        }
        let near = [at(x0, y0), at(x0 + 1, y0), at(x0, y0 + 1), at(x0 + 1, y0 + 1)]
        return min(max(sum, near.min()!), near.max()!)
    }

    /// A region decoder whose frames are the test's '420v' buffers (`frames[data[0]]`): native
    /// when asked for (and HEVC), else BGRA at the region's size — the product's CPU conversion
    /// (vImage, `VideoGPUSources.convertWithVImage`) where the frame is the region's size, the reference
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
               let bgra = VideoGPUSources.convertWithVImage(buffer, bt601: VideoGPUSources.isBT601(buffer)) {
                out = Array(bgra)
                bgra.deallocate()
            } else {
                out = GPUCompositeTests.reference(buffer, width: width, height: height)
            }
            converted[key] = out
            return out
        }
    }

    // MARK: - A viewer pair

    /// Two viewers fed the same messages: `gpu` (its HEVC regions native) and `cpu` (the CPU
    /// composite: no Metal device), each with its presenter; `check` presents on both and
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
            }, supportedVideoCodecs: [VideoCodec.hevc, VideoCodec.av1])
            gpu.gpuFaults = gpuFaults
            cpu = ViewerEngine(transport: CaptureTransport(), videoDecoderFactory: { SyntheticDecoder(frames: frames, bgra: cpuBGRA) },
                               supportedVideoCodecs: [VideoCodec.hevc, VideoCodec.av1])
            cpu.gpuFaults = .noDevice
            for v in [gpu, cpu] {
                let hello = ControlMessage.hello(ver: WireVersion.current, width: UInt16(width), height: UInt16(height),
                                                 tileSize: 64, pixfmt: PixelFormat.bgra8sRGB, caps: 0)
                v.handleControl(Data(hello.encoded()), nowUS: 0)
            }
            gpuPresenter = SurfacePresenter(grid: grid)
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
            if let full = SurfacePresenter(grid: grid).blit(from: gpu) {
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
            _ = cpu.withCompositeSources { canvas, overlay, _, source in
                for t in 0..<grid.count {
                    let (x, y, tw, th) = grid.rect(of: t)
                    let video = source(t) == SurfacePresenter.fromOverlay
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

    /// Reduced streams (Wave 10A's 75 / 67 / 50 / 33 %), and full scale with sharp chroma: the
    /// pass scales the coded frame up as the reference does (luma by the clamped Catmull-Rom,
    /// chroma bilinear; Wave 11), to within `tolerance`; full scale by Wave 10C-2's kernel.
    @Test(.enabled(if: GPUCompositeTests.gpuComposites, "needs a Metal GPU that shares memory (not a VM's)"),
          arguments: [100, 75, 67, 50, 33])
    func reducedStreamsScaleUpAsTheReferenceDoes(percent: Int) throws {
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
        // The scaled kernel ran for the reduced stream's tiles only.
        let stats = p.gpuPresenter.compositeStats
        #expect(percent == 100 ? stats.scaledTiles == 0 : stats.scaledTiles == stats.gpuTiles)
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
        let presenter = SurfacePresenter(grid: p.grid)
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
        let before: [UInt8] = p.cpu.withCompositeSources { canvas, overlay, _, source in
            var out = Array(canvas)
            guard let overlay else { return out }
            for t in 0..<p.grid.count where source(t) == SurfacePresenter.fromOverlay {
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
        let engine = ViewerEngine(transport: CaptureTransport(), videoDecoderFactory: { SyntheticDecoder(frames: frames) })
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
        var presenter: SurfacePresenter? = SurfacePresenter(grid: TileGrid(width: width, height: height))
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
                                                 videoDecoderFactory: { SyntheticDecoder(frames: frames) })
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
        var presenter: SurfacePresenter? = SurfacePresenter(grid: TileGrid(width: width, height: height))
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

    // MARK: - The CPU conversion (the fallback, screenshots)

    /// vImage's '420v' → BGRA against the matrix's own arithmetic, over every chroma pair, each
    /// with Y spread over its range and its chroma repeated over its 2×2: within 1, opaque.
    @Test(arguments: [false, true])
    func theCPUConversionFollowsTheMatrix(bt601: Bool) throws {
        let (width, height) = (512, 512)
        let buffer = Self.yuvFrame(width: width, height: height, seed: 1, chroma: .smooth, bt601: bt601)
        CVPixelBufferLockBaseAddress(buffer, [])
        let y = CVPixelBufferGetBaseAddressOfPlane(buffer, 0)!.assumingMemoryBound(to: UInt8.self)
        let c = CVPixelBufferGetBaseAddressOfPlane(buffer, 1)!.assumingMemoryBound(to: UInt8.self)
        let ys = CVPixelBufferGetBytesPerRowOfPlane(buffer, 0), cs = CVPixelBufferGetBytesPerRowOfPlane(buffer, 1)
        func luma(_ cb: Int, _ cr: Int, _ k: Int) -> UInt8 { UInt8((cb * 7 + cr * 13 + k * 64) & 255) }
        for cr in 0..<256 {
            for cb in 0..<256 {
                (c[cr * cs + cb * 2], c[cr * cs + cb * 2 + 1]) = (UInt8(cb), UInt8(cr))
                for k in 0..<4 { y[(cr * 2 + k / 2) * ys + cb * 2 + k % 2] = luma(cb, cr, k) }
            }
        }
        CVPixelBufferUnlockBaseAddress(buffer, [])
        let bgra = try #require(VideoGPUSources.convertWithVImage(buffer, bt601: bt601))
        defer { bgra.deallocate() }
        let m = MetalCompositeKernel.matrix(bt601: bt601)
        var worst = 0
        for cr in 0..<256 {
            for cb in 0..<256 {
                let u = (Double(cb) - 128) * 255 / 224, v = (Double(cr) - 128) * 255 / 224
                for k in 0..<4 {
                    let l = (Double(luma(cb, cr, k)) - 16) * 255 / 219
                    let want = [l + Double(m.cbB) * u, l + Double(m.cbG) * u + Double(m.crG) * v, l + Double(m.crR) * v, 255]
                    let o = ((cr * 2 + k / 2) * width + cb * 2 + k % 2) * 4
                    for i in 0..<4 { worst = max(worst, abs(Int(bgra[o + i]) - Int(min(255, max(0, want[i].rounded()))))) }
                }
            }
        }
        #expect(worst <= 1, "max |Δ| \(worst)")
    }

    /// VideoToolbox's tag picks the matrix: BT.601 when it says so, BT.709 otherwise (untagged, or
    /// any other matrix).
    @Test func theMatrixFollowsTheBuffersTag() {
        func tagged(_ matrix: CFString?) -> Bool {
            let buffer = Self.yuvFrame(width: 2, height: 2, seed: 1, chroma: .smooth)
            CVBufferRemoveAttachment(buffer, kCVImageBufferYCbCrMatrixKey)
            if let matrix { CVBufferSetAttachment(buffer, kCVImageBufferYCbCrMatrixKey, matrix, .shouldPropagate) }
            return VideoGPUSources.isBT601(buffer)
        }
        #expect(tagged(kCVImageBufferYCbCrMatrix_ITU_R_601_4))
        #expect(!tagged(kCVImageBufferYCbCrMatrix_ITU_R_709_2))
        #expect(!tagged(nil))
        #expect(!tagged(kCVImageBufferYCbCrMatrix_ITU_R_2020))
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

        let decoder = VTRegionDecoder()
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

        let native = VTRegionDecoder()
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
                               extraVideoCaps: WireCaps.videoReducedHEVC)
        let cpu = ViewerEngine(transport: CaptureTransport(), videoDecoderFactory: { VTRegionDecoder() },
                               extraVideoCaps: WireCaps.videoReducedHEVC)
        let grid = TileGrid(width: width, height: height)
        cpu.gpuFaults = .noDevice
        let gpuPresenter = SurfacePresenter(grid: grid), cpuPresenter = SurfacePresenter(grid: grid)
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
        // (outside the pictures' noise, where VideoToolbox's chroma filter and ours differ)
        for y in 0..<height where !(40..<104).contains(y) {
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

// MARK: - Wave 11: a reduced stream's luma, scaled up by a clamped Catmull-Rom

extension GPUCompositeTests {
    /// Wave 10C-2's kernel as it shipped (glassact 1221c03), frozen: a full-scale frame must still
    /// compose exactly as it did.
    static let wave10C2Source = """
        #include <metal_stdlib>
        using namespace metal;
        struct Params {
            int originX; int originY; float invWidth; float invHeight;
            float crR; float cbG; float crG; float cbB;
            uint offset; uint cols; uint canvasWidth; uint canvasHeight;
        };
        constexpr sampler s(coord::normalized, address::clamp_to_edge, filter::linear);
        kernel void composite_420v(texture2d<float, access::sample> luma [[texture(0)]],
                                   texture2d<float, access::sample> chroma [[texture(1)]],
                                   texture2d<float, access::write> out [[texture(2)]],
                                   const device uint *tiles [[buffer(0)]],
                                   constant Params &p [[buffer(1)]],
                                   uint3 gid [[thread_position_in_grid]]) {
            uint t = tiles[p.offset + gid.z];
            uint2 px = uint2((t % p.cols) * 64 + gid.x, (t / p.cols) * 64 + gid.y);
            if (px.x >= p.canvasWidth || px.y >= p.canvasHeight) return;
            float2 uv = float2(float(int(px.x) - p.originX) + 0.5, float(int(px.y) - p.originY) + 0.5)
                * float2(p.invWidth, p.invHeight);
            float y = (luma.sample(s, uv).r * 255.0 - 16.0) * (255.0 / 219.0);
            float2 c = (chroma.sample(s, uv).rg * 255.0 - 128.0) * (255.0 / 224.0);
            float3 rgb = float3(y + p.crR * c.y, y + p.cbG * c.x + p.crG * c.y, y + p.cbB * c.x);
            out.write(float4(clamp(rgb * (1.0 / 255.0), 0.0, 1.0), 1.0), px);
        }
        """

    /// `buffer` shown full-screen over a `width`×`height` canvas through the product: an engine with
    /// the GPU composite, a region over the whole canvas, its frame, a new presenter's (full)
    /// composite. Packed BGRA, and the presenter's stats.
    static func compose(_ buffer: CVPixelBuffer, width: Int, height: Int,
                        luma: CompositeLumaUpscale = .clampedCatmullRom) throws -> (pixels: [UInt8], stats: SurfacePresenter.CompositeStats) {
        let frames = FrameBank()
        frames.buffers[1] = buffer
        let engine = ViewerEngine(transport: CaptureTransport(), videoDecoderFactory: { SyntheticDecoder(frames: frames) })
        let hello = ControlMessage.hello(ver: WireVersion.current, width: UInt16(width), height: UInt16(height),
                                         tileSize: 64, pixfmt: PixelFormat.bgra8sRGB, caps: 0)
        engine.handleControl(Data(hello.encoded()), nowUS: 0)
        engine.handleVideo(Data(VideoMessage.start(region: 0, generation: 1, x: 0, y: 0, width: UInt16(width),
                                                   height: UInt16(height), codec: VideoCodec.hevc, config: []).encoded()),
                           nowUS: 0)
        engine.handleVideo(Data(VideoMessage.frame(region: 0, generation: 1, seq: 10, sync: true, captureUS: 0,
                                                   data: [1]).encoded()), nowUS: 0)
        let presenter = SurfacePresenter(grid: TileGrid(width: width, height: height))
        presenter.lumaUpscale = luma
        let frame = try #require(presenter.blit(from: engine))
        #expect(presenter.compositeStats.lastGPUTiles == TileGrid(width: width, height: height).count, "every tile on the GPU")
        let s = frame.surface
        s.lock(options: .readOnly, seed: nil)
        defer { s.unlock(options: .readOnly, seed: nil) }
        var out = [UInt8](repeating: 0, count: width * height * 4)
        out.withUnsafeMutableBytes { dst in
            for row in 0..<height {
                dst.baseAddress!.advanced(by: row * width * 4)
                    .copyMemory(from: s.baseAddress.advanced(by: row * s.bytesPerRow), byteCount: width * 4)
            }
        }
        return (out, presenter.compositeStats)
    }

    /// `buffer` over a `width`×`height` canvas by the frozen Wave 10C-2 kernel, dispatched as its
    /// presenter dispatched it (every tile, its Params). Packed BGRA.
    static func wave10C2Composite(_ buffer: CVPixelBuffer, width: Int, height: Int) throws -> [UInt8] {
        let device = try #require(MetalCompositeKernel.loadNow()).device
        let library = try device.makeLibrary(source: wave10C2Source, options: nil)
        let pipeline = try device.makeComputePipelineState(function: try #require(library.makeFunction(name: "composite_420v")))
        var made: CVMetalTextureCache?
        try #require(CVMetalTextureCacheCreate(nil, nil, device, nil, &made) == kCVReturnSuccess)
        let cache = try #require(made)
        func plane(_ index: Int, _ format: MTLPixelFormat) throws -> (CVMetalTexture, any MTLTexture) {
            var ref: CVMetalTexture?
            try #require(CVMetalTextureCacheCreateTextureFromImage(nil, cache, buffer, nil, format,
                                                                   CVPixelBufferGetWidthOfPlane(buffer, index),
                                                                   CVPixelBufferGetHeightOfPlane(buffer, index), index,
                                                                   &ref) == kCVReturnSuccess)
            let held = try #require(ref)
            return (held, try #require(CVMetalTextureGetTexture(held)))
        }
        let (lumaRef, luma) = try plane(0, .r8Unorm)
        let (chromaRef, chroma) = try plane(1, .rg8Unorm)
        defer { _ = (lumaRef, chromaRef) }
        let desc = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .bgra8Unorm, width: width, height: height, mipmapped: false)
        desc.usage = [.shaderWrite]
        desc.storageMode = .shared
        let target = try #require(device.makeTexture(descriptor: desc))
        let grid = TileGrid(width: width, height: height)
        let list = (0..<UInt32(grid.count)).map { $0 }
        let tiles = try #require(device.makeBuffer(bytes: list, length: list.count * 4, options: .storageModeShared))
        let m = MetalCompositeKernel.matrix(bt601: VideoGPUSources.isBT601(buffer))
        var params = MetalCompositeKernel.Params(originX: 0, originY: 0, invWidth: 1 / Float(width), invHeight: 1 / Float(height),
                                                 crR: m.crR, cbG: m.cbG, crG: m.crG, cbB: m.cbB, offset: 0,
                                                 cols: UInt32(grid.cols), canvasWidth: UInt32(width), canvasHeight: UInt32(height))
        let queue = try #require(device.makeCommandQueue())
        let commands = try #require(queue.makeCommandBuffer())
        let encoder = try #require(commands.makeComputeCommandEncoder())
        encoder.setComputePipelineState(pipeline)
        encoder.setTexture(luma, index: 0)
        encoder.setTexture(chroma, index: 1)
        encoder.setTexture(target, index: 2)
        encoder.setBuffer(tiles, offset: 0, index: 0)
        encoder.setBytes(&params, length: MemoryLayout<MetalCompositeKernel.Params>.stride, index: 1)
        encoder.dispatchThreadgroups(MTLSize(width: 4, height: 4, depth: grid.count),
                                     threadsPerThreadgroup: MTLSize(width: 16, height: 16, depth: 1))
        encoder.endEncoding()
        commands.commit()
        commands.waitUntilCompleted()
        try #require(commands.status == .completed)
        var out = [UInt8](repeating: 0, count: width * height * 4)
        target.getBytes(&out, bytesPerRow: width * 4, from: MTLRegionMake2D(0, 0, width, height), mipmapLevel: 0)
        return out
    }

    /// A '420v' frame of glyph-like strokes: luma two levels, 60 and 180 (high contrast, and far
    /// enough inside video range that an overshoot would show), in bars, a grid of 1-texel lines
    /// and blocks; chroma neutral, so every channel is the luma's conversion.
    static func glyphFrame(width: Int, height: Int) -> CVPixelBuffer {
        let buffer = yuvFrame(width: width, height: height, seed: 1, chroma: .smooth)
        CVPixelBufferLockBaseAddress(buffer, [])
        let y = CVPixelBufferGetBaseAddressOfPlane(buffer, 0)!.assumingMemoryBound(to: UInt8.self)
        let ys = CVPixelBufferGetBytesPerRowOfPlane(buffer, 0)
        for r in 0..<height {
            for x in 0..<width {
                let stroke = (x % 11 < 3 && r % 17 < 12) || r % 13 == 4 || x % 29 == 20 || (x / 9 + r / 7) % 6 == 0
                y[r * ys + x] = stroke ? 180 : 60
            }
        }
        let c = CVPixelBufferGetBaseAddressOfPlane(buffer, 1)!.assumingMemoryBound(to: UInt8.self)
        let cs = CVPixelBufferGetBytesPerRowOfPlane(buffer, 1)
        for r in 0..<(height / 2) {
            for x in 0..<width { c[r * cs + x] = 128 }
        }
        CVPixelBufferUnlockBaseAddress(buffer, [])
        return buffer
    }

    /// Full scale: Wave 10C-2's kernel, bit for bit — the product's present of a frame at its
    /// region's size is byte-identical to the frozen kernel's, sharp chroma, both matrices, an odd
    /// canvas; and the scaled kernel never runs for it.
    @Test(.enabled(if: GPUCompositeTests.gpuComposites, "needs a Metal GPU that shares memory (not a VM's)"),
          arguments: [false, true])
    func aFullScaleFrameComposesBitForBitAsWave10C2s(bt601: Bool) throws {
        let (width, height) = (456, 298)
        let frame = Self.yuvFrame(width: width, height: height, seed: bt601 ? 31 : 30, chroma: .sharp, bt601: bt601)
        let product = try Self.compose(frame, width: width, height: height)
        let before = try Self.wave10C2Composite(frame, width: width, height: height)
        #expect(product.stats.scaledTiles == 0, "a full-scale frame takes Wave 10C-2's kernel")
        let differing = zip(product.pixels, before).filter { $0 != $1 }.count
        #expect(differing == 0, "\(differing) bytes differ from Wave 10C-2's composite")
    }

    /// A reduced stream (Wave 10A's 75 / 67 / 50 / 33 %) of glyph strokes: every pixel of the
    /// product's luma upscale lies within the min and max of the 2×2 texels around its sample
    /// point (no overshoot, no halo: flat areas next to an edge stay exactly flat), it matches the
    /// reference, and its edges are steeper than Wave 10C-2's bilinear upscale of the same frame:
    /// a larger largest step between neighbouring pixels, and more gradient energy (the same rise
    /// over fewer pixels).
    @Test(.enabled(if: GPUCompositeTests.gpuComposites, "needs a Metal GPU that shares memory (not a VM's)"),
          arguments: [75, 67, 50, 33])
    func aReducedStreamsLumaStaysInsideItsLocal2x2AndSharpensItsEdges(percent: Int) throws {
        let (width, height) = (456, 298)
        let coded = VTHEVCRegionEncoder.codedSize(width: width, height: height, percent: percent)
        let frame = Self.glyphFrame(width: coded.width, height: coded.height)
        let sharp = try Self.compose(frame, width: width, height: height)
        let soft = try Self.compose(frame, width: width, height: height, luma: .bilinear)
        let tiles = TileGrid(width: width, height: height).count
        #expect(sharp.stats.scaledTiles == tiles && soft.stats.scaledTiles == 0)

        // Within the local 2×2, by each pixel's sample point (both candidate 2×2s where the point
        // sits within float rounding of a texel centre, where GPU and CPU may pick either).
        CVPixelBufferLockBaseAddress(frame, .readOnly)
        defer { CVPixelBufferUnlockBaseAddress(frame, .readOnly) }
        let plane = CVPixelBufferGetBaseAddressOfPlane(frame, 0)!.assumingMemoryBound(to: UInt8.self)
        let stride = CVPixelBufferGetBytesPerRowOfPlane(frame, 0)
        func at(_ x: Int, _ y: Int) -> Int {
            Int(plane[min(max(y, 0), coded.height - 1) * stride + min(max(x, 0), coded.width - 1)])
        }
        func blocks(_ p: Int, _ size: Int, _ texels: Int) -> [Int] {
            let t = (Double(p) + 0.5) / Double(size) * Double(texels) - 0.5
            let b = Int(t.rounded(.down)), f = t - Double(b)
            return [b] + (f < 1e-3 ? [b - 1] : []) + (f > 1 - 1e-3 ? [b + 1] : [])
        }
        func level(_ v: Int) -> Int { Int(((Double(v) - 16) * 255 / 219).rounded()) }
        var outside = 0, flatOff = 0, firstOutside = ""
        for py in 0..<height {
            let ys = blocks(py, height, coded.height)
            for px in 0..<width {
                var lo = 255, hi = 0
                for by in ys {
                    for bx in blocks(px, width, coded.width) {
                        for (dx, dy) in [(0, 0), (1, 0), (0, 1), (1, 1)] {
                            lo = min(lo, at(bx + dx, by + dy))
                            hi = max(hi, at(bx + dx, by + dy))
                        }
                    }
                }
                let o = (py * width + px) * 4
                for k in 0..<3 where Int(sharp.pixels[o + k]) < level(lo) || Int(sharp.pixels[o + k]) > level(hi) {
                    if outside == 0 { firstOutside = "(\(px), \(py)) = \(sharp.pixels[o + k]) outside [\(level(lo)), \(level(hi))]" }
                    outside += 1
                    if lo == hi { flatOff += 1 }
                }
            }
        }
        #expect(outside == 0, "\(outside) values outside their 2×2 (\(flatOff) in flat areas), first \(firstOutside)")

        // The reference's clamped Catmull-Rom.
        let reference = Self.reference(frame, width: width, height: height)
        let worst = zip(sharp.pixels, reference).enumerated().filter { $0.offset % 4 != 3 }.map { abs(Int($0.element.0) - Int($0.element.1)) }.max() ?? 0
        #expect(worst <= Self.tolerance, "off the reference by \(worst)")

        // Steeper than bilinear: neighbouring pixels across and down (green: all three are equal).
        func edges(_ pixels: [UInt8]) -> (step: Int, energy: Double) {
            var step = 0, energy = 0.0
            for py in 0..<height {
                for px in 0..<width {
                    let g = Int(pixels[(py * width + px) * 4 + 1])
                    for (nx, ny) in [(px + 1, py), (px, py + 1)] where nx < width && ny < height {
                        let d = abs(Int(pixels[(ny * width + nx) * 4 + 1]) - g)
                        step = max(step, d)
                        energy += Double(d * d)
                    }
                }
            }
            return (step, energy)
        }
        let (s, b) = (edges(sharp.pixels), edges(soft.pixels))
        print(String(format: "luma upscale at %d %%: largest step %d (bilinear %d), gradient energy ×%.3f of bilinear",
                     percent, s.step, b.step, s.energy / b.energy))
        #expect(s.step > b.step, "largest step \(s.step) against bilinear's \(b.step)")
        #expect(s.energy > b.energy * 1.05, "gradient energy \(s.energy) against bilinear's \(b.energy)")
    }
}

// MARK: - INV-7: a steady-state present allocates nothing of its own

extension GPUCompositeTests {
    /// INV-7 on the GPU composite's present (§8.1): with full-screen native video, a frame a
    /// present, the apply queue's part of a present — drain, union, copies, tile list, encoding,
    /// commit — allocates only what any Metal submission does (the command buffer, its encoder, the
    /// completion handler's block: measured here on a bare pass with the same calls), as a SCROLL's
    /// one allocation is the Data every control frame takes. No per-present textures, buffers or
    /// Swift allocations. Counted on the calling thread (`MallocCounter`), asserted in optimized
    /// builds only (`ScrollAllocationTests.assertsCounts`). Both kernels (Wave 11): a reduced
    /// stream's (half size each way, the scaled kernel) and a full-scale frame's.
    @Test(.enabled(if: GPUCompositeTests.gpuComposites, "needs a Metal GPU that shares memory (not a VM's)"),
          arguments: [true, false], [false, true])
    func INV_7_steadyStatePresentAllocatesOnlyMetalsSubmission(async: Bool, fullScale: Bool) throws {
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
        let coded = fullScale ? (width, height) : (width / 2, height / 2)
        for id: UInt8 in 1...4 {
            frames.buffers[id] = Self.yuvFrame(width: coded.0, height: coded.1, seed: UInt64(id), chroma: .smooth)
        }
        let engine = ViewerEngine(transport: CaptureTransport(), videoDecoderFactory: { SyntheticDecoder(frames: frames) })
        let hello = ControlMessage.hello(ver: WireVersion.current, width: UInt16(width), height: UInt16(height),
                                         tileSize: 64, pixfmt: PixelFormat.bgra8sRGB, caps: 0)
        engine.handleControl(Data(hello.encoded()), nowUS: 0)
        engine.handleVideo(Data(VideoMessage.start(region: 0, generation: 1, x: 0, y: 0, width: UInt16(width),
                                                   height: UInt16(height), codec: VideoCodec.hevc, config: []).encoded()),
                           nowUS: 0)
        let presenter = SurfacePresenter(grid: TileGrid(width: width, height: height))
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
        #expect((presenter.compositeStats.scaledTiles > 0) == !fullScale, "the reduced stream's kernel, or full scale's")
        print("GPU composite present allocations (\(async ? "async" : "sync"), \(fullScale ? "full scale" : "reduced")): "
              + "\(presents), a bare Metal pass: \(boundaries)")
        if ScrollAllocationTests.assertsCounts, let boundary = boundaries.min(), boundary > 0 {
            #expect(presents.min()! <= boundary, "a present allocated \(presents) against Metal's \(boundaries)")
            #expect(presents.max()! <= boundaries.max()!, "a present allocated \(presents) against Metal's \(boundaries)")
        }
    }
}
