// yuvconvert — native 4:2:0's conversion to BGRA (§5 "Native 4:2:0 decode"), the GPU's
// (Wave 9.2) against vImage's (Wave 8.2), at the sizes asked (default 3840×2160 and 5120×2880):
// - convert: `NativeYUVConverter` alone on synthetic '420v' IOSurfaces (four, cycled as
//   VideoToolbox's pool cycles its buffers), the two paths alternating frame by frame;
// - decode: a synthetic screen (gradients, text-like strokes, a moving noise box) coded once by the
//   Host's hardware HEVC encoder, then every frame through `VTRegionDecoder` three ways
//   (VideoToolbox's own '32BGRA'; '420v' + vImage; '420v' + the GPU), each ending in a copy of
//   the frame into an overlay-sized buffer as the engine's blit does, the three alternating.
// Per frame: wall time; CPU time of the calling thread and of the whole process (vImage's worker
// threads and Metal's driver threads included: what the Viewer's CPU meter shows); the GPU's
// wait; heap allocations (malloc_logger, every thread). Medians and p95. With --every, each round
// of frames starts on a tick of that period, so the GPU and CPU idle between frames as in a Viewer.
import CoreVideo
import Foundation
import GlassActCore
import GlassActWire

let yuvConvertCommand = Command(
    name: "yuvconvert",
    summary: "native 4:2:0 → BGRA on the GPU against vImage: wall, thread and process CPU, GPU wait, allocations a frame",
    flags: [
        .string("size", "<WxH>", "one size (even), instead of 3840x2160 and 5120x2880"),
        .int("frames", "<n>", 8...5000, "frames a path (default 240)"),
        .choice("part", ["convert", "decode", "both"], "the conversion alone, through VTRegionDecoder, or both (default both)"),
        .string("every", "<ms>", "a frame every ms, each path's in turn (the Viewer's cadence: 16.667 at 60 fps); default back to back"),
    ],
    run: { opts in try runYUVConvert(opts) })

private struct Sample {
    var wallUS = 0.0, threadUS = 0.0, processUS = 0.0, gpuWaitUS = 0.0, allocs = 0.0
    var gpuTimeUS = 0.0, gpuPrepUS = 0.0
}

private func clockUS(_ clock: clockid_t) -> Double { Double(clock_gettime_nsec_np(clock)) / 1000 }

/// `body` timed every way.
private func measure(_ body: () -> Void) -> Sample {
    let before = AllocCounter.counts
    AllocCounter.arm()
    let (w0, t0, p0) = (clockUS(CLOCK_UPTIME_RAW), clockUS(CLOCK_THREAD_CPUTIME_ID), clockUS(CLOCK_PROCESS_CPUTIME_ID))
    body()
    let (w1, t1, p1) = (clockUS(CLOCK_UPTIME_RAW), clockUS(CLOCK_THREAD_CPUTIME_ID), clockUS(CLOCK_PROCESS_CPUTIME_ID))
    AllocCounter.disarm()
    return Sample(wallUS: w1 - w0, threadUS: t1 - t0, processUS: p1 - p0,
                  allocs: Double((AllocCounter.counts - before).allThreads))
}

private func summary(_ name: String, _ samples: [Sample]) -> String {
    func stat(_ f: (Sample) -> Double) -> (Double, Double) {
        let sorted = samples.map(f).sorted()
        return (percentile(sorted, 0.5), percentile(sorted, 0.95))
    }
    let wall = stat(\.wallUS), thread = stat(\.threadUS), process = stat(\.processUS), gpu = stat(\.gpuWaitUS)
    let allocs = stat(\.allocs), gpuTime = stat(\.gpuTimeUS), prep = stat(\.gpuPrepUS)
    let padded = name.count >= 22 ? name : name + String(repeating: " ", count: 22 - name.count)
    var line = String(format: " wall %6.3f / %6.3f ms · thread CPU %6.3f / %6.3f · process CPU %6.3f / %6.3f · allocs %3.0f",
                      wall.0 / 1000, wall.1 / 1000, thread.0 / 1000, thread.1 / 1000, process.0 / 1000, process.1 / 1000, allocs.0)
    if gpu.0 > 0 {
        line += String(format: " · GPU wait %5.3f / %5.3f", gpu.0 / 1000, gpu.1 / 1000)
        if gpuTime.0 > 0 { line += String(format: " (the GPU's own %5.3f; encoding %5.3f)", gpuTime.0 / 1000, prep.0 / 1000) }
    }
    return "  " + padded + line
}

