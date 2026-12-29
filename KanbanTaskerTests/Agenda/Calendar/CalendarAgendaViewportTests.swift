import XCTest
@testable import KanbanTasker

@MainActor
final class CalendarAgendaViewportTests: XCTestCase {
    private let query = CalendarPageQuery(scope: .current, workspaceID: 7,
        fromDate: "2026-10-01", toDate: "2026-11-01", timeZoneID: "America/New_York")

    private func presentation(_ viewport: CalendarAgendaViewport) -> CalendarAgendaPresentation {
        viewport.presentation(summaryQuery: query, dayQuery: query, date: "2026-10-02",
                              accountIdentity: "fixture-account")
    }

    func testCalendarPresentationWaitsForAnAcceptedDayIncludingEmptyResults() async {
        let api = CalendarViewportFixture()
        let viewport = CalendarAgendaViewport()
        XCTAssertNil(presentation(viewport).selectedTaskCount)
        XCTAssertEqual(presentation(viewport).dayLabel, "Loading tasks…")
        api.emptyDay = true
        api.holdNextTask = true
        let held = Task { await refresh(viewport, api: api, revision: 1) }
        for _ in 0..<10_000 {
            if api.taskWaiter != nil { break }
            await Task.yield()
        }
        XCTAssertNotNil(api.taskWaiter)
        XCTAssertNil(presentation(viewport).selectedTaskCount)
        XCTAssertNil(presentation(viewport).summary)
        api.taskWaiter?.resume()
        await held.value
        XCTAssertEqual(presentation(viewport).selectedTaskCount, 0)
        XCTAssertEqual(presentation(viewport).dayLabel, "0 tasks")
        XCTAssertEqual(presentation(viewport).summary?.count(on: "2026-10-02"), 0)
        viewport.close()
        XCTAssertNil(presentation(viewport).selectedTaskCount)
    }

    func testConfirmedDeletionOfPinnedLastTaskRefreshesBothDayAndMonth() async throws {
        let api = CalendarViewportFixture()
        api.dayCount = 1
        let viewport = CalendarAgendaViewport()
        await refresh(viewport, api: api, revision: 1)
        let window = try XCTUnwrap(viewport.tasks)
        window.visibleTaskID = 42
        window.pinnedTaskIDs = [42]
        api.emptyDay = true
        api.version = "two"
        await viewport.refresh(api: api, summaryQuery: query, dayQuery: query, date: "2026-10-02",
            revision: 2, accountIdentity: "fixture-account", isDeleted: { $0 == 42 && $1 == 7 })
        XCTAssertNil(presentation(viewport).errorMessage)
        XCTAssertEqual(presentation(viewport).selectedTaskCount, 0)
        XCTAssertEqual(presentation(viewport).summary?.count(on: "2026-10-02"), 0)
        XCTAssertNil(window.visibleTaskID)
        XCTAssertFalse(window.pinnedTaskIDs.contains(42))
        XCTAssertEqual(api.summaryVersions, ["one", "two"])
    }

    func testCompleteNewDayCanRetireTaskRescheduledElsewhereWithoutDeletionReceipt() async throws {
        let api = CalendarViewportFixture()
        api.dayCount = 1
        let viewport = CalendarAgendaViewport()
        await refresh(viewport, api: api, revision: 1)
        let window = try XCTUnwrap(viewport.tasks)
        window.visibleTaskID = 42
        window.pinnedTaskIDs = [42]
        api.emptyDay = true
        api.version = "two"
        await refresh(viewport, api: api, revision: 2)
        XCTAssertNil(presentation(viewport).errorMessage)
        XCTAssertEqual(presentation(viewport).selectedTaskCount, 0)
        XCTAssertEqual(presentation(viewport).summary?.collectionVersion, "two")
        XCTAssertNil(window.visibleTaskID)
        XCTAssertFalse(window.pinnedTaskIDs.contains(42))
    }

    func testIncompleteDayNeverRetiresMissingPinEvenOnANewVersion() async throws {
        let api = CalendarViewportFixture()
        api.dayCount = 1
        let viewport = CalendarAgendaViewport()
        await refresh(viewport, api: api, revision: 1)
        let window = try XCTUnwrap(viewport.tasks)
        window.visibleTaskID = 42
        window.pinnedTaskIDs = [42]
        api.taskID = 43
        api.dayCount = 2
        api.hasMore = true
        api.version = "two"
        await refresh(viewport, api: api, revision: 2)
        XCTAssertNotNil(presentation(viewport).errorMessage)
        XCTAssertEqual(window.items.map(\.id), [42])
        XCTAssertEqual(window.visibleTaskID, 42)
        XCTAssertEqual(window.pinnedTaskIDs, [42])
        XCTAssertEqual(api.summaryVersions, ["one"])
    }

