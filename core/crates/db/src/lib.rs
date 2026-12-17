//! The library database: tracks, playlists, download jobs and play history,
//! stored in a single SQLite file with full-text search.

mod enrich;
mod schema;
mod sync;

pub use sync::{Device, PlayRecord, QueuedLink};

use cadence_model::*;
use rusqlite::{params, Connection, OptionalExtension, Row};
use std::path::Path;

#[derive(Debug, thiserror::Error)]
pub enum DbError {
    #[error("database error: {0}")]
    Sqlite(#[from] rusqlite::Error),
    #[error("corrupt row: {0}")]
    Corrupt(String),
    #[error("not found: {0}")]
    NotFound(String),
}

pub type Result<T> = std::result::Result<T, DbError>;

/// Handle to one library database. Not `Sync`; wrap it in a mutex to share
/// between threads.
pub struct Library {
    conn: Connection,
}

pub(crate) const TRACK_COLS: &str =
    "id, title, artist, album, album_artist, year, track_no, duration_ms, \
    codec, bitrate_kbps, sample_rate_hz, rel_path, file_bytes, art_rel_path, favourite, \
    play_count, last_played_at, added_at, provider, provider_id, source_url, meta_locked, \
    loudness_lufs, peak, lyrics_at, trim_start_ms, trim_end_ms";

const JOB_COLS: &str = "id, kind, provider, provider_id, url, title, state, bytes_done, \
    bytes_total, error, attempts, created_at, updated_at, next_attempt_at";

const PLAYLIST_COLS: &str = "p.id, p.name, p.created_at, p.updated_at, p.provider, \
    p.provider_id, p.source_url, p.followed, \
    (SELECT COUNT(*) FROM playlist_items i WHERE i.playlist_id = p.id AND i.track_id IS NOT NULL), \
    (SELECT COUNT(*) FROM playlist_items i WHERE i.playlist_id = p.id AND i.track_id IS NULL)";

fn source_from(
    provider: Option<String>,
    id: Option<String>,
    url: Option<String>,
) -> Option<Source> {
    let provider = Provider::parse(provider.as_deref()?)?;
    Some(Source {
        provider,
        provider_id: id?,
        url: url.unwrap_or_default(),
    })
}

fn track_from_row(r: &Row<'_>) -> rusqlite::Result<Track> {
    Ok(Track {
        id: r.get(0)?,
        title: r.get(1)?,
        artist: r.get(2)?,
        album: r.get(3)?,
        album_artist: r.get(4)?,
        year: r.get(5)?,
        track_no: r.get(6)?,
        duration_ms: r.get(7)?,
        codec: r.get(8)?,
        bitrate_kbps: r.get(9)?,
        sample_rate_hz: r.get(10)?,
        rel_path: r.get(11)?,
        file_bytes: r.get(12)?,
        art_rel_path: r.get(13)?,
        favourite: r.get(14)?,
        play_count: r.get(15)?,
        last_played_at: r.get(16)?,
        added_at: r.get(17)?,
        source: source_from(r.get(18)?, r.get(19)?, r.get(20)?),
        meta_locked: r.get(21)?,
        loudness_lufs: r.get(22)?,
        peak: r.get(23)?,
        lyrics_at: r.get(24)?,
        trim_start_ms: r.get(25)?,
        trim_end_ms: r.get(26)?,
    })
}

fn playlist_from_row(r: &Row<'_>) -> rusqlite::Result<Playlist> {
    Ok(Playlist {
        id: r.get(0)?,
        name: r.get(1)?,
        created_at: r.get(2)?,
        updated_at: r.get(3)?,
        source: source_from(r.get(4)?, r.get(5)?, r.get(6)?),
        followed: r.get(7)?,
        track_count: r.get(8)?,
        pending_count: r.get(9)?,
    })
}

fn job_from_row(r: &Row<'_>) -> rusqlite::Result<(Job, [String; 3])> {
    let raw = [
        r.get::<_, String>(1)?,
        r.get::<_, String>(2)?,
        r.get::<_, String>(6)?,
    ];
    Ok((
        Job {
            id: r.get(0)?,
            kind: JobKind::Track,
            provider: Provider::YouTube,
            provider_id: r.get(3)?,
            url: r.get(4)?,
            title: r.get(5)?,
            state: JobState::Queued,
            bytes_done: r.get(7)?,
            bytes_total: r.get(8)?,
            error: r.get(9)?,
            attempts: r.get(10)?,
            created_at: r.get(11)?,
            updated_at: r.get(12)?,
            next_attempt_at: r.get(13)?,
        },
        raw,
    ))
}

fn finish_job_row((mut job, [kind, provider, state]): (Job, [String; 3])) -> Result<Job> {
    job.kind = JobKind::parse(&kind).ok_or_else(|| DbError::Corrupt(format!("job kind {kind}")))?;
    job.provider = Provider::parse(&provider)
        .ok_or_else(|| DbError::Corrupt(format!("provider {provider}")))?;
    job.state =
        JobState::parse(&state).ok_or_else(|| DbError::Corrupt(format!("job state {state}")))?;
    Ok(job)
}

/// How long a song plays for, allowing for a trim.
pub(crate) const PLAYABLE_MS_SQL: &str =
    "SELECT COALESCE(trim_end_ms, duration_ms) - COALESCE(trim_start_ms, 0) FROM tracks WHERE id=?1";

/// Whether a listen of `ms_played` counts as a play of a track that is
/// `duration_ms` long: at least half of it, or four minutes.
fn play_counts(ms_played: i64, duration_ms: i64) -> bool {
    ms_played >= 240_000 || (duration_ms > 0 && ms_played * 2 >= duration_ms)
}

/// Turn free text typed by the user into a safe FTS5 prefix query.
/// Returns `None` when there is nothing searchable in the input.
fn fts_query(input: &str) -> Option<String> {
    let terms: Vec<String> = input
        .split(|c: char| !c.is_alphanumeric())
        .filter(|t| !t.is_empty())
        .map(|t| format!("\"{t}\"*"))
        .collect();
    if terms.is_empty() {
        None
    } else {
        Some(terms.join(" "))
    }
}

impl Library {
    /// Open (creating and migrating if needed) the library at `path`.
    pub fn open(path: impl AsRef<Path>) -> Result<Self> {
        let conn = Connection::open(path)?;
        conn.pragma_update(None, "journal_mode", "WAL")?;
        conn.pragma_update(None, "synchronous", "NORMAL")?;
        Self::init(conn)
    }

