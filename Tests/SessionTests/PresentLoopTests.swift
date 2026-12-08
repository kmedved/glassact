import CoreVideo
import Darwin
import Dispatch
import Foundation
import Metal
@testable import GlassActCore
@testable import GlassActSession
import GlassActSync
import GlassActTestSupport
import GlassActTransport
import GlassActWire
import Testing
import VideoToolbox

/// The views' present loop (darko-display Wave 11.5, `PresentLoop`): one present at a time; a
/// present for a presenter the view replaced (or a view that stopped) still lands, freeing the
/// next, but isn't shown; `run` hands each landing to the engine queue's side (darko's Picture in
/// Picture tee) ahead of any present the view starts after it — on the CPU path in the same queue
/// turn, before main hears of it; otherwise queued before main is told, so main may run first,
/// but the view's next present queues behind it; a gated pass lands only once it runs, even with
/// its presenter dropped; a failed pass lands nothing; and `run` takes no first picture itself.
@Suite(.serialized) struct PresentLoopTests {
    // MARK: - The view's state

    @Test func onePresentAtATime() {
        var loop = PresentLoop()
        let first = loop.begin()
        #expect(first == 0)
        #expect(loop.inFlight)
        let blocked = loop.begin()
        #expect(blocked == nil, "one in flight: the next tick starts nothing")
        let shown = loop.land(generation: 0)
        #expect(shown, "its frame shows")
        #expect(!loop.inFlight)
        let next = loop.begin()
        #expect(next == 0, "the next present starts")
    }

    @Test func aReplacedPresentersPresentLandsButIsntShown() {
        var loop = PresentLoop()
        let old = loop.begin() ?? -1
        loop.supersede() // an in-session resize while the pass runs
        let blocked = loop.begin()
        #expect(blocked == nil, "the old presenter's pass still holds the next present back")
        let oldShown = loop.land(generation: old)
        #expect(!oldShown, "its frame isn't shown")
        #expect(!loop.inFlight, "its landing frees the next")
        let next = loop.begin()
        #expect(next == 1)
        let shown = loop.land(generation: next ?? -1)
        #expect(shown)
    }

    @Test func stoppingDropsWhatsInFlightAndWhatCameBefore() {
        var loop = PresentLoop()
        let first = loop.begin() ?? -1
        loop.supersede() // the view stops presenting (darko's iOS teardown)
        loop.supersede() // and a resize lands meanwhile
        #expect(loop.generation == 2)
        let firstShown = loop.land(generation: first)
        #expect(!firstShown)
        let next = loop.begin() ?? -1
        let shown = loop.land(generation: next)
        #expect(next == 2 && shown)
    }

    // MARK: - run

    /// What a present did, in order (the engine queue's side and main's).
    final class Log: Sendable {
        private let events = Mutex<[String]>([])
        func add(_ e: String) { events.withLock { $0.append(e) } }
        var all: [String] { events.withLock { $0 } }
    }

    /// A view's main-thread half: its loop, and whether each landing was shown.
    @MainActor final class FakeCanvas {
        var loop = PresentLoop()
        var shown: [Bool] = []
        func landed(_ frame: SurfacePresenter.Frame?, generation: Int) {
            shown.append(loop.land(generation: generation) && frame != nil)
        }
    }

    /// The canvas's `begin` (a display tick), for `#require`.
    @MainActor static func begin(_ canvas: FakeCanvas) -> Int? { canvas.loop.begin() }

    @MainActor static func until(_ condition: () -> Bool) async {
        for _ in 0 ..< 400 where !condition() { try? await Task.sleep(for: .milliseconds(5)) }
    }

    /// Once main has had `landings` landings: the log as the engine queue sees it in its next turn,
    /// where the view's next present would run. A landing that went to the queue's side in a later
    /// turn than its own (`queue.async`, then main) races main's half, so the order across the two
    /// queues isn't fixed; what is: that turn comes after the tee.
    @MainActor static func logAtNextPresent(_ canvas: FakeCanvas, landings: Int, controller: ViewerController,
                                            log: Log) async -> [String] {
        await until { canvas.shown.count == landings }
        return controller.queue.sync { log.all }
    }

