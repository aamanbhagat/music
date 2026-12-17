//! The Swift-facing surface of the Cadence core.
//!
//! One object, [`CadenceCore`], owns a library folder. The apps call it for
//! every query and change, and it calls back through [`CoreObserver`] when
//! something they are showing may have changed.
//!
//! Calls are synchronous and may touch the disk, so the apps make them off
//! the main thread. Downloads run on a worker thread owned by the core.

mod enrich;
mod export;
mod sharing;
mod toolbox;
mod types;
mod worker;

pub use enrich::LoudnessMeter;
pub use export::ZipExporter;
pub use types::*;

use cadence_db::Library;
use cadence_ingest::{Engine, Enqueued, IngestError, LibraryPaths, YtDlp};
use cadence_model as model;
use std::sync::{Arc, Mutex, MutexGuard, RwLock};

uniffi::setup_scaffolding!();

#[derive(Debug, thiserror::Error, uniffi::Error)]
pub enum CoreError {
    #[error("{message}")]
    Database { message: String },
    #[error("{message}")]
    InvalidLink { message: String },
    #[error("{message}")]
    NotFound { message: String },
    #[error("{message}")]
    Io { message: String },
    /// Syncing or pairing with another device did not work.
    #[error("{message}")]
    Sync { message: String },
    /// Installing or updating the helper programs did not work.
    #[error("{message}")]
    Tools { message: String },
}

impl From<cadence_db::DbError> for CoreError {
    fn from(e: cadence_db::DbError) -> Self {
        match e {
            cadence_db::DbError::NotFound(what) => CoreError::NotFound {
                message: format!("not found: {what}"),
            },
            other => CoreError::Database {
                message: other.to_string(),
            },
        }
    }
}

impl From<std::io::Error> for CoreError {
    fn from(e: std::io::Error) -> Self {
        CoreError::Io {
            message: e.to_string(),
        }
    }
}

impl From<IngestError> for CoreError {
    fn from(e: IngestError) -> Self {
        match e {
            IngestError::Link(l) => CoreError::InvalidLink {
                message: l.to_string(),
            },
            IngestError::Db(d) => d.into(),
            IngestError::Io(i) => i.into(),
            IngestError::Fetch(f) => CoreError::Io {
                message: f.to_string(),
            },
        }
    }
}

type Result<T> = std::result::Result<T, CoreError>;

/// Implemented by the app to hear about changes. Calls arrive on
/// background threads.
#[uniffi::export(with_foreign)]
pub trait CoreObserver: Send + Sync {
    /// Tracks or playlists changed.
    fn library_changed(&self);
    /// The download queue changed (a job was added, started or ended).
    fn jobs_changed(&self);
    /// A running download made progress.
    fn job_progress(&self, job_id: String, bytes_done: i64, bytes_total: Option<i64>);
    /// Installing a helper program moved on. `step` is one of `checking`,
    /// `downloading`, `verifying`, `installing`, `done`.
    fn tools_progress(&self, tool: String, step: String, bytes_done: i64);
    /// A sync with the computer moved on.
    fn sync_progress(&self, progress: SyncProgress);
}

pub(crate) struct Shared {
    pub paths: LibraryPaths,
    pub downloader: RwLock<DownloaderConfig>,
    pub observer: RwLock<Option<Arc<dyn CoreObserver>>>,
}

impl Shared {
    pub fn observer(&self) -> Option<Arc<dyn CoreObserver>> {
        self.observer.read().ok().and_then(|o| o.clone())
    }

    pub fn notify_library(&self) {
        if let Some(o) = self.observer() {
            o.library_changed();
        }
    }

    pub fn notify_jobs(&self) {
        if let Some(o) = self.observer() {
            o.jobs_changed();
        }
    }

    pub fn fetcher(&self) -> YtDlp {
        let cfg = self
            .downloader
            .read()
            .map(|c| c.clone())
            .unwrap_or_default();
        YtDlp {
            program: cfg.yt_dlp_path.into(),
            js_runtime: cfg.js_runtime,
            cookies_from_browser: cfg.cookies_from_browser,
            extra_args: Vec::new(),
        }
    }
}

