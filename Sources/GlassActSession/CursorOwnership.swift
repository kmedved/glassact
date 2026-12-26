public import CoreGraphics

/// Whose pointer the picture shows (§5): this Viewer's own mouse, or the Host's. Main thread.
///
/// The Host reports its pointer (CURSOR_POS) wherever it goes, and most of what it reports is this
/// Viewer's own motion coming back a round trip later. So the canvas notes where it sent the pointer
/// (`sent`): a report of one of those places is that echo, and the person's mouse stays the pointer.
/// A report of anywhere else is someone at the Host, or an agent, moving it: the Host's pointer is
/// drawn, until the person next moves their mouse.
public struct CursorOwnership: Sendable {
    public enum Owner: Sendable, Equatable { case local, remote }

    /// How long a place sent stays an echo's (on top of the path's round trip). The last one always is.
    static let echoWindowUS: UInt64 = 500_000
    /// Canvas pixels an echo may be off by: the Host maps to its display's points and back.
    static let tolerance = 4
    /// 500 ms of moves at 1000 Hz (`MoveCap` off).
    static let capacity = 512

    private struct Sent { var x: Int, y: Int, atUS: UInt64 }

    public private(set) var owner = Owner.remote
    /// The Host hid its pointer (typing does), and the person hasn't moved the mouse since.
    public private(set) var hostHidden = false
    /// The mouse moved while the Host's pointer was hidden: shown from here on, ahead of its report.
    private var revealedUS: UInt64?
    /// The Host kept its pointer hidden through such a move (a full-screen video): only its word shows it.
    private var staysHidden = false
    private var ring: [Sent] = []
    private var newest = -1
    private var lastReport: (x: Int, y: Int, visible: Bool)?

    public init() { ring.reserveCapacity(Self.capacity) }

    /// The person's mouse moved over the picture (or clicked there).
    public mutating func localMoved(nowUS: UInt64) {
        owner = .local
        if hostHidden, !staysHidden {
            hostHidden = false
            revealedUS = nowUS
        }
    }

    /// Their pointer's place went to the Host.
    public mutating func sent(x: Int, y: Int, nowUS: UInt64) {
        newest = (newest + 1) % Self.capacity
        let entry = Sent(x: x, y: y, atUS: nowUS)
        if ring.count < Self.capacity { ring.append(entry) } else { ring[newest] = entry }
    }

    /// Their pointer left the picture (or the window its focus): nothing is drawn there until the Host
    /// moves its own. What's still to come back stays an echo.
    public mutating func left() { owner = .local }

    /// The Host's pointer, as last reported. Returns true for a move made by the Host itself.
    @discardableResult
    public mutating func hostReported(x: Int, y: Int, visible: Bool, nowUS: UInt64, rttUS: UInt64 = 0) -> Bool {
        if let last = lastReport, last == (x, y, visible) { return false }
        let moved = lastReport.map { $0.x != x || $0.y != y } ?? true
        lastReport = (x, y, visible)
        let echo = echoed(x, y, nowUS: nowUS, windowUS: Self.echoWindowUS + rttUS)
        let remoteMove = moved && echo == nil
        if remoteMove { owner = .remote }
        if visible {
            (hostHidden, staysHidden, revealedUS) = (false, false, nil)
        } else if let revealedUS {
            // (an older report left the Host before the move that showed the pointer reached it)
            if let echo, echo.atUS >= revealedUS { (hostHidden, staysHidden) = (true, true) }
        } else {
            hostHidden = true
        }
        return remoteMove
    }

    /// The canvas went from one size to another (auto-scale): the places sent are the new one's now.
    public mutating func rescale(from old: (width: Int, height: Int), to new: (width: Int, height: Int)) {
        guard old.width > 0, old.height > 0, old != new else { return }
        for i in ring.indices {
            ring[i].x = ring[i].x * new.width / old.width
            ring[i].y = ring[i].y * new.height / old.height
        }
    }

    private func echoed(_ x: Int, _ y: Int, nowUS: UInt64, windowUS: UInt64) -> Sent? {
        for age in 0..<ring.count {
            let entry = ring[(newest - age + ring.count) % ring.count]
            if age > 0, nowUS > entry.atUS, nowUS - entry.atUS > windowUS { return nil }
            if abs(entry.x - x) <= Self.tolerance, abs(entry.y - y) <= Self.tolerance { return entry }
        }
        return nil
    }

