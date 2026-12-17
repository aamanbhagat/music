import AVFoundation
import CoreBindings
import XCTest
@testable import CadenceKit

@MainActor
final class ConcertTests: XCTestCase {
    func testOffMeansNothingIsChanged() {
        let chain = Concert(isOn: false, venue: .stadium, intensity: 1, crowd: 1).chain
        XCTAssertEqual(chain, Concert.Chain.off)
        XCTAssertFalse(chain.isActive)
        XCTAssertEqual(chain.roomMix, 0)
        XCTAssertEqual(chain.murmur, 0)
    }

    func testBiggerVenuesSoundBigger() {
        let chains = Venue.allCases.map { Concert(isOn: true, venue: $0, intensity: 1, crowd: 1).chain }
        for (smaller, bigger) in zip(chains, chains.dropFirst()) {
            XCTAssertGreaterThan(bigger.roomMix, smaller.roomMix)
            XCTAssertGreaterThan(bigger.echoDelay, smaller.echoDelay)
            XCTAssertGreaterThan(bigger.murmur, smaller.murmur)
            XCTAssertLessThan(bigger.tone[3], smaller.tone[3], "bigger rooms soak up more of the highs")
        }
    }

    func testIntensityScalesTheRoomAndKeepsHeadroom() {
        let faint = Concert(isOn: true, venue: .arena, intensity: 0.2).chain
        let full = Concert(isOn: true, venue: .arena, intensity: 1).chain
        XCTAssertLessThan(faint.roomMix, full.roomMix)
        XCTAssertLessThanOrEqual(full.headroom, faint.headroom)
        XCTAssertLessThan(full.headroom, 0, "a boosted sound needs room")
        XCTAssertEqual(full.tone.count, Concert.toneBands.count)
        XCTAssertEqual(Concert(isOn: true, intensity: 0).chain.roomMix, 0)
    }

    func testSettingsAreKeptInRange() {
        let wild = Concert(isOn: true, venue: .club, intensity: 7, crowd: -3)
        XCTAssertEqual(wild.intensity, 1)
        XCTAssertEqual(wild.crowd, 0)
        XCTAssertEqual(Concert(intensity: .nan, crowd: .infinity).intensity, 0.7)
        XCTAssertEqual(wild.chain.murmur, 0)
    }

