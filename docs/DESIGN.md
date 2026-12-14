# Glass Act — Design

How Glass Act works, as built. Code comments cite this document by section
(`§3.5`, `§8.8`…), so **keep the section numbers stable**: add new
subsections rather than renumbering. When the code and this document
disagree, the code wins. Fix this document in the same change.

Measurements and the reasons for each choice live in
[`BENCHMARKS.md`](../BENCHMARKS.md), which this document points into by
section title. Open work is in GitHub issues.

---

## 0. What this is

Glass Act is a **state-synchronization system, not a video streamer**:
- The Host has the real screen. The Viewer holds a replica, the **canvas**: a grid
  of 64×64 tiles, each a last-writer-wins register stamped with the sequence
  number that wrote it.
- Static and text content travels as **absolute, lossless tile records** in
  datagrams small enough to survive a lossy network. Records may arrive late,
  out of order, duplicated or never, and the canvas still converges.
- Loss is repaired by **re-encoding the current content**, never by
  retransmitting stale pixels.
- Motion-heavy content (scrolling pages, video, window drags) is sent as
  **hardware HEVC** on a separate reliable stream and drawn as an **overlay**
  above the canvas. Each tile hands back to lossless records once it goes still.
  The overlay never writes into the canvas.

There are no keyframes or timestamps in the scheduling sense, and no
container. QUIC provides the framing, and the compositor provides the clock.

---

## 1. Invariants

These are frozen. Each one has a named `INV_*` test, and a failing invariant
test blocks merge. Several carry extensions, spelled out here, so the rule
a test checks is the rule in this document.

- **INV-1 Absolute or pinned payloads.** No tile record depends on
  *unspecified* prior content:
  - RAW, LZ4, LZBITMAP and WEBPL fully define the tile.
  - DELTA (0x0B) and CACHE REF (0x07) do refer to earlier content, but only to
    content that was ACK-confirmed. They also carry a hash of it, and the viewer
    refuses (and NACKs) on a mismatch (§4.8).
  - HEVC video predicts across frames, but it sits outside the canvas (§4.6).
- **INV-2 Per-tile LWW.** The viewer stores a `seq` per tile. A record applies
  iff its `frame_seq` is `newer` (§3.6) than the tile's seq. Batches are never
  dropped whole; the check is per tile. Extensions:
  - Reassembled fragments are re-checked against LWW when they complete.
  - Video stamps are LWW-gated but don't advance `tileSeq`, so a record with
    the same seq wins the tie.
  - Cache slots are LWW by seq of their own; a STORE stores even when its
    apply loses LWW.
- **INV-3 ACK-gated references.** The encoder only predicts from state the
  viewer has ACKed: the shadow map, DELTA bases, scroll sources and cache REF
  targets all require the tile to be settled (ACKed, nothing in flight).
  - The one exception is scroll promotion. It is speculative, and the
    SCROLL_ACK digest verifies it afterwards (§4.8).
