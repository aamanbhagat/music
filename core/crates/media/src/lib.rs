//! Audio container handling.
//!
//! The one job so far: repackage the Opus audio YouTube serves (in WebM)
//! into CAF, which Apple's audio stack plays natively. The compressed audio
//! is copied bit for bit — no decoding, no re-encoding, no quality loss.

pub mod caf;
pub mod loudness;
pub mod ogg;
pub mod opus;
pub mod tags;
pub mod webm;

pub use caf::{caf_info_tail, read_caf_opus, read_caf_tags, write_caf_opus, CafOpus, CafTags};
pub use ogg::read_ogg_opus;
pub use opus::OpusStream;
pub use tags::{is_importable, probe_audio, probe_caf, read_tags_only, AudioInfo};
pub use webm::read_webm_opus;

use std::io::Write;
use std::path::Path;

#[derive(Debug, Clone, PartialEq, thiserror::Error)]
pub enum MediaError {
    /// The file is some other container entirely.
    #[error("not a file of the expected format")]
    NotThisFormat,
    #[error("no Opus audio found")]
    NoAudio,
    #[error("unsupported: {0}")]
    Unsupported(String),
    #[error("damaged file: {0}")]
    Malformed(String),
    #[error("file error: {0}")]
    Io(String),
}

impl From<std::io::Error> for MediaError {
    fn from(e: std::io::Error) -> Self {
        MediaError::Io(e.to_string())
    }
}

/// Facts about a repackaged file.
#[derive(Debug, Clone, PartialEq)]
pub struct Remuxed {
    pub channels: u8,
    pub packet_count: usize,
    /// Exact playable length.
    pub duration_ms: i64,
    pub file_bytes: u64,
    /// Gain the source asked players to apply, in dB (normally 0).
    pub output_gain_db: f32,
}

/// Repackage the Opus track of the WebM file at `src` into a CAF file at
/// `dst`. `dst` is only left behind when the whole file was written.
pub fn remux_webm_to_caf(src: &Path, dst: &Path) -> Result<Remuxed, MediaError> {
    remux_to_caf(src, dst)
}

/// Like [`remux_webm_to_caf`], and also accepts Opus in an Ogg file
/// (`.opus`): the container is recognised from the file's first bytes.
pub fn remux_to_caf(src: &Path, dst: &Path) -> Result<Remuxed, MediaError> {
    let data = std::fs::read(src)?;
    let stream = if ogg::looks_like_ogg(&data) {
        read_ogg_opus(&data)?
    } else {
        read_webm_opus(&data)?
    };
    drop(data);
    let (valid_frames, _, _) = stream.frame_layout()?;

    let result = (|| -> Result<u64, MediaError> {
        let mut out = std::io::BufWriter::new(std::fs::File::create(dst)?);
        write_caf_opus(&stream, &mut out)?;
        out.flush()?;
        let file = out
            .into_inner()
            .map_err(|e| MediaError::Io(e.to_string()))?;
        file.sync_all()?;
        Ok(file.metadata()?.len())
    })();
    let file_bytes = match result {
        Ok(n) => n,
        Err(e) => {
            let _ = std::fs::remove_file(dst);
            return Err(e);
        }
    };

    Ok(Remuxed {
        channels: stream.channels,
        packet_count: stream.packets.len(),
        duration_ms: (valid_frames as f64 * 1000.0 / opus::OPUS_RATE as f64).round() as i64,
        file_bytes,
        output_gain_db: stream.output_gain_db,
    })
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn remuxes_a_file_on_disk() {
        let dir = tempfile::tempdir().unwrap();
        let src = dir.path().join("in.webm");
        let dst = dir.path().join("out.caf");
        std::fs::write(&src, webm::tests::sample_file()).unwrap();

        let info = remux_webm_to_caf(&src, &dst).unwrap();
        assert_eq!(info.packet_count, 4);
        assert_eq!(info.channels, 2);
        assert_eq!(info.duration_ms, 69); // 3288 frames at 48 kHz
        assert_eq!(info.file_bytes, std::fs::metadata(&dst).unwrap().len());

        let caf = read_caf_opus(&std::fs::read(&dst).unwrap()).unwrap();
        let original = read_webm_opus(&std::fs::read(&src).unwrap()).unwrap();
        assert_eq!(caf.packets, original.packets);
        assert_eq!(caf.duration_ms(), info.duration_ms);
    }

    #[test]
    fn remuxes_an_ogg_opus_file_without_touching_the_audio() {
        let dir = tempfile::tempdir().unwrap();
        let src = dir.path().join("in.opus");
        let dst = dir.path().join("out.caf");
        std::fs::write(&src, ogg::tests::sample_file()).unwrap();

        let info = remux_to_caf(&src, &dst).unwrap();
        assert_eq!(info.packet_count, 3);
        assert_eq!(info.channels, 2);
        assert_eq!(info.duration_ms, 52); // 2500 frames at 48 kHz
        let caf = read_caf_opus(&std::fs::read(&dst).unwrap()).unwrap();
        let original = read_ogg_opus(&std::fs::read(&src).unwrap()).unwrap();
        assert_eq!(caf.packets, original.packets);
    }

    #[test]
    fn failure_leaves_no_partial_output() {
        let dir = tempfile::tempdir().unwrap();
        let src = dir.path().join("in.webm");
        let dst = dir.path().join("out.caf");
        std::fs::write(&src, b"this is not a webm file").unwrap();
        assert_eq!(
            remux_webm_to_caf(&src, &dst).unwrap_err(),
            MediaError::NotThisFormat
        );
        assert!(!dst.exists());
        assert!(matches!(
            remux_webm_to_caf(&dir.path().join("missing"), &dst),
            Err(MediaError::Io(_))
        ));
    }
}
