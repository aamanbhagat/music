#if os(macOS)
import AVFoundation
import CoreBindings
import XCTest
@testable import CadenceKit

@MainActor
final class ExportTests: XCTestCase {
    private var base: URL!
    private var model: AppModel!

    override func setUp() async throws {
        base = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: base.appendingPathComponent("music"), withIntermediateDirectories: true)
        model = try AppModel(libraryDirectory: base.appendingPathComponent("library"), demo: true)
    }

    override func tearDown() async throws {
        try? FileManager.default.removeItem(at: base)
    }

    /// Imports two short WAV songs and returns them as the library holds them.
    private func songs() async throws -> [Track] {
        let music = base.appendingPathComponent("music")
        for (name, pitch) in [("Mira - First.wav", Float(0.05)), ("Mira - Second.wav", 0.09)] {
            let settings: [String: Any] = [
                AVFormatIDKey: kAudioFormatLinearPCM, AVSampleRateKey: 44_100.0, AVNumberOfChannelsKey: 1,
                AVLinearPCMBitDepthKey: 16, AVLinearPCMIsFloatKey: false, AVLinearPCMIsBigEndianKey: false,
            ]
            let file = try AVAudioFile(forWriting: music.appendingPathComponent(name), settings: settings)
            let buffer = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: 22_050))
            buffer.frameLength = 22_050
            let samples = try XCTUnwrap(buffer.floatChannelData)[0]
            for i in 0..<22_050 { samples[i] = 0.3 * sin(Float(i) * pitch) }
            try file.write(from: buffer)
        }
        model.importMusic(from: [music])
        for _ in 0..<200 where model.importProgress?.isFinished != true {
            try await Task.sleep(for: .milliseconds(50))
        }
        let all = try model.core.tracks(sort: .title, limit: 100, offset: 0)
        XCTAssertEqual(all.count, 2)
        return all
    }

    private func finish() async throws -> ExportProgress {
        for _ in 0..<200 {
            if let progress = model.exportProgress, progress.isFinished { return progress }
            try await Task.sleep(for: .milliseconds(50))
        }
        return try XCTUnwrap(model.exportProgress, "the export never finished")
    }

    func testSongsGoIntoAFolderExactlyAsTheyAreKept() async throws {
        let all = try await songs()
        let folder = base.appendingPathComponent("backup")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)

        model.exportMusic(all, to: folder, asZip: false)
        let result = try await finish()

        XCTAssertEqual(result.written, 2)
        XCTAssertTrue(result.problems.isEmpty)
        XCTAssertEqual(result.result, folder)
        for track in all {
            let copy = folder.appendingPathComponent("Mira - \(track.title).wav")
            let kept = URL(fileURLWithPath: model.core.absolutePath(relPath: track.relPath))
            XCTAssertEqual(try Data(contentsOf: copy), try Data(contentsOf: kept))
        }
    }

    func testSongsGoIntoOneZip() async throws {
        let all = try await songs()
        let zip = base.appendingPathComponent("Backup.zip")

        model.exportMusic(all, to: zip, asZip: true)
        let result = try await finish()

        XCTAssertEqual(result.written, 2)
        XCTAssertEqual(result.summary, "2 songs")
        let bytes = try Data(contentsOf: zip)
        XCTAssertEqual(Array(bytes.prefix(2)), [0x50, 0x4B], "a zip starts with PK")
        let text = String(decoding: bytes, as: UTF8.self)
        XCTAssertTrue(text.contains("Cadence Music/Mira/First.wav"))
        XCTAssertTrue(text.contains("Cadence Music/Mira/Second.wav"))
        XCTAssertFalse(FileManager.default.fileExists(atPath: base.appendingPathComponent(".Backup.zip.part").path))
    }

    func testASongThatIsGoneIsReportedAndTheRestStillExport() async throws {
        let all = try await songs()
        try FileManager.default.removeItem(atPath: model.core.absolutePath(relPath: all[0].relPath))
        let zip = base.appendingPathComponent("Partial.zip")

        model.exportMusic(all, to: zip, asZip: true)
        let result = try await finish()

        XCTAssertEqual(result.written, 1)
        XCTAssertEqual(result.problems.count, 1)
        XCTAssertTrue(FileManager.default.fileExists(atPath: zip.path))
    }

    func testNothingIsLeftWhenNothingCouldBeExported() async throws {
        let all = try await songs()
        for track in all { try FileManager.default.removeItem(atPath: model.core.absolutePath(relPath: track.relPath)) }
        let zip = base.appendingPathComponent("Empty.zip")

        model.exportMusic(all, to: zip, asZip: true)
        let result = try await finish()

        XCTAssertEqual(result.written, 0)
        XCTAssertTrue(result.wasCancelled)
        XCTAssertFalse(FileManager.default.fileExists(atPath: zip.path))
        model.dismissExport()
        XCTAssertNil(model.exportProgress)
    }

    func testTheProgressTextSaysWhatHappened() {
        var progress = ExportProgress(total: 4, destination: "Backup.zip", asZip: true)
        progress.done = 1
        progress.written = 1
        XCTAssertEqual(progress.fraction ?? 0, 0.25, accuracy: 0.001)
        XCTAssertEqual(progress.summary, "1 song")
        progress.problems = [.init(name: "x", reason: "y")]
        XCTAssertEqual(progress.summary, "1 song, 1 skipped")
    }
}
#endif
