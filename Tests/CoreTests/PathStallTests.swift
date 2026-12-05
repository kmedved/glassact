import Foundation
import Testing
@testable import GlassActCore
import GlassActTransport
import GlassActWire
import GlassActTestSupport

/// Wi-Fi stalls (§4.9; live 2026-12-05, a 6 GHz LAN): the path goes silent
/// both ways for 0.4–1.6 s and then delivers what it held, nothing lost. A
/// stall is not loss and not a queue: the pace, the tile governor and the
/// video controller hold through it.
@Suite struct PathStallTests {
    /// A transport that paces datagrams under a stack with its own loss
    /// count, and a viewer that never answers: every batch times out.
    final class SilentPathTransport: GlassActTransport {
        var maxDatagramSize: Int { 1452 }
        var videoBacklogBytes: Int { 0 }
        var pacesDatagrams: Bool { true }
        /// Packets the stack declared lost (nil: it keeps no count).
        var stackLostPackets: Int?
        var datagramsSent = 0
        func sendControl(_ data: Data) {}
        func sendDatagram(_ data: Data) { datagramsSent += 1 }
        func sendVideo(_ data: Data) {}
    }

    /// Full-screen changes into a path that confirms none of them: each
    /// batch times out wholly unconfirmed. `declare`: the stack declares
    /// every datagram it carried lost (real loss) or none (a stall); nil, it
    /// keeps no count (InProc, the legacy tunnel).
    private func silentBatches(declare: Bool?, rounds: Int = 6) -> HostEngine {
        let t = SilentPathTransport()
        t.stackLostPackets = declare == nil ? nil : 0
        let host = HostEngine(width: 1280, height: 1280, transport: t)
        host.coldStartKeyframes = false
        host.start(nowUS: 0)
        host.handleControl(Data(ControlMessage.helloOK(ver: WireVersion.current, caps: 0, geoMode: 0,
                                                       geoWidth: 0, geoHeight: 0, geoScale: 0).encoded()),
                           nowUS: 1_000)
        var rng = SplitMix64(seed: 7301)
        var frame = TestFrame(width: 1280, height: 1280)
        var now: UInt64 = 10_000
        func send(at nowUS: UInt64) {
            let before = t.datagramsSent
            frame.encode(host: host, nowUS: nowUS)
            if declare == true { t.stackLostPackets! += t.datagramsSent - before }
        }
        for _ in 0..<rounds {
            frame.fillRandom(&rng)
            send(at: now)
            now += 600_000
            host.tick(nowUS: now) // past every batch's timeout
            send(at: now + 1_000) // (a tick adapts the governor)
            now += 600_000
            host.tick(nowUS: now)
        }
        return host
    }

    /// A stall: the batches time out unconfirmed while the stack declared
    /// nothing lost. The pace holds at its start (live, stall after stall
    /// took it from 50 to 2–3 MB/s, and under the stack that pace capped
    /// video too), and the governor takes no loss cuts. The same batches
    /// with the loss declared, or with no stack count, cut both as before.
    @Test func aStallHoldsThePaceAndTheGovernor() {
        let stalled = silentBatches(declare: false)
        #expect(stalled.stats.paceDecreases == 0 && stalled.stats.paceStalls > 0,
                "decreases \(stalled.stats.paceDecreases), stalls \(stalled.stats.paceStalls)")
        #expect(stalled.pace.rate == PaceController.initialRate)
        #expect(stalled.stats.governorLossCuts == 0)

        let lost = silentBatches(declare: true)
        #expect(lost.stats.paceDecreases > 0 && lost.stats.paceStalls == 0)
        #expect(lost.stats.governorLossCuts > 0)

