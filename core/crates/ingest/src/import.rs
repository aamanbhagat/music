//! Bringing in music that is already on the computer: single files or whole
//! folders. Files are copied into the library, so it stays self-contained
//! and the originals are never touched.

use std::io::Read;
use std::path::{Path, PathBuf};
use std::sync::{Mutex, MutexGuard};

use cadence_media::tags::AudioInfo;
use cadence_meta::RawMeta;
use cadence_model::*;
use sha2::{Digest, Sha256};

use crate::{move_file, store_art, IngestError, LibraryPaths};
use cadence_db::Library;

/// What happened to one file.
#[derive(Debug, Clone, PartialEq)]
pub enum ImportOutcome {
    Added(Box<Track>),
    /// The same file (byte for byte) was imported before.
    AlreadyInLibrary(Box<Track>),
    /// A format that cannot be played on Apple devices, with the reason.
    Unsupported(String),
    /// The file could not be read.
    Failed(String),
}

/// The music files found under some folders and files.
#[derive(Debug, Clone, Default, PartialEq)]
pub struct ImportScan {
    pub files: Vec<PathBuf>,
}

/// Folders that are never music, however many audio files they hold.
fn is_skipped_dir(name: &str) -> bool {
    name.starts_with('.') || name == "__MACOSX" || name.eq_ignore_ascii_case("node_modules")
}

/// Every music file at or under `roots`, in a steady order (folder by
/// folder, album order within each). Hidden files and folders are left out,
/// and a folder reached twice is read once.
pub fn scan_for_music(roots: &[PathBuf]) -> ImportScan {
    let mut files = Vec::new();
    let mut seen_dirs = std::collections::HashSet::new();
    for root in roots {
        walk(root, true, &mut files, &mut seen_dirs);
    }
    let mut seen = std::collections::HashSet::new();
    files.retain(|f| seen.insert(f.clone()));
    ImportScan { files }
}

fn walk(
    path: &Path,
    explicit: bool,
    out: &mut Vec<PathBuf>,
    seen_dirs: &mut std::collections::HashSet<PathBuf>,
) {
    let name = path.file_name().and_then(|n| n.to_str()).unwrap_or("");
    // A file or folder picked by name is taken as asked; hidden ones are
    // only skipped when found by looking inside a folder.
    if !explicit && is_skipped_dir(name) {
        return;
    }
    let Ok(meta) = std::fs::metadata(path) else {
        return;
    };
    if meta.is_dir() {
        // The same folder through two routes (a link back up the tree) is
        // read once.
        let real = std::fs::canonicalize(path).unwrap_or_else(|_| path.to_path_buf());
        if !seen_dirs.insert(real) {
            return;
        }
        let Ok(entries) = std::fs::read_dir(path) else {
            return;
        };
        let mut children: Vec<PathBuf> = entries.filter_map(|e| e.ok().map(|e| e.path())).collect();
        children.sort_by_key(|p| natural_key(p));
        for child in children {
            walk(&child, false, out, seen_dirs);
        }
    } else if meta.is_file() && cadence_media::is_importable(path) {
        out.push(path.to_path_buf());
    }
}

/// Sorts `2 - b.mp3` before `10 - a.mp3`: runs of digits compare as numbers.
fn natural_key(path: &Path) -> Vec<(u8, String, u64)> {
    let name = path
        .file_name()
        .and_then(|n| n.to_str())
        .unwrap_or("")
        .to_lowercase();
    let mut key = Vec::new();
    let mut chars = name.chars().peekable();
    while let Some(&c) = chars.peek() {
        if c.is_ascii_digit() {
            let mut digits = String::new();
            while let Some(&d) = chars.peek() {
                if !d.is_ascii_digit() {
                    break;
                }
                digits.push(d);
                chars.next();
            }
            key.push((0, String::new(), digits.parse().unwrap_or(u64::MAX)));
        } else {
            let mut text = String::new();
            while let Some(&d) = chars.peek() {
                if d.is_ascii_digit() {
                    break;
                }
                text.push(d);
                chars.next();
            }
            key.push((1, text, 0));
        }
    }
    key
}

fn sha256_hex(path: &Path) -> std::io::Result<String> {
    let mut file = std::fs::File::open(path)?;
    let mut hasher = Sha256::new();
    let mut buf = vec![0u8; 1 << 16];
    loop {
        let n = file.read(&mut buf)?;
        if n == 0 {
            break;
        }
        hasher.update(&buf[..n]);
    }
    Ok(hasher
        .finalize()
        .iter()
        .map(|b| format!("{b:02x}"))
        .collect())
}

fn is_container_to_repackage(path: &Path) -> bool {
    path.extension().and_then(|e| e.to_str()).is_some_and(|e| {
        ["opus", "ogg", "oga", "webm", "weba", "mka"]
            .iter()
            .any(|x| e.eq_ignore_ascii_case(x))
    })
}

