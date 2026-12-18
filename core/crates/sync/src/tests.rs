//! A computer and a phone talking to each other over the loopback network.

use crate::auth;
use crate::client;
use crate::client::{sync, Scope};
use crate::http::{request, Endpoint};
use crate::proto::*;
use crate::*;
use cadence_db::Library;
use cadence_model::*;
use std::io::{Read, Write};
use std::path::{Path, PathBuf};
use std::sync::atomic::{AtomicBool, AtomicUsize, Ordering};
use std::sync::{Arc, Mutex};

#[derive(Default)]
struct TestHost {
    links: Mutex<Vec<(String, bool)>>,
    changes: AtomicUsize,
}

impl HubHost for TestHost {
    fn add_link(&self, url: &str, whole: bool) -> std::result::Result<(), String> {
        if url.contains("bad") {
            return Err("not a music link".into());
        }
        self.links.lock().unwrap().push((url.into(), whole));
        Ok(())
    }
    fn library_changed(&self) {
        self.changes.fetch_add(1, Ordering::Relaxed);
    }
}

fn bytes_for(seed: usize, len: usize) -> Vec<u8> {
    let mut x = seed as u64 * 2654435761 + 1;
    (0..len)
        .map(|_| {
            x = x
                .wrapping_mul(6364136223846793005)
                .wrapping_add(1442695040888963407);
            (x >> 33) as u8
        })
        .collect()
}

struct Mac {
    dir: tempfile::TempDir,
    hub: Hub,
    host: Arc<TestHost>,
    ids: Vec<String>,
}

impl Mac {
    fn new(tracks: usize) -> Mac {
        let dir = tempfile::tempdir().unwrap();
        let mut lib = Library::open(dir.path().join("library.sqlite")).unwrap();
        let mut ids = Vec::new();
        for i in 0..tracks {
            let id = new_id();
            let rel = format!("media/{}/{id}.caf", &id[..2]);
            let data = bytes_for(i, 150_000 + i * 7_000);
            std::fs::create_dir_all(dir.path().join(&rel).parent().unwrap()).unwrap();
            std::fs::write(dir.path().join(&rel), &data).unwrap();
            lib.insert_track(&Track {
                id: id.clone(),
                title: format!("Song {i}"),
                artist: "Artist".into(),
                album: Some("Album".into()),
                album_artist: None,
                year: Some(2020),
                track_no: Some(i as i32 + 1),
                duration_ms: 200_000,
                codec: "opus".into(),
                bitrate_kbps: Some(130),
                sample_rate_hz: Some(48_000),
                rel_path: rel,
                file_bytes: data.len() as i64,
                art_rel_path: None,
                favourite: false,
                play_count: 0,
                last_played_at: None,
                added_at: now_ms() + i as i64,
                source: Some(Source::youtube_video(&format!("video{i:06}"))),
                meta_locked: false,
                loudness_lufs: None,
                peak: None,
                lyrics_at: None,
                trim_start_ms: None,
                trim_end_ms: None,
            })
            .unwrap();
            ids.push(id);
        }
        drop(lib);
        let host = Arc::new(TestHost::default());
        let hub = Hub::start(
            HubConfig {
                library_dir: dir.path().to_path_buf(),
                name: "Test Mac".into(),
                port: 0,
            },
            host.clone(),
        )
        .unwrap();
        Mac {
            dir,
            hub,
            host,
            ids,
        }
    }

    fn lib(&self) -> Library {
        Library::open(self.dir.path().join("library.sqlite")).unwrap()
    }

    fn pair(&self, name: &str) -> Peer {
        let offer = self.hub.begin_pairing();
        pair("127.0.0.1", self.hub.port(), &offer.code, name).unwrap()
    }

    fn file(&self, id: &str) -> PathBuf {
        let rel = self.lib().track(id).unwrap().unwrap().rel_path;
        self.dir.path().join(rel)
    }
}

struct Phone {
    dir: tempfile::TempDir,
    lib: Library,
}

impl Phone {
    fn new() -> Phone {
        let dir = tempfile::tempdir().unwrap();
        let lib = Library::open(dir.path().join("library.sqlite")).unwrap();
        Phone { dir, lib }
    }

    fn sync(&mut self, peer: &Peer, scope: &Scope) -> Result<Report> {
        sync(
            self.dir.path(),
            &mut self.lib,
            peer,
            scope,
            &AtomicBool::new(false),
            &mut |_| {},
        )
    }

    fn path(&self, rel: &str) -> PathBuf {
        self.dir.path().join(rel)
    }
}

