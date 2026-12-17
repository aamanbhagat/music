//! Storage for syncing a library between a computer and a phone.

use crate::{play_counts, DbError, Library, Result};
use cadence_model::*;
use rusqlite::{params, OptionalExtension};
use std::collections::HashMap;

/// A phone the computer shares its library with.
#[derive(Debug, Clone, PartialEq)]
pub struct Device {
    pub id: String,
    pub name: String,
    /// Shared secret from pairing, hex encoded.
    pub key_hex: String,
    pub created_at: UnixMillis,
    pub last_seen_at: Option<UnixMillis>,
}

/// One listen, with an id so it is only ever counted once.
#[derive(Debug, Clone, PartialEq, serde::Serialize, serde::Deserialize)]
pub struct PlayRecord {
    pub uid: String,
    pub track_id: String,
    pub played_at: UnixMillis,
    pub ms_played: i64,
}

/// A link added on a phone, not yet handed to the computer.
#[derive(Debug, Clone, PartialEq)]
pub struct QueuedLink {
    pub id: String,
    pub url: String,
    pub whole_playlist: bool,
}

impl Library {
    // ---- small settings ---------------------------------------------------

    pub fn kv_get(&self, key: &str) -> Result<Option<String>> {
        Ok(self
            .conn
            .query_row("SELECT value FROM kv WHERE key=?1", [key], |r| r.get(0))
            .optional()?)
    }

    pub fn kv_set(&self, key: &str, value: &str) -> Result<()> {
        self.conn.execute(
            "INSERT INTO kv (key, value) VALUES (?1, ?2) \
             ON CONFLICT(key) DO UPDATE SET value=excluded.value",
            params![key, value],
        )?;
        Ok(())
    }

    pub fn kv_delete(&self, key: &str) -> Result<()> {
        self.conn.execute("DELETE FROM kv WHERE key=?1", [key])?;
        Ok(())
    }

    // ---- paired devices (on the computer) --------------------------------

    /// Add a device, or replace its key if it pairs again.
    pub fn save_device(&self, id: &str, name: &str, key_hex: &str) -> Result<()> {
        self.conn.execute(
            "INSERT INTO devices (id, name, key_hex, created_at) VALUES (?1, ?2, ?3, ?4) \
             ON CONFLICT(id) DO UPDATE SET name=excluded.name, key_hex=excluded.key_hex, \
             created_at=excluded.created_at, last_seen_at=NULL",
            params![id, name, key_hex, now_ms()],
        )?;
        Ok(())
    }

    pub fn device(&self, id: &str) -> Result<Option<Device>> {
        Ok(self
            .conn
            .query_row(
                "SELECT id, name, key_hex, created_at, last_seen_at FROM devices WHERE id=?1",
                [id],
                device_from_row,
            )
            .optional()?)
    }

    pub fn devices(&self) -> Result<Vec<Device>> {
        let mut stmt = self.conn.prepare(
            "SELECT id, name, key_hex, created_at, last_seen_at FROM devices ORDER BY created_at",
        )?;
        let rows = stmt.query_map([], device_from_row)?;
        Ok(rows.collect::<rusqlite::Result<_>>()?)
    }

    pub fn remove_device(&self, id: &str) -> Result<()> {
        self.conn.execute("DELETE FROM devices WHERE id=?1", [id])?;
        Ok(())
    }

    pub fn touch_device(&self, id: &str) -> Result<()> {
        self.conn.execute(
            "UPDATE devices SET last_seen_at=?2 WHERE id=?1",
            params![id, now_ms()],
        )?;
        Ok(())
    }

    // ---- links waiting for the computer (on the phone) --------------------

    pub fn queue_link(&self, url: &str, whole_playlist: bool) -> Result<QueuedLink> {
        let id = new_id();
        self.conn.execute(
            "INSERT INTO outbox_links (id, url, whole_playlist, created_at) VALUES (?1,?2,?3,?4)",
            params![id, url, whole_playlist, now_ms()],
        )?;
        Ok(QueuedLink {
            id,
            url: url.to_string(),
            whole_playlist,
        })
    }

