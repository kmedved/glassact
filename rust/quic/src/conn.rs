//! A QUIC v1 connection (RFC 9000/9001/9002/9221), sans-IO with an injected microsecond clock:
//! packets in through `recv`, packets out through `poll_transmit`, timers through `timeout` /
//! `on_timeout`.
//!
//! Supports full TLS 1.3 mutual-auth handshakes over Initial / Handshake / 1-RTT spaces (Gate 4),
//! RFC 9001 §6 key updates, flow control and multi-stream multiplexing, as well as a pre-keyed
//! 1-RTT mode (`with_controller`, feature `sim`) for the Gate 2/3 simulator and relay benchmarks.
//!
//! Sending order on 1-RTT is control streams, then real-time streams, then normal/video streams and
//! datagrams:
//! - Datagrams and normal streams fill the congestion window up to `reserve` short of it; control
//!   streams may use all of it, so a full window of pixels never queues control behind it.
//! - A datagram that doesn't fit the window within `dg_max_wait_us` is dropped, not queued.
//! - Datagrams aren't retransmitted (RFC 9221 §5.2).
//! - 1-RTT ack-eliciting packets are paced (`recovery::Pacer`): datagrams and normal streams wait
//!   for its tokens (a datagram it holds is never dropped for it, and `datagram_room` keeps the
//!   application holding the rest); control streams and QUIC's own frames borrow up to a burst
//!   ahead; ACK-only packets, CONNECTION_CLOSE, probes and Initial/Handshake packets are exempt.
//!   `timeout` includes the pacer's next release.
//! - After control come real-time streams (audio: one packet of pacer borrow, half of control's
//!   reserve), then normal streams and datagrams taking turns, a packet each, while both have data.

use crate::crypto::aes::NoHardware;
use crate::frame::{self, Frame, Malformed, Reader, Writer};
use crate::protect::{self, AppKeys, PacketKey, Unprotect};
use crate::ranges::RangeSet;
use crate::recovery::{
    Chunk, Controller, Events, GRANULARITY_US, MAX_CHUNKS, NewReno, Pacer, Recovery, STREAM_CRYPTO, SentPacket, Space,
};
use crate::stream::{RecvStream, SendStream, StreamError};
use crate::tls::{Crypto, Level, Role, TlsConfig, TlsEngine, TlsError};
use crate::transport_params::{Cid, TransportParams};
use crate::x509::PeerCert;

pub const CID_LEN: usize = 8;
pub const PN_LEN: usize = 4;
pub const HEADER_LEN: usize = 1 + CID_LEN + PN_LEN;
pub const TAG_LEN: usize = 16;
pub const MAX_DATAGRAM: usize = 1400;
/// The largest path MTU probe (`Connection::probe_mtu`): a 1500-byte IPv4 link's UDP payload.
pub const MAX_MTU_PROBE: usize = 1472;
/// A probe neither acknowledged nor declared lost this long (or three PTOs, if longer) failed.
const MTU_PROBE_TIMEOUT_US: u64 = 1_000_000;
/// Black-hole detection (RFC 8899 §4.3, RFC 9000 §14.4) once a larger size is validated: this many
/// packets above the base size declared lost, with none above it acknowledged meanwhile, while the
/// path still carries base-size ones (one acknowledged): the route may have stopped carrying the
/// larger size, so back to the base size, and the larger size probed again `MTU_REPROBE_US` later
/// (an outage that dropped everything can look the same; the re-probe puts it back). A PTO
/// meanwhile sends at the base size until a larger packet is acknowledged again, so a transfer of
/// nothing but full-size packets still finds out. After `MTU_MAX_BLACK_HOLES` the base size stays.
const MTU_BLACK_HOLE_LOSSES: u32 = 5;
const MTU_REPROBE_US: u64 = 30_000_000;
const MTU_MAX_BLACK_HOLES: u64 = 3;

/// Path MTU probing (RFC 9000 §14.3, a one-step DPLPMTUD): where the connection's packet size stands.
#[derive(Clone, Copy, Debug, Default, PartialEq, Eq)]
pub enum MtuState {
    /// The size it was made with (`max_packet`), not probed.
    #[default]
    Base,
    /// A probe is due or in flight.
    Probing,
    /// A probe of the larger size was acknowledged: packets go out at that size.
    Validated,
    /// The probe was lost or timed out, or the validated size stopped getting through (a black
    /// hole): the size is the base one.
    Failed,
}

#[derive(Clone, Copy, Debug, Default)]
struct MtuProbe {
    state: MtuState,
    size: usize,
    pn: Option<u64>,
    sent_at: u64,
    /// Set by the ACK and loss events (`Ev`): acknowledged (true) or lost (false).
    outcome: Option<bool>,
    /// Black-hole watch while `Validated` (`MTU_BLACK_HOLE_LOSSES`): packets above the confirmed
    /// working size declared lost, smaller packets acknowledged, and PTOs, since a packet at least
    /// as large as `suspect_size` was last acknowledged. `confirmed_ok` tracks the largest packet
    /// acknowledged while losses are pending (at least `base_max_packet`), so random losses of
    /// smaller packets that are getting through never accumulate against larger ones; only an ACK
    /// at least as large as `suspect_size` clears the watch.
    big_lost: u32,
    small_acked: u32,
    ptos: u32,
    suspect_size: usize,
    confirmed_ok: usize,
}

/// Per-ACK/timeout black-hole watch inputs collected by `Ev` and merged by `watch_mtu_black_hole`.
#[derive(Clone, Copy, Debug, Default)]
struct MtuWatchBatch {
    big_lost: u32,
    suspect_size: usize,
    max_acked: usize,
    min_acked: usize,
}
const MIN_INITIAL_UDP: usize = 1200;

/// Legacy Gate 2/3 fixed stream IDs (Host-initiated bidirectional control, Host-initiated uni video).
pub const CONTROL: u64 = 1;
pub const VIDEO: u64 = 3;

/// QUIC v1 transport error codes (RFC 9000 §20.1).
pub const ERR_NO_ERROR: u64 = 0x00;
pub const ERR_INTERNAL: u64 = 0x01;
pub const ERR_FLOW_CONTROL: u64 = 0x03;
pub const ERR_STREAM_LIMIT: u64 = 0x04;
pub const ERR_STREAM_STATE: u64 = 0x05;
pub const ERR_FINAL_SIZE: u64 = 0x06;
pub const ERR_FRAME_ENCODING: u64 = 0x07;
pub const ERR_TRANSPORT_PARAM: u64 = 0x08;
pub const ERR_CONNECTION_ID_LIMIT: u64 = 0x09;
pub const ERR_PROTOCOL_VIOLATION: u64 = 0x0a;
pub const ERR_AEAD_LIMIT_REACHED: u64 = 0x0f;

/// ACK every this many ack-eliciting 1-RTT packets (RFC 9000 §13.2.2), or after `ACK_DELAY_US`;
/// control-stream data and gaps (and all Initial/Handshake packets) are acknowledged at once.
pub const ACK_EVERY: u32 = 2;
pub const ACK_DELAY_US: u64 = 5_000;
/// Advertised max_ack_delay: what a peer adds to its PTO for our delayed ACKs.
pub const MAX_ACK_DELAY_US: u64 = 25_000;
const LOCAL_ACK_DELAY_EXPONENT: u32 = 3;
/// The ACK frame carries at most this many ranges; older ones are forgotten.
const ACK_RANGES: usize = 32;
const DGRAM_QUEUE: usize = 512;
/// While normal streams and datagrams both have data, one packet in this many leads with a
/// datagram (`Connection::datagram_turn`).
pub const DATAGRAM_TURN: u8 = 2;

/// Fixed 1-RTT keys for Gate 2/3 pre-keyed tests (`feature = "sim"`).
pub struct Keys {
    pub tx: PacketKey,
    pub rx: PacketKey,
    pub tx_cid: [u8; CID_LEN],
    pub rx_cid: [u8; CID_LEN],
}

pub type PeerVerifyFn = Box<dyn FnMut(&PeerCert, &[u8]) -> bool + Send>;

pub struct ClientConfig {
    pub alpns: Vec<Vec<u8>>,
    pub cert_der: Vec<u8>,
    pub server_name: Option<String>,
    pub max_packet: usize,
    pub transport_params: TransportParams,
}

pub struct ServerConfig {
    pub alpns: Vec<Vec<u8>>,
    pub cert_der: Vec<u8>,
    pub require_client_auth: bool,
    pub max_packet: usize,
    pub transport_params: TransportParams,
}

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum StreamPriority {
    /// Control stream: bypasses congestion-window reserve and is ACKed immediately.
    Control,
    /// Real-time stream (audio): after control, ahead of normal streams and datagrams. Keeps half
    /// of control's window reserve and the datagrams' window room free, borrows at most one packet
    /// from the pacer (control may borrow a burst), is ACKed as a normal stream, and isn't
    /// repaired first on a probe (stale audio isn't worth it).
    RealTime,
    /// Video / bulk stream: respects the reserve kept free for control. Takes turns with datagrams
    /// (`datagram_turn`); with other normal streams in the order they were opened, or a packet each
    /// (`Connection::round_robin`).
    Normal,
}

#[derive(Clone, Debug, PartialEq, Eq)]
pub enum CloseReason {
    Local { app: bool, error: u64 },
    Peer { app: bool, error: u64, reason: String },
    IdleTimeout,
}

#[derive(Default, Debug, Clone, Copy)]
pub struct Stats {
    pub packets_sent: u64,
    pub packets_received: u64,
    pub packets_dropped: u64,
    pub datagrams_sent: u64,
    pub datagrams_dropped_send: u64,
    pub datagrams_lost: u64,
    pub datagrams_received: u64,
    pub ptos: u64,
    /// `poll_transmit` calls where the pacer held 1-RTT data back.
    pub paced: u64,
    /// Validated path MTUs given up for the base size (`Connection::watch_mtu_black_hole`).
    pub mtu_black_holes: u64,
}

/// What a queued datagram costs the window beyond its payload, in its own packet: the short
/// header, packet number and tag with an 8-byte CID, its frame header, and an ACK frame riding
/// along. Without the ACK, `datagram_room` could read a few bytes left after one datagram, the
/// application's pump (which feeds while it's above 0) added a second, and the first one's packet,
/// an ACK frame in it, left the second under the reserve, where the window rule drops it (Wave 2c).
const DGRAM_OVERHEAD: usize = 32 + 16;

/// A ring of fixed-size datagram buffers.
struct DgRing {
    bufs: Box<[[u8; MAX_DATAGRAM]]>,
    lens: Box<[u16]>,
    times: Box<[u64]>,
    head: usize,
    len: usize,
    queued_bytes: usize,
}

impl DgRing {
    fn new(n: usize) -> Self {
        DgRing {
            bufs: vec![[0; MAX_DATAGRAM]; n].into_boxed_slice(),
            lens: vec![0; n].into_boxed_slice(),
            times: vec![0; n].into_boxed_slice(),
            head: 0,
            len: 0,
            queued_bytes: 0,
        }
    }

    fn push(&mut self, now: u64, d: &[u8]) -> bool {
        if self.len == self.bufs.len() || d.len() > MAX_DATAGRAM {
            return false;
        }
        let i = (self.head + self.len) % self.bufs.len();
        self.bufs[i][..d.len()].copy_from_slice(d);
        self.lens[i] = d.len() as u16;
        self.times[i] = now;
        self.len += 1;
        self.queued_bytes += d.len() + DGRAM_OVERHEAD;
        true
    }

    fn front(&self) -> Option<(&[u8], u64)> {
        (self.len > 0).then(|| {
            (
                &self.bufs[self.head][..self.lens[self.head] as usize],
                self.times[self.head],
            )
        })
    }

    fn pop(&mut self) {
        let sz = self.lens[self.head] as usize + DGRAM_OVERHEAD;
        self.queued_bytes = self.queued_bytes.saturating_sub(sz);
        self.head = (self.head + 1) % self.bufs.len();
        self.len -= 1;
    }
}

struct SpaceState {
    rx_pns: RangeSet,
    /// Packet numbers below this count as received: `rx_pns` keeps only the highest `ACK_RANGES`
    /// ranges, and a number it forgot must not read as new again (a replayed old packet would be
    /// processed twice and could move the peer's address, DESIGN §13).
    rx_floor: u64,
    largest_rx: Option<u64>,
    largest_rx_time: u64,
    ack_pending: u32,
    ack_now: bool,
    ack_deadline: Option<u64>,
    crypto_send: SendStream,
    crypto_recv: RecvStream,
    probes: u8,
}

impl SpaceState {
    fn new(ack_cap: usize) -> Self {
        SpaceState {
            rx_pns: RangeSet::with_capacity(ack_cap),
            rx_floor: 0,
            largest_rx: None,
            largest_rx_time: 0,
            ack_pending: 0,
            ack_now: false,
            ack_deadline: None,
            crypto_send: SendStream::default(),
            crypto_recv: RecvStream::default(),
            probes: 0,
        }
    }

    fn clear_handshake(&mut self) {
        self.rx_pns.clear();
        self.ack_pending = 0;
        self.ack_now = false;
        self.ack_deadline = None;
        self.crypto_send = SendStream::default();
        self.crypto_recv = RecvStream::default();
        self.probes = 0;
    }
}

struct StreamEntry {
    id: u64,
    priority: StreamPriority,
    send: SendStream,
    recv: RecvStream,
    send_max: u64,
    recv_max: u64,
    acked_recv_max: u64,
    recv_window: u64,
    send_max_stream_data: bool,
    reset_params: Option<(u64, u64)>,
    send_reset: bool,
    reset_acked: bool,
}

struct HandshakeCtx {
    tls: TlsEngine,
    /// Released once the handshake completes so ephemeral ECDH keys don't linger.
    crypto: Option<Box<dyn Crypto + Send>>,
    verify_peer: Option<PeerVerifyFn>,
}

struct CloseFrame {
    app: bool,
    error: u64,
    frame_type: u64,
    reason: Vec<u8>,
    space: Space,
    sent: bool,
}

pub struct Connection<C = NewReno> {
    role: Role,
    local_cid: Cid,
    tx_cid: Cid,
    client_initial_dcid: Cid,
    peer_initial_scid: Option<Cid>,
    peer_cids: Vec<(u64, Cid)>,
    active_peer_cid_seq: u64,
    retire_cids: Vec<u64>,

    // Packet protection keys per space.
    initial_tx: Option<PacketKey>,
    initial_rx: Option<PacketKey>,
    hs_tx: Option<PacketKey>,
    hs_rx: Option<PacketKey>,
    app_keys: Option<AppKeys>,

    handshake: Option<HandshakeCtx>,
    local_tp: TransportParams,
    peer_tp: Option<TransportParams>,
    peer_tp_applied: bool,
    max_packet: usize,
    /// The packet size the connection was made with: a path change returns to it (`reset_mtu`).
    base_max_packet: usize,
    mtu: MtuProbe,
    /// After a black hole (`watch_mtu_black_hole`): when to probe the size it gave up again, and that size.
    mtu_reprobe: Option<(u64, usize)>,
    peer_max_udp: usize,
    peer_max_datagram_frame: usize,
    peer_ack_delay_exponent: u32,

    // Server anti-amplification (RFC 9000 §8.1).
    addr_validated: bool,
    bytes_rx_unvalidated: u64,
    bytes_tx_unvalidated: u64,

