//! What is known about an audio file someone already owns: its format, how
//! long it is, its tags and any picture embedded in it.

use std::fs::File;
use std::path::Path;

use lofty::config::ParseOptions;
use lofty::file::{AudioFile, FileType, TaggedFile, TaggedFileExt};
use lofty::mp4::{Mp4Codec, Mp4File};
use lofty::tag::{Accessor, ItemKey};

use crate::MediaError;

/// Facts about an audio file, read without decoding it.
#[derive(Debug, Clone, PartialEq, Default)]
pub struct AudioInfo {
    /// `mp3`, `aac`, `alac`, `flac`, `wav` or `aiff`.
    pub codec: String,
    pub duration_ms: i64,
    pub bitrate_kbps: Option<i32>,
    pub sample_rate_hz: Option<i32>,
    pub title: Option<String>,
    pub artist: Option<String>,
    pub album: Option<String>,
    pub album_artist: Option<String>,
    pub year: Option<i32>,
    pub track_no: Option<i32>,
    /// The front cover embedded in the file, as it is stored (JPEG, PNG…).
    pub picture: Option<Vec<u8>>,
}

/// The file extensions Cadence tries to import. Whether a file with one of
/// these can really be played is decided by looking inside it.
pub const IMPORT_EXTENSIONS: &[&str] = &[
    "mp3", "m4a", "m4b", "aac", "alac", "flac", "wav", "wave", "aif", "aiff", "aifc", "caf",
    "opus", "ogg", "oga", "webm", "weba", "mka",
];

/// Whether `path` has an extension Cadence tries to import.
pub fn is_importable(path: &Path) -> bool {
    path.extension()
        .and_then(|e| e.to_str())
        .is_some_and(|e| IMPORT_EXTENSIONS.iter().any(|x| e.eq_ignore_ascii_case(x)))
}

fn text(value: Option<impl AsRef<str>>) -> Option<String> {
    value
        .map(|v| v.as_ref().trim().to_string())
        .filter(|v| !v.is_empty())
}

/// Read a CAF file holding Opus, such as one Cadence exported: its length
/// from the packet table and its names from the `info` chunk.
pub fn probe_caf(path: &Path) -> Result<AudioInfo, MediaError> {
    let data = std::fs::read(path).map_err(|e| MediaError::Malformed(e.to_string()))?;
    let caf = crate::read_caf_opus(&data)?;
    let tags = crate::read_caf_tags(&data);
    Ok(AudioInfo {
        codec: "opus".into(),
        duration_ms: caf.duration_ms(),
        bitrate_kbps: None,
        sample_rate_hz: Some(48_000),
        title: tags.title,
        artist: tags.artist,
        album: tags.album,
        year: tags.year,
        track_no: tags.track_no,
        ..AudioInfo::default()
    })
}

/// Read a file Apple's audio stack can play: MP3, AAC, Apple Lossless,
/// FLAC, WAV or AIFF. Other formats (Ogg Vorbis, WMA, APE…) are refused
/// with a reason, since they could be imported but never heard.
pub fn probe_audio(path: &Path) -> Result<AudioInfo, MediaError> {
    let tagged = lofty::read_from_path(path).map_err(|e| {
        if e.is_unknown_format() {
            MediaError::NotThisFormat
        } else {
            MediaError::Malformed(e.to_string())
        }
    })?;

    let file_type = tagged.file_type();
    let codec = match file_type {
        FileType::Mpeg => "mp3",
        FileType::Flac => "flac",
        FileType::Wav => "wav",
        FileType::Aiff => "aiff",
        FileType::Aac => "aac",
        FileType::Mp4 => mp4_codec(path)?,
        FileType::Opus | FileType::Vorbis | FileType::Speex => {
            return Err(MediaError::Unsupported(
                "Ogg audio does not play on Apple devices".into(),
            ))
        }
        other => {
            return Err(MediaError::Unsupported(format!(
                "{other:?} audio does not play on Apple devices"
            )))
        }
    };

    let props = tagged.properties();
    let duration_ms = props.duration().as_millis() as i64;
    if duration_ms <= 0 {
        return Err(MediaError::Malformed("no audio found in the file".into()));
    }
    let mut info = AudioInfo {
        codec: codec.to_string(),
        duration_ms,
        bitrate_kbps: props
            .audio_bitrate()
            .or_else(|| props.overall_bitrate())
            .map(|b| b as i32)
            .filter(|&b| b > 0),
        sample_rate_hz: props.sample_rate().map(|r| r as i32).filter(|&r| r > 0),
        ..AudioInfo::default()
    };
    read_tags(&tagged, &mut info);
    Ok(info)
}

