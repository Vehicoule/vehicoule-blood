# Vehicoule in Blood

A local-first music player, video player and reader for Android and desktop. Web remains experimental. This repository currently contains development tooling and headless tests. There is no installable app yet.

[Milestones](docs/PLAN.md#milestones) · [Decisions](docs/DECISIONS.md) · [UI components](docs/UI.md) · [Agent guide](AGENTS.md) · [Contributing](CONTRIBUTING.md)

## Development

Tested on Apple Silicon with Xcode, Blood 0.0.19 and its matching standard store, Node 22+ and matching Clang and wasm-ld releases with a Wasm backend. Use a regular shell with these tools on PATH or enter `nix develop` with Xcode installed. Nix supplies the pinned Blood archive, Node and LLVM 21. The launcher uses the system Xcode SDK for native UI tests because Blood rejects a symlink to CUPS headers in the Nix SDK.

```sh
./dev setup
./dev check
./dev test
```

| Command | Effect |
| --- | --- |
| `./dev doctor` | Check the pinned Blood version and Node minimum, then report Clang and wasm-ld versions. |
| `./dev setup` | Run doctor and fetch the locked UI packages. Requires network on first use. Leaves global tools alone. |
| `./dev check [dev\|web\|wasm]` | Type-check and lint the selected project sources. |
| `./dev test [dev\|web\|wasm]` | Test the CLI, headless web UI or plugin import. Omit the target to run all three. |

Use `--json` for one JSON object per step and `--verbose` to include successful subprocess output. The first failing step includes diagnostics and a retry command. Invalid usage exits 2. Use `WASM_CC` and `WASM_LD` to override the Wasm tools. The launcher only sets up paths and the compiler environment. The [Blood CLI](tools/dev/main.blood) owns the commands, timeouts and reports.

## What the probes cover

- [Web UI](probes/web/frame.blood) steps a Blood surface, checks the accessible label, clicks the control and checks the new label in English and French. Tests run natively and in an import-free Wasm module under Node. Browser rendering, audio and Android accessibility remain untested.
- [Plugin ABI](probes/wasm/lib.blood) disables SIMD, checks the complete import list and exercises three calls on one instance. A small C shim supplies the Extism module name. Full provider conformance remains [a separate experiment](docs/PLAN.md#providers).

## Licensing

The project license is pending. The [model policy](CONTRIBUTING.md#model-policy) applies to project work. Third-party materials retain their own licenses, including the [Blood skill](.agents/skills/blood/LICENSE).