    pub fn open_in_memory() -> Result<Self> {
        Self::init(Connection::open_in_memory()?)
    }

    fn init(mut conn: Connection) -> Result<Self> {
        conn.pragma_update(None, "foreign_keys", true)?;
        conn.busy_timeout(std::time::Duration::from_secs(5))?;
        schema::migrate(&mut conn)?;
        Ok(Library { conn })
    }

    pub fn schema_version(&self) -> Result<i64> {
        Ok(self
            .conn
            .query_row("PRAGMA user_version", [], |r| r.get(0))?)
    }

    // ---- tracks ---------------------------------------------------------

    /// Insert a track and resolve any playlist slots that were waiting for it.
    pub fn insert_track(&mut self, t: &Track) -> Result<()> {
        let tx = self.conn.transaction()?;
        let (provider, provider_id, url) = match &t.source {
            Some(s) => (
                Some(s.provider.as_str()),
                Some(s.provider_id.as_str()),
                Some(s.url.as_str()),
            ),
            None => (None, None, None),
        };
        tx.execute(
            &format!(
                "INSERT INTO tracks ({TRACK_COLS}) VALUES \
                 (?1,?2,?3,?4,?5,?6,?7,?8,?9,?10,?11,?12,?13,?14,?15,?16,?17,?18,?19,?20,?21,?22,\
                 ?23,?24,?25,?26,?27)"
            ),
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
                t.favourite,
                t.play_count,
                t.last_played_at,
                t.added_at,
                provider,
                provider_id,
                url,
                t.meta_locked,
                t.loudness_lufs,
                t.peak,
                t.lyrics_at,
                t.trim_start_ms,
                t.trim_end_ms,
            ],
        )?;
        if let Some(s) = &t.source {
            tx.execute(
                "UPDATE playlist_items SET track_id = ?1, pending_provider = NULL, \
                 pending_provider_id = NULL \
                 WHERE pending_provider = ?2 AND pending_provider_id = ?3",
                params![t.id, s.provider.as_str(), s.provider_id],
            )?;
        }
        tx.commit()?;
        Ok(())
    }

