import CoreGraphics
@testable import GlassActSession
import Testing

/// Whose pointer the picture shows, and that it's one at a time.
@Suite struct CursorOwnershipTests {
    private typealias Presentation = CursorOwnership.Presentation
    private func shown(_ o: CursorOwnership, metadata: Bool = true, viewOnly: Bool = false, paused: Bool = false) -> Presentation {
        o.presentation(cursorMetadata: metadata, viewOnly: viewOnly, paused: paused)
    }

    @Test func theHostsPointerShowsUntilTheMouseMoves() {
        var o = CursorOwnership()
        o.hostReported(x: 10, y: 10, visible: true, nowUS: 0)
        #expect(shown(o) == Presentation(native: .blank, drawsHost: true))
        o.localMoved(nowUS: 1)
        #expect(shown(o) == Presentation(native: .host, drawsHost: false))
    }

    @Test func anEchoKeepsTheLocalPointer() {
        var o = CursorOwnership()
        for i in 0..<100 {
            o.localMoved(nowUS: UInt64(i) * 4_000)
            o.sent(x: i * 20, y: 500, nowUS: UInt64(i) * 4_000)
        }
        // A round trip later, a few pixels off (the Host's points), in the order they went.
        for i in 0..<100 {
            o.hostReported(x: i * 20 + 4, y: 496, visible: true, nowUS: UInt64(i) * 4_000 + 250_000)
            #expect(o.owner == .local)
        }
    }

    @Test func aMoveMadeElsewhereShowsTheHostsPointerUntilTheNextLocalOne() {
        var o = CursorOwnership()
        o.localMoved(nowUS: 0)
        o.sent(x: 100, y: 100, nowUS: 0)
        o.hostReported(x: 105, y: 100, visible: true, nowUS: 1_000)
        #expect(o.owner == .remote)
        o.localMoved(nowUS: 2_000)
        o.sent(x: 101, y: 100, nowUS: 2_000)
        #expect(o.owner == .local)
        o.hostReported(x: 101, y: 100, visible: true, nowUS: 3_000)
        #expect(o.owner == .local)
    }

    @Test func aPlaceLeftLongAgoIsNoEchoButTheLastOneIs() {
        var o = CursorOwnership()
        o.localMoved(nowUS: 0)
        o.sent(x: 100, y: 100, nowUS: 0)
        o.sent(x: 900, y: 900, nowUS: 10_000)
        o.hostReported(x: 900, y: 900, visible: true, nowUS: 60_000_000)
        #expect(o.owner == .local, "the pointer rests where it was sent")
        var slow = o
        slow.hostReported(x: 100, y: 100, visible: true, nowUS: 600_000, rttUS: 700_000)
        #expect(slow.owner == .local, "still on its way back over a slow path")
        o.hostReported(x: 100, y: 100, visible: true, nowUS: 600_000)
        #expect(o.owner == .remote)
    }

    @Test func aNewShapeOrAFullRingChangesNothing() {
        var o = CursorOwnership()
        o.hostReported(x: 5, y: 5, visible: true, nowUS: 0)
        o.localMoved(nowUS: 1)
        o.hostReported(x: 5, y: 5, visible: true, nowUS: 2) // a CURSOR_IMAGE: the same position again
        #expect(o.owner == .local)
        for i in 0..<(CursorOwnership.capacity * 2 + 7) { o.sent(x: i * 10, y: 0, nowUS: 3) }
        let last = CursorOwnership.capacity * 2 + 6
        o.hostReported(x: last * 10, y: 0, visible: true, nowUS: 4)
        o.hostReported(x: (last - 100) * 10, y: 0, visible: true, nowUS: 4)
        #expect(o.owner == .local)
        o.hostReported(x: 0, y: 0, visible: true, nowUS: 4)
        #expect(o.owner == .remote, "overwritten")
    }

