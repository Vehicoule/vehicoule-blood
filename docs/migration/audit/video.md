# Video audit — films, series, episodes, cuts, audio/subtitle selection, resume

M1 journey trace for the video universe. Read-only inspection of source and tests; nothing was built or run. Path prefixes follow [inventory](../inventory.md): `vehicoule/` (Rust + Dart reference @`fdbb0820`), `vehicoule-plugins/` (contract @`5e7bdd44`), `vehicoule-blood/` (current). Line numbers cite those baselines.

## Observed behavior

| Area | Reference `vehicoule/` | Current `vehicoule-blood/` |
| --- | --- | --- |
| Identity | `MediaKind::{Movie, Episode, Series}` → `Universe::Video` (`crates/vehicoule-core/src/model.rs:41-63`); `CollectionKind::Series` (`model.rs:192`); no cut type, so two cuts of one film would be unrelated `MediaId`s | `Cut { id }` + `Item.Video { cut }` only (`core/identity.blood:8,14-17`); no film/series/episode items |
| Progress unit | `PlaybackProgress { media_id, position_ms, duration_ms, completed, updated_at_ms }` (`model.rs:244-250`); table `playback_progress` PRIMARY KEY `media_id` (`crates/vehicoule-core/src/db.rs:95-101`) — one row per item, no cut or track dimension | `Transport.videos: Map<Cut, u64>` (`core/sessions.blood:41`); persisted as `SessionData.videos`, version 1 (`core/sessions.blood:277-328`) |
| Resume on explicit play | `switch_track` calls `start_load_index(index, false, 0, …)` (`crates/vehicoule-core/src/playback/coordinator.rs:1212-1229`): starts at 0; saved position applied only via `restore_session` (`coordinator.rs:706`), `play()` (`coordinator.rs:1186-1190`) or error retry (`coordinator.rs:1497`) | `play_video(cut)` resumes from `video_ms(cut)` (`core/sessions.blood:100,120`); asserted in `core/sessions_tests.blood:25-80` and `core/session_storage_tests.blood:14-27` |
| Completion | `completed` flag persisted by `flush_current_progress` (`coordinator.rs:1637-1673`) | video end deletes the cut's progress, returns `.Stopped`, never auto-advances or resumes music (`core/sessions.blood:150-160`; test `core/sessions_tests.blood:97`) |
| Audio/subtitle selection | none: `PlaybackBackend` has no track methods (`crates/vehicoule-core/src/playback/mod.rs:119-146`); `PlaybackSource` carries no track params (`mod.rs:38-51`); Android `apps/android/playback/src/main/java/org/vehicoule/playback/Media3PlayerBridge.kt` and mpv `crates/vehicoule-playback-desktop/src/backend.rs:472` expose none | none: `Playing.Video { cut }` only (`core/sessions.blood:17-19`) |
| Plugin contract | universe `"video"` declared (`vehicoule-plugins/contract/CONTRACT.md:37-39`) but every method is music-shaped (§5, line 104); `contract/schemas/search.schema.json:27,64` kind enum is `["track","album","artist","playlist","video","book"]` — one generic kind; no cut/episode/season/track-list method; guests `plugins/ytm`, `plugins/lrclib` are music-only (`conformance/fixtures/ytm/videos-*.json` are YTM music `videoId`s, not video-universe fixtures) | host integration not started (ROADMAP M5) |
| Dart UI | no video screens; video only as `SearchUniverse.video` (`apps/flutter/lib/search/search_models.dart:16`); Pigeon `Track` has no position field (`apps/flutter/lib/playback.g.dart:334`) and `HostHomeSnapshot.resumeItems: List<Track>` (`playback.g.dart:2766`) drops the progress carried by UniFFI `FfiHomeResumeEntry` (`crates/vehicoule-ffi/src/types.rs:822-826`) at `apps/flutter/lib/home/pigeon_home_gateway.dart:109`; `PlaybackCommand.positionMs` is set only for explicit seeks (`apps/flutter/lib/main.dart:797`) | no UI yet (M7/M8) |
| App layer | — | `Application.play_music` exists (`app/transport.blood:39`) but no `play_video` wrapper; tests call `Sessions.play_video` directly (`app/application_tests.blood:86-101`); `Metadata` is keyed by `Recording` only (`core/metadata.blood`); playlists hold `Recording` only (`core/library.blood`); `Catalog`/`availability` are item-generic (`core/catalog.blood`, `app/availability.blood`) |

## Verified gaps vs suspected risks

