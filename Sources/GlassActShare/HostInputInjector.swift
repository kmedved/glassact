public import Foundation
public import GlassActWire
import GlassActCore

/// What the Host's input injection asks of the Mac (`HostInputInjector`): the Host app posts
/// through Quartz (`CGEvent.post(tap: .cghidEventTap)`); tests record. Called on the injector's
/// caller's queue.
public protocol HostInputPoster: AnyObject {
    /// Whether this input may go to the Mac (the Host's agent policy, its audit, Accessibility,
    /// the locked-screen note), asked right before it posts. `release`: it lets go of a key, button
    /// (`b` 0–2) or trackpad gesture this session holds; `gestureEnd`: a phased scroll that only
    /// ends the open gesture.
    func admit(rawKind: UInt8, kind: Int, x: Int, y: Int, a: Int, b: Int, release: Bool, gestureEnd: Bool) -> Bool
    /// Whether typed text (TEXT_INPUT) may go to the Mac (the agent policy and its audit), asked
    /// right before `postText`, as `admit` is.
    func admitText(_ text: String) -> Bool
    /// Canvas pixels per display point for `mapping` (the Host measures the shared display).
    func scale(for mapping: HostInputInjector.Mapping) -> Double
    /// A mouse event at a global point. `button`: 0 left, 1 right, 2 other; `clickState` 0: none set.
    /// False when Quartz couldn't make it (nothing posted; `Drops.postFailed`).
    func postMouse(_ event: HostInputInjector.MouseEvent, button: Int, x: Double, y: Double, clickState: Int64) -> Bool
    /// A wheel's lines (`pixels` false, INPUT kind 4) or a trackpad's points (kind 7); false when
    /// Quartz couldn't make it.
    func postScroll(pixels: Bool, wheel1: Int32, wheel2: Int32) -> Bool
    /// A trackpad's scroll with its gesture's phases (kind 8); false when Quartz couldn't make it.
    func postPhasedScroll(_ scroll: PhasedScroll) -> Bool
    /// A key down or up, a repeat or not, with the modifier flags `KeyModifiers.posted` gave; false
    /// when Quartz couldn't make it.
    func postKey(code: Int, down: Bool, repeated: Bool, modifiers: UInt32) -> Bool
    /// A held key let go by `releaseAll`: its up with no flags at all.
    func postKeyRelease(code: Int) -> Bool
    /// Unicode text, typed (TEXT_INPUT).
    func postText(_ text: String)
    /// `releaseAll` let go of `keys` keys, `mouse` buttons and `gesture` trackpad events.
    func releasedHeldInput(keys: [Int], mouseButtons: Int, gestureEvents: Int, reason: String)
    /// A mouse button's down or up (INPUT kind 2 or 3; `button` 0–2 as it posts) that posted
    /// nothing, and why. Already counted (`HostInputInjector.drops`); this is for the session log's
    /// immediate line.
    func buttonDropped(down: Bool, button: Int, reason: HostInputInjector.DropReason)
}

/// The Host's injection of the Viewer's input into this Mac (darko-display, DESIGN §15 "Input
/// injection"): the keys and buttons this session holds, the trackpad gesture its phased scrolls
/// left open, and every post, each done before its call returns.
///
/// Drops: an input that posts nothing counts by why (`drops`: refused, post failed), and a click's
/// down or up among them is told to the poster (`buttonDropped`) for the session log's immediate line.
///
/// Confinement: `@unchecked Sendable`, everything on the caller's serial queue (the engine's).
public final class HostInputInjector: @unchecked Sendable {
    /// Where an input lands: the shared picture as the engine's queue knew it when the input arrived.
    public struct Mapping: Sendable, Equatable {
        /// The picture's top-left in global display points.
        public var originX: Double
        public var originY: Double
        /// The picture's size in canvas pixels (0 before one).
        public var width: Int
        public var height: Int
        /// One window shared, not a display: pointer input isn't kept on the picture.
        public var singleWindow: Bool
        /// Canvas pixels per point where the display isn't measured (one window; no picture yet).
        public var fallbackScale: Double

        public init(originX: Double, originY: Double, width: Int, height: Int, singleWindow: Bool, fallbackScale: Double) {
            (self.originX, self.originY, self.width, self.height) = (originX, originY, width, height)
            (self.singleWindow, self.fallbackScale) = (singleWindow, fallbackScale)
        }
    }

