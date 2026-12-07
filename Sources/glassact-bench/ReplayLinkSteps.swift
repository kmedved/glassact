// replay --mode loop, --link-steps: the bottleneck's rate over virtual time (QUICSenderLink).
import Foundation

/// `--link-steps "5@0,3@8,1.5@16,5@24"`: from each entry's virtual second on, the bottleneck
/// runs at its Mbit/s, the last holding to the end; before the first, at `--link-mbit`'s rate.
/// An entry of 0 is a blackout until the next non-zero entry: nothing reaches either side
/// meanwhile and nothing is lost (`QUICSenderLink.Stalls`, as `--stall-ms`), while the bottleneck
/// keeps the rate before it. Zeros in a row are one blackout (`0@28,0@29,5@31` is 28–31 s: as
/// two windows that touch, what the first released at 29 s would land inside the second). The
/// seconds must rise strictly. The buffer stays `--link-buffer-ms` at `--link-mbit`, in bytes, as
/// the rate steps (a cellular queue's depth is bytes, so a lower rate queues longer). Virtual time
/// (the link's clock, from the handshake), so it's deterministic: no draws.
struct LinkSteps: Equatable {
    /// Where each rate starts (µs, ascending, the first at 0) and the rate (bytes/s).
    let startsUS: [UInt64]
    let rates: [Int]
    /// The 0 entries: [start, end) in µs.
    let blackoutsUS: [Window]
    /// The entries as given, for the summary.
    let text: String

    struct Window: Equatable {
        let start: UInt64, end: UInt64
    }

    init(_ text: String, baseBytesPerSecond: Int) throws {
        let entries = try text.split(separator: ",", omittingEmptySubsequences: false).map { raw -> (us: UInt64, rate: Int) in
            let parts = raw.trimmingCharacters(in: .whitespaces).split(separator: "@", omittingEmptySubsequences: false)
            guard parts.count == 2, let mbit = Double(parts[0]), let s = Double(parts[1]),
                  mbit.isFinite, s.isFinite, mbit >= 0, s >= 0, mbit <= 10_000, s <= 86_400
            else { throw BenchError("--link-steps: '\(raw)' isn't <Mbit/s>@<s> (e.g. 1.5@16)") }
            let rate = Int((mbit * 1_000_000 / 8).rounded())
            guard mbit == 0 || rate >= 8_000 else { throw BenchError("--link-steps: \(raw): under 64 kbit/s") }
            return (UInt64((s * 1_000_000).rounded()), rate)
        }
        guard !entries.isEmpty else { throw BenchError("--link-steps: no entries") }
        let raws = text.split(separator: ",", omittingEmptySubsequences: false).map { $0.trimmingCharacters(in: .whitespaces) }
        for i in entries.indices.dropFirst() where entries[i].us <= entries[i - 1].us {
            throw BenchError("--link-steps: '\(raws[i])' must come after '\(raws[i - 1])': the seconds must rise strictly (\(text))")
        }
        guard entries.last!.rate > 0 else { throw BenchError("--link-steps: a blackout (0) needs a non-zero entry after it to end it") }
        var starts: [UInt64] = [0], rates = [baseBytesPerSecond], blackouts: [Window] = []
        for (i, e) in entries.enumerated() {
            if e.rate == 0 {
                // (zeros in a row: one blackout, from the first to the next non-zero entry)
                if i > 0 && entries[i - 1].rate == 0 { continue }
                blackouts.append(Window(start: e.us, end: entries[(i + 1)...].first { $0.rate > 0 }!.us))
            } else if e.us == 0 {
                rates[0] = e.rate
            } else {
                starts.append(e.us)
                rates.append(e.rate)
            }
        }
        startsUS = starts
        self.rates = rates
        blackoutsUS = blackouts
        self.text = text
    }

    /// The segment `t` falls in.
    private func segment(at t: UInt64) -> Int {
        var i = startsUS.count - 1
        while startsUS[i] > t { i -= 1 }
        return i
    }

    /// The rate at `t` (bytes/s).
    func rate(atUS t: UInt64) -> Int { rates[segment(at: t)] }

    /// When the bottleneck, starting on `bytes` at `startUS`, has sent them (µs; with one rate,
    /// `startUS + bytes × 10⁶ / rate`, as the fixed-rate link has it).
    func finishUS(startUS: UInt64, bytes: Int) -> UInt64 {
        var t = startUS
        var left = UInt64(max(bytes, 0)) * 1_000_000  // (rate × µs)
        var i = segment(at: t)
        while i + 1 < startsUS.count {
            let (room, huge) = (startsUS[i + 1] - t).multipliedReportingOverflow(by: UInt64(rates[i]))
            if huge || left <= room { break }
            left -= room
            t = startsUS[i + 1]
            i += 1
        }
        return t + left / UInt64(rates[i])
    }

    /// What the bottleneck sends from `fromUS` to `toUS` (bytes): the backlog when `toUS` is when
    /// it next goes idle.
    func sentBytes(fromUS: UInt64, toUS: UInt64) -> Int {
        guard toUS > fromUS else { return 0 }
        var total: UInt64 = 0
        var t = fromUS
        var i = segment(at: t)
        while t < toUS {
            let end = i + 1 < startsUS.count ? min(startsUS[i + 1], toUS) : toUS
            let (part, huge) = (end - t).multipliedReportingOverflow(by: UInt64(rates[i]))
            let (sum, over) = total.addingReportingOverflow(part)
            if huge || over { return Int.max / 2 } // (past any buffer, with room to add a packet)
            total = sum
            t = end
            i += 1
        }
        return Int(total / 1_000_000)
    }

    /// For the summary: the steps, and the blackouts.
    var summary: String {
        "link steps \(text) (Mbit/s@s)" + (blackoutsUS.isEmpty ? "" : ", blackouts "
            + blackoutsUS.map { String(format: "%.1f–%.1f s", Double($0.start) / 1e6, Double($0.end) / 1e6) }.joined(separator: ", "))
    }
}
