#!/bin/bash
# bench-cellular-rig.sh — the cellular / WAN / LAN replay rig through the QUIC model (darko-display
# Waves 10–12), kept in the repo. Everything it makes goes under .build/bench-rig/ (git-ignored, and
# it survives a reboot, unlike the /tmp/darko-wave1 rig it replaces): release glassact-bench
# snapshots, the synthetic 4K traces, every run's full output and the summaries.
#
#   scripts/bench-cellular-rig.sh build          release glassact-bench, copied to bin/glassact-bench-<sha>
#                                                (-<diff md5> for a dirty tree); bin/glassact-bench links to it
#   scripts/bench-cellular-rig.sh traces         synth the 3840x2160 traces into traces/ (each once, seed 1)
#   scripts/bench-cellular-rig.sh run <name>     the matrix below into runs/<name>/, then its summary
#   scripts/bench-cellular-rig.sh summary <name> (re)write runs/<name>/summary.tsv and summary.md
#   scripts/bench-cellular-rig.sh rows           the rows, arms and traces, with their flags
#
# run's matrix (env; words are space-separated):
#   ROWS    rows (default: hotspot-quic cell-12m-5g cell-8m-5g derp-6m lte-4m lte-2m); a -quic suffix is optional
#   TRACES  traces (default: panel-4k typing-4k desk-4k flick-4k)
#   ARMS    arms (default: off on); see `rows`. <arm>@<tag> runs the arm on bin/glassact-bench-<tag>
#           (a `build` of another tree), interleaved with the rest: before and after under the same load
#   VIDEO   vt | mock | tiles, or several (default vt)
#   REPS    runs per cell, s<seed>.r<n> (default: s1.r1 s1.r2: VideoToolbox isn't deterministic)
#   JOBS    runs at a time (default 4; VideoToolbox rows move with the machine's load, so compare arms
#           run together, never across matrices)
#   BENCH   the glassact-bench to run (default bin/glassact-bench, the last `build`)
#   QUIC_EXTRA  added to every QUIC-model row (default: --quic-pacer --quic-pace-burst-kb 16, the stack's
#               pacer and Wave 7.1's 16 KB burst, as every Wave 9–11.5 entry ran)
#   EXTRA   added to every run (e.g. --timeline)
#
# Since Wave 11.6 (1d72e82) hostMotionScaleLadder and hostThinLinkMotionRelief are on by default, so an
# arm sets every toggle it names explicitly, whatever the binary's defaults (env beats UserDefaults).
# The rows and traces are BENCHMARKS.md's (Wave 1 "A cellular rig", Wave 3, Wave 10A, Wave 11, Wave
# 11.5 "The rig's torture rows"), flag for flag as bench-w115.sh ran them.
set -euo pipefail

PKG=$(cd "$(dirname "$0")/.." && pwd)
RIG=${RIG:-$PKG/.build/bench-rig}
QUIC_EXTRA=${QUIC_EXTRA:---quic-pacer --quic-pace-burst-kb 16}
EXTRA=${EXTRA:-}

# --- rows (--latency is one-way per datagram, lo-hi uniform: 17-20 is a 37 ms base RTT) ---
HOT="--link-mbit 15 --link-buffer-ms 70 --latency 17-20"
PS="--power-save 20-130"
QPS="--quic-sender --power-save-host 20-130 $QUIC_EXTRA"
LANQ="--latency 2-4 --link-mbit 1000 --link-buffer-ms 16 --quic-sender $QUIC_EXTRA"
STALLQ="--latency 4-40 --link-mbit 1000 --link-buffer-ms 16 --quic-sender $QUIC_EXTRA --power-save 10-120 --power-save-host 10-120 --stall-ms 400-1600 --stall-every-ms 800-3000"
CELLQ="--latency 40-75 --link-buffer-ms 250 --power-save 20-130 --quic-sender --power-save-host 20-130 $QUIC_EXTRA"
G5Q="--latency 35-55 --link-buffer-ms 200 --power-save 20-130 --quic-sender --power-save-host 20-130 $QUIC_EXTRA"
LTEQ="--link-buffer-ms 600 --latency 40-75 --power-save 20-130 --quic-sender --power-save-host 20-130 $QUIC_EXTRA --uplink-latency 50-100 --uplink-buffer-ms 600"
DERPQ="--link-mbit 6 --link-buffer-ms 300 --latency 72-78 --power-save 20-130 --quic-sender --power-save-host 20-130 $QUIC_EXTRA"
ALL_ROWS="lan-quic-ps lan-quic-stall hotspot-quic ethernet-quic cell-12m-5g cell-8m-5g g5-12m-loss1 g5-12m-burst3 derp-6m cell-4m cell-2m lte-4m lte-2m"

