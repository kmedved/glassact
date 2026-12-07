#ifndef GLASSACT_QUIC_H
#define GLASSACT_QUIC_H

#include <stdbool.h>
#include <stddef.h>
#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

#define GQ_CLOSE_NONE 0u
#define GQ_CLOSE_LOCAL 1u
#define GQ_CLOSE_PEER 2u
#define GQ_CLOSE_IDLE_TIMEOUT 3u

/// `gq_recv_ex` bits: `gq_recv`'s result; and the datagram carried the highest-numbered non-probing
/// 1-RTT packet received so far, the only one whose source may become the peer's address (RFC 9000
/// §9.3: a reordered or replayed packet never moves it).
#define GQ_RECV_ACCEPTED 1u
#define GQ_RECV_MAY_MIGRATE 2u

typedef struct gq_conn gq_conn_t;

typedef struct {
    void *ctx;
    void (*drop_ctx)(void *ctx);
    void (*random)(void *ctx, uint8_t *out, size_t len);
    bool (*ecdh_generate)(void *ctx, uint8_t *pub_out);
    bool (*ecdh_agree)(void *ctx, const uint8_t *peer_pub, uint8_t *secret_out);
    bool (*sign)(void *ctx, const uint8_t *msg, size_t msg_len,
                 uint8_t *sig_out, size_t *sig_len);
    bool (*verify)(void *ctx, const uint8_t *peer_pub,
                   const uint8_t *msg, size_t msg_len,
                   const uint8_t *sig, size_t sig_len);
    bool (*verify_peer)(void *ctx,
                        const uint8_t *key_id,
                        const char *cn, size_t cn_len,
                        const uint8_t *alpn, size_t alpn_len);
} gq_callbacks_t;

typedef struct {
    const uint8_t *alpns_wire;
    size_t alpns_wire_len;
    const uint8_t *cert_der;
    size_t cert_der_len;
    const char *server_name;
    size_t server_name_len;
    bool require_client_auth;
    size_t max_packet;
    uint64_t max_idle_timeout_ms;
    uint64_t initial_max_data;
    uint64_t initial_max_stream_data_bidi;
    uint64_t initial_max_stream_data_uni;
    uint64_t initial_max_streams_bidi;
    uint64_t initial_max_streams_uni;
    uint64_t max_datagram_frame_size;
    size_t max_udp_payload_receive; ///< advertised max_udp_payload_size; 0: max_packet
} gq_config_t;

typedef struct {
    uint32_t kind;
    bool app;
    uint64_t error;
} gq_close_info_t;

/// `gq_path_stats`: the path and the stack's pacer (bytes and bytes/s).
typedef struct {
    uint64_t pacing_rate;     ///< what the stack paces 1-RTT packets at now (0: pacing off)
    uint64_t pacing_burst;    ///< the most it lets out at once
    uint64_t paced;           ///< poll_transmit calls where the pacer held data back (cumulative)
    uint64_t bandwidth;       ///< the congestion controller's bandwidth estimate (0 before one)
    uint64_t cwnd;
    uint64_t bytes_in_flight;
    uint64_t lost_packets;    ///< cumulative; in-flight (data-carrying) packets only
    uint64_t packets_sent;    ///< cumulative
    uint64_t max_packet;      ///< the largest packet it sends now
    uint64_t mtu_state;       ///< path MTU probe: 0 not probed, 1 probing, 2 validated, 3 failed
} gq_path_stats_t;

bool gq_has_hardware_crypto(void);

/// Always takes ownership of `cb.ctx` and calls `cb.drop_ctx` (even if returning NULL).
gq_conn_t *gq_client_new(const gq_config_t *cfg, gq_callbacks_t cb);
gq_conn_t *gq_server_new(const gq_config_t *cfg, gq_callbacks_t cb);
void gq_conn_free(gq_conn_t *conn);

bool gq_recv(gq_conn_t *conn, uint64_t now_us, uint8_t *dgram, size_t dgram_len);
/// `gq_recv`, returning `GQ_RECV_*` bits.
uint32_t gq_recv_ex(gq_conn_t *conn, uint64_t now_us, uint8_t *dgram, size_t dgram_len);
size_t gq_poll_transmit(gq_conn_t *conn, uint64_t now_us, uint8_t *out, size_t out_cap);
uint64_t gq_timeout(const gq_conn_t *conn);
void gq_on_timeout(gq_conn_t *conn, uint64_t now_us);

bool gq_is_established(const gq_conn_t *conn);
bool gq_is_confirmed(const gq_conn_t *conn);
bool gq_is_closed(const gq_conn_t *conn);
gq_close_info_t gq_close_info(const gq_conn_t *conn,
                              char *reason_out, size_t reason_cap, size_t *reason_len);
size_t gq_negotiated_alpn(const gq_conn_t *conn, uint8_t *out, size_t out_cap);
bool gq_peer_cert(const gq_conn_t *conn,
                  uint8_t *key_id_out,
                  char *cn_out, size_t cn_cap, size_t *cn_len);
