//! End-to-end tests of the ingest engine against a fake fetcher.

use cadence_db::Library;
use cadence_ingest::*;
use cadence_meta::RawMeta;
use cadence_model::*;
use std::cell::RefCell;
use std::collections::HashMap;
use std::path::Path;

const V1: &str = "aaaaaaaaaaa";
const V2: &str = "bbbbbbbbbbb";
const V3: &str = "ccccccccccc";
/// The start of a JPEG file, which is all the artwork check looks at.
const JPEG: &[u8] = &[
    0xFF, 0xD8, 0xFF, 0xE0, 0, 16, b'J', b'F', b'I', b'F', 0, 1, 1, 0,
];
const PL: &str = "PLtestplaylist0001";

#[derive(Default)]
struct FakeFetcher {
    playlists: RefCell<HashMap<String, Vec<&'static str>>>,
    /// Errors to return for a video, consumed front to back.
    failures: RefCell<HashMap<String, Vec<FetchError>>>,
    downloads: RefCell<Vec<String>>,
}

impl FakeFetcher {
    fn fail(&self, video: &str, errors: Vec<FetchError>) {
        self.failures.borrow_mut().insert(video.into(), errors);
    }
}

impl Fetcher for FakeFetcher {
    fn playlist(&self, id: &str) -> Result<PlaylistInfo, FetchError> {
        let lists = self.playlists.borrow();
        let ids = lists
            .get(id)
            .ok_or_else(|| FetchError::Unavailable("The playlist does not exist".into()))?;
        Ok(PlaylistInfo {
            id: id.into(),
            title: "Road Trip".into(),
            items: ids
                .iter()
                .map(|v| PlaylistItem {
                    video_id: v.to_string(),
                    title: format!("Song {v}"),
                    duration_ms: None,
                })
                .collect(),
        })
    }

    fn download_audio(
        &self,
        video_id: &str,
        dest_dir: &Path,
        on_progress: &mut dyn FnMut(Progress),
    ) -> Result<Downloaded, FetchError> {
        if let Some(queue) = self.failures.borrow_mut().get_mut(video_id) {
            if !queue.is_empty() {
                return Err(queue.remove(0));
            }
        }
        self.downloads.borrow_mut().push(video_id.to_string());
        let picture = dest_dir.join(format!("{video_id}.jpg"));
        std::fs::write(&picture, JPEG).unwrap();
        let body = vec![7u8; 600 * 1024];
        let file_path = dest_dir.join(format!("{video_id}.webm"));
        std::fs::write(&file_path, &body).unwrap();
        on_progress(Progress {
            bytes_done: 300 * 1024,
            bytes_total: Some(body.len() as i64),
        });
        on_progress(Progress {
            bytes_done: body.len() as i64,
            bytes_total: Some(body.len() as i64),
        });
        Ok(Downloaded {
            video_id: video_id.into(),
            file_path,
            file_bytes: body.len() as i64,
            duration_ms: 200_000,
            codec: "opus".into(),
            bitrate_kbps: Some(130),
            sample_rate_hz: Some(48_000),
            thumbnail_url: None,
            thumbnail_path: Some(picture),
            meta: RawMeta {
                title: format!("The Lanterns - Song {video_id} (Official Video)"),
                channel: Some("LanternsVEVO".into()),
                ..Default::default()
            },
        })
    }

    fn fetch_thumbnail(
        &self,
        video_id: &str,
        dest_dir: &Path,
    ) -> Result<Option<std::path::PathBuf>, FetchError> {
        if video_id == V3 {
            return Err(FetchError::Unavailable("gone".into()));
        }
        let picture = dest_dir.join(format!("{video_id}.webp"));
        // A tiny but well-formed WebP header.
        let mut webp = b"RIFF\x10\0\0\0WEBPVP8 ".to_vec();
        webp.extend_from_slice(&[0; 8]);
        std::fs::write(&picture, webp).unwrap();
        Ok(Some(picture))
    }
}

struct Fixture {
    _dir: tempfile::TempDir,
    paths: LibraryPaths,
    library: Library,
    fetcher: FakeFetcher,
}

fn fixture() -> Fixture {
    let dir = tempfile::tempdir().unwrap();
    let paths = LibraryPaths::new(dir.path());
    paths.prepare().unwrap();
    let library = Library::open(paths.database()).unwrap();
    Fixture {
        _dir: dir,
        paths,
        library,
        fetcher: FakeFetcher::default(),
    }
}

fn watch(v: &str) -> String {
    format!("https://www.youtube.com/watch?v={v}")
}

/// Run jobs until the queue is idle, ignoring retry delays.
fn drain(f: &mut Fixture) -> Vec<Step> {
    let mut steps = Vec::new();
    loop {
        let mut engine = Engine::new(&mut f.library, &f.paths, &f.fetcher);
        match engine.run_next(&mut |_| {}).unwrap() {
            Step::Idle { .. } => return steps,
            step => steps.push(step),
        }
    }
}

