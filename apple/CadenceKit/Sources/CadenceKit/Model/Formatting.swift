import CoreBindings
import Foundation

extension Track: Identifiable {}
extension Playlist: Identifiable {}
extension Job: Identifiable {}

extension AlbumSummary: Identifiable {
    public var id: String { "\(artist.lowercased())\u{1F}\(album.lowercased())" }
}

extension ArtistSummary: Identifiable {
    public var id: String { artist.lowercased() }
}

public enum Format {
    /// `3:07`, or `1:02:45` for long pieces.
    public static func duration(seconds: TimeInterval) -> String {
        guard seconds.isFinite, seconds >= 0 else { return "0:00" }
        let total = Int(seconds.rounded(.down))
        let (h, m, s) = (total / 3600, (total % 3600) / 60, total % 60)
        if h > 0 {
            return "\(h):" + String(format: "%02d:%02d", m, s)
        }
        return "\(m):" + String(format: "%02d", s)
    }

    public static func duration(ms: Int64) -> String {
        duration(seconds: TimeInterval(ms) / 1000)
    }

    /// `2 hr 14 min` style, for totals.
    public static func longDuration(ms: Int64) -> String {
        let minutes = Int(ms / 60_000)
        if minutes < 60 { return "\(minutes) min" }
        return "\(minutes / 60) hr \(minutes % 60) min"
    }

    public static func bytes(_ count: Int64) -> String {
        ByteCountFormatter.string(fromByteCount: count, countStyle: .file)
    }

    public static func songCount(_ count: Int64) -> String {
        count == 1 ? "1 song" : "\(count) songs"
    }

    /// `Opus · 130 kbps`.
    public static func quality(of track: Track) -> String {
        let codec: String
        switch track.codec.lowercased() {
        case "opus": codec = "Opus"
        case "aac": codec = "AAC"
        case "flac": codec = "FLAC"
        case "alac": codec = "ALAC"
        case "mp3": codec = "MP3"
        case "wav": codec = "WAV"
        case "aiff": codec = "AIFF"
        default: codec = track.codec.uppercased()
        }
        var parts = [codec]
        if let kbps = track.bitrateKbps { parts.append("\(kbps) kbps") }
        if let rate = track.sampleRateHz, rate > 48_000 {
            parts.append(String(format: "%.1f kHz", Double(rate) / 1000))
        }
        return parts.joined(separator: " · ")
    }
}

extension Format {
    /// `Opus 130 kbps`: codec and bitrate for the player.
    public static func qualityShort(of track: Track) -> String {
        quality(of: track).replacingOccurrences(of: " · ", with: "  ")
    }
}

extension Format {
    /// `0:12.5`: a time to the tenth of a second, for trimming.
    public static func preciseDuration(seconds: TimeInterval) -> String {
        guard seconds.isFinite, seconds > 0 else { return "0:00.0" }
        let tenths = Int((seconds * 10).rounded())
        return String(format: "%d:%02d.%d", tenths / 600, (tenths / 10) % 60, tenths % 10)
    }
}

extension Track {
    public var durationSeconds: TimeInterval { TimeInterval(durationMs) / 1000 }

    /// Whether only part of the song is played.
    public var isTrimmed: Bool { trimStartMs != nil || trimEndMs != nil }

    /// How long the song plays for, allowing for a trim.
    public var playableMs: Int64 {
        let start = min(max(trimStartMs ?? 0, 0), durationMs)
        let end = min(max(trimEndMs ?? durationMs, start), durationMs)
        return end - start
    }

    /// Changes when the song or its trim does, so its outline is drawn again.
    var outlineKey: String { "\(id)|\(trimStartMs ?? -1)|\(trimEndMs ?? -1)" }

    /// Stable seed for this track's generated artwork: songs from the same
    /// album share a look.
    public var artSeed: String {
        if let album, !album.isEmpty { return "\(artist)|\(album)".lowercased() }
        return "\(artist)|\(title)".lowercased()
    }
}
