import AVFoundation
import CoreBindings
import Foundation

/// Measures loudness by decoding a song and feeding the samples to the
/// core's EBU R128 meter.
enum LoudnessScanner {
    static func measure(_ url: URL) throws -> LoudnessResult? {
        let file = try AVAudioFile(forReading: url)
        let format = file.processingFormat
        let channels = Int(format.channelCount)
        guard channels > 0, format.sampleRate > 0 else { return nil }
        let meter = try LoudnessMeter(channels: UInt32(channels), sampleRate: UInt32(format.sampleRate))
        let capacity: AVAudioFrameCount = 32_768
        guard let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: capacity) else { return nil }
        var interleaved = [Float]()
        interleaved.reserveCapacity(Int(capacity) * channels)
        while file.framePosition < file.length {
            try file.read(into: buffer, frameCount: capacity)
            let frames = Int(buffer.frameLength)
            guard frames > 0, let data = buffer.floatChannelData else { break }
            interleaved.removeAll(keepingCapacity: true)
            if format.isInterleaved {
                interleaved.append(contentsOf: UnsafeBufferPointer(start: data[0], count: frames * channels))
            } else {
                for frame in 0..<frames {
                    for channel in 0..<channels {
                        interleaved.append(data[channel][frame])
                    }
                }
            }
            meter.add(samples: interleaved)
        }
        return meter.finish()
    }
}

/// Looks up lyrics on LRCLIB (lrclib.net), a free, open lyrics database.
/// A lookup is a few kilobytes.
enum LyricsService {
    struct Found: Decodable, Sendable {
        var syncedLyrics: String?
        var plainLyrics: String?
        var instrumental: Bool?
        var duration: Double?
    }

    enum Failure: Error { case offline }

    private static let session: URLSession = {
        let config = URLSessionConfiguration.ephemeral
        config.timeoutIntervalForRequest = 15
        config.httpAdditionalHeaders = ["User-Agent": "Cadence (personal music player)"]
        return URLSession(configuration: config)
    }()

    /// Lyrics for a song, `nil` when LRCLIB has none. Throws when the
    /// service cannot be reached, so the song is tried again later.
    static func find(title: String, artist: String, album: String?, durationMs: Int64) async throws -> Found? {
        let seconds = Int((Double(durationMs) / 1000).rounded())
        let knownArtist = artist != "Unknown Artist" && !artist.isEmpty
        if knownArtist {
            var items = [
                URLQueryItem(name: "track_name", value: title),
                URLQueryItem(name: "artist_name", value: artist),
                URLQueryItem(name: "duration", value: String(seconds)),
            ]
            if let album, !album.isEmpty { items.append(URLQueryItem(name: "album_name", value: album)) }
            if let exact: Found = try await get(path: "/api/get", items: items) {
                return exact
            }
        }
        var search = [URLQueryItem(name: "track_name", value: title)]
        if knownArtist { search.append(URLQueryItem(name: "artist_name", value: artist)) }
        let results: [Found] = try await get(path: "/api/search", items: search) ?? []
        return best(of: results, seconds: Double(seconds))
    }

    /// The closest in length (within 3 s), preferring timed lyrics.
    static func best(of results: [Found], seconds: Double) -> Found? {
        let close = results.filter { abs(($0.duration ?? -100) - seconds) <= 3 }
        return close.first { !($0.syncedLyrics ?? "").isEmpty } ?? close.first
    }

    private static func get<T: Decodable>(path: String, items: [URLQueryItem]) async throws -> T? {
        var components = URLComponents(string: "https://lrclib.net")!
        components.path = path
        components.queryItems = items
        guard let url = components.url else { return nil }
        let data: Data
        let response: URLResponse
        do {
            (data, response) = try await session.data(from: url)
        } catch {
            throw Failure.offline
        }
        guard let http = response as? HTTPURLResponse else { throw Failure.offline }
        if http.statusCode == 404 { return nil }
        guard http.statusCode == 200 else { throw Failure.offline }
        return try? JSONDecoder().decode(T.self, from: data)
    }
}

