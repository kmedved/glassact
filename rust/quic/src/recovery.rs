//! Loss detection, congestion control and pacing (RFC 9002), across all three QUIC v1 packet
//! number spaces (Initial, Handshake, Application Data). Times are microseconds on the caller's
//! clock.
//!
//! The stack paces its own 1-RTT ack-eliciting packets (`Pacer`, §7.7): a token bucket at the
//! controller's rate whose burst scales with that rate. Without it, a reliable stream (video, a
//! keyframe) left as one congestion window in microseconds, over a thin path's bottleneck buffer.
//! The application still paces its datagrams on top (DESIGN §4.9); the stack bounds what reaches
//! the wire at once whatever the application does.
//!
//! Left out: persistent congestion (§7.6) and ECN.

use crate::frame::{AckRanges, Malformed};
use std::collections::VecDeque;

pub const GRANULARITY_US: u64 = 1000;
pub const INITIAL_RTT_US: u64 = 333_000;
pub const PACKET_THRESHOLD: u64 = 3;

/// Up to this many stream/crypto pieces ride in one packet.
pub const MAX_CHUNKS: usize = 4;

/// Sentinel stream ID in `Chunk` for a space's CRYPTO stream.
pub const STREAM_CRYPTO: u64 = u64::MAX;

/// Bytes `bytes_per_s` carries in `us` µs, saturating: the product overflows u64 after a few hours
/// at loopback or LAN rates (10 GB/s × 30 min), as an idle connection's next ACK can span.
pub fn bytes_in(bytes_per_s: u64, us: u64) -> u64 {
    (bytes_per_s as u128 * us as u128 / 1_000_000).min(u64::MAX as u128) as u64
}

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum Space {
    Initial = 0,
    Handshake = 1,
    App = 2,
}

impl Space {
    pub const ALL: [Space; 3] = [Space::Initial, Space::Handshake, Space::App];
}

/// A piece of STREAM or CRYPTO data a packet carried, to resend if the packet is lost.
#[derive(Clone, Copy, Debug, Default, PartialEq, Eq)]
pub struct Chunk {
    pub stream: u64,
    pub offset: u64,
    pub len: u32,
    pub fin: bool,
}

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
enum State {
    InFlight,
    Acked,
    Lost,
}

#[derive(Clone, Copy, Debug)]
pub struct SentPacket {
    pub pn: u64,
    pub time: u64,
    pub size: u32,
    pub ack_eliciting: bool,
    /// The window was full or nearly when it was sent, so its ACK may grow the window (§7.8).
    pub cwnd_limited: bool,
    /// It went out on the controller's ACK-aggregation allowance (`Controller::above_base`): its
    /// loss counts toward the allowance's loss guard.
    pub above_base: bool,
    pub has_datagram: bool,
    /// A path MTU probe (`Connection::probe_mtu`): sent with size 0, so it's outside the window, and
    /// its loss is neither a congestion event nor a counted loss (RFC 9000 §14.4).
    pub mtu_probe: bool,
    pub has_handshake_done: bool,
    pub max_data_sent: u64,
    pub max_stream_data_sent: Option<(u64, u64)>,
    pub reset_stream_id: Option<u64>,
    pub chunks: [Chunk; MAX_CHUNKS],
    pub n_chunks: u8,
    state: State,
    // Delivery-rate sampling (draft-cheng-iccrg-delivery-rate-estimation): the connection's
    // counters when this packet was sent.
    delivered: u64,
    delivered_time: u64,
    first_sent_time: u64,
    /// The connection was application-limited when this packet was sent (§3.3).
    app_limited: bool,
    /// The ACK point (time, delivered) before the ACK-aggregation epoch in effect when it was sent
    /// began: overestimate avoidance measures its ACK rate from there.
    a0: (u64, u64),
}

impl SentPacket {
    pub fn new(pn: u64, time: u64, size: u32, ack_eliciting: bool) -> Self {
        SentPacket {
            pn,
            time,
            size,
            ack_eliciting,
            cwnd_limited: false,
            above_base: false,
            has_datagram: false,
            mtu_probe: false,
            has_handshake_done: false,
            max_data_sent: 0,
            max_stream_data_sent: None,
            reset_stream_id: None,
            chunks: [Chunk::default(); MAX_CHUNKS],
            n_chunks: 0,
            state: State::InFlight,
            delivered: 0,
            delivered_time: 0,
            first_sent_time: 0,
            app_limited: false,
            a0: (0, 0),
        }
    }

    pub fn chunks(&self) -> &[Chunk] {
        &self.chunks[..self.n_chunks as usize]
    }
}

/// A delivery-rate sample, taken once per ACK from the most recently sent packet it acknowledged.
#[derive(Clone, Copy, Debug)]
pub struct RateSample {
    pub bytes_per_s: u64,
    pub min_rtt_us: u64,
    /// The packet was sent while the window wasn't limiting: the rate may be the application's.
    pub app_limited: bool,
    /// The connection's delivered-bytes count, for counting round trips.
    pub delivered: u64,
    /// What the sampled packet saw delivered when it was sent.
    pub prior_delivered: u64,
    /// ACK aggregation: bytes the current epoch acknowledged beyond what the bandwidth estimate
    /// expected over it (BBR's `extra_acked`, QUICHE's ack height).
    pub extra_acked: u64,
}

/// A congestion controller.
pub trait Controller {
    fn window(&self) -> u64;
    fn on_acked(&mut self, now: u64, p: &SentPacket);
    /// One loss event: the largest lost packet's send time.
    fn on_congestion(&mut self, now: u64, sent_time: u64);
    /// A packet in flight was declared lost, before its loss event's `on_congestion`.
    fn on_lost(&mut self, _p: &SentPacket) {}
    fn on_rate_sample(&mut self, _now: u64, _s: &RateSample) {}
    /// The controller's state, for logs.
    fn describe(&self) -> String {
        String::new()
    }
    /// The rate to pace at, bytes/s, with `in_flight` bytes in flight, from a bandwidth estimate;
    /// `None` before there is one (or for a window-only controller), when the connection paces at
    /// RFC 9002 §7.7's N × cwnd / srtt.
    fn pacing_rate(&self, _in_flight: u64) -> Option<u64> {
        None
    }
    /// The window the connection's pacing floor (half a window per smoothed RTT) reads: `window`
    /// less any allowance for ACK aggregation, which covers ACKs held back, not a rate.
    fn pacing_window(&self) -> u64 {
        self.window()
    }
    /// A packet leaving with `in_flight` bytes in flight (itself included) goes out on an
    /// allowance for ACK aggregation, above the window the estimate alone sets (recorded as
    /// `SentPacket::above_base`).
    fn above_base(&self, _in_flight: u64) -> bool {
        false
    }
    /// Still in slow start / startup: §7.7's fallback paces at 2 × cwnd / srtt then, not 1.25 ×,
    /// so the window can double each round.
    fn in_startup(&self) -> bool {
        false
    }
    /// The bandwidth estimate, bytes/s (0 if none), for telemetry.
    fn bandwidth(&self) -> u64 {
        0
    }
}

/// NewReno (RFC 9002 §7, Appendix B).
pub struct NewReno {
    mds: u64,
    cwnd: u64,
    ssthresh: u64,
    acked: u64,
    recovery_start: Option<u64>,
}

impl NewReno {
    pub fn new(max_datagram_size: u64) -> Self {
        let mds = max_datagram_size;
        NewReno {
            mds,
            cwnd: (10 * mds).min(14720.max(2 * mds)),
            ssthresh: u64::MAX,
            acked: 0,
            recovery_start: None,
        }
    }

    fn in_recovery(&self, sent: u64) -> bool {
        self.recovery_start.is_some_and(|r| sent <= r)
    }
}

impl Controller for NewReno {
    fn window(&self) -> u64 {
        self.cwnd
    }

    fn on_acked(&mut self, _now: u64, p: &SentPacket) {
        if self.in_recovery(p.time) || !p.cwnd_limited {
            return;
        }
        if self.cwnd < self.ssthresh {
            self.cwnd += p.size as u64;
        } else {
            self.acked += p.size as u64;
            if self.acked >= self.cwnd {
                self.acked -= self.cwnd;
                self.cwnd += self.mds;
            }
        }
    }

