import AVFoundation
import CoreBindings
import CoreGraphics
import Foundation
import ImageIO
import UniformTypeIdentifiers

/// Made-up songs, so the interface can be looked at (and photographed by
/// the build) without a real library. Start Cadence with the environment
/// variable `CADENCE_DEMO` set to a screen: `home`, `nowplaying`, `lyrics`,
/// `queue`, `equaliser`, `concert`, `trim`, `songs` or `downloads` (Mac), or `library`
/// (iPhone). Nothing is read from or written to
/// the real library; the demo lives in a temporary folder.
enum DemoMode {
    static let screen: String? = {
        let value = ProcessInfo.processInfo.environment["CADENCE_DEMO"] ?? ""
        return value.isEmpty ? nil : value
    }()

    /// `CADENCE_DEMO_DARK=1` shows the demo in the dark appearance.
    static let prefersDark = ProcessInfo.processInfo.environment["CADENCE_DEMO_DARK"] == "1"

    static var pane: NowPlayingView.Pane {
        switch screen {
        case "lyrics": .lyrics
        case "queue": .queue
        default: .artwork
        }
    }

    /// The demo library, or nil when Cadence was started normally.
    @MainActor
    static func model() throws -> AppModel? {
        guard let screen else { return nil }
        let folder = FileManager.default.temporaryDirectory
            .appendingPathComponent("cadence-demo-\(UUID().uuidString)", isDirectory: true)
        let model = try AppModel(libraryDirectory: folder, demo: true)
        let content = try build(core: model.core)
        model.install(demo: content)
        model.player.prepare(content.tracks, startingAt: 0)
        model.player.seek(to: 74)
        model.player.resume()
        if screen == "equaliser" {
            let rock = Equaliser.Preset.all.first { $0.name == "Rock" }?.gains ?? Equaliser.flat
            model.player.equaliser = Equaliser(isOn: true, gains: rock)
        }
        if screen == "concert" {
            model.player.concert = Concert(isOn: true, venue: .arena)
        }
        if ["nowplaying", "lyrics", "queue", "equaliser", "concert", "trim"].contains(screen) {
            model.showingNowPlaying = true
        }
        return model
    }

    // MARK: - Content

    private struct Song {
        var title: String
        var artist: String
        var album: String
        var year: Int32
        var favourite: Bool
        var plays: Int64
    }

    private static let songs: [Song] = [
        Song(title: "Paper Lanterns", artist: "Mira Solène", album: "Harbour Lights", year: 2023, favourite: true, plays: 41),
        Song(title: "Low Tide Radio", artist: "The Night Ferries", album: "Salt and Neon", year: 2021, favourite: false, plays: 27),
        Song(title: "Ghost Notes", artist: "Odalys Vega", album: "Second Line", year: 2019, favourite: true, plays: 63),
        Song(title: "Monsoon Season", artist: "Kavi and the Kites", album: "Monsoon Season", year: 2024, favourite: false, plays: 12),
        Song(title: "Slow Train to Lisbon", artist: "Tomasz Brandt Trio", album: "Night Platforms", year: 2017, favourite: false, plays: 8),
        Song(title: "Velvet Static", artist: "Lumen Arcade", album: "Afterglow FM", year: 2022, favourite: true, plays: 35),
        Song(title: "Marigold", artist: "Anouk Reyes", album: "Marigold", year: 2020, favourite: false, plays: 19),
        Song(title: "Northern Line", artist: "Fold and Feather", album: "Small Hours", year: 2018, favourite: false, plays: 5),
        Song(title: "Sundial", artist: "Ines Moreau", album: "Harbour Lights", year: 2023, favourite: true, plays: 22),
        Song(title: "Halcyon Drive", artist: "The Night Ferries", album: "Salt and Neon", year: 2021, favourite: false, plays: 14),
    ]

    private static let lengths: [Double] = [212, 187, 243]

