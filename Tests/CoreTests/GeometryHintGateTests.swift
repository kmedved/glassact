import Foundation
import IOSurface
import Testing
@testable import GlassActCore
import GlassActTransport
import GlassActWire

/// Wave 8.3 fast cold connect, the Host's parts (DESIGN §4.10): the inbox for control bytes
/// ahead of the first engine, the gate that holds that engine's HELLO, the stage line, and
/// the toggle.
@Suite struct GeometryHintGateTests {
    static let hint = ControlMessage.earlyGeometry(mode: GeometryMode.clientResolution, width: 1920, height: 1080, scale: 2)

    // MARK: - Inbox

    /// A hint split across reads is found once, whole; every byte is kept, in order, for the
    /// engine, which then acts on what else came (a goodbye).
    @Test func theInboxFindsTheHintAndKeepsEveryByte() {
        var inbox = EarlyControlInbox()
        let bytes = Self.hint.encoded() + ControlMessage.viewerBye(reason: ViewerBye.quit).encoded()
            + Self.hint.encoded()
        let r1 = inbox.receive(Data(bytes[0..<3]))
        #expect(r1 == nil)
        let found = inbox.receive(Data(bytes[3...]))
        #expect(found == EarlyGeometryHint(mode: 1, widthPoints: 1920, heightPoints: 1080, scale: 2))
        #expect(inbox.receive(Data(Self.hint.encoded())) == nil, "the first hint is the one")
        let kept = inbox.takeBuffered()
        #expect(kept == bytes + Self.hint.encoded())
        let r2 = inbox.takeBuffered()
        #expect(r2.isEmpty, "once")

        let engine = HostEngine(width: 640, height: 480, transport: CaptureTransport())
        var bye: UInt8?
        engine.onViewerBye = { bye = $0 }
        engine.handleControl(Data(kept), nowUS: 1)
        #expect(bye == ViewerBye.quit)
        #expect(engine.state == .idle)
    }

    /// Past its bound it gives up and drops them, as a host without it always did.
    @Test func theInboxIsBounded() {
        var inbox = EarlyControlInbox()
        let r3 = inbox.receive(Data(repeating: 0x70, count: EarlyControlInbox.maxBytes + 1))
        #expect(r3 == nil)
        #expect(inbox.overflowed)
        #expect(inbox.receive(Data(Self.hint.encoded())) == nil)
        let r4 = inbox.takeBuffered()
        #expect(r4.isEmpty)
    }

    // MARK: - Gate

    /// Off, the first frame makes the engine, as before.
    @Test func anOffGateIsAlwaysOpen() {
        var gate = EarlyGeometryGate(enabled: false)
        #expect(!gate.isHolding)
        #expect(gate.admits(width: 6016, height: 3384, nowUS: 0))
        let r5 = gate.takeHint(nowUS: 0)
        #expect(!r5, "a hint is never taken")
        gate.invitationSent(nowUS: 0, waitUS: 50_000)
        #expect(gate.phase == .open)
    }

    /// Before the invitation the gate holds; after it, until the wait runs out.
    @Test func theWaitStartsWithTheInvitation() {
        var gate = EarlyGeometryGate(enabled: true)
        #expect(!gate.admits(width: 6016, height: 3384, nowUS: 10_000_000), "no invitation yet: hold")
        gate.invitationSent(nowUS: 1_000, waitUS: 50_000)
        gate.invitationSent(nowUS: 40_000, waitUS: 50_000) // once
        #expect(!gate.admits(width: 6016, height: 3384, nowUS: 50_999))
        #expect(gate.admits(width: 6016, height: 3384, nowUS: 51_000))
        gate.engineMade()
        #expect(gate.phase == .done)
        let r6 = gate.takeHint(nowUS: 60_000)
        #expect(!r6, "the HELLO is out: too late")
    }

    /// A taken hint holds the engine while it's applied, then only for a frame of the size it
    /// asked for — a straggler of the old size doesn't make it — until the bound runs out.
    @Test func anAppliedHintWaitsForItsSize() {
        var gate = EarlyGeometryGate(enabled: true)
        gate.invitationSent(nowUS: 0, waitUS: 50_000)
        let r7 = gate.takeHint(nowUS: 10_000)
        #expect(r7)
        let r8 = gate.takeHint(nowUS: 11_000)
        #expect(!r8, "one hint")
        #expect(!gate.admits(width: 6016, height: 3384, nowUS: 400_000), "applying: past the hint wait too")
        gate.applied(width: 3840, height: 2160, nowUS: 400_000)
        #expect(!gate.admits(width: 6016, height: 3384, nowUS: 410_000))
        #expect(gate.admits(width: 3840, height: 2160, nowUS: 410_000))
        #expect(gate.admits(width: 6016, height: 3384, nowUS: 400_000 + EarlyGeometryGate.expectingTimeoutUS))
        // A stalled application gives way too.
        var stalled = EarlyGeometryGate(enabled: true)
        let r9 = stalled.takeHint(nowUS: 0)
        #expect(r9)
        #expect(stalled.admits(width: 1, height: 1, nowUS: EarlyGeometryGate.applyingTimeoutUS))
    }

    /// Released (the hint changed nothing, or wasn't taken): any frame, at once.
    @Test func aReleasedGateOpens() {
        var gate = EarlyGeometryGate(enabled: true)
        gate.invitationSent(nowUS: 0, waitUS: 100_000)
        let r10 = gate.takeHint(nowUS: 5_000)
        #expect(r10)
        gate.release()
        #expect(gate.phase == .open)
        #expect(gate.admits(width: 6016, height: 3384, nowUS: 5_001))
        gate.applied(width: 1, height: 1, nowUS: 6_000)
        #expect(gate.phase == .open, "nothing to apply once open")
    }

