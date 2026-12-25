# Provider guest audit — YTM and LRCLIB

Baselines per [inventory](../inventory.md): `vehicoule` @ fdbb0820, `vehicoule-plugins` @ 5e7bdd4, `vehicoule-blood` @ 7f1ceca. Paths below are checkout-qualified. Evidence is code inspection plus existing tests/fixtures; nothing was executed. Wasm guest format (Extism ABI, single `vehicoule_invoke` export, JSON envelopes, `extism:host/env`-only imports, wasm32 no WASI — `vehicoule-plugins/contract/CONTRACT.md` §2) is retained as the target format.

Inspected: both guest crates in full (`plugins/ytm/src/{lib,catalog,web_recovery}.rs`, `plugins/lrclib/src/lib.rs`), `contract/CONTRACT.md`, `conformance/runner/src/main.rs`, both `recorded.json` fixtures, `catalog/index.json`; host side `vehicoule/crates/vehicoule-plugins-host/src/{lib,runtime}.rs`, `vehicoule-plugin-gateway/src/lib.rs`, `vehicoule-core/src/{matcher,catalog,error}.rs`, `vehicoule-core/src/playback/resolver.rs`, `vehicoule-ffi/src/{lib,types}.rs`; client side `apps/flutter/lib/main.dart`, `player/lyrics_pane.dart`, `android/.../PlaybackSession.kt`, `MainActivity.kt`; Blood side `core/catalog.blood`, `core/identity.blood`, `probes/wasm/`.

## Observed behavior matrix

| Workflow | Guest entry (vehicoule-plugins) | Host path (vehicoule) | Offline coverage |
| --- | --- | --- | --- |
| YTM search | `handle_search` → `innertube_search`, `validate_search_input` rejects universe≠music/kind≠track pre-network (`plugins/ytm/src/lib.rs`) | `PluginRuntimeGateway.search` (`crates/vehicoule-plugin-gateway/src/lib.rs`) → `CatalogService` unified search (`crates/vehicoule-core/src/catalog.rs`) | 4 recorded search exchanges (`conformance/fixtures/ytm/recorded.json`); runner: 1 success check |
| YTM candidates | `handle_candidates` → `run_candidates_with`: primary Songs query + ≤4 bounded fallbacks (ISRC, secondary artist, album, locale, reserved Videos), plausibility guards (±15 s, karaoke/live/secondary artist), `merge_candidates` round-robin; `verification_only` → `web_recovery::search` tagging `requires_audio_verification` (`plugins/ytm/src/web_recovery.rs`) | `rank_candidates`/`apply_audio_verification` (`crates/vehicoule-core/src/matcher.rs`); `resolve_web_recovery` (`crates/vehicoule-core/src/playback/resolver.rs:432,572`) requires `ctx.audio_verifier` | Unit tests with mock HTTP (22 in `lib.rs`, 3 in `web_recovery.rs`); 2 video fixtures; runner: 1 success check; no Wasm-level error fixture |
| YTM resolve | `handle_resolve`: VISIONOS then ANDROID_VR on any non-`rate_limited` error; visitorData from `/sw.js_data` cached in-instance, refreshed once on LOGIN_REQUIRED/HTTP_400/403 (`resolve_with_ops`, `should_refresh_visitor_data`); streams sorted bitrate desc, webm/opus preferred (`parse_player_response`) | `PluginRuntimeGateway.resolve`; grant/activation checks in `resolver.rs` | Runner: 1 success check (both clients recorded); refresh/failure paths unit-tested only |
| YTM lyricsSearch | `handle_lyrics_search` (Songs search on lyric query) | `CatalogService` `lyric_matches` (`catalog.rs:306-352`) | 2 recorded exchanges; no runner check |
| YTM catalog (wire 1.1) | `catalog::handle_catalog_home/album/artist/playlist` (`plugins/ytm/src/catalog.rs:1890-1918`), gated by `supports_catalog` | `CatalogService.catalog_home`/`collect_home_shelves` | 4 recorded browse exchanges; runner: 4 success checks + 1.0-rejection checks |
| YTM warmUp | `handle_warm_up` (pre-exercises codecs, fetches visitorData) | none (lifecycle) | Unit test only |
| LRCLIB lyrics | `handle_lyrics_with` (`plugins/lrclib/src/lib.rs`): GET `/api/get` with title + **first artist only** (+album, duration 1..=3600 s), one retry without album on 404; guards in `record_to_output` (title, artist/collaboration credit, ±2 s duration); `map_lrclib_error`: 404→`no_match`, 429→`rate_limited`+Retry-After, 400→`unsupported_format`, 401/403→`unavailable`, 5xx→`transient` | `CatalogService.fetch_lyrics`/`lyrics_for_item` (`catalog.rs:410-460`) → `vehicoule-ffi` `fetch_lyrics` (`crates/vehicoule-ffi/src/lib.rs:2383`) | 5 recorded exchanges; runner: 2 checks (found, synthesized 404); album-retry pair never driven (G1) |
| Failure mapping | guest envelope → `HostError::Domain` (`crates/vehicoule-plugins-host/src/runtime.rs`, `invoke_typed_on_instance`) → `CoreError::Provider` (gateway `map_host_error`) → `FfiError::Plugin` (`crates/vehicoule-ffi/src/types.rs:122`) → `LyricsStatus` (`apps/flutter/android/app/src/main/kotlin/org/vehicoule/flutter/PlaybackSession.kt:1308-1345`) → Dart `main.dart _runLyricsFetch` | — | Dart UI states tested with fake readers only (`apps/flutter/test/lyrics_real_test.dart`) |
| Dart lyrics UI | n/a (client) | `PlaybackSession.fetchLyrics` (`PlaybackSession.kt:977`) rechecks current track before/after FFI; `main.dart _requestLyrics` (`:425-445`) sequences fetches per track and retries only FAILED/OFFLINE/UNAVAILABLE states | `apps/flutter/test/lyrics_real_test.dart` covers all five `LyricsStatus` render states with fake readers; no test drives a real guest |