    func testDeletionInDifferentWorkspaceDoesNotRetireCalendarPin() async throws {
        let api = CalendarViewportFixture()
        let viewport = CalendarAgendaViewport()
        await refresh(viewport, api: api, revision: 1)
        let window = try XCTUnwrap(viewport.tasks)
        window.visibleTaskID = 42
        window.pinnedTaskIDs = [42]
        await viewport.refresh(api: api, summaryQuery: query, dayQuery: query, date: "2026-10-02",
            revision: 2, accountIdentity: "fixture-account", isDeleted: { $0 == 42 && $1 == 8 })
        XCTAssertEqual(window.pinnedTaskIDs, [42])
        XCTAssertEqual(window.visibleTaskID, 42)
        XCTAssertEqual(presentation(viewport).selectedTasks.map(\.id), [42])
        XCTAssertNil(presentation(viewport).errorMessage)
    }

    func testCalendarPresentationRetiresStaleDayAndMonthIndependently() async {
        let api = CalendarViewportFixture()
        let viewport = CalendarAgendaViewport()
        await refresh(viewport, api: api, revision: 1)
        let nextDay = viewport.presentation(summaryQuery: query, dayQuery: query, date: "2026-10-03",
                                            accountIdentity: "fixture-account")
        XCTAssertTrue(nextDay.selectedTasks.isEmpty)
        XCTAssertNil(nextDay.selectedTaskCount)
        XCTAssertNotNil(nextDay.summary, "Changing day does not invalidate accepted counts for the same month")
        let nextMonth = CalendarPageQuery(scope: .current, workspaceID: 7,
            fromDate: "2026-11-01", toDate: "2026-12-01", timeZoneID: query.timeZoneID)
        let monthOnly = viewport.presentation(summaryQuery: nextMonth, dayQuery: query, date: "2026-10-02",
                                              accountIdentity: "fixture-account")
        XCTAssertNil(monthOnly.summary)
        XCTAssertEqual(monthOnly.selectedTaskCount, 10_000)
        let all = CalendarPageQuery(scope: .all, workspaceID: 7,
            fromDate: query.fromDate, toDate: query.toDate, timeZoneID: query.timeZoneID)
        for changed in [
            viewport.presentation(summaryQuery: all, dayQuery: all, date: "2026-10-02", accountIdentity: "fixture-account"),
            viewport.presentation(summaryQuery: query, dayQuery: query, date: "2026-10-02", accountIdentity: "another-account")
        ] {
            XCTAssertNil(changed.summary)
            XCTAssertNil(changed.selectedTaskCount)
            XCTAssertTrue(changed.selectedTasks.isEmpty)
        }
    }

    func testCalendarPresentationPreservesCachedRowsButRejectsMismatchedCounts() async {
        let api = CalendarViewportFixture()
        let viewport = CalendarAgendaViewport()
        await refresh(viewport, api: api, revision: 1)
        api.version = "two"
        api.holdNextTask = true
        api.holdSummary = true
        let held = Task { await refresh(viewport, api: api, revision: 2) }
        for _ in 0..<10_000 {
            if api.taskWaiter != nil { break }
            await Task.yield()
        }
        XCTAssertNotNil(api.taskWaiter)
        XCTAssertEqual(presentation(viewport).selectedTasks.map(\.id), [42])
        XCTAssertEqual(presentation(viewport).summary?.collectionVersion, "one")
        api.taskWaiter?.resume()
        for _ in 0..<10_000 {
            if api.summaryWaiter != nil { break }
            await Task.yield()
        }
        XCTAssertNotNil(api.summaryWaiter)
        XCTAssertEqual(presentation(viewport).selectedTaskCount, 10_000)
        XCTAssertNil(presentation(viewport).summary, "The previous counts no longer match accepted rows")
        api.summaryWaiter?.resume()
        await held.value
        XCTAssertEqual(presentation(viewport).summary?.collectionVersion, "two")
    }

