//! Core Audio Format (CAF) writer and reader for Opus.
//!
//! CAF is the container in which Apple's audio stack plays Opus natively.
//! Packets are copied byte for byte; nothing is re-encoded.

use crate::opus::{packet_frames, OpusStream, OPUS_RATE};
use crate::MediaError;
use std::io::Write;

fn malformed(what: &str) -> MediaError {
    MediaError::Malformed(what.to_string())
}

/// Big-endian base-128 integer with a continuation bit, as used in the
/// packet table.
fn push_varint(out: &mut Vec<u8>, value: u64) {
    let mut started = false;
    for shift in (0..10).rev() {
        let group = ((value >> (shift * 7)) & 0x7F) as u8;
        if group != 0 || started || shift == 0 {
            started = true;
            out.push(if shift == 0 { group } else { group | 0x80 });
        }
    }
}

fn read_varint(data: &[u8], pos: &mut usize) -> Result<u64, MediaError> {
    let mut value = 0u64;
    for _ in 0..10 {
        let b = *data
            .get(*pos)
            .ok_or_else(|| malformed("packet table ends early"))?;
        *pos += 1;
        value = (value << 7) | (b & 0x7F) as u64;
        if b & 0x80 == 0 {
            return Ok(value);
        }
    }
    Err(malformed("packet table entry too long"))
}

fn chunk(out: &mut impl Write, kind: &[u8; 4], body: &[u8]) -> std::io::Result<()> {
    out.write_all(kind)?;
    out.write_all(&(body.len() as i64).to_be_bytes())?;
    out.write_all(body)
}

/// Write `stream` as a CAF file.
pub fn write_caf_opus(stream: &OpusStream, out: &mut impl Write) -> Result<(), MediaError> {
    if stream.packets.is_empty() {
        return Err(MediaError::NoAudio);
    }
    let frames: Vec<u32> = stream
        .packets
        .iter()
        .map(|p| packet_frames(p))
        .collect::<Result<_, _>>()?;
    let (valid, priming, remainder) = stream.frame_layout()?;
    // When every packet has the same length the description says so and
    // the table lists sizes only; otherwise each entry carries both.
    let constant = frames.iter().all(|f| *f == frames[0]);
    let frames_per_packet = if constant { frames[0] } else { 0 };

    out.write_all(b"caff")?;
    out.write_all(&1u16.to_be_bytes())?; // file version
    out.write_all(&0u16.to_be_bytes())?; // file flags

    let mut desc = Vec::with_capacity(32);
    desc.extend((OPUS_RATE as f64).to_be_bytes());
    desc.extend(b"opus");
    desc.extend(0u32.to_be_bytes()); // format flags
    desc.extend(0u32.to_be_bytes()); // bytes per packet: variable
    desc.extend(frames_per_packet.to_be_bytes());
    desc.extend((stream.channels as u32).to_be_bytes());
    desc.extend(0u32.to_be_bytes()); // bits per channel: compressed
    chunk(out, b"desc", &desc)?;

    // Channel layout tag: mono (100 << 16 | 1) or stereo (101 << 16 | 2).
    let layout_tag: u32 = if stream.channels == 1 {
        (100 << 16) | 1
    } else {
        (101 << 16) | 2
    };
    let mut chan = Vec::with_capacity(12);
    chan.extend(layout_tag.to_be_bytes());
    chan.extend(0u32.to_be_bytes()); // channel bitmap
    chan.extend(0u32.to_be_bytes()); // number of channel descriptions
    chunk(out, b"chan", &chan)?;

    let mut pakt = Vec::with_capacity(24 + stream.packets.len() * 3);
    pakt.extend((stream.packets.len() as i64).to_be_bytes());
    pakt.extend((valid as i64).to_be_bytes());
    pakt.extend((priming as i32).to_be_bytes());
    pakt.extend((remainder as i32).to_be_bytes());
    for (packet, frames) in stream.packets.iter().zip(&frames) {
        push_varint(&mut pakt, packet.len() as u64);
        if !constant {
            push_varint(&mut pakt, *frames as u64);
        }
    }
    chunk(out, b"pakt", &pakt)?;

    let data_len: usize = 4 + stream.packets.iter().map(Vec::len).sum::<usize>();
    out.write_all(b"data")?;
    out.write_all(&(data_len as i64).to_be_bytes())?;
    out.write_all(&0u32.to_be_bytes())?; // edit count
    for packet in &stream.packets {
        out.write_all(packet)?;
    }
    Ok(())
}

