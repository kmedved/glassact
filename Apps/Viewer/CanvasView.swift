import AppKit
import IOSurface
import GlassActCore
import GlassActSession
import GlassActTransport

/// §5 present path: display link via `NSView.displayLink(target:selector:)`.
/// Each tick, and a change to a still picture (`PresentIdle`), starts (at
/// most) one present (`PresentLoop`) on the engine's queue — the canvas's
/// own queue — via `SurfacePresenter` (three IOSurfaces, buffer-age dirty
/// union), and the main thread only flips the content layer's contents when
/// it lands. Main never copies pixels or waits on apply work. In full screen
/// the finished surface goes to a `CAMetalLayer` instead (`MetalDirectPresenter`).
///
/// Two presentation modes share one content layer (so the cursor sublayer and
/// input mapping are mode-agnostic):
///   • fit  — the whole canvas scaled into the window (Scale / Client
///            Resolution, where canvas ≈ window).
///   • pan  — the canvas at 1:1 with an edge-driven pan viewport (Native,
///            where the canvas is larger than the window). Apple-style: the
///            viewport scrolls as the pointer nears an edge.
enum CanvasNoticePlacement: Equatable {
    /// Centered over a frozen picture (`HostNotice.sessionOffScreen`).
    case center
    /// Non-blocking banner near the top, clear of macOS's Lock Screen password field.
    case topBanner
}

struct CanvasNotice: Equatable {
    var text: String
    var placement: CanvasNoticePlacement
}

/// Visual-effect HUD that never intercepts pointer events, so clicks and hover
/// pass straight through to the remote Mac's canvas beneath it.
private final class NoticeOverlayView: NSVisualEffectView {
    override func hitTest(_ point: NSPoint) -> NSView? { nil }
}

final class CanvasView: NSView {
    private let controller: ViewerController
    private var grid: TileGrid
    /// Opened as a pan viewport (Native on a smaller screen). It pans only
    /// while the picture is bigger than the view (`panning`): a picture
    /// that shrank (auto-scale) fits instead of sitting in a corner.
    private let panMode: Bool
    /// Blit state, engine-queue confined; replaced (never mutated) on main.
    private var presenter: SurfacePresenter
    private var presents = PresentLoop()
    private var link: CADisplayLink?
    private var idle = PresentIdle() {
        didSet {
            guard idle.resting != oldValue.resting else { return }
            link?.preferredFrameRateRange = idle.resting ? PresentIdle.restingRate : .default
        }
    }

    // The canvas lives in its own layer so fit-scaling and panning are just its
    // frame; the cursor is a sublayer of it, positioned in canvas-point space,
    // so it scales and pans for free.
    private let contentLayer = CALayer()
    private let cursorLayer = CALayer()

    // Full screen straight to the display (`MetalDirectPresenter`).
    private enum Direct {
        case off
        /// The Metal layer is over the content layer, which keeps getting every frame until one
        /// of the Metal layer's is on the display.
        case starting
        /// The Metal layer is all there is: the content layer is hidden.
        case on
    }
    private var direct = Direct.off
    /// Nil: switched off, not loaded yet, or this Mac can't.
    private var metal: MetalDirectPresenter?
    /// It gave up in this full screen.
    private var directFailed = false
    /// In full screen, with no transition running.
    private var fullScreenSettled = false
    private var liveResizing = false
    /// The last landed frame's surface: what the Metal layer starts with, and the content layer
    /// goes back to.
    private var lastFrameSurface: IOSurface?
    /// `lastFrameSurface` isn't on its way to the Metal layer as it should look now; since when it
    /// was asked for, if it had to wait.
    private var directNeedsPresent = false
    private var directSince: CFTimeInterval?
    private var directPlacement: MetalDirectKernel.Placement?

    // Pan state (canvas pixels): top-left of the visible viewport.
    private var panX: CGFloat = 0
    private var panY: CGFloat = 0
    private var lastMouseView: CGPoint? // nil when the pointer is outside
    private var lastAutoPanAt: CFTimeInterval? // the previous tick's, while panning
    private static let edgeZone: CGFloat = 40      // points
    private static let maxPanSpeed: CGFloat = 1500 // canvas px a second

    // One pointer at a time (`CursorOwnership`). The person's own is this Mac's
    // hardware cursor, in the Host's shape: it is where the mouse is, with no
    // present and no round trip to wait for. `cursorLayer` draws the Host's,
    // where the Host has it, when someone there or an agent moved it.
    private let cursorMetadata: Bool
    private var ownership = CursorOwnership()
    /// This session only watches: the Host's pointer is drawn, and this Mac's stays an arrow.
    var viewOnly = false {
        didSet {
            guard viewOnly != oldValue else { return }
            applyNativeCursor(force: true)
            updateCursorLayer()
        }
    }
    /// The pointer is over the picture (not the black beside it) and the window is key.
    private var pointerInside = false
    private var pictureArea: NSTrackingArea?
    /// `controller.cursorImage` as a cursor of this Mac's, made once per shape.
    private var hostCursor: (image: CGImage, hotspot: CGPoint, scale: CGFloat, cursor: NSCursor)?
    /// The cursor last set (nil: AppKit's own).
    private var shownCursor: NSCursor?
    private var cursorCheckedAt: CFTimeInterval = 0
    private static let cursorCheckInterval: CFTimeInterval = 0.1

    private var moveCap = MoveCap(environment: ProcessInfo.processInfo.environment["GLASSACT_MOVE_CAP_MS"])
    /// One shot: the held move goes as `moveCap`'s interval ends.
    private lazy var moveFlush: any DispatchSourceTimer = {
        let timer = DispatchSource.makeTimerSource(flags: .strict, queue: .main)
        timer.setEventHandler { [weak self] in self?.flushHeldMove() }
        timer.activate()
        return timer
    }()

    /// `NSEvent.isMouseCoalescingEnabled` as it was before this window became key (it is the whole app's).
    private var savedCoalescing: Bool?
    private static let uncoalescesMouse = ProcessInfo.processInfo.environment["GLASSACT_UNCOALESCE_MOUSE"] != "0"

    private static let blankCursor: NSCursor = {
        let img = NSImage(size: NSSize(width: 1, height: 1))
        return NSCursor(image: img, hotSpot: .zero)
    }()

