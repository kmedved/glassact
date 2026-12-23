// gpucomposite — the Viewer's present of full-screen video: the CPU composite against the zero-copy
// GPU composite (§5 "Zero-copy GPU composite"), at 4K unless asked, for each coded scale asked
// (default 100, 75, 67 and 50 %, the motion scale's). A synthetic screen (gradients under text-like
// strokes, a moving noise box) is coded once by the Host's hardware HEVC encoder at that scale; each
// frame then goes through a viewer engine and its presenter, three arms in turn frame by frame (the
// order rotating), each with its own decoder:
// - off: the fallback — VideoToolbox's own '32BGRA' (scaled up to the region by VideoToolbox when
//   reduced), copied into the overlay, then the presenter's CPU copy of every tile into a surface;
// - on, bilinear: the frame kept as decoded, at its coded size; one Metal pass writes the surface
//   (`present(from:landed:)`: the apply queue doesn't wait; the landing is waited for here), a
//   reduced stream's luma one bilinear sample: the before arm;
// - on: the same, a reduced stream's luma by the clamped Catmull-Rom (the product). At 100 % both
//   on arms run the same kernel.
// Per present: the apply queue's wall time (the video message applied and the present started,
// as the Viewer's apply queue spends it), the wall time until the surface is ready (on: the pass's
// landing), the calling thread's CPU and the process's (VideoToolbox's and Metal's threads
// included), the bytes the CPU copied (the presenter's count; off: the overlay copy too), the GPU
// composite pass's own time, heap allocations (all threads). Medians and p95. With --every (default
// 16.667 ms), each frame starts on a tick, so the GPU and CPU idle between frames as in a Viewer.
// --claims: each frame claims only that share of the region's tiles, as the Host's frames claim
// what changed; the rest show their still canvas copies.
import CoreVideo
import Foundation
import GlassActCore
import GlassActTransport
import GlassActWire

let gpuCompositeCommand = Command(
    name: "gpucomposite",
    summary: "full-screen video present: the CPU composite against the zero-copy GPU composite",
    flags: [
        .string("size", "<WxH>", "the canvas (even), default 3840x2160"),
        .string("scales", "<p,p,…>", "coded scales, percent each way (default 100,75,67,50)"),
        .int("frames", "<n>", 8...5000, "frames an arm (default 240)"),
        .string("every", "<ms>", "a frame every ms, the two arms in turn (default 16.667: 60 fps); 0: back to back"),
        .int("claims", "<n>", 0...100, "each frame claims the first n % of the tiles, the rest stay still (default 100)"),
    ],
    run: { opts in try runGPUComposite(opts) })

private struct Sample {
    var queueUS = 0.0, readyUS = 0.0, threadUS = 0.0, processUS = 0.0, copyBytes = 0.0, gpuUS = 0.0, allocs = 0.0
}

private func clockUS(_ clock: clockid_t) -> Double { Double(clock_gettime_nsec_np(clock)) / 1000 }

private func summary(_ name: String, _ samples: [Sample]) -> String {
    func stat(_ f: (Sample) -> Double) -> (Double, Double) {
        let sorted = samples.map(f).sorted()
        return (percentile(sorted, 0.5), percentile(sorted, 0.95))
    }
    let queue = stat(\.queueUS), ready = stat(\.readyUS), thread = stat(\.threadUS), process = stat(\.processUS)
    let copy = stat(\.copyBytes), gpu = stat(\.gpuUS), allocs = stat(\.allocs)
    let padded = name.count >= 34 ? name : name + String(repeating: " ", count: 34 - name.count)
    return "  " + padded + String(format: " apply queue %6.3f / %6.3f ms · ready %6.3f / %6.3f · thread CPU %6.3f / %6.3f"
        + " · process CPU %6.3f / %6.3f · CPU copy %5.1f MB · GPU %5.3f / %5.3f · allocs %4.0f",
        queue.0 / 1000, queue.1 / 1000, ready.0 / 1000, ready.1 / 1000, thread.0 / 1000, thread.1 / 1000,
        process.0 / 1000, process.1 / 1000, copy.0 / 1_000_000, gpu.0 / 1000, gpu.1 / 1000, allocs.0)
}