/// What a CAF file says about its Opus audio. Used to check our own output
/// and to read duration from files already in the library.
#[derive(Debug, Clone, PartialEq)]
pub struct CafOpus {
    pub sample_rate: f64,
    pub channels: u32,
    pub frames_per_packet: u32,
    pub valid_frames: i64,
    pub priming_frames: i32,
    pub remainder_frames: i32,
    pub packets: Vec<Vec<u8>>,
}

impl CafOpus {
    pub fn duration_ms(&self) -> i64 {
        (self.valid_frames as f64 * 1000.0 / self.sample_rate).round() as i64
    }
}

fn be_u32(b: &[u8]) -> u32 {
    u32::from_be_bytes([b[0], b[1], b[2], b[3]])
}

fn be_i64(b: &[u8]) -> i64 {
    i64::from_be_bytes([b[0], b[1], b[2], b[3], b[4], b[5], b[6], b[7]])
}

pub fn read_caf_opus(data: &[u8]) -> Result<CafOpus, MediaError> {
    if data.len() < 8 || &data[..4] != b"caff" {
        return Err(MediaError::NotThisFormat);
    }
    let mut pos = 8;
    let (mut desc, mut pakt, mut audio) = (None, None, None);
    while pos + 12 <= data.len() {
        let kind = &data[pos..pos + 4];
        let size = be_i64(&data[pos + 4..pos + 12]);
        pos += 12;
        // A size of -1 is allowed for a trailing data chunk: "to the end".
        let end = if size < 0 {
            data.len()
        } else {
            pos.saturating_add(size as usize)
        };
        if end > data.len() {
            return Err(malformed("chunk runs past the end of the file"));
        }
        let body = &data[pos..end];
        match kind {
            b"desc" => desc = Some(body),
            b"pakt" => pakt = Some(body),
            b"data" => audio = Some(body),
            _ => {}
        }
        pos = end;
    }
    let desc = desc
        .filter(|d| d.len() >= 32)
        .ok_or_else(|| malformed("missing audio description"))?;
    if &desc[8..12] != b"opus" {
        return Err(MediaError::Unsupported("CAF file that is not Opus".into()));
    }
    let frames_per_packet = be_u32(&desc[20..24]);
    let pakt = pakt
        .filter(|p| p.len() >= 24)
        .ok_or_else(|| malformed("missing packet table"))?;
    let audio = audio
        .filter(|a| a.len() >= 4)
        .ok_or_else(|| malformed("missing audio data"))?;

    let count = be_i64(&pakt[0..8]);
    let mut table = 24;
    let mut offset = 4usize; // skip the edit count
    let mut packets = Vec::with_capacity(count.clamp(0, 1 << 20) as usize);
    for _ in 0..count {
        let size = read_varint(pakt, &mut table)? as usize;
        if frames_per_packet == 0 {
            read_varint(pakt, &mut table)?;
        }
        let end = offset.checked_add(size).filter(|e| *e <= audio.len());
        let end = end.ok_or_else(|| malformed("packet table does not match the audio data"))?;
        packets.push(audio[offset..end].to_vec());
        offset = end;
    }
    Ok(CafOpus {
        sample_rate: f64::from_be_bytes(desc[0..8].try_into().unwrap()),
        channels: be_u32(&desc[24..28]),
        frames_per_packet,
        valid_frames: be_i64(&pakt[8..16]),
        priming_frames: be_u32(&pakt[16..20]) as i32,
        remainder_frames: be_u32(&pakt[20..24]) as i32,
        packets,
    })
}

// ---- tags inside a CAF file -------------------------------------------------

/// The names and numbers Cadence keeps in a CAF file's `info` chunk, so a
/// song backed up on its own still knows what it is.
#[derive(Debug, Clone, Default, PartialEq)]
pub struct CafTags {
    pub title: Option<String>,
    pub artist: Option<String>,
    pub album: Option<String>,
    pub year: Option<i32>,
    pub track_no: Option<i32>,
}

type ChunkMap = Vec<([u8; 4], std::ops::Range<usize>)>;

/// Where each chunk's body is, and whether the chunks end exactly at the
/// end of the file with no "to the end" size.
fn chunk_map(data: &[u8]) -> Option<(ChunkMap, bool)> {
    if data.len() < 8 || &data[..4] != b"caff" {
        return None;
    }
    let mut pos = 8;
    let mut found = Vec::new();
    let mut tidy = true;
    while pos + 12 <= data.len() {
        let kind: [u8; 4] = data[pos..pos + 4].try_into().ok()?;
        let size = be_i64(&data[pos + 4..pos + 12]);
        pos += 12;
        let end = if size < 0 {
            tidy = false;
            data.len()
        } else {
            pos.checked_add(size as usize)?
        };
        if end > data.len() {
            return None;
        }
        found.push((kind, pos..end));
        pos = end;
    }
    Some((found, tidy && pos == data.len()))
}