    fn on_congestion(&mut self, now: u64, sent_time: u64) {
        if self.in_recovery(sent_time) {
            return;
        }
        self.recovery_start = Some(now);
        self.ssthresh = (self.cwnd / 2).max(2 * self.mds);
        self.cwnd = self.ssthresh;
        self.acked = 0;
    }

    fn in_startup(&self) -> bool {
        self.cwnd < self.ssthresh
    }
}

/// A window from measured delivery rate, after BBRv1's startup and its steady window, without its
/// probe cycles (README gate 2, kept after gate 3):
/// - the window grows on ACKs only while it's below `gain` × bandwidth × min RTT, so it tracks the
///   estimate instead of growing without bound;
/// - the gain is 2.89 in startup, then 2 once the rate stopped growing 25 % a round for 3
///   window-limited rounds;
/// - the bandwidth is the largest sample over the last 10 window-limited rounds: rounds where the
///   application, not the window, limited the rate don't age it, so an idle spell keeps it;
/// - loss doesn't shrink the window (BBRv1 also ignores random loss).
///
/// After startup the window also covers ACK aggregation (BBR's `extra_acked`, Wave 2c): the most
/// a round's ACKs ran ahead of the estimate, over the last 10 rounds, up to 50 ms at the estimate.
/// Without it, on a path whose round trip is mostly ACKs held back (Wi-Fi power save on both
/// radios: 8 ms minimum, 20–40 ms typical) a window of 2 × bandwidth × min RTT delivered
/// window / RTT, under the estimate, every round; the filter aged its high samples out and the
/// estimate spiralled to the 4-packet floor (0.12–0.35 MB/s on a fast LAN, BENCHMARKS Wave 2c).
/// - Above the base window the pacer sends at the estimate, not 1.25 ×, so the allowance keeps
///   the link fed through an ACK hold without building a queue; one round in `PROBE_ROUNDS`
///   probes at 1.25 ×, and every round does while the estimate grew ≥ 10 % over the last cycle.
/// - The loss guard counts only packets sent on the allowance (in flight above the base window,
///   `SentPacket::above_base`), and judges a round once it's complete: one whose loss of them
///   came to more than 10 % of what it (or the round before) resolved, and at least
///   `AGGREGATION_LOSS_PACKETS`, overfilled the path's buffer, and the allowance is off for the
///   rest of the connection.
pub struct DeliveryRate {
    mds: u64,
    cwnd: u64,
    initial: u64,
    /// The largest rate per window-limited round, for the last 10: (round, bytes/s).
    bw: [(u64, u64); 10],
    bw_round: u64,
    next_round_delivered: u64,
    delivered: u64,
    full_bw: u64,
    full_bw_rounds: u32,
    filled: bool,
    min_rtt: u64,
    /// Every round trip, application-limited or not.
    round: u64,
    /// The largest ACK-aggregation excess per round, for the last 10: (round, bytes).
    extra: [(u64, u64); 10],
    /// Bytes this round lost that went out on the allowance (`SentPacket::above_base`); all it
    /// resolved (acknowledged or lost), and all the last round did.
    round_lost: u64,
    round_resolved: u64,
    last_round_resolved: u64,
    /// A round that lost the allowance's packets turned it off.
    allowance_off: bool,
    /// Probing at 1.25 × through this round; the estimate when the current probe cycle began.
    probe_until: u64,
    cycle_bw: u64,
}

/// The window covers at least this long at the estimated rate. On loopback min RTT is 20–110 µs
/// once the stack paces (its own bursts no longer queue in the socket), while end-host scheduling
/// and ACK batching keep the effective round trip at 0.1–2 ms: a window of 2 × bw × min RTT
/// starved there (BENCHMARKS, Wave 1). No WAN path is under it. Linux's BBR has the same headroom
/// for send and ACK batching (`bbr_quantization_budget`).
pub const MIN_BDP_RTT_US: u64 = 500;

/// The ACK-aggregation allowance covers at most this long at the estimated rate. Linux's BBR allows
/// 100 ms (`bbr_extra_acked_max_us`); the jittery LAN needs ~28 ms, and on the measured cellular
/// path whatever allowance is in flight when the rate drops spills from its 128 KB buffer.
pub const MAX_AGGREGATION_US: u64 = 50_000;

/// Above the base window one round in this many probes at 1.25 × the estimate (BBR's ProbeBW
/// cycle length).
pub const PROBE_ROUNDS: u64 = 8;

/// A round turns the aggregation allowance off only if it lost at least this many packets' worth
/// sent on it, as well as 10 % of them: a buffer the allowance overfilled spills dozens (78–121 on
/// the measured cellular path), while random loss in a short round (after a stall) can pass 10 %
/// with one or two.
pub const AGGREGATION_LOSS_PACKETS: u64 = 8;

impl DeliveryRate {
    pub fn new(max_datagram_size: u64) -> Self {
        let mds = max_datagram_size;
        let initial = (10 * mds).min(14720.max(2 * mds));
        DeliveryRate {
            mds,
            cwnd: initial,
            initial,
            bw: [(0, 0); 10],
            bw_round: 0,
            next_round_delivered: 0,
            delivered: 0,
            full_bw: 0,
            full_bw_rounds: 0,
            filled: false,
            min_rtt: 0,
            round: 0,
            extra: [(0, 0); 10],
            round_lost: 0,
            round_resolved: 0,
            last_round_resolved: 0,
            allowance_off: false,
            probe_until: 0,
            cycle_bw: 0,
        }
    }

    pub fn filled(&self) -> bool {
        self.filled
    }

    pub fn max_bw(&self) -> u64 {
        self.bw
            .iter()
            .filter(|&&(r, _)| r + 10 > self.bw_round)
            .map(|&(_, b)| b)
            .max()
            .unwrap_or(0)
    }

    /// gain × bandwidth × min RTT, at least 4 packets.
    pub fn base_target(&self) -> u64 {
        // Gains as fractions: 2.89 ≈ 2/ln 2 in startup, 2 after.
        let (num, den) = if self.filled { (2, 1) } else { (289, 100) };
        let rtt = self.min_rtt.max(MIN_BDP_RTT_US);
        (self.max_bw() * rtt / 1_000_000 * num / den).max(4 * self.mds)
    }

    pub fn target(&self) -> u64 {
        self.base_target() + self.aggregation()
    }

    /// The window's allowance for ACK aggregation: after startup, the largest excess of the last
    /// 10 rounds, at most `MAX_AGGREGATION_US` at the estimate; 0 once a round that lost its packets
    /// turned it off.
    pub fn aggregation(&self) -> u64 {
        if !self.filled || self.allowance_off {
            return 0;
        }
        let extra = self
            .extra
            .iter()
            .filter(|&&(r, _)| r + 10 > self.round)
            .map(|&(_, b)| b)
            .max()
            .unwrap_or(0);
        extra.min(bytes_in(self.max_bw(), MAX_AGGREGATION_US))
    }

    /// A round that lost the allowance's packets turned it off for good.
    pub fn aggregation_off(&self) -> bool {
        self.allowance_off
    }
}

impl Controller for DeliveryRate {
    fn window(&self) -> u64 {
        self.cwnd
    }

    fn on_acked(&mut self, _now: u64, p: &SentPacket) {
        if p.size == 0 {
            return;
        }
        self.delivered += p.size as u64;
        self.round_resolved += p.size as u64;
        let target = self.target();
        if self.filled {
            // Down to a lower target no faster than ACKs free the window: what the connection took
            // against it (a datagram `datagram_room` admitted) still fits when an aggregation
            // allowance ages out of its filter.
            let size = p.size as u64;
            self.cwnd = (self.cwnd + size).min(target.max(self.cwnd.saturating_sub(size)));
        } else if self.cwnd < target || self.delivered < self.initial {
            self.cwnd += p.size as u64;
        }
        self.cwnd = self.cwnd.max(4 * self.mds);
    }

    /// Only what went out on the allowance counts as its loss.
    fn on_lost(&mut self, p: &SentPacket) {
        self.round_resolved += p.size as u64;
        if p.above_base {
            self.round_lost += p.size as u64;
        }
    }

    /// Loss doesn't shrink the window (its guard on the aggregation allowance reads whole rounds,
    /// in `on_rate_sample`).
    fn on_congestion(&mut self, _now: u64, _sent_time: u64) {}

