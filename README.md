## Mizzle Audio 1.12.10

A music player for your own files on your Mac. No streaming, no accounts. It used to live inside
[Mizzle](https://github.com/RWiwNwvQPSSHclWoCVXwueZzrrgskU/Mizzle) and is now its own app.

### Screenshots

| Library | Player | Equalizer |
| --- | --- | --- |
| ![Library view](screenshots/mizzle-library.png) | ![Player view](screenshots/mizzle-player.png) | ![Equalizer with Midnight mode](screenshots/mizzle-equalizer.png) |

### Playing

- **Playlists**, a **play queue**, shuffle and repeat. **Forgotten music** digs out an album you've never played, and
  **Surprise me** picks any album. Plays **MP3, AAC/M4A, ALAC, FLAC, WAV and AIFF**.
- Star ratings, play counts, album art, lyrics, and **watched folders** that keep the library up to date.
- **Track numbers** in the list and mini player, and sorting by track number.
- A **Genre** button that lists the genres you use and shows just the albums of the one you pick.
- A **mini player** with no title bar (drag it by the top strip; a close button appears when you point at it).
  It can stay on top, shows the songs coming up, and has a shortcut from any app (**⌃⌥⌘I**).
- Media keys, a sleep timer, music alarms, and a choice of speakers or headphones.

### Locking the library

- When your music and covers are loaded, click the **padlock** on the Library tab. The library and every
  playlist become **play only**: nothing can be added, dropped in, removed, moved or renamed, no playlists can be made,
  and tags and covers can't be changed.
- It **stays locked** when you quit and reopen. Unlocking asks first. To make or edit a playlist, unlock.
- **Still working:** playing any playlist, Up next, star ratings and play counts. You can sort a locked list
  to look at it; the saved order comes back.
- Watched folders wait. New songs are added after you unlock.
- The lock only works inside Mizzle Audio. Finder and other apps can still change your files, so keep a backup.

### iPhone remote

- Control this player from [Mizzle Audio for iPhone](https://github.com/RWiwNwvQPSSHclWoCVXwueZzrrgskU/MizzleAudio-iPhone)
  0.11.0 or later: see the song and its cover, play, pause, skip, move through a song, shuffle, repeat and volume.
- Browse on the iPhone and play here: tap an album, song or playlist, and this Mac plays its own copy.
- Or show this Mac's whole library on the iPhone, with its covers, even when there is no music on the iPhone.
- Hear this Mac's music on the iPhone itself: the songs are sent over your own Wi-Fi as they are needed.
- **Off until you turn it on** in Options → iPhone remote. Pair each iPhone once by checking that both show the same number.
- Both need to be on the same Wi-Fi. Everything between them is encrypted, and nothing goes over the internet.
- A paired iPhone can play and copy songs already in your library, but can't open other files or change your library. Remove one at any time in Options.

### Party mode

- Click the **party popper** at the top, choose a password, and your **album covers fill the screen**. The menus, the Dock
  and the rest of the player are out of reach.
- People can pick albums and songs, line songs up for later, search, pause, skip and change the volume. Nothing else.
- Left alone for a minute and a half, it becomes a **screensaver** of your covers with the song that is playing.
- The padlock at the bottom right and your password end it. If you forget the password, this Mac's own password or
  Touch ID works too. The password isn't saved anywhere; you choose one each time.

### Tags

- **Edit tags** shows and changes 17 fields, the cover and any other tags in a file, and shows the **tag version**.
- Works on one song, a selection or a **whole album at once**; only the fields you change are saved.
- **From file name**: describe how your files are named, such as `{track} - {title} - {artist} - {album}`, and the
  tags are filled in, with a preview first. Folder names can be used too.
- **Fix text** in bulk: find and replace, capitals and extra spaces.
- **Undo last tag save** puts the old tags back (the last save, up to 500 songs, until you quit).
- Songs changed by another tag editor are noticed and read again.

> **Edit tags changes your music files.** Since 1.2, it saves into **MP3 and M4A** files; before, changes were kept only
> inside Mizzle Audio. The sound itself is not changed, and each file is checked before it is replaced. MP3s are saved
> with a single ID3v2.3 tag; any ID3v1, APEv2 or Lyrics3 tags are merged into it and removed. Keep a backup of music you
> care about. For FLAC, WAV and AIFF, changes are still kept only inside Mizzle Audio.

### Big libraries

- Built for large collections: tested with **45,000+ songs and 3,000+ albums**.
- Every song's title, artist and length is read, even in a very big library, so totals are complete.
  It takes a while the first time; after that it's remembered.
- The **bottom bar** shows progress as a percentage while music is being found or read, then a
  **green light** that stays on once nothing is loading.
- **List view** shows no album art, so it stays quick to scroll.
- **Album wall** with smooth scrolling. **Get all covers** saves every album's cover on your Mac
  (in `~/Library/Caches/Mizzle Album Covers`), so the whole wall shows its pictures straight away.

### Exclusive DAC access

In Options → Sound, select a wired output by name, then turn on **Exclusive DAC access**.
For USB headphones, look for USB beside the device name. The switch starts off at launch.
If the device grants access, Mizzle shows the output and its verified process ID.
Bluetooth and AirPlay are excluded. Availability depends on the device and driver.

The selected device stays reserved when you pause or close the window. Other apps may
play through another output, including the Mac's speakers. Switch off before changing
outputs, or quit Mizzle to release the device. If another app stays silent, reselect the
output in macOS Sound settings and restart playback in that app.

Volume, EQ, effects and sample-rate conversion remain in the signal path. Exclusive
access does not guarantee bit-perfect playback or automatic sample-rate matching.

### Bit-perfect mode (experimental)

**Lower the hardware volume before enabling.** This mode sends full digital level and bypasses
Mizzle's volume and limiter. Use only with an independent volume control. Check the level before
putting on headphones.

1. Select your USB output by name in Options → Sound. Enable Exclusive DAC access.
2. Enable Bit-perfect mode and confirm. Switching modes pauses playback. Press Play to resume.
3. Start with a stereo lossless track at the device's current sample rate. Known 16, 20 and 24-bit
   integer PCM, FLAC and ALAC sources are eligible. The player checks the device owner, route,
   stream formats and available precision. Unsupported tracks pause with a message.
4. Optionally enable **Allow sample-rate conversion when required** under Bit-perfect mode.
   Press Play if paused. Mizzle uses the current USB output rate and requests maximum render
   quality from the output node. The Player and Options show both rates when converting.
   Resampling changes the samples. The EQ, limiter, software volume and effects remain bypassed.
   A matching track automatically uses the native path. Turning conversion off pauses a
   converted track. Leaving Bit-perfect mode resets the option to off.
5. Turn off Bit-perfect mode to return to the regular sound controls. Exclusive access can remain on.

The dedicated playback path bypasses the regular mixer, equalizer, volume levelling, dynamics,
crossfeed, speed, balance, visualiser tap and fades. Mute pauses playback. Party Mode and music
alarms are unavailable while this mode is on. A separate graph per track can leave a gap.
There is no automatic sample-rate switching. Format checks and listening tests cannot establish
end-to-end sample identity. Both audio modes are off at launch.

### Sound

- A **24-band graphic equalizer** with presets, plus **bass** and **treble** controls and an auto-preamp that stops clipping.
- A **compressor**, a **limiter**, **loudness compensation** and loudness levelling, with an **A/B compare** switch.
- A **bass booster** with three strengths, and five new presets: Headphones, Small speakers, Late night, Podcast and Punk.
- **Headphones** mode lets a little of each side reach the other ear, as speakers do. Good for old recordings with
  instruments hard to one side.
- **Midnight** mode evens out loud and quiet parts and holds back the deep bass, for listening late.
- **Separate settings for each output**, swapped when you change speakers or headphones.
- A live **visualiser** (spectrum bars and waveform).

### Menu bar

- **Click** the note icon to show or hide the player.
- **Right-click** it for play/pause, next, previous, mute, the mini player and Quit.
- The player keeps playing after its window is closed.
- The right-click menu shows how long the app has been running (**Uptime**).

### Where your library is saved

| What | Where |
|---|---|
| `Music Library.json`: song locations, playlists, ratings, play counts, watched folders and edits kept in the app | `~/Library/Application Support/Mizzle Music` |
| `Music Tags.json`: song details already read from your files | `~/Library/Application Support/Mizzle Music` |
| Album covers, which can be made again | `~/Library/Caches/Mizzle Album Covers` |

The About page has buttons that open these folders. To back up your library, copy the `Mizzle Music` folder. Quit
Mizzle Audio before you move, replace or delete anything in it, because the app saves its own copy when it quits.

### Coming from Mizzle

On first launch, Mizzle Audio copies your playlists, library and player settings from Mizzle,
so nothing has to be set up again. Your music files are not moved.

### What's new in 1.12.10

- **Up Next** button in the Library: every song on its way, numbered in the order it will play. Drag to rearrange.
- Going back from an album or an artist returns you to the same place in the covers.
- **A to Z and a scroll bar** beside the album and artist covers, if you want them. Turn them on in Options, under Look.
- Your chosen colour now reaches everything, such as the waveform and the outline around the album that's playing.
- The mini player's list now shows the right songs after an album you've queued.

### What's new in 1.12.9

More about both is in [NEW-FEATURES.md](NEW-FEATURES.md).

- **Bookmarks:** save a moment in any recording, give it a name, and jump back to it. The button is under the waveform on the Player.
- **Smart Playlists**, in Library → Browse: lists that fill themselves from rules, such as sets over an hour you've never played.

### What's new in 1.12.7

More about each of these is in [NEW-FEATURES.md](NEW-FEATURES.md).

- **Music Library Statistics**, in Library → Browse: albums, artists, playing time, lossless and lossy, space by format, your most
  played, and albums by file year.
- **Rewind**, on the same page: your listening year, with time, top artists, albums and tracks, and the longest session. It's off until
  you turn it on, and stays on this Mac.
- **Time-based playback**: choose how long, and it makes a mix of whole songs that stops after the last one. You can save it as a playlist.
- **Carry on with the same song on your iPhone**, or send it back here, from the same spot. That needs Mizzle Audio for iPhone 1.12.7.

### What's new in 1.12.6

- **Albums with two or more discs play in the right order:** all of disc 1, then all of disc 2. It goes by the disc number in each
  song's tags, or by the folder when each disc has one of its own, such as "CD 2". Sorting by track number does the same.
- The iPhone gets the disc numbers too, so these albums are in order there when it's showing this Mac's library. That needs Mizzle
  Audio for iPhone 0.12.6 or later.
- The first launch after updating reads every song once more, in the background, to pick up the disc numbers.

### What's new in 1.12.5

- **Click the artist or album on the Player** to open it in the Library.
- An **artists page** with covers, beside the album view. Click one to see their albums.
- **Newest first** in the album view's sorting menu. It goes by the date of each album's files.
- **Continue listening**, in the Browse menu: mixes and other recordings over 20 minutes that you stopped part way, with how
  much is left.
- **Select** several albums, on one page or many, then play them, queue them or add them to a playlist. Command-click starts it too.
- **Forgotten music** and **Surprise me**, beside Shuffle on the Player and in the Library, as on the iPhone. Forgotten music
  plays an album you've never played, and once you've played them all, one you haven't heard for a long time. Surprise me
  plays any album. Both pick from the playlist that is open. In a narrow window the Library leaves them out.
- The **listening history** has a small file of its own, so saving the library is quicker. What you have moves over by itself.
  The History tab now comes after Visuals.

### What's new in 1.11.0

- **iPhone remote:** use [Mizzle Audio for iPhone](https://github.com/RWiwNwvQPSSHclWoCVXwueZzrrgskU/MizzleAudio-iPhone) 0.11.0 or later to
  control this Mac, look through its whole library, and play it on either one. Albums can be kept on the iPhone to play away from home.
- Several iPhones can be paired, each with a name of its own. It's off until you turn it on in Options.

### What's new in 1.7.4

- **Audio details** on the Player now shows the song's **location** as well as its file name, starting from the drive or
  your home folder, with a button that shows it in Finder.
- Audio details is off to start with, and stays the way you leave it.
- A **play button beside every song** in the Library, in the list and in albums. It pauses the song that is playing.
  Double-clicking a song still works.
- The buttons on the Player are **Large** to start with. A size you have already chosen in Options is kept.
- **Bigger covers on the Player**, in their own shape. A wide picture no longer runs under the text beside it.

### What's new in 1.7.3

- **Albums show and play in track order**, whatever order the songs are in the playlist. Songs with the same number go by
  file name, and songs with no number come last. Discs in folders of their own, such as "CD 1" and "CD 2", stay in order.
- Party mode does the same. The order of your playlist isn't changed.
- The **Edit** button now works in an album too: click it, then a song, and the tag editor opens beside the songs.
  Before, it only worked in the list, and in a narrow window the editor could open out of sight. The button that edits every song at once is now called **Edit album tags**.

### What's new in 1.7.2

- **Bigger buttons on the Player**: choose Standard, Large or Extra large in Options, under Look. It covers the
  play, volume and AirPlay buttons. In a narrow window they shrink to fit.
- The AirPlay button lights up while the music goes to AirPlay or Bluetooth, and is grey otherwise.
- The list of outputs no longer shows one that macOS makes for its own use.

### What's new in 1.7.1

- Play controls in the Library, beside the list and album covers switch: shuffle, back, play or pause, forward,
  repeat and the AirPlay button. In a narrower window only the main ones show.

### What's new in 1.7

- An **AirPlay button** beside the volume on the Player. It lists your speakers, headphones and DACs, and
  **Find AirPlay Speakers** opens the Mac's Sound settings, where AirPlay speakers and TVs are picked.
  The music moves over once you choose one.
- AirPlay can't be used with Exclusive DAC access or Bit-perfect mode. The button offers to turn them off.
- AirPlay speakers play about two seconds behind, so the visuals run a little ahead of the sound.

### What’s new in 1.6.3

- Escape now closes the bit-perfect warning without turning the mode on, the same as Cancel.

### What’s new in 1.6.2

Cancel is now the default action for the hardware volume warning when enabling bit-perfect mode.

### What's new in 1.6.1

- Optional sample-rate conversion for exclusive USB playback. Strict matching remains the default.
- Player and Options distinguish native PCM from resampled playback.

### What's new in 1.6.0

- Optional direct PCM playback for compatible exclusive USB outputs, with a hardware volume warning.
- About → Sound now describes both exclusive access and the experimental playback mode.

### What's new in 1.5.0

- Optional exclusive output in Options → Sound with transport labels and Core Audio ownership checks.
- The source folder includes an optional read-only diagnostic. Run `./check-output.sh` in Terminal
  from that folder to compare the output's owner with the process ID shown in Options.

### What's new in 1.4.2

- The About page shows where your library is saved, with buttons that open the folders.
- If the library file can't be read, Mizzle Audio leaves it alone and asks what to do, instead of starting empty and
  saving over it. It also says so if a save fails.
- The tag editor beside the list saves one thing at a time, and lists any songs it couldn't save so you can try again.
- Editing a whole album asks first if its songs are in several folders, in case two albums share a name.
- Saving covers to a folder never replaces a picture that is already there, and says if any couldn't be saved.
- **Play these** no longer pauses the app on a very big library.
- **Remove missing files** shows what it found and asks first. Songs on a drive that isn't connected are
  kept, and can be played again as soon as you connect it.

### What's new in 1.4.1

- The padlock now sits on the right of the Library tab, next to the album order.
- A tidier Library while it is locked: the buttons you can't use are hidden, and the padlock is no longer orange.

### What's new in 1.4

- **Lock the library:** a padlock on the Library tab makes everything play only, so nothing can be added, removed
  or edited by accident. Playing your playlists and star ratings still work.
- **Party mode:** your album covers in full screen, locked with a password, so guests can only choose music.

### What's new in 1.3

- Fixed a bug where Tidy > Find duplicates (and the other Tidy diagnostic sheets) could silently fail to open after an earlier one had been used in the same session, or while music was playing.
- The Tidy > Save playlist file submenu is now two plain buttons (Save playlist as M3U / Save playlist as PLS) instead of a submenu, which was prone to closing while you were still hovering over it.

### What's new in 1.2.5

- Short fades in and out when starting, stopping, pausing and resuming so there's no click or sudden level. An **Options > Sound** toggle turns it off if you want instant transitions.
- **Tidy > Find duplicates** opens a sheet listing songs that share the same title, artist and a close length. Tick the copies to drop (the files on disk are not deleted). Per-group "Keep newest" and "Keep largest file" buttons save you ticking.
- Save and open .pls playlist files alongside .m3u, from **Tidy > Save playlist as M3U** / **Save playlist as PLS**.
- **Accent colour** picker in Options > Look. Pick any colour for Mizzle Audio's own highlights, the progress bar, the play button and the cover gradient. A separate toggle underneath also washes the chosen colour gently across the window background. "Follow system" returns to the macOS accent.
- **Midnight mode now boosts the deep bass by default**, like a home theatre's midnight mode, so low-volume listening still feels full. An Options > Sound toggle switches it back to cutting the bass if you'd rather keep it quiet for the neighbours.

### What's new in 1.2.4

Reliability on large libraries:

- The folder scanner now skips files it can't read in a few seconds instead of hanging on them, and lists them under "Tidy > Show scan problems" with Reveal in Finder for each.
- The bottom bar shows which folder is being scanned.
- "Tidy > Rescan source folders" runs the scan again from the top, picking up anything that was missed.

Tag reading (fixes carried from the planned 1.2.3):

- "Tidy > Reload tags from files" now works on very large libraries: it walks the archive in chunks so the window stays smooth, re-reads every song (not only the ones already in the cache), and skips files that the tag reader hangs on.
- "Tidy > Show songs with tag problems" lists those skipped files, with Reveal in Finder for each.

Tag editor:

- A "Save cover" button in the tag editor saves the embedded album art to a file.
- An "Edit" toggle in the Library toolbar opens an inline tag editor beside the list. Pick one song or many; edit the fields together; press Save.

### What's new in 1.2.2

Speed:

- Sorting a big library by title, artist, album, file name or format is quicker
- The picture in the player moves a little less often while playing, which uses less power

### What's new in 1.2.1

Bug fixes:

- A song that can't be played is skipped instead of stopping the music, and no longer leaves the song before it playing
- The song no longer jumps back when headphones are plugged in or the output changes
- Going back to "Mac's own choice" follows the Mac's output again, and a chosen output is used again when it returns
- Auto preamp no longer forgets the preamp you set by hand each time the app opens
- Loudness now follows the volume slider straight away
- Music alarms are heard even if the player was muted or turned right down
- Songs played from Up Next are not played a second time, and a removed song is not played next
- Songs on a drive that was unplugged work again after Reload tags from files
- New songs in a watched folder still arrive after its playlist is deleted

### What's new in 1.2

- A full tag editor that saves into MP3 and M4A files, with batch editing, tags from file names and undo
- Bass booster, Headphones mode, Midnight mode, new presets and separate settings for each output
- Track numbers, sort by track number, and the Genre button
- Help has a new Sound page
- Fixed: old song details kept coming back after a file's tags were changed, even after Clear all
- Fixed: builds again with the Command Line Tools on macOS 27

The first launch after updating reads every song once more, to pick up track numbers and genres.

### What's new in 1.1

- Progress and a green light in the bottom bar
- Full reading of big libraries
- Get all covers, and much smoother album wall scrolling with no flashing covers
- No album art in list view
- Mini player without a title bar

### Install

Download `Mizzle Audio.zip`, unzip, and move `Mizzle Audio.app` to your Applications folder.
Needs macOS 13 or later.

### Opening it the first time

The app is ad-hoc signed but not notarized by Apple (that needs a paid developer account), so macOS
warns you the first time you open it. Right-click the app and choose **Open**. If macOS still won't
open it, go to **System Settings → Privacy & Security**, scroll down and click **Open Anyway**.

## Building

Requires macOS and the Xcode Command Line Tools (`xcode-select --install`).

```bash
./build.sh
```

The script compiles `main.swift`, `Music.swift`, `Party.swift`, `ExclusiveDevice.swift` and `DirectPCM.swift` for both Apple Silicon and Intel, assembles
`Mizzle Audio.app`, signs it ad-hoc (no Apple Developer account needed), zips it for sharing and
opens it (add `--no-open` to skip that). Put `Mizzle.icns` or `AppIcon.icns` next to the script for the icon.

## Licence

Released under the GNU General Public License v3.0. See [LICENSE](LICENSE). This software comes with
no warranty.
