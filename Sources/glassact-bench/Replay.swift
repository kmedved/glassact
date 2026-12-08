// replay — feed a .scap trace through the host engine (§7 Replayer).
// Modes: encode-only (ReplayEncode.swift) and the full faulted host→viewer
// loop with the golden divergence check (ReplayLoop.swift).
import Compression
import GlassActCodec

/// Flags that only mean something in `--mode loop`.
private let loopOnlyFlags = ["drop", "dup", "reorder", "latency", "seed", "video", "golden", "av1-vbr", "av1-target-pct", "no-fresh-queue", "no-link-reports", "av1-qmax", "max-qp", "settle-s", "min-encoder-cap", "prefer-smoothness", "no-codec-upgrade",
                             "link-mbit", "link-buffer-ms", "hybrid-q", "hybrid-colour", "hybrid-key-ms", "hybrid-key-link-ms", "hybrid-min-qindex", "hybrid-fast-cdef", "no-key-complexity", "frames", "score-every",
                             "fault-decode", "fault-reset", "fault-dissolve", "check-pictures",
                             "no-check-pictures", "fault-reset-untold", "decoder", "chroma", "score-rgb-every",
                             "power-save", "power-save-idle-ms", "pause-at", "pause-s", "repeat",
                             "quic-sender", "quic-cwnd-kb", "power-save-host", "quic-pacer", "quic-pace-burst-kb", "quic-pace-burst-adaptive", "link-kbit", "no-app-drain",
                             "stall-ms", "stall-every-ms", "link-steps", "inputs",
                             "loss", "burst-loss", "loss-dir", "uplink-mbit", "uplink-kbit", "uplink-buffer-ms", "uplink-latency"]

/// The flags that need `--quic-sender` (its model alone has them).
private let quicSenderOnlyFlags = ["quic-cwnd-kb", "power-save-host", "quic-pacer", "stall-ms", "link-steps",
                                   "loss", "burst-loss", "uplink-mbit", "uplink-kbit", "uplink-latency"]

