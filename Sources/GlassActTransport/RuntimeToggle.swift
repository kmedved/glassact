import Foundation

/// An experimental knob for paired A/Bs (darko-display Wave 6): off unless
/// turned on, by its UserDefaults key in the app's own domain
/// (`defaults write <bundle id> <key> -bool YES`; a sandboxed app reads its
/// container's) or by its environment variable, which wins whenever it's set
/// (`1`, `true`, `yes`, `on` or `0`, `false`, `no`, `off`; anything else is
/// ignored). Read where it's used, so a change takes effect on the next
/// socket or session, without a rebuild.
public struct RuntimeToggle: Sendable, Equatable {
    public let defaultsKey: String
    public let environmentVariable: String
    /// On unless turned off (a shipped behavior kept switchable for an A/B).
    public let defaultOn: Bool

    public init(defaultsKey: String, environmentVariable: String, defaultOn: Bool = false) {
        self.defaultsKey = defaultsKey
        self.environmentVariable = environmentVariable
        self.defaultOn = defaultOn
    }

    public var isOn: Bool {
        Self.resolve(environment: ProcessInfo.processInfo.environment[environmentVariable],
                     defaults: UserDefaults.standard.object(forKey: defaultsKey) as? Bool ?? defaultOn)
    }

    /// The environment's word when it's one, else the defaults bool.
    public static func resolve(environment: String?, defaults: Bool) -> Bool {
        switch environment?.trimmingCharacters(in: .whitespaces).lowercased() {
        case "1", "true", "yes", "on": true
        case "0", "false", "no", "off": false
        default: defaults
        }
    }

    /// "name on/off" for a session's log line.
    public var logField: String { "\(defaultsKey)=\(isOn ? "on" : "off")" }

    /// Toggles live-validated on Studio ↔ Air ship on by default on macOS and, since Wave 13A, on
    /// iOS/iPadOS. Metal 4:2:0 decode and the zero-copy GPU composite additionally require Apple
    /// silicon (`arch(arm64)`) and a physical device, so unmeasured Intel integrated GPUs and the
    /// iOS Simulator's Metal stay opt-in.
    #if os(macOS) || os(iOS)
    private static let macOSAndIOSDefaultOn = true
    #else
    private static let macOSAndIOSDefaultOn = false
    #endif
    #if (os(macOS) || (os(iOS) && !targetEnvironment(simulator))) && arch(arm64)
    private static let appleSiliconDefaultOn = true
    #else
    private static let appleSiliconDefaultOn = false
    #endif
    /// Wave 13A: on iOS/iPadOS only (macOS keeps its A/B baseline).
    #if os(iOS)
    private static let iOSDefaultOn = true
    #else
    private static let iOSDefaultOn = false
    #endif

    /// `SO_NET_SERVICE_TYPE = NET_SERVICE_TYPE_VI` on the QUIC UDP sockets
    /// (the Host's shared listener and the Viewer's dialed socket): Wi-Fi's
    /// WMM video queue ahead of best-effort traffic.
    public static let wifiVideoServiceType = RuntimeToggle(defaultsKey: "glassact.transport.wifiVideoServiceType",
                                                           environmentVariable: "GLASSACT_WIFI_VIDEO_SERVICE_TYPE")

    /// Path MTU probing (`RustQUICConnection.probeMTUIfEligible`): "don't fragment" on the QUIC UDP
    /// sockets and, once the handshake is confirmed, one 1452-byte probe; on its ACK packets go out at
    /// 1452 instead of 1232 (the tile budget stays 1200). Each end probes what it sends. On by default
    /// since Wave 9 (validated live in Build 7; rust/quic's black-hole fallback, Wave 9.4, covers a
    /// route that later stops carrying 1452).
    public static let probedPMTU1452 = RuntimeToggle(defaultsKey: "glassact.transport.probedPMTU1452",
                                                     environmentVariable: "GLASSACT_PROBED_PMTU_1452",
                                                     defaultOn: true)

    /// Hot tiles skip VP8L (`HostEngine.hotTileFastCodec`): on by default, off for the A/B's other arm.
    public static let hostHotTileFastCodec = RuntimeToggle(defaultsKey: "glassact.host.hotTileFastCodec",
                                                           environmentVariable: "GLASSACT_HOST_HOT_TILE_FAST_CODEC",
                                                           defaultOn: true)

