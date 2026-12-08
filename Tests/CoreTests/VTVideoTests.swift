import CoreMedia
import Foundation
import Testing
import GlassActSync
import GlassActWire
@testable import GlassActCore
import GlassActTestSupport

/// VideoToolbox HEVC round trip on real hardware (Apple Silicon media
/// engine). Lossy by design: the bar is structural (config on first frame,
/// sync flags, dimensions) plus a PSNR floor, never byte equality — byte
/// exactness is the dissolve repaint's job.
@Suite struct VTVideoTests {
    static func makeFrames(width: Int, height: Int, count: Int) -> [[UInt8]] {
        var rng = SplitMix64(seed: 71)
        var frames: [[UInt8]] = []
        var frame = [UInt8](repeating: 0, count: width * height * 4)
        // Photographic-ish base: smooth gradients + noise patches, then a
        // moving rect so inter frames have real motion.
        for py in 0..<height {
            for px in 0..<width {
                let o = (py * width + px) * 4
                frame[o] = UInt8((px * 255) / width)
                frame[o + 1] = UInt8((py * 255) / height)
                frame[o + 2] = UInt8(((px + py) * 255) / (width + height))
                frame[o + 3] = 255
            }
        }
        for f in 0..<count {
            let bx = (f * 16) % max(1, width - 96)
            for py in 40..<min(height, 104) {
                for px in bx..<(bx + 96) {
                    let o = (py * width + px) * 4
                    frame[o] = UInt8(truncatingIfNeeded: rng.next())
                    frame[o + 1] = UInt8(truncatingIfNeeded: rng.next())
                    frame[o + 2] = UInt8(truncatingIfNeeded: rng.next())
                }
            }
            frames.append(frame)
        }
        return frames
    }

    /// PSNR over BGR, excluding the moving noise band (rows 40..<104): random
    /// noise is information-theoretically unreproducible at any sane bitrate
    /// and would dominate the metric — the quality bar belongs on the
    /// predictable content.
    static func psnr(_ a: [UInt8], _ b: [UInt8], width: Int) -> Double {
        precondition(a.count == b.count)
        var sumSq = 0.0
        var n = 0
        for i in stride(from: 0, to: a.count, by: 4) {
            let row = (i / 4) / width
            if (40..<104).contains(row) { continue }
            for c in 0..<3 {
                let d = Double(Int(a[i + c]) - Int(b[i + c]))
                sumSq += d * d
                n += 1
            }
        }
        let mse = sumSq / Double(n)
        return mse == 0 ? .infinity : 10 * log10(255.0 * 255.0 / mse)
    }