    func testCalendarPresentationShowsFailureInsteadOfEmpty() async {
        for status in [403, 503] {
            let api = CalendarViewportFixture()
            let viewport = CalendarAgendaViewport()
            api.taskFailure = APIError.requestFailed(status, "Unavailable")
            await refresh(viewport, api: api, revision: 1)
            XCTAssertNotNil(presentation(viewport).errorMessage)
            XCTAssertNil(presentation(viewport).selectedTaskCount)
            XCTAssertEqual(presentation(viewport).dayLabel, "Tasks unavailable")
            api.taskFailure = nil
            await refresh(viewport, api: api, revision: 1)
            XCTAssertNil(presentation(viewport).errorMessage)
            XCTAssertEqual(presentation(viewport).selectedTaskCount, 10_000)
        }
    }

    func testCountsArePinnedToAcceptedRowsAndFullCountsAreNotWindowCounts() async {
        let api = CalendarViewportFixture()
        let viewport = CalendarAgendaViewport()
        await refresh(viewport, api: api, revision: 1)
        XCTAssertEqual(viewport.tasks?.items.count, 1)
        XCTAssertEqual(viewport.tasks?.totalCount, 10_000)
        XCTAssertEqual(viewport.summary?.count(on: "2026-10-02"), 10_000)
        XCTAssertEqual(api.summaryVersions, ["one"])
        XCTAssertEqual(viewport.summary?.collectionVersion, viewport.tasks?.collectionVersion)
        await refresh(viewport, api: api, revision: 1)
        XCTAssertEqual(api.taskReads, 1)
        XCTAssertEqual(api.summaryVersions.count, 1)
    }

    func testPagingRebaseReconcilesCountsOnceWithoutExtraReadsOnOrdinaryPages() async throws {
        let api = CalendarShortPageFixture()
        let viewport = CalendarAgendaViewport()
        await refreshPinnedWindow(viewport, api: api, pageCount: 1)
        let window = try XCTUnwrap(viewport.tasks)
        window.visibleTaskID = 50
        await viewport.continueAtViewport(window)
        XCTAssertEqual(api.requests.count, 2)
        XCTAssertEqual(api.summaryReads, 1)
        XCTAssertEqual(window.items.last?.id, 100)

        api.version = "two"
        window.visibleTaskID = 100
        await viewport.continueAtViewport(window)
        XCTAssertEqual(api.requests.count, 5, "One changed cursor and a bounded two-page recovery")
        XCTAssertEqual(api.summaryReads, 2)
        XCTAssertEqual(api.lastSummaryVersion, "two")
        XCTAssertEqual(presentation(viewport).summary?.collectionVersion, "two")
        XCTAssertNil(presentation(viewport).errorMessage)
        XCTAssertFalse(viewport.isLoading)
    }

    func testProviderCancellationOffersRetryForDayAndSummaryWithoutMaskingAcceptedRows() async {
        for cancelDay in [true, false] {
            let api = CalendarViewportFixture()
            let viewport = CalendarAgendaViewport()
            if cancelDay { api.taskFailure = CancellationError() }
            else { api.summaryFailure = CancellationError() }
            await refresh(viewport, api: api, revision: 1)
            let failed = presentation(viewport)
            XCTAssertNotNil(failed.errorMessage)
            XCTAssertNil(failed.summary)
            XCTAssertEqual(failed.selectedTaskCount, cancelDay ? nil : 10_000)
            XCTAssertFalse(viewport.isLoading)
            api.taskFailure = nil
            api.summaryFailure = nil
            await refresh(viewport, api: api, revision: 1)
            XCTAssertNotNil(presentation(viewport).summary)
            XCTAssertNil(presentation(viewport).errorMessage)
        }
    }

    func testProjectionChangeRetiresRowsAndContinuationAtSameRevision() async throws {
        let api = CalendarShortPageFixture()
        let viewport = CalendarAgendaViewport()
        func load(_ query: CalendarPageQuery) async {
            await viewport.refresh(api: api, summaryQuery: query, dayQuery: query,
                date: "2026-10-02", revision: 1, accountIdentity: "fixture-account")
        }
        await load(query)
        let old = try XCTUnwrap(viewport.tasks)
        await old.loadNext()
        XCTAssertNotNil(api.requests.last?.cursor)
        let changed = CalendarPageQuery(scope: query.scope, workspaceID: query.workspaceID,
            fromDate: query.fromDate, toDate: query.toDate, timeZoneID: "Asia/Kathmandu")
        await load(changed)
        XCTAssertFalse(viewport.tasks === old)
        XCTAssertTrue(old.items.isEmpty)
        XCTAssertNil(api.requests.last?.cursor)
        XCTAssertNil(api.requests.last?.anchorID)
        XCTAssertEqual(api.summaryReads, 2)
        let reads = api.requests.count
        await old.loadNext()
        XCTAssertEqual(api.requests.count, reads)
    }

