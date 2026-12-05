//! The measured cellular path (src/sim.rs `run_wan`) from the command line, for sweeps:
//!   wan [pace|nopace] [seeds] [from_ms] [key=value ...]
//! keys: scenario=lan (start from `WanConfig::jittery_lan`, the Wi-Fi LAN; first), dur_ms, rtt_ms,
//! bw (B/s), buf (B), wifi (B/s), doze (0|1, or awake_min,awake_max,doze_min,doze_max ms: the
//! Host's power save), vdoze (the same on the Viewer's side, 0 for none), train_us (spacing of ACKs
//! released at a wake), stalls=gap_min,gap_max,len_min,len_max ms (long stalls either way; 0 for
//! none), ceil=from_ms:B/s,... (the Host's pacing ceiling over time, 0 for none), ceil_stall=B/s,hold_ms
//! (the ceiling after each stall), loss=fraction (random loss Host → Viewer), bursts=gap_min,gap_max,len_min,len_max ms
//! (interference: everything Host → Viewer lost for U(len) every U(gap)), series=ms (print the Host's path every ms), frame_min,
//! frame_max, frame_ms, dg_batch, dg_ms, app_rate, app_burst, late_us, profile (stall: 1.5 s at
//! 8 s; step: half rate 6–12 s; both), var=lo,hi,epoch_min_ms,epoch_max_ms (cellular rate
//! variability, % of the mean), route=at_ms,rtt_ms (a route change), turn (n: one contended packet
//! in n leads with a datagram; 0: video first), preflush (0|1: the application pumps before each
//! flush), audio=control|realtime|normal (an audio lane at that priority), dtx (0: sound
//! throughout), bulk=start_ms,bytes[,1: opened before video], rr (0|1: normal streams take turns)
use glassact_quic::sim::{WanConfig, run_wan};

const STALL: &[(u64, u64)] = &[(8_000_000, 0), (9_500_000, 1_875_000)];
const STEP: &[(u64, u64)] = &[(6_000_000, 937_500), (12_000_000, 1_875_000)];
const BOTH: &[(u64, u64)] = &[
    (6_000_000, 937_500),
    (8_000_000, 0),
    (9_500_000, 937_500),
    (12_000_000, 1_875_000),
];

fn nums(v: &str) -> Vec<u64> {
    v.split(',').map(|x| x.parse().unwrap()).collect()
}

/// `a,b,c,d` ms as ((a, b), (c, d)) µs; `0` as none.
fn ranges(v: &str) -> Option<((u64, u64), (u64, u64))> {
    let f = nums(v);
    (f.len() == 4).then(|| ((f[0] * 1000, f[1] * 1000), (f[2] * 1000, f[3] * 1000)))
}

