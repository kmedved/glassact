/// §4.9 resolution rung: when a link is too thin for the capture's pixel
/// count, the host suggests halving the capture for the rest of the session
/// (`HostEngine.onScalePressureConstrained`). Evaluated once a second, on
/// the PING cadence. Two kinds of evidence, each from fresh readings only:
///
/// - Tile ACK delay above the governor's severe mark for `severeSeconds` in
///   a row, counting only seconds with a new ACK-delay sample (an idle or
///   video-only session would otherwise keep counting a stale value).
/// - Video drain under `thinVideoBitsPerPixel` per captured pixel, and
///   under `thinVideoMaxBitsPerSecond`, for `thinVideoSeconds` in a row,
///   counting only seconds with a fresh link measurement: a window in which
///   video stayed backlogged, so the link set the pace
///   (`VideoRateController.linkMeasurements`). Both the smoothed estimate
///   and that window's drain must be under the bar. Seconds without a new
///   measurement (no video, a quiet or paused region, a link that never
///   backs up) hold the streak. Pinned video carries the motion, so on a
///   thin link the tile path can go quiet for long stretches: on plane
///   Wi-Fi the ACK-delay rule alone took 45 s to fire while video drained
///   at 0.3–2.3 Mbit/s for a 2900×1572 capture.
/// - The link's capacity as the viewer reports it (`LinkEstimate`: what
///   arrived while the path was queued and the host had more to send, the
///   last ~10 s) under the same bars for `thinVideoSeconds` in a row,
///   counting only seconds with a fresh reading: a queued span reported
///   since the last second (`LinkEstimate.queuedSamples`), as the video
///   rule counts only fresh link measurements. The capacity is a maximum
///   over ~10 s, so counting every second it stood counted one Wi-Fi
///   stall's queued span 5 s in a row: on a 6 GHz LAN the rung halved the
///   capture 6–8 s into 2 of 2 sessions (2026-12-05). Only a span in which the host
///   was holding back what it had to send is a reading: on a jittery Wi-Fi
///   path an idle screen's own rate read as queued (#144). The
///   video rule's evidence needs a window that stayed backlogged, and a
///   send gate that skips frames keeps video from backing up: in an airport
///   lounge at ~0.3 Mbit/s it never fired, while the viewer's reports said
///   0.3 Mbit/s for a minute. The engine passes the larger of that and what
///   the link delivered in the last ~10 s, so a stall right after a fast
///   stretch doesn't read as a thin link (`HostEngine.thinLinkEvidence`).
///
/// Neither capacity rule counts a reading the host's own startup limits
/// could explain (`measurable` false: `evidenceMeasurable`): video still
/// capped only by its startup cap under the bar, or the tile governor
/// deferring in slow start under it, and neither sender has measured the
/// link. What arrives then is what the
/// host allowed itself, not what the link carries: on a phone hotspot
/// (15 Mbit/s, Wi-Fi power-save jitter on the Host) video sat at its
/// 3 Mbit/s startup cap, the readings read under the 4 Mbit/s bar, and the
/// rung halved a Retina capture 6.7 s in. Such seconds hold the streaks,
/// for at most `maxHeldSeconds` of a session: a startup limit that never
/// lifts is the link's answer too (on a long thin path the governor starts
/// at 32 KB a round trip, under the bar, and a queue of 20–60 ms neither
/// grows nor cuts it, so it can stay in slow start for good).
///
/// Seconds while the viewer is paused (hidden or covered: PAUSE_HINT,
/// §4.10) aren't evaluated, and a pause or a resume starts every rule over
/// (`restart`): a streak held through minutes of pause, then completed by
/// the resume's first seconds, halved a LAN session's capture (#144).
///
/// Plain value type; latches once fired.
struct ScalePressure {
    static let severeSeconds = 6
    static let thinVideoSeconds = 5
    /// 0.75 bit/s per pixel is a 3.4 Mbit/s drain for a 2900×1572 capture
    /// and 11 Mbit/s for 5K. FaceTime's top screen-share tier (4.9 Mbit/s
    /// for 2736×2048) is 0.87.
    static let thinVideoBitsPerPixel = 0.75
    /// Only a genuinely thin link (plane, hotel, tether): a 5K capture on
    /// 10 Mbit/s home Wi-Fi is under 0.75 bit/s per pixel too, but halving
    /// it costs native-sharp text for the session, and that trade is the
    /// person's to make.
    static let thinVideoMaxBitsPerSecond = 4_000_000

