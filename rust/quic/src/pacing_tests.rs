//! The stack's pacer on a connection (`recovery::Pacer`, `Connection::poll_transmit`): what it
//! holds, what it lets through, when it wakes the connection, and that it never drops a datagram.

use crate::conn::{Connection, StreamPriority};
use crate::recovery::{
    Controller, PACE_BURST_US, PACE_MAX_BURST, PACE_MIN_BURST, PACE_THIN_FULL_RATE, PACE_THIN_RATE, Pacer, SentPacket,
    thin_link_min_burst,
};
use crate::sim::test_keys;

/// A window and a pacing rate that stay put (and, for the burst ceiling's tests, startup or not).
struct Fixed {
    cwnd: u64,
    rate: u64,
    startup: bool,
    /// What the connection's pacing floor (half of it a smoothed RTT) reads: the window, or less
    /// so a thin rate isn't lifted by a window sized to hold a whole write without ACKs.
    pace_window: u64,
}

impl Controller for Fixed {
    fn window(&self) -> u64 {
        self.cwnd
    }
    fn on_acked(&mut self, _: u64, _: &SentPacket) {}
    fn on_congestion(&mut self, _: u64, _: u64) {}
    fn pacing_rate(&self, _: u64) -> Option<u64> {
        Some(self.rate)
    }
    fn in_startup(&self) -> bool {
        self.startup
    }
    fn pacing_window(&self) -> u64 {
        self.pace_window
    }
}

const MTU: usize = 1452;
const RATE: u64 = 2_000_000;

fn pair(cwnd: u64, rate: u64) -> (Connection<Fixed>, Connection<Fixed>) {
    let (hk, vk) = test_keys(b"pacing").unwrap();
    (
        Connection::with_controller(
            hk,
            MTU,
            Fixed {
                cwnd,
                rate,
                startup: false,
                pace_window: cwnd,
            },
        ),
        Connection::with_controller(
            vk,
            MTU,
            Fixed {
                cwnd,
                rate,
                startup: false,
                pace_window: cwnd,
            },
        ),
    )
}

/// Everything the connection sends at `now`: (packets, bytes).
fn drain(c: &mut Connection<Fixed>, now: u64) -> (usize, usize) {
    let mut buf = [0u8; 2048];
    let (mut n, mut bytes) = (0, 0);
    while let Some(len) = c.poll_transmit(now, &mut buf) {
        n += 1;
        bytes += len;
        assert!(n < 100_000, "poll_transmit never ran dry");
    }
    (n, bytes)
}

/// A 400 KB write leaves as one 16 KB burst, then in half-burst steps at the rate, each at the
/// timer the connection asked for, strictly later each time: no zero-delay wake-ups.
#[test]
fn a_stream_write_leaves_as_one_burst_then_at_the_rate() {
    let (mut host, _) = pair(1 << 20, RATE);
    let video = host.open_stream(true, StreamPriority::Normal).unwrap();
    host.stream_write(video, &vec![0x56; 400_000]);
    let (_, first) = drain(&mut host, 0);
    assert!(first <= PACE_MIN_BURST as usize + MTU, "first burst {first} B");
    let (mut now, mut sent, mut wakes) = (0u64, first, 0);
    while host.stream_unsent(video) > 0 {
        let t = host.timeout().expect("paced data must arm the timer");
        assert!(t > now, "a wake at {t} µs, not after {now} µs");
        now = t;
        host.on_timeout(now);
        let (_, bytes) = drain(&mut host, now);
        assert!(bytes > 0, "a pacing wake at {now} µs sent nothing");
        assert!(
            bytes <= (PACE_MIN_BURST / 2) as usize + 2 * MTU,
            "{bytes} B at {now} µs"
        );
        sent += bytes;
        wakes += 1;
    }
    // ~384 KB after the first burst at 2 MB/s: ~192 ms, in ~8 KB steps.
    let rate = (sent - first) as u64 * 1_000_000 / now;
    assert!((1_900_000..=2_100_000).contains(&rate), "{rate} B/s over {now} µs");
    assert!((40..=60).contains(&wakes), "{wakes} wakes");
}

