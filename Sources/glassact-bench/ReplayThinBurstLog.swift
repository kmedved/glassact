// replay --mode loop, --quic-pace-burst-adaptive: whether the --quic-sender model's stack pacer
// ever took its thin-link burst, and when.
import Foundation

/// The stack pacer (`QUICSenderLink.StackPacer`) with the thin-link burst on, looked at each time
/// the model updates it. Two sides of one boundary, 11 Mbit/s (`StackPacer.thinFullRate`):
///
/// - its smallest burst (`activeMinBurst`) is thin under 16 KB, which only the thin-link rule
///   makes it, past startup, under 11 Mbit/s of the controller's rate;
/// - its pacing rate (what it meters at, under the engine's ceiling) is thin under 11 Mbit/s;
///   the ceiling can hold it there while the controller's rate, which the burst reads, isn't.
///
/// It keeps the state at the first look and each crossing of either (the first `keep`, and a
/// count), the time the burst spent thin, and the min/max of both past startup.
struct ThinBurstLog {
    struct Crossing: Equatable {
        let atUS: UInt64
        let minBurst: Int, pacingRate: Int
        let thinBurst: Bool, thinRate: Bool
    }

    static let keep = 16
    /// The first look and the first `keep - 1` crossings after it, in order.
    private(set) var crossings: [Crossing] = []
    /// Crossings of either boundary (the first look not counted).
    private(set) var crossingCount = 0
    /// Time past startup, and the part of it with the burst thin (µs; to the last look).
    private(set) var pastStartupUS: UInt64 = 0, thinBurstUS: UInt64 = 0
    /// The first look past startup.
    private(set) var leftStartupUS: UInt64?
    /// Past startup: the smallest burst's and the pacing rate's range.
    private(set) var minBurstRange: (lo: Int, hi: Int)?, pacingRateRange: (lo: Int, hi: Int)?
    private var last: (atUS: UInt64, startup: Bool, thinBurst: Bool, thinRate: Bool)?

    mutating func note(nowUS: UInt64, startup: Bool, minBurst: Int, pacingRate: Int) {
        if let l = last, nowUS > l.atUS {
            if !l.startup { pastStartupUS += nowUS - l.atUS }
            if l.thinBurst { thinBurstUS += nowUS - l.atUS }
        }
        let thinBurst = minBurst < QUICSenderLink.StackPacer.minBurst
        let thinRate = pacingRate < QUICSenderLink.StackPacer.thinFullRate
        if !startup {
            if leftStartupUS == nil { leftStartupUS = nowUS }
            minBurstRange = (min(minBurstRange?.lo ?? minBurst, minBurst), max(minBurstRange?.hi ?? minBurst, minBurst))
            pacingRateRange = (min(pacingRateRange?.lo ?? pacingRate, pacingRate), max(pacingRateRange?.hi ?? pacingRate, pacingRate))
        }
        let crossed = last.map { $0.thinBurst != thinBurst || $0.thinRate != thinRate } ?? true
        if crossed {
            if last != nil { crossingCount += 1 }
            if crossings.count < Self.keep {
                crossings.append(Crossing(atUS: nowUS, minBurst: minBurst, pacingRate: pacingRate, thinBurst: thinBurst, thinRate: thinRate))
            }
        }
        last = (nowUS, startup, thinBurst, thinRate)
    }

    /// Whether the burst was ever thin.
    var engaged: Bool { (minBurstRange?.lo ?? QUICSenderLink.StackPacer.minBurst) < QUICSenderLink.StackPacer.minBurst }

    /// One line, the times to `nowUS` (the run's end):
    ///
    ///     stack pacer thin-link burst: engaged <yes|no> · thin <s> s of <s> s past startup (left it at <s> s) · min burst <KB>–<KB> KB · pacing rate <Mbit>–<Mbit> Mbit/s past startup · <n> crossings: <s> s min burst <KB> KB <thin|fast>, rate <Mbit> Mbit/s <thin|fast> → …
    ///
    /// The list starts with the first look; `…` closes it past `keep`. Never past startup: `thin
    /// 0.0 s of 0.0 s past startup (never left it)` and `-` for both ranges.
    func summary(nowUS: UInt64) -> String {
        var past = pastStartupUS, thin = thinBurstUS
        if let l = last, nowUS > l.atUS {
            if !l.startup { past += nowUS - l.atUS }
            if l.thinBurst { thin += nowUS - l.atUS }
        }
        func kb(_ b: Int) -> String { String(format: "%.1f", Double(b) / 1024) }
        func mbit(_ r: Int) -> String { String(format: "%.2f", Double(r) * 8 / 1e6) }
        func s(_ us: UInt64) -> String { String(format: "%.1f", Double(us) / 1e6) }
        let list = crossings.map {
            "\(s($0.atUS)) s min burst \(kb($0.minBurst)) KB \($0.thinBurst ? "thin" : "fast"), "
                + "rate \(mbit($0.pacingRate)) Mbit/s \($0.thinRate ? "thin" : "fast")"
        }.joined(separator: " → ") + (crossingCount + 1 > crossings.count ? " → …" : "")
        return "  stack pacer thin-link burst: engaged \(engaged ? "yes" : "no") · thin \(s(thin)) s of \(s(past)) s past startup "
            + (leftStartupUS.map { "(left it at \(s($0)) s)" } ?? "(never left it)")
            + " · min burst " + (minBurstRange.map { "\(kb($0.lo))–\(kb($0.hi)) KB" } ?? "-")
            + " · pacing rate " + (pacingRateRange.map { "\(mbit($0.lo))–\(mbit($0.hi)) Mbit/s" } ?? "-") + " past startup"
            + " · \(crossingCount) crossings: " + list
    }
}