    pub fn track(&self, id: &str) -> Result<Option<Track>> {
        Ok(self
            .conn
            .query_row(
                &format!("SELECT {TRACK_COLS} FROM tracks WHERE id = ?1"),
                [id],
                track_from_row,
            )
            .optional()?)
    }

    pub fn track_by_source(&self, provider: Provider, provider_id: &str) -> Result<Option<Track>> {
        Ok(self
            .conn
            .query_row(
                &format!(
                    "SELECT {TRACK_COLS} FROM tracks WHERE provider = ?1 AND provider_id = ?2"
                ),
                params![provider.as_str(), provider_id],
                track_from_row,
            )
            .optional()?)
    }

    fn query_tracks(&self, sql: &str, args: &[&dyn rusqlite::ToSql]) -> Result<Vec<Track>> {
        let mut stmt = self.conn.prepare(sql)?;
        let rows = stmt.query_map(args, track_from_row)?;
        Ok(rows.collect::<rusqlite::Result<Vec<_>>>()?)
    }

    pub fn tracks(&self, sort: TrackSort, limit: i64, offset: i64) -> Result<Vec<Track>> {
        let order = match sort {
            TrackSort::Title => "title COLLATE NOCASE, artist COLLATE NOCASE",
            TrackSort::Artist => {
                "artist COLLATE NOCASE, album COLLATE NOCASE, track_no, title COLLATE NOCASE"
            }
            TrackSort::Album => "album COLLATE NOCASE, track_no, title COLLATE NOCASE",
            TrackSort::RecentlyAdded => "added_at DESC, pk DESC",
            TrackSort::RecentlyPlayed => "last_played_at DESC NULLS LAST, pk DESC",
            TrackSort::MostPlayed => "play_count DESC, last_played_at DESC NULLS LAST",
        };
        self.query_tracks(
            &format!("SELECT {TRACK_COLS} FROM tracks ORDER BY {order} LIMIT ?1 OFFSET ?2"),
            &[&limit, &offset],
        )
    }

    pub fn favourites(&self) -> Result<Vec<Track>> {
        self.query_tracks(
            &format!(
                "SELECT {TRACK_COLS} FROM tracks WHERE favourite ORDER BY title COLLATE NOCASE"
            ),
            &[],
        )
    }

    /// Prefix search over title, artist and album, best matches first.
    pub fn search_tracks(&self, query: &str, limit: i64) -> Result<Vec<Track>> {
        let Some(q) = fts_query(query) else {
            return Ok(Vec::new());
        };
        let cols = TRACK_COLS
            .split(", ")
            .map(|c| format!("t.{}", c.trim()))
            .collect::<Vec<_>>()
            .join(", ");
        self.query_tracks(
            &format!(
                "SELECT {cols} FROM tracks_fts f JOIN tracks t ON t.pk = f.rowid \
                 WHERE tracks_fts MATCH ?1 ORDER BY bm25(tracks_fts, 10.0, 5.0, 2.0) LIMIT ?2"
            ),
            &[&q, &limit],
        )
    }

    /// Apply a hand edit. Locks the metadata against automatic cleanup.
    pub fn update_track_meta(&self, id: &str, m: &TrackMeta) -> Result<()> {
        let n = self.conn.execute(
            "UPDATE tracks SET title=?2, artist=?3, album=?4, album_artist=?5, year=?6, \
             track_no=?7, meta_locked=1 WHERE id=?1",
            params![
                id,
                m.title,
                m.artist,
                m.album,
                m.album_artist,
                m.year,
                m.track_no
            ],
        )?;
        if n == 0 {
            return Err(DbError::NotFound(format!("track {id}")));
        }
        Ok(())
    }

