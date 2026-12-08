public import Foundation
import CoreMedia
public import CoreVideo
import GlassActTransport
import GlassActWire
import GlassActSync
import IOSurface
import VideoToolbox

/// Video regions (§4.6) — hardware HEVC region codec via VideoToolbox
/// (Apple Silicon media engine). Realtime, no frame reordering (no B-frames — every frame refs
/// backward only, so latency is one frame deep), IDR only on demand
/// (region start / forceSync).
///
/// Config record layout (ours, carried opaque in VIDEO_START):
/// `{count u8, count × {len u16 LE, bytes}}` — the HEVC parameter sets
/// (VPS/SPS/PPS) in index order. Frame payloads are the encoder's native
/// 4-byte-length-prefixed NAL units, passed through untouched.
///
/// Concurrency (`@unchecked Sendable`): session state belongs to the
/// caller's queue (the engine's); VT's output handler runs on VT's own
/// thread and touches only `configClaimed` (a Mutex) and `callbackQueue`
/// (immutable); `onFrame` is read only on `callbackQueue` (the engine's
/// queue, where it's set).
///
/// Every VideoToolbox call (create, encode, set a property, invalidate) runs
/// on `vtQueue`, never the caller's: they're XPC calls to the system's
/// encoder service, and one that never answers would otherwise hold the
/// engine's queue (live in an airport lounge, 2026-10-26: the first encode
/// after a virtual display came up blocked in
/// `RemoteVideoEncoder_CopySupportedPropertyDictionary` for minutes, and the
/// session went black, then silent). `start` waits for the service at most
/// `startTimeout`; `startAsync` (a generation skip's replacement) doesn't
/// wait, and answers on `callbackQueue`. Frames that never come back are the
/// engine's to notice (`HostEngine.videoEncoderStallUS`).
public final class VTHEVCRegionEncoder: VideoRegionEncoder, @unchecked Sendable {
    public var codecID: UInt8 { VideoCodec.hevc }

    private let callbackQueue: DispatchQueue
    private var session: VTCompressionSession?
    private(set) var baseBitrate = 36_000_000
    /// `setBitrateCeiling`'s (nil: the default).
    private var bitrateCeiling: Int?
    private var qualityLevel = 0
    private var bitrateCap: Int?
    private var appliedBitrate = 0
    /// Whether `appliedBitrate` went with a link cap (its DataRateLimits window, `dataRateLimits`).
    private var appliedCapped = false
    /// The session has DataRateLimits set (a restarted stream with none lifts them: Wave 10B).
    private(set) var dataRateLimitsSet = false
    /// The lift of a parked stream's DataRateLimits (Wave 10B review): asked for on `vtQueue` as the
    /// stream parks, or as a parked stream gets a limit again, and never waited for. `epoch` names
    /// the latest ask (any later limit makes the last answer stale); `restartStream` reuses the
    /// session only once that ask's lift took, else the engine makes a new session. The encode
    /// queue never blocks on VideoToolbox for it.
    private struct LimitLift {
        var epoch: UInt64 = 0
        var lifted = false
    }
    private let limitLift = Mutex(LimitLift())
    /// The stream is parked (`parkStream` until `restartStream`).
    private var parked = false
    /// DataRateLimits that never bind (bytes over 1 s): what a restarted stream with no limit of its
    /// own sets in place of the last stream's (VideoToolbox has no way to clear the property).
    static let unboundedDataRateBytes = 1e12
    private var pool: CVPixelBufferPool?
    private var width = 0
    private var height = 0
    /// The presentation times handed to VT (strictly increasing; the gap cap,
    /// `setPTSGapCap`).
    private var ptsClock = VideoPTSClock()
    /// The stream's state as VT's output thread reads it (emit runs there, not on callbackQueue;
    /// plain fields read there and written on callbackQueue would be a data race): which stream
    /// is current (`epoch`, Wave 10B's session reuse: a parked stream's frames still in VT are
    /// dropped, never delivered), whether its parameter sets were claimed, and the encode errors
    /// the session reported (any one keeps it from being reused).
    private struct StreamState {
        var epoch: UInt64 = 0
        var configClaimed = false
        var errors = 0
    }
    private let streamState = Mutex(StreamState())
    /// `streamState.epoch` as the engine's queue keeps it (callbackQueue: set by `parkStream` and
    /// `restartStream`, read by each delivery there).
    private var streamEpoch: UInt64 = 0
    /// `maxFrameQP` as the session started, which a restarted stream goes back to.
    private var maxFrameQPAtStart: Int?
    /// A restarted stream's first stamp runs this far past the last stream's last (one 60 Hz
    /// frame): VT spends its average bitrate over presentation time, and the seconds between two
    /// regions would otherwise be the first IDR's budget.
    static let restartStampGapUS: Int64 = 16_667
    private var onFrame: (([UInt8], Bool, [UInt8]?) -> Void)?
    private let vtQueue = DispatchQueue(label: "glassact.vt.encode")
    /// How long `start` waits for the encoder service before reporting
    /// failure (creating a 5K session takes ~50 ms).
    static let startTimeout: DispatchTimeInterval = .seconds(2)

    /// Ask VideoToolbox for its low-latency rate control (the video-call
    /// mode). Falls back to the normal session if refused; `lowLatencyActive`
    /// says which ran. Off in the product: measured (`glassact-bench
    /// vquality`, BENCHMARKS 'Video-layer quality: low-latency RC and
    /// half-res encode, measured') it overshoots the target 20–100 % (9× on
    /// photos) with 2–3× burstier frames — wrong for a send gate that
    /// trusts the encoder's cap — for a quality edge that is mostly bytes.
    public let lowLatency: Bool
    public private(set) var lowLatencyActive = false
    /// Applied at `start`: a ceiling on frame QP — a quality floor: the
    /// encoder may not quantize coarser than this. Nil = VT's choice.
    public var maxFrameQP: Int? = VTHEVCRegionEncoder.defaultMaxFrameQP
    /// The floor in the product (`glassact-bench vquality`, BENCHMARKS
    /// 'Soft video for minutes: capture-time PTS, QP 34 floor, re-sharpen'):
    /// with capture-time stamps it never binds on a healthy
    /// link (byte-identical output at 12 Mbit/s on every reference trace),
    /// and on a thin one it keeps text legible (worst-frame SSIM 0.76 →
    /// 0.93 at 1 Mbit/s) — the bytes over the cap come out of frame rate
    /// via the send gate, never as lag.
    public static let defaultMaxFrameQP = 34
    /// Experiment (macOS 27): VT's constant-quality rate control, 0–1 —
    /// "consistent visual quality with or without bitrate limit
    /// constraints". Nil = average-bitrate rate control (the product).
    /// With `capWithVBV` the link cap becomes a VBV peak (1 s buffer) instead
    /// of an average + DataRateLimits.
    public var constantQualityFactor: Float?
    public var capWithVBV = false
    /// Bench-only: every frame at this QP (min = max allowed frame QP) under
    /// a bitrate that never binds, so bytes measure content, not a target.
    public var pinnedFrameQP: Int?
    /// Bench-only (`glassact-bench encodercold`, darko-display Wave 11.5): where each frame's time
    /// goes in `encode` (`VTEncodeStageProbe`). Nil in the product: one check a frame.
    public var stageProbe: VTEncodeStageProbe?
    /// Bench-only (`encodercold`): the pixel-buffer pool's `kCVPixelBufferPoolMaximumBufferAgeKey`
    /// in seconds, applied at `start` (nil: CoreVideo's own, which frees a buffer unused for 1 s).
    public var poolMaxBufferAge: Double?
    /// Experiment (`encodercold --expected-fps`): `kVTCompressionPropertyKey_ExpectedFrameRate`,
    /// applied at `start` (nil: unset, VideoToolbox's "unknown"). A hint for the encoder's set-up,
    /// not a frame rate.
    public var expectedFrameRate: Int?
    /// Experiment: kVTCompressionPropertyKey_RealTime (the product: true).
    public var realTime = true
    /// Full-resolution chroma, applied at `start`. Apple silicon's hardware
    /// HEVC encoder lists `HEVC_Main444_AutoLevel` among its supported
    /// profiles, though the SDK declares no constant for it (an M5 Max codes
    /// true Main 4:4:4: profile_idc 4, chroma_format_idc 3). The engine asks
    /// through `setChroma444` (Wave 7.5, `WireCaps.videoHEVC444`); refused,
    /// the session runs Main 4:2:0 as before and `chroma444Accepted` says so.
    public var chroma444 = false
    public private(set) var chroma444Accepted = false
    public func setChroma444(_ wanted: Bool) { chroma444 = wanted }
    public var chroma444Active: Bool { chroma444Accepted }
    /// darko-display Wave 10A, the motion scale (`setMotionScale`, `WireCaps.videoReducedHEVC`):
    /// the session codes `codedSize` — `motionScale` percent of the region each way — and
    /// VideoToolbox scales each region-size frame down to it (averaging, `PixelTransferProperties`),
    /// the Viewer's decoder scaling it back up. Applied at `start`; 100 = the region's size.
    public private(set) var motionScale = 100
    public func setMotionScale(_ percent: Int) { motionScale = min(100, max(Self.minMotionScale, percent)) }
    public var motionScalePercent: Int { codedWidth == width && codedHeight == height ? 100 : motionScale }
    /// The session's coded size (the region's at full scale).
    public private(set) var codedWidth = 0
    public private(set) var codedHeight = 0
    /// The smallest scale: a third each way (a 4K region coded at 1280×~720).
    public static let minMotionScale = 33

