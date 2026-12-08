public import IOSurface
import CoreGraphics
import Dispatch
import GlassActSync
import Metal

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
/// The zero-copy GPU composite (§5, darko-display Wave 10C-2, with an engine
/// made with `gpuComposite`): three surfaces as a ring (`gpuComposite`), the
/// union of the last three drains; tiles showing a native frame are written by
/// one Metal pass (`MetalCompositeKernel`), the rest copied as before, and
/// `present(from:landed:)` hands the frame over when the pass completes instead
/// of waiting on the apply queue. One pass at a time; a surface is written
/// only when it's neither the one shown nor the one before it, nor in a pass.
public final class SurfacePresenter: @unchecked Sendable {
    /// A finished blit: the surface to flip to, and the capture timestamps
    /// of the records it newly shows (glass-to-glass telemetry).
    public struct Frame: @unchecked Sendable {
        public let surface: IOSurface
        public let captureTimestampsUS: [UInt64]
        /// How long the copy took, and when it finished (uptime µs) — the
        /// session log's blit cost and blit→flip delay. For a GPU composite:
        /// the apply queue's part (copies and encoding), and the pass's end.
        public let blitUS: UInt64
        public let completedUptimeUS: UInt64
        /// The GPU composite's own time (its pass's start to end, µs); 0 for a CPU composite.
        public let gpuUS: UInt64

        init(surface: IOSurface, captureTimestampsUS: [UInt64], blitUS: UInt64, completedUptimeUS: UInt64,
             gpuUS: UInt64 = 0) {
            self.surface = surface
            self.captureTimestampsUS = captureTimestampsUS
            self.blitUS = blitUS
            self.completedUptimeUS = completedUptimeUS
            self.gpuUS = gpuUS
        }
    }

    /// The composite's per-tile sources (`ViewerEngine.withCompositeSources`): the canvas, the
    /// CPU overlay, or (1…) a GPU entry.
    static let fromCanvas = -1
    static let fromOverlay = 0

    @inline(__always)
    public static func uptimeUS() -> UInt64 { DispatchTime.now().uptimeNanoseconds / 1000 }

    /// Loads the GPU composite's kernel now, waiting for it (the bench): whether it runs here.
    public static func loadGPUComposite() -> Bool { MetalCompositeKernel.loadNow() != nil }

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
    /// How many surfaces this presenter made itself as it was made (on the caller's thread, the
    /// Mac view's main): 0 when prepared surfaces covered them all (Wave 11).
    let madeSurfaces: Int

    /// Three surfaces and a GPU composite that doesn't wait (`present(from:landed:)`; Wave 10C-2).
    public let composesOnGPU: Bool
    /// The ring (an engine with `gpuCompositeRequested`, or `composesOnGPU`): `surfaces.count`
    /// surfaces in turn, each with the drain it was last written from — writing one covers this
    /// drain and the others' (the drains since it was last written: buffer age).
    private var surfaceDrains: [[Int]]
    private var drainScratch: [Int] = []
    private var ringPrimed: [Bool]
    private var ringNext = 0
    /// GPU tiles this present (entry << 24 | tile), and how many each entry has.
    private var gpuTiles = ContiguousArray<UInt32>()
    private var entryCounts = ContiguousArray<Int>(repeating: 0, count: VideoGPUSources.capacity)
    private var entryOffsets = ContiguousArray<Int>(repeating: 0, count: VideoGPUSources.capacity)
    /// The Metal side, made at the first present with GPU tiles.
    private struct GPUState {
        let kernel: MetalCompositeKernel
        /// Each surface as a texture, made once.
        let targets: [any MTLTexture]
        /// The tile list, grouped by entry.
        let tiles: any MTLBuffer
    }
    private var gpu: GPUState?
    /// A pass is running (set on the apply queue at commit, cleared by its completion).
    private let inFlight = Atomic<Bool>(false)
    /// A pass reported an error; the next present falls back (once).
    private let gpuFailed = Atomic<Bool>(false)
    private var failureHandled = false
    /// The running pass's frame, handed over by its completion.
    private struct Pending {
        var surface: IOSurface?
        var captureTimestampsUS: [UInt64] = []
        var blitUS: UInt64 = 0
        var landed: (@Sendable (Frame?) -> Void)?
    }
    private var pending = Pending()
    /// The frames the last pass sampled, kept until a later present (so VideoToolbox doesn't
    /// decode into a buffer the GPU still reads).
    private var passFrames = ContiguousArray<VideoGPUSources.Entry>(repeating: .init(), count: VideoGPUSources.capacity)
    private var passHoldsFrames = false
    /// The sources `passFrames` came from, held with them: their planes are textures of its
    /// `CVMetalTextureCache`, which has to outlive them. A presenter a pass keeps (below) may
    /// outlive the engine that made the frames; the textures released into a cache already gone
    /// crashed (Wave 10C-2 review fix, found by the full suite).
    private var passSources: VideoGPUSources?
    /// The pass's completion handler, made once. A pass with it attached holds the presenter (one
    /// retain at commit, released by `passCompleted`): a view that replaces its presenter while a
    /// pass runs (an in-session resize) still gets the frame's landing, and the frames the pass
    /// samples aren't let go of until it's done.
    private var completion: (@Sendable (any MTLCommandBuffer) -> Void)?
    /// Steps of the GPU composite made to fail (tests).
    var gpuFaults: GPUCompositeFaults = []
    /// Each pass waits for this event to reach this value before it runs (tests: a slow pass).
    var passGate: (event: any MTLSharedEvent, value: UInt64)?

