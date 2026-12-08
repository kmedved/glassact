// replay --mode loop, --quic-sender: a lossy path (--loss, --burst-loss, --loss-dir) and the
// Viewer → Host direction's own shape (--uplink-mbit / --uplink-kbit, --uplink-buffer-ms,
// --uplink-latency). QUICSenderLink applies them; without these flags it runs as before.
import Foundation

/// `--loss <pct>` and `--burst-loss <pct>[@<len>]`: what a lossy path loses on top of what a full
/// bottleneck drops. Every packet that got through the bottleneck (or, Viewer → Host, onto the
/// path) draws, each direction from its own seeded streams, so neither direction's losses move
/// the other's, nor `--drop`'s, `--dup`'s, `--reorder`'s, `--latency`'s or power save's draws.
/// With both flags a packet either one loses is lost (both draw on every packet, so each keeps
/// its own sequence).
struct PathLoss: Equatable {
    enum Direction: String { case both, down, up }

    /// `--loss`: each packet lost on its own, parts per million.
    let randomPPM: Int
    /// `--burst-loss`: the long-run loss rate (ppm; 0: none) and the mean burst length (packets).
    let burstPPM: Int
    let burstMeanLength: Double
    let direction: Direction

    /// `--burst-loss` without `@<len>`.
    static let defaultBurstLength = 4.0

    /// nil when neither `--loss` nor `--burst-loss` is given.
    static func make(loss: String?, burst: String?, direction: String?) throws -> PathLoss? {
        guard loss != nil || burst != nil else { return nil }
        let random = try loss.map { try percentPPM($0[...], flag: "--loss") } ?? 0
        var burstPPM = 0, length = defaultBurstLength
        if let burst {
            let parts = burst.split(separator: "@", omittingEmptySubsequences: false)
            guard parts.count <= 2 else { throw BenchError("--burst-loss: '\(burst)' isn't <pct>[@<mean burst length>] (e.g. 3@4)") }
            burstPPM = try percentPPM(parts[0], flag: "--burst-loss")
            if parts.count == 2 {
                guard let l = Double(parts[1]), l.isFinite, l >= 1, l <= 10_000 else {
                    throw BenchError("--burst-loss: the mean burst length '\(parts[1])' isn't a number of packets in 1...10000")
                }
                length = l
            }
            // (at most 50 % in bursts of at least 1: the chain's g = p·r / (1 − p) is at most 1)
        }
        guard let dir = Direction(rawValue: direction ?? "both") else {
            throw BenchError("--loss-dir: both, down or up")
        }
        return PathLoss(randomPPM: random, burstPPM: burstPPM, burstMeanLength: length, direction: dir)
    }

    /// A percent ("1", "0.5", "2.25") as parts per million, in (0, 50] %.
    static func percentPPM(_ text: Substring, flag: String) throws -> Int {
        guard let pct = Double(text.trimmingCharacters(in: .whitespaces)), pct.isFinite, pct > 0, pct <= 50 else {
            throw BenchError("\(flag): '\(text)' isn't a loss rate in percent, over 0 and at most 50 (e.g. 1 or 0.5)")
        }
        let ppm = Int((pct * 10_000).rounded())
        guard ppm >= 1 else { throw BenchError("\(flag): '\(text)' is under 0.0001 %") }
        return ppm
    }

    static func formatted(_ x: Double) -> String { String(format: "%g", x) }

    var losesDown: Bool { direction != .up }
    var losesUp: Bool { direction != .down }

    /// One direction's draws; `salt` keeps the directions' streams apart.
    func draws(seed: UInt64, salt: UInt64) -> LossDraws {
        LossDraws(randomPPM: randomPPM, burstPPM: burstPPM, burstMeanLength: burstMeanLength, seed: seed ^ salt)
    }

    var summary: String {
        var parts: [String] = []
        if randomPPM > 0 { parts.append("--loss \(Self.formatted(Double(randomPPM) / 10_000)) %") }
        if burstPPM > 0 {
            parts.append("--burst-loss \(Self.formatted(Double(burstPPM) / 10_000)) % in bursts of mean \(Self.formatted(burstMeanLength))")
        }
        let way = switch direction {
        case .both: "both ways"
        case .down: "host → viewer only"
        case .up: "viewer → host only"
        }
        return parts.joined(separator: " · ") + " · " + way
    }
}

