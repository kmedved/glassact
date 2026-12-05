import GlassActTransport

/// Adaptive datagram pace (host side). The transport's pacer spreads each
/// batch onto the wire at `rate`; this picks the rate from how large batches
/// actually fared, read off the viewer's ACK bitmaps, above a floor coupled
/// to the tile governor's average rate (§4.9):
///
/// - Floor: `governorFloorMultiple` (2) × the governor's rate, capped at the
///   old fixed `lanFloor` (10 MB/s), and never under `minRate`. The pace
///   shapes bursts and must never become the sustained bottleneck itself;
///   2× also leaves the governor's slow start (×2 a step) a pace to grow
///   into. A fixed 10 MB/s floor was 5× a 15 Mbit/s phone hotspot: the loss
///   controller could never bring the pace down to it, and every burst
///   overflowed the hotspot's ~128 KB buffer (BENCHMARKS 'WAN pacing: a
///   burst that scales with the pace'). Capped at 10 MB/s, a LAN's floor is
///   what it was.
/// - The floor follows the governor (`follow`), but `rate` never depends on
///   it otherwise: the governor's ceiling (`HostEngine`, `rate`) is at least
///   twice it below 5 MB/s and binds only where it did before, on a LAN
///   whose receive buffer is the limit. (Pacing at a multiple of the
///   governor instead, from the first batch, measured no fewer drops on the
///   hotspot rig and slowed a LAN's slow start: rejected, BENCHMARKS.)
///
/// Why loss, not delay: the failure being avoided is a receive buffer (the
/// viewer's UDP socket, or a bottleneck queue) overflowing during a burst.
/// That shows up as a *massive* loss fraction in exactly the batches that
/// were paced (50–80 % measured), while path noise is a few percent. Delay
/// is already the governor's signal for the average rate.
///
/// - More than `decreaseLossFraction` lost: the receiver drained roughly
///   `pace × (1 − lost)` of what was sent at that pace, so move toward that
///   (with headroom), at most halving per event — one catastrophic batch (a
///   Wi-Fi stall) must not crater the rate.
/// - At most `cleanLossFraction` lost, on a batch of at least
///   `probeMinBytes(pace:)` (~42 ms of the pace, at most 2 MB): probe upward
///   by 1/16 of the pace it went at. A smaller clean batch proves nothing —
///   it fits the receive buffer at any pace (measured: clean ~300 KB batches
///   would walk a 50 MB/s pace to the ceiling in one round, and the next
///   full-screen burst pays for it). A fixed 2 MB was more than a WAN batch
///   ever is (the governor's bucket is 0.25 s of its rate), so a cut there
///   could never be won back.
/// - In between: hold. Random loss in this band says nothing about pacing.
///
/// Unconfirmed isn't lost, though: a Wi-Fi stall (a 6 GHz LAN went silent
/// for 0.4–1.6 s at a time, 2026-12-05) resolves a batch by timeout with
/// 50–80 % of it unconfirmed while nothing was dropped, and stall after
/// stall ratcheted the pace from 50 MB/s to its floor, which under the
/// stack's pacer is the whole connection's ceiling, video's too. Where the
/// transport's stack counts the packets it declared lost (`stackLost`: how
/// many while the batch was out; nil: no stack, as before), only the
/// unconfirmed datagrams it corroborates count (`corroboratedLoss`); a
/// receive buffer or a bottleneck that overflows drops packets the stack
/// finds lost within a round trip or two, before the batch times out. A
/// batch with more than `decreaseLossFraction` unconfirmed but no more than
/// that corroborated is a stall: it holds (`stalls`), neither cutting nor
/// probing.
///
/// Only batches that were actually paced count (larger than the pacer's
/// instant burst at their pace, enough datagrams for a fraction to mean
/// something), and only batches sent since `rate` last moved (`generation`):
/// batches already in flight when it changed describe the old rate and would
/// otherwise apply the same correction twice.
public struct PaceController: Sendable {
    public static let initialRate = DatagramPacing.bytesPerSecond
    public static let minRate = DatagramPacing.minBytesPerSecond
    /// The governor-coupled floor stops here: above the governor's boosted
    /// average (8.4 MB/s), the old fixed floor, so a LAN works as before.
    public static let lanFloor = 10_000_000
    public static let governorFloorMultiple = 2
    /// ~Gigabit wire speed; beyond it the link, not the pacer, is the limit.
    public static let maxRate = 120_000_000
    public static let minDatagrams = 64
    public static let decreaseLossFraction = 0.10
    public static let cleanLossFraction = 0.02
    /// ~2.6× macOS's default UDP receive buffer (786,896 B): the probe
    /// threshold at the starting pace and above; below it, the same ~42 ms
    /// of the pace (`probeMinBytes(pace:)`).
    public static let probeMinBytes = 2 << 20

