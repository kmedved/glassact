import Darwin
import Foundation
import GlassActSync
import GlassActTestSupport
import Testing
@testable import GlassActTransport

/// DESIGN §13 — the listener follows a viewer to a new source address (NAT
/// rebinding) only on a packet rust/quic authenticated (AEAD opened, a packet
/// number it hadn't seen) once the handshake is confirmed. Before the fix the
/// address moved on any packet whose connection ID matched: a forged short
/// header from anywhere redirected the session's next flush to the forger.
@Suite(.serialized, .tags(.quic), .notInFastLane) struct QUICAddressSpoofTests {
    /// Forged 1-RTT packets carrying the session's connection ID, sent from
    /// another address (`[::1]`, another port) than the viewer's
    /// (`127.0.0.1`): none authenticates, so the session's packets keep going
    /// to the viewer and none reaches the forger.
    @Test func spoofedShortHeaderFromNewAddressIsIgnored() throws {
        let (identity, fingerprint) = try QUICLoopbackTests.makeTestIdentity()
        let controlBytes = Atomic<Int>(0)
        guard let session = try QUICLoopbackTests.makeSession(
            fingerprint: fingerprint, identity: identity,
            configureHost: { _ in },
            configureClient: { client in
                client.onControl = { controlBytes.add($0.count, ordering: .relaxed) }
            }
        ) else {
            Issue.record("QUIC loopback session failed to become ready")
            return
        }
        defer {
            session.client.cancel()
            session.host.cancel()
            session.server.cancel()
        }
        guard let before = session.server.testCurrentPeer(), let port = session.server.port else {
            Issue.record("no listener session")
            return
        }
        #expect(before.host == "127.0.0.1")

        let attacker = try TestUDPSocket(family: AF_INET6, host: "::1")
        defer { attacker.close() }
        var rng: UInt64 = 0x5EED_5B00F
        for _ in 0..<64 {
            var packet = [UInt8](repeating: 0, count: 69)
            packet[0] = 0x40 | UInt8(truncatingIfNeeded: Self.next(&rng) & 0x3F)
            for (i, b) in before.cid.prefix(8).enumerated() { packet[1 + i] = b }
            for i in 9..<packet.count { packet[i] = UInt8(truncatingIfNeeded: Self.next(&rng)) }
            attacker.send(packet, toHost: "::1", port: port)
        }

        // The session's next flushes: 20 control messages over a second.
        let message = Data(repeating: 0x42, count: 10)
        for _ in 0..<20 {
            session.host.sendControl(message)
            Thread.sleep(forTimeInterval: 0.05)
        }
        let leaked = attacker.receiveCount(within: 1.5)
        #expect(leaked == 0, "the forger received \(leaked) of the session's packets")
        let deadline = Date().addingTimeInterval(3)
        while controlBytes.load(ordering: .relaxed) < 200 && Date() < deadline { Thread.sleep(forTimeInterval: 0.02) }
        #expect(controlBytes.load(ordering: .relaxed) == 200, "the viewer gets every control message")
        let after = session.server.testCurrentPeer()
        #expect(after?.host == before.host && after?.port == before.port, "the session's address never moved")
        #expect(!session.serverQueue.sync { session.host.isFinished })
    }

    /// A genuine packet, copied and re-sent from another address after the
    /// original arrived, is a duplicate (`gq_recv` false): the address
    /// doesn't follow the copy, and the copier hears nothing.
    @Test func replayedGenuinePacketFromNewAddressIsIgnored() throws {
        let (identity, fingerprint) = try QUICLoopbackTests.makeTestIdentity()
        let relayed = try RelayedSession(identity: identity, fingerprint: fingerprint) { try TapRelay(relay: $0) }
        defer { relayed.close() }
        guard let tap = relayed.relay as? TapRelay else { return }
        // Some traffic both ways after the handshake, all of it tapped.
        for i in 0..<40 {
            relayed.host.sendControl(Data(repeating: UInt8(i), count: 32))
            relayed.client.sendDatagram(Data(repeating: 0x11, count: 200))
            Thread.sleep(forTimeInterval: 0.01)
        }
        Thread.sleep(forTimeInterval: 0.5)
        #expect(tap.copiesSent.load(ordering: .relaxed) > 40, "the tap replayed the viewer's packets")
        #expect(tap.copierReceived.load(ordering: .relaxed) == 0, "the host never answered the copier")
        let peer = relayed.server.testCurrentPeer()
        #expect(peer?.port == tap.primaryPort, "the session stays at the original source")
        #expect(!relayed.serverQueue.sync { relayed.host.isFinished })
    }

    /// The rule itself: only an authenticated packet with the highest packet
    /// number so far, after confirmation, moves the address.
    @Test func addressNeverAdoptedBeforeConfirmation() {
        for accepted in [false, true] {
            for highest in [false, true] {
                for confirmed in [false, true] {
                    #expect(RustQUICConnection.adoptsSource(accepted: accepted, highest: highest, confirmed: confirmed)
                                == (accepted && highest && confirmed))
                }
            }
        }
    }

    /// The viewer's NAT re-binds (a new source port) mid-session: the host
    /// follows its authenticated packets there and the session carries on.
    @Test func natRebindingIsStillFollowed() throws {
        let (identity, fingerprint) = try QUICLoopbackTests.makeTestIdentity()
        let hostDatagrams = Atomic<Int>(0)
        let clientDatagrams = Atomic<Int>(0)
        let relayed = try RelayedSession(identity: identity, fingerprint: fingerprint,
                                         configureHost: { host in
                                             host.onDatagram = { _ in hostDatagrams.add(1, ordering: .relaxed) }
                                         },
                                         configureClient: { client in
                                             client.onDatagram = { _ in clientDatagrams.add(1, ordering: .relaxed) }
                                         }) { try RebindingRelay(relay: $0, rebindAfter: 200) }
        defer { relayed.close() }
        guard let rebinding = relayed.relay as? RebindingRelay else { return }
        let payload = Data(repeating: 0x33, count: 400)
        let end = Date().addingTimeInterval(5)
        var hostAtRebind = -1
        while Date() < end {
            relayed.client.sendDatagram(payload)
            relayed.host.sendDatagram(payload)
            relayed.host.sendControl(Data([0x01]))
            if hostAtRebind < 0, rebinding.rebound.load(ordering: .relaxed) {
                hostAtRebind = hostDatagrams.load(ordering: .relaxed)
            }
            Thread.sleep(forTimeInterval: 0.01)
        }
        #expect(rebinding.rebound.load(ordering: .relaxed), "the relay re-bound mid-session")
        #expect(hostAtRebind >= 0 && hostDatagrams.load(ordering: .relaxed) > hostAtRebind + 100,
                "the host kept receiving after the re-bind")
        #expect(clientDatagrams.load(ordering: .relaxed) > 300, "the viewer kept receiving (host followed it)")
        #expect(!relayed.serverQueue.sync { relayed.host.isFinished })
        #expect(!relayed.clientQueue.sync { relayed.client.isFinished })
        #expect(relayed.server.testCurrentPeer()?.port == rebinding.currentPort, "the host follows to the new port")
    }

    private static func next(_ s: inout UInt64) -> UInt64 {
        s ^= s << 13; s ^= s >> 7; s ^= s << 17
        return s
    }
}