row_flags() { # row -> replay flags (the rows that only ever ran through the QUIC model may drop -quic)
    case "$1" in
        lan-quic-ps)    echo "$LANQ --power-save 10-120 --power-save-host 10-120" ;; # LAN, both radios dozing
        lan-quic-stall) echo "$STALLQ" ;;                             # Wave 3: a jittery LAN with Wi-Fi stalls
        hotspot-quic)   echo "$HOT $PS $QPS" ;;                       # 15 Mbit/s, 70 ms buffer, both radios dozing
        ethernet-quic)  echo "$HOT --quic-sender $QUIC_EXTRA" ;;      # the same without power save
        cell-12m-5g|cell-12m-5g-quic) echo "--link-mbit 12 $G5Q" ;;   # Wave 11: 5G, base RTT 70-110 ms
        cell-8m-5g|cell-8m-5g-quic)   echo "--link-mbit 8 $G5Q" ;;
        g5-12m-loss1)   echo "--link-mbit 12 $G5Q --loss 1" ;;        # Wave 11.5: 1 % random loss both ways
        g5-12m-burst3)  echo "--link-mbit 12 $G5Q --burst-loss 3@4" ;; # 3 % in Gilbert-Elliott bursts of mean 4
        derp-6m|derp-6m-quic) echo "$DERPQ" ;;                        # a relay-latency proxy, 150 ms RTT
        cell-4m|cell-4m-quic) echo "--link-mbit 4 $CELLQ" ;;          # Wave 10A
        cell-2m|cell-2m-quic) echo "--link-mbit 2 $CELLQ" ;;
        lte-4m|lte-4m-quic)   echo "--link-mbit 4 --uplink-kbit 1000 $LTEQ" ;; # Wave 11.5: LTE, 600 ms queue, thin uplink
        lte-2m|lte-2m-quic)   echo "--link-mbit 2 --uplink-kbit 500 $LTEQ" ;;
        *) echo "unknown row '$1' (scripts/bench-cellular-rig.sh rows)" >&2; return 1 ;;
    esac
}

# --- arms: each names every toggle it depends on ---
ARM_NAMES="off on C default"
arm_env() { # arm[@tag] -> VAR=value words
    case "${1%@*}" in
        off)     echo "GLASSACT_HOST_MOTION_SCALE_LADDER=0 GLASSACT_HOST_THIN_LINK_MOTION_RELIEF=0 GLASSACT_HOST_THIN_LINK_HOLD_VIDEO=0" ;;
        on|B)    echo "GLASSACT_HOST_MOTION_SCALE_LADDER=1 GLASSACT_HOST_THIN_LINK_MOTION_RELIEF=1 GLASSACT_HOST_THIN_LINK_HOLD_VIDEO=0" ;;
        C)       echo "GLASSACT_HOST_MOTION_SCALE_LADDER=1 GLASSACT_HOST_THIN_LINK_MOTION_RELIEF=1 GLASSACT_HOST_THIN_LINK_HOLD_VIDEO=1" ;;
        default) echo "" ;;  # the binary's defaults, whatever they are
        *) echo "unknown arm '$1' (off, on/B, C, default)" >&2; return 1 ;;
    esac
}
arm_desc() {
    local d=""
    case "${1%@*}" in
        off) d="stock, the toggles off: ladder 0, relief 0, hold-video 0 (pre-Wave 11.6 defaults)" ;;
        on|B) d="Wave 11.6 defaults, spelled out: ladder 1, relief 1, hold-video 0" ;;
        C) d="B + the thin-link held settle: ladder 1, relief 1, hold-video 1" ;;
        default) d="no toggle env: the binary's own defaults" ;;
    esac
    if [[ $1 == *@* ]]; then d="$d; on glassact-bench-${1#*@}"; fi
    echo "$d"
}
arm_bench() { # arm[@tag] -> the glassact-bench it runs on
    if [[ $1 == *@* ]]; then BENCH="$RIG/bin/glassact-bench-${1#*@}" bench_bin; else bench_bin; fi
}

