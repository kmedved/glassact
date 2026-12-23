import Accelerate
import CoreVideo
import Dispatch
import Foundation
import GlassActSync
import Metal

/// The zero-copy GPU composite (§5 "Zero-copy GPU composite"; darko-display, on Apple silicon):
/// an 8-bit 4:2:0 HEVC region's frames stay as VideoToolbox decoded them — '420v' at the stream's
/// coded size, retained here a region at a time — and at present time one Metal pass samples their
/// planes, converts to BGRA and writes the tiles that show them straight into the presenter's
/// surface. No CPU copy of video, no VideoToolbox conversion or upscale. At full scale both planes
/// are one bilinear sample; a reduced stream (the motion scale's) scales its luma up by a
/// clamped Catmull-Rom (`composite_420v_scaled`), its chroma still one bilinear sample.
/// INV-8 holds as before: the canvas never holds video; which tiles show it is decided per tile by
/// the same `overlayOn && newer(overlaySeq, tileSeq)` at present time.
///
/// ## Deviations
/// - The spec's per-present `showsOverlay` bitmask is a list of the tiles to write, grouped by the
///   frame they sample (one dispatch a frame, z = its tiles): a bitmask over the grid would launch
///   a threadgroup for every tile, and 256 bytes covers 4K's 2,040 tiles but not 5K's 3,600.
/// - No staging buffer for lossless tiles: the presenter copies them from the canvas into the
///   surface itself, as the CPU composite does (the surface is neither shown nor being written by
///   the GPU), so a lossless tile costs one copy, not two; full-screen video costs none.
/// - The kernel is a source string compiled at run time, not a `.metal` file: the package has no
///   Metal resources (the AV1 kernels are read from the source tree or copied into the app by
///   `scripts/build-rust --shaders`), and one small kernel doesn't justify that plumbing.
/// - AV1, '32BGRA', 4:4:4 and anything not tile-aligned keep the CPU composite (BGRA into the
///   overlay); both kinds of tile mix freely in one present.

/// Steps made to fail (tests): each fallback is the product's code, its trigger forced.
struct GPUCompositeFaults: OptionSet, Sendable {
    let rawValue: UInt16
    /// No Metal device.
    static let noDevice = GPUCompositeFaults(rawValue: 1 << 0)
    /// The kernel doesn't compile.
    static let pipeline = GPUCompositeFaults(rawValue: 1 << 1)
    /// `CVMetalTextureCacheCreate` fails.
    static let textureCache = GPUCompositeFaults(rawValue: 1 << 2)
    /// Wrapping a frame's planes fails.
    static let texture = GPUCompositeFaults(rawValue: 1 << 3)
    /// A surface can't be wrapped as a texture.
    static let surfaceTexture = GPUCompositeFaults(rawValue: 1 << 4)
    /// A pass reports an error.
    static let gpu = GPUCompositeFaults(rawValue: 1 << 5)
}

/// How the GPU composite scales a reduced stream's luma up: the clamped Catmull-Rom, or
/// one bilinear sample (the bench's before arm, tests). A frame at its region's size
/// takes the one-sample kernel either way, and chroma is always one bilinear sample.
package enum CompositeLumaUpscale: Sendable {
    case clampedCatmullRom
    case bilinear
}

/// The composite's GPU half, made once a process (device, queue, pipeline: all thread-safe), on a
/// background queue as a session's engine is made (`prepare`): a first compile after an install or
/// an OS update takes ~1.7 s (M5 Max; a few ms once the system has the shader).
final class MetalCompositeKernel: @unchecked Sendable {
    let device: any MTLDevice
    let queue: any MTLCommandQueue
    /// `composite_420v`: a frame at its region's size (and any frame, with `LumaUpscale.bilinear`).
    let pipeline: any MTLComputePipelineState
    /// `composite_420v_scaled`: a reduced stream's frame (coded smaller than its region).
    let scaledPipeline: any MTLComputePipelineState
    /// A threadgroup's threads across and down: a 64×64 tile in 16×16 groups (or 8×8 where either
    /// pipeline allows fewer than 256 threads a group).
    let groupSide: Int

