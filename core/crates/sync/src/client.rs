//! The phone's side: send what changed here, then make this library match
//! the computer's.

use crate::auth;
use crate::http::{request, Endpoint, Response};
use crate::pairing::Peer;
use crate::proto::*;
use crate::store::{load_storage_limit, save_sync_summary, SyncSummary, MIRRORED_PLAYLISTS};
use crate::{Result, SyncError};
use cadence_db::Library;
use cadence_model::{now_ms, Lyrics};
use serde::{Deserialize, Serialize};
use std::collections::{HashMap, HashSet};
use std::fs::OpenOptions;
use std::io::Write;
use std::path::{Path, PathBuf};
use std::sync::atomic::{AtomicBool, Ordering};

/// Which songs the phone keeps.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub enum Scope {
    /// Everything on the computer.
    All,
    /// Only the songs in these playlists (by id).
    Playlists(Vec<String>),
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum Phase {
    Connecting,
    Sending,
    Reading,
    Downloading,
    Finishing,
    Done,
}

#[derive(Debug, Clone, PartialEq)]
pub struct Progress {
    pub phase: Phase,
    pub tracks_done: u32,
    pub tracks_total: u32,
    pub bytes_done: u64,
    pub bytes_total: u64,
    /// The song being fetched.
    pub current: Option<String>,
}

#[derive(Debug, Clone, Default, PartialEq, Eq)]
pub struct Report {
    pub tracks_added: u32,
    pub tracks_updated: u32,
    pub tracks_removed: u32,
    pub bytes_downloaded: u64,
    pub links_sent: u32,
    pub plays_sent: u32,
    pub favourites_sent: u32,
    /// Songs that could not be fetched, with the reason.
    pub failures: Vec<String>,
    /// Songs left on the computer because of the storage limit.
    pub skipped_for_space: u32,
    /// Songs whose lyrics arrived or changed.
    pub lyrics_updated: u32,
}

/// Where unfinished downloads wait, so they can continue after an
/// interruption (the library's `tmp` folder is cleared on every launch).
fn partial_dir(root: &Path) -> PathBuf {
    root.join("sync-partial")
}

struct Session<'a> {
    peer: &'a Peer,
    key: Vec<u8>,
    ep: Endpoint,
}

impl Session<'_> {
    fn get(&self, target: &str, extra: &[(String, String)]) -> Result<(Response, String)> {
        self.send("GET", target, extra, &[])
    }

    fn send(
        &self,
        method: &str,
        target: &str,
        extra: &[(String, String)],
        body: &[u8],
    ) -> Result<(Response, String)> {
        let time = now_ms();
        let signature = auth::request_signature(&self.key, method, target, time, body);
        let mut headers = vec![
            (H_DEVICE.to_string(), self.peer.device_id.clone()),
            (H_TIME.to_string(), time.to_string()),
            (H_SIGNATURE.to_string(), signature.clone()),
        ];
        if !body.is_empty() {
            headers.push(("Content-Type".into(), "application/json".into()));
        }
        headers.extend_from_slice(extra);
        Ok((
            request(&self.ep, method, target, &headers, body)?,
            signature,
        ))
    }

    /// A signed JSON exchange; the answer's signature is checked too.
    fn json<T: for<'de> Deserialize<'de>>(
        &self,
        method: &str,
        target: &str,
        body: &[u8],
        limit: u64,
    ) -> Result<T> {
        let (response, signature) = self.send(method, target, &[], body)?;
        let status = response.status;
        let their_signature = response.header(H_RESPONSE_SIGNATURE).map(str::to_string);
        let bytes = response.bytes(limit)?;
        if status != 200 {
            return Err(failure(status, &bytes));
        }
        let ok = their_signature
            .is_some_and(|s| auth::response_signature_matches(&self.key, &signature, &bytes, &s));
        if !ok {
            return Err(SyncError::Untrusted);
        }
        Ok(serde_json::from_slice(&bytes)?)
    }
}

fn failure(status: u16, body: &[u8]) -> SyncError {
    let message = serde_json::from_slice::<ErrorBody>(body)
        .map(|e| e.error)
        .unwrap_or_else(|_| format!("The computer answered with status {status}."));
    match status {
        401 => SyncError::Unauthorized(message),
        _ => SyncError::Rejected(message),
    }
}