/// Work that fills in what songs lack, one kind at a time.
final class EnrichmentState: @unchecked Sendable {
    var loudnessRunning = false
    var lyricsRunning = false
    var artworkRunning = false
    /// Songs that could not be measured this session; not tried again.
    var unmeasurable: Set<String> = []
}

extension AppModel {
    /// Fill in what new songs lack. Cheap to call often: each kind of work
    /// runs once at a time and stops when nothing is left.
    func enrichLibrary() {
        measureLoudness()
        #if os(macOS)
        fetchLyrics()
        #endif
    }

    private func measureLoudness() {
        guard !enrichment.loudnessRunning else { return }
        enrichment.loudnessRunning = true
        let core = self.core
        let state = enrichment
        Task.detached(priority: .background) {
            var measured = 0
            while true {
                let skip = await MainActor.run { state.unmeasurable }
                let batch = ((try? core.tracksNeedingLoudness(limit: 50)) ?? []).filter { !skip.contains($0.id) }
                if batch.isEmpty { break }
                for track in batch {
                    let url = URL(fileURLWithPath: core.absolutePath(relPath: track.relPath))
                    if let result = try? LoudnessScanner.measure(url),
                       (try? core.setLoudness(trackId: track.id, lufs: result.lufs, peak: result.peak)) != nil
                    {
                        measured += 1
                    } else {
                        await MainActor.run { _ = state.unmeasurable.insert(track.id) }
                    }
                }
            }
            let done = measured
            await MainActor.run { [weak self] in
                state.loudnessRunning = false
                if done > 0 { self?.libraryChanged() }
            }
        }
    }

    #if os(macOS)
    /// Mac: look up lyrics for songs that have not been looked up.
    private func fetchLyrics() {
        guard !enrichment.lyricsRunning else { return }
        enrichment.lyricsRunning = true
        let core = self.core
        let state = enrichment
        Task.detached(priority: .background) {
            lookup: while true {
                let batch = (try? core.tracksNeedingLyrics(limit: 20)) ?? []
                if batch.isEmpty { break }
                for track in batch {
                    do {
                        try await AppModel.lookUpLyrics(for: track, core: core)
                    } catch {
                        break lookup // offline: try again later
                    }
                    try? await Task.sleep(for: .milliseconds(300))
                }
            }
            await MainActor.run { state.lyricsRunning = false }
        }
    }

    /// Mac: fetch pictures for songs downloaded before artwork was kept.
    func fillMissingArtwork() {
        guard !enrichment.artworkRunning, downloaderVersion != nil else { return }
        enrichment.artworkRunning = true
        let core = self.core
        let state = enrichment
        Task.detached(priority: .background) {
            _ = try? core.fillMissingArtwork(limit: 500)
            await MainActor.run { state.artworkRunning = false }
        }
    }
    #endif

    /// Look up and keep lyrics for one song. Records "nothing found" too, so
    /// the search is not repeated; throws when offline.
    nonisolated static func lookUpLyrics(for track: Track, core: CadenceCore) async throws {
        let found = try await LyricsService.find(
            title: track.title, artist: track.artist, album: track.album, durationMs: track.durationMs
        )
        try core.storeLyrics(
            trackId: track.id,
            synced: found?.syncedLyrics,
            plain: found?.plainLyrics,
            instrumental: found?.instrumental ?? false,
            source: found == nil ? nil : "lrclib"
        )
    }

    /// The lyrics for a song, looking them up first if nobody has.
    public func lyrics(for track: Track, searchAgain: Bool = false) async -> LyricsInfo? {
        let core = self.core
        return await Task.detached(priority: .userInitiated) { () -> LyricsInfo? in
            if searchAgain { try? core.forgetLyrics(trackId: track.id) }
            if !searchAgain, let stored = try? core.lyrics(trackId: track.id) {
                return stored
            }
            try? await AppModel.lookUpLyrics(for: track, core: core)
            return try? core.lyrics(trackId: track.id)
        }.value
    }

    public func setLevelVolume(_ on: Bool) {
        settings.normaliseVolume = on
        player.levelVolume = on
    }
}