    func testFailedRefreshDoesNotAcceptRevisionAndTransientFailureRetainsRows() async {
        let api = CalendarViewportFixture()
        let viewport = CalendarAgendaViewport()
        await refresh(viewport, api: api, revision: 1)
        api.taskFailure = APIError.requestFailed(503, "Unavailable")
        await refresh(viewport, api: api, revision: 2)
        XCTAssertEqual(viewport.tasks?.items.map(\.id), [42])
        XCTAssertEqual(viewport.summary?.collectionVersion, "one")
        XCTAssertEqual(api.summaryVersions.count, 1)
        api.taskFailure = nil
        api.version = "two"
        await refresh(viewport, api: api, revision: 2)
        XCTAssertEqual(api.taskReads, 3, "The failed revision must remain eligible for retry")
        XCTAssertEqual(api.summaryVersions, ["one", "two"])
        XCTAssertEqual(viewport.summary?.collectionVersion, "two")
    }

    func testDayAuthorityDenialAlsoClearsMonthCounts() async {
        let api = CalendarViewportFixture()
        let viewport = CalendarAgendaViewport()
        await refresh(viewport, api: api, revision: 1)
        api.taskFailure = APIError.requestFailed(403, "Unavailable")
        await refresh(viewport, api: api, revision: 2)
        XCTAssertNil(viewport.tasks)
        XCTAssertNil(viewport.summary)
        XCTAssertNotNil(viewport.errorMessage)
        XCTAssertFalse(viewport.isLoading)
        api.taskFailure = nil
        await refresh(viewport, api: api, revision: 2)
        XCTAssertEqual(viewport.tasks?.items.map(\.id), [42])
        XCTAssertEqual(api.taskReads, 3)
    }

    func testCurrentOwnerDenialClearsPinnedDayAndMonthAfterRetryableFailure() async throws {
        for status in [401, 402, 403, 404] {
            for denySummary in [false, true] {
                let api = CalendarViewportFixture()
                let viewport = CalendarAgendaViewport()
                await refresh(viewport, api: api, revision: 1)
                let window = try XCTUnwrap(viewport.tasks)
                window.visibleTaskID = 42
                window.pinnedTaskIDs = [42, 99]
                api.taskFailure = APIError.requestFailed(502, "The calendar task window is unavailable.")
                await refresh(viewport, api: api, revision: 2)
                XCTAssertEqual(window.pinnedTaskIDs, [42, 99])
                XCTAssertEqual(presentation(viewport).summary?.collectionVersion, "one")

                let denial = APIError.requestFailed(status, "Access denied")
                api.taskFailure = denySummary ? nil : denial
                api.summaryFailure = denySummary ? denial : nil
                await refresh(viewport, api: api, revision: 2)
                XCTAssertEqual(api.summaryVersions.count, denySummary ? 2 : 1)
                XCTAssertTrue(window.items.isEmpty)
                XCTAssertTrue(window.pinnedTaskIDs.isEmpty)
                XCTAssertNil(window.visibleTaskID)
                XCTAssertNil(viewport.tasks)
                XCTAssertNil(viewport.summary)
                XCTAssertNil(presentation(viewport).selectedTaskCount)
                XCTAssertNotNil(presentation(viewport).errorMessage)
                XCTAssertFalse(viewport.isLoading)
            }
        }
    }

    func testConcurrentSummaryChangeRebasesOnceAndNeverDrainsTasks() async {
        let api = CalendarViewportFixture()
        api.changeOnNextSummary = true
        let viewport = CalendarAgendaViewport()
        await refresh(viewport, api: api, revision: 1)
        XCTAssertEqual(api.taskReads, 2)
        XCTAssertEqual(api.summaryVersions, ["one", "two"])
        XCTAssertEqual(viewport.summary?.collectionVersion, "two")
        XCTAssertEqual(viewport.tasks?.collectionVersion, "two")
        XCTAssertNil(viewport.errorMessage)
    }

