import CoreMedia
import Foundation
import Testing
@testable import GlassActCore
import GlassActTestSupport
import GlassActTransport
import GlassActWire

/// The motion scale and thin-link motion relief (darko-display Wave 10A, §4.6): a moving region
/// whose HEVC overshoots a thin link's cap is coded at a fraction of its size
/// (`MotionScaleLadder`, `HostEngine.motionScaleLadder`, `WireCaps.videoReducedHEVC`), and while it
/// is over budget its encoder gets a stamp-gap cap and a looser frame-QP ceiling
/// (`HostEngine.thinLinkMotionRelief`).
@Suite struct MotionScaleTests {
    // MARK: - The ladder (a value type)

    /// One second of motion: `frames` delivered of `bytes` each, `skips` captures the gate skipped,
    /// `encoderSkips` it let through to a full encoder. `capacity`: the link's measured capacity
    /// (nil: a fast link). `fresh`: the window saw a new observation of the link (the evidence
    /// counter moved).
    static func window(_ l: inout MotionScaleLadder, at t: UInt64, frames: Int, bytes: Int, skips: Int,
                       encoderSkips: Int = 0, capacity: Int?, measured: Bool = true, linkMeasured: Bool = true,
                       moving: Bool = true, fresh: Bool = true, steps: Bool = true) -> Int? {
        for _ in 0..<frames {
            l.noteSubmitted()
            l.noteFrame(bytes: bytes)
        }
        for _ in 0..<skips { l.noteNetworkSkip() }
        for _ in 0..<encoderSkips { l.noteEncoderSkip() }
        // (A distinct reading each fresh window; a run without fresh ones reads the same 0 throughout.)
        return l.evaluate(nowUS: t, capacityBps: capacity, measured: measured, linkMeasured: linkMeasured,
                          moving: moving, evidence: fresh ? Int(t) : 0, steps: steps)
    }

    static func run(_ l: inout MotionScaleLadder, from t: inout UInt64, windows: Int, frames: Int, bytes: Int,
                    skips: Int, encoderSkips: Int = 0, capacity: Int?, measured: Bool = true, linkMeasured: Bool = true,
                    fresh: Bool = true, steps: Bool = true) -> [(UInt64, Int)] {
        var moves: [(UInt64, Int)] = []
        for _ in 0..<windows {
            t += MotionScaleLadder.windowUS
            if let p = window(&l, at: t, frames: frames, bytes: bytes, skips: skips, encoderSkips: encoderSkips,
                              capacity: capacity, measured: measured, linkMeasured: linkMeasured, fresh: fresh,
                              steps: steps) {
                moves.append((t, p))
            }
        }
        return moves
    }

