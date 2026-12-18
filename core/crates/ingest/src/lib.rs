//! Ingest: turn shared links into tracks in the library.
//!
//! [`Engine::enqueue`] records what the user asked for; [`Engine::run_next`]
//! does the work one job at a time. Jobs live in the database, so a queue
//! survives quits, crashes and being offline.

pub mod link;
pub mod ytdlp;

pub mod export;
pub mod import;
pub use export::{export_file, ZipExport};
pub use import::{import_file, scan_for_music, ImportOutcome, ImportScan};
pub use link::{parse_link, Link, LinkError};
pub use ytdlp::YtDlp;

use cadence_db::{DbError, Library};
use cadence_meta::RawMeta;
use cadence_model::*;
use std::path::{Path, PathBuf};

/// Attempts before a job that keeps failing is given up on.
pub const MAX_ATTEMPTS: i64 = 4;

#[derive(Debug, thiserror::Error)]
pub enum FetchError {
    /// The downloader itself could not be started.
    #[error("downloader not available: {0}")]
    ToolMissing(String),
    /// The item cannot be downloaded and retrying will not help.
    #[error("{0}")]
    Unavailable(String),
    /// Something that may well work later (network, rate limit, …).
    #[error("{0}")]
    Temporary(String),
    #[error("{0}")]
    Other(String),
}

impl FetchError {
    fn is_permanent(&self) -> bool {
        matches!(self, FetchError::Unavailable(_))
    }
}

