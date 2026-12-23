# API v1 compatibility fixtures

M3 publishes versioned compatibility fixtures for commands, results, errors and events before the Flutter integration ([roadmap](../ROADMAP.md#milestones), [status](../STATUS.md)). This document specifies the fixture envelopes between a host client and the Blood [Application](../../app/application.blood). It is a test contract, not a production ABI: the [bridge probe](../migration/flutter-bridge.md) exports stay private to the probe and nothing here freezes a binary interface.

**Convention.** **[Tested]** marks behavior demonstrated by the linked Blood code or the macOS bridge probe. **[Proposal]** marks design introduced here that no test exercises yet. M4 must turn every proposal into tested behavior or revise it.

## Evidence base

- **[Tested]** Application methods return a [Change](../../app/application.blood) keyed by item, playlist or load; repeated inputs return `None` silently.
- **[Tested]** Typed refusals stay distinct from no-ops: [Outcome](../../app/client.blood) (`Applied` / `Refused.Stale`), [PlaylistEdit](../../app/playlist_edits.blood) (failure variants including `Stale`), [PageRefusal](../../app/library_pages.blood) (`StaleClient`, `StaleRevision`, `MissingPlaylist`).
- **[Tested]** The [synchronous probe](../../probes/bridge/smoke.dart) ran 100 sessions over the C ABI: scalar results by value, caller-owned snapshot buffers, stale-handle and double-close refusal. The [asynchronous probe](../../probes/bridge/async.dart) ran 39 commands over two sessions on a dedicated owner thread: monotonic request IDs across restarts, FIFO delivery, cancel-on-stop, cross-thread refusal without trapping.
- **[Tested]** Storage snapshots encode `u64` as bare JSON numbers and reject unknown fields ([library_snapshot.blood](../../core/library_snapshot.blood), [history_snapshot_tests.blood](../../core/history_snapshot_tests.blood)).

## Version negotiation

**[Proposal]** grounded in tested patterns: integer schema versions with explicit upgrade (library JSON v1 to v2, database v4; [persistence](../ARCHITECTURE.md#persistence)) and a bounded start handshake with a latched error ([async.c](../../probes/bridge/async.c)).

- The first message on a new session is a `hello` command carrying `v` (the fixture version the client speaks) and `session` (the host session ID), before any client token exists. The host answers with a result accepting `v` or an error `unsupported_version`. The accepted version is latched for the session lifetime; commands before acceptance fail with error `not_ready`.
- `v` is a single integer, like the storage schema versions. Any envelope shape change requires a bump. A newer or unknown `v` is refused, never silently downgraded — the same rule storage applies to newer database versions (`Unsupported`).
- Negotiation happens once per session open; a version change requires a new session.

## Envelopes

All envelopes are UTF-8 JSON objects. The shapes are **[Proposal]**; the field semantics map to tested Application outcomes as noted.

Common fields: `v` (version), `kind` (`command` | `result` | `error` | `event`), `session` (host session ID).

| Kind | Direction | Identity | Payload |
| --- | --- | --- | --- |
| `command` | client to host | `id` + `client` | `op`, `args` |
| `result` | host to client | `id` (correlates the command) | `status` + outcome fields |
| `error` | host to client | `id` when parseable | `error` code, optional `detail` |
| `event` | host to client | `seq` (monotonic per session) | `change` |

- **command** (hello and attach omit client): `{"v", "kind":"command", "id", "session", "client":{"session","generation"}, "op", "args"}`. `id` is the request identity; `client` is the attachment identity.
- **result**: `{"v", "kind":"result", "id", "session", "status", ...}`. `status` is `applied` (with `change`, object or `null` when the operation produced no `Change`, and optional op-specific `value`), `refused` (with `refusal` code) or `failed` (with `error` code). A result means the command was understood and answered.
- **error**: `{"v", "kind":"error", "id"?, "session", "error", "detail"?}` for protocol-level failures only: malformed JSON, `unknown_field`, `unknown_op`, `unsupported_version`, `not_ready`, `duplicate_request`, `stale_handle`, `not_running`. Example: `{"v":1,"kind":"error","id":"9","session":"6","error":"unknown_field","detail":{"field":"valu"}}`.
- **event**: `{"v", "kind":"event", "session", "seq", "change"}` for unsolicited changes. **[Proposal]** `seq` gives ordering and dedup; the probe delivered only solicited results.

**Request identity.** **[Tested]** probe request IDs are monotonic and never reused across sessions or restarts ([async.c](../../probes/bridge/async.c) `next_id`, restart scene in [async.dart](../../probes/bridge/async.dart)). **[Proposal]** the client mints `id` under the same rule; a duplicate `id` fails with error `duplicate_request`.

**Session identity.** **[Tested]** the host supplies a fresh session ID per process (D25; `vc_open(session)` in [lib.blood](../../probes/bridge/lib.blood)) and `attach` mints a client token `{session, generation}` with a single active client ([client.blood](../../app/client.blood), D50). **[Proposal]** an `attach` command returns that token and the initial snapshot in `value`; every subsequent application command carries both identities, and a command whose `client` no longer matches is refused `stale_client`.

**Outcome mapping.** **[Tested semantics, Proposal mapping]** `Change` payloads ride in `change`; `Change.None` maps to `applied` with `change:null` (silent no-op); `Outcome.Refused`, `PageRefusal` and `PlaylistEdit.Stale` map to `refused`; other `PlaylistEdit` failures and probe status codes (`full`, `cancelled`, `not_running`) map to `failed`. v1 preserves the tested distinction between typed refusal and silent no-op; elevating silent fences to typed refusals is a later-version proposal.

## u64 representation

**[Tested]** every core identity is a `u64`: [Recording, Cut, Edition, Item](../../core/identity.blood), [Entry, Load, Playback](../../core/sessions.blood), [Playlist, PlaylistEntry, PlaylistRevision](../../core/library.blood). Storage snapshots encode them as bare JSON numbers, e.g. `"id":1`. The probe crossed the C ABI as `Uint64` scalars, not JSON ([lib.blood](../../probes/bridge/lib.blood), [smoke.dart](../../probes/bridge/smoke.dart)).

Dart numbers cannot carry the full `u64` range: the VM `int` is signed 64-bit and JS-backed Dart loses integer precision above 2^53.

**[Proposal]** in v1 envelopes every `u64` — IDs, serials, generations, revision tokens, positions in ms, byte lengths, `seq` — travels as a decimal string in `0..18446744073709551615`, e.g. `"id":"42"`. Fixtures emit plain decimal digits without sign or separators. Blood parses with `std.num.parse_u64` (fails `Malformed` / `Overflow`; signature verified with `blood show --docs std.num.parse_u64`) and formats with `std.text.push_u64`; Dart parses the full range with `BigInt.parse`. Negative, non-decimal or overflowing values fail with error `malformed`. Booleans and short enum tags (`kind`, `op`, `status`) stay native JSON types. The storage checkpoint format is separate and keeps its tested number encoding.

## Stale fencing

Each fence has a tested Application behavior and a proposed envelope carrier. v1 keeps the tested semantics: typed refusals become `refused`, silent no-ops stay `applied` with `change:null`.

| Fence | Carrier | Tested behavior | v1 outcome |
| --- | --- | --- | --- |
| Client generation | `command.client` | `attach` mints `{session, generation}`; one active client; superseded or detached callers refused ([client.blood](../../app/client.blood), D50) | `refused` `stale_client` |
| Playlist revision | `args.revision` | checked edits require the current token, scoped to session and playlist ([playlist_edits.blood](../../app/playlist_edits.blood), D48) | `refused` `stale_revision` |
| Page continuation | `args.revision`, continuation token | pages scoped to client and revision, capped at 128 rows ([library_pages.blood](../../app/library_pages.blood), D57) | `refused` `stale_client` / `stale_revision` / `missing_playlist` |
| Load identity | `args.load` | `pause`, `ended`, `position` reject superseded loads; `EndResult.Ignored` ([transport.blood](../../app/transport.blood), D13) | `refused` `stale_load` (Proposal mapping; the tested API answers `false` / `Ignored`) |
| Seek serial | result `value` token, then `args.seek_serial` | only the newest `finish_seek` commits; a rejection preserves the confirmed sample; `position_after_seek` requires the confirmed token; untagged samples are silent no-ops while a seek is pending ([transport.blood](../../app/transport.blood), D32, D33) | superseded sample stays `applied` `change:null` (Tested silent); a typed `stale_seek` refusal is a later proposal |
| Lyrics request | `args.request` | replies accepted only from the expected provider on the active load; any mismatch is `Ignored` ([lyrics_request.blood](../../app/lyrics_request.blood), D51) | `refused` `stale_request` (Proposal mapping) |
| Bridge handle | session handle | stale, foreign-thread and double-close uses refused without trapping ([smoke.dart](../../probes/bridge/smoke.dart), [async.dart](../../probes/bridge/async.dart)) | `error` `stale_handle` / `not_running` |
| Request ID | envelope `id` | monotonic across sessions and restarts ([async.c](../../probes/bridge/async.c)) | `error` `duplicate_request` (Proposal) |

## Unknown fields

**[Tested]** storage snapshots derive `std.Json` with `deny_unknown_fields` on every struct; decode rejects unknown fields and the schema version is bumped when fields are added ([library_snapshot.blood](../../core/library_snapshot.blood), [persistence](../ARCHITECTURE.md#persistence); [history_snapshot_tests.blood](../../core/history_snapshot_tests.blood) rejects an added `extra` field).

**[Proposal]** v1 envelopes follow the same rule per `kind` and `v`: receivers reject unknown fields with error `unknown_field`, never ignore them; additive evolution requires a version bump; no silent downgrade.

## Buffer ownership

**[Tested]** probe rules ([flutter-bridge.md](../migration/flutter-bridge.md), [smoke.dart](../../probes/bridge/smoke.dart), [async.c](../../probes/bridge/async.c)): buffers are caller-owned; the callee returns the required byte length and leaves an undersized buffer untouched (sentinel-checked); an exact-fit write is sentinel-checked at the end; Dart allocates and frees; scalar results cross by value; no Blood reference outlives the call; asynchronous results arrive through a listener callback invocable from any thread, and after the stop join no further callback can happen. Variable-size asynchronous payloads remain unexercised — M4.

**[Proposal]** v1 JSON payloads follow the same pattern: every payload has an explicit byte length; the two-call size-then-fill pattern copies UTF-8 JSON into caller-owned memory; ownership transfers only at the call boundary; no borrowed view crosses an envelope; the receiver frees. Events carry copied data only.

## Example: favorite

**[Tested]** semantics: `set_favorite` returns `Change.Favorite(item)` and stays silent on a repeated value ([application.blood](../../app/application.blood)); `client_favorite` checks the attachment first and returns `Outcome.Applied` or `Refused.Stale` ([client.blood](../../app/client.blood)); the probe mapped these to `1` / `0` / `-1` and verified changed, duplicate, unrelated and stale-handle cases ([lib.blood](../../probes/bridge/lib.blood), [smoke.dart](../../probes/bridge/smoke.dart)). The item shape reuses the tested snapshot encoding `{kind, id}` ([library_snapshot.blood](../../core/library_snapshot.blood)) with the proposed string `u64`.

**[Proposal]** envelopes. Command — set recording 42 favorite on client generation 3 of session 6, request 7:

```json
{"v":1,"kind":"command","id":"7","session":"6","client":{"session":"6","generation":"3"},"op":"favorite.set","args":{"item":{"kind":"track","id":"42"},"value":true}}
```

Result — applied, changed:

```json
{"v":1,"kind":"result","id":"7","session":"6","status":"applied","change":{"kind":"favorite","item":{"kind":"track","id":"42"}}}
```

Result — applied, no-op (duplicate value; tested silent `None`):

```json
{"v":1,"kind":"result","id":"7","session":"6","status":"applied","change":null}
```

Result — refused (superseded client generation; tested `Refusal.Stale`):

```json
{"v":1,"kind":"result","id":"7","session":"6","status":"refused","refusal":"stale_client"}
```

## Example: seek

**[Tested]** semantics ([transport.blood](../../app/transport.blood), D13, D32, D33): `seek(load, target_ms)` returns a fresh token `{load, target_ms, serial}` or `None` on load mismatch or serial exhaustion; only the newest `finish_seek` commits a position and a rejection preserves the last confirmed sample; after a confirmed seek, position samples must carry the confirmed token (`position_after_seek`), and untagged samples are silent no-ops while a seek is pending. The probe did not exercise seek; the envelopes below are **[Proposal]** built on these tested semantics.

Command — seek load `{session 6, serial 12}` to 90 s, request 8:

```json
{"v":1,"kind":"command","id":"8","session":"6","client":{"session":"6","generation":"3"},"op":"seek","args":{"load":{"session":"6","serial":"12"},"target_ms":"90000"}}
```

Result — applied; `value` is the seek token the backend must echo back:

```json
{"v":1,"kind":"result","id":"8","session":"6","status":"applied","change":null,"value":{"load":{"session":"6","serial":"12"},"target_ms":"90000","serial":"5"}}
```

Event — the backend confirmed the seek; the position event carries the confirmed serial so the client can tag later samples (carrying `seek_serial` in the event is a proposal; tested `Change.Position` carries only the load):

```json
{"v":1,"kind":"event","session":"6","seq":"12","change":{"kind":"position","load":{"session":"6","serial":"12"},"seek_serial":"5"}}
```

Command — position sample tagged with the confirmed token, request 9:

```json
{"v":1,"kind":"command","id":"9","session":"6","client":{"session":"6","generation":"3"},"op":"position","args":{"load":{"session":"6","serial":"12"},"ms":"95000","seek_serial":"5"}}
```

Result — applied:

```json
{"v":1,"kind":"result","id":"9","session":"6","status":"applied","change":{"kind":"position","load":{"session":"6","serial":"12"}}}
```

Result — the same sample with a superseded `seek_serial:"4"` stays a tested silent no-op:

```json
{"v":1,"kind":"result","id":"9","session":"6","status":"applied","change":null}
```

Result — a seek on a superseded load `{session 6, serial 11}` (tested `None`; the typed refusal mapping is a proposal):

```json
{"v":1,"kind":"result","id":"10","session":"6","status":"refused","refusal":"stale_load"}
```

## Fixture limits

- **[Proposal]** not yet exercised by any test: version negotiation, event `seq`, string `u64` encoding, envelope unknown-field rejection, `duplicate_request`, and the typed `stale_load` / `stale_request` mappings. Golden fixture files are not checked in yet; this document is the specification they must conform to.
- **[Tested]** evidence is macOS-only, one caller, Dart VM; the actual Flutter shell, Android packaging, variable-size asynchronous payloads, reconnect during outstanding work and shutdown races remain M4 ([flutter-bridge.md](../migration/flutter-bridge.md)).
- This document claims no production ABI. Probe-only exports (queue gate, failure injection, debug handle) stay private, and the probe exports must not be frozen as the public application ABI.