LRCLIB implements only `manifest` + `lyrics`; every other method returns `unsupported_format` (`invoke_bytes_with`). YTM implements no `lyrics` method (owned by LRCLIB). Signed catalog (`vehicoule-plugins/catalog/index.json`): `org.vehicoule.ytm` 0.4.1 (contract 1.1), `org.vehicoule.lrclib` 0.3.0 (contract 1.0).

## Verified gaps (confirmed by code reading; nothing executed)

- **G1** — LRCLIB album-retry fixture pair (404 with album → 200 without album, `conformance/fixtures/lrclib/recorded.json` exchanges 4-5) is never driven: the runner's two lyrics calls miss it and no unit test covers the `handle_lyrics_with` NotFound-with-album retry.
- **G2** — No Wasm-level conformance fixture for any YTM error path (429/5xx, malformed body, UNPLAYABLE, LOGIN_REQUIRED, visitorData refresh, web recovery). These exist only as native unit tests with mock HTTP; the runner exercises success paths only (LRCLIB's miss uses a synthesized empty-body 404, not the recorded `TrackNotFound` body).
- **G3** — Provider error semantics collapse at the UniFFI boundary: `CoreError::Provider(e) => FfiError::Plugin` (`types.rs:122`) drops `providerCode` and `retryAfterMs`. Kotlin maps `Plugin`→`FAILED` but core `NoMatch`/`NoActiveProvider`→`UNAVAILABLE` (`PlaybackSession.kt:1319`): a guest `no_match` (LRCLIB 404) surfaces as FAILED, and 429 retry-after never reaches UI backoff.
- **G4** — `CatalogService.fetch_lyrics` error precedence (`matches!(last_err, Some(CoreError::NoMatch))`, `catalog.rs` fetch loop) cannot match guest `no_match`, which arrives wrapped as `CoreError::Provider`; with several lyrics providers the first error wins regardless of kind.
- **G5** — No Blood-side provider integration exists: `vehicoule-blood` has no guest host or provider adapter; `core/catalog.blood:8-57` only models `Source.Stream { provider, entry }`, `Catalog.set_enabled`, `Catalog.resolve`. Confirmed by `docs/STATUS.md`.

## Suspected risks (behavioral; need execution to confirm)

- **R1** — LRCLIB queries only `input.artists.first()`; multi-artist tracks risk `ARTIST_MISMATCH`. No test with `artists.len() > 1`.
- **R2** — YTM visitorData cache (static `VISITOR_DATA` mutex) depends on host instance pooling (`runtime.rs` `slot.pool`); behavior across instance recreation is untested at Wasm level.
- **R3** — Audio verification for `requires_audio_verification` candidates needs a configured `ctx.audio_verifier` (`resolver.rs:432`); production wiring of a real verifier is not evidenced here.
- **R4** — YTM resolve retries with ANDROID_VR on any non-rate-limited VISIONOS error, including malformed payloads, doubling upstream calls on changed-response defects.

## Legacy defects not to copy into Blood

- **D1 (G3)** — Collapsing typed provider errors into one opaque failure at the bridge boundary; keep contract codes, `providerCode` and `retryAfterMs` distinct end to end.
- **D2 (G4)** — Error-precedence checks that compare against a core variant the gateway never produces for guest errors.
- **D3** — Treating a malformed upstream payload as an empty result; both guests correctly map it to `transient` (e.g. `SEARCH_MALFORMED`, `PLAYER_MALFORMED`) — preserve that discipline in any new guest or adapter.
- **D4** — Guest-side winner-picking: CONTRACT.md §3 puts matching/ranking in the host; YTM's plausibility guards only order/bound candidates. Blood must keep `Catalog.link` gated on established equivalence (`core/identity.blood`), not on title similarity.

## Desired corrections, owning layer, acceptance scenarios

| # | Correction | Owning layer | Deterministic acceptance scenario (incl. errors) |
| --- | --- | --- | --- |
| C1 | Add recorded error-path fixtures and runner checks | `vehicoule-plugins/conformance` | `cargo run -p vehicoule-conformance` passes with new exchanges: 429+Retry-After→`rate_limited` with `retryAfterMs`; 5xx→`transient`; malformed search body→`transient`/`SEARCH_MALFORMED` (never empty ok); resolve UNPLAYABLE→`unavailable`; LOGIN_REQUIRED→exactly one visitorData refresh then retry |
| C2 | Drive the LRCLIB album-retry pair | `vehicoule-plugins/plugins/lrclib` + runner | lyrics with album→404 then without-album→200 returns lyrics; both 404→`no_match` with `providerCode` `TrackNotFound` |
| C3 | Keep provider errors typed across the host bridge (do not copy G3) | `vehicoule-blood` host adapter + `app/` | Adapter tests with a fake guest: `no_match`→lyrics state unavailable, saved item stays visible; 429 with `retryAfterMs=12000`→retry scheduled ≥12 s later; transport offline→offline state; provider disabled mid-call→revoked, saved item intact (VISION.md) |
| C4 | Fix or re-specify multi-provider lyrics error precedence (G4) | `vehicoule` `crates/vehicoule-core/src/catalog.rs`, then mirror in Blood app | Two fake lyrics providers: first `transient`, second `no_match`→final outcome is `no_match` (or an explicitly documented order), asserted deterministically |
| C5 | Retain the Wasm guest format and host preflight | `vehicoule-plugins/contract` + `vehicoule-blood/probes/wasm` | Any Blood guest host rejects non-`extism:host/env` imports, missing `vehicoule_invoke`, start sections (same checks as `vehicoule-plugins-host/src/preflight.rs`); `probes/wasm/check.mjs` keeps passing; host owns matching/ranking — guests never pick a single winner (CONTRACT.md §3), and `core/catalog.blood` `Catalog.link` happens only after equivalence per `core/identity.blood` |
