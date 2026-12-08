import Foundation
import GlassActSync
import GlassActTestSupport
import Testing
@testable import GlassActTransport

/// DESIGN §6.10 — same-key takeover (darko-display fork). A one-connection
/// dial from the viewer key of the established one-connection session
/// replaces it at once, on any ingress and under either admission: a viewer
/// that lost its path (a cable pulled, a peer-to-peer link gone) redials
/// without waiting out the dead path's idle timeout. A different key is
/// still refused while a session is established; legacy two-tunnel
/// sessions, sign-in and sessions without a viewer key never take over.
/// Paths are in-memory (`LoopbackPacketTransport`); the QUIC is real.
@Suite(.serialized, .tags(.quic), .notInFastLane) struct QUICSessionTakeoverTests {
    static let nearby = PacketPathInfo(kind: .peerToPeer, isRemotePath: false)
    static let ice = PacketPathInfo(kind: .ice, isRemotePath: true)

    static func pathInfo(_ admission: PacketAdmission) -> PacketPathInfo {
        admission == .local ? nearby : ice
    }

    @Test(arguments: [PacketAdmission.local, .remotePinnedOnly])
    func theSameKeyOnASecondPathTakesOver(admission: PacketAdmission) throws {
        let viewer = try QUICLoopbackTests.makeTestIdentity()
        let h = try TakeoverHarness(local: { _ in true }, remote: [viewer.1])
        defer { h.server.cancel() }
        let (viewerA, hostA) = LoopbackPacketTransport.pair(info: Self.pathInfo(admission))
        h.server.attach(path: hostA, admission: admission)
        let first = h.dial(over: viewerA, identity: viewer.0)
        defer { first.transport.cancel() }
        guard Wait.until(8, { first.isReady && h.handed.first?.isReady == true }) else {
            Issue.record("the first session didn't come up: \(first.transport.lastFailReason)")
            return
        }

        let control = Atomic<Int>(0)
        let (viewerB, hostB) = LoopbackPacketTransport.pair(info: Self.pathInfo(admission))
        h.server.attach(path: hostB, admission: admission)
        let second = h.dial(over: viewerB, identity: viewer.0) { client in
            client.onControl = { control.add($0.count, ordering: .relaxed) }
        }
        defer { second.transport.cancel() }
        guard Wait.until(8, { second.isReady && h.handed.count == 2 && h.handed[1].isReady }) else {
            Issue.record("the redial didn't take over: \(second.transport.lastFailReason), \(h.handed.count) handed over")
            return
        }
        let hosts = h.handed
        #expect(Wait.until(5) { hosts[0].ended }, "the replaced session ends")
        #expect(Wait.until(5) { hostA.isCancelled && h.server.testAttachedPaths() == 1 }, "and its path with it")
        #expect(!hosts[1].ended && !hostB.isCancelled)
        hosts[1].transport.sendControl(Data(repeating: 5, count: 48))
        #expect(Wait.until(5) { control.load(ordering: .relaxed) == 48 }, "the new session carries the traffic")
        let info = hosts[1].transport.pathInfo
        if admission == .remotePinnedOnly {
            #expect(info.isRemotePath && info.kind == .ice)
            #expect(h.localAsked.load(ordering: .relaxed) == 0, "a remote redial never asks the local policy")
        } else {
            #expect(!info.isRemotePath && info.kind == .peerToPeer)
        }
        #expect(h.handed.count == 2)
    }

    /// The real-world case: a LAN session (the listener) is replaced by the
    /// same viewer's dial over a cable or peer-to-peer link (a path).
    /// The replaced session goes quiet before its successor is handed over
    /// (`supersede()`): nothing it delivers afterwards reaches its callbacks,
    /// even work already queued on the server's queue ahead of its teardown.
    /// `handed` grows on that queue as the callbacks fire, so a delivery
    /// after the successor's `onTransport` is caught exactly.
    @Test func aReplacedSessionDeliversNothingOnceItsSuccessorIsHandedOver() throws {
        let viewer = try QUICLoopbackTests.makeTestIdentity()
        let h = try TakeoverHarness(local: { _ in true })
        defer { h.server.cancel() }
        let before = Atomic<Int>(0)
        let after = Atomic<Int>(0)
        let probed = Atomic<Bool>(false)
        h.onHanded.withLock {
            $0.call = { [weak h] index, transport in
                guard let h else { return }
                if index == 0 {
                    let count: @Sendable () -> Void = {
                        (h.handed.count > 1 ? after : before).add(1, ordering: .relaxed)
                    }
                    transport.onControl = { _ in count() }
                    transport.onDatagram = { _ in count() }
                    transport.onVideo = { _ in count() }
                    transport.onVideoReset = { count() }
                    transport.onDarkoStream = { _ in count() }
                    transport.onDarkoStreamReset = { count() }
                    transport.onDarkoBulkStream = { _ in count() }
                    transport.onDarkoBulkStreamReset = { count() }
                    transport.onPathChange = { _ in count() }
                } else if index == 1 {
                    // What a packet queued ahead of the replaced session's teardown would
                    // do: its delivery, on the server's queue, after this handover.
                    let replaced = h.handed[0].transport
                    replaced.onControl(Data([1]))
                    replaced.onDatagram(Data([1]))
                    replaced.onVideo(Data([1]))
                    replaced.onVideoReset()
                    replaced.onDarkoStream(Data([1]))
                    replaced.onDarkoStreamReset()
                    replaced.onDarkoBulkStream(Data([1]))
                    replaced.onDarkoBulkStreamReset()
                    replaced.onPathChange(.directUDP)
                    probed.store(true, ordering: .relaxed)
                }
            }
        }
        let (viewerA, hostA) = LoopbackPacketTransport.pair(info: Self.nearby)
        h.server.attach(path: hostA, admission: .local)
        let opened = Atomic<Int>(0)
        let first = h.dial(over: viewerA, identity: viewer.0) { client in
            client.onControl = { opened.add($0.count, ordering: .relaxed) }
        }
        defer { first.transport.cancel() }
        guard Wait.until(8, { first.isReady && h.handed.first?.isReady == true }) else {
            Issue.record("the first session didn't come up: \(first.transport.lastFailReason)")
            return
        }
        // The host opens control; then the viewer streams on it through the takeover.
        h.handed[0].transport.sendControl(Data([0]))
        #expect(Wait.until(5) { opened.load(ordering: .relaxed) == 1 })
        let streaming = Atomic<Bool>(true)
        let sender = first.transport
        DispatchQueue.global().async {
            while streaming.load(ordering: .relaxed) {
                sender.sendControl(Data(repeating: 3, count: 32))
                Thread.sleep(forTimeInterval: 0.001)
            }
        }
        defer { streaming.store(false, ordering: .relaxed) }
        #expect(Wait.until(5) { before.load(ordering: .relaxed) > 0 }, "the first session carries control")

        let (viewerB, hostB) = LoopbackPacketTransport.pair(info: Self.nearby)
        h.server.attach(path: hostB, admission: .local)
        let second = h.dial(over: viewerB, identity: viewer.0)
        defer { second.transport.cancel() }
        guard Wait.until(8, { second.isReady && h.handed.count == 2 && h.handed[1].isReady }) else {
            Issue.record("the redial didn't take over: \(second.transport.lastFailReason), \(h.handed.count) handed over")
            return
        }
        #expect(Wait.until(5) { h.handed[0].ended }, "the replaced session ends")
        Thread.sleep(forTimeInterval: 0.2) // anything still queued for it lands
        streaming.store(false, ordering: .relaxed)
        #expect(probed.load(ordering: .relaxed))
        #expect(after.load(ordering: .relaxed) == 0, "nothing from the replaced session after the handover")
        #expect(h.serverQueue.sync { h.handed[0].transport.lastFailReason } == "replaced by a newer dial")
    }

    @Test func theSameKeyTakesOverAcrossIngresses() throws {
        let viewer = try QUICLoopbackTests.makeTestIdentity()
        let h = try TakeoverHarness(local: { _ in true }, listen: true)
        defer { h.server.cancel() }
        guard let port = h.server.port, let datagramPort = h.server.datagramPort else {
            Issue.record("the listener isn't up")
            return
        }
        let lan = h.dial(port: port, datagramPort: datagramPort, identity: viewer.0)
        defer { lan.transport.cancel() }
        guard Wait.until(8, { lan.isReady && h.handed.first?.isReady == true }) else {
            Issue.record("the LAN session didn't come up: \(lan.transport.lastFailReason)")
            return
        }
        let (viewerEnd, hostEnd) = LoopbackPacketTransport.pair(info: Self.nearby)
        h.server.attach(path: hostEnd, admission: .local)
        let nearby = h.dial(over: viewerEnd, identity: viewer.0)
        defer { nearby.transport.cancel() }
        #expect(Wait.until(8) { nearby.isReady && h.handed.count == 2 && h.handed[1].isReady })
        #expect(Wait.until(5) { h.handed.first?.ended == true }, "the LAN session is replaced")
        #expect(h.handed.last?.transport.pathInfo.kind == .peerToPeer)
    }

    @Test(arguments: [PacketAdmission.local, .remotePinnedOnly])
    func aDifferentApprovedKeyIsRefusedWhileEstablished(admission: PacketAdmission) throws {
        let viewer = try QUICLoopbackTests.makeTestIdentity()
        let other = try QUICLoopbackTests.makeTestIdentity()
        let h = try TakeoverHarness(local: { _ in true }, remote: [viewer.1, other.1])
        defer { h.server.cancel() }
        let control = Atomic<Int>(0)
        let (viewerA, hostA) = LoopbackPacketTransport.pair(info: Self.pathInfo(admission))
        h.server.attach(path: hostA, admission: admission)
        let first = h.dial(over: viewerA, identity: viewer.0) { client in
            client.onControl = { control.add($0.count, ordering: .relaxed) }
        }
        defer { first.transport.cancel() }
        guard Wait.until(8, { first.isReady && h.handed.first?.isReady == true }) else {
            Issue.record("the first session didn't come up: \(first.transport.lastFailReason)")
            return
        }

        let (viewerB, hostB) = LoopbackPacketTransport.pair(info: Self.pathInfo(admission))
        h.server.attach(path: hostB, admission: admission)
        let second = h.dial(over: viewerB, identity: other.0)
        defer { second.transport.cancel() }
        #expect(Wait.until(8) { second.ended }, "the other key's dial is closed")
        #expect(h.handed.count == 1, "no second session")
        #expect(!h.handed[0].ended && !hostA.isCancelled, "the established session carries on")
        h.handed[0].transport.sendControl(Data(repeating: 7, count: 64))
        #expect(Wait.until(5) { control.load(ordering: .relaxed) == 64 })
    }

    /// Either side legacy (two tunnels on the listener): never replaced, never replacing.
    @Test func legacyTwoTunnelSessionsNeverTakeOver() throws {
        let viewer = try QUICLoopbackTests.makeTestIdentity()
        let h = try TakeoverHarness(local: { _ in true }, listen: true)
        defer { h.server.cancel() }
        guard let port = h.server.port, let datagramPort = h.server.datagramPort else {
            Issue.record("the listener isn't up")
            return
        }

        // An established legacy session isn't replaced by its key's one-connection redial…
        let legacy = h.dial(port: port, datagramPort: datagramPort, identity: viewer.0, legacy: true)
        defer { legacy.transport.cancel() }
        guard Wait.until(8, { legacy.isReady && h.handed.first?.isReady == true }) else {
            Issue.record("the legacy session didn't come up: \(legacy.transport.lastFailReason)")
            return
        }
        #expect(h.serverQueue.sync { h.handed[0].transport.oneConnection } == false)
        let redial = h.dial(port: port, datagramPort: datagramPort, identity: viewer.0)
        defer { redial.transport.cancel() }
        #expect(Wait.until(8) { redial.ended }, "the redial is refused")
        #expect(h.handed.count == 1 && !h.handed[0].ended)

        // …nor is a one-connection session replaced by a legacy dial with its key.
        legacy.transport.cancel()
        #expect(Wait.until(5) { h.handed[0].ended })
        let one = h.dial(port: port, datagramPort: datagramPort, identity: viewer.0)
        defer { one.transport.cancel() }
        guard Wait.until(8, { one.isReady && h.handed.count == 2 && h.handed[1].isReady }) else {
            Issue.record("the one-connection session didn't come up: \(one.transport.lastFailReason)")
            return
        }
        let legacyRedial = h.dial(port: port, datagramPort: datagramPort, identity: viewer.0, legacy: true)
        defer { legacyRedial.transport.cancel() }
        #expect(Wait.until(8) { legacyRedial.ended }, "the legacy redial is refused")
        #expect(h.handed.count == 2 && !h.handed[1].ended)
    }

    @Test func signInConnectionsNeverTakeOver() throws {
        let viewer = try QUICLoopbackTests.makeTestIdentity()
        let h = try TakeoverHarness(local: { _ in true })
        defer { h.server.cancel() }
        let (viewerEnd, hostEnd) = LoopbackPacketTransport.pair(info: Self.nearby)
        h.server.attach(path: hostEnd, admission: .local)
        let first = h.dial(over: viewerEnd, identity: viewer.0)
        defer { first.transport.cancel() }
        guard Wait.until(8, { first.isReady && h.handed.first?.isReady == true }) else {
            Issue.record("the session didn't come up: \(first.transport.lastFailReason)")
            return
        }
        let signIn = h.rawHandshake(alpns: [QUICTransport.signInALPN], identity: viewer.0)
        defer { signIn.close() }
        #expect(signIn.established, "the sign-in connection is up (it waits for a request)")
        #expect(Wait.until(5) { h.server.testAttachedPaths() == 2 })
        Thread.sleep(forTimeInterval: 0.5) // the server classifies it
        #expect(h.handed.count == 1 && !h.handed[0].ended, "the session is untouched")
        #expect(h.signInAsked.load(ordering: .relaxed) == 0)
    }

    /// No client auth (no local policy): no viewer key, so no takeover.
    @Test func sessionsWithoutAViewerKeyNeverTakeOver() throws {
        let viewer = try QUICLoopbackTests.makeTestIdentity()
        let h = try TakeoverHarness(local: nil)
        defer { h.server.cancel() }
        let (viewerA, hostA) = LoopbackPacketTransport.pair(info: Self.nearby)
        h.server.attach(path: hostA, admission: .local)
        let first = h.dial(over: viewerA, identity: viewer.0)
        defer { first.transport.cancel() }
        guard Wait.until(8, { first.isReady && h.handed.first?.isReady == true }) else {
            Issue.record("the session didn't come up: \(first.transport.lastFailReason)")
            return
        }
        #expect(h.serverQueue.sync { h.handed[0].transport.pairingKey } == nil)

        let (viewerB, hostB) = LoopbackPacketTransport.pair(info: Self.nearby)
        h.server.attach(path: hostB, admission: .local)
        let second = h.dial(over: viewerB, identity: viewer.0)
        defer { second.transport.cancel() }
        #expect(Wait.until(8) { second.ended }, "the redial is refused")
        #expect(h.handed.count == 1 && !h.handed[0].ended && !hostA.isCancelled)
    }

    /// darko-display: the owner tears a replaced session down on its own
    /// queue (main), which can run after the server adopted the successor,
    /// handshake done. `resetSession(matching:)` with the replaced transport
    /// then leaves the successor alone (an unfenced `resetSession()` would
    /// cancel it: `current` is the successor by then); with the successor, it
    /// is that session's reset.
    @Test func aFencedResetOfTheReplacedSessionSparesItsSuccessor() throws {
        let viewer = try QUICLoopbackTests.makeTestIdentity()
        let h = try TakeoverHarness(local: { _ in true })
        defer { h.server.cancel() }
        let (viewerA, hostA) = LoopbackPacketTransport.pair(info: Self.nearby)
        h.server.attach(path: hostA, admission: .local)
        let first = h.dial(over: viewerA, identity: viewer.0)
        defer { first.transport.cancel() }
        guard Wait.until(8, { first.isReady && h.handed.first?.isReady == true }) else {
            Issue.record("the first session didn't come up: \(first.transport.lastFailReason)")
            return
        }
        let control = Atomic<Int>(0)
        let (viewerB, hostB) = LoopbackPacketTransport.pair(info: Self.nearby)
        h.server.attach(path: hostB, admission: .local)
        let second = h.dial(over: viewerB, identity: viewer.0) { client in
            client.onControl = { control.add($0.count, ordering: .relaxed) }
        }
        defer { second.transport.cancel() }
        guard Wait.until(8, { second.isReady && h.handed.count == 2 && h.handed[1].isReady }) else {
            Issue.record("the redial didn't take over: \(second.transport.lastFailReason), \(h.handed.count) handed over")
            return
        }
        let (replaced, successor) = (h.handed[0], h.handed[1])
        #expect(Wait.until(5) { replaced.ended }, "the replaced session ends")

        // The replaced session's teardown, arriving late.
        h.server.resetSession(matching: replaced.transport)
        h.serverQueue.sync {} // the reset ran
        Thread.sleep(forTimeInterval: 0.3) // and anything it would have set off
        #expect(!successor.ended && !hostB.isCancelled && !second.ended, "the successor carries on")
        successor.transport.sendControl(Data(repeating: 4, count: 40))
        #expect(Wait.until(5) { control.load(ordering: .relaxed) == 40 }, "and carries the traffic")
        #expect(h.handed.count == 2)

        // The successor's own reset ends it.
        h.server.resetSession(matching: successor.transport)
        #expect(Wait.until(5) { successor.ended && hostB.isCancelled }, "matching the session, it resets it")
        #expect(Wait.until(5) { h.server.testAttachedPaths() == 0 })
    }

    /// darko-display (§13): with `authorizeLocalPathPeer`, a `.local` path
    /// asks it, with the path's info (a nearby link, where the viewer can't
    /// reach the listener's sign-in), instead of the local policy; the
    /// listener still asks the local policy.
    @Test func aLocalPathAsksItsOwnPolicyWithItsPathInfo() throws {
        let viewer = try QUICLoopbackTests.makeTestIdentity()
        let other = try QUICLoopbackTests.makeTestIdentity()
        let seen = Mutex<[PacketPathInfo]>([])
        let h = try TakeoverHarness(local: { _ in false }, localPath: { _, info in
            seen.withLock { $0.append(info) }
            return true
        }, listen: true)
        defer { h.server.cancel() }
        guard let port = h.server.port, let datagramPort = h.server.datagramPort else {
            Issue.record("the listener isn't up")
            return
        }
        let (viewerEnd, hostEnd) = LoopbackPacketTransport.pair(info: Self.nearby)
        h.server.attach(path: hostEnd, admission: .local)
        let nearby = h.dial(over: viewerEnd, identity: viewer.0)
        defer { nearby.transport.cancel() }
        #expect(Wait.until(8) { nearby.isReady && h.handed.first?.isReady == true }, "the path's policy admits it")
        #expect(seen.withLock { $0 } == [Self.nearby], "asked once, told the path")
        #expect(h.localAsked.load(ordering: .relaxed) == 0)

        let lan = h.dial(port: port, datagramPort: datagramPort, identity: other.0)
        defer { lan.transport.cancel() }
        #expect(Wait.until(8) { lan.ended }, "the local policy refuses it on the listener")
        #expect(h.localAsked.load(ordering: .relaxed) >= 1)
        #expect(seen.withLock { $0.count } == 1)
        #expect(h.handed.count == 1)
    }

    /// `.local` on a path (a nearby link) is the Host's own policy: an
    /// unknown key gets the approval prompt (`authorize`), asked exactly
    /// once, never the remote one.
    @Test(arguments: [true, false])
    func aLocalPathAsksTheLocalPolicyOnceForAnUnknownKey(approves: Bool) throws {
        let viewer = try QUICLoopbackTests.makeTestIdentity()
        let h = try TakeoverHarness(local: { _ in approves }, remote: [])
        defer { h.server.cancel() }
        let (viewerEnd, hostEnd) = LoopbackPacketTransport.pair(info: Self.nearby)
        h.server.attach(path: hostEnd, admission: .local)
        let dial = h.dial(over: viewerEnd, identity: viewer.0)
        defer { dial.transport.cancel() }
        if approves {
            #expect(Wait.until(8) { dial.isReady && h.handed.first?.isReady == true })
            #expect(h.handed.first?.transport.pathInfo == Self.nearby)
        } else {
            #expect(Wait.until(8) { dial.ended }, "the refusal ends the dial")
            #expect(h.handed.isEmpty)
        }
        #expect(h.localAsked.load(ordering: .relaxed) == 1, "the prompt is asked once")
        #expect(h.remoteAsked.load(ordering: .relaxed) == 0)
    }
}

