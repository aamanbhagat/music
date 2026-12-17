//! Reads files made by ffmpeg in every format people are likely to have,
//! and checks what Cadence learns from each: the codec, the length, the
//! tags and any cover picture.
//!
//! Skipped when ffmpeg is not installed, unless `CADENCE_REQUIRE_FFMPEG=1`.

use cadence_media::{probe_audio, MediaError};
use std::path::{Path, PathBuf};
use std::process::Command;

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

/// Four seconds of tone, with tags, in the format `name`'s extension asks for.
fn make(dir: &Path, name: &str, codec: &[&str], cover: Option<&Path>) -> PathBuf {
    let path = dir.join(name);
    let mut args: Vec<String> = [
        "-v",
        "error",
        "-y",
        "-f",
        "lavfi",
        "-i",
        "sine=frequency=330:duration=4:sample_rate=44100",
    ]
    .map(String::from)
    .to_vec();
    if let Some(cover) = cover {
        args.extend(["-i".into(), cover.to_str().unwrap().into()]);
        args.extend([
            "-map".into(),
            "0:a".into(),
            "-map".into(),
            "1:v".into(),
            "-c:v".into(),
            "copy".into(),
        ]);
        args.extend(["-disposition:v".into(), "attached_pic".into()]);
    }
    args.extend(codec.iter().map(|s| s.to_string()));
    for tag in [
        "title=Harbour Lights",
        "artist=Mira Solène",
        "album=Salt and Neon",
        "album_artist=Mira S",
        "date=2021",
        "track=7",
    ] {
        args.extend(["-metadata".into(), tag.into()]);
    }
    args.push(path.to_str().unwrap().into());
    let out = Command::new("ffmpeg")
        .args(&args)
        .output()
        .expect("ffmpeg did not start");
    assert!(
        out.status.success(),
        "ffmpeg {args:?}: {}",
        String::from_utf8_lossy(&out.stderr)
    );
    path
}

fn cover(dir: &Path) -> PathBuf {
    let path = dir.join("cover.jpg");
    let out = Command::new("ffmpeg")
        .args([
            "-v",
            "error",
            "-y",
            "-f",
            "lavfi",
            "-i",
            "color=c=teal:s=64x64",
            "-frames:v",
            "1",
        ])
        .arg(&path)
        .output()
        .unwrap();
    assert!(out.status.success());
    path
}

fn check(path: &Path, codec: &str) {
    let info = probe_audio(path).unwrap_or_else(|e| panic!("{path:?}: {e}"));
    assert_eq!(info.codec, codec, "{path:?}");
    assert!(
        (3_900..=4_150).contains(&info.duration_ms),
        "{path:?}: {} ms",
        info.duration_ms
    );
    assert_eq!(info.sample_rate_hz, Some(44_100), "{path:?}");
    assert_eq!(info.title.as_deref(), Some("Harbour Lights"), "{path:?}");
    assert_eq!(info.artist.as_deref(), Some("Mira Solène"), "{path:?}");
    assert_eq!(info.album.as_deref(), Some("Salt and Neon"), "{path:?}");
    assert_eq!(info.year, Some(2021), "{path:?}");
    assert_eq!(info.track_no, Some(7), "{path:?}");
}

#[test]
fn reads_the_formats_people_have() {
    if !have_ffmpeg() {
        eprintln!("skipping: ffmpeg not installed");
        return;
    }
    let dir = tempfile::tempdir().unwrap();
    check(
        &make(
            dir.path(),
            "a.mp3",
            &["-c:a", "libmp3lame", "-b:a", "192k"],
            None,
        ),
        "mp3",
    );
    check(&make(dir.path(), "a.flac", &["-c:a", "flac"], None), "flac");
    check(
        &make(dir.path(), "a.m4a", &["-c:a", "aac", "-b:a", "128k"], None),
        "aac",
    );
    check(&make(dir.path(), "b.m4a", &["-c:a", "alac"], None), "alac");
    check(
        &make(dir.path(), "a.wav", &["-c:a", "pcm_s16le"], None),
        "wav",
    );
    // AIFF's own text chunks carry little more than a title.
    let aiff = probe_audio(&make(dir.path(), "a.aiff", &["-c:a", "pcm_s16be"], None)).unwrap();
    assert_eq!(aiff.codec, "aiff");
    assert!((3_900..=4_150).contains(&aiff.duration_ms));
    assert_eq!(aiff.title.as_deref(), Some("Harbour Lights"));
}

#[test]
fn finds_the_cover_inside_a_file() {
    if !have_ffmpeg() {
        eprintln!("skipping: ffmpeg not installed");
        return;
    }
    let dir = tempfile::tempdir().unwrap();
    let art = cover(dir.path());
    for (name, codec) in [
        ("c.mp3", vec!["-c:a", "libmp3lame", "-id3v2_version", "3"]),
        ("c.flac", vec!["-c:a", "flac"]),
        ("c.m4a", vec!["-c:a", "aac"]),
    ] {
        let path = make(dir.path(), name, &codec, Some(&art));
        let picture = probe_audio(&path)
            .unwrap()
            .picture
            .unwrap_or_else(|| panic!("{name}: no cover"));
        assert!(
            picture.starts_with(&[0xFF, 0xD8, 0xFF]),
            "{name}: not a JPEG"
        );
    }
}

#[test]
fn says_why_ogg_vorbis_is_refused() {
    if !have_ffmpeg() {
        eprintln!("skipping: ffmpeg not installed");
        return;
    }
    let dir = tempfile::tempdir().unwrap();
    let path = make(dir.path(), "v.ogg", &["-c:a", "libvorbis"], None);
    assert!(matches!(
        probe_audio(&path),
        Err(MediaError::Unsupported(_))
    ));
}