// MARK: - Helpers

/// A listener and a viewer dialing it through a relay on loopback; both ready.
final class RelayedSession {
    let server: QUICServer
    let host: QUICTransport
    let client: QUICTransport
    let relay: UDPRelay
    let serverQueue = DispatchQueue(label: "test.relayed.server")
    let clientQueue = DispatchQueue(label: "test.relayed.client")

    struct NotReady: Error {}

    init(identity: SecIdentity, fingerprint: String,
         configureHost: @escaping (QUICTransport) -> Void = { _ in },
         configureClient: (QUICTransport) -> Void = { _ in },
         makeRelay: (_ targetPort: UInt16) throws -> UDPRelay) throws {
        server = try QUICServer(port: 0, identity: identity, queue: serverQueue)
        let listening = DispatchSemaphore(value: 0)
        let hostReady = DispatchSemaphore(value: 0)
        let hostBox = Mutex<QUICTransport?>(nil)
        server.onReady = { listening.signal() }
        server.onTransport = { transport in
            hostBox.withLock { $0 = transport }
            configureHost(transport)
            transport.onState = { if $0 == .ready { hostReady.signal() } }
            transport.start()
        }
        server.start()
        guard listening.wait(timeout: .now() + 5) == .success, let port = server.port else { throw NotReady() }
        let relay = try makeRelay(port)
        self.relay = relay
        client = QUICTransport.connect(host: "127.0.0.1", port: relay.frontPort, fingerprint: fingerprint,
                                       queue: clientQueue)
        configureClient(client)
        let clientReady = DispatchSemaphore(value: 0)
        client.onState = { if $0 == .ready { clientReady.signal() } }
        client.start()
        guard clientReady.wait(timeout: .now() + 10) == .success,
              hostReady.wait(timeout: .now() + 10) == .success,
              let host = hostBox.withLock({ $0 }) else {
            client.cancel()
            server.cancel()
            relay.close()
            throw NotReady()
        }
        self.host = host
    }

