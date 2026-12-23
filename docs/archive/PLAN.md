> Archived at aa716b5. Milestone numbers here belong to the previous plan. See the [current roadmap](../ROADMAP.md).

# Product roadmap

Users should be able to search an enabled provider, start watching, listening or reading, and save an item without downloading it. A local file or an offline copy can also supply the same item. Local use should work without a Vehicoule account.

## Milestones

| Milestone | Status | Exit criteria |
| --- | --- | --- |
| M0 · Developer tools | Complete on Apple Silicon | Clean setup, checks and tests pass inside and outside the Nix shell. |
| M1 · Library and sessions | Complete in memory | Pass the [scenarios below](#m1-scenarios) with deterministic fixtures and simulated restarts. |
| M2 · Rendering, input and first library screen | In progress | Verify artwork, video with subtitles and reflowable text on Android and macOS. Exercise the same library action on both platforms and complete [visual review](../UI.md#visual-review). |
| M3 · Streaming and local playback | Planned | Open a remote item in each medium, switch to an available local copy and resume after restart. Test real providers, decoders and readers. |
| M4 · Feature completion | Planned | Meet the release criteria for each medium. Exercise a mixed library of 10,000 items during import and scrolling. |
| M5 · Distribution | Planned | Verify release builds on Android, macOS, Windows and Linux. Document performance, migration and remaining platform gaps. |

## Delivery sequence

The first usable release target is music on Android. Search an enabled provider, start a stream, save the recording without downloading it, close the process, reopen the library and explicitly resume from the saved position. Exercise the same library actions on macOS. This delivers part of M3 and M4. Both milestones still require video and books.

Work in parallel on domain behavior, shared Blood UI and host experiments. The phases below order integration. See the [migration review](../MIGRATION.md) for the behaviors to preserve and the [decision record](../DECISIONS.md) for open technology choices.

| Phase | Deliverable | How to verify |
| --- | --- | --- |
| 1 · Library data and design | Recording metadata, playlist editing, Material 3 Expressive references and an isolated Blood upgrade trial | Distinguish same-title recordings, move and remove duplicates safely, handle missing covers and compare stock and experimental image rendering. |
| 2 · Playback state and storage | Editable queue, reversible shuffle, repeat, fake backend, versioned storage and first Blood controls | Reject stale callbacks, restore a duplicate selection paused in a new process and recover from an interrupted write. |
| 3 · Library on two hosts | One working Blood screen on Android and macOS | Scroll a large collection, recreate the view, change a shared favorite and check keyboard, touch and accessibility. Complete the [visual review](../UI.md#visual-review). |
| 4 · First stream | Real provider, audio backend and local fallback | Run the Android journey above. Revoke a source, resolve a verified copy and keep progress. |
| 5 · Everyday music | Albums, artists, search, history, lyrics, downloads, background playback and system controls | Run the music release checks with loss of connectivity, audio focus and file access. |
| 6 · Video | Films, seasons, episodes, cuts, audio tracks and subtitles | Verify continuous playback, audio sync, seeking, surface recreation and separate progress per cut. |
| 7 · Books | Editions, chapters, volumes and bookmarks | Exercise EPUB reflow, fixed pages and manga spreads. Keep progress separate across translations. |
| 8 · Sync and distribution | Cross-device resume, performance and release builds | Resolve concurrent edits, keep permissions local and run M5 on all four platforms. |

Model recording, cut and edition identity from the start. Add medium-specific fields when a workflow needs them. Preserve attribution and external identifiers separately from canonical IDs. Keep saved items, favorites, playlist edits, history, bookmarks and progress portable. Device paths, file permissions, caches, temporary stream URLs, download availability and audio devices stay local.

### Phase 1 and 2 progress

- In memory, [track metadata](../../core/metadata_tests.blood) supports a title, artist credit and optional artwork reference. [Playlist edits](../../core/library_tests.blood) support append, removal and moves by occurrence. [Application tests](../../app/application_tests.blood) cover repeated commands and unchanged playback.
- [Artists and albums](../../core/music.blood) have separate identities and ordered tracklists. [Playlist actions](../../app/playlists.blood) include creation, rename, deletion, batch additions and adding a whole album. [Availability](../../app/availability_tests.blood) reflects the device catalog without mutating saved state.
- [Queue tests](../../core/queue_tests.blood) cover moves, removal, reversible shuffle, repeat and stale events. [Application tests](../../app/transport_tests.blood) exercise delayed failures without a decoder.
- The [storage adapter](../../storage/checkpoint.blood) writes versioned library and session data. The [restart probe](../../probes/storage/README.md) exercises clean exit, interrupted writes, future versions and malformed payloads on macOS. Migrations, Android storage, metadata caching and performance at scale remain open.
- The compact Library probe covers missing artwork and unavailable recordings. Connect playback requests to an asynchronous backend. [Controlled events](../../app/backend_tests.blood) cover reversed seek acknowledgments and failures on retired loads.
- The [M2 stages](#m2-stages) track the rendering trial and visual review independently.

## M1 scenarios

Run `./dev test core`. [Catalog tests](../../core/catalog_tests.blood) cover sources and devices. [Session tests](../../core/sessions_tests.blood) simulate backend events, pagination changes and restart.

1. **One recording, three sources.** Save a streamed track. Link a second provider and a matching local file. Disable the first provider. The track remains in the library once, with its favorite and playlist entries intact. A live recording stays separate.
2. **Duplicate queue entries.** Queue the same track twice, skip to the second entry and deliver a late end event for the first. Playback stays on the second entry. Both rows reflect the same favorite.
3. **Independent progress.** Read while listening. Change the font size, then start an episode. Music pauses. Return to the same passage and explicitly resume the same queue entry. Restart with all three positions intact and playback paused. A different cut or translation keeps separate progress.
4. **Two devices, one library.** Give two simulated devices the same saved album. Only the phone has a download. The laptop should offer streaming and show no local copy. Run this with fixtures, without a sync service.

See the [migration review](../MIGRATION.md) for missing production behavior and follow-up scenarios. M1 restores objects in memory. It does not exercise disk storage or a real player.

## M2 qualification

The [render probe](../../probes/render/README.md) shares one Blood scene between macOS and Android. Keep the stock build as a control for renderer experiments.

Offscreen Metal passed pixel checks for repeated uploads and a nine-frame H.264 fixture decoded by FFmpeg. On the Android 14 emulator, stock Blood 0.0.19 skipped images. The optional Vulkan pass displayed artwork and MediaCodec frames with two subtitle cues. Theme, language and text size survived backgrounding. These probes preload the clip. Continuous playback and audio synchronization remain open.

The optional Android bridge exposed three localized buttons and chapter text to the emulator. A test accessibility click changed the language. Verify TalkBack, system font scaling, surface recreation and touch on hardware before choosing the Android host. Review [Zinc and Graphite](../UI.md#visual-review) before moving to the next UI slice.

### M2 stages

| Stage | Outcome |
| --- | --- |
| M2.0b · Blood upgrade trial | Complete. [Upstream trial](../../probes/render/README.md#upstream-trial) confirmed automatic text wrapping. Keep 0.0.19 until a release or a blocking issue warrants a migration. |
| M2.1 · Application boundary | Complete in memory. [Headless tests](../../app/application_tests.blood) recreate playlist rows during playback and [save items independently of favorites](../../app/save_tests.blood). |
| M2.2 · Art direction | Reopened. The compact Library design at `1169c19` was rejected. Keep the interaction tests and review a new [Material 3 Expressive direction](../UI.md#art-direction-under-review) in both themes before extending the layout. |
| M2.3 · Components | The [favorite probe](../../probes/render/favorite_tests.blood) checks pointer input, keyboard focus, duplicate rows and localized semantics in a headless scene. Metal captures include the heart. Android icon rendering and visual review remain open. |
| M2.4 · Library | The [compact scene](../../probes/render/library.blood) uses the in-memory application on offscreen Metal. [Input tests](../../probes/render/library_tests.blood) cover shared favorites, focus after deletion and pause/resume. The [macOS window](../../probes/render/README.md#compact-library-review) accepts input through the native event loop. The Android diagnostic opens Library by touch. [Simulated events](../../probes/render/library_android_tests.blood) exercise favorites, pause, resume and return. Pixel 7 emulator (API 34) checks covered touch entry, shared favorites, pause, return, long titles and navigation glyphs in Graphite French and Zinc English. Hardware and TalkBack remain open. |

## Release criteria

| Medium | Verify |
| --- | --- |
| Music | Albums, playlists, history, lyrics, background playback, system controls, shuffle and repeat. |
| Video | Films, series and anime. Verify episode order, watched state, audio selection, ASS subtitle timing and resume after seeking or recreating the video surface. |
| Books | EPUB, PDF and CBZ. Verify chapters, bookmarks, zoom, reading direction, spreads and position after reflow. |

For all three, verify search, source attribution, tracked folders, offline downloads and recovery after access loss. Removing a download preserves the saved item. Removing folder access leaves the original files intact.

## Cross-device sync

The goal is to save on one device and resume on another. M1 tests [portable state](../ARCHITECTURE.md#library). Transport, account requirements, conflict resolution and delivery timing remain open.

## Code size

Run `./dev stats` to count nonblank tracked source lines by module. Count tests, probes and developer tools separately from product code. Exclude generated files and dependencies. Use growth to spot duplicated work and review how many modules a feature touches. There is no line limit.

## Performance checks

The [core budget](../../core/perf_tests.blood) allows no heap allocations or buffer copies when reading sources and favorites for a loaded playlist. Tests use 1,000 entries. Run `./dev bench` for 10,000 rows. The application measures favorite lookups. The core playlist benchmark also resolves sources. Import, rendering and scrolling need separate measurements.

Compare release builds on the same device and workload across at least three runs. Measure time to first playback or page, interruptions, missed frames, peak memory and idle CPU. Report package size at equivalent functionality.

The reference Android ARM64 APK measured 37,423,283 bytes at app revision `fdbb0820` and plugin revision `5e7bdd44`. This is a baseline for music. Establish separate baselines for video and books.
