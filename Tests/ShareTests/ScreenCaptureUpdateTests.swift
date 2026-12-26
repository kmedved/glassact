import Testing
import GlassActShare

/// `ScreenCapture.update(filter:)` (darko-display, DESIGN §15): the running
/// stream takes a new filter in place, or the caller learns it must restart.
@MainActor @Suite struct ScreenCaptureUpdateTests {
    @Test func aLiveUpdateSwapsTheRunningStreamsFilterInPlace() async {
        let rig = await Rig().started()
        rig.backend.liveUpdates = true
        #expect(await rig.capture.update(filter: "display 1 without 9"))
        #expect(rig.backend.streams.count == 1, "no new stream")
        #expect(rig.backend.streams[0].updatedFilters == ["display 1 without 9"])
        #expect(rig.backend.log == ["start 0", "update 0"])
        #expect(rig.capture.isCapturing && rig.events == ["started 200×100"])
        await rig.finish()
    }

    /// A backend that can't: false, the stream untouched, and the caller's
    /// fallback restart at the same size takes the filter.
    @Test func aBackendThatCantLeavesTheStreamForARestart() async {
        let rig = await Rig().started()
        #expect(await rig.capture.update(filter: "display 1 without 9") == false)
        #expect(rig.backend.log == ["start 0", "update 0"])
        #expect(rig.backend.running.map(\.index) == [0])
        #expect(rig.capture.restart(filter: "display 1 without 9", width: 200, height: 100))
        await rig.settle()
        #expect(rig.backend.running.map(\.filter) == ["display 1 without 9"])
        #expect(rig.backend.streams[1].settings == CaptureSettings(width: 200, height: 100))
        await rig.finish()
    }

    /// The protocol's default (a backend without the call) can't.
    @Test func theDefaultCantUpdate() async {
        let fake = FakeBackend()
        let capture = ScreenCapture(backend: DefaultUpdateBackend(fake: fake), frames: LatestFrameSlot(), onFrame: {})
        capture.start(filter: "display 1", settings: CaptureSettings(width: 200, height: 100))
        for _ in 0..<200 { await Task.yield() }
        #expect(capture.isCapturing)
        #expect(await capture.update(filter: "display 1 without 9") == false)
        #expect(fake.log == ["start 0"], "the fake's own update is never reached")
        capture.stop()
        for _ in 0..<200 { await Task.yield() }
    }

    /// No running stream (starting, stopped, recovering): false, the backend never asked.
    @Test func noRunningStreamNoUpdate() async {
        let rig = Rig()
        rig.backend.liveUpdates = true
        rig.backend.holdStarts = true
        _ = await rig.started()
        #expect(await rig.capture.update(filter: "x") == false, "still starting")
        rig.backend.releaseStarts()
        await rig.settle()
        rig.backend.holdStarts = true
        rig.backend.streams[0].systemStops(.system("display asleep"))
        await rig.settle()
        #expect(!rig.capture.isCapturing)
        #expect(await rig.capture.update(filter: "x") == false, "recovering")
        rig.capture.stop()
        #expect(await rig.capture.update(filter: "x") == false, "stopped")
        #expect(!rig.backend.log.contains { $0.hasPrefix("update") })
        await rig.finish()
    }

    /// Capture stopped while the update is under way: false, even though
    /// the backend took it, so nothing is confirmed against a capture
    /// that's gone; and once stopped, no update reaches the backend.
    @Test func aStreamStoppedMidUpdateAnswersFalse() async {
        let rig = await Rig().started()
        rig.backend.liveUpdates = true
        rig.backend.holdUpdates = true
        let pending = Task { await rig.capture.update(filter: "display 1 without 9") }
        await rig.settle()
        #expect(rig.backend.log.last == "update 0")
        rig.capture.stop()
        await rig.settle()
        rig.backend.releaseUpdates()
        #expect(await pending.value == false)
        #expect(rig.backend.streams[0].updatedFilters == ["display 1 without 9"], "the backend did take it")
        #expect(!rig.capture.isCapturing && rig.backend.running.isEmpty)
        #expect(await rig.capture.update(filter: "display 1 without 9") == false, "stopped")
        #expect(rig.backend.log.filter { $0.hasPrefix("update") }.count == 1)
        await rig.finish()
    }

    /// A restart while the update is under way replaces the stream it
    /// updated: false, so the caller restarts with its filter.
    @Test func aStreamReplacedMidUpdateAnswersFalse() async {
        let rig = await Rig().started()
        rig.backend.liveUpdates = true
        rig.backend.holdUpdates = true
        let pending = Task { await rig.capture.update(filter: "display 1 without 9") }
        await rig.settle()
        #expect(rig.backend.log.last == "update 0")
        rig.capture.restart(filter: "display 1", width: 100, height: 50)
        await rig.settle()
        rig.backend.releaseUpdates()
        #expect(await pending.value == false)
        #expect(rig.backend.running.map(\.index) == [1])
        await rig.finish()
    }
}

/// A backend without `update(_:filter:)`: the protocol's default answers.
private struct DefaultUpdateBackend: CaptureBackend {
    let fake: FakeBackend

    func content(for target: CaptureTarget) async throws -> CaptureContent<String> {
        try await fake.content(for: target)
    }

    func makeStream(filter: String, settings: CaptureSettings, frames: LatestFrameSlot.Source,
                    onFrame: @escaping @Sendable () -> Void,
                    onStop: @escaping @Sendable (CaptureStop) -> Void) throws -> FakeStream {
        try fake.makeStream(filter: filter, settings: settings, frames: frames, onFrame: onFrame, onStop: onStop)
    }

    func screenRecordingAllowed() -> Bool { fake.screenRecordingAllowed() }
}
