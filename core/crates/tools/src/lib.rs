//! Installs and updates the helper programs Cadence needs to fetch music:
//! `yt-dlp` (downloads the audio) and `deno` (the JavaScript runtime yt-dlp
//! needs to read YouTube pages).
//!
//! Both are downloaded from their projects' official GitHub releases into
//! a folder Cadence owns, and every file is checked against the SHA-256 the
//! project publishes next to it before it is used. Nothing is installed
//! system-wide and no package manager is needed.
//!
//! Downloading is done by the `curl` program that ships with macOS (and
//! most Linux systems), which brings proxy and certificate handling for free.

use sha2::{Digest, Sha256};
use std::fs::File;
use std::io::{Read, Write};
use std::path::{Path, PathBuf};
use std::process::{Command, Stdio};
use std::time::Duration;

#[derive(Debug, thiserror::Error)]
pub enum ToolError {
    #[error("this device cannot run the downloader tools")]
    Unsupported,
    #[error("download failed: {0}")]
    Download(String),
    #[error("{0} did not match its published checksum, so it was not installed")]
    Checksum(String),
    #[error("{0}")]
    Archive(String),
    #[error("{0}")]
    Io(String),
}

impl From<std::io::Error> for ToolError {
    fn from(e: std::io::Error) -> Self {
        ToolError::Io(e.to_string())
    }
}

type Result<T> = std::result::Result<T, ToolError>;

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum Tool {
    YtDlp,
    Deno,
}

impl Tool {
    pub fn name(self) -> &'static str {
        match self {
            Tool::YtDlp => "yt-dlp",
            Tool::Deno => "deno",
        }
    }
}

/// The release files to use on this kind of computer.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct Platform {
    pub ytdlp_asset: &'static str,
    pub deno_asset: &'static str,
}

impl Platform {
    /// `None` where the tools cannot run (iPhone).
    pub fn current() -> Option<Platform> {
        if cfg!(target_os = "ios") {
            return None;
        }
        if cfg!(target_os = "macos") {
            return Some(Platform {
                // One universal binary for Apple Silicon and Intel.
                ytdlp_asset: "yt-dlp_macos",
                deno_asset: if cfg!(target_arch = "aarch64") {
                    "deno-aarch64-apple-darwin.zip"
                } else {
                    "deno-x86_64-apple-darwin.zip"
                },
            });
        }
        if cfg!(all(target_os = "linux", target_arch = "x86_64")) {
            return Some(Platform {
                ytdlp_asset: "yt-dlp_linux",
                deno_asset: "deno-x86_64-unknown-linux-gnu.zip",
            });
        }
        if cfg!(all(target_os = "linux", target_arch = "aarch64")) {
            return Some(Platform {
                ytdlp_asset: "yt-dlp_linux_aarch64",
                deno_asset: "deno-aarch64-unknown-linux-gnu.zip",
            });
        }
        None
    }

    fn asset(&self, tool: Tool) -> &'static str {
        match tool {
            Tool::YtDlp => self.ytdlp_asset,
            Tool::Deno => self.deno_asset,
        }
    }
}

/// Where release files come from.
#[derive(Debug, Clone)]
pub enum Source {
    /// The projects' official GitHub releases (the latest version).
    GitHub,
    /// A folder holding the same files, for offline installs and tests.
    Directory(PathBuf),
}

impl Source {
    /// URL of a file, and of the file holding its published checksum.
    fn locate(&self, tool: Tool, asset: &str) -> (String, String) {
        match (self, tool) {
            (Source::GitHub, Tool::YtDlp) => {
                let base = "https://github.com/yt-dlp/yt-dlp/releases/latest/download";
                (format!("{base}/{asset}"), format!("{base}/SHA2-256SUMS"))
            }
            (Source::GitHub, Tool::Deno) => {
                let base = "https://github.com/denoland/deno/releases/latest/download";
                (
                    format!("{base}/{asset}"),
                    format!("{base}/{asset}.sha256sum"),
                )
            }
            (Source::Directory(dir), Tool::YtDlp) => (
                dir.join(asset).to_string_lossy().into_owned(),
                dir.join("SHA2-256SUMS").to_string_lossy().into_owned(),
            ),
            (Source::Directory(dir), Tool::Deno) => (
                dir.join(asset).to_string_lossy().into_owned(),
                dir.join(format!("{asset}.sha256sum"))
                    .to_string_lossy()
                    .into_owned(),
            ),
        }
    }
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub enum Step {
    Checking,
    Downloading,
    Verifying,
    Installing,
    Done,
}

/// Reported while an install runs.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct Progress {
    pub tool: Tool,
    pub step: Step,
    pub bytes_done: u64,
}

