//! Driver for the `yt-dlp` command-line tool.
//!
//! Everything that depends on yt-dlp's interface lives here: the arguments
//! we pass, the progress lines we ask for, and the JSON we read back. Only
//! audio is ever requested.

use crate::{Downloaded, FetchError, Fetcher, PlaylistInfo, PlaylistItem, Progress};
use cadence_meta::RawMeta;
use serde::Deserialize;
use std::ffi::OsString;
use std::io::{BufRead, BufReader, Read};
use std::path::{Path, PathBuf};
use std::process::{Command, Stdio};

const PROGRESS_TAG: &str = "CADENCE_PROGRESS";

/// Best available audio stream: Opus first (YouTube's highest-quality
/// codec), then AAC, then whatever audio exists. Never a video format.
pub const AUDIO_FORMAT: &str = "bestaudio[acodec=opus]/bestaudio[acodec^=mp4a]/bestaudio";

#[derive(Debug, Clone)]
pub struct YtDlp {
    /// Path or name of the yt-dlp executable.
    pub program: PathBuf,
    /// JavaScript runtime yt-dlp should use for YouTube, as `name` or
    /// `name:/path/to/binary` (for example `deno:/opt/deno`).
    pub js_runtime: Option<String>,
    /// Browser to borrow a signed-in session from (`safari`, `chrome`, …).
    /// Needed only for members-only content or Premium bitrates.
    pub cookies_from_browser: Option<String>,
    /// Extra arguments appended to every invocation.
    pub extra_args: Vec<String>,
}

impl Default for YtDlp {
    fn default() -> Self {
        YtDlp {
            program: "yt-dlp".into(),
            js_runtime: None,
            cookies_from_browser: None,
            extra_args: Vec::new(),
        }
    }
}

impl YtDlp {
    pub fn new(program: impl Into<PathBuf>) -> Self {
        YtDlp {
            program: program.into(),
            ..Default::default()
        }
    }

    fn common_args(&self) -> Vec<OsString> {
        let mut args: Vec<OsString> = vec![
            "--ignore-config".into(),
            "--no-warnings".into(),
            "--no-colors".into(),
        ];
        if let Some(rt) = &self.js_runtime {
            args.push("--js-runtimes".into());
            args.push(rt.into());
        }
        if let Some(browser) = &self.cookies_from_browser {
            args.push("--cookies-from-browser".into());
            args.push(browser.into());
        }
        args.extend(self.extra_args.iter().map(OsString::from));
        args
    }

    /// Arguments for listing a playlist without touching any media.
    pub fn playlist_args(&self, playlist_id: &str) -> Vec<OsString> {
        let mut args = self.common_args();
        args.extend([
            "--flat-playlist".into(),
            "--dump-single-json".into(),
            "--".into(),
        ]);
        args.push(format!("https://www.youtube.com/playlist?list={playlist_id}").into());
        args
    }

    /// Arguments for downloading one video's audio stream into `dest_dir`.
    pub fn download_args(&self, video_id: &str, dest_dir: &Path) -> Vec<OsString> {
        let mut args = self.common_args();
        args.extend([
            "--no-playlist".into(),
            "--format".into(),
            AUDIO_FORMAT.into(),
            "--paths".into(),
            dest_dir.as_os_str().to_owned(),
            "--output".into(),
            "%(id)s.%(ext)s".into(),
            "--write-info-json".into(),
            // The video's picture becomes the song's artwork. It is saved as
            // published (WebP or JPEG): converting it would need ffmpeg.
            "--write-thumbnail".into(),
            "--no-write-playlist-metafiles".into(),
            "--no-part".into(),
            "--no-mtime".into(),
            "--newline".into(),
            "--progress".into(),
            "--progress-template".into(),
            format!(
                "download:{PROGRESS_TAG} %(progress.downloaded_bytes)s %(progress.total_bytes)s %(progress.total_bytes_estimate)s"
            )
            .into(),
            "--print".into(),
            "after_move:CADENCE_FILE %(filepath)s".into(),
            "--".into(),
        ]);
        args.push(format!("https://www.youtube.com/watch?v={video_id}").into());
        args
    }

    /// Arguments for saving only a video's picture into `dest_dir`.
    pub fn thumbnail_args(&self, video_id: &str, dest_dir: &Path) -> Vec<OsString> {
        let mut args = self.common_args();
        args.extend([
            "--no-playlist".into(),
            "--skip-download".into(),
            "--write-thumbnail".into(),
            "--paths".into(),
            dest_dir.as_os_str().to_owned(),
            "--output".into(),
            "%(id)s.%(ext)s".into(),
            "--".into(),
        ]);
        args.push(format!("https://www.youtube.com/watch?v={video_id}").into());
        args
    }

