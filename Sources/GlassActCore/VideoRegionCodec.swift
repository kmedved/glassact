public import CoreVideo
import Foundation
import GlassActCodec

/// Video regions (§4.6) — host-side per-region encoder session. The engine
/// creates one per region via the injected factory at formation and stops
/// it at dissolve.
///
/// Threading contract: `onFrame` MUST be invoked on the engine's confining
/// queue. A synchronous encoder (the mock) may call it inline from
/// `encode`; an asynchronous one (VideoToolbox) is constructed with the
/// engine queue as its callback target and hops.
///
/// `config` is the codec configuration record (HEVC: hvcC) and must be
/// non-nil on at least the first delivered frame — the engine holds
/// VIDEO_START until it has one.
public protocol VideoRegionEncoder: AnyObject {
    /// Wire codec id (`VideoCodec.*`; the mock uses a rig-only id).
    var codecID: UInt8 { get }
    func start(width: Int, height: Int,
               onFrame: @escaping (_ data: [UInt8], _ sync: Bool, _ config: [UInt8]?) -> Void) -> Bool
    /// `start`, without holding the caller (darko-display Wave 7.4B: a generation skip's
    /// replacement encoder, `HostEngine.beginGenerationSkip`): `completion` gets `start`'s answer
    /// exactly once, on the engine's queue — inline from this call, or later. A completion
    /// callback on GCD, not Swift concurrency (§8.8). The handoff: from this call until
    /// `completion` runs the engine doesn't touch this encoder (nothing set, encoded or stopped),
    /// so the encoder may do its slow part on its own queue (VideoToolbox: creating the session
    /// through the encoder service, up to `VTHEVCRegionEncoder.startTimeout`; `start` would block
    /// the engine's queue for it). After `false` the engine drops it without `stop` (a start that
    /// timed out may still be running). `onFrame` as `start`'s: invoked only on the engine's
    /// queue. Default: `start`, inline. A wrapping encoder (`HostSessionExtension.wrapEncoder`)
    /// should forward it, settling its own state in the completion; otherwise its skips start
    /// through `start`, on the engine's queue, as before.
    func startAsync(width: Int, height: Int,
                    onFrame: @escaping (_ data: [UInt8], _ sync: Bool, _ config: [UInt8]?) -> Void,
                    completion: @escaping (_ started: Bool) -> Void)
    /// Submit one tightly-packed BGRA frame (stride = width*4), stamped
    /// with its capture time (monotonic µs). May drop (pacing/backpressure);
    /// dropped frames are simply never delivered. Rate control budgets bits
    /// per unit of TIME: frames skipped upstream (newest-wins pacing on a
    /// thin link) must not shrink each submitted frame's share. The mock
    /// rig is clock-free and ignores the time.
    func encode(bgra: UnsafeRawBufferPointer, forceSync: Bool, timeUS: UInt64)
    /// `encode(bgra:forceSync:timeUS:)` with what changed since the frame the engine passed
    /// before it (to this encoder, since its `start`): per 64×64 of the frame, raster
    /// (`(width + 63) / 64` a row), 0 where every pixel is the same as that frame's, nonzero where
    /// any may differ; nil when it isn't known. Valid for the call. The engine knows it from its
    /// own comparison of the region's frames (§4.6), not from capture's dirty rects. An encoder
    /// may skip comparing what's marked 0. Default: ignores it.
    func encode(bgra: UnsafeRawBufferPointer, forceSync: Bool, timeUS: UInt64, changed: UnsafeBufferPointer<UInt8>?)
    /// Adaptive quality: 0 = best, higher = lower quality / fewer bytes.
    /// HEVC maps it to average bitrate. Runtime, no re-init.
    /// Default no-op (the mock rig is deterministic and ignores it).
    func setQualityLevel(_ level: Int)
    /// Ceiling on the average bitrate (bits/s) from the measured link rate;
    /// nil = none. Applied under the quality level's own target. Runtime.
    /// Default no-op (the mock rig ignores it).
    func setBitrateCap(_ bitsPerSecond: Int?)
    /// The most the encoder's base bitrate (its rate before the quality level and the link cap)
    /// may be, bits/s; nil = its own (HEVC: 36 Mbit/s). The LAN headroom unlock raises it
    /// (`HostEngine.lanHeadroomUnlock`, §4.9). Runtime. Default no-op (only HEVC has one).
    func setBitrateCeiling(_ bitsPerSecond: Int?)
    /// Ceiling on frame QP: the encoder may not quantize coarser than this
    /// (a quality floor that overrides the bitrate target); nil = the
    /// encoder's own default. Runtime. Default no-op (the mock rig ignores it).
    func setMaxFrameQP(_ qp: Int?)
    /// Prefer smooth motion on a thin link (§4.6): the encoder's own trade
    /// of quality for frames, on top of the frame-QP ceiling the engine
    /// already set. Runtime. Default no-op: HEVC's trade is that ceiling
    /// alone (`smoothMaxFrameQP`); AV1 uses its own (`AOMRegionEncoder`).
    func setSmoothMotion(_ on: Bool)
    /// The most a frame's stamp may run ahead of the previous frame's (µs; nil: capture time, as
    /// `encode` takes it), for rate control that budgets per unit of time. Runtime. Default no-op.
    func setPTSGapCap(_ us: UInt64?)
    /// The Viewer shows reduced frames (`WireCaps.videoReducedFrames`, §4.6): the encoder may code
    /// a region's video smaller than the region, its frames scaled up by the decoder. Set before
    /// the region's first frame. Default no-op: only Glass Act's AV1 codes them.
    func setReducedFrames(_ allowed: Bool)
    /// darko-display Wave 10A, the motion scale (`WireCaps.videoReducedHEVC`, §4.6): code the
    /// region's video at `percent` of its size each way (100: full size), the Viewer's decoder
    /// scaling it back up. Set before `start`, never mid-stream: a new scale is a new encoder
    /// (`HostEngine.rescaleRegion`). Default no-op: only VideoToolbox's HEVC codes it (a wrapping
    /// encoder forwards it, or its regions stay full size).
    func setMotionScale(_ percent: Int)
    /// After a successful `start`: the scale this stream is coded at, percent each way (100: its
    /// region's size). Default 100.
    var motionScalePercent: Int { get }
    /// Ask for full-resolution chroma, HEVC Main 4:4:4 (`WireCaps.videoHEVC444`, §4.6, §15): set
    /// before `start`, at the region's formation, never mid-stream; the engine asks only with the
    /// Viewer's bit and the link's headroom. Default no-op: only VideoToolbox's HEVC codes it
    /// (a wrapping encoder forwards it, or its regions stay 4:2:0).
    func setChroma444(_ wanted: Bool)
    /// After a successful `start`: whether this stream is 4:4:4 (the encoder took the request).
    /// Default false.
    var chroma444Active: Bool { get }
    /// Frames the engine may have waiting in this encoder before it skips new ones (newest
    /// wins): enough to keep the encoder's own pipeline full at the screen's rate, and no more,
    /// since each one waiting is a frame of latency. Default `HostEngine.videoMaxPendingFrames`
    /// (2); at most `HostEngine.videoPendingFramesCap`.
    var maxPendingFrames: Int { get }
    /// Whether another encoder of this one's codec may start while this one still runs. A
    /// generation skip's replacement starts beside the region's encoder, which goes on until the
    /// transport restarts the stream, and goes on as before if it won't or the skip is no longer
    /// due (`HostEngine.beginGenerationSkip`). False for an encoder whose `start` takes over what
    /// the running one uses (Glass Act's AV1, `HybridRegionEncoder`: the process's one Metal
    /// encoder, one stream at a time): the skip leaves its regions alone. Default true; a
    /// wrapping encoder forwards it.
    var supportsConcurrentReplacement: Bool { get }
    /// darko-display Wave 10B, session reuse (`HostEngine.videoSessionReuse`, §4.6): whether this
    /// encoder may keep its session at a dissolve (`parkStream`) for the next region of the same
    /// size, motion scale and chroma (`restartStream`). False once it reported any encode error.
    /// Default false (every other encoder is made anew for each region); a wrapping encoder
    /// forwards it and the two calls below, or its regions never reuse.
    var canReuseSession: Bool { get }
    /// Ends the stream without ending the session: no delivery of a frame still in it reaches
    /// any `onFrame` (the engine's count of pending frames starts over with the next stream).
    /// Default: nothing.
    func parkStream()
    /// A new stream on the parked session, `onFrame` in place of the old: its first frame (the
    /// engine's `forceSync`; a frame not forced may code on from the last stream's pictures, and
    /// the engine never opens a stream on one) is an IDR with the parameter sets again (`config`),
    /// and rate control starts over as a new encoder's would: quality level 0, no link cap, the
    /// default base-bitrate and frame-QP ceilings, no stamp-gap cap, the stamp clock one frame on
    /// from the last stream. False when it can't (an error since, no session, the last stream's
    /// burst limit not lifted): the engine stops it and makes a new one. Default false.
    func restartStream(onFrame: @escaping (_ data: [UInt8], _ sync: Bool, _ config: [UInt8]?) -> Void) -> Bool
    func stop()
}

