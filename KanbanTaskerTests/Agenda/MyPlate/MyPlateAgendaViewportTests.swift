import XCTest
@testable import KanbanTasker

@MainActor
final class MyPlateAgendaViewportTests: XCTestCase {
    func testEmptyHeaderContinuationCannotLoopOrDiscardAcceptedGroups() async {
        let api = MyPlateViewportFixture(), viewport = MyPlateAgendaViewport()
        await refresh(viewport, api)
        let old = viewport.groups
        api.emptyHeaderContinuation = true
        let reads = api.headerRequests.count
        await refresh(viewport, api, force: true)
        XCTAssertLessThanOrEqual(api.headerRequests.count - reads, 2)
        XCTAssertEqual(viewport.groups.map(\.key), old.map(\.key)); XCTAssertNotNil(viewport.errorMessage)
        viewport.close()
    }
    func testSparseGroupRefillResumesWithoutRestartingHeadersOrDiscardingPinnedDraft() async {
        let api = MyPlateViewportFixture()
        api.groupCount = 1
        let viewport = MyPlateAgendaViewport()
        await refresh(viewport, api)
        let old = viewport.tasks["b:1"]!
        for _ in 0..<5 { await old.loadNext() }
        let ids = old.items.map(\.id)
        old.visibleTaskID = ids.last
        old.pinnedTaskIDs = [ids.last!]
        api.version = "two"
        api.pageLength = 20
        let headerReads = api.headerRequests.count
        for _ in 0..<2 {
            let reads = api.taskReads.count
            await refresh(viewport, api, force: true)
            XCTAssertEqual(api.taskReads.count - reads, 6)
            XCTAssertTrue(viewport.tasks["b:1"] === old)
            XCTAssertEqual(old.items.map(\.id), ids)
            XCTAssertEqual(viewport.summary?.collectionVersion, "one")
            XCTAssertEqual(viewport.errorMessage, PagedRefillPolicy.continuationMessage)
        }
        await refresh(viewport, api, force: true)
        XCTAssertEqual(api.headerRequests.count - headerReads, 1)
        XCTAssertEqual(viewport.tasks["b:1"]?.items.map(\.id), ids)
        XCTAssertEqual(viewport.tasks["b:1"]?.pinnedTaskIDs, [ids.last!])
        XCTAssertEqual(viewport.tasks["b:1"]?.restorationID, ids.last)
        XCTAssertEqual(viewport.summary?.collectionVersion, "two")
        XCTAssertNil(viewport.errorMessage)
        viewport.close()
    }

    private var query: MyPlatePageQuery {
        MyPlatePageQuery(scope: .current, workspaceID: 7, asOf: Date(timeIntervalSince1970: 1_791_007_200), timeZoneID: "America/New_York")
    }

    func testCountsKeepOverlapsAndUnrepresentedTasksDistinctFromLoadedMemberships() async {
        let api = MyPlateViewportFixture(); api.groupCount = 5; api.overlap = true
        let viewport = MyPlateAgendaViewport()
        await refresh(viewport, api)
        XCTAssertEqual(viewport.summary?.matchingCount, 600)
        XCTAssertEqual(viewport.summary?.personalCounts.membershipCount, 2_500)
        XCTAssertEqual(viewport.summary?.personalCounts.representedTaskCount, 500)
        XCTAssertEqual(viewport.summary?.personalCounts.unrepresentedTaskCount, 100)
        XCTAssertEqual(viewport.groups.count, 5)
        XCTAssertTrue(viewport.tasks.values.allSatisfy { $0.items.count == 50 && $0.totalCount == 500 })
        XCTAssertEqual(viewport.summary?.openCount, 600)
        XCTAssertEqual(api.summaryReads, 1)
        XCTAssertTrue(api.taskQueries.allSatisfy { $0.collectionVersion == "one" && $0.asOf == query.asOf })
        viewport.close()
    }