    pub fn set_artwork(&self, id: &str, art_rel_path: Option<&str>) -> Result<()> {
        self.conn.execute(
            "UPDATE tracks SET art_rel_path=?2 WHERE id=?1",
            params![id, art_rel_path],
        )?;
        Ok(())
    }

    pub fn set_favourite(&self, id: &str, favourite: bool) -> Result<()> {
        // Time stamped, so a phone and a computer that disagree settle on
        // whichever change was made last.
        self.conn.execute(
            "UPDATE tracks SET favourite=?2, favourite_at=?3, favourite_unsynced=1 WHERE id=?1",
            params![id, favourite, now_ms()],
        )?;
        Ok(())
    }

    /// Play only part of a song: from `start_ms` to `end_ms`, either of
    /// which may be left out. Passing neither removes the trim. Returns
    /// false when the song is unknown or the trim would leave under a
    /// second to play.
    pub fn set_trim(&self, id: &str, start_ms: Option<i64>, end_ms: Option<i64>) -> Result<bool> {
        let Some(track) = self.track(id)? else {
            return Ok(false);
        };
        let Some((start, end)) = cadence_model::normalise_trim(start_ms, end_ms, track.duration_ms)
        else {
            return Ok(false);
        };
        // Time stamped like favourites, so the newest change wins in a sync.
        self.conn.execute(
            "UPDATE tracks SET trim_start_ms=?2, trim_end_ms=?3, trim_at=?4, trim_unsynced=1 \
             WHERE id=?1",
            params![id, start, end, now_ms()],
        )?;
        Ok(true)
    }

    /// Record a listen. Only listens of at least half the track (or 4
    /// minutes) count towards `play_count`; all listening time is logged.
    pub fn record_play(&mut self, id: &str, ms_played: i64, at: UnixMillis) -> Result<()> {
        let tx = self.conn.transaction()?;
        let duration: Option<i64> = tx
            .query_row(PLAYABLE_MS_SQL, [id], |r| r.get(0))
            .optional()?;
        let Some(duration) = duration else {
            return Err(DbError::NotFound(format!("track {id}")));
        };
        tx.execute(
            "INSERT INTO plays (track_id, played_at, ms_played, uid) VALUES (?1, ?2, ?3, ?4)",
            params![id, at, ms_played, new_id()],
        )?;
        let counts = play_counts(ms_played, duration);
        if counts {
            tx.execute(
                "UPDATE tracks SET play_count = play_count + 1, last_played_at = ?2 WHERE id=?1",
                params![id, at],
            )?;
        }
        tx.commit()?;
        Ok(())
    }

    /// Remove a track from the library. Returns the removed row so the
    /// caller can delete its files.
    pub fn delete_track(&mut self, id: &str) -> Result<Option<Track>> {
        let Some(track) = self.track(id)? else {
            return Ok(None);
        };
        let tx = self.conn.transaction()?;
        let playlists: Vec<String> = {
            let mut stmt =
                tx.prepare("SELECT DISTINCT playlist_id FROM playlist_items WHERE track_id=?1")?;
            let rows = stmt.query_map([id], |r| r.get(0))?;
            rows.collect::<rusqlite::Result<_>>()?
        };
        tx.execute("DELETE FROM playlist_items WHERE track_id=?1", [id])?;
        for p in &playlists {
            renumber(&tx, p)?;
        }
        tx.execute("DELETE FROM tracks WHERE id=?1", [id])?;
        tx.commit()?;
        Ok(Some(track))
    }

    // ---- albums and artists --------------------------------------------

    pub fn albums(&self) -> Result<Vec<AlbumSummary>> {
        let mut stmt = self.conn.prepare(
            "SELECT album, COALESCE(MAX(album_artist), MIN(artist)), MAX(year), COUNT(*), \
             MAX(art_rel_path) FROM tracks WHERE album IS NOT NULL AND album <> '' \
             GROUP BY album COLLATE NOCASE, COALESCE(album_artist, artist) COLLATE NOCASE \
             ORDER BY album COLLATE NOCASE",
        )?;
        let rows = stmt.query_map([], |r| {
            Ok(AlbumSummary {
                album: r.get(0)?,
                artist: r.get(1)?,
                year: r.get(2)?,
                track_count: r.get(3)?,
                art_rel_path: r.get(4)?,
            })
        })?;
        Ok(rows.collect::<rusqlite::Result<_>>()?)
    }

