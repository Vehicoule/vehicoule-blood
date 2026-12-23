# Product roadmap

Users should be able to search an enabled provider, start watching, listening or reading, and save an item without downloading it. A local file or an offline copy can also supply the same item. Local use should work without a Vehicoule account.

## Milestones

| Milestone | Status | Exit criteria |
| --- | --- | --- |
| M0 · Developer tools | Complete on Apple Silicon | Clean setup, checks and tests pass inside and outside the Nix shell. |
| M1 · Library and sessions | Complete in memory | Pass the [scenarios below](#m1-scenarios) with deterministic fixtures and simulated restarts. |
| M2 · Rendering, input and first library screen | In progress | Verify artwork, video with subtitles and reflowable text on Android and macOS. Exercise the same library action on both platforms and complete [visual review](UI.md#visual-review). |
| M3 · Streaming and local playback | Planned | Open a remote item in each medium, switch to an available local copy and resume after restart. Test real providers, decoders and readers. |
| M4 · Feature completion | Planned | Meet the release criteria for each medium. Exercise a mixed library of 10,000 items during import and scrolling. |
| M5 · Distribution | Planned | Verify release builds on Android, macOS, Windows and Linux. Document performance, migration and remaining platform gaps. |

## M1 scenarios

Run `./dev test core`. [Catalog tests](../core/catalog_tests.blood) cover sources and devices. [Session tests](../core/sessions_tests.blood) simulate backend events, pagination changes and restart.

1. **One recording, three sources.** Save a streamed track. Link a second provider and a matching local file. Disable the first provider. The track remains in the library once, with its favorite and playlist entries intact. A live recording stays separate.
2. **Duplicate queue entries.** Queue the same track twice, skip to the second entry and deliver a late end event for the first. Playback stays on the second entry. Both rows reflect the same favorite.
3. **Independent progress.** Read while listening. Change the font size, then start an episode. Music pauses. Return to the same passage and explicitly resume the same queue entry. Restart with all three positions intact and playback paused. A different cut or translation keeps separate progress.
4. **Two devices, one library.** Give two simulated devices the same saved album. Only the phone has a download. The laptop should offer streaming and show no local copy. Run this with fixtures, without a sync service.

## M2 qualification

The [render probe](../probes/render/README.md) shares one Blood scene between macOS and Android. Keep the stock build as a control for renderer experiments.

Offscreen Metal passed pixel checks for repeated uploads and a nine-frame H.264 fixture decoded by FFmpeg. On the Android 14 emulator, stock Blood 0.0.19 skipped images. The optional Vulkan pass displayed artwork and MediaCodec frames with two subtitle cues. Theme, language and text size survived backgrounding. These probes preload the clip. Continuous playback and audio synchronization remain open.

The optional Android bridge exposed three localized buttons and chapter text to the emulator. A test accessibility click changed the language. Verify TalkBack, system font scaling, surface recreation and touch on hardware before choosing the Android host. Review [Zinc and Graphite](UI.md#visual-review) before moving to the next UI slice.

### M2 stages

| Stage | Outcome |
| --- | --- |
| M2.0b · Blood upgrade trial | Complete. [Upstream trial](../probes/render/README.md#upstream-trial) confirmed automatic text wrapping. Keep 0.0.19 until a release or a blocking issue warrants a migration. |
| M2.1 · Application boundary | Complete in memory. [Headless tests](../app/application_tests.blood) recreate playlist rows during playback and [save items independently of favorites](../app/save_tests.blood). |
| M2.2 · Art direction | In progress. Compare [expressive and immersive](UI.md#art-direction-under-review) layouts in Zinc and Graphite on mobile, then desktop. Agree on a direction before building the screen. |
| M2.3 · Components | Build the [Blood controls](UI.md#blood-components) the first screen needs. Verify input, labels and focus. |
| M2.4 · Library | Connect the screen to the in-memory core on Android and macOS. Toggle a favorite and verify that every occurrence updates. |

## Release criteria

| Medium | Verify |
| --- | --- |
| Music | Albums, playlists, history, lyrics, background playback, system controls, shuffle and repeat. |
| Video | Films, series and anime. Verify episode order, watched state, audio selection, ASS subtitle timing and resume after seeking or recreating the video surface. |
| Books | EPUB, PDF and CBZ. Verify chapters, bookmarks, zoom, reading direction, spreads and position after reflow. |

For all three, verify search, source attribution, tracked folders, offline downloads and recovery after access loss. Removing a download preserves the saved item. Removing folder access leaves the original files intact.

## Cross-device sync

The goal is to save on one device and resume on another. M1 tests [portable state](ARCHITECTURE.md#library). Transport, account requirements, conflict resolution and delivery timing remain open.

## Code size

Run `./dev stats` to count nonblank tracked source lines by module. Count tests, probes and developer tools separately from product code. Exclude generated files and dependencies. Use growth to spot duplicated work and review how many modules a feature touches. There is no line limit.

## Performance checks

The [core budget](../core/perf_tests.blood) allows no heap allocations or buffer copies when reading sources and favorites for a loaded playlist. Tests use 1,000 entries. Run `./dev bench` for 10,000 rows. The application measures favorite lookups. The core playlist benchmark also resolves sources. Import, rendering and scrolling need separate measurements.

Compare release builds on the same device and workload across at least three runs. Measure time to first playback or page, interruptions, missed frames, peak memory and idle CPU. Report package size at equivalent functionality.

The reference Android ARM64 APK measured 37,423,283 bytes at app revision `fdbb0820` and plugin revision `5e7bdd44`. This is a baseline for music. Establish separate baselines for video and books.
