import CoreGraphics
import Foundation
import GlassActSync
import Testing
import GlassActCore
import GlassActSession
import GlassActTestSupport
import GlassActTransport
import GlassActWire

/// Wave 10C: what main reads of the engine (the host's caps, the canvas grid, whether a picture is on it, a screen
/// choice pending) are snapshots written on the apply queue the moment they change, ahead of the callback that hops
/// to main. Never a `queue.sync`: a main thread that asked waited out whatever the apply queue was doing. The session
/// dials a port nothing answers on; its engine is fed by hand on its queue.
@Suite(.serialized) struct ViewerSessionSnapshotTests {
    static func hello(width: Int, height: Int, caps: UInt32) -> Data {
        Data(ControlMessage.hello(ver: WireVersion.current, width: UInt16(width), height: UInt16(height),
                                  tileSize: UInt8(TileGrid.tileSize), pixfmt: PixelFormat.bgra8sRGB,
                                  caps: caps).encoded())
    }

    /// One RAW tile record: real content on the canvas.
    static func rawTile(seq: UInt32, tile: UInt16) -> Data {
        var w = ByteWriter()
        DatagramHeader(frameSeq: seq, dgramIdx: 0, dgramCnt: 1, captureTimestampUS: 0).encode(into: &w)
        let raw = [UInt8](repeating: 0x7F, count: TileGrid.tileSize * TileGrid.tileSize * 4)
        Datagram.appendRecord(opcode: Opcode.raw, tileIdx: tile, fragIdx: 0, fragCnt: 1, payload: raw, into: &w)
        return Data(w.bytes)
    }

    /// Main's queue runs (the hops) until `condition` holds, 1 s at most.
    @MainActor static func until(_ condition: () -> Bool) async {
        for _ in 0 ..< 200 where !condition() { try? await Task.sleep(for: .milliseconds(5)) }
    }

    static func makeSession() -> ViewerSession {
        ViewerSession(host: "127.0.0.1", port: 9, fingerprint: "", identity: nil,
                      options: .init(cursorMetadata: false, video: false, deviceName: ""))
    }

    @Test func gettersAnswerWhileTheApplyQueueIsBusy() {
        let session = Self.makeSession()
        session.start()
        defer { session.stop() }
        // The apply queue is stuck in a 0.6 s block: every getter still answers at once (one that waited on the
        // queue would take the rest of those 0.6 s).
        let entered = DispatchSemaphore(value: 0)
        session.queue.async {
            entered.signal()
            Thread.sleep(forTimeInterval: 0.6)
        }
        entered.wait()
        let start = Date()
        let answers = (session.configuredGrid(), session.hasPictureNow, session.hostCaps,
                       session.hostSupportsWindowList(), session.hostSupportsVirtualDisplay(),
                       session.hostSupportsDisplayList(), session.displaySelectPending())
        let took = Date().timeIntervalSince(start)
        #expect(answers.0 == nil && !answers.1 && answers.2 == 0 && !answers.3 && !answers.4 && !answers.5 && !answers.6)
        #expect(took < 0.25, "no wait on the apply queue (\(took) s)")
    }