# --- traces: name kind frames [synth flags] (3840x2160, seed 1) ---
TRACE_LIST="
typing-4k typing 450
desk-4k desk 41
panel-4k panel 900
spinner-4k spinner 275
video-4k video 900
flick-4k flick 406
flickpause1s-4k flick 271 --flick-pause-ms 1000
flickpause3s-4k flick 271 --flick-pause-ms 3000
"

bench_bin() {
    local b=${BENCH:-$RIG/bin/glassact-bench}
    [ -x "$b" ] || { echo "no glassact-bench at $b: run scripts/bench-cellular-rig.sh build" >&2; exit 1; }
    echo "$b"
}

cmd_build() {
    mkdir -p "$RIG/bin"
    (cd "$PKG" && PATH="$HOME/.cargo/bin:$PATH" swift build -c release --product glassact-bench 2>&1 | tail -3)
    local tag diff
    tag=$(git -C "$PKG" rev-parse --short HEAD)
    diff=$(git -C "$PKG" diff HEAD -- Sources Package.swift | md5 -q)
    [ -n "$(git -C "$PKG" status --porcelain --untracked-files=no -- Sources Package.swift)" ] && tag="$tag-${diff:0:8}"
    rm -f "$RIG/bin/glassact-bench-$tag"
    cp "$PKG/.build/release/glassact-bench" "$RIG/bin/glassact-bench-$tag"
    ln -sfn "glassact-bench-$tag" "$RIG/bin/glassact-bench"
    echo "bench: $RIG/bin/glassact-bench-$tag (md5 $(md5 -q "$RIG/bin/glassact-bench-$tag"))"
}

cmd_traces() {
    local bench name kind frames extra
    bench=$(bench_bin)
    mkdir -p "$RIG/traces"
    while read -r name kind frames extra; do
        [ -n "$name" ] || continue
        [ -s "$RIG/traces/$name.scap" ] && continue
        if [ -n "$extra" ] && ! "$bench" synth --help 2>&1 | grep -q -- "${extra%% *}"; then
            echo "skipping $name: this bench's synth has no ${extra%% *}"; continue
        fi
        echo "making $RIG/traces/$name.scap"
        # shellcheck disable=SC2086
        "$bench" synth --out "$RIG/traces/$name.scap" --width 3840 --height 2160 --frames "$frames" --seed 1 \
            --kind "$kind" $extra >/dev/null
    done <<< "$TRACE_LIST"
}

cmd_rows() {
    echo "rows (QUIC_EXTRA: $QUIC_EXTRA):"
    for r in $ALL_ROWS; do printf '  %-15s %s\n' "$r" "$(row_flags "$r")"; done
    echo "arms:"
    for a in $ARM_NAMES; do printf '  %-8s %-45s %s\n' "$a" "$(arm_env "$a")" "$(arm_desc "$a")"; done
    echo "traces (3840x2160, seed 1):"
    while read -r name kind frames extra; do
        if [ -n "$name" ]; then printf '  %-16s synth --kind %s --frames %s %s\n' "$name" "$kind" "$frames" "$extra"; fi
    done <<< "$TRACE_LIST"
}

# One run (xargs calls back with it): _one <out-dir> <name> <arm> <replay args...>
cmd_one() {
    local out=$1 name=$2 arm=$3 bench start rc
    shift 3
    bench=$(arm_bench "$arm")
    start=$(date +%s)
    {
        echo "# arm: $arm ($(arm_desc "$arm")) env: $(arm_env "$arm")"
        echo "# $bench replay $*"
        set +e
        # shellcheck disable=SC2046
        env $(arm_env "$arm") "$bench" replay "$@" 2>&1
        rc=$?
        set -e
        echo "# exit $rc"
        echo "# wall $(( $(date +%s) - start )) s"
    } > "$out/runs/$name.txt" 2>&1
    echo "done $name"
}