fn signed(
    peer: &Peer,
    method: &str,
    target: &str,
    time: i64,
    body: &[u8],
) -> Vec<(String, String)> {
    let key = auth::unhex(&peer.key_hex).unwrap();
    vec![
        (H_DEVICE.into(), peer.device_id.clone()),
        (H_TIME.into(), time.to_string()),
        (
            H_SIGNATURE.into(),
            auth::request_signature(&key, method, target, time, body),
        ),
    ]
}

fn status_of(mac: &Mac, peer: &Peer, target: &str, time: i64) -> u16 {
    let ep = Endpoint {
        host: "127.0.0.1".into(),
        port: mac.hub.port(),
    };
    request(
        &ep,
        "GET",
        target,
        &signed(peer, "GET", target, time, b""),
        b"",
    )
    .unwrap()
    .status
}

#[test]
fn pairs_and_copies_the_whole_library() {
    let mac = Mac::new(5);
    {
        let mut lib = mac.lib();
        let list = lib.create_playlist("Road Trip", None, false).unwrap();
        for id in [&mac.ids[3], &mac.ids[1], &mac.ids[4]] {
            lib.append_to_playlist(&list.id, id).unwrap();
        }
    }
    let peer = mac.pair("Test iPhone");
    assert_eq!(peer.hub_name, "Test Mac");
    assert_eq!(mac.hub.devices().unwrap().len(), 1);
    assert_eq!(mac.hub.devices().unwrap()[0].name, "Test iPhone");

    let mut phone = Phone::new();
    let mut last_phase = None;
    let report = sync(
        phone.dir.path(),
        &mut phone.lib,
        &peer,
        &Scope::All,
        &AtomicBool::new(false),
        &mut |p| last_phase = Some(p.phase),
    )
    .unwrap();
    assert_eq!(last_phase, Some(Phase::Done));
    assert_eq!(report.tracks_added, 5);
    assert!(report.failures.is_empty(), "{:?}", report.failures);
    assert!(report.bytes_downloaded > 700_000);

    for id in &mac.ids {
        let on_mac = mac.lib().track(id).unwrap().unwrap();
        let on_phone = phone.lib.track(id).unwrap().unwrap();
        assert_eq!(on_phone.title, on_mac.title);
        assert_eq!(on_phone.rel_path, on_mac.rel_path);
        assert_eq!(
            std::fs::read(phone.path(&on_phone.rel_path)).unwrap(),
            std::fs::read(mac.file(id)).unwrap(),
            "audio is byte for byte the same"
        );
    }
    let list = phone.lib.playlists().unwrap();
    assert_eq!(list.len(), 1);
    let titles: Vec<_> = phone
        .lib
        .playlist_tracks(&list[0].id)
        .unwrap()
        .into_iter()
        .map(|t| t.title)
        .collect();
    assert_eq!(titles, ["Song 3", "Song 1", "Song 4"]);
    assert_eq!(phone.lib.search_tracks("song", 10).unwrap().len(), 5);

    // Nothing changed, so nothing moves.
    let again = phone.sync(&peer, &Scope::All).unwrap();
    assert_eq!(
        (
            again.tracks_added,
            again.tracks_updated,
            again.bytes_downloaded
        ),
        (0, 0, 0)
    );
    assert!(!phone
        .dir
        .path()
        .join("sync-partial")
        .read_dir()
        .map(|mut d| d.next().is_some())
        .unwrap_or(false));
    let summary = load_sync_summary(&phone.lib).unwrap();
    assert!(summary.is_none() || summary.unwrap().failed == 0);
}

#[test]
fn a_wrong_code_is_refused_and_guessing_is_limited() {
    let mac = Mac::new(0);
    let offer = mac.hub.begin_pairing();
    let wrong = if offer.code == "000000" {
        "000001"
    } else {
        "000000"
    };
    for _ in 0..4 {
        assert_eq!(
            pair("127.0.0.1", mac.hub.port(), wrong, "Phone").unwrap_err(),
            SyncError::WrongCode
        );
    }
    assert!(mac.hub.devices().unwrap().is_empty());
    // The fifth try, even with the right code, is the last one allowed...
    assert!(pair("127.0.0.1", mac.hub.port(), &offer.code, "Phone").is_ok());

    // ...but after five wrong tries pairing closes for good.
    let offer = mac.hub.begin_pairing();
    for _ in 0..5 {
        let _ = pair("127.0.0.1", mac.hub.port(), wrong, "Phone");
    }
    assert!(mac.hub.pairing().is_none());
    assert_eq!(
        pair("127.0.0.1", mac.hub.port(), &offer.code, "Phone").unwrap_err(),
        SyncError::PairingClosed
    );
}

