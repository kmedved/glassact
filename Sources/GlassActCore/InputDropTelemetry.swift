// darko-display Wave 11 (DESIGN §15 "Input drops and feature activity in the logs"): how the session logs tell a
// click that was dropped from one that never painted, and which A/B features fired. Formatting and the immediate
// line's rate limit only: every counter stays where its drop happens (plain integers), and strings are made at log
// time, never per input or per frame.

/// `key=value` fields for one log line, only the non-zero ones, in the order added: a reason's
/// `in_drop_<reason>=N`, an interval's deltas, a state read at the line. Built at log time.
public struct TelemetryFields: Sendable, Equatable {
    /// The fields, space-separated ("" when none).
    public private(set) var text = ""

    public init() {}

    public var isEmpty: Bool { text.isEmpty }

    /// `name=value`, when `value` is above 0 (a counter that went backwards, a new session's, says nothing).
    public mutating func add(_ name: String, _ value: Int) {
        guard value > 0 else { return }
        if !text.isEmpty { text += " " }
        text += name
        text += "="
        text += String(value)
    }

    /// `name=now−before`: a counter's delta over the interval.
    public mutating func delta(_ name: String, _ now: Int, _ before: Int) {
        add(name, now &- before)
    }

    /// `in_drop_<reason>=now−before`: input dropped for `reason` over the interval.
    public mutating func drop(_ reason: String, _ now: Int, _ before: Int) {
        let n = now &- before
        guard n > 0 else { return }
        add("in_drop_" + reason, n)
    }

    /// Fields built elsewhere (another layer's, already `key=value`), appended as they are.
    public mutating func append(_ fields: String) {
        guard !fields.isEmpty else { return }
        if !text.isEmpty { text += " " }
        text += fields
    }
}

/// The immediate line logged as a mouse button's down or up is dropped (INPUT kinds 2 and 3, §3.8), on the side
/// that dropped it: `kind=down button=0 reason=<reason> <detail> suppressed=N`. Other kinds are only counted (the
/// stats line's `in_drop_<reason>`): a paused gate drops every move, and a line per move would bury the click.
public enum InputDropLine {
    /// A mouse button's down or up (agent flag ignored).
    public static func isButton(_ kind: UInt8) -> Bool {
        let k = kind & 0x7F
        return k == 2 || k == 3
    }

    /// The line's fields. `detail`: what the side knows about it (`key=value`, may be empty): the lease's
    /// generation and its age, the injector's fence. `suppressed`: lines the limiter held back since the last.
    public static func fields(kind: UInt8, button: Int, reason: String, detail: String, suppressed: Int) -> String {
        var line = "kind=\(kind & 0x7F == 2 ? "down" : "up") button=\(button) reason=\(reason)"
        if !detail.isEmpty { line += " " + detail }
        if suppressed > 0 { line += " suppressed=\(suppressed)" }
        return line
    }
}

/// The immediate drop line's rate limit: at most `linesPerWindow` lines per `windowUS`. Drops past it write
/// nothing and are counted; the next line written carries their number (`suppressed=N`), so a flood (a burst of
/// clicks into a closed gate) writes a few lines a second, never one per drop. A value type: its owner keeps it
/// on one queue or under its lock.
public struct InputDropLineLimiter: Sendable, Equatable {
    public static let linesPerWindow = 4
    public static let windowUS: UInt64 = 1_000_000

    private var windowStartUS: UInt64 = 0
    private var linesInWindow = 0
    /// Lines held back since the last one written.
    public private(set) var suppressed = 0

    public init() {}

    /// A button drop at `nowUS` (monotonic µs): the lines held back before it, to write in it (the count then
    /// starts over), or nil: hold this one back too.
    public mutating func admit(nowUS: UInt64) -> Int? {
        if linesInWindow == 0 || nowUS < windowStartUS || nowUS - windowStartUS >= Self.windowUS {
            windowStartUS = nowUS
            linesInWindow = 0
        }
        guard linesInWindow < Self.linesPerWindow else {
            suppressed += 1
            return nil
        }
        linesInWindow += 1
        let held = suppressed
        suppressed = 0
        return held
    }
}

