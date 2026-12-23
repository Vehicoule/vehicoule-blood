# Music catalogue

[Music](../../core/music.blood) holds artist and album metadata independently from the user's saved items. [TrackInfo](../../core/metadata.blood) is keyed by canonical recording. Refreshing credits, artwork or duration never creates a saved item.

## Credits and identity

Keep the display credit exactly as supplied for the current locale. Use ordered ArtistCredit entries for structured attribution. Each entry can retain a name before its artist identity is established. Unknown identities have no artist link. Never merge artists by spelling alone. The album artist can differ from the recording credits.

Duration, ISRC and the explicit flag are optional. Missing explicit information is distinct from a known false value. ISRC provides evidence for [matching](../migration/audit/identity.md). Contradictory edition information requires review.

## Album order

An album can have no supplied list, a supplied empty list, or ordered occurrences. Disc and track numbers belong to each occurrence. A repeated recording may occupy different positions or discs. Preserve the supplied sequence when copying an album to a playlist. Group missing disc numbers separately from a supplied zero.

The private tracklist stores a flat recording index beside occurrence details. Replacing the list replaces both together. This costs one additional recording ID per row and allows both full-list views to be borrowed without allocating. The disc grouping helpers create owned results. The [view budget test](../../core/credits_tests.blood) checks alignment and zero allocations on reads.

## Remaining integration

The current checkpoint retains library and session identities only. Verify credit order, unresolved artists, optional values and occurrence numbers after a metadata store restart. Exercise provider refresh with absent disc numbers, selective updates and conflicting credits before treating provider metadata as authoritative.
