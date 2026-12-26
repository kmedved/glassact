public import QuartzCore

/// §5 present path: when a still picture's display link rests, shared by the canvases. Main thread.
///
/// After `armAfter` ticks in a row with nothing to blit, the canvas asks the engine to say when
/// the next change lands (`ViewerEngine.armPresentPending`) and presents that one at once rather
/// than at the next tick. The presenter's surfaces have all caught up by then, and the one it
/// writes left the screen ticks ago. After `restAfter` the link also drops to `restingRate` until
/// something changes. It never stops: a tick that finds a change wakes it too, so a missed word
/// from the engine costs a tenth of a second. Input wakes it ahead of its answer (`wakeForInput`).
/// A moving picture reaches neither, and starts its presents on ticks.
public struct PresentIdle: Sendable {
    /// Soon enough for each key of steady typing (six a second at 60 Hz, 13 at 120), and past a
    /// video's gaps: at 24 fps on a 120 Hz display three of a frame's five ticks blit (the ring
    /// catching up) and two are empty.
    static let armAfter = 6
    static let restAfter = 30
    public static let restingRate = CAFrameRateRange(minimum: 8, maximum: 15, preferred: 10)

    private var emptyTicks = 0

    /// The display link belongs at `restingRate`.
    public var resting: Bool { emptyTicks >= Self.restAfter }

    public init() {}

    /// A display tick. `busy`: there's something to blit, or a present in flight. True: arm the
    /// engine, once as the picture goes still.
    public mutating func tick(busy: Bool) -> Bool {
        emptyTicks = busy ? 0 : emptyTicks + 1
        return emptyTicks == Self.armAfter
    }

    /// The engine told of a change. True: present it now. False: a tick got to it first.
    public mutating func wake() -> Bool {
        defer { emptyTicks = 0 }
        return emptyTicks >= Self.armAfter
    }

    /// The person clicked, typed, scrolled or dragged: what it changes is a round trip away, and the
    /// link goes back to its full rate now, not as that lands (a resting one takes a few milliseconds
    /// to come up). The engine stays armed, so the change is still presented at once.
    public mutating func wakeForInput() {
        emptyTicks = min(emptyTicks, Self.armAfter)
    }
}
