import CadenceShared
import XCTest

final class LinkFinderTests: XCTestCase {
    func testRecognisesYouTubeHosts() {
        for text in [
            "https://www.youtube.com/watch?v=dQw4w9WgXcQ",
            "https://youtu.be/dQw4w9WgXcQ",
            "https://music.youtube.com/playlist?list=PL123",
            "https://m.youtube.com/watch?v=abc",
        ] {
            XCTAssertTrue(LinkFinder.isYouTube(URL(string: text)!), text)
        }
        for text in ["https://example.com/watch?v=1", "https://notyoutube.com/x", "ftp://youtube.com/x", "https://youtube.com.evil.example/x"] {
            XCTAssertFalse(LinkFinder.isYouTube(URL(string: text)!), text)
        }
    }

    func testFindsLinkInsideSharedText() {
        let text = "Listen to this 🔥 https://youtu.be/dQw4w9WgXcQ?si=abc via the YouTube app"
        XCTAssertEqual(LinkFinder.firstYouTubeLink(in: text)?.host, "youtu.be")
        XCTAssertNil(LinkFinder.firstYouTubeLink(in: "see https://example.com/song"))
        XCTAssertEqual(
            LinkFinder.firstYouTubeLink(in: "  https://www.youtube.com/watch?v=x  ")?.absoluteString,
            "https://www.youtube.com/watch?v=x"
        )
    }

    func testSongInsidePlaylist() {
        XCTAssertTrue(LinkFinder.isSongInPlaylist(URL(string: "https://www.youtube.com/watch?v=a&list=PL1")!))
        XCTAssertTrue(LinkFinder.isSongInPlaylist(URL(string: "https://youtu.be/a?list=PL1")!))
        XCTAssertFalse(LinkFinder.isSongInPlaylist(URL(string: "https://www.youtube.com/playlist?list=PL1")!))
        XCTAssertFalse(LinkFinder.isSongInPlaylist(URL(string: "https://www.youtube.com/watch?v=a")!))
    }
}

final class CadenceURLTests: XCTestCase {
    func testRoundTrip() throws {
        let link = "https://www.youtube.com/watch?v=a&list=PL1"
        let url = CadenceURL.add(link, wholePlaylist: false)
        XCTAssertEqual(url.scheme, "cadence")
        let parsed = try XCTUnwrap(CadenceURL.parse(url))
        XCTAssertEqual(parsed.link, link)
        XCTAssertFalse(parsed.wholePlaylist)
        XCTAssertTrue(try XCTUnwrap(CadenceURL.parse(CadenceURL.add(link, wholePlaylist: true))).wholePlaylist)
    }

    func testOlderAndDroppedLinks() throws {
        // Links from before the playlist choice existed mean the whole playlist.
        let old = try XCTUnwrap(CadenceURL.parse(URL(string: "cadence://add?url=https%3A%2F%2Fyoutu.be%2Fa")!))
        XCTAssertEqual(old.link, "https://youtu.be/a")
        XCTAssertTrue(old.wholePlaylist)
        // A plain web link (dropped on the window) is the link itself.
        XCTAssertEqual(CadenceURL.parse(URL(string: "https://youtu.be/b")!)?.link, "https://youtu.be/b")
        XCTAssertNil(CadenceURL.parse(CadenceURL.inbox))
    }
}

final class ShareInboxTests: XCTestCase {
    func testSaveListRemove() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: dir) }
        let inbox = ShareInbox(directory: dir)
        XCTAssertEqual(inbox.pending(), [])

        let first = SharedLink(url: "https://youtu.be/a", wholePlaylist: false, sharedAt: Date(timeIntervalSince1970: 10))
        let second = SharedLink(url: "https://youtu.be/b", wholePlaylist: true, sharedAt: Date(timeIntervalSince1970: 20))
        try inbox.save(second)
        try inbox.save(first)
        // Half-written files and strangers are ignored.
        try Data("{".utf8).write(to: dir.appendingPathComponent("broken.json"))
        try Data("x".utf8).write(to: dir.appendingPathComponent(".partial.tmp"))

        XCTAssertEqual(inbox.pending(), [first, second])
        inbox.remove(first)
        XCTAssertEqual(inbox.pending(), [second])
    }

    func testNoInboxWithoutAnAppGroup() {
        // The test runner has no App Group entitlement.
        XCTAssertNil(ShareInbox.shared())
    }
}
