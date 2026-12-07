public import IOSurface
import CoreGraphics
import Dispatch
import GlassActSync

/// §5 present path, blit half: two IOSurfaces as a flip pool. Each call
/// blits the union of the last TWO drains' dirty tiles (buffer age: the
/// back surface last saw the canvas two flips ago) from the engine's canvas
/// into the back surface, and hands that surface to the caller to flip.
///
/// Tiles showing region video read the engine's overlay layer instead of
/// the canvas — the composite happens here, at
/// present time, so the canvas itself stays exactly-as-coded (INV-8).
///
/// Confined to the viewer engine's queue (`applyQueue`) — the canvas's own
/// queue — so it reads the canvas without locks and the main thread never
/// waits on apply work. A display link running `queue.sync { blit }` on
/// main would make main do the copy (up to a full 5K frame) AND first wait
/// out whatever the apply queue was doing (a keyframe decode, a burst). The
/// caller flips `layer.contents` on main when a blit completes and starts
/// the next one no sooner than the next display tick, so a surface is never
/// written while it is the displayed one.
///
/// **Pre-tick mode** (`preTick`, Wave 8.2, `RuntimeToggle.viewerPreTickPrep`;
/// §5 "Pre-tick prep"): `ringSize` IOSurfaces as a ring, brought up to date
/// on the engine queue as frames land (`prepare`), so the display tick only
/// flips (`tick`). Each surface keeps its own backlog of the tiles it missed,
/// so any of them can be the next one written. A surface is written only
/// while it is free: never shown, or flipped away from before the current
/// display tick and no longer in use by the window server
/// (`IOSurface.isInUse`). The shown one, the one just flipped away from and
/// one still in use are never written; one held past `Ring.inUseGraceTicks`
/// is replaced by a fresh surface when the ring needs it (the only time the
/// ring allocates). A frame prepared but not yet flipped is updated in
/// place as more changes land (coalesced) — unless the playout pacer holds
/// it (`MotionPlayoutPacer`), when the newer changes wait for the next free
/// surface instead.
public final class SurfacePresenter: @unchecked Sendable {
    /// A finished blit: the surface to flip to, and the capture timestamps
    /// of the records it newly shows (glass-to-glass telemetry).
    public struct Frame: @unchecked Sendable {
        public let surface: IOSurface
        public let captureTimestampsUS: [UInt64]
        /// How long the copy took, and when it finished (uptime µs) — the
        /// session log's blit cost and blit→flip delay.
        public let blitUS: UInt64
        public let completedUptimeUS: UInt64
    }

    @inline(__always)
    public static func uptimeUS() -> UInt64 { DispatchTime.now().uptimeNanoseconds / 1000 }

    public let grid: TileGrid
    /// The ring prepared as frames land (`prepare` / `tick`), instead of the
    /// two-surface pool `blit` fills on a display tick.
    public let preTick: Bool
    /// The pre-tick ring's surfaces. Four, not three: the window server keeps
    /// using a surface a tick or more after the layer flipped away from it
    /// (its use count), so at a frame a tick a three-surface ring often had
    /// nothing it could write (BENCHMARKS "Pre-tick prep").
    public static let ringSize = 4
    /// The two-surface pool (`blit`). Empty with the ring: its slots hold its
    /// surfaces, and may replace one (`Ring.inUseGraceTicks`).
    private let surfaces: [IOSurface]
    private var primed = [false, false]
    private var back = 0
    private var currentDirty: [Int] = []
    private var previousDirty: [Int] = []
    private var unionMark: [Bool]
    private var captureTimestamps: [UInt64] = []
    /// This presenter still owes a surface with no new changes: one never
    /// filled, or the other surface's catch-up of the last drain. Any thread.
    private let owesBlit = Atomic<Bool>(true)

    /// Whether this presenter took `PreparedSurfaces` instead of making its own (Wave 8.3).
    public let reusedPreparedSurfaces: Bool

    /// Wave 8.3 fast cold connect (§5, §4.10): the flip pair made ahead, during the handshake,
    /// for the grid the session expects, so the presenter the session window makes needn't
    /// allocate (and fault in) two full-canvas surfaces on main as the first picture waits.
    /// Immutable once made; any thread.
    public final class PreparedSurfaces: @unchecked Sendable {
        public let grid: TileGrid
        let surfaces: [IOSurface]

