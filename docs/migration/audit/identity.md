# Identity and source matching

[Baselines](../inventory.md). Findings below come from source inspection. The scenarios are proposed tests.

## Observed behavior

| Concern | Rust and plugins | Blood |
| --- | --- | --- |
| Identity | In vehicoule/crates/vehicoule-core/src/model.rs, MediaId is independent of MediaItem.isrc. ProviderRef records a plugin, role, provider item ID and pin. | [Recording, Cut and Edition](../../../core/identity.blood) use opaque numeric IDs supplied by fixtures. Production allocation and cross-device reconciliation remain open. |
| Ownership | In db.rs, attach_provider_ref_conn uses a unique plugin, role and provider item key. Its ordinary conflict path can update zero rows without reporting a conflict. | [Catalog.link](../../../core/catalog.blood) accepts the same association repeatedly and reports SourceConflict for a different owner. This is intentional. |
| Explicit override | In db.rs, set_playback_override clears previous playback pins and calls attach_provider_ref_conn with allow_rebind=true in a transaction. The SQL can move a playback reference from another item. | Catalog.unlink and link are separate. No explicit override or undo action exists. |
| Matching | matcher.rs ranks candidates and fingerprint.rs compares audio. In vehicoule-plugins/crates/vehicoule-contract/src/lib.rs, TrackCandidate and EditionHints carry evidence. | No candidate ranking or verification policy. The caller must establish equivalence before linking. |
| Availability | Rust tracks download lifecycle in DownloadStatus. | Catalog.resolve prefers any linked download and skips disabled stream providers. The host must keep incomplete or revoked copies out of the usable set. |
| Progress | PlaybackProgress in model.rs references media identity. | [Sessions](../../../core/sessions.blood) retain one selected music position, video by cut and reading locations by edition and layout. |

## Proposed acceptance scenarios

| Owner | Given and action | Expected result |
| --- | --- | --- |
| Core | Compare same-title studio and live recordings, including contradictory ISRC evidence. | Keep separate identities. Record a conflict for review. Titles and external codes alone cannot force a merge. |
| Core and adapter | Rank the same candidates in reverse order, then supply no candidates. | Resolve ties deterministically or request review. Empty input yields no match. Evaluate legacy thresholds on labelled fixtures before adopting them. |
| Application | Link a source twice to A and then attempt automatic reassignment to B. | The repeat is silent. The conflict identifies A and leaves both items unchanged. |
| Application | Explicitly correct a mistaken link and undo the correction after the owner has changed again. | Require the expected current owner. Reject stale corrections. Preserve both items, their playlist occurrences and progress. |
| Adapter and core | Pin a stream, disable its provider and revoke a partial download. | Exclude both sources. Offer a usable fallback or show unavailable while preserving the saved item. |
| Storage | Import the same provider reference concurrently, then import the same raw identifier in another media namespace. | One identity for the first pair. Keep the unrelated item separate. |

A provider reassignment and a library merge have different consequences. Decide how to reconcile divergent progress and user edits before implementing a destructive merge. Keep temporary preview URLs on the device.