    static let onEngineQueue = DispatchSpecificKey<Int>()

    /// A controller whose engine has a 128×64 canvas with content applied (so a present has a
    /// frame and a first-picture candidate). Its queue is marked, to tell where a hook ran.
    static func controllerWithContent() -> ViewerController {
        let controller = ViewerController(host: "127.0.0.1", port: 9, fingerprint: "", identity: nil)
        controller.queue.setSpecific(key: onEngineQueue, value: 1)
        controller.queue.sync {
            let hello = ControlMessage.hello(ver: WireVersion.current, width: 128, height: 64, tileSize: 64,
                                             pixfmt: PixelFormat.bgra8sRGB, caps: 0)
            controller.engine.handleControl(Data(hello.encoded()), nowUS: 1_000)
            FirstPictureLandingTests.tile(controller.engine)
        }
        return controller
    }

    /// One `run` on the controller's queue, logging both hooks.
    static func run(_ presenter: SurfacePresenter, engine: ViewerEngine, controller: ViewerController, log: Log,
                    canvas: FakeCanvas, generation: Int) {
        controller.queue.async {
            PresentLoop.run(presenter, engine: engine, controller: controller, queued: { frame in
                log.add("queued frame=\(frame != nil) engine_queue=\(DispatchQueue.getSpecific(key: onEngineQueue) == 1)")
            }, landed: { frame, first in
                log.add("landed frame=\(frame != nil) first=\(first != nil) main=\(pthread_main_np() == 1)")
                canvas.landed(frame, generation: generation)
            })
        }
    }

    /// The two-surface blit (no GPU composite), as the views always ran it: its frame goes to the
    /// tee on the queue, then lands on main with the first-picture candidate, which `run` doesn't
    /// take (the view's landing does).
    @Test @MainActor func theBlitsFrameIsTeedThenLands() async throws {
        let controller = Self.controllerWithContent()
        let presenter = SurfacePresenter(grid: TileGrid(width: 128, height: 64))
        let canvas = FakeCanvas(), log = Log()
        let generation = try #require(Self.begin(canvas))
        Self.run(presenter, engine: controller.engine, controller: controller, log: log, canvas: canvas,
                 generation: generation)
        await Self.until { log.all.count == 2 }
        #expect(log.all == ["queued frame=true engine_queue=true", "landed frame=true first=true main=true"])
        #expect(canvas.shown == [true] && !canvas.loop.inFlight)
        #expect(controller.claimFirstPicture(), "run takes no first picture")
    }

    /// The GPU composite's ring with no native frames in it: the CPU composite, landed from the
    /// queue before `present(from:landed:)` returns; the tee runs on the queue in its next turn,
    /// ahead of the view's next present (main may hear first).
    @Test @MainActor func theRingsCPUCompositeIsTeedThenLands() async throws {
        let controller = Self.controllerWithContent()
        let presenter = SurfacePresenter(grid: TileGrid(width: 128, height: 64), gpuComposite: true)
        let canvas = FakeCanvas(), log = Log()
        let generation = try #require(Self.begin(canvas))
        Self.run(presenter, engine: controller.engine, controller: controller, log: log, canvas: canvas,
                 generation: generation)
        let seen = await Self.logAtNextPresent(canvas, landings: 1, controller: controller, log: log)
        #expect(seen.contains("queued frame=true engine_queue=true"), "teed ahead of the next present")
        #expect(log.all.sorted() == ["landed frame=true first=true main=true", "queued frame=true engine_queue=true"])
        #expect(canvas.shown == [true])
        #expect(controller.queue.sync { presenter.compositeStats.cpuPresents } == 1)
    }

