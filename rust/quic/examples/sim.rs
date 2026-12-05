//! The seeded link (src/sim.rs) from the command line, for sweeps:
//!   sim <loss> <rate B/s> <count> <datagram wait µs> [seeds] [reno|rate] [cold|warm]
//! SIM_PACE=0 turns the stack's pacer off; SIM_BOTTLENECK=<B/s>,<buffer B> adds a bottleneck.
use glassact_quic::sim::{Cc, Config, run};

fn main() {
    let a: Vec<String> = std::env::args().collect();
    let cfg = Config {
        loss: a[1].parse().unwrap(),
        rate_bytes_s: a[2].parse().unwrap(),
        count: a[3].parse().unwrap(),
        dg_max_wait_us: a[4].parse().unwrap(),
        warm: a.get(7).map(String::as_str) == Some("warm"),
        cc: if a.get(6).map(String::as_str) == Some("rate") {
            Cc::DeliveryRate
        } else {
            Cc::NewReno
        },
        pace: std::env::var("SIM_PACE").map_or(true, |v| v != "0"),
        bottleneck: std::env::var("SIM_BOTTLENECK").ok().map(|v| {
            let (r, b) = v.split_once(',').expect("rate,buffer");
            (r.parse().unwrap(), b.parse().unwrap())
        }),
        ..Config::default()
    };
    let seeds: u64 = a.get(5).map_or(3, |s| s.parse().unwrap());
    for seed in 1..=seeds {
        let r = run(&Config { seed, ..cfg });
        println!(
            "{:?}{} loss {} rate {} wait {} seed {seed}: control median {:.1} p95 {:.1} ms; on time {}/{} ({:.1} %); dropped at send {}, lost {}; ptos {}; cwnd {} {}",
            cfg.cc,
            if cfg.pace { " paced" } else { "" },
            cfg.loss,
            cfg.rate_bytes_s,
            cfg.dg_max_wait_us,
            r.rtt_percentile(0.5).unwrap_or(0) as f64 / 1000.0,
            r.rtt_percentile(0.95).unwrap_or(0) as f64 / 1000.0,
            r.on_time,
            cfg.count,
            r.on_time as f64 * 100.0 / cfg.count as f64,
            r.host_round.datagrams_dropped_send,
            r.host_round.datagrams_lost,
            r.host_round.ptos,
            r.final_cwnd,
            r.cc_state
        );
    }
}
