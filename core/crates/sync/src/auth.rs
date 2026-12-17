//! Keys, signatures and hashes.

use hmac::{Hmac, Mac};
use sha2::{Digest, Sha256};
use std::io::Read;
use std::path::Path;

type HmacSha256 = Hmac<Sha256>;

/// How far apart the two devices' clocks may be.
pub const MAX_CLOCK_SKEW_MS: i64 = 120_000;

pub fn hex(bytes: &[u8]) -> String {
    bytes.iter().map(|b| format!("{b:02x}")).collect()
}

pub fn unhex(s: &str) -> Option<Vec<u8>> {
    if !s.len().is_multiple_of(2) || !s.is_ascii() {
        return None;
    }
    (0..s.len())
        .step_by(2)
        .map(|i| u8::from_str_radix(&s[i..i + 2], 16).ok())
        .collect()
}

pub fn is_hex(s: &str, len: usize) -> bool {
    s.len() == len && s.bytes().all(|b| b.is_ascii_hexdigit())
}

pub fn random<const N: usize>() -> [u8; N] {
    let mut bytes = [0u8; N];
    getrandom::getrandom(&mut bytes).expect("the system has no source of randomness");
    bytes
}

pub fn random_hex<const N: usize>() -> String {
    hex(&random::<N>())
}

pub fn sha256_hex(data: &[u8]) -> String {
    hex(&Sha256::digest(data))
}

pub fn sha256_file(path: &Path) -> std::io::Result<String> {
    let mut file = std::fs::File::open(path)?;
    let mut hasher = Sha256::new();
    let mut buf = vec![0u8; 1 << 16];
    loop {
        let n = file.read(&mut buf)?;
        if n == 0 {
            break;
        }
        hasher.update(&buf[..n]);
    }
    Ok(hex(&hasher.finalize()))
}

fn mac_of(key: &[u8], parts: &[&[u8]]) -> HmacSha256 {
    let mut mac = HmacSha256::new_from_slice(key).expect("HMAC accepts keys of any length");
    for part in parts {
        // Length-prefix each part so "ab"+"c" never equals "a"+"bc".
        mac.update(&(part.len() as u64).to_be_bytes());
        mac.update(part);
    }
    mac
}

/// HMAC-SHA256 over `parts`.
pub fn mac(key: &[u8], parts: &[&[u8]]) -> Vec<u8> {
    mac_of(key, parts).finalize().into_bytes().to_vec()
}

/// Check a MAC in constant time.
pub fn mac_matches(key: &[u8], parts: &[&[u8]], expected: &[u8]) -> bool {
    mac_of(key, parts).verify_slice(expected).is_ok()
}

pub fn request_signature(
    key: &[u8],
    method: &str,
    target: &str,
    time_ms: i64,
    body: &[u8],
) -> String {
    let time = time_ms.to_string();
    hex(&mac(
        key,
        &[
            b"cadence/request",
            method.as_bytes(),
            target.as_bytes(),
            time.as_bytes(),
            sha256_hex(body).as_bytes(),
        ],
    ))
}

pub fn request_signature_matches(
    key: &[u8],
    method: &str,
    target: &str,
    time_ms: i64,
    body: &[u8],
    signature_hex: &str,
) -> bool {
    let Some(expected) = unhex(signature_hex) else {
        return false;
    };
    let time = time_ms.to_string();
    mac_matches(
        key,
        &[
            b"cadence/request",
            method.as_bytes(),
            target.as_bytes(),
            time.as_bytes(),
            sha256_hex(body).as_bytes(),
        ],
        &expected,
    )
}

/// Signature of a response, tied to the request it answers.
pub fn response_signature(key: &[u8], request_signature: &str, body: &[u8]) -> String {
    hex(&mac(
        key,
        &[
            b"cadence/response",
            request_signature.as_bytes(),
            sha256_hex(body).as_bytes(),
        ],
    ))
}

pub fn response_signature_matches(
    key: &[u8],
    request_signature: &str,
    body: &[u8],
    signature_hex: &str,
) -> bool {
    let Some(expected) = unhex(signature_hex) else {
        return false;
    };
    mac_matches(
        key,
        &[
            b"cadence/response",
            request_signature.as_bytes(),
            sha256_hex(body).as_bytes(),
        ],
        &expected,
    )
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn hex_round_trips() {
        let bytes = [0u8, 1, 0xab, 0xff];
        assert_eq!(hex(&bytes), "0001abff");
        assert_eq!(unhex("0001abff").unwrap(), bytes);
        assert!(unhex("abc").is_none());
        assert!(unhex("zz").is_none());
    }

    #[test]
    fn signatures_bind_everything_they_cover() {
        let key = b"k";
        let sig = request_signature(key, "GET", "/v1/manifest", 1000, b"");
        assert!(request_signature_matches(
            key,
            "GET",
            "/v1/manifest",
            1000,
            b"",
            &sig
        ));
        assert!(!request_signature_matches(
            key,
            "POST",
            "/v1/manifest",
            1000,
            b"",
            &sig
        ));
        assert!(!request_signature_matches(
            key,
            "GET",
            "/v1/other",
            1000,
            b"",
            &sig
        ));
        assert!(!request_signature_matches(
            key,
            "GET",
            "/v1/manifest",
            1001,
            b"",
            &sig
        ));
        assert!(!request_signature_matches(
            key,
            "GET",
            "/v1/manifest",
            1000,
            b"x",
            &sig
        ));
        assert!(!request_signature_matches(
            b"other",
            "GET",
            "/v1/manifest",
            1000,
            b"",
            &sig
        ));
        assert!(!request_signature_matches(
            key,
            "GET",
            "/v1/manifest",
            1000,
            b"",
            "nothex"
        ));

        let resp = response_signature(key, &sig, b"body");
        assert!(response_signature_matches(key, &sig, b"body", &resp));
        assert!(!response_signature_matches(key, &sig, b"other", &resp));
        assert!(!response_signature_matches(
            key,
            "different request",
            b"body",
            &resp
        ));
    }

    #[test]
    fn parts_cannot_be_shifted_into_each_other() {
        assert_ne!(mac(b"k", &[b"ab", b"c"]), mac(b"k", &[b"a", b"bc"]));
    }
}
