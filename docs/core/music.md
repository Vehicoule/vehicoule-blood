# Music catalogue

[Music](../../core/music.blood) holds artist and album metadata independently from the user's saved items. [TrackInfo](../../core/metadata.blood) is keyed by canonical recording. Refreshing credits, artwork or duration never creates a saved item.

## Credits and identity

Keep the display credit exactly as supplied for the current locale. Use ordered ArtistCredit entries for structured attribution. Each entry can retain a name before its artist identity is established. Unknown identities have no artist link. Never merge artists by spelling alone. The album artist can differ from the recording credits.

Duration, ISRC and the explicit flag are optional. Missing explicit information is distinct from a known false value. ISRC provides evidence for [matching](../migration/audit/identity.md). Contradictory edition information requires review.

## Album order

An album can have no supplied list, a supplied empty list, or ordered occurrences. Disc and track numbers belong to each occurrence. A repeated recording may occupy different positions or discs. Preserve the supplied sequence when copying an album to a playlist. Group missing disc numbers separately from a supplied zero.

The tracklist builds a flat recording index and a sorted distinct disc index when occurrences change. Reads borrow both indexes. [Catalogue pages](../../app/music_browse.blood) return up to 128 rows. Artist and album identities follow insertion order unless the host supplies a filtered order. Disc pages start directly at the requested offset. Track pages scan the occurrences once to count matching rows and preserve duplicates. The [view budget test](../../core/credits_tests.blood) checks alignment and zero allocations on reads.

## Remaining integration

Database v2 persists recording metadata, including ordered credits, unresolved artists and optional values. Database v4 restores album metadata and occurrence numbers and rebuilds the disc index. Exercise provider refresh with absent disc numbers, selective updates and conflicting credits before treating provider metadata as authoritative.

## Recording matching

The [matcher](../../core/matching.blood) receives a provider entry and canonical candidates from the host. A unique existing provider association or an explicit candidate choice can identify a recording. Before accepting either, compare all observations for that recording. Conflicting known takes or conflicting nonempty ISRCs require review, including when a provider key matches. Empty codes provide no evidence. The adapter supplies normalized codes and take classifications.

Title and ISRC matches alone require review. The [application operation](../../app/matching.blood) only links an accepted recording. A source already owned by another item reports SourceConflict and keeps its owner. Linking does not enable a provider or add an item to the saved list. The catalogue supports explicit correction and single-use undo. Candidate discovery and audio verification remain host work.