    func testHeadersTravelForwardBackwardWithTenHeaderAndAggregateTaskBounds() async {
        let api = MyPlateViewportFixture()
        let viewport = MyPlateAgendaViewport()
        await refresh(viewport, api)
        await viewport.loadNextGroups()
        XCTAssertEqual(viewport.groups.map(\.key), (0..<10).map { "b:\($0 + 1)" })
        viewport.visibleGroupKeys = ["b:10"]
        await viewport.loadNextGroups()
        XCTAssertEqual(viewport.groups.map(\.key), (5..<15).map { "b:\($0 + 1)" })
        XCTAssertTrue(viewport.hasEarlier)
        XCTAssertEqual(viewport.tasks.count, 10)
        for window in viewport.tasks.values {
            for _ in 0..<10 { await window.loadNext() }
            XCTAssertLessThanOrEqual(window.items.count, 300)
        }
        XCTAssertLessThanOrEqual(viewport.tasks.values.reduce(0) { $0 + $1.items.count }, 3_000)
        viewport.visibleGroupKeys = ["b:6"]
        await viewport.loadPreviousGroups()
        XCTAssertEqual(viewport.groups.map(\.key), (0..<10).map { "b:\($0 + 1)" })
        XCTAssertFalse(viewport.hasEarlier)
        XCTAssertTrue(viewport.hasMore)
        viewport.visibleGroupKeys = []
        await viewport.loadNextGroups()
        XCTAssertEqual(viewport.groups.last?.key, "b:15", "Inclusive retained-tail seeks remove exactly one duplicate")
        XCTAssertEqual(Set(viewport.groups.map(\.key)).count, viewport.groups.count)
        XCTAssertTrue(api.headerRequests.contains { $0.beforeKey == "b:6" })
        XCTAssertTrue(api.headerRequests.contains { $0.anchorKey == "b:10" && $0.pageSize == 6 && $0.cursor == nil })
        viewport.close()
    }

    func testSparseTallHeaderViewportUsesOnlySafeAdaptiveForwardAndReverseCapacity() async {
        let api = MyPlateViewportFixture()
        let viewport = MyPlateAgendaViewport()
        await refresh(viewport, api); await viewport.loadNextGroups()
        let visible = Set((5...10).map { "b:\($0)" })
        viewport.visibleGroupKeys = visible
        await viewport.loadNextGroups()
        XCTAssertEqual(viewport.groups.map(\.key), (5...14).map { "b:\($0)" })
        XCTAssertTrue(visible.isSubset(of: Set(viewport.groups.map(\.key))))
        XCTAssertEqual(api.headerRequests.last?.pageSize, 5)
        XCTAssertEqual(api.headerRequests.last?.anchorKey, "b:10")
        XCTAssertNil(api.headerRequests.last?.cursor)
        await viewport.loadPreviousGroups()
        XCTAssertEqual(viewport.groups.map(\.key), (1...10).map { "b:\($0)" })
        XCTAssertEqual(api.headerRequests.last?.pageSize, 4)
        XCTAssertEqual(api.headerRequests.last?.beforeKey, "b:5")
        XCTAssertNil(api.headerRequests.last?.cursor)
        XCTAssertTrue(visible.isSubset(of: Set(viewport.groups.map(\.key))))
        XCTAssertEqual(viewport.tasks.count, 10)
        viewport.close()
    }

    func testAllTenVisibleHeadersNeverDispatchOrEvictWithoutSafeCapacity() async {
        let api = MyPlateViewportFixture()
        let viewport = MyPlateAgendaViewport()
        await refresh(viewport, api); await viewport.loadNextGroups()
        viewport.visibleGroupKeys = Set(viewport.groups.map(\.key))
        let reads = api.headerRequests.count
        await viewport.loadNextGroups()
        XCTAssertEqual(api.headerRequests.count, reads)
        XCTAssertEqual(viewport.groups.map(\.key), (1...10).map { "b:\($0)" })
        XCTAssertTrue(viewport.hasMore)
        XCTAssertNil(viewport.errorMessage)
        viewport.close()
    }

    func testMeasuredBoundaryRunwayFreesSparseHeaderCapacityWithoutIncreasingDataBudget() async {
        for height: CGFloat in [320, 900, 1_800] {
            XCTAssertGreaterThanOrEqual(MyPlateHeaderRunway.height(viewportHeight: height), height)
            XCTAssertEqual(MyPlateHeaderRunway.height(viewportHeight: height), height)
        }
        XCTAssertEqual(MyPlateHeaderRunway.height(viewportHeight: 0), 44)
        XCTAssertEqual(MyPlateHeaderRunway.height(viewportHeight: .nan), 44)
        XCTAssertEqual(MyPlateHeaderRunway.height(viewportHeight: .infinity), 44)
        let api = MyPlateViewportFixture()
        let viewport = MyPlateAgendaViewport()
        await refresh(viewport, api); await viewport.loadNextGroups()
        viewport.visibleGroupKeys = Set(viewport.groups.map(\.key))
        await viewport.loadNextGroups()
        // Actual visibility reports the leading row leaving as the user scrolls
        // into the measured runway. Only that newly safe header may be removed.
        viewport.visibleGroupKeys.remove("b:1")
        await viewport.loadNextGroups()
        XCTAssertEqual(api.headerRequests.last?.pageSize, 2)
        XCTAssertEqual(api.headerRequests.last?.anchorKey, "b:10")
        XCTAssertEqual(viewport.groups.map(\.key), (2...11).map { "b:\($0)" })
        viewport.visibleGroupKeys = []
        await viewport.loadPreviousGroups()
        XCTAssertEqual(viewport.groups.map(\.key), (1...10).map { "b:\($0)" })
        XCTAssertEqual(viewport.tasks.count, 10)
        viewport.close()
    }