#[test]
fn pairing_must_be_opened_on_the_computer() {
    let mac = Mac::new(0);
    assert_eq!(
        pair("127.0.0.1", mac.hub.port(), "123456", "Phone").unwrap_err(),
        SyncError::PairingClosed
    );
    mac.hub.begin_pairing();
    mac.hub.cancel_pairing();
    assert_eq!(
        pair("127.0.0.1", mac.hub.port(), "123456", "Phone").unwrap_err(),
        SyncError::PairingClosed
    );
    // Typed with a space or dash, as people do.
    let offer = mac.hub.begin_pairing();
    let spaced = format!("{} {}", &offer.code[..3], &offer.code[3..]);
    assert!(pair("127.0.0.1", mac.hub.port(), &spaced, "Phone").is_ok());
}

#[test]
fn requests_without_a_valid_signature_are_refused() {
    let mac = Mac::new(1);
    let peer = mac.pair("Phone");
    let now = now_ms();
    assert_eq!(status_of(&mac, &peer, "/v1/manifest", now), 200);

    // Wrong key.
    let mut forged = peer.clone();
    forged.key_hex = auth::hex(&auth::random::<32>());
    assert_eq!(status_of(&mac, &forged, "/v1/manifest", now), 401);
    // Unknown device.
    let mut stranger = peer.clone();
    stranger.device_id = auth::random_hex::<16>();
    assert_eq!(status_of(&mac, &stranger, "/v1/manifest", now), 401);
    // Clocks far apart (also stops an old request being replayed).
    assert_eq!(
        status_of(&mac, &peer, "/v1/manifest", now - 10 * 60_000),
        401
    );
    assert_eq!(
        status_of(&mac, &peer, "/v1/manifest", now + 10 * 60_000),
        401
    );

    // No signature at all, on every protected route.
    let ep = Endpoint {
        host: "127.0.0.1".into(),
        port: mac.hub.port(),
    };
    for target in [
        "/v1/manifest".to_string(),
        format!("/v1/files/{}", mac.ids[0]),
    ] {
        assert_eq!(request(&ep, "GET", &target, &[], b"").unwrap().status, 401);
    }
    assert_eq!(
        request(&ep, "POST", "/v1/push", &[], b"{}").unwrap().status,
        401
    );

    // The signature covers the path: one for the manifest is no good for a file.
    let manifest_headers = signed(&peer, "GET", "/v1/manifest", now, b"");
    let target = format!("/v1/files/{}", mac.ids[0]);
    assert_eq!(
        request(&ep, "GET", &target, &manifest_headers, b"")
            .unwrap()
            .status,
        401
    );

    // Removing the phone cuts it off.
    mac.hub.remove_device(&peer.device_id).unwrap();
    assert_eq!(status_of(&mac, &peer, "/v1/manifest", now), 401);
    let mut phone = Phone::new();
    assert!(matches!(
        phone.sync(&peer, &Scope::All).unwrap_err(),
        SyncError::Unauthorized(_)
    ));
}

#[test]
fn hello_needs_no_pairing_and_reveals_nothing_private() {
    let mac = Mac::new(2);
    let ep = Endpoint {
        host: "127.0.0.1".into(),
        port: mac.hub.port(),
    };
    let response = request(&ep, "GET", "/v1/hello", &[], b"").unwrap();
    assert_eq!(response.status, 200);
    let text = String::from_utf8(response.bytes(1 << 16).unwrap()).unwrap();
    assert!(text.contains("Test Mac") && text.contains("cadence"));
    assert!(!text.contains("Song"));
    assert_eq!(hello("127.0.0.1", mac.hub.port()).unwrap(), "Test Mac");
    // Something else on the network is not a Cadence computer.
    assert!(matches!(hello("127.0.0.1", 9), Err(SyncError::Network(_))));
}