/// The extension a copied file is stored under, from what it really is.
fn stored_extension(codec: &str, source: &Path) -> &'static str {
    let ext = source
        .extension()
        .and_then(|e| e.to_str())
        .unwrap_or("")
        .to_ascii_lowercase();
    match codec {
        "mp3" => "mp3",
        "flac" => "flac",
        "wav" => "wav",
        "aiff" => {
            if ext == "aif" {
                "aif"
            } else {
                "aiff"
            }
        }
        "aac" if ext == "aac" => "aac",
        _ => "m4a",
    }
}

/// Folder pictures that most music collections keep next to the songs.
fn folder_picture(dir: &Path) -> Option<PathBuf> {
    const NAMES: &[&str] = &["cover", "folder", "front", "album", "albumart", "artwork"];
    const EXTS: &[&str] = &["jpg", "jpeg", "png"];
    for name in NAMES {
        for ext in EXTS {
            let candidate = dir.join(format!("{name}.{ext}"));
            if candidate.is_file() {
                return Some(candidate);
            }
            let upper = dir.join(format!("{}.{ext}", capitalise(name)));
            if upper.is_file() {
                return Some(upper);
            }
        }
    }
    None
}

fn capitalise(s: &str) -> String {
    let mut c = s.chars();
    c.next()
        .map(|f| f.to_uppercase().collect::<String>() + c.as_str())
        .unwrap_or_default()
}

fn is_caf(path: &Path) -> bool {
    path.extension()
        .and_then(|e| e.to_str())
        .is_some_and(|e| e.eq_ignore_ascii_case("caf"))
}

fn locked(library: &Mutex<Library>) -> MutexGuard<'_, Library> {
    // A panic while holding the lock leaves the connection usable.
    library
        .lock()
        .unwrap_or_else(|poisoned| poisoned.into_inner())
}

/// Import one file into the library. Problems with the file itself are an
/// outcome; only a broken library is an error. The library is locked only
/// for the moments it is read or written, not while a big file is hashed
/// and copied, so the rest of the app stays responsive.
pub fn import_file(
    library: &Mutex<Library>,
    paths: &LibraryPaths,
    src: &Path,
) -> Result<ImportOutcome, IngestError> {
    let hash = match sha256_hex(src) {
        Ok(h) => h,
        Err(e) => {
            return Ok(ImportOutcome::Failed(format!(
                "could not read the file: {e}"
            )))
        }
    };
    if let Some(existing) = locked(library).track_by_source(Provider::Local, &hash)? {
        return Ok(ImportOutcome::AlreadyInLibrary(Box::new(existing)));
    }

    let id = new_id();
    let work_dir = paths.tmp_dir().join(format!("import-{id}"));
    let _ = std::fs::remove_dir_all(&work_dir);
    std::fs::create_dir_all(&work_dir)?;
    let result = import_into(library, paths, src, &hash, &id, &work_dir);
    let _ = std::fs::remove_dir_all(&work_dir);
    result
}

