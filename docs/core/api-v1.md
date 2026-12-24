# API v1 compatibility fixtures

The [27 exchanges](../../probes/bridge/fixtures/v1.json) exercise the [command decoder](../../app/wire_command.blood), [session dispatcher](../../app/wire_session.blood), [reply encoder](../../app/wire_reply.blood) and [Dart decoder](../../probes/bridge/wire.dart) against one Blood Application. Run `sh probes/bridge/replay.sh` with Dart on PATH or set DART to the executable.

## Version and identity

Each command includes integer `v: 1`, kind `command`, request `id`, host `session`, operation `op` and object `args`. All unsigned 64-bit values use canonical decimal strings, including zero and 18446744073709551615. The command limit is 4096 UTF-8 bytes. Reject duplicate keys, unknown fields, wrong types, overflow and trailing data. Diagnostic details are optional.

A host supplies a fresh session. Only successfully decoded commands addressed to that session consume request IDs. IDs must strictly increase, including on refused commands. Replayed or lower IDs yield `duplicate_request`. A v1 hello enables attach. Unsupported versions fail without negotiation. Hello and attach have empty arguments and omit the client.

Attach replaces the previous client and returns its session and generation alongside playing item, favorite flag and active playback. Active playback is null or an object containing load and position_ms. Every subsequent action checks the attached client. Loads carry session and serial. Match both against current playback before acting.

## Results and events

- A result correlates by session and id. Applied actions return a change or null for a no-op. Refusals carry a reason such as `stale_client` or `stale_load`. Protocol errors have kind `error` and include the request ID when recoverable.
- A changed favorite emits one event with the item identity. Setting the same value again emits none.
- `save.set` (`{item, value}`) emits a `saved` or `unsaved` change and event on transition, returns `change: null` on repeat, and preserves active playback, load, favorite and position on unsave (D30).
- `playback.play` (`{}` or `{entry: {session, serial}}`), `playback.pause` (`{load}`), `playback.next` (`{load}`) and `playback.previous` (`{load}`) require an attached client and emit a `playback` change (`{playing, active}`) and event on state transitions; boundary skips return `change: null` without retiring the active load or pending seek (D37).
- `queue.list` (`{}`), `queue.enqueue` (`{item}`) and `queue.remove` (`{entry: {session, serial}}`) require an attached client. `queue.list` returns `{current, entries}` with canonical entry IDs and track items (including duplicate occurrences); `queue.enqueue` appends a new occurrence with a fresh entry ID and emits a `queue` change and event; `queue.remove` removes a specific occurrence by entry ID, preserves other occurrences and active playback when non-active, and returns `change: null` for an unknown entry.
- `library.saved_page` (`{limit}` or `{limit, after}`) requires an attached client and returns `{items, next}` with cursor-based pagination, rejecting stale continuations (`stale_continuation`) after library mutations.
- Seek returns a pending token. Only a matching backend confirmation advances position and emits a position event with seek_serial. A later position command must carry the confirmed serial. A superseded sample has null change and emits nothing.
- Events carry increasing decimal seq values within one session. A new attachment recovers a snapshot without replaying past events.

## Fixture limits

The [runner](../../probes/compat/main.blood) injects playback and confirms seeks synchronously. The [native bridge probes](../migration/flutter-bridge.md) separately test caller-owned buffers and a thread-bound owner on macOS. M4 verified Flutter delivery, error and cancellation paths, variable-size payload ownership, reconnection, teardown and Android packaging. No binary ABI is frozen.

Playlist revisions and lyrics requests already have application-level guards outside this compatibility set, while `save.set`, `playback.*`, `queue.list`, `queue.enqueue`, `queue.remove` and `library.saved_page` are covered in [app wire session tests](../../app/wire_session_tests.blood). Position is a controlled backend input and must stay behind the host boundary in production.
