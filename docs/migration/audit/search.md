# Search audit — federation, paging, dedup, stale results, partial failures

Scope: M1 trace of the search journey (ROADMAP.md M2 exit: "search … with deterministic adapters"). Checkouts per migration/inventory.md: `vehicoule` @ fdbb082 (Rust/Dart reference), `vehicoule-plugins` @ 5e7bdd4 (contract, guests), `vehicoule-blood` @ aa716b5 (target). Paths are prefixed by checkout. Wasm guest format is retained (vehicoule-blood/docs/DECISIONS.md D28); corrections must stay additive within contract major 1.

## Observed behavior matrix

| Area | Reference behavior (path:symbol) | Evidence | Blood today |
| --- | --- | --- | --- |
| Contract | `search` in `{query, universe?, kind?, limit? 1..50 default 10, locale?}` → `{query, items[]}`; **no continuation field**, unlike `catalogHome`/`catalogPlaylist` | vehicoule-plugins/contract/schemas/search.schema.json; CONTRACT.md §5 | n/a (host pins contract) |
| Errors | `no_match`, `unavailable`, `offline`, `rate_limited`, `transient`, `unsupported_format`, host-owned `plugin_failure`; malformed upstream payload = `transient` (e.g. `SEARCH_MALFORMED`), never an empty result | vehicoule-plugins/contract/CONTRACT.md §4; plugins/ytm/src/lib.rs:942 `parse_search_response` | n/a |
| Guests | Only `org.vehicoule.ytm` 0.4.1 declares `search` (music/track only; other universe/kind → `unsupported_format` pre-network); LRCLIB 0.3.0 declares `lyrics` only | vehicoule-plugins/plugins/ytm/manifest.json, src/lib.rs:2355 `validate_search_input`; plugins/lrclib/manifest.json | n/a |
| Federation | `CatalogService::search_unified` fans out concurrently (JoinSet) to local FTS5 + all active `search` providers supporting the universe + optional `lyrics-search`; merge is concatenation in deterministic `active_providers()` order, not relevance-interleaved | vehicoule/crates/vehicoule-core/src/catalog.rs:79; test :1746 | none (no search in core/ or app/) |
| Partial failure | Per-provider error → `failed_providers` entry, other results still returned; `Revoked`/`Cancelled` abort the whole search; local FTS storage error aborts everything | catalog.rs:257-273, :186-228; test :1375 `search_unified_resilient_to_partial_provider_failure` | none |
| Dedup | (a) `seen_refs` on `(plugin_id, provider_id)` — within-provider only, **no cross-provider dedup**; (b) vs library via `find_by_provider_ref(plugin_id, RefRole::Catalog, …)` only when the item is also in the current FTS result set | catalog.rs:256-263, :279-304; test :1224 `…_with_dedup` | core/catalog.blood `Catalog.link` fails on `SourceConflict`; identity in core/identity.blood |
| Save hit | `save_search_hit` requires the provider still active with `search` cap, else `NoActiveProvider`; ingest merges by `(plugin_id, role, provider_item_id)` preserving `liked` — idempotent per provider ref, not per recording | catalog.rs:746; vehicoule/crates/vehicoule-core/src/db.rs:896 `ingest_provider_item_with_extra`; test catalog.rs `concurrent_ingestion_returns_single_media_id…` | app/application.blood `Application.save` |
| Paging | None anywhere: contract has no cursor; FTS `search_fts` is `LIMIT` only (bm25 order); Pigeon `SearchApi.searchUnified/searchLocal` carry no limit/offset while every other list API in the same file pages (`offset, limit`) | vehicoule/crates/vehicoule-core/src/db.rs:3276; vehicoule/apps/flutter/pigeons/playback.dart:686 vs :366-420 | none |
| Stale results | Double fencing: FFI `search_unified` keeps one `active_search` slot, new call cancels previous (`CallCancel`), generation-checked cleanup; Dart `UnifiedSearchController._generation` discards any late reply | vehicoule/crates/vehicoule-ffi/src/lib.rs:183, :2207-2261; vehicoule/apps/flutter/lib/search/search_controller.dart; tests apps/flutter/test/search_test.dart:175,257; catalog.rs:2309 | app reports `Change`s; "stale callbacks return `None`" (docs/ARCHITECTURE.md) |
| Kind filter | `kind` hint forwarded to plugins, applied to FTS, and re-enforced as post-filter on local+remote ("plugins may ignore the hint") | catalog.rs:329-346; test :2099 | none |
| Locale | Core hardcodes `locale: None` in `SearchInput`; YTM supports `hl` but never receives it | catalog.rs:136-142; plugins/ytm/src/lib.rs:895 | none |

