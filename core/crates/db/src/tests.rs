use super::*;

fn track(title: &str, artist: &str, album: Option<&str>, video: &str) -> Track {
    Track {
        id: new_id(),
        title: title.into(),
        artist: artist.into(),
        album: album.map(Into::into),
        album_artist: None,
        year: Some(2020),
        track_no: None,
        duration_ms: 200_000,
        codec: "opus".into(),
        bitrate_kbps: Some(160),
        sample_rate_hz: Some(48_000),
        rel_path: format!("media/{video}.webm"),
        file_bytes: 4_000_000,
        art_rel_path: None,
        favourite: false,
        play_count: 0,
        last_played_at: None,
        added_at: now_ms(),
        source: Some(Source::youtube_video(video)),
        meta_locked: false,
    }
}

#[test]
fn migrates_and_reopens() {
    let dir = std::env::temp_dir().join(format!("cadence-db-{}", new_id()));
    std::fs::create_dir_all(&dir).unwrap();
    let path = dir.join("library.sqlite");
    {
        let mut lib = Library::open(&path).unwrap();
        assert_eq!(lib.schema_version().unwrap(), 1);
        lib.insert_track(&track("One", "A", None, "v1")).unwrap();
    }
    let lib = Library::open(&path).unwrap();
    assert_eq!(lib.schema_version().unwrap(), 1);
    assert_eq!(lib.stats().unwrap().track_count, 1);
    std::fs::remove_dir_all(dir).unwrap();
}

#[test]
fn track_round_trip_and_dedupe() {
    let mut lib = Library::open_in_memory().unwrap();
    let t = track("Song", "Artist", Some("Album"), "abc123XYZ_-");
    lib.insert_track(&t).unwrap();
    assert_eq!(lib.track(&t.id).unwrap().unwrap(), t);
    assert_eq!(
        lib.track_by_source(Provider::YouTube, "abc123XYZ_-")
            .unwrap()
            .unwrap()
            .id,
        t.id
    );
    assert!(lib
        .track_by_source(Provider::YouTube, "missing")
        .unwrap()
        .is_none());

    // Same video again is rejected by the unique source index.
    let dup = track("Song again", "Artist", None, "abc123XYZ_-");
    assert!(lib.insert_track(&dup).is_err());

    // Local files have no source and never collide.
    let mut local = track("Local", "Me", None, "x");
    local.source = None;
    lib.insert_track(&local).unwrap();
    let mut local2 = track("Local 2", "Me", None, "y");
    local2.source = None;
    lib.insert_track(&local2).unwrap();
}

#[test]
fn search_is_prefix_based_and_tracks_edits() {
    let mut lib = Library::open_in_memory().unwrap();
    let a = track("Midnight Rain", "Aurora Lane", Some("Night Drive"), "v1");
    let b = track("Morning Sun", "Beacon", Some("Daybreak"), "v2");
    let c = track("Café del Mar", "Élan", None, "v3");
    for t in [&a, &b, &c] {
        lib.insert_track(t).unwrap();
    }
    fn ids_in(lib: &Library, q: &str) -> Vec<String> {
        lib.search_tracks(q, 10)
            .unwrap()
            .into_iter()
            .map(|t| t.id)
            .collect()
    }
    assert_eq!(ids_in(&lib, "midn"), vec![a.id.clone()]);
    assert_eq!(ids_in(&lib, "aurora rain"), vec![a.id.clone()]);
    assert_eq!(ids_in(&lib, "daybr"), vec![b.id.clone()]);
    assert_eq!(
        ids_in(&lib, "cafe elan"),
        vec![c.id.clone()],
        "diacritics are folded"
    );
    assert!(ids_in(&lib, "   ").is_empty());
    assert!(
        ids_in(&lib, "\"*) OR (").is_empty(),
        "query syntax is neutralised"
    );

    lib.update_track_meta(
        &a.id,
        &TrackMeta {
            title: "Dawn Chorus".into(),
            artist: "Aurora Lane".into(),
            ..Default::default()
        },
    )
    .unwrap();
    assert!(ids_in(&lib, "midnight").is_empty());
    assert_eq!(ids_in(&lib, "dawn"), vec![a.id.clone()]);
    assert!(lib.track(&a.id).unwrap().unwrap().meta_locked);

    lib.delete_track(&a.id).unwrap();
    assert!(ids_in(&lib, "dawn").is_empty());
}

