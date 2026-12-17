//! The messages the two devices exchange.

use cadence_db::PlayRecord;
use cadence_model::{Playlist, Track, UnixMillis};
use serde::{Deserialize, Serialize};

/// Header names.
pub const H_DEVICE: &str = "X-Cadence-Device";
pub const H_TIME: &str = "X-Cadence-Time";
pub const H_SIGNATURE: &str = "X-Cadence-Signature";
pub const H_RESPONSE_SIGNATURE: &str = "X-Cadence-Response-Signature";

#[derive(Debug, Serialize, Deserialize)]
pub struct Hello {
    pub app: String,
    pub name: String,
    pub version: u32,
}

#[derive(Debug, Serialize, Deserialize)]
pub struct PairStart {
    pub device_id: String,
    pub device_name: String,
    pub msg: String,
}

#[derive(Debug, Serialize, Deserialize)]
pub struct PairStartReply {
    pub session: String,
    pub msg: String,
}

#[derive(Debug, Serialize, Deserialize)]
pub struct PairFinish {
    pub session: String,
    pub confirm: String,
}

#[derive(Debug, Serialize, Deserialize)]
pub struct PairFinishReply {
    pub confirm: String,
    pub hub_name: String,
}

#[derive(Debug, Serialize, Deserialize)]
pub struct ErrorBody {
    pub error: String,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct ManifestTrack {
    #[serde(flatten)]
    pub track: Track,
    /// SHA-256 of the audio file.
    pub sha256: String,
    pub favourite_at: UnixMillis,
    pub art_sha256: Option<String>,
    /// When the trim last changed on the computer (0 for never).
    #[serde(default)]
    pub trim_at: UnixMillis,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct ManifestPlaylist {
    #[serde(flatten)]
    pub playlist: Playlist,
    /// Ids of the tracks, in order. Songs not downloaded yet are left out.
    pub tracks: Vec<String>,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct Manifest {
    pub hub_name: String,
    pub generated_at: UnixMillis,
    pub tracks: Vec<ManifestTrack>,
    pub playlists: Vec<ManifestPlaylist>,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct FavouriteChange {
    pub track_id: String,
    pub favourite: bool,
    pub at: UnixMillis,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct TrimChange {
    pub track_id: String,
    pub start_ms: Option<i64>,
    pub end_ms: Option<i64>,
    pub at: UnixMillis,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct PushLink {
    pub id: String,
    pub url: String,
    pub whole_playlist: bool,
}

#[derive(Debug, Default, Serialize, Deserialize)]
pub struct PushRequest {
    pub favourites: Vec<FavouriteChange>,
    pub plays: Vec<PlayRecord>,
    pub links: Vec<PushLink>,
    #[serde(default)]
    pub trims: Vec<TrimChange>,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct LinkError {
    pub id: String,
    pub message: String,
}

#[derive(Debug, Default, Serialize, Deserialize)]
pub struct PushResponse {
    /// Links the computer dealt with, successfully or not. The phone does
    /// not send these again.
    pub done_links: Vec<String>,
    pub link_errors: Vec<LinkError>,
    pub favourites_applied: usize,
    pub plays_applied: usize,
    #[serde(default)]
    pub trims_applied: usize,
}

/// Whether `path` is a safe place inside a library folder to keep a file
/// received from another device: under `media/` or `art/`, with no way to
/// climb out of it.
pub fn validate_rel_path(path: &str) -> bool {
    if path.is_empty() || path.len() > 512 || path.contains('\\') || path.contains('\0') {
        return false;
    }
    let mut parts = path.split('/');
    match parts.next() {
        Some("media") | Some("art") => {}
        _ => return false,
    }
    let mut count = 0;
    for part in parts {
        if part.is_empty() || part == "." || part == ".." || part.contains(':') {
            return false;
        }
        count += 1;
    }
    count > 0
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn only_paths_inside_the_library_are_accepted() {
        assert!(validate_rel_path("media/ab/abc.caf"));
        assert!(validate_rel_path("art/abc.jpg"));
        for bad in [
            "",
            "media",
            "media/",
            "/etc/passwd",
            "../x",
            "media/../../x",
            "media/./x",
            "media//x",
            "other/x",
            "media\\x",
            "media/C:/x",
            "library.sqlite",
        ] {
            assert!(!validate_rel_path(bad), "{bad:?} should be refused");
        }
    }
}