    func testVisibleAndEditorDraftGroupsCannotBeEvictedByHeldForwardPage() async {
        let api = MyPlateViewportFixture()
        let viewport = MyPlateAgendaViewport()
        await refresh(viewport, api); await viewport.loadNextGroups()
        api.holdHeader = true
        let held = Task { await viewport.loadNextGroups() }
        guard await wait({ api.headerContinuation != nil }) else { held.cancel(); viewport.close(); return }
        viewport.visibleGroupKeys = ["b:1"]
        viewport.tasks["b:2"]?.pinnedTaskIDs = [1_031]
        api.headerContinuation?.resume()
        await held.value
        XCTAssertEqual(viewport.groups.first?.key, "b:1")
        XCTAssertEqual(viewport.groups.last?.key, "b:10")
        XCTAssertEqual(viewport.tasks["b:2"]?.pinnedTaskIDs, [1_031])
        XCTAssertNotNil(viewport.errorMessage)
        viewport.close()
    }

    func testHeldRefreshSamplesLatestUpwardViewportAndDraftAtSharedPublication() async {
        let api = MyPlateViewportFixture(); api.groupCount = 5
        let viewport = MyPlateAgendaViewport()
        await refresh(viewport, api)
        let previous = viewport.tasks["b:1"]!
        for _ in 0..<6 { await previous.loadNext() }
        previous.visibleTaskID = 340
        api.holdTaskKey = "b:2"
        let held = Task { await self.refresh(viewport, api, force: true) }
        guard await wait({ api.taskContinuation != nil }) else { held.cancel(); viewport.close(); return }
        previous.visibleTaskID = 70; previous.pinnedTaskIDs = [70]
        await previous.loadPrevious()
        previous.visibleTaskID = 40; previous.pinnedTaskIDs = [40]
        api.taskContinuation?.resume()
        await held.value
        XCTAssertEqual(viewport.tasks["b:1"]?.visibleTaskID, 40)
        XCTAssertEqual(viewport.tasks["b:1"]?.pinnedTaskIDs, [40])
        XCTAssertEqual(api.summaryReads, 3, "One bounded restage follows the newer upward intent")
        XCTAssertLessThanOrEqual(viewport.tasks["b:1"]?.items.count ?? 0, 300)
        XCTAssertNil(viewport.errorMessage)
        viewport.close()
    }

    func testHeldRefreshPublishesLatestQueryOwnerAndNeverOldAccountRows() async {
        let api = MyPlateViewportFixture(); api.groupCount = 5
        let viewport = MyPlateAgendaViewport()
        api.holdTaskKey = "b:2"
        let held = Task { await self.refresh(viewport, api) }
        guard await wait({ api.taskContinuation != nil }) else { held.cancel(); viewport.close(); return }
        var changed = query; changed.query = "new search"; changed.scope = .all
        await viewport.refresh(api: api, selection: changed, revision: 1, accountIdentity: "new-account")
        api.taskContinuation?.resume(); await held.value
        XCTAssertEqual(viewport.query?.query, "new search")
        XCTAssertEqual(viewport.query?.scope, .all)
        XCTAssertEqual(viewport.groups.count, 5)
        viewport.close()
    }

    func testForcedRefreshesJoinAndQueueOneFollowupBehindHeldRead() async {
        let api = MyPlateViewportFixture(); api.groupCount = 5
        let viewport = MyPlateAgendaViewport()
        await refresh(viewport, api)
        api.holdTaskKey = "b:2"
        let held = Task { await self.refresh(viewport, api, force: true) }
        guard await wait({ api.taskContinuation != nil }) else { held.cancel(); viewport.close(); return }
        let queued = (0..<8).map { _ in Task { await self.refresh(viewport, api, force: true) } }
        for _ in 0..<30 { await Task.yield() }
        XCTAssertEqual(api.summaryReads, 2)
        api.taskContinuation?.resume(); await held.value
        for task in queued { await task.value }
        XCTAssertEqual(api.summaryReads, 3)
        XCTAssertEqual(viewport.groups.count, 5)
        viewport.close()
    }

