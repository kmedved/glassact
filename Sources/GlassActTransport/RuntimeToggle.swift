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
    /// 1452 instead of 1232 (the tile budget stays 1200). Each end probes what it sends.
    public static let probedPMTU1452 = RuntimeToggle(defaultsKey: "glassact.transport.probedPMTU1452",
                                                     environmentVariable: "GLASSACT_PROBED_PMTU_1452")

    /// Hot tiles skip VP8L (`HostEngine.hotTileFastCodec`): on by default, off for the A/B's other arm.
    public static let hostHotTileFastCodec = RuntimeToggle(defaultsKey: "glassact.host.hotTileFastCodec",
                                                           environmentVariable: "GLASSACT_HOST_HOT_TILE_FAST_CODEC",
                                                           defaultOn: true)

    /// The lossless scroll lease (`HostEngine.losslessScrollLease`): a verified scroll whose residual fits
    /// the tile budget holds off video, so scrolled text stays exact.
    public static let hostLosslessScrollLease = RuntimeToggle(defaultsKey: "glassact.host.losslessScrollLease",
                                                              environmentVariable: "GLASSACT_HOST_LOSSLESS_SCROLL_LEASE")

    /// The Host's gateway keep-awake (`GatewayKeepAwake`, role host).
    public static let hostGatewayKeepAwake = RuntimeToggle(defaultsKey: "glassact.host.gatewayKeepAwake",
                                                           environmentVariable: "GLASSACT_HOST_GATEWAY_KEEP_AWAKE")
    /// The Viewer's gateway keep-awake (`GatewayKeepAwake`, role viewer).
    public static let viewerGatewayKeepAwake = RuntimeToggle(defaultsKey: "glassact.viewer.gatewayKeepAwake",
                                                             environmentVariable: "GLASSACT_VIEWER_GATEWAY_KEEP_AWAKE")
}