    func testContinuationDenialClearsCountsAndPreservesCustomerWarning() async {
        let api = CalendarViewportFixture()
        api.hasMore = true
        let viewport = CalendarAgendaViewport()
        await refresh(viewport, api: api, revision: 1)
        api.taskFailure = APIError.requestFailed(403, "Unavailable")
        await viewport.tasks?.loadNext()
        viewport.synchronizeFailure()
        XCTAssertNil(viewport.tasks)
        XCTAssertNil(viewport.summary)
        XCTAssertNotNil(viewport.errorMessage)
    }

    func testRepeatedSummaryChangesStopAfterOneRebaseAndRemainRetryable() async {
        let api = CalendarViewportFixture()
        api.summaryFailure = APIError.requestFailed(409, "Changed", rawBody: #"{"code":"paging_collection_changed"}"#)
        let viewport = CalendarAgendaViewport()
        await refresh(viewport, api: api, revision: 1)
        XCTAssertEqual(api.taskReads, 2)
        XCTAssertEqual(api.summaryVersions.count, 2)
        XCTAssertNil(viewport.summary)
        XCTAssertNotNil(viewport.errorMessage)
        api.summaryFailure = nil
        await refresh(viewport, api: api, revision: 1)
        XCTAssertEqual(api.taskReads, 3)
        XCTAssertEqual(viewport.summary?.collectionVersion, "one")
    }

    func testSummaryCooldownStopsRetryFanoutWithoutClearingAcceptedRows() async {
        let api = CalendarViewportFixture()
        var now = Date(timeIntervalSince1970: 1_800_000_000)
        let viewport = CalendarAgendaViewport(now: { now })
        await refresh(viewport, api: api, revision: 1)
        api.summaryFailure = APIError.requestFailed(429, "Wait")
        await refresh(viewport, api: api, revision: 2)
        XCTAssertNotNil(viewport.retryAt)
        XCTAssertEqual(viewport.tasks?.items.map(\.id), [42])
        XCTAssertNotNil(viewport.summary)
        let reads = api.taskReads
        await refresh(viewport, api: api, revision: 2)
        XCTAssertEqual(api.taskReads, reads)
        api.summaryFailure = nil
        now = now.addingTimeInterval(61)
        await refresh(viewport, api: api, revision: 2)
        XCTAssertEqual(api.taskReads, reads + 1)
        XCTAssertNil(viewport.retryAt)
    }

    func testDisposedOwnerCannotPublishHeldSummary() async {
        let api = CalendarViewportFixture()
        api.holdSummary = true
        let viewport = CalendarAgendaViewport()
        let held = Task { await refresh(viewport, api: api, revision: 1) }
        for _ in 0..<10_000 {
            if api.summaryWaiter != nil { break }
            await Task.yield()
        }
        XCTAssertNotNil(api.summaryWaiter)
        viewport.close()
        api.summaryWaiter?.resume()
        await held.value
        XCTAssertNil(viewport.tasks)
        XCTAssertNil(viewport.summary)
        XCTAssertNil(viewport.errorMessage)
        XCTAssertFalse(viewport.isLoading)
    }

    func testSwitchingDayKeepsTaskCooldownAndRetryUntilDeadline() async {
        let api = CalendarViewportFixture()
        var now = Date(timeIntervalSince1970: 1_800_000_000)
        let viewport = CalendarAgendaViewport(now: { now })
        api.taskFailure = APIError.requestFailed(429, "Wait")
        await refresh(viewport, api: api, revision: 1)
        api.taskFailure = nil
        await viewport.refresh(api: api, summaryQuery: query, dayQuery: query, date: "2026-10-03",
                               revision: 1, accountIdentity: "fixture-account")
        XCTAssertEqual(api.taskReads, 1)
        XCTAssertEqual(viewport.retryAt, now.addingTimeInterval(60))
        XCTAssertNotNil(viewport.errorMessage)
        XCTAssertFalse(viewport.isLoading)
        now = now.addingTimeInterval(60)
        await viewport.refresh(api: api, summaryQuery: query, dayQuery: query, date: "2026-10-03",
                               revision: 1, accountIdentity: "fixture-account", force: true)
        XCTAssertEqual(api.taskReads, 2)
        XCTAssertNil(viewport.retryAt)
        XCTAssertNil(viewport.errorMessage)
    }

    func testDateSwitchAfterNewRowsAndThrottledSummaryNeverRestoresObsoleteCounts() async {
        let api = CalendarViewportFixture()
        let viewport = CalendarAgendaViewport()
        await refresh(viewport, api: api, revision: 1)
        api.version = "two"
        api.summaryFailure = APIError.requestFailed(429, "Wait")
        await refresh(viewport, api: api, revision: 2)
        XCTAssertNil(presentation(viewport).summary)
        await viewport.refresh(api: api, summaryQuery: query, dayQuery: query, date: "2026-10-03",
                               revision: 2, accountIdentity: "fixture-account")
        let next = viewport.presentation(summaryQuery: query, dayQuery: query, date: "2026-10-03",
                                         accountIdentity: "fixture-account")
        XCTAssertNil(next.summary)
        XCTAssertNil(next.selectedTaskCount)
        XCTAssertNotNil(next.errorMessage)
        XCTAssertEqual(api.taskReads, 2)
        XCTAssertEqual(api.summaryVersions, ["one", "two"])
    }

    func testDateSwitchDuringCooldownRetiresPreviousDayBeforeAnyRead() async {
        let api = CalendarViewportFixture()
        var now = Date(timeIntervalSince1970: 1_800_000_000)
        let viewport = CalendarAgendaViewport(now: { now })
        await refresh(viewport, api: api, revision: 1)
        api.summaryFailure = APIError.requestFailed(429, "Wait")
        await refresh(viewport, api: api, revision: 2)
        let reads = api.taskReads
        await viewport.refresh(api: api, summaryQuery: query, dayQuery: query, date: "2026-10-03",
            revision: 2, accountIdentity: "fixture-account")
        XCTAssertEqual(api.taskReads, reads)
        XCTAssertTrue(viewport.tasks?.items.isEmpty == true, "Previous-day rows cannot appear beneath the new date")
        XCTAssertNil(viewport.tasks?.collectionVersion)
        XCTAssertNotNil(viewport.errorMessage)
        XCTAssertEqual(viewport.summary?.collectionVersion, "one", "Matching same-month counts remain usable")
        api.summaryFailure = nil
        now = now.addingTimeInterval(61)
        await viewport.refresh(api: api, summaryQuery: query, dayQuery: query, date: "2026-10-03",
            revision: 2, accountIdentity: "fixture-account")
        XCTAssertEqual(api.taskReads, reads + 1, "New selection remains eligible for a fresh read")
    }

    func testRecolorSupersedesHeldDayReadAtUnchangedCollectionVersion() async {
        let api = CalendarViewportFixture()
        api.tagColor = "#FF0000"
        let viewport = CalendarAgendaViewport()
        await refresh(viewport, api: api, revision: 1)
        viewport.tasks?.visibleTaskID = 42
        viewport.tasks?.pinnedTaskIDs = [42]

        api.tagColor = "#0000FF"
        api.holdNextTask = true
        let oldRefresh = Task { await refresh(viewport, api: api, revision: 2) }
        for _ in 0..<10_000 {
            if api.taskWaiter != nil { break }
            await Task.yield()
        }
        XCTAssertNotNil(api.taskWaiter)

        api.tagColor = "#00FF00"
        let replacement = Task { await refresh(viewport, api: api, revision: 3) }
        for _ in 0..<10_000 {
            if api.taskReads == 3 { break }
            await Task.yield()
        }
        XCTAssertEqual(api.taskReads, 3, "The new revision must own a fresh day read")
        api.taskWaiter?.resume()
        api.taskWaiter = nil
        await oldRefresh.value
        await replacement.value

        XCTAssertEqual(viewport.tasks?.items.first?.tagDisplay?.first?.colorHex, "#00FF00")
        XCTAssertEqual(viewport.tasks?.collectionVersion, "one")
        XCTAssertEqual(viewport.tasks?.visibleTaskID, 42)
        XCTAssertEqual(viewport.tasks?.pinnedTaskIDs, [42])
        XCTAssertNil(viewport.errorMessage)
        XCTAssertFalse(viewport.isLoading)

        await refresh(viewport, api: api, revision: 3)
        XCTAssertEqual(api.taskReads, 3, "Only the replacement revision is accepted")
    }

    func testPinnedShortPageRecolorResumesAcrossOrdinaryAndForcedRetries() async {
        await assertPinnedShortPageRecolorResumes(revision: 2)
    }

    func testForcedSameRevisionRecolorResumesAcrossOrdinaryAndForcedRetries() async {
        await assertPinnedShortPageRecolorResumes(revision: 1)
    }

    private func assertPinnedShortPageRecolorResumes(revision: Int) async {
        for forceRetry in [false, true] {
            let api = CalendarShortPageFixture()
            let viewport = CalendarAgendaViewport()
            await refreshPinnedWindow(viewport, api: api)
            api.pageLength = 20
            api.tagColor = "#00FF00"

            for attempt in 0..<3 {
                let before = api.requests.count
                await viewport.refresh(api: api, summaryQuery: query, dayQuery: query, date: "2026-10-02",
                    revision: revision, accountIdentity: "fixture-account", force: attempt == 0 ? revision == 1 : forceRetry)
                XCTAssertLessThanOrEqual(api.requests.count - before, PagedRefillPolicy.maximumReads)
                if attempt < 2 {
                    XCTAssertTrue(viewport.tasks?.hasPendingRefill == true)
                    XCTAssertEqual(viewport.tasks?.items.last?.tagDisplay?.first?.colorHex, "#FF0000")
                }
                if attempt == 1 {
                    XCTAssertEqual(api.requests[before].cursor, "offset-120", "A retry must continue staged pages")
                }
            }

            XCTAssertFalse(viewport.tasks?.hasPendingRefill == true)
            XCTAssertNil(viewport.tasks?.errorMessage)
            XCTAssertEqual(viewport.tasks?.items.count, 300)
            XCTAssertEqual(viewport.tasks?.visibleTaskID, 300)
            XCTAssertEqual(viewport.tasks?.pinnedTaskIDs, [300])
            XCTAssertTrue(viewport.tasks?.items.allSatisfy { $0.tagDisplay?.first?.colorHex == "#00FF00" } == true)
            let reads = api.requests.count
            await viewport.refresh(api: api, summaryQuery: query, dayQuery: query, date: "2026-10-02",
                revision: revision, accountIdentity: "fixture-account")
            XCTAssertEqual(api.requests.count, reads)
        }
    }

    func testNewRecolorRevisionRetiresPendingCalendarRefill() async {
        let api = CalendarShortPageFixture()
        let viewport = CalendarAgendaViewport()
        await refreshPinnedWindow(viewport, api: api)
        api.pageLength = 20
        api.tagColor = "#0000FF"
        await viewport.refresh(api: api, summaryQuery: query, dayQuery: query, date: "2026-10-02",
            revision: 2, accountIdentity: "fixture-account")
        XCTAssertTrue(viewport.tasks?.hasPendingRefill == true)

        api.tagColor = "#00FF00"
        let before = api.requests.count
        await viewport.refresh(api: api, summaryQuery: query, dayQuery: query, date: "2026-10-02",
            revision: 3, accountIdentity: "fixture-account")
        XCTAssertNil(api.requests[before].cursor, "A genuinely new revision must discard staged old colors")
        for _ in 0..<2 {
            await viewport.refresh(api: api, summaryQuery: query, dayQuery: query, date: "2026-10-02",
                revision: 3, accountIdentity: "fixture-account", force: true)
        }
        XCTAssertFalse(viewport.tasks?.hasPendingRefill == true)
        XCTAssertTrue(viewport.tasks?.items.allSatisfy { $0.tagDisplay?.first?.colorHex == "#00FF00" } == true)
        XCTAssertEqual(viewport.tasks?.pinnedTaskIDs, [300])
    }

    private func refreshPinnedWindow(_ viewport: CalendarAgendaViewport, api: CalendarShortPageFixture, pageCount: Int = 6) async {
        await viewport.refresh(api: api, summaryQuery: query, dayQuery: query, date: "2026-10-02",
            revision: 1, accountIdentity: "fixture-account")
        for _ in 1..<pageCount {
            viewport.tasks?.visibleTaskID = viewport.tasks?.items.last?.id
            await viewport.tasks?.loadNext()
        }
        XCTAssertEqual(viewport.tasks?.items.count, pageCount * 50)
        viewport.tasks?.visibleTaskID = pageCount * 50
        viewport.tasks?.pinnedTaskIDs = [pageCount * 50]
    }

    private func refresh(_ viewport: CalendarAgendaViewport, api: CalendarViewportFixture, revision: Int) async {
        await viewport.refresh(api: api, summaryQuery: query, dayQuery: query, date: "2026-10-02",
            revision: revision, accountIdentity: "fixture-account")
    }
}

@MainActor
private final class CalendarShortPageFixture: CalendarPagingAPIProviding {
    var version = "one"
    private(set) var lastSummaryVersion: String?
    var pageLength = 50
    var tagColor = "#FF0000"
    private(set) var requests: [BoardPageRequest] = []
    private(set) var summaryReads = 0