    func testTransientPartialRefreshRetainsCoherentCountsAndDenialClearsEverything() async {
        let api = MyPlateViewportFixture(); api.groupCount = 5
        let viewport = MyPlateAgendaViewport()
        await refresh(viewport, api)
        let previous = viewport.tasks["b:1"]
        api.failTaskKey = "b:3"; api.failure = APIError.requestFailed(503, "Unavailable")
        api.version = "two"
        await refresh(viewport, api, force: true)
        XCTAssertEqual(viewport.summary?.collectionVersion, "one")
        XCTAssertTrue(viewport.tasks["b:1"] === previous)
        api.failure = APIError.requestFailed(403, "Unavailable")
        await refresh(viewport, api, force: true)
        XCTAssertNil(viewport.summary); XCTAssertTrue(viewport.groups.isEmpty); XCTAssertTrue(viewport.tasks.isEmpty)
        XCTAssertTrue(previous?.items.isEmpty == true)
    }

    func testLatestRevisionQueuedWhileHeaderReadIsHeldCannotBeDroppedBeforeRefreshStarts() async {
        let api = MyPlateViewportFixture()
        let viewport = MyPlateAgendaViewport()
        await refresh(viewport, api)
        api.holdHeader = true
        let page = Task { await viewport.loadNextGroups() }
        guard await wait({ api.headerContinuation != nil }) else { page.cancel(); viewport.close(); return }
        let first = Task { await self.refresh(viewport, api, force: true) }
        for _ in 0..<20 { await Task.yield() }
        let latest = Task {
            await viewport.refresh(api: api, selection: self.query, revision: 2, accountIdentity: "owner", force: true)
        }
        for _ in 0..<20 { await Task.yield() }
        XCTAssertEqual(api.summaryReads, 1)
        api.headerContinuation?.resume(); await page.value; await first.value; await latest.value
        XCTAssertEqual(api.summaryReads, 2, "The queued latest revision is the single accepted refresh")
        await viewport.refresh(api: api, selection: query, revision: 2, accountIdentity: "owner")
        XCTAssertEqual(api.summaryReads, 2, "The latest accepted revision is acknowledged")
        viewport.close()
    }

    func testTallVisibleTaskRangeUsesLastForwardBoundaryWithoutReplacingFirstRowAnchor() {
        XCTAssertEqual(MyPlateTaskContinuation.direction(rowCount: 50, firstVisibleIndex: 25,
            lastVisibleIndex: 49, hasEarlier: false, hasMore: true), .next)
        XCTAssertEqual(MyPlateTaskContinuation.direction(rowCount: 300, firstVisibleIndex: 0,
            lastVisibleIndex: 40, hasEarlier: true, hasMore: true), .previous)
        XCTAssertEqual(MyPlateTaskContinuation.direction(rowCount: 50, firstVisibleIndex: 20,
            lastVisibleIndex: 30, hasEarlier: true, hasMore: true), .none)
    }

    func testRepresentativeRemovalKeepsExactLabelPresentationAndLatestHeldDraftWithFreshKey() async {
        let api = MyPlateViewportFixture(); api.groupCount = 5
        let viewport = MyPlateAgendaViewport()
        var selection = query; selection.grouping = .column
        await viewport.refresh(api: api, selection: selection, revision: 1, accountIdentity: "owner")
        let previous = viewport.tasks["b:1"]!
        let presentationID = viewport.groups[0].id
        previous.visibleTaskID = 42; previous.pinnedTaskIDs = [31, 42]
        api.keyOverrides[0] = "c:901"; api.removedTaskIDs = [1]; api.version = "two"
        api.holdTaskKey = "b:2"
        let held = Task { await viewport.refresh(api: api, selection: selection, revision: 2, accountIdentity: "owner") }
        guard await wait({ api.taskContinuation != nil }) else { held.cancel(); viewport.close(); return }
        previous.visibleTaskID = 41; previous.pinnedTaskIDs = [31, 41]
        api.taskContinuation?.resume(); await held.value
        XCTAssertEqual(viewport.groups[0].key, "c:901")
        XCTAssertEqual(viewport.groups[0].id, presentationID)
        XCTAssertEqual(viewport.tasks["c:901"]?.visibleTaskID, 41)
        XCTAssertEqual(viewport.tasks["c:901"]?.pinnedTaskIDs, [31, 41])
        XCTAssertEqual(viewport.summary?.collectionVersion, "two")
        XCTAssertNil(viewport.tasks["b:1"])
        XCTAssertTrue(api.taskReads.contains { $0.key == "c:901" })
        XCTAssertNil(viewport.errorMessage)
        viewport.close()
    }