public extension VideoRegionEncoder {
    func startAsync(width: Int, height: Int,
                    onFrame: @escaping (_ data: [UInt8], _ sync: Bool, _ config: [UInt8]?) -> Void,
                    completion: @escaping (_ started: Bool) -> Void) {
        completion(start(width: width, height: height, onFrame: onFrame))
    }
    func encode(bgra: UnsafeRawBufferPointer, forceSync: Bool, timeUS: UInt64, changed: UnsafeBufferPointer<UInt8>?) {
        encode(bgra: bgra, forceSync: forceSync, timeUS: timeUS)
    }
    func setQualityLevel(_ level: Int) {}
    func setBitrateCap(_ bitsPerSecond: Int?) {}
    func setBitrateCeiling(_ bitsPerSecond: Int?) {}
    func setMaxFrameQP(_ qp: Int?) {}
    func setSmoothMotion(_ on: Bool) {}
    func setReducedFrames(_ allowed: Bool) {}
    func setMotionScale(_ percent: Int) {}
    var motionScalePercent: Int { 100 }
    func setChroma444(_ wanted: Bool) {}
    var chroma444Active: Bool { false }
    func setPTSGapCap(_ us: UInt64?) {}
    var maxPendingFrames: Int { HostEngine.videoMaxPendingFrames }
    var supportsConcurrentReplacement: Bool { true }
    var canReuseSession: Bool { false }
    func parkStream() {}
    func restartStream(onFrame: @escaping (_ data: [UInt8], _ sync: Bool, _ config: [UInt8]?) -> Void) -> Bool { false }
}

