//! Importing music that is already on the computer.

use cadence_db::Library;
use cadence_ingest::{import_file, scan_for_music, ImportOutcome, LibraryPaths};
use cadence_model::Provider;
use std::path::{Path, PathBuf};
use std::process::Command;
use std::sync::Mutex;

/// A mono 16-bit WAV of silence, `seconds` long. `salt` makes files differ.
fn wav(seconds: u32, salt: u8) -> Vec<u8> {
    let rate = 8_000u32;
    let data_len = rate * 2 * seconds;
    let mut w = b"RIFF".to_vec();
    w.extend((36 + data_len).to_le_bytes());
    w.extend(b"WAVEfmt ");
    w.extend(16u32.to_le_bytes());
    w.extend(1u16.to_le_bytes());
    w.extend(1u16.to_le_bytes());
    w.extend(rate.to_le_bytes());
    w.extend((rate * 2).to_le_bytes());
    w.extend(2u16.to_le_bytes());
    w.extend(16u16.to_le_bytes());
    w.extend(b"data");
    w.extend(data_len.to_le_bytes());
    let mut samples = vec![0u8; data_len as usize];
    samples[0] = salt;
    w.extend(samples);
    w
}

struct Fixture {
    _dir: tempfile::TempDir,
    music: PathBuf,
    paths: LibraryPaths,
    library: Mutex<Library>,
}

fn fixture() -> Fixture {
    let dir = tempfile::tempdir().unwrap();
    let music = dir.path().join("music");
    std::fs::create_dir_all(&music).unwrap();
    let paths = LibraryPaths::new(dir.path().join("library"));
    paths.prepare().unwrap();
    let library = Mutex::new(Library::open(paths.database()).unwrap());
    Fixture {
        _dir: dir,
        music,
        paths,
        library,
    }
}

fn write(path: &Path, bytes: &[u8]) {
    std::fs::create_dir_all(path.parent().unwrap()).unwrap();
    std::fs::write(path, bytes).unwrap();
}

fn names(scan: &cadence_ingest::ImportScan, root: &Path) -> Vec<String> {
    scan.files
        .iter()
        .map(|f| {
            f.strip_prefix(root)
                .unwrap()
                .to_string_lossy()
                .replace('\\', "/")
        })
        .collect()
}

#[test]
fn scanning_finds_music_in_album_order_and_skips_the_rest() {
    let f = fixture();
    let m = &f.music;
    write(&m.join("Album/10 - Ten.mp3"), b"x");
    write(&m.join("Album/2 - Two.MP3"), b"x");
    write(&m.join("Album/1 - One.flac"), b"x");
    write(&m.join("Album/cover.jpg"), b"x");
    write(&m.join("Album/notes.txt"), b"x");
    write(&m.join("Album/Disc 2/01.m4a"), b"x");
    write(&m.join(".hidden/secret.mp3"), b"x");
    write(&m.join("Album/.DS_Store"), b"x");
    write(&m.join("__MACOSX/Album/._1.mp3"), b"x");
    write(&m.join("single.wav"), b"x");

    let scan = scan_for_music(std::slice::from_ref(m));
    assert_eq!(
        names(&scan, m),
        [
            "Album/1 - One.flac",
            "Album/2 - Two.MP3",
            "Album/10 - Ten.mp3",
            "Album/Disc 2/01.m4a",
            "single.wav"
        ]
    );

    // A file picked by itself, a folder picked twice, and a missing path.
    let scan = scan_for_music(&[
        m.join("single.wav"),
        m.join("Album/Disc 2"),
        m.join("Album/Disc 2"),
        m.join("gone"),
    ]);
    assert_eq!(names(&scan, m), ["single.wav", "Album/Disc 2/01.m4a"]);
    assert!(scan_for_music(&[]).files.is_empty());
}

#[cfg(unix)]
#[test]
fn a_folder_that_links_back_up_is_not_read_forever() {
    let f = fixture();
    write(&f.music.join("a/song.wav"), b"x");
    std::os::unix::fs::symlink(&f.music, f.music.join("a/loop")).unwrap();
    let scan = scan_for_music(std::slice::from_ref(&f.music));
    assert_eq!(names(&scan, &f.music), ["a/song.wav"]);
}