func runGPUComposite(_ opts: Options) throws {
    var (width, height) = (3840, 2160)
    if let size = opts.string("size") {
        let parts = size.split(separator: "x").compactMap { Int($0) }
        guard parts.count == 2, parts[0] >= 64, parts[1] >= 64, parts[0] % 2 == 0, parts[1] % 2 == 0 else {
            throw BenchError("--size: WxH, both even, at least 64")
        }
        (width, height) = (parts[0], parts[1])
    }
    let scales = (opts.string("scales") ?? "100,75,67,50").split(separator: ",").compactMap { Int($0) }
    guard !scales.isEmpty, scales.allSatisfy({ (VTHEVCRegionEncoder.minMotionScale...100).contains($0) }) else {
        throw BenchError("--scales: percents from \(VTHEVCRegionEncoder.minMotionScale) to 100")
    }
    let frames = opts.int("frames", 240)
    let claims = opts.int("claims", 100)
    var everyUS = 16_667.0
    if let every = opts.string("every") {
        guard let ms = Double(every), ms >= 0 else { throw BenchError("--every: a number of ms") }
        everyUS = ms * 1000
    }
    guard SurfacePresenter.loadGPUComposite() else {
        throw BenchError("no GPU composite here (no Metal device with unified memory)")
    }
    guard AllocCounter.install() else { throw BenchError("can't count allocations (malloc_logger is taken)") }
    print("gpucomposite: \(benchCPUName()) · \(width)×\(height) · \(frames) frames an arm"
          + (everyUS > 0 ? String(format: " · a frame every %.3f ms", everyUS / 1000) : " · back to back")
          + (claims < 100 ? " · each frame claims \(claims) % of the tiles" : "")
          + " · values are median / p95; CPU in ms a present; CPU copy and allocs: median a present")
    for percent in scales {
        try compare(width: width, height: height, percent: percent, frames: frames, everyUS: everyUS,
                    claimPercent: claims)
    }
}

private func benchCPUName() -> String {
    var size = 0
    sysctlbyname("machdep.cpu.brand_string", nil, &size, nil, 0)
    var bytes = [CChar](repeating: 0, count: max(1, size))
    sysctlbyname("machdep.cpu.brand_string", &bytes, &size, nil, 0)
    return String(decoding: bytes.prefix { $0 != 0 }.map { UInt8(bitPattern: $0) }, as: UTF8.self)
}

private final class NullTransport: GlassActTransport {
    var maxDatagramSize: Int = 1452
    var videoBacklogBytes: Int { 0 }
    func sendControl(_ data: Data) {}
    func sendDatagram(_ data: Data) {}
    func sendVideo(_ data: Data) {}
}

/// `VTRegionDecoder` without native frames: its engine keeps the CPU composite.
private final class BGRADecoder: VideoRegionDecoder {
    private let inner = VTRegionDecoder()
    func start(codec: UInt8, config: [UInt8], width: Int, height: Int) -> Bool {
        inner.start(codec: codec, config: config, width: width, height: height)
    }
    func decode(_ data: [UInt8], sync: Bool,
                onPixels: (_ pixels: UnsafeRawBufferPointer, _ bytesPerRow: Int) -> Void) -> Bool {
        inner.decode(data, sync: sync, onPixels: onPixels)
    }
    func stop() { inner.stop() }
}

