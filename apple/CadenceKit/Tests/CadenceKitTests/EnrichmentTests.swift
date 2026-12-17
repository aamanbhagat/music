import CoreBindings
import XCTest
@testable import CadenceKit

final class VolumeLevelTests: XCTestCase {
    func testLoudSongsAreTurnedDownAndQuietOnesUp() {
        XCTAssertEqual(VolumeLevel.gainDB(lufs: -8, peak: 1.0), -8, accuracy: 0.001)
        // -20 LUFS wants +4 dB; a peak of 0.5 leaves room for about +5 dB.
        XCTAssertEqual(VolumeLevel.gainDB(lufs: -20, peak: 0.5), 4, accuracy: 0.001)
    }

    func testBoostStopsBeforeClipping() {
        // A peak of 0.8 leaves under 1 dB below the ceiling.
        let gain = VolumeLevel.gainDB(lufs: -30, peak: 0.8)
        XCTAssertEqual(gain, 20 * log10(VolumeLevel.ceiling / 0.8), accuracy: 0.001)
        XCTAssertLessThan(gain, 1)
    }

    func testLimitsAndUnmeasuredSongs() {
        XCTAssertEqual(VolumeLevel.gainDB(lufs: nil, peak: nil), 0)
        XCTAssertEqual(VolumeLevel.gainDB(lufs: -.infinity, peak: nil), 0)
        XCTAssertEqual(VolumeLevel.gainDB(lufs: -60, peak: nil), VolumeLevel.maxBoost)
        XCTAssertEqual(VolumeLevel.gainDB(lufs: 20, peak: nil), VolumeLevel.maxCut)
    }
}

final class LyricsChoiceTests: XCTestCase {
    private func found(_ seconds: Double, synced: String?) -> LyricsService.Found {
        LyricsService.Found(syncedLyrics: synced, plainLyrics: "words", instrumental: false, duration: seconds)
    }

    func testPrefersTimedLyricsOfTheRightLength() {
        let results = [found(200, synced: nil), found(400, synced: "[00:01.00]far"), found(201, synced: "[00:01.00]near")]
        XCTAssertEqual(LyricsService.best(of: results, seconds: 199)?.syncedLyrics, "[00:01.00]near")
    }

    func testIgnoresSongsOfAnotherLength() {
        XCTAssertNil(LyricsService.best(of: [found(260, synced: "[00:01.00]x")], seconds: 200))
        XCTAssertNil(LyricsService.best(of: [], seconds: 200))
        XCTAssertEqual(LyricsService.best(of: [found(202, synced: nil)], seconds: 200)?.plainLyrics, "words")
    }
}

final class LoudnessTests: XCTestCase {
    func testMeterThroughTheBindings() throws {
        // A 997 Hz sine at half scale in both channels reads about -6 LUFS.
        let rate = 48_000
        let meter = try LoudnessMeter(channels: 2, sampleRate: UInt32(rate))
        var samples = [Float]()
        for i in 0..<(rate * 3) {
            let v = Float(0.5 * sin(2 * Double.pi * 997 * Double(i) / Double(rate)))
            samples.append(v)
            samples.append(v)
        }
        meter.add(samples: samples)
        let result = try XCTUnwrap(meter.finish())
        XCTAssertEqual(result.lufs, -6.02, accuracy: 0.1)
        XCTAssertEqual(result.peak, 0.5, accuracy: 0.01)
    }

    func testSilenceHasNoLoudness() throws {
        let meter = try LoudnessMeter(channels: 1, sampleRate: 44_100)
        meter.add(samples: [Float](repeating: 0, count: 44_100))
        XCTAssertNil(meter.finish())
    }

    func testScannerMeasuresASongFile() throws {
        let url = try XCTUnwrap(Bundle.module.url(forResource: "tone", withExtension: "caf"))
        let result = try XCTUnwrap(LoudnessScanner.measure(url))
        XCTAssertTrue(result.lufs.isFinite)
        XCTAssertLessThan(result.lufs, 0)
        XCTAssertGreaterThan(result.peak, 0)
    }
}

final class EnrichmentBindingsTests: XCTestCase {
    func testStorageLimitIsKept() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: dir) }
        let core = try CadenceCore.open(libraryDir: dir.path)
        XCTAssertNil(try core.syncStorageLimit())
        try core.setSyncStorageLimit(bytes: 5_000_000_000)
        XCTAssertEqual(try core.syncStorageLimit(), 5_000_000_000)
        try core.setSyncStorageLimit(bytes: nil)
        XCTAssertNil(try core.syncStorageLimit())
        XCTAssertTrue(try core.tracksNeedingLyrics(limit: 10).isEmpty)
        XCTAssertTrue(try core.tracksNeedingLoudness(limit: 10).isEmpty)
    }
}