    fn command(&self, args: Vec<OsString>) -> Command {
        let mut cmd = Command::new(&self.program);
        cmd.args(args)
            .stdin(Stdio::null())
            .stdout(Stdio::piped())
            .stderr(Stdio::piped());
        cmd
    }

    /// The installed yt-dlp version, or an error if it cannot be run.
    pub fn version(&self) -> Result<String, FetchError> {
        let out = self
            .command(vec!["--version".into()])
            .output()
            .map_err(|e| FetchError::ToolMissing(format!("{}: {e}", self.program.display())))?;
        if !out.status.success() {
            return Err(classify(&String::from_utf8_lossy(&out.stderr)));
        }
        Ok(String::from_utf8_lossy(&out.stdout).trim().to_string())
    }
}

impl Fetcher for YtDlp {
    fn playlist(&self, playlist_id: &str) -> Result<PlaylistInfo, FetchError> {
        let out = self
            .command(self.playlist_args(playlist_id))
            .output()
            .map_err(|e| FetchError::ToolMissing(format!("{}: {e}", self.program.display())))?;
        if !out.status.success() {
            return Err(classify(&String::from_utf8_lossy(&out.stderr)));
        }
        parse_playlist(&out.stdout)
    }

    fn download_audio(
        &self,
        video_id: &str,
        dest_dir: &Path,
        on_progress: &mut dyn FnMut(Progress),
    ) -> Result<Downloaded, FetchError> {
        let mut child = self
            .command(self.download_args(video_id, dest_dir))
            .spawn()
            .map_err(|e| FetchError::ToolMissing(format!("{}: {e}", self.program.display())))?;

        // Drain stderr on its own thread so a chatty failure cannot block us.
        let mut stderr = child.stderr.take().expect("stderr is piped");
        let stderr_reader = std::thread::spawn(move || {
            let mut buf = String::new();
            let _ = stderr.read_to_string(&mut buf);
            buf
        });

        let mut file_path: Option<PathBuf> = None;
        let stdout = BufReader::new(child.stdout.take().expect("stdout is piped"));
        for line in stdout.lines() {
            let Ok(line) = line else { break };
            if let Some(p) = parse_progress(&line) {
                on_progress(p);
            } else if let Some(path) = line.strip_prefix("CADENCE_FILE ") {
                file_path = Some(PathBuf::from(path.trim()));
            }
        }

        let status = child.wait().map_err(|e| FetchError::Other(e.to_string()))?;
        let stderr_text = stderr_reader.join().unwrap_or_default();
        if !status.success() {
            return Err(classify(&stderr_text));
        }
        let file_path = file_path
            .filter(|p| p.is_file())
            .ok_or_else(|| FetchError::Other("yt-dlp finished without producing a file".into()))?;

        let info_path = dest_dir.join(format!("{video_id}.info.json"));
        let info_bytes = std::fs::read(&info_path).map_err(|e| {
            FetchError::Other(format!("missing info file {}: {e}", info_path.display()))
        })?;
        let info = parse_video_info(&info_bytes)?;
        let _ = std::fs::remove_file(&info_path);

        let file_bytes = std::fs::metadata(&file_path)
            .map(|m| m.len() as i64)
            .unwrap_or(0);
        let mut downloaded = info.into_downloaded(file_path, file_bytes);
        downloaded.thumbnail_path = find_picture(dest_dir, video_id);
        Ok(downloaded)
    }

    fn fetch_thumbnail(
        &self,
        video_id: &str,
        dest_dir: &Path,
    ) -> Result<Option<PathBuf>, FetchError> {
        let out = self
            .command(self.thumbnail_args(video_id, dest_dir))
            .output()
            .map_err(|e| FetchError::ToolMissing(format!("{}: {e}", self.program.display())))?;
        if !out.status.success() {
            return Err(classify(&String::from_utf8_lossy(&out.stderr)));
        }
        Ok(find_picture(dest_dir, video_id))
    }
}

/// The picture yt-dlp saved for `video_id`, if any.
fn find_picture(dir: &Path, video_id: &str) -> Option<PathBuf> {
    ["webp", "jpg", "jpeg", "png"]
        .iter()
        .map(|ext| dir.join(format!("{video_id}.{ext}")))
        .find(|p| p.is_file())
}

/// Parse one of our progress lines. Fields that yt-dlp does not know yet are
/// printed as `NA`.
pub fn parse_progress(line: &str) -> Option<Progress> {
    let rest = line.trim().strip_prefix(PROGRESS_TAG)?;
    let mut parts = rest.split_whitespace();
    let num = |s: Option<&str>| s.and_then(|v| v.parse::<f64>().ok()).map(|v| v as i64);
    let bytes_done = num(parts.next())?;
    let total = num(parts.next());
    let estimate = num(parts.next());
    Some(Progress {
        bytes_done,
        bytes_total: total.or(estimate),
    })
}