// MARK: - Harness

/// A server whose policies are fixed, recording every host transport it
/// hands over and what each policy hook was asked.
final class TakeoverHarness: @unchecked Sendable {
    /// One transport's states, in order.
    final class Peer: @unchecked Sendable {
        let transport: QUICTransport
        private let states = Mutex<[TransportState]>([])

        init(_ transport: QUICTransport) { self.transport = transport }

        func append(_ state: TransportState) { states.withLock { $0.append(state) } }
        var isReady: Bool { states.withLock { $0.contains(.ready) } }
        var ended: Bool { states.withLock { $0.contains { $0 == .failed || $0 == .cancelled } } }
    }

    let server: QUICServer
    let serverQueue = DispatchQueue(label: "test.takeover.server")
    let hostFingerprint: String
    let localAsked = Atomic<Int>(0)
    let remoteAsked = Atomic<Int>(0)
    let signInAsked = Atomic<Int>(0)
    private let hosts = Mutex<[Peer]>([])

    struct NotListening: Error {}

    /// Every host transport `onTransport` handed over, in order.
    var handed: [Peer] { hosts.withLock { $0 } }
    /// Runs on the server's queue for each host transport handed over (with
    /// its index in `handed`), before the harness's `onState` and `start()`.
    /// The hand-off hook, boxed: a closure as a lock's state is re-abstracted on every access
    /// (ClosureInLockLintTests).
    struct HandedHook { var call: (@Sendable (Int, QUICTransport) -> Void)? }
    let onHanded = Mutex(HandedHook())

