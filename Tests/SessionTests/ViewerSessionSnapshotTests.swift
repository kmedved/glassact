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
    /// grid's pixels: that input isn't current.
    @Test func inputGridIsCurrentOnlyOnceTheAppHasTheEnginesGrid() {
        let old = TileGrid(width: 256, height: 256), new = TileGrid(width: 128, height: 128)
        #expect(ViewerController.inputGridIsCurrent(announced: nil, configured: nil))
        #expect(ViewerController.inputGridIsCurrent(announced: nil, configured: old), "no canvas told yet")
        #expect(ViewerController.inputGridIsCurrent(announced: old, configured: old))
        #expect(!ViewerController.inputGridIsCurrent(announced: old, configured: new), "the reconfigure not yet on main")
        #expect(ViewerController.inputGridIsCurrent(announced: new, configured: new))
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
