# Download lifecycle

[Download](../../core/downloads.blood) models one device-local job. The host supplies a job ID unique across live callbacks, a fresh local source ID and the canonical item. Pass the same catalog to every update. Keep source IDs reserved for the job lifetime.

1. Start a transfer and tag callbacks with the returned attempt. Progress is an absolute byte count. Ignore duplicates and regressions.
2. Pause freezes progress. After the adapter verifies that the remote object still matches the partial copy, resume and read the new attempt token before dispatching more work. If the object changed, discard the partial copy and start a fresh job.
3. Completion starts verification. Only report Verified after checking integrity and access and committing the final file. A conflicting source leaves the job in verification and preserves the existing link.
4. Revocation removes a published link. The [application tests](../../app/availability_tests.blood) verify fallback to an enabled stream. Cancellation or failure before publication never creates a playable source.

This model performs no network, disk or integrity operations. The adapter still owns transfer cancellation, resumption validators, cleanup, storage quotas, durable recovery and access checks. A revoked job may start again only after the host obtains fresh access.
