import AVFoundation
import CoreBindings
import XCTest
@testable import CadenceKit

final class EqualiserTests: XCTestCase {
    func testGainsAreAlwaysTenAndInRange() {
        XCTAssertEqual(Equaliser.fitted([]).count, 10)
        XCTAssertEqual(Equaliser.fitted([20, -20, .nan, 3]), [12, -12, 0, 3, 0, 0, 0, 0, 0, 0])
        XCTAssertEqual(Equaliser(gains: [Float](repeating: 1, count: 14)).gains.count, 10)

        var eq = Equaliser()
        eq.set(band: 2, to: 40)
        eq.set(band: 99, to: 5)
        XCTAssertEqual(eq.gains[2], 12)
        XCTAssertEqual(eq.gains.count, 10)
    }

    func testHeadroomMatchesTheLargestBoost() {
        XCTAssertEqual(Equaliser(isOn: true, gains: [0, 4, 0, 7.5, -9]).headroom, -7.5)
        XCTAssertEqual(Equaliser(isOn: true, gains: [-3, -6]).headroom, 0, "cuts need no room")
        XCTAssertEqual(Equaliser(isOn: false, gains: [9]).headroom, 0, "off changes nothing")
        XCTAssertEqual(Equaliser(isOn: false, gains: [9]).applied, Equaliser.flat)
    }

    func testPresets() throws {
        XCTAssertEqual(Equaliser().preset?.name, "Flat")
        XCTAssertTrue(Equaliser().isFlat)
        let rock = try XCTUnwrap(Equaliser.Preset.all.first { $0.name == "Rock" })
        var eq = Equaliser(isOn: true, gains: rock.gains)
        XCTAssertEqual(eq.preset, rock)
        eq.set(band: 4, to: 2.5)
        XCTAssertNil(eq.preset, "a changed curve is the listener's own")

        let names = Equaliser.Preset.all.map(\.name)
        XCTAssertEqual(Set(names).count, names.count)
        for preset in Equaliser.Preset.all {
            XCTAssertEqual(preset.gains, Equaliser.fitted(preset.gains), preset.name)
        }
    }

    func testLabels() {
        XCTAssertEqual(Equaliser.label(forBand: 0), "32")
        XCTAssertEqual(Equaliser.label(forBand: 5), "1k")
        XCTAssertEqual(Equaliser.label(forBand: 9), "16k")
        XCTAssertEqual(Equaliser.label(forBand: 10), "")
        XCTAssertEqual(EqualiserGraph.decibels(0), "0 dB")
        XCTAssertEqual(EqualiserGraph.decibels(6), "+6 dB")
        XCTAssertEqual(EqualiserGraph.decibels(-2.5), "-2.5 dB")
    }

    @MainActor
    func testSettingsRememberTheEqualiserAndVolume() throws {
        let suite = "cadence-tests-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }

        let settings = AppSettings(defaults: defaults)
        XCTAssertEqual(settings.equaliser, Equaliser())
        XCTAssertEqual(settings.volume, 1)
        settings.equaliser = Equaliser(isOn: true, gains: [3, 0, -4.5])
        settings.volume = 0.4

        let again = AppSettings(defaults: defaults)
        XCTAssertTrue(again.equaliser.isOn)
        XCTAssertEqual(Array(again.equaliser.gains.prefix(3)), [3, 0, -4.5])
        XCTAssertEqual(again.volume, 0.4)
    }
}

final class WaveformTests: XCTestCase {
    func testHeightsAreRelativeToTheLoudestBar() {
        // Mean squares of 1, 0.25 and 0: levels 1, 0.5, 0; shown as their square roots.
        let heights = WaveformStore.heights(sumOfSquares: [4, 1, 0, 0], counts: [4, 4, 4, 0])
        XCTAssertEqual(heights[0], 1, accuracy: 0.0001)
        XCTAssertEqual(heights[1], Float(0.5.squareRoot()), accuracy: 0.0001)
        XCTAssertEqual(heights[2], 0)
        XCTAssertEqual(heights[3], 0)
        XCTAssertEqual(WaveformStore.heights(sumOfSquares: [0, 0], counts: [5, 5]), [0, 0])
    }

