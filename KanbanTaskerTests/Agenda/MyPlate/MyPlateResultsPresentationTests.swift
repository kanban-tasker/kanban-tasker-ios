import XCTest
@testable import KanbanTasker

@MainActor
final class MyPlateResultsPresentationTests: XCTestCase {
    func testInitialCountsNeverClaimZeroBeforeSummaryArrives() {
        for loading in [false, true] {
            let state = MyPlateResultsPresentation(hasSummary: false, isLoading: loading, hasError: false)
            XCTAssertTrue(state.showsInitialLoading)
            XCTAssertFalse(state.showsRetry)
            XCTAssertEqual(state.subtitle(matching: 0, total: 0), "Loading tasks…")
            XCTAssertEqual(state.shownText(matching: 0), "Loading…")
        }
    }

    func testRealEmptySummaryShowsZeroAndCachedRefreshKeepsCounts() {
        let state = MyPlateResultsPresentation(hasSummary: true, isLoading: true, hasError: false)
        XCTAssertFalse(state.showsInitialLoading)
        XCTAssertTrue(state.showsRefreshProgress)
        XCTAssertEqual(state.subtitle(matching: 0, total: 0), "0 visible of 0 tasks")
        XCTAssertEqual(state.shownText(matching: 12), "12 shown")
        XCTAssertEqual(state.subtitle(matching: 12, total: 75), "12 visible of 75 tasks")
    }

    func testInitialFailureDoesNotInventZeroOrKeepSpinning() {
        let state = MyPlateResultsPresentation(hasSummary: false, isLoading: false, hasError: true)
        XCTAssertFalse(state.showsInitialLoading)
        XCTAssertTrue(state.showsRetry)
        XCTAssertEqual(state.subtitle(matching: 0, total: 0), "Task counts unavailable")
        XCTAssertEqual(state.shownText(matching: 0), "Unavailable")
        let retry = MyPlateResultsPresentation(hasSummary: false, isLoading: true, hasError: true)
        XCTAssertTrue(retry.showsInitialLoading)
        XCTAssertTrue(retry.showsRetry)
    }

    func testRemainingViewportAdaptsToLargeHeaders() {
        XCTAssertEqual(MyPlateResultsPresentation.remainingContentHeight(viewportHeight: 780, headerHeight: 320), 446)
        XCTAssertEqual(MyPlateResultsPresentation.remainingContentHeight(viewportHeight: 500, headerHeight: 700), 0)
    }
}
