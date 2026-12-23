# Project status

**M1 active.** M0 was verified on Apple Silicon. The previous branch is preserved at tag `archive/pre-core-first` (aa716b5). Use the [new milestones](ROADMAP.md#milestones).

## Working baseline

- [Core](../core/) and [application](../app/) cover library actions, source choice, editable queues, shuffle, repeat, seek and progress with simulated backends.
- [Storage](../storage/) restores versioned library and session checkpoints on macOS. Metadata persistence, migrations, scale and Android remain open.
- [Rendering](../probes/render/) and [web](../probes/web/) stay in place for reproducibility. The Library visual was rejected. No production player, Flutter bridge or Blood provider integration has been demonstrated.

## Next

1. Consolidate [audit findings](migration/inventory.md) into testable requirements. Track unsupported features separately from regressions.
2. Prove the Flutter boundary on the pinned compiler. Check allocation ownership, callbacks and shutdown before freezing any interface.
3. Prioritize data loss and runtime failures. Check queue allocation near the serial limit and session ID freshness during restore.

Use [verification commands](../CONTRIBUTING.md#find-the-relevant-test) and update this handoff when evidence changes.