    private static func build(core: CadenceCore) throws -> DemoContent {
        let now = Int64(Date().timeIntervalSince1970 * 1000)
        // Three sound files are shared between the songs; every song gets
        // its own picture.
        for (index, seconds) in lengths.enumerated() {
            let url = URL(fileURLWithPath: core.absolutePath(relPath: "media/demo-\(index).wav"))
            try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try writeSong(to: url, seconds: seconds, seed: index)
        }

        var tracks: [Track] = []
        for (index, song) in songs.enumerated() {
            let art = "art/demo-\(index).jpg"
            let artURL = URL(fileURLWithPath: core.absolutePath(relPath: art))
            try FileManager.default.createDirectory(at: artURL.deletingLastPathComponent(), withIntermediateDirectories: true)
            writeArtwork(to: artURL, index: index)
            let file = index % lengths.count
            tracks.append(Track(
                id: "demo-\(index)",
                title: song.title,
                artist: song.artist,
                album: song.album,
                albumArtist: song.artist,
                year: song.year,
                trackNo: Int32(index + 1),
                durationMs: Int64(lengths[file] * 1000),
                codec: "opus",
                bitrateKbps: 134,
                sampleRateHz: 48_000,
                relPath: "media/demo-\(file).wav",
                fileBytes: 3_400_000 + Int64(index) * 210_000,
                artRelPath: art,
                favourite: song.favourite,
                playCount: song.plays,
                lastPlayedAt: now - Int64(index) * 3_600_000,
                addedAt: now - Int64(index) * 86_400_000,
                sourceUrl: nil,
                loudnessLufs: -14,
                peak: 0.9,
                lyricsAt: now,
                // The first song has a talking intro and a long fade cut off.
                trimStartMs: index == 0 ? 14_500 : nil,
                trimEndMs: index == 0 ? 196_000 : nil
            ))
        }

        let albums = Dictionary(grouping: tracks, by: { $0.album ?? "" }).values
            .map { group in
                AlbumSummary(
                    album: group[0].album ?? "", artist: group[0].artist, year: group[0].year,
                    trackCount: Int64(group.count), artRelPath: group[0].artRelPath
                )
            }
            .sorted { $0.album < $1.album }
        let artists = Dictionary(grouping: tracks, by: \.artist)
            .map { ArtistSummary(artist: $0.key, trackCount: Int64($0.value.count), albumCount: 1) }
            .sorted { $0.artist < $1.artist }
        let playlists = [
            Playlist(id: "demo-p1", name: "Late drives", createdAt: now, updatedAt: now, sourceUrl: "https://youtube.com/playlist?list=demo", followed: true, trackCount: 6, pendingCount: 2),
            Playlist(id: "demo-p2", name: "Sunday kitchen", createdAt: now, updatedAt: now, sourceUrl: nil, followed: false, trackCount: 4, pendingCount: 0),
            Playlist(id: "demo-p3", name: "Focus", createdAt: now, updatedAt: now, sourceUrl: nil, followed: false, trackCount: 9, pendingCount: 0),
        ]
        let stats = LibraryStats(
            trackCount: 214, playlistCount: 3, totalBytes: 986_000_000,
            totalDurationMs: 49_800_000, totalPlays: 1_240, totalMsPlayed: 262_800_000
        )

        func job(_ n: Int, _ kind: JobKind, _ title: String?, _ state: JobState, done: Int64 = 0, total: Int64? = nil, error: String? = nil) -> Job {
            Job(
                id: "demo-job-\(n)", kind: kind, url: "https://www.youtube.com/watch?v=demo\(n)", title: title,
                state: state, bytesDone: done, bytesTotal: total, error: error, attempts: error == nil ? 0 : 3,
                createdAt: now - Int64(n) * 60_000, nextAttemptAt: 0
            )
        }
        let jobs = [
            job(1, .track, "Anouk Reyes - Marigold", .running, done: 3_100_000, total: 5_000_000),
            job(2, .track, "Lumen Arcade - Velvet Static", .running, done: 900_000, total: 4_600_000),
            job(3, .track, "Kavi and the Kites - Monsoon Season (Live)", .failed, error: "This video is not available in your country."),
            job(4, .track, "Fold and Feather - Northern Line", .queued),
            job(5, .track, "Ines Moreau - Sundial", .queued),
            job(6, .track, nil, .queued),
            job(7, .playlist, "Late drives", .queued),
            job(8, .track, "Mira Solène - Paper Lanterns", .done, done: 4_800_000, total: 4_800_000),
            job(9, .track, "The Night Ferries - Low Tide Radio", .done, done: 4_100_000, total: 4_100_000),
            job(10, .track, "Odalys Vega - Ghost Notes", .done, done: 5_300_000, total: 5_300_000),
        ]
        let progress = [
            "demo-job-1": JobProgress(bytesDone: 3_100_000, bytesTotal: 5_000_000),
            "demo-job-2": JobProgress(bytesDone: 900_000, bytesTotal: 4_600_000),
        ]

        let words = [
            "Paper lanterns on the water",
            "Carry every word we said",
            "Past the harbour, past the lighthouse",
            "Where the evening turns to red",
            "",
            "Hold the line, hold the light",
            "I will find you in the tide",
            "Hold the line, hold the light",
            "Till the morning opens wide",
            "",
            "Every window is a story",
            "Every streetlamp is a star",
            "And the ferries hum the chorus",
            "Of the people that we are",
        ]
        let lines = words.enumerated().map { LyricLine(timeMs: Int64(38_000 + $0.offset * 6_500), text: $0.element) }
        let lyrics = LyricsInfo(lines: lines, plain: words.joined(separator: "\n"), instrumental: false, source: "demo")

        return DemoContent(
            tracks: tracks,
            recentlyPlayed: Array(tracks.prefix(8)),
            mostPlayed: tracks.sorted { $0.playCount > $1.playCount },
            favourites: tracks.filter(\.favourite),
            albums: albums,
            artists: artists,
            playlists: playlists,
            stats: stats,
            jobs: jobs,
            progress: progress,
            lyrics: lyrics
        )
    }