#[derive(uniffi::Object)]
pub struct CadenceCore {
    pub(crate) shared: Arc<Shared>,
    /// Connection used for the app's own calls. Downloads use a second
    /// connection so a long transfer never blocks the interface.
    pub(crate) library: Arc<Mutex<Library>>,
    pub(crate) worker: Arc<worker::Worker>,
    /// The server that shares this library with phones, while it runs.
    pub(crate) hub: Mutex<Option<cadence_sync::Hub>>,
    pub(crate) syncing: std::sync::atomic::AtomicBool,
    pub(crate) sync_cancel: std::sync::atomic::AtomicBool,
    pub(crate) installing_tools: std::sync::atomic::AtomicBool,
}

#[uniffi::export]
impl CadenceCore {
    /// Open the library in `library_dir`, creating it if needed.
    #[uniffi::constructor]
    pub fn open(library_dir: String) -> Result<Arc<Self>> {
        let paths = LibraryPaths::new(&library_dir);
        std::fs::create_dir_all(&paths.root)?;
        paths.prepare()?;
        let library = Library::open(paths.database())?;
        // Anything still marked as running belongs to a previous launch.
        library.requeue_interrupted_jobs()?;
        let shared = Arc::new(Shared {
            paths,
            downloader: RwLock::new(DownloaderConfig::default()),
            observer: RwLock::new(None),
        });
        Ok(Arc::new(CadenceCore {
            worker: Arc::new(worker::Worker::new(shared.clone())),
            shared,
            library: Arc::new(Mutex::new(library)),
            hub: Mutex::new(None),
            syncing: Default::default(),
            sync_cancel: Default::default(),
            installing_tools: Default::default(),
        }))
    }

    pub fn set_observer(&self, observer: Option<Arc<dyn CoreObserver>>) {
        if let Ok(mut slot) = self.shared.observer.write() {
            *slot = observer;
        }
    }

    // ---- downloads ------------------------------------------------------

    pub fn set_downloader(&self, config: DownloaderConfig) {
        if let Ok(mut slot) = self.shared.downloader.write() {
            *slot = config;
        }
    }

    /// The downloader's version, or an error when it cannot be run.
    pub fn downloader_version(&self) -> Result<String> {
        self.shared.fetcher().version().map_err(|e| CoreError::Io {
            message: e.to_string(),
        })
    }

    /// Queue a shared link. `whole_playlist` decides what a link to a song
    /// inside a playlist means.
    pub fn add_link(&self, link: String, whole_playlist: bool) -> Result<AddOutcome> {
        let fetcher = self.shared.fetcher();
        let outcome = {
            let mut lib = self.lib();
            Engine::new(&mut lib, &self.shared.paths, &fetcher).enqueue(&link, whole_playlist)?
        };
        Ok(match outcome {
            Enqueued::Queued(job) => {
                self.shared.notify_jobs();
                self.worker.wake();
                AddOutcome::Queued { job: job.into() }
            }
            Enqueued::AlreadyQueued(job) => AddOutcome::AlreadyQueued { job: job.into() },
            Enqueued::AlreadyInLibrary(track) => AddOutcome::AlreadyInLibrary {
                track: (*track).into(),
            },
        })
    }

    /// The music files at or under these paths (files, or folders to look
    /// inside), in album order. Nothing is copied.
    pub fn find_music(&self, paths: Vec<String>) -> Vec<String> {
        let roots: Vec<std::path::PathBuf> = paths.into_iter().map(Into::into).collect();
        cadence_ingest::scan_for_music(&roots)
            .files
            .into_iter()
            .map(|p| p.to_string_lossy().into_owned())
            .collect()
    }

    /// Copy one music file into the library. The original is left alone,
    /// and the same file is never added twice. Does not tell the observer,
    /// so a long import is not a long string of reloads: call the
    /// library's own reload when done.
    pub fn import_file(&self, path: String) -> Result<ImportResult> {
        let outcome = cadence_ingest::import_file(
            &self.library,
            &self.shared.paths,
            std::path::Path::new(&path),
        )?;
        Ok(match outcome {
            cadence_ingest::ImportOutcome::Added(track) => ImportResult::Added {
                track: (*track).into(),
            },
            cadence_ingest::ImportOutcome::AlreadyInLibrary(track) => {
                ImportResult::AlreadyInLibrary {
                    track: (*track).into(),
                }
            }
            cadence_ingest::ImportOutcome::Unsupported(reason) => {
                ImportResult::Unsupported { reason }
            }
            cadence_ingest::ImportOutcome::Failed(reason) => ImportResult::Failed { reason },
        })
    }