        /// Any thread (off main: it touches every page). Two surfaces for `grid`, tagged sRGB,
        /// written black so their pages are in before the first full blit; what a fresh
        /// presenter's surfaces hold (IOSurface memory starts zeroed).
        public init(grid: TileGrid) {
            self.grid = grid
            surfaces = (0..<2).map { _ in
                let surface = SurfacePresenter.makeSurface(grid)
                surface.lock(options: [], seed: nil)
                surface.baseAddress.initializeMemory(as: UInt8.self, repeating: 0, count: surface.allocationSize)
                surface.unlock(options: [], seed: nil)
                return surface
            }
        }

        /// Whether a presenter for `grid` can take these.
        public func matches(_ grid: TileGrid) -> Bool {
            self.grid.width == grid.width && self.grid.height == grid.height
        }
    }

    /// Main thread or any: construction only. Everything else: engine queue.
    /// `reusing`: surfaces made ahead (Wave 8.3), taken when they're for this grid — the ring's
    /// first two with pre-tick prep, which makes the rest; otherwise (nil, or another size) the
    /// presenter makes its own, as it always did. `preTick`: the ring (`prepare` / `tick`);
    /// `playout`: its pacer, which may hold a prepared frame up to one frame during sustained
    /// jittery video (`RuntimeToggle.viewerMotionPlayoutDelay`); `inUse`: whether the window
    /// server still uses a surface (tests stand in for it).
    public init(grid: TileGrid, reusing prepared: PreparedSurfaces? = nil, preTick: Bool = false,
                playout: MotionPlayoutPacer? = nil,
                inUse: @escaping @Sendable (IOSurface) -> Bool = { $0.isInUse }) {
        self.grid = grid
        self.preTick = preTick
        let count = preTick ? Self.ringSize : 2
        let made: [IOSurface]
        if let prepared, prepared.matches(grid) {
            made = prepared.surfaces + (prepared.surfaces.count..<max(count, prepared.surfaces.count)).map { _ in
                Self.makeSurface(grid)
            }
            reusedPreparedSurfaces = true
        } else {
            made = (0..<count).map { _ in Self.makeSurface(grid) }
            reusedPreparedSurfaces = false
        }
        surfaces = preTick ? [] : made
        unionMark = [Bool](repeating: false, count: preTick ? 0 : grid.count)
        if preTick {
            ring = Ring(surfaces: made, tiles: grid.count, playout: playout, inUse: inUse)
        } else {
            ring = nil
            currentDirty.reserveCapacity(grid.count)
            previousDirty.reserveCapacity(grid.count)
        }
    }

    static func makeSurface(_ grid: TileGrid) -> IOSurface {
        let surface = IOSurface(properties: [
            .width: grid.width,
            .height: grid.height,
            .bytesPerElement: 4,
            .pixelFormat: UInt32(0x4247_5241), // 'BGRA'
        ])!
        tagSRGB(surface)
        return surface
    }

    /// The canvas is sRGB (§3.2), and the surface has to say so: Core
    /// Animation doesn't colour-match an untagged surface, it shows the
    /// values as the screen's own. On a P3 screen (every recent Mac) that
    /// made every colour more saturated than on the host: sRGB red
    /// (255, 0, 0) showed as P3 red instead of P3 (234, 51, 35).
    static func tagSRGB(_ surface: IOSurface) {
        guard let space = CGColorSpace(name: CGColorSpace.sRGB)?.copyPropertyList() else { return }
        IOSurfaceSetValue(surface, kIOSurfaceColorSpace, space)
    }

    /// Any thread, lock-free: whether `blit` may have a frame — the engine
    /// has changes to drain (`hasPendingPresent`), or this presenter owes a
    /// surface. False means `blit` would return nil, so a display link that
    /// asks first makes no queue hop at all while the picture is idle.
    public func wantsBlit(from engine: ViewerEngine) -> Bool {
        owesBlit.load(ordering: .relaxed) || engine.hasPendingPresent
    }