    public enum MouseEvent: Sendable, Equatable {
        case moved, down, up, dragged
    }

    /// Weak: the Host's poster is the controller that owns this injector.
    private weak var poster: (any HostInputPoster)?

    /// Buttons this session pressed and hasn't released: bit 0 left, 1 right, 2 other.
    public private(set) var mouseButtonsDown = 0
    /// Keys this session pressed and hasn't released.
    public private(set) var keysDown: Set<Int> = []
    /// The held press's click count: a double-click-drag selects by word.
    public private(set) var heldClickState: Int64 = 1
    /// The trackpad gesture this session's phased scrolls left open.
    public private(set) var gesture = ScrollGestureState()

    /// Why an input posted nothing (the Host's `in_drop_<reason>`).
    public enum DropReason: Sendable, Equatable {
        /// The poster refused it (`admit`, `admitText`: a key made view only, the agent policy, no
        /// Accessibility): `refused`.
        case refused
        /// Quartz couldn't make the event (`postMouse`, `postScroll`, `postKey`, `postPhasedScroll`
        /// false): `post_failed`.
        case postFailed

        /// The session log's name for it.
        public var logName: String {
            switch self {
            case .refused: "refused"
            case .postFailed: "post_failed"
            }
        }
    }

    /// The inputs that posted nothing, by reason, since the injector began (every session's).
    public struct Drops: Sendable, Equatable {
        public var refused = 0
        public var postFailed = 0

        public init(refused: Int = 0, postFailed: Int = 0) {
            (self.refused, self.postFailed) = (refused, postFailed)
        }
    }

    public private(set) var drops = Drops()

    /// `retryQueue`: where a failed release's retries run (the caller's queue, which owns the held
    /// state: the Host's `encodeQueue`); nil: no retries (unless `retryScheduler` is set).
    public init(retryQueue: DispatchQueue? = nil, poster: any HostInputPoster) {
        self.retryQueue = retryQueue
        self.poster = poster
    }

    // MARK: A release that didn't post

    private let retryQueue: DispatchQueue?
    /// When each retry of a release that didn't post runs, after the failure (three at most): the
    /// press is still the Mac's, and the Viewer's lease already forgot it, so nothing else would
    /// let go of it while the session goes on.
    static let releaseRetryDelaysUS: [UInt64] = [50_000, 150_000, 400_000]
    /// Tests: runs `work` after `delayUS` (on the test's terms) in place of the retry queue.
    public var retryScheduler: (@Sendable (_ delayUS: UInt64, _ work: @escaping @Sendable () -> Void) -> Void)?
    /// Each held press's token: a retry lets go only of the very press it was for, so a
    /// newer press of the same key or button, a cleanup that let go of it, or the injector going
    /// cancels it.
    private var pressCounter: UInt64 = 0
    private var buttonPressTokens: [UInt64] = [0, 0, 0]
    private var keyPressTokens: [Int: UInt64] = [:]
    /// The press each key's or button's release retry is for (0 / absent: none): one
    /// press has one retry at a time, and a newer press or a cleanup that let go of it cancels it.
    private var buttonRetryPending: [UInt64] = [0, 0, 0]
    private var keyRetryPending: [Int: UInt64] = [:]
    /// Retries of releases that didn't post: run, and those that then posted.
    public private(set) var releaseRetries = 0
    public private(set) var releaseRetriesPosted = 0

    private struct PendingRelease: Sendable {
        enum Target: Sendable { case button(Int), key(Int) }
        let target: Target
        let token: UInt64
        let attempt: Int
        let x: Double, y: Double
    }

    /// A release of `target`'s press `token` didn't post (an input's, or the release of everything):
    /// retried, unless a retry for that very press is already pending.
    private func startReleaseRetry(_ target: PendingRelease.Target, token: UInt64, x: Double, y: Double) {
        guard token != 0 else { return }
        switch target {
        case .button(let b):
            guard buttonRetryPending[b] != token else { return }
            buttonRetryPending[b] = token
        case .key(let code):
            guard keyRetryPending[code] != token else { return }
            keyRetryPending[code] = token
        }
        scheduleReleaseRetry(PendingRelease(target: target, token: token, attempt: 0, x: x, y: y))
    }

    private func retryPending(_ target: PendingRelease.Target) -> UInt64 {
        switch target {
        case .button(let b): buttonRetryPending[b]
        case .key(let code): keyRetryPending[code] ?? 0
        }
    }

