# Storage probe

Run `./dev setup` then `./dev test storage --verbose` from the repository root.
This exercises [D20](../../docs/MIGRATION.md#storage-experiment-for-d20) with Blood 0.0.19 and bsqlite 0.1.0 on a disposable database.

The [runner](roundtrip.mjs) builds the [probe](main.blood) in a temporary directory.
A writer commits two occurrences of the same recording and selects the second at 4,000 ms, paused.
A separate reader checks the version, queue order, identity, position and pause flag.
It then appends another duplicate and checks that its key exceeds the previous maximum.

| Writer exit | Expected selection | Expected position |
| --- | --- | --- |
| Clean close | Second | 4,000 ms |
| Killed between the selection and position updates | Second | 4,000 ms |
| Killed after commit and before close | First | 8,000 ms |

The writer signals on stderr and blocks on stdin. The runner waits for that signal, sends SIGKILL and waits for exit before starting the reader. Each case uses a fresh database. Timeouts fail the run and the runner removes the temporary directory.

This verifies process termination at two defined points on macOS. Power failure, migrations, malformed databases, Android storage and the full library checkpoint remain untested. The database contains synthetic rows. The application still runs entirely in memory.