    /// Engine queue. Nil when there is nothing new to show — or when the
    /// engine's canvas no longer matches this presenter's grid (§4.10: during
    /// an in-session resize the canvas is reallocated one beat before the
    /// view adopts a new presenter).
    public func blit(from engine: ViewerEngine) -> Frame? {
        precondition(!preTick, "a pre-tick presenter is prepared and ticked, not blitted")
        guard let eg = engine.grid, eg.width == grid.width, eg.height == grid.height else { return nil }
        engine.drainDirtyTiles(into: &currentDirty)
        engine.drainAppliedCaptureTimestamps(into: &captureTimestamps)
        let fullBlit = !primed[back]
        guard fullBlit || !currentDirty.isEmpty || !previousDirty.isEmpty else { return nil }
        let startUS = Self.uptimeUS()
        let surface = surfaces[back]
        let blitted = unionMark.withUnsafeMutableBufferPointer { marks in
            copyTiles(from: engine, into: surface, full: fullBlit, marks: marks, markingLists: true,
                      currentDirty, previousDirty)
        }
        guard blitted else { return nil }
        primed[back] = true
        back = 1 - back
        swap(&previousDirty, &currentDirty)
        owesBlit.store(!primed[back] || !previousDirty.isEmpty, ordering: .relaxed)
        let doneUS = Self.uptimeUS()
        let frame = Frame(surface: surface, captureTimestampsUS: captureTimestamps,
                          blitUS: doneUS - startUS, completedUptimeUS: doneUS)
        captureTimestamps.removeAll(keepingCapacity: true)
        return frame
    }

    /// Copies what `surface` is missing from the engine's present sources:
    /// every tile (`full`), or each run of marked tiles around a tile that
    /// `first` or `second` names, as one span (clearing their marks, so each
    /// tile is copied once). `markingLists`: mark the listed tiles first (the
    /// ring keeps its marks set as it lists them). Engine queue. False: the
    /// engine has no canvas.
    private func copyTiles(from engine: ViewerEngine, into surface: IOSurface, full: Bool,
                           marks unionMark: UnsafeMutableBufferPointer<Bool>, markingLists: Bool,
                           _ first: [Int], _ second: [Int]) -> Bool {
        surface.lock(options: [], seed: nil)
        defer { surface.unlock(options: [], seed: nil) }
        let dstBase = surface.baseAddress
        let dstBytesPerRow = surface.bytesPerRow
        let grid = self.grid
        let blitted: Bool? = engine.withPresentSources { canvas, overlay, showsOverlay in
            let canvasBase = canvas.baseAddress!
            let overlayBase = overlay?.baseAddress
            let srcBytesPerRow = grid.width * 4
            // The buffer a tile shows: the video overlay (same layout as the
            // canvas) where it holds newer video than the lossless record.
            func source(_ index: Int) -> UnsafeRawPointer {
                overlayBase != nil && showsOverlay(index) ? overlayBase! : canvasBase
            }
            // Tiles `first...last` of one tile row, all from `src`: one copy
            // per pixel row across all of them (one copy in all when the
            // span is the full width and both sides are packed), instead of
            // one per tile per pixel row.
            func blitSpan(_ first: Int, _ last: Int, from src: UnsafeRawPointer) {
                let (x, y, _, th) = grid.rect(of: first)
                let (lastX, _, lastW, _) = grid.rect(of: last)
                let bytes = (lastX + lastW - x) * 4
                var dst = dstBase.advanced(by: y * dstBytesPerRow + x * 4)
                var from = src.advanced(by: y * srcBytesPerRow + x * 4)
                if bytes == srcBytesPerRow && dstBytesPerRow == srcBytesPerRow {
                    dst.copyMemory(from: from, byteCount: bytes * th)
                    return
                }
                for _ in 0..<th {
                    dst.copyMemory(from: from, byteCount: bytes)
                    dst += dstBytesPerRow
                    from += srcBytesPerRow
                }
            }
            if full {
                for row in 0..<grid.rows {
                    let end = (row + 1) * grid.cols
                    var first = row * grid.cols
                    var src = source(first)
                    for index in (first + 1)..<end {
                        let next = source(index)
                        guard next != src else { continue }
                        blitSpan(first, index - 1, from: src)
                        first = index
                        src = next
                    }
                    blitSpan(first, end - 1, from: src)
                }
            } else {
                if markingLists {
                    for index in first { unionMark[index] = true }
                    for index in second { unionMark[index] = true }
                }
                // The run of marked tiles around `index` on its tile row that
                // share its source, as one span; clearing their marks means
                // each tile is copied once, whichever list names it first.
                func blitRun(at index: Int) {
                    guard unionMark[index] else { return }
                    let src = source(index)
                    let rowStart = index - index % grid.cols, rowEnd = rowStart + grid.cols
                    var first = index, last = index
                    while first > rowStart, unionMark[first - 1], source(first - 1) == src { first -= 1 }
                    while last + 1 < rowEnd, unionMark[last + 1], source(last + 1) == src { last += 1 }
                    for i in first...last { unionMark[i] = false }
                    blitSpan(first, last, from: src)
                }
                for index in first { blitRun(at: index) }
                for index in second { blitRun(at: index) }
            }
            return true
        }
        return blitted == true
    }

