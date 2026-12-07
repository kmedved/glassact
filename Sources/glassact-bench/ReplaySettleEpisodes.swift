// replay --mode loop: each settle, from the moment the screen stops changing until the Viewer
// shows it exactly, and what it cost on the link.
import Foundation

/// A settle episode is one of the loop's still periods (`driveStill`: the trace's screen holds
/// for at least 500 ms), or the settle after the trace's last frame. It runs from the moment
/// motion stops (the last capture fed) until the Viewer shows the Host's frame exactly (canvas
/// byte-identical, no video over it: the loop's `viewerExact`, looked at every 50 ms, which is
/// also how it times "time to exact"), or until the period ends without that (the next capture,
/// or the settle's end). Over that span it records:
///
/// - the background repair the Host sent: tile-record bytes (its datagrams: repaints, handoffs,
///   re-sharpens, re-sends of what was lost) and striped keyframes (lossless, on the video
///   stream), with no video frames;
/// - the bottleneck's queue delay, sampled each virtual millisecond (p95 and max; none without a
///   bottleneck);
/// - the time to exact.
///
/// Each episode prints on a line of its own, and one line gives the worst of each over the run
/// (`lines`). This replaced the dissolve burst's 1 s window as the settle measure; that line still
/// prints, for older summaries.
struct SettleEpisodes {
    /// The Host's counters an episode takes differences of.
    struct Counters: Equatable {
        var tileBytes = 0, tiles = 0, keyframeBytes = 0
    }

    struct Episode: Equatable {
        /// From 1, in order.
        let number: Int
        /// When motion stopped (virtual µs, the link's clock).
        let startUS: UInt64
        /// The settle after the trace's last frame.
        let afterLastFrame: Bool
        /// Start to exact, or to the period's end without it.
        var spanUS: UInt64 = 0
        /// Time to exact (nil: not exact within the episode).
        var exactUS: UInt64?
        var tileBytes = 0, tiles = 0, keyframeBytes = 0
        /// The bottleneck's queue delay over the span (nil: no bottleneck).
        var queueP95US: UInt64?, queueMaxUS: UInt64?

        /// Tile records and striped keyframes: everything the Host sent but video.
        var repairBytes: Int { tileBytes + keyframeBytes }
    }

    private(set) var episodes: [Episode] = []
    private var open: (episode: Episode, at: Counters)?
    private var queueUS: [UInt64] = []

    var isOpen: Bool { open != nil }

    /// Motion stopped at `startUS`; `counters` are the Host's then, and `queueUS` the bottleneck's
    /// queue delay (nil: no bottleneck).
    mutating func begin(startUS: UInt64, counters: Counters, queueUS: UInt64?, afterLastFrame: Bool) {
        open = (Episode(number: episodes.count + 1, startUS: startUS, afterLastFrame: afterLastFrame), counters)
        self.queueUS.removeAll(keepingCapacity: true)
        if let queueUS { self.queueUS.append(queueUS) }
    }

    /// The bottleneck's queue delay now (the loop calls it every virtual millisecond).
    mutating func sample(queueUS: UInt64) {
        if open != nil { self.queueUS.append(queueUS) }
    }

    /// Closes the open episode at `nowUS` (none open: nothing): exact then, or not within it.
    mutating func end(nowUS: UInt64, counters: Counters, exact: Bool) {
        guard let (start, at) = open else { return }
        var e = start
        e.spanUS = nowUS > e.startUS ? nowUS - e.startUS : 0
        e.exactUS = exact ? e.spanUS : nil
        e.tileBytes = counters.tileBytes - at.tileBytes
        e.tiles = counters.tiles - at.tiles
        e.keyframeBytes = counters.keyframeBytes - at.keyframeBytes
        if !queueUS.isEmpty {
            let sorted = queueUS.sorted()
            e.queueP95US = sorted[min(sorted.count - 1, sorted.count * 95 / 100)]
            e.queueMaxUS = sorted.last
        }
        episodes.append(e)
        open = nil
        queueUS.removeAll(keepingCapacity: true)
    }

    /// The episode with the largest value (the first of equals; nil: no episode has one).
    private func worst(_ value: (Episode) -> UInt64?) -> (value: UInt64, number: Int)? {
        var best: (value: UInt64, number: Int)?
        for e in episodes {
            guard let v = value(e) else { continue }
            if best.map({ v > $0.value }) ?? true { best = (v, e.number) }
        }
        return best
    }

    /// The run's line, then one per episode:
    ///
    ///     settle (motion stops → exact): <n> episodes, <x> exact, <y> never · worst repair <B> B (#<k>) · worst queue p95 <ms> ms (#<k>) · worst queue max <ms> ms (#<k>) · worst exact <ms> ms (#<k>)
    ///     settle #<k>[ (after the last frame)] at <s> s: repair <B> B (tiles <B> B, <n> tiles; keyframes <B> B) · queue p95 <ms> ms max <ms> ms · exact <ms> ms
    ///
    /// A worst with no value reads `-` (queue: no bottleneck; exact: none was); an episode not
    /// exact within it reads `exact never (over <ms> ms)`, its queue `queue -` without a
    /// bottleneck. Bytes are exact counts; times whole milliseconds, rounded down.
    var lines: [String] {
        let exact = episodes.filter { $0.exactUS != nil }.count
        func w(_ label: String, _ value: (Episode) -> UInt64?, unit: String, scale: UInt64) -> String {
            guard let top = worst(value) else { return "worst \(label) -" }
            return "worst \(label) \(top.value / scale) \(unit) (#\(top.number))"
        }
        var out = ["  settle (motion stops → exact): \(episodes.count) episodes, \(exact) exact, \(episodes.count - exact) never · "
            + [w("repair", { UInt64($0.repairBytes) }, unit: "B", scale: 1), w("queue p95", \.queueP95US, unit: "ms", scale: 1000),
               w("queue max", \.queueMaxUS, unit: "ms", scale: 1000), w("exact", \.exactUS, unit: "ms", scale: 1000)]
            .joined(separator: " · ")]
        for e in episodes {
            let queue = e.queueP95US.map { "queue p95 \($0 / 1000) ms max \(e.queueMaxUS! / 1000) ms" } ?? "queue -"
            let exact = e.exactUS.map { "exact \($0 / 1000) ms" } ?? "exact never (over \(e.spanUS / 1000) ms)"
            out.append("  settle #\(e.number)\(e.afterLastFrame ? " (after the last frame)" : "") at "
                + String(format: "%.3f", Double(e.startUS) / 1e6) + " s: repair \(e.repairBytes) B (tiles \(e.tileBytes) B, "
                + "\(e.tiles) tiles; keyframes \(e.keyframeBytes) B) · \(queue) · \(exact)")
        }
        return out
    }
}
