//! Taking music back out of the library, for backups: single files, or a
//! zip of the whole collection.
//!
//! Songs leave exactly as the library keeps them: the audio file is copied
//! byte for byte, with no conversion. Songs kept as Opus in a CAF file also
//! get their title, artist and album written after the audio (a CAF `info`
//! chunk), so a file on its own still says what it is, and importing it
//! again restores those names.

use std::collections::HashSet;
use std::fs::File;
use std::io::{BufWriter, Write};
use std::path::{Path, PathBuf};

use cadence_media::{caf_info_tail, CafTags};
use cadence_model::Track;
use zip::write::SimpleFileOptions;
use zip::{CompressionMethod, ZipWriter};

use crate::{IngestError, LibraryPaths};

/// The folder everything is placed in inside a zip, so unpacking it does
/// not scatter artists across the current folder.
pub const ZIP_ROOT: &str = "Cadence Music";

/// Beyond this a zip entry needs the 64-bit form.
const BIG_FILE: u64 = 3_900_000_000;

/// A piece of a file name that is safe on every system: no separators or
/// other characters that Windows or macOS refuse, no leading dots, and not
/// absurdly long.
fn clean_component(text: &str, fallback: &str) -> String {
    let replaced: String = text
        .chars()
        .map(|c| match c {
            '/' | '\\' | ':' | '*' | '?' | '"' | '<' | '>' | '|' => '-',
            c if c.is_control() => ' ',
            c => c,
        })
        .collect();
    let trimmed: String = replaced
        .trim_matches(|c: char| c.is_whitespace() || c == '.')
        .chars()
        .take(100)
        .collect();
    let trimmed = trimmed.trim_end_matches(|c: char| c.is_whitespace() || c == '.');
    if trimmed.is_empty() {
        fallback.to_string()
    } else {
        trimmed.to_string()
    }
}

/// The extension the song is stored under (`caf`, `m4a`, `mp3`…).
fn extension(track: &Track) -> String {
    Path::new(&track.rel_path)
        .extension()
        .and_then(|e| e.to_str())
        .unwrap_or("m4a")
        .to_ascii_lowercase()
}

/// `Artist - Title.ext`, the name of a song exported on its own.
pub fn file_name(track: &Track) -> String {
    let artist = clean_component(&track.artist, "");
    let title = clean_component(&track.title, "Untitled");
    let stem = if artist.is_empty() {
        title
    } else {
        format!("{artist} - {title}")
    };
    format!("{stem}.{}", extension(track))
}

/// Where a song goes inside the zip: `Cadence Music/Artist/Album/07 Title.ext`.
/// Folders by artist and album put a restored collection back in order.
pub fn zip_path(track: &Track) -> String {
    let artist = clean_component(
        track.album_artist.as_deref().unwrap_or(&track.artist),
        "Unknown artist",
    );
    let title = clean_component(&track.title, "Untitled");
    let numbered = match track.track_no.filter(|n| *n > 0) {
        Some(n) => format!("{n:02} {title}"),
        None => title,
    };
    let ext = extension(track);
    match track.album.as_deref().map(|a| clean_component(a, "")) {
        Some(album) if !album.is_empty() => {
            format!("{ZIP_ROOT}/{artist}/{album}/{numbered}.{ext}")
        }
        _ => format!("{ZIP_ROOT}/{artist}/{numbered}.{ext}"),
    }
}

/// `name` with ` (2)`, ` (3)`… added before the extension until `taken`
/// no longer contains it.
fn unique(name: &str, taken: impl Fn(&str) -> bool) -> String {
    if !taken(name) {
        return name.to_string();
    }
    let (stem, ext) = match name.rfind('.') {
        Some(dot) if dot > 0 => (&name[..dot], &name[dot..]),
        _ => (name, ""),
    };
    (2..)
        .map(|n| format!("{stem} ({n}){ext}"))
        .find(|candidate| !taken(candidate))
        .expect("an unused name exists")
}

