public import CoreGraphics
public import Foundation

/// What `ScreenCapture` drives (§4.1): finding content to capture, and
/// streams of it. `ScreenCaptureKitBackend` is the real one; tests use a
/// fake, which is how the capture lifecycle (restarts, recovery, the
/// system stopping a stream) gets `swift test` coverage.
///
/// Calls arrive on the main thread, or in main-actor tasks.
public protocol CaptureBackend: Sendable {
    /// What a stream captures (`SCContentFilter`).
    associatedtype Filter
    associatedtype Stream: CaptureStream

    /// The content `target` names, now: the window if it still exists, else
    /// the display. Never another display in its place (`CaptureTarget.pick`):
    /// throws `CaptureError.windowClosed` or `.noDisplay` when it's gone.
    func content(for target: CaptureTarget) async throws -> CaptureContent<Filter>

    /// darko-display (DESIGN §15): `content(for:)`, a display's filter
    /// leaving out the windows among `windowIDs` that the system lists, so
    /// a stream rebuilt from it (recovery) never shows them, not even for
    /// its first frames. A window's filter shows that window alone. The
    /// default leaves nothing out (`content(for:)`).
    func content(for target: CaptureTarget, excludingWindows windowIDs: Set<CGWindowID>) async throws
        -> CaptureContent<Filter>

    /// A stream of `filter`, not yet started. Each frame goes into `frames`
    /// and is then announced with `onFrame` (on the capture queue);
    /// `onStop` reports the system stopping the stream (any thread).
    func makeStream(filter: Filter, settings: CaptureSettings, frames: LatestFrameSlot.Source,
                    onFrame: @escaping @Sendable () -> Void,
                    onStop: @escaping @Sendable (CaptureStop) -> Void) throws -> Stream

    /// Whether Screen Recording is still granted. A revoked grant is the
    /// one failure retrying can't fix.
    func screenRecordingAllowed() -> Bool

    /// darko-display (DESIGN §15): `stream`, running, shows `filter` from
    /// now on, in place: the same size and settings, no new stream. False
    /// when the backend can't or the system refused, the stream unchanged;
    /// the default can't (`ScreenCapture.update(filter:)`'s caller then
    /// restarts at the same size).
    func update(_ stream: Stream, filter: Filter) async -> Bool
}

extension CaptureBackend {
    public func update(_ stream: Stream, filter: Filter) async -> Bool { false }

    public func content(for target: CaptureTarget, excludingWindows windowIDs: Set<CGWindowID>) async throws
        -> CaptureContent<Filter> {
        try await content(for: target)
    }
}

/// One capture stream. Main-thread calls, or main-actor tasks.
public protocol CaptureStream: AnyObject, Sendable {
    func start() async throws
    func stop() async
    /// Main thread. Applies new settings to the running stream; calls take
    /// effect in the order they're made.
    func apply(_ settings: CaptureSettings)
    /// The stream stopped without telling its delegate (only macOS 27 can
    /// tell; earlier systems always say false).
    var isStalled: Bool { get }
}

/// What a capture should show; recovery asks again on every attempt, so a
/// change of display or window between attempts is followed.
public enum CaptureTarget: Equatable, Sendable {
    case display(CGDirectDisplayID)
    /// A single window (§4.10), by window ID.
    case window(UInt32)

    /// The display to capture among `displays` (as `id` names them): `wanted`, or none.
    /// Never "the first listed" in its place: a display nobody chose to share, a second
    /// screen with something private on it, say, would go to the viewer. With none,
    /// capture waits for `wanted` (asleep, or a KVM switched away) as it does with no
    /// display at all.
    public static func pick<D>(_ displays: [D], wanted: CGDirectDisplayID,
                               id: (D) -> CGDirectDisplayID) -> D? {
        displays.first { id($0) == wanted }
    }
}

public struct CaptureContent<Filter> {
    public let filter: Filter
    /// The display `filter` shows; nil for a window.
    public let displayID: CGDirectDisplayID?

    public init(filter: Filter, displayID: CGDirectDisplayID?) {
        self.filter = filter
        self.displayID = displayID
    }
}

extension CaptureContent: Sendable where Filter: Sendable {}

public enum CaptureError: Error, Equatable {
    /// No display to capture: asleep, or every display gone.
    case noDisplay
    /// The shared window was closed, or its app quit.
    case windowClosed
}

extension CaptureError: LocalizedError {
    public var errorDescription: String? {
        switch self {
        case .noDisplay: "no display available"
        case .windowClosed: "the shared window is gone"
        }
    }
}

/// Why the system stopped a stream.
public enum CaptureStop: Sendable {
    /// Someone ended the share from the menu-bar screen-recording control.
    case userStopped
    /// Anything else: display sleep or disconnect, the lock screen, a window
    /// gone. The description is the system's.
    case system(String)
}

/// A stream's output (§4.1): BGRA, sRGB, `queueDepth` 3.
public struct CaptureSettings: Equatable, Sendable {
    public var width: Int
    public var height: Int
    /// `CaptureRate`'s, or 1 while the viewer is occluded (§4.9 pause hint).
    public var framesPerSecond: Int
    /// The pointer drawn into the pixels: true until the cursor cap is
    /// active (CURSOR_POS/IMAGE instead).
    public var showsCursor: Bool

    public init(width: Int, height: Int, framesPerSecond: Int = 60, showsCursor: Bool = true) {
        self.width = width
        self.height = height
        self.framesPerSecond = framesPerSecond
        self.showsCursor = showsCursor
    }
}

/// How fast capture runs while the viewer watches: 60 fps. The display's own
/// rate is another matter: a virtual display runs at 120 Hz, so what a 60 fps
/// capture picks up was drawn sooner.
public enum CaptureRate {
    public static let standard = 60
    /// While the viewer is occluded (§4.9 pause hint).
    public static let occluded = 1
    /// The widest capture that may run at 120 fps: 4K and up stay at 60,
    /// which is what ScreenCaptureKit and VideoToolbox keep up with.
    public static let widestFast = 3072

    /// `GLASSACT_CAPTURE_FPS`, for an A/B: 120, or 60 with it unset or
    /// anything else.
    public static let requested = requested(from: ProcessInfo.processInfo.environment["GLASSACT_CAPTURE_FPS"])

    static func requested(from value: String?) -> Int { value == "120" ? 120 : standard }

    /// The rate for a capture `width` pixels wide.
    public static func framesPerSecond(width: Int, requested: Int = requested) -> Int {
        width <= widestFast ? requested : standard
    }
}
