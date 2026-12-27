public import CoreMedia
import Foundation
public import ScreenCaptureKit
import os

/// `CaptureBackend` over ScreenCaptureKit (§4.1).
public struct ScreenCaptureKitBackend: CaptureBackend {
    /// Every stream's sample handler queue.
    private let queue = DispatchQueue(label: "glassact.host.capture", qos: .userInteractive)
    private let onStatus: @Sendable (String) -> Void

    /// `onStatus`: log lines, any thread.
    public init(onStatus: @escaping @Sendable (String) -> Void = { _ in }) {
        self.onStatus = onStatus
    }

    public func content(for target: CaptureTarget) async throws -> CaptureContent<SCContentFilter> {
        try await content(for: target, excludingWindows: [])
    }

    public func content(for target: CaptureTarget, excludingWindows windowIDs: Set<CGWindowID>) async throws
        -> CaptureContent<SCContentFilter> {
        let content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: false)
        switch target {
        case let .window(windowID):
            guard let window = content.windows.first(where: { $0.windowID == CGWindowID(windowID) }) else {
                throw CaptureError.windowClosed
            }
            return CaptureContent(filter: SCContentFilter(desktopIndependentWindow: window), displayID: nil)
        case let .display(wanted):
            guard let display = CaptureTarget.pick(content.displays, wanted: wanted, id: \.displayID)
            else { throw CaptureError.noDisplay }
            let excluded = windowIDs.isEmpty ? [] : content.windows.filter { windowIDs.contains($0.windowID) }
            return CaptureContent(filter: SCContentFilter(display: display, excludingWindows: excluded),
                                  displayID: display.displayID)
        }
    }

    public func makeStream(filter: SCContentFilter, settings: CaptureSettings, frames: LatestFrameSlot.Source,
                           onFrame: @escaping @Sendable () -> Void,
                           onStop: @escaping @Sendable (CaptureStop) -> Void) throws -> SCKCaptureStream {
        try SCKCaptureStream(filter: filter, settings: settings, queue: queue,
                             frames: frames, onFrame: onFrame, onStop: onStop, onStatus: onStatus)
    }

    public func makeStream(filter: SCContentFilter, settings: CaptureSettings, frames: LatestFrameSlot,
                           onFrame: @escaping @Sendable () -> Void,
                           onStop: @escaping @Sendable (CaptureStop) -> Void) throws -> SCKCaptureStream {
        try makeStream(filter: filter, settings: settings, frames: frames.nextSource(),
                       onFrame: onFrame, onStop: onStop)
    }

    public func screenRecordingAllowed() -> Bool { CGPreflightScreenCaptureAccess() }

    public func update(_ stream: SCKCaptureStream, filter: SCContentFilter) async -> Bool {
        await stream.update(filter: filter)
    }
}

/// One `SCStream`.
///
/// `@unchecked Sendable`: it's driven from main-actor tasks, and the output
/// callback touches only `Output`.
public final class SCKCaptureStream: CaptureStream, @unchecked Sendable {
    private let stream: SCStream
    /// The stream's output and delegate. Its own object, holding nothing
    /// that holds the stream: a superseded stream that never started is
    /// simply released.
    private let output: Output
    /// `updateConfiguration` REPLACES the configuration, so changes mutate
    /// this original: a fresh SCStreamConfiguration would reset dimensions
    /// and pixel format to defaults and break capture.
    private let configuration = SCStreamConfiguration()
    private let onStatus: @Sendable (String) -> Void
    /// The newest `apply`, and whether the stream was stopped: what a failed update's retry checks.
    private let updates = OSAllocatedUnfairLock(initialState: (latest: 0, stopped: false))

    init(filter: SCContentFilter, settings: CaptureSettings, queue: DispatchQueue, frames: LatestFrameSlot.Source,
         onFrame: @escaping @Sendable () -> Void, onStop: @escaping @Sendable (CaptureStop) -> Void,
         onStatus: @escaping @Sendable (String) -> Void) throws {
        configuration.pixelFormat = kCVPixelFormatType_32BGRA
        configuration.colorSpaceName = CGColorSpace.sRGB
        configuration.queueDepth = 3
        Self.configure(configuration, settings)
        self.onStatus = onStatus
        output = Output(frames: frames, onFrame: onFrame, onStop: { [updates] why in
            updates.withLock { $0.stopped = true }
            onStop(why)
        })
        // SCStream copies the configuration here: it must be complete first.
        stream = SCStream(filter: filter, configuration: configuration, delegate: output)
        try stream.addStreamOutput(output, type: .screen, sampleHandlerQueue: queue)
    }

