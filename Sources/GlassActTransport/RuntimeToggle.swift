import Foundation

/// A Host behavior that can be switched for a paired A/B, without a rebuild: by its UserDefaults
/// key in the app's own domain (`defaults write <bundle id> <key> -bool NO`; a sandboxed app reads
/// its container's) or by its environment variable, which wins whenever it's set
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

    /// A full-screen region forms only after two consecutive ticks of ≥ 32 churning
    /// fresh tiles (`HostEngine.twoTickVideoForm`), on a normal tick and a saturated one alike; the
    /// first tick's tiles go out as lossless records meanwhile. A change over `webpTileLimit` fresh
    /// tiles still forms at once. A click that opens a menu or a dialog (one capture of 32–320
    /// tiles) stays lossless instead of paying a whole-screen sync frame. On by default.
    public static let hostTwoTickVideoForm = RuntimeToggle(defaultsKey: "glassact.host.twoTickVideoForm",
                                                           environmentVariable: "GLASSACT_HOST_TWO_TICK_VIDEO_FORM",
                                                           defaultOn: true)

    /// A change to an idle live region — no frame went to its
    /// encoder for `HostEngine.idleRegionLosslessUS` — goes out at once as lossless records over
    /// the overlay, from that tick's batch, not as a frame from a cold encoder
    /// (`HostEngine.idleRegionLossless`), when it touches at most 256 tiles (by its dirty rects)
    /// whose records, at the send governor's per-tile estimate, leave within 100 ms of its rate:
    /// a menu, popup, dialog or click box goes lossless, a thin link or costly tiles a frame. A
    /// second change of 32 tiles or more within 200 ms is motion, and video's. On by default.
    public static let hostIdleRegionLossless = RuntimeToggle(defaultsKey: "glassact.host.idleRegionLossless",
                                                             environmentVariable: "GLASSACT_HOST_IDLE_REGION_LOSSLESS",
                                                             defaultOn: true)

    /// An HEVC frame after an idle spell — at least 200 ms with no frame to the encoder
    /// and none refused, not forced — is stamped one 60 Hz frame past the frame before it, not at
    /// its capture time (`HostEngine.videoIdleStamps`): VideoToolbox doesn't spend the idle spell's
    /// bitrate on it, which took a click under an idle 4K region 45–50 ms (p50) to code and 190–355 KB
    /// (M5 Max; 15–17 ms and ~15 KB stamped a frame on). On by default.
    public static let hostVideoIdleStamps = RuntimeToggle(defaultsKey: "glassact.host.videoIdleStamps",
                                                          environmentVariable: "GLASSACT_HOST_VIDEO_IDLE_STAMPS",
                                                          defaultOn: true)

    /// The Host's A/B toggles, in the order its session's `experiments` line logs them.
    public static let hostExperiments: [RuntimeToggle] = [hostTwoTickVideoForm, hostIdleRegionLossless, hostVideoIdleStamps]

    /// `key=on|off` for each of `toggles`, space-separated.
    public static func logLine(_ toggles: [RuntimeToggle]) -> String {
        toggles.map(\.logField).joined(separator: " ")
    }
}