#[test]
fn a_file_becomes_a_song_and_is_never_imported_twice() {
    let f = fixture();
    let src = f
        .music
        .join("Mira Solène - Harbour Lights (Official Audio).wav");
    write(&src, &wav(3, 1));

    let ImportOutcome::Added(track) = import_file(&f.library, &f.paths, &src).unwrap() else {
        panic!("not added");
    };
    // No tags, so the file's name is read as "Artist - Title".
    assert_eq!(track.artist, "Mira Solène");
    assert_eq!(track.title, "Harbour Lights");
    assert_eq!(track.codec, "wav");
    assert_eq!(track.duration_ms, 3_000);
    assert_eq!(track.sample_rate_hz, Some(8_000));
    assert_eq!(
        track.bitrate_kbps,
        Some(128),
        "worked out from size and length"
    );
    let source = track.source.as_ref().unwrap();
    assert_eq!(source.provider, Provider::Local);
    assert!(!source.url.contains("Mira"), "the file's name is not kept");

    // The library holds its own copy; the original is untouched.
    let stored = f.paths.absolute(&track.rel_path);
    assert!(track.rel_path.starts_with("media/") && track.rel_path.ends_with(".wav"));
    assert_eq!(
        std::fs::read(&stored).unwrap(),
        std::fs::read(&src).unwrap()
    );
    assert!(src.exists());
    assert_eq!(
        f.library
            .lock()
            .unwrap()
            .track(&track.id)
            .unwrap()
            .unwrap()
            .title,
        "Harbour Lights"
    );

    // The same bytes under another name are recognised.
    let copy = f.music.join("elsewhere/copy.wav");
    std::fs::create_dir_all(copy.parent().unwrap()).unwrap();
    std::fs::copy(&src, &copy).unwrap();
    match import_file(&f.library, &f.paths, &copy).unwrap() {
        ImportOutcome::AlreadyInLibrary(same) => assert_eq!(same.id, track.id),
        other => panic!("expected a duplicate, got {other:?}"),
    }
    // A different file is a different song.
    let other = f.music.join("Other.wav");
    write(&other, &wav(3, 2));
    assert!(matches!(
        import_file(&f.library, &f.paths, &other).unwrap(),
        ImportOutcome::Added(_)
    ));
    assert_eq!(
        f.library
            .lock()
            .unwrap()
            .tracks(cadence_model::TrackSort::Title, 100, 0)
            .unwrap()
            .len(),
        2
    );
    // Nothing is left behind in the working folder.
    let leftovers = std::fs::read_dir(f.paths.tmp_dir())
        .map(|d| d.count())
        .unwrap_or(0);
    assert_eq!(leftovers, 0);
}

#[test]
fn a_picture_beside_the_songs_becomes_their_artwork() {
    let f = fixture();
    let src = f.music.join("Album/01 Song.wav");
    write(&src, &wav(2, 3));
    // The first bytes of a JPEG are all that is looked at.
    write(
        &f.music.join("Album/Folder.jpg"),
        &[0xFF, 0xD8, 0xFF, 0xE0, 0, 0, 0, 0, 0, 0, 0, 0],
    );
    let ImportOutcome::Added(track) = import_file(&f.library, &f.paths, &src).unwrap() else {
        panic!("not added");
    };
    let art = track.art_rel_path.expect("artwork");
    assert!(art.ends_with(".jpg"));
    assert!(f.paths.absolute(&art).exists());
}

#[test]
fn what_is_not_music_is_reported_not_stored() {
    let f = fixture();
    let fake = f.music.join("fake.mp3");
    write(&fake, b"these are words, not sound");
    let outcome = import_file(&f.library, &f.paths, &fake).unwrap();
    assert!(matches!(outcome, ImportOutcome::Failed(_)), "{outcome:?}");

    let gone = f.music.join("gone.flac");
    assert!(matches!(
        import_file(&f.library, &f.paths, &gone).unwrap(),
        ImportOutcome::Failed(_)
    ));
    assert!(f
        .library
        .lock()
        .unwrap()
        .tracks(cadence_model::TrackSort::Title, 10, 0)
        .unwrap()
        .is_empty());
    let stored = walk_count(&f.paths.media_dir());
    assert_eq!(stored, 0, "no half-imported files");
}