    /// The coded size of a `width` × `height` region at `percent` each way: even (4:2:0), at least
    /// 64 × 64, never larger than the region; the region's own size at 100.
    public static func codedSize(width: Int, height: Int, percent: Int) -> (width: Int, height: Int) {
        guard percent < 100 else { return (width, height) }
        func scaled(_ v: Int) -> Int {
            let s = (v * percent + 50) / 100
            return min(v, max(64, s & ~1))
        }
        return (scaled(width), scaled(height))
    }
    /// darko-display Wave 10B (`RuntimeToggle.hostVideoBurstBound`, off by default; read when the
    /// encoder is made): with no link cap (`setBitrateCap(nil)`: the startup ramp past the ceiling,
    /// a link never measured as limiting) VT's bursts are still bounded, to 1.5 × the target over
    /// each 100 ms (`dataRateLimits`). Without it only an average binds there, and a detailed frame
    /// may take a large share of a second's bits at once: live on 6 GHz Wi-Fi, typing over a
    /// playing video spiked the radio's queue.
    public var boundsUncappedBursts = RuntimeToggle.hostVideoBurstBound.isOn
    /// `kVTCompressionPropertyKey_DataRateLimits` for an average `rate` (bits/s): with a link cap,
    /// 1.5 × the rate over 1 s (as before); without one, 1.5 × over 100 ms when
    /// `boundsUncapped`, else none.
    static func dataRateLimits(rate: Int, capped: Bool, boundsUncapped: Bool) -> (bytes: Double, seconds: Double)? {
        if capped { return (Double(rate) * 1.5 / 8, 1.0) }
        guard boundsUncapped else { return nil }
        return (Double(rate) * 1.5 / 8 / 10, 0.1)
    }

    /// Whether VT accepted each knob (VTSessionSetProperty status).
    public private(set) var maxFrameQPAccepted = false
    public private(set) var constantQualityAccepted = false


    /// `callbackQueue` must be the host engine's confining queue (the
    /// VideoRegionEncoder threading contract).
    public init(callbackQueue: DispatchQueue, lowLatency: Bool = false) {
        self.callbackQueue = callbackQueue
        self.lowLatency = lowLatency
    }

    public func start(width: Int, height: Int,
                      onFrame: @escaping ([UInt8], Bool, [UInt8]?) -> Void) -> Bool {
        let done = DispatchSemaphore(value: 0)
        let started = Mutex(false)
        nonisolated(unsafe) let onFrame = onFrame
        vtQueue.async { [self] in
            let ok = startOnVTQueue(width: width, height: height, onFrame: onFrame)
            started.withLock { $0 = ok }
            done.signal()
        }
        // Abandoned on a timeout: the engine drops this encoder, and deinit
        // invalidates whatever session the late call leaves behind.
        guard done.wait(timeout: .now() + Self.startTimeout) == .success else { return false }
        return started.withLock { $0 }
    }

    /// `start` without the wait (a generation skip's replacement, `VideoRegionEncoder.startAsync`):
    /// the session is made on `vtQueue` as `start` makes it, and `completion` gets the answer on
    /// `callbackQueue` (the engine's), or false once `startTimeout` passes without one,
    /// whichever comes first (the first takes `completion` from `pending`, and the other finds
    /// it gone). The engine touches nothing here until then. A start that answers late is
    /// abandoned as `start`'s timeout abandons it: the engine has dropped this encoder, and
    /// deinit invalidates the session.
    public func startAsync(width: Int, height: Int,
                           onFrame: @escaping ([UInt8], Bool, [UInt8]?) -> Void,
                           completion: @escaping (Bool) -> Void) {
        nonisolated(unsafe) let onFrame = onFrame
        nonisolated(unsafe) let completion = completion
        // The completion boxed in a struct: a closure as a lock's state is re-abstracted on every
        // `withLock` (darko-display edb0254, ClosureInLockLintTests).
        struct Pending { var completion: ((Bool) -> Void)? }
        let pending = Mutex(Pending())
        pending.withLock { $0.completion = completion }
        let callbackQueue = self.callbackQueue
        @Sendable func answer(_ ok: Bool) {
            nonisolated(unsafe) let taken = pending.withLock { p in defer { p.completion = nil }; return p.completion }
            taken?(ok)
        }
        vtQueue.async { [self] in
            let ok = startOnVTQueue(width: width, height: height, onFrame: onFrame)
            callbackQueue.async { answer(ok) }
        }
        callbackQueue.asyncAfter(deadline: .now() + Self.startTimeout) { answer(false) }
    }

    private func startOnVTQueue(width: Int, height: Int,
                                onFrame: @escaping ([UInt8], Bool, [UInt8]?) -> Void) -> Bool {
        self.width = width
        self.height = height
        self.onFrame = onFrame
        streamState.withLock {
            $0.configClaimed = false
            $0.errors = 0
        }
        maxFrameQPAtStart = maxFrameQP
        let coded = Self.codedSize(width: width, height: height, percent: motionScale)
        (codedWidth, codedHeight) = coded

        func create(_ spec: CFDictionary?) -> VTCompressionSession? {
            var s: VTCompressionSession?
            let status = VTCompressionSessionCreate(
                allocator: nil, width: Int32(coded.width), height: Int32(coded.height),
                codecType: kCMVideoCodecType_HEVC,
                encoderSpecification: spec, imageBufferAttributes: nil,
                compressedDataAllocator: nil, outputCallback: nil, refcon: nil,
                compressionSessionOut: &s)
            return status == noErr ? s : nil
        }
        lowLatencyActive = false
        var created: VTCompressionSession?
        if lowLatency {
            created = create([kVTVideoEncoderSpecification_EnableLowLatencyRateControl: kCFBooleanTrue!] as CFDictionary)
            lowLatencyActive = created != nil
        }
        if created == nil { created = create(nil) }
        guard let session = created else { return false }
        self.session = session

        VTSessionSetProperty(session, key: kVTCompressionPropertyKey_RealTime,
                             value: realTime ? kCFBooleanTrue : kCFBooleanFalse)
        VTSessionSetProperty(session, key: kVTCompressionPropertyKey_AllowFrameReordering,
                             value: kCFBooleanFalse)
        chroma444Accepted = false
        if chroma444 {
            chroma444Accepted = VTSessionSetProperty(session, key: kVTCompressionPropertyKey_ProfileLevel,
                                                     value: "HEVC_Main444_AutoLevel" as CFString) == noErr
        }
        if !chroma444Accepted {
            VTSessionSetProperty(session, key: kVTCompressionPropertyKey_ProfileLevel,
                                 value: kVTProfileLevel_HEVC_Main_AutoLevel)
        }
        VTSessionSetProperty(session, key: kVTCompressionPropertyKey_MaxKeyFrameInterval,
                             value: 3600 as CFNumber) // IDRs are on-demand, not periodic
        if let fps = expectedFrameRate {
            VTSessionSetProperty(session, key: kVTCompressionPropertyKey_ExpectedFrameRate, value: fps as CFNumber)
        }
        if coded.width != width || coded.height != height {
            // The motion scale: VT scales each region-size frame to the coded size itself (one
            // pixel transfer on its own pipeline); averaging keeps thin text from aliasing.
            VTSessionSetProperty(session, key: kVTCompressionPropertyKey_PixelTransferProperties,
                                 value: [kVTPixelTransferPropertyKey_DownsamplingMode: kVTDownsamplingMode_Average] as CFDictionary)
        }
        baseBitrate = Self.baseBitrate(width: coded.width, height: coded.height, ceiling: bitrateCeiling)
        // Bench-only knob; the key exists from macOS 27.
        if #available(macOS 27, iOS 27, *), let cqf = constantQualityFactor {
            constantQualityAccepted = VTSessionSetProperty(session, key: kVTCompressionPropertyKey_ConstantQualityFactor,
                                                           value: cqf as CFNumber) == noErr
        }
        appliedBitrate = 0
        applyBitrate()
        if let qp = maxFrameQP {
            maxFrameQPAccepted = VTSessionSetProperty(session, key: kVTCompressionPropertyKey_MaxAllowedFrameQP,
                                                      value: qp as CFNumber) == noErr
        }
        if let qp = pinnedFrameQP {
            maxFrameQPAccepted = VTSessionSetProperty(session, key: kVTCompressionPropertyKey_MaxAllowedFrameQP,
                                                      value: qp as CFNumber) == noErr
                && VTSessionSetProperty(session, key: kVTCompressionPropertyKey_MinAllowedFrameQP,
                                        value: qp as CFNumber) == noErr
        }