#[test]
fn sorting_albums_and_artists() {
    let mut lib = Library::open_in_memory().unwrap();
    let mut a = track("b-side", "Zed", Some("Second"), "v1");
    a.added_at = 100;
    let mut b = track("A-side", "alpha", Some("First"), "v2");
    b.added_at = 200;
    let mut c = track("Coda", "Alpha", Some("First"), "v3");
    c.added_at = 300;
    for t in [&a, &b, &c] {
        lib.insert_track(t).unwrap();
    }
    let titles = |s| -> Vec<String> {
        lib.tracks(s, 50, 0)
            .unwrap()
            .into_iter()
            .map(|t| t.title)
            .collect()
    };
    assert_eq!(titles(TrackSort::Title), ["A-side", "b-side", "Coda"]);
    assert_eq!(
        titles(TrackSort::RecentlyAdded),
        ["Coda", "A-side", "b-side"]
    );
    assert_eq!(
        lib.tracks(TrackSort::Title, 1, 1).unwrap()[0].title,
        "b-side"
    );

    let albums = lib.albums().unwrap();
    assert_eq!(albums.len(), 2);
    assert_eq!(albums[0].album, "First");
    assert_eq!(albums[0].track_count, 2, "artist grouping ignores case");
    assert_eq!(lib.album_tracks("first", "ALPHA").unwrap().len(), 2);

    let artists = lib.artists().unwrap();
    assert_eq!(artists.len(), 2);
    assert_eq!(artists[0].track_count, 2);
    assert_eq!(lib.artist_tracks("alpha").unwrap().len(), 2);
}

#[test]
fn plays_count_only_real_listens() {
    let mut lib = Library::open_in_memory().unwrap();
    let t = track("Song", "Artist", None, "v1");
    lib.insert_track(&t).unwrap();
    lib.record_play(&t.id, 20_000, 1000).unwrap(); // skipped early
    assert_eq!(lib.track(&t.id).unwrap().unwrap().play_count, 0);
    lib.record_play(&t.id, 150_000, 2000).unwrap(); // more than half
    let got = lib.track(&t.id).unwrap().unwrap();
    assert_eq!(got.play_count, 1);
    assert_eq!(got.last_played_at, Some(2000));
    let stats = lib.stats().unwrap();
    assert_eq!(stats.total_plays, 1);
    assert_eq!(stats.total_ms_played, 170_000);
    assert!(lib.record_play("nope", 1, 1).is_err());

    lib.set_favourite(&t.id, true).unwrap();
    assert_eq!(lib.favourites().unwrap().len(), 1);
}

