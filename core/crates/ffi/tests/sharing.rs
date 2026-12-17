//! A computer and a phone, each a full core, sharing a library over the
//! loopback network the way the two apps do.

#![cfg(unix)]

use cadence_core::*;
use std::os::unix::fs::PermissionsExt;
use std::path::Path;
use std::sync::atomic::{AtomicUsize, Ordering};
use std::sync::{Arc, Mutex};
use std::time::{Duration, Instant};

const SCRIPT: &str = include_str!("fake_ytdlp.sh");

#[derive(Default)]
struct Watcher {
    library: AtomicUsize,
    phases: Mutex<Vec<SyncPhase>>,
}

impl CoreObserver for Watcher {
    fn library_changed(&self) {
        self.library.fetch_add(1, Ordering::SeqCst);
    }
    fn jobs_changed(&self) {}
    fn job_progress(&self, _: String, _: i64, _: Option<i64>) {}
    fn tools_progress(&self, _: String, _: String, _: i64) {}
    fn sync_progress(&self, progress: SyncProgress) {
        let mut phases = self.phases.lock().unwrap();
        if phases.last() != Some(&progress.phase) {
            phases.push(progress.phase);
        }
    }
}

fn computer(dir: &Path) -> Arc<CadenceCore> {
    let script = dir.join("fake-yt-dlp");
    std::fs::write(&script, SCRIPT).unwrap();
    std::fs::set_permissions(&script, std::fs::Permissions::from_mode(0o755)).unwrap();
    let core = CadenceCore::open(dir.join("mac").to_string_lossy().into_owned()).unwrap();
    core.set_downloader(DownloaderConfig {
        yt_dlp_path: script.to_string_lossy().into_owned(),
        js_runtime: None,
        cookies_from_browser: None,
    });
    core
}

fn phone(dir: &Path) -> (Arc<CadenceCore>, Arc<Watcher>) {
    let core = CadenceCore::open(dir.join("phone").to_string_lossy().into_owned()).unwrap();
    let watcher = Arc::new(Watcher::default());
    core.set_observer(Some(watcher.clone()));
    (core, watcher)
}

fn wait_until(what: &str, mut done: impl FnMut() -> bool) {
    let deadline = Instant::now() + Duration::from_secs(20);
    while !done() {
        assert!(Instant::now() < deadline, "timed out waiting for {what}");
        std::thread::sleep(Duration::from_millis(20));
    }
}