#[test]
fn unpaced_the_window_leaves_at_once() {
    let (mut host, _) = pair(1 << 20, RATE);
    host.pacer.enabled = false;
    let video = host.open_stream(true, StreamPriority::Normal).unwrap();
    host.stream_write(video, &vec![0x56; 400_000]);
    let (_, bytes) = drain(&mut host, 0);
    assert!(bytes > 400_000);
    assert_eq!(host.stream_unsent(video), 0);
}

/// While the pacer holds normal data: control-stream data, an ACK, a PTO probe and
/// CONNECTION_CLOSE all still go.
#[test]
fn control_acks_probes_and_close_are_not_held() {
    let (mut host, mut viewer) = pair(1 << 20, RATE);
    let video = host.open_stream(true, StreamPriority::Normal).unwrap();
    host.stream_write(video, &vec![0x56; 400_000]);
    drain(&mut host, 0);
    let held = host.stream_unsent(video);
    assert!(held > 0);

    // Control: a 200 B message goes at once, the video stays held.
    let now = 1_000;
    host.pacer.set_tokens(now, -1);
    host.write_control(&[b'c'; 200]);
    assert_eq!(drain(&mut host, now).0, 1);
    assert_eq!(host.stream_unsent(video), held);

    // An ACK: the Viewer's control message is acknowledged at once (`ack_now`).
    viewer.write_control(b"lease\n");
    let mut buf = [0u8; 2048];
    let n = viewer.poll_transmit(now, &mut buf).unwrap();
    host.recv(now, &mut buf[..n]);
    host.pacer.set_tokens(now, -1);
    let before = host.stats.packets_sent;
    assert_eq!(drain(&mut host, now).0, 1, "the ACK");
    assert_eq!((host.stats.packets_sent, host.stream_unsent(video)), (before + 1, held));

    // A PTO probe: nothing acknowledged the burst, so the loss timer fires; two full probes carrying
    // data (not bare PINGs) go though the bucket is a burst in debt.
    let pto = host.timeout().unwrap();
    let pto = (pto..pto + 10_000_000).step_by(1_000).find(|&t| {
        host.on_timeout(t);
        host.stats.ptos > 0
    });
    let pto = pto.expect("a PTO");
    let unsent = host.stream_unsent(video);
    host.pacer.set_tokens(pto, -(PACE_MIN_BURST as i64));
    let (probes, bytes) = drain(&mut host, pto);
    assert_eq!(probes, 2, "two probes");
    assert!(
        bytes > 2 * 1200 && host.stream_unsent(video) < unsent,
        "probes of {bytes} B"
    );

    // CONNECTION_CLOSE.
    host.pacer.set_tokens(pto, -(2 * PACE_MIN_BURST as i64));
    host.close(true, 7, b"bye");
    assert_eq!(drain(&mut host, pto).0, 1);
    assert!(host.is_closed());
}

/// A datagram the pacer holds waits for it instead of being dropped at the window's deadline
/// (`dg_max_wait_us` 0), the timer wakes at the release rather than at once, and
/// `datagram_room` keeps the application holding the rest meanwhile.
#[test]
fn paced_datagrams_wait_and_are_never_dropped() {
    let (mut host, _) = pair(1 << 20, RATE);
    host.dg_max_wait_us = 0;
    let room = host.datagram_room();
    assert!(room > 0 && room <= PACE_MIN_BURST, "{room}");

    let mut now = 5_000;
    host.pacer.set_tokens(now, -1);
    assert_eq!(host.datagram_room(), 0, "the application holds them");
    // An application that queues them anyway (the sim's flood does).
    for _ in 0..40 {
        assert!(host.send_datagram(now, &[0xd6; 1150]));
    }
    assert_eq!(drain(&mut host, now).0, 0);
    assert_eq!((host.stats.datagrams_sent, host.stats.datagrams_dropped_send), (0, 0));
    while host.stats.datagrams_sent < 40 {
        let t = host.timeout().unwrap();
        assert!(
            t > now,
            "the queued datagram's deadline ({t} µs) would spin the timer at {now} µs"
        );
        now = t;
        host.on_timeout(now);
        drain(&mut host, now);
    }
    assert_eq!(host.stats.datagrams_dropped_send, 0);
    assert!(host.datagram_room() > 0);
}