fn info_entries(tags: &CafTags) -> Vec<(&'static str, String)> {
    let mut entries = Vec::new();
    let mut put = |key: &'static str, value: Option<String>| {
        if let Some(v) = value.filter(|v| !v.is_empty() && !v.contains('\0')) {
            entries.push((key, v));
        }
    };
    put("title", tags.title.clone());
    put("artist", tags.artist.clone());
    put("album", tags.album.clone());
    put("year", tags.year.map(|y| y.to_string()));
    put("track number", tags.track_no.map(|n| n.to_string()));
    entries
}

/// The bytes to add to the end of a CAF file so that it carries `tags`, or
/// `None` when there is nothing to add: it is not a CAF file Cadence wrote,
/// it already has an `info` chunk, or `tags` is empty. The audio itself is
/// never touched.
pub fn caf_info_tail(data: &[u8], tags: &CafTags) -> Option<Vec<u8>> {
    let (chunks, tidy) = chunk_map(data)?;
    let entries = info_entries(tags);
    if !tidy || entries.is_empty() || chunks.iter().any(|(kind, _)| kind == b"info") {
        return None;
    }
    let mut body = Vec::new();
    body.extend((entries.len() as u32).to_be_bytes());
    for (key, value) in &entries {
        body.extend(key.as_bytes());
        body.push(0);
        body.extend(value.as_bytes());
        body.push(0);
    }
    let mut out = Vec::with_capacity(12 + body.len());
    chunk(&mut out, b"info", &body).ok()?;
    Some(out)
}

/// The tags in a CAF file's `info` chunk (empty when there are none).
pub fn read_caf_tags(data: &[u8]) -> CafTags {
    let mut tags = CafTags::default();
    let Some((chunks, _)) = chunk_map(data) else {
        return tags;
    };
    let Some((_, range)) = chunks.iter().find(|(kind, _)| kind == b"info") else {
        return tags;
    };
    let body = &data[range.clone()];
    if body.len() < 4 {
        return tags;
    }
    let count = be_u32(body) as usize;
    let mut strings = body[4..].split(|b| *b == 0);
    for _ in 0..count.min(64) {
        let (Some(key), Some(value)) = (strings.next(), strings.next()) else {
            break;
        };
        let (Ok(key), Ok(value)) = (std::str::from_utf8(key), std::str::from_utf8(value)) else {
            continue;
        };
        let value = value.trim();
        if value.is_empty() {
            continue;
        }
        match key {
            "title" => tags.title = Some(value.to_string()),
            "artist" => tags.artist = Some(value.to_string()),
            "album" => tags.album = Some(value.to_string()),
            "year" => tags.year = value.parse().ok(),
            "track number" => tags.track_no = value.parse().ok(),
            _ => {}
        }
    }
    tags
}

#[cfg(test)]
mod tests {
    use super::*;

    fn stream(packets: Vec<Vec<u8>>) -> OpusStream {
        OpusStream {
            channels: 2,
            pre_skip: 312,
            input_sample_rate: 48_000,
            output_gain_db: 0.0,
            end_padding: None,
            duration_frames: None,
            packets,
        }
    }

    #[test]
    fn tags_are_added_after_the_audio_and_read_back() {
        let packets: Vec<Vec<u8>> = (0..20u8).map(|n| vec![0xF8; 80 + n as usize]).collect();
        let mut file = Vec::new();
        write_caf_opus(&stream(packets.clone()), &mut file).unwrap();
        let tags = CafTags {
            title: Some("Paper Lanterns".into()),
            artist: Some("Mira Solène".into()),
            album: Some("Harbour Lights".into()),
            year: Some(2023),
            track_no: Some(4),
        };
        let tail = caf_info_tail(&file, &tags).expect("a CAF file takes tags");
        let tagged = [file.clone(), tail].concat();

        // The audio is exactly as it was, and the file is still a good CAF.
        assert_eq!(&tagged[..file.len()], &file[..]);
        assert_eq!(read_caf_opus(&tagged).unwrap().packets, packets);
        assert_eq!(read_caf_tags(&tagged), tags);
        // Tags are only added once.
        assert_eq!(caf_info_tail(&tagged, &tags), None);
        assert_eq!(read_caf_tags(&file), CafTags::default());
        assert_eq!(caf_info_tail(&file, &CafTags::default()), None);
        assert_eq!(caf_info_tail(b"RIFF....", &tags), None);
    }