    func testExactUtf8LabelsDoNotMergeCanonicallyEquivalentGroupsOrReusedKeys() async {
        let api = MyPlateViewportFixture(); api.groupCount = 2
        api.titles = [0: "\u{00e9}", 1: "e\u{0301}"]
        let viewport = MyPlateAgendaViewport()
        var selection = query; selection.grouping = .column
        await viewport.refresh(api: api, selection: selection, revision: 1, accountIdentity: "owner")
        let firstID = viewport.groups[0].id, secondID = viewport.groups[1].id
        viewport.tasks["b:1"]?.pinnedTaskIDs = [31]
        viewport.tasks["b:2"]?.pinnedTaskIDs = [1_031]
        api.keyOverrides = [0: "b:2", 1: "b:1"]
        await viewport.refresh(api: api, selection: selection, revision: 2, accountIdentity: "owner")
        XCTAssertEqual(viewport.groups[0].id, firstID)
        XCTAssertEqual(viewport.groups[1].id, secondID)
        XCTAssertNotEqual(firstID, secondID)
        XCTAssertEqual(viewport.tasks["b:2"]?.pinnedTaskIDs, [31])
        XCTAssertEqual(viewport.tasks["b:1"]?.pinnedTaskIDs, [1_031])
        XCTAssertEqual(Set(viewport.groups.map(\.id)).count, 2)
        XCTAssertNil(viewport.errorMessage)
        viewport.close()
    }

    func testRenamedSameKeyUsesFreshTitleWithoutExactLabelGuessOrNewDraftLoss() async {
        let api = MyPlateViewportFixture(); api.groupCount = 2
        let viewport = MyPlateAgendaViewport()
        var selection = query; selection.grouping = .board
        await viewport.refresh(api: api, selection: selection, revision: 1, accountIdentity: "owner")
        let presentationID = viewport.groups[0].id
        viewport.tasks["b:1"]?.pinnedTaskIDs = [31]
        api.titles[0] = "Renamed Board "
        await viewport.refresh(api: api, selection: selection, revision: 2, accountIdentity: "owner")
        XCTAssertEqual(viewport.groups[0].title, "Renamed Board ")
        XCTAssertEqual(viewport.groups[0].id, presentationID)
        XCTAssertEqual(viewport.tasks["b:1"]?.pinnedTaskIDs, [31])
        XCTAssertNil(viewport.errorMessage)
        viewport.close()
    }