    // MARK: - Pre-tick ring (Wave 8.2)

    /// What `prepare` did.
    public enum Prepared: Equatable, Sendable {
        /// Nothing new to show (or the canvas no longer matches this grid).
        case idle
        /// A frame waits for the next display tick (`tick`).
        case ready
        /// Ready, and a display tick passed while it was being copied: flip
        /// it now (`takeLate`) rather than wait out another tick.
        case readyLate
        /// No surface may be written yet (the shown one, the one flipped
        /// away from this tick, one the window server still uses but not yet
        /// past the grace ticks, or a frame the pacer holds): the changes
        /// wait, and `needsPrepare` asks the display tick to run `prepare`
        /// again.
        case deferred
    }

    /// The ring's counters since the presenter was made (main thread reads;
    /// a snapshot under the ring's lock).
    public struct RingStats: Sendable, Equatable {
        /// Frames prepared onto a free surface, and changes folded into a
        /// prepared one before its flip.
        public var prepared = 0
        public var coalesced = 0
        /// Prepares that found no surface to write.
        public var deferred = 0
        /// Surfaces skipped because the window server still used them, and
        /// ones it held past `Ring.inUseGraceTicks` that a fresh surface
        /// replaced (never written: it may still be reading them).
        public var inUseWaits = 0
        public var inUseReplaced = 0
        /// Flips: on a display tick, and right after a copy a tick caught.
        public var tickFlips = 0
        public var lateFlips = 0
        /// Ticks that left a prepared frame for a later one (the pacer's
        /// hold), and its holds in total (µs) over the frames it paced.
        public var heldTicks = 0
        public var pacedFrames = 0
        public var holdUS: UInt64 = 0

        public init() {}
    }

    private let ring: Ring?

    /// One surface of the ring.
    private final class Slot: @unchecked Sendable {
        /// Replaced (engine queue, while the slot is `.writing`) when the
        /// window server holds it past `Ring.inUseGraceTicks`; read on main
        /// only after `tick` takes the slot (the ring's lock orders the two).
        var surface: IOSurface
        // Engine queue only.
        var primed = false
        /// Tiles changed since this surface was last brought up to date, and
        /// a mark per tile listed (so a tile is listed once).
        var backlog: [Int] = []
        var mark: [Bool]
        // The prepared frame: written on the engine queue while the surface
        // is `.writing`, read on main after `tick` takes it (the ring's lock
        // orders the two; the queue doesn't write them again until the
        // surface is free).
        var captureTimestampsUS: [UInt64] = []
        var blitUS: UInt64 = 0
        var completedUS: UInt64 = 0
        /// When its last changes landed (`prepare`'s `nowUS`), and the
        /// pacer's playout time on that clock: not flipped on a tick before it.
        var preparedUS: UInt64 = 0
        var notBeforeUS: UInt64 = 0
        /// Prepared while the pacer was engaged: newer changes don't fold
        /// into it (they'd replace a frame waiting its turn).
        var paced = false

        init(surface: IOSurface, tiles: Int) {
            self.surface = surface
            mark = [Bool](repeating: false, count: tiles)
            backlog.reserveCapacity(tiles)
            captureTimestampsUS.reserveCapacity(256)
        }
    }

    enum Role: Equatable { case free, writing, prepared, front, retired }

