import Foundation
import GlassActWire

/// The thin-link settle budget (Wave 10A, an A/B: `thinLinkSettleBudget`,
/// `RuntimeToggle.hostThinLinkSettleBudget`, off by default; §4.6 "Thin-link
/// settle budget"). Live (iPhone hotspot, 4K, ~3.25 Mbit/s measured by the
/// viewer) the tile governor paced a dissolve's 2,026-tile repaint at
/// 0.79–0.95 MB/s, twice what the link carried: the repaint built a queue that
/// input and video waited behind (SRTT 88 → 360 ms, input → update 575 ms),
/// and a region re-formed 2 s later with its repaint still in flight. With the
/// toggle on, on a link the viewer measured (`linkCapacityBytesPerSecond`)
/// thinner than the governor's rate:
/// - while input or video was recent, the background repaint (a dissolve's,
///   a still region's handoff records) spends a bucket of its own refilled at
///   `thinLinkBackgroundShare` of the link; fresh tiles (typing, the cursor's
///   damage) never wait on it;
/// - the owed tiles go nearest the focus first (the pointer, else the
///   region's latest change), whether or not the fast focus settle engaged;
/// - a settle is costed at that rate (`settleCostInputs`);
/// - a dissolve judged costly holds off a re-formation for
///   `thinLinkReformHoldUS` of engine time while its repaint is unconfirmed.
/// Off, or on a link that isn't thin (no capacity reading, or its share at or
/// above the governor's rate): nothing changes.
extension HostEngine {
    /// The background repaint's share of the viewer-measured link while input
    /// or video is recent: what's left (45 %) carries the video stream, input's
    /// tiles and the cursor without a standing queue behind the repaint.
    static let thinLinkBackgroundShare = 0.55
    /// Input or video (a live region, or one dissolved) within this long makes
    /// the session active: the budget paces the background repaint.
    static let thinLinkActivityWindowUS: UInt64 = 2_000_000
    /// The background bucket holds this much of its rate (twice a tick's owed
    /// work, `owedBurstUS`): ticks up to 100 ms apart still spend the rate, and
    /// a second of it carries at most a tenth of a second's burst on top. It
    /// starts empty each time the budget starts pacing.
    static let thinLinkBackgroundBurstUS: UInt64 = 100_000
    /// Bytes a tile record's fragment is charged beyond its payload: its record
    /// header and, conservatively, a datagram header of its own
    /// (`DatagramPacker`). The budget charges what was packed, not estimates.
    static let thinLinkRecordOverheadBytes = 8 + DatagramHeader.byteSize
    /// After a costly dissolve on a thin link, no region forms for this long
    /// (engine time) while its repaint is unconfirmed: the tick guard
    /// (`videoReformGuardTicks`) is 3 ticks, and on a thin link ticks are
    /// sparse — live, a region re-formed ~2 s after a 2,026-tile dissolve, its
    /// new keyframe (119–143 KB) queued behind the repaint. Motion that goes
    /// on past it forms a region as before; being past the re-form window
    /// (`videoReformWindowUS`), not a quick re-form: counted one, the region's
    /// 6.3 s quiet limit put typing's exact 3.6–6.1 s later in replay.
    static let thinLinkReformHoldUS: UInt64 = 3_000_000

    /// The background budget's rate if the link is thin: `thinLinkBackgroundShare`
    /// of the viewer-measured capacity when that is below the governor's rate.
    /// Nil with the toggle off, no capacity reading, or a share the governor
    /// doesn't exceed (the budget would change nothing).
    func thinLinkCapRate() -> Int? {
        guard thinLinkSettleBudget else { return nil }
        let capacity = linkCapacityBytesPerSecond
        guard capacity > 0 else { return nil }
        let cap = max(1, Int(Double(capacity) * Self.thinLinkBackgroundShare))
        return cap < governor.rate(rateLimit) ? cap : nil
    }

    /// `cap` while input (any INPUT, a move too, or text) or video (a live
    /// region, or one dissolved) was within `thinLinkActivityWindowUS`; nil
    /// otherwise (an idle screen's repaint goes at the governor's rate).
    func thinLinkBudgetRate(cap: Int?, nowUS: UInt64) -> Int? {
        guard let cap else { return nil }
        let recent = regionActive
            || lastInputUS != 0 && Self.elapsedUS(nowUS, since: lastInputUS) < Self.thinLinkActivityWindowUS
            || lastDissolveUS != 0 && Self.elapsedUS(nowUS, since: lastDissolveUS) < Self.thinLinkActivityWindowUS
        return recent ? cap : nil
    }

    /// The rate a settle's repaint runs at (`settleCostInputs`): the governor's,
    /// or the thin-link budget's when that is lower.
    var thinLinkSettleRate: Int {
        let rate = governor.rate(rateLimit)
        guard let cap = thinLinkCapRate() else { return rate }
        return min(rate, cap)
    }

    /// The tile is background work the budget paces: a dissolve's repaint
    /// (`thinBackground`) or a handoff record (`handoffDue`).
    @inline(__always)
    func isThinBackground(_ idx: Int) -> Bool {
        thinBackground[idx] || handoffDue[idx]
    }

    @inline(__always)
    func clearThinBackground(_ idx: Int) {
        thinBackground[idx] = false
        thinBackgroundCount -= 1
    }

