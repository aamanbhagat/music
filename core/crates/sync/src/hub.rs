//! The server side: runs on the computer that holds the library.

use crate::auth::{self, mac_matches};
use crate::pairing::{derive, HUB_ID, PHONE_ID};
use crate::proto::*;
use crate::{Result, SyncError};
use cadence_db::{Device, Library};
use cadence_model::{now_ms, PlaylistEntry, TrackSort};
use spake2::{Ed25519Group, Identity, Password, Spake2};
use std::collections::HashMap;
use std::io::{Read, Seek, SeekFrom};
use std::path::PathBuf;
use std::sync::atomic::{AtomicBool, Ordering};
use std::sync::{Arc, Mutex, MutexGuard};
use std::thread::JoinHandle;
use std::time::{Duration, Instant};
use tiny_http::{Header, Method, Request, Response, Server, StatusCode};

/// What the hub needs from the app around it.
pub trait HubHost: Send + Sync + 'static {
    /// Queue a link a phone sent. Returns a message when it cannot be used.
    fn add_link(&self, url: &str, whole_playlist: bool) -> std::result::Result<(), String>;
    /// Plays or favourites from a phone changed the library.
    fn library_changed(&self);
}

pub struct HubConfig {
    /// The library folder (holds `library.sqlite` and `media/`).
    pub library_dir: PathBuf,
    /// Name shown to the phone, e.g. the computer's name.
    pub name: String,
    /// Port to listen on; 0 picks a free one.
    pub port: u16,
}

/// A code to type on the phone.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct PairingOffer {
    pub code: String,
    pub expires_in_secs: u64,
}

const PAIRING_LIFETIME: Duration = Duration::from_secs(300);
const PAIRING_ATTEMPTS: u8 = 5;
const SESSION_LIFETIME: Duration = Duration::from_secs(60);
const MAX_SESSIONS: usize = 8;
const MAX_BODY: u64 = 8 << 20;
const WORKERS: usize = 8;

struct Offer {
    code: String,
    expires: Instant,
    attempts_left: u8,
}

struct Session {
    device_id: String,
    device_name: String,
    secret: Vec<u8>,
    transcript: Vec<u8>,
    created: Instant,
}

struct Inner {
    server: Server,
    root: PathBuf,
    name: String,
    lib: Mutex<Library>,
    host: Arc<dyn HubHost>,
    offer: Mutex<Option<Offer>>,
    sessions: Mutex<HashMap<String, Session>>,
    stop: AtomicBool,
}

pub struct Hub {
    inner: Arc<Inner>,
    port: u16,
    threads: Vec<JoinHandle<()>>,
}

fn lock<T>(m: &Mutex<T>) -> MutexGuard<'_, T> {
    m.lock().unwrap_or_else(|p| p.into_inner())
}

impl Hub {
    pub fn start(config: HubConfig, host: Arc<dyn HubHost>) -> Result<Hub> {
        let lib = Library::open(config.library_dir.join("library.sqlite"))?;
        let server = Server::http(("0.0.0.0", config.port))
            .map_err(|e| SyncError::Network(format!("Could not start sharing: {e}")))?;
        let port = server
            .server_addr()
            .to_ip()
            .map(|a| a.port())
            .ok_or_else(|| SyncError::Network("Could not start sharing.".into()))?;
        let inner = Arc::new(Inner {
            server,
            root: config.library_dir,
            name: config.name,
            lib: Mutex::new(lib),
            host,
            offer: Mutex::new(None),
            sessions: Mutex::new(HashMap::new()),
            stop: AtomicBool::new(false),
        });
        let threads = (0..WORKERS)
            .map(|_| {
                let inner = inner.clone();
                std::thread::spawn(move || {
                    while !inner.stop.load(Ordering::Relaxed) {
                        match inner.server.recv_timeout(Duration::from_millis(250)) {
                            Ok(Some(request)) => inner.handle(request),
                            Ok(None) => {}
                            Err(_) => break,
                        }
                    }
                })
            })
            .collect();
        Ok(Hub {
            inner,
            port,
            threads,
        })
    }

    pub fn port(&self) -> u16 {
        self.port
    }

