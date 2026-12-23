# Runtime audit: Wasm execution, host integration, limits, cancellation, lifecycle, reuse

Scope: code inspection only (no builds, no execution). Baselines per [inventory](../inventory.md): `vehicoule` fdbb082, `vehicoule-plugins` 5e7bdd4, `vehicoule-blood` aa716b5; paths are prefixed by checkout. The guest format stays Wasm per D28; runtime selection is open under D06 (`vehicoule-blood/docs/DECISIONS.md`). Target milestone: M5 "Run signed Wasm guests with host limits" (`vehicoule-blood/docs/ROADMAP.md`).

## Observed behavior

| Area | Observed behavior and evidence |
| --- | --- |
| Engine | wasmi 2.0.4 interpreter with fuel metering (`vehicoule/crates/vehicoule-plugins-host/src/kernel.rs::new_engine`); single export `vehicoule_invoke: () -> i32` exchanging JSON envelopes (`vehicoule-plugins/contract/CONTRACT.md` §2). |
| Preflight | `preflight.rs::preflight` rejects start sections, undeclared or non-`extism:host/env` imports, SIMD/threads/GC/EH/tail-calls, multi-memory; caps module 8 MiB, memory 256 pages, table 16 384, functions 16 384, globals 1 024, data 4 096, elements 1 024 (`preflight.rs::Limits::default`). Tested by `preflight_rejects_start_section_and_undeclared_imports` and `plugin_store_enforces_memory_and_table_caps`. |
| Runtime budgets | Per call: alloc ≤ 8 MiB, vars ≤ 256 KiB, ≤ 12 HTTP calls, request ≤ 512 KiB, response ≤ 2 MiB, fuel 250 M (`preflight.rs::Limits`); 15 s `DEFAULT_CALL_TIMEOUT` (`runtime.rs`) is checked only inside `ExtismState::handle_http`; `OutOfFuel` maps to `HostError::Timeout` (`kernel.rs::invoke_raw`; test `infinite_loop_guest_is_stopped_cleanly_by_fuel_metering`). |
| Host integration | `PluginRuntime` slots (`runtime.rs`); core decoupled from wasmi via `ProviderGateway` (`vehicoule/crates/vehicoule-core/src/gateway.rs`); `PluginRuntimeGateway` invokes on `tokio::task::spawn_blocking` (`vehicoule/crates/vehicoule-plugin-gateway/src/lib.rs`); Dart reaches it through UniFFI `VehiculeHost` + Pigeon (`vehicoule/crates/vehicoule-ffi/src/lib.rs`, `vehicoule/apps/flutter/lib/plugins/plugins_controller.dart`). |
| Egress | One `EgressClient` per slot shared across lanes; DNS-pinned, allowlist + public-IP only, header filtering, per-hop redirect re-checks, size caps (`vehicoule/crates/vehicoule-egress/src/client.rs`, `policy.rs`; tests in `lib.rs`). |
| Cancellation | Two tokens: `CallCancel` per call, `GrantToken` per activation (`egress/src/client.rs:28,69`). Cancel is honored at pool acquire (`runtime.rs::InstancePool::acquire`) and inside egress; grant revocation kills streams immediately (test `range_stream_checks_identity_and_revocation`). Dart: `SearchController.cancel()` (`apps/flutter/lib/search/search_controller.dart:176`) → Pigeon `cancelSearch` → `VehiculeHost::cancel_search` (`ffi/src/lib.rs:2249`) with generation fencing in `search_unified` (`ffi/src/lib.rs:2207`). |
| Lifecycle | Activate = digest verify → contract negotiate `1.<min(host,plugin)>` → preflight → parse → `manifest` bootstrap under `DenyAllTransport` → manifest/entry cross-check (`runtime.rs::build_verified_slot`). Pool per slot: 1 warm instance (the bootstrap instance), ≤ 4 concurrent, ≤ 2 idle; instance discarded on trap/timeout/policy/malformed/revoked, returned warm on Ok/Domain (`runtime.rs::invoke_with_transport`). Deactivate/evict retires grant + pool; offline `reactivate_persisted` fails closed on corrupt or missing trust state (tests in `vehicoule/crates/vehicoule-plugins-host/src/lib.rs`). |
| Trust | TUF-lite Ed25519, monotonic revision, rollback rejection, crash-safe `TrustStateStore` (`vehicoule-plugins/crates/vehicoule-trust`, `vehicoule/crates/vehicoule-plugins-host/src/trust.rs`); cross-host disk sync tested by `concurrent_verify_and_activate_never_rolls_back_trust_state` and `two_hosts_sharing_trust_dir_never_roll_back_or_commit_stale_slot`. |
| Conformance | Offline runner replays scrubbed fixtures, cross-checks manifest, negotiation and unknown-method errors, artwork allowlists (`vehicoule-plugins/conformance/runner/src/main.rs`); probe guest covers busy-loop, memory/alloc hogs, HTTP quotas, vars (`vehicoule-plugins/conformance/probe-plugin/src/lib.rs`). Blood side: `vehicoule-blood/probes/wasm/check.mjs` runs a Blood-compiled guest under Node `WebAssembly` with one Extism import. |

## Gaps and risks

