# Vehicoule

Vehicoule is a streaming-first app for music, video and books, with a [Blood](https://github.com/anomalyco/blood) core and a Flutter interface for Android and desktop.

One library should follow you across providers and devices. Save a track once, stream it from an available source or play your own copy. Keep your playlists and progress when a source changes. Local files and offline downloads are optional.

**[Core-first roadmap](docs/ROADMAP.md) · [Current status](docs/STATUS.md) · [Product goals](docs/VISION.md)**

The [Blood core](core/) supports editable queues and reversible shuffle. The [storage adapter](storage/checkpoint.blood) restores library and session checkpoints on macOS. The macOS and Android [rendering experiments](docs/archive/PLAN.md#m2-qualification) are frozen. The [Flutter client](docs/core/flutter-build.md) lives in this repository under [`apps/flutter`](apps/flutter/README.md); the former `vehicoule` repository remains the legacy Rust/Compose reference. Cross-device sync is planned. Web support is experimental.

## Development

The verified setup is Apple Silicon with Xcode. Run `nix develop` to load the pinned tools, or install [Blood 0.0.22](https://github.com/anomalyco/blood/releases/tag/v0.0.22), Node.js 22+ and matching versions of Clang and wasm-ld with WebAssembly support.

With a managed Blood installation, run `blood toolchain install 0.0.22` to install the checkout version alongside an older default. The launcher selects it for nested commands too. The first run rebuilds local compiler caches.

From the repository root, fetch the locked dependencies and run the checks.

```sh
./dev setup
./dev check
./dev test
```

Run `./dev test app` for headless library actions, `./dev test storage` for the [restart probe](probes/storage/README.md), `./dev bench` for optimized benchmarks and `./dev stats` for tracked source line counts. Use `./dev doctor` to inspect tool versions and `./dev --help` for individual targets. The Flutter client checks run from [`apps/flutter`](apps/flutter/README.md).

[Contributing](CONTRIBUTING.md) · [Architecture](docs/ARCHITECTURE.md) · [Decisions](docs/DECISIONS.md) · [Agent instructions](AGENTS.md)

## License

A project license has yet to be selected. Third-party materials retain their own licenses, including the [Blood skill](.agents/skills/blood/LICENSE).