    pub rec: Recovery<C>,
    spaces: [SpaceState; 3],

    // 1-RTT streams & flow control.
    streams: Vec<StreamEntry>,
    next_local_bidi: u64,
    next_local_uni: u64,
    data_sent: u64,
    peer_max_data: u64,
    data_recvd: u64,
    data_consumed: u64,
    local_max_data: u64,
    acked_max_data: u64,
    local_data_window: u64,
    send_max_data: bool,
    peer_max_streams_bidi: u64,
    peer_max_streams_uni: u64,
    local_max_streams_bidi: u64,
    local_max_streams_uni: u64,

    dg_out: DgRing,
    dg_in: DgRing,
    path_response: Option<[u8; 8]>,
    send_handshake_done: bool,
    handshake_done_acked: bool,
    ping_pending: bool,

    // Lifecycle & idle timeout.
    established: bool,
    closing: Option<CloseFrame>,
    closed: bool,
    close_reason: Option<CloseReason>,
    last_activity: Option<u64>,

    /// When the window last held back stream data or a datagram.
    blocked_at: Option<u64>,
    /// When the pacer began continuously holding back data without the send queues emptying.
    pace_blocked_since: Option<u64>,
    /// When the bulk send queues (datagrams and non-control streams) last drained empty while
    /// neither window- nor pacer-blocked; an idle gap of at least `PACE_BURST_US` marks the next
    /// burst application-limited so its delivery-rate samples don't average over the silence.
    app_idle_since: Option<u64>,
    /// How long a queued datagram may wait for the window before it's dropped; 0 drops at once.
    /// A datagram the pacer holds isn't dropped: `datagram_room` keeps the application holding
    /// the rest.
    pub dg_max_wait_us: u64,
    /// Paces 1-RTT ack-eliciting packets (`Pacer`); `pacer.enabled = false` sends as the window
    /// allows, as before it.
    pub pacer: Pacer,
    /// While normal streams and datagrams both have data, one packet in `datagram_turn` leads with
    /// a datagram (`DATAGRAM_TURN`); 0 sends normal streams first, as before Wave 1b.
    pub datagram_turn: u8,
    /// Normal-stream packets since the last datagram packet.
    normal_run: u8,
    /// Normal streams take turns, a packet each, starting after the one that sent last; false (the
    /// default) packs them in the order they were opened. Measured (BENCHMARKS, Wave 2): turns make
    /// a bulk transfer independent of open order but cost video frames a third more delay while
    /// it runs, so they're off until bulk has a priority of its own below video.
    pub round_robin: bool,
    /// Where the next normal packet starts looking (an index into `streams`).
    normal_cursor: usize,
    /// Whether the last `recv` carried the highest-numbered non-probing 1-RTT packet so far.
    recv_may_migrate: bool,
    /// When the last peer-liveness recovery probe was armed (rate-limited to one per PTO period).
    last_liveness_probe_us: Option<u64>,
    pub stats: Stats,
}

/// Room kept free of datagrams and normal streams for control: two packets, or a quarter of a small window.
fn reserve(max_packet: usize, cwnd: u64) -> u64 {
    (2 * max_packet as u64).min(cwnd / 4)
}

fn is_client_initiated(id: u64) -> bool {
    id & 1 == 0
}

fn is_bidi(id: u64) -> bool {
    id & 2 == 0
}

fn is_locally_initiated(role: Role, id: u64) -> bool {
    match role {
        Role::Client => is_client_initiated(id),
        Role::Server => !is_client_initiated(id),
    }
}

struct Ev<'a> {
    spaces: &'a mut [SpaceState; 3],
    streams: &'a mut [StreamEntry],
    stats: &'a mut Stats,
    send_handshake_done: &'a mut bool,
    handshake_done_acked: &'a mut bool,
    local_max_data: u64,
    acked_max_data: &'a mut u64,
    send_max_data: &'a mut bool,
    /// A path MTU probe's fate (`MtuProbe::outcome`).
    mtu_outcome: &'a mut Option<bool>,
    /// The probe under way (`MtuProbe::pn`): only its own ACK or loss decides it. One sent before a
    /// `reset_mtu` (the old path's) resolves nothing on the new path.
    mtu_pn: Option<u64>,
    /// The base size while a larger one is validated (the black-hole watch), else None.
    mtu_watch: Option<usize>,
    /// Prior largest confirmed working size (`MtuProbe::confirmed_ok`) and this batch's observations.
    mtu_confirmed_ok: usize,
    mtu_batch: MtuWatchBatch,
}

impl Events for Ev<'_> {
    fn acked(&mut self, space: Space, p: &SentPacket) {
        if p.mtu_probe && self.mtu_pn == Some(p.pn) {
            *self.mtu_outcome = Some(true);
        }
        if space == Space::App && self.mtu_watch.is_some() && p.size > 0 {
            let sz = p.size as usize;
            self.mtu_batch.max_acked = self.mtu_batch.max_acked.max(sz);
            self.mtu_batch.min_acked = if self.mtu_batch.min_acked == 0 {
                sz
            } else {
                self.mtu_batch.min_acked.min(sz)
            };
        }
        for c in p.chunks() {
            if c.stream == STREAM_CRYPTO {
                self.spaces[space as usize].crypto_send.on_acked(c.offset, c.len as u64);
            } else if let Some(s) = self.streams.iter_mut().find(|s| s.id == c.stream) {
                s.send.on_acked(c.offset, c.len as u64);
            }
        }
        if p.has_handshake_done {
            *self.handshake_done_acked = true;
            *self.send_handshake_done = false;
        }
        if p.max_data_sent > 0 {
            *self.acked_max_data = (*self.acked_max_data).max(p.max_data_sent);
        }
        if let Some((id, max)) = p.max_stream_data_sent
            && let Some(s) = self.streams.iter_mut().find(|s| s.id == id)
        {
            s.acked_recv_max = s.acked_recv_max.max(max);
        }
        if let Some(id) = p.reset_stream_id
            && let Some(s) = self.streams.iter_mut().find(|s| s.id == id)
        {
            s.reset_acked = true;
            s.send_reset = false;
        }
    }

    fn lost(&mut self, space: Space, p: &SentPacket) {
        if p.mtu_probe && self.mtu_pn == Some(p.pn) {
            *self.mtu_outcome = Some(false);
        }
        if space == Space::App
            && let Some(base) = self.mtu_watch
            && p.size as usize > base.max(self.mtu_confirmed_ok).max(self.mtu_batch.max_acked)
        {
            self.mtu_batch.big_lost += 1;
            self.mtu_batch.suspect_size = self.mtu_batch.suspect_size.max(p.size as usize);
        }
        for c in p.chunks() {
            if c.stream == STREAM_CRYPTO {
                self.spaces[space as usize]
                    .crypto_send
                    .on_lost(c.offset, c.len as u64, false);
            } else if let Some(s) = self.streams.iter_mut().find(|s| s.id == c.stream) {
                s.send.on_lost(c.offset, c.len as u64, c.fin);
            }
        }
        if p.has_datagram {
            self.stats.datagrams_lost += 1;
        }
        if p.has_handshake_done && !*self.handshake_done_acked {
            *self.send_handshake_done = true;
        }
        if p.max_data_sent > 0 && self.local_max_data > *self.acked_max_data {
            *self.send_max_data = true;
        }
        if let Some((id, _)) = p.max_stream_data_sent
            && let Some(s) = self.streams.iter_mut().find(|s| s.id == id)
            && s.recv_max > s.acked_recv_max
        {
            s.send_max_stream_data = true;
        }
        if let Some(id) = p.reset_stream_id
            && let Some(s) = self.streams.iter_mut().find(|s| s.id == id)
            && !s.reset_acked
        {
            s.send_reset = true;
        }
    }
}

impl Connection<NewReno> {
    pub fn new(keys: Keys, max_packet: usize) -> Self {
        Self::with_controller(keys, max_packet, NewReno::new(max_packet as u64))
    }
}

impl<C: Controller> Connection<C> {
    /// Pre-keyed 1-RTT connection with no handshake (Gate 2/3 simulator & relay benchmarks).
    pub fn with_controller(keys: Keys, max_packet: usize, cc: C) -> Self {
        let local_cid = Cid::from_slice(&keys.rx_cid).unwrap();
        let tx_cid = Cid::from_slice(&keys.tx_cid).unwrap();
        let mut rec = Recovery::new(cc, MAX_ACK_DELAY_US);
        rec.discard_space(Space::Initial);
        rec.discard_space(Space::Handshake);
        rec.handshake_confirmed = true;

        let make_fixed_stream = |id: u64, priority: StreamPriority| StreamEntry {
            id,
            priority,
            send: SendStream::default(),
            recv: RecvStream::default(),
            send_max: u64::MAX / 2,
            recv_max: 64 << 20,
            acked_recv_max: 64 << 20,
            recv_window: 64 << 20,
            send_max_stream_data: false,
            reset_params: None,
            send_reset: false,
            reset_acked: false,
        };
        let streams = vec![
            make_fixed_stream(CONTROL, StreamPriority::Control),
            make_fixed_stream(VIDEO, StreamPriority::Normal),
        ];

        Connection {
            role: Role::Server,
            local_cid,
            tx_cid,
            client_initial_dcid: tx_cid,
            peer_initial_scid: Some(tx_cid),
            peer_cids: vec![(0, tx_cid)],
            active_peer_cid_seq: 0,
            retire_cids: Vec::new(),
            initial_tx: None,
            initial_rx: None,
            hs_tx: None,
            hs_rx: None,
            app_keys: Some(AppKeys::from_fixed(keys.tx, keys.rx)),
            handshake: None,
            // Streams beyond the two fixed ones get their 64 MiB windows too.
            local_tp: TransportParams {
                initial_max_stream_data_bidi_local: 64 << 20,
                initial_max_stream_data_bidi_remote: 64 << 20,
                initial_max_stream_data_uni: 64 << 20,
                ..TransportParams::default()
            },
            peer_tp: None,
            peer_tp_applied: true,
            max_packet,
            base_max_packet: max_packet,
            mtu: MtuProbe::default(),
            mtu_reprobe: None,
            peer_max_udp: max_packet,
            peer_max_datagram_frame: MAX_DATAGRAM + 8,
            peer_ack_delay_exponent: LOCAL_ACK_DELAY_EXPONENT,
            addr_validated: true,
            bytes_rx_unvalidated: 0,
            bytes_tx_unvalidated: 0,
            rec,
            spaces: [SpaceState::new(8), SpaceState::new(8), SpaceState::new(ACK_RANGES + 1)],
            streams,
            next_local_bidi: 1,
            next_local_uni: 1,
            data_sent: 0,
            peer_max_data: u64::MAX / 2,
            data_recvd: 0,
            data_consumed: 0,
            local_max_data: u64::MAX / 2,
            acked_max_data: u64::MAX / 2,
            local_data_window: 64 << 20,
            send_max_data: false,
            peer_max_streams_bidi: 64,
            peer_max_streams_uni: 64,
            local_max_streams_bidi: 64,
            local_max_streams_uni: 64,
            dg_out: DgRing::new(DGRAM_QUEUE),
            dg_in: DgRing::new(DGRAM_QUEUE),
            path_response: None,
            send_handshake_done: false,
            handshake_done_acked: true,
            ping_pending: false,
            established: true,
            closing: None,
            closed: false,
            close_reason: None,
            last_activity: None,
            blocked_at: None,
            pace_blocked_since: None,
            app_idle_since: None,
            dg_max_wait_us: 0,
            pacer: Pacer::default(),
            datagram_turn: DATAGRAM_TURN,
            normal_run: 0,
            round_robin: false,
            normal_cursor: 0,
            recv_may_migrate: false,
            last_liveness_probe_us: None,
            stats: Stats::default(),
        }
    }

    /// Creates a QUIC v1 client connection and queues its TLS 1.3 `ClientHello`.
    pub fn client(
        cfg: ClientConfig,
        cc: C,
        mut crypto: Box<dyn Crypto + Send>,
        verify_peer: PeerVerifyFn,
    ) -> Result<Self, NoHardware> {
        let mut scid_bytes = [0u8; CID_LEN];
        let mut dcid_bytes = [0u8; CID_LEN];
        crypto.random(&mut scid_bytes);
        crypto.random(&mut dcid_bytes);
        let local_cid = Cid::from_slice(&scid_bytes).unwrap();
        let dcid = Cid::from_slice(&dcid_bytes).unwrap();
        let (c_in, s_in) = protect::initial_secrets(dcid.as_slice());
        let initial_tx = PacketKey::from_secret(&c_in)?;
        let initial_rx = PacketKey::from_secret(&s_in)?;

        let mut local_tp = cfg.transport_params;
        local_tp.initial_source_connection_id = Some(local_cid);
        local_tp.original_destination_connection_id = None;
        let local_max_data = local_tp.initial_max_data;
        let local_max_bidi = local_tp.initial_max_streams_bidi;
        let local_max_uni = local_tp.initial_max_streams_uni;

        let mut tls = TlsEngine::new(TlsConfig {
            role: Role::Client,
            alpns: cfg.alpns,
            cert_der: cfg.cert_der,
            require_client_auth: false,
            server_name: cfg.server_name,
            local_tp: local_tp.clone(),
        });
        let start_err = tls.start_client(&mut *crypto).err();
        let ch_bytes = tls.take_tx(Level::Initial);

        let mut spaces = [
            SpaceState::new(16),
            SpaceState::new(16),
            SpaceState::new(ACK_RANGES + 1),
        ];
        if start_err.is_none() {
            spaces[Space::Initial as usize].crypto_send.write(&ch_bytes);
        }

        let mut conn = Connection {
            role: Role::Client,
            local_cid,
            tx_cid: dcid,
            client_initial_dcid: dcid,
            peer_initial_scid: None,
            peer_cids: vec![(0, dcid)],
            active_peer_cid_seq: 0,
            retire_cids: Vec::new(),
            initial_tx: Some(initial_tx),
            initial_rx: Some(initial_rx),
            hs_tx: None,
            hs_rx: None,
            app_keys: None,
            handshake: Some(HandshakeCtx {
                tls,
                crypto: Some(crypto),
                verify_peer: Some(verify_peer),
            }),
            local_tp,
            peer_tp: None,
            peer_tp_applied: false,
            max_packet: cfg.max_packet.max(MIN_INITIAL_UDP),
            base_max_packet: cfg.max_packet.max(MIN_INITIAL_UDP),
            mtu: MtuProbe::default(),
            mtu_reprobe: None,
            peer_max_udp: MIN_INITIAL_UDP,
            peer_max_datagram_frame: 0,
            peer_ack_delay_exponent: 3,
            addr_validated: true,
            bytes_rx_unvalidated: 0,
            bytes_tx_unvalidated: 0,
            rec: Recovery::new(cc, MAX_ACK_DELAY_US),
            spaces,
            streams: Vec::with_capacity(8),
            next_local_bidi: 0,
            next_local_uni: 0,
            data_sent: 0,
            peer_max_data: 0,
            data_recvd: 0,
            data_consumed: 0,
            local_max_data,
            acked_max_data: local_max_data,
            local_data_window: local_max_data,
            send_max_data: false,
            peer_max_streams_bidi: 0,
            peer_max_streams_uni: 0,
            local_max_streams_bidi: local_max_bidi,
            local_max_streams_uni: local_max_uni,
            dg_out: DgRing::new(DGRAM_QUEUE),
            dg_in: DgRing::new(DGRAM_QUEUE),
            path_response: None,
            send_handshake_done: false,
            handshake_done_acked: false,
            ping_pending: false,
            established: false,
            closing: None,
            closed: false,
            close_reason: None,
            last_activity: None,
            blocked_at: None,
            pace_blocked_since: None,
            app_idle_since: None,
            dg_max_wait_us: 0,
            pacer: Pacer::default(),
            datagram_turn: DATAGRAM_TURN,
            normal_run: 0,
            round_robin: false,
            normal_cursor: 0,
            recv_may_migrate: false,
            last_liveness_probe_us: None,
            stats: Stats::default(),
        };
        if let Some(e) = start_err {
            conn.closed = true;
            conn.close_reason = Some(CloseReason::Local {
                app: false,
                error: e.quic_error_code(),
            });
        }
        Ok(conn)
    }