/// Bring this library in step with the computer's.
///
/// First the phone's own changes go to the computer (favourites, plays,
/// links added while away); then the computer's list of songs is read and
/// whatever is missing is downloaded and checked. Problems with single
/// songs are collected in the report; problems with the connection end the
/// sync with an error, keeping partial downloads to continue next time.
pub fn sync(
    root: &Path,
    lib: &mut Library,
    peer: &Peer,
    scope: &Scope,
    cancel: &AtomicBool,
    on_progress: &mut dyn FnMut(&Progress),
) -> Result<Report> {
    let session = Session {
        peer,
        key: peer.key()?,
        ep: peer.endpoint(),
    };
    let mut report = Report::default();
    let mut progress = Progress {
        phase: Phase::Connecting,
        tracks_done: 0,
        tracks_total: 0,
        bytes_done: 0,
        bytes_total: 0,
        current: None,
    };
    on_progress(&progress);
    let check_cancel = || {
        if cancel.load(Ordering::Relaxed) {
            Err(SyncError::Cancelled)
        } else {
            Ok(())
        }
    };

    // 1. Send what changed here.
    progress.phase = Phase::Sending;
    on_progress(&progress);
    send_changes(&session, lib, &mut report)?;
    check_cancel()?;

    // 2. Read what the computer has.
    progress.phase = Phase::Reading;
    on_progress(&progress);
    let manifest: Manifest = session.json("GET", "/v1/manifest", &[], 256 << 20)?;
    check_cancel()?;

    // 3. Decide which songs this phone should hold.
    let wanted: HashSet<String> = match scope {
        Scope::All => manifest.tracks.iter().map(|t| t.track.id.clone()).collect(),
        Scope::Playlists(ids) => manifest
            .playlists
            .iter()
            .filter(|p| ids.contains(&p.playlist.id))
            .flat_map(|p| p.tracks.iter().cloned())
            .collect(),
    };
    let targets: Vec<&ManifestTrack> = manifest
        .tracks
        .iter()
        .filter(|t| wanted.contains(&t.track.id))
        .collect();
    let (targets, skipped) = fit_to_limit(targets, load_storage_limit(lib)?);
    report.skipped_for_space = skipped;
    let wanted: HashSet<String> = targets.iter().map(|t| t.track.id.clone()).collect();

    // 4. Drop songs the phone should no longer hold.
    for id in lib.track_ids()? {
        if !wanted.contains(&id) {
            if let Some(track) = lib.delete_track(&id)? {
                let _ = std::fs::remove_file(root.join(&track.rel_path));
                if let Some(art) = track.art_rel_path {
                    let _ = std::fs::remove_file(root.join(art));
                }
                report.tracks_removed += 1;
            }
        }
    }

    // 5. Fetch what is missing or changed.
    progress.phase = Phase::Downloading;
    progress.tracks_total = targets.len() as u32;
    let local_hashes = lib.track_hashes()?;
    let mut work: Vec<&ManifestTrack> = Vec::new();
    for t in &targets {
        if needs_file(root, lib, &local_hashes, t)? {
            progress.bytes_total += t.track.file_bytes.max(0) as u64;
            work.push(t);
        }
    }
    progress.tracks_total = work.len() as u32;
    on_progress(&progress);

    let to_fetch: HashSet<&str> = work.iter().map(|t| t.track.id.as_str()).collect();
    let mut bytes_before = 0u64;
    for t in &targets {
        check_cancel()?;
        let fetch = to_fetch.contains(t.track.id.as_str());
        if fetch {
            progress.current = Some(t.track.title.clone());
            on_progress(&progress);
            let outcome = fetch_track(&session, root, t, cancel, &mut |n| {
                progress.bytes_done += n;
                on_progress(&progress);
            });
            match outcome {
                Ok(downloaded) => {
                    report.bytes_downloaded += downloaded;
                    bytes_before += t.track.file_bytes.max(0) as u64;
                    // A resumed download only moved part of the file.
                    progress.bytes_done = progress.bytes_done.max(bytes_before);
                    let existed = lib.track(&t.track.id)?.is_some();
                    lib.sync_upsert_track(&t.track, &t.sha256)?;
                    if existed {
                        report.tracks_updated += 1;
                    } else {
                        report.tracks_added += 1;
                    }
                    progress.tracks_done += 1;
                }
                Err(
                    e @ (SyncError::Network(_)
                    | SyncError::Unauthorized(_)
                    | SyncError::Cancelled
                    | SyncError::Untrusted),
                ) => return Err(e),
                Err(e) => {
                    // Count the song's bytes as handled so the bar still reaches the end.
                    progress.bytes_done = progress.bytes_done.max(bytes_before);
                    report.failures.push(format!("{}: {e}", t.track.title));
                    progress.tracks_done += 1;
                    continue;
                }
            }
        } else {
            // Nothing to download; keep the details current.
            let before = lib.track(&t.track.id)?;
            let mut compare = before.clone();
            if let Some(c) = compare.as_mut() {
                c.favourite = t.track.favourite;
                // The trim is settled below, by whichever change is newer.
                c.trim_start_ms = t.track.trim_start_ms;
                c.trim_end_ms = t.track.trim_end_ms;
                // Lyrics are compared below; a loudness measured here is
                // kept while the computer has none.
                c.lyrics_at = t.track.lyrics_at;
                if t.track.loudness_lufs.is_none() {
                    c.loudness_lufs = None;
                    c.peak = None;
                }
            }
            if compare.as_ref() != Some(&t.track) {
                lib.sync_upsert_track(&t.track, &t.sha256)?;
                report.tracks_updated += 1;
            }
        }
        lib.apply_remote_favourite(&t.track.id, t.track.favourite, t.favourite_at)?;
        lib.apply_remote_trim(
            &t.track.id,
            t.track.trim_start_ms,
            t.track.trim_end_ms,
            t.trim_at,
        )?;
    }

    // 6. Lyrics that are new or changed on the computer.
    for t in &targets {
        check_cancel()?;
        let Some(at) = t.track.lyrics_at else {
            continue;
        };
        let Some(local) = lib.track(&t.track.id)? else {
            continue; // not downloaded
        };
        if local.lyrics_at == Some(at) {
            continue;
        }
        match session.json::<Lyrics>("GET", &format!("/v1/lyrics/{}", t.track.id), &[], 1 << 20) {
            Ok(mut lyrics) => {
                lyrics.updated_at = at;
                lib.set_lyrics(&t.track.id, &lyrics)?;
                report.lyrics_updated += 1;
            }
            Err(
                e @ (SyncError::Network(_) | SyncError::Unauthorized(_) | SyncError::Untrusted),
            ) => return Err(e),
            // An older computer that does not share lyrics.
            Err(SyncError::Rejected(_)) => break,
            Err(_) => continue,
        }
    }

    // 7. Playlists.
    progress.phase = Phase::Finishing;
    progress.current = None;
    on_progress(&progress);
    let keep: Vec<&ManifestPlaylist> = manifest
        .playlists
        .iter()
        .filter(|p| match scope {
            Scope::All => true,
            Scope::Playlists(ids) => ids.contains(&p.playlist.id),
        })
        .collect();
    for p in &keep {
        lib.sync_upsert_playlist(&p.playlist, &p.tracks)?;
    }
    // Only playlists that came from the computer are ever removed here;
    // ones made on the phone are left alone.
    let previous: Vec<String> = lib
        .kv_get(MIRRORED_PLAYLISTS)?
        .and_then(|json| serde_json::from_str(&json).ok())
        .unwrap_or_default();
    let now: Vec<String> = keep.iter().map(|p| p.playlist.id.clone()).collect();
    for old in previous.iter().filter(|id| !now.contains(id)) {
        lib.delete_playlist(old)?;
    }
    lib.kv_set(MIRRORED_PLAYLISTS, &serde_json::to_string(&now)?)?;

    // 8. Clean up.
    remove_stale_partials(root, &wanted);
    save_sync_summary(
        lib,
        &SyncSummary {
            at: now_ms(),
            added: report.tracks_added,
            removed: report.tracks_removed,
            failed: report.failures.len() as u32,
            problem: report.failures.first().cloned(),
            skipped: report.skipped_for_space,
        },
    )?;
    progress.phase = Phase::Done;
    on_progress(&progress);
    Ok(report)
}