    /// The lossless scroll lease (`HostEngine.losslessScrollLease`): a verified scroll whose residual fits
    /// the tile budget holds off video, so scrolled text stays exact.
    public static let hostLosslessScrollLease = RuntimeToggle(defaultsKey: "glassact.host.losslessScrollLease",
                                                              environmentVariable: "GLASSACT_HOST_LOSSLESS_SCROLL_LEASE")

    /// The Host's gateway keep-awake (`GatewayKeepAwake`, role host). On by default since Wave 9
    /// (randomized Diag 1 on Studio ↔ Air Wi-Fi: ping p95 314 → 71.5 ms); it runs only on unmetered
    /// infrastructure Wi-Fi, on AC power, with a session live and recently active — never on
    /// cellular, a hotspot or Low Data.
    public static let hostGatewayKeepAwake = RuntimeToggle(defaultsKey: "glassact.host.gatewayKeepAwake",
                                                           environmentVariable: "GLASSACT_HOST_GATEWAY_KEEP_AWAKE",
                                                           defaultOn: true)

    /// Wave 7.1: the Host's QUIC pacer bursts at most 16 KB once its controller leaves startup, and
    /// its connection timer stops coalescing the short pacing wakes that would merge them back
    /// (`RustQUICConnection.tightPacerBurst`). On by default since Wave 9 (Probe B sweep; single-run
    /// Build 8 observation: bursts 36–58 → 16 KB, SRTT 40.7 → 21.6–30.5 ms, 0 % loss; unchanged on
    /// thin-link replays where the ceiling doesn't bind).
    public static let wifiTightPacerBurst = RuntimeToggle(defaultsKey: "glassact.transport.wifiTightPacerBurst",
                                                          environmentVariable: "GLASSACT_WIFI_TIGHT_PACER_BURST",
                                                          defaultOn: true)

    /// Wave 10A: the thin-link pacer burst (`RustQUICConnection.thinLinkPacerBurst`), read by each
    /// side for its own QUIC connection. Once its controller leaves startup, a connection whose
    /// controller paces under 11 Mbit/s bursts less than 16 KB: linearly down to 6 ms of that rate at
    /// 8 Mbit/s and under, never under 2 packets (rust/quic `thin_link_min_burst`). On a 3 Mbit/s
    /// cellular path that's 2.9 KB (7.7 ms at the bottleneck) where 16 KB held a click or cursor
    /// packet ~44 ms. 11 Mbit/s and up (Wi-Fi), startup and the pacing rate are unchanged. Off by
    /// default until benched.
    public static let thinLinkPacerBurst = RuntimeToggle(defaultsKey: "glassact.transport.thinLinkPacerBurst",
                                                         environmentVariable: "GLASSACT_THIN_LINK_PACER_BURST")
    /// Wave 8.3 fast cold connect (DESIGN §4.10), read by each side for itself. The Viewer sends its
    /// handshake geometry early (EARLY_GEOMETRY, 0xD1) and prepares its present surfaces during the
    /// handshake; the Host invites that hint, starts capture at the hinted geometry and answers with
    /// one final HELLO, and skips a display-mode switch the display is already in. On by default on
    /// macOS since Wave 9 (eliminates the duplicate HELLO: `hellos=1`, `early_geometry=used`,
    /// `surfaces=prepared`, Build 9c/9d counterbalanced Host `running_ms` 604 → 514 ms; end-to-end
    /// `first_picture` is still dominated by post-HELLO startup and any display-mode switch); on
    /// iOS/iPadOS too since Wave 13A. A peer without `WireCaps.earlyGeometry` gets the old handshake.
    public static let fastColdConnect = RuntimeToggle(defaultsKey: "glassact.transport.fastColdConnect",
                                                      environmentVariable: "GLASSACT_FAST_COLD_CONNECT",
                                                      defaultOn: macOSAndIOSDefaultOn)

    /// Wave 7.4: the LAN headroom unlock (`HostEngine.lanHeadroomUnlock`). On a clean link carrying
    /// video at its 34 Mbit/s ceiling, the ceiling rises to 80 Mbit/s, HEVC's base bitrate with it,
    /// and the frame-QP ceiling tightens to 27; all three drop back on the first queue spike or
    /// pressure. On by default since Wave 9 (single-run Build 8 observations: scroll peak 35.5 →
    /// 41.2 Mbit/s, typing over video 10.0 → 16.7–19.5 Mbit/s); a link that never carries video at
    /// the ceiling never unlocks.
    public static let hostLANHeadroomUnlock = RuntimeToggle(defaultsKey: "glassact.host.lanHeadroomUnlock",
                                                            environmentVariable: "GLASSACT_HOST_LAN_HEADROOM_UNLOCK",
                                                            defaultOn: true)

