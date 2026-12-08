// replay --mode loop: host engine -> seeded faults -> viewer engine over
// virtual time, then the §7 settle and the golden canvas check.
import Foundation
import GlassActAV1
import GlassActAV1Decode
import GlassActCodec
import GlassActCore
import GlassActHybridVideo
import GlassActTransport
import GlassActWire

func cmdReplayLoop(_ reader: ScapReader, traceName: String, opts: Options) throws {
    var faults = FaultConfig()
    faults.dropPermille = opts.int("drop", 0) * 10
    faults.dupPermille = opts.int("dup", 0) * 10
    faults.reorderPermille = opts.int("reorder", 0) * 10
    faults.seed = UInt64(opts.int("seed", 1))
    if let latency = opts.span("latency") {
        faults.latencyMinUS = UInt64(latency.lo) * 1000
        faults.latencyMaxUS = UInt64(latency.hi) * 1000
    }
    // --power-save lo-hi: Wi-Fi power save on the viewer's downlink, a
    // jittery path with no bottleneck (FaultConfig.powerSaveWakeMinUS).
    if let wake = opts.span("power-save") {
        faults.powerSaveWakeMinUS = UInt64(wake.lo) * 1000
        faults.powerSaveWakeMaxUS = UInt64(wake.hi) * 1000
        faults.powerSaveIdleUS = UInt64(opts.int("power-save-idle-ms", 50)) * 1000
    }

    let width = reader.header.width
    let height = reader.header.height
    let link: any ReplayLink
    // The bottleneck's rate (bytes/s): --link-mbit, or --link-kbit for under 1 Mbit/s.
    let hasLink = opts.has("link-mbit") || opts.has("link-kbit")
    let linkRate = opts.has("link-kbit") ? opts.int("link-kbit", 2000) * 1000 / 8 : opts.int("link-mbit", 2) * 1_000_000 / 8
    // --link-mbit: one bottleneck for everything the host sends (tile
    // datagrams, video, control), with a deep buffer, as on airline Wi-Fi.
    // --quic-sender: the Host's sends into it shaped as the shipping QUIC
    // stack shapes them (ReplayLink.swift).
    if opts.has("quic-sender") {
        let rate = linkRate
        let bufferMS = opts.int("link-buffer-ms", 2000)
        let hostWake = opts.span("power-save-host")
        if hostWake != nil { faults.powerSaveIdleUS = UInt64(opts.int("power-save-idle-ms", 50)) * 1000 }
        // --link-steps: the rate over virtual time; its blackouts are fixed stalls (validated: not
        // with --stall-ms)
        let steps = try opts.string("link-steps").map { try LinkSteps($0, baseBytesPerSecond: rate) }
        let blackouts = steps.flatMap { $0.blackoutsUS.isEmpty ? nil : QUICSenderLink.Stalls(windowsUS: $0.blackoutsUS) }
        // --loss / --burst-loss / --loss-dir and --uplink-*: the lossy path and the Viewer → Host
        // direction (ReplayPathLoss.swift); nil without them, the model as before.
        let pathLoss = try PathLoss.make(loss: opts.string("loss"), burst: opts.string("burst-loss"),
                                         direction: opts.string("loss-dir"))
        var uplink: Uplink?
        if opts.has("uplink-mbit") || opts.has("uplink-kbit") || opts.has("uplink-latency") {
            var up = Uplink()
            if opts.has("uplink-mbit") || opts.has("uplink-kbit") {
                let upRate = opts.has("uplink-kbit") ? opts.int("uplink-kbit", 1000) * 1000 / 8 : opts.int("uplink-mbit", 1) * 1_000_000 / 8
                up.bytesPerSecond = upRate
                up.bufferBytes = upRate * opts.int("uplink-buffer-ms", bufferMS) / 1000
            }
            up.latencyUS = opts.span("uplink-latency").map { Uplink.Span(lo: UInt64($0.lo) * 1000, hi: UInt64($0.hi) * 1000) }
            uplink = up
        }
        link = QUICSenderLink(faults: faults, bytesPerSecond: rate, bufferBytes: rate * bufferMS / 1000,
                              fixedCwnd: opts.has("quic-cwnd-kb") ? opts.int("quic-cwnd-kb", 128) * 1024 : nil,
                              hostPowerSave: hostWake.map { (UInt64($0.lo) * 1000, UInt64($0.hi) * 1000) },
                              stackPaces: opts.has("quic-pacer"),
                              stackMaxBurst: opts.int("quic-pace-burst-kb", 0) * 1024,
                              stackThinLinkBurst: opts.has("quic-pace-burst-adaptive"),
                              stalls: opts.span("stall-ms").map { stall in
                                  let every = opts.span("stall-every-ms") ?? (1500, 6000)
                                  return QUICSenderLink.Stalls(
                                      lengthUS: (UInt64(stall.lo) * 1000, UInt64(stall.hi) * 1000),
                                      gapUS: (UInt64(every.lo) * 1000, UInt64(every.hi) * 1000), seed: faults.seed)
                              } ?? blackouts,
                              steps: steps, pathLoss: pathLoss, uplink: uplink)
    } else {
        let inProc = InProcLink(faults: faults)
        if hasLink {
            let rate = linkRate
            let bufferMS = opts.int("link-buffer-ms", 2000)
            inProc.bottleneck = .init(bytesPerSecond: rate, bufferBytes: rate * bufferMS / 1000)
        }
        link = inProc
    }
    // --video mock (deterministic rig codec), vt (hardware HEVC) or av1
    // (libaom, decoded in hardware as the Viewer does, else with libaom) —
    // real codecs are nondeterministic in bytes but still byte-exact at settle.
    let videoMode = opts.string("video") // nil | mock | vt | av1
    var encoderFactory: ((UInt8) -> any VideoRegionEncoder?)?
    var decoderFactory: (() -> any VideoRegionDecoder)?
    var hostCodecs: [UInt8] = []
    // --video hybrid: each frame's qindex and whether it's a key frame (the encoder's threads)
    final class HybridLog: @unchecked Sendable {
        let lock = NSLock()
        var qindex: [Int] = [], keys = 0, keyQindex: [Int] = []
    }
    let hybridLog = HybridLog()
    // --fault-decode / --fault-reset / --fault-dissolve (ReplayVideoFaults), and with the hybrid
    // the check that every frame shown is the encoder's picture (also --check-pictures)
    let videoFaults = ReplayVideoFaults()
    func counts(_ name: String) -> [Int] {
        (opts.string(name) ?? "").split(separator: ",").compactMap { Int($0.trimmingCharacters(in: .whitespaces)) }
    }
    videoFaults.decodeAt = Set(counts("fault-decode"))
    videoFaults.resetAt = counts("fault-reset").sorted()
    videoFaults.dissolveAt = counts("fault-dissolve").sorted()
    videoFaults.armed()
    videoFaults.checksPictures = videoMode == "hybrid" && (videoFaults.active || opts.has("check-pictures"))
        && !opts.has("no-check-pictures")
    let resetUntold = opts.has("fault-reset-untold")
    videoFaults.armed()
    videoFaults.now = { link.nowUS }
    var viewerCodecs: [UInt8] = []
    var viewerExtraCaps: UInt32 = 0
    // --decoder: the Viewer's AV1 decoder (--video hybrid); the own decoders made, for their stats
    let viewerDecoder = opts.string("decoder")
    if viewerDecoder != nil && videoMode != "hybrid" { throw BenchError("--decoder: with --video hybrid") }
    var ownDecoders: [OwnAV1RegionDecoder] = []
    let vtPipeline = BenchVTPipeline()
    let score = ReplayVideoScore()
    score.now = { link.nowUS }
    score.scoreEvery = opts.int("score-every", 4)
    if opts.has("score-rgb-every") {
        score.rgbEvery = opts.int("score-rgb-every", 30)
        score.ssimu2 = try SSIMULACRA2Scorer.make(setting: nil)
    }
    // --chroma 444: the hybrid's 4:4:4 streams (our decoder shows them)
    let chroma = opts.string("chroma") ?? "420"
    guard chroma == "420" || chroma == "444" else { throw BenchError("--chroma \(chroma): 420 or 444") }
    let c444 = chroma == "444"
    if c444 && videoMode != "hybrid" { throw BenchError("--chroma 444: with --video hybrid") }
    if c444 && (opts.string("decoder") ?? "own") != "own" { throw BenchError("--chroma 444: --decoder own (VideoToolbox decodes no 4:4:4)") }
    vtPipeline.score = score
    // the Viewer's decoder, scored (real codecs)
    func scored(_ d: any VideoRegionDecoder) -> any VideoRegionDecoder { ScoringDecoder(d, score) }
    if opts.has("max-qp") { vtPipeline.defaultMaxFrameQP = opts.int("max-qp", 34) }
    if opts.has("min-encoder-cap") { vtPipeline.minEncoderCap = opts.int("min-encoder-cap", 2000) * 1000 }
    switch videoMode {
    case nil:
        break
    case "mock":
        encoderFactory = { MockVideoEncoder(codecID: $0) }
        decoderFactory = { MockVideoDecoder() }
        hostCodecs = [MockVideoEncoder.mockCodecID]
        viewerCodecs = [MockVideoEncoder.mockCodecID]
    case "vt":
        encoderFactory = {
            $0 == VideoCodec.hevc ? BenchPipelinedEncoder(VTHEVCRegionEncoder(callbackQueue: .main), vtPipeline) : nil
        }
        decoderFactory = { scored(VTRegionDecoder()) }
        hostCodecs = [VideoCodec.hevc]
        viewerCodecs = [VideoCodec.hevc]
        // VideoToolbox scales a reduced HEVC stream up, as the apps' Viewer offers (Wave 10A).
        viewerExtraCaps = WireCaps.videoReducedHEVC
    case "av1":
        guard AOMRegionEncoder.isAvailable else { throw BenchError("--video av1 needs Apple silicon (libaom is arm64 only)") }
        encoderFactory = {
            guard $0 == VideoCodec.av1 else { return nil }
            let aom = AOMRegionEncoder(callbackQueue: .main)
            aom.vbr = opts.has("av1-vbr")
            aom.targetPercent = opts.int("av1-target-pct", 40)
            if opts.has("av1-qmax") { aom.quantizerCeiling = opts.int("av1-qmax", 42) }
            return BenchPipelinedEncoder(aom, vtPipeline)
        }
        // The Viewer's path, hardware decode, where this Mac has it.
        decoderFactory = { scored(VTRegionDecoder.canDecodeAV1 ? VTRegionDecoder() as any VideoRegionDecoder : AOMRegionDecoder()) }
        hostCodecs = [VideoCodec.av1]
        viewerCodecs = [VideoCodec.av1]
    case "hybrid":
        // The Metal/CPU hybrid AV1 encoder (GlassActHybridVideo) in libaom's place, at libaom's
        // aim; decoded as the Viewer decodes AV1.
        guard #available(macOS 27, *), HybridRegionEncoder.isAvailable else {
            throw BenchError("--video hybrid needs macOS 27 and an Apple-silicon GPU")
        }
        let fixed = opts.has("hybrid-q") ? opts.int("hybrid-q", 20) : nil
        guard let colour = I420Converter.Colour(rawValue: opts.string("hybrid-colour") ?? "bt709Full") else {
            throw BenchError("--hybrid-colour: \(I420Converter.Colour.allCases.map(\.rawValue).joined(separator: ", "))")
        }
        let targetPct = opts.int("av1-target-pct", 40)
        let qmax = opts.has("av1-qmax") ? opts.int("av1-qmax", 42) : nil
        let keyBudgetMS = opts.int("hybrid-key-ms", 0), minQ = opts.int("hybrid-min-qindex", -1)
        let keyLinkMS = opts.int("hybrid-key-link-ms", 0)
        let fastCDEF = opts.has("hybrid-fast-cdef")
        let useComplexity = !opts.has("no-key-complexity")
        encoderFactory = {
            guard $0 == VideoCodec.av1 else { return nil }
            let h = HybridRegionEncoder(callbackQueue: .main, colour: colour, chroma444: c444)
            h.fixedQindex = fixed.map { $0 == 63 ? 255 : 4 * $0 }
            h.targetPercent = targetPct
            h.quantizerCeiling = qmax
            if keyBudgetMS > 0 { h.keyBudgetUS = UInt64(keyBudgetMS) * 1000 }
            if minQ >= 0 { h.minQindex = minQ }
            if keyLinkMS > 0 { h.keyLinkUS = UInt64(keyLinkMS) * 1000 }
            h.useKeyComplexity = useComplexity
            let planes = videoFaults.checksPictures  // (the reconstruction too)
            if planes || fastCDEF {
                h.configure = { e in
                    if planes { e.returnsPlanes = true }
                    if fastCDEF { e.newPictureEffort?.cdef = true }
                }
            }
            h.onWritten = { frame, key, seconds in
                videoFaults.written(frame, key: key, seconds: seconds)
                let q = frame.timing.qindex
                hybridLog.lock.withLock {
                    hybridLog.qindex.append(q)
                    if key {
                        hybridLog.keys += 1
                        hybridLog.keyQindex.append(q)
                    }
                }
            }
            return BenchPipelinedEncoder(h, vtPipeline)
        }
        switch viewerDecoder ?? (c444 ? "own" : VTRegionDecoder.canDecodeAV1 ? "vt" : "aom") {
        case "vt":
            guard VTRegionDecoder.canDecodeAV1 else { throw BenchError("--decoder vt: this Mac has no hardware AV1 decode") }
            decoderFactory = { scored(VTRegionDecoder()) }
        case "aom":
            guard AOMRegionEncoder.isAvailable else { throw BenchError("--decoder aom needs Apple silicon (libaom is arm64 only)") }
            decoderFactory = { scored(AOMRegionDecoder()) }
        default:
            decoderFactory = {
                let d = OwnAV1RegionDecoder()
                ownDecoders.append(d)
                return scored(d)
            }
        }
        hostCodecs = [VideoCodec.av1]
        viewerCodecs = [VideoCodec.av1]
    case "av1-hevc":
        // The product's pair: the Host prefers AV1 and falls back to HEVC on a
        // thin link (LinkRoomPolicy), or keeps AV1 under --prefer-smoothness; the
        // Viewer decodes both in hardware.
        guard AOMRegionEncoder.isAvailable, VTRegionDecoder.canDecodeAV1 else {
            throw BenchError("--video av1-hevc needs Apple silicon with hardware AV1 decode")
        }
        encoderFactory = {
            switch $0 {
            case VideoCodec.av1:
                let aom = AOMRegionEncoder(callbackQueue: .main)
                aom.targetPercent = opts.int("av1-target-pct", 40)
                return BenchPipelinedEncoder(aom, vtPipeline)
            case VideoCodec.hevc:
                return BenchPipelinedEncoder(VTHEVCRegionEncoder(callbackQueue: .main), vtPipeline)
            default:
                return nil
            }
        }
        decoderFactory = { scored(VTRegionDecoder()) }
        hostCodecs = [VideoCodec.av1, VideoCodec.hevc]
        viewerCodecs = [VideoCodec.av1, VideoCodec.hevc]
    case "hybrid-hevc":
        // The shipping pair: the Host prefers Glass Act's AV1 (the hybrid) and falls back to
        // HEVC on a thin link (LinkRoomPolicy); the Viewer decodes both in hardware. The hybrid's
        // kernels compile before the replay (the Host offers it only once they have).
        guard #available(macOS 27, *), HybridRegionEncoder.isAvailable, VTRegionDecoder.canDecodeAV1 else {
            throw BenchError("--video hybrid-hevc needs macOS 27, an Apple-silicon GPU and hardware AV1 decode")
        }
        let prepared = DispatchSemaphore(value: 0)
        HybridRegionEncoder.prepare { _ in prepared.signal() }
        prepared.wait()
        guard HybridRegionEncoder.isReady else { throw BenchError("--video hybrid-hevc: the hybrid's kernels didn't compile") }
        encoderFactory = {
            switch $0 {
            case VideoCodec.av1: BenchPipelinedEncoder(HybridRegionEncoder(callbackQueue: .main), vtPipeline)
            case VideoCodec.hevc: BenchPipelinedEncoder(VTHEVCRegionEncoder(callbackQueue: .main), vtPipeline)
            default: nil
            }
        }
        decoderFactory = { scored(VTRegionDecoder()) }
        hostCodecs = [VideoCodec.av1, VideoCodec.hevc]
        viewerCodecs = [VideoCodec.av1, VideoCodec.hevc]
    default:
        throw BenchError("--video expects mock, vt, av1, hybrid, av1-hevc or hybrid-hevc")
    }
    if videoFaults.active, let real = decoderFactory {
        // (real() made the own decoder last, when it's ours)
        let own = viewerDecoder == "own" || c444
        decoderFactory = { FaultingDecoder(real(), videoFaults, checking: own ? ownDecoders.last : nil) }
    }
    let host = HostEngine(width: width, height: height, transport: link.hostTransport,
                          videoEncoderFactory: encoderFactory,
                          videoCodecPreference: hostCodecs,
                          videoAV1FromGlassAct: videoMode == "hybrid" || videoMode == "hybrid-hevc")
    if opts.has("no-handoff") { host.overlayHandoff = false }
    if opts.has("no-codec-upgrade") { host.upgradesLiveRegions = false }
    // The resolution rung (§4.9): the app would halve the capture here; the
    // loop only reports when it would have.
    nonisolated(unsafe) var autoScaleUS: UInt64?
    host.onScalePressureConstrained = {
        guard autoScaleUS == nil else { return }
        autoScaleUS = link.nowUS
        print("  auto-scale at \(String(format: "%.1f", Double(link.nowUS) / 1e6)) s: \(host.scaleReason)")
    }
    if opts.has("no-fresh-queue") { host.freshQueueSignal = false }
    if opts.has("no-link-reports") { host.requestDeliveryReports = false }
    if opts.has("handoff-ms") { host.handoffStillUS = UInt64(opts.int("handoff-ms", 1000)) * 1000 }
    if opts.has("limit-mbit") { host.rateLimit = .megabits(opts.int("limit-mbit", 25)) }
    if opts.has("vp8l-effort") { host.vp8lEffort = Int32(opts.int("vp8l-effort", 4)) }
    if opts.has("keyframe-effort") { host.keyframeEffort = Int32(opts.int("keyframe-effort", 4)) }
    let viewer = ViewerEngine(transport: link.viewerTransport, videoDecoderFactory: decoderFactory,
                              supportedVideoCodecs: viewerCodecs, extraVideoCaps: viewerExtraCaps)
    var viewerFailure: String?
    viewer.onFailed = { reason in
        viewerFailure = reason
        print("  VIEWER FAILED at \(link.nowUS / 1000) ms: \(reason)")
    }
    // CPU time per engine entry point (single-threaded rig: wall ≈ CPU).
    // Section-5 perf work is judged on these (BENCHMARKS.md).
    final class LoopTimings {
        var hostEncode: UInt64 = 0, hostControl: UInt64 = 0, hostTick: UInt64 = 0
        var viewerDatagram: UInt64 = 0, viewerVideo: UInt64 = 0
        var viewerControl: UInt64 = 0, viewerTick: UInt64 = 0
        var encodeSamplesUS: [Double] = []
    }
    let timings = LoopTimings()
    @inline(__always) func timed(_ bucket: inout UInt64, _ body: () -> Void) {
        let t0 = DispatchTime.now().uptimeNanoseconds
        body()
        bucket &+= DispatchTime.now().uptimeNanoseconds &- t0
    }
    link.setHandlers(
        hostControl: { data in timed(&timings.hostControl) { host.handleControl(data, nowUS: link.nowUS) } },
        viewerControl: { data in timed(&timings.viewerControl) { viewer.handleControl(data, nowUS: link.nowUS) } },
        viewerDatagram: { data in timed(&timings.viewerDatagram) { viewer.handleDatagram(data, nowUS: link.nowUS) } },
        viewerVideo: { data in timed(&timings.viewerVideo) { viewer.handleVideo(data, nowUS: link.nowUS) } })
    // Mock delivers inside encode(); VT delivers later, from its own threads,
    // onto the main queue (this rig's engine queue). Every submitted frame is
    // delivered before virtual time moves on (BenchVTPipeline).
    func drainVTOutput() {
        if videoMode == "vt" || videoMode == "av1" || videoMode == "av1-hevc" || videoMode == "hybrid" || videoMode == "hybrid-hevc" { vtPipeline.drain() }
    }

    // Video coverage: how much of the replay's screen-time the viewer
    // presented from lossy video rather than its exact canvas (sampled every
    // 16 ms of virtual time while frames play).
    var coverageSamples = 0, coverageVideoTiles = 0, sampling = false
    var nextCoverageSampleUS: UInt64 = 0
    // Bottleneck queueing delay, sampled every 10 ms of virtual time.
    var backlogSamplesUS: [UInt64] = []
    var nextBacklogSampleUS: UInt64 = 0
    let timeline = opts.has("timeline")
    var nextTimelineUS: UInt64 = 0
    // The governor's rate every 100 ms of virtual time while frames play.
    var governorSamples: [Int] = []
    var nextGovernorSampleUS: UInt64 = 0
    // The datagram pace rate (PaceController) every 100 ms while frames play.
    var paceSamples: [Int] = []
    var nextPaceSampleUS: UInt64 = 0
    // The tile bytes sent in the 1 s after each video dissolve (DissolveBursts), looked at every step.
    var dissolveBursts = DissolveBursts()
    // Each settle, motion stops → exact (SettleEpisodes): the still periods and the settle after
    // the last frame, opened and closed with their time to exact (driveStill, the §7 settle); the
    // bottleneck's queue is sampled every step while one is open.
    var settleEpisodes = SettleEpisodes()
    func settleCounters() -> SettleEpisodes.Counters {
        .init(tileBytes: host.stats.tileBytesOut, tiles: host.stats.tilesSent, keyframeBytes: host.stats.keyframeBytesSent)
    }
    // the video faults that come by the Host's frame count
    var hostResetDueUS: UInt64?
    func videoFaultsTick() {
        let sent = host.stats.videoFramesSent
        if let n = videoFaults.resetAt.first, sent >= n {
            videoFaults.resetAt.removeFirst()
            // the stream fails: what's in flight is lost, the Viewer hears of it now, the Host
            // (its encode queue) later; what it sends meanwhile goes on the replacement stream
            videoFaults.noteReset(lost: link.dropVideoInFlight())
            viewer.resetVideoStream()
            // (--fault-reset-untold: never; the region recovers in place from a sync request)
            hostResetDueUS = resetUntold ? nil : link.nowUS + 20_000
        }
        if let due = hostResetDueUS, link.nowUS >= due {
            hostResetDueUS = nil
            host.videoChannelReset()
        }
        if let n = videoFaults.dissolveAt.first, sent >= n {
            videoFaults.dissolveAt.removeFirst()
            if host.activeVideoRegionCount > 0 {
                videoFaults.noteDissolve()
                // (the Host's dissolve on a lost stream, with the stream kept: a full repaint, and
                // the region re-forms on the next churn)
                host.videoChannelReset()
            }
        }
    }
    // The app's drain while captures are quiet (HostController.drainPendingWhileStatic): once no
    // frame has come for 100 ms and the engine still has deliverable work, it ticks the encoder on
    // the last frame (full scan) at ~30 Hz. Event-paced traces (desk, typing) leave a deferred
    // change waiting for the next frame otherwise, 500 ms on desk. Set once frames flow;
    // --no-app-drain turns it off (the rig before Wave 1b).
    var appDrainTick: ((UInt64) -> Void)?
    // Event → shown (ReplayEventShown), checked every step once frames flow.
    var eventCheck: ((UInt64) -> Void)?
    func drive(untilUS: UInt64) {
        var t = link.nowUS
        while t < untilUS {
            t = min(t + 1_000, untilUS)
            link.advance(toUS: t)
            drainVTOutput()
            if videoFaults.active { videoFaultsTick() }
            timed(&timings.viewerTick) { viewer.tick(nowUS: link.nowUS) }
            timed(&timings.hostTick) { host.tick(nowUS: link.nowUS) }
            appDrainTick?(link.nowUS)
            eventCheck?(link.nowUS)
            dissolveBursts.observe(nowUS: link.nowUS, dissolved: host.stats.videoRegionsDissolved,
                                   tileBytes: host.stats.tileBytesOut, tiles: host.stats.tilesSent)
            if settleEpisodes.isOpen && link.bottleneckShape != nil { settleEpisodes.sample(queueUS: link.bottleneckBacklogUS) }
            if timeline && t >= nextTimelineUS {
                nextTimelineUS = t + 1_000_000
                print("  t=\(t / 1_000_000)s video \(viewer.overlayVisibleTileCount) region \(host.activeVideoRegionCount) "
                      + "reveal \(host.stats.overlayHandoffReveals) record \(host.stats.overlayHandoffRecords) "
                      + "tiles \(host.stats.tilesSent) owed \(host.pendingRepaintTiles) open \(host.openBatchCount) "
                      + "formed \(host.stats.videoRegionsFormed) vframes \(host.stats.videoFramesSent) "
                      + "bytes \(host.stats.bytesOut / 1_000_000) MB gov \(host.stats.governorRate / 1000) KB/s "
                      + "duty \(host.stats.encodeDutyPercent)% ackDelay \(host.ackDelayUS / 1000) ms "
                      + "viewer \(viewer.state) acks \(viewer.stats.acksSent) rx \(viewer.stats.datagramsReceived) "
                      + "vrate \(String(format: "%.2f", Double(host.videoRate.rate * 8) / 1e6)) Mbit/s "
                      + "vcap \(host.videoRate.bitrateCap.map { String(format: "%.2f", Double($0) / 1e6) } ?? "none") "
                      + "backoffs \(host.videoRate.backoffs) vskips \(host.stats.videoBacklogSkips) "
                      + "netq \((host.videoNetworkQueueUS ?? 0) / 1000) ms "
                      + "ldeliv \(String(format: "%.2f", Double(host.linkDeliveredBytesPerSecond * 8) / 1e6)) lcap \(String(format: "%.2f", Double(host.linkCapacityBytesPerSecond * 8) / 1e6))",
                      terminator: "")
                let gov: String = " deferred \(host.stats.governorDeferredTiles) govq \(host.stats.governorQueueUS / 1000) ms "
                    + "cuts \(host.stats.governorQueueCuts)/\(host.stats.governorSevereCuts)/\(host.stats.governorLossCuts)"
                print(gov + (host.contentPaused ? " PAUSED" : ""))
            }
            if sampling && !host.contentPaused && host.stats.governorRate > 0 && t >= nextGovernorSampleUS {
                nextGovernorSampleUS = t + 100_000
                governorSamples.append(host.stats.governorRate)
            }
            if sampling && !host.contentPaused && t >= nextPaceSampleUS {
                nextPaceSampleUS = t + 100_000
                // What datagrams leave at: the engine's pace, the stack's share where that's lower.
                paceSamples.append(host.stats.datagramPaceRate)
            }
            if link.bottleneckShape != nil && t >= nextBacklogSampleUS {
                nextBacklogSampleUS = t + 10_000
                backlogSamplesUS.append(link.bottleneckBacklogUS)
            }
            if sampling && t >= nextCoverageSampleUS {
                nextCoverageSampleUS = t + 16_000
                coverageSamples += 1
                coverageVideoTiles += viewer.overlayVisibleTileCount
            }
        }
    }

    host.start(nowUS: 0)
    drive(untilUS: 300_000)
    // A long or lossy path (a 150 ms relay with power save, --uplink-latency, a HELLO --loss lost
    // and sent again a PTO on) may need longer: up to 5 s, 50 ms at a time. (A run done by 300 ms
    // runs as it always did.)
    while !(host.state == .running && viewer.state == .running) && link.nowUS < 5_000_000 {
        drive(untilUS: link.nowUS + 50_000)
    }
    guard host.state == .running && viewer.state == .running else { throw BenchError("handshake failed") }
    if link.nowUS > 300_000 { print("  handshake: \(link.nowUS / 1000) ms (past the usual 300)") }
    if opts.has("prefer-smoothness") {
        // The Viewer's Prefer Smooth Motion: QUALITY preference 2, over the
        // link, before the first region forms.
        viewer.sendQualityPolicy(presentedScalePct: 100, floor: 0, preferSharpness: false, preferSmoothness: true)
        drive(untilUS: link.nowUS + 300_000)
    }

    let frameBuf = UnsafeMutableRawBufferPointer.allocate(byteCount: width * height * 4, alignment: 64)
    defer { frameBuf.deallocate() }
    var lastFrame = [UInt8](repeating: 0, count: width * height * 4)
    var rects: [DirtyRect] = []
    var baseTS: UInt64?
    var frames = 0
    var replayStartUS = link.nowUS + 16_000
    sampling = true

    // Time to exact: once the screen stops changing for `stillGapUS`, how
    // long until the viewer shows the host's frame exactly (canvas
    // byte-identical, no video over it). Checked every 50 ms of virtual
    // time inside each still period, until exact.
    let stillGapUS: UInt64 = 500_000
    var exactAfterUS: [UInt64] = []
    var stillPeriods = 0
    var stillPeriodLog: [UInt64?] = [] // the first 12, in order (nil: not exact within it)
    func viewerExact() -> Bool {
        guard viewer.overlayVisibleTileCount == 0 else { return false }
        return viewer.withCanvas { canvas in
            lastFrame.withUnsafeBytes { expected in
                canvas.count == expected.count
                    && memcmp(canvas.baseAddress, expected.baseAddress, expected.count) == 0
            }
        } ?? false
    }
    /// Drives to `untilUS`; if the gap from `stillSinceUS` is a still period,
    /// records when the viewer became exact within it.
    func driveStill(since stillSinceUS: UInt64, untilUS: UInt64) {
        guard frames > 0, untilUS > stillSinceUS, untilUS - stillSinceUS >= stillGapUS else {
            drive(untilUS: untilUS)
            return
        }
        stillPeriods += 1
        settleEpisodes.begin(startUS: stillSinceUS, counters: settleCounters(),
                             queueUS: link.bottleneckShape == nil ? nil : link.bottleneckBacklogUS, afterLastFrame: false)
        var exactUS: UInt64?
        while link.nowUS < untilUS {
            if viewerExact() {
                exactUS = link.nowUS - stillSinceUS
                exactAfterUS.append(exactUS!)
                break
            }
            drive(untilUS: min(untilUS, link.nowUS + 50_000))
        }
        settleEpisodes.end(nowUS: link.nowUS, counters: settleCounters(), exact: exactUS != nil)
        if stillPeriodLog.count < 12 { stillPeriodLog.append(exactUS) }
        drive(untilUS: untilUS)
    }
    var lastFeedUS = link.nowUS
    // Event → shown: click-to-pixel and typing in the rig (ReplayEventShown). With --inputs, each
    // event also brings a key down to the Host just before its capture (INPUT kind 5, as typing's
    // would; its input → update, split by path, then prints).
    let eventShown = ReplayEventShown(width: width, height: height)
    let sendsInputs = opts.has("inputs")
    let keyDown = Data(ControlMessage.input(kind: 5, x: 0, y: 0, a: 0, b: 0).encoded())
    eventCheck = { now in
        lastFrame.withUnsafeBytes { eventShown.check(viewer: viewer, latest: $0, nowUS: now, formed: host.stats.videoRegionsFormed) }
    }
    /// Captures fed while a video region was live (virtual), for frame → shown.
    var fedWhileRegionUS: [UInt64] = []
    var lastDrainTickUS: UInt64 = 0
    var drainTicks = 0
    if !opts.has("no-app-drain") {
        appDrainTick = { now in
            guard frames > 0, !host.contentPaused, now &- lastFeedUS > 100_000, now &- lastDrainTickUS > 33_000,
                  host.stats.lastTickQualifiedTiles > 0 || host.pendingRepaintTiles > 0 || host.openBatchCount > 0
            else { return }
            lastDrainTickUS = now
            drainTicks += 1
            let e0 = DispatchTime.now().uptimeNanoseconds
            lastFrame.withUnsafeBytes { raw in
                host.encodeTick(frame: raw, bytesPerRow: width * 4, dirtyRects: nil, captureTimestampUS: now, nowUS: now,
                                retainedFrameDrain: true)
            }
            timings.hostEncode &+= DispatchTime.now().uptimeNanoseconds &- e0
        }
    }

    // --pause-at s: the Viewer's window hides at that point of the trace
    // (PAUSE_HINT 1, §4.10) for --pause-s seconds of virtual time, then shows
    // again (PAUSE_HINT 0); the trace's clock stops meanwhile, so the screen
    // picks up where it left off.
    var pauseAtUS: UInt64? = opts.has("pause-at") ? UInt64(opts.int("pause-at", 0)) * 1_000_000 : nil
    let pauseUS = UInt64(opts.int("pause-s", 120)) * 1_000_000
    var resumedAtUS: UInt64?
    let frameLimit = opts.has("frames") ? opts.int("frames", 0) : Int.max
    // --repeat n: the trace n times over, end to end (a longer session); each
    // pass starts 50 ms after the last ended, its first frame fully scanned.
    var reader = reader
    var passesLeft = opts.int("repeat", 1) - 1
    var passBaseTS: UInt64?, passOffsetUS: UInt64 = 0, lastTraceUS: UInt64 = 0
    while frames < frameLimit {
        guard var meta = try reader.readFrame(rects: &rects, into: frameBuf) else {
            guard passesLeft > 0 else { break }
            passesLeft -= 1
            reader = try openTrace(traceName)
            passBaseTS = nil
            passOffsetUS = lastTraceUS + 50_000
            continue
        }
        let firstOfPass = passBaseTS == nil
        let passBase = passBaseTS ?? meta.timestampUS
        passBaseTS = passBase
        let base = baseTS ?? meta.timestampUS
        baseTS = base
        meta.timestampUS = base + passOffsetUS + (meta.timestampUS &- passBase)
        lastTraceUS = meta.timestampUS - base
        if firstOfPass && passOffsetUS > 0 { rects.removeAll() }
        if let at = pauseAtUS, meta.timestampUS &- base >= at {
            pauseAtUS = nil
            driveStill(since: lastFeedUS, untilUS: replayStartUS + at)
            print("  paused at \(String(format: "%.1f", Double(link.nowUS) / 1e6)) s (trace \(at / 1_000_000) s) for \(pauseUS / 1_000_000) s")
            viewer.setContentPaused(true)
            drive(untilUS: link.nowUS + pauseUS)
            viewer.setContentPaused(false)
            resumedAtUS = link.nowUS
            replayStartUS += pauseUS
            lastFeedUS = link.nowUS
        }
        driveStill(since: lastFeedUS, untilUS: replayStartUS + (meta.timestampUS &- base))
        let sinceLastFeedUS = frames == 0 ? 0 : link.nowUS - lastFeedUS
        lastFeedUS = link.nowUS
        lastFrame.withUnsafeMutableBytes { dst in
            dst.copyMemory(from: UnsafeRawBufferPointer(frameBuf))
        }
        if host.activeVideoRegionCount > 0 { fedWhileRegionUS.append(link.nowUS) }
        if eventShown.noteFeed(frame: UnsafeRawBufferPointer(frameBuf), rects: rects, captureUS: meta.timestampUS,
                               nowUS: link.nowUS, sinceLastFeedUS: sinceLastFeedUS,
                               liveRegion: host.activeVideoRegionCount > 0, formed: host.stats.videoRegionsFormed),
           sendsInputs {
            host.handleControl(keyDown, nowUS: link.nowUS)
        }
        let e0 = DispatchTime.now().uptimeNanoseconds
        host.encodeTick(frame: UnsafeRawBufferPointer(frameBuf), bytesPerRow: width * 4,
                        dirtyRects: rects.isEmpty ? nil : rects,
                        captureTimestampUS: meta.timestampUS, nowUS: link.nowUS)
        let e1 = DispatchTime.now().uptimeNanoseconds
        timings.hostEncode &+= e1 &- e0
        timings.encodeSamplesUS.append(Double(e1 &- e0) / 1000)
        drainVTOutput()
        frames += 1
    }

    sampling = false
    appDrainTick = nil // the settle ticks on its own
    // §7 settle: keep ticking the encoder on the final frame until quiescent.
    var settled = false
    var sinceEncodeMS = 16
    var finalExactUS: UInt64?
    // When the settle went quiet (exactness is checked every 50 ms: a settle
    // that goes quiet first reads "never" however fast it was).
    var settledAfterUS: UInt64?
    // (the last settle episode: from the last frame to exact, or to the settle's end)
    if frames > 0 {
        settleEpisodes.begin(startUS: lastFeedUS, counters: settleCounters(),
                             queueUS: link.bottleneckShape == nil ? nil : link.bottleneckBacklogUS, afterLastFrame: true)
    }
    for _ in 0..<(opts.int("settle-s", 60) * 1000) {
        if finalExactUS == nil && frames > 0 && (link.nowUS - lastFeedUS) % 50_000 < 1_000 && viewerExact() {
            finalExactUS = link.nowUS - lastFeedUS
            settleEpisodes.end(nowUS: link.nowUS, counters: settleCounters(), exact: true)
        }
        if sinceEncodeMS >= 16 {
            host.encodeTick(frame: UnsafeRawBufferPointer(frameBuf), bytesPerRow: width * 4,
                            dirtyRects: nil, captureTimestampUS: link.nowUS, nowUS: link.nowUS)
            drainVTOutput()
            sinceEncodeMS = 0
            if host.openBatchCount == 0 && host.stats.lastTickQualifiedTiles == 0
                && host.activeVideoRegionCount == 0 && host.pendingRepaintTiles == 0
                && !host.keyframeInFlight
                && link.pendingDatagramCount == 0 {
                settled = true
                settledAfterUS = link.nowUS - lastFeedUS
                // (Exact by now, between two 50 ms looks: the quiet time bounds it.)
                if finalExactUS == nil && viewerExact() { finalExactUS = settledAfterUS }
                break
            }
        }
        drive(untilUS: link.nowUS + 1_000)
        sinceEncodeMS += 1
    }
    // (exact at the quiet tick, or never: the episode ends here)
    settleEpisodes.end(nowUS: link.nowUS, counters: settleCounters(), exact: finalExactUS != nil)

    let identical = viewer.withCanvas { canvas in
        lastFrame.withUnsafeBytes { expected in
            canvas.count == expected.count
                && memcmp(canvas.baseAddress, expected.baseAddress, expected.count) == 0
        }
    } ?? false

    if !identical {
        // Divergence forensics: which tiles differ, and what does each side
        // believe about them?
        let grid = TileGrid(width: width, height: height)
        var divergent: [Int] = []
        var tileBuf = [UInt8](repeating: 0, count: 64 * 64 * 4)
        var frameTileBuf = [UInt8](repeating: 0, count: 64 * 64 * 4)
        viewer.withCanvas { canvas in
            lastFrame.withUnsafeBytes { expected in
                for idx in 0..<grid.count {
                    let (x, y, tw, th) = grid.rect(of: idx)
                    let n = tw * th * 4
                    tileBuf.withUnsafeMutableBytes { d in
                        _ = TileOps.extract(src: canvas, bytesPerRow: width * 4, x: x, y: y, tw: tw, th: th, into: d)
                    }
                    frameTileBuf.withUnsafeMutableBytes { d in
                        _ = TileOps.extract(src: expected, bytesPerRow: width * 4, x: x, y: y, tw: tw, th: th, into: d)
                    }
                    if !tileBuf[0..<n].elementsEqual(frameTileBuf[0..<n]) {
                        divergent.append(idx)
                    }
                }
            }
        }
        print("  DIVERGENT TILES: \(divergent.count) of \(grid.count)")
        for idx in divergent.prefix(5) {
            let (x, y, tw, th) = grid.rect(of: idx)
            let n = tw * th * 4
            var canvasHash: UInt64 = 0
            viewer.withCanvas { canvas in
                tileBuf.withUnsafeMutableBytes { d in
                    _ = TileOps.extract(src: canvas, bytesPerRow: width * 4, x: x, y: y, tw: tw, th: th, into: d)
                }
                canvasHash = tileBuf[0..<n].withUnsafeBytes { XXH64.hash($0) }
            }
            let frameHash = lastFrame.withUnsafeBytes { expected -> UInt64 in
                frameTileBuf.withUnsafeMutableBytes { d in
                    _ = TileOps.extract(src: expected, bytesPerRow: width * 4, x: x, y: y, tw: tw, th: th, into: d)
                }
                return frameTileBuf[0..<n].withUnsafeBytes { XXH64.hash($0) }
            }
            let acked = host.ackedHash(forTile: idx)
            let inflight = host.inflight(forTile: idx)
            let shadowHash = host.debugShadowHash(forTile: idx)
            print("    tile \(idx) (\(x),\(y) \(tw)x\(th)): frameHash=\(String(frameHash, radix: 16)) "
                + "canvasHash=\(String(canvasHash, radix: 16)) acked=\(String(acked, radix: 16)) "
                + "shadow=\(String(shadowHash, radix: 16)) "
                + "inflight=\(String(inflight.hash, radix: 16))/\(inflight.seq)")
        }
        print("  viewer: skipped \(viewer.stats.recordsSkipped)  malformed \(viewer.stats.malformedDatagrams)  "
            + "received \(viewer.stats.datagramsReceived)")
    }

    let virtualS = Double(link.nowUS) / 1_000_000
    print("""
    replay (full loop): \(traceName)
      geometry: \(width)x\(height), \(frames) frames, \(String(format: "%.1f", virtualS)) s virtual
      faults: drop \(faults.dropPermille / 10)%  dup \(faults.dupPermille / 10)%  \
    reorder \(faults.reorderPermille / 10)%  latency \(faults.latencyMinUS / 1000)-\(faults.latencyMaxUS / 1000) ms  \
    seed \(faults.seed)
      datagrams: sent \(host.stats.datagramsSent)  dropped \(link.droppedDatagrams)  \
    duplicated \(link.duplicatedDatagrams)  bytes \(formatBytes(host.stats.bytesOut))
      viewer: applied \(viewer.stats.recordsApplied)  stale \(viewer.stats.recordsStale)  \
    acks \(viewer.stats.acksSent)
      video: regions formed \(host.stats.videoRegionsFormed) dissolved \(host.stats.videoRegionsDissolved)  \
    frames \(host.stats.videoFramesSent)  video bytes \(formatBytes(host.stats.videoBytesSent))  \
    viewer applied \(viewer.stats.videoFramesApplied)  undecodable \(viewer.stats.videoDecodeFailures)  \
    sync requests \(viewer.stats.videoSyncRequests) (answered \(host.stats.videoSyncRequestSyncs))  \
    gate skips: backlog \(host.stats.videoBacklogSkips) encoder-full \(host.stats.videoEncoderFullSkips)  \
    link: \(host.linkReports) reports, capacity \(String(format: "%.2f", Double(host.linkCapacityBytesPerSecond * 8) / 1e6)) Mbit/s  \
    regions without AV1 (thin link) \(host.stats.videoRegionsWithoutAV1)  codec upgrades \(host.stats.videoCodecUpgrades)  \
    auto-scale \(autoScaleUS.map { String(format: "at %.1f s", Double($0) / 1e6) } ?? "never")  \
    gate at end: rate \(String(format: "%.2f", Double(host.videoRate.rate * 8) / 1e6)) Mbit/s, \
    \(host.videoRate.linkMeasurements) link measurements, \(host.videoRate.backoffs) backoffs, \
    startup cap \(host.videoRate.startupCap.map { String(format: "%.1f Mbit/s", Double($0) / 1e6) } ?? "none")
      video coverage: \(String(format: "%.1f", coverageSamples == 0 ? 0 : 100 * Double(coverageVideoTiles) / Double(coverageSamples * TileGrid(width: width, height: height).count)))% of screen-time on video  \
    handoffs: reveal \(host.stats.overlayHandoffReveals)  record \(host.stats.overlayHandoffRecords)  \
    re-sharpens \(host.stats.videoRefreshes)
      motion scale: downs \(host.stats.videoMotionScaleDowns) ups \(host.stats.videoMotionScaleUps)  \
    rescales \(host.stats.videoMotionRescales)  regions formed scaled \(host.stats.videoRegionsScaled)  \
    at end \(host.motionScaleLevelPercent) %  relief on \(host.stats.videoMotionReliefOn) off \(host.stats.videoMotionReliefOff)  \
    formed thin \(host.stats.videoRegionsFormedThin)
      rate: \(opts.has("limit-mbit") ? "limit \(opts.int("limit-mbit", 25)) Mbit/s" : "auto")  \
    governor \(String(format: "%.3f", Double(host.stats.governorRate) / 1e6)) MB/s at end  \
    tiles deferred \(host.stats.governorDeferredTiles)
      settled: \(settled)   canvas byte-identical: \(identical)
    """)
    // The thin-link settle budget (§4.6), when the engine read its toggle on
    // (`GLASSACT_HOST_THIN_LINK_SETTLE_BUDGET`): off, nothing is printed.
    if host.thinLinkSettleBudget {
        print("  thin-link settle budget: on  deferred \(host.stats.thinLinkDeferredTiles)  "
              + "background \(formatBytes(host.stats.thinLinkBackgroundBytes))  "
              + "costly dissolves \(host.stats.thinLinkCostlyDissolves)  re-forms held \(host.stats.thinLinkReformsHeld)  "
              + "holds broken \(host.stats.thinLinkHoldsBroken)")
    }
    // What a bandwidth experiment compares: where the bytes went, how deep
    // the bottleneck queued, and how long a still screen took to be exact.
    let videoDeltaBytes = host.stats.videoBytesSent - host.stats.videoSyncBytesSent
    print("  bytes: tiles \(formatBytes(host.stats.tileBytesOut))  video \(formatBytes(videoDeltaBytes))  "
          + "video sync frames \(formatBytes(host.stats.videoSyncBytesSent))  "
          + "striped keyframes \(formatBytes(host.stats.keyframeBytesSent))")
    if let bottleneck = link.bottleneckShape {
        let sorted = backlogSamplesUS.sorted()
        let p95 = sorted.isEmpty ? 0 : sorted[min(sorted.count - 1, sorted.count * 95 / 100)]
        print("  link: \(String(format: "%.1f", Double(bottleneck.bytesPerSecond) * 8 / 1e6)) Mbit/s, "
              + "buffer \(formatBytes(bottleneck.bufferBytes))  queue p95 \(p95 / 1000) ms  "
              + "worst \((sorted.last ?? 0) / 1000) ms  datagrams dropped \(link.bottleneckDroppedDatagrams)")
    }
    // The tile governor over the trace (§4.9; DESIGN's #143 case): where its
    // rate sat and what cut it.
    let govSorted = governorSamples.sorted()
    func govAt(_ p: Double) -> String {
        govSorted.isEmpty ? "-" : String(format: "%.2f", Double(govSorted[min(govSorted.count - 1, Int(Double(govSorted.count) * p))]) / 1e6)
    }
    print("  governor while frames played (MB/s): min \(govAt(0)) p10 \(govAt(0.1)) p50 \(govAt(0.5)) max \(govAt(1))  "
          + "cuts: queue \(host.stats.governorQueueCuts) severe \(host.stats.governorSevereCuts) loss \(host.stats.governorLossCuts) "
          + "(held \(host.stats.governorQueueHolds))"
          + (faults.powerSaveWakeMaxUS > 0 ? "  power-save wakes \(link.powerSaveWakes)" : "")
          + (resumedAtUS.map { r in "  auto-scale after the resume: " + (autoScaleUS.map { $0 >= r ? String(format: "%.1f s", Double($0 - r) / 1e6) : "before it" } ?? "never") } ?? ""))
    // The datagram pacer and the bottleneck's loss (the cellular rig, BENCHMARKS 2026-12-04).
    let paceSorted = paceSamples.sorted()
    func paceAt(_ p: Double) -> String {
        paceSorted.isEmpty ? "-" : String(format: "%.2f", Double(paceSorted[min(paceSorted.count - 1, Int(Double(paceSorted.count) * p))]) / 1e6)
    }
    let sentDatagrams = host.stats.datagramsSent
    print("  pace rate (MB/s): end \(String(format: "%.2f", Double(host.stats.datagramPaceRate) / 1e6)) while frames played "
          + "min \(paceAt(0)) p10 \(paceAt(0.1)) p50 \(paceAt(0.5))  "
          + "bottleneck datagram loss \(link.bottleneckDroppedDatagrams)/\(sentDatagrams) "
          + String(format: "(%.1f %%)", sentDatagrams == 0 ? 0 : 100 * Double(link.bottleneckDroppedDatagrams) / Double(sentDatagrams))
          + "  video regions formed \(host.stats.videoRegionsFormed) dissolved \(host.stats.videoRegionsDissolved)"
          + "  rung " + (autoScaleUS.map { String(format: "%.1f s (", Double($0) / 1e6) + host.scaleReason + ")" } ?? "never"))
    if let model = link.modelSummary { print(model) }
    print("  app drain ticks \(opts.has("no-app-drain") ? "off" : "\(drainTicks)")  governor samples ignored as no queue evidence \(host.governorIdleSamplesIgnored)"
          + "  video regions formed on saturated ticks \(host.stats.videoSaturatedForms)"
          + "  stamp-gap cap on \(host.stats.videoPTSGapCapOn)"
          + "  path stalls \(host.stats.pathStalls) (samples ignored \(host.stats.pathStallSamplesIgnored))"
          + "  pace stalls held \(host.stats.paceStalls)  video stalled windows \(host.videoRate.stalledWindows)")
    // (a last look: the settle's final tick may have dissolved the region with nothing to repaint)
    dissolveBursts.observe(nowUS: link.nowUS, dissolved: host.stats.videoRegionsDissolved,
                           tileBytes: host.stats.tileBytesOut, tiles: host.stats.tilesSent)
    dissolveBursts.finish()
    print(dissolveBursts.summary)
    eventShown.finish()
    print(eventShown.summary)
    if sendsInputs {
        let st = host.stats
        func mean(_ sum: UInt64, _ n: Int) -> String { n == 0 ? "-" : String(format: "%.1f", Double(sum) / Double(n) / 1000) }
        print("  input → update (host, --inputs): \(st.inputUpdateCount) · mean \(mean(st.inputUpdateUSSum, st.inputUpdateCount)) ms "
              + "max \(String(format: "%.1f", Double(st.inputUpdateMaxUS) / 1000)) ms · "
              + "lossless \(st.inputUpdateLosslessCount) \(mean(st.inputUpdateLosslessUSSum, st.inputUpdateLosslessCount)) ms · "
              + "video-form \(st.inputUpdateVideoFormCount) \(mean(st.inputUpdateVideoFormUSSum, st.inputUpdateVideoFormCount)) ms · "
              + "video-live \(st.inputUpdateVideoLiveCount) \(mean(st.inputUpdateVideoLiveUSSum, st.inputUpdateVideoLiveCount)) ms")
    }
    // (Wave 10B's other counters, when they moved)
    let w10b = host.stats
    print("  wave 10B: forms deferred \(w10b.videoFormsDeferred) · idle-region records \(w10b.idleRegionLosslessTicks) ticks "
          + "\(w10b.idleRegionLosslessTiles) tiles \(w10b.idleRegionLosslessBytes) B, frames saved \(w10b.idleRegionFramesSaved) "
          + "(on video: over budget \(w10b.idleRegionOverBudget), motion \(w10b.idleRegionMotionOnVideo)) · sessions parked \(w10b.videoSessionsParked) "
          + "reused \(w10b.videoSessionsReused) recreated \(w10b.videoSessionReuseRecreated) released \(w10b.videoSessionsReleased) · "
          + "headroom withheld \(w10b.videoHeadroomWithheld) on \(w10b.videoHeadroomOn) off \(w10b.videoHeadroomOff) · "
          + "send-busy skips \(w10b.sendBusySkips)")
    for line in settleEpisodes.lines { print(line) }
    let exact = exactAfterUS.sorted()
    let exactP50 = exact.isEmpty ? "-" : "\(exact[exact.count / 2] / 1000) ms"
    let exactMax = exact.isEmpty ? "-" : "\(exact.last! / 1000) ms"
    print("  time to exact: \(exact.count)/\(stillPeriods) still periods exact  p50 \(exactP50)  max \(exactMax)  "
          + "after the last frame \(finalExactUS.map { "\($0 / 1000) ms" } ?? "never")"
          + "  quiet after the last frame \(settledAfterUS.map { "\($0 / 1000) ms" } ?? "never")")
    if !stillPeriodLog.isEmpty {
        print("  still periods in order (ms to exact, - not within it): "
              + stillPeriodLog.map { $0.map { "\($0 / 1000)" } ?? "-" }.joined(separator: " "))
    }
    func ms(_ ns: UInt64) -> String { String(format: "%.1f ms", Double(ns) / 1e6) }
    let sortedEnc = timings.encodeSamplesUS.sorted()
    func pct(_ p: Double) -> Double {
        sortedEnc.isEmpty ? 0 : sortedEnc[min(sortedEnc.count - 1, Int(Double(sortedEnc.count) * p))]
    }
    print("""
      cpu host:   encode \(ms(timings.hostEncode)) (p50 \(Int(pct(0.5))) µs, p95 \(Int(pct(0.95))) µs)  \
    control/ACK \(ms(timings.hostControl))  tick \(ms(timings.hostTick))
      cpu viewer: datagrams \(ms(timings.viewerDatagram))  video \(ms(timings.viewerVideo))  \
    control \(ms(timings.viewerControl))  tick \(ms(timings.viewerTick))
    """)
    if videoMode == "vt" || videoMode == "av1" || videoMode == "av1-hevc" || videoMode == "hybrid" || videoMode == "hybrid-hevc" {
        print(score.summary(videoBytes: host.stats.videoBytesSent))
        let update = score.updateLatencies(fedUS: fedWhileRegionUS)
        let seen = update.compactMap { $0 }.sorted()
        func pct(_ p: Double) -> String { seen.isEmpty ? "-" : String(format: "%.0f ms", seen[min(seen.count - 1, Int(Double(seen.count) * p))]) }
        print("  frame → shown (captures fed while a region was live, to the decode of the next frame the encoder got): "
              + "p50 \(pct(0.5)) p95 \(pct(0.95)) (n \(update.count), never \(update.count - seen.count))")
        print(score.framesSummary)
        if score.rgbEvery > 0 { print(score.rgbSummary()) }
        print(score.decodeTimeSummary)
        if !ownDecoders.isEmpty {
            let st = ownDecoders.map(\.stats)
            func sum(_ f: (OwnAV1RegionDecoder.Stats) -> UInt64) -> Double { Double(st.map(f).reduce(0, +)) / 1e6 }
            let (n, k) = (st.map(\.framesShown).reduce(0, +), st.map(\.keyFramesShown).reduce(0, +))
            func each(_ total: Double, _ count: Int) -> String { count == 0 ? "-" : String(format: "%.2f", total / Double(count)) }
            print("  own decoder: \(ownDecoders.count) started, \(n) frames shown (\(k) key), \(st.map(\.failures).reduce(0, +)) failed · "
                  + "ms a frame: key decode \(each(sum(\.keyDecodeNS), k)) + conversion \(each(sum(\.keyConvertNS), k)) · "
                  + "inter decode \(each(sum(\.decodeNS) - sum(\.keyDecodeNS), n - k)) + conversion \(each(sum(\.convertNS) - sum(\.keyConvertNS), n - k))")
        }
        if videoFaults.active {
            print(videoFaults.summary + " · sync requests ignored by the Host \(host.stats.videoSyncRequestsIgnored)"
                  + " · stream resets the Host saw \(host.stats.videoChannelResets)")
        }
        if videoMode == "hybrid" {
            let (qs, keys, keyQ) = hybridLog.lock.withLock { (hybridLog.qindex.sorted(), hybridLog.keys, hybridLog.keyQindex) }
            func at(_ p: Double) -> Int { qs.isEmpty ? -1 : qs[min(qs.count - 1, Int(Double(qs.count) * p))] }
            print("  hybrid: \(qs.count) frames, \(keys) key frames at qindex \(keyQ) · qindex p10 \(at(0.1)) p50 \(at(0.5)) p90 \(at(0.9)) max \(qs.last ?? -1)")
        }
        print("  \(videoMode!): \(vtPipeline.submits) submits took \(ms(vtPipeline.submitNS)) of host encode  "
              + "waited \(ms(vtPipeline.waitNS)) for output (max \(ms(vtPipeline.maxWaitNS)) at one step)  "
              + "stalls \(vtPipeline.stalls)")
        // (the engine's queue waits on each start, Wave 10B's session reuse restarts instead)
        func each(_ ns: UInt64, _ n: Int) -> String { n == 0 ? "-" : String(format: "%.1f ms", Double(ns) / 1e6 / Double(n)) }
        print("  \(videoMode!) sessions: \(vtPipeline.starts) started (\(each(vtPipeline.startNS, vtPipeline.starts)) each, "
              + "max \(ms(vtPipeline.maxStartNS))) · \(vtPipeline.restarts) restarted (\(each(vtPipeline.restartNS, vtPipeline.restarts)) each)")
    }
    if opts.has("golden") && !(settled && identical) {
        throw BenchError("golden check FAILED" + (viewerFailure.map { " (viewer failed: \($0))" } ?? ""))
    }
}

