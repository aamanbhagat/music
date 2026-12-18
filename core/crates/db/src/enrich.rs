//! What is added to a song after it is downloaded: artwork, loudness and
//! lyrics.

use crate::{DbError, Library, Result};
use cadence_model::*;
use rusqlite::{params, OptionalExtension};

impl Library {
    pub fn set_track_art(&self, id: &str, art_rel_path: Option<&str>) -> Result<()> {
        let n = self.conn.execute(
            "UPDATE tracks SET art_rel_path = ?2 WHERE id = ?1",
            params![id, art_rel_path],
        )?;
        if n == 0 {
            return Err(DbError::NotFound(format!("track {id}")));
        }
        Ok(())
    }

    /// Songs from a video site that have no artwork yet, newest first.
    pub fn tracks_needing_art(&self, limit: i64) -> Result<Vec<Track>> {
        self.query_tracks(
            &format!(
                "SELECT {} FROM tracks WHERE art_rel_path IS NULL AND provider = 'youtube' \
                 ORDER BY added_at DESC LIMIT ?1",
                crate::TRACK_COLS
            ),
            &[&limit],
        )
    }

    pub fn set_loudness(&self, id: &str, lufs: f64, peak: f64) -> Result<()> {
        let n = self.conn.execute(
            "UPDATE tracks SET loudness_lufs = ?2, peak = ?3 WHERE id = ?1",
            params![id, lufs, peak],
        )?;
        if n == 0 {
            return Err(DbError::NotFound(format!("track {id}")));
        }
        Ok(())
    }

    /// Songs whose loudness has not been measured, newest first.
    pub fn tracks_needing_loudness(&self, limit: i64) -> Result<Vec<Track>> {
        self.query_tracks(
            &format!(
                "SELECT {} FROM tracks WHERE loudness_lufs IS NULL \
                 ORDER BY added_at DESC LIMIT ?1",
                crate::TRACK_COLS
            ),
            &[&limit],
        )
    }

    /// Store lyrics (or the fact that none were found) for a song.
    pub fn set_lyrics(&self, track_id: &str, lyrics: &Lyrics) -> Result<()> {
        let tx = self.conn.unchecked_transaction()?;
        let n = tx.execute(
            "UPDATE tracks SET lyrics_at = ?2 WHERE id = ?1",
            params![track_id, lyrics.updated_at],
        )?;
        if n == 0 {
            return Err(DbError::NotFound(format!("track {track_id}")));
        }
        tx.execute(
            "INSERT INTO lyrics (track_id, synced, plain, instrumental, source, updated_at) \
             VALUES (?1,?2,?3,?4,?5,?6) ON CONFLICT(track_id) DO UPDATE SET \
             synced=excluded.synced, plain=excluded.plain, instrumental=excluded.instrumental, \
             source=excluded.source, updated_at=excluded.updated_at",
            params![
                track_id,
                lyrics.synced,
                lyrics.plain,
                lyrics.instrumental,
                lyrics.source,
                lyrics.updated_at
            ],
        )?;
        tx.commit()?;
        Ok(())
    }

    pub fn lyrics(&self, track_id: &str) -> Result<Option<Lyrics>> {
        Ok(self
            .conn
            .query_row(
                "SELECT synced, plain, instrumental, source, updated_at FROM lyrics \
                 WHERE track_id = ?1",
                [track_id],
                |r| {
                    Ok(Lyrics {
                        synced: r.get(0)?,
                        plain: r.get(1)?,
                        instrumental: r.get(2)?,
                        source: r.get(3)?,
                        updated_at: r.get(4)?,
                    })
                },
            )
            .optional()?)
    }

    /// Forget a lookup, so the song is searched again.
    pub fn forget_lyrics(&self, track_id: &str) -> Result<()> {
        self.conn
            .execute("DELETE FROM lyrics WHERE track_id = ?1", [track_id])?;
        self.conn.execute(
            "UPDATE tracks SET lyrics_at = NULL WHERE id = ?1",
            [track_id],
        )?;
        Ok(())
    }

    /// Songs nobody has looked up lyrics for, newest first.
    pub fn tracks_needing_lyrics(&self, limit: i64) -> Result<Vec<Track>> {
        self.query_tracks(
            &format!(
                "SELECT {} FROM tracks WHERE lyrics_at IS NULL ORDER BY added_at DESC LIMIT ?1",
                crate::TRACK_COLS
            ),
            &[&limit],
        )
    }
}