size_t gq_max_datagram_payload(const gq_conn_t *conn);
/// Bytes of datagrams the connection takes now: congestion-window room above the control reserve,
/// at most what the pacer releases now, less what's queued. At 0, hold datagrams in the caller's
/// queue: the connection's timer (`gq_timeout`) wakes when the pacer releases more.
uint64_t gq_datagram_room(const gq_conn_t *conn);
bool gq_rtt(const gq_conn_t *conn, uint64_t *smoothed_us, uint64_t *min_us);
/// The most recent RTT sample (µs), or 0 before the first sample.
uint64_t gq_latest_rtt_us(const gq_conn_t *conn);
/// Start a path MTU probe of `size` bytes (send with "don't fragment" set); false if it can't.
bool gq_probe_mtu(gq_conn_t *conn, size_t size);
/// The path changed: packets go back to the size the connection was made with.
void gq_reset_mtu(gq_conn_t *conn);
/// Fills `out`; false for a NULL connection or `out`.
bool gq_path_stats(const gq_conn_t *conn, gq_path_stats_t *out);
/// The stack paces its 1-RTT packets by default; false sends as the congestion window allows.
void gq_set_pacing(gq_conn_t *conn, bool enabled);
/// A ceiling on the stack's pacing rate (bytes/s), e.g. from the host's loss-based pace on a
/// gigabit LAN where 1.25 × the bandwidth estimate can outrun the viewer's UDP receive buffer.
/// 0 removes it; values under 16 KB/s count as 16 KB/s. Data the ceiling holds back doesn't age
/// the bandwidth estimate.
void gq_set_max_pacing_rate(gq_conn_t *conn, uint64_t bytes_per_s);
/// A ceiling on the pacer's burst (bytes) once the congestion controller leaves startup, e.g. 16 KB
/// on a Wi-Fi link whose buffer overflows on larger bursts at the same rate. 0 removes it; clamped to
/// 16..=256 KB. The pacing rate and the controller's probing are untouched.
void gq_set_max_pace_burst(gq_conn_t *conn, uint64_t bytes);
/// The thin-link burst (off by default): once the congestion controller leaves startup, a path
/// paced under 11 Mbit/s bursts less than 16 KB — linearly down to 6 ms of the controller's rate at
/// 8 Mbit/s and under, never under 2 packets. 11 Mbit/s and over, and startup, are unchanged; the
/// pacing rate and `gq_set_max_pace_burst`'s ceiling are untouched. Off: as before, exactly.
void gq_set_thin_link_pace_burst(gq_conn_t *conn, bool enabled);
size_t gq_local_cid(const gq_conn_t *conn, uint8_t *out);
bool gq_peek_dcid(const uint8_t *pkt, size_t pkt_len, size_t local_cid_len,
                  uint8_t *dcid_out, size_t *dcid_len, bool *is_initial);

bool gq_open_stream(gq_conn_t *conn, bool bidi, bool control_priority, uint64_t *stream_id_out);
void gq_set_stream_priority(gq_conn_t *conn, uint64_t stream_id, bool control_priority);
/// Stream priorities for the `_ex` calls. Control: first, may use the whole window and borrow a
/// pacer burst, ACKed at once. RealTime (audio): after control, ahead of normal streams and
/// datagrams, keeps control's window reserve, borrows at most one packet from the pacer, ACKed as
/// a normal stream. Normal (video, bulk): take turns with each other and with datagrams.
#define GQ_PRIORITY_CONTROL 0u
#define GQ_PRIORITY_REALTIME 1u
#define GQ_PRIORITY_NORMAL 2u
/// `gq_open_stream` with a `GQ_PRIORITY_*`; false for an unknown priority.
bool gq_open_stream_ex(gq_conn_t *conn, bool bidi, uint8_t prio, uint64_t *stream_id_out);
/// `gq_set_stream_priority` with a `GQ_PRIORITY_*`; false (and no change) for an unknown one.
bool gq_set_stream_priority_ex(gq_conn_t *conn, uint64_t stream_id, uint8_t prio);
void gq_stream_write(gq_conn_t *conn, uint64_t stream_id, const uint8_t *data, size_t len);
void gq_stream_finish(gq_conn_t *conn, uint64_t stream_id);
void gq_stream_reset(gq_conn_t *conn, uint64_t stream_id, uint64_t error);
uint64_t gq_stream_unacked(const gq_conn_t *conn, uint64_t stream_id);
uint64_t gq_stream_unsent(const gq_conn_t *conn, uint64_t stream_id);
size_t gq_poll_streams(const gq_conn_t *conn, uint64_t *ids_out, size_t cap);
size_t gq_stream_read(gq_conn_t *conn, uint64_t stream_id, uint8_t *out, size_t out_cap);
bool gq_stream_finished(const gq_conn_t *conn, uint64_t stream_id);
bool gq_stream_was_reset(const gq_conn_t *conn, uint64_t stream_id);

bool gq_send_datagram(gq_conn_t *conn, uint64_t now_us, const uint8_t *data, size_t len);
int32_t gq_recv_datagram(gq_conn_t *conn, uint8_t *out, size_t out_cap);
void gq_set_dg_max_wait_us(gq_conn_t *conn, uint64_t us);

void gq_send_ping(gq_conn_t *conn);
bool gq_initiate_key_update(gq_conn_t *conn);
uint64_t gq_key_updates_completed(const gq_conn_t *conn);
void gq_close(gq_conn_t *conn, bool app, uint64_t error, const uint8_t *reason, size_t reason_len);

#ifdef __cplusplus
}
#endif

#endif // GLASSACT_QUIC_H