    func testScrubberBarsAverageTheOutline() {
        let outline: [Float] = [1, 1, 0.5, 0.5, 0.2, 0.2, 0, 0]
        XCTAssertEqual(WaveformScrubber.level(at: 0, of: 4, in: outline), 1)
        XCTAssertEqual(WaveformScrubber.level(at: 1, of: 4, in: outline), 0.5)
        XCTAssertEqual(WaveformScrubber.level(at: 3, of: 4, in: outline), 0.06, "silence still shows a dot")
        // More bars than outline points repeats them rather than running off the end.
        XCTAssertEqual(WaveformScrubber.level(at: 15, of: 16, in: outline), 0.06)
        XCTAssertEqual(WaveformScrubber.level(at: 0, of: 16, in: outline), 1)
        XCTAssertEqual(WaveformScrubber.level(at: 3, of: 10, in: nil), 0.12)
        XCTAssertEqual(WaveformScrubber.level(at: 0, of: 10, in: []), 0.12)
    }

    func testScannerDrawsTheSong() throws {
        let url = try XCTUnwrap(Bundle.module.url(forResource: "tone", withExtension: "caf"))
        let scan = try XCTUnwrap(AudioScanner.scan(url, measureLoudness: false))
        XCTAssertNil(scan.loudness)
        XCTAssertEqual(scan.waveform.count, WaveformStore.barCount)
        XCTAssertEqual(scan.waveform.max() ?? 0, 1, accuracy: 0.0001)
        XCTAssertTrue(scan.waveform.allSatisfy { (0...1).contains($0) })
    }

    func testOutlinesAreKeptBetweenRuns() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: dir) }
        let core = try CadenceCore.open(libraryDir: dir.path)
        let bars = (0..<WaveformStore.barCount).map { Float($0) / Float(WaveformStore.barCount - 1) }

        let store = WaveformStore(core: core)
        XCTAssertNil(store.cached("song"))
        store.save([0.5], for: "song")
        XCTAssertNil(store.cached("song"), "a wrong-sized outline is not kept")
        store.save(bars, for: "song")

        let later = try XCTUnwrap(WaveformStore(core: core).cached("song"))
        XCTAssertEqual(later.count, bars.count)
        for (stored, original) in zip(later, bars) {
            XCTAssertEqual(stored, original, accuracy: 1.0 / 255)
        }
    }
}

@MainActor
final class QueueTests: XCTestCase {
    private var dir: URL!
    private var core: CadenceCore!

    override func setUp() async throws {
        dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        core = try CadenceCore.open(libraryDir: dir.path)
    }

    override func tearDown() async throws {
        try? FileManager.default.removeItem(at: dir)
    }

