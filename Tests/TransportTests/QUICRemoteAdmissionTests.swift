import Darwin
import Foundation
import GlassActSync
import GlassActTestSupport
import Testing
@testable import GlassActTransport

/// DESIGN §6.10, §13 — QUIC over an attached packet path, admitted under the
/// remote policy: approved keys only (`authorizeRemotePeer`, nil refuses
/// all), the one-connection ALPN only, never the local policy's prompt or
/// sign-in. Paths are in-memory (`LoopbackPacketTransport`); the QUIC is real.
@Suite struct QUICRemoteAdmissionTests {
    @Suite(.serialized, .tags(.quic), .notInFastLane) struct OverPath {
        @Test func approvedRemoteKeyConnects() throws {
            let h = try RemoteHarness(remote: .approve)
            defer { h.server.cancel() }
            let controlBytes = Atomic<Int>(0)
            let hostDatagrams = Atomic<Int>(0)
            let viewerPathChanges = Atomic<Int>(0)
            let (viewerEnd, hostEnd) = LoopbackPacketTransport.pair()
            h.server.attach(path: hostEnd, admission: .remotePinnedOnly)
            let dial = h.dial(over: viewerEnd) { client in
                client.onControl = { controlBytes.add($0.count, ordering: .relaxed) }
                client.onPathChange = { _ in viewerPathChanges.add(1, ordering: .relaxed) }
            }
            defer { dial.client.cancel() }
            guard dial.ready, let host = h.host(after: 5) else {
                Issue.record("the approved key didn't connect: \(dial.client.lastFailReason)")
                return
            }
            #expect(host.pathInfo.isRemotePath)
            #expect(host.pathInfo.kind == .ice)
            #expect(dial.client.pathInfo.kind == .ice)
            #expect(host.remoteAddress == hostEnd.peerDescription)
            #expect(h.localAsked.load(ordering: .relaxed) == 0, "the local policy is never asked")
            #expect(h.remoteAsked.load(ordering: .relaxed) >= 1)

            h.serverQueue.sync { host.onDatagram = { _ in hostDatagrams.add(1, ordering: .relaxed) } }
            host.sendControl(Data(repeating: 7, count: 64))
            dial.client.sendDatagram(Data(repeating: 9, count: 300))
            #expect(Wait.until(5) { controlBytes.load(ordering: .relaxed) == 64 && hostDatagrams.load(ordering: .relaxed) == 1 })

            // A path change reaches the transport; a remote session stays remote whatever the path says.
            hostEnd.simulatePathChange(PacketPathInfo(kind: .ice, route: .relayed, relayProtocol: .tls, isRemotePath: false))
            #expect(Wait.until(2) { host.pathInfo.route == .relayed })
            #expect(host.pathInfo.relayProtocol == .tls && host.pathInfo.isRemotePath)
            viewerEnd.simulatePathChange(PacketPathInfo(kind: .ice, route: .relayed, relayProtocol: .udp, isRemotePath: true))
            #expect(Wait.until(2) { viewerPathChanges.load(ordering: .relaxed) == 1 })
            #expect(dial.client.pathInfo.route == .relayed)

            // The session's end cancels its path, and the server forgets it.
            dial.client.cancel()
            #expect(Wait.until(5) { hostEnd.isCancelled && h.server.testAttachedPaths() == 0 })
            #expect(viewerEnd.isCancelled)
        }

        @Test func unknownRemoteKeyIsRefusedWithoutAskingTheLocalPolicy() throws {
            let h = try RemoteHarness(remote: .refuse, localAllows: true)
            defer { h.server.cancel() }
            let (viewerEnd, hostEnd) = LoopbackPacketTransport.pair()
            h.server.attach(path: hostEnd, admission: .remotePinnedOnly)
            let dial = h.dial(over: viewerEnd)
            defer { dial.client.cancel() }
            #expect(!dial.ready)
            #expect(dial.ended, "the refusal ends the dial promptly")
            #expect(h.remoteAsked.load(ordering: .relaxed) >= 1)
            #expect(h.localAsked.load(ordering: .relaxed) == 0, "no prompt: the local policy is never asked")
            #expect(h.transports.load(ordering: .relaxed) == 0)
        }

        @Test(arguments: [QUICTransport.signInALPN, QUICTransport.alpn])
        func signInAndLegacyALPNsAreRefused(alpn: String) throws {
            let h = try RemoteHarness(remote: .approve)
            defer { h.server.cancel() }
            let outcome = h.rawHandshake(alpns: [alpn])
            #expect(outcome.closed, "the handshake fails")
            #expect(!outcome.established)
            #expect(h.signInAsked.load(ordering: .relaxed) == 0, "the sign-in handler never runs")
            #expect(h.localAsked.load(ordering: .relaxed) == 0)
            #expect(h.transports.load(ordering: .relaxed) == 0)
        }

        @Test func nilRemoteAuthorizerRefusesEveryone() throws {
            let h = try RemoteHarness(remote: nil, localAllows: true)
            defer { h.server.cancel() }
            let (viewerEnd, hostEnd) = LoopbackPacketTransport.pair()
            h.server.attach(path: hostEnd, admission: .remotePinnedOnly)
            let dial = h.dial(over: viewerEnd)
            defer { dial.client.cancel() }
            #expect(!dial.ready)
            #expect(dial.ended)
            #expect(h.localAsked.load(ordering: .relaxed) == 0)
            #expect(h.transports.load(ordering: .relaxed) == 0)
        }

        /// One flooding attached path cannot exhaust `maxClassifying` and starve another viewer.
        @Test func floodingAttachedPathCannotStarveAnotherViewer() throws {
            let h = try RemoteHarness(remote: .approve)
            defer { h.server.cancel() }
            let (floodViewer, floodHost) = LoopbackPacketTransport.pair()
            h.server.attach(path: floodHost, admission: .remotePinnedOnly)
            // Send 16 distinct 1200-byte QUIC v1 Initial headers (different 8-byte DCIDs) from one peer.
            for i: UInt8 in 0..<16 {
                var pkt = Data(repeating: 0, count: 1200)
                pkt[0] = 0xc3 // long header, Initial
                pkt[1] = 0x00; pkt[2] = 0x00; pkt[3] = 0x00; pkt[4] = 0x01 // QUIC v1
                pkt[5] = 8 // DCID len
                for b in 0..<8 { pkt[6 + b] = i &+ UInt8(b) &+ 1 }
                pkt[14] = 8 // SCID len
                pkt.withUnsafeBytes { raw in
                    floodViewer.send(raw.baseAddress!.assumingMemoryBound(to: UInt8.self), count: raw.count)
                }
            }
            // Wait briefly for the server queue to ingest the flood.
            Thread.sleep(forTimeInterval: 0.05)

            // A genuine approved viewer on a second path must still connect cleanly.
            let (viewerEnd, hostEnd) = LoopbackPacketTransport.pair()
            h.server.attach(path: hostEnd, admission: .remotePinnedOnly)
            let dial = h.dial(over: viewerEnd)
            defer { dial.client.cancel() }
            #expect(dial.ready, "a second viewer must not be starved by one flooding path: \(dial.client.lastFailReason)")
            #expect(h.host(after: 5) != nil)
        }

        /// A 1200-byte path (ICE/TURN): the Initial is exactly 1200, nothing
        /// either side sends exceeds it under a 5 MB datagram burst plus a video burst.
        @Test func mtu1200BurstStaysUnderThePathCeiling() throws {
            let h = try RemoteHarness(remote: .approve)
            defer { h.server.cancel() }
            let datagrams = Atomic<Int>(0)
            let videoBytes = Atomic<Int>(0)
            let (viewerEnd, hostEnd) = LoopbackPacketTransport.pair(maxPacket: 1200)
            h.server.attach(path: hostEnd, admission: .remotePinnedOnly)
            let dial = h.dial(over: viewerEnd) { client in
                client.onDatagram = { _ in datagrams.add(1, ordering: .relaxed) }
                client.onVideo = { videoBytes.add($0.count, ordering: .relaxed) }
            }
            defer { dial.client.cancel() }
            guard dial.ready, let host = h.host(after: 5) else {
                Issue.record("no session over the 1200-byte path")
                return
            }
            #expect(viewerEnd.firstSent.load(ordering: .relaxed) == 1200, "the Initial is padded to exactly 1200")
            #expect(host.maxDatagramSize == 1168, "1200 − short header (1 + 8 + 4) − tag (16) − frame (3)")
            #expect(dial.client.maxDatagramSize == 1168)

            let size = host.maxDatagramSize
            let batches = (5_000_000 / size + 499) / 500
            let sent = batches * 500 // ≥ 5 MB
            let payload = Data(repeating: 0xAB, count: size)
            for _ in 0..<batches {
                host.sendDatagrams([Data](repeating: payload, count: 500))
            }
            let video = 1_000_000
            host.sendVideo(Data(repeating: 0x56, count: video))
            var last = -1
            let deadline = Date().addingTimeInterval(20)
            while Date() < deadline { // until delivery stops moving
                Thread.sleep(forTimeInterval: 0.25)
                let now = datagrams.load(ordering: .relaxed)
                if (now >= sent && videoBytes.load(ordering: .relaxed) == video) || now == last { break }
                last = now
            }
            let got = datagrams.load(ordering: .relaxed)
            #expect(got * 100 >= sent * 90, "delivered \(got)/\(sent) over a lossless path")
            #expect(Wait.until(10) { videoBytes.load(ordering: .relaxed) == video }, "the video stream arrives whole")
            #expect(hostEnd.largestSent.load(ordering: .relaxed) == 1200, "bulk fills packets to the ceiling")
            #expect(viewerEnd.largestSent.load(ordering: .relaxed) <= 1200)
            #expect(hostEnd.oversize.load(ordering: .relaxed) == 0 && viewerEnd.oversize.load(ordering: .relaxed) == 0)
        }

        /// A path session's connection ID arriving on the direct listener is
        /// dropped there (and the reverse is a pointer compare too).
        @Test func crossIngressConnectionIDIsDropped() throws {
            let h = try RemoteHarness(remote: .approve, listen: true)
            defer { h.server.cancel() }
            let controlBytes = Atomic<Int>(0)
            let (viewerEnd, hostEnd) = LoopbackPacketTransport.pair()
            h.server.attach(path: hostEnd, admission: .remotePinnedOnly)
            let dial = h.dial(over: viewerEnd) { client in
                client.onControl = { controlBytes.add($0.count, ordering: .relaxed) }
            }
            defer { dial.client.cancel() }
            guard dial.ready, let host = h.host(after: 5), let port = h.server.port else {
                Issue.record("no session over the path")
                return
            }
            dial.client.sendDatagram(Data(repeating: 1, count: 100)) // a fresh 1-RTT packet to replay
            #expect(Wait.until(2) { viewerEnd.lastShortHeader() != nil })
            guard let genuine = viewerEnd.lastShortHeader() else { return }

            let injector = try TestUDPSocket(family: AF_INET, host: "127.0.0.1")
            defer { injector.close() }
            for _ in 0..<5 { injector.send(genuine, toHost: "127.0.0.1", port: port) }
            #expect(Wait.until(2) { h.server.testCrossIngressDrops() == 5 })
            host.sendControl(Data(repeating: 3, count: 32))
            #expect(injector.receiveCount(within: 0.5) == 0, "the listener never answers for a path session")
            #expect(Wait.until(3) { controlBytes.load(ordering: .relaxed) == 32 }, "the session carries on over its path")
            #expect(!h.serverQueue.sync { host.isFinished })
        }

        /// At most `maxPaths` attached at once; a path that fails before a
        /// session is forgotten and cancelled.
        @Test func attachedPathsAreBounded() throws {
            let h = try RemoteHarness(remote: .approve)
            defer { h.server.cancel() }
            var ends: [LoopbackPacketTransport] = []
            for _ in 0..<(QUICServer.maxPaths + 1) {
                let (_, hostEnd) = LoopbackPacketTransport.pair()
                ends.append(hostEnd)
                h.server.attach(path: hostEnd, admission: .remotePinnedOnly)
            }
            #expect(h.server.testAttachedPaths() == QUICServer.maxPaths)
            #expect(ends.last?.isCancelled == true, "one past the cap is cancelled at once")
            #expect(ends.dropLast().allSatisfy { !$0.isCancelled })
            ends[0].simulateFailure("ICE failed")
            #expect(Wait.until(2) { ends[0].isCancelled && h.server.testAttachedPaths() == QUICServer.maxPaths - 1 })
            h.server.cancel()
            #expect(Wait.until(2) { ends.allSatisfy(\.isCancelled) })
        }
    }

