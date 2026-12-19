import AVFoundation
import CoreBindings
import XCTest
@testable import CadenceKit

@MainActor
final class VocalIsolationTests: XCTestCase {
    private func process(
        _ dsp: VocalIsolatorDSP,
        left: [Float],
        right: [Float],
        blockSize: Int = 512
    ) -> (left: [Float], right: [Float]) {
        let count = left.count
        var outL = [Float](repeating: 0, count: count)
        var outR = [Float](repeating: 0, count: count)
        left.withUnsafeBufferPointer { inL in
            right.withUnsafeBufferPointer { inR in
                outL.withUnsafeMutableBufferPointer { oL in
                    outR.withUnsafeMutableBufferPointer { oR in
                        var done = 0
                        while done < count {
                            let n = min(blockSize, count - done)
                            dsp.process(
                                frames: n,
                                inLeft: inL.baseAddress! + done,
                                inRight: inR.baseAddress! + done,
                                outLeft: oL.baseAddress! + done,
                                outRight: oR.baseAddress! + done
                            )
                            done += n
                        }
                    }
                }
            }
        }
        return (outL, outR)
    }

    private func sine(frequency: Double, rate: Double = 48_000, seconds: Double = 0.6, amplitude: Float = 0.5) -> [Float] {
        let count = Int(rate * seconds)
        return (0..<count).map { i in
            amplitude * Float(sin(2.0 * Double.pi * frequency * Double(i) / rate))
        }
    }

    private func rms(_ samples: ArraySlice<Float>) -> Float {
        sqrt(samples.reduce(0) { $0 + $1 * $1 } / Float(max(samples.count, 1)))
    }

    func testOffIsExactPassthrough() {
        let dsp = VocalIsolatorDSP(sampleRate: 48_000)
        dsp.update(.off)
        let l = sine(frequency: 440, seconds: 0.1)
        let r = sine(frequency: 880, seconds: 0.1)
        let out = process(dsp, left: l, right: r)
        XCTAssertEqual(out.left, l)
        XCTAssertEqual(out.right, r)
    }

    func testCentredVocalPassesThroughAtHealthyLevel() {
        let dsp = VocalIsolatorDSP(sampleRate: 48_000)
        dsp.update(VocalIsolation(isOn: true, preset: .balanced).chain)
        let vocal = sine(frequency: 1_000, seconds: 0.6)
        let out = process(dsp, left: vocal, right: vocal)
        let settled = out.left.count / 2
        let inputLevel = rms(vocal[settled...])
        let outputLevel = rms(out.left[settled...])
        XCTAssertGreaterThan(outputLevel, inputLevel * 0.75)
        XCTAssertEqual(out.left, out.right, "centred isolated vocal stays centred")
    }

    func testWidePannedInstrumentsAreStronglyMuted() {
        let dsp = VocalIsolatorDSP(sampleRate: 48_000)
        dsp.update(VocalIsolation(isOn: true, preset: .strong).chain)
        let instrument = sine(frequency: 1_000, seconds: 0.6)
        let inverted = instrument.map { -$0 }
        let out = process(dsp, left: instrument, right: inverted)
        let settled = out.left.count / 2
        let inputLevel = rms(instrument[settled...])
        let outputLevel = rms(out.left[settled...])
        XCTAssertLessThan(outputLevel, inputLevel * 0.05, "pure side signal should be nearly silenced")
    }

    func testSubBassRumbleIsCut() {
        let dsp = VocalIsolatorDSP(sampleRate: 48_000)
        dsp.update(VocalIsolation(isOn: true, preset: .strong).chain)
        let bass = sine(frequency: 60, seconds: 0.6)
        let out = process(dsp, left: bass, right: bass)
        let settled = out.left.count / 2
        let inputLevel = rms(bass[settled...])
        let outputLevel = rms(out.left[settled...])
        XCTAssertLessThan(outputLevel, inputLevel * 0.05, "60 Hz bass should be heavily attenuated")
    }

    func testHighPercussionIsTamedMoreWhenWarm() {
        let hiHat = sine(frequency: 10_000, seconds: 0.6)
        let warmDSP = VocalIsolatorDSP(sampleRate: 48_000)
        warmDSP.update(VocalIsolation(isOn: true, preset: .strong, strength: 1.0, brightness: 0.0).chain)
        let clearDSP = VocalIsolatorDSP(sampleRate: 48_000)
        clearDSP.update(VocalIsolation(isOn: true, preset: .strong, strength: 1.0, brightness: 1.0).chain)

        let warmOut = process(warmDSP, left: hiHat, right: hiHat)
        let clearOut = process(clearDSP, left: hiHat, right: hiHat)
        let settled = hiHat.count / 2
        XCTAssertLessThan(rms(warmOut.left[settled...]), rms(clearOut.left[settled...]))
    }

    func testInvalidAndExtremeInputsNeverBreakDSP() {
        let dsp = VocalIsolatorDSP(sampleRate: 48_000)
        dsp.update(VocalIsolation.Chain(isActive: true, strength: .infinity, brightness: .nan))
        var l = [Float](repeating: 5.0, count: 1_024)
        var r = [Float](repeating: -5.0, count: 1_024)
        l[10] = .nan
        r[20] = .infinity
        let out = process(dsp, left: l, right: r)
        for sample in out.left + out.right {
            XCTAssertTrue(sample.isFinite)
            XCTAssertLessThanOrEqual(abs(sample), 1.0)
        }
    }

