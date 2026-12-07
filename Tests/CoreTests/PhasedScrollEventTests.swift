#if os(macOS)
import CoreGraphics
#endif
import Foundation
import Testing
@testable import GlassActCore
import GlassActTestSupport
import GlassActWire

/// The Host's side of INPUT kind 8 (§3.8, darko-display Wave 8.1): the Quartz fields a phased
/// scroll posts with, the gesture a session that ends mid-scroll ends, and the engine passing it on.
@Suite struct PhasedScrollEventTests {
    static let scrollPhase: [WireScrollPhase: Int64] = [
        .none: 0, .began: 1, .changed: 2, .stationary: 2, .ended: 4, .cancelled: 8, .mayBegin: 128,
    ]
    static let momentumPhase: [WireMomentumPhase: Int64] = [.none: 0, .began: 1, .changed: 2, .ended: 3, .cancelled: 3]

    /// Each wire phase to Quartz's value, for every combination.
    @Test func everyPhaseMapsToQuartzs() {
        for phase in WireScrollPhase.allCases {
            for momentum in WireMomentumPhase.allCases {
                let scroll = PhasedScroll(dx: 3, dy: -4, phase: phase, momentum: momentum)
                #expect(scroll.cgScrollPhase == Self.scrollPhase[phase], "\(phase)")
                #expect(scroll.cgMomentumPhase == Self.momentumPhase[momentum], "\(momentum)")
            }
        }
        #if os(macOS)
        // the numbers are Quartz's own
        #expect(Self.scrollPhase[.began] == Int64(CGScrollPhase.began.rawValue))
        #expect(Self.scrollPhase[.changed] == Int64(CGScrollPhase.changed.rawValue))
        #expect(Self.scrollPhase[.ended] == Int64(CGScrollPhase.ended.rawValue))
        #expect(Self.scrollPhase[.cancelled] == Int64(CGScrollPhase.cancelled.rawValue))
        #expect(Self.scrollPhase[.mayBegin] == Int64(CGScrollPhase.mayBegin.rawValue))
        #expect(Self.momentumPhase[.none] == Int64(CGMomentumScrollPhase.none.rawValue))
        #expect(Self.momentumPhase[.began] == Int64(CGMomentumScrollPhase.begin.rawValue))
        #expect(Self.momentumPhase[.changed] == Int64(CGMomentumScrollPhase.continuous.rawValue))
        #expect(Self.momentumPhase[.ended] == Int64(CGMomentumScrollPhase.end.rawValue))
        #endif
    }

    #if os(macOS)
    /// The event carries them: continuous, both phases, kind 7's deltas (wheel 1 vertical).
    @Test func theEventCarriesThePhases() throws {
        for phase in WireScrollPhase.allCases {
            for momentum in WireMomentumPhase.allCases {
                let scroll = PhasedScroll(dx: -12, dy: 34, phase: phase, momentum: momentum)
                let event = try #require(scroll.makeCGEvent())
                #expect(event.type == .scrollWheel)
                #expect(event.getIntegerValueField(.scrollWheelEventIsContinuous) == 1)
                #expect(event.getIntegerValueField(.scrollWheelEventScrollPhase) == scroll.cgScrollPhase, "\(phase)")
                #expect(event.getIntegerValueField(.scrollWheelEventMomentumPhase) == scroll.cgMomentumPhase, "\(momentum)")
                #expect(event.getIntegerValueField(.scrollWheelEventPointDeltaAxis1) == 34)
                #expect(event.getIntegerValueField(.scrollWheelEventPointDeltaAxis2) == -12)
            }
        }
    }