/// VideoToolbox in the virtual-time loop. VT encodes on its own threads, and
/// the VideoRegionEncoder contract puts each delivery on the engine's
/// confining queue. Here that is the main thread, which drives the host, the
/// link and the viewer, so deliveries go to the main queue and `drain()` runs
/// them, waiting in real time until every submitted frame is back. Virtual
/// time never advances past an encode still in flight: whatever the CPU
/// load, a frame lands at its submit's virtual instant, as with the mock.
///
/// The loop used to hand VT a private callback queue and sleep 0.5 ms per
/// virtual millisecond. That ran `videoEncoderDelivered` on a second thread,
/// concurrently with the main thread's engine calls and the link's event
/// queue (a data race on both), and let encoder latency under load slide
/// frames arbitrarily far along virtual time.
final class BenchVTPipeline {
    /// `--max-qp`: the frame-QP ceiling (HEVC scale) in place of the
    /// default, for every encoder made after it's set.
    var defaultMaxFrameQP: Int?
    /// `--min-encoder-cap`: the encoder's bitrate cap never goes under this
    /// (bits/s); the send gate still decides what goes.
    var minEncoderCap: Int?
    /// Frames submitted to an encoder and not yet delivered.
    fileprivate(set) var outstanding = 0
    /// Drains that gave up on an encoder that never answered.
    private(set) var stalls = 0
    /// Real time spent waiting for VT.
    private(set) var waitNS: UInt64 = 0
    private(set) var maxWaitNS: UInt64 = 0
    /// Time inside VT's submit (the pixel-buffer copy and EncodeFrame) —
    /// part of the host's encode time.
    fileprivate(set) var submitNS: UInt64 = 0
    fileprivate(set) var submits = 0
    /// Real time in the encoders' starts (the engine's queue waits on each: a session made through
    /// the encoder service) and their restarts (Wave 10B's session reuse).
    fileprivate(set) var startNS: UInt64 = 0, maxStartNS: UInt64 = 0
    fileprivate(set) var starts = 0
    fileprivate(set) var restartNS: UInt64 = 0
    fileprivate(set) var restarts = 0
    /// What the Viewer was given (`ReplayVideoScore`).
    var score: ReplayVideoScore?
    static let stallLimitNS: UInt64 = 5_000_000_000