    func testSettingsClampDecodeFallbackAndPersist() throws {
        let clamped = VocalIsolation(isOn: true, preset: .strong, strength: 4.0, brightness: -2.0)
        XCTAssertEqual(clamped.strength, 1.0)
        XCTAssertEqual(clamped.brightness, 0.0)

        let encoded = try JSONEncoder().encode(clamped)
        let decoded = try JSONDecoder().decode(VocalIsolation.self, from: encoded)
        XCTAssertEqual(decoded, clamped)

        let odd = try JSONDecoder().decode(VocalIsolation.self, from: Data(#"{"isOn":true,"preset":"unknown"}"#.utf8))
        XCTAssertTrue(odd.isOn)
        XCTAssertEqual(odd.preset, .balanced)

        let suite = "cadence-vocal-test-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let settings = AppSettings(defaults: defaults)
        XCTAssertFalse(settings.vocalIsolation.isOn)
        settings.vocalIsolation = clamped
        XCTAssertEqual(AppSettings(defaults: defaults).vocalIsolation, clamped)
    }

    func testAudioUnitProcessesRealAudioThroughAVAudioEngine() async throws {
        VocalIsolatorAudioUnit.registerIfNeeded()
        let format = try XCTUnwrap(AVAudioFormat(standardFormatWithSampleRate: 48_000, channels: 2))

        // Render centered 1 kHz vocal and inverted (pure side) 1 kHz instrument.
        func render(invertedRight: Bool) async throws -> Float {
            let unit = try await AVAudioUnit.instantiate(with: VocalIsolatorAudioUnit.componentDescription, options: [])
            let au = try XCTUnwrap(unit.auAudioUnit as? VocalIsolatorAudioUnit)
            let engine = AVAudioEngine()
            let player = AVAudioPlayerNode()
            engine.attach(player)
            engine.attach(unit)
            engine.connect(player, to: unit, format: format)
            engine.connect(unit, to: engine.mainMixerNode, format: format)
            try engine.enableManualRenderingMode(.offline, format: format, maximumFrameCount: 512)
            // Fetch render block before start just like live AVAudioEngine does.
            _ = au.internalRenderBlock
            try engine.start()
            defer { engine.stop() }
            au.dsp.update(VocalIsolation(isOn: true, preset: .strong).chain)

            let frames: AVAudioFrameCount = 12_000
            let input = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: frames))
            input.frameLength = frames
            for i in 0..<Int(frames) {
                let s = 0.5 * Float(sin(2.0 * Double.pi * 1_000.0 * Double(i) / 48_000.0))
                input.floatChannelData?[0][i] = s
                input.floatChannelData?[1][i] = invertedRight ? -s : s
            }
            player.scheduleBuffer(input, at: nil, options: [], completionHandler: nil)
            player.play()

            let output = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 512))
            var lastRMS: Float = 0
            for _ in 0..<20 {
                let status = try engine.renderOffline(512, to: output)
                XCTAssertEqual(status, .success)
                let slice = UnsafeBufferPointer(start: output.floatChannelData![0], count: Int(output.frameLength))
                lastRMS = sqrt(slice.reduce(0) { $0 + $1 * $1 } / Float(max(slice.count, 1)))
            }
            return lastRMS
        }

        let vocalRMS = try await render(invertedRight: false)
        let sideRMS = try await render(invertedRight: true)
        XCTAssertGreaterThan(vocalRMS, 0.25, "centred vocal must come through loudly")
        XCTAssertLessThan(sideRMS, 0.02, "pure side instrument must be muted")
    }
}

@MainActor
final class VocalIsolationPlaybackTests: XCTestCase {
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

    func testVocalIsolationSurvivesEverySongShapeAndBeingToggled() async throws {
        let songs = [
            try song("mono", channels: 1, rate: 44_100, seconds: 10),
            try song("stereo", channels: 2, rate: 48_000, seconds: 10),
            try song("low", channels: 2, rate: 22_050, seconds: 10),
        ]
        let player = PlayerEngine(core: core)
        player.volume = 0
        player.vocalIsolation = VocalIsolation(isOn: true, preset: .balanced)
        player.play(songs)
        try XCTSkipUnless(player.isPlaying, "this machine has no sound output")
        defer { player.stop() }

        for preset in VocalIsolationPreset.allCases {
            player.vocalIsolation = VocalIsolation(isOn: true, preset: preset)
            try await Task.sleep(for: .milliseconds(150))
        }
        player.vocalIsolation.isOn = false
        try await Task.sleep(for: .milliseconds(150))
        player.vocalIsolation.isOn = true

        player.next()
        try await Task.sleep(for: .milliseconds(250))
        player.next()
        try await Task.sleep(for: .milliseconds(250))
        XCTAssertEqual(player.current?.title, "low")
        XCTAssertTrue(player.isPlaying)
    }
}