    /// Five short songs, A to E.
    private func songs(seconds: Double = 1) throws -> [Track] {
        let frames = AVAudioFrameCount(44_100 * seconds)
        return try ["A", "B", "C", "D", "E"].map { name in
            let rel = "media/\(name).wav"
            let url = URL(fileURLWithPath: core.absolutePath(relPath: rel))
            try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            let settings: [String: Any] = [
                AVFormatIDKey: kAudioFormatLinearPCM, AVSampleRateKey: 44_100.0, AVNumberOfChannelsKey: 1,
                AVLinearPCMBitDepthKey: 16, AVLinearPCMIsFloatKey: false, AVLinearPCMIsBigEndianKey: false,
            ]
            do {
                let file = try AVAudioFile(forWriting: url, settings: settings)
                let buffer = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: frames))
                buffer.frameLength = frames
                try file.write(from: buffer)
            }
            return Track(
                id: name, title: name, artist: "Test", album: nil, albumArtist: nil, year: nil, trackNo: nil,
                durationMs: Int64(seconds * 1000), codec: "pcm", bitrateKbps: nil, sampleRateHz: 44_100, relPath: rel,
                fileBytes: 88_244, artRelPath: nil, favourite: false, playCount: 0, lastPlayedAt: nil, addedAt: 0,
                sourceUrl: nil, loudnessLufs: nil, peak: nil, lyricsAt: nil
            )
        }
    }

    private func titles(_ tracks: [Track]) -> String {
        tracks.map(\.title).joined()
    }

    func testLoadingAQueueDoesNotStartIt() throws {
        let player = PlayerEngine(core: core)
        player.prepare(try songs(), startingAt: 1)
        XCTAssertEqual(player.current?.title, "B")
        XCTAssertFalse(player.isPlaying)
        XCTAssertEqual(player.duration, 1, accuracy: 0.001)
        XCTAssertEqual(titles(player.upNext), "CDE")
    }

    func testReorderingWhatPlaysNext() throws {
        let player = PlayerEngine(core: core)
        player.prepare(try songs())
        XCTAssertEqual(titles(player.upNext), "BCDE")

        // The same meaning as a list's drag: "to offset" counts before the move.
        player.moveUpNext(fromOffsets: IndexSet(integer: 0), toOffset: 3)
        XCTAssertEqual(titles(player.upNext), "CDBE")
        player.moveUpNext(fromOffsets: IndexSet(integer: 3), toOffset: 0)
        XCTAssertEqual(titles(player.upNext), "ECDB")
        player.moveUpNext(fromOffsets: IndexSet([0, 2]), toOffset: 4)
        XCTAssertEqual(titles(player.upNext), "CBED")
        player.moveUpNext(fromOffsets: IndexSet(integer: 9), toOffset: 0)
        XCTAssertEqual(titles(player.upNext), "CBED", "an offset outside the list changes nothing")
        XCTAssertEqual(player.current?.title, "A")
    }

    func testRemovingFromWhatPlaysNext() throws {
        let player = PlayerEngine(core: core)
        player.prepare(try songs(), startingAt: 1)
        player.removeUpNext(atOffsets: IndexSet([0, 2]))
        XCTAssertEqual(titles(player.upNext), "D")
        XCTAssertEqual(player.current?.title, "B")
        XCTAssertEqual(titles(player.queue), "ABD")

        player.clearUpNext()
        XCTAssertTrue(player.upNext.isEmpty)
        XCTAssertEqual(player.current?.title, "B")
    }

    func testPlayNextAndLater() throws {
        let all = try songs()
        let player = PlayerEngine(core: core)
        player.prepare(Array(all.prefix(3)))
        player.playLater(all[3])
        player.playNext(all[4])
        XCTAssertEqual(titles(player.upNext), "EBCD")
    }

    func testSeekingWhilePaused() throws {
        let player = PlayerEngine(core: core)
        player.prepare(try songs())
        player.seek(to: 0.5)
        XCTAssertEqual(player.position, 0.5, accuracy: 0.01)
        XCTAssertEqual(player.livePosition(), 0.5, accuracy: 0.01)
        player.skip(by: 10)
        XCTAssertEqual(player.position, 1, accuracy: 0.01, "never past the end")
        player.skip(by: -10)
        XCTAssertEqual(player.position, 0, accuracy: 0.01)
    }

    /// Plays two real (silent) songs through the sound output and checks
    /// that the second takes over without the player being restarted.
    func testSongsFollowEachOtherWithoutAGap() async throws {
        let all = try songs(seconds: 2)
        let player = PlayerEngine(core: core)
        player.volume = 0
        player.play(Array(all.prefix(2)))
        try XCTSkipUnless(player.isPlaying, "this machine has no sound output")
        defer { player.stop() }

        for _ in 0..<60 where player.gaplessHandovers == 0 {
            try await Task.sleep(for: .milliseconds(100))
        }
        XCTAssertEqual(player.gaplessHandovers, 1, "the second song was not lined up behind the first")
        XCTAssertEqual(player.current?.title, "B")
        XCTAssertTrue(player.isPlaying)

        // The clock starts again from the top of the new song.
        try await Task.sleep(for: .milliseconds(400))
        XCTAssertGreaterThan(player.livePosition(), 0.1)
        XCTAssertLessThan(player.livePosition(), 1.6)
        XCTAssertEqual(player.duration, 2, accuracy: 0.001)
    }

    func testASongThatCannotBeReadIsSkipped() throws {
        var all = try songs()
        all[1].relPath = "media/missing.wav"
        let player = PlayerEngine(core: core)
        player.prepare(all, startingAt: 1)
        XCTAssertEqual(player.current?.title, "C")
    }
}

final class JobActionTests: XCTestCase {
    func testRetryAndRemoveThroughTheBindings() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: dir) }
        let core = try CadenceCore.open(libraryDir: dir.path)
        XCTAssertFalse(try core.removeJob(jobId: "no-such-job"))
        XCTAssertNoThrow(try core.retryJob(jobId: "no-such-job"))
    }
}

final class FlowLayoutTests: XCTestCase {
    func testChipsWrapOntoNewRows() {
        let chip = CGSize(width: 40, height: 20)
        let placed = FlowLayout.arrange(sizes: [chip, chip, chip], width: 100, spacing: 10)
        XCTAssertEqual(placed.points, [CGPoint(x: 0, y: 0), CGPoint(x: 50, y: 0), CGPoint(x: 0, y: 30)])
        XCTAssertEqual(placed.width, 90)
        XCTAssertEqual(placed.height, 50)
    }

    func testAChipWiderThanTheRowStillGetsAPlace() {
        let placed = FlowLayout.arrange(sizes: [CGSize(width: 300, height: 20), CGSize(width: 40, height: 20)], width: 100, spacing: 8)
        XCTAssertEqual(placed.points, [CGPoint(x: 0, y: 0), CGPoint(x: 0, y: 28)])
        XCTAssertEqual(FlowLayout.arrange(sizes: [], width: 100, spacing: 8).height, 0)
    }
}
