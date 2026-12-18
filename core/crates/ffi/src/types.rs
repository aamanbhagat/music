//! Value types as the apps see them. These mirror `cadence_model`, flattened
//! where that makes the Swift side simpler.

use cadence_model as model;

#[derive(Debug, Clone, PartialEq, uniffi::Record)]
pub struct Track {
    pub id: String,
    pub title: String,
    pub artist: String,
    pub album: Option<String>,
    pub album_artist: Option<String>,
    pub year: Option<i32>,
    pub track_no: Option<i32>,
    pub duration_ms: i64,
    pub codec: String,
    pub bitrate_kbps: Option<i32>,
    pub sample_rate_hz: Option<i32>,
    pub rel_path: String,
    pub file_bytes: i64,
    pub art_rel_path: Option<String>,
    pub favourite: bool,
    pub play_count: i64,
    pub last_played_at: Option<i64>,
    pub added_at: i64,
    /// Link back to where the song came from, if it was downloaded.
    pub source_url: Option<String>,
    /// Integrated loudness in LUFS, once measured.
    pub loudness_lufs: Option<f64>,
    /// The loudest sample, 1.0 = full scale.
    pub peak: Option<f64>,
    /// When lyrics were last looked up (found or not).
    pub lyrics_at: Option<i64>,
    /// Where playback starts, if an intro was cut off.
    pub trim_start_ms: Option<i64>,
    /// Where playback stops, if an ending was cut off.
    pub trim_end_ms: Option<i64>,
}

impl From<model::Track> for Track {
    fn from(t: model::Track) -> Self {
        Track {
            id: t.id,
            title: t.title,
            artist: t.artist,
            album: t.album,
            album_artist: t.album_artist,
            year: t.year,
            track_no: t.track_no,
            duration_ms: t.duration_ms,
            codec: t.codec,
            bitrate_kbps: t.bitrate_kbps,
            sample_rate_hz: t.sample_rate_hz,
            rel_path: t.rel_path,
            file_bytes: t.file_bytes,
            art_rel_path: t.art_rel_path,
            favourite: t.favourite,
            play_count: t.play_count,
            last_played_at: t.last_played_at,
            added_at: t.added_at,
            source_url: t.source.map(|s| s.url),
            loudness_lufs: t.loudness_lufs,
            peak: t.peak,
            lyrics_at: t.lyrics_at,
            trim_start_ms: t.trim_start_ms,
            trim_end_ms: t.trim_end_ms,
        }
    }
}

#[derive(Debug, Clone, PartialEq, uniffi::Record)]
pub struct TrackMeta {
    pub title: String,
    pub artist: String,
    pub album: Option<String>,
    pub album_artist: Option<String>,
    pub year: Option<i32>,
    pub track_no: Option<i32>,
}

impl From<TrackMeta> for model::TrackMeta {
    fn from(m: TrackMeta) -> Self {
        model::TrackMeta {
            title: m.title,
            artist: m.artist,
            album: m.album,
            album_artist: m.album_artist,
            year: m.year,
            track_no: m.track_no,
        }
    }
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, uniffi::Enum)]
pub enum TrackSort {
    Title,
    Artist,
    Album,
    RecentlyAdded,
    RecentlyPlayed,
    MostPlayed,
}

impl From<TrackSort> for model::TrackSort {
    fn from(s: TrackSort) -> Self {
        match s {
            TrackSort::Title => model::TrackSort::Title,
            TrackSort::Artist => model::TrackSort::Artist,
            TrackSort::Album => model::TrackSort::Album,
            TrackSort::RecentlyAdded => model::TrackSort::RecentlyAdded,
            TrackSort::RecentlyPlayed => model::TrackSort::RecentlyPlayed,
            TrackSort::MostPlayed => model::TrackSort::MostPlayed,
        }
    }
}

#[derive(Debug, Clone, PartialEq, uniffi::Record)]
pub struct AlbumSummary {
    pub album: String,
    pub artist: String,
    pub year: Option<i32>,
    pub track_count: i64,
    pub art_rel_path: Option<String>,
}

