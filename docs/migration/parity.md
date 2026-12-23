# Journey coverage

The [audit notes](inventory.md) describe the starting revisions. Recommendations in individual reports are hypotheses until adopted in [decisions](../DECISIONS.md). This table tracks what has been demonstrated and the next acceptance test. M2 uses controlled adapters. M5 repeats the journeys with real hosts.

| Journey | Current evidence | Remaining acceptance test and owner |
| --- | --- | --- |
| Save, favorite, unsave | [Application test](../../app/save_tests.blood) covers a library snapshot and independent active playback. | Recording metadata survives process restarts. Add durable album and edition catalogues. |
| Correct a source association | [Matching tests](../../core/matching_tests.blood) cover ambiguous evidence and conflicting takes. [Link tests](../../app/matching_tests.blood) protect existing owners. | [Correction tests](../../core/correction_tests.blood) cover stale owners, undo and replay. Verify persistence of the corrected association. |
| Lose an offline copy | [Download updates](../core/downloads.md) publish verified copies and unlink revoked ones. Catalog exclusions allow another copy or enabled stream. | [Playback retries](../../app/playback_retry_tests.blood) preserve position and reject old decoder events. Host must verify bytes and grants. |
| Browse music | [Music](../core/music.md) supports ordered credits, optional disc numbers and repeated tracks. | Preserve metadata across restart and provider refresh. Verify artist and album navigation. |
| Search across providers | [Search](../core/search.md) handles partial replies, per-provider expiry, cancellation and stable final ordering. | Connect real provider requests, timers and pagination. Contract SearchInput has a limit and no cursor. |
| Edit offline on two devices | [Progress merge](../../core/sync_progress_tests.blood) detects conflicting changes per slot. [Typed edits](../../app/playlist_edits_tests.blood) distinguish missing occurrences. | Core must detect stale edits and distinguish independent occurrences before any transport is selected. |
| Clear history | Sequenced clear and opt-out reject delayed observations without affecting progress. | Database v3 restores privacy preferences and rejects old observations after restart. Test resurrection after cross-device sync. |
| Use Flutter | [Dart smoke test](flutter-bridge.md) passed synchronous buffer and asynchronous owner-thread tests on macOS. | Exercise Flutter on both hosts, variable-size events and reconnect during shutdown. |
| Replace a provider | Signed Wasm guests exist in the sibling checkout. | Host must exercise version negotiation, capabilities, cancellation, update failure and offline recovery against fixtures. |
| Restore a large collection | Full JSON checkpoint verified across processes for 10,000 mixed items and 2,500 recording details. | Measure database restart, memory and mutation cost on target devices. |
| Queue after restore | [Near-limit regression](../../core/session_invalid_tests.blood) verifies repeated failures preserve both orders and a decodable snapshot. | Host must issue fresh session IDs and handle QueueExhausted explicitly. |
| Seek under delayed delivery | [Backend tests](../../app/backend_tests.blood) distinguish the latest confirmed seek, including backward jumps and rejected requests. | Decoder must tag at capture time and enforce cancellation deadlines. |
| Watch an alternate cut | [Media test](../../app/media_tests.blood) exercises explicit resume and independent positions. | Audio and subtitle selections are load-scoped. Catalogue refresh rejects stale episode selections. Add completion and real decoder control. |
| Read while listening | Application actions retain passage and fixed-page progress independently across restart. | Named bookmarks survive checkpoint migration. Verify locations against real reflow and fixed-page readers. |
| Find lyrics | [Bounded LRC parsing](../../core/lrc_tests.blood) retains timed lines and words. The application rejects obsolete loads. | Distinguish unavailable from failure across the adapter. Preserve timing, language and stale-load protection. |
| Configure a device | [Settings audit](audit/settings.md) inventories shell preferences. | Adapter must restore per-device settings without exporting grants, credentials or transient URLs. |
| Reattach a client | [Event audit](audit/events.md) describes direct application changes. | Rebuild current state on attachment and reject commands from a retired client. Exercise dropped notifications and typed errors. |
| Browse books and episodes | Work, edition, chapter and layout bounds are available in memory. Cut and edition progress survives restart. | Core must keep translated editions and alternate cuts separate while navigating chapters or ordered episodes. |
| Use a local file | File keys are device-local. | Adapter must revalidate access after a move or grant loss and preserve library identity when relinking verified copies. |
