import CoreBindings
import XCTest
@testable import CadenceKit

final class SyncTextTests: XCTestCase {
    func testSummaryWords() {
        let nothing = SyncSummary(at: 0, added: 0, removed: 0, failed: 0, problem: nil, skipped: 0)
        XCTAssertEqual(SyncText.summary(nothing), "Nothing new")
        let some = SyncSummary(at: 0, added: 3, removed: 1, failed: 2, problem: nil, skipped: 4)
        XCTAssertEqual(SyncText.summary(some), "3 added · 1 removed · 2 could not be fetched · 4 left on the Mac for space")
        let broken = SyncSummary(at: 0, added: 0, removed: 0, failed: 0, problem: "Mac not reachable", skipped: 0)
        XCTAssertEqual(SyncText.summary(broken), "Mac not reachable")
    }

    func testAgoSaysJustNowForRecentTimes() {
        let now = Int64(Date().timeIntervalSince1970 * 1000)
        XCTAssertEqual(SyncText.ago(ms: now), "just now")
    }
}

@MainActor
final class DownloaderResolutionTests: XCTestCase {
    private func settings() -> AppSettings {
        let suite = "cadence.tests.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defaults.removePersistentDomain(forName: suite)
        return AppSettings(defaults: defaults)
    }

    private func executable(named name: String, in directory: URL) throws -> String {
        let url = directory.appendingPathComponent(name)
        try "#!/bin/sh\nexit 0\n".write(to: url, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: url.path)
        return url.path
    }

    func testUsersChoiceBeatsInstalledCopy() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let mine = try executable(named: "mine", in: dir)
        let managed = try executable(named: "yt-dlp", in: dir)

        let settings = settings()
        XCTAssertEqual(settings.resolvedDownloaderPath(managed: managed), managed)
        settings.downloaderPath = mine
        XCTAssertEqual(settings.resolvedDownloaderPath(managed: managed), mine)
        settings.downloaderPath = "/does/not/exist"
        XCTAssertEqual(settings.resolvedDownloaderPath(managed: managed), managed)
    }

    func testInstalledRuntimeIsPassedWithItsPath() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let deno = try executable(named: "deno", in: dir)

        let settings = settings()
        XCTAssertEqual(settings.resolvedJSRuntime(managed: deno), "deno:\(deno)")
        settings.jsRuntime = "node:/x/node"
        XCTAssertEqual(settings.resolvedJSRuntime(managed: deno), "node:/x/node")
    }

    func testSyncPreferencesPersist() {
        let suite = "cadence.tests.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        let first = AppSettings(defaults: defaults)
        XCTAssertTrue(first.syncWhenOpened)
        XCTAssertFalse(first.shareWithPhone)
        first.shareWithPhone = true
        first.syncWhenOpened = false
        let second = AppSettings(defaults: defaults)
        XCTAssertTrue(second.shareWithPhone)
        XCTAssertFalse(second.syncWhenOpened)
    }
}

/// The real core, opened in a scratch folder, through the generated bindings.
@MainActor
final class CoreSharingBindingsTests: XCTestCase {
    func testFreshCoreIsNotPairedAndCanShare() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: dir) }
        let core = try CadenceCore.open(libraryDir: dir.path)

        XCTAssertNil(try core.syncPeer())
        XCTAssertNil(try core.lastSync())
        XCTAssertEqual(try core.queuedLinkCount(), 0)
        XCTAssertEqual(try core.syncScope(), .all)
        XCTAssertNil(core.pairingStatus())

        let hub = try core.startSyncHub(name: "Test Mac")
        XCTAssertGreaterThan(hub.port, 0)
        let pairing = try core.beginPairing()
        XCTAssertEqual(pairing.code.count, 6)
        XCTAssertNotNil(core.pairingStatus())
        core.cancelPairing()
        XCTAssertNil(core.pairingStatus())
        core.stopSyncHub()
        XCTAssertNil(core.syncHubInfo())
    }

    func testLinksAreKeptForTheComputer() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: dir) }
        let core = try CadenceCore.open(libraryDir: dir.path)
        try core.queueLinkForComputer(link: "https://youtu.be/dQw4w9WgXcQ", wholePlaylist: false)
        XCTAssertEqual(try core.queuedLinkCount(), 1)
        XCTAssertThrowsError(try core.queueLinkForComputer(link: "not a link", wholePlaylist: false))
    }

    #if os(macOS)
    func testToolStatusKnowsTheMacCanDownload() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: dir) }
        let core = try CadenceCore.open(libraryDir: dir.path)
        let status = core.toolStatus()
        XCTAssertTrue(status.supported)
        XCTAssertNil(status.ytdlpPath)
        XCTAssertNil(status.denoPath)
    }
    #endif
}
