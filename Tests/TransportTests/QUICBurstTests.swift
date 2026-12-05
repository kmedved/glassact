import Foundation
import GlassActSync
import Testing
import GlassActTransport
import GlassActTestSupport

/// A batch the governor admits whole (its bucket holds one full-screen
/// change, up to ~14k datagrams) must reach the viewer, not the floor.
/// Unpaced, the whole batch would leave in ~0.01 ms and the viewer's UDP
/// receive buffer (~768 KB on macOS) would keep ~675 datagrams of it: 83 %
/// of a 4000-datagram burst lost on loopback, recovered only by timeout +
/// re-send.
@Suite(.serialized, .tags(.quic), .notInFastLane) struct QUICBurstTests {
    @Test(arguments: [4_000, 12_000])
    func largeBurstArrivesNearlyWhole(count: Int) throws {
        let (identity, fingerprint) = try QUICLoopbackTests.makeTestIdentity()
        let received = Atomic<Int>(0)
        guard let session = try QUICLoopbackTests.makeSession(
            fingerprint: fingerprint, identity: identity,
            configureHost: { _ in },
            configureClient: { client in
                client.onDatagram = { _ in received.add(1, ordering: .relaxed) }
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
        let payload = Data(repeating: 0xAB, count: min(1150, session.host.maxDatagramSize))
        session.host.sendDatagrams([Data](repeating: payload, count: count))

        let deadline = Date().addingTimeInterval(10)
        var last = -1
        while Date() < deadline { // until delivery stops moving
            Thread.sleep(forTimeInterval: 0.25)
            let now = received.load(ordering: .relaxed)
            if now == count || now == last { break }
            last = now
        }
        let got = received.load(ordering: .relaxed)
        let dropped = session.serverQueue.sync { session.host.pacingDroppedDatagrams }
        #expect(dropped == 0, "the pacing queue must hold a whole governor-sized batch")
        // Unpaced, about a third arrives (1347/4000, 4202/12000 on an M4 Pro,
        // 2026-10-26). GitHub's macOS VMs lose a few percent of a
        // paced burst now and then, with other QUIC suites running alongside
        // (94.1–98.1 % in 3 of 100 CI runs, 2026-10-23..26; 89.9 %, 10789/12000,
        // on main 2026-11-24, with two more failures that day; 100 % locally,
        // even with every core busy), so the bar sits at twice unpaced, under
        // that noise.
        #expect(got * 100 >= count * 70, "delivered \(got)/\(count)")
    }

    /// With rust/quic pacing its own packets (one connection, the default),
    /// QUICTransport's bucket steps aside (two buckets in series beat) and
    /// the host's pace becomes the stack's ceiling (`gq_set_max_pacing_rate`):
    /// a 2 MB/s pace (`PaceController` at 2× a 1 MB/s governor) spreads a
    /// 230 KB batch over ~100 ms on loopback, through the stack's pacer and
    /// its 16 KB minimum burst. Every datagram arrives, and the transport
    /// stamps when each left for the stack (`datagramHandoffUS`), in order and
    /// as spread: what the engine's path-delay samples measure from.
    @Test func theHostsPaceCapsTheStacksPacer() throws {
        let (identity, fingerprint) = try QUICLoopbackTests.makeTestIdentity()
        let received = Atomic<Int>(0)
        let lastAt = Mutex<Date?>(nil)
        guard let session = try QUICLoopbackTests.makeSession(
            fingerprint: fingerprint, identity: identity,
            configureHost: { _ in },
            configureClient: { client in
                client.onDatagram = { _ in
                    received.add(1, ordering: .relaxed)
                    lastAt.withLock { $0 = Date() }
                }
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
        let pace = 2_000_000, count = 200
        session.host.setDatagramPaceRate(bytesPerSecond: pace)
        Thread.sleep(forTimeInterval: 0.05) // the ceiling reaches the stack on its queue
        let payload = Data(repeating: 0xCD, count: min(1150, session.host.maxDatagramSize))
        let start = Date()
        session.host.sendDatagrams([Data](repeating: payload, count: count))
        let deadline = Date().addingTimeInterval(5)
        while Date() < deadline && received.load(ordering: .relaxed) < count {
            Thread.sleep(forTimeInterval: 0.01)
        }
        let got = received.load(ordering: .relaxed)
        let spreadS = lastAt.withLock { $0 }.map { $0.timeIntervalSince(start) } ?? 0
        let paced = Double(count * payload.count - 16 * 1024) / Double(pace)
        #expect(got == count, "delivered \(got)/\(count)")
        #expect(session.host.stackPacingRate != nil, "rust/quic paces 1-RTT packets by default")
        #expect(spreadS >= paced * 0.7 && spreadS < paced * 3, "spread \(spreadS) s, paced \(paced) s")
        var first: UInt64?, previous: UInt64 = 0
        for index in UInt64(0)..<UInt64(count) {
            guard let t = session.host.datagramHandoffUS(index: index) else {
                Issue.record("no handoff stamp for datagram \(index)")
                return
            }
            #expect(t >= previous)
            if first == nil { first = t }
            previous = t
        }
        let stampedS = Double(previous - (first ?? previous)) / 1e6
        #expect(stampedS >= paced * 0.7, "handoffs span \(stampedS) s: the stack's pacer, not the ring, spaced them")
    }
}
