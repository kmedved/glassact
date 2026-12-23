import Testing
@testable import GlassActCore
@testable import GlassActSession

/// What the Viewer makes ahead during the handshake (the presenter's surfaces): handed over once, for its
/// grid; and a pair still being made when the window gave up on it is dropped when it finishes,
/// never held (at 4K, three canvas-sized IOSurfaces for the rest of the session).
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