    /// In flight above the base window while an aggregation allowance widens the window.
    fn above_base(&self, in_flight: u64) -> bool {
        self.aggregation() > 0 && in_flight > self.base_target()
    }

    /// BBR's pacing gains: 2.89 in startup, 1.25 after, so a rise in the path's rate still shows
    /// in the samples (25 % a round) while the window bounds the queue. With the aggregation
    /// allowance in use (in flight above the base window), the estimate itself, but for a probe
    /// round in `PROBE_ROUNDS`, or every round while the last cycle grew the estimate ≥ 10 %.
    fn pacing_rate(&self, in_flight: u64) -> Option<u64> {
        let bw = self.max_bw();
        if bw == 0 {
            return None;
        }
        if !self.filled {
            return Some(bw * 289 / 100);
        }
        let probing = self.round <= self.probe_until || self.round.is_multiple_of(PROBE_ROUNDS);
        Some(if self.above_base(in_flight) && !probing {
            bw
        } else {
            bw * 5 / 4
        })
    }

    /// After startup, the window less its aggregation allowance (startup has none).
    fn pacing_window(&self) -> u64 {
        if self.filled {
            self.cwnd.min(self.base_target())
        } else {
            self.cwnd
        }
    }

    fn in_startup(&self) -> bool {
        !self.filled
    }

    fn bandwidth(&self) -> u64 {
        self.max_bw()
    }

    fn describe(&self) -> String {
        format!(
            "filled {} max_bw {} B/s min_rtt {} µs target {} (aggregation {}{})",
            self.filled,
            self.max_bw(),
            self.min_rtt,
            self.target(),
            self.aggregation(),
            if self.allowance_off { ", off" } else { "" }
        )
    }

    fn on_rate_sample(&mut self, _now: u64, s: &RateSample) {
        self.min_rtt = if self.min_rtt == 0 {
            s.min_rtt_us
        } else {
            self.min_rtt.min(s.min_rtt_us)
        };
        let new_round = s.prior_delivered >= self.next_round_delivered;
        if new_round {
            self.next_round_delivered = s.delivered;
            self.round += 1;
            // The round just completed: did the allowance's packets overfill the path's buffer?
            // Judged whole, not as losses arrive: early in a round after a quiet spell, a burst's
            // first losses would read against almost nothing resolved. And against the larger of
            // it and the round before: a round split by a stall's ACK train can be short and hold
            // the loss timer's whole catch (2 % random loss on the jittery LAN read 17 % there).
            if self.round_lost * 10 > self.round_resolved.max(self.last_round_resolved)
                && self.round_lost >= AGGREGATION_LOSS_PACKETS * self.mds
                && self.aggregation() > 0
            {
                self.allowance_off = true;
            }
            self.last_round_resolved = self.round_resolved;
            self.round_resolved = 0;
            self.round_lost = 0;
            if !s.app_limited {
                self.bw_round += 1;
            }
            if self.round.is_multiple_of(PROBE_ROUNDS) {
                let bw = self.max_bw();
                if self.filled && bw * 10 >= self.cycle_bw * 11 {
                    self.probe_until = self.round + PROBE_ROUNDS - 1;
                }
                self.cycle_bw = bw;
            }
        }
        // An application-limited sample only counts if it raises the estimate.
        if !s.app_limited || s.bytes_per_s > self.max_bw() {
            let slot = &mut self.bw[(self.bw_round % 10) as usize];
            if slot.0 != self.bw_round {
                *slot = (self.bw_round, 0);
            }
            slot.1 = slot.1.max(s.bytes_per_s);
        }
        let slot = &mut self.extra[(self.round % 10) as usize];
        if slot.0 != self.round {
            *slot = (self.round, 0);
        }
        slot.1 = slot.1.max(s.extra_acked.min(self.cwnd));
        if new_round && !self.filled && !s.app_limited {
            let bw = self.max_bw();
            if bw >= self.full_bw + self.full_bw / 4 {
                self.full_bw = bw;
                self.full_bw_rounds = 0;
            } else {
                self.full_bw_rounds += 1;
                self.filled = self.full_bw_rounds >= 3;
            }
        }
    }
}

/// A burst holds this long at the pacing rate, within `PACE_MIN_BURST`..=`PACE_MAX_BURST`.
pub const PACE_BURST_US: u64 = 4_000;
/// The smallest burst: 16 KB, an eighth of the ~128 KB a measured cellular bottleneck absorbed
/// whole (BENCHMARKS, Wave 1 cellular), and more than the initial window, so the first flight
/// leaves at once as it did unpaced.
pub const PACE_MIN_BURST: u64 = 16 * 1024;
/// The largest: at ≥ 64 MB/s, 4 ms of rate would be more than a loopback or LAN needs between
/// timer wakes (the bucket wakes the connection at half of it).
pub const PACE_MAX_BURST: u64 = 256 * 1024;
/// The thin-link burst (`Pacer::set_thin_link_burst`, darko-display Wave 10A): at or under
/// `PACE_THIN_RATE` the smallest burst is this long at the rate, not `PACE_MIN_BURST`.
pub const PACE_THIN_BURST_US: u64 = 6_000;
/// 8 Mbit/s: at or under it, the thin-link burst is `PACE_THIN_BURST_US` of the rate.
pub const PACE_THIN_RATE: u64 = 1_000_000;
/// 11 Mbit/s: at or over it, the thin-link burst is `PACE_MIN_BURST` (16 KB, 11.9 ms of it), as
/// without; between the two rates it rises linearly in bytes, 6 000 B → 16 KB.
pub const PACE_THIN_FULL_RATE: u64 = 1_375_000;
/// The thin-link burst is never under this many of the connection's largest packets.
pub const PACE_THIN_MIN_PACKETS: u64 = 2;

/// The smallest burst with the thin-link burst on, past startup, at the controller's pacing `rate`
/// (bytes/s) with `packet`-byte packets: on a 3 Mbit/s path a 16 KB burst is ~44 ms at the
/// bottleneck, and a click or cursor packet sent behind it waits that long.
/// - At or over `PACE_THIN_FULL_RATE` (11 Mbit/s): `PACE_MIN_BURST`, unchanged.
/// - At or under `PACE_THIN_RATE` (8 Mbit/s): `PACE_THIN_BURST_US` (6 ms) of the rate.
/// - Between: linear in bytes from 6 000 B to 16 384 B, so 6 → 11.9 ms of the rate.
/// - Never under `PACE_THIN_MIN_PACKETS` packets (2 × 1452 = 2 904 B, 7.7 ms at 3 Mbit/s) nor
///   over `PACE_MIN_BURST`: it only ever lowers the floor.
///
/// Monotonic and continuous in `rate` (each piece is non-decreasing and they meet at both knees),
/// so the burst never jumps as the estimate drifts across a threshold.
pub fn thin_link_min_burst(rate: u64, packet: u64) -> u64 {
    let thin = PACE_THIN_RATE * PACE_THIN_BURST_US / 1_000_000;
    let bytes = if rate >= PACE_THIN_FULL_RATE {
        PACE_MIN_BURST
    } else if rate <= PACE_THIN_RATE {
        rate * PACE_THIN_BURST_US / 1_000_000
    } else {
        thin + (rate - PACE_THIN_RATE) * (PACE_MIN_BURST - thin) / (PACE_THIN_FULL_RATE - PACE_THIN_RATE)
    };
    bytes.max(PACE_THIN_MIN_PACKETS * packet).min(PACE_MIN_BURST)
}
const MICRO: i64 = 1_000_000;

/// Paces 1-RTT ack-eliciting packets (RFC 9002 §7.7): a token bucket at the connection's pacing
/// rate holding at most one burst, `rate` × `PACE_BURST_US` within the burst bounds. Tokens are
/// bytes × 10⁶ so a refill never rounds away.
///
/// - Datagrams and normal streams leave only while the bucket holds tokens; control streams and
///   QUIC's own small frames may borrow up to a burst ahead, so they don't wait behind the pacer;
///   real-time streams (audio) may borrow one packet;
///   ACK-only packets, CONNECTION_CLOSE, probes and Initial/Handshake packets are exempt.
/// - While it holds less than half a burst, `release_at` is when it holds half again: the
///   connection's timer wakes there, once, so held data (or the application's own queue, which
///   `datagram_room` keeps it holding) goes out in half-burst steps rather than a packet a wake.
#[derive(Clone, Copy, Debug)]
pub struct Pacer {
    pub enabled: bool,
    tokens: i64,
    last: u64,
    rate: u64,
    burst: u64,
    /// The application's ceiling on the rate (bytes/s), 0 for none.
    max_rate: u64,
    /// The ceiling, not the controller, set the rate.
    capped: bool,
    /// The application's ceiling on the burst (bytes), 0 for none (`set_max_burst`).
    max_burst: u64,
    /// The controller is still in startup: the burst ceiling waits (`set_startup`).
    startup: bool,
    /// The thin-link burst is on (`set_thin_link_burst`).
    thin_link: bool,
    /// The connection's largest packet, bytes, for the thin-link burst's floor (`set_packet`).
    packet: u64,
}

