# Provider downloads design (M6)

Implementation design for user-saved provider downloads on the Blood stack. Companion to [offline-sources.md](offline-sources.md) (trust-boundary
trace) and [music-media-gaps.md](music-media-gaps.md) (findings P0-P3). Design only: no code, network, device or playback was exercised. Paths are
relative to this repository unless absolute.

## Pinned constraints (unchanged by this design)

- Sibling `vehicoule-plugins` at `5e7bdd4`, contract v1 wire 1.1, catalog revision 9. No download/fetch method
  exists; `resolve` streams carry `url` (HTTPS, syntax-checked only), `mime`, `expiresAt?`, `contentLength?`
  (guest-supplied, untrusted), `isProgressive?`; no digest field, no request headers, no resumption validator
  ([CONTRACT.md §2/§5](../../../vehicoule-plugins/contract/CONTRACT.md)).
- `vcp_resolve_playback_url` ([probes/providers/host/src/sdk_ffi.rs:2562](../probes/providers/host/src/sdk_ffi.rs:2562)) is the native-only resolver returning `{url, mime, bitrate_kbps, expires_at,
  headers}`; it is intentionally not bound in Dart ([sdk/lib/src/provider_client.dart:964](../sdk/lib/src/provider_client.dart:964)). `vcp_resolve` crosses FFI only as sanitized
  `ProviderStreamResult` (no URL, no length).
- D31 (only verified complete downloads link), D34 (resume keeps bytes, fresh attempt serial, single-use
  identities), D49 (verification bound to fresh scope/file ID/item/attempt), D55 (host owns transfer jobs;
  availability observed through the shared device catalogue), D59 (downloads expire on restart), D61 (u64 as
  canonical decimal strings, 4096-byte command bound, [app/wire_command.blood:4](../app/wire_command.blood:4)).

## 1. Trust boundary decision

**Decision: the native host measures size and SHA-256 during transfer; no provider digest or length is trusted
or requested.** This resolves the "central blocker" of [offline-sources.md](offline-sources.md) (class 2) without changing the pinned contract:

- **Verify-before-publish is preserved by re-verification, not pre-known digests.** The native adapter computes
  SHA-256 incrementally while streaming into a staging file. At EOF it re-reads the staged file, re-hashes it,
  and requires size and digest to match the streaming measurements before an atomic exclusive rename into
  `offline-v1/files/<sourceId>.bin`. This detects in-flight corruption and any tampering with the staging area
  between transfer and publication — the same guarantee `OfflineStore._verifyAndPublish` gives local imports,
  inverted from "digest known before bytes" to "digest measured with bytes, re-checked before commit".
- **What this does not detect:** a malicious or compromised provider serving wrong bytes over valid HTTPS.
  Accepted explicitly: the user requested the save, bytes arrive over the same egress-policy-enforced HTTPS
  channel as playback, and the signed guest catalogue pins the provider. Closing this fully requires a contract
  v2 digest field — a sibling-repository decision, listed as open below.
- **Stream URLs are resolved only inside native code** via `vcp_resolve_playback_url` on the existing native
  provider session handle (shared with `BloodAudioBridge.kt:197` / the macOS audio bridge; never a second
  session). No URL, header or credential crosses to Dart, Blood, or any reply map; Dart validates replies and
  rejects any map containing `url`/`headers` keys.
- **Explicit user save action only.** `download.start` is invoked solely from a user gesture (track menu /
  Downloads UI). No prefetch, no background auto-download.
- **Quota and caps:** per-file cap (default 256 MiB, matching `BloodLocalAudioImport.maxBytes` /
  `BLOOD_LOCAL_AUDIO_MAX_BYTES`), total quota across `offline-v1` (partial + published), bounded concurrent jobs
  via the `DownloadCoordinator` limit (e.g. 3 unfinished), bounded timeouts (connect 10 s / read 15 s, matching
  `BloodAudioBridge.kt` `DefaultHttpDataSource` defaults; stalled reads abort bounded, per the socket-timeout
  pattern of [DownloadFallbackCheck.java](../probes/media/android/DownloadFallbackCheck.java)).