    private var backingScale: CGFloat { window?.backingScaleFactor ?? 2 }
    /// The content layer's scale to the view (fit mode; 1 when panning): the pointer is sized
    /// against it, so it keeps its own size on screen.
    private var contentZoom: CGFloat = 1

    /// `cursorMetadata` false (`--burned-cursor`): the Host's pointer is in the pixels.
    init(controller: ViewerController, grid: TileGrid, panMode: Bool, cursorMetadata: Bool = true) {
        self.controller = controller
        self.grid = grid
        self.panMode = panMode
        self.cursorMetadata = cursorMetadata
        presenter = SurfacePresenter(grid: grid, reusing: controller.takePreparedSurfaces(for: grid))
        super.init(frame: .zero)
        wantsLayer = true
        layer?.masksToBounds = true // clip the panned content to the window
        layer?.backgroundColor = NSColor.black.cgColor
        contentLayer.magnificationFilter = .nearest // per layout: whole-number zoom only
        contentLayer.minificationFilter = .linear   // smooth downsample in fit
        contentLayer.contentsGravity = .resize
        contentLayer.actions = ["contents": NSNull(), "frame": NSNull(),
                                "position": NSNull(), "bounds": NSNull()]
        layer?.addSublayer(contentLayer)
        cursorLayer.isHidden = true
        cursorLayer.magnificationFilter = .nearest
        cursorLayer.actions = ["position": NSNull(), "bounds": NSNull(),
                               "hidden": NSNull(), "contents": NSNull()]
        contentLayer.addSublayer(cursorLayer)
        noteHostCursor() // (what came before the window opened)
        controller.onCursorUpdate = { [weak self] in self?.hostCursorChanged() }
        controller.onViewOnlyChanged = { [weak self] in self?.viewOnly = $0 }
        viewOnly = controller.viewOnly
        if MetalDirectMode.current != .off {
            MetalDirectKernel.load { [weak self] kernel in self?.metalLoaded(kernel) }
        }
    }

    deinit {
        if let savedCoalescing { NSEvent.isMouseCoalescingEnabled = savedCoalescing }
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("not used") }

    /// A message over the picture (the host's HOST_NOTICE); nil hides it.
    private var noticeView: NoticeOverlayView?
    private var noticeLabel: NSTextField?
    private var noticePlacement: CanvasNoticePlacement?
    func showNotice(_ notice: CanvasNotice?) {
        defer { updateDirect() }
        guard let notice else {
            noticeView?.removeFromSuperview()
            noticeView = nil
            noticeLabel = nil
            noticePlacement = nil
            return
        }
        if noticeView == nil || noticePlacement != notice.placement {
            noticeView?.removeFromSuperview()
            let box = NoticeOverlayView()
            box.material = .hudWindow
            box.blendingMode = .withinWindow
            box.state = .active
            box.wantsLayer = true
            box.layer?.cornerRadius = notice.placement == .topBanner ? 10 : 12
            box.translatesAutoresizingMaskIntoConstraints = false
            let label = NSTextField(wrappingLabelWithString: "")
            label.alignment = notice.placement == .topBanner ? .natural : .center
            label.font = .systemFont(ofSize: notice.placement == .topBanner ? 13 : 14, weight: .medium)
            label.preferredMaxLayoutWidth = notice.placement == .topBanner ? 460 : 380
            label.translatesAutoresizingMaskIntoConstraints = false
            let hPad: CGFloat = notice.placement == .topBanner ? 14 : 20
            let vPad: CGFloat = notice.placement == .topBanner ? 9 : 14
            let content: NSView
            if notice.placement == .topBanner,
               let iconImage = NSImage(systemSymbolName: "lock.fill", accessibilityDescription: nil) {
                let icon = NSImageView(image: iconImage)
                icon.contentTintColor = .secondaryLabelColor
                icon.symbolConfiguration = .init(pointSize: 13, weight: .medium)
                let stack = NSStackView(views: [icon, label])
                stack.orientation = .horizontal
                stack.alignment = .centerY
                stack.spacing = 8
                stack.translatesAutoresizingMaskIntoConstraints = false
                content = stack
            } else {
                content = label
            }
            box.addSubview(content)
            addSubview(box)
            var constraints: [NSLayoutConstraint] = [
                content.leadingAnchor.constraint(equalTo: box.leadingAnchor, constant: hPad),
                content.trailingAnchor.constraint(equalTo: box.trailingAnchor, constant: -hPad),
                content.topAnchor.constraint(equalTo: box.topAnchor, constant: vPad),
                content.bottomAnchor.constraint(equalTo: box.bottomAnchor, constant: -vPad),
                box.centerXAnchor.constraint(equalTo: centerXAnchor),
                box.widthAnchor.constraint(lessThanOrEqualTo: widthAnchor, constant: -32),
            ]
            switch notice.placement {
            case .center:
                constraints.append(box.centerYAnchor.constraint(equalTo: centerYAnchor))
            case .topBanner:
                constraints.append(box.topAnchor.constraint(equalTo: topAnchor, constant: 14))
            }
            NSLayoutConstraint.activate(constraints)
            noticeView = box
            noticeLabel = label
            noticePlacement = notice.placement
        }
        noticeLabel?.stringValue = notice.text
    }

