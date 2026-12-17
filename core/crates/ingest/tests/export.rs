//! Taking music out of the library, and bringing it back.

use cadence_db::Library;
use cadence_ingest::{export_file, import_file, ImportOutcome, LibraryPaths, ZipExport};
use cadence_media::{write_caf_opus, OpusStream};
use cadence_model::{Track, TrackSort};
use std::io::Read;
use std::path::{Path, PathBuf};
use std::sync::Mutex;

struct Lib {
    _dir: tempfile::TempDir,
    root: PathBuf,
    paths: LibraryPaths,
    library: Mutex<Library>,
}

fn lib() -> Lib {
    let dir = tempfile::tempdir().unwrap();
    let paths = LibraryPaths::new(dir.path().join("library"));
    paths.prepare().unwrap();
    let library = Mutex::new(Library::open(paths.database()).unwrap());
    Lib {
        root: dir.path().to_path_buf(),
        _dir: dir,
        paths,
        library,
    }
}

fn wav(salt: u8) -> Vec<u8> {
    let data_len = 8_000u32 * 2;
    let mut w = b"RIFF".to_vec();
    w.extend((36 + data_len).to_le_bytes());
    w.extend(b"WAVEfmt ");
    w.extend(16u32.to_le_bytes());
    w.extend(1u16.to_le_bytes());
    w.extend(1u16.to_le_bytes());
    w.extend(8_000u32.to_le_bytes());
    w.extend(16_000u32.to_le_bytes());
    w.extend(2u16.to_le_bytes());
    w.extend(16u16.to_le_bytes());
    w.extend(b"data");
    w.extend(data_len.to_le_bytes());
    let mut samples = vec![0u8; data_len as usize];
    samples[0] = salt;
    w.extend(samples);
    w
}

/// An Opus CAF file made of made-up packets (one second of 20 ms frames).
fn caf(salt: u8) -> Vec<u8> {
    let stream = OpusStream {
        channels: 2,
        pre_skip: 312,
        input_sample_rate: 48_000,
        output_gain_db: 0.0,
        end_padding: None,
        duration_frames: None,
        packets: (0..50u8).map(|n| vec![0xF8, salt, n, 1, 2, 3]).collect(),
    };
    let mut out = Vec::new();
    write_caf_opus(&stream, &mut out).unwrap();
    out
}

fn add(l: &Lib, name: &str, bytes: &[u8]) -> Track {
    let file = l.root.join("source").join(name);
    std::fs::create_dir_all(file.parent().unwrap()).unwrap();
    std::fs::write(&file, bytes).unwrap();
    match import_file(&l.library, &l.paths, &file).unwrap() {
        ImportOutcome::Added(track) => *track,
        other => panic!("{name} was not added: {other:?}"),
    }
}

fn stored(l: &Lib, track: &Track) -> Vec<u8> {
    std::fs::read(l.paths.absolute(&track.rel_path)).unwrap()
}

fn tracks(l: &Lib) -> Vec<Track> {
    l.library
        .lock()
        .unwrap()
        .tracks(TrackSort::Title, 1000, 0)
        .unwrap()
}

#[test]
fn a_song_leaves_exactly_as_it_is_kept() {
    let l = lib();
    let song = add(&l, "Artist - One.wav", &wav(1));
    let out = l.root.join("backup");

    let first = export_file(&l.paths, &song, &out).unwrap();
    assert_eq!(first.file_name().unwrap(), "Artist - One.wav");
    assert_eq!(std::fs::read(&first).unwrap(), stored(&l, &song));
    assert_eq!(std::fs::read(&first).unwrap(), wav(1), "the original, too");

    // Exporting again never replaces the first file.
    let second = export_file(&l.paths, &song, &out).unwrap();
    assert_eq!(second.file_name().unwrap(), "Artist - One (2).wav");
    assert!(first.exists() && second.exists());
    // Nothing half-written is left behind.
    let names: Vec<_> = std::fs::read_dir(&out)
        .unwrap()
        .map(|e| e.unwrap().file_name().to_string_lossy().into_owned())
        .collect();
    assert!(names.iter().all(|n| !n.ends_with(".part")), "{names:?}");
}

#[test]
fn a_song_that_has_gone_missing_is_an_error_not_a_crash() {
    let l = lib();
    let song = add(&l, "Artist - Gone.wav", &wav(2));
    std::fs::remove_file(l.paths.absolute(&song.rel_path)).unwrap();
    let out = l.root.join("backup");
    assert!(export_file(&l.paths, &song, &out).is_err());
    assert!(!out.exists() || std::fs::read_dir(&out).unwrap().next().is_none());
}

#[test]
fn an_exported_opus_song_keeps_its_names_when_it_comes_back() {
    let a = lib();
    let song = add(&a, "Mira Solène - Paper Lanterns.caf", &caf(7));
    assert_eq!(song.codec, "opus");
    // Give it names the file name does not carry.
    a.library
        .lock()
        .unwrap()
        .update_track_meta(
            &song.id,
            &cadence_model::TrackMeta {
                title: "Paper Lanterns".into(),
                artist: "Mira Solène".into(),
                album: Some("Harbour Lights".into()),
                album_artist: None,
                year: Some(2023),
                track_no: Some(4),
            },
        )
        .unwrap();
    let song = a.library.lock().unwrap().track(&song.id).unwrap().unwrap();

    let out = a.root.join("backup");
    let exported = export_file(&a.paths, &song, &out).unwrap();
    let bytes = std::fs::read(&exported).unwrap();
    let original = stored(&a, &song);
    assert_eq!(&bytes[..original.len()], &original[..], "audio untouched");
    assert!(bytes.len() > original.len(), "names were added after it");

    // Another library, and a file name that says nothing.
    let renamed = out.join("zzz.caf");
    std::fs::rename(&exported, &renamed).unwrap();
    let b = lib();
    let restored = match import_file(&b.library, &b.paths, &renamed).unwrap() {
        ImportOutcome::Added(t) => *t,
        other => panic!("not restored: {other:?}"),
    };
    assert_eq!(restored.title, "Paper Lanterns");
    assert_eq!(restored.artist, "Mira Solène");
    assert_eq!(restored.album.as_deref(), Some("Harbour Lights"));
    assert_eq!(restored.year, Some(2023));
    assert_eq!(restored.track_no, Some(4));
    assert_eq!(restored.codec, "opus");
    assert_eq!(
        restored.duration_ms, song.duration_ms,
        "same length as before"
    );
    assert_eq!(
        restored.duration_ms, 994,
        "one second less the 312 frames of warm-up"
    );
}

