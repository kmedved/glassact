import Testing
@testable import GlassActCore
import GlassActTestSupport

/// §4.9 resolution rung: which seconds of evidence add up to "constrained".
/// The video rule runs against the real `VideoRateController` over a
/// simulated link, as the engine wires them: only a window in which video
/// stayed backlogged is evidence about the link.
@Suite struct ScalePressureTests {
    static let severe: UInt64 = 700_000
    static let capture = 2900 * 1572 // a laptop Viewer's window

    /// Video at `offered` B/s into a link draining `link` B/s (60 Hz frames,
    /// submitted only when the gate allows), evaluated once a second.
    final class Rig {
        var c = VideoRateController()
        var p = ScalePressure()
        var backlog = 0
        var now: UInt64 = 1_000_000
        var second = 0
        let pixels: Int
        init(pixels: Int = ScalePressureTests.capture) { self.pixels = pixels }

        /// The second (counting from the rig's start) it fired, or nil.
        @discardableResult
        func run(seconds: Int, offered: Int, link: Int, frameBytes: Int = 20_000,
                 queueUS: UInt64 = 0) -> Int? {
            var credit = 0
            var fired: Int?
            for _ in 0..<seconds {
                for _ in 0..<60 {
                    now += 16_667
                    backlog = max(0, backlog - link / 60)
                    c.observe(nowUS: now, backlogBytes: backlog, networkQueueUS: queueUS)
                    credit += offered / 60
                    if credit >= frameBytes {
                        credit -= frameBytes
                        if c.allowsFrame(backlogBytes: backlog) {
                            backlog += frameBytes
                            c.noteHanded(frameBytes)
                        }
                    }
                }
                second += 1
                if p.noteSecond(ackSampleUS: 0, ackDelayUS: 0, severeAckDelayUS: ScalePressureTests.severe,
                                videoLinkMeasurements: c.linkMeasurements, videoRateBytesPerSecond: c.rate,
                                videoLastDrainBytesPerSecond: c.lastLinkDrain, pixels: pixels) {
                    fired = second
                }
            }
            return fired
        }
    }

    /// The viewer's reports: a link whose queued spans carry 0.3 Mbit/s (an
    /// airport lounge) fires after `thinVideoSeconds` of readings, even with
    /// no video backlog measurement at all; seconds without a reading hold
    /// the streak, and a roomy reading resets it.
    @Test func aThinReportedLinkFires() {
        var readings = 0
        func second(_ p: inout ScalePressure, capacity: Int) -> Bool {
            readings += 1 // a fresh queued span every second
            return p.noteSecond(ackSampleUS: 0, ackDelayUS: 0, severeAckDelayUS: Self.severe,
                                videoLinkMeasurements: 0, videoRateBytesPerSecond: 0, videoLastDrainBytesPerSecond: 0,
                                linkCapacityBytesPerSecond: capacity, linkCapacityReadings: readings,
                                pixels: Self.capture)
        }
        let thin = 300_000 / 8, roomy = 20_000_000 / 8
        var p = ScalePressure()
        let fired = (0..<ScalePressure.thinVideoSeconds).map { _ in second(&p, capacity: thin) }
        #expect(fired == Array(repeating: false, count: ScalePressure.thinVideoSeconds - 1) + [true])

        var q = ScalePressure()
        for _ in 0..<(ScalePressure.thinVideoSeconds - 1) { _ = second(&q, capacity: thin) }
        _ = second(&q, capacity: 0) // no reading: holds
        let completed = second(&q, capacity: thin)
        #expect(completed, "the held streak completes")

        var r = ScalePressure()
        for _ in 0..<(ScalePressure.thinVideoSeconds - 1) { _ = second(&r, capacity: thin) }
        _ = second(&r, capacity: roomy) // resets
        let afterReset = second(&r, capacity: thin)
        #expect(!afterReset)
    }

