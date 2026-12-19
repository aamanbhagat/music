import Foundation
import XCTest
@testable import CadenceKit

final class SearchAndSelectionTests: XCTestCase {
    func testSearchHistoryTrimsIgnoresEmptyAndDeduplicatesNewestFirst() {
        var history: [String] = []
        history = SearchHistory.record("   ", in: history)
        XCTAssertTrue(history.isEmpty)

        history = SearchHistory.record("  Mira  ", in: history)
        history = SearchHistory.record("Harbour", in: history)
        history = SearchHistory.record("mira", in: history)

        XCTAssertEqual(history, ["mira", "Harbour"])
    }

    func testSearchHistoryCapsLength() {
        var history: [String] = []
        for i in 1...25 {
            history = SearchHistory.record("query \(i)", in: history, maxCount: 20)
        }
        XCTAssertEqual(history.count, 20)
        XCTAssertEqual(history.first, "query 25")
        XCTAssertEqual(history.last, "query 6")
    }

    func testSearchHistoryRemovesCaseInsensitively() {
        let history = ["Paper Lanterns", "Ghost Notes", "Marigold"]
        XCTAssertEqual(
            SearchHistory.remove("ghost notes", from: history),
            ["Paper Lanterns", "Marigold"]
        )
    }

    @MainActor
    func testAppSettingsPersistsSearchHistory() {
        let suite = "cadence-test-\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }

        let settings = AppSettings(defaults: defaults)
        XCTAssertTrue(settings.searchHistory.isEmpty)

        settings.searchHistory = ["Velvet Static", "Mira"]
        let reloaded = AppSettings(defaults: defaults)
        XCTAssertEqual(reloaded.searchHistory, ["Velvet Static", "Mira"])
    }

    func testTrackSelectionLifecycleAndCounts() {
        let order = ["a", "b", "c", "d"]
        var selection = TrackSelection()

        XCTAssertFalse(selection.isActive)
        XCTAssertEqual(selection.selectedCount(in: order), 0)

        selection.begin(selecting: "b")
        XCTAssertTrue(selection.isActive)
        XCTAssertTrue(selection.contains("b"))
        XCTAssertEqual(selection.selectedCount(in: order), 1)

        selection.toggle("b")
        XCTAssertFalse(selection.contains("b"))
        XCTAssertEqual(selection.selectedCount(in: order), 0)

        selection.selectAll(in: order)
        XCTAssertTrue(selection.allSelected(in: order))
        XCTAssertEqual(selection.selectedCount(in: order), 4)

        selection.clear()
        XCTAssertEqual(selection.selectedCount(in: order), 0)
        XCTAssertFalse(selection.allSelected(in: order))

        selection.end()
        XCTAssertFalse(selection.isActive)
        XCTAssertNil(selection.anchorID)
    }

    func testTrackSelectionRangeForwardBackwardAndFallback() {
        let order = ["a", "b", "c", "d", "e"]
        var selection = TrackSelection()

        // No anchor yet: falls back to toggling the clicked track.
        selection.begin()
        selection.selectRange(to: "b", in: order)
        XCTAssertEqual(selection.ids, ["b"])

        // Forward range: b...d.
        selection.selectRange(to: "d", in: order)
        XCTAssertEqual(selection.ids, ["b", "c", "d"])

        // Backward range from d to a adds a...d.
        selection.selectRange(to: "a", in: order)
        XCTAssertEqual(selection.ids, ["a", "b", "c", "d"])

        // Stale IDs outside the visible order are ignored in counts.
        XCTAssertEqual(selection.selectedCount(in: ["c", "d", "e"]), 2)
        XCTAssertFalse(selection.allSelected(in: ["c", "d", "e"]))
    }
}