    @Test func hevcRoundTripOnHardware() {
        let width = 640
        let height = 384
        let queue = DispatchQueue(label: "test.vt.callback")
        let encoder = VTHEVCRegionEncoder(callbackQueue: queue)

        struct Delivered {
            var data: [UInt8]
            var sync: Bool
            var config: [UInt8]?
        }
        var delivered: [Delivered] = []
        let lock = NSLock()
        let firstArrived = DispatchSemaphore(value: 0)
        let allArrived = DispatchSemaphore(value: 0)
        let frameCount = 12

        let ok = encoder.start(width: width, height: height) { data, sync, config in
            lock.lock()
            delivered.append(Delivered(data: data, sync: sync, config: config))
            let count = delivered.count
            lock.unlock()
            if count == 1 { firstArrived.signal() }
            if count == frameCount { allArrived.signal() }
        }
        #expect(ok, "VT HEVC session must start on Apple Silicon")
        guard ok else { return }

        let frames = Self.makeFrames(width: width, height: height, count: frameCount)
        for (i, frame) in frames.enumerated() {
            frame.withUnsafeBytes { encoder.encode(bgra: $0, forceSync: i == 0, timeUS: UInt64(i) * 16_667) }
        }
        #expect(allArrived.wait(timeout: .now() + 15) == .success, "encoder must deliver all frames")
        encoder.stop()

        lock.lock()
        let out = delivered
        lock.unlock()
        guard out.count == frameCount else { return }
        #expect(out[0].config != nil, "first frame must carry the parameter sets")
        #expect(out[0].sync, "first frame must be IDR")
        #expect(out.allSatisfy { !$0.data.isEmpty })
        let totalBytes = out.reduce(0) { $0 + $1.data.count }
        let rawBytes = frameCount * width * height * 4
        #expect(totalBytes < rawBytes / 10, "HEVC must be far below RAW (got \(totalBytes) of \(rawBytes))")

        // Decode side.
        let decoder = VTRegionDecoder()
        #expect(decoder.start(codec: VideoCodec.hevc, config: out[0].config ?? [],
                              width: width, height: height))
        var decodedCount = 0
        var lastPSNR = 0.0
        for (i, d) in out.enumerated() {
            decoder.decode(d.data, sync: d.sync) { pixels, bytesPerRow in
                decodedCount += 1
                lastPSNR = Self.psnr(frames[i], tightPixels(pixels, bytesPerRow: bytesPerRow,
                                                       width: width, height: height), width: width)
            }
        }
        decoder.stop()
        #expect(decodedCount == frameCount, "every frame must decode")
        #expect(lastPSNR > 30, "decoded quality on predictable content must be high (PSNR \(lastPSNR))")

        // Wrong codec id and garbage config must be rejected cleanly.
        #expect(!VTRegionDecoder().start(codec: VideoCodec.reservedH264,
                                             config: out[0].config ?? [], width: width, height: height))
        #expect(!VTRegionDecoder().start(codec: VideoCodec.hevc,
                                             config: [3, 1, 0, 9], width: width, height: height))
    }

    /// `startAsync` (a generation skip's replacement, Wave 7.4B) doesn't hold the engine's queue:
    /// called on it, it returns before the session is made, and the answer comes later on that
    /// queue (the encoder's callback queue). The encoder then works as one `start` started: its
    /// first frame, an IDR with the parameter sets, comes back on that queue too.
    @Test func startAsyncAnswersLaterOnTheEnginesQueue() {
        let queue = DispatchQueue(label: "test.vt.engine")
        let key = DispatchSpecificKey<Int>()
        queue.setSpecific(key: key, value: 1)
        let encoder = VTHEVCRegionEncoder(callbackQueue: queue)
        let answer = Mutex<(ok: Bool, onQueue: Bool)?>(nil)
        let frame = Mutex<(sync: Bool, config: Bool, onQueue: Bool)?>(nil)
        let answered = DispatchSemaphore(value: 0)
        let arrived = DispatchSemaphore(value: 0)
        let inline = queue.sync { () -> Bool in
            encoder.startAsync(width: 256, height: 128, onFrame: { data, sync, config in
                frame.withLock { $0 = $0 ?? (sync, config != nil, DispatchQueue.getSpecific(key: key) == 1) }
                if !data.isEmpty { arrived.signal() }
            }, completion: { ok in
                answer.withLock { $0 = (ok, DispatchQueue.getSpecific(key: key) == 1) }
                answered.signal()
            })
            return answer.withLock { $0 != nil }
        }
        #expect(!inline, "no answer while the engine's queue is held: it doesn't wait for the session")
        #expect(answered.wait(timeout: .now() + 5) == .success)
        let result = answer.withLock { $0 }
        #expect(result?.ok == true, "VT HEVC session must start on Apple Silicon")
        #expect(result?.onQueue == true, "the answer comes on the engine's queue")
        guard result?.ok == true else { return }
        let pixels = Self.makeFrames(width: 256, height: 128, count: 1)[0]
        queue.sync {
            pixels.withUnsafeBytes { encoder.encode(bgra: $0, forceSync: true, timeUS: 0) }
        }
        #expect(arrived.wait(timeout: .now() + 5) == .success, "a frame after an async start")
        let first = frame.withLock { $0 }
        #expect(first?.sync == true && first?.config == true && first?.onQueue == true)
        queue.sync { encoder.stop() }
    }

    /// A hardware HEVC stream of `makeFrames`' pictures: (frames, [(data, sync, config)]).
    static func encodeHEVC(width: Int, height: Int, count: Int) -> ([[UInt8]], [([UInt8], Bool, [UInt8]?)])? {
        let encoder = VTHEVCRegionEncoder(callbackQueue: DispatchQueue(label: "test.vt.yuv"))
        let delivered = Mutex<[([UInt8], Bool, [UInt8]?)]>([])
        let allArrived = DispatchSemaphore(value: 0)
        guard encoder.start(width: width, height: height, onFrame: { data, sync, config in
            if delivered.withLock({ $0.append((data, sync, config)); return $0.count }) == count { allArrived.signal() }
        }) else { return nil }
        let frames = makeFrames(width: width, height: height, count: count)
        for (i, frame) in frames.enumerated() {
            frame.withUnsafeBytes { encoder.encode(bgra: $0, forceSync: i == 0, timeUS: UInt64(i) * 16_667) }
        }
        defer { encoder.stop() }
        guard allArrived.wait(timeout: .now() + 15) == .success else { return nil }
        return (frames, delivered.withLock { $0 })
    }

    /// Native 4:2:0 decode (Wave 8.2, `RuntimeToggle.viewerNativeYUVDecode`): the same stream
    /// decoded to '420v' and converted by vImage shows what VideoToolbox's own BGRA shows, to
    /// within rounding and the chroma filter, as packed opaque BGRA at the region's size.
    @Test func nativeYUVDecodeMatchesVideoToolboxBGRA() throws {
        let width = 640, height = 384, count = 12
        let (frames, stream) = try #require(Self.encodeHEVC(width: width, height: height, count: count))
        let config = try #require(stream.first?.2)
        let bgra = VTRegionDecoder(nativeYUV: false)
        let yuv = VTRegionDecoder(nativeYUV: true)
        #expect(bgra.start(codec: VideoCodec.hevc, config: config, width: width, height: height))
        #expect(yuv.start(codec: VideoCodec.hevc, config: config, width: width, height: height))
        #expect(!bgra.decodesNativeYUV)
        #expect(yuv.decodesNativeYUV, "an 8-bit 4:2:0 HEVC stream decodes natively when asked")
        var compared = 0
        for (i, (data, sync, _)) in stream.enumerated() {
            var reference: [UInt8] = []
            bgra.decode(data, sync: sync) { reference = tightPixels($0, bytesPerRow: $1, width: width, height: height) }
            var native: [UInt8] = []
            var stride = 0
            yuv.decode(data, sync: sync) { pixels, bytesPerRow in
                stride = bytesPerRow
                native = tightPixels(pixels, bytesPerRow: bytesPerRow, width: width, height: height)
            }
            guard !reference.isEmpty, !native.isEmpty else { continue }
            compared += 1
            #expect(stride == width * 4, "packed BGRA at the region's size")
            #expect(Swift.stride(from: 3, to: native.count, by: 4).allSatisfy { native[$0] == 255 }, "opaque")
            // Against VideoToolbox's BGRA, outside the noise band: the same colours.
            var sum = 0, n = 0
            for p in Swift.stride(from: 0, to: native.count, by: 4) where !(40..<104).contains((p / 4) / width) {
                for c in 0..<3 { sum += abs(Int(native[p + c]) - Int(reference[p + c])); n += 1 }
            }
            let meanDiff = Double(sum) / Double(n)
            #expect(meanDiff < 2.0, "frame \(i): mean |Δ| \(meanDiff) against VideoToolbox's BGRA")
            let (psnrNative, psnrVT) = (Self.psnr(frames[i], native, width: width), Self.psnr(frames[i], reference, width: width))
            #expect(psnrNative > 30 && psnrNative > psnrVT - 1.5, "frame \(i): \(psnrNative) dB against VideoToolbox's \(psnrVT)")
        }
        #expect(compared == count)
        bgra.stop()
        yuv.stop()
    }

    /// Only 8-bit 4:2:0 streams decode natively: 4:4:4 would lose chroma, 10-bit precision.
    @Test func nativeYUVIsOnlyForEightBit420Streams() {
        func hvcC(chroma: UInt8, lumaBits: UInt8 = 8, chromaBits: UInt8 = 8) -> Data {
            var record = [UInt8](repeating: 0, count: 23)
            record[0] = 1
            record[16] = 0xFC | chroma
            record[17] = 0xF8 | (lumaBits - 8)
            record[18] = 0xF8 | (chromaBits - 8)
            return Data(record)
        }
        #expect(VTRegionDecoder.isEightBit420(hvcC: hvcC(chroma: 1), av1C: nil))
        #expect(!VTRegionDecoder.isEightBit420(hvcC: hvcC(chroma: 3), av1C: nil), "HEVC 4:4:4")
        #expect(!VTRegionDecoder.isEightBit420(hvcC: hvcC(chroma: 2), av1C: nil), "HEVC 4:2:2")
        #expect(!VTRegionDecoder.isEightBit420(hvcC: hvcC(chroma: 1, lumaBits: 10, chromaBits: 10), av1C: nil), "Main 10")
        #expect(VTRegionDecoder.isEightBit420(hvcC: nil, av1C: Data(VTRegionDecoder.probeAV1C)), "the libaom 4:2:0 record")
        var av1 = VTRegionDecoder.probeAV1C
        av1[2] = 0x00
        #expect(!VTRegionDecoder.isEightBit420(hvcC: nil, av1C: Data(av1)), "AV1 4:4:4")
        av1[2] = 0x4C
        #expect(!VTRegionDecoder.isEightBit420(hvcC: nil, av1C: Data(av1)), "AV1 10-bit")
        av1[2] = 0x1C
        #expect(!VTRegionDecoder.isEightBit420(hvcC: nil, av1C: Data(av1)), "AV1 monochrome")
        #expect(!VTRegionDecoder.isEightBit420(hvcC: nil, av1C: nil))
        #expect(!VTRegionDecoder.isEightBit420(hvcC: Data([1, 2, 3]), av1C: nil), "a short record")
    }

    /// Sync detection reads NotSync's value. The Apple silicon encoder omits
    /// the key on sync frames; the software encoder (used under Rosetta and
    /// on Macs without a hardware HEVC encoder) writes NotSync = false.
    @Test func syncFlagReadsNotSyncValue() throws {
        func sample(notSync: Bool?) throws -> CMSampleBuffer {
            var sb: CMSampleBuffer?
            #expect(CMSampleBufferCreate(allocator: nil, dataBuffer: nil, dataReady: true,
                                         makeDataReadyCallback: nil, refcon: nil, formatDescription: nil,
                                         sampleCount: 1, sampleTimingEntryCount: 0, sampleTimingArray: nil,
                                         sampleSizeEntryCount: 0, sampleSizeArray: nil, sampleBufferOut: &sb) == noErr)
            let buffer = try #require(sb)
            if let notSync {
                let attachments = try #require(CMSampleBufferGetSampleAttachmentsArray(buffer, createIfNecessary: true))
                let dict = unsafeBitCast(CFArrayGetValueAtIndex(attachments, 0), to: CFMutableDictionary.self)
                CFDictionarySetValue(dict, Unmanaged.passUnretained(kCMSampleAttachmentKey_NotSync).toOpaque(),
                                     Unmanaged.passUnretained(notSync ? kCFBooleanTrue : kCFBooleanFalse).toOpaque())
            }
            return buffer
        }
        #expect(VTHEVCRegionEncoder.isSync(try sample(notSync: nil)))
        #expect(VTHEVCRegionEncoder.isSync(try sample(notSync: false)))
        #expect(!VTHEVCRegionEncoder.isSync(try sample(notSync: true)))
    }

    /// The frame-QP ceiling can change on a running session (prefer
    /// sharpness switches it as link headroom comes and goes).
    @Test func maxFrameQPChangesAtRuntime() {
        let encoder = VTHEVCRegionEncoder(callbackQueue: DispatchQueue(label: "vt.qp.test"))
        #expect(encoder.start(width: 640, height: 360) { _, _, _ in })
        #expect(encoder.maxFrameQPAccepted, "the default ceiling applies at start")
        encoder.setMaxFrameQP(HostEngine.sharpMaxFrameQP)
        #expect(encoder.maxFrameQP == HostEngine.sharpMaxFrameQP)
        #expect(encoder.maxFrameQPAccepted, "VideoToolbox takes the change mid-session")
        encoder.setMaxFrameQP(nil)
        #expect(encoder.maxFrameQP == VTHEVCRegionEncoder.defaultMaxFrameQP)
        #expect(encoder.maxFrameQPAccepted)
        encoder.stop()
    }

    /// `glassact-bench encodercold`'s probe (Wave 11.5): each encode stamps its stages in order, the
    /// pool buffer's IOSurface goes with them, and a pool with its own buffer age still codes.
    @Test func stageProbeStampsAFramesWayThroughTheEncoder() {
        let queue = DispatchQueue(label: "test.vt.probe")
        let encoder = VTHEVCRegionEncoder(callbackQueue: queue)
        let probe = VTEncodeStageProbe()
        encoder.stageProbe = probe
        encoder.poolMaxBufferAge = 30
        let delivered = Mutex<(at: UInt64, bytes: Int)>((0, 0))
        let arrived = DispatchSemaphore(value: 0)
        let started = queue.sync {
            encoder.start(width: 256, height: 128) { data, _, _ in
                delivered.withLock { $0 = (clock_gettime_nsec_np(CLOCK_UPTIME_RAW), data.count) }
                arrived.signal()
            }
        }
        #expect(started, "VT HEVC session must start on Apple Silicon")
        guard started else { return }
        let frames = Self.makeFrames(width: 256, height: 128, count: 2)
        var surfaces: [UInt32] = []
        for (i, pixels) in frames.enumerated() {
            queue.sync { pixels.withUnsafeBytes { encoder.encode(bgra: $0, forceSync: i == 0, timeUS: UInt64(i) * 16_667) } }
            #expect(arrived.wait(timeout: .now() + 5) == .success)
            let s = probe.stamps
            let (at, bytes) = delivered.withLock { $0 }
            #expect(bytes > 0)
            #expect(s.entered > 0 && s.entered <= s.buffered && s.buffered <= s.copied && s.copied <= s.dequeued,
                    "the engine's queue's stages, then VideoToolbox's queue")
            #expect(s.dequeued <= s.encodeReturned && s.dequeued <= s.output && s.output <= at,
                    "the call, the output handler, then the delivery on the engine's queue")
            #expect(s.surfaceID != 0)
            surfaces.append(s.surfaceID)
        }
        #expect(surfaces.count == 2)
        queue.sync { encoder.stop() }
    }
}
