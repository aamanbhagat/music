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

3. Install the downloader Cadence drives, with [Homebrew](https://brew.sh):

   ```bash
   brew install yt-dlp deno
   ```

   Cadence finds both on its own; **Settings** (⌘,) shows whether it has.
   YouTube changes often, so when downloads start failing, update it:

   ```bash
   brew upgrade yt-dlp
   ```

4. Click **+** (or press ⌘N), paste a YouTube song or playlist link, and add
   it. Only the audio is fetched, once; after that it plays from your Mac.

Your library is kept in `~/Library/Application Support/Cadence`. To remove
Cadence completely, delete the app and that folder.

## iPhone

There is no installer for the iPhone app: with a free Apple ID an app can only
be put on a phone by building it from Xcode (steps in the
[README](../README.md#building-the-apps)). The iPhone app also cannot receive
music yet — syncing from the Mac is not built — so for now it is the Mac app
that is useful.

## What to expect from this build

This is an early build. The interface, library, queue and player are in
place. Not there yet: album artwork from the source (tiles are generated),
lyrics, volume levelling, gapless playback and the equaliser, Mac-to-iPhone
sync, and sharing straight from the YouTube app.

Each build is compiled, unit-tested and launched once on a clean Mac by the
build service. Downloading from YouTube itself cannot
be exercised there, so if something fails on your Mac, the **Downloads**
screen shows the reason for each item.
