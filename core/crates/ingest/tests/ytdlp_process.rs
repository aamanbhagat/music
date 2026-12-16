//! Runs the real `YtDlp` driver against a stand-in script that behaves like
//! the yt-dlp command line: it checks the arguments it is given, prints
//! progress lines, and writes an audio file plus an info file.

#![cfg(unix)]

use cadence_ingest::{FetchError, Fetcher, Progress, YtDlp};
use std::os::unix::fs::PermissionsExt;
use std::path::PathBuf;
use std::sync::OnceLock;

const SCRIPT: &str = r#"#!/bin/sh
# Stand-in for yt-dlp used by tests.
dest=""; fmt=""; url=""; mode="download"
while [ $# -gt 0 ]; do
  case "$1" in
    --version) echo "2099.01.01"; exit 0 ;;
    --paths) dest="$2"; shift ;;
    --format) fmt="$2"; shift ;;
    --flat-playlist) mode="playlist" ;;
    --) url="$2"; shift ;;
  esac
  shift
done
id="${url##*=}"
if [ "$mode" = "playlist" ]; then
  if [ "$id" = "PLmissing" ]; then
    echo "ERROR: [youtube:tab] PLmissing: The playlist does not exist." >&2; exit 1
  fi
  printf '{"_type":"playlist","id":"%s","title":"Fake List","entries":[{"id":"aaaaaaaaaaa","title":"One","duration":10},{"id":"bbbbbbbbbbb","title":"Two","duration":20}]}\n' "$id"
  exit 0
fi
case "$fmt" in bestaudio*) ;; *) echo "ERROR: refused non-audio format $fmt" >&2; exit 1 ;; esac
if [ "$id" = "zzzzzzzzzzz" ]; then
  echo "WARNING: something minor" >&2
  echo "ERROR: [youtube] zzzzzzzzzzz: Video unavailable. This video is private" >&2
  exit 1
fi
if [ "$id" = "ttttttttttt" ]; then
  echo "ERROR: unable to download video data: HTTP Error 503: Service Unavailable" >&2
  exit 1
fi
echo "[youtube] $id: Downloading webpage"
echo "CADENCE_PROGRESS 1000 NA 4000.0"
echo "CADENCE_PROGRESS 4000 4000 NA"
printf 'opus-bytes-go-here' > "$dest/$id.webm"
printf '{"id":"%s","title":"The Lanterns - North Road (Official Video)","channel":"LanternsVEVO","duration":123.4,"acodec":"opus","abr":131.2,"asr":48000}' "$id" > "$dest/$id.info.json"
echo "CADENCE_FILE $dest/$id.webm"
"#;

/// The stand-in is written once and shared: creating an executable while
/// another test thread is spawning a process fails with "text file busy".
fn fake_ytdlp() -> YtDlp {
    static SCRIPT_PATH: OnceLock<(tempfile::TempDir, PathBuf)> = OnceLock::new();
    let (_, path) = SCRIPT_PATH.get_or_init(|| {
        let dir = tempfile::tempdir().unwrap();
        let path = dir.path().join("fake-yt-dlp");
        std::fs::write(&path, SCRIPT).unwrap();
        std::fs::set_permissions(&path, std::fs::Permissions::from_mode(0o755)).unwrap();
        (dir, path)
    });
    YtDlp::new(path)
}

#[test]
fn downloads_audio_and_reads_metadata() {
    let dir = tempfile::tempdir().unwrap();
    let yt = fake_ytdlp();
    assert_eq!(yt.version().unwrap(), "2099.01.01");

    let dest = dir.path().join("work");
    std::fs::create_dir_all(&dest).unwrap();
    let mut progress = Vec::new();
    let d = yt
        .download_audio("aaaaaaaaaaa", &dest, &mut |p| progress.push(p))
        .unwrap();

    assert_eq!(
        progress,
        [
            Progress {
                bytes_done: 1000,
                bytes_total: Some(4000)
            },
            Progress {
                bytes_done: 4000,
                bytes_total: Some(4000)
            }
        ]
    );
    assert_eq!(d.file_path, dest.join("aaaaaaaaaaa.webm"));
    assert_eq!(d.file_bytes, 18);
    assert_eq!(d.duration_ms, 123_400);
    assert_eq!(d.codec, "opus");
    assert_eq!(d.bitrate_kbps, Some(131));
    assert_eq!(d.meta.channel.as_deref(), Some("LanternsVEVO"));
    assert!(
        !dest.join("aaaaaaaaaaa.info.json").exists(),
        "info file is consumed"
    );
}

#[test]
fn reports_failures_with_the_right_kind() {
    let dir = tempfile::tempdir().unwrap();
    let yt = fake_ytdlp();
    let dest = dir.path().join("work");
    std::fs::create_dir_all(&dest).unwrap();

    let err = yt
        .download_audio("zzzzzzzzzzz", &dest, &mut |_| {})
        .unwrap_err();
    assert!(
        matches!(&err, FetchError::Unavailable(m) if m.contains("private")),
        "{err:?}"
    );
    let err = yt
        .download_audio("ttttttttttt", &dest, &mut |_| {})
        .unwrap_err();
    assert!(
        matches!(&err, FetchError::Temporary(m) if m.contains("503")),
        "{err:?}"
    );

    let missing = YtDlp::new(dir.path().join("no-such-program"));
    assert!(matches!(missing.version(), Err(FetchError::ToolMissing(_))));
    assert!(matches!(
        missing.playlist("PLx"),
        Err(FetchError::ToolMissing(_))
    ));
}

#[test]
fn lists_playlists() {
    let yt = fake_ytdlp();
    let p = yt.playlist("PLfake").unwrap();
    assert_eq!(p.title, "Fake List");
    assert_eq!(p.items.len(), 2);
    assert_eq!(p.items[1].duration_ms, Some(20_000));
    assert!(matches!(
        yt.playlist("PLmissing"),
        Err(FetchError::Unavailable(_))
    ));
}
