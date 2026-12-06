import Testing
@testable import GlassActCore

/// SendGovernor in isolation: the auto rate's growth / drain / severe rules,
/// the limit, the refill cap, bounded debt.
@Suite struct SendGovernorTests {
    typealias G = SendGovernor

    /// Baseline path delay 10 ms, then `queueUS` of STANDING queue: every
    /// sample in the current and previous short windows carries it.
    private func sample(_ g: inout SendGovernor, queueUS: UInt64, at nowUS: UInt64) {
        g.notePathDelay(10_000, nowUS: 1)
        let earlier = nowUS > G.recentWindowUS + 2 ? nowUS - G.recentWindowUS - 1 : 2
        g.notePathDelay(10_000 + queueUS, nowUS: earlier)
        g.notePathDelay(10_000 + queueUS, nowUS: nowUS)
    }

    @Test func jitterIsNotAQueue() {
        var g = SendGovernor()
        var rng = UInt64(7)
        var t: UInt64 = 0
        for _ in 0..<400 { // 20–80 ms uniform latency, one sample per 5 ms
            rng = rng &* 6_364_136_223_846_793_005 &+ 1
            t += 5_000
            g.notePathDelay(20_000 + (rng >> 33) % 60_000, nowUS: t)
        }
        #expect(g.queueDelayUS < G.queueHealthyUS, "jitter read as \(g.queueDelayUS) µs of queue")
    }

    @Test func lanStillReaches100MegabytesPerSecondInSlowStart() {
        var g = SendGovernor()
        g.start(roundTripUS: 10_000, nowUS: 10_000)
        #expect(g.autoRate == G.initialAutoRate)
        for step in 1...6 {
            let now = UInt64(step) * 200_000
            g.notePathDelay(10_000, nowUS: now)
            g.noteDeferred()
            g.adapt(nowUS: now, ceiling: G.maxAutoRate)
        }
        #expect(g.autoRate >= 100_000_000, "a LAN still climbs in 1.2 s")
    }

    @Test func highRTTBoundsTheInitialFlight() {
        var g = SendGovernor()
        g.start(roundTripUS: 700_000, nowUS: 700_000)
        #expect(g.autoRate < 50_000, "a long path starts with a small flight, not 16 Mbit/s")
        #expect(g.tokens >= g.admissionEstimate, "one RAW tile can ship immediately")
        #expect(g.tokens <= 37_500 / 2, "the burst is under half a second at 0.3 Mbit/s")
        g.refill(nowUS: 1_000_000, limit: .auto)
        g.refill(nowUS: 5_000_000, limit: .auto)
        #expect(g.tokens <= 37_500 / 2, "waiting for the first capture must not restore a LAN burst")
    }

    @Test func firstCongestedAckDoesNotDefineAHealthyPath() {
        var g = SendGovernor()
        g.start(roundTripUS: 175_000, nowUS: 175_000)
        let before = g.autoRate
        g.notePathDelay(700_000, nowUS: 1_000_000)
        g.noteDeferred()
        g.adapt(nowUS: 1_000_000, ceiling: G.maxAutoRate)
        #expect(g.queueDelayUS > G.queueSevereUS)
        #expect(g.autoRate < before && !g.slowStart, "the handshake predates this queue")
    }

    @Test func growthWaitsForTheLongPathsFeedback() {
        var g = SendGovernor()
        g.start(roundTripUS: 700_000, nowUS: 700_000)
        g.notePathDelay(700_000, nowUS: 1_400_000)
        g.noteDeferred()
        g.adapt(nowUS: 1_400_000, ceiling: G.maxAutoRate)
        let after = g.autoRate
        for now in stride(from: UInt64(1_600_000), through: 2_000_000, by: 200_000) {
            g.notePathDelay(700_000, nowUS: now)
            g.noteDeferred()
            g.adapt(nowUS: now, ceiling: G.maxAutoRate)
            #expect(g.autoRate == after, "do not grow several times within one RTT")
        }
        g.notePathDelay(700_000, nowUS: 2_100_000)
        g.noteDeferred()
        g.adapt(nowUS: 2_100_000, ceiling: G.maxAutoRate)
        #expect(g.autoRate > after, "a clean long path still probes upward")
    }

