import Foundation
import Testing
import GlassActWire
@testable import GlassActCore
import GlassActTransport
import GlassActTestSupport

/// darko-display Wave 10B, the express slot (an A/B: `HostEngine.expressTileSlot`,
/// `RuntimeToggle.hostExpressTileSlot`, off by default; §1 INV-4's extension, §4.3 step 1): with
/// both regular batches open and the pacer holding nothing back, a few fresh tiles (nothing in
/// flight on them, ≤ 8, ≤ 24 KB coded, admitted by the governor) go at once as one express batch,
/// at most one open; never behind a pacer backlog, never a third regular batch. Its loss times out
/// into the usual cold repaint, and the pace controller and the governor's loss and delay readings
/// never see it. Explicit dirty rects throughout.
@Suite struct ExpressTileSlotTests {
    /// A transport that records what goes and may say its pacer is backed up.
    final class PacedCapture: GlassActTransport {
        var maxDatagramSize: Int = 1452
        var videoBacklogBytes: Int { 0 }
        var sentControl: [Data] = []
        var sentDatagrams: [Data] = []
        var sentVideo: [Data] = []
        var queued = 0
        var queuedDatagramBytes: Int { queued }
        var pacesDatagrams: Bool { true }
        func setDatagramPaceRate(bytesPerSecond: Int) {}
        func sendControl(_ data: Data) { sentControl.append(data) }
        func sendDatagram(_ data: Data) { sentDatagrams.append(data) }
        func sendVideo(_ data: Data) { sentVideo.append(data) }
    }

    /// 512×512 (64 tiles), tiles only, settled; the governor fast (logic, not pacing).
    final class Rig {
        let capture = PacedCapture()
        let host: HostEngine
        var frame = TestFrame(width: 512, height: 512)
        var now: UInt64 = 1_000_000
        var rng: SplitMix64

        init(on: Bool, seed: UInt64) {
            rng = SplitMix64(seed: seed)
            host = HostEngine(width: 512, height: 512, transport: capture)
            host.assumeFastLinkForTests()
            host.coldStartKeyframes = false
            host.expressTileSlot = on
            host.start(nowUS: 0)
            host.handleControl(Data(ControlMessage.helloOK(ver: WireVersion.current, caps: 0, geoMode: 0, geoWidth: 0,
                                                           geoHeight: 0, geoScale: 0).encoded()), nowUS: now)
            now += 10_000
            frame.fillRandom(&rng)
            for _ in 0..<50 {
                encode(nil)
                ackAll()
                if host.openBatchCount == 0 && host.stats.lastTickQualifiedTiles == 0 { break }
            }
        }

        func encode(_ rects: [DirtyRect]?, stepUS: UInt64 = 2_000) {
            frame.encode(host: host, dirtyRects: rects, nowUS: now)
            now += stepUS
        }

        func ackAll() {
            for ack in fullAcks(for: capture.sentDatagrams) { host.handleControl(ack, nowUS: now) }
            capture.sentDatagrams.removeAll()
        }

        /// Two regular batches, never ACKed: tiles 0 and 1.
        func openTwoBatches() {
            for x in [0, 64] {
                frame.fillRect(x: x, y: 0, w: 64, h: 64, &rng)
                encode([DirtyRect(x: x, y: 0, width: 64, height: 64)])
            }
        }

        /// A keystroke's change: tiles at row 4, columns `cols`, each a flat colour new to it (a few
        /// bytes coded); `noisy`, random (incompressible, 16 KB a tile).
        func type(_ cols: ClosedRange<Int>, noisy: Bool = false) -> DirtyRect {
            let r = DirtyRect(x: cols.lowerBound * 64, y: 256, width: cols.count * 64, height: 64)
            if noisy {
                frame.fillRect(x: r.x, y: r.y, w: r.width, h: r.height, &rng)
            } else {
                let v = UInt8(truncatingIfNeeded: rng.next())
                frame.bytes.withUnsafeMutableBytes { buf in
                    for row in r.y..<(r.y + r.height) {
                        for col in r.x..<(r.x + r.width) {
                            for c in 0..<4 { buf[(row * 512 + col) * 4 + c] = v }
                        }
                    }
                }
            }
            return r
        }

        /// The datagrams sent since `from`, by batch seq.
        func seqs(from: Int) -> [UInt32] {
            Array(Set(capture.sentDatagrams[from...].compactMap { header(of: $0)?.frameSeq })).sorted()
        }
    }