    /// Which kind of evidence fired it.
    enum Rule { case slowAcks, thinVideo, thinLink }

    private(set) var constrained = false
    private(set) var firedBy: Rule?
    private var severeStreakS = 0
    private var thinVideoStreakS = 0
    private var thinLinkStreakS = 0
    private var prevAckSampleUS: UInt64 = 0
    private var prevVideoMeasurements = 0
    private var prevLinkReadings = 0
    /// Seconds held as unmeasurable so far (`measurable`), session-long.
    private(set) var heldSeconds = 0
    static let maxHeldSeconds = 10

    /// A pause or a resume (§4.10): every rule starts over. The readings'
    /// counters are kept, so only evidence that arrives from here on counts.
    mutating func restart() {
        severeStreakS = 0
        thinVideoStreakS = 0
        thinLinkStreakS = 0
    }

    /// An engine rebuilt in session carries the link estimate over: its
    /// queued spans so far are the old engine's evidence, not a new reading
    /// (counted, the first second after a rebuild started the streak at 1).
    mutating func seedLinkReadings(_ readings: Int) {
        prevLinkReadings = readings
    }

    /// One second's evidence; true the one time it decides the link is
    /// constrained. `ackSampleUS` changes whenever a new ACK delay was
    /// measured, and `videoLinkMeasurements` whenever a backlogged video
    /// window measured the link. `linkCapacityBytesPerSecond`: the viewer's
    /// reading (0: none), and `linkCapacityReadings` changes whenever a new
    /// queued span added to it. `measurable`: false while the host's own
    /// startup limits, not the link, bound what it sent (the capacity rules
    /// hold).
    mutating func noteSecond(ackSampleUS: UInt64, ackDelayUS: UInt64, severeAckDelayUS: UInt64,
                             videoLinkMeasurements: Int, videoRateBytesPerSecond: Int,
                             videoLastDrainBytesPerSecond: Int, linkCapacityBytesPerSecond: Int = 0,
                             linkCapacityReadings: Int = 0, pixels: Int, measurable: Bool = true,
                             capacityRulesHeld: Bool = false) -> Bool {
        guard !constrained else { return false }
        // The motion scale just stepped (darko-display Wave 10A, `HostEngine.motionScaleSettling`):
        // the video and link rules start over once it has had its time (this second's readings
        // are consumed, not counted); the ACK-delay rule, the severe safeguard, counts on.
        if capacityRulesHeld {
            thinVideoStreakS = 0
            thinLinkStreakS = 0
            prevVideoMeasurements = videoLinkMeasurements
            prevLinkReadings = linkCapacityReadings
        }
        var measurable = measurable
        if !measurable {
            if heldSeconds < Self.maxHeldSeconds {
                heldSeconds += 1
            } else {
                measurable = true
            }
        }
        if ackSampleUS != prevAckSampleUS {
            prevAckSampleUS = ackSampleUS
            severeStreakS = ackDelayUS > severeAckDelayUS ? severeStreakS + 1 : 0
        }
        if videoLinkMeasurements != prevVideoMeasurements {
            prevVideoMeasurements = videoLinkMeasurements
            let bits = max(videoRateBytesPerSecond, videoLastDrainBytesPerSecond) * 8
            if measurable {
                thinVideoStreakS = Self.isThin(bitsPerSecond: bits, pixels: pixels) ? thinVideoStreakS + 1 : 0
            }
        }
        if linkCapacityReadings != prevLinkReadings {
            prevLinkReadings = linkCapacityReadings
            if linkCapacityBytesPerSecond > 0, measurable {
                let thin = Self.isThin(bitsPerSecond: linkCapacityBytesPerSecond * 8, pixels: pixels)
                thinLinkStreakS = thin ? thinLinkStreakS + 1 : 0
            }
        } else if linkCapacityBytesPerSecond == 0
                    || !Self.isThin(bitsPerSecond: linkCapacityBytesPerSecond * 8, pixels: pixels) {
            // No queued span left in the window, or what it reads now isn't
            // thin: the run of evidence ended. (Held, five isolated stalls
            // scattered over a long LAN session added up to a halving.)
            thinLinkStreakS = 0
        }
        if thinLinkStreakS >= Self.thinVideoSeconds {
            firedBy = .thinLink
        } else if thinVideoStreakS >= Self.thinVideoSeconds {
            firedBy = .thinVideo
        } else if severeStreakS >= Self.severeSeconds {
            firedBy = .slowAcks
        } else {
            return false
        }
        constrained = true
        return true
    }