    /// Open pairing for five minutes and return the code to type on the phone.
    pub fn begin_pairing(&self) -> PairingOffer {
        let n = u64::from_be_bytes(auth::random::<8>()) % 1_000_000;
        let code = format!("{n:06}");
        *lock(&self.inner.offer) = Some(Offer {
            code: code.clone(),
            expires: Instant::now() + PAIRING_LIFETIME,
            attempts_left: PAIRING_ATTEMPTS,
        });
        lock(&self.inner.sessions).clear();
        PairingOffer {
            code,
            expires_in_secs: PAIRING_LIFETIME.as_secs(),
        }
    }

    pub fn cancel_pairing(&self) {
        *lock(&self.inner.offer) = None;
        lock(&self.inner.sessions).clear();
    }

    /// The code being offered, if pairing is still open.
    pub fn pairing(&self) -> Option<PairingOffer> {
        let offer = lock(&self.inner.offer);
        let offer = offer.as_ref()?;
        let left = offer.expires.checked_duration_since(Instant::now())?;
        (offer.attempts_left > 0).then(|| PairingOffer {
            code: offer.code.clone(),
            expires_in_secs: left.as_secs(),
        })
    }

    pub fn devices(&self) -> Result<Vec<Device>> {
        Ok(lock(&self.inner.lib).devices()?)
    }

    pub fn remove_device(&self, id: &str) -> Result<()> {
        lock(&self.inner.lib).remove_device(id)?;
        Ok(())
    }

    pub fn stop(mut self) {
        self.shutdown();
    }

    fn shutdown(&mut self) {
        self.inner.stop.store(true, Ordering::Relaxed);
        for t in self.threads.drain(..) {
            let _ = t.join();
        }
    }
}

impl Drop for Hub {
    fn drop(&mut self) {
        self.shutdown();
    }
}

type Failure = (u16, String);

/// A response body, and the key and request signature to sign it with.
type Signing = Option<(Vec<u8>, String)>;
type Reply = std::result::Result<(Body, Signing), Failure>;

struct Authed {
    key: Vec<u8>,
    signature: String,
}

enum Body {
    Json(Vec<u8>),
    Raw(Box<dyn FnOnce(Request) + Send>),
}

impl Inner {
    fn handle(&self, mut request: Request) {
        let method = request.method().clone();
        let target = request.url().to_string();
        let path = target.split('?').next().unwrap_or("").to_string();

        let mut body = Vec::new();
        if method == Method::Post {
            if let Err(e) = request
                .as_reader()
                .take(MAX_BODY + 1)
                .read_to_end(&mut body)
            {
                return respond_error(request, 400, &format!("unreadable request: {e}"));
            }
            if body.len() as u64 > MAX_BODY {
                return respond_error(request, 413, "the request is too large");
            }
        }

        let result = match (&method, path.as_str()) {
            (Method::Get, "/v1/hello") => self.hello(),
            (Method::Post, "/v1/pair/start") => self.pair_start(&body),
            (Method::Post, "/v1/pair/finish") => self.pair_finish(&body),
            _ => self.authenticated(&request, &method, &target, &path, &body),
        };
        match result {
            Ok((Body::Json(bytes), sig)) => respond_json(request, 200, bytes, sig),
            Ok((Body::Raw(send), _)) => send(request),
            Err((status, message)) => respond_error(request, status, &message),
        }
    }

    fn hello(&self) -> Reply {
        json(
            &Hello {
                app: "cadence".into(),
                name: self.name.clone(),
                version: 1,
            },
            None,
        )
    }

    // ---- pairing ----------------------------------------------------------

    fn pair_start(&self, body: &[u8]) -> Reply {
        let req: PairStart = parse(body)?;
        if !auth::is_hex(&req.device_id, 32) {
            return Err((400, "bad device id".into()));
        }
        let msg_a = auth::unhex(&req.msg).ok_or((400, "bad pairing message".into()))?;

        let code = {
            let mut offer = lock(&self.offer);
            let Some(o) = offer.as_mut() else {
                return Err((
                    403,
                    "Pairing is closed. Start it on the computer again.".into(),
                ));
            };
            if Instant::now() >= o.expires || o.attempts_left == 0 {
                *offer = None;
                return Err((
                    403,
                    "Pairing is closed. Start it on the computer again.".into(),
                ));
            }
            // Every attempt is spent as it starts, so guessing is limited
            // however the phone behaves afterwards.
            o.attempts_left -= 1;
            o.code.clone()
        };

        let (state, msg_b) = Spake2::<Ed25519Group>::start_b(
            &Password::new(code.as_bytes()),
            &Identity::new(PHONE_ID),
            &Identity::new(HUB_ID),
        );
        let secret = state
            .finish(&msg_a)
            .map_err(|_| (400, "bad pairing message".to_string()))?;
        let mut transcript = msg_a;
        transcript.extend_from_slice(&msg_b);

        let session = auth::random_hex::<16>();
        let mut sessions = lock(&self.sessions);
        sessions.retain(|_, s| s.created.elapsed() < SESSION_LIFETIME);
        if sessions.len() >= MAX_SESSIONS {
            return Err((429, "Too many pairing attempts. Wait a minute.".into()));
        }
        sessions.insert(
            session.clone(),
            Session {
                device_id: req.device_id,
                device_name: req.device_name,
                secret,
                transcript,
                created: Instant::now(),
            },
        );
        json(
            &PairStartReply {
                session,
                msg: auth::hex(&msg_b),
            },
            None,
        )
    }

