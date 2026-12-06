import Foundation
import Testing
@testable import GlassActCore
import GlassActTestSupport

/// Hot tiles (Wave 6B, `HostEngine.hotTileFastCodec`): a tile that changed 4 times in 500 ms skips VP8L and ships
/// lossless LZ4/LZBITMAP (or their DELTAs, or a REF); the sustained tile rate, not one tick's size, picks VP8L's
/// effort. Live (Diag 4, 2026-12-06): an idle desktop's animating tabs, ~1,000 tiles a second in ticks of 15–20,
/// each tick at VP8L effort 4.
@Suite struct HotTileTests {
    /// A 2×2-tile corner repainted every 16 ms with a new flat colour (VP8L wins those decisively, so the old path
    /// kept probing it), for `ticks` ticks; then the canvas settles under rects alone.
    private func animate(fastCodec: Bool, ticks: Int = 40) -> (probes: Int, bypasses: Int, exact: Bool) {
        let h = Harness(width: 640, height: 384, fastLink: true)
        h.host.hotTileFastCodec = fastCodec
        var rng = SplitMix64(seed: 6202)
        h.frame.fillRandom(&rng)
        h.encodeFrame()
        _ = h.settle()
        h.encodeFrame(dirtyRects: [])
        h.run(untilUS: h.now + 16_000)
        let corner = DirtyRect(x: 0, y: 0, width: 128, height: 128)
        var probesAfterWarmup = 0
        for tick in 0..<ticks {
            let value = UInt8(truncatingIfNeeded: 3 * tick + 11) // never repeats: no cache REFs
            for row in 0..<128 {
                for col in 0..<128 {
                    let o = (row * h.frame.width + col) * 4
                    h.frame.bytes[o] = value
                    h.frame.bytes[o + 1] = value &+ 40
                    h.frame.bytes[o + 2] = 200
                    h.frame.bytes[o + 3] = 0xFF
                }
            }
            if tick == 8 { probesAfterWarmup = h.host.stats.webpProbes }
            h.encodeFrame(dirtyRects: [corner])
            h.run(untilUS: h.now + 16_000)
        }
        let probes = h.host.stats.webpProbes - probesAfterWarmup
        for _ in 0..<60 {
            h.encodeFrame(dirtyRects: [])
            h.run(untilUS: h.now + 16_000)
        }
        return (probes, h.host.stats.hotTileBypasses, h.canvasMatchesFrame())
    }

    @Test func hotTilesSkipVP8LAndStillSettleExact() {
        let fast = animate(fastCodec: true)
        #expect(fast.probes == 0, "a hot tile was probed \(fast.probes)×")
        #expect(fast.bypasses > 100)
        #expect(fast.exact, "LZ4 is lossless: byte-exact with no VP8L re-send")
        let slow = animate(fastCodec: false) // the A/B's other arm: as before
        #expect(slow.probes > 50, "control: the old path probes every tick (\(slow.probes))")
        #expect(slow.bypasses == 0)
        #expect(slow.exact)
    }

    @Test func aTileIsHotAfterFourChangesInHalfASecond() {
        let (host, _) = makeRunningHost(width: 128, height: 128)
        #expect(!host.noteTileChange(0, nowUS: 1_000_000))
        #expect(!host.noteTileChange(0, nowUS: 1_100_000))
        #expect(!host.noteTileChange(0, nowUS: 1_200_000))
        #expect(host.noteTileChange(0, nowUS: 1_300_000), "the 4th change in 300 ms")
        #expect(host.tileIsHot(0, nowUS: 1_400_000))
        #expect(!host.tileIsHot(0, nowUS: 1_600_001), "cool once the oldest of the last 4 is 500 ms old")
        #expect(!host.noteTileChange(0, nowUS: 2_400_000), "spread out: changes 600 ms apart")
        #expect(!host.tileIsHot(1, nowUS: 1_300_000), "never changed")
    }

    @Test func theSustainedTileRatePicksTheEffort() {
        let (host, _) = makeRunningHost(width: 128, height: 128)
        #expect(host.tileEffortNow(qualifiedTiles: 15) == HostEngine.vp8lSmallTickEffort)
        host.sustainedTileRate = 1_000 // an animating desktop: 15–20 tiles a tick at 60 Hz
        #expect(host.tileEffortNow(qualifiedTiles: 15) == HostEngine.vp8lBurstEffort)
        host.hotTileFastCodec = false
        #expect(host.tileEffortNow(qualifiedTiles: 15) == HostEngine.vp8lSmallTickEffort, "the A/B's other arm")
        host.hotTileFastCodec = true
        host.vp8lEffort = 6
        #expect(host.tileEffortNow(qualifiedTiles: 15) == 6, "an override wins")
    }

    /// Typing (a few tiles a keystroke) never reaches the sustained rate: effort stays 4.
    @Test func typingKeepsTheSmallTickEffort() {
        let h = Harness(width: 640, height: 384, fastLink: true)
        var rng = SplitMix64(seed: 6203)
        h.frame.fillRandom(&rng)
        h.encodeFrame()
        _ = h.settle()
        for k in 0..<30 { // ~6 keystrokes a second, 2 tiles each
            h.frame.fillRect(x: 64 + (k % 8) * 16, y: 200, w: 12, h: 18, &rng)
            h.encodeFrame(dirtyRects: [DirtyRect(x: 64 + (k % 8) * 16, y: 200, width: 12, height: 18)])
            h.run(untilUS: h.now + 160_000)
        }
        #expect(h.host.sustainedTileRate < HostEngine.vp8lSustainedTilesPerSecond, "\(h.host.sustainedTileRate)")
        #expect(h.host.tileEffortNow(qualifiedTiles: 2) == HostEngine.vp8lSmallTickEffort)
    }
}
