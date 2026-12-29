import XCTest
@testable import KanbanTasker

@MainActor
final class TodayResultsPresentationTests: XCTestCase {
    func testOnboardingDoesNotShareTheInitialLoadingOrFailureRegion() {
        for loading in [true, false] {
            for error in [true, false] {
                let pending = TodayResultsPresentation(hasSummary: false, isLoading: loading, hasError: error)
                XCTAssertTrue(pending.awaitsFirstSummary(isSignedIn: true))
                XCTAssertFalse(pending.awaitsFirstSummary(isSignedIn: false))
                let loaded = TodayResultsPresentation(hasSummary: true, isLoading: loading, hasError: error)
                XCTAssertFalse(loaded.awaitsFirstSummary(isSignedIn: true))
            }
        }
    }

    func testRetryScheduleTicksExactlyAtFractionalDeadlineThenStops() {
        let now = Date(timeIntervalSinceReferenceDate: 100)
        let deadline = now.addingTimeInterval(2.3)
        let ticks = AgendaRetryButton.ticks(until: deadline, from: now)
        XCTAssertEqual(ticks.last, deadline)
        XCTAssertEqual(ticks.map { TodayResultsPresentation.retryDelay(until: deadline, now: $0) }, [3, 2, 1, 0])
    }

    func testInitialAndPreflightLoadingNeverOffersRetryWithoutError() {
        for isLoading in [true, false] {
            let state = TodayResultsPresentation(hasSummary: false, isLoading: isLoading, hasError: false)
            XCTAssertTrue(state.showsInitialLoading)
            XCTAssertFalse(state.showsRetry)
            XCTAssertFalse(state.showsRefreshProgress)
        }
    }

    func testFailureOffersRetryAndLoadingRetryRemainsDisabledByOwner() {
        let failed = TodayResultsPresentation(hasSummary: false, isLoading: false, hasError: true)
        XCTAssertFalse(failed.showsInitialLoading)
        XCTAssertTrue(failed.showsRetry)
        let retrying = TodayResultsPresentation(hasSummary: false, isLoading: true, hasError: true)
        XCTAssertTrue(retrying.showsInitialLoading)
        XCTAssertTrue(retrying.showsRetry)
    }

    func testRefreshKeepsSummaryInsteadOfReplacingContentWithInitialLoader() {
        for hasError in [false, true] {
            let state = TodayResultsPresentation(hasSummary: true, isLoading: true, hasError: hasError)
            XCTAssertFalse(state.showsInitialLoading)
            XCTAssertTrue(state.showsRefreshProgress)
            XCTAssertEqual(state.showsRetry, hasError)
        }
    }

    func testCenteringUsesRemainingSpaceAndNeverForcesNegativeHeight() {
        XCTAssertEqual(TodayResultsPresentation.remainingContentHeight(viewportHeight: 700, headerHeight: 410, spacing: 18), 272)
        XCTAssertEqual(TodayResultsPresentation.remainingContentHeight(viewportHeight: 900, headerHeight: 250, spacing: 18), 632)
        XCTAssertEqual(TodayResultsPresentation.remainingContentHeight(viewportHeight: 300, headerHeight: 500, spacing: 18), 0)
    }

    func testRetryDelayRoundsUpAndEnablesExactlyAtDeadline() {
        let now = Date(timeIntervalSince1970: 100)
        XCTAssertEqual(TodayResultsPresentation.retryDelay(until: nil, now: now), 0)
        XCTAssertEqual(TodayResultsPresentation.retryDelay(until: now.addingTimeInterval(0.1), now: now), 1)
        XCTAssertEqual(TodayResultsPresentation.retryDelay(until: now.addingTimeInterval(5.5), now: now), 6)
        XCTAssertEqual(TodayResultsPresentation.retryDelay(until: now, now: now), 0)
        XCTAssertEqual(TodayResultsPresentation.retryDelay(until: now.addingTimeInterval(-1), now: now), 0)
    }
}