    @Test func aQuietGapExpiresOldCleanSamples() {
        var g = SendGovernor()
        g.notePathDelay(10_000, nowUS: 100_000)
        g.notePathDelay(510_000, nowUS: 1_000_000)
        g.noteDeferred()
        g.adapt(nowUS: 1_000_000, ceiling: G.maxAutoRate)
        #expect(g.queueDelayUS > G.queueSevereUS, "the clean sample is older than both recent windows")
        #expect(g.autoRate < G.initialAutoRate, "back off on the new queue instead of growing")
    }

    @Test func theBaselineCanStillLearnAHigherRTTRoute() {
        var g = SendGovernor()
        g.start(roundTripUS: 175_000, nowUS: 175_000)
        for step in 1...120 {
            g.notePathDelay(700_000, nowUS: 1_000_000 + UInt64(step) * 250_000)
        }
        #expect(g.queueDelayUS < G.queueHealthyUS, "pinning the baseline forever mistakes a route change for a queue")
    }

    @Test func backoffHoldsGrowthToo() {
        var g = SendGovernor()
        sample(&g, queueUS: 100_000, at: 1_000_000)
        g.noteDeferred() // the limit: a building queue is a backoff (app-limited, it would hold)
        g.adapt(nowUS: 1_000_000, ceiling: G.maxAutoRate)
        let after = g.autoRate
        #expect(after < G.initialAutoRate)
        g.notePathDelay(10_000, nowUS: 1_100_000)
        g.noteDeferred()
        g.adapt(nowUS: 1_100_000, ceiling: G.maxAutoRate)
        #expect(g.autoRate == after, "a clean ACK cannot immediately undo the cut")
        g.notePathDelay(10_000, nowUS: 1_500_000)
        g.noteDeferred()
        g.adapt(nowUS: 1_500_000, ceiling: G.maxAutoRate)
        #expect(g.autoRate > after)
    }

