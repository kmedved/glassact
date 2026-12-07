import Accelerate
public import CoreVideo
import Dispatch
import Foundation
import GlassActSync
import Metal

/// Native 4:2:0 decode's conversion to BGRA (§5 "Native 4:2:0 decode"; Wave 8.2, GPU in Wave 9.2):
/// `VTRegionDecoder` has VideoToolbox decode to its own '420v' and converts that to the packed
/// BGRA the engine blits, on the GPU where it can (`MetalYUVKernel`), else with vImage on the CPU,
/// else not at all: the decoder then asks VideoToolbox for '32BGRA' again.
///
/// ## Deviations
/// The kernel is a source string compiled at run time (`MetalYUVKernel.source`), not a `.metal`
/// file: the package has no Metal resources (the AV1 kernels are read from the source tree or
/// copied into the app by `scripts/build-rust --shaders`), and one small kernel doesn't justify
/// that plumbing in the Mac and iPad Viewers. The output is a no-copy `MTLBuffer` over the
/// decoder's page-aligned scratch rather than a BGRA `CVPixelBuffer` from a pool: the engine wants
/// bytes and a stride, so a texture and a lock on the output would buy nothing (BENCHMARKS
/// "Native 4:2:0 on the GPU").

/// Which conversion gave a VideoToolbox frame its BGRA.
public enum VideoConversionPath: Int, Sendable, CaseIterable {
    /// VideoToolbox's own '32BGRA' (no native 4:2:0).
    case bgra
    /// '420v' converted on the GPU.
    case metal
    /// '420v' converted by vImage.
    case vImage
    /// '420v' not converted at all: handed to the GPU composite as decoded (darko-display Wave 10C-2).
    case native

    /// The session log's word for it.
    public var name: String {
        switch self {
        case .bgra: "bgra"
        case .metal: "metal"
        case .vImage: "vimage"
        case .native: "native"
        }
    }
}

/// How `VTRegionDecoder` converts native 4:2:0.
public enum NativeYUVConversion: Sendable {
    /// On the GPU where it runs (a Metal device with unified memory), else vImage. The product.
    case automatic
    /// vImage alone (the bench and tests: Wave 8.2's CPU conversion).
    case vImage
}

/// Steps made to fail (tests): each fallback is the product's code, with its trigger forced here.
struct NativeYUVFaults: OptionSet {
    let rawValue: UInt16
    /// No Metal device.
    static let noDevice = NativeYUVFaults(rawValue: 1 << 0)
    /// The kernel doesn't compile (its pipeline isn't made).
    static let pipeline = NativeYUVFaults(rawValue: 1 << 1)
    /// The process's kernel is still loading: frames convert with vImage meanwhile.
    static let kernelPending = NativeYUVFaults(rawValue: 1 << 2)
    /// `CVMetalTextureCacheCreate` fails.
    static let textureCache = NativeYUVFaults(rawValue: 1 << 3)
    /// Wrapping a frame's planes as textures fails.
    static let texture = NativeYUVFaults(rawValue: 1 << 4)
    /// The GPU reports an error for a frame.
    static let gpu = NativeYUVFaults(rawValue: 1 << 5)
    /// vImage's conversions aren't made.
    static let vImageSetup = NativeYUVFaults(rawValue: 1 << 6)
    /// vImage refuses a frame.
    static let vImage = NativeYUVFaults(rawValue: 1 << 7)
    /// VideoToolbox refuses the native '420v' + Metal-compatible decompression session attributes.
    static let sessionAttributes = NativeYUVFaults(rawValue: 1 << 8)
}

/// The '420v' → BGRA arithmetic both conversions implement: video range (Y 16–235, CbCr 16–240,
/// inputs not clamped, the result clamped to 0–255), BT.709 or BT.601, each chroma sample repeated
/// over its 2×2 pixels. vImage's (`vImageConvert_420Yp8_CbCr8ToARGB8888`) works in a fixed point
/// of its own; this one is Q11 with round-to-nearest coefficients, which lands within 1 of vImage
/// on every (Y, Cb, Cr) and equal to it on 97.5 % of them (BENCHMARKS "Native 4:2:0 on the GPU").
/// The GPU kernel takes these coefficients; tests hold it to `referencePixel` exactly.
struct YUVToBGRACoefficients: Equatable {
    static let shift = 11
    var y: Int32
    var crR: Int32
    var cbG: Int32
    var crG: Int32
    var cbB: Int32

