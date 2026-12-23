# Architecture

The [Blood core](../core/) runs the [M1 scenarios](PLAN.md#m1-scenarios) in memory. It takes explicit inputs and returns decisions. Adapters will perform I/O and feed events back to the core. Blood checks permissions where services are provided. `./dev check core` and `./dev check app` also scan public signatures for `std.sys` and `std.os` dependencies.

## Application boundary (M2.1)

The [workspace](../workspace.blood) contains two packages with no host capabilities. The host moves the library and sessions into one [Application](../app/application.blood) and keeps it across view recreation. Views borrow rows for a read and keep stable IDs across mutations. Use `blood map app --sig` from the root to inspect the API.

Call typed methods and use the returned `Change` to choose what to refresh. Track metadata changes identify the recording. A favorite change identifies the item shared by search results, playlist rows and the mini-player. Use the active entry to distinguish duplicate queue slots. Only saving adds an item to the saved list. A position change identifies only the active load. Repeated values and stale callbacks return `None`. A newly attached view reads current state directly.

## Library

[Library](../core/library.blood) owns saved items, favorites and ordered music playlists. A recording can appear twice in a playlist and share one favorite. Views borrow the current rows and key them by PlaylistEntry. Removing or moving a row returns PlaylistEdited for that playlist. A move resolves both entries before changing order. Passing no destination moves the row to the end. An unknown or already removed entry produces no change. IDs are unique within a library lifetime. Recreating the library from disk will require restoring the allocator as well as the entries. A search result can play before anyone saves it.

[Metadata](../core/metadata.blood) stores display titles, artist credits and optional artwork references by recording. The application lends the same details to each occurrence. Updating a title or receiving a cover does not save the recording or change playback.

[Music](../core/music.blood) holds artist identities and album details. The album key is the same ID as `Item.Album`. A recording's display credit can differ from its album artist. Album metadata and ordered tracklists arrive independently. A missing list means the tracks have not been supplied. A known empty list has zero entries. [Adding an album](../app/playlists.blood) copies the recording IDs in their current order, including duplicates. Later catalog changes leave that playlist untouched.

The host passes the local catalog to [availability](../app/availability.blood) when rendering a row. A stream exposes the provider identity. File and download choices expose only the source kind. Resolve again before playback because access may have changed since the row was drawn.

Fixtures supply [canonical IDs](../core/identity.blood). Link sources only after establishing equivalence. Titles alone are insufficient.

- Give live takes and remasters separate recording IDs by default.
- Share video progress across audio tracks on the same timeline. Give a different cut its own ID.
- Give translations and incompatible text revisions separate edition IDs.

[Catalog](../core/catalog.blood) belongs to one device. Each source maps to one item. A completed download takes priority, followed by the first usable source in link order. Streams require an enabled provider. Losing every source leaves the saved item intact. Keep paths, grants, stream URLs and caches on the device.

## Sessions and views

[Sessions](../core/sessions.blood) keeps one active music or video load. The host assigns a fresh session ID to each new queue. Entries and loads carry this ID so callbacks cannot cross sessions. An entry identifies a slot in the append-only music queue. Each play attempt gets a fresh load, even for the same entry. Accept position and end events only for that load. An end event returns `Ignored`, `Stopped` or `Advanced` with the next playback request. Video pauses music until explicit resume. Moving a session into a checkpoint preserves progress and the load counter. Restoration always starts paused.

[Reading](../core/reading.blood) can proceed alongside playback. Reflowable text uses a section and UTF-8 byte offset within that section. Fixed pages belong to a specific layout of an edition.

Keep the session alive across window recreation. Views own focus, gestures and layout. Position updates should redraw only visible time controls. Platform adapters handle files, audio focus, system controls, decoding and surfaces off the drawing thread.

## Providers

Use the [pinned plugin contract and conformance suite](https://github.com/Vehicoule/vehicoule-plugins/tree/5e7bdd44eca1660825f5667f61e96e9dc7473852). The sibling repository owns the contract, kernel and trust implementation.

Only contact enabled providers. The host verifies signatures, prevents rollback, enforces revocation and checks each request and redirect. Players receive opaque, revocable handles. Media bytes, downloads and artwork stay in the host. Use established TLS and signature libraries in production. [Blood 0.0.19](https://github.com/anomalyco/blood/releases/tag/v0.0.19) marks its implementations as unaudited.

For Wasm, validate imports and resource limits before execution. Enforce memory, fuel and time budgets. The [import probe](../probes/wasm/check.mjs) checks a single Extism callback. Full conformance requires the real host, including malformed output, cancellation and timeout cases.
