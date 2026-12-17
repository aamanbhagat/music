//! Loudness measurement (EBU R128 / ITU-R BS.1770), so songs can be played
//! at a similar level. The app decodes the audio and feeds the samples in.

use ebur128::{EbuR128, Mode};

/// The result of measuring a whole song.
#[derive(Debug, Clone, Copy, PartialEq)]
pub struct Loudness {
    /// Integrated loudness in LUFS.
    pub lufs: f64,
    /// The highest sample level, where 1.0 is full scale.
    pub peak: f64,
}

/// Measures a song fed to it in pieces of interleaved samples.
pub struct LoudnessMeter {
    meter: EbuR128,
    channels: u32,
}

impl LoudnessMeter {
    pub fn new(channels: u32, sample_rate: u32) -> Option<Self> {
        if channels == 0 || sample_rate == 0 {
            return None;
        }
        let meter = EbuR128::new(channels, sample_rate, Mode::I | Mode::SAMPLE_PEAK).ok()?;
        Some(LoudnessMeter { meter, channels })
    }

    /// Add interleaved samples (`L R L R …` for stereo). A trailing partial
    /// frame is ignored.
    pub fn add(&mut self, interleaved: &[f32]) {
        let usable = interleaved.len() - interleaved.len() % self.channels as usize;
        if usable > 0 {
            let _ = self.meter.add_frames_f32(&interleaved[..usable]);
        }
    }

    /// The loudness of everything added, or `None` for silence or too
    /// little audio to measure.
    pub fn finish(&self) -> Option<Loudness> {
        let lufs = self.meter.loudness_global().ok()?;
        if !lufs.is_finite() {
            return None;
        }
        let peak = (0..self.channels)
            .filter_map(|c| self.meter.sample_peak(c).ok())
            .fold(0.0_f64, f64::max);
        Some(Loudness { lufs, peak })
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn sine(amplitude: f32, freq: f32, rate: u32, seconds: f32, channels: usize) -> Vec<f32> {
        let frames = (rate as f32 * seconds) as usize;
        let mut out = Vec::with_capacity(frames * channels);
        for i in 0..frames {
            let v = amplitude * (2.0 * std::f32::consts::PI * freq * i as f32 / rate as f32).sin();
            for _ in 0..channels {
                out.push(v);
            }
        }
        out
    }

    #[test]
    fn full_scale_sine_in_stereo_is_zero_lufs() {
        // BS.1770: a 997 Hz sine at 0 dBFS in one channel reads -3.01 LUFS,
        // so the same sine in both channels reads 0.
        let mut meter = LoudnessMeter::new(2, 48_000).unwrap();
        let samples = sine(1.0, 997.0, 48_000, 5.0, 2);
        for chunk in samples.chunks(4096 + 1) {
            meter.add(chunk); // odd chunk sizes split frames; whole frames still count
        }
        let result = meter.finish().unwrap();
        assert!(result.lufs.abs() < 0.1, "{result:?}");
        assert!((result.peak - 1.0).abs() < 0.01, "{result:?}");
    }

    #[test]
    fn quieter_by_twenty_decibels() {
        let mut meter = LoudnessMeter::new(1, 44_100).unwrap();
        meter.add(&sine(0.1, 997.0, 44_100, 5.0, 1));
        let result = meter.finish().unwrap();
        // -20 dB, in one channel: -3.01 - 20.
        assert!((result.lufs + 23.01).abs() < 0.1, "{result:?}");
        assert!((result.peak - 0.1).abs() < 0.005);
    }

    #[test]
    fn silence_and_nonsense() {
        assert!(LoudnessMeter::new(0, 48_000).is_none());
        let mut meter = LoudnessMeter::new(2, 48_000).unwrap();
        meter.add(&vec![0.0; 48_000 * 2]);
        assert_eq!(meter.finish(), None);
    }
}
