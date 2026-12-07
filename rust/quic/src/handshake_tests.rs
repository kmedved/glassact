//! End-to-end QUIC v1 handshake, loss recovery, flow control, and key-update tests using real
//! macOS `Security.framework` P-256 ECDH & ECDSA (`AppleCrypto`).

#![cfg(target_os = "macos")]

use crate::apple_crypto::AppleCrypto;
use crate::conn::{ClientConfig, CloseReason, Connection, MtuState, ServerConfig, StreamPriority};
use crate::recovery::{DeliveryRate, Space};
use crate::transport_params::TransportParams;
use std::collections::VecDeque;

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

struct Pair {
    client: Connection<DeliveryRate>,
    server: Connection<DeliveryRate>,
    c2s: VecDeque<(u64, Vec<u8>)>,
    s2c: VecDeque<(u64, Vec<u8>)>,
    now: u64,
    delay_us: u64,
    loss_pct: u64,
    reorder_pct: u64,
    rng: Rng,
    c_key_id: [u8; 32],
    s_key_id: [u8; 32],
    /// Largest datagram each side emitted, and the client's first (its Initial).
    largest_c2s: usize,
    largest_s2c: usize,
    first_c2s: usize,
    /// The path's MTU as a UDP payload: anything larger is dropped (counted in `largest_*` first).
    path_mtu: usize,
}

impl Pair {
    fn new(
        client_tp: TransportParams,
        server_tp: TransportParams,
        client_alpns: Vec<Vec<u8>>,
        server_alpns: Vec<Vec<u8>>,
        server_accepts_client: bool,
        client_accepts_server: bool,
    ) -> Self {
        Self::with_max_packets(
            client_tp,
            server_tp,
            client_alpns,
            server_alpns,
            server_accepts_client,
            client_accepts_server,
            1452,
            1452,
        )
    }

    #[allow(clippy::too_many_arguments)]
    fn with_max_packets(
        client_tp: TransportParams,
        server_tp: TransportParams,
        client_alpns: Vec<Vec<u8>>,
        server_alpns: Vec<Vec<u8>>,
        server_accepts_client: bool,
        client_accepts_server: bool,
        client_max_packet: usize,
        server_max_packet: usize,
    ) -> Self {
        let c_crypto = AppleCrypto::generate("glassact-viewer").unwrap();
        let s_crypto = AppleCrypto::generate("glassact-host").unwrap();
        let c_key_id = c_crypto.key_id();
        let s_key_id = s_crypto.key_id();
        let c_cert = c_crypto.cert_der().to_vec();
        let s_cert = s_crypto.cert_der().to_vec();

        let client = Connection::client(
            ClientConfig {
                alpns: client_alpns,
                cert_der: c_cert,
                server_name: None,
                max_packet: client_max_packet,
                transport_params: client_tp,
            },
            DeliveryRate::new(client_max_packet as u64),
            Box::new(c_crypto),
            Box::new(move |peer, _| client_accepts_server && peer.key_id == s_key_id),
        )
        .unwrap();

        let server = Connection::server(
            ServerConfig {
                alpns: server_alpns,
                cert_der: s_cert,
                require_client_auth: true,
                max_packet: server_max_packet,
                transport_params: server_tp,
            },
            DeliveryRate::new(server_max_packet as u64),
            Box::new(s_crypto),
            Box::new(move |peer, _| server_accepts_client && peer.key_id == c_key_id),
        )
        .unwrap();

        Pair {
            client,
            server,
            c2s: VecDeque::new(),
            s2c: VecDeque::new(),
            now: 0,
            delay_us: 10_000,
            loss_pct: 0,
            reorder_pct: 0,
            rng: Rng(42),
            c_key_id,
            s_key_id,
            largest_c2s: 0,
            largest_s2c: 0,
            first_c2s: 0,
            path_mtu: usize::MAX,
        }
    }

    fn enqueue(&mut self, to_server: bool, pkt: Vec<u8>) {
        if to_server {
            if self.first_c2s == 0 {
                self.first_c2s = pkt.len();
            }
            self.largest_c2s = self.largest_c2s.max(pkt.len());
        } else {
            self.largest_s2c = self.largest_s2c.max(pkt.len());
        }
        if pkt.len() > self.path_mtu || (self.loss_pct > 0 && (self.rng.next() % 100) < self.loss_pct) {
            return;
        }
        let extra = if self.reorder_pct > 0 && (self.rng.next() % 100) < self.reorder_pct {
            self.delay_us / 2
        } else {
            0
        };
        let at = self.now + self.delay_us + extra;
        let q = if to_server { &mut self.c2s } else { &mut self.s2c };
        // Keep queue ordered by delivery time so reordering actually swaps packet arrival order.
        let pos = q.iter().position(|(t, _)| *t > at).unwrap_or(q.len());
        q.insert(pos, (at, pkt));
    }

    /// Drives the virtual network until `stop` returns true or `max_us` elapses.
    fn drive(&mut self, max_us: u64, mut stop: impl FnMut(&mut Self) -> bool) {
        let end = self.now + max_us;
        let mut buf = [0u8; 2048];
        while self.now <= end {
            while let Some(n) = self.client.poll_transmit(self.now, &mut buf) {
                self.enqueue(true, buf[..n].to_vec());
            }
            while let Some(n) = self.server.poll_transmit(self.now, &mut buf) {
                self.enqueue(false, buf[..n].to_vec());
            }
            while self.c2s.front().is_some_and(|(t, _)| *t <= self.now) {
                let (_, mut pkt) = self.c2s.pop_front().unwrap();
                self.server.recv(self.now, &mut pkt);
            }
            while self.s2c.front().is_some_and(|(t, _)| *t <= self.now) {
                let (_, mut pkt) = self.s2c.pop_front().unwrap();
                self.client.recv(self.now, &mut pkt);
            }
            if self.client.timeout().is_some_and(|t| t <= self.now) {
                self.client.on_timeout(self.now);
            }
            if self.server.timeout().is_some_and(|t| t <= self.now) {
                self.server.on_timeout(self.now);
            }
            while let Some(n) = self.client.poll_transmit(self.now, &mut buf) {
                self.enqueue(true, buf[..n].to_vec());
            }
            while let Some(n) = self.server.poll_transmit(self.now, &mut buf) {
                self.enqueue(false, buf[..n].to_vec());
            }
            if stop(self) {
                return;
            }
            let next = [
                self.c2s.front().map(|(t, _)| *t),
                self.s2c.front().map(|(t, _)| *t),
                self.client.timeout(),
                self.server.timeout(),
            ]
            .into_iter()
            .flatten()
            .min();
            match next {
                Some(t) if t <= end => self.now = t.max(self.now + 1),
                _ => break,
            }
        }
    }
}

