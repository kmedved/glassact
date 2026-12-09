import Foundation
import GlassActCodec
import GlassActTransport
import GlassActWire

/// Video (§4.6): pinned full-screen region formation, encoder
/// service, per-tile handoff, quality pressure and dissolve.
/// HostEngine extension: encodeQueue-confined like the engine itself.
extension HostEngine {
    // MARK: - Video regions

    // MARK: - Settling a still region

    /// The live region's settle once its motion stops (§4.6), stored in the
    /// engine (`regionSettle`) and owned here. A still period runs from
    /// `regionLastChangeUS`, the region's last change of ≥ 32 tiles.
    struct RegionSettle {
        /// When `serviceStillRegion` may run its next pass (its throttle).
        var nextServiceUS: UInt64 = 0
        /// The still period judged (its `regionLastChangeUS`); nil: none yet.
        var judgedStillSinceUS: UInt64?
        /// That still period is on a link where settling is costly
        /// (`settleCostlyUS`): its tiles go exact by paced handoff records
        /// from `handoffStillUS` on (and, with `settleHold`, the region is
        /// held instead of dissolving).
        var costly = false
        /// …held, and its records take long enough that one re-sharpening
        /// keyframe first is worth its bytes (`settleResharpenDue`).
        var resharpen = false
        /// The quiet limit the hold replaced (0: not holding).
        var heldFromLimit = 0
        /// The hold's last sign of converging (its start, a record scheduled
        /// or confirmed, a reveal, or the region found exact): the liveness
        /// bound (`checkSettleHold`) counts from it.
        var progressUS: UInt64 = 0
        /// Records the queue gate held back this still period, and its last
        /// reading (µs; nil: nothing of ours queued, or no fresh reading).
        var blocked = 0
        var gateQueueUS: UInt64?
        /// The fast focus settle (`fastFocusSettle`): the still period it
        /// engaged for (its `regionLastChangeUS`; nil: none), the focus its
        /// order was built around (a tile; -1: none built for this region)
        /// and how many tiles that order holds, and when its last wave was
        /// scheduled.
        var fastStillSinceUS: UInt64?
        var fastFocus = -1
        var fastOrderCount = 0
        var fastWaveUS: UInt64 = 0
    }

    /// What one handoff pass found (`handOffStillTiles`).
    struct HandoffPass {
        /// Region tiles not yet back on an exact canvas copy after the pass
        /// (showing video, or a change no delivered frame carries).
        var shown = 0
        /// Of those, still ones with an ACKed copy whose hash the budget left
        /// for a later pass (they may yet be revealed for free).
        var unhashed = 0
        /// It hashed, revealed or scheduled something.
        var worked = false
    }

    /// A pass of `settleStillRegion` from `tick` at most this often, and this
    /// often once a pass found nothing to do…
    static let stillServicePeriodUS: UInt64 = 33_000
    static let stillServiceIdlePeriodUS: UInt64 = 250_000
    /// …and only once no capture or drain tick has serviced the region for
    /// this long (the app's own drain waits 100 ms).
    static let stillServiceIdleUS: UInt64 = 100_000
    /// A pass from `tick` hashes this many still tiles at most: the whole
    /// region once (5K: 3,600 tiles, ~4 ms), off the capture's path.
    static let stillServiceHashBudget = 4096
    /// Settling is costly (WAN) when the still tiles' repaint (pending tiles ×
    /// the session's bytes a tile, at the tile path's rate) or the keyframe a
    /// re-formation would cost (the session's mean sync frame, at the video
    /// stream's) takes at least this long: records (and, with `settleHold`,
    /// the hold). Cheaper links wait for the region's dissolve as before
    /// (LAN: both well under 0.2 s).
    static let settleCostlyUS: UInt64 = 500_000
    /// The re-sharpen is worth a keyframe when the records take at least this
    /// long, and longer than the keyframe itself.
    static let settleResharpenMinUS: UInt64 = 1_000_000
    /// Bytes a tile record is taken to cost until the session has sent this
    /// many tiles to measure it by.
    static let settleDefaultTileBytes = 4096
    static let settleTileSampleMin = 64
    /// The still tiles' hashes not all known by then, it judges anyway.
    static let settleJudgeWaitUS: UInt64 = 250_000
    /// Handoff records aren't scheduled while the path holds a standing
    /// queue this deep (those already scheduled go on at the governor's pace).
    static let settleQueueMaxUS: UInt64 = 60_000
    /// A costly still period's re-sharpen: once, at least this long after the
    /// last keyframe.
    static let settleResharpenMinIntervalUS: UInt64 = 1_000_000
    /// The hold, in wall time from the region's last motion
    /// (`checkSettleHold`; the region is exact long before). While it lasts
    /// the quiet limit is out of reach (`settleHoldTicks`, an hour, the
    /// bound `regionQuietFloor` keeps too): counted in ticks it would end at
    /// a different time on every capture rate.
    static let settleHoldUS: UInt64 = 30_000_000
    static let settleHoldTicks = 72_000
    /// After a costly still period, a tile re-claimed within this of its
    /// record handoff backs off (`claimTile`; 10 s otherwise): a 2 s
    /// slideshow page still does, a pause to read doesn't.
    static let settleRechurnWindowUS: UInt64 = 3_000_000

    /// The live region's work between captures, from `tick` (§4.6). A still
    /// screen sends no captures, and the app's drain ticks run only while
    /// tile work waits: without this nothing would hand still tiles back
    /// before the region's quiet dissolve (2.1 s, or 6.3 s after a quick
    /// re-form), whose repaint then started from scratch. Once the region has
    /// been still for `handoffStillUS`, and while no encode tick has serviced
    /// it lately, a pass reveals what the canvas already holds and, on a
    /// costly settle, schedules records — owed tile work, which wakes the
    /// app's drain, whose tick then sends them and the re-sharpen.
    func serviceStillRegion(nowUS: UInt64) {
        checkSettleHold(nowUS: nowUS)
        guard regionActive, regionStartSent, handoffActive, !contentPaused, state == .running,
              nowUS >= regionSettle.nextServiceUS,
              Self.elapsedUS(nowUS, since: lastEncodeNowUS) >= Self.stillServiceIdleUS else { return }
        // (From `fastSettleStillUS` once the fast focus settle engages.)
        let stillUS = Self.elapsedUS(nowUS, since: regionLastChangeUS)
        guard stillUS >= handoffStillUS
                || fastFocusSettle && stillUS >= Self.fastSettleStillUS && engageFastSettle(nowUS: nowUS) else { return }
        let worked = settleStillRegion(nowUS: nowUS, hashBudget: Self.stillServiceHashBudget)
        regionSettle.nextServiceUS = nowUS + (worked ? Self.stillServicePeriodUS : Self.stillServiceIdlePeriodUS)
    }

    /// The handoff pass (`handOffStillTiles`), and once per still period the
    /// judgement of its cost: still tiles left showing video × the session's
    /// bytes a tile ÷ the governor's rate — the time the dissolve's repaint
    /// would take. Costly (WAN): records go now, paced (with `settleHold`,
    /// plus one re-sharpen, `refreshDue`, and the hold). Not: as before.
    /// Measured cost, not RTT: a long path with room settles fast, and a near
    /// one can be thin.
    @discardableResult
    func settleStillRegion(nowUS: UInt64, hashBudget: Int) -> Bool {
        // Not before the region reached the viewer: until its START goes no
        // tile shows video, and an empty pass would judge nothing to settle.
        guard regionStartSent, handoffActive else { return false }
        checkSettleHold(nowUS: nowUS)
        let stillUS = Self.elapsedUS(nowUS, since: regionLastChangeUS)
        let judged = regionSettle.judgedStillSinceUS == regionLastChangeUS
        let settling = stillUS >= handoffStillUS
        var pass = handOffStillTiles(nowUS: nowUS, hashBudget: hashBudget,
                                     settleRecords: settling && judged && regionSettle.costly,
                                     fast: fastFocusSettle && engageFastSettle(nowUS: nowUS))
        guard settling, regionActive, !judged,
              pass.unhashed == 0 || stillUS >= handoffStillUS + Self.settleJudgeWaitUS else { return pass.worked }
        let cost = judgeSettle(pendingTiles: pass.shown, nowUS: nowUS)
        let pending = ledger.pendingRepaintCount
        if regionSettle.costly {
            pass.worked = handOffStillTiles(nowUS: nowUS, hashBudget: 0, settleRecords: true).worked || pass.worked
        }
        traceDrag("region settle tick=\(videoTickCounter) now=\(nowUS) stillSince=\(regionLastChangeUS) "
                  + "pending=\(pass.shown) \(cost) costly=\(regionSettle.costly) resharpen=\(regionSettle.resharpen) "
                  + "scheduled=\(ledger.pendingRepaintCount - pending) blocked=\(regionSettle.blocked) "
                  + "gateQueueMs=\(regionSettle.gateQueueUS.map { "\($0 / 1000)" } ?? "-")")
        return pass.worked
    }

    /// The wall-time quiet limit `limit` ticks stand for (`tick`'s rule).
    func quietWallUS(limit: Int) -> UInt64 {
        Self.videoQuietUSLimit &* UInt64(max(limit, regionQuietFloor)) / UInt64(Self.videoQuietTicksLimit)
    }

    /// Ends a hold that has served its time, or that has stopped converging:
    /// not exact and, since the region last changed, nothing scheduled,
    /// revealed or confirmed for as long as the quiet limit it replaced
    /// (records the gate never lets go, or a link that confirms nothing).
    /// The region then dissolves as it would have without the hold — the
    /// worst case is the old behaviour plus that wait.
    func checkSettleHold(nowUS: UInt64) {
        guard regionActive, regionSettle.heldFromLimit != 0 else { return }
        let replacedUS = quietWallUS(limit: regionSettle.heldFromLimit)
        let reason: String
        if Self.elapsedUS(nowUS, since: regionLastChangeUS) >= max(Self.settleHoldUS, replacedUS) {
            reason = "served"
        } else if Self.elapsedUS(nowUS, since: max(regionSettle.progressUS, regionLastChangeUS)) >= replacedUS {
            if regionExact(besidesChangesAt: .max) {
                regionSettle.progressUS = nowUS // (exact: holding costs nothing)
                return
            }
            reason = "stalled"
        } else {
            return
        }
        releaseSettleHold()
        traceDrag("region hold released reason=\(reason) tick=\(videoTickCounter) now=\(nowUS) "
                  + "blocked=\(regionSettle.blocked) gateQueueMs=\(regionSettle.gateQueueUS.map { "\($0 / 1000)" } ?? "-")")
    }

    /// Judges this still period's settle (`settleStillRegion`), measured
    /// from what the session has sent: its repaint at the tile path's rate,
    /// and a re-formation's keyframe at the video stream's (the link
    /// estimate, else the video gate's rate; unknown: it doesn't count).
    @discardableResult
    func judgeSettle(pendingTiles: Int, nowUS: UInt64) -> String {
        regionSettle.judgedStillSinceUS = regionLastChangeUS
        regionSettle.blocked = 0
        // The governor's rate as the transport now paces it: with no encode
        // tick or ACK since the motion stopped, its share of the stack would
        // still be the one video left it (down to a quarter).
        applyPace(nowUS: nowUS)
        let (tileBytes, keyframeBytes, rate, videoRateBps) = settleCostInputs()
        let cost = Self.settleCost(pendingTiles: pendingTiles, tileBytes: tileBytes, keyframeBytes: keyframeBytes,
                                   tileRate: rate, videoRate: videoRateBps,
                                   tilesMeasured: stats.tilesSent >= Self.settleTileSampleMin)
        let (settleUS, reformUS) = (cost.settleUS, cost.reformUS)
        // Held, and re-sharpened, only on a codec the link still allows: a
        // loss of room waits for the next region (`allowedVideoCodecs`), which
        // a hold would put off, and a keyframe for a region counting down to
        // its dissolve is wasted.
        let held = cost.costly && settleHold && allowedVideoCodecs.contains(activeVideoCodec)
        regionSettle.costly = cost.costly
        regionSettle.resharpen = cost.resharpen && held
        lastSettleJudgement = (settleUS, reformUS, rate)
        if regionSettle.costly {
            stats.videoSettlesCostly += 1
            regionSettle.progressUS = nowUS
        }
        if held {
            stats.videoSettlesHeld += 1
            if regionSettle.heldFromLimit == 0 { regionSettle.heldFromLimit = regionQuietLimit }
            regionQuietLimit = max(regionQuietLimit, Self.settleHoldTicks)
        } else {
            releaseSettleHold()
        }
        return glassactDragDebug ? "tileBytes=\(tileBytes) keyframeBytes=\(keyframeBytes) rate=\(rate) videoRate=\(videoRateBps) "
            + "settleMs=\(settleUS / 1000) reformMs=\(reformUS / 1000)" : ""
    }

    /// What a settle is costed by, as the session has measured it: its mean
    /// bytes a tile (until it has sent `settleTileSampleMin`, a default) and a
    /// sync frame (0: none yet), the governor's rate and the video stream's
    /// (the link estimate, else the video gate's). Rates in bytes/s.
    func settleCostInputs() -> (tileBytes: Int, keyframeBytes: Int, tileRate: Int, videoRate: Int) {
        let tileBytes = stats.tilesSent >= Self.settleTileSampleMin
            ? stats.tileBytesOut / stats.tilesSent : Self.settleDefaultTileBytes
        let syncFrames = stats.videoRegionsFormed + stats.videoRefreshes + stats.videoSyncRequestSyncs
            + stats.videoCodecUpgrades + stats.videoGenerationSkips
        let keyframeBytes = syncFrames > 0 ? stats.videoSyncBytesSent / syncFrames : 0
        return (tileBytes, keyframeBytes, max(1, thinLinkSettleRate), max(linkCapacityBytesPerSecond, videoRate.rate))
    }

    /// The settle's cost (`judgeSettle`): the still tiles' repaint at the tile
    /// path's rate (`tileRate`), and a re-formation's keyframe at the video
    /// stream's (`videoRate`; 0: unknown, it doesn't count — dividing it by
    /// the tile governor's share-capped rate read any slow-started LAN as a
    /// WAN). Costly when either takes ≥ `settleCostlyUS`; a re-sharpen when
    /// the records take ≥ `settleResharpenMinUS` and longer than a keyframe
    /// (at the tile path's rate when video's is unknown), on a measured tile
    /// size only. Rates in bytes/s.
    static func settleCost(pendingTiles: Int, tileBytes: Int, keyframeBytes: Int, tileRate: Int, videoRate: Int,
                           tilesMeasured: Bool) -> (costly: Bool, resharpen: Bool, settleUS: UInt64, reformUS: UInt64) {
        let tileRate = UInt64(max(1, tileRate))
        let keyframe = UInt64(max(0, keyframeBytes)) &* 1_000_000
        let settleUS = UInt64(max(0, pendingTiles)) &* UInt64(max(1, tileBytes)) &* 1_000_000 / tileRate
        let reformUS = videoRate > 0 ? keyframe / UInt64(videoRate) : 0
        let costly = max(settleUS, reformUS) >= settleCostlyUS
        let keyframeUS = videoRate > 0 ? reformUS : keyframe / tileRate
        let resharpen = costly && tilesMeasured && settleUS >= max(settleResharpenMinUS, keyframeUS)
        return (costly, resharpen, settleUS, reformUS)
    }

    /// Back to the quiet limit the hold replaced: a change too small to keep
    /// a region alive (typing, a caret) ends the hold, as it ends a region —
    /// the lossless tile path carries those better.
    func releaseSettleHold() {
        guard regionSettle.heldFromLimit != 0 else { return }
        regionQuietLimit = max(regionSettle.heldFromLimit, regionQuietFloor)
        regionSettle.heldFromLimit = 0
    }

    /// The live region has started and been still for `handoffStillUS` (or
    /// the fast focus settle engaged for this still period): what its handoff
    /// passes schedule is settle work, like a dissolve's repaint (§4.3 step 6:
    /// VP8L probed at the settle cap — captures are quiet).
    var regionSettling: Bool {
        regionActive && regionStartSent
            && (Self.elapsedUS(lastEncodeNowUS, since: regionLastChangeUS) >= handoffStillUS
                || regionSettle.fastStillSinceUS == regionLastChangeUS)
    }

    /// The live region has started and its tiles, but those the capture at
    /// `nowUS` just changed, are all back on exact canvas copies (REVEAL or
    /// confirmed records): none shows video, and none has a change no
    /// delivered frame carries that its canvas copy doesn't already hold.
    func regionExact(besidesChangesAt nowUS: UInt64) -> Bool {
        guard regionActive, regionStartSent, handoffActive else { return false }
        let (c0, r0, c1, r1) = regionTileBox
        for row in r0...r1 {
            for col in c0...c1 {
                let idx = row * grid.cols + col
                if regionTileChangedUS[idx] == nowUS { continue }
                if videoShown[idx] { return false }
                if claimPending[idx] {
                    let acked = ledger[idx].ackedHash
                    if acked == 0 || stillHash[idx] != acked { return false }
                }
            }
        }
        return true
    }

    /// A costly still period's one re-sharpening keyframe, when its records
    /// take longer than the keyframe: due from `handoffStillUS` of
    /// stillness, when none went since the motion stopped (`refreshDue` adds
    /// its own damage test).
    func settleResharpenDue(nowUS: UInt64) -> Bool {
        regionSettle.resharpen && regionSettle.judgedStillSinceUS == regionLastChangeUS
            && Self.elapsedUS(nowUS, since: regionLastChangeUS) >= handoffStillUS
            && lastRegionSyncUS <= regionLastChangeUS
            && Self.elapsedUS(nowUS, since: lastRegionSyncUS) >= Self.settleResharpenMinIntervalUS
    }

