# Queue, shuffle, repeat and session identity audit

Baselines: `vehicoule/` @ fdbb082 (Rust + Dart reference), `vehicoule-blood/` @ a56abb7 (target), `vehicoule-plugins/` @ 5e7bdd4 (contract). Paths are repo-relative, prefixed by checkout. Evidence is source and test inspection only; nothing was executed. The Dart client is a thin Pigeon bridge (`vehicoule/apps/flutter/pigeons/playback.dart`: `QueueEntry.entryId`, `Player.loadId`, `QueueCommand`) over the Rust core, so queue semantics are audited in Rust and Blood.

## Observed behavior

| Aspect | Rust reference (`vehicoule/`) | Blood (`vehicoule-blood/`) |
| --- | --- | --- |
| Entry identity | Stable `entry_id: u64` per slot (`crates/vehicoule-core/src/playback/queue.rs:20`); duplicates distinct (test `duplicate_media_items_receive_distinct_stable_entry_ids`) | `Entry { session, serial }` (`core/sessions.blood:5`); per-occurrence, duplicates distinct (pinned in `core/queue_tests.blood`) |
| Shuffle | Fisher-Yates on OS entropy (`Uuid::new_v4`), current anchored at 0, reversible via `unshuffled_order` (`queue.rs:323` `toggle_shuffle`) | Seeded Fisher-Yates, caller-supplied `seed`, selected anchored at 0, reversible via `original` (`core/sessions.blood:221` `Queue.shuffle`); determinism pinned in `core/queue_tests.blood` |
| Edits while shuffled | Adds/removals update both orders; moves hit effective order only (`queue.rs:209-313`) | Same split, pinned (`core/queue_tests.blood` "moves while shuffled…", "appends and removals…") |
| Repeat | `RepeatMode::{Off,All,One}` (`crates/vehicoule-core/src/model.rs:318`); wrap on All in `next_index` (`queue.rs:380`); One reloads same index at Ended (`coordinator.rs:1471`) | `Repeat::{Off,One,All}` (`core/sessions.blood:164`); `Queue.next` (`core/sessions.blood:205`); fresh `Load` per advance, pinned in `core/queue_tests.blood` "repeat wraps…" |
| Selection fencing | Commands gated on `expected_media_id` + `expected_load_id` (`coordinator.rs:1067` `matches_selection`) | Full `Load { session, serial }` equality (`core/sessions.blood:124` `playing_for`; `app/transport.blood:46,54,68`) — occurrence-strong |
| Remove current | Auto-advances: `RemoveOutcome::CurrentRemovedLoadNext` → `switch_track` (`queue.rs:238`, `coordinator.rs:1280`) | Stops, clears selection and progress, no auto-advance (`core/sessions.blood:260`); pinned in `core/queue_tests.blood`, `app/transport_tests.blood` |
| Manual navigation | `Next`/`Previous`/`JumpTo`/`JumpToEntry`, >3 s previous-restart heuristic (`coordinator.rs:903`) | Absent: advancement only via `ended` (`app/transport.blood:54`) |
| Seek fencing | `seek_gen` + `SeekCheckpoint`; `SeekRejected` clears only the matching checkpoint (`coordinator.rs:1134`) | `Seek { load, target_ms, serial }`, latest-wins, rejection keeps confirmed sample (`app/transport.blood:68-89`); pinned in `app/backend_tests.blood:74,94` |
| Persistence | `SessionQueue` JSON in SQLite row id=1; position compare-and-swap (`crates/vehicoule-core/src/db.rs:737,767,780`) | `SessionData` v1 JSON, `deny_unknown_fields` (`core/sessions.blood:287`); single-row `vehicoule_state` (`storage/checkpoint.blood:30,39`) |
| In-process lifecycle | Coordinator actor owns queue; `restore_session` re-mints from the stored row (`coordinator.rs:706`) | `checkpoint`/`restore` keep the session ID and serials, retire live loads via `active = .None` (`core/sessions.blood:64,69`); pre-checkpoint `Load`s rejected, pinned in `core/queue_tests.blood` "checkpoint preserves…" |

## Verified gaps (code inspection)