    /// Refills the background bucket for this tick and returns what it holds
    /// (`Int.max` when `rate` is nil: not pacing; the next start is empty).
    func refillThinBudget(rate: Int?, nowUS: UInt64, estimate: Int) -> Int {
        guard let rate else {
            thinBudgetRefillUS = 0
            return .max
        }
        let cap = max(estimate, rate * Int(Self.thinLinkBackgroundBurstUS) / 1_000_000)
        if thinBudgetRefillUS == 0 {
            thinBudgetTokens = 0
        } else {
            let dt = Int(min(Self.elapsedUS(nowUS, since: thinBudgetRefillUS), 2_000_000))
            thinBudgetTokens = min(cap, thinBudgetTokens + dt * rate / 1_000_000)
        }
        thinBudgetCap = cap
        thinBudgetRefillUS = max(nowUS, 1)
        return thinBudgetTokens
    }

    /// The `tiles` background tiles this tick packed cost `bytes`: the real
    /// spend (admission charged an estimate a tile), into bounded debt like
    /// the governor's; and that estimate (`thinTileEstimate`) moves halfway
    /// to their mean, at least 256 bytes (`SendGovernor.admissionEstimate`'s
    /// floor).
    func settleThinBudget(bytes: Int, tiles: Int) {
        thinBudgetTokens = max(thinBudgetTokens - bytes, -thinBudgetCap)
        stats.thinLinkBackgroundBytes += bytes
        guard tiles > 0 else { return }
        let mean = max(256, bytes / tiles)
        thinTileEstimate = thinTileEstimate == 0 ? mean : (thinTileEstimate + mean) / 2
    }

    /// The owed tiles at `worklist[lo..<lo + count]`, nearest the focus first
    /// (`fastSettleFocus`: the viewer's pointer, else the middle of the
    /// region's latest change): their worklist positions into
    /// `thinOwedOrder[0..<count]`, by a counting sort over squared tile
    /// distance (worklist order within a distance). Preallocated scratch; the
    /// histogram is left all zero.
    func orderOwedNearestFocus(lo: Int, count: Int) {
        let focus = fastSettleFocus()
        let cols = grid.cols
        let fc = focus % cols, fr = focus / cols
        var maxKey = 0
        for n in 0..<count {
            let idx = Int(worklist[lo + n])
            let dc = idx % cols - fc, dr = idx / cols - fr
            let k = dc * dc + dr * dr
            thinOwedKeyCounts[k] += 1
            if k > maxKey { maxKey = k }
        }
        var start: Int32 = 0
        for k in 0...maxKey {
            let c = thinOwedKeyCounts[k]
            thinOwedKeyCounts[k] = start
            start += c
        }
        for n in 0..<count {
            let idx = Int(worklist[lo + n])
            let dc = idx % cols - fc, dr = idx / cols - fr
            let k = dc * dc + dr * dr
            thinOwedOrder[Int(thinOwedKeyCounts[k])] = Int32(lo + n)
            thinOwedKeyCounts[k] += 1
        }
        for k in 0...maxKey { thinOwedKeyCounts[k] = 0 }
    }

    /// A region dissolved (`dissolveRegion`, with the toggle on): its tiles the
    /// STOP didn't reveal (`revealed` bits clear; nil: none revealed) are its
    /// repaint, background until a copy is confirmed. On a thin link, a repaint
    /// of `repaint` tiles costly at the rate it will run (`settleCost` over
    /// `settleCostInputs`, ≥ `settleCostlyUS`) arms the re-form hold.
    func noteThinLinkDissolve(box: (c0: Int, r0: Int, c1: Int, r1: Int), revealed: [UInt8]?,
                              repaint: Int, nowUS: UInt64) {
        for row in box.r0...box.r1 {
            for col in box.c0...box.c1 {
                let idx = row * grid.cols + col
                var owed = true
                if let revealed { owed = revealed[idx >> 3] & (1 << UInt8(idx & 7)) == 0 }
                guard owed != thinBackground[idx] else { continue }
                thinBackground[idx] = owed
                thinBackgroundCount += owed ? 1 : -1
            }
        }
        thinReformHoldUntilUS = 0
        guard repaint > 0, thinLinkCapRate() != nil else { return }
        let (tileBytes, keyframeBytes, rate, videoRateBps) = settleCostInputs()
        let cost = Self.settleCost(pendingTiles: repaint, tileBytes: tileBytes, keyframeBytes: keyframeBytes,
                                   tileRate: rate, videoRate: videoRateBps,
                                   tilesMeasured: stats.tilesSent >= Self.settleTileSampleMin)
        guard cost.costly else { return }
        thinReformHoldUntilUS = nowUS &+ Self.thinLinkReformHoldUS
        stats.thinLinkCostlyDissolves += 1
        traceDrag("region thin-link hold now=\(nowUS) repaint=\(repaint) rate=\(rate) "
                  + "settleMs=\(cost.settleUS / 1000) reformMs=\(cost.reformUS / 1000)")
    }

    /// A region would form now: true (counted) while the re-form hold stands —
    /// within `thinLinkReformHoldUS` of a costly dissolve on a thin link, its
    /// repaint not all confirmed. Ends the hold otherwise.
    func thinLinkHoldsReform(nowUS: UInt64) -> Bool {
        guard thinReformHoldUntilUS != 0 else { return false }
        guard nowUS < thinReformHoldUntilUS, thinBackgroundCount > 0 else {
            thinReformHoldUntilUS = 0
            return false
        }
        stats.thinLinkReformsHeld += 1
        return true
    }
}
