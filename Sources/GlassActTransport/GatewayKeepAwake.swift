import Foundation
public import Network
import GlassActSync
#if os(macOS)
import IOKit.ps
import notify
#endif

// MARK: - Gateway keep-awake (darko-display Wave 6A-1, an A/B behind toggles)
//
// A Mac's Wi-Fi radio dozes between sparse packets: on the home 6 GHz LAN the
// Studio's one-way delay to the Air was p95 314 ms / max 392 ms at 8 packets a
// second, and a 28-byte datagram to the default gateway every 10 ms cut it to
// p95 54–72 ms / max ≤ 95 ms over 3 of 3 repeats (Diag 1, 2026-12-06): the
// radio's doze timer is ~40–50 ms, and its own transmissions keep it awake.
// Sparse traffic is exactly when latency matters — a keystroke, a pointer over
// a still screen, the first input after a pause.
//
// Out of the QUIC stack (no recovery, congestion or idle-timer interaction)
// and first-hop only: unicast to the router of a verified, unmetered
// infrastructure Wi-Fi path, never across a WAN, never waking the peer's
// radio. Not on a hotspot (the network is expensive: the gateway may be an
// iPhone), on cellular, on a constrained (Low Data) path, or when the primary
// interface isn't Wi-Fi; torn down and rebuilt on every path change.

/// What the keep-awake needs to know about the primary network path.
public struct KeepAwakePath: Sendable, Equatable {
    public var satisfied: Bool
    /// The primary interface is Wi-Fi.
    public var primaryIsWiFi: Bool
    /// Metered (a Personal Hotspot is) or Low Data Mode.
    public var expensive: Bool
    public var constrained: Bool
    /// The primary interface's index (`IP_BOUND_IF`), 0 unknown.
    public var interfaceIndex: UInt32
    public var interfaceName: String
    /// The router to keep awake toward: IPv4 preferred, else the IPv6 (link-local) one.
    public var gateway: KeepAwakeGateway?

    public init(satisfied: Bool, primaryIsWiFi: Bool, expensive: Bool, constrained: Bool,
                interfaceIndex: UInt32, interfaceName: String = "", gateway: KeepAwakeGateway?) {
        self.satisfied = satisfied
        self.primaryIsWiFi = primaryIsWiFi
        self.expensive = expensive
        self.constrained = constrained
        self.interfaceIndex = interfaceIndex
        self.interfaceName = interfaceName
        self.gateway = gateway
    }

    public static let none = KeepAwakePath(satisfied: false, primaryIsWiFi: false, expensive: false,
                                           constrained: false, interfaceIndex: 0, gateway: nil)

    /// A verified, unmetered infrastructure Wi-Fi path with a router to send to.
    public var eligible: Bool {
        satisfied && primaryIsWiFi && !expensive && !constrained && interfaceIndex != 0 && gateway != nil
    }

    /// From an `NWPath` of the primary path (`NWPathMonitor()`).
    public init(_ path: NWPath) {
        let primary = path.availableInterfaces.first
        var gateway: KeepAwakeGateway?
        for endpoint in path.gateways {
            guard case let .hostPort(host, _) = endpoint else { continue }
            switch host {
            case let .ipv4(address):
                gateway = .ipv4(Array(address.rawValue))
            case let .ipv6(address) where gateway == nil:
                gateway = .ipv6(Array(address.rawValue), scope: UInt32(address.interface?.index ?? primary?.index ?? 0))
            default:
                break
            }
            if case .ipv4 = gateway { break }
        }
        self.init(satisfied: path.status == .satisfied,
                  primaryIsWiFi: primary?.type == .wifi && path.usesInterfaceType(.wifi),
                  expensive: path.isExpensive, constrained: path.isConstrained,
                  interfaceIndex: UInt32(primary?.index ?? 0), interfaceName: primary?.name ?? "",
                  gateway: gateway)
    }
}

/// A router address (raw bytes; an IPv6 one with its interface scope).
public enum KeepAwakeGateway: Sendable, Equatable, CustomStringConvertible {
    case ipv4([UInt8])
    case ipv6([UInt8], scope: UInt32)

    public var description: String {
        switch self {
        case let .ipv4(b) where b.count == 4: return b.map(String.init).joined(separator: ".")
        case let .ipv6(b, scope): return "ipv6(\(b.map { String(format: "%02x", $0) }.joined()))%\(scope)"
        default: return "?"
        }
    }
}

