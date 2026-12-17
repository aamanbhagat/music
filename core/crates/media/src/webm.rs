//! Minimal WebM (Matroska) reader: just enough to lift an Opus audio track
//! out of the files YouTube serves.

use crate::opus::{parse_opus_head, OpusStream, OPUS_RATE};
use crate::MediaError;

// Element IDs, including their length-marker bits.
const EBML: u32 = 0x1A45_DFA3;
const SEGMENT: u32 = 0x1853_8067;
const INFO: u32 = 0x1549_A966;
const TIMECODE_SCALE: u32 = 0x2A_D7B1;
const DURATION: u32 = 0x4489;
const TRACKS: u32 = 0x1654_AE6B;
const TRACK_ENTRY: u32 = 0xAE;
const TRACK_NUMBER: u32 = 0xD7;
const TRACK_TYPE: u32 = 0x83;
const CODEC_ID: u32 = 0x86;
const CODEC_PRIVATE: u32 = 0x63A2;
const CODEC_DELAY: u32 = 0x56AA;
const CLUSTER: u32 = 0x1F43_B675;
const SIMPLE_BLOCK: u32 = 0xA3;
const BLOCK_GROUP: u32 = 0xA0;
const BLOCK: u32 = 0xA1;
const DISCARD_PADDING: u32 = 0x75A2;

const TRACK_TYPE_AUDIO: u64 = 2;

fn malformed(what: &str) -> MediaError {
    MediaError::Malformed(what.to_string())
}

struct Cursor<'a> {
    data: &'a [u8],
    pos: usize,
}

struct Element<'a> {
    id: u32,
    /// `None` when the element was written with an unknown size.
    body: Option<&'a [u8]>,
}

/// An element's id and declared size, before its body is consumed.
struct Header {
    id: u32,
    /// `None` when the element was written with an unknown size.
    size: Option<u64>,
}

impl<'a> Cursor<'a> {
    fn new(data: &'a [u8]) -> Self {
        Cursor { data, pos: 0 }
    }

    fn at_end(&self) -> bool {
        self.pos >= self.data.len()
    }

    fn byte(&mut self) -> Result<u8, MediaError> {
        let b = *self
            .data
            .get(self.pos)
            .ok_or_else(|| malformed("file ends mid-element"))?;
        self.pos += 1;
        Ok(b)
    }

    /// Element ID: 1–4 bytes, marker bits kept.
    fn id(&mut self) -> Result<u32, MediaError> {
        let first = self.byte()?;
        let len = first.leading_zeros() as usize + 1;
        if len > 4 {
            return Err(malformed("invalid element id"));
        }
        let mut id = first as u32;
        for _ in 1..len {
            id = (id << 8) | self.byte()? as u32;
        }
        Ok(id)
    }

    /// Variable-length integer with the marker bit removed. `None` means
    /// the reserved "unknown" value (all value bits set).
    fn vint(&mut self) -> Result<Option<u64>, MediaError> {
        let first = self.byte()?;
        let len = first.leading_zeros() as usize + 1;
        if len > 8 {
            return Err(malformed("invalid element size"));
        }
        let mut value = (first as u64) & (0xFF >> len);
        for _ in 1..len {
            value = (value << 8) | self.byte()? as u64;
        }
        let all_ones = (1u64 << (7 * len)) - 1;
        Ok((value != all_ones).then_some(value))
    }

    fn header(&mut self) -> Result<Header, MediaError> {
        Ok(Header {
            id: self.id()?,
            size: self.vint()?,
        })
    }

    /// Consume the body announced by `header`.
    fn body(&mut self, header: &Header) -> Result<Element<'a>, MediaError> {
        let body = match header.size {
            None => None,
            Some(size) => {
                let size = usize::try_from(size).map_err(|_| malformed("element too large"))?;
                let end = self.pos.checked_add(size).filter(|e| *e <= self.data.len());
                let end = end.ok_or_else(|| malformed("element runs past the end of the file"))?;
                let body = &self.data[self.pos..end];
                self.pos = end;
                Some(body)
            }
        };
        Ok(Element {
            id: header.id,
            body,
        })
    }

    fn element(&mut self) -> Result<Element<'a>, MediaError> {
        let header = self.header()?;
        self.body(&header)
    }
}

fn uint(body: &[u8]) -> Result<u64, MediaError> {
    if body.len() > 8 {
        return Err(malformed("integer wider than 8 bytes"));
    }
    Ok(body.iter().fold(0u64, |v, b| (v << 8) | *b as u64))
}

