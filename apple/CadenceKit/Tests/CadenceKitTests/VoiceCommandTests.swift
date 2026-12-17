import AVFoundation
import CoreBindings
import XCTest
@testable import CadenceKit

@MainActor
final class VoiceCommandTests: XCTestCase {
    private var dir: URL!
    private var model: AppModel!

    override func setUp() async throws {
        dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        model = try AppModel(libraryDirectory: dir, demo: true)
    }

    override func tearDown() async throws {
        model.player.stop()
        try? FileManager.default.removeItem(at: dir)
    }

    /// Three silent songs on disk, the second one a favourite, and a
    /// playlist holding the first two.
    private func fill() throws {
        let songs = try ["Amber", "Birch", "Cedar"].enumerated().map { index, name in
            let rel = "media/\(name).wav"
            let url = URL(fileURLWithPath: model.core.absolutePath(relPath: rel))
            try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            let settings: [String: Any] = [
                AVFormatIDKey: kAudioFormatLinearPCM, AVSampleRateKey: 44_100.0, AVNumberOfChannelsKey: 1,
                AVLinearPCMBitDepthKey: 16, AVLinearPCMIsFloatKey: false, AVLinearPCMIsBigEndianKey: false,
            ]
            do {
                let file = try AVAudioFile(forWriting: url, settings: settings)
                let buffer = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: 44_100))
                buffer.frameLength = 44_100
                try file.write(from: buffer)
            }
            return Track(
                id: name, title: name, artist: "The Trees", album: nil, albumArtist: nil, year: nil, trackNo: nil,
                durationMs: 1_000, codec: "pcm", bitrateKbps: nil, sampleRateHz: 44_100, relPath: rel,
                fileBytes: 88_244, artRelPath: nil, favourite: index == 1, playCount: Int64(index), lastPlayedAt: nil,
                addedAt: 0, sourceUrl: nil, loudnessLufs: nil, peak: nil, lyricsAt: nil, trimStartMs: nil, trimEndMs: nil
            )
        }
        model.install(demo: DemoContent(
            tracks: songs, recentlyPlayed: [], mostPlayed: songs.reversed(), favourites: songs.filter(\.favourite),
            albums: [], artists: [],
            playlists: [
                Playlist(id: "p1", name: "Late drives", createdAt: 0, updatedAt: 0, sourceUrl: nil, followed: false, trackCount: 2, pendingCount: 0),
                Playlist(id: "p2", name: "Empty", createdAt: 0, updatedAt: 0, sourceUrl: nil, followed: false, trackCount: 0, pendingCount: 0),
            ],
            stats: LibraryStats(trackCount: 3, playlistCount: 2, totalBytes: 0, totalDurationMs: 3_000, totalPlays: 0, totalMsPlayed: 0),
            jobs: [], progress: [:],
            lyrics: LyricsInfo(lines: [], plain: nil, instrumental: false, source: nil)
        ))
    }

    func testAnEmptyLibrarySaysSo() {
        let voice = VoiceCommands(model: model)
        XCTAssertThrowsError(try voice.resume()) { XCTAssertEqual($0 as? VoiceProblem, .emptyLibrary) }
        XCTAssertThrowsError(try voice.shuffleLibrary()) { XCTAssertEqual($0 as? VoiceProblem, .emptyLibrary) }
        XCTAssertThrowsError(try voice.next()) { XCTAssertEqual($0 as? VoiceProblem, .nothingPlaying) }
        XCTAssertThrowsError(try voice.setFavourite()) { XCTAssertEqual($0 as? VoiceProblem, .nothingPlaying) }
        XCTAssertThrowsError(try voice.playFavourites())
        XCTAssertEqual(voice.nowPlaying(), "Nothing is playing in Cadence.")
        XCTAssertEqual(voice.pause(), "Paused.")
        XCTAssertEqual(try voice.playlists(), [])
    }

    func testPlayingByName() throws {
        try fill()
        let voice = VoiceCommands(model: model)
        let player = model.player
        player.volume = 0

        XCTAssertEqual(try voice.play(song: "Birch"), "Playing Birch by The Trees.")
        XCTAssertEqual(player.current?.title, "Birch")
        XCTAssertEqual(player.queue.count, 3, "the rest of the library follows the song")
        XCTAssertEqual(voice.pause(), "Paused.")
        XCTAssertEqual(voice.nowPlaying(), "Birch by The Trees is paused.")
        XCTAssertEqual(try voice.setFavourite(), "Added Birch to your favourites.")
        XCTAssertThrowsError(try voice.play(song: "Willow"))

        XCTAssertEqual(try voice.play(playlist: "p1"), "Playing Late drives.")
        XCTAssertEqual(player.queue.map(\.title), ["Amber", "Birch"])
        XCTAssertEqual(player.current?.title, "Amber")
        XCTAssertFalse(player.shuffle)
        XCTAssertEqual(try voice.next(), "Playing Birch by The Trees.")
        XCTAssertEqual(try voice.play(playlist: "p1", shuffled: true), "Shuffling Late drives.")
        XCTAssertTrue(player.shuffle)
        XCTAssertThrowsError(try voice.play(playlist: "p2")) {
            XCTAssertEqual(($0 as? VoiceProblem)?.message, "Empty has no songs on this device yet.")
        }
        XCTAssertThrowsError(try voice.play(playlist: "gone"))

        XCTAssertEqual(try voice.playFavourites(), "Playing your favourite song.")
        XCTAssertEqual(player.queue.map(\.title), ["Birch"])
        XCTAssertEqual(try voice.shuffleLibrary(), "Shuffling 3 songs.")
        XCTAssertEqual(player.queue.count, 3)
        _ = voice.pause()
    }

    func testResumingCarriesOnWithTheSameSong() throws {
        try fill()
        let voice = VoiceCommands(model: model)
        model.player.volume = 0
        model.player.prepare(model.tracks, startingAt: 2)
        XCTAssertEqual(try voice.resume(), "Playing Cedar by The Trees.")
        XCTAssertEqual(model.player.queue.map(\.title), ["Amber", "Birch", "Cedar"])
        _ = voice.pause()
    }

    func testLookingUpNames() throws {
        try fill()
        let voice = VoiceCommands(model: model)
        XCTAssertEqual(try voice.playlists().map(\.title), ["Late drives", "Empty"])
        XCTAssertEqual(try voice.playlists(matching: "late").map(\.id), ["p1"])
        XCTAssertEqual(try voice.playlists(ids: ["p2", "nope"]).map(\.title), ["Empty"])
        XCTAssertEqual(try voice.playlists().first?.subtitle, "2 songs")
        XCTAssertEqual(try voice.songs(matching: "ced"), [VoiceItem(id: "Cedar", title: "Cedar", subtitle: "The Trees")])
        XCTAssertEqual(try voice.songs(ids: ["Amber", "nope", "Cedar"]).map(\.title), ["Amber", "Cedar"])
        // Most played first, and nothing twice.
        XCTAssertEqual(try voice.familiarSongs().map(\.title), ["Cedar", "Birch", "Amber"])
        XCTAssertEqual(try voice.familiarSongs(limit: 2).count, 2)
    }

    func testTheSleepTimerAndLinks() {
        let voice = VoiceCommands(model: model)
        XCTAssertEqual(voice.sleep(afterMinutes: 30), "Cadence will pause in 30 minutes.")
        XCTAssertNotNil(model.player.sleepDeadline)
        XCTAssertEqual(voice.sleep(afterMinutes: 1), "Cadence will pause in 1 minute.")
        XCTAssertEqual(voice.sleep(afterMinutes: 0), "The sleep timer is off.")
        XCTAssertNil(model.player.sleepDeadline)

        XCTAssertThrowsError(try voice.add(link: "https://example.com/watch?v=dQw4w9WgXcQ")) {
            XCTAssertEqual(($0 as? VoiceProblem)?.message, "That is not a YouTube link.")
        }
        XCTAssertThrowsError(try voice.add(link: "not a link"))
    }
}
