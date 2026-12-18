#if os(macOS)
import AVFoundation
import CoreBindings
import XCTest
@testable import CadenceKit

@MainActor
final class ImportTests: XCTestCase {
    private var library: URL!
    private var music: URL!
    private var model: AppModel!

    override func setUp() async throws {
        let base = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        library = base.appendingPathComponent("library")
        music = base.appendingPathComponent("music")
        try FileManager.default.createDirectory(at: music, withIntermediateDirectories: true)
        model = try AppModel(libraryDirectory: library, demo: true)
    }

    override func tearDown() async throws {
        try? FileManager.default.removeItem(at: library.deletingLastPathComponent())
    }

    /// A short WAV whose content depends on `pitch`, so each is a different song.
    @discardableResult
    private func wav(_ relative: String, pitch: Float) throws -> URL {
        let url = music.appendingPathComponent(relative)
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        let settings: [String: Any] = [
            AVFormatIDKey: kAudioFormatLinearPCM, AVSampleRateKey: 44_100.0, AVNumberOfChannelsKey: 1,
            AVLinearPCMBitDepthKey: 16, AVLinearPCMIsFloatKey: false, AVLinearPCMIsBigEndianKey: false,
        ]
        let frames: AVAudioFrameCount = 22_050
        let file = try AVAudioFile(forWriting: url, settings: settings)
        let buffer = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: frames))
        buffer.frameLength = frames
        let samples = try XCTUnwrap(buffer.floatChannelData)[0]
        for i in 0..<Int(frames) { samples[i] = 0.3 * sin(Float(i) * pitch) }
        try file.write(from: buffer)
        return url
    }

    private func finish() async throws -> ImportProgress {
        for _ in 0..<200 {
            if let progress = model.importProgress, progress.isFinished { return progress }
            try await Task.sleep(for: .milliseconds(50))
        }
        return try XCTUnwrap(model.importProgress, "the import never finished")
    }

    private func stored() throws -> [Track] {
        try model.core.tracks(sort: .title, limit: 1000, offset: 0)
    }

    func testAFolderOfMusicBecomesSongs() async throws {
        try wav("Artist - First.wav", pitch: 0.05)
        try wav("Album/Second.wav", pitch: 0.09)
        try wav("Album/Disc 2/Third.wav", pitch: 0.13)
        try Data("not music".utf8).write(to: music.appendingPathComponent("notes.txt"))

        model.importMusic(from: [music])
        let result = try await finish()

        XCTAssertEqual(result.total, 3)
        XCTAssertEqual(result.added, 3)
        XCTAssertEqual(result.done, 3)
        XCTAssertTrue(result.problems.isEmpty)
        XCTAssertFalse(result.wasCancelled)
        XCTAssertEqual(try stored().map(\.title).sorted(), ["First", "Second", "Third"])
        XCTAssertEqual(try stored().first { $0.title == "First" }?.artist, "Artist")
        // The originals stay where they were.
        XCTAssertTrue(FileManager.default.fileExists(atPath: music.appendingPathComponent("Artist - First.wav").path))
    }

    func testTheSameFileIsNotAddedTwiceAndBadFilesAreReported() async throws {
        let song = try wav("One.wav", pitch: 0.07)
        try FileManager.default.copyItem(at: song, to: music.appendingPathComponent("One copy.wav"))
        try Data(repeating: 7, count: 400).write(to: music.appendingPathComponent("Broken.mp3"))

        model.importMusic(from: [music])
        let result = try await finish()

        XCTAssertEqual(result.total, 3)
        XCTAssertEqual(result.added, 1)
        XCTAssertEqual(result.alreadyThere, 1)
        XCTAssertEqual(result.problems.count, 1)
        XCTAssertEqual(result.problems.first?.name, "Broken.mp3")
        XCTAssertFalse(result.problems.first?.reason.isEmpty ?? true)
        XCTAssertEqual(try stored().count, 1)
    }

    func testAFolderWithoutMusicSaysSo() async throws {
        try Data("hello".utf8).write(to: music.appendingPathComponent("readme.txt"))
        model.importMusic(from: [music])
        let result = try await finish()
        XCTAssertEqual(result.total, 0)
        XCTAssertEqual(result.summary, "No music found")
        XCTAssertEqual(try stored().count, 0)
    }

    func testFilesChosenWhileImportingJoinTheSameImport() async throws {
        let one = try wav("A.wav", pitch: 0.04)
        let two = try wav("B.wav", pitch: 0.06)
        model.importMusic(from: [one])
        model.importMusic(from: [two])
        let result = try await finish()
        XCTAssertEqual(result.added, 2)
        XCTAssertEqual(try stored().count, 2)
    }

    func testOpeningAFileImportsIt() async throws {
        let song = try wav("Opened.wav", pitch: 0.08)
        model.open(song)
        let result = try await finish()
        XCTAssertEqual(result.added, 1)
    }

    func testClosingTheResultsHidesThem() async throws {
        try wav("Done.wav", pitch: 0.05)
        model.importMusic(from: [music])
        _ = try await finish()
        model.dismissImport()
        XCTAssertNil(model.importProgress)
    }

    func testTheWindowOffersTheFormatsThatCanBeAdded() {
        XCTAssertTrue(ImportProgress().isLooking)
        XCTAssertEqual(ImportProgress(total: 3, done: 1).fraction ?? 0, 1.0 / 3, accuracy: 0.001)
        XCTAssertNil(ImportProgress().fraction)
        XCTAssertEqual(ImportProgress(total: 2, added: 1, alreadyThere: 1).summary, "1 song added, 1 already in your library")
    }
}
#endif