    /// A short status over the top of the picture, e.g. a fork's input pause
    /// ("Connection paused"); nil hides it. Inside the session window, not a
    /// window of its own: it moves, resizes and goes full screen with the
    /// picture, and never takes a click or the keyboard.
    private var statusView: NoticeOverlayView?
    private var statusLabel: NSTextField?
    func showStatus(_ text: String?) {
        guard let text else {
            guard statusView != nil else { return }
            statusView?.removeFromSuperview()
            statusView = nil
            statusLabel = nil
            syncPointer()
            updateCursorLayer()
            return
        }
        if statusView == nil {
            let pill = NoticeOverlayView()
            pill.material = .hudWindow
            pill.blendingMode = .withinWindow
            pill.state = .active
            pill.wantsLayer = true
            pill.layer?.cornerRadius = 15
            pill.layer?.borderWidth = 1
            pill.layer?.borderColor = NSColor.systemOrange.withAlphaComponent(0.6).cgColor
            pill.translatesAutoresizingMaskIntoConstraints = false
            let label = NSTextField(labelWithString: "")
            label.font = .systemFont(ofSize: NSFont.systemFontSize(for: .regular), weight: .medium)
            label.lineBreakMode = .byTruncatingTail
            var views: [NSView] = [label]
            if let symbol = NSImage(systemSymbolName: "pause.circle.fill", accessibilityDescription: nil) {
                let icon = NSImageView(image: symbol)
                icon.contentTintColor = .systemOrange
                icon.symbolConfiguration = .init(pointSize: 13, weight: .medium)
                views.insert(icon, at: 0)
            }
            let stack = NSStackView(views: views)
            stack.orientation = .horizontal
            stack.alignment = .centerY
            stack.spacing = 6
            stack.translatesAutoresizingMaskIntoConstraints = false
            pill.addSubview(stack)
            addSubview(pill)
            NSLayoutConstraint.activate([
                stack.leadingAnchor.constraint(equalTo: pill.leadingAnchor, constant: 14),
                stack.trailingAnchor.constraint(equalTo: pill.trailingAnchor, constant: -14),
                stack.topAnchor.constraint(equalTo: pill.topAnchor, constant: 7),
                stack.bottomAnchor.constraint(equalTo: pill.bottomAnchor, constant: -7),
                pill.centerXAnchor.constraint(equalTo: centerXAnchor),
                pill.topAnchor.constraint(equalTo: topAnchor, constant: 12),
                pill.widthAnchor.constraint(lessThanOrEqualTo: widthAnchor, constant: -32),
            ])
            statusView = pill
            statusLabel = label
            // Input goes nowhere now: an arrow, until it does again.
            flushHeldMove()
            lastMouseView = nil
            ownership.left()
            applyNativeCursor(force: true)
            updateCursorLayer()
        }
        statusLabel?.stringValue = text
    }

    /// The session is over and this view's window is kept for the next one
    /// (`CanvasWindowReuse`): stop presenting, then leave nothing of this
    /// session on screen — no picture, pointer, notice or status — so the
    /// window never shows a stale frame when it is ordered in again. A blit
    /// still running lands nowhere.
    func clearForReuse() {
        stopPresenting()
        presents.supersede()
        controller.onCursorUpdate = nil
        showNotice(nil)
        showStatus(nil)
        moveCap.discardHeld()
        syntheticKeyZero.reset()
        leavePicture()
        stopWatchingKey()
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        contentLayer.contents = nil
        lastFrameSurface = nil
        cursorLayer.contents = nil
        cursorLayer.isHidden = true
        CATransaction.commit()
    }

    /// In-session resize (§4.10): adopt a new canvas grid IN PLACE — fresh flip
    /// surfaces, reset present state — without recreating the view. Swapping a
    /// window's contentView mid-transaction crashes AppKit's window animation
    /// (over-release in _NSWindowTransformAnimation); reconfiguring keeps the
    /// view, its display link, and the window untouched. Main thread; a
    /// blit still running for the old presenter is dropped when it lands.
    func reconfigure(grid newGrid: TileGrid) {
        moveCap.discardHeld() // (mapped in the grid that's gone)
        ownership.rescale(from: (grid.width, grid.height), to: (newGrid.width, newGrid.height))
        grid = newGrid
        presenter = SurfacePresenter(grid: newGrid, reusing: controller.takePreparedSurfaces(for: newGrid))
        presents.supersede()
        panX = 0
        panY = 0
        layoutContent()
        updateCursorLayer()
    }