    /// Reduced video phase for INV-4-dropped ticks: an active region keeps
    /// streaming (its frames don't ride batches) and can still dissolve;
    /// without one, motion under this capture's own dirty rects can form one
    /// (`formOnSaturatedTick`). Either way no batch goes out.
    func videoSaturatedTick(frame: UnsafeRawBufferPointer, bytesPerRow: Int,
                            dirtyRects: [DirtyRect]?, nowUS: UInt64) {
        videoTickCounter += 1
        if dirtyRects != nil { freshCaptureCounter += 1 }
        guard regionActive else {
            formOnSaturatedTick(frame: frame, bytesPerRow: bytesPerRow, dirtyRects: dirtyRects, nowUS: nowUS)
            return
        }
        serviceRegion(frame: frame, bytesPerRow: bytesPerRow, dirtyRects: dirtyRects, nowUS: nowUS)
        if regionActive && regionQuietTicks >= regionQuietLimit {
            dissolveRegion(nowUS: nowUS)
        }
    }

    /// Formation on an INV-4-dropped tick (§4.6). On a jittery path ACKs wait
    /// for radio wakes and both batch slots stay open for seconds; motion
    /// then never reached a normal tick's formation and all went, later, as
    /// lossless tiles (live, 2026-12-04: phone hotspot, Wi-Fi power save on
    /// the Host). The rule is the normal tick's (`videoPhase`), on a bounded
    /// look: only the tiles under this capture's own dirty rects are hashed —
    /// no missed damage, no owed tiles, nothing drained — at most
    /// `saturatedFormHashCap` of them, sampled evenly; ≥ 32 of those sampled
    /// must churn (changed since their last observation and differ from the
    /// ACKed copy) and qualify. Sampling only makes it stricter. A tile never
    /// observed (`lastObservedHash` 0) isn't evidence yet, only observed.
    /// What was hashed becomes the new observation, as on a normal tick. A
    /// region formed here streams from this tick; the batch limit stands (its
    /// frames ride the video stream).
    ///
    /// No rects (nil, a full scan) get no look: on a saturated link they are
    /// the app's synthetic ticks draining a quiet screen (30 a second while
    /// a repaint goes out), never motion: looking at them was 85 % of all
    /// looks at 5K, 0.3–0.6 ms each (BENCHMARKS 2026-12-04). A capture
    /// carries its rects.
    ///
    /// Shares the tick-local `worklist`/`hashResults` scratch with
    /// `collectCandidates` (an extension holds no storage of its own): both
    /// are rebuilt by the next tick that collects candidates, and nothing
    /// reads them between ticks.
    func formOnSaturatedTick(frame: UnsafeRawBufferPointer, bytesPerRow: Int,
                             dirtyRects: [DirtyRect]?, nowUS: UInt64) {
        // (a full scan gets no look, nor does it break a two-capture run: `twoTickVideoForm`)
        guard let rects = dirtyRects else { return }
        guard firstBatchSent, videoEncoderFactory != nil, !videoStalled, !videoSuppressed,
              videoTickCounter - lastDissolveTick >= Self.videoReformGuardTicks else {
            formChurnUS = 0
            return
        }
        worklist.removeAll(keepingCapacity: true)
        defer {
            worklist.removeAll(keepingCapacity: true)
            worklistFresh = 0
        }
        candidateEpoch &+= 1
        if candidateEpoch == 0 {
            candidateEpoch = 1
            for i in 0..<candidateMark.count { candidateMark[i] = 0 }
        }
        let ts = TileGrid.tileSize
        for r in rects {
            guard r.width > 0 && r.height > 0 else { continue }
            let c0 = max(0, r.x) / ts
            let c1 = min(grid.width - 1, r.x + r.width - 1) / ts
            let r0 = max(0, r.y) / ts
            let r1 = min(grid.height - 1, r.y + r.height - 1) / ts
            guard c0 <= c1 && r0 <= r1 && c0 < grid.cols && r0 < grid.rows else { continue }
            for row in r0...r1 {
                for col in c0...c1 {
                    let idx = row * grid.cols + col
                    if candidateMark[idx] != candidateEpoch {
                        candidateMark[idx] = candidateEpoch
                        worklist.append(Int32(idx))
                    }
                }
            }
        }
        let total = worklist.count
        guard total >= Self.pinnedFormMinTiles else {
            formChurnUS = 0  // (a capture that can't churn: a two-capture run starts over)
            return
        }
        if total > Self.saturatedFormHashCap {
            // Evenly over the rects' tiles, in place (index i * total / cap ≥ i).
            for i in 0..<Self.saturatedFormHashCap {
                worklist[i] = worklist[i * total / Self.saturatedFormHashCap]
            }
            worklist.removeLast(total - Self.saturatedFormHashCap)
        }
        worklistFresh = worklist.count
        hashCandidates(frame: frame, bytesPerRow: bytesPerRow)
        var demand = 0, churning = 0
        for i in 0..<worklist.count {
            let idx = Int(worklist[i])
            let h = hashResults[i]
            if ledger.qualifies(idx, hash: h) { demand += 1 }
            let seen = lastObservedHash[idx]
            if seen != 0 && h != seen && h != ledger[idx].ackedHash { churning += 1 }
        }
        if demand >= Self.pinnedFormMinTiles && churning >= Self.pinnedFormMinTiles {
            // (the thin-link hold reads the rects' demand: the sample's, scaled to all of them)
            let rectDemand = demand * total / worklist.count
            // Wave 10B, `twoTickVideoForm`: only the second churning capture in a row forms, but
            // large fresh churn (> `webpTileLimit` by the sample, as a normal tick's in
            // `encodeTick`) at once; the thin-link hold looks at this capture whatever two ticks
            // decide (its heavy streak counts it), so a recovery each would allow on its second
            // capture forms on that one, not a third.
            let second = !twoTickVideoForm || secondChurnTick(nowUS: nowUS) || rectDemand > Self.webpTileLimit
            let held = thinLinkHoldsReform(nowUS: nowUS, demand: rectDemand, tick: freshCaptureCounter)
            if !second {
                stats.videoFormsDeferred += 1
            } else if !held {
                formRegion(frame: frame, bytesPerRow: bytesPerRow, nowUS: nowUS)
                if regionActive {
                    stats.videoSaturatedForms += 1
                    traceDrag("region form on a saturated tick tick=\(videoTickCounter) now=\(nowUS) "
                              + "rectTiles=\(total) hashed=\(worklist.count) churning=\(churning)")
                    return
                }
            }
        } else {
            formChurnUS = 0  // (no churn: a two-capture run starts over)
        }
        noteObservedHashes()
    }

    /// `demandCount`: this tick's fresh tiles (its own damage, not owed
    /// tiles) that wanted to send, admitted or deferred by the governor.
    /// Formation keys on it — gated on admitted tiles alone, a thin (or
    /// just-starting) link's small budget would keep big motion off video,
    /// the cheaper path exactly there.
    func videoPhase(frame: UnsafeRawBufferPointer, bytesPerRow: Int,
                    dirtyRects: [DirtyRect]?, demandCount: Int, nowUS: UInt64,
                    retainedFrameDrain: Bool = false) {
        videoTickCounter += 1
        let churning = !regionActive && demandCount >= Self.pinnedFormMinTiles
            && churningCandidateCount(atLeast: Self.pinnedFormMinTiles)
        // A capture: its own rects, or motion a full scan found. A drain of the retained frame
        // never is, whatever it finds (a saturated capture hashed only a sample, so its rescan can
        // find the rest changed: not motion), so it neither counts nor breaks the thin-link hold's
        // heavy streak.
        if !retainedFrameDrain && (dirtyRects != nil || churning) { freshCaptureCounter += 1 }
        // A 3-tick guard after a dissolve only prevents same-instant thrash.
        // The trigger is CHURN, not qualification: a dissolve repaint's cold
        // tiles qualify for their whole ACK round trip, and any lost to
        // datagram loss re-qualify again on timeout — counting those would
        // re-form the full-screen region from its own repaint on a static
        // screen.
        if churning && videoTickCounter - lastDissolveTick >= Self.videoReformGuardTicks {
            if retainedFrameDrain && (twoTickVideoForm || thinReformHoldUntilUS != 0) {
                // A drain's churn is no motion vote: not a churning capture for two ticks, nor a heavy
                // one for the hold (Wave 10B review, Astra). Its tiles went out above, as records.
                stats.videoDrainVotesIgnored += 1
            } else if twoTickVideoForm && !secondChurnTick(nowUS: nowUS) {
                // The first capture of churn (Wave 10B): its tiles went out above, as records; a
                // second in a row forms the region. The thin-link hold looks at this one too (its
                // heavy streak counts it): a recovery it would allow on its second heavy capture
                // forms on that one, not a third.
                stats.videoFormsDeferred += 1
                _ = thinLinkHoldsReform(nowUS: nowUS, demand: demandCount, tick: freshCaptureCounter)
            } else if scrollLeaseHolds(nowUS: nowUS) {
                // A verified scroll's residual fits the tile budget: the
                // scrolled content stays exact (the lossless scroll lease).
                stats.scrollLeaseFormationsHeld += 1
            } else if !thinLinkHoldsReform(nowUS: nowUS, demand: demandCount, tick: freshCaptureCounter) {
                formRegion(frame: frame, bytesPerRow: bytesPerRow, nowUS: nowUS)
                if regionActive { return }
            }
        } else if !regionActive && dirtyRects != nil {
            formChurnUS = 0  // (a capture without churn starts a two-capture run over; a full scan doesn't)
        }
        noteObservedHashes()
        if regionActive {
            serviceRegion(frame: frame, bytesPerRow: bytesPerRow, dirtyRects: dirtyRects, nowUS: nowUS)
            if regionActive && regionQuietTicks >= regionQuietLimit {
                dissolveRegion(nowUS: nowUS)
            }
        }
    }

    /// This capture churned enough to form a region (`twoTickVideoForm`): whether it is the second
    /// in a row (the last churning capture within `twoTickFormWindowUS` before it, with no capture
    /// without churn between them: `formChurnUS`), which forms; this one is recorded either way.
    func secondChurnTick(nowUS: UInt64) -> Bool {
        let second = formChurnUS != 0 && Self.elapsedUS(nowUS, since: formChurnUS) <= Self.twoTickFormWindowUS
        formChurnUS = max(nowUS, 1)
        return second
    }

    /// Ticks after a dissolve before a region may form again, on either path:
    /// it only stops same-instant thrash (the churn rule keeps the repaint out).
    static let videoReformGuardTicks = 3
    /// Tiles a saturated tick hashes at most for formation evidence (4 MB,
    /// a fraction of a millisecond): a full-screen rect at 5K is 3,600.
    static let saturatedFormHashCap = 256

    /// True when at least `threshold` of this tick's fresh candidates
    /// actually changed since their last observation (and differ from the
    /// ACKed copy). Must run before `noteObservedHashes` refreshes
    /// `lastObservedHash`. Owed tiles (repaint, carry) aren't fresh, and a
    /// tile never observed has no baseline to have changed from — the rule
    /// the saturated tick (`formOnSaturatedTick`) and large fresh churn
    /// (`encodeTick`) already use. Counted, owed tiles never observed (a
    /// tick that forms returns before observing; a dissolve leaves tiles it
    /// can't reveal unknown) formed the region on a still screen whenever a
    /// coalesced rect or a full scan swept over them
    /// (`ScrollSearchGateTests.neverObservedOwedTilesDontFormVideo`). The
    /// cost: motion on tiles never observed forms a tick later.
    func churningCandidateCount(atLeast threshold: Int) -> Bool {
        var churning = 0
        for i in 0..<worklistFresh {
            let idx = Int(worklist[i])
            let h = hashResults[i]
            let seen = lastObservedHash[idx]
            if seen != 0 && h != seen && h != ledger[idx].ackedHash {
                churning += 1
                if churning >= threshold { return true }
            }
        }
        return false
    }

    /// Records this tick's candidate hashes as the last observation of each
    /// position — the churn baseline for the next formation check.
    func noteObservedHashes() {
        for i in 0..<worklist.count {
            lastObservedHash[Int(worklist[i])] = hashResults[i]
        }
    }

    /// Forms the full-screen region (trimmed to even pixel dimensions —
    /// HEVC 4:2:0 needs them) and submits its first frame as a sync frame.
    func formRegion(frame: UnsafeRawBufferPointer, bytesPerRow: Int, nowUS: UInt64) {
        guard let factory = videoEncoderFactory, !videoStalled, !videoSuppressed else { return }
        let c0 = 0, r0 = 0
        var c1 = grid.cols - 1
        var r1 = grid.rows - 1
        let ts = TileGrid.tileSize
        let x = 0, y = 0
        // Drop edge tiles that would make pixel dims odd (HEVC 4:2:0).
        if (min((c1 + 1) * ts, grid.width) - x) & 1 == 1 { c1 -= 1 }
        if (min((r1 + 1) * ts, grid.height) - y) & 1 == 1 { r1 -= 1 }
        let w = min((c1 + 1) * ts, grid.width) - x
        let h = min((r1 + 1) * ts, grid.height) - y
        guard c1 >= c0, r1 >= r0, w >= ts, h >= ts else { return }
        // Paging anti-thrash: re-forming shortly after a dissolve (both in
        // ticks AND wall time) means the quiet limit undershot the workload's
        // gaps — escalate it so the region survives them (each avoided dissolve
        // saves a lossless repaint); a re-form after a real calm resets it.
        let quickReform = videoTickCounter - lastDissolveTick <= Self.videoReformWindowTicks
            && lastDissolveUS != 0 && Self.elapsedUS(nowUS, since: lastDissolveUS) <= Self.videoReformWindowUS
        updateThinLinkHoldVideo(nowUS: nowUS)
        if thinLinkHoldVideoActive { stats.thinLinkHoldVideoRegions += 1 }
        regionQuietLimit = max(quickReform ? Self.videoQuietTicksMax : Self.videoQuietTicksLimit, regionQuietFloor)
        // The motion scale (Wave 10A): a region after a long while without one, or on a fast link now
        // (Wave 11: the LAN guard, `motionFitCapacityBps` nil, not the room bit, which a 5G link has
        // while its motion still doesn't fit), starts the ladder over at full size (the link it
        // stepped down on may be long gone). Wave 13A: not a level a full encoder stepped to
        // (`MotionScaleLadder.encoderScaled`): this geometry's encoder is as slow on a fast link and
        // after a gap (a new geometry is a new engine); it climbs on clean windows instead.
        if motionLadder.percent < 100, !motionLadder.encoderScaled, motionFitCapacityBps(nowUS: nowUS) == nil
            || (lastDissolveUS != 0 && Self.elapsedUS(nowUS, since: lastDissolveUS) >= Self.motionLadderResetUS) {
            motionLadder.reset(nowUS: nowUS)
        }
        // Wave 12B (`MotionScaleLadder.formThin`): on a thin link the Viewer measured (two recent
        // readings, the ladder's `linkMeasured`), a region forms at the level the capacity allows.
        // Never on a link not yet measured (a session's first region forms before any reading, its
        // capacity the startup ramp's cap, on a LAN too), nor a fast one (`motionFitCapacityBps` nil).
        if motionScaleLadder, reducedHEVCNegotiated, linkEstimate.recentCapacityReadings(nowUS: nowUS) >= 2,
           let capBps = motionFitCapacityBps(nowUS: nowUS), capBps <= MotionScaleLadder.formThinMaxCapBps,
           let percent = motionLadder.formThin(capacityBps: capBps, nowUS: nowUS) {
            stats.videoRegionsFormedThin += 1
            traceDrag("motion scale formed thin → \(percent) tick=\(videoTickCounter) cap=\(capBps)")
        }
        // Try negotiated codecs in preference order; a codec whose encoder
        // won't start simply yields to the next.
        regionGeneration &+= 1
        let generation = regionGeneration
        // HEVC 4:4:4 (Wave 7.5): the link's headroom, read once, here; nil when 4:4:4 isn't in play.
        let headroom = hevc444Negotiated ? hevc444Headroom(nowUS: nowUS) : nil
        var started: (encoder: any VideoRegionEncoder, codec: UInt8)?
        var asked444 = false
        var scale = 100
        var reused = false
        let deliver: ([UInt8], Bool, [UInt8]?) -> Void = { [weak self] data, sync, config in
            self?.videoEncoderDelivered(generation: generation, data: data, sync: sync, config: config)
        }
        for codec in allowedVideoCodecs {
            asked444 = headroom?.proven == true && WireCaps.bit(forVideoCodec: codec) == WireCaps.videoHEVC
            // The motion scale (Wave 10A): a region forms at the ladder's level on a link it has
            // stepped down on (never with 4:4:4, which only a link with headroom gets).
            scale = !asked444 && effectiveMotionScalePercent < 100 && codec == VideoCodec.hevc
                ? effectiveMotionScalePercent : 100
            // Session reuse (Wave 10B): the encoder a quiet dissolve parked, if it codes what this
            // region would ask a new one for.
            if videoSessionReuse, let parked = parkedEncoder, parked.codec == codec, parked.width == w,
               parked.height == h, parked.scale == scale, parked.chroma444 == asked444 {
                parkedEncoder = nil
                if parked.encoder.restartStream(onFrame: deliver) {
                    started = (parked.encoder, codec)
                    reused = true
                    break
                }
                parked.encoder.stop()
                stats.videoSessionsReleased += 1
            }
            guard let encoder = factory(codec) else { continue }
            if asked444 { encoder.setChroma444(true) }
            if scale < 100 { encoder.setMotionScale(scale) }
            if encoder.start(width: w, height: h, onFrame: deliver) {
                started = (encoder, codec)
                break
            }
        }
        guard let (encoder, startedCodec) = started else { return }
        // (Wave 10B, `videoBurstBound`: stale motion evidence gone before the new encoder starts
        // under the unlock's ceilings, `beginRegionStream`)
        if videoBurstBound { applyVideoHeadroom() }
        // (one session kept at a time: a region on another frees the parked one)
        if !reused, parkedEncoder != nil { releaseParkedEncoder() }
        regionRequestedScale = scale
        regionRequested444 = asked444
        if encoder.motionScalePercent < 100 { stats.videoRegionsScaled += 1 }
        regionChroma = Self.hevc444Choice(toggle: videoHEVC444, negotiated: hevc444Negotiated,
                                          hevc: WireCaps.bit(forVideoCodec: startedCodec) == WireCaps.videoHEVC,
                                          headroom: headroom, asked: asked444,
                                          active: asked444 && encoder.chroma444Active)
        if regionChroma.isFull { stats.videoRegionsHEVC444 += 1 }
        if startedCodec != negotiatedVideoCodecs.first, !videoAV1FromGlassAct, !linkRoom.hasRoom,
           negotiatedVideoCodecs.first.map(LinkRoomPolicy.governs) == true {
            stats.videoRegionsWithoutAV1 += 1
        }
        regionActive = true
        regionFormedUS = max(nowUS, 1)
        regionTileBox = (c0, r0, c1, r1)
        regionPixelRect = (x, y, w, h)
        regionQuietTicks = 0
        formChurnUS = 0  // (a two-capture run ends with the region it formed)
        regionSettle = RegionSettle()
        regionLastChangeUS = nowUS
        regionUpgradeFailed = false
        regionShownGeneration = nil
        beginRegionStream(encoder, codec: startedCodec, nowUS: nowUS)
        if reused {
            regionStreamReused = true
            ptsGapCapEncoder = nil  // (the same encoder, its stamp-gap cap reset: applied again)
            stats.videoSessionsReused += 1
            // A restarted session codes its next frame from the last stream's unless it is forced:
            // the sync frame is owed until one goes to the encoder (the gate refusing the submit
            // below, the next serviced capture's or `tick`'s is forced), as after a rescale.
            generationSkipSyncOwed = true
        }
        regionPixels?.deallocate()
        regionScratch?.deallocate()
        regionChanged?.deallocate()
        regionPixels = .allocate(byteCount: w * h * 4, alignment: 64)
        regionScratch = .allocate(byteCount: w * h * 4, alignment: 64)
        regionChanged = .allocate(capacity: ((w + 63) / 64) * ((h + 63) / 64))
        regionChanged!.initialize(repeating: 0)
        // Video never touches the viewer's canvas (it is an overlay), so the
        // ACKed belief stays true — late ACKs for pre-formation sends
        // describe the canvas correctly — and dissolve compares against it
        // to repaint only what changed.
        for row in r0...r1 {
            for col in c0...c1 { inRegion[row * grid.cols + col] = true }
        }
        stats.videoRegionsFormed += 1
        onVideoCodecChanged?(startedCodec)
        traceDrag("region form tick=\(videoTickCounter) box=(\(c0),\(r0))-(\(c1),\(r1)) bytesOut=\(stats.bytesOut)")
        extractRegion(frame: frame, bytesPerRow: bytesPerRow, into: regionPixels!)
        refreshQuietSinceUS = 0
        // Mid-session (the canvas already holds exact tiles): the first
        // frame claims only what isn't exact (`computeFormationClaims`).
        // At cold start nothing is, so it claims everything as before.
        if handoffActive && firstBatchSent && selectiveInitialClaims {
            computeFormationClaims(frame: frame, bytesPerRow: bytesPerRow)
            regionSelectiveClaims = true
        }
        submitRegionFrame(forceSync: true)
    }