    /// §13 — which listener sources are local.
    @Suite struct LocalScopeRules {
        /// Interface indices: loopback, Wi-Fi (the ISP's CGNAT may be on it), Tailscale's tunnel.
        static let lo0: UInt32 = 1, en0: UInt32 = 4, utun: UInt32 = 17
        static let tailscale = LocalScope.Interfaces(pointToPointCGNAT: [utun], loopback: [lo0])
        static let noTunnel = LocalScope.Interfaces(loopback: [lo0])

        @Test func ipv4() {
            for interfaces in [Self.tailscale, Self.noTunnel] {
                for local in ["127.0.0.1", "127.8.9.10", "10.0.0.1", "10.255.255.255", "172.16.0.1", "172.31.255.254",
                              "192.168.1.7", "169.254.10.20"] {
                    #expect(LocalScope.contains(host: local, interfaces: interfaces), "\(local) is local")
                }
                for remote in ["8.8.8.8", "1.1.1.1", "172.15.255.255", "172.32.0.1", "192.169.0.1", "100.63.255.255",
                               "100.128.0.1", "169.253.0.1", "11.0.0.1", "0.0.0.0", "224.0.0.1"] {
                    #expect(!LocalScope.contains(host: remote, interfaces: interfaces), "\(remote) is remote")
                }
            }
        }