fn walk_count(dir: &Path) -> usize {
    let Ok(entries) = std::fs::read_dir(dir) else {
        return 0;
    };
    entries
        .filter_map(|e| e.ok())
        .map(|e| {
            if e.path().is_dir() {
                walk_count(&e.path())
            } else {
                1
            }
        })
        .sum()
}

// ---- with real encoders (ffmpeg) -------------------------------------------

fn have_ffmpeg() -> bool {
    let found = Command::new("ffmpeg")
        .arg("-version")
        .output()
        .map(|o| o.status.success())
        .unwrap_or(false);
    if !found && std::env::var_os("CADENCE_REQUIRE_FFMPEG").is_some() {
        panic!("ffmpeg is required for this test but was not found");
    }
    found
}

fn encode(path: &Path, codec: &[&str], metadata: &[&str]) {
    std::fs::create_dir_all(path.parent().unwrap()).unwrap();
    let mut cmd = Command::new("ffmpeg");
    cmd.args([
        "-v",
        "error",
        "-y",
        "-f",
        "lavfi",
        "-i",
        "sine=frequency=440:duration=3:sample_rate=48000",
    ]);
    cmd.args(codec);
    for m in metadata {
        cmd.args(["-metadata", m]);
    }
    let out = cmd.arg(path).output().unwrap();
    assert!(
        out.status.success(),
        "{}",
        String::from_utf8_lossy(&out.stderr)
    );
}

#[test]
fn tags_win_over_the_file_name() {
    if !have_ffmpeg() {
        return;
    }
    let f = fixture();
    let src = f.music.join("track07.flac");
    encode(
        &src,
        &["-c:a", "flac"],
        &[
            "title=Salt and Neon",
            "artist=The Night Ferries",
            "album=Salt and Neon",
            "date=2021",
            "track=7",
        ],
    );
    let ImportOutcome::Added(track) = import_file(&f.library, &f.paths, &src).unwrap() else {
        panic!("not added");
    };
    assert_eq!(
        (
            track.title.as_str(),
            track.artist.as_str(),
            track.album.as_deref()
        ),
        ("Salt and Neon", "The Night Ferries", Some("Salt and Neon"))
    );
    assert_eq!(
        (track.year, track.track_no, track.codec.as_str()),
        (Some(2021), Some(7), "flac")
    );
    assert!((2_900..=3_100).contains(&track.duration_ms));
    assert_eq!(track.sample_rate_hz, Some(48_000));
}

#[test]
fn an_opus_file_is_repackaged_like_a_download() {
    if !have_ffmpeg() {
        return;
    }
    let f = fixture();
    let src = f.music.join("night drive.opus");
    encode(
        &src,
        &["-c:a", "libopus", "-b:a", "128k"],
        &["title=Night Drive", "artist=Odalys Vega"],
    );
    let ImportOutcome::Added(track) = import_file(&f.library, &f.paths, &src).unwrap() else {
        panic!("not added");
    };
    assert_eq!(track.codec, "opus");
    assert!(track.rel_path.ends_with(".caf"));
    assert_eq!(
        (track.title.as_str(), track.artist.as_str()),
        ("Night Drive", "Odalys Vega")
    );
    assert_eq!(track.duration_ms, 3_000);
    // The stored file is a CAF that holds the same Opus packets.
    let stored = std::fs::read(f.paths.absolute(&track.rel_path)).unwrap();
    assert!(cadence_media::read_caf_opus(&stored).is_ok());
}

#[test]
fn ogg_vorbis_is_explained() {
    if !have_ffmpeg() {
        return;
    }
    let f = fixture();
    let src = f.music.join("old.ogg");
    encode(&src, &["-c:a", "libvorbis"], &[]);
    match import_file(&f.library, &f.paths, &src).unwrap() {
        ImportOutcome::Unsupported(why) => assert!(why.contains("Apple"), "{why}"),
        other => panic!("{other:?}"),
    }
    assert_eq!(walk_count(&f.paths.media_dir()), 0);
}
