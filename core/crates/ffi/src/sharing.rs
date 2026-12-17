//! Sharing the library with a phone (computer side) and syncing from a
//! computer (phone side).

use crate::{
    CadenceCore, CoreError, HubInfo, PairedDevice, PairingCode, Shared, SyncPeer, SyncReport,
    SyncScope, SyncSummary,
};
use cadence_db::Library;
use cadence_ingest::{Engine, Enqueued};
use cadence_sync::{Hub, HubConfig, HubHost, SyncError};
use std::sync::atomic::Ordering;
use std::sync::{Arc, Mutex};
use std::time::{Duration, Instant};

type Result<T> = std::result::Result<T, CoreError>;

fn sync_error(e: SyncError) -> CoreError {
    CoreError::Sync {
        message: e.to_string(),
    }
}

fn say(message: &str) -> CoreError {
    CoreError::Sync {
        message: message.to_string(),
    }
}

/// What the hub needs from the app: queue links, and say when the library
/// changed.
struct HubBridge {
    shared: Arc<Shared>,
    library: Arc<Mutex<Library>>,
    worker: Arc<crate::worker::Worker>,
}

impl HubHost for HubBridge {
    fn add_link(&self, url: &str, whole_playlist: bool) -> std::result::Result<(), String> {
        let fetcher = self.shared.fetcher();
        let outcome = {
            let mut lib = self.library.lock().unwrap_or_else(|p| p.into_inner());
            Engine::new(&mut lib, &self.shared.paths, &fetcher).enqueue(url, whole_playlist)
        };
        match outcome {
            Ok(Enqueued::Queued(_)) => {
                self.shared.notify_jobs();
                self.worker.start();
                self.worker.wake();
                Ok(())
            }
            Ok(_) => Ok(()),
            Err(e) => Err(e.to_string()),
        }
    }

    fn library_changed(&self) {
        self.shared.notify_library();
    }
}

fn hub_info(hub: &Hub) -> HubInfo {
    HubInfo {
        port: hub.port(),
        address: cadence_sync::local_address().map(|a| a.to_string()),
    }
}

#[uniffi::export]
impl CadenceCore {
    // ---- the computer ------------------------------------------------------

    /// Start sharing this library with paired phones. `name` is what phones
    /// see (the computer's name). Safe to call when already sharing.
    pub fn start_sync_hub(&self, name: String) -> Result<HubInfo> {
        let mut slot = self.hub.lock().unwrap_or_else(|p| p.into_inner());
        if let Some(hub) = slot.as_ref() {
            return Ok(hub_info(hub));
        }
        let remembered: u16 = self
            .lib()
            .kv_get("hub.port")?
            .and_then(|p| p.parse().ok())
            .unwrap_or(0);
        let host = Arc::new(HubBridge {
            shared: self.shared.clone(),
            library: self.library.clone(),
            worker: self.worker.clone(),
        });
        let start = |port| {
            Hub::start(
                HubConfig {
                    library_dir: self.shared.paths.root.clone(),
                    name: name.clone(),
                    port,
                },
                host.clone(),
            )
        };
        // The same port as last time keeps paired phones' saved address
        // valid; any free one will do if it is taken.
        let hub = match start(remembered) {
            Ok(hub) => hub,
            Err(_) if remembered != 0 => start(0).map_err(sync_error)?,
            Err(e) => return Err(sync_error(e)),
        };
        self.lib().kv_set("hub.port", &hub.port().to_string())?;
        let info = hub_info(&hub);
        *slot = Some(hub);
        Ok(info)
    }

    pub fn stop_sync_hub(&self) {
        let hub = self.hub.lock().unwrap_or_else(|p| p.into_inner()).take();
        drop(hub);
    }

    pub fn sync_hub_info(&self) -> Option<HubInfo> {
        self.hub
            .lock()
            .unwrap_or_else(|p| p.into_inner())
            .as_ref()
            .map(hub_info)
    }

    /// Open pairing for five minutes and return the code to type on the phone.
    pub fn begin_pairing(&self) -> Result<PairingCode> {
        let slot = self.hub.lock().unwrap_or_else(|p| p.into_inner());
        let hub = slot
            .as_ref()
            .ok_or_else(|| say("Sharing is not turned on."))?;
        let offer = hub.begin_pairing();
        Ok(PairingCode {
            code: offer.code,
            expires_in_secs: offer.expires_in_secs as u32,
        })
    }

    /// The code being shown, or `None` once it was used, cancelled or ran out.
    pub fn pairing_status(&self) -> Option<PairingCode> {
        let slot = self.hub.lock().unwrap_or_else(|p| p.into_inner());
        slot.as_ref()?.pairing().map(|o| PairingCode {
            code: o.code,
            expires_in_secs: o.expires_in_secs as u32,
        })
    }

    pub fn cancel_pairing(&self) {
        if let Some(hub) = self.hub.lock().unwrap_or_else(|p| p.into_inner()).as_ref() {
            hub.cancel_pairing();
        }
    }

    pub fn paired_devices(&self) -> Result<Vec<PairedDevice>> {
        Ok(self
            .lib()
            .devices()?
            .into_iter()
            .map(|d| PairedDevice {
                id: d.id,
                name: d.name,
                paired_at: d.created_at,
                last_seen_at: d.last_seen_at,
            })
            .collect())
    }

    /// Stop sharing with a phone. It has to pair again to sync.
    pub fn remove_paired_device(&self, device_id: String) -> Result<()> {
        self.lib().remove_device(&device_id)?;
        Ok(())
    }