    /// Roles and ages, behind the ring's lock.
    private struct RingState {
        var role: [Role]
        /// For a retired surface: the display tick count when it was flipped away from.
        var retiredTick: [UInt64]
        var front = -1
        /// A display tick found a surface being written and nothing prepared.
        var lateWanted = false
        var stats = RingStats()
    }

    private final class Ring: @unchecked Sendable {
        /// A retired surface still in use this many ticks after it was
        /// flipped away from is replaced, when no other surface is free, by
        /// a fresh one (never written: the window server may still read it):
        /// a use count that never drops must not freeze the picture.
        static let inUseGraceTicks: UInt64 = 8
        /// A paced frame flips on a tick no more than this before its playout time.
        static let holdSlackUS: UInt64 = 1_000

        let slots: [Slot]
        let inUse: @Sendable (IOSurface) -> Bool
        let state: Mutex<RingState>
        /// Display ticks seen (`tick`). Any thread.
        let ticks = Atomic<UInt64>(0)
        /// A surface is prepared or being written: `tick` must look (under
        /// the lock). False lets an idle tick return without locking.
        let attention = Atomic<Bool>(false)
        /// A prepare found no surface to write: the display tick runs it again.
        let deferred = Atomic<Bool>(false)
        /// The person's latest input (uptime µs; 0 = none): the pacer's reset,
        /// and a held frame's release.
        let lastInputUS = Atomic<UInt64>(0)

        // Engine queue only.
        var pacer: MotionPlayoutPacer?
        var drained: [Int] = []
        var drainedTS: [UInt64] = []
        /// Capture timestamps of changes not yet on a prepared surface.
        var carryTS: [UInt64] = []
        /// Changes drained but not yet on a prepared surface (a prepare was deferred).
        var owed = false
        var everPrepared = false
        var lastVideoFrames = 0
        /// The playout time and pacing of the changes not yet on a surface.
        var pendingNotBeforeUS: UInt64 = 0
        var pendingPaced = false

        init(surfaces: [IOSurface], tiles: Int, playout: MotionPlayoutPacer?, inUse: @escaping @Sendable (IOSurface) -> Bool) {
            slots = surfaces.map { Slot(surface: $0, tiles: tiles) }
            self.inUse = inUse
            pacer = playout
            state = Mutex(RingState(role: [Role](repeating: .free, count: surfaces.count),
                                    retiredTick: [UInt64](repeating: 0, count: surfaces.count)))
            drained.reserveCapacity(tiles)
            drainedTS.reserveCapacity(256)
            carryTS.reserveCapacity(256)
        }

        /// Under the lock, after any role change.
        func noteAttention(_ s: RingState) {
            attention.store(s.role.contains(.prepared) || s.role.contains(.writing), ordering: .sequentiallyConsistent)
        }
    }

    /// Any thread, lock-free: a prepare was deferred (no surface could be
    /// written), so the display tick should have `prepare` run again.
    public var needsPrepare: Bool { ring?.deferred.load(ordering: .relaxed) ?? false }

    /// Any thread: the person at this Viewer sent input (`nowUS`: uptime µs).
    /// The pacer drops to no delay at once, and a frame it holds flips on
    /// the next tick.
    public func noteInput(nowUS: UInt64 = uptimeUS()) {
        ring?.lastInputUS.store(max(nowUS, 1), ordering: .relaxed)
    }

    /// Main thread: the ring's counters so far.
    public var ringStats: RingStats { ring?.state.withLock { $0.stats } ?? RingStats() }