        let uncounted = silentBatches(declare: nil)
        #expect(uncounted.stats.paceDecreases > 0 && uncounted.stats.paceStalls == 0)
        #expect(uncounted.stats.governorLossCuts > 0)
    }

    /// The viewer re-ACKs its newest batch every 100 ms for 5 s after it
    /// arrived, whatever the downlink's queue: while those are due, 400 ms
    /// or more without a word from it is a stall. Once they're over (a
    /// quiet screen: PONGs once a second) the same silence is no stall.
    @Test func aSilenceWhileReAcksAreDueIsAStall() {
        let (host, _) = makeRunningHost(width: 256, height: 192)
        host.reAcksDueUntilUS = 1_000_000 + HostEngine.reAckDueUS // 5.5 s
        host.lastInboundUS = 900_000 // (a re-ACK)
        host.noteInbound(nowUS: 1_000_000)
        host.noteInbound(nowUS: 1_300_000) // a dozing radio's worth: no stall
        #expect(host.stallEndedUS == 0 && host.stats.pathStalls == 0)
        host.noteInbound(nowUS: 2_500_000) // 1.2 s of silence
        #expect(host.stallEndedUS == 2_500_000 && host.stats.pathStalls == 1)
        for t in stride(from: UInt64(2_600_000), through: 5_300_000, by: 100_000) { host.noteInbound(nowUS: t) }
        host.noteInbound(nowUS: 5_900_000) // the re-ACKs ended at 5.5 s: PONGs
        host.noteInbound(nowUS: 6_900_000)
        #expect(host.stallEndedUS == 2_500_000 && host.stats.pathStalls == 1)
    }

    /// On a long path (a 300 ms plane link) uplink jitter alone can hold the
    /// re-ACKs 400 ms: a stall there is twice the best round trip.
    @Test func aLongPathsStallScalesWithItsRoundTrip() {
        let (host, _) = makeRunningHost(width: 256, height: 192)
        host.pingRTTMinUS = 300_000
        host.reAcksDueUntilUS = 10_000_000
        host.lastInboundUS = 1_000_000
        host.noteInbound(nowUS: 1_500_000) // 500 ms: jitter on this path
        #expect(host.stats.pathStalls == 0)
        host.noteInbound(nowUS: 2_200_000) // 700 ms: past 2 × 300 ms
        #expect(host.stats.pathStalls == 1 && host.stallEndedUS == 2_200_000)
    }

    /// An engine rebuilt in session carries the old one's re-ACK deadline,
    /// but the viewer resets its ACK state on the new HELLO: nothing is due
    /// until the new engine's first batch reaches it, so its silence until
    /// then (a deep downlink queue after the rung halved) is no stall.
    @Test func aRebuildsHelloClearsTheReAckDeadline() {
        let t = SilentPathTransport()
        let host = HostEngine(width: 256, height: 192, transport: t)
        host.start(nowUS: 0)
        host.reAcksDueUntilUS = 4_500_000 // carried over from the old engine
        host.lastInboundUS = 900_000
        host.handleControl(Data(ControlMessage.helloOK(ver: WireVersion.current, caps: 0, geoMode: 0,
                                                       geoWidth: 0, geoHeight: 0, geoScale: 0).encoded()),
                           nowUS: 1_000_000)
        #expect(host.reAcksDueUntilUS == 0)
        host.noteInbound(nowUS: 2_000_000) // 1 s before the first BATCH_ACK
        #expect(host.stallEndedUS == 0 && host.stats.pathStalls == 0)
    }

    /// The governor: every sample of a stall's burst reads the stall's
    /// whole length (past the 400 ms that counts as a queue whatever the
    /// evidence), and on a sparse screen they are the only samples in its
    /// windows. Flagged as stalled they neither cut nor count; the same
    /// readings unflagged halve the rate, as a real severe queue should.
    @Test func aStallsBurstIsntASevereQueue() {
        func run(stalled: Bool) -> (g: SendGovernor, before: Int) {
            var g = SendGovernor()
            g.notePathDelay(10_000, nowUS: 100_000) // the path's baseline
            g.noteDeferred()
            g.adapt(nowUS: 100_000, ceiling: SendGovernor.maxAutoRate)
            let before = g.autoRate
            for (i, sample) in [UInt64(1_200_000), 1_150_000, 1_100_000].enumerated() { // one burst
                g.notePathDelay(sample, nowUS: 1_500_000 + UInt64(i), stalled: stalled)
            }
            g.noteDeferred()
            g.adapt(nowUS: 1_500_100, ceiling: SendGovernor.maxAutoRate)
            return (g, before)
        }
        let held = run(stalled: true)
        #expect(held.g.autoRate == held.before && held.g.severeCuts == 0 && held.g.queueDelayUS == 0)
        let cut = run(stalled: false)
        #expect(cut.g.severeCuts == 1 && cut.g.autoRate < cut.before,
                "control: the burst unflagged reads as a severe queue")
    }

    /// The video controller: a backlogged window that drained nothing (the
    /// transport sent nothing for 250 ms, its window full of packets no ACK
    /// came back for) measures no link. Counted, a 1 s stall was four
    /// readings of 0 bit/s: the estimate fell to a fraction and the rung's
    /// thin-video rule halved a LAN's capture on "video drained 0.0 Mbit/s".
    @Test func aStalledWindowIsntALinkMeasurement() {
        var c = VideoRateController()
        var now: UInt64 = 1_000_000
        var backlog = 0
        // More video than a 5 MB/s link drains: every window stays
        // backlogged and measures it.
        func run(seconds: Double, drainPerTick: Int) {
            for _ in 0..<Int(seconds * 60) {
                now += 16_667
                backlog = max(0, backlog - drainPerTick)
                c.observe(nowUS: now, backlogBytes: backlog, networkQueueUS: 5_000)
                if backlog < 300_000 {
                    backlog += 100_000
                    c.noteHanded(100_000)
                }
            }
        }
        run(seconds: 3, drainPerTick: 5_000_000 / 60)
        let measured = c.linkMeasurements, rate = c.rate
        #expect(measured > 0 && rate >= 2_000_000)
        run(seconds: 1.5, drainPerTick: 0) // the stall: nothing leaves
        // (The window the stall began in drained some.)
        #expect(c.linkMeasurements - measured <= 1, "a stall measured the link \(c.linkMeasurements - measured) times")
        #expect(c.stalledWindows >= 4 && c.rate * 4 >= rate * 3, "rate \(rate) → \(c.rate)")
        run(seconds: 1, drainPerTick: 5_000_000 / 60)
        #expect(c.linkMeasurements > measured + 1 && c.lastLinkDrain > 2_000_000)
    }
}
