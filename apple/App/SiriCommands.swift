import AppIntents
import CadenceKit

// What Siri, Spotlight and the Shortcuts app can ask Cadence to do. Each
// action hands straight over to `VoiceCommands` in CadenceKit, which does
// the work and returns the sentence Siri answers with.

/// A refusal Siri reads out as it is.
private struct Refusal: Error, CustomLocalizedStringResourceConvertible {
    let message: String
    var localizedStringResource: LocalizedStringResource { "\(message)" }
}

/// Run a command and turn its answer, or the reason it could not be done,
/// into something Siri can say.
@MainActor
private func answer(_ command: (VoiceCommands) throws -> String) throws -> IntentDialog {
    do {
        return IntentDialog(stringLiteral: try command(VoiceCommands()))
    } catch let problem as VoiceProblem {
        throw Refusal(message: problem.message)
    } catch {
        throw Refusal(message: "Cadence could not do that: \(error.localizedDescription)")
    }
}

// MARK: - Playlists and songs by name

struct PlaylistEntity: AppEntity {
    static let typeDisplayRepresentation: TypeDisplayRepresentation = "Playlist"
    static let defaultQuery = PlaylistQuery()

    let id: String
    let name: String
    let detail: String

    var displayRepresentation: DisplayRepresentation {
        DisplayRepresentation(title: "\(name)", subtitle: "\(detail)")
    }

    init(_ item: VoiceItem) {
        id = item.id
        name = item.title
        detail = item.subtitle
    }
}

struct PlaylistQuery: EntityStringQuery {
    @MainActor
    func entities(for identifiers: [String]) async throws -> [PlaylistEntity] {
        try VoiceCommands().playlists(ids: identifiers).map(PlaylistEntity.init)
    }

    @MainActor
    func entities(matching string: String) async throws -> [PlaylistEntity] {
        try VoiceCommands().playlists(matching: string).map(PlaylistEntity.init)
    }

    @MainActor
    func suggestedEntities() async throws -> [PlaylistEntity] {
        try VoiceCommands().playlists().map(PlaylistEntity.init)
    }
}

struct SongEntity: AppEntity {
    static let typeDisplayRepresentation: TypeDisplayRepresentation = "Song"
    static let defaultQuery = SongQuery()

    let id: String
    let title: String
    let artist: String

    var displayRepresentation: DisplayRepresentation {
        DisplayRepresentation(title: "\(title)", subtitle: "\(artist)")
    }

    init(_ item: VoiceItem) {
        id = item.id
        title = item.title
        artist = item.subtitle
    }
}

struct SongQuery: EntityStringQuery {
    @MainActor
    func entities(for identifiers: [String]) async throws -> [SongEntity] {
        try VoiceCommands().songs(ids: identifiers).map(SongEntity.init)
    }

    @MainActor
    func entities(matching string: String) async throws -> [SongEntity] {
        try VoiceCommands().songs(matching: string).map(SongEntity.init)
    }

    /// The songs Siri is taught by name. It only learns a limited number,
    /// so these are the most played and the newest.
    @MainActor
    func suggestedEntities() async throws -> [SongEntity] {
        try VoiceCommands().familiarSongs().map(SongEntity.init)
    }
}

// MARK: - Playback

struct PlayMusicIntent: AudioPlaybackIntent {
    static let title: LocalizedStringResource = "Play Music"
    static let description: IntentDescription? = IntentDescription("Carries on with the song that was playing. With nothing loaded, shuffles your library.")

    @MainActor
    func perform() async throws -> some IntentResult & ProvidesDialog {
        .result(dialog: try answer { try $0.resume() })
    }
}

struct PauseMusicIntent: AudioPlaybackIntent {
    static let title: LocalizedStringResource = "Pause Music"
    static let description: IntentDescription? = IntentDescription("Pauses Cadence.")

    @MainActor
    func perform() async throws -> some IntentResult & ProvidesDialog {
        .result(dialog: try answer { $0.pause() })
    }
}

struct NextSongIntent: AudioPlaybackIntent {
    static let title: LocalizedStringResource = "Skip to the Next Song"
    static let description: IntentDescription? = IntentDescription("Moves on to the next song in the queue.")

