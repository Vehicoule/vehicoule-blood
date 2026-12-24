# Contributing to Vehicoule

Follow the [development setup](README.md#development). Automated tests run without an Android device, media files or a provider account. The macOS render check needs Metal.

## Find the relevant test

| Area | Entry point | Command |
| --- | --- | --- |
| Library, sources and sessions | [Scenarios](docs/archive/PLAN.md#m1-scenarios) | `./dev test core` |
| Application actions | [Application](app/) | `./dev test app` |
| Checkpoint and restart | [Storage](probes/storage/) | `./dev test storage` |
| Blood bridge payloads and durable state | [Bridge probe](probes/bridge/) | `./dev test bridge` |
| API v1 compatibility runner and wire boundary | [Compat probe](probes/compat/) and [wire tests](app/wire_session_tests.blood) | `./dev test compat` |
| Offline media state and recovery | [Media probe](probes/media/) | `./dev test media` |
| Provider domain and Blood probe sources | [Provider probe](probes/providers/) and [provider tests](app/provider_search_tests.blood) | `./dev test providers` |
| CLI arguments and diagnostics | [Command runner](tools/dev/main.blood) | `./dev test dev` |
| Dart interoperability on macOS | [Bridge trials](docs/migration/flutter-bridge.md) | `sh probes/bridge/check.sh`, `sh probes/bridge/async.sh` |
| Native rendering and input | [macOS and Android](probes/render/README.md) | `./dev test render` |
| H.264 and subtitles | [Nine-frame fixture](probes/render/README.md#h264-fixture) | `./dev test video`, `./dev build android-video` |
| Web interaction | [Playback button](probes/web/frame.blood) | `./dev test web` |
| Wasm plugin imports | [Guest](probes/wasm/lib.blood) and [host assertions](probes/wasm/check.mjs) | `./dev test wasm` |

The bridge, compat, media, storage and providers targets pass explicit Blood paths so they do not widen to an unqualified workspace test run. Bridge, media and storage run their native probe tests; storage also retains its process-restart scenario. Compat includes `probes/compat/main.blood` with the existing wire command, reply and session suites because the runner has no standalone Blood tests. Providers includes the Blood probe and journey sources with the offline provider refs, access, failure, lyrics and search suites; the signed-guest host has no standalone workspace Blood tests.

These focused targets use synthetic fixtures and temporary storage only. They do not use the network, a provider account, a device, real media playback or a new platform dependency. Dart/Flutter bridge scripts and signed provider replay remain separate explicit checks with their existing pinned dependencies. Flutter remains the product UI; the render and web probes and their target behavior stay frozen.

Try `./dev test web --verbose`. It clicks the button and verifies that “Play” and “Lire” change to “Pause” in native and Wasm builds. Both runs are headless.

From `core/`, run `blood test -k retries --seeds 256` for late playback events or `blood bench` to measure position updates and playlist reads. Reproduce a failing seed with `--seed N`.

## Report a bug

Include the commit, platform, steps to reproduce, expected behavior and actual result. For build failures, include the command and `./dev doctor` output. Remove private paths, credentials and signed URLs.

## Submit a change

Keep each patch focused on one behavior. For a fix, add a test that reproduces the failure. For a shared interface change, explain which [user journey](docs/VISION.md) needs it.

Write code, documentation and commits in English. Run `./dev check` and `./dev test`. Describe the result and any gaps in coverage. Include [device captures](docs/UI.md#visual-review) for visual changes and comparable measurements for performance claims.

## Model policy

Do not use Claude models for project work, including delegated tasks, reviews and automatic fallbacks. This applies across all clients and providers. Claude Code with DeepSeek is allowed if no project work reaches a Claude model.