/// The window's own rule is unchanged: a datagram that doesn't fit the window is dropped at its
/// deadline whatever the pacer holds.
#[test]
fn the_window_still_drops_what_it_cannot_take() {
    let (mut host, _) = pair(4 * MTU as u64, RATE);
    host.dg_max_wait_us = 0;
    for _ in 0..10 {
        host.send_datagram(0, &[0xd6; 1150]);
    }
    drain(&mut host, 0);
    assert!(host.stats.datagrams_sent >= 2 && host.stats.datagrams_dropped_send >= 5);
    assert_eq!(host.stats.datagrams_sent + host.stats.datagrams_dropped_send, 10);
}

/// An idle connection whose bucket was emptied wakes once to refill it, then not again.
#[test]
fn an_idle_connection_wakes_once() {
    let (mut host, _) = pair(1 << 20, RATE);
    host.send_ping();
    drain(&mut host, 0);
    host.pacer.set_tokens(0, -(PACE_MIN_BURST as i64));
    let t = host.timeout().unwrap();
    assert_eq!(t, (PACE_MIN_BURST + PACE_MIN_BURST / 2) * 1_000_000 / RATE);
    host.on_timeout(t);
    assert_eq!(drain(&mut host, t).0, 0);
    assert!(
        host.timeout().is_none_or(|next| next > t + 100_000),
        "{:?}",
        host.timeout()
    );
}

/// The application's side of a step, as `QUICTransport` pumps before a flush (`onBeforeFlush`):
/// hands the stack datagrams while it says it has room.
fn pump(c: &mut Connection<Fixed>, now: u64, queue: &mut usize) -> usize {
    let mut n = 0;
    while *queue > 0 && c.datagram_room() > 0 {
        assert!(c.send_datagram(now, &[0xd6; 1150]));
        *queue -= 1;
        n += 1;
    }
    n
}

/// While a 400 KB frame drains through the pacer, datagrams the application pumps before each
/// flush get every other packet, none is dropped, and the frame still leaves at the pacing rate.
/// Before Wave 1b, normal streams took every release and datagrams waited out the frame.
#[test]
fn datagrams_take_turns_with_a_draining_stream() {
    assert_eq!(crate::conn::DATAGRAM_TURN, 2, "the default alternates");
    for turn in [2, 0] {
        let (mut host, _) = pair(1 << 20, RATE);
        host.datagram_turn = turn;
        let video = host.open_stream(true, StreamPriority::Normal).unwrap();
        host.stream_write(video, &vec![0x56; 400_000]);
        let mut queue = 300usize;
        let (mut now, mut dg_bytes, mut video_bytes) = (0u64, 0u64, 0u64);
        while host.stream_unsent(video) > 0 {
            let (unsent, sent) = (host.stream_unsent(video), host.stats.datagrams_sent);
            pump(&mut host, now, &mut queue);
            drain(&mut host, now);
            if queue > 0 || host.stats.datagrams_sent < 300 - queue as u64 {
                dg_bytes += (host.stats.datagrams_sent - sent) * 1150;
                video_bytes += unsent - host.stream_unsent(video);
            }
            let t = host.timeout().unwrap();
            assert!(t > now, "a wake at {t} µs, not after {now} µs");
            now = t;
            host.on_timeout(now);
        }
        let share = dg_bytes * 100 / (dg_bytes + video_bytes);
        assert_eq!(host.stats.datagrams_dropped_send, 0);
        if turn == 2 {
            assert!((40..=55).contains(&share), "datagrams' share {share} %");
            // Together they still leave at the pacing rate (after the first 16 KB burst).
            let rate = (dg_bytes + video_bytes) * 1_000_000 / now;
            assert!((1_850_000..=2_150_000).contains(&rate), "{rate} B/s over {now} µs");
        } else {
            assert!(share <= 5, "video first: datagrams' share {share} %");
        }
    }
}