    @Test func snapshotsAreWrittenBeforeTheCallbacksHop() {
        let session = Self.makeSession()
        let gridsOnQueue = Mutex<[TileGrid]>([])
        session.onGridConfigured = { grid in gridsOnQueue.withLock { $0.append(grid) } }
        session.start()
        defer { session.stop() }
        let caps = WireCaps.windowList | WireCaps.displayList
        session.queue.sync {
            session.engine.handleControl(Self.hello(width: 128, height: 64, caps: caps), nowUS: 1)
            // Already true on the queue, as `onRunning` / `onConfigured` leave for main: in either order, main
            // reads what they announce.
            #expect(session.configuredGrid() == TileGrid(width: 128, height: 64))
            #expect(session.hostCaps == caps && session.hostSupportsWindowList() && session.hostSupportsDisplayList())
            #expect(!session.hostSupportsVirtualDisplay() && !session.hasPictureNow)
            session.engine.handleDatagram(Self.rawTile(seq: 1, tile: 0), nowUS: 2)
            #expect(session.hasPictureNow, "content reached the grid")
            // An in-session re-HELLO: the new grid, its picture not there yet, the new HELLO's caps.
            session.engine.handleControl(Self.hello(width: 256, height: 128, caps: WireCaps.virtualDisplay), nowUS: 3)
            #expect(session.configuredGrid() == TileGrid(width: 256, height: 128) && !session.hasPictureNow)
            #expect(session.hostSupportsVirtualDisplay() && !session.hostSupportsWindowList())
            session.engine.handleDatagram(Self.rawTile(seq: 10, tile: 3), nowUS: 4)
            #expect(session.hasPictureNow)
        }
        #expect(gridsOnQueue.withLock { $0 } == [TileGrid(width: 128, height: 64), TileGrid(width: 256, height: 128)],
                "each configured grid on the queue, for work that needs no main thread")
    }

    /// Between an in-session reconfigure on the apply queue and its hop to main, the app still maps input in the old
    /// grid's pixels: that input isn't current. Grids are told apart by their epoch, so a re-HELLO at the same size
    /// is another grid too.
    @Test func inputGridIsCurrentOnlyOnceTheAppHasTheEnginesGrid() {
        typealias C = ViewerController
        #expect(C.inputGridIsCurrent(announcedEpoch: nil, configuredEpoch: 0))
        #expect(C.inputGridIsCurrent(announcedEpoch: nil, configuredEpoch: 1), "no canvas told yet")
        #expect(C.inputGridIsCurrent(announcedEpoch: 1, configuredEpoch: 1))
        #expect(!C.inputGridIsCurrent(announcedEpoch: 1, configuredEpoch: 2), "the reconfigure not yet on main")
        #expect(C.inputGridIsCurrent(announcedEpoch: 2, configuredEpoch: 2))
    }

    /// Every grid install moves the epoch (the first HELLO, each re-HELLO, one at the same size too); the snapshot has
    /// it before the hop, and main hears it (`onGridAnnounced`) right after the handler that announced the grid.
    @Test @MainActor func gridEpochMovesAtEveryGridInstall() async {
        let session = Self.makeSession()
        var order: [String] = []
        session.onConfigured = { grid in order.append("configured \(grid.width)") }
        session.onGeometryChanged = { grid in order.append("geometry \(grid.width)") }
        session.onGridAnnounced = { grid, epoch in order.append("announced \(grid.width) #\(epoch)") }
        session.start()
        defer { session.stop() }
        #expect(session.configuredGridEpoch == 0)
        let epochs = session.queue.sync { () -> [UInt64] in
            var seen: [UInt64] = []
            session.engine.handleControl(Self.hello(width: 128, height: 64, caps: 0), nowUS: 1)
            seen.append(session.engine.gridEpoch)
            session.engine.handleControl(Self.hello(width: 256, height: 128, caps: 0), nowUS: 2)
            seen.append(session.engine.gridEpoch)
            session.engine.handleControl(Self.hello(width: 256, height: 128, caps: 0), nowUS: 3)
            seen.append(session.engine.gridEpoch)
            #expect(session.configuredGridEpoch == 3, "written on the queue, before the hop")
            return seen
        }
        #expect(epochs == [1, 2, 3])
        await Self.until { order.count >= 6 }
        #expect(order == ["configured 128", "announced 128 #1", "geometry 256", "announced 256 #2",
                          "geometry 256", "announced 256 #3"])
    }

    @Test func onlyMovesAndPressesNeedTheirGrid() {
        typealias C = ViewerController
        #expect(C.inputNeedsItsGrid(kind: 1) && C.inputNeedsItsGrid(kind: 2), "a move, a press")
        #expect(!C.inputNeedsItsGrid(kind: 3) && !C.inputNeedsItsGrid(kind: 6), "releases always go")
        #expect(!C.inputNeedsItsGrid(kind: 5), "a key has no position")
        #expect(!C.inputNeedsItsGrid(kind: 4) && !C.inputNeedsItsGrid(kind: 7) && !C.inputNeedsItsGrid(kind: 8),
                "the host scrolls at its own pointer")
        #expect(C.inputNeedsItsGrid(kind: 2 | InputFlags.agent))
        #expect(C.queuedInputStillMaps(kind: 2, mappedInGridEpoch: 4, engineGridEpoch: 4))
        #expect(!C.queuedInputStillMaps(kind: 2, mappedInGridEpoch: 4, engineGridEpoch: 5))
        #expect(!C.queuedInputStillMaps(kind: 1, mappedInGridEpoch: 4, engineGridEpoch: 5))
        #expect(C.queuedInputStillMaps(kind: 3, mappedInGridEpoch: 4, engineGridEpoch: 5), "a release goes")
        #expect(C.queuedInputStillMaps(kind: 2, mappedInGridEpoch: nil, engineGridEpoch: 5), "unchecked")
    }

    /// Sol's race: an input is mapped on main in the grid main knows; a HELLO already on the apply queue installs a
    /// new grid there and answers HELLO_OK (the host admits input at the new size from then); then the input's own
    /// block runs. Mapped in a grid the engine has left, a move or a press goes no further; a release and a key go.
    @Test @MainActor func queuedInputFromALeftGridIsDroppedOnTheQueue() async {
        let controller = ViewerController(host: "127.0.0.1", port: 9, fingerprint: "", identity: nil,
                                          cursorMetadata: false, deviceName: "")
        let session = controller.session
        session.start()
        defer { session.stop() }
        session.queue.sync { session.engine.handleControl(Self.hello(width: 128, height: 64, caps: 0), nowUS: 1) }
        await Self.until { controller.announcedGridEpoch != nil }
        #expect(controller.announcedGridEpoch == 1 && controller.inputGridIsCurrent)
        controller.dropsInputMappedInLeftGrid = true
        for prefixed in [false, true] {
            controller.onPrepareInput = prefixed ? { _, _, _, _, _ in
                .allowWithPrefixExtension(sub: 0x51, body: [0, 1, 0, 0, 0, 1, 0])
            } : nil
            let dropped = controller.inputsDroppedForLeftGrid
            let mappedIn = controller.announcedGridEpoch
            // The apply queue is busy; the in-session HELLO is ahead of everything main maps now.
            let hold = DispatchSemaphore(value: 0)
            session.queue.async { hold.wait() }
            let width = prefixed ? 64 : 256
            session.queue.async {
                session.engine.handleControl(Self.hello(width: width, height: 64, caps: 0), nowUS: 2)
            }
            controller.sendInput(kind: 1, x: 100, y: 10, a: 0, b: 0) // a move: dropped
            controller.sendInput(kind: 2, x: 100, y: 10, a: 1, b: 0) // a press: dropped
            controller.sendInput(kind: 3, x: 100, y: 10, a: 1, b: 0) // its release: goes
            controller.sendInput(kind: 5, x: 12, y: 0, a: 0, b: 0)   // a key: goes
            #expect(controller.announcedGridEpoch == mappedIn, "mapped in the grid main knew")
            hold.signal()
            session.queue.sync {}
            #expect(controller.inputsDroppedForLeftGrid == dropped + 2, "the move and the press, prefixed: \(prefixed)")
            // Main hears of the new grid: input maps in it, and goes.
            await Self.until { controller.inputGridIsCurrent }
            #expect(controller.inputGridIsCurrent && controller.announcedGridEpoch == mappedIn.map { $0 + 1 })
            controller.sendInput(kind: 2, x: 10, y: 10, a: 1, b: 0)
            controller.sendInput(kind: 3, x: 10, y: 10, a: 1, b: 0)
            session.queue.sync {}
            #expect(controller.inputsDroppedForLeftGrid == dropped + 2)
        }
        // Off (upstream's behaviour): nothing is dropped on the queue.
        controller.dropsInputMappedInLeftGrid = false
        controller.onPrepareInput = nil
        let dropped = controller.inputsDroppedForLeftGrid
        let hold = DispatchSemaphore(value: 0)
        session.queue.async { hold.wait() }
        session.queue.async { session.engine.handleControl(Self.hello(width: 96, height: 64, caps: 0), nowUS: 3) }
        controller.sendInput(kind: 2, x: 5, y: 5, a: 1, b: 0)
        hold.signal()
        session.queue.sync {}
        #expect(controller.inputsDroppedForLeftGrid == dropped)
    }

    @Test func aScreenChoiceIsPendingUntilAnswered() {
        let session = Self.makeSession()
        session.start()
        defer { session.stop() }
        session.queue.sync {
            session.engine.handleControl(Self.hello(width: 128, height: 64, caps: WireCaps.displayList), nowUS: 1)
        }
        #expect(!session.displaySelectPending())
        session.selectDisplay(5)
        session.queue.sync {}
        #expect(session.displaySelectPending(), "sent, not answered")
        session.selectDisplay(6)
        session.queue.sync {}
        #expect(session.displaySelectPending(), "one in flight, one waiting")
        let answer = WireDisplaySelection(requestedID: 5, status: .ok, displayID: 5)
        session.queue.sync {
            session.engine.handleControl(Data(ControlMessage.displaySelected(answer).encoded()), nowUS: 2)
        }
        #expect(session.displaySelectPending(), "the waiting one went out")
        let second = WireDisplaySelection(requestedID: 6, status: .ok, displayID: 6)
        session.queue.sync {
            session.engine.handleControl(Data(ControlMessage.displaySelected(second).encoded()), nowUS: 3)
        }
        #expect(!session.displaySelectPending())
    }
}

