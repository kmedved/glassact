/// Trackpad scroll phases (darko-display Wave 8.1; §3.8 INPUT kind 8, §15).
///
/// A trackpad or Magic Mouse scroll is a gesture: macOS tags each of its events with the fingers'
/// phase (`NSEvent.phase`: may begin, began, changed, ended, cancelled) and, once they lift, the
/// coasting momentum's (`NSEvent.momentumPhase`). Apps scroll elastically, rubber-band at an edge
/// and tell a flick from a drag only on events that carry them. INPUT kind 7 carries the deltas
/// alone, so the Host posted bare pixel scrolls; kind 8 carries both phases, to a Host whose HELLO
/// has `WireCaps.scrollPhases`. A Host without it never gets one: the Viewer sends kind 7 there.
extension WireCaps {
    /// Host → viewer in HELLO: the host posts INPUT kind 8 (`PhasedScroll`) as a gesture scroll,
    /// with its phases. Only the host's bit matters: a viewer sends kind 8 only when the host's
    /// HELLO carries it (and, darko-display Wave 8.1, `RuntimeToggle.viewerScrollPhases` is on).
    /// A fork bit (§15): 24 is darko-display's own, 27 this one.
    public static let scrollPhases: UInt32 = 1 << 27
}

/// A scroll gesture's phase on the wire (kind 8's `b`, low byte): `NSEvent.phase` as one value
/// (AppKit's is an option set). Values this build doesn't know read as `none`.
public enum WireScrollPhase: UInt8, Sendable, CaseIterable {
    /// Not part of a gesture (a precise device without phases, or the momentum after one).
    case none = 0
    case began = 1
    case changed = 2
    case ended = 3
    case cancelled = 4
    /// Fingers touched: a gesture may follow (then `began`), or `cancelled` if none does.
    case mayBegin = 5
    /// Fingers resting mid-gesture, not moving.
    case stationary = 6
}

/// The momentum after a gesture (kind 8's `b`, second byte): `NSEvent.momentumPhase`. Values this
/// build doesn't know read as `none`.
public enum WireMomentumPhase: UInt8, Sendable, CaseIterable {
    case none = 0
    case began = 1
    case changed = 2
    case ended = 3
    case cancelled = 4
}

/// INPUT kind 8 (§3.8), a precise scroll in points with its gesture's phases, in INPUT's fixed
/// 13 bytes: `a` = dx i16, dy i16 (little-endian, as every INPUT field: dx's two bytes, then
/// dy's); `b` = phase u8, momentum u8, then 16 reserved bits, sent 0 and ignored. dx and dy are
/// kind 7's: points, positive right and down as AppKit's `scrollingDelta`. An i16 is ±32 767
/// points in one event, far past any trackpad's.
public struct PhasedScroll: Equatable, Sendable {
    /// The INPUT kind (low 7 bits; the agent flag may be OR'd in).
    public static let kind: UInt8 = 8

    public var dx: Int16
    public var dy: Int16
    public var phase: WireScrollPhase
    public var momentum: WireMomentumPhase

    public init(dx: Int16, dy: Int16, phase: WireScrollPhase, momentum: WireMomentumPhase) {
        self.dx = dx
        self.dy = dy
        self.phase = phase
        self.momentum = momentum
    }

    /// From a received kind-8 INPUT's `a` and `b`. A phase value this build doesn't know (a newer
    /// viewer's) reads as `none`, so its deltas still scroll; the reserved bits are ignored.
    public init(a: Int32, b: Int32) {
        let ua = UInt32(bitPattern: a)
        let ub = UInt32(bitPattern: b)
        dx = Int16(bitPattern: UInt16(truncatingIfNeeded: ua))
        dy = Int16(bitPattern: UInt16(truncatingIfNeeded: ua >> 16))
        phase = WireScrollPhase(rawValue: UInt8(truncatingIfNeeded: ub)) ?? .none
        momentum = WireMomentumPhase(rawValue: UInt8(truncatingIfNeeded: ub >> 8)) ?? .none
    }

    /// INPUT's `a`: dx in the low 16 bits, dy in the high 16.
    public var a: Int32 {
        Int32(bitPattern: UInt32(UInt16(bitPattern: dy)) << 16 | UInt32(UInt16(bitPattern: dx)))
    }

    /// INPUT's `b`: the phase in the low byte, the momentum in the next; the rest 0.
    public var b: Int32 {
        Int32(phase.rawValue) | Int32(momentum.rawValue) << 8
    }

    /// The INPUT carrying it, at canvas (`x`, `y`).
    public func input(x: UInt16, y: UInt16) -> ControlMessage {
        .input(kind: Self.kind, x: x, y: y, a: a, b: b)
    }

    /// It scrolls something (a phase boundary may not).
    public var movesContent: Bool { dx != 0 || dy != 0 }

    /// A gesture's or its momentum's start or end: sent even without a delta, as macOS sends them
    /// (the fingers' end and a momentum's end usually carry none). `changed` and `stationary`
    /// without a delta say nothing and aren't sent.
    public var isBoundary: Bool {
        switch phase {
        case .began, .ended, .cancelled, .mayBegin: return true
        case .none, .changed, .stationary: break
        }
        switch momentum {
        case .began, .ended, .cancelled: return true
        case .none, .changed: return false
        }
    }
}

/// What part of a scroll gesture is open: the fingers' (from may begin or began until ended or
/// cancelled) and the momentum's (from began until ended or cancelled). The Host keeps one for
/// the events it posted, so a session that ends mid-gesture (a dropped connection never sends the
/// end) doesn't leave the Mac's apps tracking a gesture that will never end; the Viewer keeps one
/// so a gesture whose pointer left the picture still gets its end to the Host.
public struct ScrollGestureState: Sendable, Equatable {
    public private(set) var fingersOpen = false
    public private(set) var momentumOpen = false

    public init() {}

    public var isOpen: Bool { fingersOpen || momentumOpen }

    /// `scroll` went out (posted, or sent).
    public mutating func note(_ scroll: PhasedScroll) {
        switch scroll.phase {
        case .began, .changed, .stationary, .mayBegin: fingersOpen = true
        case .ended, .cancelled: fingersOpen = false
        case .none: break
        }
        switch scroll.momentum {
        case .began, .changed: momentumOpen = true
        case .ended, .cancelled: momentumOpen = false
        case .none: break
        }
    }

    /// Whether `scroll` only ends what is open, with no delta: the fingers' gesture ended or
    /// cancelled while it's open, or the momentum ended or cancelled while it coasts. Such an event
    /// is a release, as a button up is (the Host admits it as one, and a synthetic one a session's
    /// input lease makes, darko-display's `SyntheticRelease.scrollGestureEnd`); it can't start
    /// or move anything.
    public func ends(_ scroll: PhasedScroll) -> Bool {
        guard scroll.dx == 0, scroll.dy == 0 else { return false }
        switch (scroll.phase, scroll.momentum) {
        case (.ended, .none), (.cancelled, .none): return fingersOpen
        case (.none, .ended), (.none, .cancelled): return momentumOpen
        default: return false
        }
    }

    /// The events that end whatever is open, in order, and nothing open after: the fingers'
    /// gesture is cancelled (it never finished), the momentum ended. Without a delta.
    public mutating func close() -> [PhasedScroll] {
        var out: [PhasedScroll] = []
        if fingersOpen { out.append(PhasedScroll(dx: 0, dy: 0, phase: .cancelled, momentum: .none)) }
        if momentumOpen { out.append(PhasedScroll(dx: 0, dy: 0, phase: .none, momentum: .ended)) }
        self = ScrollGestureState()
        return out
    }
}
