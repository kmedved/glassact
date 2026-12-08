import Foundation
import GlassActWire

/// The thin-link settle budget (Wave 10A, an A/B: `thinLinkSettleBudget`,
/// `RuntimeToggle.hostThinLinkSettleBudget`, off by default; §4.6 "Thin-link
/// settle budget"). Live (iPhone hotspot, 4K, ~3.25 Mbit/s measured by the
/// viewer) the tile governor paced a dissolve's 2,026-tile repaint at
/// 0.79–0.95 MB/s, twice what the link carried: the repaint built a queue that
/// input and video waited behind (SRTT 88 → 360 ms, input → update 575 ms),
/// and a region re-formed 2 s later with its repaint still in flight. With the
/// toggle on, on a link the viewer measured thin (`thinLinkCapacity`: no room,
/// two capacity readings, the fresh one's share under the governor's rate):
/// - while input or video was recent, the background repaint (a dissolve's,
///   a still region's handoff records) spends a bucket of its own refilled at
///   `thinLinkBackgroundShare` of the link; fresh tiles (typing, the cursor's
///   damage) never wait on it, and a full scan's unchanged background tiles
///   stay background (`demoteUnchangedThinBackground`). Once activity
///   subsides the bucket's rate ramps to `thinLinkRelaxShare` of the link and
///   stays there until the repaint lands;
/// - the owed tiles go nearest the focus first (the pointer, else the
///   region's latest change; a pointer parked `focusPointerParkedUS` gives way
///   to the latest change), whether or not the fast focus settle engaged;
/// - a settle is costed at that rate (`settleCostInputs`);
/// - a dissolve judged costly holds off a re-formation for
///   `thinLinkReformHoldUS` of engine time while its repaint is unconfirmed,
///   unless heavy motion goes on (`thinLinkHoldBreakTicks`).
/// Off, or on a link that isn't thin: nothing changes.
extension HostEngine {
    /// The background repaint's share of the viewer-measured link while input
    /// or video is recent: what's left (45 %) carries the video stream, input's
    /// tiles and the cursor without a standing queue behind the repaint.
    static let thinLinkBackgroundShare = 0.55
    /// Input or video (a live region, or one dissolved) within this long makes
    /// the session active: the budget paces the background repaint.
    static let thinLinkActivityWindowUS: UInt64 = 2_000_000
    /// Once the session is no longer active, a repaint the budget was pacing
    /// goes on under the link instead of at the governor's rate (on a thin
    /// link, past it): its bucket's rate ramps from the share to this much of
    /// the link over `thinLinkRelaxRampUS`, keeping its debt, and stays there
    /// until the repaint lands. Snapping it off, a click 2.1 s after the last
    /// input met the governor's whole burst queued ahead of it.
    static let thinLinkRelaxShare = 0.8
    static let thinLinkRelaxRampUS: UInt64 = 1_500_000
    /// Capacity readings (queued spans, `LinkEstimate.queuedSamples`) the
    /// session needs before the link counts as thin: one can be a stall's (a
    /// Wi-Fi session's first readings went 2.3–2.9 Mbit/s before 26.7).
    static let thinLinkMinReadings = 2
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
    /// The hold ends early on this many consecutive ticks whose fresh demand
    /// is over `webpTileLimit` (a scroll, a page swap): held, each would go as
    /// the governor's tile burst, past the link — video is the cheap path there.
    static let thinLinkHoldBreakTicks = 2

    /// The viewer-measured capacity the budget works from if the link is thin:
    /// the fresh reading (`recentCapacityBytesPerSecond`, else the newest in the
    /// last minute), or what was delivered lately if that's more; never the
    /// minute's peak, which a link that stepped down (12 → 2 Mbit/s) keeps
    /// reading for 60 s. Nil with the toggle off, a link with room (`linkRoom`)
    /// and no fresh reading, fewer than `thinLinkMinReadings` readings, no reading, or
    /// a share the governor's rate doesn't exceed (the budget would change
    /// nothing).
    func thinLinkCapacity() -> Int? {
        guard thinLinkSettleBudget, linkEstimate.queuedSamples >= Self.thinLinkMinReadings else { return nil }
        let nowUS = lastEncodeNowUS
        var fresh = linkEstimate.recentCapacityBytesPerSecond(nowUS: nowUS)
        // Room (`linkRoom`) rules it out unless a fresh reading is thin outright (under
        // `LinkRoomPolicy.thinBitsPerSecond`): the bit stands until 3 s of thin readings clear it,
        // so one 6 Mbit/s blip mustn't switch the budget off while the link reads thin now.
        guard !linkRoom.hasRoom || (fresh > 0 && fresh * 8 < LinkRoomPolicy.thinBitsPerSecond) else { return nil }
        if fresh == 0 { fresh = linkEstimate.latestCapacityBytesPerSecond(nowUS: nowUS) }
        guard fresh > 0 else { return nil }
        let capacity = max(fresh, linkEstimate.deliveredBytesPerSecond(nowUS: nowUS))
        return Self.thinLinkShare(capacity) < governor.rate(rateLimit) ? capacity : nil
    }

