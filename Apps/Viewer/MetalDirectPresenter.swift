import Foundation
import IOSurface
import Metal
import QuartzCore

/// How a full-screen picture reaches the display (`GLASSACT_METAL_DIRECT`).
enum MetalDirectMode: Int {
    /// `CanvasView`'s content layer flips between the presenter's surfaces, as in a window.
    case off = 0
    /// A `CAMetalLayer`, its presents started by the view's display link (the default).
    /// (`CAMetalDisplayLink` was A/B-tested in DEC-10 and rejected: +16.6 ms flip-to-glass at 60 Hz.)
    case displayLink = 1

    static let current = ProcessInfo.processInfo.environment["GLASSACT_METAL_DIRECT"]
        .flatMap(Int.init).flatMap(MetalDirectMode.init) ?? .displayLink
}

/// The device's side, made once a process: thread-safe.
final class MetalDirectKernel: Sendable {
    /// Where the picture goes in the drawable: pixels, from its top-left corner.
    struct Placement: Equatable {
        var origin: SIMD2<Float>
        var size: SIMD2<Float>
        /// 1:1 or a whole-number zoom: each picture pixel is an exact block of screen pixels.
        var exact: Bool
    }

    /// As `Params` in `source`.
    private struct Params {
        var origin: SIMD2<Float>
        var inverseSize: SIMD2<Float>
    }

    /// One triangle over the whole drawable: the picture where it goes, black beside it.
    private static let source = """
        #include <metal_stdlib>
        using namespace metal;
        struct Params { float2 origin; float2 inverseSize; };
        vertex float4 direct_vertex(uint id [[vertex_id]]) {
            return float4(id == 1 ? 3.0 : -1.0, id == 2 ? 3.0 : -1.0, 0.0, 1.0);
        }
        fragment float4 direct_fragment(float4 at [[position]],
                                        texture2d<float> picture [[texture(0)]],
                                        sampler s [[sampler(0)]],
                                        constant Params &p [[buffer(0)]]) {
            float2 uv = (at.xy - p.origin) * p.inverseSize;
            if (any(uv < 0.0) || any(uv >= 1.0)) return float4(0.0, 0.0, 0.0, 1.0);
            return float4(picture.sample(s, uv).rgb, 1.0);
        }
        """

    let device: any MTLDevice
    let queue: any MTLCommandQueue
    private let pipeline: any MTLRenderPipelineState
    private let nearest: any MTLSamplerState
    private let linear: any MTLSamplerState

    private static let shared = MetalDirectKernel()

    /// Compiles the shader off main (the first time after an install it can take a second or more).
    /// `done` isn't called where it can't run: the content layer stays.
    static func load(_ done: @escaping @Sendable @MainActor (MetalDirectKernel) -> Void) {
        DispatchQueue.global(qos: .userInitiated).async {
            guard let kernel = shared else { return }
            DispatchQueue.main.async { MainActor.assumeIsolated { done(kernel) } }
        }
    }

    /// Nil: no device, or one that can't sample a surface where the CPU wrote it.
    init?() {
        guard let device = MTLCreateSystemDefaultDevice(), device.hasUnifiedMemory,
              let queue = device.makeCommandQueue(),
              let library = try? device.makeLibrary(source: Self.source, options: nil) else { return nil }
        let descriptor = MTLRenderPipelineDescriptor()
        descriptor.vertexFunction = library.makeFunction(name: "direct_vertex")
        descriptor.fragmentFunction = library.makeFunction(name: "direct_fragment")
        descriptor.colorAttachments[0].pixelFormat = .bgra8Unorm
        func sampler(_ filter: MTLSamplerMinMagFilter) -> (any MTLSamplerState)? {
            let descriptor = MTLSamplerDescriptor() // (clamps to the edge)
            descriptor.minFilter = filter
            descriptor.magFilter = filter
            return device.makeSamplerState(descriptor: descriptor)
        }
        guard let pipeline = try? device.makeRenderPipelineState(descriptor: descriptor),
              let nearest = sampler(.nearest), let linear = sampler(.linear) else { return nil }
        queue.label = "glassact.metal-direct"
        self.device = device
        self.queue = queue
        self.pipeline = pipeline
        self.nearest = nearest
        self.linear = linear
    }