    func drain() {
        dispatchPrecondition(condition: .onQueue(.main))
        let start = DispatchTime.now().uptimeNanoseconds
        var waited: UInt64 = 0
        repeat {
            // Runs the main queue's pending blocks (VT's deliveries); while
            // frames are outstanding, sleeps until the next one arrives.
            _ = RunLoop.main.run(mode: .default,
                                 before: Date(timeIntervalSinceNow: outstanding > 0 ? 0.01 : 0))
            waited = DispatchTime.now().uptimeNanoseconds &- start
        } while outstanding > 0 && waited < Self.stallLimitNS
        if outstanding > 0 {
            stalls += 1
            outstanding = 0
        }
        waitNS &+= waited
        maxWaitNS = max(maxWaitNS, waited)
    }
}

/// An asynchronous encoder (VideoToolbox HEVC, libaom AV1) delivering to
/// the main queue, counting submits against deliveries for
/// `BenchVTPipeline.drain()`. Both deliver exactly once per submit (an empty
/// frame for a failed encode) until `stop()`.
final class BenchPipelinedEncoder: VideoRegionEncoder {
    private let inner: any VideoRegionEncoder
    private let pipeline: BenchVTPipeline
    private var pending = 0
    /// The submits' real times, and what the target was (`ReplayVideoScore`).
    private var submittedNS: [UInt64] = []
    private var width = 0, height = 0, level = 0
    private var cap: Int?

