# Project status

**M1 active.** M0 was verified on Apple Silicon. The previous branch is preserved at tag `archive/pre-core-first` (aa716b5). Use the [new milestones](ROADMAP.md#milestones).

## Working baseline

- [Core](../core/) and [application](../app/) cover library actions, source choice, editable queues, shuffle, repeat, seek and progress with simulated backends.
- [Storage](../storage/) restores versioned library and session checkpoints on macOS. Library JSON v1 to v2 migration preserves existing items and adds named bookmarks. Metadata persistence, database schema migrations, scale and Android storage remain open.
- [Rendering](../probes/render/) and [web](../probes/web/) stay in place for reproducibility. The Library visual was rejected. No production player or Blood provider integration has been demonstrated.
- Manual music navigation, timed lyrics, video track selection and bookmark editing work through Application with synthetic data.
- The [Dart bridge probe](migration/flutter-bridge.md) passed 100 synchronous sessions on macOS. Flutter integration and asynchronous delivery remain open.
- [Search](core/search.md) and [downloads](core/downloads.md) accept controlled host events. Real provider I/O and offline storage remain open.
- [Journey coverage](migration/parity.md) tracks early M2 work on independent unsave and per-attempt source exclusions. Host retries remain open.

## Next

1. All 22 [domain reports](migration/inventory.md) are available. Verify remaining proposals against source and fixtures before adoption.
2. Verify thread ownership across asynchronous Flutter calls. Check allocation ownership, callbacks and shutdown before freezing any interface.
3. Queue allocation now fails before exhaustion. Ensure fresh session IDs at the host boundary and integrate seek tags with the decoder. Video and reading actions are available through Application.

Use [verification commands](../CONTRIBUTING.md#find-the-relevant-test) and update this handoff when evidence changes.