    /// The pipeline for a frame coded `codedWidth`×`codedHeight` shown over a `width`×`height`
    /// region: the scaled kernel only for a reduced stream (smaller either way), so a full-scale
    /// frame's pass does no extra work.
    func pipeline(codedWidth: Int, codedHeight: Int, width: Int, height: Int,
                  luma: CompositeLumaUpscale = .clampedCatmullRom) -> any MTLComputePipelineState {
        luma == .clampedCatmullRom && (codedWidth < width || codedHeight < height) ? scaledPipeline : pipeline
    }

    /// One dispatch's parameters, as `Params` in `source` (scalars only, so both sides lay it out alike).
    struct Params {
        /// The region's top-left in the canvas, and 1 / its size (canvas pixels → the frame's 0…1).
        var originX: Int32, originY: Int32
        var invWidth: Float, invHeight: Float
        /// The matrix's chroma terms (R = Y' + crR·Cr' …).
        var crR: Float, cbG: Float, crG: Float, cbB: Float
        /// This dispatch's first entry in the tile list, the grid's columns, the canvas's size.
        var offset: UInt32, cols: UInt32
        var canvasWidth: UInt32, canvasHeight: UInt32
    }

    static let functionName = "composite_420v"
    static let scaledFunctionName = "composite_420v_scaled"

    /// A thread a pixel of a listed tile: its canvas pixel's centre mapped into the region's frame
    /// (normalized, so the planes' own sizes don't matter: the coded size of a reduced stream, half
    /// that for chroma), both planes sampled bilinearly (smooth chroma; at full scale luma lands on
    /// texel centres, so it reads exact), video range to full, the matrix, clamped, written.
    ///
    /// `composite_420v_scaled`, for a reduced stream only: the same, but luma is a
    /// Catmull-Rom bicubic (B = 0, C = ½) of the 4×4 texels around the sample point, its result
    /// clamped to the min and max of the 2×2 a bilinear sample would read — sharper glyph edges,
    /// and nothing outside what's there locally: no overshoot, no halo. The 4×4 comes from four
    /// `gather`s (each the 2×2 around a texel corner, exactly as stored: no filter weights), edges
    /// clamped as the sampler clamps them.
    static let source = """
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
        static inline float4 catmull_rom(float f) {
            float f2 = f * f, f3 = f2 * f;
            return 0.5 * float4(-f + 2.0 * f2 - f3, 2.0 - 5.0 * f2 + 3.0 * f3,
                                f + 4.0 * f2 - 3.0 * f3, f3 - f2);
        }
        kernel void composite_420v_scaled(texture2d<float, access::sample> luma [[texture(0)]],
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
            // Texel space: texel i covers [i, i + 1); the bilinear 2×2 is b, b + 1 at fraction f.
            float2 size = float2(luma.get_width(), luma.get_height()), inv = 1.0 / size;
            float2 st = uv * size - 0.5, b = floor(st), f = st - b;
            // gather(corner) = the 2×2 sharing that corner: x (i, j+1), y (i+1, j+1), z (i+1, j), w (i, j).
            float4 q00 = luma.gather(s, b * inv);                          // texels b-1, b   × b-1, b
            float4 q10 = luma.gather(s, float2(b.x + 2.0, b.y) * inv);     // b+1, b+2 × b-1, b
            float4 q01 = luma.gather(s, float2(b.x, b.y + 2.0) * inv);     // b-1, b   × b+1, b+2
            float4 q11 = luma.gather(s, (b + 2.0) * inv);                  // b+1, b+2 × b+1, b+2
            float4 wx = catmull_rom(f.x), wy = catmull_rom(f.y);
            float4 rows = float4(dot(wx, float4(q00.w, q00.z, q10.w, q10.z)),
                                 dot(wx, float4(q00.x, q00.y, q10.x, q10.y)),
                                 dot(wx, float4(q01.w, q01.z, q11.w, q11.z)),
                                 dot(wx, float4(q01.x, q01.y, q11.x, q11.y)));
            float lo = min(min(q00.y, q10.x), min(q01.z, q11.w));
            float hi = max(max(q00.y, q10.x), max(q01.z, q11.w));
            float y = (clamp(dot(wy, rows), lo, hi) * 255.0 - 16.0) * (255.0 / 219.0);
            float2 c = (chroma.sample(s, uv).rg * 255.0 - 128.0) * (255.0 / 224.0);
            float3 rgb = float3(y + p.crR * c.y, y + p.cbG * c.x + p.crG * c.y, y + p.cbB * c.x);
            out.write(float4(clamp(rgb * (1.0 / 255.0), 0.0, 1.0), 1.0), px);
        }
        """