    pub fn album_tracks(&self, album: &str, artist: &str) -> Result<Vec<Track>> {
        self.query_tracks(
            &format!(
                "SELECT {TRACK_COLS} FROM tracks WHERE album = ?1 COLLATE NOCASE \
                 AND COALESCE(album_artist, artist) = ?2 COLLATE NOCASE \
                 ORDER BY track_no NULLS LAST, title COLLATE NOCASE"
            ),
            &[&album, &artist],
        )
    }

    pub fn artists(&self) -> Result<Vec<ArtistSummary>> {
        let mut stmt = self.conn.prepare(
            "SELECT MIN(artist), COUNT(*), COUNT(DISTINCT NULLIF(album, '')) FROM tracks \
             GROUP BY artist COLLATE NOCASE ORDER BY artist COLLATE NOCASE",
        )?;
        let rows = stmt.query_map([], |r| {
            Ok(ArtistSummary {
                artist: r.get(0)?,
                track_count: r.get(1)?,
                album_count: r.get(2)?,
            })
        })?;
        Ok(rows.collect::<rusqlite::Result<_>>()?)
    }

    pub fn artist_tracks(&self, artist: &str) -> Result<Vec<Track>> {
        self.query_tracks(
            &format!(
                "SELECT {TRACK_COLS} FROM tracks WHERE artist = ?1 COLLATE NOCASE \
                 ORDER BY album COLLATE NOCASE NULLS LAST, track_no, title COLLATE NOCASE"
            ),
            &[&artist],
        )
    }

    // ---- playlists ------------------------------------------------------

    pub fn create_playlist(
        &self,
        name: &str,
        source: Option<&Source>,
        followed: bool,
    ) -> Result<Playlist> {
        let id = new_id();
        let now = now_ms();
        self.conn.execute(
            "INSERT INTO playlists (id, name, created_at, updated_at, provider, provider_id, \
             source_url, followed) VALUES (?1,?2,?3,?3,?4,?5,?6,?7)",
            params![
                id,
                name,
                now,
                source.map(|s| s.provider.as_str()),
                source.map(|s| s.provider_id.as_str()),
                source.map(|s| s.url.as_str()),
                followed
            ],
        )?;
        self.playlist(&id)?
            .ok_or_else(|| DbError::NotFound(format!("playlist {id}")))
    }

    pub fn playlist(&self, id: &str) -> Result<Option<Playlist>> {
        Ok(self
            .conn
            .query_row(
                &format!("SELECT {PLAYLIST_COLS} FROM playlists p WHERE p.id = ?1"),
                [id],
                playlist_from_row,
            )
            .optional()?)
    }

    pub fn playlist_by_source(
        &self,
        provider: Provider,
        provider_id: &str,
    ) -> Result<Option<Playlist>> {
        Ok(self
            .conn
            .query_row(
                &format!(
                    "SELECT {PLAYLIST_COLS} FROM playlists p WHERE p.provider = ?1 AND p.provider_id = ?2"
                ),
                params![provider.as_str(), provider_id],
                playlist_from_row,
            )
            .optional()?)
    }

    pub fn playlists(&self) -> Result<Vec<Playlist>> {
        let mut stmt = self.conn.prepare(&format!(
            "SELECT {PLAYLIST_COLS} FROM playlists p ORDER BY p.name COLLATE NOCASE"
        ))?;
        let rows = stmt.query_map([], playlist_from_row)?;
        Ok(rows.collect::<rusqlite::Result<_>>()?)
    }

    pub fn followed_playlists(&self) -> Result<Vec<Playlist>> {
        Ok(self
            .playlists()?
            .into_iter()
            .filter(|p| p.followed)
            .collect())
    }

    pub fn rename_playlist(&self, id: &str, name: &str) -> Result<()> {
        self.conn.execute(
            "UPDATE playlists SET name=?2, updated_at=?3 WHERE id=?1",
            params![id, name, now_ms()],
        )?;
        Ok(())
    }

