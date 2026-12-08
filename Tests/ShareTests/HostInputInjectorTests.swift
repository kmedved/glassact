import Foundation
import Testing
import GlassActWire
@testable import GlassActShare

/// darko-display Wave 10B, input injection on a queue of its own (`HostInputInjector`,
/// `RuntimeToggle.hostInputInjectionQueue`): every post in the order its input arrived, at the
/// mapping the engine's queue had then, with the held keys, buttons and trackpad gesture kept on
/// that queue; inline (the toggle off) as before, on the caller's.
@Suite struct HostInputInjectorTests {
    /// Records every post, optionally slowly (the window server busy), or holding one post until
    /// let go (`holdNextPost`: the window server stuck, the injector's queue filling behind it).
    final class Recorder: HostInputPoster, @unchecked Sendable {
        let lock = NSLock()
        var posts: [String] = []
        var delayUS: UInt32 = 0
        var denyKinds: Set<Int> = []
        var postingThreads: Set<String> = []
        /// The display's scale as measured now (nil: the mapping's fallback).
        var measuredScale: Double?
        /// The Host's policy for a key made view only: nothing, releases included.
        var viewOnly = false
        var holdNextPost = false
        /// Quartz can't make these (`postMouse`, `postScroll`, `postKey`, `postKeyRelease` answer false):
        /// "mouse", "scroll", "key", "release".
        var failing: Set<String> = []
        /// Every `buttonDropped`, in order.
        var buttonDrops: [String] = []
        let held = DispatchSemaphore(value: 0)
        let letGo = DispatchSemaphore(value: 0)
        private func record(_ s: String) {
            let hold = lock.withLock { () -> Bool in
                defer { holdNextPost = false }
                return holdNextPost
            }
            if hold {
                held.signal()
                letGo.wait()
            }
            if delayUS > 0 { usleep(delayUS) }
            lock.withLock {
                posts.append(s)
                postingThreads.insert(Thread.isMainThread ? "main" : String(cString: __dispatch_queue_get_label(nil)))
            }
        }
        var recorded: [String] { lock.withLock { posts } }
        func admit(rawKind: UInt8, kind: Int, x: Int, y: Int, a: Int, b: Int, release: Bool, gestureEnd: Bool) -> Bool {
            lock.withLock { !viewOnly && (!denyKinds.contains(kind) || release) }
        }
        func admitText(_ text: String) -> Bool { lock.withLock { !viewOnly } }
        func scale(for mapping: HostInputInjector.Mapping) -> Double {
            lock.withLock { measuredScale } ?? mapping.fallbackScale
        }
        private func fails(_ what: String) -> Bool { lock.withLock { failing.contains(what) } }
        func postMouse(_ event: HostInputInjector.MouseEvent, button: Int, x: Double, y: Double, clickState: Int64) -> Bool {
            guard !fails("mouse") else { return false }
            record("mouse \(event) b\(button) \(Int(x)),\(Int(y)) c\(clickState)")
            return true
        }
        func postScroll(pixels: Bool, wheel1: Int32, wheel2: Int32) -> Bool {
            guard !fails("scroll") else { return false }
            record("scroll \(pixels ? "px" : "lines") \(wheel1),\(wheel2)")
            return true
        }
        func postPhasedScroll(_ scroll: PhasedScroll) -> Bool {
            record("phased \(scroll.phase) \(scroll.momentum) \(scroll.dx),\(scroll.dy)")
            return true
        }
        func postKey(code: Int, down: Bool, repeated: Bool, modifiers: UInt32) -> Bool {
            guard !fails("key") else { return false }
            record("key \(code) \(down ? "down" : "up")\(repeated ? " repeat" : "") m\(modifiers)")
            return true
        }
        func postKeyRelease(code: Int) -> Bool {
            guard !fails("release") else { return false }
            record("release key \(code)")
            return true
        }
        func postText(_ text: String) { record("text \(text)") }
        func releasedHeldInput(keys: [Int], mouseButtons: Int, gestureEvents: Int, reason: String) {
            record("released \(keys) m\(mouseButtons) g\(gestureEvents) \(reason)")
        }
        func buttonDropped(down: Bool, button: Int, reason: HostInputInjector.DropReason, arrivedGeneration: UInt64,
                           generation: UInt64) {
            lock.withLock {
                buttonDrops.append("\(down ? "down" : "up") b\(button) \(reason.logName) \(arrivedGeneration)/\(generation)")
            }
        }
        var droppedButtons: [String] { lock.withLock { buttonDrops } }
    }