    /// Wave 7.4: the skip-to-now generation restart (`HostEngine.videoGenerationSkip`). After a
    /// stall that left the reliable video stream head-of-line blocked behind stale frames, the
    /// Host resets it and starts the live region's next generation on a new stream from the
    /// newest capture, at most once per 2 s (doubling), never on a link under 8 Mbit/s. Off by
    /// default.
    public static let hostVideoGenerationSkip = RuntimeToggle(defaultsKey: "glassact.host.videoGenerationSkip",
                                                              environmentVariable: "GLASSACT_HOST_VIDEO_GENERATION_SKIP")

    /// Wave 10A: the motion scale (`HostEngine.motionScaleLadder`, `MotionScaleLadder`). When a
    /// moving region's HEVC at its size doesn't fit the link it measured (Wave 11: over 1.3 × the
    /// capacity, skipping over 30 % of the captures for the network; never on a fast link), the
    /// region's video is coded at the largest of 75 / 67 / 50 / 33 % of its size each way that fits
    /// (50 % ≤ 5, 33 % ≤ 1.5 Mbit/s), the Viewer scaling it back up (`WireCaps.videoReducedHEVC`);
    /// back up as the link allows; Wave 12B: a region forming on a link measured at ≤ 5 Mbit/s forms
    /// at that level (`MotionScaleLadder.formThin`). Lossless tiles stay at full size. On by default
    /// since Wave 11.6 (live Wi-Fi and 5G Slice 3, approved by the four reviewers).
    public static let hostMotionScaleLadder = RuntimeToggle(defaultsKey: "glassact.host.motionScaleLadder",
                                                            environmentVariable: "GLASSACT_HOST_MOTION_SCALE_LADDER",
                                                            defaultOn: true)

    /// Wave 10A: thin-link motion relief (`HostEngine.thinLinkMotionRelief`). While a moving region
    /// is over the link's budget (as `MotionScaleLadder` judges it, Wave 11: whatever the room
    /// bit), its encoder gets a 50 ms stamp-gap cap (frames after skips no longer get the skipped
    /// time's bits) and a looser frame-QP ceiling (38, 40 under prefer smooth motion; not on a
    /// region the motion scale has stepped down) until the motion stops or the link reads fast. On
    /// by default since Wave 11.6, with the motion scale.
    public static let hostThinLinkMotionRelief = RuntimeToggle(defaultsKey: "glassact.host.thinLinkMotionRelief",
                                                               environmentVariable: "GLASSACT_HOST_THIN_LINK_MOTION_RELIEF",
                                                               defaultOn: true)

    /// Wave 7.3: on a path with proven clean headroom, a still region's lossless handoff starts
    /// ~250 ms after its motion stops, nearest the viewer's pointer first (`HostEngine.fastFocusSettle`).
    /// On by default since Wave 9 (Build 8/9 observations: dissolve repaints 2040 → 0–6 tiles on
    /// clean LAN, crisp ~250 ms after motion stops); a path without proven clean headroom keeps the
    /// old timing.
    public static let hostFastFocusSettle = RuntimeToggle(defaultsKey: "glassact.host.fastFocusSettle",
                                                          environmentVariable: "GLASSACT_HOST_FAST_FOCUS_SETTLE",
                                                          defaultOn: true)