        /// `100.64/10` is Tailscale's only on a packet that arrived on a
        /// point-to-point interface (its `utun`) holding an address there, or
        /// on loopback (this Mac's own); otherwise it's an ISP's carrier-grade
        /// NAT (Starlink, 5G home, fibre), whose other subscribers get the
        /// remote policy: no prompt, no sign-in.
        @Test func cgnatIsLocalOnlyArrivingOnAPointToPointTunnel() {
            let cgnat = ["100.64.0.1", "100.64.1.2", "100.101.102.103", "100.127.255.254",
                         "::ffff:100.64.1.2", "::ffff:100.100.1.1"]
            for host in cgnat {
                #expect(LocalScope.contains(host: host, arrivalInterface: Self.utun, interfaces: Self.tailscale),
                        "\(host): from Tailscale's tunnel")
                #expect(LocalScope.contains(host: host, arrivalInterface: Self.lo0, interfaces: Self.tailscale),
                        "\(host): this Mac's own")
                #expect(!LocalScope.contains(host: host, arrivalInterface: Self.en0, interfaces: Self.tailscale),
                        "\(host): an ISP's CGNAT neighbour on Wi-Fi while Tailscale is up")
                #expect(!LocalScope.contains(host: host, interfaces: Self.tailscale), "\(host): arrival unknown")
                #expect(!LocalScope.contains(host: host, arrivalInterface: Self.utun, interfaces: Self.noTunnel),
                        "\(host): no tunnel holds a CGNAT address")
                #expect(!LocalScope.contains(host: host, arrivalInterface: Self.en0, interfaces: Self.noTunnel),
                        "\(host): an ISP's CGNAT")
            }
            // As the listener admits a new connection from it.
            func admission(_ host: String, _ arrival: UInt32, _ interfaces: LocalScope.Interfaces) -> PacketAdmission {
                guard let address = UDPAddress.parseLiteral(host: host, port: 4433) else { return .local }
                return LocalScope.contains(address, arrivalInterface: arrival, interfaces: interfaces) ? .local : .remotePinnedOnly
            }
            #expect(admission("100.64.1.2", Self.en0, Self.noTunnel) == .remotePinnedOnly)
            #expect(admission("100.64.1.2", Self.en0, Self.tailscale) == .remotePinnedOnly)
            #expect(admission("100.64.1.2", Self.utun, Self.tailscale) == .local)
            // Only that range waits on the tunnel.
            #expect(admission("192.168.1.7", Self.en0, Self.noTunnel) == .local)
            #expect(admission("192.168.1.7", 0, Self.noTunnel) == .local)
            #expect(admission("8.8.8.8", Self.utun, Self.tailscale) == .remotePinnedOnly)
        }

        /// The review's case: Tailscale up on `utun` (100.101.102.103/32) AND
        /// the ISP's CGNAT on Wi-Fi (100.72.0.5/10). An ISP neighbour
        /// 100.72.1.1 is remote — whatever the snapshot says about tunnels —
        /// unless its packet arrived on the tunnel.
        @Test func cgnatNeighbourOnWiFiIsRemoteWhileTailscaleIsUp() {
            for host in ["100.72.1.1", "::ffff:100.72.1.1"] {
                #expect(!LocalScope.contains(host: host, interfaces: Self.tailscale))
                #expect(!LocalScope.contains(host: host, arrivalInterface: Self.en0, interfaces: Self.tailscale))
                #expect(LocalScope.contains(host: host, arrivalInterface: Self.utun, interfaces: Self.tailscale))
            }
        }

        /// A real listener socket reports each packet's arrival interface,
        /// IPv4 (mapped) and IPv6 alike: loopback's here.
        @Test func listenerReportsTheArrivalInterface() throws {
            let queue = DispatchQueue(label: "test.arrival")
            let listener = try UDPSocket.listen(port: 0, queue: queue)
            defer { listener.cancel() }
            let seen = Mutex<[(host: String, index: UInt32)]>([])
            let both = DispatchSemaphore(value: 0)
            listener.onServerPacket = { [unowned listener] _, _, from, fromLen, _ in
                let host = UDPAddress(storage: from.pointee, length: fromLen).hostString
                let index = listener.arrivalInterface
                if seen.withLock({ $0.append((host, index)); return $0.count }) == 2 { both.signal() }
            }
            listener.start()
            let v4 = try TestUDPSocket(family: AF_INET, host: "127.0.0.1")
            let v6 = try TestUDPSocket(family: AF_INET6, host: "::1")
            defer { v4.close(); v6.close() }
            v4.send([1, 2, 3], toHost: "127.0.0.1", port: listener.boundPort)
            #expect(Wait.until(2) { seen.withLock { $0.count } == 1 })
            v6.send([4, 5, 6], toHost: "::1", port: listener.boundPort)
            #expect(both.wait(timeout: .now() + 2) == .success)
            let lo0 = if_nametoindex("lo0")
            #expect(lo0 != 0)
            let packets = seen.withLock { $0 }
            #expect(packets.map(\.host) == ["127.0.0.1", "::1"])
            #expect(packets.allSatisfy { $0.index == lo0 }, "\(packets)")
            #expect(LocalScope.readInterfaces().loopback.contains(lo0))
        }

        /// The control-message parser: a stray message first, then the
        /// `IPV6_PKTINFO` one; truncated or absent reads as unknown.
        @Test func arrivalInterfaceParsesControlMessages() {
            var bytes = [UInt8](repeating: 0, count: 64)
            func put(_ value: UInt32, at offset: Int) {
                withUnsafeBytes(of: value) { for (i, b) in $0.enumerated() { bytes[offset + i] = b } }
            }
            // A 16-byte IPPROTO_IP message, then IPV6_PKTINFO (level 41, type 46) with ifindex 17.
            put(16, at: 0); put(UInt32(IPPROTO_IP), at: 4); put(20, at: 8)
            put(32, at: 16); put(UInt32(IPPROTO_IPV6), at: 20); put(46, at: 24); put(17, at: 16 + 12 + 16)
            let parse = { (length: Int) in
                bytes.withUnsafeMutableBytes { UDPSocket.arrivalInterface(control: $0.baseAddress, length: length) }
            }
            #expect(parse(48) == 17)
            #expect(parse(40) == 0, "truncated")
            #expect(parse(16) == 0, "no pktinfo")
            #expect(parse(0) == 0)
            #expect(UDPSocket.arrivalInterface(control: nil, length: 48) == 0)
        }

        @Test func ipv6() {
            for local in ["::1", "fe80::1", "febf::1", "fc00::1", "fd7a:115c:a1e0::1234", "fdff:ffff::1",
                          "::ffff:192.168.1.7", "::ffff:127.0.0.1"] {
                #expect(LocalScope.contains(host: local, interfaces: Self.noTunnel), "\(local) is local")
            }
            for remote in ["2001:db8::1", "2606:4700:4700::1111", "fec0::1", "::", "::2", "::ffff:8.8.8.8",
                           "64:ff9b::808:808", "ff02::1"] {
                #expect(!LocalScope.contains(host: remote, interfaces: Self.tailscale), "\(remote) is remote")
            }
        }

        @Test func onLinkGlobalPrefixesAreLocal() {
            func prefix(_ text: String, _ length: Int) -> LocalScope.Prefix {
                var a = in6_addr()
                _ = inet_pton(AF_INET6, text, &a)
                return LocalScope.Prefix(bytes: withUnsafeBytes(of: a) { Array($0) }, length: length)
            }
            let onLink = LocalScope.Interfaces(onLink: [prefix("2001:db8:1:2::", 64), prefix("2a01:4f8:aaa0:fff0::", 60)])
            #expect(LocalScope.contains(host: "2001:db8:1:2::abcd", interfaces: onLink))
            #expect(LocalScope.contains(host: "2001:db8:1:2:ffff:ffff:ffff:ffff", interfaces: onLink))
            #expect(!LocalScope.contains(host: "2001:db8:1:3::1", interfaces: onLink))
            #expect(LocalScope.contains(host: "2a01:4f8:aaa0:fffa::1", interfaces: onLink), "/60: the 4th group's last digit is free")
            #expect(!LocalScope.contains(host: "2a01:4f8:aaa0:ffe0::1", interfaces: onLink))
            #expect(!LocalScope.contains(host: "2001:db8:1:2::abcd", interfaces: LocalScope.Interfaces()))
        }

        @Test func thisMacsPrefixesAreGlobalAndBounded() {
            for p in LocalScope.readInterfaces().onLink {
                #expect(p.bytes.count == 16 && (48...128).contains(p.length))
                #expect(p.bytes[0] & 0xE0 == 0x20, "global unicast only")
            }
        }

        /// The snapshot's tunnels are what `getifaddrs` shows: up,
        /// point-to-point interfaces with an IPv4 address in `100.64/10`.
        @Test func thisMacsPointToPointCGNATMatchesItsInterfaces() {
            var head: UnsafeMutablePointer<ifaddrs>?
            guard getifaddrs(&head) == 0 else { return }
            defer { freeifaddrs(head) }
            var expected: Set<UInt32> = []
            var cursor = head
            while let ifa = cursor {
                cursor = ifa.pointee.ifa_next
                let flags = Int32(bitPattern: ifa.pointee.ifa_flags)
                guard flags & IFF_UP != 0, flags & IFF_POINTOPOINT != 0, flags & IFF_LOOPBACK == 0,
                      let addr = ifa.pointee.ifa_addr, Int32(addr.pointee.sa_family) == AF_INET else { continue }
                var host = [CChar](repeating: 0, count: Int(NI_MAXHOST))
                guard getnameinfo(addr, socklen_t(addr.pointee.sa_len), &host, socklen_t(host.count), nil, 0,
                                  NI_NUMERICHOST) == 0 else { continue }
                let text = String(decoding: host.prefix { $0 != 0 }.map { UInt8(bitPattern: $0) }, as: UTF8.self)
                let octets = text.split(separator: ".").compactMap { Int($0) }
                if octets.count == 4, octets[0] == 100, (64...127).contains(octets[1]) {
                    expected.insert(if_nametoindex(ifa.pointee.ifa_name))
                }
            }
            let interfaces = LocalScope.readInterfaces()
            #expect(interfaces.pointToPointCGNAT == expected)
            #expect(interfaces.hasPointToPointCGNAT == !expected.isEmpty)
        }
    }
    @Test func classifyingBudgetPreventsSingleSourceOrAttachedExhaustion() {
        let objects = (0..<5).map { _ in NSObject() }
        defer { withExtendedLifetime(objects) {} }
        let p1 = QUICServer.ClassifySource.path(ObjectIdentifier(objects[0]))
        let p2 = QUICServer.ClassifySource.path(ObjectIdentifier(objects[1]))
        let p3 = QUICServer.ClassifySource.path(ObjectIdentifier(objects[2]))
        let p4 = QUICServer.ClassifySource.path(ObjectIdentifier(objects[3]))
        let p5 = QUICServer.ClassifySource.path(ObjectIdentifier(objects[4]))
        let ipA = QUICServer.ClassifySource.listenerHost("192.0.2.10")
        let ipB = QUICServer.ClassifySource.listenerHost("192.0.2.20")

        // One listener IP caps at 4, leaving room for another IP.
        let fourA = Array(repeating: ipA, count: QUICServer.maxClassifyingPerSource)
        #expect(!QUICServer.canAcceptClassifying(existing: fourA, incoming: ipA))
        #expect(QUICServer.canAcceptClassifying(existing: fourA, incoming: ipB))

        // One attached path caps at 2, leaving room for another path and the listener.
        let twoP1 = Array(repeating: p1, count: QUICServer.maxClassifyingPerPath)
        #expect(!QUICServer.canAcceptClassifying(existing: twoP1, incoming: p1))
        #expect(QUICServer.canAcceptClassifying(existing: twoP1, incoming: p2))
        #expect(QUICServer.canAcceptClassifying(existing: twoP1, incoming: ipA))

        // Four attached paths hit the combined attached cap (8) while leaving 8 slots for the listener.
        let eightAttached = [p1, p1, p2, p2, p3, p3, p4, p4]
        #expect(eightAttached.count == QUICServer.maxClassifyingAttached)
        #expect(!QUICServer.canAcceptClassifying(existing: eightAttached, incoming: p5))
        #expect(QUICServer.canAcceptClassifying(existing: eightAttached, incoming: ipA))
    }
}

