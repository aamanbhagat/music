import XCTest
@testable import CadenceKit

final class FormattingTests: XCTestCase {
    func testDurations() {
        XCTAssertEqual(Format.duration(seconds: 0), "0:00")
        XCTAssertEqual(Format.duration(seconds: 7.9), "0:07")
        XCTAssertEqual(Format.duration(seconds: 187), "3:07")
        XCTAssertEqual(Format.duration(seconds: 3765), "1:02:45")
        XCTAssertEqual(Format.duration(seconds: -4), "0:00")
        XCTAssertEqual(Format.duration(seconds: .nan), "0:00")
        XCTAssertEqual(Format.duration(ms: 61_000), "1:01")
    }

    func testLongDurations() {
        XCTAssertEqual(Format.longDuration(ms: 59 * 60_000), "59 min")
        XCTAssertEqual(Format.longDuration(ms: 134 * 60_000), "2 hr 14 min")
    }

    func testSongCount() {
        XCTAssertEqual(Format.songCount(1), "1 song")
        XCTAssertEqual(Format.songCount(0), "0 songs")
        XCTAssertEqual(Format.songCount(12), "12 songs")
    }

    func testRepeatModeCycles() {
        XCTAssertEqual(RepeatMode.off.next, .all)
        XCTAssertEqual(RepeatMode.all.next, .one)
        XCTAssertEqual(RepeatMode.one.next, .off)
    }

    func testProgressFraction() {
        XCTAssertEqual(JobProgress(bytesDone: 50, bytesTotal: 200).fraction, 0.25)
        XCTAssertEqual(JobProgress(bytesDone: 300, bytesTotal: 200).fraction, 1)
        XCTAssertNil(JobProgress(bytesDone: 50, bytesTotal: nil).fraction)
        XCTAssertNil(JobProgress(bytesDone: 50, bytesTotal: 0).fraction)
    }

    func testFindToolPicksFirstExecutable() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let tool = dir.appendingPathComponent("sometool")
        try "#!/bin/sh\n".write(to: tool, atomically: true, encoding: .utf8)
        XCTAssertNil(AppSettings.findTool("sometool", in: [dir.path]), "not executable yet")

        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: tool.path)
        XCTAssertEqual(AppSettings.findTool("sometool", in: ["/nonexistent", dir.path]), tool.path)
        XCTAssertNil(AppSettings.findTool("othertool", in: [dir.path]))
    }
}
