// replay --mode loop: event → shown (darko-display Wave 10B), the rig's click-to-pixel and typing
// latency. The replay sends no input, so an event is a capture that follows a still moment: fed at
// least `gapUS` after the frame before it, with dirty rects short of the whole screen (a keystroke,
// a menu or a dialog a click opened, a caret blink). It is shown once the Viewer presents every one
// of its tiles (up to `maxTiles`, sampled evenly) at least as new as the event: the canvas holding
// that capture's content or a later one's, with no video over it, or the overlay showing video from
// a frame captured at or after it. By the path that showed it: lossless (no tile on video), a
// region formed since the event was fed (video-form) or one already live then (video-live).
// Observation only: nothing here changes what the engines do (`--inputs` does, apart).
import Foundation
import GlassActCodec
import GlassActCore
import GlassActWire

final class ReplayEventShown {
    static let gapUS: UInt64 = 80_000
    static let maxTiles = 64
    static let maxPending = 32

    private struct Event {
        var feedUS: UInt64
        var captureUS: UInt64
        var tiles: [Int32]
        var hashes: [UInt64]
        var liveAtFeed: Bool
        var formedAtFeed: Int
    }

    private let grid: TileGrid
    private let width: Int
    private var pending: [Event] = []
    private var lastBytesIn = -1
    private(set) var lossless: [Double] = [], videoForm: [Double] = [], videoLive: [Double] = []
    private(set) var never = 0
    private(set) var events = 0

    init(width: Int, height: Int) {
        self.width = width
        grid = TileGrid(width: width, height: height)
    }

    /// A capture is fed (before its encode tick). True when it is an event.
    @discardableResult
    func noteFeed(frame: UnsafeRawBufferPointer, rects: [DirtyRect], captureUS: UInt64, nowUS: UInt64,
                  sinceLastFeedUS: UInt64, liveRegion: Bool, formed: Int) -> Bool {
        guard sinceLastFeedUS >= Self.gapUS, !rects.isEmpty else { return false }
        let full = rects.contains { $0.x <= 0 && $0.y <= 0 && $0.x + $0.width >= grid.width && $0.y + $0.height >= grid.height }
        guard !full else { return false }
        var mark = Set<Int32>()
        var tiles: [Int32] = []
        let ts = TileGrid.tileSize
        for r in rects where r.width > 0 && r.height > 0 {
            let c0 = max(0, r.x) / ts, c1 = min(grid.width - 1, r.x + r.width - 1) / ts
            let r0 = max(0, r.y) / ts, r1 = min(grid.height - 1, r.y + r.height - 1) / ts
            guard c0 <= c1 && r0 <= r1 else { continue }
            for row in r0...r1 {
                for col in c0...c1 where mark.insert(Int32(row * grid.cols + col)).inserted {
                    tiles.append(Int32(row * grid.cols + col))
                }
            }
        }
        guard !tiles.isEmpty else { return false }
        if tiles.count > Self.maxTiles {
            let all = tiles
            tiles = (0..<Self.maxTiles).map { all[$0 * all.count / Self.maxTiles] }
        }
        let hashes = tiles.map { hash(frame, Int($0)) }
        events += 1
        pending.append(Event(feedUS: nowUS, captureUS: captureUS, tiles: tiles, hashes: hashes,
                             liveAtFeed: liveRegion, formedAtFeed: formed))
        if pending.count > Self.maxPending {
            pending.removeFirst()
            never += 1
        }
        return true
    }

    private func hash(_ frame: UnsafeRawBufferPointer, _ idx: Int) -> UInt64 {
        let (x, y, tw, th) = grid.rect(of: idx)
        return XXH64.hashRows(frame: frame, bytesPerRow: width * 4, x: x, y: y, tw: tw, th: th)
    }

    /// After each step of virtual time: the pending events the Viewer now shows (`latest`: the
    /// newest capture fed).
    func check(viewer: ViewerEngine, latest: UnsafeRawBufferPointer, nowUS: UInt64, formed: Int) {
        guard !pending.isEmpty, viewer.stats.bytesIn != lastBytesIn else { return }
        lastBytesIn = viewer.stats.bytesIn
        var i = 0
        while i < pending.count {
            let e = pending[i]
            var shown = true, onVideo = false
            for (k, t) in e.tiles.enumerated() {
                let idx = Int(t)
                if viewer.tileShowsVideo(idx) {
                    guard viewer.stats.lastVideoCaptureUS >= e.captureUS else { shown = false; break }
                    onVideo = true
                    continue
                }
                let h = viewer.withCanvas { hash($0, idx) } ?? 0
                guard h == e.hashes[k] || h == hash(latest, idx) else { shown = false; break }
            }
            guard shown else {
                i += 1
                continue
            }
            let ms = Double(nowUS - e.feedUS) / 1000
            if !onVideo {
                lossless.append(ms)
            } else if !e.liveAtFeed || formed > e.formedAtFeed {
                videoForm.append(ms)
            } else {
                videoLive.append(ms)
            }
            pending.remove(at: i)
        }
    }

    func finish() {
        never += pending.count
        pending.removeAll()
    }

    private static func pct(_ v: [Double], _ p: Double) -> String {
        guard !v.isEmpty else { return "-" }
        let s = v.sorted()
        return String(format: "%.0f", s[min(s.count - 1, Int(Double(s.count) * p))])
    }

    private static func part(_ name: String, _ v: [Double]) -> String {
        "\(name) \(v.count) \(pct(v, 0.5))/\(pct(v, 0.95)) ms"
    }

    ///     event → shown: <n> events · p50 <ms> ms p95 <ms> ms · lossless <n> <p50>/<p95> ms · video-form … · video-live … · never <n>
    var summary: String {
        let all = lossless + videoForm + videoLive
        return "  event → shown (captures ≥ \(Self.gapUS / 1000) ms after the last, their tiles at least as new): "
            + "\(events) events · p50 \(Self.pct(all, 0.5)) ms p95 \(Self.pct(all, 0.95)) ms · "
            + "\(Self.part("lossless", lossless)) · \(Self.part("video-form", videoForm)) · "
            + "\(Self.part("video-live", videoLive)) · never \(never)"
    }
}