1. **Entry-serial exhaustion breaks persistence, then crashes.** `Queue.append` uses checked `+= 1` (`core/sessions.blood:180`; Blood traps on overflow in every build mode, `@overflow(wrap)` is opt-in). Appending at `serial == MAX-1` mints entry `MAX` without trapping; the `encode` output then fails `decode` (`last_entry == MAX` rejected, `core/sessions.blood:337`), breaking the round-trip pinned in `core/session_storage_tests.blood`. `storage.checkpoint.save` pre-validates via `parse_state` before opening the database (`storage/checkpoint.blood:42-43`), so it fails with `Corrupt` and keeps the previous checkpoint — the live session can no longer be persisted. One further append (MAX → MAX+1) traps the process. No boundary test exists in `core/session_invalid_tests.blood`.
2. **Load and seek serials are unchecked.** `Sessions.start` (`core/sessions.blood:106`) and `Application.seek` (`app/transport.blood:71`) use the same checked `+= 1`: trap at MAX. The load serial is not persisted (`SessionData` has no field), so it restarts at 0 on every `decode`.
3. **Session-ID freshness is delegated to the caller.** `Sessions.decode(data, session)` (`core/sessions.blood:335`) and `storage.checkpoint.load(path, session)` (`storage/checkpoint.blood:30`) mint identities from a caller-supplied `u64`; the doc comment demands "a fresh session ID" but nothing generates one (the probe passes constants: `probes/storage/main.blood:19`, `probes/storage/domain.blood:11`). Reusing an ID across a restart aliases pre-restart `Load`s because load serials restart at 0 (gap 2): a delayed `position`/`ended` from the old host is accepted, since `playing_for` compares only `Load` equality.
4. **Manual navigation missing.** No next/previous/jump API exists in `core/sessions.blood` or `app/transport.blood`; the Rust reference has them with selection fencing.

## Suspected risks (not executed)

- Rust `alloc_entry_id` (`vehicoule/crates/vehicoule-core/src/playback/queue.rs:176`) wraps, skips 0, never checks collisions; `restore` (`queue.rs:47`) trusts persisted `next_entry_id`, so a corrupt `MAX` yields ID 1, colliding with a live entry. Needs ~2^64 allocations or hostile state.
- Rust `SetQueueForSelection` gates on `media_id`, not occurrence (`coordinator.rs:1067`): with duplicated recordings a selection can land on the wrong occurrence. Blood's `Entry` gating is stricter; do not copy the Rust granularity.
- Blood's shuffle seed is caller-supplied (`core/sessions.blood:214`); a host passing a constant seed makes shuffle reproducible across runs (the probes do this).
- Rust `load_gen`/`seek_gen`/`revision` all use `wrapping_add` (`coordinator.rs:1525,1134`; `queue.rs:117`): equality fencing can alias after wrap. Same class as gap 1, practically unreachable.

## Desired corrections

| # | Correction | Owning layer | Deterministic acceptance (including errors) |
| --- | --- | --- | --- |
| 1 | Defined entry-serial exhaustion: typed failure at the limit instead of trap or minting `MAX` | `core/sessions.blood` (`Queue.append`, `Sessions.enqueue`), ripple to `app/transport.blood` | Fixture `SessionData` with `last_entry = MAX-1`, one track: decode OK; `enqueue` fails typed, order unchanged; `encode`→`decode` round-trip still OK. Fixture `last_entry = MAX`: decode fails `InvalidSession` (add to `core/session_invalid_tests.blood`) |
| 2 | Same policy for load serial and seek serial | `core/sessions.blood:106`, `app/transport.blood:71` | Seam at `serial = MAX-1`: next start/seek fails typed; active load and pending seek unchanged; no trap |
| 3 | Mint a fresh session ID per process start at the host boundary; core keeps the parameter | Host adapter calling `storage.checkpoint.load` (`storage/checkpoint.blood:30`) | Restore twice with distinct IDs: pre-restart `Load` gets `Ignored`/`false` from `position`/`ended` (extends `core/session_invalid_tests.blood` "decode expires old session identities"); document that equal IDs do not expire |
| 4 | Manual next/previous/jump with `Load`-fenced commands | `app/transport.blood` + `core/sessions.blood` | Repeat Off at last entry: next stops and retires the load (later `ended` is `Ignored`); jump to a foreign `Entry` fails without state change; classify the Rust >3 s heuristic (`coordinator.rs:903`) at M6, do not copy blindly |
| 5 | Decide remove-current semantics at M6 parity (Rust auto-advance vs Blood stop) | Product decision; `core/sessions.blood:260` vs `vehicoule/…/queue.rs:238` | Pin the choice in `core/queue_tests.blood` and `app/transport_tests.blood` with delayed-event cases |

## Format constraints

- The Wasm guest contract carries no queue or session serials — only provider IDs and stream URLs (`vehicoule-plugins/contract/CONTRACT.md` §2-4, `contract/schemas/invoke-request.schema.json`). All corrections above are host-local; the guest wire format stays untouched.
- Retain `SessionData` v1 JSON with `deny_unknown_fields` (`core/sessions.blood:287`): any format change needs a version bump; `decode` rejects `version != 1` and storage maps that to `Unsupported` while refusing to overwrite (`storage/checkpoint.blood:18,49`).
