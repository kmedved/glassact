//! The measured cellular path (src/sim.rs `run_wan`) from the command line, for sweeps:
//!   wan [pace|nopace] [seeds] [from_ms] [key=value ...]
//! keys: dur_ms, rtt_ms, bw (B/s), buf (B), wifi (B/s), doze (0|1), frame_min, frame_max, frame_ms,
//! dg_batch, dg_ms, app_rate, app_burst, late_us, profile (stall: 1.5 s at 8 s; step: half rate
//! 6–12 s; both), var=lo,hi,epoch_min_ms,epoch_max_ms (cellular rate variability, % of the mean),
//! route=at_ms,rtt_ms (a route change), turn (n: one contended packet in n leads with a datagram; 0: video first),
//! preflush (0|1: the application pumps before each flush), audio=control|realtime|normal (an
//! audio lane at that priority), dtx (0: sound throughout), bulk=start_ms,bytes[,1: opened before
//! video], rr (0|1: normal streams take turns)
use glassact_quic::sim::{WanConfig, run_wan};

const STALL: &[(u64, u64)] = &[(8_000_000, 0), (9_500_000, 1_875_000)];
const STEP: &[(u64, u64)] = &[(6_000_000, 937_500), (12_000_000, 1_875_000)];
const BOTH: &[(u64, u64)] = &[
    (6_000_000, 937_500),
    (8_000_000, 0),
    (9_500_000, 937_500),
    (12_000_000, 1_875_000),
];

fn main() {
    let a: Vec<String> = std::env::args().collect();
    let mut cfg = WanConfig {
        pace: a.get(1).map(String::as_str) != Some("nopace"),
        from_us: a.get(3).map_or(0, |s| s.parse::<u64>().unwrap() * 1000),
        ..WanConfig::default()
    };
    for kv in a.iter().skip(4) {
        let (k, v) = kv.split_once('=').expect("key=value");
        if k == "profile" {
            cfg.profile = match v {
                "stall" => STALL,
                "step" => STEP,
                "both" => BOTH,
                _ => panic!("profile {v}"),
            };
            continue;
        }
        if k == "route" {
            let f: Vec<u64> = v.split(',').map(|x| x.parse().unwrap()).collect();
            cfg.route_change = Some((f[0] * 1000, f[1] * 500));
            continue;
        }
        if k == "audio" {
            cfg.audio = match v {
                "control" => Some(glassact_quic::conn::StreamPriority::Control),
                "realtime" => Some(glassact_quic::conn::StreamPriority::RealTime),
                "normal" => Some(glassact_quic::conn::StreamPriority::Normal),
                _ => None,
            };
            continue;
        }
        if k == "bulk" {
            let f: Vec<u64> = v.split(',').map(|x| x.parse().unwrap()).collect();
            cfg.bulk = Some((f[0] * 1000, f[1] as usize));
            cfg.bulk_first = f.get(2) == Some(&1);
            continue;
        }
        if k == "var" {
            let f: Vec<u64> = v.split(',').map(|x| x.parse().unwrap()).collect();
            cfg.variability = Some(((f[2] * 1000, f[3] * 1000), (f[0], f[1])));
            continue;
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
    }
}