/// Keep the songs that fit in `limit` bytes: favourites first, then the most
/// recently played, then the most recently added. Returns what is kept, in
/// the original order, and how many were left out.
fn fit_to_limit(targets: Vec<&ManifestTrack>, limit: Option<u64>) -> (Vec<&ManifestTrack>, u32) {
    let Some(limit) = limit else {
        return (targets, 0);
    };
    let mut ranked: Vec<usize> = (0..targets.len()).collect();
    ranked.sort_by_key(|&i| {
        let t = &targets[i].track;
        (
            std::cmp::Reverse(t.favourite),
            std::cmp::Reverse(t.last_played_at.unwrap_or(i64::MIN)),
            std::cmp::Reverse(t.added_at),
        )
    });
    let mut used = 0u64;
    let mut keep = vec![false; targets.len()];
    for i in ranked {
        let t = &targets[i].track;
        let size = t.file_bytes.max(0) as u64;
        // Smaller songs further down may still fit.
        if used + size <= limit {
            used += size;
            keep[i] = true;
        }
    }
    let skipped = keep.iter().filter(|k| !**k).count() as u32;
    let kept = targets
        .into_iter()
        .zip(keep)
        .filter_map(|(t, k)| k.then_some(t))
        .collect();
    (kept, skipped)
}

