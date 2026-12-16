//! Opus stream description shared by the WebM reader and the CAF writer.

use crate::MediaError;

/// Opus always decodes at 48 kHz, whatever the original sample rate was.
pub const OPUS_RATE: u32 = 48_000;

/// An Opus stream lifted out of its container: the header fields that
/// matter for playback plus every packet, untouched.
#[derive(Debug, Clone, PartialEq)]
pub struct OpusStream {
    pub channels: u8,
    /// Decoder warm-up frames (at 48 kHz) to drop from the start.
    pub pre_skip: u32,
    /// Sample rate of the audio before encoding; informational only.
    pub input_sample_rate: u32,
    /// Gain the player should apply, in dB (Q7.8 in the header).
    pub output_gain_db: f32,
    /// Frames (at 48 kHz) to drop from the end, if the container said so.
    pub end_padding: Option<u32>,
    /// Playable length in frames, if the container gave a duration.
    pub duration_frames: Option<u64>,
    pub packets: Vec<Vec<u8>>,
}

/// The identification header ("OpusHead") stored as codec private data.
#[derive(Debug, Clone, Copy, PartialEq)]
pub struct OpusHead {
    pub channels: u8,
    pub pre_skip: u16,
    pub input_sample_rate: u32,
    pub output_gain_db: f32,
}

pub fn parse_opus_head(data: &[u8]) -> Result<OpusHead, MediaError> {
    if data.len() < 19 || &data[..8] != b"OpusHead" {
        return Err(MediaError::Malformed("missing Opus header".into()));
    }
    let version = data[8];
    if version >> 4 != 0 {
        return Err(MediaError::Unsupported(format!(
            "Opus header version {version}"
        )));
    }
    let channels = data[9];
    let mapping_family = data[18];
    if mapping_family != 0 || !(1..=2).contains(&channels) {
        return Err(MediaError::Unsupported(format!(
            "Opus channel layout (family {mapping_family}, {channels} channels)"
        )));
    }
    Ok(OpusHead {
        channels,
        pre_skip: u16::from_le_bytes([data[10], data[11]]),
        input_sample_rate: u32::from_le_bytes([data[12], data[13], data[14], data[15]]),
        output_gain_db: i16::from_le_bytes([data[16], data[17]]) as f32 / 256.0,
    })
}

/// Number of 48 kHz frames a packet decodes to, read from its TOC byte
/// (RFC 6716 §3.1).
pub fn packet_frames(packet: &[u8]) -> Result<u32, MediaError> {
    let toc = *packet
        .first()
        .ok_or_else(|| MediaError::Malformed("empty Opus packet".into()))?;
    let config = toc >> 3;
    let frame_size = match config {
        0..=11 => [480, 960, 1920, 2880][(config % 4) as usize], // SILK: 10/20/40/60 ms
        12..=15 => [480, 960][(config % 2) as usize],            // hybrid: 10/20 ms
        _ => [120, 240, 480, 960][(config % 4) as usize],        // CELT: 2.5/5/10/20 ms
    };
    let count = match toc & 0x03 {
        0 => 1,
        1 | 2 => 2,
        _ => {
            let n = *packet
                .get(1)
                .ok_or_else(|| MediaError::Malformed("truncated Opus packet".into()))?
                & 0x3F;
            if n == 0 {
                return Err(MediaError::Malformed("Opus packet with zero frames".into()));
            }
            n as u32
        }
    };
    let frames = frame_size * count;
    if frames > 5760 {
        return Err(MediaError::Malformed(
            "Opus packet longer than 120 ms".into(),
        ));
    }
    Ok(frames)
}

impl OpusStream {
    /// Total decoded frames, including warm-up and padding.
    pub fn total_frames(&self) -> Result<u64, MediaError> {
        self.packets
            .iter()
            .try_fold(0u64, |sum, p| Ok(sum + packet_frames(p)? as u64))
    }