    /// Nothing to present (no canvas yet): nil to the tee, then to main, and the loop is freed.
    @Test(arguments: [false, true]) @MainActor func nothingToPresentLandsNothing(gpuComposite: Bool) async throws {
        let controller = ViewerController(host: "127.0.0.1", port: 9, fingerprint: "", identity: nil)
        controller.queue.setSpecific(key: Self.onEngineQueue, value: 1)
        let presenter = SurfacePresenter(grid: TileGrid(width: 128, height: 64), gpuComposite: gpuComposite)
        let canvas = FakeCanvas(), log = Log()
        let generation = try #require(Self.begin(canvas))
        Self.run(presenter, engine: controller.engine, controller: controller, log: log, canvas: canvas,
                 generation: generation)
        await Self.until { log.all.count == 2 }
        #expect(log.all == ["queued frame=false engine_queue=true", "landed frame=false first=false main=true"])
        #expect(canvas.shown == [false] && !canvas.loop.inFlight)
    }

    // MARK: - A GPU pass

    /// A real GPU composites here, with its kernel loaded (not a VM's paravirtual one).
    static let gpuComposites: Bool = {
        guard let kernel = MetalCompositeKernel.loadNow() else { return false }
        return !kernel.device.name.localizedCaseInsensitiveContains("paravirtual")
    }()

    final class NullTransport: GlassActTransport {
        var maxDatagramSize: Int { 1452 }
        var videoBacklogBytes: Int { 0 }
        func sendControl(_ data: Data) {}
        func sendDatagram(_ data: Data) {}
        func sendVideo(_ data: Data) {}
    }

    /// Hands over `frame` as a native '420v' frame for every HEVC frame it's given.
    final class NativeDecoder: VideoRegionDecoder {
        let frame: CVPixelBuffer
        private var asked = false
        private var native = false

        init(frame: CVPixelBuffer) { self.frame = frame }

        func requestNativeFrames() { asked = true }
        var deliversNativeFrames: Bool { native }
        func endNativeFrames() {
            asked = false
            native = false
        }

        func start(codec: UInt8, config: [UInt8], width: Int, height: Int) -> Bool {
            native = asked && codec == VideoCodec.hevc
            return true
        }

        func decode(_ data: [UInt8], sync: Bool,
                    onPixels: (_ pixels: UnsafeRawBufferPointer, _ bytesPerRow: Int) -> Void) -> Bool { false }

        func decode(_ data: [UInt8], sync: Bool,
                    onPixels: (_ pixels: UnsafeRawBufferPointer, _ bytesPerRow: Int) -> Void,
                    onNativeFrame: (_ frame: CVPixelBuffer) -> Void) -> Bool {
            guard native else { return false }
            onNativeFrame(frame)
            return true
        }

        func stop() {}
    }

    /// A mid-grey '420v' frame.
    static func yuvFrame(width: Int, height: Int) -> CVPixelBuffer {
        var made: CVPixelBuffer?
        let attrs: [CFString: Any] = [kCVPixelBufferIOSurfacePropertiesKey: [:] as CFDictionary,
                                      kCVPixelBufferMetalCompatibilityKey: true]
        precondition(CVPixelBufferCreate(nil, width, height, kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange,
                                         attrs as CFDictionary, &made) == kCVReturnSuccess)
        let buffer = made!
        CVPixelBufferLockBaseAddress(buffer, [])
        for plane in 0..<2 {
            let base = CVPixelBufferGetBaseAddressOfPlane(buffer, plane)!
            let bytes = CVPixelBufferGetBytesPerRowOfPlane(buffer, plane) * CVPixelBufferGetHeightOfPlane(buffer, plane)
            base.initializeMemory(as: UInt8.self, repeating: 128, count: bytes)
        }
        CVPixelBufferUnlockBaseAddress(buffer, [])
        CVBufferSetAttachment(buffer, kCVImageBufferYCbCrMatrixKey, kCVImageBufferYCbCrMatrix_ITU_R_709_2,
                              .shouldPropagate)
        return buffer
    }