    /// The capacity is a maximum over ~10 s, so it stands for seconds after
    /// the one queued span that set it: only a second with a fresh queued
    /// span counts (live, one Wi-Fi stall's span counted 5 s in a row and
    /// halved a LAN's capture 6–8 s in). Seconds without one hold the streak,
    /// as the video rule's do; a link that keeps reading thin still fires.
    @Test func aThinLinkCountsOnlyFreshReadings() {
        var p = ScalePressure()
        var fired = false
        for _ in 0..<12 { // one queued span, read for the 10 s it stands
            fired = p.noteSecond(ackSampleUS: 0, ackDelayUS: 0, severeAckDelayUS: Self.severe,
                                 videoLinkMeasurements: 0, videoRateBytesPerSecond: 0,
                                 videoLastDrainBytesPerSecond: 0, linkCapacityBytesPerSecond: 2_600_000 / 8,
                                 linkCapacityReadings: 1, pixels: Self.capture) || fired
        }
        #expect(!fired, "one queued span counted for every second it stood")
        var readings = 1
        var at: Int?
        for s in 1...10 where at == nil {
            readings += 1
            if p.noteSecond(ackSampleUS: 0, ackDelayUS: 0, severeAckDelayUS: Self.severe,
                            videoLinkMeasurements: 0, videoRateBytesPerSecond: 0, videoLastDrainBytesPerSecond: 0,
                            linkCapacityBytesPerSecond: 2_600_000 / 8, linkCapacityReadings: readings,
                            pixels: Self.capture) { at = s }
        }
        #expect(at == ScalePressure.thinVideoSeconds - 1, "fresh thin readings: fired at \(at.map { "\($0) s" } ?? "never") (the first one counted already)")
    }

    /// Isolated stalls over a long session: each leaves one fresh thin
    /// reading, then the window empties (no queued span for 10 s) before the
    /// next. The streak ends with its evidence; five such stalls never add up
    /// to a halving. Readings that keep coming still fire.
    @Test func isolatedStallsDontAddUp() {
        var p = ScalePressure()
        var readings = 0
        var fired = false
        for _ in 0..<8 { // one stall a minute
            readings += 1
            fired = p.noteSecond(ackSampleUS: 0, ackDelayUS: 0, severeAckDelayUS: Self.severe,
                                 videoLinkMeasurements: 0, videoRateBytesPerSecond: 0,
                                 videoLastDrainBytesPerSecond: 0, linkCapacityBytesPerSecond: 2_600_000 / 8,
                                 linkCapacityReadings: readings, pixels: Self.capture) || fired
            for s in 1..<60 { // its span stands ~10 s, then no reading
                fired = p.noteSecond(ackSampleUS: 0, ackDelayUS: 0, severeAckDelayUS: Self.severe,
                                     videoLinkMeasurements: 0, videoRateBytesPerSecond: 0,
                                     videoLastDrainBytesPerSecond: 0,
                                     linkCapacityBytesPerSecond: s < 10 ? 2_600_000 / 8 : 0,
                                     linkCapacityReadings: readings, pixels: Self.capture) || fired
            }
        }
        #expect(!fired, "isolated stalls' readings added up to a halving")
    }

    /// An engine rebuilt in session carries the link estimate, and with it
    /// the old engine's queued spans: seeded with their count, the new rung
    /// counts only spans that arrive after the rebuild.
    @Test func aRebuiltEngineDoesntRecountCarriedReadings() {
        var p = ScalePressure()
        p.seedLinkReadings(7)
        var readings = 7
        var at: Int?
        for s in 1...10 where at == nil {
            if s > 1 { readings += 1 } // the first second: only the carried spans
            if p.noteSecond(ackSampleUS: 0, ackDelayUS: 0, severeAckDelayUS: Self.severe,
                            videoLinkMeasurements: 0, videoRateBytesPerSecond: 0, videoLastDrainBytesPerSecond: 0,
                            linkCapacityBytesPerSecond: 2_600_000 / 8, linkCapacityReadings: readings,
                            pixels: Self.capture) { at = s }
        }
        #expect(at == ScalePressure.thinVideoSeconds + 1, "fired at \(at.map { "\($0) s" } ?? "never"): the carried spans counted")
    }

    /// The engine, with one queued span (a stall's: data waited, little
    /// arrived) and then a quiet path for 10 s: the span's reading stands in
    /// `recentCapacity` all that time, but it is one reading.
    @Test func oneQueuedSpanIsOneReading() {
        let (host, _) = makeRunningHost(width: 256, height: 192) // bar: 37 kbit/s
        var fired = false
        host.onScalePressureConstrained = { fired = true }
        var bytes: UInt64 = 0, t: UInt64 = 1_000_000
        for i in 0..<(12 * 4) {
            t += 250_000
            bytes += 10_000 / 8 / 4 // 10 kbit/s, under the bar
            host.linkEstimate.noteReceived(bytes: bytes, viewerTUS: t, nowUS: t, queued: i < 5)
            host.tick(nowUS: t)
        }
        #expect(host.linkEstimate.queuedSamples <= 2)
        #expect(!fired, "\(host.scaleReason)")
    }