Verified by code inspection and existing tests (no execution):

| # | Finding | Evidence |
| --- | --- | --- |
| G1 | No film/series/episode/season identity or hierarchy in either implementation; Blood models only the cut | rows above; target in `docs/VISION.md` and `docs/ARCHITECTURE.md:28` ("Give a different cut its own ID") |
| G2 | No audio/subtitle track selection in any layer (backend trait, contract, UI, Blood) | rows above; `docs/ARCHITECTURE.md:28` requires sharing progress across audio tracks on one timeline |
| G3 | Reference resume defect: explicit play of a saved item starts at 0, and per-item progress never reaches Dart (dropped at the Pigeon boundary) | `coordinator.rs:1229`, `playback.g.dart:2766`, `pigeon_home_gateway.dart:109` |
| G4 | The contract cannot express video: no cuts, episodes, seasons, audio or subtitle tracks in any method or schema | `CONTRACT.md` §5, `contract/schemas/search.schema.json` |
| G5 | Blood app boundary has no video action, no video metadata and no series collections; video is tested only at core level | `app/transport.blood`, `core/metadata.blood`, `core/sessions_tests.blood` |
| G6 | Behavior difference on completion: the reference keeps a `completed` flag, Blood deletes the row, so no watched state survives restart | `coordinator.rs:1637-1673` vs `core/sessions.blood:156-159`; archived release criteria list watched state (`docs/archive/PLAN.md`) |

Suspected risks (inspection only, not executed):

| # | Risk | Basis |
| --- | --- | --- |
| R1 | Rust `upsert_progress_conn` is last-writer-wins on `updated_at_ms` (`db.rs:4471-4480`); a stale writer can overwrite newer progress | code inspection |
| R2 | Blood `Sessions.decode` accepts any `ms` (no duration is known at decode); clamping would be a host duty | `core/sessions.blood:368-371` |
| R3 | mpv/Media3 support track selection natively but the host boundary cannot express it; M5 integration risk | `playback/mod.rs:119-146` |

## Desired corrections

The Wasm guest format is retained: provider-facing changes belong to the pinned contract in `vehicoule-plugins` under the wire 1.x minor rules (`CONTRACT.md` §1), not to a new delivery mechanism.

| # | Correction | Owning layer | Deterministic acceptance (including errors) |
| --- | --- | --- | --- |
| C1 | Keep per-cut progress as the resume unit; add film/series/episode identity above `Cut` only when a workflow needs it | core `core/identity.blood` | two cuts of one film keep independent positions across `encode`/`decode`; duplicate cut IDs in `SessionData.videos` fail `InvalidSession` (already asserted in `core/session_invalid_tests.blood:50`) |
| C2 | Model audio/subtitle selection as load-scoped session state sharing the cut's timeline position | core `core/sessions.blood` + app `app/transport.blood` | switching audio track mid-load keeps `position_ms`; position/end events for the retired load return `false`/`Ignored` (pattern `core/sessions.blood:124-146`); a track selection on a non-video or retired load changes nothing |
| C3 | Add `Application.play_video` mirroring `play_music` | app `app/transport.blood:39` | returns `Playback` with a fresh load; stale `position`/`ended` for the previous load return `.None`/`.Ignored` (pattern `app/application_tests.blood:86-101`) |
| C4 | Do not copy the reference resume defect (G3): explicit play of a cut with saved progress starts at that position | app + host adapter | checkpoint at 61_000 ms, restore, `play_video(cut)` → `position_ms == 61_000` (core asserts this at `core/sessions_tests.blood:76-78`; add the same at the Application boundary) |
| C5 | Retain a completed/watched marker per cut instead of only deleting progress on end (G6); bump `SessionData.version` when adding the field | core `core/sessions.blood` + `storage/checkpoint.blood` | ended video clears the resume position but watched survives restore; old decoders reject the new payload (`deny_unknown_fields` at `core/sessions.blood:273-286`; version rule in `docs/ARCHITECTURE.md` persistence) |
| C6 | Extend `Metadata` beyond `Recording` for per-cut display fields when video rows need them | core `core/metadata.blood` | set/get by `Cut`; updating metadata neither saves the item nor alters progress |
| C7 | Video provider support (episode/season listing, audio/subtitle track lists) via new optional contract methods and conformance fixtures | `vehicoule-plugins` (contract + conformance) | a video guest answers `search` with movie/episode kinds; the host rejects unsupported kinds with `unsupported_format` before any network call (`search.schema.json` input description); fixtures live in `vehicoule-plugins`, not here |
