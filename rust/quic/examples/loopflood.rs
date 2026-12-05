//! A real-UDP loopback flood through the stack, for its throughput with and without pacing:
//!   loopflood [pace|nopace] [datagrams] [offered B/s] [stream bytes] [rounds]
//! One process, two sockets on 127.0.0.1. The Host feeds datagrams as `QUICTransport` does (from
//! its own queue at the offered rate, only while `datagram_room` > 0, never dropping) and writes a
//! bulk normal stream at the start. Waits are `poll()` with millisecond granularity, coarser than
//! the apps' timer, so a pacer that needed fine timers would show here.
use glassact_quic::conn::{Connection, StreamPriority};
use glassact_quic::recovery::{Controller, DeliveryRate};
use glassact_quic::sim::test_keys;
use std::net::UdpSocket;
use std::os::fd::AsRawFd;
use std::time::Instant;

#[repr(C)]
struct PollFd {
    fd: i32,
    events: i16,
    revents: i16,
}

unsafe extern "C" {
    fn poll(fds: *mut PollFd, n: u32, timeout_ms: i32) -> i32;
}

fn main() {
    let a: Vec<String> = std::env::args().collect();
    let pace = a.get(1).map(String::as_str) != Some("nopace");
    let count: usize = a.get(2).map_or(40_000, |s| s.parse().unwrap());
    let offered: u64 = a.get(3).map_or(100_000_000, |s| s.parse().unwrap());
    let stream_bytes: usize = a.get(4).map_or(16 << 20, |s| s.parse().unwrap());
    let rounds: usize = a.get(5).map_or(3, |s| s.parse().unwrap());
    for round in 0..rounds {
        let (hk, vk) = test_keys(b"loopflood").expect("AES instructions");
        let mut host = Connection::with_controller(hk, 1452, DeliveryRate::new(1452));
        let mut viewer = Connection::with_controller(vk, 1452, DeliveryRate::new(1452));
        host.pacer.enabled = pace;
        viewer.pacer.enabled = pace;
        let hs = UdpSocket::bind("127.0.0.1:0").unwrap();
        let vs = UdpSocket::bind("127.0.0.1:0").unwrap();
        hs.connect(vs.local_addr().unwrap()).unwrap();
        vs.connect(hs.local_addr().unwrap()).unwrap();
        hs.set_nonblocking(true).unwrap();
        vs.set_nonblocking(true).unwrap();
        let stream = host.open_stream(true, StreamPriority::Normal).unwrap();
        host.stream_write(stream, &vec![0x42u8; stream_bytes]);
        let payload = [0xabu8; 1150];
        let clock = Instant::now();
        let us = || clock.elapsed().as_micros() as u64;
        let (mut queued, mut fed, mut tokens, mut last) = (0usize, 0usize, 256 * 1024i64, 0u64);
        let (mut got_dg, mut got_stream) = (0usize, 0usize);
        let (mut dg_done, mut stream_done) = (None, None);
        let mut buf = [0u8; 2048];
        let mut wakes = 0u64;
        let mut last_trace = u64::MAX;
        let deadline = 30_000_000;
        loop {
            let now = us();
            if now > deadline || (dg_done.is_some() && stream_done.is_some()) {
                break;
            }
            // The application's own queue, filled at the offered rate (as a capture would).
            tokens = (tokens + ((now - last) * offered / 1_000_000) as i64).min(256 * 1024);
            last = now;
            while tokens > 0 && queued < count {
                queued += 1;
                tokens -= 1150;
            }
            while let Ok(n) = vs.recv(&mut buf) {
                viewer.recv(now, &mut buf[..n]);
            }
            while let Ok(n) = hs.recv(&mut buf) {
                host.recv(now, &mut buf[..n]);
            }
            for c in [&mut host, &mut viewer] {
                if c.timeout().is_some_and(|t| t <= now) {
                    c.on_timeout(now);
                }
            }
            if std::env::var("LF_TRACE").is_ok() && now / 20_000 != last_trace {
                last_trace = now / 20_000;
                eprintln!(
                    "{:6} ms stream {:.1} MB dg {got_dg} cwnd {} srtt {} pace {:.1} MB/s burst {} | {}",
                    now / 1000,
                    got_stream as f64 / 1e6,
                    host.rec.cc.window(),
                    host.rec.smoothed_rtt,
                    host.pacer.rate() as f64 / 1e6,
                    host.pacer.burst(),
                    host.rec.cc.describe()
                );
            }
            while fed < queued && host.datagram_room() > 0 {
                host.send_datagram(now, &payload);
                fed += 1;
            }
            while viewer.recv_datagram(&mut buf).is_some() {
                got_dg += 1;
            }
            let n = viewer.stream_readable(stream).len();
            if n > 0 {
                viewer.stream_consume(stream, n);
                got_stream += n;
            }
            // Every datagram is delivered, or dropped at send (the window's rule) or lost.
            let gone = (host.stats.datagrams_dropped_send + host.stats.datagrams_lost) as usize;
            if got_dg + gone >= count && dg_done.is_none() {
                dg_done = Some(now);
            }
            if got_stream >= stream_bytes && stream_done.is_none() {
                stream_done = Some(now);
            }
            while let Some(n) = host.poll_transmit(now, &mut buf) {
                let _ = hs.send(&buf[..n]);
            }
            while let Some(n) = viewer.poll_transmit(now, &mut buf) {
                let _ = vs.send(&buf[..n]);
            }
            let next = [host.timeout(), viewer.timeout(), (queued < count).then_some(now + 1000)]
                .into_iter()
                .flatten()
                .min();
            let wait_ms = next.map_or(5, |t| t.saturating_sub(us()).div_ceil(1000).min(5)) as i32;
            if wait_ms > 0 {
                wakes += 1;
                let mut fds = [
                    PollFd {
                        fd: hs.as_raw_fd(),
                        events: 1,
                        revents: 0,
                    },
                    PollFd {
                        fd: vs.as_raw_fd(),
                        events: 1,
                        revents: 0,
                    },
                ];
                // SAFETY: two valid pollfds.
                unsafe { poll(fds.as_mut_ptr(), 2, wait_ms) };
            }
        }
        let secs = |t: Option<u64>| t.map_or(f64::NAN, |t| t as f64 / 1e6);
        let total = (got_dg * 1150 + got_stream) as f64;
        let end = dg_done.max(stream_done).unwrap_or(us());
        println!(
            "{} round {round}: datagrams {got_dg}/{count} in {:.3} s, stream {:.1}/{:.1} MB in {:.3} s; {:.1} MB/s overall; \
             host pkts {} paced {} lost {} dg sent {} dropped {} lost {} viewer dg rx {}; cwnd {} srtt {} min {} µs pace {:.1} MB/s; poll sleeps {wakes}",
            if pace { "pace" } else { "nopace" },
            secs(dg_done),
            got_stream as f64 / 1e6,
            stream_bytes as f64 / 1e6,
            secs(stream_done),
            total / (end as f64 / 1e6) / 1e6,
            host.stats.packets_sent,
            host.stats.paced,
            host.rec.lost_packets,
            host.stats.datagrams_sent,
            host.stats.datagrams_dropped_send,
            host.stats.datagrams_lost,
            viewer.stats.datagrams_received,
            host.rec.cc.window(),
            host.rec.smoothed_rtt,
            host.rec.min_rtt,
            host.pacer.rate() as f64 / 1e6,
        );
    }
}