#[test]
fn single_video_is_downloaded_cleaned_and_stored() {
    let mut f = fixture();
    let mut events = Vec::new();
    {
        let mut engine = Engine::new(&mut f.library, &f.paths, &f.fetcher);
        assert!(matches!(
            engine.enqueue(&watch(V1), false).unwrap(),
            Enqueued::Queued(_)
        ));
        assert!(matches!(
            engine
                .enqueue(&format!("https://youtu.be/{V1}"), false)
                .unwrap(),
            Enqueued::AlreadyQueued(_)
        ));
        let step = engine.run_next(&mut |e| events.push(e)).unwrap();
        let Step::TrackAdded { track, .. } = step else {
            panic!("{step:?}")
        };
        assert_eq!(track.artist, "The Lanterns");
        assert_eq!(track.title, format!("Song {V1}"));
        assert_eq!(track.codec, "opus");
        assert_eq!(track.source.as_ref().unwrap().provider_id, V1);

        // The file is in the library folder, and the work folder is gone.
        let stored = f.paths.absolute(&track.rel_path);
        assert_eq!(std::fs::metadata(&stored).unwrap().len(), 600 * 1024);
        assert!(track.rel_path.starts_with("media/") && track.rel_path.ends_with(".webm"));
        assert_eq!(std::fs::read_dir(f.paths.tmp_dir()).unwrap().count(), 0);

        // The video's picture became the artwork.
        let art = track.art_rel_path.clone().expect("artwork kept");
        assert!(art.starts_with("art/") && art.ends_with(".jpg"), "{art}");
        assert_eq!(std::fs::read(f.paths.absolute(&art)).unwrap(), JPEG);

        // Sharing it again downloads nothing.
        assert!(matches!(
            engine.enqueue(&watch(V1), false).unwrap(),
            Enqueued::AlreadyInLibrary(_)
        ));
        assert!(matches!(
            engine.run_next(&mut |_| {}).unwrap(),
            Step::Idle { next_at: None }
        ));
    }
    assert!(matches!(events.first(), Some(Event::Started(_))));
    assert_eq!(
        events
            .iter()
            .filter(|e| matches!(e, Event::Progress { .. }))
            .count(),
        2
    );
    assert_eq!(f.fetcher.downloads.borrow().len(), 1);

    let job = &f.library.jobs(false, 10).unwrap()[0];
    assert_eq!(job.state, JobState::Done);
    assert_eq!(
        job.title.as_deref(),
        Some(format!("The Lanterns – Song {V1}").as_str())
    );
    assert_eq!(job.bytes_total, Some(600 * 1024));
}

/// A fetcher that hands back a real Opus-in-WebM file, as YouTube does.
struct RealFileFetcher;

impl Fetcher for RealFileFetcher {
    fn playlist(&self, _: &str) -> Result<PlaylistInfo, FetchError> {
        Err(FetchError::Other("not used".into()))
    }

    fn download_audio(
        &self,
        video_id: &str,
        dest_dir: &Path,
        _: &mut dyn FnMut(Progress),
    ) -> Result<Downloaded, FetchError> {
        let body: &[u8] = include_bytes!("fixtures/tone.webm");
        let file_path = dest_dir.join(format!("{video_id}.webm"));
        std::fs::write(&file_path, body).unwrap();
        Ok(Downloaded {
            video_id: video_id.into(),
            file_path,
            file_bytes: body.len() as i64,
            duration_ms: 1000, // deliberately imprecise, like rounded site metadata
            codec: "opus".into(),
            bitrate_kbps: Some(64),
            sample_rate_hz: Some(48_000),
            thumbnail_url: None,
            thumbnail_path: None,
            meta: RawMeta {
                title: "Tone".into(),
                channel: Some("Test Signals".into()),
                ..Default::default()
            },
        })
    }
}

#[test]
fn opus_is_repackaged_into_a_container_apple_devices_play() {
    let mut f = fixture();
    let fetcher = RealFileFetcher;
    let mut engine = Engine::new(&mut f.library, &f.paths, &fetcher);
    engine.enqueue(&watch(V1), false).unwrap();
    let Step::TrackAdded { track, .. } = engine.run_next(&mut |_| {}).unwrap() else {
        panic!()
    };

    assert!(track.rel_path.ends_with(".caf"), "{}", track.rel_path);
    assert_eq!(
        track.duration_ms, 500,
        "duration comes from the audio itself"
    );
    let stored = std::fs::read(f.paths.absolute(&track.rel_path)).unwrap();
    assert_eq!(track.file_bytes, stored.len() as i64);

    // The audio packets are the very same bytes that were downloaded.
    let original = cadence_media::read_webm_opus(include_bytes!("fixtures/tone.webm")).unwrap();
    let repackaged = cadence_media::read_caf_opus(&stored).unwrap();
    assert_eq!(repackaged.packets, original.packets);
    assert_eq!(std::fs::read_dir(f.paths.tmp_dir()).unwrap().count(), 0);
}