    /// `local`: the local policy by key (nil: none, so no client auth and no
    /// viewer key); `remote`: the keys the remote policy approves (nil refuses all).
    init(local: (@Sendable (String) -> Bool)?, remote: Set<String>? = nil,
         localPath: (@Sendable (String, PacketPathInfo) -> Bool)? = nil, listen: Bool = false) throws {
        let host = try QUICLoopbackTests.makeTestIdentity()
        hostFingerprint = host.1
        let localAsked = self.localAsked
        let remoteAsked = self.remoteAsked
        let signInAsked = self.signInAsked
        let authorize: (@Sendable (QUICTransport.PeerCertificate) -> Bool)? = local.map { policy in
            { @Sendable peer in
                localAsked.add(1, ordering: .relaxed)
                return policy(peer.fingerprint)
            }
        }
        let authorizeRemote: (@Sendable (QUICTransport.PeerCertificate) -> Bool)? = remote.map { approved in
            { @Sendable peer in
                remoteAsked.add(1, ordering: .relaxed)
                return approved.contains(peer.fingerprint)
            }
        }
        let authorizeLocalPath: (@Sendable (QUICTransport.PeerCertificate, PacketPathInfo) -> Bool)? =
            localPath.map { policy in { @Sendable peer, info in policy(peer.fingerprint, info) } }
        server = try QUICServer(port: 0, identity: host.0, queue: serverQueue,
                                authorizePeer: authorize, authorizeRemotePeer: authorizeRemote,
                                authorizeLocalPathPeer: authorizeLocalPath,
                                signIn: { _, _, _, _ in signInAsked.add(1, ordering: .relaxed) })
        let hosts = self.hosts
        let onHanded = self.onHanded
        server.onTransport = { transport in
            let peer = Peer(transport)
            let index = hosts.withLock { $0.append(peer); return $0.count - 1 }
            onHanded.withLock { $0.call }?(index, transport)
            transport.onState = { peer.append($0) }
            transport.start()
        }
        if listen {
            let listening = DispatchSemaphore(value: 0)
            server.onReady = { listening.signal() }
            server.start()
            guard listening.wait(timeout: .now() + 5) == .success else { throw NotListening() }
        }
    }

