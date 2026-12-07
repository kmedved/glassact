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
    /// `reusing`: surfaces made ahead (Wave 8.3), taken when they're for this grid; otherwise
    /// (nil, or another size) the presenter makes its own, as it always did.
    public init(grid: TileGrid, reusing prepared: PreparedSurfaces? = nil) {
        self.grid = grid
        if let prepared, prepared.matches(grid) {
            surfaces = prepared.surfaces
            reusedPreparedSurfaces = true
        } else {
            surfaces = (0..<2).map { _ in Self.makeSurface(grid) }
            reusedPreparedSurfaces = false
        }
        unionMark = [Bool](repeating: false, count: grid.count)
        currentDirty.reserveCapacity(grid.count)
        previousDirty.reserveCapacity(grid.count)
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
        guard let eg = engine.grid, eg.width == grid.width, eg.height == grid.height else { return nil }
        engine.drainDirtyTiles(into: &currentDirty)
        engine.drainAppliedCaptureTimestamps(into: &captureTimestamps)
        let fullBlit = !primed[back]
        guard fullBlit || !currentDirty.isEmpty || !previousDirty.isEmpty else { return nil }
        let startUS = Self.uptimeUS()
        let surface = surfaces[back]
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
            if fullBlit {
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
                for index in currentDirty { unionMark[index] = true }
                for index in previousDirty { unionMark[index] = true }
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
                for index in currentDirty { blitRun(at: index) }
                for index in previousDirty { blitRun(at: index) }
            }
            return true
        }
        guard blitted == true else { return nil }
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
}