        let poolAttrs: [CFString: Any] = [
            kCVPixelBufferPixelFormatTypeKey: kCVPixelFormatType_32BGRA,
            kCVPixelBufferWidthKey: width,
            kCVPixelBufferHeightKey: height,
            kCVPixelBufferIOSurfacePropertiesKey: [:] as CFDictionary,
        ]
        let poolOwnAttrs = poolMaxBufferAge.map { [kCVPixelBufferPoolMaximumBufferAgeKey: $0] as CFDictionary }
        var p: CVPixelBufferPool?
        guard CVPixelBufferPoolCreate(nil, poolOwnAttrs, poolAttrs as CFDictionary, &p) == noErr,
              let pool = p else {
            teardown()
            return false
        }
        self.pool = pool
        return true
    }

    /// Adaptive quality: scale the average bitrate down per level
    /// (measured: HEVC q is a bandwidth lever at ~free framerate cost).
    /// 0 = base, then ~0.66× per step. Runtime.
    public func setQualityLevel(_ level: Int) {
        guard session != nil, level != qualityLevel else { return }
        qualityLevel = level
        applyBitrate()
    }

    public func setBitrateCap(_ bitsPerSecond: Int?) {
        bitrateCap = bitsPerSecond
        applyBitrate()
    }

    /// The base bitrate's ceiling (nil: `defaultBitrateCeiling`); the LAN headroom unlock raises
    /// it to `HostEngine.headroomBitrateCeiling` (§4.9). Applied at once to a running session
    /// (a cut promptly, a raise under `applyBitrate`'s rules), and at `start` to one not yet made.
    public func setBitrateCeiling(_ bitsPerSecond: Int?) {
        guard bitsPerSecond != bitrateCeiling else { return }
        bitrateCeiling = bitsPerSecond
        guard session != nil else { return }
        baseBitrate = Self.baseBitrate(width: codedWidth, height: codedHeight, ceiling: bitsPerSecond)
        applyBitrate()
    }

    /// ~0.2 bpp at 60 fps (12 bits/pixel/s), clamped: small regions keep their pixel-scaled
    /// rate; 4K/5K regions cap at `ceiling` (36 Mbps by default, so fast Wi-Fi and LAN
    /// scrolling video has headroom above VideoRateController's 34 Mbps ceiling; thin links
    /// stay bounded by `startupCapBps` / `bitrateCap`).
    static func baseBitrate(width: Int, height: Int, ceiling: Int?) -> Int {
        min(ceiling ?? defaultBitrateCeiling, max(2_000_000, width * height * 12))
    }

    public static let defaultBitrateCeiling = 36_000_000

    /// Runtime cap on the stamp gap VT sees between frames (µs; nil: capture
    /// time, the default). VT spends its average bitrate over presentation
    /// time, so a frame after the send gate skipped a second of captures got
    /// a second's bits: on a 15 Mbit/s link, 1.3–4 MB frames, each seconds
    /// of the link, the gate skipping that long again (typing, a 4K region).
    /// Frames closer together keep their spacing (`VideoPTSClock`).
    /// The engine sets it only while the link has room (`HostEngine`):
    /// on a thin one, frames seconds apart keep their time's bits.
    public func setPTSGapCap(_ us: UInt64?) {
        ptsClock.gapCapUS = us.map { Int64(clamping: $0) }
    }

    /// Runtime change of the frame-QP ceiling (nil: the product default).
    /// VT applies MaxAllowedFrameQP mid-session; `maxFrameQPAccepted` says
    /// whether it took.
    public func setMaxFrameQP(_ qp: Int?) {
        let ceiling = qp ?? Self.defaultMaxFrameQP
        guard ceiling != maxFrameQP else { return }
        maxFrameQP = ceiling
        guard let session else { return }
        nonisolated(unsafe) let s = session
        vtQueue.async {
            VTSessionSetProperty(s, key: kVTCompressionPropertyKey_MaxAllowedFrameQP, value: ceiling as CFNumber)
        }
    }

    /// Quality level's share of the base, under the link cap. The cap also
    /// bounds bursts (DataRateLimits over 1 s): an average alone lets VT
    /// spend seconds of link time on one detailed frame.
    private func applyBitrate() {
        guard let session else { return }
        let factor = [1.0, 0.66, 0.45, 0.33][min(qualityLevel, 3)]
        var target = Int(Double(baseBitrate) * factor)
        if let cap = bitrateCap { target = max(300_000, min(target, cap)) }
        if pinnedFrameQP != nil { target = 500_000_000 }
        // Re-setting VT's rate costs a rate-control reset: apply cuts (> 5%)
        // promptly, but require >= 15% on upward ramps (unless lifting to
        // uncapped) so probing does not reset VT's RC four times a second.
        // (With uncapped bursts bounded, a cap coming or going changes the window, 1 s or 100 ms:
        // applied even at the same target.)
        let windowMoved = boundsUncappedBursts && appliedCapped != (bitrateCap != nil)
        if appliedBitrate != 0 && !windowMoved {
            if target < appliedBitrate {
                guard (appliedBitrate - target) * 20 > appliedBitrate else { return }
            } else if bitrateCap != nil {
                guard (target - appliedBitrate) * 100 >= appliedBitrate * 15 else { return }
            } else if target == appliedBitrate {
                return
            }
        }
        appliedBitrate = target
        appliedCapped = bitrateCap != nil
        let vbv = capWithVBV, rate = target
        let limits = Self.dataRateLimits(rate: target, capped: bitrateCap != nil, boundsUncapped: boundsUncappedBursts)
        if limits != nil && !vbv { dataRateLimitsSet = true }
        nonisolated(unsafe) let s = session
        vtQueue.async {
            // Bench-only knob; the VBV keys exist from macOS 26.
            if #available(macOS 26, iOS 26, *), vbv {
                VTSessionSetProperty(s, key: kVTCompressionPropertyKey_VBVMaxBitRate, value: rate as CFNumber)
                VTSessionSetProperty(s, key: kVTCompressionPropertyKey_VBVBufferDuration, value: 1.0 as CFNumber)
                return
            }
            VTSessionSetProperty(s, key: kVTCompressionPropertyKey_AverageBitRate, value: rate as CFNumber)
            if let limits {
                VTSessionSetProperty(s, key: kVTCompressionPropertyKey_DataRateLimits,
                                     value: [limits.bytes, limits.seconds] as CFArray)
            }
        }
        // A new limit makes an earlier lift's answer stale; parked, it's lifted again (after it:
        // `vtQueue` is serial).
        if limits != nil && !vbv {
            if parked { requestLimitLift() } else { limitLift.withLock { $0.epoch &+= 1; $0.lifted = false } }
        }
    }

    /// Lifts the session's DataRateLimits on `vtQueue`, recording whether VideoToolbox took it
    /// (`limitLift`); the caller doesn't wait.
    private func requestLimitLift() {
        guard let session else { return }
        nonisolated(unsafe) let s = session
        let injected = dataRateLimitsLiftStatusForTests
        let lift = limitLift
        let epoch = lift.withLock { state -> UInt64 in
            state.epoch &+= 1
            state.lifted = false
            return state.epoch
        }
        vtQueue.async {
            let status = injected ?? VTSessionSetProperty(s, key: kVTCompressionPropertyKey_DataRateLimits,
                                                          value: [Self.unboundedDataRateBytes, 1.0] as CFArray)
            lift.withLock { if $0.epoch == epoch { $0.lifted = status == noErr } }
        }
    }

    /// Stamped with the capture time. VT's rate control spends the average
    /// bitrate over presentation time: stamped 1/60 s apart, frames that
    /// actually arrive 1/10 s apart (newest-wins skips on a thin link) would
    /// get a sixth of the bits the link could carry — soft beyond reading.
    public func encode(bgra: UnsafeRawBufferPointer, forceSync: Bool, timeUS: UInt64) {
        guard let session, let pool else { return }
        let epoch = streamEpoch
        let probe = stageProbe
        probe?.begin()
        var pb: CVPixelBuffer?
        guard CVPixelBufferPoolCreatePixelBuffer(nil, pool, &pb) == noErr, let pixelBuffer = pb else {
            deliverNothing(epoch: epoch)
            return
        }
        probe?.noteBuffer(pixelBuffer)
        CVPixelBufferLockBaseAddress(pixelBuffer, [])
        let dstStride = CVPixelBufferGetBytesPerRow(pixelBuffer)
        let dst = CVPixelBufferGetBaseAddress(pixelBuffer)!
        let rowBytes = width * 4
        for row in 0..<height {
            dst.advanced(by: row * dstStride)
                .copyMemory(from: bgra.baseAddress!.advanced(by: row * rowBytes), byteCount: rowBytes)
        }
        CVPixelBufferUnlockBaseAddress(pixelBuffer, [])
        probe?.mark(.copied)

        let pts = CMTime(value: ptsClock.stamp(captureUS: timeUS), timescale: 1_000_000)
        nonisolated(unsafe) let frame = pixelBuffer
        nonisolated(unsafe) let s = session
        vtQueue.async { [weak self] in
            probe?.mark(.dequeued)
            let frameProps: CFDictionary? = forceSync
                ? [kVTEncodeFrameOptionKey_ForceKeyFrame: kCFBooleanTrue!] as CFDictionary
                : nil
            let status = VTCompressionSessionEncodeFrame(
                s, imageBuffer: frame, presentationTimeStamp: pts,
                duration: .invalid,
                frameProperties: frameProps,
                infoFlagsOut: nil
            ) { [weak self] status, _, sampleBuffer in
                probe?.mark(.output)
                // VT's own callback thread → hop to the engine queue.
                guard let self else { return }
                guard status == noErr, let sampleBuffer else {
                    self.noteEncodeError()
                    self.deliverNothing(epoch: epoch)
                    return
                }
                self.emit(sampleBuffer, epoch: epoch)
            }
            probe?.mark(.encodeReturned)
            if status != noErr {
                self?.noteEncodeError()
                self?.deliverNothing(epoch: epoch)
            }
        }
    }

    /// Any encode error (`kVTInvalidSessionErr` after a sleep included): the session is never
    /// reused (`canReuseSession`).
    private func noteEncodeError() {
        streamState.withLock { $0.errors += 1 }
    }

    /// Pacing correctness: the engine counts pending frames; every submit must
    /// produce exactly one delivery or the counter leaks. A failed encode
    /// delivers an empty frame the engine drops at zero cost. (A parked
    /// stream's, `epoch` behind, delivers nothing: its count started over.)
    private func deliverNothing(epoch: UInt64) {
        callbackQueue.async { [weak self] in
            guard let self, self.streamEpoch == epoch, let onFrame = self.onFrame else { return }
            onFrame([], false, nil)
        }
    }

    private func emit(_ sampleBuffer: CMSampleBuffer, epoch: UInt64) {
        let sync = Self.isSync(sampleBuffer)
        // Copy out the payload. CopyDataBytes, not GetDataPointer: the
        // pointer from GetDataPointer is only valid for the first
        // contiguous piece, and a block buffer is not guaranteed to be one.
        guard let dataBuffer = CMSampleBufferGetDataBuffer(sampleBuffer) else {
            deliverNothing(epoch: epoch)
            return
        }
        let length = CMBlockBufferGetDataLength(dataBuffer)
        guard length > 0 else {
            deliverNothing(epoch: epoch)
            return
        }
        var data = [UInt8](repeating: 0, count: length)
        let copied = data.withUnsafeMutableBytes { dst in
            CMBlockBufferCopyDataBytes(dataBuffer, atOffset: 0, dataLength: length,
                                       destination: dst.baseAddress!)
        }
        guard copied == kCMBlockBufferNoErr else {
            deliverNothing(epoch: epoch)
            return
        }
        // Claimed only once this frame is certain to be delivered, so the
        // config can't be claimed by a frame that then goes nowhere (nor by
        // a parked stream's, `epoch` behind).
        var config: [UInt8]?
        if streamState.withLock({ $0.epoch == epoch && !$0.configClaimed }),
           let desc = CMSampleBufferGetFormatDescription(sampleBuffer),
           let sets = Self.extractParameterSets(desc) {
            config = sets
            streamState.withLock { if $0.epoch == epoch { $0.configClaimed = true } }
        }
        callbackQueue.async { [weak self, data, config] in
            guard let self, self.streamEpoch == epoch, let onFrame = self.onFrame else { return }
            onFrame(data, sync, config)
        }
    }

    /// NotSync's value, not just its presence: the Apple silicon encoder
    /// leaves the key off sync frames, but the software HEVC encoder writes
    /// NotSync = false on them. Reading presence alone marks every frame
    /// not-sync there, and the Viewer waits for an IDR that never comes.
    static func isSync(_ sampleBuffer: CMSampleBuffer) -> Bool {
        guard let attachments = CMSampleBufferGetSampleAttachmentsArray(sampleBuffer, createIfNecessary: false),
              CFArrayGetCount(attachments) > 0
        else { return true }
        let dict = unsafeBitCast(CFArrayGetValueAtIndex(attachments, 0), to: CFDictionary.self)
        guard let value = CFDictionaryGetValue(dict,
            Unmanaged.passUnretained(kCMSampleAttachmentKey_NotSync).toOpaque())
        else { return true }
        return !CFBooleanGetValue(unsafeBitCast(value, to: CFBoolean.self))
    }

    static func extractParameterSets(_ desc: CMFormatDescription) -> [UInt8]? {
        var count = 0
        var nalHeaderLength: Int32 = 0
        guard CMVideoFormatDescriptionGetHEVCParameterSetAtIndex(
            desc, parameterSetIndex: 0, parameterSetPointerOut: nil, parameterSetSizeOut: nil,
            parameterSetCountOut: &count, nalUnitHeaderLengthOut: &nalHeaderLength) == noErr,
            count > 0, count < 256, nalHeaderLength == 4 else { return nil }
        var out: [UInt8] = [UInt8(count)]
        for i in 0..<count {
            var ptr: UnsafePointer<UInt8>?
            var size = 0
            guard CMVideoFormatDescriptionGetHEVCParameterSetAtIndex(
                desc, parameterSetIndex: i, parameterSetPointerOut: &ptr, parameterSetSizeOut: &size,
                parameterSetCountOut: nil, nalUnitHeaderLengthOut: nil) == noErr,
                let ptr, size > 0, size <= 0xFFFF else { return nil }
            out.append(UInt8(truncatingIfNeeded: size))
            out.append(UInt8(truncatingIfNeeded: size >> 8))
            out.append(contentsOf: UnsafeBufferPointer(start: ptr, count: size))
        }
        return out
    }

    /// Three frames may wait: a 5K HEVC frame takes VideoToolbox 35–45 ms, so with two it shows
    /// 36–38 frames a second of 60 fps content whatever the content; with three 48–53 (p50
    /// latency +2–10 ms). BENCHMARKS "three frames waiting".
    public var maxPendingFrames: Int { 3 }

    /// Session reuse (darko-display Wave 10B, `HostEngine.videoSessionReuse`): a session that
    /// started and reported no encode error since.
    public var canReuseSession: Bool {
        session != nil && pool != nil && streamState.withLock { $0.errors == 0 }
    }

    /// The stream ends, the session stays: frames still in VT deliver nothing (`streamEpoch`).
    public func parkStream() {
        onFrame = nil
        nextStream()
        parked = true
        if dataRateLimitsSet { requestLimitLift() }
    }

    private func nextStream() {
        streamEpoch &+= 1
        let epoch = streamEpoch
        streamState.withLock {
            $0.epoch = epoch
            $0.configClaimed = false
        }
    }

    /// A new stream on the session (the engine submits its first frame as a forced IDR): rate
    /// control starts over as a new encoder's would — quality level 0, no link cap, the default
    /// base-bitrate ceiling, the frame-QP ceiling the session started with, no stamp-gap cap,
    /// stamps one frame on from the last stream's (`restartStampGapUS`) — and the average
    /// bitrate is set again, which resets VT's rate control. The parameter sets go with the new
    /// stream's first frame again (`config`). The last stream's DataRateLimits must already be
    /// lifted (`limitLift`, asked for as it parked): not yet, or VT refused, and there is no restart
    /// (false; the engine makes a new session, which has none). Nothing here waits on `vtQueue`.
    public func restartStream(onFrame: @escaping ([UInt8], Bool, [UInt8]?) -> Void) -> Bool {
        guard canReuseSession, let session else { return false }
        if dataRateLimitsSet {
            // The last stream's burst limit (a new session has none until a cap comes): gone only
            // once VideoToolbox took its lift, else a new session instead.
            guard parked, limitLift.withLock({ $0.lifted }) else { return false }
            dataRateLimitsSet = false
        }
        parked = false
        nextStream()
        self.onFrame = onFrame
        qualityLevel = 0
        bitrateCap = nil
        bitrateCeiling = nil
        baseBitrate = Self.baseBitrate(width: codedWidth, height: codedHeight, ceiling: nil)
        ptsClock.restart(gapUS: Self.restartStampGapUS)
        if maxFrameQP != maxFrameQPAtStart {
            maxFrameQP = maxFrameQPAtStart
            let qp = maxFrameQPAtStart ?? Self.maxHEVCQP
            nonisolated(unsafe) let s = session
            vtQueue.async {
                VTSessionSetProperty(s, key: kVTCompressionPropertyKey_MaxAllowedFrameQP, value: qp as CFNumber)
            }
        }
        appliedBitrate = 0
        applyBitrate()
        return true
    }

    /// HEVC's largest QP: no ceiling.
    static let maxHEVCQP = 51

    /// Tests: the status a parked stream's lift of its DataRateLimits reports in place of
    /// VideoToolbox's (an injected failure: no restart, `dataRateLimitsSet` still set).
    var dataRateLimitsLiftStatusForTests: OSStatus?

    /// Tests: returns once everything queued on `vtQueue` so far has run.
    func drainVTQueueForTests() { vtQueue.sync {} }
    /// Tests: holds `vtQueue` until `gate` is signalled (a VideoToolbox call that stalls).
    func holdVTQueueForTests(_ gate: DispatchSemaphore) { vtQueue.async { gate.wait() } }

    public func stop() {
        onFrame = nil
        teardown()
    }

    private func teardown() {
        if let session {
            nonisolated(unsafe) let s = session
            vtQueue.async { VTCompressionSessionInvalidate(s) }
        }
        session = nil
        pool = nil
    }

    deinit {
        teardown()
    }
}