// MARK: - Harness

/// A server whose remote policy is fixed, counting what each policy hook was asked.
final class RemoteHarness: @unchecked Sendable {
    enum Remote { case approve, refuse }

    let server: QUICServer
    let serverQueue = DispatchQueue(label: "test.remote.server")
    let hostIdentity: SecIdentity
    let hostFingerprint: String
    let viewerIdentity: SecIdentity
    let viewerFingerprint: String
    let localAsked = Atomic<Int>(0)
    let remoteAsked = Atomic<Int>(0)
    let signInAsked = Atomic<Int>(0)
    let transports = Atomic<Int>(0)
    private let hostBox = Mutex<QUICTransport?>(nil)
    private let hostReady = DispatchSemaphore(value: 0)

    struct NotListening: Error {}

    init(remote: Remote?, localAllows: Bool = false, listen: Bool = false) throws {
        let hostID = try QUICLoopbackTests.makeTestIdentity()
        let viewerID = try QUICLoopbackTests.makeTestIdentity()
        hostIdentity = hostID.0
        hostFingerprint = hostID.1
        viewerIdentity = viewerID.0
        viewerFingerprint = viewerID.1
        let localAsked = self.localAsked
        let remoteAsked = self.remoteAsked
        let signInAsked = self.signInAsked
        let approved = viewerFingerprint
        let authorizeRemote: (@Sendable (QUICTransport.PeerCertificate) -> Bool)? = remote.map { policy in
            { @Sendable peer in
                remoteAsked.add(1, ordering: .relaxed)
                return policy == .approve && peer.fingerprint == approved
            }
        }
        server = try QUICServer(
            port: 0, identity: hostIdentity, queue: serverQueue,
            authorizePeer: { _ in
                localAsked.add(1, ordering: .relaxed)
                return localAllows
            },
            authorizeRemotePeer: authorizeRemote,
            signIn: { _, _, _, _ in signInAsked.add(1, ordering: .relaxed) })
        let transports = self.transports
        let hostBox = self.hostBox
        let hostReady = self.hostReady
        server.onTransport = { transport in
            transports.add(1, ordering: .relaxed)
            hostBox.withLock { $0 = transport }
            transport.onState = { if $0 == .ready { hostReady.signal() } }
            transport.start()
        }
        if listen {
            let listening = DispatchSemaphore(value: 0)
            server.onReady = { listening.signal() }
            server.start()
            guard listening.wait(timeout: .now() + 5) == .success else { throw NotListening() }
        }
    }

