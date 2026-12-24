# Books in M6

The Blood core can track reading independently of playback. Flutter still needs a reader and a source of book content.

| Layer | Evidence | Integration work |
| --- | --- | --- |
| Catalogue | [Books](../../core/books.blood) separates works, editions, ordered chapters and fixed layouts. Chapter offsets count UTF-8 bytes. | Supply chapter lengths and layout bounds from the actual content. Verify character boundaries in the adapter. |
| Navigation | [Application](../../app/book_navigation.blood) checks the displayed position before changing chapters or pages. [Bookmark tests](../../app/reading_journey_tests.blood) cover replacement, translation, layout changes and concurrent music. | Decide how to display stale positions after the content shrinks. Opening an invalid bookmark currently preserves the old position. |
| Restart | [Book snapshots](../../core/books_snapshot.blood), [library bookmarks](../../core/library_snapshot.blood) and [sessions](../../core/sessions.blood) retain edition and layout identity through [SQLite](../../storage/checkpoint.blood). | The content adapter must assign stable layout identities across launches and distinguish incompatible revisions. |
| Bridge | The [SDK](../../sdk/vehicoule_blood_sdk.dart) exports the [bookmark client](../../probes/bridge/client.dart). The original API v1 page shape implicitly selects layout zero. | Preserve explicit layout IDs in both directions. Expose bounds, position, chapter navigation and bookmark opening to Flutter. |
| Readers | The [Android](../../probes/media/android/BookCheck.java) and [macOS](../../probes/media/books.swift) diagnostics exercise text reflow and PDF page recovery with generated files. | Neither diagnostic provides an interactive Flutter reader. Neither music plugin supplies book contents or edition structure. |

## First acceptance journey

Open a local text edition, move between chapters, save a bookmark, change font size, restart and return to the same UTF-8 passage. Keep music playing during navigation. Replace a chapter and confirm an invalid bookmark cannot move the reader. Test fixed pages separately with two layouts of the same edition and different page counts.