#[test]
fn an_interrupted_download_continues_where_it_stopped() {
    let mac = Mac::new(1);
    let peer = mac.pair("Phone");
    let id = &mac.ids[0];
    let full = std::fs::read(mac.file(id)).unwrap();

    let mut phone = Phone::new();
    let partial = phone.path(&format!("sync-partial/{id}.part"));
    std::fs::create_dir_all(partial.parent().unwrap()).unwrap();
    let half = full.len() / 2;
    std::fs::write(&partial, &full[..half]).unwrap();

    let report = phone.sync(&peer, &Scope::All).unwrap();
    assert_eq!(report.tracks_added, 1);
    assert_eq!(
        report.bytes_downloaded as usize,
        full.len() - half,
        "only the rest crossed the network"
    );
    let rel = phone.lib.track(id).unwrap().unwrap().rel_path;
    assert_eq!(std::fs::read(phone.path(&rel)).unwrap(), full);
    assert!(!partial.exists());
}

#[test]
fn a_damaged_partial_download_is_thrown_away_and_started_again() {
    let mac = Mac::new(1);
    let peer = mac.pair("Phone");
    let id = &mac.ids[0];
    let full = std::fs::read(mac.file(id)).unwrap();

    let mut phone = Phone::new();
    let partial = phone.path(&format!("sync-partial/{id}.part"));
    std::fs::create_dir_all(partial.parent().unwrap()).unwrap();
    std::fs::write(&partial, vec![7u8; 1000]).unwrap(); // not the real start of the file

    let report = phone.sync(&peer, &Scope::All).unwrap();
    assert!(report.failures.is_empty(), "{:?}", report.failures);
    let rel = phone.lib.track(id).unwrap().unwrap().rel_path;
    assert_eq!(std::fs::read(phone.path(&rel)).unwrap(), full);
}

#[test]
fn a_file_that_does_not_match_its_published_hash_is_not_kept() {
    let mac = Mac::new(2);
    let peer = mac.pair("Phone");
    // Let the computer record both hashes, then change one file behind its back.
    let mut warm = Phone::new();
    warm.sync(&peer, &Scope::All).unwrap();
    let tampered = &mac.ids[1];
    let path = mac.file(tampered);
    let mut data = std::fs::read(&path).unwrap();
    data[100] ^= 0xff;
    std::fs::write(&path, data).unwrap();

    let mut phone = Phone::new();
    let report = phone.sync(&peer, &Scope::All).unwrap();
    assert_eq!(report.tracks_added, 1);
    assert_eq!(report.failures.len(), 1, "{:?}", report.failures);
    assert!(phone.lib.track(tampered).unwrap().is_none());
    let rel = mac.lib().track(tampered).unwrap().unwrap().rel_path;
    assert!(!phone.path(&rel).exists());
}

#[test]
fn sync_can_be_cancelled_and_resumed() {
    let mac = Mac::new(3);
    let peer = mac.pair("Phone");
    let mut phone = Phone::new();
    let cancel = AtomicBool::new(false);
    let err = sync(
        phone.dir.path(),
        &mut phone.lib,
        &peer,
        &Scope::All,
        &cancel,
        &mut |p| {
            if p.bytes_done > 20_000 {
                cancel.store(true, Ordering::Relaxed);
            }
        },
    )
    .unwrap_err();
    assert_eq!(err, SyncError::Cancelled);
    assert!(phone.lib.track_ids().unwrap().len() < 3);

    let report = phone.sync(&peer, &Scope::All).unwrap();
    assert!(report.failures.is_empty());
    assert_eq!(phone.lib.track_ids().unwrap().len(), 3);
}

#[test]
fn what_happened_on_the_phone_reaches_the_computer() {
    let mac = Mac::new(2);
    let peer = mac.pair("Phone");
    let mut phone = Phone::new();
    phone.sync(&peer, &Scope::All).unwrap();
    let (a, b) = (&mac.ids[0], &mac.ids[1]);

    phone.lib.set_favourite(a, true).unwrap();
    phone.lib.record_play(a, 150_000, now_ms()).unwrap();
    phone.lib.record_play(b, 5_000, now_ms()).unwrap();
    phone
        .lib
        .queue_link("https://youtu.be/aaaaaaaaaaa", true)
        .unwrap();
    phone
        .lib
        .queue_link("https://example.com/bad", false)
        .unwrap();
    let changes_before = mac.host.changes.load(Ordering::Relaxed);

    let report = phone.sync(&peer, &Scope::All).unwrap();
    assert_eq!(
        (report.favourites_sent, report.plays_sent, report.links_sent),
        (1, 2, 2)
    );
    assert_eq!(report.failures.len(), 1, "the unusable link is reported");

    let on_mac = mac.lib().track(a).unwrap().unwrap();
    assert!(on_mac.favourite);
    assert_eq!(on_mac.play_count, 1);
    assert_eq!(mac.lib().stats().unwrap().total_ms_played, 155_000);
    assert_eq!(
        mac.host.links.lock().unwrap().as_slice(),
        [("https://youtu.be/aaaaaaaaaaa".to_string(), true)]
    );
    assert!(mac.host.changes.load(Ordering::Relaxed) > changes_before);
    // Handled once: the links are not queued any more and nothing is re-sent.
    assert!(phone.lib.queued_links().unwrap().is_empty());
    let again = phone.sync(&peer, &Scope::All).unwrap();
    assert_eq!(
        (again.favourites_sent, again.plays_sent, again.links_sent),
        (0, 0, 0)
    );
    assert_eq!(mac.lib().track(a).unwrap().unwrap().play_count, 1);
    assert_eq!(mac.host.links.lock().unwrap().len(), 1);
}

