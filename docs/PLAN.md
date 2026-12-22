# Rebuilding Vehicoule

Proposed direction for the first experiments. Optimize for the cost of the next feature, perceived responsiveness, release size and a usable music library. Keep a working reference install alongside the experiment, with separate application IDs and storage. Leave migration and destructive writes to existing libraries out of the experiments.

## Where the current design costs us

Tracing one Music page from the UI crosses a Dart reader, a Pigeon declaration, Kotlin activity and session methods, UniFFI, an FFI projection and a database query. The reader and session both reason about expired replies. Downloads and music pages share a Library revision. Generated bindings are cheap to regenerate, but each hand-written translation adds another place to lose a field or change a lifetime.

Keep the valuable behavior. A track has a stable identity across sources, a playlist can contain two occurrences of the same track, and a late position update from a previous load cannot affect the current selection. Closing a screen must leave playback running. A cold restart restores a paused session. Network access stays off until a user opts into a provider.

## Design for one change

Build one application with small, explicit modules. Start with one package for product logic and a separate platform adapter where FFI permissions are needed. Split a package when it protects a capability boundary or supports an independent build. Avoid a shared framework for hypothetical screens.

| Owner | Owns | Excludes |
| --- | --- | --- |
| Music library | Track identity, favorites, atomic writes, query-specific read models | UI lifetime, Android types |
| Playback session | Queue occurrences, load IDs, transport intent, recovery, checkpoint ordering | Window lifetime, media decoding |
| Blood views | Layout, focus, scroll, gestures, draft input and visible ranges | Durable state, database handles, provider secrets |
| Platform adapters | Android document grants, media service, audio focus, GPU resources, storage and network bindings | Ranking, queue policy, screen-specific APIs |

A Blood view calls a typed query or command directly. A single owner serializes mutations for each stateful resource. Keep I/O off the drawing thread. Use bounded work queues and coalesce obsolete reads. A query carries its own generation. Accept the result only while its subscription is current. The playback clock updates only visible time-dependent controls. It never invalidates a list.

Use Blood services for real effects and typed failures for expected outcomes. Keep domain transitions deterministic. The Android service keeps a session alive independently of any attached window. Treat Media3 as a candidate for system integration and decoding. Test a narrow adapter that receives load, pause, seek and stop commands and returns tagged events. Never route library pages or favorite toggles through it. Test SQLite via an established native implementation for the first durable slice. Record the packaged cost of each adapter.

### Change drill

After a working list and player, add a favorite toggle to both. One library operation commits the change and updates both projections. Detach one screen during the write, reopen it, restart the process, and check the same value. A stale page cannot reverse the committed state. Verify with a controlled barrier, timeout and cleanup. No platform edits, extra wire types or regenerated mobile bindings should be needed. Repeat with a sort option. Record elapsed time to a passing test, hand-written boundaries edited, rebuild time and extra packaged bytes. If the second change needs a new abstraction, name the repeated work first.

## Order of experiments

1. **Android rendering.** Use a tiny Blood scene with a scrolling track list, distinct local artwork, clipped corners, icons, long accented titles and a fixed mini-player. Start with two easily distinguished textures and prove they survive scrolling and window recreation. The [0.0.19 Vulkan implementation](https://github.com/anomalyco/blood/blob/v0.0.19/pkg/ui/android/host/vulkan_android.c#L1248-L1255) currently discards image and icon batches. Trace resource upload and lifetime before extending it. Prefer one small upstreamable change or a pinned patch. The [renderer interface](https://github.com/anomalyco/blood/blob/v0.0.19/pkg/ui/android/host/android_renderer.h) also allows a replacement. Revisit that choice only if a measured limitation remains. Verify tap, fling, back, screen reader focus and font scaling. Review actual Zinc and Graphite captures in English and French before designing the rest of the shell.
2. **Local playback.** Pick one document, play, background, seek, skip rapidly, recreate the activity and restore paused after process death. Test loss of document access. Compare persisted read grants with explicit offline copies. Measure storage and import latency before adopting automatic copies. Keep the renderer and decoder lifetimes independent.
3. **Library at scale.** Run the change drill. Test a bounded visible range over 10,000 records, cold and warm artwork caches, missing images, repeated fast flings and an import during scrolling. Check for wrong covers on recycled rows. Cap decoded bytes and GPU texture residency, cancel obsolete requests and look for growth over repeated runs.
4. **One remote provider.** Prove the existing lyrics contract against recorded fixtures before tackling catalog, matching or streaming. Make the same feature work offline with providers disabled. Decide the runtime after measuring.
5. **Reassess.** Compare the complete local journey with the reference. Decide on distribution, library migration and a desktop host. Defer video and books while testing the first two changes, preserving separate session and browsing lifetimes.

## Evidence and budgets

The local ARM64 release APK at app commit `ea4ce3af` with plugin revision `27ee36bd` is 37,357,747 bytes. Its SHA-256 matches the local build record (`60ac0eda0acad44eaf43942bbb66882df3f637951674a418fc07d8396cfcaabf`). ZIP entry sizes are 12,820,032 bytes for the Rust library, 11,346,352 for the Flutter engine and 7,996,376 for Dart AOT. The Rust library includes application functionality beyond the bridge. Removing a runtime also adds replacement code. Record an empty APK, visible list, images, player, database and plugin runtime separately. Compare stripped ARM64 release builds at equivalent functionality, including assets and installed storage.

On the same physical phone, fix refresh rate, content and gestures. Run at least three comparable trials with thermal state recorded. Use Android frame presentation and input latency for cross-stack comparisons. At 120 Hz a frame spans 8.33 ms. Record missed deadlines, p95 and p99, cold launch to first usable list, peak memory, paused idle frames and screen-off playback CPU. Keep framework-internal timings separate. Aim for zero unsolicited paused frames, bounded memory and fewer missed deadlines than the reference. A two-minute UI prototype does not establish a performance lead.

A standalone Blood export compiled to Android ARM64 ELF with NDK 30 and API 28. No APK, device rendering, playback or size improvement has been demonstrated here.

## Providers

Use compiled Blood modules for trusted integrations shipped with the app if independent updates are unnecessary. For third-party or independently updated providers, keep Wasm as the leading option. Treat guest language, wire format, trust policy and runtime as four separate decisions. Consider declarative adapters for simple mappings if they cover real providers without growing a scripting language. Avoid loading downloaded native code in the application process.

Use the [sibling contract and conformance suite](https://github.com/Vehicoule/vehicoule-plugins/tree/5e7bdd44eca1660825f5667f61e96e9dc7473852) at revision `5e7bdd44eca1660825f5667f61e96e9dc7473852` for the experiment. Keep the kernel, contract and trust implementation in their owning repository. This working pin differs from the release APK above.

The existing host preflight rejected the default Blood guest import module `env`. The same check accepted the probe with the explicit `extism:host/env` import. The automated test in this repository uses Node for the callback. Host preflight was a separate local check. Full conformance requires manifest negotiation, bounded input and output, repeated calls, malformed data, cancellation and timeouts against the actual host. Compare Rust and Blood guests under the same runtime and fixtures. Measure cold start, warm latency, memory, guest bytes and the runtime's incremental APK cost.

Retain signed activation, rollback protection, revocation, strict preflight, memory and fuel limits, deadlines, host-mediated requests and opaque revocable playback handles. Only metadata and decisions cross the guest boundary. Keep audio bytes, downloads and artwork in the host. The [Blood release warning](https://github.com/anomalyco/blood/releases/tag/v0.0.19) rules out its unaudited TLS and cryptography for production. Use established implementations through narrow bindings.
