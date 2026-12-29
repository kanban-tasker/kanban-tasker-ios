import XCTest
@testable import KanbanTasker

@MainActor
final class CountLabelTextTests: XCTestCase {
    func testSingleItemsHaveSingularLabels() {
        XCTAssertEqual(CountLabelText.tasks(1), "1 task")
        XCTAssertEqual(CountLabelText.boards(1), "1 board")
        XCTAssertEqual(CountLabelText.columns(1), "1 column")
        XCTAssertEqual(CountLabelText.lists(1), "1 list")
        XCTAssertEqual(CountLabelText.workspaceContents(boards: 1, lists: 1), "1 board · 1 list")
        XCTAssertEqual(CountLabelText.creditsUsed(1), "1 credit used")
    }
    func testZeroAndMultipleItemsKeepPluralLabels() {
        XCTAssertEqual(CountLabelText.tasks(0), "0 tasks")
        XCTAssertEqual(CountLabelText.tasks(2), "2 tasks")
        XCTAssertEqual(CountLabelText.boards(0), "0 boards")
        XCTAssertEqual(CountLabelText.columns(2), "2 columns")
        XCTAssertEqual(CountLabelText.workspaceContents(boards: 2, lists: 0), "2 boards · 0 lists")
        XCTAssertEqual(CountLabelText.creditsUsed(0), "0 credits used")
        XCTAssertEqual(CountLabelText.creditsUsed(2), "2 credits used")
    }
    func testUnresolvedBoardCountIsNotAZero() {
        XCTAssertEqual(CountLabelText.boards(nil), "— boards")
        XCTAssertEqual(CountLabelText.tasks(nil), "— tasks")
        XCTAssertEqual(CountLabelText.columns(nil), "— columns")
    }
}
