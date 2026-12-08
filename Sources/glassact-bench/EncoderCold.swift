// encodercold — the Host's hardware HEVC encoder (`VTHEVCRegionEncoder`) coding its first frame after
// an idle spell (darko-display Wave 11.5: a click under a live but idle region took 48–74 ms live).
// For each region size, idle gap and case, a trial hands the case's encoder `--warm` frames of motion
// (a moving noise box over a synthetic screen) at 60 Hz as the engine does — capture-time stamps, up
// to `maxPendingFrames` waiting — and waits for them all; then the case's end of motion, then `--gap`
// ms with no frame to the encoder, then the measured frame: a click (a 240×48 button toggled), alone
// in the encoder, timed through its stages (`VTEncodeStageProbe`):
// - live: the session stays up; the click is its next frame, not forced (the live region's case);
// - liveidr: the same, forced to an IDR (a sync request or a re-sharpen landing on the click);
// - liverate: live, with a bitrate change just before it (`setBitrateCap`, as the engine's rate
//   controller may make on its first submit after a quiet spell), queued on VideoToolbox's queue
//   ahead of the encode;
// - restart: the stream parks as the motion ends (`parkStream`); after the gap `restartStream` and
//   a forced IDR (a region re-formed with `videoSessionReuse`, Wave 10B);
// - fresh: the session is stopped as the motion ends; after the gap a new encoder `start`s and codes
//   a forced IDR (a region re-formed with a new encoder).
// `--warm 0`: no motion, so a live case's clicks come a gap apart, one after another (the live click
// probe's cadence). Stages, each the click's own: start (session made, `start`, or `restartStream`;
// the bitrate change for liverate), buffer (the pool's pixel buffer), copy (the region into it), queue
// (waiting on VideoToolbox's queue: property sets ahead of the encode), call
// (`VTCompressionSessionEncodeFrame`), out (the call's start to the output handler: VideoToolbox and
// the media engine coding it), hop (to the engine's queue), total (start's start to delivery).
// "new buf": trials whose pool buffer was one the pool hadn't handed out before (it allocated).
// Trials run gap by gap, the cases in turn, the order rotating each repetition; nothing else is
// encoded meanwhile.
import CoreVideo
import Foundation
import GlassActCore
import GlassActWire

let encoderColdCommand = Command(
    name: "encodercold",
    summary: "the hardware HEVC encoder's first frame after idle: live, restarted and fresh sessions (Wave 11.5)",
    flags: [
        .string("sizes", "<WxH,…>", "region sizes, even (default 3840x2160,1920x1080)"),
        .string("gaps", "<ms,…>", "idle gaps before the measured frame (default 0,500,2000,10000)"),
        .int("reps", "<n>", 1...10_000, "trials per size, gap and case (default 16)"),
        .string("cases", "<c,…>", "of live, liveidr, liverate, restart, fresh (default live,liveidr,restart,fresh)"),
        .int("warm", "<n>", 0...600, "frames of motion at 60 Hz before each idle gap (default 6; 0: none, so a live case's clicks come a gap apart, the live click probe's cadence)"),
        .string("pool-age", "<s>", "the pixel-buffer pool's maximum buffer age, seconds (default: CoreVideo's, 1 s)"),
        .int("expected-fps", "<n>", 1...240, "kVTCompressionPropertyKey_ExpectedFrameRate at start (default: none, the product's)"),
        .bool("idle-stamps", "the engine's stamps after an idle spell (`VideoIdleStamps`, Wave 11.5's `videoIdleStamps`): a frame not forced 200 ms or more after the last is stamped a frame on"),
        .bool("psnr", "decode every frame (VideoToolbox, BGRA) and score the click's frame against its source, whole and inside the button (PSNR, dB); decoding perturbs the timings: a quality run, not a timing one"),
        .bool("low-latency", "experiment: VideoToolbox's low-latency rate control (rejected for the product: it overshoots)"),
        .int("pts-gap-cap", "<ms>", 1...60_000, "the stamp-gap cap (`setPTSGapCap`; the product's on a roomy link: 70); default none"),
        .string("csv", "<file>", "every trial's stages (ms), a row each"),
    ],
    notes: """
    Times are ms, p50 / p95 / max over the repetitions. A whole run takes about
    reps × sizes × cases × (sum of gaps + warm/60 s); the defaults, about 30 minutes.
    Nothing else should use the media engine meanwhile (a screen recording, a call).
    """,
    validate: { opts in _ = try EncoderColdPlan(opts) },
    run: { opts in try runEncoderCold(EncoderColdPlan(opts), csvPath: opts.string("csv")) })

