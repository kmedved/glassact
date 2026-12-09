#if canImport(AppKit)
import AppKit
#endif
import Foundation
import GlassActSession
import GlassActTestSupport
import GlassActTransport
import GlassActWire
import Testing

/// `ScrollForwarder`: the Viewer's scroll events as INPUTs (darko-display Wave 8.1). Without
/// phases exactly the Viewer's kind 4/7 forwarding as it was; with them, kind 8 with every
/// gesture's and momentum's boundary.
@Suite struct ScrollForwarderTests {
    typealias Bits = EventPhaseBits

    /// The Mac Viewer's scrolling before Wave 8.1 (`CanvasView.scrollWheel`), as it was written.
    struct TodaysScroll {
        var scrollRemainderX: CGFloat = 0
        var scrollRemainderY: CGFloat = 0
        mutating func scrollWheel(point: (Int, Int)?, scrollingDeltaX: CGFloat, scrollingDeltaY: CGFloat,
                                  hasPreciseScrollingDeltas: Bool) -> HeldInput.Event? {
            guard let (cx, cy) = point else { return nil }
            scrollRemainderX += scrollingDeltaX
            scrollRemainderY += scrollingDeltaY
            let dx = scrollRemainderX.rounded(.towardZero)
            let dy = scrollRemainderY.rounded(.towardZero)
            scrollRemainderX -= dx
            scrollRemainderY -= dy
            guard dx != 0 || dy != 0 else { return nil }
            return HeldInput.Event(kind: hasPreciseScrollingDeltas ? 7 : 4, x: cx, y: cy, a: Int(dx), b: Int(dy))
        }
    }

    static let phases: [UInt] = [0, Bits.began, Bits.stationary, Bits.changed, Bits.ended, Bits.cancelled, Bits.mayBegin]
    static let momenta: [UInt] = [0, Bits.began, Bits.changed, Bits.ended, Bits.cancelled]

    private func scroll(_ f: inout ScrollForwarder, at point: (x: Int, y: Int)? = (x: 10, y: 20),
                        _ dx: Double = 0, _ dy: Double = 0, phase: UInt = 0, momentum: UInt = 0,
                        precise: Bool = true) -> HeldInput.Event? {
        f.scroll(at: point, deltaX: dx, deltaY: dy, precise: precise, phase: phase, momentumPhase: momentum, phased: true)
    }

    static func bytes(_ hex: String) -> [UInt8] {
        stride(from: 0, to: hex.count, by: 2).map { i in
            let start = hex.index(hex.startIndex, offsetBy: i)
            return UInt8(hex[start..<hex.index(start, offsetBy: 2)], radix: 16)!
        }
    }

    private func phased(_ e: HeldInput.Event?) -> PhasedScroll? {
        guard let e, e.kind == PhasedScroll.kind else { return nil }
        return PhasedScroll(a: Int32(e.a), b: Int32(e.b))
    }

    #if canImport(AppKit)
    /// The bits are AppKit's.
    @Test func thePhaseBitsAreAppKits() {
        #expect(NSEvent.Phase.began.rawValue == Bits.began)
        #expect(NSEvent.Phase.stationary.rawValue == Bits.stationary)
        #expect(NSEvent.Phase.changed.rawValue == Bits.changed)
        #expect(NSEvent.Phase.ended.rawValue == Bits.ended)
        #expect(NSEvent.Phase.cancelled.rawValue == Bits.cancelled)
        #expect(NSEvent.Phase.mayBegin.rawValue == Bits.mayBegin)
        #expect(NSEvent.Phase([]).rawValue == 0)
    }
    #endif