- **Failure and tamper semantics:** digest/size mismatch at verify → `VerificationFailed` → `Failed(Corrupted)`,
  staging deleted, no catalog link (D31). Tamper of a *published* file is detected at cold-start re-verification
  (native re-hash vs durable catalog digest) → `Revoked` → `Download.update` unlinks `Source.Download` and
  playback falls back to an enabled stream ([app/offline_journey_tests.blood](../app/offline_journey_tests.blood) pattern). Truncated body (Content-Length/EOF mismatch) →
  `Failed(Transfer)`; the partial is kept only for same-object Range resume, else discarded.
- **Expired URL / 403:** one automatic re-resolve + retry inside the same attempt (grants are ephemeral); a
  second 403 → `Failed` with host-side reason `access_denied`; user retry is a fresh attempt with fresh
  resolution (D31: exclude failed source per attempt).
- **429:** honor `Retry-After` bounded to ≤ 60 s → job pauses with `rate_limited` + `retryAfterMs` surfaced in
  the event (the host owns `retryAfterMs` today); no automatic retry loop.
- **Unsupported/segmented streams:** refused before the first byte — non-`audio/*` MIME, `isProgressive ==
  false`, missing/expired URL, or non-HTTPS → native error `unsupported_stream`, zero bytes written, Blood job
  receives `Failed`. Proposed core extension: add `DownloadError.Unsupported` to [core/downloads.blood](../core/downloads.blood) (pure enum extension, no
  schema impact) so this is distinguishable from `Transfer`.

## 2. Native download adapter contract (macOS/Swift, Android/Kotlin)

New dedicated channels mirroring `org.vehicoule/blood_local_audio` ([local_audio_import.dart:12](../../../vehicoule/apps/flutter/lib/blood/local_audio_import.dart:12)) and `org.vehicoule/blood_audio` +
`_events` ([blood_audio_bridge.dart:11-15](../../../vehicoule/apps/flutter/lib/blood/blood_audio_bridge.dart:11)):

- **Channels:** method `org.vehicoule/blood_downloads`, event `org.vehicoule/blood_download_events`. New files
  `android/.../BloodDownloads.kt` and `macos/Runner/BloodDownloads.swift`, registered in the Blood-mode branches
  of `MainActivity.kt` (alongside `BloodAudioBridge`/`BloodLocalAudio`, [MainActivity.kt:428](../../../vehicoule/apps/flutter/android/app/src/main/kotlin/org/vehicoule/flutter/MainActivity.kt:428)) and `MainFlutterWindow.swift`
  ([MainFlutterWindow.swift:1147](../../../vehicoule/apps/flutter/macos/Runner/MainFlutterWindow.swift:1147)).
- **Layout:** reuse `BloodOfflineLayout` ([MainFlutterWindow.swift:87](../../../vehicoule/apps/flutter/macos/Runner/MainFlutterWindow.swift:87)); add a `downloads` staging dir →
  `offline-v1/downloads/<jobId>.part`; published copies go to the existing `offline-v1/files/<sourceId>.bin` so
  the existing strict resolvers (`BloodLocalFileResolver.resolve`, `resolveBloodLocalAudioFile` in [BloodLocalAudio.kt:130](../../../vehicoule/apps/flutter/android/app/src/main/kotlin/org/vehicoule/flutter/BloodLocalAudio.kt:130)) work
  unchanged for playback. All IDs are canonical u64 decimal strings (`canonicalBloodLocalFileId` /
  `parseCanonicalID` patterns); symlink/traversal/ownership checks mirror `isOwnedRegularBloodLocalAudioFile`.
