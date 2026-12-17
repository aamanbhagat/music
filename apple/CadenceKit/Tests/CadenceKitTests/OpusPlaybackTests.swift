import AVFoundation
import XCTest

/// The library keeps YouTube's Opus audio exactly as delivered, moved into
/// a CAF container so the system can play it. These tests check the system
/// decoder against a file the core's repackager produced (the Rust tests
/// keep `tone.caf` identical to its current output).
final class OpusPlaybackTests: XCTestCase {
    private func fixture() throws -> URL {
        try XCTUnwrap(Bundle.module.url(forResource: "tone", withExtension: "caf"))
    }

    func testSystemOpensRepackagedOpus() throws {
        let file = try AVAudioFile(forReading: fixture())
        XCTAssertEqual(file.processingFormat.sampleRate, 48_000)
        XCTAssertEqual(file.processingFormat.channelCount, 2)
        // Half a second exactly: the encoder's lead-in and the padding at
        // the end are trimmed, which is what makes albums play without gaps.
        XCTAssertEqual(file.length, 24_000)
    }

    func testSystemDecodesRepackagedOpus() throws {
        let file = try AVAudioFile(forReading: fixture())
        let capacity = AVAudioFrameCount(file.length) + 4_096
        let buffer = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: capacity))

        var decoded: AVAudioFramePosition = 0
        var peak: Float = 0
        while decoded < file.length {
            try file.read(into: buffer)
            if buffer.frameLength == 0 { break }
            decoded += AVAudioFramePosition(buffer.frameLength)
            let samples = try XCTUnwrap(buffer.floatChannelData)
            for channel in 0..<Int(buffer.format.channelCount) {
                for frame in 0..<Int(buffer.frameLength) {
                    peak = max(peak, abs(samples[channel][frame]))
                }
            }
        }
        XCTAssertEqual(decoded, file.length)
        XCTAssertGreaterThan(peak, 0.05, "decoded audio is silent")
        XCTAssertLessThanOrEqual(peak, 1.0)
    }
}