/// Only the tags and cover of a file, whatever its format: for files that
/// are repackaged (Ogg Opus) and so are not played from this file.
pub fn read_tags_only(path: &Path) -> Option<AudioInfo> {
    let tagged = lofty::read_from_path(path).ok()?;
    let mut info = AudioInfo::default();
    read_tags(&tagged, &mut info);
    Some(info)
}

/// MP4 holds several codecs; only AAC and Apple Lossless are playable.
fn mp4_codec(path: &Path) -> Result<&'static str, MediaError> {
    let mut file = File::open(path)?;
    let mp4 = Mp4File::read_from(&mut file, ParseOptions::new())
        .map_err(|e| MediaError::Malformed(e.to_string()))?;
    match mp4.properties().codec() {
        Some(Mp4Codec::ALAC) => Ok("alac"),
        Some(Mp4Codec::AAC) | None => Ok("aac"),
        Some(Mp4Codec::MP3) => Ok("mp3"),
        Some(Mp4Codec::FLAC) => Ok("flac"),
        Some(_) => Err(MediaError::Unsupported(
            "this MPEG-4 audio does not play on Apple devices".into(),
        )),
    }
}

fn read_tags(tagged: &TaggedFile, info: &mut AudioInfo) {
    let Some(tag) = tagged.primary_tag().or_else(|| tagged.first_tag()) else {
        return;
    };
    info.title = text(tag.title());
    info.artist = text(tag.artist());
    info.album = text(tag.album());
    info.album_artist = text(tag.get_string(ItemKey::AlbumArtist));
    info.year = tag.date().map(|d| d.year as i32).filter(|y| *y > 0);
    info.track_no = tag.track().map(|n| n as i32).filter(|n| *n > 0);
    info.picture = tag
        .pictures()
        .iter()
        .find(|p| p.pic_type() == lofty::picture::PictureType::CoverFront)
        .or_else(|| tag.pictures().first())
        .map(|p| p.data().to_vec())
        .filter(|d| !d.is_empty());
}

#[cfg(test)]
mod tests {
    use super::*;

    /// A mono 16-bit WAV of `seconds` of silence.
    pub(crate) fn wav(seconds: u32) -> Vec<u8> {
        let rate = 8_000u32;
        let data_len = rate * 2 * seconds;
        let mut w = b"RIFF".to_vec();
        w.extend((36 + data_len).to_le_bytes());
        w.extend(b"WAVEfmt ");
        w.extend(16u32.to_le_bytes());
        w.extend(1u16.to_le_bytes()); // PCM
        w.extend(1u16.to_le_bytes()); // mono
        w.extend(rate.to_le_bytes());
        w.extend((rate * 2).to_le_bytes());
        w.extend(2u16.to_le_bytes());
        w.extend(16u16.to_le_bytes());
        w.extend(b"data");
        w.extend(data_len.to_le_bytes());
        w.extend(vec![0u8; data_len as usize]);
        w
    }

    #[test]
    fn reads_a_plain_wav() {
        let dir = tempfile::tempdir().unwrap();
        let path = dir.path().join("song.wav");
        std::fs::write(&path, wav(3)).unwrap();
        let info = probe_audio(&path).unwrap();
        assert_eq!(info.codec, "wav");
        assert_eq!(info.duration_ms, 3_000);
        assert_eq!(info.sample_rate_hz, Some(8_000));
        assert_eq!(info.title, None);
        assert!(info.picture.is_none());
    }

    #[test]
    fn refuses_what_is_not_audio() {
        let dir = tempfile::tempdir().unwrap();
        let path = dir.path().join("notes.mp3");
        std::fs::write(&path, b"just some words, nothing to hear").unwrap();
        assert!(probe_audio(&path).is_err());
        assert!(probe_audio(&dir.path().join("missing.mp3")).is_err());
    }

    #[test]
    fn knows_which_files_to_try() {
        assert!(is_importable(Path::new("/music/a.FLAC")));
        assert!(is_importable(Path::new("b.m4a")));
        assert!(!is_importable(Path::new("cover.jpg")));
        assert!(!is_importable(Path::new("README")));
    }
}
