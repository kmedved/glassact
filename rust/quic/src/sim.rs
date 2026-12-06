//! A seeded, virtual-time link between a Host and a Viewer connection, running the #10 harness's
//! `dg` round: datagrams Host → Viewer from a 50 MB/s token bucket (256 KiB burst, refilled each
//! millisecond, as `pairPaced` does), and a control ping every 5 ms that the Viewer echoes.
//!
//! The link is the relay's: a fixed one-way delay and independent random loss each way, no rate
//! limit, unless `bottleneck` gives one (a FIFO with a byte budget that drops when full).

use crate::conn::{Connection, Keys, Stats, StreamPriority};
use crate::crypto::aes::NoHardware;
use crate::crypto::hkdf;
use crate::protect::PacketKey;
use crate::recovery::{Controller, DeliveryRate, NewReno};
use std::collections::VecDeque;

#[derive(Clone, Copy)]
pub struct Config {
    pub seed: u64,
    pub loss: f64,
    pub delay_us: u64,
    pub rate_bytes_s: u64,
    pub count: usize,
    pub datagram: usize,
    pub max_packet: usize,
    pub dg_max_wait_us: u64,
    /// (bytes per second, queue bytes)
    pub bottleneck: Option<(u64, u64)>,
    pub cc: Cc,
    /// Run the round twice and report the second, from a warm window.
    pub warm: bool,
    /// The stack paces its packets (`Pacer`); false sends as the window allows.
    pub pace: bool,
}

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum Cc {
    NewReno,
    DeliveryRate,
}

impl Default for Config {
    fn default() -> Self {
        Config {
            seed: 1,
            loss: 0.0,
            delay_us: 10_000,
            rate_bytes_s: 50_000_000,
            count: 12_000,
            datagram: 1150,
            max_packet: 1452,
            dg_max_wait_us: 0,
            bottleneck: None,
            cc: Cc::NewReno,
            warm: false,
            pace: true,
        }
    }
}

#[derive(Debug, Default)]
pub struct Report {
    pub pings_sent: usize,
    pub rtts_us: Vec<u64>,
    /// Datagrams the Viewer got within the deadline: the send time plus 500 ms after the first.
    pub on_time: usize,
    pub received: usize,
    pub host: Stats,
    /// The Host's counters for the last round alone.
    pub host_round: Stats,
    pub viewer: Stats,
    pub final_cwnd: u64,
    pub cc_state: String,
    pub srtt_us: u64,
}

impl Report {
    pub fn rtt_percentile(&self, f: f64) -> Option<u64> {
        let mut s = self.rtts_us.clone();
        s.sort_unstable();
        (!s.is_empty()).then(|| s[((s.len() as f64 * f) as usize).min(s.len() - 1)])
    }
}

/// Fixed per-direction test keys from a label: the spike has no handshake. Distinct keys each
/// way, so the two ends never reuse a nonce.
pub fn test_keys(label: &[u8]) -> Result<(Keys, Keys), NoHardware> {
    let mut h2v = [0u8; 32];
    let mut v2h = [0u8; 32];
    let base = hkdf::extract(b"glassact-quic spike", label);
    hkdf::expand_label(&base, b"host to viewer", &[], &mut h2v);
    hkdf::expand_label(&base, b"viewer to host", &[], &mut v2h);
    let (hcid, vcid) = (*b"glassvwr", *b"glasshst");
    let host = Keys {
        tx: PacketKey::from_secret(&h2v)?,
        rx: PacketKey::from_secret(&v2h)?,
        tx_cid: hcid,
        rx_cid: vcid,
    };
    let viewer = Keys {
        tx: PacketKey::from_secret(&v2h)?,
        rx: PacketKey::from_secret(&h2v)?,
        tx_cid: vcid,
        rx_cid: hcid,
    };
    Ok((host, viewer))
}

struct Rng(u64);

impl Rng {
    fn next(&mut self) -> u64 {
        self.0 = self.0.wrapping_add(0x9E3779B97F4A7C15);
        let mut z = self.0;
        z = (z ^ (z >> 30)).wrapping_mul(0xBF58476D1CE4E5B9);
        z = (z ^ (z >> 27)).wrapping_mul(0x94D049BB133111EB);
        z ^ (z >> 31)
    }
}

struct Link {
    q: VecDeque<(u64, usize, [u8; 1500])>,
    rng: Rng,
    threshold: u64,
    delay: u64,
    bottleneck: Option<(u64, u64)>,
    /// When the bottleneck finishes sending what's queued.
    busy_until: u64,
    dropped: u64,
}

impl Link {
    fn send(&mut self, now: u64, pkt: &[u8]) {
        if self.rng.next() < self.threshold {
            self.dropped += 1;
            return;
        }
        let mut at = now + self.delay;
        if let Some((rate, buf)) = self.bottleneck {
            let start = self.busy_until.max(now);
            let backlog = (start - now) * rate / 1_000_000;
            if backlog + pkt.len() as u64 > buf {
                self.dropped += 1;
                return;
            }
            self.busy_until = start + pkt.len() as u64 * 1_000_000 / rate;
            at = self.busy_until + self.delay;
        }
        let mut b = [0u8; 1500];
        b[..pkt.len()].copy_from_slice(pkt);
        self.q.push_back((at, pkt.len(), b));
    }

    fn next_at(&self) -> Option<u64> {
        self.q.front().map(|p| p.0)
    }
}

fn line_number(line: &[u8], prefix: u8) -> Option<u64> {
    (line.first() == Some(&prefix)).then(|| std::str::from_utf8(&line[1..]).ok()?.parse().ok())?
}

pub fn run(cfg: &Config) -> Report {
    let mds = cfg.max_packet as u64;
    match cfg.cc {
        Cc::NewReno => run_with(cfg, || NewReno::new(mds)),
        Cc::DeliveryRate => run_with(cfg, || DeliveryRate::new(mds)),
    }
}

fn run_with<C: Controller>(cfg: &Config, cc: impl Fn() -> C) -> Report {
    let (hk, vk) = test_keys(b"sim").expect("AES instructions");
    let mut host = Connection::with_controller(hk, cfg.max_packet, cc());
    let mut viewer = Connection::with_controller(vk, cfg.max_packet, cc());
    host.dg_max_wait_us = cfg.dg_max_wait_us;
    host.pacer.enabled = cfg.pace;
    viewer.pacer.enabled = cfg.pace;
    let threshold = (cfg.loss * u64::MAX as f64) as u64;
    let link = |seed| Link {
        q: VecDeque::new(),
        rng: Rng(seed),
        threshold,
        delay: cfg.delay_us,
        bottleneck: cfg.bottleneck,
        busy_until: 0,
        dropped: 0,
    };
    let (mut down, mut up) = (link(cfg.seed), link(cfg.seed ^ 0xdead_beef));
    let mut report = Report::default();
    let mut payload = vec![0xabu8; cfg.datagram];
    let mut buf = [0u8; 1500];
    let mut line = Vec::with_capacity(64);
    let mut now = 0u64;
    let rounds = if cfg.warm { 2 } else { 1 };
    for round in 0..rounds {
        // Only the last round counts; a warm-up round leaves the window as it ended.
        report = Report::default();
        let host_stats0 = host.stats;
        payload[0] = round as u8 + 1;
        // The token bucket: full at the round's start, refilled each millisecond, as pairPaced.
        let cap = (cfg.rate_bytes_s / 20).clamp(16 * 1024, 256 * 1024) as i64;
        let mut tokens = cap;
        let start = now;
        let (mut left, mut last_pump) = (cfg.count, now);
        let mut next_pump = now;
        let mut next_ping = now;
        let mut first_dg: Option<u64> = None;
        let send_us = (cfg.count * cfg.datagram) as u64 * 1_000_000 / cfg.rate_bytes_s;
        let end = start + send_us + 1_500_000;
        while now < end {
            // The Host's application.
            if now >= next_pump && left > 0 {
                tokens = (tokens + ((now - last_pump) * cfg.rate_bytes_s / 1_000_000) as i64).min(cap);
                last_pump = now;
                while left > 0 && tokens > 0 {
                    host.send_datagram(now, &payload);
                    left -= 1;
                    tokens -= cfg.datagram as i64;
                }
                next_pump = now + 1000;
            }
            if now >= next_ping && now < start + send_us + 800_000 {
                host.write_control(format!("P{now}\n").as_bytes());
                report.pings_sent += 1;
                next_ping = now + 5000;
            }
            // Deliveries.
            while down.next_at().is_some_and(|t| t <= now) {
                let (_, n, mut b) = down.q.pop_front().unwrap();
                viewer.recv(now, &mut b[..n]);
            }
            while up.next_at().is_some_and(|t| t <= now) {
                let (_, n, mut b) = up.q.pop_front().unwrap();
                host.recv(now, &mut b[..n]);
            }
            // The Viewer's application: count this round's datagrams, echo pings.
            while let Some(n) = viewer.recv_datagram(&mut buf) {
                if n == 0 || buf[0] != payload[0] {
                    continue;
                }
                report.received += 1;
                let first = *first_dg.get_or_insert(now);
                if now <= first + send_us + 500_000 {
                    report.on_time += 1;
                }
            }
            while let Some(i) = viewer.control_readable().iter().position(|&b| b == b'\n') {
                line.clear();
                line.extend_from_slice(&viewer.control_readable()[..i]);
                viewer.consume_control(i + 1);
                if let Some(t) = line_number(&line, b'P') {
                    viewer.write_control(format!("E{t}\n").as_bytes());
                }
            }
            while let Some(i) = host.control_readable().iter().position(|&b| b == b'\n') {
                if let Some(t) = line_number(&host.control_readable()[..i], b'E')
                    && t >= start
                {
                    report.rtts_us.push(now - t);
                }
                host.consume_control(i + 1);
            }
            // Timers, then everything each side has to send.
            for (c, l) in [(&mut host, &mut down), (&mut viewer, &mut up)] {
                if c.timeout().is_some_and(|t| t <= now) {
                    c.on_timeout(now);
                }
                while let Some(n) = c.poll_transmit(now, &mut buf) {
                    l.send(now, &buf[..n]);
                }
            }
            // The next thing to happen.
            let mut next = end;
            for t in [
                down.next_at(),
                up.next_at(),
                host.timeout(),
                viewer.timeout(),
                (left > 0).then_some(next_pump),
                (now < start + send_us + 800_000).then_some(next_ping),
            ]
            .into_iter()
            .flatten()
            {
                next = next.min(t);
            }
            now = next.max(now + 1);
        }
        report.host_round = Stats {
            datagrams_sent: host.stats.datagrams_sent - host_stats0.datagrams_sent,
            datagrams_dropped_send: host.stats.datagrams_dropped_send - host_stats0.datagrams_dropped_send,
            datagrams_lost: host.stats.datagrams_lost - host_stats0.datagrams_lost,
            ptos: host.stats.ptos - host_stats0.ptos,
            packets_sent: host.stats.packets_sent - host_stats0.packets_sent,
            ..Stats::default()
        };
    }
    report.host = host.stats;
    report.viewer = viewer.stats;
    report.final_cwnd = host.rec.cc.window();
    report.cc_state = host.rec.cc.describe();
    report.srtt_us = host.rec.smoothed_rtt;
    report
}

