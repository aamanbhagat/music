//! A very small HTTP/1.1 client: enough to talk to the hub on the local
//! network. One request per connection, bodies sized by `Content-Length`.

use crate::{Result, SyncError};
use std::io::{BufRead, BufReader, Read, Write};
use std::net::{TcpStream, ToSocketAddrs};
use std::time::Duration;

const CONNECT_TIMEOUT: Duration = Duration::from_secs(6);
const IO_TIMEOUT: Duration = Duration::from_secs(30);
const MAX_HEADER_BYTES: usize = 64 * 1024;

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct Endpoint {
    pub host: String,
    pub port: u16,
}

pub struct Response {
    pub status: u16,
    headers: Vec<(String, String)>,
    reader: BufReader<TcpStream>,
    pub content_length: Option<u64>,
}

impl Response {
    pub fn header(&self, name: &str) -> Option<&str> {
        self.headers
            .iter()
            .find(|(k, _)| k.eq_ignore_ascii_case(name))
            .map(|(_, v)| v.as_str())
    }

    /// Read the whole body, refusing more than `max` bytes.
    pub fn bytes(mut self, max: u64) -> Result<Vec<u8>> {
        if let Some(len) = self.content_length {
            if len > max {
                return Err(SyncError::Protocol("the response is too large".into()));
            }
        }
        let mut out = Vec::new();
        (&mut self.reader)
            .take(max + 1)
            .read_to_end(&mut out)
            .map_err(net)?;
        if out.len() as u64 > max {
            return Err(SyncError::Protocol("the response is too large".into()));
        }
        if let Some(len) = self.content_length {
            if out.len() as u64 != len {
                return Err(SyncError::Network("the connection ended early".into()));
            }
        }
        Ok(out)
    }

    /// Copy the body to `out` in chunks, calling `on_chunk` after each.
    /// Stops with `Cancelled` when `on_chunk` returns `false`.
    pub fn copy_to(
        &mut self,
        out: &mut dyn Write,
        on_chunk: &mut dyn FnMut(u64) -> bool,
    ) -> Result<u64> {
        let mut buf = vec![0u8; 1 << 16];
        let mut total = 0u64;
        loop {
            let want = match self.content_length {
                Some(len) => (len - total).min(buf.len() as u64) as usize,
                None => buf.len(),
            };
            if want == 0 {
                break;
            }
            let n = self.reader.read(&mut buf[..want]).map_err(net)?;
            if n == 0 {
                break;
            }
            out.write_all(&buf[..n])?;
            total += n as u64;
            if !on_chunk(n as u64) {
                return Err(SyncError::Cancelled);
            }
        }
        if let Some(len) = self.content_length {
            if total != len {
                return Err(SyncError::Network("the connection ended early".into()));
            }
        }
        Ok(total)
    }
}

pub fn net(e: std::io::Error) -> SyncError {
    use std::io::ErrorKind::*;
    SyncError::Network(match e.kind() {
        TimedOut | WouldBlock => "The other device stopped answering.".to_string(),
        ConnectionRefused => "The other device is not accepting connections.".to_string(),
        _ => format!("Network problem: {e}"),
    })
}

fn connect(ep: &Endpoint) -> Result<TcpStream> {
    let addrs: Vec<_> = (ep.host.trim_matches(['[', ']']), ep.port)
        .to_socket_addrs()
        .map_err(|_| SyncError::Network(format!("Could not find {} on the network.", ep.host)))?
        .collect();
    // Prefer IPv4: it is what home networks hand out reliably.
    let mut ordered: Vec<_> = addrs.iter().filter(|a| a.is_ipv4()).collect();
    ordered.extend(addrs.iter().filter(|a| a.is_ipv6()));
    let mut last = None;
    for addr in ordered {
        match TcpStream::connect_timeout(addr, CONNECT_TIMEOUT) {
            Ok(stream) => {
                stream.set_read_timeout(Some(IO_TIMEOUT)).ok();
                stream.set_write_timeout(Some(IO_TIMEOUT)).ok();
                stream.set_nodelay(true).ok();
                return Ok(stream);
            }
            Err(e) => last = Some(e),
        }
    }
    Err(match last {
        Some(e) => net(e),
        None => SyncError::Network(format!("Could not find {} on the network.", ep.host)),
    })
}

/// Send one request and read the status line and headers of the answer.
pub fn request(
    ep: &Endpoint,
    method: &str,
    target: &str,
    headers: &[(String, String)],
    body: &[u8],
) -> Result<Response> {
    let mut stream = connect(ep)?;
    let mut head = format!(
        "{method} {target} HTTP/1.1\r\nHost: {}:{}\r\nConnection: close\r\nUser-Agent: cadence\r\n",
        ep.host, ep.port
    );
    if method == "POST" || !body.is_empty() {
        head.push_str(&format!("Content-Length: {}\r\n", body.len()));
    }
    for (k, v) in headers {
        debug_assert!(!k.contains(['\r', '\n']) && !v.contains(['\r', '\n']));
        head.push_str(&format!("{k}: {v}\r\n"));
    }
    head.push_str("\r\n");
    stream.write_all(head.as_bytes()).map_err(net)?;
    stream.write_all(body).map_err(net)?;
    stream.flush().map_err(net)?;

    let mut reader = BufReader::new(stream);
    let mut line = String::new();
    reader.read_line(&mut line).map_err(net)?;
    let status: u16 = line
        .split_whitespace()
        .nth(1)
        .and_then(|s| s.parse().ok())
        .ok_or_else(|| SyncError::Protocol("that is not a Cadence computer".into()))?;

    let mut headers = Vec::new();
    let mut seen = 0;
    loop {
        line.clear();
        let n = reader.read_line(&mut line).map_err(net)?;
        seen += n;
        if n == 0 || seen > MAX_HEADER_BYTES {
            return Err(SyncError::Protocol("unreadable response".into()));
        }
        let trimmed = line.trim_end();
        if trimmed.is_empty() {
            break;
        }
        if let Some((k, v)) = trimmed.split_once(':') {
            headers.push((k.trim().to_string(), v.trim().to_string()));
        }
    }
    let find = |name: &str| {
        headers
            .iter()
            .find(|(k, _)| k.eq_ignore_ascii_case(name))
            .map(|(_, v)| v.clone())
    };
    if find("transfer-encoding").is_some_and(|v| v.to_ascii_lowercase().contains("chunked")) {
        return Err(SyncError::Protocol("unsupported response encoding".into()));
    }
    let content_length = find("content-length").and_then(|v| v.parse().ok());
    Ok(Response {
        status,
        headers,
        reader,
        content_length,
    })
}