    /// What the link reads now, for a 4:4:4 region (`HEVC444Headroom`).
    func hevc444Headroom(nowUS: UInt64) -> HEVC444Headroom {
        HEVC444Headroom(deliveredBytesPerSecond: linkEstimate.deliveredBytesPerSecond(nowUS: nowUS),
                        capacityBytesPerSecond: linkEstimate.capacityBytesPerSecond(nowUS: nowUS),
                        standingQueueUS: pathStandingQueueUS(nowUS: nowUS))
    }

    /// The chroma a region formed with (Wave 7.5): `.off` without the toggle or for a codec other
    /// than HEVC; 4:4:4 only when it was asked for (`headroom` proven) and the encoder took it.
    static func hevc444Choice(toggle: Bool, negotiated: Bool, hevc: Bool, headroom: HEVC444Headroom?,
                              asked: Bool, active: Bool) -> HEVC444Choice {
        guard toggle, hevc else { return .off }
        guard negotiated, let headroom else { return .notNegotiated }
        guard headroom.proven else { return .noHeadroom(headroom) }
        guard asked, active else { return .encoderRefused }
        return .full
    }

    /// The region's tiles its first frame must claim (`formationClaims`,
    /// ascending): every tile not provably exact on the viewer's canvas —
    /// never ACKed (`ackedHash` 0), its current content (hashed from `frame`)
    /// not the ACKed one, a send still in flight (`inflightSeq` ≠ 0: an
    /// A→B→A revert — B may land after A was ACKed, so the canvas can't be
    /// trusted to show A), or a claim already pending. And, whatever their
    /// hash, the tiles the viewer may still show video on (`overlayUnrevealed`:
    /// an earlier region's dissolve left them unrevealed, their repaint not
    /// confirmed yet) and the tiles a SCROLL not yet acknowledged wrote
    /// (`recentScrolls`: their ACKed hash is the host's mirror of the op, and
    /// a SCROLL_ACK that skipped tiles or fails its digest makes them
    /// unknown, which the region would then hold off the tile path). Every
    /// other tile shows its exact canvas copy and stays off the overlay:
    /// text and code on a still part of the screen never soften, not for one
    /// frame, when motion elsewhere forms the full-screen region. A tile that
    /// changes later is claimed by the frame that carries the change (the
    /// region diff), as before.
    func computeFormationClaims(frame: UnsafeRawBufferPointer, bytesPerRow: Int) {
        formationClaims.removeAll(keepingCapacity: true)
        formationHashTiles.removeAll(keepingCapacity: true)
        let (c0, r0, c1, r1) = regionTileBox
        let ts = TileGrid.tileSize
        for scroll in recentScrolls {
            let tr0 = max(r0, scroll.rectY / ts), tr1 = min(r1, (scroll.rectY + scroll.rectH - 1) / ts)
            let tc0 = max(c0, scroll.rectX / ts), tc1 = min(c1, (scroll.rectX + scroll.rectW - 1) / ts)
            guard tr0 <= tr1, tc0 <= tc1 else { continue }
            for tr in tr0...tr1 {
                for tc in tc0...tc1 { claimMarks[tr * grid.cols + tc] = true }
            }
        }
        var forced = 0
        for row in r0...r1 {
            for col in c0...c1 {
                let idx = row * grid.cols + col
                if overlayUnrevealed[idx] { claimMarks[idx] = true }
                let t = ledger[idx]
                if t.ackedHash != 0 && t.inflightSeq == 0 && !claimPending[idx] {
                    if claimMarks[idx] {
                        forced += 1
                    } else {
                        formationHashTiles.append(Int32(idx))
                    }
                }
            }
        }
        let n = formationHashTiles.count
        if n > 0 {
            formationHashTiles.withUnsafeBufferPointer { tiles in
                formationHashes.withUnsafeMutableBufferPointer { all in
                    let results = UnsafeMutableBufferPointer(rebasing: all[0..<n])
                    let job = HashJob(frame: frame, bytesPerRow: bytesPerRow, grid: grid,
                                      candidates: tiles, results: results, chunkSize: Self.hashChunkSize)
                    let chunks = (n + Self.hashChunkSize - 1) / Self.hashChunkSize
                    if n >= Self.parallelHashThreshold {
                        DispatchQueue.concurrentPerform(iterations: chunks) { job.run($0) }
                    } else {
                        for c in 0..<chunks { job.run(c) }
                    }
                }
            }
            for i in 0..<n { formationHashByTile[Int(formationHashTiles[i])] = formationHashes[i] }
        }
        var exact = 0
        for row in r0...r1 {
            for col in c0...c1 {
                let idx = row * grid.cols + col
                let t = ledger[idx]
                let marked = claimMarks[idx]
                claimMarks[idx] = false
                if !marked && t.ackedHash != 0 && t.inflightSeq == 0 && !claimPending[idx]
                    && formationHashByTile[idx] == t.ackedHash {
                    exact += 1
                } else {
                    formationClaims.append(Int32(idx))
                }
            }
        }
        stats.selectiveFormations += 1
        stats.formationTilesLeftExact += exact
        stats.formationClaimsForced += forced
    }

    /// A new stream for the region (`regionTileBox`, `regionPixelRect`): `encoder`, already
    /// started under `regionGeneration`, with the policy's settings; its first frame, a sync
    /// frame, goes with a VIDEO_START and claims every tile.
    func beginRegionStream(_ encoder: any VideoRegionEncoder, codec: UInt8, nowUS: UInt64) {
        regionEncoder = encoder
        regionStreamReused = false  // (`formRegion` sets it for a parked session it restarted)
        regionChangesKnown = false  // (its first frame has no frame before it)
        regionCodec = codec
        if effectiveQualityLevel > 0 { encoder.setQualityLevel(effectiveQualityLevel) } // carry policy+level across form
        encoder.setBitrateCap(videoRate.bitrateCap)
        if headroomApplied { encoder.setBitrateCeiling(Self.headroomBitrateCeiling) }
        if let qp = regionMaxFrameQP { encoder.setMaxFrameQP(qp) }
        if smoothFloor { encoder.setSmoothMotion(true) }
        encoder.setReducedFrames(reducedFramesNegotiated && codec == VideoCodec.av1)
        regionStartSent = false
        regionSelectiveClaims = false // (`formRegion` turns it on for a mid-session formation)
        regionFrameSeq = 0
        regionFramesPending = 0
        regionPendingSinceUS = 0
        regionSubmitHead = 0
        regionEmptyDeliveries = 0
        syncRequestPending = false // the new generation starts on a sync frame
        generationSkipSyncOwed = false
        resetClaimsInFlight()
        let (c0, r0, c1, r1) = regionTileBox
        for row in r0...r1 {
            for col in c0...c1 {
                let idx = row * grid.cols + col
                regionTileChangedUS[idx] = nowUS // still only after the first frame has shown
                stillHash[idx] = 0
                recordHandoffUS[idx] = 0
                handoffBackoffUS[idx] = 0
                handoffDue[idx] = false
                videoShown[idx] = false
            }
        }
        for t in claimPendingTiles { claimPending[Int(t)] = false }
        claimPendingTiles.removeAll(keepingCapacity: true)
    }

    /// Moves the live region to the codec the link allows first (`allowedVideoCodecs`) when it
    /// ranks ahead of the region's: AV1 once the link has room, or once its encoder is ready (the
    /// factory has none until then). A region keeps its codec until it dissolves otherwise, and a
    /// moving screen (a lock screen's video, a full-screen movie) never does: live (26.11.2,
    /// 2026-11-18) a lock screen ran HEVC for as long as it was shown, at 19 Mbit/s.
    ///
    /// In place, without a STOP: a new generation's VIDEO_START (the Viewer rebuilds the
    /// region's decoder, as every release has) and a sync frame over the overlay, so the screen
    /// keeps showing video and nothing is repainted. Only upward: on a link that lost its room
    /// the region keeps AV1 until it dissolves, since a whole-screen sync frame mid-motion costs
    /// most there (BENCHMARKS "AV1 only while the link has room"). Judged once a second.
    /// What a codec upgrade's first frame claims (`formationClaims`, ascending), read before
    /// `beginRegionStream` forgets the old stream's claims: every tile the viewer may show video
    /// on (`overlayUnrevealed`, which every claim sets: the shown tiles, and any an earlier
    /// region left), every pending claim, the claims of frames still in the old encoder (dropped
    /// with its generation, their changes on no frame the viewer gets), and — the old stream's
    /// own first frame not sent yet — its formation claims. Every other region tile is back on
    /// its exact canvas copy (revealed, or a confirmed record) or never left it, and any change
    /// since would be one of the claims above.
    func collectUpgradeClaims() {
        if regionStartSent || !regionSelectiveClaims { formationClaims.removeAll(keepingCapacity: true) }
        for t in formationClaims { claimMarks[Int(t)] = true }
        for buffer in claimsInFlight {
            for t in buffer where inRegion[Int(t)] { claimMarks[Int(t)] = true }
        }
        for t in claimPendingTiles where inRegion[Int(t)] { claimMarks[Int(t)] = true }
        formationClaims.removeAll(keepingCapacity: true)
        let (c0, r0, c1, r1) = regionTileBox
        for row in r0...r1 {
            for col in c0...c1 {
                let idx = row * grid.cols + col
                if claimMarks[idx] || overlayUnrevealed[idx] { formationClaims.append(Int32(idx)) }
                claimMarks[idx] = false
            }
        }
    }

    func upgradeRegionCodec(nowUS: UInt64) {
        guard upgradesLiveRegions, regionActive, !regionUpgradeFailed, let factory = videoEncoderFactory,
              let best = allowedVideoCodecs.first, best != regionCodec,
              let rank = negotiatedVideoCodecs.firstIndex(of: best),
              rank < negotiatedVideoCodecs.firstIndex(of: regionCodec) ?? Int.max,
              let encoder = factory(best) else { return }
        let generation = regionGeneration &+ 1
        let r = regionPixelRect
        guard encoder.start(width: r.w, height: r.h, onFrame: { [weak self] data, sync, config in
            self?.videoEncoderDelivered(generation: generation, data: data, sync: sync, config: config)
        }) else {
            regionUpgradeFailed = true
            return
        }
        // The old stream's frames still in its encoder come back under the old generation and
        // are dropped (`videoEncoderDelivered`); its frames in flight are older than the START.
        regionEncoder?.stop()
        // Mid-session, the new stream's first frame claims only what the old one still shows or
        // owes (`collectUpgradeClaims`), not the whole region: an upgrade a second after a
        // selective formation would otherwise soften every still tile it left exact. A region
        // whose own first frame never went and claims everything (cold start) still does.
        let selective = handoffActive && firstBatchSent && selectiveInitialClaims
            && (regionStartSent || regionSelectiveClaims)
        if selective { collectUpgradeClaims() }
        if regionStartSent { regionShownGeneration = regionGeneration }  // (else still the one before)
        regionGeneration = generation
        beginRegionStream(encoder, codec: best, nowUS: nowUS)
        regionRequestedScale = 100
        regionRequested444 = false
        if selective {
            regionSelectiveClaims = true
            stats.selectiveCodecUpgrades += 1
        }
        stats.videoCodecUpgrades += 1
        regionChroma = .off  // (an upgrade moves up from HEVC, never to it)
        onVideoCodecChanged?(best)
        traceDrag("region codec upgrade tick=\(videoTickCounter) codec=\(best) bytesOut=\(stats.bytesOut)")
        // The new generation's sync frame: now, or — the gate refusing it — at the next serviced
        // capture, changed or not (cleared once a frame goes to the new encoder).
        generationSkipSyncOwed = true
        submitRegionFrame(forceSync: true)
    }

