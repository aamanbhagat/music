import AVFoundation
import CoreBindings
import Foundation

/// What one pass over a song's audio finds.
struct AudioScan {
    /// Nil for silence, or when loudness was not asked for.
    var loudness: LoudnessResult?
    /// The song's outline, `WaveformStore.barCount` heights from 0 to 1.
    var waveform: [Float]
}

/// Decodes a song once and reads off its loudness (through the core's
/// EBU R128 meter) and its outline for the scrubber.
enum AudioScanner {
    static func scan(_ url: URL, measureLoudness: Bool = true) throws -> AudioScan? {
        let file = try AVAudioFile(forReading: url)
        let format = file.processingFormat
        let channels = Int(format.channelCount)
        let total = Int(file.length)
        guard channels > 0, format.sampleRate > 0, total > 0 else { return nil }
        let meter = measureLoudness
            ? try LoudnessMeter(channels: UInt32(channels), sampleRate: UInt32(format.sampleRate))
            : nil
        let capacity: AVAudioFrameCount = 32_768
        guard let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: capacity) else { return nil }

        let bars = WaveformStore.barCount
        var energy = [Double](repeating: 0, count: bars)
        var counts = [Int](repeating: 0, count: bars)
        var interleaved = [Float]()
        interleaved.reserveCapacity(Int(capacity) * channels)
        var done = 0
        while file.framePosition < file.length {
            try file.read(into: buffer, frameCount: capacity)
            let frames = Int(buffer.frameLength)
            guard frames > 0, let data = buffer.floatChannelData else { break }
            interleaved.removeAll(keepingCapacity: true)
            for frame in 0..<frames {
                let bar = min(bars - 1, (done + frame) * bars / total)
                var square: Float = 0
                for channel in 0..<channels {
                    let sample = format.isInterleaved ? data[0][frame * channels + channel] : data[channel][frame]
                    square += sample * sample
                    if meter != nil { interleaved.append(sample) }
                }
                energy[bar] += Double(square) / Double(channels)
                counts[bar] += 1
            }
            done += frames
            meter?.add(samples: interleaved)
        }
        return AudioScan(
            loudness: meter?.finish(),
            waveform: WaveformStore.heights(sumOfSquares: energy, counts: counts)
        )
    }
}

/// Measures loudness by decoding a song.
enum LoudnessScanner {
    static func measure(_ url: URL) throws -> LoudnessResult? {
        try AudioScanner.scan(url)?.loudness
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
        let waves = waveforms
        Task.detached(priority: .background) {
            var measured = 0
            while true {
                let skip = await MainActor.run { state.unmeasurable }
                let batch = ((try? core.tracksNeedingLoudness(limit: 50)) ?? []).filter { !skip.contains($0.id) }
                if batch.isEmpty { break }
                for track in batch {
                    let url = URL(fileURLWithPath: core.absolutePath(relPath: track.relPath))
                    let scan = try? AudioScanner.scan(url)
                    // The same pass gives the scrubber its outline.
                    if let scan { waves.save(scan.waveform, for: track.id) }
                    if let result = scan?.loudness,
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
        if isDemo { return demoLyrics }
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

    /// Change the equaliser; heard at once and remembered.
    public func setEqualiser(_ equaliser: Equaliser) {
        guard equaliser != player.equaliser else { return }
        if !isDemo { settings.equaliser = equaliser }
        player.equaliser = equaliser
    }

    /// Mac: change the output volume and remember it.
    public func setVolume(_ volume: Float) {
        player.volume = volume
        if !isDemo { settings.volume = volume }
    }

    /// The outline of the part of a song that is played, for the scrubber.
    public func waveform(for track: Track) async -> [Float]? {
        await waveforms.waveform(for: track).map { WaveformStore.visible($0, of: track) }
    }

    /// The outline of the whole file, trimmed or not.
    public func fullWaveform(for track: Track) async -> [Float]? {
        await waveforms.waveform(for: track)
    }

    /// Play only part of a song, from `start` to `end` seconds into its
    /// file; nil for either leaves that end alone. The file is not changed.
    @discardableResult
    public func setTrim(_ track: Track, start: TimeInterval?, end: TimeInterval?) -> Bool {
        let startMs = start.map { Int64(($0 * 1000).rounded()) }
        let endMs = end.map { Int64(($0 * 1000).rounded()) }
        let removing = startMs == nil && endMs == nil
        if isDemo {
            say(removing ? "Trim removed" : "Trimmed", symbol: "scissors")
            return true
        }
        do {
            guard try core.setTrim(trackId: track.id, startMs: startMs, endMs: endMs) else {
                notice = "That would leave less than a second of the song. Move the ends further apart."
                return false
            }
            say(removing ? "Trim removed" : "Trimmed", symbol: "scissors")
            return true
        } catch {
            notice = error.localizedDescription
            return false
        }
    }
}