    /// Nil: no device, one that shares no memory with the CPU, or the kernel didn't compile.
    init?(faults: GPUCompositeFaults = []) {
        guard !faults.contains(.noDevice), let device = MTLCreateSystemDefaultDevice(), device.hasUnifiedMemory,
              let queue = device.makeCommandQueue() else { return nil }
        let name = faults.contains(.pipeline) ? "missing_" + Self.functionName : Self.functionName
        guard let library = try? device.makeLibrary(source: Self.source, options: nil),
              let function = library.makeFunction(name: name),
              let pipeline = try? device.makeComputePipelineState(function: function),
              let scaledFunction = library.makeFunction(name: Self.scaledFunctionName),
              let scaledPipeline = try? device.makeComputePipelineState(function: scaledFunction) else { return nil }
        self.device = device
        self.queue = queue
        self.pipeline = pipeline
        self.scaledPipeline = scaledPipeline
        groupSide = min(pipeline.maxTotalThreadsPerThreadgroup, scaledPipeline.maxTotalThreadsPerThreadgroup) >= 256 ? 16 : 8
        queue.label = "glassact.composite"
    }

    /// The matrix's terms for a frame: BT.601 when VideoToolbox tagged it so, else BT.709.
    static func matrix(bt601: Bool) -> (crR: Float, cbG: Float, crG: Float, cbB: Float) {
        bt601 ? (1.402, -0.344136, -0.714136, 1.772) : (1.5748, -0.1873, -0.4681, 1.8556)
    }

    // MARK: The process's kernel

    /// Whether this device composites on the GPU: Apple silicon, its default Metal device sharing
    /// memory with the CPU (a VM's may not). Intel's integrated GPUs and the iOS Simulator's Metal
    /// are unmeasured and keep the CPU composite.
    static let hasUnifiedMemoryDevice: Bool = {
        #if arch(arm64) && !targetEnvironment(simulator)
        MTLCreateSystemDefaultDevice()?.hasUnifiedMemory ?? false
        #else
        false
        #endif
    }()

    private static let shared: MetalCompositeKernel? = MetalCompositeKernel()
    private static let loaded = Atomic<Bool>(false)
    private static let prepareCalls = Atomic<Int>(0)

    /// Loads the process's kernel on a background queue, once (later calls do nothing).
    static func prepare() {
        guard prepareCalls.load(ordering: .relaxed) == 0,
              prepareCalls.add(1, ordering: .sequentiallyConsistent).oldValue == 0 else { return }
        DispatchQueue.global(qos: .userInitiated).async { _ = loadNow() }
    }

    /// The process's kernel, loading it here if no one has (tests, the bench).
    static func loadNow() -> MetalCompositeKernel? {
        let kernel = shared
        loaded.store(true, ordering: .sequentiallyConsistent)
        return kernel
    }

    enum Availability {
        case ready(MetalCompositeKernel)
        case pending
        case unavailable
    }

    /// Without waiting: the kernel, not loaded yet, or none on this device.
    static var availability: Availability {
        guard loaded.load(ordering: .sequentiallyConsistent) else { return .pending }
        return shared.map { .ready($0) } ?? .unavailable
    }
}