#[test]
fn a_zip_holds_every_song_in_artist_and_album_folders() {
    let l = lib();
    let one = add(&l, "Artist - One.wav", &wav(1));
    let two = add(&l, "Artist - Two.wav", &wav(2));
    let twin = add(&l, "Artist - Two (again).wav", &wav(3));
    let opus = add(&l, "Mira - Opus.caf", &caf(9));
    let gone = add(&l, "Artist - Gone.wav", &wav(4));
    std::fs::remove_file(l.paths.absolute(&gone.rel_path)).unwrap();
    {
        // Two songs with the same name, as a backup might meet.
        let lib = l.library.lock().unwrap();
        lib.update_track_meta(
            &twin.id,
            &cadence_model::TrackMeta {
                title: "Two".into(),
                artist: "Artist".into(),
                album: None,
                album_artist: None,
                year: None,
                track_no: None,
            },
        )
        .unwrap();
    }
    let twin = l.library.lock().unwrap().track(&twin.id).unwrap().unwrap();

    let dest = l.root.join("Backup.zip");
    let mut zip = ZipExport::create(&dest).unwrap();
    for song in [&one, &two, &twin, &opus] {
        zip.add(&l.paths, song).unwrap();
    }
    assert!(
        zip.add(&l.paths, &gone).is_err(),
        "a missing song is skipped"
    );
    assert_eq!(zip.count(), 4);
    assert!(!dest.exists(), "not there until it is finished");
    assert_eq!(zip.finish().unwrap(), dest);

    let mut archive = zip::ZipArchive::new(std::fs::File::open(&dest).unwrap()).unwrap();
    let mut names: Vec<String> = archive.file_names().map(String::from).collect();
    names.sort();
    assert_eq!(
        names,
        [
            "Cadence Music/Artist/One.wav",
            "Cadence Music/Artist/Two (2).wav",
            "Cadence Music/Artist/Two.wav",
            "Cadence Music/Mira/Opus.caf",
        ]
    );
    let mut read = |name: &str| {
        let mut bytes = Vec::new();
        archive
            .by_name(name)
            .unwrap()
            .read_to_end(&mut bytes)
            .unwrap();
        bytes
    };
    assert_eq!(read("Cadence Music/Artist/One.wav"), wav(1));
    assert_eq!(read("Cadence Music/Artist/Two.wav"), wav(2));
    assert_eq!(read("Cadence Music/Artist/Two (2).wav"), wav(3));
    let opus_bytes = read("Cadence Music/Mira/Opus.caf");
    let kept = stored(&l, &opus);
    assert_eq!(&opus_bytes[..kept.len()], &kept[..]);
    assert!(opus_bytes.len() > kept.len());

    // No scraps beside the finished file.
    let scraps: Vec<_> = std::fs::read_dir(&l.root)
        .unwrap()
        .filter_map(|e| e.ok())
        .filter(|e| e.file_name().to_string_lossy().ends_with(".part"))
        .collect();
    assert!(scraps.is_empty());
}

#[test]
fn a_zip_that_is_stopped_leaves_nothing_behind() {
    let l = lib();
    let song = add(&l, "Artist - One.wav", &wav(1));
    let dest = l.root.join("Stopped.zip");
    {
        let mut zip = ZipExport::create(&dest).unwrap();
        zip.add(&l.paths, &song).unwrap();
        // Dropped without finishing.
    }
    assert!(!dest.exists());
    assert!(!Path::new(&l.root).join(".Stopped.zip.part").exists());
}

#[test]
fn a_backup_can_be_unpacked_and_imported_again() {
    let a = lib();
    add(&a, "Artist - One.wav", &wav(1));
    add(&a, "Mira - Opus.caf", &caf(5));
    let dest = a.root.join("Backup.zip");
    let mut zip = ZipExport::create(&dest).unwrap();
    for song in tracks(&a) {
        zip.add(&a.paths, &song).unwrap();
    }
    zip.finish().unwrap();

    let unpacked = a.root.join("unpacked");
    zip::ZipArchive::new(std::fs::File::open(&dest).unwrap())
        .unwrap()
        .extract(&unpacked)
        .unwrap();

    let b = lib();
    let found = cadence_ingest::scan_for_music(&[unpacked]);
    assert_eq!(found.files.len(), 2);
    for file in &found.files {
        assert!(matches!(
            import_file(&b.library, &b.paths, file).unwrap(),
            ImportOutcome::Added(_)
        ));
    }
    let restored = tracks(&b);
    assert_eq!(restored.len(), 2);
    assert_eq!(
        restored
            .iter()
            .map(|t| t.codec.as_str())
            .collect::<Vec<_>>()
            .len(),
        2
    );
}