    /// Start working through the queue in the background. Safe to call
    /// more than once.
    pub fn start_downloads(&self) {
        self.worker.start();
    }

    /// Stop after the current download finishes.
    pub fn stop_downloads(&self) {
        self.worker.stop();
    }

    pub fn downloads_running(&self) -> bool {
        self.worker.is_running()
    }

    /// Queue a re-check of every followed playlist.
    pub fn refresh_followed_playlists(&self) -> Result<u32> {
        let fetcher = self.shared.fetcher();
        let queued = {
            let mut lib = self.lib();
            Engine::new(&mut lib, &self.shared.paths, &fetcher).refresh_followed()?
        };
        if queued > 0 {
            self.shared.notify_jobs();
            self.worker.wake();
        }
        Ok(queued as u32)
    }

    pub fn jobs(&self, only_open: bool, limit: i64) -> Result<Vec<Job>> {
        Ok(self
            .lib()
            .jobs(only_open, limit)?
            .into_iter()
            .map(Into::into)
            .collect())
    }

    /// Put every failed download back in the queue.
    pub fn retry_failed_jobs(&self) -> Result<u32> {
        let mut count = 0;
        {
            let lib = self.lib();
            for job in lib.jobs(true, 10_000)? {
                if job.state == model::JobState::Failed {
                    lib.retry_job(&job.id)?;
                    count += 1;
                }
            }
        }
        if count > 0 {
            self.shared.notify_jobs();
            self.worker.wake();
        }
        Ok(count)
    }

    /// Try one failed download again.
    pub fn retry_job(&self, job_id: String) -> Result<()> {
        self.lib().retry_job(&job_id)?;
        self.shared.notify_jobs();
        self.worker.wake();
        Ok(())
    }

    /// Take one download off the list. A download that is running right
    /// now stays; returns whether anything was removed.
    pub fn remove_job(&self, job_id: String) -> Result<bool> {
        let removed = self.lib().remove_job(&job_id)?;
        if removed {
            self.shared.notify_jobs();
        }
        Ok(removed)
    }

    pub fn clear_finished_jobs(&self) -> Result<()> {
        self.lib().clear_finished_jobs()?;
        self.shared.notify_jobs();
        Ok(())
    }

    // ---- tracks ---------------------------------------------------------

    pub fn tracks(&self, sort: TrackSort, limit: i64, offset: i64) -> Result<Vec<Track>> {
        Ok(convert(self.lib().tracks(sort.into(), limit, offset)?))
    }

    pub fn track(&self, id: String) -> Result<Option<Track>> {
        Ok(self.lib().track(&id)?.map(Into::into))
    }

    pub fn search(&self, query: String, limit: i64) -> Result<Vec<Track>> {
        Ok(convert(self.lib().search_tracks(&query, limit)?))
    }

    pub fn favourites(&self) -> Result<Vec<Track>> {
        Ok(convert(self.lib().favourites()?))
    }

    /// Absolute path of a file stored relative to the library folder.
    pub fn absolute_path(&self, rel_path: String) -> String {
        self.shared
            .paths
            .absolute(&rel_path)
            .to_string_lossy()
            .into_owned()
    }

    pub fn set_favourite(&self, track_id: String, favourite: bool) -> Result<()> {
        self.lib().set_favourite(&track_id, favourite)?;
        self.shared.notify_library();
        Ok(())
    }

    /// Play only part of a song, from `start_ms` to `end_ms`; leave both
    /// out to play all of it again. The file is not changed. Returns false
    /// when the trim would leave under a second to play.
    pub fn set_trim(
        &self,
        track_id: String,
        start_ms: Option<i64>,
        end_ms: Option<i64>,
    ) -> Result<bool> {
        let changed = self.lib().set_trim(&track_id, start_ms, end_ms)?;
        if changed {
            self.shared.notify_library();
        }
        Ok(changed)
    }

    pub fn record_play(&self, track_id: String, ms_played: i64) -> Result<()> {
        self.lib()
            .record_play(&track_id, ms_played, model::now_ms())?;
        self.shared.notify_library();
        Ok(())
    }

