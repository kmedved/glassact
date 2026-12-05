//! The stack's pacer on a connection (`recovery::Pacer`, `Connection::poll_transmit`): what it
//! holds, what it lets through, when it wakes the connection, and that it never drops a datagram.

use crate::conn::{Connection, StreamPriority};
use crate::recovery::{Controller, PACE_MIN_BURST, SentPacket};
use crate::sim::test_keys;

/// A window and a pacing rate that stay put.
struct Fixed {
    cwnd: u64,
    rate: u64,
}

impl Controller for Fixed {
    fn window(&self) -> u64 {
        self.cwnd
    }
    fn on_acked(&mut self, _: u64, _: &SentPacket) {}
    fn on_congestion(&mut self, _: u64, _: u64) {}
    fn pacing_rate(&self) -> Option<u64> {
        Some(self.rate)
    }
}

const MTU: usize = 1452;
const RATE: u64 = 2_000_000;

fn pair(cwnd: u64, rate: u64) -> (Connection<Fixed>, Connection<Fixed>) {
    let (hk, vk) = test_keys(b"pacing").unwrap();
    (
        Connection::with_controller(hk, MTU, Fixed { cwnd, rate }),
        Connection::with_controller(vk, MTU, Fixed { cwnd, rate }),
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
