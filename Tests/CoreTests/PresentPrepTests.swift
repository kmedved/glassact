import Dispatch
import Foundation
import GlassActSync
import Testing
@testable import GlassActCore
import GlassActTestSupport

/// `PreTickPrep` (§5 "Pre-tick prep", Wave 8.2): frames landing on the engine
/// queue are prepared there with no display tick involved, a burst of
/// deliveries costs one prepare, and a copy a tick caught is handed to the
/// late queue.
@Suite struct PresentPrepTests {
    /// The engine's queue: the harness runs inside it, as the transport would.
    final class Rig: @unchecked Sendable {
        let queue = DispatchQueue(label: "present-prep-tests.engine")
        let lateQueue = DispatchQueue(label: "present-prep-tests.late")
        let h: Harness
        var rng: SplitMix64
        let grid: TileGrid

        init(seed: UInt64) {
            var rng = SplitMix64(seed: seed)
            let h = Harness(width: 320, height: 256)
            h.frame.fillRandom(&rng)
            h.encodeFrame()
            _ = h.settle()
            self.h = h
            self.rng = rng
            grid = TileGrid(width: 320, height: 256)
        }

        /// One change, delivered and applied on the queue; `applied` after it.
        func land(_ prep: PreTickPrep, changes: Int = 1) {
            queue.sync {
                for _ in 0..<changes {
                    _ = h.mutateRandomRects(&rng, count: 2)
                    h.encodeFrame()
                    h.run(untilUS: h.now + 16_000)
                    prep.applied()
                }
            }
        }

        /// Waits (bounded) until the queue has run what was armed.
        func settleQueue(until done: () -> Bool) -> Bool {
            for _ in 0..<200 {
                if queue.sync(execute: done) { return true }
                usleep(5_000)
            }
            return false
        }
    }

    @Test func framesLandingArePreparedBeforeAnyTick() throws {
        let rig = Rig(seed: 101)
        let presenter = SurfacePresenter(grid: rig.grid, preTick: true)
        let prep = PreTickPrep(presenter: presenter, engine: rig.h.viewer, queue: rig.queue, lateQueue: rig.lateQueue,
                               onLate: {})
        prep.kick() // a new presenter's whole-canvas copy
        #expect(rig.settleQueue { presenter.ringRoles().contains(.prepared) })
        _ = try #require(presenter.tick())
        for _ in 0..<5 {
            rig.land(prep)
            #expect(rig.settleQueue { presenter.ringRoles().contains(.prepared) }, "prepared on the queue, no tick yet")
            let expected = rig.queue.sync { SurfacePresenterRingTests.composite(rig.h, rig.grid) }
            let frame = try #require(presenter.tick())
            #expect(SurfacePresenterRingTests.bytes(frame.surface) == expected)
        }
        prep.cancel()
    }

    /// Several deliveries before the queue gets to the prepare: one prepare,
    /// after the last of them.
    @Test func aBurstCostsOnePrepare() throws {
        let rig = Rig(seed: 102)
        let presenter = SurfacePresenter(grid: rig.grid, preTick: true)
        let prep = PreTickPrep(presenter: presenter, engine: rig.h.viewer, queue: rig.queue, lateQueue: rig.lateQueue,
                               onLate: {})
        prep.kick()
        #expect(rig.settleQueue { presenter.ringRoles().contains(.prepared) })
        _ = presenter.tick()
        let before = presenter.ringStats
        rig.land(prep, changes: 6)
        #expect(rig.settleQueue { presenter.ringRoles().contains(.prepared) })
        let after = rig.queue.sync { presenter.ringStats }
        #expect(after.prepared - before.prepared == 1 && after.coalesced == before.coalesced,
                "one prepare for the burst (\(after.prepared - before.prepared) + \(after.coalesced - before.coalesced) coalesced)")
        let expected = rig.queue.sync { SurfacePresenterRingTests.composite(rig.h, rig.grid) }
        let frame = try #require(presenter.tick())
        #expect(SurfacePresenterRingTests.bytes(frame.surface) == expected, "the burst's last picture")
        // Deliveries that leave nothing to show arm nothing.
        let idle = presenter.ringStats
        rig.queue.sync { for _ in 0..<4 { prep.applied() } }
        _ = rig.settleQueue { true }
        #expect(presenter.ringStats == idle)
        prep.cancel()
    }

    /// A display tick during the copy: the finished prepare goes to the late
    /// queue, which flips it there (`takeLate`).
    @Test func aCopyATickCaughtIsHandedToTheLateQueue() throws {
        let rig = Rig(seed: 103)
        let presenter = SurfacePresenter(grid: rig.grid, preTick: true)
        let flipped = Mutex<SurfacePresenter.Frame?>(nil)
        let prep = PreTickPrep(presenter: presenter, engine: rig.h.viewer, queue: rig.queue, lateQueue: rig.lateQueue,
                               onLate: { if let frame = presenter.takeLate() { flipped.withLock { $0 = frame } } })
        prep.kick()
        #expect(rig.settleQueue { presenter.ringRoles().contains(.prepared) })
        _ = presenter.tick()
        rig.queue.sync { presenter.duringCopyForTests = { _ = presenter.tick() } }
        rig.land(prep)
        var landed = false
        for _ in 0..<200 where !landed {
            landed = flipped.withLock { $0 != nil }
            if !landed { usleep(5_000) }
        }
        #expect(landed, "the late queue flipped it")
        rig.queue.sync { presenter.duringCopyForTests = nil }
        #expect(presenter.ringStats.lateFlips == 1)
        prep.cancel()
    }

    @Test func nothingFiresAfterCancel() {
        let rig = Rig(seed: 104)
        let presenter = SurfacePresenter(grid: rig.grid, preTick: true)
        let prep = PreTickPrep(presenter: presenter, engine: rig.h.viewer, queue: rig.queue, lateQueue: rig.lateQueue,
                               onLate: {})
        prep.cancel()
        prep.kick()
        rig.land(prep)
        _ = rig.settleQueue { true }
        usleep(20_000)
        #expect(rig.queue.sync { presenter.ringStats } == SurfacePresenter.RingStats())
    }
}
