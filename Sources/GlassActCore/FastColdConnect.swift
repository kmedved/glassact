public import Foundation
public import GlassActWire
import GlassActTransport

/// Wave 8.3 fast cold connect (darko-display, DESIGN §4.10 "Fast cold connect",
/// `RuntimeToggle.fastColdConnect`): the Host's half, as pure parts its app drives on the
/// encode queue. A cold connect used to capture the display at its own size, HELLO that, take
/// the viewer's geometry from HELLO_OK, switch the display's mode, rebuild capture and HELLO
/// again (`hellos=2`). With it, the Host invites the viewer's geometry (EARLY_GEOMETRY, 0xD1)
/// as the control stream opens, holds its first engine (its HELLO) until the hint is in or a
/// short wait runs out, starts capture at the hinted geometry, and HELLOs once, final.
public enum FastColdConnect {
    /// How long a Host that invited the hint holds its first engine for it once a frame is
    /// waiting: four round trips (the invitation out and the hint back, with room for a radio
    /// waking from power save), 30–150 ms; 100 ms before the transport has an RTT.
    ///
    /// `knownHintPeer` (Wave 10B-2): the viewer's verified key is one whose last handshake here
    /// said it sent EARLY_GEOMETRY (`EarlyGeometryPeers`), so its hint is coming: the ceiling is
    /// `knownPeerMaxHintWaitUS` instead. At a 182 ms round trip (Tailscale, live) the hint lands
    /// ~1 RTT after the invitation, past 150 ms: the HELLO went without it and the display's mode
    /// switch cost a second HELLO (`hellos=2`). An unknown or older viewer, which may never send
    /// one, keeps 30–150 ms. So does a known one whose smoothed round trip is already at or past
    /// that ceiling (review fix): its hint, ~1 RTT out, can't be in by then, so the longer hold
    /// would only delay the HELLO.
    public static func hintWaitUS(smoothedRTTUS: UInt64?, knownHintPeer: Bool = false) -> UInt64 {
        guard let rtt = smoothedRTTUS, rtt > 0 else { return 100_000 }
        let ceiling = knownHintPeer && rtt < knownPeerMaxHintWaitUS ? knownPeerMaxHintWaitUS : maxHintWaitUS
        return min(ceiling, max(30_000, rtt &* 4))
    }

    /// The wait's ceiling for a viewer not known to send the hint.
    public static let maxHintWaitUS: UInt64 = 150_000
    /// The wait's ceiling for a viewer known to send it (`EarlyGeometryPeers`).
    public static let knownPeerMaxHintWaitUS: UInt64 = 350_000

    /// The Host's invitation: EARLY_GEOMETRY with nothing in it, which opens the control stream
    /// ahead of HELLO (the host opens that stream; the viewer can't speak first).
    public static let invitation = ControlMessage.earlyGeometry(mode: GeometryMode.none, width: 0, height: 0, scale: 0)
}

/// Host (Wave 10B-2): the viewers, by verified key (the certificate fingerprint mutual TLS proved,
/// `QUICTransport.peerCertificate`), whose latest handshake here said they sent EARLY_GEOMETRY
/// (HELLO_OK's `WireCaps.earlyGeometry`, `HostEngine.viewerSentEarlyGeometry`). A cold connect
/// from one waits longer for its hint (`FastColdConnect.hintWaitUS`'s `knownHintPeer`); a viewer
/// that was invited and didn't send one (its toggle off, an older build) is forgotten, so it waits
/// as an unknown one would. A session without an invitation says nothing either way (a warm
/// reconnect's engine HELLOs at once, and a single-window viewer sends the hint only when
/// invited): the memory stays as it was. Kept in the Host's defaults (`defaultsKey`) as key IDs,
/// oldest first, at most `capacity`: a hint that is only ever a wait's length, never trust or a
/// wire change.
public struct EarlyGeometryPeers: Equatable, Sendable {
    public static let defaultsKey = "glassact.host.earlyGeometryPeers"
    public static let capacity = 64
    /// 64 lowercase hex digits each (`QUICIdentity.normalize`), oldest first.
    public private(set) var fingerprints: [String]

