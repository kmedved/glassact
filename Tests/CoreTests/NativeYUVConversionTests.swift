import Accelerate
import CoreVideo
import Foundation
import Metal
import Testing
import GlassActWire
@testable import GlassActCore
import GlassActTestSupport

/// Native 4:2:0's conversion to BGRA on the GPU (Wave 9.2, §5 "Native 4:2:0 decode"): the Metal
/// kernel computes `YUVToBGRACoefficients.referencePixel` exactly, lands within 1 of vImage (the
/// Wave 8.2 conversion it replaces) on every pixel, and each way it can fail falls back: to vImage,
/// and from there to VideoToolbox's own BGRA.
@Suite struct NativeYUVConversionTests {
    /// A real GPU converts here: the process's kernel loads (a Metal device that shares memory
    /// with the CPU) and isn't a VM's paravirtual GPU (CI's runners), whose arithmetic isn't trusted.
    static let gpuConverts: Bool = {
        guard let kernel = MetalYUVKernel.loadNow() else { return false }
        return !kernel.device.name.localizedCaseInsensitiveContains("paravirtual")
    }()

    /// A '420v' IOSurface (VideoToolbox's output) of random samples, tagged `matrix` (nil: untagged).
    /// Also the samples, packed: Y `width` a row, CbCr `width` bytes a row (Cb, Cr pairs).
    static func frame(width: Int, height: Int, matrix: CFString?, seed: UInt64)
        throws -> (buffer: CVPixelBuffer, luma: [UInt8], chroma: [UInt8]) {
        var pb: CVPixelBuffer?
        let attrs: [CFString: Any] = [kCVPixelBufferIOSurfacePropertiesKey: [:] as CFDictionary,
                                      kCVPixelBufferMetalCompatibilityKey: true]
        #expect(CVPixelBufferCreate(nil, width, height, kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange,
                                    attrs as CFDictionary, &pb) == kCVReturnSuccess)
        let buffer = try #require(pb)
        var rng = SplitMix64(seed: seed)
        var luma = [UInt8](repeating: 0, count: width * height)
        var chroma = [UInt8](repeating: 0, count: width * height / 2)
        for i in luma.indices { luma[i] = UInt8(truncatingIfNeeded: rng.next()) }
        for i in chroma.indices { chroma[i] = UInt8(truncatingIfNeeded: rng.next()) }
        CVPixelBufferLockBaseAddress(buffer, [])
        let y = try #require(CVPixelBufferGetBaseAddressOfPlane(buffer, 0))
        let c = try #require(CVPixelBufferGetBaseAddressOfPlane(buffer, 1))
        let yStride = CVPixelBufferGetBytesPerRowOfPlane(buffer, 0), cStride = CVPixelBufferGetBytesPerRowOfPlane(buffer, 1)
        luma.withUnsafeBytes { src in
            for row in 0..<height { y.advanced(by: row * yStride).copyMemory(from: src.baseAddress! + row * width, byteCount: width) }
        }
        chroma.withUnsafeBytes { src in
            for row in 0..<height / 2 { c.advanced(by: row * cStride).copyMemory(from: src.baseAddress! + row * width, byteCount: width) }
        }
        CVPixelBufferUnlockBaseAddress(buffer, [])
        if let matrix { CVBufferSetAttachment(buffer, kCVImageBufferYCbCrMatrixKey, matrix, .shouldPropagate) }
        return (buffer, luma, chroma)
    }

    /// `converter`'s BGRA for `buffer`, and the path that made it.
    static func convert(_ converter: NativeYUVConverter, _ buffer: CVPixelBuffer) -> (VideoConversionPath?, [UInt8]) {
        let path = converter.convert(buffer)
        return (path, Array(converter.output))
    }

    /// The kernel's arithmetic for every pixel of `luma`/`chroma`.
    static func reference(_ k: YUVToBGRACoefficients, luma: [UInt8], chroma: [UInt8], width: Int, height: Int) -> [UInt8] {
        var out = [UInt8](repeating: 0, count: width * height * 4)
        for py in 0..<height {
            for px in 0..<width {
                let c = (py / 2) * width + (px / 2) * 2
                let p = k.referencePixel(y: luma[py * width + px], cb: chroma[c], cr: chroma[c + 1])
                let o = (py * width + px) * 4
                (out[o], out[o + 1], out[o + 2], out[o + 3]) = (p.b, p.g, p.r, p.a)
            }
        }
        return out
    }

    /// Largest |Δ| over all bytes, and how many differ.
    static func compare(_ a: [UInt8], _ b: [UInt8]) -> (max: Int, differing: Int) {
        precondition(a.count == b.count)
        var maxDiff = 0, differing = 0
        for i in a.indices where a[i] != b[i] {
            maxDiff = max(maxDiff, abs(Int(a[i]) - Int(b[i])))
            differing += 1
        }
        return (maxDiff, differing)
    }

    // MARK: - The arithmetic

    /// The integer formula against vImage over every chroma pair, each with Y spread over its range:
    /// within 1 everywhere, equal on all but a few percent (a full sweep of all 2^24 inputs measured
    /// 97.5 % equal, max 1: BENCHMARKS "Native 4:2:0 on the GPU").
    @Test(arguments: [false, true])
    func integerFormulaTracksVImage(bt601: Bool) throws {
        // 256 × 256 chroma samples (Cb across, Cr down), each 2×2 block's Y spread by a stride.
        let width = 512, height = 512
        var pb: CVPixelBuffer?
        #expect(CVPixelBufferCreate(nil, width, height, kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange, nil, &pb) == kCVReturnSuccess)
        let buffer = try #require(pb)
        var luma = [UInt8](repeating: 0, count: width * height), chroma = [UInt8](repeating: 0, count: width * height / 2)
        for cr in 0..<256 {
            for cb in 0..<256 {
                chroma[cr * width + cb * 2] = UInt8(cb)
                chroma[cr * width + cb * 2 + 1] = UInt8(cr)
                for k in 0..<4 {
                    luma[(cr * 2 + k / 2) * width + cb * 2 + k % 2] = UInt8((cb * 7 + cr * 13 + k * 64) & 255)
                }
            }
        }
        CVPixelBufferLockBaseAddress(buffer, [])
        let y = try #require(CVPixelBufferGetBaseAddressOfPlane(buffer, 0)), c = try #require(CVPixelBufferGetBaseAddressOfPlane(buffer, 1))
        for row in 0..<height { luma.withUnsafeBytes { y.advanced(by: row * CVPixelBufferGetBytesPerRowOfPlane(buffer, 0)).copyMemory(from: $0.baseAddress! + row * width, byteCount: width) } }
        for row in 0..<height / 2 { chroma.withUnsafeBytes { c.advanced(by: row * CVPixelBufferGetBytesPerRowOfPlane(buffer, 1)).copyMemory(from: $0.baseAddress! + row * width, byteCount: width) } }
        CVPixelBufferUnlockBaseAddress(buffer, [])
        if bt601 { CVBufferSetAttachment(buffer, kCVImageBufferYCbCrMatrixKey, kCVImageBufferYCbCrMatrix_ITU_R_601_4, .shouldPropagate) }
        let converter = try #require(NativeYUVConverter(width: width, height: height, conversion: .vImage))
        let (path, vImage) = Self.convert(converter, buffer)
        #expect(path == .vImage)
        let ours = Self.reference(bt601 ? .bt601 : .bt709, luma: luma, chroma: chroma, width: width, height: height)
        let (maxDiff, differing) = Self.compare(ours, vImage)
        #expect(maxDiff <= 1, "max |Δ| \(maxDiff) against vImage")
        #expect(Double(differing) < 0.03 * Double(width * height * 3), "\(differing) channel values differ from vImage's")
    }

    /// VideoToolbox's tag picks the matrix: BT.601 when it says so, BT.709 otherwise (untagged, or
    /// any other matrix), as the vImage path always has.
    @Test func matrixFollowsTheBuffersTag() throws {
        func tagged(_ matrix: CFString?) throws -> Bool {
            NativeYUVConverter.isBT601(try Self.frame(width: 2, height: 2, matrix: matrix, seed: 1).buffer)
        }
        #expect(try tagged(kCVImageBufferYCbCrMatrix_ITU_R_601_4))
        #expect(try !tagged(kCVImageBufferYCbCrMatrix_ITU_R_709_2))
        #expect(try !tagged(nil))
        #expect(try !tagged(kCVImageBufferYCbCrMatrix_ITU_R_2020))
        #expect(YUVToBGRACoefficients.bt601 != YUVToBGRACoefficients.bt709)
    }

    // MARK: - The GPU

    struct Case: CustomTestStringConvertible, Sendable {
        var width: Int, height: Int
        var matrix: String? // CFString's text (nil: untagged)
        var testDescription: String { "\(width)×\(height) \(matrix ?? "untagged")" }
    }

    /// Sizes no multiple of the kernel's 64 × 16-pixel groups (32 × 8 threads of a 2×2 each), a tall
    /// narrow region and a short wide one, the smallest; each matrix tag.
    static let cases: [Case] = [
        Case(width: 640, height: 384, matrix: kCVImageBufferYCbCrMatrix_ITU_R_709_2 as String),
        Case(width: 1922, height: 1082, matrix: kCVImageBufferYCbCrMatrix_ITU_R_709_2 as String),
        Case(width: 1922, height: 1082, matrix: kCVImageBufferYCbCrMatrix_ITU_R_601_4 as String),
        Case(width: 66, height: 1200, matrix: kCVImageBufferYCbCrMatrix_ITU_R_601_4 as String),
        Case(width: 1200, height: 34, matrix: nil),
        Case(width: 2, height: 2, matrix: kCVImageBufferYCbCrMatrix_ITU_R_709_2 as String),
        Case(width: 98, height: 70, matrix: kCVImageBufferYCbCrMatrix_ITU_R_2020 as String),
    ]

    /// On the GPU: exactly the integer formula with the buffer's matrix, within 1 of vImage on
    /// every pixel, packed and opaque.
    @Test(.enabled(if: NativeYUVConversionTests.gpuConverts, "needs a Metal GPU that shares memory (not a VM's)"),
          arguments: NativeYUVConversionTests.cases)
    func gpuMatchesTheFormulaAndVImage(_ c: Case) throws {
        let (buffer, luma, chroma) = try Self.frame(width: c.width, height: c.height, matrix: c.matrix.map { $0 as CFString },
                                                    seed: UInt64(c.width * 7919 + c.height))
        let gpu = try #require(NativeYUVConverter(width: c.width, height: c.height, conversion: .automatic))
        #expect(gpu.nextPath == .metal, "the kernel is loaded, so the GPU half is set up at once")
        let (gpuPath, gpuOut) = Self.convert(gpu, buffer)
        #expect(gpuPath == .metal)
        #expect(gpu.lastGPUWaitUS > 0)
        let cpu = try #require(NativeYUVConverter(width: c.width, height: c.height, conversion: .vImage))
        let (cpuPath, vImageOut) = Self.convert(cpu, buffer)
        #expect(cpuPath == .vImage)
        #expect(gpuOut.count == c.width * c.height * 4, "packed BGRA at the region's size")

        let bt601 = c.matrix == kCVImageBufferYCbCrMatrix_ITU_R_601_4 as String
        let reference = Self.reference(bt601 ? .bt601 : .bt709, luma: luma, chroma: chroma, width: c.width, height: c.height)
        let exact = Self.compare(gpuOut, reference)
        #expect(exact.differing == 0, "\(exact.differing) bytes differ from the formula (max |Δ| \(exact.max))")
        let againstVImage = Self.compare(gpuOut, vImageOut)
        #expect(againstVImage.max <= 1, "max |Δ| \(againstVImage.max) against vImage")
    }

    /// A converter reused over frames (VideoToolbox's pool cycles a few buffers): each frame's
    /// own output, and the texture cache's flush along the way changes nothing.
    @Test(.enabled(if: NativeYUVConversionTests.gpuConverts, "needs a Metal GPU that shares memory (not a VM's)"))
    func gpuConvertsEachFrameOfAStream() throws {
        let (width, height) = (194, 130)
        let frames = try (0..<4).map { try Self.frame(width: width, height: height, matrix: nil, seed: 40 + UInt64($0)) }
        let gpu = try #require(NativeYUVConverter(width: width, height: height, conversion: .automatic))
        for i in 0..<(NativeYUVConverter.cacheFlushInterval + 6) {
            let f = frames[i % frames.count]
            let (path, out) = Self.convert(gpu, f.buffer)
            #expect(path == .metal)
            if i % 37 == 0 || i >= NativeYUVConverter.cacheFlushInterval {
                let reference = Self.reference(.bt709, luma: f.luma, chroma: f.chroma, width: width, height: height)
                #expect(Self.compare(out, reference).differing == 0, "frame \(i)")
            }
        }
    }

    // MARK: - Fallbacks

    /// Each way the GPU half can't be set up leaves the converter on vImage, its output vImage's.
    @Test(arguments: [NativeYUVFaults.noDevice, .pipeline, .textureCache, .kernelPending])
    func gpuSetupFailuresFallBackToVImage(_ fault: NativeYUVFaults) throws {
        _ = Self.gpuConverts // the process's kernel loaded: the fault, not the load, decides
        let (width, height) = (130, 66)
        let (buffer, _, _) = try Self.frame(width: width, height: height, matrix: nil, seed: 9)
        let converter = try #require(NativeYUVConverter(width: width, height: height, conversion: .automatic, faults: fault))
        #expect(converter.nextPath == .vImage)
        let (path, out) = Self.convert(converter, buffer)
        #expect(path == .vImage)
        #expect(converter.lastGPUWaitUS == 0)
        let cpu = try #require(NativeYUVConverter(width: width, height: height, conversion: .vImage))
        #expect(Self.convert(cpu, buffer).1 == out, "vImage's output")
    }

    /// A frame the GPU fails (wrapping its planes, or the GPU's own error) is converted by vImage
    /// instead; the GPU is tried again on the next, and given up on for this decoder after
    /// `gpuFailureLimit` in a row.
    @Test(.enabled(if: NativeYUVConversionTests.gpuConverts, "needs a Metal GPU that shares memory (not a VM's)"),
          arguments: [NativeYUVFaults.texture, .gpu])
    func gpuFrameFailuresFallBackToVImage(_ fault: NativeYUVFaults) throws {
        let (width, height) = (130, 66)
        let (buffer, _, _) = try Self.frame(width: width, height: height, matrix: kCVImageBufferYCbCrMatrix_ITU_R_601_4, seed: 11)
        let cpu = try #require(NativeYUVConverter(width: width, height: height, conversion: .vImage))
        let vImageOut = Self.convert(cpu, buffer).1
        let converter = try #require(NativeYUVConverter(width: width, height: height, conversion: .automatic, faults: fault))
        for i in 0..<NativeYUVConverter.gpuFailureLimit {
            #expect(converter.nextPath == .metal, "frame \(i): the GPU is still tried")
            let (path, out) = Self.convert(converter, buffer)
            #expect(path == .vImage, "frame \(i)")
            #expect(out == vImageOut, "frame \(i): vImage's output")
        }
        #expect(converter.nextPath == .vImage, "given up on after \(NativeYUVConverter.gpuFailureLimit) failures in a row")
    }

    /// vImage's conversions not made: no native 4:2:0 at all, the session decodes to BGRA.
    @Test func noConversionDecodesBGRA() throws {
        let (width, height) = (256, 128)
        let (_, stream) = try #require(VTVideoTests.encodeHEVC(width: width, height: height, count: 2))
        let config = try #require(stream.first?.2)
        let decoder = VTRegionDecoder(nativeYUV: true)
        decoder.nativeYUVFaults = .vImageSetup
        #expect(decoder.start(codec: VideoCodec.hevc, config: config, width: width, height: height))
        #expect(!decoder.decodesNativeYUV)
        var delivered = 0
        for (data, sync, _) in stream { #expect(decoder.decode(data, sync: sync) { _, _ in delivered += 1 }) }
        #expect(delivered == stream.count)
        #expect(decoder.lastConversion == .bgra)
        decoder.stop()
    }

    /// Neither the GPU nor vImage converts a frame: that frame is undecodable (the engine asks for
    /// a sync frame), and the decoder decodes to BGRA from then on, starting at the next sync frame.
    @Test(arguments: [NativeYUVFaults([.texture, .vImage]), [.gpu, .vImage]])
    func conversionFailureFallsBackToBGRA(_ faults: NativeYUVFaults) throws {
        _ = Self.gpuConverts // the process's kernel loaded, so a GPU that's there fails first
        let (width, height) = (256, 128)
        let (_, stream) = try #require(VTVideoTests.encodeHEVC(width: width, height: height, count: 3))
        let config = try #require(stream.first?.2)
        let (idr, sync, _) = stream[0]
        #expect(sync)
        let decoder = VTRegionDecoder(nativeYUV: true)
        decoder.nativeYUVFaults = faults
        #expect(decoder.start(codec: VideoCodec.hevc, config: config, width: width, height: height))
        #expect(decoder.decodesNativeYUV)
        var delivered = 0
        #expect(!decoder.decode(idr, sync: true) { _, _ in delivered += 1 }, "the frame neither conversion took")
        #expect(delivered == 0)
        #expect(!decoder.decodesNativeYUV, "BGRA from here on")
        #expect(!decoder.decode(stream[1].0, sync: false) { _, _ in delivered += 1 }, "waits for a sync frame")
        var wellFormed = false
        let recovered = decoder.decode(idr, sync: true) { pixels, stride in
            delivered += 1
            wellFormed = stride >= width * 4 && pixels.count >= (height - 1) * stride + width * 4
        }
        #expect(recovered && wellFormed, "the next sync frame decodes, to BGRA")
        #expect(decoder.lastConversion == .bgra)
        #expect(delivered == 1)
        decoder.stop()
    }

    /// If VideoToolbox rejects the '420v' + Metal-compatible output attributes during session
    /// creation, `start` retries once with ordinary '32BGRA' rather than failing and dropping the
    /// video region.
    @Test func nativeSessionAttributeRejectionFallsBackToBGRA() throws {
        let (width, height) = (256, 128)
        let (_, stream) = try #require(VTVideoTests.encodeHEVC(width: width, height: height, count: 2))
        let config = try #require(stream.first?.2)
        let decoder = VTRegionDecoder(nativeYUV: true)
        decoder.nativeYUVFaults = [.sessionAttributes]
        #expect(decoder.start(codec: VideoCodec.hevc, config: config, width: width, height: height))
        #expect(!decoder.decodesNativeYUV, "retried with ordinary '32BGRA'")
        var delivered = 0
        var wellFormed = true
        for (data, sync, _) in stream {
            let ok = decoder.decode(data, sync: sync) { pixels, stride in
                delivered += 1
                wellFormed = wellFormed && stride >= width * 4 && pixels.count >= (height - 1) * stride + width * 4
            }
            #expect(ok)
        }
        #expect(wellFormed)
        #expect(delivered == stream.count)
        #expect(decoder.lastConversion == .bgra)
        decoder.stop()
    }

    /// Disabling native YUV (`nativeYUV: false`, e.g. default iPad/Intel Mac or A/B OFF arm)
    /// must not call `MetalYUVKernel.canStartAutomatic` or trigger synchronous Metal device lookup.
    @Test func disabledNativeYUVSkipsMetalAvailabilityCheck() throws {
        let (width, height) = (256, 128)
        let (_, stream) = try #require(VTVideoTests.encodeHEVC(width: width, height: height, count: 1))
        let config = try #require(stream.first?.2)
        let decoder = VTRegionDecoder(nativeYUV: false, conversion: .automatic)
        #expect(decoder.start(codec: VideoCodec.hevc, config: config, width: width, height: height))
        #expect(!decoder.decodesNativeYUV)
        #expect(!decoder.didProbeMetalAvailability, "disabled native YUV must never probe Metal availability")
        decoder.stop()
    }

    /// Under `.automatic`, a device without a unified-memory Metal GPU (`.noDevice`) or whose GPU
    /// setup already fails at `start` (`.pipeline`, `.textureCache`) stays on VideoToolbox's
    /// `'32BGRA'` immediately rather than sitting on `vImage` for the session.
    @Test(arguments: [NativeYUVFaults.noDevice, .pipeline, .textureCache])
    func automaticUnavailableAtStartDecodesBGRA(_ fault: NativeYUVFaults) throws {
        let (width, height) = (256, 128)
        let (_, stream) = try #require(VTVideoTests.encodeHEVC(width: width, height: height, count: 2))
        let config = try #require(stream.first?.2)
        let decoder = VTRegionDecoder(nativeYUV: true, conversion: .automatic)
        decoder.nativeYUVFaults = fault
        #expect(decoder.start(codec: VideoCodec.hevc, config: config, width: width, height: height))
        #expect(!decoder.decodesNativeYUV, "no viable Metal path at start → '32BGRA'")
        var delivered = 0
        for (data, sync, _) in stream { #expect(decoder.decode(data, sync: sync) { _, _ in delivered += 1 }) }
        #expect(delivered == stream.count)
        #expect(decoder.lastConversion == .bgra)
        decoder.stop()
    }

    /// Under `.automatic`, if a decoder starts while the shader is still compiling (`.pending`),
    /// early frames warm up on `vImage`; if compilation later resolves `.unavailable`, the decoder
    /// switches once to `'32BGRA'` and asks for a sync frame instead of finishing on `vImage`.
    @Test(.enabled(if: NativeYUVConversionTests.gpuConverts, "needs a unified-memory Metal device"))
    func pendingKernelBecomingUnavailableFallsBackToBGRA() throws {
        let (width, height) = (256, 128)
        let (_, stream) = try #require(VTVideoTests.encodeHEVC(width: width, height: height, count: 3))
        let config = try #require(stream.first?.2)
        let (idr, sync, _) = stream[0]
        #expect(sync)
        let decoder = VTRegionDecoder(nativeYUV: true, conversion: .automatic)
        decoder.nativeYUVFaults = .kernelPending
        #expect(decoder.start(codec: VideoCodec.hevc, config: config, width: width, height: height))
        #expect(decoder.decodesNativeYUV, "starts in '420v' while kernel is pending")

        // Frame 0 while pending: transient vImage warm-up succeeds and keeps native 4:2:0 active.
        var delivered = 0
        #expect(decoder.decode(idr, sync: true) { _, _ in delivered += 1 })
        #expect(delivered == 1 && decoder.lastConversion == .vImage && decoder.decodesNativeYUV)

        // Background compile resolves unavailable → frame 1 switches once to '32BGRA' and returns
        // false so the engine requests a sync frame for the rebuilt BGRA session.
        decoder.yuvConverter?.kernelAvailabilityOverride = .unavailable
        #expect(!decoder.decode(stream[1].0, sync: false) { _, _ in delivered += 1 })
        #expect(delivered == 2 && !decoder.decodesNativeYUV)
        #expect(!decoder.decode(stream[2].0, sync: false) { _, _ in delivered += 1 }, "waits for a sync frame")
        #expect(decoder.decode(idr, sync: true) { _, _ in delivered += 1 }, "next sync decodes to '32BGRA'")
        #expect(decoder.lastConversion == .bgra && delivered == 3)
        decoder.stop()
    }

    /// Under `.automatic`, repeated GPU frame failures (`gpuFailureLimit` in a row) permanently
    /// disable the GPU path and switch the decoder once to `'32BGRA'` rather than staying on vImage.
    @Test(.enabled(if: NativeYUVConversionTests.gpuConverts, "needs a unified-memory Metal device"))
    func repeatedGPUFrameFailuresFallBackToBGRA() throws {
        let (width, height) = (256, 128)
        let (_, stream) = try #require(VTVideoTests.encodeHEVC(width: width, height: height, count: 4))
        let config = try #require(stream.first?.2)
        let (idr, sync, _) = stream[0]
        #expect(sync)
        let decoder = VTRegionDecoder(nativeYUV: true, conversion: .automatic)
        decoder.nativeYUVFaults = .gpu
        #expect(decoder.start(codec: VideoCodec.hevc, config: config, width: width, height: height))
        #expect(decoder.decodesNativeYUV)

        var delivered = 0
        for i in 0..<(NativeYUVConverter.gpuFailureLimit - 1) {
            let (data, isSync, _) = stream[i]
            #expect(decoder.decode(data, sync: isSync) { _, _ in delivered += 1 }, "transient vImage retry \(i)")
            #expect(decoder.decodesNativeYUV && decoder.lastConversion == .vImage)
        }
        // The limit-th failure trips `gpu = .off` → switches once to '32BGRA' and requests sync.
        let trigger = stream[NativeYUVConverter.gpuFailureLimit - 1]
        #expect(!decoder.decode(trigger.0, sync: trigger.1) { _, _ in delivered += 1 })
        #expect(!decoder.decodesNativeYUV)
        #expect(!decoder.decode(stream[3].0, sync: false) { _, _ in delivered += 1 }, "waits for sync")
        #expect(decoder.decode(idr, sync: true) { _, _ in delivered += 1 })
        #expect(decoder.lastConversion == .bgra)
        decoder.stop()
    }

    // MARK: - A real stream

    /// VideoToolbox's '420v' through the decoder: on the GPU once the kernel is loaded, within 1 of
    /// the vImage decoder's output on every pixel of every frame.
    @Test(.enabled(if: NativeYUVConversionTests.gpuConverts, "needs a Metal GPU that shares memory (not a VM's)"))
    func decoderConvertsOnTheGPU() throws {
        let (width, height, count) = (640, 384, 8)
        let (_, stream) = try #require(VTVideoTests.encodeHEVC(width: width, height: height, count: count))
        let config = try #require(stream.first?.2)
        let gpu = VTRegionDecoder(nativeYUV: true)
        let cpu = VTRegionDecoder(nativeYUV: true, conversion: .vImage)
        #expect(gpu.start(codec: VideoCodec.hevc, config: config, width: width, height: height))
        #expect(cpu.start(codec: VideoCodec.hevc, config: config, width: width, height: height))
        #expect(gpu.yuvConverter?.nextPath == .metal)
        #expect(cpu.yuvConverter?.nextPath == .vImage)
        for (i, (data, sync, _)) in stream.enumerated() {
            var a: [UInt8] = [], b: [UInt8] = []
            #expect(gpu.decode(data, sync: sync) { a = tightPixels($0, bytesPerRow: $1, width: width, height: height) })
            #expect(cpu.decode(data, sync: sync) { b = tightPixels($0, bytesPerRow: $1, width: width, height: height) })
            #expect(gpu.lastConversion == .metal && cpu.lastConversion == .vImage, "frame \(i)")
            #expect(!a.isEmpty && Self.compare(a, b).max <= 1, "frame \(i)")
        }
        gpu.stop()
        cpu.stop()
    }

    // MARK: - The session log

    /// The stats line's fields: frames a path, which path, the GPU's waits.
    @Test func telemetryFields() {
        let snapshot = VideoConversionTelemetry.Snapshot(bgra: 0, metal: 3, vImage: 0, gpuWaitsUS: [400, 500, 2_000])
        #expect(snapshot.path == "metal")
        #expect(snapshot.fields == "yuv_path=metal yuv_metal=3 yuv_vimage=0 yuv_bgra=0 yuv_gpu_wait_n=3"
            + " yuv_gpu_wait_p50_ms=0.5 yuv_gpu_wait_p95_ms=2.0 yuv_gpu_wait_p99_ms=2.0 yuv_gpu_wait_max_ms=2.0")
        #expect(VideoConversionTelemetry.Snapshot(bgra: 1, metal: 0, vImage: 2).path == "mixed")
        #expect(VideoConversionTelemetry.Snapshot(vImage: 2).path == "vimage")
        #expect(VideoConversionTelemetry.Snapshot().path == "none")
        #expect(VideoConversionTelemetry.Snapshot(bgra: 5).fields.hasSuffix("yuv_bgra=5 yuv_gpu_wait_n=0"))
    }

    /// Each decoded frame is counted under the path it took, with the GPU's wait for the GPU's,
    /// and a drain starts afresh.
    @Test func decodedFramesAreCounted() throws {
        let gpuHere = Self.gpuConverts // the process's kernel loaded before the decoders start
        let (width, height, count) = (256, 128, 4)
        let (_, stream) = try #require(VTVideoTests.encodeHEVC(width: width, height: height, count: count))
        let config = try #require(stream.first?.2)
        let telemetry = VideoConversionTelemetry()
        let decoders = [VTRegionDecoder(nativeYUV: false), VTRegionDecoder(nativeYUV: true, conversion: .vImage),
                        VTRegionDecoder(nativeYUV: true)]
        for decoder in decoders {
            decoder.conversionTelemetry = telemetry
            #expect(decoder.start(codec: VideoCodec.hevc, config: config, width: width, height: height))
            for (data, sync, _) in stream { #expect(decoder.decode(data, sync: sync) { _, _ in }) }
            decoder.stop()
        }
        let drained = telemetry.drain()
        let gpu = decoders[2].lastConversion == .metal
        #expect(gpu == gpuHere, "the GPU converts where it can")
        #expect(drained.bgra == count)
        #expect(drained.vImage == (gpu ? count : 2 * count))
        #expect(drained.metal == (gpu ? count : 0))
        #expect(drained.gpuWaitsUS.count == drained.metal && drained.gpuWaitsUS.allSatisfy { $0 > 0 })
        #expect(drained.path == "mixed")
        #expect(telemetry.drain() == VideoConversionTelemetry.Snapshot(), "a drain starts afresh")
    }
}
