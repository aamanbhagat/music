//! Shared data types for the Cadence core.
//!
//! These are plain values: no I/O happens here. The database, ingest and
//! (later) sync and FFI crates all speak in these types.

use serde::{Deserialize, Serialize};
use std::time::{SystemTime, UNIX_EPOCH};

/// Milliseconds since the Unix epoch.
pub type UnixMillis = i64;

/// Current wall-clock time in milliseconds since the Unix epoch.
pub fn now_ms() -> UnixMillis {
    SystemTime::now()
        .duration_since(UNIX_EPOCH)
        .map(|d| d.as_millis() as i64)
        .unwrap_or(0)
}

/// A new, time-sortable unique identifier (ULID, lowercase).
pub fn new_id() -> String {
    ulid::Ulid::new().to_string().to_lowercase()
}

/// Where a piece of music came from.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash, Serialize, Deserialize)]
#[serde(rename_all = "lowercase")]
pub enum Provider {
    YouTube,
    /// A file the user imported themselves.
    Local,
}

impl Provider {
    pub fn as_str(self) -> &'static str {
        match self {
            Provider::YouTube => "youtube",
            Provider::Local => "local",
        }
    }

    pub fn parse(s: &str) -> Option<Self> {
        match s {
            "youtube" => Some(Provider::YouTube),
            "local" => Some(Provider::Local),
            _ => None,
        }
    }
}

/// The external identity of a track or playlist. `(provider, provider_id)` is
/// unique, which is what stops a song being downloaded twice.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct Source {
    pub provider: Provider,
    pub provider_id: String,
    pub url: String,
}

impl Source {
    pub fn youtube_video(id: &str) -> Self {
        Source {
            provider: Provider::YouTube,
            provider_id: id.to_string(),
            url: format!("https://www.youtube.com/watch?v={id}"),
        }
    }

    pub fn youtube_playlist(id: &str) -> Self {
        Source {
            provider: Provider::YouTube,
            provider_id: id.to_string(),
            url: format!("https://www.youtube.com/playlist?list={id}"),
        }
    }
}

#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
pub struct Track {
    pub id: String,
    pub title: String,
    pub artist: String,
    pub album: Option<String>,
    pub album_artist: Option<String>,
    pub year: Option<i32>,
    pub track_no: Option<i32>,
    pub duration_ms: i64,
    /// Audio codec as stored on disk, e.g. `opus`, `aac`, `flac`.
    pub codec: String,
    pub bitrate_kbps: Option<i32>,
    pub sample_rate_hz: Option<i32>,
    /// Path of the audio file relative to the library root.
    pub rel_path: String,
    pub file_bytes: i64,
    /// Path of the artwork file relative to the library root.
    pub art_rel_path: Option<String>,
    pub favourite: bool,
    pub play_count: i64,
    pub last_played_at: Option<UnixMillis>,
    pub added_at: UnixMillis,
    pub source: Option<Source>,
    /// Set once the user edits metadata by hand; automatic cleanup then
    /// leaves the track alone.
    pub meta_locked: bool,
    /// Integrated loudness (EBU R128) in LUFS, once measured. Used to play
    /// every song at a similar level.
    #[serde(default)]
    pub loudness_lufs: Option<f64>,
    /// The loudest sample, where 1.0 is full scale.
    #[serde(default)]
    pub peak: Option<f64>,
    /// When lyrics were last looked up for this song (found or not).
    #[serde(default)]
    pub lyrics_at: Option<UnixMillis>,
}

/// Lyrics for a song, as stored. `synced` is LRC text with timestamps.
#[derive(Debug, Clone, Default, PartialEq, Serialize, Deserialize)]
pub struct Lyrics {
    pub synced: Option<String>,
    pub plain: Option<String>,
    /// The song has no words.
    pub instrumental: bool,
    /// Where they came from, e.g. `lrclib`.
    pub source: Option<String>,
    pub updated_at: UnixMillis,
}

impl Lyrics {
    /// Nothing was found: remembered so the lookup is not repeated.
    pub fn is_empty(&self) -> bool {
        !self.instrumental
            && self.synced.as_deref().is_none_or(str::is_empty)
            && self.plain.as_deref().is_none_or(str::is_empty)
    }
}