    /// `QUICTransport.connect(path:)` with `identity`, pinned to the host's key.
    func dial(over path: LoopbackPacketTransport, identity: SecIdentity,
              configure: (QUICTransport) -> Void = { _ in }) -> Peer {
        start(QUICTransport.connect(path: path, fingerprint: hostFingerprint, identity: identity,
                                    queue: DispatchQueue(label: "test.takeover.client")), configure)
    }

    /// A listener dial from 127.0.0.1 (`.local`), one connection or `legacy` two tunnels.
    func dial(port: UInt16, datagramPort: UInt16, identity: SecIdentity, legacy: Bool = false) -> Peer {
        let client = QUICTransport.connect(host: "127.0.0.1", port: port, fingerprint: hostFingerprint,
                                           datagramPort: datagramPort, identity: identity,
                                           queue: DispatchQueue(label: "test.takeover.client"))
        client.forceLegacyTwoTunnel = legacy
        return start(client, { _ in })
    }

    private func start(_ client: QUICTransport, _ configure: (QUICTransport) -> Void) -> Peer {
        let peer = Peer(client)
        configure(client)
        client.onState = { peer.append($0) }
        client.start()
        return peer
    }

    struct RawConnection {
        let established: Bool
        let close: () -> Void
    }

    /// A bare client connection offering `alpns` over a fresh `.local` path,
    /// left open (until `close`) once its handshake completes.
    func rawHandshake(alpns: [String], identity: SecIdentity) -> RawConnection {
        let (viewerEnd, hostEnd) = LoopbackPacketTransport.pair(info: QUICSessionTakeoverTests.nearby)
        server.attach(path: hostEnd, admission: .local)
        let queue = DispatchQueue(label: "test.takeover.raw")
        let established = DispatchSemaphore(value: 0)
        let connBox = Mutex<RemoteHarness.UnsafeSendableConn?>(nil)
        queue.sync {
            guard let conn = RustQUICConnection.makeClient(
                alpns: alpns, identity: identity, serverName: nil, maxPacket: viewerEnd.maxPacket,
                path: viewerEnd, queue: queue, verifyPeer: { _, _, _ in true }
            ) else { return }
            conn.onEstablished = { established.signal() }
            viewerEnd.onPacket = { [weak conn] ptr, count, nowUS in
                conn?.receiveOnly(ptr, count: count, nowUS: nowUS)
            }
            viewerEnd.onDrainComplete = { [weak conn] nowUS in conn?.finishReceiveBatch(nowUS: nowUS) }
            viewerEnd.start(on: queue)
            conn.flush()
            connBox.withLock { $0 = RemoteHarness.UnsafeSendableConn(conn: conn) }
        }
        let up = established.wait(timeout: .now() + 5) == .success
        return RawConnection(established: up) {
            queue.sync {
                connBox.withLock { $0?.conn.invalidate() }
                viewerEnd.cancel()
            }
        }
    }
}
