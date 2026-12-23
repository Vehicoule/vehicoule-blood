# Vehicoule

Speak French with the user. Write code, documentation and commits in English. [Claude models are excluded](CONTRIBUTING.md#model-policy), including for reviews and fallback routing.

Vehicoule is streaming-first. Keep library identity independent of providers, local files and devices. The repository currently contains tooling and probes. See the [roadmap](docs/PLAN.md#milestones) for planned features.

## Where to work

- [CLI](tools/dev/main.blood) owns commands. [The launcher](dev) selects the toolchain.
- [Architecture](docs/ARCHITECTURE.md) defines state ownership and provider boundaries. Keep the plugin contract, kernel and trust code in the pinned sibling repository.
- [UI](docs/UI.md) covers Blood components, English and French labels, and visual approval.

Use the [Blood skill](.agents/skills/blood/SKILL.md) for Blood changes. Verify unfamiliar APIs inside the relevant package with `blood map --sig` or `blood show --docs <symbol>`.

## Verification

Run `./dev setup` once per checkout. Focus with `./dev test dev`, `./dev test web` or `./dev test wasm`. Use `--json` for step results and `--verbose` for logs.

For code changes, run `./dev check`, `./dev test` and build the affected target. Reproduce races with controlled events, timeouts and cleanup. Report untested behavior. Update the [decision record](docs/DECISIONS.md) or milestone status when it changes.