#[test]
fn mutual_tls_handshake_streams_datagrams_and_key_updates() {
    let mut p = Pair::new(
        TransportParams::glassact(1452),
        TransportParams::glassact(1452),
        vec![b"glassact".to_vec()],
        vec![b"glassact".to_vec()],
        true,
        true,
    );
    p.drive(2_000_000, |p| p.client.is_confirmed() && p.server.is_confirmed());
    assert!(p.client.is_established() && p.client.is_confirmed());
    assert!(p.server.is_established() && p.server.is_confirmed());
    assert_eq!(p.client.negotiated_alpn(), Some(&b"glassact"[..]));
    assert_eq!(p.server.negotiated_alpn(), Some(&b"glassact"[..]));
    assert_eq!(p.client.peer_cert().unwrap().key_id, p.s_key_id);
    assert_eq!(p.server.peer_cert().unwrap().key_id, p.c_key_id);
    assert_eq!(p.client.peer_cert().unwrap().common_name, "glassact-host");
    assert_eq!(p.server.peer_cert().unwrap().common_name, "glassact-viewer");

    // Host opens control stream (1) and video stream (5); exchange messages & datagrams both ways.
    let ctl = p.server.open_stream(true, StreamPriority::Control).unwrap();
    assert_eq!(ctl, 1);
    p.server.stream_write(ctl, b"HELLO\n");
    let vid = p.server.open_stream(true, StreamPriority::Normal).unwrap();
    assert_eq!(vid, 5);
    p.server.stream_write(vid, b"Vvideo-payload");
    assert!(p.server.send_datagram(p.now, b"host-tile-0"));

    p.drive(200_000, |p| {
        p.client.stream_readable(ctl) == b"HELLO\n" && p.client.stream_readable(vid) == b"Vvideo-payload"
    });
    assert_eq!(p.client.stream_readable(ctl), b"HELLO\n");
    p.client.stream_consume(ctl, 6);
    assert_eq!(p.client.stream_readable(vid), b"Vvideo-payload");
    p.client.stream_consume(vid, 14);
    let mut dg_buf = [0u8; 64];
    let n = p.client.recv_datagram(&mut dg_buf).unwrap();
    assert_eq!(&dg_buf[..n], b"host-tile-0");

    // Client replies on stream 1 and sends a datagram back.
    p.client.stream_write(ctl, b"HELLO_OK\n");
    assert!(p.client.send_datagram(p.now, b"viewer-ack-0"));
    p.drive(200_000, |p| p.server.stream_readable(ctl) == b"HELLO_OK\n");
    assert_eq!(p.server.stream_readable(ctl), b"HELLO_OK\n");
    p.server.stream_consume(ctl, 9);
    let n = p.server.recv_datagram(&mut dg_buf).unwrap();
    assert_eq!(&dg_buf[..n], b"viewer-ack-0");

    // Explicit key update from server, then from client!
    assert!(p.server.initiate_key_update());
    p.server.stream_write(ctl, b"AFTER_KU_1\n");
    p.drive(200_000, |p| {
        p.client.stream_readable(ctl) == b"AFTER_KU_1\n" && p.server.key_updates_completed() == 1
    });
    assert_eq!(p.client.stream_readable(ctl), b"AFTER_KU_1\n");
    p.client.stream_consume(ctl, 11);
    assert_eq!(p.client.key_updates_completed(), 1);
    assert_eq!(p.server.key_updates_completed(), 1);
    assert!(p.client.tx_key_phase() && p.server.tx_key_phase());

    // RFC 9001 §6.2: client sent only an ACK in phase 1 (unacknowledged), so it must wait until a
    // phase-1 packet it sends is acknowledged before initiating a second key update.
    assert!(!p.client.initiate_key_update());
    p.client.stream_write(ctl, b"ACK_KU_1\n");
    p.drive(200_000, |p| {
        p.server.stream_readable(ctl) == b"ACK_KU_1\n" && p.client.initiate_key_update()
    });
    p.server.stream_consume(ctl, 9);
    assert!(!p.client.tx_key_phase());
    p.client.stream_write(ctl, b"AFTER_KU_2\n");
    p.drive(200_000, |p| {
        p.server.stream_readable(ctl) == b"AFTER_KU_2\n" && p.client.key_updates_completed() == 2
    });
    assert_eq!(p.server.stream_readable(ctl), b"AFTER_KU_2\n");
    assert_eq!(p.client.key_updates_completed(), 2);
    assert_eq!(p.server.key_updates_completed(), 2);
    assert!(!p.client.tx_key_phase() && !p.server.tx_key_phase());

    // Clean application close.
    p.server.close(true, 0, b"goodbye");
    p.drive(100_000, |p| p.client.is_closed());
    assert_eq!(
        p.client.close_reason(),
        Some(&CloseReason::Peer {
            app: true,
            error: 0,
            reason: "goodbye".into(),
        })
    );
}

#[test]
fn handshake_and_automatic_key_updates_under_loss_and_reordering() {
    let mut p = Pair::new(
        TransportParams::glassact(1452),
        TransportParams::glassact(1452),
        vec![b"glassact".to_vec()],
        vec![b"glassact".to_vec()],
        true,
        true,
    );
    p.loss_pct = 15;
    p.reorder_pct = 25;
    p.drive(10_000_000, |p| p.client.is_confirmed() && p.server.is_confirmed());
    assert!(p.client.is_confirmed(), "client failed to confirm under 15% loss");
    assert!(p.server.is_confirmed(), "server failed to confirm under 15% loss");

    // Trigger automatic key updates every 15 packets while transferring 200 KiB under loss & reordering!
    p.server.set_key_update_after(15);
    p.loss_pct = 5;
    let payload: Vec<u8> = (0..200_000u32).map(|i| (i.wrapping_mul(31) >> 3) as u8).collect();
    let s = p.server.open_stream(true, StreamPriority::Normal).unwrap();
    p.server.stream_write(s, &payload);
    p.server.stream_finish(s);

    let mut received = Vec::with_capacity(payload.len());
    p.drive(10_000_000, |p| {
        let r = p.client.stream_readable(s);
        if !r.is_empty() {
            received.extend_from_slice(r);
            let n = r.len();
            p.client.stream_consume(s, n);
        }
        p.client.stream_finished(s)
    });
    assert_eq!(received, payload);
    assert!(
        p.server.key_updates_completed() >= 3 && p.client.key_updates_completed() >= 3,
        "expected >= 3 automatic key updates, got server={} client={}",
        p.server.key_updates_completed(),
        p.client.key_updates_completed()
    );
}

#[test]
fn tight_flow_control_replenishes_max_data_and_max_stream_data() {
    let mut small_tp = TransportParams::glassact(1452);
    small_tp.initial_max_data = 16 * 1024;
    small_tp.initial_max_stream_data_bidi_local = 8 * 1024;
    small_tp.initial_max_stream_data_bidi_remote = 8 * 1024;
    let mut p = Pair::new(
        small_tp.clone(),
        small_tp,
        vec![b"glassact".to_vec()],
        vec![b"glassact".to_vec()],
        true,
        true,
    );
    p.loss_pct = 5;
    p.drive(5_000_000, |p| p.client.is_confirmed() && p.server.is_confirmed());
    assert!(p.client.is_confirmed() && p.server.is_confirmed());

    let data: Vec<u8> = (0..128 * 1024).map(|i| (i % 251) as u8).collect();
    let s = p.server.open_stream(true, StreamPriority::Normal).unwrap();
    p.server.stream_write(s, &data);
    p.server.stream_finish(s);

    let mut got = Vec::with_capacity(data.len());
    p.drive(10_000_000, |p| {
        let r = p.client.stream_readable(s);
        if !r.is_empty() {
            got.extend_from_slice(r);
            let n = r.len();
            p.client.stream_consume(s, n);
        }
        p.client.stream_finished(s)
    });
    assert_eq!(got, data);
}

#[test]
fn rejects_unapproved_viewer_and_wrong_alpn_with_crypto_error() {
    // Unapproved viewer key -> CRYPTO_ERROR bad_certificate (0x12a).
    let mut p = Pair::new(
        TransportParams::glassact(1452),
        TransportParams::glassact(1452),
        vec![b"glassact".to_vec()],
        vec![b"glassact".to_vec()],
        false, // server rejects viewer
        true,
    );
    p.drive(2_000_000, |p| p.client.is_closed() && p.server.is_closed());
    assert!(!p.server.is_established());
    assert_eq!(
        p.server.close_reason(),
        Some(&CloseReason::Local {
            app: false,
            error: 0x0100 + 42,
        })
    );
    assert_eq!(
        p.client.close_reason(),
        Some(&CloseReason::Peer {
            app: false,
            error: 0x0100 + 42,
            reason: "tls error".into(),
        })
    );

    // ALPN mismatch -> CRYPTO_ERROR no_application_protocol (0x178).
    let mut p2 = Pair::new(
        TransportParams::glassact(1452),
        TransportParams::glassact(1452),
        vec![b"wrong-alpn".to_vec()],
        vec![b"glassact".to_vec()],
        true,
        true,
    );
    p2.drive(2_000_000, |p| p.client.is_closed() && p.server.is_closed());
    assert!(!p2.server.is_established() && !p2.client.is_established());
    assert_eq!(
        p2.client.close_reason(),
        Some(&CloseReason::Peer {
            app: false,
            error: 0x0100 + 120,
            reason: "tls error".into(),
        })
    );
}

#[test]
fn idle_timeout_closes_silent_connection() {
    let mut tp = TransportParams::glassact(1452);
    tp.max_idle_timeout = 500; // 500 ms
    let mut p = Pair::new(
        tp.clone(),
        tp,
        vec![b"glassact".to_vec()],
        vec![b"glassact".to_vec()],
        true,
        true,
    );
    p.drive(2_000_000, |p| p.client.is_confirmed() && p.server.is_confirmed());
    assert!(p.client.is_confirmed());
    // Stop delivering packets; advance time past the 500 ms idle timeout (and 3 * PTO).
    p.now += 2_000_000;
    p.client.on_timeout(p.now);
    assert!(p.client.is_closed());
    assert_eq!(p.client.close_reason(), Some(&CloseReason::IdleTimeout));
}

