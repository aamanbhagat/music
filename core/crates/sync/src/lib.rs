//! Syncing a Cadence library between a computer and a phone over the local
//! network.
//!
//! The computer runs a small HTTP server (the *hub*). The phone pairs with
//! it once, using a six-digit code shown on the computer, and from then on
//! every request it makes is signed with a key only the two of them hold.
//! The phone downloads songs it is missing, checks each against the SHA-256
//! the computer published, and reports back what it did: favourites, plays
//! and links added while away.
//!
//! Pairing uses SPAKE2, so a six-digit code is enough: someone on the same
//! network gets one guess per attempt and learns nothing from watching.
//! Traffic is authenticated but not encrypted, which is the usual trade-off
//! for talking to a device on your own network.

mod auth;
mod client;
mod http;
mod hub;
mod pairing;
mod proto;
mod store;
#[cfg(test)]
mod tests;

pub use client::{sync, Phase, Progress, Report, Scope};
pub use hub::{Hub, HubConfig, HubHost, PairingOffer};
pub use pairing::{hello, pair, Peer};
pub use proto::validate_rel_path;
pub use store::{
    forget_peer, load_peer, load_scope, load_storage_limit, load_sync_summary, save_peer,
    save_scope, save_storage_limit, SyncSummary,
};

/// The first non-loopback IPv4 address of this computer, as other devices
/// on the network see it.
pub fn local_address() -> Option<std::net::IpAddr> {
    // Connecting a UDP socket sends nothing; it only makes the system pick
    // the interface it would use to reach the address.
    let socket = std::net::UdpSocket::bind("0.0.0.0:0").ok()?;
    socket.connect("192.0.2.1:9").ok()?;
    let addr = socket.local_addr().ok()?.ip();
    (!addr.is_loopback() && !addr.is_unspecified()).then_some(addr)
}

#[derive(Debug, Clone, PartialEq, Eq, thiserror::Error)]
pub enum SyncError {
    /// The other device could not be reached.
    #[error("{0}")]
    Network(String),
    /// The other device does not accept this one (removed, or clocks differ).
    #[error("{0}")]
    Unauthorized(String),
    /// The other device understood the request and said no.
    #[error("{0}")]
    Rejected(String),
    #[error("That code is not right.")]
    WrongCode,
    #[error("Pairing is not open on the other device. Start it there and try again.")]
    PairingClosed,
    /// The device answering did not prove it knows the code.
    #[error("The device that answered is not the one showing the code.")]
    Untrusted,
    #[error("{0}")]
    Protocol(String),
    #[error("{0}")]
    Io(String),
    #[error("{0}")]
    Db(String),
    #[error("Sync was cancelled.")]
    Cancelled,
}

impl From<std::io::Error> for SyncError {
    fn from(e: std::io::Error) -> Self {
        SyncError::Io(e.to_string())
    }
}

impl From<cadence_db::DbError> for SyncError {
    fn from(e: cadence_db::DbError) -> Self {
        SyncError::Db(e.to_string())
    }
}

impl From<serde_json::Error> for SyncError {
    fn from(e: serde_json::Error) -> Self {
        SyncError::Protocol(format!("unreadable message: {e}"))
    }
}

pub type Result<T> = std::result::Result<T, SyncError>;