    pub fn set_playlist_followed(&self, id: &str, followed: bool) -> Result<()> {
        self.conn.execute(
            "UPDATE playlists SET followed=?2, updated_at=?3 WHERE id=?1",
            params![id, followed, now_ms()],
        )?;
        Ok(())
    }

    pub fn delete_playlist(&self, id: &str) -> Result<()> {
        self.conn
            .execute("DELETE FROM playlists WHERE id=?1", [id])?;
        Ok(())
    }

    /// Replace the whole contents of a playlist, in order.
    pub fn set_playlist_entries(
        &mut self,
        playlist_id: &str,
        entries: &[PlaylistEntry],
    ) -> Result<()> {
        let tx = self.conn.transaction()?;
        tx.execute(
            "DELETE FROM playlist_items WHERE playlist_id=?1",
            [playlist_id],
        )?;
        {
            let mut stmt = tx.prepare(
                "INSERT INTO playlist_items (playlist_id, position, track_id, pending_provider, \
                 pending_provider_id) VALUES (?1,?2,?3,?4,?5)",
            )?;
            for (pos, e) in entries.iter().enumerate() {
                match e {
                    PlaylistEntry::Track(id) => stmt.execute(params![
                        playlist_id,
                        pos as i64,
                        id,
                        None::<&str>,
                        None::<&str>
                    ])?,
                    PlaylistEntry::Pending {
                        provider,
                        provider_id,
                    } => stmt.execute(params![
                        playlist_id,
                        pos as i64,
                        None::<&str>,
                        provider.as_str(),
                        provider_id
                    ])?,
                };
            }
        }
        tx.execute(
            "UPDATE playlists SET updated_at=?2 WHERE id=?1",
            params![playlist_id, now_ms()],
        )?;
        tx.commit()?;
        Ok(())
    }

    pub fn playlist_entries(&self, playlist_id: &str) -> Result<Vec<PlaylistEntry>> {
        let mut stmt = self.conn.prepare(
            "SELECT track_id, pending_provider, pending_provider_id FROM playlist_items \
             WHERE playlist_id=?1 ORDER BY position",
        )?;
        let rows = stmt.query_map([playlist_id], |r| {
            Ok((
                r.get::<_, Option<String>>(0)?,
                r.get::<_, Option<String>>(1)?,
                r.get::<_, Option<String>>(2)?,
            ))
        })?;
        let mut out = Vec::new();
        for row in rows {
            match row? {
                (Some(track), _, _) => out.push(PlaylistEntry::Track(track)),
                (None, Some(p), Some(pid)) => {
                    let provider = Provider::parse(&p)
                        .ok_or_else(|| DbError::Corrupt(format!("provider {p}")))?;
                    out.push(PlaylistEntry::Pending {
                        provider,
                        provider_id: pid,
                    });
                }
                _ => return Err(DbError::Corrupt("empty playlist slot".into())),
            }
        }
        Ok(out)
    }

    pub fn append_to_playlist(&mut self, playlist_id: &str, track_id: &str) -> Result<()> {
        let tx = self.conn.transaction()?;
        tx.execute(
            "INSERT INTO playlist_items (playlist_id, position, track_id) VALUES (?1, \
             (SELECT COALESCE(MAX(position), -1) + 1 FROM playlist_items WHERE playlist_id=?1), ?2)",
            params![playlist_id, track_id],
        )?;
        tx.execute(
            "UPDATE playlists SET updated_at=?2 WHERE id=?1",
            params![playlist_id, now_ms()],
        )?;
        tx.commit()?;
        Ok(())
    }

    /// Playable tracks of a playlist, in playlist order.
    pub fn playlist_tracks(&self, playlist_id: &str) -> Result<Vec<Track>> {
        let cols = TRACK_COLS
            .split(", ")
            .map(|c| format!("t.{}", c.trim()))
            .collect::<Vec<_>>()
            .join(", ");
        self.query_tracks(
            &format!(
                "SELECT {cols} FROM playlist_items i JOIN tracks t ON t.id = i.track_id \
                 WHERE i.playlist_id = ?1 ORDER BY i.position"
            ),
            &[&playlist_id],
        )
    }