/// A tight window (the pacer not binding): datagrams the stack took keep their window room,
/// so a stream taking turns with them never closes the window on one (which would drop it).
#[test]
fn a_stream_never_closes_the_window_on_admitted_datagrams() {
    let (mut host, _) = pair(30_000, 100_000_000);
    host.dg_max_wait_us = 0;
    host.pacer.set_tokens(0, 200_000);
    let video = host.open_stream(true, StreamPriority::Normal).unwrap();
    host.stream_write(video, &vec![0x56; 400_000]);
    let mut queue = 100usize;
    let admitted = pump(&mut host, 0, &mut queue);
    assert!(admitted >= 5, "{admitted} admitted");
    drain(&mut host, 0);
    assert_eq!(
        (host.stats.datagrams_sent, host.stats.datagrams_dropped_send),
        (admitted as u64, 0)
    );
    assert!(host.stream_unsent(video) < 400_000, "the stream had its turns too");
}

/// Carbon 1e: a datagram queued while the bucket is empty, with no flush since, never makes
/// `timeout` a deadline in the past (a timer that would spin until the next flush).
#[test]
fn a_datagram_queued_without_a_flush_never_spins_the_timer() {
    let (mut host, _) = pair(1 << 20, RATE);
    host.dg_max_wait_us = 0;
    let now = 3_000;
    host.pacer.set_tokens(now, -1);
    assert!(host.send_datagram(now, &[0xd6; 1150]));
    assert!(host.timeout().unwrap() > now, "{:?}", host.timeout());
}

/// The application's ceiling holds the pacing rate (and so the burst) under it.
#[test]
fn an_application_ceiling_caps_the_pacing_rate() {
    let (mut host, _) = pair(1 << 20, 20_000_000);
    host.pacer.set_max_rate(RATE);
    let video = host.open_stream(true, StreamPriority::Normal).unwrap();
    host.stream_write(video, &vec![0x56; 200_000]);
    let (_, first) = drain(&mut host, 0);
    assert!(first <= PACE_MIN_BURST as usize + MTU, "first burst {first} B");
    let mut now = 0;
    while host.stream_unsent(video) > 0 {
        let t = host.timeout().unwrap();
        assert!(t > now, "a wake at {t} µs, not after {now} µs");
        now = t;
        host.on_timeout(now);
        drain(&mut host, now);
    }
    let rate = (200_000 - first) as u64 * 1_000_000 / now;
    assert!((1_900_000..=2_100_000).contains(&rate), "{rate} B/s");
    assert!(host.pacer.capped());
}

/// Audio on a real-time stream leaves ahead of a draining frame and of datagrams, borrowing at
/// most one packet from the pacer; past that it waits, while control still borrows its burst.
#[test]
fn realtime_departs_ahead_of_video_and_borrows_one_packet() {
    let (mut host, _) = pair(1 << 20, RATE);
    let audio = host.open_stream(true, StreamPriority::RealTime).unwrap();
    let video = host.open_stream(true, StreamPriority::Normal).unwrap();
    host.stream_write(video, &vec![0x56; 400_000]);
    drain(&mut host, 0);
    let held = host.stream_unsent(video);
    let mut queue = 5;
    let now = 1_000;
    host.pacer.set_tokens(now, -1);
    pump(&mut host, now, &mut queue);
    host.stream_write(audio, &[0xa0; 200]);
    assert_eq!(drain(&mut host, now).0, 1, "the audio packet");
    assert_eq!((host.stream_unsent(audio), host.stream_unsent(video)), (0, held));
    assert_eq!(host.stats.datagrams_sent, 0, "datagrams wait for tokens");
    // A packet in debt: audio waits, control doesn't.
    host.pacer.set_tokens(now, -(MTU as i64) - 1);
    host.stream_write(audio, &[0xa0; 200]);
    host.write_control(b"lease\n");
    assert_eq!(drain(&mut host, now).0, 1, "the control packet");
    assert_eq!(host.stream_unsent(audio), 200);
    assert!(host.timeout().unwrap() > now);
}

/// With the window nearly full, a real-time stream stops at half of control's reserve: control
/// still has a packet of window for its own.
#[test]
fn realtime_leaves_control_half_its_reserve() {
    let cwnd = 40 * MTU as u64;
    let res = (2 * MTU as u64).min(cwnd / 4);
    let (mut host, _) = pair(cwnd, 1_000_000_000);
    let audio = host.open_stream(true, StreamPriority::RealTime).unwrap();
    let video = host.open_stream(true, StreamPriority::Normal).unwrap();
    host.stream_write(video, &vec![0x56; 400_000]);
    host.pacer.set_tokens(0, 200_000);
    drain(&mut host, 0);
    assert!(host.rec.room() <= res, "video stops at the reserve");
    for _ in 0..40 {
        host.stream_write(audio, &[0xa0; 200]);
        drain(&mut host, 0);
    }
    let room = host.rec.room();
    assert!(
        host.stream_unsent(audio) > 0 && room > 0 && room <= res / 2,
        "room {room}"
    );
    host.write_control(b"lease\n");
    assert_eq!(drain(&mut host, 0).0, 1, "control still has a packet of window");
}