    fn pair_finish(&self, body: &[u8]) -> Reply {
        let req: PairFinish = parse(body)?;
        // A session can be finished once, whatever the outcome.
        let session = lock(&self.sessions)
            .remove(&req.session)
            .filter(|s| s.created.elapsed() < SESSION_LIFETIME)
            .ok_or((
                403,
                "Pairing is closed. Start it on the computer again.".into(),
            ))?;

        let theirs = auth::unhex(&req.confirm).unwrap_or_default();
        if !mac_matches(
            &session.secret,
            &[
                b"cadence/confirm/client",
                &session.transcript,
                session.device_id.as_bytes(),
            ],
            &theirs,
        ) {
            return Err((403, "That code is not right.".into()));
        }

        let keys = derive(&session.secret, &session.transcript, &session.device_id);
        lock(&self.lib)
            .save_device(
                &session.device_id,
                &session.device_name,
                &auth::hex(&keys.auth_key),
            )
            .map_err(|e| (500, e.to_string()))?;
        *lock(&self.offer) = None;
        self.host.library_changed();
        json(
            &PairFinishReply {
                confirm: auth::hex(&keys.confirm_hub),
                hub_name: self.name.clone(),
            },
            None,
        )
    }

    // ---- everything else needs a paired phone -------------------------------

    fn authenticated(
        &self,
        request: &Request,
        method: &Method,
        target: &str,
        path: &str,
        body: &[u8],
    ) -> Reply {
        let authed = self.authenticate(request, method, target, body)?;
        let sign = Some((authed.key.clone(), authed.signature.clone()));
        match (method, path) {
            (Method::Get, "/v1/manifest") => {
                let manifest = self.manifest().map_err(|e| (500, e.to_string()))?;
                json(&manifest, sign)
            }
            (Method::Post, "/v1/push") => {
                let push: PushRequest = parse(body)?;
                json(&self.apply_push(push)?, sign)
            }
            (Method::Get, p) if p.starts_with("/v1/files/") => {
                self.file(&p["/v1/files/".len()..], false, request)
            }
            (Method::Get, p) if p.starts_with("/v1/art/") => {
                self.file(&p["/v1/art/".len()..], true, request)
            }
            (Method::Get, p) if p.starts_with("/v1/lyrics/") => {
                let id = &p["/v1/lyrics/".len()..];
                let lyrics = lock(&self.lib)
                    .lyrics(id)
                    .map_err(|e| (500, e.to_string()))?
                    .ok_or((404, "No lyrics for this song.".to_string()))?;
                json(&lyrics, sign)
            }
            _ => Err((404, "not found".into())),
        }
    }

    fn authenticate(
        &self,
        request: &Request,
        method: &Method,
        target: &str,
        body: &[u8],
    ) -> std::result::Result<Authed, Failure> {
        let unpaired = (
            401,
            "This device is not paired with this computer. Pair it again.".to_string(),
        );
        let (Some(id), Some(time), Some(signature)) = (
            find_header(request, H_DEVICE),
            find_header(request, H_TIME),
            find_header(request, H_SIGNATURE),
        ) else {
            return Err(unpaired);
        };
        let device = lock(&self.lib)
            .device(&id)
            .ok()
            .flatten()
            .ok_or(unpaired.clone())?;
        let key = auth::unhex(&device.key_hex).ok_or(unpaired.clone())?;
        let time: i64 = time.parse().map_err(|_| unpaired.clone())?;
        if !auth::request_signature_matches(&key, method.as_str(), target, time, body, &signature) {
            return Err(unpaired);
        }
        if (now_ms() - time).abs() > auth::MAX_CLOCK_SKEW_MS {
            return Err((
                401,
                "The clocks of this computer and the phone differ too much. Check the date and time on both.".into(),
            ));
        }
        Ok(Authed { key, signature })
    }