| ID | Class | Finding (evidence) | Owning layer | Correction and deterministic acceptance |
| --- | --- | --- | --- | --- |
| G1 | Verified gap | Cancellation cannot interrupt pure Wasm computation and is not re-checked after the call: `kernel.rs::PluginInstance::invoke_raw` takes no cancel token, and `runtime.rs::invoke_with_transport` only checks `grant.is_revoked()` post-call. A cancel arriving after the last HTTP exchange returns `Ok` or runs to fuel exhaustion; only the Dart generation fence discards the stale result. | Kernel (plugin repo per D28) | Define cancel semantics for pure compute (e.g. periodic interruption in the pinned wasmi; verify the exact API). Acceptance: a `probe_busy_loop` call cancelled mid-flight returns `Cancelled` within a stated bound, and a cancelled call never returns `Ok`. |
| G2 | Verified gap | Wall-clock deadline is enforced only at HTTP boundaries (`kernel.rs::ExtismState::handle_http`); pure compute is bounded by fuel alone, so time-to-`Timeout` varies with hardware. | Kernel | State whether 15 s is wall-clock or fuel. Acceptance: busy-loop guest on the slowest target returns `Timeout` within the documented bound (M9). |
| G3 | Verified gap | Two kernel implementations drift: production `vehicoule/crates/vehicoule-plugins-host/src/kernel.rs::build_linker` implements `var_get`/`var_set`; conformance `vehicoule-plugins/conformance/runner/src/main.rs::build_linker` does not. D28 places the kernel in the plugin repository. | Plugin repo | One shared kernel crate linked by both hosts. Acceptance: conformance and production execute the same linker; divergence fails CI. |
| G4 | Verified gap | `var_get`/`var_set` exist in the production kernel but no published guest declares them in `requiredHostImports` (`vehicoule-plugins/catalog/index.json`); preflight rejects undeclared imports, so the surface is unreachable. | Plugin repo (catalog tool) | Declare them in signed entries with a using guest, or remove them. Acceptance: a conformance case exercises the decided surface. |
| G5 | Suspected risk | `probe_config_and_error`/`probe_log` reference `config_get`/`error_get`/`get_log_level`, implemented by neither kernel; not currently invoked by the runner, but wiring them up would fail instantiation. | Plugin repo (conformance) | Implement or delete the probes. Acceptance: every probe-plugin export instantiates under both hosts. |
| R1 | Suspected risk | Fuel-to-time mapping and worst-case memory (4 instances × 16 MiB per slot + 8 MiB alloc per call) are unmeasured on target devices; D06 demands startup, memory and package-size numbers. | App adapter + M5/M9 | Acceptance: measured budget per active slot on Android and macOS, recorded as M3/M9 evidence. |
| R2 | Suspected risk | Blood-side host options are unevaluated (D06 open); a plain JS `WebAssembly` host (`vehicoule-blood/probes/wasm/check.mjs`) has no fuel metering and cannot meet CONTRACT §2 alone. | D06 decision | Acceptance: D06 evidence compares options against `vehicoule-blood/docs/ARCHITECTURE.md#providers`. |

## Runtime reuse options (D06)

| Option | Cost | Constraint |
| --- | --- | --- |
| A. Reuse the Rust host behind a narrow Blood adapter (pattern: `vehicoule-ffi` UniFFI/Pigeon) | Keeps a Rust cdylib + bridge ABI in the app; bridge form unevaluated on Blood 0.0.19 (D02, D27) | Preserves all verified behavior, the signed catalog and offline fixtures; recommended |
| B. JS `WebAssembly` host | Reimplements preflight, egress policy, trust and metering in the host language | No deterministic fuel metering in the JS API; fails CONTRACT §2 alone |
| C. Blood-native Wasm runtime | Unknown; no metered runtime is evidenced in Blood 0.0.19 docs, whose crypto/TLS is marked unaudited (`ARCHITECTURE.md#providers`) | Requires a probe before any commitment |

## Acceptance scenarios for the Blood bridge (M5)

Re-run through the new adapter with errors asserted, not just success paths:

1. Offline reactivation from persisted proof: `Active`, `ActiveWithUpdate`, `Evicted`; tampered Wasm → `BadSignature`; corrupt trust file → fail closed (`lib.rs::reactivate_persisted_verifies_offline_and_enforces_revocation_delisting_update_and_tamper`).
2. Infinite-loop guest → `Timeout`, instance discarded, next call on the slot still succeeds (`infinite_loop_guest_is_stopped_cleanly_by_fuel_metering`).
3. Revocation mid-call → `Revoked`; in-flight range-stream reads fail with `Revoked` (`invoke_returns_revoked_when_grant_retires_before_guest_returns`, `range_stream_checks_identity_and_revocation`).
4. Fifth concurrent call on one slot waits; cancel while waiting → `Cancelled`; deadline → `Timeout` (`instance_pool_enforces_concurrency_cap_idle_cap_cancel_timeout_and_retire`).
5. Slow background call never head-of-line blocks an interactive call on the same slot (`slow_call_on_plugin_slot_does_not_head_of_line_block_interactive_call`).
6. Guest-emitted `plugin_failure`/`subcode`, wrong contract version, invalid envelope → `MalformedOutput` → `plugin_failure`/`malformed_output` (`runtime.rs::invoke_typed_on_instance`, `host_error_to_contract`).
7. Egress denials: unlisted host, private IP, cross-origin 307 with body, oversized response → `PolicyDenied` (`vehicoule/crates/vehicoule-egress/src/lib.rs` tests).
8. Cancelled pure-compute call: expected bound per the G1 correction; until then, document the actual behavior instead of copying it.
