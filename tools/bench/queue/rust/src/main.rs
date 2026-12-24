//! Matched offline queue command benchmark: Blood wire bridge vs Rust coordinator.
//!
//! Both modes execute the same deterministic operation sequence against the
//! real queue implementation of each side and print one JSON report line:
//!
//!   Blood side: the API v1 wire command path (`vc_wire_open`/`vc_wire_send`/
//!   `vc_wire_read` C ABI of the bridge cdylib built from probes/bridge),
//!   which dispatches through app.WireSession into vehicoule.Sessions.
//!
//!   Rust side: the public `vehicoule_core::PlaybackCoordinator` command path
//!   (mpsc commands into the actor that owns the crate-private PlaybackQueue),
//!   with a stub backend/gateway and an in-memory LibraryStore.
//!
//! Usage:
//!   queuebench blood --dylib PATH --size N [--moves K] [--cycles C]
//!   queuebench rust --size N [--moves K] [--cycles C]
//!
//! Exit codes: 0 = ok, 1 = operation or verification failure, 2 = usage.

use std::time::Duration;

use serde_json::{json, Value};

mod blood;
mod rust_side;
mod sequence;

fn main() {
    let args: Vec<String> = std::env::args().skip(1).collect();
    let code = match run(args) {
        Ok(()) => 0,
        Err(code) => code,
    };
    std::process::exit(code);
}

fn run(args: Vec<String>) -> Result<(), i32> {
    let mut mode = String::new();
    let mut dylib = String::new();
    let mut size: u64 = 0;
    let mut moves: u64 = 100;
    let mut cycles: u64 = 10;
    let mut i = 0;
    while i < args.len() {
        match args[i].as_str() {
            "blood" | "rust" => {
                mode = args[i].clone();
                i += 1;
            }
            "--dylib" => {
                dylib = args.get(i + 1).cloned().unwrap_or_default();
                i += 2;
            }
            "--size" => {
                size = args
                    .get(i + 1)
                    .and_then(|v| v.parse().ok())
                    .unwrap_or(0);
                i += 2;
            }
            "--moves" => {
                moves = args.get(i + 1).and_then(|v| v.parse().ok()).unwrap_or(100);
                i += 2;
            }
            "--cycles" => {
                cycles = args.get(i + 1).and_then(|v| v.parse().ok()).unwrap_or(10);
                i += 2;
            }
            other => {
                eprintln!("unknown argument: {other}");
                return Err(2);
            }
        }
    }
    if size == 0 || size > 1_000_000 {
        eprintln!("--size must be 1..=1000000");
        return Err(2);
    }
    let report = match mode.as_str() {
        "blood" => {
            if dylib.is_empty() {
                eprintln!("blood mode requires --dylib PATH");
                return Err(2);
            }
            let rt = tokio::runtime::Builder::new_current_thread()
                .enable_all()
                .build()
                .expect("runtime");
            rt.block_on(blood::run(&dylib, size, moves, cycles))
        }
        "rust" => {
            let rt = tokio::runtime::Builder::new_current_thread()
                .enable_all()
                .build()
                .expect("runtime");
            rt.block_on(rust_side::run(size, moves, cycles))
        }
        _ => {
            eprintln!("usage: queuebench blood --dylib PATH --size N | queuebench rust --size N");
            return Err(2);
        }
    };
    match report {
        Ok(line) => {
            println!("{line}");
            Ok(())
        }
        Err(message) => {
            eprintln!("queuebench failed: {message}");
            Err(1)
        }
    }
}

/// Nearest-rank percentile over sorted microsecond samples.
pub fn percentile(sorted: &[f64], p: f64) -> f64 {
    if sorted.is_empty() {
        return 0.0;
    }
    let rank = (p * sorted.len() as f64).ceil() as usize;
    sorted[rank.min(sorted.len()).saturating_sub(1)]
}

pub fn stats(samples: &[Duration], wall: Duration) -> Value {
    let mut us: Vec<f64> = samples.iter().map(|d| d.as_secs_f64() * 1e6).collect();
    us.sort_by(|a, b| a.partial_cmp(b).unwrap());
    let n = us.len();
    let mean = if n == 0 {
        0.0
    } else {
        us.iter().sum::<f64>() / n as f64
    };
    json!({
        "n": n,
        "wall_us": wall.as_secs_f64() * 1e6,
        "median_us": percentile(&us, 0.5),
        "p95_us": percentile(&us, 0.95),
        "min_us": us.first().copied().unwrap_or(0.0),
        "max_us": us.last().copied().unwrap_or(0.0),
        "mean_us": mean,
    })
}

/// FNV-1a 64-bit over the little-endian bytes of each track id, in order.
pub fn checksum(ids: &[u64]) -> String {
    let mut hash: u64 = 0xcbf29ce484222325;
    for id in ids {
        for byte in id.to_le_bytes() {
            hash ^= byte as u64;
            hash = hash.wrapping_mul(0x100000001b3);
        }
    }
    format!("{hash:016x}")
}