impl Default for Pacer {
    fn default() -> Self {
        Pacer {
            enabled: true,
            tokens: PACE_MIN_BURST as i64 * MICRO,
            last: 0,
            rate: 0,
            burst: PACE_MIN_BURST,
            max_rate: 0,
            capped: false,
            max_burst: 0,
            startup: false,
            thin_link: false,
            packet: 1200,
        }
    }
}

impl Pacer {
    /// Bytes per second, as last set.
    pub fn rate(&self) -> u64 {
        self.rate
    }

    /// The most the bucket holds, bytes.
    pub fn burst(&self) -> u64 {
        self.burst
    }

    /// An application ceiling on the rate, bytes/s (0: none), e.g. a receiver's buffer on a
    /// gigabit LAN, where 1.25 × the estimate can outrun it. At least `PACE_MIN_BURST` a second.
    /// Held under it isn't pacing-limited for the estimate: the application chose the rate.
    pub fn set_max_rate(&mut self, max: u64) {
        self.max_rate = if max == 0 { 0 } else { max.max(PACE_MIN_BURST) };
    }

    pub fn max_rate(&self) -> u64 {
        self.max_rate
    }

    /// The application's ceiling set the rate last update.
    pub fn capped(&self) -> bool {
        self.capped
    }

    /// An application ceiling on the burst, bytes (0: none), within `PACE_MIN_BURST`..=
    /// `PACE_MAX_BURST`: a Wi-Fi link whose drop-tail buffer overflows on a 32–48 KB burst at the
    /// rate a 16 KB one passes cleanly (darko-display Wave 7.1). It applies once the controller
    /// leaves startup (`set_startup`): the startup's bursts are how the window grows. It changes
    /// only the burst — the rate, `capped`, and so the controller's probing, stay as they are.
    pub fn set_max_burst(&mut self, bytes: u64) {
        self.max_burst = if bytes == 0 {
            0
        } else {
            bytes.clamp(PACE_MIN_BURST, PACE_MAX_BURST)
        };
    }

    pub fn max_burst(&self) -> u64 {
        self.max_burst
    }

    /// Whether the controller is still in startup, for the next `update` (`set_max_burst`).
    pub fn set_startup(&mut self, startup: bool) {
        self.startup = startup;
    }

    /// The thin-link burst (darko-display Wave 10A, off by default): once the controller leaves
    /// startup, the smallest burst is `thin_link_min_burst` of the controller's rate rather than
    /// `PACE_MIN_BURST`, so on a path paced under 11 Mbit/s a burst is down to ~6 ms of it (at least
    /// 2 packets) and what's sent behind one (a click's tiles, a cursor) waits less at the
    /// bottleneck. At 11 Mbit/s and over, and in startup (whose bursts grow the window, and whose
    /// first flight leaves at once), the burst is as without. It reads the controller's rate, before
    /// the application's ceiling (`set_max_rate`): the ceiling is the engine's choice, not the path,
    /// and a fast path held to a slow pace still drains 16 KB in a few ms. It only lowers the floor:
    /// `set_max_burst`'s ceiling and the rate are as before. Off, `update` is as before, exactly.
    pub fn set_thin_link_burst(&mut self, on: bool) {
        self.thin_link = on;
    }

    /// The connection's largest packet, bytes, for the next `update` (`set_thin_link_burst`).
    pub fn set_packet(&mut self, bytes: u64) {
        self.packet = bytes;
    }

    /// Refills to `now` at the rate in effect since the last update, then sets the rate (under
    /// the application's ceiling).
    pub fn update(&mut self, now: u64, rate: u64) {
        if self.rate > 0 && now > self.last {
            let elapsed = (now - self.last).min(10_000_000) as i64;
            self.tokens = self.tokens.saturating_add(elapsed * self.rate as i64);
        }
        self.last = self.last.max(now);
        self.capped = self.max_rate > 0 && rate > self.max_rate;
        let paced = if self.capped { self.max_rate } else { rate };
        self.rate = paced.clamp(1, 10_000_000_000);
        let min = if self.thin_link && !self.startup {
            thin_link_min_burst(rate, self.packet)
        } else {
            PACE_MIN_BURST
        };
        self.burst = (self.rate * PACE_BURST_US / 1_000_000).clamp(min, PACE_MAX_BURST);
        if self.max_burst > 0 && !self.startup {
            self.burst = self.burst.min(self.max_burst);
        }
        self.tokens = self.tokens.min(self.burst as i64 * MICRO);
    }

    /// A datagram or normal-stream packet may leave.
    pub fn ready(&self) -> bool {
        !self.enabled || self.tokens > 0
    }

    /// A control-stream packet may leave: up to a burst of debt.
    pub fn control_ready(&self) -> bool {
        !self.enabled || self.tokens > -(self.burst as i64 * MICRO)
    }

    /// A real-time-stream packet may leave: at most one `packet` of debt.
    pub fn realtime_ready(&self, packet: u64) -> bool {
        !self.enabled || self.tokens > -(packet as i64 * MICRO)
    }

    pub fn on_sent(&mut self, bytes: u64) {
        let floor = -2 * self.burst as i64 * MICRO;
        self.tokens = (self.tokens - bytes as i64 * MICRO).max(floor);
    }

    /// Bytes that may leave now (as of the last update).
    pub fn available(&self) -> u64 {
        if !self.enabled {
            return u64::MAX;
        }
        (self.tokens.max(0) / MICRO) as u64
    }

    /// When the bucket next holds half a burst, while it holds less.
    pub fn release_at(&self) -> Option<u64> {
        let half = (self.burst / 2) as i64 * MICRO;
        if !self.enabled || self.tokens >= half {
            return None;
        }
        let deficit = (half - self.tokens) as u64;
        Some(self.last + deficit.div_ceil(self.rate.max(1)))
    }

    /// Tests: the bucket holds `bytes` (negative: in debt) as of `now`.
    #[cfg(test)]
    pub(crate) fn set_tokens(&mut self, now: u64, bytes: i64) {
        self.tokens = bytes * MICRO;
        self.last = now;
    }
}

/// What an ACK or a timeout did, for the connection to act on.
pub trait Events {
    fn acked(&mut self, space: Space, p: &SentPacket);
    fn lost(&mut self, space: Space, p: &SentPacket);
}

struct SpaceRecovery {
    /// Packets from `sent.front().pn` on, one per number, in order.
    sent: VecDeque<SentPacket>,
    next_pn: u64,
    largest_acked: Option<u64>,
    loss_time: Option<u64>,
    last_ack_eliciting: Option<u64>,
    ack_eliciting_in_flight: u64,
    bytes_in_flight: u64,
    discarded: bool,
}

impl SpaceRecovery {
    fn new(cap: usize) -> Self {
        SpaceRecovery {
            sent: VecDeque::with_capacity(cap),
            next_pn: 0,
            largest_acked: None,
            loss_time: None,
            last_ack_eliciting: None,
            ack_eliciting_in_flight: 0,
            bytes_in_flight: 0,
            discarded: false,
        }
    }

    fn index(&self, pn: u64) -> Option<usize> {
        let front = self.sent.front()?.pn;
        (pn >= front && pn < self.next_pn).then(|| (pn - front) as usize)
    }

    fn trim(&mut self) {
        while self.sent.front().is_some_and(|p| p.state != State::InFlight) {
            self.sent.pop_front();
        }
    }
}