    pub fn queued_links(&self) -> Result<Vec<QueuedLink>> {
        let mut stmt = self
            .conn
            .prepare("SELECT id, url, whole_playlist FROM outbox_links ORDER BY rowid")?;
        let rows = stmt.query_map([], |r| {
            Ok(QueuedLink {
                id: r.get(0)?,
                url: r.get(1)?,
                whole_playlist: r.get(2)?,
            })
        })?;
        Ok(rows.collect::<rusqlite::Result<_>>()?)
    }

    pub fn delete_queued_links(&self, ids: &[String]) -> Result<()> {
        for id in ids {
            self.conn
                .execute("DELETE FROM outbox_links WHERE id=?1", [id])?;
        }
        Ok(())
    }

    // ---- plays and favourites changed on a phone --------------------------

    pub fn unsynced_plays(&self, limit: i64) -> Result<Vec<PlayRecord>> {
        let mut stmt = self.conn.prepare(
            "SELECT uid, track_id, played_at, ms_played FROM plays WHERE unsynced=1 \
             ORDER BY id LIMIT ?1",
        )?;
        let rows = stmt.query_map([limit], |r| {
            Ok(PlayRecord {
                uid: r.get(0)?,
                track_id: r.get(1)?,
                played_at: r.get(2)?,
                ms_played: r.get(3)?,
            })
        })?;
        Ok(rows.collect::<rusqlite::Result<_>>()?)
    }

    pub fn mark_plays_synced(&self, uids: &[String]) -> Result<()> {
        for uid in uids {
            self.conn
                .execute("UPDATE plays SET unsynced=0 WHERE uid=?1", [uid])?;
        }
        Ok(())
    }

    /// Add a play reported by another device. Returns `false` when it was
    /// already counted or the track is not in this library.
    pub fn import_play(&mut self, play: &PlayRecord) -> Result<bool> {
        let tx = self.conn.transaction()?;
        let duration: Option<i64> = tx
            .query_row(
                "SELECT duration_ms FROM tracks WHERE id=?1",
                [&play.track_id],
                |r| r.get(0),
            )
            .optional()?;
        let Some(duration) = duration else {
            return Ok(false);
        };
        let added = tx.execute(
            "INSERT OR IGNORE INTO plays (track_id, played_at, ms_played, uid, unsynced) \
             VALUES (?1, ?2, ?3, ?4, 0)",
            params![play.track_id, play.played_at, play.ms_played, play.uid],
        )?;
        if added == 0 {
            return Ok(false);
        }
        if play_counts(play.ms_played, duration) {
            tx.execute(
                "UPDATE tracks SET play_count = play_count + 1, \
                 last_played_at = MAX(COALESCE(last_played_at, 0), ?2) WHERE id=?1",
                params![play.track_id, play.played_at],
            )?;
        }
        tx.commit()?;
        Ok(true)
    }

    /// Favourite changes made here that the other device has not seen:
    /// `(track id, favourite, changed at)`.
    pub fn unsynced_favourites(&self) -> Result<Vec<(String, bool, UnixMillis)>> {
        let mut stmt = self
            .conn
            .prepare("SELECT id, favourite, favourite_at FROM tracks WHERE favourite_unsynced=1")?;
        let rows = stmt.query_map([], |r| Ok((r.get(0)?, r.get(1)?, r.get(2)?)))?;
        Ok(rows.collect::<rusqlite::Result<_>>()?)
    }

    /// Mark a reported favourite as delivered, unless it changed again since.
    pub fn mark_favourite_synced(&self, id: &str, at: UnixMillis) -> Result<()> {
        self.conn.execute(
            "UPDATE tracks SET favourite_unsynced=0 WHERE id=?1 AND favourite_at=?2",
            params![id, at],
        )?;
        Ok(())
    }

    /// Apply a favourite change from another device if it is newer than
    /// ours. Returns whether anything changed.
    pub fn apply_remote_favourite(
        &self,
        id: &str,
        favourite: bool,
        at: UnixMillis,
    ) -> Result<bool> {
        let n = self.conn.execute(
            "UPDATE tracks SET favourite=?2, favourite_at=?3, favourite_unsynced=0 \
             WHERE id=?1 AND favourite_at < ?3",
            params![id, favourite, at],
        )?;
        Ok(n > 0)
    }