/// Video regions — viewer-side per-region decoder session. Same threading contract:
/// `onPixels` fires on the viewer engine's confining queue with the decoded
/// BGRA pixels and their row stride (≥ width*4) — straight from the decoder's
/// own buffer where possible, valid only for the call.
public protocol VideoRegionDecoder: AnyObject {
    func start(codec: UInt8, config: [UInt8], width: Int, height: Int) -> Bool
    /// Returns false when the frame could not be decoded (corrupt data, a
    /// dead hardware session, or a non-sync frame while re-synchronizing
    /// after a failure). The engine then asks the host for a sync frame
    /// (SYNC_REQUEST) and detects a region that stays undecodable.
    @discardableResult
    func decode(_ data: [UInt8], sync: Bool,
                onPixels: (_ pixels: UnsafeRawBufferPointer, _ bytesPerRow: Int) -> Void) -> Bool
    func stop()

    // darko-display Wave 10C-2, the zero-copy GPU composite (§5 "Zero-copy GPU composite").

    /// Asked before `start`, when the engine composites video on the GPU and the region qualifies
    /// (tile-aligned, HEVC): deliver each 8-bit 4:2:0 frame as decoded — VideoToolbox's own '420v'
    /// buffer at the stream's coded size, to `decode(_:sync:onPixels:onNativeFrame:)`'s
    /// `onNativeFrame` — instead of BGRA at the region's size. A decoder that can't ignores it.
    func requestNativeFrames()
    /// Whether the session `start` made delivers native frames (after `requestNativeFrames`).
    var deliversNativeFrames: Bool { get }
    /// The engine gave its GPU composite up: BGRA again. A decoder that must rebuild its session
    /// for it reports the frames until its next sync frame undecodable (so a SYNC_REQUEST).
    func endNativeFrames()
    /// `decode`, with native frames (`deliversNativeFrames`) going to `onNativeFrame` — unlocked,
    /// valid for the call (the engine retains what it keeps) — and BGRA to `onPixels` as ever.
    @discardableResult
    func decode(_ data: [UInt8], sync: Bool,
                onPixels: (_ pixels: UnsafeRawBufferPointer, _ bytesPerRow: Int) -> Void,
                onNativeFrame: (_ frame: CVPixelBuffer) -> Void) -> Bool
}