    static let bt709 = YUVToBGRACoefficients(crR: 1.5748, cbG: -0.1873, crG: -0.4681, cbB: 1.8556)
    static let bt601 = YUVToBGRACoefficients(crR: 1.402, cbG: -0.344136, crG: -0.714136, cbB: 1.772)

    /// The matrix's chroma terms (Kr' etc.: R = Y + crR·Cr …), scaled from video range.
    init(crR: Double, cbG: Double, crG: Double, cbB: Double) {
        let one = Double(1 << Self.shift)
        let chroma = 255.0 / 224.0 * one
        func q(_ x: Double) -> Int32 { Int32(x.rounded()) }
        y = q(255.0 / 219.0 * one)
        self.crR = q(crR * chroma)
        self.cbG = q(cbG * chroma)
        self.crG = q(crG * chroma)
        self.cbB = q(cbB * chroma)
    }

    /// One pixel, B G R A (the kernel's arithmetic, for tests).
    func referencePixel(y luma: UInt8, cb: UInt8, cr: UInt8) -> (b: UInt8, g: UInt8, r: UInt8, a: UInt8) {
        let ly = y * (Int32(luma) - 16), cbv = Int32(cb) - 128, crv = Int32(cr) - 128
        let half: Int32 = 1 << (Self.shift - 1)
        func px(_ v: Int32) -> UInt8 { UInt8(min(255, max(0, v + half) >> Int32(Self.shift))) }
        return (px(ly + cbB * cbv), px(ly + cbG * cbv + crG * crv), px(ly + crR * crv), 255)
    }
}

/// The GPU half, made once a process (device, queue, pipeline: all thread-safe): loaded off the
/// engine's queue (`prepare`), since a first compile after an install or an OS update takes
/// ~1.7 s and the device ~0.1 s (M5 Max; ~5 ms and ~70 ms once the system has the shader).
final class MetalYUVKernel: @unchecked Sendable {
    let device: any MTLDevice
    let queue: any MTLCommandQueue
    let pipeline: any MTLComputePipelineState

    /// The kernel's parameters, as `Params` in `source`.
    struct Params {
        var y: Int32, crR: Int32, cbG: Int32, crG: Int32, cbB: Int32
        var width: UInt32, height: UInt32, stride: UInt32
    }

    static let functionName = "yuv420v_to_bgra"

    /// One thread a chroma sample, so a 2×2 of pixels (the sizes are even): its Cb, Cr and four Ys
    /// read as integers (rg8Uint, r8Uint), two packed BGRA pixels written at a time to rows
    /// `stride` pixels apart. (A thread a pixel computes the same bytes; at a 60 fps cadence, the
    /// GPU clocked down between frames, it waited 1.20 ms for a 5K frame against 0.90: BENCHMARKS
    /// "Native 4:2:0 on the GPU".)
    static let source = """
        #include <metal_stdlib>
        using namespace metal;
        struct Params { int y; int crR; int cbG; int crG; int cbB; uint width; uint height; uint stride; };
        static inline uint px(int v) { return uint(min(max(v + 1024, 0) >> 11, 255)); }
        static inline uint bgra(int y, int cb, int cr, constant Params &p) {
            return px(y + p.cbB * cb) | (px(y + p.cbG * cb + p.crG * cr) << 8) | (px(y + p.crR * cr) << 16) | 0xFF000000u;
        }
        kernel void yuv420v_to_bgra(texture2d<uint, access::read> luma [[texture(0)]],
                                    texture2d<uint, access::read> chroma [[texture(1)]],
                                    device uint2 *out [[buffer(0)]],
                                    constant Params &p [[buffer(1)]],
                                    uint2 gid [[thread_position_in_grid]]) {
            if (gid.x * 2 >= p.width || gid.y * 2 >= p.height) return;
            uint2 c = chroma.read(gid).rg;
            int cb = int(c.x) - 128, cr = int(c.y) - 128;
            uint2 o = gid * 2;
            for (uint r = 0; r < 2; r++) {
                int y0 = p.y * (int(luma.read(uint2(o.x, o.y + r)).r) - 16);
                int y1 = p.y * (int(luma.read(uint2(o.x + 1, o.y + r)).r) - 16);
                out[((o.y + r) * p.stride + o.x) / 2] = uint2(bgra(y0, cb, cr, p), bgra(y1, cb, cr, p));
            }
        }
        """