    private func clearRetry(_ target: PendingRelease.Target) {
        switch target {
        case .button(let b): buttonRetryPending[b] = 0
        case .key(let code): keyRetryPending[code] = nil
        }
    }

    private func scheduleReleaseRetry(_ r: PendingRelease) {
        guard r.attempt < Self.releaseRetryDelaysUS.count else {
            clearRetry(r.target)  // spent: the session's cleanup still has it
            return
        }
        let delay = Self.releaseRetryDelaysUS[r.attempt]
        let work: @Sendable () -> Void = { [weak self] in self?.retryRelease(r) }
        if let retryScheduler {
            retryScheduler(delay, work)
        } else if let retryQueue {
            retryQueue.asyncAfter(deadline: .now() + .microseconds(Int(delay)), execute: work)
        } else {
            clearRetry(r.target)
        }
    }

    /// A retry: posts the release only while it is still pending for that very
    /// press, and the press is still held.
    private func retryRelease(_ r: PendingRelease) {
        guard let poster, retryPending(r.target) == r.token else { return }  // cancelled
        let posted: Bool
        switch r.target {
        case .button(let b):
            guard mouseButtonsDown & (1 << b) != 0, buttonPressTokens[b] == r.token else {
                clearRetry(r.target)
                return
            }
            releaseRetries += 1
            posted = poster.postMouse(.up, button: b, x: r.x, y: r.y, clickState: heldClickState)
            if posted {
                mouseButtonsDown &= ~(1 << b)
                buttonPressTokens[b] = 0
            }
        case .key(let code):
            guard keysDown.contains(code), keyPressTokens[code] == r.token else {
                clearRetry(r.target)
                return
            }
            releaseRetries += 1
            posted = poster.postKeyRelease(code: code)
            if posted {
                keysDown.remove(code)
                keyPressTokens[code] = nil
            }
        }
        if posted {
            releaseRetriesPosted += 1
            clearRetry(r.target)
        } else {
            scheduleReleaseRetry(PendingRelease(target: r.target, token: r.token, attempt: r.attempt + 1, x: r.x, y: r.y))
        }
    }

    /// An input posted nothing for `reason`: counted, and a button's down or up (`kind` 2 or 3) told
    /// to the poster for the immediate line.
    private func noteDrop(_ reason: DropReason, kind: Int = 0, button: Int = 0) {
        switch reason {
        case .refused: drops.refused += 1
        case .postFailed: drops.postFailed += 1
        }
        guard kind == 2 || kind == 3 else { return }
        poster?.buttonDropped(down: kind == 2, button: button, reason: reason)
    }

    /// The button an INPUT's `b` means (kinds 2 and 3, a down or up): 1 right, 2 other, anything
    /// else left — as it posts, and as it is held (`mouseButtonsDown`, bits 0–2), so `releaseAll`
    /// lets go of whatever a down pressed.
    static func button(_ b: Int) -> Int {
        b == 1 ? 1 : b == 2 ? 2 : 0
    }

    /// TEXT_INPUT, typed, if the poster admits it.
    public func text(_ text: String) {
        guard let poster else { return }
        guard poster.admitText(text) else {
            noteDrop(.refused)
            return
        }
        poster.postText(text)
    }

    /// A release this session's input lease makes (darko-display, `HostControls.injectSyntheticRelease`):
    /// posted only if this session holds what it releases (a key, kind 6; a button, kind 3; the
    /// open trackpad gesture's end, kind 8); anything else is nothing.
    public func syntheticRelease(kind: UInt8, x: Int32, y: Int32, a: Int32, b: Int32, mapping: Mapping) {
        let k = kind & InputFlags.kindMask
        let held = (k == 3 && (0...2).contains(b) && mouseButtonsDown & (1 << Int(b)) != 0)
            || (k == 6 && keysDown.contains(Int(x)))
            || (k == 8 && gesture.ends(PhasedScroll(a: a, b: b)))
        guard held else { return }
        input(kind: Int(k), x: Int(x), y: Int(y), a: Int(a), b: Int(b), mapping: mapping)
    }