func runYUVConvert(_ opts: Options) throws {
    var sizes = [(3840, 2160), (5120, 2880)]
    if let size = opts.string("size") {
        let parts = size.split(separator: "x").compactMap { Int($0) }
        guard parts.count == 2, parts[0] > 0, parts[1] > 0, parts[0] % 2 == 0, parts[1] % 2 == 0 else {
            throw BenchError("--size: WxH, both even")
        }
        sizes = [(parts[0], parts[1])]
    }
    let frames = opts.int("frames", 240), part = opts.string("part") ?? "both"
    var everyUS = 0.0
    if let every = opts.string("every") {
        guard let ms = Double(every), ms > 0 else { throw BenchError("--every: a number of ms") }
        everyUS = ms * 1000
    }
    guard NativeYUVConverter.loadKernel() else { throw BenchError("no GPU conversion here (no Metal device with unified memory)") }
    guard AllocCounter.install() else { throw BenchError("can't count allocations (malloc_logger is taken)") }
    print("yuvconvert: \(cpuName()) · \(frames) frames a path · "
          + "values are median / p95; CPU in ms; allocs = heap allocations a frame, all threads (median)")
    for (width, height) in sizes {
        if part != "decode" { try convertOnly(width: width, height: height, frames: frames, everyUS: everyUS) }
        if part != "convert" { try throughDecoder(width: width, height: height, frames: frames, everyUS: everyUS) }
    }
}

private func cpuName() -> String {
    var size = 0
    sysctlbyname("machdep.cpu.brand_string", nil, &size, nil, 0)
    var bytes = [CChar](repeating: 0, count: max(1, size))
    sysctlbyname("machdep.cpu.brand_string", &bytes, &size, nil, 0)
    return String(decoding: bytes.prefix { $0 != 0 }.map { UInt8(bitPattern: $0) }, as: UTF8.self)
}

/// The conversion alone, on four synthetic '420v' IOSurfaces (BT.709-tagged, as VideoToolbox tags
/// the Host's streams), the GPU and vImage alternating.
/// Sleeps to the next tick of `everyUS` after `startUS` (none: 0).
private func pace(_ startUS: inout Double, everyUS: Double) {
    guard everyUS > 0 else { return }
    startUS += everyUS
    let now = clockUS(CLOCK_UPTIME_RAW)
    if startUS > now { usleep(useconds_t(startUS - now)) } else { startUS = now }
}