#[test]
fn favourites_follow_whichever_side_changed_last() {
    let mac = Mac::new(1);
    let peer = mac.pair("Phone");
    let mut phone = Phone::new();
    phone.sync(&peer, &Scope::All).unwrap();
    let id = &mac.ids[0];

    // Changed on the computer: arrives on the phone.
    std::thread::sleep(std::time::Duration::from_millis(5));
    mac.lib().set_favourite(id, true).unwrap();
    phone.sync(&peer, &Scope::All).unwrap();
    assert!(phone.lib.track(id).unwrap().unwrap().favourite);

    // Then changed back on the phone: goes the other way.
    std::thread::sleep(std::time::Duration::from_millis(5));
    phone.lib.set_favourite(id, false).unwrap();
    phone.sync(&peer, &Scope::All).unwrap();
    assert!(!mac.lib().track(id).unwrap().unwrap().favourite);
    assert!(!phone.lib.track(id).unwrap().unwrap().favourite);
}

#[test]
fn trims_follow_whichever_side_changed_last() {
    let mac = Mac::new(2);
    let peer = mac.pair("Phone");
    let mut phone = Phone::new();
    let id = &mac.ids[0];
    let length = mac.lib().track(id).unwrap().unwrap().duration_ms;
    assert!(length > 4_000, "the test songs are long enough to trim");
    let trim = |lib: &Library| {
        let t = lib.track(id).unwrap().unwrap();
        (t.trim_start_ms, t.trim_end_ms)
    };

    // Trimmed on the computer before the phone has the song at all.
    mac.lib().set_trim(id, Some(1_000), None).unwrap();
    phone.sync(&peer, &Scope::All).unwrap();
    assert_eq!(trim(&phone.lib), (Some(1_000), None));
    let other = phone.lib.track(&mac.ids[1]).unwrap().unwrap();
    assert_eq!((other.trim_start_ms, other.trim_end_ms), (None, None));

    // Changed on the phone: goes back to the computer.
    std::thread::sleep(std::time::Duration::from_millis(5));
    phone
        .lib
        .set_trim(id, Some(2_000), Some(length - 1_000))
        .unwrap();
    phone.sync(&peer, &Scope::All).unwrap();
    assert_eq!(trim(&mac.lib()), (Some(2_000), Some(length - 1_000)));
    assert_eq!(trim(&phone.lib), (Some(2_000), Some(length - 1_000)));
    assert!(phone.lib.unsynced_trims().unwrap().is_empty());

    // Removed on the computer: removed on the phone too.
    std::thread::sleep(std::time::Duration::from_millis(5));
    mac.lib().set_trim(id, None, None).unwrap();
    phone.sync(&peer, &Scope::All).unwrap();
    assert_eq!(trim(&phone.lib), (None, None));
}