fn tags(track: &Track) -> CafTags {
    CafTags {
        title: Some(track.title.clone()),
        artist: Some(track.artist.clone()),
        album: track.album.clone(),
        year: track.year,
        track_no: track.track_no,
    }
}

/// Everything that makes up the exported file, read before anything is
/// written, so a missing file fails cleanly.
struct Prepared {
    source: PathBuf,
    /// Bytes to add after the file's own (a CAF `info` chunk).
    tail: Vec<u8>,
    bytes: u64,
}

fn prepare(paths: &LibraryPaths, track: &Track) -> Result<Prepared, IngestError> {
    let source = paths.absolute(&track.rel_path);
    let bytes = std::fs::metadata(&source)?.len();
    let tail = if extension(track) == "caf" {
        // Only the start and end of a CAF file matter, but the files are a
        // few megabytes, so reading it whole is simplest.
        let data = std::fs::read(&source)?;
        caf_info_tail(&data, &tags(track)).unwrap_or_default()
    } else {
        Vec::new()
    };
    Ok(Prepared {
        source,
        bytes: bytes + tail.len() as u64,
        tail,
    })
}

fn copy_out(prepared: &Prepared, out: &mut impl Write) -> Result<(), IngestError> {
    let mut file = File::open(&prepared.source)?;
    std::io::copy(&mut file, out)?;
    out.write_all(&prepared.tail)?;
    Ok(())
}

/// Copy one song into `folder` as `Artist - Title.ext`, never replacing a
/// file that is already there. Returns the file written.
pub fn export_file(
    paths: &LibraryPaths,
    track: &Track,
    folder: &Path,
) -> Result<PathBuf, IngestError> {
    let prepared = prepare(paths, track)?;
    std::fs::create_dir_all(folder)?;
    let name = unique(&file_name(track), |n| folder.join(n).exists());
    let dest = folder.join(&name);
    let partial = folder.join(format!(".{name}.part"));
    let written = (|| -> Result<(), IngestError> {
        let mut out = BufWriter::new(File::create(&partial)?);
        copy_out(&prepared, &mut out)?;
        out.flush()?;
        Ok(())
    })();
    if let Err(e) = written {
        let _ = std::fs::remove_file(&partial);
        return Err(e);
    }
    std::fs::rename(&partial, &dest)?;
    Ok(dest)
}

/// A zip being filled with songs, one at a time. It is written beside its
/// final name and only moved into place by [`ZipExport::finish`], so a
/// stopped or failed backup never leaves a broken zip behind.
pub struct ZipExport {
    zip: Option<ZipWriter<BufWriter<File>>>,
    partial: PathBuf,
    dest: PathBuf,
    used: HashSet<String>,
    count: usize,
}

impl ZipExport {
    pub fn create(dest: &Path) -> Result<ZipExport, IngestError> {
        let name = dest
            .file_name()
            .map(|n| n.to_string_lossy().into_owned())
            .unwrap_or_else(|| "export.zip".into());
        let partial = dest.with_file_name(format!(".{name}.part"));
        let file = File::create(&partial)?;
        Ok(ZipExport {
            zip: Some(ZipWriter::new(BufWriter::new(file))),
            partial,
            dest: dest.to_path_buf(),
            used: HashSet::new(),
            count: 0,
        })
    }

    /// Add one song. Returns its path inside the zip. A song that cannot
    /// be read is an error for that song alone; the zip carries on.
    pub fn add(&mut self, paths: &LibraryPaths, track: &Track) -> Result<String, IngestError> {
        let prepared = prepare(paths, track)?;
        let name = unique(&zip_path(track), |n| self.used.contains(&n.to_lowercase()));
        let zip = self.zip.as_mut().ok_or_else(|| {
            IngestError::Io(std::io::Error::other("the zip has already been finished"))
        })?;
        // Audio is already compressed, so it is stored as it is.
        let options = SimpleFileOptions::default()
            .compression_method(CompressionMethod::Stored)
            .large_file(prepared.bytes >= BIG_FILE);
        zip.start_file(name.as_str(), options)
            .map_err(|e| IngestError::Io(std::io::Error::other(e)))?;
        copy_out(&prepared, zip)?;
        self.used.insert(name.to_lowercase());
        self.count += 1;
        Ok(name)
    }