    /// Wave 10A: on a link the viewer measured thinner than the tile governor's rate
    /// (`HostEngine.thinLinkSettleBudget`), the background repaint (a dissolve's, a still region's
    /// handoff records) is paced at most at `HostEngine.thinLinkBackgroundShare` of the link while
    /// input or video was recent, goes nearest the pointer first, and a costly dissolve's repaint
    /// holds off a re-formation for `HostEngine.thinLinkReformHoldUS`. Off by default until benched.
    public static let hostThinLinkSettleBudget = RuntimeToggle(defaultsKey: "glassact.host.thinLinkSettleBudget",
                                                               environmentVariable: "GLASSACT_HOST_THIN_LINK_SETTLE_BUDGET")
    /// Wave 11: Compressed's held settle (`regionQuietFloorTicks`: a live region kept ~5 s past its
    /// motion before the lossless settle) in any mode, on a link whose measured capacity is under
    /// `HostEngine.thinLinkHoldVideoMaxBps` (`HostEngine.thinLinkHoldVideo`). Live, Compressed on 5G
    /// ran with no Host stalls or governor cuts; this isolates that part of it from the motion scale.
    /// Off by default until the live A/B.
    public static let hostThinLinkHoldVideo = RuntimeToggle(defaultsKey: "glassact.host.thinLinkHoldVideo",
                                                            environmentVariable: "GLASSACT_HOST_THIN_LINK_HOLD_VIDEO")
    /// Wave 10B, Wi-Fi typing over video: with no link cap HEVC still bounds its bursts (100 ms
    /// `DataRateLimits` of 1.5 × the target), and the LAN headroom unlock's 80 Mbit/s and frame-QP
    /// 27 go only to a region where at least half the screen changes, sustained
    /// (`HostEngine.videoBurstBound`). Off by default.
    public static let hostVideoBurstBound = RuntimeToggle(defaultsKey: "glassact.host.videoBurstBound",
                                                          environmentVariable: "GLASSACT_HOST_VIDEO_BURST_BOUND")

    /// Wave 10B: a dissolved HEVC region keeps its `VTCompressionSession` for the next region of
    /// the same size, motion scale and chroma (`HostEngine.videoSessionReuse`): each new stream still
    /// starts on a forced IDR under a new generation, with its rate control (bitrate, frame-QP
    /// ceiling, stamp clock) reset, and a session that reported any encode error is never reused.
    /// Off by default.
    public static let hostVideoSessionReuse = RuntimeToggle(defaultsKey: "glassact.host.videoSessionReuse",
                                                            environmentVariable: "GLASSACT_HOST_VIDEO_SESSION_REUSE")

    /// Wave 10B: a full-screen region forms only after two consecutive ticks of ≥ 32 churning
    /// fresh tiles (`HostEngine.twoTickVideoForm`), on a normal tick and a saturated one alike; the
    /// first tick's tiles go out as lossless records meanwhile. A change over `webpTileLimit` fresh
    /// tiles still forms at once. A click that opens a menu or a dialog (one capture of 32–320
    /// tiles) stays lossless instead of paying a whole-screen sync frame. Off by default.
    public static let hostTwoTickVideoForm = RuntimeToggle(defaultsKey: "glassact.host.twoTickVideoForm",
                                                           environmentVariable: "GLASSACT_HOST_TWO_TICK_VIDEO_FORM")

    /// Wave 10B, byte-bounded in Wave 11: a change to an idle live region — no frame went to its
    /// encoder for `HostEngine.idleRegionLosslessUS` — goes out at once as lossless records over
    /// the overlay, from that tick's batch, not as a frame from a cold encoder
    /// (`HostEngine.idleRegionLossless`), when it touches at most 256 tiles (by its dirty rects)
    /// whose records, at the send governor's per-tile estimate, leave within 100 ms of its rate:
    /// a menu, popup, dialog or click box goes lossless, a thin link or costly tiles a frame. A
    /// second change of 32 tiles or more within 200 ms is motion, and video's. Off by default.
    public static let hostIdleRegionLossless = RuntimeToggle(defaultsKey: "glassact.host.idleRegionLossless",
                                                             environmentVariable: "GLASSACT_HOST_IDLE_REGION_LOSSLESS")

    /// Wave 11.5: an HEVC frame after an idle spell — at least 200 ms with no frame to the encoder
    /// and none refused, not forced — is stamped one 60 Hz frame past the frame before it, not at
    /// its capture time (`HostEngine.videoIdleStamps`): VideoToolbox doesn't spend the idle spell's
    /// bitrate on it, which took a click under an idle 4K region 45–50 ms (p50) to code and 190–355 KB
    /// (M5 Max; 15–17 ms and ~15 KB stamped a frame on). Off by default.
    public static let hostVideoIdleStamps = RuntimeToggle(defaultsKey: "glassact.host.videoIdleStamps",
                                                          environmentVariable: "GLASSACT_HOST_VIDEO_IDLE_STAMPS")

    /// Wave 10B: an express batch for a few fresh tiles while both regular batches are open
    /// (`HostEngine.expressTileSlot`; an INV-4 extension): nothing in flight on them, strictly newer
    /// seq, size-capped, charged to the governor, never read by the pace controller. Off by default.
    public static let hostExpressTileSlot = RuntimeToggle(defaultsKey: "glassact.host.expressTileSlot",
                                                          environmentVariable: "GLASSACT_HOST_EXPRESS_TILE_SLOT")

