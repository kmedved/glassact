# glassact-quic (branch `rust-quic`, exploratory)

A QUIC v1 transport of Glass Act's own, in Rust, std only. The question it answers (issue #10): can
one connection carry the control stream, the video stream and the pixel datagrams without the
datagrams starving control? Network.framework can't: on one connection, under 1–3 % loss, control's
median round trip was 1.4–6.7 s, against 22–43 ms on today's two tunnels, and neither its stream
priorities nor a 256 KiB cap on datagrams in flight helped (BENCHMARKS "One QUIC tunnel spike on
macOS 27"). A stack of our own can schedule control first and drop a datagram at send time rather
than queue it behind the congestion window.

Nothing here is linked into the package or the apps. It's a branch to measure, with nothing
committed to.

## Decisions (owner, 2026-11-28)

- **Standard QUIC v1 (RFC 9000/9001/9002/9221) with TLS 1.3**, not a protocol of our own: §13's
  promises stay true, Apple's QUIC is a test oracle, and a Host on this stack could still serve
  released Viewers on today's two tunnels.
- **Symmetric crypto in Rust**, on the CPU's AES and carry-less-multiply instructions
  (`aarch64` AES + PMULL; `x86_64` AES-NI + PCLMULQDQ, which every Intel Mac on macOS 14 has).
  AES-128-GCM and header protection, the one cipher suite offered (`TLS_AES_128_GCM_SHA256`).
  A scalar reference stays for the tests; at run time the stack refuses to start without the
  instructions, so no table-based AES ever runs on secrets.
- **Asymmetric crypto stays Apple's**, through callbacks the Swift side provides: P-256 ECDH, and
  ECDSA signing with the Secure Enclave key (it can't leave Security.framework), and verifying.

## Gates, in order

Each gate is a go/no-go; the next starts only if this one passes.

1. **Floor test** (`examples/floor.rs`): a `std::net::UdpSocket` loop sending AEAD-protected
   1150 B datagrams at 50 MB/s to a receiver that opens them. Win: Host CPU per datagram within
   today's 6.3–7.3 µs (datagram-only `NWConnection`, batched idempotent sends). std has no batched
   send (`sendmsg_x`), so this is where std only could lose first.
2. **Minimal stack, fixed test key, no handshake:** 1-RTT packets, ACKs, loss recovery and NewReno
   (RFC 9002), the control and video streams, DATAGRAM frames, and a scheduler that sends control
   first, then video, and drops a datagram that doesn't fit the window. A standalone binary in the
   harness, never reachable from the apps.
   - **Added after NewReno's simulator numbers, so exploratory:** a second controller,
     `DeliveryRate`, after BBRv1's startup and steady window (no pacing, no probe cycles). It
     doesn't shrink the window on random loss. The criteria below were set for NewReno; the
     `DeliveryRate` arm is measured beside it, and which one to keep is the owner's call.
   - In the simulator, warm, NewReno delivers 0.3–1.3 % of a 50 MB/s flood at 1–3 % loss and
     80–88 % at 250–500 kB/s; `DeliveryRate` 97–99 % and 98.5–99.2 %. Control: median 20 ms,
     p95 27–45 ms, either way.
   - Through a 5 MB/s bottleneck with one BDP of buffer, `DeliveryRate` settles at 2 × BDP and
     delivers the link's capacity, but its gain of 2 keeps up to a BDP queued, so control's p95 is
     38–60 ms there. NewReno keeps control at 20 ms and delivers half the capacity, or almost
     nothing at 1 % loss.
3. **The relay matrix** (`spikes/ncspike-2026-11-26`, `run-pair.sh` / `vm-matrix.sh`), interleaved
   with two tunnels, on an idle Mac, 10 ms each way. Criteria, fixed before any gate 2 numbers:
   - **Control**, at 1 % and 3 % loss with 50 MB/s offered: median within 2× of two tunnels'
     (22–43 ms in the VM cells), p95 ≤ 150 ms.
   - **Datagram delivery, counted against a fixed deadline** (the round's send time plus 500 ms
     after its first datagram), in both harnesses. The harness's old "on time" count closed when the
     viewer read `Q` on the control stream, so it rewarded a slow control stream: Apple's one
     connection scored 99 % with `Q` seconds late, two tunnels 0–84 % with `Q` prompt.
   - **At 50 MB/s under random loss, low delivery is expected.** The relay drops at random with no
     rate limit, and a loss-based controller reads every drop as congestion. Mathis's estimate for
     NewReno at ~22 ms: 1200 B / 22 ms × 1.22 / √p ≈ 0.67 MB/s at 1 % and 0.38 MB/s at 3 %, so
     1.3 % and 0.8 % of what's offered. That's a finding for the owner, not something to tune away.
   - **Under capacity** (the 250 and 500 kB/s cells of `matrix-prio-under.sh`, 1 % loss), where
     delivery is comparable: delivery no worse than two tunnels', control p95 within 2× of theirs
     (24–36 ms).
   - The video stream's 8 MiB completes.
   - **Host CPU per datagram** no worse than today's datagram tunnel (6.3–7.3 µs), timed
     interleaved. (Gate 1 has no ACKs or receive path on the Host, so it isn't the bar.)
4. **Only if gate 3 wins:** the TLS 1.3 handshake (mutual, P-256, the self-signed certificates and
   SPKI key IDs of §13), Apple's QUIC as the interop oracle both ways, then `GlassActTransport`
   wiring, and how a one-connection session is negotiated (a new ALPN, or a caps bit: the owner's
   sign-off first, AGENTS.md).
   - **Key update is required here** (RFC 9001 §6.1, §6.6). AES-GCM's confidentiality limit is 2^23
     packets per key, about 3 minutes at 50 MB/s of 1150 B datagrams.
   - **Implemented (2026-11-29):** QUIC v1 Initial/Handshake/1-RTT packet spaces, coalesced packets,
     CRYPTO frames, transport parameters (RFC 9000 §18.2 + RFC 9221 `max_datagram_frame_size`),
     connection & stream flow control (`MAX_DATA` / `MAX_STREAM_DATA`), peer CID tracking, TLS 1.3
     (`TLS_AES_128_GCM_SHA256`, `secp256r1` with `HelloRetryRequest`, `ecdsa_secp256r1_sha256`),
     mutual auth with X.509 P-256 SPKI key IDs (§13) over caller `Crypto` callbacks, RFC 9001 §6 key
     updates (automatic before 2^23 packets + explicit + peer-initiated), and a 5-case both-ways
     interop oracle (`tests/interop/oracle.swift` + `examples/interop.rs`) passing against Apple's
     `Network.framework` QUIC on arm64 and x86_64.
   - **Wired into `GlassActTransport` (2026-11-29):** merged with `rust/av1` in umbrella staticlib
     `rust/native` (`libglassact_rust.a`), bridged through `Sources/GlassActQUICC` +
     `Sources/GlassActTransport/{RustQUIC,QUICTransport}.swift`. Negotiates `glassact-2` (one QUIC
     connection) between new peers and falls back to `glassact` + `port + 1` for released
     `Network.framework` peers (`QUICCompatTests`).

## Pacing (Wave 1, 2026-12-04)

The stack paces its 1-RTT ack-eliciting packets (`recovery::Pacer`, RFC 9002 §7.7). Before it,
`poll_transmit` handed over a whole congestion window at once and Swift's `flush()` put it on the
socket in microseconds: on the measured cellular path (15 Mbit/s, ~128 KB bottleneck buffer, ~38 ms
RTT, Wi-Fi power save on the Host) a video frame or keyframe left as a 150–230 KB burst.

- **Rate:** `DeliveryRate`'s bandwidth estimate × 2.89 in startup, × 1.25 after (BBR's gains
  without its probe cycles: the window, 2 × BDP, still bounds the queue), × 1 while its ACK-
  aggregation allowance is in use but for probe rounds (Wave 2c, below). Before an estimate, and
  for NewReno, §7.7's N × cwnd / srtt (N = 2 in slow start, 1.25 after). Never under half a window
  (less any aggregation allowance) per smoothed RTT, so an estimate the application held down
  can't throttle the window.
- **Burst:** 4 ms of that rate, 16–256 KB: ≤ 24 KB at 15 Mbit/s, while ≥ 64 MB/s gets 256 KB, more
  than a millisecond-granular timer needs. The connection's timer (`timeout`) wakes when the bucket
  holds half a burst again, once, so data goes out in half-burst steps, not a wake per packet.
- **Held:** datagrams and normal streams. **Borrow a burst ahead:** control streams and QUIC's own
  frames (MAX_DATA, PING, …). **Exempt:** ACK-only packets, CONNECTION_CLOSE, PTO and liveness
  probes, Initial/Handshake packets. The control reserve, probe repair, key updates and
  amplification limits are unchanged.
- **Datagrams:** one the pacer holds waits (no `dg_max_wait_us` drop, no zero-delay timer);
  `datagram_room` is at most what the pacer releases now, so the application's queue holds the
  rest, where INV-5's drop-oldest applies and `queuedDatagramBytes` sees it.
- **Datagrams and normal streams take turns (Wave 1b):** after control, while both have data, one
  packet in `DATAGRAM_TURN` (2) leads with a datagram. Normal streams packed every packet first,
  so on a paced path a draining video frame took every release and datagrams waited it out: 0 %
  of what the Host sent while both waited. Three parts, each needed:
  - the application pumps its queue before each flush of a step (`RustQUICConnection
    .onBeforeFlush`), not only after it, or datagrams aren't in the stack when the pacer releases;
  - `datagram_room` admits only datagrams' turn of what can leave while a normal stream has data,
    so few wait in `dg_out` between turns;
  - datagrams the stack took keep their window room: a normal packet has to fit whole above them,
    or a stream would close the window on one between turns and the window rule would drop it.
- **Real-time streams (Wave 2):** `StreamPriority::RealTime` (audio) packs after control and
  ahead of the datagram/normal turns. It borrows at most one packet from the pacer (control borrows
  a burst), keeps half of control's 2-packet window reserve and all of the datagrams' window room
  free, is acknowledged like a normal stream (delayed; urgency is the receiver's per-stream setting
  and a host-opened stream is normal there), and isn't repaired first on a probe. Half the reserve
  is measured: with none of it audio waited out every power-save ACK hold (p95 58 → 85 ms), with
  all of it an audio backlog after a stall held control back by up to 150 ms. C API:
  `gq_open_stream_ex` / `gq_set_stream_priority_ex` with `GQ_PRIORITY_{CONTROL,REALTIME,NORMAL}`.
- **Normal streams** pack in the order they were opened; `Connection::round_robin` makes them take
  a packet each, off by default (it costs video a third more frame delay while a bulk transfer
  runs).
- **Window floor:** `DeliveryRate`'s window covers at least 500 µs at its estimate
  (`MIN_BDP_RTT_US`). Paced, loopback's min RTT reads 20–110 µs (unpaced bursts had inflated it to
  200–400 µs), while scheduling and ACK batching keep the effective RTT at 0.1–2 ms; without the
  floor a 16.8 MB loopback stream took 0.170 s against 0.152 s unpaced, with it 0.138 s. No WAN
  path is under 500 µs.
- `gq_path_stats` (pacing rate, burst, paced count, bandwidth, cwnd, in flight, losses),
  `gq_set_pacing` and `gq_set_max_pacing_rate` (an application ceiling, e.g. a receiver's buffer
  on a gigabit LAN; what it holds back doesn't age the bandwidth estimate) are in the C API,
  additively.

Measured in the simulator's model of the path (`sim::run_wan`, `examples/wan.rs`; 5 seeds, 20 s;
capacity ±50 % over 10–50 ms epochs, through which a paced 15 Mbit/s stream still loses nothing):
bottleneck drops 282–836 → 140–400, control p50 / p95 91 / 173 → 77 / 162 ms, video frame p95 387 →
333 ms, the same goodput. The gate 2 cells are unchanged (flood 1–3 %, 250/500 kB/s) or better (the
5 MB/s bottleneck loses 0 and 12–15 packets, not 84 and 96–98); a 1 Gbit/s LAN and a real loopback
flood keep their throughput. With frames and datagram
batches at once (Wave 1b, 10 seeds, power save): datagrams' share while both wait 0 → 23 %, their
delay p50 262 → 84 ms and, queued while a frame drains, p95 721 → 201 ms, none dropped at send;
frame p95 333 → 378 ms (351 unpaced). Measured and left out: a loss-epoch window clamp, a loss-bounded
estimate (`bw_lo`), a windowed min RTT and a post-startup window gain of 1.5–1.75 (BENCHMARKS,
Wave 1).

## ACK aggregation (Wave 2c, 2026-12-05)

Live on home Wi-Fi (Mac Studio → MacBook Air over Tailscale, both on 6 GHz; ping min 8 ms, median
13–50 ms, stalls of 0.4–1.6 s) a tile burst took `DeliveryRate` from 3–5 MB/s to its 4-packet floor
(4–5 KB, 0.12–0.35 MB/s) for good, on a LAN. The cause is the window, not loss (0 lost): with
2 × bandwidth × min RTT, a round whose round trip is mostly ACKs held back by power save
(srtt 2.5–5 × min RTT) delivers window / RTT, under the estimate; the max filter ages the high
samples out and the next window is smaller. Startup latches low the same way. `sim::run_wan`
reproduces it (`WanConfig::jittery_lan`: both radios dozing, long stalls, a backlogged sender):
0.12–0.14 MB/s of a 12.5 MB/s link, paced or not.

- **Allowance:** after startup the window adds the most a round's ACKs ran ahead of the estimate
  over the last 10 rounds (BBR's `extra_acked`, QUICHE's ack height): at most the window it was
  measured with and 50 ms at the estimate. The aggregation epoch (`Recovery::aggregate`) begins
  when ACKs fall behind the estimate, or a round after the last began. Not in startup: there it
  overfilled the cellular buffer (window 240–300 KB before the estimate reached the link).
- **No queue from it:** in flight above the base window the pacer sends at the estimate, so the
  allowance carries the link through an ACK hold instead of filling a buffer at 1.25 ×. One round in
  8 probes at 1.25 ×, and every round does while the last 8-round cycle grew the estimate ≥ 10 %.
  The pacing floor reads the window less the allowance (with it, the floor paced 45 % over the
  estimate).
- **Overestimate avoidance** (QUICHE's A0 point): ACK trains read, sample by sample, as up to the
  send rate (on the measured path the estimate peaked 9–35 % over the link); with a wider window
  that pace filled the buffer. A sample above the estimate goes no higher than the ACK rate since
  its aggregation epoch began. It never lowers one below the estimate: an epoch a long stall's
  release opened would otherwise anchor every sample behind the stall.
- **Loss guard:** only packets sent on the allowance count (in flight above the base window when
  they left, `SentPacket::above_base`), and a round is judged once it completes: one whose loss of
  them comes to more than 10 % of what it, or the round before, resolved, and at least 8 packets,
  overfilled the path's buffer; the allowance is off for the connection. Loss of packets sent
  within the base window doesn't count; nor do a burst's first losses after a quiet spell (judged
  against the whole round), nor a short round a stall's ACK train split off (the round before);
  the LAN keeps the allowance at 1–3 % random loss. On a steady cellular link the guard costs one
  spill when the rate drops (a stall: 36 → 100–121 drops a run; half rate: 14 → 78–121).
  Interference that loses everything for tens of ms reads as a spill and turns it off too.
- The window falls to a lower target no faster than ACKs free it, and a queued datagram counts
  16 B more (an ACK riding along), so the stack never drops a datagram `datagram_room` admitted.

Jittery LAN (5 seeds, 20 s): 0.13 → 8.7 MB/s overall, 10.8–11.1 MB/s (87–89 % of the link)
between stalls; the estimate never under 11.3 MB/s after 3 s. Control p50 33 → 56 ms (a queue at
the estimate, which runs up to ~10 % over the link). Measured cellular path, steady: drops 14 → 11,
goodput +14 %, frame p95 372 → 304 ms, control p50 61 → 67 ms; datagrams' share while a frame
drains 23 → 15 % at the same delay (video takes the capacity). With ±50 % epochs (20 seeds): drops
234 → 214, the rest within 1 %. Measured and left out: the allowance in startup; a 2 % loss guard
(0.5 % random loss collapsed the LAN); re-enabling it after 16–1024 rounds of back-off (cellular
drops 1.4–2.8×); a 100 ms cap (more spill, no LAN gain); sizing it at srtt − 2 × min RTT (the LAN
stalled at 1.4–4.7 MB/s); a drain round after each probe (no effect); for the guard, a window or
in-flight denominator, or two lossy rounds in a row (±50 % drops +15–100 %, a stall's spill no
longer caught), the allowance's own packets as the denominator (2 % random loss turned it off on
4 of 5 LAN seeds) (BENCHMARKS, Wave 2c).

```sh
cargo run --release --manifest-path rust/quic/Cargo.toml --example wan -- pace 5 0 scenario=lan series=500
cargo run --release --manifest-path rust/quic/Cargo.toml --example wan -- pace 5 0 var=50,150,10,50   # or nopace
cargo run --release --manifest-path rust/quic/Cargo.toml --example loopflood -- pace 40000 100000000 0 3
SIM_PACE=0 cargo run --release --manifest-path rust/quic/Cargo.toml --example sim -- 0.01 50000000 12000 0 3 rate warm
```

Left out: Retry, connection migration, PMTU discovery, 0-RTT, version negotiation beyond v1.

## Rules

As `rust/av1`'s: std only, no crates; safe Rust by default, with `unsafe` for SIMD intrinsics and
the C API, each block with a `// SAFETY:` comment; a scalar reference for every SIMD path, held to it
by a test; no per-packet heap allocation (buffers live in long-lived structs); `cargo fmt`
(max_width 120) and `cargo clippy --release`. Crypto is held to published vectors (RFC 9001
Appendix A, RFC 8448 §3, RFC 4231, NIST GCM) and to CryptoKit on random inputs.

Linked into the Swift package through `rust/native` (`libglassact_rust.a`) alongside `rust/av1` so
both crates share one Rust `std`.

## Building and testing

```sh
cargo test --release --manifest-path rust/quic/Cargo.toml
cargo test --release --manifest-path rust/quic/Cargo.toml --no-default-features
cargo test --release --manifest-path rust/quic/Cargo.toml --target x86_64-apple-darwin
cargo build --release --manifest-path rust/quic/Cargo.toml --features apple-crypto --example interop
swift rust/quic/tests/interop/oracle.swift rust/quic/target/release/examples/interop     # gate 4 interop oracle
cargo run --release --manifest-path rust/quic/Cargo.toml --example floor -- recv 47300 &   # gate 1
cargo run --release --manifest-path rust/quic/Cargo.toml --example floor -- send 127.0.0.1:47300
```