/// When the keep-awake runs (pure: the class feeds it, tests drive it).
public struct KeepAwakePolicy: Sendable, Equatable {
    /// The A/B toggle.
    public var enabled = false
    /// A session is live (the Host: from the transport's adoption, before
    /// the engine's HELLO; the Viewer: while connected).
    public var sessionLive = false
    /// The Viewer can't be seen (PAUSE_HINT): nothing moves.
    public var paused = false
    /// The Viewer's window is visible (the Host's is always true).
    public var foreground = true
    /// A laptop on battery (Host or Viewer, Wave 10B-2) doesn't spend its radio on this.
    public var onBattery = false
    /// It sleeps after this long without activity (damage, input, stream
    /// traffic) and wakes on the next.
    public var idleTimeoutUS: UInt64
    public var lastActivityUS: UInt64 = 0

    public init(idleTimeoutUS: UInt64) {
        self.idleTimeoutUS = idleTimeoutUS
    }

    public static let hostIdleTimeoutUS: UInt64 = 10_000_000
    public static let viewerIdleTimeoutUS: UInt64 = 30_000_000

    /// Whether to keep the radio awake now, on `path`. Activity stamped after `nowUS` was read (another
    /// thread's `noteActivity`) is fresh, not 2^64 µs old.
    public func armed(nowUS: UInt64, path: KeepAwakePath) -> Bool {
        enabled && sessionLive && !paused && foreground && !onBattery && path.eligible
            && lastActivityUS != 0 && KeepAwakePolicy.elapsed(since: lastActivityUS, nowUS: nowUS) < idleTimeoutUS
    }

    /// Off for the battery alone (Wave 10B-2 review): plugged in, it would run on the next
    /// activity. The keep-awake keeps asking the power source meanwhile, so plugging a laptop
    /// back in resumes it for the live session; off for anything else as well, there's nothing
    /// to wait for.
    public func waitsForPower(nowUS: UInt64, path: KeepAwakePath) -> Bool {
        guard onBattery else { return false }
        var plugged = self
        plugged.onBattery = false
        plugged.lastActivityUS = max(nowUS, 1)
        return plugged.armed(nowUS: nowUS, path: path)
    }

    /// `nowUS - thenUS`, 0 when `thenUS` is later: a stamp another thread stored after `nowUS` was read.
    @inline(__always)
    public static func elapsed(since thenUS: UInt64, nowUS: UInt64) -> UInt64 {
        nowUS > thenUS ? nowUS - thenUS : 0
    }
}

/// The keep-awake: a path monitor, a 10 ms timer while armed, and a UDP
/// socket bound to the Wi-Fi interface sending 28-byte datagrams (no
/// payload) to the router's discard port. Thread-safe: setters hop to its
/// queue; `noteActivity` is an atomic store, cheap from any thread.
public final class GatewayKeepAwake: @unchecked Sendable {
    public enum Role: Sendable { case host, viewer }

    public static let intervalUS: UInt64 = 10_000
    /// How often the power source is asked while the keep-awake is evaluated or ticking.
    public static let batteryCheckIntervalUS: UInt64 = 2_000_000
    public static let discardPort: UInt16 = 9
    /// Consecutive refusals of the kinds a dead route gives before it stops
    /// until the path changes.
    static let maxRouteErrors = 3

    public struct Stats: Sendable, Equatable {
        public var sent = 0
        /// Ticks skipped because our own traffic had just kept the radio awake.
        public var skippedRecentTraffic = 0
        public var sendErrors = 0
        /// Sockets built (one per eligible path or gateway change).
        public var sockets = 0
        public var armed = false
        /// Off for the battery alone, asking the power source again (`KeepAwakePolicy.waitsForPower`).
        public var waitingForPower = false
        public var eligible = false
        public var gateway = ""
    }

    public let role: Role
    private let queue: DispatchQueue
    private let port: UInt16
    private var lastTrafficUS: (@Sendable () -> UInt64)?
    private let clock: @Sendable () -> UInt64
    private let monitors: Bool
    private var monitor: NWPathMonitor?
    private var timer: (any DispatchSourceTimer)?
    private var fd: Int32 = -1
    private var socketPath = KeepAwakePath.none
    private var path = KeepAwakePath.none
    private var policy: KeepAwakePolicy
    private var routeErrors = 0
    private var routeDead = false
    private var lastBatteryCheckUS: UInt64 = 0
    private let onBatteryPower: @Sendable () -> Bool
    /// While it waits for power: the power source asked again this often (wall time).
    private let powerRecheckUS: UInt64
    private var powerTimer: (any DispatchSourceTimer)?
    #if os(macOS)
    /// The system's power-source notification (`kIOPSNotifyPowerSource`), while `start`ed.
    private var powerNotifyToken: Int32 = NOTIFY_TOKEN_INVALID
    #endif
    private var stats = Stats()
    private let activityUS = Atomic<UInt64>(0)
    /// Set while it's idle-asleep: the next activity hops to the queue to wake it.
    private let sleeping = Atomic<Bool>(false)
    private var onStatus: (@Sendable (String) -> Void)?