    @MainActor
    func perform() async throws -> some IntentResult & ProvidesDialog {
        .result(dialog: try answer { try $0.next() })
    }
}

struct PreviousSongIntent: AudioPlaybackIntent {
    static let title: LocalizedStringResource = "Go Back a Song"
    static let description: IntentDescription? = IntentDescription("Starts the song again, or goes to the one before it.")

    @MainActor
    func perform() async throws -> some IntentResult & ProvidesDialog {
        .result(dialog: try answer { try $0.previous() })
    }
}

struct ShuffleLibraryIntent: AudioPlaybackIntent {
    static let title: LocalizedStringResource = "Shuffle My Music"
    static let description: IntentDescription? = IntentDescription("Plays every song in your library in a random order.")

    @MainActor
    func perform() async throws -> some IntentResult & ProvidesDialog {
        .result(dialog: try answer { try $0.shuffleLibrary() })
    }
}

struct PlayFavouritesIntent: AudioPlaybackIntent {
    static let title: LocalizedStringResource = "Play My Favourites"
    static let description: IntentDescription? = IntentDescription("Plays the songs you gave a heart.")

    @Parameter(title: "Shuffle", default: true)
    var shuffle: Bool

    @MainActor
    func perform() async throws -> some IntentResult & ProvidesDialog {
        .result(dialog: try answer { try $0.playFavourites(shuffled: shuffle) })
    }
}

struct PlayPlaylistIntent: AudioPlaybackIntent {
    static let title: LocalizedStringResource = "Play a Playlist"
    static let description: IntentDescription? = IntentDescription("Plays one of your playlists.")

    @Parameter(title: "Playlist")
    var playlist: PlaylistEntity

    @Parameter(title: "Shuffle", default: false)
    var shuffle: Bool

    @MainActor
    func perform() async throws -> some IntentResult & ProvidesDialog {
        .result(dialog: try answer { try $0.play(playlist: playlist.id, shuffled: shuffle) })
    }
}

struct PlaySongIntent: AudioPlaybackIntent {
    static let title: LocalizedStringResource = "Play a Song"
    static let description: IntentDescription? = IntentDescription("Plays a song from your library, then carries on with the rest of it.")

    @Parameter(title: "Song")
    var song: SongEntity

    @MainActor
    func perform() async throws -> some IntentResult & ProvidesDialog {
        .result(dialog: try answer { try $0.play(song: song.id) })
    }
}

// MARK: - The current song

struct FavouriteSongIntent: AppIntent {
    static let title: LocalizedStringResource = "Favourite This Song"
    static let description: IntentDescription? = IntentDescription("Gives the song that is playing a heart.")

    @MainActor
    func perform() async throws -> some IntentResult & ProvidesDialog {
        .result(dialog: try answer { try $0.setFavourite(true) })
    }
}

struct NowPlayingIntent: AppIntent {
    static let title: LocalizedStringResource = "What Is Playing"
    static let description: IntentDescription? = IntentDescription("Says the name of the song that is playing.")

    @MainActor
    func perform() async throws -> some IntentResult & ProvidesDialog {
        .result(dialog: try answer { $0.nowPlaying() })
    }
}

// MARK: - For the Shortcuts app

struct SleepTimerIntent: AppIntent {
    static let title: LocalizedStringResource = "Set a Sleep Timer"
    static let description: IntentDescription? = IntentDescription("Pauses the music after some minutes. Zero turns the timer off.")

    @Parameter(title: "Minutes", default: 30, inclusiveRange: (0, 600))
    var minutes: Int

    @MainActor
    func perform() async throws -> some IntentResult & ProvidesDialog {
        .result(dialog: try answer { $0.sleep(afterMinutes: minutes) })
    }
}

enum ConcertSwitch: String, AppEnum {
    case on, off

    static let typeDisplayRepresentation: TypeDisplayRepresentation = "Concert Mode"
    static let caseDisplayRepresentations: [ConcertSwitch: DisplayRepresentation] = [
        .on: "on",
        .off: "off",
    ]
}

struct SetConcertModeIntent: AppIntent {
    static let title: LocalizedStringResource = "Turn Concert Mode On or Off"
    static let description: IntentDescription? = IntentDescription("Plays the music as if you were at a live show, with a room around it and a crowd that cheers between songs.")