- **Methods** (args/reply maps; replies never contain URLs, headers or paths):
  - `startDownload {jobId, attempt, sourceId, pluginId, providerId, providerHandle}` → resolve natively,
    validate (HTTPS, allowlist, unexpired, progressive `audio/*`), stream in 64 KiB chunks off the main thread
    into the `.part` with incremental SHA-256, enforcing caps/quota/timeouts. IDs and `attempt` are canonical u64
    decimal strings; `providerHandle` is the opaque native provider-session pointer the Dart host already passes to
    audio `play`. Reply `{jobId, state: "downloading", bytes: "0"}`.
    Errors: `invalid_args`, `unsupported_stream`, `resolve_failed`, `quota_exceeded`, `failed`.
    Native resolution calls the existing `vcp_resolve_playback_url` C ABI on the provider handle from
    `libvehicoule_providers` (`vehicoule_providers` JNA on Android; `dlopen`/`dlsym` from the app Frameworks on
    macOS), returning no URL to Dart.
  - `pauseDownload {jobId, attempt}` → stop worker, keep `.part`; reply `{jobId, state: "paused", bytes}`.
  - `resumeDownload {jobId, attempt}` → re-resolve the URL (fresh grant), send `Range: bytes=<partial>-`; on
    `206` append only if `Content-Range` start equals the partial size; on `200` (Range ignored) or any
    validation failure, discard the partial and restart from zero. Reply `{jobId, state, bytes}`.
  - `cancelDownload {jobId, attempt}` → abort, delete `.part`; idempotent.
  - `removeDownload {jobId, sourceId}` → delete `.part` and published `files/<sourceId>.bin`; idempotent.
  - `listDownloads {}` → cold-start reconciliation reply: rows `{jobId, sourceId, state, bytes, totalBytes?,
    sha256?}` for staging + published files, re-hashing published files against the catalog digest.
  - Completion is automatic: at EOF the worker fsyncs, re-reads + re-hashes the `.part`, compares with the
    streaming digest, then exclusive-renames (`RENAME_NOREPLACE` on Android API 30+ per [check.c](../probes/media/android/check.c);
    `renamex_np(RENAME_EXCL)` on macOS) into `files/<sourceId>.bin` and emits `complete` then `verified` (or
    `failed` `digest_mismatch`).
- **Events** on the event channel: `{jobId, attempt, action: "progress" | "paused" | "resumed" | "complete" |
  "verified" | "failed" | "cancelled", bytes, totalBytes?, error?, retryAfterMs?}`. Progress is throttled
  natively (≥ 500 ms or ≥ 1 MiB delta) to bound volume; terminal events are immediate. Every event carries the
  attempt serial so the Dart pump and Blood machine can fence stale attempts (D34).
- **Pause/resume with URL re-resolution:** resume always re-resolves (URLs expire); Range support is
  opportunistic — contract v1 has no ETag/`If-Range` validator, so a changed remote object is undetectable and
  the fallback is restart-from-zero with a fresh attempt serial (Blood `Resume` mints it, D34).
- **Cold restart reconciliation:** on channel attach / `listDownloads`, orphaned `.part` files become resumable
  `paused` rows (or are deleted if their job is unknown), published files are re-verified, and tampered/missing
  published files are reported `revoked` so the host unlinks them.

## 3. Blood API v1 additions (`download.*`)

**State ownership decision: Blood owns the live job registry; the host owns bytes and durable published-copy
metadata.** The wire session gains session-local fields — `priv downloads: DownloadCoordinator` and `priv
device_catalog: vehicoule.Catalog` (`Catalog.for_host()`, [core/catalog.blood:57](../core/catalog.blood:57)) — exactly like the Wave-6
`lyrics_projection`/`lyrics_staging` fields ([app/wire_session.blood:25-30](../app/wire_session.blood:25)): session-local, no snapshot format, **no existing checkpoint
bytes change**. This reuses the tested `Download` + `DownloadCoordinator` machines ([core/downloads.blood](../core/downloads.blood), [app/download_coordinator.blood](../app/download_coordinator.blood)) and their
D31/D34/D49 fencing instead of reimplementing them in Dart/Kotlin/Swift, and satisfies D55 (host owns transfer
mechanics; the catalogue observes availability). Justification over host-owned state: the coordinator is
currently probe-only, [music-media-gaps.md](music-media-gaps.md) finding P0-2 names API v1 `download.*` ops as the prerequisite, and a single
authoritative registry avoids three divergent fencing implementations.