pub struct Recovery<C> {
    spaces: [SpaceRecovery; 3],
    pub latest_rtt: u64,
    pub smoothed_rtt: u64,
    pub rttvar: u64,
    pub min_rtt: u64,
    has_rtt: bool,
    pub pto_count: u32,
    pub bytes_in_flight: u64,
    /// The peer's max_ack_delay, µs.
    pub max_ack_delay: u64,
    pub handshake_confirmed: bool,
    pub cc: C,
    /// In-flight packets (`size > 0`) declared lost. A lost ACK-only packet carries no data and
    /// makes no loss event (§B.8), so it isn't counted: the Host reads this count as the stack's
    /// own loss (`stackLostPackets`), and a counted one cut the pace and the tile governor.
    pub lost_packets: u64,
    delivered: u64,
    delivered_time: u64,
    first_sent_time: u64,
    /// `delivered` mark until which delivery-rate samples span an application-idle gap
    /// (draft-cheng-iccrg-delivery-rate-estimation §3.3); 0 when not app-limited.
    app_limited: u64,
    /// ACK aggregation (QUICHE's `MaxAckHeightTracker`): an epoch begins at an ACK that finds the
    /// epoch's ACKs behind the bandwidth estimate, or a round after the last began. Its A0 point,
    /// the ACK point (time, delivered) before it began; when it began; what it acknowledged.
    agg_a0: (u64, u64),
    agg_start: u64,
    agg_acked: u64,
}

impl<C: Controller> Recovery<C> {
    pub fn new(cc: C, max_ack_delay: u64) -> Self {
        Recovery {
            spaces: [
                SpaceRecovery::new(16),
                SpaceRecovery::new(16),
                SpaceRecovery::new(16 * 1024),
            ],
            latest_rtt: 0,
            smoothed_rtt: INITIAL_RTT_US,
            rttvar: INITIAL_RTT_US / 2,
            min_rtt: 0,
            has_rtt: false,
            pto_count: 0,
            bytes_in_flight: 0,
            max_ack_delay,
            handshake_confirmed: false,
            cc,
            lost_packets: 0,
            delivered: 0,
            delivered_time: 0,
            first_sent_time: 0,
            app_limited: 0,
            agg_a0: (0, 0),
            agg_start: 0,
            agg_acked: 0,
        }
    }

    pub fn next_pn(&self, space: Space) -> u64 {
        self.spaces[space as usize].next_pn
    }

    pub fn largest_acked(&self, space: Space) -> Option<u64> {
        self.spaces[space as usize].largest_acked
    }

    /// Whether any packet in `space` larger than `bytes` is still in flight.
    pub fn has_in_flight_above(&self, space: Space, bytes: usize) -> bool {
        self.spaces[space as usize]
            .sent
            .iter()
            .any(|p| p.state == State::InFlight && p.size as usize > bytes)
    }

    pub fn is_discarded(&self, space: Space) -> bool {
        self.spaces[space as usize].discarded
    }

    /// Bytes the window has room for.
    pub fn room(&self) -> u64 {
        self.cc.window().saturating_sub(self.bytes_in_flight)
    }

    /// Marks the connection application-limited until all bytes currently in flight have been
    /// acknowledged (draft-cheng-iccrg-delivery-rate-estimation §3.3).
    pub fn on_app_limited(&mut self) {
        self.app_limited = (self.delivered + self.bytes_in_flight).max(1);
    }

    pub fn on_sent(&mut self, space: Space, mut p: SentPacket) {
        let sp = &mut self.spaces[space as usize];
        debug_assert!(!sp.discarded);
        debug_assert_eq!(p.pn, sp.next_pn);
        if self.bytes_in_flight == 0 {
            self.first_sent_time = p.time;
            self.delivered_time = p.time;
            // An idle spell isn't part of any ACK rate.
            self.agg_a0 = (p.time, self.delivered);
        }
        p.delivered = self.delivered;
        p.delivered_time = self.delivered_time;
        p.first_sent_time = self.first_sent_time;
        p.app_limited = self.app_limited != 0;
        p.a0 = self.agg_a0;
        sp.next_pn += 1;
        sp.bytes_in_flight += p.size as u64;
        self.bytes_in_flight += p.size as u64;
        if p.ack_eliciting {
            sp.last_ack_eliciting = Some(p.time);
            sp.ack_eliciting_in_flight += 1;
        }
        sp.sent.push_back(p);
    }

    /// Discards a packet number space once its keys are discarded (RFC 9002 §A.11).
    pub fn discard_space(&mut self, space: Space) {
        let sp = &mut self.spaces[space as usize];
        if sp.discarded {
            return;
        }
        self.bytes_in_flight = self.bytes_in_flight.saturating_sub(sp.bytes_in_flight);
        sp.bytes_in_flight = 0;
        sp.ack_eliciting_in_flight = 0;
        sp.sent.clear();
        sp.loss_time = None;
        sp.last_ack_eliciting = None;
        sp.discarded = true;
        self.pto_count = 0;
    }

    /// Processes an ACK frame in `space` (RFC 9002 §A.7). `ack_delay` is already scaled to µs.
    pub fn on_ack(
        &mut self,
        space: Space,
        now: u64,
        ack: &AckRanges,
        ack_delay: u64,
        ev: &mut impl Events,
    ) -> Result<(), Malformed> {
        let sidx = space as usize;
        if self.spaces[sidx].discarded {
            return Ok(());
        }
        if ack.largest >= self.spaces[sidx].next_pn {
            return Err(Malformed);
        }
        let sp = &mut self.spaces[sidx];
        sp.largest_acked = Some(sp.largest_acked.map_or(ack.largest, |l| l.max(ack.largest)));
        let mut newly_largest: Option<(u64, u64, bool)> = None;
        let mut sample_from: Option<SentPacket> = None;
        let mut any_eliciting = false;
        let prior_point = (self.delivered_time, self.delivered);
        for range in ack.iter() {
            let (lo, hi) = range?;
            let Some(front) = sp.sent.front().map(|p| p.pn) else {
                break;
            };
            let lo = lo.max(front);
            if hi < lo {
                continue;
            }
            for pn in lo..=hi {
                let i = (pn - front) as usize;
                let p = &mut sp.sent[i];
                if p.state != State::InFlight {
                    continue;
                }
                p.state = State::Acked;
                let p = *p;
                sp.bytes_in_flight -= p.size as u64;
                self.bytes_in_flight -= p.size as u64;
                if p.ack_eliciting {
                    sp.ack_eliciting_in_flight -= 1;
                    any_eliciting = true;
                }
                if newly_largest.is_none_or(|(l, _, _)| pn > l) {
                    newly_largest = Some((pn, p.time, p.ack_eliciting));
                }
                if p.size > 0 {
                    self.delivered += p.size as u64;
                    self.delivered_time = now;
                    if self.app_limited != 0 && self.delivered > self.app_limited {
                        self.app_limited = 0;
                    }
                    if space == Space::App && sample_from.is_none_or(|q| p.time >= q.time) {
                        sample_from = Some(p);
                    }
                }
                self.cc.on_acked(now, &p);
                ev.acked(space, &p);
            }
        }
        if let Some((pn, time, eliciting)) = newly_largest
            && pn == ack.largest
            && (eliciting || any_eliciting)
        {
            // RFC 9002 §5.3: ack_delay only applies to 1-RTT after handshake confirmation.
            let effective_delay = if space == Space::App && self.handshake_confirmed {
                ack_delay
            } else {
                0
            };
            self.update_rtt(now.saturating_sub(time), effective_delay);
        }
        if let Some(p) = sample_from {
            let bw = self.cc.bandwidth();
            let extra_acked = self.aggregate(now, prior_point, bw, &p);
            self.first_sent_time = p.time;
            let send_elapsed = p.time.saturating_sub(p.first_sent_time);
            let ack_elapsed = self.delivered_time.saturating_sub(p.delivered_time);
            let interval = send_elapsed.max(ack_elapsed);
            if interval > 0 && self.has_rtt {
                let mut bytes_per_s = (self.delivered - p.delivered) * 1_000_000 / interval;
                // Overestimate avoidance (QUICHE's `ChooseA0Point`): ACKs held back and released
                // at once read as a rate the path never carried. A sample above the estimate goes
                // no higher than the ACK rate since its aggregation epoch began, the hold included.
                // It never lowers a sample below the estimate, so a long stall can't anchor it low.
                let a0_elapsed = self.delivered_time.saturating_sub(p.a0.0);
                if bytes_per_s > bw && bw > 0 && p.a0.0 < p.delivered_time && a0_elapsed > 0 {
                    let a0_rate = (self.delivered - p.a0.1) * 1_000_000 / a0_elapsed;
                    bytes_per_s = bytes_per_s.min(a0_rate.max(bw));
                }
                let s = RateSample {
                    bytes_per_s,
                    min_rtt_us: self.min_rtt,
                    app_limited: !p.cwnd_limited || p.app_limited,
                    delivered: self.delivered,
                    prior_delivered: p.delivered,
                    extra_acked,
                };
                self.cc.on_rate_sample(now, &s);
            }
        }
        if newly_largest.is_some() {
            self.detect_lost(space, now, ev);
            if any_eliciting {
                self.pto_count = 0;
            }
        }
        self.spaces[sidx].trim();
        Ok(())
    }

