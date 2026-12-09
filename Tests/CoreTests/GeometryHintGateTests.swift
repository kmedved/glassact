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

    /// Wave 10B-2: a viewer known to send the hint gets up to 350 ms; below either ceiling the
    /// wait is the same four round trips, and an unknown viewer keeps 30–150 ms.
    @Test func aKnownHintPeerWaitsUpTo350ms() {
        #expect(FastColdConnect.hintWaitUS(smoothedRTTUS: 182_000) == 150_000, "unknown: as before")
        #expect(FastColdConnect.hintWaitUS(smoothedRTTUS: 182_000, knownHintPeer: true) == 350_000)
        #expect(FastColdConnect.hintWaitUS(smoothedRTTUS: 80_000, knownHintPeer: true) == 320_000)
        #expect(FastColdConnect.hintWaitUS(smoothedRTTUS: 20_000, knownHintPeer: true) == 80_000)
        #expect(FastColdConnect.hintWaitUS(smoothedRTTUS: 2_000, knownHintPeer: true) == 30_000)
        #expect(FastColdConnect.hintWaitUS(smoothedRTTUS: nil, knownHintPeer: true) == 100_000)
        #expect(FastColdConnect.hintWaitUS(smoothedRTTUS: 349_000, knownHintPeer: true) == 350_000)
    }

    /// Review fix: a known viewer whose smoothed round trip is at or past the 350 ms ceiling
    /// can't have its hint in by then (it lands ~1 RTT after the invitation), so it waits as an
    /// unknown one would; just under the ceiling it still gets the longer wait.
    @Test func aKnownPeerPastTheLongerCeilingWaitsAsAnUnknownOne() {
        let ceiling = FastColdConnect.knownPeerMaxHintWaitUS
        #expect(FastColdConnect.hintWaitUS(smoothedRTTUS: ceiling - 1, knownHintPeer: true) == ceiling)
        #expect(FastColdConnect.hintWaitUS(smoothedRTTUS: ceiling, knownHintPeer: true)
                == FastColdConnect.maxHintWaitUS)
        #expect(FastColdConnect.hintWaitUS(smoothedRTTUS: 500_000, knownHintPeer: true)
                == FastColdConnect.maxHintWaitUS)
        #expect(FastColdConnect.hintWaitUS(smoothedRTTUS: 5_000_000, knownHintPeer: true)
                == FastColdConnect.hintWaitUS(smoothedRTTUS: 5_000_000))
    }

    /// The live case: a 182 ms round trip, a frame already waiting, the hint back ~190 ms after the
    /// invitation. An unknown viewer's gate has opened by then (the HELLO goes, the hint is late:
    /// `hellos=2`); a known viewer's still holds and takes it.
    @Test func aKnownPeersHintAtA182msRoundTripIsInTime() {
        let rtt: UInt64 = 182_000
        let hintAtUS: UInt64 = 190_000
        var unknown = EarlyGeometryGate(enabled: true)
        unknown.invitationSent(nowUS: 0, waitUS: FastColdConnect.hintWaitUS(smoothedRTTUS: rtt))
        #expect(unknown.admits(width: 2940, height: 1912, nowUS: hintAtUS), "opened at 150 ms")
        unknown.engineMade()
        let unknownTook = unknown.takeHint(nowUS: hintAtUS)
        #expect(!unknownTook, "late: the HELLO is out")

        var known = EarlyGeometryGate(enabled: true)
        known.invitationSent(nowUS: 0, waitUS: FastColdConnect.hintWaitUS(smoothedRTTUS: rtt, knownHintPeer: true))
        #expect(!known.admits(width: 2940, height: 1912, nowUS: hintAtUS), "still holding")
        let knownTook = known.takeHint(nowUS: hintAtUS)
        #expect(knownTook, "in time: one final HELLO")
        #expect(known.admits(width: 2940, height: 1912, nowUS: 350_000) == false, "applying, not timed out")
    }

    // MARK: - Viewers known to send the hint (Wave 10B-2)

    static let viewerA = String(repeating: "ab", count: 32)
    static let viewerB = String(repeating: "cd", count: 32)

    @Test func aViewerIsKnownFromItsLatestHandshake() {
        var peers = EarlyGeometryPeers()
        #expect(!peers.contains(Self.viewerA))
        let added = peers.note(Self.viewerA, sentHint: true, invited: true)
        #expect(added)
        #expect(peers.contains(Self.viewerA))
        #expect(peers.contains(Self.viewerA.uppercased()), "key IDs compare normalized")
        let colons = stride(from: 0, to: 64, by: 2).map { i -> String in
            let a = Self.viewerA.index(Self.viewerA.startIndex, offsetBy: i)
            return String(Self.viewerA[a ... Self.viewerA.index(after: a)])
        }.joined(separator: ":")
        #expect(peers.contains(colons))
        #expect(!peers.contains(Self.viewerB), "another key isn't")
        let again = peers.note(Self.viewerA, sentHint: true, invited: true)
        #expect(!again, "known already: nothing to save")
        let forgotten = peers.note(Self.viewerA, sentHint: false, invited: true)
        #expect(forgotten, "its latest handshake sent none: forgotten")
        #expect(!peers.contains(Self.viewerA))
        let forgottenAgain = peers.note(Self.viewerA, sentHint: false, invited: true)
        #expect(!forgottenAgain)
        let empty = peers.note("", sentHint: true, invited: true)
        #expect(!empty, "no key, no memory")
        let junk = peers.note("not-a-key", sentHint: true, invited: true)
        #expect(!junk)
        #expect(peers.fingerprints.isEmpty)
    }

    /// Review fix: a session the Host didn't invite to send the hint (a warm single-window
    /// reconnect: its engine HELLOed at once, and a single-window viewer answers only an
    /// invitation) says nothing about the viewer, so a known one isn't forgotten; invited and
    /// silent, it is. A hint sent uninvited still makes it known.
    @Test func anUninvitedSessionLeavesTheMemoryAsItIs() {
        var peers = EarlyGeometryPeers()
        peers.note(Self.viewerA, sentHint: true, invited: true)
        let uninvitedSilence = peers.note(Self.viewerA, sentHint: false, invited: false)
        #expect(!uninvitedSilence, "nothing to save")
        #expect(peers.contains(Self.viewerA), "still known: its next cold connect waits up to 350 ms")
        let uninvitedHint = peers.note(Self.viewerB, sentHint: true, invited: false)
        #expect(uninvitedHint && peers.contains(Self.viewerB), "a hint is evidence, invited or not")
        let invitedSilence = peers.note(Self.viewerA, sentHint: false, invited: true)
        #expect(invitedSilence && !peers.contains(Self.viewerA), "invited and silent: forgotten")
    }

    @Test func theMemoryIsBoundedOldestFirst() {
        var peers = EarlyGeometryPeers()
        let keys = (0 ..< EarlyGeometryPeers.capacity + 3).map { String(format: "%064x", $0 + 1) }
        for key in keys { peers.note(key, sentHint: true, invited: true) }
        #expect(peers.fingerprints.count == EarlyGeometryPeers.capacity)
        #expect(!peers.contains(keys[0]) && !peers.contains(keys[2]), "the oldest went")
        #expect(peers.contains(keys[3]) && peers.contains(keys.last!))
        let reloaded = EarlyGeometryPeers(fingerprints: [keys[0], "junk", keys[0].uppercased()] + keys)
        #expect(reloaded.fingerprints == Array(keys.suffix(EarlyGeometryPeers.capacity)),
                "a stored list keeps valid keys, once each, the newest capacity")
    }

    @Test func theMemoryPersistsInTheDefaults() throws {
        let suite = "GeometryHintGateTests.earlyGeometryPeers"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defaults.removePersistentDomain(forName: suite)
        defer { defaults.removePersistentDomain(forName: suite) }
        #expect(EarlyGeometryPeers.load(from: defaults).fingerprints.isEmpty)
        var peers = EarlyGeometryPeers()
        peers.note(Self.viewerA.uppercased(), sentHint: true, invited: true)
        peers.note(Self.viewerB, sentHint: true, invited: false)
        peers.save(to: defaults)
        #expect(defaults.stringArray(forKey: EarlyGeometryPeers.defaultsKey) == [Self.viewerA, Self.viewerB])
        let loaded = EarlyGeometryPeers.load(from: defaults)
        #expect(loaded == peers)
        #expect(loaded.contains(Self.viewerA) && loaded.contains(Self.viewerB))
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

    /// Wave 10B-2: an invited hint's wait, and whether the viewer was known to send one.
    @Test func theStageLineNamesTheHintWait() {
        var stages = ColdConnectStages(startUS: 0)
        stages.earlyGeometry = .used
        stages.hintWaitUS = 350_000
        stages.knownHintPeer = true
        #expect(stages.invitedHint)
        let line = stages.line(runningUS: 500_000, hellos: 1, viewerSentHint: true)
        #expect(line?.hasSuffix(" running_ms=500 hint_wait_ms=350 hint_peer=known") == true)
        #expect(!ColdConnectStages(startUS: 0).invitedHint, "no wait: not invited")
        var unknown = ColdConnectStages(startUS: 0)
        unknown.hintWaitUS = 150_000
        let unknownLine = unknown.line(runningUS: 500_000, hellos: 2, viewerSentHint: true)
        #expect(unknownLine?.hasSuffix(" hint_wait_ms=150 hint_peer=new") == true)
    }

    // MARK: - Toggle

    /// On by default since Wave 9 (live-proven in Build 8), on iOS/iPadOS too since Wave 13A.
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
/// grid it was made for, never by another; Wave 11: the GPU composite's whole ring of three.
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

    /// Wave 11: with the GPU composite the presenter's ring is three surfaces, and all three are
    /// prepared — a presenter given them makes none (no `IOSurfaceCreate` on main at first
    /// picture), and its ring is exactly them. A set prepared for the other kind of presenter is
    /// still taken: the missing surface made, or the first two used.
    @Test func theGPUCompositesRingIsPreparedWhole() {
        let grid = TileGrid(width: 200, height: 130)
        let ring = SurfacePresenter.PreparedSurfaces(grid: grid, gpuComposite: true)
        #expect(ring.surfaces.count == 3)
        for surface in ring.surfaces {
            surface.lock(options: .readOnly, seed: nil)
            let bytes = UnsafeRawBufferPointer(start: surface.baseAddress, count: surface.allocationSize)
            #expect(bytes.allSatisfy { $0 == 0 }, "black, as a fresh surface reads")
            surface.unlock(options: .readOnly, seed: nil)
        }
        let presenter = SurfacePresenter(grid: grid, reusing: ring, gpuComposite: true)
        #expect(presenter.reusedPreparedSurfaces)
        #expect(presenter.madeSurfaces == 0, "every surface the ring uses was prepared")
        // Its first three presents (each surface's first, a full composite) are the prepared three.
        let (viewer, _) = makeRunningViewer(width: 200, height: 130)
        let shown = (0..<3).compactMap { _ in presenter.blit(from: viewer)?.surface }
        #expect(shown.count == 3)
        #expect(Set(shown.map(ObjectIdentifier.init)) == Set(ring.surfaces.map(ObjectIdentifier.init)))

        // The flip pair, prepared for a presenter without the composite: the ring makes its third.
        #expect(SurfacePresenter(grid: grid, reusing: SurfacePresenter.PreparedSurfaces(grid: grid),
                                 gpuComposite: true).madeSurfaces == 1)
        // A ring's three for a flip-pair presenter (the iPad's): it takes two, makes none.
        let pair = SurfacePresenter(grid: grid, reusing: SurfacePresenter.PreparedSurfaces(grid: grid, gpuComposite: true))
        #expect(pair.reusedPreparedSurfaces && pair.madeSurfaces == 0)
        // Nothing prepared: all its own.
        #expect(SurfacePresenter(grid: grid, gpuComposite: true).madeSurfaces == 3)
        #expect(SurfacePresenter(grid: grid).madeSurfaces == 2)
        #expect(SurfacePresenter.surfaceCount(gpuComposite: true) == 3 && SurfacePresenter.surfaceCount(gpuComposite: false) == 2)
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