// MARK: the measured cellular path (Wave 1, 2026-12-04)

/// The path Darko collapsed on, as measured live: the Host (a Mac Studio on Wi-Fi) sends through a
/// 60 Mbit/s Wi-Fi hop, then a 15 Mbit/s cellular bottleneck with a ~128 KB drop-tail buffer (a UDP
/// burst sweep lost 0 % at ≤ 128 KB bursts, 21–28 % at 256 KB), ~38 ms base RTT. ACKs come back
/// through Wi-Fi power save on the Host: at times it dozes 20–130 ms, and what arrived meanwhile is
/// released at the wake as a train (one ACK train arrived at 30.7 Mbit/s).
///
/// The Host writes video frames on a normal stream (skipping a frame while the last one is still
/// unsent, newest wins), queues batches of datagrams that an application pump feeds the connection
/// as `QUICTransport.pumpDatagrams` does (its own token bucket, and only while `datagram_room` > 0,
/// re-pumped after every step of the connection), and writes a 100 B control message every 50 ms
/// that the Viewer echoes.
#[derive(Clone, Copy, Debug)]
pub struct WanConfig {
    pub seed: u64,
    pub duration_us: u64,
    /// Metrics count from here on (0: the whole run, startup included).
    pub from_us: u64,
    pub one_way_us: u64,
    /// A route change: from this time (µs), this one-way delay (µs), both ways.
    pub route_change: Option<(u64, u64)>,
    /// The Host's Wi-Fi uplink, bytes/s; its queue is the Host's own, so it never drops.
    pub wifi_bytes_s: u64,
    /// The bottleneck: (bytes/s, drop-tail buffer bytes).
    pub bottleneck: (u64, u64),
    /// Changes to the bottleneck's rate, in time order: (from µs, bytes/s); 0 is a stall.
    pub profile: &'static [(u64, u64)],
    /// Cellular scheduling: the rate holds for U(min, max) µs epochs at U(lo, hi) % of the
    /// profile's (the mean is kept when lo + hi = 200).
    pub variability: Option<((u64, u64), (u64, u64))>,
    /// Power save on the Host's receive side: awake U(awake) µs, then dozing U(doze) µs.
    pub doze: Option<((u64, u64), (u64, u64))>,
    /// Spacing of the packets released at a wake.
    pub train_gap_us: u64,
    /// A video frame of U(min, max) bytes every `frame_us`.
    pub frame_bytes: (u64, u64),
    pub frame_us: u64,
    /// `dg_batch` datagrams of `datagram` bytes every `dg_us`.
    pub dg_batch: usize,
    pub dg_us: u64,
    pub datagram: usize,
    /// The application's datagram pacer: (bytes/s, burst bytes).
    pub app_pace: (u64, u64),
    pub control_us: u64,
    pub max_packet: usize,
    pub pace: bool,
    /// One contended packet in this many leads with a datagram (`datagram_turn`; 0: video first).
    pub datagram_turn: u8,
    /// The application pumps its queue before each flush of a step (`RustQUICConnection
    /// .onBeforeFlush`), not only after (`onAfterStep`), so datagrams are in the stack when the
    /// pacer releases.
    pub pre_flush_pump: bool,
    /// How late the connection's timer fires (the Swift timer's leeway).
    pub timer_late_us: u64,
    /// Audio (the 0xDA lane) at this priority: `audio_bytes` packets at `audio_pps` while sound
    /// plays, 1 a second in silence (DTX), alternating (sound µs, silence µs) when `audio_dtx` is
    /// set; a packet is dropped whole while the stream holds more than `audio_cap` unsent bytes
    /// (`AudioStreamSender`'s backlog cap).
    pub audio: Option<StreamPriority>,
    pub audio_pps: u64,
    pub audio_bytes: usize,
    pub audio_dtx: Option<(u64, u64)>,
    pub audio_cap: u64,
    /// A bulk transfer (the 0xDB lane, a normal stream): (start µs, bytes); its stream is opened
    /// before video's when `bulk_first`.
    pub bulk: Option<(u64, usize)>,
    pub bulk_first: bool,
    /// Normal streams take turns (`round_robin`).
    pub round_robin: bool,
    /// Power save on the Viewer's receive side (its access point holds what arrives meanwhile):
    /// awake U(awake) µs, then dozing U(doze) µs. Held data is released at the bottleneck's rate.
    pub viewer_doze: Option<((u64, u64), (u64, u64))>,
    /// Long Wi-Fi stalls: one every U(gap) µs lasting U(len) µs, holding ACKs (the Host's radio),
    /// data (the Viewer's) or both, at random; what arrives meanwhile is released at the end.
    pub stalls: Option<((u64, u64), (u64, u64))>,
    /// The Host application's ceiling on the stack's pacing rate (`Pacer::set_max_rate`, the C
    /// API's `gq_set_max_pacing_rate`) over time, in time order: (from µs, bytes/s; 0 is none).
    pub ceiling: &'static [(u64, u64)],
    /// After each long stall the ceiling drops to (bytes/s) for (µs), as a loss-based pace that
    /// reads the stall as loss would.
    pub stall_ceiling: Option<(u64, u64)>,
    /// Sample the Host's path every this many µs into `WanReport::series` (0: none).
    pub series_us: u64,
    /// Independent random loss Host → Viewer, after the bottleneck (Wi-Fi), as a fraction.
    pub random_loss: f64,
    /// Interference: every U(gap) µs, everything Host → Viewer is lost for U(len) µs.
    pub loss_bursts: Option<((u64, u64), (u64, u64))>,
}

impl Default for WanConfig {
    fn default() -> Self {
        WanConfig {
            seed: 1,
            duration_us: 20_000_000,
            from_us: 0,
            one_way_us: 19_000,
            route_change: None,
            wifi_bytes_s: 7_500_000,
            bottleneck: (1_875_000, 128 * 1024),
            profile: &[],
            variability: None,
            doze: Some(((50_000, 250_000), (20_000, 130_000))),
            train_gap_us: 50,
            frame_bytes: (150_000, 400_000),
            frame_us: 250_000,
            dg_batch: 40,
            dg_us: 100_000,
            datagram: 1150,
            app_pace: (10_000_000, 256 * 1024),
            control_us: 50_000,
            max_packet: 1232,
            pace: true,
            datagram_turn: crate::conn::DATAGRAM_TURN,
            pre_flush_pump: true,
            timer_late_us: 500,
            audio: None,
            audio_pps: 100,
            audio_bytes: 200,
            audio_dtx: Some((4_000_000, 2_000_000)),
            audio_cap: 16_384,
            bulk: None,
            bulk_first: false,
            round_robin: false,
            viewer_doze: None,
            stalls: None,
            ceiling: &[],
            stall_ceiling: None,
            series_us: 0,
            random_loss: 0.0,
            loss_bursts: None,
        }
    }
}

