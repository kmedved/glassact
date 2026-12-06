import Foundation
import Testing
@testable import GlassActCore
import GlassActTransport
import GlassActTestSupport

/// The lossless scroll lease (Wave 6B, A/B `HostEngine.losslessScrollLease`, off by default): a verified scroll
/// that explains most of the fresh damage, its residual within the tile budget, holds video formation off, so the
/// uncovered strip ships as lossless tiles and the scrolled text stays exact. Without it, the strip's ≥ 32 tiles
/// formed the full-screen region on the scroll's first tick.
@Suite struct ScrollLeaseTests {
    static let width = 2048, height = 1024 // 32×16 = 512 tiles; a 64 px scroll uncovers a 32-tile strip

    /// Compressible content (runs along each row, as text's background is) whose rows differ, so a shift is
    /// findable: row `y` of the document. (Busy content's per-tile estimate puts a 32-tile strip over the
    /// fast-link start's 33 ms budget, and the lease rightly refuses.)
    private func paint(_ h: Harness, offset: Int, width: Int = width, height: Int = height) {
        for y in 0..<height {
            let row = y + offset
            for x in 0..<width {
                let o = (y * Self.width + x) * 4
                h.frame.bytes[o] = UInt8(truncatingIfNeeded: row &* 7)
                h.frame.bytes[o + 1] = UInt8(truncatingIfNeeded: row &* 13 &+ x / 64)
                h.frame.bytes[o + 2] = UInt8(truncatingIfNeeded: (x / 256) * 30 + (row / 18) % 4 * 20)
                h.frame.bytes[o + 3] = 0xFF
            }
        }
    }

    private func settled(lease: Bool) -> (Harness, Int) {
        let h = Harness(width: Self.width, height: Self.height, video: true, fastLink: true)
        h.host.losslessScrollLease = lease
        paint(h, offset: 0)
        h.encodeFrame()
        #expect(h.settle(maxSimMS: 120_000))
        // The governor's per-tile estimate starts at 16 KB and learns a tenth a batch: 30 small batches of this
        // content bring it to what such tiles cost (as a session's own history would).
        for k in 1...30 {
            paint(h, offset: 997 * k, width: 128, height: 128)
            h.encodeFrame(dirtyRects: [DirtyRect(x: 0, y: 0, width: 128, height: 128)])
            h.run(untilUS: h.now + 40_000)
        }
        paint(h, offset: 0)
        h.encodeFrame(dirtyRects: [DirtyRect(x: 0, y: 0, width: 128, height: 128)])
        #expect(h.settle(maxSimMS: 120_000))
        for _ in 0..<2 { h.encodeFrame(dirtyRects: []); h.run(untilUS: h.now + 16_000) }
        #expect(h.host.activeVideoRegionCount == 0)
        return (h, 0)
    }

    private static let full = DirtyRect(x: 0, y: 0, width: width, height: height)

    /// One tick of the document scrolled 64 px further.
    private func scroll(_ h: Harness, _ offset: inout Int) {
        offset += 64
        paint(h, offset: offset)
        h.encodeFrame(dirtyRects: [Self.full])
        h.run(untilUS: h.now + 16_000)
    }

    @Test func aVerifiedScrollShipsLosslesslyWithoutFormingVideo() {
        var (h, offset) = settled(lease: true)
        let formed = h.host.stats.videoRegionsFormed, scrolls = h.host.stats.scrollsSent
        for _ in 0..<6 { scroll(h, &offset) }
        #expect(h.host.stats.scrollsSent == scrolls + 6, "every tick a SCROLL op")
        #expect(h.host.stats.videoRegionsFormed == formed, "the 32-tile strip never formed the region")
        #expect(h.host.stats.scrollLeasesGranted >= 6 && h.host.stats.scrollLeaseFormationsHeld >= 1)
        #expect(h.viewer.overlayVisibleTileCount == 0, "nothing on video: the text stays exact")
        #expect(h.settle(maxSimMS: 120_000))
        #expect(h.canvasMatchesFrame())
    }

    @Test func offTheSameScrollFormsVideoAsBefore() {
        var (h, offset) = settled(lease: false)
        let formed = h.host.stats.videoRegionsFormed
        scroll(h, &offset)
        #expect(h.host.stats.videoRegionsFormed == formed + 1, "the strip forms the region on the first tick")
        #expect(h.host.stats.scrollLeasesGranted == 0)
        #expect(h.settle(maxSimMS: 120_000))
        #expect(h.canvasMatchesFrame())
    }

    /// Motion no shift explains (a search that finds no scroll) ends the lease: video forms on that tick.
    @Test func aSearchThatFindsNoScrollReleasesToVideo() {
        var (h, offset) = settled(lease: true)
        for _ in 0..<2 { scroll(h, &offset) }
        #expect(h.host.scrollLeaseHolds(nowUS: h.now))
        let formed = h.host.stats.videoRegionsFormed
        var rng = SplitMix64(seed: 6401)
        h.frame.fillRect(x: 0, y: 0, w: 1024, h: 512, &rng) // 128 tiles of noise: no shift explains it
        h.encodeFrame(dirtyRects: [DirtyRect(x: 0, y: 0, width: 1024, height: 512)])
        #expect(h.host.stats.scrollLeaseReleasesMiss == 1)
        #expect(h.host.stats.videoRegionsFormed == formed + 1, "video takes the motion at once")
        #expect(h.settle(maxSimMS: 120_000))
        #expect(h.canvasMatchesFrame())
    }

    /// A scroll whose residual is too much for the tile budget (a large region changing besides) ends the lease.
    @Test func aResidualOverBudgetReleasesToVideo() {
        var (h, offset) = settled(lease: true)
        for _ in 0..<2 { scroll(h, &offset) }
        let formed = h.host.stats.videoRegionsFormed
        offset += 64
        paint(h, offset: offset)
        var rng = SplitMix64(seed: 6402)
        h.frame.fillRect(x: 0, y: 0, w: 1024, h: 640, &rng) // 160 tiles of noise besides the scroll
        h.encodeFrame(dirtyRects: [Self.full])
        #expect(h.host.stats.scrollLeaseReleasesResidual >= 1)
        #expect(!h.host.scrollLeaseHolds(nowUS: h.now))
        #expect(h.host.stats.videoRegionsFormed == formed + 1)
        #expect(h.settle(maxSimMS: 120_000))
        #expect(h.canvasMatchesFrame())
    }

    /// A SCROLL_ACK that skipped many tiles (or failed its digest) ends the lease.
    @Test func aLargeScrollRepairReleasesToVideo() {
        var (h, offset) = settled(lease: true)
        scroll(h, &offset)
        offset += 64 // one more, its SCROLL_ACK not back yet
        paint(h, offset: offset)
        h.encodeFrame(dirtyRects: [Self.full])
        #expect(h.host.scrollLeaseHolds(nowUS: h.now))
        guard let last = h.host.recentScrolls.last else {
            Issue.record("no scroll awaiting its ACK")
            return
        }
        h.host.repairAfterScrollAck(frameSeq: last.frameSeq, skipped: (100..<120).map { UInt16($0) }, digest: 0)
        #expect(h.host.stats.scrollLeaseReleasesRepair == 1)
        #expect(!h.host.scrollLeaseHolds(nowUS: h.now))
        #expect(h.settle(maxSimMS: 120_000))
        #expect(h.canvasMatchesFrame())
    }
}