/// The Viewer acknowledges audio as it does video (delayed, every other packet), not at once as
/// it does control, whatever priority it gives the stream.
#[test]
fn realtime_data_is_acked_like_normal_data() {
    for viewer_prio in [None, Some(StreamPriority::RealTime)] {
        let (mut host, mut viewer) = pair(1 << 20, RATE);
        let audio = host.open_stream(true, StreamPriority::RealTime).unwrap();
        let mut buf = [0u8; 2048];
        // The first packet makes the stream known to the Viewer; its ACK goes at the deadline.
        host.stream_write(audio, &[0xa0; 200]);
        let n = host.poll_transmit(0, &mut buf).unwrap();
        viewer.recv(0, &mut buf[..n]);
        if let Some(p) = viewer_prio {
            viewer.set_stream_priority(audio, p);
        }
        let deadline = viewer.timeout().unwrap();
        viewer.on_timeout(deadline);
        drain(&mut viewer, deadline);
        // The second is acknowledged no sooner.
        let now = deadline + 1_000;
        host.stream_write(audio, &[0xa0; 200]);
        let n = host.poll_transmit(now, &mut buf).unwrap();
        viewer.recv(now, &mut buf[..n]);
        assert!(
            viewer.poll_transmit(now, &mut buf).is_none(),
            "{viewer_prio:?}: an ACK at once"
        );
        assert_eq!(
            viewer.timeout(),
            Some(now + crate::conn::ACK_DELAY_US),
            "{viewer_prio:?}"
        );
    }
}

/// Normal streams, opened in turn: in the order they were opened by default (the first drains
/// before the second starts), a packet each with `round_robin`.
#[test]
fn normal_streams_in_open_order_or_taking_turns() {
    for rr in [false, true] {
        let (mut host, _) = pair(1 << 20, 1_000_000_000);
        host.round_robin = rr;
        host.pacer.set_tokens(0, 200_000);
        let a = host.open_stream(true, StreamPriority::Normal).unwrap();
        let b = host.open_stream(true, StreamPriority::Normal).unwrap();
        host.stream_write(a, &vec![0x56; 20_000]);
        host.stream_write(b, &vec![0xdb; 20_000]);
        let mut buf = [0u8; 2048];
        let mut order = Vec::new();
        while host.stream_unsent(a) + host.stream_unsent(b) > 0 {
            let (ua, ub) = (host.stream_unsent(a), host.stream_unsent(b));
            host.poll_transmit(0, &mut buf).unwrap();
            order.push(if host.stream_unsent(a) < ua {
                'a'
            } else if host.stream_unsent(b) < ub {
                'b'
            } else {
                '-'
            });
        }
        let order: String = order.into_iter().collect();
        if rr {
            assert!(order.starts_with("ababab"), "{order}");
        } else {
            assert!(
                order.starts_with("aaaaaaaaaaaaaaa") && order.ends_with("bbbb"),
                "{order}"
            );
        }
    }
}

/// The largest send between two pacing wakes after the first, and the rate, for a 600 KB write at
/// `rate` with `max_burst` (0: none) and the controller `startup` or not.
fn burst_run(rate: u64, max_burst: u64, startup: bool) -> (usize, u64, bool) {
    let r = pace_run(rate, max_burst, startup, false);
    (r.largest, r.rate, r.capped)
}

/// A 600 KB write through the pacer, driven at each wake the connection asks for.
struct PaceRun {
    /// What left at once.
    first: usize,
    /// The largest send between two pacing wakes after the first.
    largest: usize,
    /// Bytes/s after the first burst.
    rate: u64,
    capped: bool,
    /// The pacer's burst at the end.
    burst: u64,
    /// Every wake: (µs, bytes sent).
    wakes: Vec<(u64, usize)>,
}