#[derive(Debug, thiserror::Error)]
pub enum IngestError {
    #[error(transparent)]
    Link(#[from] LinkError),
    #[error(transparent)]
    Db(#[from] DbError),
    #[error(transparent)]
    Fetch(#[from] FetchError),
    #[error("file error: {0}")]
    Io(#[from] std::io::Error),
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct Progress {
    pub bytes_done: i64,
    pub bytes_total: Option<i64>,
}

#[derive(Debug, Clone, PartialEq)]
pub struct PlaylistItem {
    pub video_id: String,
    pub title: String,
    pub duration_ms: Option<i64>,
}

#[derive(Debug, Clone, PartialEq)]
pub struct PlaylistInfo {
    pub id: String,
    pub title: String,
    pub items: Vec<PlaylistItem>,
}

/// The result of fetching one song's audio.
#[derive(Debug, Clone, PartialEq)]
pub struct Downloaded {
    pub video_id: String,
    pub file_path: PathBuf,
    pub file_bytes: i64,
    pub duration_ms: i64,
    pub codec: String,
    pub bitrate_kbps: Option<i32>,
    pub sample_rate_hz: Option<i32>,
    pub thumbnail_url: Option<String>,
    /// The video's picture, if it was saved next to the audio.
    pub thumbnail_path: Option<PathBuf>,
    pub meta: RawMeta,
}

/// Something that can list playlists and download audio. The real one is
/// [`YtDlp`]; tests substitute a fake.
pub trait Fetcher {
    fn playlist(&self, playlist_id: &str) -> Result<PlaylistInfo, FetchError>;
    fn download_audio(
        &self,
        video_id: &str,
        dest_dir: &Path,
        on_progress: &mut dyn FnMut(Progress),
    ) -> Result<Downloaded, FetchError>;

    /// Save only the video's picture into `dest_dir`, for songs downloaded
    /// before artwork was kept.
    fn fetch_thumbnail(
        &self,
        video_id: &str,
        dest_dir: &Path,
    ) -> Result<Option<PathBuf>, FetchError> {
        let _ = (video_id, dest_dir);
        Ok(None)
    }
}

/// Where a library keeps its files.
#[derive(Debug, Clone)]
pub struct LibraryPaths {
    pub root: PathBuf,
}

impl LibraryPaths {
    pub fn new(root: impl Into<PathBuf>) -> Self {
        LibraryPaths { root: root.into() }
    }

    pub fn database(&self) -> PathBuf {
        self.root.join("library.sqlite")
    }

    pub fn media_dir(&self) -> PathBuf {
        self.root.join("media")
    }

    pub fn tmp_dir(&self) -> PathBuf {
        self.root.join("tmp")
    }

    pub fn absolute(&self, rel_path: &str) -> PathBuf {
        self.root.join(rel_path)
    }

    /// Create the directories and clear leftovers of interrupted downloads.
    pub fn prepare(&self) -> std::io::Result<()> {
        std::fs::create_dir_all(self.media_dir())?;
        let _ = std::fs::remove_dir_all(self.tmp_dir());
        std::fs::create_dir_all(self.tmp_dir())
    }
}

/// What happened to a link handed to [`Engine::enqueue`].
#[derive(Debug, Clone, PartialEq)]
pub enum Enqueued {
    /// A new job was added to the queue.
    Queued(Job),
    /// The same item is already waiting or downloading.
    AlreadyQueued(Job),
    /// The song is already in the library; nothing to download.
    AlreadyInLibrary(Box<Track>),
}

/// What [`Engine::run_next`] did.
// One of these is made per download, so the size of the larger variants
// does not matter; boxing them would only make matching on them clumsier.
#[allow(clippy::large_enum_variant)]
#[derive(Debug, Clone, PartialEq)]
pub enum Step {
    /// Nothing is runnable right now. `next_at` is when a waiting retry
    /// becomes due, if there is one.
    Idle {
        next_at: Option<UnixMillis>,
    },
    TrackAdded {
        job: Job,
        track: Track,
    },
    /// The song turned out to be in the library already.
    TrackSkipped {
        job: Job,
    },
    PlaylistSynced {
        job: Job,
        playlist: Playlist,
        queued: usize,
    },
    /// The job failed. `will_retry` tells whether it went back in the queue.
    Failed {
        job: Job,
        error: String,
        will_retry: bool,
    },
}

/// Events emitted while a job runs, for progress display.
#[derive(Debug, Clone, PartialEq)]
pub enum Event {
    Started(Job),
    Progress { job_id: String, progress: Progress },
}

pub struct Engine<'a> {
    pub library: &'a mut Library,
    pub paths: &'a LibraryPaths,
    pub fetcher: &'a dyn Fetcher,
}

fn backoff_ms(attempts: i64) -> i64 {
    // 30 s, 2 min, 8 min, …
    30_000 * 4_i64.pow((attempts.max(1) - 1).min(6) as u32)
}

impl<'a> Engine<'a> {
    pub fn new(
        library: &'a mut Library,
        paths: &'a LibraryPaths,
        fetcher: &'a dyn Fetcher,
    ) -> Self {
        Engine {
            library,
            paths,
            fetcher,
        }
    }

    /// Queue whatever `input` links to.
    ///
    /// A link to a video opened inside a playlist is ambiguous: with
    /// `whole_playlist` the playlist is mirrored, otherwise only that one
    /// song is fetched.
    pub fn enqueue(&mut self, input: &str, whole_playlist: bool) -> Result<Enqueued, IngestError> {
        match parse_link(input)? {
            Link::Video { id } => self.enqueue_video(&id, None),
            Link::Playlist { id } => self.enqueue_playlist(&id),
            Link::VideoInPlaylist {
                video_id,
                playlist_id,
            } => {
                if whole_playlist {
                    self.enqueue_playlist(&playlist_id)
                } else {
                    self.enqueue_video(&video_id, None)
                }
            }
        }
    }

    fn enqueue_video(
        &mut self,
        video_id: &str,
        title: Option<&str>,
    ) -> Result<Enqueued, IngestError> {
        if let Some(track) = self.library.track_by_source(Provider::YouTube, video_id)? {
            return Ok(Enqueued::AlreadyInLibrary(Box::new(track)));
        }
        if let Some(job) = self
            .library
            .open_job_for(JobKind::Track, Provider::YouTube, video_id)?
        {
            return Ok(Enqueued::AlreadyQueued(job));
        }
        let job =
            self.library
                .insert_job(JobKind::Track, &Source::youtube_video(video_id), title)?;
        Ok(Enqueued::Queued(job))
    }

    fn enqueue_playlist(&mut self, playlist_id: &str) -> Result<Enqueued, IngestError> {
        if let Some(job) =
            self.library
                .open_job_for(JobKind::Playlist, Provider::YouTube, playlist_id)?
        {
            return Ok(Enqueued::AlreadyQueued(job));
        }
        let title = self
            .library
            .playlist_by_source(Provider::YouTube, playlist_id)?
            .map(|p| p.name);
        let job = self.library.insert_job(
            JobKind::Playlist,
            &Source::youtube_playlist(playlist_id),
            title.as_deref(),
        )?;
        Ok(Enqueued::Queued(job))
    }

    /// Queue a re-check of every followed playlist. Returns how many were queued.
    pub fn refresh_followed(&mut self) -> Result<usize, IngestError> {
        let mut queued = 0;
        for playlist in self.library.followed_playlists()? {
            let Some(source) = playlist.source else {
                continue;
            };
            if source.provider != Provider::YouTube {
                continue;
            }
            if let Enqueued::Queued(_) = self.enqueue_playlist(&source.provider_id)? {
                queued += 1;
            }
        }
        Ok(queued)
    }

    /// Run the next runnable job to completion.
    pub fn run_next(&mut self, on_event: &mut dyn FnMut(Event)) -> Result<Step, IngestError> {
        let Some(job) = self.library.claim_next_job(now_ms())? else {
            return Ok(Step::Idle {
                next_at: self.library.next_job_time()?,
            });
        };
        on_event(Event::Started(job.clone()));

        let outcome = match job.kind {
            JobKind::Track => self.run_track(&job, on_event),
            JobKind::Playlist => self.run_playlist(&job),
        };
        match outcome {
            Ok(step) => {
                self.library.finish_job(&job.id)?;
                Ok(step)
            }
            // A broken database is not something a retry fixes; surface it.
            Err(IngestError::Db(e)) => Err(IngestError::Db(e)),
            Err(e) => {
                let permanent = matches!(&e, IngestError::Fetch(f) if f.is_permanent());
                let will_retry = !permanent && job.attempts < MAX_ATTEMPTS;
                let retry_at = will_retry.then(|| now_ms() + backoff_ms(job.attempts));
                let error = e.to_string();
                self.library.fail_job(&job.id, &error, retry_at)?;
                let job = self.library.job(&job.id)?.unwrap_or(job);
                Ok(Step::Failed {
                    job,
                    error,
                    will_retry,
                })
            }
        }
    }

    fn run_track(
        &mut self,
        job: &Job,
        on_event: &mut dyn FnMut(Event),
    ) -> Result<Step, IngestError> {
        if self
            .library
            .track_by_source(job.provider, &job.provider_id)?
            .is_some()
        {
            return Ok(Step::TrackSkipped { job: job.clone() });
        }

        let work_dir = self.paths.tmp_dir().join(&job.id);
        let _ = std::fs::remove_dir_all(&work_dir);
        std::fs::create_dir_all(&work_dir)?;
        let result = self.fetch_into_library(job, &work_dir, on_event);
        let _ = std::fs::remove_dir_all(&work_dir);
        let track = result?;
        Ok(Step::TrackAdded {
            job: job.clone(),
            track,
        })
    }

    fn fetch_into_library(
        &mut self,
        job: &Job,
        work_dir: &Path,
        on_event: &mut dyn FnMut(Event),
    ) -> Result<Track, IngestError> {
        let fetcher = self.fetcher;
        let library = &*self.library;
        let mut last_reported = 0_i64;
        let downloaded = fetcher.download_audio(&job.provider_id, work_dir, &mut |progress| {
            // Throttle database writes to about one per 256 KiB.
            if progress.bytes_done - last_reported >= 256 * 1024 {
                last_reported = progress.bytes_done;
                let _ =
                    library.set_job_progress(&job.id, progress.bytes_done, progress.bytes_total);
            }
            on_event(Event::Progress {
                job_id: job.id.clone(),
                progress,
            });
        })?;

        let mut downloaded = downloaded;
        repackage_for_playback(&mut downloaded);

        let meta = cadence_meta::clean(&downloaded.meta);
        let _ = self
            .library
            .set_job_title(&job.id, &format!("{} – {}", meta.artist, meta.title));
        let _ = self.library.set_job_progress(
            &job.id,
            downloaded.file_bytes,
            Some(downloaded.file_bytes),
        );

        let id = new_id();
        let ext = downloaded
            .file_path
            .extension()
            .and_then(|e| e.to_str())
            .filter(|e| e.len() <= 5 && e.chars().all(|c| c.is_ascii_alphanumeric()))
            .unwrap_or("bin")
            .to_ascii_lowercase();
        // Spread files over 256 folders using the id's random tail.
        let shard = &id[id.len() - 2..];
        let rel_path = format!("media/{shard}/{id}.{ext}");
        let dest = self.paths.absolute(&rel_path);
        std::fs::create_dir_all(dest.parent().expect("media path has a parent"))?;
        move_file(&downloaded.file_path, &dest)?;
        let art_rel_path = downloaded
            .thumbnail_path
            .as_deref()
            .and_then(|p| store_art(self.paths, &id, p));

        let track = Track {
            id,
            title: meta.title,
            artist: meta.artist,
            album: meta.album,
            album_artist: None,
            year: meta.year,
            track_no: None,
            duration_ms: downloaded.duration_ms,
            codec: downloaded.codec,
            bitrate_kbps: downloaded.bitrate_kbps,
            sample_rate_hz: downloaded.sample_rate_hz,
            rel_path,
            file_bytes: downloaded.file_bytes,
            art_rel_path,
            favourite: false,
            play_count: 0,
            last_played_at: None,
            added_at: now_ms(),
            source: Some(Source {
                provider: job.provider,
                provider_id: job.provider_id.clone(),
                url: job.url.clone(),
            }),
            meta_locked: false,
            loudness_lufs: None,
            peak: None,
            lyrics_at: None,
            trim_start_ms: None,
            trim_end_ms: None,
        };
        if let Err(e) = self.library.insert_track(&track) {
            let _ = std::fs::remove_file(&dest);
            if let Some(art) = &track.art_rel_path {
                let _ = std::fs::remove_file(self.paths.absolute(art));
            }
            return Err(e.into());
        }
        Ok(track)
    }

    /// Fetch pictures for up to `limit` songs that have none, newest first.
    /// Returns how many got one. Songs whose picture cannot be fetched are
    /// skipped; they are tried again next time.
    pub fn fill_missing_art(
        &mut self,
        limit: i64,
        cancel: &dyn Fn() -> bool,
    ) -> Result<usize, IngestError> {
        let mut added = 0;
        for track in self.library.tracks_needing_art(limit)? {
            if cancel() {
                break;
            }
            // Only YouTube songs have a picture to fetch.
            let Some(source) = track
                .source
                .as_ref()
                .filter(|s| s.provider == Provider::YouTube)
            else {
                continue;
            };
            let work_dir = self.paths.tmp_dir().join(format!("art-{}", track.id));
            let _ = std::fs::remove_dir_all(&work_dir);
            std::fs::create_dir_all(&work_dir)?;
            let fetched = self.fetcher.fetch_thumbnail(&source.provider_id, &work_dir);
            if let Ok(Some(path)) = fetched {
                if let Some(rel) = store_art(self.paths, &track.id, &path) {
                    self.library.set_track_art(&track.id, Some(&rel))?;
                    added += 1;
                }
            }
            let _ = std::fs::remove_dir_all(&work_dir);
        }
        Ok(added)
    }

    fn run_playlist(&mut self, job: &Job) -> Result<Step, IngestError> {
        let info = self.fetcher.playlist(&job.provider_id)?;
        let _ = self.library.set_job_title(&job.id, &info.title);

        let playlist = match self
            .library
            .playlist_by_source(job.provider, &job.provider_id)?
        {
            Some(existing) => {
                if existing.name != info.title {
                    self.library.rename_playlist(&existing.id, &info.title)?;
                }
                existing
            }
            None => {
                let source = Source {
                    provider: job.provider,
                    provider_id: job.provider_id.clone(),
                    url: job.url.clone(),
                };
                self.library
                    .create_playlist(&info.title, Some(&source), true)?
            }
        };

        let mut entries = Vec::with_capacity(info.items.len());
        let mut seen = std::collections::HashSet::new();
        let mut queued = 0;
        for item in &info.items {
            if !seen.insert(item.video_id.as_str()) {
                continue; // the same song listed twice
            }
            match self.enqueue_video(&item.video_id, Some(&item.title))? {
                Enqueued::AlreadyInLibrary(track) => entries.push(PlaylistEntry::Track(track.id)),
                outcome => {
                    if matches!(outcome, Enqueued::Queued(_)) {
                        queued += 1;
                    }
                    entries.push(PlaylistEntry::Pending {
                        provider: Provider::YouTube,
                        provider_id: item.video_id.clone(),
                    });
                }
            }
        }
        self.library.set_playlist_entries(&playlist.id, &entries)?;
        let playlist = self.library.playlist(&playlist.id)?.unwrap_or(playlist);
        Ok(Step::PlaylistSynced {
            job: job.clone(),
            playlist,
            queued,
        })
    }
}

/// Opus arrives in a WebM container, which Apple's audio stack does not
/// open. Repackage it as CAF — a bit-for-bit copy of the audio, not a
/// re-encode. If the file is not what we expect it is kept as it came.
fn repackage_for_playback(downloaded: &mut Downloaded) {
    let is_webm = downloaded
        .file_path
        .extension()
        .is_some_and(|e| e.eq_ignore_ascii_case("webm"));
    if !is_webm || downloaded.codec != "opus" {
        return;
    }
    let caf = downloaded.file_path.with_extension("caf");
    if let Ok(info) = cadence_media::remux_webm_to_caf(&downloaded.file_path, &caf) {
        let _ = std::fs::remove_file(&downloaded.file_path);
        downloaded.file_path = caf;
        downloaded.file_bytes = info.file_bytes as i64;
        if info.duration_ms > 0 {
            downloaded.duration_ms = info.duration_ms;
        }
    }
}

/// The kinds of picture kept as artwork, by their first bytes.
fn image_extension(head: &[u8]) -> Option<&'static str> {
    if head.starts_with(&[0xFF, 0xD8, 0xFF]) {
        Some("jpg")
    } else if head.starts_with(b"\x89PNG\r\n\x1a\n") {
        Some("png")
    } else if head.len() >= 12 && &head[..4] == b"RIFF" && &head[8..12] == b"WEBP" {
        Some("webp")
    } else {
        None
    }
}

/// Keep a downloaded picture as a track's artwork: `art/<shard>/<id>.<ext>`.
/// Anything that is not a reasonably sized picture is ignored.
pub(crate) fn store_art(paths: &LibraryPaths, track_id: &str, picture: &Path) -> Option<String> {
    const MAX_BYTES: u64 = 10 << 20;
    let size = std::fs::metadata(picture).ok()?.len();
    if size == 0 || size > MAX_BYTES {
        return None;
    }
    let mut head = [0u8; 12];
    let n = std::io::Read::read(&mut std::fs::File::open(picture).ok()?, &mut head).ok()?;
    let ext = image_extension(&head[..n])?;
    let shard = &track_id[track_id.len().saturating_sub(2)..];
    let rel = format!("art/{shard}/{track_id}.{ext}");
    let dest = paths.absolute(&rel);
    std::fs::create_dir_all(dest.parent()?).ok()?;
    move_file(picture, &dest).ok()?;
    Some(rel)
}

/// Move a file, falling back to copy + delete across filesystems.
pub(crate) fn move_file(from: &Path, to: &Path) -> std::io::Result<()> {
    if std::fs::rename(from, to).is_ok() {
        return Ok(());
    }
    std::fs::copy(from, to)?;
    std::fs::remove_file(from)
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn backoff_grows_and_is_capped() {
        assert_eq!(backoff_ms(1), 30_000);
        assert_eq!(backoff_ms(2), 120_000);
        assert_eq!(backoff_ms(3), 480_000);
        assert_eq!(backoff_ms(0), 30_000);
        assert_eq!(backoff_ms(100), backoff_ms(7));
    }
}
