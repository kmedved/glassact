// replay --mode loop: the tile bytes the Host sends right after a video region dissolves.

/// A dissolve hands its region back to lossless tiles, and the repaint goes out as a flood of
/// datagrams (live on an iPhone hotspot, Wave 10: 1,371–2,026 tiles a dissolve, SRTT to 360 ms).
/// This measures it: per dissolve, the tile bytes (and tiles) the Host handed its transport in
/// the 1 s that followed; the largest is the run's burst. Counted from the look before the one
/// that saw the dissolve, so a repaint sent in the dissolving tick is in it. The rig looks once a
/// virtual millisecond (`observe`); a window the run ends inside closes at the end (`finish`).
/// The settle as a user sees it, from motion stopping to exact, is `SettleEpisodes`; this line
/// stays for the summaries that compare it.
struct DissolveBursts {
    static let windowUS: UInt64 = 1_000_000

    private var last: (dissolved: Int, tileBytes: Int, tiles: Int, atUS: UInt64) = (0, 0, 0, 0)
    private var open: [(atUS: UInt64, tileBytes: Int, tiles: Int)] = []
    private(set) var dissolves = 0
    /// Per window closed, in order: tile bytes and tiles in it.
    private(set) var bursts: [(bytes: Int, tiles: Int)] = []

    mutating func observe(nowUS: UInt64, dissolved: Int, tileBytes: Int, tiles: Int) {
        if dissolved > last.dissolved {
            dissolves += dissolved - last.dissolved
            open.append((last.atUS, last.tileBytes, last.tiles))
        }
        while let w = open.first, nowUS >= w.atUS + Self.windowUS {
            bursts.append((tileBytes - w.tileBytes, tiles - w.tiles))
            open.removeFirst()
        }
        last = (dissolved, tileBytes, tiles, nowUS)
    }

    /// Closes the windows still open, at the last look.
    mutating func finish() {
        for w in open { bursts.append((last.tileBytes - w.tileBytes, last.tiles - w.tiles)) }
        open = []
    }

    /// The largest window by bytes (nil: no dissolve).
    var largest: (bytes: Int, tiles: Int)? { bursts.max { $0.bytes < $1.bytes } }

    var summary: String {
        guard let top = largest else { return "  dissolve bursts: 0 dissolves" }
        let sorted = bursts.map(\.bytes).sorted()
        return "  dissolve bursts: \(dissolves) dissolves; tile bytes sent in the 1 s after one: max \(formatBytes(top.bytes)) "
            + "(\(top.tiles) tiles) p50 \(formatBytes(sorted[sorted.count / 2]))"
    }
}