New ops (all u64s canonical decimal strings; every command ≤ 4096 bytes — args are only IDs and short strings;
no digest crosses the wire, the host catalog keeps it):

| Op | Args | Reply value | Refusals |
| --- | --- | --- | --- |
| `download.start` | `{job, source_id, item: {kind, id}, plugin_id, provider_id}` | `{job, source_id, attempt: {job, serial}, phase}` | `stale_client`, `download_bound`, `download_conflict`, `invalid_item` |
| `download.list` | `{start, limit, revision?}` | `{revision, total, has_more, rows: [{job, source_id, item, phase, bytes, attempt, error?}]}` | `stale_revision` |
| `download.pause` | `{job, source_id, attempt}` | `{job, phase, attempt}` | `stale_attempt`, `missing_download` |
| `download.resume` | `{job, source_id, attempt}` | `{job, phase, attempt}` (new serial, D34) | `stale_attempt`, `missing_download` |
| `download.cancel` | `{job, source_id, attempt}` | `{job, phase}` (noop `change: null` when terminal) | `stale_attempt` |
| `download.retry` | `{job, source_id}` | `{job, source_id, attempt}` (fresh attempt, same identities) | `missing_download`, `download_bound` |
| `download.remove` | `{job, source_id, attempt}` | `{job, phase}` — applies `Revoked` (unlinks `Source.Download` if published) then retires | `stale_attempt` |
| `download.event` | `{job, source_id, attempt, event, bytes?, error?}` | `{job, phase, bytes}` — host pump for native callbacks; stale/foreign events are silent noops | none (noop reply) |
| `download.restore` | `{job, source_id, item}` | `{job, source_id, phase: "published"}` — cold-start re-registration of a host-re-verified copy; links `Source.Download(source_id)` | `download_conflict` (`SourceConflict`) |

- **Identity minting:** the Flutter host mints globally unique canonical u64 `job` and `source_id` values
  (microsecond timestamp plus counter, checked against the durable download catalog and `offline-v1/files/`) and
  passes them to both Blood and the native adapter, exactly as `DownloadCoordinator.begin(job, source_id, item)`
  expects. Blood never reuses a session-local counter across restarts, because published files
  `offline-v1/files/<source_id>.bin` survive restarts; `download_conflict` refuses duplicate item/job/source
  identities. `download.restore` re-registers a published copy through `begin` + `Complete` + `Verified` so the
  core catalog link is reconstructed without trusting stale session tickets (D59). Published rows report their
  durable size from the host catalog rather than `DownloadCoordinator.bytes`. All ticket-refusing commands carry
  `source_id` so a mismatched ticket is refused as `stale_attempt`/`download_conflict` rather than acting on a
  different registration that reused `job`.

- **Justifications:** `pause`/`resume` exist because D34 and the core machine model them and native resume
  requires URL re-resolution anyway; the Pigeon `OfflineAction {cancel, retry, remove}` ([pigeons/playback.dart:298](../../../vehicoule/apps/flutter/pigeons/playback.dart:298)) maps onto
  `cancel`/`retry`/`remove`, pause/resume are exposed to UI later. `download.event` exists because the core
  machine is pure ("the host feeds events"); the Dart host pumps native events through it, throttling `progress`
  to ≤ 1/sec/job (UI progress comes from the native event channel directly, not the wire). `download.restore`
  exists because D59 expires live jobs on restart while published files persist.
