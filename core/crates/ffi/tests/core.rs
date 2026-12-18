//! Drives the app-facing API the way the Swift apps will: open a library,
//! point it at a (stand-in) downloader, share links, and watch for changes.

#![cfg(unix)]

use cadence_core::*;
use std::os::unix::fs::PermissionsExt;
use std::path::Path;
use std::sync::atomic::{AtomicUsize, Ordering};
use std::sync::Arc;
use std::time::{Duration, Instant};

/// Behaves like the yt-dlp command line for the calls the core makes.
const SCRIPT: &str = include_str!("fake_ytdlp.sh");

#[derive(Default)]
struct Counter {
    library: AtomicUsize,
    jobs: AtomicUsize,
    progress: AtomicUsize,
}

impl CoreObserver for Counter {
    fn library_changed(&self) {
        self.library.fetch_add(1, Ordering::SeqCst);
    }
    fn jobs_changed(&self) {
        self.jobs.fetch_add(1, Ordering::SeqCst);
    }
    fn job_progress(&self, _job_id: String, _bytes_done: i64, _bytes_total: Option<i64>) {
        self.progress.fetch_add(1, Ordering::SeqCst);
    }
    fn tools_progress(&self, _tool: String, _step: String, _bytes_done: i64) {}
    fn sync_progress(&self, _progress: SyncProgress) {}
}

fn setup(dir: &Path) -> (Arc<CadenceCore>, Arc<Counter>) {
    let script = dir.join("fake-yt-dlp");
    std::fs::write(&script, SCRIPT).unwrap();
    std::fs::set_permissions(&script, std::fs::Permissions::from_mode(0o755)).unwrap();

    let core = CadenceCore::open(dir.join("library").to_string_lossy().into_owned()).unwrap();
    core.set_downloader(DownloaderConfig {
        yt_dlp_path: script.to_string_lossy().into_owned(),
        js_runtime: None,
        cookies_from_browser: None,
    });
    let counter = Arc::new(Counter::default());
    core.set_observer(Some(counter.clone()));
    (core, counter)
}

fn wait_until(what: &str, mut done: impl FnMut() -> bool) {
    let deadline = Instant::now() + Duration::from_secs(20);
    while !done() {
        assert!(Instant::now() < deadline, "timed out waiting for {what}");
        std::thread::sleep(Duration::from_millis(20));
    }
}