    /// Nil: no device, one that shares no memory with the CPU (a discrete GPU, where the GPU would
    /// read and write the frame over PCIe), or the kernel didn't compile.
    init?(faults: NativeYUVFaults = []) {
        guard !faults.contains(.noDevice), let device = MTLCreateSystemDefaultDevice(), device.hasUnifiedMemory,
              let queue = device.makeCommandQueue() else { return nil }
        // Integer arithmetic only: no math mode changes a byte.
        guard let library = try? device.makeLibrary(source: Self.source, options: nil),
              let function = library.makeFunction(name: faults.contains(.pipeline) ? "missing_" + Self.functionName : Self.functionName),
              let pipeline = try? device.makeComputePipelineState(function: function) else { return nil }
        self.device = device
        self.queue = queue
        self.pipeline = pipeline
        queue.label = "glassact.yuv420v"
    }

    // MARK: The process's kernel

    /// Synchronous cheap device check (no shader compile): whether the default Metal device shares
    /// memory with the CPU. Cached once per process so `VTRegionDecoder.start` never blocks on
    /// compilation or re-queries Metal.
    static let hasUnifiedMemoryDevice: Bool = MTLCreateSystemDefaultDevice()?.hasUnifiedMemory ?? false

    /// Whether an `.automatic` decoder should attempt native `'420v'` + GPU conversion at `start`:
    /// requires a unified-memory Metal device and a kernel that has not already resolved unavailable.
    static func canStartAutomatic(faults: NativeYUVFaults = []) -> Bool {
        guard !faults.contains(.noDevice), hasUnifiedMemoryDevice else { return false }
        if case .unavailable = availability { return false }
        return true
    }

    /// Made by the first `prepare` (or `loadNow`), once.
    private static let shared: MetalYUVKernel? = MetalYUVKernel()
    private static let loaded = Atomic<Bool>(false)
    private static let prepareCalls = Atomic<Int>(0)

    /// Loads the process's kernel on a background queue, once (later calls do nothing).
    static func prepare() {
        guard prepareCalls.load(ordering: .relaxed) == 0,
              prepareCalls.add(1, ordering: .sequentiallyConsistent).oldValue == 0 else { return }
        DispatchQueue.global(qos: .userInitiated).async { _ = loadNow() }
    }

    /// The process's kernel, loading it here if no one has (tests, the bench).
    static func loadNow() -> MetalYUVKernel? {
        let kernel = shared
        loaded.store(true, ordering: .sequentiallyConsistent)
        return kernel
    }

    enum Availability {
        case ready(MetalYUVKernel)
        case pending
        case unavailable
    }

    /// Without waiting: the kernel, not loaded yet, or none on this device.
    static var availability: Availability {
        guard loaded.load(ordering: .sequentiallyConsistent) else { return .pending }
        return shared.map(Availability.ready) ?? .unavailable
    }
}

/// One decoder's conversion, confined to it (so to the engine's queue): the BGRA scratch the engine
/// blits from, vImage's two conversions, and the GPU's per-decoder half (a texture cache, and the
/// scratch as a no-copy buffer), made once the process's kernel is ready. Each frame goes to the
/// GPU when it can, else to vImage; `convert` says which, or nil when neither could. Public for
/// the bench (`glassact-bench yuvconvert`); the Viewer reaches it through `VTRegionDecoder`.
public final class NativeYUVConverter {
    public let width: Int
    public let height: Int
    let faults: NativeYUVFaults
    /// The conversion's output, packed BGRA at the region's size: what `onPixels` gets.
    public let output: UnsafeRawBufferPointer
    /// Page-aligned and whole pages, so the GPU writes it in place (`MTLBuffer(bytesNoCopy:)`).
    private let allocation: UnsafeMutableRawBufferPointer
    private var conversion709 = vImage_YpCbCrToARGB()
    private var conversion601 = vImage_YpCbCrToARGB()

    private struct GPUState {
        let kernel: MetalYUVKernel
        let cache: CVMetalTextureCache
        /// `allocation`, for the kernel to write.
        let buffer: any MTLBuffer
    }