    /// Wave 11, the live case: 5G, 10 Mbit/s measured, 4K motion at 30 captures a second (20 coded, 10
    /// skipped) of 60 KB frames: 14.4 Mbit/s, over 1.3 × the link. Two over-budget windows jump
    /// straight to the largest level that fits 80 % of the link: 67 % (75 % would still want 8.1);
    /// 5G never goes under 67 %. A lighter overload (52 KB: 12.5 Mbit/s against 9 Mbit/s) stops at 75 %.
    @Test func overBudgetJumpsToTheLargestLevelThatFits() {
        var l = MotionScaleLadder()
        _ = l.evaluate(nowUS: 1, capacityBps: 10_000_000, measured: true)
        var t: UInt64 = 1
        let moves = Self.run(&l, from: &t, windows: 12, frames: 20, bytes: 60_000, skips: 10, capacity: 10_000_000)
        #expect(moves.map(\.1) == [67], "one jump, to 67 %, never under it on 5G: \(moves)")
        #expect(moves.first?.0 == 1 + 2 * MotionScaleLadder.windowUS, "after two over-budget windows")
        #expect(l.overBudget && l.overBudgetWindows >= 2)
        #expect(l.maxLevel(capacityBps: 10_000_000) == 2, "5G's floor: 67 %")

        var light = MotionScaleLadder()
        _ = light.evaluate(nowUS: 1, capacityBps: 9_000_000, measured: true)
        t = 1
        #expect(Self.run(&light, from: &t, windows: 3, frames: 20, bytes: 52_000, skips: 10,
                         capacity: 9_000_000).map(\.1) == [75], "75 % first when it fits")
        // With only the rate controller's cap (no Viewer measurement of the link yet), one level a dwell.
        var capOnly = MotionScaleLadder()
        _ = capOnly.evaluate(nowUS: 1, capacityBps: 10_000_000, measured: true, linkMeasured: false)
        t = 1
        let single = Self.run(&capOnly, from: &t, windows: 12, frames: 20, bytes: 60_000, skips: 10,
                              capacity: 10_000_000, linkMeasured: false)
        #expect(single.map(\.1) == [75, 67], "one level a dwell on the cap alone: \(single)")
        #expect(single.count == 2 && single[1].0 - single[0].0 >= MotionScaleLadder.dwellUS)
    }

    /// The thin links keep the deeper levels: 3 Mbit/s goes down to 50 %, 1 Mbit/s to a third, each
    /// in one jump; the frame rate judged is the captures' (60 a second: a 60 fps bottleneck isn't
    /// hidden by the 24 fps floor).
    @Test func thinLinksKeepTheDeeperLevels() {
        var hotspot = MotionScaleLadder()
        _ = hotspot.evaluate(nowUS: 1, capacityBps: 3_000_000, measured: true)
        var t: UInt64 = 1
        #expect(Self.run(&hotspot, from: &t, windows: 12, frames: 15, bytes: 25_000, skips: 15,
                         capacity: 3_000_000).map(\.1) == [50], "3 Mbit/s: straight to 50 %")
        var thin = MotionScaleLadder()
        _ = thin.evaluate(nowUS: 1, capacityBps: 1_000_000, measured: true)
        t = 1
        #expect(Self.run(&thin, from: &t, windows: 12, frames: 10, bytes: 20_000, skips: 20,
                         capacity: 1_000_000).map(\.1) == [33], "1 Mbit/s: a third")
        // 60 captures a second of 9 KB frames, 25 skipped: 4.3 Mbit/s at 60 fps, over 1.3 × 3 Mbit/s;
        // judged at 24 fps it would be 1.7 and fit.
        var sixty = MotionScaleLadder()
        _ = sixty.evaluate(nowUS: 1, capacityBps: 3_000_000, measured: true)
        t = 1
        #expect(!Self.run(&sixty, from: &t, windows: 4, frames: 35, bytes: 9_000, skips: 25,
                          capacity: 3_000_000).isEmpty, "the captures' own rate")
    }

    /// Wave 11.5: one window far over the link (`severeFactor`) steps at once on a capacity of
    /// `severeMaxCapBps` or less, and over it only while the motion lasts (`moving`). The rig's
    /// spinner-4k at 15 Mbit/s: one 1.5 s scroll gave one gate-starved window, 14–22 × the link,
    /// judged after the scroll stopped, and the step's sync frame went out over a still page (glass
    /// to glass p50 26 → 1000 ms). Judged after the motion, over 8 Mbit/s it takes two such windows
    /// in a row (a light one between starts over).
    @Test func oneFarOverWindowStepsOnlyAThinLinkOrWhileMoving() {
        // 3 frames of 1 MB and 100 skips in a second: 480 Mbit/s at 60 fps, far over any of these.
        func heavy(_ l: inout MotionScaleLadder, _ t: inout UInt64, _ capacity: Int, moving: Bool) -> Int? {
            t += MotionScaleLadder.windowUS
            return Self.window(&l, at: t, frames: 3, bytes: 1_000_000, skips: 100, capacity: capacity,
                               moving: moving)
        }
        func light(_ l: inout MotionScaleLadder, _ t: inout UInt64, _ capacity: Int) -> Int? {
            t += MotionScaleLadder.windowUS
            return Self.window(&l, at: t, frames: 10, bytes: 4_000, skips: 0, capacity: capacity, moving: false)
        }
        func fresh(_ capacity: Int) -> (MotionScaleLadder, UInt64) {
            var l = MotionScaleLadder()
            _ = l.evaluate(nowUS: 1, capacityBps: capacity, measured: true)
            return (l, 1)
        }
        for capacity in [6_000_000, MotionScaleLadder.severeMaxCapBps] {
            var (l, t) = fresh(capacity)
            #expect(heavy(&l, &t, capacity, moving: false) != nil,
                    "\(capacity) bit/s: one far-over window steps, the motion over or not")
        }
        for capacity in [MotionScaleLadder.severeMaxCapBps + 1, 15_000_000, 20_000_000] {
            var (l, t) = fresh(capacity)
            #expect(heavy(&l, &t, capacity, moving: true) == 67,
                    "\(capacity) bit/s: one far-over window steps while the motion lasts")
            (l, t) = fresh(capacity)
            #expect(heavy(&l, &t, capacity, moving: false) == nil,
                    "\(capacity) bit/s: one window judged after the motion doesn't step")
            #expect(l.overBudget, "judged over budget all the same (the relief's gate)")
            #expect(light(&l, &t, capacity) == nil)
            #expect(heavy(&l, &t, capacity, moving: false) == nil, "a light window between starts the count over")
            #expect(heavy(&l, &t, capacity, moving: false) == 67,
                    "\(capacity) bit/s: two in a row step, to the fit (5G's floor)")
        }
    }

    /// Astra: under an app's ceiling (Compressed's 75 %) with the ladder at 100 %, a step goes below
    /// what is coded — never to 75 %, a no-op that would burn the dwell — judged on the frames as
    /// coded; back up only to where the ceiling lets it (75 %), not a step to 100 % that changes
    /// nothing.
    @Test func underACeilingEveryStepChangesThePixels() {
        var l = MotionScaleLadder()
        _ = l.evaluate(nowUS: 1, capacityBps: 9_000_000, measured: true, ceilingPercent: 75)
        var t: UInt64 = 1
        // 52 KB frames as coded at 75 %: 12.5 Mbit/s at 30 fps, over 1.3 × 9. Judged as if coded at
        // 100 %, 75 % would seem to fit 0.8 × 9 (7.0 Mbit/s) and the step would change nothing.
        var moves: [(UInt64, Int)] = []
        for _ in 0..<12 {
            t += MotionScaleLadder.windowUS
            l.noteSubmittedFrames(20, bytes: 52_000)
            for _ in 0..<10 { l.noteNetworkSkip() }
            if let p = l.evaluate(nowUS: t, capacityBps: 9_000_000, measured: true, ceilingPercent: 75,
                                  evidence: Int(t)) { moves.append((t, p)) }
        }
        #expect(moves.map(\.1) == [67], "straight below the ceiling's 75 %: \(moves)")
        // Fitting with room at 67 %: up to 75 % (the ceiling), then nothing more.
        var ups: [Int] = []
        for _ in 0..<40 {
            t += MotionScaleLadder.windowUS
            l.noteSubmittedFrames(30, bytes: 10_000)
            if let p = l.evaluate(nowUS: t, capacityBps: 20_000_000, measured: true, ceilingPercent: 75,
                                  evidence: Int(t)) { ups.append(p) }
        }
        #expect(ups == [75], "up to the ceiling only: \(ups)")
        #expect(min(l.percent, 75) == 75)
    }

    /// Never on a fast link (the LAN guard: no capacity, or over `maxCapBps`), the startup ramp's    /// Never on a fast link (the LAN guard: no capacity, or over `maxCapBps`), the startup ramp's
    /// cap, too few skips, no fresh observation of the link, or `steps` false (which still judges
    /// `overBudget`, for the relief). The room bit is no input at all.
    @Test func noStepWithoutEvidence() {
        func run(capacity: Int?, measured: Bool = true, skips: Int = 15, fresh: Bool = true,
                 steps: Bool = true) -> (moves: Int, over: Bool) {
            var l = MotionScaleLadder()
            _ = l.evaluate(nowUS: 1, capacityBps: capacity, measured: measured, steps: steps)
            var t: UInt64 = 1
            let moves = Self.run(&l, from: &t, windows: 10, frames: 15, bytes: 120_000, skips: skips,
                                 capacity: capacity, measured: measured, fresh: fresh, steps: steps)
            return (moves.count, l.overBudget)
        }
        #expect(run(capacity: 3_000_000).moves == 1, "setup: the thin link steps")
        #expect(run(capacity: 20_000_000).moves == 1, "a 20 Mbit/s WAN link is judged too (Wave 11)")
        #expect(run(capacity: 40_000_000).moves == 0, "over maxCapBps: a fast link")
        #expect(run(capacity: nil).moves == 0, "the LAN guard (uncapped, headroom, the ceiling)")
        #expect(run(capacity: 3_000_000, measured: false).moves == 0, "the startup ramp's cap")
        #expect(run(capacity: 3_000_000, skips: 2).moves == 0, "the gate keeps up")
        #expect(run(capacity: 3_000_000, fresh: false).moves == 0, "no fresh observation of the link")
        let judged = run(capacity: 3_000_000, steps: false)
        #expect(judged.moves == 0 && judged.over, "steps off: judged over budget, the level stays")
    }

    /// Back up one level at a time, only once the next level's frames are predicted to fit 75 % of
    /// the link, after 5 clean windows and 8 s from the last change: a level whose frames fit only
    /// there never climbs, so 5G doesn't oscillate 75 ↔ 100. A fast link climbs on clean windows.
    @Test func stepsUpOnlyWithHeadroomAndNeverOscillates() {
        var l = MotionScaleLadder()
        _ = l.evaluate(nowUS: 1, capacityBps: 10_000_000, measured: true)
        var t: UInt64 = 1
        _ = Self.run(&l, from: &t, windows: 3, frames: 20, bytes: 60_000, skips: 10, capacity: 10_000_000)
        #expect(l.percent == 67, "setup: down to 67 %")
        // At 67 % the frames are 27 KB: 6.5 Mbit/s at 30 fps, fitting 10, but 75 %'s would want 8.1,
        // over 75 % of the link: it stays.
        #expect(Self.run(&l, from: &t, windows: 30, frames: 30, bytes: 27_000, skips: 0,
                         capacity: 10_000_000).isEmpty && l.percent == 67, "fits only at this level: it stays")
        // The link grew to 20 Mbit/s: 75 % then 100 %, a level at a time, each after its dwell.
        let from = t
        let ups = Self.run(&l, from: &t, windows: 40, frames: 30, bytes: 27_000, skips: 0, capacity: 20_000_000)
        #expect(ups.map(\.1) == [75, 100], "\(ups)")
        #expect(ups[0].0 - from >= UInt64(MotionScaleLadder.upCleanWindows) * MotionScaleLadder.windowUS)
        #expect(ups[1].0 - ups[0].0 >= MotionScaleLadder.upDwellUS)

        var lan = MotionScaleLadder()
        _ = lan.evaluate(nowUS: 1, capacityBps: 3_000_000, measured: true)
        t = 1
        _ = Self.run(&lan, from: &t, windows: 3, frames: 15, bytes: 25_000, skips: 15, capacity: 3_000_000)
        #expect(lan.percent == 50)
        // A fast link now (nil), but the gate still skips: no climb; clean windows: up.
        #expect(Self.run(&lan, from: &t, windows: 12, frames: 12, bytes: 11_000, skips: 12, capacity: nil).isEmpty)
        let climbed = Self.run(&lan, from: &t, windows: 30, frames: 24, bytes: 11_000, skips: 0, capacity: nil)
        #expect(climbed.map(\.1) == [67, 75, 100], "a level at a time: \(climbed)")
    }

    /// Wave 12B, `formThin`: a region forming on a measured 5 Mbit/s or less goes straight to the
    /// capacity's deepest level (50 %; a third at 1.5 Mbit/s or less), only ever down, and is a step
    /// like any other: the climb back waits out the dwell and the clean windows.
    @Test func formThinGoesToTheCapacitysLevelOnlyDown() {
        for (capacity, percent) in [(4_000_000, 50), (2_000_000, 50), (MotionScaleLadder.formThinMaxCapBps, 50),
                                    (1_200_000, 33), (MotionScaleLadder.thirdMaxCapBps, 33)] {
            var l = MotionScaleLadder()
            #expect(l.formThin(capacityBps: capacity, nowUS: 1) == percent && l.percent == percent, "\(capacity)")
        }
        for capacity in [MotionScaleLadder.formThinMaxCapBps + 1, 8_000_000, 0] {
            var l = MotionScaleLadder()
            #expect(l.formThin(capacityBps: capacity, nowUS: 1) == nil && l.percent == 100, "\(capacity)")
        }
        var thin = MotionScaleLadder()
        _ = thin.formThin(capacityBps: 1_200_000, nowUS: 1)
        #expect(thin.formThin(capacityBps: 4_000_000, nowUS: 2) == nil && thin.percent == 33, "never up")
        // 2 KB frames at 24 fps on 2 Mbit/s: 67 %'s would fit with room. Up once the dwell is out.
        var l = MotionScaleLadder()
        _ = l.formThin(capacityBps: 2_000_000, nowUS: 1)
        var t: UInt64 = 1
        let ups = Self.run(&l, from: &t, windows: 12, frames: 24, bytes: 2_000, skips: 0, capacity: 2_000_000)
        #expect(ups.map(\.1) == [67] && ups[0].0 - 1 >= MotionScaleLadder.upDwellUS, "\(ups)")
    }

    // MARK: - A full encoder (Wave 13A)

    /// The live case: an M4 Mac mini's 6K over a LAN (no capacity: the LAN guard), VideoToolbox
    /// taking ~90 ms a frame, so of ~30 captures a second the encoder takes 10 and is full for 20.
    /// Two such windows step down one level, each next one a dwell later — 75, 67, then 50 %, never
    /// under it — and it's never over budget (no relief: the link isn't the bottleneck).
    @Test func aFullEncoderStepsDownOnAFastLinkOneLevelADwell() {
        var l = MotionScaleLadder()
        _ = l.evaluate(nowUS: 1, capacityBps: nil, measured: true)
        var t: UInt64 = 1
        let moves = Self.run(&l, from: &t, windows: 20, frames: 10, bytes: 200_000, skips: 0, encoderSkips: 20,
                             capacity: nil)
        #expect(moves.map(\.1) == [75, 67, 50], "one level a dwell, to 50 % at most: \(moves)")
        #expect(moves.first?.0 == 1 + UInt64(MotionScaleLadder.downWindows) * MotionScaleLadder.windowUS,
                "after two full-encoder windows")
        for (a, b) in zip(moves, moves.dropFirst()) {
            #expect(b.0 - a.0 >= MotionScaleLadder.dwellUS, "the dwell between steps: \(moves)")
        }
        #expect(l.percent == 50 && l.encoderScaled)
        #expect(!l.overBudget && l.overBudgetWindows == 0, "never over budget on a fast link")
        // On a thin link the full encoder steps the same way, the link judged as before (no skips for
        // the network, so never over budget), and not past 50 % for the encoder.
        var thin = MotionScaleLadder()
        _ = thin.evaluate(nowUS: 1, capacityBps: 3_000_000, measured: true)
        t = 1
        let thinMoves = Self.run(&thin, from: &t, windows: 20, frames: 10, bytes: 10_000, skips: 0,
                                 encoderSkips: 20, capacity: 3_000_000)
        #expect(thinMoves.map(\.1) == [75, 67, 50] && !thin.overBudget, "\(thinMoves)")
    }

    /// Back up once the encoder keeps up: clean windows (no skips of either kind) climb a level at a
    /// time, after `upCleanWindows` and `upDwellUS`, and `encoderScaled` clears at full size. A
    /// window between clean and overloaded (an encoder full for a tenth of its captures) holds.
    @Test func aCleanEncoderClimbsBackAndClearsEncoderScaled() {
        var l = MotionScaleLadder()
        _ = l.evaluate(nowUS: 1, capacityBps: nil, measured: true)
        var t: UInt64 = 1
        _ = Self.run(&l, from: &t, windows: 20, frames: 10, bytes: 200_000, skips: 0, encoderSkips: 20, capacity: nil)
        #expect(l.percent == 50 && l.encoderScaled, "setup: down to 50 % for the encoder")
        #expect(Self.run(&l, from: &t, windows: 20, frames: 27, bytes: 50_000, skips: 0, encoderSkips: 3,
                         capacity: nil).isEmpty && l.percent == 50, "a tenth skipped: neither down nor up")
        let from = t
        let ups = Self.run(&l, from: &t, windows: 12, frames: 30, bytes: 50_000, skips: 0, capacity: nil)
        #expect(ups.map(\.1) == [67], "\(ups)")
        #expect(ups.first.map { $0.0 - from } == UInt64(MotionScaleLadder.upCleanWindows) * MotionScaleLadder.windowUS)
        #expect(l.encoderScaled, "still scaled at 67 %")
        let rest = Self.run(&l, from: &t, windows: 30, frames: 30, bytes: 50_000, skips: 0, capacity: nil)
        #expect(rest.map(\.1) == [75, 100], "\(rest)")
        if let first = ups.first, rest.count == 2 {
            #expect(rest[0].0 - first.0 >= MotionScaleLadder.upDwellUS && rest[1].0 - rest[0].0 >= MotionScaleLadder.upDwellUS)
        }
        #expect(l.percent == 100 && !l.encoderScaled, "full size: no longer encoder-scaled")
        // A reset (a region after a long gap on a link-stepped ladder, or a test) clears it too.
        var r = MotionScaleLadder()
        _ = r.evaluate(nowUS: 1, capacityBps: nil, measured: true)
        t = 1
        _ = Self.run(&r, from: &t, windows: 3, frames: 10, bytes: 200_000, skips: 0, encoderSkips: 20, capacity: nil)
        #expect(r.encoderScaled && r.percent == 75)
        r.reset(nowUS: t)
        #expect(!r.encoderScaled && r.percent == 100)
    }

    /// A transient full encoder doesn't step: one full window (a sync frame's long encode) with
    /// clean ones between, too few skips (under `minFrames`) however large their share, or a share
    /// of 30 % or less.
    @Test func aTransientFullEncoderDoesntStep() {
        var l = MotionScaleLadder()
        _ = l.evaluate(nowUS: 1, capacityBps: nil, measured: true)
        var t: UInt64 = 1
        var moves: [Int] = []
        for i in 0..<20 {
            t += MotionScaleLadder.windowUS
            if let p = Self.window(&l, at: t, frames: i % 2 == 0 ? 10 : 30, bytes: 50_000, skips: 0,
                                   encoderSkips: i % 2 == 0 ? 20 : 0, capacity: nil) { moves.append(p) }
        }
        #expect(moves.isEmpty && l.percent == 100 && !l.encoderScaled, "one full window at a time: \(moves)")
        for (frames, encoderSkips) in [(1, MotionScaleLadder.minFrames - 1), (21, 9), (14, 6)] {
            var f = MotionScaleLadder()
            _ = f.evaluate(nowUS: 1, capacityBps: nil, measured: true)
            t = 1
            #expect(Self.run(&f, from: &t, windows: 12, frames: frames, bytes: 50_000, skips: 0,
                             encoderSkips: encoderSkips, capacity: nil).isEmpty && f.percent == 100,
                    "\(encoderSkips) of \(frames + encoderSkips) captures: no step")
        }
    }

    /// With no encoder skips, nothing changes: a fast link with the gate skipping or not never steps
    /// (the LAN guard), whatever the frames cost.
    @Test func aFastLinkWithoutEncoderSkipsIsUntouched() {
        for skips in [0, 5, 30] {
            var l = MotionScaleLadder()
            _ = l.evaluate(nowUS: 1, capacityBps: nil, measured: true)
            var t: UInt64 = 1
            #expect(Self.run(&l, from: &t, windows: 30, frames: 60, bytes: 400_000, skips: skips,
                             capacity: nil).isEmpty, "\(skips) skips for the network")
            #expect(l.percent == 100 && !l.overBudget && !l.encoderScaled && l.overBudgetWindows == 0)
        }
    }

    // MARK: - The encoder and decoder

    @Test func codedSizes() {
        #expect(VTHEVCRegionEncoder.codedSize(width: 3840, height: 2048, percent: 100) == (3840, 2048))
        #expect(VTHEVCRegionEncoder.codedSize(width: 3840, height: 2048, percent: 67) == (2572, 1372))
        #expect(VTHEVCRegionEncoder.codedSize(width: 3840, height: 2048, percent: 50) == (1920, 1024))
        #expect(VTHEVCRegionEncoder.codedSize(width: 3840, height: 2048, percent: 33) == (1266, 676))
        #expect(VTHEVCRegionEncoder.codedSize(width: 128, height: 64, percent: 33) == (64, 64))
        #expect(VTRegionDecoder.isReducedHEVC(codedWidth: 1920, codedHeight: 1024, width: 3840, height: 2048))
        #expect(VTRegionDecoder.isReducedHEVC(codedWidth: 64, codedHeight: 64, width: 80, height: 80),
                "a reduction under 16 px is still one (80 × 80 at 50 % codes the 64 × 64 floor)")
        #expect(VTRegionDecoder.isReducedHEVC(codedWidth: 144, codedHeight: 108, width: 160, height: 120))
        #expect(!VTRegionDecoder.isReducedHEVC(codedWidth: 3840, codedHeight: 2048, width: 3840, height: 2048))
        #expect(!VTRegionDecoder.isReducedHEVC(codedWidth: 3840, codedHeight: 2176, width: 3840, height: 2160),
                "an encoder's padding is not a reduced stream")
        #expect(WireCaps.videoReducedHEVC == 1 << 30)
    }

    struct RoundTrip: Sendable, CustomStringConvertible {
        let width: Int, height: Int, percent: Int, nativeYUV: Bool, gpu: Bool
        var description: String { "\(width)×\(height) @ \(percent) % \(nativeYUV ? (gpu ? "420v metal" : "420v vImage") : "BGRA")" }
    }

    /// The real thing, end to end: VideoToolbox's HEVC coded smaller than its region, decoded by the
    /// Viewer's decoder at the region's size — BGRA, native 4:2:0 through vImage, and native 4:2:0 on
    /// the GPU (the product's path, where Metal runs) — close to the source: a smooth picture a
    /// downscale round trip keeps. Sizes that aren't multiples of 16, and one whose reduction is
    /// under 16 px (80 × 80 at 50 % codes the 64 × 64 floor).
    @Test(arguments: [
        RoundTrip(width: 512, height: 256, percent: 50, nativeYUV: false, gpu: false),
        RoundTrip(width: 512, height: 256, percent: 50, nativeYUV: true, gpu: false),
        RoundTrip(width: 512, height: 256, percent: 50, nativeYUV: true, gpu: true),
        RoundTrip(width: 510, height: 254, percent: 67, nativeYUV: true, gpu: true),
        RoundTrip(width: 510, height: 254, percent: 67, nativeYUV: false, gpu: false),
        RoundTrip(width: 80, height: 80, percent: 50, nativeYUV: true, gpu: true),
        RoundTrip(width: 80, height: 80, percent: 50, nativeYUV: false, gpu: false),
    ])
    func aReducedStreamDecodesAtTheRegionsSize(_ c: RoundTrip) throws {
        let (width, height) = (c.width, c.height)
        let gpuHere = c.gpu && NativeYUVConverter.loadKernel()
        var source = [UInt8](repeating: 0, count: width * height * 4)
        for y in 0..<height {
            for x in 0..<width {
                let o = (y * width + x) * 4
                source[o] = UInt8(x / 2)
                source[o + 1] = UInt8(y)
                source[o + 2] = UInt8((x + y) / 3)
                source[o + 3] = 255
            }
        }
        let queue = DispatchQueue(label: "motion.scale.test")
        let encoder = VTHEVCRegionEncoder(callbackQueue: queue)
        encoder.setMotionScale(c.percent)
        var frames: [([UInt8], Bool, [UInt8]?)] = []
        let done = DispatchSemaphore(value: 0)
        #expect(encoder.start(width: width, height: height) { data, sync, config in
            frames.append((data, sync, config))
            done.signal()
        })
        let coded = VTHEVCRegionEncoder.codedSize(width: width, height: height, percent: c.percent)
        #expect(encoder.motionScalePercent == c.percent && encoder.codedWidth == coded.width
                    && encoder.codedHeight == coded.height)
        #expect(coded.width < width && coded.height < height, "setup: a reduced stream")
        for i in 0..<3 {
            source.withUnsafeBytes { encoder.encode(bgra: $0, forceSync: i == 0, timeUS: UInt64(i) * 33_333) }
            #expect(done.wait(timeout: .now() + 5) == .success)
        }
        encoder.stop()
        let first = try #require(queue.sync { frames.first })
        let config = try #require(first.2)
        #expect(first.1, "a sync frame first")

        let decoder = VTRegionDecoder(nativeYUV: c.nativeYUV, conversion: c.gpu ? .automatic : .vImage)
        #expect(decoder.start(codec: VideoCodec.hevc, config: config, width: width, height: height))
        #expect(decoder.scalesToRegion, "coded at half size: the session outputs the region's size")
        var worst = 0.0
        var delivered = 0
        for (data, sync, _) in queue.sync(execute: { frames }) {
            var wellFormed = true
            let ok = decoder.decode(data, sync: sync) { pixels, rowBytes in
                delivered += 1
                wellFormed = rowBytes >= width * 4 && pixels.count >= (height - 1) * rowBytes + width * 4
                var se = 0.0
                for y in stride(from: 8, to: height - 8, by: 4) {
                    for x in stride(from: 8, to: width - 8, by: 4) {
                        for c in 0..<3 {
                            let d = Double(pixels[y * rowBytes + x * 4 + c]) - Double(source[(y * width + x) * 4 + c])
                            se += d * d
                        }
                    }
                }
                let n = Double(((height - 16) / 4) * ((width - 16) / 4) * 3)
                worst = max(worst, se / n)
            }
            #expect(ok && wellFormed)
        }
        if c.nativeYUV {
            #expect(decoder.lastConversion == (gpuHere ? .metal : .vImage), "\(String(describing: decoder.lastConversion))")
        } else {
            #expect(decoder.lastConversion == .bgra)
        }
        decoder.stop()
        #expect(delivered == 3)
        let psnr = 10 * log10(255 * 255 / max(worst, 1e-9))
        #expect(psnr > 26, "a smooth picture survives half size: \(psnr) dB (garbage reads ~10)")
    }

    // MARK: - Through the engine

    /// An HEVC-id encoder whose frames cost `fullBytes` at full size and the coded area's share of it
    /// scaled, recording the scale it was given and the ceilings and stamp caps the host asks for.
    final class SizedEncoder: VideoRegionEncoder {
        final class Log {
            var scales: [Int] = []
            var qps: [Int?] = []
            /// Each frame-QP ceiling asked for, with the scale of the encoder it went to.
            var qpsByScale: [(scale: Int, qp: Int?)] = []
            var gapCaps: [UInt64?] = []
            /// Starts answer only when the test says (`pendingStarts`), as VideoToolbox's do later.
            var deferStarts = false
            var pendingStarts: [() -> Void] = []
            /// Each frame's bytes at full size from now on, in place of `fullBytes` (a change of content:
            /// a spinner's frames over a still page are small).
            var fullBytes: Int?
        }
        let log: Log
        let fullBytes: Int
        private var scale = 100
        private var width = 0, height = 0
        private var sent = false
        private var onFrame: (([UInt8], Bool, [UInt8]?) -> Void)?
        init(log: Log, fullBytes: Int) {
            self.log = log
            self.fullBytes = fullBytes
        }
        var codecID: UInt8 { VideoCodec.hevc }
        func setMotionScale(_ percent: Int) { scale = percent }
        var motionScalePercent: Int { scale }
        func start(width: Int, height: Int, onFrame: @escaping ([UInt8], Bool, [UInt8]?) -> Void) -> Bool {
            (self.width, self.height, self.onFrame) = (width, height, onFrame)
            log.scales.append(scale)
            return true
        }
        func encode(bgra: UnsafeRawBufferPointer, forceSync: Bool, timeUS: UInt64) {
            let sync = !sent || forceSync
            let n = max(64, (log.fullBytes ?? fullBytes) * scale * scale / 10_000) * (sync ? 3 : 1)
            let config: [UInt8]? = sent ? nil : [UInt8(scale), 1, 2, 3]
            sent = true
            onFrame?([UInt8](repeating: 0x5A, count: n), sync, config)
        }
        func startAsync(width: Int, height: Int, onFrame: @escaping ([UInt8], Bool, [UInt8]?) -> Void,
                        completion: @escaping (Bool) -> Void) {
            let ok = start(width: width, height: height, onFrame: onFrame)
            if log.deferStarts { log.pendingStarts.append { completion(ok) } } else { completion(ok) }
        }
        func setMaxFrameQP(_ qp: Int?) {
            log.qps.append(qp)
            log.qpsByScale.append((scale, qp))
        }
        func setPTSGapCap(_ us: UInt64?) { log.gapCaps.append(us) }
        func stop() { onFrame = nil }
    }

    /// Takes any HEVC-id stream and shows a flat region-size picture.
    final class FlatDecoder: VideoRegionDecoder {
        private var buffer: [UInt8] = []
        private var width = 0
        func start(codec: UInt8, config: [UInt8], width: Int, height: Int) -> Bool {
            self.width = width
            buffer = [UInt8](repeating: 0x40, count: width * height * 4)
            return true
        }
        func decode(_ data: [UInt8], sync: Bool,
                    onPixels: (_ pixels: UnsafeRawBufferPointer, _ bytesPerRow: Int) -> Void) -> Bool {
            buffer.withUnsafeBytes { onPixels($0, width * 4) }
            return true
        }
        func stop() {}
    }

    /// The thin-link rig: a 1024 × 512 screen on HEVC-id `SizedEncoder`s, over a 3 Mbit/s bottleneck.
    static func makeThin(ladder: Bool, relief: Bool, viewerOffers: Bool, bottleneck: Bool = true,
                         ceiling: Int? = nil, bytesPerSecond: Int = 375_000, fullBytes: Int = 30_000,
                         log: SizedEncoder.Log) -> Harness {
        let caps = WireCaps.videoHEVC | (viewerOffers ? WireCaps.videoReducedHEVC : 0)
        let h = Harness(width: 1024, height: 512, video: true, hostCodecs: [VideoCodec.hevc],
                        encoderFactory: { _ in SizedEncoder(log: log, fullBytes: fullBytes) },
                        viewerDecoders: ViewerVideoDecoders(caps: caps) { _ in FlatDecoder() },
                        sendClock: true)
        h.host.motionScaleLadder = ladder
        h.host.thinLinkMotionRelief = relief
        h.host.motionScaleCeilingPercent = ceiling
        if bottleneck {
            h.link.bottleneck = InProcLink.Bottleneck(bytesPerSecond: bytesPerSecond,
                                                      bufferBytes: max(120_000, bytesPerSecond / 4))
        }
        return h
    }

    /// `ticks` whole-screen random changes, 25 a second.
    static func move(_ h: Harness, _ rng: inout SplitMix64, ticks: Int) {
        for _ in 0..<ticks {
            h.frame.fillRandom(&rng)
            h.encodeFrame()
            h.run(untilUS: h.now + 40_000)
        }
    }

    /// A whole-screen random change at 25 captures a second, over a 3 Mbit/s bottleneck, for `seconds`.
    static func runThin(ladder: Bool, relief: Bool, viewerOffers: Bool, bottleneck: Bool = true,
                        seconds: Int = 14, ceiling: Int? = nil, log: SizedEncoder.Log = .init()) -> Harness {
        var rng = SplitMix64(seed: 10_01)
        let h = makeThin(ladder: ladder, relief: relief, viewerOffers: viewerOffers, bottleneck: bottleneck,
                         ceiling: ceiling, log: log)
        move(h, &rng, ticks: seconds * 25)
        return h
    }

    /// The rescale's encoder starts off the engine's queue (VideoToolbox's answer comes later): the
    /// old stream serves meanwhile, and when the answer comes after the motion stopped, the new
    /// generation still gets its sync frame (now, or owed) and the screen settles exact. One that
    /// answers after the region dissolved is stopped, nothing changed.
    @Test func anAsyncRescaleAfterTheMotionStoppedStillSettles() {
        for answerAfterDissolve in [false, true] {
            let log = SizedEncoder.Log()
            var rng = SplitMix64(seed: 10_02)
            let h = Self.makeThin(ladder: true, relief: false, viewerOffers: true, log: log)
            Self.move(h, &rng, ticks: 25)
            log.deferStarts = true
            var ticks = 0
            while log.pendingStarts.isEmpty && ticks < 25 * 14 {
                Self.move(h, &rng, ticks: 1)
                ticks += 1
            }
            #expect(log.pendingStarts.count == 1 && h.host.rescalePrep != nil, "setup: a step's encoder is starting")
            let generation = h.host.regionGeneration
            // The motion stops; the old stream serves the region meanwhile.
            h.run(untilUS: h.now + (answerAfterDissolve ? 12_000_000 : 300_000))
            if answerAfterDissolve { #expect(h.host.activeVideoRegionCount == 0, "setup: dissolved meanwhile") }
            log.pendingStarts.removeFirst()()
            if answerAfterDissolve {
                #expect(h.host.stats.videoMotionRescalesAbandoned == 1 && h.host.stats.videoMotionRescales == 0)
            } else {
                #expect(h.host.stats.videoMotionRescales == 1 && h.host.regionGeneration == generation &+ 1)
                #expect(h.host.regionMotionScalePercent < 100)
                // The screen is still: no capture comes, yet the new generation's START and sync
                // frame go once the gate allows (the tick sends what's owed).
                var waited = 0
                while !h.host.regionStartSent && h.host.activeVideoRegionCount == 1 && waited < 40 {
                    h.run(untilUS: h.now + 50_000)
                    h.host.tick(nowUS: h.now)
                    waited += 1
                }
                #expect(h.host.regionStartSent || h.host.activeVideoRegionCount == 0)
                #expect(h.host.regionStartSent, "the new generation started on a still screen (\(waited) × 50 ms)")
            }
            #expect(h.host.rescalePrep == nil)
            #expect(h.settle(maxSimMS: 120_000), "answer after dissolve \(answerAfterDissolve)")
            #expect(h.canvasMatchesFrame())
        }
    }

    /// A step whose encoder answers after the scale wanted moved on (75 % starting, then 50 % wanted)
    /// is dropped, and the latest target starts at once, not at the ladder's next step. One that
    /// answers while the Viewer is paused (PAUSE_HINT) sends nothing then; its sync frame is owed,
    /// and goes on resume.
    @Test func aSupersededRescaleStartsTheLatestTargetAndAPausedOneWaits() {
        let log = SizedEncoder.Log()
        var rng = SplitMix64(seed: 10_06)
        let h = Self.makeThin(ladder: false, relief: false, viewerOffers: true, bottleneck: false, log: log)
        Self.move(h, &rng, ticks: 10)
        #expect(h.host.activeVideoRegionCount == 1 && log.scales == [100], "setup: a full-size region")
        log.deferStarts = true
        h.host.motionScaleCeilingPercent = 75
        #expect(log.pendingStarts.count == 1 && log.scales.last == 75, "setup: 75 % starting")
        h.host.motionScaleCeilingPercent = 50  // (the scale wanted moves on while it starts)
        #expect(log.pendingStarts.count == 1, "one at a time")
        log.pendingStarts.removeFirst()()
        #expect(h.host.stats.videoMotionRescalesAbandoned == 1)
        #expect(log.pendingStarts.count == 1 && log.scales.last == 50, "the latest target starts at once: \(log.scales)")

        h.viewer.setContentPaused(true)
        h.run(untilUS: h.now + 100_000)
        #expect(h.host.contentPaused, "setup: paused")
        let framesBefore = h.host.stats.videoFramesSent
        log.pendingStarts.removeFirst()()
        #expect(h.host.stats.videoMotionRescales == 1 && h.host.regionMotionScalePercent == 50)
        h.run(untilUS: h.now + 600_000)
        #expect(h.host.stats.videoFramesSent == framesBefore, "nothing sent while paused")
        #expect(h.host.generationSkipSyncOwed && !h.host.regionStartSent, "the sync frame is owed")
        h.viewer.setContentPaused(false)
        h.run(untilUS: h.now + 100_000)
        Self.move(h, &rng, ticks: 2)
        #expect(h.host.regionStartSent && h.host.stats.videoFramesSent > framesBefore, "sent on resume")
    }

    /// A generation skip's new encoder keeps the motion scale the region runs at.
    @Test func aGenerationSkipKeepsTheMotionScale() {
        let log = SizedEncoder.Log()
        var rng = SplitMix64(seed: 10_03)
        let h = Self.makeThin(ladder: false, relief: false, viewerOffers: true, bottleneck: false, ceiling: 50, log: log)
        Self.move(h, &rng, ticks: 10)
        #expect(h.host.activeVideoRegionCount == 1 && log.scales == [50], "setup: the region at 50 %: \(log.scales)")
        h.host.beginGenerationSkip(nowUS: h.now)
        #expect(log.scales == [50, 50], "the skip's encoder starts at 50 % too: \(log.scales)")
        h.host.genSkipPrep = nil
    }

    /// A region forming 10 s after the last one ended starts the ladder over at full size.
    @Test func theLadderStartsOverAfterALongGap() {
        let log = SizedEncoder.Log()
        var rng = SplitMix64(seed: 10_04)
        let h = Self.makeThin(ladder: true, relief: false, viewerOffers: true, log: log)
        Self.move(h, &rng, ticks: 25 * 14)
        #expect(h.host.motionScaleLevelPercent < 100, "setup: stepped down")
        h.run(untilUS: h.now + 14_000_000)
        #expect(h.host.activeVideoRegionCount == 0, "setup: dissolved, then 10 s without a region")
        let before = log.scales.count
        Self.move(h, &rng, ticks: 5)
        #expect(log.scales.count > before && log.scales[before] == 100, "the next region forms at full size: \(log.scales)")
    }

    /// Wave 13A: HEVC-id frames held until the test releases them, one waiting at most (an encoder too
    /// slow for the captures: the engine skips them, `videoEncoderFullSkips`).
    final class SlowEncoder: VideoRegionEncoder {
        final class Log {
            var scales: [Int] = []
            /// The encoder started last (a rescale's starts at once here, and takes over).
            var live: SlowEncoder?
        }
        let log: Log
        private var scale = 100
        private var sent = false
        private var held: [Bool] = []
        private var onFrame: (([UInt8], Bool, [UInt8]?) -> Void)?
        init(log: Log) { self.log = log }
        var codecID: UInt8 { VideoCodec.hevc }
        var maxPendingFrames: Int { 1 }
        func setMotionScale(_ percent: Int) { scale = percent }
        var motionScalePercent: Int { scale }
        func start(width: Int, height: Int, onFrame: @escaping ([UInt8], Bool, [UInt8]?) -> Void) -> Bool {
            self.onFrame = onFrame
            log.scales.append(scale)
            log.live = self
            return true
        }
        func encode(bgra: UnsafeRawBufferPointer, forceSync: Bool, timeUS: UInt64) {
            held.append(!sent || forceSync)
        }
        /// The oldest held frame comes out.
        func release() {
            guard !held.isEmpty else { return }
            let sync = held.removeFirst()
            let config: [UInt8]? = sent ? nil : [UInt8(scale), 1, 2, 3]
            sent = true
            onFrame?([UInt8](repeating: 0x5A, count: sync ? 6_000 : 2_000), sync, config)
        }
        func stop() {
            onFrame = nil
            held.removeAll()
        }
    }

    /// Wave 13A, the 6K Mac mini over a LAN: an encoder that takes one of every three captures steps
    /// the motion scale down to 50 % — never over budget, no relief — and a region forming after the
    /// last dissolved, soon or after a long gap, keeps that level (the fast link's and the long gap's
    /// resets are for a level the link stepped).
    @Test func aFullEncoderStepsTheScaleDownOnALANAndTheNextRegionKeepsIt() {
        let log = SlowEncoder.Log()
        var rng = SplitMix64(seed: 13_01)
        let caps = WireCaps.videoHEVC | WireCaps.videoReducedHEVC
        let h = Harness(width: 1024, height: 512, video: true, hostCodecs: [VideoCodec.hevc],
                        encoderFactory: { _ in SlowEncoder(log: log) },
                        viewerDecoders: ViewerVideoDecoders(caps: caps) { _ in FlatDecoder() },
                        sendClock: true)
        h.host.motionScaleLadder = true
        h.host.thinLinkMotionRelief = true
        func move(ticks: Int) {
            for tick in 0..<ticks {
                h.frame.fillRandom(&rng)
                h.encodeFrame()
                if tick % 3 == 2 { log.live?.release() }
                h.run(untilUS: h.now + 40_000)
            }
        }
        // A LAN: the Viewer saw a second of 50 Mbit/s delivered (the LAN guard, for a minute).
        func readsFast() {
            h.host.linkEstimate.noteReceived(bytes: 1, viewerTUS: 1, nowUS: h.now, queued: false)
            h.host.linkEstimate.noteReceived(bytes: 6_250_001, viewerTUS: 1 + LinkEstimate.spanUS, nowUS: h.now,
                                             queued: false)
        }
        readsFast()
        move(ticks: 25 * 14)
        #expect(h.host.motionFitCapacityBps(nowUS: h.now) == nil, "setup: a fast link (the LAN guard)")
        #expect(h.host.stats.videoEncoderFullSkips > 100, "setup: \(h.host.stats.videoEncoderFullSkips) skipped")
        #expect(h.host.motionScaleLevelPercent == 50 && h.host.regionMotionScalePercent == 50, "\(log.scales)")
        #expect(h.host.stats.videoMotionScaleDowns == 3 && h.host.stats.videoMotionOverBudgetWindows == 0)
        #expect(!h.host.motionReliefActive && h.host.stats.videoMotionReliefOn == 0, "no relief on a fast link")
        for gapUS: UInt64 in [0, 12_000_000] {
            for _ in 0..<100 where h.host.activeVideoRegionCount > 0 {
                log.live?.release()
                h.run(untilUS: h.now + 100_000)
            }
            #expect(h.host.activeVideoRegionCount == 0, "setup: dissolved")
            h.run(untilUS: h.now + gapUS)
            readsFast()
            #expect(h.host.motionFitCapacityBps(nowUS: h.now) == nil, "setup: still a fast link")
            let before = log.scales.count
            let formed = h.host.stats.videoRegionsFormed
            for _ in 0..<100 where h.host.stats.videoRegionsFormed == formed { move(ticks: 1) }
            #expect(log.scales.count > before && log.scales[before] == 50,
                    "a region \(gapUS / 1_000_000) s after forms at 50 %: \(log.scales)")
        }
    }

    /// Wave 12B, forming thin: 1.2 s of whole-screen motion (one window, which can't step 2 or 4
    /// Mbit/s), still until the region dissolves, then motion until the next region forms.
    static func formAgain(bytesPerSecond: Int, fullBytes: Int = 30_000, bottleneck: Bool = true,
                          ladder: Bool = true, viewerOffers: Bool = true) -> (Harness, SizedEncoder.Log) {
        let log = SizedEncoder.Log()
        var rng = SplitMix64(seed: 12_02)
        let h = makeThin(ladder: ladder, relief: false, viewerOffers: viewerOffers, bottleneck: bottleneck,
                         bytesPerSecond: bytesPerSecond, fullBytes: fullBytes, log: log)
        move(h, &rng, ticks: 30)
        for _ in 0..<100 where h.host.activeVideoRegionCount > 0 { h.run(untilUS: h.now + 100_000) }
        for _ in 0..<100 where h.host.stats.videoRegionsFormed < 2 { move(h, &rng, ticks: 1) }
        return (h, log)
    }

    /// The session's first region forms before the Viewer has read the link, at full size; the next
    /// forms at the capacity's level: 50 % on 2 and 4 Mbit/s, a third on 1.2 (its first region's one
    /// window, far over the link, stepped it to 75 % on the rate controller's cap alone).
    @Test(arguments: [(250_000, 50), (500_000, 50), (150_000, 33)])
    func aRegionFormsThinOnAMeasuredThinLink(_ bytesPerSecond: Int, _ percent: Int) {
        let (h, log) = Self.formAgain(bytesPerSecond: bytesPerSecond)
        #expect(log.scales.first == 100 && log.scales.last == percent, "\(log.scales)")
        #expect(h.host.stats.videoRegionsFormedThin == 1 && h.host.motionScaleLevelPercent == percent)
    }

    /// Full size without two readings of the link lately (one 2 Mbit/s reading isn't the link
    /// measured), over 5 Mbit/s (8 Mbit/s, read twice), without a bottleneck (the LAN), without the
    /// toggle, or without the Viewer's bit.
    @Test func aRegionFormsFullSizeUnlessTheLinkIsMeasuredThin() {
        for readings in [1, 2] {
            let log = SizedEncoder.Log()
            var rng = SplitMix64(seed: 12_03)
            let h = Self.makeThin(ladder: true, relief: false, viewerOffers: true, bytesPerSecond: 250_000, log: log)
            for i in 0...UInt64(readings) {  // queued spans of 2 Mbit/s, a second apart
                h.host.linkEstimate.noteReceived(bytes: i * 250_000, viewerTUS: i * LinkEstimate.spanUS + 1,
                                                 nowUS: h.now, queued: true)
            }
            #expect(h.host.motionFitCapacityBps(nowUS: h.now) == 2_000_000, "setup: a thin capacity")
            Self.move(h, &rng, ticks: 5)
            #expect(log.scales.first == (readings == 2 ? 50 : 100), "\(readings) readings: \(log.scales)")
        }
        for (bps, fullBytes, bottleneck, ladder, offers) in [(1_000_000, 70_000, true, true, true),
                                                             (250_000, 30_000, false, true, true),
                                                             (250_000, 30_000, true, false, true),
                                                             (250_000, 30_000, true, true, false)] {
            let (h, log) = Self.formAgain(bytesPerSecond: bps, fullBytes: fullBytes, bottleneck: bottleneck,
                                          ladder: ladder, viewerOffers: offers)
            #expect(log.scales == [100, 100] && h.host.stats.videoRegionsFormedThin == 0,
                    "\(bps) B/s bottleneck \(bottleneck) ladder \(ladder) offers \(offers): \(log.scales)")
        }
    }

    /// With the motion scale stepped down, the relief's looser ceiling is lifted (50 % and QP 38
    /// together would soften twice); its stamp cap stays.
    @Test func reliefDoesntSoftenAScaledRegionTwice() {
        let log = SizedEncoder.Log()
        let h = Self.runThin(ladder: true, relief: true, viewerOffers: true, seconds: 14, log: log)
        #expect(h.host.regionMotionScalePercent < 100 && h.host.motionReliefActive, "setup: scaled, relief on")
        #expect(log.gapCaps.contains(HostEngine.motionReliefPTSGapCapUS), "the relief's stamp cap stays")
        #expect(!log.qpsByScale.contains { $0.scale < 100 && $0.qp == HostEngine.motionReliefMaxFrameQP },
                "\(log.qpsByScale)")
        #expect(h.host.regionMaxFrameQP == nil)

        let full = MotionScaleTests.SizedEncoder.Log()
        let unscaled = Self.runThin(ladder: false, relief: true, viewerOffers: true, seconds: 6, log: full)
        #expect(unscaled.host.regionMaxFrameQP == HostEngine.motionReliefMaxFrameQP, "unscaled: the relief's ceiling")
    }

    /// darko-display's Compressed hold (`regionQuietFloorTicks` 215, Wave 10A): ~5 s of stillness by the
    /// wall-time rule (2.1 s × 215 / 90). A 2.5 s pause keeps the region; 6 s dissolves it; without
    /// the floor, 2.5 s dissolves it.
    @Test func compressedsHoldKeepsARegionThroughAPauseOfAFewSeconds() {
        func run(floor: Int?, pauseUS: UInt64) -> Int {
            let log = SizedEncoder.Log()
            var rng = SplitMix64(seed: 10_05)
            let h = Self.makeThin(ladder: false, relief: false, viewerOffers: true, bottleneck: false, log: log)
            h.host.regionQuietFloorTicks = floor
            Self.move(h, &rng, ticks: 25)
            #expect(h.host.activeVideoRegionCount == 1, "setup: a region")
            h.run(untilUS: h.now + pauseUS)
            Self.move(h, &rng, ticks: 2)
            return h.host.stats.videoRegionsDissolved
        }
        #expect(h0QuietWallUS(215) > 4_900_000 && h0QuietWallUS(215) < 5_100_000)
        #expect(run(floor: 215, pauseUS: 2_500_000) == 0, "the hold keeps it through 2.5 s")
        #expect(run(floor: 215, pauseUS: 6_000_000) == 1, "6 s: gone")
        #expect(run(floor: nil, pauseUS: 2_500_000) == 1, "no hold: 2.1 s")
    }

    func h0QuietWallUS(_ ticks: Int) -> UInt64 {
        HostEngine.videoQuietUSLimit &* UInt64(ticks) / UInt64(HostEngine.videoQuietTicksLimit)
    }

    /// The resolution rung's capacity rules wait while a motion-scale step takes effect; its ACK-delay
    /// rule (the severe safeguard) doesn't.
    @Test func theRungWaitsForAMotionScaleStep() {
        func thinSecond(_ p: inout ScalePressure, _ i: Int, held: Bool, ackDelayUS: UInt64 = 0) -> Bool {
            p.noteSecond(ackSampleUS: UInt64(i), ackDelayUS: ackDelayUS, severeAckDelayUS: 500_000,
                         videoLinkMeasurements: i, videoRateBytesPerSecond: 100_000, videoLastDrainBytesPerSecond: 100_000,
                         linkCapacityBytesPerSecond: 100_000, linkCapacityReadings: i, pixels: 3840 * 2160,
                         capacityRulesHeld: held)
        }
        var p = ScalePressure()
        var fired = false
        for i in 1...4 { fired = fired || thinSecond(&p, i, held: false) }
        fired = fired || thinSecond(&p, 5, held: true)
        for i in 6...9 { fired = fired || thinSecond(&p, i, held: false) }
        #expect(!fired, "the held second started the thin streaks over")
        #expect(thinSecond(&p, 10, held: false), "five thin seconds after the step: the rung")

        var severe = ScalePressure()
        var slow = false
        for i in 1...ScalePressure.severeSeconds { slow = slow || thinSecond(&severe, i, held: true, ackDelayUS: 900_000) }
        #expect(slow && severe.firedBy == .slowAcks, "the ACK-delay rule counts on")
    }

    /// An app's ceiling (darko-display's Compressed mode) with the Viewer's bit: every region at it,
    /// with the ladder off.
    @Test func anAppsCeilingCodesEveryRegionAtIt() {
        let log = SizedEncoder.Log()
        let h = Self.runThin(ladder: false, relief: false, viewerOffers: true, bottleneck: false, seconds: 3,
                             ceiling: 75, log: log)
        #expect(!log.scales.isEmpty && log.scales.allSatisfy { $0 == 75 }, "\(log.scales)")
        #expect(h.host.regionMotionScalePercent == 75 || h.host.activeVideoRegionCount == 0)
    }

    @Test func aThinLinkStepsTheRegionDownInPlace() {
        let log = SizedEncoder.Log()
        let h = Self.runThin(ladder: true, relief: false, viewerOffers: true, log: log)
        #expect(h.host.reducedHEVCNegotiated)
        #expect(h.host.activeVideoRegionCount == 1, "one live region throughout")
        #expect(h.host.stats.videoMotionScaleDowns >= 1 && h.host.stats.videoMotionRescales >= 1,
                "downs \(h.host.stats.videoMotionScaleDowns) rescales \(h.host.stats.videoMotionRescales)")
        #expect(log.scales.first == 100 && log.scales.dropFirst().allSatisfy { $0 < 100 }, "\(log.scales)")
        #expect(h.host.regionMotionScalePercent < 100)
        #expect(h.host.stats.videoMotionScaleUps == 0, "no oscillation: \(log.scales)")
        // The motion stops: the region settles to the exact canvas as ever.
        #expect(h.settle(maxSimMS: 120_000))
        #expect(h.canvasMatchesFrame())
    }

    /// Wave 11, the live 5G case: an 8 Mbit/s link has room (it delivers over 6 Mbit/s), so the Wave
    /// 10A ladder never judged it, while the motion wants 14 Mbit/s. Judged on the fit, it steps down,
    /// to a level that fits, and stays.
    @Test func aLinkWithRoomWhoseMotionDoesntFitStepsDown() {
        let log = SizedEncoder.Log()
        var rng = SplitMix64(seed: 11_01)
        let h = Self.makeThin(ladder: true, relief: false, viewerOffers: true, bytesPerSecond: 1_000_000,
                              fullBytes: 70_000, log: log)
        var roomSeen = false
        for _ in 0..<14 {
            Self.move(h, &rng, ticks: 25)
            roomSeen = roomSeen || h.host.linkRoom.hasRoom
        }
        #expect(roomSeen, "setup: the link has room (as 5G did live)")
        #expect(h.host.stats.videoMotionScaleDowns >= 1 && h.host.regionMotionScalePercent < 100, "\(log.scales)")
        #expect(h.host.regionMotionScalePercent >= 67, "5G's floor: \(log.scales)")
        #expect(h.host.stats.videoMotionScaleUps == 0, "no oscillation: \(log.scales)")
        #expect(h.host.stats.videoMotionOverBudgetWindows >= 1, "judged over budget (one severe window steps)")
    }

    /// Wave 11.5, the rig's spinner-4k through the engine: 1.5 s of whole-screen motion whose frames
    /// want 16 × a 15 Mbit/s link, then only a spinner (a 64 × 64 corner, 10 times a second; its
    /// frames big for a second — the gate-starved stream catching up on the scroll, as VideoToolbox's
    /// did — then small). The gate starves the burst, so its one far-over window is judged after the
    /// motion stopped, and no longer steps the region (a step's sync frame over a page that has
    /// stopped). The same motion lasting steps it, judged while it moves; on 6 Mbit/s the burst
    /// alone still steps.
    @Test func oneShortBurstStepsOnlyAThinLinkOrWhileMoving() {
        func run(bytesPerSecond: Int, fullBytes: Int, burstTicks: Int) -> (downs: Int, over: Int, scales: [Int]) {
            let log = SizedEncoder.Log()
            var rng = SplitMix64(seed: 11_51)
            let h = Self.makeThin(ladder: true, relief: true, viewerOffers: true, bytesPerSecond: bytesPerSecond,
                                  fullBytes: fullBytes, log: log)
            Self.move(h, &rng, ticks: burstTicks)
            for i in 0..<60 {
                if i == 10 { log.fullBytes = 2_000 }
                h.frame.fillRect(x: 0, y: 0, w: 64, h: 64, &rng)
                h.encodeFrame(dirtyRects: [DirtyRect(x: 0, y: 0, width: 64, height: 64)])
                h.run(untilUS: h.now + 100_000)
            }
            return (h.host.stats.videoMotionScaleDowns, h.host.stats.videoMotionOverBudgetWindows, log.scales)
        }
        // 1.2 MB frames at 25 captures a second: 240 Mbit/s against 15; 480 KB: 96 against 6.
        let burst = run(bytesPerSecond: 1_875_000, fullBytes: 1_200_000, burstTicks: 38)
        #expect(burst.over >= 1, "setup: the burst is judged over budget: \(burst)")
        #expect(burst.downs == 0 && burst.scales == [100], "15 Mbit/s: one burst doesn't step: \(burst)")
        let lasting = run(bytesPerSecond: 1_875_000, fullBytes: 1_200_000, burstTicks: 250)
        #expect(lasting.downs >= 1, "15 Mbit/s: motion that lasts steps: \(lasting)")
        let thin = run(bytesPerSecond: 750_000, fullBytes: 480_000, burstTicks: 38)
        #expect(thin.downs >= 1, "6 Mbit/s: one far-over window steps: \(thin)")
    }

    /// Wave 11, `thinLinkHoldVideo`: on a measured link under 20 Mbit/s a region waits ~5 s past its
    /// motion before the lossless settle (Compressed's held settle, in any mode); without it, or on a
    /// fast link, the region settles as before.
    @Test func theHeldSettleWaitsOnAThinLinkOnly() {
        func stillToDissolveUS(hold: Bool, bottleneck: Bool) -> (us: UInt64, on: Int) {
            let log = SizedEncoder.Log()
            var rng = SplitMix64(seed: 11_02)
            let h = Self.makeThin(ladder: false, relief: false, viewerOffers: true, bottleneck: bottleneck, log: log)
            h.host.thinLinkHoldVideo = hold
            Self.move(h, &rng, ticks: 25 * 6)
            #expect(h.host.activeVideoRegionCount == 1, "setup: a live region")
            let still = h.now
            var waited: UInt64 = 0
            while h.host.activeVideoRegionCount == 1 && waited < 20_000_000 {
                h.run(untilUS: h.now + 100_000)
                h.host.tick(nowUS: h.now)
                waited = h.now - still
            }
            return (waited, h.host.stats.thinLinkHoldVideoOn)
        }
        let held = stillToDissolveUS(hold: true, bottleneck: true)
        let plain = stillToDissolveUS(hold: false, bottleneck: true)
        let lan = stillToDissolveUS(hold: true, bottleneck: false)
        #expect(held.on >= 1 && plain.on == 0 && lan.on == 0, "in force on the thin link only")
        #expect(held.us >= 4_500_000, "held ~5 s past the motion: \(held.us / 1000) ms")
        #expect(plain.us < held.us && lan.us < held.us, "plain \(plain.us / 1000) ms, LAN \(lan.us / 1000) ms")
    }

    /// Fable: the LAN guard reads the link's best in the last minute. Live home Wi-Fi's queued
    /// readings fell to 13.5, then 8.6 Mbit/s in a stall while it had delivered 50: fast all the
    /// same (nil), so never judged; a link that delivered no more than 28 Mbit/s is judged on the
    /// higher of its queued reading and its delivery, never under a lower queued one.
    @Test func theLANGuardReadsTheMinutesBestDelivery() {
        let fast = HostEngine.motionFitCapacity(cap: 20_000_000, headroom: false, rate: 2_500_000,
                                                deliveredPeakBps: 50_330_000, recentQueuedBps: 8_610_000,
                                                deliveredBps: 9_000_000)
        #expect(fast == nil, "delivered 50 Mbit/s within the minute: a fast link, whatever it reads now")
        let fiveG = HostEngine.motionFitCapacity(cap: 9_000_000, headroom: false, rate: 1_300_000,
                                                 deliveredPeakBps: 12_000_000, recentQueuedBps: 8_000_000,
                                                 deliveredBps: 10_500_000)
        #expect(fiveG == 10_500_000, "the delivery beats a lower queued reading")
        #expect(HostEngine.motionFitCapacity(cap: 9_000_000, headroom: false, rate: 1_300_000,
                                             deliveredPeakBps: 0, recentQueuedBps: 0, deliveredBps: 0) == 9_000_000,
                "no reading: the cap")
        // Astra: a quiet desktop's unqueued 0.5 Mbit/s under a 24 Mbit/s cap with a measured drain is
        // not the link: the cap stands (delivery only ever raises it).
        #expect(HostEngine.motionFitCapacity(cap: 24_000_000, headroom: false, rate: 3_500_000,
                                             deliveredPeakBps: 500_000, recentQueuedBps: 0,
                                             deliveredBps: 500_000) == 24_000_000, "a quiet desktop: the cap")
        #expect(HostEngine.motionFitCapacity(cap: nil, headroom: false, rate: 0, deliveredPeakBps: 0,
                                             recentQueuedBps: 0, deliveredBps: 0) == nil, "uncapped")
        #expect(HostEngine.motionFitCapacity(cap: 9_000_000, headroom: true, rate: 1_300_000, deliveredPeakBps: 0,
                                             recentQueuedBps: 0, deliveredBps: 0) == nil, "the headroom unlock")

        // The estimate itself: a 50 Mbit/s second, then queued readings at 13.5 Mbit/s 20 s on.
        var e = LinkEstimate()
        var bytes: UInt64 = 0
        var t: UInt64 = 1_000_000
        func report(_ add: UInt64, queued: Bool) {
            bytes += add
            e.noteReceived(bytes: bytes, viewerTUS: t, nowUS: t, queued: queued)
            t += 1_000_000
        }
        report(0, queued: false)
        report(6_290_000, queued: false) // 50.3 Mbit/s delivered
        t += 20_000_000
        for _ in 0..<4 { report(1_687_000, queued: true) } // 13.5 Mbit/s queued
        #expect(e.deliveredPeakBytesPerSecond(nowUS: t) * 8 > MotionScaleLadder.maxCapBps)
        #expect(e.recentCapacityReadings(nowUS: t) >= 2)
        #expect(HostEngine.motionFitCapacity(cap: 20_000_000, headroom: false, rate: 2_500_000,
                                             deliveredPeakBps: e.deliveredPeakBytesPerSecond(nowUS: t) * 8,
                                             recentQueuedBps: e.recentCapacityBytesPerSecond(nowUS: t) * 8,
                                             deliveredBps: e.deliveredBytesPerSecond(nowUS: t) * 8) == nil,
                "the LAN in a stall stays at full size")
        // A minute on, the 50 Mbit/s second is gone: the link is judged on what it reads.
        t += 61_000_000
        #expect(e.deliveredPeakBytesPerSecond(nowUS: t) == 0)
    }

    /// Astra, Sol: the held settle needs the link itself measured lately — a receiver's capacity
    /// reading or a backlogged window's drain. A backoff on the queue's delay alone (Wi-Fi jitter:
    /// no backlog, a 200 ms queue) sets the rate controller's rate with neither: nothing held.
    @Test func aDelayOnlyBackoffHoldsNothing() {
        let h = Harness(width: 256, height: 256, video: true)
        h.host.thinLinkHoldVideo = true
        var c = VideoRateController()
        var now: UInt64 = 1_000_000
        for _ in 0..<120 {
            now += 16_667
            c.noteHanded(450)
            _ = c.observe(nowUS: now, backlogBytes: 0, networkQueueUS: 200_000)
        }
        #expect(c.rate > 0 && c.lastLinkMeasurementUS == 0, "setup: a delay-only backoff, no drain measured")
        h.host.videoRate = c
        h.host.updateThinLinkHoldVideo(nowUS: now)
        #expect(!h.host.thinLinkHoldVideoActive && h.host.stats.thinLinkHoldVideoOn == 0, "Wi-Fi jitter holds nothing")
        // A backlogged window measures the drain: now it holds (the capacity is the cap, under 20 Mbit/s).
        for _ in 0..<120 {
            now += 16_667
            c.noteHanded(20_000)
            _ = c.observe(nowUS: now, backlogBytes: 400_000, networkQueueUS: 10_000)
        }
        #expect(c.lastLinkMeasurementUS != 0, "setup: a drain measured")
        h.host.videoRate = c
        h.host.updateThinLinkHoldVideo(nowUS: now)
        #expect(h.host.thinLinkHoldVideoActive, "a measured link under 20 Mbit/s: held")
    }

    /// Off, without the Viewer's bit (even with an app's ceiling: an older Viewer would show a reduced    /// Off, without the Viewer's bit (even with an app's ceiling: an older Viewer would show a reduced
    /// stream at its coded size), or on a link without a bottleneck: every region at full size.
    @Test func neverWithoutTheToggleTheViewersBitOrAThinLink() {
        for (ladder, offers, bottleneck) in [(false, true, true), (true, false, true), (true, true, false)] {
            let log = SizedEncoder.Log()
            let h = Self.runThin(ladder: ladder, relief: false, viewerOffers: offers, bottleneck: bottleneck,
                                 seconds: 10, ceiling: offers ? nil : 50, log: log)
            #expect(log.scales.allSatisfy { $0 == 100 }, "ladder \(ladder) offers \(offers) bottleneck \(bottleneck): \(log.scales)")
            #expect(h.host.stats.videoMotionRescales == 0 && h.host.regionMotionScalePercent == 100)
        }
    }

    /// Relief: over budget on a link with no room, the encoder gets the 50 ms stamp-gap cap and QP 38;
    /// once the motion stops (1 s still) both go back. Off: neither.
    @Test(arguments: [true, false])
    func reliefWhileOverBudgetAndBackOnceStill(_ on: Bool) {
        let log = SizedEncoder.Log()
        let h = Self.runThin(ladder: false, relief: on, viewerOffers: true, seconds: 6, log: log)
        guard on else {
            #expect(h.host.stats.videoMotionReliefOn == 0 && !h.host.motionReliefActive)
            #expect(!log.qps.contains(HostEngine.motionReliefMaxFrameQP))
            #expect(!log.gapCaps.contains(HostEngine.motionReliefPTSGapCapUS))
            return
        }
        #expect(h.host.motionReliefActive && h.host.stats.videoMotionReliefOn == 1)
        #expect(log.qps.last == HostEngine.motionReliefMaxFrameQP, "\(log.qps)")
        #expect(log.gapCaps.last == HostEngine.motionReliefPTSGapCapUS, "\(log.gapCaps)")
        // Still: no new captures.
        h.run(untilUS: h.now + 1_500_000)
        h.host.tick(nowUS: h.now)
        #expect(!h.host.motionReliefActive && h.host.stats.videoMotionReliefOff == 1)
        #expect(log.qps.last == .some(nil) || h.host.activeVideoRegionCount == 0, "\(log.qps)")
        #expect(log.gapCaps.last == .some(nil) || h.host.activeVideoRegionCount == 0, "\(log.gapCaps)")
    }
}
