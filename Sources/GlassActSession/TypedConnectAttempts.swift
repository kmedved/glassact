/// The connect window's Connects, as a fork's extension may take one over and dial later
/// (the Viewer's `ViewerExtension.connectTyped`, DESIGN §15; darko-display Wave 10B-2 review).
/// Each Connect is an attempt with its own token. A newer Connect (whatever it dials: a raw
/// address, a custom port), Cancel or the session's end invalidates it, so a probe begun for an
/// older Connect never dials. While an extension probes for the latest one it is `probing`: the
/// connect window shows it connecting, with Cancel. Main thread (the app delegate's); a value
/// type, so every transition is under `swift test` while the app stays wiring.
public struct TypedConnectAttempts: Equatable, Sendable {
    /// One Connect's token, handed to the extension inside its request.
    public struct Token: Hashable, Sendable {
        let id: UInt64
    }

    private enum State: Equatable, Sendable {
        /// No attempt open (none yet, or the last finished, was cancelled or superseded).
        case none
        /// Begun: the extensions are being asked.
        case asking
        /// An extension took it over and hasn't finished.
        case probing
    }

    private var lastID: UInt64 = 0
    private var state = State.none

    public init() {}

    /// A Connect was pressed: its token. Every earlier one is invalid from now on.
    public mutating func begin() -> Token {
        lastID &+= 1
        state = .asking
        return Token(id: lastID)
    }

    /// Whether `token`'s Connect is still the one to dial for (not finished, superseded or
    /// cancelled).
    public func isCurrent(_ token: Token) -> Bool {
        token.id == lastID && state != .none
    }

    /// An extension took `token`'s Connect over and returned without finishing it: true when
    /// it's now `probing` (the window shows it connecting, with Cancel); false when it already
    /// finished (it dialed at once) or isn't current.
    public mutating func takenOver(_ token: Token) -> Bool {
        guard token.id == lastID, state == .asking else { return false }
        state = .probing
        return true
    }

    /// `token`'s Connect is over and whoever finishes it may dial now: true while it was
    /// current (once only); false when a newer Connect or Cancel came first, so nothing may be
    /// dialed for it.
    public mutating func finish(_ token: Token) -> Bool {
        guard isCurrent(token) else { return false }
        state = .none
        return true
    }

    /// Cancel, or the session's end: no attempt is current any more.
    public mutating func cancel() {
        state = .none
    }

    /// An extension is probing for the latest Connect.
    public var probing: Bool { state == .probing }
}