    func startPresenting() {
        idle = PresentIdle()
        let link = displayLink(target: self, selector: #selector(displayTick))
        link.add(to: .main, forMode: .common)
        self.link = link
        controller.onPresentPending { [weak self] in self?.pictureChanged() }
        updateDirect()
    }

    func stopPresenting() {
        link?.invalidate()
        link = nil
        updateDirect()
    }

    // MARK: - Geometry

    /// Canvas size in points at the current backing scale (1 px → 1/s points).
    private var canvasPoints: CGSize {
        let s = backingScale
        return CGSize(width: CGFloat(grid.width) / s, height: CGFloat(grid.height) / s)
    }

    /// Reposition the content layer for the current mode + pan offset. In fit
    /// mode the layer is an aspect-fit rect (canvas scaled to the window); in
    /// pan mode it's 1:1 with the viewport offset by the pan.
    private func layoutContent() {
        // No implicit animations: the layer's actions turn off contents,
        // frame, position and bounds, but not the fit transform, and on an
        // in-session resize (auto-scale halving the capture) the new bounds
        // applied at once while the doubled transform animated in, so the
        // picture grew out of the lower-left corner for a quarter second.
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        defer {
            layoutDirect()
            CATransaction.commit()
            trackPicture()
        }
        let cp = canvasPoints
        contentLayer.bounds = CGRect(origin: .zero, size: cp)
        contentLayer.contentsScale = backingScale
        if panning {
            clampPan()
            let s = backingScale
            // Bottom-left view coords: canvas row panY (viewport top) sits at
            // the window top (y = bounds.height).
            contentLayer.anchorPoint = .zero
            contentLayer.position = CGPoint(x: -panX / s,
                                            y: bounds.height - cp.height + panY / s)
        } else {
            let place = fitPlacement()
            contentLayer.anchorPoint = .zero
            contentLayer.bounds = CGRect(x: 0, y: 0, width: cp.width, height: cp.height)
            contentLayer.position = place.origin
            // Scale the layer to the fit rect via its transform so the cursor
            // sublayer (in canvas-point space) scales with it.
            contentLayer.transform = CATransform3DMakeScale(place.fit, place.fit, 1)
            contentZoom = place.fit
            // Nearest at 1:1 and whole-number zoom, where each received pixel
            // becomes an exact block of screen pixels. Smooth at any other
            // upscale (a half-size auto-scaled picture filling the window,
            // a window grown past the picture): at 1.9× nearest doubles some
            // pixels and triples others, and text goes uneven.
            contentLayer.magnificationFilter = Self.isWholeZoom(place.fit) ? .nearest : .linear
            return
        }
        contentLayer.transform = CATransform3DIdentity
        contentZoom = 1
        contentLayer.magnificationFilter = .nearest // the pan viewport is 1:1
    }

    /// The pan viewport is in use: opened as one, and the picture is bigger
    /// than the view.
    private var panning: Bool {
        let cp = canvasPoints
        return panMode && (cp.width > bounds.width || cp.height > bounds.height)
    }

    /// Where a fit picture goes: its scale and bottom-left corner (whole
    /// device pixels). Layout and input both use it, so a click lands on
    /// the pixel drawn under it.
    private func fitPlacement() -> (fit: CGFloat, origin: CGPoint) {
        let cp = canvasPoints
        let fitW = bounds.width / cp.width, fitH = bounds.height / cp.height
        var fit = min(fitW, fitH)
        // Never a black sliver: when covering the window crops no more
        // than a point and a half (window sizes round to whole points),
        // cover instead of fitting.
        let cover = max(fitW, fitH)
        if cp.width * cover - bounds.width <= 1.5 && cp.height * cover - bounds.height <= 1.5 { fit = cover }
        // Within 1% of the window and covering it: show it 1:1 and crop
        // the point or two. Otherwise a 1470×924 virtual display in a
        // 1470×923 full-screen window would draw at 99.9% — every pixel
        // resampled, visibly soft.
        if abs(fit - 1) < 0.01 && cp.width >= bounds.width && cp.height >= bounds.height { fit = 1 }
        // Whole device pixels, or a 1:1 picture lands between pixels.
        let s = backingScale
        let w = cp.width * fit, h = cp.height * fit
        return (fit, CGPoint(x: ((bounds.width - w) / 2 * s).rounded() / s,
                             y: ((bounds.height - h) / 2 * s).rounded() / s))
    }

    /// Where the picture is in the view, without the black beside it (empty: nowhere).
    private var pictureRect: CGRect {
        guard bounds.width > 0, bounds.height > 0 else { return .zero }
        let cp = canvasPoints
        if panning {
            let s = backingScale
            return CGRect(x: -panX / s, y: bounds.height - cp.height + panY / s, width: cp.width, height: cp.height)
                .intersection(bounds)
        }
        let place = fitPlacement()
        return CGRect(x: place.origin.x, y: place.origin.y, width: cp.width * place.fit, height: cp.height * place.fit)
            .intersection(bounds)
    }

    private func clampPan() {
        let s = backingScale
        let visW = min(CGFloat(grid.width), bounds.width * s)
        let visH = min(CGFloat(grid.height), bounds.height * s)
        panX = max(0, min(panX, CGFloat(grid.width) - visW))
        panY = max(0, min(panY, CGFloat(grid.height) - visH))
    }

    override func layout() {
        super.layout()
        layoutContent()
        updateCursorLayer()
        presentDirectIfNeeded()
        reportPresentedScale()
    }

    /// The view's size settled (a drag ended, or a resize that wasn't a
    /// drag: zoom, tiling, full screen). Virtual Display sizes the host's
    /// display from it. Fired from the view itself: window-delegate
    /// notifications can miss live drags.
    var onSizeSettled: ((CGSize) -> Void)?
    private var lastSettledSize = CGSize.zero

    override func setFrameSize(_ newSize: NSSize) {
        super.setFrameSize(newSize)
        if !inLiveResize { noteSizeSettled() }
    }

    override func viewWillStartLiveResize() {
        super.viewWillStartLiveResize()
        liveResizing = true
        updateDirect()
    }

    override func viewDidEndLiveResize() {
        super.viewDidEndLiveResize()
        liveResizing = false
        updateDirect()
        noteSizeSettled()
        syncPointer()
    }

    /// Another display's scale: the same size in points is another in pixels.
    override func viewDidChangeBackingProperties() {
        super.viewDidChangeBackingProperties()
        needsLayout = true
    }

    private func noteSizeSettled() {
        guard bounds.size != lastSettledSize, bounds.width > 0 else { return }
        lastSettledSize = bounds.size
        onSizeSettled?(bounds.size)
    }

    /// Presented scale = displayed pixels ÷ canvas pixels (pan mode is 1:1 =
    /// 100%; fit mode downscales). Drives the host's quality policy — detail
    /// the viewer can't show is free to shed.
    private func reportPresentedScale() {
        guard bounds.width > 0 else { return }
        let pct: Int
        if panning {
            pct = 100
        } else {
            let s = backingScale
            pct = min(100, Int((bounds.width * s / CGFloat(grid.width)) * 100))
        }
        controller.updatePresentedScale(max(1, pct))
    }

    // MARK: - Present

    @objc private func displayTick() {
        // Auto-pan runs every tick (even without a blit) so the viewport keeps
        // scrolling while the pointer rests near an edge; a panning view is
        // never idle.
        if panning {
            advanceAutoPan()
            layoutContent()
            updateCursorLayer()
        } else {
            lastAutoPanAt = nil
        }
        let engine = controller.engine
        if idle.tick(busy: panning || presents.inFlight || presenter.wantsBlit(from: engine)) {
            engine.armPresentPending()
        }
        present()
        presentDirectIfNeeded()
    }

    /// The engine changed a still picture: present it now, not at the next tick.
    private func pictureChanged() {
        if idle.wake(), link != nil { present() }
    }

    private func present() {
        // One blit at a time, started on a display tick or as a still picture
        // changes: the surface it writes was flipped away from at least one
        // tick earlier. Nothing new (asked lock-free): no hop to the engine's
        // queue and back. Metal's source must survive both the drawable wait
        // and the GPU read, even while switching presentation modes.
        if metal?.sourceInUse == true { return }
        let presenter = self.presenter
        let engine = controller.engine
        guard !presents.inFlight, presenter.wantsBlit(from: engine), let generation = presents.begin() else { return }
        let controller = self.controller
        controller.queue.async { [weak self] in
            PresentLoop.run(presenter, engine: engine, controller: controller) { frame, first in
                self?.blitLanded(frame, generation: generation, first: first)
            }
        }
    }

    /// Main thread: flip to a finished surface. `first`: the session's first-picture milestones,
    /// if this frame may be it (logged once, as the first such frame reaches the layer).
    private func blitLanded(_ frame: SurfacePresenter.Frame?, generation: Int, first: SessionMilestones?) {
        guard presents.land(generation: generation), let frame else { return }
        lastFrameSurface = frame.surface
        if direct != .on { contentLayer.contents = frame.surface }
        presentDirect()
        if let first { controller.landFirstPicture(first, presentedUS: MonotonicClock.nowUS) }
        let flippedUS = SurfacePresenter.uptimeUS()
        controller.recordPresent(blitUS: frame.blitUS,
                                 flipDelayUS: flippedUS > frame.completedUptimeUS ? flippedUS - frame.completedUptimeUS : 0,
                                 gpuUS: frame.gpuUS)
        if controller.inputProbeActive { controller.probePresented(surface: frame.surface) } // opt-in diagnostic
        updateCursorLayer()
        if !frame.captureTimestampsUS.isEmpty {
            controller.recordGlassToGlass(captureTimestampsUS: frame.captureTimestampsUS, presentedUS: MonotonicClock.nowUS)
        }
    }

    // MARK: - Full screen, straight to the display

    /// Full screen, with nothing drawn over the picture: a notice, a status or the Host's pointer
    /// is another layer, and a picture under one is composited anyway.
    private var canUseDirect: Bool {
        metal != nil && !directFailed && link != nil && fullScreenSettled && !liveResizing
            && window?.styleMask.contains(.fullScreen) == true
            && noticeView == nil && statusView == nil && cursorLayer.isHidden
    }

    private func metalLoaded(_ kernel: MetalDirectKernel) {
        let metal = MetalDirectPresenter(kernel: kernel, mode: .current)
        metal.onPresented = { [weak self] flipToGlassUS, isLast in
            self?.directPresented(flipToGlassUS: flipToGlassUS, isLast: isLast)
        }
        metal.onUnavailable = { [weak self] in
            guard let self else { return }
            SessionLog.shared.write("metal_direct", "fallback=1 mode=\(MetalDirectMode.current.rawValue)")
            directFailed = true
            updateDirect()
        }
        self.metal = metal
        updateDirect()
    }

    /// Whatever `canUseDirect` asks about changed.
    private func updateDirect() {
        let use = canUseDirect
        guard use != (direct != .off), let metal else { return }
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        defer { CATransaction.commit() }
        if use {
            direct = .starting
            layer?.insertSublayer(metal.start(bounds: bounds, scale: backingScale), above: contentLayer)
            directSince = nil
            presentDirect()
        } else {
            // The same picture, in one transaction: the last frame may not have been the content layer's.
            direct = .off
            if let lastFrameSurface { contentLayer.contents = lastFrameSurface }
            contentLayer.isHidden = false
            metal.stop()
        }
        controller.metalDirectMode = use ? metal.mode.rawValue : 0
    }

    private func directPresented(flipToGlassUS: UInt64?, isLast: Bool) {
        guard direct != .off, let metal else { return }
        guard let flipToGlassUS else {
            // (one a later frame replaced doesn't matter)
            if isLast { directNeedsPresent = true }
            return
        }
        controller.recordFlipToGlass(us: flipToGlassUS, metalDirectMode: metal.mode.rawValue)
        guard direct == .starting else { return }
        direct = .on
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        contentLayer.isHidden = true
        contentLayer.contents = nil
        CATransaction.commit()
    }

    /// The last frame to the Metal layer, now or, if there's no drawable for it, at the next tick.
    private func presentDirect() {
        guard direct != .off, let metal, let lastFrameSurface else { return }
        let placement = metalPlacement()
        let since = directSince ?? CACurrentMediaTime()
        directPlacement = placement
        let taken = metal.present(lastFrameSurface, at: placement, since: since)
        directNeedsPresent = !taken
        directSince = taken ? nil : since
    }

    /// The picture moved, or its last present never showed, and no new frame is on its way.
    private func presentDirectIfNeeded() {
        if directNeedsPresent, !presents.inFlight { presentDirect() }
    }

    private func layoutDirect() {
        guard direct != .off, let metal else { return }
        if metal.layout(bounds: bounds, scale: backingScale) || metalPlacement() != directPlacement {
            directNeedsPresent = true
        }
    }

    /// Where `layoutContent` puts the picture, in the Metal layer's pixels (top-left origin).
    private func metalPlacement() -> MetalDirectKernel.Placement {
        let size = SIMD2(Float(grid.width), Float(grid.height))
        if panning { return .init(origin: SIMD2(Float(-panX.rounded()), Float(-panY.rounded())), size: size, exact: true) }
        let place = fitPlacement(), s = backingScale
        let top = bounds.height - place.origin.y - canvasPoints.height * place.fit
        return .init(origin: SIMD2(Float(place.origin.x * s), Float(top * s)), size: size * Float(place.fit),
                     exact: Self.isWholeZoom(place.fit))
    }

    private static func isWholeZoom(_ fit: CGFloat) -> Bool { abs(fit - fit.rounded()) < 0.001 }

    private func advanceAutoPan() {
        // By the clock, not the tick: a 120 Hz display pans no faster than a 60 Hz one. (At most a
        // tenth of a second's worth, after a stall.)
        let now = CACurrentMediaTime()
        let dt = CGFloat(min(max(now - (lastAutoPanAt ?? now), 0), 0.1))
        lastAutoPanAt = now
        guard let m = lastMouseView, bounds.width > 0 else { return }
        let z = Self.edgeZone
        func speed(_ d: CGFloat) -> CGFloat { d < z ? (z - d) / z * Self.maxPanSpeed * dt : 0 }
        // View is bottom-left: top edge is high y.
        panX -= speed(m.x)                     // near left → reveal left
        panX += speed(bounds.width - m.x)      // near right → reveal right
        panY -= speed(bounds.height - m.y)     // near top → reveal up
        panY += speed(m.y)                     // near bottom → reveal down
        clampPan()
    }

    // MARK: - Cursor composite (cursor as metadata, §5)

    private var presentation: CursorOwnership.Presentation {
        ownership.presentation(cursorMetadata: cursorMetadata, viewOnly: viewOnly, paused: statusView != nil)
    }

    private func noteHostCursor() {
        ownership.hostReported(x: controller.cursorX, y: controller.cursorY, visible: controller.cursorVisible,
                               nowUS: MonotonicClock.nowUS, rttUS: controller.transportRTTMedianUS ?? 0)
    }

    /// The Host moved, showed, hid or reshaped its pointer (or sent back this Viewer's own motion).
    private func hostCursorChanged() {
        noteHostCursor()
        applyNativeCursor() // (a new shape is a new `NSCursor`: set at once)
        updateCursorLayer()
    }

    /// `cursorImage` for `NSCursor`: its size and hotspot in points, over all of the image's pixels, so
    /// a 2x pointer is sharp and its own size.
    private func hostNativeCursor() -> NSCursor? {
        guard let image = controller.cursorImage else { return nil }
        let hotspot = controller.cursorHotspot, scale = controller.cursorScale
        if let made = hostCursor, made.image === image, made.hotspot == hotspot, made.scale == scale { return made.cursor }
        let geometry = HostCursorGeometry(pixelWidth: image.width, pixelHeight: image.height, hotspot: hotspot, scale: scale)
        let rep = NSBitmapImageRep(cgImage: image)
        rep.size = geometry.size
        let picture = NSImage(size: geometry.size)
        picture.addRepresentation(rep)
        let cursor = NSCursor(image: picture, hotSpot: geometry.hotSpot)
        hostCursor = (image, hotspot, scale, cursor)
        return cursor
    }

    /// Sets this Mac's pointer inside the picture. Unless `force`d, one already set is only looked at
    /// again, at most ten times a second: macOS puts its arrow back on its own (Spotlight closing, a
    /// full-screen edge) without a word, and `NSCursor.current` still says ours.
    private func applyNativeCursor(force: Bool = false) {
        guard pointerInside else { return }
        let cursor: NSCursor = switch presentation.native {
        case .arrow: .arrow
        case .blank: Self.blankCursor
        // (no shape yet, or a Host that sends none: its pointer is in the pixels)
        case .host: hostNativeCursor() ?? Self.blankCursor
        }
        if !force, cursor === shownCursor {
            let now = CACurrentMediaTime()
            guard now - cursorCheckedAt >= Self.cursorCheckInterval else { return }
            cursorCheckedAt = now
            guard !atResizeEdge, !Self.isOnScreen(cursor) else { return }
        }
        shownCursor = cursor
        cursor.set()
    }

    /// By size and hotspot: the system's cursor is always a new object. (One it takes for ours that
    /// isn't looks the same to within its shape; a mismatch only sets ours again.)
    private static func isOnScreen(_ cursor: NSCursor) -> Bool {
        guard let shown = NSCursor.currentSystem else { return false }
        func near(_ a: CGFloat, _ b: CGFloat) -> Bool { abs(a - b) < 1 }
        return near(shown.image.size.width, cursor.image.size.width) && near(shown.image.size.height, cursor.image.size.height)
            && near(shown.hotSpot.x, cursor.hotSpot.x) && near(shown.hotSpot.y, cursor.hotSpot.y)
    }

    /// The last few points inside the window's frame, where AppKit shows its resize cursors.
    private var atResizeEdge: Bool {
        guard let window, window.styleMask.contains(.resizable), !window.styleMask.contains(.fullScreen) else { return false }
        return !CGRect(origin: .zero, size: window.frame.size).insetBy(dx: 5, dy: 5)
            .contains(window.mouseLocationOutsideOfEventStream)
    }

    /// Where a pointer event is. `captured`: a button is down, so its events go on outside the view
    /// (and there pan on).
    private func trackPointer(_ event: NSEvent, captured: Bool = false) {
        let p = convert(event.locationInWindow, from: nil)
        if isMousePoint(p, in: pictureRect) {
            pointerInside = true
            lastMouseView = p
        } else {
            if pointerInside { leavePicture() }
            lastMouseView = captured ? p : nil
        }
    }

    /// The pointer where it rests, when no event says (the window became key, the pause ended, the
    /// picture moved under it).
    private func syncPointer() {
        guard let window, window.isKeyWindow else { return }
        let over = NSWindow.windowNumber(at: NSEvent.mouseLocation, belowWindowWithWindowNumber: 0) == window.windowNumber
        if over, isMousePoint(convert(window.mouseLocationOutsideOfEventStream, from: nil), in: pictureRect) {
            pointerInside = true
            applyNativeCursor(force: true)
            updateCursorLayer()
        } else if pointerInside {
            leavePicture()
        }
    }

    /// The pointer is over the picture no more: this Mac's arrow again, and nothing drawn in the
    /// picture until the Host moves its own.
    private func leavePicture() {
        flushHeldMove()
        lastMouseView = nil
        ownership.left()
        if pointerInside {
            pointerInside = false
            NSCursor.arrow.set()
        }
        shownCursor = nil
        updateCursorLayer()
    }

    /// The person's mouse did something over the picture: theirs is the pointer.
    private func takePointer() {
        ownership.localMoved(nowUS: MonotonicClock.nowUS)
        applyNativeCursor()
        if !cursorLayer.isHidden { updateCursorLayer() }
    }

    /// The Host's pointer, drawn where the Host has it.
    private func updateCursorLayer() {
        defer { updateDirect() }
        guard presentation.drawsHost, controller.cursorVisible, let image = controller.cursorImage else {
            cursorLayer.isHidden = true
            return
        }
        // Positioned in the content layer's canvas-point space (bottom-left), so it follows
        // the picture in fit and pan mode. Sized as a pointer is, though: its own points
        // (the image's pixels over its scale) on screen, whatever the picture's zoom. Sized
        // in canvas space it shrank with the picture, and the host's scale was ignored, so a
        // 1x arrow came out half size (an arrow a few points tall on a large host display).
        let s = backingScale
        let k = 1 / (controller.cursorScale * max(contentZoom, 0.01)) // image pixels → canvas points
        let w = CGFloat(image.width) * k
        let h = CGFloat(image.height) * k
        let hx = controller.cursorHotspot.x * k
        let hy = controller.cursorHotspot.y * k
        let cx = CGFloat(controller.cursorX) / s - hx
        let cyTop = CGFloat(controller.cursorY) / s - hy
        let ch = canvasPoints.height
        cursorLayer.contents = image
        // (exact pixels where the image's scale is the screen's; smooth where it's scaled)
        cursorLayer.magnificationFilter = controller.cursorScale == s ? .nearest : .linear
        cursorLayer.frame = CGRect(x: cx, y: ch - cyTop - h, width: w, height: h)
        cursorLayer.isHidden = false
    }

    // MARK: - Input capture (viewer → host)

    override var acceptsFirstResponder: Bool { true }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    /// Keys held on the Host are released when this window stops being key: their releases go to
    /// whichever app or window has the keyboard then (⌘-Tab away leaves ⌘ held on the Host, and
    /// every remote click a ⌘-click). The pointer is the other window's then too, and while this one
    /// has it, AppKit hands over every mouse event rather than one a frame (`moveCap` thins them).
    private var keyObservers: [any NSObjectProtocol] = []
    /// Optional hook for synthetic Unicode typing (`keyCode == 0` with Unicode payload):
    /// returns true if handled on a text path so `CanvasView` suppresses the `keyCode 0` pair.
    var onSyntheticText: ((String) -> Bool)?
    private var syntheticKeyZero = SyntheticKeyZeroTracker()

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        stopWatchingKey()
        syntheticKeyZero.reset()
        fullScreenSettled = window?.styleMask.contains(.fullScreen) == true
        updateDirect()
        guard let window else { return }
        let center = NotificationCenter.default
        keyObservers = [
            center.addObserver(forName: NSWindow.didBecomeKeyNotification, object: window, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated { self?.becameKey() }
            },
            center.addObserver(forName: NSWindow.didResignKeyNotification, object: window, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated {
                    guard let self else { return }
                    self.syntheticKeyZero.reset()
                    self.leavePicture() // (sends the held move, so first)
                    self.controller.releaseHeldInput()
                    self.restoreCoalescing()
                }
            },
        ]
        // A transition animates the content layer: the Metal layer comes after it, and goes before.
        for (name, settled) in [(NSWindow.willEnterFullScreenNotification, false), (NSWindow.didEnterFullScreenNotification, true),
                                (NSWindow.willExitFullScreenNotification, false), (NSWindow.didExitFullScreenNotification, false)] {
            keyObservers.append(center.addObserver(forName: name, object: window, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated {
                    guard let self else { return }
                    self.fullScreenSettled = settled
                    self.directFailed = false
                    self.updateDirect()
                }
            })
        }
        if window.isKeyWindow { becameKey() }
    }

