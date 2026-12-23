# Migration inventory

| Checkout | Baseline | Role |
| --- | --- | --- |
| vehicoule | fdbb0820e47b6c6c59d0eca2e90a6a992217fe4e | Rust behavior, Flutter workflows and host adapters |
| vehicoule-plugins | 5e7bdd44eca1660825f5667f61e96e9dc7473852 | Contract, guests, conformance and signed catalog |
| vehicoule-blood | aa716b5 | Pre-reorganization implementation and diagnostics |

Start with the [earlier review](../MIGRATION.md). For each journey, record evidence, target behavior, known failures, owning layer and a falsifiable acceptance test. Distinguish observed failures, code inspection and proposed behavior. An absent feature in the old client can still be required by the [product goals](../VISION.md).

## Reviewed findings

- [Identity and source matching](audit/identity.md) covers automatic conflicts and explicit overrides.
- [Dart bridge experiment](flutter-bridge.md) records the first native interoperability test.
