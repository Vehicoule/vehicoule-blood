# Audit: Wasm plugin contract 1.0/1.1 wire negotiation and capability gaps

Scope: wire negotiation, capability coverage for video/books, and compatible changes for the Blood client. Evidence from `vehicoule-plugins@5e7bdd4`, `vehicoule@fdbb082`, `vehicoule-blood@7f1ceca`. Paths are repo-relative; `VP` = `../vehicoule-plugins`, `V` = `../vehicoule`, `VB` = `../vehicoule-blood`.

## Observed behavior matrix

| # | Behavior | Evidence | Status |
|---|---|---|---|
| O1 | Host negotiates `1.<min(hostMinor, pluginMinor)>` at activation from the signed entry's `contractVersion` | `V/crates/vehicoule-plugins-host/src/runtime.rs:636-639` (`build_verified_slot`), `parse_contract_minor` at `:852` | Verified |
| O2 | Guest accepts same major + any minor `<=` its own; rejects other major, higher minor, non-canonical text with `unsupported_format` in a `"1.0"` envelope | `VP/crates/vehicoule-contract/src/lib.rs:127-151` (`negotiate_contract_version_for`, `minor_is_supported`), `FALLBACK_WIRE_VERSION` at `:10` | Verified |
| O3 | Host requires the response envelope `contractVersion` to exactly equal the negotiated version | `V/crates/vehicoule-plugins-host/src/runtime.rs:841-846` (`invoke_typed_on_instance`) | Verified |
| O4 | Guest rejects `plugin_failure` or any `subcode` from the wire; host synthesizes those | `V/crates/vehicoule-plugins-host/src/runtime.rs:856-862`; `VP/crates/vehicoule-contract/src/lib.rs:56-63` | Verified |
| O5 | Catalog methods (`catalogHome`/`Album`/`Artist`/`Playlist`) are gated to wire `1.1+`; a `1.0` request gets `unsupported_format` | `VP/plugins/ytm/src/lib.rs:2431-2452` (`supports_catalog`, `invoke_dispatch`); conformance `VP/conformance/runner/src/main.rs:1004-1022` | Verified |
| O6 | Plugins reject out-of-scope `universe`/`kind` in `search` before any network call | `VP/plugins/ytm/src/lib.rs:2355-2371` (`validate_search_input`); `VP/plugins/ytm/src/catalog.rs:66-68` | Verified |
| O7 | Only two plugins exist: `org.vehicoule.ytm` (music, wire 1.1) and `org.vehicoule.lrclib` (music, wire 1.0). No video or books plugin. | `VP/plugins/ytm/manifest.json`, `VP/plugins/lrclib/manifest.json` | Verified |

## Verified gaps

| # | Gap | Evidence | Owning layer |
|---|---|---|---|
| G1 | **Wrong error class for major mismatch.** `parse_contract_minor` rejects `major != "1"` at activation with `HostError::Preflight`, which `host_error_to_contract` maps to `plugin_failure/trap`. CONTRACT.md §4 classifies major mismatch as `unsupported_format`. | `V/crates/vehicoule-plugins-host/src/runtime.rs:852-872`, `:1093-1095` | Host (`vehicoule-plugins-host`) |
| G2 | **Manifest cross-check is partial.** `verify_manifest_matches_entry` compares only `id`, `version`, `contract_version` — not `universes` or `capabilities` — despite CONTRACT.md §3 requiring the host to cross-check the embedded manifest against the signed entry. A guest whose manifest declares different capabilities than its signed entry activates silently. | `V/crates/vehicoule-plugins-host/src/runtime.rs:889-908`; `VP/crates/vehicoule-contract/src/lib.rs:774-786` (`Manifest`) | Host (`vehicoule-plugins-host`) |
| G3 | **Fail-open on unrecognized universe.** `ProviderDescriptor.supports_universe` returns `true` when `universes` is empty; the gateway builds that list via `filter_map(Universe::parse)`, silently dropping unknown values. A signed entry with `universes: ["podcasts"]` yields `[]` and the plugin is selected for all universes. | `V/crates/vehicoule-core/src/gateway.rs:38-40`; `V/crates/vehicoule-plugin-gateway/src/lib.rs:56-66`; `V/crates/vehicoule-core/src/model.rs:28-35` (`Universe::parse`) | Core (`vehicoule-core`) + gateway |
| G4 | **No video stream detail.** `resolve` output `Stream` has no subtitle/caption tracks and no alternative audio tracks. VISION.md requires "Video keeps progress per cut across compatible audio and subtitle choices" — the wire format cannot express this. | `VP/contract/schemas/common.schema.json` (`stream`); `VP/crates/vehicoule-contract/src/lib.rs` (`Stream`); `VB/docs/VISION.md` | Contract (`vehicoule-plugins`) — requires a new minor |
| G5 | **No book content resolution.** No method resolves a book to a downloadable file (EPUB/PDF), table of contents, or edition/translation metadata. `candidates`/`TrackCandidate` and `catalogAlbum`/`catalogArtist`/`catalogPlaylist` are music-shaped (`artists[]`, `tracks[]`, `isrc?`). VISION.md requires edition/translation/fixed-page distinction. | `VP/contract/CONTRACT.md` §5; `VP/crates/vehicoule-contract/src/lib.rs` (`TrackCandidate`, `CatalogAlbumOutput`); `VB/docs/VISION.md`; `VB/core/reading.blood` (`Passage`, `Layout`) | Contract — requires a new minor |
| G6 | **Kind taxonomy drift across three layers.** `search.schema.json` kind enum: `track,album,artist,playlist,video,book`. `catalog.schema.json` `itemKind`: adds `channel,author,series`. Core `MediaKind`: `movie,episode,series,book,chapter,comic,article`. Wire `video`/`book` do not map 1:1 to core kinds. | `VP/contract/schemas/search.schema.json`; `VP/contract/schemas/catalog.schema.json:6-18`; `V/crates/vehicoule-core/src/model.rs:41-90` (`MediaKind`) | Contract + core — needs a documented mapping |