/// Decoders without native frames (every one but VideoToolbox's): BGRA only.
extension VideoRegionDecoder {
    public func requestNativeFrames() {}
    public var deliversNativeFrames: Bool { false }
    public func endNativeFrames() {}
    @discardableResult
    public func decode(_ data: [UInt8], sync: Bool,
                       onPixels: (_ pixels: UnsafeRawBufferPointer, _ bytesPerRow: Int) -> Void,
                       onNativeFrame: (_ frame: CVPixelBuffer) -> Void) -> Bool {
        decode(data, sync: sync, onPixels: onPixels)
    }
}

/// Deterministic stand-in codec for the trace/golden rig (tests and
/// glassact-bench). "Lossy" is modeled as 5-bit channel quantization (alpha
/// forced opaque); each frame is absolute (marker byte + LZ4-or-raw of the
/// quantized region), so the mock is byte-deterministic across runs — which
/// is exactly what the golden bar needs: the canvas *diverges measurably*
/// while a region is live and must return to byte-exact after dissolve +
/// lossless repaint. Never negotiated on a real wire (rig-only codec id).
public final class MockVideoEncoder: VideoRegionEncoder {
    public static let mockCodecID: UInt8 = 0x7F
    /// Second rig-only id (maps to the reserved AV1 caps bit) for codec
    /// negotiation tests.
    public static let mockAltCodecID: UInt8 = 0x7E
    public let codecID: UInt8

    private var width = 0
    private var height = 0
    private var onFrame: (([UInt8], Bool, [UInt8]?) -> Void)?
    private var sentFirst = false
    private let lz4 = LZ4Codec()
    private var quant: [UInt8] = []
    private var out: [UInt8] = []

    public init(codecID: UInt8 = MockVideoEncoder.mockCodecID) {
        self.codecID = codecID
    }

    public func start(width: Int, height: Int,
                      onFrame: @escaping ([UInt8], Bool, [UInt8]?) -> Void) -> Bool {
        self.width = width
        self.height = height
        self.onFrame = onFrame
        sentFirst = false
        restartedStream = false
        quant = [UInt8](repeating: 0, count: width * height * 4)
        out = [UInt8](repeating: 0, count: width * height * 4)
        return width > 0 && height > 0
    }

    public static func config(codecID: UInt8 = MockVideoEncoder.mockCodecID,
                              width: Int, height: Int) -> [UInt8] {
        [0x4D, 0x4B, codecID, // "MK" + id (decoder cross-checks id vs config)
         UInt8(truncatingIfNeeded: width), UInt8(truncatingIfNeeded: width >> 8),
         UInt8(truncatingIfNeeded: height), UInt8(truncatingIfNeeded: height >> 8)]
    }

