// replay --mode loop with a real codec: what the video layer delivered. Each submitted frame's
// encode latency (real time, submit to delivery), its glass-to-glass in virtual time (submit to
// the Viewer's decode: link and queueing, not the encode, which the loop waits for), the rate
// against the target, and the quality of the frames the Viewer decoded against the pictures the
// Host submitted (BT.601 luma at half size: PSNR and SSIM on 8x8 blocks), every --score-every'th
// frame. The same for every codec: the encoder wrapper (BenchPipelinedEncoder) and the decoder
// wrapper (ScoringDecoder) meet on the frame's bytes.
import Foundation
import GlassActCore
import QuartzCore

final class ReplayVideoScore {
    /// Virtual now (the link's clock).
    var now: () -> UInt64 = { 0 }
    /// Score every nth submitted frame (0: none).
    var scoreEvery = 4
    /// `--score-rgb-every`: score every nth submitted frame in colour too (0: none): RGB PSNR, and
    /// with `ssimu2` SSIMULACRA2 (after the run).
    var rgbEvery = 0
    var ssimu2: SSIMULACRA2Scorer?
    private(set) var rgbPSNRs: [Double] = []
    private var ssimu2Pairs = 0
    private struct Submitted {
        var virtualUS: UInt64
        var luma: [UInt8]?
        var w = 0, h = 0
        /// `rgbEvery`'s: the submitted picture (tight BGRA)
        var bgra: [UInt8]?
    }
    /// Frames delivered by the encoder and not yet decoded, by their bytes' hash.
    private var byHash: [UInt64: Submitted] = [:]
    private var order: [UInt64] = []
    /// The submit being delivered: its virtual time and luma (one at a time: the loop drains each).
    private var pendingSubmits: [Submitted] = []
    private(set) var submits = 0
    /// Every frame the encoder delivered that the Viewer hasn't decoded, by its bytes' hash (a
    /// count; no pixels, no cap — unlike `byHash`, which keeps the latest 240 for the g2g): what
    /// `framesSummary` counts shown and never shown by.
    private var undecoded: [UInt64: Int] = [:]
    /// Submits whose delivery was empty (a failed encode), or that the encoder's stop dropped.
    private(set) var failedEncodes = 0, droppedAtStop = 0
    /// Frames delivered with bytes, and those the Viewer then decoded (each submit once).
    private(set) var encodedFrames = 0, shownFrames = 0
    private(set) var encodeLatencies: [Double] = []
    private(set) var g2g: [Double] = []
    private(set) var psnrs: [Double] = []
    private(set) var ssims: [Double] = []
    private(set) var decoderName = "-"
    /// Mean of the target (`AOMRegionEncoder.target`, the ladder under the link cap, before an AV1
    /// encoder's share) at each submit, bits/s.
    private var targetSum = 0.0, targetCount = 0
    var meanTarget: Double { targetCount == 0 ? 0 : targetSum / Double(targetCount) }
    /// The first and last submit (virtual).
    private(set) var firstSubmitUS: UInt64?, lastSubmitUS: UInt64 = 0

    func submitted(bgra: UnsafeRawBufferPointer, width: Int, height: Int, timeUS: UInt64, target: Int) {
        var s = Submitted(virtualUS: now())
        if scoreEvery > 0 && submits % scoreEvery == 0 {
            (s.luma, s.w, s.h) = (Self.halfLuma(bgra, width: width, height: height, bytesPerRow: width * 4), width / 2, height / 2)
        }
        if rgbEvery > 0 && submits % rgbEvery == 0 {
            (s.bgra, s.w, s.h) = (Array(bgra.prefix(width * height * 4)), width / 2, height / 2)
        }
        submits += 1
        pendingSubmits.append(s)
        targetSum += Double(target)
        targetCount += 1
        if firstSubmitUS == nil { firstSubmitUS = s.virtualUS }
        lastSubmitUS = s.virtualUS
    }

    func delivered(_ data: [UInt8], latency: Double) {
        guard !pendingSubmits.isEmpty else { return }
        let s = pendingSubmits.removeFirst()
        guard !data.isEmpty else {
            failedEncodes += 1
            return
        }
        encodeLatencies.append(latency)
        let h = Self.hash(data)
        encodedFrames += 1
        undecoded[h, default: 0] += 1
        byHash[h] = s
        order.append(h)
        if order.count > 240 { byHash[order.removeFirst()] = nil }
    }