    /// Creates a QUIC v1 server connection awaiting a client's Initial packet.
    pub fn server(
        cfg: ServerConfig,
        cc: C,
        mut crypto: Box<dyn Crypto + Send>,
        verify_peer: PeerVerifyFn,
    ) -> Result<Self, NoHardware> {
        // Verify AES/PMULL hardware is present before accepting connections (README).
        let _ = crate::crypto::aes::Backend::hardware()?;
        let mut scid_bytes = [0u8; CID_LEN];
        crypto.random(&mut scid_bytes);
        let local_cid = Cid::from_slice(&scid_bytes).unwrap();

        let mut local_tp = cfg.transport_params;
        local_tp.initial_source_connection_id = Some(local_cid);
        let local_max_data = local_tp.initial_max_data;
        let local_max_bidi = local_tp.initial_max_streams_bidi;
        let local_max_uni = local_tp.initial_max_streams_uni;

        let tls = TlsEngine::new(TlsConfig {
            role: Role::Server,
            alpns: cfg.alpns,
            cert_der: cfg.cert_der,
            require_client_auth: cfg.require_client_auth,
            server_name: None,
            local_tp: local_tp.clone(),
        });

        Ok(Connection {
            role: Role::Server,
            local_cid,
            tx_cid: Cid::empty(),
            client_initial_dcid: Cid::empty(),
            peer_initial_scid: None,
            peer_cids: Vec::with_capacity(8),
            active_peer_cid_seq: 0,
            retire_cids: Vec::new(),
            initial_tx: None,
            initial_rx: None,
            hs_tx: None,
            hs_rx: None,
            app_keys: None,
            handshake: Some(HandshakeCtx {
                tls,
                crypto: Some(crypto),
                verify_peer: Some(verify_peer),
            }),
            local_tp,
            peer_tp: None,
            peer_tp_applied: false,
            max_packet: cfg.max_packet.max(MIN_INITIAL_UDP),
            base_max_packet: cfg.max_packet.max(MIN_INITIAL_UDP),
            mtu: MtuProbe::default(),
            mtu_reprobe: None,
            peer_max_udp: MIN_INITIAL_UDP,
            peer_max_datagram_frame: 0,
            peer_ack_delay_exponent: 3,
            addr_validated: false,
            bytes_rx_unvalidated: 0,
            bytes_tx_unvalidated: 0,
            rec: Recovery::new(cc, MAX_ACK_DELAY_US),
            spaces: [
                SpaceState::new(16),
                SpaceState::new(16),
                SpaceState::new(ACK_RANGES + 1),
            ],
            streams: Vec::with_capacity(8),
            next_local_bidi: 0,
            next_local_uni: 0,
            data_sent: 0,
            peer_max_data: 0,
            data_recvd: 0,
            data_consumed: 0,
            local_max_data,
            acked_max_data: local_max_data,
            local_data_window: local_max_data,
            send_max_data: false,
            peer_max_streams_bidi: 0,
            peer_max_streams_uni: 0,
            local_max_streams_bidi: local_max_bidi,
            local_max_streams_uni: local_max_uni,
            dg_out: DgRing::new(DGRAM_QUEUE),
            dg_in: DgRing::new(DGRAM_QUEUE),
            path_response: None,
            send_handshake_done: false,
            handshake_done_acked: false,
            ping_pending: false,
            established: false,
            closing: None,
            closed: false,
            close_reason: None,
            last_activity: None,
            blocked_at: None,
            pace_blocked_since: None,
            app_idle_since: None,
            dg_max_wait_us: 0,
            pacer: Pacer::default(),
            datagram_turn: DATAGRAM_TURN,
            normal_run: 0,
            round_robin: false,
            normal_cursor: 0,
            recv_may_migrate: false,
            last_liveness_probe_us: None,
            stats: Stats::default(),
        })
    }

    // MARK: handshake & lifecycle state

    pub fn is_established(&self) -> bool {
        self.established
    }

    pub fn is_confirmed(&self) -> bool {
        self.rec.handshake_confirmed
    }

    pub fn is_closed(&self) -> bool {
        self.closed || self.closing.is_some()
    }

    /// Whether the last `recv` carried a 1-RTT packet with the highest packet number received so
    /// far that wasn't a probe (frames beyond PATH_CHALLENGE, PATH_RESPONSE, NEW_CONNECTION_ID and
    /// PADDING): the only packet whose source may become the peer's address (RFC 9000 §9.3). A
    /// reordered or replayed packet never qualifies.
    pub fn recv_may_migrate(&self) -> bool {
        self.recv_may_migrate
    }

    pub fn close_reason(&self) -> Option<&CloseReason> {
        self.close_reason.as_ref()
    }

    pub fn negotiated_alpn(&self) -> Option<&[u8]> {
        self.handshake.as_ref().and_then(|h| h.tls.negotiated_alpn())
    }

    pub fn peer_cert(&self) -> Option<&PeerCert> {
        self.handshake.as_ref().and_then(|h| h.tls.peer_cert())
    }

    pub fn peer_transport_params(&self) -> Option<&TransportParams> {
        self.peer_tp.as_ref()
    }

    /// Starts a path MTU probe (RFC 9000 §14.3): one ack-eliciting packet (PING and PADDING) of exactly
    /// `size` bytes; once it's acknowledged, packets go out at that size (`max_packet`). Only once the
    /// handshake is confirmed, above the current size, within what the peer accepts
    /// (`max_udp_payload_size`) and `MAX_MTU_PROBE`, and with no probe already under way; false
    /// otherwise. The caller sends it with "don't fragment" set, or a fragmented probe proves nothing.
    /// It travels outside the congestion window, and its loss is no congestion event and no counted
    /// loss: the size simply stays (`MtuState::Failed`).
    pub fn probe_mtu(&mut self, size: usize) -> bool {
        if !self.rec.handshake_confirmed
            || self.app_keys.is_none()
            || self.closing.is_some()
            || size <= self.max_packet
            || size > self.peer_max_udp
            || size > MAX_MTU_PROBE
            || self.mtu.state == MtuState::Probing
        {
            return false;
        }
        self.mtu = MtuProbe {
            state: MtuState::Probing,
            size,
            ..MtuProbe::default()
        };
        true
    }

    pub fn mtu_state(&self) -> MtuState {
        self.mtu.state
    }

    /// The largest packet the connection sends now (before the peer's own limit).
    pub fn max_packet(&self) -> usize {
        self.max_packet
    }

    /// What `poll_transmit` fills a packet to: `max_packet`, but the base size for App PTO probes
    /// and while pre-PTO packets above the base size remain in flight (the black-hole watch's
    /// evidence: if base-size probes get through and larger ones don't, the route stopped carrying
    /// them; a stall delays both alike). Once probes have gone out and no larger packet remains in
    /// flight, normal sends resume `max_packet` so an idle/small-packet PTO cannot wedge the
    /// connection at `base_max_packet`.
    fn send_packet_size(&self) -> usize {
        if self.mtu.state == MtuState::Validated
            && (self.spaces[Space::App as usize].probes > 0
                || (self.mtu.ptos > 0
                    && self.rec.has_in_flight_above(Space::App, self.base_max_packet)))
        {
            self.base_max_packet
        } else {
            self.max_packet
        }
    }

    /// A new path: back to the size the connection was made with, unprobed. A probe in flight is
    /// forgotten: its ACK or loss, if one comes, decides nothing, a later probe's included (`Ev`
    /// matches the probe's packet number).
    pub fn reset_mtu(&mut self) {
        self.max_packet = self.base_max_packet;
        self.mtu = MtuProbe::default();
        self.mtu_reprobe = None;
    }

    fn apply_mtu_outcome(&mut self, now: u64, batch: MtuWatchBatch) {
        self.watch_mtu_black_hole(now, batch);
        match self.mtu.outcome.take() {
            Some(true) if self.mtu.state == MtuState::Probing && self.mtu.pn.is_some() => {
                self.max_packet = self.mtu.size;
                self.mtu.state = MtuState::Validated;
                self.mtu.pn = None;
            }
            Some(false) if self.mtu.state == MtuState::Probing && self.mtu.pn.is_some() => {
                self.mtu.state = MtuState::Failed;
                self.mtu.pn = None;
            }
            _ => {}
        }
    }

    /// The black-hole watch (`MTU_BLACK_HOLE_LOSSES`), after a batch of ACK or loss events: an ACK
    /// at least as large as the prior suspect lost size clears prior watch state (that size still
    /// gets through: a loss burst was congestion, or a stall delayed everything alike); losses from
    /// this batch strictly larger than `base.max(confirmed_ok).max(batch.max_acked)` then accrue,
    /// and enough losses while smaller packets get through falls back to the base size, with a
    /// re-probe of the larger one `MTU_REPROBE_US` later (`poll_transmit`); after
    /// `MTU_MAX_BLACK_HOLES`, `Failed` for good on this path (a new path, `reset_mtu`, may probe
    /// again). Once PTO probes finish and no pre-PTO larger packets remain in flight, `ptos` clears
    /// without dropping pending loss evidence so normal full-size traffic can resume or complete
    /// the watch.
    fn watch_mtu_black_hole(&mut self, now: u64, batch: MtuWatchBatch) {
        let m = &mut self.mtu;
        if m.state != MtuState::Validated {
            return;
        }
        let prior_clear_at = if m.suspect_size > 0 {
            m.suspect_size
        } else {
            self.max_packet
        };
        if batch.max_acked >= prior_clear_at {
            (m.big_lost, m.small_acked, m.suspect_size, m.confirmed_ok, m.ptos) = (0, 0, 0, 0, 0);
            if batch.big_lost == 0 {
                return;
            }
        }
        if batch.big_lost > 0 {
            m.big_lost += batch.big_lost;
            m.suspect_size = m.suspect_size.max(batch.suspect_size);
        }
        if batch.min_acked > 0
            && (batch.min_acked <= self.base_max_packet
                || (m.suspect_size > 0 && batch.min_acked < m.suspect_size))
        {
            m.small_acked += 1;
        }
        if m.big_lost > 0
            && batch.max_acked > self.base_max_packet
            && batch.max_acked < m.suspect_size
        {
            m.confirmed_ok = m.confirmed_ok.max(batch.max_acked);
        }
        if m.big_lost >= MTU_BLACK_HOLE_LOSSES && m.small_acked > 0 {
            let size = self.max_packet;
            self.max_packet = self.base_max_packet;
            self.stats.mtu_black_holes += 1;
            let again = self.stats.mtu_black_holes < MTU_MAX_BLACK_HOLES;
            self.mtu = MtuProbe {
                state: if again { MtuState::Base } else { MtuState::Failed },
                ..MtuProbe::default()
            };
            self.mtu_reprobe = again.then_some((now + MTU_REPROBE_US, size));
            return;
        }
        if m.ptos > 0
            && self.spaces[Space::App as usize].probes == 0
            && !self.rec.has_in_flight_above(Space::App, self.base_max_packet)
        {
            m.ptos = 0;
        }
    }

    /// The probe packet: PING, then PADDING to exactly `mtu.size` bytes, recorded at size 0.
    fn poll_transmit_mtu_probe(&mut self, now: u64, out: &mut [u8]) -> Option<usize> {
        let size = self.mtu.size;
        let cid_len = self.tx_cid.len();
        let hdr_end = 1 + cid_len + PN_LEN;
        if out.len() < size || size < hdr_end + TAG_LEN + 1 {
            self.mtu.state = MtuState::Failed;
            return None;
        }
        let out = &mut out[..size];
        let pn = self.rec.next_pn(Space::App);
        out[0] = 0x40 | (PN_LEN as u8 - 1);
        out[1..1 + cid_len].copy_from_slice(self.tx_cid.as_slice());
        out[1 + cid_len..hdr_end].copy_from_slice(&(pn as u32).to_be_bytes());
        let limit = size - TAG_LEN;
        let mut w = Writer::new(&mut out[..limit], hdr_end);
        w.varint(frame::PING);
        let left = w.left();
        w.pad_zeros(left);
        let payload = w.pos - hdr_end;
        let n = self
            .app_keys
            .as_mut()
            .unwrap()
            .protect(out, 1 + cid_len, PN_LEN, pn, payload);
        let mut sent = SentPacket::new(pn, now, 0, true);
        sent.mtu_probe = true;
        self.rec.on_sent(Space::App, sent);
        self.stats.packets_sent += 1;
        self.mtu.pn = Some(pn);
        self.mtu.sent_at = now;
        Some(n)
    }

    /// Effective maximum outbound DATAGRAM payload size (0 if peer didn't negotiate RFC 9221).
    pub fn max_datagram_payload(&self) -> usize {
        if self.peer_max_datagram_frame == 0 {
            return 0;
        }
        let pkt_cap = self
            .max_packet
            .min(self.peer_max_udp)
            .saturating_sub(1 + self.tx_cid.len() + PN_LEN + TAG_LEN + 3);
        let frame_cap = self.peer_max_datagram_frame.saturating_sub(3);
        pkt_cap.min(frame_cap).min(MAX_DATAGRAM)
    }

    /// Approximate bytes outbound datagrams may take now: congestion-window room above the control
    /// reserve and, while pacing, what the pacer can release (as of its last update), less the
    /// datagrams already queued in `dg_out`. At 0 the application keeps the rest in its own queue
    /// (where it can drop the oldest, INV-5); the pacer's `release_at` is in `timeout`, so the
    /// connection wakes when it can take more.
    pub fn datagram_room(&self) -> u64 {
        if !self.established || self.peer_max_datagram_frame == 0 || self.dg_out.len >= DGRAM_QUEUE {
            return 0;
        }
        let res = reserve(self.max_packet, self.rec.cc.window());
        // Real-time data leaves first; while normal streams have data, datagrams get their turn's
        // share of the rest: what this flush will send, so none waits in `dg_out` for the window
        // to close on it.
        let realtime: u64 = self
            .streams
            .iter()
            .filter(|s| s.priority == StreamPriority::RealTime)
            .map(|s| s.send.unsent())
            .sum();
        let room = self
            .rec
            .room()
            .saturating_sub(res)
            .min(self.pacer.available())
            .saturating_sub(realtime);
        let room = if self.datagram_turn > 0 && self.has_stream_data(StreamPriority::Normal) {
            room / self.datagram_turn as u64
        } else {
            room
        };
        room.saturating_sub(self.dg_out.queued_bytes as u64)
    }