#[test]
fn hostile_datagrams_never_panic() {
    let mut rng = Rng(0xfeed_face);
    let mut buf = vec![0u8; 1500];

    // Pre-handshake server & client fed random, truncated, and header-shaped garbage.
    let mut p = Pair::new(
        TransportParams::glassact(1452),
        TransportParams::glassact(1452),
        vec![b"glassact".to_vec()],
        vec![b"glassact".to_vec()],
        true,
        true,
    );
    for i in 0..2000u64 {
        let len = (rng.next() as usize) % buf.len();
        for b in &mut buf[..len] {
            *b = rng.next() as u8;
        }
        if len > 0 && i % 3 == 0 {
            buf[0] = (buf[0] & 0x3f) | if i % 6 == 0 { 0xc0 } else { 0x40 };
        }
        let mut c = buf[..len].to_vec();
        p.server.recv(i * 100, &mut c);
        let mut c2 = buf[..len].to_vec();
        p.client.recv(i * 100, &mut c2);
    }

    // Mutate real handshake and 1-RTT packets across every byte offset.
    let mut p2 = Pair::new(
        TransportParams::glassact(1452),
        TransportParams::glassact(1452),
        vec![b"glassact".to_vec()],
        vec![b"glassact".to_vec()],
        true,
        true,
    );
    let mut out = [0u8; 2048];
    let n = p2.client.poll_transmit(0, &mut out).unwrap();
    let ch_pkt = out[..n].to_vec();
    for cut in [0, 1, 5, 10, 30, 100, 1199] {
        let mut trunc = ch_pkt[..cut.min(ch_pkt.len())].to_vec();
        p2.server.recv(1000, &mut trunc);
    }
    for flip in (0..ch_pkt.len()).step_by(17) {
        let mut bad = ch_pkt.clone();
        bad[flip] ^= 0x5a;
        p2.server.recv(2000, &mut bad);
    }
    // After surviving all hostile packets, the real handshake must still succeed!
    let mut real = ch_pkt;
    p2.server.recv(3000, &mut real);
    p2.now = 3000;
    p2.drive(2_000_000, |p| p.client.is_confirmed() && p.server.is_confirmed());
    assert!(p2.client.is_confirmed() && p2.server.is_confirmed());

    // Now feed 1,000 hostile packets to the established 1-RTT connection.
    for i in 0..1000u64 {
        let len = (rng.next() as usize) % 256;
        for b in &mut buf[..len] {
            *b = rng.next() as u8;
        }
        let mut c = buf[..len].to_vec();
        p2.server.recv(p2.now + i, &mut c);
        let mut c2 = buf[..len].to_vec();
        p2.client.recv(p2.now + i, &mut c2);
    }
    // Connection remains healthy and can still exchange data after forged packets.
    let ctl = p2.server.open_stream(true, StreamPriority::Control).unwrap();
    p2.server.stream_write(ctl, b"STILL_ALIVE");
    p2.drive(200_000, |p| p.client.stream_readable(ctl) == b"STILL_ALIVE");
    assert_eq!(p2.client.stream_readable(ctl), b"STILL_ALIVE");
}

#[test]
fn stream_reset_notifies_peer_and_clears_backlog() {
    let mut p = Pair::new(
        TransportParams::glassact(1452),
        TransportParams::glassact(1452),
        vec![b"glassact-2".to_vec()],
        vec![b"glassact-2".to_vec()],
        true,
        true,
    );
    p.drive(2_000_000, |p| p.client.is_confirmed() && p.server.is_confirmed());
    assert!(p.client.is_confirmed());

    let vid = p.server.open_stream(false, StreamPriority::Normal).unwrap();
    let payload = vec![0x56u8; 32 * 1024];
    p.server.stream_write(vid, &payload);
    assert_eq!(p.server.stream_unacked(vid), payload.len() as u64);

    // Send a few packets, then abruptly reset the stream before it finishes.
    p.drive(20_000, |p| !p.client.stream_readable(vid).is_empty());
    p.server.stream_reset(vid, 0x01);
    assert_eq!(p.server.stream_unacked(vid), 0);

    // Drive with loss so RESET_STREAM retransmission is also exercised.
    p.loss_pct = 20;
    p.drive(2_000_000, |p| p.client.stream_was_reset(vid));
    assert!(p.client.stream_was_reset(vid));
    assert!(p.client.stream_finished(vid));
    assert!(p.client.active_recv_streams().contains(&vid));

    // A replacement video stream on the same connection works normally.
    let vid2 = p.server.open_stream(false, StreamPriority::Normal).unwrap();
    assert_ne!(vid2, vid);
    p.server.stream_write(vid2, b"VNEW");
    p.drive(1_000_000, |p| p.client.stream_readable(vid2) == b"VNEW");
    assert_eq!(p.client.stream_readable(vid2), b"VNEW");
    assert!(!p.client.stream_was_reset(vid2));
}

#[test]
fn peek_dcid_parses_long_and_short_headers() {
    use crate::conn::{CID_LEN, peek_dcid};

    // Valid QUIC v1 Initial long header.
    let mut init = vec![0xc0, 0x00, 0x00, 0x00, 0x01, 8];
    init.extend_from_slice(&[1, 2, 3, 4, 5, 6, 7, 8]);
    init.extend_from_slice(&[0; 20]);
    let (cid, is_init) = peek_dcid(&init, CID_LEN).unwrap();
    assert_eq!(cid.as_slice(), &[1, 2, 3, 4, 5, 6, 7, 8]);
    assert!(is_init);

    // Handshake long header (type = 2 -> bits 0x20): valid DCID, not Initial.
    let mut hs = init.clone();
    hs[0] = 0xe0;
    let (cid, is_init) = peek_dcid(&hs, CID_LEN).unwrap();
    assert_eq!(cid.as_slice(), &[1, 2, 3, 4, 5, 6, 7, 8]);
    assert!(!is_init);

    // Wrong QUIC version (v2): still parses DCID, not v1 Initial.
    let mut v2 = init.clone();
    v2[4] = 0x02;
    let (_, is_init) = peek_dcid(&v2, CID_LEN).unwrap();
    assert!(!is_init);

    // Valid 1-RTT short header.
    let short = [0x43, 9, 8, 7, 6, 5, 4, 3, 2, 0, 0, 0, 0];
    let (cid, is_init) = peek_dcid(&short, CID_LEN).unwrap();
    assert_eq!(cid.as_slice(), &[9, 8, 7, 6, 5, 4, 3, 2]);
    assert!(!is_init);

    // Invalid: missing fixed bit, empty, truncated, or oversized CID length.
    assert!(peek_dcid(&[], CID_LEN).is_none());
    assert!(peek_dcid(&[0x00; 20], CID_LEN).is_none());
    assert!(peek_dcid(&[0x80; 20], CID_LEN).is_none());
    assert!(peek_dcid(&[0x40, 1, 2, 3], CID_LEN).is_none());
    let bad_len = [
        0xc0, 0, 0, 0, 1, 21, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0,
    ];
    assert!(peek_dcid(&bad_len, CID_LEN).is_none());
}

/// A packet path with a 1200-byte ceiling (ICE/TURN, DESIGN §6.10): one endpoint configured at
/// `max_packet = 1200` holds BOTH directions to 1200 (it advertises `max_udp_payload_size = 1200`),
/// the client's first Initial is exactly 1200, and bulk stream + datagram traffic completes.
#[test]
fn handshake_and_bulk_at_max_packet_1200() {
    for (client_mp, server_mp) in [(1232usize, 1200usize), (1200, 1232), (1200, 1200)] {
        let mut p = Pair::with_max_packets(
            TransportParams::glassact(client_mp as u64),
            TransportParams::glassact(server_mp as u64),
            vec![b"glassact-2".to_vec()],
            vec![b"glassact-2".to_vec()],
            true,
            true,
            client_mp,
            server_mp,
        );
        p.drive(2_000_000, |p| p.client.is_confirmed() && p.server.is_confirmed());
        assert!(p.client.is_confirmed() && p.server.is_confirmed(), "{client_mp}/{server_mp}: no handshake");
        assert_eq!(p.first_c2s, 1200, "the client's Initial is padded to exactly 1200");
        assert!(p.client.max_datagram_payload() > 0 && p.server.max_datagram_payload() > 0);

        // 512 KiB on a stream plus 400 max-size datagrams each way.
        let payload: Vec<u8> = (0..512 * 1024u32).map(|i| (i.wrapping_mul(131) >> 5) as u8).collect();
        let s = p.server.open_stream(true, StreamPriority::Normal).unwrap();
        p.server.stream_write(s, &payload);
        p.server.stream_finish(s);
        let dg_server = vec![0xA5u8; p.server.max_datagram_payload()];
        let dg_client = vec![0x5Au8; p.client.max_datagram_payload()];
        let mut sent_s = 0;
        let mut sent_c = 0;
        let mut got_s = 0;
        let mut got_c = 0;
        let mut received = Vec::with_capacity(payload.len());
        let mut dg_buf = [0u8; 2048];
        p.drive(20_000_000, |p| {
            while sent_s < 400 && p.server.datagram_room() > 0 && p.server.send_datagram(p.now, &dg_server) {
                sent_s += 1;
            }
            while sent_c < 400 && p.client.datagram_room() > 0 && p.client.send_datagram(p.now, &dg_client) {
                sent_c += 1;
            }
            while p.client.recv_datagram(&mut dg_buf).is_some() {
                got_c += 1;
            }
            while p.server.recv_datagram(&mut dg_buf).is_some() {
                got_s += 1;
            }
            let r = p.client.stream_readable(s);
            if !r.is_empty() {
                received.extend_from_slice(r);
                let n = r.len();
                p.client.stream_consume(s, n);
            }
            p.client.stream_finished(s) && sent_s == 400 && sent_c == 400 && got_c == 400 && got_s == 400
        });
        assert_eq!(received, payload, "{client_mp}/{server_mp}: stream incomplete");
        assert_eq!((got_c, got_s), (400, 400), "{client_mp}/{server_mp}: datagrams lost on a lossless pair");
        assert!(p.largest_c2s <= 1200, "{client_mp}/{server_mp}: client sent {} B", p.largest_c2s);
        assert!(p.largest_s2c <= 1200, "{client_mp}/{server_mp}: server sent {} B", p.largest_s2c);
        assert_eq!(p.largest_s2c, 1200, "bulk fills packets to the ceiling");
    }
}

