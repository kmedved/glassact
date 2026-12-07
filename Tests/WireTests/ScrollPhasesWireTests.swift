import Testing
import GlassActWire

/// INPUT kind 8, a precise scroll with its gesture's phases (§3.8, darko-display Wave 8.1), and
/// caps bit 27, which gates it.
@Suite struct ScrollPhasesWireTests {
    static let deltas: [(Int16, Int16)] = [(0, 0), (1, -1), (-3, 120), (Int16.min, Int16.max), (Int16.max, Int16.min)]

    static func bytes(_ hex: String) -> [UInt8] { WireCompatTests.bytes(hex) }

    /// Every phase with every momentum, at the deltas' extremes, survives `a`/`b` and the control
    /// stream as sent; `a` reads as dx i16, dy i16 and `b` as phase u8, momentum u8, 0, 0.
    @Test func everyPhaseAndMomentumRoundTrips() {
        var combinations = 0
        for phase in WireScrollPhase.allCases {
            for momentum in WireMomentumPhase.allCases {
                for (dx, dy) in Self.deltas {
                    let scroll = PhasedScroll(dx: dx, dy: dy, phase: phase, momentum: momentum)
                    #expect(PhasedScroll(a: scroll.a, b: scroll.b) == scroll)
                    let a = UInt32(bitPattern: scroll.a), b = UInt32(bitPattern: scroll.b)
                    #expect(UInt16(truncatingIfNeeded: a) == UInt16(bitPattern: dx))
                    #expect(UInt16(truncatingIfNeeded: a >> 16) == UInt16(bitPattern: dy))
                    #expect(b == UInt32(phase.rawValue) | UInt32(momentum.rawValue) << 8, "reserved bits 0")

                    let message = scroll.input(x: 640, y: 400)
                    let frame = message.encoded()
                    #expect(frame.count == 15, "INPUT's fixed 13 bytes")
                    #expect(Array(frame[9..<15]) == [UInt8(truncatingIfNeeded: UInt16(bitPattern: dy)),
                                                     UInt8(truncatingIfNeeded: UInt16(bitPattern: dy) >> 8),
                                                     phase.rawValue, momentum.rawValue, 0, 0])
                    var d = ControlDeframer()
                    d.append(frame)
                    #expect(d.next() == .message(message))
                    guard case let .input(kind, x, y, ra, rb) = message else { Issue.record("\(message)"); continue }
                    #expect(kind == PhasedScroll.kind && x == 640 && y == 400)
                    #expect(PhasedScroll(a: ra, b: rb) == scroll)
                    combinations += 1
                }
            }
        }
        #expect(combinations == 7 * 5 * Self.deltas.count)
    }

    /// The bytes kind 8 goes as, pinned like every released message (`WireCompatTests`), and bit
    /// 27's number. A Host without it never gets one (the Viewer sends kind 7 there), and released
    /// receivers ignore a kind they don't know (§3.8).
    @Test func theBytesArePinned() {
        let changed = PhasedScroll(dx: -3, dy: 120, phase: .changed, momentum: .none)
        #expect(changed.input(x: 124, y: 512).encoded() == Self.bytes("0e0d087c000002fdff780002000000"))
        let momentumEnd = PhasedScroll(dx: 0, dy: 0, phase: .none, momentum: .ended)
        #expect(momentumEnd.input(x: 10, y: 20).encoded() == Self.bytes("0e0d080a0014000000000000030000"))
        let mayBegin = PhasedScroll(dx: 0, dy: 0, phase: .mayBegin, momentum: .none)
        #expect(mayBegin.input(x: 1, y: 2).encoded() == Self.bytes("0e0d08010002000000000005000000"))
        // the scroll it replaces, kind 7, is as released builds send it
        #expect(ControlMessage.input(kind: 7, x: 124, y: 512, a: -3, b: 120).encoded()
                == Self.bytes("0e0d077c000002fdffffff78000000"))

        #expect(PhasedScroll.kind == 8)
        #expect(WireCaps.scrollPhases == 1 << 27)
        let upstream: [UInt32] = [WireCaps.videoHEVC, WireCaps.videoAV1, WireCaps.deliveryReports,
                                  WireCaps.smoothnessPreference, WireCaps.cursor, WireCaps.geometryFinal,
                                  WireCaps.windowList, WireCaps.videoAV1GlassAct, WireCaps.videoReducedFrames,
                                  WireCaps.logUpload, WireCaps.virtualDisplay, WireCaps.agentControl,
                                  WireCaps.hostDisplaySize, WireCaps.displayList]
        #expect(upstream.allSatisfy { $0 & WireCaps.scrollPhases == 0 })
        #expect(WireCaps.scrollPhases != 1 << 24, "darko-display's own bit")
        #expect(0x0E71 & WireCaps.scrollPhases == 0, "the released HELLO fixture never carries it")
    }

    /// A newer viewer's phase value scrolls as no phase; the reserved bits are ignored.
    @Test func unknownPhasesReadAsNoneAndReservedBitsAreIgnored() {
        let scroll = PhasedScroll(a: PhasedScroll(dx: 5, dy: -7, phase: .changed, momentum: .none).a,
                                  b: Int32(bitPattern: 0xBEEF_0000 | 0x09 << 8 | 0x7F))
        #expect(scroll == PhasedScroll(dx: 5, dy: -7, phase: .none, momentum: .none))
        let reserved = PhasedScroll(a: 0, b: Int32(bitPattern: 0xFFFF_0000 | UInt32(WireMomentumPhase.began.rawValue) << 8
                                                       | UInt32(WireScrollPhase.ended.rawValue)))
        #expect(reserved == PhasedScroll(dx: 0, dy: 0, phase: .ended, momentum: .began))
    }

    /// A start or end of the fingers' gesture or of its momentum is a boundary (sent without a
    /// delta); a changed or stationary one isn't.
    @Test func boundaries() {
        for phase in WireScrollPhase.allCases {
            for momentum in WireMomentumPhase.allCases {
                let scroll = PhasedScroll(dx: 0, dy: 0, phase: phase, momentum: momentum)
                let fingers: Set<WireScrollPhase> = [.began, .ended, .cancelled, .mayBegin]
                let coasting: Set<WireMomentumPhase> = [.began, .ended, .cancelled]
                #expect(scroll.isBoundary == (fingers.contains(phase) || coasting.contains(momentum)), "\(phase) \(momentum)")
                #expect(!scroll.movesContent)
            }
        }
        #expect(PhasedScroll(dx: 0, dy: 1, phase: .changed, momentum: .none).movesContent)
        #expect(PhasedScroll(dx: -1, dy: 0, phase: .none, momentum: .changed).movesContent)
    }

    /// The open gesture follows what went out, and closing it gives what ends it: a cancel for the
    /// fingers, an end for the momentum, no delta, and nothing open after.
    @Test func theGestureStateOpensAndCloses() {
        func after(_ sequence: [(WireScrollPhase, WireMomentumPhase)]) -> ScrollGestureState {
            var state = ScrollGestureState()
            for (p, m) in sequence { state.note(PhasedScroll(dx: 1, dy: 1, phase: p, momentum: m)) }
            return state
        }
        let fingersEnd = PhasedScroll(dx: 0, dy: 0, phase: .cancelled, momentum: .none)
        let momentumEnd = PhasedScroll(dx: 0, dy: 0, phase: .none, momentum: .ended)

        #expect(!after([]).isOpen)
        for opening in [WireScrollPhase.mayBegin, .began, .changed, .stationary] {
            var state = after([(opening, .none)])
            #expect(state.fingersOpen && !state.momentumOpen, "\(opening)")
            #expect(state.close() == [fingersEnd])
            #expect(!state.isOpen && state.close().isEmpty, "closed once")
        }
        for closing in [WireScrollPhase.ended, .cancelled] {
            #expect(!after([(.began, .none), (.changed, .none), (closing, .none)]).isOpen, "\(closing)")
        }
        for opening in [WireMomentumPhase.began, .changed] {
            var state = after([(.began, .none), (.ended, .none), (.none, opening)])
            #expect(!state.fingersOpen && state.momentumOpen, "\(opening)")
            #expect(state.close() == [momentumEnd])
        }
        for closing in [WireMomentumPhase.ended, .cancelled] {
            #expect(!after([(.none, .began), (.none, .changed), (.none, closing)]).isOpen, "\(closing)")
        }
        var both = after([(.began, .none), (.none, .began)])
        #expect(both.close() == [fingersEnd, momentumEnd])
        // a gesture with no phases leaves nothing open
        #expect(!after([(.none, .none), (.none, .none)]).isOpen)
    }

    /// What counts as a release (the Host admits it as one, and a session's input lease ends an open
    /// gesture with one): a zero-delta end of the part that is open, nothing else.
    @Test func onlyAZeroDeltaEndOfWhatsOpenEndsIt() {
        var fingers = ScrollGestureState()
        fingers.note(PhasedScroll(dx: 3, dy: 4, phase: .began, momentum: .none))
        var coasting = ScrollGestureState()
        coasting.note(PhasedScroll(dx: 0, dy: 9, phase: .none, momentum: .began))
        let closed = ScrollGestureState()
        func scroll(_ p: WireScrollPhase, _ m: WireMomentumPhase, dy: Int16 = 0) -> PhasedScroll {
            PhasedScroll(dx: 0, dy: dy, phase: p, momentum: m)
        }
        #expect(fingers.ends(scroll(.cancelled, .none)) && fingers.ends(scroll(.ended, .none)))
        #expect(!fingers.ends(scroll(.cancelled, .none, dy: 5)), "with a delta it scrolls: not a release")
        #expect(!fingers.ends(scroll(.none, .ended)), "the momentum isn't the open part")
        #expect(!fingers.ends(scroll(.began, .none)) && !fingers.ends(scroll(.changed, .none)))
        #expect(coasting.ends(scroll(.none, .ended)) && coasting.ends(scroll(.none, .cancelled)))
        #expect(!coasting.ends(scroll(.cancelled, .none)), "the fingers aren't open")
        #expect(!closed.ends(scroll(.cancelled, .none)) && !closed.ends(scroll(.none, .ended)), "nothing open")
        // The lease's synthetic ends (darko-display `SyntheticRelease.scrollGestureEnd`): a = 0, b = 4 or 3 << 8.
        #expect(fingers.ends(PhasedScroll(a: 0, b: 4)) && coasting.ends(PhasedScroll(a: 0, b: 3 << 8)))
    }
}
