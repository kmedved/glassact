import Foundation
import IOSurface
import Testing
@testable import GlassActCore
import GlassActTestSupport

/// The pre-tick ring (`SurfacePresenter(preTick: true)`, §5 "Pre-tick prep",
/// Wave 8.2): frames are prepared as they land and flipped on the next tick;
/// the surface on screen, the one flipped away from this tick and one the
/// window server still uses are never written (one it holds past the grace
/// ticks is replaced, not overwritten); every flipped surface is the picture
/// it was prepared from.
@Suite struct SurfacePresenterRingTests {
    /// The window server's use of surfaces, as the test decides it. It keeps
    /// its own reference to a surface it holds, as the real one does (so a
    /// surface the ring lets go of can't be freed and its identity reused).
    final class FakeWindowServer: @unchecked Sendable {
        private var held: [ObjectIdentifier: IOSurface] = [:]
        func hold(_ surface: IOSurface) { held[ObjectIdentifier(surface)] = surface }
        func release(_ surface: IOSurface) { held[ObjectIdentifier(surface)] = nil }
        func check(_ surface: IOSurface) -> Bool { held[ObjectIdentifier(surface)] != nil }
    }

    /// The surface's colour space tag (`SurfacePresenter.tagSRGB`).
    static func colorSpace(_ surface: IOSurface) -> CFTypeRef? {
        IOSurfaceCopyValue(surface, kIOSurfaceColorSpace)
    }

    static func bytes(_ surface: IOSurface) -> [UInt8] {
        surface.lock(options: .readOnly, seed: nil)
        defer { surface.unlock(options: .readOnly, seed: nil) }
        let w = surface.width, h = surface.height
        var out = [UInt8](repeating: 0, count: w * h * 4)
        out.withUnsafeMutableBytes { dst in
            for y in 0..<h {
                dst.baseAddress!.advanced(by: y * w * 4)
                    .copyMemory(from: surface.baseAddress.advanced(by: y * surface.bytesPerRow), byteCount: w * 4)
            }
        }
        return out
    }

    /// What the present path should show now: the canvas, with the overlay
    /// where a tile shows video.
    static func composite(_ h: Harness, _ grid: TileGrid) -> [UInt8] {
        var out = [UInt8](repeating: 0, count: grid.width * grid.height * 4)
        _ = h.viewer.withPresentSources { canvas, overlay, shows in
            out.withUnsafeMutableBytes { dst in
                for t in 0..<grid.count {
                    let (x, y, tw, th) = grid.rect(of: t)
                    let src = overlay != nil && shows(t) ? overlay! : canvas
                    for r in y..<(y + th) {
                        dst.baseAddress!.advanced(by: (r * grid.width + x) * 4)
                            .copyMemory(from: src.baseAddress!.advanced(by: (r * grid.width + x) * 4), byteCount: tw * 4)
                    }
                }
            }
        }
        return out
    }

    static func settled(_ seed: UInt64, width: Int = 320, height: Int = 256, video: Bool = false) -> (Harness, SplitMix64) {
        var rng = SplitMix64(seed: seed)
        let h = Harness(width: width, height: height, video: video)
        h.frame.fillRandom(&rng)
        h.encodeFrame()
        #expect(h.settle(maxSimMS: 120_000))
        return (h, rng)
    }

    static func change(_ h: Harness, _ rng: inout SplitMix64, count: Int = 2) {
        _ = h.mutateRandomRects(&rng, count: count)
        h.encodeFrame()
        h.run(untilUS: h.now + 16_000)
    }

    /// Prepared as it lands, flipped by the next tick, which is all the tick
    /// does; idle afterwards.
    @Test func aPreparedFrameFlipsOnTheNextTick() throws {
        var (h, rng) = Self.settled(91)
        let grid = TileGrid(width: 320, height: 256)
        let presenter = SurfacePresenter(grid: grid, preTick: true)
        #expect(presenter.tick() == nil, "nothing prepared yet")
        #expect(presenter.prepare(from: h.viewer) == .ready, "a new ring copies the canvas at once")
        let first = try #require(presenter.tick())
        #expect(Self.bytes(first.surface) == Self.composite(h, grid))
        #expect(presenter.tick() == nil && presenter.prepare(from: h.viewer) == .idle, "idle: nothing to do")

        for _ in 0..<20 {
            Self.change(h, &rng)
            #expect(h.viewer.hasPendingPresent)
            #expect(presenter.prepare(from: h.viewer) == .ready)
            let expected = Self.composite(h, grid)
            let frame = try #require(presenter.tick(), "the next tick flips the prepared frame")
            #expect(Self.bytes(frame.surface) == expected)
            #expect(!frame.captureTimestampsUS.isEmpty, "its glass-to-glass samples ride along")
            #expect(presenter.tick() == nil, "one flip per prepared frame")
        }
        let stats = presenter.ringStats
        #expect(stats.tickFlips == 21 && stats.lateFlips == 0 && stats.deferred == 0)
        #expect(presenter.ringRoles().filter { $0 == .front }.count == 1)
    }