    /// Wave 10B: the Host posts the Viewer's input (CGEvent) from a serial queue of its own instead
    /// of the engine's (`HostInputInjector`), in arrival order and with the held keys and buttons
    /// kept there, so a slow post never holds an encode tick, nor a tick a post. Off by default.
    public static let hostInputInjectionQueue = RuntimeToggle(defaultsKey: "glassact.host.inputInjectionQueue",
                                                              environmentVariable: "GLASSACT_HOST_INPUT_INJECTION_QUEUE")

    /// The Viewer's gateway keep-awake (`GatewayKeepAwake`, role viewer). Off by default.
    public static let viewerGatewayKeepAwake = RuntimeToggle(defaultsKey: "glassact.viewer.gatewayKeepAwake",
                                                             environmentVariable: "GLASSACT_VIEWER_GATEWAY_KEEP_AWAKE")

    /// Wave 7.2 + 9.1: the forward one-way delay's standing queue (first-byte VIDEO_ARRIVAL reports,
    /// caps bit 29), not the transport's RTT queue, drives the video rate while fresh
    /// (`HostEngine.forwardOWDQueueControl`). Off by default until stall-straddle filtering,
    /// sparse-frame power-save handling, ambient-delay qualification, and matched Wi-Fi/hotspot A/Bs
    /// pass (older Viewers without bit 29 always keep RTT steering).
    public static let hostForwardOWDQueueControl = RuntimeToggle(
        defaultsKey: "glassact.host.forwardOWDQueueControl", environmentVariable: "GLASSACT_HOST_FORWARD_OWD_QUEUE_CONTROL")

    /// Wave 7.2's reports and their telemetry (`fowd_q`, `fowd_min`) without the control: the Host asks
    /// for VIDEO_ARRIVAL (`WireCaps.videoArrivalReports`) only with this or the control on, so the
    /// all-off baseline sends none (`HostEngine.forwardOWDTelemetry`). Off by default.
    public static let hostForwardOWDTelemetry = RuntimeToggle(
        defaultsKey: "glassact.host.forwardOWDTelemetry", environmentVariable: "GLASSACT_HOST_FORWARD_OWD_TELEMETRY")
    /// Wave 7.5: the Host offers HEVC 4:4:4 (`WireCaps.videoHEVC444`) and, to a Viewer that offers it
    /// too, codes a region 4:4:4 when the link has proven the headroom at its formation
    /// (`HostEngine.videoHEVC444`). Off by default.
    public static let hostVideoHEVC444 = RuntimeToggle(defaultsKey: "glassact.host.videoHEVC444",
                                                       environmentVariable: "GLASSACT_HOST_VIDEO_HEVC_444")

    /// Wave 7.5: the Viewer offers HEVC 4:4:4 (`WireCaps.videoHEVC444`) where it decodes it in hardware
    /// (`ViewerVideoDecoders.offerHEVC444`). Off by default.
    public static let viewerVideoHEVC444 = RuntimeToggle(defaultsKey: "glassact.viewer.videoHEVC444",
                                                         environmentVariable: "GLASSACT_VIEWER_VIDEO_HEVC_444")
    /// Wave 8.1: the Viewer sends a trackpad's scroll with its gesture's phases and momentum (INPUT
    /// kind 8, `PhasedScroll`) to a Host whose HELLO carries `WireCaps.scrollPhases`, so the Host's
    /// apps scroll it as a gesture (elastic edges, momentum) rather than as bare pixel deltas. Off,
    /// or to any other Host: kind 7, as before. Read as each session starts running. On by default
    /// on iOS/iPadOS since Wave 13A; off on macOS, keeping its A/B baseline.
    public static let viewerScrollPhases = RuntimeToggle(defaultsKey: "glassact.viewer.scrollPhases",
                                                         environmentVariable: "GLASSACT_VIEWER_SCROLL_PHASES",
                                                         defaultOn: iOSDefaultOn)