    /// Sets the pacer's rate from the controller and refills it to `now`. Before the controller
    /// has a bandwidth estimate (and for NewReno) the rate is RFC 9002 §7.7's N × cwnd / srtt:
    /// N = 2 in slow start, 1.25 after. It's never slower than half a window per smoothed RTT, so
    /// an estimate the application held down (app-limited) can't throttle what the window allows;
    /// that window leaves out `DeliveryRate`'s ACK-aggregation allowance, which covers ACKs held
    /// back rather than a rate (with it, the floor paced the measured cellular path 45 % over its
    /// estimate).
    fn pace_update(&mut self, now: u64) {
        if !self.pacer.enabled {
            return;
        }
        let srtt = self.rec.smoothed_rtt.max(GRANULARITY_US);
        let cwnd = self.rec.cc.window();
        let floor = self.rec.cc.pacing_window() * 1_000_000 / (2 * srtt);
        let rate = self.rec.cc.pacing_rate(self.rec.bytes_in_flight).unwrap_or_else(|| {
            let (n, d) = if self.rec.cc.in_startup() { (2, 1) } else { (5, 4) };
            cwnd * 1_000_000 * n / d / srtt
        });
        self.pacer.set_startup(self.rec.cc.in_startup());
        self.pacer.set_packet(self.max_packet as u64);
        self.pacer.update(now, rate.max(floor));
    }

    /// When the pacer next releases half a burst, while 1-RTT traffic can flow.
    fn pace_release_at(&self) -> Option<u64> {
        if !self.established || self.closing.is_some() || self.app_keys.is_none() {
            return None;
        }
        self.pacer.release_at()
    }

    /// Initiates a 1-RTT key update (RFC 9001 §6.2). Returns false if the handshake isn't
    /// confirmed yet or a prior update hasn't been acknowledged.
    pub fn initiate_key_update(&mut self) -> bool {
        let Some(keys) = &mut self.app_keys else { return false };
        keys.initiate_update(self.rec.handshake_confirmed, self.rec.largest_acked(Space::App))
    }

    /// Overrides the automatic key-update packet threshold (for tests).
    pub fn set_key_update_after(&mut self, packets: u64) {
        if let Some(keys) = &mut self.app_keys {
            keys.key_update_after = packets;
        }
    }

    pub fn key_updates_completed(&self) -> u64 {
        self.app_keys.as_ref().map_or(0, |k| k.key_updates_completed)
    }

    pub fn tx_key_phase(&self) -> bool {
        self.app_keys.as_ref().is_some_and(|k| k.tx_phase())
    }

    /// Queues a 1-RTT PING frame (e.g. keepalive, or to drive a key update when idle).
    pub fn send_ping(&mut self) {
        self.ping_pending = true;
    }

    /// Initiates an application or transport CONNECTION_CLOSE.
    pub fn close(&mut self, app: bool, error: u64, reason: &[u8]) {
        if self.closing.is_some() || self.closed {
            return;
        }
        let space = if app {
            if self.app_keys.is_some() {
                Space::App
            } else if self.hs_tx.is_some() {
                Space::Handshake
            } else {
                Space::Initial
            }
        } else if self.rec.handshake_confirmed && self.app_keys.is_some() {
            Space::App
        } else if self.hs_tx.is_some() && !self.rec.is_discarded(Space::Handshake) {
            Space::Handshake
        } else if self.initial_tx.is_some() && !self.rec.is_discarded(Space::Initial) {
            Space::Initial
        } else {
            Space::App
        };
        // RFC 9000 §10.2.3: CONNECTION_CLOSE_APP (0x1d) cannot be sent in Initial/Handshake.
        let (wire_app, wire_err) = if app && space != Space::App {
            (false, 0x0c) // APPLICATION_ERROR
        } else {
            (app, error)
        };
        self.close_reason = Some(CloseReason::Local { app, error });
        self.closing = Some(CloseFrame {
            app: wire_app,
            error: wire_err,
            frame_type: 0,
            reason: reason.to_vec(),
            space,
            sent: false,
        });
    }

    fn abort_transport(&mut self, error: u64, frame_type: u64, reason: &[u8]) {
        if self.closing.is_some() || self.closed {
            return;
        }
        let space = if self.rec.handshake_confirmed && self.app_keys.is_some() {
            Space::App
        } else if self.hs_tx.is_some() && !self.rec.is_discarded(Space::Handshake) {
            Space::Handshake
        } else if self.initial_tx.is_some() && !self.rec.is_discarded(Space::Initial) {
            Space::Initial
        } else {
            Space::App
        };
        self.close_reason = Some(CloseReason::Local { app: false, error });
        self.closing = Some(CloseFrame {
            app: false,
            error,
            frame_type,
            reason: reason.to_vec(),
            space,
            sent: false,
        });
    }

    // MARK: general stream API

    fn peer_initial_send_max(&self, id: u64) -> u64 {
        let Some(tp) = &self.peer_tp else {
            return u64::MAX / 2; // pre-keyed sim mode
        };
        if !is_bidi(id) {
            tp.initial_max_stream_data_uni
        } else if is_locally_initiated(self.role, id) {
            tp.initial_max_stream_data_bidi_remote
        } else {
            tp.initial_max_stream_data_bidi_local
        }
    }

    fn local_initial_recv_max(&self, id: u64) -> u64 {
        if !is_bidi(id) {
            self.local_tp.initial_max_stream_data_uni
        } else if is_locally_initiated(self.role, id) {
            self.local_tp.initial_max_stream_data_bidi_local
        } else {
            self.local_tp.initial_max_stream_data_bidi_remote
        }
    }

    fn ensure_stream(&mut self, id: u64, priority: StreamPriority) -> usize {
        if let Some(i) = self.streams.iter().position(|s| s.id == id) {
            return i;
        }
        let send_max = self.peer_initial_send_max(id);
        let recv_window = self.local_initial_recv_max(id);
        self.streams.push(StreamEntry {
            id,
            priority,
            send: SendStream::default(),
            recv: RecvStream::default(),
            send_max,
            recv_max: recv_window,
            acked_recv_max: recv_window,
            recv_window,
            send_max_stream_data: false,
            reset_params: None,
            send_reset: false,
            reset_acked: false,
        });
        self.streams.len() - 1
    }

    /// Opens a new locally-initiated QUIC stream (bidirectional or unidirectional).
    pub fn open_stream(&mut self, bidi: bool, priority: StreamPriority) -> Option<u64> {
        let (seq, limit, type_bits) = if bidi {
            let bits = if self.role == Role::Client { 0 } else { 1 };
            (&mut self.next_local_bidi, self.peer_max_streams_bidi, bits)
        } else {
            let bits = if self.role == Role::Client { 2 } else { 3 };
            (&mut self.next_local_uni, self.peer_max_streams_uni, bits)
        };
        if *seq >= limit {
            return None;
        }
        let id = (*seq << 2) | type_bits;
        *seq += 1;
        self.ensure_stream(id, priority);
        Some(id)
    }

    pub fn stream_priority(&self, id: u64) -> Option<StreamPriority> {
        self.streams.iter().find(|s| s.id == id).map(|s| s.priority)
    }

    pub fn set_stream_priority(&mut self, id: u64, priority: StreamPriority) {
        if let Some(s) = self.streams.iter_mut().find(|s| s.id == id) {
            s.priority = priority;
        }
    }

    pub fn stream_write(&mut self, id: u64, data: &[u8]) {
        if let Some(s) = self.streams.iter_mut().find(|s| s.id == id) {
            s.send.write(data);
        }
    }

    pub fn stream_finish(&mut self, id: u64) {
        if let Some(s) = self.streams.iter_mut().find(|s| s.id == id) {
            s.send.finish();
        }
    }

    /// Sends RESET_STREAM for `id` (RFC 9000 §19.4) and stops sending further data on it.
    pub fn stream_reset(&mut self, id: u64, error: u64) {
        if let Some(s) = self.streams.iter_mut().find(|s| s.id == id)
            && s.reset_params.is_none()
        {
            let final_size = s.send.highest_sent();
            s.send.stop();
            s.reset_params = Some((error, final_size));
            s.send_reset = true;
        }
    }

    pub fn stream_unacked(&self, id: u64) -> u64 {
        self.streams.iter().find(|s| s.id == id).map_or(0, |s| s.send.unacked())
    }

    pub fn stream_unsent(&self, id: u64) -> u64 {
        self.streams.iter().find(|s| s.id == id).map_or(0, |s| s.send.unsent())
    }

    pub fn stream_was_reset(&self, id: u64) -> bool {
        self.streams
            .iter()
            .find(|s| s.id == id)
            .is_some_and(|s| s.recv.was_reset())
    }

    pub fn local_cid(&self) -> Cid {
        self.local_cid
    }

    /// Stream IDs that currently have unread bytes, FIN, or RESET_STREAM ready for inspection.
    pub fn active_recv_streams(&self) -> Vec<u64> {
        self.streams
            .iter()
            .filter(|s| !s.recv.readable().is_empty() || s.recv.finished() || s.recv.was_reset())
            .map(|s| s.id)
            .collect()
    }

    /// Zero-allocation version of `active_recv_streams`: writes up to `out.len()` IDs into `out`.
    pub fn fill_active_recv_streams(&self, out: &mut [u64]) -> usize {
        let mut n = 0;
        for s in &self.streams {
            if n == out.len() {
                break;
            }
            if !s.recv.readable().is_empty() || s.recv.finished() || s.recv.was_reset() {
                out[n] = s.id;
                n += 1;
            }
        }
        n
    }

    pub fn stream_readable(&self, id: u64) -> &[u8] {
        self.streams
            .iter()
            .find(|s| s.id == id)
            .map_or(&[], |s| s.recv.readable())
    }

    pub fn stream_consume(&mut self, id: u64, n: usize) {
        if n == 0 {
            return;
        }
        if let Some(s) = self.streams.iter_mut().find(|s| s.id == id) {
            s.recv.consume(n);
            if s.recv_window > 0 && s.recv_max.saturating_sub(s.recv.read_offset()) < s.recv_window / 2 {
                s.recv_max = s.recv.read_offset().saturating_add(s.recv_window);
                s.send_max_stream_data = true;
            }
            self.data_consumed = self.data_consumed.saturating_add(n as u64);
            if self.local_data_window > 0
                && self.local_max_data.saturating_sub(self.data_consumed) < self.local_data_window / 2
            {
                self.local_max_data = self.data_consumed.saturating_add(self.local_data_window);
                self.send_max_data = true;
            }
        }
    }

    pub fn stream_finished(&self, id: u64) -> bool {
        self.streams
            .iter()
            .find(|s| s.id == id)
            .is_some_and(|s| s.recv.finished())
    }

    /// Stream IDs that currently have unread bytes or FIN ready for the application.
    pub fn readable_streams(&self) -> Vec<u64> {
        self.streams
            .iter()
            .filter(|s| !s.recv.readable().is_empty())
            .map(|s| s.id)
            .collect()
    }

    // MARK: Gate 2/3 convenience API (CONTROL = 1, VIDEO = 3)

    pub fn write_control(&mut self, data: &[u8]) {
        let i = self.ensure_stream(CONTROL, StreamPriority::Control);
        self.streams[i].send.write(data);
    }

    pub fn write_video(&mut self, data: &[u8]) {
        let i = self.ensure_stream(VIDEO, StreamPriority::Normal);
        self.streams[i].send.write(data);
    }

    pub fn finish_video(&mut self) {
        self.stream_finish(VIDEO);
    }

    /// Queues a datagram. False if it's too big, peer didn't negotiate datagrams, or queue is full.
    pub fn send_datagram(&mut self, now: u64, d: &[u8]) -> bool {
        self.pace_update(now);
        let cap = self.max_datagram_payload();
        let ok = d.len() <= cap && self.dg_out.push(now, d);
        if !ok {
            self.stats.datagrams_dropped_send += 1;
        }
        ok
    }

    pub fn recv_datagram(&mut self, out: &mut [u8]) -> Option<usize> {
        let (d, _) = self.dg_in.front()?;
        let n = d.len().min(out.len());
        out[..n].copy_from_slice(&d[..n]);
        self.dg_in.pop();
        Some(n)
    }

    pub fn control_readable(&self) -> &[u8] {
        self.stream_readable(CONTROL)
    }

    pub fn consume_control(&mut self, n: usize) {
        self.stream_consume(CONTROL, n);
    }

    pub fn video_readable(&self) -> &[u8] {
        self.stream_readable(VIDEO)
    }

    pub fn consume_video(&mut self, n: usize) {
        self.stream_consume(VIDEO, n);
    }

    pub fn video_unacked(&self) -> u64 {
        self.streams
            .iter()
            .find(|s| s.id == VIDEO)
            .map_or(0, |s| s.send.unacked())
    }

    // MARK: receiving

    /// Processes one UDP datagram, which may contain coalesced QUIC packets (RFC 9000 §12.2).
    pub fn recv(&mut self, now: u64, dgram: &mut [u8]) {
        self.recv_may_migrate = false;
        if self.closed {
            return;
        }
        if !self.addr_validated {
            self.bytes_rx_unvalidated = self.bytes_rx_unvalidated.saturating_add(dgram.len() as u64);
        }
        let dgram_len = dgram.len();
        let mut offset = 0;
        let mut any_valid = false;
        while offset < dgram_len {
            let slice = &mut dgram[offset..];
            if slice.is_empty() {
                break;
            }
            if slice[0] & 0x80 != 0 {
                match self.recv_long_header(now, slice, dgram_len) {
                    Ok(consumed) => {
                        any_valid = true;
                        offset += consumed;
                    }
                    Err(LongErr::Skip(consumed)) => {
                        self.stats.packets_dropped += 1;
                        offset += consumed;
                    }
                    Err(LongErr::Stop) => {
                        self.stats.packets_dropped += 1;
                        break;
                    }
                }
            } else {
                match self.recv_short_header(now, slice) {
                    Ok(()) => any_valid = true,
                    Err(_) => self.stats.packets_dropped += 1,
                }
                break;
            }
            if self.closed {
                break;
            }
        }
        if any_valid {
            self.last_activity = Some(now);
            // ACKs moved the rate and time moved the bucket: `datagram_room` is current for an
            // application that pumps before it flushes.
            if self.established {
                self.pace_update(now);
            }
        }
    }