    /// Follows the ACK-aggregation epoch through an ACK whose most recently sent packet is `p` and
    /// whose ACK point before it was `prior`; the bytes the epoch acknowledged beyond `bw` over
    /// its span. An epoch begins when its ACKs fell behind the estimate, or once a packet sent
    /// after it began is acknowledged (a round: QUICHE's `start_new_aggregation_epoch_after_full_round`),
    /// so an epoch a long stall's release opened can't keep its A0 point behind the stall.
    fn aggregate(&mut self, now: u64, prior: (u64, u64), bw: u64, p: &SentPacket) -> u64 {
        let mut expected = bytes_in(bw, now.saturating_sub(self.agg_start));
        if self.agg_acked <= expected || p.time > self.agg_start {
            self.agg_a0 = prior;
            self.agg_start = now;
            self.agg_acked = 0;
            expected = 0;
        }
        self.agg_acked += self.delivered - prior.1;
        self.agg_acked.saturating_sub(expected)
    }

    fn update_rtt(&mut self, latest: u64, ack_delay: u64) {
        self.latest_rtt = latest;
        if !self.has_rtt {
            self.has_rtt = true;
            self.min_rtt = latest;
            self.smoothed_rtt = latest;
            self.rttvar = latest / 2;
            return;
        }
        self.min_rtt = self.min_rtt.min(latest);
        let delay = ack_delay.min(self.max_ack_delay);
        let adjusted = if latest >= self.min_rtt + delay {
            latest - delay
        } else {
            latest
        };
        self.rttvar = (3 * self.rttvar + self.smoothed_rtt.abs_diff(adjusted)) / 4;
        self.smoothed_rtt = (7 * self.smoothed_rtt + adjusted) / 8;
    }

    fn detect_lost(&mut self, space: Space, now: u64, ev: &mut impl Events) {
        let sp = &mut self.spaces[space as usize];
        sp.loss_time = None;
        let Some(largest) = sp.largest_acked else { return };
        let delay = (9 * self.latest_rtt.max(self.smoothed_rtt) / 8).max(GRANULARITY_US);
        let lost_before = now.saturating_sub(delay);
        let mut lost_largest_time: Option<u64> = None;
        let Some(end) = sp.index(largest) else { return };
        for i in 0..=end {
            let p = &mut sp.sent[i];
            if p.state != State::InFlight {
                continue;
            }
            if p.time <= lost_before || largest >= p.pn + PACKET_THRESHOLD {
                p.state = State::Lost;
                let p = *p;
                sp.bytes_in_flight -= p.size as u64;
                self.bytes_in_flight -= p.size as u64;
                if p.ack_eliciting {
                    sp.ack_eliciting_in_flight -= 1;
                }
                self.cc.on_lost(&p);
                if p.size > 0 {
                    // Only in-flight packets make a loss event (§B.8); a lost ACK-only packet doesn't.
                    lost_largest_time = Some(p.time);
                    self.lost_packets += 1;
                }
                ev.lost(space, &p);
            } else {
                let t = p.time + delay;
                sp.loss_time = Some(sp.loss_time.map_or(t, |l| l.min(t)));
            }
        }
        if let Some(t) = lost_largest_time {
            self.cc.on_congestion(now, t);
        }
    }

    pub fn pto_period(&self) -> u64 {
        self.smoothed_rtt + (4 * self.rttvar).max(GRANULARITY_US) + self.max_ack_delay
    }

    fn earliest_loss_time(&self) -> Option<(u64, Space)> {
        let mut best: Option<(u64, Space)> = None;
        for space in Space::ALL {
            let sp = &self.spaces[space as usize];
            if sp.discarded {
                continue;
            }
            if let Some(t) = sp.loss_time
                && best.is_none_or(|(bt, _)| t < bt)
            {
                best = Some((t, space));
            }
        }
        best
    }

    fn pto_time_and_space(&self, is_client: bool, has_handshake_keys: bool) -> Option<(u64, Space)> {
        /// Confirmed 1-RTT PTO backoff ceiling: bounds post-blackout recovery without exceeding
        /// ~2 probes/s over the 30 s idle timeout, and never shrinks below a single PTO period.
        const MAX_APP_PTO_US: u64 = 500_000;
        let base = self.smoothed_rtt + (4 * self.rttvar).max(GRANULARITY_US);
        let shift = self.pto_count.min(16);
        let total_eliciting: u64 = self
            .spaces
            .iter()
            .filter(|s| !s.discarded)
            .map(|s| s.ack_eliciting_in_flight)
            .sum();
        if total_eliciting == 0 {
            // RFC 9002 §6.2.2.1: client with unconfirmed handshake arms PTO even with nothing in
            // flight so it can unblock an amplification-limited server.
            if is_client && !self.handshake_confirmed {
                let s = if has_handshake_keys && !self.spaces[Space::Handshake as usize].discarded {
                    Space::Handshake
                } else if !self.spaces[Space::Initial as usize].discarded {
                    Space::Initial
                } else {
                    return None;
                };
                if let Some(last) = self.spaces[s as usize].last_ack_eliciting {
                    return Some((last + (base << shift), s));
                }
            }
            return None;
        }
        let mut best: Option<(u64, Space)> = None;
        for space in Space::ALL {
            let sp = &self.spaces[space as usize];
            if sp.discarded || sp.ack_eliciting_in_flight == 0 {
                continue;
            }
            // RFC 9002 §6.2.1: never arm PTO for App space until handshake is confirmed.
            if space == Space::App && !self.handshake_confirmed {
                continue;
            }
            let Some(last) = sp.last_ack_eliciting else {
                continue;
            };
            let dur = base + if space == Space::App { self.max_ack_delay } else { 0 };
            let backed_off = dur.saturating_mul(1u64 << shift);
            let interval = if space == Space::App {
                backed_off.min(MAX_APP_PTO_US.max(dur))
            } else {
                backed_off
            };
            let t = last + interval;
            if best.is_none_or(|(bt, _)| t < bt) {
                best = Some((t, space));
            }
        }
        best
    }

    /// When the loss-detection timer fires, if armed (RFC 9002 §6.2, §A.8).
    pub fn timeout(&self, is_client: bool, has_handshake_keys: bool) -> Option<u64> {
        if let Some((t, _)) = self.earliest_loss_time() {
            return Some(t);
        }
        self.pto_time_and_space(is_client, has_handshake_keys).map(|(t, _)| t)
    }

    /// Fires the timer. Returns `Some(space)` for a PTO: caller sends 1–2 probes in `space`.
    pub fn on_timeout(
        &mut self,
        now: u64,
        is_client: bool,
        has_handshake_keys: bool,
        ev: &mut impl Events,
    ) -> Option<Space> {
        if let Some((t, space)) = self.earliest_loss_time() {
            if t <= now {
                self.detect_lost(space, now, ev);
                self.spaces[space as usize].trim();
            }
            return None;
        }
        if let Some((t, space)) = self.pto_time_and_space(is_client, has_handshake_keys)
            && t <= now
        {
            self.pto_count += 1;
            return Some(space);
        }
        None
    }

    /// The oldest unacknowledged packet still in flight in `space` carrying re-sendable state, for a PTO probe.
    pub fn oldest_in_flight(&self, space: Space) -> Option<&SentPacket> {
        self.spaces[space as usize].sent.iter().find(|p| {
            p.state == State::InFlight
                && (p.n_chunks > 0
                    || p.has_handshake_done
                    || p.max_data_sent > 0
                    || p.max_stream_data_sent.is_some()
                    || p.reset_stream_id.is_some())
        })
    }

