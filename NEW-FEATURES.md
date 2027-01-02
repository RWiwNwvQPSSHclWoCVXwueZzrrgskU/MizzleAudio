# What's new in Mizzle Audio 1.12.7 to 1.12.9, for Mac and iPhone

**1.12.9** adds Bookmarks and Smart Playlists. On iPhone, Music Library Statistics and time-based playback are also much faster with long sets and big libraries, and remember what they've read.

**1.12.7** brought Statistics, Rewind, time-based playback and carrying on with a song on your other device.

Your music files stay in their existing folders, and are never changed by any of this.

## Library tools

On Mac open **Library → Browse**. On iPhone tap **…** beside the Albums, Artists, Newest and Tracks controls in Library. Clear the search first. Select albums before opening either tool to use just those albums. On Mac you can also select rows in list view.

### Bookmarks

In Now Playing, choose the bookmark icon to capture the current playback position. You can keep listening as you name it. Save with a blank name to use the timestamp. Once a recording has one, a list button beside the icon shows how many. Choose a timestamp to jump back, use the pencil to rename it, or use the bin to delete it. A paused recording stays paused. Jumping on the Mac clears an active A–B loop.

Bookmarks work at any duration, independently of automatic resume and listening history. Each device keeps its own. Renaming or moving the whole music folder keeps them, as long as the artist folder, album folder and file name stay the same. Renaming the song’s own file, or its album folder, leaves them behind. Handoff transfers the playback position. Bookmarks and Smart Playlists stay on each device. When the iPhone is controlling Mac playback, use the bookmark controls on the Mac.

### Smart Playlists

On Mac open **Library → Browse → Smart Playlists**. On iPhone open **Playlists → Smart Playlists** or use **…** in Library. Create a new list or choose a preset, name it, and choose **All rules** or **Any rule**. Preview the matches or save your rules. Use the menu next to any saved list to edit or delete it.

Opening a saved list or pressing Refresh evaluates the current library again, including new tracks, listening activity and bookmarks. Mac scans all playlists and counts each file once. Play or Shuffle replaces Up Next with those results. Picking a track starts there and continues through the rest of the matches. Playback keeps that order until you start another queue. iPhone remote playback supports up to 500 songs at once.

Example rules include unplayed lossless tracks, albums below five total track plays, bookmarked sets over 60 minutes, and music with release years from 1990 through 1999. Mac has star ratings and date added. iPhone has favourites and file modification dates. Release years use embedded metadata. Files are only opened when a rule needs it, and only a few small pieces of each. Missing details are shown separately if they prevent a decision. Files on a remote Mac are never downloaded just for these checks.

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
