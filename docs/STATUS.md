# Project status

**M2 active.** The M1 inventory and macOS Dart feasibility trial are complete. M0 was verified on Apple Silicon. The previous branch is preserved at tag `archive/pre-core-first` (aa716b5). Use the [new milestones](ROADMAP.md#milestones).

## Working baseline

- [Core](../core/) and [application](../app/) cover library actions, source choice, editable queues, shuffle, repeat, seek and progress with simulated backends.
- [Storage](../storage/) restores versioned library and session checkpoints on macOS. Library JSON v1 to v2 migration preserves existing items and adds named bookmarks. Database v3 restores history and privacy controls alongside recording metadata. Both v1 and v2 migrate on save. A restart test covers 10,000 mixed items on macOS. Album and book metadata and Android storage remain open.
- [Rendering](../probes/render/) and [web](../probes/web/) stay in place for reproducibility. The Library visual was rejected. No production player or Blood provider integration has been demonstrated.
- Manual music navigation, bounded LRC parsing, catalogue-checked video playback, track selection and bookmark editing work through Application with synthetic data. Checked playlist edits reject stale revisions across concurrent edits, recreation and session changes. Local file verification rejects retired callbacks and preserves canonical items on relink.
- The [Dart bridge probe](migration/flutter-bridge.md) passed 100 synchronous sessions and 39 asynchronous commands on macOS. The actual Flutter shell and Android bridge remain open.
- [Books](../core/books.blood) validate bookmark coordinates against known chapter and layout bounds. [History](../core/history.blood) preserves retention, order, opt-out and the last sequence across process restarts.
- [Search](core/search.md) and [downloads](core/downloads.md) accept controlled host events. A host deadline settles one provider and preserves partial results. Real provider I/O and offline storage remain open.
- [Journey coverage](migration/parity.md) covers stream correction and undo, audio interruptions and decoder replacement with fresh loads. Application merges progress per cut, edition or layout and protects the active cut. Music pages use indexed disc groups. Lyrics callbacks and attached clients reject stale operations. Real host retries and cross-device transport remain open.

## Next

1. Use the 22 [domain reports](migration/inventory.md) to check portable playlist identity, cross-device privacy, book and episode navigation, and provider capabilities.
2. Complete headless scenarios in the [coverage table](migration/parity.md). Retain asynchronous payload ownership and Flutter shutdown tests for M4.
3. Queue allocation now fails before exhaustion. Ensure fresh session IDs at the host boundary and integrate seek tags with the decoder. Video and reading actions are available through Application.

Use [verification commands](../CONTRIBUTING.md#find-the-relevant-test) and update this handoff when evidence changes.
