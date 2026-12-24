# Video in M6

The core tracks a specific cut of a film or episode. The Flutter product still needs video commands, a display surface and decoder integration.

| Layer | Evidence | Integration work |
| --- | --- | --- |
| Catalogue | [VideoCatalog](../../core/video_catalog.blood) maintains ordered seasons, episodes and cuts with a single owner per cut. [Snapshots](../../core/video_snapshot.blood) reconstruct ownership on restore. | Supply the catalogue and expose it to Flutter. |
| Playback | [Episode navigation](../../app/episode_navigation.blood) requires explicit selection for multiple cuts. [Track selection](../../app/video.blood) belongs to one active load. | Enumerate decoder tracks on every new load and apply audio and subtitle selections in the decoder. |
| Restart | [Journey tests](../../app/video_journey_tests.blood) cover independent cut positions, stale callbacks, track reset and the retained music queue. | Restart is paused. Track selections are transient. Natural completion clears that cut's position without recording a watched flag. |
| Bridge | [WireSession](../../app/wire_session.blood) accepts video items for library operations. Its original playback.play action selects a music queue entry. | Expose cut selection, playback and track changes through the SDK. Connect the Flutter video tab to these operations. |
| Sources | [Android](../../probes/media/android/VideoCheck.java) and [macOS](../../probes/media/video.swift) diagnostics check local decoding, seek and recovery after file loss. | Verify real-time presentation and permissions. Both published and development guests declare only music. A music-video search hit alone does not establish a playable video source. |

## First acceptance journey

Open a local film, select a cut, change audio and subtitles, seek and restart. Confirm the first displayed frame matches the saved position. Switch cuts while a seek is pending and reject late events from the old load. Return to the music queue and verify its order and position.