    /// A session that ends mid-gesture (the connection dropped: no end will come) ends it: the
    /// fingers' gesture cancelled, the momentum ended, without a delta; then nothing is open, and a
    /// finished gesture leaves nothing to end.
    @Test func aSessionThatEndsMidGestureEndsIt() {
        func phases(_ events: [CGEvent]) -> [[Int64]] {
            events.map { [$0.getIntegerValueField(.scrollWheelEventScrollPhase),
                          $0.getIntegerValueField(.scrollWheelEventMomentumPhase),
                          $0.getIntegerValueField(.scrollWheelEventPointDeltaAxis1),
                          $0.getIntegerValueField(.scrollWheelEventIsContinuous)] }
        }
        var posted: [CGEvent] = []
        var poster = PhasedScrollPoster()
        poster.post(PhasedScroll(dx: 0, dy: 0, phase: .began, momentum: .none)) { posted.append($0) }
        poster.post(PhasedScroll(dx: 0, dy: 9, phase: .changed, momentum: .none)) { posted.append($0) }
        #expect(posted.count == 2 && poster.gesture.fingersOpen)
        posted = []
        #expect(poster.endOpenGesture { posted.append($0) } == 1)
        #expect(phases(posted) == [[8, 0, 0, 1]], "cancelled, no delta")
        #expect(!poster.gesture.isOpen)
        #expect(poster.endOpenGesture { posted.append($0) } == 0 && posted.count == 1, "ended once")

        // mid-momentum
        poster.post(PhasedScroll(dx: 0, dy: 0, phase: .ended, momentum: .none)) { _ in }
        poster.post(PhasedScroll(dx: 0, dy: 20, phase: .none, momentum: .began)) { _ in }
        posted = []
        #expect(poster.endOpenGesture { posted.append($0) } == 1)
        #expect(phases(posted) == [[0, 3, 0, 1]], "momentum end")

        // fingers down again while the last momentum coasts: both end, the fingers first
        poster.post(PhasedScroll(dx: 0, dy: 3, phase: .none, momentum: .changed)) { _ in }
        poster.post(PhasedScroll(dx: 0, dy: 0, phase: .mayBegin, momentum: .none)) { _ in }
        posted = []
        #expect(poster.endOpenGesture { posted.append($0) } == 2)
        #expect(phases(posted) == [[8, 0, 0, 1], [0, 3, 0, 1]])

        // a whole flick, ended as it should: nothing to end
        for s in [PhasedScroll(dx: 0, dy: 2, phase: .began, momentum: .none),
                  PhasedScroll(dx: 0, dy: 0, phase: .ended, momentum: .none),
                  PhasedScroll(dx: 0, dy: 5, phase: .none, momentum: .began),
                  PhasedScroll(dx: 0, dy: 0, phase: .none, momentum: .ended)] {
            poster.post(s) { _ in }
        }
        posted = []
        #expect(poster.endOpenGesture { posted.append($0) } == 0 && posted.isEmpty)
    }
    #endif

    /// The engine takes kind 8: it hands it to the app (and its filter) as sent, and one that
    /// scrolls opens an input → update measurement, as kind 7 does; a phase boundary without a
    /// delta doesn't.
    @Test func theEngineTakesAPhasedScroll() {
        for (scroll, counts) in [(PhasedScroll(dx: 0, dy: 5, phase: .changed, momentum: .none), true),
                                 (PhasedScroll(dx: -300, dy: 32_767, phase: .ended, momentum: .cancelled), true),
                                 (PhasedScroll(dx: -1, dy: 0, phase: .none, momentum: .changed), true),
                                 (PhasedScroll(dx: 0, dy: 0, phase: .ended, momentum: .none), false),
                                 (PhasedScroll(dx: 0, dy: 0, phase: .none, momentum: .ended), false)] {
            var rng = SplitMix64(seed: 8102)
            let (host, _) = makeRunningHost(width: 256, height: 192)
            var filtered: [[Int64]] = []
            var injected: [[Int]] = []
            host.onFilterInput = { kind, x, y, a, b in
                filtered.append([Int64(kind), Int64(x), Int64(y), Int64(a), Int64(b)])
                return true
            }
            host.onInput = { kind, x, y, a, b in injected.append([kind, x, y, a, b]) }
            var frame = TestFrame(width: 256, height: 192)
            frame.fillRandom(&rng)
            frame.encode(host: host, dirtyRects: nil, nowUS: 10_000)
            host.handleControl(Data(scroll.input(x: 10, y: 10).encoded()), nowUS: 100_000)
            #expect(injected == [[8, 10, 10, Int(scroll.a), Int(scroll.b)]])
            #expect(filtered == [[8, 10, 10, Int64(scroll.a), Int64(scroll.b)]])
            #expect(PhasedScroll(a: Int32(truncatingIfNeeded: injected.first?[3] ?? 0),
                                 b: Int32(truncatingIfNeeded: injected.first?[4] ?? 0)) == scroll)
            frame.fillRect(x: 0, y: 0, w: 64, h: 64, &rng)
            frame.encode(host: host, dirtyRects: nil, nowUS: 130_000)
            #expect(host.stats.inputUpdateCount == (counts ? 1 : 0), "\(scroll)")
            #expect(host.stats.inputUpdateUSSum == (counts ? 30_000 : 0), "\(scroll)")
        }
    }
}