/// A confirmed pair with the handshake's tail (HANDSHAKE_DONE, acks) settled.
fn confirmed_pair() -> Pair {
    let mut p = Pair::new(
        TransportParams::glassact(1452),
        TransportParams::glassact(1452),
        vec![b"glassact-2".to_vec()],
        vec![b"glassact-2".to_vec()],
        true,
        true,
    );
    p.drive(2_000_000, |p| p.client.is_confirmed() && p.server.is_confirmed());
    assert!(p.client.is_confirmed() && p.server.is_confirmed());
    p.drive(300_000, |_| false);
    p
}

/// One client datagram (a DATAGRAM frame), as the wire carries it.
fn client_packet(p: &mut Pair, payload: &[u8]) -> Vec<u8> {
    let mut buf = [0u8; 2048];
    assert!(p.client.send_datagram(p.now, payload));
    let n = p.client.poll_transmit(p.now, &mut buf).expect("a packet");
    let packet = buf[..n].to_vec();
    assert!(p.client.poll_transmit(p.now, &mut buf).is_none(), "one packet");
    packet
}

/// The client's next `count` packets with every other one lost on the way (`count / 2` gaps in the
/// server's received packet numbers), the server's acks delivered.
fn lossy_uplink(p: &mut Pair, count: usize) {
    let mut buf = [0u8; 2048];
    let mut dg = [0u8; 256];
    for i in 0..count {
        p.now += 2_000;
        assert!(p.client.send_datagram(p.now, b"viewer-ack"));
        while let Some(n) = p.client.poll_transmit(p.now, &mut buf) {
            if i % 2 == 0 {
                p.server.recv(p.now, &mut buf[..n].to_vec());
            }
        }
        while let Some(n) = p.server.poll_transmit(p.now, &mut buf) {
            p.client.recv(p.now, &mut buf[..n].to_vec());
        }
        while p.server.recv_datagram(&mut dg).is_some() {}
    }
    assert!(!p.server.is_closed() && !p.client.is_closed());
}

/// DESIGN §13: the received set keeps only the highest ACK_RANGES (32) ranges, and a packet number
/// it forgot must stay received: after 40 loss gaps on the uplink, an old genuine packet replayed
/// (from any address) is still a duplicate — never processed again, never a reason to move the peer.
#[test]
fn replayed_old_packet_stays_a_duplicate_after_ack_ranges_are_forgotten() {
    let mut p = confirmed_pair();
    let mut dg = [0u8; 256];

    let captured = client_packet(&mut p, b"viewer-ack-captured");
    let before = p.server.stats.packets_received;
    p.server.recv(p.now, &mut captured.clone());
    assert_eq!(p.server.stats.packets_received, before + 1, "the original is new");
    assert!(p.server.recv_may_migrate(), "the original is the highest so far");
    assert!(p.server.recv_datagram(&mut dg).is_some());

    let before = p.server.stats.packets_received;
    p.server.recv(p.now, &mut captured.clone());
    assert_eq!(p.server.stats.packets_received, before, "an immediate replay is a duplicate");
    assert!(!p.server.recv_may_migrate());

    lossy_uplink(&mut p, 80);

    for round in 0..3 {
        let before = p.server.stats.packets_received;
        p.server.recv(p.now, &mut captured.clone());
        let redelivered = p.server.recv_datagram(&mut dg).map(|n| dg[..n].to_vec());
        assert_eq!(
            (p.server.stats.packets_received - before, redelivered),
            (0, None),
            "replay #{round}: the old packet was accepted as new and its DATAGRAM re-delivered"
        );
        assert!(!p.server.recv_may_migrate(), "replay #{round} may move the peer's address");
    }
}

/// The same, with the genuine client talking in between: none of 1000 replays of one captured
/// packet is ever accepted.
#[test]
fn one_captured_packet_is_never_accepted_again() {
    let mut p = confirmed_pair();
    let mut buf = [0u8; 2048];
    let mut dg = [0u8; 256];
    let captured = client_packet(&mut p, b"viewer-ack-captured");
    p.server.recv(p.now, &mut captured.clone());
    while p.server.recv_datagram(&mut dg).is_some() {}
    lossy_uplink(&mut p, 80);
    let mut accepted = 0;
    let mut redelivered = 0;
    let mut migrations = 0;
    for _ in 0..1000 {
        p.now += 1_000;
        let before = p.server.stats.packets_received;
        p.server.recv(p.now, &mut captured.clone());
        accepted += p.server.stats.packets_received - before;
        migrations += p.server.recv_may_migrate() as u32;
        while p.server.recv_datagram(&mut dg).is_some() {
            redelivered += 1;
        }
        assert!(p.client.send_datagram(p.now, b"viewer-ack"));
        while let Some(n) = p.client.poll_transmit(p.now, &mut buf) {
            p.server.recv(p.now, &mut buf[..n].to_vec());
        }
        while let Some(n) = p.server.poll_transmit(p.now, &mut buf) {
            p.client.recv(p.now, &mut buf[..n].to_vec());
        }
        while p.server.recv_datagram(&mut dg).is_some() {}
    }
    assert_eq!((accepted, redelivered, migrations), (0, 0, 0));
    assert!(!p.server.is_closed());
}

/// RFC 9000 §9.3: only the highest-numbered packet so far may move the peer's address. A reordered
/// (older) packet is still processed — its data delivered — but never migrates; nor does a replay.
#[test]
fn only_the_highest_packet_number_may_migrate() {
    let mut p = confirmed_pair();
    let mut dg = [0u8; 256];
    let older = client_packet(&mut p, b"first");
    let newer = client_packet(&mut p, b"second");

    p.server.recv(p.now, &mut newer.clone());
    assert!(p.server.recv_may_migrate(), "the newest packet may migrate");
    let before = p.server.stats.packets_received;
    p.server.recv(p.now, &mut older.clone());
    assert_eq!(p.server.stats.packets_received, before + 1, "a reordered packet is still new");
    assert!(!p.server.recv_may_migrate(), "a reordered packet never migrates");
    let mut got = Vec::new();
    while let Some(n) = p.server.recv_datagram(&mut dg) {
        got.push(dg[..n].to_vec());
    }
    assert_eq!(got, [b"second".to_vec(), b"first".to_vec()], "both delivered");

    p.server.recv(p.now, &mut newer.clone());
    assert!(!p.server.recv_may_migrate(), "a replay of the newest never migrates");

    // A gap within the remembered ranges stays receivable: genuine reordering isn't the floor's.
    let a = client_packet(&mut p, b"a");
    let b = client_packet(&mut p, b"b");
    let c = client_packet(&mut p, b"c");
    p.server.recv(p.now, &mut a.clone());
    p.server.recv(p.now, &mut c.clone());
    let before = p.server.stats.packets_received;
    p.server.recv(p.now, &mut b.clone());
    assert_eq!(p.server.stats.packets_received, before + 1, "a late packet above the floor is new");
    assert!(!p.server.recv_may_migrate());
}

