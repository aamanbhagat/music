import Foundation

/// How much to raise or lower a song so that songs play at a similar
/// loudness, from its measured loudness (EBU R128) and peak.
public enum VolumeLevel {
    /// The level songs are brought to, in LUFS. A little below what streaming
    /// services use, so quiet songs rarely need more boost than they can take.
    public static let target = -16.0
    /// Never boost a song so far that its loudest sample passes this (-1 dBFS).
    public static let ceiling = 0.891
    public static let maxBoost = 12.0
    public static let maxCut = -24.0

    /// The gain in decibels; 0 for a song not measured yet.
    public static func gainDB(lufs: Double?, peak: Double?) -> Double {
        guard let lufs, lufs.isFinite else { return 0 }
        var gain = target - lufs
        if let peak, peak > 0, peak.isFinite {
            gain = min(gain, 20 * log10(ceiling / peak))
        }
        return min(max(gain, maxCut), maxBoost)
    }
}