    /// INV-4 with the express slot: a keystroke under two open batches goes at once, as one
    /// express batch newer than both; a second while it's open waits (carried, then sent when a
    /// slot frees); the regular gate never opens a third; behind a pacer backlog nothing goes.
    @Test func INV_4_expressSlotNeverQueues() {
        let rig = Rig(on: true, seed: 10_501)
        rig.openTwoBatches()
        #expect(rig.host.openBatchCount == 2)
        let sent = rig.capture.sentDatagrams.count
        let dropped = rig.host.stats.batchesDropped
        let regularSeqs = rig.seqs(from: 0)
        rig.encode([rig.type(2...3)])
        #expect(rig.host.stats.batchesDropped == dropped + 1, "still an INV-4 skip for the regular path")
        #expect(rig.host.stats.expressBatches == 1 && rig.host.stats.expressTiles == 2)
        #expect(rig.host.openBatchCount == 3 && rig.host.regularOpenBatchCount == 2)
        let express = rig.seqs(from: sent)
        #expect(express.count == 1)
        guard let expressSeq = express.first else { return }
        #expect(regularSeqs.allSatisfy { Serial.newer(expressSeq, than: $0) }, "strictly newer than every open batch (INV-2)")
        for idx in [34, 35] { #expect(rig.host.inflight(forTile: idx).seq == expressSeq, "INV-9: its one slot") }

        // One express batch at a time: the next keystroke waits, and its damage is carried.
        let afterFirst = rig.capture.sentDatagrams.count
        let r2 = rig.type(5...5)
        rig.encode([r2])
        #expect(rig.capture.sentDatagrams.count == afterFirst && rig.host.stats.expressBatches == 1)
        rig.ackAll()
        rig.encode([])
        #expect(rig.host.inflight(forTile: 37).seq != 0, "the carried keystroke went once a slot freed")

        // Behind a pacer backlog nothing goes, express or not (never queue).
        rig.ackAll()
        rig.openTwoBatches()
        #expect(rig.host.regularOpenBatchCount == 2 && rig.host.stats.expressBatches == 1)
        rig.capture.queued = 10_000_000
        let backed = rig.capture.sentDatagrams.count
        rig.encode([rig.type(6...6)])
        #expect(rig.capture.sentDatagrams.count == backed && rig.host.stats.expressBatches == 1)
    }

    /// More than 8 tiles, a tile with a send in flight, or a coded size past 24 KB: nothing goes
    /// express (the tick waits as before). Off: never.
    @Test func onlyAFewFreshTilesWithNothingInFlightGoExpress() {
        let big = Rig(on: true, seed: 10_502)
        big.openTwoBatches()
        big.encode([big.type(0...7), DirtyRect(x: 0, y: 320, width: 64, height: 64)]) // 9 tiles
        #expect(big.host.stats.expressBatches == 0, "9 tiles: not a keystroke")

        let inflight = Rig(on: true, seed: 10_503)
        inflight.openTwoBatches()
        inflight.frame.fillRect(x: 0, y: 0, w: 64, h: 64, &inflight.rng) // tile 0 again, its send unACKed
        inflight.encode([DirtyRect(x: 0, y: 0, width: 64, height: 64)])
        #expect(inflight.host.stats.expressBatches == 0, "INV-9: a tile in flight isn't sent again by express")

        let noisy = Rig(on: true, seed: 10_504)
        noisy.openTwoBatches()
        noisy.encode([noisy.type(0...3, noisy: true)]) // 4 random tiles: ~64 KB coded
        #expect(noisy.host.stats.expressBatches == 0, "over 24 KB coded")

        let off = Rig(on: false, seed: 10_505)
        off.openTwoBatches()
        let sent = off.capture.sentDatagrams.count
        off.encode([off.type(2...2)])
        #expect(off.capture.sentDatagrams.count == sent && off.host.stats.expressBatches == 0)
    }

    /// The packed batch, headers and all, against the governor's tokens and the link's time at its
    /// rate (≤ 20 ms): 24 KB goes on Wi-Fi or a LAN, not on a 2 Mbit/s (or 0.3) cellular link,
    /// where a keystroke's few hundred bytes still go.
    @Test func expressFitsTheTokensAndTwentyMillisecondsOfTheLink() {
        let burst = 24 * 1024 + 200
        #expect(HostEngine.expressFits(packedBytes: burst, tokens: 1 << 20, rate: 8_400_000), "a LAN: 3 ms")
        #expect(HostEngine.expressFits(packedBytes: burst, tokens: 1 << 20, rate: 3_000_000), "Wi-Fi at 24 Mbit/s: 8 ms")
        #expect(!HostEngine.expressFits(packedBytes: burst, tokens: 1 << 20, rate: 250_000), "2 Mbit/s: 100 ms")
        #expect(!HostEngine.expressFits(packedBytes: burst, tokens: 1 << 20, rate: 37_500), "0.3 Mbit/s: 660 ms")
        #expect(HostEngine.expressFits(packedBytes: 600, tokens: 1 << 20, rate: 37_500), "a keystroke: 16 ms")
        #expect(HostEngine.expressFits(packedBytes: 5_000, tokens: 5_000, rate: 8_400_000))
        #expect(!HostEngine.expressFits(packedBytes: 5_001, tokens: 5_000, rate: 8_400_000), "over the tokens")
        #expect(!HostEngine.expressFits(packedBytes: 100, tokens: 1 << 20, rate: 0))
    }

    /// Through the engine: one noisy tile (~16 KB packed) goes express on the fast link, and not
    /// with the tile path capped at 2 Mbit/s (its tokens plenty): nothing marked in flight, the
    /// tick waits as before; a flat keystroke there still goes.
    @Test func aBurstTooLongForTheLinkDoesntGoExpress() {
        for capped in [false, true] {
            let rig = Rig(on: true, seed: capped ? 10_508 : 10_507)
            if capped { rig.host.rateLimit = .capped(bytesPerSecond: 250_000) }
            rig.openTwoBatches()
            let sent = rig.capture.sentDatagrams.count
            let noisy = rig.type(3...3, noisy: true)
            rig.encode([noisy])
            let idx = 4 * 8 + 3
            if capped {
                #expect(rig.host.stats.expressBatches == 0 && rig.host.stats.expressRefusedQueue == 1,
                        "100 ms of a 2 Mbit/s link: not express")
                #expect(rig.host.inflight(forTile: idx).seq == 0, "nothing marked in flight")
                #expect(rig.capture.sentDatagrams.count == sent)
                rig.encode([rig.type(5...5)]) // a flat tile: a few hundred bytes
                #expect(rig.host.stats.expressBatches == 1, "a keystroke still goes")
            } else {
                #expect(rig.host.stats.expressBatches == 1 && rig.host.inflight(forTile: idx).seq != 0, "a LAN: express")
            }
        }
    }