/// Bench-only (`glassact-bench encodercold`, darko-display Wave 11.5): one frame's way through
/// `VTHEVCRegionEncoder.encode`, as `CLOCK_UPTIME_RAW` ns stamps (0: not reached). `encode` starts
/// it over, so it holds the frame handed last: the bench reads it once that frame was delivered,
/// with no other frame in the encoder. Stamped from the engine's queue, `vtQueue` and VT's output
/// thread, hence the lock.
public final class VTEncodeStageProbe: @unchecked Sendable {
    public enum Stage: Sendable { case copied, dequeued, encodeReturned, output }
    public struct Stamps: Sendable {
        /// `encode` was called.
        public var entered: UInt64 = 0
        /// The pool gave a pixel buffer.
        public var buffered: UInt64 = 0
        /// The frame was copied into it.
        public var copied: UInt64 = 0
        /// `vtQueue` ran the encode (after whatever VideoToolbox calls were queued ahead of it).
        public var dequeued: UInt64 = 0
        /// `VTCompressionSessionEncodeFrame` returned.
        public var encodeReturned: UInt64 = 0
        /// VideoToolbox's output handler ran (the frame is coded).
        public var output: UInt64 = 0
        /// The pool buffer's IOSurface: one the bench hasn't seen is a buffer the pool allocated.
        public var surfaceID: UInt32 = 0
    }
    private let state = Mutex(Stamps())
    public init() {}
    public var stamps: Stamps { state.withLock { $0 } }
    static func now() -> UInt64 { clock_gettime_nsec_np(CLOCK_UPTIME_RAW) }