    @Test func theHintWaitIsFourRoundTripsBounded() {
        #expect(FastColdConnect.hintWaitUS(smoothedRTTUS: nil) == 100_000)
        #expect(FastColdConnect.hintWaitUS(smoothedRTTUS: 2_000) == 30_000)
        #expect(FastColdConnect.hintWaitUS(smoothedRTTUS: 20_000) == 80_000)
        #expect(FastColdConnect.hintWaitUS(smoothedRTTUS: 300_000) == 150_000)
    }

    @Test func whichHintsStartCapture() {
        func taken(_ mode: UInt8, _ w: Int = 1470, _ h: Int = 956, _ s: Int = 2) -> Bool {
            EarlyGeometryHint(mode: mode, widthPoints: w, heightPoints: h, scale: s).isTaken
        }
        #expect(taken(GeometryMode.clientResolution))
        #expect(taken(GeometryMode.scale))
        #expect(taken(GeometryMode.native, 0, 0, 0))
        #expect(!taken(GeometryMode.none))
        #expect(!taken(GeometryMode.virtualDisplay), "a virtual display is HELLO_OK's")
        #expect(!taken(9))
        #expect(!taken(GeometryMode.clientResolution, 0, 956))
        #expect(!taken(GeometryMode.scale, 1470, 956, 5))
    }

    // MARK: - Stages

    @Test func theStageLineIsLoggedOnce() {
        var stages = ColdConnectStages(startUS: 1_000_000)
        stages.earlyGeometry = .used
        stages.note(\.readyUS, atUS: 1_005_000)
        stages.note(\.readyUS, atUS: 1_900_000) // first wins
        stages.note(\.hintUS, atUS: 1_021_000)
        stages.modeSwitchUS = 343_000
        stages.note(\.captureStartUS, atUS: 1_370_000)
        stages.note(\.firstHelloUS, atUS: 1_460_000)
        let line = stages.line(runningUS: 1_468_000, hellos: 1, viewerSentHint: true)
        #expect(line == "connect stages: hellos=1 early_geometry=used viewer_hint=1 ready_ms=5 hint_ms=21"
                + " mode_switch_ms=343 capture_start_ms=370 hello_ms=460 running_ms=468")
        let r11 = stages.line(runningUS: 2_000_000, hellos: 1, viewerSentHint: true)
        #expect(r11 == nil)

        var old = ColdConnectStages(startUS: 0)
        old.priorHellos = 1
        old.modeSwitchSkipped = true
        let r12 = old.line(runningUS: 900_000, hellos: 1, viewerSentHint: false)
        #expect(r12
                == "connect stages: hellos=2 early_geometry=off viewer_hint=0 ready_ms=- hint_ms=-"
                + " mode_switch_ms=skipped capture_start_ms=- hello_ms=- running_ms=900")
    }

    // MARK: - Toggle

    /// On by default since Wave 9 (live-proven in Build 8).
    @Test func theToggleIsOnByDefaultAndLoggedOnBothSides() {
        let toggle = RuntimeToggle.fastColdConnect
        #expect(toggle.defaultsKey == "glassact.transport.fastColdConnect")
        #expect(toggle.environmentVariable == "GLASSACT_FAST_COLD_CONNECT")
        #expect(toggle.defaultOn)
        #expect(RuntimeToggle.hostExperiments.contains(toggle))
        #expect(RuntimeToggle.viewerExperiments.contains(toggle))
    }
}

/// Wave 8.3: the Viewer's flip pair made during the handshake, taken by the presenter of the
/// grid it was made for, never by another.
@Suite struct SurfacePresenterPreparedTests {
    @Test func aMatchingPairIsTakenAndPresents() {
        let grid = TileGrid(width: 200, height: 130)
        let prepared = SurfacePresenter.PreparedSurfaces(grid: grid)
        for surface in prepared.surfaces {
            surface.lock(options: .readOnly, seed: nil)
            let bytes = UnsafeRawBufferPointer(start: surface.baseAddress, count: surface.allocationSize)
            #expect(bytes.allSatisfy { $0 == 0 }, "black, as a fresh surface reads")
            surface.unlock(options: .readOnly, seed: nil)
        }
        let presenter = SurfacePresenter(grid: grid, reusing: prepared)
        #expect(presenter.reusedPreparedSurfaces)

        // It presents what the canvas holds, as a presenter with its own surfaces does.
        let (viewer, _) = makeRunningViewer(width: 200, height: 130)
        let frame = presenter.blit(from: viewer)
        #expect(frame != nil)
        #expect(frame.map { $0.surface === prepared.surfaces[0] || $0.surface === prepared.surfaces[1] } == true)
    }

    @Test func anotherSizeMakesItsOwn() {
        let prepared = SurfacePresenter.PreparedSurfaces(grid: TileGrid(width: 3024, height: 1964))
        let presenter = SurfacePresenter(grid: TileGrid(width: 2880, height: 1800), reusing: prepared)
        #expect(!presenter.reusedPreparedSurfaces)
        #expect(!SurfacePresenter(grid: TileGrid(width: 64, height: 64)).reusedPreparedSurfaces)
        #expect(prepared.matches(TileGrid(width: 3024, height: 1964)))
        #expect(!prepared.matches(TileGrid(width: 3024, height: 1962)))
    }
}