    /// What the ring's presents did (engine queue; tests, the bench).
    public struct CompositeStats: Sendable, Equatable {
        public var cpuPresents = 0
        public var gpuPresents = 0
        /// Bytes the CPU copied into surfaces, and tiles the GPU wrote: all presents, and the last.
        public var cpuCopyBytes = 0
        public var gpuTiles = 0
        public var lastCPUCopyBytes = 0
        public var lastGPUTiles = 0
        /// Times the GPU composite gave up (at most once a session).
        public var fallbacks = 0
        /// Tiles of reduced streams the GPU wrote with the scaled kernel (Wave 11), all presents.
        public var scaledTiles = 0
    }
    public private(set) var compositeStats = CompositeStats()
    /// A reduced stream's luma upscale (Wave 11): the clamped Catmull-Rom, or Wave 10C-2's one
    /// bilinear sample for the bench's before arm (`glassact-bench gpucomposite`) and tests.
    /// Engine queue.
    package var lumaUpscale: CompositeLumaUpscale = .clampedCatmullRom

    /// The surfaces a presenter uses: the flip pair, or three as the GPU composite's ring.
    public static func surfaceCount(gpuComposite: Bool) -> Int { gpuComposite ? 3 : 2 }

    /// Wave 8.3 fast cold connect (§5, §4.10): the presenter's surfaces made ahead, during the
    /// handshake, for the grid the session expects, so the presenter the session window makes
    /// needn't allocate (and fault in) full-canvas surfaces on main as the first picture waits:
    /// the flip pair, or all three of the GPU composite's ring (Wave 11). Immutable once made;
    /// any thread.
    public final class PreparedSurfaces: @unchecked Sendable {
        public let grid: TileGrid
        let surfaces: [IOSurface]