## Suspected risks (not yet reproduced)

| # | Risk | Evidence |
|---|---|---|
| R1 | **Conformance runner bypasses the negotiation downgrade path.** It sends `entry.contract_version` (the plugin's declared max) as the request version, not `min(host, plugin)`. The host's downgrade branch (host minor < plugin minor) is never exercised. Currently host=1.1 and ytm=1.1 coincide; they diverge when a plugin declares a higher minor than the host. | `VP/conformance/runner/src/main.rs:630` vs `V/crates/vehicoule-plugins-host/src/runtime.rs:639` |
| R2 | **Digit-cap asymmetry.** Guest-side `negotiate_contract_version_for` caps version parts at 9 digits; host-side `parse_contract_minor` has no digit cap and relies on `u32` parse overflow. Both fail closed but via different code paths with different messages. | `VP/crates/vehicoule-contract/src/lib.rs:133-136` vs `V/crates/vehicoule-plugins-host/src/runtime.rs:858-863` |

## Desired corrections and acceptance scenarios

| # | Correction | Owning layer | Acceptance scenario (deterministic) |
|---|---|---|---|
| C1 | Map major-mismatch at activation to `unsupported_format`, not `plugin_failure/trap`. | Host | Signed entry with `contractVersion: "2.0"` → activation fails; `host_error_to_contract` yields `code: "unsupported_format"`, not `plugin_failure`. |
| C2 | Extend `verify_manifest_matches_entry` to compare `universes` and `capabilities` between the guest manifest and the signed entry. | Host | Guest manifest with `capabilities: ["lyrics"]` but signed entry `["search"]` → activation rejected with `malformed_output`. |
| C3 | Make `supports_universe` fail closed: empty *parsed* list from a non-empty *declared* list means "no universe supported", not "all". Reject unknown universe strings at catalog verification. | Core + trust | Signed entry `universes: ["podcasts"]` → plugin never selected for `Universe::Video` or `Universe::Books` search/catalog. |
| C4 | Add a contract minor (1.2) with: `Stream` gains `subtitles[]` and `audioTracks[]`; new `catalogBook`/`catalogSeries` methods; a documented `itemKind` → `MediaKind` mapping table. | Contract (VP) | Conformance fixture: a video plugin returns `resolve` with two audio tracks and one subtitle track; host selects per VISION.md progress-per-cut rule. A books plugin returns `catalogBook` with edition/translation identifiers; Blood `Reading` keys progress by edition. |
| C5 | Conform the runner to send the negotiated `min(host, plugin)` version, and add a fixture plugin declaring a higher minor than the host to exercise the downgrade path. | Conformance (VP) | Runner sends `"1.0"` to a plugin declaring `"1.1"`; plugin answers in a `"1.0"` envelope; catalog methods rejected with `unsupported_format`. |
| C6 | Blood host adapter implements the same negotiation rule and fail-closed universe/capability filtering; do not copy G1–G3. | Blood host adapter (VB) | `VB/core/catalog.blood` `Catalog.resolve` skips a disabled provider's `Source::Stream`; a plugin with an unrecognized universe is never linked as a source. |

## Notes for the Blood client

- `VB/core/catalog.blood` uses device-local `Provider { id: u64 }` keys; the host resolves them to revocable handles. No plugin wire code exists in Blood yet — the contract, kernel and trust stay in `vehicoule-plugins` per `VB/docs/ARCHITECTURE.md` ("Providers").
- `VB/core/reading.blood` models `Passage { section, offset }` and `Layout { edition, id }` but nothing in contract 1.0/1.1 can supply edition identity, section structure, or layout identity from a provider (G5). M2 uses deterministic fixtures. Real provider integration needs a compatible representation by M5.
- Retain the Wasm guest format (`wasm32-unknown-unknown`, no WASI, `vehicoule_invoke` export, Extism host imports). All corrections above are host-side or additive-minor changes; none require changing the guest ABI.