    init(_ inner: any VideoRegionEncoder, _ pipeline: BenchVTPipeline) {
        self.inner = inner
        self.pipeline = pipeline
        if let qp = pipeline.defaultMaxFrameQP { inner.setMaxFrameQP(qp) }
    }

    var codecID: UInt8 { inner.codecID }
    var maxPendingFrames: Int { inner.maxPendingFrames }
    var supportsConcurrentReplacement: Bool { inner.supportsConcurrentReplacement }

    func start(width: Int, height: Int,
               onFrame: @escaping ([UInt8], Bool, [UInt8]?) -> Void) -> Bool {
        (self.width, self.height) = (width, height)
        let t0 = DispatchTime.now().uptimeNanoseconds
        let ok = inner.start(width: width, height: height, onFrame: counted(onFrame))
        let took = DispatchTime.now().uptimeNanoseconds &- t0
        pipeline.startNS &+= took
        pipeline.maxStartNS = max(pipeline.maxStartNS, took)
        pipeline.starts += 1
        return ok
    }

    /// Each delivery against its submit (`drain`), then the engine's.
    private func counted(_ onFrame: @escaping ([UInt8], Bool, [UInt8]?) -> Void) -> ([UInt8], Bool, [UInt8]?) -> Void {
        { [weak self] data, sync, config in
            if let self, self.pending > 0 {
                self.pending -= 1
                self.pipeline.outstanding = max(0, self.pipeline.outstanding - 1)
                let t0 = self.submittedNS.isEmpty ? DispatchTime.now().uptimeNanoseconds : self.submittedNS.removeFirst()
                self.pipeline.score?.delivered(data, latency: Double(DispatchTime.now().uptimeNanoseconds &- t0) / 1e9)
            }
            onFrame(data, sync, config)
        }
    }