fn send_changes(session: &Session<'_>, lib: &Library, report: &mut Report) -> Result<()> {
    let favourites = lib.unsynced_favourites()?;
    let plays = lib.unsynced_plays(2000)?;
    let links = lib.queued_links()?;
    let trims = lib.unsynced_trims()?;
    if favourites.is_empty() && plays.is_empty() && links.is_empty() && trims.is_empty() {
        return Ok(());
    }
    let push = PushRequest {
        favourites: favourites
            .iter()
            .map(|(id, favourite, at)| FavouriteChange {
                track_id: id.clone(),
                favourite: *favourite,
                at: *at,
            })
            .collect(),
        plays: plays.clone(),
        links: links
            .iter()
            .map(|l| PushLink {
                id: l.id.clone(),
                url: l.url.clone(),
                whole_playlist: l.whole_playlist,
            })
            .collect(),
        trims: trims
            .iter()
            .map(|(id, start, end, at)| TrimChange {
                track_id: id.clone(),
                start_ms: *start,
                end_ms: *end,
                at: *at,
            })
            .collect(),
    };
    let reply: PushResponse =
        session.json("POST", "/v1/push", &serde_json::to_vec(&push)?, 8 << 20)?;

    for (id, _, at) in &favourites {
        lib.mark_favourite_synced(id, *at)?;
    }
    for (id, _, _, at) in &trims {
        lib.mark_trim_synced(id, *at)?;
    }
    lib.mark_plays_synced(&plays.iter().map(|p| p.uid.clone()).collect::<Vec<_>>())?;
    lib.delete_queued_links(&reply.done_links)?;
    report.favourites_sent = favourites.len() as u32;
    report.plays_sent = plays.len() as u32;
    report.links_sent = reply.done_links.len() as u32;
    for e in reply.link_errors {
        report
            .failures
            .push(format!("Link not added: {}", e.message));
    }
    Ok(())
}

/// Whether the audio (or artwork) of `t` has to be fetched.
fn needs_file(
    root: &Path,
    lib: &Library,
    hashes: &HashMap<String, String>,
    t: &ManifestTrack,
) -> Result<bool> {
    if !validate_rel_path(&t.track.rel_path) || !is_sha256(&t.sha256) {
        // Refused later with an explanation; fetching reports it.
        return Ok(true);
    }
    let have = lib.track(&t.track.id)?.is_some();
    let file = root.join(&t.track.rel_path);
    let size_ok = std::fs::metadata(&file)
        .map(|m| m.len() == t.track.file_bytes as u64)
        .unwrap_or(false);
    let audio_ok = have && size_ok && hashes.get(&t.track.id) == Some(&t.sha256);
    let art_ok = match &t.track.art_rel_path {
        Some(art) if t.art_sha256.is_some() => root.join(art).is_file(),
        _ => true,
    };
    Ok(!(audio_ok && art_ok))
}

fn is_sha256(s: &str) -> bool {
    auth::is_hex(s, 64)
}