#[test]
fn share_a_playlist_and_use_the_library() {
    let dir = tempfile::tempdir().unwrap();
    let (core, counter) = setup(dir.path());
    assert_eq!(core.downloader_version().unwrap(), "2099.01.01");
    assert!(!core.downloads_running());

    // Links can be queued before downloads are switched on.
    let outcome = core
        .add_link(
            "https://www.youtube.com/playlist?list=PLevening".into(),
            false,
        )
        .unwrap();
    assert!(matches!(outcome, AddOutcome::Queued { .. }));
    assert!(matches!(
        core.add_link("https://vimeo.com/1".into(), false),
        Err(CoreError::InvalidLink { .. })
    ));
    assert_eq!(core.jobs(true, 10).unwrap().len(), 1);

    core.start_downloads();
    core.start_downloads(); // harmless
    assert!(core.downloads_running());
    wait_until("three tracks", || core.stats().unwrap().track_count == 3);
    wait_until("queue to drain", || core.jobs(true, 10).unwrap().is_empty());

    // The playlist mirrors the source order.
    let playlists = core.playlists().unwrap();
    assert_eq!(playlists.len(), 1);
    assert_eq!(playlists[0].name, "Evening Set");
    assert!(playlists[0].followed);
    let tracks = core.playlist_tracks(playlists[0].id.clone()).unwrap();
    let titles: Vec<&str> = tracks.iter().map(|t| t.title.as_str()).collect();
    assert_eq!(
        titles,
        ["Song aaaaaaaaaaa", "Song bbbbbbbbbbb", "Song ccccccccccc"]
    );
    assert_eq!(tracks[0].artist, "The Lanterns");
    assert_eq!(tracks[0].codec, "aac");

    // Files are where the core says they are.
    let path = core.absolute_path(tracks[0].rel_path.clone());
    assert_eq!(std::fs::read(&path).unwrap(), b"audio-aaaaaaaaaaa");

    // The observer heard about it all.
    assert!(
        counter.library.load(Ordering::SeqCst) >= 4,
        "playlist + three tracks"
    );
    assert!(counter.jobs.load(Ordering::SeqCst) >= 4);
    assert!(counter.progress.load(Ordering::SeqCst) >= 3);

    // Sharing a song that is already here does nothing.
    let again = core
        .add_link("https://youtu.be/bbbbbbbbbbb".into(), false)
        .unwrap();
    assert!(matches!(again, AddOutcome::AlreadyInLibrary { .. }));

    // A new link is picked up while the worker is idle.
    core.add_link("https://youtu.be/ddddddddddd".into(), false)
        .unwrap();
    wait_until("fourth track", || core.stats().unwrap().track_count == 4);

    // Everyday library use.
    let id = tracks[1].id.clone();
    core.set_favourite(id.clone(), true).unwrap();

    // Cut off an intro; the song's details then carry the trim.
    let length = core.track(id.clone()).unwrap().unwrap().duration_ms;
    assert!(core.set_trim(id.clone(), Some(1_500), None).unwrap());
    let trimmed = core.track(id.clone()).unwrap().unwrap();
    assert_eq!(
        (trimmed.trim_start_ms, trimmed.trim_end_ms),
        (Some(1_500), None)
    );
    assert!(!core.set_trim(id.clone(), Some(length), None).unwrap());
    assert!(core.set_trim(id.clone(), None, None).unwrap());
    assert_eq!(core.track(id.clone()).unwrap().unwrap().trim_start_ms, None);
    assert_eq!(core.favourites().unwrap().len(), 1);
    core.record_play(id.clone(), 170_000).unwrap();
    assert_eq!(core.track(id.clone()).unwrap().unwrap().play_count, 1);
    assert_eq!(core.tracks(TrackSort::MostPlayed, 1, 0).unwrap()[0].id, id);
    assert_eq!(core.search("lanterns bbbb".into(), 10).unwrap().len(), 1);
    assert_eq!(core.artists().unwrap().len(), 1);

    core.update_track_meta(
        id.clone(),
        TrackMeta {
            title: "Renamed".into(),
            artist: "The Lanterns".into(),
            album: Some("Map of Hours".into()),
            album_artist: None,
            year: Some(2019),
            track_no: Some(2),
        },
    )
    .unwrap();
    assert_eq!(core.albums().unwrap()[0].album, "Map of Hours");
    assert_eq!(
        core.album_tracks("Map of Hours".into(), "The Lanterns".into())
            .unwrap()[0]
            .title,
        "Renamed"
    );

    let mine = core.create_playlist("Mine".into()).unwrap();
    core.add_to_playlist(mine.id.clone(), tracks[2].id.clone())
        .unwrap();
    core.add_to_playlist(mine.id.clone(), tracks[0].id.clone())
        .unwrap();
    core.set_playlist_tracks(
        mine.id.clone(),
        vec![tracks[0].id.clone(), tracks[2].id.clone()],
    )
    .unwrap();
    let order: Vec<String> = core
        .playlist_tracks(mine.id.clone())
        .unwrap()
        .into_iter()
        .map(|t| t.id)
        .collect();
    assert_eq!(order, [tracks[0].id.clone(), tracks[2].id.clone()]);
    core.rename_playlist(mine.id.clone(), "Favourites".into())
        .unwrap();
    core.delete_playlist(mine.id).unwrap();
    assert_eq!(core.playlists().unwrap().len(), 1);

    // Deleting a track removes its file too.
    core.delete_track(tracks[0].id.clone()).unwrap();
    assert!(!Path::new(&path).exists());
    assert_eq!(core.stats().unwrap().track_count, 3);
    assert!(matches!(
        core.set_playlist_followed(playlists[0].id.clone(), false),
        Ok(())
    ));

    core.stop_downloads();
    wait_until("worker to stop", || !core.downloads_running());
}