    fn recv_long_header(&mut self, now: u64, slice: &mut [u8], dgram_len: usize) -> Result<usize, LongErr> {
        if slice.len() < 7 || slice[0] & 0xc0 != 0xc0 {
            return Err(LongErr::Stop);
        }
        let version = u32::from_be_bytes([slice[1], slice[2], slice[3], slice[4]]);
        if version != 1 {
            return Err(LongErr::Stop); // QUIC v1 only
        }
        let pkt_type = (slice[0] >> 4) & 0x03;
        if pkt_type == 3 {
            return Err(LongErr::Stop); // Retry not supported
        }
        let mut pos = 5usize;
        let dcid_len = *slice.get(pos).ok_or(LongErr::Stop)? as usize;
        pos += 1;
        if dcid_len > 20 || pos + dcid_len >= slice.len() {
            return Err(LongErr::Stop);
        }
        let dcid = Cid::from_slice(&slice[pos..pos + dcid_len]).unwrap();
        pos += dcid_len;
        let scid_len = *slice.get(pos).ok_or(LongErr::Stop)? as usize;
        pos += 1;
        if scid_len > 20 || pos + scid_len > slice.len() {
            return Err(LongErr::Stop);
        }
        let scid = Cid::from_slice(&slice[pos..pos + scid_len]).unwrap();
        pos += scid_len;

        let mut r = Reader::new(&slice[pos..]);
        if pkt_type == 0 {
            // Initial token.
            let tok_len = usize::try_from(r.varint().map_err(|_| LongErr::Stop)?).map_err(|_| LongErr::Stop)?;
            r.bytes(tok_len).map_err(|_| LongErr::Stop)?;
        }
        let payload_len = usize::try_from(r.varint().map_err(|_| LongErr::Stop)?).map_err(|_| LongErr::Stop)?;
        let pn_offset = pos + r.pos();
        let pkt_end = pn_offset.checked_add(payload_len).ok_or(LongErr::Stop)?;
        if pkt_end > slice.len() {
            return Err(LongErr::Stop);
        }
        let pkt = &mut slice[..pkt_end];

        let space = match pkt_type {
            0 => Space::Initial,
            2 => Space::Handshake,
            _ => return Err(LongErr::Skip(pkt_end)), // 0-RTT ignored
        };
        if self.rec.is_discarded(space) {
            return Err(LongErr::Skip(pkt_end));
        }

        // First Initial packet on the server derives Initial keys from the client's DCID.
        let first_server_initial = space == Space::Initial && self.role == Role::Server && self.initial_rx.is_none();
        let (pn, range) = if first_server_initial {
            if dgram_len < MIN_INITIAL_UDP || dcid.len() < 8 {
                return Err(LongErr::Skip(pkt_end)); // RFC 9000 §14.1, §7.2
            }
            let (c_in, s_in) = protect::initial_secrets(dcid.as_slice());
            let c_key = PacketKey::from_secret(&c_in).map_err(|_| LongErr::Stop)?;
            let res = match c_key.unprotect(pkt, pn_offset, None) {
                Ok(v) => v,
                Err(Unprotect::ReservedBits) => {
                    self.abort_transport(ERR_PROTOCOL_VIOLATION, 0, b"reserved bits");
                    return Err(LongErr::Stop);
                }
                Err(_) => return Err(LongErr::Skip(pkt_end)),
            };
            let s_key = PacketKey::from_secret(&s_in).map_err(|_| LongErr::Stop)?;
            self.client_initial_dcid = dcid;
            self.tx_cid = scid;
            self.peer_initial_scid = Some(scid);
            self.peer_cids.clear();
            self.peer_cids.push((0, scid));
            self.initial_rx = Some(c_key);
            self.initial_tx = Some(s_key);
            self.local_tp.original_destination_connection_id = Some(dcid);
            self.local_tp.initial_source_connection_id = Some(self.local_cid);
            if let Some(h) = &mut self.handshake {
                h.tls.set_local_tp(self.local_tp.clone());
            }
            res
        } else {
            // Check destination CID matches ours (or original client DCID on server Initial retries).
            let cid_ok = dcid == self.local_cid
                || (space == Space::Initial && self.role == Role::Server && dcid == self.client_initial_dcid);
            if !cid_ok {
                return Err(LongErr::Skip(pkt_end));
            }
            let key = match space {
                Space::Initial => self.initial_rx.as_ref(),
                Space::Handshake => self.hs_rx.as_ref(),
                Space::App => None,
            };
            let Some(key) = key else {
                return Err(LongErr::Skip(pkt_end));
            };
            match key.unprotect(pkt, pn_offset, self.spaces[space as usize].largest_rx) {
                Ok(v) => v,
                Err(Unprotect::ReservedBits) => {
                    self.abort_transport(ERR_PROTOCOL_VIOLATION, 0, b"reserved bits");
                    return Err(LongErr::Stop);
                }
                Err(_) => return Err(LongErr::Skip(pkt_end)),
            }
        };

        // Client adopts the server's SCID on the first valid Server Initial (RFC 9000 §7.2).
        if space == Space::Initial && self.role == Role::Client && self.peer_initial_scid.is_none() {
            self.peer_initial_scid = Some(scid);
            self.tx_cid = scid;
            self.peer_cids.clear();
            self.peer_cids.push((0, scid));
        }

        // Server validates client address and discards Initial keys on first valid Handshake packet
        // (RFC 9000 §8.1, RFC 9001 §4.9.1).
        if space == Space::Handshake && self.role == Role::Server {
            self.addr_validated = true;
            self.discard_initial();
        }

        self.process_frames(space, now, pn, &pkt[range])
            .map_err(|_| LongErr::Stop)?;
        Ok(pkt_end)
    }

    fn recv_short_header(&mut self, now: u64, pkt: &mut [u8]) -> Result<(), Malformed> {
        let cid_len = self.local_cid.len();
        if pkt.len() < 1 + cid_len + 4 + TAG_LEN
            || pkt[0] & 0xc0 != 0x40
            || &pkt[1..1 + cid_len] != self.local_cid.as_slice()
        {
            return Err(Malformed);
        }
        let pto = self.rec.pto_period();
        let largest_rx = self.spaces[Space::App as usize].largest_rx;
        let confirmed = self.rec.handshake_confirmed;
        let keys = self.app_keys.as_mut().ok_or(Malformed)?;
        let (pn, range) = match keys.unprotect(pkt, 1 + cid_len, largest_rx, confirmed, now, pto) {
            Ok(v) => v,
            Err(Unprotect::ReservedBits) => {
                self.abort_transport(ERR_PROTOCOL_VIOLATION, 0, b"reserved bits");
                return Err(Malformed);
            }
            Err(_) => {
                if keys.aead_limit_exceeded() {
                    self.abort_transport(ERR_AEAD_LIMIT_REACHED, 0, b"aead integrity limit");
                }
                return Err(Malformed);
            }
        };
        if self.role == Role::Server {
            self.addr_validated = true;
        }
        self.process_frames(Space::App, now, pn, &pkt[range])
    }

    fn process_frames(&mut self, space: Space, now: u64, pn: u64, payload: &[u8]) -> Result<(), Malformed> {
        let sidx = space as usize;
        if pn < self.spaces[sidx].rx_floor || self.spaces[sidx].rx_pns.contains(pn) {
            return Ok(()); // duplicate packet, or too old to tell (counted as one)
        }
        if payload.is_empty() {
            // RFC 9000 §12.4: a packet MUST contain at least one frame.
            self.abort_transport(ERR_PROTOCOL_VIOLATION, 0, b"empty packet");
            return Err(Malformed);
        }
        self.stats.packets_received += 1;
        let mut eliciting = false;
        let mut urgent = space != Space::App;
        let mut crypto_arrived = false;
        let mut probing = true;
        let mut r = Reader::new(payload);
        while !r.is_empty() {
            let f = match frame::parse(&mut r) {
                Ok(f) => f,
                Err(Malformed) => {
                    self.abort_transport(ERR_FRAME_ENCODING, 0, b"malformed frame");
                    return Err(Malformed);
                }
            };
            if space != Space::App && !f.allowed_in_initial_or_handshake() {
                self.abort_transport(ERR_PROTOCOL_VIOLATION, 0, b"frame not allowed in space");
                return Err(Malformed);
            }
            eliciting |= f.is_ack_eliciting();
            probing &= matches!(
                f,
                Frame::Padding | Frame::PathChallenge(_) | Frame::PathResponse(_) | Frame::NewConnectionId { .. }
            );
            match f {
                Frame::Padding | Frame::Ping => {}
                Frame::Ack(a) => {
                    let delay = a.delay.saturating_mul(1u64 << self.peer_ack_delay_exponent.min(20));
                    let mut ev = Ev {
                        spaces: &mut self.spaces,
                        streams: &mut self.streams,
                        stats: &mut self.stats,
                        send_handshake_done: &mut self.send_handshake_done,
                        handshake_done_acked: &mut self.handshake_done_acked,
                        local_max_data: self.local_max_data,
                        acked_max_data: &mut self.acked_max_data,
                        send_max_data: &mut self.send_max_data,
                        mtu_outcome: &mut self.mtu.outcome,
                        mtu_pn: self.mtu.pn,
                        mtu_watch: (self.mtu.state == MtuState::Validated).then_some(self.base_max_packet),
                        mtu_confirmed_ok: self.mtu.confirmed_ok,
                        mtu_batch: MtuWatchBatch::default(),
                    };
                    if self.rec.on_ack(space, now, &a, delay, &mut ev).is_err() {
                        self.abort_transport(ERR_PROTOCOL_VIOLATION, frame::ACK, b"bad ack");
                        return Err(Malformed);
                    }
                    let batch = ev.mtu_batch;
                    self.apply_mtu_outcome(now, batch);
                }
                Frame::Crypto { offset, data } => {
                    // Cap CRYPTO reassembly at 64 KiB per space (INV-6).
                    if self.spaces[sidx]
                        .crypto_recv
                        .insert_checked(offset, data, false, 64 * 1024)
                        .is_err()
                    {
                        self.abort_transport(ERR_PROTOCOL_VIOLATION, frame::CRYPTO, b"crypto overflow");
                        return Err(Malformed);
                    }
                    crypto_arrived = true;
                }
                Frame::NewToken(_) => {
                    if self.role == Role::Server {
                        self.abort_transport(ERR_PROTOCOL_VIOLATION, frame::NEW_TOKEN, b"client sent new_token");
                        return Err(Malformed);
                    }
                }
                Frame::Stream { id, offset, data, fin } => {
                    if let Err(err_code) = self.on_stream_frame(id, offset, data, fin) {
                        self.abort_transport(err_code, frame::STREAM, b"stream error");
                        return Err(Malformed);
                    }
                    if self
                        .streams
                        .iter()
                        .find(|s| s.id == id)
                        .is_some_and(|s| s.priority == StreamPriority::Control)
                    {
                        urgent = true;
                    }
                }
                Frame::ResetStream { id, final_size, .. } => {
                    if let Err(err_code) = self.on_reset_stream(id, final_size) {
                        self.abort_transport(err_code, frame::RESET_STREAM, b"reset_stream error");
                        return Err(Malformed);
                    }
                }
                Frame::StopSending { id, .. } => {
                    if let Some(s) = self.streams.iter_mut().find(|s| s.id == id) {
                        s.send.stop();
                    }
                }
                Frame::MaxData(max) => {
                    self.peer_max_data = self.peer_max_data.max(max);
                }
                Frame::MaxStreamData { id, max } => {
                    if let Some(s) = self.streams.iter_mut().find(|s| s.id == id) {
                        s.send_max = s.send_max.max(max);
                    }
                }
                Frame::MaxStreams { bidi, max } => {
                    if bidi {
                        self.peer_max_streams_bidi = self.peer_max_streams_bidi.max(max);
                    } else {
                        self.peer_max_streams_uni = self.peer_max_streams_uni.max(max);
                    }
                }
                Frame::DataBlocked(_) | Frame::StreamDataBlocked { .. } | Frame::StreamsBlocked { .. } => {}
                Frame::NewConnectionId {
                    seq,
                    retire_prior_to,
                    cid,
                    ..
                } => {
                    self.on_new_connection_id(seq, retire_prior_to, cid)?;
                }
                Frame::RetireConnectionId(_) => {}
                Frame::PathChallenge(data) => {
                    self.path_response = Some(data);
                    urgent = true;
                }
                Frame::PathResponse(_) => {}
                Frame::HandshakeDone => {
                    if self.role == Role::Server {
                        self.abort_transport(ERR_PROTOCOL_VIOLATION, frame::HANDSHAKE_DONE, b"client sent done");
                        return Err(Malformed);
                    }
                    if !self.rec.handshake_confirmed {
                        self.rec.handshake_confirmed = true;
                        self.discard_handshake();
                    }
                }
                Frame::Datagram(d) => {
                    self.stats.datagrams_received += 1;
                    self.dg_in.push(now, d);
                }
                Frame::ConnectionClose { app, error, reason, .. } => {
                    self.closed = true;
                    if self.close_reason.is_none() {
                        self.close_reason = Some(CloseReason::Peer {
                            app,
                            error,
                            reason: String::from_utf8_lossy(reason).into_owned(),
                        });
                    }
                }
            }
        }

        // Update received packet numbers and ACK scheduling (only if space wasn't just discarded).
        if !self.rec.is_discarded(space) {
            let sp = &mut self.spaces[sidx];
            let in_order = sp.largest_rx.is_none_or(|l| pn == l + 1);
            sp.rx_pns.insert(pn, pn + 1);
            if sp.rx_pns.len() > ACK_RANGES {
                sp.rx_pns.keep_highest(ACK_RANGES);
                if let Some((lo, _)) = sp.rx_pns.first() {
                    sp.rx_floor = sp.rx_floor.max(lo);
                }
            }
            if sp.largest_rx.is_none_or(|l| pn > l) {
                sp.largest_rx = Some(pn);
                sp.largest_rx_time = now;
                if space == Space::App && !probing {
                    self.recv_may_migrate = true;
                }
            }
            if eliciting {
                sp.ack_pending += 1;
                if urgent || !in_order || sp.ack_pending >= ACK_EVERY {
                    sp.ack_now = true;
                } else if sp.ack_deadline.is_none() {
                    sp.ack_deadline = Some(now + ACK_DELAY_US);
                }
            }
            // Post-blackout liveness probe: an authentic 1-RTT packet arriving while we are in
            // PTO backoff with unacked data in flight proves the path is live again. Arm one
            // probe (rate-limited to once per PTO period) instead of replying with only a pure
            // ACK and waiting out a backed-off PTO timer.
            if space == Space::App
                && self.rec.handshake_confirmed
                && self.rec.pto_count > 0
                && self.rec.has_ack_eliciting_in_flight(Space::App)
                && sp.probes == 0
                && self
                    .last_liveness_probe_us
                    .is_none_or(|t| now.saturating_sub(t) >= self.rec.pto_period())
            {
                self.last_liveness_probe_us = Some(now);
                sp.probes = 1;
            }
        }

        if crypto_arrived {
            self.drive_tls(space);
        }
        Ok(())
    }

    fn on_stream_frame(&mut self, id: u64, offset: u64, data: &[u8], fin: bool) -> Result<(), u64> {
        let local = is_locally_initiated(self.role, id);
        if local && !is_bidi(id) {
            return Err(ERR_STREAM_STATE); // peer cannot write to our unidirectional stream
        }
        if !local {
            let seq = id >> 2;
            let limit = if is_bidi(id) {
                self.local_max_streams_bidi
            } else {
                self.local_max_streams_uni
            };
            if seq >= limit {
                return Err(ERR_STREAM_LIMIT);
            }
        }
        // First bidirectional stream (0 or 1) gets Control priority by default.
        let default_prio = if id <= 1 {
            StreamPriority::Control
        } else {
            StreamPriority::Normal
        };
        let i = self.ensure_stream(id, default_prio);
        let recv_max = self.streams[i].recv_max;
        let end = offset.checked_add(data.len() as u64).ok_or(ERR_FLOW_CONTROL)?;
        let pre_delta = end.saturating_sub(self.streams[i].recv.max_recv_offset());
        if self.data_recvd.saturating_add(pre_delta) > self.local_max_data {
            return Err(ERR_FLOW_CONTROL);
        }
        let (_, delta) = self.streams[i]
            .recv
            .insert_checked(offset, data, fin, recv_max)
            .map_err(|e| match e {
                StreamError::FlowControl => ERR_FLOW_CONTROL,
                StreamError::FinalSize => ERR_FINAL_SIZE,
            })?;
        self.data_recvd = self.data_recvd.saturating_add(delta);
        Ok(())
    }