    /// The loss controller's rate (bytes/s); the transport paces at
    /// `pace(governorRate:)`.
    public private(set) var rate = PaceController.initialRate
    /// Bumped whenever the loss controller moves `rate`.
    public private(set) var generation = 0
    public private(set) var decreases = 0
    public private(set) var increases = 0
    /// Batches held as a stall: mostly unconfirmed, the stack's loss count
    /// short of `decreaseLossFraction`.
    public private(set) var stalls = 0

    public init() {}

    /// The lowest `rate` may go with the governor at `governorRate`.
    public static func floor(governorRate: Int) -> Int {
        max(minRate, min(governorFloorMultiple * max(governorRate, 0), lanFloor))
    }

    /// The transport's pace with the governor at `governorRate`: `rate`,
    /// kept to its floor.
    public func pace(governorRate: Int) -> Int {
        max(Self.floor(governorRate: governorRate), rate)
    }

    /// A batch of at least this many bytes, clean at `pace`, probes up.
    public static func probeMinBytes(pace: Int) -> Int {
        min(probeMinBytes, min(max(pace, 0), 1 << 40) * probeMinBytes / initialRate)
    }

    /// The governor's rate moved: `rate` keeps to its floor. (Not a loss
    /// decision: `generation` holds.)
    public mutating func follow(governorRate: Int) {
        rate = max(rate, Self.floor(governorRate: governorRate))
    }

    /// Of a batch's `lost` unconfirmed datagrams, those the stack's own loss
    /// count corroborates: no more than it declared lost while the batch was
    /// out (`stackLost`; nil: the transport can't tell, so all of them).
    public static func corroboratedLoss(unconfirmed lost: Int, stackLost: Int?) -> Int {
        let lost = max(lost, 0)
        guard let stackLost else { return lost }
        return min(lost, max(stackLost, 0))
    }

    /// A batch resolved (fully ACKed, or timed out with `lost` datagrams
    /// unconfirmed). `generation`: the controller's when it was sent;
    /// `pacedAt`: the pace it left at; `stackLost`: packets the transport's
    /// stack declared lost while it was out (nil: it can't say). Returns true
    /// if `rate` changed.
    @discardableResult
    public mutating func observe(generation sent: Int, pacedAt: Int, datagrams: Int, bytes: Int, lost: Int,
                                 stackLost: Int? = nil, governorRate: Int) -> Bool {
        guard sent == generation, pacedAt > 0, datagrams >= Self.minDatagrams,
              bytes > DatagramPacing.burstBytes(bytesPerSecond: pacedAt) else { return false }
        let unconfirmed = min(max(lost, 0), datagrams)
        let unconfirmedFraction = Double(unconfirmed) / Double(datagrams)
        let lossFraction = Double(Self.corroboratedLoss(unconfirmed: unconfirmed, stackLost: stackLost))
            / Double(datagrams)
        let old = rate
        if lossFraction > Self.decreaseLossFraction {
            let factor = max(0.5, (1 - lossFraction) * 0.9)
            rate = max(Self.floor(governorRate: governorRate), min(rate, Int(Double(pacedAt) * factor)))
            if rate != old { decreases += 1 }
        } else if unconfirmedFraction > Self.decreaseLossFraction {
            stalls += 1 // late, not lost: says nothing about the pace
        } else if unconfirmedFraction <= Self.cleanLossFraction && bytes >= Self.probeMinBytes(pace: pacedAt) {
            rate = max(rate, min(Self.maxRate, pacedAt + pacedAt / 16))
            if rate != old { increases += 1 }
        }
        if rate != old { generation &+= 1 }
        return rate != old
    }
}