    /// `NSEvent.phase` and `momentumPhase` to the wire's, each value, and an end over a start
    /// should more than one bit come.
    @Test func eventPhasesMapToTheWires() {
        #expect(WireScrollPhase(eventPhase: 0) == .none)
        #expect(WireScrollPhase(eventPhase: Bits.began) == .began)
        #expect(WireScrollPhase(eventPhase: Bits.stationary) == .stationary)
        #expect(WireScrollPhase(eventPhase: Bits.changed) == .changed)
        #expect(WireScrollPhase(eventPhase: Bits.ended) == .ended)
        #expect(WireScrollPhase(eventPhase: Bits.cancelled) == .cancelled)
        #expect(WireScrollPhase(eventPhase: Bits.mayBegin) == .mayBegin)
        #expect(WireScrollPhase(eventPhase: Bits.began | Bits.ended) == .ended)
        #expect(WireScrollPhase(eventPhase: Bits.mayBegin | Bits.cancelled) == .cancelled)
        #expect(WireScrollPhase(eventPhase: Bits.began | Bits.changed) == .began)
        #expect(WireScrollPhase(eventPhase: 0x40) == .none, "a bit AppKit doesn't define")

        #expect(WireMomentumPhase(eventPhase: 0) == .none)
        #expect(WireMomentumPhase(eventPhase: Bits.began) == .began)
        #expect(WireMomentumPhase(eventPhase: Bits.changed) == .changed)
        #expect(WireMomentumPhase(eventPhase: Bits.stationary) == .changed)
        #expect(WireMomentumPhase(eventPhase: Bits.ended) == .ended)
        #expect(WireMomentumPhase(eventPhase: Bits.cancelled) == .cancelled)
        #expect(WireMomentumPhase(eventPhase: Bits.mayBegin) == .none)
        #expect(WireMomentumPhase(eventPhase: Bits.began | Bits.ended) == .ended)
    }

    /// The toggle: off on macOS unless turned on, on by default on iOS/iPadOS (Wave 13A), and in the
    /// Viewer's `experiments` line.
    @Test func theToggleIsOffByDefaultOnMacOSAndLogged() {
        let toggle = RuntimeToggle.viewerScrollPhases
        #expect(toggle.defaultsKey == "glassact.viewer.scrollPhases")
        #expect(toggle.environmentVariable == "GLASSACT_VIEWER_SCROLL_PHASES")
        #if os(iOS)
        #expect(toggle.defaultOn)
        #else
        #expect(!toggle.defaultOn)
        #endif
        #expect(RuntimeToggle.viewerExperiments.contains(toggle))
        #expect(!RuntimeToggle.hostExperiments.contains(toggle), "the Host always takes kind 8")
        #expect(RuntimeToggle.logLine(RuntimeToggle.viewerExperiments).contains("glassact.viewer.scrollPhases="))
    }

    /// Phases only with the toggle on and the Host's bit.
    @Test func phasesNeedTheToggleAndTheHostsBit() {
        #expect(ScrollForwarder.sendsPhases(toggleOn: true, hostCaps: WireCaps.scrollPhases | WireCaps.cursor))
        #expect(!ScrollForwarder.sendsPhases(toggleOn: false, hostCaps: WireCaps.scrollPhases))
        #expect(!ScrollForwarder.sendsPhases(toggleOn: true, hostCaps: 0x8000_0E71), "an older Host")
        #expect(!ScrollForwarder.sendsPhases(toggleOn: true, hostCaps: 1 << 24 | 1 << 25 | 1 << 26 | 1 << 28))
    }

