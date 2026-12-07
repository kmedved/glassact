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

    /// The Host's gateway keep-awake (`GatewayKeepAwake`, role host). On by default since Wave 9 (Build 7:
    /// idle/typing ping p95 362 → 74 ms); it runs only on unmetered infrastructure Wi-Fi, on AC power,
    /// with a session live and recently active — never on cellular, a hotspot or Low Data.
    public static let hostGatewayKeepAwake = RuntimeToggle(defaultsKey: "glassact.host.gatewayKeepAwake",
                                                           environmentVariable: "GLASSACT_HOST_GATEWAY_KEEP_AWAKE",
                                                           defaultOn: true)

    /// Wave 7.1: the Host's QUIC pacer bursts at most 16 KB once its controller leaves startup, and
    /// its connection timer stops coalescing the short pacing wakes that would merge them back
    /// (`RustQUICConnection.tightPacerBurst`). On by default since Wave 9 (Build 8: bursts 36–58 →
    /// 16 KB, SRTT 40.7 → 21.6–30.5 ms, ping max 192 → 10–12 ms, 0 % loss; identical on the thin rigs,
    /// where the ceiling doesn't bind).
    public static let wifiTightPacerBurst = RuntimeToggle(defaultsKey: "glassact.transport.wifiTightPacerBurst",
                                                          environmentVariable: "GLASSACT_WIFI_TIGHT_PACER_BURST",
                                                          defaultOn: true)
    /// Wave 8.3 fast cold connect (DESIGN §4.10), read by each side for itself. The Viewer sends its
    /// handshake geometry early (EARLY_GEOMETRY, 0xD1) and prepares its present surfaces during the
    /// handshake; the Host invites that hint, starts capture at the hinted geometry and answers with
    /// one final HELLO, and skips a display-mode switch the display is already in. On by default
    /// since Wave 9 (Build 8: one HELLO, cold connect 1949 → 950–990 ms); a peer without
    /// `WireCaps.earlyGeometry` gets the old handshake.
    public static let fastColdConnect = RuntimeToggle(defaultsKey: "glassact.transport.fastColdConnect",
                                                      environmentVariable: "GLASSACT_FAST_COLD_CONNECT",
                                                      defaultOn: true)

    /// Wave 7.4: the LAN headroom unlock (`HostEngine.lanHeadroomUnlock`). On a clean link carrying
    /// video at its 34 Mbit/s ceiling, the ceiling rises to 80 Mbit/s, HEVC's base bitrate with it,
    /// and the frame-QP ceiling tightens to 27; all three drop back on the first queue spike or
    /// pressure. On by default since Wave 9 (Build 8: scroll peak 35.5 → 41.2 Mbit/s, typing over
    /// video 10.0 → 16.7–19.5 Mbit/s); a link that never carries video at the ceiling never unlocks.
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

    /// Wave 7.3: on a path with proven clean headroom, a still region's lossless handoff starts
    /// ~250 ms after its motion stops, nearest the viewer's pointer first (`HostEngine.fastFocusSettle`).
    /// On by default since Wave 9 (Build 8: dissolve repaints 2040 → 0–6 tiles, crisp ~250 ms after
    /// motion stops); a path without proven clean headroom keeps the old timing.
    public static let hostFastFocusSettle = RuntimeToggle(defaultsKey: "glassact.host.fastFocusSettle",
                                                          environmentVariable: "GLASSACT_HOST_FAST_FOCUS_SETTLE",
                                                          defaultOn: true)
    /// The Viewer's gateway keep-awake (`GatewayKeepAwake`, role viewer).
    public static let viewerGatewayKeepAwake = RuntimeToggle(defaultsKey: "glassact.viewer.gatewayKeepAwake",
                                                             environmentVariable: "GLASSACT_VIEWER_GATEWAY_KEEP_AWAKE")

    /// Wave 7.2 + 9.1: the forward one-way delay's standing queue (first-byte VIDEO_ARRIVAL reports,
    /// caps bit 29), not the transport's RTT queue, drives the video rate while fresh
    /// (`HostEngine.forwardOWDQueueControl`). On by default since Wave 9 (Build 9 live 4K60 Wi-Fi:
    /// 61.7 Mbit/s mean / 78.3 Mbit/s peak scroll at 15.3 ms p95 ping, 0 % loss across 73,941 packets,
    /// fowd_q 4.3–12.3 ms; 56-run QUIC hotspot/cellular/blackout/stall replays strictly better or
    /// identical; older Viewers without bit 29 keep RTT steering).
    public static let hostForwardOWDQueueControl = RuntimeToggle(
        defaultsKey: "glassact.host.forwardOWDQueueControl", environmentVariable: "GLASSACT_HOST_FORWARD_OWD_QUEUE_CONTROL",
        defaultOn: true)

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
    /// or to any other Host: kind 7, as before. Read as each session starts running.
    public static let viewerScrollPhases = RuntimeToggle(defaultsKey: "glassact.viewer.scrollPhases",
                                                         environmentVariable: "GLASSACT_VIEWER_SCROLL_PHASES")

    /// Wave 8.2 + 9.2: the Viewer's VideoToolbox decoder outputs its own 4:2:0 ('420v') and converts it
    /// to BGRA itself, instead of VideoToolbox converting to '32BGRA' (`VTRegionDecoder`; 8-bit
    /// 4:2:0 streams only): on the GPU where Metal runs (Wave 9.2), else with vImage. On by default
    /// since Wave 9 (Build 9 live M4 Air: 100 % metal path, scroll g2g p50/p95 64–70/116–129 →
    /// 42.6–43.3/59.7–61.5 ms, present_gap p95 71–88 → 26–34 ms, Air Viewer CPU 61.4 % vImage →
    /// 41.5–42.1 % Metal).
    public static let viewerNativeYUVDecode = RuntimeToggle(defaultsKey: "glassact.viewer.nativeYUVDecode",
                                                            environmentVariable: "GLASSACT_VIEWER_NATIVE_YUV_DECODE",
                                                            defaultOn: true)

    /// The Host's A/B toggles, in the order its session's `experiments` line logs them.
    public static let hostExperiments: [RuntimeToggle] = [
        hostGatewayKeepAwake, wifiVideoServiceType, probedPMTU1452, hostHotTileFastCodec, hostLosslessScrollLease,
        wifiTightPacerBurst, hostForwardOWDQueueControl, hostForwardOWDTelemetry, hostVideoHEVC444, hostLANHeadroomUnlock,
        hostVideoGenerationSkip, hostFastFocusSettle, fastColdConnect,
    ]

    /// The Viewer's A/B toggles, in the order its session's `experiments` line logs them.
    public static let viewerExperiments: [RuntimeToggle] = [
        viewerGatewayKeepAwake, wifiVideoServiceType, probedPMTU1452, viewerVideoHEVC444, viewerScrollPhases,
        viewerNativeYUVDecode, fastColdConnect,
    ]

    /// `key=on|off` for each of `toggles`, space-separated.
    public static func logLine(_ toggles: [RuntimeToggle]) -> String {
        toggles.map(\.logField).joined(separator: " ")
    }
}
