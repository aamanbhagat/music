//! Pairing a phone with a computer.
//!
//! The computer shows a six-digit code. Both sides run SPAKE2 with that code
//! as the password, which gives them a shared key without the code or key
//! ever crossing the network, and without an eavesdropper or a stand-in
//! being able to test guesses offline. Each side then proves it got the same
//! key, and that key becomes the one requests are signed with.

use crate::auth::{self, mac, mac_matches};
use crate::http::{request, Endpoint};
use crate::proto::*;
use crate::{Result, SyncError};
use serde::{Deserialize, Serialize};
use spake2::{Ed25519Group, Identity, Password, Spake2};

pub(crate) const PHONE_ID: &[u8] = b"cadence-phone";
pub(crate) const HUB_ID: &[u8] = b"cadence-hub";

/// A computer a phone is paired with.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct Peer {
    pub host: String,
    pub port: u16,
    pub device_id: String,
    /// Hex of the key requests are signed with.
    pub key_hex: String,
    pub hub_name: String,
}

impl Peer {
    pub(crate) fn key(&self) -> Result<Vec<u8>> {
        auth::unhex(&self.key_hex)
            .ok_or_else(|| SyncError::Protocol("the saved pairing is damaged".into()))
    }

    pub(crate) fn endpoint(&self) -> Endpoint {
        Endpoint {
            host: self.host.clone(),
            port: self.port,
        }
    }
}

/// Keys both sides derive from the SPAKE2 secret.
pub(crate) struct Keys {
    pub auth_key: Vec<u8>,
    pub confirm_client: Vec<u8>,
    pub confirm_hub: Vec<u8>,
}

pub(crate) fn derive(secret: &[u8], transcript: &[u8], device_id: &str) -> Keys {
    let id = device_id.as_bytes();
    Keys {
        auth_key: mac(secret, &[b"cadence/auth-key", transcript, id]),
        confirm_client: mac(secret, &[b"cadence/confirm/client", transcript, id]),
        confirm_hub: mac(secret, &[b"cadence/confirm/hub", transcript, id]),
    }
}

/// Keep only the digits of what the user typed.
pub(crate) fn normalise_code(code: &str) -> String {
    code.chars().filter(|c| c.is_ascii_digit()).collect()
}

/// Pair with the computer at `host:port` using the code it is showing.
pub fn pair(host: &str, port: u16, code: &str, device_name: &str) -> Result<Peer> {
    let code = normalise_code(code);
    if code.len() != 6 {
        return Err(SyncError::WrongCode);
    }
    let ep = Endpoint {
        host: host.to_string(),
        port,
    };
    let device_id = auth::random_hex::<16>();

    let (state, msg_a) = Spake2::<Ed25519Group>::start_a(
        &Password::new(code.as_bytes()),
        &Identity::new(PHONE_ID),
        &Identity::new(HUB_ID),
    );
    let start = PairStart {
        device_id: device_id.clone(),
        device_name: device_name.chars().take(80).collect(),
        msg: auth::hex(&msg_a),
    };
    let reply: PairStartReply = post_json(&ep, "/v1/pair/start", &start)?;
    let msg_b =
        auth::unhex(&reply.msg).ok_or_else(|| SyncError::Protocol("bad pairing message".into()))?;
    let secret = state
        .finish(&msg_b)
        .map_err(|_| SyncError::Protocol("bad pairing message".into()))?;

    let mut transcript = msg_a.clone();
    transcript.extend_from_slice(&msg_b);
    let keys = derive(&secret, &transcript, &device_id);

    let finish = PairFinish {
        session: reply.session,
        confirm: auth::hex(&keys.confirm_client),
    };
    let done: PairFinishReply = post_json(&ep, "/v1/pair/finish", &finish)?;
    let theirs = auth::unhex(&done.confirm).ok_or(SyncError::Untrusted)?;
    if !mac_matches(
        &secret,
        &[b"cadence/confirm/hub", &transcript, device_id.as_bytes()],
        &theirs,
    ) {
        return Err(SyncError::Untrusted);
    }
    Ok(Peer {
        host: host.to_string(),
        port,
        device_id,
        key_hex: auth::hex(&keys.auth_key),
        hub_name: done.hub_name,
    })
}

fn post_json<B: Serialize, R: for<'de> Deserialize<'de>>(
    ep: &Endpoint,
    target: &str,
    body: &B,
) -> Result<R> {
    let bytes = serde_json::to_vec(body)?;
    let response = request(
        ep,
        "POST",
        target,
        &[("Content-Type".into(), "application/json".into())],
        &bytes,
    )?;
    let status = response.status;
    let body = response.bytes(1 << 20)?;
    if status == 200 {
        return Ok(serde_json::from_slice(&body)?);
    }
    let message = serde_json::from_slice::<ErrorBody>(&body)
        .map(|e| e.error)
        .unwrap_or_default();
    Err(match status {
        403 if message.contains("closed") => SyncError::PairingClosed,
        403 => SyncError::WrongCode,
        _ => SyncError::Rejected(if message.is_empty() {
            format!("The computer answered with status {status}.")
        } else {
            message
        }),
    })
}

/// Ask whatever is at `host:port` whether it is a Cadence computer, and
/// what it is called. Needs no pairing.
pub fn hello(host: &str, port: u16) -> Result<String> {
    let ep = Endpoint {
        host: host.to_string(),
        port,
    };
    let response = request(&ep, "GET", "/v1/hello", &[], b"")?;
    let status = response.status;
    let body = response.bytes(1 << 16)?;
    let not_cadence = || SyncError::Protocol("That is not a Cadence computer.".into());
    if status != 200 {
        return Err(not_cadence());
    }
    let hello: Hello = serde_json::from_slice(&body).map_err(|_| not_cadence())?;
    if hello.app != "cadence" {
        return Err(not_cadence());
    }
    Ok(hello.name)
}