enum ColdCase: String, CaseIterable {
    case live, liveidr, liverate, restart, fresh
    var forced: Bool { self == .liveidr || self == .restart || self == .fresh }
}

/// `encodercold`'s command line, checked as it parses.
struct EncoderColdPlan {
    var sizes: [(width: Int, height: Int)]
    var gaps: [Int]
    var cases: [ColdCase]
    var reps: Int
    var warm: Int
    var poolAge: Double?
    var ptsGapCapUS: UInt64?
    var expectedFPS: Int?
    var lowLatency = false
    var idleStamps = false
    var psnr = false

    init(_ opts: Options) throws {
        func list<T>(_ flag: String, _ fallback: String, what: String, _ parse: (Substring) -> T?) throws -> [T] {
            let text = opts.string(flag) ?? fallback
            let items = text.split(separator: ",", omittingEmptySubsequences: false).map(parse)
            guard !items.isEmpty, items.allSatisfy({ $0 != nil }) else {
                throw UsageError(message: "--\(flag) expects \(what), got '\(text)'", command: opts.command)
            }
            return items.compactMap { $0 }
        }
        sizes = try list("sizes", "3840x2160,1920x1080", what: "WxH sizes, even, at least 256 each way") { item in
            let p = item.split(separator: "x", omittingEmptySubsequences: false).map { Int($0) }
            guard p.count == 2, let w = p[0], let h = p[1], w >= 256, h >= 256, w % 2 == 0, h % 2 == 0 else { return nil }
            return (w, h)
        }
        gaps = try list("gaps", "0,500,2000,10000", what: "ms, 0 or more") { Int($0).flatMap { $0 >= 0 ? $0 : nil } }
        cases = try list("cases", "live,liveidr,restart,fresh",
                         what: ColdCase.allCases.map(\.rawValue).joined(separator: ", ")) { ColdCase(rawValue: String($0)) }
        reps = opts.int("reps", 16)
        warm = opts.int("warm", 6)
        if let text = opts.string("pool-age") {
            guard let s = Double(text), s >= 0, s.isFinite else {
                throw UsageError(message: "--pool-age expects seconds, got '\(text)'", command: opts.command)
            }
            poolAge = s
        }
        ptsGapCapUS = opts.has("pts-gap-cap") ? UInt64(opts.int("pts-gap-cap", 70)) * 1000 : nil
        expectedFPS = opts.has("expected-fps") ? opts.int("expected-fps", 60) : nil
        lowLatency = opts.has("low-latency")
        idleStamps = opts.has("idle-stamps")
        psnr = opts.has("psnr")
    }
}

private struct ColdSample {
    var startMS = 0.0, bufferMS = 0.0, copyMS = 0.0, queueMS = 0.0, callMS = 0.0, outMS = 0.0, hopMS = 0.0
    var totalMS = 0.0
    /// The motion's frames before the gap: the median of their submit → delivery (pipelined, as the
    /// engine hands them over).
    var motionMS = 0.0
    var newBuffer = false
    var bytes = 0
    var sync = false
    /// `restartStream` refused (a new encoder instead, as the engine makes one).
    var refused = false
    /// `--psnr`: the click's frame as decoded against its source, whole and inside the button (dB).
    var psnrWhole = 0.0, psnrButton = 0.0
}

/// The encoder's deliveries, in order, for the trial thread (`onFrame` pushes them on the engine's
/// queue).
private final class Deliveries: @unchecked Sendable {
    struct Frame {
        var atNS: UInt64
        var data: [UInt8]
        var sync: Bool
        var config: [UInt8]?
    }
    private let signal = DispatchSemaphore(value: 0)
    private let lock = NSLock()
    private var frames: [Frame] = []