    // MARK: - What to show

    /// One pointer at a time: the Mac's own over the picture, or the Host's drawn into it.
    public struct Presentation: Sendable, Equatable {
        public enum Native: Sendable, Equatable {
            case arrow
            /// The Host's shape.
            case host
            case blank
        }
        /// The Mac's own pointer, inside the picture (outside it's AppKit's).
        public var native: Native
        /// Draw the Host's pointer where the Host has it.
        public var drawsHost: Bool
    }

    /// `cursorMetadata` false: the Host's pointer is in the pixels (`--burned-cursor`). `paused`: input
    /// goes nowhere for now.
    public func presentation(cursorMetadata: Bool, viewOnly: Bool, paused: Bool) -> Presentation {
        if paused { return Presentation(native: .arrow, drawsHost: false) }
        if viewOnly { return Presentation(native: .arrow, drawsHost: cursorMetadata) }
        guard cursorMetadata else { return Presentation(native: .blank, drawsHost: false) }
        return switch owner {
        case .local: Presentation(native: hostHidden ? .blank : .host, drawsHost: false)
        case .remote: Presentation(native: .blank, drawsHost: true)
        }
    }
}

/// A CURSOR_IMAGE as a pointer of its own size: the image's pixels over its scale, in points.
public struct HostCursorGeometry: Sendable, Equatable {
    public let size: CGSize
    /// Inside the image, as `NSCursor` needs it.
    public let hotSpot: CGPoint

    public init(pixelWidth: Int, pixelHeight: Int, hotspot: CGPoint, scale: CGFloat) {
        let s = max(scale, 1)
        size = CGSize(width: CGFloat(pixelWidth) / s, height: CGFloat(pixelHeight) / s)
        hotSpot = CGPoint(x: min(max(hotspot.x / s, 0), size.width), y: min(max(hotspot.y / s, 0), size.height))
    }
}

/// At most one pointer move sent every `intervalUS`, hover and drag alike: a 1000 Hz mouse, with
/// AppKit's coalescing off, would otherwise send each of its events. The first goes at once, and the
/// latest one held goes as the interval ends (`takeHeld`, on a timer the canvas sets) or right before
/// a click, key or scroll, which so never overtakes the pointer. Main thread.
public struct MoveCap: Sendable {
    public static let defaultMS = 4.0

    public enum Action: Sendable, Equatable {
        case send
        /// Held. Non-nil: call `takeHeld` in this long (nil: that's under way, or it's where the last one went).
        case hold(flushInUS: UInt64?)
    }

    public let intervalUS: UInt64
    private var last: (x: Int, y: Int, atUS: UInt64)?
    private var held: (x: Int, y: Int)?

    /// 0: no cap.
    public init(intervalMS: Double = defaultMS) { intervalUS = UInt64(min(max(intervalMS, 0), 1000) * 1000) }

    /// `GLASSACT_MOVE_CAP_MS` (nil or not a number of milliseconds: the default).
    public init(environment value: String?) {
        let ms = value.flatMap(Double.init) ?? Self.defaultMS
        self.init(intervalMS: ms.isFinite && ms >= 0 ? ms : Self.defaultMS)
    }

    public mutating func move(x: Int, y: Int, nowUS: UInt64) -> Action {
        guard let last, nowUS < last.atUS + intervalUS else {
            sent(x: x, y: y, nowUS: nowUS)
            return .send
        }
        let waiting = held != nil
        if !waiting, (last.x, last.y) == (x, y) { return .hold(flushInUS: nil) }
        held = (x, y)
        return .hold(flushInUS: waiting ? nil : last.atUS + intervalUS - nowUS)
    }

    /// The held move, to send now.
    public mutating func takeHeld(nowUS: UInt64) -> (x: Int, y: Int)? {
        guard let held else { return nil }
        sent(x: held.x, y: held.y, nowUS: nowUS)
        return held
    }

    /// The pointer's place went out (a click carries it too): what was held is older.
    public mutating func sent(x: Int, y: Int, nowUS: UInt64) {
        last = (x, y, nowUS)
        held = nil
    }

    /// Drops the held move: the canvas it was mapped in is gone.
    public mutating func discardHeld() { held = nil }
}