    /// The host transport once it's ready.
    func host(after seconds: Double) -> QUICTransport? {
        guard hostReady.wait(timeout: .now() + seconds) == .success else { return nil }
        return hostBox.withLock { $0 }
    }

    struct Dial {
        let client: QUICTransport
        let ready: Bool
        /// It reached a terminal state (refused) within the wait.
        let ended: Bool
    }

    /// `QUICTransport.connect(path:)` with the viewer's key, pinned to the host's.
    func dial(over path: LoopbackPacketTransport, configure: (QUICTransport) -> Void = { _ in }) -> Dial {
        let client = QUICTransport.connect(path: path, fingerprint: hostFingerprint, identity: viewerIdentity,
                                           queue: DispatchQueue(label: "test.remote.client"))
        configure(client)
        let ready = DispatchSemaphore(value: 0)
        let ended = DispatchSemaphore(value: 0)
        client.onState = { state in
            switch state {
            case .ready: ready.signal()
            case .failed, .cancelled: ended.signal()
            default: break
            }
        }
        client.start()
        // Whichever comes first; a refused dial ends long before the 10 s establish deadline.
        let deadline = Date().addingTimeInterval(8)
        while Date() < deadline {
            if ready.wait(timeout: .now() + 0.05) == .success { return Dial(client: client, ready: true, ended: false) }
            if ended.wait(timeout: .now() + 0.05) == .success { return Dial(client: client, ready: false, ended: true) }
        }
        return Dial(client: client, ready: false, ended: false)
    }

