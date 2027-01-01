# What's new in Mizzle Audio 1.12.7, for Mac and iPhone

Your music files stay in their existing folders, and are never changed by any of this.

## Library tools

On Mac open **Library → Browse**. On iPhone tap **…** beside the Albums, Artists, Newest and Tracks controls in Library. Clear the search first. Select albums before opening either tool to use just those albums. On Mac you can also select rows in list view.

### Music Library Statistics

With no selection, the Mac counts unique file paths across playlists and iPhone uses the displayed library. Play counts reflect the current device's records. Album grouping uses the existing library information. Let the tag scan finish for the best results.

The first report can take a while on a large drive. Reading the local audio header distinguishes AAC from ALAC in M4A files. Unknown includes formats that cannot be identified from available metadata, particularly when viewing the Mac library remotely. The report does not download the library for analysis. Missing durations and sizes are indicated. The year chart goes by the date of the oldest file in each album.

### Mizzle Audio Rewind

Open **Music Library Statistics → Rewind**. Use the year menu for earlier years. Tap the circular arrow to include the latest playback. The report uses tracks still in the current library and respects your selection.

- On Mac, turn on **Keep a listening history** and **Record Rewind on this Mac**. Rankings also include up to 1,000 existing dated plays. Overlapping records count once.
- On iPhone, turn on **Record Rewind on this iPhone**. Earlier play counts cannot be assigned reliably to years. The phone keeps separate reports for each library.
- Each player measures its own listening time from the point you enable recording. A handoff transfers the track and position. The two reports stay separate. Playback time excludes pauses and skipped sections. A break longer than five minutes starts a new session.
- Choose a year for monthly plays, top artists, albums and tracks, busiest day and longest session. First heard means the earliest play in the available history. Albums reappear as rediscoveries after a gap of at least 180 days.
- Renaming or moving the whole music folder keeps the plays already recorded, as long as the artist, album and song names stay the same.
- Recording starts off. File paths, play dates and listening intervals are saved locally in a plain text history file until you clear them. Turning recording off keeps past entries. **Clear Rewind history** removes all Rewind years for the current library. Existing Mac history can still contribute to rankings. Clear listening history in Mac Options to clear both.

### Time-based playback

Choose 30 minutes, 1 hour, 2 hours, 3 hours or a custom 1–1,440 minutes. Choose **Build playlist**. Review songs, shuffle again, enter a name to save, or play immediately. Building and saving leave the current queue alone. Play replaces it.

Mizzle chooses whole tracks up to the target, then lets the last track finish. It uses a random sample for large collections and skips tracks without usable lengths. The mix can be shorter than requested. Elapsed time can vary with crossfade and playback speed. This feature does not set or cancel a sleep timer. A timer you set separately can still stop playback. On Mac the unselected source is the open playlist. The remote supports up to 500 tracks at a time.

### Continue on another device

Use both updated apps on the same Wi-Fi. Enable **Options → iPhone remote** on Mac and pair from the iPhone under **Settings → Mac remote**. Start from either button there or the two-arrow menu beside the output selector on the iPhone player.

- **Bring it to this iPhone** checks for the current recording on the iPhone and opens it before asking the Mac to pause. The phone uses the position returned at the pause. If you have no matching local copy, show the Mac library on iPhone first so Mizzle can fetch the recording over Wi-Fi.
- **Send it to the Mac** pauses the iPhone, asks the Mac to find and start the recording and switches to the remote when the Mac confirms. If the request fails the phone attempts to resume a track that was playing.

Only the current recording and position transfer. The receiving player replaces its queue with that one recording. Matching uses a unique path match, file size and duration. Renamed, transcoded or ambiguous copies may fail to match. For a dropped connection during the switch, check both players and press Play on the one you want.
