//! Schema migrations. Each entry runs once, in order; the number of applied
//! entries is kept in SQLite's `user_version`. Never edit an entry that has
//! shipped — append a new one.

use rusqlite::Connection;

const MIGRATIONS: &[&str] = &[
    // 1: initial schema
    r#"
    CREATE TABLE tracks (
        pk              INTEGER PRIMARY KEY,
        id              TEXT NOT NULL UNIQUE,
        title           TEXT NOT NULL,
        artist          TEXT NOT NULL,
        album           TEXT,
        album_artist    TEXT,
        year            INTEGER,
        track_no        INTEGER,
        duration_ms     INTEGER NOT NULL DEFAULT 0,
        codec           TEXT NOT NULL,
        bitrate_kbps    INTEGER,
        sample_rate_hz  INTEGER,
        rel_path        TEXT NOT NULL,
        file_bytes      INTEGER NOT NULL DEFAULT 0,
        art_rel_path    TEXT,
        favourite       INTEGER NOT NULL DEFAULT 0,
        play_count      INTEGER NOT NULL DEFAULT 0,
        last_played_at  INTEGER,
        added_at        INTEGER NOT NULL,
        provider        TEXT,
        provider_id     TEXT,
        source_url      TEXT,
        meta_locked     INTEGER NOT NULL DEFAULT 0
    );
    CREATE UNIQUE INDEX tracks_source ON tracks(provider, provider_id)
        WHERE provider IS NOT NULL;
    CREATE INDEX tracks_artist ON tracks(artist COLLATE NOCASE);
    CREATE INDEX tracks_album ON tracks(album COLLATE NOCASE);
    CREATE INDEX tracks_added ON tracks(added_at);

    CREATE VIRTUAL TABLE tracks_fts USING fts5(
        title, artist, album,
        content='tracks', content_rowid='pk',
        tokenize='unicode61 remove_diacritics 2'
    );
    CREATE TRIGGER tracks_ai AFTER INSERT ON tracks BEGIN
        INSERT INTO tracks_fts(rowid, title, artist, album)
        VALUES (new.pk, new.title, new.artist, new.album);
    END;
    CREATE TRIGGER tracks_ad AFTER DELETE ON tracks BEGIN
        INSERT INTO tracks_fts(tracks_fts, rowid, title, artist, album)
        VALUES ('delete', old.pk, old.title, old.artist, old.album);
    END;
    CREATE TRIGGER tracks_au AFTER UPDATE OF title, artist, album ON tracks BEGIN
        INSERT INTO tracks_fts(tracks_fts, rowid, title, artist, album)
        VALUES ('delete', old.pk, old.title, old.artist, old.album);
        INSERT INTO tracks_fts(rowid, title, artist, album)
        VALUES (new.pk, new.title, new.artist, new.album);
    END;

    CREATE TABLE playlists (
        id           TEXT PRIMARY KEY,
        name         TEXT NOT NULL,
        created_at   INTEGER NOT NULL,
        updated_at   INTEGER NOT NULL,
        provider     TEXT,
        provider_id  TEXT,
        source_url   TEXT,
        followed     INTEGER NOT NULL DEFAULT 0
    );
    CREATE UNIQUE INDEX playlists_source ON playlists(provider, provider_id)
        WHERE provider IS NOT NULL;

    -- A slot holds either a library track or a song not downloaded yet.
    CREATE TABLE playlist_items (
        playlist_id          TEXT NOT NULL REFERENCES playlists(id) ON DELETE CASCADE,
        position             INTEGER NOT NULL,
        track_id             TEXT REFERENCES tracks(id),
        pending_provider     TEXT,
        pending_provider_id  TEXT,
        PRIMARY KEY (playlist_id, position),
        CHECK ((track_id IS NOT NULL) <> (pending_provider_id IS NOT NULL))
    ) WITHOUT ROWID;
    CREATE INDEX playlist_items_track ON playlist_items(track_id);
    CREATE INDEX playlist_items_pending
        ON playlist_items(pending_provider, pending_provider_id)
        WHERE pending_provider_id IS NOT NULL;

    CREATE TABLE jobs (
        id               TEXT PRIMARY KEY,
        kind             TEXT NOT NULL,
        provider         TEXT NOT NULL,
        provider_id      TEXT NOT NULL,
        url              TEXT NOT NULL,
        title            TEXT,
        state            TEXT NOT NULL,
        bytes_done       INTEGER NOT NULL DEFAULT 0,
        bytes_total      INTEGER,
        error            TEXT,
        attempts         INTEGER NOT NULL DEFAULT 0,
        created_at       INTEGER NOT NULL,
        updated_at       INTEGER NOT NULL,
        next_attempt_at  INTEGER NOT NULL DEFAULT 0
    );
    CREATE INDEX jobs_state ON jobs(state, next_attempt_at);

    CREATE TABLE plays (
        id         INTEGER PRIMARY KEY,
        track_id   TEXT NOT NULL REFERENCES tracks(id) ON DELETE CASCADE,
        played_at  INTEGER NOT NULL,
        ms_played  INTEGER NOT NULL
    );
    CREATE INDEX plays_track ON plays(track_id);
    CREATE INDEX plays_time ON plays(played_at);
    "#,
    // 2: syncing between devices
    r#"
    -- Hash of the audio file, so another device can check what it received.
    ALTER TABLE tracks ADD COLUMN sha256 TEXT;
    -- When the favourite flag last changed, so the newest change wins.
    ALTER TABLE tracks ADD COLUMN favourite_at INTEGER NOT NULL DEFAULT 0;
    ALTER TABLE tracks ADD COLUMN favourite_unsynced INTEGER NOT NULL DEFAULT 0;

    -- A play has an id of its own, so a play reported twice counts once.
    ALTER TABLE plays ADD COLUMN uid TEXT;
    ALTER TABLE plays ADD COLUMN unsynced INTEGER NOT NULL DEFAULT 1;
    UPDATE plays SET uid = 'local-' || id WHERE uid IS NULL;
    CREATE UNIQUE INDEX plays_uid ON plays(uid);

    CREATE TABLE kv (
        key    TEXT PRIMARY KEY,
        value  TEXT NOT NULL
    ) WITHOUT ROWID;

    -- Phones this computer shares its library with.
    CREATE TABLE devices (
        id            TEXT PRIMARY KEY,
        name          TEXT NOT NULL,
        key_hex       TEXT NOT NULL,
        created_at    INTEGER NOT NULL,
        last_seen_at  INTEGER
    );

    -- Links added on a phone, waiting to be handed to the computer.
    CREATE TABLE outbox_links (
        id              TEXT PRIMARY KEY,
        url             TEXT NOT NULL,
        whole_playlist  INTEGER NOT NULL,
        created_at      INTEGER NOT NULL
    );
    "#,
    // 3: loudness, lyrics
    r#"
    ALTER TABLE tracks ADD COLUMN loudness_lufs REAL;
    ALTER TABLE tracks ADD COLUMN peak REAL;
    ALTER TABLE tracks ADD COLUMN lyrics_at INTEGER;

    -- One row per song that was looked up; empty when nothing was found.
    CREATE TABLE lyrics (
        track_id      TEXT PRIMARY KEY REFERENCES tracks(id) ON DELETE CASCADE,
        synced        TEXT,
        plain         TEXT,
        instrumental  INTEGER NOT NULL DEFAULT 0,
        source        TEXT,
        updated_at    INTEGER NOT NULL
    );
    "#,
    // 4: trimming (play only part of a song)
    r#"
    ALTER TABLE tracks ADD COLUMN trim_start_ms INTEGER;
    ALTER TABLE tracks ADD COLUMN trim_end_ms INTEGER;
    ALTER TABLE tracks ADD COLUMN trim_at INTEGER NOT NULL DEFAULT 0;
    ALTER TABLE tracks ADD COLUMN trim_unsynced INTEGER NOT NULL DEFAULT 0;
    "#,
];

pub fn migrate(conn: &mut Connection) -> rusqlite::Result<()> {
    let current: i64 = conn.query_row("PRAGMA user_version", [], |r| r.get(0))?;
    for (index, sql) in MIGRATIONS.iter().enumerate().skip(current as usize) {
        let tx = conn.transaction()?;
        tx.execute_batch(sql)?;
        tx.pragma_update(None, "user_version", (index + 1) as i64)?;
        tx.commit()?;
    }
    Ok(())
}