    /// The oldest unacknowledged packet still in flight in `space` carrying a chunk on a matching stream.
    pub fn oldest_in_flight_stream(&self, space: Space, mut matches: impl FnMut(u64) -> bool) -> Option<&SentPacket> {
        self.spaces[space as usize]
            .sent
            .iter()
            .find(|p| p.state == State::InFlight && p.chunks().iter().any(|c| matches(c.stream)))
    }

    pub fn has_ack_eliciting_in_flight(&self, space: Space) -> bool {
        self.spaces[space as usize].ack_eliciting_in_flight > 0
    }

    pub fn has_rtt(&self) -> bool {
        self.has_rtt
    }
}

#[cfg(test)]
mod pacer_tests {
    use super::*;

    /// The burst ceiling (darko-display Wave 7.1): past startup, a 16 KB ceiling holds a 10 MB/s
    /// rate's 40 KB burst to 16 KB and leaves the rate (and `capped`) alone; in startup it waits;
    /// it stays within the burst bounds; 0 removes it.
    #[test]
    fn a_burst_ceiling_applies_past_startup_and_leaves_the_rate() {
        let mut p = Pacer::default();
        p.set_max_burst(16 * 1024);
        p.update(0, 10_000_000);
        assert_eq!((p.burst(), p.rate(), p.capped()), (16 * 1024, 10_000_000, false));
        p.set_startup(true);
        p.update(1_000, 10_000_000);
        assert_eq!(p.burst(), 40_000, "startup's bursts are how the window grows");
        p.set_startup(false);
        p.update(2_000, 10_000_000);
        assert_eq!(p.burst(), 16 * 1024);
        p.update(3_000, 2_000_000);
        assert_eq!(p.burst(), PACE_MIN_BURST, "under the ceiling: as before");
        p.set_max_burst(1);
        assert_eq!(p.max_burst(), PACE_MIN_BURST, "never under the floor");
        p.set_max_burst(u64::MAX);
        assert_eq!(p.max_burst(), PACE_MAX_BURST);
        p.set_max_burst(0);
        p.update(4_000, 10_000_000);
        assert_eq!(p.burst(), 40_000, "removed");
    }

    #[test]
    fn burst_scales_with_the_rate_within_its_bounds() {
        for (rate, burst) in [
            (500_000, PACE_MIN_BURST),
            (2_000_000, PACE_MIN_BURST), // 15 Mbit/s: 8 KB of rate, the 16 KB floor
            (5_420_000, 21_680),         // the measured path in startup (2.89 × 1.875 MB/s)
            (50_000_000, 200_000),
            (64_000_000, 256_000),
            (1_000_000_000, PACE_MAX_BURST),
        ] {
            let mut p = Pacer::default();
            p.update(0, rate);
            assert_eq!(p.burst(), burst, "{rate} B/s");
        }
        // A thin path's burst stays well under the ~128 KB its bottleneck absorbs.
        let mut p = Pacer::default();
        p.update(0, 2_340_000);
        assert!(p.burst() <= 24 * 1024);
    }

    #[test]
    fn refills_never_round_away() {
        let mut p = Pacer::default();
        p.update(0, 333);
        p.set_tokens(0, 0);
        for t in 1..=3_000_000 {
            p.update(t, 333);
        }
        assert_eq!(p.available(), 999);
    }

    #[test]
    fn releases_when_half_a_burst_is_back_and_only_while_short() {
        let mut p = Pacer::default();
        p.update(1_000, 2_000_000);
        assert_eq!(p.release_at(), None, "a full bucket wakes nobody");
        p.set_tokens(1_000, -1_000);
        assert!(!p.ready() && p.control_ready());
        // (8192 + 1000) B at 2 B/µs.
        assert_eq!(p.release_at(), Some(1_000 + 4_596));
        p.update(1_000 + 4_595, 2_000_000);
        assert!(p.release_at() == Some(1_000 + 4_596) && p.available() < 8_192);
        p.update(1_000 + 4_596, 2_000_000);
        assert_eq!((p.release_at(), p.available()), (None, 8_192));
        // Control may run a burst into debt, no further; the debt is bounded at two.
        p.on_sent(8_192 + PACE_MIN_BURST - 1);
        assert!(p.control_ready());
        p.on_sent(1);
        assert!(!p.control_ready());
        p.on_sent(1 << 30);
        assert_eq!(p.release_at(), Some(1_000 + 4_596 + (2 * PACE_MIN_BURST + 8_192) / 2));
    }

    #[test]
    fn an_application_ceiling_holds_the_rate_and_burst() {
        let mut p = Pacer::default();
        p.set_max_rate(2_000_000);
        p.update(0, 50_000_000);
        assert_eq!((p.rate(), p.burst(), p.capped()), (2_000_000, PACE_MIN_BURST, true));
        p.update(1, 1_000_000);
        assert_eq!((p.rate(), p.capped()), (1_000_000, false));
        p.set_max_rate(1);
        assert_eq!(p.max_rate(), PACE_MIN_BURST);
        p.set_max_rate(0);
        p.update(2, 50_000_000);
        assert_eq!((p.rate(), p.capped()), (50_000_000, false));
    }

    #[test]
    fn disabled_holds_nothing() {
        let mut p = Pacer {
            enabled: false,
            ..Pacer::default()
        };
        p.update(0, 1);
        p.on_sent(1 << 20);
        assert!(p.ready() && p.control_ready());
        assert_eq!((p.available(), p.release_at()), (u64::MAX, None));
    }
}

#[cfg(test)]
mod delivery_rate_tests {
    use super::*;

    const MDS: u64 = 1200;
    const BW: u64 = 1_000_000;

    /// One round's rate sample at `bw` (10 ms min RTT), its ACKs `extra` bytes ahead of the estimate.
    fn round(cc: &mut DeliveryRate, delivered: &mut u64, bw: u64, extra: u64) {
        let prior = *delivered;
        *delivered += 10_000;
        let s = RateSample {
            bytes_per_s: bw,
            min_rtt_us: 10_000,
            app_limited: false,
            delivered: *delivered,
            prior_delivered: prior,
            extra_acked: extra,
        };
        cc.on_rate_sample(0, &s);
    }

    fn ack(cc: &mut DeliveryRate, packets: usize) {
        for pn in 0..packets {
            cc.on_acked(0, &SentPacket::new(pn as u64, 0, MDS as u32, true));
        }
    }

    /// Paced at 1.25 × the estimate with `in_flight` bytes out?
    fn probing(cc: &DeliveryRate, in_flight: u64) -> bool {
        cc.pacing_rate(in_flight) == Some(cc.max_bw() * 5 / 4)
    }

    #[test]
    fn aggregation_widens_the_window_after_startup_within_its_caps() {
        let mut cc = DeliveryRate::new(MDS);
        let mut d = 0;
        for _ in 0..3 {
            round(&mut cc, &mut d, BW, 80_000);
        }
        assert!(!cc.filled());
        assert_eq!((cc.aggregation(), cc.target()), (0, 28_900), "none in startup");
        round(&mut cc, &mut d, BW, 80_000);
        assert!(cc.filled());
        // Base: 2 × 1 MB/s × 10 ms. Measured excess is capped at the window it was measured with
        // (12 KB, the initial window) …
        assert_eq!((cc.base_target(), cc.aggregation()), (20_000, 12_000));
        ack(&mut cc, 40);
        assert_eq!(cc.window(), 32_000);
        round(&mut cc, &mut d, BW, 80_000);
        ack(&mut cc, 40);
        round(&mut cc, &mut d, BW, 80_000);
        // … and the allowance at 50 ms of the estimate.
        assert_eq!((cc.aggregation(), cc.target()), (50_000, 70_000));
        // It ages out of its 10-round filter; the window follows no faster than ACKs free it.
        ack(&mut cc, 40);
        assert_eq!(cc.window(), 70_000);
        for _ in 0..10 {
            round(&mut cc, &mut d, BW, 0);
        }
        assert_eq!(cc.target(), 20_000);
        ack(&mut cc, 1);
        assert_eq!(cc.window(), 70_000 - MDS);
        ack(&mut cc, 100);
        assert_eq!(cc.window(), 20_000);
    }