#[test]
fn playlists_resolve_pending_entries_when_tracks_arrive() {
    let mut lib = Library::open_in_memory().unwrap();
    let have = track("Have", "A", None, "v1");
    lib.insert_track(&have).unwrap();

    let src = Source::youtube_playlist("PL123");
    let p = lib.create_playlist("Mix", Some(&src), true).unwrap();
    assert_eq!(
        lib.playlist_by_source(Provider::YouTube, "PL123")
            .unwrap()
            .unwrap()
            .id,
        p.id
    );

    let pending = |v: &str| PlaylistEntry::Pending {
        provider: Provider::YouTube,
        provider_id: v.into(),
    };
    lib.set_playlist_entries(
        &p.id,
        &[
            pending("v2"),
            PlaylistEntry::Track(have.id.clone()),
            pending("v3"),
        ],
    )
    .unwrap();
    let got = lib.playlist(&p.id).unwrap().unwrap();
    assert_eq!((got.track_count, got.pending_count), (1, 2));
    assert_eq!(lib.playlist_tracks(&p.id).unwrap().len(), 1);

    // v3 arrives before v2: order must still follow the playlist.
    let third = track("Third", "A", None, "v3");
    lib.insert_track(&third).unwrap();
    let first = track("First", "A", None, "v2");
    lib.insert_track(&first).unwrap();
    let titles: Vec<String> = lib
        .playlist_tracks(&p.id)
        .unwrap()
        .into_iter()
        .map(|t| t.title)
        .collect();
    assert_eq!(titles, ["First", "Have", "Third"]);
    assert_eq!(lib.playlist(&p.id).unwrap().unwrap().pending_count, 0);

    // Deleting a track closes the gap.
    lib.delete_track(&have.id).unwrap();
    assert_eq!(
        lib.playlist_entries(&p.id).unwrap(),
        vec![
            PlaylistEntry::Track(first.id.clone()),
            PlaylistEntry::Track(third.id.clone())
        ]
    );
    lib.append_to_playlist(&p.id, &first.id).unwrap();
    assert_eq!(lib.playlist_tracks(&p.id).unwrap().len(), 3);

    lib.rename_playlist(&p.id, "Renamed").unwrap();
    assert_eq!(lib.playlists().unwrap()[0].name, "Renamed");
    assert_eq!(lib.followed_playlists().unwrap().len(), 1);
    lib.delete_playlist(&p.id).unwrap();
    assert!(lib.playlists().unwrap().is_empty());
}

#[test]
fn job_queue_lifecycle() {
    let mut lib = Library::open_in_memory().unwrap();
    let t1 = lib
        .insert_job(JobKind::Track, &Source::youtube_video("v1"), None)
        .unwrap();
    let pl = lib
        .insert_job(JobKind::Playlist, &Source::youtube_playlist("PL1"), None)
        .unwrap();
    assert!(lib
        .open_job_for(JobKind::Track, Provider::YouTube, "v1")
        .unwrap()
        .is_some());
    assert!(lib
        .open_job_for(JobKind::Track, Provider::YouTube, "v9")
        .unwrap()
        .is_none());

    // Playlists are claimed first even when queued later.
    let claimed = lib.claim_next_job(now_ms()).unwrap().unwrap();
    assert_eq!(claimed.id, pl.id);
    assert_eq!(claimed.state, JobState::Running);
    assert_eq!(claimed.attempts, 1);
    lib.finish_job(&pl.id).unwrap();

    let claimed = lib.claim_next_job(now_ms()).unwrap().unwrap();
    assert_eq!(claimed.id, t1.id);
    lib.set_job_progress(&t1.id, 500, Some(1000)).unwrap();
    lib.set_job_progress(&t1.id, 700, None).unwrap();
    let j = lib.job(&t1.id).unwrap().unwrap();
    assert_eq!((j.bytes_done, j.bytes_total), (700, Some(1000)));

    // Retry with backoff: not runnable until its time comes.
    let later = now_ms() + 60_000;
    lib.fail_job(&t1.id, "network", Some(later)).unwrap();
    assert!(lib.claim_next_job(now_ms()).unwrap().is_none());
    assert_eq!(lib.next_job_time().unwrap(), Some(later));
    let again = lib.claim_next_job(later).unwrap().unwrap();
    assert_eq!(again.attempts, 2);

    lib.fail_job(&t1.id, "gone", None).unwrap();
    assert_eq!(lib.job(&t1.id).unwrap().unwrap().state, JobState::Failed);
    assert!(lib
        .open_job_for(JobKind::Track, Provider::YouTube, "v1")
        .unwrap()
        .is_none());
    assert_eq!(lib.jobs(true, 10).unwrap().len(), 1);
    assert_eq!(lib.jobs(false, 10).unwrap().len(), 2);

    lib.retry_job(&t1.id).unwrap();
    let j = lib.claim_next_job(now_ms()).unwrap().unwrap();
    assert_eq!(j.attempts, 1);
    assert_eq!(lib.requeue_interrupted_jobs().unwrap(), 1);
    assert_eq!(lib.clear_finished_jobs().unwrap(), 1);
}
