# Vehicoule in Blood

## Product goals

Ship a local-first music player, video player and reader on Android and desktop. Each should work without an account or app backend. Use the existing application to identify useful behavior, measure costs and catch regressions. Redesign workflows where users can reach their content faster, keep their place more reliably or avoid unnecessary copies. Keep the reference install and its data separate throughout the experiments.

### What counts as complete

These are proposed release checks. A working demo of the first file is an early integration test. Record the outcome of each journey separately on Android, macOS, Windows and Linux.

| Experience | Local journey | Further release checks |
| --- | --- | --- |
| Music | Import an album, build a queue with duplicate tracks, play in the background and restore the paused selection after restart. | Search, playlists, favorites, history, lyrics, system controls, shuffle, repeat and offline playback. |
| Video | Open a film or episode, select audio and ASS subtitles, seek, leave fullscreen and resume after restart. | Organize films, series and anime. Check season ordering, next episode, watched state, subtitle timing and audio sync after seek and surface recreation. |
| Books | Open an EPUB, change font size and window width, then reopen at the same passage. Open a PDF and a CBZ and restore the correct page. | Support novels, periodicals, manga and comics. Check chapters, bookmarks, zoom, reading direction, spread layout and reading while music plays. |

Across all three, test file import, tracked folders, search, source attribution, optional remote providers, offline copies, revoked access and recovery. Verify that removing a copy preserves the saved item and that removing a folder grant preserves the original files. Check keyboard and touch interaction, accessibility, English and French, and Zinc and Graphite. Review real device captures before advancing each UI slice.

## First cross-media test

Play the second occurrence of a track, open a book and change the font size while listening. Browse episodes without interrupting music. Start an episode, verify that music pauses, then leave the player. Return to the same passage and explicitly resume the same queue occurrence. Restart the app and verify all three positions with no autoplay. Repeat after a window recreation and deliver a late event from the old video load. It must leave the active music session alone.

This test drives three design decisions before the library schema settles.

- Keep navigation, reading and transport lifetimes independent. Retain each universe's destination and scroll position. Start with explicit music resumption after video, pending UX review.
- Distinguish an item from the edition or cut being consumed and the source supplying its bytes. A new provider can supply the same cut. A different cut or translation needs its own progress unless a mapping is verified.
- Store timed positions for audio and video, a publication-relative text locator for reflowable books and a page identity for fixed layouts. Keep queue order, episode order and reading order in the relevant domain. Test that resizing a window never turns a page index into a text locator.

## Platforms and first integration

Android and desktop are product targets. Use macOS for the first desktop run, then validate Windows and Linux separately. Web remains optional. Exercise the same Blood views for an album, an episode and a publication on Android and macOS first. Let each host choose its window layout, input handling, document access, media integration and lifecycle. Keep the domain free of platform handles and synchronous filesystem assumptions.

Test the architecture with two occurrences of the same track. A favorite belongs to the media ID, selection belongs to the queue entry ID, and a backend callback belongs to one load ID. Start the first occurrence, skip to the second, deliver a delayed end event for the first and toggle the favorite. Both rows must show the favorite, playback must stay on the second occurrence and the old callback must never advance the queue. Reattach the view and check that it sees the current selection immediately. Run the sequence with controlled events before introducing real decoders.

For parallel work, agree on the event sequence and expected results first. Separate the playback, reading and platform work around shared fixtures. Each host can replay the same sequence before real decoders are ready. One integrator owns shared type changes. Keep independent Blood stores in separate checkouts. Evaluate agent output by the time to merge a tested change, including corrections and review.

### Optional web host