        /// Any thread (off main: it touches every page). The surfaces a presenter made with
        /// `gpuComposite` uses (`surfaceCount`) for `grid`, tagged sRGB, written black so their
        /// pages are in before the first full blit; what a fresh presenter's surfaces hold
        /// (IOSurface memory starts zeroed).
        public init(grid: TileGrid, gpuComposite: Bool = false) {
            self.grid = grid
            surfaces = (0..<SurfacePresenter.surfaceCount(gpuComposite: gpuComposite)).map { _ in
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
    /// (nil, or another size) the presenter makes its own, as it always did. Prepared for the
    /// same `gpuComposite` (`PreparedSurfaces(grid:gpuComposite:)`), they're all it needs: it makes
    /// none (`madeSurfaces`); fewer, it makes the rest; more, it takes the first.
    /// `gpuComposite` (Wave 10C-2; `ViewerEngine.gpuCompositeRequested`): three surfaces, and
    /// `present(from:landed:)` doesn't wait for the GPU.
    public init(grid: TileGrid, reusing prepared: PreparedSurfaces? = nil, gpuComposite: Bool = false) {
        self.grid = grid
        let count = Self.surfaceCount(gpuComposite: gpuComposite)
        if let prepared, prepared.matches(grid) {
            let taken = min(count, prepared.surfaces.count)
            surfaces = Array(prepared.surfaces.prefix(taken)) + (taken..<count).map { _ in Self.makeSurface(grid) }
            madeSurfaces = count - taken
            reusedPreparedSurfaces = true
        } else {
            surfaces = (0..<count).map { _ in Self.makeSurface(grid) }
            madeSurfaces = count
            reusedPreparedSurfaces = false
        }
        composesOnGPU = gpuComposite
        unionMark = [Bool](repeating: false, count: grid.count)
        currentDirty.reserveCapacity(grid.count)
        previousDirty.reserveCapacity(grid.count)
        surfaceDrains = (0..<count).map { _ in
            var d = [Int]()
            d.reserveCapacity(grid.count)
            return d
        }
        drainScratch.reserveCapacity(grid.count)
        ringPrimed = [Bool](repeating: false, count: count)
        gpuTiles.reserveCapacity(grid.count)
        completion = { [weak self] commands in self?.passCompleted(commands) }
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
    /// view adopts a new presenter). A GPU composite is waited for here
    /// (`present(from:landed:)` doesn't).
    public func blit(from engine: ViewerEngine) -> Frame? {
        guard usesRing(engine) else { return legacyBlit(from: engine) }
        if case let .frame(frame) = compose(from: engine, landed: nil) { return frame }
        return nil
    }

    /// Engine queue: `blit`, without waiting for a GPU composite (Wave 10C-2). False: nothing to
    /// present, and `landed` isn't called. True: `landed` gets the frame — here, before this
    /// returns, for a CPU composite; on Metal's completion thread once a GPU composite's pass
    /// finishes (nil if the GPU failed it: the next present composites on the CPU, everything
    /// repainted). Start no other present before `landed` (another returns false meanwhile).
    public func present(from engine: ViewerEngine, landed: @escaping @Sendable (Frame?) -> Void) -> Bool {
        guard usesRing(engine) else {
            guard let frame = legacyBlit(from: engine) else { return false }
            landed(frame)
            return true
        }
        switch compose(from: engine, landed: landed) {
        case .nothing: return false
        case let .frame(frame):
            landed(frame)
            return true
        case .pending: return true
        }
    }

    /// The ring's path: a GPU-composite presenter, or any presenter of an engine that may hold
    /// native frames. Otherwise the two-surface blit, exactly as before Wave 10C-2.
    private func usesRing(_ engine: ViewerEngine) -> Bool {
        composesOnGPU || engine.gpuCompositeRequested
    }

    /// The two-surface blit (no GPU composite anywhere): as it was.
    private func legacyBlit(from engine: ViewerEngine) -> Frame? {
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

    // MARK: - The ring and the GPU composite (Wave 10C-2)

    private enum Outcome {
        case nothing
        case frame(Frame)
        case pending
    }

    /// One present on the ring: drain, mark the union, copy the canvas and CPU-overlay tiles
    /// (span-coalesced as `legacyBlit`'s), list the native-frame tiles, and if there are any,
    /// write them in one Metal pass — waited for here without `landed`, else handed over by
    /// the pass's completion.
    private func compose(from engine: ViewerEngine, landed: (@Sendable (Frame?) -> Void)?) -> Outcome {
        guard let eg = engine.grid, eg.width == grid.width, eg.height == grid.height,
              !inFlight.load(ordering: .sequentiallyConsistent) else { return .nothing }
        if passHoldsFrames {
            releasePassFrames()
        }
        if gpuFailed.load(ordering: .sequentiallyConsistent), !failureHandled {
            // The last pass failed (its frame wasn't shown): the CPU composite from here on,
            // every surface repainted in full.
            failureHandled = true
            fallBack(engine, reason: "gpu_error")
        }
        engine.drainDirtyTiles(into: &drainScratch)
        engine.drainAppliedCaptureTimestamps(into: &captureTimestamps)
        let next = ringNext
        let fullBlit = !ringPrimed[next]
        var any = fullBlit || !drainScratch.isEmpty
        if !any {
            for s in 0..<surfaceDrains.count where s != next && !surfaceDrains[s].isEmpty {
                any = true
                break
            }
        }
        guard any else { return .nothing }
        let startUS = Self.uptimeUS()
        let surface = surfaces[next]
        gpuTiles.removeAll(keepingCapacity: true)
        for e in 0..<entryCounts.count { entryCounts[e] = 0 }
        var copied = 0
        surface.lock(options: [], seed: nil)
        let sources: VideoGPUSources? = engine.withCompositeSources { canvas, overlay, gpuSources, source in
            copied = copyTiles(into: surface, full: fullBlit, next: next, canvas: canvas, overlay: overlay,
                               source: source)
            return gpuSources
        } ?? nil
        surface.unlock(options: [], seed: nil)
        compositeStats.lastCPUCopyBytes = copied
        compositeStats.cpuCopyBytes += copied
        compositeStats.lastGPUTiles = gpuTiles.count
        if gpuTiles.isEmpty || sources == nil {
            compositeStats.cpuPresents += 1
            advance(next)
            let doneUS = Self.uptimeUS()
            return .frame(Frame(surface: surface, captureTimestampsUS: takeTimestamps(),
                                blitUS: doneUS - startUS, completedUptimeUS: doneUS))
        }
        let gpu = sources.flatMap { gpuState($0.kernel) }
        guard let sources, let gpu, let pass = makePass(gpu) else {
            // The GPU half can't run: what it would have drawn goes to the CPU overlay, and this
            // present starts again on the CPU, every surface repainted. (Recursion ends: the
            // engine has no native frames after this.)
            fallBack(engine, reason: gpu == nil ? "surface_texture" : "command_buffer")
            return compose(from: engine, landed: landed)
        }
        let commands = pass.commands, encoder = pass.encoder
        encode(encoder, gpu: gpu, sources: sources, target: gpu.targets[next])
        encoder.endEncoding()
        compositeStats.gpuPresents += 1
        compositeStats.gpuTiles += gpuTiles.count
        advance(next)
        let blitUS = Self.uptimeUS() - startUS
        guard let landed else {
            commands.commit()
            commands.waitUntilCompleted()
            guard commands.status == .completed, !gpuFaults.contains(.gpu) else {
                gpuFailed.store(true, ordering: .sequentiallyConsistent)
                owesBlit.store(true, ordering: .relaxed)
                return .nothing
            }
            return .frame(Frame(surface: surface, captureTimestampsUS: takeTimestamps(), blitUS: blitUS,
                                completedUptimeUS: Self.uptimeUS(), gpuUS: Self.gpuUS(commands)))
        }
        pending = Pending(surface: surface, captureTimestampsUS: takeTimestamps(), blitUS: blitUS, landed: landed)
        inFlight.store(true, ordering: .sequentiallyConsistent)
        if let completion {
            // Held until the pass completes, whatever lets go of the presenter meanwhile: Metal
            // calls the handler exactly once, failed pass or not, and `passCompleted` releases
            // this (a retain, not an allocation: INV-7).
            _ = Unmanaged.passRetained(self)
            commands.addCompletedHandler(completion)
        }
        commands.commit()
        return .pending
    }

    /// The pass's command buffer and encoder (nil: Metal made neither), after a test's gate.
    private func makePass(_ gpu: GPUState) -> (commands: any MTLCommandBuffer, encoder: any MTLComputeCommandEncoder)? {
        guard let commands = gpu.kernel.queue.makeCommandBuffer() else { return nil }
        if let passGate { commands.encodeWaitForEvent(passGate.event, value: passGate.value) }
        guard let encoder = commands.makeComputeCommandEncoder() else { return nil }
        return (commands, encoder)
    }

    /// The canvas and CPU-overlay tiles of this present's union (all of them for a surface never
    /// filled) copied into `surface` (locked), span by span as `legacyBlit` copies; native-frame
    /// tiles listed in `gpuTiles` instead. Returns the bytes copied.
    private func copyTiles(into surface: IOSurface, full: Bool, next: Int, canvas: UnsafeRawBufferPointer,
                           overlay: UnsafeRawBufferPointer?, source: (Int) -> Int) -> Int {
        let dstBase = surface.baseAddress
        let dstBytesPerRow = surface.bytesPerRow
        let grid = self.grid
        let canvasBase = canvas.baseAddress!
        let overlayBase = overlay?.baseAddress
        let srcBytesPerRow = grid.width * 4
        var copied = 0
        // Tiles `first...last` of one tile row, all from source `code`: a GPU entry's go on the
        // list; the canvas's or the overlay's are copied, one copy a pixel row across them all.
        func span(_ first: Int, _ last: Int, _ code: Int) {
            if code > 0 {
                for t in first...last { gpuTiles.append(UInt32(code) << 24 | UInt32(t)) }
                entryCounts[code] += last - first + 1
                return
            }
            let src = code == Self.fromOverlay ? overlayBase ?? canvasBase : canvasBase
            let (x, y, _, th) = grid.rect(of: first)
            let (lastX, _, lastW, _) = grid.rect(of: last)
            let bytes = (lastX + lastW - x) * 4
            var dst = dstBase.advanced(by: y * dstBytesPerRow + x * 4)
            var from = src.advanced(by: y * srcBytesPerRow + x * 4)
            copied += bytes * th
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
                var code = source(first)
                for index in (first + 1)..<end {
                    let c = source(index)
                    guard c != code else { continue }
                    span(first, index - 1, code)
                    first = index
                    code = c
                }
                span(first, end - 1, code)
            }
            return copied
        }
        for index in drainScratch { unionMark[index] = true }
        for s in 0..<surfaceDrains.count where s != next {
            for index in surfaceDrains[s] { unionMark[index] = true }
        }
        // The run of marked tiles around `index` on its row from the same source, as one span;
        // clearing their marks means each tile is visited once, whichever list names it first.
        func run(at index: Int) {
            guard unionMark[index] else { return }
            let code = source(index)
            let rowStart = index - index % grid.cols, rowEnd = rowStart + grid.cols
            var first = index, last = index
            while first > rowStart, unionMark[first - 1], source(first - 1) == code { first -= 1 }
            while last + 1 < rowEnd, unionMark[last + 1], source(last + 1) == code { last += 1 }
            for i in first...last { unionMark[i] = false }
            span(first, last, code)
        }
        for index in drainScratch { run(at: index) }
        for s in 0..<surfaceDrains.count where s != next {
            for index in surfaceDrains[s] { run(at: index) }
        }
        return copied
    }

    /// The pass: the tile list grouped by entry, then a dispatch an entry (its planes, its rect
    /// and matrix; a threadgroup grid of 64×64 a tile, z its tiles). The entries' frames are
    /// kept (`passFrames`) until a later present.
    private func encode(_ encoder: any MTLComputeCommandEncoder, gpu: GPUState, sources: VideoGPUSources,
                        target: any MTLTexture) {
        var offset = 0
        for e in 0..<entryCounts.count {
            entryOffsets[e] = offset
            offset += entryCounts[e]
        }
        let list = gpu.tiles.contents().bindMemory(to: UInt32.self, capacity: max(1, grid.count))
        for packed in gpuTiles {
            let e = Int(packed >> 24)
            list[entryOffsets[e]] = packed & 0xFF_FFFF
            entryOffsets[e] += 1
        }
        encoder.setTexture(target, index: 2)
        encoder.setBuffer(gpu.tiles, offset: 0, index: 0)
        let side = gpu.kernel.groupSide
        var first = 0
        var scaledSet: Bool?
        for e in 1..<entryCounts.count where entryCounts[e] > 0 {
            let count = entryCounts[e]
            defer { first += count }
            passFrames[e] = sources.entries[e]
            if passSources !== sources { passSources = sources }
            passHoldsFrames = true
            let entry = sources.entries[e]
            // (never skipped: `withCompositeSources` names only entries the pass can sample)
            guard entry.hasFrame, entry.width > 0, entry.height > 0 else { continue }
            // A reduced stream's luma by the clamped Catmull-Rom (Wave 11); a full-scale frame by
            // Wave 10C-2's one-sample kernel, as before.
            let pipeline = gpu.kernel.pipeline(codedWidth: entry.codedWidth, codedHeight: entry.codedHeight,
                                               width: entry.width, height: entry.height, luma: lumaUpscale)
            let scaled = pipeline === gpu.kernel.scaledPipeline
            if scaledSet != scaled {
                encoder.setComputePipelineState(pipeline)
                scaledSet = scaled
            }
            if scaled { compositeStats.scaledTiles += count }
            let m = MetalCompositeKernel.matrix(bt601: entry.bt601)
            var params = MetalCompositeKernel.Params(
                originX: Int32(entry.x), originY: Int32(entry.y),
                invWidth: 1 / Float(entry.width), invHeight: 1 / Float(entry.height),
                crR: m.crR, cbG: m.cbG, crG: m.crG, cbB: m.cbB,
                offset: UInt32(first + entryCounts[0]), cols: UInt32(grid.cols),
                canvasWidth: UInt32(grid.width), canvasHeight: UInt32(grid.height))
            encoder.setTexture(entry.luma, index: 0)
            encoder.setTexture(entry.chroma, index: 1)
            encoder.setBytes(&params, length: MemoryLayout<MetalCompositeKernel.Params>.stride, index: 1)
            encoder.dispatchThreadgroups(MTLSize(width: TileGrid.tileSize / side, height: TileGrid.tileSize / side,
                                                 depth: count),
                                         threadsPerThreadgroup: MTLSize(width: side, height: side, depth: 1))
        }
    }

    /// The Metal side for `kernel`, made once (nil: a surface wouldn't wrap as a texture).
    private func gpuState(_ kernel: MetalCompositeKernel) -> GPUState? {
        if let gpu, gpu.kernel === kernel { return gpu }
        guard !gpuFaults.contains(.surfaceTexture) else { return nil }
        let desc = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .bgra8Unorm, width: grid.width,
                                                            height: grid.height, mipmapped: false)
        desc.usage = [.shaderWrite]
        desc.storageMode = .shared
        var targets: [any MTLTexture] = []
        for surface in surfaces {
            guard let texture = kernel.device.makeTexture(descriptor: desc, iosurface: surface, plane: 0) else { return nil }
            targets.append(texture)
        }
        guard let tiles = kernel.device.makeBuffer(length: max(4, grid.count * 4), options: .storageModeShared) else {
            return nil
        }
        let made = GPUState(kernel: kernel, targets: targets, tiles: tiles)
        gpu = made
        return made
    }

    /// The GPU composite gives up for the session: the engine puts what it showed in the CPU
    /// overlay; every surface is repainted in full on the CPU.
    private func fallBack(_ engine: ViewerEngine, reason: String) {
        engine.endGPUComposite(reason: reason)
        for s in 0..<ringPrimed.count { ringPrimed[s] = false }
        compositeStats.fallbacks += 1
        owesBlit.store(true, ordering: .relaxed)
    }

    /// Surface `next` was written: it keeps this drain, the ring moves on, and whether the next
    /// surface still owes a present (never filled, or drains it hasn't seen).
    private func advance(_ next: Int) {
        ringPrimed[next] = true
        swap(&surfaceDrains[next], &drainScratch)
        ringNext = (next + 1) % surfaces.count
        var owes = !ringPrimed[ringNext]
        for s in 0..<surfaceDrains.count where !owes && s != ringNext && !surfaceDrains[s].isEmpty { owes = true }
        owesBlit.store(owes, ordering: .relaxed)
    }

    /// This present's capture timestamps for its frame (an empty one shares nothing, so the
    /// presenter's array stays its own).
    private func takeTimestamps() -> [UInt64] {
        guard !captureTimestamps.isEmpty else { return [] }
        let taken = captureTimestamps
        captureTimestamps.removeAll(keepingCapacity: true)
        return taken
    }

    private static func gpuUS(_ commands: any MTLCommandBuffer) -> UInt64 {
        UInt64(max(0, commands.gpuEndTime - commands.gpuStartTime) * 1_000_000)
    }

    /// Metal's completion thread: the frame to its caller (nil when the pass failed; the next
    /// present falls back), the presenter free for the next, and the pass's hold on it let go
    /// (the last reference, if the view replaced it: it goes once this returns, its frames with it).
    /// Lets go of the last pass's frames (`passSources` stays until other sources replace it, or
    /// the presenter goes: no reference churn a present).
    private func releasePassFrames() {
        for e in 0..<passFrames.count { passFrames[e] = .init() }
        passHoldsFrames = false
    }

    deinit {
        // In this order whatever thread the last reference goes on (a pass's completion, Metal's
        // queue): the textures before the cache they came from.
        releasePassFrames()
        passSources = nil
    }

    private func passCompleted(_ commands: any MTLCommandBuffer) {
        defer { Unmanaged.passUnretained(self).release() }
        let ok = commands.status == .completed && !gpuFaults.contains(.gpu)
        let done = pending
        // Let go of the landing (Wave 11.5 review, Sol): a closure kept here past the pass holds
        // whatever it captured, and darko's iOS canvas tees into a box that owns this presenter.
        pending = Pending()
        var frame: Frame?
        if ok, let surface = done.surface {
            frame = Frame(surface: surface, captureTimestampsUS: done.captureTimestampsUS, blitUS: done.blitUS,
                          completedUptimeUS: Self.uptimeUS(), gpuUS: Self.gpuUS(commands))
        } else {
            gpuFailed.store(true, ordering: .sequentiallyConsistent)
            owesBlit.store(true, ordering: .relaxed)
        }
        inFlight.store(false, ordering: .sequentiallyConsistent)
        done.landed?(frame)
    }
}