    /// A display shared at the origin, 2 canvas pixels a point; `x` moves its origin.
    static func mapping(x: Double = 0, width: Int = 2000) -> HostInputInjector.Mapping {
        .init(originX: x, originY: 0, width: width, height: 1000, singleWindow: false, fallbackScale: 2)
    }

    /// From the engine's queue, a click, a drag, a resize (the mapping moves), more input and a
    /// synthetic release, all through a poster 20 ms a post: the posts come in arrival order on the
    /// injector's queue, each at its own arrival's mapping, while the engine's queue never waits.
    @Test func postsInArrivalOrderAtEachArrivalsMappingWithoutHoldingTheCaller() {
        let poster = Recorder()
        poster.delayUS = 20_000
        let injector = HostInputInjector(queue: DispatchQueue(label: "test.input"), poster: poster)
        let engine = DispatchQueue(label: "test.engine")
        var callerUS: UInt64 = 0
        engine.sync {
            let t0 = DispatchTime.now().uptimeNanoseconds
            injector.input(kind: 2, x: 100, y: 100, a: 1, b: 0, mapping: Self.mapping())        // down
            injector.input(kind: 1, x: 300, y: 100, a: 0, b: 0, mapping: Self.mapping())        // drag
            injector.input(kind: 1, x: 300, y: 100, a: 0, b: 0, mapping: Self.mapping(x: 1000)) // after a display pick
            injector.input(kind: 3, x: 5000, y: 100, a: 1, b: 0, mapping: Self.mapping(x: 1000)) // up, past the picture
            injector.input(kind: 5, x: 55, y: 0, a: 0x100000, b: 0, mapping: Self.mapping())   // ⌘ down
            injector.text("hi")
            injector.syntheticRelease(kind: 6, x: 55, y: 0, a: 0, b: 0, mapping: Self.mapping()) // the lease lets ⌘ go
            injector.syntheticRelease(kind: 6, x: 55, y: 0, a: 0, b: 0, mapping: Self.mapping()) // nothing held now
            callerUS = (DispatchTime.now().uptimeNanoseconds - t0) / 1000
        }
        #expect(callerUS < 20_000, "the engine's queue doesn't wait for the posts (\(callerUS) µs)")
        injector.drain()
        #expect(poster.recorded == [
            "mouse down b0 50,50 c1",
            "mouse dragged b0 150,50 c1",
            "mouse dragged b0 1150,50 c1",
            "mouse up b0 1999,50 c1", // (kept on the picture: x 3998 of 2000 pixels clamps to its last)
            "key 55 down m1048584",
            "text hi",
            "key 55 up m0",
        ])
        #expect(poster.lock.withLock { poster.postingThreads } == ["test.input"])
        #expect(injector.keysDown.isEmpty && injector.mouseButtonsDown == 0)
    }

    /// Inline (the toggle off): each post happens before the call returns, on the caller's queue.
    @Test func inlineEveryPostIsDoneBeforeTheCallReturns() {
        let poster = Recorder()
        let injector = HostInputInjector(queue: nil, poster: poster)
        injector.input(kind: 2, x: 10, y: 10, a: 2, b: 1, mapping: Self.mapping())
        #expect(poster.recorded == ["mouse down b1 5,5 c2"])
        injector.input(kind: 1, x: 20, y: 10, a: 0, b: 0, mapping: Self.mapping())
        #expect(poster.recorded.last == "mouse dragged b1 10,5 c2", "a held right button drags")
        injector.input(kind: 3, x: 20, y: 10, a: 2, b: 1, mapping: Self.mapping())
        injector.input(kind: 1, x: 30, y: 10, a: 0, b: 0, mapping: Self.mapping())
        #expect(poster.recorded.last == "mouse moved b0 15,5 c0")
        injector.input(kind: 5, x: 0, y: 0, a: 0, b: 0, mapping: Self.mapping())
        injector.input(kind: 5, x: 0, y: 0, a: 0, b: 0, mapping: Self.mapping())
        #expect(poster.recorded.suffix(2) == ["key 0 down m0", "key 0 down repeat m0"], "a second down is a repeat")
    }

    /// A denied input changes nothing held; a release of what this session holds always goes.
    @Test func aDeniedInputHoldsNothingAReleaseAlwaysGoes() {
        let poster = Recorder()
        let injector = HostInputInjector(queue: nil, poster: poster)
        injector.input(kind: 5, x: 12, y: 0, a: 0, b: 0, mapping: Self.mapping())
        poster.denyKinds = [5, 6, 2]
        injector.input(kind: 5, x: 13, y: 0, a: 0, b: 0, mapping: Self.mapping())
        injector.input(kind: 2, x: 0, y: 0, a: 1, b: 0, mapping: Self.mapping())
        #expect(injector.keysDown == [12] && injector.mouseButtonsDown == 0, "denied: nothing held")
        injector.input(kind: 6, x: 12, y: 0, a: 0, b: 0, mapping: Self.mapping())
        #expect(poster.recorded == ["key 12 down m0", "key 12 up m0"], "the release went")
        #expect(injector.keysDown.isEmpty)
    }

    /// The session's end lets go of every held key and button at the pointer, and ends the open
    /// trackpad gesture; without Accessibility it only forgets them.
    @Test func releaseAllLetsGoOfEverythingHeld() {
        let poster = Recorder()
        let injector = HostInputInjector(queue: DispatchQueue(label: "test.input.release"), poster: poster)
        injector.input(kind: 5, x: 56, y: 0, a: 0, b: 0, mapping: Self.mapping())
        injector.input(kind: 5, x: 3, y: 0, a: 0, b: 0, mapping: Self.mapping())
        injector.input(kind: 2, x: 0, y: 0, a: 1, b: 2, mapping: Self.mapping())
        let began = PhasedScroll(dx: 0, dy: -3, phase: .began, momentum: .none)
        injector.input(kind: 8, x: 0, y: 0, a: Int(began.a), b: Int(began.b), mapping: Self.mapping())
        injector.drain() // (posted: input still waiting when the session ends posts nothing but releases)
        injector.releaseAll(reason: "session ended", mayPost: { true }, pointer: { (7, 9) })
        injector.drain()
        #expect(Array(poster.recorded.suffix(5)) == [
            "phased cancelled none 0,0",
            "release key 3",
            "release key 56",
            "mouse up b2 7,9 c0",
            "released [3, 56] m4 g1 session ended",
        ])
        #expect(injector.keysDown.isEmpty && injector.mouseButtonsDown == 0 && !injector.gesture.isOpen)

        let quiet = Recorder()
        let other = HostInputInjector(queue: nil, poster: quiet)
        other.input(kind: 5, x: 3, y: 0, a: 0, b: 0, mapping: Self.mapping())
        other.releaseAll(reason: "x", mayPost: { false }, pointer: { (0, 0) })
        #expect(quiet.recorded == ["key 3 down m0"] && other.keysDown.isEmpty, "no Accessibility: forgotten, not posted")
    }

    /// The first post is stuck (the window server busy) while the engine's queue goes on: a click
    /// arrives, then a drag, then the display's scale changes and its picture moves (a resize), then
    /// the up. Each posts at its arrival's whole transform: the drag at the old scale though the
    /// display measures the new one when it posts, the up at the new mapping and scale.
    @Test func aResizeBehindAStuckPostMovesOnlyWhatCameAfterIt() {
        let poster = Recorder()
        let injector = HostInputInjector(queue: DispatchQueue(label: "test.input.resize"), poster: poster)
        poster.holdNextPost = true
        injector.input(kind: 2, x: 100, y: 100, a: 1, b: 0, mapping: Self.mapping())  // down, stuck posting
        poster.held.wait()
        injector.input(kind: 1, x: 300, y: 100, a: 0, b: 0, mapping: Self.mapping())  // drag, waiting
        poster.lock.withLock { poster.measuredScale = 1 }                              // the resize
        injector.input(kind: 3, x: 300, y: 100, a: 1, b: 0, mapping: Self.mapping(x: 500, width: 1000))
        poster.letGo.signal()
        injector.drain()
        #expect(poster.recorded == [
            "mouse down b0 50,50 c1",
            "mouse dragged b0 150,50 c1", // (its arrival's scale, 2)
            "mouse up b0 800,100 c1",     // (500 + 300 at 1 pixel a point)
        ])
    }

    /// The input lease's generation changes (`invalidate`) while a post is stuck: what waited
    /// behind it posts nothing — a key down, a click, typed text, a pointer placement — except the
    /// release of what the session holds; the lease's release asked after it lets go of nothing
    /// more (the dropped key down was never pressed).
    @Test func anInvalidationDropsWhatWaitedButNotItsReleases() {
        let poster = Recorder()
        let injector = HostInputInjector(queue: DispatchQueue(label: "test.input.invalidate"), poster: poster)
        poster.holdNextPost = true
        injector.input(kind: 5, x: 12, y: 0, a: 0, b: 0, mapping: Self.mapping()) // stuck posting
        poster.held.wait()
        injector.input(kind: 5, x: 13, y: 0, a: 0, b: 0, mapping: Self.mapping())
        injector.input(kind: 2, x: 10, y: 10, a: 1, b: 0, mapping: Self.mapping())
        injector.text("late")
        injector.placePointer(x: 1, y: 1, mayPost: { true })
        injector.input(kind: 6, x: 12, y: 0, a: 0, b: 0, mapping: Self.mapping()) // releases the held key
        injector.invalidate()
        injector.syntheticRelease(kind: 6, x: 13, y: 0, a: 0, b: 0, mapping: Self.mapping())
        injector.input(kind: 5, x: 14, y: 0, a: 0, b: 0, mapping: Self.mapping()) // the new generation's
        poster.letGo.signal()
        injector.drain()
        #expect(poster.recorded == ["key 12 down m0", "key 12 up m0", "key 14 down m0"])
        #expect(injector.staleDropped == 4)
        // (Wave 11: the click's down, the one button among them, told for the immediate line, with its fence)
        #expect(injector.drops == .init(stale: 4, refused: 0, postFailed: 0))
        #expect(poster.droppedButtons == ["down b0 stale 0/1"])
        #expect(injector.keysDown == [14] && injector.mouseButtonsDown == 0)
    }

    /// Made view only while a post is stuck: typed text and input that waited post nothing, the
    /// release of everything lets go of what was pressed, and text or input after it is refused in
    /// its turn (the policy is asked right before each post, not when it arrived).
    @Test func aViewOnlySwitchPostsNothingThatWaitedAndLetsGo() {
        let poster = Recorder()
        let injector = HostInputInjector(queue: DispatchQueue(label: "test.input.viewonly"), poster: poster)
        poster.holdNextPost = true
        injector.input(kind: 5, x: 12, y: 0, a: 0, b: 0, mapping: Self.mapping()) // stuck posting
        poster.held.wait()
        injector.text("secret")
        injector.input(kind: 5, x: 14, y: 0, a: 0, b: 0, mapping: Self.mapping())
        poster.lock.withLock { poster.viewOnly = true } // (main: the policy changes at once)
        injector.text("after the switch")              // (arrived before the release of everything)
        injector.releaseAll(reason: "made view only", mayPost: { true }, pointer: { (0, 0) })
        injector.text("later")
        injector.input(kind: 5, x: 15, y: 0, a: 0, b: 0, mapping: Self.mapping())
        poster.letGo.signal()
        injector.drain()
        #expect(poster.recorded == ["key 12 down m0", "release key 12", "released [12] m0 g0 made view only"])
        #expect(injector.keysDown.isEmpty)
    }

    /// A session ends while a post is stuck and a new one begins: the old session's drag and text
    /// post nothing, its release of everything lets go of the button, and the new session's input
    /// posts after it.
    @Test func aReconnectDropsTheLastSessionsWaitingInput() {
        let poster = Recorder()
        let injector = HostInputInjector(queue: DispatchQueue(label: "test.input.reconnect"), poster: poster)
        poster.holdNextPost = true
        injector.input(kind: 2, x: 100, y: 100, a: 1, b: 0, mapping: Self.mapping()) // stuck posting
        poster.held.wait()
        injector.input(kind: 1, x: 300, y: 100, a: 0, b: 0, mapping: Self.mapping())
        injector.text("old")
        injector.releaseAll(reason: "session ended", mayPost: { true }, pointer: { (7, 9) })
        injector.input(kind: 5, x: 20, y: 0, a: 0, b: 0, mapping: Self.mapping()) // the new session's
        poster.letGo.signal()
        injector.drain()
        #expect(poster.recorded == [
            "mouse down b0 50,50 c1",
            "mouse up b0 7,9 c0",
            "released [] m1 g0 session ended",
            "key 20 down m0",
        ])
        #expect(injector.staleDropped == 2 && injector.keysDown == [20] && injector.mouseButtonsDown == 0)
    }

    /// A button index past 2 posts as the left button (as ever) and is held as the left: the
    /// release of everything lets go of it.
    @Test func aButtonPastTwoIsHeldAsTheLeftItPosts() {
        let poster = Recorder()
        let injector = HostInputInjector(queue: nil, poster: poster)
        injector.input(kind: 2, x: 10, y: 10, a: 1, b: 5, mapping: Self.mapping())
        #expect(poster.recorded == ["mouse down b0 5,5 c1"] && injector.mouseButtonsDown == 1)
        injector.releaseAll(reason: "session ended", mayPost: { true }, pointer: { (3, 4) })
        #expect(poster.recorded.suffix(2) == ["mouse up b0 3,4 c0", "released [] m1 g0 session ended"])
        #expect(injector.mouseButtonsDown == 0)
        injector.input(kind: 2, x: 10, y: 10, a: 1, b: -3, mapping: Self.mapping())
        injector.input(kind: 3, x: 10, y: 10, a: 1, b: 9, mapping: Self.mapping())
        #expect(poster.recorded.suffix(2) == ["mouse down b0 5,5 c1", "mouse up b0 5,5 c1"] && injector.mouseButtonsDown == 0)
    }

    /// darko-display Wave 11: every step that posts nothing counts by its reason — a fence's (stale),
    /// the policy's (refused: input and typed text), Quartz's (post failed: a click, a scroll, a key)
    /// — and each button's down or up among them is told to the poster, with its generation; a
    /// move's, a key's or a scroll's isn't. What posts counts nothing.
    @Test func dropsCountByReasonAndTellTheButtons() {
        let poster = Recorder()
        let injector = HostInputInjector(queue: nil, poster: poster)
        injector.input(kind: 2, x: 10, y: 10, a: 1, b: 0, mapping: Self.mapping())
        injector.input(kind: 3, x: 10, y: 10, a: 1, b: 0, mapping: Self.mapping())
        #expect(injector.drops == .init() && poster.droppedButtons.isEmpty)
        // The policy refuses clicks (not their releases) and, view only, typed text.
        poster.lock.withLock { poster.denyKinds = [2] }
        injector.input(kind: 2, x: 10, y: 10, a: 1, b: 1, mapping: Self.mapping())
        poster.lock.withLock { poster.denyKinds = []; poster.viewOnly = true }
        injector.text("typed")
        injector.input(kind: 1, x: 12, y: 10, a: 0, b: 0, mapping: Self.mapping())
        poster.lock.withLock { poster.viewOnly = false }
        #expect(injector.drops == .init(stale: 0, refused: 3, postFailed: 0))
        #expect(poster.droppedButtons == ["down b1 refused 0/0"])
        // Quartz can't make a click, a scroll or a key: each counted, the click's down and up told.
        poster.lock.withLock { poster.failing = ["mouse", "scroll", "key"] }
        injector.input(kind: 2, x: 10, y: 10, a: 1, b: 2, mapping: Self.mapping())
        injector.input(kind: 3, x: 10, y: 10, a: 1, b: 2, mapping: Self.mapping())
        injector.input(kind: 1, x: 11, y: 10, a: 0, b: 0, mapping: Self.mapping())
        injector.input(kind: 7, x: 11, y: 10, a: 0, b: 3, mapping: Self.mapping())
        injector.input(kind: 5, x: 30, y: 0, a: 0, b: 0, mapping: Self.mapping())
        #expect(injector.drops == .init(stale: 0, refused: 3, postFailed: 5))
        #expect(poster.droppedButtons == ["down b1 refused 0/0", "down b2 post_failed 0/0", "up b2 post_failed 0/0"])
        // A fence's drop: a down that waited behind it, its generation and the new one.
        poster.lock.withLock { poster.failing = [] }
        let queued = HostInputInjector(queue: DispatchQueue(label: "test.input.drops"), poster: poster)
        poster.holdNextPost = true
        queued.input(kind: 5, x: 40, y: 0, a: 0, b: 0, mapping: Self.mapping()) // stuck posting
        poster.held.wait()
        queued.input(kind: 2, x: 10, y: 10, a: 1, b: 0, mapping: Self.mapping())
        queued.input(kind: 1, x: 12, y: 10, a: 0, b: 0, mapping: Self.mapping())
        queued.invalidate()
        poster.letGo.signal()
        queued.drain()
        #expect(queued.drops == .init(stale: 2, refused: 0, postFailed: 0))
        #expect(poster.droppedButtons.last == "down b0 stale 0/1")
    }

    /// Astra: held as the Mac holds it. A button's or a key's release Quartz couldn't make leaves it
    /// held, so the session's cleanup still lets go of it; a cleanup whose release fails keeps it
    /// for the next; a press that didn't post holds nothing.
    @Test func aReleaseThatDidntPostStaysHeldForCleanup() {
        let poster = Recorder()
        let injector = HostInputInjector(queue: nil, poster: poster)
        injector.input(kind: 2, x: 10, y: 10, a: 1, b: 0, mapping: Self.mapping())
        injector.input(kind: 5, x: 30, y: 0, a: 0, b: 0, mapping: Self.mapping())
        #expect(injector.mouseButtonsDown == 1 && injector.keysDown == [30], "setup: both held")
        poster.lock.withLock { poster.failing = ["mouse", "key"] }
        injector.input(kind: 3, x: 10, y: 10, a: 1, b: 0, mapping: Self.mapping())
        injector.input(kind: 6, x: 30, y: 0, a: 0, b: 0, mapping: Self.mapping())
        #expect(injector.mouseButtonsDown == 1 && injector.keysDown == [30], "the releases failed: still held")
        // A cleanup that fails again keeps them for the next.
        poster.lock.withLock { poster.failing = ["mouse", "release"] }
        injector.releaseAll(reason: "test", mayPost: { true }, pointer: { (5, 5) })
        #expect(injector.mouseButtonsDown == 1 && injector.keysDown == [30])
        // The next cleanup lets go of both.
        poster.lock.withLock { poster.failing = [] }
        injector.releaseAll(reason: "test", mayPost: { true }, pointer: { (5, 5) })
        #expect(injector.mouseButtonsDown == 0 && injector.keysDown.isEmpty)
        #expect(poster.recorded.suffix(3) == ["release key 30", "mouse up b0 5,5 c0", "released [30] m1 g0 test"])
        // A press that didn't post holds nothing (no release owed for it).
        poster.lock.withLock { poster.failing = ["mouse", "key"] }
        injector.input(kind: 2, x: 10, y: 10, a: 1, b: 1, mapping: Self.mapping())
        injector.input(kind: 5, x: 31, y: 0, a: 0, b: 0, mapping: Self.mapping())
        #expect(injector.mouseButtonsDown == 0 && injector.keysDown.isEmpty)
    }

    /// Retries handed to a test: run when the test says.
    final class Scheduled: @unchecked Sendable {
        let lock = NSLock()
        var delays: [UInt64] = []
        var works: [@Sendable () -> Void] = []
        func add(_ delay: UInt64, _ work: @escaping @Sendable () -> Void) {
            lock.withLock {
                delays.append(delay)
                works.append(work)
            }
        }
        /// Runs the oldest; false when none is waiting.
        @discardableResult func runNext() -> Bool {
            guard let work = lock.withLock({ works.isEmpty ? nil : works.removeFirst() }) else { return false }
            work()
            return true
        }
        var waiting: Int { lock.withLock { works.count } }
    }

    /// Astra: a release that didn't post is retried on its own, a bounded few times, for the very
    /// press it was for (the Viewer's lease already forgot it, and no cleanup comes while the session
    /// goes on): a button's up that posts on the second retry lets go of it; a key's on the first;
    /// one that never posts stops after three.
    @Test func aFailedReleaseIsRetriedForItsOwnPress() {
        let poster = Recorder()
        let injector = HostInputInjector(queue: nil, poster: poster)
        let scheduled = Scheduled()
        injector.retryScheduler = { delay, work in scheduled.add(delay, work) }
        injector.input(kind: 2, x: 10, y: 10, a: 1, b: 0, mapping: Self.mapping())
        poster.lock.withLock { poster.failing = ["mouse"] }
        injector.input(kind: 3, x: 10, y: 10, a: 1, b: 0, mapping: Self.mapping())
        #expect(injector.mouseButtonsDown == 1 && scheduled.waiting == 1, "the up didn't post: held, a retry waits")
        scheduled.runNext() // the first retry fails too
        #expect(injector.mouseButtonsDown == 1 && scheduled.waiting == 1 && injector.releaseRetries == 1)
        poster.lock.withLock { poster.failing = [] }
        scheduled.runNext() // the second posts
        #expect(injector.mouseButtonsDown == 0 && injector.releaseRetriesPosted == 1 && scheduled.waiting == 0)
        #expect(poster.recorded.last == "mouse up b0 5,5 c1", "the up at the release's own point")
        #expect(scheduled.delays == Array(HostInputInjector.releaseRetryDelaysUS.prefix(2)))
        // A key: its up didn't post; the retry (a plain key-up) does.
        injector.input(kind: 5, x: 30, y: 0, a: 0, b: 0, mapping: Self.mapping())
        poster.lock.withLock { poster.failing = ["key"] }
        injector.input(kind: 6, x: 30, y: 0, a: 0, b: 0, mapping: Self.mapping())
        #expect(injector.keysDown == [30] && scheduled.waiting == 1)
        scheduled.runNext()
        #expect(injector.keysDown.isEmpty && poster.recorded.last == "release key 30")
        // One that never posts: three retries, then none (the session's cleanup still has it).
        poster.lock.withLock { poster.failing = [] }
        injector.input(kind: 2, x: 10, y: 10, a: 1, b: 1, mapping: Self.mapping())
        poster.lock.withLock { poster.failing = ["mouse"] }
        injector.input(kind: 3, x: 10, y: 10, a: 1, b: 1, mapping: Self.mapping())
        var runs = 0
        while scheduled.runNext() { runs += 1 }
        #expect(runs == HostInputInjector.releaseRetryDelaysUS.count && injector.mouseButtonsDown == 2)
    }

    /// A newer press of the same button cancels the stale retry (it would let go of the newer press);
    /// so does a cleanup that let go of the press itself.
    @Test func aNewerPressOrACleanupCancelsTheRetry() {
        let poster = Recorder()
        let injector = HostInputInjector(queue: nil, poster: poster)
        let scheduled = Scheduled()
        injector.retryScheduler = { delay, work in scheduled.add(delay, work) }
        injector.input(kind: 2, x: 10, y: 10, a: 1, b: 0, mapping: Self.mapping())
        poster.lock.withLock { poster.failing = ["mouse"] }
        injector.input(kind: 3, x: 10, y: 10, a: 1, b: 0, mapping: Self.mapping())
        poster.lock.withLock { poster.failing = [] }
        injector.input(kind: 2, x: 20, y: 20, a: 1, b: 0, mapping: Self.mapping()) // a newer press
        let posts = poster.recorded.count
        scheduled.runNext()
        #expect(poster.recorded.count == posts && injector.mouseButtonsDown == 1, "the newer press stays held")
        #expect(injector.releaseRetries == 0)
        // A cleanup that lets go of the press cancels its retry too.
        injector.input(kind: 5, x: 30, y: 0, a: 0, b: 0, mapping: Self.mapping())
        poster.lock.withLock { poster.failing = ["key"] }
        injector.input(kind: 6, x: 30, y: 0, a: 0, b: 0, mapping: Self.mapping())
        poster.lock.withLock { poster.failing = [] }
        injector.releaseAll(reason: "test", mayPost: { true }, pointer: { (5, 5) })
        #expect(injector.keysDown.isEmpty && injector.mouseButtonsDown == 0)
        let afterCleanup = poster.recorded.count
        scheduled.runNext()
        #expect(poster.recorded.count == afterCleanup && injector.releaseRetries == 0, "nothing left to release")
    }

    /// Astra: a key pressed again while its failed release is still being retried is a fresh press,
    /// not a repeat — a new token, so the old press's retry can't let go of the new one.
    @Test func aKeyPressedAgainAfterAFailedReleaseIsAFreshPress() {
        let poster = Recorder()
        let injector = HostInputInjector(queue: nil, poster: poster)
        let scheduled = Scheduled()
        injector.retryScheduler = { delay, work in scheduled.add(delay, work) }
        injector.input(kind: 5, x: 30, y: 0, a: 0, b: 0, mapping: Self.mapping())
        poster.lock.withLock { poster.failing = ["key"] }
        injector.input(kind: 6, x: 30, y: 0, a: 0, b: 0, mapping: Self.mapping())
        #expect(injector.keysDown == [30] && scheduled.waiting == 1, "setup: the up didn't post, a retry waits")
        poster.lock.withLock { poster.failing = [] }
        injector.input(kind: 5, x: 30, y: 0, a: 0, b: 0, mapping: Self.mapping())
        let pressed = poster.recorded.last ?? ""
        #expect(pressed.hasPrefix("key 30 down") && !pressed.contains("repeat"), "a fresh press: \(pressed)")
        let posts = poster.recorded.count
        scheduled.runNext() // the old press's retry
        #expect(poster.recorded.count == posts && injector.keysDown == [30] && injector.releaseRetries == 0,
                "the new press stays held")
        injector.input(kind: 6, x: 30, y: 0, a: 0, b: 0, mapping: Self.mapping())
        #expect(injector.keysDown.isEmpty && poster.recorded.last?.hasPrefix("key 30 up") == true)
    }

    /// Astra: the release of everything retries what it couldn't let go of, as a step's release
    /// does — once a press: another cleanup while the retry waits adds none.
    @Test func theReleaseOfEverythingRetriesWhatDidntPost() {
        let poster = Recorder()
        let injector = HostInputInjector(queue: nil, poster: poster)
        let scheduled = Scheduled()
        injector.retryScheduler = { delay, work in scheduled.add(delay, work) }
        injector.input(kind: 2, x: 10, y: 10, a: 1, b: 0, mapping: Self.mapping())
        injector.input(kind: 5, x: 31, y: 0, a: 0, b: 0, mapping: Self.mapping())
        poster.lock.withLock { poster.failing = ["mouse", "release"] }
        injector.releaseAll(reason: "test", mayPost: { true }, pointer: { (5, 5) })
        #expect(injector.mouseButtonsDown == 1 && injector.keysDown == [31] && scheduled.waiting == 2,
                "both held, both retried")
        injector.releaseAll(reason: "test", mayPost: { true }, pointer: { (5, 5) })
        #expect(scheduled.waiting == 2, "no second retry for the same presses")
        poster.lock.withLock { poster.failing = [] }
        scheduled.runNext()
        scheduled.runNext()
        #expect(injector.mouseButtonsDown == 0 && injector.keysDown.isEmpty && injector.releaseRetriesPosted == 2)
        #expect(scheduled.waiting == 0)
    }

    /// A display pick's pointer placement drags while a button is held.
    @Test func placingThePointerDragsWhileHeld() {
        let poster = Recorder()
        let injector = HostInputInjector(queue: nil, poster: poster)
        injector.placePointer(x: 1, y: 2, mayPost: { true })
        injector.input(kind: 2, x: 0, y: 0, a: 1, b: 0, mapping: Self.mapping())
        injector.placePointer(x: 3, y: 4, mayPost: { true })
        injector.placePointer(x: 5, y: 6, mayPost: { false })
        #expect(poster.recorded == ["mouse moved b0 1,2 c0", "mouse down b0 0,0 c1", "mouse dragged b0 3,4 c1"])
    }
}