/// What is installed.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct Installed {
    pub path: PathBuf,
    pub version: Option<String>,
}

pub struct Toolbox {
    dir: PathBuf,
    source: Source,
    platform: Option<Platform>,
}

impl Toolbox {
    /// Tools live in `dir`, downloaded from the official releases.
    pub fn new(dir: impl Into<PathBuf>) -> Self {
        Toolbox {
            dir: dir.into(),
            source: Source::GitHub,
            platform: Platform::current(),
        }
    }

    pub fn with_source(mut self, source: Source) -> Self {
        self.source = source;
        self
    }

    pub fn with_platform(mut self, platform: Platform) -> Self {
        self.platform = Some(platform);
        self
    }

    pub fn dir(&self) -> &Path {
        &self.dir
    }

    pub fn path(&self, tool: Tool) -> PathBuf {
        self.dir.join(tool.name())
    }

    fn marker(&self, tool: Tool) -> PathBuf {
        self.dir.join(format!("{}.sha256", tool.name()))
    }

    /// The tool, if it is installed and runs.
    pub fn installed(&self, tool: Tool) -> Option<Installed> {
        let path = self.path(tool);
        let version = run_version(&path)?;
        Some(Installed {
            path,
            version: Some(version),
        })
    }

    /// Install whichever of the tools is missing or broken. Returns the
    /// tools that were installed.
    pub fn install_missing(&self, on_progress: &mut dyn FnMut(Progress)) -> Result<Vec<Tool>> {
        let mut done = Vec::new();
        for tool in [Tool::YtDlp, Tool::Deno] {
            if self.installed(tool).is_none() {
                self.install(tool, on_progress)?;
                done.push(tool);
            }
        }
        Ok(done)
    }

    /// Install the newest release of `tool`, replacing any older one.
    pub fn install(&self, tool: Tool, on_progress: &mut dyn FnMut(Progress)) -> Result<()> {
        let platform = self.platform.as_ref().ok_or(ToolError::Unsupported)?;
        let asset = platform.asset(tool);
        let (file_url, sums_url) = self.source.locate(tool, asset);
        let report = |on: &mut dyn FnMut(Progress), step: Step, bytes: u64| {
            on(Progress {
                tool,
                step,
                bytes_done: bytes,
            })
        };

        std::fs::create_dir_all(&self.dir)?;
        let work = self.dir.join(".download");
        let _ = std::fs::remove_dir_all(&work);
        std::fs::create_dir_all(&work)?;
        let result = (|| -> Result<()> {
            report(on_progress, Step::Checking, 0);
            let sums = self.fetch_text(&sums_url, &work)?;
            let expected = parse_checksum(&sums, asset)
                .ok_or_else(|| ToolError::Download(format!("no published checksum for {asset}")))?;

            let file = work.join(asset);
            self.fetch_file(&file_url, &file, &mut |bytes| {
                report(on_progress, Step::Downloading, bytes)
            })?;

            report(on_progress, Step::Verifying, 0);
            if sha256_file(&file)? != expected {
                return Err(ToolError::Checksum(asset.to_string()));
            }

            report(on_progress, Step::Installing, 0);
            let ready = work.join(tool.name());
            match tool {
                Tool::YtDlp => std::fs::rename(&file, &ready)?,
                Tool::Deno => extract_entry(&file, "deno", &ready)?,
            }
            make_executable(&ready)?;
            // Prove it runs before it replaces a working copy.
            if run_version(&ready).is_none() {
                return Err(ToolError::Download(format!(
                    "{} was downloaded but does not run on this computer",
                    tool.name()
                )));
            }
            std::fs::rename(&ready, self.path(tool))?;
            std::fs::write(self.marker(tool), format!("{expected}\n"))?;
            report(on_progress, Step::Done, 0);
            Ok(())
        })();
        let _ = std::fs::remove_dir_all(&work);
        result
    }