    private enum GPU {
        /// Wanted, the process's kernel not loaded yet: vImage until it is.
        case pending
        case ready(GPUState)
        /// Not wanted, not available here, or given up on.
        case off
    }

    private let automatic: Bool
    private var gpu: GPU
    /// GPU failures in a row; at `gpuFailureLimit` the GPU is given up on for this decoder.
    private var gpuFailures = 0
    /// Test hook: overrides `MetalYUVKernel.availability` when non-nil so tests can drive
    /// `.pending → .unavailable` transitions after a decoder starts.
    var kernelAvailabilityOverride: MetalYUVKernel.Availability?
    /// True once an `.automatic` converter permanently lost its GPU path (kernel resolved
    /// `.unavailable`, GPU setup failed, or `gpuFailureLimit` frame failures tripped `.off`).
    /// Always false for explicit `.vImage` converters and while `.pending`.
    var gpuPermanentlyUnavailable: Bool {
        guard automatic else { return false }
        if case .off = gpu { return true }
        return false
    }
    static let gpuFailureLimit = 3
    /// Frames between texture-cache flushes (the cache keeps a texture for each of VideoToolbox's
    /// buffers it has seen; a flush lets go of those no longer used).
    static let cacheFlushInterval = 120
    private var framesSinceFlush = 0

    /// The last GPU conversion's wait (commit to completion), µs; 0 when the last frame wasn't
    /// converted on the GPU.
    public private(set) var lastGPUWaitUS: UInt64 = 0
    /// The GPU's own time on that frame (its start to its end), µs: the rest of the wait is
    /// getting it there and back (the bench).
    public private(set) var lastGPUTimeUS: UInt64 = 0
    /// The CPU's part before the commit (textures, encoding), µs (the bench).
    public private(set) var lastGPUPrepUS: UInt64 = 0

    /// Nil when vImage's conversions can't be made (then nothing converts: the decoder asks
    /// VideoToolbox for BGRA) or the size isn't even.
    public convenience init?(width: Int, height: Int, conversion: NativeYUVConversion) {
        self.init(width: width, height: height, conversion: conversion, faults: [])
    }

    /// Loads the process's GPU kernel now, waiting for it (the bench): whether the GPU converts here.
    public static func loadKernel() -> Bool {
        MetalYUVKernel.loadNow() != nil
    }

    init?(width: Int, height: Int, conversion: NativeYUVConversion, faults: NativeYUVFaults) {
        guard width > 0, height > 0, width % 2 == 0, height % 2 == 0, !faults.contains(.vImageSetup) else { return nil }
        var range = vImage_YpCbCrPixelRange(Yp_bias: 16, CbCr_bias: 128, YpRangeMax: 235, CbCrRangeMax: 240,
                                            YpMax: 235, YpMin: 16, CbCrMax: 240, CbCrMin: 16)
        // (vImage's `kvImage_YpCbCrToARGBMatrix_ITU_R_709_2` / `_601_4`, spelled out: Swift 6 won't
        // read those globals)
        var bt709 = vImage_YpCbCrToARGBMatrix(Yp: 1, Cr_R: 1.5748, Cr_G: -0.4681, Cb_G: -0.1873, Cb_B: 1.8556)
        var bt601 = vImage_YpCbCrToARGBMatrix(Yp: 1, Cr_R: 1.402, Cr_G: -0.714136, Cb_G: -0.344136, Cb_B: 1.772)
        guard vImageConvert_YpCbCrToARGB_GenerateConversion(&bt709, &range, &conversion709, kvImage420Yp8_CbCr8,
                                                            kvImageARGB8888, vImage_Flags(kvImageNoFlags)) == kvImageNoError,
              vImageConvert_YpCbCrToARGB_GenerateConversion(&bt601, &range, &conversion601, kvImage420Yp8_CbCr8,
                                                            kvImageARGB8888, vImage_Flags(kvImageNoFlags)) == kvImageNoError
        else { return nil }
        self.width = width
        self.height = height
        self.faults = faults
        automatic = conversion == .automatic
        let page = Int(getpagesize())
        let bytes = width * height * 4
        allocation = UnsafeMutableRawBufferPointer.allocate(byteCount: (bytes + page - 1) / page * page, alignment: page)
        output = UnsafeRawBufferPointer(rebasing: allocation[0..<bytes])
        gpu = automatic ? .pending : .off
        if automatic, !faults.contains(.kernelPending) { MetalYUVKernel.prepare() }
        _ = gpuState() // the GPU half now, if the kernel is already loaded
    }

