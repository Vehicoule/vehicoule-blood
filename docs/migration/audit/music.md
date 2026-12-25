# Music metadata, credits, albums, artists, disc ordering and catalog navigation

Audit for M1. Sources: `vehicoule-blood/core/` (Blood), `vehicoule/crates/vehicoule-core/src/` (Rust), `vehicoule/apps/flutter/lib/music/` (Dart), `vehicoule-plugins/crates/vehicoule-contract/src/lib.rs` (Wasm contract), `vehicoule-plugins/plugins/ytm/src/catalog.rs`, `vehicoule-plugins/plugins/lrclib/src/lib.rs`. Wasm guest format (D28) is retained; corrections target the Blood core model and its contract mapping, not the wire format.

## Observed behavior matrix

| Concern | Blood (`vehicoule-blood/core/`) | Rust (`vehicoule/crates/vehicoule-core/src/`) | Contract (`vehicoule-plugins/crates/vehicoule-contract/src/lib.rs`) |
| --- | --- | --- | --- |
| Recording identity | `identity.blood` — `Recording { id: u64 }` | `model.rs` — `MediaId(String)` UUID | `CatalogTrack.provider_id: String` |
| Track credits | `metadata.blood` — `TrackInfo { title, artist: str, artwork }` (single string) | `model.rs` — `MediaItem.artists: Vec<String>` | `CatalogTrack.artists: Vec<String>` |
| Album credits | `music.blood` — `AlbumInfo { title, artist: Artist, artwork }` (single `Artist`) | `model.rs` — `MediaItem.artists: Vec<String>` on album rows | `CatalogAlbumOutput.artists: Vec<String>`, `artist_ids: Vec<String>` |
| Artist identity | `music.blood` — `Artist { id: u64 }`, `ArtistInfo { name }` | `db.rs` — `artist_track_match_sql!` matches by name in `artists_json` | No per-track `artist_ids`; names only on `CatalogTrack` |
| Disc / track order | `music.blood` — `tracklists: Map<u64, Vec<Recording>>` (flat, no numbers) | `db.rs` — `ORDER BY disc_number IS NULL ASC, disc_number ASC, track_number IS NULL ASC, track_number ASC, …`; `music_discs()`, `music_disc_page()`, `shuffle_disc()` | `CatalogTrack.track_number`, `CatalogTrack.disc_number` |
| Track metadata richness | `metadata.blood` — `TrackInfo` lacks duration, ISRC, explicit, track/disc number, album ref | `model.rs` — `MediaItem` has `duration_ms`, `isrc`, `explicit`, `track_number`, `disc_number`, `album_id` | `CatalogTrack` carries all of these + `edition_hints` |
| Catalog navigation | None in `music.blood` / `catalog.blood` | `db.rs` — `music_directory()`, `music_detail()`, `music_member()`, `artist_index_bucket()` + `title_bucket` | `catalogHome`, `catalogAlbum`, `catalogArtist`, `catalogPlaylist` methods |
| Artist as saveable item | `identity.blood` — `Item` enum has no `Artist` variant | `model.rs` — `MediaKind::Artist` is first-class | `SearchItem.kind` accepts `"artist"` |
| Album identity link | `identity.blood` — `Item.Album { id: u64 }`; `music.blood` — `albums: Map<u64, AlbumInfo>`; link is implicit | `db.rs` — album rows in `media_items` with `kind='album'`, tracks reference via `album_id` | `CatalogTrack.album_id: Option<String>` |

## Verified gaps (code-inspected, both sides read)

1. **Multi-artist credits unsupported in Blood.** `TrackInfo.artist: str` (`core/metadata.blood:6`) and `AlbumInfo.artist: Artist` (`core/music.blood:10`) are single-value. The contract and Rust both use `Vec<String>`. A track with feat. credits cannot be represented. Owner: Blood core (`metadata.blood`, `music.blood`).
2. **No disc/track numbers in Blood tracklists.** `Music.tracklists: Map<u64, Vec<Recording>>` (`core/music.blood:22`) stores a flat ordered list. Rust stores `disc_number`/`track_number` per track and queries per disc (`db.rs` `music_discs()`, `music_disc_page()`). Multi-disc albums cannot be represented or navigated. Owner: Blood core (`music.blood`).
3. **Track metadata too thin.** `TrackInfo` (`core/metadata.blood:5-9`) lacks `duration_ms`, `isrc`, `explicit`, `track_number`, `disc_number`, and an album reference — all present in `MediaItem` (`model.rs`) and `CatalogTrack` (contract). Owner: Blood core (`metadata.blood`).
4. **No catalog navigation in Blood.** No equivalent of `music_directory()`, `music_detail()`, `music_discs()`, `music_disc_page()`, or A-Z artist indexing (`artist_index_bucket()` in `db.rs:201`). `Music` exposes only point lookups (`album()`, `artist()`, `tracks()`). Owner: Blood core (`music.blood`) + app layer.
5. **Artist not a saveable `Item`.** `Item` enum (`core/identity.blood:14-18`) has `Track`, `Album`, `Video`, `Book` — no `Artist`. Rust `MediaKind::Artist` is first-class and saveable. Owner: Blood core (`identity.blood`).