    @Test func autoGrowsOnlyWhileLimitingOnAnUnqueuedPath() {
        var g = SendGovernor()
        sample(&g, queueUS: 0, at: 100_000)
        g.adapt(nowUS: 100_000, ceiling: G.maxAutoRate)
        #expect(g.autoRate == G.initialAutoRate, "not limiting: hold")
        sample(&g, queueUS: 0, at: 300_000)
        g.noteDeferred()
        g.adapt(nowUS: 300_000, ceiling: G.maxAutoRate)
        #expect(g.autoRate == Int(Double(G.initialAutoRate) * G.slowStartFactor), "slow start doubles")
        sample(&g, queueUS: 0, at: 400_000)
        g.noteDeferred()
        g.adapt(nowUS: 400_000, ceiling: G.maxAutoRate)
        #expect(g.autoRate == Int(Double(G.initialAutoRate) * G.slowStartFactor),
                "one growth step per \(G.growthIntervalUS) µs — the queue sensor's lag")
        sample(&g, queueUS: 0, at: 600_000)
        g.noteDeferred()
        g.adapt(nowUS: 600_000, ceiling: 5_000_000)
        #expect(g.autoRate == 5_000_000, "never above the transport's pace")
    }

    @Test func slowStartEndsAtTheFirstBackoff() {
        var g = SendGovernor()
        var t: UInt64 = 0
        for _ in 0..<3 { // 2 → 4 → 8 → 16 MB/s
            t += G.growthIntervalUS
            sample(&g, queueUS: 0, at: t)
            g.noteDeferred()
            g.adapt(nowUS: t, ceiling: G.maxAutoRate)
        }
        #expect(g.autoRate == 16_000_000 && g.slowStart)
        t += G.growthIntervalUS
        sample(&g, queueUS: 100_000, at: t) // a building queue
        g.adapt(nowUS: t, ceiling: G.maxAutoRate)
        #expect(!g.slowStart)
        let after = g.autoRate
        t += G.baselineWindowUS * 3 // a fresh, clean path
        sample(&g, queueUS: 0, at: t)
        g.noteDeferred()
        g.adapt(nowUS: t, ceiling: G.maxAutoRate)
        #expect(g.autoRate == Int(Double(after) * G.growthFactor), "then ×1.25, not ×2")
    }

    @Test func aBuildingQueueDrainsToTheDeliveryRate() {
        var g = SendGovernor()
        var t: UInt64 = 0
        while g.autoRate < 40_000_000 { // climb first: limiting on a clean path
            t += 30_000
            sample(&g, queueUS: 0, at: t)
            g.noteDeferred()
            g.adapt(nowUS: t, ceiling: G.maxAutoRate)
        }
        for i in 0...16 { // the bottleneck delivers 20 MB/s
            g.noteDelivered(500_000, nowUS: t + UInt64(i) * 25_000)
        }
        let delivered = g.deliveryRate ?? 0
        #expect(abs(delivered - 20_000_000) < 1_000_000, "delivery rate \(delivered)")
        t += 500_000
        sample(&g, queueUS: 100_000, at: t)
        g.noteDeferred() // limiting: delivery is the bottleneck's rate, not ours
        g.adapt(nowUS: t, ceiling: G.maxAutoRate)
        #expect(g.autoRate == Int(Double(delivered) * G.drainFactor), "drains to 0.9 × delivered")
    }

    /// A quiet screen on a jittery path (#143): readings of a 60–200 ms
    /// queue arrive while the host sends almost nothing. The queue isn't
    /// ours, and cutting a rate we don't use only lowers the next burst's
    /// budget: the rate holds. (Cut ×0.9 per reading, it reached the floor.)
    @Test func aQueueWeArentFeedingHolds() {
        var g = SendGovernor()
        var t: UInt64 = 0
        for _ in 0..<600 { // 5 minutes, a 1 KB update and a 100 ms "queue" every half second
            t += 500_000
            g.noteDelivered(1_000, nowUS: t)
            sample(&g, queueUS: 100_000, at: t)
            g.adapt(nowUS: t, ceiling: G.maxAutoRate)
        }
        #expect(g.autoRate == G.initialAutoRate, "held at \(g.autoRate)")
        #expect(g.queueHolds > 0 && g.queueCuts == 0)
    }

    /// App-limited but sending enough to fill the path (at least half the
    /// rate delivered in the last second): a building queue may be ours,
    /// and it still backs off gently.
    @Test func aQueueWeAreFeedingStillBacksOff() {
        var g = SendGovernor()
        var t: UInt64 = 1_000_000
        for _ in 0..<40 { // 1.2 MB/s delivered for 1 s, rate 2 MB/s
            t += 25_000
            g.noteDelivered(30_000, nowUS: t)
        }
        sample(&g, queueUS: 100_000, at: t)
        g.adapt(nowUS: t, ceiling: G.maxAutoRate)
        #expect(g.autoRate == Int(Double(G.initialAutoRate) * G.drainFactor))
    }

    /// The delivery rate a backoff drains to is measured over the governor's
    /// limited stretch only. Here a minute of a quiet screen sits in the ring
    /// ahead of a burst: across it, delivery reads ~1 KB/s, and 0.9 × that
    /// is the floor (#143). Over the burst it reads the link.
    @Test func aBurstAfterIdleDrainsToItsOwnDelivery() {
        var g = SendGovernor()
        var t: UInt64 = 0
        for _ in 0..<60 { // a minute of 1 KB a second, no queue
            t += 1_000_000
            g.noteDelivered(1_000, nowUS: t)
            sample(&g, queueUS: 0, at: t)
            g.adapt(nowUS: t, ceiling: G.maxAutoRate)
        }
        // A burst: the governor is the limit, the link delivers 1.6 MB/s.
        for i in 1...12 {
            t += 25_000
            g.noteDelivered(40_000, nowUS: t)
            if i == 1 {
                sample(&g, queueUS: 0, at: t)
                g.noteDeferred()
                g.adapt(nowUS: t, ceiling: G.maxAutoRate) // the stretch starts
            }
        }
        sample(&g, queueUS: 100_000, at: t)
        g.noteDeferred()
        g.adapt(nowUS: t, ceiling: G.maxAutoRate)
        let expected = Int(Double(1_600_000) * G.drainFactor)
        #expect(abs(g.autoRate - expected) < 50_000, "drained to \(g.autoRate), want ~\(expected)")
    }

    /// A severe queue while app-limited halves; the delivered bound applies
    /// only to a limited stretch's reading.
    @Test func aSevereQueueWhileAppLimitedHalves() {
        var g = SendGovernor()
        var t: UInt64 = 0
        for _ in 0..<30 {
            t += 1_000_000
            g.noteDelivered(1_000, nowUS: t)
        }
        sample(&g, queueUS: 300_000, at: t)
        g.adapt(nowUS: t, ceiling: G.maxAutoRate)
        #expect(g.autoRate == G.initialAutoRate / 2)
    }

    @Test func severeQueueHalvesOncePerHoldAndTheFloorHolds() {
        var g = SendGovernor()
        sample(&g, queueUS: 500_000, at: 1_000_000)
        g.adapt(nowUS: 1_000_000, ceiling: G.maxAutoRate)
        #expect(g.autoRate == G.initialAutoRate / 2)
        sample(&g, queueUS: 500_000, at: 1_100_000)
        g.adapt(nowUS: 1_100_000, ceiling: G.maxAutoRate)
        #expect(g.autoRate == G.initialAutoRate / 2, "held: the queue it just cut for is still draining")
        var t: UInt64 = 1_100_000
        for _ in 0..<60 {
            t += 100_000
            sample(&g, queueUS: 500_000, at: t)
            g.adapt(nowUS: t, ceiling: G.maxAutoRate)
        }
        #expect(g.autoRate == G.minAutoRate, "down to the 256 kbps floor, no lower")
    }

    /// Once a deep queue outlasts the timeout, every batch "times out":
    /// loss is the signal left. Only batches sent after the last cut count.
    @Test func timeoutLossCutsOncePerFreshBatch() {
        var g = SendGovernor()
        g.noteTimeout(datagrams: 20, lost: 18, sentUS: 50_000, nowUS: 100_000)
        g.adapt(nowUS: 100_000, ceiling: G.maxAutoRate)
        #expect(g.autoRate == G.initialAutoRate / 2 && g.lossCuts == 1)
        // Sent BEFORE that cut: describes the old rate — ignored.
        g.noteTimeout(datagrams: 20, lost: 18, sentUS: 90_000, nowUS: 700_000)
        g.adapt(nowUS: 700_000, ceiling: G.maxAutoRate)
        #expect(g.lossCuts == 1)
        // Small or mostly-delivered batches aren't loss events.
        g.noteTimeout(datagrams: 4, lost: 4, sentUS: 800_000, nowUS: 1_400_000)
        g.noteTimeout(datagrams: 20, lost: 5, sentUS: 800_000, nowUS: 1_400_000)
        g.adapt(nowUS: 1_400_000, ceiling: G.maxAutoRate)
        #expect(g.lossCuts == 1)
        // No growth for a second after a loss event.
        sample(&g, queueUS: 0, at: 1_500_000)
        g.noteDeferred()
        g.adapt(nowUS: 1_500_000, ceiling: G.maxAutoRate)
        #expect(g.autoRate == G.initialAutoRate / 2)
    }

    @Test func encodeOverloadShrinksToTheOldBaseButNoFurther() {
        var g = SendGovernor(fastLinkStart: true) // starts above the 2.8 MB/s base
        for _ in 0..<8 { g.noteEncode(durationUS: 15_000, intervalUS: 16_000) } // ~94 % duty
        var t: UInt64 = 0
        for _ in 0..<40 {
            t += 30_000
            g.adapt(nowUS: t, ceiling: G.maxAutoRate) // no path sample needed
        }
        #expect(g.autoRate == G.encodeBoundFloor)
    }

    @Test func midDutyBlocksGrowthLowDutyAllowsIt() {
        var g = SendGovernor()
        for _ in 0..<16 { g.noteEncode(durationUS: 10_000, intervalUS: 16_000) } // ~62 %
        sample(&g, queueUS: 0, at: 300_000)
        g.noteDeferred()
        g.adapt(nowUS: 300_000, ceiling: G.maxAutoRate)
        #expect(g.autoRate == G.initialAutoRate, "no headroom: hold")
        for _ in 0..<32 { g.noteEncode(durationUS: 2_000, intervalUS: 16_000) } // ~12 %
        sample(&g, queueUS: 0, at: 700_000)
        g.noteDeferred()
        g.adapt(nowUS: 700_000, ceiling: G.maxAutoRate)
        #expect(g.autoRate > G.initialAutoRate, "headroom: grow")
    }

    @Test func limitCapsTheAutoRate() {
        let g = SendGovernor(fastLinkStart: true) // 8.4 MB/s: above the 25 Mbit cap
        #expect(g.rate(.auto) == G.fastStartRate)
        #expect(g.rate(.megabits(25)) == 3_125_000)
        #expect(g.rate(.capped(bytesPerSecond: 100_000_000)) == G.fastStartRate, "a cap is a ceiling, not a target")
    }

    /// The bucket is a quarter-second of the rate: idle time never banks a
    /// burst the link can't take (16 MB at 2 Mbps would be a minute of
    /// queue).
    @Test func bucketIsAQuarterSecondOfTheRate() {
        var g = SendGovernor()
        #expect(g.tokens == Int(Double(G.initialAutoRate) * G.bucketSeconds))
        g.settle(batchBytes: g.tokens, tilesSent: 1)
        #expect(g.tokens == 0)
        g.refill(nowUS: 1_000_000, limit: .auto)
        g.refill(nowUS: 11_000_000, limit: .auto) // 10 s idle
        #expect(g.tokens == g.bucketCapacity(.auto))
        #expect(g.bucketCapacity(.auto) == 500_000)
        for i in 0..<60 { // severe queue → floor rate → floor bucket
            sample(&g, queueUS: 500_000, at: 20_000_000 + UInt64(i) * 500_000)
            g.adapt(nowUS: 20_000_000 + UInt64(i) * 500_000, ceiling: G.maxAutoRate)
        }
        #expect(g.bucketCapacity(.auto) == G.minBucket)
    }

    @Test func refillIsCappedAtTwoSecondsAndTheBucket() {
        var g = SendGovernor(fastLinkStart: true) // the fixed 16 MB bucket
        g.settle(batchBytes: G.bucketCap, tilesSent: 1) // drain
        #expect(g.tokens == 0)
        let limit = RateLimit.megabits(25)
        g.refill(nowUS: 1_000_000, limit: limit)          // first call only anchors
        #expect(g.tokens == 0)
        g.refill(nowUS: 11_000_000, limit: limit)         // 10 s idle → at most 2 s of refill
        #expect(g.tokens == 2 * 3_125_000)
        for t in 2...20 { g.refill(nowUS: 11_000_000 + UInt64(t) * 2_000_000, limit: limit) }
        #expect(g.tokens == G.bucketCap)
    }

    @Test func debtIsBoundedAndTheEstimateLearns() {
        var g = SendGovernor()
        g.settle(batchBytes: 10 * G.bucketCap, tilesSent: 0)
        #expect(g.tokens == -G.bucketCap, "debt is bounded")
        let before = g.admissionEstimate
        for _ in 0..<50 { g.settle(batchBytes: 1_000 * 100, tilesSent: 1_000) } // 100 B per tile
        #expect(g.admissionEstimate < before && g.admissionEstimate >= 256, "estimate tracks reality, floored")
    }

    // MARK: Queue evidence (Wave 1b)

    /// A sample that can't show a queue we're feeding (its datagram left
    /// before the path was proven awake) neither cuts nor grows when it reads
    /// 20–400 ms over the baseline: a dozing radio's wake reads just so. It
    /// still reads a clean path, and past `idleQueueSevereUS` a queue.
    @Test func unprovenSamplesNeitherCutNorGrow() {
        var g = SendGovernor()
        var t: UInt64 = 0
        for _ in 0..<8 { t += 25_000; g.notePathDelay(10_000, nowUS: t) } // baseline 10 ms
        let rate = g.autoRate
        // A still desktop's changes, each onto a dozing radio: 60–130 ms wakes.
        for k in 0..<40 {
            t += 500_000
            g.noteDeferred()
            g.notePathDelay(10_000 + UInt64(60_000 + (k % 8) * 10_000), nowUS: t, evidence: false)
            g.adapt(nowUS: t, ceiling: G.maxAutoRate)
        }
        #expect(g.autoRate == rate, "wakes moved the rate: \(rate) → \(g.autoRate)")
        #expect(g.queueCuts == 0 && g.idleSamplesIgnored == 40)
        // The same readings as evidence cut it.
        var h = SendGovernor()
        t = 0
        for _ in 0..<8 { t += 25_000; h.notePathDelay(10_000, nowUS: t) }
        for _ in 0..<4 {
            t += 500_000
            h.noteDeferred()
            h.notePathDelay(10_000 + 100_000, nowUS: t)
            h.adapt(nowUS: t, ceiling: G.maxAutoRate)
        }
        #expect(h.queueCuts > 0)
        // Unproven but clean: counts. Unproven past 400 ms: a queue.
        var c = SendGovernor()
        t = 0
        for _ in 0..<8 { t += 25_000; c.notePathDelay(10_000, nowUS: t) }
        c.notePathDelay(12_000, nowUS: t + 25_000, evidence: false)
        c.notePathDelay(10_000 + G.idleQueueSevereUS + 50_000, nowUS: t + 50_000, evidence: false)
        #expect(c.idleSamplesIgnored == 0)
        #expect(c.queueDelayUS == 0, "the window's minimum is the clean one")
    }

    /// An ignored sample that trailed a counted one of its busy stretch holds
    /// slow start too: dropping only the readings that show a queue would
    /// leave the clean ones, and slow start doubled into the first flight's
    /// queue on them (a 175 ms path's first flight 0.53 → 1.33 s). One at a
    /// stretch's head is a wake, and doesn't: holding on those kept a LAN in
    /// power save at 4 MB/s through a session of typing.
    @Test func anUnprovenQueueHoldsGrowth() {
        func grows(trailing: Bool) -> Bool {
            var g = SendGovernor()
            var t: UInt64 = 0
            for _ in 0..<8 { t += 25_000; g.notePathDelay(10_000, nowUS: t) }
            let rate = g.autoRate
            t += 25_000
            g.notePathDelay(10_000, nowUS: t, evidence: false)               // clean, counted
            g.notePathDelay(10_000 + 80_000, nowUS: t + 1, evidence: false,  // ignored, in the window
                            trailing: trailing)
            g.noteDeferred()
            g.adapt(nowUS: t + 300_000, ceiling: G.maxAutoRate)
            #expect(g.idleSamplesIgnored == 1)
            return g.autoRate > rate
        }
        #expect(!grows(trailing: true), "grew past a queue building behind a clean head")
        #expect(grows(trailing: false), "a wake at a stretch's head held slow start")
    }

    /// The awake spread an unproven sample is judged against is the proven
    /// samples' of the last 2–4 s by the clock, not by the last proven one:
    /// after 20 s without one, a 150 ms reading from the last busy spell let
    /// every wake count as a queue.
    @Test func theAwakeSpreadAgesWithTime() {
        var g = SendGovernor()
        var t: UInt64 = 0
        for _ in 0..<8 { t += 25_000; g.notePathDelay(10_000, nowUS: t) }  // baseline 10 ms
        t += 25_000
        g.notePathDelay(10_000 + 150_000, nowUS: t)                          // a proven 150 ms queue
        let soon = g.notePathDelay(10_000 + 120_000, nowUS: t + 1_000_000, evidence: false)
        #expect(soon, "within the spread a second later: counts")
        let later = g.notePathDelay(10_000 + 120_000, nowUS: t + 5_000_000, evidence: false)
        #expect(!later, "5 s later the spread is gone: a wake")
        #expect(g.idleSamplesIgnored == 1)
    }

    /// A building reading while the link carried the whole rate (no loss) is
    /// no reason to cut: it holds.
    @Test func aBuildingQueueTheLinkCarriedHolds() {
        var g = SendGovernor(fastLinkStart: true) // 8.4 MB/s
        var t: UInt64 = 1_000_000
        g.notePathDelay(10_000, nowUS: t)
        // The governor limits and the link delivers 12 MB/s: a delivery
        // reading (≥ 100 ms of it) before the queue shows.
        for _ in 0..<6 {
            t += 25_000
            g.noteDelivered(300_000, nowUS: t)
            g.noteDeferred()
            g.notePathDelay(10_000, nowUS: t)
            g.adapt(nowUS: t, ceiling: G.fastStartRate) // held at 8.4 MB/s
        }
        let rate = g.autoRate
        for _ in 0..<30 { // an 80 ms queue while it still carries 12 MB/s
            t += 25_000
            g.noteDelivered(300_000, nowUS: t)
            g.noteDeferred()
            g.notePathDelay(10_000 + 80_000, nowUS: t)
            g.adapt(nowUS: t, ceiling: G.fastStartRate) // held at 8.4 MB/s
        }
        #expect(rate * 10 < 12_000_000 * 9, "the setup: \(rate) under 0.9 × delivery")
        #expect(g.queueCuts == 0 && g.queueHolds > 0, "cuts \(g.queueCuts), holds \(g.queueHolds)")
        #expect(g.autoRate == rate)
    }

    /// The standing queue the video controller may read (`standingQueue`):
    /// only a window of at least four samples spanning 150 ms, and only while
    /// its newest sample is two windows old at most by the caller's clock.
    @Test func theStandingQueueIsAReadingOnlyWhilePopulatedAndCurrent() {
        var g = SendGovernor()
        g.notePathDelay(10_000, nowUS: 1_000_000)
        #expect(g.standingQueue(nowUS: 1_000_000) == nil, "one sample is no minimum")
        for k in 1...5 { g.notePathDelay(10_000, nowUS: 1_000_000 + UInt64(k) * 40_000) }
        let reading = g.standingQueue(nowUS: 1_200_000)
        #expect(reading?.sampledAtUS == 1_200_000 && reading?.queueUS == 0)
        #expect(g.standingQueue(nowUS: 1_200_000 + 2 * G.recentWindowUS + 1) == nil, "stale by the tick's clock")
    }

    /// The stack's datagram share caps the rate, not the governor's own
    /// estimate: while video sends, tiles get their quarter; once it goes
    /// quiet, the rate is the estimate again at once, not regrown from the
    /// quarter ×1.25 a step for the dissolve's repaint. Under the share no
    /// deferral is a reading of the estimate, so it doesn't grow; a queue
    /// still cuts what was being sent.
    @Test func theStackShareCapsTheRateNotTheEstimate() {
        var g = SendGovernor()
        var t: UInt64 = 0
        for _ in 0..<8 { t += 25_000; g.notePathDelay(10_000, nowUS: t) }
        let estimate = g.autoRate
        g.shareCeiling = estimate / 4
        #expect(g.rate(.auto) == estimate / 4)
        for _ in 0..<10 { // deferring under the share, clean path: no growth
            t += 250_000
            g.noteDeferred()
            g.notePathDelay(10_000, nowUS: t)
            g.adapt(nowUS: t, ceiling: G.maxAutoRate)
        }
        #expect(g.autoRate == estimate, "grew under the share: \(estimate) → \(g.autoRate)")
        g.shareCeiling = .max // video went quiet
        #expect(g.rate(.auto) == estimate)
        g.shareCeiling = 1_000 // a stack before its first estimate
        #expect(g.rate(.auto) == G.minAutoRate, "never under the floor")
        // A building queue while the share binds cuts what was sent.
        var h = SendGovernor()
        t = 0
        for _ in 0..<8 { t += 25_000; h.notePathDelay(10_000, nowUS: t) }
        h.shareCeiling = h.autoRate / 4
        let sent = h.rate(.auto)
        t += 1_000_000 // (past both recent windows: the clean samples expire)
        for _ in 0..<4 { t += 25_000; h.notePathDelay(10_000 + 100_000, nowUS: t) }
        h.noteDeferred()
        h.adapt(nowUS: t, ceiling: G.maxAutoRate)
        #expect(h.queueCuts == 1 && h.autoRate <= sent, "\(h.autoRate) after a cut from \(sent)")
    }

    /// A long handshake round trip starts the governor at 32 KB a round
    /// trip; a path sample showing the path is short lifts it to the usual
    /// start (both radios in power save: each handshake round trip carried
    /// a wake, ~200 ms on a 37 ms path).
    @Test func aShortSampleLiftsAHighRTTStart() {
        var g = SendGovernor()
        g.start(roundTripUS: 200_000, nowUS: 1_000_000)
        #expect(g.autoRate == 160_000)
        g.notePathDelay(180_000, nowUS: 1_200_000)
        #expect(g.autoRate == 160_000, "still long")
        g.notePathDelay(40_000, nowUS: 1_300_000)
        #expect(g.autoRate == G.initialAutoRate)
        // A real long path never sees a short sample: it keeps the start.
        var p = SendGovernor()
        p.start(roundTripUS: 700_000, nowUS: 1_000_000)
        for k in 1...20 { p.notePathDelay(700_000 + UInt64(k) * 1_000, nowUS: 1_000_000 + UInt64(k) * 50_000) }
        #expect(p.autoRate == G.initialWindowBytes * 1_000_000 / 700_000)
    }

    /// Moving the stack's pacing rate into `shareCeiling` (rather than
    /// `governorCeiling`) caps sends while the stack dips, keeps `slowStart`
    /// from doubling past it, and releases immediately to `autoRate` once the
    /// stack climbs back (live R4: cold-start / post-video `qbw` dips no longer
    /// crush `autoRate` down to 1.4 MB/s for subsequent page swaps).
    @Test func aTransientStackDipThroughShareCeilingDoesNotCrushAutoRate() {
        var g = SendGovernor()
        var t: UInt64 = 0
        for _ in 0..<8 { t += 25_000; g.notePathDelay(10_000, nowUS: t) }
        // Grow autoRate past 8 MB/s on a clean link.
        for _ in 0..<8 {
            t += 250_000
            g.noteDeferred()
            g.notePathDelay(10_000, nowUS: t)
            g.adapt(nowUS: t, ceiling: G.maxAutoRate)
        }
        let peak = g.autoRate
        #expect(peak >= 8_000_000, "expected >= 8 MB/s, got \(peak)")
        // Stack dips to 1.4 MB/s for 2 s with clean path: effective rate obeys 1.4 MB/s,
        // autoRate is preserved intact.
        g.shareCeiling = 1_400_000
        #expect(g.rate(.auto) == 1_400_000)
        for _ in 0..<8 {
            t += 250_000
            g.noteDeferred()
            g.notePathDelay(10_000, nowUS: t)
            g.adapt(nowUS: t, ceiling: G.maxAutoRate)
        }
        #expect(g.autoRate == peak, "dip crushed autoRate: \(peak) → \(g.autoRate)")
        // Stack climbs back to 11 MB/s: effective rate recovers immediately.
        g.shareCeiling = 11_000_000
        #expect(g.rate(.auto) == min(peak, 11_000_000))
    }

    /// After an early hiccup exits slowStart, a clean path well below a proven
    /// stack `shareCeiling` doubles back up after `fastCatchUpQuietUS` instead
    /// of crawling at 1.25× per burst, while staying bounded by `shareCeiling`.
    @Test func fastCatchUpTowardProvenStackShareAfterQuietStretch() {
        var g = SendGovernor()
        var t: UInt64 = 0
        for _ in 0..<8 { t += 25_000; g.notePathDelay(10_000, nowUS: t) }
        // Trigger a single queue cut to exit slowStart.
        t += 500_000
        g.noteDeferred()
        g.notePathDelay(90_000, nowUS: t)
        g.notePathDelay(90_000, nowUS: t + 25_000)
        g.adapt(nowUS: t + 25_000, ceiling: G.maxAutoRate)
        #expect(!g.slowStart, "setup: slowStart exited")
        let afterCut = g.autoRate
        // Wait past fastCatchUpQuietUS with a clean path and a proven 30 MB/s stack share.
        g.shareCeiling = 30_000_000
        t += G.fastCatchUpQuietUS + 500_000
        for _ in 0..<4 {
            t += 250_000
            g.notePathDelay(10_000, nowUS: t)
        }
        g.noteDeferred()
        g.adapt(nowUS: t, ceiling: G.maxAutoRate)
        #expect(g.autoRate == min(afterCut * 2, 30_000_000),
                "expected fast 2× catch-up toward shareCap: \(afterCut) → \(g.autoRate)")
    }
}