    /// Above the base window the pacer sends at the estimate, one round in `PROBE_ROUNDS` at
    /// 1.25 ×; every round while the last cycle grew the estimate ≥ 10 %. Below it, 1.25 × always.
    #[test]
    fn above_the_base_window_paced_at_the_estimate_but_for_probes() {
        let mut cc = DeliveryRate::new(MDS);
        let mut d = 0;
        while cc.round < 3 * PROBE_ROUNDS - 1 {
            round(&mut cc, &mut d, BW, 30_000);
            ack(&mut cc, 40);
        }
        assert!(cc.aggregation() > 0);
        let (below, above) = (10_000, 40_000);
        let mut probes = 0;
        for _ in 0..PROBE_ROUNDS {
            round(&mut cc, &mut d, BW, 30_000);
            assert!(probing(&cc, below));
            probes += probing(&cc, above) as u32;
        }
        assert_eq!(probes, 1);
        // The estimate grows 20 % over a cycle: the next cycle probes every round.
        for _ in 0..PROBE_ROUNDS {
            round(&mut cc, &mut d, BW * 6 / 5, 30_000);
        }
        for _ in 0..PROBE_ROUNDS {
            round(&mut cc, &mut d, BW * 6 / 5, 30_000);
            assert!(probing(&cc, above), "round {}", cc.round);
        }
        // Then, flat again, one round in a cycle.
        let mut probes = 0;
        for _ in 0..PROBE_ROUNDS {
            round(&mut cc, &mut d, BW * 6 / 5, 30_000);
            probes += probing(&cc, above) as u32;
        }
        assert_eq!(probes, 1);
    }

    fn packet(pn: u64, above_base: bool) -> SentPacket {
        let mut p = SentPacket::new(pn, 0, MDS as u32, true);
        p.above_base = above_base;
        p
    }

    fn lose(cc: &mut DeliveryRate, packets: u64, above_base: bool) {
        for pn in 0..packets {
            cc.on_lost(&packet(pn, above_base));
        }
        cc.on_congestion(0, 0);
    }

    fn ack_carried(cc: &mut DeliveryRate, packets: u64) {
        for pn in 0..packets {
            cc.on_acked(0, &packet(pn, true));
        }
    }

    /// The guard reads only packets sent on the allowance, and whole rounds against the larger of
    /// them and the round before:
    /// - a lossy burst of packets sent within the base window does nothing;
    /// - a burst's first losses after a quiet round aren't judged until its round completes, when
    ///   they're 6 % of it;
    /// - a short round holding 9 losses (a stall's) reads against the round before;
    /// - 7 lost is under 8 packets;
    /// - a spill, 30 of 100 of the allowance's packets, turns it off for good.
    #[test]
    fn the_loss_guard_reads_whole_rounds_of_the_allowances_packets() {
        let mut cc = DeliveryRate::new(MDS);
        let mut d = 0;
        for _ in 0..8 {
            round(&mut cc, &mut d, BW, 30_000);
            ack(&mut cc, 40);
        }
        assert!(cc.aggregation() > 0);
        assert!(!cc.above_base(cc.base_target()) && cc.above_base(cc.base_target() + 1));
        let on = |cc: &DeliveryRate, why: &str| {
            assert!(cc.aggregation() > 0 && !cc.aggregation_off(), "{why}");
        };
        // 30 lost within the base window, 10 acknowledged.
        round(&mut cc, &mut d, BW, 30_000);
        ack(&mut cc, 10);
        lose(&mut cc, 30, false);
        round(&mut cc, &mut d, BW, 30_000);
        on(&cc, "base-window loss");
        // A quiet round; then 9 of a 150-packet burst on the allowance lost first.
        round(&mut cc, &mut d, BW, 30_000);
        lose(&mut cc, 9, true);
        on(&cc, "9 lost, nothing else resolved yet");
        ack_carried(&mut cc, 141);
        round(&mut cc, &mut d, BW, 30_000);
        on(&cc, "9 of 150");
        // A short round: 9 lost of 12 resolved, after the 150.
        ack_carried(&mut cc, 3);
        lose(&mut cc, 9, true);
        round(&mut cc, &mut d, BW, 30_000);
        on(&cc, "9 of 12, after 150");
        // 7 of 20 after 12: 35 %, but 7 packets.
        ack_carried(&mut cc, 13);
        lose(&mut cc, 7, true);
        round(&mut cc, &mut d, BW, 30_000);
        on(&cc, "7 of 20");
        // A spill: 30 of 100.
        ack_carried(&mut cc, 70);
        lose(&mut cc, 30, true);
        on(&cc, "judged when the round completes");
        round(&mut cc, &mut d, BW, 30_000);
        assert!(cc.aggregation_off() && cc.aggregation() == 0, "30 of 100");
        assert!(cc.describe().ends_with(", off)"), "{}", cc.describe());
        for _ in 0..20 {
            round(&mut cc, &mut d, BW, 30_000);
        }
        assert_eq!((cc.aggregation(), cc.target()), (0, cc.base_target()));
        assert!(!cc.above_base(u64::MAX), "nothing goes out on an allowance that's off");
    }

    /// Bandwidth × time in u128: 10 GB/s over 10 h is 3.6e20 as a u64 product, past u64::MAX.
    #[test]
    fn bandwidth_times_time_does_not_overflow() {
        assert_eq!(bytes_in(10_000_000_000, 36_000_000_000), 360_000_000_000_000);
        assert_eq!(bytes_in(1_875_000, 50_000), 93_750);
        assert_eq!(bytes_in(u64::MAX, u64::MAX), u64::MAX);
    }

    /// An ACK after 10 h idle at a loopback rate: the epoch's expected bytes, 3.6e14, exceed what it
    /// acknowledged, so a new one starts. (Wrapped, the u64 product read 9.5e12 and kept the stale
    /// epoch, reporting 0.5 TB of ACK aggregation; with overflow checks, it panicked.)
    #[test]
    fn an_aggregation_epoch_survives_a_long_idle_gap() {
        let mut rec = Recovery::new(DeliveryRate::new(MDS), 25_000);
        rec.delivered = 10_000_000_000_000;
        rec.agg_acked = rec.delivered;
        let ten_hours = 36_000_000_000;
        let p = SentPacket::new(0, 0, MDS as u32, true);
        let extra = rec.aggregate(ten_hours, (0, rec.delivered), 10_000_000_000, &p);
        assert_eq!((extra, rec.agg_start, rec.agg_acked), (0, ten_hours, 0));
    }

    /// Every packet declared lost, as the connection hears of it.
    #[derive(Default)]
    struct LostLog(Vec<u64>);

    impl Events for LostLog {
        fn acked(&mut self, _space: Space, _p: &SentPacket) {}
        fn lost(&mut self, _space: Space, p: &SentPacket) {
            self.0.push(p.pn);
        }
    }

    /// `lost_packets` (the Host's `stackLostPackets`) counts lost packets that carried data, never
    /// a lost ACK-only one: those are no loss event (§B.8), and counted, one dropped on Wi-Fi read
    /// as the stack's own loss and cut the pace and the tile governor (Wave 3's corroboration).
    /// The connection still hears of every loss, ACK-only ones included.
    #[test]
    fn a_lost_ack_only_packet_isnt_counted_lost() {
        let mut rec = Recovery::new(DeliveryRate::new(MDS), 25_000);
        let sent_at = 1_000;
        // 0, 2: ACK-only (no ack-eliciting frames: sent with size 0); 1, 3: data; 4–6: data, recent.
        for pn in 0..7u64 {
            let ack_only = pn == 0 || pn == 2;
            let time = if pn >= 4 { 100_000 } else { sent_at };
            let p = if ack_only {
                SentPacket::new(pn, time, 0, false)
            } else {
                SentPacket::new(pn, time, MDS as u32, true)
            };
            rec.on_sent(Space::App, p);
        }
        let in_flight = rec.bytes_in_flight;
        assert_eq!(in_flight, 5 * MDS, "ACK-only packets aren't in flight");
        // Packet 6 acknowledged: 0–3 are 3 or more numbers behind it (packet threshold).
        rec.spaces[Space::App as usize].largest_acked = Some(6);
        let mut log = LostLog::default();
        rec.detect_lost(Space::App, 100_000, &mut log);
        assert_eq!(log.0, vec![0, 1, 2, 3], "every one is reported lost");
        assert_eq!(rec.lost_packets, 2, "only the two that carried data are counted");
        assert_eq!(rec.bytes_in_flight, in_flight - 2 * MDS);
    }
}