    /// Whether the project has published a newer release than the one
    /// installed. Costs one tiny download.
    pub fn is_outdated(&self, tool: Tool) -> Result<bool> {
        let platform = self.platform.as_ref().ok_or(ToolError::Unsupported)?;
        let asset = platform.asset(tool);
        let (_, sums_url) = self.source.locate(tool, asset);
        std::fs::create_dir_all(&self.dir)?;
        let scratch = self.dir.join(".check");
        let _ = std::fs::remove_dir_all(&scratch);
        std::fs::create_dir_all(&scratch)?;
        let text = self.fetch_text(&sums_url, &scratch);
        let _ = std::fs::remove_dir_all(&scratch);
        let latest = parse_checksum(&text?, asset)
            .ok_or_else(|| ToolError::Download(format!("no published checksum for {asset}")))?;
        let ours = std::fs::read_to_string(self.marker(tool)).unwrap_or_default();
        Ok(ours.trim() != latest)
    }

    /// Install newer releases of the tools that are installed. YouTube
    /// changes often and yt-dlp has to keep up. Returns what was updated.
    pub fn update(&self, on_progress: &mut dyn FnMut(Progress)) -> Result<Vec<Tool>> {
        let mut updated = Vec::new();
        for tool in [Tool::YtDlp, Tool::Deno] {
            if self.installed(tool).is_some() && self.is_outdated(tool)? {
                self.install(tool, on_progress)?;
                updated.push(tool);
            }
        }
        Ok(updated)
    }

    fn fetch_text(&self, url: &str, scratch: &Path) -> Result<String> {
        let target = scratch.join("text");
        self.fetch_file(url, &target, &mut |_| {})?;
        let bytes = std::fs::read(&target)?;
        let _ = std::fs::remove_file(&target);
        // A checksum list is a few kilobytes; anything huge is not one.
        if bytes.len() > 1 << 20 {
            return Err(ToolError::Download("checksum list is too large".into()));
        }
        String::from_utf8(bytes)
            .map_err(|_| ToolError::Download("checksum list is not text".into()))
    }

    fn fetch_file(&self, url: &str, dest: &Path, on_bytes: &mut dyn FnMut(u64)) -> Result<()> {
        match &self.source {
            Source::Directory(_) => {
                let bytes = std::fs::copy(url, dest)?;
                on_bytes(bytes);
                Ok(())
            }
            Source::GitHub => curl(url, dest, on_bytes),
        }
    }
}

/// Download with `curl`, reporting the size as it grows.
fn curl(url: &str, dest: &Path, on_bytes: &mut dyn FnMut(u64)) -> Result<()> {
    let mut child = Command::new("curl")
        .args([
            "--fail",
            "--location",
            "--silent",
            "--show-error",
            "--proto",
            "=https",
            "--proto-redir",
            "=https",
            "--tlsv1.2",
            "--retry",
            "3",
            "--connect-timeout",
            "20",
            "--max-time",
            "1200",
            "--output",
        ])
        .arg(dest)
        .arg(url)
        .stdin(Stdio::null())
        .stdout(Stdio::null())
        .stderr(Stdio::piped())
        .spawn()
        .map_err(|e| ToolError::Download(format!("could not run curl: {e}")))?;

    let mut last = 0;
    let status = loop {
        if let Some(status) = child.try_wait()? {
            break status;
        }
        let size = std::fs::metadata(dest).map(|m| m.len()).unwrap_or(0);
        if size != last {
            last = size;
            on_bytes(size);
        }
        std::thread::sleep(Duration::from_millis(150));
    };
    if !status.success() {
        let mut message = String::new();
        if let Some(mut err) = child.stderr.take() {
            let _ = err.read_to_string(&mut message);
        }
        let message = message.trim();
        return Err(ToolError::Download(if message.is_empty() {
            format!("curl exited with {status}")
        } else {
            message.to_string()
        }));
    }
    on_bytes(std::fs::metadata(dest).map(|m| m.len()).unwrap_or(0));
    Ok(())
}