    /// Pre-tick, engine queue (`nowUS`: uptime µs): drain the engine's changes
    /// into every surface's backlog, then bring a writable surface up to date
    /// — the prepared one if it isn't flipped yet (coalescing), else a free
    /// one, else a fresh surface in place of one the window server has held
    /// past the grace ticks — and publish it for the next display tick.
    /// Allocation-free once warm, unless it makes that fresh surface. Nil-safe
    /// against a canvas of another size (§4.10), like `blit`.
    @discardableResult
    public func prepare(from engine: ViewerEngine, nowUS: UInt64 = uptimeUS()) -> Prepared {
        guard let ring else { preconditionFailure("prepare needs a pre-tick presenter") }
        guard let eg = engine.grid, eg.width == grid.width, eg.height == grid.height else { return .idle }
        engine.drainDirtyTiles(into: &ring.drained)
        engine.drainAppliedCaptureTimestamps(into: &ring.drainedTS)
        let videoFrames = engine.stats.videoFramesApplied
        let video = videoFrames != ring.lastVideoFrames
        ring.lastVideoFrames = videoFrames
        if !ring.drained.isEmpty {
            for slot in ring.slots where slot.primed {
                for tile in ring.drained where !slot.mark[tile] {
                    slot.mark[tile] = true
                    slot.backlog.append(tile)
                }
            }
            ring.carryTS.append(contentsOf: ring.drainedTS)
            var hold: UInt64 = 0
            if ring.pacer != nil { // (mutated in place)
                var newest: UInt64 = 0
                for ts in ring.drainedTS where ts > newest { newest = ts }
                hold = ring.pacer?.arrival(nowUS: nowUS, video: video, captureUS: newest,
                                           lastInputUS: ring.lastInputUS.load(ordering: .relaxed)) ?? 0
                ring.pendingPaced = ring.pacer?.isEngaged ?? false
            }
            ring.pendingNotBeforeUS = nowUS + hold
            ring.owed = true
        } else if !ring.owed && ring.everPrepared {
            return .idle // (capture times of records that lost to newer ones: dropped, as `blit` does)
        }
        // Which surface: the prepared one (fold the changes in), or a free one,
        // or (none free) a fresh one in place of a surface held past the grace ticks.
        let ticks = ring.ticks.load(ordering: .sequentiallyConsistent)
        let pick: (index: Int, coalescing: Bool, replacing: Bool)? = ring.state.withLock { s in
            if let p = s.role.firstIndex(of: .prepared) {
                if ring.slots[p].paced {
                    s.stats.deferred += 1
                    return nil
                }
                s.role[p] = .writing
                s.stats.coalesced += 1
                ring.noteAttention(s)
                return (p, true, false)
            }
            var best: Int?
            var bestCost = Int.max
            var stuck: Int? // the surface held longest past the grace ticks
            for i in s.role.indices {
                switch s.role[i] {
                case .free:
                    break
                case .retired:
                    guard ticks > s.retiredTick[i] else { continue }
                    if ring.inUse(ring.slots[i].surface) {
                        // Never written while the window server may read it.
                        s.stats.inUseWaits += 1
                        guard ticks > s.retiredTick[i] + Ring.inUseGraceTicks else { continue }
                        if let held = stuck, s.retiredTick[held] <= s.retiredTick[i] { continue }
                        stuck = i
                        continue
                    }
                default:
                    continue
                }
                let cost = ring.slots[i].primed ? ring.slots[i].backlog.count : Int.max - 1
                if cost < bestCost { (best, bestCost) = (i, cost) }
            }
            var replacing = false
            if best == nil, let stuck {
                (best, replacing) = (stuck, true)
                s.stats.inUseReplaced += 1
            }
            guard let best else {
                s.stats.deferred += 1
                return nil
            }
            s.role[best] = .writing
            s.stats.prepared += 1
            ring.noteAttention(s)
            return (best, false, replacing)
        }
        guard let pick else {
            ring.deferred.store(true, ordering: .relaxed)
            return .deferred
        }
        let (index, coalescing, replacing) = pick
        let slot = ring.slots[index]
        if replacing {
            // The window server has held this surface past the grace ticks (a stuck
            // use count, or a long read): a fresh one takes its place, with a whole
            // copy, and the ring lets go of the held one unwritten (the window server
            // keeps its own reference). The ring's only allocation, off the normal path.
            slot.surface = Self.makeSurface(grid)
            slot.primed = false
        }
        duringCopyForTests?()
        let startUS = Self.uptimeUS()
        let full = !slot.primed
        let copied = slot.mark.withUnsafeMutableBufferPointer { marks in
            copyTiles(from: engine, into: slot.surface, full: full, marks: marks, markingLists: false, slot.backlog, [])
        }
        if full { for tile in slot.backlog { slot.mark[tile] = false } }
        guard copied else {
            // (no canvas: unreachable with a matching grid) back as it was
            ring.state.withLock { s in
                s.role[index] = coalescing ? .prepared : .free
                ring.noteAttention(s)
            }
            return .idle
        }
        slot.backlog.removeAll(keepingCapacity: true)
        slot.primed = true
        let doneUS = Self.uptimeUS()
        if !coalescing {
            slot.captureTimestampsUS.removeAll(keepingCapacity: true)
            slot.blitUS = 0
        }
        slot.captureTimestampsUS.append(contentsOf: ring.carryTS)
        ring.carryTS.removeAll(keepingCapacity: true)
        slot.blitUS += doneUS - startUS
        slot.completedUS = doneUS
        slot.preparedUS = nowUS
        slot.notBeforeUS = ring.pendingNotBeforeUS
        slot.paced = ring.pendingPaced
        ring.owed = false
        ring.everPrepared = true
        ring.deferred.store(false, ordering: .relaxed)
        let late: Bool = ring.state.withLock { s in
            s.role[index] = .prepared
            let late = s.lateWanted
            s.lateWanted = false
            ring.noteAttention(s)
            return late
        }
        return late ? .readyLate : .ready
    }