- **Events/revisions:** phase transitions (`started`, `published`, `failed`, `cancelled`, `revoked`) emit one
  wire event `kind: "download"` `{job, phase, item}` with increasing `seq`; a `download_revision` counter (same
  pattern as `queue_revision`, [app/wire_session.blood:22](../app/wire_session.blood:22)) increments on every mutation and fences `download.list` continuations
  (`stale_revision`, D57 pattern). Progress never emits wire events.
- **New refusal codes** extend `ReplyRefusal` ([app/wire_reply.blood:4](../app/wire_reply.blood:4)): `StaleAttempt`, `MissingDownload`, `DownloadBound`,
  `DownloadConflict`, `InvalidItem`.
- **Persistence/recovery — explicit version note:** all `download.*` ops are classified **non-mutating for the
  durable bridge** (like `lyrics.project`): no SQLite v5 checkpoint write, no schema change. Live job state is
  session-scoped and expires on restart per D59; durability of published copies lives in the host catalog
  (section 4) + `offline-v1/files/`. This note must be recorded in [docs/core/api-v1.md](../core/api-v1.md), [docs/core/downloads.md](../core/downloads.md) and [docs/DECISIONS.md](../DECISIONS.md) (D59 addendum) when
  implemented.
- **Decode/encode placement:** new `app/wire_downloads.blood` mirroring `app/wire_lyrics.blood` (strict decode
  via `wire_validate_object`/`wire_u64`, dispatch hook in `WireSession.dispatch`, reply encoders in the same
  file), keeping `app/wire_command.blood`/`app/wire_reply.blood` core paths untouched like the Wave-4 extension
  routing ([app/wire_extensions.blood:1-12](../app/wire_extensions.blood:1)).

## 4. Dart SDK and Flutter host wiring

**SDK** ([sdk/lib/src/client.dart](../sdk/lib/src/client.dart), [sdk/lib/src/wire.dart](../sdk/lib/src/wire.dart)):

- Types: `DownloadPhase`, `DownloadAttemptRef {job, serial}`, `DownloadJobRow {job, sourceId, item: ItemRef,
  phase, bytes, attempt, error?}`, `DownloadPageResult {revision, total, hasMore, rows}`, `DownloadStartResult
  {job, sourceId, attempt}` — all u64 fields as canonical decimal strings (D61), decoded by new strict
  validators in `wire.dart` mirroring the existing result parsers.
- `BridgeClient` methods over `_send` ([client.dart:2459](../sdk/lib/src/client.dart:2459)): `startDownload`, `listDownloads({start, limit, revision})`,
  `pauseDownload`, `resumeDownload`, `cancelDownload`, `retryDownload`, `removeDownload`, `restoreDownload`, and
  `pumpDownloadEvent(...)` for the host event pump. Refusals surface as `BridgeRefusedException` with the new
  codes; reply shapes are validated in `check` callbacks like `projectLyrics` ([client.dart:1245](../sdk/lib/src/client.dart:1245)).

**Flutter host** (`../vehicoule/apps/flutter`):

- New `lib/blood/download_client.dart`: typed adapter over `org.vehicoule/blood_downloads` + `_events`,
  validating replies defensively like `LocalAudioPicker.pick` ([local_audio_import.dart:113](../../../vehicoule/apps/flutter/lib/blood/local_audio_import.dart:113)) — canonical-u64 regexes, state enums, and
  rejection of any reply containing `url`/`headers`/path keys. It orchestrates the two-sided flows: start =
  `BridgeClient.startDownload` → native `startDownload` with the minted `{job, attempt, sourceId}`; resume =
  native `pauseDownload` → `download.pause` → `download.resume` (new serial) → native `resumeDownload` with the
  new attempt; remove = `download.remove` (revokes + retires) → native `removeDownload`. Native events are
  pumped to `download.event` (progress throttled ≤ 1/sec/job, terminal immediate).
