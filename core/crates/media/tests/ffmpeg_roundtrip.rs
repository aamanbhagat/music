//! Checks the repackager against real files using ffmpeg as an independent
//! reference: encode Opus into WebM, repackage it, then confirm that ffmpeg
//! sees the very same packets in our CAF file and decodes it to audio.
//!
//! Skipped when ffmpeg is not installed, unless `CADENCE_REQUIRE_FFMPEG=1`
//! is set (as it is in CI), in which case a missing ffmpeg is a failure.

use cadence_media::{read_caf_opus, read_ogg_opus, read_webm_opus, remux_to_caf};
use std::path::Path;
use std::process::Command;

fn have_ffmpeg() -> bool {
    let found = Command::new("ffmpeg")
        .arg("-version")
        .output()
        .map(|o| o.status.success())
        .unwrap_or(false)
        && Command::new("ffprobe")
            .arg("-version")
            .output()
            .map(|o| o.status.success())
            .unwrap_or(false);
    if !found && std::env::var_os("CADENCE_REQUIRE_FFMPEG").is_some() {
        panic!("ffmpeg/ffprobe are required for this test but were not found");
    }
    found
}

fn run(program: &str, args: &[&str]) -> String {
    let out = Command::new(program)
        .args(args)
        .output()
        .expect("failed to start");
    assert!(
        out.status.success(),
        "{program} {args:?} failed: {}",
        String::from_utf8_lossy(&out.stderr)
    );
    String::from_utf8_lossy(&out.stdout).into_owned()
}

/// Size and content hash of every audio packet, as ffprobe reads them.
fn packet_fingerprints(file: &Path) -> Vec<String> {
    run(
        "ffprobe",
        &[
            "-v",
            "error",
            "-select_streams",
            "a:0",
            "-show_packets",
            "-show_data_hash",
            "md5",
            "-show_entries",
            "packet=size,data_hash",
            "-of",
            "csv=p=0",
            file.to_str().unwrap(),
        ],
    )
    .lines()
    .map(str::trim)
    .filter(|l| !l.is_empty())
    // Keep "size,hash"; ffprobe may append side-data fields we don't compare.
    .map(|l| l.split(',').take(2).collect::<Vec<_>>().join(","))
    .collect()
}

fn encode(dir: &Path, name: &str, extra: &[&str]) -> std::path::PathBuf {
    let path = dir.join(name);
    let mut args = vec![
        "-v",
        "error",
        "-y",
        "-f",
        "lavfi",
        "-i",
        "sine=frequency=440:duration=5:sample_rate=48000,tremolo=f=3:d=0.7",
    ];
    args.extend(extra);
    args.extend(["-c:a", "libopus", path.to_str().unwrap()]);
    run("ffmpeg", &args);
    path
}

fn check(dir: &Path, name: &str, ext: &str, extra: &[&str], channels: u8, frames_per_packet: u32) {
    let webm = encode(dir, &format!("{name}.{ext}"), extra);
    let caf = dir.join(format!("{name}.{ext}.caf"));
    let info = remux_to_caf(&webm, &caf).unwrap();
    assert_eq!(info.channels, channels);

    // 1. ffmpeg, reading our CAF, finds byte-identical packets.
    let original = packet_fingerprints(&webm);
    let repackaged = packet_fingerprints(&caf);
    assert!(
        original.len() > 50,
        "expected a few seconds of packets, got {}",
        original.len()
    );
    assert_eq!(original.len(), repackaged.len(), "packet count changed");
    if let Some(i) = (0..original.len()).find(|i| original[*i] != repackaged[*i]) {
        panic!(
            "packet {i} differs after repackaging: {} vs {}",
            original[i], repackaged[i]
        );
    }
    assert_eq!(info.packet_count, original.len());

    // 2. Timing: 5 s of audio, exact to the frame after trimming.
    let parsed = read_caf_opus(&std::fs::read(&caf).unwrap()).unwrap();
    assert_eq!(parsed.frames_per_packet, frames_per_packet);
    assert_eq!(parsed.priming_frames, 312, "libopus pre-skip");
    assert_eq!(parsed.valid_frames, 240_000, "exactly 5 s at 48 kHz");
    assert_eq!(info.duration_ms, 5000);
    let bytes = std::fs::read(&webm).unwrap();
    let source = if ext == "webm" {
        read_webm_opus(&bytes).unwrap()
    } else {
        read_ogg_opus(&bytes).unwrap()
    };
    assert_eq!(
        source.total_frames().unwrap() as i64,
        parsed.valid_frames + 312 + parsed.remainder_frames as i64
    );

    // 3. ffmpeg decodes our file to the expected amount of PCM.
    let pcm = dir.join(format!("{name}.{ext}.pcm"));
    run(
        "ffmpeg",
        &[
            "-v",
            "error",
            "-y",
            "-i",
            caf.to_str().unwrap(),
            "-f",
            "s16le",
            pcm.to_str().unwrap(),
        ],
    );
    let decoded_frames = std::fs::metadata(&pcm).unwrap().len() / (2 * channels as u64);
    let all_frames = source.total_frames().unwrap();
    assert!(
        decoded_frames >= 240_000 && decoded_frames <= all_frames,
        "decoded {decoded_frames} frames, expected between 240000 and {all_frames}"
    );
    let samples: Vec<i16> = std::fs::read(&pcm)
        .unwrap()
        .as_chunks::<2>()
        .0
        .iter()
        .map(|c| i16::from_le_bytes(*c))
        .collect();
    let peak = samples.iter().map(|s| s.unsigned_abs()).max().unwrap();
    assert!(peak > 2000, "decoded audio is silent (peak {peak})");
}

#[test]
fn repackaged_files_match_ffmpeg_packet_for_packet() {
    if !have_ffmpeg() {
        eprintln!("skipping: ffmpeg not installed");
        return;
    }
    let dir = tempfile::tempdir().unwrap();
    // Stereo at the usual 20 ms packet length.
    check(
        dir.path(),
        "stereo",
        "webm",
        &["-ac", "2", "-b:a", "128k"],
        2,
        960,
    );
    // Mono with 60 ms packets: a different constant length.
    check(
        dir.path(),
        "mono60",
        "webm",
        &["-ac", "1", "-b:a", "48k", "-frame_duration", "60"],
        1,
        2880,
    );
    // Short 10 ms packets.
    check(
        dir.path(),
        "short",
        "webm",
        &["-ac", "2", "-b:a", "96k", "-frame_duration", "10"],
        2,
        480,
    );
}

/// Opus files people already have (`.opus`) are an Ogg container; they
/// repackage into the same CAF, packet for packet.
#[test]
fn ogg_opus_files_match_ffmpeg_packet_for_packet() {
    if !have_ffmpeg() {
        eprintln!("skipping: ffmpeg not installed");
        return;
    }
    let dir = tempfile::tempdir().unwrap();
    check(
        dir.path(),
        "stereo",
        "opus",
        &["-ac", "2", "-b:a", "128k"],
        2,
        960,
    );
    check(
        dir.path(),
        "mono60",
        "opus",
        &["-ac", "1", "-b:a", "48k", "-frame_duration", "60"],
        1,
        2880,
    );
}