let replayCommand = Command(
    name: "replay",
    summary: "replay a trace through the host engine (encode-only or full faulted loop)",
    flags: [
        .trace,
        .choice("mode", ["encode", "loop"], "encode-only or full loop (default encode)"),
        .int("drop", "<pct>", 0...100, "loop: datagram drop % — Host → Viewer tile datagrams only (with a bottleneck, those that got through it), never a stream packet (control, video), an ACK or the Viewer's control; on --quic-sender the stack declares them lost and doesn't send them again (RFC 9221). A lossy path: --loss (default 0)"),
        .int("dup", "<pct>", 0...100, "loop: datagram duplicate % — Host → Viewer datagrams as --drop's, delivered twice (default 0)"),
        .int("reorder", "<pct>", 0...100, "loop: datagram reorder % — Host → Viewer datagrams as --drop's, each delayed 0-30 ms more (default 0)"),
        .span("latency", "<lo-hi>", "loop: one-way latency range in ms, e.g. 20-80 (default 0-0)"),
        .int("seed", "<n>", 0...Int.max, "loop: fault RNG seed (default 1)"),
        .int("link-mbit", "<n>", 1...10_000, "loop: a thin link — everything the host sends shares one n Mbit/s bottleneck (default none)"),
        .int("link-kbit", "<n>", 64...10_000_000, "loop: --link-mbit in kbit/s, for links under 1 Mbit/s (plane Wi-Fi's 300)"),
        .bool("inputs", "loop: a key down (INPUT kind 5) reaches the Host just before each event's capture (a capture ≥ 80 ms after the last, short of the whole screen), so its input → update by path prints (darko-display Wave 10B; changes what the Host does: its input timers)"),
        .bool("no-app-drain", "loop: no drain ticks between frames (by default, as the Host app, the encoder ticks on the last frame at ~30 Hz once frames have stopped for 100 ms and it still has work)"),
        .int("link-buffer-ms", "<n>", 1...60_000, "loop: the bottleneck's buffer, as time at its rate (default 2000, airline Wi-Fi depth)"),
        .span("power-save", "<lo-hi>", "loop: Wi-Fi power save on the Viewer's downlink — after --power-save-idle-ms with nothing arriving, the next packet waits lo-hi ms for the radio to wake (a jittery path with no bottleneck; the modeled RTT sees it)"),
        .int("power-save-idle-ms", "<n>", 1...10_000, "loop, --power-save: how long the radio stays awake after a packet (default 50)"),
        .bool("quic-sender", "loop, --link-mbit: the Host's sends shaped as the shipping QUIC stack shapes them — one DeliveryRate window for control, video and paced datagrams, packets out unpaced as it opens, every packet drop-tail at the bottleneck and stream packets sent again; video in flight isn't backlog (default: InProcLink, where video waits for room and never drops)"),
        .bool("quic-pacer", "loop, --quic-sender: the stack paces its packets too, as rust/quic's Pacer does from Wave 1 (1.25 × its bandwidth estimate, a 4 ms burst within 16–256 KB; control may borrow a burst)"),
        .int("quic-cwnd-kb", "<n>", 4...1_000_000, "loop, --quic-sender: a fixed congestion window of n KB in place of DeliveryRate's"),
        .int("quic-pace-burst-kb", "<n>", 16...256, "loop, --quic-pacer: the stack's pacer bursts at most n KB once DeliveryRate leaves startup (Wave 7.1's RuntimeToggle.wifiTightPacerBurst: 16)"),
        .bool("quic-pace-burst-adaptive", "loop, --quic-pacer: the stack's thin-link burst (Wave 10A's RuntimeToggle.thinLinkPacerBurst) — once DeliveryRate leaves startup, under 11 Mbit/s of its rate the burst falls below 16 KB, linearly to 6 ms of that rate at 8 Mbit/s and under, never under 2 packets; prints where its smallest burst and pacing rate sat ('stack pacer thin-link burst')"),
        .span("power-save-host", "<lo-hi>", "loop, --quic-sender: Wi-Fi power save on the Host's downlink — once it has sent and received nothing for --power-save-idle-ms, what reaches it (ACKs, the Viewer's control) waits lo-hi ms for its radio"),
        .span("stall-ms", "<lo-hi>", "loop, --quic-sender: Wi-Fi stalls of lo-hi ms, both ways at once — what would reach either side meanwhile waits for the stall's end and arrives then, in order, nothing lost (a 6 GHz LAN's 0.4–1.6 s silences)"),
        .span("stall-every-ms", "<lo-hi>", "loop, --stall-ms: lo-hi ms from one stall's end to the next one's start, the first that far into the session (default 1500-6000)"),
        .string("link-steps", "<Mbit@s,…>", "loop, --quic-sender: the bottleneck's rate steps over virtual time, e.g. 5@0,3@8,1.5@16,5@24 (Mbit/s from that second on, the last holding; --link-mbit's before the first; its buffer stays --link-buffer-ms at --link-mbit, in bytes). 0 is a blackout until the next non-zero entry (zeros in a row are one), as a --stall-ms stall: nothing gets through either way, nothing is lost; the seconds must rise"),
        .string("loss", "<pct>", "loop, --quic-sender: a lossy path, pct % (e.g. 1 or 0.5, at most 50) of packets lost at random past the bottleneck — Host → Viewer every packet that got through it, stream (control, video) and datagram alike, the stack finding and sending again a lost stream packet as rust/quic does (3 packets later, 9/8 RTT, or a PTO; the window doesn't shrink); Viewer → Host (--loss-dir) its ACKs (the next ACK through covers a lost one, or a PTO's probes) and control (a lost packet sent again an RTT after a later one got through, else a PTO on; what follows waits for it). Its own seeded draws each way: --drop's, --dup's and --reorder's don't move"),
        .string("burst-loss", "<pct>[@<len>]", "loop, --quic-sender: burst loss on the same packets as --loss (with both, a packet either loses is lost): a Gilbert chain (Gilbert–Elliott, nothing lost in Good, everything in Bad, a step a packet) losing pct % in the long run, in bursts of mean len packets (geometric; default 4), e.g. 3@4; its own seeded chain each way"),
        .choice("loss-dir", ["both", "down", "up"], "loop, --loss/--burst-loss: which way the path loses — both (default), down (Host → Viewer only) or up (Viewer → Host only)"),
        .int("uplink-mbit", "<n>", 1...10_000, "loop, --quic-sender: the Viewer → Host direction's own bottleneck, n Mbit/s (an LTE uplink; default none, that way unthrottled): ACKs (\(Uplink.ackBytesPerPacket) B a packet: rust/quic's ~64 B ACK every 2nd) and the Viewer's control share it, drop-tail (a dropped one handled as a lost one, as --loss's)"),
        .int("uplink-kbit", "<n>", 64...10_000_000, "loop, --quic-sender: --uplink-mbit in kbit/s"),
        .int("uplink-buffer-ms", "<n>", 1...60_000, "loop, --uplink-mbit/--uplink-kbit: the uplink bottleneck's buffer, as time at its rate (default --link-buffer-ms's)"),
        .span("uplink-latency", "<lo-hi>", "loop, --quic-sender: Viewer → Host one-way latency in ms, each packet's drawn lo-hi and kept in order (default --latency's midpoint, fixed; --latency stays the Host → Viewer way's)"),
        .int("pause-at", "<s>", 0...86_400, "loop: the Viewer's window hides at this second of the trace (PAUSE_HINT, §4.10), for --pause-s, then shows again"),
        .int("pause-s", "<n>", 1...86_400, "loop, --pause-at: how long the Viewer stays paused, virtual seconds (default 120)"),
        .int("repeat", "<n>", 1...100, "loop: play the trace n times over, end to end, as one longer session (default 1)"),
        .choice("video", ["mock", "vt", "av1", "hybrid", "av1-hevc", "hybrid-hevc"], "loop: video codec — pinned full-screen video, as the Host app runs it (default none; hybrid: the Metal/CPU hybrid AV1 encoder in libaom's place, research; hybrid-hevc: the shipping pair, Glass Act's AV1 with HEVC on a thin link)"),
        .int("hybrid-q", "<0-63>", 0...63, "loop experiment, --video hybrid: every frame at this quantizer (libaom's scale; qindex 4q), no rate control"),
        .string("hybrid-colour", "<c>", "loop experiment, --video hybrid: the BGRA → 4:2:0 conversion (bt709Full, the default: how VideoToolbox shows the encoder's streams; bt601Full, as its header says; bt601Video; bt709Video, libaom's)"),
        .int("hybrid-key-ms", "<ms>", 1...60_000, "loop experiment, --video hybrid: what a key frame may spend, as time at the aimed rate (default the controller's)"),
        .int("hybrid-key-link-ms", "<ms>", 1...60_000, "loop experiment, --video hybrid: what a key frame may spend as time at the link's cap (default the controller's)"),
        .int("hybrid-min-qindex", "<n>", 1...255, "loop experiment, --video hybrid: the rate controller's qindex floor (default the controller's)"),
        .bool("hybrid-fast-cdef", "loop experiment, --video hybrid: the encoder's fast (mostly-new) pictures keep CDEF (AV1HybridEncoder.NewPictureEffort.cdef)"),
        .bool("no-key-complexity", "loop experiment, --video hybrid: disable the per-picture key-frame complexity prior"),
        .int("frames", "<n>", 1...1_000_000, "loop: feed only the trace's first n frames"),
        .string("fault-decode", "<n,…>", "loop, real codecs: the Viewer's nth frames (from 1, over the session) reach its decoder corrupted, which fails and is rebuilt (deterministic)"),
        .string("fault-reset", "<n,…>", "loop, real codecs: the video stream fails once the Host has sent n frames (what's in flight is lost; the Viewer hears at once, the Host 20 ms later)"),
        .string("fault-dissolve", "<n,…>", "loop, real codecs: the Host's region dissolves once it has sent n frames (it re-forms as the screen changes)"),
        .bool("no-check-pictures", "loop, --video hybrid: no picture check with --fault-* (the encoder as the product runs it, without its reconstruction)"),
        .bool("fault-reset-untold", "loop: with --fault-reset, the Host is never told (the Viewer's sync requests recover the region in place)"),
        .bool("check-pictures", "loop, --video hybrid: check every frame the Viewer shows against the encoder's reconstruction (on with any --fault-*)"),
        .choice("decoder", ["vt", "aom", "own"], "loop, --video hybrid: the Viewer's AV1 decoder — vt (VideoToolbox, hardware), aom (libaom) or own (Glass Act's own, GlassActAV1Decode); default vt where this Mac decodes AV1 in hardware, else aom. With own, the picture check compares its own planes"),
        .int("score-every", "<n>", 0...1000, "loop, real codecs: score every nth submitted video frame's decoded picture (PSNR, SSIM; default 4; 0: none)"),
        .string("chroma", "<420|444>", "loop, --video hybrid: the stream's chroma, 420 (default) or 444 (the High profile, BT.709 full range; --decoder own, the default then: VideoToolbox decodes no 4:4:4)"),
        .int("score-rgb-every", "<n>", 1...10_000, "loop, real codecs: also score every nth submitted frame as shown, in colour: RGB PSNR, and SSIMULACRA2 (the ssimulacra2 binary on PATH, after the run; its PNGs in $TMPDIR)"),
        .bool("golden", "loop: exit non-zero unless settled with a byte-identical canvas"),
        .bool("av1-vbr", "loop experiment, --video av1: libaom VBR instead of CBR"),
        .bool("no-fresh-queue", "loop: before 'Link estimate from the viewer': the video gate cuts on the smoothed RTT's queue alone"),
        .int("max-qp", "<n>", 1...51, "loop experiment, real codecs: the frame-QP ceiling (HEVC scale; AV1 maps it) in place of the default 34"),
        .int("settle-s", "<n>", 1...3600, "loop: virtual seconds to settle after the last frame before giving up (default 60)"),
        .int("min-encoder-cap", "<kbit>", 100...100_000, "loop experiment, real codecs: the encoder's bitrate cap never goes under this (the send gate still decides what goes)"),
        .bool("no-link-reports", "loop: before 'Link estimate from the viewer': no RECEIVED reports, no capacity ceiling"),
        .int("av1-qmax", "<0-63>", 0...63, "loop experiment, --video av1: libaom's quantizer ceiling (default: HEVC's frame-QP floor mapped, 42)"),
        .int("av1-target-pct", "<n>", 10...100, "loop experiment, --video av1: aim at n % of the target and the link cap (default 40, as in the product)"),
        .bool("prefer-smoothness", "loop: the Viewer prefers smooth motion (QUALITY preference 2), as its Moving content setting sends it"),
        .bool("no-handoff", "loop experiment: video frames claim the whole region (no per-tile handoff)"),
        .bool("no-codec-upgrade", "loop experiment: a live region keeps its codec until it dissolves (before 26.11.3: no move up to AV1 once the link has room)"),
        .bool("timeline", "loop: print engine state once per virtual second (video coverage, handoffs, tiles, repaint debt)"),
        .int("handoff-ms", "<n>", 50...60_000, "loop experiment: how long a region tile must be still before it goes back to exact (default 1000)"),
        .int("limit-mbit", "<n>", 1...100_000, "cap the tile send rate at n Mbit/s (default: auto)"),
        .bool("encode-headroom", "measure real encode time so Auto is bounded by this machine's encode headroom"),
        .int("vp8l-effort", "<0-9>", 0...9, "libwebp lossless preset for tiles (default: tick-size policy)"),
        .int("keyframe-effort", "<0-9>", 0...9, "libwebp lossless preset for keyframe stripes (default 4)"),
        .bool("no-lzbitmap", "experiment: drop LZBITMAP from the encoder's best-of (Apple-only payload)"),
        .choice("bitmap-codec", ["brotli", "zlib", "lzfse"], "experiment (encode mode only): this codec in LZBITMAP's slot"),
        .bool("count-allocs", "encode mode only: count heap allocations inside encodeTick (scroll vs other ticks)"),
    ],
    notes: """
      modes:
        encode  feed the host engine with instant ACKs; report bytes/frame and encode timings
        loop    host engine -> seeded faults -> viewer engine over virtual time; verify canvas
      --video: mock = deterministic rig codec; vt = hardware HEVC. Real codecs vary in
               bytes but settle byte-exact.
      thin link (plane Wi-Fi):
        glassact-bench replay --trace t.scap --mode loop --video mock --link-mbit 2 --latency 75-100 --drop 1
      standard golden run:
        glassact-bench replay --trace t.scap --mode loop --drop 5 --dup 1 --reorder 10 --latency 20-80 --golden
      a lossy LTE path (QUIC model): 4 Mbit/s down, 1 Mbit/s up, 1 % random and 3 % burst loss:
        glassact-bench replay --trace t.scap --mode loop --video mock --quic-sender --link-mbit 4 \\
          --link-buffer-ms 250 --latency 40-75 --uplink-mbit 1 --uplink-latency 50-90 --loss 1 --burst-loss 3@4
      what each loss flag drops: --drop (--dup, --reorder) Host → Viewer datagrams only, both
        links; --loss / --burst-loss (--quic-sender) every packet past the bottleneck, streams
        too, and (--loss-dir) the Viewer's ACKs and control; a full bottleneck drops what doesn't
        fit (--link-buffer-ms; --uplink-buffer-ms the other way)
    """,
    validate: { opts in
        guard opts.string("mode") != "loop" else {
            if opts.has("count-allocs") {
                throw UsageError(message: "--count-allocs only applies to --mode encode", command: opts.command)
            }
            if opts.has("quic-sender") && !opts.has("link-mbit") && !opts.has("link-kbit") {
                throw UsageError(message: "--quic-sender needs --link-mbit (its bottleneck)", command: opts.command)
            }
            if opts.has("link-mbit") && opts.has("link-kbit") {
                throw UsageError(message: "--link-mbit or --link-kbit, not both", command: opts.command)
            }
            if let flag = quicSenderOnlyFlags.first(where: { opts.has($0) }), !opts.has("quic-sender") {
                throw UsageError(message: "--\(flag) only applies with --quic-sender", command: opts.command)
            }
            if opts.has("loss-dir") && !opts.has("loss") && !opts.has("burst-loss") {
                throw UsageError(message: "--loss-dir only applies with --loss or --burst-loss", command: opts.command)
            }
            if opts.has("uplink-mbit") && opts.has("uplink-kbit") {
                throw UsageError(message: "--uplink-mbit or --uplink-kbit, not both", command: opts.command)
            }
            if opts.has("uplink-buffer-ms") && !opts.has("uplink-mbit") && !opts.has("uplink-kbit") {
                throw UsageError(message: "--uplink-buffer-ms only applies with --uplink-mbit or --uplink-kbit", command: opts.command)
            }
            do {
                _ = try PathLoss.make(loss: opts.string("loss"), burst: opts.string("burst-loss"), direction: opts.string("loss-dir"))
            } catch {
                throw UsageError(message: String(describing: error), command: opts.command)
            }
            if let flag = ["quic-pace-burst-kb", "quic-pace-burst-adaptive"].first(where: { opts.has($0) }),
               !opts.has("quic-pacer") {
                throw UsageError(message: "--\(flag) only applies with --quic-pacer", command: opts.command)
            }
            if opts.has("stall-every-ms") && !opts.has("stall-ms") {
                throw UsageError(message: "--stall-every-ms only applies with --stall-ms", command: opts.command)
            }
            if let text = opts.string("link-steps") {
                let steps: LinkSteps
                do { steps = try LinkSteps(text, baseBytesPerSecond: 1_000_000) } catch {
                    throw UsageError(message: String(describing: error), command: opts.command)
                }
                if !steps.blackoutsUS.isEmpty && opts.has("stall-ms") {
                    throw UsageError(message: "--link-steps' blackouts (0) or --stall-ms, not both", command: opts.command)
                }
            }
            return
        }
        if let flag = loopOnlyFlags.first(where: { opts.has($0) }) {
            throw UsageError(message: "--\(flag) only applies to --mode loop", command: opts.command)
        }
    },
    run: cmdReplay
)

func cmdReplay(_ opts: Options) throws {
    let trace = opts.required("trace")
    let reader = try openTrace(trace)
    if opts.has("no-lzbitmap") { LZ4Codec.experimentDisableBitmap = true }
    switch opts.string("bitmap-codec") {
    case "brotli": LZ4Codec.experimentBitmapAlgorithmRaw = COMPRESSION_BROTLI.rawValue
    case "zlib": LZ4Codec.experimentBitmapAlgorithmRaw = COMPRESSION_ZLIB.rawValue
    case "lzfse": LZ4Codec.experimentBitmapAlgorithmRaw = COMPRESSION_LZFSE.rawValue
    default: break
    }
    switch opts.string("mode") ?? "encode" {
    case "loop": try cmdReplayLoop(reader, traceName: trace, opts: opts)
    default: try cmdReplayEncode(reader, traceName: trace, opts: opts)
    }
}
