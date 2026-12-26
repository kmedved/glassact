@testable import GlassActSession
import Testing

/// When a still picture's display link rests, and what wakes it.
@Suite struct PresentIdleTests {
    private func ticks(_ idle: inout PresentIdle, _ count: Int, busy: Bool = false) -> Int {
        (0..<count).reduce(0) { arms, _ in arms + (idle.tick(busy: busy) ? 1 : 0) }
    }

    @Test func aStillPictureArmsOnceThenRests() {
        var idle = PresentIdle()
        var arms = ticks(&idle, PresentIdle.armAfter - 1)
        #expect(arms == 0 && !idle.resting)
        arms = ticks(&idle, 1)
        #expect(arms == 1 && !idle.resting)
        arms = ticks(&idle, PresentIdle.restAfter - PresentIdle.armAfter - 1)
        #expect(arms == 0 && !idle.resting)
        arms = ticks(&idle, 1_000)
        #expect(arms == 0 && idle.resting, "armed once a still spell")
    }

    @Test func aChangeWakesItOnce() {
        var idle = PresentIdle()
        _ = ticks(&idle, 100)
        let first = idle.wake(), second = idle.wake()
        #expect(first && !second)
        #expect(!idle.resting, "the full rate again")
        let arms = ticks(&idle, 100)
        #expect(arms == 1 && idle.resting, "and still again")
    }

    /// A word from the engine that went missing: the resting link's own tick finds the change.
    @Test func aTickThatFindsAChangeWakesItToo() {
        var idle = PresentIdle()
        _ = ticks(&idle, 100)
        let armed = idle.tick(busy: true)
        #expect(!armed && !idle.resting)
        let late = idle.wake()
        #expect(!late, "the tick presented it: the engine's word, landing after, presents nothing")
    }

    /// A key pressed over a resting picture: the link is at its full rate for the round trip, and what
    /// the key changed is still presented at once.
    @Test func inputWakesARestingLinkAndKeepsItArmed() {
        var idle = PresentIdle()
        _ = ticks(&idle, 100)
        idle.wakeForInput()
        #expect(!idle.resting)
        let arms = ticks(&idle, PresentIdle.restAfter - PresentIdle.armAfter - 1)
        #expect(arms == 0 && !idle.resting, "the engine is armed already; the full rate for as long as after a change")
        let landed = idle.wake()
        #expect(landed)
        _ = ticks(&idle, 100)
        idle.wakeForInput()
        _ = ticks(&idle, 100)
        #expect(idle.resting, "nothing came of it")
        let late = idle.wake()
        #expect(late)
    }

    @Test func inputOverABusyPictureChangesNothing() {
        var idle = PresentIdle()
        _ = ticks(&idle, PresentIdle.armAfter - 1)
        idle.wakeForInput()
        let early = idle.wake()
        #expect(!early, "not armed by a key")
        _ = ticks(&idle, PresentIdle.armAfter - 1)
        idle.wakeForInput()
        let arms = ticks(&idle, 1)
        #expect(arms == 1, "nor kept from arming")
    }

    /// 24 fps on a 120 Hz display: three presents a frame (the ring), two empty ticks. Every
    /// present starts on a tick.
    @Test func aMovingPictureNeverArms() {
        var idle = PresentIdle()
        for _ in 0..<100 {
            let arms = ticks(&idle, 3, busy: true) + ticks(&idle, 2)
            let early = idle.wake()
            #expect(arms == 0 && !early && !idle.resting)
        }
    }
}