    /// Keeps only valid key IDs, once each, the newest `capacity`.
    public init(fingerprints: [String] = []) {
        var seen = Set<String>()
        var kept: [String] = []
        for f in fingerprints {
            guard let key = Self.key(f), seen.insert(key).inserted else { continue }
            kept.append(key)
        }
        self.fingerprints = Array(kept.suffix(Self.capacity))
    }

    public func contains(_ fingerprint: String) -> Bool {
        Self.key(fingerprint).map(fingerprints.contains) ?? false
    }

    /// The latest handshake with this key: `sentHint` keeps it (the oldest goes past
    /// `capacity`). No hint forgets it only when this Host had `invited` one this session
    /// (`ColdConnectStages.invitedHint`): uninvited, a hint-capable viewer may rightly send none
    /// (single-window, a warm reconnect), so that silence is no evidence. True when the list
    /// changed (it needs saving).
    @discardableResult
    public mutating func note(_ fingerprint: String, sentHint: Bool, invited: Bool) -> Bool {
        guard let key = Self.key(fingerprint) else { return false }
        if sentHint {
            guard !fingerprints.contains(key) else { return false }
            fingerprints.append(key)
            if fingerprints.count > Self.capacity { fingerprints.removeFirst(fingerprints.count - Self.capacity) }
            return true
        }
        guard invited, let i = fingerprints.firstIndex(of: key) else { return false }
        fingerprints.remove(at: i)
        return true
    }

    public static func load(from defaults: UserDefaults) -> EarlyGeometryPeers {
        EarlyGeometryPeers(fingerprints: defaults.stringArray(forKey: defaultsKey) ?? [])
    }

    public func save(to defaults: UserDefaults) {
        defaults.set(fingerprints, forKey: Self.defaultsKey)
    }

    /// A verified key's ID, or nil for anything that isn't one (no key, no memory).
    private static func key(_ fingerprint: String) -> String? {
        let key = QUICIdentity.normalize(fingerprint)
        return key.count == 64 && key.allSatisfy(\.isHexDigit) ? key : nil
    }
}

/// The viewer's EARLY_GEOMETRY, as the Host reads it.
public struct EarlyGeometryHint: Equatable, Sendable {
    public var mode: UInt8
    public var widthPoints: Int
    public var heightPoints: Int
    public var scale: Int

    public init(mode: UInt8, widthPoints: Int, heightPoints: Int, scale: Int) {
        self.mode = mode
        self.widthPoints = widthPoints
        self.heightPoints = heightPoints
        self.scale = scale
    }

    /// A hint the Host starts capture from: Client Resolution or Scale with sane sizes (as
    /// HELLO_OK's are judged, `HostEngine.handleControl`), or Native. A virtual display (its
    /// display comes and goes on its own schedule), no geometry (mode 0) or a mode this build
    /// doesn't know is left to HELLO_OK, as before.
    public var isTaken: Bool {
        switch mode {
        case GeometryMode.native:
            true
        case GeometryMode.clientResolution, GeometryMode.scale:
            widthPoints >= 1 && heightPoints >= 1 && (1...4).contains(scale)
        default:
            false
        }
    }
}

/// Host, encode queue: the control stream's bytes before the session's first engine exists.
/// A fast cold connect keeps them (bounded) for that engine, which reads them first, in order,
/// and reads the viewer's EARLY_GEOMETRY out of them as they arrive. Without it those bytes are
/// dropped, as before: a viewer sends nothing ahead of HELLO but this hint.
public struct EarlyControlInbox {
    /// A viewer sends a few bytes ahead of HELLO; past this the inbox gives up (and drops them,
    /// as a Host without it always did).
    public static let maxBytes = 64 << 10
    private var deframer = TLVDeframer<ControlMessage>()
    public private(set) var buffered: [UInt8] = []
    /// The first EARLY_GEOMETRY that came (one is all a viewer sends).
    public private(set) var hint: EarlyGeometryHint?
    public private(set) var overflowed = false