/// Post-blackout recovery: after a 3 s two-way blackout with periodic 125 ms control heartbeats
/// and heavy normal-stream traffic filling cwnd, receiving any authentic peer packet after
/// restore immediately arms a rate-limited probe that retransmits the oldest unacked control
/// chunk, and bounded 1-RTT PTO (<= 500 ms) prevents multi-second silence even without peer traffic.
#[test]
fn post_blackout_3s_control_stream_recovers_promptly() {
    let mut p = confirmed_pair();
    let ctrl = p.server.open_stream(true, StreamPriority::Control).unwrap();
    let bulk = p.server.open_stream(true, StreamPriority::Normal).unwrap();

    // Establish RTT & deliver an initial control marker.
    p.server.stream_write(ctrl, b"HELLO000");
    let mut got_ctrl = Vec::new();
    p.drive(500_000, |p| {
        let r = p.client.stream_readable(ctrl);
        if !r.is_empty() {
            got_ctrl.extend_from_slice(r);
            let n = r.len();
            p.client.stream_consume(ctrl, n);
        }
        got_ctrl.len() >= 8
    });
    assert_eq!(got_ctrl, b"HELLO000");

    // 3-second bidirectional blackout: drop all packets while server sends 125 ms control
    // heartbeats and bursts of normal stream data (filling cwnd).
    let blackout_start = p.now;
    let blackout_end = blackout_start + 3_000_000;
    let mut next_hb = blackout_start + 125_000;
    let mut buf = [0u8; 2048];
    let mut expected_ctrl_bytes = got_ctrl.len();
    p.server.stream_write(bulk, &vec![0xBB; 64 * 1024]);
    while p.now < blackout_end {
        let next_t = [p.client.timeout(), p.server.timeout(), Some(next_hb), Some(blackout_end)]
            .into_iter()
            .flatten()
            .min()
            .unwrap();
        p.now = next_t;
        if p.now >= next_hb && p.now < blackout_end {
            p.server.stream_write(ctrl, b"LEASE_HB_0123456");
            expected_ctrl_bytes += 16;
            next_hb += 125_000;
        }
        if p.client.timeout().is_some_and(|t| t <= p.now) {
            p.client.on_timeout(p.now);
        }
        if p.server.timeout().is_some_and(|t| t <= p.now) {
            p.server.on_timeout(p.now);
        }
        // Drop every packet in both directions during the blackout.
        while p.client.poll_transmit(p.now, &mut buf).is_some() {}
        while p.server.poll_transmit(p.now, &mut buf).is_some() {}
    }
    p.c2s.clear();
    p.s2c.clear();
    assert!(p.server.rec.pto_count > 0, "server must have entered PTO backoff during 3 s blackout");

    // Restore traffic at `blackout_end` and measure time until the client receives fresh control
    // bytes after the blackout (including a post-restore lease written at +125 ms).
    let restore_at = p.now;
    p.server.stream_write(ctrl, b"POST_RESTORE_OK!");
    expected_ctrl_bytes += 16;

    // 1. Peer-packet liveness trigger: if the client sends a single authentic packet at +15 ms,
    // the server immediately arms a probe retransmitting the oldest control hole, delivering ALL
    // control bytes well under 150 ms.
    p.now = restore_at + 15_000;
    let mut ping = client_packet(&mut p, b"wake");
    p.server.recv(p.now, &mut ping);
    let mut first_post_restore_ctrl: Option<u64> = None;
    p.drive(2_000_000, |p| {
        let r = p.client.stream_readable(ctrl);
        if !r.is_empty() {
            if first_post_restore_ctrl.is_none() {
                first_post_restore_ctrl = Some(p.now - restore_at);
            }
            got_ctrl.extend_from_slice(r);
            let n = r.len();
            p.client.stream_consume(ctrl, n);
        }
        let br = p.client.stream_readable(bulk);
        if !br.is_empty() {
            let n = br.len();
            p.client.stream_consume(bulk, n);
        }
        got_ctrl.len() >= expected_ctrl_bytes
    });
    let first_ms = first_post_restore_ctrl.expect("control stream never delivered") / 1000;
    let full_ms = (p.now - restore_at) / 1000;
    assert!(first_ms < 150, "first post-restore control byte took {first_ms} ms (expected < 150 ms)");
    assert!(full_ms < 250, "full control flush took {full_ms} ms (expected < 250 ms)");
    assert!(got_ctrl.ends_with(b"POST_RESTORE_OK!"));
}

/// Even with ZERO client packets after a 3 s blackout, bounded 1-RTT PTO (<= 500 ms) ensures
/// the server probes and delivers the stalled control stream well under 650 ms (not 1.9–3.8 s).
#[test]
fn post_blackout_3s_recovers_within_bounded_pto_without_client_wake() {
    let mut p = confirmed_pair();
    let ctrl = p.server.open_stream(true, StreamPriority::Control).unwrap();
    let bulk = p.server.open_stream(true, StreamPriority::Normal).unwrap();

    p.server.stream_write(ctrl, b"INIT1234");
    let mut got_ctrl = Vec::new();
    p.drive(500_000, |p| {
        let r = p.client.stream_readable(ctrl);
        if !r.is_empty() {
            got_ctrl.extend_from_slice(r);
            let n = r.len();
            p.client.stream_consume(ctrl, n);
        }
        got_ctrl.len() >= 8
    });

    let blackout_end = p.now + 3_000_000;
    let mut next_hb = p.now + 125_000;
    let mut buf = [0u8; 2048];
    let mut expected = got_ctrl.len();
    p.server.stream_write(bulk, &vec![0xCC; 64 * 1024]);
    while p.now < blackout_end {
        let next_t = [p.client.timeout(), p.server.timeout(), Some(next_hb), Some(blackout_end)]
            .into_iter()
            .flatten()
            .min()
            .unwrap();
        p.now = next_t;
        if p.now >= next_hb && p.now < blackout_end {
            p.server.stream_write(ctrl, b"HEARTBEAT_16BYTE");
            expected += 16;
            next_hb += 125_000;
        }
        if p.client.timeout().is_some_and(|t| t <= p.now) {
            p.client.on_timeout(p.now);
        }
        if p.server.timeout().is_some_and(|t| t <= p.now) {
            p.server.on_timeout(p.now);
        }
        while p.client.poll_transmit(p.now, &mut buf).is_some() {}
        while p.server.poll_transmit(p.now, &mut buf).is_some() {}
    }
    p.c2s.clear();
    p.s2c.clear();

    let restore_at = p.now;
    p.server.stream_write(ctrl, b"FINAL_OK_16BYTES");
    expected += 16;

    p.drive(2_000_000, |p| {
        let r = p.client.stream_readable(ctrl);
        if !r.is_empty() {
            got_ctrl.extend_from_slice(r);
            let n = r.len();
            p.client.stream_consume(ctrl, n);
        }
        let br = p.client.stream_readable(bulk);
        if !br.is_empty() {
            let n = br.len();
            p.client.stream_consume(bulk, n);
        }
        got_ctrl.len() >= expected
    });
    let elapsed_ms = (p.now - restore_at) / 1000;
    assert!(elapsed_ms < 650, "silent-client 3 s blackout recovery took {elapsed_ms} ms (expected < 650 ms)");
    assert!(got_ctrl.ends_with(b"FINAL_OK_16BYTES"));
}

/// Path MTU probing (darko-display Wave 6A-2): both ends accept 1452-byte packets (advertised) and send
/// 1232 until one probe of 1452 proves the path.
fn mtu_pair(client_accepts: u64, path_mtu: usize) -> Pair {
    let mut p = Pair::with_max_packets(
        TransportParams::glassact(client_accepts),
        TransportParams::glassact(1452),
        vec![b"glassact-2".to_vec()],
        vec![b"glassact-2".to_vec()],
        true,
        true,
        1232,
        1232,
    );
    p.path_mtu = path_mtu;
    p.drive(2_000_000, |p| p.client.is_confirmed() && p.server.is_confirmed());
    assert!(p.client.is_confirmed() && p.server.is_confirmed());
    p
}

/// `us` of the session: a 3000-byte write on `s` from the server, then everything due in the next
/// `us` (the clock ends there even when nothing is due), what reached the client consumed.
fn session_step(p: &mut Pair, s: u64, us: u64, received: &mut usize) {
    p.server.stream_write(s, &[9u8; 3000]);
    let end = p.now + us;
    p.drive(us, |p| {
        let n = p.client.stream_readable(s).len();
        p.client.stream_consume(s, n);
        *received += n;
        false
    });
    p.now = p.now.max(end);
}

/// 256 KiB from the server on a stream, delivered whole.
fn bulk_s2c(p: &mut Pair) {
    let payload: Vec<u8> = (0..256 * 1024u32).map(|i| (i.wrapping_mul(97) >> 3) as u8).collect();
    let s = p.server.open_stream(true, StreamPriority::Normal).unwrap();
    p.server.stream_write(s, &payload);
    p.server.stream_finish(s);
    let mut received = Vec::with_capacity(payload.len());
    p.drive(20_000_000, |p| {
        let r = p.client.stream_readable(s);
        if !r.is_empty() {
            received.extend_from_slice(r);
            let n = r.len();
            p.client.stream_consume(s, n);
        }
        p.client.stream_finished(s)
    });
    assert_eq!(received, payload, "stream incomplete");
}

#[test]
fn an_acknowledged_probe_raises_the_packet_size() {
    let mut p = mtu_pair(1452, usize::MAX);
    assert_eq!((p.server.max_packet(), p.server.mtu_state()), (1232, MtuState::Base));
    assert!(!p.server.probe_mtu(1232), "not above the current size");
    assert!(!p.server.probe_mtu(1500), "over the peer's limit");
    assert!(p.server.probe_mtu(1452));
    assert!(!p.server.probe_mtu(1452), "one at a time");
    p.largest_s2c = 0;
    p.drive(2_000_000, |p| p.server.mtu_state() != MtuState::Probing);
    assert_eq!(
        (p.server.mtu_state(), p.server.max_packet()),
        (MtuState::Validated, 1452)
    );
    assert_eq!(p.largest_s2c, 1452, "the probe is exactly its size");
    assert!(p.server.max_datagram_payload() > 1200);
    p.largest_s2c = 0;
    bulk_s2c(&mut p);
    assert!(
        p.largest_s2c > 1232 && p.largest_s2c <= 1452,
        "bulk packets up to the validated size: {}",
        p.largest_s2c
    );
    assert_eq!(p.client.max_packet(), 1232, "the other direction isn't probed");
}