    func dropped() {
        guard !pendingSubmits.isEmpty else { return }
        pendingSubmits.removeFirst()
        droppedAtStop += 1
    }

    /// Submitted frames, how many the Viewer showed and how many it never did:
    ///
    ///     video frames: submitted <n> · shown <n> (timed <n>) · never shown <n> (failed encodes <n>, dropped at stop <n>, never delivered <n>, encoded but never decoded <n>)
    ///
    /// Shown: a submit whose frame the Viewer decoded; timed: those in the g2g (`byHash` keeps the
    /// latest 240 delivered, so one decoded later than that is shown but not timed). Never shown =
    /// submitted − shown: failed encodes (an empty delivery), submits the encoder's stop dropped,
    /// submits never delivered (an encoder the pipeline gave up on), and frames encoded that the
    /// Viewer never decoded (lost with a reset stream, refused, or still on the way at the end).
    /// Real codecs only (the mock isn't scored).
    var framesSummary: String {
        "  video frames: submitted \(submits) · shown \(shownFrames) (timed \(g2g.count)) · never shown \(submits - shownFrames) "
            + "(failed encodes \(failedEncodes), dropped at stop \(droppedAtStop), never delivered \(pendingSubmits.count), "
            + "encoded but never decoded \(encodedFrames - shownFrames))"
    }

    /// Each frame the Viewer decoded: when it was submitted and when decoded (virtual).
    private var shown: [(submitUS: UInt64, decodeUS: UInt64)] = []

    /// Frame → shown: for each capture fed while a region was live (`fedUS`, virtual), how long
    /// until the Viewer decoded a frame submitted at or after it — the next one the encoder got,
    /// whichever frames the send gate skipped in between. The g2g covers submitted frames only.
    /// Nil where none followed.
    func updateLatencies(fedUS: [UInt64]) -> [Double?] {
        let byShown = shown.sorted { $0.submitUS < $1.submitUS }
        var earliest = [UInt64](repeating: .max, count: byShown.count + 1)
        for i in stride(from: byShown.count - 1, through: 0, by: -1) { earliest[i] = min(earliest[i + 1], byShown[i].decodeUS) }
        return fedUS.map { t in
            var lo = 0, hi = byShown.count
            while lo < hi { let m = (lo + hi) / 2; if byShown[m].submitUS < t { lo = m + 1 } else { hi = m } }
            return earliest[lo] == .max ? nil : Double(earliest[lo] &- t) / 1000
        }
    }

    /// Each frame the Viewer's decoder showed: its time in the decoder (real, ns; without the blit
    /// and the scoring its pixels go to), and whether it was a sync frame.
    private(set) var decodeTimes: [(ns: UInt64, sync: Bool)] = []

    func decodeTime(_ ns: UInt64, sync: Bool) { decodeTimes.append((ns, sync)) }

    var decodeTimeSummary: String {
        func line(_ v: [UInt64]) -> String {
            guard !v.isEmpty else { return "-" }
            let s = v.sorted(), ms = { (x: UInt64) in Double(x) / 1e6 }
            let mean = ms(s.reduce(0, +)) / Double(s.count)
            return String(format: "n %d, mean %.2f, p50 %.2f, p90 %.2f, max %.2f ms", s.count, mean,
                          ms(s[s.count / 2]), ms(s[min(s.count - 1, s.count * 9 / 10)]), ms(s.last!))
        }
        return "  decode (\(decoderName), real, without the blit): key frames " + line(decodeTimes.filter(\.sync).map(\.ns))
            + " · inter " + line(decodeTimes.filter { !$0.sync }.map(\.ns))
    }

    func decoded(_ data: [UInt8], pixels: UnsafeRawBufferPointer?, bytesPerRow: Int, decoder: String) {
        decoderName = decoder
        let h = Self.hash(data)
        if let n = undecoded[h] {
            shownFrames += 1
            undecoded[h] = n > 1 ? n - 1 : nil
        }
        guard let s = byHash.removeValue(forKey: h) else { return }
        g2g.append(Double(now() &- s.virtualUS) / 1000)
        shown.append((s.virtualUS, now()))
        if var ref = s.bgra, let pixels { rgbScore(&ref, pixels, width: 2 * s.w, height: 2 * s.h, bytesPerRow: bytesPerRow) }
        guard let luma = s.luma, let pixels else { return }
        let got = Self.halfLuma(pixels, width: s.w * 2, height: s.h * 2, bytesPerRow: bytesPerRow)
        let (p, q) = Self.psnrSSIM(luma, got, width: s.w, height: s.h)
        psnrs.append(p)
        ssims.append(q)
    }