/// Wave 10C: the Mac Viewer keeps one session window across sessions. Its decisions.
@Suite struct CanvasWindowReuseTests {
    @Test func fullScreenWindowsAreNeverKept() {
        #expect(CanvasWindowReuse.shouldReuseCanvas(fullScreen: false, inTransition: false))
        #expect(!CanvasWindowReuse.shouldReuseCanvas(fullScreen: true, inTransition: false))
        #expect(!CanvasWindowReuse.shouldReuseCanvas(fullScreen: false, inTransition: true))
        #expect(!CanvasWindowReuse.shouldReuseCanvas(fullScreen: true, inTransition: true))
    }

    @Test func closeButtonKeepsAWindowedSessionWindow() {
        typealias R = CanvasWindowReuse
        #expect(R.closeAction(isCanvas: false, fullScreen: false, inTransition: false, sharedWindowID: 0) == .close)
        #expect(R.closeAction(isCanvas: false, fullScreen: true, inTransition: false, sharedWindowID: 4) == .close)
        #expect(R.closeAction(isCanvas: true, fullScreen: false, inTransition: false, sharedWindowID: 0)
                == .keepForNextSession(endHostWindow: false))
        #expect(R.closeAction(isCanvas: true, fullScreen: false, inTransition: false, sharedWindowID: 7)
                == .keepForNextSession(endHostWindow: true))
        #expect(R.closeAction(isCanvas: true, fullScreen: true, inTransition: false, sharedWindowID: 0)
                == .closeAndEndSession(endHostWindow: false))
        #expect(R.closeAction(isCanvas: true, fullScreen: false, inTransition: true, sharedWindowID: 7)
                == .closeAndEndSession(endHostWindow: true))
    }

    @Test func teardownClearsThenShowsTheConnectWindowBeforeTheSessionWindowGoes() {
        typealias R = CanvasWindowReuse
        let windowed = R.teardownSteps(fullScreen: false, inTransition: false, alreadyClosing: false, showConnect: true)
        #expect(windowed == [.stopPresenting, .clearPicture, .showConnectWindow, .orderOut])
        #expect(R.keepsWindow(windowed))
        // Straight into another session window: no connect window in between.
        let reopen = R.teardownSteps(fullScreen: false, inTransition: false, alreadyClosing: false, showConnect: false)
        #expect(reopen == [.stopPresenting, .clearPicture, .orderOut] && R.keepsWindow(reopen))
        // Full screen, or on its way: closed (after the connect window shows), never ordered out, not kept.
        for (fullScreen, transition) in [(true, false), (false, true), (true, true)] {
            let steps = R.teardownSteps(fullScreen: fullScreen, inTransition: transition, alreadyClosing: false,
                                        showConnect: true)
            #expect(steps == [.stopPresenting, .clearPicture, .showConnectWindow, .close])
            #expect(!steps.contains(.orderOut) && !R.keepsWindow(steps))
        }
        // Full screen on the way into another session window: still the connect window first, never no window.
        let reopenFullScreen = R.teardownSteps(fullScreen: true, inTransition: false, alreadyClosing: false,
                                               showConnect: false)
        #expect(reopenFullScreen == [.stopPresenting, .clearPicture, .showConnectWindow, .close])
        // Already closing on its own: neither closed again nor kept, and the connect window takes its place.
        let closing = R.teardownSteps(fullScreen: true, inTransition: false, alreadyClosing: true, showConnect: false)
        #expect(closing == [.stopPresenting, .clearPicture, .showConnectWindow] && !R.keepsWindow(closing))
        // Presenting stops before the picture is cleared, and both happen before the window goes.
        for steps in [windowed, reopen] {
            let stop = steps.firstIndex(of: .stopPresenting)!, clear = steps.firstIndex(of: .clearPicture)!
            let out = steps.firstIndex(of: .orderOut)!
            #expect(stop < clear && clear < out)
        }
    }

    /// Carbon: the kept window carried `.fullScreenPrimary` into a shared window's session, whose green button must
    /// zoom (the host window goes full screen), never take the session window to full screen itself.
    @Test func eachSessionSetsTheGreenButtonsRole() {
        #expect(CanvasWindowReuse.fullScreenRole(sharedWindow: false) == .primary)
        #expect(CanvasWindowReuse.fullScreenRole(sharedWindow: true) == .none)
    }

    @Test func aReusedWindowStartsWithAFreshWindowsLimits() {
        let fresh = CanvasWindowReuse.Limits.fresh
        #expect(fresh.resizeIncrements == CGSize(width: 1, height: 1))
        #expect(fresh.contentMinSize == .zero)
        #expect(fresh.contentMaxSize.width == .greatestFiniteMagnitude
                && fresh.contentMaxSize.height == .greatestFiniteMagnitude)
    }
}

/// Wave 10C: the stall probe and telemetry are main-queue timer sources, not run-loop `Timer`s in the default mode,
/// which wait out an open menu (event tracking: the probe logged that as a 2 s main-thread stall). Main-queue blocks
/// run in every common mode, tracking included; that much is GCD's (a nested run loop inside a main-queue job, as a
/// test would have to run, can't show it). Here: the source fires on main, again and again, and a cancel stops it.
@Suite(.serialized) struct MainQueueTimerTests {
    @Test @MainActor func firesOnMainUntilCancelled() async {
        final class Count: @unchecked Sendable {
            var fired = 0
            var offMain = 0
        }
        let count = Count()
        let timer = ViewerController.mainQueueTimer(every: .milliseconds(10)) {
            if !Thread.isMainThread { count.offMain += 1 }
            count.fired += 1
        }
        try? await Task.sleep(for: .milliseconds(250))
        #expect(count.fired >= 5 && count.offMain == 0, "fired \(count.fired), off main \(count.offMain)")
        timer.cancel()
        let atCancel = count.fired
        try? await Task.sleep(for: .milliseconds(100))
        #expect(count.fired == atCancel, "a cancelled source never fires again")
    }
}
