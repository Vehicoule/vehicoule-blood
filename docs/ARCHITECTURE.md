# Architecture

The [Blood core](../core/) runs the [original scenarios](archive/PLAN.md#m1-scenarios) in memory. It takes explicit inputs and returns decisions. Adapters will perform I/O and feed events back to the core. Blood checks permissions where services are provided. `./dev check core` and `./dev check app` also scan public signatures for `std.sys` and `std.os` dependencies.

## Application boundary

The [workspace](../workspace.blood) keeps core and app free of host capabilities. The storage adapter and its diagnostic depend on the core and have explicit filesystem access. The host moves the library and sessions into one [Application](../app/application.blood) and keeps it across view recreation. Views borrow rows for a read and keep stable IDs across mutations. Use `blood map app --sig` from the root to inspect the API.

Call typed methods and use the returned `Change` to choose what to refresh. Track metadata changes identify the recording. A favorite change identifies the item shared by search results, playlist rows and the mini-player. Use the active entry to distinguish duplicate queue slots. Saving adds an item to the saved list. Unsave emits Unsaved only when it removes membership. It preserves all other state. A position change identifies only the active load. Repeated values and stale callbacks return `None`. A newly attached view reads current state directly.

### Flutter client

Flutter owns presentation, gestures and animations. It calls the Blood application for domain operations ([D63](DECISIONS.md#d63)). Keep transport handles, allocation, event delivery and cancellation in the bridge. Neither Dart nor the provider host owns a second library or queue. Test the bridge before committing to an ABI. The product client lives in [apps/flutter](../apps/flutter/README.md); the former `vehicoule` repository remains the legacy reference ([D66](DECISIONS.md#d66)).

## Library

[Library](../core/library.blood) owns saved items, favorites and ordered music playlists. A recording can appear twice in a playlist and share one favorite. Views borrow the current rows and key them by PlaylistEntry. Removing or moving a row returns PlaylistEdited for that playlist. A move resolves both entries before changing order. Passing no destination moves the row to the end. An unknown or already removed entry produces no change. IDs are unique within a library lifetime. The library checkpoint preserves both the entries and the allocator high-water mark. A search result can play before anyone saves it.

[Metadata](../core/metadata.blood) stores display titles, [ordered artist credits](core/music.md), optional artwork, duration, ISRC and explicit status by recording. The application lends the same details to each occurrence. Updating a title or receiving a cover does not save the recording or change playback.

[Music](../core/music.blood) holds artist identities and album details. The album key is the same ID as `Item.Album`. A recording's display credit can differ from its album artist. Album metadata and ordered tracklists arrive independently. A missing list means the tracks have not been supplied. A known empty list has zero entries. [Adding an album](../app/playlists.blood) copies the recording IDs in their current order, including duplicates. Later catalog changes leave that playlist untouched.

The host passes the local catalog to [availability](../app/availability.blood) when rendering a row. A stream exposes the provider identity. File and download choices expose only the source kind. Resolve again before playback because access may have changed since the row was drawn.

Fixtures supply [canonical IDs](../core/identity.blood). Link sources only after establishing equivalence. Titles alone are insufficient.

- Give live takes and remasters separate recording IDs by default.
- Share video progress across audio tracks on the same timeline. Give a different cut its own ID.
- Give translations and incompatible text revisions separate edition IDs.

[Catalog](../core/catalog.blood) belongs to one device. Each source maps to one item. A completed download takes priority, followed by the first usable source in link order. Streams require an enabled provider. On failure the host supplies all previously attempted sources to resolve_excluding for the same request. Stop on exhaustion and reset exclusions for a new request. The adapter still checks access before opening a file. Losing every source leaves the saved item intact. Keep paths, grants, stream URLs and caches on the device.

## Sessions and views

[Sessions](../core/sessions.blood) keeps one active music or video load. The host assigns a fresh session ID to each new queue. Entries and loads carry this ID so callbacks cannot cross sessions. An entry identifies one occurrence by a session-scoped serial. Reordering never renumbers entries. Enqueue fails with QueueExhausted before consuming the reserved maximum serial, leaving the snapshot valid. Each play attempt gets a fresh load, even for the same entry. Accept position and end events only for that load. An end event returns `Ignored`, `Stopped` or `Advanced` with the next playback request. Video pauses music until explicit resume. Moving a session into a checkpoint preserves progress and the load counter. Restoration always starts paused.

Shuffle moves the selected entry to the front and randomizes the remainder with an explicit seed. Reordering during shuffle changes only the effective order. Additions and removals affect both orders. Disabling shuffle restores the original order with those membership changes. Removing the selected entry clears music progress and stops music without interrupting video. Repeat-one restarts the selected entry with a fresh load. Repeat-all wraps at the end of the effective order.

The [transport commands](../app/transport.blood) expose a borrowed queue to the host. Stop and error callbacks must carry a load ID. A late stop for a previous play attempt cannot pause the current one. Each seek carries a serial within the load. While a request is pending, the UI can display its target and untagged position samples are ignored. Only the newest response can commit a position. A rejection retains the last confirmed sample. The host resolves every current request, including timeouts. Before the first successful seek, use position. After a successful seek, tag samples at capture time with the confirmed request and use position_after_seek. A rejected request leaves the previous tag valid. Untagged or superseded samples cannot overwrite a confirmed position. Decoder integration remains open.

[Reading](../core/reading.blood) can proceed alongside playback. Reflowable text uses a section and UTF-8 byte offset within that section. Fixed pages belong to a specific layout of an edition. The [application](../app/reading.blood) reports PassageChanged by edition and PageChanged by layout. Repeating the same location is silent.

Keep the session alive across window recreation. Views own focus, gestures and layout. Position updates should redraw only visible time controls. Platform adapters handle files, audio focus, system controls, decoding and surfaces off the drawing thread.

[Bookmarks](../core/bookmarks.blood) use caller-supplied stable IDs. The application adds, renames and removes them independently of reading progress. Two bookmarks can point at the same passage. Persist their insertion order and retain the edition or layout with every location.

[Manual skips](../app/navigation.blood) require the active music load. Repeat-one applies to natural ends only. In a one-entry repeat-all queue a manual wrap reopens the same occurrence at the confirmed position. A paused or stale command is ignored.

[Timed lyrics](../core/lyrics.blood) support optional word timestamps and signed offsets. A binary search selects the last line or word starting at or before the playhead. The [application](../app/lyrics.blood) rejects a retired load. [Video track choices](../app/video.blood) belong to one load and never move the cut's playhead. The host still needs to apply these choices to the decoder.

## Recent activity

The host supplies [History](../core/history.blood) with a capacity and one increasing sequence for observations and privacy controls. Assign sequence numbers at capture time. Apply privacy controls in order before admitting newer observations. Clear, remove and recording toggles advance the sequence even when they leave the visible list unchanged. Never reuse a sequence across active producers. Restore history before admitting observations. Resume numbering with `History.next_sequence()`. A missing next sequence signals exhaustion. Retention is capped at 65,536 entries. Persist privacy changes even when the visible rows did not change.

## Persistence

[Book catalogue JSON v1](../core/books_snapshot.blood) stores work and edition metadata, ordered chapter bounds and fixed layout counts. A missing work can be filled in after its edition. Each chapter list or layout requires a known edition. No supplied chapters, an empty supplied list and a layout with zero pages are distinct states. Bookmarks and reading progress use their own snapshots. [Restore tests](../app/book_restore_tests.blood) check navigation after decoding all three and revalidate a bookmark if chapter lengths change. Database v4 includes this catalogue.

Library JSON v2 adds a required bookmark array. A strict v1 reader upgrades legacy data in memory on load. The next explicit save writes v2. Session JSON remains at version 1. Database v2 added recording metadata and v3 added history JSON v1. Database v4 adds music, books, video, stream links and device settings. Older versions get empty catalogues and default preferences. A v1 database loads with empty metadata. Versions 1 and 2 load with zero retained history until the host supplies a retention policy. The next successful save upgrades the schema atomically.

Database v5 adds [provider references](../core/provider_refs_snapshot.blood) to the same transaction. The host owns the registry alongside the stream catalogue. A plugin ID maps to one local provider number. A media ID maps to one entry number within that plugin. Both directions preserve exact strings. A binding can survive removing a stream, and restoring one never authorizes playback. Databases through v4 restore empty maps. The codec limits each family to 16,384 rows, each identifier to 1,024 UTF-8 bytes and the complete payload to 4 MiB. The byte limit can bind first. A failed encode leaves the previous database intact.

The host calls [storage.save](../storage/checkpoint.blood) with borrowed library, session, metadata, history and resource views at an explicit checkpoint. The adapter writes all nine versioned JSON payloads in one bsqlite transaction. It decodes all outgoing payloads before opening the database and validates existing data before replacement. Reject unknown JSON fields. Bump the database version for every incompatible payload change, including new fields. A payload that violates a supported database version is corrupt. The whole checkpoint is device-local. A portable export must omit device settings and revalidate provider bindings on the destination.

One host writer owns the path. Serialize saves and report contention (`Busy`) to that owner. Only a missing path (`NotFound`) is a first launch. A newer database version (`Unsupported`) requires a compatible build. Invalid contents (`Corrupt`) include an empty file, a truncated or invalid header, a missing checkpoint table or row and nonpositive versions. They require recovery. For these and other read errors, retain the original file and surface the error. Never initialize over it. If the user chooses a fresh start, use a separate path and keep the original database and sidecars together for recovery. Automatic quarantine and a recovery UI remain open.

The adapter currently rewrites the whole checkpoint, so keep it off the frame path and avoid saving every playback tick.

On restart, supply a fresh session ID. Queue occurrence serials, selection, progress, original order, effective order and repeat survive. The new session starts paused. Load IDs expire. Rebuild device access after restoring stream associations. Combine verified host access with DeviceSettings.allows_provider before configuring each provider. Never export the device settings column as portable library data. Recording details include artwork identities. The host restores artwork bytes separately.

## Providers

Use the [pinned plugin contract and conformance suite](https://github.com/Vehicoule/vehicoule-plugins/tree/5e7bdd44eca1660825f5667f61e96e9dc7473852). The sibling repository owns the contract, kernel and trust implementation.

Create the provider catalogue with `Catalog.for_host()`. Supply the verified effective permissions with `configure`, admit resolved streams with `link_stream` and recheck at resolution. `Catalog.new()` supports pre-authorized local fixtures. Use `plan_lyrics` and `authorize_lyrics` immediately before dispatching each fetch, including fallbacks.

Only contact enabled providers. The host verifies signatures, prevents rollback, enforces revocation and checks each request and redirect. Players receive opaque, revocable handles. Media bytes, downloads and artwork stay in the host. Use established TLS and signature libraries in production. [Blood 0.0.22](https://github.com/anomalyco/blood/releases/tag/v0.0.22) marks its implementations as unaudited.

For Wasm, validate imports and resource limits before execution. Enforce memory, fuel and time budgets. The [import probe](../probes/wasm/check.mjs) checks a single Extism callback. Full conformance requires the real host, including malformed output, cancellation and timeout cases.


## Offline edits

Use [membership actions](../app/library_sync.blood) with the same canonical item and a common base. The adapter owns base revisions and delivery deduplication. Reconcile saved state separately from favorites. No device handle crosses this boundary.

[History actions](../app/history.blood) consume explicit operations. Store the receiver's next sequence with each agreed base. Assign a fresh local sequence on delivery. Suppression while recording is disabled discards an incoming access. On conflict, retain the original base and require reconciliation. Never automatically retry a conflicting access against a newer base. Exchange neither local retention settings nor recording preferences. Do not infer removals from missing rows. Network transport, operation IDs and durable base tracking remain open.