    /// Trims made here that the other device has not seen:
    /// `(track id, start, end, changed at)`.
    #[allow(clippy::type_complexity)]
    pub fn unsynced_trims(&self) -> Result<Vec<(String, Option<i64>, Option<i64>, UnixMillis)>> {
        let mut stmt = self.conn.prepare(
            "SELECT id, trim_start_ms, trim_end_ms, trim_at FROM tracks WHERE trim_unsynced=1",
        )?;
        let rows = stmt.query_map([], |r| Ok((r.get(0)?, r.get(1)?, r.get(2)?, r.get(3)?)))?;
        Ok(rows.collect::<rusqlite::Result<_>>()?)
    }

    /// Mark a reported trim as delivered, unless it changed again since.
    pub fn mark_trim_synced(&self, id: &str, at: UnixMillis) -> Result<()> {
        self.conn.execute(
            "UPDATE tracks SET trim_unsynced=0 WHERE id=?1 AND trim_at=?2",
            params![id, at],
        )?;
        Ok(())
    }

    /// Apply a trim from another device if it is newer than ours. Returns
    /// whether anything changed.
    pub fn apply_remote_trim(
        &self,
        id: &str,
        start_ms: Option<i64>,
        end_ms: Option<i64>,
        at: UnixMillis,
    ) -> Result<bool> {
        let Some(track) = self.track(id)? else {
            return Ok(false);
        };
        let Some((start, end)) = cadence_model::normalise_trim(start_ms, end_ms, track.duration_ms)
        else {
            return Ok(false);
        };
        let n = self.conn.execute(
            "UPDATE tracks SET trim_start_ms=?2, trim_end_ms=?3, trim_at=?4, trim_unsynced=0 \
             WHERE id=?1 AND trim_at < ?4",
            params![id, start, end, at],
        )?;
        Ok(n > 0)
    }

    /// When each track's trim last changed (0 for never).
    pub fn trim_times(&self) -> Result<HashMap<String, UnixMillis>> {
        let mut stmt = self.conn.prepare("SELECT id, trim_at FROM tracks")?;
        let rows = stmt.query_map([], |r| Ok((r.get(0)?, r.get(1)?)))?;
        Ok(rows.collect::<rusqlite::Result<_>>()?)
    }

    /// When each track's favourite flag last changed.
    pub fn favourite_times(&self) -> Result<HashMap<String, UnixMillis>> {
        let mut stmt = self.conn.prepare("SELECT id, favourite_at FROM tracks")?;
        let rows = stmt.query_map([], |r| Ok((r.get(0)?, r.get(1)?)))?;
        Ok(rows.collect::<rusqlite::Result<_>>()?)
    }

    // ---- the library as another device sees it ----------------------------

    pub fn track_sha256(&self, id: &str) -> Result<Option<String>> {
        Ok(self
            .conn
            .query_row("SELECT sha256 FROM tracks WHERE id=?1", [id], |r| r.get(0))
            .optional()?
            .flatten())
    }

    pub fn set_track_sha256(&self, id: &str, sha256: &str) -> Result<()> {
        self.conn.execute(
            "UPDATE tracks SET sha256=?2 WHERE id=?1",
            params![id, sha256],
        )?;
        Ok(())
    }

    /// Hashes already known, for every track that has one.
    pub fn track_hashes(&self) -> Result<HashMap<String, String>> {
        let mut stmt = self
            .conn
            .prepare("SELECT id, sha256 FROM tracks WHERE sha256 IS NOT NULL")?;
        let rows = stmt.query_map([], |r| Ok((r.get(0)?, r.get(1)?)))?;
        Ok(rows.collect::<rusqlite::Result<_>>()?)
    }