    /// Session reuse (Wave 10B), forwarded as the Host's wrapper forwards it: a parked stream's
    /// frames still in the encoder never deliver, so they're dropped from the count here (as at
    /// `stop`), and a restarted stream counts afresh, its rate state a new encoder's.
    var canReuseSession: Bool { inner.canReuseSession }
    func parkStream() {
        dropPending()
        inner.parkStream()
    }
    func restartStream(onFrame: @escaping ([UInt8], Bool, [UInt8]?) -> Void) -> Bool {
        dropPending()
        level = 0
        cap = nil
        let t0 = DispatchTime.now().uptimeNanoseconds
        let ok = inner.restartStream(onFrame: counted(onFrame))
        pipeline.restartNS &+= DispatchTime.now().uptimeNanoseconds &- t0
        if ok { pipeline.restarts += 1 }
        return ok
    }
    private func dropPending() {
        pipeline.outstanding = max(0, pipeline.outstanding - pending)
        for _ in 0..<pending { pipeline.score?.dropped() }
        submittedNS = []
        pending = 0
    }

    func encode(bgra: UnsafeRawBufferPointer, forceSync: Bool, timeUS: UInt64) {
        encode(bgra: bgra, forceSync: forceSync, timeUS: timeUS, changed: nil)
    }

    /// (the engine's change map goes on to the encoder, as the Host's does)
    func encode(bgra: UnsafeRawBufferPointer, forceSync: Bool, timeUS: UInt64, changed: UnsafeBufferPointer<UInt8>?) {
        pending += 1
        pipeline.outstanding += 1
        pipeline.score?.submitted(bgra: bgra, width: width, height: height, timeUS: timeUS,
                                  target: AOMRegionEncoder.target(base: AOMRegionEncoder.baseBitrate(width: width, height: height),
                                                                  level: level, cap: cap))
        let t0 = DispatchTime.now().uptimeNanoseconds
        submittedNS.append(t0)
        inner.encode(bgra: bgra, forceSync: forceSync, timeUS: timeUS, changed: changed)
        pipeline.submitNS &+= DispatchTime.now().uptimeNanoseconds &- t0
        pipeline.submits += 1
    }

    func setQualityLevel(_ level: Int) {
        self.level = level
        inner.setQualityLevel(level)
    }
    func setBitrateCap(_ bitsPerSecond: Int?) {
        cap = bitsPerSecond.map { max($0, pipeline.minEncoderCap ?? 0) }
        inner.setBitrateCap(cap)
    }
    func setMaxFrameQP(_ qp: Int?) { inner.setMaxFrameQP(qp ?? pipeline.defaultMaxFrameQP) }
    func setBitrateCeiling(_ bitsPerSecond: Int?) { inner.setBitrateCeiling(bitsPerSecond) }
    func setSmoothMotion(_ on: Bool) { inner.setSmoothMotion(on) }
    func setPTSGapCap(_ us: UInt64?) { inner.setPTSGapCap(us) }
    func setMotionScale(_ percent: Int) { inner.setMotionScale(percent) }
    var motionScalePercent: Int { inner.motionScalePercent }

    /// The stopped encoder drops deliveries still queued.
    func stop() {
        dropPending()
        inner.stop()
    }
}