    public func encode(bgra: UnsafeRawBufferPointer, forceSync: Bool, timeUS: UInt64) {
        guard let onFrame else { return }
        let n = width * height * 4
        precondition(bgra.count >= n)
        quant.withUnsafeMutableBytes { q in
            let src = bgra.bindMemory(to: UInt8.self)
            let dst = q.bindMemory(to: UInt8.self)
            for i in 0..<n {
                dst[i] = (i & 3) == 3 ? 0xFF : src[i] & 0xF8
            }
        }
        let lz4Len = quant.withUnsafeBytes { s in
            out.withUnsafeMutableBytes { d in
                lz4.encode(src: s, dst: d)
            }
        }
        var frame: [UInt8]
        if lz4Len > 0 {
            frame = [1]
            frame.append(contentsOf: out[0..<lz4Len])
        } else {
            frame = [0]
            frame.append(contentsOf: quant)
        }
        if failsNextEncodes > 0 {
            failsNextEncodes -= 1
            encodeErrors += 1
            onFrame([], false, nil)
            return
        }
        // (A restarted stream, as VideoToolbox's session goes on: a sync frame only when forced.)
        let forced = forceSync && !ignoresNextForceSync
        ignoresNextForceSync = false
        if restartedStream && firstAfterRestartForced == nil { firstAfterRestartForced = forced }
        let sync = !sentFirst && !restartedStream || forced
        let config = sentFirst ? nil : Self.config(codecID: codecID, width: width, height: height)
        sentFirst = true
        onFrame(frame, sync, config)
    }

    /// Tests: session reuse (Wave 10B, `HostEngine.videoSessionReuse`) the way VideoToolbox's
    /// HEVC does it: off unless asked for. `failsNextEncodes` makes that many encodes fail (an
    /// empty delivery, an error counted, as a dead session's would).
    public var reusesSession = false
    public var failsNextEncodes = 0
    /// Tests: the next encode codes its frame as a delta even if forced (an encoder that didn't
    /// honour the keyframe request).
    public var ignoresNextForceSync = false
    /// The stream is a restarted one (`restartStream`): its frames, the first included, are sync
    /// frames only when forced (the session codes on from the last stream's pictures), each first
    /// frame still carrying the parameter sets; and whether that first encode was forced.
    public private(set) var restartedStream = false
    public private(set) var firstAfterRestartForced: Bool?
    public private(set) var encodeErrors = 0
    public private(set) var parks = 0, restarts = 0
    /// Stopped, its session gone (as VideoToolbox's `stop` invalidates it): never restarted.
    public private(set) var stopped = false
    public var canReuseSession: Bool { reusesSession && width > 0 && encodeErrors == 0 && !stopped }
    public func parkStream() {
        onFrame = nil
        parks += 1
    }
    public func restartStream(onFrame: @escaping ([UInt8], Bool, [UInt8]?) -> Void) -> Bool {
        guard canReuseSession else { return false }
        self.onFrame = onFrame
        sentFirst = false // (the parameter sets again, with the new stream's first frame)
        restartedStream = true
        firstAfterRestartForced = nil
        restarts += 1
        return true
    }

    public func stop() {
        onFrame = nil
        stopped = true
    }
}

public final class MockVideoDecoder: VideoRegionDecoder {
    private var width = 0
    private var height = 0
    private var pixels: [UInt8] = []
    private let lz4 = LZ4Codec()

    public init() {}

    public func start(codec: UInt8, config: [UInt8], width: Int, height: Int) -> Bool {
        guard codec == MockVideoEncoder.mockCodecID || codec == MockVideoEncoder.mockAltCodecID,
              config == MockVideoEncoder.config(codecID: codec, width: width, height: height)
        else { return false }
        self.width = width
        self.height = height
        pixels = [UInt8](repeating: 0, count: width * height * 4)
        return true
    }

    @discardableResult
    public func decode(_ data: [UInt8], sync: Bool,
                       onPixels: (_ pixels: UnsafeRawBufferPointer, _ bytesPerRow: Int) -> Void) -> Bool {
        let n = width * height * 4
        guard let marker = data.first else { return false }
        switch marker {
        case 1:
            let ok = pixels.withUnsafeMutableBytes { dst in
                data.withUnsafeBytes { src in
                    lz4.decode(src: UnsafeRawBufferPointer(rebasing: src[1...]), dst: dst) == n
                }
            }
            guard ok else { return false }
        case 0:
            guard data.count == n + 1 else { return false }
            pixels.replaceSubrange(0..<n, with: data[1...])
        default:
            return false
        }
        pixels.withUnsafeBytes { onPixels($0, width * 4) }
        return true
    }

    public func stop() {}
}