    /// The session ended, or its key was made view only: lets go of every key and button it holds
    /// (at the pointer's position, `pointer`) and ends its open trackpad gesture. `mayPost` false (no
    /// Accessibility): forgets them without posting.
    public func releaseAll(reason: String, mayPost: () -> Bool, pointer: () -> (x: Double, y: Double)) {
        guard let poster else { return }
        var gestureEvents = 0
        for scroll in gesture.close() where poster.postPhasedScroll(scroll) { gestureEvents += 1 }
        let keys = keysDown.sorted()
        let buttons = mouseButtonsDown
        guard (!keys.isEmpty || buttons != 0) && mayPost() else {
            keysDown.removeAll()
            mouseButtonsDown = 0
            keyPressTokens.removeAll()
            buttonPressTokens = [0, 0, 0]
            keyRetryPending.removeAll()
            buttonRetryPending = [0, 0, 0]
            if gestureEvents > 0 { poster.releasedHeldInput(keys: [], mouseButtons: 0, gestureEvents: gestureEvents, reason: reason) }
            return
        }
        // Each let go of only once its release posted: one Quartz couldn't make stays held, so
        // the next cleanup (another releaseAll, the session's end) tries it again rather than
        // leaving the Mac holding it. It is also retried for its press, as an input's release is.
        var released: [Int] = []
        for code in keys {
            if poster.postKeyRelease(code: code) {
                keysDown.remove(code)
                keyPressTokens[code] = nil
                keyRetryPending[code] = nil
                released.append(code)
            } else {
                startReleaseRetry(.key(code), token: keyPressTokens[code] ?? 0, x: 0, y: 0)
            }
        }
        let at = pointer()
        var releasedButtons = 0
        for bit in 0..<3 where buttons & (1 << bit) != 0 {
            if poster.postMouse(.up, button: bit, x: at.x, y: at.y, clickState: 0) {
                mouseButtonsDown &= ~(1 << bit)
                buttonPressTokens[bit] = 0
                buttonRetryPending[bit] = 0
                releasedButtons |= 1 << bit
            } else {
                startReleaseRetry(.button(bit), token: buttonPressTokens[bit], x: at.x, y: at.y)
            }
        }
        poster.releasedHeldInput(keys: released, mouseButtons: releasedButtons, gestureEvents: gestureEvents,
                                 reason: reason)
    }

    /// Puts the pointer at a global point after a display pick: a drag if this session holds a
    /// button (so a drag can carry a window to the other display), else a move.
    public func placePointer(x: Double, y: Double, mayPost: () -> Bool) {
        guard let poster, mayPost() else { return }
        let posted = if mouseButtonsDown != 0 {
            poster.postMouse(.dragged, button: heldButton, x: x, y: y, clickState: heldClickState)
        } else {
            poster.postMouse(.moved, button: 0, x: x, y: y, clickState: 0)
        }
        if !posted { noteDrop(.postFailed) }
    }

    /// The button a drag carries: right, else other, else left.
    private var heldButton: Int {
        mouseButtonsDown & 0b010 != 0 ? 1 : mouseButtonsDown & 0b100 != 0 ? 2 : 0
    }

