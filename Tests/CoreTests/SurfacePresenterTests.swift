import CoreGraphics
import Foundation
import IOSurface
import Testing
@testable import GlassActCore
import GlassActTestSupport

/// SurfacePresenter: whichever surface a blit hands back must equal the
/// canvas exactly — the buffer-age union (this drain + the previous two)
/// has to cover everything the surface missed since it was last written.
@Suite struct SurfacePresenterTests {
    private func matches(_ frame: SurfacePresenter.Frame, _ h: Harness) -> Bool {
        let s = frame.surface
        s.lock(options: .readOnly, seed: nil)
        defer { s.unlock(options: .readOnly, seed: nil) }
        let w = h.frame.width, rows = h.frame.height
        return h.viewer.withCanvas { canvas in
            (0..<rows).allSatisfy { y in
                memcmp(s.baseAddress.advanced(by: y * s.bytesPerRow), canvas.baseAddress!.advanced(by: y * w * 4), w * 4) == 0
            }
        } ?? false
    }

    @Test func everyPresentedSurfaceEqualsTheCanvas() {
        var rng = SplitMix64(seed: 77)
        let h = Harness(width: 320, height: 256)
        h.frame.fillRandom(&rng)
        h.encodeFrame()
        #expect(h.settle())
        let presenter = SurfacePresenter(grid: TileGrid(width: 320, height: 256))
        var presented = 0
        for _ in 0..<60 {
            _ = h.mutateRandomRects(&rng, count: rng.int(0..<3))
            h.encodeFrame()
            h.run(untilUS: h.now + 16_000)
            if let frame = presenter.blit(from: h.viewer) {
                presented += 1
                #expect(matches(frame, h), "a presented surface diverged from the canvas")
            }
        }
        #expect(presented > 10)
        // Idle: nothing new, nothing to flip (after all three surfaces caught up).
        _ = presenter.blit(from: h.viewer)
        _ = presenter.blit(from: h.viewer)
        #expect(presenter.blit(from: h.viewer) == nil)
    }

    /// `wantsBlit` is false exactly when `blit` has nothing: idle, the
    /// display link makes no hop; after a change, it asks until all
    /// three surfaces have caught up.
    @Test func wantsBlitIsFalseOnlyWhenBlitHasNothing() {
        var rng = SplitMix64(seed: 78)
        let h = Harness(width: 320, height: 256)
        h.frame.fillRandom(&rng)
        h.encodeFrame()
        #expect(h.settle())
        let presenter = SurfacePresenter(grid: TileGrid(width: 320, height: 256))
        for _ in 0..<3 {
            #expect(presenter.wantsBlit(from: h.viewer), "a new presenter owes each of its surfaces")
            #expect(presenter.blit(from: h.viewer) != nil)
        }
        #expect(!presenter.wantsBlit(from: h.viewer) && !h.viewer.hasPendingPresent)
        #expect(presenter.blit(from: h.viewer) == nil)
        var changes = 0
        for _ in 0..<20 {
            _ = h.mutateRandomRects(&rng, count: rng.int(0..<2))
            h.encodeFrame()
            h.run(untilUS: h.now + 16_000)
            if h.viewer.hasPendingPresent { changes += 1 }
            // Ask, then blit, as each display tick would (the fourth tick
            // finds all three surfaces caught up).
            for _ in 0..<4 {
                let wanted = presenter.wantsBlit(from: h.viewer)
                #expect(wanted == (presenter.blit(from: h.viewer) != nil))
            }
            #expect(!presenter.wantsBlit(from: h.viewer), "idle again: no hops")
        }
        #expect(changes > 5)
    }