#[test]
fn a_probe_the_path_drops_leaves_the_size_and_no_loss_counted() {
    let mut p = mtu_pair(1452, 1300); // a 1300-byte path: a VPN tunnel, say
    let lost = p.server.rec.lost_packets;
    let bytes_in_flight = p.server.rec.bytes_in_flight;
    assert!(p.server.probe_mtu(1452));
    p.drive(10_000, |_| false); // it goes out
    assert_eq!(
        p.server.rec.bytes_in_flight, bytes_in_flight,
        "outside the congestion window"
    );
    p.drive(3_000_000, |p| p.server.mtu_state() != MtuState::Probing);
    assert_eq!((p.server.mtu_state(), p.server.max_packet()), (MtuState::Failed, 1232));
    assert_eq!(p.server.rec.lost_packets, lost, "a lost probe is no counted loss");
    p.largest_s2c = 0;
    bulk_s2c(&mut p);
    assert!(
        p.largest_s2c <= 1232,
        "packets stay at the base size: {}",
        p.largest_s2c
    );
}

/// A black hole (RFC 8899 §4.3): after 1452 was validated the route starts dropping everything over
/// 1300 — no `EMSGSIZE`, no new address, so no `reset_mtu`. The transfer is nothing but full-size
/// packets: their PTO sends at the base size, which gets through, and its ACK declares the full-size
/// ones lost, so the connection falls back to the base size and the transfer completes. Without the
/// watch every full-size packet, retransmissions included, is lost for good and the stream never
/// finishes.
#[test]
fn a_validated_size_the_route_stops_carrying_falls_back() {
    let mut p = mtu_pair(1452, usize::MAX);
    assert!(p.server.probe_mtu(1452));
    p.drive(2_000_000, |p| p.server.mtu_state() != MtuState::Probing);
    assert_eq!(
        (p.server.mtu_state(), p.server.max_packet()),
        (MtuState::Validated, 1452)
    );
    p.path_mtu = 1300; // the route changes under the connection
    bulk_s2c(&mut p);
    assert_eq!(
        (p.server.mtu_state(), p.server.max_packet()),
        (MtuState::Base, 1232),
        "back to the base size"
    );
    assert_eq!(p.server.stats.mtu_black_holes, 1);
    // 30 s later it probes 1452 again; the route still drops it, so the size stays.
    p.drive(40_000_000, |p| p.server.mtu_state() == MtuState::Failed);
    assert_eq!((p.server.mtu_state(), p.server.max_packet()), (MtuState::Failed, 1232));
    p.largest_s2c = 0;
    bulk_s2c(&mut p);
    assert!(
        p.largest_s2c <= 1232,
        "packets stay at the base size: {}",
        p.largest_s2c
    );
}

/// An outage that drops everything for 400 ms on a validated path can look like a black hole once
/// it ends (full-size packets lost, the PTO's base-size one acknowledged). Either way the larger
/// size is back within the re-probe's 30 s, and the transfer completes.
#[test]
fn an_outage_that_drops_everything_keeps_or_regains_the_size() {
    let mut p = mtu_pair(1452, usize::MAX);
    assert!(p.server.probe_mtu(1452));
    p.drive(2_000_000, |p| p.server.mtu_state() != MtuState::Probing);
    assert_eq!(p.server.mtu_state(), MtuState::Validated);
    let s = p.server.open_stream(true, StreamPriority::Normal).unwrap();
    let mut received = 0usize;
    let mut writes = 0usize;
    let outage = (p.now + 500_000, p.now + 900_000);
    while p.now < outage.1 + 35_000_000 {
        p.loss_pct = if p.now >= outage.0 && p.now < outage.1 { 100 } else { 0 };
        session_step(&mut p, s, 10_000, &mut received);
        writes += 1;
    }
    p.loss_pct = 0;
    p.drive(10_000_000, |p| {
        let n = p.client.stream_readable(s).len();
        p.client.stream_consume(s, n);
        received += n;
        received == writes * 3000
    });
    assert_eq!(received, writes * 3000);
    assert!(p.server.stats.ptos > 0, "setup: the outage made PTOs");
    assert_eq!(
        (p.server.mtu_state(), p.server.max_packet()),
        (MtuState::Validated, 1452),
        "black holes {}",
        p.server.stats.mtu_black_holes
    );
}

/// A stall (everything held, nothing lost) on a validated path isn't a black hole: its PTOs send at
/// the base size meanwhile, but the full-size packets from before it are acknowledged once it ends,
/// so the size stays.
#[test]
fn a_stall_keeps_a_validated_size() {
    let mut p = mtu_pair(1452, usize::MAX);
    assert!(p.server.probe_mtu(1452));
    p.drive(2_000_000, |p| p.server.mtu_state() != MtuState::Probing);
    let payload: Vec<u8> = (0..64 * 1024u32).map(|i| i as u8).collect();
    let s = p.server.open_stream(true, StreamPriority::Normal).unwrap();
    p.server.stream_write(s, &payload);
    p.server.stream_finish(s);
    // Everything the server sends in the next 1.5 s arrives at its end, in order.
    let mut buf = [0u8; 2048];
    let stall_end = p.now + 1_500_000;
    let mut held: Vec<Vec<u8>> = Vec::new();
    while p.now < stall_end {
        while let Some(n) = p.server.poll_transmit(p.now, &mut buf) {
            held.push(buf[..n].to_vec());
        }
        p.now += 1_000;
        if p.server.timeout().is_some_and(|t| t <= p.now) {
            p.server.on_timeout(p.now);
        }
    }
    assert!(p.server.stats.ptos > 0, "setup: the stall made PTOs");
    assert!(
        held.iter().any(|pkt| pkt.len() <= 1232) && held.iter().any(|pkt| pkt.len() > 1232),
        "setup: full-size packets before the PTO, base-size ones after"
    );
    for pkt in held {
        p.enqueue(false, pkt);
    }
    let mut received = 0usize;
    p.drive(10_000_000, |p| {
        let n = p.client.stream_readable(s).len();
        p.client.stream_consume(s, n);
        received += n;
        p.client.stream_finished(s)
    });
    assert_eq!(received, payload.len());
    assert_eq!(
        (
            p.server.mtu_state(),
            p.server.max_packet(),
            p.server.stats.mtu_black_holes
        ),
        (MtuState::Validated, 1452, 0)
    );
    p.largest_s2c = 0;
    bulk_s2c(&mut p);
    assert!(p.largest_s2c > 1232, "full-size packets again: {}", p.largest_s2c);
}

/// Random loss on a path that carries 1452 is congestion, not a black hole: full-size packets keep
/// getting acknowledged between the losses, so the validated size stays. The traffic is a session's:
/// a 3 KB write every 10 ms (two full-size packets and a short one), not a saturating bulk transfer,
/// so base-size packets are acknowledged throughout, as the watch's evidence needs.
#[test]
fn random_loss_keeps_a_validated_size() {
    let mut p = mtu_pair(1452, usize::MAX);
    assert!(p.server.probe_mtu(1452));
    p.drive(2_000_000, |p| p.server.mtu_state() != MtuState::Probing);
    assert_eq!(p.server.mtu_state(), MtuState::Validated);
    p.loss_pct = 5;
    let s = p.server.open_stream(true, StreamPriority::Normal).unwrap();
    let mut received = 0usize;
    for _ in 0..600 {
        session_step(&mut p, s, 10_000, &mut received);
    }
    p.drive(10_000_000, |p| {
        let n = p.client.stream_readable(s).len();
        p.client.stream_consume(s, n);
        received += n;
        received == 600 * 3000
    });
    assert_eq!(received, 600 * 3000);
    assert!(
        p.server.rec.lost_packets > 40,
        "setup: losses ({})",
        p.server.rec.lost_packets
    );
    assert_eq!(
        (
            p.server.mtu_state(),
            p.server.max_packet(),
            p.server.stats.mtu_black_holes
        ),
        (MtuState::Validated, 1452, 0)
    );
}

#[test]
fn a_lost_probe_amid_traffic_is_found_lost_without_a_congestion_event() {
    let mut p = mtu_pair(1452, 1300);
    let lost = p.server.rec.lost_packets;
    assert!(p.server.probe_mtu(1452));
    bulk_s2c(&mut p); // later packets acknowledged: the probe is declared lost
    assert_eq!((p.server.mtu_state(), p.server.max_packet()), (MtuState::Failed, 1232));
    assert_eq!(p.server.rec.lost_packets, lost);
}

#[test]
fn the_peers_advertised_limit_caps_the_probe() {
    let mut p = mtu_pair(1232, usize::MAX); // an older Viewer: it accepts 1232
    assert!(!p.server.probe_mtu(1452), "the peer's max_udp_payload_size");
    assert_eq!((p.server.mtu_state(), p.server.max_packet()), (MtuState::Base, 1232));
}

#[test]
fn a_path_change_returns_to_the_base_size() {
    let mut p = mtu_pair(1452, usize::MAX);
    assert!(p.server.probe_mtu(1452));
    p.drive(2_000_000, |p| p.server.mtu_state() != MtuState::Probing);
    assert_eq!(p.server.max_packet(), 1452);
    p.server.reset_mtu();
    assert_eq!((p.server.mtu_state(), p.server.max_packet()), (MtuState::Base, 1232));
    p.largest_s2c = 0;
    bulk_s2c(&mut p);
    assert!(p.largest_s2c <= 1232);
    assert!(p.server.probe_mtu(1452), "the new path can be probed again");
}