- **INV-4 Newest wins, never queue.** With ≥ 2 batches open, or the pacer
  holding > 20 ms of data, the host skips the capture.
  - The skipped capture's dirty rects carry forward (`missedDirty`), so the
    damage still qualifies next tick.
  - The same rule appears elsewhere: video frames are submitted newest-wins,
    and a deferred tile is never queued; it re-qualifies against the current
    frame.
  - The express slot (fork, Wave 10B; opt-in, `expressTileSlot`, off by
    default): with both batches open and the pacer holding nothing back, a
    capture whose fresh tiles are a few (≤ 8, all under its own dirty rects,
    nothing in flight on any, ≤ 24 KB coded, and as packed within the
    governor's tokens and 20 ms of the link at its rate) sends them as one
    express batch, at most one open, its seq newer than every batch's. The capture is still skipped for the regular path and its
    damage still carries forward. Nothing is sent behind a pacer backlog,
    and no third regular batch ever opens.
- **INV-5 Reliability is for state, not pixels.** Tile records ride datagrams
  and are never retransmitted. Reliable streams carry control (including
  SCROLL) and the video stream (HEVC, keyframes, lossy first paints), whose
  content is superseded rather than repaired.
  - A timed-out tile goes **cold** (`ackedHash = 0`) and is repainted from the
    current capture.
- **INV-6 Parser safety.** Every wire parse uses checked reads. Malformed
  input never crashes, over-reads or allocates without bound. Datagrams,
  control, video, claims, window lists, cache and DELTA payloads are all
  fuzzed.
  - Past the parser, the vendored libwebp decoders are fuzzed too, with
    mutated real WEBPL tiles and striped keyframes. A decode either fails
    or fills exactly the expected rect, and never writes outside it.
  - So is Glass Act's own AV1 decoder (`rust/av1`'s `decoder`, the
    Viewer's AV1 where VideoToolbox has none, §4.6): truncated, bit-flipped,
    overwritten and random temporal units of real streams, random OBU
    structures, reordering and resets (`hostile_input`, 7,200 cases in
    `cargo test --release`; `hostile_input_long`, 270,000). Every decoded
    frame is checked against the parser and the writer's reconstruction, and
    the decoder is capped at the region's size before it allocates
    (`decoder_cap.rs`). Anything outside the writer's toolset is refused.
- **INV-7 No allocation / no ARC in per-frame tile paths** (§8). These
  exceptions are known and documented:
  - libwebp allocates when it encodes.
  - Region and keyframe buffers are allocated when they form.
  - One `Data` is created per datagram, and per control frame, at the
    transport boundary.
- **INV-8 Canvas is exactly-as-coded.** Nothing filters the canvas. Video and
  the cursor composite at present time from separate buffers.
  - Transient lossy paints (the cold-start first paint) do write
    the canvas. They write it as coded, never advance `tileSeq`, and are
    always overwritten by lossless records.
- **INV-9 One in-flight slot per tile.** A tile is in flight in at most one
  send. Re-sending overwrites the slot (`TileLedger`), and stale ACKs or
  timeouts for older sends are ignored.
  - Keyframes take slots. SCROLL clears the slots in its rect. A DELTA_NACK
    clears the slot under the seq guard.
- **INV-10 Idle = zero bytes.** No change → no tile datagrams. The traffic that
  remains on an idle session:
  - PING at 1 Hz and the viewer's 100 ms re-ACK of the newest batch;
  - a single re-sharpen sync frame when a video region goes quiet;
  - QUIC's own keepalive.

**Tests** (`Tests/CoreTests/InvariantTests.swift` unless noted):
- `INV_1_absolutePayloads`, `INV_1_absolutePayloads_parallelHashPath`
- `INV_2_perTileLWW`
- `INV_3_ackGatedReferences`
- `INV_4_newestWinsNeverQueue`, `INV_4_droppedCaptureDamageStillRequalifies`,
  plus `INV_4_expressSlotNeverQueues` in `ExpressTileSlotTests.swift`
- `INV_5_reliabilityForStateNotPixels`
- `INV_6_parserSafetyEngineLevel`, plus `INV_6_mutatedRealPayloadsNeverCrashTheViewer`
  in `EngineFuzzTests.swift`, the `INV_6_mutated*` decoder fuzz in
  `Tests/CodecTests/WebPDecodeFuzzTests.swift` and
  `INV_6_mutatedStripedKeyframesApplyExactlyOrDropCleanly` in
  `KeyframeDecodeFuzzTests.swift` (100× iterations under `just test-exhaustive`)
- `INV_7_noPerFrameArenaGrowth`
- `INV_8_canvasExactlyAsCoded`
- `INV_9_oneInflightSlotPerTile`, plus `INV_9_staleAckAndStaleTimeoutAreIgnored`
  in `TileLedgerTests.swift`
- `INV_10_idleZeroBytes`

---

## 2. Architecture

```
HOST                                          VIEWER
ScreenCaptureKit                              present (CALayer + IOSurface flip pool)
   │ CMSampleBuffer + dirtyRects                 ▲ display link; main only flips
   ▼                                             │
latest-frame slot (newest wins)               blit: canvas ⊕ video overlay ⊕ cursor
   ▼ encodeQueue (.userInteractive)              ▲ applyQueue (.userInteractive)
hash vs shadow → qualify → governor           Canvas (BGRA + per-tile seq)
   ├─ tile encode (RAW/LZ4/LZBITMAP/VP8L/       ▲          ▲            ▲
   │   DELTA/CACHE) → pack ── QUIC datagrams ───┘          │            │
   ├─ SCROLL ─────────────── QUIC control ──────────────────┘            │
   └─ video region (VT HEVC) / keyframes ── QUIC video stream ── overlay ┘
TileLedger / batches ◄────── QUIC control ─── ACK, NACKs, SCROLL_ACK, PONG
```

**Concurrency** (§8.8):
- `HostEngine` and `ViewerEngine` are plain `final class`es, confined to their
  serial queues and marked `@unchecked Sendable`, with a doc comment that names
  the queue.
- **No actors or async/await in the capture→present pixel path.**
- Parallel work inside a tick (hashing, per-tile encode, VP8L stripes) fans out
  with `DispatchQueue.concurrentPerform` over disjoint per-tile writes, and the
  tick stays synchronous.
- Actors are fine in the control plane: apps, sessions, the agent driver.

**Modules** (§9):
- `GlassActWire` (bytes) → `GlassActCodec` (tile codecs, hash) →
  `GlassActCore` (engines) → `GlassActTransport` (QUIC, identity) →
  `GlassActSession` (viewer session, agents).
- `GlassActShare` (on `GlassActCore`) is the sharing side: capture and its
  recovery so far (§4.1). The rest of what the Host app does to share
  (geometry, input, session lifecycle) moves there in steps (#42).
- The apps are thin shells over these modules.

---

## 3. Wire format (`WireVersion.current = 4`)

- All integers are little-endian.
- `varint` = unsigned LEB128, ≤ 4 bytes, so values are < 2²⁸. The reader accepts
  overlong encodings that are in range; the writer is canonical and traps
  out of range.
- The version is checked as an **exact match**: the datagram header nibble,
  HELLO and HELLO_OK. It counts deliberate breaks only, which should be very
  rare; v4 is the first released protocol (26.10.0).
- Everything else is additive, so different releases work together (§12):
  new message types, caps bits (§3.8), INPUT kinds and tile opcodes, and
  fields appended to a fixed-layout message.

### 3.1 Geometry

- `tile = 64`, `cols = ceil(w/64)`, `rows = ceil(h/64)`,
  `tile_idx = row*cols + col` (u16). Width and height are 1…8192.
- Edge tiles crop: `tw = min(64, w − col*64)`, `th = min(64, h − row*64)`.
- RAW tile content is `th` rows × `tw*4` bytes of BGRA, tightly packed (no stride).
  This is also the canonical byte order for hashing (§4.5).
- Reference sizes:
  - 4K (3840×2160) is 60×34 = 2040 tiles.
  - 5K (5120×2880, the usual dev geometry) is 3600 tiles.
  - A full RAW tile is 16,384 B.

### 3.2 Pixel format

`pixfmt = 1`: BGRA8, sRGB. Values 2 (RGB10A2) and 3 (RGBA16F) are reserved.

### 3.3 Datagrams

**Header** (17 bytes):

| off | field | type | notes |
|---|---|---|---|
| 0 | ver_flags | u8 | high nibble = wire version; low nibble reserved (written 0, ignored) |
| 1 | frame_seq | u32 | batch id, increments per batch |
| 5 | dgram_idx | u16 | 0-based, `< dgram_cnt` |
| 7 | dgram_cnt | u16 | ≥ 1 |
| 9 | capture_ts_us | u64 | µs; telemetry only |

**Records**, repeated until the datagram ends:

`opcode u8 (≠0) | tile_idx u16 | frag_idx u8 | frag_cnt u8 (≥1, idx<cnt) | len varint | payload`

**Parsing:**
- The parse is atomic: the whole datagram is validated before any record is
  delivered, and a malformed datagram is dropped whole.
- Records never span datagrams.
- The viewer rejects any record payload over 16,400 B.

**Budget:**
- The budget is `min(max − 32, 1200)` and is re-read from
  `transport.maxDatagramSize` every tick. Below 1024 it is invalid.
- QUIC requests a 1400-byte datagram frame, so in practice the budget is 1200.
- A fragment carries at most `budget − 25` bytes of payload.

**Fragmentation:**
- A tile's logical payload is split into ≤ 255 fragments. The logical payload
  is the CACHE/DELTA prefix plus the body.
- A batch is ≤ 65,535 datagrams; the host stops admitting tiles 256 short of that.

**Reassembly** (`TileReassembler`):
- All-or-nothing per (tile, seq), one slot per tile.
- A newer seq replaces a partial. A `frag_cnt` mismatch rejects the tile.
- Duplicates are ignored. A partial expires after 250 ms. The total is bounded.

### 3.4 Tile opcodes

| op | name | payload |
|---|---|---|
| 0x01 | RAW | cropped BGRA (§3.1) |
| 0x02 | LZ4 | Apple Compression `COMPRESSION_LZ4` (framed) of RAW |
| 0x07 | CACHE | `sub=0 STORE_APPLY {slot u16, inner u8, inner…}`: apply, and store in `cache[slot]`; `sub=1 REF {slot u16, contentHash u64}` (11 B): tile := cache[slot] if its hash matches |
| 0x09 | LZBITMAP | `COMPRESSION_LZBITMAP` of RAW |
| 0x0A | WEBPL | VP8L lossless (vendored libwebp) of RAW |
| 0x0B | DELTA | `mode u8, baseHash u64, [x,y,w,h u8 if mode 1], inner u8, inner…`. Mode 0 = whole-tile XOR against the base; mode 1 = an absolute sub-rect. The viewer applies it only if its tile hashes to `baseHash`, else it NACKs |

- **Inner opcodes** (inside DELTA and CACHE STORE) are one of 0x01, 0x02, 0x09 or 0x0A.
- **Cache** has 4096 slots on each end. The host allocates slots.
- **Reserved, never reuse:** `0x03 COPY`, `0x04 PALETTE`, `0x05 DCT`,
  `0x06 REFINE`, `0x08 VIDEO_REGION`. Scroll is a control TLV (§3.5) and
  video has its own stream (§3.7).
- **Invalid:** `0x00`. Opcodes 0x0C+ are unassigned, and the viewer skips
  opcodes it doesn't know.
- **SKIP** is the absence of a record.

### 3.5 Control stream

**Framing:** reliable and ordered, as TLVs `{type u8, len varint, body}`.
- A body is at most 1 MiB. Bytes after the fields a receiver knows are
  ignored, so a newer peer may append fields; releases before 26.10.2
  reject them, so an appended field still needs a caps bit (§12).
- Unknown types with a valid length are skipped.
- Any malformed frame latches the stream, and the connection is torn down.

| type | name | dir | body |
|---|---|---|---|
| 0x01 | HELLO | H→V | ver u8, w u16, h u16, tile u8, pixfmt u8, caps u32. The host speaks first; re-sent in-session on a geometry change |
| 0x02 | HELLO_OK | V→H | ver u8, caps u32, geoMode u8 (0–4), geoW u16, geoH u16, geoScale u8 |
| 0x03 | ACK | V→H | frameSeq u32, dgramCnt u16, bitmap[ceil(cnt/8)] (bit set = received) |
| 0x04 | PING | H→V | nonce u64, tUS u64 (the host also answers a PING) |
| 0x05 | PONG | V→H | nonce u64, tUS u64, recvTUS u64 |
| 0x06 | SCROLL | H→V | frameSeq u32, x, y, w, h u16, dx, dy i16 |
| 0x07 | SCROLL_ACK | V→H | frameSeq u32, cnt u16, skipped u16×cnt, digest u64 |
| 0x08 | PAUSE_HINT | V→H | paused u8 (0 resume, 1 pause; §4.10) |
| 0x09 | KEYFRAME_ACK | V→H | seq u32 |
| 0x0A | DELTA_NACK | V→H | frameSeq u32, cnt u16, tiles u16×cnt. Also used for any received-but-unapplied record (§5) |
| 0x0B | CURSOR_POS | H→V | x u16, y u16, visible u8 |
| 0x0C | CURSOR_IMAGE | H→V | w, h u16 (1–512), hotX, hotY u16, scale u8 (1–4), bgra |
| 0x0D | RESIZE | V→H | mode u8 (1, 2, 4), w u16, h u16, scale u8 |
| 0x0E | INPUT | V→H | kind u8, x u16, y u16, a i32, b i32 (§3.8) |
| 0x0F | CLIPBOARD | both | format u8 (1 = UTF-8), data |
| 0x10 | QUALITY | V→H | presentedScalePct u8, floor u8 (0 automatic, 1–3 keep high/medium/low), preferSharpness u8 (0 balanced, 1 prefer sharpness, 2 prefer smooth motion; 2 only to a host with caps bit 3) |
| 0x11 | WINDOW_LIST | H→V | count u16, then per window: id u32, app, title, thumbFmt u8, thumbW, thumbH u16, thumb |
| 0x12 | WINDOW_SELECT | V→H | windowID u32 (0 = full display) |
| 0x13 | WINDOW_CONTROL | V→H | action u8 (1 fullscreen, 2 resize, 3 end), w u16, h u16 |
| 0x14 | VIEWER_LOG | V→H | nameLen u8, name, offset u32, total u32 (≤ 16 MiB), data (≤ 64 KiB) |
| 0x15 | TEXT_INPUT | V→H | UTF-8, 1–4096 B |
| 0x16 | AGENT_STATE | V→H | active u8, len u8, label |
| 0x17 | UI_TREE_REQUEST | V→H | requestID u32, windowID u32, maxNodes u16 |
| 0x18 | UI_TREE | H→V | requestID u32, status u8, json |
| 0x19 | AGENT_SCOPE | H→V | control u8, len u8, reason |
| 0x1A | VIEWER_INFO | V→H | UTF-8 machine name, 1–64 B |
| 0x1B | SYNC_REQUEST | V→H | region u8, generation u32. The viewer can't decode that region and asks for a sync frame (§4.6, §5) |
| 0x1C | RECEIVED | V→H | bytes u64, tUS u64: datagram and video-stream bytes received this session, at the viewer's clock. Sent only to a host advertising `deliveryReports` (§3.8), at most every 250 ms, and only when the count changed (§4.9) |
| 0x1D | HOST_NOTICE | H→V | code u8 (`HostNotice`: 0 none, 1 the host's session is off the screen, 2 the host's screen is locked). Sent on a change, and at the handshake while one is in force. Viewers ignore codes they don't know |
| 0x1E | VIEWER_BYE | V→H | reason u8 (`ViewerBye`: 1 its user disconnected or closed the window, 2 its user quit, 3 nothing from the host, redialing, 4 the session failed at the viewer, redialing). The control stream's last message: the viewer then ends the stream and gives the host 1 s to hang up before closing (a quitting Viewer waits that long). Hosts treat codes they don't know as no goodbye |
| 0x1F | HOST_DISPLAY | H→V | width u16, height u16: the pixel size of the display the host shares, its current mode's. Sent at the handshake and on a change, only to a viewer whose HELLO_OK carries `hostDisplaySize` (§3.8), never in single-window mode. The viewer shows it beside its picture's size where they differ (Scale Down, a halved capture). Display only |
| 0xD0 | VIDEO_ARRIVAL | V→H | captureUS u64, arrivalUS u64: the newest video FRAME received (its `captureUS`, echoed) and when it arrived, at the viewer's clock: its first byte with `videoArrivalFirstByte` negotiated (Wave 9.1), else its last. darko-display (§15, Wave 7.2): sent only to a host advertising `videoArrivalReports`, at most every 50 ms and only after a frame arrived (§4.9 forward one-way delay) |
| 0x60 | DISPLAY_LIST | H→V | count u8, then each display: id u32, name (varint length + UTF-8), x i32, y i32 (global points), width u16, height u16 (points), pixelsPerPoint×100 u16, rotation u16 (degrees), flags u8 (1 main, 2 shown now), thumbFormat u8 (as WINDOW_LIST's, ≤ 2), thumbWidth u16, thumbHeight u16, thumb (varint length + bytes). Sent on DISPLAY_SELECT 0 and again when displays change, to a viewer that asked (§4.10 display choice) |
| 0x61 | DISPLAY_SELECT | V→H | displayID u32 (0 = send DISPLAY_LIST), placePointer u8 (0/1), pointerX i32, pointerY i32 (global points). Share that display, in session; with placePointer, put the pointer there, clamped inside it. Only to a host whose HELLO carries `displayList` (§3.8) |
| 0x62 | DISPLAY_SELECTED | H→V | requestedID u32, status u8 (0 ok, 1 not offered, 2 not now, 3 failed; 255 is the viewer's own "connection lost", never sent), displayID u32 (now shared; on a refusal the one still shared), x i32, y i32, width u16, height u16 (its place, points), pictureWidth u16, pictureHeight u16 (the picture sent, pixels), pointerPlaced u8, pointerX i32, pointerY i32. The answer to each DISPLAY_SELECT but 0, once the new session runs |
| 0xD1 | EARLY_GEOMETRY | both | mode u8, w u16, h u16, scale u8 (RESIZE's layout). darko-display Wave 8.3 (§4.10 fast cold connect, §15). V→H: the viewer's handshake geometry, once, ahead of any HELLO. H→V: the host's invitation (all 0), the control stream's first message from a host that holds its HELLO for the hint. Any values parse (structure only); receivers ignore modes they don't take. Released peers skip it |

**Cadence:**
- **ACKs:**
  - A completion ACK is sent when a batch completes.
  - A partial ACK is sent 8 ms after a batch's first datagram (with the same
    minimum gap between partials).
  - Every 100 ms the newest batch is re-ACKed as a keepalive. Every active
    incomplete batch is re-ACKed too, so the stragglers of an older open batch
    don't force a timeout.
  - The tracker has 4 slots, each expiring after 5 s.
  - NACKs precede their batch's ACK on the ordered stream.
- **PING/PONG:** the host PINGs at 1 Hz and keeps SRTT as an EWMA with α = 0.125.
- **Fast paths:** the hot frames (ACK, the NACKs, SCROLL_ACK, KEYFRAME_ACK and
  PONG) are built without allocating (`ControlFrames.swift`). They encode to
  the same bytes as `ControlMessage.encoded()`.

### 3.6 Sequence arithmetic

u32, wraparound-safe: `newer(a,b) := a != b && (a &- b) < 0x8000_0000`.
Every seq in the system uses this: batches, scrolls, keyframes, video stamps
and cache slots.

### 3.7 Video stream

The video stream is opened by the host inside the control QUIC group. It starts
with a single preamble byte `0x56` ('V'), then carries TLVs framed as in §3.5.
- A body is at most 8 MiB.
- A newer video stream replaces the old one (`onVideoReset`). Besides a lost
  stream, the Host may abandon a stream itself (the generation skip, §4.6):
  it resets it and opens the next, at most 16 times a connection, and only
  to a one-connection (`glassact-2`) Viewer, which has always adopted a
  replacement.

| type | name | body |
|---|---|---|
| 0x01 | START | region u8, generation u32, x, y, w, h u16, codec u8, cfgLen varint, config (hvcC) |
| 0x02 | FRAME | region u8, generation u32, seq u32, sync u8, captureUS u64, claimsMode u8, [claims], data |
| 0x03 | STOP | region u8, generation u32, reveal bitmap (may be empty) |
| 0x04 | KEYFRAME | seq u32, x, y, w, h u16, codec u8, stripeCount u8, stripes × (len varint, bytes) |
| 0x05 | REVEAL | region u8, generation u32, tile bitmap |

**Claims** say which tiles a frame changed:
- `claimsMode 0` means all tiles.
- `claimsMode 1` means runs: `n varint`, then n pairs of `(gap varint, count varint ≥ 1)`.
  The runs are region-relative and row-major over the region's tile box.

**Bitmaps** have one bit per tile over the session grid: bit t lives in
byte t/8, LSB first. Missing trailing bytes count as 0.

**Codec ids:**
- `VideoCodec`: 1 = HEVC, 3 = AV1 (config record: the ISO `av1C` box),
  from Glass Act's encoder or libaom's, the same id for both (§4.6 has why
  and the pairings). 2 (H.264) is reserved. 0x7E and 0x7F are mock codecs
  for tests.
- `KeyframeCodec`: 1 = striped VP8L (lossless), 2 = reserved (JXL),
  3 = striped WebP-lossy. Codec 3 is a transient paint: it never advances
  `tileSeq` and is never ACKed.

### 3.8 Capabilities and enums

**WireCaps** (u32): a capability is active only when both sides advertise it.

| bit | name | meaning |
|---|---|---|
| 0 | videoHEVC | HEVC video regions |
| 1 | videoAV1 | AV1 regions (codec 3): a Host with an AV1 encoder offers it; a Viewer advertises it only when its user opts in and it decodes any AV1 stream (VideoToolbox, in hardware). The test rig's alternate mock codec (0x7E) maps here too |
| 2 | deliveryReports | the host asks for RECEIVED (§3.5) and bounds video by the link it reports (§4.9). Only the host's bit matters: a viewer sends RECEIVED when the host's HELLO carries it |
| 3 | smoothnessPreference | the host understands QUALITY preference 2 (§4.6). Hosts without it reject a 2 as malformed, so only the host's bit matters: a viewer sends 2 only when the host's HELLO carries it |
| 4 | cursor | cursor as metadata (host stops burning it into pixels) |
| 5 | geometryFinal | this HELLO is final; don't request geometry again |
| 6 | windowList | single-window mode available |
| 7 | videoAV1GlassAct | AV1 from Glass Act's encoder (codec 3, §4.6): a Viewer advertises it when its user opts in and it decodes the hybrid's streams (VideoToolbox, or Glass Act's decoder, which takes only that toolset); a Host, when its AV1 is Glass Act's. Such a Host sends AV1 to a Viewer with bit 1 or 7; a libaom Host only with bit 1. (Bit 7 was `videoOverlay` before wire version 4, which no peer of this one ever sent) |
| 8 | videoReducedFrames | reduced AV1 frames (§4.6): coded smaller than the region, the region their render size. A Viewer advertises it with either AV1 decoder, each of which shows a reduced frame for less than a full-size one: VideoToolbox's scales them as it decodes, Glass Act's with its own upscaler; a Host whose AV1 is Glass Act's, which codes them only to a Viewer with the bit. Released Viewers fail on such a frame |
| 9 | logUpload | host accepts VIEWER_LOG |
| 10 | virtualDisplay | geoMode 4 allowed |
| 11 | agentControl | TEXT_INPUT, AGENT_STATE, UI_TREE*, agent-flagged INPUT |
| 12 | hostDisplaySize | the viewer shows the shared display's size: a host sends it HOST_DISPLAY (§3.5). Only the viewer's bit matters |
| 25 | videoArrivalReports | darko-display (§15, Wave 7.2): the host asks for VIDEO_ARRIVAL, and the viewer sends it to a host whose HELLO carries the bit (§4.9 forward one-way delay). The viewer always advertises it; the host only with `RuntimeToggle.hostForwardOWDTelemetry` or `hostForwardOWDQueueControl` on, so the baseline sends none |
| 26 | videoHEVC444 | darko-display fork (§15, Wave 7.5): HEVC regions may be Main 4:4:4 (codec 1, the same VIDEO_START and frames; the parameter sets say 4:4:4). A Viewer advertises it only when opted in and it decodes 4:4:4 in hardware; a Host, when opted in. With both, a region forms 4:4:4 when the link has proven the headroom (§4.6), else 4:2:0. Bits 24–28 are the fork's (24 darko-display's own) |
| 27 | scrollPhases | fork bit (§15): the host posts INPUT kind 8, a trackpad scroll with its gesture's phases. Only the host's bit matters: a viewer sends kind 8 only when the host's HELLO carries it, kind 7 otherwise |
| 28 | earlyGeometry | darko-display Wave 8.3 (§4.10). Host's HELLO: its geometry was set from the viewer's EARLY_GEOMETRY, so with `geometryFinal` it's final only while the viewer still wants what it hinted (else HELLO_OK asks, as before). Viewer's HELLO_OK: it sent EARLY_GEOMETRY (informational). The fork's bit, outside upstream's sequential space |
| 29 | videoArrivalFirstByte | darko-display (§15, Wave 9.1): VIDEO_ARRIVAL's `arrivalUS` is when the FRAME's first byte arrived, not its last (§4.9 forward one-way delay). The host offers it in HELLO beside bit 25; the viewer echoes it in HELLO_OK only to a host whose HELLO carries it, so its HELLO_OK to an older host is as before. With both, the forward queue may steer the video rate; without, `arrivalUS` is the last byte and the forward queue is telemetry. VIDEO_ARRIVAL's bytes are the same either way |
| 30 | videoReducedHEVC | darko-display (§15, Wave 10A): viewer → host in HELLO_OK: it shows an HEVC stream coded smaller than its region (VIDEO_START's size), scaling each frame up. With it the host may code a moving region's HEVC at a fraction of its size (the motion scale, §4.6); without, every HEVC stream is at its region's size. The stream is ordinary HEVC either way: its parameter sets give the coded size |
| 31 | displayList | the host lists its displays and shares the one the viewer picks (DISPLAY_LIST, DISPLAY_SELECT, §4.10). Only the host's bit matters. Bit 31 and types 0x60–0x62 are Duo Desktop's (github.com/Stratechery/duo-desktop), taken as its builds send them |

**Enums:**
- **INPUT kinds** (low 7 bits): 1 move, 2 down / 3 up (a = clicks, b = button),
  4 scroll in lines / 7 scroll in points (a = dx, b = dy; the Host posts
  7 marked continuous, a trackpad's or a touch's, Wave 13A), 5 keyDown / 6 keyUp
  (a = CGKeyCode, b = CGEventFlags), 8 scroll in points with its gesture's
  phases (fork, §15; only to a host with caps bit 27): a = dx i16, dy i16; b =
  phase u8 (0 none, 1 began, 2 changed, 3 ended, 4 cancelled, 5 may begin,
  6 stationary), momentum u8 (0 none, 1 began, 2 changed, 3 ended,
  4 cancelled), 16 reserved bits (0). Unknown phase values read as none.
  - Flag `0x80` marks agent-generated input, which the host runs through agent
    policy (§14).
  - Sharing a display, the host clamps a move's or click's x and y to the
    picture (`PointerInput`), so a drag past its edge can't land on a
    neighbouring display the viewer doesn't see.
  - Receivers ignore kinds they don't know.
- **GeometryMode:** 0 none, 1 client resolution, 2 scale, 3 native, 4 virtual
  display. RESIZE accepts only 1, 2 and 4.
- **UITreeStatus:** 0 ok, 1 notPermitted, 2 noWindow, 3 refused, 4 tooLarge.
- **WindowThumbFormat:** 0 none, 1 WebP-lossy, 2 AVIF.

### 3.9 Sign-in exchange

A viewer the host hasn't approved can sign in with the host Mac's account
(§13). This runs on its **own QUIC connection**, never inside a session:
- same port as the control tunnel, ALPN `glassact-signin`;
- the viewer presents its key as usual, and that key is what gets approved;
- one viewer-opened stream: one request, FIN, one response, close.

**Request** (≤ 1349 B; strict parse, exact consumption):

`ver u8 (1) | op u8 | userLen u8, user | passwordLen u16, password | deviceLen u8, device`

- `op`: 1 = query (how do new viewers get in? no credentials allowed),
  2 = sign in.
- UTF-8 throughout. Limits: user 255 B, password 1024 B, device 64 B.

**Response** (4 B): `ver u8 (1) | status u8 | retryAfterS u16`

| status | meaning |
|---|---|
| 1 signInAvailable | (query) new viewers sign in with this Mac's account |
| 2 askOnHost | the host's user approves new viewers by hand: dial and wait, comparing codes |
| 3 closed | not taking new viewers |
| 4 approved | this connection's key is approved (just now, or already) |
| 5 wrongCredentials | |
| 6 tooManyAttempts | try again in `retryAfterS` |

---

## 4. Host engine

### 4.1 Capture

- `SCStream` on the chosen display (or a single window, §4.10):
  - format: BGRA, sRGB, native pixel size;
  - `minimumFrameInterval = 1/60`, `queueDepth = 3`;
  - `showsCursor = false` when the `cursor` cap is active (CURSOR_POS/IMAGE
    instead), true otherwise.
- The callback holds the newest sample in a one-deep **latest slot**: newest
  replaces unprocessed older, which is the drop we want. It then signals
  `encodeQueue`. A replaced frame's dirty rects are merged in, not lost.
- Frames with no content (`.idle`, `.complete`) are skipped. `dirtyRects` are
  treated as hints.
- **`bytesPerRow` is padded, so every tile address is stride-aware.**

**When the Host captures.** The listener runs from launch (once the identity
and Screen Recording are there) until the Host quits; there is no sharing
switch, and quitting the Host is how the person at the Mac stops sharing.
Capture runs only while something needs frames:
- A viewer's transport is adopted: capture starts on the chosen display
  (Choose Display…) or the main one, never another in its place
  (`CaptureTarget.pick`): with that display missing (asleep, or behind a KVM
  switched away) capture waits for it, as it does with no display at all.
  The session's engine is made at the
  size of the first frame, its HELLO then. With no frame within 10 s (under
  the viewer's 15 s handshake deadline, §4.10) the session resets.
- The session ends: capture stops a second after a viewer that left on
  purpose, or after the lock grace (`lockGraceSeconds`, 30 s) after a dropped
  one, whose reconnect meanwhile resumes without restarting capture. Stopping
  puts back what the session changed (the display's mode, a shared window's
  frame).
- A trace being recorded (Developer › Record Trace) keeps capture running with
  or without a viewer.
- Disconnect Viewer in the Host's menu ends the session from the Mac, with no
  lock afterwards: someone is there.

**Lifecycle and recovery** (`GlassActShare.ScreenCapture`, over a
`CaptureBackend`: ScreenCaptureKit in the Host, a scripted fake in
`ShareTests`):
- Every start, restart, recovery and stop bumps a generation. A task that
  finds it moved on stops its own stream, so overlapping restarts never
  leave one capturing untracked. A restart stops the old stream before the
  new one starts.
- The system stopping a stream (display sleep or disconnect, the lock
  screen) keeps the share: capture is rebuilt from fresh content at the same
  settings, and the session carries on as if frames had paused.
- **Fast user switching** takes the Host's login session off the screen
  (another user, or a login window for one, has it), and macOS lets no app
  capture another session's screen. The Host watches the workspace's
  session notifications and tells the viewer (HOST_NOTICE 1), which shows
  why its picture froze and how to get back: switch users at the Mac, or
  use Screen Sharing, which can reach the login window. When the session
  is back on the screen, HOST_NOTICE 0 clears it and capture retries at
  once. So does a
  stream that stalled without telling its delegate (macOS 27's
  `isCapturing`, two 1 Hz checks in a row).
- Retries back off (immediately, then 1 s, 2 s, … 5 s). With no display at
  all, after 6 attempts capture waits for one: the screens waking, a display
  change or a viewer connecting retries at once, and a 60 s poll is the
  safety net.
- Recovery ends on the menu-bar screen-recording control (the Host ends the
  session and stops capturing; it keeps listening), a revoked Screen
  Recording grant, or the shared window closing (§4.10: the session ends
  rather than show the whole display).

### 4.2 Tile bookkeeping (`TileLedger`)

Per tile, in a flat array: `ackedHash` (0 = unknown, or cold), `inflightHash`
and `inflightSeq`.

The ledger also holds:
- `pendingRepaint`: cold tiles owed a repaint;
- `carry`: warm tiles the governor deferred.

Each open batch records its seq, send time and per-datagram tile lists. A tile
commits only when *all* its datagrams are confirmed. The host also keeps an
**ACKed shadow canvas**: the pixels the viewer is known to have. Scroll
verification, DELTA bases and the cache all read it.

### 4.3 Encode tick (`HostEngine.encodeTick`)

**1. Gates**, in this order:
- resolve timeouts;
- a paused viewer (PAUSE_HINT, §4.10) stops here;
- **INV-4**: `openBatchCount < 2 && !pacerBacklogged`.

A skipped tick still has work to do:
- it stashes its dirty rects in `missedDirty`;
- with the express slot on (fork, Wave 10B; `expressTileSlot`,
  `RuntimeToggle.hostExpressTileSlot`, an A/B, off by default), a tick
  skipped for two open batches alone (not the pacer) sends a few fresh
  tiles as an express batch (`sendExpressBatch`, INV-4's extension): this
  capture's own dirty-rect tiles outside any region, at most 8 of them (a
  ninth and none go), each changed from its ACKed copy with nothing in
  flight (INV-9), absolute payloads (RAW/LZ4/LZBITMAP/VP8L; no DELTA, no
  cache) at most 24 KB in all, charged to the governor, in a slot of their
  own (`expressSlot`; one express batch open at a time; `openBatchCount`
  counts it, INV-4's gate doesn't). The batch goes only if its datagrams as
  packed, headers and all, are within the governor's tokens and take at most
  20 ms on the link at the governor's rate (`expressFits`,
  `expressMaxQueueUS`): checked before any tile is marked in flight, so a
  refused one leaves nothing behind (`expressRefusedQueue`). 24 KB is 3 ms
  on a LAN and 8 ms on 24 Mbit/s Wi-Fi, but 98–655 ms ahead of everything
  else on a 2–0.3 Mbit/s cellular link, where a keystroke's few hundred
  bytes still go. It stamps no
  pace, so the pace controller never reads it; its ACKs give the governor
  no path-delay sample (it left behind two batches, its wait unmodelled) and
  its timeout no loss event; a loss times out into the usual cold repaint
  (INV-5). A keystroke on Wi-Fi then lands while a dozing radio holds both
  batches' ACKs;
- an INV-4 skip with video negotiated still runs `videoSaturatedTick`, so
  regions keep streaming, and motion under the capture's own dirty rects can
  form one (§4.6); no batch goes out either way (a paused tick does neither).

**2. Candidates:** this tick's dirty rects, plus missed damage, plus owed
tiles (repaint and carry). On the first tick after connect it is every tile.

**3. Cold start:**
- With video negotiated (§4.6) a full-screen region forms immediately, so the
  first picture is the HEVC sync frame.
- Otherwise (a video-less session, or the encoder refused to start) the host
  sends a lossy q90 first paint followed by a lossless striped VP8L keyframe
  (§4.7).

**4. Scroll detection** runs before the batch claims its seq (§4.8).

**5. Qualify:** `h = xxh64(tile)`. The tile is sent iff
`h != ackedHash && h != inflightHash`.
- Admission goes through the `SendGovernor` (§4.9) in two passes. Pass 0 takes
  fresh dirty tiles; pass 1 takes owed tiles, capped at 50 ms of the send rate.
- A rotor varies the starting tile from tick to tick.

**6. Per-tile codec choice** (`PayloadEncodeJob`, parallel; smallest wins):
- RAW, LZ4 and LZBITMAP are always tried.
- **VP8L** is tried only:
  - on ticks of ≤ 320 tiles (4096 while draining a settle: a dissolve's
    repaint, or a still region's handoff records, §4.6);
  - and when the tile's position isn't in VP8L backoff. That backoff is a
    per-position memory of losses: 8 ticks, doubling up to 64.
  - Effort is 4 on ticks of ≤ 32 tiles and 1 above that.
- **DELTA** is tried only on settled tiles (§4.8), and it must strictly beat the
  best full-tile result.
- **CACHE** applies to full 64×64 tiles only:
  - a memcmp-verified hit sends an 11-byte REF, which beats everything;
  - otherwise a non-DELTA tile is wrapped in STORE_APPLY.

**7. Pack** (`DatagramPacker`) into the budgeted datagrams (§3.3), send the
whole batch with one `transport.sendDatagrams`, then
`ledger.markInflight(idx, h, seq)` (INV-9).

### 4.4 ACK and timeout resolution

**On an ACK for batch S:**
- For every tile whose datagrams are now all confirmed:
  `if inflightSeq == S { ackedHash = inflightHash; clear inflight }`. Otherwise
  the ACK is stale, from an overwritten send, and is ignored.
- Committing also copies the tile's retained pixels into the ACKed shadow.

**Timeout:**
- `max(3·SRTT, 50 ms) + serialization allowance`, floored at
  `min(2·ackDelay, 3 s)`.
- On timeout, each tile that still owns its slot goes **cold**: `ackedHash = 0`
  and it is queued for repaint.

  Clearing only the in-flight slot isn't enough: an un-ACKed tile can sit
  on stale content that the hash comparison would never see again (golden
  replay diverges).
- The timeout also releases cache pins and feeds `PaceController` and the
  governor's loss signal.

**No pixel retransmission, ever (INV-5).**

### 4.5 Hash

**xxHash64**, seed 0, over the tightly-packed cropped tile bytes (§3.1). It hashes
row by row straight from the strided capture buffer, with results identical
to hashing a tight copy.

Required tests:
- the known vector `xxh64("") == 0xEF46_DB37_51D8_E999`;
- determinism and avalanche;
- zero collisions across 10⁶ random 16 KB buffers (`just test-exhaustive`).

A collision costs one missed visual update, about 2⁻⁶⁴ per changed tile. It
never causes divergence. Cache hits and scroll moves are memcmp-verified, so
they don't rely on the hash.

Hashing fans out across cores at ≥ 128 candidates.

### 4.6 Video regions (`HostEngine+Video`, `VTVideo`, `VideoRegionTable`)

**The one mode: pinned full-screen HEVC, drawn as an overlay** (§5). Video
is on whenever both sides negotiate a codec. The Host's `GLASSACT_TILE_ONLY=1`
passes no encoder factory, so it offers no video caps and the session is
tiles only; headless agents (`video: false`) do the same from the viewer
side.

**Formation:**
- A full-screen region forms on the very first tick (the cold start, §4.3).
- After that it forms when both demand and genuinely churning candidates are
  ≥ 32 tiles, at least 3 ticks after a dissolve. Both count the tick's fresh
  candidates only (its dirty rects, damage from skipped ticks, a full scan),
  never owed tiles (repaint, carry): debt isn't motion. *Churning* means the
  hash changed since the tile's last observation (`lastObservedHash`), not
  merely that it differs from `ackedHash`: a dissolve repaint's cold tiles
  stay un-ACKed for a round trip and must not re-form the region. A tile
  never observed isn't churn, as on a skipped tick below.
- An INV-4-skipped tick forms one by the same rule, on a bounded look
  (`formOnSaturatedTick`): it hashes only the tiles under its own dirty rects
  — at most 256, sampled evenly, ≥ 32 of those sampled must churn — and
  never drains owed tiles or missed damage. A skipped tick without rects (a
  full scan; on a saturated link, the app's synthetic ticks draining a quiet
  screen) doesn't look. A tile never observed isn't evidence, only observed,
  and what was hashed becomes the new observation. On a jittery path both
  batches can stay open for seconds (ACKs wait for radio wakes); motion there
  went later as lossless tiles. A region formed this way streams at once; the
  third batch still waits.
- A dissolve records each region tile's last frame as its observation, so a
  tile changed under the video doesn't read as churn from one look while its
  repaint is owed. Tiles never observed (after the cold start's region) stay
  unknown.
- Paused ticks never form a region (§4.10).
- Two ticks of churn (fork, Wave 10B; `twoTickVideoForm`,
  `RuntimeToggle.hostTwoTickVideoForm`, an A/B, off by default): a region
  forms only on the second capture in a row (normal and saturated ticks
  alike) whose churn would form one, on either rule above
  (`secondChurnTick`), and only within 150 ms of the first
  (`twoTickFormWindowUS`, by time, not video ticks: two clicks a quarter
  second or ten seconds apart on a quiet screen are consecutive video ticks,
  never a region). The first capture's tiles go out in its own batch as
  lossless records, never held back for the decision (a saturated tick's
  wait for a slot, as every saturated tick's, INV-4). A capture with rects
  that doesn't churn in between starts the run over; a full scan (nil
  rects: the app's drain ticks, every 100 ms while a repaint goes out)
  neither counts nor breaks it, so slow motion still forms. A click that
  opens a menu or a dialog (one capture of 32–320 tiles) then costs its
  records, not a whole-screen sync frame and the handoff after it; motion
  keeps capturing and forms a capture later. Large fresh churn (over
  `webpTileLimit`: the page swap or scroll start above, and on a saturated
  tick its bounded sample's demand scaled to all the rects' tiles) and the
  cold start still form at once. The thin-link re-form hold (§4.9) looks at
  every churning capture too, the first of a pair included, so its heavy
  streak and the pair end together: a recovery each allows on its second
  capture forms there, not on a third. Its streak counts captures (a
  capture's own rects, or motion a full scan found), so the 100 ms drain of
  a retained frame between two heavy captures neither counts nor breaks it.
  The app marks that drain (`encodeTick`'s `retainedFrameDrain`): whatever it
  finds (a saturated capture hashed only a sample, so its rescan can find the
  rest changed) is never a capture, and with two ticks or the hold in force
  casts no formation vote (`videoDrainVotesIgnored`); its tiles go out as
  records.
  `videoFormsDeferred` counts the first captures.
- Region edges are trimmed to even dimensions, because HEVC 4:2:0 needs them.

**Codecs:** the encoder factory is keyed by codec id. The host's preference
list is intersected with the viewer's caps, and the region starts on the
first negotiated codec whose encoder starts; START carries its id.
- A Host whose AV1 encoder runs prefers AV1 (codec 3), then HEVC. A
  Viewer advertises AV1 only when its user opts in, so the choice is the
  Viewer's; every other session runs HEVC.
- **Whose AV1** (`HostVideoEncoders`, `ViewerVideoDecoders`; the table
  below):
  - The Host's AV1 is Glass Act's own encoder (`HybridRegionEncoder`, the
    hybrid), on macOS 27 with an Apple-silicon GPU. Elsewhere (macOS
    14.4–26, Intel, a VM's GPU) the Host offers HEVC only. Its kernels
    compile once a process, every one of them, started at launch
    (`HybridRegionEncoder.prepare`; `AV1HybridEncoder.compileKernels`
    covers the analysis kernels the encoder would otherwise compile on a
    picture's first use). Cold, after an install or update, that's
    6–36 s (36 on an M5 Ultra); once Metal has cached them, well under
    1 s. Until they have, the factory has no AV1 encoder and regions
    start on HEVC, not on a stalled queue. (26.11.1 left the analysis
    kernels to the first picture: 10 s cold on the M5 Ultra, past the
    stall limit below.) The app's build also compiles them offline
    (`scripts/build-rust --xcode --shaders`, with the Metal toolchain), as
    a check that they compile; it doesn't carry those metallibs, which
    would add 8.5 MB to the Host's download for 5.5 s of a cold start
    (BENCHMARKS, 2026-11-18).
  - libaom's encoder (`AOMRegionEncoder`, below) stays in the package,
    unused: `HostController.av1Encoder = .libaom` switches back to it. It's
    no fallback where Glass Act's can't run, nor the other way round.
  - A Viewer with VideoToolbox's AV1 (M3 and later) decodes any AV1 and
    offers caps bits 1 and 7. One without it decodes with Glass Act's own
    decoder (`OwnAV1RegionDecoder`), which takes only the hybrid's toolset,
    and offers bit 7 but not 1 (both offer bit 8, reduced frames, below).
    Its region decoder is VideoToolbox's whenever
    it has it, since only then can libaom's streams come.
  - A Host whose AV1 is Glass Act's sends it under bit 1 or 7; one whose AV1
    is libaom's (a released Host, or this one switched back) only under
    bit 1. Released Hosts don't know bit 7, and released Viewers never send
    it.
- **Reduced frames** (`ReducedFramesPolicy`, `HybridRegionEncoder`; caps
  bit 8, `videoReducedFrames`): Glass Act's AV1 codes a run of video at
  half size each way when its content is softer than the region (video
  scaled up to fill it), as AV1 reduced frames (`frame_size_override_flag`,
  the region as the render size). The Viewer shows them scaled up to the
  region, and offers the bit with either AV1 decoder:
  - VideoToolbox: its session asks for the region's size (it otherwise
    outputs a reduced frame at its coded size, and the size check drops
    it), which scores as vImage's Lanczos and costs nothing.
  - Glass Act's decoder (`OwnAV1RegionDecoder`): its own upscaler
    (`av1g_upscaler`, `rust/av1`'s `upscale`) scales the decoded Y, U and V
    up to their sizes at the region's (Lanczos-5 in integers, SIMD, on the
    decoder's threads; as close to the source as vImage's high-quality
    Lanczos or closer), which are then converted as a full-size frame's
    are. A 5K frame: 8.7 ms against 14 at full size on 14 cores,
    15 against 28 on 4 (BENCHMARKS, 2026-11-20). The Host's coded size is
    exactly half a side that's a multiple of 4, and a little under half
    another (`HybridRegionEncoder.half`); the upscaler takes any size.
  - A run: from the fourth inter frame in a row coding more than half its
    64×64s (a switch of screens is one, or three at worst).
  - The margin: the half-size round trip (Lanczos down and up, 8 bands of
    the luma, off the engine's queue, every 30 pictures) must lose 5 dB less
    than the run's coding did (the encoder's luma MSE, every 8th row of
    its decoded picture, `measuresLumaError`).
  - Back at the region's size once an inter frame codes half its 64×64s or
    fewer. Each switch starts a new stream (one size a stream; no scaled
    references), so its first frame is a key frame, whose sequence header
    may carry another level (the stream's tiles); the region's one config
    holds.
  - The engine tells the encoder once a region starts
    (`setReducedFrames`), only with both sides' bit; HEVC and libaom never
    code them.
- **Codec id 3 for both encoders.** Both streams are standard AV1 with an
  `av1C` config, and the Viewer picks its decoder by what it has, not by
  who encoded. A new id would cost released M3 Viewers their AV1: they
  offer only bit 1, and to them an unknown id maps to the HEVC bit, so a
  START with it reaches VideoToolbox's decoder, which refuses it, and the
  region shows nothing. Negotiation, not the id, keeps libaom's streams
  from Glass Act's decoder.

  | Host ↓ · Viewer → | new, AV1 hardware | new, no AV1 hardware | released, AV1 hardware, opted in | AV1 off, or released without the hardware |
  |---|---|---|---|---|
  | new, Glass Act's encoder runs | Glass Act's AV1, VideoToolbox | Glass Act's AV1, Glass Act's decoder | Glass Act's AV1, VideoToolbox | HEVC |
  | new, macOS 14.4–26 or Intel | HEVC | HEVC | HEVC | HEVC |
  | new, switched back to libaom | libaom's AV1, VideoToolbox | HEVC | libaom's AV1, VideoToolbox | HEVC |
  | released, Apple silicon (libaom) | libaom's AV1, VideoToolbox | HEVC | libaom's AV1, VideoToolbox | HEVC |
  | released, Intel | HEVC | HEVC | HEVC | HEVC |

  `AV1PairingTests` runs every cell through the engines, the released
  peers as the caps they send; `AV1SessionQUICTests` runs the first row's
  first two over real QUIC, every frame Glass Act's decoder shows checked
  against the encoder's reconstruction.
- **Link-room gate (`LinkRoomPolicy`):** Glass Act's AV1 (`videoAV1FromGlassAct`)
  runs regardless of `LinkRoomPolicy` — with complexity-predicted key frames it
  beats HEVC down to 2 Mbit/s as well as on fast links, so a session starts on
  AV1 immediately and never falls back to HEVC on a thin link. Legacy libaom
  AV1 (`!videoAV1FromGlassAct`) still runs only while the link has room, and
  **Prefer Smooth Motion** (`smoothFloor`) still follows `LinkRoomPolicy`,
  judged once a second on the link estimate (§4.9):
  - A libaom session starts on HEVC.
  - Room turns on once the link delivered ≥ 6 Mbit/s over a span in the
    last 10 s.
  - Room turns off after 3 s in a row in which queued spans of the last 10 s
    carried < 4 Mbit/s and nothing delivered 6.
  - A Viewer that sends no RECEIVED gets room after 3 s, as before the
    policy.
  - A Viewer that prefers smooth motion gets libaom AV1 with or without room.
    Under smooth motion's trade (below) AV1 delivers more frames on a thin
    link than HEVC does under its own.
- A change applies when the next region forms, with one exception: a live
  region moves *up* to a codec the link comes to allow ahead of its own
  (`upgradeRegionCodec`, judged once a second): Glass Act's AV1 once its
  kernels finish compiling (the Host offers it only once ready), or libaom
  once the link has room. A screen that never stops moving never dissolves,
  so without this the first region's HEVC would last as long as the motion.
  Live (26.11.2, 2026-11-18) a lock screen's video ran HEVC at 19 Mbit/s for
  as long as it was shown. The move is in place: a new generation's
  VIDEO_START (every Viewer rebuilds the region's decoder on one) and a
  sync frame, with no STOP and no repaint. A live region never moves down:
  a whole-screen sync frame mid-motion on a link near the threshold costs
  more than either codec alone, so a region on AV1 keeps it until it
  dissolves.

**Lifecycle:**
- Each region's stream is a *generation*: a region gets a new one when it
  forms, when it moves to another codec (above), and on a generation skip
  (below). The viewer drops stragglers from older generations. A region that dissolves right after
  a move, before the new stream's VIDEO_START went, stops the generation
  the Viewer still shows (`regionShownGeneration`).
- **A stalled encoder ends its codec for the session.** VideoToolbox's calls
  are XPC to the system's encoder service, so `VTHEVCRegionEncoder` makes all
  of them on its own queue: one that never answers can't hold the engine's
  queue. `start` waits for the service at most 2 s (a generation skip's
  replacement doesn't wait: `startAsync`, below). A frame still in the
  encoder after `videoEncoderStallUS` (3 s) means it stopped answering: the
  region dissolves with a full repaint and its codec leaves the negotiated
  list (`stalledVideoCodecs`, kept across an in-session resize). The next
  region forms on the next codec, so a stalled AV1 leaves HEVC; with none
  left, no region forms again in that session and lossless tiles carry the
  screen. (Live, 2026-10-26: the service went silent for minutes right after
  a virtual display came up, and the session went black, then stopped
  answering PINGs. Live, 2026-11-17: Glass Act's AV1 didn't deliver its
  first picture in time, and before this the session lost HEVC with it.)
- A region dissolves:
  - after `regionQuietLimit` quiet ticks: 90, or 270 when it re-formed within
    120 ticks of the last dissolve (paging workloads). The wall-time limit
    scales the same way (2.1 s, 6.3 s). A frame touching fewer than 32 tiles
    counts as quiet, so typing returns to tiles — at once when every tile
    is already back on its exact copy (the dissolve then costs only that
    frame's tiles);
  - with the hold on (`settleHold`; off by default, below), a still region
    whose settle is costly is held instead, up to 30 s (wall time) after its
    last motion, or until it stops converging; a frame touching fewer than
    32 tiles ends the hold;
  - after 30 empty encodes, frames before START without the config START
    needs (the first frame, which carries it, failed) counting as empty: each
    predicts from a frame the viewer never gets;
  - when a frame is too large for the wire;
  - when the video stream resets (not when the Host abandons it itself, for
    a generation skip).
- **Generation skip** (darko-display Wave 7.4, an A/B: `videoGenerationSkip`,
  `RuntimeToggle.hostVideoGenerationSkip`, off by default; off, none of
  this runs). After a stall the reliable video stream delivers everything it
  held before anything newer: live (Build 7, 4K on 6 GHz) it backed up
  behind Wi-Fi stalls during high-rate HEVC, and the Viewer then played the
  stall's stale frames. When the stream is head-of-line blocked, the Host
  abandons it and moves the region to its next generation in place, as a
  codec upgrade does: a new encoder of the same codec, the transport resets
  the old stream and opens a new one (`restartVideoStream`), and a
  VIDEO_START and a sync frame of the newest capture go first on it (a frame
  owed until one goes to the encoder: the gate may skip the first). No STOP,
  no repaint; the gate's window forgets the abandoned backlog
  (`noteStreamRestart`). Judged each `tick`, after its quiet dissolve (a
  skip never spends its restart on a region that tick tears down), by
  `VideoGenerationSkip`, from the engine's video bytes handed
  (`videoHandedBytes`) and the transport's unacknowledged count
  (`videoUnackedBytes`; a transport without one never skips) and backlog:
  what the Viewer has is handed − unacknowledged (its stack acknowledges
  what it holds in order, and delivers that first).
  - **Stalled, then resumed:** bytes outstanding and neither the
    acknowledged nor the sent prefix moving for 200 ms; the skip may follow
    the first move after, within 1 s. Not during the stall: the reset and
    the new stream couldn't get through either. A thin link keeps moving, so
    it never stalls by this rule.
  - **Due:** the oldest frame the Viewer lacks went out ≥ 300 ms ago; the
    region changed within 100 ms (a fresh capture waits); what the Viewer
    lacks is at least a sync frame's bytes (the session's mean); the link
    carries ≥ 8 Mbit/s (the link estimate, the gate's measured rate, or
    what the startup ramp showed clean) and a sync frame takes ≤ 250 ms of
    it; the region's START has reached the Viewer.
  - **Rate limit:** 2 s after a skip; one within 30 s of the last doubles
    it, up to 16 s. A transport that refuses (its budget spent, a legacy
    connection) is not asked again that session.
  - **The new encoder** starts without holding the engine's queue
    (`VideoRegionEncoder.startAsync`: VideoToolbox makes its session on its
    own queue, which can take up to its 2 s start timeout, and answers on
    the engine's; an encoder without it starts inline, as before, and a
    wrapping encoder must forward it). One at a time (`genSkipPrep`; one
    that hasn't answered in 3 s is given up). Never for a region whose
    encoder can't run beside a second one
    (`supportsConcurrentReplacement` false: Glass Act's AV1, whose start
    takes the process's one Metal encoder from the stream running on it).
    Its replacement would leave the region without video whenever the skip
    then didn't happen (a refused restart, a skip no longer due). Nothing
    of the skip happens until it answers, and the old stream goes on
    meanwhile. Then the skip is judged again from scratch on what the
    transport says now: the same region, generation, rect and codec, not
    paused, not past its quiet limit, and still due. Otherwise the new
    encoder is stopped and nothing changes
    (`videoGenerationSkipsAbandoned`).
  - **Claims** stay as an upgrade's (`collectUpgradeClaims`), plus the tiles
    whose last REVEAL the Viewer may not have got (`revealStreamOffset` past
    what it acknowledged): gone with the old stream, they may still show its
    video, so the skip marks them unrevealed (`overlayUnrevealed`, INV-3)
    before anything reads the claims, with or without selective claims. The
    new generation's first frame claims them and the handoff reveals them
    again on the new stream; a dissolve before that first frame repaints
    them as any unrevealed tile (its STOP, its repaint, and
    `reclaimOverlaidTile` for one that reverts before its repaint goes).
    Earlier STOPs and REVEALs reached the Viewer with the region's START.
  - **Chroma** (Wave 7.5) stays the region's: a 4:4:4 region's new encoder
    is asked for 4:4:4 before its start, and if it refuses, `regionChroma`
    becomes `encoderRefused` and `onVideoCodecChanged` fires again.
- While the viewer has paused content (§4.10) the region idles: nothing is
  encoded and it doesn't dissolve, so resuming continues it.

**AV1 encoder** (`HybridRegionEncoder`, Glass Act's own: the Metal kernels
and the Rust closed loop, `GlassActHybridVideo`). It aims where libaom
aimed, so the two compare at equal targets: 40 % of the same base bitrate
and link cap as HEVC (60 % under smooth motion), the same quality ladder,
the frame-QP ceiling mapped to libaom's quantizer scale and on to qindex
(34 → 42 → 168; smooth motion's ceiling quantizer 60, qindex 240).
`HybridRateController` picks each picture's qindex, budgeting by capture
time; a key frame may spend 2.5 s of the aim and at most 1 s of the link,
with its base cost predicted from the picture's spatial complexity
(`AV1HybridEncoder.Picture.keyComplexity`, strided 2D minimum gradient on
Y + 0.75 × (U + V)) and a bounded online residual so dense photos don't
overshoot a thin link while text stays crisp under the 3 Mbit/s startup cap.
BGRA → I420 (full range, BT.709, as its sequence header says) on the
engine's queue; the encode runs on the encoder's own queues and threads,
one delivery per submit, one encoder per process. It spends a third to a
half of libaom's bytes at PSNR within 1–2 dB of it, and more frames get
through a 6 Mbit/s link (BENCHMARKS "the hybrid as a live video encoder").
- **The change map.** Each frame goes with a map of its 64×64s that changed
  since the frame the engine passed before (`encode(…changed:)`; nil for a
  stream's first). The engine builds it from the region's own tile
  comparison (extraction's diff against the last region frame), not from
  dirty rects, OR-ing every tick's changed tiles until a frame is passed, so
  frames it skipped are covered. The AV1 encoder's copy finder then compares
  only the 64×64s marked (`AV1HybridEncoder.Picture.changed`). That relies on
  the conversion being local, which `ConversionLocalityTests` checks. The
  adapter drops the map after a frame that didn't reach the stream. A 64×64
  wrongly marked unchanged would be copied stale until it changes again or
  its tile is handed off (debug builds of the encoder check every one).
  HEVC ignores it.

**libaom** (`AOMRegionEncoder`, vendored; the Host's AV1 before Glass Act's,
kept unused): realtime speed 9 with screen tools, CBR with a one-second
rate buffer, no dropped frames, key frames on demand (up to 15 average
frames each), at most 8 threads, arm64 only. It aims as above (at 100 % CBR
spent the link exactly and bursts made the send gate drop frames). BGRA →
I420 on the engine's queue, the encode on its own queue; one delivery per
submit. Against HEVC it was a sharpness and latency choice, not a bandwidth
saving (BENCHMARKS "AV1 back, as a Viewer opt-in").

**HEVC encoder** (`VTHEVCRegionEncoder`):
- Realtime, no B-frames, IDR only on demand, capture-time PTS. While the
  link has room (`linkRoom`), a frame's stamp runs at most 70 ms past the
  last one's (`videoPTSGapCapUS`, `setPTSGapCap`): VT spends its bitrate
  over presentation time, and a frame after a second of gate skips spent a
  second's bits (1.3–4 MB on a 15 Mbit/s path, each 1–3 s of the link, the
  gate skipping that long again). Stamps then run behind capture time by
  the capped gaps' excess, so the frames after a gap keep their spacing
  (`VideoPTSClock`). A thin link keeps capture time: there
  frames ≤ 5 fps need their time's bits (BENCHMARKS "Soft video for
  minutes").
- **Stamps after an idle spell** (fork, Wave 11.5; `videoIdleStamps`,
  `RuntimeToggle.hostVideoIdleStamps`, an A/B, off by default): an HEVC
  region's frame that ends an idle spell — at least 200 ms since its
  encoder last got a frame (`VideoIdleStamps.minGapUS`), none refused
  meanwhile by the send gate or a full encoder (`regionFrameRefused`), not
  forced — is stamped one frame (16.7 ms) past the frame before it, and
  every later stamp runs that spell less a frame further behind capture
  time (`VideoIdleStamps`, applied by the engine to the time it passes
  `encode`, so a wrapping encoder needs nothing new). VT reads its budget
  and the frame rate from the stamps: given the spell's seconds, a click
  under an idle 4K region came back 190–355 KB and took 45–50 ms (p50) to code
  (M5 Max, clicks 250 ms to 2 s apart; the Studio's live `venc` was 36–43
  ms on such clicks), against ~15 KB and 15–17 ms stamped a frame on
  (BENCHMARKS "The HEVC encoder's first frame after idle"). Nothing on
  the Host's side goes cold in the spell — no session is made, no pool
  buffer allocated, no property set — and no frame is sent to keep the
  encoder busy: the frame is slow because its stamp tells VT it has time.
  The trade: the click's frame gets a frame's bits, not the spell's (its
  changed area 1–3 dB PSNR lower until the handoff's lossless records).
  Forced frames (a re-sharpen, a sync answer, a stream's first) keep
  their time's bits, as does a frame after a refused one (the thin-link
  rule above); 24 or 10 fps content keeps its spacing.
- `MaxAllowedFrameQP = 34` is the quality floor.
- The motion scale (fork, Wave 10A, §15; `motionScaleLadder`, an A/B, on by
  default since Wave 11.6): with the Viewer's caps bit 30 (`videoReducedHEVC`) the session
  codes `setMotionScale`'s share of the region each way (`codedSize`: even,
  ≥ 64), VT scaling each region-size frame down itself (averaging,
  `PixelTransferProperties`), and the Viewer's `VTRegionDecoder` decodes a
  stream whose parameter sets are smaller than its region either way (block
  padding only ever makes them larger) at the region's size
  (`scalesToRegion`, as for reduced AV1). The level comes
  from `MotionScaleLadder`, judged on whether the motion fits the link it
  measured, not on the room bit (Wave 11: a 5G link at 7–12 Mbit/s always
  has room while 4K motion wants 30–50). The capacity
  (`motionFitCapacity`) is the Viewer's recent queued-span reading, else
  the rate controller's cap (its measured drain); what the Viewer saw
  delivered only ever raises it (a queued reading under-reads a link in a
  stall; a quiet desktop's trickle isn't the link); none on a fast link (the LAN
  guard: no cap, the headroom unlock in force, the controller at its
  ceiling, a delivery over 28 Mbit/s at any time in the last minute — live
  home Wi-Fi read 13.5 then 8.6 Mbit/s queued while it had delivered 50 —
  or a capacity over 28 Mbit/s), which never steps down. When the encoder's frames at the
  captures' own rate (24–60 fps) want over 1.3 × the capacity and the gate
  skips over 30 % of the captures for the network, two such windows (one
  over 4 × the capacity; over 8 Mbit/s only while the region is still
  moving, a change of 32 tiles or more in the last second — Wave 11.5: a
  1.5 s scroll's one gate-starved window, judged after the scroll stopped,
  doesn't repay the step's sync frame) step down —
  straight to the largest of 75 → 67 → 50 → 33 %
  whose frames would fit 0.8 × the capacity when the Viewer read the link
  at least twice lately, else one level — with a 3 s dwell. Under an app's
  ceiling (`motionScaleCeilingPercent`) the frames are coded at the lower
  of the two: demand is judged at that scale, a step down goes below it and
  a step up only where it raises it, so every step changes the pixels; 50 % only at ≤ 5 Mbit/s, 33 % at
  ≤ 1.5, so 5G stops at 67 %; and only on a window with a fresh observation
  of the link (a backlogged video window's drain or a receiver-reported
  queued span; never a queue-delay cut alone). Back up one level only once
  the frames go out with few skips for 5 windows and the next level's would
  fit under 0.75 × the capacity (on a fast link, few skips alone), 8 s
  after the last change. Wave 13A, a full encoder, on any link (a fast
  one too): when the encoder was full for at least 3 captures and over
  30 % of those it was offered (`noteEncoderSkip`, the engine's
  `videoEncoderFullSkips`), two such windows in a row step down one level
  a 3 s dwell, to 50 % at most (`maxEncoderLevel`); never over budget, so
  no relief (live, an M4 Mac mini's 6K over a LAN: `venc` 84–93 ms,
  8–11 fps, input → update up to 4.3 s at 100 %). A step up then also
  needs the encoder's skips under 5 %. A window without encoder skips is
  judged as before. A new
  level is a new encoder in place (`rescaleRegion`, as a codec upgrade: a
  new generation's START and a sync frame, no STOP, nothing repainted),
  started off the engine's queue (`startAsync`) while the old one serves,
  and swapped only if the region, generation and wanted scale still match;
  a sync frame the gate refuses is owed (`generationSkipSyncOwed`) and sent
  by the next capture, or by `tick` every 250 ms on a still screen. A
  region forms at the level in force; one forming after 10 s without a
  region, or on a fast link (the LAN guard), starts the ladder over —
  unless a full encoder stepped it (`encoderScaled`: the geometry's
  encoder is as slow then; a new geometry is a new engine and ladder). One
  forming on a link the Viewer read at least twice lately at 5 Mbit/s or
  less (Wave 12B, `formThin`) forms at the deepest level that capacity
  allows (50 %, 33 % at ≤ 1.5), never above the ladder's: a 4K region's
  sync frame at full size (~1.3 MB) is ~5 s of a 2 Mbit/s link, so on LTE
  each re-formed region was all sync frames and the ladder never had a
  window to judge. A session's first region forms before any reading (its
  capacity is then the startup ramp's cap) and stays at full size. A generation
  skip's encoder keeps the scale. For 6 s after a live region's rescale
  step (`lastMotionStepUS`; a region that forms thin isn't one), or while
  that step's encoder starts, the resolution rung's video and link rules
  start over each second (its ACK-delay rule counts on).
  An app may set a ceiling (`motionScaleCeilingPercent`: darko-display's
  Compressed mode, instead of halving the capture). Lossless tiles,
  pointer and geometry stay at full size.
- Thin-link motion relief (fork, Wave 10A; `thinLinkMotionRelief`, an A/B,
  on by default since Wave 11.6): once `MotionScaleLadder` judges the live region over
  budget (the link-fit rule above, whatever the room bit), its encoder gets
  a 50 ms stamp-gap cap (frames after skips no longer get the skipped time's
  bits; it wins over room's 70 ms) and a frame-QP ceiling of 38 (40 under
  prefer smooth motion; not on a region the motion scale has stepped down,
  which would soften it twice), held while the motion lasts and lifted once
  the region has been still 1 s, dissolves, or the link reads fast (the LAN
  guard).
- The thin-link held settle (fork, Wave 11; `thinLinkHoldVideo`, an A/B, off
  by default): while the link's measured capacity is under 20 Mbit/s —
  measured lately: a receiver's capacity reading or a backlogged window's
  drain in the last 10 s, never the startup ramp's cap or a backoff on the
  queue's delay alone (Wi-Fi jitter) — a
  region's quiet limit has a floor of 215 ticks (~5 s by the wall-time rule,
  darko-display Compressed's `holdVideo`), raised on a live region when it
  comes into force and never lowered under one: its lossless settle waits
  past the motion, in any mode.
- Bitrate is set by `VideoRateController` (§4.9). Quality levels 0–3 step it
  by about 0.66× each. The base (before the level and the link cap) is
  ~0.2 bpp at 60 fps, at most 36 Mbit/s (`setBitrateCeiling`: 80 Mbit/s
  while the LAN headroom unlock holds, §4.9).
- Bursts: under a link cap, `DataRateLimits` of 1.5 × the target over 1 s
  (an average alone lets VT spend seconds of link time on one detailed
  frame). With no cap (`vcap none`: the startup ramp ran past the ceiling,
  video never backed up) only the average binds, unless the burst bound is
  on (fork, Wave 10B; `videoBurstBound`, `RuntimeToggle.hostVideoBurstBound`,
  an A/B, off by default; `boundsUncappedBursts`): then 1.5 × the target
  over each 100 ms (`dataRateLimits`), so a detailed frame can't take a
  large share of a second's bits at once into a Wi-Fi radio's queue
  (live, 6 GHz: typing over a playing video). A cap coming or going sets the
  window again at the same target.
- Session reuse (fork, Wave 10B; `videoSessionReuse`,
  `RuntimeToggle.hostVideoSessionReuse`, an A/B, off by default). A region
  that dissolves quietly (not a lost stream, a stalled encoder, suppressed
  video) whose START went and whose encoder never delivered empty parks
  the encoder (`VideoRegionEncoder.parkStream`) when it can keep its
  session (`canReuseSession`: VideoToolbox's HEVC with no encode error
  reported since it started; every other encoder is made anew). The next
  region on the same codec, size, motion scale and chroma restarts it
  (`restartStream`) instead of making one: no `VTCompressionSession` to
  create through the encoder service, which `start` waits for on the
  engine's queue (~50 ms at 5K). The new stream is a new stream in every
  other way: a new generation, its first frame the forced IDR every
  formation submits, its parameter sets in VIDEO_START again (the config
  is claimed per stream), frames the parked stream still had in VT never
  delivered (each stream's own epoch), and rate control as a new encoder's
  (quality level 0, no link cap, the last stream's `DataRateLimits` lifted,
  the default base-bitrate and frame-QP ceilings, no stamp-gap cap, and the
  average bitrate set again, which resets VT's rate control). The lift is
  synchronous: only once VT took it does the encoder count the limits gone,
  and if VT refuses, the restart fails and the region gets a new session,
  which has none. A restarted session codes a frame not forced from the
  last stream's pictures, so the stream never opens on one: the formation
  owes its sync frame (`generationSkipSyncOwed`, as a rescale does) until a
  frame goes to the encoder, so a submit the send gate refuses leaves the
  next one (a capture's, or `tick`'s) forced; and a restarted stream's first
  frame that isn't one (an encoder that didn't honour the forced IDR) is a
  failed delivery, as an empty one is (no START with it, parameter sets or
  not): a new encoder takes the region at once. Its stamps
  run one frame (16.7 ms) on from the parked stream's last
  (`VideoPTSClock.restart`): the seconds between two regions would
  otherwise be the IDR's budget. A size, scale or chroma
  change, or another codec first in line, never reuses; a region on
  another encoder frees the parked one, and one unused for 30 s
  (`videoSessionParkUS`) is stopped. A restarted session whose stream's
  first frame fails (`kVTInvalidSessionErr`: it died parked, as across a
  sleep) is replaced at once by a new encoder under the same generation,
  its START not gone yet (`recreateReusedRegionEncoder`), not after the
  30 empty deliveries that dissolve a region. A wrapping encoder forwards
  the three calls (darko-display's `BitrateCeilingEncoder` does).
- Main 4:2:0, or Main 4:4:4 (fork, Wave 7.5, §15) when both sides offer
  `videoHEVC444` (§3.8) and the link has proven the headroom as the region
  forms (`HEVC444Headroom`: ≥ 60 Mbit/s delivered in the last ~10 s, no
  queued capacity reading under that in the last ~60 s, and a standing
  queue under 30 ms). The engine asks the encoder before `start` (and a
  4:4:4 region's generation skip asks its new encoder again)
  (`VideoRegionEncoder.setChroma444`), never mid-stream; refused
  (`chroma444Active` false), the region runs 4:2:0. The cold start's region
  forms before any reading, so it is 4:2:0. Full-resolution chroma keeps
  coloured text sharp under video (1-px red/blue columns at QP 18 on an M5
  Max: 20 against 238 of |dB| + |dR| a pixel, `HEVC444VideoToolboxTests`).

**Submission** (newest-wins): a frame is submitted only while the encoder has
fewer than its `maxPendingFrames` pending and the rate gate passes. The limit is
2 unless the encoder says otherwise (at most `videoPendingFramesCap`, 4).
Glass Act's AV1 and HEVC wait for 3: with 2, neither keeps its pipeline full at
5K with 60 fps of changes (BENCHMARKS "three frames waiting"). A frame waiting is
latency only while the encoder is behind.
- A backlog skip with the encoder *not* full counts as bandwidth pressure. It
  steps the quality ladder: one level per 30-frame window if ≥ 1/3 of the
  window was pressured, and back after 4 healthy windows.
- The viewer's QUALITY message bounds the level: a downscaled presentation
  raises its minimum, and a quality floor of n (1–3) caps it at n.
- **Prefer sharpness** (QUALITY `preferSharpness` = 1):
  - Under pressure, the level holds and frame rate absorbs it instead: the
    send gate skips frames, newest wins.
  - With headroom, the frame-QP ceiling drops from 34 to
    `sharpMaxFrameQP` (28). It goes on after `sharpHealthyNeeded`
    pressure-free quality windows in a row (4 at first) and comes off at the
    first pressured window.
  - Each fall-back doubles the next wait, up to 64 windows, so a link that
    can't carry it settles at 34 instead of flapping.
  - A re-formed region starts under whichever ceiling is in effect, and
    turning the preference off restores 34 and the first wait.
  - While the LAN headroom unlock holds (§4.9) its ceiling, 27, is in force
    whatever the preference; when it ends, the preference's again.
- **Prefer smooth motion** (QUALITY preference 2, to a host advertising
  caps bit 3): while the link has no room (`LinkRoomPolicy`, the judgement
  the AV1 choice uses), the frame-QP ceiling loosens from 34 to
  `smoothMaxFrameQP` (38); once it has room, 34 again. On 2–3 Mbit/s links
  that delivers about 2× the frames on photos and cuts scrolling's queue
  delay, for softer moving content. It follows the link, not pressure, so
  the smaller frames can't switch it off themselves. A session starts
  without room, so the first second or two of a fast link runs at 38.
  - The encoder makes its own trade on top (`setSmoothMotion`). HEVC's is
    the ceiling alone. AV1 swaps the mapped ceiling for libaom quantizer 60
    and aims at 60 % of the target instead of 40 %: the looser ceiling
    shrinks frames so more get through, and the higher aim buys back most
    of the sharpness that costs.
  - With AV1 negotiated, the session runs AV1 on a thin link too (above).
    A region already formed on HEVC keeps it until it dissolves, so the
    viewer sends its stored QUALITY right behind HELLO_OK, before the
    first region forms, with scale 100 until its window lays out.

**Overlay:**
- The viewer decodes into an overlay buffer, never into the canvas.
- On dissolve, STOP carries a **reveal bitmap**: tiles whose last frame hash
  equals `ackedHash` return to the canvas for free. The rest are repainted
  through the tile path, except a handoff record still in flight with the
  tile's current content: it is newer than every frame that claimed the
  tile, so it lands instead of going again (a loss times out into the usual
  cold repaint).
- A region whose START never went (its first frame still behind the send
  gate, or failed) never reached the viewer: its dissolve sends only the
  tiles that changed, not the whole region.

**Per-tile handoff:**
- Frames carry claims (§3.7). A generation's first frame claims every tile —
  except for a region formed mid-session (`computeFormationClaims`), whose
  first frame claims only the tiles not provably exact on the canvas: never
  ACKed, its current content not the ACKed one, a send still in flight (an
  A→B→A revert), or a claim already pending. Two more are claimed whatever
  their hash: a tile the viewer may still show an earlier region's video on
  (`overlayUnrevealed`, below), and a tile an unacknowledged SCROLL wrote
  (its ACKed hash is the host's mirror of the op until the SCROLL_ACK
  verifies it). The rest show their exact canvas copy and never go to video
  unless they change, so still text beside the motion never softens. A cold
  start's region claims every tile. A new stream for a live region (a codec
  upgrade, `collectUpgradeClaims`) claims what the old stream still shows or
  owes: tiles that may show video, pending claims, the claims of frames left
  in the old encoder, and the formation's own claims if its first frame never
  went.
- `overlayUnrevealed` is the viewer's side of a claim, which outlives the
  region: set by every claim, cleared only when the overlay is known gone
  there (a REVEAL or a STOP's reveal bit sent, or a confirmed lossless copy
  at least as new as the claim). A dissolve leaves a tile that changed under
  the video on its last frame until a newer record lands. If the tile reverts
  to its ACKed content before that record goes, it no longer qualifies, so it
  is marked cold (`reclaimOverlaidTile`) and an absolute copy goes out. A
  region whose START never went sends no STOP, so it reveals none of these
  tiles by matching.
- A scroll repair (a SCROLL_ACK that skipped tiles or fails its digest, or
  an entry evicted unacknowledged) that makes an unclaimed region tile
  unknown gives it a pending claim (`claimRepairedRegionTile`): the region
  would otherwise hold its cold repaint off until the dissolve.
- Until a SCROLL is acknowledged, the tiles it wrote (`scrollUnconfirmed`:
  their ACKed hash is the host's prediction) get no free reveal. The SCROLL
  rides the control stream and REVEAL and STOP ride the video stream, so a
  late SCROLL would let a reveal show the pre-scroll canvas. The handoff
  keeps those tiles on video until the SCROLL_ACK; a dissolve repaints them
  absolutely (cold), and the repaint beats the SCROLL whenever it lands. The
  mark clears on that SCROLL_ACK, on eviction, or when a confirmed copy at
  least as new as the SCROLL lands.
- A claimed tile that has been still for 1 s (250 ms under the fast focus
  settle, below) hands back in one of two ways:
  - **REVEAL**, which is free when the canvas already holds its hash;
  - or a **lossless record** through the tile path, whose seq beats the claim
    stamp. This one is gated: no large update for 2 s, and a real change
    within the last 1 s — or a costly still period, or the fast focus
    settle (below).
- So is a tile whose newest change no delivered frame carries (its claim
  still pending: the frames behind the send gate when the motion stopped).
  It shows its canvas copy, older than the screen.
- If a tile is re-claimed within 10 s of its record, its backoff doubles
  (within 3 s after a costly still period: a held region carries scroll,
  read, scroll, and a record that kept its tile exact for seconds wasn't
  thrown away; a slideshow's 2 s pages still back off). A costly still
  period's record waits out the backoff only up to the region's quiet limit
  (2.1 s, or 6.3 s; held, the one the hold replaced): the dissolve would
  have repainted the tile by then.

**Small changes to an idle region** (fork, Wave 10B, byte-bounded in Wave
11; `idleRegionLossless`, `RuntimeToggle.hostIdleRegionLossless`, an A/B,
off by default). A capture whose dirty rects touch at least one and at most
256 tiles of a live region whose START went, no frame went to its encoder
for 200 ms (`idleRegionLosslessUS`) and none is still in it, with no sync
frame owed or asked for and no damage carried from skipped ticks
(`idleRegionChangeTiles`), sends those tiles as this tick's records instead
of waiting for a frame from an idle encoder (live: ~40 ms to encode, then
the handoff; a 512×384 click box, 48 tiles, showed at p50 124 ms by video
against 65 ms by records), when:
- its records fit the byte budget (`idleRegionRecordsFit`): the tiles at the
  send governor's per-tile estimate (`admissionEstimate`, §4.9: what the
  tile path's records have been costing, RAW-sized until it learns, and the
  charge they will be admitted at) leave within 100 ms
  (`idleRegionLosslessBudgetUS`) at the governor's rate. About what a cold
  frame takes to show: past it, on a thin link or with tiles the governor
  knows as costly, the frame shows first (`idleRegionOverBudget`), and its
  handoff records follow it anyway. On a constrained link — the governor's
  rate, or the user's cap, under 20 Mbit/s (`idleRegionConstrainedRate`) —
  a tile is charged at least 2 KB (`idleRegionThinLinkTileFloor`,
  `idleRegionTileCharge`; Wave 11.5): right after typing the estimate is
  what text costs, a few hundred bytes, and one noisy capture (a photo
  popup, a thumbnail) of up to 256 tiles would pass at it and burst many
  times the 100 ms of a thin link (RAW, 16 KB a tile) before the estimate
  learned. 2 KB is four times a VP8L tile of text or UI (381–501 B on the
  `dumptiles` corpora): at 16 Mbit/s a 48-tile click box (96 KB of 200 KB)
  still goes by records and a 150-tile popup (300 KB) is a frame; at 20
  Mbit/s and over (a LAN, good Wi-Fi) the learned estimate stands, so a
  150-tile dialog of UI goes by records there;
- a change of 32 tiles or more had no other that large go by records within
  200 ms (`lastLargeIdleRouteUS`: 32 or more tiles the region's diff
  confirmed changed and the records carried, not a damage rect's box). A
  second is motion — a scroll, an
  animation, a sheet sliding in — and goes as a frame, as a busy region's
  would (`idleRegionMotionOnVideo`); smaller changes (typing, a caret, a
  spinner) aren't counted.

The ceiling of 256 tiles (`idleRegionLosslessMaxTiles`) is a megapixel — a
menu, a popup, a dialog; more is a window's or a page's change — and
`webpTileLimit` (320) less a fifth for the tick's other tiles, so the
change keeps VP8L (the tick's gate is all-or-nothing). They join the
tick's candidates past `videoHolds` (a tile an unacknowledged SCROLL wrote
excepted) and qualify, encode and pack as any fresh tile. The region's diff
(`diffRegionTiles`) leaves the tiles this tick's batch carries
(`routedRegionSeq`) unclaimed, and the frame is skipped when they were all
the change and nothing forces one (`idleRegionFramesSaved`); the change map
carries them to the encoder with its next frame, which doesn't claim them.
- INV-3: no claim can land after the records with older content: no frame
  is in the encoder, and a later frame encodes the region as it is now. A
  record's seq is at least every earlier claim's stamp, so it wins the tie
  at the Viewer (§1 INV-2) and shows exactly (INV-8); its confirmation
  hands the tile back as a handoff record's does (`noteExactCopyConfirmed`),
  and a dissolve keeps it in flight (`keepBits`). Lost, it times out cold as
  any record, and since no frame carried the change and no handoff pass
  would send it before the dissolve, the tile is owed a handoff record at
  once (`routedRecordSeq`, `repairLostRoutedRecord`): its absolute repaint
  goes by the tile path while the region lives. The same goes for one the
  Viewer received but didn't apply (DELTA_NACK, §4.4), before or after its
  batch's ACK, unless a newer send owns the tile. A tile the next frames
  change again is video's again.
- Counted as a frame of it would be: under 32 tiles quiet, so typing still
  dissolves the region (`regionQuietLimit`, or at once once exact); 32 or
  more, activity.
- What the records really cost (Wave 11.5, `idleRegionLosslessBytes`, the
  `ab` group's `idle_ll_bytes`): the pack notes each tile's record bytes on a
  tick that routes (`routedRecordBytes`: each fragment's record header and
  payload, `DatagramPacker.recordSize`, not the datagram headers they
  share), and the region's diff adds them for the tiles it confirms the
  batch carried, the ones `idleRegionLosslessTiles` counts.

**Settling a still region** (`settleStillRegion`): once the region has had
no change of ≥ 32 tiles for 1 s, a pass runs from `tick` while no capture
comes (`serviceStillRegion`, ~30 Hz, after 100 ms without an encode tick; a
still screen sends no captures, and the app's drain ticks run only while
tile work waits). It reveals what the canvas holds, and once per still
period judges the settle's cost: the still tiles' repaint (tiles left × the
session's mean bytes a tile ÷ the governor's rate, as the transport paces it
now) and a re-formation's keyframe (the session's mean sync frame ÷ the
video stream's rate: the link estimate, else the video gate's; unknown, it
doesn't count). If either takes ≥ 0.5 s the settle is costly (a WAN;
measured cost, not RTT):
- its still tiles go back by lossless records from 1 s on — owed tile work,
  paced by the governor, which also wakes the app's drain. None are
  scheduled while the path holds a standing queue ≥ 60 ms, read when they
  would be scheduled: with nothing of the session's queued (no open batch,
  no datagram or video waiting to send) there is nothing to wait for;
  otherwise the governor's current reading, else video's, else none. (A
  reading frozen at the last capture once held every record back for the
  whole hold.);
- the region dissolves at its quiet limit as before; its repaint finishes
  what the records started, and records in flight then land instead of
  going again (Overlay). The `region settle` trace carries the records
  scheduled and blocked and the gate's reading.

The hold (`settleHold`) is off by default: on the hotspot rig it settled
later than the dissolve's repaint (its re-sharpen and its records competing
with live video) and fired the thin-link rung on a 15 Mbit/s link
(BENCHMARKS, Wave 2b). With it on, a costly still period also:
- sends one re-sharpening keyframe first when the records take ≥ 1 s and
  longer than that keyframe (not before the session has measured its tile
  sizes; the video rate unknown, the keyframe is costed at the tile path's);
- holds the region (on a codec the link still allows: a loss of room waits
  for the next region, and the hold would put that off; nor is it
  re-sharpened then): its quiet limit is out of reach for 30 s of wall time
  after its last motion (`settleHoldUS`), so the next motion continues it
  (no re-formation, no keyframe), and its eventual dissolve finds every
  tile exact. A hold that stops converging ends early: not exact, and
  nothing scheduled, revealed or confirmed since the region last changed for
  as long as the quiet limit it replaced (records the gate never lets go, a
  link that confirms nothing). The region then dissolves as it would have
  without the hold.

On a cheap link (a LAN: both well under 0.2 s) the region dissolves at its
quiet limit as before, its revealable tiles back at 1 s; any link ends a
region at its first small change once every tile is exact (Lifecycle).

**Fast focus settle** (Wave 7.3; `fastFocusSettle`, on by default since Wave 9:
`RuntimeToggle.hostFastFocusSettle`, `glassact.host.fastFocusSettle` or
`GLASSACT_HOST_FAST_FOCUS_SETTLE`). On a cheap link the tiles a still region
can't reveal wait for its dissolve: live (Build 7, 4K, a clean LAN) the
lossless repaint started ~2.2 s after the motion stopped, the text soft until
then. With the toggle on, a still region on a path with proven clean headroom
starts its handoff 250 ms after its last change (`fastSettleStillUS`):
- It engages once per still period (`engageFastSettle`, from `tick`'s pass
  or an encode tick's) only with: a standing-queue reading of at most 25 ms
  and none over it (the tile governor's, video's standing one, the network
  queue now: `fastSettleQueueUS`; no reading at all is no proof); nothing of
  the session's waiting to send (video backlog, the datagram pacer); nothing
  held back (§4.9) for 250 ms; and a settle that isn't costly, neither as
  judged (above) nor by the same measure (`settleCost`) at that moment, every
  tile still on video or owed counted as pending. A costly judgement ends it.
- A tile still for 250 ms then hands back as one still for 1 s would, under
  the same guards: REVEAL only where the canvas holds its hash and no
  unacknowledged SCROLL wrote it, else a lossless record. A record waits out
  the tile's whole backoff (uncapped), so a tile video keeps re-claiming
  isn't sent again and again.
- Records go in waves, nearest the viewer's focus first: the tile under its
  pointer (the last INPUT move, click or scroll), else the middle of the
  region's latest change (its tiles changed at or after the last change of
  ≥ 32). A wave is the owed work the governor admits in one tick
  (`owedBurstUS` of its rate at its per-tile estimate), scheduled as owed
  tile work (`handoffDue`), so it leaves whole and paced. The next is
  scheduled once all of it has left (in flight, confirmed, or no longer
  owed; or after 200 ms), and only while no reading over 25 ms stands and no
  video waits to send. The order is a counting sort by squared tile distance
  over preallocated scratch, rebuilt when the focus moves.
- Its records are settle work (§4.3 step 6: VP8L at the settle cap). The
  region then dissolves as before, at its quiet limit or its first small
  change; exact by then, its STOP reveals every tile and repaints none.
- A forming tick's own records hand back the tiles they carry (they win the
  tie with the forming frame), so motion that goes on over those tiles backs
  their next record off (2 s): those still wait for the dissolve.

**Thin-link settle budget** (Wave 10A; an A/B, `thinLinkSettleBudget`,
`RuntimeToggle.hostThinLinkSettleBudget`, `glassact.host.thinLinkSettleBudget`
or `GLASSACT_HOST_THIN_LINK_SETTLE_BUDGET`, off by default;
`HostEngine+ThinLinkSettle`). Live (an iPhone hotspot, 4K, the link measured at
~3.25 Mbit/s) the governor paced a dissolve's 2,026-tile repaint at 0.79–0.95 MB/s,
about twice the link: input and video queued behind it (SRTT 88 → 360 ms, input →
update 575 ms), and a region re-formed ~2 s later with the repaint still in
flight. With the toggle on, on a *thin* link (nothing changes otherwise):
- **Thin.** The link has no room (`LinkRoomPolicy`, above), the session has at
  least two capacity readings (`LinkEstimate` queued spans, §4.9: a Wi-Fi
  session's first readings went 2.3–2.9 Mbit/s in a startup stall before 26.7), and
  `thinLinkBackgroundShare` (55 %) of the *fresh* capacity is under the
  governor's rate. Fresh: the last 10 s of readings (`recentCapacityBytesPerSecond`),
  else the newest in the minute, raised to what was delivered in the last 10 s
  if that's more; never the minute's peak, which a link that stepped down
  (12 → 2 Mbit/s) reads for 60 s.
- **Background budget.** While input (any INPUT, a move too, or text) or video
  (a live region, or one dissolved) was within 2 s, the owed pass's background
  tiles — a dissolve's repaint (its unrevealed tiles, until a copy is
  confirmed) and handoff records (`handoffDue`) — spend a bucket of their own,
  refilled at 55 % of the capacity, holding 100 ms of it, starting empty, and
  charged the bytes packed. Its deferrals aren't the governor's (no growth, no
  `hostLimited` reading of its own pace) but count as pending work. Only those
  tiles wait on it: fresh tiles (typing, the cursor's damage) never do, nor does
  other owed work (a carried tile, a loss repair of anything else). A full scan
  (`dirtyRects` nil: the app's drain ticks on its retained frame, a capture
  without rects) makes every candidate fresh, so its background tiles go to the
  owed pass first (`demoteUnchangedThinBackground`): a handoff record always (its
  tile is still by the region's own diff; its churn baseline is from before the
  region formed), a repaint tile unless it changed since the dissolve observed
  it — one typed into stays fresh. Once the activity is 2 s old, a repaint the
  budget was pacing doesn't snap free: the bucket keeps its debt and its rate
  ramps over 1.5 s to `thinLinkRelaxShare` (80 %) of the link, where it stays
  until the repaint lands (snapped off, the governor's rate queued ahead of the
  next click).
- **Nearest the focus first.** The owed pass goes by squared distance from the
  focus (the pointer, else the region's latest change: the fast settle's
  focus), whether or not the fast focus settle engaged; a counting sort over
  preallocated scratch each tick. With the toggle on (on any link), a pointer
  that hasn't moved for 3 s (`focusPointerParkedUS`) gives way to whichever
  came last of the latest input's change (a fresh tile that changed on a tick
  answering a key, click or text), the pointer and the region's latest change:
  typing with the pointer parked aside, the text. The fast settle's waves use
  the same focus.
- **Costed at that rate.** `settleCostInputs` takes the lower of the governor's
  rate and the budget's, so a still period and the fast settle's gate judge
  the repaint as it will run.
- **Re-form hold.** A dissolve whose repaint is costly at that rate
  (`settleCost`, ≥ 0.5 s) holds off any formation (all three paths) for 3 s of
  engine time (`thinLinkReformHoldUS`) while any of its repaint is
  unconfirmed; motion meanwhile goes by lossless tiles. Heavy motion ends it
  early: the second consecutive video tick whose fresh demand is over
  `webpTileLimit` (a scroll, a page swap; a saturated tick's sampled demand
  scaled to its rects) forms the region, which held would have gone as the
  governor's tile burst past the link. The re-form after it is past the
  re-form window, so it keeps the 2.1 s quiet limit (counted a quick re-form,
  its 6.3 s limit put typing's exact seconds later in replay).
  `thinLinkReformsHeld` counts holds that put a formation off (each once),
  `thinLinkHoldsBroken` the ones heavy motion ended.

**Re-sharpen:** a forced sync frame is sent once the region has been quiet for ≥ 1 s
and the last sync is ≥ 5 s old, provided either:
- the damage since that sync covers ≥ 1/10 of the region, or
- the bitrate cap has at least doubled.

…and only while something still keeps the region alive (an update of
≥ 32 tiles within the last 1 s, the record handoff's own test). A region
that nothing keeps alive is counting down to its dissolve, whose lossless
repaint makes it exact anyway; a keyframe then would be a full-screen
burst for a second or two of sharper video. The exception is a held costly
still period's one re-sharpen (above, `settleHold`): that region is held,
not counting down.

**Sync requests:** a SYNC_REQUEST (§3.5) from the viewer means its decoder
lost the stream (§5). The host answers with a forced sync frame on the next
serviced tick, even if the region didn't change.
- Only the live region's current generation counts. A request for another
  region, an older generation, or a region whose START hasn't gone out is
  ignored. A new generation starts on a sync frame anyway.
- At most one answer every 500 ms (`syncRequestMinIntervalUS`). A request
  inside that window isn't dropped: it waits, and any number of them
  coalesce into one sync frame when the window ends. Sync frames are the
  most expensive frames there are, and the request comes from the peer, so
  a viewer asking on every frame still costs at most 2 sync frames a second.
- Any sync frame answers a pending request, a re-sharpen included. The
  answer also counts as the region's last sync for the re-sharpen.
- The answer re-claims every tile the host believes shows video, because
  the viewer dropped the claims of the frames it couldn't decode. Tiles
  already back on their exact canvas copy stay there.
- The parameter sets don't change within a generation and travel only in
  START. The viewer rebuilds its decoder from them, so the sync frame alone
  is enough.

### 4.7 Lossless keyframes (`HostEngine+Keyframes`, `KeyframeApplier`)

**Encoding:** a rect is encoded as 8 parallel VP8L stripes (≤ 7 MB) and sent as
KEYFRAME on the reliable video stream. The covered tiles go in flight under
the keyframe's seq.

**Applying:**
- The viewer applies the keyframe tile by tile under LWW, advances `tileSeq`
  and sends KEYFRAME_ACK.
- The host then commits through the seq guard.
- Timeout is `max(5·SRTT, 2 s) + bytes/50`. A timed-out keyframe sends its
  tiles cold.

**Used for:**
- the cold start of video-less sessions (headless agents,
  `GLASSACT_TILE_ONLY`), behind a lossy first paint;
- the cold-start fallback when the video encoder fails to start.

**Transient lossy paints** (`KeyframeCodec` 3) are the cold-start first
paint. They blit without advancing `tileSeq` and are never ACKed.

### 4.8 Scroll, cache and DELTA

**SCROLL** (`HostEngine+Scroll`):
- **Detection** runs on heavy ticks of fresh damage only: ≥ 64 of the tick's
  own candidates (never owed tiles) that qualify *and* changed since their
  last observation (`lastObservedHash`, kept for lossless-only peers too).
  It searches the bbox of those tiles, and only when the bbox holds a
  scroll's minimum of settled tiles to verify against:
  - vertical: row-signature votes;
  - horizontal: column signatures;
  - 2-D drag: a 128×128 anchor probe, ±640 px. Not while a region is
    active. Three misses in a row back it off (100 ms, doubling to 800 ms);
    a hit, or a heavy tick after 250 ms without one, starts it over.
- **Verification:** every destination is memcmp-verified against the ACKed
  shadow, and the sources must be settled (INV-3).
- **Lossless scroll lease** (an A/B, `losslessScrollLease`, off by default): a
  verified scroll explaining ≥ 70 % of the fresh damage, its residual within
  33 ms of the tile governor's rate and VP8L's per-tick limit, holds video
  formation off for 250 ms (each such scroll renews it), so the uncovered
  strip ships as tiles and scrolled text stays exact. It ends on a search
  that finds no scroll, fresh tiles deferred or a saturated tick, a residual
  over budget, or a SCROLL_ACK skipping more than 8 tiles or failing its
  digest; video then forms as usual. The large-fresh-churn formation (more
  than `webpTileLimit` fresh tiles) is unaffected.
- **Emission:**
  - SCROLL goes on **control**, with its own seq. The residual batch gets a
    strictly newer seq.
  - The host mirrors the shift on its shadow, promotes the known destinations
    speculatively, and clears the in-flight slots in the rect.
- **On the viewer:** the shift is LWW-gated per tile.
- **Repair** comes in SCROLL_ACK:
  - destinations of skipped sources go cold;
  - a digest mismatch demotes the whole rect;
  - a scroll un-ACKed within 32 newer scrolls is demoted.
- Scrolls that overlap a video region are suppressed.

**Tile cache** (`HostTileCache` / `ViewerTileCache`, 4096 slots):
- Content-addressed by xxh64 on the host and memcmp-verified; slot-addressed
  on the wire.
- **Host side:**
  - A slot is reused only when it is quiescent.
  - A slot is REF-able only after its STORE commits.
  - A STORE commits on ACK, and only while the tile still owns its slot.
- **Viewer side:**
  - A STORE stores on receipt, regardless of whether it won the canvas LWW.
  - A REF is hash-guarded. A miss NACKs, and the host then unindexes the slot.

**DELTA:**
- The base must be ACKed with nothing in flight, and the payload carries the
  base hash.
- The viewer hashes its tile. On a mismatch it drops the record and sends
  DELTA_NACK.
- The host's `repairAfterDeltaNack` zeroes `ackedHash` and clears the slot
  under the seq guard, so the bitmap ACK for that send counts as stale.

### 4.9 Rate control and pacing

**`SendGovernor`** — a token bucket for tiles:
- The bucket holds 0.25 s of rate, clamped to 16 KB–16 MB. The minimum
  admits one RAW tile; a 64 KB minimum alone queues 1.75 s at 0.3 Mbit/s.
- **Automatic** mode:
  - Slow start at 2 MB/s. When the final HELLO round trip is ≥ 150 ms,
    start at 32 KB / RTT (floored at 32 KB/s) and shrink the initial bucket
    before the first tile batch. The handshake also seeds the delay baseline
    on these long paths, before tile traffic can build a queue. The round
    trip is the lower of the HELLO's and the transport's minimum RTT, and a
    path sample under 150 ms while still in that slow start lifts the rate
    to the usual 2 MB/s. With both ends in Wi-Fi power save, every
    handshake round trip carried a wake (~200 ms on a 37 ms path).
  - Double per growth step until the first backoff; after that, ×1.25.
    Steps wait at least max(200 ms, the tile-path delay EWMA), and growth
    also observes the 400 ms hold after a queue/loss decrease. A LAN still
    reaches 100 MB/s in about 1.2 s.
  - Growth happens only while the governor is the limit and the standing
    queue is < 20 ms. Standing queue is the minimum path delay in the last
    two 200 ms windows minus its 10–20 s baseline. A gap longer than both
    recent windows expires the old clean sample. The baseline still ages
    so a route change can be learned.
  - **Queue evidence.** A path sample counts toward the queue only if its
    datagram left once the path was proven awake (`pathSampleEvidence`).
    That means an ACK for a datagram of its busy stretch had already
    arrived, or it left 150 ms into the stretch, by which time a wake is
    over. A busy stretch starts with a batch sent while nothing of ours is
    in flight (no batch open, nothing in the pacer) and nothing left in the
    last 50 ms. Its datagram's departure is the transport's own stamp
    (`datagramHandoffUS`). A batch sent onto an idle path finds a dozing
    radio, and its whole delay, its minimum too, carries the 10–130 ms wake.
    On a still desktop that changes once a second, every change read as a
    building queue, and one reading cut the governor from 2.25 MB/s to its
    32 KB/s floor. Such a sample still reads a clean path (< 20 ms over the
    baseline: a wake only adds delay), a queue past 400 ms (no two
    radios' wakes make one), or anything no higher than the proven samples
    of the last 2–4 s read over the baseline (the path's jitter, awake or
    not; that spread ages out with time, not only with the next proven
    sample). In between it is ignored: it neither cuts nor prompts a
    decision. In slow start, an ignored sample that trailed a counted one
    of its busy stretch also holds doubling until its window passes: a
    queue builds behind a clean head (a 175 ms path's first flight doubled
    into its own queue, 0.53 → 1.33 s, without it), while a wake delays
    the head itself, and holding on those kept a LAN in power save at its
    4 MB/s start for a whole session of typing. The ignored part is at most
    a round trip or a wake per busy period; a path carrying our datagrams
    stays one busy period however they bunch.
  - A standing queue > 60 ms backs off to 0.9 × the measured delivery rate,
    unless that delivery is at least the rate with no loss in the last
    second (the link carried the rate: it holds);
    > 200 ms halves the rate, or drops to 0.9 × delivery if that's lower.
    Delivery is a reading of the link only while the governor is the limit,
    so it's measured over the current limited stretch (decisions with
    tiles deferred since the last), its last second at most. An
    app-limited sender's delivery is what it chose to send, and over a
    quiet screen the old 16-sample window spanned minutes of it.
  - App-limited (nothing deferred), a queue > 60 ms backs off ×0.9 only
    while the tiles delivered in the last second are at least half the
    rate; under that the queue isn't ours to drain and the rate holds (as
    `notOurs` does for video). On a jittery path, such as Wi-Fi power save
    where an idle path's latency swings 15–130 ms, cutting per reading
    walked a quiet screen's rate to the floor, which growth (limiting,
    < 20 ms) rarely wins back. A menu then went out over many ticks,
    torn (#143). A queue our own bursts build still shows as severe.
  - A large batch that times out mostly unconfirmed halves the rate and holds
    for 1 s. Under a stack that counts the packets it declared lost
    (rust/quic, `stackLostPackets`), only the unconfirmed datagrams it
    declared lost while the batch was out count: a stall's batches are late,
    not lost, and halving on each took a LAN to its floor.
  - **Stalls.** The viewer re-ACKs its newest batch every 100 ms for 5 s
    (§3.5), over an uplink a downlink queue doesn't touch. While those are
    due (an ACKed batch sent in the last 4.5 s), 400 ms or more without a
    word from the viewer is a stall of the path, not a queue: Wi-Fi holds
    both ways and lets what it held through in one burst at its end (a
    6 GHz LAN went silent 0.4–1.6 s at a time, 2026-12-05). A path sample
    of a datagram in flight across one (it left before the stall ended and
    is confirmed after) is ignored outright: every sample of the burst
    reads the stall's whole length, past the 400 ms that counts as a queue
    whatever its evidence, and on a sparse screen they were the only
    samples in the windows, so each stall cut as a severe queue (a LAN
    with one every few seconds sat at 0.03–0.2 MB/s).
  - Encode duty caps growth: none above 50 %, and ×0.85 above 75 %.
  - The floor is 32 KB/s.
  - The rate is an admission budget, not a capacity estimate: two open
    batches and other engine gates can limit actual traffic below it. The
    reliable cold-start keyframes (§4.7) do not use this tile bucket.
- **Capped** mode is a fixed 25, 50 or 100 Mbit/s (Host › Bandwidth).

**`PaceController`** sets the transport's datagram pacer, 0.25–120 MB/s, from
ACK-bitmap loss (under a stack that paces its own packets, the engine's pace
is the lower of this and the stack's share, below):
- loss > 10 % moves toward `pace × (1 − loss)`, at most halving;
- loss ≤ 2 % on a batch of ≥ ~42 ms of the pace (2 MB from the 50 MB/s start
  up) probes up by 1/16. A fixed 2 MB was more than any WAN batch, so a cut
  there was never won back.
- Loss is what the transport's stack corroborates, where it counts the
  packets it declared lost (rust/quic's `gq_path_stats`, read at a batch's
  send and at its resolution): unconfirmed datagrams count only up to what
  it declared lost meanwhile. An overflowing receive buffer or bottleneck
  drops packets the stack finds lost within a round trip or two, before
  the batch times out; a Wi-Fi stall leaves 50–80 % of a batch unconfirmed
  with nothing lost. A batch over 10 % unconfirmed and no more than that
  corroborated is a stall: it holds, neither cutting nor probing. Stall
  after stall had ratcheted the pace from 50 MB/s to its floor within
  seconds of connecting, and with it the stack's ceiling for video too
  (under 1 Mbit/s on a LAN). Without a stack count (InProc, the legacy
  tunnel) every unconfirmed datagram counts, as before.
- Its floor follows the tile governor: 2 × the governor's rate, capped at
  10 MB/s (a LAN's floor as before), never under 0.25 MB/s. The pace must
  never become the sustained bottleneck, and the governor's slow start
  (×2 a step) needs room to grow into. The fixed 10 MB/s floor was 5× a
  15 Mbit/s phone hotspot. The governor's ceiling is still `rate`; below
  5 MB/s it is at least twice the governor, so it doesn't bind there.
- The instant burst is ~5.2 ms of the pace, 32–256 KB
  (`DatagramPacing.burstBytes(bytesPerSecond:)`; 256 KB at 50 MB/s and up).
  A fixed 256 KB was twice the ~128 KB a hotspot's bottleneck buffers. The
  bucket earns bytes at the pace (fractions carried) and holds one burst.
- The host models the pacer as a GCRA (`notePacedBatch`): what the bucket
  held leaves at once and the rest at the pace. Path-delay samples subtract
  that departure and batch timeouts allow the serialization time. Spread
  over the whole batch, a thin pace's burst read the path ~40 ms short.
  Encode ticks wait while the pacer holds more than 20 ms of the pace, and
  never for less than one burst.
- **The stack's pacer.** rust/quic paces every 1-RTT packet at ~1.25× its
  bandwidth estimate (2.89× in startup), video and datagrams taking turns a
  packet each while both wait (`stackPacingRate`). Datagrams get its rate less what video is taking
  (handed in the last ~50–250 ms), never under a quarter of it, and the
  engine models departures, batch deadlines and the backlog gate at the
  lower of that and the loss controller's pace (`datagramPace`), refreshed
  every tick. At the loss controller's 50 MB/s, a batch's wait behind the
  stack's pacer read as path delay: on a 15 Mbit/s path the governor cut
  itself from 44 to 0.08 MB/s. On one connection QUICTransport's own bucket
  then steps aside, so the stack's pacer alone meters datagrams; two
  buckets in series beat. Path-delay samples start from when QUICTransport
  handed each datagram to the stack (`datagramHandoffUS`, a log of runs),
  so neither its ring nor stream bytes ahead on the stack's pacer read as
  path; the model above is the fallback. The governor's ceiling stays the
  loss controller's rate and the stack's own rate, so the stack keeps the
  room it needs to measure. While video sends, the datagrams' share caps
  the governor's rate, not its estimate (`SendGovernor.shareCeiling`).
  The ceiling stays on the whole connection, video included: it guards the
  viewer's UDP receive buffer, which video's packets fill as datagrams do,
  and the stack's own controller doesn't slow for loss. Once it moves only
  on corroborated loss it no longer binds on a stalling LAN (the rig's
  stall rows: the pace held at 50 MB/s), and lifting it for video changed
  nothing measurable there or on the hotspot rows (BENCHMARKS, Wave 3).
  Clamped to video's quarter, the estimate regrew ×1.25 a step for the
  dissolve's repaint once video stopped; now the rate is the estimate again
  as soon as video's send rate falls (under 16 KB/s with nothing sent, it
  has stopped). Under the share no deferral counts as a reading of the
  estimate, so it doesn't grow there; decreases act on the rate it caps.

**`VideoRateController`:**
- Measures drain rate in 250 ms windows. A backlogged window that drained
  under two packets measures nothing: the transport sent nothing for its
  whole length, its window full of packets no ACK came back for (a stall).
  Counted, a 1 s stall was four readings of 0 bit/s: the estimate lost a
  quarter a window, and the rung's thin-video rule halved a LAN's capture
  on "video drained 0.0 Mbit/s". A thin link drains every window.
- The send gate opens while the backlog is < rate × 60 ms. The encoder cap is
  0.85 × the estimate.
- It backs off when queueing delay is > 60 ms and probes when it is < 30 ms,
  with CUBIC-style recovery. The delay is the transport's SRTT − min RTT.
  A cut also needs the latest PING's RTT − the minimum PING RTT (when a
  PONG came within 2 s) over 60 ms: SRTT stays high for ~20 s after a
  burst drains and would keep cutting a starved stream. Growth doesn't use
  the PING: one reading can land between bursts on a link that is filling.
- Growth (the probe and the startup ramp) reads the standing queue: the
  minimum SRTT − min RTT over the last 300 ms, or the tile governor's
  standing queue while it is current, whichever is lower. Cuts read no more
  than the governor's either. The governor's is a reading only from at
  least four samples spanning 150 ms, and it goes stale 300 ms after its
  newest sample was taken (not when it was last passed in), so a reading
  from before the tiles went quiet bounds nothing. On Wi-Fi power save a radio's 20–130 ms wakes
  keep SRTT over its minimum with no queue at all; a queue that stands
  shows in every reading and in the fastest datagram. On the raw reading,
  a phone hotspot's startup ramp never left 3 Mbit/s on a 15 Mbit/s link.
  Video alone, cuts keep the raw reading: a 300 ms filter on them let a
  3 Mbit/s relay's queue run to 156–475 ms.
- It starts capped at 3 Mbit/s until the link is measured, then rises ×1.25
  per clean window. The range is 300 kbit/s–34 Mbit/s (`maxRate`; 80 with
  the headroom unlock, below).
- **LAN headroom unlock** (darko-display Wave 7.4:
  `HostEngine.lanHeadroomUnlock`, `RuntimeToggle.hostLANHeadroomUnlock`, on
  by default since Wave 9; off, none of this runs). Live 4K on a clean 6 GHz LAN ran at
  the 34 Mbit/s ceiling with room to spare. Once video has carried at least
  half the ceiling, the estimate at it (or the startup ramp past it,
  uncapped), for 8 clean windows in a row (2 s), the ceiling rises to
  80 Mbit/s (`VideoRateController.headroom`), HEVC's base bitrate to
  80 Mbit/s (`setBitrateCeiling`) and the frame-QP ceiling tightens to 27
  (`headroomMaxFrameQP`). Clean: no backlog, cut, stall or recovery in the
  window, the standing queue (growth's 300 ms minimum) ≤ 15 ms, and no
  reading in it that would end the unlock. It ends at once, on the tick
  that sees it, not at a window's end: a queue reading over 15 ms (the one
  cuts act on: SRTT − min RTT, under the fresh reading and the tile path's
  standing queue while current, so a power-save wake the fastest datagram
  didn't wait for doesn't count; past 150 ms it counts whatever they say),
  the send gate's backlog at its limit, engine pressure (a gate skip with
  video backed up or the queue over 45 ms, or a pressured quality window),
  or a cut or stall. The estimate drops to 34 Mbit/s and the encoder's
  base and ceiling go back with it. Each end doubles the clean run the next
  unlock needs, up to 128 windows (32 s), so a link that can't hold it
  settles at the normal ceiling instead of flapping.
  - Large motion only (fork, Wave 10B; `videoBurstBound`, an A/B, off by
    default): the unlock's encoder side (the 80 Mbit/s base, frame-QP 27)
    goes only to a region with large sustained motion (`largeMotion`): the
    share of the region's tiles a serviced capture changed, over the
    captures that changed it, time-weighted over 500 ms
    (`noteRegionMotion`), on at a half once two large changes (each at
    least half the region) come within 500 ms of each other, off under
    35 %. One redraw, after a pause or not, never unlocks it; no changing
    capture for 500 ms expires the evidence (`expireRegionMotion`, also as
    a submit or a formation applies the unlock), so motion after a pause
    earns it again and a new region's sync frame or a still region's
    resharpen never codes under a stale one. A full-screen scroll keeps it; a video
    playing in a window under typing (P4) keeps the normal ceilings, which
    spiked the Wi-Fi radio's queue live. The rate controller's own unlock
    (its 80 Mbit/s estimate ceiling) is unchanged; `videoHeadroomWithheld`
    counts the stretches small motion held the encoder's side back.
- **Link ceiling:** the host's drain readings only see bytes leave it; on a
  deep-buffered path they leave 2–3× faster than the link carries them. With
  `deliveryReports`, `LinkEstimate` turns the viewer's RECEIVED reports into
  a delivered rate (each over ≥ 1 s of the viewer's clock, since bytes land
  in bursts). The capacity is the most delivered over the last 60 s in a
  span queued at both ends: only then is the bottleneck busy. Queued means
  a standing queue ≥ 30 ms and the host limited. The standing queue is, with
  video live, the video controller's 300 ms minimum of SRTT − min RTT, else
  SRTT − min RTT; a raw reading also counts while video waits in the
  transport (`HostEngine.pathQueued`). It isn't the governor's per-datagram
  minimum: the governor drains its own queue between bursts, so on a
  1 Mbit/s link it read 0–30 ms under a 100–150 ms SRTT. Limited
  (`hostLimited`) means that within the last second the tile governor
  deferred, a tick waited on the pacer, the video gate skipped a frame, or
  video waited in the transport (not a tick waiting on two open batches,
  which is latency), with no break in the limited stretch since the span's
  start. A span with room reads the sender's own rate back, and a ceiling
  built on it would ratchet down by 0.9 a minute. The path's delay alone
  isn't enough: on Wi-Fi in power save an idle path reads as queued, and a
  span reaching back across a pause reads close to nothing (#144). The video rate and the startup cap
  stay ≤ 0.9 × capacity. With no queued span, or no reports (an older
  viewer), there's no ceiling.
- **Forward one-way delay** (darko-display Wave 7.2, `ForwardOWDEstimator`):
  with `videoArrivalReports` negotiated, the viewer reports the newest video
  frame's arrival (VIDEO_ARRIVAL: its `captureUS`, its own clock) at most every
  50 ms, and the host matches it to when it handed that frame to the
  transport. With `videoArrivalFirstByte` negotiated too (Wave 9.1) the
  arrival is the frame's first byte: the `nowUS` of the video-stream chunk
  that carried the FRAME's type byte (`ViewerEngine.handleVideo` keeps one
  start time beside the deframer, which between chunks holds at most one
  message's start). Otherwise it is the last byte, when the FRAME completes.
  The host stamps a frame before its first byte leaves, so a last byte's
  arrival carries the frame's own bytes over the path's rate: 100 KB at
  40 Mbit/s reads 20 ms over a baseline small frames set, past the 15 ms
  cut band whatever the queue, and a cut doesn't shrink it (the encoder
  budgets bits a second: the gate drops frames, not bytes from each). Live
  (Build 8, a 4K full-screen scroll on Wi-Fi) `fowd_q` read 17–78 ms of
  100–160 KB frames with `netq` 3–18 ms and nothing in flight, and the
  control cut the video from 15.3 to 0.6 Mbit/s at 2–7 fps. A first byte
  still waits behind everything queued ahead of it (the host's send buffer,
  the pacer, the bottleneck's or the radio's queue), so a standing queue
  reads its full depth and only the frame's own bytes drop out. Not a
  radio's doze: a sparse frame's first byte waits for the viewer's radio to
  wake as its last did (BENCHMARKS, Wave 9.1). The clocks are unrelated, so only deltas between deltas count:
  the baseline is the smallest `arrival − handed` of the last minute (six
  10 s buckets, which follow a drift either way), the queue is how far a frame
  stands above it, and the standing queue is the smallest of the last 150 ms
  (one late frame on Wi-Fi is jitter); stale after 1 s without a match. It
  sees the forward path alone: a viewer whose ACKs wait on its own radio
  inflates the RTT queue, not this. The host asks for the reports only with
  `RuntimeToggle.hostForwardOWDTelemetry` (telemetry alone) or the control
  below on, so the all-off baseline sends no VIDEO_ARRIVAL; while reports
  come, the host logs `fowd_q` and `fowd_min` beside `netq`, and `fowd_at
  first` or `last` (which byte the viewer stamps). A reading asked at a time
  behind its newest match (an encode tick's capture time, with a report
  handled since) counts that match as current. With
  `RuntimeToggle.hostForwardOWDQueueControl` (off by default), first bytes
  negotiated (`HostEngine.arrivalFirstByteNegotiated`) and a fresh reading,
  it is the video rate's queue signal (`HostEngine.videoQueueSignals`): real
  µs against its own bands (`VideoRateController.forwardQueueHighUS` 15 ms,
  `forwardQueueLowUS` 7.5 ms; quality pressure at 11.25 ms), and the tile
  path's queue reading doesn't clamp it. Stale, unnegotiated, or an older
  viewer's last bytes: the RTT signal, as before.

**Resolution rung:** `onScalePressureConstrained` asks the app to halve the
capture (`ScalePressure`) after any of:
- 6 s of severe ACK delay, counting only seconds with a fresh ACK-delay
  sample; or
- 5 s of measured video drain under 0.75 bit/s per captured pixel and under
  4 Mbit/s. Only seconds with a fresh link measurement count: a window in
  which video stayed backlogged, so the link set the pace. The absolute cap
  keeps a 5K capture on ordinary home Wi-Fi at native resolution. Pinned video can carry a thin
  link's motion while the tile path stays quiet, so the ACK-delay rule
  alone can take tens of seconds (45 s on plane Wi-Fi).
- 5 s of the viewer-reported link capacity (`LinkEstimate`, queued spans
  in the last ~10 s) under the same two bars, counting only seconds with a
  fresh reading (a queued span reported since the last second,
  `LinkEstimate.queuedSamples`, as the video rule counts only fresh
  measurements), and never under what the link delivered in the last ~10 s
  (a stall queues data while almost nothing arrives, and alone reads as a
  thin link). The capacity is a maximum over ~10 s: counting every second
  it stood counted one Wi-Fi stall's queued span 5 s in a row, and halved
  a 6 GHz LAN's capture 6–8 s into 2 of 2 sessions. The video rule needs a window in which video stayed
  backlogged, and a send gate that skips frames keeps it from backing up:
  in an airport lounge at ~0.3 Mbit/s neither older rule fired.
- The link-capacity rule counts no app-limited second (the capacity needs
  the host limited, above), and the video rule none by construction.
- Neither capacity rule counts a second (it holds them) while a sender held
  back only by its own startup limit under the bar, and no sender has
  measured the link (`ScalePressure.evidenceMeasurable`). That is video
  still capped only by its 3 Mbit/s startup cap (never measured nor pushed
  back on), or the governor deferring in slow start under the bar. What
  arrives then is the host's own rate: on a phone hotspot that halved a
  3840×2160 capture 6.7 s in, on a 15 Mbit/s link. The hold lasts at most
  10 s of a session: a startup limit that never lifts is the link's answer
  too (a long thin path can keep the governor in slow start for good).
- No rule counts a paused second: while the viewer is paused (§4.10) the rung
  isn't evaluated, and a pause or a resume starts every rule over (#144).

**Back up the rung:** the app arms the halved capture's engine with the full
capture's pixel count (`armScaleRecovery`), and `onLinkRoomForFullResolution`
brings the full capture back in session (`ScaleRecovery`) once:
- in 30 seconds the path wasn't queued and the link's capacity (queued
  spans, last ~60 s) was unmeasured or at least twice the full capture's
  thin bar (6.8 Mbit/s for 2900×1572); a queued second, or a capacity short
  of that, starts the count over. A half-size, quiet screen never sends
  enough to prove room, so absent evidence the link is thin the full
  capture is tried, and the rules above bring it back down if it was; and
- the capture has been halved at least 60 s. The wait doubles, up to 16 min,
  each time the rung comes down again after a recovery, so a link near the
  line settles instead of flapping.

**The rung holds through a resize:** a geometry change while the capture is
halved (the viewer's window resized, a virtual display re-made) is captured
halved too, and the size the rung comes back to follows it. A full-size
capture would undo the rung while it stayed latched, so it could never come
down again (#165).

### 4.10 Session, geometry and windows

**Watchdogs:**
- Host: the handshake times out at 15 s; PONG silence > 10 s resets the session.
- Viewer: connect timeout 5 s; 10 s with no control bytes means the host is
  unresponsive.

**Redial:** only a `.lost` session redials, up to 20 times at 1 s intervals. The
count resets once a canvas is configured. A `.stopped` or `.hostKeyChanged`
session never redials.

**Geometry:**
- HELLO_OK may request a GeometryMode (§3.8). The host applies it, then
  re-offers HELLO with `geometryFinal`. If the geometry already matches, it
  re-offers on the same connection.
- In-session changes rebuild the host engine with seq continuity, and the
  viewer reconfigures with `tileSeq` reset. Its new canvas starts as what was
  on screen scaled to the new size (the canvas, with the video overlay where
  it showed), not black: the host re-sends every tile, which
  on a thin link takes seconds (auto-scale, §4.9). Nothing references those
  pixels (DELTA checks the base's hash, the tile cache resets, SCROLL needs
  acked tiles), so the canvas still converges exactly.
- The rebuilt engine keeps what the session already settled
  (`HostEngine.continueSession`): that it's open (§14), and the viewer's
  last QUALITY (§3.5). The viewer sends QUALITY on connect and when its
  scale or preferences change, not on a re-HELLO, so a rebuild that
  dropped it lost the floor and the motion preference for the rest of the
  session.
- It keeps what the session learned of the link too: SRTT and the PING
  readings, the tile governor (§4.9), the datagram pacer, and the link's
  delivery readings. The re-HELLO's round trip doesn't seed them, because the
  viewer rebuilds its canvas before it answers. Seeded from it (205 ms on a
  LAN at ~10 ms), SRTT took ~20 s to decay and the governor restarted at a
  rate set by it (2.0 → 0.2 MB/s), so a resize's repaint took ~10 s (#165).
- And its place in the transport's datagram count: the transport numbers
  every datagram the connection is handed and stamps when each left
  (`datagramHandoffUS`, §4.9), so the rebuilt engine continues the last
  one's count, with the busy-stretch and ACK history kept in it. Restarted at
  0, its first batches read the session's first datagrams' departures,
  seconds old, and cut the governor toward its floor right as the resized
  canvas needed its repaint. A stamp from before a batch was sent is never
  used: it's another datagram's.
- **Virtual display** (mode 4):
  - Uses the CGVirtualDisplay SPI: HiDPI 2×, up to 3840×2400 pt, mirrored
    `.forAppOnly`, so macOS undoes it when the Host exits.
  - Falls back to client resolution, which switches the physical display
    mode.
- **Display changes the Host didn't make** (someone at the Mac picks another
  resolution, rearranges displays or makes another display main): half a
  second after the reconfiguration settles, the Host checks the full-display
  capture against the display it shares, which is the one capture started
  on, not whichever is main now.
  - A moved display: input and cursor follow its new origin.
  - A new size at native: capture rebuilds at the new mode, in session.
  - A new shape under Scale: capture re-fits the viewer's last request.
  - Under client resolution, the viewer's mode is re-applied, as when macOS
    reverts it (at most 3 times a minute).
  - The Host's own switches rebuild capture as they make them, so they
    already match by then and the check does nothing.
- **Fast cold connect** (darko-display Wave 8.3; `RuntimeToggle.fastColdConnect`,
  on by default since Wave 9, on iOS/iPadOS too since Wave 13A, each side
  reading its own). A cold connect captured the
  display at its own size, HELLOed that, took the viewer's geometry from
  HELLO_OK, switched the display's mode (~350 ms), rebuilt capture and HELLOed
  again (`hellos=2`, ~1 s to a picture). With it:
  - The viewer sends its handshake geometry as EARLY_GEOMETRY (0xD1) once, as
    soon as it's set and before any HELLO; its transport holds it until the
    host opens the control stream. Invited with no geometry set
    (single-window mode), it answers mode 0.
  - A host whose capture has no frame yet when the transport is ready opens
    the control stream with an invitation (EARLY_GEOMETRY, all 0: the host
    opens that stream, so the viewer can't speak first) and holds its first
    engine, so its HELLO (`EarlyGeometryGate`): until the hint is in, or, once
    a frame waits, four round trips (30–150 ms, `FastColdConnect.hintWaitUS`).
    A viewer whose verified key (mutual TLS) said in its latest HELLO_OK here
    that it sent the hint (bit 28) waits up to 350 ms instead (Wave 10B-2): its
    hint is coming, and at a 182 ms Tailscale round trip it landed past 150 ms
    (`hellos=2`). The Host keeps those keys in its defaults
    (`EarlyGeometryPeers`, `glassact.host.earlyGeometryPeers`, at most 64) and
    forgets one it invited whose HELLO_OK lacks the bit (a session it didn't
    invite, like a warm single-window reconnect, leaves what it knows as it
    is); an unknown or older viewer keeps 30–150 ms, and so does a known one
    whose smoothed RTT is already 350 ms or more (its hint can't be in by
    then). The transport publishes the handshake's RTT before it announces
    ready, so the wait is sized from it rather than the 100 ms default. The
    `connect stages` line adds `hint_wait_ms=` and `hint_peer=known|new` when
    it invited.
    Control bytes ahead of that engine are kept (64 KiB, `EarlyControlInbox`)
    and read by it first; without the toggle they're dropped, as before.
  - A hint in time that capture can start from (Client Resolution, Scale or
    Native with sane sizes; a virtual display or mode 0 is HELLO_OK's): before
    capture starts, the host switches the display's mode (not when it's in
    that mode already, points and pixels) and starts capture once, at the
    hinted geometry, its first frame of that size making the engine; if
    capture already runs at the display's own size, the hint is applied as a
    HELLO_OK request is and the restart makes the first engine. Either way
    the one HELLO carries `geometryFinal` and `earlyGeometry` (bit 28).
  - The viewer takes that HELLO unless it has come to want another geometry
    since it hinted; then it asks in HELLO_OK as if the HELLO weren't final,
    and the host applies it as always. A final HELLO without bit 28 (a
    geometry settled by an earlier session) is taken as it always was.
  - A hint after the HELLO (a warm reconnect, whose engine HELLOs at once, or
    a lost race) reaches the engine, which ignores it: today's flow.
  - Client Resolution in session (`applyResize`), under the toggle, compares
    the display's mode by points and pixels and skips the WindowServer switch
    when the display is in it already, rebuilding only a capture that isn't
    at its pixels.
  - The Viewer makes its present surfaces off main meanwhile
    (`SurfacePresenter.PreparedSurfaces`, §5): at the requested size as the geometry
    is set, again at the HELLO's grid, and the session window's presenter
    takes them on a match, else makes its own. As many as the Mac view's
    presenter uses (Wave 11): the GPU composite's ring of three when the
    session asked for it (`ViewerEngine.gpuCompositeRequested`), else the
    flip pair, so that presenter makes none on main.
  - Logs: the Host's `connect stages:` line as the handshake completes
    (`hellos=`, `early_geometry=`, `mode_switch_ms=`, `capture_start_ms=`,
    `hello_ms=`, `running_ms=`), with or without the toggle; the Viewer's
    `first_picture` adds `early_geo=` and `surfaces=`.
  - With only the Host on, an older viewer waits the hint wait once, at
    connect, when capture's first frame beats it.

**Single window:**
- WINDOW_LIST and WINDOW_SELECT rebuild the SCK filter around one window.
  The Host unhides and activates the window's app and unminimizes and
  raises the window on every pick (Wave 13A): input maps through screen
  coordinates, and SCK's `isOnScreen` is true for a window wholly covered
  by another, whose pixels the filter streams anyway.
- WINDOW_CONTROL drives the window's chrome.
- If the shared window closes, the session ends without a redial.
- **Behind the lock screen:** `SCContentFilter(desktopIndependentWindow:)` can
  capture a window even while macOS's Lock Screen is up, so the Host gates
  single-window sharing whenever the session's screen is locked (tracked via
  `com.apple.screenIsLocked` / `com.apple.screenIsUnlocked` and
  `CGSessionCopyCurrentDictionary`):
  - `WireCaps.windowList` is omitted from `HELLO` while locked (so older
    Viewers fall back directly to the full-display Lock Screen instead of an
    empty picker), and `HOST_NOTICE` carries `HostNotice.screenLocked` (2;
    `sessionOffScreen` takes precedence over `screenLocked`).
  - While locked, `WINDOW_SELECT` (0 returns `[]` with no enumeration or
    thumbnails; non-zero is refused), `UI_TREE_REQUEST` (`refused`),
    `WINDOW_CONTROL` resize/fullscreen, and outbound clipboard sync are
    blocked.
  - Locking mid-session while sharing a single window clears the enumerated
    list and reverts capture in session to the full display (the Lock Screen).
  - A Mac Viewer connecting in single-window mode to a locked Host (or locked
    while picking or viewing a window) presents the full-display Lock Screen
    with a non-blocking top banner; on `HOST_NOTICE(none)` after unlock it
    immediately closes that temporary canvas, requests `WINDOW_SELECT(0)`,
    opens the window picker, and waits for the picked window's first frame
    before presenting it.

**Display choice:** a host with several displays lists them and shares the
one the viewer picks, in session, as a resize does (re-HELLO, no reconnect).
The messages are Duo Desktop's (§3.5, 0x60–0x62, caps bit 31), taken byte
for byte so its iPhone app works with this Host.
- The viewer asks with DISPLAY_SELECT 0. The host answers with DISPLAY_LIST
  (each display's place, size, scale and a small picture, the one shown
  marked) and sends it again when displays are added, removed or moved.
- DISPLAY_SELECT n shares display n: the viewer's pick while the host offers
  it, else the display chosen at the Mac or the main one, never "the first
  listed" (`DisplayChoice.displayToShare`). With a point, the host puts the
  pointer there, inside the new display (`DisplayChoice.pointerPlacement`);
  else in its middle.
- DISPLAY_SELECTED answers each pick once the new session runs (or refuses
  it at once: not offered, not now, or failed). The viewer sends one pick at
  a time; a newer one waiting replaces an older waiting one, and those still
  waiting when the connection ends are answered "connection lost"
  (`ViewerSession.selectDisplay`).
- The Host offers every display ScreenCaptureKit lists but its own virtual
  one, and refuses a pick ("not now") in single-window mode, with a virtual
  display (it mirrors every display into one, so there's nothing to pick) or
  under Client Resolution (it has switched the shared display's own mode).
  Scale fits the picked display into the viewer's request; a halved capture
  (auto-scale's rung) stays halved. The display already shown only moves the
  pointer.
- The Viewers show a picker (the Mac's title-bar Displays pull-down and View ▸
  Displays; the iPad's Displays menu in its controls) only where a pick takes
  effect: the host has the caps bit, it lists two or more displays, and the
  viewer asked for Scale or Native, not a virtual display, Client Resolution or
  one window (`DisplayPicker.isVisible`). The viewer asks for the list itself
  (DISPLAY_SELECT 0) once the session runs, or when a RESIZE first makes picks
  work, so a host isn't asked for pictures of displays it can't switch to. The
  checkmark is the display the host says it shares; a pick waiting for its
  answer says "Switching…".
- The list shows, and a pick shares, displays the person at the Mac didn't
  choose to share: not for a View Only key, nor an agent whose control is off
  (§14).
- The pick lasts while capture runs: a reconnect within the grace keeps it,
  and the next capture starts on the display chosen at the Mac, or the main
  one.
- Duo Desktop's other messages are reserved, never reused: 0x63 SCREEN_LOCK,
  0x64 TEXT_FOCUS, 0x65 DISPLAY_SNAPSHOT_REQUEST, 0x66 DISPLAY_SNAPSHOT,
  0x67 UNLOCK_TYPE, 0x68 UNLOCK_STATE, 0x70 and 0x71 (an SSH key install).

**Pause:** a viewer whose window can't be seen (minimized, hidden, fully
covered) for 3 s sends PAUSE_HINT 1, and PAUSE_HINT 0 the moment it is
visible again.
- While paused the host ships no pixels at all (no tile records, video
  frames or keyframes): encode ticks return before collecting candidates,
  and their damage carries forward (`missedDirty`), so it re-qualifies on
  the first tick after resume. Control keeps flowing: PING/PONG, the
  viewer's re-ACKs, cursor and clipboard.
- An active video region is kept, not dissolved, and its quiet timer
  doesn't run, so resuming is a plain continuation with no settle repaint.
- The resolution rung (§4.9) isn't evaluated while paused, and a pause or a
  resume starts its rules over; recovery's count holds. Nothing sent means
  nothing measured: a streak held through minutes of pause completed
  three seconds after the resume and halved a LAN session's capture (#144).
- The Host app drops capture to 1 fps while paused; the viewer releases its
  App Nap exemption.

---

## 5. Viewer engine (`ViewerEngine`)

**Canvas:** a contiguous BGRA buffer `w×h×4`, plus `tileSeq: [UInt32]` and a
dirty-tile set.

**Applying datagrams** (on `applyQueue`):
1. Parse with checked reads (§3.3).
2. Pre-gate each record with `newer(frame_seq, tileSeq[t])`. CACHE records
   bypass this so a STORE always stores.
3. Fragments go to the reassembler (§3.3). Completed records are re-gated.
4. Decode RAW, LZ4, LZBITMAP, VP8L (lossless-only decoder), DELTA or CACHE
   straight into the canvas rect.
5. `commitTile` sets `tileSeq` and marks the tile dirty.

**Received ≠ applied:** any record that would have won LWW but couldn't be
applied is NACKed (DELTA_NACK), so the host repairs it rather than trusting
the bitmap ACK. That covers records that were:
- malformed or undecodable;
- rejected by reassembly;
- expired in reassembly (250 ms).

**Video** (always an overlay; the canvas never holds video, INV-8):
- Frames decode into the overlay buffer (with the GPU composite, below, a
  native frame stays as decoded and its tiles name it instead).
- Claimed tiles set `overlayOn` and `overlaySeq`.
- A tile shows the overlay iff `overlayOn && newer(overlaySeq, tileSeq)`.
- STOP and REVEAL bitmaps clear `overlayOn` for tiles whose canvas copy is
  exact.
- **An undecodable frame asks for a sync frame.** A decoder rebuilt after a
  failure (a hardware session invalidated by sleep/wake or a media-engine
  reset, or corrupt data) drops every frame until a sync frame arrives, and
  the host sends those only on demand. So the first undecodable frame sends
  SYNC_REQUEST at once, and the viewer asks again at most every 500 ms
  while the region stays undecodable. The region recovers in place: no new
  START, and the session carries on.
- **After a video stream reset** (§3.7) every live region takes only a sync
  frame (a generation skip's new START replaces the region's decoder anyway;
  the overlay keeps the picture it shows until the new sync frame decodes
  over it, and frames of the old generation are dropped): frames the Host sent before it heard of the loss go out on the new
  stream under the same generation, after the ones lost with the old stream,
  and may predict from them (HEVC's DPB, AV1's reference slots), which no
  decoder can tell. The rest are undecodable, which asks for a sync frame; a
  Host that saw the loss dissolves the region anyway.
- **Native 4:2:0 decode** (A/B, `RuntimeToggle.viewerNativeYUVDecode`, on
  by default on Apple-silicon Macs since Wave 9c and physical iPhones and
  iPads since Wave 13A; opt-in on Intel Macs and the iOS Simulator): `VTRegionDecoder` asks VideoToolbox for '420v' instead of
  '32BGRA' and converts it into a region-sized BGRA scratch, which the table
  copies as before. Only for 8-bit 4:2:0 streams of even size, as their
  `hvcC` / `av1C` record says. The conversion uses the matrix each buffer is
  tagged with (BT.601, else BT.709), video range, and repeats each chroma
  sample over its 2×2 where VideoToolbox filters chroma. Faster than
  '32BGRA' on Apple silicon (BENCHMARKS "Native 4:2:0 decode").
  - **On the GPU** (Wave 9.2; `NativeYUVConverter`): a Metal kernel reads
    the two planes in place (a `CVMetalTextureCache`) and writes the
    scratch itself (a no-copy buffer over it), and `decode` waits for it,
    since the engine is synchronous. It needs a Metal device that shares
    memory with the CPU. Its integer arithmetic lands within 1 of vImage's
    on every input. The kernel is compiled once a process, on a background
    queue as a session's decoders are made (a first compile takes ~1.7 s);
    frames convert with vImage until it's ready. It removes vImage's CPU
    cost: the native path then costs about the CPU '32BGRA' does
    (BENCHMARKS "Native 4:2:0 on the GPU").
  - **Fallbacks.** No such device, or a kernel or texture cache that can't
    be made: vImage. A frame the GPU fails: vImage for that frame; after
    three in a row, vImage for the region. A frame neither converts:
    undecodable (so a SYNC_REQUEST), and the decoder decodes to '32BGRA'
    from then on. vImage's conversions not made: '32BGRA' from the start.
  - The session log's stats line says which ran (`yuv_path=metal`,
    `vimage`, `bgra` or `mixed`, with each path's frames) and the GPU's
    waits (`yuv_gpu_wait_p50_ms` …).
- **Zero-copy GPU composite** (darko-display Wave 10C-2;
  `RuntimeToggle.viewerZeroCopyGPUComposite`, on by default on Apple-silicon
  Macs since Wave 11 — live: Viewer CPU −35 to −61 %, presents +61 %, no
  fallback in 19 sessions — and physical iPhones and iPads since Wave 13A,
  opt-in on Intel Macs and the iOS Simulator, as native 4:2:0 decode is;
  read as each session's engine is made,
  `ViewerEngine(gpuComposite:)`): an HEVC region
  whose rect is tile-aligned (each tile wholly in it or out of it; the
  Host's always are) asks its decoder for *native frames*.
  `VTRegionDecoder` then has VideoToolbox output its own '420v' at the
  stream's picture size (the format description's clean aperture: no width
  or height asked, so a reduced stream, Wave 10A, isn't scaled up) and hands
  each buffer over unconverted. The table keeps the region's latest frame in
  an entry of `VideoGPUSources` (its planes wrapped as `.r8Unorm` /
  `.rg8Unorm` textures by a `CVMetalTextureCache` as the frame lands, at
  each plane's own size) and, for each tile the frame wins by the same stamp
  gate, records the entry in `tileSource` instead of copying pixels into the
  overlay; claims, `overlaySeq` and `overlayOn` as for a BGRA frame. Which
  tiles show video doesn't change (INV-8): `overlayOn && newer(overlaySeq,
  tileSeq)` at present time; only where their pixels come from does. A
  region's next frame replaces its entry in place (a tile it lost to a newer
  record shows the canvas anyway); a new START takes a fresh entry (eight in
  all), since a stopped or replaced region's tiles keep showing its last
  frame until their repaint lands, as with the overlay. The overlay itself
  is made only when something writes it (a BGRA frame, or native frames'
  pictures materialized, below): a session whose video is all native never
  allocates it (33–59 MB at 4K–5K).
  - **The pass.** The presenter (below) copies canvas and overlay tiles as
    before and lists the tiles showing native frames, grouped by entry; one
    compute pass writes them into the surface (an `MTLTexture` over its
    IOSurface, made once): a thread a pixel, its centre mapped into the
    region's frame in normalized coordinates, both planes sampled with
    `filter::linear` and `address::clamp_to_edge` (chroma is interpolated,
    not repeated over its 2×2), video range, BT.709 or BT.601 as the buffer
    is tagged (the matrices of `NativeYUVConverter`), clamped. A frame at its
    region's size takes exactly that kernel (`composite_420v`). A reduced
    stream (coded smaller either way, Wave 10A's motion scale) takes
    `composite_420v_scaled` (Wave 11): its luma is a Catmull-Rom bicubic
    (B = 0, C = ½) of the 4×4 texels around the sample point — four
    `gather`s, each texel exact, edges clamped as the sampler clamps them —
    clamped to the min and max of the 2×2 a bilinear sample would read, so
    glyph edges come out steeper than bilinear's with no overshoot or halo;
    chroma stays one bilinear sample. (Catmull-Rom rather than an
    RCAS-style sharpen: a fixed linear filter of exact texels, so it has an
    exact reference, where RCAS's lobe adapts to local contrast and would
    sit on top of the sampler's 8-bit filter weights.) It costs the pass
    +0.24 ms of GPU at 4K on an M5 Max (BENCHMARKS "A reduced stream's luma
    upscale"). It's committed with a completion
    handler, which hands the surface to the caller
    (`SurfacePresenter.present(from:landed:)`): the apply queue doesn't
    wait, and full-screen video costs no CPU copy and no VideoToolbox
    conversion or upscale. The previous pass's frames are held until a
    later present, so VideoToolbox never decodes into a buffer the GPU still
    reads; and the pass holds its presenter until it completes (a retain at
    commit, released by the handler: no allocation), so a view that replaces
    the presenter meanwhile (an in-session resize) still gets the landing,
    which frees its one-present-at-a-time gate, and the frames stay held. A
    tile naming an entry with no frame the pass can sample (none should)
    shows its canvas copy. Against the CPU composite: within 2 per channel at full scale (Q11
    against float, chroma interpolated), and within 2 of a reference
    upscale for reduced streams (luma the clamped Catmull-Rom, chroma
    bilinear); a full-scale frame's surface is byte-identical to Wave
    10C-2's kernel's; a reduced stream's luma never leaves its 2×2's range
    (`GPUCompositeTests`).
  - **What stays on the CPU.** AV1, 4:4:4, 10-bit, '32BGRA', a region not
    tile-aligned, and a region that started while the kernel was still
    compiling (it compiles once a process, on a background queue as the
    engine is made): BGRA into the overlay, as before. Both kinds of tile mix
    in one present. A BGRA frame of a region that isn't tile-aligned that
    partly covers a tile still showing a native frame (a stopped region's,
    say) first puts that frame's pixels into the overlay for those tiles
    (vImage, an entry once), so the tile shows it around the new pixels, as
    the CPU composite does.
  - **Fallbacks.** No unified-memory Metal device, a kernel that doesn't
    compile, or a texture cache that can't be made: regions decode as
    without (the session log's `gpu_composite state=failed fallback=…`).
    Mid-session — a pass that reports an error (its frame isn't shown), a
    surface or a frame's planes that won't wrap — the engine gives the GPU
    composite up for the session, once (`gpu_composite fallback=…`): what it
    showed goes into the overlay (vImage), the native decoders go back to
    BGRA (VideoToolbox's rebuilt session waits for a sync frame, so a
    SYNC_REQUEST), and every surface is repainted on the CPU. A frame whose
    planes didn't wrap is lost like an undecodable one. An in-session resize
    seeds the new canvas the same way (the shown frames into the overlay
    first). A native frame VideoToolbox hands over that the composite can't
    read (not the picture size, not two-plane '420v') ends native frames for
    that region only, once: its session is rebuilt for BGRA at the region's
    size (that frame lost, so a SYNC_REQUEST), its entry freed; the GPU
    composite goes on for the others.
  - **Screenshots** (`ScreenFrame.capture`, the agent's) composite on the
    CPU (`ViewerEngine.compositeScreen`): the canvas, the overlay's video,
    and native frames' tiles converted with vImage as the fallback
    materializes them. Without the toggle, byte for byte as before.
  - **Where it departs from the plan it was built to:** a tile list per
    entry rather than a 256-byte `showsOverlay` bitmask (5K has 3,600
    tiles, and the list launches threads for video tiles only); no staging
    buffer for lossless tiles (the CPU copies them straight into the surface,
    which nothing else is using then: one copy, not two).
  - The stats line adds `gpu_composite_n` / `_p50_ms` … (the passes' own GPU
    time) and `yuv_native=` (frames handed over unconverted) in a session
    that asked for it; the others' lines are unchanged.
- **Last resort:** a region still undecodable 2 s after its first failed
  frame fails the session, and the app reconnects. That leaves room for the
  first answer (a round trip plus a sync frame, which on a thin link can
  take most of a second) and for a re-ask or two if it fails too.

**ACK generation:** per-batch receive bitmaps, at the cadence in §3.5.

**Present** (`SurfacePresenter`):
- Two IOSurfaces form a flip pool. The blit runs on the apply queue and covers
  the union of the last **two** dirty drains (buffer age).
- Per tile it reads canvas or overlay, so video composites at present time
  (INV-8). Neighbouring tiles of a tile row that read the same buffer are
  copied as one span, a copy per pixel row across all of them (one copy in
  all for a full-width span when both sides are packed): the same bytes as
  tile by tile, in a fraction of the calls.
- The main thread only flips `layer.contents` on the display link. Each tick
  first asks `SurfacePresenter.wantsBlit(from:)`, lock-free (the engine's
  `hasPendingPresent`, set by the first dirty mark after a drain, or the
  presenter's own debt: a surface never filled, or the other surface's
  catch-up); false means the blit would find nothing, so an idle picture
  costs no hop to the apply queue and back.
- **With the GPU composite** (§5 "Video", Wave 10C-2): three surfaces as a
  ring (`SurfacePresenter(gpuComposite:)`; all three made ahead during the
  handshake since Wave 11, §4.10), each written from the union of this drain and the drains the
  other two were last written from (buffer age three). One pass at a time
  (a present while one runs finds nothing), so a surface is never written
  while it's shown, while it's in a pass, or right after the flip away from
  it, when the window server may still hold it. Without the toggle the
  present path is the two-surface pool above, byte for byte; a presenter of
  an engine that has native frames but only the synchronous `blit` (the PiP
  pump below) composites them on the GPU and waits. The views log
  `first_picture` as the first frame lands for their current presenter, so a
  failed pass, or one for a presenter a resize replaced, doesn't take it.
- **The views' loop** (`PresentLoop`; the Mac's `CanvasView` runs the same
  steps inline): a display tick starts a present only when none is in
  flight, and its frame is shown only if the presenter it was started for is
  still the view's (a generation `reconfigure` bumps). `PresentLoop.run`,
  on the apply queue, presents without waiting for a GPU pass and hands the
  frame to main as it lands. The iPad's canvas uses it since darko-display
  Wave 11.5, as does darko's iPhone and iPad canvas, whose Picture in Picture
  tee reads each landing's surface on the apply queue before main hears of
  it (`run`'s `queued`), so in the layer's order and before any later
  present writes it; its background pump (a synchronous `blit`) waits out a
  display-link present still landing, and stopping the canvas drops one in
  flight from the layer and the tee alike.
- The surfaces are tagged sRGB (§3.2). Core Animation shows an untagged
  surface's values as the screen's own colours, which oversaturates sRGB
  content on a P3 screen.
- `magnificationFilter = .nearest` at whole-number zoom, linear otherwise.

**Pre-tick prep** (removed in Wave 9): Wave 8.2's A/B
(`RuntimeToggle.viewerPreTickPrep`, off by default) prepared a four-surface
ring on the apply queue as frames landed, so the display tick only flipped,
and never wrote a surface the window server still used (`IOSurface.isInUse`).
Live on the M4 Air (Build 8, 4K over Wi-Fi) it was strictly slower than
native 4:2:0 decode (§5 "Video") alone. With it and the playout delay below
on: blit→flip p50 13.0 ms, present gap p95 50.0 ms, 673 prepares that found
no surface to write, and no in-use overrides. Native 4:2:0 decode alone, on
the two-surface pool above: glass-to-glass 31.4 / 65.3 ms (p50 / p95)
against the baseline's 45.7 / 108.1 ms, with a 0.9 ms p50 blit. So the
present path is that pool; surfaces made ahead during the handshake
(`SurfacePresenter.PreparedSurfaces`, Wave 8.3, §4.10) still fill it.
BENCHMARKS "Pre-tick prep and the motion playout pacer removed".

**Motion playout delay** (removed in Wave 9, with pre-tick prep, which it
needed): Wave 8.2's A/B (`RuntimeToggle.viewerMotionPlayoutDelay`, off by
default, `MotionPlayoutPacer`) held a prepared frame up to one frame during
sustained jittery video. Measured only together with pre-tick prep (above).

**Cursor:** with the `cursor` cap, the pointer is a separate layer positioned
from CURSOR_POS and drawn from CURSOR_IMAGE. It never touches the canvas.

---

## 6. Transport

```swift
protocol GlassActTransport: AnyObject {
  var maxDatagramSize: Int { get }
  func sendControl(_ data: Data)          // reliable, ordered
  func sendDatagrams(_ batch: …)          // unreliable, paced
  var onControl / onDatagram / onVideo / onState …
}
```

**`QUICTransport`** (`rust/quic`, linked via `GlassActQUICC` / `libglassact_rust.a`,
over POSIX UDP sockets, keeping asymmetric P-256 ECDH/ECDSA on Apple CryptoKit +
Security.framework so Secure Enclave and keychain identities stay native).
Negotiation is additive (§12):
- **One connection (`glassact-2` ALPN, default between new peers):** a single QUIC v1
  connection on `port` (default 4433) carries everything:
  - The host opens the control stream (bidirectional, `Control` priority — bypasses
    the congestion-window reserve) and sends HELLO first.
  - The host opens the video stream lazily on `sendVideo` (bidirectional, `Normal`
    priority, preamble `0x56` `'V'`, bidirectional so older Apple `NWConnectionGroup`
    viewers with 0 uni-stream credit accept it too).
  - Tile records ride RFC 9221 `DATAGRAM` frames on the same connection, paced by
    rust/quic's pacer with every other 1-RTT packet (QUICTransport's own token
    bucket, a burst of ~5 ms of the host's pace, steps aside while the stack
    paces; the legacy datagram tunnel keeps it) and gated by `DeliveryRate`
    congestion window room above the control reserve. QUICTransport stamps
    when each datagram left its ring for the stack (§4.9).
  - Underneath, the stack paces its own 1-RTT packets (`rust/quic` `Pacer`, RFC 9002
    §7.7) at `DeliveryRate`'s bandwidth estimate × 2.89 in startup, × 1.25 after, in
    bursts of 4 ms of that rate (16–256 KB; with the opt-in `thinLinkPacerBurst`, past
    startup a path the controller paces under 11 Mbit/s bursts less, linearly down to
    6 ms of its rate at 8 Mbit/s and under, at least 2 packets: a 16 KB burst is ~44 ms
    at a 3 Mbit/s bottleneck). Datagrams and the video stream wait for
    it, and `gq_datagram_room` counts it, so the sender's own queue holds what can't
    leave yet; control borrows up to a burst ahead; ACKs, probes and CONNECTION_CLOSE
    don't wait. Unpaced, a reliable stream left as one window in microseconds, over a
    thin path's bottleneck buffer (BENCHMARKS, Wave 1 cellular). After control,
    normal streams and datagrams take turns, a packet each, while both have data; the
    transport pumps its datagram queue before each step's flush (`onBeforeFlush`), so
    tiles share the releases while a video frame drains instead of waiting it out. A
    real-time stream (audio) goes between control and those turns: it borrows one packet
    from the pacer and keeps half of control's window reserve free.
  - `DeliveryRate`'s window is 2 × bandwidth × min RTT after startup, plus an ACK-
    aggregation allowance: the most a round's ACKs ran ahead of the estimate over the
    last 10 rounds, at most 50 ms at the estimate (BBR's `extra_acked`). Without it, a
    path whose round trip is mostly ACKs held by Wi-Fi power save (min 8 ms, srtt
    20–40 ms) delivered window / RTT, under the estimate, every round, and the estimate
    spiralled to the 4-packet floor (BENCHMARKS, Wave 2c). While in flight is above the
    base window the pacer sends at the estimate (1.25 × one round in 8, or every round
    while the estimate grows), so the allowance covers held ACKs rather than building a
    queue. A sample above the estimate goes no higher than the ACK rate since its
    aggregation epoch began (QUICHE's overestimate avoidance). A completed round whose
    loss of packets sent on the allowance (in flight above the base window) comes to
    over 10 % of what it or the round before resolved, and 8 packets, turns it off for
    the connection: it overfilled a shallow buffer.
  - The host's video stream counts what the Viewer hasn't acknowledged, from its first
    gap (`videoUnackedBytes`), and can be abandoned for a fresh one
    (`restartVideoStream`: RESET_STREAM, the next send opens the next stream; the
    Viewer's `onVideoReset` fires, the host's doesn't), at most 16 times a connection,
    one-connection only (§4.6's generation skip).
  - Limits: 64 bidirectional streams, 64 MiB of connection data, 24 MiB per stream,
    `maxDatagramFrameSize = 1400` (1200 B default payload until peer params land).
  - Automatic RFC 9001 §6 key updates rotate 1-RTT keys before AES-128-GCM's $2^{23}$
    packet confidentiality limit.
- **Legacy two-tunnel fallback (`glassact` ALPN, interop with older releases on
  `Network.framework`):** when either peer only offers `glassact`, the session runs
  on two tunnels — `port` for control + video streams, and `port + 1` for datagrams.
  The server pairs the two tunnels by the viewer's address, or, under mutual TLS, by
  the viewer key both present (#164).

**Classification:** a connection's ALPN is only known once its handshake completes,
so `QUICServer` runs the handshake on `port` (demuxing concurrent connections by
QUIC DCID) and classifies once established:
- `glassact-2` → a one-connection session (immediately ready once confirmed).
- `glassact` → a legacy two-tunnel session (waits for the `port + 1` datagram
  tunnel). Only a classified session may displace one that is still establishing,
  so a dial refused at TLS can't cancel a viewer mid-connect. (darko-display: the
  same viewer key's `glassact-2` dial also replaces an established one, §6.10.)
- `glassact-signin` → one sign-in exchange (§3.9), at most 4 at once. It is
  never handed to the session code. `SignInClient` continues to interoperate with it.
- anything else → closed.

A connection from a remote ingress (an attached ICE path, or a public source
address on the listener: §6.10, §13) is offered `glassact-2` only.

All connections:
- run full mutual TLS with the same SPKI key IDs (§13);
- idle out after 30 s, with QUIC keepalives (PING) every 5 s and a 10 s
  establishment timeout.

(Previously the transport ran on Apple's `NWConnectionGroup` / two-tunnel
workaround — see `BENCHMARKS.md` "One QUIC tunnel spike on macOS 27" and
"`NetworkConnection<QUIC>` spike" — tracked by issue #10.)

Tile records over QUIC streams (one stream per batch) stall under 1–3 %
random loss, so tile records stay on datagrams (BENCHMARKS "PROTOTYPE: tile
records over QUIC streams").

**`InProcTransport`** (tests and bench) has the same interface and runs in
process. It adds deterministic, seeded fault injection: drop %, dup %,
reorder %, and a latency distribution. Every test that involves loss uses a
fixed seed.
- An optional **bottleneck** (rate plus buffer) models a thin link. Tile
  datagrams that don't fit its buffer drop. The host's control and video
  share the same queue without dropping: video waits for room in a send
  buffer, which the transport reports as `videoBacklogBytes`, and the
  queueing shows in a modeled `transportRTT`. The video stream's
  congestion window is the whole buffer, the worst case for standing queue
  (`InProcLink.Bottleneck`). Video reaches the viewer a packet (1200 B) at a
  time, each as it leaves the bottleneck, as QUIC hands a stream's bytes up
  as they arrive: a frame's first byte lands its own bytes over the rate
  ahead of its last (Wave 9.1). A stall (`stallPath`) holds what the
  bottleneck has, so it has no more room at the stall's end than at its
  start.
- Optional **Wi-Fi power save** on the viewer's downlink models a jittery
  path with no bottleneck: once nothing has reached the viewer for a while
  (50 ms by default), the next packet waits a random 10–120 ms (say) for
  its radio to wake, and what arrives meanwhile goes with it. An idle
  path's delay swings and a busy one stays fast; the modeled
  `transportRTT` sees the waits. It draws from its own seeded stream, so
  the other faults' sequences don't change (`FaultConfig.powerSaveWakeMinUS`).

### 6.10 Packet paths (darko-display fork)

QUIC runs over a **packet path** (`PacketTransport`,
`Sources/GlassActTransport/PacketTransport.swift`): one connected datagram
path to one peer. The viewer's dialed UDP socket is the default path; an ICE
agent's selected pair supplies another (darko-display M2), and a
Network.framework peer-to-peer or USB link will (M3). QUIC doesn't change.
- **The protocol.** Confined to the queue passed to `start(on:)`: every
  callback fires there (`onPacket` per packet, `onDrainComplete` per batch,
  `onPathChange`, `onFailure` — never after `cancel()`), and `send` never
  blocks (a full path drops). `cancel()` is idempotent. `maxPacket` is the
  largest UDP payload glassact-quic may emit on it (at least 1200), `pathInfo`
  what it is (`PacketPathInfo`: kind `.udp`/`.ice` (`.peerToPeer`, `.usb`
  reserved), route `.direct`/`.relayed`, the relay's protocol, and
  `isRemotePath`), `peerDescription` its peer for logs.
- **`UDPSocket`** conforms when dialed: `maxPacket` 1232, `.directUDP`. The
  listener is not a path: its packets come from many peers, demuxed by
  `QUICServer` with their source addresses.
- **`max_packet`.** `RustQUICConnection.makeClient` / `makeServer` take the
  path's `maxPacket` into `gq_config_t.max_packet` (no FFI change: rust/quic
  takes any value ≥ 1200). It is advertised as `max_udp_payload_size`, and each
  side sends at most the smaller of its own and its peer's; Initials are
  padded to 1200 either way. On a 1200-byte path (ICE/TURN: 1200 + 4 B of
  ChannelData + 48 B of IPv6/UDP fits a 1280 MTU) the client's Initial is
  exactly 1200 and the datagram payload 1168 (`handshake_and_bulk_at_max_packet_1200`,
  `QUICRemoteAdmissionTests`).
- **Path MTU probe** (darko-display Wave 6A-2, `RuntimeToggle.probedPMTU1452`,
  on by default since Wave 9).
  The UDP sockets set "don't fragment". Once the handshake is confirmed, each
  end sends one 1452-byte probe (`gq_probe_mtu`, RFC 9000 §14.3). It travels
  outside the congestion window, and its loss is neither a congestion event
  nor a counted loss. On its ACK that end sends up to 1452; the tile budget
  stays 1200. A new path (NAT rebinding) or an `EMSGSIZE` returns to the base
  size (`gq_reset_mtu`).
  - **Black holes** (Wave 9; RFC 8899 §4.3): a route that silently stops
    carrying the validated size, with no new address and no `EMSGSIZE`. While
    validated, rust/quic watches its losses.
  - **Detection:** five packets above the base size are declared lost with
    none above it acknowledged meanwhile, while a base-size one gets through.
    The route then no longer carries the larger size, so the connection falls
    back to the base size.
  - **Evidence when every packet is full-size:** after a PTO it sends at the
    base size until a larger packet is acknowledged again. A stall delays both
    sizes alike, so the pre-stall packets' ACKs lift it.
  - **Re-probe:** an outage that dropped everything looks the same once it
    ends, so the larger size is probed again 30 s later, on the connection's
    timer. A route that still drops it stays at the base size (`Failed`).
    After three black holes the base size stays for the connection.
- **Viewer.** `QUICTransport.connect(path:fingerprint:identity:queue:)` dials
  over a connected path: `glassact-2` only (a path has no `port + 1` for the
  legacy tunnel), no SNI. The transport owns the path from there and cancels
  it at teardown; `ViewerSession(path:…)` and `ViewerController(path:…)` wrap it.
  `pathInfo` (any thread) is the path's now; `onPathChange` fires on a change
  (on the transport's queue; the session and controller hop to main).
- **Host: one server, many ingresses.** `QUICServer.attach(path:admission:)`
  adds a path beside the listener (at most `maxPaths`, 4), so one session
  (`current`) is still arbitrated in one place. The server starts the path on
  its own queue and demuxes its packets by connection ID during the handshake;
  the session adopted on it rebinds the path's `onPacket` straight to its
  connection, as a viewer's is (no lookup, no allocation per packet), and owns
  the path from there (its teardown cancels it). A path that carries no
  session within `classifyTimeoutS` (10 s), or fails first, is dropped and
  cancelled. **Cross-ingress guard:** a connection belongs to the ingress it
  arrived on: a listener packet carrying a path session's connection ID is
  dropped, and the reverse (the listener's fast path only ever holds a
  listener session).
- **Admission** (`PacketAdmission`, §13): `.local` is the Host's own policy
  (on a path: `glassact-2` and sign-in, no legacy ALPN); `.remotePinnedOnly`
  admits approved keys only. A host `QUICTransport` carries its session's
  `pathInfo`, with `isRemotePath` set for a remote admission whatever the path
  reports later, and `remoteAddress` is the path's `peerDescription`.
- **Same-key takeover** (fork deviation from §6's classification, where
  only a session still establishing may be displaced). A `glassact-2` dial
  whose viewer key (the client certificate its handshake just proved)
  equals the established one-connection session's `pairingKey` replaces it
  at once, on any ingress and under either admission: a viewer that lost
  its path (a cable pulled, a peer-to-peer link gone, Wi-Fi ↔ cellular)
  redials instead of being refused until the dead path's 30 s idle timeout.
  The old transport is cancelled (its path with it) and `onTransport` fires
  again; the Host's `adopt` ends the old session first. Legacy two-tunnel
  sessions (old or new), sign-in connections and sessions without a viewer
  key (`pairingKey == nil`: no client auth) never take over, and a
  different key is still refused while a session is established. A remote
  dial can only take over its own key, which `authorizeRemotePeer` has
  already approved (`QUICSessionTakeoverTests`). The replaced transport goes
  quiet before its successor is handed over (`supersede()`: packets queued
  ahead of its teardown reach no callback), and the Host fences every hop a
  session's callbacks queue to that session's transport (`sessionTransport`
  on the encode queue, `transport` on main), so nothing the replaced session
  sent reaches its successor's engine or session state. The owner's own
  reset is fenced the same way: its teardown of a session runs on main, which
  can be after the server adopted the successor, so it ends that session with
  `QUICServer.resetSession(matching:)`, a no-op for `current` unless it is
  still that transport (`resetSession()`, unfenced, would cancel the
  successor).

---

## 7. Trace rig and metrics

**Recorder** (Host › Developer › Record Trace, or Record 30 Seconds):
- Writes `.scap` files to `~/Library/Application Support/Glass Act/traces/`.
- Writes frames raw while it records (`ScapRawWriter`, a `.scapraw` file) and compresses them when it
  stops (`ScapRaw.finish`): a 5K frame of video takes ~55 ms of LZ4, which on the capture queue would
  drop frames. A raw file left by a quit or crash is compressed at the next launch.
  `glassact-bench record` is the same from a terminal.
- Header (11 B): `{magic "SCAP", ver u8, w u16, h u16, pixfmt u8, tile u8}`.
- Then, per frame: `{ts_us u64, rect_cnt u16, rects[(x,y,w,h) u16×4], lz4_len u32,
  lz4(full tightly-packed frame)}`. `rect_cnt = 0` means no dirty info, so the
  replay does a full scan.

**`glassact-bench`** feeds a `.scap` into the host engine as if it came from SCK:
the same inputs give the same outputs.
- `replay --mode encode`: bytes/frame and stage timings, with instant ACKs.
  `--count-allocs` adds the heap allocations made inside each tick.
- `replay --mode loop`: host → InProc faults → viewer, over virtual time.
  `--link-mbit` and `--link-buffer-ms` put everything the host sends through
  one bottleneck (§6), and the summary adds bytes by kind, the queueing
  delay, and how long each still screen took to become exact.
  `--power-save lo-hi` adds Wi-Fi power save (§6), `--pause-at`/`--pause-s`
  pause the viewer for a stretch, and `--repeat n` plays the trace n times
  as one session; the summary gives the tile governor's rate and its cuts.
  Between frames of an event-paced trace, the loop ticks the encoder on the
  last frame at ~30 Hz once frames have stopped for 100 ms and work waits,
  as the Host app does (`--no-app-drain`: only on frames). `--link-kbit`
  sets a link under 1 Mbit/s. The summary lists the first 12 still periods'
  times to exact in order, and when the final settle went quiet. "Exact
  after the last frame" is checked every 50 ms and when the settle goes
  quiet (then it's the quiet time, a bound). `--quic-sender` models the QUIC
  stack's sender instead of InProc's link (`ReplayLink.swift`): video
  reaches the viewer packet by packet in order, as QUICTransport hands over
  stream reads, so its RECEIVED count (§4.9) moves as bytes land. (InProc
  hands over whole video messages.) The summary's event → shown (fork, Wave
  10B; `ReplayEventShown`) is the rig's click-to-pixel and typing latency:
  a capture fed ≥ 80 ms after the last, its rects short of the whole screen
  (a keystroke, a menu or dialog a click opened), is shown once the Viewer
  presents each of its tiles (≤ 64, sampled) at least as new, on its canvas
  with no video over it or by a frame captured at or after it; by path:
  lossless, a region formed since (video-form), one live then (video-live).
  Observation only. `--inputs` also hands the Host a key down just before
  each such capture (it changes the Host's input timers), so the Host's own
  input → update, by path (§15), prints too.
- `synth`: synthetic traces. `--kind switch` is sparse typing, then a
  full-screen change (an app switch) and 3 s still, repeated: its still
  periods time each switch.
- `glassact-bench help` lists the rest.

**`glassact-trace`** inspects and diffs traces.

**Golden divergence test:**
1. Replay a trace under seeded faults. The standard mix is 5 % drop, 1 % dup,
   10 % reorder and 20–80 ms jitter.
2. Keep ticking on the final frame until nothing is open and nothing
   qualifies.
3. Assert that the viewer canvas is **byte-identical** to the final capture.
   Zero tolerance.

Video is excluded from goldens; it is lossy by design, and the lossless
handoff is what converges.

**Signposts** (`os_signpost`, keyed by `frame_seq`):
- host: capture, diff, encode, pack, tx;
- viewer: rx, parse, apply, present.

`SessionTelemetry` keeps counters for bytes, tiles, dropped batches and lost
datagrams.

**Input probe** (Mac Viewer, opt-in: `--input-probe <nx,ny>` or
`GLASSACT_INPUT_PROBE=<nx,ny>`, normalized canvas coordinates; absent, the
probe isn't created and the present path checks one nil). Click → changed
pixel latency on the Viewer's own clock, so neither Mac needs a shared
clock, screen recording or event posting. 3 s after the first present, it
clicks the point through the normal input path, on a fixed schedule (20 clicks
after 250 ms idle, 10 after 0.5 s, 6 after 2 s, 3 after 10 s). The answer is
the first present whose pixel there differs from the pre-click pixel by
|dR| + |dG| + |dB| ≥ 40, and no answer within 2 s is a timeout. The session
log gets `input_probe seq=… idle_ms=… latency_ms=…` per click (a timeout:
`timeout=1 pixel=0x… baseline=0x…`, the point's newest presented pixel and
the pre-click one, as `0xAARRGGBB`) and an
`input_probe_summary` (p50/p95/max, stalls over 250 ms, timeouts) at the end.
Aim it at something a click visibly toggles (`InputProbe`).

---

## 8. Swift performance rules

These apply to the hot paths: diff, encode, parse, apply and blit.

1. **Zero heap allocation per frame.** Use preallocated arenas and
   capacity-reserved, reused worklists (`removeAll(keepingCapacity: true)`).
   The known exceptions are listed under INV-7.
2. **No ARC in tile loops.** Use `Unsafe*BufferPointer` slices, hoist object
   access out of loops, and avoid capturing closures in loop bodies.
3. **No `String`, `Data` appends or dictionaries in per-tile paths.** Use flat
   arrays indexed by `tile_idx`.
4. **Plain `-O` everywhere, never `-Ounchecked`.** It was measured to gain
   nothing while stripping the bounds checks that guard canvas writes
   (BENCHMARKS "`-Ounchecked` on GlassActCodec"). Wire parsing stays checked
   regardless (INV-6).
5. **`@inline(__always)` on tiny helpers:** varint, hash rounds, pixel
   addressing.
6. **SIMD** (`SIMD16<UInt8>` / `SIMD4<UInt32>`) where natural. Otherwise trust
   the auto-vectorizer and check `-emit-assembly`.
7. **Measure before optimizing.** Every perf claim needs a `glassact-bench`
   number on a named trace, recorded in BENCHMARKS.md.
8. **Swift 6 strict concurrency.** Engines are queue-confined `final class`es
   marked `@unchecked Sendable`, with the queue documented. Never add actors
   or `await` to the pixel path to satisfy the checker; confine instead.
   Parallelism inside a tick uses `concurrentPerform` over disjoint per-tile
   writes.

---

## 9. Repository layout

```
Package.swift              tools 6.4, macOS 14.4 (the Host's floor; the Viewer app's is 15.5)
                           (+ iPadOS 27: the GlassActViewer product), warnings as errors
Sources/
  GlassActWire/            bytes: varint, TLV, datagrams, control, video, serial (checked)
  GlassActCodec/           xxh64, RAW/LZ4/LZBITMAP/VP8L tile codecs, arenas
  GlassActCore/            HostEngine(+Acks/Encode/Keyframes/Scroll/Video), ViewerEngine,
                           TileLedger, governor/pacing/video rate, VT HEVC, presenter, .scap
  GlassActTransport/       transport protocol, QUICTransport, InProcTransport, identity,
                           known hosts, authorized viewers, AppPaths, crash reports
  GlassActSession/         ViewerSession, ViewerController (an app's session: telemetry,
                           clipboard, log upload), SessionLog, AgentDriver, HeadlessAgent,
                           agent socket, MCP (the socket, MCP and daemon are macOS only)
  GlassActShare/           sharing: ScreenCapture (lifecycle, recovery), SCK backend, latest slot
  GlassActSync/ …SyncC/    Mutex and Atomic for the macOS 14.4 floor (Synchronization's are 15+)
  AV1Core/ AV1Encoder/     the AV1 code's C API and the kernels' shared headers; implemented by
                           rust/av1 (linked via rust/native → .build/rust/libglassact_rust.a)
  GlassActQUICC/           the QUIC v1 transport C API; implemented by rust/quic (same archive)
  GlassActAV1/             the Metal AV1 encoder and the hybrid (AV1HybridEncoder), kernels in Shaders/
  GlassActHybridVideo/     the hybrid as the Host's AV1 (HybridRegionEncoder), HostVideoEncoders
  GlassActAV1Decode/       Glass Act's AV1 decoder as a Viewer's (OwnAV1RegionDecoder),
                           ViewerVideoDecoders.glassAct
  glassact/                CLI + MCP server + headless daemon
  glassact-bench/          replay, synth, goldens, codec experiments
  glassact-testhost/       a Host with a synthetic screen that draws the input it gets, for
                           developing viewers (the iPad Viewer in the Simulator)
  glassact-trace/          .scap inspection and diff
Tests/                     WireTests CodecTests CoreTests TransportTests SessionTests ShareTests
                           (+ GlassActTestSupport)
ThirdParty/libwebp/        vendored, BSD-3 (VP8L encode/decode)
ThirdParty/libaom/         vendored, BSD-2, arm64 only (AV1 realtime encode, kept unused; decode for tests)
rust/av1/                  the AV1 CPU code (std only), a port of av1gpu (BSD-2)
rust/quic/                 Glass Act's own QUIC v1 + TLS 1.3 transport (std only, §6)
rust/native/               umbrella staticlib merging rust/av1 + rust/quic into libglassact_rust.a
scripts/vendor-libaom      re-vendors libaom from a checkout
Apps/GlassActApps.xcodeproj
  Host/                    menu-bar app: capture, input, approvals, agents policy
  Viewer/                  window app: connect, render, input, settings
  iPad/                    iPad Viewer (iPadOS 27): connect, render, touch/pointer/keyboard input
  Shared/                  both apps: About panel, MetricKit crash reporter (§13)
  Signing.xcconfig         (+ git-ignored Signing.local.xcconfig), release.sh
scripts/symbolicate-crash  a crash report's stacks → function names (§13)
Justfile                   test, test-fast, test-asan, test-exhaustive, build, bench, release, install-cli
docs/                      this file
BENCHMARKS.md              the measurement record (§12)
AGENTS.md, CONTRIBUTING.md working guide and contributor setup
```

The apps stay thin, with UI and wiring only. Logic lives in the package, so
`swift test` covers it.

Two library products: `GlassAct` (everything, for the Mac apps) and
`GlassActViewer` (Wire, Codec, Core, Transport, Session and AV1Decode: what a
viewer needs). The second also builds for iPadOS 27, for an iPad Viewer: Mac-only
code there (sign-in's password check, the agent socket and MCP server, the
Mac's computer name) sits behind `#if os(macOS)`, and CI builds the product
for iPadOS so nothing slips past it.

Both link the Rust library (GlassActHybridVideo and GlassActAV1Decode, through
AV1Core); GlassActCore and GlassActSession don't, so the CLI and the
agents build without it, and an app hands its session the decoders
(`ViewerSession.Options.videoDecoders`). Xcode never runs `just`: each app
target's first build phase runs `scripts/build-rust --xcode`, which builds
the library for the platform and architectures it's building (universal
for the Mac apps; iPadOS and its Simulator into `.build/rust/iphoneos` and
`iphonesimulator`, found by the iPad target's `LIBRARY_SEARCH_PATHS`, since
both are arm64), and for the Host copies the kernels' sources into its
Resources (`--shaders`; `AV1ShaderSource` reads them there).

---

## 10. History

Glass Act started from a v1 spec: tiles, last-writer-wins, ACKs and QUIC
(§1–§6), with later work reserved as phases P2–P8 (§11). BENCHMARKS.md
names its entries by those phases. Each has the numbers for its step, and
its decisions table lists what was tried and dropped. The phases:

| phase | what it became |
|---|---|
| v1 (M0–M4) | the package, wire and engines; invariant, property and fuzz tests; goldens under seeded faults; capture, QUIC, the two apps and the acceptance run (§10.1) |
| P2′ | DELTA records and NACKs (§4.8) |
| P3, P3′, P3″ | scroll, then window-scoped and horizontal scroll, then 2-D drag (§4.8) |
| P3b | the session tile cache (§4.8) |
| P6, P6b–P6e | HEVC video regions, the send governor and automatic send rate (§4.6, §4.9) |
| P7, P7b | lossless keyframes and the lossy first paint (§4.7) |
| P8 | pinned full-screen video, then the overlay and per-tile handoff (§4.6) |

Alongside those: the LZBITMAP and VP8L tile codecs, the cursor as metadata,
remote input and clipboard, mutual TLS with sign-in and approvals (§13),
geometry modes and the virtual display, single-window mode, and agents
(§14). P2 (palette), P4 (DCT) and P5 (Metal) were not built; §11 says why.

### 10.1 v1 acceptance

These are the v1 acceptance bars. Their status is in BENCHMARKS "§10.1 acceptance
status".

- All invariant, property and fuzz tests green. Goldens byte-exact at
  5 %/1 %/10 % across 3 seeds.
- `typing`: encode p95 ≤ 300 µs/batch; sustained ≤ 120 KB/s.
- `idle`: 0 datagrams after settle.
- `scroll` (4K): no capture starvation on loopback at 60 Hz.
- Loopback glass-to-glass p50 ≤ 35 ms at 60 Hz (measured: 34.6 ms).

---

## 11. Roadmap status

| v1 reservation | outcome |
|---|---|
| P2 palette + rANS + YCoCg-R | not built. LZBITMAP and VP8L took the text/UI role; cursor-as-metadata shipped |
| P3 COPY + scroll + cache | built as SCROLL (control TLV, not opcode 0x03) and CACHE (0x07) |
| P4 DCT + REFINE | REFINE measured and rejected (the diff was larger than full lossless); DCT superseded by video regions |
| P5 Metal surge path | not built; hardware HEVC covers surges |
| P6 video regions | built on its own stream (not opcode 0x08); pinned full-screen HEVC with the overlay is the only mode |
| P6 partial regions and codec ladder | not kept: hot-map partial-screen regions (with in-place resize) and the CPU-pressure codec demote/promote ladder; pinned full-screen video supersedes both (BENCHMARKS decisions table). AV1 returned on 2026-10-25 as a Viewer opt-in (vendored libaom), through the codec-keyed factory |

Open work is in GitHub issues (labels: `performance`, `security`, `research`,
`macos`, `agents`).

---

## 12. Working agreements

- **Different releases work together.** The wire only grows: a new
  message type, or new behaviour, fields and enum values behind a caps bit
  with the old path kept for peers without it. Existing encodings never
  change; `WireCompatTests` pins each message type's bytes as released
  builds send them. Bumping `WireVersion.current` drops every older release:
  a deliberate, very rare break that needs the owner's sign-off.
- **No new dependencies.** System frameworks only, plus the vendored libwebp.
- Every invariant keeps an `INV_*` test, and a failing one blocks merge.
- Perf-relevant changes include before/after `glassact-bench` output on a
  named trace. A regression over 10 % needs a written justification.
- When SDK API shapes differ from this document (especially
  Network.framework), match the SDK and record the delta in a `## Deviations`
  note at the top of the file.
- Keep BENCHMARKS.md current. It is the project's memory.

---

## 13. Security model

**Encryption:** always on, with no way to turn it off.
- QUIC is the only network transport, and QUIC requires TLS 1.3.
- That covers the control stream, the video stream and the pixel datagrams.
  QUIC datagrams get the same packet protection as streams.
- Both tunnels run full mutual TLS.
- Certificates travel after the handshake is encrypted, so a passive observer
  can't tell which Viewer key is connecting.

What an observer still sees:
- **Addresses and ports.**
- **That it's Glass Act.** QUIC Initial packets are encrypted with keys anyone
  can derive, so the `glassact` ALPN is effectively readable.
- **Traffic size and timing.** Because idle sends zero bytes (INV-10), when the
  screen changes, roughly how much, and possibly typing rhythm are all visible.
  This is a known limit: padding or cover traffic would cost the idle
  guarantee.
- **The Bonjour advertisement.** It's unencrypted and names the Mac.

**Identities:**
- Every key is P-256, in a self-signed certificate named `glassact-host`,
  `glassact-viewer` or `glassact-agent`.
- **Key ID:** the SHA-256 of the key's SubjectPublicKeyInfo DER (the standard
  SPKI pin), in lowercase hex. It names the key, not the certificate, so a
  re-issued certificate keeps the device's identity.
- **Key strings:** for people, a key ID is shown and copied as Bech32 with the
  prefix `ga` ("ga1" then 58 characters). The checksum catches typos instead
  of naming another key. Everything that takes a key accepts either form.
- **Host and Viewer** keep their identity in the data protection keychain
  (`KeychainIdentity`), in the app's own keychain access group:
  - The private key is made in the **Secure Enclave** when the Mac has one
    (Apple silicon, or an Intel Mac with a T2), so it can't be exported or
    copied to another Mac. Elsewhere it's a software key in the keychain.
  - Items are `…AfterFirstUnlockThisDeviceOnly` and never synchronized:
    each Mac has its own identity, so one can be revoked alone.
  - The access group comes from the `keychain-access-groups` entitlement,
    which needs the team's provisioning profile. It admits every build the
    team signs, Debug and Release alike, with no keychain prompts.
  - A build without that entitlement (no signing team) falls back to the
    file identity below. Any other keychain failure is an error, not a
    fallback: a silent switch would change the Mac's identity.
- **The `glassact` CLI** (headless agents), and unsigned builds, keep a file
  identity: PKCS#12 in `~/Library/Application Support/Glass Act` (directory
  0700, file 0600, written atomically), imported memory-only. A bare
  executable can't carry a provisioning profile. The PKCS#12 passphrase is a
  fixed constant, so the file's permissions are its only protection.
  - A key file that can be read but not imported (another passphrase,
    corruption) is replaced with a fresh identity. Peers then see a new key:
    a host refuses it as changed, and an agent is approved again.
  - Once an app's identity is in the keychain, its old key file is deleted.
- **Looking without making** (a fork's status report): `QUICIdentity
  .existingForApp` finds the identity `loadForApp` would use, keychain or
  file, and returns nil when there is none; it never makes, replaces or
  deletes a key. A Mac not unlocked since it started answers
  `errSecInteractionNotAllowed` (`KeychainIdentity.Failure.keychain`).

**Viewer → host:**
- The viewer pins the host's fingerprint if one was given. Once a session
  proves it, the Mac Viewer records it in `known_host_keys` for that
  `host:port` where nothing is recorded yet (`KnownHosts.rememberEntered`,
  never over another key), so later dials are pinned without it.
- Otherwise it trusts on first use and records `host:port <key ID>` in
  `known_host_keys`, with SSH accept-new semantics.
- A changed key is a hard refusal. The viewer never redials into it.

**Host → viewer:**
- Mutual TLS on both tunnels. The host's verify block admits only
  key IDs in `approved_viewers`, so everyone else is refused during the
  handshake, before any app data.
- What happens to an unknown key is the Host's **New Viewers** setting
  (`NewViewerPolicy`):
  - **Sign in** (default): refused with no dialog. The viewer then signs in
    over §3.9 with the name and password of the account running the Host
    (its short or full name). A match approves the key it presented, with
    full control. The Host posts a quiet notification.
  - **Ask**: an approval prompt, Don't Allow (the default) or Allow, with
    the verification code. Denials last for the current run.
  - **Don't allow**: refused, silently.
  - **Agents** never sign in. Their keys get the prompt (with View Only),
    unless new viewers aren't allowed at all.
- **Password checks** (`LocalAccountVerifier`) use OpenDirectory. A wrong
  name is refused without asking OpenDirectory. A wrong password counts
  toward the account's macOS `failedLoginCount`, so `SignInThrottle` keeps
  far below any lockout policy:
  - per address: free, then 5 s, 30 s and 2 min between tries;
  - for everyone: 5 failures per 15 minutes, then sign-in waits;
  - checks run one at a time, and every wrong answer takes at least 1 s.
- **A sign-in answer's host key is proven** (`SignInClient.Outcome.hostFingerprint`,
  darko-display): it is the key presented only once the connection got to
  ready, i.e. the host signed the handshake with it (TLS 1.3
  CertificateVerify). The verify block sees the certificate before that, and
  a certificate is public: a peer replaying the host's would otherwise read
  as the host reached at its address (`ConnectionPathSelector`'s probe). A
  `hostKeyMismatch` still reports the key presented instead.
- **The password only goes to the key the viewer trusts**: the pinned or
  known one, or on a first connection the key the refused dial just
  presented. A mismatch stops the exchange before anything is sent. A
  first-ever connection is still trust on first use: an active attacker on
  that very first exchange could capture the password. The viewer shows the
  host's key as the Host's Copy Host Key shows it
  (`QUICIdentity.abbreviatedKeyString`), so it can be compared.
- Both sides show a **verification code** for the pair of keys: 80 bits of
  SHA-256 over a domain separator (`…-v2`) plus both key IDs, as 16 Crockford
  base32 characters. Matching codes rule out a man in the middle, which also
  covers the viewer's first-use trust.
- `approved_viewers` has one line per key:
  `<key ID> [view] [kind=] [label=] [device=] [name=] [addr=] [approved=] [seen=]`.
  A bare key ID means full control.
- Another process may edit `approved_viewers` and `known_host_keys` too (a
  fork's command line). Each change is a read-modify-write under
  `FileStoreLock`, an exclusive `flock` on `<file>.lock` beside the file
  (never the file itself: the save renames a new file over it). It applies
  to the file as it is now, not the instance's copy, writes it whole (0600,
  atomic rename), and takes it into memory only once the file has it.
  `reloadFromDisk()` takes another process's edit without making one (a
  file that's there but can't be read throws, and nothing changes); the
  Host's `reconcileExternalApprovalsChange()` does that and then ends a
  connected or handshaking session whose key is gone at once, without
  suppressing the lock after it (a session reaching `.ready` is checked
  against the list again), sets the connected session's view-only flag to
  the file's, and tells the approvals observers, so the relay publishes the
  new list.

**Remote ingresses** (darko-display fork, §6.10): an ICE path (a viewer that
arrived through internet signaling) and a **public source address** on the
listener are admitted as `PacketAdmission.remotePinnedOnly`, whatever New
Viewers says:
- Approved keys only, checked by `QUICServer`'s `authorizeRemotePeer` inside
  the TLS verify block; nil refuses every remote connection (fail closed).
  The Host's `authorizeRemote` admits approved non-agent keys (an agent's
  certificate name or approval refuses it).
- `glassact-2` only: no sign-in exchange (a stranger can't try a password),
  no legacy two-tunnel ALPN (the `port + 1` listener refuses a public source
  outright), and the local policy is never asked, so no prompt goes up.
- **`LocalScope`** says which listener sources are local: IPv4 loopback,
  RFC 1918 and link-local; IPv6 loopback, link-local, `fc00::/7` (ULA,
  Tailscale's `fd7a:115c:a1e0::/48` with it) and any global prefix on-link at
  one of the Mac's interfaces (up, neither loopback nor point-to-point,
  48–128 bits), so a dual-stack LAN viewer keeps sign-in. IPv4-mapped IPv6 is
  judged as IPv4. **`100.64/10`** is local only on a packet that *arrived*
  on an interface up and point-to-point (`IFF_UP | IFF_POINTOPOINT`:
  Tailscale's `utun`) holding an IPv4 address in it
  (`Interfaces.pointToPointCGNAT`, interface indices), or on loopback (this
  Mac's own). The range is also ISPs' carrier-grade NAT (Starlink, 5G home,
  fibre), whose other subscribers' packets arrive on Wi-Fi or Ethernet even
  while Tailscale is up: remote, so no prompt and no sign-in. The listener
  socket asks for each packet's arrival interface (`IPV6_RECVPKTINFO`,
  which covers its IPv4-mapped packets too; `UDPSocket.arrivalInterface`),
  and the first Initial's decides; an unknown one (0) is no tunnel, so the
  range fails closed. Both rules read one interface snapshot (`getifaddrs`)
  at most 2 s old; an IPv4 source reads it only when it is in `100.64/10`.
  Everything else — a global IPv6 address or a port forward reached from the
  internet — is remote.

**Source addresses** (listener). A listener session's address moves (NAT
rebinding) only on a packet rust/quic authenticated — AEAD opened a packet
number it hadn't seen — that carried the highest packet number so far and
wasn't a probe (`gq_recv_ex`'s `GQ_RECV_MAY_MIGRATE`, RFC 9000 §9.3), once
the handshake is confirmed (`RustQUICConnection.adoptsSource`; Initial keys
derive from the client's DCID, so anyone who saw it can forge one). A
reordered or replayed packet never moves it. "Hadn't seen" includes
forgotten: the received set keeps only the highest 32 ranges (the ACK
frame's), and everything below the lowest it keeps counts as received
(`rx_floor`), so an old genuine packet replayed after loss pushed it out is
still a duplicate (`ReplayAddressTests`; before, one copied packet re-sent
after 33 loss gaps moved the session to the sender). Until confirmation the
address stays the first Initial's. `peerAddress` is `private(set)`, moved only by
`receiveOnly(…from:fromLen:)`, before anything is flushed. (Upstream moved it
on any packet carrying the session's connection ID, before decrypting: one
forged short header from anywhere steered the next flush to the forger;
`QUICAddressSpoofTests`.) A path session has no address to move: its path is
a connected 5-tuple.

**Classifying handshake slots.** `QUICServer` bounds in-flight unauthenticated
handshakes at `maxClassifying = 16` (10 s timeout), partitioned so no single
unauthenticated peer can exhaust the pool: at most `maxClassifyingPerSource = 4`
per port-stripped listener IP, at most `maxClassifyingPerPath = 2` per attached
path (AWDL, USB, ICE), and at most `maxClassifyingAttached = 8` across all
attached paths combined, reserving the remaining slots for the UDP listener.

**The Viewer is sandboxed** (App Sandbox, outgoing network only). It's the
app that decodes untrusted data from any Host it connects to (tile codecs,
video, the wire), so a flaw in its own code stays inside its container.
VideoToolbox's video is the exception: HEVC, and AV1 where the Mac has AV1
hardware, decode in a system service outside the sandbox. Glass Act's own
AV1 decoder (a Viewer without that hardware, §4.6) runs in the Viewer's
process, inside the sandbox: Rust, safe by default, capped at the region's
size before it allocates, and fuzzed (INV-6). So the Viewer decodes only
what it offered: a VIDEO_START for a codec it didn't advertise in HELLO_OK
is dropped (AV1 stays off unless the person opted in), and window
thumbnails go only through the WebP or AVIF decoder they claim, at most
1024 px a side. Its data
(known hosts, logs, the agent socket) lives in its container; its key is in
the keychain. It uses no private API. Its session log is mirrored to the
unified log (subsystem `app.glassact.viewer`), since other apps can't read
its container.

**Clipboard** (CLIPBOARD, §3.5): each app polls its pasteboard and sends a
text change to the other side while a session runs. An item a password
manager marks as concealed, transient or generated (the nspasteboard.org
markers, `ClipboardSync`) stays on its own Mac in either direction.

**Updates** (Sparkle 2.10.0, `Apps/Shared/AppUpdater.swift`; RELEASING.md):
- Each app reads its own appcast from the newest published GitHub release:
  `…/releases/latest/download/host-appcast.xml` or `viewer-appcast.xml`
  (`SUFeedURL`, from `Apps/Updates.xcconfig`). The Release workflow writes
  both with Sparkle's `generate_appcast`.
- An update installs only if it carries an EdDSA signature from the release
  key (the public half is `SUPublicEDKey`; the private half is the
  `SPARKLE_ED_PRIVATE_KEY` secret) **and** its code signature matches the
  running app's team. A build without a public key never checks: a fork, or
  any build before the key exists.
- Sparkle asks once whether to check automatically. **Check for Updates…**
  (both apps' menus) works either way.
- Install and Relaunch goes ahead even with a viewer connected; Sparkle only
  relaunches when someone chose it (automatic updates install at quit), and
  often the viewer chose it. The session drops for the restart and the
  Viewer's redial (`ReconnectPolicy`) brings it back. Holding the relaunch
  until the viewer left made the button look dead from the Viewer.
- The sandboxed Viewer installs through Sparkle's Installer XPC service
  (`SUEnableInstallerLauncherService`, with mach-lookup exceptions for
  `<bundle ID>-spks` and `-spki`).
- Host and Viewer of different releases work together (§12); only a wire
  version break (very rare) separates them. A Viewer that reaches a Host on
  another wire version stops redialing, says which side is behind, and,
  when the Host is newer, offers Check for Updates… (`onIncompatibleHost`).
  The `glassact` CLI says the same and stops.
- `GLASSACT_UPDATE_FEED` overrides the feed in Debug builds, for testing an
  update from a local server; the update still has to be signed with the
  release key. A release ignores it: any process of the user's could set
  it and fill the update dialog with its own notes and links.

**No telemetry; crash reports stay on the Mac** (`CrashReportStore`,
`Apps/Shared/CrashReporter.swift`). Neither app sends anything anywhere on
its own: no analytics, no crash upload. The one thing either fetches by
itself is its update feed (below), and only once the person has agreed to
automatic checks.
- Both apps take MetricKit's diagnostics, which arrive on the launch after
  an app crashed or hung: from `MetricManager` on macOS 27 and later, from
  `MXMetricManager` before that. A macOS 27 report is turned into the JSON
  `MXDiagnosticPayload` writes (`MetricKitReports`), so the rest is one path
  and one file format. Each payload is
  saved as JSON in the app's `CrashReports` folder, next to its
  logs: `~/Library/Logs/Glass Act/CrashReports` for the Host, the same path
  in the Viewer's container. Files are named
  `<host|viewer>-<kind>-<UTC time>-<hash>.json`; the newest 20 are kept.
  Each also gets one summary line in the app's log (the Host's status log,
  the Viewer's session log).
- A crash or hang the person hasn't answered brings up a small, non-modal
  notice: "Glass Act Host quit unexpectedly last time" (or "…was
  unresponsive"). The Host shows it in a small window of its own, and offers
  it at the top of its menu until answered; the Viewer shows it at the top
  of its connect window. **Dismiss** forgets it. **Report…** opens a new
  GitHub issue in the person's browser, prefilled from the payload alone
  (app version and build, macOS version, the exception, signal or hang
  duration, and the top frames as binary + offset, cut to keep the link
  under 6000 characters), with the report's path (home folder shown as `~`)
  and the file shown in Finder to attach. Nothing is submitted until the
  person submits it. Answered reports are remembered (`.seen`, by hash), so
  a payload MetricKit hands over again isn't shown again.
- The Objective-C exception *message* (`composedMessage`) is left out of the
  issue, since it can carry whatever the app had in hand; it stays in the
  file, which the person can read before attaching.
- **Help › Send Logs to Host** (Viewer) sends this launch's log, earlier
  logs from the last 24 h whose sessions were all with this host (another
  host's address, key and details stay off it), and the crash reports, over
  the session (§3.5 VIEWER_LOG). They land in the Host's
  `from-viewer` folder, on a Mac the same person chose to connect to.
- That folder is bounded, since any approved viewer can send to it
  (`ViewerLogInbox`): the newest 100 files and 128 MB are kept, one upload
  is open at a time (starting another closes it), a failed write drops the
  file, and a session's end closes what it left open.
- `scripts/symbolicate-crash` turns a report's stacks into function names
  with a release's dSYMs.

**Known limits:**
- Any process running as the same user can read the CLI's key file (and an
  unsigned build's), and can use the agent sockets. The Host's and Viewer's
  keys can't be read; code signed by another team can't use them either.
- Agent status is self-declared, by certificate name or the input flag, so a
  modified client can avoid agent policy.
- Prompts are bounded, not prevented: any new key can ask under "Ask", and
  an agent's key under "Sign in" too. One is on screen at a time, and after
  a Don't Allow none goes up for 10 s, doubling with each further denial up
  to 10 min (an Allow resets it; `ApprovalPromptGate`). A key turned away
  meanwhile is refused as usual and asks again on its next retry.
- First contact is only as safe as the person comparing codes.
- **A direct session can still be redirected by an attacker who sees its
  packets** (darko-display fork): one who forwards a genuine packet from
  another address before the original arrives (RFC 9000 §9.3.3) moves the
  address, since rust/quic answers PATH_CHALLENGE but never sends one (no path
  validation; it advertises `disable_active_migration`). They get ciphertext
  only, and an attacker so placed can drop the traffic anyway. The fix is a
  PATH_CHALLENGE initiator in rust/quic plus a "new largest packet number"
  receive flag, a follow-up. ICE paths aren't exposed: they're connected
  5-tuples behind ICE consent checks.
- A flood of spoofed Initials can fill a public listener's 16 handshake slots
  (`maxClassifying`): an admission denial of service until they time out.
  ICE is the recommended way in from the internet over a port forward; Retry
  tokens would close it.
- The Host is unsandboxed and uses two private APIs: CGVirtualDisplay, and
  login.framework's `SACLockScreenImmediate` to lock the screen (below).
  Remote input needs Accessibility, which no sandboxed app can have.
- **When a viewer leaves**, the Host puts the Mac back the way it was:
  - The display comes back first: its own mode, the virtual display gone,
    or the shared window back in place. That happens at once when the
    viewer left on purpose, or after 5 s when the connection dropped, in
    case it comes back. On purpose means its VIEWER_BYE said its user
    disconnected or quit; a goodbye from the viewer's watchdog or a failed
    session is a drop, although that stream closes cleanly too. With no
    goodbye (an older Viewer, or one lost on the way) a cleanly closed
    control stream counts as on purpose. The Host logs the reason
    ("viewer leaving — the user disconnected").
  - **Lock Screen When Viewer Leaves** then puts back a lock that was there:
    it locks only if the screen was locked when that run of sessions began
    (a reconnect within the grace keeps the first answer), so a Mac someone
    left unlocked stays unlocked. It locks 1 s after a leave on purpose, once the
    restore has settled (macOS refuses mode changes at the lock screen), or
    30 s after a dropped connection.
  - It locks with login.framework's private `SACLockScreenImmediate`, what
    the Apple menu's Lock Screen calls, so no shortcut setting or keyboard
    layout changes it. ⌃⌘Q posted as keystrokes is the fallback, where the
    call is missing or hasn't locked within a second: alone it was fragile (a
    remapped shortcut, a remapper, the key's position on another layout) and
    didn't lock a macOS 14.8 Host (#166). The lock is confirmed from the
    `screenIsLocked` notification or the session's state within 3 s; if it
    doesn't lock, the Host reports it.
- Bonjour advertises the computer name.

---

## 14. Agents

`GlassActSession` exposes a session to programs. A session is either:
- a **headless** agent connection (`HeadlessAgent`, run by `glassact daemon`),
  or
- the Viewer's own live session (`viewer.sock`, opt-in in Viewer › Settings).
  The Viewer is sandboxed, so the socket sits at the top of its container,
  `~/Library/Containers/<viewer bundle ID>/Data/viewer.sock`: the
  container's Application Support path is past a Unix socket path's
  104-byte limit. Other processes reach it by that path without a privacy
  prompt; the CLI finds it from `app.glassact.viewer`, or
  `GLASSACT_VIEWER_BUNDLE_ID`.

**`AgentDriver`:**
- Uses a computer-use vocabulary: screenshot, zoom, click, drag, scroll, key,
  type, waits, UI tree, windows, clipboard.
- Agent coordinates use a space whose longest edge is ≤ 1568 px. With
  `--size`, a virtual display makes agent coordinates equal host points.
- Reads and actions return the picture's `version` (an action's from before its
  input). `wait_for_change` with that as `since` returns at once if a tile changed
  after it, so a change that lands before the wait isn't missed. Viewer-side only:
  no wire change.
- A screenshot waits for the screen to settle, tolerating 0.5 % of tiles still
  changing.
- Every operation but `status` marks the agent active, watching included
  (screenshots, the clipboard, the window list): the Viewer shows Agent
  active and the host hears AGENT_STATE, as for input.

**Socket protocol** (`AgentSocket`):
- Newline-delimited JSON, `{id, op, args}` → `{id, ok, result|error}`.
- Sockets live in `…/Glass Act/agent/`: directory 0700, sockets 0600, with a
  `getpeereid` uid check.
- A request buffer over 8 MB drops the client.
- Numbers must be finite and within ±1,000,000 (coordinates, regions,
  durations); a drag has at most 1000 points (`maxDragPoints`), its own
  steps included. Anything else is an error, not a trap.
- A UI tree answer is kept only for a request still waiting for it, so a
  host can't plant the answer to the next one or fill the viewer's memory.

**Front ends:** the `glassact` CLI, and an MCP server (`glassact mcp`,
hand-rolled JSON-RPC 2.0 over stdio) whose tools mirror computer use.

**Host policy** (`AgentAccess`):
- A connection is an agent if its certificate name is `glassact-agent`, or if
  its input carries the agent flag.
- View Only blocks input, the clipboard (both ways), window control and the
  window list, and switching this Mac's display (Client Resolution or a
  virtual display; it gets native instead, or a scaled capture). It may read
  the UI tree.
- An agent whose control is off, paused or out of time is held the same way,
  and may not read the UI tree either (`refused`). That covers a person's
  viewer while its agent drives (AGENT_STATE active).
- **Nothing before the handshake:** the session's policy is loaded before
  the Host's HELLO goes out, and the engine acts on input, clipboard, text,
  window, UI tree, AGENT_STATE and RESIZE messages only once HELLO_OK has
  answered it (`HostEngine.sessionOpen`; releases and ending a shared window
  always pass). With no session loaded, `AgentAccess` admits nothing.
- One UI tree read runs at a time; a request while one runs is dropped.
- "Allow Agents to Control This Mac" is a global switch.
- Time limit: none, 15 min, 1 h (the default) or 4 h. When it runs out, agent
  input pauses until the user resumes it.
- **The human wins:** agent input is refused for 2 s after local HID input.
  Releasing a key or button the session holds always passes, so nothing
  sticks; a release of something it doesn't hold is input like any other
  (it would end the person's own drag). When a session ends, the Host lets
  go of every key and button it left held: a dropped connection never sends
  the ups.
- An audit log (`agent-audit.log`, 0600, rotated at 4 MB) records every action.
  Typed text is counted, not recorded, and so are key presses: only a
  shortcut (⌘, ⌃ or ⌥ held) is logged by key code. The agent's label has
  its control characters removed, so it can't forge a line.
- A headless agent leaving doesn't trigger the lock-on-leave.

A private display for agents is deferred (issue #7).

## 15. darko-display extensions

This fork (branch `darko-v26.12.0`) adds a small set of seams for
darko-display, whose own packages and apps build on them. Every one is
additive (§12): a stock peer ignores it, and with nothing attached the
engines, transport and apps behave exactly as upstream's. The exceptions
change how, not what: the present path's span copies and idle check (§5),
and the Mac Viewer's event-driven start (below) show the same pixels and
windows with less work.

**Wire.**
- Control type `0xDA` DARKO_EXT, either direction: `sub u8`, then a payload
  this package never interprets (darko-display's sub-ops live in its own
  package). The sub-op is required: an empty body is malformed (INV-6).
  Released peers skip the type by its length.
- The darko stream: one host-opened bidirectional stream at real-time
  priority (rust/quic `StreamPriority::RealTime`: after control, ahead of
  video and tiles; it borrows one packet from the pacer and keeps half of
  control's window reserve free), carrying audio only, prefixed `0xDA`
  (never control's first byte, HELLO `0x01`, nor
  video's `0x56`); the bytes after the preamble belong to darko-display.
  `QUICTransport.sendDarkoStream` opens it lazily and keeps it for the
  connection, reopening after a reset at most `maxDarkoStreams` (4) times:
  every host-opened stream counts against the viewer's 64-stream budget,
  which rust/quic never raises. A viewer demuxes it by preamble, like video,
  and reads it whether or not anything listens (`onDarkoStream`), so its
  flow-control credit always comes back and it never stalls the connection.
  A stock viewer files it under its ignored streams and drains it the same
  way. `onDarkoStreamReset` reports a mid-session loss on either side;
  an owner that attaches once the transport runs sets it with
  `setOnDarkoStreamReset`, which hops to the transport's queue.
  `sendDarkoStream(_:maxUnsentBytes:)` is the capped form for audio: it
  drops the whole send (and returns false) while the stream's backlog,
  `darkoStreamBacklogBytes` (bytes queued for the transport plus QUIC's
  unsent and awaiting-retransmit bytes, not those in flight), is past the
  cap, so a stalled link sheds fresh packets instead of queueing seconds of
  stale sound ahead of video. `defaultDarkoAudioMaxUnsentBytes`
  (16 KB) is about a second of AAC-ELD at 128 kbit/s. A send must be whole
  messages; the plain `sendDarkoStream(_:)` never drops.
- The bulk stream: a second host-opened bidirectional stream, prefixed
  `0xDB`, at bulk priority (video's): Overview thumbnails and other bulk
  bytes there queue behind control and the darko stream, never ahead of
  them. `sendDarkoBulkStream` opens it lazily, reopening after a reset at
  most `maxDarkoBulkStreams` (4) times from the same 64-stream budget;
  `darkoBulkBacklogBytes` measures its backlog as above. A viewer demuxes
  and drains it like the darko stream (`onDarkoBulkStream`,
  `onDarkoBulkStreamReset`, `setOnDarkoBulkStreamReset`), so a viewer that
  ignores it, or a stock one, still returns its credit.
- Darko-display claims caps bit `1 << 24` in its own package and sets it
  through `HostEngine.extraHelloCaps`; this package gives it no meaning.
- Fork allocations, away from upstream's sequential space (caps bits from 13
  up, control types from 0x20 up): caps bits 24–30 and control types 0xD0–0xD3
  are the fork's. 24: darko-display's package. 25 `videoArrivalReports` and
  0xD0 VIDEO_ARRIVAL (Wave 7.2, §4.9). 26 `videoHEVC444` (Wave 7.5). 27
  scroll phases (Wave 8.1, with 0xD2 if it needs a type). 28 the early
  geometry hint (Wave 8.3, 0xD1). 29 `videoArrivalFirstByte` (Wave 9.1,
  §4.9). 30 `videoReducedHEVC` (Wave 10A, §4.6). 0xD3 is free; every fork
  caps bit is now taken.
- Caps bit 30 `videoReducedHEVC` (Wave 10A): the Viewer offers it from
  `ViewerVideoDecoders.videoToolbox(av1:)` and `glassAct(av1:)`
  (`reducedHEVC`, default on: VideoToolbox scales a reduced stream up);
  the Host reads it into `HostEngine.reducedHEVCNegotiated` and codes a
  scaled stream only with it (§4.6 "The motion scale").
  `VideoRegionEncoder.setMotionScale` / `motionScalePercent` default to
  no-op / 100, so a wrapping encoder must forward them (darko-display's
  `BitrateCeilingEncoder` does, and since Wave 10A `setPTSGapCap` too,
  which it had dropped).
- Caps bit 26 `videoHEVC444` (Wave 7.5): HEVC Main 4:4:4 regions (§3.8,
  §4.6). Each side's offer is an A/B toggle, off by default
  (`RuntimeToggle`: its UserDefaults key or environment variable turns it
  on, and each side's `experiments` log line names it). The Viewer's
  (`viewerVideoHEVC444`, `glassact.viewer.videoHEVC444` /
  `GLASSACT_VIEWER_VIDEO_HEVC_444`) adds
  the bit in `ViewerVideoDecoders.glassAct(av1:)` and `videoToolbox(av1:)`
  (`offerHEVC444`, read at each dial) only where
  `VTRegionDecoder.canDecodeHEVC444`: a hardware-only decode session
  decodes a canned 64×64 Main 4:4:4 IDR and its four colours come back,
  probed once, and only with the toggle on. The same `VTRegionDecoder`
  decodes it. The Host's (`hostVideoHEVC444`, `glassact.host.videoHEVC444` /
  `GLASSACT_HOST_VIDEO_HEVC_444`) is `HostEngine.videoHEVC444`, read when
  the engine is made: HELLO carries the bit with HEVC, `hevc444Negotiated`
  needs the Viewer's, and each HEVC region's choice is
  `HostEngine.regionChroma` (`HEVC444Choice`: 4:4:4, or 4:2:0 and why), set
  before `onVideoCodecChanged` fires (again after a generation skip whose
  new encoder refused 4:4:4), which the Host's status line logs as
  `video codec: HEVC chroma=4:4:4` (or `chroma=4:2:0 (…)`);
  `HostStats.videoRegionsHEVC444` counts them. With the Host's toggle off
  nothing is asked or logged. The Viewer's session log gets
  `hevc444 offered=… hardware_decode=…` with its toggle on.
  `VideoRegionEncoder.setChroma444` / `chroma444Active` default to no-op /
  false, so a wrapping encoder (`HostSessionExtension.wrapEncoder`) must
  forward them, or its regions stay 4:2:0.
- Trackpad scroll phases (Wave 8.1): caps bit 27 (`WireCaps.scrollPhases`)
  and INPUT kind 8 (`PhasedScroll`, §3.8), a precise scroll with the
  gesture's `NSEvent.phase` and `momentumPhase` packed into INPUT's fixed 13
  bytes, so it passes every `(kind, x, y, a, b)` hook below unchanged. The
  Host app always advertises the bit (decoding is harmless: only a viewer
  that opts in sends kind 8) and posts kind 8 as kind 7's pixel scroll with
  `scrollWheelEventIsContinuous` 1 and Quartz's scroll and momentum phases
  (`PhasedScroll.makeCGEvent`: stationary posts as changed, a momentum
  cancel as its end). `PhasedScrollPoster` keeps the gesture its posts left
  open; `releaseHeldInput` (the session ended, or its key was made view
  only) ends it, the fingers' gesture cancelled and the momentum ended, so
  no app keeps tracking a gesture whose end never came. The engine counts a
  kind 8 that scrolls toward input → update latency, as kind 7.
  The Viewer sends kind 8 only with `RuntimeToggle.viewerScrollPhases`
  (`glassact.viewer.scrollPhases` / `GLASSACT_VIEWER_SCROLL_PHASES`, off by
  default on macOS, on on iOS/iPadOS since Wave 13A, read as each session
  starts running) and the host's bit
  (`ViewerController.sendsScrollPhases`); otherwise its scrolling is kind
  4/7 exactly as before. `ScrollForwarder` (the Mac Viewer's `scrollWheel`)
  maps the AppKit phases, sends every start and end of a gesture or its
  momentum even without a delta (may begin, began, ended, cancelled;
  changed or stationary only with a whole point), starts the carried
  sub-point fraction over at each start and drops it at each end, and keeps
  an open gesture's events, at the last position, after the pointer leaves
  the picture, so the Host sees it end. A wheel's lines stay kind 4.
  darko-display's input lease (`onPrepareInput`, below) sees kind 8 as a
  scroll, not a release: a paused lease may drop a gesture's end, which the
  next gesture or the session's end then closes.
- Wave allocations, outside upstream's sequential space (caps bits 13 up,
  types 0x20 up): caps bit 28 `earlyGeometry` and type `0xD1`
  EARLY_GEOMETRY, Wave 8.3's fast cold connect (§3.5, §3.8, §4.10), behind
  `RuntimeToggle.fastColdConnect` on each side. A released peer skips the
  type and ignores the bit.

**Handshake order.** `ViewerEngine.onHello` fires on every HELLO, with its
caps, before the engine answers: a DARKO_EXT sent from it reaches the host
ahead of HELLO_OK on the ordered control stream. `HostEngine` doesn't hold
DARKO_EXT for the handshake (§13's held messages act on this Mac; this one
only sets the session's mode), so a mode it carries is in force before the
session opens and its first encode tick.

**The Host's stage probe** (Wave 10B; telemetry only). Input → update
(`HostStats.inputUpdate*`, from a key, click, scroll or text arriving to the
first update that leaves after it) is split by the path of that update
(`InputUpdatePath`): tile datagrams (`inputUpdateLossless*`), a video frame
of a region that formed after the input arrived (`inputUpdateVideoForm*`:
its sync frame, the formation's cost), or a frame of a region already live
(`inputUpdateVideoLive*`). The Host's 2 s status line reads
`input→update <mean> ms (<n>: tiles … ms ×n, form … ms ×n, live … ms ×n)`.
INV-4's skips while sending is busy (`batchesDropped`, `sendBusySkips`) log
as `send-busy-skips`, and the captures ScreenCaptureKit's latest slot
superseded before the encode queue took them as `superseded`: both were
`capture-drops` before.

**Input drops and feature activity in the logs** (Wave 11; telemetry only).
Every place either side can drop, refuse or block an input counts it, as a
plain integer where the drop happens (strings only at log time), and each
side's periodic line reports this interval's non-zero counts as
`in_drop_<reason>=N` (`TelemetryFields`):
- Viewer, the session log's 5 s `stats` line (`ViewerController`):
  `off_picture` (a button pressed or released off the picture, the app's:
  `noteInputOffPicture`), `left_grid` (`dropsInputMappedInLeftGrid`'s drops
  on the queue), `not_running` (the engine wasn't running at the send:
  `ViewerStats.inputsDroppedNotRunning`; checked before the grid), then a
  fork's own (`telemetryExtraFields`, main): darko-display's input lease
  and the app's gate.
- Host, the 2 s status line (`bw …`, `HostController.reportTelemetry`):
  `pre_handshake` (the handshake gate's, §13:
  `HostStats.inputsDroppedBeforeHandshake`, INPUT and TEXT_INPUT; an
  in-session rebuild's new engine drops what came before its HELLO_OK),
  the injector's `stale` (a fence), `refused` (`admit`/`admitText`: a key
  made view only, the agent policy, no Accessibility) and `post_failed`
  (Quartz couldn't make the event: `HostInputPoster`'s posts answer false),
  `HostInputInjector.drops`; then each extension's
  (`HostSessionExtension.inputDropFields`).

A mouse button's down or up that is dropped also gets a line of its own as
it happens, on the side that dropped it (`InputDropLine`): the Viewer's
session log `input_drop side=viewer kind=down button=0 reason=<reason> …`
(`ViewerController.logInputDrop`, main; a fork's drops go through it too),
the Host's status line `input_drop side=host …` (the injector's
`HostInputPoster.buttonDropped`, with the generation the click arrived in
and the injector's now; the handshake gate's `onInputDroppedBeforeHandshake`).
Each side writes at most `InputDropLineLimiter.linesPerWindow` (4) such lines
a second; the drops held back past that are counted into the next line's
`suppressed=N`. Moves, keys and scrolls are only counted: a paused gate drops
every move.

The Host's status line also carries an `ab` group: which A/B features fired
this interval (`HostFeatureActivity`, deltas of their `HostStats` counters
and two states read at the line, only what fired): `vscale` (the live
region's motion scale while below 100 %), `vscale_dn`/`vscale_up`, `relief`
(thin-link relief in force) and `relief_on`/`relief_off`, `idle_ll` /
`idle_ll_tiles` / `idle_ll_bytes` / `idle_ll_over` / `idle_ll_motion`,
`two_tick`, `reuse`, `express` / `express_tiles`,
`burst_bound`, `settle_deferred` / `settle_costly` / `settle_held`,
`drain_ignored`; then each extension's own
(`HostSessionExtension.featureActivityFields`). A feature joins the group
with one line in `HostFeatureActivity.fields`.

**Input injection** (Wave 10B; `GlassActShare.HostInputInjector`). The Host
posts the Viewer's input (INPUT, TEXT_INPUT, a synthetic release, the release
of everything at a session's end, a display pick's pointer placement) through
one injector, which keeps what this session holds (keys, buttons, the held
press's click count, the trackpad gesture its phased scrolls left open) and
decides each post (a drag while a button is held, a key repeat, each held
modifier's side, a release); the app's `HostInputPoster` holds the policy
(agents and their audit, Accessibility, the locked-screen note) and Quartz.
With `RuntimeToggle.hostInputInjectionQueue` (an A/B, off by default; read
at launch) every step runs on a serial queue of its own, in the order it was
asked from `encodeQueue`; off, inline on `encodeQueue`, as before. The
engine still parses INPUT on `encodeQueue` (the handshake gate, §13, and
`onFilterInput`/`onFilterInputAt`, darko-display's input lease, keep their
arrival order there); each input carries the mapping `encodeQueue` had when
it arrived (`Mapping`: the picture's origin and size, one window or a
display) and the display's scale measured then (`HostInputPoster.scale`,
asked on `encodeQueue` for pointer input), its whole transform, so a resize
or a display pick before it in the control stream moves it and none after it
does. A slow post (the window server busy) then holds no encode tick, and a
tick (an encoder starting, VP8L) holds no post.
- Fencing: each step carries the generation it arrived in. The release of
  everything (a session's end, a key made view only) and `invalidate`
  (`HostControls.invalidateQueuedInput`: darko-display's input lease starting
  a new generation, before its releases) start a new one at once: steps from
  before that haven't run post nothing in their turn (`staleDropped`,
  `drops.stale`) except
  a release of what the session holds (an up, a key up, a gesture's end, a
  synthetic release), which still goes, in order, so nothing is left down;
  the release of everything runs after them. A reconnect's input never posts
  the last session's.
- Policy is asked in each step's turn, right before it posts: INPUT through
  `admit`, TEXT_INPUT through `admitText` (agent control and its audit), so
  a key made view only, or a session that ended, types and clicks nothing
  that waited.
- A down's or up's button index posts as 1 right, 2 other, anything else
  left, and is held as the button it posted (bits 0–2), so the release of
  everything lets go of it. The audit's one-denial-a-second throttle is
  locked (denials come from the injector's queue and the engine's).
- Held as the Mac holds it (Wave 11): a press or release changes the held
  state only once Quartz posted it, so a release that didn't post stays
  held; the release of everything keeps whatever it couldn't let go of for
  the next cleanup. A release that didn't post is also retried, three times
  at most (50, 150 and 400 ms on, on the steps' queue, or `encodeQueue`
  inline), for the very press it was for: each held press has a token, and a
  newer press of the same key or button, or a cleanup that let go of it,
  cancels the retry (darko-display's input lease already forgot the press,
  so nothing else would let go of it while the session goes on). One retry
  a press: the release of everything retries what it couldn't let go of
  too, unless that press's retry already waits; a key pressed again while
  its release is retried is a fresh press (a new token), not a repeat.
`HostInputInjectorTests` drive it with a recording poster, one post held
stuck across a resize, an invalidation, a view-only switch and a reconnect.

**Engine knobs** (Host, engine queue, set per engine — a rebuilt engine
starts with upstream's defaults, so the app re-applies them, below):
- `lossyFirstPaintEnabled` (default true): the cold start's q90 first paint
  (§4.7). Off, the first picture is the lossless keyframe alone.
- `videoSuppressed` (default false): no region forms (`formRegion`, which
  both the cold start and `videoPhase` go through; a codec upgrade needs a
  live region). Turning it on dissolves a live region as the quiet dissolve
  does: tiles whose ACKed
  canvas matches are revealed, the rest repainted losslessly. With both off,
  the viewer only ever presents tiles exactly as captured (INV-8's canvas,
  with nothing over it).
- `regionQuietFloorTicks` (default nil): a floor under the region's
  adaptive quiet limit (§4.6), bounded to an hour; the wall-time dissolve
  scales from the same limit.

**Packet paths** (§6.10). `PacketTransport`, `PacketPathInfo` and
`PacketAdmission`; `QUICTransport.connect(path:fingerprint:identity:queue:)`,
`pathInfo` and `onPathChange`; `QUICServer.attach(path:admission:)` and its
`authorizeRemotePeer` (nil refuses every remote connection); and
`ViewerSession(path:fingerprint:identity:options:)` /
`ViewerController(path:fingerprint:identity:cursorMetadata:videoDecoders:deviceName:)`,
each with `pathInfo` and `onPathChange` (main). Remote admission and the
listener's source-address rule are in §13.

**Viewer hooks.** `ViewerSession.onDarkoStream` delivers the darko stream
with each chunk's `MonotonicClock` arrival time, stamped on the apply queue
before any hop; `onDarkoBulkStream` delivers the bulk stream the same way,
and `onDarkoBulkStreamReset` reports its loss.
`ViewerController.onPicturePresented` reports every flip the present path
passes to `recordGlassToGlass`: the frame's capture timestamps (the Host's
clock) and the Viewer's time at the flip.
- `ViewerSession.transportRTT` (any thread): QUIC's smoothed and minimum RTT
  (RFC 9002); `ViewerController.transportRTTMedianUS` is the smoothed one,
  the running central estimate the transport keeps (it keeps no true
  median), nil until the first ACK: the real path's RTT, LAN, WAN or relay,
  for audio's jitter target.
- `ViewerController.currentPresentedScalePct` (main): the presented scale
  last sent with `updatePresentedScale`, 0 before any.
- `ViewerEngine.hasPendingPresent` / `ViewerController.hasPendingPresent`
  (any thread, lock-free): changes wait for the present path (§5's idle
  check, which adds the presenter's own debt through `wantsBlit`).
- Readiness events instead of polling, main thread:
  `ViewerSession.onConfigured` / `ViewerController.onConfigured` with the
  grid when the HELLO configures the canvas (once a connection, after
  `onRunning`), and `onPictureReady` with the grid each time real content
  first reaches the canvas (after configuring and after each in-session
  reconfigure; the engine's `onPictureReady` as `hasCurrentPicture` turns
  true). A wait that begins later checks `hasPicture` once, as the content
  may be there already. The Mac Viewer opens its session window from these,
  without its 100 ms configuration poll and 50 ms first-picture poll, and sets
  the handshake geometry before `start` (the comment always said so).
- Snapshots, any thread, never a wait on the apply queue (Wave 10C): the
  host's caps (`hostCaps`, `hostSupportsWindowList`/`VirtualDisplay`/
  `DisplayList`), the canvas grid (`configuredGrid()`), whether a picture is
  on it (`hasPictureNow`) and whether a screen choice is pending
  (`displaySelectPending`) are an atomic and a `Mutex` written on the apply
  queue as the engine changes them, before the callback that announces the
  change hops to main: a read in `onRunning` or `onConfigured`, in either
  order, sees both. Each `queue.sync` they replaced held main for whatever
  apply work was running. `onGeometryChanged` carries the new grid, and
  `ViewerSession.onGridConfigured` (apply queue) starts the grid's present
  surfaces there (`prepareSurfaces`, any thread), before main hears of it.
  `ViewerController.inputGridIsCurrent` (main) is false while the engine has
  a grid the app hasn't been handed yet: input mapped then is in the old
  grid's pixels. Grids are told apart by `ViewerEngine.gridEpoch`, which
  moves at every grid install (the first HELLO and each re-HELLO, one at the
  same size too); the snapshot carries it (`configuredGridEpoch`), and
  `ViewerSession.onGridAnnounced` (main) hands it over right after the
  `onConfigured` / `onGeometryChanged` that announced the grid, as
  `ViewerController.announcedGridEpoch`.
- The session log's stall probe and telemetry are main-queue
  `DispatchSource` timers, which fire in every run-loop mode: a default-mode
  `Timer` waited out an open menu and logged it as a 2 s stall. The
  clipboard and subtitle timers run in the common modes.
- A flip's glass-to-glass samples are only appended on main
  (`ViewerController.recordGlassToGlass`); the 5 s stats line summarizes
  the interval's (`g2g_p50_ms` …) and `session_end` the session's. The 2 s
  console line that sorted and formatted the whole 5,000-sample window on
  main went in Wave 11 (nothing parsed it); its 2 s refresh of the clock
  offset and the engine's diagnostic line run on the engine's queue.
- The Mac Viewer keeps one session window across sessions
  (`CanvasWindowReuse`, Wave 10C): made deferred at launch, ordered out
  (cleared first: no picture, pointer, notice or status left to flash)
  when a session ends, and ordered in with a fresh canvas view and a fresh
  window's limits at the next; making it at each connect held main for
  ~450 ms while the first picture waited. Its close button, windowed, ends
  the session and orders it out, after the connect window is shown. A
  window in full screen or its transition is never ordered out: it closes,
  and the next session makes a new one. Each session sets the window's
  green-button role (`CanvasWindowReuse.fullScreenRole`): full screen of its
  own for a whole display, none for a shared window (its green button zooms,
  which drives the host window to full screen). The switch to the session
  window changes the connect window's state without animation and orders it
  out without its fade.

**Input hooks** (one guard per side for every Viewer — Mac, iPad, iPhone —
and nil by default, which is upstream's behaviour):
- `ViewerController.onPrepareInput` (main, synchronous): asked at
  gesture/key recognition, before anything is queued, for every input the
  person sends — `sendInput` and `releaseHeldInput`'s releases (an agent's
  input goes through `ViewerSession` and isn't asked) — with the wire's
  values (`kind`, canvas `x`/`y`, `a`, `b` as `Int32`). It answers a
  `ViewerController.PreparedInputAction`: `.allow` sends the input as
  before; `.drop` queues nothing, and `held` doesn't count it (a release
  `sendInput` dropped stays held, for `releaseHeldInput` to retry; one
  `releaseHeldInput` dropped is gone, left to the Host's lease expiry); and
  `.allowWithPrefixExtension(sub:body:)` sends DARKO_EXT (`sub`, `body`) then
  the input in one engine-queue turn (one control write, only while the
  engine runs: otherwise it counts in `inputsDroppedNotRunning`), so the two
  are adjacent on
  the ordered control stream and the Host hears the extension first. Any
  stamp is taken by the hook itself, never re-stamped on an async queue.
  With `ViewerController.dropsInputMappedInLeftGrid` on (off by default,
  upstream's behaviour), each input carries the grid epoch it was mapped in
  (`announcedGridEpoch`), and its engine-queue turn drops a move or a press
  (`inputNeedsItsGrid`) whose grid the engine has left meanwhile: a HELLO
  already queued ahead of it can install a new grid and answer HELLO_OK,
  after which the host admits input at the new grid's pixels. Releases, keys
  and scrolls always go (a dropped release could leave a button down on the
  host). Drops count in `inputsDroppedForLeftGrid`; the input counts as sent
  for `held`.
- `HostEngine.onFilterInput` (engine queue): each INPUT, once the handshake
  gate (§13) passed it, with its wire values (`kind` with its flags); false
  drops it before `onInput` injects it, and it doesn't open an input →
  update latency measurement. `onFilterInputAt` and `onDarkoExtensionAt` are
  the same hooks with the message's arrival, `arrivedUS`: the `nowUS` its
  `handleControl` got, which the Host stamps on the transport's queue before
  the hop to the engine queue. Set, each is asked instead of its plain hook.
- `HostControls.injectSyntheticRelease(kind:x:y:a:b:)`, below.

**Apps.** The apps stay upstream's sources; a fork adds behaviour through
two extension points and replaces only their one-line default factories,
`makeHostExtensions` (`Apps/Host/HostExtensions+Default.swift`) and
`makeViewerExtensions` (`Apps/Viewer/ViewerExtensions+Default.swift`),
which return none here: a fork's project compiles its own definitions in
place of those two files. With none, every call site below is a no-op.
Beside each factory is a command-line hook, `handleHostCLI(_:)` and
`handleViewerCLI(_:)` (main thread), the very first thing `main()` runs,
before the build line is printed and before `NSApplication` exists, so a
command that prints JSON owns stdout. An exit code ends the process with
it; nil (upstream's default) launches the app.

*Host* (`Apps/Host/HostExtensionPoint.swift`). `HostExtension`, main
thread: `hostDidLaunch(_:)` once, at the end of
`applicationDidFinishLaunching`, after the Host started listening;
`statusMenuItems()`, the status menu's Options section, each time it
opens; and `session`, its `HostSessionExtension`, read once at launch.
`HostController.liveSnapshot` (main) is a read-only `HostLiveSnapshot` of
the Host now (listening, its key and where it's kept, the session's key,
the capture target, the last status line, counts) for a status report.
The session half, each hook on the queue it names:
- `sessionBegan(transport:)` (main) at the transport's `.ready`, where the
  Host reads the peer for AgentAccess, so `transport.peerCertificate` (an
  agent or not) and `remoteAddress` are known; it comes before the
  engine's start is queued. `sessionEnded()` (main) pairs with it: only a
  session that began ends.
- `configure(engine:transport:controls:)` (encodeQueue) on every engine
  the Host builds, the session's first and each in-session rebuild
  (resize, display pick, auto-scale): always after `sessionBegan` and
  before that engine's `start` (its HELLO). An engine made before `.ready`
  is configured at the `.ready` hop, one made after as it is made. Flags
  and callbacks don't carry over from the engine it replaces.
- `wrapEncoder(_:)` (encodeQueue): each video encoder as the engine makes
  it, chained through every extension; returns the encoder the engine uses.
- `allowsAutoScale()` (main): every extension must allow link pressure's
  halved capture (§4.9) before the rung comes down.
- `captureTargetChanged(_:)` (main): what capture shows changed, coalesced
  per main-queue turn (the Host sets window, display and filter in either
  order). `HostCaptureTarget` carries `windowID` (0: the full display),
  `sharedDisplayID`, `virtualDisplayID`, and in single-window mode
  `windowOwnerPID` / `windowOwnerName`, the picked window's app from the
  Host's own `SCWindow` list.

`HostControls`, what an extension may ask of the Host (`HostController`
conforms):
- `encodeQueue` (any thread): the queue the engines are confined to, where
  `configure` and `wrapEncoder` run.
- `baseRateLimit` (any thread): Options › Bandwidth as a `RateLimit`; each
  engine has it before `configure`. Changing the setting in session sets
  the running engine's `rateLimit` to it directly (stored first, as the
  `glassact.bandwidthLimitMbit` default, then queued on `encodeQueue`), so
  an extension that tightens the limit re-applies its own after.
- `setCaptureScale(_:)` (main): capture at 50–99 % of the full size, or at
  the full size (nil or 100), clearing auto-scale's rung first so a halved
  capture comes back too. Nil on the physical display restores its own
  pixels (its mode's, within the wire's largest canvas), undoing Scale Down
  and a refused Client Resolution switch too, and stops Scale Down re-fitting
  later display changes; 100 keeps the capture's own size. In session,
  full-display sessions only; a later geometry change (a Viewer resize, a
  display pick) captures at its own size.
- `captureIsReduced` (main): the full-display capture is below its full
  size: by the Host's own doing (auto-scale's rung or `setCaptureScale`,
  including one inherited by a reconnect within the disconnect grace), or,
  sharing the physical display, below its mode's pixels for any reason
  (Scale Down, a refused Client Resolution switch, the wire's size cap). A
  successful Client Resolution switch is not reduced: the capture is the
  display's new mode. Each change is followed by an engine rebuild, so an
  extension may re-read it after each `configure`.
- `injectSyntheticRelease(kind:x:y:a:b:)` (encodeQueue, synchronous, so
  from `onFilterInput` or a timer there it lands ahead of the next input):
  releases one key (kind 6, `x` the key code) or mouse button (kind 3, `b`
  the button, at canvas `(x, y)`, mapped and clamped as the Viewer's own
  release would be) that this session's input pressed and hasn't released,
  bypassing `onFilterInput`; anything else is a no-op, so nothing the person
  at the Mac holds is lifted. (With the input queue below, it is that
  queue's next step, and whether it holds is decided in its turn, after
  every input asked before it.) darko-display's input lease releases the
  session's held keys and buttons once, at the last accepted pointer
  position, when a lease generation expires.
- `invalidateQueuedInput()` (encodeQueue): the input lease started a new
  generation; input the Host queued and hasn't posted yet posts nothing but
  its releases of what the session holds (§15 "Input injection",
  fencing). darko-display calls it before the generation's releases.
- `attachRemotePath(_:)` (main): hands an ICE path to the listener's server
  as `.remotePinnedOnly` (§13: approved non-agent keys, `glassact-2` only, no
  prompt, no sign-in); the server owns it from there. Without a server it's
  cancelled.
- `attachLocalPath(_:)` (main, fork addition): the same for a nearby link
  (peer-to-peer Wi-Fi while the Host's pairing window is open), admitted as
  `.local`: the Host's own policy, so approved keys, the approval prompt and
  sign-in, on `glassact-2` only (a path has no legacy tunnel). It shares
  `maxPaths` with ICE. Without a server it's cancelled. Sign-in is a dial of
  the Host's address, which a viewer can't make over a peer-to-peer or USB
  link, so on those paths an unknown key gets the approval prompt whenever
  New Viewers isn't Don't Allow, under Sign In too (`QUICServer`'s
  `authorizeLocalPathPeer`, asked with the path's `pathInfo`).
- `setCaptureExcludedWindows(_:done:)` (main, fork addition): windows a
  full-display capture leaves out (`SCContentFilter(display:excludingWindows:)`
  of the windows still listed), kept for every later display filter the Host
  makes: capture start, a display pick, a virtual display, a recovered
  stream, a return from single-window mode, and DISPLAY_LIST's thumbnails.
  A running capture takes it live through `ScreenCapture.update(filter:)`
  (`SCStream.updateContentFilter`, no restart or engine rebuild), falling back
  to a restart at the same size. `done` (main) gets whether the running
  capture now leaves them out: true at once for a running single-window
  capture (a window filter shows nothing else), else only once that capture
  (the one running when the call began, not one stopped or restarted since)
  took a filter built against them. With no capture running there's no
  filter to confirm, so a non-empty set is false (an empty one true): the
  ids wait for the next start, which builds them in and fires
  `captureTargetChanged`. False too while the capture is, or the next one
  will be, the system picker's filter (Choose Display…), which can't take an
  exclusion, for a window ScreenCaptureKit doesn't list yet, or when the
  update and restart both failed. A call superseded by a newer one, or by a
  capture change mid-update, gets the newer outcome. An extension re-checks
  after `captureTargetChanged`. Fail closed: no stream starts on a display
  filter that shows them. Recovery builds the rebuilt stream's filter with
  them (`ScreenCapture.excludedWindows`,
  `CaptureBackend.content(for:excludingWindows:)`), and a full-display filter
  from before them (kept across a window pick or a virtual display) is
  rebuilt through a fresh listing before `restartCapture` uses it.
  `onCaptureExclusionLost` (main, set once) hears when a reconcile of the
  Host's own, with no call waiting on it, finds the running capture can't
  leave them all out.
- `lockScreenNow(_:)` (main, fork addition): locks this Mac now, as the
  post-session lock does (`SACLockScreenImmediate`, ⌃⌘Q as the fallback);
  the closure (main) gets whether the screen locked within 3 s, by the
  session's state (`CGSessionCopyCurrentDictionary`); a `com.apple.screenIsLocked`
  notification, which any process can post, only prompts a look at it.
- `onRemoteInputWhileLocked` (main, set once, fork addition): runs on main,
  coalesced, as the Viewer's input (a click, scroll, key down or typed text)
  goes to this Mac while its screen is locked. At the password prompt
  loginwindow's Secure Event Input hides those keystrokes from other
  processes' event monitors, so this is how an extension learns a password
  was typed from the Viewer.
- `signWithHostKey(_:)` (any thread): an ECDSA P-256 / SHA-256 signature
  (X9.62 DER) by the Host's identity key, which never leaves the Host (a
  Secure Enclave key included); nil without an identity. `hostPublicKeyX963`
  (any thread): that key's public half, 65 bytes; its SPKI hash is the Host's
  key ID.
- `remoteViewerFingerprints` (main): the approved keys a remote path may
  admit (agents left out). `addApprovalsObserver(_:)` (main): a closure run on
  main after every change to the approvals (approve, sign-in, forget, rename,
  view-only, last-seen notes — so also when the set didn't change), kept for
  the Host's lifetime beside the app's own `onApprovalsChanged`.
- `sharedWindowElement` (main): the shared window's Accessibility element in
  single-window mode (the one the Host restores on revert; asking snapshots
  its original frame first), nil for a full display or without
  Accessibility. `sharedWindowGeometryChanged()` (main): an extension moved or
  resized it; the Host re-reads its frame, so input maps through the new
  origin (a move alone too: the recapture returns early at an unchanged
  size) and capture follows a new size. Single-window sessions only. From
  then until the next pick the extension owns the frame: the Host never puts
  its pick-time snapshot back over it, nor snapshots the extension's frame as
  the original. The Host's Accessibility calls to the window's app time out
  after 0.5 s, so a hung app can't stall main.

*Viewer* (`Apps/Viewer/ViewerExtensionPoint.swift`). `ViewerExtension`,
main thread:
- `viewerDidLaunch(_:)` once, at the end of
  `applicationDidFinishLaunching`, after the connect window and the menus
  were built, with the app's `ViewerAppControls` (`ViewerAppDelegate`
  conforms): `knownHosts`, the instance the Viewer's dials read, so a key
  remembered there is the next dial's pin; `nearbyHosts`, what the connect
  window's Nearby browse lists now (a listing, not an identity: a dial to
  one still pins the key it expects); and
  `connect(host:port:fingerprint:name:)`, a dial pinned to `fingerprint`
  whatever was typed or remembered for that address (never trust on first
  use), its session called `name`. Its redials keep the pin until the
  session ends or the user connects anew; it is ignored while a connection
  is in progress. And
  `showSessionStatus(_:)`: a short status in a pill over the top of the
  session's picture, inside its window (nil hides it), kept for a session
  window that opens later and cleared when the session ends.
- `connectSection()`: a section of the connect window below Nearby, built
  once with the window. `settingsPictureSection()`: rows at the end of
  Settings › Picture. `viewMenuItems()`: items at the end of the View menu,
  built once at launch. `helpMenuItems()`: items in the Help menu right
  after Send Logs to Host, built once at launch.
- `connectTyped(_:)` (Wave 10B-2): the connect window's Connect, before the
  Viewer dials what was typed (or picked from Nearby). `ViewerTypedConnect`
  carries the host, the checked port and the key typed under Advanced, as
  they were when Connect was pressed, `finish` and `dialAsTyped`, the
  Viewer's own dial of that address and key as it would have made it. True
  takes the Connect over (the first extension to return true wins): the
  extension calls `finish` and, if that's true, dials through
  `connect(host:port:fingerprint:name:)` or not at all, or calls
  `dialAsTyped`. Until then the window shows it connecting, with Cancel.
  Every Connect is an attempt with its own token (`TypedConnectAttempts`,
  GlassActSession): a newer Connect (a raw address or a custom port
  included), Cancel or the session's end invalidates it, and its `finish`
  and `dialAsTyped` refuse, so a probe for an older Connect never dials.
  False, or a port to fix, and the Viewer dials what was typed, as
  upstream. A redial and `--connect` aren't asked.
- `connectsSuperseded()` (Wave 10B-2 review): the connect window's Connect
  was pressed (before what was typed is checked) or its Cancel; a probe the
  extension still runs for an earlier Connect of its own (a saved Mac's
  row) dials nothing.
- `videoDecoders(_:host:port:)`: what the next dial decodes and offers,
  given the Viewer's own choice and the dial's address (so a fork can tell
  a stock Host it has seen before); before that dial's `sessionWillStart`.
- `makeController(for:)`: the dial's `ViewerController` (say,
  `ViewerController(path:…)` over a path the extension connected, §6.10), or
  nil for the Viewer's own `ViewerController(host:…)`. `ViewerDialTarget`
  carries what the Viewer's own would be made with: host, port, the pinned
  key, this Viewer's identity, cursor metadata, the decoders after every
  `videoDecoders`, and the device name. The first extension to return one
  wins; the Viewer wires and starts it like its own (`sessionWillStart`
  included).
- `sessionWillStart(_:host:port:)`: the dial's `ViewerController` before
  `start`, to attach engine and session hooks (`controller.engine` is
  confined to `controller.queue`). `sessionDidEnd()`: that controller
  stopped, the session ended or the dial failed (a redial starts over with
  `sessionWillStart`).
- `hostKeyForgotten(host:port:fingerprint:)`: Forget Saved Key in the
  key-changed alert. `host:port` presented another key than `fingerprint`,
  the key its dial pinned, and the Viewer forgot its own pin for that
  address; the extension forgets what it keeps under that key (a saved
  Mac's record and its other addresses' pins), so its next dial doesn't
  pin the old key again. The alert offers Forget whenever the dial pinned
  a remembered key, a fork's saved Mac's included; never for the Host key
  entered under Advanced, nor for a sign-in's key on a dial that pinned
  none (trust on first use): Cancel only.

*App folder.* `AppPaths.folderName` is the app's `GlassActAppFolder`
Info.plist string, else "Glass Act" (also for an empty name, one with a
`/`, `.` or `..`); `dataDirectory` (`~/Library/Application
Support/<folder>`) and `logsDirectory` (`~/Library/Logs/<folder>`) follow
it. A fork's Host sets its own, so its identity, approvals and logs stay
apart from a stock Glass Act Host's on the same Mac. The sandboxed
Viewer's are already in its own container.