    func serviceRegion(frame: UnsafeRawBufferPointer, bytesPerRow: Int,
                               dirtyRects: [DirtyRect]?, nowUS: UInt64) {
        var mayTouch = true
        // Damage from skipped ticks (missedDirty) may lie in the region:
        // without it, the region's last frame goes stale and a dissolve's
        // overlay reveal would trust it.
        let missedDamage = tickMissedDamage || missedScanAll || !missedDirtyTiles.isEmpty
        tickMissedDamage = false
        if let rects = dirtyRects, firstBatchSent, !missedDamage {
            let r = regionPixelRect
            mayTouch = rects.contains { rect in
                rect.width > 0 && rect.height > 0
                    && Int(rect.x) < r.x + r.w && Int(rect.x) + Int(rect.width) > r.x
                    && Int(rect.y) < r.y + r.h && Int(rect.y) + Int(rect.height) > r.y
            }
        }
        var changedTiles = 0
        routedRegionTiles = 0
        if mayTouch, let scratch = regionScratch, let current = regionPixels {
            // Extraction doubles as the change probe: comparing against the
            // last region frame keeps quiescence detection independent of
            // dirty rect quality (and of the excluded tiles' hash pipeline),
            // and says per tile what changed (claims, handoff).
            extractRegion(frame: frame, bytesPerRow: bytesPerRow, into: scratch)
            changedTiles = diffRegionTiles(new: scratch, old: current, nowUS: nowUS)
            if changedTiles > 0 {
                regionPixels = scratch
                regionScratch = current
            }
        }
        let changed = changedTiles > 0
        if changed { regionDemandUS = max(nowUS, 1) }
        if changed && videoBurstBound { noteRegionMotion(changedTiles: changedTiles, nowUS: nowUS) }
        // Re-sharpen bookkeeping: how much of the region this update touched
        // (dirty rects; unknown counts as all of it).
        let regionArea = regionPixelRect.w * regionPixelRect.h
        if changed || missedDamage {
            let damage = dirtyRects.map { regionDamagePixels($0) } ?? regionArea
            if damage * Self.refreshSmallUpdateDivisor >= regionArea {
                refreshDamagePixels += damage
                refreshQuietSinceUS = 0
            } else if refreshQuietSinceUS == 0 {
                refreshQuietSinceUS = nowUS
            }
        } else if refreshQuietSinceUS == 0 {
            refreshQuietSinceUS = nowUS
        }
        let refresh = refreshDue(nowUS: nowUS, regionArea: regionArea)
        // The viewer's decoder is waiting for a sync frame: send one now,
        // changed or not (a static region's next frame might be far off). So
        // is a generation skip's new stream, until its first frame went.
        let forced = refresh || syncRequestDue || generationSkipSyncOwed
        if changed {
            // A full-screen region must not live on typing. A frame
            // that touches fewer tiles than would FORM a region (caret
            // blink, keystrokes, a spinner) still ships — the change shows
            // now — but counts as quiet, so the region dissolves and the
            // lossless tile path (a few KB/s for typing vs ~0.5 Mbps of
            // HEVC) takes over. Otherwise a blinking caret alone keeps a
            // full-screen region up for a whole session.
            let lowActivity = changedTiles < Self.pinnedFormMinTiles
            if lowActivity {
                regionQuietTicks += 1
                // It ends a hold. And the region goes now, the change taking
                // the lossless path from this capture, when its tiles are all
                // back on their exact canvas copies (the dissolve costs only
                // the change), or when the quiet limit the hold replaced has
                // run out — not a frame after seconds of none.
                let held = regionSettle.heldFromLimit != 0
                releaseSettleHold()
                if regionExact(besidesChangesAt: nowUS) || held && (regionQuietTicks >= regionQuietLimit
                    || Self.elapsedUS(nowUS, since: regionLastChangeUS)
                        >= Self.videoQuietUSLimit &* UInt64(regionQuietLimit) / UInt64(Self.videoQuietTicksLimit)) {
                    dissolveRegion(nowUS: nowUS)
                    return
                }
            } else {
                regionQuietTicks = 0
                regionLastChangeUS = nowUS
            }
            // The 200 ms motion check (`idleRegionChangeTiles`) counts what this tick's records
            // carried: 32 or more changed tiles the diff confirmed, not a damage rect's coarse box
            // (Wave 11 review, Sol).
            if tickRoutesRegionChange && routedRegionTiles >= Self.pinnedFormMinTiles {
                lastLargeIdleRouteUS = max(nowUS, 1)
            }
            if tickRoutesRegionChange && routedRegionTiles == changedTiles && !forced {
                // (Wave 10B, `idleRegionLossless`: every change went as this tick's records, which
                // the next frame's change map carries to the encoder; no frame now)
                stats.idleRegionFramesSaved += 1
            } else if submitRegionFrame(forceSync: forced) && refresh { stats.videoRefreshes += 1 }
        } else {
            regionQuietTicks += 1
            if forced && submitRegionFrame(forceSync: true) && refresh {
                stats.videoRefreshes += 1
                traceDrag("region resharpen tick=\(videoTickCounter) now=\(nowUS) stillMs=\(Self.elapsedUS(nowUS, since: regionLastChangeUS) / 1000)")
            }
        }
        settleStillRegion(nowUS: nowUS, hashBudget: Self.handoffHashesPerTick)
    }

    /// Region tiles that have been still for `handoffStillUS` and still show
    /// video go back to their exact canvas copy: REVEAL (on the ordered
    /// video stream, after every frame that claimed them) when the canvas
    /// already holds this content, else a lossless record through the tile
    /// path (`handoffDue`), which wins at the viewer by being newer than
    /// the claim. `fast`: the fast focus settle is engaged (`engageFastSettle`):
    /// a tile still for `fastSettleStillUS` is revealed as it would be at
    /// `handoffStillUS`, and its records go in waves nearest the focus first
    /// (`scheduleFastWave`).
    func handOffStillTiles(nowUS: UInt64, hashBudget budget: Int, settleRecords: Bool,
                           fast: Bool = false) -> HandoffPass {
        var pass = HandoffPass()
        guard handoffActive, regionStartSent, let pixels = regionPixels else { return pass }
        let stillNeededUS = fast ? Self.fastSettleStillUS : handoffStillUS
        // A fast pass counts its record candidates once the last wave has
        // gone, and marks them (`fastSettleMarks`) when the path still has
        // room for the next one.
        let fastWaveDue = fast && fastWaveSent(nowUS: nowUS)
        let fastGateOpen = fastWaveDue && fastSettleGateOpen(nowUS: nowUS)
        var fastCandidates = 0
        let r = regionPixelRect
        let (c0, r0, c1, r1) = regionTileBox
        var reveal: [UInt8] = []
        var revealed = 0
        // Hashing is the cost here (16 KB a tile): only tiles that could be
        // revealed are hashed, and at most `budget` a pass —
        // after a drag thousands go still at once, and one tick hashing them
        // all is a visible encode spike. The rest wait a tick or two.
        var hashBudget = budget
        var progressed = false
        // Records while something keeps the region alive (a real change
        // within the last second): a region whose motion stopped used to be
        // about to dissolve, and its dissolve repaints the same tiles for
        // about half the bytes (photos' final settle: 9 MB vs 20 MB, the
        // records still in flight then sent again). A costly still period
        // (`settleStillRegion`) is the exception: the dissolve's repaint
        // would take seconds (or the region is held, `settleHold`), and
        // records in flight at a dissolve now land instead of going again —
        // so its records go from `handoffStillUS` on, as owed tile work the
        // governor paces.
        let gatedRecords = refreshQuietSinceUS != 0 && nowUS &- refreshQuietSinceUS >= Self.handoffRecordQuietUS
            && nowUS &- regionLastChangeUS < Self.handoffRecordActiveUS
        // None scheduled while the path holds a standing queue — read now, by
        // filters a power-save wake doesn't fool (the tile governor's
        // per-datagram minimum, else video's): a reading frozen at the last
        // capture's held them back for the whole hold, and nothing else woke
        // the drain. Nothing of ours queued or in flight: nothing to wait for.
        var settleGateOpen = false
        if settleRecords {
            let ownIdle = openBatchCount == 0 && transport.queuedDatagramBytes == 0 && transport.videoBacklogBytes == 0
            let queueUS = ownIdle ? nil
                : governor.standingQueue(nowUS: nowUS)?.queueUS ?? videoRate.standingQueueUS(nowUS: nowUS)
            regionSettle.gateQueueUS = queueUS
            settleGateOpen = (queueUS ?? 0) < Self.settleQueueMaxUS
        }
        // A settle record's per-tile backoff (`claimTile`) waits no longer than
        // the quiet limit the hold replaced: a dissolve then would have
        // repainted the tile anyway.
        let settleBackoffCapUS = quietWallUS(limit: regionSettle.heldFromLimit != 0
                                             ? regionSettle.heldFromLimit : regionQuietLimit)
        for row in r0...r1 {
            for col in c0...c1 {
                let idx = row * grid.cols + col
                // A tile whose newest change no delivered frame carries yet
                // (its claim pending: the frames behind the send gate when
                // the motion stopped) shows its canvas copy, older than the
                // screen, and nothing else would send it before the dissolve.
                let shows = videoShown[idx]
                guard shows || claimPending[idx] else { continue }
                let t = ledger[idx]
                guard nowUS &- regionTileChangedUS[idx] >= stillNeededUS,
                      t.inflightSeq == 0 else { // (in flight: its confirmation decides)
                    pass.shown += 1
                    continue
                }
                if t.ackedHash != 0 && stillHash[idx] == 0 {
                    guard hashBudget > 0 else {
                        pass.shown += 1
                        pass.unhashed += 1
                        continue
                    }
                    hashBudget -= 1
                    pass.worked = true
                    let (x, y, tw, th) = grid.rect(of: idx)
                    stillHash[idx] = XXH64.hashRows(frame: UnsafeRawBufferPointer(pixels), bytesPerRow: r.w * 4,
                                                    x: x - r.x, y: y - r.y, tw: tw, th: th)
                }
                if t.ackedHash != 0 && t.ackedHash == stillHash[idx] && scrollUnconfirmed[idx] != 0 {
                    // Its ACKed hash is a SCROLL's prediction the viewer hasn't
                    // applied (the SCROLL is late on the control stream): a REVEAL
                    // now would show the pre-scroll canvas. It stays on video; the
                    // SCROLL_ACK clears it, and the next pass reveals it.
                    pass.shown += 1
                    stats.scrollUnconfirmedHandoffWaits += 1
                    continue
                }
                if t.ackedHash != 0 && t.ackedHash == stillHash[idx] {
                    // Free: the canvas already holds it — no backoff.
                    guard shows else { continue } // (and shows it)
                    if reveal.isEmpty { reveal = [UInt8](repeating: 0, count: (grid.count + 7) / 8) }
                    reveal[idx >> 3] |= 1 << UInt8(idx & 7)
                    videoShown[idx] = false
                    overlayUnrevealed[idx] = false
                    handoffDue[idx] = false
                    revealed += 1
                    pass.worked = true
                    progressed = true
                    continue
                }
                pass.shown += 1
                guard !handoffDue[idx] else { continue }
                let stillForUS = nowUS &- regionTileChangedUS[idx]
                if gatedRecords && stillForUS >= max(handoffStillUS, handoffBackoffUS[idx])
                    || settleRecords && stillForUS >= max(handoffStillUS, min(handoffBackoffUS[idx], settleBackoffCapUS)) {
                    guard gatedRecords || settleGateOpen else {
                        regionSettle.blocked += 1
                        continue
                    }
                    handoffDue[idx] = true
                    ledger.scheduleRepaint(idx)
                    pass.worked = true
                    progressed = true
                } else if fastWaveDue && stillForUS >= max(Self.fastSettleStillUS, handoffBackoffUS[idx]) {
                    // (its backoff whole: a tile video soon re-claims waits it out)
                    if fastGateOpen { fastSettleMarks[idx] = true }
                    fastCandidates += 1
                }
            }
        }
        if revealed > 0, sendVideoMessage(.reveal(region: 0, generation: regionGeneration, tiles: reveal)) {
            stats.overlayHandoffReveals += revealed
            if videoGenerationSkip { noteRevealOffsets(reveal) }
        }
        // A wave only once every still tile is hashed: one still unknown may
        // be nearer the focus than any of the wave's.
        if fastCandidates > 0 {
            if !fastGateOpen {
                stats.fastFocusWavesBlocked += 1
            } else if scheduleFastWave(candidates: fastCandidates, schedule: pass.unhashed == 0, nowUS: nowUS) > 0 {
                pass.worked = true
                progressed = true
            }
        }
        if progressed { regionSettle.progressUS = nowUS }
        return pass
    }

    /// A lossless copy of `idx` sent in batch `seq` was confirmed: if it is
    /// at least as new as the frame that last claimed the tile, the viewer
    /// now shows that exact copy (LWW: records win ties with video).
    func noteExactCopyConfirmed(_ idx: Int, seq: UInt32) {
        guard idx < videoShown.count else { return }
        // (A hold converging: any of its handoff records confirmed.)
        if handoffDue[idx] && regionSettle.heldFromLimit != 0 {
            regionSettle.progressUS = max(regionSettle.progressUS, lastControlNowUS)
        }
        let asNewAsTheClaim = !Serial.newer(videoClaimSeq[idx], than: seq)
        if videoShown[idx] && asNewAsTheClaim {
            videoShown[idx] = false
            recordHandoffUS[idx] = max(lastEncodeNowUS, 1)
            stats.overlayHandoffRecords += 1
        }
        if asNewAsTheClaim { overlayUnrevealed[idx] = false } // (LWW: the copy beats any overlay there)
        // (and any older SCROLL's write there: its prediction no longer matters)
        if scrollUnconfirmed[idx] != 0 && !Serial.newer(scrollUnconfirmed[idx], than: seq) { scrollUnconfirmed[idx] = 0 }
        handoffDue[idx] = false // still owed? the next handoff pass re-decides
    }

    // MARK: - Fast focus settle (Wave 7.3, A/B)

    /// The fast focus settle's still threshold: the region's (its last change
    /// of ≥ 32 tiles) and each tile's.
    static let fastSettleStillUS: UInt64 = 250_000
    /// It engages, and schedules each wave, only while the path's standing
    /// queue is at most this (`fastSettleQueueUS`).
    static let fastSettleQueueMaxUS: UInt64 = 25_000
    /// A wave not all sent by then (a tile the drain dropped: its content
    /// moved under the last region frame) doesn't hold the next one back.
    static let fastSettleWaveMaxUS: UInt64 = 200_000

    /// Engages the fast focus settle for the live region's still period, once
    /// it has been still for `fastSettleStillUS`, if the path has proven clean
    /// headroom: a standing-queue reading of at most `fastSettleQueueMaxUS`
    /// (and none over it), nothing of the session's waiting to send (video
    /// backlog, the datagram pacer), no pressure (nothing held back, §4.9
    /// `noteLimited`, for `fastSettleStillUS`), and a settle that
    /// isn't costly — neither as judged (`judgeSettle`, from `handoffStillUS`)
    /// nor by the same measure now, every tile still on video or owed counted
    /// as pending. Latched for the still period (each wave re-checks the
    /// queue, `fastSettleGateOpen`); a costly judgement ends it. True while
    /// engaged.
    func engageFastSettle(nowUS: UInt64) -> Bool {
        guard fastFocusSettle, regionActive, regionStartSent, handoffActive else { return false }
        if regionSettle.judgedStillSinceUS == regionLastChangeUS && regionSettle.costly { return false }
        if regionSettle.fastStillSinceUS == regionLastChangeUS { return true }
        guard Self.elapsedUS(nowUS, since: regionLastChangeUS) >= Self.fastSettleStillUS,
              transport.videoBacklogBytes == 0, transport.queuedDatagramBytes == 0,
              lastLimitedUS == 0 || Self.elapsedUS(nowUS, since: lastLimitedUS) >= Self.fastSettleStillUS,
              let queueUS = fastSettleQueueUS(nowUS: nowUS), queueUS <= Self.fastSettleQueueMaxUS else { return false }
        var pending = 0
        let (c0, r0, c1, r1) = regionTileBox
        for row in r0...r1 {
            for col in c0...c1 {
                let idx = row * grid.cols + col
                if videoShown[idx] || claimPending[idx] { pending += 1 }
            }
        }
        applyPace(nowUS: nowUS) // (the governor's rate as the transport paces it now: `judgeSettle`)
        let (tileBytes, keyframeBytes, rate, videoRateBps) = settleCostInputs()
        let cost = Self.settleCost(pendingTiles: pending, tileBytes: tileBytes, keyframeBytes: keyframeBytes,
                                   tileRate: rate, videoRate: videoRateBps,
                                   tilesMeasured: stats.tilesSent >= Self.settleTileSampleMin)
        guard !cost.costly else { return false }
        regionSettle.fastStillSinceUS = regionLastChangeUS
        regionSettle.fastWaveUS = 0
        fastSettleWave.removeAll(keepingCapacity: true)
        stats.fastFocusSettles += 1
        traceDrag("region fast settle tick=\(videoTickCounter) now=\(nowUS) stillSince=\(regionLastChangeUS) "
                  + "pending=\(pending) queueMs=\(queueUS / 1000) settleMs=\(cost.settleUS / 1000) "
                  + "pointer=\(focusPointerTile)")
        return true
    }

    /// The path's standing queue as the fast settle reads it: the largest of
    /// the tile governor's reading, video's standing one and the network queue
    /// now (`videoNetworkQueueUS`); nil while none of them has one.
    func fastSettleQueueUS(nowUS: UInt64) -> UInt64? {
        let governorUS = governor.standingQueue(nowUS: nowUS)?.queueUS
        let videoUS = videoRate.standingQueueUS(nowUS: nowUS)
        let networkUS = videoNetworkQueueUS
        guard governorUS != nil || videoUS != nil || networkUS != nil else { return nil }
        return max(governorUS ?? 0, videoUS ?? 0, networkUS ?? 0)
    }

    /// The next wave may go: no video waiting to send, and no reading of a
    /// standing queue over `fastSettleQueueMaxUS` (the waves already sent go
    /// on at the governor's pace).
    func fastSettleGateOpen(nowUS: UInt64) -> Bool {
        transport.videoBacklogBytes == 0 && (fastSettleQueueUS(nowUS: nowUS) ?? 0) <= Self.fastSettleQueueMaxUS
    }

    /// Every tile of the last wave has left (in flight, confirmed, or no
    /// longer owed), or it has had `fastSettleWaveMaxUS`.
    func fastWaveSent(nowUS: UInt64) -> Bool {
        guard Self.elapsedUS(nowUS, since: regionSettle.fastWaveUS) < Self.fastSettleWaveMaxUS else { return true }
        for i in 0..<fastSettleWave.count {
            let idx = Int(fastSettleWave[i])
            if handoffDue[idx] && ledger[idx].inflightSeq == 0 { return false }
        }
        return true
    }

    /// Tiles a wave holds: the owed work the governor admits in one tick
    /// (`owedBurstUS` of its rate, at its per-tile estimate), so a wave goes
    /// out whole and the next one waits behind it.
    var fastSettleWaveTiles: Int {
        let estimate = governor.admissionEstimate
        return max(1, max(estimate, governor.rate(rateLimit) * Self.owedBurstUS / 1_000_000) / estimate)
    }

