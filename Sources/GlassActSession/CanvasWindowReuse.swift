public import CoreGraphics

/// The Mac Viewer keeps one session window across sessions (Wave 10C): made
/// once, deferred, and ordered out between sessions rather than closed and
/// made again at every connect, which held the main thread for ~450 ms while
/// the first picture waited. These are that window's decisions, pure so they
/// are tested here; the app applies them to its `NSWindow`.
public enum CanvasWindowReuse {
    /// Whether the session window can be ordered out now and shown again for
    /// the next session. Not in full screen, nor on its way in or out of it:
    /// ordered out there, it would come back in a full-screen Space of its own
    /// (or mid-animation). Such a window closes as usual, and the next session
    /// makes a fresh one.
    public static func shouldReuseCanvas(fullScreen: Bool, inTransition: Bool) -> Bool {
        !fullScreen && !inTransition
    }

    /// What the session window's close button does.
    public enum CloseAction: Equatable, Sendable {
        /// Not the session window: it closes as usual.
        case close
        /// The session window, windowed: refuse the close; end the session
        /// (which shows the connect window, then orders this one out for the
        /// next session). `endHostWindow`: a shared window's session first
        /// tells the host to stop sharing it.
        case keepForNextSession(endHostWindow: Bool)
        /// The session window in full screen or its transition: it closes as
        /// usual, and its closing ends the session.
        case closeAndEndSession(endHostWindow: Bool)
    }

    /// `sharedWindowID`: the host window a single-window session shares (0:
    /// none, a whole display).
    public static func closeAction(isCanvas: Bool, fullScreen: Bool, inTransition: Bool,
                                   sharedWindowID: UInt32) -> CloseAction {
        guard isCanvas else { return .close }
        let endHostWindow = sharedWindowID != 0
        return shouldReuseCanvas(fullScreen: fullScreen, inTransition: inTransition)
            ? .keepForNextSession(endHostWindow: endHostWindow)
            : .closeAndEndSession(endHostWindow: endHostWindow)
    }

    /// One step of taking the session window down, in order.
    public enum TeardownStep: Equatable, Sendable {
        /// Stop the display link, so no blit lands after the clear.
        case stopPresenting
        /// Clear the content and cursor layers (the cursor hidden), the notice
        /// and the status pill: the window keeps no frame of this session to
        /// show for an instant when the next one orders it in.
        case clearPicture
        /// Show the connect window, before the session window goes: the app is
        /// never without a visible window, which would quit it
        /// (`applicationShouldTerminateAfterLastWindowClosed`).
        case showConnectWindow
        /// Hide the window, kept for the next session, and let go of its
        /// content (the session's canvas view, and through it the session).
        case orderOut
        /// Close it (full screen or its transition): the next session makes a
        /// fresh one.
        case close
    }

    /// The steps that take the session window down. `alreadyClosing`: it is
    /// closing on its own (its close button in full screen), so it is neither
    /// closed again nor kept. `showConnect`: the Viewer goes back to its
    /// connect window (the session ended), rather than straight into another
    /// session window. A window that closes always has the connect window
    /// shown first: closing the last visible window would quit the app.
    public static func teardownSteps(fullScreen: Bool, inTransition: Bool, alreadyClosing: Bool,
                                     showConnect: Bool) -> [TeardownStep] {
        var steps: [TeardownStep] = [.stopPresenting, .clearPicture]
        let keep = !alreadyClosing && shouldReuseCanvas(fullScreen: fullScreen, inTransition: inTransition)
        if showConnect || !keep { steps.append(.showConnectWindow) }
        if alreadyClosing { return steps }
        steps.append(keep ? .orderOut : .close)
        return steps
    }

    /// Whether the window, once taken down with `steps`, is kept for the next session.
    public static func keepsWindow(_ steps: [TeardownStep]) -> Bool { steps.contains(.orderOut) }

    /// What the session window's green button does, set as each session
    /// opens it (a kept window carries the last session's otherwise).
    public enum FullScreenRole: Equatable, Sendable {
        /// Full screen of its own (`NSWindow.CollectionBehavior.fullScreenPrimary`):
        /// a whole display's session.
        case primary
        /// None (`.fullScreenNone`): a shared window's session, whose green
        /// button zooms, which drives the host window to full screen instead
        /// (`windowShouldZoom`). A local full-screen transform over the live
        /// present layer crashes AppKit's animation machinery.
        case none
    }

    /// The session window's full-screen role for a session showing one shared
    /// window (`sharedWindow`) or a whole display.
    public static func fullScreenRole(sharedWindow: Bool) -> FullScreenRole {
        sharedWindow ? .none : .primary
    }

    /// A window's resize limits.
    public struct Limits: Equatable, Sendable {
        public var resizeIncrements: CGSize
        public var contentMinSize: CGSize
        public var contentMaxSize: CGSize

        public init(resizeIncrements: CGSize, contentMinSize: CGSize, contentMaxSize: CGSize) {
            self.resizeIncrements = resizeIncrements
            self.contentMinSize = contentMinSize
            self.contentMaxSize = contentMaxSize
        }

        public static let unlimitedSize = CGSize(width: CGFloat.greatestFiniteMagnitude,
                                                 height: CGFloat.greatestFiniteMagnitude)

        /// A fresh window's: no aspect lock (whole-point increments clear
        /// one), no minimum and no maximum. A reused window goes back to these
        /// before the next session's mode sets its own aspect, minimum or
        /// maximum, so nothing of the last session's limits carries over.
        public static let fresh = Limits(resizeIncrements: CGSize(width: 1, height: 1), contentMinSize: .zero,
                                         contentMaxSize: unlimitedSize)
    }
}