    func testRemovedProtectedGroupRequiresFinalPinnedAuthorityAndLateOwnerCannotPublish() async {
        for revoked in [false, true] {
            let api = MyPlateViewportFixture(); api.groupCount = 2
            let viewport = MyPlateAgendaViewport()
            await refresh(viewport, api)
            viewport.visibleGroupKeys = ["b:1"]
            viewport.tasks["b:1"]?.visibleTaskID = 42
            api.removedGroups = [0]
            if revoked { api.pinnedSummaryFailure = APIError.requestFailed(404, "Unavailable", rawBody: #"{"code":"paging_resource_not_found"}"#) }
            await refresh(viewport, api, force: true)
            XCTAssertEqual(api.pinnedSummaryReads, 1)
            if revoked { XCTAssertNil(viewport.summary); XCTAssertTrue(viewport.tasks.isEmpty) }
            else { XCTAssertEqual(viewport.groups.map(\.key), ["b:2"]); XCTAssertNil(viewport.errorMessage) }
            viewport.close()
        }
    }

    func testLargeSuffixFirstRepresentativeUsesNearestBeforeSurvivorAndKeepsHeldLatestInput() async {
        let api = MyPlateViewportFixture()
        let viewport = MyPlateAgendaViewport()
        var selection = query; selection.grouping = .column
        await viewport.refresh(api: api, selection: selection, revision: 1, accountIdentity: "owner")
        await viewport.loadNextGroups(); await viewport.loadNextGroups()
        XCTAssertEqual(viewport.groups.first?.key, "b:6")
        let previous = viewport.tasks["b:6"]!
        let oldPresentationID = viewport.groups.first?.id
        previous.visibleTaskID = 5_042; previous.pinnedTaskIDs = [5_031, 5_042]
        api.keyOverrides[5] = "c:900"; api.removedTaskIDs = [5_001]; api.version = "two"
        api.holdTaskKey = "b:7"
        let held = Task { await viewport.refresh(api: api, selection: selection, revision: 2, accountIdentity: "owner") }
        guard await wait({ api.taskContinuation != nil }) else { held.cancel(); viewport.close(); return }
        previous.visibleTaskID = 5_041; previous.pinnedTaskIDs = [5_031, 5_041]
        api.taskContinuation?.resume(); await held.value
        XCTAssertEqual(viewport.groups.first?.key, "c:900")
        XCTAssertEqual(viewport.groups.first?.id, oldPresentationID)
        XCTAssertEqual(viewport.groups.last?.key, "b:15")
        XCTAssertEqual(viewport.tasks["c:900"]?.visibleTaskID, 5_041)
        XCTAssertEqual(viewport.tasks["c:900"]?.pinnedTaskIDs, [5_031, 5_041])
        XCTAssertTrue(api.headerRequests.contains { $0.pageSize == 1 && $0.beforeKey == "b:7" })
        XCTAssertTrue(api.headerRequests.contains { $0.anchorKey == "c:900" && $0.cursor == nil })
        XCTAssertEqual(api.pinnedSummaryReads, 1)
        XCTAssertNil(viewport.errorMessage)
        viewport.close()
    }

    func testIncompleteHeaderCoverageCannotUseMissingMemberOrKeyAsWholeGroupRetirementProof() async {
        let api = MyPlateViewportFixture()
        let viewport = MyPlateAgendaViewport()
        await refresh(viewport, api); await viewport.loadNextGroups(); await viewport.loadNextGroups()
        let previous = viewport.tasks["b:6"]!
        previous.visibleTaskID = 5_042; previous.pinnedTaskIDs = [5_031]
        viewport.visibleGroupKeys = ["b:6"]
        api.removedGroups = [5]; api.version = "two"
        await refresh(viewport, api, force: true)
        XCTAssertEqual(viewport.groups.first?.key, "b:6")
        XCTAssertTrue(viewport.tasks["b:6"] === previous)
        XCTAssertEqual(viewport.summary?.collectionVersion, "one")
        XCTAssertEqual(previous.visibleTaskID, 5_042)
        XCTAssertEqual(previous.pinnedTaskIDs, [5_031])
        XCTAssertNotNil(viewport.errorMessage)
        let proofs = api.taskReads.filter { $0.key == "b:6" }
        XCTAssertTrue(proofs.allSatisfy { $0.page.anchorID == nil && $0.page.beforeID == nil })
        XCTAssertEqual(api.pinnedSummaryReads, 2, "Each of the bounded two attempts proves authority before retaining prior data")
        viewport.close()
    }

    func testHeldRepresentativeRebaseCannotPublishPresentationOrDraftIntoReplacementAccount() async {
        let api = MyPlateViewportFixture(); api.groupCount = 2
        let viewport = MyPlateAgendaViewport()
        var selection = query; selection.grouping = .column
        await viewport.refresh(api: api, selection: selection, revision: 1, accountIdentity: "old")
        let oldID = viewport.groups[0].id
        viewport.tasks["b:1"]?.pinnedTaskIDs = [31]
        api.keyOverrides[0] = "c:900"; api.version = "two"; api.holdTaskKey = "b:2"
        let held = Task { await viewport.refresh(api: api, selection: selection, revision: 2, accountIdentity: "old") }
        guard await wait({ api.taskContinuation != nil }) else { held.cancel(); viewport.close(); return }
        selection.scope = .all
        await viewport.refresh(api: api, selection: selection, revision: 2, accountIdentity: "new")
        let replacementID = viewport.groups[0].id
        api.taskContinuation?.resume(); await held.value
        XCTAssertNotEqual(replacementID, oldID)
        XCTAssertEqual(viewport.groups[0].id, replacementID)
        XCTAssertEqual(viewport.query?.scope, .all)
        XCTAssertTrue(viewport.tasks["c:900"]?.pinnedTaskIDs.isEmpty == true)
        XCTAssertNil(viewport.errorMessage)
        viewport.close()
    }

    func testActualOwnedPresentationRetainsTransientAndRetiresCurrentOrAllAuthorityDenial() async {
        for scope in [AgendaScope.current, .all] {
            let api = MyPlateViewportFixture(); api.groupCount = 2
            let viewport = MyPlateAgendaViewport()
            var selection = query; selection.scope = scope
            await viewport.refresh(api: api, selection: selection, revision: 1, accountIdentity: "owner")
            let presentation = MyPlateOwnedPresentation()
            var task = KanbanTask.blank(boardId: 3, columnName: "Open"); task.id = 42
            presentation.taskToMove = task; presentation.scrollID = "row42"; presentation.isFilterPresented = true
            presentation.selectedBoardChoice = MyPlateBoardChoice(id: 3, workspaceId: 7, workspaceName: "", name: "Board ", displayLabel: " - Board ")
            api.failTaskKey = "b:2"; api.failure = APIError.requestFailed(503, "Unavailable")
            await viewport.refresh(api: api, selection: selection, revision: 2, accountIdentity: "owner")
            presentation.reconcileAuthority(viewport)
            XCTAssertFalse(viewport.hasLostAuthority)
            XCTAssertEqual(presentation.taskToMove?.id, 42)
            XCTAssertEqual(presentation.scrollID, "row42")
            XCTAssertEqual(presentation.selectedBoardChoice?.displayLabel, " - Board ")
            XCTAssertTrue(presentation.isFilterPresented)
            api.failure = APIError.requestFailed(403, "Unavailable")
            await viewport.refresh(api: api, selection: selection, revision: 2, accountIdentity: "owner")
            presentation.reconcileAuthority(viewport)
            XCTAssertTrue(viewport.hasLostAuthority)
            XCTAssertNil(presentation.taskToMove); XCTAssertNil(presentation.scrollID); XCTAssertNil(presentation.selectedBoardChoice)
            XCTAssertFalse(presentation.isFilterPresented)
            viewport.close()
        }
    }

    func testMissingPinnedRowRequiresSummaryAuthorityAndKeepsNewerDraft() async {
        let api = MyPlateViewportFixture(); api.groupCount = 5
        let viewport = MyPlateAgendaViewport()
        await refresh(viewport, api)
        let previous = viewport.tasks["b:1"]!
        previous.visibleTaskID = 42; previous.pinnedTaskIDs = [31, 42]
        api.removedTaskIDs = [42]
        api.holdAnchorID = 42
        let held = Task { await self.refresh(viewport, api, force: true) }
        guard await wait({ api.anchorContinuation != nil }) else { held.cancel(); viewport.close(); return }
        previous.visibleTaskID = 41; previous.pinnedTaskIDs = [31, 41]
        api.anchorContinuation?.resume(); await held.value
        XCTAssertEqual(viewport.tasks["b:1"]?.visibleTaskID, 41)
        XCTAssertEqual(viewport.tasks["b:1"]?.pinnedTaskIDs, [31, 41])
        XCTAssertEqual(api.pinnedSummaryReads, 1)
        XCTAssertNil(viewport.errorMessage)
        viewport.close()
    }

    func testAmbiguousMissingAnchorWithUnavailableOrDeniedAuthorityClearsProtectedRows() async {
        for status in [403, 404, 429, 503] {
            let api = MyPlateViewportFixture(); api.groupCount = 5
            let viewport = MyPlateAgendaViewport()
            await refresh(viewport, api)
            let window = viewport.tasks["b:1"]!
            for _ in 0..<6 { await window.loadNext() }
            window.visibleTaskID = 70
            api.removedTaskIDs = Set(1...100)
            api.pinnedSummaryFailure = APIError.requestFailed(status, "Unavailable")
            await window.loadPrevious()
            viewport.synchronizeFailures()
            XCTAssertNil(viewport.summary, "Ambiguous404 cannot prove current membership: \(status)")
            XCTAssertTrue(viewport.tasks.isEmpty)
            XCTAssertEqual(api.pinnedSummaryReads, 1)
            viewport.close()
        }
    }

    private func refresh(_ viewport: MyPlateAgendaViewport, _ api: MyPlateViewportFixture, force: Bool = false) async {
        await viewport.refresh(api: api, selection: query, revision: 1, accountIdentity: "owner", force: force)
    }
    private func wait(_ condition: () -> Bool) async -> Bool {
        let deadline = ContinuousClock.now + .seconds(3)
        while !condition(), ContinuousClock.now < deadline { await Task.yield() }
        guard condition() else { XCTFail("Held My Plate read did not arrive"); return false }
        return true
    }
}

@MainActor
private final class MyPlateViewportFixture: MyPlatePagingAPIProviding {
    var groupCount = 25
    var emptyHeaderContinuation = false
    var overlap = false
    var version = "one"
    var pageLength = 50
    var summaryReads = 0, pinnedSummaryReads = 0
    var taskQueries: [MyPlatePageQuery] = []
    var headerRequests: [MyPlateGroupRequest] = []
    var holdHeader = false
    var headerContinuation: CheckedContinuation<Void, Never>?
    var holdTaskKey: String?
    var taskContinuation: CheckedContinuation<Void, Never>?
    var failTaskKey: String?
    var failure: Error?
    var removedTaskIDs: Set<Int> = []
    var holdAnchorID: Int?
    var anchorContinuation: CheckedContinuation<Void, Never>?
    var pinnedSummaryFailure: Error?
    var keyOverrides: [Int: String] = [:]
    var titles: [Int: String] = [:]
    var removedGroups: Set<Int> = []
    var taskReads: [(key: String, page: BoardPageRequest)] = []

    func getMyPlateSummary(_ query: MyPlatePageQuery) async throws -> MyPlateSummary {
        summaryReads += 1
        if query.collectionVersion != nil {
            pinnedSummaryReads += 1
            if let pinnedSummaryFailure { throw pinnedSummaryFailure }
        }
        let represented = overlap ? 500 : (groupCount - removedGroups.count) * 500 - removedTaskIDs.count
        let hidden = overlap ? 100 : 0
        return MyPlateSummary(totalCount: represented + hidden + 100, matchingCount: represented + hidden,
            openCount: represented + hidden, overdueCount: 100, highCount: 100, collectionVersion: version,
            personalCounts: MyPlateMembershipCounts(membershipCount: overlap ? groupCount * 500 : represented,
                representedTaskCount: represented, unrepresentedTaskCount: hidden))
    }

    func getMyPlateGroupPage(_ query: MyPlatePageQuery, page: MyPlateGroupRequest) async throws -> CollectionPageResponse<MyPlateGroup> {
        headerRequests.append(page)
        if emptyHeaderContinuation {
            return CollectionPageResponse(items: [], nextCursor: UUID().uuidString, collectionVersion: version,
                totalCount: groupCount, isAnchoredWindow: page.anchorKey != nil)
        }
        if holdHeader { holdHeader = false; await withCheckedContinuation { headerContinuation = $0 } }
        let all = (0..<groupCount).filter { !removedGroups.contains($0) }.map { index in
            MyPlateGroup(key: key(index), title: titles[index] ?? "Board \(index)", totalCount: taskIDs(index).count, workspaceId: nil, boardId: nil)
        }
        if page.cursor == nil, let anchor = page.anchorKey ?? page.beforeKey, !all.contains(where: { $0.key == anchor }) {
            throw APIError.requestFailed(404, "Missing", rawBody: #"{"code":"paging_resource_not_found"}"#)
        }
        let beforeIndex = page.beforeKey.flatMap { key in all.firstIndex { $0.key == key } }
        let start = beforeIndex.map { max(0, $0 - page.pageSize) }
            ?? page.cursor.flatMap(Int.init) ?? page.anchorKey.flatMap { key in all.firstIndex { $0.key == key } } ?? 0
        let end = beforeIndex ?? min(all.count, start + page.pageSize)
        let next = beforeIndex != nil ? (start > 0 ? String(start) : nil) : (end < all.count ? String(end) : nil)
        return CollectionPageResponse(items: Array(all[start..<end]), nextCursor: next, collectionVersion: version,
            totalCount: page.cursor == nil ? all.count : nil, isAnchoredWindow: page.anchorKey != nil || page.beforeKey != nil)
    }

    func getMyPlateGroupTaskPage(_ query: MyPlatePageQuery, groupKey: String, page: BoardPageRequest) async throws -> CollectionPageResponse<KanbanTask> {
        taskQueries.append(query)
        taskReads.append((groupKey, page))
        if holdTaskKey == groupKey { holdTaskKey = nil; await withCheckedContinuation { taskContinuation = $0 } }
        if failTaskKey == groupKey, let failure { throw failure }
        guard let index = (0..<groupCount).first(where: { key($0) == groupKey && !removedGroups.contains($0) }) else {
            throw APIError.requestFailed(404, "Missing", rawBody: #"{"code":"paging_resource_not_found"}"#)
        }
        let ids = taskIDs(index)
        if let anchor = page.anchorID ?? page.beforeID {
            if holdAnchorID == anchor { holdAnchorID = nil; await withCheckedContinuation { anchorContinuation = $0 } }
            guard ids.contains(anchor) else { throw APIError.requestFailed(404, "Missing", rawBody: #"{"code":"paging_resource_not_found"}"#) }
        }
        let before = page.beforeID.flatMap { ids.firstIndex(of: $0) }
        let start = before.map { max(0, $0 - page.pageSize) }
            ?? page.cursor.flatMap(Int.init) ?? page.anchorID.flatMap { ids.firstIndex(of: $0) } ?? 0
        let end = before ?? min(ids.count, start + min(pageLength, page.pageSize))
        let tasks = ids[start..<end].map { id in
            var task = KanbanTask.blank(boardId: 3, columnName: "Open")
            task.id = id; task.workspaceId = 7
            return task
        }
        let next = before != nil ? (start > 0 ? String(start) : nil) : (end < ids.count ? String(end) : nil)
        return CollectionPageResponse(items: tasks, nextCursor: next, collectionVersion: version,
            totalCount: page.cursor == nil ? ids.count : nil, isAnchoredWindow: page.anchorID != nil || page.beforeID != nil)
    }

    private func taskIDs(_ group: Int) -> [Int] {
        (1...500).map { (overlap ? 0 : group * 1_000) + $0 }.filter { !removedTaskIDs.contains($0) }
    }
    private func key(_ index: Int) -> String { keyOverrides[index] ?? "b:\(index + 1)" }
}