## Suspected risks (code-inspected, behavior not executed)

1. **YTM plugin always sends `disc_number: None`.** `parse_catalog_track` sets `disc_number: None` unconditionally (`vehicoule-plugins/plugins/ytm/src/catalog.rs:1180`). Multi-disc albums from YTM lose disc grouping entirely. Whether upstream YTM exposes disc numbers in the browse response is unverified. Owner: plugin (`ytm`).
2. **Artist identity is name-based in Rust, ID-based in Blood.** Rust `artist_track_match_sql!` (`db.rs:393`) matches tracks to artists by exact name in `artists_json`. Blood uses `Artist { id: u64 }`. The contract provides `artist_ids` only on `CatalogAlbumOutput`, never per-track. Cross-provider artist equivalence is undefined in both models. Owner: Blood core + contract (needs decision).
3. **Album identity link is implicit in Blood.** `Item.Album { id }` and `Music.albums` both key on `u64` but nothing enforces that a saved `Item.Album(id)` has metadata in `Music.albums`. A saved album with no `put_album` call renders without title or artist. Owner: Blood core (`music.blood`, `identity.blood`).
4. **No credits/roles model anywhere.** The contract has no producer/composer/featured-artist roles — only flat `Vec<String>` names. `lrclib`'s `credits()` (`plugins/lrclib/src/lib.rs:175`) splits names on separators for matching only. If the product vision requires role-aware credits, neither the contract nor either core model supports it. Owner: contract (needs decision; would change Wasm guest format).

## Desired corrections and acceptance scenarios

| # | Correction | Owning layer | Acceptance scenario (deterministic, incl. errors) |
| --- | --- | --- | --- |
| C1 | Change `TrackInfo.artist: str` to `artists: Vec<str>`; change `AlbumInfo.artist: Artist` to `artists: Vec<Artist>` | Blood core (`metadata.blood`, `music.blood`) | Put a track with `["A", "B"]`; read back both names in order. Put an album with two artists; both resolve via `Music.artist()`. Empty `artists` list is rejected or stored as-is (decide and test). |
| C2 | Add `disc_number: Option<u32>` and `track_number: Option<u32>` to tracklist entries; add `Music.discs(album_id) -> [u32]` and `Music.disc_tracks(album_id, disc) -> [Recording]` | Blood core (`music.blood`) | Set tracks `[(rec1, disc:1, num:1), (rec2, disc:1, num:2), (rec3, disc:2, num:1)]`; `discs()` returns `[1, 2]`; `disc_tracks(10, 1)` returns `[rec1, rec2]`; `disc_tracks(10, 99)` returns empty. Tracks with `disc_number: None` group under disc `0`. |
| C3 | Extend `TrackInfo` with `duration_ms: Option<u64>`, `isrc: Option<str>`, `explicit: bool`, `album: Option<u64>` | Blood core (`metadata.blood`) | Put and read back all fields. Replace metadata and verify tracklist survives (already tested in `music_tests.blood`). |
| C4 | Add `Item.Artist { artist: Artist }` variant | Blood core (`identity.blood`) | Save and favorite an artist; encode/decode via `Library.encode`/`Library.decode` (`library_snapshot.blood`) round-trips the artist item. Unknown kind string in snapshot decode fails with `InvalidLibrarySnapshot`. |
| C5 | Add directory listing: `Music.albums_view() -> [u64]`, `Music.artists_view() -> [Artist]`, with deterministic ordering (by title, then id) | Blood core (`music.blood`) | Insert albums out of order; listing returns them sorted by title then id. Empty music returns empty list. |
| C6 | Decide and document artist identity resolution: name-based (Rust) vs ID-based (Blood) vs hybrid | Blood core + contract (D-decision needed) | Two providers report the same artist name with different IDs; document whether they merge. Test the chosen behavior. |
| C7 | Investigate YTM disc number exposure; if available, populate `disc_number` in `parse_catalog_track` | Plugin (`vehicoule-plugins/plugins/ytm/`) | Feed a known multi-disc album response fixture through `parse_catalog_track`; assert `disc_number` is populated. If upstream never exposes it, document the limitation. |

## What not to copy from the reference

- Rust stores albums/artists as `media_items` rows mixing identity and metadata in one table. Blood's separation (`identity.blood` for IDs, `music.blood`/`metadata.blood` for display data) is cleaner; keep it.
- Rust matches artists by exact name string (`artist_track_match_sql!`). Name-based matching breaks on feat. credits, remixes, and orthographic variants. Do not adopt without C6 resolution.
- The contract's `artist_ids` on `CatalogAlbumOutput` but not on `CatalogTrack` is an asymmetry; do not build Blood identity resolution on top of it without addressing the gap.