/// Sort a yt-dlp failure into "try again later" or "will never work".
pub fn classify(stderr: &str) -> FetchError {
    let message = stderr
        .lines()
        .rev()
        .find(|l| l.contains("ERROR"))
        .or_else(|| stderr.lines().rev().find(|l| !l.trim().is_empty()))
        .unwrap_or("yt-dlp failed without an error message")
        .trim()
        .trim_start_matches("ERROR:")
        .trim()
        .to_string();
    let lower = message.to_lowercase();
    const PERMANENT: &[&str] = &[
        "video unavailable",
        "private video",
        "has been removed",
        "account associated with this video has been terminated",
        "is not available in your country",
        "members-only",
        "join this channel",
        "confirm your age",
        "does not exist",
        "copyright",
        "is not a valid url",
        "unsupported url",
    ];
    if PERMANENT.iter().any(|p| lower.contains(p)) {
        FetchError::Unavailable(message)
    } else {
        FetchError::Temporary(message)
    }
}

#[derive(Debug, Deserialize)]
struct RawPlaylist {
    id: Option<String>,
    title: Option<String>,
    #[serde(default)]
    entries: Vec<Option<RawEntry>>,
}

#[derive(Debug, Deserialize)]
struct RawEntry {
    id: Option<String>,
    title: Option<String>,
    duration: Option<f64>,
}

pub fn parse_playlist(json: &[u8]) -> Result<PlaylistInfo, FetchError> {
    let raw: RawPlaylist = serde_json::from_slice(json)
        .map_err(|e| FetchError::Other(format!("unreadable playlist data: {e}")))?;
    let items = raw
        .entries
        .into_iter()
        .flatten()
        .filter_map(|e| {
            let id = e.id?;
            let title = e.title.unwrap_or_default();
            // Placeholders for entries that can no longer be played.
            if matches!(
                title.as_str(),
                "[Private video]" | "[Deleted video]" | "[Unavailable video]"
            ) {
                return None;
            }
            Some(PlaylistItem {
                video_id: id,
                title,
                duration_ms: e.duration.map(|d| (d * 1000.0) as i64),
            })
        })
        .collect();
    Ok(PlaylistInfo {
        id: raw.id.unwrap_or_default(),
        title: raw
            .title
            .filter(|t| !t.trim().is_empty())
            .unwrap_or_else(|| "Playlist".into()),
        items,
    })
}

#[derive(Debug, Deserialize)]
struct RawVideo {
    id: String,
    title: Option<String>,
    channel: Option<String>,
    uploader: Option<String>,
    artist: Option<String>,
    #[serde(default)]
    artists: Vec<String>,
    track: Option<String>,
    album: Option<String>,
    release_year: Option<i32>,
    duration: Option<f64>,
    acodec: Option<String>,
    abr: Option<f64>,
    asr: Option<f64>,
    thumbnail: Option<String>,
}

impl RawVideo {
    fn into_downloaded(self, file_path: PathBuf, file_bytes: i64) -> Downloaded {
        let artist = self
            .artist
            .or_else(|| (!self.artists.is_empty()).then(|| self.artists.join(", ")));
        Downloaded {
            video_id: self.id,
            file_path,
            file_bytes,
            duration_ms: self.duration.map(|d| (d * 1000.0) as i64).unwrap_or(0),
            codec: normalise_codec(self.acodec.as_deref()),
            bitrate_kbps: self.abr.map(|v| v.round() as i32).filter(|v| *v > 0),
            sample_rate_hz: self.asr.map(|v| v as i32).filter(|v| *v > 0),
            thumbnail_url: self.thumbnail,
            thumbnail_path: None,
            meta: RawMeta {
                title: self.title.unwrap_or_default(),
                channel: self.channel.or(self.uploader),
                artist,
                track: self.track,
                album: self.album,
                year: self.release_year,
            },
        }
    }
}

fn parse_video_info(json: &[u8]) -> Result<RawVideo, FetchError> {
    serde_json::from_slice(json)
        .map_err(|e| FetchError::Other(format!("unreadable video data: {e}")))
}