    #[test]
    fn a_file_that_runs_to_the_end_is_left_alone() {
        let mut file = Vec::new();
        write_caf_opus(&stream(vec![vec![0xF8; 90]; 5]), &mut file).unwrap();
        // Make the data chunk's size "to the end of the file".
        let at = file.windows(4).rposition(|w| w == b"data").unwrap() + 4;
        file[at..at + 8].copy_from_slice(&(-1i64).to_be_bytes());
        let tags = CafTags {
            title: Some("x".into()),
            ..CafTags::default()
        };
        assert_eq!(caf_info_tail(&file, &tags), None);
    }

    #[test]
    fn varints_round_trip() {
        for value in [
            0u64,
            1,
            127,
            128,
            300,
            16_383,
            16_384,
            2_097_151,
            u32::MAX as u64,
            u64::MAX,
        ] {
            let mut buf = Vec::new();
            push_varint(&mut buf, value);
            let mut pos = 0;
            assert_eq!(read_varint(&buf, &mut pos).unwrap(), value);
            assert_eq!(pos, buf.len());
        }
        let mut buf = Vec::new();
        push_varint(&mut buf, 587);
        assert_eq!(buf, [0x84, 0x4B], "matches the reference encoding");
        assert!(read_varint(&[0x80], &mut 0).is_err());
    }

    #[test]
    fn constant_packet_length_layout() {
        let packets: Vec<Vec<u8>> = (0..50u8)
            .map(|n| vec![0xF8; 100 + n as usize * 3])
            .collect();
        let mut out = Vec::new();
        write_caf_opus(&stream(packets.clone()), &mut out).unwrap();

        // Fixed header and description, byte for byte.
        assert_eq!(&out[..8], b"caff\x00\x01\x00\x00");
        assert_eq!(&out[8..20], b"desc\x00\x00\x00\x00\x00\x00\x00\x20");
        assert_eq!(&out[20..28], 48_000f64.to_be_bytes());
        assert_eq!(&out[28..32], b"opus");
        assert_eq!(
            &out[36..44],
            [0, 0, 0, 0, 0, 0, 0x03, 0xC0],
            "0 bytes/packet, 960 frames/packet"
        );
        assert_eq!(&out[44..52], [0, 0, 0, 2, 0, 0, 0, 0], "2 channels, 0 bits");
        assert_eq!(&out[52..56], b"chan");
        assert_eq!(&out[64..68], [0x00, 0x65, 0x00, 0x02], "stereo layout tag");

        let caf = read_caf_opus(&out).unwrap();
        assert_eq!(caf.packets, packets);
        assert_eq!(caf.frames_per_packet, 960);
        assert_eq!(caf.channels, 2);
        assert_eq!(caf.priming_frames, 312);
        assert_eq!(caf.remainder_frames, 0);
        assert_eq!(caf.valid_frames, 50 * 960 - 312);
        assert_eq!(caf.duration_ms(), 994);
    }

    #[test]
    fn mixed_packet_lengths_carry_per_packet_frames() {
        let packets = vec![vec![0xF8, 1], vec![0xF0, 2, 3], vec![0xF8, 4]]; // 20 ms, 10 ms, 20 ms
        let mut s = stream(packets.clone());
        s.channels = 1;
        s.end_padding = Some(100);
        let mut out = Vec::new();
        write_caf_opus(&s, &mut out).unwrap();
        let caf = read_caf_opus(&out).unwrap();
        assert_eq!(caf.frames_per_packet, 0);
        assert_eq!(caf.channels, 1);
        assert_eq!(caf.packets, packets);
        assert_eq!(
            (caf.valid_frames, caf.priming_frames, caf.remainder_frames),
            (2400 - 312 - 100, 312, 100)
        );
        assert_eq!(&out[64..68], [0x00, 0x64, 0x00, 0x01], "mono layout tag");
    }

    #[test]
    fn rejects_bad_input() {
        assert_eq!(
            write_caf_opus(&stream(vec![]), &mut Vec::new()).unwrap_err(),
            MediaError::NoAudio
        );
        assert_eq!(
            read_caf_opus(b"RIFF....").unwrap_err(),
            MediaError::NotThisFormat
        );

        let mut out = Vec::new();
        write_caf_opus(&stream(vec![vec![0xF8; 40]; 4]), &mut out).unwrap();
        let cut = &out[..out.len() - 10];
        assert!(matches!(read_caf_opus(cut), Err(MediaError::Malformed(_))));
    }
}