    private static func configure(_ configuration: SCStreamConfiguration, _ settings: CaptureSettings) {
        configuration.width = settings.width
        configuration.height = settings.height
        configuration.minimumFrameInterval = minimumFrameInterval(framesPerSecond: settings.framesPerSecond)
        configuration.showsCursor = settings.showsCursor
    }

    /// Off with `GLASSACT_SCK_BEAT_FIX=0`, for an A/B.
    private static let beatFix = ProcessInfo.processInfo.environment["GLASSACT_SCK_BEAT_FIX"] != "0"

    /// From 30 fps up, 0.9 of a frame: at exactly one, a refresh that comes a hair early is
    /// dropped as too soon, and the two clocks beat (2–4 of 60 frames lost a second). The
    /// display's own rate still bounds what arrives. Slower rates (1 fps, occluded) are exact.
    static func minimumFrameInterval(framesPerSecond fps: Int, beatFix: Bool = beatFix) -> CMTime {
        beatFix && fps >= 30 ? CMTime(value: 9, timescale: Int32(clamping: fps * 10))
            : CMTime(value: 1, timescale: Int32(clamping: fps))
    }

    public func start() async throws {
        try await stream.startCapture()
    }

    public func stop() async {
        updates.withLock { $0.stopped = true }
        try? await stream.stopCapture()
    }

    /// The running stream shows `filter` from now on (`updateContentFilter`):
    /// the same configuration, no restart. False if the system refused it.
    func update(filter: SCContentFilter) async -> Bool {
        do {
            try await stream.updateContentFilter(filter)
            return true
        } catch {
            return false
        }
    }

    /// Main thread. The change lands in `configuration` now, in call
    /// order, and every update sends that one object: updates that finish
    /// out of order still leave the stream at the latest settings. One that
    /// fails is reported and tried once more, unless the stream stopped or a
    /// newer update (which carries these settings too) went meanwhile.
    public func apply(_ settings: CaptureSettings) {
        Self.configure(configuration, settings)
        let id = updates.withLock { $0.latest += 1; return $0.latest }
        Task {
            guard let error = await send(id) else { return }
            onStatus("capture settings update failed: \(error) — retrying")
            try? await Task.sleep(for: .milliseconds(100))
            guard let error = await send(id) else { return }
            onStatus("capture settings update failed again: \(error)")
        }
    }

    /// Update `id`'s failure, nil once it's in (or no longer matters).
    private func send(_ id: Int) async -> String? {
        func isCurrent() -> Bool { updates.withLock { $0.latest == id && !$0.stopped } }
        guard isCurrent() else { return nil }
        do {
            try await stream.updateConfiguration(configuration)
            return nil
        } catch {
            return isCurrent() ? error.localizedDescription : nil
        }
    }

    public var isStalled: Bool {
        // Earlier systems have no `isCapturing`; there a silent stop shows
        // only as a frozen picture.
        guard #available(macOS 27, *) else { return false }
        return !stream.isCapturing
    }

    private final class Output: NSObject, SCStreamOutput, SCStreamDelegate, @unchecked Sendable {
        private let frames: LatestFrameSlot.Source
        private let onFrame: @Sendable () -> Void
        private let onStop: @Sendable (CaptureStop) -> Void

        init(frames: LatestFrameSlot.Source, onFrame: @escaping @Sendable () -> Void,
             onStop: @escaping @Sendable (CaptureStop) -> Void) {
            self.frames = frames
            self.onFrame = onFrame
            self.onStop = onStop
        }

        // The capture queue → latest slot → the consumer.
        func stream(_ stream: SCStream, didOutputSampleBuffer sampleBuffer: CMSampleBuffer,
                    of type: SCStreamOutputType) {
            guard type == .screen, sampleBuffer.isValid,
                  let attachments = FrameInfo.attachments(of: sampleBuffer),
                  FrameInfo.isComplete(attachments), frames.publish(sampleBuffer) else { return }
            onFrame()
        }

        func stream(_ stream: SCStream, didStopWithError error: any Error) {
            let ns = error as NSError
            if ns.domain == SCStreamErrorDomain && ns.code == SCStreamError.Code.userStopped.rawValue {
                onStop(.userStopped)
            } else {
                onStop(.system("\(error.localizedDescription) (\(ns.domain) \(ns.code))"))
            }
        }
    }
}