/// The engine's retained native frames (engine queue), the GPU composite's sources: a small fixed
/// table of entries, each a region's latest '420v' frame (the buffer, its planes as textures from a
/// `CVMetalTextureCache`, made as the frame lands, never at present), the region's rect and the
/// frame's matrix. A tile that shows such a frame names its entry (`ViewerEngine.tileSource`);
/// entry 0 is never used (a tile's 0: the canvas or the CPU overlay). A region's new frame
/// replaces its entry's in place — the tiles it didn't win then show the canvas, by the same
/// stamp gate, so that is the CPU overlay's picture (§5); a new START takes a fresh entry, since
/// the last region's tiles may still show its last frame until their repaint lands.
final class VideoGPUSources {
    /// Entries, 0 unused: four regions and room for their predecessors' lingering last frames.
    static let capacity = 8

    struct Entry {
        var image: CVPixelBuffer?
        var lumaRef: CVMetalTexture?
        var chromaRef: CVMetalTexture?
        var luma: (any MTLTexture)?
        var chroma: (any MTLTexture)?
        /// The region's rect in the canvas.
        var x = 0, y = 0, width = 0, height = 0
        /// The frame's own size (the stream's coded size) and matrix.
        var codedWidth = 0, codedHeight = 0
        var bt601 = false
        /// Holds a frame the composite can sample.
        var hasFrame: Bool { luma != nil && chroma != nil }
    }

    let kernel: MetalCompositeKernel
    let faults: GPUCompositeFaults
    private let cache: CVMetalTextureCache
    private(set) var entries = ContiguousArray<Entry>(repeating: Entry(), count: VideoGPUSources.capacity)
    /// Bit `e`: entry `e` holds a frame the pass can sample (its planes, a rect), kept with
    /// `entries` so a present reads one word, not the entries.
    private(set) var sampleable: UInt32 = 0
    /// Frames between texture-cache flushes (the cache keeps a texture for each of VideoToolbox's
    /// buffers it has seen; a flush lets go of those no longer used).
    static let cacheFlushInterval = 120
    private var framesSinceFlush = 0
    /// Frames refused: planes that didn't wrap.
    private(set) var framesRefused = 0

    init?(kernel: MetalCompositeKernel, faults: GPUCompositeFaults = []) {
        var cache: CVMetalTextureCache?
        guard !faults.contains(.textureCache),
              CVMetalTextureCacheCreate(nil, nil, kernel.device, nil, &cache) == kCVReturnSuccess, let cache else {
            return nil
        }
        self.kernel = kernel
        self.faults = faults
        self.cache = cache
    }

    /// Whether entry `e` holds a frame the pass can sample.
    func isSampleable(_ e: Int) -> Bool { e > 0 && e < entries.count && sampleable & (1 << UInt32(e)) != 0 }

    private func noteSampleable(_ e: Int) {
        let entry = entries[e]
        if entry.hasFrame && entry.width > 0 && entry.height > 0 {
            sampleable |= 1 << UInt32(e)
        } else {
            sampleable &= ~(1 << UInt32(e))
        }
    }

    /// A region's START took entry `e`: its rect, no frame yet.
    func begin(_ e: Int, x: Int, y: Int, width: Int, height: Int) {
        entries[e] = Entry(x: x, y: y, width: width, height: height)
        noteSampleable(e)
    }

