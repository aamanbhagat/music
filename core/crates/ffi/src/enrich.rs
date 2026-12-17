//! Artwork, loudness and lyrics: what is added to songs after they arrive.

use crate::{CadenceCore, CoreError, LoudnessResult, LyricsInfo, Track};
use cadence_db::Library;
use cadence_ingest::Engine;
use cadence_media::loudness;
use cadence_model as model;
use std::sync::atomic::{AtomicBool, Ordering};
use std::sync::{Arc, Mutex};

type Result<T> = std::result::Result<T, CoreError>;

/// Only one artwork pass at a time.
static FILLING_ART: AtomicBool = AtomicBool::new(false);

/// Measures how loud a song is. The app decodes the audio and passes the
/// samples in, in pieces.
#[derive(uniffi::Object)]
pub struct LoudnessMeter {
    inner: Mutex<loudness::LoudnessMeter>,
}

#[uniffi::export]
impl LoudnessMeter {
    #[uniffi::constructor]
    pub fn new(channels: u32, sample_rate: u32) -> Result<Arc<Self>> {
        let inner =
            loudness::LoudnessMeter::new(channels, sample_rate).ok_or_else(|| CoreError::Io {
                message: format!("cannot measure {channels} channels at {sample_rate} Hz"),
            })?;
        Ok(Arc::new(LoudnessMeter {
            inner: Mutex::new(inner),
        }))
    }

    /// Interleaved samples (`L R L R …`), as 32-bit floats.
    pub fn add(&self, samples: Vec<f32>) {
        if let Ok(mut meter) = self.inner.lock() {
            meter.add(&samples);
        }
    }

    /// The result, or `None` for silence or too little audio.
    pub fn finish(&self) -> Option<LoudnessResult> {
        let meter = self.inner.lock().ok()?;
        meter.finish().map(|l| LoudnessResult {
            lufs: l.lufs,
            peak: l.peak,
        })
    }
}

#[uniffi::export]
impl CadenceCore {
    // ---- loudness ---------------------------------------------------------

    /// Songs not measured yet, newest first.
    pub fn tracks_needing_loudness(&self, limit: i64) -> Result<Vec<Track>> {
        Ok(self
            .lib()
            .tracks_needing_loudness(limit)?
            .into_iter()
            .map(Into::into)
            .collect())
    }

    pub fn set_loudness(&self, track_id: String, lufs: f64, peak: f64) -> Result<()> {
        if !lufs.is_finite() || !peak.is_finite() || peak < 0.0 {
            return Err(CoreError::Io {
                message: "not a loudness measurement".into(),
            });
        }
        self.lib().set_loudness(&track_id, lufs, peak)?;
        Ok(())
    }

    // ---- lyrics -----------------------------------------------------------

    /// A song's lyrics. `None` when nobody has looked them up yet; empty
    /// lines and no text when they were looked up and not found.
    pub fn lyrics(&self, track_id: String) -> Result<Option<LyricsInfo>> {
        Ok(self.lib().lyrics(&track_id)?.map(Into::into))
    }

    /// Keep lyrics found for a song. With no `synced` and no `plain` (and
    /// not instrumental) it records that nothing was found.
    pub fn store_lyrics(
        &self,
        track_id: String,
        synced: Option<String>,
        plain: Option<String>,
        instrumental: bool,
        source: Option<String>,
    ) -> Result<()> {
        let lyrics = model::Lyrics {
            synced: synced.filter(|s| !s.trim().is_empty()),
            plain: plain.filter(|s| !s.trim().is_empty()),
            instrumental,
            source,
            updated_at: model::now_ms(),
        };
        self.lib().set_lyrics(&track_id, &lyrics)?;
        self.shared.notify_library();
        Ok(())
    }

    /// Forget a song's lyrics so they are searched for again.
    pub fn forget_lyrics(&self, track_id: String) -> Result<()> {
        self.lib().forget_lyrics(&track_id)?;
        self.shared.notify_library();
        Ok(())
    }

    /// Songs nobody has looked up lyrics for, newest first.
    pub fn tracks_needing_lyrics(&self, limit: i64) -> Result<Vec<Track>> {
        Ok(self
            .lib()
            .tracks_needing_lyrics(limit)?
            .into_iter()
            .map(Into::into)
            .collect())
    }

    // ---- artwork ----------------------------------------------------------

    /// Fetch pictures for up to `limit` songs that were downloaded without
    /// one (Mac only; uses the downloader). Returns how many got one. Takes
    /// a while, so call it off the main thread.
    pub fn fill_missing_artwork(&self, limit: i64) -> Result<u32> {
        if FILLING_ART.swap(true, Ordering::SeqCst) {
            return Ok(0);
        }
        struct Reset;
        impl Drop for Reset {
            fn drop(&mut self) {
                FILLING_ART.store(false, Ordering::SeqCst);
            }
        }
        let _reset = Reset;
        // Its own connection, so the app stays responsive meanwhile.
        let mut lib = Library::open(self.shared.paths.database())?;
        let fetcher = self.shared.fetcher();
        let added = Engine::new(&mut lib, &self.shared.paths, &fetcher)
            .fill_missing_art(limit, &|| false)?;
        if added > 0 {
            self.shared.notify_library();
        }
        Ok(added as u32)
    }

    // ---- storage limit (phone) ---------------------------------------------

    /// The most this phone keeps from the computer, in bytes; `None` for
    /// no limit.
    pub fn sync_storage_limit(&self) -> Result<Option<i64>> {
        Ok(cadence_sync::load_storage_limit(&self.lib())
            .map_err(|e| CoreError::Sync {
                message: e.to_string(),
            })?
            .map(|b| b.min(i64::MAX as u64) as i64))
    }

    pub fn set_sync_storage_limit(&self, bytes: Option<i64>) -> Result<()> {
        let limit = bytes.map(|b| b.max(0) as u64);
        cadence_sync::save_storage_limit(&self.lib(), limit).map_err(|e| CoreError::Sync {
            message: e.to_string(),
        })
    }
}