    deinit {
        gpu = .off // the buffer over `allocation` goes first (no GPU work is ever left running)
        allocation.deallocate()
    }

    /// Which conversion runs next (tests, the bench): the GPU's while it's ready.
    public var nextPath: VideoConversionPath {
        if case .ready = gpu { return .metal }
        return .vImage
    }

    /// A '420v' buffer (unlocked) → BGRA in `output`: on the GPU where it's set up, else (or when
    /// the GPU fails) with vImage. The path that wrote `output`, or nil: neither could.
    public func convert(_ image: CVPixelBuffer) -> VideoConversionPath? {
        lastGPUWaitUS = 0
        lastGPUTimeUS = 0
        lastGPUPrepUS = 0
        guard CVPixelBufferGetPixelFormatType(image) == kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange,
              CVPixelBufferGetWidth(image) == width, CVPixelBufferGetHeight(image) == height,
              CVPixelBufferGetPlaneCount(image) == 2 else { return nil }
        let bt601 = Self.isBT601(image)
        if let state = gpuState() {
            if convertOnGPU(image, state, bt601 ? .bt601 : .bt709) {
                gpuFailures = 0
                return .metal
            }
            gpuFailures += 1
            if gpuFailures >= Self.gpuFailureLimit { gpu = .off }
        }
        return convertWithVImage(image, bt601: bt601) ? .vImage : nil
    }

    /// The matrix VideoToolbox tagged the buffer with: BT.601 when it says so, else BT.709 (what it
    /// assumes for untagged streams). Compared as CF values, not bridged to `String` (allocates).
    static func isBT601(_ image: CVPixelBuffer) -> Bool {
        guard let matrix = CVBufferCopyAttachment(image, kCVImageBufferYCbCrMatrixKey, nil) else { return false }
        return CFEqual(matrix, kCVImageBufferYCbCrMatrix_ITU_R_601_4)
    }

    /// The GPU half, made the first time the process's kernel is ready (`.off` if it can't be).
    private func gpuState() -> GPUState? {
        switch gpu {
        case let .ready(state): return state
        case .off: return nil
        case .pending: break
        }
        let kernel: MetalYUVKernel
        if let override = kernelAvailabilityOverride {
            switch override {
            case .pending: return nil
            case .unavailable: gpu = .off; return nil
            case let .ready(k): kernel = k
            }
        } else if faults.contains(.noDevice) || faults.contains(.pipeline) {
            // The process's kernel is made once; a test's broken one is its own.
            guard let broken = MetalYUVKernel(faults: faults) else { gpu = .off; return nil }
            kernel = broken
        } else if faults.contains(.kernelPending) {
            return nil
        } else {
            switch MetalYUVKernel.availability {
            case .pending: return nil
            case .unavailable: gpu = .off; return nil
            case let .ready(k): kernel = k
            }
        }
        var cache: CVMetalTextureCache?
        guard !faults.contains(.textureCache),
              CVMetalTextureCacheCreate(nil, nil, kernel.device, nil, &cache) == kCVReturnSuccess, let cache,
              let buffer = kernel.device.makeBuffer(bytesNoCopy: allocation.baseAddress!, length: allocation.count,
                                                    options: .storageModeShared, deallocator: nil)
        else {
            gpu = .off
            return nil
        }
        let state = GPUState(kernel: kernel, cache: cache, buffer: buffer)
        gpu = .ready(state)
        return state
    }

