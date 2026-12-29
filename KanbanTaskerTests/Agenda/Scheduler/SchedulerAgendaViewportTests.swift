import XCTest
@testable import KanbanTasker

@MainActor
final class SchedulerAgendaViewportTests: XCTestCase {
    func testNamedZoneChangeRetiresProjectionAndCursorEvenWithSameBoundaryOffsets() async throws {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "America/Detroit")!
        let first = try SchedulerPageQuery(scope: .current, workspaceID: 7,
            selectedDate: SchedulerFixture.date("2026-10-03T12:00:00Z"), mode: .day, calendar: calendar)
        calendar.timeZone = TimeZone(identifier: "America/New_York")!
        let second = try SchedulerPageQuery(scope: .current, workspaceID: 7,
            selectedDate: SchedulerFixture.date("2026-10-03T12:00:00Z"), mode: .day, calendar: calendar)
        XCTAssertEqual(first.from, second.from)
        XCTAssertEqual(first.to, second.to)
        let api = SchedulerFixtureAPI(), viewport = SchedulerAgendaViewport()
        await viewport.refresh(api: api, query: first, accountIdentity: "owner", revision: 1)
        await viewport.continueWindow(previous: false, api: api, query: first, accountIdentity: "owner", revision: 1)
        let oldWindow = try XCTUnwrap(viewport.window)
        api.projection = SchedulerFixture.replacement
        await viewport.refresh(api: api, query: second, accountIdentity: "owner", revision: 1)
        let request = try XCTUnwrap(api.requests.last)
        XCTAssertNil(request.projection); XCTAssertNil(request.version); XCTAssertNil(request.page.cursor)
        XCTAssertNil(request.page.anchorID); XCTAssertNil(request.page.beforeID)
        XCTAssertEqual(request.query.timeZoneID, "America/New_York")
        XCTAssertFalse(viewport.window === oldWindow)
        XCTAssertEqual(viewport.projectionID, SchedulerFixture.replacement)
        XCTAssertFalse(viewport.owns(query: first, accountIdentity: "owner"))
        viewport.close()
    }

    func testDeletedOccurrenceEvidenceSurvivesEvictionAndPagingBackUntilNewProjection() async throws {
        let api = SchedulerFixtureAPI(), viewport = SchedulerAgendaViewport(), query = try SchedulerFixture.query()
        api.uniqueTaskIDs = true
        var deleted = false
        await viewport.refresh(api: api, query: query, accountIdentity: "owner", revision: 1,
                               isDeleted: { task, workspace in deleted && task == 1 && workspace == 7 })
        deleted = true
        api.failNext = APIError.requestFailed(503, "Unavailable")
        await viewport.refresh(api: api, query: query, accountIdentity: "owner", revision: 2)
        XCTAssertEqual(viewport.deletedOccurrenceIDs, [1])
        for _ in 0..<8 {
            viewport.window?.visibleTaskID = viewport.window?.items.last?.id
            await viewport.continueWindow(previous: false, api: api, query: query, accountIdentity: "owner", revision: 2)
        }
        XCTAssertFalse(viewport.window!.items.contains { $0.id == 1 })
        func snapshot() -> SchedulerVisibleSnapshot {
            SchedulerVisibleSnapshot(items: viewport.window!.items, totalCount: viewport.window!.totalCount,
                                     knownDeletedOccurrenceIDs: viewport.deletedOccurrenceIDs) { task, _ in task == 1 }
        }
        XCTAssertEqual(snapshot().totalCount, 999)
        XCTAssertTrue(snapshot().dayCountsAreStale)
        for _ in 0..<8 {
            viewport.window?.visibleTaskID = viewport.window?.items.first?.id
            await viewport.continueWindow(previous: true, api: api, query: query, accountIdentity: "owner", revision: 2)
        }
        XCTAssertTrue(viewport.window!.items.contains { $0.id == 1 })
        XCTAssertEqual(snapshot().totalCount, 999, "Returning to the occurrence must not subtract it twice")
        api.projection = SchedulerFixture.replacement; api.version = "two"; api.omitOccurrence = 1
        await viewport.refresh(api: api, query: query, accountIdentity: "owner", revision: 2)
        XCTAssertTrue(viewport.deletedOccurrenceIDs.isEmpty)
        XCTAssertFalse(snapshot().dayCountsAreStale)
        viewport.close()
        XCTAssertTrue(viewport.deletedOccurrenceIDs.isEmpty)
    }

    func testCanceledPresentationJoinsExistingBoundedGridFill() async throws {
        let api = SchedulerFixtureAPI(), viewport = SchedulerAgendaViewport(), query = try SchedulerFixture.query(), gate = SchedulerGate()
        await viewport.refresh(api: api, query: query, accountIdentity: "owner", revision: 1)
        api.hold = gate
        let original = Task { await viewport.fillGrid(api: api, query: query, accountIdentity: "owner", revision: 1) }
        await fulfillment(of: [gate.enteredExpectation], timeout: 3)
        original.cancel() // Grid → Agenda cancels the presentation's waiter, not its bounded read.
        let replacement = Task { await viewport.fillGrid(api: api, query: query, accountIdentity: "owner", revision: 1) }
        await Task.yield()
        XCTAssertTrue(viewport.isFillingGrid)
        gate.release(); await original.value; await replacement.value
        XCTAssertEqual(viewport.window?.items.count, 300)
        XCTAssertEqual(api.requests.count, 6)
        XCTAssertFalse(viewport.isFillingGrid)
    }

    func testSameAccountRevisionCanFillWhileRetiredFillIsStillSuspended() async throws {
        let oldAPI = SchedulerFixtureAPI(), newAPI = SchedulerFixtureAPI(), viewport = SchedulerAgendaViewport()
        let query = try SchedulerFixture.query(), gate = SchedulerGate()
        await viewport.refresh(api: oldAPI, query: query, accountIdentity: "owner", revision: 1)
        oldAPI.hold = gate
        let old = Task { await viewport.fillGrid(api: oldAPI, query: query, accountIdentity: "owner", revision: 1) }
        await fulfillment(of: [gate.enteredExpectation], timeout: 3)
        newAPI.projection = SchedulerFixture.replacement; newAPI.version = "two"
        await viewport.refresh(api: newAPI, query: query, accountIdentity: "owner", revision: 2)
        await viewport.fillGrid(api: newAPI, query: query, accountIdentity: "owner", revision: 2)
        XCTAssertEqual(viewport.window?.items.count, 300)
        gate.release(); await old.value
        XCTAssertEqual(viewport.projectionID, SchedulerFixture.replacement)
        XCTAssertEqual(viewport.window?.items.count, 300)
        XCTAssertEqual(oldAPI.requests.count, 2)
        XCTAssertFalse(viewport.isFillingGrid)
    }

    func testGridFillCanRebaseWithoutCancelingItsOwnRecovery() async throws {
        let api = SchedulerFixtureAPI(), viewport = SchedulerAgendaViewport(), query = try SchedulerFixture.query()
        await viewport.refresh(api: api, query: query, accountIdentity: "owner", revision: 1)
        api.failNext = Self.changed; api.projection = SchedulerFixture.replacement; api.version = "two"
        await viewport.fillGrid(api: api, query: query, accountIdentity: "owner", revision: 1)
        XCTAssertEqual(viewport.projectionID, SchedulerFixture.replacement)
        XCTAssertEqual(viewport.window?.items.count, 50)
        XCTAssertNil(viewport.errorMessage)
        XCTAssertFalse(viewport.isFillingGrid)
        XCTAssertEqual(api.requests.count, 3)
    }

    func testFailedRefreshAfterDeletionKeepsRowsAndCountsConsistent() async throws {
        let api = SchedulerFixtureAPI(), viewport = SchedulerAgendaViewport(), query = try SchedulerFixture.query(.month)
        await viewport.refresh(api: api, query: query, accountIdentity: "owner", revision: 1)
        let original = try XCTUnwrap(viewport.window)
        api.failNext = APIError.requestFailed(503, "Temporarily unavailable")
        await viewport.refresh(api: api, query: query, accountIdentity: "owner", revision: 2)
        XCTAssertTrue(viewport.window === original)
        XCTAssertNotNil(viewport.errorMessage)
        let snapshot = SchedulerVisibleSnapshot(items: original.items, totalCount: original.totalCount) {
            task, workspace in task == 42 && workspace == 7
        }
        XCTAssertTrue(snapshot.items.isEmpty)
        XCTAssertEqual(snapshot.totalCount, 950)
        XCTAssertTrue(snapshot.dayCountsAreStale)
        XCTAssertEqual(viewport.days?.count(on: query.fromDate), 1_000, "Server state remains intact; presentation marks it stale")
        XCTAssertFalse(viewport.owns(query: query, accountIdentity: "other"))
    }

    func testHeldGridFillCannotPublishAfterAccountReplacement() async throws {
        let oldAPI = SchedulerFixtureAPI(), newAPI = SchedulerFixtureAPI(), viewport = SchedulerAgendaViewport()
        let query = try SchedulerFixture.query(), gate = SchedulerGate()
        await viewport.refresh(api: oldAPI, query: query, accountIdentity: "old", revision: 1)
        XCTAssertTrue(viewport.owns(query: query, accountIdentity: "old"))
        XCTAssertFalse(viewport.owns(query: query, accountIdentity: "new"))
        oldAPI.hold = gate
        let fill = Task { await viewport.fillGrid(api: oldAPI, query: query, accountIdentity: "old", revision: 1) }
        await fulfillment(of: [gate.enteredExpectation], timeout: 3)
        newAPI.projection = SchedulerFixture.replacement; newAPI.version = "new"
        await viewport.refresh(api: newAPI, query: query, accountIdentity: "new", revision: 1)
        gate.release(); await fill.value
        XCTAssertTrue(viewport.owns(query: query, accountIdentity: "new"))
        XCTAssertEqual(viewport.projectionID, SchedulerFixture.replacement)
        XCTAssertEqual(viewport.window?.items.count, 50)
        XCTAssertEqual(oldAPI.requests.count, 2)
        XCTAssertFalse(viewport.isFillingGrid)
    }

    func testGridFillIsBoundedAndLeavesLargeSchedulesExplicitlyPartial() async throws {
        let api = SchedulerFixtureAPI(), viewport = SchedulerAgendaViewport(), query = try SchedulerFixture.query()
        await viewport.refresh(api: api, query: query, accountIdentity: "owner", revision: 1)
        await viewport.fillGrid(api: api, query: query, accountIdentity: "owner", revision: 1)
        XCTAssertEqual(viewport.window?.items.count, 300)
        XCTAssertEqual(viewport.window?.totalCount, 1000)
        XCTAssertEqual(api.requests.count, 6)
        XCTAssertTrue(viewport.window?.hasMore == true)
        XCTAssertFalse(viewport.window?.hasEarlier == true)
        await viewport.fillGrid(api: api, query: query, accountIdentity: "owner", revision: 1)
        XCTAssertEqual(api.requests.count, 6)
        XCTAssertFalse(viewport.isFillingGrid)
    }

    func testGridFillRejectsWrongAccountAndStopsAfterFailure() async throws {
        let api = SchedulerFixtureAPI(), viewport = SchedulerAgendaViewport(), query = try SchedulerFixture.query()
        await viewport.refresh(api: api, query: query, accountIdentity: "owner", revision: 1)
        await viewport.fillGrid(api: api, query: query, accountIdentity: "other", revision: 1)
        XCTAssertEqual(api.requests.count, 1)
        api.failNext = APIError.requestFailed(503, "Temporarily unavailable")
        await viewport.fillGrid(api: api, query: query, accountIdentity: "owner", revision: 1)
        XCTAssertEqual(api.requests.count, 2)
        XCTAssertEqual(viewport.window?.items.count, 50)
        XCTAssertNotNil(viewport.errorMessage)
        XCTAssertFalse(viewport.isFillingGrid)
    }

    func testSparseSameProjectionRefreshResumesWithoutLosingVisibleOccurrence() async throws {
        let api = SchedulerFixtureAPI(), viewport = SchedulerAgendaViewport()
        let query = try SchedulerFixture.query()
        await viewport.refresh(api: api, query: query, accountIdentity: "owner", revision: 1)
        for _ in 0..<5 { await viewport.continueWindow(previous: false, api: api, query: query, accountIdentity: "owner", revision: 1) }
        let old = viewport.window!, ids = old.items.map(\.id)
        old.visibleTaskID = ids.last; old.pinnedTaskIDs = [ids.last!]
        api.version = "two"; api.pageLength = 20
        for _ in 0..<2 {
            let reads = api.requests.count
            await viewport.refresh(api: api, query: query, accountIdentity: "owner", revision: 1, force: true)
            XCTAssertEqual(api.requests.count - reads, 6)
            XCTAssertTrue(viewport.window === old); XCTAssertEqual(old.items.map(\.id), ids)
            XCTAssertEqual(viewport.errorMessage, PagedRefillPolicy.continuationMessage)
        }
        await viewport.refresh(api: api, query: query, accountIdentity: "owner", revision: 1, force: true)
        XCTAssertEqual(viewport.window?.items.map(\.id), ids); XCTAssertEqual(viewport.window?.restorationID, ids.last)
        XCTAssertEqual(viewport.days?.collectionVersion, "two"); XCTAssertNil(viewport.errorMessage)
        viewport.close()
    }
    func testThousandOccurrencesTraverseForwardAndBackWith300RetentionAndFullCounts() async throws {
        let api = SchedulerFixtureAPI(), viewport = SchedulerAgendaViewport()
        let query = try SchedulerFixture.query()
        await viewport.refresh(api: api, query: query, accountIdentity: "owner", revision: 1)
        for _ in 0..<22 {
            viewport.window?.visibleTaskID = viewport.window?.items.last?.id
            await viewport.continueWindow(previous: false, api: api, query: query, accountIdentity: "owner", revision: 1)
            XCTAssertLessThanOrEqual(viewport.window?.items.count ?? 0, 300)
        }
        XCTAssertEqual(viewport.window?.items.last?.id, 1000)
        XCTAssertEqual(viewport.window?.totalCount, 1000); XCTAssertEqual(viewport.days?.count(on: query.fromDate), 1000)
        for _ in 0..<22 {
            viewport.window?.visibleTaskID = viewport.window?.items.first?.id
            await viewport.continueWindow(previous: true, api: api, query: query, accountIdentity: "owner", revision: 1)
            XCTAssertLessThanOrEqual(viewport.window?.items.count ?? 0, 300)
        }
        XCTAssertEqual(viewport.window?.items.first?.id, 1)
        XCTAssertTrue(api.requests.contains(where: { $0.page.beforeID != nil }))
        XCTAssertTrue(api.requests.allSatisfy({ $0.page.pageSize == 50 }))
    }

    func testSameProjectionRefreshKeepsRealOrdinalAndLatestVisibleInput() async throws {
        let api = SchedulerFixtureAPI(), viewport = SchedulerAgendaViewport(), gate = SchedulerGate()
        let query = try SchedulerFixture.query()
        await viewport.refresh(api: api, query: query, accountIdentity: "owner", revision: 1)
        for _ in 0..<8 {
            viewport.window?.visibleTaskID = viewport.window?.items.last?.id
            await viewport.continueWindow(previous: false, api: api, query: query, accountIdentity: "owner", revision: 1)
        }
        let old = try XCTUnwrap(viewport.window), first = old.items[60].id, latest = old.items[100].id
        old.visibleTaskID = first
        api.hold = gate
        let refresh = Task { await viewport.refresh(api: api, query: query, accountIdentity: "owner", revision: 1, force: true) }
        await fulfillment(of: [gate.enteredExpectation], timeout: 3); old.visibleTaskID = latest
        gate.release(); await refresh.value
        XCTAssertEqual(viewport.window?.visibleTaskID, latest)
        XCTAssertEqual(viewport.window?.restorationID, latest)
        XCTAssertEqual(viewport.projectionID, SchedulerFixture.projection)
        XCTAssertFalse(viewport.didResetProjection)
    }

    func testChangedProjectionRebasesOnceWithoutOldOrdinalOrCursor() async throws {
        let api = SchedulerFixtureAPI(), viewport = SchedulerAgendaViewport(), query = try SchedulerFixture.query()
        await viewport.refresh(api: api, query: query, accountIdentity: "owner", revision: 1)
        for _ in 0..<8 {
            viewport.window?.visibleTaskID = viewport.window?.items.last?.id
            await viewport.continueWindow(previous: false, api: api, query: query, accountIdentity: "owner", revision: 1)
        }
        api.failNext = Self.changed
        api.projection = SchedulerFixture.replacement; api.version = "two"
        await viewport.continueWindow(previous: false, api: api, query: query, accountIdentity: "owner", revision: 1)
        XCTAssertEqual(viewport.projectionID, SchedulerFixture.replacement)
        XCTAssertEqual(viewport.window?.items.first?.id, 1)
        let newRequest = try XCTUnwrap(api.requests.last)
        XCTAssertNil(newRequest.page.anchorID); XCTAssertNil(newRequest.page.beforeID); XCTAssertNil(newRequest.page.cursor)
        XCTAssertNil(newRequest.projection); XCTAssertNil(newRequest.version)
        XCTAssertTrue(viewport.didResetProjection)
    }

    func testHeldDayCountsResampleLatestSameProjectionVisibleAndPinnedEntries() async throws {
        let api = SchedulerFixtureAPI(), viewport = SchedulerAgendaViewport(), query = try SchedulerFixture.query(), gate = SchedulerGate()
        await viewport.refresh(api: api, query: query, accountIdentity: "owner", revision: 1)
        let old = try XCTUnwrap(viewport.window); old.visibleTaskID = 10
        api.dayHold = gate
        let refresh = Task { await viewport.refresh(api: api, query: query, accountIdentity: "owner", revision: 1, force: true) }
        await fulfillment(of: [gate.enteredExpectation], timeout: 3)
        old.visibleTaskID = 42; old.pinnedTaskIDs = [42, 43]
        gate.release(); await refresh.value
        XCTAssertEqual(viewport.window?.visibleTaskID, 42); XCTAssertEqual(viewport.window?.restorationID, 42)
        XCTAssertEqual(viewport.window?.pinnedTaskIDs, [42, 43]); XCTAssertEqual(viewport.projectionID, SchedulerFixture.projection)
    }

    func testHeldDayCountsRejectPublicationIfLatestSameProjectionPinIsOutsideCandidate() async throws {
        let api = SchedulerFixtureAPI(), viewport = SchedulerAgendaViewport(), query = try SchedulerFixture.query(), gate = SchedulerGate()
        await viewport.refresh(api: api, query: query, accountIdentity: "owner", revision: 1)
        let old = try XCTUnwrap(viewport.window)
        // An independent selected draft may pin a retained entry while the replacement page is held.
        api.omitOccurrence = 42; api.dayHold = gate
        let refresh = Task { await viewport.refresh(api: api, query: query, accountIdentity: "owner", revision: 1, force: true) }
        await fulfillment(of: [gate.enteredExpectation], timeout: 3)
        old.visibleTaskID = 42; old.pinnedTaskIDs = [42]
        gate.release(); await refresh.value
        XCTAssertTrue(viewport.window === old); XCTAssertEqual(viewport.window?.visibleTaskID, 42)
        XCTAssertTrue(viewport.window?.items.contains(where: { $0.id == 42 }) == true)
        XCTAssertNotNil(viewport.errorMessage)
    }

    func testHeldReplacementDayCountsNeverRelabelOldRowsOrAdmitOldCallbackOrdinal() async throws {
        let api = SchedulerFixtureAPI(), viewport = SchedulerAgendaViewport(), query = try SchedulerFixture.query(), gate = SchedulerGate()
        await viewport.refresh(api: api, query: query, accountIdentity: "owner", revision: 1)
        let old = try XCTUnwrap(viewport.window), clicked = try XCTUnwrap(old.items.first)
        XCTAssertTrue(viewport.canOpen(clicked, projectionID: SchedulerFixture.projection))
        api.projection = SchedulerFixture.replacement; api.version = "two"; api.dayHold = gate
        let refresh = Task { await viewport.refresh(api: api, query: query, accountIdentity: "owner", revision: 2) }
        await fulfillment(of: [gate.enteredExpectation], timeout: 3)
        XCTAssertTrue(viewport.window === old); XCTAssertEqual(viewport.projectionID, SchedulerFixture.projection)
        XCTAssertFalse(viewport.canOpen(clicked, projectionID: SchedulerFixture.replacement))
        XCTAssertFalse(viewport.canOpen(clicked, projectionID: SchedulerFixture.projection))
        gate.release(); await refresh.value
        XCTAssertEqual(viewport.projectionID, SchedulerFixture.replacement)
        XCTAssertFalse(viewport.canOpen(clicked, projectionID: SchedulerFixture.projection))
        XCTAssertTrue(viewport.canOpen(clicked, projectionID: SchedulerFixture.replacement))
        XCTAssertNil(viewport.window?.visibleTaskID); XCTAssertTrue(viewport.window?.pinnedTaskIDs.isEmpty == true)
    }

    func testHeldTaskMetadataRechecksAdmissionDuringSameRevisionReplacementStaging() async throws {
        let api = SchedulerFixtureAPI(), viewport = SchedulerAgendaViewport(), query = try SchedulerFixture.query()
        let taskGate = SchedulerGate(), dayGate = SchedulerGate()
        await viewport.refresh(api: api, query: query, accountIdentity: "owner", revision: 1)
        let clicked = try XCTUnwrap(viewport.window?.items.first), capturedProjection = try XCTUnwrap(viewport.projectionID)
        XCTAssertTrue(viewport.canOpen(clicked, projectionID: capturedProjection))
        api.taskHold = taskGate
        // This is the same admission policy used before and after the actual View metadata await.
        let lookup = Task {
            _ = try await api.getScheduleTask(clicked.taskId, workspaceID: clicked.workspaceId)
            return viewport.canOpen(clicked, projectionID: capturedProjection)
        }
        await fulfillment(of: [taskGate.enteredExpectation], timeout: 3)
        api.failNext = Self.changed; api.projection = SchedulerFixture.replacement; api.version = "two"; api.dayHold = dayGate
        let replacement = Task { await viewport.continueWindow(previous: false, api: api, query: query, accountIdentity: "owner", revision: 1) }
        await fulfillment(of: [dayGate.enteredExpectation], timeout: 3)
        XCTAssertEqual(viewport.projectionID, capturedProjection); XCTAssertTrue(viewport.isLoading)
        taskGate.release()
        let mayOpen = try await lookup.value
        XCTAssertFalse(mayOpen, "Accepted old ID alone is insufficient while replacement counts are staged")
        dayGate.release(); await replacement.value
        XCTAssertFalse(viewport.canOpen(clicked, projectionID: capturedProjection))
        let currentProjection = try XCTUnwrap(viewport.projectionID), current = try XCTUnwrap(viewport.window?.items.first)
        _ = try await api.getScheduleTask(current.taskId, workspaceID: current.workspaceId)
        XCTAssertTrue(viewport.canOpen(current, projectionID: currentProjection), "A current settled point lookup still admits the editor")
    }

    func testHeldOldDateAndAccountCannotPublishIntoReplacementScope() async throws {
        let oldAPI = SchedulerFixtureAPI(), newAPI = SchedulerFixtureAPI(), viewport = SchedulerAgendaViewport(), gate = SchedulerGate()
        oldAPI.hold = gate
        let oldQuery = try SchedulerFixture.query(), newQuery = try SchedulerFixture.query(.month, scope: .all)
        let old = Task { await viewport.refresh(api: oldAPI, query: oldQuery, accountIdentity: "account1", revision: 1) }
        await fulfillment(of: [gate.enteredExpectation], timeout: 3)
        newAPI.projection = SchedulerFixture.replacement
        await viewport.refresh(api: newAPI, query: newQuery, accountIdentity: "account2", revision: 1)
        gate.release(); await old.value
        XCTAssertEqual(viewport.projectionID, SchedulerFixture.replacement)
        XCTAssertEqual(newAPI.requests.first?.query.identity, newQuery.identity)
        XCTAssertEqual(oldAPI.dayReads, 0)
        XCTAssertEqual(viewport.window?.items.count, 50)
    }

    func test202PollHonorsInitialAndStatusRetryAfterThenReadsExactProjection() async throws {
        let api = SchedulerFixtureAPI(); api.preparing = true
        var delays: [TimeInterval] = []
        let viewport = SchedulerAgendaViewport(sleep: { delays.append($0) })
        await viewport.refresh(api: api, query: try SchedulerFixture.query(), accountIdentity: "owner", revision: 1)
        XCTAssertEqual(delays, [7, 9]); XCTAssertEqual(api.statusReads, 2)
        XCTAssertEqual(api.requests.last?.projection, SchedulerFixture.projection)
        XCTAssertEqual(viewport.window?.totalCount, 1000); XCTAssertFalse(viewport.isPreparing)
    }

    func testLongRetryAfterTimesOutWithoutEarlyPollOrEmptyPublication() async throws {
        let api = SchedulerFixtureAPI(); api.preparing = true; api.initialDelay = 120
        var sleeps = 0
        let viewport = SchedulerAgendaViewport(sleep: { _ in sleeps += 1 })
        await viewport.refresh(api: api, query: try SchedulerFixture.query(), accountIdentity: "owner", revision: 1)
        XCTAssertEqual(api.statusReads, 0); XCTAssertEqual(sleeps, 0)
        XCTAssertNil(viewport.window); XCTAssertNotNil(viewport.errorMessage); XCTAssertNotNil(viewport.retryAt)
    }

    func testFailedPreparationIsTerminalAndNeverReadsDataAgain() async throws {
        let api = SchedulerFixtureAPI(); api.preparing = true; api.failedPreparation = true
        let viewport = SchedulerAgendaViewport(sleep: { _ in })
        await viewport.refresh(api: api, query: try SchedulerFixture.query(), accountIdentity: "owner", revision: 1)
        XCTAssertEqual(api.requests.count, 1); XCTAssertEqual(api.statusReads, 1)
        XCTAssertNil(viewport.window); XCTAssertNotNil(viewport.errorMessage)
    }

    func testCurrentCancellationDuringPollingPublishesNoReadyWindow() async throws {
        let api = SchedulerFixtureAPI(), gate = SchedulerGate(); api.preparing = true
        let viewport = SchedulerAgendaViewport(sleep: { _ in await gate.hold() })
        let query = try SchedulerFixture.query()
        let read = Task { await viewport.refresh(api: api, query: query, accountIdentity: "owner", revision: 1) }
        await fulfillment(of: [gate.enteredExpectation], timeout: 3); read.cancel(); await Task.yield(); gate.release(); await read.value
        XCTAssertEqual(api.statusReads, 0); XCTAssertNil(viewport.window); XCTAssertFalse(viewport.isLoading)
    }

    func testDeniedContinuationClearsRowsCountsAndProjection() async throws {
        for status in [401, 402, 403, 404] {
            let api = SchedulerFixtureAPI(), viewport = SchedulerAgendaViewport(), query = try SchedulerFixture.query()
            await viewport.refresh(api: api, query: query, accountIdentity: "owner", revision: 1)
            api.failNext = APIError.requestFailed(status, "Unavailable")
            await viewport.continueWindow(previous: false, api: api, query: query, accountIdentity: "owner", revision: 1)
            XCTAssertNil(viewport.window); XCTAssertNil(viewport.days); XCTAssertNil(viewport.projectionID)
        }
    }

    func testTransientContinuationRetainsOwnedRowsAndCounts() async throws {
        for status in [429, 503] {
            let api = SchedulerFixtureAPI(), viewport = SchedulerAgendaViewport(), query = try SchedulerFixture.query()
            await viewport.refresh(api: api, query: query, accountIdentity: "owner", revision: 1)
            api.failNext = APIError.requestFailed(status, "Try later")
            await viewport.continueWindow(previous: false, api: api, query: query, accountIdentity: "owner", revision: 1)
            XCTAssertEqual(viewport.window?.items.count, 50); XCTAssertEqual(viewport.window?.totalCount, 1000)
            XCTAssertEqual(viewport.days?.count(on: query.fromDate), 1000)
        }
    }

    func testRepeatedRevisionConflictStopsAfterOneReadOnlyRebase() async throws {
        let api = SchedulerFixtureAPI(), viewport = SchedulerAgendaViewport()
        api.alwaysChanged = true
        await viewport.refresh(api: api, query: try SchedulerFixture.query(), accountIdentity: "owner", revision: 1)
        XCTAssertEqual(api.requests.count, 2); XCTAssertNil(viewport.window); XCTAssertNotNil(viewport.errorMessage)
    }

    func testContinuation429CannotBeBypassedByManualRefreshUntilCooldown() async throws {
        let api = SchedulerFixtureAPI(), query = try SchedulerFixture.query()
        var clock = SchedulerFixture.date("2026-10-03T12:00:00Z")
        let viewport = SchedulerAgendaViewport(now: { clock })
        await viewport.refresh(api: api, query: query, accountIdentity: "owner", revision: 1)
        api.failNext = APIError.requestFailed(429, "Try later")
        await viewport.continueWindow(previous: false, api: api, query: query, accountIdentity: "owner", revision: 1)
        let readCount = api.requests.count
        XCTAssertEqual(viewport.retryAt, clock.addingTimeInterval(60))
        await viewport.refresh(api: api, query: query, accountIdentity: "owner", revision: 1, force: true)
        XCTAssertEqual(api.requests.count, readCount)
        XCTAssertEqual(viewport.window?.items.count, 50)
        clock = clock.addingTimeInterval(61)
        await viewport.refresh(api: api, query: query, accountIdentity: "owner", revision: 1, force: true)
        XCTAssertGreaterThan(api.requests.count, readCount); XCTAssertNil(viewport.retryAt)
    }

    func testHeldReadyStatusAndReadyPageCannotPublishAfterPreparationDeadline() async throws {
        for holdStatus in [true, false] {
            let api = SchedulerFixtureAPI(), query = try SchedulerFixture.query(), gate = SchedulerGate()
            api.preparing = true; api.statusReads = 1
            if holdStatus { api.statusHold = gate } else { api.readyPageHold = gate }
            var clock = SchedulerFixture.date("2026-10-03T12:00:00Z")
            let viewport = SchedulerAgendaViewport(now: { clock }, sleep: { delay in clock = clock.addingTimeInterval(delay) })
            let read = Task { await viewport.refresh(api: api, query: query, accountIdentity: "owner", revision: 1) }
            await fulfillment(of: [gate.enteredExpectation], timeout: 3)
            clock = clock.addingTimeInterval(61); gate.release(); await read.value
            XCTAssertNil(viewport.window); XCTAssertNil(viewport.days); XCTAssertNotNil(viewport.errorMessage)
            XCTAssertEqual(api.dayReads, 0)
            XCTAssertEqual(api.requests.count, holdStatus ? 1 : 2)
        }
    }

    func testHeldForwardResponseCannotEvictNewlyVisibleProtectedPrefix() async throws {
        let api = SchedulerFixtureAPI(), viewport = SchedulerAgendaViewport(), query = try SchedulerFixture.query(), gate = SchedulerGate()
        await viewport.refresh(api: api, query: query, accountIdentity: "owner", revision: 1)
        for _ in 0..<5 {
            viewport.window?.visibleTaskID = viewport.window?.items.last?.id
            await viewport.continueWindow(previous: false, api: api, query: query, accountIdentity: "owner", revision: 1)
        }
        let window = try XCTUnwrap(viewport.window)
        XCTAssertEqual(window.items.count, 300)
        window.visibleTaskID = window.items.last?.id; api.hold = gate
        let next = Task { await viewport.continueWindow(previous: false, api: api, query: query, accountIdentity: "owner", revision: 1) }
        await fulfillment(of: [gate.enteredExpectation], timeout: 3); window.visibleTaskID = 1; window.pinnedTaskIDs = [1]
        gate.release(); await next.value
        XCTAssertEqual(window.items.first?.id, 1); XCTAssertEqual(window.visibleTaskID, 1)
        XCTAssertEqual(window.items.count, 300)
    }

    func testHeldPriorRevisionCannotOverwriteFreshAcceptedRevision() async throws {
        let oldAPI = SchedulerFixtureAPI(), newAPI = SchedulerFixtureAPI(), viewport = SchedulerAgendaViewport(), query = try SchedulerFixture.query(), gate = SchedulerGate()
        oldAPI.hold = gate
        let old = Task { await viewport.refresh(api: oldAPI, query: query, accountIdentity: "owner", revision: 1) }
        await fulfillment(of: [gate.enteredExpectation], timeout: 3); newAPI.projection = SchedulerFixture.replacement; newAPI.version = "two"
        await viewport.refresh(api: newAPI, query: query, accountIdentity: "owner", revision: 2)
        gate.release(); await old.value
        XCTAssertEqual(viewport.projectionID, SchedulerFixture.replacement)
        XCTAssertEqual(viewport.window?.collectionVersion, "two"); XCTAssertEqual(oldAPI.dayReads, 0)
    }

    func testContinuationConflictGetsOnlyOneFreshProjectionAttempt() async throws {
        let api = SchedulerFixtureAPI(), viewport = SchedulerAgendaViewport(), query = try SchedulerFixture.query()
        await viewport.refresh(api: api, query: query, accountIdentity: "owner", revision: 1)
        let baseline = api.requests.count; api.alwaysChanged = true
        await viewport.continueWindow(previous: false, api: api, query: query, accountIdentity: "owner", revision: 1)
        XCTAssertEqual(api.requests.count - baseline, 2)
        XCTAssertNil(viewport.window); XCTAssertNil(viewport.days)
    }

    private static var changed: APIError {
        APIError.requestFailed(409, "Changed", rawBody: #"{"code":"paging_collection_changed","error":"Changed"}"#)
    }
}