    /// - `lastTrafficUS`: when this app's own session last sent (its clock);
    ///   a tick within `intervalUS` of it is skipped. Nil: never skipped.
    /// - `onBattery`: whether the device runs on its battery now, asked at most every
    ///   `batteryCheckIntervalUS` while it's being evaluated, for either role (Wave 10B-2: a Viewer
    ///   laptop unplugged doesn't run a 10 ms timer either). The Mac's power source by default;
    ///   never on battery elsewhere, as before.
    ///   Off for the battery alone, it doesn't wait for some other event to ask again (Wave 10B-2
    ///   review): the system's power-source notification asks at once (macOS, while `start`ed,
    ///   with `monitorsPath`), and it asks every `powerRecheckUS` meanwhile in any case, so a
    ///   laptop plugged back in resumes it for the live session.
    /// - `port`, `monitorsPath`, `clock`, `onBattery`, `powerRecheckUS`: tests (a loopback
    ///   "gateway", an injected path, a fake power source, a quicker recheck).
    public init(role: Role, enabled: Bool, lastTrafficUS: (@Sendable () -> UInt64)? = nil,
                port: UInt16 = GatewayKeepAwake.discardPort, monitorsPath: Bool = true,
                clock: @escaping @Sendable () -> UInt64 = { MonotonicClock.nowUS },
                onBattery: @escaping @Sendable () -> Bool = GatewayKeepAwake.systemOnBattery,
                powerRecheckUS: UInt64 = GatewayKeepAwake.batteryCheckIntervalUS) {
        self.role = role
        self.port = port
        self.lastTrafficUS = lastTrafficUS
        self.clock = clock
        self.onBatteryPower = onBattery
        self.powerRecheckUS = max(powerRecheckUS, 1_000)
        self.monitors = monitorsPath
        queue = DispatchQueue(label: "glassact.keepawake", qos: .userInteractive)
        policy = KeepAwakePolicy(idleTimeoutUS: role == .host ? KeepAwakePolicy.hostIdleTimeoutUS
                                                              : KeepAwakePolicy.viewerIdleTimeoutUS)
        policy.enabled = enabled
    }

    deinit {
        monitor?.cancel()
        timer?.cancel()
        powerTimer?.cancel()
        #if os(macOS)
        if powerNotifyToken != NOTIFY_TOKEN_INVALID { notify_cancel(powerNotifyToken) }
        #endif
        if fd >= 0 { close(fd) }
    }

    /// Starts watching the path, and the power source (nothing is sent until the policy arms it).
    public func start() {
        queue.async { [self] in
            guard policy.enabled, monitor == nil, monitors else { return }
            let m = NWPathMonitor()
            m.pathUpdateHandler = { [weak self] p in self?.apply(path: KeepAwakePath(p)) }
            m.start(queue: queue)
            monitor = m
            #if os(macOS)
            // Plugged in or unplugged: asked again at once, not at the next check.
            var token: Int32 = NOTIFY_TOKEN_INVALID
            if powerNotifyToken == NOTIFY_TOKEN_INVALID,
               notify_register_dispatch(kIOPSNotifyPowerSource, &token, queue, { [weak self] _ in
                   self?.recheckPower()
               }) == UInt32(NOTIFY_STATUS_OK) {
                powerNotifyToken = token
            }
            #endif
        }
    }

    /// Stops everything (the session ended). Idempotent.
    public func stop() {
        queue.async { [self] in
            monitor?.cancel()
            monitor = nil
            #if os(macOS)
            if powerNotifyToken != NOTIFY_TOKEN_INVALID {
                notify_cancel(powerNotifyToken)
                powerNotifyToken = NOTIFY_TOKEN_INVALID
            }
            #endif
            policy.sessionLive = false
            reevaluate()
        }
    }

    /// Where its on/off lines go (its queue).
    public func setStatusHandler(_ handler: (@Sendable (String) -> Void)?) {
        queue.async { [self] in onStatus = handler }
    }

    public func setEnabled(_ enabled: Bool) { update { $0.enabled = enabled } }
    public func setSessionLive(_ live: Bool) { update { $0.sessionLive = live } }
    public func setPaused(_ paused: Bool) { update { $0.paused = paused } }
    public func setForeground(_ foreground: Bool) { update { $0.foreground = foreground } }