    fn on_reset_stream(&mut self, id: u64, final_size: u64) -> Result<(), u64> {
        let local = is_locally_initiated(self.role, id);
        if local && !is_bidi(id) {
            return Err(ERR_STREAM_STATE);
        }
        if !local {
            let seq = id >> 2;
            let limit = if is_bidi(id) {
                self.local_max_streams_bidi
            } else {
                self.local_max_streams_uni
            };
            if seq >= limit {
                return Err(ERR_STREAM_LIMIT);
            }
        }
        let default_prio = if id <= 1 {
            StreamPriority::Control
        } else {
            StreamPriority::Normal
        };
        let i = self.ensure_stream(id, default_prio);
        let recv_max = self.streams[i].recv_max;
        let pre_delta = final_size.saturating_sub(self.streams[i].recv.max_recv_offset());
        if self.data_recvd.saturating_add(pre_delta) > self.local_max_data {
            return Err(ERR_FLOW_CONTROL);
        }
        let was_reset = self.streams[i].recv.was_reset();
        let prev_read = self.streams[i].recv.read_offset();
        let delta = self.streams[i]
            .recv
            .on_reset(final_size, recv_max)
            .map_err(|e| match e {
                StreamError::FlowControl => ERR_FLOW_CONTROL,
                StreamError::FinalSize => ERR_FINAL_SIZE,
            })?;
        self.data_recvd = self.data_recvd.saturating_add(delta);
        if !was_reset {
            let discarded = final_size.saturating_sub(prev_read);
            self.data_consumed = self.data_consumed.saturating_add(discarded);
            if self.local_data_window > 0
                && self.local_max_data.saturating_sub(self.data_consumed) < self.local_data_window / 2
            {
                self.local_max_data = self.data_consumed.saturating_add(self.local_data_window);
                self.send_max_data = true;
            }
        }
        Ok(())
    }

    fn on_new_connection_id(&mut self, seq: u64, retire_prior_to: u64, cid: &[u8]) -> Result<(), Malformed> {
        let Some(c) = Cid::from_slice(cid) else {
            self.abort_transport(ERR_FRAME_ENCODING, frame::NEW_CONNECTION_ID, b"bad cid");
            return Err(Malformed);
        };
        // Retire CIDs older than `retire_prior_to`.
        let mut i = 0;
        while i < self.peer_cids.len() {
            if self.peer_cids[i].0 < retire_prior_to {
                let (old_seq, _) = self.peer_cids.remove(i);
                if !self.retire_cids.contains(&old_seq) {
                    self.retire_cids.push(old_seq);
                }
            } else {
                i += 1;
            }
        }
        if seq >= retire_prior_to && !self.peer_cids.iter().any(|(s, _)| *s == seq) {
            let limit = self.local_tp.active_connection_id_limit.max(8) as usize;
            if self.peer_cids.len() >= limit {
                self.abort_transport(ERR_CONNECTION_ID_LIMIT, frame::NEW_CONNECTION_ID, b"too many cids");
                return Err(Malformed);
            }
            self.peer_cids.push((seq, c));
        }
        // If our active TX CID was retired, switch to an available unretired peer CID.
        if self.active_peer_cid_seq < retire_prior_to
            && let Some(&(new_seq, new_cid)) = self.peer_cids.first()
        {
            self.active_peer_cid_seq = new_seq;
            self.tx_cid = new_cid;
        }
        Ok(())
    }

    fn drive_tls(&mut self, space: Space) {
        let level = match space {
            Space::Initial => Level::Initial,
            Space::Handshake => Level::Handshake,
            Space::App => Level::App,
        };
        let readable = self.spaces[space as usize].crypto_recv.readable().to_vec();
        if readable.is_empty() {
            return;
        }
        self.spaces[space as usize].crypto_recv.consume(readable.len());

        let result: Result<(), TlsError> = {
            let Some(h) = &mut self.handshake else { return };
            let mut dummy_crypto = InertCrypto;
            let crypto: &mut dyn Crypto = match h.crypto.as_deref_mut() {
                Some(c) => c,
                None => &mut dummy_crypto,
            };
            let mut allow = |_: &PeerCert, _: &[u8]| false;
            let verify: &mut dyn FnMut(&PeerCert, &[u8]) -> bool = match h.verify_peer.as_deref_mut() {
                Some(v) => v,
                None => &mut allow,
            };
            h.tls.read(level, &readable, crypto, verify)
        };

        if let Err(err) = result {
            self.abort_transport(err.quic_error_code(), frame::CRYPTO, b"tls error");
            return;
        }

        // Drain any CRYPTO data TLS wants to send and install newly derived keys.
        let (init_tx, hs_tx_data, hs_sec, ap_sec, peer_tp, complete) = {
            let Some(h) = &mut self.handshake else { return };
            (
                h.tls.take_tx(Level::Initial),
                h.tls.take_tx(Level::Handshake),
                h.tls.take_handshake_secrets(),
                h.tls.take_app_secrets(),
                if !self.peer_tp_applied {
                    h.tls.peer_tp().cloned()
                } else {
                    None
                },
                h.tls.is_complete(),
            )
        };

        if !init_tx.is_empty() && !self.rec.is_discarded(Space::Initial) {
            self.spaces[Space::Initial as usize].crypto_send.write(&init_tx);
        }
        if let Some(sec) = hs_sec {
            let (tx_s, rx_s) = match self.role {
                Role::Client => (&sec.client, &sec.server),
                Role::Server => (&sec.server, &sec.client),
            };
            match (PacketKey::from_secret(tx_s), PacketKey::from_secret(rx_s)) {
                (Ok(tx), Ok(rx)) => {
                    self.hs_tx = Some(tx);
                    self.hs_rx = Some(rx);
                }
                _ => {
                    self.abort_transport(ERR_INTERNAL, 0, b"no aes hardware");
                    return;
                }
            }
        }
        if !hs_tx_data.is_empty() && !self.rec.is_discarded(Space::Handshake) {
            self.spaces[Space::Handshake as usize].crypto_send.write(&hs_tx_data);
        }
        if let Some(tp) = peer_tp
            && !self.apply_peer_transport_params(tp)
        {
            return;
        }
        if let Some(sec) = ap_sec {
            let (tx_s, rx_s) = match self.role {
                Role::Client => (&sec.client, &sec.server),
                Role::Server => (&sec.server, &sec.client),
            };
            match AppKeys::from_secrets(tx_s, rx_s) {
                Ok(keys) => self.app_keys = Some(keys),
                Err(_) => {
                    self.abort_transport(ERR_INTERNAL, 0, b"no aes hardware");
                    return;
                }
            }
        }
        if complete && !self.established {
            self.established = true;
            if let Some(h) = &mut self.handshake {
                // Handshake asymmetric crypto and peer verify callback are no longer needed.
                h.crypto = None;
                h.verify_peer = None;
            }
            if self.role == Role::Server {
                // RFC 9001 §4.1.2 & §4.9.2: server handshake is confirmed upon verifying client
                // Finished; queue HANDSHAKE_DONE and discard Handshake keys.
                self.rec.handshake_confirmed = true;
                self.send_handshake_done = true;
                self.discard_initial();
                self.discard_handshake();
            }
        }
    }

    fn apply_peer_transport_params(&mut self, tp: TransportParams) -> bool {
        // RFC 9000 §7.3: authenticate connection IDs carried in transport parameters.
        if tp.initial_source_connection_id != self.peer_initial_scid {
            self.abort_transport(ERR_TRANSPORT_PARAM, frame::CRYPTO, b"initial_scid mismatch");
            return false;
        }
        if self.role == Role::Client {
            if tp.original_destination_connection_id != Some(self.client_initial_dcid) {
                self.abort_transport(ERR_TRANSPORT_PARAM, frame::CRYPTO, b"original_dcid mismatch");
                return false;
            }
            if tp.retry_source_connection_id.is_some() {
                self.abort_transport(ERR_TRANSPORT_PARAM, frame::CRYPTO, b"unexpected retry_scid");
                return false;
            }
        }
        self.peer_max_udp = (tp.max_udp_payload_size as usize).max(MIN_INITIAL_UDP);
        self.peer_max_datagram_frame = tp.max_datagram_frame_size as usize;
        self.peer_ack_delay_exponent = tp.ack_delay_exponent as u32;
        self.rec.max_ack_delay = tp.max_ack_delay.saturating_mul(1000);
        self.peer_max_data = tp.initial_max_data;
        self.peer_max_streams_bidi = tp.initial_max_streams_bidi;
        self.peer_max_streams_uni = tp.initial_max_streams_uni;
        self.peer_tp = Some(tp);
        self.peer_tp_applied = true;
        for s in &mut self.streams {
            let init_max = if !is_bidi(s.id) {
                self.peer_tp.as_ref().unwrap().initial_max_stream_data_uni
            } else if is_locally_initiated(self.role, s.id) {
                self.peer_tp.as_ref().unwrap().initial_max_stream_data_bidi_remote
            } else {
                self.peer_tp.as_ref().unwrap().initial_max_stream_data_bidi_local
            };
            s.send_max = init_max;
        }
        true
    }

    fn discard_initial(&mut self) {
        if self.rec.is_discarded(Space::Initial) {
            return;
        }
        self.initial_tx = None;
        self.initial_rx = None;
        self.spaces[Space::Initial as usize].clear_handshake();
        self.rec.discard_space(Space::Initial);
    }

    fn discard_handshake(&mut self) {
        if self.rec.is_discarded(Space::Handshake) {
            return;
        }
        self.hs_tx = None;
        self.hs_rx = None;
        self.spaces[Space::Handshake as usize].clear_handshake();
        self.rec.discard_space(Space::Handshake);
    }

    // MARK: timers

    fn idle_deadline(&self) -> Option<u64> {
        let last = self.last_activity?;
        let local = self.local_tp.max_idle_timeout.saturating_mul(1000);
        let peer = self
            .peer_tp
            .as_ref()
            .map_or(0, |tp| tp.max_idle_timeout.saturating_mul(1000));
        let base = match (local, peer) {
            (0, 0) => return None,
            (0, p) => p,
            (l, 0) => l,
            (l, p) => l.min(p),
        };
        let dur = base.max(self.rec.pto_period().saturating_mul(3));
        Some(last.saturating_add(dur))
    }

    pub fn timeout(&self) -> Option<u64> {
        if self.closed {
            return None;
        }
        // A datagram the pacer holds (the window has room, the bucket is empty) has no drop
        // deadline; the pacer's release, which `release_at` has armed, wakes it instead.
        let pacer_holds = self.pacer.enabled
            && !self.pacer.ready()
            && self.rec.room() > reserve(self.max_packet, self.rec.cc.window());
        let dg = if pacer_holds {
            None
        } else {
            self.dg_out.front().map(|(_, t)| t + self.dg_max_wait_us)
        };
        let rec_t = self.rec.timeout(self.role == Role::Client, self.hs_tx.is_some());
        let key_discard = self.app_keys.as_ref().and_then(|k| k.prev_discard_at());
        [
            rec_t,
            self.spaces[Space::App as usize].ack_deadline,
            dg,
            key_discard,
            self.idle_deadline(),
            self.pace_release_at(),
            self.mtu_deadline(),
        ]
        .into_iter()
        .flatten()
        .min()
    }

    /// When `poll_transmit` has path-MTU work even on a quiet connection: a black hole's re-probe
    /// (`mtu_reprobe`), or the moment a probe in flight counts as failed. (Without it, a probe
    /// lost with nothing sent after it would wait on unrelated traffic to be found failed.)
    fn mtu_deadline(&self) -> Option<u64> {
        if self.closing.is_some() || !self.established {
            return None;
        }
        let probe = (self.mtu.state == MtuState::Probing && self.mtu.pn.is_some())
            .then(|| self.mtu.sent_at + MTU_PROBE_TIMEOUT_US.max(3 * self.rec.pto_period()) + 1);
        [self.mtu_reprobe.map(|(t, _)| t), probe].into_iter().flatten().min()
    }

    pub fn on_timeout(&mut self, now: u64) {
        if self.closed {
            return;
        }
        if self.idle_deadline().is_some_and(|t| t <= now) {
            self.closed = true;
            if self.close_reason.is_none() {
                self.close_reason = Some(CloseReason::IdleTimeout);
            }
            return;
        }
        if let Some(keys) = &mut self.app_keys {
            keys.on_timeout(now);
        }
        if self.pace_release_at().is_some_and(|t| t <= now) {
            self.pace_update(now);
        }
        let app_sp = &mut self.spaces[Space::App as usize];
        if app_sp.ack_deadline.is_some_and(|t| t <= now) {
            app_sp.ack_now = true;
            app_sp.ack_deadline = None;
        }
        let is_client = self.role == Role::Client;
        let has_hs = self.hs_tx.is_some();
        if self.rec.timeout(is_client, has_hs).is_some_and(|t| t <= now) {
            let mut ev = Ev {
                spaces: &mut self.spaces,
                streams: &mut self.streams,
                stats: &mut self.stats,
                send_handshake_done: &mut self.send_handshake_done,
                handshake_done_acked: &mut self.handshake_done_acked,
                local_max_data: self.local_max_data,
                acked_max_data: &mut self.acked_max_data,
                send_max_data: &mut self.send_max_data,
                mtu_outcome: &mut self.mtu.outcome,
                mtu_pn: self.mtu.pn,
                mtu_watch: (self.mtu.state == MtuState::Validated).then_some(self.base_max_packet),
                mtu_confirmed_ok: self.mtu.confirmed_ok,
                mtu_batch: MtuWatchBatch::default(),
            };
            let pto_space = self.rec.on_timeout(now, is_client, has_hs, &mut ev);
            let batch = ev.mtu_batch;
            if let Some(space) = pto_space {
                self.stats.ptos += 1;
                self.spaces[space as usize].probes = 2;
                if space == Space::App && self.mtu.state == MtuState::Validated {
                    self.mtu.ptos += 1;
                }
            }
            self.apply_mtu_outcome(now, batch);
        }
    }

    // MARK: sending