/// `burst_run` with the thin-link burst `thin` on or off (`Some`), or never set (`None`).
fn pace_run(rate: u64, max_burst: u64, startup: bool, thin: impl Into<Option<bool>>) -> PaceRun {
    let (hk, _) = test_keys(b"pacing").unwrap();
    let mut host = Connection::with_controller(
        hk,
        MTU,
        Fixed {
            cwnd: 4 << 20,
            rate,
            startup,
            // As the window (a floor of 6.3 MB/s at the initial RTT) at 4 MB/s and up, where the
            // Wave 7.1 runs measured it; under that, none, so the rate is the one asked for.
            pace_window: if rate >= 4_000_000 { 4 << 20 } else { 0 },
        },
    );
    host.pacer.set_max_burst(max_burst);
    if let Some(on) = thin.into() {
        host.pacer.set_thin_link_burst(on);
    }
    let video = host.open_stream(true, StreamPriority::Normal).unwrap();
    host.stream_write(video, &vec![0x56; 600_000]);
    let (_, first) = drain(&mut host, 0);
    let (mut now, mut sent, mut largest) = (0u64, first, 0usize);
    let mut wakes = Vec::new();
    while host.stream_unsent(video) > 0 {
        let t = host.timeout().expect("paced data must arm the timer");
        assert!(t > now, "a wake at {t} µs, not after {now} µs");
        now = t;
        host.on_timeout(now);
        let (_, bytes) = drain(&mut host, now);
        largest = largest.max(bytes);
        sent += bytes;
        wakes.push((now, bytes));
    }
    PaceRun {
        first,
        largest,
        rate: (sent - first) as u64 * 1_000_000 / now,
        capped: host.pacer.capped(),
        burst: host.pacer.burst(),
        wakes,
    }
}

/// Wave 7.1: at 10 MB/s the bucket holds 40 KB, and each wake sends half of it (~20 KB). With a
/// 16 KB ceiling past startup, each wake sends ~8 KB, at the same rate, and the rate is still the
/// controller's own (`capped` stays false, so its probing goes on).
#[test]
fn a_burst_ceiling_sends_smaller_steps_at_the_same_rate() {
    let (open, open_rate, _) = burst_run(10_000_000, 0, false);
    assert!(open >= 18_000, "without a ceiling: {open} B a wake");
    let (capped, rate, ceiling_capped) = burst_run(10_000_000, 16 * 1024, false);
    assert!(capped <= 8 * 1024 + 2 * MTU, "with a 16 KB ceiling: {capped} B a wake");
    assert!((9_500_000..=10_500_000).contains(&rate), "{rate} B/s");
    assert!((9_500_000..=10_500_000).contains(&open_rate), "{open_rate} B/s");
    assert!(!ceiling_capped, "the rate is the controller's");
}

/// In startup the ceiling waits: the bursts are as without one.
#[test]
fn a_burst_ceiling_waits_out_startup() {
    let (open, _, _) = burst_run(10_000_000, 0, true);
    let (startup, _, _) = burst_run(10_000_000, 16 * 1024, true);
    assert_eq!(startup, open, "startup: {startup} B a wake vs {open} B");
}

/// Bytes/s for `mbit` Mbit/s × 10 (so 0.5 Mbit/s is `mbps10(5)`).
const fn mbps10(mbit10: u64) -> u64 {
    mbit10 * 100_000 / 8
}