[Blood ui.web](https://github.com/anomalyco/blood/tree/v0.0.19/pkg/ui/web) can step a shared view in Wasm. The supplied JS loader expects lifecycle and frame-reading exports from the app. The headless probe exercises the Blood side only. Check real artwork first. The loader reads image records, but the [renderer](https://github.com/anomalyco/blood/blob/v0.0.19/pkg/ui/web/js/render.js) appears to draw quads and labels only. Check keyboard access, screen reader output, local file persistence, audio and background suspension separately. Validate each provider against browser CORS and host policy without assuming a proxy. Keep unsupported capabilities unavailable.

## Where the current design costs us

Tracing one Music page from the UI crosses a Dart reader, a Pigeon declaration, Kotlin activity and session methods, UniFFI, an FFI projection and a database query. The reader and session both reason about expired replies. Downloads and music pages share a Library revision. Generated bindings are cheap to regenerate, but each hand-written translation adds another place to lose a field or change a lifetime.

Keep the valuable behavior. A track has a stable identity across sources, a playlist can contain two occurrences of the same track, and a late position update from a previous load cannot affect the current selection. Closing a screen must leave playback running. A cold restart restores a paused session. Network access stays off until a user opts into a provider.

## Design for one change

Build one application with small, explicit modules. Start with one package for product logic and a separate platform adapter where FFI permissions are needed. Split a package when it protects a capability boundary or supports an independent build. Avoid a shared framework for hypothetical screens.

| Owner | Owns | Excludes |
| --- | --- | --- |
| Library | Stable IDs, edition and source links, favorites, atomic writes and scoped queries | UI lifetime, Android types |
| Music | Album and track metadata, playlists, lyrics and queue policy | Episode ordering and reading progress |
| Video | Cuts, episodes, next-up policy, audio and subtitle selection | Renderer lifetime and music queue edits |
| Reader | Publication structure, locators, bookmarks, reading direction and layout preferences | Audio focus and playback clocks |
| Playback session | Queue occurrences, load IDs, transport intent, recovery, checkpoint ordering | Window lifetime, media decoding |
| Blood views | Layout, focus, scroll, gestures, draft input and visible ranges | Durable state, database handles, provider secrets |
| Platform adapters | Android document grants, media service, audio focus, GPU resources, storage and network bindings | Ranking, queue policy, screen-specific APIs |

A Blood view calls a typed query or command directly. A single owner serializes mutations for each stateful resource. Keep I/O off the drawing thread. Use bounded work queues and coalesce obsolete reads. A query carries its own generation. Accept the result only while its subscription is current. The playback clock updates only visible time-dependent controls. It never invalidates a list.

Use Blood services for real effects and typed failures for expected outcomes. Keep domain transitions deterministic. The Android service keeps a session alive independently of any attached window. Treat Media3 as a candidate for system integration and decoding. Test a narrow adapter that receives load, pause, seek and stop commands and returns tagged events. Never route library pages or favorite toggles through it. Test SQLite via an established native implementation for the first durable slice. Record the packaged cost of each adapter.

### Change drill

After a working list and player, add a favorite toggle to both. One library operation commits the change and updates both projections. Detach one screen during the write, reopen it, restart the process, and check the same value. A stale page cannot reverse the committed state. Verify with a controlled barrier, timeout and cleanup. No platform edits, extra wire types or regenerated mobile bindings should be needed. Repeat with a sort option. Record elapsed time to a passing test, hand-written boundaries edited, rebuild time and extra packaged bytes. If the second change needs a new abstraction, name the repeated work first.

## Milestones

Use the [decision record](DECISIONS.md) for engineering choices and the [development guide](../README.md#development) for commands. Record evidence when closing a milestone. Mark a target complete only after its own checks pass.

| ID | State | Exit criteria |
| --- | --- | --- |
| M0 · Development environment | Complete on Apple Silicon | Start from a clean checkout, fetch locked dependencies and run `./dev check` and `./dev test` inside and outside the Nix shell. Check nonzero exits, JSON output, local agent references and the two Wasm probes. |
| M1 · Cross-media model | Next | Run the [cross-media sequence](#first-cross-media-test) with controlled events and restart. Cover duplicate entries, a changed cut, reflow and access loss before choosing the schema. |
| M2 · Rendering and input | Planned | Show distinct artwork in a scrolling Blood scene on Android and macOS. Prove a video surface with subtitles, a reflowable page and [component review](UI.md#first-visual-review). |
| M3 · Local journeys | Planned | Run the three local journeys with real files, decoders and a reader. Compare persisted grants with explicit copies. Recheck Windows and Linux. |
| M4 · Media features and providers | Planned | Finish each [release checklist](#what-counts-as-complete). Exercise 10,000 records, the change drill, remote conformance and offline reopening with providers disabled. |
| M5 · Release qualification | Planned | Measure against comparable builds, document outstanding gaps per target and validate distribution and opt-in migration. Evaluate web separately. |

### M0 evidence

On 2026-12-23 the CLI ran three command tests, a native UI interaction, the same interaction compiled to Wasm, and the Extism import probe. The UI test drives the control using its bounds and checks the localized action before and after the click. Android rendering and a visual gallery belong to M2. Add `run` and `bench` commands when the underlying targets exist.

### Rendering risks

The [0.0.19 Vulkan implementation](https://github.com/anomalyco/blood/blob/v0.0.19/pkg/ui/android/host/vulkan_android.c#L1248-L1255) discards image and icon batches. Recheck upstream before extending the [renderer](https://github.com/anomalyco/blood/blob/v0.0.19/pkg/ui/android/host/android_renderer.h). Test compositing and accessibility independently. Measure thumbnail memory under repeated flings and an import during scrolling.

## Evidence and budgets

The local ARM64 release APK at app commit `fdbb0820` with plugin revision `5e7bdd44` is 37,423,283 bytes. Its SHA-256 matches the local build record (`fb62568f2dd279be7733eee91067e92e7e745aee7244a45d1f48a37cb06ffbaa`). ZIP entry sizes are 12,820,032 bytes for the Rust library, 11,346,352 for the Flutter engine and 8,061,912 for Dart AOT. The Rust library includes application functionality beyond the bridge. Removing a runtime also adds replacement code. Record an empty APK, visible list, images, player, database and plugin runtime separately. Compare stripped ARM64 release builds at equivalent functionality, including assets and installed storage.

On the same physical phone, fix refresh rate, content and gestures. Run at least three comparable trials with thermal state recorded. Use Android frame presentation and input latency for cross-stack comparisons. At 120 Hz a frame spans 8.33 ms. Record missed deadlines, p95 and p99, cold launch to first usable list, peak memory, paused idle frames and screen-off playback CPU. Keep framework-internal timings separate. Aim for zero unsolicited paused frames, bounded memory and fewer missed deadlines than the reference. A two-minute UI prototype does not establish a performance lead.

For each medium, measure time and actions from opening the library to resuming the intended item. Track audio interruptions, video start and seek latency, dropped video frames, page-turn latency and peak decoded page memory. Include long sessions and repeated switches between media. Report the incremental size of subtitles, video decoding and each book format separately from the shared shell.

A standalone Blood export compiled to Android ARM64 ELF with NDK 30 and API 28. No APK, device rendering, playback or size improvement has been demonstrated here.

## Providers

Use compiled Blood modules for trusted integrations shipped with the app if independent updates are unnecessary. For third-party or independently updated providers, keep Wasm as the leading option. Treat guest language, wire format, trust policy and runtime as four separate decisions. Consider declarative adapters for simple mappings if they cover real providers without growing a scripting language. Avoid loading downloaded native code in the application process.

Use the [sibling contract and conformance suite](https://github.com/Vehicoule/vehicoule-plugins/tree/5e7bdd44eca1660825f5667f61e96e9dc7473852) at revision `5e7bdd44eca1660825f5667f61e96e9dc7473852` for the experiment. Keep the kernel, contract and trust implementation in their owning repository. This pin matches the reference release APK.

The existing host preflight rejected the default Blood guest import module `env`. The same check accepted the probe with the explicit `extism:host/env` import. The automated test in this repository uses Node for the callback. Host preflight was a separate local check. Full conformance requires manifest negotiation, bounded input and output, repeated calls, malformed data, cancellation and timeouts against the actual host. Compare Rust and Blood guests under the same runtime and fixtures. Measure cold start, warm latency, memory, guest bytes and the runtime's incremental APK cost.

Retain signed activation, rollback protection, revocation, strict preflight, memory and fuel limits, deadlines, host-mediated requests and opaque revocable playback handles. Only metadata and decisions cross the guest boundary. Keep audio bytes, downloads and artwork in the host. The [Blood release warning](https://github.com/anomalyco/blood/releases/tag/v0.0.19) rules out its unaudited TLS and cryptography for production. Use established implementations through narrow bindings.
