# Bridge fixtures v1

Run `sh probes/bridge/replay.sh` at the repository root with Dart on PATH or DART set to its executable. Each [fixture](v1.json) has a unique name, a command, one reply and ordered events. Dart sends commands to one Blood process, decodes its output and compares every field and event against the [contract](../../../docs/core/api-v1.md).

The host starts session 6 without playback. Before the seek case the runner plays recording 42 twelve times and issues four pending seeks. This creates real load 12 and makes the tested seek serial 5. The simulated backend confirms it at 90,000 ms. A confirmed sample advances to 95,000 ms. A late sample at 100 ms and a stale load cannot rewind it. Reattachment verifies the position and favorite and retires the first client.

The runner uses process arguments and stderr for deterministic replay. Flutter and the native callback transport are separate integration tests.