    /// A shown picture (`pixels`, BGRA at `bytesPerRow`) against the submitted one (`ref`, tight):
    /// PSNR over R, G and B, and the pair for SSIMULACRA2.
    private func rgbScore(_ ref: inout [UInt8], _ pixels: UnsafeRawBufferPointer, width: Int, height: Int, bytesPerRow: Int) {
        var shown = [UInt8](repeating: 0, count: width * height * 4)
        var sse = 0
        let src = pixels.bindMemory(to: UInt8.self)
        ref.withUnsafeBufferPointer { r in
            shown.withUnsafeMutableBufferPointer { d in
                for y in 0..<height {
                    var row = 0
                    for x in 0..<width {
                        let (o, t) = (y * bytesPerRow + 4 * x, (y * width + x) * 4)
                        for c in 0..<3 {
                            let diff = Int(src[o + c]) - Int(r[t + c])
                            row += diff * diff
                            d[t + c] = src[o + c]
                        }
                        d[t + 3] = 255
                    }
                    sse += row
                }
            }
        }
        let mse = Double(sse) / Double(3 * width * height)
        rgbPSNRs.append(mse == 0 ? 100 : 10 * log10(255 * 255 / mse))
        if let ssimu2 {
            ref.withUnsafeMutableBytes { r in
                shown.withUnsafeMutableBytes { d in
                    if (try? ssimu2.add(reference: r, distorted: d, width: width, height: height)) != nil { ssimu2Pairs += 1 }
                }
            }
        }
    }

    /// The colour scores (`rgbEvery`): RGB PSNR, and SSIMULACRA2 of the same frames (scored now).
    func rgbSummary() -> String {
        let fin = rgbPSNRs.filter(\.isFinite)
        var line = String(format: "  colour score: %d frames shown scored (every %dth submitted) · RGB PSNR mean %.2f dB p10 %.2f",
                          rgbPSNRs.count, rgbEvery, fin.isEmpty ? .nan : fin.reduce(0, +) / Double(fin.count), Self.percentile(fin, 0.1))
        if let ssimu2 {
            do {
                let s = try ssimu2.scoreAll().filter(\.isFinite)
                line += String(format: " · SSIMULACRA2 mean %.2f p10 %.2f min %.2f (n %d)", s.isEmpty ? .nan : s.reduce(0, +) / Double(s.count),
                               Self.percentile(s, 0.1), s.min() ?? .nan, s.count)
            } catch {
                line += " · SSIMULACRA2 failed: \(error)"
            }
        }
        return line
    }

    static func hash(_ data: [UInt8]) -> UInt64 {
        var h: UInt64 = 0xcbf2_9ce4_8422_2325
        data.withUnsafeBufferPointer { b in for x in b { h = (h ^ UInt64(x)) &* 0x100_0000_01b3 } }
        return h &+ UInt64(data.count)
    }

    /// BT.601 luma of 2x2 averages.
    static func halfLuma(_ bgra: UnsafeRawBufferPointer, width: Int, height: Int, bytesPerRow: Int) -> [UInt8] {
        let w = width / 2, h = height / 2
        return [UInt8](unsafeUninitializedCapacity: w * h) { out, n in
            let src = bgra.bindMemory(to: UInt8.self)
            for y in 0..<h {
                let r0 = 2 * y * bytesPerRow, r1 = r0 + bytesPerRow
                for x in 0..<w {
                    @inline(__always) func luma(_ o: Int) -> Int {
                        25 * Int(src[o]) + 129 * Int(src[o + 1]) + 66 * Int(src[o + 2])
                    }
                    let acc = luma(r0 + 8 * x) + luma(r0 + 8 * x + 4) + luma(r1 + 8 * x) + luma(r1 + 8 * x + 4)
                    out[y * w + x] = UInt8(min(255, (acc / 4 + 128) >> 8 + 16))
                }
            }
            n = w * h
        }
    }