    public init() {}

    /// Takes the next bytes; returns the viewer's hint the first time one is whole.
    public mutating func receive(_ data: Data) -> EarlyGeometryHint? {
        guard !overflowed else { return nil }
        guard buffered.count + data.count <= Self.maxBytes else {
            overflowed = true
            buffered = []
            return nil
        }
        buffered.append(contentsOf: data)
        deframer.append(data)
        var found: EarlyGeometryHint?
        while let event = deframer.next() {
            guard hint == nil, case let .message(.earlyGeometry(mode, w, h, s)) = event else { continue }
            let got = EarlyGeometryHint(mode: mode, widthPoints: Int(w), heightPoints: Int(h), scale: Int(s))
            hint = got
            found = got
        }
        return found
    }

    /// The bytes kept for the engine, once (the inbox is spent after).
    public mutating func takeBuffered() -> [UInt8] {
        defer { buffered = [] }
        return buffered
    }
}

/// Host, encode queue: when a fast cold connect's first engine (and so its HELLO) may be made.
/// Off (`init(enabled: false)`) it is always open: the engine at capture's first frame, as before.
public struct EarlyGeometryGate: Equatable, Sendable {
    public enum Phase: Equatable, Sendable {
        /// Any frame makes the engine.
        case open
        /// Waiting on the viewer's hint: until the invitation went out (nil), then until the deadline.
        case awaitingHint(deadlineUS: UInt64?)
        /// The app is applying the hint (a display-mode switch, a capture start or restart).
        case applying(deadlineUS: UInt64)
        /// Applied: a frame of this size makes the engine; any frame once the deadline passed.
        case expecting(width: Int, height: Int, deadlineUS: UInt64)
        /// The session's first engine is made.
        case done
    }

    public private(set) var phase: Phase
    /// Bounds on the app's work, so a hint whose application stalls can't hold the HELLO past
    /// them: then the first frame makes the engine, as without the hint.
    public static let applyingTimeoutUS: UInt64 = 5_000_000
    public static let expectingTimeoutUS: UInt64 = 2_000_000

    public init(enabled: Bool) {
        phase = enabled ? .awaitingHint(deadlineUS: nil) : .open
    }

    /// Holding the first engine back.
    public var isHolding: Bool {
        switch phase {
        case .awaitingHint, .applying, .expecting: true
        case .open, .done: false
        }
    }

    /// The invitation went out: the wait starts.
    public mutating func invitationSent(nowUS: UInt64, waitUS: UInt64) {
        guard case .awaitingHint(nil) = phase else { return }
        phase = .awaitingHint(deadlineUS: nowUS &+ waitUS)
    }

    /// The viewer's hint arrived. True: it's in time (no engine yet), and the gate holds while
    /// the app applies it. False: too late, the HELLO is out (or the gate is off).
    public mutating func takeHint(nowUS: UInt64) -> Bool {
        guard case .awaitingHint = phase else { return false }
        phase = .applying(deadlineUS: nowUS &+ Self.applyingTimeoutUS)
        return true
    }

    /// The hint is applied: capture starts (or restarts) at `width`×`height`.
    public mutating func applied(width: Int, height: Int, nowUS: UInt64) {
        guard isHolding else { return }
        phase = .expecting(width: width, height: height, deadlineUS: nowUS &+ Self.expectingTimeoutUS)
    }

    /// Nothing more to wait for: the hint wasn't taken, or left capture as it was.
    public mutating func release() {
        if isHolding { phase = .open }
    }

    public mutating func engineMade() {
        if phase != .open { phase = .done }
    }