    func push(_ frame: Frame) {
        lock.lock()
        frames.append(frame)
        lock.unlock()
        signal.signal()
    }

    /// The oldest delivery not yet taken, waited for up to 5 s.
    func pop() -> Frame? {
        guard signal.wait(timeout: .now() + 5) == .success else { return nil }
        lock.lock()
        defer { lock.unlock() }
        return frames.removeFirst()
    }
}

/// One case's encoder across its trials (`queue`: the engine's, where every encoder call runs).
private final class ColdSlot {
    let kind: ColdCase
    var encoder: VTHEVCRegionEncoder?
    var seenSurfaces = Set<UInt32>()
    let probe = VTEncodeStageProbe()
    /// The stamps its encoders get (capture time unless `--idle-stamps`), as the engine keeps them.
    var stamps = VideoIdleStamps()
    /// `--psnr`: VideoToolbox's decoder, fed every frame its encoders deliver.
    var decoder: VTRegionDecoder?
    init(kind: ColdCase) { self.kind = kind }
}

private func nowNS() -> UInt64 { clock_gettime_nsec_np(CLOCK_UPTIME_RAW) }

private func ms(_ from: UInt64, _ to: UInt64) -> Double {
    from == 0 || to == 0 || to < from ? 0 : Double(to - from) / 1e6
}

private func loadLine() -> String {
    var load = [Double](repeating: 0, count: 3)
    guard getloadavg(&load, 3) == 3 else { return "load ?" }
    return String(format: "load %.2f %.2f %.2f", load[0], load[1], load[2])
}

private func runEncoderCold(_ plan: EncoderColdPlan, csvPath: String?) throws {
    var csv = "size,gap_ms,case,rep,start,buffer,copy,queue,call,out,hop,total,new_buffer,bytes,sync,refused,psnr_whole,psnr_button,motion\n"
    print("encodercold: \(coldCPUName()) · macOS \(ProcessInfo.processInfo.operatingSystemVersionString) · \(loadLine())"
          + " · \(plan.reps) reps · \(plan.warm) frames of motion at 60 Hz before each gap"
          + (plan.poolAge.map { String(format: " · pool buffer age %.1f s", $0) } ?? " · pool buffer age: CoreVideo's")
          + (plan.ptsGapCapUS.map { " · stamp gap capped at \($0 / 1000) ms" } ?? " · capture-time stamps")
          + (plan.expectedFPS.map { " · expected frame rate \($0)" } ?? "")
          + (plan.lowLatency ? " · low-latency rate control" : "")
          + (plan.idleStamps ? " · stamps after an idle spell a frame on" : ""))
    for (width, height) in plan.sizes {
        let rows = try runSize(width: width, height: height, plan: plan, csv: &csv)
        print("\n\(width)×\(height) (\(loadLine())) — ms, p50 / p95 / max")
        print("  " + pad("gap", 7) + pad("case", 10) + ["total", "start", "buffer", "copy", "queue", "call", "out", "hop", "motion"]
            .map { pad($0, 23) }.joined() + "new buf  bytes p50 / p95")
        for gap in plan.gaps {
            for kind in plan.cases {
                guard let samples = rows[ColdKey(gap: gap, kind: kind)], !samples.isEmpty else { continue }
                func col(_ f: (ColdSample) -> Double) -> String {
                    let v = samples.map(f).sorted()
                    return pad(String(format: "%.2f / %.2f / %.2f", percentile(v, 0.5), percentile(v, 0.95), v.last ?? 0), 23)
                }
                let bytes = samples.map { Double($0.bytes) }.sorted()
                let refused = samples.filter(\.refused).count
                print("  " + pad("\(gap)", 7) + pad(kind.rawValue, 10) + col(\.totalMS) + col(\.startMS) + col(\.bufferMS)
                      + col(\.copyMS) + col(\.queueMS) + col(\.callMS) + col(\.outMS) + col(\.hopMS) + col(\.motionMS)
                      + pad("\(samples.filter(\.newBuffer).count)/\(samples.count)", 9)
                      + formatBytes(Int(percentile(bytes, 0.5))) + " / " + formatBytes(Int(percentile(bytes, 0.95)))
                      + (refused > 0 ? " · \(refused) restarts refused" : "")
                      + (plan.psnr ? String(format: " · PSNR p50 %.2f dB whole, %.2f button",
                                            percentile(samples.map(\.psnrWhole).sorted(), 0.5),
                                            percentile(samples.map(\.psnrButton).sorted(), 0.5)) : ""))
            }
        }
    }
    print("\n\(loadLine())")
    if let csvPath {
        try csv.write(toFile: csvPath, atomically: true, encoding: .utf8)
        print("wrote \(csvPath)")
    }
}