    func close() {
        client.cancel()
        host.cancel()
        server.cancel()
        relay.close()
    }
}

/// A POSIX UDP socket for tests: bound to a loopback literal, reading on its own queue.
final class TestUDPSocket: @unchecked Sendable {
    let fd: Int32
    let port: UInt16
    let family: Int32
    private let queue = DispatchQueue(label: "test.udp")
    private var source: (any DispatchSourceRead)?
    /// Each datagram and its source port (`queue`).
    var onReceive: (([UInt8], UInt16) -> Void)?

    struct Failed: Error { let what: String }

    init(family: Int32, host: String) throws {
        self.family = family
        let fd = socket(family, SOCK_DGRAM, IPPROTO_UDP)
        self.fd = fd
        guard fd >= 0 else { throw Failed(what: "socket") }
        guard let address = UDPAddress.parseLiteral(host: host, port: 0) else { throw Failed(what: "address") }
        var storage = address.storage
        let rc = withUnsafePointer(to: &storage) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { Darwin.bind(fd, $0, address.length) }
        }
        guard rc == 0 else { Darwin.close(fd); throw Failed(what: "bind") }
        var bound = sockaddr_storage()
        var length = socklen_t(MemoryLayout<sockaddr_storage>.size)
        _ = withUnsafeMutablePointer(to: &bound) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { getsockname(fd, $0, &length) }
        }
        port = UDPAddress(storage: bound, length: length).port
        let flags = fcntl(fd, F_GETFL, 0)
        _ = fcntl(fd, F_SETFL, flags | O_NONBLOCK)
    }

    /// Reads arrive on `onReceive` from here on.
    func startReading() {
        let source = DispatchSource.makeReadSource(fileDescriptor: fd, queue: queue)
        source.setEventHandler { [weak self] in self?.drain() }
        self.source = source
        source.resume()
    }

    private func drain() {
        var buf = [UInt8](repeating: 0, count: 2048)
        while true {
            var from = sockaddr_storage()
            var length = socklen_t(MemoryLayout<sockaddr_storage>.size)
            let n = buf.withUnsafeMutableBytes { b in
                withUnsafeMutablePointer(to: &from) {
                    $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                        recvfrom(fd, b.baseAddress, b.count, 0, $0, &length)
                    }
                }
            }
            guard n > 0 else { return }
            onReceive?(Array(buf.prefix(n)), UDPAddress(storage: from, length: length).port)
        }
    }

    func send(_ bytes: [UInt8], toHost host: String, port: UInt16) {
        guard var address = UDPAddress.parseLiteral(host: host, port: port) else { return }
        _ = bytes.withUnsafeBytes { b in
            withUnsafePointer(to: &address.storage) {
                $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                    sendto(fd, b.baseAddress, b.count, 0, $0, address.length)
                }
            }
        }
    }

    /// Datagrams that arrive within `seconds` (blocking; not with `startReading`).
    func receiveCount(within seconds: Double) -> Int {
        var count = 0
        let end = Date().addingTimeInterval(seconds)
        var buf = [UInt8](repeating: 0, count: 2048)
        while Date() < end {
            var pfd = pollfd(fd: fd, events: Int16(POLLIN), revents: 0)
            let ms = Int32(max(1, end.timeIntervalSinceNow * 1000))
            guard poll(&pfd, 1, ms) > 0 else { continue }
            while recv(fd, &buf, buf.count, 0) > 0 { count += 1 }
        }
        return count
    }

    func close() {
        queue.sync {
            if let source { source.cancel() }
            source = nil
            onReceive = nil
        }
        Darwin.close(fd)
    }
}