    // ---- the phone -----------------------------------------------------------

    /// This device's address on the local network.
    pub fn local_address(&self) -> Option<String> {
        cadence_sync::local_address().map(|a| a.to_string())
    }

    /// The name of the Cadence computer at `host:port`, or an error when
    /// there is none. Needs no pairing.
    pub fn check_computer(&self, host: String, port: u16) -> Result<String> {
        cadence_sync::hello(&host, port).map_err(sync_error)
    }

    /// Pair with the computer at `host:port` using the code it shows.
    pub fn sync_pair(
        &self,
        host: String,
        port: u16,
        code: String,
        device_name: String,
    ) -> Result<SyncPeer> {
        let peer = cadence_sync::pair(&host, port, &code, &device_name).map_err(sync_error)?;
        cadence_sync::save_peer(&self.lib(), &peer).map_err(sync_error)?;
        Ok(SyncPeer {
            host: peer.host,
            port: peer.port,
            name: peer.hub_name,
        })
    }

    pub fn sync_peer(&self) -> Result<Option<SyncPeer>> {
        Ok(cadence_sync::load_peer(&self.lib())
            .map_err(sync_error)?
            .map(|p| SyncPeer {
                host: p.host,
                port: p.port,
                name: p.hub_name,
            }))
    }

    /// Forget the computer. Songs already here stay.
    pub fn forget_sync_peer(&self) -> Result<()> {
        cadence_sync::forget_peer(&self.lib()).map_err(sync_error)
    }

    /// Point the saved computer at a new address (its network changed).
    pub fn set_sync_peer_address(&self, host: String, port: u16) -> Result<()> {
        let lib = self.lib();
        let mut peer = cadence_sync::load_peer(&lib)
            .map_err(sync_error)?
            .ok_or_else(|| say("This device is not paired with a computer."))?;
        peer.host = host;
        peer.port = port;
        cadence_sync::save_peer(&lib, &peer).map_err(sync_error)
    }

    pub fn sync_scope(&self) -> Result<SyncScope> {
        Ok(cadence_sync::load_scope(&self.lib())
            .map_err(sync_error)?
            .into())
    }

    pub fn set_sync_scope(&self, scope: SyncScope) -> Result<()> {
        cadence_sync::save_scope(&self.lib(), &scope.into()).map_err(sync_error)
    }

    pub fn last_sync(&self) -> Result<Option<SyncSummary>> {
        Ok(cadence_sync::load_sync_summary(&self.lib())
            .map_err(sync_error)?
            .map(Into::into))
    }

    pub fn is_syncing(&self) -> bool {
        self.syncing.load(Ordering::SeqCst)
    }

    /// Hand the computer what changed here and fetch what changed there.
    /// Takes as long as the downloads do, so call it off the main thread;
    /// progress goes to the observer.
    pub fn sync_now(&self) -> Result<SyncReport> {
        if self.syncing.swap(true, Ordering::SeqCst) {
            return Err(say("A sync is already running."));
        }
        struct Reset<'a>(&'a std::sync::atomic::AtomicBool);
        impl Drop for Reset<'_> {
            fn drop(&mut self) {
                self.0.store(false, Ordering::SeqCst);
            }
        }
        let _reset = Reset(&self.syncing);
        self.sync_cancel.store(false, Ordering::SeqCst);

        // Its own connection, so the app stays responsive meanwhile.
        let mut lib = Library::open(self.shared.paths.database())?;
        let peer = cadence_sync::load_peer(&lib)
            .map_err(sync_error)?
            .ok_or_else(|| say("This device is not paired with a computer."))?;
        let scope = cadence_sync::load_scope(&lib).map_err(sync_error)?;

        let observer = self.shared.observer();
        let mut last_report = Instant::now() - Duration::from_secs(1);
        let mut last_refresh = Instant::now();
        let mut last_phase = None;
        let result = cadence_sync::sync(
            &self.shared.paths.root,
            &mut lib,
            &peer,
            &scope,
            &self.sync_cancel,
            &mut |p| {
                let changed_phase = last_phase != Some(p.phase);
                last_phase = Some(p.phase);
                if changed_phase || last_report.elapsed() >= Duration::from_millis(120) {
                    last_report = Instant::now();
                    if let Some(o) = &observer {
                        o.sync_progress(p.into());
                    }
                }
                // Let lists fill in as songs arrive, but not on every chunk.
                if last_refresh.elapsed() >= Duration::from_secs(2) {
                    last_refresh = Instant::now();
                    self.shared.notify_library();
                }
            },
        );
        self.shared.notify_library();
        result.map(Into::into).map_err(sync_error)
    }

    /// Stop a running sync after the chunk it is on. What has arrived stays.
    pub fn cancel_sync(&self) {
        self.sync_cancel.store(true, Ordering::SeqCst);
    }

    /// Keep a link until the computer is reachable, then hand it over at
    /// the next sync. The computer does the downloading.
    pub fn queue_link_for_computer(&self, link: String, whole_playlist: bool) -> Result<()> {
        let link = link.trim().to_string();
        cadence_ingest::parse_link(&link).map_err(|e| CoreError::InvalidLink {
            message: e.to_string(),
        })?;
        self.lib().queue_link(&link, whole_playlist)?;
        Ok(())
    }

    /// Links added here that the computer has not received yet.
    pub fn queued_link_count(&self) -> Result<u32> {
        Ok(self.lib().queued_links()?.len() as u32)
    }
}