impl WanConfig {
    /// A jittery Wi-Fi LAN, as measured live on 2026-12-05 (Mac Studio Host → MacBook Air Viewer
    /// over Tailscale, both on 6 GHz Wi-Fi): ping min 8–9 ms, median 13–50 ms, p95 35–400 ms, and
    /// stalls of 0.4–1.6 s every few seconds. Here: 8 ms base RTT, a 100 Mbit/s link with a 4 MB
    /// buffer, power save on both radios (awake 2–10 ms, dozing 10–40 ms: control's median round
    /// trip is ~33 ms and the smoothed RTT 3–5 × the minimum), a long stall every 3–8 s, and a
    /// backlogged sender (video frames, datagram batches and a bulk transfer).
    pub fn jittery_lan() -> Self {
        WanConfig {
            one_way_us: 4_000,
            wifi_bytes_s: 50_000_000,
            bottleneck: (12_500_000, 4 << 20),
            doze: Some(((2_000, 10_000), (10_000, 40_000))),
            viewer_doze: Some(((2_000, 10_000), (10_000, 40_000))),
            stalls: Some(((3_000_000, 8_000_000), (400_000, 1_600_000))),
            train_gap_us: 20,
            frame_bytes: (200_000, 600_000),
            frame_us: 100_000,
            dg_batch: 200,
            dg_us: 50_000,
            app_pace: (50_000_000, 256 * 1024),
            bulk: Some((1_000_000, 1 << 30)),
            ..WanConfig::default()
        }
    }
}

/// The Host's path at one moment of a `run_wan`, for a time series.
#[derive(Clone, Copy, Debug, Default)]
pub struct PathSample {
    pub t_us: u64,
    /// The controller's bandwidth estimate (`gq_path_stats`' bandwidth), bytes/s.
    pub bw: u64,
    pub cwnd: u64,
    pub in_flight: u64,
    pub srtt_us: u64,
    pub min_rtt_us: u64,
    pub pacing_rate: u64,
    /// The application's ceiling then (0: none).
    pub ceiling: u64,
    /// Application bytes (video, datagrams, bulk) the Viewer read since the last sample, per second.
    pub goodput: u64,
    /// Bottleneck drops since the last sample.
    pub drops: u64,
}

#[derive(Debug, Default)]
pub struct WanReport {
    pub control_rtts_us: Vec<u64>,
    pub controls_sent: usize,
    pub frames_written: usize,
    pub frames_skipped: usize,
    /// Completed frames' times from write to the Viewer reading their last byte.
    pub frame_us: Vec<u64>,
    pub dg_offered: usize,
    pub dg_delivered: usize,
    /// Datagrams' delay from the application's queue to the Viewer; and for those queued while
    /// video was still unsent (a frame draining).
    pub dg_delay_us: Vec<u64>,
    pub dg_delay_busy_us: Vec<u64>,
    /// What the Host sent while both video and datagrams waited: (datagram bytes, video bytes).
    pub contended: (u64, u64),
    /// Audio packets' delay from write to the Viewer reading them; written; dropped by the cap.
    pub audio_us: Vec<u64>,
    pub audio_sent: usize,
    pub audio_dropped: usize,
    /// When the bulk transfer finished reaching the Viewer, from its start.
    pub bulk_us: Option<u64>,
    /// Dropped from the application's queue (full).
    pub dg_app_dropped: usize,
    pub bottleneck_drops: u64,
    /// Packets `random_loss` dropped.
    pub random_drops: u64,
    pub bottleneck_peak: u64,
    /// Application bytes the Viewer read (video and datagram payloads).
    pub delivered_bytes: u64,
    /// Bulk bytes the Viewer read (not in `delivered_bytes`).
    pub bulk_bytes: u64,
    /// Every `series_us`: the Host's path (`WanConfig::series_us`).
    pub series: Vec<PathSample>,
    /// Long stalls that started in the window.
    pub stalls: usize,
    pub window_us: u64,
    pub host: Stats,
    /// Times the Host's timer fired.
    pub host_wakes: u64,
    pub cwnd: u64,
    pub srtt_us: u64,
    pub pacing_rate: u64,
    pub cc_state: String,
}

fn pct(v: &[u64], f: f64) -> u64 {
    let mut s = v.to_vec();
    s.sort_unstable();
    if s.is_empty() {
        0
    } else {
        s[((s.len() as f64 * f) as usize).min(s.len() - 1)]
    }
}

impl WanReport {
    pub fn control_p(&self, f: f64) -> u64 {
        pct(&self.control_rtts_us, f)
    }

    pub fn frame_p(&self, f: f64) -> u64 {
        pct(&self.frame_us, f)
    }

    pub fn dg_delay_p(&self, f: f64) -> u64 {
        pct(&self.dg_delay_us, f)
    }

    pub fn dg_busy_delay_p(&self, f: f64) -> u64 {
        pct(&self.dg_delay_busy_us, f)
    }

    pub fn audio_p(&self, f: f64) -> u64 {
        pct(&self.audio_us, f)
    }

    /// Datagrams' share, %, of what the Host sent while both waited.
    pub fn dg_share(&self) -> u64 {
        self.contended.0 * 100 / (self.contended.0 + self.contended.1).max(1)
    }

    /// Delivered application bytes per second over the window.
    pub fn goodput(&self) -> u64 {
        self.delivered_bytes * 1_000_000 / self.window_us.max(1)
    }

    /// The same with the bulk lane's bytes.
    pub fn total_goodput(&self) -> u64 {
        (self.delivered_bytes + self.bulk_bytes) * 1_000_000 / self.window_us.max(1)
    }

    pub fn summary(&self) -> String {
        format!(
            "bottleneck drops {} (peak queue {} KB); goodput {} kB/s; control p50 {} p95 {} max {} ms ({}/{}); \
             frames {}/{} done (skipped {}) p50 {} p95 {} max {} ms; datagrams {}/{} (app drops {}, send drops {}, lost {}) \
             delay p50 {} p95 {} ms, while a frame drains p50 {} p95 {} max {} ms, share {} %; \
             audio {}/{} (cap drops {}) p50 {:.1} p95 {:.1} max {:.1} ms; bulk {:?} ms; \
             host paced {} wakes {} pkts {} ptos {}; cwnd {} srtt {} µs pace {} kB/s {}",
            self.bottleneck_drops,
            self.bottleneck_peak / 1024,
            self.goodput() / 1000,
            self.control_p(0.5) / 1000,
            self.control_p(0.95) / 1000,
            self.control_p(1.0) / 1000,
            self.control_rtts_us.len(),
            self.controls_sent,
            self.frame_us.len(),
            self.frames_written,
            self.frames_skipped,
            self.frame_p(0.5) / 1000,
            self.frame_p(0.95) / 1000,
            self.frame_p(1.0) / 1000,
            self.dg_delivered,
            self.dg_offered,
            self.dg_app_dropped,
            self.host.datagrams_dropped_send,
            self.host.datagrams_lost,
            self.dg_delay_p(0.5) / 1000,
            self.dg_delay_p(0.95) / 1000,
            self.dg_busy_delay_p(0.5) / 1000,
            self.dg_busy_delay_p(0.95) / 1000,
            self.dg_busy_delay_p(1.0) / 1000,
            self.dg_share(),
            self.audio_us.len(),
            self.audio_sent,
            self.audio_dropped,
            self.audio_p(0.5) as f64 / 1000.0,
            self.audio_p(0.95) as f64 / 1000.0,
            self.audio_p(1.0) as f64 / 1000.0,
            self.bulk_us.map(|u| u / 1000),
            self.host.paced,
            self.host_wakes,
            self.host.packets_sent,
            self.host.ptos,
            self.cwnd,
            self.srtt_us,
            self.pacing_rate / 1000,
            self.cc_state
        )
    }
}

/// A drop-tail FIFO: serves at `rate` (changed by `profile`), holds at most `buf` bytes.
struct Hop {
    rate: u64,
    buf: u64,
    profile: Vec<(u64, u64)>,
    /// Departure times and sizes of what's queued.
    queue: VecDeque<(u64, u64)>,
    queued: u64,
    busy_until: u64,
}

impl Hop {
    fn new(rate: u64, buf: u64, profile: Vec<(u64, u64)>) -> Self {
        Hop {
            rate,
            buf,
            profile,
            queue: VecDeque::new(),
            queued: 0,
            busy_until: 0,
        }
    }

    /// The rate at `t` and when it next changes.
    fn rate_at(&self, t: u64) -> (u64, u64) {
        let i = self.profile.partition_point(|&(from, _)| from <= t);
        let rate = if i == 0 { self.rate } else { self.profile[i - 1].1 };
        (rate, self.profile.get(i).map_or(u64::MAX, |p| p.0))
    }

    /// Queues `len` bytes arriving at `t`; their departure, or `None` when dropped.
    fn arrive(&mut self, t: u64, len: u64) -> Option<(u64, u64)> {
        while self.queue.front().is_some_and(|&(d, _)| d <= t) {
            self.queued -= self.queue.pop_front().unwrap().1;
        }
        if self.queued + len > self.buf {
            return None;
        }
        let backlog = self.queued + len;
        let (mut at, mut left) = (self.busy_until.max(t), len * 1_000_000);
        loop {
            let (rate, next) = self.rate_at(at);
            if rate > 0 && at.saturating_add(left.div_ceil(rate)) <= next {
                at += left.div_ceil(rate);
                break;
            }
            left = left.saturating_sub((next - at) * rate);
            at = next;
        }
        self.busy_until = at;
        self.queue.push_back((at, len));
        self.queued += len;
        Some((at, backlog))
    }
}

/// Power save: what arrives while dozing waits for the wake.
struct Doze {
    awake: (u64, u64),
    doze: (u64, u64),
    /// The current or next doze: [start, end).
    start: u64,
    end: u64,
}

