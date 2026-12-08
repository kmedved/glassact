import Testing
@testable import GlassActCore
@testable import GlassActSession
import GlassActTransport

/// What the Viewer makes ahead during the handshake (Wave 8.3's flip pair): handed over once, for its
/// grid; and a pair still being made when the window gave up on it is dropped when it finishes,
/// never held (at 4K, two canvas-sized IOSurfaces for the rest of the session).
@Suite struct PreparedSlotTests {
    let fourK = TileGrid(width: 3840, height: 2160)
    let air = TileGrid(width: 2940, height: 1912)

    @Test func itHandsOverOnceForItsGrid() {
        var slot = PreparedSlot<String>()
        let g = slot.begin(grid: fourK)!
        #expect(slot.begin(grid: fourK) == nil, "already under way for that grid")
        slot.finish(generation: g, "pair")
        #expect(slot.take(grid: fourK) == "pair")
        #expect(slot.take(grid: fourK) == nil, "once")
    }

    /// The window asked before the pair was made (or for another size) and made its own: the pair
    /// finishing later is dropped, not kept.
    @Test func aLateFinishAfterTheWindowGaveUpIsDropped() {
        var slot = PreparedSlot<String>()
        let g = slot.begin(grid: fourK)!
        #expect(slot.take(grid: fourK) == nil, "not made yet: the window makes its own")
        slot.finish(generation: g, "late pair")
        #expect(slot.made == nil, "dropped when it finished")
        #expect(slot.take(grid: fourK) == nil)

        let g2 = slot.begin(grid: fourK)!
        slot.finish(generation: g2, "pair")
        #expect(slot.take(grid: air) == nil, "another size: the window makes its own")
        #expect(slot.made == nil && slot.grid == nil, "and the pair made for the old size is let go")
    }

    /// Wave 11: the controller prepares as many surfaces as the Mac view's presenter uses (made
    /// with `gpuComposite: engine.gpuCompositeRequested`, as `CanvasView` makes it): the GPU
    /// composite's ring of three when the session asked for it (the default on Apple-silicon
    /// Macs), so that presenter makes none on main.
    @Test func theControllerPreparesWhatTheMacViewsPresenterUses() {
        let controller = ViewerController(host: "127.0.0.1", port: 9, fingerprint: "", identity: nil)
        let grid = TileGrid(width: 200, height: 130)
        let prepared = controller.makePreparedSurfaces(for: grid)
        let presenter = SurfacePresenter(grid: grid, reusing: prepared, gpuComposite: controller.engine.gpuCompositeRequested)
        #expect(presenter.reusedPreparedSurfaces && presenter.madeSurfaces == 0)
        #expect(prepared.surfaces.count == (controller.engine.gpuCompositeRequested ? 3 : 2))
        #expect(controller.engine.gpuCompositeRequested == RuntimeToggle.viewerZeroCopyGPUComposite.isOn,
                "setup: a video session asks for the GPU composite by the toggle")
    }

    /// A pair for an older grid finishing after a newer begin is dropped; the newer one is kept.
    @Test func aStaleFinishIsDropped() {
        var slot = PreparedSlot<String>()
        let old = slot.begin(grid: fourK)!
        let new = slot.begin(grid: air)!
        slot.finish(generation: old, "old")
        #expect(slot.made == nil)
        slot.finish(generation: new, "new")
        #expect(slot.take(grid: air) == "new")
    }
}
