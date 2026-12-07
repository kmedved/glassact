public import GlassActWire

/// `NSEvent.Phase`'s raw bits, AppKit's values (here so the mapping builds and is tested on iPadOS
/// too). A scroll event carries at most one.
public enum EventPhaseBits {
    public static let began: UInt = 0x1
    public static let stationary: UInt = 0x2
    public static let changed: UInt = 0x4
    public static let ended: UInt = 0x8
    public static let cancelled: UInt = 0x10
    public static let mayBegin: UInt = 0x20
}

extension WireScrollPhase {
    /// From `NSEvent.phase.rawValue`. Were more than one bit set, a gesture's end wins over its
    /// start and its start over its middle, so no boundary is lost.
    public init(eventPhase raw: UInt) {
        if raw & EventPhaseBits.cancelled != 0 { self = .cancelled }
        else if raw & EventPhaseBits.ended != 0 { self = .ended }
        else if raw & EventPhaseBits.began != 0 { self = .began }
        else if raw & EventPhaseBits.mayBegin != 0 { self = .mayBegin }
        else if raw & EventPhaseBits.changed != 0 { self = .changed }
        else if raw & EventPhaseBits.stationary != 0 { self = .stationary }
        else { self = .none }
    }
}

extension WireMomentumPhase {
    /// From `NSEvent.momentumPhase.rawValue`: began, changed, ended, cancelled (a momentum has no
    /// may-begin; a stationary one, were it sent, reads as changed). As `WireScrollPhase`'s, an end
    /// wins over a start.
    public init(eventPhase raw: UInt) {
        if raw & EventPhaseBits.cancelled != 0 { self = .cancelled }
        else if raw & EventPhaseBits.ended != 0 { self = .ended }
        else if raw & EventPhaseBits.began != 0 { self = .began }
        else if raw & (EventPhaseBits.changed | EventPhaseBits.stationary) != 0 { self = .changed }
        else { self = .none }
    }
}

/// The Viewer's scroll forwarding (the Mac Viewer's `CanvasView.scrollWheel`): one scroll event
/// in, at most one INPUT out. Main thread.
///
/// Without phases (`phased` false: `RuntimeToggle.viewerScrollPhases` off, or a Host without
/// `WireCaps.scrollPhases`) it is the Viewer's scrolling as it always was: a precise device's
/// points as kind 7, a wheel's lines as kind 4, sub-point deltas carried to the next event
/// (rounding each alone drops a slow swipe), nothing sent until a whole point (or line) has
/// built up, and nothing for an event off the picture.
///
/// With phases, a precise device's events go as kind 8 (`PhasedScroll`) with their phases: a
/// gesture's or momentum's start or end goes even without a delta (macOS ends both with none), the
/// carried fraction starts over at each start and is dropped at each end (it belongs to the
/// gesture), and once a gesture is open its events go on at the last position after the pointer
/// leaves the picture (AppKit keeps a gesture's events, momentum included, on the view it began
/// in), so the Host sees it end. A wheel's lines stay kind 4.
public struct ScrollForwarder: Sendable {
    public private(set) var remainderX: Double = 0
    public private(set) var remainderY: Double = 0
    /// The phased gesture as sent.
    public private(set) var gesture = ScrollGestureState()
    /// Where the last phased scroll went (canvas pixels).
    public private(set) var lastPosition: (x: Int, y: Int)?

    public init() {}

    /// Whether a session sends phased scrolls: the toggle on and the Host's HELLO carrying the bit.
    public static func sendsPhases(toggleOn: Bool, hostCaps: UInt32) -> Bool {
        toggleOn && hostCaps & WireCaps.scrollPhases != 0
    }

    /// One scroll event: `point` where it is on the canvas (nil: off the picture), AppKit's
    /// `scrollingDeltaX`/`Y`, `precise` its `hasPreciseScrollingDeltas`, `phase` and
    /// `momentumPhase` the raw values of its `phase` and `momentumPhase`, and `phased` whether this
    /// session sends phased scrolls (`sendsPhases`). The INPUT to send, if any.
    public mutating func scroll(at point: (x: Int, y: Int)?, deltaX: Double, deltaY: Double, precise: Bool,
                                phase: UInt, momentumPhase: UInt, phased: Bool) -> HeldInput.Event? {
        guard phased && precise else {
            guard let point else { return nil }
            remainderX += deltaX
            remainderY += deltaY
            let dx = remainderX.rounded(.towardZero)
            let dy = remainderY.rounded(.towardZero)
            remainderX -= dx
            remainderY -= dy
            guard dx != 0 || dy != 0 else { return nil }
            return HeldInput.Event(kind: precise ? 7 : 4, x: point.x, y: point.y, a: Int(dx), b: Int(dy))
        }
        let fingers = WireScrollPhase(eventPhase: phase)
        let momentum = WireMomentumPhase(eventPhase: momentumPhase)
        guard let at = point ?? (gesture.isOpen ? lastPosition : nil) else { return nil }
        if fingers == .began || fingers == .mayBegin || momentum == .began { (remainderX, remainderY) = (0, 0) }
        remainderX += deltaX.isFinite ? deltaX : 0
        remainderY += deltaY.isFinite ? deltaY : 0
        // (an i16 holds any one event's points; past it, the rest carries)
        let dx = min(max(remainderX.rounded(.towardZero), -Double(Int16.max)), Double(Int16.max))
        let dy = min(max(remainderY.rounded(.towardZero), -Double(Int16.max)), Double(Int16.max))
        remainderX -= dx
        remainderY -= dy
        let scroll = PhasedScroll(dx: Int16(dx), dy: Int16(dy), phase: fingers, momentum: momentum)
        if fingers == .ended || fingers == .cancelled || momentum == .ended || momentum == .cancelled {
            (remainderX, remainderY) = (0, 0)
        }
        guard scroll.movesContent || scroll.isBoundary else { return nil }
        gesture.note(scroll)
        lastPosition = at
        return HeldInput.Event(kind: PhasedScroll.kind, x: at.x, y: at.y, a: Int(scroll.a), b: Int(scroll.b))
    }
}
