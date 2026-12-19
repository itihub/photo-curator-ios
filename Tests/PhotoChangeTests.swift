import XCTest
@testable import CuratorCore

final class PhotoChangeTests: XCTestCase {
    func testLimitedAccessRequiresFullMetadataAndDiscardsPriorToken() {
        let limited = PhotoHistoryPlan(scope: .all, incremental: true, enabled: true, fullAccess: false)
        XCTAssertFalse(limited.readPrevious)
        XCTAssertFalse(limited.recordSnapshot)
        let full = PhotoHistoryPlan(scope: .all, incremental: false, enabled: true, fullAccess: true)
        XCTAssertFalse(full.readPrevious)
        XCTAssertTrue(full.recordSnapshot)
        let delta = PhotoHistoryPlan(scope: .all, incremental: true, enabled: true, fullAccess: true)
        XCTAssertTrue(delta.readPrevious)
        XCTAssertTrue(delta.recordSnapshot)
    }

    func testManualOrDisabledHistoryDoesNotReadOrAdvanceTokens() {
        let manual = PhotoHistoryPlan(scope: .pick, incremental: true, enabled: true, fullAccess: true)
        let disabled = PhotoHistoryPlan(scope: .all, incremental: true, enabled: false, fullAccess: true)
        for plan in [manual, disabled] {
            XCTAssertFalse(plan.recordSnapshot)
            XCTAssertFalse(plan.readPrevious)
        }
    }

    func testRepeatedUpdatesDeletionAndRestoration() {
        var history = PhotoDelta()
        XCTAssertTrue(history.apply(inserted: ["a", "b"], updated: ["a"], deleted: []))
        XCTAssertTrue(history.apply(inserted: [], updated: ["b", "c"], deleted: ["a", "unknown"]))
        XCTAssertEqual(history.ids, ["b", "c"])
        XCTAssertTrue(history.apply(inserted: ["a"], updated: [], deleted: ["b", "c"]))
        XCTAssertEqual(history.ids, ["a"])
    }

    func testEmptyDeltaIsDistinctFromExcessiveHistory() {
        var history = PhotoDelta(limit: 2)
        XCTAssertTrue(history.apply(inserted: [], updated: [], deleted: ["a"]))
        XCTAssertTrue(history.ids.isEmpty)
        XCTAssertTrue(history.apply(inserted: ["1", "2"], updated: [], deleted: []))
        XCTAssertFalse(history.apply(inserted: ["3"], updated: [], deleted: []))
    }
}
