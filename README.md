# Cadence

A personal, offline music library for Mac and iPhone. Share a YouTube link or
playlist once; Cadence saves the audio (never the video) and plays it locally
from then on, so repeat listening uses no internet data.

- **Rust core** (`core/`) — library database, link parsing, download queue,
  metadata cleanup, audio repackaging. Shared by both apps and testable on
  any platform.
- **SwiftUI apps** (`apple/`) — native Liquid Glass interface and playback
  for macOS 26+ and iOS 26+, one codebase for both.

The Mac is the hub: it downloads with [yt-dlp](https://github.com/yt-dlp/yt-dlp)
and the iPhone syncs from it over the local network.

## Audio quality

Cadence keeps the best audio stream the source offers, exactly as delivered,
with no re-encoding. For YouTube that is Opus at roughly 130–160 kbps (YouTube
does not carry lossless audio). Lossless and hi-res files you already own can
be imported and are played untouched.

## Status

| Part | State |
|---|---|
| Library database, search, playlists, play history | done, tested |
| Link parsing, download queue, retries, playlist mirroring | done, tested |
| Title / artist cleanup | done, tested |
| Opus repackaging for Apple playback (bit-exact, checked against ffmpeg) | done, tested |
| Swift bridge to the core | done, tested from Rust |
| `cadence` command-line tool | done |
| Mac and iPhone app (library, player, downloads, search) | builds and launches in CI; early build |
| Artwork (the video's thumbnail, kept with each download and fetched for older songs) | done, tested in Rust |
| Volume levelling (EBU R128 loudness measured once per song, peak-safe gain) | done; meter tested, the playback side builds in CI |
| Synced lyrics from LRCLIB, scrolling in Now Playing, kept offline and synced to the phone | done; parsing and sync tested, the live lookup not yet tried |
| Helper programs (yt-dlp, Deno) installed and updated by the app, checksum-verified | done, tested (downloads and runs the real binaries) |
| Mac ⇄ iPhone sync over the home network (pairing code, signed requests, resumable transfers, favourites and plays both ways, links queued on the phone) | done, tested end to end in Rust; the Swift screens are new |
| Share extension (iPhone and Mac): share a YouTube link from any app | done; builds in CI, not yet tried on a device |
| Storage limit on the iPhone (favourites and recent plays kept first) | done, tested end to end in Rust |
| Background sync: iPhone syncs while closed when iOS allows; Mac keeps running from the menu bar | done; builds in CI, not yet tried on a device |
| Gapless playback and a ten-band equaliser with presets | done; queue and equaliser logic tested, the sound itself not yet heard on a device |
| Interface: the song's waveform as the scrubber, grouped downloads, gestures, drag and drop, Mac keyboard commands | done; CI takes pictures of every screen from a made-up library |
| Trimming: cut the start or end off a song without changing its file, synced between Mac and iPhone | done; the core, the player's arithmetic and the sync are tested, the sound itself not yet heard on a device |
| Siri and Shortcuts: play, pause, skip, shuffle, favourites, a playlist or a song by name, concert mode on or off | done; the commands are tested, speaking to Siri has not been tried on a device |
| Add music you already have: files and whole folders (MP3, AAC, M4A, FLAC, ALAC, WAV, AIFF, Opus), named from their tags, copied into the library; reach the iPhone by sync | done; the import is tested against real files in Rust and through the Mac app in CI, not yet tried on your own collection |
| Export for backups: songs as one zip or as single files, exactly as Cadence keeps them (no conversion); exported Opus songs carry their names so they restore properly | done; tested in Rust end to end (export, unzip, import again) and through the Mac app in CI, not yet tried on your own library |
| Concert mode: a room around the music, an echo, the tone of a PA and a made-up crowd that murmurs and cheers between songs; four venues | done; the settings and the crowd generator are tested, the sound itself not yet heard on a device |

## Installing

`scripts/package-mac.sh` builds the Mac app into a drag-to-Applications disk
image. Every CI run attaches one under *Artifacts*, and publishing a release
tagged like `v0.1.0` attaches it to that release. See
[docs/INSTALL.md](docs/INSTALL.md) for the first-launch steps.

## Building the apps

On a Mac with Xcode 26, [rustup](https://rustup.rs) and Homebrew (only the
build needs it; the app installs its own downloader):

```bash
brew install xcodegen
```

```bash
scripts/build-xcframework.sh
```

```bash
cd apple && xcodegen generate && open Cadence.xcodeproj
```

In Xcode, pick your team under *Signing & Capabilities* for the **Cadence**
and **CadenceShare** targets, choose the **My Mac**
or iPhone destination, and run. Re-run `build-xcframework.sh` whenever the
Rust core changes. With a free Apple ID the iPhone build has to be re-run
from Xcode every 7 days; the library on the phone is kept. If Xcode says the
bundle identifier is not available, change `CADENCE_BUNDLE_ID` in
`apple/project.yml` (for example to `com.yourname.cadence`) and generate the
project again.

The app icon is drawn by `scripts/make-icon.py`.

To look at the interface without a library, start the app with the
environment variable `CADENCE_DEMO` set to `home`, `songs`, `downloads`,
`nowplaying`, `lyrics`, `queue`, `equaliser`, `concert` or `trim`. It shows made-up songs from a
temporary folder and leaves your real library alone. `scripts/screenshots.sh`
uses this to take a picture of each screen.

## Trying the core

Requires Rust and, for real downloads, `yt-dlp` on your `PATH`.

```bash
cd core
cargo test --workspace
cargo run -p cadence-cli -- doctor
cargo run -p cadence-cli -- add "https://www.youtube.com/playlist?list=..."
cargo run -p cadence-cli -- list
```

`cadence --help` lists every command. The library lives in
`~/Library/Application Support/Cadence` on macOS (override with `--library`).

## A note on use

Cadence is a personal tool. Saving audio from YouTube is against YouTube's
Terms of Service, and whether it is allowed for a given recording depends on
its rights and on the law where you live. Use it for music you are entitled to
keep; it has no features for sharing or redistributing files.
