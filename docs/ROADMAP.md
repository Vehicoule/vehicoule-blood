# Core-first roadmap

See [status](STATUS.md) for the current handoff and [decisions](DECISIONS.md) for rationale. The [previous plan](archive/PLAN.md) uses different milestone numbers.

## Milestones

| Stage | Exit criteria |
| --- | --- |
| M0 · Tooling | Reproduce pinned setup, checks and tests on Apple Silicon. Keep diagnostics runnable. |
| M1 · Scope and feasibility | Trace each user journey across Rust, Dart, plugins and Blood. Classify gaps, defects and intentional differences. Assign tests and ownership. Exercise a minimal Dart to Blood call, result disposal, event and teardown, or document a verified alternative. |
| M2 · Headless behavior | Cover library, identity, search, music, video, books, history, bookmarks, downloads, source fallback and sync rules through application actions with deterministic adapters. Test cancellation, concurrent edits, revoked access, retries and stale events. |
| M3 · Durability and API v1 | Verify version upgrades, crash recovery, metadata persistence and bounded operations on 10,000 mixed items. Record timings and memory. Publish compatibility fixtures for commands, results, errors and events. |
| M4 · Flutter integration | Drive the same application from the existing shell. Verify initial state, changes, disposal, reconnect and restart on Android and macOS with controlled providers. |
| M5 · Providers and playback | Run signed Wasm guests with host limits. Verify search, resolution, real playback or reading, source loss, offline copies and resume for each medium. |
| M6 · Product parity | Run the audited journeys end to end. Resolve or explicitly document each deviation. Include original gaps and failure cases. |
| M7–M8 · Blood UI research (on hold) | Keep the existing experiments reproducible. No client rewrite is scheduled. |
| M9 · Distribution | Validate upgrades, performance budgets and release artifacts on Android, macOS, Windows and Linux. Record remaining platform limits. |

**Pause after M6.** Present an emulator demo, performance results, remaining feature gaps and technical debt. Wait for user approval before proceeding.

Flutter remains the product UI. Verify motion, accessibility, localization, both themes and compact and desktop layouts in Flutter. Distribution does not depend on M7–M8. Revisit a Blood client only by explicit decision ([D63](DECISIONS.md#d63)).

Keep I/O in adapters. Define provider capabilities and failure semantics during M1–M2 so real providers can be integrated later. Preserve public behavior through versioned compatibility tests. Reopen decisions when integration exposes a missing requirement.