    /// `(valid, priming, remainder)` frame counts: what to play, what to
    /// drop at the start, and what to drop at the end.
    pub fn frame_layout(&self) -> Result<(u64, u32, u32), MediaError> {
        let total = self.total_frames()?;
        let priming = (self.pre_skip as u64).min(total);
        let after_priming = total - priming;
        let valid = match (self.end_padding, self.duration_frames) {
            (Some(pad), _) => after_priming.saturating_sub(pad as u64),
            (None, Some(duration)) => duration.min(after_priming),
            (None, None) => after_priming,
        };
        let remainder = (after_priming - valid) as u32;
        Ok((valid, priming as u32, remainder))
    }
}

/// A minimal identification header, for tests.
#[cfg(test)]
pub(crate) fn test_head(channels: u8, pre_skip: u16) -> Vec<u8> {
    let mut h = b"OpusHead".to_vec();
    h.push(1);
    h.push(channels);
    h.extend(pre_skip.to_le_bytes());
    h.extend(48_000u32.to_le_bytes());
    h.extend(0i16.to_le_bytes());
    h.push(0);
    h
}

#[cfg(test)]
mod tests {
    use super::test_head as head;
    use super::*;

    #[test]
    fn parses_the_header() {
        let h = parse_opus_head(&head(2, 312)).unwrap();
        assert_eq!(
            (h.channels, h.pre_skip, h.input_sample_rate),
            (2, 312, 48_000)
        );
        assert_eq!(h.output_gain_db, 0.0);

        let mut gain = head(1, 0);
        gain[16..18].copy_from_slice(&(-512i16).to_le_bytes());
        assert_eq!(parse_opus_head(&gain).unwrap().output_gain_db, -2.0);

        assert!(matches!(
            parse_opus_head(b"nope"),
            Err(MediaError::Malformed(_))
        ));
        let mut surround = head(6, 0);
        surround[18] = 1;
        assert!(matches!(
            parse_opus_head(&surround),
            Err(MediaError::Unsupported(_))
        ));
    }

    #[test]
    fn packet_durations() {
        // config 31 (CELT fullband 20 ms), one frame.
        assert_eq!(packet_frames(&[0xF8, 0]).unwrap(), 960);
        // config 28 (CELT fullband 2.5 ms), two frames.
        assert_eq!(packet_frames(&[0xE1, 0]).unwrap(), 240);
        // config 1 (SILK 20 ms), one frame.
        assert_eq!(packet_frames(&[0x08]).unwrap(), 960);
        // config 3 (SILK 60 ms), code 3 with two frames = 120 ms.
        assert_eq!(packet_frames(&[0x1B, 0x02]).unwrap(), 5760);
        // config 15 (hybrid 20 ms), code 3 with three frames.
        assert_eq!(packet_frames(&[0x7B, 0x03]).unwrap(), 2880);
        assert!(packet_frames(&[]).is_err());
        assert!(packet_frames(&[0x1B]).is_err());
        assert!(packet_frames(&[0x1B, 0x00]).is_err());
        assert!(packet_frames(&[0x1B, 0x03]).is_err(), "longer than 120 ms");
    }

    #[test]
    fn frame_layout_prefers_explicit_padding() {
        let mut s = OpusStream {
            channels: 2,
            pre_skip: 312,
            input_sample_rate: 48_000,
            output_gain_db: 0.0,
            end_padding: None,
            duration_frames: None,
            packets: vec![vec![0xF8, 0]; 10],
        };
        assert_eq!(s.total_frames().unwrap(), 9600);
        assert_eq!(s.frame_layout().unwrap(), (9288, 312, 0));
        s.duration_frames = Some(9000);
        assert_eq!(s.frame_layout().unwrap(), (9000, 312, 288));
        s.end_padding = Some(100);
        assert_eq!(s.frame_layout().unwrap(), (9188, 312, 100));
        s.duration_frames = Some(1_000_000);
        s.end_padding = None;
        assert_eq!(
            s.frame_layout().unwrap(),
            (9288, 312, 0),
            "duration cannot exceed the audio"
        );
    }
}