    private func becameKey() {
        if Self.uncoalescesMouse, savedCoalescing == nil {
            savedCoalescing = NSEvent.isMouseCoalescingEnabled
            NSEvent.isMouseCoalescingEnabled = false
        }
        syncPointer()
    }

    private func restoreCoalescing() {
        guard let saved = savedCoalescing else { return }
        NSEvent.isMouseCoalescingEnabled = saved
        savedCoalescing = nil
    }

    private func stopWatchingKey() {
        keyObservers.forEach(NotificationCenter.default.removeObserver)
        keyObservers = []
        restoreCoalescing()
    }

    /// View point → canvas pixel, honoring the current mode's mapping.
    private func canvasPoint(_ event: NSEvent) -> (Int, Int)? {
        guard bounds.width > 0 else { return nil }
        let p = convert(event.locationInWindow, from: nil)
        let s = backingScale
        var cx: Int, cy: Int
        if panning {
            cx = Int((panX + p.x * s).rounded())
            cy = Int((panY + (bounds.height - p.y) * s).rounded())
        } else {
            let place = fitPlacement()
            let top = place.origin.y + canvasPoints.height * place.fit // the picture's top edge
            cx = Int(((p.x - place.origin.x) / place.fit * s).rounded())
            cy = Int(((top - p.y) / place.fit * s).rounded())
        }
        guard cx >= 0, cy >= 0, cx < grid.width, cy < grid.height else { return nil }
        return (cx, cy)
    }