struct WanLink {
    q: VecDeque<(u64, usize, [u8; 1500])>,
    hops: Vec<Hop>,
    delay: u64,
    route_change: Option<(u64, u64)>,
    doze: Option<Doze>,
    /// Long stalls at the receiving end, [start, end) in time order: what arrives is held to the end.
    stalls: Vec<(u64, u64)>,
    train_gap: u64,
    /// Held packets are released at this rate (bytes/s) when it isn't 0, else `train_gap` apart.
    train_rate: u64,
    rng: Rng,
    /// Random loss: its generator, and the threshold a draw drops a packet under.
    loss: Option<(Rng, u64)>,
    /// Interference bursts, [start, end) in time order: what leaves the bottleneck then is lost.
    loss_bursts: Vec<(u64, u64)>,
    last_at: u64,
    from: u64,
    drops: u64,
    random_drops: u64,
    peak: u64,
}

impl WanLink {
    fn uniform(rng: &mut Rng, (lo, hi): (u64, u64)) -> u64 {
        lo + rng.next() % (hi - lo + 1)
    }

    fn send(&mut self, now: u64, pkt: &[u8]) {
        let len = pkt.len() as u64;
        let mut t = now;
        let last = self.hops.len().saturating_sub(1);
        for (i, h) in self.hops.iter_mut().enumerate() {
            let Some((at, backlog)) = h.arrive(t, len) else {
                if now >= self.from {
                    self.drops += 1;
                }
                return;
            };
            if i == last && now >= self.from {
                self.peak = self.peak.max(backlog);
            }
            t = at;
        }
        let i = self.loss_bursts.partition_point(|&(s, _)| s <= t);
        if i > 0 && t < self.loss_bursts[i - 1].1 {
            if now >= self.from {
                self.random_drops += 1;
            }
            return;
        }
        if let Some((rng, threshold)) = &mut self.loss
            && rng.next() < *threshold
        {
            if now >= self.from {
                self.random_drops += 1;
            }
            return;
        }
        let delay = match self.route_change {
            Some((from, d)) if now >= from => d,
            _ => self.delay,
        };
        let mut at = t + delay;
        let gap = (len * 1_000_000).checked_div(self.train_rate).unwrap_or(self.train_gap);
        at = self.dozed(at, gap);
        // A doze's release can land in a stall, and a stall's in a doze.
        let i = self.stalls.partition_point(|&(s, _)| s <= at);
        if i > 0 && at < self.stalls[i - 1].1 {
            at = self.dozed(self.stalls[i - 1].1.max(self.last_at + gap), gap);
        }
        at = at.max(self.last_at);
        self.last_at = at;
        let mut b = [0u8; 1500];
        b[..pkt.len()].copy_from_slice(pkt);
        self.q.push_back((at, pkt.len(), b));
    }

    fn next_at(&self) -> Option<u64> {
        self.q.front().map(|p| p.0)
    }

    /// When a packet reaching the receiver at `at` is delivered, given power save.
    fn dozed(&mut self, at: u64, gap: u64) -> u64 {
        let Some(d) = &mut self.doze else { return at };
        while at >= d.end {
            d.start = d.end + Self::uniform(&mut self.rng, d.awake);
            d.end = d.start + Self::uniform(&mut self.rng, d.doze);
        }
        if at >= d.start {
            d.end.max(self.last_at + gap)
        } else {
            at
        }
    }
}

/// The Host application's datagram queue and pacer, as `QUICTransport.pumpDatagrams` has them:
/// it feeds the stack only while `datagram_room` > 0 and its own bucket holds tokens.
struct AppPump {
    /// Enqueue time, and whether video was still unsent then.
    ring: VecDeque<(u64, bool)>,
    tokens: i64,
    refill: u64,
    timer: Option<u64>,
    rate: i64,
    burst: i64,
    fed: usize,
}

impl AppPump {
    fn pump<C: Controller>(&mut self, host: &mut Connection<C>, now: u64, payload: &mut [u8]) {
        if self.ring.is_empty() {
            return;
        }
        self.tokens = (self.tokens + ((now - self.refill) as i64 * self.rate / 1_000_000)).min(self.burst);
        self.refill = now;
        while self.tokens > 0 && host.datagram_room() > 0 {
            let Some((t, busy)) = self.ring.pop_front() else { break };
            payload[..8].copy_from_slice(&t.to_le_bytes());
            payload[8] = busy as u8;
            self.tokens -= payload.len() as i64;
            host.send_datagram(now, payload);
            self.fed += 1;
        }
        if !self.ring.is_empty() && self.tokens <= 0 && self.timer.is_none() {
            let wait = ((1 - self.tokens + 1200) * 1_000_000 / self.rate).max(1000) as u64;
            self.timer = Some(now + wait);
        }
    }
}

/// The long stalls over the run (`WanConfig::stalls`): [start, end) holding (ACKs to the Host, data
/// to the Viewer).
type Spans = Vec<(u64, u64)>;

fn stall_schedule(cfg: &WanConfig) -> (Spans, Spans) {
    let (mut up, mut down) = (Vec::new(), Vec::new());
    let Some((gap, len)) = cfg.stalls else {
        return (up, down);
    };
    let mut rng = Rng(cfg.seed ^ 0x057a_11ed);
    let mut t = WanLink::uniform(&mut rng, gap);
    while t < cfg.duration_us {
        let end = t + WanLink::uniform(&mut rng, len);
        match rng.next() % 3 {
            0 => up.push((t, end)),
            1 => down.push((t, end)),
            _ => {
                up.push((t, end));
                down.push((t, end));
            }
        }
        t = end + WanLink::uniform(&mut rng, gap);
    }
    (up, down)
}

/// Interference bursts over the run (`WanConfig::loss_bursts`).
fn burst_schedule(cfg: &WanConfig) -> Spans {
    let mut out = Vec::new();
    let Some((gap, len)) = cfg.loss_bursts else {
        return out;
    };
    let mut rng = Rng(cfg.seed ^ 0xb125_7000);
    let mut t = WanLink::uniform(&mut rng, gap);
    while t < cfg.duration_us {
        let end = t + WanLink::uniform(&mut rng, len);
        out.push((t, end));
        t = end + WanLink::uniform(&mut rng, gap);
    }
    out
}

/// The application's ceiling at `t`: `ceiling`'s, or a lower one after a stall (`stall_ceiling`).
fn ceiling_at(cfg: &WanConfig, stalls: &[(u64, u64)], t: u64) -> u64 {
    let base = cfg
        .ceiling
        .iter()
        .take_while(|&&(from, _)| from <= t)
        .last()
        .map_or(0, |c| c.1);
    let after_stall = cfg.stall_ceiling.and_then(|(rate, hold)| {
        let i = stalls.partition_point(|&(_, end)| end <= t);
        (i > 0 && t < stalls[i - 1].1 + hold).then_some(rate)
    });
    match (base, after_stall) {
        (0, Some(r)) => r,
        (b, Some(r)) => b.min(r),
        (b, None) => b,
    }
}

/// The bottleneck's rate over the run: `profile`, varied per epoch by `variability`.
fn bottleneck_profile(cfg: &WanConfig) -> Vec<(u64, u64)> {
    let Some(((e_lo, e_hi), (lo, hi))) = cfg.variability else {
        return cfg.profile.to_vec();
    };
    let base = |t: u64| {
        cfg.profile
            .iter()
            .take_while(|&&(from, _)| from <= t)
            .last()
            .map_or(cfg.bottleneck.0, |p| p.1)
    };
    let mut rng = Rng(cfg.seed ^ 0xce11);
    let (mut out, mut t) = (Vec::new(), 0u64);
    while t < cfg.duration_us + 1_000_000 {
        let pct = WanLink::uniform(&mut rng, (lo, hi));
        out.push((t, base(t) * pct / 100));
        let next = t + WanLink::uniform(&mut rng, (e_lo, e_hi));
        // A profile change inside the epoch starts a new one there.
        t = cfg
            .profile
            .iter()
            .map(|p| p.0)
            .find(|&f| f > t && f < next)
            .unwrap_or(next);
    }
    out
}