    // ---- jobs -----------------------------------------------------------

    pub fn insert_job(&self, kind: JobKind, source: &Source, title: Option<&str>) -> Result<Job> {
        let id = new_id();
        let now = now_ms();
        self.conn.execute(
            "INSERT INTO jobs (id, kind, provider, provider_id, url, title, state, created_at, \
             updated_at, next_attempt_at) VALUES (?1,?2,?3,?4,?5,?6,'queued',?7,?7,0)",
            params![
                id,
                kind.as_str(),
                source.provider.as_str(),
                source.provider_id,
                source.url,
                title,
                now
            ],
        )?;
        self.job(&id)?
            .ok_or_else(|| DbError::NotFound(format!("job {id}")))
    }

    pub fn job(&self, id: &str) -> Result<Option<Job>> {
        let row = self
            .conn
            .query_row(
                &format!("SELECT {JOB_COLS} FROM jobs WHERE id=?1"),
                [id],
                job_from_row,
            )
            .optional()?;
        row.map(finish_job_row).transpose()
    }

    fn query_jobs(&self, sql: &str, args: &[&dyn rusqlite::ToSql]) -> Result<Vec<Job>> {
        let mut stmt = self.conn.prepare(sql)?;
        let rows = stmt.query_map(args, job_from_row)?;
        rows.map(|r| finish_job_row(r?)).collect()
    }

    /// Jobs, newest first. With `only_open`, finished jobs are left out.
    pub fn jobs(&self, only_open: bool, limit: i64) -> Result<Vec<Job>> {
        let filter = if only_open {
            "WHERE state IN ('queued','running','failed')"
        } else {
            ""
        };
        self.query_jobs(
            &format!("SELECT {JOB_COLS} FROM jobs {filter} ORDER BY created_at DESC, rowid DESC LIMIT ?1"),
            &[&limit],
        )
    }

    /// A queued or running job for this item, if there is one.
    pub fn open_job_for(
        &self,
        kind: JobKind,
        provider: Provider,
        provider_id: &str,
    ) -> Result<Option<Job>> {
        Ok(self
            .query_jobs(
                &format!(
                    "SELECT {JOB_COLS} FROM jobs WHERE kind=?1 AND provider=?2 AND provider_id=?3 \
                     AND state IN ('queued','running') LIMIT 1"
                ),
                &[&kind.as_str(), &provider.as_str(), &provider_id],
            )?
            .into_iter()
            .next())
    }

    /// Atomically claim the next runnable job (oldest first; playlists
    /// before tracks so their contents get queued early).
    pub fn claim_next_job(&mut self, now: UnixMillis) -> Result<Option<Job>> {
        let tx = self.conn.transaction()?;
        let id: Option<String> = tx
            .query_row(
                "SELECT id FROM jobs WHERE state='queued' AND next_attempt_at <= ?1 \
                 ORDER BY (kind='playlist') DESC, created_at, rowid LIMIT 1",
                [now],
                |r| r.get(0),
            )
            .optional()?;
        let Some(id) = id else { return Ok(None) };
        tx.execute(
            "UPDATE jobs SET state='running', attempts = attempts + 1, error = NULL, \
             updated_at=?2 WHERE id=?1",
            params![id, now],
        )?;
        tx.commit()?;
        self.job(&id)
    }

    /// Earliest time at which a queued job becomes runnable, if any is queued.
    pub fn next_job_time(&self) -> Result<Option<UnixMillis>> {
        Ok(self.conn.query_row(
            "SELECT MIN(next_attempt_at) FROM jobs WHERE state='queued'",
            [],
            |r| r.get(0),
        )?)
    }

    pub fn set_job_progress(
        &self,
        id: &str,
        bytes_done: i64,
        bytes_total: Option<i64>,
    ) -> Result<()> {
        self.conn.execute(
            "UPDATE jobs SET bytes_done=?2, bytes_total=COALESCE(?3, bytes_total), updated_at=?4 WHERE id=?1",
            params![id, bytes_done, bytes_total, now_ms()],
        )?;
        Ok(())
    }