fn main() {
    let a: Vec<String> = std::env::args().collect();
    let base = if a.iter().skip(4).any(|kv| kv == "scenario=lan") {
        WanConfig::jittery_lan()
    } else {
        WanConfig::default()
    };
    let mut cfg = WanConfig {
        pace: a.get(1).map(String::as_str) != Some("nopace"),
        from_us: a.get(3).map_or(0, |s| s.parse::<u64>().unwrap() * 1000),
        ..base
    };
    for kv in a.iter().skip(4) {
        let (k, v) = kv.split_once('=').expect("key=value");
        match k {
            "scenario" => continue,
            "profile" => {
                cfg.profile = match v {
                    "stall" => STALL,
                    "step" => STEP,
                    "both" => BOTH,
                    _ => panic!("profile {v}"),
                };
                continue;
            }
            "route" => {
                let f = nums(v);
                cfg.route_change = Some((f[0] * 1000, f[1] * 500));
                continue;
            }
            "audio" => {
                cfg.audio = match v {
                    "control" => Some(glassact_quic::conn::StreamPriority::Control),
                    "realtime" => Some(glassact_quic::conn::StreamPriority::RealTime),
                    "normal" => Some(glassact_quic::conn::StreamPriority::Normal),
                    _ => None,
                };
                continue;
            }
            "bulk" => {
                let f = nums(v);
                cfg.bulk = (f.len() >= 2).then(|| (f[0] * 1000, f[1] as usize));
                cfg.bulk_first = f.get(2) == Some(&1);
                continue;
            }
            "var" => {
                let f = nums(v);
                cfg.variability = Some(((f[2] * 1000, f[3] * 1000), (f[0], f[1])));
                continue;
            }
            "doze" if v.contains(',') => {
                cfg.doze = ranges(v);
                continue;
            }
            "vdoze" => {
                cfg.viewer_doze = ranges(v);
                continue;
            }
            "stalls" => {
                cfg.stalls = ranges(v);
                continue;
            }
            "ceil" => {
                let steps: Vec<(u64, u64)> = v
                    .split(',')
                    .filter(|s| !s.is_empty() && *s != "0")
                    .map(|s| {
                        let (t, r) = s.split_once(':').expect("from_ms:B/s");
                        (t.parse::<u64>().unwrap() * 1000, r.parse().unwrap())
                    })
                    .collect();
                cfg.ceiling = Box::leak(steps.into_boxed_slice());
                continue;
            }
            "bursts" => {
                cfg.loss_bursts = ranges(v);
                continue;
            }
            "loss" => {
                cfg.random_loss = v.parse().unwrap();
                continue;
            }
            "ceil_stall" => {
                let f = nums(v);
                cfg.stall_ceiling = (f.len() == 2).then(|| (f[0], f[1] * 1000));
                continue;
            }
            _ => {}
        }
        let n: u64 = v.parse().unwrap();
        match k {
            "dur_ms" => cfg.duration_us = n * 1000,
            "rtt_ms" => cfg.one_way_us = n * 500,
            "bw" => cfg.bottleneck.0 = n,
            "buf" => cfg.bottleneck.1 = n,
            "wifi" => cfg.wifi_bytes_s = n,
            "doze" => {
                if n == 0 {
                    cfg.doze = None
                }
            }
            "train_us" => cfg.train_gap_us = n,
            "series" => cfg.series_us = n * 1000,
            "frame_min" => cfg.frame_bytes.0 = n,
            "frame_max" => cfg.frame_bytes.1 = n,
            "frame_ms" => cfg.frame_us = n * 1000,
            "dg_batch" => cfg.dg_batch = n as usize,
            "dg_ms" => cfg.dg_us = n * 1000,
            "app_rate" => cfg.app_pace.0 = n,
            "app_burst" => cfg.app_pace.1 = n,
            "late_us" => cfg.timer_late_us = n,
            "turn" => cfg.datagram_turn = n as u8,
            "preflush" => cfg.pre_flush_pump = n != 0,
            "rr" => cfg.round_robin = n != 0,
            "dtx" => {
                if n == 0 {
                    cfg.audio_dtx = None
                }
            }
            _ => panic!("unknown key {k}"),
        }
    }
    let seeds: u64 = a.get(2).map_or(3, |s| s.parse().unwrap());
    for seed in 1..=seeds {
        let r = run_wan(&WanConfig { seed, ..cfg });
        println!(
            "{} seed {seed}: {}",
            if cfg.pace { "pace" } else { "nopace" },
            r.summary()
        );
        if cfg.bulk.is_some() || cfg.stalls.is_some() || cfg.random_loss > 0.0 {
            println!(
                "  goodput with bulk {} kB/s; {} long stalls; {} random drops",
                r.total_goodput() / 1000,
                r.stalls,
                r.random_drops
            );
        }
        for p in &r.series {
            println!(
                "  t {:6.2} s  bw {:6.2} MB/s  cwnd {:5} KB  inflight {:5} KB  srtt {:4} ms  min {:4.1} ms  \
                 pace {:6.2} MB/s  ceil {:5.2}  goodput {:6.2} MB/s  drops {}",
                p.t_us as f64 / 1e6,
                p.bw as f64 / 1e6,
                p.cwnd / 1000,
                p.in_flight / 1000,
                p.srtt_us / 1000,
                p.min_rtt_us as f64 / 1000.0,
                p.pacing_rate as f64 / 1e6,
                p.ceiling as f64 / 1e6,
                p.goodput as f64 / 1e6,
                p.drops
            );
        }
    }
}