impl From<model::AlbumSummary> for AlbumSummary {
    fn from(a: model::AlbumSummary) -> Self {
        AlbumSummary {
            album: a.album,
            artist: a.artist,
            year: a.year,
            track_count: a.track_count,
            art_rel_path: a.art_rel_path,
        }
    }
}

#[derive(Debug, Clone, PartialEq, uniffi::Record)]
pub struct ArtistSummary {
    pub artist: String,
    pub track_count: i64,
    pub album_count: i64,
}

impl From<model::ArtistSummary> for ArtistSummary {
    fn from(a: model::ArtistSummary) -> Self {
        ArtistSummary {
            artist: a.artist,
            track_count: a.track_count,
            album_count: a.album_count,
        }
    }
}

#[derive(Debug, Clone, PartialEq, uniffi::Record)]
pub struct Playlist {
    pub id: String,
    pub name: String,
    pub created_at: i64,
    pub updated_at: i64,
    pub source_url: Option<String>,
    pub followed: bool,
    pub track_count: i64,
    pub pending_count: i64,
}

impl From<model::Playlist> for Playlist {
    fn from(p: model::Playlist) -> Self {
        Playlist {
            id: p.id,
            name: p.name,
            created_at: p.created_at,
            updated_at: p.updated_at,
            source_url: p.source.map(|s| s.url),
            followed: p.followed,
            track_count: p.track_count,
            pending_count: p.pending_count,
        }
    }
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, uniffi::Enum)]
pub enum JobKind {
    Track,
    Playlist,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, uniffi::Enum)]
pub enum JobState {
    Queued,
    Running,
    Done,
    Failed,
}

#[derive(Debug, Clone, PartialEq, uniffi::Record)]
pub struct Job {
    pub id: String,
    pub kind: JobKind,
    pub url: String,
    pub title: Option<String>,
    pub state: JobState,
    pub bytes_done: i64,
    pub bytes_total: Option<i64>,
    pub error: Option<String>,
    pub attempts: i64,
    pub created_at: i64,
    /// For a queued job that failed before: when it will be tried again.
    pub next_attempt_at: i64,
}

impl From<model::Job> for Job {
    fn from(j: model::Job) -> Self {
        Job {
            id: j.id,
            kind: match j.kind {
                model::JobKind::Track => JobKind::Track,
                model::JobKind::Playlist => JobKind::Playlist,
            },
            url: j.url,
            title: j.title,
            state: match j.state {
                model::JobState::Queued => JobState::Queued,
                model::JobState::Running => JobState::Running,
                model::JobState::Done => JobState::Done,
                model::JobState::Failed => JobState::Failed,
            },
            bytes_done: j.bytes_done,
            bytes_total: j.bytes_total,
            error: j.error,
            attempts: j.attempts,
            created_at: j.created_at,
            next_attempt_at: j.next_attempt_at,
        }
    }
}

/// What happened to a link handed to `add_link`.
// One of these crosses to Swift per added link; boxing would only complicate the bridge.
#[allow(clippy::large_enum_variant)]
#[derive(Debug, Clone, PartialEq, uniffi::Enum)]
pub enum AddOutcome {
    Queued { job: Job },
    AlreadyQueued { job: Job },
    AlreadyInLibrary { track: Track },
}

/// What happened to one imported file.
// One of these crosses to Swift per file; boxing would only complicate the bridge.
#[allow(clippy::large_enum_variant)]
#[derive(Debug, Clone, PartialEq, uniffi::Enum)]
pub enum ImportResult {
    Added {
        track: Track,
    },
    /// The same file was imported before.
    AlreadyInLibrary {
        track: Track,
    },
    /// A format Apple devices cannot play, with the reason.
    Unsupported {
        reason: String,
    },
    /// The file could not be read.
    Failed {
        reason: String,
    },
}

#[derive(Debug, Clone, PartialEq, uniffi::Record)]
pub struct LibraryStats {
    pub track_count: i64,
    pub playlist_count: i64,
    pub total_bytes: i64,
    pub total_duration_ms: i64,
    pub total_plays: i64,
    pub total_ms_played: i64,
}