    pub fn set_job_title(&self, id: &str, title: &str) -> Result<()> {
        self.conn
            .execute("UPDATE jobs SET title=?2 WHERE id=?1", params![id, title])?;
        Ok(())
    }

    pub fn finish_job(&self, id: &str) -> Result<()> {
        self.conn.execute(
            "UPDATE jobs SET state='done', error=NULL, updated_at=?2 WHERE id=?1",
            params![id, now_ms()],
        )?;
        Ok(())
    }

    /// Record a failure. With `retry_at` the job goes back to the queue;
    /// without it the job is marked failed for good.
    pub fn fail_job(&self, id: &str, error: &str, retry_at: Option<UnixMillis>) -> Result<()> {
        let state = if retry_at.is_some() {
            "queued"
        } else {
            "failed"
        };
        self.conn.execute(
            "UPDATE jobs SET state=?2, error=?3, next_attempt_at=COALESCE(?4, next_attempt_at), \
             updated_at=?5 WHERE id=?1",
            params![id, state, error, retry_at, now_ms()],
        )?;
        Ok(())
    }

    /// Put a failed job back in the queue with a fresh attempt budget.
    pub fn retry_job(&self, id: &str) -> Result<()> {
        self.conn.execute(
            "UPDATE jobs SET state='queued', attempts=0, next_attempt_at=0, updated_at=?2 \
             WHERE id=?1 AND state='failed'",
            params![id, now_ms()],
        )?;
        Ok(())
    }

    /// Forget one download that is not running right now. Returns whether
    /// there was one to forget.
    pub fn remove_job(&self, id: &str) -> Result<bool> {
        Ok(self
            .conn
            .execute("DELETE FROM jobs WHERE id=?1 AND state != 'running'", [id])?
            > 0)
    }

    /// Jobs left `running` by a crash or forced quit go back to the queue.
    pub fn requeue_interrupted_jobs(&self) -> Result<usize> {
        Ok(self.conn.execute(
            "UPDATE jobs SET state='queued', next_attempt_at=0 WHERE state='running'",
            [],
        )?)
    }

    pub fn clear_finished_jobs(&self) -> Result<usize> {
        Ok(self
            .conn
            .execute("DELETE FROM jobs WHERE state='done'", [])?)
    }

    // ---- stats ----------------------------------------------------------

    pub fn stats(&self) -> Result<LibraryStats> {
        let (track_count, total_bytes, total_duration_ms, total_plays) = self.conn.query_row(
            "SELECT COUNT(*), COALESCE(SUM(file_bytes),0), COALESCE(SUM(duration_ms),0), \
             COALESCE(SUM(play_count),0) FROM tracks",
            [],
            |r| Ok((r.get(0)?, r.get(1)?, r.get(2)?, r.get(3)?)),
        )?;
        let playlist_count = self
            .conn
            .query_row("SELECT COUNT(*) FROM playlists", [], |r| r.get(0))?;
        let total_ms_played =
            self.conn
                .query_row("SELECT COALESCE(SUM(ms_played),0) FROM plays", [], |r| {
                    r.get(0)
                })?;
        Ok(LibraryStats {
            track_count,
            playlist_count,
            total_bytes,
            total_duration_ms,
            total_plays,
            total_ms_played,
        })
    }
}

/// Close gaps in a playlist's positions after rows were removed.
fn renumber(tx: &rusqlite::Transaction<'_>, playlist_id: &str) -> rusqlite::Result<()> {
    let positions: Vec<i64> = {
        let mut stmt = tx.prepare(
            "SELECT position FROM playlist_items WHERE playlist_id=?1 ORDER BY position",
        )?;
        let rows = stmt.query_map([playlist_id], |r| r.get(0))?;
        rows.collect::<rusqlite::Result<_>>()?
    };
    for (new, old) in positions.into_iter().enumerate() {
        if new as i64 != old {
            tx.execute(
                "UPDATE playlist_items SET position=?3 WHERE playlist_id=?1 AND position=?2",
                params![playlist_id, old, new as i64],
            )?;
        }
    }
    Ok(())
}

#[cfg(test)]
mod tests;