    /// Where the user is looking: the tile under the viewer's pointer, else
    /// the middle of the region's latest change (its tiles changed at or
    /// after `regionLastChangeUS`). With the thin-link settle budget on, a
    /// pointer parked for `focusPointerParkedUS` gives way to the latest
    /// change (`thinLinkFocus`): typing beside it, the text.
    func fastSettleFocus(nowUS: UInt64) -> Int {
        if thinLinkSettleBudget {
            if let tile = thinLinkFocus(nowUS: nowUS) { return tile }
        } else if focusPointerTile >= 0 && focusPointerTile < grid.count {
            return focusPointerTile
        }
        let (c0, r0, c1, r1) = regionTileBox
        var cols = 0, rows = 0, n = 0
        for row in r0...r1 {
            for col in c0...c1 where regionTileChangedUS[row * grid.cols + col] >= regionLastChangeUS {
                cols += col
                rows += row
                n += 1
            }
        }
        guard n > 0 else { return (r0 + r1) / 2 * grid.cols + (c0 + c1) / 2 }
        return (rows + n / 2) / n * grid.cols + (cols + n / 2) / n
    }

    /// The region's tiles by squared distance (in tiles) from `focus`, raster
    /// order within a distance: a counting sort into `fastSettleOrder`.
    func buildFastSettleOrder(focus: Int) {
        let (c0, r0, c1, r1) = regionTileBox
        let fc = focus % grid.cols, fr = focus / grid.cols
        for k in 0..<fastSettleKeyCounts.count { fastSettleKeyCounts[k] = 0 }
        for row in r0...r1 {
            for col in c0...c1 { fastSettleKeyCounts[(col - fc) * (col - fc) + (row - fr) * (row - fr)] += 1 }
        }
        var start: Int32 = 0
        for k in 0..<fastSettleKeyCounts.count {
            let n = fastSettleKeyCounts[k]
            fastSettleKeyCounts[k] = start
            start += n
        }
        for row in r0...r1 {
            for col in c0...c1 {
                let k = (col - fc) * (col - fc) + (row - fr) * (row - fr)
                fastSettleOrder[Int(fastSettleKeyCounts[k])] = Int32(row * grid.cols + col)
                fastSettleKeyCounts[k] += 1
            }
        }
        regionSettle.fastFocus = focus
        regionSettle.fastOrderCount = Int(start)
    }

    /// The next wave: of this pass's `candidates` marked record candidates,
    /// the `fastSettleWaveTiles` nearest the focus are owed their records
    /// (`handoffDue`, scheduled as tile work the governor paces). Clears every
    /// mark; schedules nothing unless `schedule`. Returns the wave's size.
    @discardableResult
    func scheduleFastWave(candidates: Int, schedule: Bool, nowUS: UInt64) -> Int {
        let focus = fastSettleFocus(nowUS: nowUS)
        if focus != regionSettle.fastFocus { buildFastSettleOrder(focus: focus) }
        let limit = schedule ? fastSettleWaveTiles : 0
        var marked = candidates, scheduled = 0
        if schedule { fastSettleWave.removeAll(keepingCapacity: true) }
        var i = 0
        while marked > 0 && i < regionSettle.fastOrderCount {
            let idx = Int(fastSettleOrder[i])
            i += 1
            guard fastSettleMarks[idx] else { continue }
            fastSettleMarks[idx] = false
            marked -= 1
            guard scheduled < limit else { continue }
            handoffDue[idx] = true
            ledger.scheduleRepaint(idx)
            fastSettleWave.append(Int32(idx))
            scheduled += 1
        }
        if scheduled > 0 {
            regionSettle.fastWaveUS = max(nowUS, 1)
            stats.fastFocusRecords += scheduled
        }
        return scheduled
    }

    /// INPUT that carries the pointer (a move, a click, a scroll: canvas
    /// pixels) at `nowUS` moves the fast settle's focus to the tile under it.
    func noteFocusPointer(kind: UInt8, x: Int, y: Int, nowUS: UInt64) {
        switch kind {
        case 1, 2, 3, 4, 7, 8: // (8: a trackpad scroll with its phases, Wave 8.1)
            let col = min(x / TileGrid.tileSize, grid.cols - 1)
            let row = min(y / TileGrid.tileSize, grid.rows - 1)
            focusPointerTile = max(0, row) * grid.cols + max(0, col)
            focusPointerUS = max(nowUS, 1)
        default:
            break
        }
    }

    /// A re-sharpening keyframe is owed: the region has been quiet for a
    /// while after large changes (or the budget has grown well past the one
    /// the last keyframe was coded under), and the last keyframe wasn't
    /// recent.
    func refreshDue(nowUS: UInt64, regionArea: Int) -> Bool {
        guard regionStartSent else { return false }
        let damaged = refreshDamagePixels * Self.refreshDamageDivisor >= max(1, regionArea)
        let cap = videoRate.bitrateCap ?? Int.max
        let budgetGrew = capAtLastSync > 0 && cap / Self.refreshCapGrowth >= capAtLastSync
        guard damaged || budgetGrew else { return false }
        // A held costly still period's: its records take seconds, and the
        // region isn't counting down meanwhile (`settleResharpenDue`).
        if settleResharpenDue(nowUS: nowUS) { return true }
        return refreshQuietSinceUS != 0
            && nowUS &- refreshQuietSinceUS >= Self.refreshQuietUS
            && nowUS &- lastRegionSyncUS >= Self.refreshMinIntervalUS
            // Only while something still keeps the region alive (the
            // handoff's own test). Once nothing has, the region is
            // counting down to its dissolve, whose lossless repaint makes
            // it exact anyway: a keyframe then is a full-screen burst
            // for a second or two of sharper video.
            && nowUS &- regionLastChangeUS < Self.handoffRecordActiveUS
    }

    /// SYNC_REQUEST (§3.5), viewer → host: the viewer's decoder for
    /// (region, generation) can't decode and waits for a sync frame. Only the
    /// live region's current generation counts — a stale request (the
    /// region dissolved or re-formed, and a new generation starts on a sync
    /// frame anyway) or one before START is ignored. It is only noted here:
    /// the next serviced tick answers it, no closer than
    /// `syncRequestMinIntervalUS` to the previous answer.
    func noteSyncRequest(region: UInt8, generation: UInt32) {
        guard state == .running, regionActive, regionStartSent,
              region == 0, generation == regionGeneration else {
            stats.videoSyncRequestsIgnored += 1
            return
        }
        stats.videoSyncRequests += 1
        syncRequestPending = true
    }

    /// A SYNC_REQUEST is owed and the rate limit allows answering it now.
    var syncRequestDue: Bool {
        syncRequestPending
            && (lastRequestedSyncUS == 0
                || lastEncodeNowUS &- lastRequestedSyncUS >= Self.syncRequestMinIntervalUS)
    }

    /// Answering a SYNC_REQUEST: the viewer dropped every frame since its
    /// decoder broke, claims included, so a tile the host believes shows
    /// video may show stale overlay pixels — or its old canvas copy —
    /// there. The sync frame claims all of those again (tiles already back
    /// on their exact canvas copy stay there).
    func reclaimShownTiles() {
        let (c0, r0, c1, r1) = regionTileBox
        for row in r0...r1 {
            for col in c0...c1 {
                let idx = row * grid.cols + col
                guard videoShown[idx], !claimPending[idx] else { continue }
                claimPending[idx] = true
                claimPendingTiles.append(Int32(idx))
            }
        }
    }

    /// Pixels of `rects` inside the region (overlaps may count twice).
    func regionDamagePixels(_ rects: [DirtyRect]) -> Int {
        let r = regionPixelRect
        var total = 0
        for rect in rects {
            let x0 = max(Int(rect.x), r.x), x1 = min(Int(rect.x) + Int(rect.width), r.x + r.w)
            let y0 = max(Int(rect.y), r.y), y1 = min(Int(rect.y) + Int(rect.height), r.y + r.h)
            if x1 > x0 && y1 > y0 { total += (x1 - x0) * (y1 - y0) }
        }
        return total
    }

    /// Counts the region tiles whose pixels differ between region frames
    /// `new` and `old` (tight, region-sized); with handoff on, each one is
    /// stamped changed now and queued to be claimed by the next frame.
    /// Whole rows are compared first and only a differing row is split into
    /// tile segments — about one whole-frame compare while a small area
    /// animates, instead of a call per tile row.
    func diffRegionTiles(new: UnsafeMutableRawBufferPointer, old: UnsafeMutableRawBufferPointer,
                         nowUS: UInt64) -> Int {
        let r = regionPixelRect
        let (c0, r0, c1, r1) = regionTileBox
        let stride = r.w * 4
        let ts = TileGrid.tileSize
        var count = 0
        for row in r0...r1 {
            let bandTop = max(row * ts, r.y), bandBottom = min((row + 1) * ts, r.y + r.h)
            var marked = 0
            let cols = c1 - c0 + 1
            for i in 0..<cols { diffBandScratch[i] = false }
            for y in bandTop..<bandBottom where marked < cols {
                let rowOff = (y - r.y) * stride
                guard memcmp(new.baseAddress! + rowOff, old.baseAddress! + rowOff, stride) != 0 else { continue }
                for i in 0..<cols where !diffBandScratch[i] {
                    let x0 = max((c0 + i) * ts, r.x), x1 = min((c0 + i + 1) * ts, r.x + r.w)
                    let off = rowOff + (x0 - r.x) * 4
                    if memcmp(new.baseAddress! + off, old.baseAddress! + off, (x1 - x0) * 4) != 0 {
                        diffBandScratch[i] = true
                        marked += 1
                    }
                }
            }
            guard marked > 0 else { continue }
            count += marked
            // the encoder's map of what changed since its last frame: the 64×64s of the region's
            // frame these tiles overlap
            if let map = regionChanged {
                let sbCols = (r.w + 63) / 64
                let sy0 = (bandTop - r.y) / 64, sy1 = (bandBottom - 1 - r.y) / 64
                for i in 0..<cols where diffBandScratch[i] {
                    let x0 = max((c0 + i) * ts, r.x) - r.x, x1 = min((c0 + i + 1) * ts, r.x + r.w) - r.x
                    for sy in sy0...sy1 {
                        for sx in x0 / 64...(x1 - 1) / 64 { map[sy * sbCols + sx] = 1 }
                    }
                }
            }
            guard handoffActive else { continue }
            for i in 0..<cols where diffBandScratch[i] {
                let idx = row * grid.cols + c0 + i
                regionTileChangedUS[idx] = nowUS
                stillHash[idx] = 0
                handoffDue[idx] = false
                // A small change to an idle region (Wave 10B, `idleRegionLossless`) this tick's batch
                // carries as a record: no claim, so no frame shows video over it (the record's seq
                // beats any older claim there, `noteExactCopyConfirmed`).
                if tickRoutesRegionChange && routedRegionSeq != 0 && ledger[idx].inflightSeq == routedRegionSeq {
                    routedRecordSeq[idx] = routedRegionSeq
                    routedRegionTiles += 1
                    stats.idleRegionLosslessTiles += 1
                    stats.idleRegionLosslessBytes += Int(routedRecordBytes[idx])
                    continue
                }
                if !claimPending[idx] {
                    claimPending[idx] = true
                    claimPendingTiles.append(Int32(idx))
                }
            }
        }
        return count
    }

    /// The frame just handed to the encoder carries the pending claims.
    func takePendingClaims() {
        var buffer = claimBufferPool.popLast() ?? ContiguousArray<Int32>()
        buffer.removeAll(keepingCapacity: true)
        for t in claimPendingTiles {
            claimPending[Int(t)] = false
            buffer.append(t)
        }
        claimPendingTiles.removeAll(keepingCapacity: true)
        claimsInFlight.append(buffer)
    }

    /// Claims of a frame that never made it (dropped encode): they ride the
    /// next one.
    func returnClaims(_ buffer: ContiguousArray<Int32>) {
        for t in buffer where !claimPending[Int(t)] {
            claimPending[Int(t)] = true
            claimPendingTiles.append(t)
        }
        recycleClaims(buffer)
    }

    func recycleClaims(_ buffer: ContiguousArray<Int32>) {
        if claimBufferPool.count < 8 { claimBufferPool.append(buffer) }
    }

    /// A new generation (formation): its first frame claims
    /// everything, so queued claims are moot — and frames of the old
    /// generation still in the encoder are dropped by the generation guard
    /// before they would consume an entry.
    func resetClaimsInFlight() {
        while let buffer = claimsInFlight.popLast() { recycleClaims(buffer) }
    }

    /// `claimed` (grid tile indices) as region-relative runs.
    func claimRuns(_ claimed: ContiguousArray<Int32>) -> [VideoClaims.TileRun] {
        let (c0, r0, c1, _) = regionTileBox
        let cols = c1 - c0 + 1
        var rel = claimed.map { t -> UInt32 in
            let idx = Int(t)
            return UInt32((idx / grid.cols - r0) * cols + (idx % grid.cols - c0))
        }
        rel.sort()
        var runs: [VideoClaims.TileRun] = []
        for v in rel {
            if let last = runs.last, last.start + last.count == v {
                runs[runs.count - 1].count += 1
            } else if runs.last.map({ $0.start + $0.count > v }) != true {
                runs.append(.init(start: v, count: 1))
            }
        }
        return runs
    }

    /// Newest-wins pacing (the video-path INV-4): a frame is submitted only
    /// when the encoder pipeline and the transport backlog have room; a
    /// skipped frame is simply superseded by the next changed capture.
    /// Transport-backlog skips with the encoder keeping up are bandwidth
    /// pressure for the quality ladder; pipeline-full skips are CPU, which a
    /// cheaper bitrate would not help. True when the frame went to the
    /// encoder.
    @discardableResult
    func submitRegionFrame(forceSync: Bool) -> Bool {
        guard let encoder = regionEncoder, let pixels = regionPixels else { return false }
        submittingRegionFrame = true
        defer { submittingRegionFrame = false }
        // Time, not bytes: the allowance is ~60 ms at the measured drain
        // rate (VideoRateController). A byte limit (512 KB) would be 1.6 s of
        // lag at the 2.5 Mbps a remote Wi-Fi link carries.
        let backlog = transport.videoBacklogBytes
        let signals = videoQueueSignals(nowUS: lastEncodeNowUS)
        let forwardQueue = signals.forward ? signals.network : nil
        videoRate.headroomUnlockEnabled = lanHeadroomUnlock
        if videoRate.observe(nowUS: lastEncodeNowUS, backlogBytes: backlog,
                             networkQueueUS: signals.network, freshQueueUS: signals.fresh,
                             linkCapacity: linkCapacityBytesPerSecond, forwardQueue: signals.forward) {
            regionEncoder?.setBitrateCap(videoRate.bitrateCap)
        }
        applyVideoHeadroom()
        evaluateMotionBudget(nowUS: lastEncodeNowUS)
        // (A rescale swapped encoders inline, from inside this submit: its sync frame is owed to
        // the next serviced capture, `generationSkipSyncOwed`.)
        guard regionEncoder === encoder else { return false }
        let encoderFull = regionFramesPending >= min(max(1, encoder.maxPendingFrames), Self.videoPendingFramesCap)
        guard videoRate.allowsFrame(backlogBytes: backlog) else {
            stats.videoBacklogSkips += 1
            regionFrameRefused = true
            motionLadder.noteNetworkSkip()
            noteLimited(nowUS: lastEncodeNowUS)
            // Bandwidth pressure: backlog is full, the path is queued, or the
            // link cap is below the quality ladder's lowest tier. On a clean,
            // unqueued fast link (backlog under limit, netq low, cap >= 12 Mbps),
            // transient token-bucket payback must not slam qualityLevel to 3
            // (11.9 Mbps ceiling for seconds while the link carries 34 Mbps).
            let transportBacked = backlog >= videoRate.queueLimitBytes
            let netQueued = forwardQueue.map { $0 > Self.forwardQualityQueueUS }
                ?? videoNetworkQueueUS.map { $0 > Self.videoQualityQueueUS } ?? (srttUS > Self.videoQualitySrttUS)
            let capBelowLadder = videoRate.bitrateCap.map { $0 < 12_000_000 } ?? false
            if transportBacked || netQueued { noteVideoHeadroomPressure() }
            notePressure(bandwidth: transportBacked || netQueued || capBelowLadder, cpu: encoderFull)
            evaluateQualityPressure()
            return false
        }
        // Queueing, not distance: a 250 ms path with an empty queue is not
        // pressure. Transports without an RTT view fall back to PING SRTT.
        let queued = forwardQueue.map { $0 > Self.forwardQualityQueueUS }
            ?? videoNetworkQueueUS.map { $0 > Self.videoQualityQueueUS } ?? (srttUS > Self.videoQualitySrttUS)
        if queued { noteVideoHeadroomPressure() }
        notePressure(bandwidth: queued, cpu: encoderFull)
        evaluateQualityPressure()
        guard !encoderFull else {
            stats.videoEncoderFullSkips += 1
            motionLadder.noteEncoderSkip()
            regionFrameRefused = true
            return false
        }
        let slot = (regionSubmitHead + regionFramesPending) % Self.videoPendingFramesCap
        lastRegionSubmitUS = max(lastEncodeNowUS, 1)
        let stampUS = encoderStampUS(forceSync: forceSync)
        regionSubmitUS[slot] = clock?() ?? 0
        regionCaptureUS[slot] = currentCaptureUS
        if regionFramesPending == 0 { regionPendingSinceUS = max(lastEncodeNowUS, 1) }
        regionFramesPending += 1
        if stats.videoFramesSent == 0 && firstVideoSubmitUS == 0 {
            firstVideoSubmitUS = clock?() ?? lastEncodeNowUS
        }
        let answersRequest = forceSync && syncRequestPending
        if handoffActive {
            if answersRequest { reclaimShownTiles() }
            takePendingClaims()
        }
        let changed = regionChangesKnown ? regionChanged.map { UnsafeBufferPointer($0) } : nil
        encoder.encode(bgra: UnsafeRawBufferPointer(pixels), forceSync: forceSync, timeUS: stampUS, changed: changed)
        // (A delivery inside the encode replaced the live region's encoder — a reused session's
        // first frame failed, `recreateReusedRegionEncoder` — and owes the new one its sync frame.)
        if regionActive, regionEncoder !== encoder { return false }
        motionLadder.noteSubmitted()
        generationSkipSyncOwed = false
        // (what changes from here on is since this frame)
        if let map = regionChanged {
            map.update(repeating: 0)
            regionChangesKnown = true
        }
        if forceSync {
            // A keyframe re-codes everything at today's budget.
            refreshDamagePixels = 0
            lastRegionSyncUS = lastEncodeNowUS
            capAtLastSync = videoRate.bitrateCap ?? Int.max
        }
        if answersRequest {
            // Any sync frame answers the request (a re-sharpen included);
            // the next answer waits out the minimum interval from this one.
            syncRequestPending = false
            lastRequestedSyncUS = max(lastEncodeNowUS, 1)
            stats.videoSyncRequestSyncs += 1
        }
        return true
    }