    /// Damage, input or stream traffic: wakes it if it slept. Any thread.
    public func noteActivity() {
        activityUS.store(max(clock(), 1), ordering: .relaxed)
        if sleeping.load(ordering: .relaxed) {
            queue.async { [self] in reevaluate() }
        }
    }

    /// When this app's own session last sent (its clock): a tick within
    /// `intervalUS` of it is skipped, the radio being awake already.
    public func setTrafficSource(_ source: (@Sendable () -> UInt64)?) {
        queue.async { [self] in lastTrafficUS = source }
    }

    /// The path changed (the monitor, or a test).
    func apply(path newPath: KeepAwakePath) {
        dispatchPrecondition(condition: .onQueue(queue))
        path = newPath
        routeDead = false
        routeErrors = 0
        if newPath != socketPath { closeSocket() } // a new route: a new socket
        reevaluate()
    }

    /// Tests: a path as the monitor would report it.
    public func injectPath(_ newPath: KeepAwakePath) {
        queue.async { [self] in apply(path: newPath) }
    }

    /// Its counters (waits for the queue).
    public var currentStats: Stats { queue.sync { stats } }

    private func update(_ change: @escaping @Sendable (inout KeepAwakePolicy) -> Void) {
        queue.async { [self] in
            change(&policy)
            reevaluate()
        }
    }

    /// The power source may have changed (its notification, or the recheck while it waits for
    /// power): asked now, whatever the check interval.
    private func recheckPower() {
        dispatchPrecondition(condition: .onQueue(queue))
        reevaluate(askingPower: true)
    }

    private func reevaluate(askingPower: Bool = false) {
        let now = clock()
        policy.lastActivityUS = activityUS.load(ordering: .relaxed)
        // Both roles (Wave 10B-2): an AC-powered Viewer may keep its radio awake, an unplugged one doesn't.
        if askingPower || lastBatteryCheckUS == 0
            || KeepAwakePolicy.elapsed(since: lastBatteryCheckUS, nowUS: now) >= Self.batteryCheckIntervalUS {
            lastBatteryCheckUS = max(now, 1)
            policy.onBattery = onBatteryPower()
        }
        let armed = policy.armed(nowUS: now, path: path) && !routeDead
        // Off for the battery alone: nothing else would ask the power source again (no timer
        // ticks, and activity doesn't hop here), so a slow recheck does until that changes.
        let waitingForPower = !routeDead && policy.waitsForPower(nowUS: now, path: path)
        stats.waitingForPower = waitingForPower
        if waitingForPower {
            if powerTimer == nil {
                let t = DispatchSource.makeTimerSource(queue: queue)
                let interval = Int(powerRecheckUS)
                t.schedule(deadline: .now() + .microseconds(interval), repeating: .microseconds(interval),
                           leeway: .microseconds(interval / 10))
                t.setEventHandler { [weak self] in self?.recheckPower() }
                t.resume()
                powerTimer = t
            }
        } else {
            powerTimer?.cancel()
            powerTimer = nil
        }
        stats.eligible = path.eligible
        stats.gateway = path.gateway?.description ?? ""
        // Asleep for want of activity alone (fresh activity would arm it):
        // the next activity hops here to wake it. Off for any other reason,
        // activity needn't hop at all.
        var fresh = policy
        fresh.lastActivityUS = max(now, 1)
        sleeping.store(!armed && !routeDead && fresh.armed(nowUS: now, path: path), ordering: .relaxed)
        if armed != stats.armed {
            stats.armed = armed
            onStatus?("gateway keep-awake \(armed ? "on" : "off") (\(role == .host ? "host" : "viewer"), "
                      + "\(path.interfaceName.isEmpty ? "no interface" : path.interfaceName) → \(stats.gateway.isEmpty ? "no gateway" : stats.gateway))")
        }
        if armed {
            if timer == nil {
                let t = DispatchSource.makeTimerSource(flags: .strict, queue: queue)
                t.schedule(deadline: .now(), repeating: .microseconds(Int(Self.intervalUS)), leeway: .microseconds(1_000))
                t.setEventHandler { [weak self] in self?.fire() }
                t.resume()
                timer = t
            }
        } else {
            timer?.cancel()
            timer = nil
            if path != socketPath || !path.eligible || !policy.sessionLive { closeSocket() }
        }
    }