/// Which of the Host's A/B features fired over one interval of its status line: the `ab` group, `name=value` each,
/// only what fired (nothing at all: ""). The single place a feature's activity joins the line: a counter's delta is
/// one `f.delta` below, a state read at the line one `f.add`. An extension's own features come from
/// `HostSessionExtension.featureActivityFields` (the Host app), appended to the same group.
public enum HostFeatureActivity {
    /// `now` against `before` (the last line's `HostStats`), with what the engine reads now: its live region's
    /// motion scale (`HostEngine.regionMotionScalePercent`) and thin-link relief (`motionReliefActive`).
    public static func fields(now s: HostStats, before p: HostStats, motionScalePercent: Int,
                              motionReliefActive: Bool) -> String {
        var f = TelemetryFields()
        // The motion scale (Wave 10A, `motionScaleLadder`): the live region's percent while below full size, and
        // its steps down and up the ladder.
        if motionScalePercent < 100 { f.add("vscale", motionScalePercent) }
        f.delta("vscale_dn", s.videoMotionScaleDowns, p.videoMotionScaleDowns)
        f.delta("vscale_up", s.videoMotionScaleUps, p.videoMotionScaleUps)
        // The link-fit rule (Wave 11): motion windows judged over budget against the measured link.
        f.delta("vscale_fit", s.videoMotionOverBudgetWindows, p.videoMotionOverBudgetWindows)
        // Thin-link motion relief (Wave 10A, `thinLinkMotionRelief`): in force now, and its starts and ends.
        if motionReliefActive { f.add("relief", 1) }
        f.delta("relief_on", s.videoMotionReliefOn, p.videoMotionReliefOn)
        f.delta("relief_off", s.videoMotionReliefOff, p.videoMotionReliefOff)
        // A small change to an idle region by records (Wave 10B, `idleRegionLossless`): captures, their tiles,
        // and those tiles' records' wire bytes as packed (Wave 11.5).
        f.delta("idle_ll", s.idleRegionLosslessTicks, p.idleRegionLosslessTicks)
        f.delta("idle_ll_tiles", s.idleRegionLosslessTiles, p.idleRegionLosslessTiles)
        f.delta("idle_ll_bytes", s.idleRegionLosslessBytes, p.idleRegionLosslessBytes)
        // Why a change to an idle region stayed on video (Wave 11's byte bound): over the budget, or motion.
        f.delta("idle_ll_over", s.idleRegionOverBudget, p.idleRegionOverBudget)
        f.delta("idle_ll_motion", s.idleRegionMotionOnVideo, p.idleRegionMotionOnVideo)
        // Two ticks of churn (Wave 10B, `twoTickVideoForm`): formations put off a tick.
        f.delta("two_tick", s.videoFormsDeferred, p.videoFormsDeferred)
        // Session reuse (Wave 10B, `videoSessionReuse`): regions that restarted a parked encoder.
        f.delta("reuse", s.videoSessionsReused, p.videoSessionsReused)
        // The express slot (Wave 10B, `expressTileSlot`): batches sent and their tiles.
        f.delta("express", s.expressBatches, p.expressBatches)
        f.delta("express_tiles", s.expressTiles, p.expressTiles)
        // The burst bound (Wave 10B, `videoBurstBound`): headroom held back from motion too small for it.
        f.delta("burst_bound", s.videoHeadroomWithheld, p.videoHeadroomWithheld)
        // The thin-link settle budget (Wave 10A, `thinLinkSettleBudget`): repaint tiles held for a later tick,
        // dissolves judged costly, formations held off.
        f.delta("settle_deferred", s.thinLinkDeferredTiles, p.thinLinkDeferredTiles)
        f.delta("settle_costly", s.thinLinkCostlyDissolves, p.thinLinkCostlyDissolves)
        f.delta("settle_held", s.thinLinkReformsHeld, p.thinLinkReformsHeld)
        // The thin-link held settle (Wave 11, `thinLinkHoldVideo`): regions formed under it, and its starts.
        f.delta("hold_video", s.thinLinkHoldVideoRegions, p.thinLinkHoldVideoRegions)
        f.delta("hold_video_on", s.thinLinkHoldVideoOn, p.thinLinkHoldVideoOn)
        // Drains of the retained frame whose churn cast no formation vote (Wave 10B).
        f.delta("drain_ignored", s.videoDrainVotesIgnored, p.videoDrainVotesIgnored)
        return f.text
    }
}