    private func sendMove(_ event: NSEvent, dragging: Bool = false) {
        trackPointer(event, captured: dragging)
        if dragging { idle.wakeForInput() }
        guard let (cx, cy) = canvasPoint(event) else { return }
        takePointer()
        switch moveCap.move(x: cx, y: cy, nowUS: MonotonicClock.nowUS) {
        case .send:
            sendPointer(kind: 1, x: cx, y: cy)
        case let .hold(flushInUS):
            guard let flushInUS else { return }
            moveFlush.schedule(deadline: .now() + .microseconds(Int(flushInUS)), leeway: .nanoseconds(0))
        }
    }

    /// The held move, now: its interval ended, or something goes next that mustn't overtake it.
    private func flushHeldMove() {
        guard let held = moveCap.takeHeld(nowUS: MonotonicClock.nowUS) else { return }
        sendPointer(kind: 1, x: held.x, y: held.y)
    }

    /// Before a click, a key or a scroll: the pointer gets there first, and the display link is back
    /// at its full rate before the answer is.
    private func prepareInput() {
        flushHeldMove()
        idle.wakeForInput()
    }

    private func sendButton(_ event: NSEvent, down: Bool, button: Int) {
        prepareInput()
        trackPointer(event)
        // (a release outside the picture still goes, at the last position: dropped, the Host
        // would keep the button down)
        let kind: UInt8 = down ? 2 : 3
        let point = canvasPoint(event)
        guard let (cx, cy) = point ?? (down ? nil : controller.lastInputPosition) else {
            controller.noteInputOffPicture(kind: kind, b: button) // (counted and logged)
            return
        }
        if point != nil { takePointer() }
        moveCap.sent(x: cx, y: cy, nowUS: MonotonicClock.nowUS)
        // Buttons carry this Mac's click count (its double-click speed and
        // slop decide), so the host posts a real double or triple click.
        sendPointer(kind: kind, x: cx, y: cy, a: event.clickCount, b: button)
    }