    func testSavedSettingsComeBackAndDamagedOnesFallBack() throws {
        let saved = Concert(isOn: true, venue: .theatre, intensity: 0.4, crowd: 0.9)
        let again = try JSONDecoder().decode(Concert.self, from: JSONEncoder().encode(saved))
        XCTAssertEqual(again, saved)

        let odd = try JSONDecoder().decode(Concert.self, from: Data(#"{"isOn":true,"venue":"moon base"}"#.utf8))
        XCTAssertTrue(odd.isOn)
        XCTAssertEqual(odd.venue, .arena)
        XCTAssertEqual(odd.intensity, 0.7)
        XCTAssertEqual(try JSONDecoder().decode(Concert.self, from: Data("{}".utf8)), Concert())
    }

    func testSettingsRememberConcertMode() throws {
        let suite = "cadence-tests-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let settings = AppSettings(defaults: defaults)
        XCTAssertFalse(settings.concert.isOn)
        settings.concert = Concert(isOn: true, venue: .stadium, intensity: 0.5, crowd: 0.2)
        XCTAssertEqual(AppSettings(defaults: defaults).concert.venue, .stadium)
        XCTAssertTrue(AppSettings(defaults: defaults).concert.isOn)
    }

    // MARK: The crowd

    private func render(_ synth: CrowdSynth, seconds: Double) -> (left: [Float], right: [Float]) {
        let frames = Int(CrowdSynth.sampleRate * seconds)
        var left = [Float](repeating: 9, count: frames)
        var right = [Float](repeating: 9, count: frames)
        left.withUnsafeMutableBufferPointer { l in
            right.withUnsafeMutableBufferPointer { r in
                // In blocks, as the audio system asks for them.
                var done = 0
                while done < frames {
                    let count = min(512, frames - done)
                    synth.render(frames: count, left: l.baseAddress! + done, right: r.baseAddress! + done)
                    done += count
                }
            }
        }
        return (left, right)
    }

    private func level(_ samples: ArraySlice<Float>) -> Float {
        sqrt(samples.reduce(0) { $0 + $1 * $1 } / Float(max(samples.count, 1)))
    }

    func testASilentCrowdMakesNoSound() {
        let synth = CrowdSynth()
        synth.cheer(for: 3)
        let (left, right) = render(synth, seconds: 0.5)
        XCTAssertTrue(left.allSatisfy { $0 == 0 })
        XCTAssertTrue(right.allSatisfy { $0 == 0 })
    }

    func testTheMurmurIsQuietAndTheSameEveryTimeForASeed() {
        let first = CrowdSynth(seed: 7)
        first.murmur = 1
        let second = CrowdSynth(seed: 7)
        second.murmur = 1
        let a = render(first, seconds: 1)
        let b = render(second, seconds: 1)
        XCTAssertEqual(a.left, b.left)
        XCTAssertGreaterThan(level(a.left[24_000...]), 0.001)
        XCTAssertLessThan(level(a.left[24_000...]), 0.2)
        XCTAssertNotEqual(a.left, a.right, "the two ears hear different crowds")
    }

    func testApplauseSwellsThenFades() {
        let synth = CrowdSynth()
        synth.murmur = 0.5
        synth.applause = 1
        let quiet = render(synth, seconds: 0.5)
        synth.cheer(for: 3)
        let cheering = render(synth, seconds: 3)
        let after = render(synth, seconds: 12)

        let before = level(quiet.left[12_000...])
        let peak = level(cheering.left[Int(CrowdSynth.sampleRate * 0.6)..<Int(CrowdSynth.sampleRate * 1.0)])
        let end = level(after.left[(after.left.count - 24_000)...])
        XCTAssertGreaterThan(peak, before * 2, "applause should be clearly louder than the murmur")
        XCTAssertLessThan(end, peak / 2, "applause should die away")
    }

    func testTheCrowdNeverClipsOrBreaksDown() {
        let synth = CrowdSynth()
        synth.murmur = .infinity
        synth.applause = 99
        synth.cheer(for: 2)
        let (left, right) = render(synth, seconds: 2)
        for sample in left + right {
            XCTAssertTrue(sample.isFinite)
            XCTAssertLessThanOrEqual(abs(sample), 0.9)
        }
        XCTAssertEqual(CrowdSynth.envelope(at: -1, length: 3), 0)
        XCTAssertEqual(CrowdSynth.envelope(at: 0.6, length: 3), 1)
        XCTAssertLessThan(CrowdSynth.envelope(at: 30, length: 3), 0.001)
    }
}

@MainActor
final class ConcertPlaybackTests: XCTestCase {
    private var dir: URL!
    private var core: CadenceCore!

    override func setUp() async throws {
        dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        core = try CadenceCore.open(libraryDir: dir.path)
    }

    override func tearDown() async throws {
        try? FileManager.default.removeItem(at: dir)
    }

    private func song(_ name: String, channels: AVAudioChannelCount, rate: Double, seconds: Double) throws -> Track {
        let rel = "media/\(name).wav"
        let url = URL(fileURLWithPath: core.absolutePath(relPath: rel))
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        let settings: [String: Any] = [
            AVFormatIDKey: kAudioFormatLinearPCM, AVSampleRateKey: rate, AVNumberOfChannelsKey: channels,
            AVLinearPCMBitDepthKey: 16, AVLinearPCMIsFloatKey: false, AVLinearPCMIsBigEndianKey: false,
        ]
        let frames = AVAudioFrameCount(rate * seconds)
        do {
            let file = try AVAudioFile(forWriting: url, settings: settings)
            let buffer = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: frames))
            buffer.frameLength = frames
            try file.write(from: buffer)
        }
        return Track(
            id: name, title: name, artist: "Test", album: nil, albumArtist: nil, year: nil, trackNo: nil,
            durationMs: Int64(seconds * 1000), codec: "pcm", bitrateKbps: nil, sampleRateHz: Int32(rate), relPath: rel,
            fileBytes: 0, artRelPath: nil, favourite: false, playCount: 0, lastPlayedAt: nil, addedAt: 0,
            sourceUrl: nil, loudnessLufs: nil, peak: nil, lyricsAt: nil, trimStartMs: nil, trimEndMs: nil
        )
    }

    /// Songs of different shapes play through the concert chain, which is
    /// switched on and off, and its venue changed, while they play.
    func testTheConcertChainSurvivesSongsOfEveryShapeAndBeingSwitched() async throws {
        let songs = [
            try song("mono", channels: 1, rate: 44_100, seconds: 1.5),
            try song("stereo", channels: 2, rate: 48_000, seconds: 1.5),
            try song("low", channels: 2, rate: 22_050, seconds: 1.5),
        ]
        let player = PlayerEngine(core: core)
        player.volume = 0
        player.concert = Concert(isOn: true, venue: .arena, crowd: 1)
        player.play(songs)
        try XCTSkipUnless(player.isPlaying, "this machine has no sound output")
        defer { player.stop() }

        try await Task.sleep(for: .milliseconds(300))
        player.previewCrowd()
        for venue in Venue.allCases {
            player.concert = Concert(isOn: true, venue: venue, intensity: 0.9, crowd: 0.8)
            try await Task.sleep(for: .milliseconds(100))
        }
        player.concert = Concert(isOn: false)
        try await Task.sleep(for: .milliseconds(600))
        player.concert.isOn = true

        // Through to the other songs, whose formats differ.
        player.next()
        try await Task.sleep(for: .milliseconds(300))
        player.next()
        try await Task.sleep(for: .milliseconds(300))
        XCTAssertEqual(player.current?.title, "low")
        XCTAssertTrue(player.isPlaying)
        XCTAssertGreaterThan(player.livePosition(), 0.1)
    }
}