#[test]
fn edits_and_deletions_on_the_computer_are_mirrored() {
    let mac = Mac::new(3);
    let peer = mac.pair("Phone");
    let mut phone = Phone::new();
    phone
        .lib
        .create_playlist("Made on the phone", None, false)
        .unwrap();
    phone.sync(&peer, &Scope::All).unwrap();
    let (a, gone) = (&mac.ids[0], &mac.ids[2]);
    let gone_path = phone.path(&phone.lib.track(gone).unwrap().unwrap().rel_path);
    assert!(gone_path.exists());

    {
        let mut lib = mac.lib();
        lib.update_track_meta(
            a,
            &TrackMeta {
                title: "Fixed title".into(),
                artist: "Artist".into(),
                ..Default::default()
            },
        )
        .unwrap();
        lib.delete_track(gone).unwrap();
        let list = lib.create_playlist("New list", None, false).unwrap();
        lib.append_to_playlist(&list.id, a).unwrap();
    }
    let report = phone.sync(&peer, &Scope::All).unwrap();
    assert_eq!(
        (
            report.tracks_updated,
            report.tracks_removed,
            report.tracks_added
        ),
        (1, 1, 0)
    );
    assert_eq!(phone.lib.track(a).unwrap().unwrap().title, "Fixed title");
    assert!(phone.lib.track(gone).unwrap().is_none());
    assert!(!gone_path.exists(), "the file is removed too");
    let names: Vec<_> = phone
        .lib
        .playlists()
        .unwrap()
        .into_iter()
        .map(|p| p.name)
        .collect();
    assert!(names.contains(&"New list".to_string()));
    assert!(
        names.contains(&"Made on the phone".to_string()),
        "playlists made on the phone stay"
    );

    // A playlist deleted on the computer disappears from the phone.
    let id = mac
        .lib()
        .playlists()
        .unwrap()
        .into_iter()
        .find(|p| p.name == "New list")
        .unwrap()
        .id;
    mac.lib().delete_playlist(&id).unwrap();
    phone.sync(&peer, &Scope::All).unwrap();
    let names: Vec<_> = phone
        .lib
        .playlists()
        .unwrap()
        .into_iter()
        .map(|p| p.name)
        .collect();
    assert_eq!(names, ["Made on the phone"]);
}

#[test]
fn the_phone_can_keep_only_chosen_playlists() {
    let mac = Mac::new(4);
    let (chosen, other) = {
        let mut lib = mac.lib();
        let chosen = lib.create_playlist("Gym", None, false).unwrap();
        let other = lib.create_playlist("Sleep", None, false).unwrap();
        lib.append_to_playlist(&chosen.id, &mac.ids[0]).unwrap();
        lib.append_to_playlist(&chosen.id, &mac.ids[2]).unwrap();
        lib.append_to_playlist(&other.id, &mac.ids[3]).unwrap();
        (chosen.id, other.id)
    };
    let peer = mac.pair("Phone");
    let mut phone = Phone::new();

    let report = phone
        .sync(&peer, &Scope::Playlists(vec![chosen.clone()]))
        .unwrap();
    assert_eq!(report.tracks_added, 2);
    let mut have = phone.lib.track_ids().unwrap();
    have.sort();
    let mut want = vec![mac.ids[0].clone(), mac.ids[2].clone()];
    want.sort();
    assert_eq!(have, want);
    assert_eq!(phone.lib.playlists().unwrap().len(), 1);

    // Changing the choice swaps the songs.
    let report = phone
        .sync(&peer, &Scope::Playlists(vec![other.clone()]))
        .unwrap();
    assert_eq!((report.tracks_added, report.tracks_removed), (1, 2));
    assert_eq!(phone.lib.track_ids().unwrap(), vec![mac.ids[3].clone()]);
    assert_eq!(phone.lib.playlists().unwrap()[0].id, other);

    // And going back to everything brings the rest.
    let report = phone.sync(&peer, &Scope::All).unwrap();
    assert_eq!(report.tracks_added, 3);
}

#[test]
fn a_computer_cannot_make_the_phone_write_outside_its_library() {
    let mac = Mac::new(1);
    let peer = mac.pair("Phone");
    let phone = Phone::new();
    let session = client::test_session(&peer);
    let mut track = ManifestTrack {
        track: mac.lib().track(&mac.ids[0]).unwrap().unwrap(),
        sha256: "0".repeat(64),
        favourite_at: 0,
        trim_at: 0,
        art_sha256: None,
    };
    for bad in [
        "../escape.caf",
        "/tmp/escape.caf",
        "media/../../escape.caf",
        "library.sqlite",
    ] {
        track.track.rel_path = bad.into();
        let err = client::test_fetch(&session, phone.dir.path(), &track).unwrap_err();
        assert!(matches!(err, SyncError::Protocol(_)), "{bad}: {err}");
    }
    assert!(!phone.dir.path().join("../escape.caf").exists());
    assert!(!Path::new("/tmp/escape.caf").exists());
}

