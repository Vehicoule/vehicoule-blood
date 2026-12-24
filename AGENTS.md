# Vehicoule

Speak French with the user. Write code, documentation and commits in English. [Claude models are excluded](CONTRIBUTING.md#model-policy), including for reviews and fallback routing. When delegating to Mistral, select maximum reasoning effort explicitly.

Vehicoule is streaming-first. Keep library identity independent of providers, local files and devices. Check the [roadmap](docs/ROADMAP.md#milestones) for the current scope.

Read [current status](docs/STATUS.md) before picking work. Audit the Rust and Dart reference critically. Keep the rendering and web probes reproducible and frozen until the UI milestones.

## Where to work

- [Core](core/) owns the library, source selection and sessions. Keep I/O in adapters. Run [the scenarios](docs/archive/PLAN.md#m1-scenarios) with `./dev test core`.
- [Application](app/application.blood) coordinates headless actions and reports changes by item, playlist or load. Run `./dev test app`.
- [CLI](tools/dev/main.blood) owns commands. [The launcher](dev) selects the toolchain.
- [Architecture](docs/ARCHITECTURE.md) defines state ownership and provider boundaries. Keep the plugin contract, kernel and trust code in the pinned sibling repository.
- [UI](docs/UI.md) covers Blood components, localization and visual approval. Keep platform experiments in the [render probe](probes/render/README.md).
- [Flutter client](apps/flutter/README.md) is the product UI under `apps/flutter` (D66); it consumes the Dart SDK and calls the Blood application over API v1. The sibling `vehicoule` checkout is the legacy reference only.

Use the [Blood skill](.agents/skills/blood/SKILL.md) for Blood changes. Verify unfamiliar APIs inside the relevant package with `blood map --sig` or `blood show --docs <symbol>`.

## Verification

Run `./dev setup` once per checkout. See `./dev --help` for focused checks. Use `--json` for step results and `--verbose` for logs.

For code changes, run `./dev check`, `./dev test` and build the affected target. For Flutter client changes under `apps/flutter`, run its format, analyze and test checks and build the affected platform target. Reproduce races with controlled events, timeouts and cleanup. Report untested behavior. Update the [decision record](docs/DECISIONS.md) or milestone status when it changes.