pub fn run_wan(cfg: &WanConfig) -> WanReport {
    let (hk, vk) = test_keys(b"sim").expect("AES instructions");
    let mds = cfg.max_packet as u64;
    let mut host = Connection::with_controller(hk, cfg.max_packet, DeliveryRate::new(mds));
    let mut viewer = Connection::with_controller(vk, cfg.max_packet, DeliveryRate::new(mds));
    host.round_robin = cfg.round_robin;
    // Video on a bidirectional normal stream the Host opens, as `QUICTransport` does (both ends of
    // a pre-keyed pair are servers, so the fixed unidirectional VIDEO stream doesn't apply); the
    // bulk lane's before or after it, the audio lane's after.
    let bulk_early = (cfg.bulk.is_some() && cfg.bulk_first).then(|| host.open_stream(true, StreamPriority::Normal));
    let video = host.open_stream(true, StreamPriority::Normal).expect("a stream");
    let bulk = match bulk_early {
        Some(id) => id,
        None => cfg.bulk.and_then(|_| host.open_stream(true, StreamPriority::Normal)),
    };
    let audio = cfg.audio.and_then(|p| host.open_stream(true, p));
    let audio_msg = vec![0xa0u8; cfg.audio_bytes];
    let (mut audio_written, mut audio_read) = (0u64, 0u64);
    let mut audio_q: VecDeque<(u64, u64)> = VecDeque::new();
    let mut next_audio = 5_000u64;
    let (mut bulk_written, mut bulk_read) = (false, 0usize);
    host.pacer.enabled = cfg.pace;
    viewer.pacer.enabled = cfg.pace;
    host.datagram_turn = cfg.datagram_turn;
    let mut rng = Rng(cfg.seed.wrapping_mul(0x2545_F491_4F6C_DD1D));
    let doze = |d: Option<((u64, u64), (u64, u64))>| {
        d.map(|(awake, doze)| Doze {
            awake,
            doze,
            start: 0,
            end: 0,
        })
    };
    let (up_stalls, down_stalls) = stall_schedule(cfg);
    let mut all_stalls: Vec<(u64, u64)> = up_stalls.iter().chain(&down_stalls).copied().collect();
    all_stalls.sort_unstable();
    all_stalls.dedup();
    let mut down = WanLink {
        q: VecDeque::new(),
        hops: vec![
            Hop::new(cfg.wifi_bytes_s, u64::MAX / 4, Vec::new()),
            Hop::new(cfg.bottleneck.0, cfg.bottleneck.1, bottleneck_profile(cfg)),
        ],
        delay: cfg.one_way_us,
        route_change: cfg.route_change,
        doze: doze(cfg.viewer_doze),
        stalls: down_stalls,
        loss_bursts: burst_schedule(cfg),
        train_gap: 0,
        train_rate: cfg.bottleneck.0,
        rng: Rng(cfg.seed ^ 0x5eed),
        loss: (cfg.random_loss > 0.0).then_some((Rng(cfg.seed ^ 0x1055), (cfg.random_loss * u64::MAX as f64) as u64)),
        last_at: 0,
        from: cfg.from_us,
        drops: 0,
        random_drops: 0,
        peak: 0,
    };
    let mut up = WanLink {
        q: VecDeque::new(),
        hops: Vec::new(),
        delay: cfg.one_way_us,
        route_change: cfg.route_change,
        doze: doze(cfg.doze),
        stalls: up_stalls,
        train_gap: cfg.train_gap_us,
        train_rate: 0,
        rng: Rng(cfg.seed ^ 0xd02e),
        loss: None,
        loss_bursts: Vec::new(),
        last_at: 0,
        from: u64::MAX,
        drops: 0,
        random_drops: 0,
        peak: 0,
    };
    let mut r = WanReport {
        window_us: cfg.duration_us - cfg.from_us,
        stalls: all_stalls.iter().filter(|s| s.0 >= cfg.from_us).count(),
        ..WanReport::default()
    };
    let mut ceiling = 0u64;
    let (mut next_sample, mut sampled_bytes, mut sampled_drops) = (cfg.series_us, 0u64, 0u64);
    let mut payload = vec![0xd6u8; cfg.datagram.max(9)];
    let mut buf = [0u8; 1500];
    let frame = vec![0x56u8; cfg.frame_bytes.1 as usize];
    // Frames in flight: (stream offset of their end, when written).
    let mut frames: VecDeque<(u64, u64)> = VecDeque::new();
    let (mut video_written, mut video_read) = (0u64, 0u64);
    // The application's datagram queue and pacer.
    const RING: usize = 32_768;
    let mut app = AppPump {
        ring: VecDeque::new(),
        tokens: cfg.app_pace.1 as i64,
        refill: 0,
        timer: None,
        rate: cfg.app_pace.0 as i64,
        burst: cfg.app_pace.1 as i64,
        fed: 0,
    };
    let (mut next_frame, mut next_dg, mut next_ctl) = (0u64, 50_000u64, 10_000u64);
    let mut line = Vec::with_capacity(128);
    let mut now = 0u64;
    let end = cfg.duration_us;
    while now < end {
        let counting = now >= cfg.from_us;
        let mut pump = false;
        // The Host's application.
        if now >= next_frame {
            if host.stream_unsent(video) > 0 {
                r.frames_skipped += counting as usize;
            } else {
                let n = WanLink::uniform(&mut rng, cfg.frame_bytes) as usize;
                host.stream_write(video, &frame[..n]);
                video_written += n as u64;
                frames.push_back((video_written, now));
                r.frames_written += counting as usize;
            }
            next_frame += cfg.frame_us;
        }
        if now >= next_dg {
            let busy = host.stream_unsent(video) > 0;
            for _ in 0..cfg.dg_batch {
                if app.ring.len() == RING {
                    app.ring.pop_front();
                    r.dg_app_dropped += counting as usize;
                }
                app.ring.push_back((now, busy));
            }
            r.dg_offered += cfg.dg_batch * counting as usize;
            next_dg += cfg.dg_us;
            pump = true;
        }
        if let Some(id) = audio
            && now >= next_audio
        {
            let sound = cfg.audio_dtx.is_none_or(|(on, off)| now % (on + off) < on);
            if host.stream_unsent(id) > cfg.audio_cap {
                r.audio_dropped += counting as usize;
            } else {
                host.stream_write(id, &audio_msg);
                audio_written += audio_msg.len() as u64;
                audio_q.push_back((audio_written, now));
                r.audio_sent += counting as usize;
            }
            next_audio += if sound { 1_000_000 / cfg.audio_pps } else { 1_000_000 };
        }
        if let (Some(id), Some((start, bytes))) = (bulk, cfg.bulk)
            && !bulk_written
            && now >= start
        {
            host.stream_write(id, &vec![0xdbu8; bytes]);
            bulk_written = true;
        }
        if now >= next_ctl {
            let mut msg = format!("P{now} ");
            while msg.len() < 99 {
                msg.push('.');
            }
            msg.push('\n');
            host.write_control(msg.as_bytes());
            r.controls_sent += counting as usize;
            next_ctl += cfg.control_us;
        }
        // Deliveries.
        while down.next_at().is_some_and(|t| t <= now) {
            let (_, n, mut b) = down.q.pop_front().unwrap();
            viewer.recv(now, &mut b[..n]);
        }
        let mut stepped = false;
        while up.next_at().is_some_and(|t| t <= now) {
            let (_, n, mut b) = up.q.pop_front().unwrap();
            host.recv(now, &mut b[..n]);
            stepped = true;
        }
        // The Viewer's application: video, datagrams, control echoes.
        let n = viewer.stream_readable(video).len();
        if n > 0 {
            viewer.stream_consume(video, n);
            video_read += n as u64;
            if counting {
                r.delivered_bytes += n as u64;
            }
            while frames.front().is_some_and(|&(e, _)| e <= video_read) {
                let (_, t) = frames.pop_front().unwrap();
                if t >= cfg.from_us {
                    r.frame_us.push(now - t);
                }
            }
        }
        if let Some(id) = audio {
            let n = viewer.stream_readable(id).len();
            if n > 0 {
                viewer.stream_consume(id, n);
                audio_read += n as u64;
                while audio_q.front().is_some_and(|&(e, _)| e <= audio_read) {
                    let (_, t) = audio_q.pop_front().unwrap();
                    if t >= cfg.from_us {
                        r.audio_us.push(now - t);
                    }
                }
            }
        }
        if let (Some(id), Some((start, bytes))) = (bulk, cfg.bulk) {
            let n = viewer.stream_readable(id).len();
            if n > 0 {
                viewer.stream_consume(id, n);
                bulk_read += n;
                if counting {
                    r.bulk_bytes += n as u64;
                }
                if bulk_read >= bytes && r.bulk_us.is_none() {
                    r.bulk_us = Some(now - start);
                }
            }
        }
        while let Some(n) = viewer.recv_datagram(&mut buf) {
            let t = u64::from_le_bytes(buf[..8].try_into().unwrap());
            if t >= cfg.from_us {
                r.dg_delay_us.push(now - t);
                if buf[8] != 0 {
                    r.dg_delay_busy_us.push(now - t);
                }
            }
            if counting {
                r.dg_delivered += 1;
                r.delivered_bytes += n as u64;
            }
        }
        while let Some(i) = viewer.control_readable().iter().position(|&b| b == b'\n') {
            line.clear();
            line.extend_from_slice(&viewer.control_readable()[..i]);
            viewer.consume_control(i + 1);
            if let Some(t) = line.split(|&b| b == b' ').next().and_then(|f| line_number(f, b'P')) {
                viewer.write_control(format!("E{t}\n").as_bytes());
            }
        }
        while let Some(i) = host.control_readable().iter().position(|&b| b == b'\n') {
            if let Some(t) = line_number(&host.control_readable()[..i], b'E')
                && t >= cfg.from_us
            {
                r.control_rtts_us.push(now - t);
            }
            host.consume_control(i + 1);
        }
        // Timers.
        if host.timeout().is_some_and(|t| t <= now) {
            host.on_timeout(now);
            r.host_wakes += counting as u64;
            stepped = true;
        }
        if viewer.timeout().is_some_and(|t| t <= now) {
            viewer.on_timeout(now);
        }
        // The application's pacing ceiling.
        let c = ceiling_at(cfg, &all_stalls, now);
        if c != ceiling {
            ceiling = c;
            host.pacer.set_max_rate(c);
        }
        // What the Host sends this step while both video and datagrams wait.
        let in_stack = app.fed as u64 - host.stats.datagrams_sent - host.stats.datagrams_dropped_send;
        let contended = counting && host.stream_unsent(video) > 0 && (!app.ring.is_empty() || in_stack > 0);
        let (dg0, video0) = (host.stats.datagrams_sent, video_written - host.stream_unsent(video));
        // A step of the connection pumps before it flushes (`onBeforeFlush`) when the application
        // set that up, and after (`onAfterStep` → `refreshAfterStep`) while the pump's own timer
        // isn't armed; a new batch or the pump's timer pumps too.
        let app_timer_due = app.timer.is_some_and(|t| t <= now);
        if app_timer_due {
            app.timer = None;
        }
        let pump_now = pump || app_timer_due || (stepped && app.timer.is_none());
        if cfg.pre_flush_pump && pump_now {
            app.pump(&mut host, now, &mut payload);
        }
        while let Some(n) = host.poll_transmit(now, &mut buf) {
            down.send(now, &buf[..n]);
        }
        if pump_now {
            app.pump(&mut host, now, &mut payload);
        }
        for (c, l) in [(&mut host, &mut down), (&mut viewer, &mut up)] {
            while let Some(n) = c.poll_transmit(now, &mut buf) {
                l.send(now, &buf[..n]);
            }
        }
        if contended {
            r.contended.0 += (host.stats.datagrams_sent - dg0) * cfg.datagram as u64;
            r.contended.1 += video_written - host.stream_unsent(video) - video0;
        }
        if cfg.series_us > 0 && now >= next_sample {
            let bytes = r.delivered_bytes + r.bulk_bytes;
            r.series.push(PathSample {
                t_us: now,
                bw: host.rec.cc.bandwidth(),
                cwnd: host.rec.cc.window(),
                in_flight: host.rec.bytes_in_flight,
                srtt_us: host.rec.smoothed_rtt,
                min_rtt_us: host.rec.min_rtt,
                pacing_rate: host.pacer.rate(),
                ceiling,
                goodput: (bytes - sampled_bytes) * 1_000_000 / cfg.series_us,
                drops: down.drops - sampled_drops,
            });
            sampled_bytes = bytes;
            sampled_drops = down.drops;
            next_sample += cfg.series_us;
        }
        let late = cfg.timer_late_us;
        let next = [
            down.next_at(),
            up.next_at(),
            host.timeout().map(|t| t.max(now) + late),
            viewer.timeout().map(|t| t.max(now) + late),
            Some(next_frame),
            Some(next_dg),
            Some(next_ctl),
            audio.map(|_| next_audio),
            app.timer,
            (cfg.series_us > 0).then_some(next_sample),
        ]
        .into_iter()
        .flatten()
        .min()
        .unwrap_or(end);
        now = next.max(now + 1);
    }
    r.bottleneck_drops = down.drops;
    r.random_drops = down.random_drops;
    r.bottleneck_peak = down.peak;
    r.host = host.stats;
    r.cwnd = host.rec.cc.window();
    r.srtt_us = host.rec.smoothed_rtt;
    r.pacing_rate = host.pacer.rate();
    r.cc_state = host.rec.cc.describe();
    r
}

