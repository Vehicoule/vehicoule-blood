# Download lifecycle

[Download](../../core/downloads.blood) models one device-local job. The host supplies a job ID unique across live callbacks, a fresh local source ID and the canonical item. Pass the same catalog to every update. Keep source IDs reserved for the job lifetime.

1. Start a transfer and tag callbacks with the returned attempt. Progress is an absolute byte count. Ignore duplicates and regressions.
2. Pause freezes progress. After the adapter verifies that the remote object still matches the partial copy, resume and read the new attempt token before dispatching more work. If the object changed, discard the partial copy and start a fresh job.
3. Completion starts verification. Only report Verified after checking integrity and access and committing the final file. A conflicting source leaves the job in verification and preserves the existing link.
4. Revocation removes a published link. The [application tests](../../app/availability_tests.blood) verify fallback to an enabled stream. Cancellation or failure before publication never creates a playable source.

This model performs no network, disk or integrity operations. The adapter still owns transfer cancellation, resumption validators, cleanup, storage quotas, durable recovery and access checks. A revoked job may start again only after the host obtains fresh access.

The [application coordinator](../../app/download_coordinator.blood) bounds active, paused and verifying jobs per session. A ticket identifies the session, job, source and item. A published copy is visible only while its catalog link exists. Duplicate callbacks and retired attempts cannot publish a copy. The coordinator is in memory only. API v1 still lacks `download.*` commands and provider content has no authorized byte source. The Flutter Blood host separately imports user-picked local audio through its [OfflineStore](../../../vehicoule/apps/flutter/lib/blood/offline_store.dart) (verified SHA-256 copy, durable local catalog, native `LocalAudioPort` playback) without wiring a Blood core transfer adapter.

## Android media diagnostic

[OfflineCopy](../../probes/media/android/OfflineCopy.java) takes its expected length and SHA-256 from a generated local original. It writes a private temporary file in 64 KiB chunks, syncs it, reads it back and verifies the digest. The final authorization check precedes [exclusive rename](../../probes/media/android/check.c) with `RENAME_NOREPLACE` on API 30+. A concurrent publisher keeps its file. There is no overwrite fallback.

The diagnostic covers empty and multi-chunk files, truncated and oversized input, wrong digests, revocation before, during and after transfer, and a competing writer. Each copy drives the Blood [Download](../../probes/media/publication.blood) state machine (`begin`, `complete`, `end`) over JNI: a completed-but-unverified copy stays unavailable in the Blood catalog, every refused publication transitions the job to failed and rejects late verification, and a successful exclusive rename publishes and resolves the expected download source. The audio, video, text and PDF checks all reopen verified copies after deleting their originals. Authorization is a controlled predicate. Network transfer, grant races after the final check, crash durability of the directory entry and durable job recovery across restarts remain open.