## Verified gaps

1. **No paging on any search layer** (contract, FTS, Pigeon bridge) — contrast with paged catalog/list APIs. Blocks bounded browsing of large result sets (ROADMAP M3).
2. **Blood has no search at all** — no symbol in vehicoule-blood/core/ or app/ matches search; the whole M2 journey is undesigned.
3. **Locale never threaded** from settings to guests (catalog.rs:141 `locale: None`).

## Suspected risks (code inspection, not test-verified)

4. **Cross-provider duplicates**: same recording from two providers yields two remote hits, and saving both creates two library items (merge key is the provider ref, not recording identity) — tension with VISION.md "recording identity across providers" and ARCHITECTURE.md "link sources only after establishing equivalence".
5. **Kind rejection misreported as failure**: core forwards `kind` to every `search` provider; YTM rejects non-track kinds with `unsupported_format`, so a kind=albums search lands YTM in `failed_providers` (user-visible banner) instead of skipping it. Capabilities declare no kind granularity, so core cannot pre-filter today.
6. **Query-dependent local dedup**: a saved item not matched by the current FTS query (bm25/limit cut) still appears as a remote hit.
7. **Blank-query asymmetry**: Dart guards `hasQuery` (trim non-empty) client-side; core does not re-validate, and FTS `sanitize_fts_query` (db.rs:4512) silently returns empty for punctuation-only queries while guests receive the raw string.
8. **Bridge threading unverified**: FFI `search_unified` runs `tokio.block_on` inside the Pigeon `@async` handler; behavior under two concurrent client calls is untested.

## Desired corrections (owning layer)

- **Contract (vehicoule-plugins)**: keep Wasm guests and major 1; if paging is required, add optional `continuation` to `search` in a future minor (1.2+), mirroring `catalogHome` — additive per CONTRACT.md §1. Until then document single-page search, limit ≤ 50.
- **Core (vehicoule-blood/core/)**: unified search over local library + enabled providers in deterministic provider order; per-provider failure collection; abort on revocation/cancel; dedup within provider by `providerId`, against library by established `Recording` identity (not by FTS match); post-filter on `kind`.
- **App (vehicoule-blood/app/)**: search action with request generation (stale replies return no `Change`); blank-query rejection before any provider call; idempotent save-hit keyed by `(provider, providerId)` that establishes equivalence before `Catalog.link`.
- **Host adapter**: one cancellable call per provider per search; thread `locale` from settings; enforce contract error mapping incl. `transient` for malformed upstream payloads.

## Deterministic acceptance scenarios

1. Two fake providers A, B + local fixture: merged order = local (ranked), then A items, then B items; identical across repeated runs.
2. A fails `transient`, B succeeds → B items returned, `failedProviders = [A]`; local store error → whole search fails with that error; A returns `Revoked` mid-flight → whole search aborts `Revoked`.
3. Slow gen-1 search, then gen-2 search; late gen-1 reply → discarded, no state change; new search cancels the previous in-flight call.
4. Provider returns the same `providerId` twice → one hit; saved item matching the query → local only; saved item not matching the query → decide target (risk 6), test the decision.
5. Provider ignores `kind` hint → mismatched items post-filtered; provider rejects `kind` with `unsupported_format` → assert the chosen behavior (risk 5, open decision).
6. Save same hit twice → one library item, same id, `liked` preserved; save after provider disabled → `NoActiveProvider` error, no item created.
7. Blank/whitespace query → rejected before any provider call; punctuation-only query → defined local behavior, no silent divergence between local and remote.
8. Guest returns malformed upstream payload → `transient` with provider code, never an empty result; host deadline → `plugin_failure/timeout`; connectivity loss → `offline`.
9. If contract minor adds `continuation`: page 2 with valid token returns disjoint items; invalid token → `unsupported_format`.

## Open decisions

- Kind-capable provider filtering (risk 5) and cross-provider dedup policy (risk 4) need a DECISIONS.md entry before M2 implementation; do not copy the reference behavior blindly.