    /// How many songs are in it so far.
    pub fn count(&self) -> usize {
        self.count
    }

    /// Close the zip and put it at its final name.
    pub fn finish(mut self) -> Result<PathBuf, IngestError> {
        let zip = self.zip.take().ok_or_else(|| {
            IngestError::Io(std::io::Error::other("the zip has already been finished"))
        })?;
        let mut file = zip
            .finish()
            .map_err(|e| IngestError::Io(std::io::Error::other(e)))?;
        file.flush()?;
        drop(file);
        std::fs::rename(&self.partial, &self.dest)?;
        Ok(self.dest.clone())
    }
}

impl Drop for ZipExport {
    fn drop(&mut self) {
        // Not finished: stopped, or failed. Leave nothing half-written.
        if self.zip.is_some() {
            self.zip = None;
            let _ = std::fs::remove_file(&self.partial);
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn track(artist: &str, title: &str, album: Option<&str>, no: Option<i32>, rel: &str) -> Track {
        Track {
            id: "id".into(),
            title: title.into(),
            artist: artist.into(),
            album: album.map(Into::into),
            album_artist: None,
            year: None,
            track_no: no,
            duration_ms: 1000,
            codec: "opus".into(),
            bitrate_kbps: None,
            sample_rate_hz: None,
            rel_path: rel.into(),
            file_bytes: 0,
            art_rel_path: None,
            favourite: false,
            play_count: 0,
            last_played_at: None,
            added_at: 0,
            source: None,
            meta_locked: false,
            loudness_lufs: None,
            peak: None,
            lyrics_at: None,
            trim_start_ms: None,
            trim_end_ms: None,
        }
    }

    #[test]
    fn names_are_safe_on_every_system() {
        assert_eq!(clean_component("AC/DC: Live?", "x"), "AC-DC- Live-");
        assert_eq!(clean_component("  ..hidden.. ", "x"), "hidden");
        assert_eq!(clean_component("???", "x"), "---");
        assert_eq!(clean_component("   ", "x"), "x");
        assert_eq!(clean_component(&"a".repeat(300), "x").len(), 100);
        assert_eq!(clean_component("tab\there", "x"), "tab here");
    }

    #[test]
    fn a_song_on_its_own_is_named_by_artist_and_title() {
        let t = track(
            "Mira Solène",
            "Paper Lanterns",
            None,
            None,
            "media/ab/x.caf",
        );
        assert_eq!(file_name(&t), "Mira Solène - Paper Lanterns.caf");
        let t = track("", "Loose", None, None, "media/ab/x.MP3");
        assert_eq!(file_name(&t), "Loose.mp3");
    }

    #[test]
    fn zip_paths_follow_artist_and_album() {
        let t = track(
            "Mira",
            "Paper Lanterns",
            Some("Harbour Lights"),
            Some(4),
            "m/x.m4a",
        );
        assert_eq!(
            zip_path(&t),
            "Cadence Music/Mira/Harbour Lights/04 Paper Lanterns.m4a"
        );
        let t = track("Mira", "Single", None, None, "m/x.flac");
        assert_eq!(zip_path(&t), "Cadence Music/Mira/Single.flac");
        let mut t = track("Guest", "Duet", Some("Compilation"), Some(1), "m/x.caf");
        t.album_artist = Some("Various".into());
        assert_eq!(
            zip_path(&t),
            "Cadence Music/Various/Compilation/01 Duet.caf"
        );
    }

    #[test]
    fn repeated_names_get_numbers() {
        let taken = ["a.mp3", "a (2).mp3"];
        assert_eq!(unique("a.mp3", |n| taken.contains(&n)), "a (3).mp3");
        assert_eq!(unique("b.mp3", |n| taken.contains(&n)), "b.mp3");
        assert_eq!(unique("noext", |n| n == "noext"), "noext (2)");
    }
}