    /// What the engine hands the rule: a stall right after a fast stretch
    /// (data queued, almost nothing arriving) isn't a thin link, because the
    /// link just delivered more; a link that stays thin still reads thin.
    @Test func aStallAfterAFastStretchIsntThin() {
        func evidence(fast: Bool) -> Int {
            let (host, _) = makeRunningHost(width: 256, height: 192)
            var bytes: UInt64 = 0, t: UInt64 = 0
            func report(_ add: UInt64, queued: Bool) {
                t += 250_000
                bytes += add
                host.linkEstimate.noteReceived(bytes: bytes, viewerTUS: t, nowUS: t, queued: queued)
            }
            if fast {
                for _ in 0..<32 { report(5_400_000 / 8 / 4, queued: false) } // 8 s at 5.4 Mbit/s
                for _ in 0..<20 { report(100, queued: true) }                // a 5 s stall
            } else {
                for _ in 0..<52 { report(300_000 / 8 / 4, queued: true) }    // 13 s at 0.3 Mbit/s
            }
            return host.thinLinkEvidence(nowUS: t)
        }
        #expect(evidence(fast: true) * 8 >= 5_000_000, "the link just delivered 5.4 Mbit/s")
        #expect(evidence(fast: false) * 8 < 400_000, "a link that stays thin")
    }

    /// Back up the rung (`ScaleRecovery`): after the hold, 30 seconds in
    /// which the path wasn't queued and the link's capacity was unmeasured
    /// or room for the full capture. A queued second, or a capacity short
    /// of room, restarts the count.
    @Test func theFullCaptureIsTriedAgainAfterTheHold() {
        let full = Self.capture // 2900×1572: thin under 3.4 Mbit/s, room at 6.8
        let roomy = 7_000_000 / 8, short = 2_000_000 / 8
        // A quiet screen that never queued (no capacity reading): the hold
        // sets the time.
        var r = ScaleRecovery(fullPixels: full, holdUS: 60_000_000)
        var fired: Int?
        for s in 1...90 where fired == nil {
            if r.noteSecond(nowUS: UInt64(s) * 1_000_000, linkCapacityBytesPerSecond: 0, queued: false) { fired = s }
        }
        #expect(fired == 61, "the hold, not the 30 s, set the time: \(String(describing: fired))")

        var t: UInt64 = 0
        func run(_ r: inout ScaleRecovery, _ capacity: Int, queued: Bool = false) -> Bool {
            t += 1_000_000
            return r.noteSecond(nowUS: t, linkCapacityBytesPerSecond: capacity, queued: queued)
        }
        for (name, capacity, queued) in [("queued", 0, true), ("short of room", short, false)] {
            var q = ScaleRecovery(fullPixels: full, holdUS: 0)
            for _ in 0..<29 { _ = run(&q, roomy) }
            _ = run(&q, capacity, queued: queued) // starts over
            var early = false
            for _ in 0..<29 { early = early || run(&q, 0) }
            #expect(!early, "a second \(name) restarts the 30")
            #expect(run(&q, 0))
        }

        // Plane Wi-Fi: every reading short of room, so it never tries.
        var plane = ScaleRecovery(fullPixels: full, holdUS: 0)
        var tried = false
        for _ in 0..<300 { tried = tried || run(&plane, short) }
        #expect(!tried)
    }

    /// The engine reports it once, from the viewer's reports.
    @Test func theEngineTriesTheFullCaptureAgain() {
        let (host, _) = makeRunningHost(width: 256, height: 192)
        var reports = 0
        host.onLinkRoomForFullResolution = { reports += 1 }
        host.armScaleRecovery(fullPixels: Self.capture, holdUS: 5_000_000)
        var bytes: UInt64 = 0, t: UInt64 = 1_000_000
        for _ in 0..<(45 * 4) { // 45 s of a quiet 0.5 Mbit/s, 250 ms reports, no queue
            t += 250_000
            bytes += 500_000 / 8 / 4
            host.linkEstimate.noteReceived(bytes: bytes, viewerTUS: t, nowUS: t, queued: false)
            host.tick(nowUS: t)
        }
        #expect(reports == 1)
        #expect(host.scaleReason.contains("capacity unmeasured"), "\(host.scaleReason)")
    }