private func compare(width: Int, height: Int, percent: Int, frames: Int, everyUS: Double, claimPercent: Int) throws {
    let stream = try encodeScaledScreen(width: width, height: height, frames: frames + 8, percent: percent)
    guard let config = stream.first?.config else { throw BenchError("no config on the first frame") }
    let coded = VTHEVCRegionEncoder.codedSize(width: width, height: height, percent: percent)
    // The three arms: VideoToolbox's decoder in each.
    let off = ViewerEngine(transport: NullTransport(), videoDecoderFactory: { BGRADecoder() },
                           extraVideoCaps: WireCaps.videoReducedHEVC)
    let on = ViewerEngine(transport: NullTransport(), videoDecoderFactory: { VTRegionDecoder() },
                          extraVideoCaps: WireCaps.videoReducedHEVC)
    let before = ViewerEngine(transport: NullTransport(), videoDecoderFactory: { VTRegionDecoder() },
                              extraVideoCaps: WireCaps.videoReducedHEVC)
    let grid = TileGrid(width: width, height: height)
    let offPresenter = SurfacePresenter(grid: grid)
    let onPresenter = SurfacePresenter(grid: grid)
    let beforePresenter = SurfacePresenter(grid: grid)
    beforePresenter.lumaUpscale = .bilinear
    for engine in [off, on, before] {
        let hello = ControlMessage.hello(ver: WireVersion.current, width: UInt16(width), height: UInt16(height),
                                         tileSize: 64, pixfmt: PixelFormat.bgra8sRGB, caps: 0)
        engine.handleControl(Data(hello.encoded()), nowUS: 0)
        guard let start = VideoMessage.start(region: 0, generation: 1, x: 0, y: 0, width: UInt16(width),
                                             height: UInt16(height), codec: VideoCodec.hevc, config: config).encodedForSend()
        else { throw BenchError("START didn't encode") }
        engine.handleVideo(Data(start), nowUS: 0)
    }
    for engine in [on, before] where engine.gpuCompositeState != .active {
        throw BenchError("the GPU composite isn't active: \(engine.gpuCompositeState)")
    }
    let claimed = UInt32(grid.count * claimPercent / 100)
    let claims: VideoClaims = claimPercent == 100 ? .all : .runs(claimed == 0 ? [] : [.init(start: 0, count: claimed)])
    let messages = try stream.enumerated().map { i, frame -> Data in
        guard let bytes = VideoMessage.frame(region: 0, generation: 1, seq: UInt32(10 + i), sync: frame.sync, captureUS: 0,
                                             claims: claims, data: frame.data).encodedForSend() else { throw BenchError("FRAME didn't encode") }
        return Data(bytes)
    }
    final class Landing: @unchecked Sendable {
        let signal = DispatchSemaphore(value: 0)
        var gpuUS: UInt64 = 0
        var landedUS = 0.0
        var shown = 0
    }
    var offSamples: [Sample] = [], onSamples: [Sample] = [], beforeSamples: [Sample] = []
    var offShown = 0
    var tick = clockUS(CLOCK_UPTIME_RAW)
    func pace() {
        guard everyUS > 0 else { return }
        tick += everyUS / 3
        let now = clockUS(CLOCK_UPTIME_RAW)
        if tick > now { usleep(useconds_t(tick - now)) } else { tick = now }
    }
    func runOff(_ message: Data) -> Sample {
        let before = AllocCounter.counts
        AllocCounter.arm()
        let (w0, t0, p0) = (clockUS(CLOCK_UPTIME_RAW), clockUS(CLOCK_THREAD_CPUTIME_ID), clockUS(CLOCK_PROCESS_CPUTIME_ID))
        off.handleVideo(message, nowUS: 0)
        let frame = offPresenter.blit(from: off)
        let (w1, t1, p1) = (clockUS(CLOCK_UPTIME_RAW), clockUS(CLOCK_THREAD_CPUTIME_ID), clockUS(CLOCK_PROCESS_CPUTIME_ID))
        AllocCounter.disarm()
        if frame != nil { offShown += 1 }
        // The CPU's copies: the frame into the overlay (the table's blit) and the tiles out of it.
        let copy = frame == nil ? 0 : Double(width * height * 4 + offPresenter.compositeStats.lastCPUCopyBytes)
        return Sample(queueUS: w1 - w0, readyUS: w1 - w0, threadUS: t1 - t0, processUS: p1 - p0, copyBytes: copy,
                      allocs: Double((AllocCounter.counts - before).allThreads))
    }
    func runOn(_ engine: ViewerEngine, _ presenter: SurfacePresenter, _ landing: Landing, _ message: Data) -> Sample {
        let landed: @Sendable (SurfacePresenter.Frame?) -> Void = { frame in
            landing.landedUS = clockUS(CLOCK_UPTIME_RAW)
            landing.gpuUS = frame?.gpuUS ?? 0
            if frame != nil { landing.shown += 1 }
            landing.signal.signal()
        }
        let before = AllocCounter.counts
        AllocCounter.arm()
        let (w0, t0, p0) = (clockUS(CLOCK_UPTIME_RAW), clockUS(CLOCK_THREAD_CPUTIME_ID), clockUS(CLOCK_PROCESS_CPUTIME_ID))
        engine.handleVideo(message, nowUS: 0)
        let started = presenter.present(from: engine, landed: landed)
        let (q1, t1) = (clockUS(CLOCK_UPTIME_RAW), clockUS(CLOCK_THREAD_CPUTIME_ID))
        if started { _ = landing.signal.wait(timeout: .now() + 5) }
        let p1 = clockUS(CLOCK_PROCESS_CPUTIME_ID)
        AllocCounter.disarm()
        let ready = started ? landing.landedUS : q1
        return Sample(queueUS: q1 - w0, readyUS: ready - w0, threadUS: t1 - t0, processUS: p1 - p0,
                      copyBytes: Double(presenter.compositeStats.lastCPUCopyBytes), gpuUS: Double(landing.gpuUS),
                      allocs: Double((AllocCounter.counts - before).allThreads))
    }
    let onLanding = Landing(), beforeLanding = Landing()
    for (i, message) in messages.enumerated() {
        var samples = [Sample](repeating: Sample(), count: 3)
        for k in 0..<3 {
            let arm = (i + k) % 3 // each arm first, second and third in turn
            pace()
            switch arm {
            case 0: samples[0] = runOff(message)
            case 1: samples[1] = runOn(before, beforePresenter, beforeLanding, message)
            default: samples[2] = runOn(on, onPresenter, onLanding, message)
            }
        }
        if i >= 8 { // the first few warm caches
            offSamples.append(samples[0]); beforeSamples.append(samples[1]); onSamples.append(samples[2])
        }
    }
    let stats = onPresenter.compositeStats, beforeStats = beforePresenter.compositeStats
    print("\(width)×\(height) at \(percent) % (coded \(coded.width)×\(coded.height), "
          + "\(stream.reduce(0) { $0 + $1.data.count } / stream.count / 1024) KB a frame; shown off \(offShown), "
          + "on bilinear \(beforeLanding.shown), on \(onLanding.shown); on: \(stats.gpuPresents) GPU presents "
          + "(\(stats.scaledTiles > 0 ? "scaled kernel" : "full-scale kernel")), \(stats.cpuPresents) CPU, "
          + "\(stats.fallbacks + beforeStats.fallbacks) fallbacks):")
    print(summary("off: '32BGRA' → overlay → blit", offSamples))
    print(summary("on, bilinear luma", beforeSamples))
    print(summary("on: clamped Catmull-Rom luma", onSamples))
}

/// A synthetic screen (gradients under dense text-like strokes, a box of noise moving across it),
/// coded by the Host's encoder at `percent` each way.
private func encodeScaledScreen(width: Int, height: Int, frames: Int, percent: Int)
    throws -> [(data: [UInt8], sync: Bool, config: [UInt8]?)] {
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
    let queue = DispatchQueue(label: "gpucomposite.encode")
    let encoder = VTHEVCRegionEncoder(callbackQueue: queue)
    encoder.setMotionScale(percent)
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