    func encode(_ picture: any MTLTexture, at placement: Placement, into target: any MTLTexture,
                commands: any MTLCommandBuffer) -> Bool {
        let pass = MTLRenderPassDescriptor()
        pass.colorAttachments[0].texture = target
        pass.colorAttachments[0].loadAction = .dontCare // (the triangle writes every pixel)
        pass.colorAttachments[0].storeAction = .store
        guard let encoder = commands.makeRenderCommandEncoder(descriptor: pass) else { return false }
        var params = Params(origin: placement.origin, inverseSize: 1 / placement.size)
        encoder.setRenderPipelineState(pipeline)
        encoder.setFragmentTexture(picture, index: 0)
        encoder.setFragmentSamplerState(placement.exact ? nearest : linear, index: 0)
        encoder.setFragmentBytes(&params, length: MemoryLayout<Params>.stride, index: 0)
        encoder.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: 3)
        encoder.endEncoding()
        return true
    }

    /// `presented` gets the host time `drawable` reached the display, or 0 if it never did.
    func present(_ picture: any MTLTexture, at placement: Placement, on drawable: any CAMetalDrawable,
                 completed: @escaping @Sendable (any MTLCommandBuffer) -> Void,
                 presented: @escaping @Sendable (CFTimeInterval) -> Void) -> Bool {
        guard let commands = queue.makeCommandBuffer(),
              encode(picture, at: placement, into: drawable.texture, commands: commands) else { return false }
        drawable.addPresentedHandler { presented($0.presentedTime) }
        commands.addCompletedHandler(completed)
        commands.present(drawable)
        commands.commit()
        return true
    }
}

/// §5 present path, full screen: the picture in one opaque `CAMetalLayer` the size of the screen,
/// with nothing over it, which macOS can scan out as it is instead of compositing it.
///
/// `SurfacePresenter` still composes every frame into its own surfaces, lossless tiles and all: a
/// layer's drawables don't keep their last contents, so dirty tiles alone can't be drawn into one.
/// The finished surface is sampled where it lies (no CPU copy) into the next drawable.
///
/// Main thread, except the wait for a drawable: `nextDrawable()` blocks while all are in use, so it
/// has a queue of its own. `CanvasView` decides when this shows and what it falls back to.
@MainActor
final class MetalDirectPresenter {
    let mode: MetalDirectMode
    private let kernel: MetalDirectKernel
    private let drawables = DispatchQueue(label: "glassact.metal-direct", qos: .userInteractive,
                                          autoreleaseFrequency: .workItem)
    /// Made at each `start`: letting go of it frees its drawables, a screenful each.
    private var layer: CAMetalLayer?
    private var textures: [(id: IOSurfaceID, texture: any MTLTexture)] = []
    /// Bumped at each start and stop: what an earlier layer still reports is dropped.
    private var generation = 0
    private var lastPresent = 0

    /// The source is still reserved while a drawable waits or the GPU reads it.
    private(set) var sourceInUse = false
    private lazy var sourceCompleted: @Sendable (any MTLCommandBuffer) -> Void = { [weak self] _ in
        DispatchQueue.main.async {
            MainActor.assumeIsolated { self?.sourceInUse = false }
        }
    }
    /// A present reached the display, this long after it was asked for (nil: it never did), and
    /// whether it's still the last one.
    var onPresented: ((_ flipToGlassUS: UInt64?, _ isLast: Bool) -> Void)?
    /// No drawable came, or the surface can't be sampled.
    var onUnavailable: (() -> Void)?

    init(kernel: MetalDirectKernel, mode: MetalDirectMode) {
        self.kernel = kernel
        self.mode = mode
    }