/// A user-space UDP relay on `127.0.0.1`: the viewer dials `frontPort`, the
/// relay forwards to the host at `targetPort` from an outbound socket.
class UDPRelay: @unchecked Sendable {
    let front: TestUDPSocket
    let targetPort: UInt16
    /// The viewer's address, once it sent (front socket's queue).
    var clientPort: UInt16 = 0
    var frontPort: UInt16 { front.port }

    init(targetPort: UInt16) throws {
        self.targetPort = targetPort
        front = try TestUDPSocket(family: AF_INET, host: "127.0.0.1")
    }

    func makeOutbound() throws -> TestUDPSocket {
        let out = try TestUDPSocket(family: AF_INET, host: "127.0.0.1")
        out.onReceive = { [weak self] bytes, _ in
            guard let self, self.clientPort != 0 else { return }
            self.front.send(bytes, toHost: "127.0.0.1", port: self.clientPort)
        }
        out.startReading()
        return out
    }

    func close() {
        front.close()
    }
}

/// Forwards everything; re-sends each viewer→host packet 5 ms later from a
/// second socket (the copier), and counts what the host sends the copier.
final class TapRelay: UDPRelay, @unchecked Sendable {
    private let primary: TestUDPSocket
    private let copier: TestUDPSocket
    let copiesSent = Atomic<Int>(0)
    let copierReceived = Atomic<Int>(0)
    var primaryPort: UInt16 { primary.port }

    init(relay targetPort: UInt16) throws {
        let primary = try TestUDPSocket(family: AF_INET, host: "127.0.0.1")
        let copier = try TestUDPSocket(family: AF_INET, host: "127.0.0.1")
        self.primary = primary
        self.copier = copier
        try super.init(targetPort: targetPort)
        primary.onReceive = { [weak self] bytes, _ in
            guard let self, self.clientPort != 0 else { return }
            self.front.send(bytes, toHost: "127.0.0.1", port: self.clientPort)
        }
        copier.onReceive = { [weak self] _, _ in self?.copierReceived.add(1, ordering: .relaxed) }
        front.onReceive = { [weak self] bytes, port in
            guard let self else { return }
            self.clientPort = port
            primary.send(bytes, toHost: "127.0.0.1", port: targetPort)
            DispatchQueue.global().asyncAfter(deadline: .now() + .milliseconds(5)) {
                copier.send(bytes, toHost: "127.0.0.1", port: targetPort)
                self.copiesSent.add(1, ordering: .relaxed)
            }
        }
        primary.startReading()
        copier.startReading()
        front.startReading()
    }

    override func close() {
        super.close()
        primary.close()
        copier.close()
    }
}

/// Forwards everything; after `rebindAfter` viewer→host packets it sends
/// from a fresh socket (a new source port), as a NAT re-binding does.
final class RebindingRelay: UDPRelay, @unchecked Sendable {
    private let lock = NSLock()
    private var outbound: [TestUDPSocket] = []
    private var forwarded = 0
    let rebound = Atomic<Bool>(false)

    var currentPort: UInt16 { lock.withLock { outbound.last?.port ?? 0 } }

    init(relay targetPort: UInt16, rebindAfter: Int) throws {
        try super.init(targetPort: targetPort)
        outbound = [try makeOutbound()]
        front.onReceive = { [weak self] bytes, port in
            guard let self else { return }
            self.clientPort = port
            let out: TestUDPSocket? = self.lock.withLock {
                self.forwarded += 1
                if self.forwarded == rebindAfter, let fresh = try? self.makeOutbound() {
                    self.outbound.append(fresh)
                    self.rebound.store(true, ordering: .relaxed)
                }
                return self.outbound.last
            }
            out?.send(bytes, toHost: "127.0.0.1", port: targetPort)
        }
        front.startReading()
    }

    override func close() {
        super.close()
        for out in lock.withLock({ outbound }) { out.close() }
    }
}