fn import_into(
    library: &Mutex<Library>,
    paths: &LibraryPaths,
    src: &Path,
    hash: &str,
    id: &str,
    work_dir: &Path,
) -> Result<ImportOutcome, IngestError> {
    // 1. Find out what the file is, and get a playable file ready.
    let (info, staged, ext): (AudioInfo, PathBuf, &'static str) = if is_container_to_repackage(src)
    {
        let caf = work_dir.join("audio.caf");
        match cadence_media::remux_to_caf(src, &caf) {
            Ok(done) => {
                let mut info = cadence_media::read_tags_only(src).unwrap_or_default();
                info.codec = "opus".into();
                info.duration_ms = done.duration_ms;
                info.sample_rate_hz = Some(48_000);
                info.bitrate_kbps = None;
                (info, caf, "caf")
            }
            Err(cadence_media::MediaError::Unsupported(why)) => {
                return Ok(ImportOutcome::Unsupported(why))
            }
            Err(cadence_media::MediaError::NotThisFormat | cadence_media::MediaError::NoAudio) => {
                // Ogg that is not Opus gets the clearer explanation.
                return Ok(match cadence_media::probe_audio(src) {
                    Err(cadence_media::MediaError::Unsupported(why)) => {
                        ImportOutcome::Unsupported(why)
                    }
                    _ => ImportOutcome::Failed("no playable audio in this file".into()),
                });
            }
            Err(e) => return Ok(ImportOutcome::Failed(e.to_string())),
        }
    } else if is_caf(src) {
        // A CAF file with Opus in it, such as one Cadence exported: already
        // in the form the library keeps, so it is copied as it is.
        match cadence_media::probe_caf(src) {
            Ok(info) => (info, src.to_path_buf(), "caf"),
            Err(cadence_media::MediaError::Unsupported(why)) => {
                return Ok(ImportOutcome::Unsupported(why))
            }
            Err(_) => {
                return Ok(ImportOutcome::Failed(
                    "no playable audio in this file".into(),
                ))
            }
        }
    } else {
        match cadence_media::probe_audio(src) {
            Ok(info) => {
                let ext = stored_extension(&info.codec, src);
                (info, src.to_path_buf(), ext)
            }
            Err(cadence_media::MediaError::Unsupported(why)) => {
                return Ok(ImportOutcome::Unsupported(why))
            }
            Err(cadence_media::MediaError::NotThisFormat) => {
                return Ok(ImportOutcome::Failed(
                    "this does not look like an audio file".into(),
                ))
            }
            Err(e) => return Ok(ImportOutcome::Failed(e.to_string())),
        }
    };

    // 2. Put it in the library.
    let shard = &id[id.len() - 2..];
    let rel_path = format!("media/{shard}/{id}.{ext}");
    let dest = paths.absolute(&rel_path);
    std::fs::create_dir_all(dest.parent().expect("media path has a parent"))?;
    // Copy beside the destination first, so a half-copied file is never
    // mistaken for a song.
    let partial = dest.with_extension(format!("{ext}.part"));
    if staged == src {
        if let Err(e) = std::fs::copy(&staged, &partial) {
            let _ = std::fs::remove_file(&partial);
            return Ok(ImportOutcome::Failed(format!(
                "could not copy the file: {e}"
            )));
        }
    } else if let Err(e) = move_file(&staged, &partial) {
        let _ = std::fs::remove_file(&partial);
        return Ok(ImportOutcome::Failed(format!(
            "could not store the file: {e}"
        )));
    }
    std::fs::rename(&partial, &dest)?;
    let file_bytes = std::fs::metadata(&dest)?.len() as i64;

    // 3. Names: the file's tags, else the file's name ("Artist - Title").
    let stem = src
        .file_stem()
        .and_then(|s| s.to_str())
        .unwrap_or("")
        .to_string();
    let named = cadence_meta::clean(&RawMeta {
        title: stem,
        ..RawMeta::default()
    });
    let title = info.title.clone().unwrap_or(named.title);
    let artist = info
        .artist
        .clone()
        .or_else(|| info.album_artist.clone())
        .unwrap_or(named.artist);

    // 4. A picture: the one inside the file, else one beside it.
    let art_rel_path = {
        let embedded = info.picture.as_ref().and_then(|bytes| {
            let tmp = work_dir.join("cover.bin");
            std::fs::write(&tmp, bytes).ok()?;
            store_art(paths, id, &tmp)
        });
        embedded.or_else(|| {
            let dir = src.parent()?;
            let picture = folder_picture(dir)?;
            let tmp = work_dir.join("folder.bin");
            std::fs::copy(picture, &tmp).ok()?;
            store_art(paths, id, &tmp)
        })
    };

    // Lossless files list no bitrate; work one out from size and length.
    let bitrate_kbps = info
        .bitrate_kbps
        .or_else(|| (info.duration_ms > 0).then(|| (file_bytes * 8 / info.duration_ms) as i32));

    let track = Track {
        id: id.to_string(),
        title,
        artist,
        album: info.album,
        album_artist: info.album_artist,
        year: info.year,
        track_no: info.track_no,
        duration_ms: info.duration_ms,
        codec: info.codec,
        bitrate_kbps,
        sample_rate_hz: info.sample_rate_hz,
        rel_path,
        file_bytes,
        art_rel_path,
        favourite: false,
        play_count: 0,
        last_played_at: None,
        added_at: now_ms(),
        source: Some(Source {
            provider: Provider::Local,
            provider_id: hash.to_string(),
            // Not the file's path: where it came from is nobody's business.
            url: format!("local:{hash}"),
        }),
        // What the file's own tags say is kept as it is.
        meta_locked: true,
        loudness_lufs: None,
        peak: None,
        lyrics_at: None,
        trim_start_ms: None,
        trim_end_ms: None,
    };
    let inserted = locked(library).insert_track(&track);
    if let Err(e) = inserted {
        let _ = std::fs::remove_file(&dest);
        if let Some(art) = &track.art_rel_path {
            let _ = std::fs::remove_file(paths.absolute(art));
        }
        // The same file arrived through another route in the meantime.
        if let Some(existing) = locked(library).track_by_source(Provider::Local, hash)? {
            return Ok(ImportOutcome::AlreadyInLibrary(Box::new(existing)));
        }
        return Err(e.into());
    }
    Ok(ImportOutcome::Added(Box::new(track)))
}