    /// Writes the next UDP datagram into `out` (at least `max_packet` long). Returns its length,
    /// or `None` when there's nothing to send now.
    pub fn poll_transmit(&mut self, now: u64, out: &mut [u8]) -> Option<usize> {
        if self.closed {
            return None;
        }
        if self.closing.as_ref().is_some_and(|c| c.sent) {
            return None;
        }
        let max_udp = self.send_packet_size().min(self.peer_max_udp).min(out.len());
        let amp_cap = if self.addr_validated {
            max_udp
        } else {
            let budget = self
                .bytes_rx_unvalidated
                .saturating_mul(3)
                .saturating_sub(self.bytes_tx_unvalidated);
            (budget as usize).min(max_udp)
        };

        // Fast path once handshake is confirmed: skip Initial & Handshake checks cleanly.
        if (!self.rec.is_discarded(Space::Initial) || !self.rec.is_discarded(Space::Handshake))
            && let Some(n) = self.poll_transmit_handshake(now, &mut out[..amp_cap])
        {
            if !self.addr_validated {
                self.bytes_tx_unvalidated = self.bytes_tx_unvalidated.saturating_add(n as u64);
            }
            if self.last_activity.is_none() {
                self.last_activity = Some(now);
            }
            return Some(n);
        }

        self.app_keys.as_ref()?;
        // Only send 1-RTT traffic once established (or closing in App space).
        let closing_app = self.closing.as_ref().is_some_and(|c| !c.sent && c.space == Space::App);
        if !self.established && !closing_app {
            return None;
        }
        if let Some((at, size)) = self.mtu_reprobe
            && now >= at
        {
            self.mtu_reprobe = None;
            if self.mtu.state == MtuState::Base {
                self.probe_mtu(size);
            }
        }
        if self.mtu.state == MtuState::Probing && self.closing.is_none() && self.addr_validated {
            if self.mtu.pn.is_some() {
                let limit = MTU_PROBE_TIMEOUT_US.max(3 * self.rec.pto_period());
                if now.saturating_sub(self.mtu.sent_at) > limit {
                    self.mtu.state = MtuState::Failed;
                    self.mtu.pn = None;
                }
            } else if let Some(n) = self.poll_transmit_mtu_probe(now, out) {
                if self.last_activity.is_none() {
                    self.last_activity = Some(now);
                }
                return Some(n);
            }
        }
        let n = self.poll_transmit_app(now, &mut out[..amp_cap])?;
        if !self.addr_validated {
            self.bytes_tx_unvalidated = self.bytes_tx_unvalidated.saturating_add(n as u64);
        }
        if self.last_activity.is_none() {
            self.last_activity = Some(now);
        }
        Some(n)
    }

    fn space_wants_send(&self, space: Space) -> bool {
        if self.rec.is_discarded(space) {
            return false;
        }
        let has_key = match space {
            Space::Initial => self.initial_tx.is_some(),
            Space::Handshake => self.hs_tx.is_some(),
            Space::App => self.app_keys.is_some(),
        };
        if !has_key {
            return false;
        }
        if self.closing.as_ref().is_some_and(|c| !c.sent && c.space == space) {
            return true;
        }
        if self.closing.is_some() {
            return false;
        }
        let sp = &self.spaces[space as usize];
        sp.crypto_send.has_data() || (sp.ack_pending > 0 && sp.ack_now) || sp.probes > 0
    }

    /// Coalesces Initial and Handshake packets into one UDP datagram when possible, enforcing
    /// RFC 9000 §14.1's 1200-byte minimum datagram size whenever an Initial packet is included.
    fn poll_transmit_handshake(&mut self, now: u64, out: &mut [u8]) -> Option<usize> {
        // RFC 9001 §4.9.1: once the client has Handshake data to send (e.g. Finished), it sends
        // Handshake and discards Initial keys rather than sending further Initial packets.
        let client_switching_to_hs = self.role == Role::Client
            && self.hs_tx.is_some()
            && self.spaces[Space::Handshake as usize].crypto_send.has_data()
            && !self.closing.as_ref().is_some_and(|c| c.space == Space::Initial);

        let want_init = !client_switching_to_hs && self.space_wants_send(Space::Initial);
        let want_hs = self.space_wants_send(Space::Handshake);
        if !want_init && !want_hs {
            return None;
        }

        let mut written = 0usize;
        let mut included_init_pad = false;

        if want_init {
            // If Initial is ack-eliciting (or client Initial), the UDP datagram must reach 1200 B.
            // If Handshake will be coalesced right after Initial, let Handshake carry the padding
            // so we don't needlessly fill the datagram before Handshake fits!
            let pad_init_to = if want_hs { 0 } else { MIN_INITIAL_UDP };
            if pad_init_to > out.len() {
                return None; // amplification-blocked until client sends more
            }
            if let Some((n, eliciting)) = self.write_long_packet(Space::Initial, now, out, pad_init_to) {
                written += n;
                included_init_pad = self.role == Role::Client || eliciting;
            }
        }

        if want_hs {
            let min_hs = if included_init_pad && written < MIN_INITIAL_UDP {
                MIN_INITIAL_UDP - written
            } else {
                0
            };
            if out.len().saturating_sub(written) >= min_hs.max(64)
                && let Some((n, _)) = self.write_long_packet(Space::Handshake, now, &mut out[written..], min_hs)
            {
                written += n;
                if self.role == Role::Client {
                    // RFC 9001 §4.9.1: client discards Initial keys when first sending Handshake.
                    self.discard_initial();
                }
            }
        }

        // Edge case: Initial + Handshake wanted coalescing, Handshake didn't fit after Initial,
        // and Initial wasn't padded yet. Re-try Initial padded on its own next time? No: we only
        // skip Initial padding when `want_hs` AND `out.len() >= MIN_INITIAL_UDP` — if Handshake
        // always fits in remaining space (Initial is ~170 B, leaving > 1000 B!), Handshake always
        // writes and pads up to MIN_INITIAL_UDP! Just in case Initial was huge (> 1136 B), pad
        // Initial directly if it left < 64 B (handled below by `want_hs` still writing >= 64 B).
        if written > 0 { Some(written) } else { None }
    }

    fn write_long_packet(
        &mut self,
        space: Space,
        now: u64,
        out: &mut [u8],
        min_packet_len: usize,
    ) -> Option<(usize, bool)> {
        let sidx = space as usize;
        let probe = self.spaces[sidx].probes > 0;
        if probe
            && !self.spaces[sidx].crypto_send.has_data()
            && let Some(old) = self.rec.oldest_in_flight(space).copied()
        {
            for c in old.chunks() {
                if c.stream == STREAM_CRYPTO {
                    self.spaces[sidx].crypto_send.on_lost(c.offset, c.len as u64, false);
                }
            }
        }

        let pn = self.rec.next_pn(space);
        let first_byte = match space {
            Space::Initial => 0xc0 | (PN_LEN as u8 - 1),
            Space::Handshake => 0xe0 | (PN_LEN as u8 - 1),
            Space::App => unreachable!(),
        };
        // Header: 1 + 4 (ver) + 1 + dcid + 1 + scid + [1 token len] + 2 (length varint) + 4 (pn).
        let dcid = self.tx_cid;
        let scid = self.local_cid;
        let hdr_before_len = 1 + 4 + 1 + dcid.len() + 1 + scid.len() + if space == Space::Initial { 1 } else { 0 };
        let pn_offset = hdr_before_len + 2;
        let hdr_end = pn_offset + PN_LEN;
        if out.len() < hdr_end + TAG_LEN + 4 {
            return None;
        }
        out[0] = first_byte;
        out[1..5].copy_from_slice(&1u32.to_be_bytes());
        let mut p = 5;
        out[p] = dcid.len() as u8;
        p += 1;
        out[p..p + dcid.len()].copy_from_slice(dcid.as_slice());
        p += dcid.len();
        out[p] = scid.len() as u8;
        p += 1;
        out[p..p + scid.len()].copy_from_slice(scid.as_slice());
        p += scid.len();
        if space == Space::Initial {
            out[p] = 0; // empty token
            p += 1;
        }
        let len_offset = p;
        out[len_offset..len_offset + 2].copy_from_slice(&[0x40, 0x00]); // patched below
        out[pn_offset..hdr_end].copy_from_slice(&(pn as u32).to_be_bytes());

        let out_len = out.len();
        let limit = out_len - TAG_LEN;
        let mut w = Writer::new(&mut out[..limit], hdr_end);
        let mut sent = SentPacket::new(pn, now, 0, false);

        // CONNECTION_CLOSE takes precedence if aborting in this space.
        if let Some(cf) = &mut self.closing {
            if !cf.sent && cf.space == space {
                let need = frame::connection_close_len(cf.app, cf.error, cf.frame_type, &cf.reason);
                if w.left() >= need {
                    frame::write_connection_close(&mut w, cf.app, cf.error, cf.frame_type, &cf.reason);
                    cf.sent = true;
                    // Pad if needed for client Initial.
                    let cur_total = w.pos + TAG_LEN;
                    if cur_total < min_packet_len && min_packet_len <= out_len {
                        w.pad_zeros(min_packet_len - cur_total);
                    }
                    let payload = w.pos - hdr_end;
                    let wire_len = PN_LEN + payload + TAG_LEN;
                    out[len_offset..len_offset + 2].copy_from_slice(&(0x4000u16 | wire_len as u16).to_be_bytes());
                    let key = match space {
                        Space::Initial => self.initial_tx.as_ref().unwrap(),
                        Space::Handshake => self.hs_tx.as_ref().unwrap(),
                        Space::App => unreachable!(),
                    };
                    let n = key.protect(out, pn_offset, PN_LEN, pn, payload);
                    self.rec.on_sent(space, sent);
                    self.stats.packets_sent += 1;
                    return Some((n, false));
                }
            }
            return None;
        }

        let mut wrote_ack = false;
        if self.spaces[sidx].ack_pending > 0 && self.spaces[sidx].ack_now {
            self.write_ack(space, now, &mut w);
            wrote_ack = true;
        }

        while (sent.n_chunks as usize) < MAX_CHUNKS {
            let left = w.left();
            let overhead = frame::crypto_header_len(u32::MAX as u64, 0) + 2;
            if left <= overhead + 1 {
                break;
            }
            let Some((offset, data, _)) = self.spaces[sidx].crypto_send.next_chunk(left - overhead) else {
                break;
            };
            frame::write_crypto(&mut w, offset, data);
            sent.chunks[sent.n_chunks as usize] = Chunk {
                stream: STREAM_CRYPTO,
                offset,
                len: data.len() as u32,
                fin: false,
            };
            sent.n_chunks += 1;
            sent.ack_eliciting = true;
        }

        if probe && !sent.ack_eliciting {
            w.varint(frame::PING);
            sent.ack_eliciting = true;
        }

        if !sent.ack_eliciting && !wrote_ack {
            return None;
        }

        // Pad to `min_packet_len` when required (RFC 9000 §14.1: 1200 B for client Initial /
        // ack-eliciting server Initial).
        let need_pad = space == Space::Initial && (self.role == Role::Client || sent.ack_eliciting)
            || (space == Space::Handshake && min_packet_len > 0);
        if need_pad {
            let cur_total = w.pos + TAG_LEN;
            if cur_total < min_packet_len && min_packet_len <= out_len {
                w.pad_zeros(min_packet_len - cur_total);
            }
        }

        let payload = w.pos - hdr_end;
        let wire_len = PN_LEN + payload + TAG_LEN;
        debug_assert!(wire_len < 16_384);
        out[len_offset..len_offset + 2].copy_from_slice(&(0x4000u16 | wire_len as u16).to_be_bytes());
        let key = match space {
            Space::Initial => self.initial_tx.as_ref().unwrap(),
            Space::Handshake => self.hs_tx.as_ref().unwrap(),
            Space::App => unreachable!(),
        };
        let n = key.protect(out, pn_offset, PN_LEN, pn, payload);
        let eliciting = sent.ack_eliciting;
        if eliciting {
            sent.size = n as u32;
            if probe {
                self.spaces[sidx].probes -= 1;
            }
        }
        self.rec.on_sent(space, sent);
        self.stats.packets_sent += 1;
        Some((n, eliciting))
    }