    func begin() {
        let now = Self.now()
        state.withLock { $0 = Stamps(); $0.entered = now }
    }

    func noteBuffer(_ buffer: CVPixelBuffer) {
        let now = Self.now()
        let id = CVPixelBufferGetIOSurface(buffer).map { IOSurfaceGetID($0.takeUnretainedValue()) } ?? 0
        state.withLock { $0.buffered = now; $0.surfaceID = id }
    }

    func mark(_ stage: Stage) {
        let now = Self.now()
        state.withLock {
            switch stage {
            case .copied: $0.copied = now
            case .dequeued: $0.dequeued = now
            case .encodeReturned: $0.encodeReturned = now
            case .output: $0.output = now
            }
        }
    }
}

/// The presentation times the HEVC encoder hands VT (§4.6): capture time,
/// strictly increasing. With a gap cap a frame's stamp runs at most
/// `gapCapUS` past the last one's, and the stamps then run behind capture
/// time by every capped gap's excess, so the frames after a gap keep their
/// real spacing. (Clamped to the last stamp plus the cap instead, they caught
/// up at the cap's pace: each a cap's bits at 30 fps, three times their time's.)
struct VideoPTSClock {
    var gapCapUS: Int64?
    private(set) var lastUS: Int64 = -1
    private var lastCaptureUS: Int64 = -1
    private var behindUS: Int64 = 0

    /// A new stream on the same session (darko-display Wave 10B, session reuse): the next stamp
    /// runs `gapUS` past the last one whatever its capture time, later ones keep their real
    /// spacing from it, and no gap cap holds until one is set again.
    mutating func restart(gapUS: Int64) {
        gapCapUS = nil
        restartGapUS = gapUS
    }
    private var restartGapUS: Int64?

    mutating func stamp(captureUS: UInt64) -> Int64 {
        let capture = Int64(clamping: captureUS)
        if let gap = restartGapUS {
            restartGapUS = nil
            if lastUS >= 0 { behindUS = max(0, capture - (lastUS + gap)) }
        } else if let cap = gapCapUS, lastCaptureUS >= 0, capture - lastCaptureUS > cap {
            behindUS += capture - lastCaptureUS - cap
        }
        lastCaptureUS = capture
        lastUS = max(capture - behindUS, lastUS + 1)
        return lastUS
    }
}

/// Decode side: hardware HEVC (parameter-set config) and hardware AV1
/// (`av1C` config; M3 and later — VideoToolbox has no software AV1 decoder,
/// so `start` fails on older Macs).
/// Synchronous decode (no async decompression flag), so `onPixels` fires
/// inline on the caller's thread — the viewer engine's queue — honoring the
/// VideoRegionDecoder contract without any hop.
public final class VTRegionDecoder: VideoRegionDecoder {
    /// Hardware AV1 decode that actually works: Apple silicon M3 and later.
    /// VideoToolbox's own answer isn't enough: a macOS VM (the CI runner)
    /// reports hardware AV1 support and then fails to create a session, and a
    /// Viewer that advertised AV1 there would get video it can't show. So
    /// this also creates a session once, for a tiny stream, and keeps the
    /// answer.
    public static let canDecodeAV1: Bool = {
        guard VTIsHardwareDecodeSupported(kCMVideoCodecType_AV1) else { return false }
        let probe = VTRegionDecoder()
        defer { probe.stop() }
        return probe.start(codec: VideoCodec.av1, config: probeAV1C, width: 64, height: 64)
    }()

    /// The av1C record of a 64×64, 8-bit 4:2:0 stream from the vendored
    /// libaom (`AV1Config.build` of its sequence header).
    static let probeAV1C: [UInt8] = [0x81, 0x00, 0x0C, 0x00, 0x0A, 0x09, 0x00, 0x00, 0x00, 0x02, 0xAF, 0xFF,
                                     0x80, 0x34, 0x01]

    /// Hardware HEVC Main 4:4:4 decode that actually works (Wave 7.5, `WireCaps.videoHEVC444`):
    /// a hardware-only session (`kVTVideoDecoderSpecification_RequireHardwareAcceleratedVideoDecoder`)
    /// decodes a real 4:4:4 frame, once, and its four colours come back. Like `canDecodeAV1`, the
    /// format check alone isn't trusted. Probed on first use (`ViewerVideoDecoders.offerHEVC444`
    /// asks only when the Viewer's toggle is on), then kept.
    public static let canDecodeHEVC444: Bool = probeHEVC444()

    /// Decodes `frame` under `config` (our config record, `probeHEVC444Config`'s layout) on a
    /// hardware-only session at 64×64, and checks each 32×32 quadrant's centre against `colors`
    /// (within `probeHEVC444Tolerance`, |dR| + |dG| + |dB|).
    static func probeHEVC444(config: [UInt8] = probeHEVC444Config, frame: [UInt8] = probeHEVC444Frame,
                             colors: [(b: UInt8, g: UInt8, r: UInt8)] = probeHEVC444Colors) -> Bool {
        guard VTIsHardwareDecodeSupported(kCMVideoCodecType_HEVC) else { return false }
        let probe = VTRegionDecoder(requireHardware: true)
        defer { probe.stop() }
        guard probe.start(codec: VideoCodec.hevc, config: config, width: 64, height: 64) else { return false }
        var matches = false
        probe.decode(frame, sync: true) { pixels, stride in
            matches = colors.count == 4 && colors.enumerated().allSatisfy { q, bgr in
                let o = (16 + 32 * (q / 2)) * stride + (16 + 32 * (q % 2)) * 4
                let d = abs(Int(pixels[o]) - Int(bgr.b)) + abs(Int(pixels[o + 1]) - Int(bgr.g))
                    + abs(Int(pixels[o + 2]) - Int(bgr.r))
                return d <= probeHEVC444Tolerance
            }
        }
        return matches
    }

    /// The probe frame's quadrants (raster: top-left, top-right, bottom-left, bottom-right).
    static let probeHEVC444Colors: [(b: UInt8, g: UInt8, r: UInt8)] = [(0, 0, 255), (0, 255, 0), (255, 0, 0),
                                                                        (255, 255, 255)]
    static let probeHEVC444Tolerance = 48