#[test]
fn playlist_is_mirrored_in_order_without_duplicate_downloads() {
    let mut f = fixture();
    f.fetcher
        .playlists
        .borrow_mut()
        .insert(PL.into(), vec![V1, V2, V2, V3]);

    // V2 is already in the library before the playlist is shared.
    Engine::new(&mut f.library, &f.paths, &f.fetcher)
        .enqueue(&watch(V2), false)
        .unwrap();
    drain(&mut f);

    let url = format!("https://www.youtube.com/playlist?list={PL}");
    Engine::new(&mut f.library, &f.paths, &f.fetcher)
        .enqueue(&url, false)
        .unwrap();
    let steps = drain(&mut f);
    let Step::PlaylistSynced {
        playlist, queued, ..
    } = &steps[0]
    else {
        panic!("{:?}", steps[0])
    };
    assert_eq!(*queued, 2, "only the two missing songs are queued");
    assert_eq!(playlist.name, "Road Trip");
    assert!(playlist.followed);

    let titles: Vec<String> = f
        .library
        .playlist_tracks(&playlist.id)
        .unwrap()
        .into_iter()
        .map(|t| t.title)
        .collect();
    assert_eq!(
        titles,
        [
            format!("Song {V1}"),
            format!("Song {V2}"),
            format!("Song {V3}")
        ]
    );
    assert_eq!(
        f.fetcher.downloads.borrow().len(),
        3,
        "each song fetched exactly once"
    );

    // The playlist gains a song and drops one; a refresh mirrors that.
    f.fetcher
        .playlists
        .borrow_mut()
        .insert(PL.into(), vec![V3, V1]);
    assert_eq!(
        Engine::new(&mut f.library, &f.paths, &f.fetcher)
            .refresh_followed()
            .unwrap(),
        1
    );
    drain(&mut f);
    let titles: Vec<String> = f
        .library
        .playlist_tracks(&playlist.id)
        .unwrap()
        .into_iter()
        .map(|t| t.title)
        .collect();
    assert_eq!(titles, [format!("Song {V3}"), format!("Song {V1}")]);
    assert_eq!(
        f.library.stats().unwrap().track_count,
        3,
        "songs removed upstream stay in the library"
    );
    assert_eq!(f.library.playlists().unwrap().len(), 1);
}

#[test]
fn video_inside_playlist_follows_the_callers_choice() {
    let mut f = fixture();
    f.fetcher
        .playlists
        .borrow_mut()
        .insert(PL.into(), vec![V1, V2]);
    let url = format!("https://www.youtube.com/watch?v={V1}&list={PL}");

    let mut engine = Engine::new(&mut f.library, &f.paths, &f.fetcher);
    let Enqueued::Queued(job) = engine.enqueue(&url, false).unwrap() else {
        panic!()
    };
    assert_eq!((job.kind, job.provider_id.as_str()), (JobKind::Track, V1));
    let Enqueued::Queued(job) = engine.enqueue(&url, true).unwrap() else {
        panic!()
    };
    assert_eq!(
        (job.kind, job.provider_id.as_str()),
        (JobKind::Playlist, PL)
    );
    assert!(matches!(
        engine.enqueue("https://example.com/x", false),
        Err(IngestError::Link(_))
    ));
}

#[test]
fn temporary_failures_retry_and_permanent_ones_do_not() {
    let mut f = fixture();
    f.fetcher
        .fail(V1, vec![FetchError::Temporary("HTTP Error 503".into())]);
    f.fetcher.fail(
        V2,
        vec![FetchError::Unavailable("Video unavailable".into())],
    );

    let mut engine = Engine::new(&mut f.library, &f.paths, &f.fetcher);
    engine.enqueue(&watch(V1), false).unwrap();
    engine.enqueue(&watch(V2), false).unwrap();

    let Step::Failed {
        job,
        will_retry,
        error,
    } = engine.run_next(&mut |_| {}).unwrap()
    else {
        panic!()
    };
    assert!(will_retry);
    assert_eq!(error, "HTTP Error 503");
    assert_eq!(job.state, JobState::Queued);
    assert!(job.next_attempt_at > now_ms());

    let Step::Failed {
        job, will_retry, ..
    } = engine.run_next(&mut |_| {}).unwrap()
    else {
        panic!()
    };
    assert!(!will_retry);
    assert_eq!(job.state, JobState::Failed);

    // The retry is waiting for its backoff.
    let Step::Idle { next_at: Some(at) } = engine.run_next(&mut |_| {}).unwrap() else {
        panic!()
    };
    assert!(at > now_ms());
    assert_eq!(
        std::fs::read_dir(f.paths.tmp_dir()).unwrap().count(),
        0,
        "failed work is cleaned up"
    );
}

