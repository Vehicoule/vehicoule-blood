# Project status

**M3 active.** M2 passed the controlled headless scenarios on Apple Silicon (411 core and application tests). The M1 inventory and macOS Dart feasibility trial are complete. M0 was verified on Apple Silicon. The previous branch is preserved at tag `archive/pre-core-first` (aa716b5). Use the [new milestones](ROADMAP.md#milestones).

## Working baseline

- [Core](../core/) and [application](../app/) cover library actions, source choice, editable queues, shuffle, repeat, seek and progress with simulated backends.
- [Storage](../storage/) restores versioned library and session checkpoints on macOS. Library JSON v1 to v2 migration preserves existing items and adds named bookmarks. Database v3 restores history and privacy controls alongside recording metadata. Both v1 and v2 migrate on save. A restart test covers 10,000 mixed items on macOS. Book catalogue JSON v1 passes independent restore tests. Database integration for album and book metadata and Android storage remain open.
- [Rendering](../probes/render/) and [web](../probes/web/) stay in place for reproducibility. The Library visual was rejected. No production player or Blood provider integration has been demonstrated.
- Manual music navigation, bounded LRC parsing, catalogue-checked video playback, track selection and bookmark editing work through Application with synthetic data. Checked playlist edits reject stale revisions across concurrent edits, recreation and session changes. Local file verification rejects retired callbacks and preserves canonical items on relink.
- The [Dart bridge probe](migration/flutter-bridge.md) passed 100 synchronous sessions and 39 asynchronous commands on macOS. The actual Flutter shell and Android bridge remain open.
- [Books](../core/books.blood) validate bookmark coordinates against known chapter and layout bounds. [History](../core/history.blood) preserves retention, order, opt-out and the last sequence across process restarts.
- [Search](core/search.md) and [downloads](core/downloads.md) accept controlled host events. A host deadline settles one provider and preserves partial results. Real provider I/O and offline storage remain open.
- [Journey coverage](migration/parity.md) covers stream correction and undo, audio interruptions and decoder replacement with fresh loads. Application merges progress per cut, edition or layout and protects the active cut. Music pages use indexed disc groups. Lyrics callbacks and attached clients reject stale operations. Real host retries and cross-device transport remain open.

## M2 exit evidence

- [Offline journeys](../app/offline_journey_tests.blood) combine verified downloads, seek, source loss, retry, late callbacks, restart and history privacy. [Search plans](../app/search_plan_tests.blood) filter providers and returned media before applying limits.
- [Book navigation](../app/book_navigation_tests.blood) and [episode selection](../app/episode_navigation_tests.blood) cover stale views, layout boundaries, manual season changes and explicit cut choices.
- [Client pages](../app/library_pages_tests.blood) reject stale continuations. [Playlist reconciliation](../app/playlist_sync_tests.blood) retains surviving local keys. [Merge tests](../core/playlist_merge_tests.blood) exercise 10,000 occurrences and conservative conflict rules. Host-supplied replica IDs and base revisions are still fixtures.

## Next

1. M3 must persist album, edition and video catalogues, verified stream associations and device preferences. Keep file handles, grants and transient URLs out of durable portable state. Test migration from earlier database versions and interrupted upgrades.
2. Measure restart, mutation cost and memory on 10,000 mixed items. Publish versioned compatibility fixtures for commands, results, errors and events before the Flutter integration.
3. Keep the [journey table](migration/parity.md) current. Actual Flutter lifecycle and asynchronous payload ownership belong to M4. Provider execution, real media and grant verification belong to M5. Sync transport remains open under D22.

Use [verification commands](../CONTRIBUTING.md#find-the-relevant-test) and update this handoff when evidence changes.
