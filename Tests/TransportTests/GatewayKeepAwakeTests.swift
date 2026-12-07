import Foundation
import Testing
import GlassActSync
@testable import GlassActTransport

/// The gateway keep-awake (darko-display Wave 6A-1): first-hop datagrams that
/// keep a Mac's Wi-Fi radio out of power save, only on a verified, unmetered
/// infrastructure Wi-Fi path, only while a session is in use.
@Suite struct GatewayKeepAwakeTests {
    private static let router = KeepAwakeGateway.ipv4([192, 168, 50, 1])

    private func wifi(gateway: KeepAwakeGateway? = router, index: UInt32 = 7, name: String = "en1") -> KeepAwakePath {
        KeepAwakePath(satisfied: true, primaryIsWiFi: true, expensive: false, constrained: false,
                      interfaceIndex: index, interfaceName: name, gateway: gateway)
    }

    @Test func onlyAnUnmeteredInfrastructureWiFiPathIsEligible() {
        #expect(wifi().eligible)
        var hotspot = wifi()
        hotspot.expensive = true // a Personal Hotspot: the gateway may be an iPhone
        #expect(!hotspot.eligible)
        var lowData = wifi()
        lowData.constrained = true
        #expect(!lowData.eligible)
        var wired = wifi()
        wired.primaryIsWiFi = false // Ethernet, cellular, a tunnel first
        #expect(!wired.eligible)
        var down = wifi()
        down.satisfied = false
        #expect(!down.eligible)
        #expect(!wifi(gateway: nil).eligible, "no router to send to")
        #expect(!wifi(index: 0).eligible, "no interface to bind to")
        #expect(wifi(gateway: .ipv6([0xfe, 0x80] + [UInt8](repeating: 0, count: 13) + [1], scope: 7)).eligible,
                "an IPv6-only network's link-local router")
        #expect(!KeepAwakePath.none.eligible)
    }

    @Test func thePolicyArmsOnlyALiveVisibleSessionInUse() {
        var p = KeepAwakePolicy(idleTimeoutUS: KeepAwakePolicy.hostIdleTimeoutUS)
        let path = wifi()
        p.sessionLive = true
        p.lastActivityUS = 1_000_000
        #expect(!p.armed(nowUS: 1_000_000, path: path), "off unless the toggle is on")
        p.enabled = true
        #expect(p.armed(nowUS: 1_000_000, path: path))
        #expect(!p.armed(nowUS: 1_000_000, path: .none), "an ineligible path")
        #expect(p.armed(nowUS: 10_999_999, path: path))
        #expect(!p.armed(nowUS: 11_000_000, path: path), "asleep 10 s after the last activity")
        for change: (inout KeepAwakePolicy) -> Void in [{ $0.sessionLive = false }, { $0.paused = true },
                                                        { $0.foreground = false }, { $0.onBattery = true },
                                                        { $0.lastActivityUS = 0 }] {
            var q = p
            change(&q)
            #expect(!q.armed(nowUS: 1_000_000, path: path))
        }
    }

    /// Wave 10B-2 review: off for the battery alone, it waits for power (asking the power source
    /// again); off for anything else as well, there's nothing to wait for. Activity needn't be
    /// fresh: plugged back in, the next activity arms it.
    @Test func onlyTheBatteryHoldingItOffWaitsForPower() {
        var p = KeepAwakePolicy(idleTimeoutUS: KeepAwakePolicy.viewerIdleTimeoutUS)
        let path = wifi()
        p.enabled = true
        p.sessionLive = true
        p.lastActivityUS = 1_000_000
        #expect(!p.waitsForPower(nowUS: 1_000_000, path: path), "on AC: armed, nothing to wait for")
        p.onBattery = true
        #expect(p.waitsForPower(nowUS: 1_000_000, path: path))
        #expect(p.waitsForPower(nowUS: 100_000_000, path: path), "idle as well: still the battery's")
        var noActivity = p
        noActivity.lastActivityUS = 0
        #expect(noActivity.waitsForPower(nowUS: 1_000_000, path: path))
        #expect(!p.waitsForPower(nowUS: 1_000_000, path: .none), "an ineligible path too")
        for change: (inout KeepAwakePolicy) -> Void in [{ $0.enabled = false }, { $0.sessionLive = false },
                                                        { $0.paused = true }, { $0.foreground = false }] {
            var q = p
            change(&q)
            #expect(!q.waitsForPower(nowUS: 1_000_000, path: path))
        }
    }

    /// Activity stamped by another thread after the clock was read (`noteActivity` racing `reevaluate`
    /// or the timer) is fresh: a wrapping `now - stamp` read it as ~2^64 µs old and put the keep-awake
    /// to sleep on fresh activity.
    @Test func activityNewerThanTheClockReadIsFresh() {
        var p = KeepAwakePolicy(idleTimeoutUS: KeepAwakePolicy.hostIdleTimeoutUS)
        p.enabled = true
        p.sessionLive = true
        p.lastActivityUS = 5_000_100
        #expect(p.armed(nowUS: 5_000_000, path: wifi()), "stamped 100 µs after now was read")
        #expect(KeepAwakePolicy.elapsed(since: 5_000_100, nowUS: 5_000_000) == 0)
        #expect(KeepAwakePolicy.elapsed(since: 1_000_000, nowUS: 5_000_000) == 4_000_000)
        #expect(KeepAwakePolicy.elapsed(since: 0, nowUS: 5_000_000) == 5_000_000)
    }

    /// A UDP socket on loopback standing in for the router.
    private final class Receiver {
        let fd: Int32
        let port: UInt16
        init() {
            let s = socket(AF_INET, SOCK_DGRAM, IPPROTO_UDP)
            var addr = sockaddr_in()
            addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
            addr.sin_family = sa_family_t(AF_INET)
            addr.sin_addr.s_addr = inet_addr("127.0.0.1")
            _ = withUnsafePointer(to: &addr) {
                $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { bind(s, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) }
            }
            var len = socklen_t(MemoryLayout<sockaddr_in>.size)
            _ = withUnsafeMutablePointer(to: &addr) {
                $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { getsockname(s, $0, &len) }
            }
            _ = fcntl(s, F_SETFL, fcntl(s, F_GETFL, 0) | O_NONBLOCK)
            fd = s
            port = UInt16(bigEndian: addr.sin_port)
        }
        deinit { close(fd) }
        /// Datagrams waiting (drained), and their sizes.
        func drain() -> [Int] {
            var sizes: [Int] = []
            var buf = [UInt8](repeating: 0, count: 64)
            while true {
                let n = recv(fd, &buf, buf.count, 0)
                if n < 0 { break }
                sizes.append(n)
            }
            return sizes
        }
    }

    private func loopback(_ name: String = "lo0") -> KeepAwakePath {
        wifi(gateway: .ipv4([127, 0, 0, 1]), index: if_nametoindex("lo0"), name: name)
    }

    /// End to end: empty datagrams to the "router" every 10 ms while armed;
    /// none once the path turns ineligible (a hotspot); a new socket for a
    /// new route; asleep after the idle timeout and awake again on the next
    /// activity; none while the session's own traffic keeps the radio awake.
    @Test func itSendsOnlyWhileArmedAndFollowsThePath() {
        let receiver = Receiver()
        let now = Atomic<UInt64>(5_000_000)
        let keep = GatewayKeepAwake(role: .viewer, enabled: true, port: receiver.port, monitorsPath: false,
                                    clock: { now.load(ordering: .relaxed) })
        keep.injectPath(loopback())
        keep.setSessionLive(true)
        keep.noteActivity()
        usleep(150_000)
        let first = receiver.drain()
        #expect(first.count >= 5, "\(first.count) datagrams in 150 ms")
        #expect(first.allSatisfy { $0 == 0 }, "no payload: 28 bytes on the wire")
        #expect(keep.currentStats.armed && keep.currentStats.sockets == 1)

        var hotspot = loopback()
        hotspot.expensive = true
        keep.injectPath(hotspot)
        usleep(20_000)
        _ = receiver.drain()
        usleep(100_000)
        #expect(receiver.drain().isEmpty, "nothing on a hotspot")
        #expect(!keep.currentStats.armed)

        keep.injectPath(loopback("lo0-renamed")) // a route change: a new socket
        usleep(100_000)
        #expect(!receiver.drain().isEmpty)
        #expect(keep.currentStats.sockets == 2)

        now.store(now.load(ordering: .relaxed) + KeepAwakePolicy.viewerIdleTimeoutUS, ordering: .relaxed)
        usleep(30_000) // the next tick sees the idle timeout
        _ = receiver.drain()
        usleep(100_000)
        #expect(receiver.drain().isEmpty, "asleep after the idle timeout")
        keep.noteActivity()
        usleep(100_000)
        #expect(!receiver.drain().isEmpty, "the next activity wakes it")

        keep.setTrafficSource { now.load(ordering: .relaxed) } // our own traffic, just now
        usleep(20_000)
        _ = receiver.drain()
        let skipped = keep.currentStats.skippedRecentTraffic
        usleep(100_000)
        #expect(receiver.drain().isEmpty, "the session's own traffic keeps the radio awake")
        #expect(keep.currentStats.skippedRecentTraffic > skipped)
        // Our own send stamped just after the tick read its clock (another queue): recent, not ~2^64 µs old.
        keep.setTrafficSource { now.load(ordering: .relaxed) + 1_000 }
        usleep(20_000)
        _ = receiver.drain()
        usleep(100_000)
        #expect(receiver.drain().isEmpty, "a send newer than the clock read keeps the radio awake too")

        keep.stop()
        usleep(20_000)
        _ = receiver.drain()
        usleep(60_000)
        #expect(receiver.drain().isEmpty, "nothing after the session ends")
    }

    /// Wave 10B-2: the battery check covers both roles. Plugged in, a Viewer's (and a Host's)
    /// keep-awake sends; unplugged at the start it never arms, and unplugged mid-session it stops by
    /// the next check (`batteryCheckIntervalUS`), so a laptop on battery never spins the 10 ms timer.
    @Test(arguments: [GatewayKeepAwake.Role.viewer, .host])
    func itRunsOnlyOnACPowerForEitherRole(role: GatewayKeepAwake.Role) {
        let receiver = Receiver()
        let now = Atomic<UInt64>(5_000_000)
        let battery = Atomic<Bool>(true)
        let keep = GatewayKeepAwake(role: role, enabled: true, port: receiver.port, monitorsPath: false,
                                    clock: { now.load(ordering: .relaxed) },
                                    onBattery: { battery.load(ordering: .relaxed) })
        keep.injectPath(loopback())
        keep.setSessionLive(true)
        keep.noteActivity()
        usleep(100_000)
        #expect(receiver.drain().isEmpty, "unplugged: nothing sent")
        #expect(!keep.currentStats.armed && keep.currentStats.sockets == 0, "no timer, no socket")

        battery.store(false, ordering: .relaxed) // plugged in; the next session starts
        now.store(now.load(ordering: .relaxed) + GatewayKeepAwake.batteryCheckIntervalUS, ordering: .relaxed)
        keep.setSessionLive(true)
        keep.noteActivity()
        usleep(100_000)
        #expect(receiver.drain().count >= 3, "on AC it sends")
        #expect(keep.currentStats.armed)

        battery.store(true, ordering: .relaxed) // unplugged mid-session
        usleep(30_000)
        #expect(keep.currentStats.armed, "asked again only once the check interval passed")
        now.store(now.load(ordering: .relaxed) + GatewayKeepAwake.batteryCheckIntervalUS, ordering: .relaxed)
        keep.noteActivity()
        usleep(30_000) // the next tick asks the power source
        _ = receiver.drain()
        usleep(100_000)
        #expect(receiver.drain().isEmpty, "stopped on battery")
        #expect(!keep.currentStats.armed)
        keep.stop()
    }

    /// Wave 10B-2 review: a live session on a laptop unplugged and plugged back in. Off for the
    /// battery alone, it asks the power source again (every `powerRecheckUS` here; the system's
    /// power-source notification asks at once in the app) and resumes with nothing else
    /// happening: no activity, no setter, the clock still. It stops asking once it's on, and
    /// once the session ends.
    @Test(arguments: [GatewayKeepAwake.Role.viewer, .host])
    func pluggedBackInItResumesForTheLiveSession(role: GatewayKeepAwake.Role) {
        let receiver = Receiver()
        let now = Atomic<UInt64>(5_000_000)
        let battery = Atomic<Bool>(true)
        let keep = GatewayKeepAwake(role: role, enabled: true, port: receiver.port, monitorsPath: false,
                                    clock: { now.load(ordering: .relaxed) },
                                    onBattery: { battery.load(ordering: .relaxed) }, powerRecheckUS: 20_000)
        keep.injectPath(loopback())
        keep.setSessionLive(true)
        keep.noteActivity()
        usleep(100_000)
        #expect(receiver.drain().isEmpty, "unplugged: nothing sent")
        let unplugged = keep.currentStats
        #expect(!unplugged.armed && unplugged.waitingForPower, "off for the battery alone: it keeps asking")

        battery.store(false, ordering: .relaxed) // plugged back in, and nothing else
        usleep(150_000)
        let plugged = keep.currentStats
        #expect(plugged.armed, "resumed")
        #expect(!plugged.waitingForPower, "on: nothing to wait for")
        #expect(receiver.drain().count >= 3, "sending again")

        battery.store(true, ordering: .relaxed)
        now.store(now.load(ordering: .relaxed) + GatewayKeepAwake.batteryCheckIntervalUS, ordering: .relaxed)
        keep.noteActivity()
        usleep(60_000) // the next tick asks the power source: unplugged again
        #expect(keep.currentStats.waitingForPower)
        keep.stop()
        usleep(30_000)
        let stopped = keep.currentStats
        #expect(!stopped.armed && !stopped.waitingForPower, "the session ended: nothing to wait for")
        battery.store(false, ordering: .relaxed)
        _ = receiver.drain()
        usleep(100_000)
        #expect(receiver.drain().isEmpty && !keep.currentStats.armed, "no session, plugged in: still off")
    }
}