private func convertOnly(width: Int, height: Int, frames: Int, everyUS: Double) throws {
    var buffers: [CVPixelBuffer] = []
    var rng = BenchRNG(seed: 0x9E37)
    for _ in 0..<4 {
        var pb: CVPixelBuffer?
        let attrs: [CFString: Any] = [kCVPixelBufferIOSurfacePropertiesKey: [:] as CFDictionary,
                                      kCVPixelBufferMetalCompatibilityKey: true]
        guard CVPixelBufferCreate(nil, width, height, kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange,
                                  attrs as CFDictionary, &pb) == kCVReturnSuccess, let buffer = pb else {
            throw BenchError("can't make a \(width)×\(height) '420v' buffer")
        }
        CVPixelBufferLockBaseAddress(buffer, [])
        for plane in 0..<2 {
            let base = CVPixelBufferGetBaseAddressOfPlane(buffer, plane)!.assumingMemoryBound(to: UInt8.self)
            let stride = CVPixelBufferGetBytesPerRowOfPlane(buffer, plane)
            for row in 0..<CVPixelBufferGetHeightOfPlane(buffer, plane) {
                for x in 0..<width { base[row * stride + x] = UInt8(truncatingIfNeeded: rng.next() >> 24) }
            }
        }
        CVPixelBufferUnlockBaseAddress(buffer, [])
        CVBufferSetAttachment(buffer, kCVImageBufferYCbCrMatrixKey, kCVImageBufferYCbCrMatrix_ITU_R_709_2, .shouldPropagate)
        buffers.append(buffer)
    }
    guard let gpu = NativeYUVConverter(width: width, height: height, conversion: .automatic),
          let cpu = NativeYUVConverter(width: width, height: height, conversion: .vImage), gpu.nextPath == .metal else {
        throw BenchError("the converters weren't made")
    }
    var gpuSamples: [Sample] = [], cpuSamples: [Sample] = []
    var wrongPath = 0
    var tick = clockUS(CLOCK_UPTIME_RAW)
    for i in 0..<(frames + 8) {
        pace(&tick, everyUS: everyUS / 2)
        let buffer = buffers[i % buffers.count]
        var g = Sample(), c = Sample()
        func runGPU() {
            g = measure { if gpu.convert(buffer) != .metal { wrongPath += 1 } }
            (g.gpuWaitUS, g.gpuTimeUS, g.gpuPrepUS) = (Double(gpu.lastGPUWaitUS), Double(gpu.lastGPUTimeUS), Double(gpu.lastGPUPrepUS))
        }
        func runCPU() { c = measure { if cpu.convert(buffer) != .vImage { wrongPath += 1 } } }
        if i % 2 == 0 { runGPU(); pace(&tick, everyUS: everyUS / 2); runCPU() } else { runCPU(); pace(&tick, everyUS: everyUS / 2); runGPU() }
        if i >= 8 { gpuSamples.append(g); cpuSamples.append(c) } // the first few warm caches
    }
    var maxDiff = 0
    for i in 0..<width * height * 4 { maxDiff = max(maxDiff, abs(Int(gpu.output[i]) - Int(cpu.output[i]))) }
    print("\(width)×\(height) conversion alone ('420v' IOSurface → packed BGRA; GPU vs vImage max |Δ| \(maxDiff)"
          + (wrongPath > 0 ? "; \(wrongPath) frames took the other path" : "") + "):")
    print(summary("vImage", cpuSamples))
    print(summary("GPU (Metal)", gpuSamples))
}