    /// Nothing is drawn as the pointer leaves, nor as its last moves come back, until the Host moves its own.
    @Test func leavingHidesTheHostsPointerUntilItMoves() {
        var o = CursorOwnership()
        o.hostReported(x: 5, y: 5, visible: true, nowUS: 0)
        o.left()
        #expect(!shown(o).drawsHost)
        o.localMoved(nowUS: 1)
        o.sent(x: 700, y: 20, nowUS: 1)
        o.left()
        o.hostReported(x: 700, y: 20, visible: true, nowUS: 200_000)
        #expect(!shown(o).drawsHost)
        o.hostReported(x: 300, y: 20, visible: true, nowUS: 210_000)
        #expect(shown(o).drawsHost)
    }

    @Test func aPointerHiddenByTypingComesBackAsTheMouseMoves() {
        var o = CursorOwnership()
        o.localMoved(nowUS: 0)
        o.sent(x: 100, y: 100, nowUS: 0)
        o.hostReported(x: 100, y: 100, visible: true, nowUS: 50_000)
        o.hostReported(x: 100, y: 100, visible: false, nowUS: 5_000_000)
        #expect(shown(o) == Presentation(native: .blank, drawsHost: false), "hidden, still this one's")
        o.localMoved(nowUS: 6_000_000)
        o.sent(x: 120, y: 100, nowUS: 6_000_000)
        #expect(shown(o).native == .host, "without waiting for the Host")
        o.hostReported(x: 120, y: 100, visible: true, nowUS: 6_050_000)
        #expect(shown(o).native == .host)
    }

    /// A Host that keeps its pointer hidden however it moves (a full-screen video): no flicker.
    @Test func aPointerTheHostKeepsHiddenStaysHidden() {
        var o = CursorOwnership()
        o.localMoved(nowUS: 0)
        o.sent(x: 100, y: 100, nowUS: 0)
        o.hostReported(x: 100, y: 100, visible: false, nowUS: 1_000)
        o.localMoved(nowUS: 10_000)
        o.sent(x: 200, y: 100, nowUS: 10_000)
        o.hostReported(x: 200, y: 100, visible: false, nowUS: 60_000)
        o.localMoved(nowUS: 70_000)
        #expect(shown(o).native == .blank)
        o.sent(x: 300, y: 100, nowUS: 70_000)
        o.hostReported(x: 300, y: 100, visible: true, nowUS: 120_000)
        #expect(shown(o).native == .host)
    }

    @Test func autoScaleCarriesThePlacesSentOver() {
        var o = CursorOwnership()
        o.localMoved(nowUS: 0)
        o.sent(x: 2001, y: 1001, nowUS: 0)
        o.rescale(from: (3840, 2160), to: (1920, 1080))
        o.hostReported(x: 1000, y: 500, visible: true, nowUS: 9_000_000)
        #expect(o.owner == .local)
    }

    /// In every state at most one pointer: the Mac's own is blank wherever the Host's is drawn, but
    /// for a session that only watches.
    @Test func onePointerAtATime() {
        var remote = CursorOwnership()
        remote.hostReported(x: 1, y: 1, visible: true, nowUS: 0)
        var local = remote
        local.localMoved(nowUS: 1)
        for o in [remote, local] {
            #expect(shown(o, paused: true) == Presentation(native: .arrow, drawsHost: false))
            #expect(shown(o, metadata: false) == Presentation(native: .blank, drawsHost: false), "it's in the pixels")
            #expect(shown(o, viewOnly: true) == Presentation(native: .arrow, drawsHost: true))
            #expect(shown(o).drawsHost == (shown(o).native == .blank))
        }
    }
}

// (nested, so that a filter on this file's name runs them)
extension CursorOwnershipTests {
    @Suite struct HostCursorGeometryTests {
        @Test func aRetinaPointerIsItsOwnSizeInPoints() {
            let g = HostCursorGeometry(pixelWidth: 56, pixelHeight: 80, hotspot: CGPoint(x: 10, y: 9), scale: 2)
            #expect(g.size == CGSize(width: 28, height: 40))
            #expect(g.hotSpot == CGPoint(x: 5, y: 4.5))
        }