@MainActor
private final class SchedulerFixtureAPI: SchedulerPagingAPIProviding {
    struct Request { let query: SchedulerPageQuery; let page: BoardPageRequest; let projection: UUID?; let version: String? }
    var requests: [Request] = []
    var projection = SchedulerFixture.projection, version = "one"
    var pageLength = 50
    var failNext: Error?, alwaysChanged = false, hold: SchedulerGate?
    var statusHold: SchedulerGate?, readyPageHold: SchedulerGate?, dayHold: SchedulerGate?, taskHold: SchedulerGate?
    var omitOccurrence: Int?
    var uniqueTaskIDs = false
    var preparing = false, failedPreparation = false, initialDelay: TimeInterval = 7
    var statusReads = 0, dayReads = 0

    func getSchedulePage(_ query: SchedulerPageQuery, page: BoardPageRequest, projectionID: UUID?, collectionVersion: String?) async throws -> SchedulerPageRead {
        requests.append(Request(query: query, page: page, projection: projectionID, version: collectionVersion))
        if let hold { self.hold = nil; await hold.hold() }
        if let error = failNext { failNext = nil; throw error }
        if alwaysChanged { throw APIError.requestFailed(409, "Changed", rawBody: #"{"code":"paging_collection_changed"}"#) }
        if preparing, projectionID == nil { return .preparing(status("processing"), retryAfter: initialDelay) }
        if let readyPageHold { self.readyPageHold = nil; await readyPageHold.hold() }
        let start: Int
        if let before = page.beforeID { start = max(1, before - page.pageSize) }
        else if let cursor = page.cursor { start = Int(cursor)! }
        else { start = page.anchorID ?? 1 }
        let end = min(1001, page.beforeID ?? (start + min(page.pageSize, pageLength)))
        let rows = try (start..<end).filter { $0 != omitOccurrence }.map { ordinal in
            if uniqueTaskIDs {
                return try SchedulerFixture.decode(SchedulerOccurrence.self,
                    SchedulerFixture.occurrenceJSON(ordinal).replacingOccurrences(of: "\"taskId\":42", with: "\"taskId\":\(ordinal)"))
            }
            return try SchedulerFixture.occurrence(ordinal)
        }
        let next = page.beforeID == nil ? (end < 1001 ? String(end) : nil) : (start > 1 ? String(start) : nil)
        return .ready(SchedulerOccurrencePage(items: rows, nextCursor: next, collectionVersion: version,
            totalCount: page.cursor == nil ? 1000 : nil, isAnchoredWindow: page.anchorID != nil || page.beforeID != nil, projectionId: projection))
    }
    func getScheduleProjectionStatus(_ projectionID: UUID) async throws -> SchedulerPreparation {
        statusReads += 1
        if let statusHold { self.statusHold = nil; await statusHold.hold() }
        var result = status(failedPreparation ? "failed" : statusReads == 1 ? "processing" : "ready")
        result.retryAfter = 9; return result
    }
    func getScheduleDays(_ query: SchedulerPageQuery, projectionID: UUID) async throws -> SchedulerDaysSummary {
        dayReads += 1
        if let dayHold { self.dayHold = nil; await dayHold.hold() }
        return SchedulerDaysSummary(projectionId: projection, collectionVersion: version,
                                    days: [SchedulerDaysSummary.Day(date: query.fromDate, totalCount: 1000)])
    }
    func getScheduleTask(_ taskID: Int, workspaceID: Int) async throws -> KanbanTask {
        if let taskHold { self.taskHold = nil; await taskHold.hold() }
        var task = KanbanTask.blank(boardId: 3, columnName: "Open")
        task.id = taskID; task.workspaceId = workspaceID
        return task
    }
    private func status(_ value: String) -> SchedulerPreparation {
        SchedulerPreparation(projectionId: projection, status: value, processedTaskCount: 100, occurrenceCount: 1000,
                             expiresAt: SchedulerFixture.date("2099-01-01T00:00:00Z"))
    }
}

@MainActor
private final class SchedulerGate {
    private var continuation: CheckedContinuation<Void, Never>?
    private var released = false
    let enteredExpectation = XCTestExpectation(description: "Scheduler fixture read entered")
    func hold() async {
        enteredExpectation.fulfill()
        if !released { await withCheckedContinuation { continuation = $0 } }
    }
    func release() { released = true; continuation?.resume(); continuation = nil }
}