/// The old path's probe, ACKed after a `reset_mtu` and a new probe: it proves nothing about the new
/// path, so the new probe stays under way and the size at the base until the new probe itself resolves
/// (here, dropped by the new path: `Failed`). Matched on the ACK's packet number alone, the old probe's
/// ACK would validate 1452 on a path that drops it.
#[test]
fn an_old_paths_probe_acked_late_decides_nothing_on_the_new_path() {
    let mut p = mtu_pair(1452, usize::MAX);
    let mut buf = [0u8; 2048];
    assert!(p.server.probe_mtu(1452));
    let probe1_pn = p.server.rec.next_pn(Space::App);
    let n = p.server.poll_transmit(p.now, &mut buf).expect("probe 1");
    assert_eq!(n, 1452);
    let mut old_probe = buf[..n].to_vec(); // held: it reaches the client late
    p.server.reset_mtu(); // a NAT rebinding onto a path that drops 1452-byte packets
    p.path_mtu = 1300;
    assert!(p.server.probe_mtu(1452));
    let n = p.server.poll_transmit(p.now, &mut buf).expect("probe 2");
    assert_eq!(n, 1452, "probe 2 goes out (and the new path drops it: never enqueued)");
    p.client.recv(p.now, &mut old_probe); // the client ACKs the old probe
    p.drive(100_000, |p| {
        p.server.rec.largest_acked(Space::App).is_some_and(|l| l >= probe1_pn)
    });
    assert!(
        p.server.rec.largest_acked(Space::App) >= Some(probe1_pn),
        "the old probe's ACK arrived"
    );
    assert_eq!(
        (p.server.mtu_state(), p.server.max_packet()),
        (MtuState::Probing, 1232),
        "the old probe's ACK leaves the new one under way"
    );
    p.drive(3_000_000, |p| p.server.mtu_state() != MtuState::Probing);
    assert_eq!((p.server.mtu_state(), p.server.max_packet()), (MtuState::Failed, 1232));
}

/// The old path's probe, declared lost after a `reset_mtu` (by the ACK that acknowledges the new
/// probe): the loss is the old path's, so the new probe's ACK still validates the new path.
#[test]
fn an_old_paths_probe_lost_late_doesnt_fail_the_new_one() {
    let mut p = mtu_pair(1452, usize::MAX);
    let mut buf = [0u8; 2048];
    assert!(p.server.probe_mtu(1452));
    let n = p.server.poll_transmit(p.now, &mut buf).expect("probe 1");
    assert_eq!(n, 1452); // never delivered: the old path lost it
    // Three packets after it, so the ACK that covers them declares it lost (the packet threshold).
    let s = p.server.open_stream(true, StreamPriority::Normal).unwrap();
    for _ in 0..3 {
        p.server.stream_write(s, &[7u8; 900]);
        let n = p.server.poll_transmit(p.now, &mut buf).expect("data");
        let pkt = buf[..n].to_vec();
        p.enqueue(false, pkt);
    }
    p.server.reset_mtu(); // a new path; it carries 1452
    assert!(p.server.probe_mtu(1452));
    p.drive(2_000_000, |p| p.server.mtu_state() != MtuState::Probing);
    assert_eq!(
        (p.server.mtu_state(), p.server.max_packet()),
        (MtuState::Validated, 1452),
        "the new probe's own ACK decides it"
    );
}

/// A PTO triggered by a lost small packet on an idle validated connection must not wedge future
/// bulk traffic at the 1232-byte base size: once the PTO probes finish and no pre-PTO larger
/// packets remain in flight, normal sends resume 1452-byte packets.
#[test]
fn an_idle_small_packet_pto_keeps_1452() {
    let mut p = mtu_pair(1452, usize::MAX);
    assert!(p.server.probe_mtu(1452));
    p.drive(2_000_000, |p| p.server.mtu_state() != MtuState::Probing);
    assert_eq!((p.server.mtu_state(), p.server.max_packet()), (MtuState::Validated, 1452));

    // Send one small control message and drop it without delivering so a PTO fires with zero
    // >1232-byte packets in flight.
    let ctrl = p.server.open_stream(true, StreamPriority::Control).unwrap();
    p.server.stream_write(ctrl, b"ping");
    let mut buf = [0u8; 2048];
    let n = p.server.poll_transmit(p.now, &mut buf).expect("small packet");
    assert!(n <= 1232, "setup: small control packet ({n})");
    // Advance until PTO fires and delivers the retransmit + ACK.
    p.drive(5_000_000, |p| {
        p.server.stats.ptos > 0 && p.client.stream_readable(ctrl) == b"ping"
    });
    assert!(p.server.stats.ptos > 0, "setup: PTO fired on lost small packet");
    assert_eq!(p.client.stream_readable(ctrl), b"ping");
    p.client.stream_consume(ctrl, 4);
    // Let the probe ACK reach the server.
    p.drive(1_000_000, |p| p.server.rec.bytes_in_flight == 0);

    p.largest_s2c = 0;
    bulk_s2c(&mut p);
    assert_eq!(
        (
            p.server.mtu_state(),
            p.server.max_packet(),
            p.server.stats.mtu_black_holes
        ),
        (MtuState::Validated, 1452, 0)
    );
    assert!(
        p.largest_s2c > 1232,
        "bulk traffic after idle PTO must use 1452-byte packets, got {}",
        p.largest_s2c
    );
}

/// On a path that shrinks to 1350 bytes after 1452 is validated, interleaved ~1300-byte packets
/// that succeed must not clear the loss evidence for dropped 1452-byte packets.
#[test]
fn intermediate_acks_dont_clear_full_size_black_hole() {
    let mut p = mtu_pair(1452, usize::MAX);
    assert!(p.server.probe_mtu(1452));
    p.drive(2_000_000, |p| p.server.mtu_state() != MtuState::Probing);
    assert_eq!((p.server.mtu_state(), p.server.max_packet()), (MtuState::Validated, 1452));

    // Path now drops > 1350 bytes, but 1300-byte packets get through.
    p.path_mtu = 1350;
    let bulk = p.server.open_stream(true, StreamPriority::Normal).unwrap();
    let mid = p.server.open_stream(true, StreamPriority::Control).unwrap();
    let mut sent_bulk = 0usize;
    let mut sent_mid = 0usize;
    let mut recv_bulk = 0usize;
    let mut recv_mid = 0usize;
    let mut buf = [0u8; 2048];
    let mut saw_mid_acked_packet = false;
    for _ in 0..8 {
        // Queue a 1452-byte bulk chunk (dropped by path_mtu=1350), then a ~1300-byte control
        // chunk (delivered & ACKed by client, > 1232 and <= 1350).
        p.server.stream_write(bulk, &[0xAAu8; 1430]);
        sent_bulk += 1430;
        while let Some(n) = p.server.poll_transmit(p.now, &mut buf) {
            p.enqueue(false, buf[..n].to_vec());
        }
        p.server.stream_write(mid, &[0x55u8; 1260]);
        sent_mid += 1260;
        while let Some(n) = p.server.poll_transmit(p.now, &mut buf) {
            if n > 1232 && n <= 1350 {
                saw_mid_acked_packet = true;
            }
            p.enqueue(false, buf[..n].to_vec());
        }
        p.drive(60_000, |p| {
            let nb = p.client.stream_readable(bulk).len();
            p.client.stream_consume(bulk, nb);
            recv_bulk += nb;
            let nm = p.client.stream_readable(mid).len();
            p.client.stream_consume(mid, nm);
            recv_mid += nm;
            false
        });
    }
    p.drive(10_000_000, |p| {
        let nb = p.client.stream_readable(bulk).len();
        p.client.stream_consume(bulk, nb);
        recv_bulk += nb;
        let nm = p.client.stream_readable(mid).len();
        p.client.stream_consume(mid, nm);
        recv_mid += nm;
        recv_bulk == sent_bulk && recv_mid == sent_mid
    });
    assert!(saw_mid_acked_packet, "setup: sent 1233..=1350-byte packets that got through");
    assert_eq!((recv_bulk, recv_mid), (sent_bulk, sent_mid));
    assert_eq!(p.server.max_packet(), 1232);
    assert!(
        p.server.stats.mtu_black_holes >= 1,
        "interleaved 1300 B ACKs must not prevent 1452 B black-hole fallback"
    );
}

/// If the MTU shrinks after an oversized datagram was queued, `pack_datagram` drops the
/// unsendable datagram on an empty packet rather than wedging subsequent datagrams behind it.
#[test]
fn oversized_datagram_is_dropped_after_mtu_shrink() {
    let mut p = mtu_pair(1452, usize::MAX);
    assert!(p.server.probe_mtu(1452));
    p.drive(2_000_000, |p| p.server.mtu_state() != MtuState::Probing);
    assert!(p.server.max_datagram_payload() >= 1350);

    assert!(p.server.send_datagram(p.now, &[0x11u8; 1350]));
    assert!(p.server.send_datagram(p.now, &[0x22u8; 200]));
    p.server.reset_mtu(); // max_packet drops to 1232
    assert_eq!(p.server.max_packet(), 1232);

    let mut got: Vec<Vec<u8>> = Vec::new();
    let mut dg_buf = [0u8; 2048];
    p.drive(2_000_000, |p| {
        while let Some(n) = p.client.recv_datagram(&mut dg_buf) {
            got.push(dg_buf[..n].to_vec());
        }
        !got.is_empty()
    });
    assert_eq!(p.server.stats.datagrams_dropped_send, 1);
    assert_eq!(got, vec![vec![0x22u8; 200]]);
}

