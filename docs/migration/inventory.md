# Migration inventory

| Checkout | Baseline | Role |
| --- | --- | --- |
| vehicoule | fdbb0820e47b6c6c59d0eca2e90a6a992217fe4e | Rust behavior, Flutter workflows and host adapters |
| vehicoule-plugins | 5e7bdd44eca1660825f5667f61e96e9dc7473852 | Contract, guests, conformance and signed catalog |
| vehicoule-blood | 7f1ceca | Pre-reorganization implementation and diagnostics |

Start with the [earlier review](../MIGRATION.md). For each journey, record evidence, target behavior, known failures, owning layer and a falsifiable acceptance test. Distinguish observed failures, code inspection and proposed behavior. An absent feature in the old client can still be required by the [product goals](../VISION.md).

## Reviewed findings

- [Identity and source matching](audit/identity.md) covers automatic conflicts and explicit overrides.
- [Dart bridge experiment](flutter-bridge.md) records the first native interoperability test.

## Domain reports

Read [journey coverage](parity.md) first. Reports record the starting revisions. Specific fixes and thresholds remain proposals unless adopted in the decision record.

- [Library](audit/library.md), [music](audit/music.md), [search](audit/search.md) and [history](audit/history.md)
- [Local files](audit/files.md), [downloads](audit/downloads.md), [storage](audit/storage.md), [sync](audit/sync.md) and [performance](audit/performance.md)
- [Shell](audit/flutter.md), [events](audit/events.md) and [settings](audit/settings.md)
- [Contract](audit/contract.md), [runtime](audit/runtime.md), [provider behavior](audit/providers.md) and [catalog distribution](audit/catalog.md)
- [Queue](audit/queue.md), [playback](audit/playback.md), [video](audit/video.md), [books](audit/books.md) and [lyrics](audit/lyrics.md)