    /// Add a track received from another device, or bring its details up
    /// to date. The favourite flag is left to [`Library::apply_remote_favourite`]
    /// and the trim to [`Library::apply_remote_trim`].
    pub fn sync_upsert_track(&mut self, t: &Track, sha256: &str) -> Result<()> {
        let exists = self.track(&t.id)?.is_some();
        if !exists {
            let mut fresh = t.clone();
            fresh.favourite = false;
            // Lyrics are fetched separately; until then this device has none.
            fresh.lyrics_at = None;
            fresh.trim_start_ms = None;
            fresh.trim_end_ms = None;
            self.insert_track(&fresh)?;
            self.set_track_sha256(&t.id, sha256)?;
            return Ok(());
        }
        let n = self.conn.execute(
            "UPDATE tracks SET title=?2, artist=?3, album=?4, album_artist=?5, year=?6, \
             track_no=?7, duration_ms=?8, codec=?9, bitrate_kbps=?10, sample_rate_hz=?11, \
             rel_path=?12, file_bytes=?13, art_rel_path=?14, play_count=?15, \
             last_played_at=?16, added_at=?17, meta_locked=?18, sha256=?19, \
             loudness_lufs=COALESCE(?20, loudness_lufs), peak=COALESCE(?21, peak) WHERE id=?1",
            params![
                t.id,
                t.title,
                t.artist,
                t.album,
                t.album_artist,
                t.year,
                t.track_no,
                t.duration_ms,
                t.codec,
                t.bitrate_kbps,
                t.sample_rate_hz,
                t.rel_path,
                t.file_bytes,
                t.art_rel_path,
                t.play_count,
                t.last_played_at,
                t.added_at,
                t.meta_locked,
                sha256,
                t.loudness_lufs,
                t.peak,
            ],
        )?;
        if n == 0 {
            return Err(DbError::NotFound(format!("track {}", t.id)));
        }
        Ok(())
    }

    /// Create or update a playlist with the identity and order it has on
    /// another device. `track_ids` that are not in this library are skipped.
    pub fn sync_upsert_playlist(&mut self, p: &Playlist, track_ids: &[String]) -> Result<()> {
        self.conn.execute(
            "INSERT INTO playlists (id, name, created_at, updated_at, provider, provider_id, \
             source_url, followed) VALUES (?1,?2,?3,?4,?5,?6,?7,?8) \
             ON CONFLICT(id) DO UPDATE SET name=excluded.name, created_at=excluded.created_at, \
             provider=excluded.provider, provider_id=excluded.provider_id, \
             source_url=excluded.source_url, followed=excluded.followed",
            params![
                p.id,
                p.name,
                p.created_at,
                p.updated_at,
                p.source.as_ref().map(|s| s.provider.as_str()),
                p.source.as_ref().map(|s| s.provider_id.as_str()),
                p.source.as_ref().map(|s| s.url.as_str()),
                p.followed,
            ],
        )?;
        let mut present = Vec::with_capacity(track_ids.len());
        for id in track_ids {
            if self.track(id)?.is_some() {
                present.push(PlaylistEntry::Track(id.clone()));
            }
        }
        self.set_playlist_entries(&p.id, &present)?;
        // Keep the other device's time stamp rather than "now".
        self.conn.execute(
            "UPDATE playlists SET updated_at=?2 WHERE id=?1",
            params![p.id, p.updated_at],
        )?;
        Ok(())
    }

    /// Remove every playlist whose id is not in `keep`. Returns how many.
    pub fn delete_playlists_except(&self, keep: &[String]) -> Result<usize> {
        let mut removed = 0;
        for p in self.playlists()? {
            if !keep.contains(&p.id) {
                self.delete_playlist(&p.id)?;
                removed += 1;
            }
        }
        Ok(removed)
    }

    pub fn track_ids(&self) -> Result<Vec<String>> {
        let mut stmt = self.conn.prepare("SELECT id FROM tracks")?;
        let rows = stmt.query_map([], |r| r.get(0))?;
        Ok(rows.collect::<rusqlite::Result<_>>()?)
    }
}

fn device_from_row(r: &rusqlite::Row<'_>) -> rusqlite::Result<Device> {
    Ok(Device {
        id: r.get(0)?,
        name: r.get(1)?,
        key_hex: r.get(2)?,
        created_at: r.get(3)?,
        last_seen_at: r.get(4)?,
    })
}