    /// PSNR and mean SSIM on 8x8 blocks.
    static func psnrSSIM(_ a: [UInt8], _ b: [UInt8], width: Int, height: Int) -> (Double, Double) {
        var sse = 0.0
        for i in a.indices { let d = Double(Int(a[i]) - Int(b[i])); sse += d * d }
        let mse = sse / Double(a.count)
        let psnr = mse == 0 ? 100 : 10 * log10(255 * 255 / mse)
        let c1 = 6.5025, c2 = 58.5225
        var total = 0.0, blocks = 0
        for by in stride(from: 0, to: height - 7, by: 8) {
            for bx in stride(from: 0, to: width - 7, by: 8) {
                var sa = 0.0, sb = 0.0, saa = 0.0, sbb = 0.0, sab = 0.0
                for y in by..<(by + 8) {
                    for x in bx..<(bx + 8) {
                        let p = Double(a[y * width + x]), q = Double(b[y * width + x])
                        sa += p; sb += q; saa += p * p; sbb += q * q; sab += p * q
                    }
                }
                let n = 64.0
                let ma = sa / n, mb = sb / n
                let va = saa / n - ma * ma, vb = sbb / n - mb * mb, cov = sab / n - ma * mb
                total += ((2 * ma * mb + c1) * (2 * cov + c2)) / ((ma * ma + mb * mb + c1) * (va + vb + c2))
                blocks += 1
            }
        }
        return (psnr, blocks == 0 ? 1 : total / Double(blocks))
    }

    static func percentile(_ v: [Double], _ p: Double) -> Double {
        guard !v.isEmpty else { return .nan }
        let s = v.sorted()
        return s[min(s.count - 1, Int(Double(s.count) * p))]
    }

    func summary(videoBytes: Int) -> String {
        let span = Double(lastSubmitUS &- (firstSubmitUS ?? 0)) / 1e6
        let achieved = span > 0 ? Double(videoBytes) * 8 / span : 0
        let fin = psnrs.filter(\.isFinite)
        return String(format: "  video score: encode latency p50 %.1f ms p95 %.1f ms (n %d) · glass-to-glass (virtual, decode) p50 %.0f ms p95 %.0f ms (n %d) · rate %.2f Mbit/s over %.1f s against a target of %.2f (%.0f %%) · scored %d: PSNR %.2f dB · SSIM %.4f (min %.4f) · decoder %@",
                      Self.percentile(encodeLatencies, 0.5) * 1000, Self.percentile(encodeLatencies, 0.95) * 1000, encodeLatencies.count,
                      Self.percentile(g2g, 0.5), Self.percentile(g2g, 0.95), g2g.count,
                      achieved / 1e6, span, meanTarget / 1e6, meanTarget > 0 ? 100 * achieved / meanTarget : 0,
                      psnrs.count, fin.isEmpty ? .nan : fin.reduce(0, +) / Double(fin.count),
                      ssims.isEmpty ? .nan : ssims.reduce(0, +) / Double(ssims.count), ssims.min() ?? .nan, decoderName)
    }
}

/// The Viewer's decoder, reporting each frame it decodes to the score.
final class ScoringDecoder: VideoRegionDecoder {
    private let inner: any VideoRegionDecoder
    private let score: ReplayVideoScore

    init(_ inner: any VideoRegionDecoder, _ score: ReplayVideoScore) {
        self.inner = inner
        self.score = score
    }

    func start(codec: UInt8, config: [UInt8], width: Int, height: Int) -> Bool {
        inner.start(codec: codec, config: config, width: width, height: height)
    }

    @discardableResult
    func decode(_ data: [UInt8], sync: Bool, onPixels: (_ pixels: UnsafeRawBufferPointer, _ bytesPerRow: Int) -> Void) -> Bool {
        var seen = false
        let name = String(describing: type(of: inner))
        // the decoder's own time: the call less what its pixels cost here (scoring, the blit)
        var downstream: UInt64 = 0
        let t0 = DispatchTime.now().uptimeNanoseconds
        let ok = inner.decode(data, sync: sync) { pixels, bytesPerRow in
            let c0 = DispatchTime.now().uptimeNanoseconds
            seen = true
            score.decoded(data, pixels: pixels, bytesPerRow: bytesPerRow, decoder: name)
            onPixels(pixels, bytesPerRow)
            downstream &+= DispatchTime.now().uptimeNanoseconds &- c0
        }
        let spent = DispatchTime.now().uptimeNanoseconds &- t0 &- downstream
        if ok { score.decodeTime(spent, sync: sync) }
        if ok && !seen { score.decoded(data, pixels: nil, bytesPerRow: 0, decoder: name) }
        return ok
    }

    func stop() { inner.stop() }
}