/// A stand-in for the computer that answers a manifest request with a
/// manifest it did not sign.
#[test]
fn an_answer_that_is_not_signed_is_not_trusted() {
    let listener = std::net::TcpListener::bind("127.0.0.1:0").unwrap();
    let port = listener.local_addr().unwrap().port();
    std::thread::spawn(move || {
        if let Ok((mut stream, _)) = listener.accept() {
            let mut buf = [0u8; 4096];
            let _ = stream.read(&mut buf);
            let body = br#"{"hub_name":"x","generated_at":0,"tracks":[],"playlists":[]}"#;
            let _ = write!(
                stream,
                "HTTP/1.1 200 OK\r\nContent-Length: {}\r\nContent-Type: application/json\r\nConnection: close\r\n\r\n",
                body.len()
            );
            let _ = stream.write_all(body);
        }
    });
    let peer = Peer {
        host: "127.0.0.1".into(),
        port,
        device_id: auth::random_hex::<16>(),
        key_hex: auth::hex(&auth::random::<32>()),
        hub_name: "Impostor".into(),
    };
    let mut phone = Phone::new();
    assert_eq!(
        phone.sync(&peer, &Scope::All).unwrap_err(),
        SyncError::Untrusted
    );
}

#[test]
fn an_unreachable_computer_is_a_network_error() {
    // Nothing listens here.
    let port = {
        let l = std::net::TcpListener::bind("127.0.0.1:0").unwrap();
        l.local_addr().unwrap().port()
    };
    let peer = Peer {
        host: "127.0.0.1".into(),
        port,
        device_id: auth::random_hex::<16>(),
        key_hex: auth::hex(&auth::random::<32>()),
        hub_name: "Gone".into(),
    };
    let mut phone = Phone::new();
    assert!(matches!(
        phone.sync(&peer, &Scope::All).unwrap_err(),
        SyncError::Network(_)
    ));
    assert!(matches!(
        pair("127.0.0.1", port, "123456", "Phone").unwrap_err(),
        SyncError::Network(_)
    ));
}

#[test]
fn the_pairing_is_remembered_in_the_library() {
    let lib = Library::open_in_memory().unwrap();
    assert!(load_peer(&lib).unwrap().is_none());
    let peer = Peer {
        host: "mac.local".into(),
        port: 4242,
        device_id: "d".repeat(32),
        key_hex: "ab".repeat(32),
        hub_name: "Mac".into(),
    };
    save_peer(&lib, &peer).unwrap();
    assert_eq!(load_peer(&lib).unwrap(), Some(peer));
    assert_eq!(load_scope(&lib).unwrap(), Scope::All);
    save_scope(&lib, &Scope::Playlists(vec!["p1".into()])).unwrap();
    assert_eq!(
        load_scope(&lib).unwrap(),
        Scope::Playlists(vec!["p1".into()])
    );
    forget_peer(&lib).unwrap();
    assert!(load_peer(&lib).unwrap().is_none());
}

#[test]
fn a_storage_limit_keeps_favourites_and_recent_plays_first() {
    // Sizes: 150 000, 157 000, 164 000, 171 000 bytes.
    let mac = Mac::new(4);
    {
        let mut lib = mac.lib();
        lib.set_favourite(&mac.ids[3], true).unwrap();
        lib.record_play(&mac.ids[0], 200_000, now_ms()).unwrap();
    }
    let peer = mac.pair("Phone");
    let mut phone = Phone::new();

    save_storage_limit(&phone.lib, Some(171_000 + 150_000 + 1)).unwrap();
    let report = phone.sync(&peer, &Scope::All).unwrap();
    assert_eq!((report.tracks_added, report.skipped_for_space), (2, 2));
    let mut held = phone.lib.track_ids().unwrap();
    held.sort();
    let mut expected = vec![mac.ids[0].clone(), mac.ids[3].clone()];
    expected.sort();
    assert_eq!(held, expected);
    assert_eq!(load_sync_summary(&phone.lib).unwrap().unwrap().skipped, 2);

    // A smaller limit: the favourite no longer fits, the played song does.
    save_storage_limit(&phone.lib, Some(160_000)).unwrap();
    let report = phone.sync(&peer, &Scope::All).unwrap();
    assert_eq!(report.tracks_removed, 1);
    assert_eq!(phone.lib.track_ids().unwrap(), vec![mac.ids[0].clone()]);

    // No limit: everything.
    save_storage_limit(&phone.lib, None).unwrap();
    assert_eq!(load_storage_limit(&phone.lib).unwrap(), None);
    let report = phone.sync(&peer, &Scope::All).unwrap();
    assert_eq!((report.tracks_added, report.skipped_for_space), (3, 0));
}