#[test]
fn failed_downloads_can_be_retried_and_survive_a_restart() {
    let dir = tempfile::tempdir().unwrap();
    let library_dir = dir.path().join("library").to_string_lossy().into_owned();
    {
        let (core, _) = setup(dir.path());
        core.add_link("https://youtu.be/zzzzzzzzzzz".into(), false)
            .unwrap();
        core.add_link("https://youtu.be/eeeeeeeeeee".into(), false)
            .unwrap();
        core.start_downloads();
        wait_until("one success and one failure", || {
            let jobs = core.jobs(false, 10).unwrap();
            jobs.iter().any(|j| j.state == JobState::Failed)
                && jobs.iter().any(|j| j.state == JobState::Done)
        });
        let failed: Vec<Job> = core.jobs(true, 10).unwrap();
        assert_eq!(failed.len(), 1);
        assert!(failed[0]
            .error
            .as_deref()
            .unwrap()
            .contains("Video unavailable"));

        assert_eq!(core.retry_failed_jobs().unwrap(), 1);
        wait_until("retry to fail again", || {
            core.jobs(true, 10)
                .unwrap()
                .iter()
                .all(|j| j.state == JobState::Failed && j.attempts == 1)
        });
        core.clear_finished_jobs().unwrap();
        assert_eq!(core.jobs(false, 10).unwrap().len(), 1);

        // One failed download can be tried again on its own...
        let failed = core.jobs(true, 10).unwrap().remove(0);
        core.retry_job(failed.id.clone()).unwrap();
        wait_until("the single retry to fail again", || {
            core.jobs(true, 10)
                .unwrap()
                .iter()
                .all(|j| j.state == JobState::Failed && j.attempts == 1)
        });
    } // dropping the core stops and joins the worker

    // Reopening finds the same library.
    let core = CadenceCore::open(library_dir).unwrap();
    assert_eq!(core.stats().unwrap().track_count, 1);
    let open = core.jobs(true, 10).unwrap();
    assert_eq!(open.len(), 1);
    // ...or taken off the list.
    assert!(core.remove_job(open[0].id.clone()).unwrap());
    assert!(!core.remove_job(open[0].id.clone()).unwrap());
    assert!(core.jobs(false, 10).unwrap().is_empty());
}

#[test]
fn music_on_the_computer_can_be_imported() {
    let dir = tempfile::tempdir().unwrap();
    let (core, _) = setup(dir.path());
    let music = dir.path().join("music/Album");
    std::fs::create_dir_all(&music).unwrap();
    // Three seconds of silence as a WAV.
    let mut wav = b"RIFF".to_vec();
    let data_len = 8_000u32 * 2 * 3;
    wav.extend((36 + data_len).to_le_bytes());
    wav.extend(b"WAVEfmt ");
    wav.extend(16u32.to_le_bytes());
    wav.extend(1u16.to_le_bytes());
    wav.extend(1u16.to_le_bytes());
    wav.extend(8_000u32.to_le_bytes());
    wav.extend(16_000u32.to_le_bytes());
    wav.extend(2u16.to_le_bytes());
    wav.extend(16u16.to_le_bytes());
    wav.extend(b"data");
    wav.extend(data_len.to_le_bytes());
    wav.extend(vec![0u8; data_len as usize]);
    std::fs::write(music.join("Odalys Vega - Ghost Notes.wav"), &wav).unwrap();
    std::fs::write(music.join("notes.txt"), b"not music").unwrap();
    std::fs::write(music.join("broken.mp3"), b"not music either").unwrap();

    let found = core.find_music(vec![dir
        .path()
        .join("music")
        .to_string_lossy()
        .into_owned()]);
    assert_eq!(found.len(), 2, "{found:?}");

    let mut added = 0;
    let mut failed = 0;
    for file in &found {
        match core.import_file(file.clone()).unwrap() {
            ImportResult::Added { track } => {
                added += 1;
                assert_eq!(
                    (track.artist.as_str(), track.title.as_str()),
                    ("Odalys Vega", "Ghost Notes")
                );
            }
            ImportResult::Failed { .. } => failed += 1,
            other => panic!("{other:?}"),
        }
    }
    assert_eq!((added, failed), (1, 1));
    let songs = core.tracks(TrackSort::Title, 10, 0).unwrap();
    assert_eq!(songs.len(), 1);
    assert!(std::path::Path::new(&core.absolute_path(songs[0].rel_path.clone())).exists());
    // Importing the same folder again adds nothing.
    let again = core.import_file(found[0].clone()).unwrap();
    assert!(matches!(
        again,
        ImportResult::AlreadyInLibrary { .. } | ImportResult::Failed { .. }
    ));
}

