import Dispatch
public import GlassActCore

/// §5 present path, the view's half, shared by the iPad's canvas and darko-display's iPhone and
/// iPad one (darko-display Wave 11.5): what the Mac's `CanvasView` does inline since Wave 10C-2.
/// A display-link tick starts at most one present (`begin`); it runs on the engine's queue
/// (`run`); its frame lands on main, where it's shown only if its presenter is still the view's
/// (`land`). Main thread, except `run`.
///
/// With the zero-copy GPU composite (`SurfacePresenter.composesOnGPU`, made with
/// `ViewerEngine.gpuCompositeRequested`) the queue doesn't wait for the Metal pass: the frame
/// lands when the pass completes. One present at a time, across presenters: a view that replaces
/// its presenter while a pass runs (`supersede`) waits for that pass's landing (the pass holds its
/// presenter until then) before it starts the next, and the landing frees it but isn't shown.
/// The session's `first_picture` is taken by the first frame shown, not by a present that starts
/// (`ViewerController.firstPictureCandidate`, `landFirstPicture`).
public struct PresentLoop: Sendable {
    /// Bumped as the presenter is replaced or the view stops: a present started before lands
    /// nowhere.
    public private(set) var generation = 0
    /// A present was started and hasn't landed.
    public private(set) var inFlight = false

    public init() {}

    /// A display tick starts a present: the generation its frame must still be to show, or nil
    /// while one is in flight (the next tick asks again).
    public mutating func begin() -> Int? {
        guard !inFlight else { return nil }
        inFlight = true
        return generation
    }

    /// The presenter was replaced (an in-session resize), or the view stopped presenting: a present
    /// already started still lands, freeing the next, but its frame isn't shown.
    public mutating func supersede() {
        generation &+= 1
    }

    /// A present landed (with a frame or not). True when its frame is to be shown: it was started
    /// for the current generation. Either way the next present may start.
    public mutating func land(generation: Int) -> Bool {
        inFlight = false
        return generation == self.generation
    }

    /// Engine queue (`controller.queue`): one present that `begin` started, of `presenter`, from
    /// `engine`. Its frame (nil: nothing to show, or a GPU pass that failed) goes to `landed` on
    /// main, with the session's first-picture milestones if it may be the first picture.
    ///
    /// - With the GPU composite: `present(from:landed:)`, which doesn't wait for the GPU; the frame
    ///   lands from Metal's completion thread when the pass completes (or from here, before this
    ///   returns, when the present had no GPU tiles).
    /// - Otherwise: the synchronous `blit`, exactly as the views always ran it.
    ///
    /// `queued` (engine queue): every landing's frame (or nil), once a present, in landing order,
    /// before `landed` is sent to main and so before any later present the view starts — darko's
    /// Picture in Picture tee, which reads the surface there. Without the GPU composite it runs in
    /// this queue turn; with it, in a later turn when the pass completes. Either way no present has
    /// written that surface since it was composed: the view starts the next only after `landed`,
    /// and a presenter writes a surface again no sooner than two presents later.
    public static func run(_ presenter: SurfacePresenter, engine: ViewerEngine, controller: ViewerController,
                           queued: (@Sendable (SurfacePresenter.Frame?) -> Void)? = nil,
                           landed: @escaping @Sendable @MainActor (SurfacePresenter.Frame?, SessionMilestones?) -> Void) {
        if presenter.composesOnGPU {
            // As it starts: a frame that never shows (a failed pass, a replaced presenter's)
            // takes nothing.
            let first = controller.firstPictureCandidate()
            let queue = controller.queue
            let started = presenter.present(from: engine) { frame in
                // The queue's side first: the view's next present (sent from main after `landed`)
                // then queues behind it.
                if let queued { queue.async { queued(frame) } }
                DispatchQueue.main.async { MainActor.assumeIsolated { landed(frame, first) } }
            }
            guard !started else { return }
            queued?(nil)
            DispatchQueue.main.async { MainActor.assumeIsolated { landed(nil, nil) } }
            return
        }
        let frame = presenter.blit(from: engine)
        queued?(frame)
        let first = frame == nil ? nil : controller.firstPictureCandidate()
        DispatchQueue.main.async { MainActor.assumeIsolated { landed(frame, first) } }
    }
}