    /// Video in part of the screen, so tile rows mix overlay and canvas
    /// tiles: each presented surface equals the composite tile by tile (the
    /// coalesced spans break wherever the source changes).
    @Test func coalescedBlitMatchesTheVideoComposite() {
        var rng = SplitMix64(seed: 79)
        let side = 640
        let h = Harness(width: side, height: side, video: true)
        h.frame.fillRandom(&rng)
        h.encodeFrame()
        #expect(h.settle(maxSimMS: 120_000))
        let grid = TileGrid(width: side, height: side)
        let presenter = SurfacePresenter(grid: grid)
        // A 384² box churns (VideoOverlayTests' recipe, enough to form a
        // region): tile columns 1–6 of rows 1–6 go to video, the rest stay
        // canvas, now and then changed losslessly.
        let motion = DirtyRect(x: 64, y: 64, width: 384, height: 384)
        var mixedRows = 0, presented = 0
        for tick in 0..<40 {
            h.frame.fillRect(x: motion.x, y: motion.y, w: motion.width, h: motion.height, &rng)
            var rects = [motion]
            if tick % 6 == 5 {
                h.frame.fillRect(x: 512, y: 128 + 64 * (tick % 4), w: 64, h: 64, &rng)
                rects.append(DirtyRect(x: 512, y: 128 + 64 * (tick % 4), width: 64, height: 64))
            }
            h.encodeFrame(dirtyRects: rects)
            h.run(untilUS: h.now + 16_667)
            guard let frame = presenter.blit(from: h.viewer) else { continue }
            presented += 1
            let (matches, mixed) = matchesComposite(frame, h, grid)
            #expect(matches, "tick \(tick): a presented surface diverged from the composite")
            mixedRows += mixed
        }
        #expect(presented > 10)
        #expect(h.viewer.stats.videoFramesApplied > 0, "setup: the motion must run as video")
        #expect(mixedRows > 0, "setup: some tile rows must mix overlay and canvas tiles")
    }

    /// The surface against the present composite (the canvas, with the
    /// overlay where a tile shows it), and how many tile rows mix the two.
    private func matchesComposite(_ frame: SurfacePresenter.Frame, _ h: Harness,
                                  _ grid: TileGrid) -> (Bool, Int) {
        let s = frame.surface
        s.lock(options: .readOnly, seed: nil)
        defer { s.unlock(options: .readOnly, seed: nil) }
        return h.viewer.withCompositeSources { canvas, overlay, _, source -> (Bool, Int) in
            func shows(_ t: Int) -> Bool { source(t) == SurfacePresenter.fromOverlay }
            var mixed = 0
            for row in 0..<grid.rows {
                let first = shows(row * grid.cols)
                if (1..<grid.cols).contains(where: { shows(row * grid.cols + $0) != first }) { mixed += 1 }
            }
            for t in 0..<grid.count {
                let (x, y, tw, th) = grid.rect(of: t)
                let src = shows(t) ? overlay! : canvas
                for r in y..<(y + th)
                where memcmp(s.baseAddress.advanced(by: r * s.bytesPerRow + x * 4),
                             src.baseAddress!.advanced(by: (r * grid.width + x) * 4), tw * 4) != 0 {
                    return (false, mixed)
                }
            }
            return (true, mixed)
        } ?? (false, 0)
    }

    /// Both surfaces say they're sRGB, so Core Animation colour-matches
    /// them to the screen instead of showing sRGB values as P3.
    @Test func surfacesAreTaggedSRGB() throws {
        let presenter = SurfacePresenter(grid: TileGrid(width: 128, height: 64))
        let h = Harness(width: 128, height: 64)
        h.encodeFrame()
        #expect(h.settle())
        let frame = try #require(presenter.blit(from: h.viewer))
        let tag = try #require(IOSurfaceCopyValue(frame.surface, kIOSurfaceColorSpace))
        let space = try #require(CGColorSpace(propertyListPlist: tag))
        #expect(space.name == CGColorSpace.sRGB)
    }

    @Test func mismatchedGridPresentsNothing() {
        let h = Harness(width: 320, height: 256)
        let presenter = SurfacePresenter(grid: TileGrid(width: 640, height: 480))
        #expect(presenter.blit(from: h.viewer) == nil)
    }

    /// Reference number for BENCHMARKS: a full 5K surface blit.
    @Test func fullFiveKBlitCost() {
        let h = Harness(width: 5120, height: 2880)
        let presenter = SurfacePresenter(grid: TileGrid(width: 5120, height: 2880))
        _ = presenter.blit(from: h.viewer) // surface A: full (first touch)
        _ = presenter.blit(from: h.viewer) // surface B: full (first touch)
        _ = presenter.blit(from: h.viewer) // surface C: full (first touch)
        // Every surface now warm; force another full-screen change.
        var rng = SplitMix64(seed: 5)
        h.frame.fillRandom(&rng)
        h.encodeFrame()
        _ = h.settle(maxSimMS: 120_000)
        _ = presenter.blit(from: h.viewer)
        let t0 = DispatchTime.now().uptimeNanoseconds
        let frame = presenter.blit(from: h.viewer) // buffer age: the full union again, warm
        let ms = Double(DispatchTime.now().uptimeNanoseconds - t0) / 1e6
        #expect(frame != nil)
        print(String(format: "SurfacePresenter: full 5K blit (warm) %.2f ms", ms))
    }
}
