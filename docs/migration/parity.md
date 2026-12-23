# Journey coverage

The [audit notes](inventory.md) describe the starting revisions. Recommendations in individual reports are hypotheses until adopted in [decisions](../DECISIONS.md). This table tracks what has been demonstrated and the next acceptance test. M2 uses controlled adapters. M5 repeats the journeys with real hosts.

| Journey | Current evidence | Remaining acceptance test and owner |
| --- | --- | --- |
| Save, favorite, unsave | [Application test](../../app/save_tests.blood) covers a library snapshot and independent active playback. | Storage must restore metadata and preserve membership after process death. |
| Correct a source association | [Catalog tests](../../core/catalog_tests.blood) reject conflicting owners. | Core must reject ambiguous matches and stale reassignment without changing progress. |
| Lose an offline copy | [Download updates](../core/downloads.md) publish verified copies and unlink revoked ones. Catalog exclusions allow another copy or enabled stream. | The host must verify bytes and grants, retry each candidate at most once and retain the current position. |
| Browse music | [Music](../core/music.md) supports ordered credits, optional disc numbers and repeated tracks. | Preserve metadata across restart and provider refresh. Verify artist and album navigation. |
| Search across providers | [Search](../core/search.md) handles partial replies, cancellation and stable final ordering. | Connect provider requests, deadlines and pagination. Contract SearchInput has a limit and no cursor. |
| Edit offline on two devices | Current snapshots represent one writer. | Core must detect stale edits and distinguish independent occurrences before any transport is selected. |
| Clear history | Progress and saved membership are separate. | Specify retention and verify clear does not remove a library item or resurrect deleted history after sync. |
| Use Flutter | [Dart smoke test](flutter-bridge.md) passes synchronously. | Bridge must deliver asynchronous changes on the correct thread and discard callbacks after close. |
| Replace a provider | Signed Wasm guests exist in the sibling checkout. | Host must exercise version negotiation, capabilities, cancellation, update failure and offline recovery against fixtures. |
| Restore a large collection | Current checkpoint rewrites full JSON. | Storage must measure restart, memory and mutation cost on 10,000 mixed items and cover upgrades. |
| Queue after restore | [Near-limit regression](../../core/session_invalid_tests.blood) verifies repeated failures preserve both orders and a decodable snapshot. | Host must issue fresh session IDs and handle QueueExhausted explicitly. |
| Seek under delayed delivery | [Backend tests](../../app/backend_tests.blood) distinguish the latest confirmed seek, including backward jumps and rejected requests. | Decoder must tag at capture time and enforce cancellation deadlines. |
| Watch an alternate cut | [Media test](../../app/media_tests.blood) exercises explicit resume and independent positions. | Audio and subtitle selections are load-scoped. Add series, seasons, episodes, completion and real decoder control. |
| Read while listening | Application actions retain passage and fixed-page progress independently across restart. | Named bookmarks survive checkpoint migration. Verify locations against real reflow and fixed-page readers. |
| Find lyrics | Timed lines and words are searchable by playhead. The application rejects obsolete loads. | Distinguish unavailable from failure across the adapter. Preserve timing, language and stale-load protection. |
