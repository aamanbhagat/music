import CoreBindings
import Foundation

/// A song or playlist as Siri and Shortcuts see it.
public struct VoiceItem: Identifiable, Hashable, Sendable {
    public var id: String
    public var title: String
    public var subtitle: String

    public init(id: String, title: String, subtitle: String) {
        self.id = id
        self.title = title
        self.subtitle = subtitle
    }
}

/// Something that could not be done, in words Siri can say.
public struct VoiceProblem: LocalizedError, Equatable {
    public var message: String
    public var errorDescription: String? { message }

    static let emptyLibrary = VoiceProblem(message: "There is no music in Cadence yet. Add a YouTube link first.")
    static let nothingPlaying = VoiceProblem(message: "Nothing is playing in Cadence.")
}

/// Everything Siri and the Shortcuts app can ask of Cadence. The app's
/// intents are thin wrappers over this; each command returns the sentence
/// Siri answers with.
@MainActor
public struct VoiceCommands {
    let model: AppModel

    /// The commands for the open library, opening it if the app was
    /// started just to answer Siri.
    public init() throws {
        model = try SharedModel.opened()
    }

    init(model: AppModel) {
        self.model = model
    }

    private var player: PlayerEngine { model.player }
    private var core: CadenceCore { model.core }

    // The demo keeps its made-up songs in the model, not in the library.

    private func library() throws -> [Track] {
        try model.isDemo ? model.tracks : core.tracks(sort: .title, limit: 100_000, offset: 0)
    }

    private func favouriteSongs() throws -> [Track] {
        try model.isDemo ? model.favourites : core.favourites()
    }

    private func allPlaylists() throws -> [Playlist] {
        try model.isDemo ? model.playlists : core.playlists()
    }

    private func songs(in playlist: Playlist) throws -> [Track] {
        if model.isDemo { return Array(model.tracks.prefix(Int(playlist.trackCount))) }
        return try core.playlistTracks(playlistId: playlist.id)
    }

    private func song(_ id: String) throws -> Track? {
        if model.isDemo { return model.tracks.first { $0.id == id } }
        return try core.track(id: id)
    }

    private static func named(_ track: Track) -> String {
        "\(track.title) by \(track.artist)"
    }

    private func playing() -> String {
        player.current.map { "Playing \(Self.named($0))." } ?? "Playing."
    }

    // MARK: Playback

    /// Carry on with the song that was playing; with nothing loaded,
    /// shuffle the whole library.
    public func resume() throws -> String {
        if player.current != nil {
            player.resume()
            return playing()
        }
        return try shuffleLibrary()
    }

    public func pause() -> String {
        player.pause()
        return "Paused."
    }

    public func next() throws -> String {
        guard player.current != nil else { throw VoiceProblem.nothingPlaying }
        player.next()
        return playing()
    }

    public func previous() throws -> String {
        guard player.current != nil else { throw VoiceProblem.nothingPlaying }
        player.previous()
        return playing()
    }

    public func shuffleLibrary() throws -> String {
        let all = try library()
        guard !all.isEmpty else { throw VoiceProblem.emptyLibrary }
        player.playShuffled(all)
        return "Shuffling \(Format.songCount(Int64(all.count)))."
    }

    public func playFavourites(shuffled: Bool = true) throws -> String {
        let favourites = try favouriteSongs()
        guard !favourites.isEmpty else {
            throw VoiceProblem(message: "You have no favourites yet. Tap the heart on a song to add one.")
        }
        start(favourites, shuffled: shuffled)
        return favourites.count == 1 ? "Playing your favourite song." : "Playing your \(favourites.count) favourites."
    }

    public func play(playlist id: String, shuffled: Bool = false) throws -> String {
        guard let playlist = try allPlaylists().first(where: { $0.id == id }) else {
            throw VoiceProblem(message: "That playlist is no longer in Cadence.")
        }
        let tracks = try songs(in: playlist)
        guard !tracks.isEmpty else {
            throw VoiceProblem(message: "\(playlist.name) has no songs on this device yet.")
        }
        start(tracks, shuffled: shuffled)
        return shuffled ? "Shuffling \(playlist.name)." : "Playing \(playlist.name)."
    }

    /// Play one song, followed by the rest of the library in a shuffle so
    /// the music does not stop after it.
    public func play(song id: String) throws -> String {
        guard let track = try song(id) else {
            throw VoiceProblem(message: "That song is no longer in Cadence.")
        }
        var rest = try library().filter { $0.id != id }
        rest.shuffle()
        player.shuffle = false
        player.play([track] + rest)
        return "Playing \(Self.named(track))."
    }

