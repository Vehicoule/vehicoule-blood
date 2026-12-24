# API v1 compatibility fixtures

The [78 exchanges](../../probes/bridge/fixtures/v1.json) exercise the [command decoder](../../app/wire_command.blood), [session dispatcher](../../app/wire_session.blood), [reply encoder](../../app/wire_reply.blood) and [Dart decoder](../../probes/bridge/wire.dart) against one Blood Application (`29` emitted events). Run `sh probes/bridge/replay.sh` with Dart on PATH or set DART to the executable.

## Version and identity

Each command includes integer `v: 1`, kind `command`, request `id`, host `session`, operation `op` and object `args`. All unsigned 64-bit values use canonical decimal strings, including zero and 18446744073709551615. The command limit is 4096 UTF-8 bytes. Reject duplicate keys, unknown fields, wrong types, overflow and trailing data. Diagnostic details are optional.

A host supplies a fresh session. Only successfully decoded commands addressed to that session consume request IDs. IDs must strictly increase, including on refused commands. Replayed or lower IDs yield `duplicate_request`. A v1 hello enables attach. Unsupported versions fail without negotiation. Hello and attach have empty arguments and omit the client.

Attach replaces the previous client and returns its session and generation alongside playing item, favorite flag and active playback. Active playback is null or an object containing load and position_ms. Every subsequent action checks the attached client. Loads carry session and serial. Match both against current playback before acting.

## Results and events

- A result correlates by session and id. Applied actions return a change or null for a no-op. Refusals carry a reason such as `stale_client`, `stale_load`, `stale_revision`, `missing_playlist`, `missing_occurrence`, `invalid_name` or `invalid_setting`. Protocol errors have kind `error` and include the request ID when recoverable.
- A changed favorite emits one event with the item identity. Setting the same value again emits none.
- `save.set` (`{item, value}`) emits a `saved` or `unsaved` change and event on transition, returns `change: null` on repeat, and preserves active playback, load, favorite and position on unsave (D30).
- `playback.play` (`{}` or `{entry: {session, serial}}`), `playback.pause` (`{load}`), `playback.next` (`{load}`) and `playback.previous` (`{load}`) require an attached client and emit a `playback` change (`{playing, active}`) and event on state transitions; boundary skips return `change: null` without retiring the active load or pending seek (D37).
- `playback.ended` (`{load}`) reports natural completion for the named load. Repeat-one and single-entry repeat-all restart at zero with a fresh load. A delayed completion must never advance a replacement load.
- `queue.enqueue_many` (`{track_ids}`) accepts 1–64 decimal track IDs. It appends all occurrences atomically, including duplicates. The single enqueue change identifies the first new entry and final queue length.
- `queue.list` (`{}` or `{includeMode: true}`), `queue.enqueue` (`{track_id}`), `queue.remove` (`{entry}`), `queue.move` (`{entry, before?}`) and `queue.mode` (`{shuffle?, repeat?}`) require an attached client. `queue.list` returns `{entries, selected, active}` with optional `shuffle` and `repeat` when requested and canonical entry IDs and track IDs (preserving duplicate occurrences); `queue.enqueue` appends a new occurrence with a fresh entry ID and emits an `enqueued` change and event; `queue.remove` removes a specific occurrence by entry ID while preserving duplicates and active playback; `queue.move` reorders one occurrence; `queue.mode` updates shuffle and/or repeat (`off`/`all`/`one`) with `change: null` on no-op.
- `library.saved_page` (`{start, limit, revision?}`) requires an attached client and returns `{revision, total, has_more, rows}`, rejecting stale continuations (`stale_revision`) after library mutations.
- Revision-guarded playlists expose `playlist.list` (`{}`), `playlist.page` (`{playlist, revision, start, limit}`), `playlist.create` (`{name}`), `playlist.rename` (`{playlist, name, revision}`), `playlist.add` (`{playlist, track_id, revision}`), `playlist.remove` (`{playlist, entry, revision}`) and `playlist.move` (`{playlist, entry, before?, revision}`), preserving duplicate occurrence IDs and refusing `stale_revision`, `missing_playlist`, `missing_occurrence` or `invalid_name`.
- Bookmarks expose `bookmark.list` (`{edition?}`), `bookmark.add` (`{id, name, edition, section, offset}` or `{id, name, edition, page, layout?}`) and `bookmark.remove` (`{id}`). Page bookmarks default to layout zero. List results omit zero for compatibility and preserve nonzero layout IDs.
- Device settings expose `settings.get` (`{}`) returning `{language, theme, region, disabled_providers}` and `settings.set` (`{language?, theme?, region?, provider_id?, disabled?}`) which validates atomically (refusing `invalid_setting` without partial mutation), emits a `settings` change and event on mutation, and returns `change: null` on no-op.
- Seek returns a pending token. Only a matching backend confirmation advances position and emits a position event with seek_serial. A later position command must carry the confirmed serial. A superseded sample has null change and emits nothing.
- Events carry increasing decimal seq values within one session. A new attachment recovers a snapshot without replaying past events.

## Fixture limits

The [runner](../../probes/compat/main.blood) injects playback and confirms seeks synchronously. The [native bridge probes](../migration/flutter-bridge.md) separately test caller-owned buffers and a thread-bound owner on macOS. M4–M6 verified Flutter delivery, error and cancellation paths, variable-size payload ownership (65,536-byte reply buffer cap), reconnection, teardown, universal durable SQLite v5 persistence/rollback across all mutating API v1 domains and Android packaging. No binary ABI is frozen.

All 28 API v1 operations (including revision-guarded playlists, `queue.move`/`queue.mode`, bookmarks and `settings.get`/`settings.set`) are covered both in [app wire session tests](../../app/wire_session_tests.blood) (`277` `app` tests) and end-to-end across `probes/bridge/replay.sh` (`78` exchanges, `29` events) and the Dart/Flutter bridge (`wire.dart`, `client.dart`, `lifecycle.dart`, `durable_test.dart`, `settings_test.dart`, `favorite_test.dart.in`, `bloodcheck`). Position is a controlled backend input and must stay behind the host boundary in production.
