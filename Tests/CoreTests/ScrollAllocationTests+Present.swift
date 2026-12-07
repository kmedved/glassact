import Dispatch
import Foundation
import Testing
@testable import GlassActCore
import GlassActTestSupport

/// INV-7 on the pre-tick present path (§5 "Pre-tick prep", §8.1): once warm,
/// a prepare (drain, backlog, the pacer, the copy, publishing the frame), a
/// display tick (with and without a frame to flip) and the trigger a delivery
/// arms allocate nothing. In `ScrollAllocationTests` (serialized), because
/// `MallocCounter` owns the process's one `malloc_logger` hook: a suite of its
/// own ran alongside it, and whichever installed second found the hook busy
/// and measured nothing. Counted in release builds only (`just test-alloc`).
extension ScrollAllocationTests {
    @Test func INV_7_preTickPrepareTickAndTriggerAllocateNothing() throws {
        switch MallocCounter.install() {
        case .installed: break
        case .missing:
            Issue.record("libmalloc exports no malloc_logger")
            return
        case .busy: return // MallocStackLogging or Instruments owns the hook
        }
        defer { MallocCounter.uninstall() }

        var rng = SplitMix64(seed: 2026_12_06)
        let h = Harness(width: 640, height: 384)
        h.frame.fillRandom(&rng)
        h.encodeFrame()
        #expect(h.settle())
        let grid = TileGrid(width: 640, height: 384)
        let presenter = SurfacePresenter(grid: grid, preTick: true, playout: MotionPlayoutPacer())
        func change() {
            _ = h.mutateRandomRects(&rng, count: 3)
            h.encodeFrame()
            h.run(untilUS: h.now + 16_000)
        }
        // Warm: every surface written, flipped and folded into a few times.
        for i in 0..<16 {
            change()
            _ = presenter.prepare(from: h.viewer)
            if i % 3 == 2 { change(); _ = presenter.prepare(from: h.viewer) }
            _ = presenter.tick()
        }
        var prepared = 0
        for i in 0..<6 {
            change()
            if i % 2 == 1 { // fold one into an already prepared frame too
                _ = presenter.prepare(from: h.viewer)
                change()
            }
            var result = SurfacePresenter.Prepared.idle
            let prepare = try #require(MallocCounter.count { result = presenter.prepare(from: h.viewer) })
            if result == .ready { prepared += 1 }
            var flipped = false
            let tick = try #require(MallocCounter.count { flipped = presenter.tick() != nil })
            let idleTick = try #require(MallocCounter.count { _ = presenter.tick() })
            #expect(flipped)
            if Self.assertsCounts {
                #expect(prepare == 0, "a prepare allocated \(prepare)")
                #expect(tick == 0, "a tick that flips allocated \(tick)")
                #expect(idleTick == 0, "an idle tick allocated \(idleTick)")
            }
        }
        #expect(prepared == 6)
        // Normal operation: no surface held past the grace ticks, so none replaced (its one allocation).
        #expect(presenter.ringStats.inUseReplaced == 0)

        // The trigger: a delivery arming a prepare (and the ones after it, armed already).
        let queue = DispatchQueue(label: "present-allocation-tests.engine")
        let prep = PreTickPrep(presenter: presenter, engine: h.viewer, queue: queue, lateQueue: queue, onLate: {})
        defer { prep.cancel() }
        for _ in 0..<3 {
            change()
            let armed = try #require(queue.sync { MallocCounter.count { for _ in 0..<4 { prep.applied() } } })
            if Self.assertsCounts { #expect(armed == 0, "arming the trigger allocated \(armed)") }
            queue.sync {} // its prepare
            _ = presenter.tick()
        }
    }

}