fn sint(body: &[u8]) -> Result<i64, MediaError> {
    if body.is_empty() {
        return Ok(0);
    }
    let unsigned = uint(body)?;
    let shift = 64 - 8 * body.len() as u32;
    Ok(((unsigned << shift) as i64) >> shift)
}

fn float(body: &[u8]) -> Result<f64, MediaError> {
    match body.len() {
        0 => Ok(0.0),
        4 => Ok(f32::from_be_bytes(body.try_into().unwrap()) as f64),
        8 => Ok(f64::from_be_bytes(body.try_into().unwrap())),
        _ => Err(malformed("float with unexpected width")),
    }
}

/// A sized element that must not have unknown length.
fn sized<'a>(e: &Element<'a>) -> Result<&'a [u8], MediaError> {
    e.body
        .ok_or_else(|| malformed("unexpected unknown-size element"))
}

struct AudioTrack {
    number: u64,
    codec_private: Vec<u8>,
    codec_delay_ns: Option<u64>,
}

fn parse_track_entry(body: &[u8]) -> Result<Option<AudioTrack>, MediaError> {
    let mut cur = Cursor::new(body);
    let (mut number, mut kind, mut codec) = (None, None, None);
    let (mut private, mut delay) = (None, None);
    while !cur.at_end() {
        let e = cur.element()?;
        let b = sized(&e)?;
        match e.id {
            TRACK_NUMBER => number = Some(uint(b)?),
            TRACK_TYPE => kind = Some(uint(b)?),
            CODEC_ID => codec = Some(b),
            CODEC_PRIVATE => private = Some(b.to_vec()),
            CODEC_DELAY => delay = Some(uint(b)?),
            _ => {}
        }
    }
    if kind != Some(TRACK_TYPE_AUDIO) || codec != Some(b"A_OPUS".as_slice()) {
        return Ok(None);
    }
    Ok(Some(AudioTrack {
        number: number.ok_or_else(|| malformed("audio track without a number"))?,
        codec_private: private.ok_or_else(|| malformed("Opus track without codec data"))?,
        codec_delay_ns: delay,
    }))
}

/// Extract the payload of a block if it belongs to `track`.
fn block_payload(body: &[u8], track: u64) -> Result<Option<&[u8]>, MediaError> {
    let mut cur = Cursor::new(body);
    let number = cur
        .vint()?
        .ok_or_else(|| malformed("block without a track number"))?;
    cur.pos += 2; // relative timecode
    let flags = cur.byte()?;
    if number != track {
        return Ok(None);
    }
    if flags & 0x06 != 0 {
        return Err(MediaError::Unsupported("laced audio blocks".into()));
    }
    Ok(Some(&body[cur.pos.min(body.len())..]))
}