    /// A bare client connection offering `alpns` over a fresh attached path.
    func rawHandshake(alpns: [String]) -> (established: Bool, closed: Bool) {
        let (viewerEnd, hostEnd) = LoopbackPacketTransport.pair()
        server.attach(path: hostEnd, admission: .remotePinnedOnly)
        let queue = DispatchQueue(label: "test.remote.raw")
        let closed = DispatchSemaphore(value: 0)
        let established = Atomic<Bool>(false)
        let connBox = Mutex<UnsafeSendableConn?>(nil)
        let identity = viewerIdentity
        queue.sync {
            guard let conn = RustQUICConnection.makeClient(
                alpns: alpns, identity: identity, serverName: nil, maxPacket: viewerEnd.maxPacket,
                path: viewerEnd, queue: queue, verifyPeer: { _, _, _ in true }
            ) else { return }
            conn.onEstablished = { established.store(true, ordering: .relaxed) }
            conn.onClosed = { _, _ in closed.signal() }
            viewerEnd.onPacket = { [weak conn] ptr, count, nowUS in
                conn?.receiveOnly(ptr, count: count, nowUS: nowUS)
            }
            viewerEnd.onDrainComplete = { [weak conn] nowUS in conn?.finishReceiveBatch(nowUS: nowUS) }
            viewerEnd.start(on: queue)
            conn.flush()
            connBox.withLock { $0 = UnsafeSendableConn(conn: conn) }
        }
        let didClose = closed.wait(timeout: .now() + 5) == .success
        queue.sync {
            connBox.withLock { $0?.conn.invalidate() }
            viewerEnd.cancel()
        }
        return (established.load(ordering: .relaxed), didClose)
    }