private struct ColdKey: Hashable {
    let gap: Int
    let kind: ColdCase
}

private func coldCPUName() -> String {
    var size = 0
    sysctlbyname("machdep.cpu.brand_string", nil, &size, nil, 0)
    var bytes = [CChar](repeating: 0, count: max(1, size))
    sysctlbyname("machdep.cpu.brand_string", &bytes, &size, nil, 0)
    return String(decoding: bytes.prefix { $0 != 0 }.map { UInt8(bitPattern: $0) }, as: UTF8.self)
}

private func runSize(width: Int, height: Int, plan: EncoderColdPlan, csv: inout String) throws -> [ColdKey: [ColdSample]] {
    let (gaps, reps, warm, poolAge, ptsGapCapUS) = (plan.gaps, plan.reps, plan.warm, plan.poolAge, plan.ptsGapCapUS)
    let queue = DispatchQueue(label: "encodercold.engine", qos: .userInteractive)
    let deliveries = Deliveries()
    // The screen: gradients under text-like strokes (`yuvconvert`'s), a noise box that moves while
    // the region is in motion, and a button the click toggles.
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
    var rng = BenchRNG(seed: 0xC01D)
    let boxW = min(640, width / 4), boxH = min(480, height / 4)
    let boxY = height / 5
    var motionStep = 0
    func moveBox() {
        let bx = motionStep * 24 % max(1, width - boxW)
        motionStep += 1
        for y in boxY..<(boxY + boxH) {
            for x in bx..<(bx + boxW) {
                let o = (y * width + x) * 4, r = rng.next()
                (frame[o], frame[o + 1], frame[o + 2]) = (UInt8(truncatingIfNeeded: r), UInt8(truncatingIfNeeded: r >> 8),
                                                          UInt8(truncatingIfNeeded: r >> 16))
            }
        }
    }
    var pressed = false
    let button = (x: width * 3 / 5, y: height * 3 / 4, w: 240, h: 48)
    func click() {
        pressed.toggle()
        let (bx, by) = (button.x, button.y)
        for y in by..<(by + 48) {
            for x in bx..<(bx + 240) {
                let o = (y * width + x) * 4
                (frame[o], frame[o + 1], frame[o + 2]) = pressed ? (200, 120, 40) : (230, 230, 230)
            }
        }
    }

    func makeEncoder(_ slot: ColdSlot) -> VTHEVCRegionEncoder {
        let encoder = VTHEVCRegionEncoder(callbackQueue: queue, lowLatency: plan.lowLatency)
        encoder.stageProbe = slot.probe
        encoder.poolMaxBufferAge = poolAge
        encoder.setPTSGapCap(ptsGapCapUS)
        encoder.expectedFrameRate = plan.expectedFPS
        slot.seenSurfaces.removeAll()
        return encoder
    }
    let onFrame: ([UInt8], Bool, [UInt8]?) -> Void = { data, sync, config in
        deliveries.push(.init(atNS: nowNS(), data: data, sync: sync, config: config))
    }
    func start(_ encoder: VTHEVCRegionEncoder) throws {
        let ok = queue.sync { encoder.start(width: width, height: height, onFrame: onFrame) }
        guard ok else { throw BenchError("the HEVC encoder didn't start at \(width)×\(height)") }
    }
    /// `--psnr`: the delivered frame through the slot's decoder (a new one on a stream's parameter
    /// sets), scored against `frame` into `lastPSNR`.
    var lastPSNR = (whole: 0.0, button: 0.0)
    func decodeDelivered(_ delivery: Deliveries.Frame, _ slot: ColdSlot) throws {
        if let config = delivery.config {
            slot.decoder?.stop()
            let decoder = VTRegionDecoder(nativeYUV: false)
            guard decoder.start(codec: VideoCodec.hevc, config: config, width: width, height: height) else {
                throw BenchError("the HEVC decoder didn't start")
            }
            slot.decoder = decoder
        }
        var scored = false
        slot.decoder?.decode(delivery.data, sync: delivery.sync) { pixels, stride in
            lastPSNR = frame.withUnsafeBytes { source in
                (psnr(pixels, stride, source, width * 4, (0, 0, width, height)),
                 psnr(pixels, stride, source, width * 4, button))
            }
            scored = true
        }
        guard scored else { throw BenchError("a frame didn't decode") }
    }
    /// One frame to `encoder`, stamped with its capture time (now) as the engine stamps it; its pool
    /// buffer noted as seen.
    func submit(_ encoder: VTHEVCRegionEncoder, _ slot: ColdSlot, forceSync: Bool) {
        let timeUS = slot.stamps.stamp(captureUS: nowNS() / 1000, mayEndSpell: plan.idleStamps && !forceSync).stampUS
        frame.withUnsafeBytes { bytes in
            nonisolated(unsafe) let bytes = bytes
            queue.sync { encoder.encode(bgra: bytes, forceSync: forceSync, timeUS: timeUS) }
        }
        slot.seenSurfaces.insert(slot.probe.stamps.surfaceID)
    }
    /// The oldest frame not yet collected (through the decoder with `--psnr`).
    func collect(_ slot: ColdSlot) throws -> Deliveries.Frame {
        guard let delivery = deliveries.pop() else { throw BenchError("the encoder stalled (\(width)×\(height))") }
        guard !delivery.data.isEmpty else { throw BenchError("an encode failed (\(width)×\(height))") }
        if plan.psnr { try decodeDelivered(delivery, slot) }
        return delivery
    }
    func encodeAndWait(_ encoder: VTHEVCRegionEncoder, _ slot: ColdSlot, forceSync: Bool) throws -> Deliveries.Frame {
        submit(encoder, slot, forceSync: forceSync)
        return try collect(slot)
    }

    let slots = plan.cases.map { ColdSlot(kind: $0) }
    var rows: [ColdKey: [ColdSample]] = [:]
    defer {
        queue.sync { for slot in slots { slot.encoder?.stop() } }
        for slot in slots { slot.decoder?.stop() }
    }
    for rep in 0..<reps {
        for gi in gaps.indices {
            let gap = gaps[(gi + rep) % gaps.count]
            for ci in slots.indices {
                let slot = slots[(ci + rep) % slots.count]
                // Motion: the case's encoder gets `warm` frames at 60 Hz, as the engine hands them over
                // (capture-time stamps, up to `maxPendingFrames` waiting), all delivered before the gap.
                if slot.encoder == nil {
                    let encoder = makeEncoder(slot)
                    try start(encoder)
                    slot.encoder = encoder
                    moveBox()
                    _ = try encodeAndWait(encoder, slot, forceSync: true)
                }
                guard let warmEncoder = slot.encoder else { continue }
                var tick = nowNS()
                var pending = 0
                var submittedNS: [UInt64] = [], motionMS: [Double] = []
                for _ in 0..<warm {
                    if pending >= warmEncoder.maxPendingFrames {
                        motionMS.append(ms(submittedNS[motionMS.count], try collect(slot).atNS))
                        pending -= 1
                    }
                    moveBox()
                    submittedNS.append(nowNS())
                    submit(warmEncoder, slot, forceSync: false)
                    pending += 1
                    tick += 16_666_667
                    let now = nowNS()
                    if tick > now { usleep(UInt32((tick - now) / 1000)) }
                }
                while pending > 0 {
                    motionMS.append(ms(submittedNS[motionMS.count], try collect(slot).atNS))
                    pending -= 1
                }
                // The motion ends.
                switch slot.kind {
                case .live, .liveidr, .liverate: break
                case .restart: queue.sync { warmEncoder.parkStream() }
                case .fresh:
                    queue.sync { warmEncoder.stop() }
                    slot.encoder = nil
                }
                if gap > 0 { usleep(UInt32(gap) * 1000) }
                // The measured frame.
                var sample = ColdSample()
                let t0 = nowNS()
                var encoder = warmEncoder
                switch slot.kind {
                case .live, .liveidr: break
                case .liverate:
                    // A cap that moves the target either way past `applyBitrate`'s thresholds.
                    let cap = rep % 2 == 0 ? min(VTHEVCRegionEncoder.defaultBitrateCeiling, max(2_000_000, width * height * 12)) * 3 / 5 : nil
                    queue.sync { warmEncoder.setBitrateCap(cap) }
                case .restart:
                    let restarted = queue.sync {
                        let ok = warmEncoder.restartStream(onFrame: onFrame)
                        if ok { warmEncoder.setPTSGapCap(ptsGapCapUS) }  // (a restart clears it; the engine sets it again)
                        return ok
                    }
                    if !restarted {
                        sample.refused = true
                        queue.sync { warmEncoder.stop() }
                        encoder = makeEncoder(slot)
                        try start(encoder)
                        slot.encoder = encoder
                    }
                case .fresh:
                    encoder = makeEncoder(slot)
                    try start(encoder)
                    slot.encoder = encoder
                }
                let t1 = nowNS()
                click()
                let seen = slot.seenSurfaces
                let delivery = try encodeAndWait(encoder, slot, forceSync: slot.kind.forced)
                let s = slot.probe.stamps
                sample.startMS = ms(t0, t1)
                sample.bufferMS = ms(s.entered, s.buffered)
                sample.copyMS = ms(s.buffered, s.copied)
                sample.queueMS = ms(s.copied, s.dequeued)
                sample.callMS = ms(s.dequeued, s.encodeReturned)
                sample.outMS = ms(s.dequeued, s.output)
                sample.hopMS = ms(s.output, delivery.atNS)
                sample.totalMS = ms(t0, delivery.atNS)
                sample.motionMS = percentile(motionMS.sorted(), 0.5)
                sample.newBuffer = !seen.contains(s.surfaceID)
                sample.bytes = delivery.data.count
                sample.sync = delivery.sync
                (sample.psnrWhole, sample.psnrButton) = lastPSNR
                rows[ColdKey(gap: gap, kind: slot.kind), default: []].append(sample)
                csv += "\(width)x\(height),\(gap),\(slot.kind.rawValue),\(rep),"
                    + [sample.startMS, sample.bufferMS, sample.copyMS, sample.queueMS, sample.callMS, sample.outMS,
                       sample.hopMS, sample.totalMS].map { String(format: "%.3f", $0) }.joined(separator: ",")
                    + ",\(sample.newBuffer ? 1 : 0),\(sample.bytes),\(sample.sync ? 1 : 0),\(sample.refused ? 1 : 0)"
                    + String(format: ",%.2f,%.2f,%.3f\n", sample.psnrWhole, sample.psnrButton, sample.motionMS)
            }
        }
        FileHandle.standardError.write(Data("  \(width)×\(height): rep \(rep + 1)/\(reps)\n".utf8))
    }
    return rows
}

/// PSNR over B, G and R of `rect` in `a` against `b` (BGRA rows); 99 when identical.
private func psnr(_ a: UnsafeRawBufferPointer, _ aStride: Int, _ b: UnsafeRawBufferPointer, _ bStride: Int,
                  _ rect: (x: Int, y: Int, w: Int, h: Int)) -> Double {
    var sum: UInt64 = 0
    for y in rect.y..<(rect.y + rect.h) {
        let ra = a.baseAddress!.advanced(by: y * aStride).assumingMemoryBound(to: UInt8.self)
        let rb = b.baseAddress!.advanced(by: y * bStride).assumingMemoryBound(to: UInt8.self)
        for x in rect.x..<(rect.x + rect.w) {
            for c in 0..<3 {
                let d = Int(ra[x * 4 + c]) - Int(rb[x * 4 + c])
                sum &+= UInt64(d * d)
            }
        }
    }
    guard sum > 0 else { return 99 }
    let mse = Double(sum) / Double(rect.w * rect.h * 3)
    return 10 * log10(255 * 255 / mse)
}