/// Download a song (and its artwork) and put it in place. Returns the
/// bytes that crossed the network.
fn fetch_track(
    session: &Session<'_>,
    root: &Path,
    t: &ManifestTrack,
    cancel: &AtomicBool,
    on_bytes: &mut dyn FnMut(u64),
) -> Result<u64> {
    if !validate_rel_path(&t.track.rel_path)
        || t.track
            .art_rel_path
            .as_deref()
            .is_some_and(|p| !validate_rel_path(p))
        || !is_sha256(&t.sha256)
    {
        return Err(SyncError::Protocol(
            "the computer offered a file with an unsafe name".into(),
        ));
    }
    let mut downloaded = 0;
    let dest = root.join(&t.track.rel_path);
    let have_audio = std::fs::metadata(&dest)
        .map(|m| m.len() == t.track.file_bytes as u64)
        .unwrap_or(false)
        && auth::sha256_file(&dest).ok().as_deref() == Some(t.sha256.as_str());
    if !have_audio {
        downloaded += download(
            session,
            &format!("/v1/files/{}", t.track.id),
            &partial_dir(root).join(format!("{}.part", t.track.id)),
            &dest,
            t.track.file_bytes.max(0) as u64,
            &t.sha256,
            cancel,
            on_bytes,
        )?;
    }
    if let (Some(art), Some(art_hash)) = (&t.track.art_rel_path, &t.art_sha256) {
        let art_dest = root.join(art);
        if auth::sha256_file(&art_dest).ok().as_ref() != Some(art_hash) {
            downloaded += download(
                session,
                &format!("/v1/art/{}", t.track.id),
                &partial_dir(root).join(format!("{}.art.part", t.track.id)),
                &art_dest,
                0,
                art_hash,
                cancel,
                &mut |_| {},
            )?;
        }
    }
    Ok(downloaded)
}

/// Download `target` into `partial` (continuing a previous attempt),
/// verify its SHA-256, and move it to `dest`.
#[allow(clippy::too_many_arguments)]
fn download(
    session: &Session<'_>,
    target: &str,
    partial: &Path,
    dest: &Path,
    expected_len: u64,
    expected_sha: &str,
    cancel: &AtomicBool,
    on_bytes: &mut dyn FnMut(u64),
) -> Result<u64> {
    std::fs::create_dir_all(partial.parent().unwrap_or(Path::new(".")))?;
    let mut crossed = 0;
    // A second pass starts from scratch if the first one ended up wrong.
    for attempt in 0..2 {
        let mut have = std::fs::metadata(partial).map(|m| m.len()).unwrap_or(0);
        if (expected_len > 0 && have > expected_len) || attempt == 1 {
            let _ = std::fs::remove_file(partial);
            have = 0;
        }
        if expected_len == 0 || have < expected_len {
            let extra: Vec<(String, String)> = if have > 0 {
                vec![("Range".into(), format!("bytes={have}-"))]
            } else {
                Vec::new()
            };
            let (mut response, _) = session.get(target, &extra)?;
            match response.status {
                200 => {
                    // The whole file, even if we asked for part of it.
                    let _ = std::fs::remove_file(partial);
                }
                206 => {}
                status => {
                    let body = response.bytes(1 << 16).unwrap_or_default();
                    return Err(failure(status, &body));
                }
            }
            let mut file = OpenOptions::new().create(true).append(true).open(partial)?;
            crossed += response.copy_to(&mut file, &mut |n| {
                on_bytes(n);
                !cancel.load(Ordering::Relaxed)
            })?;
            file.flush()?;
        }
        if auth::sha256_file(partial)? == expected_sha {
            if let Some(dir) = dest.parent() {
                std::fs::create_dir_all(dir)?;
            }
            std::fs::rename(partial, dest)?;
            return Ok(crossed);
        }
    }
    let _ = std::fs::remove_file(partial);
    Err(SyncError::Rejected(
        "the file arrived damaged twice, so it was not kept".into(),
    ))
}

fn remove_stale_partials(root: &Path, wanted: &HashSet<String>) {
    let Ok(entries) = std::fs::read_dir(partial_dir(root)) else {
        return;
    };
    for entry in entries.flatten() {
        let name = entry.file_name().to_string_lossy().into_owned();
        let id = name.split('.').next().unwrap_or("");
        if !wanted.contains(id) {
            let _ = std::fs::remove_file(entry.path());
        }
    }
}

#[cfg(test)]
pub(crate) fn test_session(peer: &Peer) -> (Peer, Vec<u8>) {
    (peer.clone(), peer.key().unwrap())
}

#[cfg(test)]
pub(crate) fn test_fetch(
    (peer, key): &(Peer, Vec<u8>),
    root: &Path,
    track: &ManifestTrack,
) -> Result<u64> {
    let session = Session {
        peer,
        key: key.clone(),
        ep: peer.endpoint(),
    };
    fetch_track(&session, root, track, &AtomicBool::new(false), &mut |_| {})
}