/// User-editable metadata fields of a track.
#[derive(Debug, Clone, Default, PartialEq, Serialize, Deserialize)]
pub struct TrackMeta {
    pub title: String,
    pub artist: String,
    pub album: Option<String>,
    pub album_artist: Option<String>,
    pub year: Option<i32>,
    pub track_no: Option<i32>,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
pub enum TrackSort {
    Title,
    Artist,
    Album,
    RecentlyAdded,
    RecentlyPlayed,
    MostPlayed,
}

#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
pub struct AlbumSummary {
    pub album: String,
    pub artist: String,
    pub year: Option<i32>,
    pub track_count: i64,
    pub art_rel_path: Option<String>,
}

#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
pub struct ArtistSummary {
    pub artist: String,
    pub track_count: i64,
    pub album_count: i64,
}

#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
pub struct Playlist {
    pub id: String,
    pub name: String,
    pub created_at: UnixMillis,
    pub updated_at: UnixMillis,
    pub source: Option<Source>,
    /// A followed playlist is re-checked for new songs automatically.
    pub followed: bool,
    /// Tracks that are downloaded and playable.
    pub track_count: i64,
    /// Entries still waiting to be downloaded.
    pub pending_count: i64,
}

/// One slot of a playlist: either a track in the library or a song that is
/// known but not downloaded yet.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub enum PlaylistEntry {
    Track(String),
    Pending {
        provider: Provider,
        provider_id: String,
    },
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "lowercase")]
pub enum JobKind {
    Track,
    Playlist,
}

impl JobKind {
    pub fn as_str(self) -> &'static str {
        match self {
            JobKind::Track => "track",
            JobKind::Playlist => "playlist",
        }
    }

    pub fn parse(s: &str) -> Option<Self> {
        match s {
            "track" => Some(JobKind::Track),
            "playlist" => Some(JobKind::Playlist),
            _ => None,
        }
    }
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "lowercase")]
pub enum JobState {
    Queued,
    Running,
    Done,
    Failed,
}

impl JobState {
    pub fn as_str(self) -> &'static str {
        match self {
            JobState::Queued => "queued",
            JobState::Running => "running",
            JobState::Done => "done",
            JobState::Failed => "failed",
        }
    }

    pub fn parse(s: &str) -> Option<Self> {
        match s {
            "queued" => Some(JobState::Queued),
            "running" => Some(JobState::Running),
            "done" => Some(JobState::Done),
            "failed" => Some(JobState::Failed),
            _ => None,
        }
    }
}

/// A unit of download work.
#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
pub struct Job {
    pub id: String,
    pub kind: JobKind,
    pub provider: Provider,
    pub provider_id: String,
    pub url: String,
    pub title: Option<String>,
    pub state: JobState,
    pub bytes_done: i64,
    pub bytes_total: Option<i64>,
    pub error: Option<String>,
    pub attempts: i64,
    pub created_at: UnixMillis,
    pub updated_at: UnixMillis,
    /// A queued job is not picked up before this time (retry backoff).
    pub next_attempt_at: UnixMillis,
}

#[derive(Debug, Clone, Default, PartialEq, Serialize, Deserialize)]
pub struct LibraryStats {
    pub track_count: i64,
    pub playlist_count: i64,
    pub total_bytes: i64,
    pub total_duration_ms: i64,
    pub total_plays: i64,
    pub total_ms_played: i64,
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn ids_are_unique_and_lowercase() {
        let a = new_id();
        let b = new_id();
        assert_ne!(a, b);
        assert_eq!(a.len(), 26);
        assert_eq!(a, a.to_lowercase());
    }

    #[test]
    fn enum_strings_round_trip() {
        for p in [Provider::YouTube, Provider::Local] {
            assert_eq!(Provider::parse(p.as_str()), Some(p));
        }
        for k in [JobKind::Track, JobKind::Playlist] {
            assert_eq!(JobKind::parse(k.as_str()), Some(k));
        }
        for s in [
            JobState::Queued,
            JobState::Running,
            JobState::Done,
            JobState::Failed,
        ] {
            assert_eq!(JobState::parse(s.as_str()), Some(s));
        }
    }
}