/// Read the Opus track of a WebM file held in memory.
pub fn read_webm_opus(data: &[u8]) -> Result<OpusStream, MediaError> {
    if data.len() < 4 || data[..4] != EBML.to_be_bytes() {
        return Err(MediaError::NotThisFormat);
    }
    let mut cur = Cursor::new(data);
    cur.element()?; // the EBML header itself holds nothing we need

    let mut timecode_scale_ns = 1_000_000u64;
    let mut duration_ticks: Option<f64> = None;
    let mut track: Option<AudioTrack> = None;
    let mut packets: Vec<Vec<u8>> = Vec::new();
    let mut end_padding_ns: Option<i64> = None;

    while !cur.at_end() {
        // Segments and clusters are walked straight into without looking
        // at their declared size: their children have IDs that cannot be
        // confused with anything at this level. That makes unknown-size
        // containers, and files cut short mid-download, a non-issue.
        let step = cur.header().and_then(|header| match header.id {
            SEGMENT | CLUSTER => Ok(None),
            _ => cur.body(&header).map(Some),
        });
        let e = match step {
            Ok(Some(e)) => e,
            Ok(None) => continue,
            // A download cut off mid-block still yields what came before.
            Err(_) if !packets.is_empty() => break,
            Err(err) => return Err(err),
        };
        match e.id {
            INFO => {
                let mut info = Cursor::new(sized(&e)?);
                while !info.at_end() {
                    let child = info.element()?;
                    match child.id {
                        TIMECODE_SCALE => timecode_scale_ns = uint(sized(&child)?)?,
                        DURATION => duration_ticks = Some(float(sized(&child)?)?),
                        _ => {}
                    }
                }
            }
            TRACKS => {
                let mut tracks = Cursor::new(sized(&e)?);
                while !tracks.at_end() {
                    let child = tracks.element()?;
                    if child.id == TRACK_ENTRY && track.is_none() {
                        track = parse_track_entry(sized(&child)?)?;
                    }
                }
            }
            SIMPLE_BLOCK => {
                let Some(t) = &track else {
                    return Err(malformed("audio data before track list"));
                };
                if let Some(payload) = block_payload(sized(&e)?, t.number)? {
                    packets.push(payload.to_vec());
                }
            }
            BLOCK_GROUP => {
                let Some(t) = &track else {
                    return Err(malformed("audio data before track list"));
                };
                let mut group = Cursor::new(sized(&e)?);
                let mut ours = false;
                let mut padding = None;
                while !group.at_end() {
                    let child = group.element()?;
                    match child.id {
                        BLOCK => {
                            if let Some(payload) = block_payload(sized(&child)?, t.number)? {
                                packets.push(payload.to_vec());
                                ours = true;
                            }
                        }
                        DISCARD_PADDING => padding = Some(sint(sized(&child)?)?),
                        _ => {}
                    }
                }
                if ours {
                    if let Some(p) = padding {
                        end_padding_ns = Some(p);
                    }
                }
            }
            _ => {
                if e.body.is_none() {
                    return Err(malformed(
                        "unknown-size element that is not a segment or cluster",
                    ));
                }
            }
        }
    }

    let track = track.ok_or(MediaError::NoAudio)?;
    if packets.is_empty() {
        return Err(MediaError::NoAudio);
    }
    let head = parse_opus_head(&track.codec_private)?;
    let ns_to_frames = |ns: u64| -> u64 { (ns as u128 * OPUS_RATE as u128 / 1_000_000_000) as u64 };
    // The container's delay is authoritative when present; it normally
    // equals the header's pre-skip.
    let pre_skip = match track.codec_delay_ns {
        Some(ns) => ns_to_frames(ns + 500) as u32,
        None => head.pre_skip as u32,
    };
    let duration_frames = duration_ticks
        .filter(|d| *d > 0.0)
        .map(|ticks| (ticks * timecode_scale_ns as f64 * OPUS_RATE as f64 / 1e9).round() as u64);

    Ok(OpusStream {
        channels: head.channels,
        pre_skip,
        input_sample_rate: head.input_sample_rate,
        output_gain_db: head.output_gain_db,
        end_padding: end_padding_ns
            .filter(|p| *p > 0)
            .map(|p| ns_to_frames(p as u64 + 500) as u32),
        duration_frames,
        packets,
    })
}

#[cfg(test)]
pub(crate) mod tests {
    use super::*;
    use crate::opus::test_head;

    fn id_bytes(id: u32) -> Vec<u8> {
        id.to_be_bytes()
            .into_iter()
            .skip_while(|b| *b == 0)
            .collect()
    }

    /// Element with an 8-byte size field (always valid, never "unknown").
    pub(crate) fn el(id: u32, body: &[u8]) -> Vec<u8> {
        let mut out = id_bytes(id);
        out.push(0x01);
        out.extend(&(body.len() as u64).to_be_bytes()[1..]);
        out.extend(body);
        out
    }

    fn unknown_size(id: u32, body: &[u8]) -> Vec<u8> {
        let mut out = id_bytes(id);
        out.push(0xFF);
        out.extend(body);
        out
    }

    fn block(track: u8, payload: &[u8]) -> Vec<u8> {
        let mut b = vec![0x80 | track, 0, 0, 0x80];
        b.extend(payload);
        b
    }

    fn tracks(codec: &[u8], kind: u8) -> Vec<u8> {
        let entry = [
            el(TRACK_NUMBER, &[1]),
            el(TRACK_TYPE, &[kind]),
            el(CODEC_ID, codec),
            el(CODEC_PRIVATE, &test_head(2, 312)),
            el(CODEC_DELAY, &6_500_000u32.to_be_bytes()),
        ]
        .concat();
        el(TRACKS, &el(TRACK_ENTRY, &entry))
    }

    pub(crate) fn packet(n: u8) -> Vec<u8> {
        vec![0xF8, n, n.wrapping_mul(3), 0xAA]
    }