#[cfg(test)]
mod tests {
    use super::*;

    fn summary(r: &Report) -> String {
        format!(
            "control median {:?} µs p95 {:?} µs ({} of {} pings); datagrams on time {}, received {}; host {:?}; cwnd {} srtt {}",
            r.rtt_percentile(0.5),
            r.rtt_percentile(0.95),
            r.rtts_us.len(),
            r.pings_sent,
            r.on_time,
            r.received,
            r.host,
            r.final_cwnd,
            r.srtt_us
        )
    }

    fn rate(c: Config) -> Config {
        Config {
            cc: Cc::DeliveryRate,
            warm: true,
            ..c
        }
    }

    #[test]
    fn no_loss_delivers_and_control_stays_near_the_round_trip() {
        for cc in [Cc::NewReno, Cc::DeliveryRate] {
            let r = run(&Config {
                cc,
                warm: true,
                ..Config::default()
            });
            eprintln!("no loss {cc:?}: {}", summary(&r));
            assert_eq!(r.rtts_us.len(), r.pings_sent);
            assert!(r.rtt_percentile(0.95).unwrap() < 30_000, "{}", summary(&r));
            assert_eq!(r.on_time, 12_000, "{}", summary(&r));
        }
    }

    /// The point of the stack: control near the round trip under a datagram flood with loss, with
    /// either controller.
    #[test]
    fn control_under_a_datagram_flood_with_loss() {
        for cc in [Cc::NewReno, Cc::DeliveryRate] {
            for loss in [0.01, 0.03] {
                for seed in 1..=3 {
                    let r = run(&Config {
                        loss,
                        seed,
                        cc,
                        warm: true,
                        ..Config::default()
                    });
                    eprintln!("{cc:?} loss {loss} seed {seed}: {}", summary(&r));
                    assert!(r.rtt_percentile(0.5).unwrap() < 30_000, "{}", summary(&r));
                    assert!(r.rtt_percentile(0.95).unwrap() < 60_000, "{}", summary(&r));
                    assert!(r.rtts_us.len() + 2 >= r.pings_sent, "{}", summary(&r));
                }
            }
        }
    }

    /// The delivery-rate controller loses only what the link drops (plus a little), warm.
    #[test]
    fn delivery_rate_keeps_datagrams_flowing_through_random_loss() {
        for (loss, rate_bytes_s, count, min) in [
            (0.01, 50_000_000, 12_000, 11_800),
            (0.03, 50_000_000, 12_000, 11_500),
            (0.01, 500_000, 1000, 980),
            (0.01, 250_000, 1000, 980),
        ] {
            for seed in 1..=2 {
                let r = run(&rate(Config {
                    loss,
                    rate_bytes_s,
                    count,
                    seed,
                    ..Config::default()
                }));
                eprintln!("rate {rate_bytes_s} loss {loss} seed {seed}: {}", summary(&r));
                assert!(r.on_time >= min, "{}", summary(&r));
            }
        }
    }

    /// NewReno reads random loss as congestion (README: Mathis's estimate), so a flood mostly
    /// drops. Pinned so a change to it is noticed.
    #[test]
    fn newreno_drops_most_of_a_flood_under_random_loss() {
        let r = run(&Config {
            loss: 0.01,
            warm: true,
            ..Config::default()
        });
        assert!(r.on_time < 1200, "{}", summary(&r));
    }

    /// A thin link: 5 MB/s with one bandwidth-delay product of buffer (100 KB at 20 ms), 50 MB/s
    /// offered. The window must settle near the path's capacity, not fill the buffer with seconds
    /// of datagrams ahead of control.
    #[test]
    fn bottleneck_keeps_control_near_the_round_trip() {
        for cc in [Cc::NewReno, Cc::DeliveryRate] {
            for loss in [0.0, 0.01] {
                let r = run(&Config {
                    cc,
                    loss,
                    warm: true,
                    bottleneck: Some((5_000_000, 100_000)),
                    ..Config::default()
                });
                eprintln!("bottleneck {cc:?} loss {loss}: {} {}", summary(&r), r.cc_state);
                // Sending control first can't skip a queue inside the link: DeliveryRate's gain of 2
                // keeps up to one BDP (20 ms) queued there (BBR's probe cycles, left out, would drain
                // it), and a lost control packet costs a round trip more. So: two round trips plus
                // the queue.
                assert!(r.rtt_percentile(0.95).unwrap() < 80_000, "{}", summary(&r));
                // While the round sends (~0.28 s), the link carries ~1,200 datagrams. NewReno gets half
                // of that with no loss and, as Mathis predicts, little with random loss.
                if cc == Cc::DeliveryRate || loss == 0.0 {
                    assert!(r.on_time > 500, "{}", summary(&r));
                }
                if cc == Cc::DeliveryRate {
                    // At most 2 × BDP plus the startup gain's slack.
                    assert!(r.final_cwnd < 300_000, "{}", summary(&r));
                }
            }
        }
    }

    #[test]
    fn deterministic() {
        for cc in [Cc::NewReno, Cc::DeliveryRate] {
            let a = run(&Config {
                loss: 0.02,
                seed: 5,
                cc,
                ..Config::default()
            });
            let b = run(&Config {
                loss: 0.02,
                seed: 5,
                cc,
                ..Config::default()
            });
            assert_eq!(
                (a.rtts_us, a.on_time, a.host.packets_sent),
                (b.rtts_us, b.on_time, b.host.packets_sent)
            );
        }
    }