/// The simple Gilbert model: the Gilbert–Elliott two-state chain with no loss in Good and every
/// packet lost in Bad, stepped once per packet (the step first, then the packet's fate). From
/// Bad it returns to Good with r = 1 / L, so a burst (a run of losses) is geometric with mean L
/// packets; from Good it enters Bad with g = p·r / (1 − p), so the long-run share of packets
/// lost, g / (g + r), is p. It starts in Good. Seeded: the same seed loses the same packets.
struct GilbertElliott {
    let enterBad: Double
    let leaveBad: Double
    private(set) var bad = false
    private var rng: BenchRNG

    init(lossPPM: Int, meanBurstLength: Double, seed: UInt64) {
        let p = Double(lossPPM) / 1e6
        leaveBad = 1 / meanBurstLength
        enterBad = min(p * leaveBad / (1 - p), 1)
        rng = BenchRNG(seed: seed)
    }

    /// The next packet: true if lost.
    mutating func lose() -> Bool {
        let u = unit(&rng)
        if bad {
            if u < leaveBad { bad = false }
        } else if u < enterBad {
            bad = true
        }
        return bad
    }
}

/// A uniform draw in [0, 1) (53 bits).
func unit(_ rng: inout BenchRNG) -> Double {
    Double(rng.next() >> 11) * 0x1.0p-53
}

/// One direction's loss: `--loss`'s independent draws and `--burst-loss`'s chain, and what they
/// lost.
struct LossDraws {
    private let random: Double
    private var randomRNG: BenchRNG
    private var burst: GilbertElliott?
    /// Packets drawn for, packets lost, and runs of consecutive losses.
    private(set) var packets = 0, lost = 0, runs = 0
    private var lastLost = false

    init(randomPPM: Int, burstPPM: Int, burstMeanLength: Double, seed: UInt64) {
        random = Double(randomPPM) / 1e6
        randomRNG = BenchRNG(seed: seed ^ 0x5241_4E44_4C4F_5353)
        burst = burstPPM > 0 ? GilbertElliott(lossPPM: burstPPM, meanBurstLength: burstMeanLength,
                                              seed: seed ^ 0x4255_5253_544C_4F53) : nil
    }

    /// The next packet: true if the path loses it.
    mutating func lose() -> Bool {
        var lost = false
        if random > 0 && unit(&randomRNG) < random { lost = true }
        if burst?.lose() == true { lost = true }
        packets += 1
        if lost {
            self.lost += 1
            if !lastLost { runs += 1 }
        }
        lastLost = lost
        return lost
    }

    /// "lost n of m (x %; r runs, mean k)".
    func summary(of what: String) -> String {
        "lost \(lost) of \(packets) \(what) " + String(format: "(%.2f %%", packets == 0 ? 0 : 100 * Double(lost) / Double(packets))
            + (runs == 0 ? ")" : String(format: "; %d runs, mean %.1f)", runs, Double(lost) / Double(runs)))
    }
}

/// `--uplink-mbit` / `--uplink-kbit`, `--uplink-buffer-ms`, `--uplink-latency`: the Viewer → Host
/// direction (ACKs and the Viewer's control). Without these flags it has no bottleneck and
/// crosses at `--latency`'s midpoint.
struct Uplink: Equatable {
    /// The bottleneck's rate (bytes/s; nil: none) and buffer (bytes).
    var bytesPerSecond: Int?
    var bufferBytes = 0
    /// Each packet's one-way latency, drawn lo-hi (µs) and kept in order; nil: `--latency`'s
    /// midpoint, fixed.
    var latencyUS: Span?

    struct Span: Equatable {
        let lo: UInt64, hi: UInt64
    }

    /// What one modeled ACK costs the uplink: rust/quic acknowledges every 2nd packet
    /// (`ACK_EVERY`) with a ~64 B ACK-only packet (IP, UDP, a short header, the ACK frame and the
    /// AEAD tag), and the model acknowledges each packet on its own.
    static let ackBytesPerPacket = 32
}