    /// Without phases (the toggle off, or a Host without the bit) every event goes exactly as
    /// before: the same kinds, positions and deltas, the phases ignored, a wheel's lines as kind 4,
    /// nothing off the picture — and the same bytes.
    @Test func withoutPhasesItIsTodaysScrolling() {
        var rng = SplitMix64(seed: 8101)
        var forwarder = ScrollForwarder()
        var today = TodaysScroll()
        var sent = 0
        for i in 0..<5_000 {
            let point: (x: Int, y: Int)? = rng.int(0..<10) == 0 ? nil : (x: rng.int(0..<3000), y: rng.int(0..<2000))
            let scale = [0.05, 0.4, 3.0, 40.0][rng.int(0..<4)]
            let dx = (Double(rng.int(0..<2001)) - 1000) / 1000 * scale
            let dy = (Double(rng.int(0..<2001)) - 1000) / 1000 * scale
            let precise = rng.int(0..<5) != 0
            let phase = Self.phases[rng.int(0..<Self.phases.count)]
            let momentum = Self.momenta[rng.int(0..<Self.momenta.count)]
            let mine = forwarder.scroll(at: point, deltaX: dx, deltaY: dy, precise: precise,
                                        phase: phase, momentumPhase: momentum, phased: false)
            let theirs = today.scrollWheel(point: point.map { ($0.x, $0.y) }, scrollingDeltaX: CGFloat(dx),
                                           scrollingDeltaY: CGFloat(dy), hasPreciseScrollingDeltas: precise)
            #expect(mine == theirs, "event \(i)")
            if mine != nil { sent += 1 }
        }
        #expect(sent > 1_000)
        #expect(forwarder.remainderX == Double(today.scrollRemainderX) && forwarder.remainderY == Double(today.scrollRemainderY))
        #expect(!forwarder.gesture.isOpen)

        // an older Host's bytes: kind 7, a = dx, b = dy, whatever the phases
        var older = ScrollForwarder()
        let began = older.scroll(at: (x: 124, y: 512), deltaX: -3.4, deltaY: 120.9, precise: true,
                                 phase: Bits.began, momentumPhase: 0,
                                 phased: ScrollForwarder.sendsPhases(toggleOn: true, hostCaps: 0x0E71))
        #expect(began == HeldInput.Event(kind: 7, x: 124, y: 512, a: -3, b: 120))
        #expect(older.scroll(at: (x: 1, y: 1), deltaX: 0, deltaY: 0, precise: true,
                             phase: Bits.ended, momentumPhase: 0, phased: false) == nil,
                "a boundary without a delta isn't sent")
        if let began {
            let bytes = ControlMessage.input(kind: began.kind, x: UInt16(began.x), y: UInt16(began.y),
                                             a: Int32(began.a), b: Int32(began.b)).encoded()
            #expect(bytes == Self.bytes("0e0d077c000002fdffffff78000000"))
        }
    }

    /// With phases every start and end goes, even without a delta, carrying its phase; a changed
    /// or stationary event without a whole point doesn't.
    @Test func zeroDeltaBoundariesAreKept() {
        for phase in Self.phases {
            for momentum in Self.momenta {
                var f = ScrollForwarder()
                let event = scroll(&f, 0, 0, phase: phase, momentum: momentum)
                let p = WireScrollPhase(eventPhase: phase), m = WireMomentumPhase(eventPhase: momentum)
                let boundary = [.began, .ended, .cancelled, .mayBegin].contains(p) || [.began, .ended, .cancelled].contains(m)
                if boundary {
                    #expect(event?.kind == PhasedScroll.kind && event?.x == 10 && event?.y == 20, "\(p) \(m)")
                    #expect(phased(event) == PhasedScroll(dx: 0, dy: 0, phase: p, momentum: m), "\(p) \(m)")
                } else {
                    #expect(event == nil, "\(p) \(m) without a delta")
                }
                // with a delta, every combination goes, as kind 8
                var g = ScrollForwarder()
                #expect(phased(scroll(&g, 2.5, -1.5, phase: phase, momentum: momentum))
                        == PhasedScroll(dx: 2, dy: -1, phase: p, momentum: m), "\(p) \(m)")
            }
        }
        // a wheel's lines stay kind 4, phases or not
        var wheel = ScrollForwarder()
        #expect(scroll(&wheel, 0, 3, phase: Bits.began, precise: false) == HeldInput.Event(kind: 4, x: 10, y: 20, a: 0, b: 3))
        #expect(scroll(&wheel, 0, 0, phase: Bits.ended, precise: false) == nil)
    }

    /// A whole trackpad flick as AppKit delivers it: may begin, began, changed, ended (no delta),
    /// then the momentum, which ends without one.
    @Test func aFlickGoesWithEveryPhase() {
        var f = ScrollForwarder()
        let sequence: [(Double, UInt, UInt)] = [
            (0, Bits.mayBegin, 0), (2.4, Bits.began, 0), (6.8, Bits.changed, 0), (0.3, Bits.changed, 0),
            (0, Bits.stationary, 0), (0, Bits.ended, 0), (14.2, 0, Bits.began), (8.9, 0, Bits.changed),
            (0.4, 0, Bits.changed), (0, 0, Bits.ended),
        ]
        let sent = sequence.compactMap { phased(scroll(&f, 0, $0.0, phase: $0.1, momentum: $0.2)) }
        #expect(sent == [
            PhasedScroll(dx: 0, dy: 0, phase: .mayBegin, momentum: .none),
            PhasedScroll(dx: 0, dy: 2, phase: .began, momentum: .none),
            PhasedScroll(dx: 0, dy: 7, phase: .changed, momentum: .none), // 0.4 + 6.8
            PhasedScroll(dx: 0, dy: 0, phase: .ended, momentum: .none),   // 0.2 + 0.3 left: dropped at the end
            PhasedScroll(dx: 0, dy: 14, phase: .none, momentum: .began),
            PhasedScroll(dx: 0, dy: 9, phase: .none, momentum: .changed), // 0.2 + 8.9
            PhasedScroll(dx: 0, dy: 0, phase: .none, momentum: .ended),
        ])
        #expect(!f.gesture.isOpen && f.remainderY == 0)
    }

    /// The carried fraction belongs to its gesture: it starts over at a start (began, may begin, a
    /// momentum's began) and is dropped at an end (ended, cancelled, a momentum's end).
    @Test func theRemainderStartsOverAtEachStartAndEnd() {
        for start in [(Bits.began, UInt(0)), (Bits.mayBegin, 0), (0, Bits.began)] {
            var f = ScrollForwarder()
            #expect(scroll(&f, 0.6, 0.6, phase: Bits.changed) == nil)
            #expect(f.remainderX == 0.6)
            let began = phased(scroll(&f, 0.6, 0.6, phase: start.0, momentum: start.1))
            #expect(began?.dx == 0 && began?.dy == 0, "not 1: the last gesture's 0.6 is gone (\(start))")
            #expect(f.remainderX == 0.6)
        }
        for end in [(Bits.ended, UInt(0)), (Bits.cancelled, 0), (0, Bits.ended), (0, Bits.cancelled)] {
            var f = ScrollForwarder()
            _ = scroll(&f, 0, 0, phase: Bits.began)
            #expect(scroll(&f, 0.7, -0.7, phase: Bits.changed) == nil)
            #expect(phased(scroll(&f, 0, 0, phase: end.0, momentum: end.1))?.movesContent == false)
            #expect(f.remainderX == 0 && f.remainderY == 0, "\(end)")
            // an event without phases after it: 0.5 alone, not 1.2
            #expect(scroll(&f, 0.5, -0.5) == nil, "\(end)")
        }
        // off, the fraction carries across a gesture's boundaries as it always did
        var off = ScrollForwarder()
        _ = off.scroll(at: (x: 1, y: 1), deltaX: 0.6, deltaY: 0, precise: true, phase: Bits.changed, momentumPhase: 0, phased: false)
        #expect(off.scroll(at: (x: 1, y: 1), deltaX: 0.6, deltaY: 0, precise: true, phase: Bits.began, momentumPhase: 0,
                           phased: false) == HeldInput.Event(kind: 7, x: 1, y: 1, a: 1, b: 0))
    }

    /// Once a gesture is open, its events go on at the last position when the pointer leaves the
    /// picture, so the Host hears it end; with nothing open, an event off the picture goes nowhere.
    @Test func anOpenGestureEndsEvenOffThePicture() {
        var f = ScrollForwarder()
        #expect(scroll(&f, at: nil, 0, 5, phase: Bits.began) == nil, "nothing open yet")
        _ = scroll(&f, at: (x: 30, y: 40), 0, 0, phase: Bits.began)
        #expect(scroll(&f, at: nil, 0, 5, phase: Bits.changed)?.x == 30)
        #expect(phased(scroll(&f, at: nil, 0, 0, phase: Bits.ended)) == PhasedScroll(dx: 0, dy: 0, phase: .ended, momentum: .none))
        #expect(scroll(&f, at: nil, 0, 9, momentum: Bits.began) == nil, "the fingers' gesture ended")
        _ = scroll(&f, at: (x: 50, y: 60), 0, 9, momentum: Bits.began)
        let end = scroll(&f, at: nil, 0, 0, momentum: Bits.ended)
        #expect(end?.x == 50 && end?.y == 60 && phased(end)?.momentum == .ended)
        #expect(!f.gesture.isOpen)
    }

    /// A delta past an i16 is clamped and the rest carries; a non-finite one counts as none.
    @Test func hugeAndNonFiniteDeltas() {
        var f = ScrollForwarder()
        #expect(phased(scroll(&f, 40_000, -40_000, phase: Bits.began)) == PhasedScroll(dx: 32_767, dy: -32_767, phase: .began, momentum: .none))
        #expect(phased(scroll(&f, 0, 0, phase: Bits.changed)) == PhasedScroll(dx: 7_233, dy: -7_233, phase: .changed, momentum: .none))
        #expect(phased(scroll(&f, .infinity, .nan, phase: Bits.ended)) == PhasedScroll(dx: 0, dy: 0, phase: .ended, momentum: .none))
    }
}