#[test]
fn loudness_and_lyrics_reach_the_phone() {
    let mac = Mac::new(3);
    let lyrics = Lyrics {
        synced: Some("[00:01.00]Hello".into()),
        plain: Some("Hello".into()),
        instrumental: false,
        source: Some("lrclib".into()),
        updated_at: 1_000,
    };
    {
        let lib = mac.lib();
        lib.set_loudness(&mac.ids[0], -9.5, 0.98).unwrap();
        lib.set_lyrics(&mac.ids[1], &lyrics).unwrap();
        // Looked up, nothing found: the phone learns not to search either.
        lib.set_lyrics(
            &mac.ids[2],
            &Lyrics {
                updated_at: 1_500,
                ..Default::default()
            },
        )
        .unwrap();
    }
    let peer = mac.pair("Phone");
    let mut phone = Phone::new();
    let report = phone.sync(&peer, &Scope::All).unwrap();
    assert_eq!(report.lyrics_updated, 2);
    let t0 = phone.lib.track(&mac.ids[0]).unwrap().unwrap();
    assert_eq!((t0.loudness_lufs, t0.peak), (Some(-9.5), Some(0.98)));
    assert_eq!(phone.lib.lyrics(&mac.ids[1]).unwrap(), Some(lyrics.clone()));
    assert!(phone.lib.lyrics(&mac.ids[2]).unwrap().unwrap().is_empty());
    assert_eq!(
        phone.lib.track(&mac.ids[1]).unwrap().unwrap().lyrics_at,
        Some(1_000)
    );
    // Only the song nobody looked up is left to search for.
    let left: Vec<String> = phone
        .lib
        .tracks_needing_lyrics(10)
        .unwrap()
        .into_iter()
        .map(|t| t.id)
        .collect();
    assert_eq!(left, vec![mac.ids[0].clone()]);

    // The phone measures a song the computer has not; that is kept.
    phone.lib.set_loudness(&mac.ids[1], -12.0, 0.5).unwrap();
    let report = phone.sync(&peer, &Scope::All).unwrap();
    assert_eq!((report.tracks_updated, report.lyrics_updated), (0, 0));
    assert_eq!(
        phone.lib.track(&mac.ids[1]).unwrap().unwrap().loudness_lufs,
        Some(-12.0)
    );

    // New lyrics on the computer replace the old ones.
    let newer = Lyrics {
        synced: Some("[00:02.00]Hello again".into()),
        updated_at: 2_000,
        ..lyrics
    };
    mac.lib().set_lyrics(&mac.ids[1], &newer).unwrap();
    let report = phone.sync(&peer, &Scope::All).unwrap();
    assert_eq!(report.lyrics_updated, 1);
    assert_eq!(phone.lib.lyrics(&mac.ids[1]).unwrap(), Some(newer));
}

/// Songs imported from files on the Mac (any format, no YouTube source)
/// reach the phone like any other.
#[test]
fn imported_files_sync_to_the_phone() {
    let mac = Mac::new(1);
    let id = new_id();
    let rel = format!("media/{}/{id}.flac", &id[..2]);
    let data = bytes_for(9, 220_000);
    std::fs::create_dir_all(mac.dir.path().join(&rel).parent().unwrap()).unwrap();
    std::fs::write(mac.dir.path().join(&rel), &data).unwrap();
    mac.lib()
        .insert_track(&Track {
            id: id.clone(),
            title: "From a folder".into(),
            artist: "Someone".into(),
            album: None,
            album_artist: None,
            year: None,
            track_no: None,
            duration_ms: 180_000,
            codec: "flac".into(),
            bitrate_kbps: Some(900),
            sample_rate_hz: Some(44_100),
            rel_path: rel.clone(),
            file_bytes: data.len() as i64,
            art_rel_path: None,
            favourite: false,
            play_count: 0,
            last_played_at: None,
            added_at: now_ms(),
            source: Some(Source {
                provider: Provider::Local,
                provider_id: "ab".repeat(32),
                url: "local:abab".into(),
            }),
            meta_locked: true,
            loudness_lufs: None,
            peak: None,
            lyrics_at: None,
            trim_start_ms: None,
            trim_end_ms: None,
        })
        .unwrap();

    let peer = mac.pair("Phone");
    let mut phone = Phone::new();
    phone.sync(&peer, &Scope::All).unwrap();
    let got = phone
        .lib
        .track(&id)
        .unwrap()
        .expect("the imported song arrived");
    assert_eq!(
        (got.codec.as_str(), got.title.as_str()),
        ("flac", "From a folder")
    );
    assert_eq!(
        got.source.as_ref().map(|s| s.provider),
        Some(Provider::Local)
    );
    assert_eq!(std::fs::read(phone.path(&rel)).unwrap(), data);
}
