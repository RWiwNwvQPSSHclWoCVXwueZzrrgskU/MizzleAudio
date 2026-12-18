## Mizzle Audio 1.0

A music player for your own files on your Mac. No streaming, no accounts. It used to live inside
[Mizzle](https://github.com/RWiwNwvQPSSHclWoCVXwueZzrrgskU/Mizzle) and is now its own app.

### Playing

- **Playlists**, a **play queue**, shuffle and repeat. Plays **MP3, AAC/M4A, ALAC, FLAC, WAV and AIFF**.
- Star ratings, play counts, album art, lyrics, and **watched folders** that keep the library up to date.
- A **mini player** that can stay on top and shows the songs coming up, with a shortcut from any app (**⌃⌥⌘I**).
- Media keys, a sleep timer, music alarms, and a choice of speakers or headphones.

### Sound

- A **24-band graphic equalizer** with presets, plus **bass** and **treble** controls and an auto-preamp that stops clipping.
- A **compressor**, a **limiter**, **loudness compensation** and loudness levelling, with an **A/B compare** switch.
- A live **visualiser** (spectrum bars and waveform).

### Menu bar

- **Click** the note icon to show or hide the player.
- **Right-click** it for play/pause, next, previous, mute, the mini player and Quit.
- The player keeps playing after its window is closed.

### Coming from Mizzle

On first launch, Mizzle Audio copies your playlists, library and player settings from Mizzle,
so nothing has to be set up again. Your music files are not moved.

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
