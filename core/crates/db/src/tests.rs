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
        loudness_lufs: None,
        peak: None,
        lyrics_at: None,
        trim_start_ms: None,
        trim_end_ms: None,
    }
}

#[test]
fn migrates_and_reopens() {
    let dir = std::env::temp_dir().join(format!("cadence-db-{}", new_id()));
    std::fs::create_dir_all(&dir).unwrap();
    let path = dir.join("library.sqlite");
    {
        let mut lib = Library::open(&path).unwrap();
        assert_eq!(lib.schema_version().unwrap(), 4);
        lib.insert_track(&track("One", "A", None, "v1")).unwrap();
    }
    let lib = Library::open(&path).unwrap();
    assert_eq!(lib.schema_version().unwrap(), 4);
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

#[test]
fn favourites_settle_on_the_newest_change() {
    let mut lib = Library::open_in_memory().unwrap();
    let t = track("Song", "Artist", None, "v1");
    lib.insert_track(&t).unwrap();

    lib.set_favourite(&t.id, true).unwrap();
    let pending = lib.unsynced_favourites().unwrap();
    assert_eq!(pending.len(), 1);
    let (_, value, at) = pending[0].clone();
    assert!(value);

    // An older change from the other device loses; a newer one wins.
    assert!(!lib.apply_remote_favourite(&t.id, false, at - 1).unwrap());
    assert!(lib.track(&t.id).unwrap().unwrap().favourite);
    assert!(lib.apply_remote_favourite(&t.id, false, at + 1).unwrap());
    assert!(!lib.track(&t.id).unwrap().unwrap().favourite);
    assert!(lib.unsynced_favourites().unwrap().is_empty());

    // Delivered only if it did not change again in the meantime.
    lib.set_favourite(&t.id, true).unwrap();
    let (_, _, at) = lib.unsynced_favourites().unwrap()[0].clone();
    lib.mark_favourite_synced(&t.id, at - 1).unwrap();
    assert_eq!(lib.unsynced_favourites().unwrap().len(), 1);
    lib.mark_favourite_synced(&t.id, at).unwrap();
    assert!(lib.unsynced_favourites().unwrap().is_empty());
}

#[test]
fn a_play_reported_twice_counts_once() {
    let mut phone = Library::open_in_memory().unwrap();
    let mut mac = Library::open_in_memory().unwrap();
    let t = track("Song", "Artist", None, "v1");
    phone.insert_track(&t).unwrap();
    mac.insert_track(&t).unwrap();

    phone.record_play(&t.id, 150_000, 1_000).unwrap(); // over half of 200 s
    phone.record_play(&t.id, 10_000, 2_000).unwrap(); // a skip
    let plays = phone.unsynced_plays(100).unwrap();
    assert_eq!(plays.len(), 2);

    for play in &plays {
        assert!(mac.import_play(play).unwrap());
    }
    for play in &plays {
        assert!(!mac.import_play(play).unwrap(), "second time is ignored");
    }
    let on_mac = mac.track(&t.id).unwrap().unwrap();
    assert_eq!(on_mac.play_count, 1);
    assert_eq!(on_mac.last_played_at, Some(1_000));
    assert_eq!(mac.stats().unwrap().total_ms_played, 160_000);

    phone
        .mark_plays_synced(&plays.iter().map(|p| p.uid.clone()).collect::<Vec<_>>())
        .unwrap();
    assert!(phone.unsynced_plays(100).unwrap().is_empty());

    // A play of a track this library does not have is dropped.
    let stray = PlayRecord {
        uid: "x".into(),
        track_id: "nope".into(),
        played_at: 1,
        ms_played: 1,
    };
    assert!(!mac.import_play(&stray).unwrap());
}

#[test]
fn syncing_a_track_keeps_its_identity() {
    let mut mac = Library::open_in_memory().unwrap();
    let mut phone = Library::open_in_memory().unwrap();
    let mut t = track("Song", "Artist", Some("Album"), "v1");
    t.favourite = true;
    mac.insert_track(&t).unwrap();

    phone.sync_upsert_track(&t, "abc").unwrap();
    let copy = phone.track(&t.id).unwrap().unwrap();
    assert_eq!(copy.title, "Song");
    assert!(!copy.favourite, "favourites travel separately");
    assert_eq!(phone.track_sha256(&t.id).unwrap().as_deref(), Some("abc"));
    assert_eq!(phone.search_tracks("song", 10).unwrap().len(), 1);

    // A later edit on the computer reaches the phone, and search follows.
    t.title = "Renamed".into();
    t.play_count = 3;
    phone.sync_upsert_track(&t, "def").unwrap();
    let copy = phone.track(&t.id).unwrap().unwrap();
    assert_eq!((copy.title.as_str(), copy.play_count), ("Renamed", 3));
    assert!(phone.search_tracks("song", 10).unwrap().is_empty());
    assert_eq!(phone.search_tracks("renamed", 10).unwrap().len(), 1);
}

#[test]
fn playlists_mirror_order_and_skip_missing_tracks() {
    let mut mac = Library::open_in_memory().unwrap();
    let mut phone = Library::open_in_memory().unwrap();
    let a = track("A", "x", None, "v1");
    let b = track("B", "x", None, "v2");
    let c = track("C", "x", None, "v3");
    for t in [&a, &b, &c] {
        mac.insert_track(t).unwrap();
    }
    let list = mac.create_playlist("Mix", None, false).unwrap();
    phone.sync_upsert_track(&a, "1").unwrap();
    phone.sync_upsert_track(&c, "3").unwrap(); // b is not on the phone

    let ids = vec![c.id.clone(), b.id.clone(), a.id.clone()];
    phone.sync_upsert_playlist(&list, &ids).unwrap();
    let on_phone = phone.playlist_tracks(&list.id).unwrap();
    assert_eq!(
        on_phone
            .iter()
            .map(|t| t.title.as_str())
            .collect::<Vec<_>>(),
        ["C", "A"]
    );
    assert_eq!(
        phone.playlist(&list.id).unwrap().unwrap().updated_at,
        list.updated_at
    );

    // Another playlist that no longer exists on the computer goes away.
    let gone = phone.create_playlist("Old", None, false).unwrap();
    assert_eq!(
        phone
            .delete_playlists_except(std::slice::from_ref(&list.id))
            .unwrap(),
        1
    );
    assert!(phone.playlist(&gone.id).unwrap().is_none());
}

#[test]
fn devices_links_and_settings() {
    let lib = Library::open_in_memory().unwrap();
    lib.save_device("d1", "Aman's iPhone", "aa").unwrap();
    lib.save_device("d1", "Aman's iPhone", "bb").unwrap(); // pairs again
    assert_eq!(lib.devices().unwrap().len(), 1);
    assert_eq!(lib.device("d1").unwrap().unwrap().key_hex, "bb");
    lib.touch_device("d1").unwrap();
    assert!(lib.device("d1").unwrap().unwrap().last_seen_at.is_some());
    lib.remove_device("d1").unwrap();
    assert!(lib.device("d1").unwrap().is_none());

    let one = lib
        .queue_link("https://youtu.be/aaaaaaaaaaa", true)
        .unwrap();
    let two = lib
        .queue_link("https://youtu.be/bbbbbbbbbbb", false)
        .unwrap();
    assert_eq!(lib.queued_links().unwrap(), vec![one.clone(), two.clone()]);
    lib.delete_queued_links(&[one.id]).unwrap();
    assert_eq!(lib.queued_links().unwrap(), vec![two]);

    assert_eq!(lib.kv_get("k").unwrap(), None);
    lib.kv_set("k", "1").unwrap();
    lib.kv_set("k", "2").unwrap();
    assert_eq!(lib.kv_get("k").unwrap().as_deref(), Some("2"));
    lib.kv_delete("k").unwrap();
    assert_eq!(lib.kv_get("k").unwrap(), None);
}

#[test]
fn loudness_lyrics_and_art_are_kept_and_found_missing() {
    let mut lib = Library::open_in_memory().unwrap();
    let a = track("A", "X", None, "aaaaaaaaaaa");
    let b = track("B", "X", None, "bbbbbbbbbbb");
    lib.insert_track(&a).unwrap();
    lib.insert_track(&b).unwrap();

    assert_eq!(lib.tracks_needing_loudness(10).unwrap().len(), 2);
    lib.set_loudness(&a.id, -8.25, 0.99).unwrap();
    let left = lib.tracks_needing_loudness(10).unwrap();
    assert_eq!(left.len(), 1);
    assert_eq!(left[0].id, b.id);
    let stored = lib.track(&a.id).unwrap().unwrap();
    assert_eq!(
        (stored.loudness_lufs, stored.peak),
        (Some(-8.25), Some(0.99))
    );
    assert!(lib.set_loudness("nope", -1.0, 1.0).is_err());

    assert_eq!(lib.tracks_needing_art(10).unwrap().len(), 2);
    lib.set_track_art(&a.id, Some("art/aa/a.jpg")).unwrap();
    assert_eq!(lib.tracks_needing_art(10).unwrap().len(), 1);

    let lyrics = Lyrics {
        synced: Some("[00:01.00]la".into()),
        plain: None,
        instrumental: false,
        source: Some("lrclib".into()),
        updated_at: 42,
    };
    lib.set_lyrics(&a.id, &lyrics).unwrap();
    assert_eq!(lib.lyrics(&a.id).unwrap(), Some(lyrics));
    assert_eq!(lib.track(&a.id).unwrap().unwrap().lyrics_at, Some(42));
    assert_eq!(lib.tracks_needing_lyrics(10).unwrap().len(), 1);
    lib.forget_lyrics(&a.id).unwrap();
    assert_eq!(lib.lyrics(&a.id).unwrap(), None);
    assert_eq!(lib.tracks_needing_lyrics(10).unwrap().len(), 2);

    // Deleting the song deletes its lyrics.
    lib.set_lyrics(
        &b.id,
        &Lyrics {
            updated_at: 1,
            ..Default::default()
        },
    )
    .unwrap();
    lib.delete_track(&b.id).unwrap();
    assert_eq!(lib.lyrics(&b.id).unwrap(), None);
}

#[test]
fn a_trim_is_kept_tidied_and_settles_on_the_newest_change() {
    let mut lib = Library::open_in_memory().unwrap();
    let t = track("Song", "Artist", None, "v1"); // 200 s long
    lib.insert_track(&t).unwrap();
    let trim = |lib: &Library| {
        let t = lib.track(&t.id).unwrap().unwrap();
        (t.trim_start_ms, t.trim_end_ms)
    };
    assert_eq!(trim(&lib), (None, None));

    assert!(lib.set_trim(&t.id, Some(12_000), Some(185_000)).unwrap());
    assert_eq!(trim(&lib), (Some(12_000), Some(185_000)));
    // Only one end, and values outside the song are pulled back into it.
    assert!(lib.set_trim(&t.id, Some(-5), Some(900_000)).unwrap());
    assert_eq!(trim(&lib), (None, None));
    assert!(lib.set_trim(&t.id, None, Some(150_000)).unwrap());
    assert_eq!(trim(&lib), (None, Some(150_000)));
    // Too little left to play, or no such song: refused, nothing changes.
    assert!(!lib.set_trim(&t.id, Some(100_000), Some(100_500)).unwrap());
    assert!(!lib.set_trim(&t.id, Some(150_000), Some(20_000)).unwrap());
    assert!(!lib.set_trim("nope", Some(1_000), None).unwrap());
    assert_eq!(trim(&lib), (None, Some(150_000)));

    // An older change from the other device loses; a newer one wins.
    let (_, _, _, at) = lib.unsynced_trims().unwrap()[0].clone();
    assert!(!lib
        .apply_remote_trim(&t.id, Some(3_000), None, at - 1)
        .unwrap());
    assert_eq!(trim(&lib), (None, Some(150_000)));
    assert!(lib
        .apply_remote_trim(&t.id, Some(3_000), None, at + 1)
        .unwrap());
    assert_eq!(trim(&lib), (Some(3_000), None));
    assert!(lib.unsynced_trims().unwrap().is_empty());
    assert_eq!(lib.trim_times().unwrap()[&t.id], at + 1);

    // Delivered only if it did not change again in the meantime.
    std::thread::sleep(std::time::Duration::from_millis(3));
    assert!(lib.set_trim(&t.id, None, None).unwrap());
    let (_, start, end, at) = lib.unsynced_trims().unwrap()[0].clone();
    assert_eq!((start, end), (None, None));
    lib.mark_trim_synced(&t.id, at - 1).unwrap();
    assert_eq!(lib.unsynced_trims().unwrap().len(), 1);
    lib.mark_trim_synced(&t.id, at).unwrap();
    assert!(lib.unsynced_trims().unwrap().is_empty());

    // A listen is judged against what is left to play: 60 s is under half
    // of the whole 200 s song, but over half of 100 s.
    let plays = |lib: &Library| lib.track(&t.id).unwrap().unwrap().play_count;
    lib.record_play(&t.id, 60_000, 1).unwrap();
    assert_eq!(plays(&lib), 0);
    assert!(lib.set_trim(&t.id, Some(50_000), Some(150_000)).unwrap());
    lib.record_play(&t.id, 60_000, 2).unwrap();
    assert_eq!(plays(&lib), 1);

    // A trim survives the song's details being refreshed by a sync.
    assert!(lib.set_trim(&t.id, Some(9_000), None).unwrap());
    let mut renamed = lib.track(&t.id).unwrap().unwrap();
    renamed.title = "Song (remaster)".into();
    renamed.trim_start_ms = None;
    lib.sync_upsert_track(&renamed, "abc").unwrap();
    let after = lib.track(&t.id).unwrap().unwrap();
    assert_eq!(after.title, "Song (remaster)");
    assert_eq!(after.trim_start_ms, Some(9_000));
    assert_eq!(after.trim_end_ms, None);
}
