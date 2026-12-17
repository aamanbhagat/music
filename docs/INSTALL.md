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

Not there yet: gapless playback and the equaliser.

Each build is compiled, unit-tested and launched once on a clean Mac by the
build service. Downloading from YouTube itself cannot
be exercised there, so if something fails on your Mac, the **Downloads**
screen shows the reason for each item.