    /// One frame on the GPU, waited for: the engine is synchronous (`decode` returns after
    /// `onPixels`). Its Metal objects (two textures over VideoToolbox's planes, a command buffer,
    /// an encoder) are made a frame, in an autorelease pool so they go with the frame.
    private func convertOnGPU(_ image: CVPixelBuffer, _ state: GPUState, _ k: YUVToBGRACoefficients) -> Bool {
        autoreleasepool {
            let prep = DispatchTime.now().uptimeNanoseconds
            var lumaRef: CVMetalTexture?
            var chromaRef: CVMetalTexture?
            guard !faults.contains(.texture),
                  CVMetalTextureCacheCreateTextureFromImage(nil, state.cache, image, nil, .r8Uint, width, height, 0,
                                                            &lumaRef) == kCVReturnSuccess,
                  CVMetalTextureCacheCreateTextureFromImage(nil, state.cache, image, nil, .rg8Uint, width / 2, height / 2, 1,
                                                            &chromaRef) == kCVReturnSuccess,
                  let lumaRef, let chromaRef,
                  let luma = CVMetalTextureGetTexture(lumaRef), let chroma = CVMetalTextureGetTexture(chromaRef),
                  let commands = state.kernel.queue.makeCommandBuffer(),
                  let encoder = commands.makeComputeCommandEncoder() else { return false }
            var params = MetalYUVKernel.Params(y: k.y, crR: k.crR, cbG: k.cbG, crG: k.crG, cbB: k.cbB,
                                               width: UInt32(width), height: UInt32(height), stride: UInt32(width))
            let pipeline = state.kernel.pipeline
            encoder.setComputePipelineState(pipeline)
            encoder.setTexture(luma, index: 0)
            encoder.setTexture(chroma, index: 1)
            encoder.setBuffer(state.buffer, offset: 0, index: 0)
            encoder.setBytes(&params, length: MemoryLayout<MetalYUVKernel.Params>.stride, index: 1)
            // A thread a 2×2 (a chroma sample), in groups of 32 × 8 or what the pipeline allows.
            let across = pipeline.threadExecutionWidth
            let down = max(1, min(8, pipeline.maxTotalThreadsPerThreadgroup / across))
            let (gridW, gridH) = (width / 2, height / 2)
            encoder.dispatchThreadgroups(MTLSize(width: (gridW + across - 1) / across, height: (gridH + down - 1) / down, depth: 1),
                                         threadsPerThreadgroup: MTLSize(width: across, height: down, depth: 1))
            encoder.endEncoding()
            let start = DispatchTime.now().uptimeNanoseconds
            // Core Video requires CVMetalTexture wrappers to remain alive until the GPU finishes
            // reading the underlying IOSurface planes (CVMetalTextureCache.h).
            withExtendedLifetime((lumaRef, chromaRef)) {
                commands.commit()
                commands.waitUntilCompleted()
            }
            lastGPUWaitUS = (DispatchTime.now().uptimeNanoseconds - start) / 1000
            lastGPUPrepUS = (start - prep) / 1000
            lastGPUTimeUS = UInt64(max(0, commands.gpuEndTime - commands.gpuStartTime) * 1_000_000)
            framesSinceFlush += 1
            if framesSinceFlush >= Self.cacheFlushInterval {
                framesSinceFlush = 0
                CVMetalTextureCacheFlush(state.cache, 0)
            }
            return commands.status == .completed && !faults.contains(.gpu)
        }
    }

    /// One frame with vImage (Wave 8.2's conversion), on the CPU.
    private func convertWithVImage(_ image: CVPixelBuffer, bt601: Bool) -> Bool {
        guard !faults.contains(.vImage),
              CVPixelBufferLockBaseAddress(image, .readOnly) == kCVReturnSuccess else { return false }
        defer { CVPixelBufferUnlockBaseAddress(image, .readOnly) }
        guard let yBase = CVPixelBufferGetBaseAddressOfPlane(image, 0),
              let cBase = CVPixelBufferGetBaseAddressOfPlane(image, 1) else { return false }
        var yp = vImage_Buffer(data: yBase, height: vImagePixelCount(height), width: vImagePixelCount(width),
                               rowBytes: CVPixelBufferGetBytesPerRowOfPlane(image, 0))
        var cbcr = vImage_Buffer(data: cBase, height: vImagePixelCount(height / 2), width: vImagePixelCount(width / 2),
                                 rowBytes: CVPixelBufferGetBytesPerRowOfPlane(image, 1))
        var out = vImage_Buffer(data: allocation.baseAddress, height: vImagePixelCount(height),
                                width: vImagePixelCount(width), rowBytes: width * 4)
        var permute: (UInt8, UInt8, UInt8, UInt8) = (3, 2, 1, 0) // ARGB → BGRA
        let status = withUnsafeMutableBytes(of: &permute) { map in
            bt601
                ? vImageConvert_420Yp8_CbCr8ToARGB8888(&yp, &cbcr, &out, &conversion601,
                                                       map.baseAddress!.assumingMemoryBound(to: UInt8.self), 255,
                                                       vImage_Flags(kvImageNoFlags))
                : vImageConvert_420Yp8_CbCr8ToARGB8888(&yp, &cbcr, &out, &conversion709,
                                                       map.baseAddress!.assumingMemoryBound(to: UInt8.self), 255,
                                                       vImage_Flags(kvImageNoFlags))
        }
        return status == kvImageNoError
    }
}