    /// A small but complete file: sized segment, two clusters, last block
    /// in a group carrying end padding.
    pub(crate) fn sample_file() -> Vec<u8> {
        let info = el(
            INFO,
            &[
                el(TIMECODE_SCALE, &1_000_000u32.to_be_bytes()[1..]),
                el(DURATION, &60.0f64.to_be_bytes()),
            ]
            .concat(),
        );
        let cluster1 = el(
            CLUSTER,
            &[
                el(0xE7, &[0]),
                el(SIMPLE_BLOCK, &block(1, &packet(1))),
                el(SIMPLE_BLOCK, &block(1, &packet(2))),
            ]
            .concat(),
        );
        let group = el(
            BLOCK_GROUP,
            &[
                el(BLOCK, &block(1, &packet(4))),
                el(DISCARD_PADDING, &5_000_000u32.to_be_bytes()),
            ]
            .concat(),
        );
        let cluster2 = el(
            CLUSTER,
            &[
                el(0xE7, &[40]),
                el(SIMPLE_BLOCK, &block(2, b"video")),
                el(SIMPLE_BLOCK, &block(1, &packet(3))),
                group,
            ]
            .concat(),
        );
        let segment = el(
            SEGMENT,
            &[
                el(0xEC, &[0; 5]),
                info,
                tracks(b"A_OPUS", 2),
                cluster1,
                cluster2,
            ]
            .concat(),
        );
        [el(EBML, b"\x42\x82\x84webm"), segment].concat()
    }

    #[test]
    fn reads_packets_in_order_and_skips_other_tracks() {
        let s = read_webm_opus(&sample_file()).unwrap();
        assert_eq!(s.packets, [packet(1), packet(2), packet(3), packet(4)]);
        assert_eq!(s.channels, 2);
        assert_eq!(s.pre_skip, 312);
        assert_eq!(s.end_padding, Some(240));
        assert_eq!(s.duration_frames, Some(2880));
        assert_eq!(s.frame_layout().unwrap(), (3288, 312, 240));
    }

    #[test]
    fn handles_unknown_size_segment_and_clusters() {
        let cluster = |n: u8| {
            unknown_size(
                CLUSTER,
                &[el(0xE7, &[n]), el(SIMPLE_BLOCK, &block(1, &packet(n)))].concat(),
            )
        };
        let body = [tracks(b"A_OPUS", 2), cluster(1), cluster(2), cluster(3)].concat();
        let file = [el(EBML, &[]), unknown_size(SEGMENT, &body)].concat();
        let s = read_webm_opus(&file).unwrap();
        assert_eq!(s.packets.len(), 3);
        assert_eq!(s.duration_frames, None);
        assert_eq!(s.end_padding, None);
    }

    #[test]
    fn truncated_download_keeps_complete_packets() {
        let mut file = sample_file();
        file.truncate(file.len() - 3);
        let s = read_webm_opus(&file).unwrap();
        assert_eq!(s.packets.len(), 3, "the cut-off final block is dropped");
    }

    #[test]
    fn rejects_what_it_cannot_handle() {
        assert_eq!(
            read_webm_opus(b"ID3\x04 not webm at all").unwrap_err(),
            MediaError::NotThisFormat
        );
        assert!(read_webm_opus(&[]).is_err());

        let no_audio = [el(EBML, &[]), el(SEGMENT, &tracks(b"V_VP9", 1))].concat();
        assert_eq!(read_webm_opus(&no_audio).unwrap_err(), MediaError::NoAudio);

        let vorbis = [el(EBML, &[]), el(SEGMENT, &tracks(b"A_VORBIS", 2))].concat();
        assert_eq!(read_webm_opus(&vorbis).unwrap_err(), MediaError::NoAudio);

        let mut laced = block(1, &packet(1));
        laced[3] = 0x82;
        let file = [
            el(EBML, &[]),
            el(
                SEGMENT,
                &[tracks(b"A_OPUS", 2), el(CLUSTER, &el(SIMPLE_BLOCK, &laced))].concat(),
            ),
        ]
        .concat();
        assert!(matches!(
            read_webm_opus(&file),
            Err(MediaError::Unsupported(_))
        ));

        let oversized = [
            el(EBML, &[]),
            id_bytes(TRACKS),
            vec![0x01, 0, 0, 0, 0xFF, 0xFF, 0xFF, 0xFF],
        ]
        .concat();
        assert!(matches!(
            read_webm_opus(&oversized),
            Err(MediaError::Malformed(_))
        ));
    }

    #[test]
    fn integer_decoding() {
        assert_eq!(uint(&[0x01, 0x00]).unwrap(), 256);
        assert_eq!(sint(&[0xFF]).unwrap(), -1);
        assert_eq!(sint(&[0xFF, 0x00]).unwrap(), -256);
        assert_eq!(sint(&[0x00, 0x80]).unwrap(), 128);
        assert_eq!(float(&1.5f32.to_be_bytes()).unwrap(), 1.5);
        assert!(uint(&[0; 9]).is_err());
    }
}