    /// Kinds 1-3, which put the Host's pointer at (x, y): its report of it is this one's echo.
    private func sendPointer(kind: UInt8, x: Int, y: Int, a: Int = 0, b: Int = 0) {
        controller.sendInput(kind: kind, x: x, y: y, a: a, b: b)
        // (not one a paused session dropped)
        guard let at = controller.lastInputPosition, at == (x, y) else { return }
        ownership.sent(x: x, y: y, nowUS: MonotonicClock.nowUS)
    }

    override func mouseMoved(with event: NSEvent)        { sendMove(event) }
    override func mouseDragged(with event: NSEvent)      { sendMove(event, dragging: true) }
    override func rightMouseDragged(with event: NSEvent) { sendMove(event, dragging: true) }
    override func otherMouseDragged(with event: NSEvent) { sendMove(event, dragging: true) }
    override func mouseDown(with event: NSEvent)         { window?.makeFirstResponder(self); sendButton(event, down: true, button: 0) }
    override func mouseUp(with event: NSEvent)           { sendButton(event, down: false, button: 0) }
    override func rightMouseDown(with event: NSEvent)    { sendButton(event, down: true, button: 1) }
    override func rightMouseUp(with event: NSEvent)      { sendButton(event, down: false, button: 1) }
    override func otherMouseDown(with event: NSEvent)    { sendButton(event, down: true, button: 2) }
    override func otherMouseUp(with event: NSEvent)      { sendButton(event, down: false, button: 2) }
    override func mouseEntered(with event: NSEvent)      { trackPointer(event); applyNativeCursor() }
    override func mouseExited(with event: NSEvent)       { leavePicture() }
    override func cursorUpdate(with event: NSEvent)      { trackPointer(event); applyNativeCursor(force: true) }