    private func start(_ tracks: [Track], shuffled: Bool) {
        if shuffled {
            player.playShuffled(tracks)
        } else {
            player.shuffle = false
            player.play(tracks)
        }
    }

    // MARK: Concert mode

    /// Turn concert mode on or off.
    public func setConcert(on: Bool) -> String {
        var concert = player.concert
        concert.isOn = on
        model.setConcert(concert)
        return on ? "Concert mode is on. You are in the \(concert.venue.name.lowercased())." : "Concert mode is off."
    }

    // MARK: The current song

    public func nowPlaying() -> String {
        guard let track = player.current else { return VoiceProblem.nothingPlaying.message }
        return player.isPlaying ? "This is \(Self.named(track))." : "\(Self.named(track)) is paused."
    }

    /// Add the current song to the favourites (or take it out again).
    public func setFavourite(_ favourite: Bool = true) throws -> String {
        guard let track = player.current else { throw VoiceProblem.nothingPlaying }
        if !model.isDemo { try core.setFavourite(trackId: track.id, favourite: favourite) }
        return favourite ? "Added \(track.title) to your favourites." : "Removed \(track.title) from your favourites."
    }

    /// Pause after some minutes; zero or less turns the timer off.
    public func sleep(afterMinutes minutes: Int) -> String {
        guard minutes > 0 else {
            player.sleep(after: nil)
            return "The sleep timer is off."
        }
        player.sleep(after: TimeInterval(minutes) * 60)
        return minutes == 1 ? "Cadence will pause in 1 minute." : "Cadence will pause in \(minutes) minutes."
    }

    // MARK: Adding music

    /// Save the music behind a YouTube link: downloaded on the Mac, kept
    /// for the Mac on iPhone.
    public func add(link: String, wholePlaylist: Bool = false) throws -> String {
        let text = link.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let url = URL(string: text), let host = url.host?.lowercased(),
              host == "youtu.be" || host.hasSuffix("youtube.com")
        else {
            throw VoiceProblem(message: "That is not a YouTube link.")
        }
        model.addLink(text, wholePlaylist: wholePlaylist)
        #if os(iOS)
        return "Saved for your Mac. It downloads the next time the two sync."
        #else
        return "Added to downloads."
        #endif
    }

    // MARK: Looking things up

    public func playlists(matching text: String? = nil) throws -> [VoiceItem] {
        try allPlaylists()
            .filter { playlist in
                guard let text, !text.isEmpty else { return true }
                return playlist.name.localizedCaseInsensitiveContains(text)
            }
            .map(Self.item)
    }

    public func playlists(ids: [String]) throws -> [VoiceItem] {
        let wanted = Set(ids)
        return try allPlaylists().filter { wanted.contains($0.id) }.map(Self.item)
    }

    public func songs(matching text: String) throws -> [VoiceItem] {
        if model.isDemo {
            return model.tracks
                .filter { $0.title.localizedCaseInsensitiveContains(text) || $0.artist.localizedCaseInsensitiveContains(text) }
                .map(Self.item)
        }
        return try core.search(query: text, limit: 25).map(Self.item)
    }

    public func songs(ids: [String]) throws -> [VoiceItem] {
        try ids.compactMap { try song($0) }.map(Self.item)
    }

    /// The songs Siri is taught by name: the most played, then the newest.
    /// Siri only learns a limited number, so the whole library is not sent.
    public func familiarSongs(limit: Int = 150) throws -> [VoiceItem] {
        var seen = Set<String>()
        let played: [Track], recent: [Track]
        if model.isDemo {
            played = model.mostPlayed
            recent = model.tracks
        } else {
            played = try core.tracks(sort: .mostPlayed, limit: Int64(limit), offset: 0).filter { $0.playCount > 0 }
            recent = try core.tracks(sort: .recentlyAdded, limit: Int64(limit), offset: 0)
        }
        return (played + recent)
            .filter { seen.insert($0.id).inserted }
            .prefix(limit)
            .map(Self.item)
    }

    private static func item(_ playlist: Playlist) -> VoiceItem {
        VoiceItem(id: playlist.id, title: playlist.name, subtitle: Format.songCount(playlist.trackCount))
    }

    private static func item(_ track: Track) -> VoiceItem {
        VoiceItem(id: track.id, title: track.title, subtitle: track.artist)
    }
}
