import GlassActSync

/// §5 present-side dirty-tile set: one flag per tile, plus a count so an
/// idle drain is O(1). Apply paths mark; the present path drains.
///
/// Queue confinement: stored inline in `ViewerEngine` and mutated only on
/// the engine's confining queue (the app's `applyQueue`); apply components
/// receive it `inout`. `pending` alone is read from any thread.
struct DirtyTiles {
    private var flags = ContiguousArray<Bool>()
    private(set) var count = 0
    /// Something for the present path to drain, for readers off the
    /// engine's queue (the display link's idle check): set by the first mark
    /// after a drain (and by the engine for capture timestamps alone),
    /// cleared by the drain.
    let pending = Atomic<Bool>(false)
    /// Asks for one `onArmedMark`: set from any thread, cleared as it's taken.
    let armed = Atomic<Bool>(false)
    /// The first mark after a drain, once per `armed`. Runs inside `mark`,
    /// so it must not touch the engine.
    var onArmedMark: (() -> Void)?
    /// Bumped on every mark (and geometry reset): "has anything on screen
    /// changed since I last looked" for readers other than the present
    /// path, which owns `drain` (an agent waiting for the screen to settle).
    private(set) var version: UInt64 = 0
    /// Per tile, the version of its last mark — "how much of the screen
    /// moved since then" (an agent tolerating a spinner while it waits for
    /// everything else to settle).
    private var stamps = ContiguousArray<UInt64>()
    /// `version` at the last geometry reset: everything changed then, though
    /// the stamps restart at 0.
    private var resetVersion: UInt64 = 0

    /// New canvas geometry: nothing dirty.
    mutating func reset(tileCount: Int) {
        flags = ContiguousArray(repeating: false, count: tileCount)
        stamps = ContiguousArray(repeating: 0, count: tileCount)
        count = 0
        pending.store(false, ordering: .relaxed)
        version &+= 1
        resetVersion = version
    }

    @inline(__always)
    mutating func mark(_ tile: Int) {
        version &+= 1
        stamps[tile] = version
        if !flags[tile] {
            flags[tile] = true
            if count == 0 { firstMark() }
            count += 1
        }
    }

    private func firstMark() {
        pending.store(true, ordering: .relaxed)
        guard armed.load(ordering: .relaxed) else { return }
        armed.store(false, ordering: .relaxed)
        onArmedMark?()
    }

    /// Tiles marked after `since` (a `version` read earlier).
    func changed(since: UInt64) -> Int {
        var n = 0
        for s in stamps where s > since { n += 1 }
        return n
    }

    /// Whether any of the tiles in `rows` × `columns` (of a grid `stride` tiles
    /// wide) changed after `since`. A `since` this set never handed out (a
    /// version from another session) counts as changed: nothing says otherwise.
    func anyChanged(since: UInt64, rows: Range<Int>, columns: Range<Int>, stride: Int) -> Bool {
        if since < resetVersion || since > version { return true }
        for row in rows {
            for column in columns where stamps[row * stride + column] > since { return true }
        }
        return false
    }

    var tileCount: Int { stamps.count }

    /// Moves the dirty tiles, in index order, into `out` (replacing its
    /// contents) and clears the set.
    mutating func drain(into out: inout [Int]) {
        out.removeAll(keepingCapacity: true)
        pending.store(false, ordering: .relaxed)
        guard count > 0 else { return }
        for i in 0..<flags.count where flags[i] {
            out.append(i)
            flags[i] = false
        }
        count = 0
    }
}
