//! The deterministic operation sequence both sides execute, plus verification.
//!
//! Sequence (identical on both sides):
//!   1. build  : enqueue track ids 1..=N one command at a time.
//!   2. remove  : remove the entries at positions 0, 3, 6, ... of the built order.
//!   3. move    : move the first K remaining entries to the end, one at a time
//!                (K = min(--moves, remaining - 1)).
//!   4. shuffle : C cycles of shuffle on then off (order must be restored).
//!   5. repeat  : C cycles of repeat all then off.
//!   6. read    : read the full queue order and verify it exactly against the
//!                locally mirrored expected order; report count + FNV-1a checksum.
//!
//! The local mirror is the ground truth: the server read-back must match it
//! exactly, so any semantic divergence between the two implementations fails
//! loudly instead of silently producing incomparable numbers.

use std::time::{Duration, Instant};

use serde_json::{json, Value};

use crate::{checksum, stats};

/// One queue command path. Entry identities are the side's own occurrence ids
/// (Blood entry serials, Rust entry ids); track ids are the shared u64 ids.
#[allow(async_fn_in_trait)]
pub trait QueueBackend {
    async fn enqueue(&mut self, track_id: u64) -> Result<(u64, Duration), String>;
    async fn remove(&mut self, entry: u64) -> Result<Duration, String>;
    async fn move_to_end(&mut self, entry: u64) -> Result<Duration, String>;
    async fn set_shuffle(&mut self, on: bool) -> Result<Duration, String>;
    async fn set_repeat_all(&mut self) -> Result<Duration, String>;
    async fn set_repeat_off(&mut self) -> Result<Duration, String>;
    /// Full queue order as track ids, plus per-read-command latencies.
    async fn read_order(&mut self) -> Result<(Vec<u64>, Vec<Duration>, Duration), String>;
}

pub struct PhaseStats {
    pub build: Value,
    pub remove: Value,
    pub move_: Value,
    pub shuffle_on: Value,
    pub shuffle_off: Value,
    pub repeat_all: Value,
    pub repeat_off: Value,
    pub read: Value,
}

pub struct SequenceResult {
    pub phases: PhaseStats,
    pub count: usize,
    pub checksum: String,
    pub verify: String,
}

pub async fn run_sequence<B: QueueBackend>(
    backend: &mut B,
    size: u64,
    moves: u64,
    cycles: u64,
) -> Result<SequenceResult, String> {
    // Local mirror of the queue: (entry identity, track id) in order.
    let mut order: Vec<(u64, u64)> = Vec::new();

    // 1. build
    let mut samples: Vec<Duration> = Vec::new();
    let wall_start = Instant::now();
    for track_id in 1..=size {
        let (entry, elapsed) = backend.enqueue(track_id).await?;
        samples.push(elapsed);
        order.push((entry, track_id));
    }
    let build = stats(&samples, wall_start.elapsed());

    // 2. remove every third position (0-based) of the built order
    let targets: Vec<u64> = order
        .iter()
        .step_by(3)
        .map(|(entry, _)| *entry)
        .collect();
    let mut samples = Vec::new();
    let wall_start = Instant::now();
    for entry in &targets {
        samples.push(backend.remove(*entry).await?);
        order.retain(|(e, _)| e != entry);
    }
    let remove = stats(&samples, wall_start.elapsed());

    // 3. move the first K remaining entries to the end, one at a time
    let k = moves.min(order.len().saturating_sub(1) as u64);
    let mut samples = Vec::new();
    let wall_start = Instant::now();
    for _ in 0..k {
        let entry = order[0].0;
        samples.push(backend.move_to_end(entry).await?);
        let front = order.remove(0);
        order.push(front);
    }
    let move_ = stats(&samples, wall_start.elapsed());

    // 4. shuffle on/off cycles (order must be restored exactly)
    let mut on_samples = Vec::new();
    let mut off_samples = Vec::new();
    let mut on_wall = Duration::ZERO;
    let mut off_wall = Duration::ZERO;
    for _ in 0..cycles {
        let start = Instant::now();
        on_samples.push(backend.set_shuffle(true).await?);
        on_wall += start.elapsed();
        let start = Instant::now();
        off_samples.push(backend.set_shuffle(false).await?);
        off_wall += start.elapsed();
    }
    let shuffle_on = stats(&on_samples, on_wall);
    let shuffle_off = stats(&off_samples, off_wall);

    // 5. repeat all/off cycles
    let mut all_samples = Vec::new();
    let mut off_samples = Vec::new();
    let mut all_wall = Duration::ZERO;
    let mut off_wall = Duration::ZERO;
    for _ in 0..cycles {
        let start = Instant::now();
        all_samples.push(backend.set_repeat_all().await?);
        all_wall += start.elapsed();
        let start = Instant::now();
        off_samples.push(backend.set_repeat_off().await?);
        off_wall += start.elapsed();
    }
    let repeat_all = stats(&all_samples, all_wall);
    let repeat_off = stats(&off_samples, off_wall);

    // 6. read the full order and verify against the local mirror
    let (ids, read_samples, read_wall) = backend.read_order().await?;
    let read = stats(&read_samples, read_wall);
    let expected: Vec<u64> = order.iter().map(|(_, track)| *track).collect();
    let verify = if ids == expected {
        "ok".to_string()
    } else {
        let at = ids
            .iter()
            .zip(expected.iter())
            .position(|(a, b)| a != b)
            .map(|i| format!("first mismatch at index {i}: got {:?} want {:?}", ids.get(i), expected.get(i)))
            .unwrap_or_else(|| format!("length mismatch: got {} want {}", ids.len(), expected.len()));
        format!("mismatch: {at}")
    };

    Ok(SequenceResult {
        phases: PhaseStats {
            build,
            remove,
            move_,
            shuffle_on,
            shuffle_off,
            repeat_all,
            repeat_off,
            read,
        },
        count: ids.len(),
        checksum: checksum(&ids),
        verify,
    })
}

pub fn report_json(side: &str, size: u64, result: &SequenceResult) -> String {
    let phases = &result.phases;
    json!({
        "side": side,
        "size": size,
        "phases": {
            "build": phases.build,
            "remove": phases.remove,
            "move": phases.move_,
            "shuffle_on": phases.shuffle_on,
            "shuffle_off": phases.shuffle_off,
            "repeat_all": phases.repeat_all,
            "repeat_off": phases.repeat_off,
            "read": phases.read,
        },
        "read": {
            "count": result.count,
            "checksum": result.checksum,
            "verify": result.verify,
        },
    })
    .to_string()
}