cmd_run() {
    local name=${1:?run <name>} bench out row trace arm video rep seed flags
    bench=$(bench_bin)
    out=$RIG/runs/$name
    mkdir -p "$out/runs"
    rm -f "$out"/runs/*.txt
    : > "$out/jobs.txt"
    for trace in ${TRACES:-panel-4k typing-4k desk-4k flick-4k}; do
        [ -s "$RIG/traces/$trace.scap" ] || { echo "no trace $trace: run scripts/bench-cellular-rig.sh traces" >&2; exit 1; }
        for row in ${ROWS:-hotspot-quic cell-12m-5g cell-8m-5g derp-6m lte-4m lte-2m}; do
            flags=$(row_flags "$row")
            for video in ${VIDEO:-vt}; do
                local va=""; [ "$video" != tiles ] && va="--video $video"
                for rep in ${REPS:-s1.r1 s1.r2}; do
                    seed=${rep#s}; seed=${seed%%.*}
                    # interleaved: a cell's arms run side by side, under the same load
                    for arm in ${ARMS:-off on}; do
                        arm_env "$arm" >/dev/null
                        arm_bench "$arm" >/dev/null
                        # (no trailing blank: BSD xargs -L joins such a line to the next)
                        echo "$row.$trace.$video.$arm.$rep $arm --trace $RIG/traces/$trace.scap --mode loop $flags --seed $seed $va $EXTRA" \
                            | sed 's/[[:space:]]*$//' >> "$out/jobs.txt"
                    done
                done
            done
        done
    done
    {
        echo "date: $(date '+%Y-%m-%d %H:%M:%S %Z')"
        echo "bench: $(cd "$(dirname "$bench")" && pwd -P)/$(basename "$(readlink "$bench" || echo "$bench")") (md5 $(md5 -q "$bench"))"
        echo "glassact: $(git -C "$PKG" rev-parse --short HEAD) ($(git -C "$PKG" status --porcelain --untracked-files=no | wc -l | tr -d ' ') changed paths)"
        echo "machine: $(sysctl -n machdep.cpu.brand_string), $(sysctl -n hw.ncpu) cores, macOS $(sw_vers -productVersion)"
        echo "load at start: $(sysctl -n vm.loadavg)"
        echo "runs: $(wc -l < "$out/jobs.txt" | tr -d ' '), ${JOBS:-4} at a time; QUIC_EXTRA: $QUIC_EXTRA; EXTRA: ${EXTRA:-(none)}"
        for arm in ${ARMS:-off on}; do echo "arm $arm: $(arm_desc "$arm") [$(arm_env "$arm")] (md5 $(md5 -q "$(arm_bench "$arm")"))"; done
    } > "$out/meta.txt"
    cat "$out/meta.txt"
    local t0; t0=$(date +%s)
    xargs -P "${JOBS:-4}" -L 1 "$0" _one "$out" < "$out/jobs.txt" | awk '{ n++; if (n % 10 == 0) print n " runs done" }'
    { echo "load at end: $(sysctl -n vm.loadavg)"; echo "all runs: $(( $(date +%s) - t0 )) s"; } | tee -a "$out/meta.txt"
    cmd_summary "$name"
}

cmd_summary() {
    local out=$RIG/runs/${1:?summary <name>}
    python3 -I - "$out" <<'PY'
import collections, glob, os, re, statistics, sys
out = sys.argv[1]
def num(pat, t, cast=float):
    m = re.search(pat, t)
    if not m or m.group(1) in ("-", "nan", "never"): return None
    return cast(m.group(1))
runs = []
for f in sorted(glob.glob(os.path.join(out, "runs", "*.txt"))):
    name = os.path.basename(f)[:-4]
    row, trace, video, arm, rep = name.split(".", 4)
    t = open(f, errors="replace").read()
    still = re.search(r"still periods in order \(ms to exact, - not within it\): (.*)", t)
    ms = re.search(r"motion scale: downs (\d+) ups (\d+)\s+rescales (\d+)\s+regions formed scaled (\d+)\s+at end (\d+) %\s+relief on (\d+)", t)
    thin = re.search(r"formed thin (\d+)", t)  # (Wave 12B; absent from older benches)
    runs.append(dict(
        name=name, row=row, trace=trace, video=video, arm=arm, rep=rep,
        exit=num(r"# exit (\d+)", t, int),
        frames=num(r"viewer applied (\d+)", t, int),
        shown=num(r"video frames: submitted \d+ · shown (\d+)", t, int),
        g2g50=num(r"glass-to-glass \(virtual, decode\) p50 (\d+) ms", t),
        g2g95=num(r"glass-to-glass \(virtual, decode\) p50 \d+ ms p95 (\d+) ms", t),
        psnr=num(r"PSNR ([\d.]+|nan) dB", t),
        ssim=num(r"SSIM ([\d.]+|nan) ", t),
        exact_last=num(r"after the last frame (\d+) ms", t),
        coverage=num(r"video coverage: ([\d.]+)% of screen-time on video", t),
        forms=num(r"video: regions formed (\d+)", t, int),
        still_exact=(re.search(r"time to exact: (\d+/\d+) still periods exact", t) or [None, None])[1],
        still_p50=num(r"still periods exact\s+p50 (\d+) ms", t),
        still_max=num(r"still periods exact\s+p50 \S+(?: ms)?\s+max (\d+) ms", t),
        settle_worst=num(r"settle \(motion stops → exact\):.*worst exact (\d+) ms", t),
        downs=int(ms.group(1)) if ms else None, ups=int(ms.group(2)) if ms else None,
        rescales=int(ms.group(3)) if ms else None, scaled_forms=int(ms.group(4)) if ms else None,
        scale_end=int(ms.group(5)) if ms else None, relief_on=int(ms.group(6)) if ms else None,
        thin_forms=int(thin.group(1)) if thin else None,
        sync_bytes=(re.search(r"video sync frames (\S+ \S+)", t) or [None, None])[1],
        still=still.group(1).strip() if still else "",
        wall=num(r"# wall (\d+) s", t, int),
    ))
cols = ["name", "row", "trace", "video", "arm", "rep", "exit", "frames", "shown", "g2g50", "g2g95", "psnr", "ssim",
        "exact_last", "coverage", "forms", "still_exact", "still_p50", "still_max", "settle_worst", "downs", "ups", "rescales",
        "scaled_forms", "scale_end", "relief_on", "thin_forms", "sync_bytes", "still", "wall"]
with open(os.path.join(out, "summary.tsv"), "w") as f:
    f.write("\t".join(cols) + "\n")
    for r in runs: f.write("\t".join("" if r[c] is None else str(r[c]) for c in cols) + "\n")
def med(rs, k):
    v = [r[k] for r in rs if r[k] is not None]
    if not v: return "-"
    m = statistics.median(v)
    return f"{m:.0f}" if k not in ("psnr", "coverage") else f"{m:.1f}" if k == "coverage" else f"{m:.2f}"
def each(rs, k): return " · ".join("-" if r[k] is None else str(r[k]) for r in rs)
groups = collections.OrderedDict()
for r in runs: groups.setdefault((r["row"], r["trace"], r["video"], r["arm"]), []).append(r)
lines = [open(os.path.join(out, "meta.txt")).read().rstrip() if os.path.exists(os.path.join(out, "meta.txt")) else "",
         "", "Medians across a cell's runs (each run's value after · where it matters). frames: the Viewer's video",
         "frames applied; g2g: the VT score's glass-to-glass (virtual); exact after last: the canvas exact after the",
         "last frame; on video: the share of screen-time the Viewer showed video (soft) rather than exact tiles;",
         "still: time to exact of each still period in order (ms, - not within it), run by run.", "",
         "| row | trace | video | arm | n | frames | g2g p50 / p95 (ms) | exact after last (ms) | on video (%) | still periods exact (p50 / max ms) | PSNR (dB) | downs / ups | formed thin | scale at end | still periods, by run |",
         "|---|---|---|---|---|---|---|---|---|---|---|---|---|---|---|"]
for (row, trace, video, arm), rs in sorted(groups.items()):
    bad = [r["name"] for r in rs if r["exit"] != 0]
    lines.append(f"| {row} | {trace} | {video} | {arm} | {len(rs)}{' (' + str(len(bad)) + ' failed)' if bad else ''} "
                 f"| {med(rs, 'frames')} ({each(rs, 'frames')}) | {med(rs, 'g2g50')} / {med(rs, 'g2g95')} "
                 f"| {med(rs, 'exact_last')} ({each(rs, 'exact_last')}) | {med(rs, 'coverage')} | {each(rs, 'still_exact')} ({med(rs, 'still_p50')} / {med(rs, 'still_max')}) "
                 f"| {med(rs, 'psnr')} | {each(rs, 'downs')} / {each(rs, 'ups')} | {each(rs, 'thin_forms')} | {each(rs, 'scale_end')} % "
                 f"| {' ‖ '.join(r['still'] or '-' for r in rs)} |")
open(os.path.join(out, "summary.md"), "w").write("\n".join(lines) + "\n")
print(f"summary: {out}/summary.md ({len(runs)} runs, {sum(1 for r in runs if r['exit'] != 0)} failed)")
PY
}

case "${1:-}" in
    build)   cmd_build ;;
    traces)  cmd_traces ;;
    run)     shift; cmd_run "$@" ;;
    summary) shift; cmd_summary "$@" ;;
    rows)    cmd_rows ;;
    _one)    shift; cmd_one "$@" ;;
    *)       sed -n 2,28p "$0"; exit 2 ;;
esac