    /// `thinLinkBackgroundShare` of `capacity` (bytes/s), at least 1.
    static func thinLinkShare(_ capacity: Int) -> Int {
        max(1, Int(Double(capacity) * thinLinkBackgroundShare))
    }

    /// The background budget's rate while the session is active, if the link
    /// is thin (`thinLinkCapacity`); nil otherwise.
    func thinLinkCapRate() -> Int? {
        thinLinkCapacity().map(Self.thinLinkShare)
    }

    /// The background bucket's rate this tick on a link of thin `capacity`:
    /// its share while input (any INPUT, a move too, or text) or video (a live
    /// region, or one dissolved) was within `thinLinkActivityWindowUS`. After
    /// that, while a repaint it was pacing is unconfirmed, the rate ramps to
    /// `thinLinkRelaxShare` of the link over `thinLinkRelaxRampUS` and stays
    /// there. Nil otherwise (not thin, or an idle screen's repaint the budget
    /// wasn't pacing: the governor's rate).
    func thinLinkBudgetRate(capacity: Int?, nowUS: UInt64) -> Int? {
        guard let capacity else { return nil }
        let cap = Self.thinLinkShare(capacity)
        if regionActive { return cap }
        let lastUS = max(lastInputUS, lastDissolveUS)
        guard lastUS != 0 else { return nil }
        let sinceUS = Self.elapsedUS(nowUS, since: lastUS)
        if sinceUS < Self.thinLinkActivityWindowUS { return cap }
        guard thinBudgetRefillUS != 0, thinBackgroundCount > 0 else { return nil }
        let relaxed = max(cap, Int(Double(capacity) * Self.thinLinkRelaxShare))
        let rampUS = min(sinceUS - Self.thinLinkActivityWindowUS, Self.thinLinkRelaxRampUS)
        return cap + Int(Double(relaxed - cap) * Double(rampUS) / Double(Self.thinLinkRelaxRampUS))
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

    /// A full scan (`dirtyRects` nil: the app's drain ticks on its retained
    /// frame, a capture without rects) makes every tile fresh, the background
    /// repaint's too, and fresh tiles never wait on the budget. While it paces,
    /// the background tiles go to the owed pass as a rect tick would have them
    /// (the end of `worklist[0..<worklistFresh]`, which then ends before them):
    /// - a handoff record (`handoffDue`) always: its tile is still by the live
    ///   region's own diff, and a change there is the video's (it takes the tile
    ///   back). Its churn baseline is from before the region formed (region
    ///   tiles are never candidates while it lives), so it can't say;
    /// - a dissolve's repaint tile unless it changed since it was last observed
    ///   (the dissolve observed it from the region's last frame; never observed:
    ///   no baseline to have changed from, `churningCandidateCount`'s rule). One
    ///   that changed — a keystroke in the repaint — stays fresh.
    /// The tiles left fresh keep their order (the rotor's start search reads
    /// it); the moved ones' order is the owed pass's own (nearest the focus).
    /// In place, no allocation. Returns how many moved.
    @discardableResult
    func demoteUnchangedThinBackground() -> Int {
        var kept = 0
        for i in 0..<worklistFresh {
            let idx = Int(worklist[i])
            if handoffDue[idx] { continue }
            if thinBackground[idx] {
                let seen = lastObservedHash[idx]
                if seen == 0 || hashResults[i] == seen { continue }
            }
            if kept != i {
                worklist.swapAt(kept, i)
                hashResults.swapAt(kept, i)
            }
            kept += 1
        }
        let moved = worklistFresh - kept
        worklistFresh = kept
        return moved
    }

    /// Refills the background bucket for this tick and returns what it holds
    /// (`Int.max` when `rate` is nil: not pacing; the next start is empty).
    /// A rate change while pacing (the relax ramp) keeps what it holds, debt too.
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
    /// (`fastSettleFocus`: the viewer's pointer, else the latest change):
    /// their worklist positions into `thinOwedOrder[0..<count]`, by a counting
    /// sort over squared tile distance (worklist order within a distance).
    /// Preallocated scratch; the histogram is left all zero.
    func orderOwedNearestFocus(lo: Int, count: Int, nowUS: UInt64) {
        let focus = fastSettleFocus(nowUS: nowUS)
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

    /// A pointer that hasn't moved for this long (engine time) no longer says
    /// where the user is looking, with the toggle on (`fastSettleFocus`):
    /// typing with the pointer parked aside, the text is.
    static let focusPointerParkedUS: UInt64 = 3_000_000

    /// A fresh tile that changed on a tick answering input (`inputPendingSinceUS`
    /// open: a key, a click, text), with the toggle on: the latest such is the
    /// focus once the pointer is parked (`fastSettleFocus`).
    @inline(__always)
    func noteFocusChange(_ idx: Int, nowUS: UInt64) {
        focusChangeTile = idx
        focusChangeUS = max(nowUS, 1)
    }

    /// Where the user is looking, with the toggle on (`fastSettleFocus`): the
    /// pointer's tile while it moved within `focusPointerParkedUS`. Once it is
    /// parked (or there's none), whichever came last of the latest input's
    /// change (`noteFocusChange`), the parked pointer, and the region's latest
    /// change — nil for that last one (`fastSettleFocus` finds its middle).
    func thinLinkFocus(nowUS: UInt64) -> Int? {
        let pointer = focusPointerTile >= 0 && focusPointerTile < grid.count
        if pointer && Self.elapsedUS(nowUS, since: focusPointerUS) < Self.focusPointerParkedUS {
            return focusPointerTile
        }
        let pointerUS = pointer ? focusPointerUS : 0
        if focusChangeTile >= 0, focusChangeTile < grid.count, focusChangeUS > pointerUS,
           focusChangeUS >= regionLastChangeUS {
            return focusChangeTile
        }
        return pointer && pointerUS >= regionLastChangeUS ? focusPointerTile : nil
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
        thinHoldHeavyTick = Int.min / 2
        thinHoldHeavyStreak = 0
        thinHoldCounted = false
        stats.thinLinkCostlyDissolves += 1
        traceDrag("region thin-link hold now=\(nowUS) repaint=\(repaint) rate=\(rate) "
                  + "settleMs=\(cost.settleUS / 1000) reformMs=\(cost.reformUS / 1000)")
    }

    /// A region would form now, on capture `tick` (`freshCaptureCounter`'s
    /// number for this capture: full-scan drain ticks have none, so they
    /// neither count nor break the streak) whose fresh demand is `demand` tiles: true
    /// while the re-form hold stands — within `thinLinkReformHoldUS` of a
    /// costly dissolve on a thin link, its repaint not all confirmed — and
    /// the motion isn't heavy: the hold ends on the `thinLinkHoldBreakTicks`th
    /// consecutive capture with `demand` over `webpTileLimit`. Ends the hold
    /// otherwise. Each hold that puts a formation off counts once
    /// (`thinLinkReformsHeld`).
    func thinLinkHoldsReform(nowUS: UInt64, demand: Int, tick: Int) -> Bool {
        guard thinReformHoldUntilUS != 0 else { return false }
        guard nowUS < thinReformHoldUntilUS, thinBackgroundCount > 0 else {
            thinReformHoldUntilUS = 0
            return false
        }
        if demand > Self.webpTileLimit {
            if tick != thinHoldHeavyTick {
                thinHoldHeavyStreak = tick == thinHoldHeavyTick &+ 1 ? thinHoldHeavyStreak + 1 : 1
                thinHoldHeavyTick = tick
            }
            if thinHoldHeavyStreak >= Self.thinLinkHoldBreakTicks {
                thinReformHoldUntilUS = 0
                stats.thinLinkHoldsBroken += 1
                traceDrag("region thin-link hold broken now=\(nowUS) demand=\(demand) ticks=\(thinHoldHeavyStreak)")
                return false
            }
        }
        if !thinHoldCounted {
            thinHoldCounted = true
            stats.thinLinkReformsHeld += 1
        }
        return true
    }
}