/// The real thing: VideoToolbox's hardware HEVC decode into `VTRegionDecoder`, three ways, each
/// frame copied into an overlay-sized buffer as the engine's blit copies it.
private func throughDecoder(width: Int, height: Int, frames: Int, everyUS: Double) throws {
    let stream = try encodeScreen(width: width, height: height, frames: frames + 8)
    guard let config = stream.first?.config else { throw BenchError("no config on the first frame") }
    let overlay = UnsafeMutableRawBufferPointer.allocate(byteCount: width * height * 4, alignment: 16_384)
    defer { overlay.deallocate() }
    overlay.initializeMemory(as: UInt8.self, repeating: 0)
    let ways: [(String, VTRegionDecoder)] = [
        ("VideoToolbox '32BGRA'", VTRegionDecoder(nativeYUV: false)),
        ("'420v' + vImage", VTRegionDecoder(nativeYUV: true, conversion: .vImage)),
        ("'420v' + GPU (Metal)", VTRegionDecoder(nativeYUV: true, conversion: .automatic)),
    ]
    for (name, decoder) in ways where !decoder.start(codec: VideoCodec.hevc, config: config, width: width, height: height) {
        throw BenchError("\(name): the decoder didn't start")
    }
    var samples = [[Sample]](repeating: [], count: ways.count)
    var failures = [Int](repeating: 0, count: ways.count)
    var paths = [VideoConversionTelemetry.Snapshot](repeating: .init(), count: ways.count)
    var tick = clockUS(CLOCK_UPTIME_RAW)
    for (i, frame) in stream.enumerated() {
        for k in 0..<ways.count {
            pace(&tick, everyUS: everyUS / Double(ways.count))
            let w = (k + i) % ways.count // each way first in turn
            let decoder = ways[w].1
            var ok = false
            _ = VideoConversionTelemetry.shared.drain()
            var s = measure {
                ok = decoder.decode(frame.data, sync: frame.sync) { pixels, stride in
                    for row in 0..<height {
                        overlay.baseAddress!.advanced(by: row * width * 4)
                            .copyMemory(from: pixels.baseAddress!.advanced(by: row * stride), byteCount: width * 4)
                    }
                }
            }
            let took = VideoConversionTelemetry.shared.drain()
            s.gpuWaitUS = Double(took.gpuWaitsUS.first ?? 0)
            paths[w].bgra += took.bgra
            paths[w].metal += took.metal
            paths[w].vImage += took.vImage
            if !ok { failures[w] += 1 }
            if i >= 8 { samples[w].append(s) }
        }
    }
    print("\(width)×\(height) through VTRegionDecoder (hardware HEVC decode + conversion + overlay copy, "
          + "\(stream.reduce(0) { $0 + $1.data.count } / stream.count / 1024) KB a frame"
          + (failures.contains { $0 > 0 } ? "; decode failures \(failures)" : "") + "):")
    for (w, (name, decoder)) in ways.enumerated() {
        print(summary(name, samples[w]) + "  [yuv_path=\(paths[w].path)]")
        decoder.stop()
    }
}

/// A synthetic screen: gradients under dense text-like strokes, and a box of noise moving across
/// it (as `scripts/native-yuv-decode-probe`'s), coded by the Host's encoder at its bitrate.
private func encodeScreen(width: Int, height: Int, frames: Int) throws -> [(data: [UInt8], sync: Bool, config: [UInt8]?)] {
    var frame = [UInt8](repeating: 255, count: width * height * 4)
    for y in 0..<height {
        for x in 0..<width {
            let o = (y * width + x) * 4
            let text = y % 24 < 14 && (x / 7 + y / 24) % 5 != 0 && (x * 31 + y * 17) % 11 < 5
            frame[o] = text ? 30 : UInt8(x * 255 / width)
            frame[o + 1] = text ? 30 : UInt8(y * 255 / height)
            frame[o + 2] = text ? 30 : UInt8((x + y) * 255 / (width + height))
        }
    }
    let queue = DispatchQueue(label: "yuvconvert.encode")
    let encoder = VTHEVCRegionEncoder(callbackQueue: queue)
    final class Box: @unchecked Sendable { var out: [(data: [UInt8], sync: Bool, config: [UInt8]?)] = [] }
    let box = Box()
    let done = DispatchSemaphore(value: 0)
    guard encoder.start(width: width, height: height, onFrame: { data, sync, config in
        if !data.isEmpty { box.out.append((data, sync, config)) }
        done.signal()
    }) else { throw BenchError("the HEVC encoder didn't start") }
    var rng = BenchRNG(seed: 77)
    let noiseRows = min(height, 200)..<min(height, 680)
    for f in 0..<frames {
        let bx = f * 24 % max(1, width - 640)
        for y in noiseRows {
            for x in bx..<min(width, bx + 640) {
                let o = (y * width + x) * 4, r = rng.next()
                (frame[o], frame[o + 1], frame[o + 2]) = (UInt8(truncatingIfNeeded: r), UInt8(truncatingIfNeeded: r >> 8),
                                                          UInt8(truncatingIfNeeded: r >> 16))
            }
        }
        frame.withUnsafeBytes { encoder.encode(bgra: $0, forceSync: f == 0, timeUS: UInt64(f) * 16_667) }
        guard done.wait(timeout: .now() + 5) == .success else { throw BenchError("the encoder stalled at frame \(f)") }
    }
    queue.sync { encoder.stop() }
    return queue.sync { box.out }
}