    pub fn update_track_meta(&self, track_id: String, meta: TrackMeta) -> Result<()> {
        self.lib().update_track_meta(&track_id, &meta.into())?;
        self.shared.notify_library();
        Ok(())
    }

    /// Remove a track and its files from the library.
    pub fn delete_track(&self, track_id: String) -> Result<()> {
        let removed = self.lib().delete_track(&track_id)?;
        if let Some(track) = removed {
            let _ = std::fs::remove_file(self.shared.paths.absolute(&track.rel_path));
            if let Some(art) = track.art_rel_path {
                let _ = std::fs::remove_file(self.shared.paths.absolute(&art));
            }
            self.shared.notify_library();
        }
        Ok(())
    }

    // ---- albums and artists --------------------------------------------

    pub fn albums(&self) -> Result<Vec<AlbumSummary>> {
        Ok(self.lib().albums()?.into_iter().map(Into::into).collect())
    }

    pub fn album_tracks(&self, album: String, artist: String) -> Result<Vec<Track>> {
        Ok(convert(self.lib().album_tracks(&album, &artist)?))
    }

    pub fn artists(&self) -> Result<Vec<ArtistSummary>> {
        Ok(self.lib().artists()?.into_iter().map(Into::into).collect())
    }

    pub fn artist_tracks(&self, artist: String) -> Result<Vec<Track>> {
        Ok(convert(self.lib().artist_tracks(&artist)?))
    }

    // ---- playlists ------------------------------------------------------

    pub fn playlists(&self) -> Result<Vec<Playlist>> {
        Ok(self
            .lib()
            .playlists()?
            .into_iter()
            .map(Into::into)
            .collect())
    }

    pub fn playlist_tracks(&self, playlist_id: String) -> Result<Vec<Track>> {
        Ok(convert(self.lib().playlist_tracks(&playlist_id)?))
    }

    pub fn create_playlist(&self, name: String) -> Result<Playlist> {
        let playlist = self.lib().create_playlist(&name, None, false)?;
        self.shared.notify_library();
        Ok(playlist.into())
    }

    pub fn rename_playlist(&self, playlist_id: String, name: String) -> Result<()> {
        self.lib().rename_playlist(&playlist_id, &name)?;
        self.shared.notify_library();
        Ok(())
    }

    pub fn set_playlist_followed(&self, playlist_id: String, followed: bool) -> Result<()> {
        self.lib().set_playlist_followed(&playlist_id, followed)?;
        self.shared.notify_library();
        Ok(())
    }

    pub fn delete_playlist(&self, playlist_id: String) -> Result<()> {
        self.lib().delete_playlist(&playlist_id)?;
        self.shared.notify_library();
        Ok(())
    }

    pub fn add_to_playlist(&self, playlist_id: String, track_id: String) -> Result<()> {
        self.lib().append_to_playlist(&playlist_id, &track_id)?;
        self.shared.notify_library();
        Ok(())
    }

    /// Replace a playlist's tracks, in the given order. Songs still waiting
    /// to download keep their place at the end.
    pub fn set_playlist_tracks(&self, playlist_id: String, track_ids: Vec<String>) -> Result<()> {
        {
            let mut lib = self.lib();
            let pending = lib
                .playlist_entries(&playlist_id)?
                .into_iter()
                .filter(|e| matches!(e, model::PlaylistEntry::Pending { .. }));
            let entries: Vec<_> = track_ids
                .into_iter()
                .map(model::PlaylistEntry::Track)
                .chain(pending)
                .collect();
            lib.set_playlist_entries(&playlist_id, &entries)?;
        }
        self.shared.notify_library();
        Ok(())
    }

    // ---- stats ----------------------------------------------------------

    pub fn stats(&self) -> Result<LibraryStats> {
        Ok(self.lib().stats()?.into())
    }
}

impl CadenceCore {
    pub(crate) fn lib(&self) -> MutexGuard<'_, Library> {
        // A panic while holding the lock leaves the connection usable.
        self.library
            .lock()
            .unwrap_or_else(|poisoned| poisoned.into_inner())
    }
}

fn convert(tracks: Vec<model::Track>) -> Vec<Track> {
    tracks.into_iter().map(Into::into).collect()
}