fn normalise_codec(acodec: Option<&str>) -> String {
    match acodec.unwrap_or("").to_ascii_lowercase().as_str() {
        "opus" => "opus".into(),
        c if c.starts_with("mp4a") || c == "aac" => "aac".into(),
        "" | "none" => "unknown".into(),
        other => other.to_string(),
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn progress_lines() {
        assert_eq!(
            parse_progress("CADENCE_PROGRESS 1024 4096 NA"),
            Some(Progress {
                bytes_done: 1024,
                bytes_total: Some(4096)
            })
        );
        assert_eq!(
            parse_progress("CADENCE_PROGRESS 1024 NA 5000.0"),
            Some(Progress {
                bytes_done: 1024,
                bytes_total: Some(5000)
            })
        );
        assert_eq!(
            parse_progress("  CADENCE_PROGRESS 10 NA NA"),
            Some(Progress {
                bytes_done: 10,
                bytes_total: None
            })
        );
        assert_eq!(parse_progress("CADENCE_PROGRESS NA NA NA"), None);
        assert_eq!(parse_progress("[download] 10% of 4MiB"), None);
    }

    #[test]
    fn download_args_request_audio_only() {
        let yt = YtDlp {
            js_runtime: Some("deno:/opt/deno".into()),
            cookies_from_browser: Some("safari".into()),
            ..Default::default()
        };
        let args: Vec<String> = yt
            .download_args("dQw4w9WgXcQ", Path::new("/tmp/job"))
            .into_iter()
            .map(|a| a.into_string().unwrap())
            .collect();
        let after = |flag: &str| args[args.iter().position(|a| a == flag).unwrap() + 1].clone();
        assert_eq!(after("--format"), AUDIO_FORMAT);
        assert!(!AUDIO_FORMAT.contains("video"));
        assert_eq!(after("--js-runtimes"), "deno:/opt/deno");
        assert_eq!(after("--cookies-from-browser"), "safari");
        assert_eq!(after("--paths"), "/tmp/job");
        assert!(args.contains(&"--no-playlist".to_string()));
        assert!(args.contains(&"--ignore-config".to_string()));
        // The URL is last and follows `--`, so an id can never be read as a flag.
        assert_eq!(args[args.len() - 2], "--");
        assert_eq!(
            args.last().unwrap(),
            "https://www.youtube.com/watch?v=dQw4w9WgXcQ"
        );
    }

    #[test]
    fn playlist_json() {
        let json = br#"{
            "_type": "playlist", "id": "PL1", "title": "Road Trip",
            "entries": [
                {"id": "aaaaaaaaaaa", "title": "One", "duration": 201.5},
                {"id": "bbbbbbbbbbb", "title": "[Private video]", "duration": null},
                null,
                {"id": "ccccccccccc", "title": "Three"}
            ]
        }"#;
        let p = parse_playlist(json).unwrap();
        assert_eq!(p.id, "PL1");
        assert_eq!(p.title, "Road Trip");
        assert_eq!(p.items.len(), 2);
        assert_eq!(p.items[0].duration_ms, Some(201_500));
        assert_eq!(p.items[1].video_id, "ccccccccccc");
        assert!(parse_playlist(b"not json").is_err());
    }

    #[test]
    fn video_json() {
        let json = br#"{
            "id": "aaaaaaaaaaa", "title": "The Lanterns - North Road (Official Video)",
            "channel": "The Lanterns", "uploader": "Lanterns Uploads",
            "artists": ["The Lanterns", "Ada Vale"], "track": "North Road",
            "album": "Map of Hours", "release_year": 2019, "duration": 245,
            "acodec": "opus", "abr": 129.478, "asr": 48000,
            "thumbnail": "https://img.example/a.jpg", "unknown_field": {"x": 1}
        }"#;
        let d = parse_video_info(json)
            .unwrap()
            .into_downloaded("/tmp/a.webm".into(), 42);
        assert_eq!(d.codec, "opus");
        assert_eq!(d.bitrate_kbps, Some(129));
        assert_eq!(d.sample_rate_hz, Some(48_000));
        assert_eq!(d.duration_ms, 245_000);
        assert_eq!(d.meta.artist.as_deref(), Some("The Lanterns, Ada Vale"));
        assert_eq!(d.meta.channel.as_deref(), Some("The Lanterns"));
        assert_eq!(normalise_codec(Some("mp4a.40.2")), "aac");
        assert_eq!(normalise_codec(None), "unknown");
    }

    #[test]
    fn failures_are_classified() {
        assert!(matches!(
            classify("WARNING: x\nERROR: [youtube] abc: Video unavailable. This video is private"),
            FetchError::Unavailable(_)
        ));
        assert!(matches!(
            classify("ERROR: [youtube] abc: Sign in to confirm your age"),
            FetchError::Unavailable(_)
        ));
        assert!(matches!(
            classify("ERROR: unable to download video data: HTTP Error 503"),
            FetchError::Temporary(_)
        ));
        match classify("ERROR: [youtube] abc: Read timed out") {
            FetchError::Temporary(m) => assert_eq!(m, "[youtube] abc: Read timed out"),
            other => panic!("{other:?}"),
        }
        assert!(matches!(classify(""), FetchError::Temporary(_)));
    }
}
