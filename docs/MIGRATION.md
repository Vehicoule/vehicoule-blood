# What to carry forward from Vehicoule

This review compares the Rust and Flutter checkout at `fdbb0820` with the Blood baseline at `1da3a38` and the playlist changes described below. It covers source and tests. The old application was not run for this review. Paths in the reference column are relative to the old checkout.

The music client is the reference for interaction and failure handling. Video and books still need their own end-to-end scenarios. The [roadmap](ROADMAP.md) tracks delivery.

## Behavior to preserve

| Reference | What matters | Blood status and next check |
| --- | --- | --- |
| `crates/vehicoule-core/src/matcher.rs`, `catalog.rs` | Distinguish a confident match from candidates needing review or audio verification. | [Catalog](../core/catalog.blood) expects preassigned IDs. Add metadata independently of source keys. Two recordings with identical names must stay separate until equivalence is established. |
| `crates/vehicoule-core/src/db.rs`, playlist edits | The database checks a revision before accepting edits by position. | [Library](../core/library.blood) now removes by occurrence. Preserve occurrence IDs across future storage and reorder operations. A move relative to a missing destination must fail without changing order. |
| `crates/vehicoule-core/src/playback/queue.rs` | Preserve duplicate entries, current selection and original order across shuffle and restore. | [Sessions](../core/sessions.blood) keeps stable occurrence IDs during edits and preserves original and shuffled orders. [Transport tests](../app/transport_tests.blood) reject delayed end and failure events after removal and repeat. |
| `crates/vehicoule-core/src/playback/coordinator.rs`, `apps/flutter/lib/playback_clock.dart` | Playback requests can fail. A delayed seek rejection must never undo a newer seek. | Blood identifies loads and rejects late samples. Separate requested and confirmed playback when adding a backend. Test two seeks on one load with reversed replies. |
| `crates/vehicoule-core/src/playback/resolver.rs`, `downloads.rs` | Resolve again after access changes. Keep partial downloads unavailable and support cancellation. | [Catalog](../core/catalog.blood) trusts linked files and downloads. The host must verify availability, unlink revoked handles and try a remaining source without deleting the saved item. |
| `crates/vehicoule-core/src/snapshots.rs`, `apps/flutter/lib/home/home_controller.dart` | Progress updates stay local. An older refresh cannot replace newer results. | [Application](../app/application.blood) reports changes by identity. Add request generations when remote reads land. Test switching media during a pending refresh. |
| `apps/flutter/lib/shell/compact_shell.dart`, `expanded_shell.dart`, `home/music_home.dart` | Retain media selection, destination, featured artwork, grouped rows and a reachable mini-player. | Share typed actions and selection across layouts. Leave navigation history and focus to the view. Revisit [layout ideas](UI.md#art-direction-under-review) in M7. |

## Suggested implementation order

1. **Make a library row useful.** Supply title, artist credit and optional artwork reference from fixtures keyed by recording. Render an unavailable saved track, a duplicate and a missing cover. Keep the favorite shared and let removing one row leave playback untouched.
2. **Exercise transport with a fake backend.** Add play, pause and failure events at the application boundary. Recreate the view while a load is pending. Confirm that a late callback cannot advance a replacement queue.
3. **Prove restart on disk.** Persist saved items, favorites, playlist entries and their ID allocator, selected queue entry and progress through a versioned adapter. Restart a separate process, restore paused and resolve sources on the current device. Exercise interrupted writes. The [restart probe](../probes/storage/README.md) now exercises these cases on macOS.
4. **Connect one real stream.** Use the pinned provider contract. Disable the provider during playback, switch to a verified local copy and resume. Repeat with a different video cut and a different book edition to check progress isolation.

Keep platform operations in adapters. The old Pigeon and UniFFI bridges solved communication between Dart, Kotlin and Rust. Blood views can call the application directly. Introduce a host bridge only for a platform capability that needs one.

## Storage experiment for D20

Blood 0.0.21 lists `bsqlite.Database.open_rw`, `exec_params`, `query_params` and `transaction_immediate` in the shipped package signatures. They require filesystem access. Keep the experiment in an adapter outside core and app. See the [verified scenarios and limitations](../probes/storage/README.md). Compatibility with the reference database remains untested.

1. In a fresh temporary directory, process A creates a versioned database. Save one favorite, two playlist occurrences and two queue entries for the same recording. Select the second queue entry at 4,000 ms. Save a video position and a reading passage in the same checkpoint. Commit, close and exit.
2. Process B opens the same file with no shared memory or playback backend. Verify entry identities, order, selected occurrence, positions and paused state. Append a duplicate and ensure its key is fresh. Resolve availability against an empty device catalog. The saved item must still exist.
3. Repeat with a writer that signals after updating the selection and before updating progress in a transaction. Terminate it at that signal. A fresh reader must recover the previous complete checkpoint. Repeat after commit and expect the new checkpoint. Bound every wait, reap children and clean up the directory on failures.
4. Test migration from the preceding schema, an unsupported future version and a damaged file. Never silently replace user data with an empty library. Compare indexed lookup and batch import on Android and macOS before choosing a backend.
