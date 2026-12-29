import XCTest
@testable import KanbanTasker

final class ColumnTaskLimitDraftTests: XCTestCase {
    func testEditingPreservesEverySavedPositiveLimitIncludingBelowTen() {
        for limit in Array(1...10) + [25, 99, 200] {
            let draft = ColumnTaskLimitDraft(savedLimit: limit)
            XCTAssertTrue(draft.hasTaskLimit)
            XCTAssertEqual(draft.limit, limit)
            XCTAssertEqual(draft.savedLimit, limit, "Opening an editor must not change a saved limit")
        }
    }

    func testUnlimitedDraftUsesTenOnlyAsAnUnsavedSuggestion() {
        let draft = ColumnTaskLimitDraft(savedLimit: 0)
        XCTAssertFalse(draft.hasTaskLimit)
        XCTAssertEqual(draft.limit, 10)
        XCTAssertEqual(draft.savedLimit, 0)
    }

    func testToggleOffAndOnRetainsTheChosenNumericLimit() {
        var draft = ColumnTaskLimitDraft(savedLimit: 5)
        draft.hasTaskLimit = false
        XCTAssertEqual(draft.savedLimit, 0)
        draft.hasTaskLimit = true
        XCTAssertEqual(draft.savedLimit, 5)
    }
}
