public import Dispatch

/// §5 "Pre-tick prep" (Wave 8.2, `RuntimeToggle.viewerPreTickPrep`): keeps a
/// pre-tick `SurfacePresenter` prepared on the engine's queue as frames land,
/// so the display tick only flips (`SurfacePresenter.tick`).
///
/// `applied()` runs on the queue after each delivery the engine applied
/// (`ViewerSession.onApplied`). The first one that leaves changes for the
/// present path (`ViewerEngine.hasPendingPresent`) arms a coalescing trigger,
/// a dispatch data source on the same queue, so a burst of datagrams costs one
/// prepare after it rather than one each, and a merge into an armed source
/// allocates nothing. A prepare that a display tick caught mid-copy
/// (`Prepared.readyLate`) fires `onLate` on `lateQueue` (main), through a
/// second data source, so the view flips it at once (`takeLate`) instead of a
/// tick later. `kick()` asks for a prepare from anywhere: the first one of a
/// new presenter (every surface needs a full copy), and the display tick's
/// retry of a deferred one (`needsPrepare`).
public final class PreTickPrep: @unchecked Sendable {
    public let presenter: SurfacePresenter
    private let engine: ViewerEngine
    private let source: any DispatchSourceUserDataOr
    private let lateSource: any DispatchSourceUserDataOr
    /// Queue: the trigger is armed (a prepare will run).
    private var armed = false

    /// `queue`: the engine's. `beforePrepare` runs on it before each prepare.
    public init(presenter: SurfacePresenter, engine: ViewerEngine, queue: DispatchQueue,
                lateQueue: DispatchQueue = .main,
                beforePrepare: (@Sendable () -> Void)? = nil,
                onLate: @escaping @Sendable () -> Void) {
        precondition(presenter.preTick, "PreTickPrep drives a pre-tick presenter")
        self.presenter = presenter
        self.engine = engine
        source = DispatchSource.makeUserDataOrSource(queue: queue)
        lateSource = DispatchSource.makeUserDataOrSource(queue: lateQueue)
        lateSource.setEventHandler(handler: onLate)
        source.setEventHandler { [weak self] in
            guard let self else { return }
            self.armed = false
            beforePrepare?()
            if self.presenter.prepare(from: self.engine) == .readyLate { self.lateSource.or(data: 1) }
        }
        lateSource.activate()
        source.activate()
    }

    /// Queue: the engine applied a delivery. Arms one prepare when it left
    /// changes to show; a no-op while one is armed.
    public func applied() {
        guard !armed, engine.hasPendingPresent else { return }
        armed = true
        source.or(data: 1)
    }

    /// Any thread: run a prepare soon.
    public func kick() {
        source.or(data: 1)
    }

    /// Any thread: nothing fires after this (a handler already running finishes).
    public func cancel() {
        source.cancel()
        lateSource.cancel()
    }

    deinit {
        cancel()
    }
}