    /// The Viewer's INPUT (§3.5): `kind` with its flags, canvas `x`/`y` (a key's code in `x`).
    public func input(kind rawKind: Int, x canvasX: Int, y canvasY: Int, a: Int, b rawB: Int, mapping: Mapping) {
        guard let poster else { return }
        let raw = UInt8(truncatingIfNeeded: rawKind)
        let kind = Int(raw & InputFlags.kindMask)
        // (a down's or up's button, 0–2 as it posts and is held; other kinds' `b` is their own)
        let b = kind == 2 || kind == 3 ? Self.button(rawB) : rawB
        // Releasing what this session holds always goes through, except for a key that may only
        // watch (the poster's policy). A trackpad gesture's end with no delta lets go of a
        // gesture this session holds open, as an up does a button.
        let phased = PhasedScroll(a: Int32(truncatingIfNeeded: a), b: Int32(truncatingIfNeeded: b))
        let gestureEnd = kind == 8 && gesture.ends(phased)
        let release = (kind == 3 && mouseButtonsDown & (1 << b) != 0)
            || (kind == 6 && keysDown.contains(canvasX)) || gestureEnd
        guard poster.admit(rawKind: raw, kind: kind, x: canvasX, y: canvasY, a: a, b: b,
                           release: release, gestureEnd: gestureEnd) else {
            noteDrop(.refused, kind: kind, button: b)
            return
        }
        let scale = (1...3).contains(kind) ? poster.scale(for: mapping) : mapping.fallbackScale
        // (sharing a display, the pointer stays on it: a drag past the picture's edge doesn't
        // land on a neighbouring screen the viewer can't see)
        let (cx, cy) = mapping.singleWindow ? (canvasX, canvasY)
            : PointerInput.onPicture(kind: kind, x: canvasX, y: canvasY, width: mapping.width, height: mapping.height)
        let gx = mapping.originX + Double(cx) / scale
        let gy = mapping.originY + Double(cy) / scale
        let posted: Bool
        switch kind {
        case 1: // move (or drag if a button is held)
            posted = if mouseButtonsDown != 0 {
                poster.postMouse(.dragged, button: heldButton, x: gx, y: gy, clickState: heldClickState)
            } else {
                poster.postMouse(.moved, button: 0, x: gx, y: gy, clickState: 0)
            }
        case 2, 3: // down / up
            let bit = 1 << b
            // The viewer's click count (0 is read as 1): a double-click is two downs/ups with click
            // state 1 then 2 — stamped 1 every time, apps would see only single clicks.
            let clickState = Int64(max(1, min(a, 32)))
            posted = poster.postMouse(kind == 2 ? .down : .up, button: b, x: gx, y: gy, clickState: clickState)
            // Held only as the Mac holds it: a press or release Quartz couldn't make changes nothing
            // (a release that failed stays held, so cleanup still lets go of it, and it's retried).
            if posted {
                if kind == 2 {
                    mouseButtonsDown |= bit
                    heldClickState = clickState
                    pressCounter &+= 1
                    // A fresh press: its token is new, so an older press's retry is cancelled.
                    buttonPressTokens[b] = pressCounter
                    buttonRetryPending[b] = 0
                } else {
                    mouseButtonsDown &= ~bit
                    buttonPressTokens[b] = 0
                    buttonRetryPending[b] = 0
                }
            } else if kind == 3, mouseButtonsDown & bit != 0 {
                startReleaseRetry(.button(b), token: buttonPressTokens[b], x: gx, y: gy)
            }
        case 4, 7: // scroll: 4 = lines (wheel mouse), 7 = points (trackpad)
            posted = poster.postScroll(pixels: kind == 7, wheel1: Int32(truncatingIfNeeded: b),
                                       wheel2: Int32(truncatingIfNeeded: a))
        case 8: // a trackpad's scroll in points with its gesture's phases (§3.8 kind 8)
            posted = poster.postPhasedScroll(phased)
            if posted { gesture.note(phased) }
        case 5, 6: // key down / up
            // A down for a key already down is the Viewer's key repeat: marked one, as a keyboard's
            // repeats are (and Screen Sharing's), so apps and VMs don't read it as a fresh press.
            let wasHeld = keysDown.contains(cx)
            // A down while the key's release is still being retried (its up didn't post) is a fresh
            // press, not a repeat: the Viewer let go of it and pressed it again.
            let repeated = kind == 5 && wasHeld && keyRetryPending[cx] == nil
            // (the flags read the held set as it will be once this posts)
            if kind == 5 { keysDown.insert(cx) } else { keysDown.remove(cx) }
            // Each held modifier's side, as a keyboard's events carry it (`KeyModifiers.posted`).
            let flags = KeyModifiers.posted(UInt32(bitPattern: Int32(truncatingIfNeeded: a)), heldKeyCodes: keysDown)
            posted = poster.postKey(code: cx, down: kind == 5, repeated: repeated, modifiers: flags)
            // Held only as the Mac holds it: a press or release that didn't post leaves the set as it
            // was (a release that didn't post is retried).
            if posted {
                if kind == 5, !repeated {
                    // A fresh press: a new token, so an older press's pending retry is cancelled.
                    pressCounter &+= 1
                    keyPressTokens[cx] = pressCounter
                    keyRetryPending[cx] = nil
                } else if kind == 6 {
                    keyPressTokens[cx] = nil
                    keyRetryPending[cx] = nil
                }
            } else {
                if wasHeld { keysDown.insert(cx) } else { keysDown.remove(cx) }
                if kind == 6, wasHeld {
                    startReleaseRetry(.key(cx), token: keyPressTokens[cx] ?? 0, x: 0, y: 0)
                }
            }
        default:
            posted = true
        }
        if !posted { noteDrop(.postFailed, kind: kind, button: b) }
    }
}