/// Find `name` in a `sha256sum`-style list (`<hash>  <file>`).
pub fn parse_checksum(list: &str, name: &str) -> Option<String> {
    list.lines().find_map(|line| {
        let mut parts = line.split_whitespace();
        let hash = parts.next()?;
        let file = parts.next()?.trim_start_matches('*');
        let file = file.rsplit('/').next().unwrap_or(file);
        let valid = hash.len() == 64 && hash.bytes().all(|b| b.is_ascii_hexdigit());
        (valid && file == name && parts.next().is_none()).then(|| hash.to_ascii_lowercase())
    })
}

pub fn sha256_file(path: &Path) -> std::io::Result<String> {
    let mut file = File::open(path)?;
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

fn hex(bytes: &[u8]) -> String {
    bytes.iter().map(|b| format!("{b:02x}")).collect()
}

/// Copy the entry called `name` out of the zip at `archive`.
fn extract_entry(archive: &Path, name: &str, dest: &Path) -> Result<()> {
    /// Far larger than any real release.
    const MAX_BYTES: u64 = 1 << 30;
    let mut zip = zip::ZipArchive::new(File::open(archive)?)
        .map_err(|e| ToolError::Archive(format!("cannot read the download: {e}")))?;
    let index = (0..zip.len())
        .find(|&i| {
            zip.by_index(i)
                .map(|f| f.is_file() && f.name().rsplit('/').next() == Some(name))
                .unwrap_or(false)
        })
        .ok_or_else(|| ToolError::Archive(format!("{name} is not in the download")))?;
    let entry = zip
        .by_index(index)
        .map_err(|e| ToolError::Archive(e.to_string()))?;
    let mut out = File::create(dest)?;
    let copied = std::io::copy(&mut entry.take(MAX_BYTES + 1), &mut out)?;
    if copied > MAX_BYTES {
        return Err(ToolError::Archive(format!("{name} is unexpectedly large")));
    }
    out.flush()?;
    Ok(())
}

#[cfg(unix)]
fn make_executable(path: &Path) -> std::io::Result<()> {
    use std::os::unix::fs::PermissionsExt;
    std::fs::set_permissions(path, std::fs::Permissions::from_mode(0o755))
}

#[cfg(not(unix))]
fn make_executable(_: &Path) -> std::io::Result<()> {
    Ok(())
}

/// ETXTBSY: the program file is open for writing somewhere.
fn is_text_file_busy(e: &std::io::Error) -> bool {
    // 26 on Linux and macOS alike.
    cfg!(unix) && e.raw_os_error() == Some(26)
}

/// First line of `<program> --version`, if the program runs.
fn run_version(program: &Path) -> Option<String> {
    if !program.is_file() {
        return None;
    }
    // A file this process has just written can be briefly "busy": another
    // thread may fork while the file is still open for writing, and the child
    // holds that handle until it starts its own program. Wait that out.
    let mut attempts = 0;
    let output = loop {
        match Command::new(program)
            .arg("--version")
            .stdin(Stdio::null())
            .stderr(Stdio::null())
            .output()
        {
            Ok(output) => break output,
            Err(e) if is_text_file_busy(&e) && attempts < 20 => {
                attempts += 1;
                std::thread::sleep(std::time::Duration::from_millis(50));
            }
            Err(_) => return None,
        }
    };
    if !output.status.success() {
        return None;
    }
    let text = String::from_utf8_lossy(&output.stdout);
    let line = text.lines().next()?.trim();
    (!line.is_empty()).then(|| line.to_string())
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn finds_a_checksum_by_exact_name() {
        let h1 = "a".repeat(64);
        let h2 = "b".repeat(64);
        let list = format!("{h1}  yt-dlp_macos_legacy\n{h2}  yt-dlp_macos\n");
        assert_eq!(parse_checksum(&list, "yt-dlp_macos"), Some(h2));
        assert_eq!(parse_checksum(&list, "yt-dlp_linux"), None);
    }

    #[test]
    fn accepts_binary_mode_marker_and_paths() {
        let h = "C".repeat(64);
        let list = format!("{h} *dist/deno.zip\n");
        assert_eq!(parse_checksum(&list, "deno.zip"), Some("c".repeat(64)));
    }

    #[test]
    fn rejects_malformed_lines() {
        assert_eq!(parse_checksum("zzzz  file", "file"), None);
        assert_eq!(
            parse_checksum(&format!("{}  file extra", "a".repeat(64)), "file"),
            None
        );
        assert_eq!(parse_checksum("", "file"), None);
    }
}
