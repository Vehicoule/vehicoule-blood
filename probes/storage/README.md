# Library and session restart probe

Run `./dev setup` then `./dev test storage --verbose` from the repository root.
This exercises [D20](../../docs/MIGRATION.md#storage-experiment-for-d20) with Blood 0.0.20 and bsqlite 0.1.0.

The [runner](roundtrip.mjs) builds the probe in a temporary directory. Each case starts with a fresh database. A writer uses the [storage adapter](../../storage/checkpoint.blood) to save a real [domain fixture](domain.blood) with a favorite, a named playlist containing a duplicate, a shuffled queue with repeat enabled, video progress, a named bookmark and a distinct reading passage.

A new process restores the complete checkpoint with a fresh session ID and checks that playback is paused. It disables shuffle, verifies the selected occurrence in original order and resumes explicitly. It then saves updated progress through the application's borrowed views and checks a second restore.

| Writer exit | Album 77 | Selected occurrence | Position |
| --- | --- | --- | --- |
| Clean close | Absent | Second | 4,000 ms |
| Killed after a library update inside an uncommitted transaction | Absent | Second | 4,000 ms |
| Killed after the adapter saves and closes | Present | First | 8,000 ms |

The interrupted writer signals on stderr and blocks on stdin. The runner sends SIGKILL at that signal and waits for exit before starting the reader. A timeout fails the case. The runner cleans up the temporary directory.

The large case writes 10,000 mixed items and 2,500 recording metadata rows and verifies every item in another process. The dense case also checks 10,000 opaque media assignments in both directions. After a favorite rewrite, the reader confirms that a renamed search result still maps to the original recording and that playback requires a new grant. The migration case installs the four-column v1 database with legacy library JSON v1, adds a bookmark, saves database v5 and starts another process to verify the retained item, bookmark and unchanged session. A second upgrade starts with database v2, preserves recording metadata and checks zero retention, opt-out and the next sequence after restart. A third upgrade kills separate writers after DELETE and after the first ALTER in simulated v3 transactions, verifies the unchanged main file at both points, reopens the prior checkpoint and upgrades it to v5. The v4 case repeats both interruptions around the addition of the provider_refs column. It checks that the eleven-column database restores with empty bindings and that adding explicit bindings grants no access. A separate reader checks for one row, twelve columns and database version 5 after fresh creation and each upgrade. The interruption cases verify that a clear and opt-out commit with the other state.

Each case first checks that a missing database returns `NotFound`. One case interrupts initial schema creation and checks that a later save and restore succeed. Only a missing path permits initialization. Tests cover a zero-byte file, a truncated header, garbage bytes, database version zero and a future library payload under the current database version. An existing checkpoint table with no row and a foreign schema without the checkpoint table both return `Corrupt` on load and save. These cases preserve the file byte for byte. Separate cases inject an unsupported version, malformed JSON in each of the ten payload columns, multiple rows, a null payload, text and real versions, and a binary payload. The binding tests also inject a null value, a future snapshot version and conflicting rows. Load and overwrite must return the expected error (`Unsupported` or `Corrupt`). Byte comparisons cover only the main file. They make no claim about sidecars.

Tests cover macOS process termination at defined points. They do not simulate a power failure, storage hardware faults, or termination during the database engine's commit. See [measurements](MEASURE.md) for macOS and Android 14 arm64 dense v5 restart and mutation costs (`sh probes/storage/android.sh`). The full Android migration and crash-interruption suite remains open. Run `blood bench -k scale` from core for separate in-memory population, read, encode and decode measurements.