    /// Can what arrives measure the link (`noteSecond`'s `measurable`)? Not
    /// while a sender holding back is held only by its own startup limit
    /// under the bar (bits/s) — an active video region still capped only by
    /// its startup cap (`VideoRateController.rate` 0: the link never
    /// measured, nor pushed back on), or the tile governor deferring tiles
    /// in slow start (it has never backed off) at a rate under it — and
    /// neither has measured the link. Once one has (video backed up or was
    /// pushed back; the governor backed off, or defers above the bar), the
    /// link is what held it: on a 1 Mbit/s link video backs up within
    /// seconds while the governor, its datagrams 2 s behind the video,
    /// can't leave slow start (an AND of the two held the rung 2 s).
    static func evidenceMeasurable(videoActive: Bool, videoRateBytesPerSecond: Int, videoStartupCapBps: Int?,
                                   governorSlowStart: Bool, governorDeferring: Bool,
                                   governorRateBytesPerSecond: Int, barBitsPerSecond: Int) -> Bool {
        let videoMeasures = videoActive
            && (videoRateBytesPerSecond > 0 || (videoStartupCapBps ?? .max) >= barBitsPerSecond)
        let tilesMeasure = governorDeferring
            && (!governorSlowStart || governorRateBytesPerSecond * 8 >= barBitsPerSecond)
        let selfCapped = (videoActive && !videoMeasures) || (governorDeferring && !tilesMeasure)
        return videoMeasures || tilesMeasure || !selfCapped
    }

    private static func isThin(bitsPerSecond bits: Int, pixels: Int) -> Bool {
        bits < thinBitsPerSecond(pixels: pixels)
    }

    /// The bar a link must be under to be thin for `pixels` (bits/s).
    static func thinBitsPerSecond(pixels: Int) -> Int {
        min(thinVideoMaxBitsPerSecond, Int(Double(pixels) * thinVideoBitsPerPixel))
    }
}

/// §4.9: back up the rung unless the link has shown it's too thin. Armed
/// on the engine of a halved capture with the full capture's pixel count.
/// Evaluated once a second; fires once, when:
/// - in `roomySeconds` seconds the path wasn't queued and the link's
///   capacity (`LinkEstimate`: what arrived while the path was queued, the
///   last ~60 s) was either unmeasured or at least `roomFactor` × the thin
///   bar for the full capture (`ScalePressure.thinBitsPerSecond`). A queued
///   second, or a capacity under that, starts the count over. A half-size,
///   mostly quiet screen never sends enough to prove the link has room
///   (on a phone hotspot it peaked at 3 Mbit/s, never queued): absent
///   evidence it's thin, the full capture is tried, and the thin-link rules
///   bring it back down within seconds if it was wrong; and
/// - at least `holdUS` has passed since it was armed (the app doubles it
///   each time the rung comes back down after a recovery, so a link near
///   the line settles instead of flapping).
///
/// Plain value type; latches once fired.
struct ScaleRecovery {
    static let roomFactor = 2
    static let roomySeconds = 30

    let fullPixels: Int
    let holdUS: UInt64
    private var armedUS: UInt64 = 0
    private var roomyStreakS = 0
    private(set) var fired = false

    init(fullPixels: Int, holdUS: UInt64) {
        self.fullPixels = fullPixels
        self.holdUS = holdUS
    }

    /// True the one time the full capture should be tried again.
    /// `linkCapacityBytesPerSecond`: 0 with no reading.
    mutating func noteSecond(nowUS: UInt64, linkCapacityBytesPerSecond: Int, queued: Bool) -> Bool {
        guard !fired else { return false }
        if armedUS == 0 { armedUS = max(nowUS, 1) }
        let room = Self.roomFactor * ScalePressure.thinBitsPerSecond(pixels: fullPixels)
        let short = linkCapacityBytesPerSecond > 0 && linkCapacityBytesPerSecond * 8 < room
        roomyStreakS = queued || short ? 0 : roomyStreakS + 1
        guard roomyStreakS >= Self.roomySeconds, nowUS &- armedUS >= holdUS else { return false }
        fired = true
        return true
    }
}