    /// A 64×64 HEVC Main 4:4:4 stream (SPS profile_idc 4, chroma_format_idc 3) from an M5 Max's
    /// hardware encoder (`HEVC_Main444_AutoLevel`): VPS, SPS, PPS in our config record layout,
    /// then one IDR (its prefix SEI dropped) of `probeHEVC444Colors`' four quadrants.
    static let probeHEVC444Config: [UInt8] = [
        0x03, 0x17, 0x00, 0x40, 0x01, 0x0C, 0x01, 0xFF, 0xFF, 0x04, 0x08, 0x00, 0x00, 0x03, 0x00, 0xBE, 0x08, 0x00,
        0x00, 0x03, 0x00, 0x00, 0x3F, 0x17, 0x02, 0x40, 0x23, 0x00, 0x42, 0x01, 0x01, 0x04, 0x08, 0x00, 0x00, 0x03,
        0x00, 0xBE, 0x08, 0x00, 0x00, 0x03, 0x00, 0x00, 0x3F, 0x90, 0x02, 0x84, 0x08, 0x38, 0x18, 0x7C, 0x40, 0xBD,
        0xC8, 0xB2, 0x29, 0x7F, 0xE5, 0xCF, 0xE2, 0x7F, 0x44, 0x07, 0x00, 0x44, 0x01, 0xC0, 0x72, 0xF4, 0x53, 0x64,
    ]
    static let probeHEVC444Frame: [UInt8] = [
        0x00, 0x00, 0x00, 0xE6, 0x28, 0x01, 0xAF, 0x06, 0xA8, 0xDA, 0x40, 0x95, 0xE6, 0xEE, 0x7F, 0xEF, 0x19, 0x6F,
        0xFF, 0xFF, 0x8F, 0x87, 0x7D, 0x0F, 0xFB, 0x4B, 0xE1, 0xF7, 0xF1, 0xB7, 0xF1, 0xD2, 0xD1, 0xFF, 0xFF, 0x3C,
        0xBE, 0xFF, 0xFF, 0xF5, 0x9A, 0xE9, 0x9E, 0xC0, 0x7F, 0x97, 0x43, 0x6F, 0x1F, 0xBE, 0xF4, 0x8F, 0x1F, 0xE1,
        0x58, 0x1E, 0x7F, 0xFF, 0xFF, 0x3C, 0xB0, 0x45, 0x81, 0xFD, 0x6E, 0x2C, 0x03, 0xFD, 0xB2, 0x1A, 0x04, 0xAE,
        0x4B, 0x9E, 0xC1, 0x52, 0x09, 0x45, 0xEE, 0x88, 0x7D, 0x75, 0x2C, 0x6F, 0x32, 0x6B, 0xC5, 0xC3, 0xFE, 0x10,
        0x65, 0x9E, 0xF6, 0x5F, 0xC9, 0x0E, 0x66, 0xE6, 0x63, 0x9F, 0x60, 0x1C, 0xFF, 0xBB, 0x0F, 0xE6, 0x30, 0xF4,
        0x9B, 0x27, 0x9D, 0x4F, 0x04, 0x13, 0xDA, 0x90, 0xFA, 0x18, 0x24, 0xFE, 0x0D, 0xAE, 0xC4, 0x29, 0xDC, 0x3C,
        0x30, 0x81, 0x58, 0x57, 0x29, 0x11, 0xAD, 0x1E, 0xC6, 0xB6, 0x7C, 0x5D, 0x49, 0x17, 0xFE, 0x98, 0xFC, 0x9E,
        0x2F, 0xDE, 0xA0, 0xCA, 0xA5, 0xC5, 0x43, 0x6E, 0xCE, 0x99, 0xAA, 0xAD, 0x7E, 0xF4, 0xD5, 0x2D, 0xDE, 0x74,
        0x0C, 0x3F, 0x78, 0x62, 0xAA, 0xF3, 0x7B, 0xE4, 0xBD, 0x72, 0x60, 0x25, 0xB4, 0xC0, 0xDC, 0xDD, 0x4A, 0x3B,
        0x28, 0xA4, 0x93, 0x34, 0xB9, 0x48, 0xA9, 0x16, 0x7A, 0x22, 0x22, 0x18, 0xB6, 0x40, 0x2C, 0x02, 0x1F, 0x70,
        0x5A, 0x64, 0xD7, 0xBE, 0x90, 0x35, 0xD5, 0xC2, 0xFD, 0xA9, 0xDD, 0x45, 0xBF, 0x3F, 0xA1, 0xEC, 0x6A, 0x41,
        0xDF, 0xE7, 0xAD, 0x2F, 0xFF, 0xE1, 0xAA, 0x4F, 0xFF, 0xCC, 0xB9, 0x87, 0x6F, 0xCC, 0x7F, 0x7E, 0x4F, 0xF8,
    ]

    /// What this Viewer advertises, in Glass Act codec ids. AV1 only when the
    /// user opted in and this Mac decodes it: the Host prefers AV1 whenever
    /// it's offered (§4.6).
    public static func supportedCodecs(av1: Bool) -> [UInt8] {
        av1 && canDecodeAV1 ? [VideoCodec.av1, VideoCodec.hevc] : [VideoCodec.hevc]
    }

    private var session: VTDecompressionSession?
    private var formatDescription: CMVideoFormatDescription?
    private var width = 0
    private var height = 0
    private var awaitingSync = false
    /// AV1, and HEVC coded smaller than its region (the motion scale): the session outputs at
    /// the region's size (see `createSession`).
    private(set) var scalesToRegion = false
    /// darko-display Wave 10C-2, the zero-copy GPU composite (`requestNativeFrames`): asked for
    /// before `start`, and kept until `endNativeFrames`.
    private var wantsNativeFrames = false
    /// The session delivers native frames: '420v' at the stream's own picture size (`codedWidth` ×
    /// `codedHeight`, not the region's), no width or height asked of VideoToolbox, so a reduced
    /// stream isn't scaled up and nothing converts it; the engine's GPU composite reads its planes
    /// in place.
    private(set) var nativeFrames = false
    /// The stream's picture size (HEVC): its format description's, cropped to its clean aperture
    /// (the coded size less the encoder's block padding: 3840×2160, not the 3840×2176 coded).
    private(set) var codedWidth = 0
    private(set) var codedHeight = 0
    /// Hardware or nothing (the 4:4:4 probe): no software fallback.
    private let requireHardware: Bool

    // Native 4:2:0 decode (Wave 8.2, `RuntimeToggle.viewerNativeYUVDecode`, off by default):
    // VideoToolbox decodes to its own '420v' and `NativeYUVConverter` converts it to BGRA, on the
    // GPU where it can (Wave 9.2) and with vImage where it can't, instead of VT converting to
    // '32BGRA' itself (5K: 7.8 → 4.6 ms a frame on an M5 Max with vImage, the copy into the
    // overlay included; BENCHMARKS "Native 4:2:0 decode", "Native 4:2:0 on the GPU").
    /// Forced on or off (tests), or nil: the toggle, read at `start`.
    private let nativeYUVOverride: Bool?
    /// Where native 4:2:0 converts (`.vImage`: the bench, tests).
    private let conversion: NativeYUVConversion
    private var wantsNativeYUV = false
    /// The session decodes to '420v' (an 8-bit 4:2:0 stream of even size, wanted, and convertible).
    private(set) var decodesNativeYUV = false
    /// The conversion and its BGRA output (made with the first '420v' session).
    private(set) var yuvConverter: NativeYUVConverter?
    /// Steps of the conversion made to fail (tests), from the next `start`.
    var nativeYUVFaults: NativeYUVFaults = []
    /// How the last frame got its BGRA (tests).
    private(set) var lastConversion: VideoConversionPath?
    /// Where each frame's path is counted (tests give their own).
    var conversionTelemetry = VideoConversionTelemetry.shared

    /// Written by VT's output handler, which runs synchronously inside
    /// DecodeFrame (no async flag) — before `decode` reads it.
    private final class DecodeResult: @unchecked Sendable {
        var status: OSStatus = noErr
        var image: CVImageBuffer?
    }

    /// `nativeYUV`: decode to 4:2:0 and convert to BGRA here (nil: `RuntimeToggle.viewerNativeYUVDecode`),
    /// where `conversion` says (the product: on the GPU where it can).
    public init(nativeYUV: Bool? = nil, conversion: NativeYUVConversion = .automatic) {
        requireHardware = false
        nativeYUVOverride = nativeYUV
        self.conversion = conversion
    }

    /// Loads native 4:2:0's GPU conversion on a background queue when the Viewer's toggle is on, so
    /// the first region doesn't wait for it (a session's decoders: `ViewerVideoDecoders`). Its
    /// kernel's first compile on a Mac takes ~1.7 s, later ones a few ms; until it's loaded,
    /// frames convert with vImage. Later calls do nothing.
    public static func prepareNativeYUV() {
        guard RuntimeToggle.viewerNativeYUVDecode.isOn else { return }
        MetalYUVKernel.prepare()
    }

    /// The hardware-only decoder `canDecodeHEVC444` probes with (Wave 7.5): BGRA out, whatever the
    /// native-YUV toggle says, so its colour check reads what it decoded.
    init(requireHardware: Bool) {
        self.requireHardware = requireHardware
        nativeYUVOverride = false
        conversion = .vImage
    }

    public func start(codec: UInt8, config: [UInt8], width: Int, height: Int) -> Bool {
        self.width = width
        self.height = height
        scalesToRegion = codec == VideoCodec.av1
        nativeFrames = false
        (codedWidth, codedHeight) = (0, 0)
        wantsNativeYUV = nativeYUVOverride ?? RuntimeToggle.viewerNativeYUVDecode.isOn
        yuvConverter = nil
        didProbeMetalAvailability = false
        switch codec {
        case VideoCodec.hevc: return startHEVC(config: config)
        case VideoCodec.av1: return startAV1(config: config)
        default: return false
        }
    }

