//! Installing from a local folder that looks like the releases page.

use cadence_tools::*;
use sha2::{Digest, Sha256};
use std::io::Write;
use std::path::Path;

const PLATFORM: Platform = Platform {
    ytdlp_asset: "yt-dlp_test",
    deno_asset: "deno-test.zip",
};

fn sha(bytes: &[u8]) -> String {
    Sha256::digest(bytes)
        .iter()
        .map(|b| format!("{b:02x}"))
        .collect()
}

fn script(version: &str) -> Vec<u8> {
    format!("#!/bin/sh\necho {version}\n").into_bytes()
}

fn zip_with(name: &str, bytes: &[u8]) -> Vec<u8> {
    let mut out = std::io::Cursor::new(Vec::new());
    {
        let mut zip = zip::ZipWriter::new(&mut out);
        let options = zip::write::SimpleFileOptions::default()
            .compression_method(zip::CompressionMethod::Stored);
        zip.start_file(name, options).unwrap();
        zip.write_all(bytes).unwrap();
        zip.finish().unwrap();
    }
    out.into_inner()
}

/// Publish a release in `dir`; the checksum lists are right unless told otherwise.
fn publish(dir: &Path, ytdlp: &str, deno: &str, corrupt_sums: bool) {
    let ytdlp_file = script(ytdlp);
    let deno_zip = zip_with("deno", &script(deno));
    std::fs::write(dir.join("yt-dlp_test"), &ytdlp_file).unwrap();
    std::fs::write(dir.join("deno-test.zip"), &deno_zip).unwrap();
    let (a, b) = if corrupt_sums {
        ("0".repeat(64), "1".repeat(64))
    } else {
        (sha(&ytdlp_file), sha(&deno_zip))
    };
    std::fs::write(
        dir.join("SHA2-256SUMS"),
        format!("{}  other_file\n{a}  yt-dlp_test\n", "f".repeat(64)),
    )
    .unwrap();
    std::fs::write(
        dir.join("deno-test.zip.sha256sum"),
        format!("{b}  deno-test.zip\n"),
    )
    .unwrap();
}

fn toolbox(release: &Path, install: &Path) -> Toolbox {
    Toolbox::new(install)
        .with_platform(PLATFORM)
        .with_source(Source::Directory(release.to_path_buf()))
}

#[test]
#[cfg(unix)]
fn installs_both_tools_and_they_run() {
    let release = tempfile::tempdir().unwrap();
    let home = tempfile::tempdir().unwrap();
    publish(release.path(), "2026.01.01", "deno 2.0.0", false);
    let tools = toolbox(release.path(), home.path());

    assert!(tools.installed(Tool::YtDlp).is_none());
    let mut steps = Vec::new();
    let installed = tools
        .install_missing(&mut |p| steps.push((p.tool, p.step)))
        .unwrap();
    assert_eq!(installed, vec![Tool::YtDlp, Tool::Deno]);

    assert_eq!(
        tools.installed(Tool::YtDlp).unwrap().version.as_deref(),
        Some("2026.01.01")
    );
    assert_eq!(
        tools.installed(Tool::Deno).unwrap().version.as_deref(),
        Some("deno 2.0.0")
    );
    assert!(steps.contains(&(Tool::Deno, Step::Verifying)));
    assert_eq!(steps.last(), Some(&(Tool::Deno, Step::Done)));
    // No scratch files are left behind.
    assert!(!home.path().join(".download").exists());

    // A second call has nothing to do.
    assert!(tools.install_missing(&mut |_| {}).unwrap().is_empty());
}

#[test]
#[cfg(unix)]
fn a_wrong_checksum_installs_nothing() {
    let release = tempfile::tempdir().unwrap();
    let home = tempfile::tempdir().unwrap();
    publish(release.path(), "1", "deno 1", true);
    let tools = toolbox(release.path(), home.path());

    let err = tools.install(Tool::YtDlp, &mut |_| {}).unwrap_err();
    assert!(matches!(err, ToolError::Checksum(_)), "{err}");
    assert!(!tools.path(Tool::YtDlp).exists());
    assert!(!home.path().join(".download").exists());
}

#[test]
#[cfg(unix)]
fn a_tampered_download_does_not_replace_a_working_tool() {
    let release = tempfile::tempdir().unwrap();
    let home = tempfile::tempdir().unwrap();
    publish(release.path(), "1.0", "deno 1", false);
    let tools = toolbox(release.path(), home.path());
    tools.install_missing(&mut |_| {}).unwrap();

    // The file changes after its checksum was published.
    std::fs::write(release.path().join("yt-dlp_test"), script("evil")).unwrap();
    assert!(tools.install(Tool::YtDlp, &mut |_| {}).is_err());
    assert_eq!(
        tools.installed(Tool::YtDlp).unwrap().version.as_deref(),
        Some("1.0")
    );
}

#[test]
#[cfg(unix)]
fn a_download_that_does_not_run_is_refused() {
    let release = tempfile::tempdir().unwrap();
    let home = tempfile::tempdir().unwrap();
    publish(release.path(), "1", "deno 1", false);
    // Right checksum, but not a program.
    let junk = b"not a program";
    std::fs::write(release.path().join("yt-dlp_test"), junk).unwrap();
    std::fs::write(
        release.path().join("SHA2-256SUMS"),
        format!("{}  yt-dlp_test\n", sha(junk)),
    )
    .unwrap();
    let tools = toolbox(release.path(), home.path());
    let err = tools.install(Tool::YtDlp, &mut |_| {}).unwrap_err();
    assert!(err.to_string().contains("does not run"), "{err}");
    assert!(!tools.path(Tool::YtDlp).exists());
}

#[test]
#[cfg(unix)]
fn updates_only_what_has_a_newer_release() {
    let release = tempfile::tempdir().unwrap();
    let home = tempfile::tempdir().unwrap();
    publish(release.path(), "1.0", "deno 1", false);
    let tools = toolbox(release.path(), home.path());
    tools.install_missing(&mut |_| {}).unwrap();
    assert!(!tools.is_outdated(Tool::YtDlp).unwrap());
    assert!(tools.update(&mut |_| {}).unwrap().is_empty());

    // yt-dlp ships a new version; deno does not.
    publish(release.path(), "2.0", "deno 1", false);
    assert!(tools.is_outdated(Tool::YtDlp).unwrap());
    assert!(!tools.is_outdated(Tool::Deno).unwrap());
    assert_eq!(tools.update(&mut |_| {}).unwrap(), vec![Tool::YtDlp]);
    assert_eq!(
        tools.installed(Tool::YtDlp).unwrap().version.as_deref(),
        Some("2.0")
    );
}

#[test]
#[cfg(unix)]
fn a_zip_without_the_program_is_rejected() {
    let release = tempfile::tempdir().unwrap();
    let home = tempfile::tempdir().unwrap();
    publish(release.path(), "1", "deno 1", false);
    let wrong = zip_with("readme.txt", b"hello");
    std::fs::write(release.path().join("deno-test.zip"), &wrong).unwrap();
    std::fs::write(
        release.path().join("deno-test.zip.sha256sum"),
        format!("{}  deno-test.zip\n", sha(&wrong)),
    )
    .unwrap();
    let err = toolbox(release.path(), home.path())
        .install(Tool::Deno, &mut |_| {})
        .unwrap_err();
    assert!(matches!(err, ToolError::Archive(_)), "{err}");
}