- `_BloodPlaybackApi.offlinePage` ([blood_playback_api.dart:713](../../../vehicoule/apps/flutter/lib/blood/blood_playback_api.dart:713)) maps `download.list` rows + host catalog to Pigeon `OfflineEntry` ([pigeons/playback.dart:300](../../../vehicoule/apps/flutter/pigeons/playback.dart:300)):
  `id` = jobId, `version` = attempt serial, `status` = phase → `OfflineStatus`, `downloadedBytes`/`totalBytes`
  (nullable until measured — host-measured, possibly unknown mid-transfer), `playable` = published +
  catalog-verified, `canCancel`/`canRetry`/`canRemove` from phase; `transfers: true` lists unfinished jobs,
  `false` lists published copies. `manageDownload` ([blood_playback_api.dart:719](../../../vehicoule/apps/flutter/lib/blood/blood_playback_api.dart:719)) maps `OfflineAction` to the orchestrated flows above,
  fencing on the download revision.
- **Playback of verified copies:** `_playTrackAudio` ([blood_host.dart:1349](../../../vehicoule/apps/flutter/lib/blood/blood_host.dart:1349)) first checks the download catalog for a published
  copy of the track and routes to `LocalAudioPort.playLocal(localFileId: sourceId)` ([blood_audio_bridge.dart:182](../../../vehicoule/apps/flutter/lib/blood/blood_audio_bridge.dart:182)) — the same native
  resolver path as local imports (canonical u64, owned regular file under `offline-v1/files`, no
  symlink/traversal, **no provider fallback**). Remote playback is unchanged.
- **Origin stamping:** `_buildTrack` already accepts `downloadId` ([blood_host.dart:1698](../../../vehicoule/apps/flutter/lib/blood/blood_host.dart:1698)) but nothing sets it (music-media-gaps
  P3); download entries pass `downloadId: jobId` so `DownloadsFlow._trackForEntry` ([downloads_flow.dart:150](../../../vehicoule/apps/flutter/lib/downloads/downloads_flow.dart:150)) stamps it as the
  exclusive playback origin.
- **Relation to the local-import catalog:** extend `local_audio_catalog.json` ([blood_host.dart:1263](../../../vehicoule/apps/flutter/lib/blood/blood_host.dart:1263)) to schema v2 (v1 remains
  readable) with `origin: "local-import"|"provider-download"`, plus `downloadId`, `pluginId`, `providerId`,
  `sha256`, `size` for downloads. Local picks keep the existing invariant (no provider identities attached);
  downloads must persist `pluginId`/`providerId` because retry after URL expiry needs them for re-resolution.
  Provider downloads **bypass `OfflineStore` byte injection** ([offline_store.dart:54](../../../vehicoule/apps/flutter/lib/blood/offline_store.dart:54)) — the native adapter writes `offline-v1`
  files directly; `OfflineStore` remains the local-import path (dual-writer question listed as open).

## 5. Test and delivery plan

**Tests** (all offline, loopback/synthetic only):

- Pure Blood: extend [core/downloads_tests.blood](../core/downloads_tests.blood) (`Unsupported` error, restore path) and [app/download_coordinator_tests.blood](../app/download_coordinator_tests.blood) (retry-on-dead, bound, restore conflict);
  new `app/wire_downloads_tests.blood` (strict decode, 4096-byte bound, canonical u64, refusals, stale-attempt
  fencing, revision fencing, event pump noops); extend [app/offline_journey_tests.blood](../app/offline_journey_tests.blood) with a provider-download journey (start → progress →
  complete → verified → play copy → revoke → stream fallback → restart expiry per D59).
- Dart SDK: new `probes/bridge/downloads_test.dart` scripted exchanges (pattern of [lyrics_project_test.dart](../probes/bridge/lyrics_project_test.dart)) covering every op,
  refusal, malformed reply and stale attempt; extend [probes/bridge/fixtures/v1.json](../probes/bridge/fixtures/v1.json) and `replay.sh` counts; update [docs/core/api-v1.md](../core/api-v1.md).