    /// The stamp the region's encoder gets for the frame about to go (`videoIdleStamps`, Wave 11.5):
    /// its capture time, less how far idle spells have put the stamps behind (`VideoIdleStamps`). Only
    /// an HEVC region's frame that isn't forced and follows no refused one may end a spell. Once a
    /// submit; the refusal is forgotten here.
    func encoderStampUS(forceSync: Bool) -> UInt64 {
        let eligible = videoIdleStamps && !forceSync && !regionFrameRefused && regionCodec == VideoCodec.hevc
        regionFrameRefused = false
        let (stampUS, endedSpell) = idleStamps.stamp(captureUS: lastEncodeNowUS, mayEndSpell: eligible)
        if endedSpell { stats.videoIdleStamps += 1 }
        return stampUS
    }

    static let videoQualitySrttUS: UInt64 = 45_000 // SRTT above this = video queuing (no transport RTT)
    static let videoQualityQueueUS: UInt64 = 45_000 // standing network queue above this = pressure
    /// The same for the forward one-way delay's queue (Wave 7.2): its bands are a quarter of the
    /// RTT queue's (`VideoRateController.forwardQueueHighUS`), and so is this.
    static let forwardQualityQueueUS: UInt64 = 11_250

    /// The video rate's queue signals now: the forward one-way delay's standing queue when it
    /// controls (`forwardOWDQueueControl`, Wave 7.2), the viewer stamps first bytes
    /// (`arrivalFirstByteNegotiated`, Wave 9.1) and it is fresh — real µs, against the
    /// controller's forward bands (`forward`) — else the transport's RTT queue and the fresher
    /// reading for cuts, as before.
    func videoQueueSignals(nowUS: UInt64) -> (network: UInt64?, fresh: UInt64?, forward: Bool) {
        if forwardOWDQueueControl, arrivalFirstByteNegotiated, let forward = forwardOWD.standingQueueUS(nowUS: nowUS) {
            return (forward, forward, true)
        }
        return (videoSmoothedQueueUS, freshQueueSignal ? videoFreshQueueUS : nil, false)
    }

    /// Standing queue in the network: transport smoothed − minimum RTT.
    var videoSmoothedQueueUS: UInt64? {
        transport.transportRTT.map { $0.smoothedUS > $0.minUS ? $0.smoothedUS - $0.minUS : 0 }
    }

    /// The latest PING's round trip over the best one (nil without a PONG in
    /// the last 2 s). A smoothed RTT only moves when ACKs come back: once
    /// video is cut to its floor there are few, and a second of queue reads
    /// as present for ~20 s after it drained. The PING, once a second, is
    /// fresh — but one reading, which can land between bursts.
    var videoPingQueueUS: UInt64? {
        guard pingRTTAtUS != 0, lastEncodeNowUS &- pingRTTAtUS < 2_000_000 else { return nil }
        return pingRTTLatestUS &- pingRTTMinUS
    }

    /// The transport's latest unsmoothed RTT over its minimum (nil without
    /// both): drops back to baseline on the first post-stall ACK (~15 ms)
    /// instead of waiting up to 1 s for the next PING while `smoothed_rtt`
    /// decays. Cuts only (`freshQueueUS`), never growth.
    var videoLatestQueueUS: UInt64? {
        guard let latest = transport.transportLatestRTTUS, let minUS = transport.transportRTT?.minUS else { return nil }
        return latest > minUS ? latest - minUS : 0
    }

    /// Freshest queue reading available for cuts: the smaller of the latest
    /// PING queue and the transport's latest ACK RTT queue.
    var videoFreshQueueUS: UInt64? {
        switch (videoPingQueueUS, videoLatestQueueUS) {
        case let (p?, l?): min(p, l)
        case let (p?, nil): p
        case let (nil, l?): l
        case (nil, nil): nil
        }
    }

    /// The smaller of the two: is a queue standing now?
    public var videoNetworkQueueUS: UInt64? {
        guard let smoothed = videoSmoothedQueueUS else { return nil }
        guard freshQueueSignal, let fresh = videoFreshQueueUS else { return smoothed }
        return min(smoothed, fresh)
    }

    func notePressure(bandwidth: Bool, cpu: Bool) {
        qualityWindowAttempts += 1
        if bandwidth && !cpu { qualityWindowPressure += 1 } // network, not CPU
    }

    /// Bandwidth-driven quality ladder. A window with sustained network
    /// pressure lowers quality one step; sustained health recovers a step.
    func evaluateQualityPressure() {
        guard qualityWindowAttempts >= Self.videoQualityWindow else { return }
        let pressured = qualityWindowPressure * 3 >= qualityWindowAttempts // ≥ 1/3 of the window
        qualityWindowAttempts = 0
        qualityWindowPressure = 0
        let before = effectiveQualityLevel
        if pressured { noteVideoHeadroomPressure() }
        updateSharpCeiling(pressured: pressured)
        if pressured {
            qualityHealthyStreak = 0
            // preferSharpness: don't degrade quality on bandwidth pressure —
            // let the backlog governor drop framerate (frames skip newest-wins)
            // while quality stays high.
            if !policyPreferSharpness && qualityLevel < Self.maxQualityLevel {
                qualityLevel += 1
            }
        } else {
            qualityHealthyStreak += 1
            if qualityHealthyStreak >= Self.videoQualityHealthyWindows && qualityLevel > 0 {
                qualityHealthyStreak = 0
                qualityLevel -= 1
            }
        }
        let after = effectiveQualityLevel
        if after != before {
            regionEncoder?.setQualityLevel(after)
            if after > before { stats.qualityDowngrades += 1 } else { stats.qualityUpgrades += 1 }
        }
    }

    /// Prefer sharpness (§4.6): the sharper frame-QP ceiling goes on after
    /// `sharpHealthyNeeded` pressure-free windows in a row and comes off at
    /// the first pressured one. Each fall-back doubles the healthy run the
    /// next try needs (up to `sharpHealthyWindowsMax`), so a link that
    /// can't carry it settles at the default instead of flapping.
    func updateSharpCeiling(pressured: Bool) {
        guard policyPreferSharpness else { return }
        if pressured {
            sharpHealthyStreak = 0
            guard sharpCeiling else { return }
            sharpCeiling = false
            sharpHealthyNeeded = min(sharpHealthyNeeded * 2, Self.sharpHealthyWindowsMax)
            stats.sharpCeilingOff += 1
            regionEncoder?.setMaxFrameQP(regionMaxFrameQP)  // (nil unless the headroom unlock holds)
        } else {
            sharpHealthyStreak += 1
            guard !sharpCeiling, sharpHealthyStreak >= sharpHealthyNeeded else { return }
            sharpCeiling = true
            stats.sharpCeilingOn += 1
            regionEncoder?.setMaxFrameQP(regionMaxFrameQP)  // (sharp's, or the headroom unlock's tighter one)
        }
    }

    /// The frame-QP ceiling the viewer's preference puts in force, or the
    /// LAN headroom unlock (`headroomApplied`, §4.9) while it holds; nil = the
    /// encoder's default.
    var regionMaxFrameQP: Int? {
        headroomApplied ? Self.headroomMaxFrameQP
            : sharpCeiling ? Self.sharpMaxFrameQP
            : motionReliefActive && effectiveMotionScalePercent == 100
                ? (smoothFloor ? Self.motionReliefSmoothMaxFrameQP : Self.motionReliefMaxFrameQP)
            : smoothFloor ? Self.smoothMaxFrameQP : nil
    }

    // MARK: The motion budget (darko-display Wave 10A, §4.6)

    /// The link has room (`linkRoom`) and no fresh reading says otherwise: the bit stands until 3 s
    /// of thin readings clear it, so a brief 6 Mbit/s blip alone mustn't undo the motion scale.
    /// The capacity a moving region's video is judged against (Wave 11, `MotionScaleLadder`), in
    /// bit/s (`motionFitCapacity`), from the rate controller and the Viewer's readings now.
    func motionFitCapacityBps(nowUS: UInt64) -> Int? {
        Self.motionFitCapacity(cap: videoRate.bitrateCap, headroom: videoRate.headroom, rate: videoRate.rate,
                               deliveredPeakBps: linkEstimate.deliveredPeakBytesPerSecond(nowUS: nowUS) * 8,
                               recentQueuedBps: linkEstimate.recentCapacityBytesPerSecond(nowUS: nowUS) * 8,
                               deliveredBps: linkEstimate.deliveredBytesPerSecond(nowUS: nowUS) * 8)
    }

    /// The capacity the motion is judged against, bit/s: the Viewer's recent queued reading, else
    /// the rate controller's cap; what it saw delivered only raises that (a queued reading
    /// under-reads a link in a stall, a quiet desktop's delivery isn't the link). Not the cap when
    /// the Viewer read the link: the cap is the controller's target, backed off under the very congestion that
    /// makes motion over budget (a 3 Mbit/s link's region jumped to a third and climbed back).
    /// Nil on a fast link (the LAN guard): no cap at all (uncapped, the startup ramp's ceiling
    /// passed), the LAN headroom unlock in force, the controller at its ceiling, a delivery over
    /// `MotionScaleLadder.maxCapBps` at any time in the last minute (Fable, live home Wi-Fi: queued
    /// readings of 13.5 then 8.6 Mbit/s 20 s apart while it delivered 50), or a capacity over it.
    /// RTT and the path's kind play no part.
    static func motionFitCapacity(cap: Int?, headroom: Bool, rate: Int, deliveredPeakBps: Int,
                                  recentQueuedBps: Int, deliveredBps: Int) -> Int? {
        guard let cap, !headroom, rate < VideoRateController.maxRate * 95 / 100,
              deliveredPeakBps <= MotionScaleLadder.maxCapBps else { return nil }
        // The Viewer's queued reading, else the controller's cap (its measured drain); unqueued
        // delivery only ever raises it (Astra: a quiet desktop's 0.5 Mbit/s isn't the link).
        let capacity = max(recentQueuedBps > 0 ? recentQueuedBps : cap, deliveredBps)
        return capacity > 0 && capacity <= MotionScaleLadder.maxCapBps ? capacity : nil
    }

    /// Evidence that the link itself was measured lately, for the held settle (Astra, Sol): a
    /// receiver's capacity reading in the last `LinkEstimate.shortWindowUS`, or a backlogged window's
    /// drain as recent. A backoff on the queue's delay alone (Wi-Fi jitter) sets the controller's
    /// rate with neither, and holds nothing.
    func linkMeasuredLately(nowUS: UInt64) -> Bool {
        linkEstimate.recentCapacityReadings(nowUS: nowUS) > 0
            || (videoRate.lastLinkMeasurementUS != 0
                && Self.elapsedUS(nowUS, since: videoRate.lastLinkMeasurementUS) <= LinkEstimate.shortWindowUS)
    }

    /// `thinLinkHoldVideo` follows the link (formation and each submitted frame): in force while the
    /// measured capacity is under `thinLinkHoldVideoMaxBps` — measured: the link itself lately
    /// (`linkMeasuredLately`), never the startup ramp's cap or a delay-only backoff, so a LAN's first
    /// region or a Wi-Fi jitter isn't held — coming into force, it raises a live region's quiet
    /// limit to the floor (never lowered under a live region).
    func updateThinLinkHoldVideo(nowUS: UInt64) {
        let want = thinLinkHoldVideo && linkMeasuredLately(nowUS: nowUS)
            && (motionFitCapacityBps(nowUS: nowUS).map { $0 < Self.thinLinkHoldVideoMaxBps } ?? false)
        guard want != thinLinkHoldVideoActive else { return }
        thinLinkHoldVideoActive = want
        guard want else { return }
        stats.thinLinkHoldVideoOn += 1
        if regionActive { regionQuietLimit = max(regionQuietLimit, regionQuietFloor) }
    }

    /// Thin-link motion relief in force (`thinLinkMotionRelief`).
    public var motionReliefActive: Bool { motionReliefSinceUS != 0 }
    /// The scale an HEVC region is coded at now, percent each way: the ladder's level (with
    /// `motionScaleLadder`), under the app's ceiling (`motionScaleCeilingPercent`); 100 without the
    /// Viewer's bit.
    var effectiveMotionScalePercent: Int {
        guard reducedHEVCNegotiated else { return 100 }
        let ladder = motionScaleLadder ? motionLadder.percent : 100
        return min(ladder, motionScaleCeilingPercentApplied)
    }
    /// The app's ceiling as it applies (`motionScaleCeilingPercent`, at least the encoder's
    /// smallest scale; 100 without one): the ladder judges and steps the scale the frames were
    /// actually coded at, under it (Wave 11, Astra: Compressed's 75 % ceiling with the ladder at
    /// 100 % made a step to 75 % a no-op that burned the dwell).
    var motionScaleCeilingPercentApplied: Int {
        max(VTHEVCRegionEncoder.minMotionScale, motionScaleCeilingPercent ?? 100)
    }
    /// Whether a motion-scale ceiling (`motionScaleCeilingPercent`) takes effect here: the Viewer's
    /// bit, and HEVC the codec regions form on now (Glass Act's AV1 and libaom code reduced frames
    /// their own way and don't take it). darko-display's Compressed mode asks before leaving the
    /// capture at full size.
    public var motionScaleUsable: Bool {
        reducedHEVCNegotiated
            && allowedVideoCodecs.first == VideoCodec.hevc
    }

    /// The live region's motion scale, percent each way (100: full size, or no region).
    public var regionMotionScalePercent: Int { regionActive ? regionEncoder?.motionScalePercent ?? 100 : 100 }

    /// Once a serviced capture of the live region, after the rate controller's observation: the
    /// motion budget's judgement (`MotionScaleLadder`), the relief, and a step of the motion scale
    /// for the live region (`rescaleRegion`) when the ladder moved.
    func evaluateMotionBudget(nowUS: UInt64) {
        let steps = motionScaleLadder && reducedHEVCNegotiated
        let before = motionLadder.percent
        let moved = motionLadder.evaluate(nowUS: nowUS, capacityBps: motionFitCapacityBps(nowUS: nowUS),
                                          measured: videoRate.rate > 0,
                                          linkMeasured: linkEstimate.recentCapacityReadings(nowUS: nowUS) >= 2,
                                          moving: regionMoving(nowUS: nowUS),
                                          ceilingPercent: motionScaleCeilingPercentApplied,
                                          evidence: videoRate.linkMeasurements &+ linkEstimate.queuedSamples,
                                          steps: steps)
        stats.videoMotionOverBudgetWindows = motionLadder.overBudgetWindows
        updateMotionRelief(nowUS: nowUS)
        updateThinLinkHoldVideo(nowUS: nowUS)
        guard let percent = moved else { return }
        if percent < before { stats.videoMotionScaleDowns += 1 } else { stats.videoMotionScaleUps += 1 }
        traceDrag("motion scale \(before) → \(percent) tick=\(videoTickCounter) cap=\(videoRate.bitrateCap ?? 0)")
        guard regionActive, regionCodec == VideoCodec.hevc,
              regionEncoder?.motionScalePercent != effectiveMotionScalePercent else { return }
        rescaleRegion(nowUS: nowUS)
    }

    /// The relief (`thinLinkMotionRelief`): in force once the region is judged over budget (the
    /// link-fit rule, Wave 11: whatever the room bit says), and held while the motion lasts (lifting
    /// it the moment the frames fit would put them straight back over); ended once the region has
    /// been still `motionReliefStillUS`, dissolves, or the link reads fast (the LAN guard,
    /// `motionFitCapacityBps` nil). Each change re-applies the frame-QP ceiling and the stamp-gap
    /// cap to the live encoder.
    func updateMotionRelief(nowUS: UInt64) {
        guard thinLinkMotionRelief || motionReliefActive else { return }
        let want = thinLinkMotionRelief && regionMoving(nowUS: nowUS) && motionFitCapacityBps(nowUS: nowUS) != nil
            && (motionReliefActive || motionLadder.overBudget)
        setMotionRelief(want, nowUS: nowUS)
    }