    /// Wave 8.2 + 9.2: the Viewer's VideoToolbox decoder outputs its own 4:2:0 ('420v') and converts
    /// it to BGRA on a unified-memory Metal GPU (`VTRegionDecoder`, 8-bit 4:2:0 streams only),
    /// instead of VideoToolbox converting to '32BGRA'. Devices without a unified-memory Metal GPU
    /// (e.g. discrete-GPU Intel Macs) stay on '32BGRA' at start, and a decoder whose async shader
    /// compile resolves unavailable or hits repeated GPU errors switches once to '32BGRA' so vImage
    /// permanently unavailable. On by default on Apple Silicon Macs since Wave 9c and on physical
    /// iPhones and iPads since Wave 13A; default-off (opt-in) on Intel Macs and the iOS Simulator.
    /// Controlled M5 Max 4K decode bench
    /// (wall / process CPU per frame, BENCHMARKS.md): '32BGRA' 4.76 / 0.64 ms, '420v'+vImage
    /// 3.09 / 3.87 ms, '420v'+Metal 3.45 / 0.69 ms (shorter decode wall time at similar bench CPU;
    /// allocates per-frame Metal objects outside ScrollAllocationTests). Build 9c 5-pair M4 Air A/B
    /// vs '32BGRA': 10,788 Metal / 0 vImage / 0 failures, `yuv_gpu_wait` p50 1.4–1.9 ms, Air Viewer
    /// CPU +1.6–1.8 pts (32.4 → 34.2 % P2 scroll, 36.3 → 37.9 % P4; vs 61 % under vImage).
    public static let viewerNativeYUVDecode = RuntimeToggle(defaultsKey: "glassact.viewer.nativeYUVDecode",
                                                            environmentVariable: "GLASSACT_VIEWER_NATIVE_YUV_DECODE",
                                                            defaultOn: appleSiliconDefaultOn)

    /// darko-display Wave 10C-2: the Viewer's zero-copy GPU composite (§5 "Zero-copy GPU
    /// composite"): an 8-bit 4:2:0 HEVC region's frames stay VideoToolbox's own '420v' at their
    /// coded size (no conversion to BGRA, no VideoToolbox upscale of a reduced stream), and one
    /// Metal pass a present converts, scales and composites them into the presenter's surface
    /// (three, as a ring), the lossless tiles copied as before. Read as each session's engine is
    /// made. On by default on Apple-silicon Macs since Wave 11, as `viewerNativeYUVDecode` (its
    /// live A/B: Viewer CPU −35 to −61 %, presents +61 %, 0 fallbacks in 19 sessions), and on
    /// physical iPhones and iPads since Wave 13A; default-off (opt-in) on Intel Macs and the iOS
    /// Simulator. Without a unified-memory Metal GPU or its kernel, a session falls back to the CPU
    /// composite as it starts (§5 "Fallbacks").
    public static let viewerZeroCopyGPUComposite = RuntimeToggle(defaultsKey: "glassact.viewer.zeroCopyGPUComposite",
                                                                 environmentVariable: "GLASSACT_VIEWER_ZERO_COPY_GPU_COMPOSITE",
                                                                 defaultOn: appleSiliconDefaultOn)

    /// The Host's A/B toggles, in the order its session's `experiments` line logs them.
    public static let hostExperiments: [RuntimeToggle] = [
        hostGatewayKeepAwake, wifiVideoServiceType, probedPMTU1452, hostHotTileFastCodec, hostLosslessScrollLease,
        wifiTightPacerBurst, thinLinkPacerBurst, hostForwardOWDQueueControl, hostForwardOWDTelemetry, hostVideoHEVC444,
        hostLANHeadroomUnlock, hostVideoGenerationSkip, hostFastFocusSettle, fastColdConnect, hostMotionScaleLadder,
        hostThinLinkMotionRelief, hostThinLinkSettleBudget, hostThinLinkHoldVideo,
        hostVideoBurstBound, hostVideoSessionReuse, hostTwoTickVideoForm, hostIdleRegionLossless, hostInputInjectionQueue, hostExpressTileSlot,
        hostVideoIdleStamps,
    ]

    /// The Viewer's A/B toggles, in the order its session's `experiments` line logs them.
    public static let viewerExperiments: [RuntimeToggle] = [
        viewerGatewayKeepAwake, wifiVideoServiceType, probedPMTU1452, thinLinkPacerBurst, viewerVideoHEVC444,
        viewerScrollPhases, viewerNativeYUVDecode, fastColdConnect, viewerZeroCopyGPUComposite,
    ]

    /// `key=on|off` for each of `toggles`, space-separated.
    public static func logLine(_ toggles: [RuntimeToggle]) -> String {
        toggles.map(\.logField).joined(separator: " ")
    }
}