    struct UnsafeSendableConn: @unchecked Sendable { let conn: RustQUICConnection }
}

enum Wait {
    /// Polls `condition` until it holds or `seconds` pass.
    static func until(_ seconds: Double, _ condition: () -> Bool) -> Bool {
        let deadline = Date().addingTimeInterval(seconds)
        while !condition() {
            if Date() >= deadline { return false }
            Thread.sleep(forTimeInterval: 0.01)
        }
        return true
    }
}

// MARK: - In-memory packet path

/// One end of an in-memory packet path (`pair`): what one end sends, the
/// other receives on its queue, in order, optionally with seeded loss and a
/// fixed delay. Records what it sent: the first packet's size (a client's
/// Initial), the largest, any over `maxPacket`, and the last 1-RTT packet.
final class LoopbackPacketTransport: PacketTransport, @unchecked Sendable {
    let maxPacket: Int
    let peerDescription: String
    var pathInfo: PacketPathInfo { info.withLock { $0 } }
    var onPacket: ((UnsafeMutablePointer<UInt8>, Int, UInt64) -> Void)?
    var onDrainComplete: ((UInt64) -> Void)?
    var onPathChange: ((PacketPathInfo) -> Void)?
    var onFailure: ((String) -> Void)?

    let firstSent = Atomic<Int>(0)
    let largestSent = Atomic<Int>(0)
    let oversize = Atomic<Int>(0)
    var isCancelled: Bool { cancelled.load(ordering: .relaxed) }

