//! Reads the Opus audio out of an Ogg file (`.opus`, or Opus in `.ogg`), so
//! it can be repackaged into CAF exactly like the WebM that YouTube serves.

use crate::opus::{parse_opus_head, OpusStream};
use crate::MediaError;

const MAGIC: &[u8; 4] = b"OggS";
const FIXED_HEADER: usize = 27;

/// Whether `data` begins like an Ogg file.
pub fn looks_like_ogg(data: &[u8]) -> bool {
    data.starts_with(MAGIC)
}

/// The Opus packets of the first logical stream in an Ogg file. Other
/// codecs in Ogg (Vorbis, FLAC, Speex) are reported as unsupported.
pub fn read_ogg_opus(data: &[u8]) -> Result<OpusStream, MediaError> {
    if !looks_like_ogg(data) {
        return Err(MediaError::NotThisFormat);
    }
    let mut at = 0;
    let mut serial: Option<u32> = None;
    let mut partial: Vec<u8> = Vec::new();
    let mut packets: Vec<Vec<u8>> = Vec::new();
    let mut last_granule: Option<u64> = None;

    while at + FIXED_HEADER <= data.len() {
        let page = &data[at..];
        if &page[..4] != MAGIC {
            // Junk after the last page is ignored; junk before audio is not.
            if packets.len() > 1 {
                break;
            }
            return Err(MediaError::Malformed("lost the Ogg page boundary".into()));
        }
        let granule = u64::from_le_bytes(page[6..14].try_into().expect("8 bytes"));
        let page_serial = u32::from_le_bytes(page[14..18].try_into().expect("4 bytes"));
        let segment_count = page[26] as usize;
        let table_end = FIXED_HEADER + segment_count;
        if page.len() < table_end {
            break;
        }
        let body_len: usize = page[FIXED_HEADER..table_end]
            .iter()
            .map(|&s| s as usize)
            .sum();
        if page.len() < table_end + body_len {
            // A file cut off mid-page still yields what came before.
            break;
        }
        match serial {
            None => serial = Some(page_serial),
            // A second stream follows (a chained file): only the first is kept.
            Some(first) if first != page_serial => break,
            _ => {}
        }

        let mut body = &page[table_end..table_end + body_len];
        for &lacing in &page[FIXED_HEADER..table_end] {
            let (piece, rest) = body.split_at(lacing as usize);
            partial.extend_from_slice(piece);
            body = rest;
            if lacing < 255 {
                packets.push(std::mem::take(&mut partial));
            }
        }
        if granule != u64::MAX {
            last_granule = Some(granule);
        }
        at += table_end + body_len;
    }

    let mut packets = packets.into_iter();
    let head_packet = packets.next().ok_or(MediaError::NoAudio)?;
    if !head_packet.starts_with(b"OpusHead") {
        return Err(MediaError::Unsupported(
            "this Ogg file is not Opus (Vorbis and FLAC in Ogg do not play on Apple devices)"
                .into(),
        ));
    }
    let head = parse_opus_head(&head_packet)?;
    // The second packet holds the tags; everything after it is audio.
    let tags = packets.next().ok_or(MediaError::NoAudio)?;
    if !tags.starts_with(b"OpusTags") {
        return Err(MediaError::Malformed("missing Opus tags".into()));
    }
    let audio: Vec<Vec<u8>> = packets.filter(|p| !p.is_empty()).collect();
    if audio.is_empty() {
        return Err(MediaError::NoAudio);
    }
    Ok(OpusStream {
        channels: head.channels,
        pre_skip: head.pre_skip as u32,
        input_sample_rate: head.input_sample_rate,
        output_gain_db: head.output_gain_db,
        end_padding: None,
        // The last page's position counts every sample from the start of
        // the stream, including the lead-in that is skipped.
        duration_frames: last_granule.map(|g| g.saturating_sub(head.pre_skip as u64)),
        packets: audio,
    })
}

#[cfg(test)]
pub(crate) mod tests {
    use super::*;
    use crate::opus::test_head;