    /// The measured cellular path (`WanConfig`), its capacity varying ±50 % over 10–50 ms epochs
    /// (a paced 15 Mbit/s stream still loses nothing through it, as measured): unpaced, the stack
    /// dumps windows at Wi-Fi rate into the 128 KB buffer, and the max filter's peaks (the window
    /// reached 150–230 KB) overfill it. Paced, half the loss, control and frames faster, the same
    /// goodput.
    #[test]
    fn measured_cellular_path_pacing_halves_burst_loss() {
        let (mut drops, mut goodput, mut frames95, mut dgs) = ([0u64; 2], [0u64; 2], [0u64; 2], [0usize; 2]);
        for seed in 1..=5 {
            let mut ctl = [0u64; 2];
            for (i, pace) in [false, true].into_iter().enumerate() {
                let r = run_wan(&WanConfig {
                    seed,
                    pace,
                    variability: Some(((10_000, 50_000), (50, 150))),
                    ..WanConfig::default()
                });
                eprintln!("seed {seed} pace {pace}: {}", r.summary());
                assert!(r.frame_us.len() + 2 >= r.frames_written, "{}", r.summary());
                // Only the last 300 ms of pings may still be out when the run ends.
                assert!(r.control_rtts_us.len() + 6 >= r.controls_sent, "{}", r.summary());
                drops[i] += r.bottleneck_drops;
                goodput[i] += r.goodput();
                frames95[i] += r.frame_p(0.95);
                dgs[i] += r.dg_delivered;
                ctl[i] = r.control_p(0.5);
            }
            assert!(ctl[1] + 8_000 < ctl[0], "seed {seed}: control p50 {ctl:?} µs");
        }
        assert!(drops[1] * 10 < drops[0] * 6, "bottleneck drops {drops:?}");
        assert!(goodput[1] * 100 >= goodput[0] * 99, "goodput {goodput:?}");
        assert!(frames95[1] < frames95[0], "frame p95 sums {frames95:?}");
        assert!(dgs[1] * 1000 >= dgs[0] * 995, "datagrams {dgs:?}");
    }

    /// The same path at a steady 15 Mbit/s: little loss either way (the window, 2 × BDP = 143 KB,
    /// fits the buffer), but pacing still drains the queue control waits behind, and its timer
    /// wakes stay few.
    #[test]
    fn measured_cellular_path_at_a_steady_rate() {
        for seed in 1..=3 {
            let [a, b] = [false, true].map(|pace| {
                run_wan(&WanConfig {
                    seed,
                    pace,
                    ..WanConfig::default()
                })
            });
            eprintln!("seed {seed}:\n  unpaced {}\n  paced   {}", a.summary(), b.summary());
            assert!(b.bottleneck_drops <= a.bottleneck_drops.max(45), "{}", b.summary());
            assert!(b.control_p(0.5) + 5_000 < a.control_p(0.5), "{}", b.summary());
            assert!(b.goodput() * 100 >= a.goodput() * 98, "{}", b.summary());
            assert!(b.host_wakes < 50 * 20, "{} wakes in 20 s", b.host_wakes);
        }
    }

    /// A LAN: 1 Gbit/s, 1 ms RTT, ~100 MB/s of datagrams plus 2 MB video frames offered. Pacing
    /// keeps the throughput (its bursts are 4 ms of rate, up to 256 KB).
    #[test]
    fn lan_rate_flood_keeps_its_throughput() {
        let lan = |pace| WanConfig {
            pace,
            duration_us: 2_000_000,
            one_way_us: 500,
            wifi_bytes_s: 1_000_000_000,
            bottleneck: (125_000_000, 2_000_000),
            doze: None,
            frame_bytes: (2_000_000, 2_000_000),
            frame_us: 40_000,
            dg_batch: 400,
            dg_us: 10_000,
            app_pace: (100_000_000, 256 * 1024),
            ..WanConfig::default()
        };
        let (a, b) = (run_wan(&lan(false)), run_wan(&lan(true)));
        eprintln!("unpaced {}\npaced   {}", a.summary(), b.summary());
        assert!(
            b.goodput() * 100 >= a.goodput() * 99,
            "{} vs {}",
            b.goodput(),
            a.goodput()
        );
        assert!(b.frame_p(0.5) <= a.frame_p(0.5) + 2_000);
        assert_eq!(b.dg_delivered, a.dg_delivered);
    }

    /// Wave 1b: video frames and datagram batches at once on the measured path. Pumped only after
    /// each flush with video first (Wave 1), datagrams got nothing while a frame drained and
    /// waited it out; pumped before the flush, taking turns a packet each, they get a share while
    /// it drains, at a third of the delay, none dropped, frames a little slower.
    #[test]
    fn measured_cellular_path_datagrams_share_a_draining_frame() {
        let run = |seed, turn, pre_flush_pump| {
            run_wan(&WanConfig {
                seed,
                datagram_turn: turn,
                pre_flush_pump,
                ..WanConfig::default()
            })
        };
        let (mut busy95, mut frame95) = ([0u64; 2], [0u64; 2]);
        for seed in 1..=5 {
            let (a, b) = (run(seed, 0, false), run(seed, crate::conn::DATAGRAM_TURN, true));
            eprintln!(
                "seed {seed}:\n  video first {}\n  turns       {}",
                a.summary(),
                b.summary()
            );
            assert_eq!(a.dg_share(), 0, "{}", a.summary());
            // 22–24 % at Wave 1b; 14–15 % since the ACK-aggregation allowance (Wave 2c) lets video
            // use the link through power-save ACK holds (+13 % goodput): the datagrams' delay while
            // a frame drains is the same (p95 201 → 194 ms over 10 seeds).
            assert!(b.dg_share() >= 12, "{}", b.summary());
            assert_eq!(b.host.datagrams_dropped_send, 0, "{}", b.summary());
            assert_eq!(b.dg_app_dropped, 0, "{}", b.summary());
            // The last batches (40 every 100 ms) can still be queued or in flight when the run
            // ends; since the window carries an ACK-aggregation allowance (Wave 2c), up to two.
            assert!(b.dg_delivered + 2 * 40 >= a.dg_delivered, "{}", b.summary());
            busy95[0] += a.dg_busy_delay_p(0.95);
            busy95[1] += b.dg_busy_delay_p(0.95);
            frame95[0] += a.frame_p(0.95);
            frame95[1] += b.frame_p(0.95);
        }
        // Turns kept their delay with the ACK-aggregation allowance (Wave 2c: 998 → 985 ms over the
        // 5 seeds), while video first halved (3742 → 1870 ms) as frames drain faster.
        assert!(
            busy95[1] * 3 < busy95[0] * 2 && busy95[1] < 5 * 210_000,
            "datagram p95 while a frame drains {busy95:?}"
        );
        assert!(frame95[1] * 100 < frame95[0] * 125, "frame p95 {frame95:?}");
    }

    /// Wave 2: audio (100 packets a second of 200 B while sound plays, 1 a second in silence) on
    /// the measured path beside video, datagrams and control. On a real-time stream it leaves
    /// control half its window reserve and its pacer borrow; control is no slower, frames and
    /// datagrams are as they were, and audio stays close to where control priority had it (the
    /// lane's priority before) and ahead of a normal stream.
    #[test]
    fn measured_cellular_path_audio_on_a_realtime_stream() {
        let run = |seed, p| {
            run_wan(&WanConfig {
                seed,
                audio: Some(p),
                ..WanConfig::default()
            })
        };
        let mut sum = [[0u64; 5]; 3];
        for seed in 1..=5 {
            for (i, p) in [
                StreamPriority::Control,
                StreamPriority::RealTime,
                StreamPriority::Normal,
            ]
            .into_iter()
            .enumerate()
            {
                let r = run(seed, p);
                eprintln!("seed {seed} audio {p:?}: {}", r.summary());
                assert_eq!(r.audio_dropped, 0, "{}", r.summary());
                assert!(r.audio_us.len() + 30 >= r.audio_sent, "{}", r.summary());
                for (k, v) in [
                    r.control_p(0.5),
                    r.control_p(0.95),
                    r.audio_p(0.95),
                    r.frame_p(0.95),
                    r.dg_busy_delay_p(0.95),
                ]
                .into_iter()
                .enumerate()
                {
                    sum[i][k] += v;
                }
            }
        }
        let [control, realtime, normal] = sum;
        assert!(
            realtime[0] <= control[0] + 5 * 1_000,
            "control p50 {realtime:?} vs {control:?}"
        );
        assert!(
            realtime[1] <= control[1] + 5 * 2_000,
            "control p95 {realtime:?} vs {control:?}"
        );
        assert!(
            realtime[2] * 100 <= control[2] * 130,
            "audio p95 {realtime:?} vs {control:?}"
        );
        assert!(realtime[2] < normal[2], "audio p95 {realtime:?} vs normal {normal:?}");
        assert!(
            realtime[3] * 100 <= control[3] * 103,
            "frame p95 {realtime:?} vs {control:?}"
        );
        assert!(
            realtime[4] * 100 <= control[4] * 105,
            "datagram p95 {realtime:?} vs {control:?}"
        );
    }

    #[test]
    fn measured_path_is_deterministic() {
        let cfg = WanConfig {
            variability: Some(((10_000, 50_000), (50, 150))),
            duration_us: 5_000_000,
            ..WanConfig::default()
        };
        let (a, b) = (run_wan(&cfg), run_wan(&cfg));
        assert_eq!(
            (a.control_rtts_us, a.frame_us, a.bottleneck_drops, a.host.packets_sent),
            (b.control_rtts_us, b.frame_us, b.bottleneck_drops, b.host.packets_sent)
        );
    }