    // MARK: - Sound

    /// A tone that rises and falls like a song does (quiet opening, loud
    /// chorus, a break), so the scrubber has a believable outline to show.
    private static func writeSong(to url: URL, seconds: Double, seed: Int) throws {
        let rate = 11_025.0
        let settings: [String: Any] = [
            AVFormatIDKey: kAudioFormatLinearPCM,
            AVSampleRateKey: rate,
            AVNumberOfChannelsKey: 2,
            AVLinearPCMBitDepthKey: 16,
            AVLinearPCMIsFloatKey: false,
            AVLinearPCMIsBigEndianKey: false,
        ]
        let file = try AVAudioFile(forWriting: url, settings: settings, commonFormat: .pcmFormatFloat32, interleaved: false)
        let chunk = 11_025
        guard let buffer = AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: AVAudioFrameCount(chunk)),
              let channels = buffer.floatChannelData
        else { return }
        let total = Int(seconds * rate)
        let pitch = 110.0 * pow(2, Double(seed) * 3 / 12)
        var written = 0
        while written < total {
            let frames = min(chunk, total - written)
            buffer.frameLength = AVAudioFrameCount(frames)
            for i in 0..<frames {
                let t = Double(written + i) / rate
                let level = loudness(at: t / seconds, seed: seed)
                let beat = 0.55 + 0.45 * abs(sin(t * Double.pi * 1.9))
                let tone = 0.6 * sin(2 * Double.pi * pitch * t) + 0.3 * sin(2 * Double.pi * pitch * 2 * t)
                let sample = Float(tone * level * beat * 0.2)
                channels[0][i] = sample
                channels[1][i] = sample
            }
            try file.write(from: buffer)
            written += frames
        }
    }

    /// How loud the made-up song is at `x` (0 to 1 through the song).
    private static let sections: [Double] = [0.22, 0.38, 0.55, 0.6, 0.95, 1.0, 0.9, 0.5, 0.55, 0.65, 1.0, 0.95, 0.32, 0.8, 1.0, 0.28]

    private static func loudness(at x: Double, seed: Int) -> Double {
        let position = min(max(x, 0), 0.9999) * Double(sections.count)
        let index = Int(position)
        let a = sections[(index + seed * 5) % sections.count]
        let b = sections[(index + 1 + seed * 5) % sections.count]
        let blend = position - Double(index)
        let texture = 0.8 + 0.2 * sin(x * 173 + Double(seed) * 2) * sin(x * 61)
        return (a + (b - a) * blend) * texture
    }

    // MARK: - Pictures

    /// A simple sleeve: two colours and one bold shape, different for each song.
    private static func writeArtwork(to url: URL, index: Int) {
        let side = 600
        guard let context = CGContext(
            data: nil, width: side, height: side, bitsPerComponent: 8, bytesPerRow: 0,
            space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue
        ) else { return }
        let hues: [Double] = [0.04, 0.55, 0.78, 0.47, 0.11, 0.86, 0.14, 0.62, 0.97, 0.36]
        let hue = hues[index % hues.count]
        let deep = color(hue: hue, saturation: 0.78, brightness: 0.42)
        let bright = color(hue: (hue + 0.07).truncatingRemainder(dividingBy: 1), saturation: 0.7, brightness: 0.92)
        let pale = color(hue: (hue + 0.5).truncatingRemainder(dividingBy: 1), saturation: 0.25, brightness: 0.97)

        if let gradient = CGGradient(colorsSpace: CGColorSpaceCreateDeviceRGB(), colors: [bright, deep] as CFArray, locations: [0, 1]) {
            context.drawLinearGradient(gradient, start: CGPoint(x: 0, y: side), end: CGPoint(x: side, y: 0), options: [])
        }
        let full = CGFloat(side)
        switch index % 4 {
        case 0:
            // A low sun.
            context.setFillColor(pale)
            context.fillEllipse(in: CGRect(x: full * 0.22, y: full * 0.12, width: full * 0.56, height: full * 0.56))
            context.setFillColor(deep)
            context.fill(CGRect(x: 0, y: 0, width: full, height: full * 0.3))
        case 1:
            // Bands, like a horizon at night.
            for band in 0..<6 {
                context.setFillColor(band % 2 == 0 ? pale.copy(alpha: 0.85) ?? pale : deep)
                let height = full * (0.03 + 0.018 * CGFloat(band))
                context.fill(CGRect(x: 0, y: full * 0.2 + CGFloat(band) * full * 0.1, width: full, height: height))
            }
        case 2:
            // Rings.
            context.setStrokeColor(pale)
            for ring in 1...5 {
                context.setLineWidth(full * 0.022)
                let radius = full * 0.085 * CGFloat(ring)
                context.strokeEllipse(in: CGRect(x: full * 0.68 - radius, y: full * 0.36 - radius, width: radius * 2, height: radius * 2))
            }
        default:
            // A slanted block.
            context.setFillColor(pale)
            context.move(to: CGPoint(x: full * 0.12, y: full * 0.18))
            context.addLine(to: CGPoint(x: full * 0.66, y: full * 0.34))
            context.addLine(to: CGPoint(x: full * 0.56, y: full * 0.88))
            context.addLine(to: CGPoint(x: full * 0.2, y: full * 0.7))
            context.closePath()
            context.fillPath()
        }

        guard let image = context.makeImage(),
              let destination = CGImageDestinationCreateWithURL(url as CFURL, UTType.jpeg.identifier as CFString, 1, nil)
        else { return }
        CGImageDestinationAddImage(destination, image, [kCGImageDestinationLossyCompressionQuality: 0.85] as CFDictionary)
        CGImageDestinationFinalize(destination)
    }

    private static func color(hue: Double, saturation: Double, brightness: Double) -> CGColor {
        let scaled = hue * 6
        let sector = Int(scaled) % 6
        let fraction = scaled - Double(Int(scaled))
        let p = brightness * (1 - saturation)
        let q = brightness * (1 - saturation * fraction)
        let t = brightness * (1 - saturation * (1 - fraction))
        let (r, g, b): (Double, Double, Double)
        switch sector {
        case 0: (r, g, b) = (brightness, t, p)
        case 1: (r, g, b) = (q, brightness, p)
        case 2: (r, g, b) = (p, brightness, t)
        case 3: (r, g, b) = (p, q, brightness)
        case 4: (r, g, b) = (t, p, brightness)
        default: (r, g, b) = (brightness, p, q)
        }
        return CGColor(red: r, green: g, blue: b, alpha: 1)
    }
}