    fn poll_transmit_app(&mut self, now: u64, out: &mut [u8]) -> Option<usize> {
        let sidx = Space::App as usize;
        // Automatic key update before AES-128-GCM's 2^23 confidentiality limit (RFC 9001 §6.6).
        if let Some(keys) = &mut self.app_keys {
            if keys.aead_limit_exceeded() && self.closing.is_none() {
                self.abort_transport(ERR_AEAD_LIMIT_REACHED, 0, b"aead confidentiality limit");
            } else if keys.should_auto_update(self.rec.handshake_confirmed, self.rec.largest_acked(Space::App)) {
                keys.initiate_update(self.rec.handshake_confirmed, self.rec.largest_acked(Space::App));
            }
        }

        let probe = self.spaces[sidx].probes > 0;
        let has_app_work = self
            .streams
            .iter()
            .any(|s| s.send.has_data() || s.send_max_stream_data || s.send_reset)
            || self.send_max_data
            || self.send_handshake_done;
        if probe {
            if !has_app_work && let Some(old) = self.rec.oldest_in_flight(Space::App).copied() {
                for c in old.chunks() {
                    if let Some(s) = self.streams.iter_mut().find(|s| s.id == c.stream) {
                        s.send.on_lost(c.offset, c.len as u64, c.fin);
                    }
                }
                if old.has_handshake_done && !self.handshake_done_acked {
                    self.send_handshake_done = true;
                }
                if old.max_data_sent > 0 && self.local_max_data > self.acked_max_data {
                    self.send_max_data = true;
                }
                if let Some((id, _)) = old.max_stream_data_sent
                    && let Some(s) = self.streams.iter_mut().find(|s| s.id == id)
                    && s.recv_max > s.acked_recv_max
                {
                    s.send_max_stream_data = true;
                }
                if let Some(id) = old.reset_stream_id
                    && let Some(s) = self.streams.iter_mut().find(|s| s.id == id)
                    && !s.reset_acked
                {
                    s.send_reset = true;
                }
            } else if has_app_work {
                // Continuous control writes (e.g. periodic heartbeats during a blackout) keep
                // `has_app_work` true; still re-queue the oldest unacked Control-stream packet
                // so a PTO/liveness probe fills the head-of-line hole instead of only sending
                // new tail bytes.
                let old_ctrl = self
                    .rec
                    .oldest_in_flight_stream(Space::App, |id| {
                        self.streams
                            .iter()
                            .any(|s| s.id == id && s.priority == StreamPriority::Control)
                    })
                    .copied();
                if let Some(old) = old_ctrl {
                    for c in old.chunks() {
                        if let Some(s) = self
                            .streams
                            .iter_mut()
                            .find(|s| s.id == c.stream && s.priority == StreamPriority::Control)
                        {
                            s.send.on_lost(c.offset, c.len as u64, c.fin);
                        }
                    }
                }
            }
        }

        let cid_len = self.tx_cid.len();
        let hdr_end = 1 + cid_len + PN_LEN;
        if out.len() < hdr_end + TAG_LEN + 4 {
            return None;
        }

        let pn = self.rec.next_pn(Space::App);
        out[0] = 0x40 | (PN_LEN as u8 - 1);
        out[1..1 + cid_len].copy_from_slice(self.tx_cid.as_slice());
        out[1 + cid_len..hdr_end].copy_from_slice(&(pn as u32).to_be_bytes());
        let limit = out.len() - TAG_LEN;
        let mut w = Writer::new(&mut out[..limit], hdr_end);
        let mut sent = SentPacket::new(pn, now, 0, false);

        if let Some(cf) = &mut self.closing {
            if !cf.sent && cf.space == Space::App {
                let need = frame::connection_close_len(cf.app, cf.error, cf.frame_type, &cf.reason);
                if w.left() >= need {
                    frame::write_connection_close(&mut w, cf.app, cf.error, cf.frame_type, &cf.reason);
                    cf.sent = true;
                    let payload = w.pos - hdr_end;
                    let n = self
                        .app_keys
                        .as_mut()
                        .unwrap()
                        .protect(out, 1 + cid_len, PN_LEN, pn, payload);
                    self.rec.on_sent(Space::App, sent);
                    self.stats.packets_sent += 1;
                    return Some(n);
                }
            }
            return None;
        }

        let room = if probe { u64::MAX } else { self.rec.room() };
        let res = reserve(self.max_packet, self.rec.cc.window());
        let mut blocked = false;
        // The pacer (§7.7): datagrams and normal streams wait for tokens; control streams may run
        // a burst ahead; a probe goes regardless. Each debits what it sends.
        self.pace_update(now);
        if self.has_bulk_data()
            && let Some(since) = self.app_idle_since.take()
            && !self.rec.cc.in_startup()
            && now.saturating_sub(since) >= crate::recovery::PACE_BURST_US
        {
            if self.rec.bytes_in_flight == 0 {
                // Pipe completely drained during the idle gap: a prior window/pace block is stale.
                self.blocked_at = None;
            } else if 2 * self.rec.bytes_in_flight < self.rec.cc.window() {
                // Earlier packets are still in flight across the idle gap, so rate samples taken
                // before they're acked would average over the application silence.
                self.rec.on_app_limited();
            }
        }
        let pace_ok = probe || self.pacer.ready();
        let control_ok = probe || self.pacer.control_ready();
        let mut paced = false;

        let sp = &self.spaces[sidx];
        let want_ack = sp.ack_pending > 0 && (sp.ack_now || sp.ack_deadline.is_some_and(|t| t <= now));
        let mut wrote_ack = false;
        if want_ack {
            self.write_ack(Space::App, now, &mut w);
            wrote_ack = true;
        }

        // High-priority QUIC control frames: HANDSHAKE_DONE, PATH_RESPONSE, RETIRE_CID, flow control.
        if self.send_handshake_done && w.left() >= 1 {
            frame::write_handshake_done(&mut w);
            self.send_handshake_done = false;
            sent.has_handshake_done = true;
            sent.ack_eliciting = true;
        }
        if let Some(data) = self.path_response
            && w.left() >= 9
        {
            frame::write_path_response(&mut w, &data);
            self.path_response = None;
            sent.ack_eliciting = true;
        }
        while let Some(&seq) = self.retire_cids.first() {
            if w.left() < 1 + frame::varint_len(seq) {
                break;
            }
            frame::write_retire_cid(&mut w, seq);
            self.retire_cids.remove(0);
            sent.ack_eliciting = true;
        }
        if self.send_max_data && w.left() > frame::varint_len(self.local_max_data) {
            frame::write_max_data(&mut w, self.local_max_data);
            self.send_max_data = false;
            sent.max_data_sent = self.local_max_data;
            sent.ack_eliciting = true;
        }
        for s in &mut self.streams {
            if s.send_max_stream_data {
                let need = 1 + frame::varint_len(s.id) + frame::varint_len(s.recv_max);
                if w.left() >= need {
                    frame::write_max_stream_data(&mut w, s.id, s.recv_max);
                    s.send_max_stream_data = false;
                    sent.max_stream_data_sent = Some((s.id, s.recv_max));
                    sent.ack_eliciting = true;
                    break;
                }
            }
        }
        for s in &mut self.streams {
            if s.send_reset
                && let Some((err, final_size)) = s.reset_params
            {
                let need = 1 + frame::varint_len(s.id) + frame::varint_len(err) + frame::varint_len(final_size);
                if w.left() >= need {
                    frame::write_reset_stream(&mut w, s.id, err, final_size);
                    s.send_reset = false;
                    sent.reset_stream_id = Some(s.id);
                    sent.ack_eliciting = true;
                    break;
                }
            }
        }

        // Control streams first (floor 0): always, and never behind the turns below.
        if room > 0 && control_ok {
            self.pack_streams(StreamPriority::Control, &mut w, &mut sent);
        } else if self.has_stream_data(StreamPriority::Control) {
            blocked |= room == 0;
            paced |= room > 0;
        }
        // Datagrams the stack took (`datagram_room`) keep their window room against streams below
        // control, so none closes the window on them between turns (the window drops a datagram):
        // such a packet has to fit whole above it.
        let packet = limit as u64 + TAG_LEN as u64;
        let held_for_datagrams = |q: usize| if q > 0 { q as u64 + packet } else { 0 };
        // Real-time streams (audio) next: ahead of video and datagrams, borrowing at most one packet
        // from the pacer so control keeps its burst of borrow. They may use half of control's
        // window reserve, never the datagrams' room: with none of it, audio waited out every
        // power-save ACK hold (p95 58 → 85 ms on the measured path); with all of it, an audio
        // backlog after a stall held control back by up to 150 ms (BENCHMARKS, Wave 2).
        let rt_window_ok = probe || room > res / 2 + held_for_datagrams(self.dg_out.queued_bytes);
        if rt_window_ok && (probe || self.pacer.realtime_ready(packet)) {
            self.pack_streams(StreamPriority::RealTime, &mut w, &mut sent);
        } else if self.has_stream_data(StreamPriority::RealTime) {
            blocked |= !rt_window_ok;
            paced |= rt_window_ok;
        }
        // Then normal streams and datagrams (floor `res`). While both have data they take turns, a
        // packet each: on a paced path normal streams would otherwise take every release while a
        // frame drains, and datagrams wait it out (DESIGN §6).
        let window_ok = room > res;
        if self.datagram_turn > 0 && self.normal_run.saturating_add(1) >= self.datagram_turn {
            let (b, p) = self.pack_datagram(now, &mut w, &mut sent, wrote_ack, window_ok, pace_ok);
            (blocked, paced) = (blocked | b, paced | p);
        }
        let normal_window_ok = probe || room > res + held_for_datagrams(self.dg_out.queued_bytes);
        let mut wrote_normal = false;
        if normal_window_ok && pace_ok {
            wrote_normal = self.pack_streams(StreamPriority::Normal, &mut w, &mut sent);
        } else if self.has_stream_data(StreamPriority::Normal) {
            blocked |= !normal_window_ok;
            paced |= normal_window_ok;
        }
        let (b, p) = self.pack_datagram(now, &mut w, &mut sent, wrote_ack, window_ok, pace_ok);
        (blocked, paced) = (blocked | b, paced | p);
        if sent.has_datagram {
            self.normal_run = 0;
        } else if wrote_normal {
            self.normal_run = self.normal_run.saturating_add(1);
        }

        if (probe || self.ping_pending) && !sent.ack_eliciting && w.left() >= 1 {
            w.varint(frame::PING);
            self.ping_pending = false;
            sent.ack_eliciting = true;
        } else if sent.ack_eliciting {
            self.ping_pending = false;
        }

        if paced {
            self.stats.paced += 1;
        }
        // Pacing-limited isn't application-limited (the next packets' rate samples count) once
        // the pacer has been continuously holding data back for at least two burst intervals —
        // not for a short frame burst that drains in a few ms and leaves the send queues empty.
        let pace_limited = paced && !self.pacer.capped();
        let sustained_pace = if pace_limited {
            let since = *self.pace_blocked_since.get_or_insert(now);
            now.saturating_sub(since) >= crate::recovery::PACE_BURST_US * 2
        } else {
            false
        };
        if !sent.ack_eliciting && !wrote_ack {
            if sustained_pace {
                self.blocked_at = Some(now);
            } else if !pace_limited && !self.has_app_data() {
                self.pace_blocked_since = None;
            }
            if !blocked && !pace_limited && !self.has_bulk_data() {
                self.app_idle_since.get_or_insert(now);
            }
            return None;
        }

        let payload = w.pos - hdr_end;
        let n = self
            .app_keys
            .as_mut()
            .unwrap()
            .protect(out, 1 + cid_len, PN_LEN, pn, payload);
        if blocked || sustained_pace {
            self.blocked_at = Some(now);
        }
        if sent.ack_eliciting {
            self.pacer.on_sent(n as u64);
            sent.size = n as u32;
            let in_flight = self.rec.bytes_in_flight + n as u64;
            sent.cwnd_limited = 2 * in_flight >= self.rec.cc.window()
                || self
                    .blocked_at
                    .is_some_and(|t| now.saturating_sub(t) <= self.rec.smoothed_rtt);
            sent.above_base = self.rec.cc.above_base(in_flight);
            if probe {
                self.spaces[sidx].probes -= 1;
            }
        }
        self.rec.on_sent(Space::App, sent);
        if !pace_limited && !self.has_app_data() {
            self.pace_blocked_since = None;
        }
        if !blocked && !pace_limited && !self.has_bulk_data() {
            self.app_idle_since.get_or_insert(now);
        }
        self.stats.packets_sent += 1;
        Some(n)
    }

    fn has_app_data(&self) -> bool {
        self.dg_out.queued_bytes > 0 || self.streams.iter().any(|s| s.send.has_data())
    }

    fn has_bulk_data(&self) -> bool {
        self.dg_out.queued_bytes > 0
            || self
                .streams
                .iter()
                .any(|s| s.priority != StreamPriority::Control && s.send.has_data())
    }

    fn has_stream_data(&self, prio: StreamPriority) -> bool {
        self.streams.iter().any(|s| s.priority == prio && s.send.has_data())
    }

    /// Packs `prio` streams' data into the packet, in stream order, up to `MAX_CHUNKS` pieces.
    /// Whether it packed any.
    fn pack_streams(&mut self, prio: StreamPriority, w: &mut Writer, sent: &mut SentPacket) -> bool {
        let before = sent.n_chunks;
        let n = self.streams.len();
        // Normal streams start after the one that sent last; others in the order they were opened.
        let start = if prio == StreamPriority::Normal && self.round_robin && n > 0 {
            self.normal_cursor % n
        } else {
            0
        };
        for k in 0..n {
            let i = (start + k) % n;
            if self.streams[i].priority != prio {
                continue;
            }
            let chunks = sent.n_chunks;
            while (sent.n_chunks as usize) < MAX_CHUNKS {
                let s = &mut self.streams[i];
                let id = s.id;
                let left = w.left();
                let overhead = frame::stream_header_len(id, u32::MAX as u64, 0) + 2;
                if left <= overhead + 1 {
                    break;
                }
                let stream_credit = s.send_max.saturating_sub(s.send.highest_sent());
                let conn_credit = self.peer_max_data.saturating_sub(self.data_sent);
                let new_cap = stream_credit.min(conn_credit).min(usize::MAX as u64) as usize;
                let Some((offset, data, fin, new_used)) = s.send.next_chunk_capped(left - overhead, new_cap) else {
                    break;
                };
                frame::write_stream(w, id, offset, data, fin);
                self.data_sent = self.data_sent.saturating_add(new_used as u64);
                sent.chunks[sent.n_chunks as usize] = Chunk {
                    stream: id,
                    offset,
                    len: data.len() as u32,
                    fin,
                };
                sent.n_chunks += 1;
                sent.ack_eliciting = true;
            }
            if prio == StreamPriority::Normal && sent.n_chunks > chunks {
                self.normal_cursor = i + 1;
            }
        }
        sent.n_chunks > before
    }

    /// Packs the next datagram if it fits the packet (one a packet). One that can't fit the window
    /// within `dg_max_wait_us` of being queued is dropped; one the pacer holds waits for it.
    /// Returns (held by the window, held by the pacer).
    fn pack_datagram(
        &mut self,
        now: u64,
        w: &mut Writer,
        sent: &mut SentPacket,
        wrote_ack: bool,
        window_ok: bool,
        pace_ok: bool,
    ) -> (bool, bool) {
        let mut window_held = false;
        while let Some((d, queued)) = self.dg_out.front() {
            let need = 1 + frame::varint_len(d.len() as u64) + d.len();
            if self.peer_max_datagram_frame == 0 || need > self.peer_max_datagram_frame {
                self.dg_out.pop();
                self.stats.datagrams_dropped_send += 1;
                continue;
            }
            if !window_ok {
                window_held = true;
                if now.saturating_sub(queued) < self.dg_max_wait_us {
                    break;
                }
                self.dg_out.pop();
                self.stats.datagrams_dropped_send += 1;
                continue;
            }
            if !pace_ok {
                return (false, true);
            }
            if w.left() < need {
                if !sent.ack_eliciting && !wrote_ack && !sent.has_datagram {
                    // Too large even for an empty packet (e.g. MTU shrank after queueing): drop
                    // rather than wedging `dg_out` at the head.
                    self.dg_out.pop();
                    self.stats.datagrams_dropped_send += 1;
                    continue;
                }
                break; // the next packet
            }
            if sent.has_datagram {
                break; // the next packet
            }
            w.varint(frame::DATAGRAM_LEN);
            w.varint(d.len() as u64);
            w.bytes(d);
            self.dg_out.pop();
            sent.has_datagram = true;
            sent.ack_eliciting = true;
            self.stats.datagrams_sent += 1;
        }
        (window_held, false)
    }

    fn write_ack(&mut self, space: Space, now: u64, w: &mut Writer) {
        let sp = &mut self.spaces[space as usize];
        let Some((_, end)) = sp.rx_pns.last() else { return };
        let largest = end - 1;
        let delay = if space == Space::App {
            now.saturating_sub(sp.largest_rx_time) >> LOCAL_ACK_DELAY_EXPONENT
        } else {
            0
        };
        let mut ranges = sp.rx_pns.iter().rev();
        let (s0, _) = ranges.next().unwrap();
        let extra = (sp.rx_pns.len() - 1).min(w.left().saturating_sub(40) / 16);
        w.varint(frame::ACK);
        w.varint(largest);
        w.varint(delay);
        w.varint(extra as u64);
        w.varint(largest - s0);
        let mut prev_lo = s0;
        for (s, e) in ranges.take(extra) {
            let hi = e - 1;
            w.varint(prev_lo - hi - 2);
            w.varint(hi - s);
            prev_lo = s;
        }
        sp.ack_pending = 0;
        sp.ack_now = false;
        sp.ack_deadline = None;
    }
}

/// Peeks the Destination Connection ID (DCID) from a raw QUIC UDP datagram for server
/// demultiplexing. Returns `(dcid, is_v1_initial)` or `None` if malformed / missing fixed bit.
pub fn peek_dcid(pkt: &[u8], local_cid_len: usize) -> Option<(Cid, bool)> {
    let first = *pkt.first()?;
    if first & 0x40 == 0 {
        return None;
    }
    if first & 0x80 != 0 {
        if pkt.len() < 6 {
            return None;
        }
        let dcid_len = pkt[5] as usize;
        if dcid_len > 20 || pkt.len() < 6 + dcid_len {
            return None;
        }
        let dcid = Cid::from_slice(&pkt[6..6 + dcid_len])?;
        let version = u32::from_be_bytes([pkt[1], pkt[2], pkt[3], pkt[4]]);
        let is_initial = version == 1 && (first & 0x30) == 0;
        Some((dcid, is_initial))
    } else {
        if local_cid_len > 20 || pkt.len() < 1 + local_cid_len {
            return None;
        }
        let dcid = Cid::from_slice(&pkt[1..1 + local_cid_len])?;
        Some((dcid, false))
    }
}

enum LongErr {
    Skip(usize),
    Stop,
}

struct InertCrypto;

impl Crypto for InertCrypto {
    fn random(&mut self, out: &mut [u8]) {
        out.fill(0);
    }

    fn ecdh_generate(&mut self) -> Result<[u8; 65], crate::tls::CryptoError> {
        Err(crate::tls::CryptoError)
    }

    fn ecdh_agree(&mut self, _: &[u8; 65]) -> Result<[u8; 32], crate::tls::CryptoError> {
        Err(crate::tls::CryptoError)
    }

    fn sign(&mut self, _: &[u8]) -> Result<Vec<u8>, crate::tls::CryptoError> {
        Err(crate::tls::CryptoError)
    }

    fn verify(&mut self, _: &[u8; 65], _: &[u8], _: &[u8]) -> bool {
        false
    }
}