#[test]
fn gives_up_after_max_attempts() {
    let mut f = fixture();
    let errors = (0..10)
        .map(|_| FetchError::Temporary("timeout".into()))
        .collect();
    f.fetcher.fail(V1, errors);
    Engine::new(&mut f.library, &f.paths, &f.fetcher)
        .enqueue(&watch(V1), false)
        .unwrap();

    let mut attempts = 0;
    loop {
        // Skip the backoff by claiming "in the future".
        let job = f.library.jobs(true, 1).unwrap().remove(0);
        if job.state == JobState::Failed {
            break;
        }
        f.library.fail_job(&job.id, "waiting", Some(0)).unwrap();
        let step = Engine::new(&mut f.library, &f.paths, &f.fetcher)
            .run_next(&mut |_| {})
            .unwrap();
        assert!(matches!(step, Step::Failed { .. }));
        attempts += 1;
        assert!(attempts <= MAX_ATTEMPTS, "kept retrying past the limit");
    }
    assert_eq!(attempts, MAX_ATTEMPTS);
    assert_eq!(f.library.stats().unwrap().track_count, 0);
}

#[test]
fn missing_artwork_is_filled_in_later() {
    let mut f = fixture();
    for v in [V1, V2, V3] {
        let mut engine = Engine::new(&mut f.library, &f.paths, &f.fetcher);
        engine.enqueue(&watch(v), false).unwrap();
    }
    drain(&mut f);
    // Pretend these were downloaded before artwork was kept.
    for t in f.library.tracks(TrackSort::Title, 100, 0).unwrap() {
        std::fs::remove_file(f.paths.absolute(t.art_rel_path.as_ref().unwrap())).unwrap();
        f.library.set_track_art(&t.id, None).unwrap();
    }
    assert_eq!(f.library.tracks_needing_art(100).unwrap().len(), 3);

    let mut engine = Engine::new(&mut f.library, &f.paths, &f.fetcher);
    // V3's picture cannot be fetched; the others get one.
    assert_eq!(engine.fill_missing_art(100, &|| false).unwrap(), 2);
    let left = f.library.tracks_needing_art(100).unwrap();
    assert_eq!(left.len(), 1);
    assert_eq!(left[0].source.as_ref().unwrap().provider_id, V3);
    for t in f.library.tracks(TrackSort::Title, 100, 0).unwrap() {
        if let Some(art) = t.art_rel_path {
            assert!(art.ends_with(".webp"));
            assert!(f.paths.absolute(&art).is_file());
        }
    }
    assert_eq!(std::fs::read_dir(f.paths.tmp_dir()).unwrap().count(), 0);

    // Cancelling stops before doing anything.
    let mut engine = Engine::new(&mut f.library, &f.paths, &f.fetcher);
    assert_eq!(engine.fill_missing_art(100, &|| true).unwrap(), 0);
}

#[test]
fn a_file_that_is_not_a_picture_is_not_kept_as_artwork() {
    struct OddFetcher;
    impl Fetcher for OddFetcher {
        fn playlist(&self, _: &str) -> Result<PlaylistInfo, FetchError> {
            Err(FetchError::Other("not used".into()))
        }
        fn download_audio(
            &self,
            video_id: &str,
            dest_dir: &Path,
            _: &mut dyn FnMut(Progress),
        ) -> Result<Downloaded, FetchError> {
            let file_path = dest_dir.join(format!("{video_id}.m4a"));
            std::fs::write(&file_path, b"audio").unwrap();
            let picture = dest_dir.join(format!("{video_id}.jpg"));
            std::fs::write(&picture, b"<html>not a picture</html>").unwrap();
            Ok(Downloaded {
                video_id: video_id.into(),
                file_path,
                file_bytes: 5,
                duration_ms: 1000,
                codec: "aac".into(),
                bitrate_kbps: None,
                sample_rate_hz: None,
                thumbnail_url: None,
                thumbnail_path: Some(picture),
                meta: RawMeta {
                    title: "Odd".into(),
                    ..Default::default()
                },
            })
        }
    }
    let mut f = fixture();
    let fetcher = OddFetcher;
    let mut engine = Engine::new(&mut f.library, &f.paths, &fetcher);
    engine.enqueue(&watch(V1), false).unwrap();
    let Step::TrackAdded { track, .. } = engine.run_next(&mut |_| {}).unwrap() else {
        panic!()
    };
    assert_eq!(track.art_rel_path, None);
}