/// Which conversion the Viewer's VideoToolbox frames took since the last stats line, and how long
/// the GPU's took (§5 "Native 4:2:0 decode"): `VTRegionDecoder` records each frame on the engine's
/// queue, and the session log's stats line drains `shared` every 5 s (`fields`). Process-wide, as
/// the session log is; a test gives its decoders one of their own.
public final class VideoConversionTelemetry: @unchecked Sendable {
    /// The one the decoders record to and the stats line drains.
    public static let shared = VideoConversionTelemetry()

    init() {}

    /// GPU waits kept an interval (60 fps × 5 s × 4 regions fits); counts go on past it.
    static let waitCapacity = 2048

    public struct Snapshot: Sendable, Equatable {
        public var bgra = 0
        public var metal = 0
        public var vImage = 0
        /// Frames handed to the GPU composite unconverted (Wave 10C-2).
        public var native = 0
        /// The GPU conversions' waits (commit to completion), µs.
        public var gpuWaitsUS: [UInt64] = []

        public init(bgra: Int = 0, metal: Int = 0, vImage: Int = 0, native: Int = 0, gpuWaitsUS: [UInt64] = []) {
            self.bgra = bgra
            self.metal = metal
            self.vImage = vImage
            self.native = native
            self.gpuWaitsUS = gpuWaitsUS
        }

        /// `yuv_path`: the one path frames took, `mixed`, or `none`.
        public var path: String {
            let taken = [(bgra, VideoConversionPath.bgra), (metal, .metal), (vImage, .vImage), (native, .native)]
                .filter { $0.0 > 0 }
            return taken.count == 1 ? taken[0].1.name : taken.isEmpty ? "none" : "mixed"
        }

        /// `yuv_path=… yuv_metal=… yuv_vimage=… yuv_bgra=… [yuv_native=…] yuv_gpu_wait_n=… _p50_ms …`
        /// for the stats line (`yuv_native` only once a frame took the GPU composite).
        public var fields: String {
            "yuv_path=\(path) yuv_metal=\(metal) yuv_vimage=\(vImage) yuv_bgra=\(bgra) "
                + (native > 0 ? "yuv_native=\(native) " : "")
                + (LatencySummary(gpuWaitsUS)?.fields("yuv_gpu_wait") ?? "yuv_gpu_wait_n=0")
        }
    }

    private struct State {
        var bgra = 0, metal = 0, vImage = 0, native = 0
        var waits = ContiguousArray<UInt32>(repeating: 0, count: VideoConversionTelemetry.waitCapacity)
        var waitCount = 0
    }

    private let state = Mutex(State())

    /// One frame (engine queue). Allocates nothing.
    func record(_ path: VideoConversionPath, gpuWaitUS: UInt64) {
        state.withLock { s in
            switch path {
            case .bgra: s.bgra += 1
            case .metal:
                s.metal += 1
                if s.waitCount < s.waits.count {
                    s.waits[s.waitCount] = UInt32(clamping: gpuWaitUS)
                    s.waitCount += 1
                }
            case .vImage: s.vImage += 1
            case .native: s.native += 1
            }
        }
    }

    /// Everything since the last drain, and a fresh start.
    public func drain() -> Snapshot {
        state.withLock { s in
            defer { s.bgra = 0; s.metal = 0; s.vImage = 0; s.native = 0; s.waitCount = 0 }
            return Snapshot(bgra: s.bgra, metal: s.metal, vImage: s.vImage, native: s.native,
                            gpuWaitsUS: s.waits[0..<s.waitCount].map { UInt64($0) })
        }
    }
}