    func getCalendarDaysSummary(_ query: CalendarPageQuery) async throws -> CalendarDaysSummary {
        summaryReads += 1
        lastSummaryVersion = query.collectionVersion
        return CalendarDaysSummary(days: [CalendarDayCount(date: "2026-10-02", totalCount: 300)], collectionVersion: version)
    }

    func getCalendarDayTaskPage(_ query: CalendarPageQuery, date: String,
                                page: BoardPageRequest) async throws -> CollectionPageResponse<KanbanTask> {
        requests.append(page)
        let start = page.cursor.flatMap { Int($0.replacingOccurrences(of: "offset-", with: "")) }
            ?? page.anchorID.map { $0 - 1 } ?? 0
        let end = min(300, start + pageLength)
        let tasks = (start..<end).map { offset in
            var task = KanbanTask.blank(boardId: 3, columnName: "Open")
            task.id = offset + 1
            task.workspaceId = 7
            task.tags = "Exact"
            task.tagDisplay = [TagDisplay(workspaceId: 7, rawName: "Exact", tagId: 3,
                name: "Exact", colorHex: tagColor)]
            return task
        }
        return CollectionPageResponse(items: tasks, nextCursor: end < 300 ? "offset-\(end)" : nil,
            collectionVersion: version, totalCount: page.cursor == nil ? 300 : nil,
            isAnchoredWindow: page.anchorID != nil)
    }
}

@MainActor
private final class CalendarViewportFixture: CalendarPagingAPIProviding {
    var version = "one"
    var emptyDay = false
    var taskID = 42
    var dayCount = 10_000
    var taskFailure: Error?
    var summaryFailure: Error?
    var changeOnNextSummary = false
    var holdSummary = false
    var hasMore = false
    var tagColor: String?
    var holdNextTask = false
    var taskWaiter: CheckedContinuation<Void, Never>?
    var summaryWaiter: CheckedContinuation<Void, Never>?
    private(set) var taskReads = 0
    private(set) var summaryVersions: [String?] = []

