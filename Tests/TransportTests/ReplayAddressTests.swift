import Darwin
import Foundation
import GlassActSync
import GlassActTestSupport
import Testing
@testable import GlassActTransport

/// DESIGN §13 "Source addresses": the listener follows a viewer to a new
/// source address only on the highest-numbered packet rust/quic has
/// authenticated so far. rust/quic remembers only the 32 highest ranges of
/// received packet numbers; before `rx_floor`, after 33 loss gaps on the
/// viewer's uplink an OLD genuine packet counted as unseen again, and one
/// copied packet re-sent from any address moved the Host's peer address there.
@Suite(.serialized, .tags(.quic), .notInFastLane) struct ReplayAddressTests {
    /// A relayed session, one viewer→host 1-RTT packet captured (and
    /// delivered), then a second of uplink loss: 100 gaps in what the Host
    /// received, far past the ranges it remembers.
    private static func sessionAfterUplinkLoss(
        configureClient: (QUICTransport) -> Void = { _ in }
    ) throws -> (RelayedSession, ReplayRelay)? {
        let (identity, fingerprint) = try QUICLoopbackTests.makeTestIdentity()
        let relayed = try RelayedSession(identity: identity, fingerprint: fingerprint,
                                         configureClient: configureClient) { try ReplayRelay(relay: $0) }
        guard let relay = relayed.relay as? ReplayRelay else {
            relayed.close()
            return nil
        }
        Thread.sleep(forTimeInterval: 0.3)
        relay.captureNext(deliver: true)
        let captureBy = Date().addingTimeInterval(3)
        while !relay.hasCapture && Date() < captureBy {
            relayed.client.sendDatagram(Data(repeating: 0x11, count: 40))
            Thread.sleep(forTimeInterval: 0.01)
        }
        #expect(relay.hasCapture, "captured one 1-RTT packet")
        Thread.sleep(forTimeInterval: 0.2)

        // Re-sent at once from another address: a duplicate.
        relay.replay()
        Thread.sleep(forTimeInterval: 0.2)
        #expect(relayed.server.testCurrentPeer()?.port == relay.primaryPort, "an immediate replay is ignored")

        relay.setLossy(true)
        for _ in 0..<200 {
            relayed.client.sendDatagram(Data(repeating: 0x22, count: 40))
            Thread.sleep(forTimeInterval: 0.005)
        }
        relay.setLossy(false)
        Thread.sleep(forTimeInterval: 0.3)
        #expect(relay.dropped.load(ordering: .relaxed) >= 40, "the uplink lost more than 32 ranges' worth")
        #expect(relayed.server.testCurrentPeer()?.port == relay.primaryPort, "loss alone moves nothing")
        #expect(!relayed.serverQueue.sync { relayed.host.isFinished })
        return (relayed, relay)
    }

    /// The old packet, re-sent from another socket after the loss, five
    /// times: it never moves the Host's peer address, and the replayer never
    /// hears from the Host.
    @Test func oldPacketReplayedAfterUplinkLossNeverMovesThePeerAddress() throws {
        let viewerControl = Atomic<Int>(0)
        guard let (relayed, relay) = try Self.sessionAfterUplinkLoss(configureClient: { client in
            client.onControl = { viewerControl.add($0.count, ordering: .relaxed) }
        }) else { return }
        defer { relayed.close() }

        var moved = 0
        for _ in 0..<5 {
            relay.replay()
            let by = Date().addingTimeInterval(0.25)
            while Date() < by {
                if relayed.server.testCurrentPeer()?.port == relay.replayerPort { moved += 1; break }
                Thread.sleep(forTimeInterval: 0.002)
            }
            for _ in 0..<5 {
                relayed.host.sendControl(Data(repeating: 0x42, count: 10))
                Thread.sleep(forTimeInterval: 0.004)
            }
            Thread.sleep(forTimeInterval: 0.05)
            relayed.client.sendDatagram(Data(repeating: 0x33, count: 40))
            Thread.sleep(forTimeInterval: 0.1)
        }
        let leaked = relay.replayerReceived.load(ordering: .relaxed)
        #expect(moved == 0, "a replayed old packet moved the Host's peer address \(moved)/5 times")
        #expect(leaked == 0, "the Host sent \(leaked) of the session's packets to the replayer")
        let deadline = Date().addingTimeInterval(3)
        while viewerControl.load(ordering: .relaxed) < 250 && Date() < deadline { Thread.sleep(forTimeInterval: 0.02) }
        #expect(viewerControl.load(ordering: .relaxed) == 250, "the viewer gets every control message")
        #expect(relayed.server.testCurrentPeer()?.port == relay.primaryPort)
    }

    /// Both sides busy — the viewer sends 100 packets/s, the Host streams
    /// datagrams — while ONE copied packet is re-sent 1000 times a second:
    /// the replayer gets nothing and the viewer keeps (nearly) all of it.
    @Test func continuousReplayNeverDivertsTheHostsStream() throws {
        let viewerDatagrams = Atomic<Int>(0)
        guard let (relayed, relay) = try Self.sessionAfterUplinkLoss(configureClient: { client in
            client.onDatagram = { _ in viewerDatagrams.add(1, ordering: .relaxed) }
        }) else { return }
        defer { relayed.close() }

        let viewerBefore = viewerDatagrams.load(ordering: .relaxed)
        let stop = Atomic<Bool>(false)
        let done = DispatchSemaphore(value: 0)
        DispatchQueue.global().async {
            while !stop.load(ordering: .relaxed) {
                relay.replay()
                Thread.sleep(forTimeInterval: 0.001)
            }
            done.signal()
        }
        var sent = 0
        let payload = Data(repeating: 0x55, count: 600)
        let end = Date().addingTimeInterval(2)
        var tick = 0
        while Date() < end {
            relayed.host.sendDatagram(payload)
            sent += 1
            if tick % 5 == 0 { relayed.client.sendDatagram(Data(repeating: 0x33, count: 40)) }
            tick += 1
            Thread.sleep(forTimeInterval: 0.002)
        }
        stop.store(true, ordering: .relaxed)
        done.wait()
        Thread.sleep(forTimeInterval: 0.3)
        let viewer = viewerDatagrams.load(ordering: .relaxed) - viewerBefore
        let leaked = relay.replayerReceived.load(ordering: .relaxed)
        #expect(leaked == 0, "the Host sent \(leaked) packets of a live session to the replayer")
        #expect(viewer * 10 >= sent * 9, "the viewer got \(viewer) of \(sent) datagrams during the replay")
        #expect(!relayed.serverQueue.sync { relayed.host.isFinished })
    }

    /// RFC 9000 §9.3: a genuine packet that never arrived, delivered late
    /// from another address after newer ones (a reordered packet off an old
    /// NAT mapping, or one an observer held back), is processed but is not
    /// the highest-numbered: the address stays with the newer packets.
    @Test func lateReorderedPacketFromAnotherAddressNeverMovesThePeerAddress() throws {
        let (identity, fingerprint) = try QUICLoopbackTests.makeTestIdentity()
        let relayed = try RelayedSession(identity: identity, fingerprint: fingerprint) { try ReplayRelay(relay: $0) }
        defer { relayed.close() }
        guard let relay = relayed.relay as? ReplayRelay else { return }
        Thread.sleep(forTimeInterval: 0.3)

        relay.captureNext(deliver: false)
        let captureBy = Date().addingTimeInterval(3)
        while !relay.hasCapture && Date() < captureBy {
            relayed.client.sendDatagram(Data(repeating: 0x11, count: 40))
            Thread.sleep(forTimeInterval: 0.01)
        }
        #expect(relay.hasCapture, "held back one 1-RTT packet")
        for _ in 0..<5 {
            relayed.client.sendDatagram(Data(repeating: 0x22, count: 40))
            Thread.sleep(forTimeInterval: 0.01)
        }
        Thread.sleep(forTimeInterval: 0.2)
        relay.replay()
        Thread.sleep(forTimeInterval: 0.3)
        #expect(relayed.server.testCurrentPeer()?.port == relay.primaryPort, "a reordered packet moved the address")
        for _ in 0..<5 {
            relayed.host.sendControl(Data(repeating: 0x42, count: 10))
            Thread.sleep(forTimeInterval: 0.01)
        }
        Thread.sleep(forTimeInterval: 0.2)
        #expect(relay.replayerReceived.load(ordering: .relaxed) == 0)
        #expect(!relayed.serverQueue.sync { relayed.host.isFinished })
    }
}