        @Test func theHotSpotStaysInsideAndNoScaleIsOne() {
            let g = HostCursorGeometry(pixelWidth: 32, pixelHeight: 32, hotspot: CGPoint(x: 90, y: -4), scale: 0)
            #expect(g.size == CGSize(width: 32, height: 32))
            #expect(g.hotSpot == CGPoint(x: 32, y: 0))
        }
    }

    @Suite struct MoveCapTests {
        @Test func aFastMouseSendsOneMoveAnIntervalAndNeverLosesTheLast() {
            var cap = MoveCap()
            var sent: [(x: Int, atUS: UInt64)] = []
            var flushAtUS: UInt64?
            for x in 0..<100 { // 1000 Hz
                let now = UInt64(x) * 1_000
                if let due = flushAtUS, due <= now {
                    if let held = cap.takeHeld(nowUS: due) { sent.append((held.x, due)) }
                    flushAtUS = nil
                }
                switch cap.move(x: x, y: 0, nowUS: now) {
                case .send: sent.append((x, now))
                case let .hold(flushInUS): if let flushInUS { flushAtUS = now + flushInUS }
                }
            }
            if let due = flushAtUS, let held = cap.takeHeld(nowUS: due) { sent.append((held.x, due)) }
            #expect(sent.first?.x == 0 && sent.last?.x == 99)
            #expect(zip(sent, sent.dropFirst()).allSatisfy { $1.atUS - $0.atUS >= 4_000 && $1.x > $0.x })
            #expect(sent.count == 26)
        }

        /// A click takes the held move out first; one timer covers the moves held after it's set.
        @Test func theHeldMoveGoesOnceBeforeAClick() {
            var cap = MoveCap()
            #expect(cap.move(x: 1, y: 1, nowUS: 10_000) == .send)
            #expect(cap.move(x: 2, y: 1, nowUS: 11_000) == .hold(flushInUS: 3_000))
            #expect(cap.move(x: 3, y: 1, nowUS: 12_000) == .hold(flushInUS: nil))
            let held = cap.takeHeld(nowUS: 12_500), again = cap.takeHeld(nowUS: 14_000)
            #expect(held?.x == 3 && held?.y == 1 && again == nil, "the timer then finds nothing")
            #expect(cap.move(x: 4, y: 1, nowUS: 13_000) == .hold(flushInUS: 3_500))
            cap.sent(x: 5, y: 1, nowUS: 13_500)
            #expect(cap.takeHeld(nowUS: 17_000) == nil, "older than the click that went")
        }

        @Test func aRepeatedPlaceIsntHeldAndADiscardedOneIsGone() {
            var cap = MoveCap()
            #expect(cap.move(x: 1, y: 1, nowUS: 0) == .send)
            #expect(cap.move(x: 1, y: 1, nowUS: 100) == .hold(flushInUS: nil), "AppKit's second delivery of one event")
            #expect(cap.takeHeld(nowUS: 4_000) == nil)
            #expect(cap.move(x: 1, y: 1, nowUS: 4_000) == .send)
            #expect(cap.move(x: 2, y: 1, nowUS: 5_000) == .hold(flushInUS: 3_000))
            cap.discardHeld()
            #expect(cap.takeHeld(nowUS: 8_000) == nil)
        }

        @Test func theEnvironmentSetsIt() {
            #expect(MoveCap(environment: nil).intervalUS == 4_000)
            #expect(MoveCap(environment: "8").intervalUS == 8_000)
            #expect(MoveCap(environment: "nonsense").intervalUS == 4_000)
            #expect(MoveCap(environment: "-1").intervalUS == 4_000)
            var off = MoveCap(environment: "0")
            #expect(off.move(x: 1, y: 1, nowUS: 0) == .send && off.move(x: 2, y: 1, nowUS: 0) == .send)
        }
    }
}