    /// Entry `e`'s region decoded `image`: wrap its planes (each its own size, chroma half the
    /// luma's) and keep it, the frame it replaces let go. False (the entry unchanged): not a
    /// two-plane '420v' buffer, or the planes didn't wrap.
    func store(_ image: CVPixelBuffer, in e: Int) -> Bool {
        guard e > 0, e < entries.count,
              CVPixelBufferGetPixelFormatType(image) == kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange,
              CVPixelBufferGetPlaneCount(image) == 2 else {
            framesRefused += 1
            return false
        }
        var lumaRef: CVMetalTexture?
        var chromaRef: CVMetalTexture?
        guard !faults.contains(.texture),
              CVMetalTextureCacheCreateTextureFromImage(nil, cache, image, nil, .r8Unorm,
                                                        CVPixelBufferGetWidthOfPlane(image, 0),
                                                        CVPixelBufferGetHeightOfPlane(image, 0), 0,
                                                        &lumaRef) == kCVReturnSuccess,
              CVMetalTextureCacheCreateTextureFromImage(nil, cache, image, nil, .rg8Unorm,
                                                        CVPixelBufferGetWidthOfPlane(image, 1),
                                                        CVPixelBufferGetHeightOfPlane(image, 1), 1,
                                                        &chromaRef) == kCVReturnSuccess,
              let lumaRef, let chromaRef,
              let luma = CVMetalTextureGetTexture(lumaRef), let chroma = CVMetalTextureGetTexture(chromaRef) else {
            framesRefused += 1
            return false
        }
        entries[e].image = image
        entries[e].lumaRef = lumaRef
        entries[e].chromaRef = chromaRef
        entries[e].luma = luma
        entries[e].chroma = chroma
        entries[e].codedWidth = CVPixelBufferGetWidth(image)
        entries[e].codedHeight = CVPixelBufferGetHeight(image)
        entries[e].bt601 = Self.isBT601(image)
        noteSampleable(e)
        framesSinceFlush += 1
        if framesSinceFlush >= Self.cacheFlushInterval {
            framesSinceFlush = 0
            CVMetalTextureCacheFlush(cache, 0)
        }
        return true
    }

    /// Lets entry `e`'s frame go (nothing shows it).
    func release(_ e: Int) {
        entries[e] = Entry()
        noteSampleable(e)
    }

    func releaseAll() {
        for e in 0..<entries.count { entries[e] = Entry() }
        sampleable = 0
    }

    /// The entries' textures go while `cache` is still alive: stored properties are destroyed in
    /// declaration order after `deinit`, `cache` before `entries`.
    deinit {
        releaseAll()
    }

    /// Entry `e`'s frame as BGRA at its region's size, on the CPU (vImage: the '420v' converted at
    /// its coded size, chroma repeated over its 2×2, then scaled to the region), for each tile `wants` names copied into `overlay` (canvas-sized, the grid's
    /// layout). For the rare times the CPU overlay must hold what the GPU composite showed: an
    /// in-session resize's seed, and the fallback to the CPU composite. Allocates; false when the
    /// entry has no frame or vImage refused it (the tiles keep what the overlay held).
    func materialize(_ e: Int, into overlay: UnsafeMutableRawBufferPointer, grid: TileGrid,
                     wants: (Int) -> Bool) -> Bool {
        let entry = entries[e]
        guard let image = entry.image, entry.width > 0, entry.height > 0,
              var bgra = Self.convertWithVImage(image, bt601: entry.bt601) else { return false }
        defer { bgra.deallocate() }
        let (w, h) = (entry.width, entry.height)
        if entry.codedWidth != w || entry.codedHeight != h {
            let scaled = UnsafeMutableRawBufferPointer.allocate(byteCount: w * h * 4, alignment: 64)
            var src = vImage_Buffer(data: bgra.baseAddress!, height: vImagePixelCount(entry.codedHeight),
                                    width: vImagePixelCount(entry.codedWidth), rowBytes: entry.codedWidth * 4)
            var out = vImage_Buffer(data: scaled.baseAddress!, height: vImagePixelCount(h),
                                    width: vImagePixelCount(w), rowBytes: w * 4)
            let status = vImageScale_ARGB8888(&src, &out, nil, vImage_Flags(kvImageNoFlags))
            bgra.deallocate()
            bgra = scaled
            guard status == kvImageNoError else { return false }
        }
        for t in 0..<grid.count where wants(t) {
            let (tx, ty, tw, th) = grid.rect(of: t)
            let x0 = max(tx, entry.x), y0 = max(ty, entry.y)
            let x1 = min(tx + tw, entry.x + w), y1 = min(ty + th, entry.y + h)
            guard x1 > x0, y1 > y0 else { continue }
            for row in y0..<y1 {
                overlay.baseAddress!.advanced(by: (row * grid.width + x0) * 4)
                    .copyMemory(from: bgra.baseAddress!.advanced(by: ((row - entry.y) * w + x0 - entry.x) * 4),
                                byteCount: (x1 - x0) * 4)
            }
        }
        return true
    }