#[test]
fn a_phone_pairs_syncs_and_sends_links_to_the_computer() {
    let dir = tempfile::tempdir().unwrap();
    let mac = computer(dir.path());
    let (phone, watcher) = phone(dir.path());

    // The computer downloads a playlist.
    mac.add_link(
        "https://www.youtube.com/playlist?list=PLevening".into(),
        false,
    )
    .unwrap();
    mac.start_downloads();
    wait_until("three tracks", || mac.stats().unwrap().track_count == 3);

    // Sharing must be on before pairing can start.
    assert!(mac.begin_pairing().is_err());
    let hub = mac.start_sync_hub("Test Mac".into()).unwrap();
    assert!(hub.port > 0);
    assert_eq!(
        mac.start_sync_hub("Test Mac".into()).unwrap(),
        hub,
        "starting twice is harmless"
    );
    assert_eq!(
        phone.check_computer("127.0.0.1".into(), hub.port).unwrap(),
        "Test Mac"
    );

    // Pair.
    assert!(phone.sync_peer().unwrap().is_none());
    assert!(phone.sync_now().is_err(), "not paired yet");
    let offer = mac.begin_pairing().unwrap();
    assert_eq!(offer.code.len(), 6);
    assert_eq!(mac.pairing_status().unwrap().code, offer.code);
    let peer = phone
        .sync_pair(
            "127.0.0.1".into(),
            hub.port,
            offer.code,
            "Test Phone".into(),
        )
        .unwrap();
    assert_eq!(peer.name, "Test Mac");
    assert!(mac.pairing_status().is_none(), "the code works once");
    assert_eq!(mac.paired_devices().unwrap()[0].name, "Test Phone");
    assert_eq!(phone.sync_peer().unwrap().unwrap().port, hub.port);

    // First sync brings everything.
    let report = phone.sync_now().unwrap();
    assert_eq!(report.added, 3, "{:?}", report.problems);
    assert!(report.problems.is_empty());
    assert_eq!(phone.stats().unwrap().track_count, 3);
    assert_eq!(phone.playlists().unwrap().len(), 1);
    let playlist = &phone.playlists().unwrap()[0];
    assert_eq!(phone.playlist_tracks(playlist.id.clone()).unwrap().len(), 3);
    for track in phone.tracks(TrackSort::Title, 10, 0).unwrap() {
        let bytes = std::fs::read(phone.absolute_path(track.rel_path)).unwrap();
        assert!(
            bytes.starts_with(b"audio-"),
            "the downloaded file arrived intact"
        );
    }
    assert!(watcher.library.load(Ordering::SeqCst) > 0);
    assert_eq!(
        watcher.phases.lock().unwrap().first().copied(),
        Some(SyncPhase::Connecting)
    );
    assert_eq!(
        watcher.phases.lock().unwrap().last().copied(),
        Some(SyncPhase::Done)
    );
    let summary = phone.last_sync().unwrap().unwrap();
    assert_eq!((summary.added, summary.failed), (3, 0));

    // A link shared on the phone while away is downloaded by the computer.
    phone
        .queue_link_for_computer("https://youtu.be/ddddddddddd".into(), true)
        .unwrap();
    assert!(matches!(
        phone.queue_link_for_computer("https://vimeo.com/1".into(), true),
        Err(CoreError::InvalidLink { .. })
    ));
    assert_eq!(phone.queued_link_count().unwrap(), 1);
    // A favourite chosen on the phone goes along.
    let first = phone.tracks(TrackSort::Title, 1, 0).unwrap()[0].clone();
    phone.set_favourite(first.id.clone(), true).unwrap();

    let report = phone.sync_now().unwrap();
    assert_eq!((report.links_sent, report.favourites_sent), (1, 1));
    assert_eq!(phone.queued_link_count().unwrap(), 0);
    assert!(mac.track(first.id.clone()).unwrap().unwrap().favourite);
    wait_until("the computer to download it", || {
        mac.stats().unwrap().track_count == 4
    });

    // The next sync brings the new song down.
    let report = phone.sync_now().unwrap();
    assert_eq!(report.added, 1);
    assert_eq!(phone.stats().unwrap().track_count, 4);

    // Choosing playlists changes what the phone keeps.
    phone
        .set_sync_scope(SyncScope::Playlists { ids: vec![] })
        .unwrap();
    assert_eq!(
        phone.sync_scope().unwrap(),
        SyncScope::Playlists { ids: vec![] }
    );
    let report = phone.sync_now().unwrap();
    assert_eq!(report.removed, 4);
    assert_eq!(phone.stats().unwrap().track_count, 0);
    phone.set_sync_scope(SyncScope::All).unwrap();
    assert_eq!(phone.sync_now().unwrap().added, 4);

    // Removing the phone on the computer cuts it off.
    mac.remove_paired_device(mac.paired_devices().unwrap()[0].id.clone())
        .unwrap();
    assert!(matches!(phone.sync_now(), Err(CoreError::Sync { .. })));

    // And stopping the share makes the computer unreachable.
    mac.stop_sync_hub();
    assert!(mac.sync_hub_info().is_none());
    assert!(matches!(phone.sync_now(), Err(CoreError::Sync { .. })));
    phone.forget_sync_peer().unwrap();
    assert!(phone.sync_peer().unwrap().is_none());
    assert_eq!(
        phone.stats().unwrap().track_count,
        4,
        "songs stay after forgetting"
    );
}

#[test]
fn the_helper_programs_report_their_state() {
    let dir = tempfile::tempdir().unwrap();
    let core = computer(dir.path());
    let status = core.tool_status();
    assert_eq!(
        status.supported,
        cfg!(any(target_os = "macos", target_os = "linux"))
    );
    // Nothing has been installed into this fresh library.
    assert!(status.ytdlp_path.is_none() && status.deno_path.is_none());
}