    /// AV1: the wire config is the av1C record. It becomes the format
    /// description's sample description extension, as in an MP4 file.
    private func startAV1(config: [UInt8]) -> Bool {
        guard VTIsHardwareDecodeSupported(kCMVideoCodecType_AV1), config.count >= 5, config[0] == 0x81 else {
            return false
        }
        var desc: CMVideoFormatDescription?
        let extensions: [CFString: Any] = [
            kCMFormatDescriptionExtension_SampleDescriptionExtensionAtoms: ["av1C": Data(config)] as CFDictionary,
        ]
        guard CMVideoFormatDescriptionCreate(
            allocator: nil, codecType: kCMVideoCodecType_AV1, width: Int32(width), height: Int32(height),
            extensions: extensions as CFDictionary, formatDescriptionOut: &desc) == noErr,
              let desc else { return false }
        formatDescription = desc
        return createSession(with: desc)
    }

    private func startHEVC(config: [UInt8]) -> Bool {

        // Parse our config record back into parameter sets.
        var sets: [[UInt8]] = []
        var i = 0
        guard config.count >= 1 else { return false }
        let count = Int(config[0])
        i = 1
        for _ in 0..<count {
            guard i + 2 <= config.count else { return false }
            let len = Int(config[i]) | (Int(config[i + 1]) << 8)
            i += 2
            guard i + len <= config.count, len > 0 else { return false }
            sets.append([UInt8](config[i ..< i + len]))
            i += len
        }
        guard i == config.count, !sets.isEmpty else { return false }

        // Parameter-set pointers must stay valid for the Create call: flatten
        // into one backing array and derive pointers inside its scope.
        var desc: CMVideoFormatDescription?
        var flat: [UInt8] = []
        var offsets: [Int] = []
        for set in sets {
            offsets.append(flat.count)
            flat.append(contentsOf: set)
        }
        let sizes = sets.map(\.count)
        let status = flat.withUnsafeBufferPointer { flatBuf -> OSStatus in
            let pointers = offsets.map { flatBuf.baseAddress! + $0 }
            return pointers.withUnsafeBufferPointer { pp in
                sizes.withUnsafeBufferPointer { sp in
                    CMVideoFormatDescriptionCreateFromHEVCParameterSets(
                        allocator: nil, parameterSetCount: sets.count,
                        parameterSetPointers: pp.baseAddress!, parameterSetSizes: sp.baseAddress!,
                        nalUnitHeaderLength: 4, extensions: nil, formatDescriptionOut: &desc)
                }
            }
        }
        guard status == noErr, let desc else { return false }
        formatDescription = desc
        // darko-display Wave 10A, the motion scale (`WireCaps.videoReducedHEVC`): a stream coded
        // smaller than its region decodes at the region's size, VideoToolbox scaling each frame
        // up, as it does a reduced AV1 frame. A stream at its region's size decodes as before
        // (an encoder's block padding only ever makes the coded size larger, never smaller).
        let coded = CMVideoFormatDescriptionGetDimensions(desc)
        let picture = CMVideoFormatDescriptionGetPresentationDimensions(desc, usePixelAspectRatio: false,
                                                                        useCleanAperture: true)
        (codedWidth, codedHeight) = (Int(picture.width.rounded()), Int(picture.height.rounded()))
        scalesToRegion = Self.isReducedHEVC(codedWidth: Int(coded.width), codedHeight: Int(coded.height),
                                            width: width, height: height)
        return createSession(with: desc)
    }

    /// An HEVC stream coded smaller than its `width` × `height` region (the motion scale), by any
    /// amount either way: block padding only makes a coded size larger, so smaller always means
    /// scaled (a 16-pixel dead zone failed 80×80 at 50 %, coded 64×64).
    static func isReducedHEVC(codedWidth: Int, codedHeight: Int, width: Int, height: Int) -> Bool {
        codedWidth > 0 && codedHeight > 0 && (codedWidth < width || codedHeight < height)
    }

    /// True when `createSession` actually queried `MetalYUVKernel.canStartAutomatic` (test hook so
    /// disabled/non-4:2:0 decoders can assert zero Metal device lookup without global counters).
    var didProbeMetalAvailability = false

    private func createSession(with desc: CMVideoFormatDescription) -> Bool {
        // darko-display Wave 10C-2: native frames for the GPU composite, where asked for and the
        // stream is 8-bit 4:2:0 HEVC no larger than its region: '420v', IOSurface-backed and
        // Metal-compatible (the composite wraps its planes as textures), and no width or height,
        // so VideoToolbox outputs the coded size (a reduced stream isn't scaled up here: the
        // composite's sampler scales it). Refused, the region decodes as without.
        if wantsNativeFrames, CMFormatDescriptionGetMediaSubType(desc) == kCMVideoCodecType_HEVC,
           codedWidth > 0, codedHeight > 0, codedWidth <= width, codedHeight <= height,
           codedWidth % 2 == 0, codedHeight % 2 == 0, Self.isEightBit420(desc) {
            let attrs: [CFString: Any] = [
                kCVPixelBufferPixelFormatTypeKey: kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange,
                kCVPixelBufferIOSurfacePropertiesKey: [:] as CFDictionary,
                kCVPixelBufferMetalCompatibilityKey: true,
            ]
            var s: VTDecompressionSession?
            if VTDecompressionSessionCreate(allocator: nil, formatDescription: desc, decoderSpecification: nil,
                                            imageBufferAttributes: attrs as CFDictionary, outputCallback: nil,
                                            decompressionSessionOut: &s) == noErr, let s {
                nativeFrames = true
                decodesNativeYUV = false
                session = s
                return true
            }
            wantsNativeFrames = false
        }
        nativeFrames = false
        // AV1 at the region's size: VideoToolbox scales a reduced frame (coded smaller than the
        // region, with the region as its render size) up to it itself, which it otherwise outputs
        // at its coded size; its scaling scores as vImage's Lanczos (BENCHMARKS "reduced frames
        // for video"). HEVC as it was.
        // Native 4:2:0 only where enabled, the stream is 8-bit 4:2:0 (a 4:4:4 stream would lose
        // chroma), the region's size is even (the 4:2:0 conversions), and the conversion is viable:
        // under `.automatic`, that requires a unified-memory Metal GPU whose kernel hasn't failed
        // so discrete-GPU Macs stay on VideoToolbox's '32BGRA' rather than running vImage
        // permanently. Gate `canStartAutomatic` behind `wantsNativeYUV` and format checks so
        // disabling native YUV (e.g. default iPad or A/B OFF arm) never triggers Metal device init.
        func automaticMetalViable() -> Bool {
            if conversion != .automatic { return true }
            didProbeMetalAvailability = true
            return MetalYUVKernel.canStartAutomatic(faults: nativeYUVFaults)
        }
        if wantsNativeYUV, width % 2 == 0, height % 2 == 0, Self.isEightBit420(desc), yuvConverter == nil,
           automaticMetalViable() {
            let candidate = NativeYUVConverter(width: width, height: height, conversion: conversion, faults: nativeYUVFaults)
            if candidate?.gpuPermanentlyUnavailable == true {
                yuvConverter = nil
            } else {
                yuvConverter = candidate
            }
        }
        let yuv = wantsNativeYUV && yuvConverter != nil
        func makeSession(yuv: Bool) -> VTDecompressionSession? {
            if yuv && nativeYUVFaults.contains(.sessionAttributes) { return nil }
            var attrs: [CFString: Any] = [
                kCVPixelBufferPixelFormatTypeKey: yuv ? kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange : kCVPixelFormatType_32BGRA,
            ]
            if yuv {
                // The GPU wraps the planes as textures: IOSurface-backed and Metal-compatible.
                attrs[kCVPixelBufferIOSurfacePropertiesKey] = [:] as CFDictionary
                attrs[kCVPixelBufferMetalCompatibilityKey] = true
            }
            if scalesToRegion { (attrs[kCVPixelBufferWidthKey], attrs[kCVPixelBufferHeightKey]) = (width, height) }
            var s: VTDecompressionSession?
            guard VTDecompressionSessionCreate(
                allocator: nil, formatDescription: desc,
                decoderSpecification: requireHardware
                    ? [kVTVideoDecoderSpecification_RequireHardwareAcceleratedVideoDecoder: kCFBooleanTrue!] as CFDictionary
                    : nil,
                imageBufferAttributes: attrs as CFDictionary, outputCallback: nil,
                decompressionSessionOut: &s) == noErr else { return nil }
            return s
        }
        if yuv, let s = makeSession(yuv: true) {
            decodesNativeYUV = true
            session = s
            return true
        }
        if yuv {
            // VideoToolbox rejected the '420v' + Metal-compatible attributes: fall back once to
            // ordinary '32BGRA' rather than dropping the video region.
            wantsNativeYUV = false
            yuvConverter = nil
        }
        decodesNativeYUV = false
        guard let s = makeSession(yuv: false) else { return false }
        session = s
        return true
    }

    /// Recovery: any decode failure — a session invalidated under us
    /// (kVTInvalidSessionErr after sleep/wake or a media-engine reset) or
    /// corrupt data — rebuilds the session from the stored format
    /// description and drops frames until the next sync frame (a P-frame
    /// references state the new session doesn't have). Failures report
    /// `false`, so the engine asks the host for a sync frame (SYNC_REQUEST,
    /// §5) and, as a last resort, escalates a region that stays undecodable.
    @discardableResult
    public func decode(_ data: [UInt8], sync: Bool,
                       onPixels: (_ pixels: UnsafeRawBufferPointer, _ bytesPerRow: Int) -> Void) -> Bool {
        decode(data, sync: sync, onPixels: onPixels, onNativeFrame: { _ in })
    }