/// Within a single ACK batch, an acknowledged 1300-byte packet proves sizes up to 1300 still get
/// through, so four ~1280-byte losses plus one 1452-byte loss declared in that same ACK must count
/// only the 1452-byte loss (not trigger a spurious black-hole drop to 1232). Conversely, if five
/// 1452-byte packets are lost in the same batch alongside a 1300-byte ACK, fallback still fires.
#[test]
fn same_ack_batch_ignores_losses_at_or_below_acked_size() {
    fn emit_one(p: &mut Pair, stream: u64, payload_len: usize) -> Vec<u8> {
        let mut buf = [0u8; 2048];
        p.server.stream_write(stream, &vec![0x5Au8; payload_len]);
        let n = p.server.poll_transmit(p.now, &mut buf).expect("packet");
        let mut extra = [0u8; 2048];
        assert!(
            p.server.poll_transmit(p.now, &mut extra).is_none(),
            "payload {payload_len} split across multiple packets"
        );
        p.now += 1_000;
        buf[..n].to_vec()
    }

    fn deliver_and_ack(p: &mut Pair, mut pkt: Vec<u8>) {
        p.client.recv(p.now, &mut pkt);
        let mut ack_buf = [0u8; 2048];
        let ack_len = p.client.poll_transmit(p.now, &mut ack_buf).unwrap_or_else(|| {
            p.now += 10_000;
            p.client.on_timeout(p.now);
            p.client.poll_transmit(p.now, &mut ack_buf).expect("ACK after ack_delay")
        });
        p.server.recv(p.now, &mut ack_buf[..ack_len]);
    }

    // 1. Single ACK confirms ~1300 B and declares 4 x ~1280 B + 1 x 1452 B lost -> stays 1452.
    let mut p = mtu_pair(1452, usize::MAX);
    assert!(p.server.probe_mtu(1452));
    p.drive(2_000_000, |p| p.server.mtu_state() != MtuState::Probing);
    assert_eq!((p.server.mtu_state(), p.server.max_packet()), (MtuState::Validated, 1452));

    let s = p.server.open_stream(true, StreamPriority::Control).unwrap();
    let mut dropped_1280 = 0usize;
    for _ in 0..4 {
        let pkt = emit_one(&mut p, s, 1245);
        assert!(
            pkt.len() > 1232 && pkt.len() < 1300,
            "setup: expected ~1280 B packet, got {}",
            pkt.len()
        );
        dropped_1280 = dropped_1280.max(pkt.len());
    }
    let big = emit_one(&mut p, s, 1400);
    assert!(big.len() > 1400 && big.len() <= 1452, "setup: big packet {}", big.len());
    // Two tiny dropped spacers so the delivered ~1300 B packet is >= 3 PNs past `big`, causing
    // RFC 9002 packet-threshold loss detection to declare all five larger packets lost in one ACK.
    for _ in 0..2 {
        let tiny = emit_one(&mut p, s, 16);
        assert!(tiny.len() <= 1232);
    }
    let acked_mid = emit_one(&mut p, s, 1270);
    assert!(
        acked_mid.len() > dropped_1280 && acked_mid.len() < big.len(),
        "setup: expected acked {} > dropped_1280 {} and < big {}",
        acked_mid.len(),
        dropped_1280,
        big.len()
    );

    let lost_before = p.server.rec.lost_packets;
    deliver_and_ack(&mut p, acked_mid);
    assert!(
        p.server.rec.lost_packets >= lost_before + 5,
        "setup: expected >= 5 losses in the single ACK batch, got {}",
        p.server.rec.lost_packets - lost_before
    );
    assert_eq!(
        (
            p.server.mtu_state(),
            p.server.max_packet(),
            p.server.stats.mtu_black_holes
        ),
        (MtuState::Validated, 1452, 0),
        "losses <= batch max_acked must not trigger a black-hole drop"
    );

    // 2. Control: a single ACK confirming ~1300 B while 5 x >1400 B packets are lost still falls back.
    let mut p2 = mtu_pair(1452, usize::MAX);
    assert!(p2.server.probe_mtu(1452));
    p2.drive(2_000_000, |p| p.server.mtu_state() != MtuState::Probing);
    let s2 = p2.server.open_stream(true, StreamPriority::Control).unwrap();
    for _ in 0..5 {
        let pkt = emit_one(&mut p2, s2, 1400);
        assert!(pkt.len() > 1400 && pkt.len() <= 1452);
    }
    for _ in 0..2 {
        let tiny = emit_one(&mut p2, s2, 16);
        assert!(tiny.len() <= 1232);
    }
    let acked_mid2 = emit_one(&mut p2, s2, 1270);
    assert!(acked_mid2.len() > 1232 && acked_mid2.len() < 1400);
    deliver_and_ack(&mut p2, acked_mid2);
    assert_eq!(
        (
            p2.server.mtu_state(),
            p2.server.max_packet(),
            p2.server.stats.mtu_black_holes
        ),
        (MtuState::Base, 1232, 1),
        "five losses strictly above batch max_acked must still trigger fallback"
    );

    // 3. Cross-batch: prior 4 x ~1280 B losses are cleared when a later ACK confirms ~1300 B and
    // declares one >1400 B packet lost in the same batch (so only that 1 big loss remains).
    // Datagrams aren't retransmitted, so flight 2 sends exact packet sizes without flight-1 retx.
    fn emit_dgram(p: &mut Pair, payload_len: usize) -> Vec<u8> {
        let mut buf = [0u8; 2048];
        assert!(p.server.send_datagram(p.now, &vec![0x5Au8; payload_len]));
        let n = loop {
            if let Some(n) = p.server.poll_transmit(p.now, &mut buf) {
                break n;
            }
            p.now += 2_000;
        };
        let mut extra = [0u8; 2048];
        assert!(p.server.poll_transmit(p.now, &mut extra).is_none());
        p.now += 1_000;
        buf[..n].to_vec()
    }
    let mut p3 = mtu_pair(1452, usize::MAX);
    assert!(p3.server.probe_mtu(1452));
    p3.drive(2_000_000, |p| p.server.mtu_state() != MtuState::Probing);
    for _ in 0..4 {
        let pkt = emit_dgram(&mut p3, 1245);
        assert!(pkt.len() > 1232 && pkt.len() < 1300, "got {}", pkt.len());
    }
    for _ in 0..2 {
        let tiny = emit_dgram(&mut p3, 16);
        assert!(tiny.len() <= 1232);
    }
    let small_ok = emit_dgram(&mut p3, 16);
    assert!(small_ok.len() <= 1232);
    deliver_and_ack(&mut p3, small_ok);
    assert_eq!(p3.server.stats.mtu_black_holes, 0);

    // Second flight: one >1400 B lost + one ~1300 B delivered -> prior 1280 B watch clears.
    let big3 = emit_dgram(&mut p3, 1390);
    assert!(big3.len() > 1400 && big3.len() <= 1452, "got {}", big3.len());
    for _ in 0..2 {
        let tiny = emit_dgram(&mut p3, 16);
        assert!(tiny.len() <= 1232);
    }
    let acked_mid3 = emit_dgram(&mut p3, 1275);
    assert!(acked_mid3.len() >= 1300 && acked_mid3.len() < big3.len(), "got {}", acked_mid3.len());
    deliver_and_ack(&mut p3, acked_mid3);
    assert_eq!(
        (
            p3.server.mtu_state(),
            p3.server.max_packet(),
            p3.server.stats.mtu_black_holes
        ),
        (MtuState::Validated, 1452, 0),
        "ACK >= prior suspect_size must clear earlier smaller losses before counting the new big loss"
    );

    // Third flight: four more >1400 B losses (not five) plus a ~1300 B ACK must trip fallback,
    // proving the single >1400 B loss from the clearing batch above was counted rather than dropped.
    for _ in 0..4 {
        let pkt = emit_dgram(&mut p3, 1390);
        assert!(pkt.len() > 1400 && pkt.len() <= 1452);
    }
    for _ in 0..2 {
        let tiny = emit_dgram(&mut p3, 16);
        assert!(tiny.len() <= 1232);
    }
    let acked_mid3c = emit_dgram(&mut p3, 1275);
    assert!(acked_mid3c.len() >= 1300 && acked_mid3c.len() < big3.len());
    deliver_and_ack(&mut p3, acked_mid3c);
    assert_eq!(
        (
            p3.server.mtu_state(),
            p3.server.max_packet(),
            p3.server.stats.mtu_black_holes
        ),
        (MtuState::Base, 1232, 1),
        "the big loss from the clearing batch must count toward the 5-loss fallback threshold"
    );
}