    /// A new layer to show, filling `bounds`; it's empty until its first present.
    func start(bounds: CGRect, scale: CGFloat) -> CAMetalLayer {
        stop()
        let layer = CAMetalLayer()
        layer.device = kernel.device
        layer.pixelFormat = .bgra8Unorm
        layer.colorspace = CGColorSpace(name: CGColorSpace.sRGB) // (as `SurfacePresenter.tagSRGB`)
        layer.isOpaque = true
        layer.framebufferOnly = true
        layer.presentsWithTransaction = false
        layer.displaySyncEnabled = true
        layer.maximumDrawableCount = 3 // (with 2, every present at 120 Hz waits a refresh for one)
        self.layer = layer
        _ = layout(bounds: bounds, scale: scale)
        return layer
    }

    func stop() {
        generation += 1
        layer?.removeFromSuperlayer()
        layer = nil
        textures.removeAll()
    }

    /// True: the size changed, and the picture has to be presented again at it.
    func layout(bounds: CGRect, scale: CGFloat) -> Bool {
        guard let layer else { return false }
        let size = CGSize(width: (bounds.width * scale).rounded(), height: (bounds.height * scale).rounded())
        guard layer.frame != bounds || layer.contentsScale != scale || layer.drawableSize != size else { return false }
        layer.frame = bounds
        layer.contentsScale = scale
        layer.drawableSize = size
        return true
    }

    /// Shows `surface`, asked for at `since` (media time). False: not now, there's no drawable for
    /// it yet; ask again at the next tick.
    func present(_ surface: IOSurface, at placement: MetalDirectKernel.Placement, since: CFTimeInterval) -> Bool {
        guard let layer, !sourceInUse else { return false }
        guard let texture = texture(for: surface) else {
            onUnavailable?()
            return false
        }
        lastPresent += 1
        let number = lastPresent, generation = generation
        let presented: @Sendable (CFTimeInterval) -> Void = { [weak self] time in
            DispatchQueue.main.async {
                MainActor.assumeIsolated { self?.presented(number, generation: generation, at: time, since: since) }
            }
        }
        sourceInUse = true
        // (`nextDrawable()` is made for any thread, and nothing writes through the texture)
        nonisolated(unsafe) let source = layer, picture = texture
        drawables.async { [kernel, sourceCompleted, weak self] in
            let sent = source.nextDrawable().map {
                kernel.present(picture, at: placement, on: $0, completed: sourceCompleted, presented: presented)
            } ?? false
            if !sent {
                DispatchQueue.main.async {
                    MainActor.assumeIsolated { self?.sourceFailed(generation: generation) }
                }
            }
        }
        return true
    }

    private func sourceFailed(generation: Int) {
        sourceInUse = false
        if generation == self.generation { onUnavailable?() }
    }

    private func presented(_ number: Int, generation: Int, at time: CFTimeInterval, since: CFTimeInterval) {
        guard generation == self.generation else { return }
        onPresented?(time > 0 ? UInt64(max(0, time - since) * 1_000_000) : nil, number == lastPresent)
    }

    /// `surface` as a texture over its own memory, made once a surface.
    private func texture(for surface: IOSurface) -> (any MTLTexture)? {
        let id = IOSurfaceGetID(surface)
        if let made = textures.first(where: { $0.id == id }) { return made.texture }
        let width = IOSurfaceGetWidth(surface), height = IOSurfaceGetHeight(surface)
        // (another size, or more than two rings' worth: the rest are a replaced presenter's)
        if let last = textures.last?.texture, last.width != width || last.height != height || textures.count >= 6 {
            textures.removeAll()
        }
        let descriptor = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .bgra8Unorm, width: width,
                                                                  height: height, mipmapped: false)
        descriptor.usage = .shaderRead
        descriptor.storageMode = .shared
        guard let texture = kernel.device.makeTexture(descriptor: descriptor, iosurface: surface, plane: 0) else { return nil }
        textures.append((id, texture))
        return texture
    }
}