    /// `decode`, a native frame (`nativeFrames`) going to `onNativeFrame` as VideoToolbox gave it.
    @discardableResult
    public func decode(_ data: [UInt8], sync: Bool,
                       onPixels: (_ pixels: UnsafeRawBufferPointer, _ bytesPerRow: Int) -> Void,
                       onNativeFrame: (_ frame: CVPixelBuffer) -> Void) -> Bool {
        guard let formatDescription, !data.isEmpty else { return false }
        if awaitingSync && !sync { return false }
        if session == nil, !createSession(with: formatDescription) { return false }
        guard let session else { return false }
        // Decode is synchronous (the output handler runs before DecodeFrame
        // returns), so the block buffer can borrow `data`'s storage instead
        // of allocating and copying it (kCFAllocatorNull: never freed by CM).
        let result = DecodeResult()
        let status: OSStatus = data.withUnsafeBytes { src -> OSStatus in
            var blockBuffer: CMBlockBuffer?
            guard CMBlockBufferCreateWithMemoryBlock(
                allocator: nil, memoryBlock: UnsafeMutableRawPointer(mutating: src.baseAddress!),
                blockLength: data.count, blockAllocator: kCFAllocatorNull,
                customBlockSource: nil, offsetToData: 0, dataLength: data.count,
                flags: 0, blockBufferOut: &blockBuffer) == noErr, let blockBuffer else { return -1 }
            var sampleBuffer: CMSampleBuffer?
            var sampleSize = data.count
            guard CMSampleBufferCreateReady(
                allocator: nil, dataBuffer: blockBuffer, formatDescription: formatDescription,
                sampleCount: 1, sampleTimingEntryCount: 0, sampleTimingArray: nil,
                sampleSizeEntryCount: 1, sampleSizeArray: &sampleSize,
                sampleBufferOut: &sampleBuffer) == noErr, let sampleBuffer else { return -1 }
            let submit = VTDecompressionSessionDecodeFrame(
                session, sampleBuffer: sampleBuffer, flags: [], infoFlagsOut: nil
            ) { status, _, imageBuffer, _, _ in
                // Synchronous decode: runs inline before DecodeFrame returns.
                result.status = status
                result.image = imageBuffer
            }
            return submit != noErr ? submit : result.status
        }
        func rebuild() {
            VTDecompressionSessionInvalidate(session)
            self.session = nil
            awaitingSync = true
            _ = createSession(with: formatDescription) // retried lazily if this fails
        }
        guard status == noErr, let imageBuffer = result.image else {
            rebuild()
            return false
        }
        if nativeFrames {
            // The GPU composite's: handed over as decoded (it retains what it keeps). One that
            // isn't what the composite reads — not the stream's picture size, not two-plane
            // '420v' — would be every frame's (a rebuilt native session decodes alike, and the
            // region fails at 2 s): native frames end for the region instead, once, and its
            // session is rebuilt for BGRA at the region's size. This frame is lost like any a
            // rebuilt session can't decode (so the engine asks for a sync frame).
            guard Self.isNativeFrame(imageBuffer, width: codedWidth, height: codedHeight), !nativeFrameMismatch else {
                endNativeFrames()
                return false
            }
            awaitingSync = false
            conversionTelemetry.record(.native, gpuWaitUS: 0)
            onNativeFrame(imageBuffer)
            return true
        }
        guard CVPixelBufferGetWidth(imageBuffer) == width, CVPixelBufferGetHeight(imageBuffer) == height else {
            rebuild()
            return false
        }
        awaitingSync = false
        if CVPixelBufferGetPixelFormatType(imageBuffer) == kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange {
            // Native 4:2:0: converted into the converter's packed BGRA (it locks the buffer only
            // for vImage; the GPU reads the planes in place).
            guard let converter = yuvConverter, let path = converter.convert(imageBuffer) else {
                fallBackToBGRA()
                return false
            }
            lastConversion = path
            conversionTelemetry.record(path, gpuWaitUS: converter.lastGPUWaitUS)
            onPixels(converter.output, width * 4)
            if converter.gpuPermanentlyUnavailable {
                // Automatic GPU conversion became permanently unavailable after this region started
                // (async compile resolved `.unavailable` or repeated GPU errors hit the failure
                // limit): switch once to '32BGRA' instead of staying on vImage for the session,
                // returning false so the engine requests a sync frame for the rebuilt session.
                fallBackToBGRA()
                return false
            }
            return true
        }
        // Hand the engine the decoder's own buffer and stride — it blits
        // straight into the canvas (copying into a tight array first would
        // be a full extra frame copy per frame).
        CVPixelBufferLockBaseAddress(imageBuffer, .readOnly)
        defer { CVPixelBufferUnlockBaseAddress(imageBuffer, .readOnly) }
        guard let base = CVPixelBufferGetBaseAddress(imageBuffer) else { return false }
        lastConversion = .bgra
        conversionTelemetry.record(.bgra, gpuWaitUS: 0)
        let stride = CVPixelBufferGetBytesPerRow(imageBuffer)
        onPixels(UnsafeRawBufferPointer(start: base, count: stride * (height - 1) + width * 4), stride)
        return true
    }

    /// Neither the GPU nor vImage converted a '420v' frame: decode to '32BGRA' from here on, as
    /// without the toggle. The frame is lost like any undecodable one: `decode` reports false, so
    /// the engine asks for the sync frame the rebuilt session starts from.
    private func fallBackToBGRA() {
        wantsNativeYUV = false
        yuvConverter = nil
        if let session { VTDecompressionSessionInvalidate(session) }
        session = nil
        awaitingSync = true
        if let formatDescription { _ = createSession(with: formatDescription) } // retried lazily if this fails
    }

    public func stop() {
        if let session {
            VTDecompressionSessionInvalidate(session)
        }
        session = nil
        formatDescription = nil
        yuvConverter = nil
        decodesNativeYUV = false
        nativeFrames = false
    }

    // MARK: - Native frames (darko-display Wave 10C-2)

    public func requestNativeFrames() { wantsNativeFrames = true }

    public var deliversNativeFrames: Bool { nativeFrames }

    /// Every native frame fails its check (tests: VideoToolbox handing over another size or format).
    var nativeFrameMismatch = false

    /// What the GPU composite reads: two-plane '420v' at the stream's picture size.
    static func isNativeFrame(_ image: CVPixelBuffer, width: Int, height: Int) -> Bool {
        CVPixelBufferGetWidth(image) == width && CVPixelBufferGetHeight(image) == height
            && CVPixelBufferGetPixelFormatType(image) == kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange
            && CVPixelBufferGetPlaneCount(image) == 2
    }

    /// The GPU's own time on the last frame native 4:2:0 converted on the GPU, µs (0: none; the bench).
    public var lastConversionGPUTimeUS: UInt64 { yuvConverter?.lastGPUTimeUS ?? 0 }

    /// Back to the region's own BGRA (the engine's GPU composite gave up): a native session is
    /// rebuilt as one without native frames, and like any rebuilt session it drops frames until
    /// the next sync frame (`decode` reports them undecodable, so the engine asks for one).
    public func endNativeFrames() {
        wantsNativeFrames = false
        guard nativeFrames else { return }
        nativeFrames = false
        if let session { VTDecompressionSessionInvalidate(session) }
        session = nil
        awaitingSync = true
        if let formatDescription { _ = createSession(with: formatDescription) } // retried lazily if this fails
    }

    // MARK: - Native 4:2:0 (Wave 8.2)

    /// Whether `desc` is an 8-bit 4:2:0 stream, from its `hvcC` or `av1C` record (the
    /// sample description's atoms); anything else, or no record, isn't.
    static func isEightBit420(_ desc: CMFormatDescription) -> Bool {
        guard let atoms = CMFormatDescriptionGetExtension(
            desc, extensionKey: kCMFormatDescriptionExtension_SampleDescriptionExtensionAtoms) as? [String: Any] else {
            return false
        }
        return isEightBit420(hvcC: atoms["hvcC"] as? Data, av1C: atoms["av1C"] as? Data)
    }

    /// `hvcC`: chromaFormat (byte 16, low 2 bits: 1 = 4:2:0) and both bit depths minus 8
    /// (bytes 17 and 18, low 3 bits) zero. `av1C` (byte 2): not high bit depth, not
    /// monochrome, subsampled across and down.
    static func isEightBit420(hvcC: Data?, av1C: Data?) -> Bool {
        if let hvcC, hvcC.count >= 19 {
            let b = hvcC.startIndex
            return hvcC[b + 16] & 0x03 == 1 && hvcC[b + 17] & 0x07 == 0 && hvcC[b + 18] & 0x07 == 0
        }
        if let av1C, av1C.count >= 3 {
            let flags = av1C[av1C.startIndex + 2]
            return flags & 0x40 == 0 && flags & 0x10 == 0 && flags & 0x08 != 0 && flags & 0x04 != 0
        }
        return false
    }

    deinit {
        stop()
    }
}