/// Wave 10A, the thin-link burst's rule (`thin_link_min_burst`) at the rates the design names, with
/// 1452- and 1232-byte packets: 16 KB from 11 Mbit/s, 6 ms of the rate at 8 Mbit/s and under, linear
/// in bytes between, never under 2 packets.
#[test]
fn the_thin_link_burst_follows_the_rate_between_two_packets_and_16_kb() {
    let cases: [(u64, u64, u64); 9] = [
        // (Mbit/s × 10, 1452-byte packets, 1232-byte packets)
        (5, 2 * 1452, 2 * 1232),  // 0.5: 375 B of rate, the 2-packet floor (46 / 39 ms)
        (10, 2 * 1452, 2 * 1232), // 1: 750 B, the floor
        (30, 2 * 1452, 2 * 1232), // 3: 2 250 B, the floor (7.7 / 6.6 ms)
        (50, 3_750, 3_750),       // 5: 6 ms
        (80, 6_000, 6_000),       // 8: 6 ms, the lower knee
        (100, 12_922, 12_922),    // 10: on the ramp (10.3 ms)
        (110, PACE_MIN_BURST, PACE_MIN_BURST), // 11: the upper knee, 16 KB (11.9 ms)
        (120, PACE_MIN_BURST, PACE_MIN_BURST),
        (200, PACE_MIN_BURST, PACE_MIN_BURST),
    ];
    for (mbit10, big, small) in cases {
        let rate = mbps10(mbit10);
        assert_eq!(
            thin_link_min_burst(rate, 1452),
            big,
            "{} Mbit/s, 1452 B",
            mbit10 as f64 / 10.0
        );
        assert_eq!(
            thin_link_min_burst(rate, 1232),
            small,
            "{} Mbit/s, 1232 B",
            mbit10 as f64 / 10.0
        );
    }
    assert_eq!(mbps10(80), PACE_THIN_RATE);
    assert_eq!(mbps10(110), PACE_THIN_FULL_RATE);
    // Never over 16 KB, even for jumbo packets: it only lowers the floor.
    assert_eq!(thin_link_min_burst(mbps10(30), 9_000), PACE_MIN_BURST);
}

/// The thin-link burst on a connection: 16 KB at 12 Mbit/s and up, exactly as off (same wakes,
/// same bytes); at 3 Mbit/s 2 of its 1452-byte packets, 7.7 ms of the rate, at most that a wake, at
/// the same rate; at 0.5 Mbit/s the 2-packet floor.
#[test]
fn the_thin_link_burst_shrinks_only_on_a_thin_path() {
    for mbit10 in [120, 150, 200, 400] {
        let rate = mbps10(mbit10);
        let (on, off) = (
            pace_run(rate, 16 * 1024, false, true),
            pace_run(rate, 16 * 1024, false, false),
        );
        assert_eq!(on.burst, PACE_MIN_BURST, "{} Mbit/s", mbit10 / 10);
        assert_eq!((on.first, &on.wakes), (off.first, &off.wakes), "{} Mbit/s", mbit10 / 10);
    }

    let rate = mbps10(30);
    let (on, off) = (
        pace_run(rate, 16 * 1024, false, true),
        pace_run(rate, 16 * 1024, false, false),
    );
    assert_eq!(off.burst, PACE_MIN_BURST);
    assert_eq!(on.burst, 2 * MTU as u64);
    let burst_us = on.burst * 1_000_000 / rate;
    assert!((5_000..=8_000).contains(&burst_us), "3 Mbit/s: a {burst_us} µs burst");
    // Half a burst is one packet; a packet a little under it leaves a token, so each wake sends
    // two: the whole burst, 7.7 ms apart (off: 8 KB half-burst steps, 22 ms apart).
    assert!(on.largest as u64 <= on.burst, "3 Mbit/s: {} B a wake", on.largest);
    assert!(off.largest >= 6 * 1024, "3 Mbit/s, off: {} B a wake", off.largest);
    for r in [on.rate, off.rate] {
        assert!((rate * 95 / 100..=rate * 105 / 100).contains(&r), "{r} B/s at {rate}");
    }

    let rate = mbps10(5);
    let on = pace_run(rate, 0, false, true);
    assert_eq!(on.burst, 2 * MTU as u64, "0.5 Mbit/s: the 2-packet floor");
    assert!(on.largest as u64 <= on.burst, "0.5 Mbit/s: {} B a wake", on.largest);
    assert!(
        (rate * 95 / 100..=rate * 105 / 100).contains(&on.rate),
        "{} B/s",
        on.rate
    );
}

/// Monotonic and continuous: the burst never falls as the controller's rate rises, and never
/// jumps (a 1 KB/s step moves it at most 28 B: the ramp's slope), from 0.08 to 40 Mbit/s, with and
/// without the 16 KB ceiling, with either packet size.
#[test]
fn the_thin_link_burst_is_monotonic_and_continuous_in_the_rate() {
    for (packet, max_burst) in [(1452, 16 * 1024), (1232, 16 * 1024), (1452, 0)] {
        let mut p = Pacer::default();
        p.set_thin_link_burst(true);
        p.set_packet(packet);
        p.set_max_burst(max_burst);
        let mut last = 0;
        for rate in (10_000..=5_000_000).step_by(1_000) {
            p.update(0, rate);
            let b = p.burst();
            assert!(b >= last, "{b} B at {rate} B/s after {last} B");
            assert!(last == 0 || b - last <= 28, "{last} → {b} B at {rate} B/s: a cliff");
            assert_eq!(b, b.max(2 * packet), "{rate} B/s: under 2 packets");
            last = b;
        }
    }
}

