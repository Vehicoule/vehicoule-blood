# Project status

**M1 active.** M0 was verified on Apple Silicon. The previous branch is preserved at tag `archive/pre-core-first` (aa716b5). Use the [new milestones](ROADMAP.md#milestones).

## Working baseline

- [Core](../core/) and [application](../app/) cover library actions, source choice, editable queues, shuffle, repeat, seek and progress with simulated backends.
- [Storage](../storage/) restores versioned library and session checkpoints on macOS. Metadata persistence, migrations, scale and Android remain open.
- [Rendering](../probes/render/) and [web](../probes/web/) stay in place for reproducibility. The Library visual was rejected. No production player or Blood provider integration has been demonstrated.
- The [Dart bridge probe](migration/flutter-bridge.md) passed 100 synchronous sessions on macOS. Flutter integration and asynchronous delivery remain open.

- [Journey coverage](migration/parity.md) tracks early M2 work on independent unsave and per-attempt source exclusions. Host retries remain open.

## Next

1. Consolidate [audit findings](migration/inventory.md) into testable requirements. Track unsupported features separately from regressions.
2. Verify thread ownership across asynchronous Flutter calls. Check allocation ownership, callbacks and shutdown before freezing any interface.
3. Prioritize data loss and runtime failures. Check queue allocation near the serial limit and session ID freshness during restore.

Use [verification commands](../CONTRIBUTING.md#find-the-relevant-test) and update this handoff when evidence changes.