    fn manifest(&self) -> Result<Manifest> {
        let (tracks, favourite_times, trim_times, mut hashes, playlists) = {
            let lib = lock(&self.lib);
            let tracks = lib.tracks(TrackSort::Title, i64::MAX, 0)?;
            let mut playlists = Vec::new();
            for p in lib.playlists()? {
                let ids = lib
                    .playlist_entries(&p.id)?
                    .into_iter()
                    .filter_map(|e| match e {
                        PlaylistEntry::Track(id) => Some(id),
                        PlaylistEntry::Pending { .. } => None,
                    })
                    .collect();
                playlists.push(ManifestPlaylist {
                    playlist: p,
                    tracks: ids,
                });
            }
            (
                tracks,
                lib.favourite_times()?,
                lib.trim_times()?,
                lib.track_hashes()?,
                playlists,
            )
        };

        let mut out = Vec::with_capacity(tracks.len());
        for track in tracks {
            if !validate_rel_path(&track.rel_path) {
                continue;
            }
            // Hash a file the first time it is offered, then remember.
            if !hashes.contains_key(&track.id) {
                match auth::sha256_file(&self.root.join(&track.rel_path)) {
                    Ok(hash) => {
                        lock(&self.lib).set_track_sha256(&track.id, &hash)?;
                        hashes.insert(track.id.clone(), hash);
                    }
                    // The file is gone; there is nothing to offer.
                    Err(_) => continue,
                }
            }
            let art_sha256 = track
                .art_rel_path
                .as_deref()
                .filter(|p| validate_rel_path(p))
                .and_then(|p| auth::sha256_file(&self.root.join(p)).ok());
            let mut track = track;
            if art_sha256.is_none() {
                track.art_rel_path = None;
            }
            out.push(ManifestTrack {
                sha256: hashes[&track.id].clone(),
                favourite_at: favourite_times.get(&track.id).copied().unwrap_or(0),
                trim_at: trim_times.get(&track.id).copied().unwrap_or(0),
                art_sha256,
                track,
            });
        }
        let offered: std::collections::HashSet<&str> =
            out.iter().map(|t| t.track.id.as_str()).collect();
        let playlists = playlists
            .into_iter()
            .map(|mut p| {
                p.tracks.retain(|id| offered.contains(id.as_str()));
                p
            })
            .collect();
        Ok(Manifest {
            hub_name: self.name.clone(),
            generated_at: now_ms(),
            tracks: out,
            playlists,
        })
    }

    fn apply_push(&self, push: PushRequest) -> std::result::Result<PushResponse, Failure> {
        let mut response = PushResponse::default();
        let mut changed = false;
        {
            let mut lib = lock(&self.lib);
            for f in &push.favourites {
                if lib
                    .apply_remote_favourite(&f.track_id, f.favourite, f.at)
                    .map_err(|e| (500, e.to_string()))?
                {
                    response.favourites_applied += 1;
                    changed = true;
                }
            }
            for t in &push.trims {
                if lib
                    .apply_remote_trim(&t.track_id, t.start_ms, t.end_ms, t.at)
                    .map_err(|e| (500, e.to_string()))?
                {
                    response.trims_applied += 1;
                    changed = true;
                }
            }
            for play in &push.plays {
                if lib.import_play(play).map_err(|e| (500, e.to_string()))? {
                    response.plays_applied += 1;
                    changed = true;
                }
            }
        }
        for link in push.links {
            if let Err(message) = self.host.add_link(&link.url, link.whole_playlist) {
                response.link_errors.push(LinkError {
                    id: link.id.clone(),
                    message,
                });
            }
            response.done_links.push(link.id);
        }
        if changed {
            self.host.library_changed();
        }
        Ok(response)
    }