    /// Random interleavings of changes, prepares and ticks, with the window
    /// server holding surfaces for a tick or two after they're flipped away
    /// from: a prepare never writes the surface on screen, the one flipped
    /// away from since the last tick, or one still in use; and every flipped
    /// surface shows exactly the picture of its (last) prepare.
    @Test(arguments: [92, 93, 94] as [UInt64])
    func theShownAndJustFlippedSurfacesAreNeverWritten(seed: UInt64) {
        var (h, rng) = Self.settled(seed)
        let grid = TileGrid(width: 320, height: 256)
        let server = FakeWindowServer()
        let presenter = SurfacePresenter(grid: grid, preTick: true, inUse: { server.check($0) })
        var ticks = 0
        var front: IOSurface?
        var flippedAwayAt: [ObjectIdentifier: Int] = [:]
        var holdTicks: [ObjectIdentifier: Int] = [:] // the window server releases it this many ticks later
        var expected: [ObjectIdentifier: [UInt8]] = [:]
        var flips = 0, writes = 0, waits = 0
        func checkedPrepare(_ step: Int) {
            // Protected now: shown, flipped away from since the last tick,
            // or still used by the window server.
            var guarded: [(IOSurface, UInt32)] = []
            for s in presenter.ringSurfaces {
                let id = ObjectIdentifier(s)
                if s === front || flippedAwayAt[id] == ticks || server.check(s) { guarded.append((s, s.seed)) }
            }
            let result = presenter.prepare(from: h.viewer)
            for (s, seed) in guarded {
                #expect(s.seed == seed, "step \(step): prepare wrote a protected surface")
            }
            if result == .ready || result == .readyLate {
                writes += 1
                let roles = presenter.ringRoles()
                let index = roles.firstIndex(of: .prepared)!
                expected[ObjectIdentifier(presenter.ringSurfaces[index])] = Self.composite(h, grid)
            }
            if result == .deferred { waits += 1 }
        }
        for step in 0..<600 {
            switch rng.int(0..<6) {
            case 0, 1:
                Self.change(h, &rng, count: rng.int(1..<3))
            case 2, 3:
                checkedPrepare(step)
            default:
                ticks += 1
                // The window server lets go of surfaces as their hold runs out.
                for s in presenter.ringSurfaces {
                    let id = ObjectIdentifier(s)
                    if let at = flippedAwayAt[id], ticks >= at + (holdTicks[id] ?? 0) { server.release(s) }
                }
                guard let frame = presenter.tick() else { continue }
                flips += 1
                #expect(Self.bytes(frame.surface) == expected[ObjectIdentifier(frame.surface)],
                        "step \(step): a flipped surface isn't the picture it was prepared from")
                if let old = front {
                    let id = ObjectIdentifier(old)
                    flippedAwayAt[id] = ticks
                    holdTicks[id] = rng.int(0..<7) // (under the grace ticks)
                    if holdTicks[id]! > 0 { server.hold(old) }
                }
                front = frame.surface
                server.hold(frame.surface)
                if presenter.needsPrepare { checkedPrepare(step) } // the tick's retry
            }
        }
        #expect(flips > 60 && writes > 60)
        #expect(waits > 0, "setup: some prepares must find every surface protected")
        #expect(presenter.ringStats.inUseWaits > 0, "setup: the window server must hold some surfaces")
        #expect(presenter.ringStats.inUseReplaced == 0, "held under the grace ticks: waited for, never replaced")
    }

    /// Changes landing again before the tick fold into the frame already
    /// prepared: one flip, the newest picture, every capture time.
    @Test func changesBeforeTheTickFoldIntoThePreparedFrame() throws {
        var (h, rng) = Self.settled(95)
        let grid = TileGrid(width: 320, height: 256)
        let presenter = SurfacePresenter(grid: grid, preTick: true)
        _ = presenter.prepare(from: h.viewer)
        _ = presenter.tick()
        Self.change(h, &rng)
        #expect(presenter.prepare(from: h.viewer) == .ready)
        let roles = presenter.ringRoles()
        let prepared = presenter.ringSurfaces[roles.firstIndex(of: .prepared)!]
        Self.change(h, &rng)
        Self.change(h, &rng)
        #expect(presenter.prepare(from: h.viewer) == .ready)
        #expect(presenter.ringRoles() == roles, "the same surface, still waiting for the tick")
        let frame = try #require(presenter.tick())
        #expect(frame.surface === prepared)
        #expect(Self.bytes(frame.surface) == Self.composite(h, grid))
        #expect(frame.captureTimestampsUS.count >= 3, "every change's capture time")
        #expect(presenter.ringStats.coalesced == 1)
    }

    /// A tick that lands while the next frame is being copied finds nothing
    /// to flip; the copy then reports itself late, and `takeLate` flips it at
    /// once rather than a tick later. The surface it flipped away from is
    /// protected until the next tick, like one a tick flipped away from.
    @Test func aTickMidCopyGetsTheFrameFlippedLate() throws {
        var (h, rng) = Self.settled(96)
        let grid = TileGrid(width: 320, height: 256)
        let presenter = SurfacePresenter(grid: grid, preTick: true)
        _ = presenter.prepare(from: h.viewer)
        _ = presenter.tick()
        Self.change(h, &rng)
        var tickDuringCopy: SurfacePresenter.Frame?? = .none
        presenter.duringCopyForTests = { tickDuringCopy = .some(presenter.tick()) }
        #expect(presenter.prepare(from: h.viewer) == .readyLate)
        presenter.duringCopyForTests = nil
        #expect(tickDuringCopy! == nil, "the tick mid-copy had nothing to flip")
        let frame = try #require(presenter.takeLate())
        #expect(Self.bytes(frame.surface) == Self.composite(h, grid))
        #expect(presenter.takeLate() == nil && presenter.tick() == nil, "flipped once")
        #expect(presenter.ringStats.lateFlips == 1)
        // That tick (the one above) let the surface flipped away from mid-
        // interval go; flip again, then a prepare before the next tick must
        // leave the surface just flipped away from alone.
        Self.change(h, &rng)
        #expect(presenter.prepare(from: h.viewer) == .ready, "an ordinary prepare: no tick mid-copy")
        let next = try #require(presenter.tick())
        #expect(next.surface !== frame.surface)
        Self.change(h, &rng)
        let seed = frame.surface.seed
        #expect(presenter.prepare(from: h.viewer) == .ready)
        #expect(frame.surface.seed == seed, "flipped away from on this tick: not written")
        let late = SurfacePresenter(grid: grid, preTick: true)
        _ = late.prepare(from: h.viewer)
        _ = late.tick()
        Self.change(h, &rng)
        late.duringCopyForTests = { _ = late.tick() }
        #expect(late.prepare(from: h.viewer) == .readyLate)
        late.duringCopyForTests = nil
        let lateFrame = try #require(late.takeLate())
        let movedAway = late.ringSurfaces[late.ringRoles().firstIndex(of: .retired)!]
        let movedSeed = movedAway.seed
        Self.change(h, &rng)
        #expect(late.prepare(from: h.viewer) == .ready)
        #expect(movedAway.seed == movedSeed, "flipped away from by a late flip, with no tick since: not written")
        #expect(lateFrame.surface !== movedAway)
    }

    /// The window server still using every surface it saw: prepares wait
    /// (`needsPrepare`) until one is released; one it holds past the grace
    /// ticks gives its slot to a fresh surface and is never written, so the
    /// picture can't freeze and the window server's pixels can't tear.
    @Test func aSurfaceTheWindowServerStillUsesWaits() throws {
        var (h, rng) = Self.settled(97)
        let grid = TileGrid(width: 320, height: 256)
        let server = FakeWindowServer()
        let presenter = SurfacePresenter(grid: grid, preTick: true, inUse: { server.check($0) })
        // Every surface has been shown (ticks 1–4; the first three flipped away from at ticks 2–4).
        for _ in 0..<SurfacePresenter.ringSize {
            Self.change(h, &rng)
            #expect(presenter.prepare(from: h.viewer) == .ready)
            let frame = try #require(presenter.tick())
            server.hold(frame.surface)
        }
        Self.change(h, &rng)
        #expect(presenter.prepare(from: h.viewer) == .deferred)
        #expect(presenter.needsPrepare)
        let seeds = presenter.ringSurfaces.map(\.seed)
        for _ in 0..<3 {
            #expect(presenter.tick() == nil)
            #expect(presenter.prepare(from: h.viewer) == .deferred)
        }
        #expect(presenter.ringSurfaces.map(\.seed) == seeds, "nothing written while every surface is in use")
        // Released: the next prepare goes ahead, with everything since.
        let released = presenter.ringSurfaces[presenter.ringRoles().firstIndex(of: .retired)!]
        server.release(released)
        #expect(presenter.prepare(from: h.viewer) == .readyLate,
                "the ticks that found it waiting want it flipped as soon as it's ready")
        #expect(!presenter.needsPrepare)
        let frame = try #require(presenter.tick()) // (tick 8)
        #expect(frame.surface === released)
        #expect(Self.bytes(frame.surface) == Self.composite(h, grid))
        server.hold(frame.surface)
        // Stuck: every surface held for good. The one held longest (flipped away
        // from at tick 3) is replaced on the first tick past the grace ticks.
        let held = presenter.ringSurfaces.map { (surface: $0, seed: $0.seed, bytes: Self.bytes($0)) }
        Self.change(h, &rng)
        var result = presenter.prepare(from: h.viewer)
        var ticks = 0
        while result == .deferred && ticks < 20 {
            _ = presenter.tick()
            ticks += 1
            result = presenter.prepare(from: h.viewer)
        }
        #expect(result == .readyLate)
        #expect(ticks == 4 && presenter.ringStats.inUseReplaced == 1,
                "replaced only once the grace ticks ran out (tick 12, past 3 + 8)")
        for (i, s) in held.enumerated() {
            #expect(s.surface.seed == s.seed && Self.bytes(s.surface) == s.bytes,
                    "surface \(i), still in use, was written")
        }
        let index = try #require(presenter.ringRoles().firstIndex(of: .prepared))
        let fresh = presenter.ringSurfaces[index]
        #expect(index == 1 && !held.contains { $0.surface === fresh }, "a fresh surface in the held one's slot")
        #expect(!presenter.ringSurfaces.contains { $0 === held[1].surface }, "the ring let go of the held one")
        #expect(fresh.pixelFormat == 0x4247_5241 && fresh.width == grid.width && fresh.height == grid.height)
        let tag = try #require(Self.colorSpace(fresh), "tagged sRGB, as the ring's others are")
        let othersTag = try #require(Self.colorSpace(held[0].surface))
        #expect(CFEqual(tag, othersTag))
        let replaced = try #require(presenter.takeLate())
        #expect(replaced.surface === fresh)
        #expect(Self.bytes(fresh) == Self.composite(h, grid), "its first copy is whole")
    }

    /// A window server that never lets go of a surface it showed: each one,
    /// held past the grace ticks, gives its slot to a fresh surface (made as
    /// the others are, whole-copied) and is never written again, so its pixels
    /// stay those it showed, and frames keep flowing. The first two slots are
    /// surfaces made ahead (Wave 8.3), replaced like the rest.
    @Test func surfacesHeldForeverAreReplacedNotOverwritten() throws {
        var (h, rng) = Self.settled(100)
        let grid = TileGrid(width: 320, height: 256)
        let server = FakeWindowServer()
        let madeAhead = SurfacePresenter.PreparedSurfaces(grid: grid)
        let presenter = SurfacePresenter(grid: grid, reusing: madeAhead, preTick: true, inUse: { server.check($0) })
        #expect(presenter.reusedPreparedSurfaces)
        #expect(presenter.ringSurfaces.count == SurfacePresenter.ringSize)
        #expect(presenter.ringSurfaces[0] === madeAhead.surfaces[0] && presenter.ringSurfaces[1] === madeAhead.surfaces[1])
        let tag = try #require(Self.colorSpace(presenter.ringSurfaces[2]))
        var shown: [(surface: IOSurface, seed: UInt32, bytes: [UInt8])] = []
        var flippedAwayAt: [ObjectIdentifier: Int] = [:]
        var front: IOSurface?
        var ticks = 0, deferrals = 0, lastFlip = 0
        func prepare(_ step: Int) {
            let before = presenter.ringSurfaces
            if presenter.prepare(from: h.viewer) == .deferred { deferrals += 1 }
            for (i, s) in presenter.ringSurfaces.enumerated() where s !== before[i] {
                // (`Ring.inUseGraceTicks` is 8: replaced on a tick after flipped-away + 8)
                let at = flippedAwayAt[ObjectIdentifier(before[i])] ?? Int.max
                #expect(at < ticks - 8, "step \(step): slot \(i) replaced \(ticks - at) ticks after its flip")
                #expect(s.pixelFormat == 0x4247_5241 && Self.colorSpace(s).map { CFEqual($0, tag) } == true,
                        "step \(step): made as the ring's other surfaces are")
            }
        }
        for step in 0..<120 {
            Self.change(h, &rng)
            prepare(step)
            ticks += 1
            var frame = presenter.tick()
            if frame == nil, presenter.needsPrepare {
                prepare(step) // the tick's retry
                frame = presenter.takeLate()
            }
            guard let frame else { continue }
            #expect(!shown.contains { $0.surface === frame.surface }, "step \(step): a held surface shown again")
            #expect(Self.bytes(frame.surface) == Self.composite(h, grid), "step \(step): not the picture prepared")
            if let front { flippedAwayAt[ObjectIdentifier(front)] = ticks }
            front = frame.surface
            server.hold(frame.surface)
            shown.append((frame.surface, frame.surface.seed, Self.bytes(frame.surface)))
            lastFlip = step
        }
        for (i, s) in shown.enumerated() {
            #expect(s.surface.seed == s.seed && Self.bytes(s.surface) == s.bytes,
                    "shown surface \(i), still in use, was written")
        }
        let stats = presenter.ringStats
        #expect(shown.count > 30 && lastFlip >= 110, "frames keep flowing")
        #expect(stats.inUseReplaced == shown.count - SurfacePresenter.ringSize,
                "every flip after the first four is onto a fresh surface")
        #expect(deferrals > 0 && stats.inUseWaits > 0, "within the grace ticks a held surface is waited for")
        #expect(!presenter.ringSurfaces.contains { $0 === madeAhead.surfaces[0] || $0 === madeAhead.surfaces[1] })
    }

    /// Video in part of the screen: the ring's copies composite the overlay
    /// exactly as the two-surface blit does.
    @Test func ringFramesMatchTheVideoComposite() throws {
        var (h, rng) = Self.settled(98, width: 640, height: 640, video: true)
        let grid = TileGrid(width: 640, height: 640)
        let presenter = SurfacePresenter(grid: grid, preTick: true)
        let motion = DirtyRect(x: 64, y: 64, width: 384, height: 384)
        var flips = 0
        for tick in 0..<40 {
            h.frame.fillRect(x: motion.x, y: motion.y, w: motion.width, h: motion.height, &rng)
            var rects = [motion]
            if tick % 6 == 5 {
                h.frame.fillRect(x: 512, y: 128 + 64 * (tick % 4), w: 64, h: 64, &rng)
                rects.append(DirtyRect(x: 512, y: 128 + 64 * (tick % 4), width: 64, height: 64))
            }
            h.encodeFrame(dirtyRects: rects)
            h.run(untilUS: h.now + 16_667)
            guard presenter.prepare(from: h.viewer) != .idle else { continue }
            let expected = Self.composite(h, grid)
            let frame = try #require(presenter.tick())
            flips += 1
            #expect(Self.bytes(frame.surface) == expected, "tick \(tick)")
        }
        #expect(flips > 10)
        #expect(h.viewer.stats.videoFramesApplied > 0, "setup: the motion must run as video")
    }

    @Test func mismatchedGridPreparesNothing() {
        let h = Harness(width: 320, height: 256)
        let presenter = SurfacePresenter(grid: TileGrid(width: 640, height: 480), preTick: true)
        #expect(presenter.prepare(from: h.viewer) == .idle)
        #expect(presenter.tick() == nil && !presenter.needsPrepare)
    }

    // MARK: - With the playout pacer

    /// Sustained jittery video: a frame the pacer holds isn't flipped before
    /// its playout time, isn't overwritten by a newer change (that one waits
    /// its turn), and input releases it at once.
    @Test func aPacedFrameWaitsItsTurn() throws {
        var (h, rng) = Self.settled(99, width: 640, height: 640, video: true)
        let grid = TileGrid(width: 640, height: 640)
        let presenter = SurfacePresenter(grid: grid, preTick: true, playout: MotionPlayoutPacer())
        let full = DirtyRect(x: 0, y: 0, width: 640, height: 640)
        let corner = DirtyRect(x: 0, y: 0, width: 64, height: 64)
        var heldThenFlipped = 0, deferredBehindHeld = 0
        var releasedByInput = false
        for i in 0..<70 {
            h.frame.fillRect(x: 0, y: 0, w: 640, h: 640, &rng)
            let captureUS = h.now
            h.encodeFrame(dirtyRects: [full])
            h.run(untilUS: h.now + 16_667)
            // Arrivals 20 ms after capture, every other one 9 ms later still:
            // once the pacer engages, the early ones wait about 9 ms.
            let arrival = captureUS + 20_000 + (i % 2 == 1 ? 9_000 : 0)
            _ = presenter.prepare(from: h.viewer, nowUS: arrival)
            guard presenter.ringRoles().contains(.prepared) else { continue }
            if presenter.tick(nowUS: arrival + 1) != nil { continue } // flipped at once
            // Held for its playout time.
            let held = presenter.ringSurfaces[presenter.ringRoles().firstIndex(of: .prepared)!]
            if i == 30 || i == 40 {
                // A newer change lands meanwhile: it waits behind the held
                // frame instead of overwriting it.
                h.frame.fillRect(x: 0, y: 0, w: 64, h: 64, &rng)
                h.encodeFrame(dirtyRects: [corner])
                h.run(untilUS: h.now + 2_000)
                let seed = held.seed
                if presenter.prepare(from: h.viewer, nowUS: arrival + 3_000) == .deferred { deferredBehindHeld += 1 }
                #expect(held.seed == seed, "iteration \(i): a held frame was overwritten")
                #expect(presenter.needsPrepare)
            }
            if i >= 50 && !releasedByInput {
                presenter.noteInput(nowUS: arrival + 4_000)
                releasedByInput = presenter.tick(nowUS: arrival + 5_000)?.surface === held
                #expect(releasedByInput, "input releases a held frame on the next tick")
            } else {
                #expect(presenter.tick(nowUS: arrival + 16_667)?.surface === held,
                        "iteration \(i): the held frame flips by the next frame's tick")
                heldThenFlipped += 1
            }
            if presenter.needsPrepare { _ = presenter.prepare(from: h.viewer, nowUS: arrival + 16_668) }
        }
        #expect(h.viewer.stats.videoFramesApplied > 30, "setup: the motion must run as video")
        let stats = presenter.ringStats
        #expect(stats.pacedFrames > 10, "the pacer engaged on sustained jittery video")
        #expect(heldThenFlipped > 10 && stats.heldTicks >= heldThenFlipped)
        #expect(stats.holdUS / UInt64(max(stats.pacedFrames, 1)) <= 16_667, "never more than a frame")
        #expect(deferredBehindHeld == 2)
        #expect(releasedByInput)
    }

    /// Off (no pacer), the same stream never waits: every prepared frame
    /// flips on the first tick after it.
    @Test func withoutThePacerNothingWaits() {
        var (h, rng) = Self.settled(99, width: 640, height: 640, video: true)
        let grid = TileGrid(width: 640, height: 640)
        let presenter = SurfacePresenter(grid: grid, preTick: true)
        let motion = DirtyRect(x: 0, y: 0, width: 640, height: 640)
        for i in 0..<30 {
            h.frame.fillRect(x: motion.x, y: motion.y, w: motion.width, h: motion.height, &rng)
            let captureUS = h.now
            h.encodeFrame(dirtyRects: [motion])
            h.run(untilUS: h.now + 16_667)
            let arrival = captureUS + 20_000 + (i % 2 == 1 ? 9_000 : 0)
            if presenter.prepare(from: h.viewer, nowUS: arrival) == .ready {
                #expect(presenter.tick(nowUS: arrival + 1) != nil)
            }
        }
        #expect(presenter.ringStats.heldTicks == 0 && presenter.ringStats.pacedFrames == 0)
    }
}