/// Forwards viewer↔host; captures one viewer→host 1-RTT packet (delivering
/// it or holding it back), can drop every other viewer→host packet, and
/// re-sends the capture from a second socket (the replayer).
final class ReplayRelay: UDPRelay, @unchecked Sendable {
    private let primary: TestUDPSocket
    private let replayer: TestUDPSocket
    private let lock = NSLock()
    private var captured: [UInt8]?
    private var wantCapture = false
    private var deliverCapture = true
    private var lossy = false
    private var seen = 0
    let dropped = Atomic<Int>(0)
    let replayerReceived = Atomic<Int>(0)
    var primaryPort: UInt16 { primary.port }
    var replayerPort: UInt16 { replayer.port }
    var hasCapture: Bool { lock.withLock { captured != nil } }

    init(relay targetPort: UInt16) throws {
        let primary = try TestUDPSocket(family: AF_INET, host: "127.0.0.1")
        let replayer = try TestUDPSocket(family: AF_INET, host: "127.0.0.1")
        self.primary = primary
        self.replayer = replayer
        try super.init(targetPort: targetPort)
        primary.onReceive = { [weak self] bytes, _ in
            guard let self, self.clientPort != 0 else { return }
            self.front.send(bytes, toHost: "127.0.0.1", port: self.clientPort)
        }
        replayer.onReceive = { [weak self] _, _ in self?.replayerReceived.add(1, ordering: .relaxed) }
        front.onReceive = { [weak self] bytes, port in
            guard let self else { return }
            self.clientPort = port
            let drop: Bool = self.lock.withLock {
                if self.wantCapture, self.captured == nil, (bytes[0] & 0xC0) == 0x40 {
                    self.captured = bytes
                    self.wantCapture = false
                    return !self.deliverCapture
                }
                if self.lossy {
                    self.seen += 1
                    return self.seen % 2 == 0
                }
                return false
            }
            if drop {
                self.dropped.add(1, ordering: .relaxed)
                return
            }
            primary.send(bytes, toHost: "127.0.0.1", port: targetPort)
        }
        primary.startReading()
        replayer.startReading()
        front.startReading()
    }

    /// The next viewer→host 1-RTT packet is copied; `deliver: false` holds it back.
    func captureNext(deliver: Bool) {
        lock.withLock {
            wantCapture = true
            deliverCapture = deliver
        }
    }

    func setLossy(_ on: Bool) { lock.withLock { lossy = on } }

    /// Re-sends the captured packet from the replayer socket.
    func replay() {
        guard let packet = lock.withLock({ captured }) else { return }
        replayer.send(packet, toHost: "127.0.0.1", port: targetPort)
    }

    override func close() {
        super.close()
        primary.close()
        replayer.close()
    }
}