    /// The live region is moving: a change of `pinnedFormMinTiles` tiles or more (not a caret or a
    /// spinner) in the last `motionReliefStillUS` — the relief's test, and the ladder's for its
    /// one-window step on a faster link (Wave 11.5).
    func regionMoving(nowUS: UInt64) -> Bool {
        regionActive && Self.elapsedUS(nowUS, since: regionLastChangeUS) < Self.motionReliefStillUS
    }

    func setMotionRelief(_ on: Bool, nowUS: UInt64) {
        guard on != motionReliefActive else { return }
        motionReliefSinceUS = on ? max(nowUS, 1) : 0
        if on { stats.videoMotionReliefOn += 1 } else { stats.videoMotionReliefOff += 1 }
        regionEncoder?.setMaxFrameQP(regionMaxFrameQP)
        applyVideoPTSGapCap()
    }

    /// Moves the live region to the motion scale's level (`MotionScaleLadder`), in place as a codec
    /// upgrade does (`upgradeRegionCodec`): a new encoder of the region's codec at the new scale, a
    /// new generation's VIDEO_START (the Viewer rebuilds the region's decoder, which scales a
    /// reduced stream up to the region) and a sync frame over the overlay; no STOP, nothing
    /// repainted. The new encoder starts without holding the engine's queue
    /// (`VideoRegionEncoder.startAsync`: VideoToolbox makes its session on its own queue, up to its
    /// 2 s start timeout, exactly when a thin link is struggling); the old one serves the region
    /// meanwhile, and `rescalePrepared` swaps them only if the region, its generation and the
    /// scale wanted are still what they were. At most one at a time (`rescalePrep`).
    func rescaleRegion(nowUS: UInt64) {
        guard regionActive, rescalePrep == nil, let factory = videoEncoderFactory,
              let encoder = factory(regionCodec) else { return }
        let percent = effectiveMotionScalePercent
        if percent < 100 { encoder.setMotionScale(percent) }
        let prep = RescalePrep(encoder: encoder, fromGeneration: regionGeneration, rect: regionPixelRect,
                               codec: regionCodec, percent: percent)
        rescalePrep = prep
        let generation = prep.fromGeneration &+ 1
        encoder.startAsync(width: prep.rect.w, height: prep.rect.h, onFrame: { [weak self] data, sync, config in
            self?.videoEncoderDelivered(generation: generation, data: data, sync: sync, config: config)
        }, completion: { [weak self] started in
            guard let self else {
                if started { prep.encoder.stop() }
                return
            }
            self.rescalePrepared(prep, started: started)
        })
    }

    /// The rescale's encoder answered (engine queue; inline from `rescaleRegion`, or later).
    /// Superseded, or the region moved on (dissolved, another generation, another scale wanted):
    /// stopped, nothing changes. Otherwise the swap, and the new generation's sync frame: now, or
    /// — the gate refusing it, or from inside a submit — at the next serviced capture, changed or
    /// not (`generationSkipSyncOwed`), so the Viewer is never left on a stream that ended.
    func rescalePrepared(_ prep: RescalePrep, started: Bool) {
        guard rescalePrep === prep else {
            if started { prep.encoder.stop() }
            return
        }
        rescalePrep = nil
        guard started else { return }
        let r = regionPixelRect
        guard regionActive, regionGeneration == prep.fromGeneration, regionCodec == prep.codec,
              r.x == prep.rect.x, r.y == prep.rect.y, r.w == prep.rect.w, r.h == prep.rect.h,
              effectiveMotionScalePercent == prep.percent else {
            prep.encoder.stop()
            stats.videoMotionRescalesAbandoned += 1
            // Superseded (the scale wanted moved on while it started: 100 → 75 pending, then 50):
            // the latest target now, not at the ladder's next step.
            if regionActive, regionCodec == VideoCodec.hevc,
               regionEncoder?.motionScalePercent != effectiveMotionScalePercent {
                rescaleRegion(nowUS: lastEncodeNowUS)
            }
            return
        }
        let encoder = prep.encoder
        regionEncoder?.stop()
        let selective = handoffActive && firstBatchSent && selectiveInitialClaims
            && (regionStartSent || regionSelectiveClaims)
        if selective { collectUpgradeClaims() }
        if regionStartSent { regionShownGeneration = regionGeneration }
        regionGeneration = prep.fromGeneration &+ 1
        beginRegionStream(encoder, codec: regionCodec, nowUS: lastEncodeNowUS)
        if selective { regionSelectiveClaims = true }
        regionRequestedScale = prep.percent
        regionRequested444 = false
        stats.videoMotionRescales += 1
        lastMotionStepUS = max(lastEncodeNowUS, 1)  // (the resolution rung waits for it: `motionScaleSettling`)
        regionChroma = .off  // (a scaled stream is 4:2:0)
        traceDrag("region rescale tick=\(videoTickCounter) scale=\(encoder.motionScalePercent) bytesOut=\(stats.bytesOut)")
        generationSkipSyncOwed = true  // (cleared once a frame goes to the new encoder)
        // Not while paused (PAUSE_HINT): the owed frame goes on resume.
        if !submittingRegionFrame && !contentPaused { submitRegionFrame(forceSync: true) }
    }

    /// The LAN headroom unlock's state (`videoRate.headroom`, §4.9) onto the live encoder when
    /// it changed: the base bitrate's ceiling and the frame-QP ceiling (`regionMaxFrameQP`). A
    /// region formed later starts under it (`beginRegionStream`). Off (`lanHeadroomUnlock`
    /// false) the unlock never holds, and this does nothing.
    func applyVideoHeadroom() {
        // (Wave 10B, `videoBurstBound`: only for large sustained motion, its evidence gone after a
        // still window: a new region's sync frame or a resharpen of a still one never has it)
        if videoBurstBound { expireRegionMotion(nowUS: lastEncodeNowUS) }
        let on = videoRate.headroom && (!videoBurstBound || largeMotion)
        if videoBurstBound {
            let withheld = videoRate.headroom && !largeMotion
            if withheld && !headroomWithheld { stats.videoHeadroomWithheld += 1 }
            headroomWithheld = withheld
        }
        guard on != headroomApplied else { return }
        headroomApplied = on
        if on { stats.videoHeadroomOn += 1 } else { stats.videoHeadroomOff += 1 }
        regionEncoder?.setBitrateCeiling(on ? Self.headroomBitrateCeiling : nil)
        regionEncoder?.setMaxFrameQP(regionMaxFrameQP)
        traceDrag("video headroom \(on ? "on" : "off") tick=\(videoTickCounter) rate=\(videoRate.rate) "
                  + "next=\(videoRate.headroomEnterWindows) windows")
    }

    /// A serviced capture changed `changedTiles` of the region's tiles (Wave 10B, `videoBurstBound`):
    /// the motion share, time-weighted (a capture after a still window starts it over: the
    /// evidence before it expired, `expireRegionMotion`), and large motion with its hysteresis —
    /// on only with the share at `largeMotionOnShare` and this capture the second large change
    /// (≥ `largeMotionOnShare` of the region) within `largeMotionWindowUS` of the last, so one
    /// redraw after a pause never unlocks the headroom. The next submit applies it
    /// (`applyVideoHeadroom`).
    func noteRegionMotion(changedTiles: Int, nowUS: UInt64) {
        expireRegionMotion(nowUS: nowUS)
        let (c0, r0, c1, r1) = regionTileBox
        let tiles = max(1, (c1 - c0 + 1) * (r1 - r0 + 1))
        let sample = Double(min(changedTiles, tiles)) / Double(tiles)
        let dt = regionMotionShareAtUS == 0 ? Self.largeMotionWindowUS : Self.elapsedUS(nowUS, since: regionMotionShareAtUS)
        let alpha = min(1.0, Double(dt) / Double(Self.largeMotionWindowUS))
        regionMotionShare += alpha * (sample - regionMotionShare)
        regionMotionShareAtUS = max(nowUS, 1)
        let large = sample >= Self.largeMotionOnShare
        let sustained = large && regionLargeChangeUS != 0
            && Self.elapsedUS(nowUS, since: regionLargeChangeUS) <= Self.largeMotionWindowUS
        if large { regionLargeChangeUS = max(nowUS, 1) }
        largeMotion = largeMotion ? regionMotionShare >= Self.largeMotionOffShare
            : regionMotionShare >= Self.largeMotionOnShare && sustained
    }

    /// No changing capture for longer than `largeMotionWindowUS` (Wave 10B, `videoBurstBound`): the
    /// motion evidence expires — the share, the last large change and large motion itself — so
    /// motion after a pause, or a region formed later, earns the headroom again.
    func expireRegionMotion(nowUS: UInt64) {
        guard regionMotionShareAtUS != 0,
              Self.elapsedUS(nowUS, since: regionMotionShareAtUS) > Self.largeMotionWindowUS else { return }
        regionMotionShare = 0
        regionMotionShareAtUS = 0
        regionLargeChangeUS = 0
        largeMotion = false
    }

    /// Bandwidth pressure ends a LAN headroom unlock at once (`VideoRateController.noteHeadroomPressure`):
    /// the lower cap and the encoder's normal ceilings go on now.
    func noteVideoHeadroomPressure() {
        guard videoRate.noteHeadroomPressure() else { return }
        regionEncoder?.setBitrateCap(videoRate.bitrateCap)
        applyVideoHeadroom()
    }

    /// Prefer smooth motion (§4.6): the looser ceiling while the link has no
    /// room, the default once it has. Follows `linkRoom`, a property of the
    /// link, so the looser frames can't switch it off themselves. The live
    /// encoder also gets its own trade (`setSmoothMotion`: AV1's looser
    /// quantizer and higher aim).
    func updateSmoothFloor() {
        let want = policyPreferSmoothness && !linkRoom.hasRoom
        guard want != smoothFloor else { return }
        smoothFloor = want
        if want { stats.smoothFloorOn += 1 } else { stats.smoothFloorOff += 1 }
        regionEncoder?.setMaxFrameQP(regionMaxFrameQP)
        regionEncoder?.setSmoothMotion(want)
    }

    /// Effective level fed to the encoder: at least the presented-scale floor,
    /// at most the client's quality-floor cap.
    var effectiveQualityLevel: Int {
        min(max(qualityLevel, policyScaleLevel), policyMaxLevel)
    }

    /// Apply a client QUALITY policy (§3.5 TLV): presented scale, quality
    /// floor, sharpness-vs-smoothness — bounds on the automatic loop.
    func applyQualityPolicy(scalePct: Int, floor: UInt8, preferSharpness: Bool, preferSmoothness: Bool = false) {
        clientQuality = (scalePct, floor, preferSharpness, preferSmoothness)
        policyScaleLevel = scalePct == 0 ? 0
            : scalePct >= 88 ? 0 : scalePct >= 62 ? 1 : scalePct >= 38 ? 2 : 3
        // QualityFloor n (1–3) caps the loop at level n; automatic doesn't.
        policyMaxLevel = floor == QualityFloor.automatic ? Self.maxQualityLevel
            : min(Self.maxQualityLevel, Int(floor))
        policyPreferSharpness = preferSharpness
        if !preferSharpness && sharpCeiling {
            sharpCeiling = false
            regionEncoder?.setMaxFrameQP(regionMaxFrameQP)  // (nil unless the headroom unlock holds)
        }
        if !preferSharpness { sharpHealthyStreak = 0; sharpHealthyNeeded = Self.sharpHealthyWindowsMin }
        policyPreferSmoothness = preferSmoothness && !preferSharpness
        updateSmoothFloor()
        regionEncoder?.setQualityLevel(effectiveQualityLevel)
    }

    /// Encoder output, on the engine queue (see VideoRegionEncoder contract).
    /// The generation guard drops async stragglers from a dissolved session.
    func videoEncoderDelivered(generation: UInt32, data: [UInt8], sync: Bool, config: [UInt8]?) {
        guard regionActive, generation == regionGeneration else { return }
        // The capture this frame shows (its submit's); with none pending (a
        // delivery the ring didn't count), the newest.
        var frameCaptureUS = currentCaptureUS
        var frameSubmitUS: UInt64 = 0
        let encodedUS = clock?() ?? 0
        if regionFramesPending > 0 {
            regionFramesPending -= 1
            frameCaptureUS = regionCaptureUS[regionSubmitHead]
            frameSubmitUS = regionSubmitUS[regionSubmitHead]
            if clock != nil {
                stats.videoEncodeUSSum &+= encodedUS &- frameSubmitUS
                stats.videoEncodeCount += 1
            }
            regionSubmitHead = (regionSubmitHead + 1) % Self.videoPendingFramesCap
            regionPendingSinceUS = regionFramesPending == 0 ? 0 : max(lastEncodeNowUS, 1)
        }
        // This delivery's claims (one entry per submit, in order).
        let claimed: ContiguousArray<Int32>? = handoffActive && !claimsInFlight.isEmpty
            ? claimsInFlight.removeFirst() : nil
        // An empty delivery is a failed or dropped encode (the contract's
        // one-delivery-per-submit pacing). Never put it on the wire; a
        // sustained run means the encoder is broken (e.g. a VT session
        // invalidated by sleep/wake) and the region would freeze for as long
        // as motion lasts — dissolve (lossless repaint) and let a fresh
        // encoder re-form it.
        // (Wave 10B: a restarted session's stream opens on a sync frame only. Any other first frame
        // predicts from the last stream's pictures, which the Viewer's new decoder never had,
        // parameter sets or not: a failed delivery, as an empty one.)
        guard !data.isEmpty, sync || regionStartSent || !regionStreamReused else {
            if let claimed { returnClaims(claimed) }
            // A restarted session's first frame failed (Wave 10B: it died parked, say a sleep's
            // `kVTInvalidSessionErr`), or came back no sync frame (it didn't honour the forced one):
            // a new encoder at once, not 30 failed deliveries.
            if regionStreamReused && !regionStartSent && recreateReusedRegionEncoder() { return }
            regionEmptyDeliveries += 1
            if regionEmptyDeliveries >= Self.videoMaxEmptyDeliveries {
                stats.videoEncoderFailures += 1
                dissolveRegion()
            }
            return
        }
        // A generation's first frame claims every tile; later ones, what changed.
        let claimAll = !regionStartSent
        if !regionStartSent {
            guard let config, let encoder = regionEncoder else {
                // A frame before START without the config START needs: the
                // first frame, which carries it, failed. This one predicts
                // from a frame the viewer never gets, and so does every one
                // after it: a failed delivery, so a region that can't start
                // dissolves instead of streaming nothing while motion lasts.
                if let claimed { returnClaims(claimed) }
                regionEmptyDeliveries += 1
                if regionEmptyDeliveries >= Self.videoMaxEmptyDeliveries {
                    stats.videoEncoderFailures += 1
                    dissolveRegion()
                }
                return
            }
            let r = regionPixelRect
            guard sendVideoMessage(.start(region: 0, generation: regionGeneration,
                                          x: UInt16(r.x), y: UInt16(r.y),
                                          width: UInt16(r.w), height: UInt16(r.h),
                                          codec: encoder.codecID, config: config)) else {
                dissolveRegion()
                return
            }
            regionStartSent = true
            regionShownGeneration = nil  // (the START replaced it on the Viewer)
            regionStartOffset = videoHandedBytes
        }
        regionEmptyDeliveries = 0
        if !sync { motionLadder.noteFrame(bytes: data.count) }
        // The LWW stamp: any record sent from now on carries a seq ≥ this, so
        // a dissolve repaint (strictly later tick → strictly newer seq) beats
        // this frame at the viewer even if the channels cross in flight.
        regionFrameSeq = nextFrameSeq
        var claims = VideoClaims.all
        if handoffActive {
            let (c0, r0, c1, r1) = regionTileBox
            if claimAll && regionSelectiveClaims {
                // A mid-session formation: only the tiles not exact on the
                // canvas (`computeFormationClaims`), and what changed since
                // (this frame's own claims: the formation's first frame may
                // have failed and this be a later one).
                var first = formationClaims
                if let claimed { first.append(contentsOf: claimed) }
                claims = .runs(claimRuns(first))
                for t in first { claimTile(Int(t), stamp: regionFrameSeq) }
            } else if claimAll {
                for row in r0...r1 {
                    for col in c0...c1 { claimTile(row * grid.cols + col, stamp: regionFrameSeq) }
                }
            } else if let claimed {
                claims = .runs(claimRuns(claimed))
                for t in claimed { claimTile(Int(t), stamp: regionFrameSeq) }
            } else {
                claims = .runs([])
            }
        }
        if let claimed { recycleClaims(claimed) }
        guard sendVideoMessage(.frame(region: 0, generation: regionGeneration,
                                      seq: regionFrameSeq, sync: sync,
                                      captureUS: frameCaptureUS, claims: claims, data: data)) else {
            // A frame too big for the wire can't be skipped either: every
            // later frame predicts from it. Fall back to lossless tiles.
            dissolveRegion()
            return
        }
        let handedUS = clock?() ?? 0
        forwardOWD.noteSent(captureUS: frameCaptureUS, handedUS: handedUS != 0 ? handedUS : lastEncodeNowUS)
        lastVideoFrameStages = VideoFrameStages(captureUS: frameCaptureUS, submitUS: frameSubmitUS,
                                                encodedUS: encodedUS, handedUS: handedUS)
        if handedUS != 0, frameCaptureUS != 0, handedUS >= frameCaptureUS {
            stats.videoFrameAgeUSSum &+= handedUS - frameCaptureUS
            stats.videoFrameAgeCount += 1
        }
        stats.videoFramesSent += 1
        if videoGenerationSkip {
            genSkip.noteHanded(endOffset: videoHandedBytes, atUS: handedUS != 0 ? handedUS : lastEncodeNowUS)
        }
        noteUpdateSent(nowUS: clock?() ?? lastEncodeNowUS, path: .videoLive)  // (`.videoForm` if it formed since)
        if sync { stats.videoSyncBytesSent += data.count }
        if stats.videoFramesSent == 1, let onFirstVideoFrame {
            let now = clock?() ?? lastEncodeNowUS
            onFirstVideoFrame(data.count, sync, now > firstVideoSubmitUS ? now - firstVideoSubmitUS : 0)
        }
    }