    /// A pause or a resume starts every rule over: thin seconds from before
    /// it don't add up with seconds after it (#144: a streak held through
    /// minutes of pause completed three seconds after the resume).
    @Test func aRestartStartsEveryRuleOver() {
        var sample: UInt64 = 0, video = 0
        func second(_ p: inout ScalePressure) -> Bool {
            sample += 1
            video += 1
            return p.noteSecond(ackSampleUS: sample, ackDelayUS: 900_000, severeAckDelayUS: Self.severe,
                                videoLinkMeasurements: video, videoRateBytesPerSecond: 30_000,
                                videoLastDrainBytesPerSecond: 30_000, linkCapacityBytesPerSecond: 300_000 / 8,
                                linkCapacityReadings: video, pixels: Self.capture)
        }
        var p = ScalePressure()
        for _ in 0..<(ScalePressure.thinVideoSeconds - 1) { #expect(!second(&p)) }
        p.restart()
        for _ in 0..<(ScalePressure.thinVideoSeconds - 1) { #expect(!second(&p), "the count started over") }
        #expect(second(&p))
    }

    /// The engine: while the viewer is paused, thin readings aren't
    /// evaluated; after the resume the rule needs its full count again.
    @Test func aPausedViewerIsntEvidence() {
        let h = Harness(width: 256, height: 192)
        var fired: UInt64?
        h.host.onScalePressureConstrained = { fired = h.now }
        var bytes: UInt64 = 0, viewerT: UInt64 = 0
        func thinSeconds(_ n: Int) {
            for _ in 0..<(n * 4) { // 20 kbit/s (the bar at 256×192 is 37), queued, 250 ms reports
                viewerT += 250_000
                bytes += 20_000 / 8 / 4
                h.host.linkEstimate.noteReceived(bytes: bytes, viewerTUS: viewerT, nowUS: h.now, queued: true)
                h.run(untilUS: h.now + 250_000)
            }
        }
        thinSeconds(ScalePressure.thinVideoSeconds - 2)
        #expect(fired == nil)
        h.viewer.setContentPaused(true)
        h.run(untilUS: h.now + 100_000)
        #expect(h.host.contentPaused)
        thinSeconds(30)
        #expect(fired == nil, "paused seconds aren't evaluated")
        h.viewer.setContentPaused(false)
        h.run(untilUS: h.now + 100_000)
        let resumed = h.now
        thinSeconds(ScalePressure.thinVideoSeconds + 2)
        #expect(fired.map { $0 - resumed >= UInt64(ScalePressure.thinVideoSeconds - 1) * 1_000_000 } == true,
                "the resume starts the count over: \(fired.map { "\($0 - resumed) µs after it" } ?? "never")")
    }

    /// The log says which evidence moved the rung.
    @Test func itSaysWhichRuleFired() {
        var p = ScalePressure()
        for s in 0..<ScalePressure.thinVideoSeconds {
            _ = p.noteSecond(ackSampleUS: 0, ackDelayUS: 0, severeAckDelayUS: Self.severe,
                             videoLinkMeasurements: 0, videoRateBytesPerSecond: 0, videoLastDrainBytesPerSecond: 0,
                             linkCapacityBytesPerSecond: 300_000 / 8, linkCapacityReadings: s + 1, pixels: Self.capture)
        }
        #expect(p.constrained && p.firedBy == .thinLink)
    }

    /// A link that queued at 2 Mbit/s in the last minute stays halved.
    @Test func theEngineKeepsAThinLinkHalved() {
        let (host, _) = makeRunningHost(width: 256, height: 192)
        var reports = 0
        host.onLinkRoomForFullResolution = { reports += 1 }
        host.armScaleRecovery(fullPixels: Self.capture, holdUS: 5_000_000)
        var bytes: UInt64 = 0, t: UInt64 = 1_000_000
        for i in 0..<(90 * 4) { // a 2 s queued burst at 2 Mbit/s every 20 s
            t += 250_000
            let burst = i % 80 < 8
            bytes += (burst ? 2_000_000 : 200_000) / 8 / 4
            host.linkEstimate.noteReceived(bytes: bytes, viewerTUS: t, nowUS: t, queued: burst)
            host.tick(nowUS: t)
        }
        #expect(reports == 0)
    }

    /// 4 Mbit/s and over is never thin, whatever the capture: halving a 5K
    /// capture on ordinary home Wi-Fi is the person's call.
    @Test func aReportedLinkAboveTheCeilingNeverFires() {
        var p = ScalePressure()
        var fired = false
        for _ in 0..<30 {
            fired = fired || p.noteSecond(ackSampleUS: 0, ackDelayUS: 0, severeAckDelayUS: Self.severe,
                                          videoLinkMeasurements: 0, videoRateBytesPerSecond: 0,
                                          videoLastDrainBytesPerSecond: 0, linkCapacityBytesPerSecond: 5_000_000 / 8,
                                          pixels: 5120 * 2880)
        }
        #expect(!fired)
    }

    /// Plane Wi-Fi: video backed up behind a 2 Mbit/s link fires within
    /// seconds, not 45 s later, and once.
    @Test func aThinVideoLinkFires() {
        let rig = Rig()
        let fired = rig.run(seconds: 15, offered: 1_000_000, link: 250_000)
        #expect(fired != nil && fired! <= 10, "fired at \(fired.map(String.init) ?? "never")")
        #expect(rig.run(seconds: 10, offered: 1_000_000, link: 250_000) == nil, "latched")
    }

    /// Busy video on a fast link never backs up long enough to read as thin.
    @Test func aFastLinkNeverFires() {
        let rig = Rig()
        #expect(rig.run(seconds: 30, offered: 2_000_000, link: 12_500_000) == nil)
    }

    /// 5K on 10 Mbit/s home Wi-Fi is under 0.75 bit/s per pixel but not a
    /// thin link: it keeps native resolution.
    @Test func ordinaryWiFiKeepsAFiveKCapture() {
        let rig = Rig(pixels: 5120 * 2880)
        #expect(rig.run(seconds: 30, offered: 3_000_000, link: 1_250_000) == nil)
    }

    /// A queue at a quiet connect sets the controller's estimate by a
    /// backoff from the startup cap, with nothing backlogged. That's no
    /// evidence about the link, and once the queue clears a light workload
    /// never raises the estimate: it must not shrink the capture.
    @Test func aBackoffWithoutBacklogIsNotEvidence() {
        let rig = Rig()
        rig.run(seconds: 2, offered: 27_000, link: 12_500_000, frameBytes: 450, queueUS: 200_000)
        #expect(rig.c.rate > 0 && rig.c.linkMeasurements == 0)
        #expect(rig.run(seconds: 30, offered: 27_000, link: 12_500_000, frameBytes: 450) == nil)
    }

    /// Seconds without a fresh measurement (a paused or quiet region) hold
    /// the streak; they don't count toward it.
    @Test func staleSecondsHold() {
        let rig = Rig()
        #expect(rig.run(seconds: 3, offered: 1_000_000, link: 250_000) == nil)
        #expect(rig.run(seconds: 30, offered: 0, link: 250_000) == nil, "paused: no new measurements")
        #expect(rig.run(seconds: 10, offered: 1_000_000, link: 250_000) != nil)
    }

    /// The ACK-delay rule counts only fresh samples.
    @Test func severeAckDelayCountsFreshSamplesOnly() {
        var p = ScalePressure()
        func ack(_ sample: UInt64, _ delay: UInt64) -> Bool {
            p.noteSecond(ackSampleUS: sample, ackDelayUS: delay, severeAckDelayUS: Self.severe,
                         videoLinkMeasurements: 0, videoRateBytesPerSecond: 0,
                         videoLastDrainBytesPerSecond: 0, pixels: Self.capture)
        }
        for s in 1...5 { #expect(!ack(UInt64(s), 900_000)) }
        for _ in 0..<10 { #expect(!ack(5, 900_000), "a stale sample doesn't count") }
        #expect(ack(6, 900_000))
    }
}

/// The rung on a phone hotspot (live 2026-12-04: Viewer on cellular, Host on
/// Wi-Fi in power save, 15 Mbit/s carried at 0 % loss): video sat at its
/// 3 Mbit/s startup cap (the ramp needed a raw queue reading under 30 ms,
/// which the radio's 20–130 ms wakes never gave), the tile governor sat at
/// its floor, the RECEIVED reports read every span as queued, and the
/// resolution rung halved a 3840×2160 capture 6.7 s in, on a link that
/// carries four times its 4 Mbit/s bar. The engine's pieces, wired as it
/// wires them (`HostEngine.pathQueued`, `ScalePressure.evidenceMeasurable`),
/// over a simulated link.
@Suite struct PowerSaveRungTests {
    static let capture = 3840 * 2160 // the bar: 4 Mbit/s

    /// Video frames sized to the encoder's cap at 60 Hz (submitted when the
    /// gate allows) and tiles at a governor's `tilesBps` rate, into a
    /// `link` B/s path. The video backlog is the path's queue; the smoothed
    /// RTT is an EWMA (1/8) of one sample a tick, waiting U(20, 130) ms for
    /// the radio with probability `dozing`. The tile path's standing queue
    /// (`notePathQueue`) is the real queue. The Viewer reports every 250 ms.
    /// Returns when the rung fired (seconds), and when video's cap first
    /// passed the bar.
    static func run(seconds: Int, link: Int, dozing: Double, tilesBps: Int = 32_000,
                    governorSlowStart: Bool = false, seed: UInt64 = 1)
        -> (firedAtS: Int?, overBarAtS: Double?, rule: ScalePressure.Rule?) {
        var rng = SplitMix64(seed: seed)
        var c = VideoRateController()
        var estimate = LinkEstimate()
        var p = ScalePressure()
        var backlog = 0.0, smoothedUS = 0.0, delivered = 0.0
        var now: UInt64 = 1_000_000
        var lastLimitedUS: UInt64 = 0, limitedSinceUS: UInt64 = 0
        var fired: Int?, over: Double?
        let videoLink = Double(link - tilesBps)
        let bar = ScalePressure.thinBitsPerSecond(pixels: capture)
        func limited(_ t: UInt64) -> Bool { lastLimitedUS != 0 && t - lastLimitedUS <= HostEngine.limitedHoldUS }
        func noteLimited(_ t: UInt64) {
            if !limited(t) { limitedSinceUS = t }
            lastLimitedUS = t
        }
        for tick in 0..<(seconds * 60) {
            now += 16_667
            let drained = min(backlog, videoLink / 60)
            backlog -= drained
            delivered += drained + Double(tilesBps) / 60
            let queueUS = backlog / videoLink * 1_000_000
            let wakeUS = Double.random(in: 0..<1, using: &rng) < dozing
                ? Double.random(in: 20_000...130_000, using: &rng) : Double.random(in: 0...3_000, using: &rng)
            smoothedUS = smoothedUS * 7 / 8 + (queueUS + wakeUS) / 8
            c.notePathQueue(UInt64(queueUS), sampledAtUS: now)
            c.observe(nowUS: now, backlogBytes: Int(backlog), networkQueueUS: UInt64(smoothedUS))
            noteLimited(now) // the governor defers tiles every tick
            if c.allowsFrame(backlogBytes: Int(backlog)) {
                let frame = (c.bitrateCap ?? 20_000_000) / 8 / 60
                backlog += Double(frame)
                c.noteHanded(frame)
            }
            if over == nil, (c.bitrateCap ?? .max) > bar { over = Double(tick) / 60 }
            if tick % 15 == 14 { // a RECEIVED report
                if backlog > 0 { noteLimited(now) }
                let queued = HostEngine.pathQueued(standingUS: c.standingQueueUS(nowUS: now),
                                                   smoothedUS: UInt64(smoothedUS), videoBacklogged: backlog > 0)
                    && limited(now)
                estimate.noteReceived(bytes: UInt64(delivered), viewerTUS: now, nowUS: now, queued: queued,
                                      limitedSinceUS: limitedSinceUS)
            }
            if tick % 60 == 59 { // the PING cadence
                let capacity = estimate.recentCapacityBytesPerSecond(nowUS: now)
                let evidence = capacity == 0 ? 0 : max(capacity, estimate.deliveredBytesPerSecond(nowUS: now))
                let measurable = ScalePressure.evidenceMeasurable(
                    videoActive: true, videoRateBytesPerSecond: c.rate, videoStartupCapBps: c.startupCap,
                    governorSlowStart: governorSlowStart, governorDeferring: true,
                    governorRateBytesPerSecond: tilesBps, barBitsPerSecond: bar)
                if p.noteSecond(ackSampleUS: 0, ackDelayUS: 0, severeAckDelayUS: ScalePressureTests.severe,
                                videoLinkMeasurements: c.linkMeasurements, videoRateBytesPerSecond: c.rate,
                                videoLastDrainBytesPerSecond: c.lastLinkDrain, linkCapacityBytesPerSecond: evidence,
                                linkCapacityReadings: estimate.queuedSamples, pixels: capture, measurable: measurable) {
                    fired = tick / 60 + 1
                }
            }
        }
        return (fired, over, p.firedBy)
    }

    /// 15 Mbit/s, the radio dozing before 70 % of the RTT samples, tiles
    /// deferred at the governor's floor the whole time: video ramps past the
    /// bar within seconds and the capture is never halved.
    @Test(arguments: [UInt64(1), 2, 3])
    func aPowerSaveHotspotKeepsItsCapture(seed: UInt64) {
        let r = Self.run(seconds: 30, link: 1_875_000, dozing: 0.7, seed: seed)
        #expect(r.firedAtS == nil, "fired at \(r.firedAtS ?? 0) s by \(String(describing: r.rule))")
        #expect(r.overBarAtS.map { $0 < 3 } == true, "video past 4 Mbit/s at \(r.overBarAtS.map { "\($0) s" } ?? "never")")
    }

    /// The true positive: a 1 Mbit/s link with the radio dozing still fires
    /// at 6–8 s, as before (BENCHMARKS' 1 Mbit/s rows: 7.2–8.2 s). With no
    /// jitter at all this model's video gate keeps its queue under the 30 ms
    /// that marks a span queued after the first second: one queued span all
    /// run, which fired the thin-link rule at 6 s only by counting that one
    /// reading for 5 s (the stale counting a Wi-Fi stall's span fired on,
    /// Wave 3). Counting fresh readings, the video rule fires on its own by
    /// 10 s. The rig's 1 Mbit/s rows, which model the bottleneck's queue
    /// (`truepos`, `truepos-quic`), still fire at 5.2–8.2 s.
    @Test(arguments: [0.0, 0.7])
    func aOneMegabitLinkStillFires(dozing: Double) {
        let r = Self.run(seconds: 20, link: 125_000, dozing: dozing)
        let latest = dozing > 0 ? 8 : 10
        #expect(r.firedAtS.map { $0 >= 6 && $0 <= latest } == true, "fired at \(r.firedAtS.map { "\($0) s" } ?? "never")")
    }

    /// Readings bounded by the host's own startup limits aren't evidence; a
    /// sender that has measured the link makes them so.
    @Test func startupLimitsArentEvidence() {
        let bar = ScalePressure.thinBitsPerSecond(pixels: Self.capture)
        func measurable(video: Bool = true, rate: Int = 0, cap: Int? = VideoRateController.startupCapBps,
                        slowStart: Bool = true, deferring: Bool = true, governor: Int = 2_000_000) -> Bool {
            ScalePressure.evidenceMeasurable(videoActive: video, videoRateBytesPerSecond: rate, videoStartupCapBps: cap,
                                             governorSlowStart: slowStart, governorDeferring: deferring,
                                             governorRateBytesPerSecond: governor, barBitsPerSecond: bar)
        }
        // Video at its 3 Mbit/s startup cap, tiles not held back: the host's own rate.
        #expect(!measurable(deferring: false))
        // …nor tiles in a high-RTT slow start under the bar (32 KB a round trip).
        #expect(!measurable(governor: 200_000))
        #expect(!measurable(video: false, governor: 200_000))
        // Measured: video pushed back on, its ramp past the bar or done, the
        // governor backed off or deferring above the bar.
        #expect(measurable(rate: 120_000, deferring: false))
        #expect(measurable(cap: 4_687_500, deferring: false))
        #expect(measurable(cap: nil, deferring: false))
        #expect(measurable(slowStart: false, governor: 32_000))
        #expect(measurable(governor: 2_000_000))
        // Nothing self-capped held back (no video, no deferrals): as before.
        #expect(measurable(video: false, deferring: false))
    }

    /// A second the evidence can't measure the link holds the capacity rules:
    /// it neither counts nor resets them — for at most `maxHeldSeconds` of a
    /// session. A startup limit that never lifts (a long thin path keeping
    /// the governor in slow start under the bar) is the link's answer too.
    @Test func unmeasurableSecondsHoldForAWhile() {
        var p = ScalePressure()
        var video = 0
        func second(measurable: Bool) -> Bool {
            video += 1
            return p.noteSecond(ackSampleUS: 0, ackDelayUS: 0, severeAckDelayUS: ScalePressureTests.severe,
                                videoLinkMeasurements: video, videoRateBytesPerSecond: 30_000,
                                videoLastDrainBytesPerSecond: 30_000, linkCapacityBytesPerSecond: 300_000 / 8,
                                linkCapacityReadings: video, pixels: ScalePressureTests.capture, measurable: measurable)
        }
        for _ in 0..<(ScalePressure.thinVideoSeconds - 1) { #expect(!second(measurable: true)) }
        for _ in 0..<(ScalePressure.maxHeldSeconds - 1) { #expect(!second(measurable: false), "held, not counted") }
        #expect(second(measurable: true), "the held streak completes")

        p = ScalePressure() // a link the host's startup limits never stop explaining
        var fired: Int?
        for s in 1...30 where fired == nil {
            if second(measurable: false) { fired = s }
        }
        #expect(fired == ScalePressure.maxHeldSeconds + ScalePressure.thinVideoSeconds,
                "held \(ScalePressure.maxHeldSeconds) s, then counted: \(fired.map { "\($0) s" } ?? "never")")
        #expect(p.heldSeconds == ScalePressure.maxHeldSeconds)
    }
}

/// A cold LAN connect over Wi-Fi (live 2026-12-06): the Host's radio dozed
/// between sparse sends, every round trip carried its wakes (srtt 114–176 ms)
/// with 0–5 KB in flight of a 99–144 KB window, and what arrived — the
/// governor's own starved rate — read as the link's capacity: the rung
/// halved a 4K capture 10 s in. A RECEIVED span is a capacity reading only
/// when some of what the host held back was on the path
/// (`HostEngine.receivedSpanQueued`).
@Suite struct ColdConnectRungTests {
    static let capture = 3840 * 2160 // the bar: 4 Mbit/s

    @Test func anUnderUsedWindowIsNoCapacityReading() {
        func queued(cwnd: Int, inFlight: Int, video: Int = 0, pacer: Int = 0, batches: Int = 1,
                    path: Bool = true, limited: Bool = true) -> Bool {
            HostEngine.receivedSpanQueued(pathQueued: path, hostLimited: limited, stack: (cwnd, inFlight),
                                          videoBacklogBytes: video, queuedDatagramBytes: pacer, openBatches: batches)
        }
        #expect(!queued(cwnd: 120_000, inFlight: 3_000), "a dozing radio: the window nearly empty")
        #expect(queued(cwnd: 8_000, inFlight: 7_500), "a saturated thin link keeps its window full")
        #expect(queued(cwnd: 120_000, inFlight: 60_000), "half the window in flight")
        #expect(queued(cwnd: 120_000, inFlight: 3_000, video: 40_000), "video backed up behind it")
        #expect(queued(cwnd: 120_000, inFlight: 3_000, pacer: 12_000), "datagrams waiting in the pacer")
        #expect(queued(cwnd: 120_000, inFlight: 3_000, batches: 2), "both batch slots open")
        #expect(!queued(cwnd: 8_000, inFlight: 7_500, path: false), "no queue on the path")
        #expect(!queued(cwnd: 8_000, inFlight: 7_500, limited: false), "the host held nothing back")
        #expect(HostEngine.receivedSpanQueued(pathQueued: true, hostLimited: true, stack: nil, videoBacklogBytes: 0,
                                              queuedDatagramBytes: 0, openBatches: 1),
                "a transport that keeps no window: the rule as before")
    }

    /// 20 s of RECEIVED reports every 250 ms at `rate` B/s, each reading the
    /// path queued with the host held back, the stack's window as given:
    /// when the rung fired (seconds), if it did.
    static func run(rate: Int, stack: (cwnd: Int, bytesInFlight: Int)?) -> Int? {
        var estimate = LinkEstimate()
        var p = ScalePressure()
        var delivered: UInt64 = 0
        var now: UInt64 = 1_000_000
        let start = now
        for tick in 0..<80 {
            now += 250_000
            delivered += UInt64(rate / 4)
            let queued = HostEngine.receivedSpanQueued(pathQueued: true, hostLimited: true, stack: stack,
                                                       videoBacklogBytes: 0, queuedDatagramBytes: 0, openBatches: 1)
            estimate.noteReceived(bytes: delivered, viewerTUS: now, nowUS: now, queued: queued, limitedSinceUS: start)
            if tick % 4 == 3 {
                let capacity = estimate.recentCapacityBytesPerSecond(nowUS: now)
                let evidence = capacity == 0 ? 0 : max(capacity, estimate.deliveredBytesPerSecond(nowUS: now))
                if p.noteSecond(ackSampleUS: 0, ackDelayUS: 0, severeAckDelayUS: ScalePressureTests.severe,
                                videoLinkMeasurements: 0, videoRateBytesPerSecond: 0, videoLastDrainBytesPerSecond: 0,
                                linkCapacityBytesPerSecond: evidence, linkCapacityReadings: estimate.queuedSamples,
                                pixels: capture, measurable: true) {
                    return tick / 4 + 1
                }
            }
        }
        return nil
    }

    @Test func aDozingColdConnectKeepsItsCapture() {
        #expect(Self.run(rate: 425_000, stack: (120_000, 3_000)) == nil, "3.4 Mbit/s with the window nearly empty")
        #expect(Self.run(rate: 425_000, stack: nil) != nil,
                "control: the same reports counted as capacity halve the capture")
    }

    @Test func aSaturatedThinLinkStillFires() {
        let fired = Self.run(rate: 250_000, stack: (8_000, 7_600)) // 2 Mbit/s, the window full
        #expect(fired.map { $0 >= 5 && $0 <= 8 } == true, "fired at \(fired.map { "\($0) s" } ?? "never")")
    }
}
