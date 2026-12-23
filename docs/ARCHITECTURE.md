# Architecture

Proposed boundaries for the [M1 scenarios](PLAN.md#m1-scenarios). The core is still in design.

## Library

| Concept | Example | What depends on it |
| --- | --- | --- |
| Library item | A saved recording | Favorites and playlist references |
| Edition or version | A film cut or book translation | Compatible playback or reading progress |
| Source | A provider entry, local file or completed download | Availability and access on this device |
| Queue entry | The second occurrence of a track | Selection and reordering |
| Load | One attempt to play an entry | Which backend events the session accepts |

A search result can play before it is saved. Saving creates or reuses a stable library identity. Link sources only when they represent the same content. Matching titles alone are insufficient. If all sources disappear, keep the saved item and show it as unavailable.

Separate portable library state from device access. A phone may have a downloaded album while a laptop can only stream it. Both should recognize the album. File paths, access grants, temporary stream URLs and cache entries stay on the device.

## Sessions and views

- The library owns saved changes. A favorite updates the list and player from one write. An older page cannot undo it.
- The playback session owns queue order, active load and transport state. It survives window recreation. Ignore events from previous loads.
- The reader stores a passage locator for reflowable text and a page identity for fixed layouts. Audio and video use time positions.
- Views own focus, gestures and layout. Keep I/O off the drawing thread. Position updates should redraw only visible time controls.
- Platform adapters handle files, audio focus, system controls, decoding and surfaces. Keep library and playback policy in Blood.

## Providers

Use the [pinned plugin contract and conformance suite](https://github.com/Vehicoule/vehicoule-plugins/tree/5e7bdd44eca1660825f5667f61e96e9dc7473852). The sibling repository owns the contract, kernel and trust implementation.

Only contact enabled providers. The host verifies signatures, prevents rollback, enforces revocation and checks each request and redirect. Players receive opaque, revocable handles. Media bytes, downloads and artwork stay in the host. Use established TLS and signature libraries in production. [Blood 0.0.19](https://github.com/anomalyco/blood/releases/tag/v0.0.19) marks its implementations as unaudited.

For Wasm, validate imports and resource limits before execution. Enforce memory, fuel and time budgets. The [import probe](../probes/wasm/check.mjs) checks a single Extism callback. Full conformance requires the real host, including malformed output, cancellation and timeout cases.