    /// The negotiated codecs this link allows, in preference order.
    /// - Glass Act's AV1 (`videoAV1FromGlassAct`) runs regardless of `linkRoom`: with
    ///   complexity-predicted key frames it beats HEVC down to 2 Mbit/s as well as on fast
    ///   links, and starts on AV1 immediately (never waiting for HEVC to deliver 6 Mbit/s).
    /// - Legacy libaom AV1 runs only while `linkRoom` says there's room, or when the viewer
    ///   prefers smooth motion. On a thin link libaom at its default ceiling loses frames
    ///   to HEVC, whereas under smooth motion's ceiling and aim it beats HEVC (BENCHMARKS
    ///   "AV1 at ceiling 60: a higher rate aim").
    /// Never empty while any is negotiated. A loss of room waits for the next region; a gain
    /// (or Glass Act's kernels finishing compilation) moves the live region up (`upgradeRegionCodec`).
    var allowedVideoCodecs: [UInt8] {
        guard !videoAV1FromGlassAct && !linkRoom.hasRoom && !policyPreferSmoothness else { return negotiatedVideoCodecs }
        let others = negotiatedVideoCodecs.filter { !LinkRoomPolicy.governs($0) }
        return others.isEmpty ? negotiatedVideoCodecs : others
    }

    /// A frame in the encoder longer than this means the encoder stopped
    /// answering (a hardware encode takes ~15 ms; libaom at 5K under 50).
    static let videoEncoderStallUS: UInt64 = 3_000_000

    /// The encoder stopped answering: give its codec up for this session.
    /// Regions form on the next negotiated codec (AV1's stall leaves HEVC);
    /// with none left, lossless tiles carry the screen. Live (2026-10-26) the
    /// system's encoder service went silent for minutes right after a virtual
    /// display came up; with VideoToolbox's calls off the engine's queue the
    /// session keeps running, and this keeps it from waiting on frames that
    /// never come (`VTHEVCRegionEncoder`'s concurrency note). Live
    /// (2026-11-17, 26.11.1) Glass Act's AV1 never delivered its first frame
    /// on an M5 Max, and the session lost HEVC with it.
    func checkEncoderStall(nowUS: UInt64) {
        guard regionActive, regionFramesPending > 0, regionPendingSinceUS != 0,
              nowUS &- regionPendingSinceUS > Self.videoEncoderStallUS else { return }
        let codec = regionCodec
        if !stalledVideoCodecs.contains(codec) { stalledVideoCodecs.append(codec) }
        negotiatedVideoCodecs.removeAll { $0 == codec }
        videoStalled = negotiatedVideoCodecs.isEmpty
        stats.videoEncoderStalls += 1
        onVideoEncoderStalled?(codec, !videoStalled)
        dissolveRegion(revealUnchanged: false, nowUS: nowUS)
    }

    /// `revealUnchanged: false` repaints the whole region — for a lost video
    /// stream, where the STOP carrying the reveal bitmap may never arrive
    /// and only newer records are sure to clear the overlay.
    func dissolveRegion(revealUnchanged: Bool = true, nowUS: UInt64? = nil) {
        guard regionActive else { return }
        let (c0, r0, c1, r1) = regionTileBox
        // The viewer's canvas under the video still holds each
        // tile's ACKed content. A tile whose current content (the last
        // region frame) equals it is revealed for free; every other tile
        // gets a fresh send, stamped newer than all video — which is what
        // drops the overlay there. Only changed tiles cost bytes.
        // The generation the Viewer shows: this one once its START went, else, right after an
        // upgrade, the one before (`regionShownGeneration`); none before a region's first START.
        let shown = regionStartSent ? regionGeneration : regionShownGeneration
        regionShownGeneration = nil
        let reveal = revealUnchanged && shown != nil && regionPixels != nil
        // A region whose START never went (its first frame still behind the
        // send gate, or failed) never reached the viewer: its canvas is
        // exactly the ACKed copy, so only the tiles that changed need a send —
        // not the whole region forgotten and repainted.
        let neverShown = shown == nil && regionPixels != nil
        let compare = reveal || neverShown
        var revealBits = compare ? [UInt8](repeating: 0, count: (grid.count + 7) / 8) : []
        // Handoff records in flight that carry the tile's current content: each
        // is newer than every frame that claimed its tile, so it hands the
        // tile back when it lands (a loss times out into the usual cold
        // repaint) — sent again here it would cost the dissolve twice.
        var keepBits = compare && (handoffActive || neverShown) ? [UInt8](repeating: 0, count: (grid.count + 7) / 8) : []
        var revealed = 0, repainted = 0, kept = 0
        // `regionPixels` holds the region as of the last capture a tick
        // serviced (`serviceRegion`, on normal and INV-4-saturated ticks
        // alike): re-extracted whenever that capture's dirty rects may touch
        // the region, or damage from skipped ticks (`missedDirty`) is pending,
        // and found changed. It is older than the screen only by a change no
        // serviced capture has reported yet (one arriving between the last
        // tick and a dissolve from `tick`'s quiet timer or a stream reset):
        // its tiles then read as changed from this baseline on the first look
        // after (one observation, the churn count's cost; the repaint below
        // compares against ackedHash, not this, so nothing is stranded).
        // The last region frame is also each region tile's newest observation:
        // it becomes the churn baseline (`lastObservedHash`). Region tiles are
        // never candidates while it lives, so the baseline would otherwise
        // still be from before it formed, and a tile changed under the video
        // would read as churn from one look. A normal tick gets past that by
        // observing the whole repaint on its first tick after the dissolve
        // (inside the re-form guard); a dissolve with both batches open is
        // followed by saturated ticks, which observe only fresh dirty tiles
        // (`formOnSaturatedTick`). A tile never observed (0: after a video
        // cold start, all of them) has no baseline to correct and isn't
        // hashed for one: it stays unknown, which a saturated look skips.
        if let pixels = regionPixels {
            let r = regionPixelRect
            for row in r0...r1 {
                for col in c0...c1 {
                    let idx = row * grid.cols + col
                    let t = ledger[idx]
                    // With no STOP to carry a reveal (a region never shown), a tile an earlier
                    // region left on video isn't revealed by matching: it needs a send.
                    // Nor is a tile whose ACKed hash is a SCROLL's unconfirmed prediction.
                    let revealable = compare && t.ackedHash != 0 && t.inflightSeq == 0
                        && (shown != nil || !overlayUnrevealed[idx]) && scrollUnconfirmed[idx] == 0
                    // (with no overlay to beat, any send of the current content lands exact)
                    let keepable = !keepBits.isEmpty && t.inflightSeq != 0
                        && (neverShown || !Serial.newer(videoClaimSeq[idx], than: t.inflightSeq))
                    let observed = revealable || lastObservedHash[idx] != 0
                    guard observed || keepable else { continue }
                    let (x, y, tw, th) = grid.rect(of: idx)
                    let h = XXH64.hashRows(frame: UnsafeRawBufferPointer(pixels), bytesPerRow: r.w * 4,
                                           x: x - r.x, y: y - r.y, tw: tw, th: th)
                    if observed { lastObservedHash[idx] = h }
                    if revealable && h == t.ackedHash {
                        revealBits[idx >> 3] |= 1 << UInt8(idx & 7)
                        revealed += 1
                    } else if keepable && h == t.inflightHash {
                        keepBits[idx >> 3] |= 1 << UInt8(idx & 7)
                    }
                }
            }
        }
        if let shown {
            sendVideoMessage(.stop(region: 0, generation: shown, reveal: revealBits))
        }
        if reveal { stats.overlayTilesRevealed += revealed }
        retireRegionEncoder(quiet: revealUnchanged, nowUS: nowUS ?? max(lastEncodeNowUS, lastControlNowUS))
        regionEncoder = nil
        regionActive = false
        syncRequestPending = false
        generationSkipSyncOwed = false
        resetClaimsInFlight()
        for t in claimPendingTiles { claimPending[Int(t)] = false }
        claimPendingTiles.removeAll(keepingCapacity: true)
        for row in r0...r1 {
            for col in c0...c1 {
                let idx = row * grid.cols + col
                inRegion[idx] = false
                videoShown[idx] = false
                handoffDue[idx] = false
                if compare {
                    let revealedHere = revealBits[idx >> 3] & (1 << UInt8(idx & 7)) != 0
                    if revealedHere && shown != nil { overlayUnrevealed[idx] = false } // (the STOP's reveal)
                    if !revealedHere {
                        // Changed under the video. A pre-formation send
                        // still in flight carries an older seq than the
                        // video and can't clear the overlay: go cold for a
                        // fresh absolute send (a handoff record in flight
                        // lands instead: `keepBits`). Otherwise keep the
                        // ACKed base (the canvas holds it exactly —
                        // DELTA-able) and just volunteer the tile.
                        if ledger[idx].inflightSeq != 0 {
                            if !keepBits.isEmpty && keepBits[idx >> 3] & (1 << UInt8(idx & 7)) != 0 {
                                kept += 1
                                continue
                            }
                            ledger.clearInflight(idx)
                            ledger.markCold(idx)
                        } else if scrollUnconfirmed[idx] != 0 {
                            // Absolute: the viewer's canvas may not hold the SCROLL's result
                            // yet, so neither a DELTA against it nor "unchanged" holds.
                            ledger.markCold(idx)
                            stats.scrollUnconfirmedDissolveRepaints += 1
                        } else {
                            ledger.scheduleRepaint(idx)
                        }
                        repainted += 1
                    }
                    continue
                }
                // Cold state: forces the lossless repaint (and marks the tile
                // scroll-unsafe until re-ACKed). The pending-repaint mask
                // volunteers it even on a static screen.
                ledger.forget(idx)
                ledger.scheduleRepaint(idx)
                repainted += 1
            }
        }
        regionSettle = RegionSettle()
        lastDissolveTick = videoTickCounter
        lastDissolveUS = max(nowUS ?? max(lastEncodeNowUS, lastControlNowUS), 1)
        qualityLevel = 0
        qualityWindowAttempts = 0
        qualityWindowPressure = 0
        qualityHealthyStreak = 0
        traceDrag("region dissolve tick=\(videoTickCounter) quietLimit=\(regionQuietLimit) revealed=\(revealed) "
                  + "repaint=\(repainted) keptInFlight=\(kept) bytesOut=\(stats.bytesOut)")
        stats.videoRegionsDissolved += 1
        stats.videoDissolveRepaintTiles += repainted
        if thinLinkSettleBudget {
            noteThinLinkDissolve(box: (c0, r0, c1, r1), revealed: compare ? revealBits : nil,
                                 repaint: repainted + kept, nowUS: lastDissolveUS)
        }
        onVideoCodecChanged?(nil)
    }

    /// The dissolving region's encoder: parked for the next region (Wave 10B, `videoSessionReuse`)
    /// when its stream went cleanly — a quiet dissolve (`quiet`: not a lost stream or a stalled
    /// encoder), its START out, no empty delivery, its codec still negotiated, video not
    /// suppressed, and the encoder able to keep its session — else stopped, as before.
    func retireRegionEncoder(quiet: Bool, nowUS: UInt64) {
        guard let encoder = regionEncoder else { return }
        guard videoSessionReuse, quiet, regionStartSent, regionEmptyDeliveries == 0, !videoStalled, !videoSuppressed,
              negotiatedVideoCodecs.contains(regionCodec), encoder.canReuseSession else {
            encoder.stop()
            return
        }
        encoder.parkStream()
        if parkedEncoder != nil { releaseParkedEncoder() }
        parkedEncoder = ParkedEncoder(encoder: encoder, codec: regionCodec, width: regionPixelRect.w,
                                      height: regionPixelRect.h, scale: regionRequestedScale,
                                      chroma444: regionRequested444 && encoder.chroma444Active, sinceUS: max(nowUS, 1))
        stats.videoSessionsParked += 1
    }

    func releaseParkedEncoder() {
        guard let parked = parkedEncoder else { return }
        parkedEncoder = nil
        parked.encoder.stop()
        stats.videoSessionsReleased += 1
    }

    /// The live region's restarted session failed its stream's first frame (Wave 10B: no frame, or
    /// one that isn't a sync frame): a new encoder of the same codec, size, scale and chroma, at
    /// once, under the same generation (its START hasn't gone: the Viewer knows nothing of the
    /// stream yet), and the sync frame again —
    /// now, or (from inside a submit, or the gate refusing it) owed to the next serviced capture
    /// or `tick`. False when none starts: the empty delivery then counts as before.
    func recreateReusedRegionEncoder() -> Bool {
        guard let factory = videoEncoderFactory, let old = regionEncoder, let encoder = factory(regionCodec) else {
            return false
        }
        let generation = regionGeneration
        if regionRequested444 { encoder.setChroma444(true) }
        if regionRequestedScale < 100 { encoder.setMotionScale(regionRequestedScale) }
        let r = regionPixelRect
        guard encoder.start(width: r.w, height: r.h, onFrame: { [weak self] data, sync, config in
            self?.videoEncoderDelivered(generation: generation, data: data, sync: sync, config: config)
        }) else { return false }
        old.stop()
        let selective = regionSelectiveClaims
        beginRegionStream(encoder, codec: regionCodec, nowUS: lastEncodeNowUS)
        regionSelectiveClaims = selective
        stats.videoSessionReuseRecreated += 1
        traceDrag("region reused session failed: a new encoder tick=\(videoTickCounter)")
        generationSkipSyncOwed = true  // (cleared once a frame goes to the new encoder)
        if !submittingRegionFrame && !contentPaused { submitRegionFrame(forceSync: true) }
        return true
    }

    /// A tile outside any region back to its ACKed content (`hash`) while the
    /// viewer may still show an old region's video there (`overlayUnrevealed`):
    /// a dissolve left it unrevealed (it had changed under the video) and it
    /// reverted before its repaint went. It no longer qualifies, so nothing
    /// would ever replace that video: marked cold, it goes out afresh, newer
    /// than the claim, which drops the overlay. (A send in flight decides
    /// first; in a region, the region's handoff does.)
    @inline(__always)
    func reclaimOverlaidTile(_ idx: Int, hash: UInt64) {
        guard overlayUnrevealed[idx], !inRegion[idx], hash != 0 else { return }
        let t = ledger[idx]
        guard hash == t.ackedHash, t.inflightSeq == 0 else { return }
        ledger.markCold(idx)
        stats.overlayRevertRepaints += 1
    }

    /// The viewer will show video on `idx` from the frame stamped `stamp`.
    @inline(__always)
    func claimTile(_ idx: Int, stamp: UInt32) {
        if recordHandoffUS[idx] != 0 {
            // (After a costly still period a record that kept its tile exact
            // for seconds wasn't thrown away: a region carries scroll, read,
            // scroll — only a slideshow's quick re-claim backs off.)
            let window = regionSettle.costly ? Self.settleRechurnWindowUS : Self.handoffRechurnWindowUS
            if lastEncodeNowUS &- recordHandoffUS[idx] < window {
                handoffBackoffUS[idx] = min(Self.handoffMaxBackoffUS, max(handoffStillUS, handoffBackoffUS[idx]) * 2)
            }
            recordHandoffUS[idx] = 0
        }
        videoShown[idx] = true
        videoClaimSeq[idx] = stamp
        overlayUnrevealed[idx] = true
        handoffDue[idx] = false
    }

    /// False when the message exceeds the video family's body bound (the
    /// viewer would tear the stream down) — nothing is sent.
    @discardableResult
    func sendVideoMessage(_ message: VideoMessage) -> Bool {
        guard let bytes = message.encodedForSend() else {
            return false
        }
        stats.videoBytesSent += bytes.count
        stats.bytesOut += bytes.count
        videoHandedBytes &+= UInt64(bytes.count)
        videoRate.noteHanded(bytes.count)
        transport.sendVideo(Data(bytes))
        return true
    }

    func extractRegion(frame: UnsafeRawBufferPointer, bytesPerRow: Int,
                               into buf: UnsafeMutableRawBufferPointer) {
        let r = regionPixelRect
        let rowBytes = r.w * 4
        for row in 0..<r.h {
            let src = frame.baseAddress!.advanced(by: (r.y + row) * bytesPerRow + r.x * 4)
            buf.baseAddress!.advanced(by: row * rowBytes).copyMemory(from: src, byteCount: rowBytes)
        }
    }
}

/// One video frame's way through the Host (engine clock, µs; 0 unknown):
/// the capture it shows, when it went to the encoder, when the encoder
/// returned it, and when it was handed to the transport. Its departure onto
/// the wire is the stack's pacer's, not seen here.
public struct VideoFrameStages: Sendable, Equatable {
    public var captureUS: UInt64 = 0
    public var submitUS: UInt64 = 0
    public var encodedUS: UInt64 = 0
    public var handedUS: UInt64 = 0

    public init(captureUS: UInt64 = 0, submitUS: UInt64 = 0, encodedUS: UInt64 = 0, handedUS: UInt64 = 0) {
        self.captureUS = captureUS
        self.submitUS = submitUS
        self.encodedUS = encodedUS
        self.handedUS = handedUS
    }
}