    private func fire() {
        let now = clock()
        // Asleep once activity is older than the idle timeout (none at all: idle).
        let activity = activityUS.load(ordering: .relaxed)
        let idle = activity == 0 || KeepAwakePolicy.elapsed(since: activity, nowUS: now) >= policy.idleTimeoutUS
        if idle || KeepAwakePolicy.elapsed(since: lastBatteryCheckUS, nowUS: now) >= Self.batteryCheckIntervalUS {
            reevaluate()
            guard timer != nil else { return }
        }
        if let lastTrafficUS, KeepAwakePolicy.elapsed(since: lastTrafficUS(), nowUS: now) < Self.intervalUS {
            stats.skippedRecentTraffic += 1
            return
        }
        guard fd >= 0 || openSocket() else { return }
        let sent: Int
        switch socketPath.gateway {
        case let .ipv4(bytes)?:
            var addr = sockaddr_in()
            addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
            addr.sin_family = sa_family_t(AF_INET)
            addr.sin_port = port.bigEndian
            withUnsafeMutableBytes(of: &addr.sin_addr) { $0.copyBytes(from: bytes.prefix(4)) }
            sent = withUnsafePointer(to: &addr) { ptr in
                ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                    sendto(fd, nil, 0, 0, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
                }
            }
        case let .ipv6(bytes, scope)?:
            var addr = sockaddr_in6()
            addr.sin6_len = UInt8(MemoryLayout<sockaddr_in6>.size)
            addr.sin6_family = sa_family_t(AF_INET6)
            addr.sin6_port = port.bigEndian
            addr.sin6_scope_id = scope
            withUnsafeMutableBytes(of: &addr.sin6_addr) { $0.copyBytes(from: bytes.prefix(16)) }
            sent = withUnsafePointer(to: &addr) { ptr in
                ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                    sendto(fd, nil, 0, 0, $0, socklen_t(MemoryLayout<sockaddr_in6>.size))
                }
            }
        case nil:
            return
        }
        if sent >= 0 {
            stats.sent += 1
            routeErrors = 0
            return
        }
        let code = errno
        stats.sendErrors += 1
        // A full buffer is transient; a dead route isn't. (The socket is
        // unconnected, so a router's ICMP port-unreachable answers to the
        // discard port never surface here: they're expected, and harmless.)
        if code == ENETUNREACH || code == EHOSTUNREACH || code == EADDRNOTAVAIL || code == ENETDOWN || code == EHOSTDOWN {
            routeErrors += 1
            if routeErrors >= Self.maxRouteErrors {
                routeDead = true
                onStatus?("gateway keep-awake stopped: errno \(code) (until the path changes)")
                reevaluate()
            }
        }
    }

    private func openSocket() -> Bool {
        guard let gateway = path.gateway, path.eligible else { return false }
        let family: Int32
        switch gateway {
        case .ipv4: family = AF_INET
        case .ipv6: family = AF_INET6
        }
        let s = socket(family, SOCK_DGRAM, IPPROTO_UDP)
        guard s >= 0 else { return false }
        let flags = fcntl(s, F_GETFL, 0)
        if flags >= 0 { _ = fcntl(s, F_SETFL, flags | O_NONBLOCK) }
        var one: Int32 = 1
        _ = setsockopt(s, SOL_SOCKET, SO_NOSIGPIPE, &one, socklen_t(MemoryLayout<Int32>.size))
        // Bound to the Wi-Fi interface: the datagram never leaves by another route.
        var index = Int32(bitPattern: path.interfaceIndex)
        let bound = family == AF_INET
            ? setsockopt(s, IPPROTO_IP, IP_BOUND_IF, &index, socklen_t(MemoryLayout<Int32>.size))
            : setsockopt(s, IPPROTO_IPV6, IPV6_BOUND_IF, &index, socklen_t(MemoryLayout<Int32>.size))
        guard bound == 0 else {
            close(s)
            return false
        }
        fd = s
        socketPath = path
        stats.sockets += 1
        return true
    }

    private func closeSocket() {
        if fd >= 0 { close(fd) }
        fd = -1
        socketPath = .none
    }

    /// The device is running on its battery: a Mac laptop unplugged. False elsewhere (iOS and
    /// iPadOS have no IOKit power sources; their keep-awake never checked).
    public static func systemOnBattery() -> Bool {
        #if os(macOS)
        guard let info = IOPSCopyPowerSourcesInfo()?.takeRetainedValue(),
              let type = IOPSGetProvidingPowerSourceType(info)?.takeUnretainedValue() as String? else { return false }
        return type == kIOPSBatteryPowerValue
        #else
        return false
        #endif
    }
}