    /// Pre-tick, main thread, once at the top of every display tick
    /// (`nowUS`: uptime µs): counts the tick (a surface flipped away from
    /// before it may be written again) and hands back the prepared frame to
    /// flip, if there is one and the pacer isn't holding it. Lock-free while
    /// nothing is prepared, being written or waiting for a surface.
    public func tick(nowUS: UInt64 = uptimeUS()) -> Frame? {
        guard let ring else { return nil }
        let ticks = ring.ticks.add(1, ordering: .sequentiallyConsistent).newValue
        guard ring.attention.load(ordering: .sequentiallyConsistent) || ring.deferred.load(ordering: .relaxed) else {
            return nil
        }
        return take(ring, ticks: ticks, nowUS: nowUS, late: false)
    }

    /// Pre-tick, main thread: the prepared frame a display tick missed while
    /// it was being copied (`Prepared.readyLate`), flipped now; nil if a tick
    /// took it since, or the pacer holds it.
    public func takeLate(nowUS: UInt64 = uptimeUS()) -> Frame? {
        guard let ring else { return nil }
        return take(ring, ticks: ring.ticks.load(ordering: .sequentiallyConsistent), nowUS: nowUS, late: true)
    }

    private func take(_ ring: Ring, ticks: UInt64, nowUS: UInt64, late: Bool) -> Frame? {
        let taken: Int? = ring.state.withLock { s in
            guard let p = s.role.firstIndex(of: .prepared) else {
                // Being copied, or waiting for a surface (the tick retries
                // it): flip it the moment it's ready, not a tick later.
                if !late, s.role.contains(.writing) || ring.deferred.load(ordering: .relaxed) { s.lateWanted = true }
                return nil
            }
            let slot = ring.slots[p]
            // Held for its playout time, unless the person's input came since it was prepared.
            let input = ring.lastInputUS.load(ordering: .relaxed)
            if slot.notBeforeUS > nowUS + Ring.holdSlackUS, input < slot.preparedUS {
                if !late { s.stats.heldTicks += 1 }
                return nil
            }
            if s.front >= 0 {
                s.role[s.front] = .retired
                s.retiredTick[s.front] = ticks
            }
            s.role[p] = .front
            s.front = p
            if late { s.stats.lateFlips += 1 } else { s.stats.tickFlips += 1 }
            if slot.paced {
                s.stats.pacedFrames += 1
                s.stats.holdUS += slot.notBeforeUS > slot.preparedUS ? slot.notBeforeUS - slot.preparedUS : 0
            }
            ring.noteAttention(s)
            return p
        }
        guard let taken else { return nil }
        let slot = ring.slots[taken]
        return Frame(surface: slot.surface, captureTimestampsUS: slot.captureTimestampsUS,
                     blitUS: slot.blitUS, completedUptimeUS: slot.completedUS)
    }

    /// Tests: runs in `prepare` once a surface is claimed, before its copy
    /// (a display tick landing mid-copy). Engine queue.
    var duringCopyForTests: (() -> Void)?

    /// Tests: each surface's role, in ring order.
    func ringRoles() -> [Role] { ring?.state.withLock { $0.role } ?? [] }

    /// Tests: the ring's surfaces, as its slots hold them now. Engine queue.
    var ringSurfaces: [IOSurface] { ring?.slots.map(\.surface) ?? [] }
}