/// Startup is untouched: the controller's first rounds burst 16 KB as before (the first flight and
/// the window's growth), and the thin-link burst applies from the update after it leaves.
#[test]
fn the_thin_link_burst_waits_out_startup() {
    let rate = mbps10(30);
    let (on, off) = (
        pace_run(rate, 16 * 1024, true, true),
        pace_run(rate, 16 * 1024, true, false),
    );
    assert_eq!(on.burst, PACE_MIN_BURST);
    assert_eq!((on.first, &on.wakes), (off.first, &off.wakes));
    assert!(on.first >= PACE_MIN_BURST as usize - MTU, "first flight {} B", on.first);

    let mut p = Pacer::default();
    p.set_thin_link_burst(true);
    p.set_packet(1452);
    p.set_startup(true);
    p.update(0, rate);
    assert_eq!(p.burst(), PACE_MIN_BURST, "in startup");
    p.set_startup(false);
    p.update(1, rate);
    assert_eq!(p.burst(), 2 * 1452, "past startup");
}

/// Off, the pacer is as before Wave 10A, exactly: never set or set off, a connection's wakes are
/// the same, and the burst is 4 ms of the rate within 16–256 KB (under any ceiling past startup)
/// across a sweep of rates, ceilings and startup.
#[test]
fn the_thin_link_burst_off_is_as_before() {
    for mbit10 in [5, 30, 80, 100, 150] {
        let rate = mbps10(mbit10);
        for max_burst in [0, 16 * 1024] {
            let (unset, off) = (
                pace_run(rate, max_burst, false, None),
                pace_run(rate, max_burst, false, false),
            );
            assert_eq!(
                (unset.first, unset.burst, &unset.wakes),
                (off.first, off.burst, &off.wakes)
            );
            assert_eq!(off.burst, PACE_MIN_BURST, "{} Mbit/s", mbit10 as f64 / 10.0);
        }
    }
    for (startup, max_burst, max_rate) in [
        (false, 0, 0),
        (false, 16 * 1024, 0),
        (true, 16 * 1024, 0),
        (false, 0, 300_000),
    ] {
        let mut p = Pacer::default();
        p.set_thin_link_burst(false);
        p.set_packet(1452);
        p.set_startup(startup);
        p.set_max_burst(max_burst);
        p.set_max_rate(max_rate);
        for rate in (1_000..=80_000_000).step_by(7_919) {
            p.update(0, rate);
            let paced = if max_rate > 0 { rate.min(max_rate) } else { rate };
            let mut before = (paced * PACE_BURST_US / 1_000_000).clamp(PACE_MIN_BURST, PACE_MAX_BURST);
            if max_burst > 0 && !startup {
                before = before.min(max_burst);
            }
            assert_eq!(p.burst(), before, "{rate} B/s, startup {startup}, ceiling {max_burst}");
        }
    }
}

/// The burst follows the controller's rate, not the application's ceiling: a fast path paced down
/// to 3 Mbit/s by the engine keeps 16 KB (it drains in a few ms at the bottleneck), and a thin path
/// under a higher ceiling shrinks as without one.
#[test]
fn the_thin_link_burst_reads_the_controllers_rate_not_the_ceiling() {
    let mut p = Pacer::default();
    p.set_thin_link_burst(true);
    p.set_packet(1452);
    p.set_max_rate(mbps10(30));
    p.update(0, mbps10(200));
    assert!(p.capped());
    assert_eq!((p.rate(), p.burst()), (mbps10(30), PACE_MIN_BURST));
    p.set_max_rate(mbps10(200));
    p.update(1, mbps10(30));
    assert!(!p.capped());
    assert_eq!((p.rate(), p.burst()), (mbps10(30), 2 * 1452));
}