    // Fractional scroll carried to the next event (a slow trackpad swipe
    // is mostly sub-point deltas; rounding each alone drops them), and with
    // phases the gesture sent so far.
    private var scrollForwarder = ScrollForwarder()

    /// Precise devices (trackpad, Magic Mouse) report points → input kind 7
    /// (host posts pixel units); a wheel mouse reports lines → kind 4. Sent
    /// as lines, a trackpad swipe would scroll ~10× too far. With
    /// a Host that takes them, a
    /// precise device's go as kind 8, with the gesture's phases and momentum
    /// (`ScrollForwarder`).
    override func scrollWheel(with event: NSEvent) {
        prepareInput()
        let point = canvasPoint(event).map { (x: $0.0, y: $0.1) }
        guard let input = scrollForwarder.scroll(
            at: point, deltaX: Double(event.scrollingDeltaX), deltaY: Double(event.scrollingDeltaY),
            precise: event.hasPreciseScrollingDeltas, phase: event.phase.rawValue,
            momentumPhase: event.momentumPhase.rawValue, phased: controller.sendsScrollPhases)
        else { return }
        controller.sendInput(kind: input.kind, x: input.x, y: input.y, a: input.a, b: input.b)
    }

    /// Key equivalents (⌘C, ⌘Q…) belong to the remote Mac while this view
    /// has focus: claim them before the menu bar does and forward as keys.
    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        guard event.type == .keyDown, window?.firstResponder === self else {
            return super.performKeyEquivalent(with: event)
        }
        keyDown(with: event)
        // AppKit swallows the key-up of a ⌘ combination; without this the
        // host would hold the key down.
        if event.modifierFlags.contains(.command) { keyUp(with: event) }
        return true
    }

    override func keyDown(with event: NSEvent) {
        prepareInput()
        if let onSyntheticText,
           let text = SyntheticUnicodeKey.extract(
               keyCode: event.keyCode,
               isRepeat: event.isARepeat,
               modifiers: Self.syntheticModifiers(event.modifierFlags),
               cgEvent: event.cgEvent,
               characters: event.characters,
               charactersIgnoringModifiers: event.charactersIgnoringModifiers
           ),
           onSyntheticText(text) {
            syntheticKeyZero.noteSyntheticKeyDown()
            return
        }
        syntheticKeyZero.notePhysicalKeyDown(keyCode: event.keyCode)
        controller.sendInput(kind: 5, x: Int(event.keyCode), y: 0, a: flags(event), b: 0)
    }
    override func keyUp(with event: NSEvent) {
        if syntheticKeyZero.shouldSuppressKeyUp(keyCode: event.keyCode) { return }
        prepareInput()
        controller.sendInput(kind: 6, x: Int(event.keyCode), y: 0, a: flags(event), b: 0)
    }
    private static func syntheticModifiers(_ flags: NSEvent.ModifierFlags) -> SyntheticUnicodeKey.Modifiers {
        var out: SyntheticUnicodeKey.Modifiers = []
        if flags.contains(.shift) { out.insert(.shift) }
        if flags.contains(.capsLock) { out.insert(.capsLock) }
        if flags.contains(.control) { out.insert(.control) }
        if flags.contains(.option) { out.insert(.option) }
        if flags.contains(.command) { out.insert(.command) }
        return out
    }
    override func flagsChanged(with event: NSEvent) {
        guard let down = KeyModifiers.isDown(keyCode: event.keyCode, modifierFlags: event.modifierFlags.rawValue)
        else { return }
        prepareInput()
        controller.sendInput(kind: down ? 5 : 6, x: Int(event.keyCode), y: 0, a: flags(event), b: 0)
    }

    private func flags(_ event: NSEvent) -> Int {
        Int(Int32(bitPattern: KeyModifiers.forwarded(event.modifierFlags.rawValue)))
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        trackPicture(reinstall: true)
    }

    /// The pointer is tracked over the picture only: on the black beside it, it's an ordinary arrow.
    private func trackPicture(reinstall: Bool = false) {
        let rect = pictureRect
        let moved = rect != (pictureArea?.rect ?? .zero)
        guard moved || reinstall else { return }
        // (not under a resize drag's own cursor: `viewDidEndLiveResize`)
        if moved, !inLiveResize { syncPointer() }
        if let pictureArea { removeTrackingArea(pictureArea) }
        pictureArea = nil
        guard !rect.isEmpty else { return }
        var options: NSTrackingArea.Options = [.cursorUpdate, .mouseMoved, .mouseEnteredAndExited, .activeInKeyWindow]
        if pointerInside { options.insert(.assumeInside) }
        let area = NSTrackingArea(rect: rect, options: options, owner: self, userInfo: nil)
        addTrackingArea(area)
        pictureArea = area
    }
}