    private weak var peer: LoopbackPacketTransport?
    private let info: Mutex<PacketPathInfo>
    private let cancelled = Atomic<Bool>(false)
    private let dropPermille: Int
    private let delayMS: Int
    private let rng: Mutex<UInt64>
    private let lastShort = Mutex<[UInt8]?>(nil)
    private struct Inbox {
        var packets: [[UInt8]] = []
        var queue: DispatchQueue?
        var drainScheduled = false
    }
    private let inbox = Mutex(Inbox())

    private init(name: String, maxPacket: Int, info: PacketPathInfo, dropPermille: Int, delayMS: Int, seed: UInt64) {
        peerDescription = name
        self.maxPacket = maxPacket
        self.info = Mutex(info)
        self.dropPermille = dropPermille
        self.delayMS = delayMS
        rng = Mutex(seed | 1)
    }

    /// `viewer` dials, `host` is attached to the server.
    static func pair(maxPacket: Int = 1200, dropPermille: Int = 0, seed: UInt64 = 1, delayMS: Int = 0,
                     info: PacketPathInfo = PacketPathInfo(kind: .ice, isRemotePath: true))
        -> (viewer: LoopbackPacketTransport, host: LoopbackPacketTransport) {
        let viewer = LoopbackPacketTransport(name: "loopback-viewer", maxPacket: maxPacket, info: info,
                                             dropPermille: dropPermille, delayMS: delayMS, seed: seed)
        let host = LoopbackPacketTransport(name: "loopback-host", maxPacket: maxPacket, info: info,
                                           dropPermille: dropPermille, delayMS: delayMS, seed: seed &+ 1)
        viewer.peer = host
        host.peer = viewer
        return (viewer, host)
    }

    func start(on queue: DispatchQueue) {
        let pending = inbox.withLock { box -> Bool in
            box.queue = queue
            guard !box.packets.isEmpty, !box.drainScheduled else { return false }
            box.drainScheduled = true
            return true
        }
        if pending { queue.async { self.drain() } }
    }

    func send(_ bytes: UnsafePointer<UInt8>, count: Int) {
        guard !isCancelled, count > 0 else { return }
        if firstSent.load(ordering: .relaxed) == 0 { firstSent.store(count, ordering: .relaxed) }
        if count > largestSent.load(ordering: .relaxed) { largestSent.store(count, ordering: .relaxed) }
        if count > maxPacket { oversize.add(1, ordering: .relaxed) }
        let packet = Array(UnsafeBufferPointer(start: bytes, count: count))
        if bytes[0] & 0xC0 == 0x40 { lastShort.withLock { $0 = packet } }
        if dropPermille > 0 {
            let drop = rng.withLock { s -> Bool in
                s ^= s << 13; s ^= s >> 7; s ^= s << 17
                return Int(s % 1000) < dropPermille
            }
            if drop { return }
        }
        guard let peer else { return }
        if delayMS > 0 {
            DispatchQueue.global().asyncAfter(deadline: .now() + .milliseconds(delayMS)) { peer.deliver(packet) }
        } else {
            peer.deliver(packet)
        }
    }

    func cancel() {
        guard !cancelled.load(ordering: .relaxed) else { return }
        cancelled.store(true, ordering: .relaxed)
        inbox.withLock { $0.packets.removeAll() }
        onPacket = nil
        onDrainComplete = nil
        onPathChange = nil
        onFailure = nil
    }

    /// The last short-header (1-RTT) packet this end sent.
    func lastShortHeader() -> [UInt8]? { lastShort.withLock { $0 } }

    /// The path changed (e.g. a relay took over): on the path's queue.
    func simulatePathChange(_ newInfo: PacketPathInfo) {
        guard let queue = inbox.withLock({ $0.queue }) else { return }
        queue.async { [self] in
            info.withLock { $0 = newInfo }
            onPathChange?(newInfo)
        }
    }

    /// The path failed: on the path's queue.
    func simulateFailure(_ reason: String) {
        guard let queue = inbox.withLock({ $0.queue }) else { return }
        queue.async { [self] in
            guard !isCancelled else { return }
            onFailure?(reason)
        }
    }

    private func deliver(_ packet: [UInt8]) {
        guard !isCancelled else { return }
        let queue = inbox.withLock { box -> DispatchQueue? in
            box.packets.append(packet)
            guard let queue = box.queue, !box.drainScheduled else { return nil }
            box.drainScheduled = true
            return queue
        }
        queue?.async { self.drain() }
    }

    private func drain() {
        let batch = inbox.withLock { box -> [[UInt8]] in
            box.drainScheduled = false
            let packets = box.packets
            box.packets.removeAll(keepingCapacity: true)
            return packets
        }
        guard !batch.isEmpty, !isCancelled else { return }
        let nowUS = MonotonicClock.nowUS
        for packet in batch {
            var copy = packet
            copy.withUnsafeMutableBufferPointer { buf in
                guard let base = buf.baseAddress else { return }
                onPacket?(base, buf.count, nowUS)
            }
            if isCancelled { return }
        }
        onDrainComplete?(nowUS)
    }
}