    /// Whether a frame of this size makes the first engine now.
    public func admits(width: Int, height: Int, nowUS: UInt64) -> Bool {
        switch phase {
        case .open, .done:
            true
        case let .awaitingHint(deadlineUS):
            deadlineUS.map { nowUS >= $0 } ?? false
        case let .applying(deadlineUS):
            nowUS >= deadlineUS
        case let .expecting(w, h, deadlineUS):
            (w == width && h == height) || nowUS >= deadlineUS
        }
    }
}

/// Host, encode queue: where one session's connect time went, logged once as its handshake
/// completes (`line`), with or without the fast path, so both arms of the A/B read alike.
/// Times are µs since the transport was adopted; 0: didn't happen.
public struct ColdConnectStages: Sendable {
    public enum EarlyGeometry: String, Sendable {
        /// The toggle is off.
        case off
        /// Invited, and no hint came before the wait ran out (an older viewer).
        case none
        /// The hint came, and the first HELLO answered it.
        case used
        /// The hint came after the HELLO was out.
        case late
        /// The hint came and wasn't one the Host starts capture from (`EarlyGeometryHint.isTaken`).
        case notTaken = "not-taken"
        /// Capture was running already: the engine and its HELLO went at once, uninvited.
        case warm
    }

    public let startUS: UInt64
    public var earlyGeometry = EarlyGeometry.off
    public var readyUS: UInt64 = 0
    public var hintUS: UInt64 = 0
    /// The display-mode switch made for this handshake: how long it took, or that it was skipped
    /// because the display was in the mode already.
    public var modeSwitchUS: UInt64?
    public var modeSwitchSkipped = false
    /// The (re)start of the capture the first final engine was made for.
    public var captureStartUS: UInt64 = 0
    public var firstHelloUS: UInt64 = 0
    /// How long the invited hint was waited for (`FastColdConnect.hintWaitUS`), and whether the
    /// viewer's key was known to send one (`EarlyGeometryPeers`); 0: not invited.
    public var hintWaitUS: UInt64 = 0
    public var knownHintPeer = false
    /// This session's Host invited the hint (`hintWaitUS` set): the viewer's HELLO_OK then says
    /// whether it sends one (`EarlyGeometryPeers.note`'s `invited`).
    public var invitedHint: Bool { hintWaitUS != 0 }
    /// HELLOs of engines replaced before the handshake completed.
    public var priorHellos = 0
    public private(set) var logged = false

    public init(startUS: UInt64) {
        self.startUS = startUS
    }

    public mutating func note(_ field: WritableKeyPath<ColdConnectStages, UInt64>, atUS: UInt64) {
        if self[keyPath: field] == 0 { self[keyPath: field] = max(atUS, 1) }
    }

    /// The `connect stages` status line, once (nil after): `hellos=` counts every HELLO the
    /// session sent before its viewer answered one with HELLO_OK and no geometry request. An
    /// invited hint adds `hint_wait_ms=` and `hint_peer=` (`known` or `new`, Wave 10B-2).
    public mutating func line(runningUS: UInt64, hellos currentEngineHellos: Int, viewerSentHint: Bool) -> String? {
        guard !logged else { return nil }
        logged = true
        func ms(_ us: UInt64) -> String { us == 0 || us < startUS ? "-" : String((us - startUS) / 1000) }
        let modeSwitch = modeSwitchSkipped ? "skipped" : modeSwitchUS.map { String($0 / 1000) } ?? "-"
        return "connect stages: hellos=\(priorHellos + currentEngineHellos) early_geometry=\(earlyGeometry.rawValue)"
            + " viewer_hint=\(viewerSentHint ? 1 : 0) ready_ms=\(ms(readyUS)) hint_ms=\(ms(hintUS))"
            + " mode_switch_ms=\(modeSwitch) capture_start_ms=\(ms(captureStartUS)) hello_ms=\(ms(firstHelloUS))"
            + " running_ms=\(ms(runningUS))"
            + (hintWaitUS == 0 ? "" : " hint_wait_ms=\(hintWaitUS / 1000) hint_peer=\(knownHintPeer ? "known" : "new")")
    }
}