    /// An engine made with the GPU composite, showing one native frame over its whole 256×192
    /// canvas.
    static func nativeEngine() -> ViewerEngine {
        let (width, height) = (256, 192)
        let frame = yuvFrame(width: width, height: height)
        let engine = ViewerEngine(transport: NullTransport(), videoDecoderFactory: { NativeDecoder(frame: frame) },
                                  gpuComposite: true)
        let hello = ControlMessage.hello(ver: WireVersion.current, width: UInt16(width), height: UInt16(height),
                                         tileSize: 64, pixfmt: PixelFormat.bgra8sRGB, caps: 0)
        engine.handleControl(Data(hello.encoded()), nowUS: 0)
        engine.handleVideo(Data(VideoMessage.start(region: 0, generation: 1, x: 0, y: 0, width: UInt16(width),
                                                   height: UInt16(height), codec: VideoCodec.hevc,
                                                   config: []).encoded()), nowUS: 0)
        engine.handleVideo(Data(VideoMessage.frame(region: 0, generation: 1, seq: 10, sync: true, captureUS: 0,
                                                   data: [1]).encoded()), nowUS: 0)
        return engine
    }

    /// The view replaces its presenter while a pass runs (an in-session resize): nothing lands
    /// until the pass does, and then it lands — to the tee on the queue, ahead of the next present,
    /// and on main — freeing the next present, though not shown; the presenter the pass held goes
    /// after. The next presenter's frame shows.
    @Test(.enabled(if: PresentLoopTests.gpuComposites, "needs a Metal GPU that shares memory (not a VM's)"))
    @MainActor func aReplacedPresentersPassLandsOnceItRuns() async throws {
        let controller = Self.controllerWithContent()
        let engine = Self.nativeEngine()
        #expect(engine.gpuCompositeState == .active, "setup: native frames")
        let kernel = try #require(MetalCompositeKernel.loadNow())
        let gate = try #require(kernel.device.makeSharedEvent())
        let grid = TileGrid(width: 256, height: 192)
        var presenter: SurfacePresenter? = SurfacePresenter(grid: grid, gpuComposite: true)
        weak let held = presenter
        presenter!.passGate = (gate, 1)
        let canvas = FakeCanvas(), log = Log()
        let old = try #require(Self.begin(canvas))
        Self.run(presenter!, engine: engine, controller: controller, log: log, canvas: canvas, generation: old)
        // The view replaces its presenter while the pass waits on the gate.
        presenter = nil
        canvas.loop.supersede()
        try await Task.sleep(for: .milliseconds(200))
        #expect(log.all.isEmpty, "nothing lands before the pass runs")
        #expect(Self.begin(canvas) == nil, "the pass in flight holds the next present back")
        #expect(held != nil, "the pass holds its presenter")
        gate.signaledValue = 1
        let seen = await Self.logAtNextPresent(canvas, landings: 1, controller: controller, log: log)
        #expect(seen.contains("queued frame=true engine_queue=true"), "teed ahead of the next present")
        #expect(log.all.sorted() == ["landed frame=true first=true main=true", "queued frame=true engine_queue=true"])
        #expect(canvas.shown == [false], "a replaced presenter's frame isn't shown")
        #expect(!canvas.loop.inFlight, "its landing frees the next present")
        await Self.until { held == nil }
        #expect(held == nil, "the presenter goes once its pass has landed")
        // The new presenter's present shows.
        let replacement = SurfacePresenter(grid: grid, gpuComposite: true)
        let next = try #require(Self.begin(canvas))
        Self.run(replacement, engine: engine, controller: controller, log: log, canvas: canvas, generation: next)
        let seenNext = await Self.logAtNextPresent(canvas, landings: 2, controller: controller, log: log)
        #expect(seenNext.count == 4, "teed ahead of the next present")
        #expect(log.all.suffix(2).sorted() == ["landed frame=true first=true main=true",
                                               "queued frame=true engine_queue=true"])
        #expect(canvas.shown == [false, true])
        #expect(controller.queue.sync { replacement.compositeStats.gpuPresents } == 1, "a GPU pass")
        #expect(controller.claimFirstPicture(), "run took no first picture")
    }

    /// Wave 11.5 review (Sol): a pass's completion lets go of its landing closures. darko's iOS
    /// canvas tees each landing into a box that owns the presenter (`PiPQueueBox`): kept past the
    /// pass, the closure held the box and the box the presenter, so the ring and its textures
    /// outlived the session.
    @Test(.enabled(if: PresentLoopTests.gpuComposites, "needs a Metal GPU that shares memory (not a VM's)"))
    @MainActor func aLandedPassLetsGoOfWhatItsClosuresHold() async throws {
        final class Box: @unchecked Sendable {
            var presenter: SurfacePresenter?
            var teed = 0
        }
        let controller = Self.controllerWithContent()
        let engine = Self.nativeEngine()
        let canvas = FakeCanvas(), log = Log()
        weak var heldPresenter: SurfacePresenter?
        weak var heldBox: Box?
        do {
            let box = Box()
            let presenter = SurfacePresenter(grid: TileGrid(width: 256, height: 192), gpuComposite: true)
            box.presenter = presenter
            (heldPresenter, heldBox) = (presenter, box)
            let generation = try #require(Self.begin(canvas))
            controller.queue.async {
                PresentLoop.run(presenter, engine: engine, controller: controller, queued: { _ in box.teed += 1 },
                                landed: { frame, _ in
                                    log.add("landed frame=\(frame != nil)")
                                    canvas.landed(frame, generation: generation)
                                })
            }
            await Self.until { log.all.count == 1 }
            #expect(log.all == ["landed frame=true"])
            #expect(controller.queue.sync { (presenter.compositeStats.gpuPresents, box.teed) } == (1, 1), "a GPU pass, teed")
        }
        await Self.until { heldPresenter == nil && heldBox == nil }
        #expect(heldPresenter == nil, "the presenter goes with the view's last reference")
        #expect(heldBox == nil, "and the box its tee captured")
    }

    /// A pass that fails: nothing to the tee or the layer (nil to both; the tee ahead of the next
    /// present), and the view's next present may start.
    @Test(.enabled(if: PresentLoopTests.gpuComposites, "needs a Metal GPU that shares memory (not a VM's)"))
    @MainActor func aFailedPassLandsNothing() async throws {
        let controller = Self.controllerWithContent()
        let engine = Self.nativeEngine()
        let presenter = SurfacePresenter(grid: TileGrid(width: 256, height: 192), gpuComposite: true)
        presenter.gpuFaults = [.gpu]
        let canvas = FakeCanvas(), log = Log()
        let generation = try #require(Self.begin(canvas))
        Self.run(presenter, engine: engine, controller: controller, log: log, canvas: canvas, generation: generation)
        let seen = await Self.logAtNextPresent(canvas, landings: 1, controller: controller, log: log)
        #expect(seen.contains("queued frame=false engine_queue=true"), "teed ahead of the next present")
        #expect(log.all.sorted() == ["landed frame=false first=true main=true", "queued frame=false engine_queue=true"])
        #expect(canvas.shown == [false] && !canvas.loop.inFlight)
    }

    // MARK: - A reduced HEVC stream (the iPhone Viewer's cellular path)

    /// Wave 12B (Fable: the iPhone Viewer advertises the reduced-HEVC bit): VideoToolbox's HEVC at 50
    /// and 67 % of its region, through the real decoder and `PresentLoop` on both iOS present paths —
    /// the two-surface blit (iOS's default) and the GPU composite's ring (native frames, its scaled
    /// kernel) — lands at the region's size, close to the source, with no decode failure or fallback.
    @Test(.enabled(if: PresentLoopTests.gpuComposites && VTIsHardwareDecodeSupported(kCMVideoCodecType_HEVC),
                   "needs hardware HEVC and a Metal GPU that shares memory"),
          arguments: [50, 67], [false, true])
    @MainActor func aReducedStreamPresentsAtTheRegionsSize(percent: Int, gpuComposite: Bool) async throws {
        let (width, height) = (320, 192)
        let source = (0..<width * height).flatMap { i -> [UInt8] in
            let (x, y) = (i % width, i / width)
            return [UInt8(x * 255 / width), UInt8(y * 255 / height), UInt8((x + y) / 3), 255]
        }
        let encoder = VTHEVCRegionEncoder(callbackQueue: DispatchQueue(label: "test.reduced.present"))
        encoder.setMotionScale(percent)
        let stream = Mutex<[([UInt8], Bool, [UInt8]?)]>([])
        #expect(encoder.start(width: width, height: height) { data, sync, config in
            stream.withLock { $0.append((data, sync, config)) }
        })
        #expect(encoder.codedWidth < width && encoder.codedHeight < height, "setup: a reduced stream")
        for i in 0..<3 { source.withUnsafeBytes { encoder.encode(bgra: $0, forceSync: i == 0, timeUS: UInt64(i) * 33_333) } }
        for _ in 0..<1_500 where stream.withLock({ $0.count }) < 3 { try await Task.sleep(for: .milliseconds(10)) }
        encoder.stop()
        let frames = stream.withLock { $0 }
        try #require(frames.count == 3)
        let engine = ViewerEngine(transport: NullTransport(), videoDecoderFactory: { VTRegionDecoder(nativeYUV: gpuComposite) },
                                  extraVideoCaps: WireCaps.videoReducedHEVC, gpuComposite: gpuComposite)
        let hello = ControlMessage.hello(ver: WireVersion.current, width: UInt16(width), height: UInt16(height),
                                         tileSize: 64, pixfmt: PixelFormat.bgra8sRGB, caps: 0)
        engine.handleControl(Data(hello.encoded()), nowUS: 0)
        engine.handleVideo(Data(VideoMessage.start(region: 0, generation: 1, x: 0, y: 0, width: UInt16(width),
                                                   height: UInt16(height), codec: VideoCodec.hevc,
                                                   config: try #require(frames.first?.2)).encoded()), nowUS: 0)
        for (i, (data, sync, _)) in frames.enumerated() {
            engine.handleVideo(Data(VideoMessage.frame(region: 0, generation: 1, seq: UInt32(10 + i), sync: sync,
                                                       captureUS: 0, data: data).encoded()), nowUS: 0)
        }
        #expect(engine.stats.videoDecodeFailures == 0 && engine.stats.videoFramesApplied == 3)
        #expect(engine.gpuCompositeState == (gpuComposite ? .active : .off))

        let controller = Self.controllerWithContent()
        let grid = TileGrid(width: width, height: height)
        let presenter = SurfacePresenter(grid: grid, gpuComposite: gpuComposite)
        let canvas = FakeCanvas(), landed = Mutex<SurfacePresenter.Frame?>(nil)
        let generation = try #require(Self.begin(canvas))
        controller.queue.async {
            PresentLoop.run(presenter, engine: engine, controller: controller) { frame, _ in
                landed.withLock { $0 = frame }
                canvas.landed(frame, generation: generation)
            }
        }
        await Self.until { canvas.shown.count == 1 }
        #expect(canvas.shown == [true])
        let stats = controller.queue.sync { presenter.compositeStats }
        #expect(stats.fallbacks == 0 && stats.gpuPresents == (gpuComposite ? 1 : 0)
                    && stats.scaledTiles == (gpuComposite ? grid.count : 0), "the scaled kernel on the ring: \(stats)")
        let surface = try #require(landed.withLock { $0 }).surface
        surface.lock(options: .readOnly, seed: nil)
        defer { surface.unlock(options: .readOnly, seed: nil) }
        var se = 0.0, n = 0.0
        for y in stride(from: 8, to: height - 8, by: 2) {
            let row = surface.baseAddress.advanced(by: y * surface.bytesPerRow).assumingMemoryBound(to: UInt8.self)
            for x in stride(from: 8, to: width - 8, by: 2) {
                for c in 0..<3 { se += pow(Double(row[x * 4 + c]) - Double(source[(y * width + x) * 4 + c]), 2) }
                n += 3
            }
        }
        let psnr = 10 * log10(255 * 255 / max(se / n, 1e-9))
        #expect(psnr > 26, "\(percent) % \(gpuComposite ? "GPU ring" : "blit"): \(psnr) dB (blank or garbage reads ~10)")
    }
}
