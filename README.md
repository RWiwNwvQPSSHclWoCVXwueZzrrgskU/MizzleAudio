## Mizzle Audio 1.1.1

A music player for your own files on your Mac. No streaming, no accounts. It used to live inside
[Mizzle](https://github.com/RWiwNwvQPSSHclWoCVXwueZzrrgskU/Mizzle) and is now its own app.

### Playing

- **Playlists**, a **play queue**, shuffle and repeat. Plays **MP3, AAC/M4A, ALAC, FLAC, WAV and AIFF**.
- Star ratings, play counts, album art, lyrics, and **watched folders** that keep the library up to date.
- A **mini player** with no title bar (drag it by the top strip; a close button appears when you point at it).
  It can stay on top, shows the songs coming up, and has a shortcut from any app (**⌃⌥⌘I**).
- Media keys, a sleep timer, music alarms, and a choice of speakers or headphones.

### Big libraries

- Built for large collections: tested with **45,000+ songs and 3,000+ albums**.
- Every song's title, artist and length is read, even in a very big library, so totals are complete.
  It takes a while the first time; after that it's remembered.
- The **bottom bar** shows progress as a percentage while music is being found or read, then a
  **green light** that stays on once nothing is loading.
- **List view** shows no album art, so it stays quick to scroll.
- **Album wall** with smooth scrolling. **Get all covers** saves every album's cover on your Mac
  (in `~/Library/Caches/Mizzle Album Covers`), so the whole wall shows its pictures straight away.

### Sound

- A **24-band graphic equalizer** with presets, plus **bass** and **treble** controls and an auto-preamp that stops clipping.
- A **compressor**, a **limiter**, **loudness compensation** and loudness levelling, with an **A/B compare** switch.
- A live **visualiser** (spectrum bars and waveform).

### Menu bar

- **Click** the note icon to show or hide the player.
- **Right-click** it for play/pause, next, previous, mute, the mini player and Quit.
- The player keeps playing after its window is closed.
- The right-click menu shows how long the app has been running (**Uptime**).

### Coming from Mizzle

On first launch, Mizzle Audio copies your playlists, library and player settings from Mizzle,
so nothing has to be set up again. Your music files are not moved.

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

The script compiles `Music.swift` and `main.swift` for both Apple Silicon and Intel, assembles
`Mizzle Audio.app`, signs it ad-hoc (no Apple Developer account needed), zips it for sharing and
opens it (add `--no-open` to skip that). Put `Mizzle.icns` or `AppIcon.icns` next to the script for the icon.

## Licence

Released under the GNU General Public License v3.0. See [LICENSE](LICENSE). This software comes with
no warranty.