    @Parameter(title: "Concert Mode", default: .on)
    var state: ConcertSwitch

    static var parameterSummary: some ParameterSummary {
        Summary("Turn concert mode \(\.$state)")
    }

    @MainActor
    func perform() async throws -> some IntentResult & ProvidesDialog {
        .result(dialog: try answer { $0.setConcert(on: state == .on) })
    }
}

struct AddLinkIntent: AppIntent {
    static let title: LocalizedStringResource = "Add a YouTube Link"
    static let description: IntentDescription? = IntentDescription("Saves the music behind a YouTube link. The Mac downloads it; an iPhone keeps the link for the Mac.")

    @Parameter(title: "Link")
    var link: URL

    @Parameter(title: "Whole Playlist", description: "For a link to a song inside a playlist: save every song in it.", default: false)
    var wholePlaylist: Bool

    @MainActor
    func perform() async throws -> some IntentResult & ProvidesDialog {
        .result(dialog: try answer { try $0.add(link: link.absoluteString, wholePlaylist: wholePlaylist) })
    }
}

// MARK: - What Siri understands without any setting up

struct CadenceShortcuts: AppShortcutsProvider {
    static let shortcutTileColor: ShortcutTileColor = .teal

    static var appShortcuts: [AppShortcut] {
        AppShortcut(
            intent: PlayMusicIntent(),
            phrases: [
                "Play \(.applicationName)",
                "Play music in \(.applicationName)",
                "Resume \(.applicationName)",
            ],
            shortTitle: "Play",
            systemImageName: "play.fill"
        )
        AppShortcut(
            intent: PauseMusicIntent(),
            phrases: [
                "Pause \(.applicationName)",
                "Stop \(.applicationName)",
            ],
            shortTitle: "Pause",
            systemImageName: "pause.fill"
        )
        AppShortcut(
            intent: NextSongIntent(),
            phrases: [
                "Next song in \(.applicationName)",
                "Skip this song in \(.applicationName)",
            ],
            shortTitle: "Next Song",
            systemImageName: "forward.fill"
        )
        AppShortcut(
            intent: PreviousSongIntent(),
            phrases: [
                "Previous song in \(.applicationName)",
                "Go back a song in \(.applicationName)",
            ],
            shortTitle: "Previous Song",
            systemImageName: "backward.fill"
        )
        AppShortcut(
            intent: ShuffleLibraryIntent(),
            phrases: [
                "Shuffle \(.applicationName)",
                "Shuffle my music in \(.applicationName)",
            ],
            shortTitle: "Shuffle Everything",
            systemImageName: "shuffle"
        )
        AppShortcut(
            intent: PlayFavouritesIntent(),
            phrases: [
                "Play my favourites in \(.applicationName)",
                "Play my favorites in \(.applicationName)",
            ],
            shortTitle: "Play Favourites",
            systemImageName: "heart.fill"
        )
        AppShortcut(
            intent: PlayPlaylistIntent(),
            phrases: [
                "Play \(\.$playlist) in \(.applicationName)",
                "Play my \(\.$playlist) playlist in \(.applicationName)",
            ],
            shortTitle: "Play a Playlist",
            systemImageName: "music.note.list"
        )
        AppShortcut(
            intent: PlaySongIntent(),
            phrases: [
                "Play the song \(\.$song) in \(.applicationName)",
                "Play \(\.$song) from \(.applicationName)",
            ],
            shortTitle: "Play a Song",
            systemImageName: "music.note"
        )
        AppShortcut(
            intent: FavouriteSongIntent(),
            phrases: [
                "Favourite this song in \(.applicationName)",
                "Favorite this song in \(.applicationName)",
                "I like this song in \(.applicationName)",
            ],
            shortTitle: "Favourite This Song",
            systemImageName: "heart"
        )
        AppShortcut(
            intent: SetConcertModeIntent(),
            phrases: [
                "Turn \(\.$state) concert mode in \(.applicationName)",
                "Turn concert mode \(\.$state) in \(.applicationName)",
            ],
            shortTitle: "Concert Mode",
            systemImageName: "music.mic"
        )
    }
}