    func getCalendarDaysSummary(_ query: CalendarPageQuery) async throws -> CalendarDaysSummary {
        summaryVersions.append(query.collectionVersion)
        if holdSummary { await withCheckedContinuation { summaryWaiter = $0 } }
        if let summaryFailure { throw summaryFailure }
        if changeOnNextSummary {
            changeOnNextSummary = false
            version = "two"
            throw APIError.requestFailed(409, "Changed", rawBody: #"{"code":"paging_collection_changed"}"#)
        }
        return CalendarDaysSummary(days: emptyDay ? [] : [CalendarDayCount(date: "2026-10-02", totalCount: dayCount)],
                                   collectionVersion: version)
    }

    func getCalendarDayTaskPage(_ query: CalendarPageQuery, date: String,
                                page: BoardPageRequest) async throws -> CollectionPageResponse<KanbanTask> {
        taskReads += 1
        if let taskFailure { throw taskFailure }
        var task = KanbanTask.blank(boardId: 3, columnName: "Open")
        task.id = taskID
        task.workspaceId = 7
        if let tagColor {
            task.tags = "Exact"
            task.tagDisplay = [TagDisplay(workspaceId: 7, rawName: "Exact", tagId: 3,
                name: "Exact", colorHex: tagColor)]
        }
        if holdNextTask {
            holdNextTask = false
            await withCheckedContinuation { taskWaiter = $0 }
        }
        return CollectionPageResponse(items: emptyDay ? [] : [task], nextCursor: hasMore ? "next" : nil,
            collectionVersion: version, totalCount: emptyDay ? 0 : dayCount, isAnchoredWindow: false)
    }
}