    /// Wave 2c: the jittery Wi-Fi LAN of the 2026-12-05 live run (`WanConfig::jittery_lan`): both
    /// radios dozing so the smoothed RTT sits at 3–5 × the 8 ms minimum, a 0.4–1.6 s stall every
    /// 3–8 s, a backlogged sender. With a window of 2 × bandwidth × min RTT the estimate spiralled
    /// to the 4-packet floor within a second and stayed there (0.12–0.14 MB/s of the 12.5 MB/s
    /// link, as live); with the ACK-aggregation allowance it holds the link between stalls and
    /// never falls away.
    #[test]
    fn jittery_wifi_lan_holds_the_link() {
        const LINK: u64 = 12_500_000;
        let mut sum = 0;
        for seed in 1..=5 {
            let cfg = WanConfig {
                seed,
                series_us: 500_000,
                ..WanConfig::jittery_lan()
            };
            let r = run_wan(&cfg);
            // Samples from 3 s on (startup and the ramp are done); for goodput, those clear of a
            // stall and the 500 ms after it.
            let (up, down) = stall_schedule(&cfg);
            let stalled = |t: u64| {
                up.iter()
                    .chain(&down)
                    .any(|&(s, e)| t > s && t - cfg.series_us < e + 500_000)
            };
            let after: Vec<&PathSample> = r.series.iter().filter(|p| p.t_us >= 3_000_000).collect();
            for p in &after {
                assert!(
                    p.bw >= LINK / 2 && p.cwnd >= 100 * 1024,
                    "seed {seed} at {} ms: {p:?}",
                    p.t_us / 1000
                );
            }
            let clear: Vec<u64> = after.iter().filter(|p| !stalled(p.t_us)).map(|p| p.goodput).collect();
            let goodput = clear.iter().sum::<u64>() / clear.len() as u64;
            eprintln!(
                "seed {seed}: {} kB/s between stalls ({} of {} samples); {} kB/s overall; {}",
                goodput / 1000,
                clear.len(),
                after.len(),
                r.total_goodput() / 1000,
                r.summary()
            );
            assert!(goodput * 100 >= LINK * 72, "seed {seed}: {goodput} B/s between stalls");
            sum += goodput;
        }
        // Application bytes: packet and frame overhead take another ~5 % of the link.
        assert!(sum / 5 * 100 >= LINK * 78, "{} B/s between stalls", sum / 5);
    }

    /// The loss guard reads an overfilled buffer, not Wi-Fi's random loss: with 2 % of the LAN's
    /// packets lost at random the allowance stays on (with a 10 % threshold alone, short rounds
    /// after a stall turned it off on 2 of these 5 seeds and they collapsed again).
    #[test]
    fn jittery_wifi_lan_keeps_the_allowance_through_random_loss() {
        for seed in 1..=5 {
            let r = run_wan(&WanConfig {
                seed,
                random_loss: 0.02,
                ..WanConfig::jittery_lan()
            });
            assert!(r.random_drops > 1000, "{}", r.random_drops);
            assert!(!r.cc_state.contains(", off"), "seed {seed}: {}", r.cc_state);
            assert!(r.total_goodput() >= 7_000_000, "seed {seed}: {}", r.total_goodput());
        }
    }

    /// Short interference bursts (2 ms of total loss every 3–6 s) on the jittery LAN aren't an
    /// overfilled buffer: only the allowance's own packets count, against the whole round, so it
    /// stays on (judged as losses arrived against the last round's deliveries, 1 of these 5 seeds
    /// turned it off and fell to the floor).
    #[test]
    fn jittery_wifi_lan_keeps_the_allowance_through_short_interference() {
        for seed in 1..=5 {
            let r = run_wan(&WanConfig {
                seed,
                duration_us: 40_000_000,
                loss_bursts: Some(((3_000_000, 6_000_000), (2_000, 2_000))),
                ..WanConfig::jittery_lan()
            });
            assert!(r.random_drops > 50, "{}", r.random_drops);
            assert!(!r.cc_state.contains(", off"), "seed {seed}: {}", r.cc_state);
            assert!(r.total_goodput() >= 8_000_000, "seed {seed}: {}", r.total_goodput());
        }
    }

    /// Sustained app-limited video on a jittery Wi-Fi LAN (live R4: typing over video at ~1.2 MB/s
    /// after an 11 MB/s bulk phase) must not age the bandwidth estimate down to the video's send
    /// rate. Previously, every frame burst that briefly touched the pacer stamped `blocked_at`, and
    /// stale `blocked_at` + in-flight pre-idle packets marked app-limited rounds as `cwnd_limited`,
    /// collapsing `max_bw` from ~11 MB/s to ~1.4–2.5 MB/s within seconds.
    #[test]
    fn jittery_wifi_lan_video_does_not_drift_estimate() {
        for (label, frame_bytes, frame_us) in [("typing_video", 21_000, 18_000), ("large_video", 100_000, 70_000)] {
            for seed in 1..=5 {
                let r = run_wan(&WanConfig {
                    seed,
                    duration_us: 20_000_000,
                    bottleneck: (11_000_000, 4 << 20),
                    bulk: Some((1_000_000, 10_000_000)),
                    dg_batch: 0,
                    frame_bytes: (frame_bytes, frame_bytes),
                    frame_us,
                    series_us: 500_000,
                    ..WanConfig::jittery_lan()
                });
                let late_min = r
                    .series
                    .iter()
                    .filter(|p| p.t_us >= 6_000_000)
                    .map(|p| p.bw)
                    .min()
                    .unwrap();
                assert!(
                    late_min >= 8_000_000,
                    "{label} seed {seed}: max_bw drifted down to {late_min} B/s ({})",
                    r.summary()
                );
            }
        }
    }

    /// Wave 2c on the measured cellular path: the ACK-aggregation allowance keeps the link fed
    /// through power-save ACK holds without more bottleneck drops than Wave 1's window of 2 × BDP
    /// (12 and 234 a run over these 10 seeds, steady and with ±50 % capacity epochs): steady,
    /// +13 % goodput and frames' p95 −20 % (control p50 +4 ms, its queue); with ±50 % epochs a
    /// round that loses the allowance's packets turns it off and the path runs as Wave 1's.
    #[test]
    fn measured_cellular_path_aggregation_keeps_wave1_drops() {
        const SEEDS: u64 = 10;
        let var = Some(((10_000, 50_000), (50, 150)));
        // (variability, Wave 1's drops and goodput (B/s) a run, goodput %, control p50 µs, frame p95 µs)
        for (variability, drops1, goodput1, gain, ctl50, frame95) in [
            (None, 12, 1_322_000, 110, 70_000, 330_000),
            (var, 234, 1_397_000, 98, 75_000, 420_000),
        ] {
            let (mut drops, mut goodput, mut c50, mut f95) = (0, 0, 0, 0);
            for seed in 1..=SEEDS {
                let r = run_wan(&WanConfig {
                    seed,
                    variability,
                    ..WanConfig::default()
                });
                eprintln!("seed {seed} var {}: {}", variability.is_some(), r.summary());
                drops += r.bottleneck_drops;
                goodput += r.goodput();
                c50 += r.control_p(0.5);
                f95 += r.frame_p(0.95);
            }
            let tag = if variability.is_some() { "±50 %" } else { "steady" };
            assert!(drops <= SEEDS * drops1, "{tag}: {drops} drops");
            assert!(
                goodput * 100 >= SEEDS * goodput1 * gain,
                "{tag}: goodput {}",
                goodput / SEEDS
            );
            assert!(c50 <= SEEDS * ctl50, "{tag}: control p50 {} µs", c50 / SEEDS);
            assert!(f95 <= SEEDS * frame95, "{tag}: frame p95 {} µs", f95 / SEEDS);
        }
    }

    /// Overestimate avoidance (Wave 2c): power-save ACK trains read, sample by sample, as up to the
    /// pacing rate; the estimate peaked at 2.04–2.53 MB/s on the 1.875 MB/s path over these seeds.
    /// A sample above the estimate goes no higher than the ACK rate since its aggregation epoch
    /// began, so it holds at the link.
    #[test]
    fn measured_cellular_path_estimate_holds_at_the_link_through_ack_trains() {
        for seed in 1..=5 {
            let r = run_wan(&WanConfig {
                seed,
                series_us: 100_000,
                ..WanConfig::default()
            });
            let peak = r.series.iter().map(|p| p.bw).max().unwrap();
            assert!(peak * 100 <= 1_875_000 * 101, "seed {seed}: peak estimate {peak} B/s");
        }
    }

    /// The allowance's cost, pinned: on a steady link, what it has in flight when the rate drops
    /// (a 1.5 s stall at 8 s, or half rate at 6–12 s) spills from the 128 KB buffer once (Wave 1:
    /// 36 and 14 drops a run; here 100–121 and 78–121). The packets it carried are most of what
    /// that round loses, and once it completes the allowance is off for the rest of the connection.
    #[test]
    fn measured_cellular_path_a_rate_drop_turns_the_allowance_off() {
        const STALL: &[(u64, u64)] = &[(8_000_000, 0), (9_500_000, 1_875_000)];
        const STEP: &[(u64, u64)] = &[(6_000_000, 937_500), (12_000_000, 1_875_000)];
        for (profile, max) in [(STALL, 130), (STEP, 130)] {
            for seed in 1..=5 {
                let r = run_wan(&WanConfig {
                    seed,
                    profile,
                    ..WanConfig::default()
                });
                eprintln!("seed {seed}: {}", r.summary());
                assert!(r.bottleneck_drops <= max, "{}", r.summary());
                assert!(r.cc_state.contains(", off"), "{}", r.cc_state);
            }
        }
    }
}
