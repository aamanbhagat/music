//! Artwork, loudness, lyrics and the storage limit through the app-facing API.

#![cfg(unix)]

use cadence_core::*;
use std::os::unix::fs::PermissionsExt;
use std::path::Path;
use std::sync::Arc;
use std::time::{Duration, Instant};

const SCRIPT: &str = include_str!("fake_ytdlp.sh");

fn setup(dir: &Path) -> Arc<CadenceCore> {
    let script = dir.join("fake-yt-dlp");
    std::fs::write(&script, SCRIPT).unwrap();
    std::fs::set_permissions(&script, std::fs::Permissions::from_mode(0o755)).unwrap();
    let core = CadenceCore::open(dir.join("library").to_string_lossy().into_owned()).unwrap();
    core.set_downloader(DownloaderConfig {
        yt_dlp_path: script.to_string_lossy().into_owned(),
        js_runtime: None,
        cookies_from_browser: None,
    });
    core
}

fn download(core: &CadenceCore, video: &str) -> Track {
    core.add_link(format!("https://youtu.be/{video}"), false)
        .unwrap();
    core.start_downloads();
    let deadline = Instant::now() + Duration::from_secs(20);
    loop {
        let found = core
            .tracks(TrackSort::Title, 100, 0)
            .unwrap()
            .into_iter()
            .find(|t| t.source_url.as_deref().is_some_and(|u| u.contains(video)));
        if let Some(track) = found {
            return track;
        }
        assert!(Instant::now() < deadline, "download of {video} timed out");
        std::thread::sleep(Duration::from_millis(20));
    }
}

#[test]
fn downloads_keep_artwork_and_old_songs_get_it_later() {
    let dir = tempfile::tempdir().unwrap();
    let core = setup(dir.path());
    let track = download(&core, "aaaaaaaaaaa");
    let art = track.art_rel_path.clone().expect("artwork kept");
    let bytes = std::fs::read(core.absolute_path(art.clone())).unwrap();
    assert!(bytes.starts_with(&[0xFF, 0xD8, 0xFF]));

    // A song from before artwork was kept.
    {
        let lib = cadence_db::Library::open(dir.path().join("library/library.sqlite")).unwrap();
        lib.set_track_art(&track.id, None).unwrap();
    }
    std::fs::remove_file(core.absolute_path(art)).unwrap();
    assert_eq!(core.fill_missing_artwork(10).unwrap(), 1);
    let again = core.track(track.id.clone()).unwrap().unwrap();
    assert!(again.art_rel_path.is_some());
    assert_eq!(core.fill_missing_artwork(10).unwrap(), 0);
}

#[test]
fn loudness_is_measured_and_kept() {
    let dir = tempfile::tempdir().unwrap();
    let core = setup(dir.path());
    let track = download(&core, "bbbbbbbbbbb");
    assert_eq!(track.loudness_lufs, None);
    assert_eq!(core.tracks_needing_loudness(10).unwrap().len(), 1);

    let meter = LoudnessMeter::new(2, 48_000).unwrap();
    let mut samples = Vec::new();
    for i in 0..48_000 * 4 {
        let v = 0.5 * (2.0 * std::f32::consts::PI * 997.0 * i as f32 / 48_000.0).sin();
        samples.push(v);
        samples.push(v);
    }
    for chunk in samples.chunks(8192) {
        meter.add(chunk.to_vec());
    }
    let result = meter.finish().unwrap();
    assert!((result.lufs + 6.02).abs() < 0.1, "{result:?}");
    core.set_loudness(track.id.clone(), result.lufs, result.peak)
        .unwrap();
    assert!(core.tracks_needing_loudness(10).unwrap().is_empty());
    let stored = core.track(track.id.clone()).unwrap().unwrap();
    assert_eq!(stored.loudness_lufs, Some(result.lufs));

    assert!(core.set_loudness(track.id, f64::NAN, 1.0).is_err());
    assert!(LoudnessMeter::new(0, 48_000).is_err());
    assert_eq!(LoudnessMeter::new(1, 44_100).unwrap().finish(), None);
}

#[test]
fn lyrics_are_kept_parsed_and_can_be_searched_again() {
    let dir = tempfile::tempdir().unwrap();
    let core = setup(dir.path());
    let track = download(&core, "ccccccccccc");
    assert_eq!(core.lyrics(track.id.clone()).unwrap(), None);
    assert_eq!(core.tracks_needing_lyrics(10).unwrap().len(), 1);

    core.store_lyrics(
        track.id.clone(),
        Some("[00:01.50]First\n[00:04.00]Second".into()),
        None,
        false,
        Some("lrclib".into()),
    )
    .unwrap();
    let lyrics = core.lyrics(track.id.clone()).unwrap().unwrap();
    assert_eq!(
        lyrics.lines,
        vec![
            LyricLine {
                time_ms: 1_500,
                text: "First".into()
            },
            LyricLine {
                time_ms: 4_000,
                text: "Second".into()
            },
        ]
    );
    assert_eq!(lyrics.plain.as_deref(), Some("First\nSecond"));
    assert!(core.tracks_needing_lyrics(10).unwrap().is_empty());
    assert!(core
        .track(track.id.clone())
        .unwrap()
        .unwrap()
        .lyrics_at
        .is_some());

    // Nothing found is remembered as an empty entry.
    core.store_lyrics(track.id.clone(), None, Some("  ".into()), false, None)
        .unwrap();
    let empty = core.lyrics(track.id.clone()).unwrap().unwrap();
    assert!(empty.lines.is_empty() && empty.plain.is_none() && !empty.instrumental);

    core.forget_lyrics(track.id.clone()).unwrap();
    assert_eq!(core.lyrics(track.id).unwrap(), None);
    assert_eq!(core.tracks_needing_lyrics(10).unwrap().len(), 1);
}

#[test]
fn storage_limit_round_trip() {
    let dir = tempfile::tempdir().unwrap();
    let core = setup(dir.path());
    assert_eq!(core.sync_storage_limit().unwrap(), None);
    core.set_sync_storage_limit(Some(5_000_000_000)).unwrap();
    assert_eq!(core.sync_storage_limit().unwrap(), Some(5_000_000_000));
    core.set_sync_storage_limit(None).unwrap();
    assert_eq!(core.sync_storage_limit().unwrap(), None);
}