impl From<model::LibraryStats> for LibraryStats {
    fn from(s: model::LibraryStats) -> Self {
        LibraryStats {
            track_count: s.track_count,
            playlist_count: s.playlist_count,
            total_bytes: s.total_bytes,
            total_duration_ms: s.total_duration_ms,
            total_plays: s.total_plays,
            total_ms_played: s.total_ms_played,
        }
    }
}

/// How to run the downloader.
#[derive(Debug, Clone, PartialEq, uniffi::Record)]
pub struct DownloaderConfig {
    /// Path to the yt-dlp executable.
    pub yt_dlp_path: String,
    /// JavaScript runtime for yt-dlp, e.g. `deno:/path/to/deno`.
    pub js_runtime: Option<String>,
    /// Browser to borrow a signed-in session from, if any.
    pub cookies_from_browser: Option<String>,
}

impl Default for DownloaderConfig {
    fn default() -> Self {
        DownloaderConfig {
            yt_dlp_path: "yt-dlp".into(),
            js_runtime: None,
            cookies_from_browser: None,
        }
    }
}

// ---- helper programs --------------------------------------------------------

/// Which helper programs are installed.
#[derive(Debug, Clone, PartialEq, uniffi::Record)]
pub struct ToolStatus {
    /// `false` on iPhone, where nothing is downloaded.
    pub supported: bool,
    pub ytdlp_path: Option<String>,
    pub ytdlp_version: Option<String>,
    pub deno_path: Option<String>,
    pub deno_version: Option<String>,
}

// ---- sharing with a phone (on the computer) --------------------------------

#[derive(Debug, Clone, PartialEq, uniffi::Record)]
pub struct HubInfo {
    pub port: u16,
    /// This computer's address on the local network, if it has one.
    pub address: Option<String>,
}

#[derive(Debug, Clone, PartialEq, uniffi::Record)]
pub struct PairingCode {
    pub code: String,
    pub expires_in_secs: u32,
}

#[derive(Debug, Clone, PartialEq, uniffi::Record)]
pub struct PairedDevice {
    pub id: String,
    pub name: String,
    pub paired_at: i64,
    pub last_seen_at: Option<i64>,
}

// ---- syncing from a computer (on the phone) ---------------------------------

/// The computer a phone is paired with.
#[derive(Debug, Clone, PartialEq, uniffi::Record)]
pub struct SyncPeer {
    pub host: String,
    pub port: u16,
    pub name: String,
}

#[derive(Debug, Clone, PartialEq, uniffi::Enum)]
pub enum SyncScope {
    /// Everything on the computer.
    All,
    /// Only the songs in these playlists.
    Playlists { ids: Vec<String> },
}

impl From<cadence_sync::Scope> for SyncScope {
    fn from(s: cadence_sync::Scope) -> Self {
        match s {
            cadence_sync::Scope::All => SyncScope::All,
            cadence_sync::Scope::Playlists(ids) => SyncScope::Playlists { ids },
        }
    }
}

impl From<SyncScope> for cadence_sync::Scope {
    fn from(s: SyncScope) -> Self {
        match s {
            SyncScope::All => cadence_sync::Scope::All,
            SyncScope::Playlists { ids } => cadence_sync::Scope::Playlists(ids),
        }
    }
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, uniffi::Enum)]
pub enum SyncPhase {
    Connecting,
    Sending,
    Reading,
    Downloading,
    Finishing,
    Done,
}

impl From<cadence_sync::Phase> for SyncPhase {
    fn from(p: cadence_sync::Phase) -> Self {
        use cadence_sync::Phase::*;
        match p {
            Connecting => SyncPhase::Connecting,
            Sending => SyncPhase::Sending,
            Reading => SyncPhase::Reading,
            Downloading => SyncPhase::Downloading,
            Finishing => SyncPhase::Finishing,
            Done => SyncPhase::Done,
        }
    }
}

