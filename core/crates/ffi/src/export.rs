//! Taking songs out of the library for backups: single files into a
//! folder, or many into one zip. Songs leave exactly as they are kept.

use crate::{CadenceCore, CoreError, Shared};
use cadence_db::Library;
use cadence_ingest::{export_file, ZipExport};
use std::path::Path;
use std::sync::{Arc, Mutex};

type Result<T> = std::result::Result<T, CoreError>;

fn find(library: &Mutex<Library>, id: &str) -> Result<cadence_model::Track> {
    library
        .lock()
        .unwrap_or_else(|poisoned| poisoned.into_inner())
        .track(id)?
        .ok_or_else(|| CoreError::NotFound {
            message: "that song is no longer in the library".into(),
        })
}

/// A zip being filled with songs. Add them one at a time (so a progress
/// bar can follow), then finish; or cancel to leave nothing behind.
#[derive(uniffi::Object)]
pub struct ZipExporter {
    shared: Arc<Shared>,
    library: Arc<Mutex<Library>>,
    zip: Mutex<Option<ZipExport>>,
}

#[uniffi::export]
impl ZipExporter {
    /// Add a song; returns where it went inside the zip. A song that
    /// cannot be read is an error for that song only.
    pub fn add(&self, track_id: String) -> Result<String> {
        let track = find(&self.library, &track_id)?;
        let mut zip = self.zip.lock().unwrap_or_else(|p| p.into_inner());
        let zip = zip.as_mut().ok_or_else(|| CoreError::Io {
            message: "the backup was already finished or cancelled".into(),
        })?;
        Ok(zip.add(&self.shared.paths, &track)?)
    }

    /// How many songs are in the zip so far.
    pub fn count(&self) -> u32 {
        self.zip
            .lock()
            .unwrap_or_else(|p| p.into_inner())
            .as_ref()
            .map_or(0, |z| z.count() as u32)
    }

    /// Close the zip and put it at its final name; returns its path.
    pub fn finish(&self) -> Result<String> {
        let zip = self
            .zip
            .lock()
            .unwrap_or_else(|p| p.into_inner())
            .take()
            .ok_or_else(|| CoreError::Io {
                message: "the backup was already finished or cancelled".into(),
            })?;
        Ok(zip.finish()?.to_string_lossy().into_owned())
    }

    /// Stop and remove the half-made zip.
    pub fn cancel(&self) {
        // Dropping an unfinished export removes its partial file.
        self.zip.lock().unwrap_or_else(|p| p.into_inner()).take();
    }
}

#[uniffi::export]
impl CadenceCore {
    /// Copy one song into `folder` as `Artist - Title.ext`, in the format it
    /// is kept in, never replacing a file that is already there. Returns
    /// the path of the file written.
    pub fn export_track(&self, track_id: String, folder: String) -> Result<String> {
        let track = find(&self.library, &track_id)?;
        let written = export_file(&self.shared.paths, &track, Path::new(&folder))?;
        Ok(written.to_string_lossy().into_owned())
    }

    /// Start a zip at `path`; songs are added with `ZipExporter.add`.
    pub fn begin_zip_export(&self, path: String) -> Result<Arc<ZipExporter>> {
        Ok(Arc::new(ZipExporter {
            shared: self.shared.clone(),
            library: self.library.clone(),
            zip: Mutex::new(Some(ZipExport::create(Path::new(&path))?)),
        }))
    }
}