    /// Serve a track's audio (or artwork), honouring `Range` so an
    /// interrupted download can continue.
    fn file(&self, id: &str, artwork: bool, request: &Request) -> Reply {
        let not_found = || (404, "That song is not here.".to_string());
        let track = lock(&self.lib)
            .track(id)
            .map_err(|e| (500, e.to_string()))?
            .ok_or_else(not_found)?;
        let rel = if artwork {
            track.art_rel_path.ok_or_else(not_found)?
        } else {
            track.rel_path
        };
        if !validate_rel_path(&rel) {
            return Err(not_found());
        }
        let mut file = std::fs::File::open(self.root.join(&rel)).map_err(|_| not_found())?;
        let len = file.metadata().map_err(|e| (500, e.to_string()))?.len();

        let range = find_header(request, "Range");
        let (start, end) = match range.as_deref().map(parse_range) {
            None => (0, len),
            Some(Some((start, end))) if start < len => {
                (start, end.map_or(len, |e| (e + 1).min(len)))
            }
            Some(Some(_)) => return Err((416, "That part of the file does not exist.".into())),
            Some(None) => (0, len),
        };
        let partial = (start, end) != (0, len);
        file.seek(SeekFrom::Start(start))
            .map_err(|e| (500, e.to_string()))?;
        let count = end - start;

        Ok((
            Body::Raw(Box::new(move |request: Request| {
                let mut headers = vec![
                    header("Content-Type", "application/octet-stream"),
                    header("Accept-Ranges", "bytes"),
                ];
                if partial {
                    headers.push(header(
                        "Content-Range",
                        &format!("bytes {start}-{}/{len}", end.saturating_sub(1)),
                    ));
                }
                let status = StatusCode(if partial { 206 } else { 200 });
                // Always send a length (never chunked), which the phone needs.
                let _ = request.respond(
                    Response::new(
                        status,
                        headers,
                        file.take(count),
                        Some(count as usize),
                        None,
                    )
                    .with_chunked_threshold(usize::MAX),
                );
            })),
            None,
        ))
    }
}

fn find_header(request: &Request, name: &str) -> Option<String> {
    request
        .headers()
        .iter()
        .find(|h| h.field.as_str().as_str().eq_ignore_ascii_case(name))
        .map(|h| h.value.as_str().to_string())
}

/// `bytes=START-` or `bytes=START-END`.
fn parse_range(value: &str) -> Option<(u64, Option<u64>)> {
    let spec = value.strip_prefix("bytes=")?;
    let (start, end) = spec.split_once('-')?;
    let start: u64 = start.trim().parse().ok()?;
    let end = match end.trim() {
        "" => None,
        e => Some(e.parse().ok()?),
    };
    if end.is_some_and(|e| e < start) {
        return None;
    }
    Some((start, end))
}

fn parse<T: for<'de> serde::Deserialize<'de>>(body: &[u8]) -> std::result::Result<T, Failure> {
    serde_json::from_slice(body).map_err(|e| (400, format!("unreadable request: {e}")))
}

fn json<T: serde::Serialize>(value: &T, sign: Signing) -> Reply {
    let bytes = serde_json::to_vec(value).map_err(|e| (500, e.to_string()))?;
    Ok((Body::Json(bytes), sign))
}

fn header(name: &str, value: &str) -> Header {
    Header::from_bytes(name.as_bytes(), value.as_bytes()).expect("valid header")
}

fn respond_json(request: Request, status: u16, body: Vec<u8>, sign: Signing) {
    let mut response = Response::from_data(body.clone())
        .with_chunked_threshold(usize::MAX)
        .with_status_code(status)
        .with_header(header("Content-Type", "application/json"));
    if let Some((key, request_signature)) = sign {
        response.add_header(header(
            H_RESPONSE_SIGNATURE,
            &auth::response_signature(&key, &request_signature, &body),
        ));
    }
    let _ = request.respond(response);
}

fn respond_error(request: Request, status: u16, message: &str) {
    let body = serde_json::to_vec(&ErrorBody {
        error: message.to_string(),
    })
    .unwrap_or_default();
    respond_json(request, status, body, None);
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn parses_byte_ranges() {
        assert_eq!(parse_range("bytes=10-"), Some((10, None)));
        assert_eq!(parse_range("bytes=10-19"), Some((10, Some(19))));
        assert_eq!(parse_range("bytes=19-10"), None);
        assert_eq!(parse_range("bytes=-5"), None);
        assert_eq!(parse_range("items=1-2"), None);
        assert_eq!(parse_range("bytes=a-b"), None);
    }
}