    /// The matrix VideoToolbox tagged the buffer with: BT.601 when it says so, else BT.709 (what it
    /// assumes for untagged streams). Compared as CF values, not bridged to `String` (allocates).
    static func isBT601(_ image: CVPixelBuffer) -> Bool {
        guard let matrix = CVBufferCopyAttachment(image, kCVImageBufferYCbCrMatrixKey, nil) else { return false }
        return CFEqual(matrix, kCVImageBufferYCbCrMatrix_ITU_R_601_4)
    }

    /// A '420v' buffer (unlocked) as packed BGRA at its own size, the caller's to deallocate; nil
    /// when vImage refused it.
    static func convertWithVImage(_ image: CVPixelBuffer, bt601: Bool) -> UnsafeMutableRawBufferPointer? {
        // (vImage's `kvImage_YpCbCrToARGBMatrix_ITU_R_709_2` / `_601_4`, spelled out: Swift 6 won't
        // read those globals)
        var matrix = bt601
            ? vImage_YpCbCrToARGBMatrix(Yp: 1, Cr_R: 1.402, Cr_G: -0.714136, Cb_G: -0.344136, Cb_B: 1.772)
            : vImage_YpCbCrToARGBMatrix(Yp: 1, Cr_R: 1.5748, Cr_G: -0.4681, Cb_G: -0.1873, Cb_B: 1.8556)
        var range = vImage_YpCbCrPixelRange(Yp_bias: 16, CbCr_bias: 128, YpRangeMax: 235, CbCrRangeMax: 240,
                                            YpMax: 235, YpMin: 16, CbCrMax: 240, CbCrMin: 16)
        var conversion = vImage_YpCbCrToARGB()
        guard vImageConvert_YpCbCrToARGB_GenerateConversion(&matrix, &range, &conversion, kvImage420Yp8_CbCr8,
                                                            kvImageARGB8888, vImage_Flags(kvImageNoFlags)) == kvImageNoError,
              CVPixelBufferLockBaseAddress(image, .readOnly) == kCVReturnSuccess else { return nil }
        defer { CVPixelBufferUnlockBaseAddress(image, .readOnly) }
        let (width, height) = (CVPixelBufferGetWidth(image), CVPixelBufferGetHeight(image))
        guard let yBase = CVPixelBufferGetBaseAddressOfPlane(image, 0),
              let cBase = CVPixelBufferGetBaseAddressOfPlane(image, 1) else { return nil }
        var yp = vImage_Buffer(data: yBase, height: vImagePixelCount(height), width: vImagePixelCount(width),
                               rowBytes: CVPixelBufferGetBytesPerRowOfPlane(image, 0))
        var cbcr = vImage_Buffer(data: cBase, height: vImagePixelCount(height / 2), width: vImagePixelCount(width / 2),
                                 rowBytes: CVPixelBufferGetBytesPerRowOfPlane(image, 1))
        let bgra = UnsafeMutableRawBufferPointer.allocate(byteCount: width * height * 4, alignment: 64)
        var out = vImage_Buffer(data: bgra.baseAddress, height: vImagePixelCount(height),
                                width: vImagePixelCount(width), rowBytes: width * 4)
        let permute: [UInt8] = [3, 2, 1, 0] // ARGB → BGRA
        guard vImageConvert_420Yp8_CbCr8ToARGB8888(&yp, &cbcr, &out, &conversion, permute, 255,
                                                   vImage_Flags(kvImageNoFlags)) == kvImageNoError else {
            bgra.deallocate()
            return nil
        }
        return bgra
    }
}