#[test]
fn songs_can_be_exported_one_by_one_or_as_a_zip() {
    let dir = tempfile::tempdir().unwrap();
    let (core, _) = setup(dir.path());
    let music = dir.path().join("music");
    std::fs::create_dir_all(&music).unwrap();
    for (name, salt) in [("Mira - First.wav", 1u8), ("Mira - Second.wav", 2)] {
        let mut wav = b"RIFF".to_vec();
        let data_len = 8_000u32 * 2;
        wav.extend((36 + data_len).to_le_bytes());
        wav.extend(b"WAVEfmt ");
        wav.extend(16u32.to_le_bytes());
        wav.extend(1u16.to_le_bytes());
        wav.extend(1u16.to_le_bytes());
        wav.extend(8_000u32.to_le_bytes());
        wav.extend(16_000u32.to_le_bytes());
        wav.extend(2u16.to_le_bytes());
        wav.extend(16u16.to_le_bytes());
        wav.extend(b"data");
        wav.extend(data_len.to_le_bytes());
        let mut samples = vec![0u8; data_len as usize];
        samples[0] = salt;
        wav.extend(samples);
        std::fs::write(music.join(name), &wav).unwrap();
    }
    for file in core.find_music(vec![music.to_string_lossy().into_owned()]) {
        core.import_file(file).unwrap();
    }
    let songs = core.tracks(TrackSort::Title, 10, 0).unwrap();
    assert_eq!(songs.len(), 2);

    // One song into a folder, exactly as kept.
    let folder = dir.path().join("out");
    let written = core
        .export_track(songs[0].id.clone(), folder.to_string_lossy().into_owned())
        .unwrap();
    assert_eq!(
        std::fs::read(&written).unwrap(),
        std::fs::read(core.absolute_path(songs[0].rel_path.clone())).unwrap()
    );

    // Everything into a zip, with a song that is not in the library.
    let zip_path = dir.path().join("Backup.zip");
    let zip = core
        .begin_zip_export(zip_path.to_string_lossy().into_owned())
        .unwrap();
    for song in &songs {
        zip.add(song.id.clone()).unwrap();
    }
    assert!(zip.add("nope".into()).is_err());
    assert_eq!(zip.count(), 2);
    assert!(!zip_path.exists());
    assert_eq!(zip.finish().unwrap(), zip_path.to_string_lossy());
    assert!(zip_path.exists());
    assert!(
        zip.add(songs[0].id.clone()).is_err(),
        "finished is finished"
    );

    // Cancelling leaves nothing.
    let stopped = dir.path().join("Stopped.zip");
    let zip = core
        .begin_zip_export(stopped.to_string_lossy().into_owned())
        .unwrap();
    zip.add(songs[0].id.clone()).unwrap();
    zip.cancel();
    assert!(!stopped.exists());
    assert!(!dir.path().join(".Stopped.zip.part").exists());
}
