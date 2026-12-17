//! What the phone remembers about its computer, kept in the library.

use crate::{client::Scope, pairing::Peer, Result};
use cadence_db::Library;
use serde::{Deserialize, Serialize};

const PEER: &str = "sync.peer";
const SCOPE: &str = "sync.scope";
const SUMMARY: &str = "sync.summary";
pub(crate) const MIRRORED_PLAYLISTS: &str = "sync.playlists";

pub fn load_peer(lib: &Library) -> Result<Option<Peer>> {
    Ok(match lib.kv_get(PEER)? {
        Some(json) => serde_json::from_str(&json).ok(),
        None => None,
    })
}

pub fn save_peer(lib: &Library, peer: &Peer) -> Result<()> {
    lib.kv_set(PEER, &serde_json::to_string(peer)?)?;
    Ok(())
}

/// Forget the computer. Songs already on the phone stay.
pub fn forget_peer(lib: &Library) -> Result<()> {
    lib.kv_delete(PEER)?;
    lib.kv_delete(SUMMARY)?;
    Ok(())
}

pub fn load_scope(lib: &Library) -> Result<Scope> {
    Ok(lib
        .kv_get(SCOPE)?
        .and_then(|json| serde_json::from_str(&json).ok())
        .unwrap_or(Scope::All))
}

pub fn save_scope(lib: &Library, scope: &Scope) -> Result<()> {
    lib.kv_set(SCOPE, &serde_json::to_string(scope)?)?;
    Ok(())
}

/// How the last sync went.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct SyncSummary {
    pub at: i64,
    pub added: u32,
    pub removed: u32,
    pub failed: u32,
    /// The first problem, if any.
    pub problem: Option<String>,
}

pub fn load_sync_summary(lib: &Library) -> Result<Option<SyncSummary>> {
    Ok(lib
        .kv_get(SUMMARY)?
        .and_then(|json| serde_json::from_str(&json).ok()))
}

pub(crate) fn save_sync_summary(lib: &Library, summary: &SyncSummary) -> Result<()> {
    lib.kv_set(SUMMARY, &serde_json::to_string(summary)?)?;
    Ok(())
}
