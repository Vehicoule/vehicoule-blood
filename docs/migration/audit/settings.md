# Audit: Settings, Provider Configuration, Account Boundaries, Per-Device State

Scope: user preferences, provider configuration, account boundaries, per-device settings.
Sources: `vehicoule` @ fdbb082 (Rust + Dart), `vehicoule-plugins` @ 5e7bdd4, `vehicoule-blood` @ aa716b5.
Paths are repo-relative per checkout. Wasm guest format retained per D28.

## Observed behavior matrix

| Area | Rust core (`vehicoule`) | Flutter (`vehicoule/apps/flutter`) | Blood (`vehicoule-blood`) |
|---|---|---|---|
| Theme / language | `AppSettings { theme, language }` — `crates/vehicoule-core/src/model.rs:418`; SQLite `app_settings` kv, keys `ui.theme`/`ui.language` — `db.rs:20-21,661` | `AppSettingsController` — `lib/settings/settings_controller.dart`; monotonic saves, hydration gate | No settings in `core/`, `app/`, or `storage/checkpoint.blood` |
| Generic kv settings | `get_setting`/`set_setting`/`delete_setting` — `db.rs:3483-3514`; key ≤128 B trimmed, value ≤4096 B — `db.rs:22-23,3873` | Not exposed via Pigeon | None |
| Provider enabled | `installed_plugins.enabled` — `db.rs:679`; `set_installed_plugin_enabled` — `db.rs:3672` | Toggle in `lib/plugins/sources_plugins_page.dart:137` | `Catalog.enabled: Set<Provider>` — `core/catalog.blood:20,44`; in-memory only |
| Plugin consent | `plugin_consent` table; keys `first_run_complete`, `catalog_url` — `crates/vehicoule-ffi/src/lib.rs:58-59`; `db.rs:3798-3836` | `lib/plugins/first_run_sheet.dart` | None |
| Account | No account/user/auth model anywhere in `vehicoule-core` | No account UI | D22: account policy explicitly undecided |
| Device boundary | One SQLite DB per `VehiculeHost::open(data, cache)` | Explore region in-memory only — `lib/explore/explore_flow.dart:139-140` | "Keys are device-local" — `core/catalog.blood:6`; checkpoint persists only `library`+`sessions` — `storage/checkpoint.blood:4-7` |
| FFI bridge | `app_settings`/`set_app_settings` — `crates/vehicoule-ffi/src/lib.rs:2193-2199`; `FfiAppSettings` — `types.rs:1506`; `set_plugin_enabled` — `lib.rs:1457` | Pigeon `appSettings`/`updateAppSettings` — `pigeons/playback.dart:441-444` | No bridge yet (M4) |

## Verified gaps

1. **Flutter macOS: settings never persisted.** `lib/main.dart:51-52` wires `settingsRead`/`settingsWrite` only when `defaultTargetPlatform == .android` (line 36). On macOS (a real target — `apps/flutter/macos/` exists) the controller runs with `read: null, write: null`; theme/language reset to system on every launch.
2. **Compose desktop: no settings at all.** `apps/desktop/src/main/kotlin/org/vehicoule/desktop/Main.kt:13` calls `VehicouleTheme()` with default `VehicouleAppearance.System`; no load/save path exists.
3. **Explore region not persisted.** `_region`/`_regionChosen` are `State` fields (`lib/explore/explore_flow.dart:139-140`); never written to `app_settings`. Region choice is lost on restart.
4. **Blood: no preference persistence.** `storage/checkpoint.blood` `Restored` carries only `library` + `sessions` (lines 4-7). Theme, language, provider-enabled set, and consent have no persistence story.
5. **Blood: provider enabled set is volatile.** `core/catalog.blood:20` `enabled: Set<Provider>` is rebuilt empty on restart; a disabled provider silently re-enables after relaunch once the host relinks sources.
6. **Theme naming divergence.** Rust/Flutter use `System/Zinc/Graphite` (`model.rs:361`, `pigeons/playback.dart:344`); Kotlin shared uses `System/Light/Dark` (`apps/shared/.../VehicouleTheme.kt:16`). No documented mapping.

## Suspected risks (code inspection, not executed)

1. **Silent fallback on unparseable values.** `get_app_settings` (`db.rs:3516-3538`) keeps defaults when `AppTheme::from_db_str` returns `None`; a corrupted value is indistinguishable from "never set". Tested as intentional (`db.rs:10702`) but masks corruption.
2. **Generic kv `set_setting` has no FFI bridge** — public core API with no caller outside `db.rs` tests; attack surface without a consumer.
3. **Account policy open (D22).** No account boundary exists to audit. Future account/sync must not leak device grants (`GrantToken`, `crates/vehicoule-egress/src/client.rs:28`) or stream URLs, per VISION.md "Device grants, temporary URLs and cached bytes stay local" and D11.
4. **Consent keys are plain strings** (`first_run_complete`, `catalog_url`) in a separate table from `app_settings`; two kv stores with identical validation but no shared key registry — key collision across tables is possible.

## Desired corrections

| # | Gap | Owning layer | Correction |
|---|---|---|---|
| 1 | Flutter macOS persistence | Flutter shell | Wire `settingsRead`/`settingsWrite` on macOS via existing Pigeon API |
| 2 | Desktop settings | Desktop shell | Load/save via FFI `app_settings`/`set_app_settings` |
| 3 | Region persistence | Rust core + Flutter | Add `ui.region` to `AppSettings` or generic kv; persist via controller |
| 4 | Blood preference persistence | Storage adapter + core | Extend `Restored` with versioned settings payload; bump schema version |
| 5 | Blood provider-enabled persistence | Storage adapter + core | Include enabled set in checkpoint or separate device-state file |
| 6 | Theme naming | Shared Kotlin | Align `VehicouleAppearance` cases with `AppTheme` or document mapping |

## Deterministic acceptance scenarios

1. **macOS settings round-trip**: set theme=graphite, language=fr on Flutter macOS; kill process; relaunch; assert `AppSettingsController.theme == .graphite` after `load()` completes. Error case: Pigeon channel returns `problem != null` → `loadProblem` set, edits blocked (`canEdit == false`).
2. **Region survival**: pick region FR in Explore; restart; assert `_effectiveRegion == .country('FR')` without re-picking. Error case: stored region code no longer in catalog → fall back to `world`, surface no crash.
3. **Blood checkpoint with settings**: save checkpoint with theme=graphite + provider A disabled; reload in fresh process; assert settings restored and `Catalog.resolve` still skips provider A. Error case: checkpoint version newer than build → `bsqlite.Error.Unsupported`, original file retained (per `storage/checkpoint.blood` save guard).
4. **Corrupted setting value**: write `ui.theme = "bogus"` directly via SQL; `get_app_settings` returns defaults; assert no panic. Desired: distinguish "unset" from "unparseable" in a diagnostic.
5. **Provider re-enable after restart (Blood)**: disable provider, save checkpoint, reload; assert `Catalog.resolve` does not return a `Stream` source for that provider until explicitly re-enabled.
6. **Cross-table key collision**: `set_setting("first_run_complete", ...)` must not affect `get_plugin_consent("first_run_complete")`; assert isolation.