    /// An express batch lost: it times out, its tiles go cold and the next tick that runs repaints
    /// them (absolute, newer); the pace controller, the governor's loss cuts and its path samples
    /// never see it. ACKed, it commits as any batch.
    @Test func aLostExpressBatchRepaintsColdAndNothingReadsIt() {
        let rig = Rig(on: true, seed: 10_506)
        rig.openTwoBatches()
        let regular = rig.capture.sentDatagrams
        let sent = regular.count
        // A small change: a 64×64 tile of two flat halves (codes to a few bytes).
        let r = DirtyRect(x: 128, y: 256, width: 64, height: 64)
        rig.frame.bytes.withUnsafeMutableBytes { buf in
            for row in 256..<320 { for col in 128..<192 { for c in 0..<4 { buf[(row * 512 + col) * 4 + c] = col < 160 ? 10 : 200 } } }
        }
        rig.encode([r])
        #expect(rig.host.stats.expressBatches == 1)
        guard let expressSeq = rig.seqs(from: sent).first else { return }
        let (paceStalls, paceCuts, lossCuts) = (rig.host.stats.paceStalls, rig.host.stats.paceDecreases,
                                                rig.host.stats.governorLossCuts)
        // The regular batches are ACKed; the express one is lost.
        for ack in fullAcks(for: regular) { rig.host.handleControl(ack, nowUS: rig.now) }
        rig.capture.sentDatagrams.removeAll()
        rig.now += 2 * rig.host.timeoutUS(serializationUS: 0) + 100_000
        rig.encode([]) // resolves the timeout first, then the tick repaints
        #expect(rig.host.stats.expressTimeouts == 1)
        #expect(rig.host.stats.paceStalls == paceStalls && rig.host.stats.paceDecreases == paceCuts,
                "the pace controller never reads it")
        #expect(rig.host.stats.governorLossCuts == lossCuts)
        let idx = 4 * 8 + 2
        let resent = rig.host.inflight(forTile: idx)
        #expect(resent.seq != 0 && Serial.newer(resent.seq, than: expressSeq), "repainted cold, newer (INV-5)")
        rig.ackAll()
        #expect(rig.host.ackedHash(forTile: idx) == resent.hash)

        // ACKed, an express batch commits its tiles.
        rig.openTwoBatches()
        let before = rig.capture.sentDatagrams.count
        rig.frame.bytes.withUnsafeMutableBytes { buf in
            for row in 256..<320 { for col in 128..<192 { for c in 0..<4 { buf[(row * 512 + col) * 4 + c] = col < 150 ? 30 : 220 } } }
        }
        rig.encode([r])
        #expect(rig.host.stats.expressBatches == 2)
        let express = Array(rig.capture.sentDatagrams[before...])
        for ack in fullAcks(for: express) { rig.host.handleControl(ack, nowUS: rig.now) }
        #expect(rig.host.inflight(forTile: idx).seq == 0 && rig.host.ackedHash(forTile: idx) != 0)
        #expect(rig.host.openBatchCount == 2, "the express slot is free again")
    }
}
