# Installing Cadence on a Mac

**Needs:** a Mac with Apple Silicon (M1 or later) running macOS 26 or later.

1. Download `Cadence-<version>-mac.dmg` from the
   [Releases page](https://github.com/aamanbhagat/music/releases), or from
   *Artifacts* on a build's page under
   [Actions](https://github.com/aamanbhagat/music/actions) (that download is a
   zip with the disk image inside). Open it and drag **Cadence** onto
   **Applications**.

2. Open Cadence. The first time, macOS says it could not verify the app,
   because this build is not signed with a paid Apple Developer ID. Click
   **Done**, then go to **System Settings → Privacy & Security**, scroll down
   to *"Cadence" was blocked…* and click **Open Anyway**. You only do this
   once. (The same thing from Terminal:
   `xattr -dr com.apple.quarantine /Applications/Cadence.app`.)

3. Wait a moment. The first time it opens, Cadence downloads the two helper
   programs it needs (yt-dlp, which fetches the audio, and Deno, which yt-dlp
   uses to read YouTube's pages) from their official GitHub releases, checks
   them against the published checksums and installs them in its own folder.
   A banner shows the progress. You need nothing else installed, and Cadence
   checks for newer versions about twice a day, because YouTube changes
   often. **Settings** (⌘,) shows what is installed and has a *Check for
   Updates* button.

4. Click **+** (or press ⌘N), paste a YouTube song or playlist link, and add
   it. Only the audio is fetched, once; after that it plays from your Mac.

You can also share a link straight from Safari or another app: in the
**Share** menu choose **Cadence**. If it is not listed, turn it on under
**System Settings → General → Login Items & Extensions → Sharing**.

Your library is kept in `~/Library/Application Support/Cadence`. To remove
Cadence completely, delete the app and that folder.

## iPhone

There is no installer for the iPhone app: with a free Apple ID an app can only
be put on a phone by building it from Xcode (steps in the
[README](../README.md#building-the-apps)). The build lasts 7 days; run it
again from Xcode and the music already on the phone is kept.

### Syncing with the Mac

The Mac downloads; the iPhone gets the songs from the Mac over your home
Wi-Fi, so syncing uses no internet data.

1. On the Mac, open **Settings → iPhone**, turn on **Share with iPhone** and
   choose **Pair a New iPhone…**. macOS asks whether Cadence may accept
   incoming connections the first time: allow it. A six-digit code appears.
2. On the iPhone, open Cadence, tap the sync button at the top left (or
   **Settings → Mac**), allow **Local Network** access when iOS asks, pick
   your Mac and type the code. If the Mac does not show up, type the address
   the Mac's settings show instead.
3. Songs, playlists, artwork and your favourites sync right away, and again
   every time you open Cadence on the same Wi-Fi.

To add music from the iPhone, tap **Share** in the YouTube app (or Safari)
and choose **Cadence**; the first time, it may be under **More**. The link is
saved on the phone even when you are away from home; the Mac downloads it at
the next sync and the song arrives on the phone. Tap **Open Cadence** after
sharing to sync right away.
You can keep everything on the phone or only chosen playlists, and set a
limit on how much space the songs may take (**Up to** on the sync screen).
When they do not all fit, favourites come first, then the songs you played
most recently, then the newest; the rest stay on the Mac.

The iPhone also syncs by itself now and then while Cadence is closed. iOS
decides when (usually when the phone is idle, and more often for apps you open
a lot), so it is a bonus, not a schedule: opening Cadence still syncs at once.
On the Mac, Cadence keeps an icon in the menu bar; while it is there, closing
the window leaves Cadence running so downloads continue and the phone can
sync. **Settings → Mac** turns the icon off and can open Cadence at login.

Each request is signed with a key made during pairing, and every song is
checked against its hash, so someone else on your network cannot sync or
change your library without the code. The traffic itself is not encrypted, so
someone watching the network could still see what is sent; pair only on a
network you trust. **Remove** a phone in the Mac's settings to
cut it off.

## What to expect from this build

This is an early build. The interface, library, queue and player are in
place, along with:

- **Artwork**: the picture YouTube shows for each video, kept next to the
  song. Songs downloaded with an older build get theirs the next time the Mac
  app opens. These are video thumbnails, shown centre-cropped; there is no
  album-cover lookup yet.
- **Even Out Volume** (Settings → Playback, on by default): each song is
  measured once on the device and played at about the same loudness. Quiet
  songs are only raised as far as they can go without clipping.
- **Lyrics**: the Mac looks songs up on [LRCLIB](https://lrclib.net), a free
  lyrics database, a few kilobytes each, and sends them to the iPhone with the
  songs. Tap the speech-bubble button in Now Playing; timed lyrics follow the
  song and a tap on a line jumps there. Not every song has lyrics.

- **Gapless playback**: songs follow each other with no silence in between,
  so live albums and mixes play as they were made. (Two songs in a row need
  the same sample rate for this; songs from YouTube all share one.)
- **Equaliser**: ten bands and a set of presets. Drag across the curve to
  shape the sound; it is heard as you move. Open it from the player, or from
  Settings → Playback. Raising a band lowers the overall level by the same
  amount, so loud passages stay clean.
- **Trimming**: cut off a talking intro, a sketch at the end or a long
  silence. Open a song's **…** menu and choose **Trim Start or End**, then
  drag the two ends in over the picture of the song. Each time you let go you
  hear what the song now starts or ends with, and **−** and **+** move an end
  by half a second. The file itself is not changed, so **Reset** brings the
  whole song back at any time. A trim made on the Mac reaches the iPhone at
  the next sync, and the other way round. For songs saved from YouTube,
  **Find the intro and ending for me** asks
  [SponsorBlock](https://sponsor.ajay.app), a community list of the parts of
  videos that are not music; many music videos are marked there, many are not.

- **Add music you already have** (Mac): choose **File → Add Files and
  Folders…**, use the **+** button, or drop files and folders on the window or
  the Dock icon. Folders are read all the way down, in album order. Cadence
  copies each file into its library and leaves yours where it is; a file
  added twice is only kept once. Names, artist, album and cover come from the
  file's tags, or from its name ("Artist - Title.mp3") when it has none, and a
  `cover.jpg` or `folder.jpg` beside the songs is used for art. MP3, AAC and
  M4A, FLAC, Apple Lossless, WAV, AIFF and Opus are accepted, and are kept
  as they are with no conversion. Ogg Vorbis, WMA and similar files cannot
  be played by Apple devices; they are listed as skipped with the reason.
  Songs are added on the Mac only. They reach the iPhone at the next sync,
  because the phone always matches the Mac's library.
- **Export for backups** (Mac): **File → Export Library as Zip…** (⇧⌘E) makes
  one zip with every song in `Cadence Music/Artist/Album/`, or **Export
  Library to Folder…** copies them as single files named `Artist - Title`. For
  one song use its **…** menu → **Export Song…**; for a playlist, its options
  menu → **Export Playlist as Zip…**. Settings has a **Backup** section too.
  Nothing is converted: each song is the same file Cadence plays, in the
  format it is kept in (YouTube songs are Opus in a `.caf` file, which plays
  in Apple's apps and VLC but not in every other player). Songs kept that way
  also have their title, artist and album written after the audio, so the
  file still says what it is. To restore, unzip and use **Add Files and
  Folders**; names come back, though play counts, favourites and playlists do
  not. A song that cannot be read is listed as skipped and the rest are still
  exported. Exporting is on the Mac only; the iPhone holds copies of what the
  Mac has.
- **Concert mode**: turn it on from the player's microphone button (press and
  hold it to pick a venue), from the **…** menu, **Playback → Concert Mode On
  or Off** (⌥⌘K) or Settings → Playback. The music is placed in a room with
  an echo off the back wall and the thump and sparkle of a PA system, and a
  crowd murmurs under it and cheers when a song ends. Choose a club, theatre,
  arena or stadium; **Hall sound** sets how much of the room you hear and
  **Crowd** how loud the audience is. The crowd is made up by Cadence, not
  recorded, and your songs are never changed. It uses the same sound
  processing for any song, so the effect is the same on the Mac and the
  iPhone. It makes the sound bigger rather than louder; turn the volume
  down if it feels too much.

## Siri

Cadence answers Siri on the iPhone and the Mac once it has been opened one
time. Say the app's name in the request:

| Say | Does |
|---|---|
| "Play Cadence" | Carries on with the last song, or shuffles your library |
| "Pause Cadence" | Pauses |
| "Next song in Cadence" / "Previous song in Cadence" | Changes song |
| "Shuffle Cadence" | Plays everything in a random order |
| "Play my favourites in Cadence" | Plays the songs you gave a heart |
| "Play *Late drives* in Cadence" | Plays the playlist with that name |
| "Play the song *Paper Lanterns* in Cadence" | Plays that song, then the rest of your library |
| "Favourite this song in Cadence" | Gives the current song a heart |
| "Turn on concert mode in Cadence" / "Turn off concert mode in Cadence" | Switches concert mode |

Siri learns your playlists by name, and the songs you play most and added
most recently (it only takes a limited list). The same actions are in the
**Shortcuts** app under Cadence, where any song can be picked, along with
three more: **Set a Sleep Timer**, **Add a YouTube Link** and **What Is
Playing** (Siri no longer has a built-in phrase for the last one; ask it
from Shortcuts). Use them to build your own, for example "when I get in the car, shuffle my favourites".

## Getting around

The full-screen player:

- The row of bars under the artwork is the song itself, loud parts tall and
  quiet parts short. Drag anywhere on it to move through the song.
- Swipe the artwork sideways to change song; double-tap it to favourite.
- The buttons along the bottom are shuffle, repeat, equaliser, concert mode,
  lyrics and what plays next. In the queue, drag songs to reorder them and swipe one
  away to remove it.

In any list of songs, swipe right to play a song next, or left to favourite
it or add it to the end of the queue. On the iPhone, swipe the small player
above the tab bar sideways to skip. On the Mac, drag songs onto a playlist in
the sidebar, and drag a YouTube link onto the window to add it.

**Downloads** (Mac) shows what is coming in now, what needs attention, what
is waiting and what is finished. Paste a link into the field at the top, use
**Try again** on anything that failed, and swipe or right-click a row to
remove it or copy its link.

Mac keyboard:

| Keys | Does |
|---|---|
| ⌘P | Play or pause |
| ⌥⌘→ / ⌥⌘← | Next / previous song |
| ⇧⌘→ / ⇧⌘← | Forward / back 10 seconds |
| ⌥⌘↑ / ⌥⌘↓ | Volume up / down |
| ⌘L | Favourite the current song |
| ⌥⌘S | Shuffle on or off |
| ⌘U | Show the player |
| ⌘N | Add music |

Each build is compiled, unit-tested and launched once on a clean Mac by the
build service. Downloading from YouTube itself cannot
be exercised there, so if something fails on your Mac, the **Downloads**
screen shows the reason for each item.