#[derive(Debug, Clone, PartialEq, uniffi::Record)]
pub struct SyncProgress {
    pub phase: SyncPhase,
    pub tracks_done: u32,
    pub tracks_total: u32,
    pub bytes_done: i64,
    pub bytes_total: i64,
    pub current: Option<String>,
}

impl From<&cadence_sync::Progress> for SyncProgress {
    fn from(p: &cadence_sync::Progress) -> Self {
        SyncProgress {
            phase: p.phase.into(),
            tracks_done: p.tracks_done,
            tracks_total: p.tracks_total,
            bytes_done: p.bytes_done as i64,
            bytes_total: p.bytes_total as i64,
            current: p.current.clone(),
        }
    }
}

#[derive(Debug, Clone, PartialEq, uniffi::Record)]
pub struct SyncReport {
    pub added: u32,
    pub updated: u32,
    pub removed: u32,
    pub bytes_downloaded: i64,
    pub links_sent: u32,
    pub plays_sent: u32,
    pub favourites_sent: u32,
    /// Things that could not be done, in words.
    pub problems: Vec<String>,
    /// Songs left on the computer because of the storage limit.
    pub skipped_for_space: u32,
    pub lyrics_updated: u32,
}

impl From<cadence_sync::Report> for SyncReport {
    fn from(r: cadence_sync::Report) -> Self {
        SyncReport {
            added: r.tracks_added,
            updated: r.tracks_updated,
            removed: r.tracks_removed,
            bytes_downloaded: r.bytes_downloaded as i64,
            links_sent: r.links_sent,
            plays_sent: r.plays_sent,
            favourites_sent: r.favourites_sent,
            problems: r.failures,
            skipped_for_space: r.skipped_for_space,
            lyrics_updated: r.lyrics_updated,
        }
    }
}

/// How the last sync went.
#[derive(Debug, Clone, PartialEq, uniffi::Record)]
pub struct SyncSummary {
    pub at: i64,
    pub added: u32,
    pub removed: u32,
    pub failed: u32,
    pub problem: Option<String>,
    /// Songs left on the computer because of the storage limit.
    pub skipped: u32,
}

impl From<cadence_sync::SyncSummary> for SyncSummary {
    fn from(s: cadence_sync::SyncSummary) -> Self {
        SyncSummary {
            at: s.at,
            added: s.added,
            removed: s.removed,
            failed: s.failed,
            problem: s.problem,
            skipped: s.skipped,
        }
    }
}

/// One line of time-synced lyrics.
#[derive(Debug, Clone, PartialEq, uniffi::Record)]
pub struct LyricLine {
    pub time_ms: i64,
    pub text: String,
}

/// A song's lyrics. All empty when they were looked up and not found.
#[derive(Debug, Clone, PartialEq, uniffi::Record)]
pub struct LyricsInfo {
    /// Timed lines; empty when only plain lyrics are known.
    pub lines: Vec<LyricLine>,
    pub plain: Option<String>,
    pub instrumental: bool,
    pub source: Option<String>,
}

impl From<model::Lyrics> for LyricsInfo {
    fn from(l: model::Lyrics) -> Self {
        let lines: Vec<LyricLine> = l
            .synced
            .as_deref()
            .map(cadence_meta::lrc::parse_lrc)
            .unwrap_or_default()
            .into_iter()
            .map(|line| LyricLine {
                time_ms: line.time_ms,
                text: line.text,
            })
            .collect();
        let plain = l.plain.filter(|p| !p.trim().is_empty()).or_else(|| {
            (!lines.is_empty()).then(|| {
                lines
                    .iter()
                    .map(|l| l.text.as_str())
                    .collect::<Vec<_>>()
                    .join("\n")
            })
        });
        LyricsInfo {
            lines,
            plain,
            instrumental: l.instrumental,
            source: l.source,
        }
    }
}

/// How loud a song is.
#[derive(Debug, Clone, Copy, PartialEq, uniffi::Record)]
pub struct LoudnessResult {
    pub lufs: f64,
    pub peak: f64,
}