- Flutter host: new `test/blood_downloads_test.dart` (channel reply validation incl. URL-key rejection, pump
  throttling, `offlinePage`/`manageDownload` mapping, `downloadId` stamping, cold-start reconcile with a fake
  native channel), plus host restart tests mirroring [blood_host_local_audio_test.dart](../../../vehicoule/apps/flutter/test/blood_host_local_audio_test.dart).
- Native loopback HTTP (pattern of [DownloadFallbackCheck.java](../probes/media/android/DownloadFallbackCheck.java) and [publication.blood](../probes/media/publication.blood)): macOS `RunnerTests.swift` and Android `BloodDownloadsTest.kt`
  suites covering 200 full, 206 Range resume, truncated body, 403 (single re-resolve then fail), 429 with
  `Retry-After` (bounded pause), expired URL (refused pre-transfer), tamper (post-transfer byte flip →
  `digest_mismatch`, no publication; tampered published file at restart → revoked), segmented stream refusal
  (zero bytes), pause/resume with URL re-resolution (fresh grant; Range ignored → restart from zero with fresh
  attempt), cancel/remove/retry idempotence, quota exceeded, stalled-server timeout, exclusive-rename collision
  (concurrent publisher keeps its file), cold-restart reconciliation.

**Milestones (4 PR-sized):**

1. **Blood core + wire:** `DownloadError.Unsupported`, `app/wire_downloads.blood`, wire-session
   coordinator/catalog fields, all nine ops, refusal codes, tests, docs (`api-v1.md`, `downloads.md`, D59
   addendum in `DECISIONS.md`), replay fixtures. No Flutter/native changes.
2. **Dart SDK:** `BridgeClient` download methods, types, `wire.dart` validators, scripted tests.
3. **Native adapters:** `BloodDownloads.kt` + `BloodDownloads.swift`, channel registration, loopback suites on
   both platforms (split macOS/Android into two PRs if review size demands → 5 PRs total).
4. **Flutter host:** `download_client.dart`, `offlinePage`/`manageDownload`, `_playTrackAudio` verified-copy
   preference, catalog v2 + origin stamping, Downloads UI population, host tests.

**Open questions (recommended defaults in parentheses):**

1. Provider-misbehavior trust: host-measured digests do not detect wrong bytes served over valid HTTPS; accept for
   v1 (recommended: accept; contract v2 digest field is a sibling-repo follow-up).
2. Registry persistence location (recommended: host `downloads_catalog.json` v1; Blood keeps only live session
   registrations and rebuilds via `download.restore`; checkpoint v6 later only if cross-device sync needs it).
3. `OfflineStore` dual-writer (recommended: keep `OfflineStore` for local imports; the native download adapter owns
   `offline-v1/downloads/` and uniquely named `files/` entries, with one shared `files/` directory and no ID reuse).
4. Copies page composition (recommended: `OfflinePage` lists provider downloads; local imports stay in Local files
   and Recent imports).
5. Quota defaults (recommended: 256 MiB per file, 2 GiB total across `offline-v1`, configurable constant).
6. Resume validator absence (recommended: Range resume only with exact `Content-Range` start match; otherwise
   restart from zero in the same resumed attempt; no ETag requirement for v1).
7. Exclusive rename on Android < API 30 (recommended: serialize publication under one native lock, fail closed when
   the target exists, and use `File.renameTo` on the same filesystem; API 30+ keeps `RENAME_NOREPLACE`).
8. Authorization scope of `download.start` (recommended: explicit user gesture on any resolved track; the host
   persists `pluginId`/`providerId` for retry/re-resolution).
9. Video/books downloads: out of scope — no signed guest declares them; `OfflineUniverse` reserved.