    /// One Ogg page. `lacing` is the segment table; `body` its bytes.
    pub(crate) fn page(
        serial: u32,
        seq: u32,
        granule: u64,
        flags: u8,
        lacing: &[u8],
        body: &[u8],
    ) -> Vec<u8> {
        let mut p = b"OggS".to_vec();
        p.push(0);
        p.push(flags);
        p.extend(granule.to_le_bytes());
        p.extend(serial.to_le_bytes());
        p.extend(seq.to_le_bytes());
        p.extend([0u8; 4]); // checksum: not looked at
        p.push(lacing.len() as u8);
        p.extend(lacing);
        p.extend(body);
        p
    }

    /// Head, tags, then three 20 ms packets; the last page says the stream
    /// is 312 + 2_500 samples long.
    pub(crate) fn sample_file() -> Vec<u8> {
        let head = test_head(2, 312);
        let mut tags = b"OpusTags".to_vec();
        tags.extend([0u8; 8]);
        let packet = [0xF8u8, 1, 2, 3];
        let mut file = page(7, 0, 0, 2, &[head.len() as u8], &head);
        file.extend(page(7, 1, 0, 0, &[tags.len() as u8], &tags));
        let mut body = Vec::new();
        for _ in 0..3 {
            body.extend(packet);
        }
        file.extend(page(7, 2, 312 + 2_500, 4, &[4, 4, 4], &body));
        file
    }

    #[test]
    fn reads_packets_and_length() {
        let stream = read_ogg_opus(&sample_file()).unwrap();
        assert_eq!(stream.channels, 2);
        assert_eq!(stream.pre_skip, 312);
        assert_eq!(stream.packets.len(), 3);
        assert_eq!(stream.packets[0], vec![0xF8, 1, 2, 3]);
        assert_eq!(stream.duration_frames, Some(2_500));
        // Three 20 ms packets hold 2880 samples; 312 are lead-in, 2500 are
        // music, and the 68 left over are padding.
        assert_eq!(stream.frame_layout().unwrap(), (2_500, 312, 68));
    }

    #[test]
    fn a_packet_can_span_pages() {
        let head = test_head(2, 0);
        let mut tags = b"OpusTags".to_vec();
        tags.extend([0u8; 8]);
        // A 300-byte packet: 255 bytes on one page, 45 on the next.
        let mut big = vec![0xF8u8];
        big.extend(vec![9u8; 299]);
        let mut file = page(1, 0, 0, 2, &[head.len() as u8], &head);
        file.extend(page(1, 1, 0, 0, &[tags.len() as u8], &tags));
        file.extend(page(1, 2, u64::MAX, 0, &[255], &big[..255]));
        file.extend(page(1, 3, 960, 5, &[45], &big[255..]));
        let stream = read_ogg_opus(&file).unwrap();
        assert_eq!(stream.packets, vec![big]);
        assert_eq!(stream.duration_frames, Some(960));
    }

    #[test]
    fn a_file_cut_inside_its_audio_has_none_to_play() {
        let mut file = sample_file();
        file.truncate(file.len() - 5);
        assert_eq!(read_ogg_opus(&file).err(), Some(MediaError::NoAudio));
    }

    #[test]
    fn other_codecs_and_other_files_are_refused() {
        let mut vorbis = b"\x01vorbis".to_vec();
        vorbis.extend([0u8; 20]);
        let file = page(3, 0, 0, 2, &[vorbis.len() as u8], &vorbis);
        assert!(matches!(
            read_ogg_opus(&file),
            Err(MediaError::Unsupported(_))
        ));
        assert_eq!(
            read_ogg_opus(b"RIFF....WAVE").unwrap_err(),
            MediaError::NotThisFormat
        );
    }

    #[test]
    fn only_the_first_stream_of_a_chained_file_is_read() {
        let mut file = sample_file();
        // A second stream with another serial number.
        let mut second = sample_file();
        let mut at = 0;
        while at + 27 <= second.len() && &second[at..at + 4] == b"OggS" {
            second[at + 14..at + 18].copy_from_slice(&99u32.to_le_bytes());
            let n = second[at + 26] as usize;
            let body: usize = second[at + 27..at + 27 + n]
                .iter()
                .map(|&s| s as usize)
                .sum();
            at += 27 + n + body;
        }
        file.extend(second);
        let stream = read_ogg_opus(&file).unwrap();
        assert_eq!(stream.packets.len(), 3);
    }
}
