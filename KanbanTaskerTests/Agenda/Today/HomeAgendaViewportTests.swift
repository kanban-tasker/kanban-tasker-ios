import XCTest
@testable import KanbanTasker

@MainActor
final class HomeAgendaViewportTests: XCTestCase {
    private let instant = Date(timeIntervalSince1970: 1_791_007_200)

    func testSectionReadsOverlapAtMostThreeAndPublishOnlyAfterEverySectionFinishes() async {
        let api = HomeViewportFixture()
        api.blockedStreams = Set(HomeTaskSection.allCases.map(\.rawValue) + ["list"])
        let viewport = HomeAgendaViewport(now: { self.instant })
        let load = Task { await self.refresh(viewport, api: api) }
        guard await waitForHold({ api.activeReads == 3 }) else {
            viewport.close(); await load.value; return
        }
        XCTAssertEqual(api.summaryReads, 1)
        XCTAssertEqual(api.startedStreams.count, 3)
        XCTAssertNil(viewport.summary)
        XCTAssertTrue(viewport.tasks.isEmpty)
        XCTAssertNil(viewport.listItems)

        api.blockedStreams.remove(HomeTaskSection.dueToday.rawValue)
        guard await waitForHold({ api.startedStreams.count == 4 }) else {
            viewport.close(); await load.value; return
        }
        XCTAssertEqual(api.activeReads, 3)
        api.blockedStreams = ["list"]
        guard await waitForHold({ api.startedStreams.contains("list") && api.activeReads == 1 }) else {
            viewport.close(); await load.value; return
        }
        XCTAssertNil(viewport.summary, "Four successful sections cannot publish a partial initial page")
        api.blockedStreams = []
        await load.value
        XCTAssertEqual(api.maximumActiveReads, 3)
        XCTAssertEqual(api.taskReads + api.listReads, 5)
        XCTAssertEqual(viewport.tasks.count, 4)
        XCTAssertNotNil(viewport.listItems)
        XCTAssertEqual(viewport.summary?.collectionVersion, "one")
        viewport.close()
    }

    func testConcurrentBackgroundRefreshKeepsVisibleContentAndLatestPinsUntilCommit() async {
        let api = HomeViewportFixture()
        let viewport = HomeAgendaViewport(now: { self.instant })
        await refresh(viewport, api: api)
        let previous = viewport.tasks[.dueToday]!
        let previousList = viewport.listItems!
        api.version = "two"
        api.blockedStreams = Set(HomeTaskSection.allCases.map(\.rawValue) + ["list"])
        let load = Task { await self.refresh(viewport, api: api, force: true) }
        guard await waitForHold({ api.activeReads == 3 }) else {
            viewport.close(); await load.value; return
        }
        previous.visibleTaskID = 20
        previous.pinnedTaskIDs = [30]
        XCTAssertTrue(viewport.tasks[.dueToday] === previous)
        XCTAssertTrue(viewport.listItems === previousList)
        XCTAssertEqual(viewport.summary?.collectionVersion, "one")
        XCTAssertEqual(previous.items.count, 50)
        api.blockedStreams = []
        await load.value
        XCTAssertEqual(viewport.summary?.collectionVersion, "two")
        XCTAssertEqual(viewport.tasks[.dueToday]?.restorationID, 20)
        XCTAssertEqual(viewport.tasks[.dueToday]?.pinnedTaskIDs, [30])
        XCTAssertNil(viewport.errorMessage)
        viewport.close()
    }

    func testConcurrentDenialWinsOverEarlierTransientFailure() async {
        let api = HomeViewportFixture()
        let viewport = HomeAgendaViewport(now: { self.instant })
        await refresh(viewport, api: api)
        api.startedStreams = []
        api.failures = [.dueToday: APIError.requestFailed(503, "Unavailable"),
                        .attention: APIError.requestFailed(403, "Denied")]
        api.blockedStreams = [HomeTaskSection.attention.rawValue]
        let load = Task { await self.refresh(viewport, api: api, force: true) }
        guard await waitForHold({ api.activeReads == 1 && api.startedStreams.count == 5 }) else {
            viewport.close(); await load.value; return
        }
        api.blockedStreams = []
        await load.value
        XCTAssertNil(viewport.summary)
        XCTAssertTrue(viewport.tasks.isEmpty)
        XCTAssertNil(viewport.listItems)
        XCTAssertNotNil(viewport.errorMessage)
    }

    func testCloseCancelsAllInFlightSectionsWithoutStartingQueuedSections() async {
        let api = HomeViewportFixture()
        api.blockedStreams = Set(HomeTaskSection.allCases.map(\.rawValue) + ["list"])
        let viewport = HomeAgendaViewport(now: { self.instant })
        let load = Task { await self.refresh(viewport, api: api) }
        guard await waitForHold({ api.activeReads == 3 }) else {
            viewport.close(); await load.value; return
        }
        viewport.close()
        await load.value
        XCTAssertEqual(api.cancelledReads, 3)
        XCTAssertEqual(api.activeReads, 0)
        XCTAssertEqual(api.startedStreams.count, 3)
        XCTAssertNil(viewport.summary)
        XCTAssertNil(viewport.errorMessage)
        api.blockedStreams = []
        await viewport.refresh(api: api, scope: .all, workspaceID: nil, timeZoneID: "UTC",
            revision: 1, accountIdentity: "new-owner")
        XCTAssertNotNil(viewport.summary)
        XCTAssertEqual(api.queries.last?.scope, .all)
        viewport.close()
    }

    func testAccountAndWorkspaceSwitchCancelsOldConcurrentReads() async {
        let oldAPI = HomeViewportFixture()
        oldAPI.blockedStreams = Set(HomeTaskSection.allCases.map(\.rawValue) + ["list"])
        let viewport = HomeAgendaViewport(now: { self.instant })
        let oldLoad = Task { await self.refresh(viewport, api: oldAPI) }
        guard await waitForHold({ oldAPI.activeReads == 3 }) else {
            viewport.close(); await oldLoad.value; return
        }
        let newAPI = HomeViewportFixture()
        newAPI.version = "new-owner"
        await viewport.refresh(api: newAPI, scope: .current, workspaceID: 99,
            timeZoneID: "UTC", revision: 1, accountIdentity: "other-account")
        await oldLoad.value
        XCTAssertEqual(oldAPI.cancelledReads, 3)
        XCTAssertEqual(oldAPI.startedStreams.count, 3)
        XCTAssertTrue(newAPI.queries.allSatisfy { $0.workspaceID == 99 && $0.timeZoneID == "UTC" })
        XCTAssertEqual(viewport.summary?.collectionVersion, "new-owner")
        XCTAssertFalse(viewport.isLoading)
        XCTAssertNil(viewport.errorMessage)
        viewport.close()
    }

    func testConcurrentRateLimitWinsOverConflictWithoutImmediateRebase() async {
        let api = HomeViewportFixture()
        let viewport = HomeAgendaViewport(now: { self.instant })
        await refresh(viewport, api: api)
        let previous = viewport.tasks[.dueToday]
        api.failures = [.dueToday: APIError.requestFailed(409, "Changed"),
                        .attention: APIError.requestFailed(429, "Slow down")]
        await refresh(viewport, api: api, force: true)
        XCTAssertEqual(api.summaryReads, 2, "A simultaneous conflict must not bypass rate-limit cooldown")
        XCTAssertEqual(viewport.retryAt, instant.addingTimeInterval(60))
        XCTAssertTrue(viewport.tasks[.dueToday] === previous)
        await refresh(viewport, api: api, force: true)
        XCTAssertEqual(api.summaryReads, 2)
        viewport.close()
    }

    func testSparseCoordinatedRefreshResumesPinnedPredicateWithoutDroppingVisibleDraft() async {
        let api = HomeViewportFixture()
        var now = instant
        let viewport = HomeAgendaViewport(now: { now })
        await refresh(viewport, api: api)
        let old = viewport.tasks[.dueToday]!
        for _ in 0..<5 { await old.loadNext() }
        old.visibleTaskID = old.items.last?.id
        old.pinnedTaskIDs = [old.items.last!.id]
        let ids = old.items.map(\.id)
        api.version = "two"
        api.pageLength = 20
        for attempt in 0..<2 {
            let reads = api.taskReads
            await refresh(viewport, api: api, force: true)
            // The first pass also refills the other three retained 50-row
            // windows (three short pages each); subsequent passes resume only
            // the incomplete due window, with its unchanged six-read budget.
            XCTAssertEqual(api.taskReads - reads, attempt == 0 ? 15 : 6)
            XCTAssertTrue(viewport.tasks[.dueToday] === old)
            XCTAssertEqual(old.items.map(\.id), ids)
            XCTAssertEqual(viewport.summary?.collectionVersion, "one")
            XCTAssertNotNil(viewport.errorMessage)
            now = now.addingTimeInterval(30)
        }
        await refresh(viewport, api: api, force: true)
        XCTAssertEqual(viewport.summary?.collectionVersion, "two")
        XCTAssertEqual(viewport.tasks[.dueToday]?.items.map(\.id), ids)
        XCTAssertEqual(viewport.tasks[.dueToday]?.restorationID, ids.last)
        XCTAssertEqual(viewport.tasks[.dueToday]?.pinnedTaskIDs, [ids.last!])
        XCTAssertTrue(api.queries.allSatisfy { $0.asOf == instant })
        XCTAssertNil(viewport.errorMessage)
        viewport.close()
    }

    func testFullCountsAndIndependentFiveWindowsNeverUseLoadedRowCounts() async {
        let api = HomeViewportFixture()
        let viewport = HomeAgendaViewport(now: { self.instant })
        await refresh(viewport, api: api)
        XCTAssertEqual(viewport.summary?.homeCounts.allFocusCount, 2_000)
        XCTAssertEqual(viewport.summary?.homeCounts.distinctTaskUnionCount, 1_500)
        XCTAssertEqual(viewport.tasks.count, 4)
        XCTAssertTrue(viewport.tasks.values.allSatisfy { $0.items.count == 50 && $0.totalCount == 500 })
        XCTAssertEqual(viewport.listItems?.items.count, 50)
        XCTAssertEqual(viewport.listItems?.totalCount, 500)
        XCTAssertEqual(api.summaryReads, 1)
        XCTAssertEqual(api.taskReads, 4)
        XCTAssertEqual(api.listReads, 1)
        XCTAssertTrue(api.queries.allSatisfy { $0.scope == .current && $0.workspaceID == 7 && $0.asOf == instant })
        XCTAssertTrue(api.queries.dropFirst().allSatisfy { $0.collectionVersion == "one" })
        viewport.close()
    }

    func testPartialTransientRefreshRetainsPriorCoherentRowsAndDenialClearsAll() async {
        let api = HomeViewportFixture()
        let viewport = HomeAgendaViewport(now: { self.instant })
        await refresh(viewport, api: api)
        let prior = viewport.tasks[.dueToday]
        api.version = "two"
        api.failureSection = .upcoming
        api.failure = APIError.requestFailed(503, "Unavailable")
        await refresh(viewport, api: api, force: true)
        XCTAssertEqual(viewport.summary?.collectionVersion, "one")
        XCTAssertTrue(viewport.tasks[.dueToday] === prior)
        XCTAssertEqual(prior?.items.count, 50)
        XCTAssertNotNil(viewport.errorMessage)
        api.failure = APIError.requestFailed(403, "Unavailable")
        await refresh(viewport, api: api, force: true)
        XCTAssertNil(viewport.summary)
        XCTAssertTrue(viewport.tasks.isEmpty)
        XCTAssertNil(viewport.listItems)
    }

    func testHeldRefreshSamplesLatestViewportAndDraftPinsAtCoherentPublication() async {
        let api = HomeViewportFixture()
        let viewport = HomeAgendaViewport(now: { self.instant })
        await refresh(viewport, api: api)
        let prior = viewport.tasks[.dueToday]!
        prior.visibleTaskID = prior.items[5].id
        api.holdSection = .attention // Keep the coordinated publication pending.
        let held = Task { await self.refresh(viewport, api: api, force: true) }
        guard await waitForHold({ api.continuation != nil }) else { held.cancel(); viewport.close(); return }
        prior.visibleTaskID = prior.items[40].id
        prior.pinnedTaskIDs = [prior.items[30].id]
        viewport.listItems?.pinnedTaskIDs = [5]
        api.continuation?.resume()
        await held.value
        XCTAssertEqual(viewport.tasks[.dueToday]?.visibleTaskID, 41)
        XCTAssertEqual(viewport.tasks[.dueToday]?.restorationID, 41)
        XCTAssertEqual(viewport.tasks[.dueToday]?.pinnedTaskIDs, [31])
        XCTAssertEqual(viewport.listItems?.pinnedTaskIDs, [5])
        XCTAssertTrue(prior.items.isEmpty, "Only accepted shared publication retires old owners")
        XCTAssertNil(viewport.errorMessage)
        viewport.close()
    }

    func testGatewayFailureShowsAvailabilityKeepsCachedRowsAndRetryRecovers() async {
        let api = HomeViewportFixture()
        let viewport = HomeAgendaViewport(now: { self.instant })
        await refresh(viewport, api: api)
        let prior = viewport.tasks[.dueToday]!
        prior.visibleTaskID = prior.items[5].id
        prior.pinnedTaskIDs = [prior.items[5].id]
        api.failureSection = .upcoming
        api.failure = APIError.requestFailed(502, "Your session has expired. Sign in again.",
            path: "api/v1/agenda/tasks")
        await refresh(viewport, api: api, force: true)
        XCTAssertEqual(viewport.errorMessage, APIError.backendUnavailableMessage)
        XCTAssertTrue(viewport.tasks[.dueToday] === prior)
        XCTAssertEqual(prior.items.count, 50)
        XCTAssertEqual(prior.visibleTaskID, 6)
        XCTAssertEqual(prior.pinnedTaskIDs, [6])
        XCTAssertNotNil(viewport.summary)
        api.failure = nil
        api.failureSection = nil
        await refresh(viewport, api: api, force: true)
        XCTAssertNil(viewport.errorMessage)
        XCTAssertNotNil(viewport.summary)
        viewport.close()
    }

    func testClosedOwnerAndChangedAccountCannotPublishHeldRows() async {
        let api = HomeViewportFixture()
        let viewport = HomeAgendaViewport(now: { self.instant })
        api.holdSection = .attention
        let held = Task { await self.refresh(viewport, api: api) }
        guard await waitForHold({ api.continuation != nil }) else { held.cancel(); viewport.close(); return }
        viewport.close()
        api.continuation?.resume()
        await held.value
        XCTAssertNil(viewport.summary)
        XCTAssertTrue(viewport.tasks.isEmpty)
        api.continuation = nil
        await viewport.refresh(api: api, scope: .all, workspaceID: nil, timeZoneID: "America/New_York",
            revision: 1, accountIdentity: "other-account")
        XCTAssertEqual(viewport.tasks.count, 4)
        XCTAssertEqual(api.queries.last?.scope, .all)
        XCTAssertNil(api.queries.last?.workspaceID)
        viewport.close()
    }

    func testNewRevisionWaitsBehindHeldRefreshAndCoalescesWithoutReadFanout() async {
        let api = HomeViewportFixture()
        let viewport = HomeAgendaViewport(now: { self.instant })
        api.holdSection = .attention
        let first = Task { await self.refresh(viewport, api: api) }
        guard await waitForHold({ api.continuation != nil }) else { first.cancel(); viewport.close(); return }
        let pending = (0..<12).map { _ in Task {
            await viewport.refresh(api: api, scope: .current, workspaceID: 7, timeZoneID: "America/New_York",
                revision: 2, accountIdentity: "account-owner", force: true)
        } }
        for _ in 0..<30 { await Task.yield() }
        guard await waitForHold({ api.taskReads == 4 && api.listReads == 1 }) else {
            api.continuation?.resume(); await first.value; return
        }
        XCTAssertEqual(api.summaryReads, 1)
        XCTAssertEqual(api.taskReads, 4)
        api.continuation?.resume()
        await first.value
        for task in pending { await task.value }
        XCTAssertEqual(api.summaryReads, 2)
        XCTAssertEqual(api.taskReads, 8)
        XCTAssertEqual(api.listReads, 2)
        await viewport.refresh(api: api, scope: .current, workspaceID: 7, timeZoneID: "America/New_York",
            revision: 2, accountIdentity: "account-owner")
        XCTAssertEqual(api.summaryReads, 2, "Only the accepted queued revision is acknowledged")
        viewport.close()
    }

    func testAcknowledgedRetirementQueuesOneForcedRefreshBehindSameRevisionRead() async {
        let api = HomeViewportFixture()
        let viewport = HomeAgendaViewport(now: { self.instant })
        await refresh(viewport, api: api)
        let previous = viewport.listItems!
        previous.visibleTaskID = 42
        previous.pinnedTaskIDs = [31, 42]
        viewport.pendingListItemIDs = [42]
        api.blockedStreams = ["list"]
        api.holdSection = .attention
        let first = Task {
            await viewport.refresh(api: api, scope: .current, workspaceID: 7, timeZoneID: "America/New_York",
                revision: 2, accountIdentity: "account-owner")
        }
        guard await waitForHold({ api.continuation != nil }) else { first.cancel(); viewport.close(); return }
        api.removedListIDs = [42]
        XCTAssertEqual(previous.retireAcknowledgedItem(42), 43)
        viewport.pendingListItemIDs = []
        var queued = 0
        let pending = (0..<12).map { _ in Task {
            queued += 1
            await viewport.refresh(api: api, scope: .current, workspaceID: 7, timeZoneID: "America/New_York",
                revision: 2, accountIdentity: "account-owner", force: true)
        } }
        guard await waitForHold({ queued == 12 }) else {
            first.cancel(); pending.forEach { $0.cancel() }; viewport.close()
            api.continuation?.resume(); await first.value
            return
        }
        XCTAssertEqual(api.summaryReads, 2)
        guard await waitForHold({ api.taskReads == 8 && api.listReads == 2 }) else {
            api.blockedStreams = []; api.continuation?.resume(); await first.value; return
        }
        XCTAssertEqual(api.taskReads, 8)
        XCTAssertEqual(api.listReads, 2, "Forced callbacks wait behind the existing coordinated read")
        api.blockedStreams = []
        api.continuation?.resume()
        await first.value
        for task in pending { await task.value }
        XCTAssertEqual(api.summaryReads, 3, "Many same-revision forced intents coalesce into one followup")
        XCTAssertEqual(api.taskReads, 12)
        XCTAssertEqual(api.listReads, 3)
        XCTAssertEqual(viewport.summary?.homeCounts.listItemsDueTodayCount, 499)
        XCTAssertEqual(viewport.summary?.homeCounts.allFocusCount, 1_999)
        XCTAssertEqual(viewport.listItems?.visibleTaskID, 43)
        XCTAssertEqual(viewport.listItems?.restorationID, 43)
        XCTAssertEqual(viewport.listItems?.pinnedTaskIDs, [31])
        XCTAssertFalse(viewport.listItems!.items.contains { $0.id == 42 })
        XCTAssertNil(viewport.errorMessage)
        await viewport.refresh(api: api, scope: .current, workspaceID: 7, timeZoneID: "America/New_York",
            revision: 2, accountIdentity: "account-owner")
        XCTAssertEqual(api.summaryReads, 3, "The successful followup alone acknowledges the revision")
        viewport.close()
    }

    func testConflictRebasesWholePinnedCollectionOnceAndRepeatedConflictRetainsPrior() async {
        let api = HomeViewportFixture()
        let viewport = HomeAgendaViewport(now: { self.instant })
        await refresh(viewport, api: api)
        let previous = viewport.tasks[.dueToday]
        api.conflictReadsRemaining = 2 // The window's bounded recovery plus the initial read fail.
        api.version = "two"
        await refresh(viewport, api: api, force: true)
        XCTAssertEqual(api.summaryReads, 3)
        XCTAssertEqual(viewport.summary?.collectionVersion, "two")
        XCTAssertNil(viewport.errorMessage)
        XCTAssertFalse(viewport.tasks[.dueToday] === previous)
        let coherent = viewport.tasks[.dueToday]
        api.conflictReadsRemaining = 20
        await refresh(viewport, api: api, force: true)
        XCTAssertEqual(api.summaryReads, 5, "A refresh makes at most one full read-only rebase")
        XCTAssertEqual(viewport.summary?.collectionVersion, "two")
        XCTAssertTrue(viewport.tasks[.dueToday] === coherent)
        XCTAssertNotNil(viewport.errorMessage)
        viewport.close()
    }

    func testDuplicateTaskIdsAcrossSectionsAndListKindHaveIndependentOwners() async {
        let api = HomeViewportFixture()
        let viewport = HomeAgendaViewport(now: { self.instant })
        await refresh(viewport, api: api)
        let due = viewport.tasks[.dueToday]!, attention = viewport.tasks[.attention]!
        XCTAssertEqual(due.items.first?.id, attention.items.first?.id)
        XCTAssertEqual(due.items.first?.id, viewport.listItems?.items.first?.id)
        due.visibleTaskID = 40
        due.pinnedTaskIDs = [31]
        await due.loadNext()
        XCTAssertEqual(due.items.count, 100)
        XCTAssertEqual(attention.items.count, 50)
        XCTAssertTrue(attention.pinnedTaskIDs.isEmpty)
        XCTAssertEqual(viewport.listItems?.items.count, 50)
        viewport.close()
    }

    func testCompletedVisibleListRetiresOnlyAcknowledgedPinAndPublishesNeighborWithFullCounts() async {
        let api = HomeViewportFixture()
        let viewport = HomeAgendaViewport(now: { self.instant })
        await refresh(viewport, api: api)
        let previous = viewport.listItems!
        previous.visibleTaskID = 42
        previous.pinnedTaskIDs = [31, 42]
        api.removedListIDs = [42]
        XCTAssertEqual(previous.retireAcknowledgedItem(42), 43)
        await refresh(viewport, api: api, force: true)
        XCTAssertEqual(viewport.listItems?.visibleTaskID, 43)
        XCTAssertEqual(viewport.listItems?.restorationID, 43)
        XCTAssertEqual(viewport.listItems?.pinnedTaskIDs, [31])
        XCTAssertFalse(viewport.listItems!.items.contains { $0.id == 42 })
        XCTAssertEqual(viewport.summary?.homeCounts.listItemsDueTodayCount, 499)
        XCTAssertEqual(viewport.summary?.homeCounts.allFocusCount, 1_999)
        XCTAssertTrue(api.anchorReads.isEmpty)
        XCTAssertNil(viewport.errorMessage)
        viewport.close()
    }

    func testEditedOrExternallyRemovedVisibleTasksUsePinnedAnchorProofWithoutRetiringOtherDrafts() async {
        let api = HomeViewportFixture()
        let viewport = HomeAgendaViewport(now: { self.instant })
        await refresh(viewport, api: api)
        viewport.tasks[.dueToday]?.visibleTaskID = 42
        viewport.tasks[.dueToday]?.pinnedTaskIDs = [31, 42]
        viewport.tasks[.highPriority]?.visibleTaskID = 1_042
        viewport.tasks[.highPriority]?.pinnedTaskIDs = [1_031, 1_042]
        api.removedTaskIDs = [.dueToday: [42], .highPriority: [1_042]]
        await refresh(viewport, api: api, force: true)
        XCTAssertEqual(viewport.tasks[.dueToday]?.visibleTaskID, 43)
        XCTAssertEqual(viewport.tasks[.dueToday]?.pinnedTaskIDs, [31])
        XCTAssertEqual(viewport.tasks[.highPriority]?.restorationID, 1_043)
        XCTAssertEqual(viewport.tasks[.highPriority]?.pinnedTaskIDs, [1_031])
        XCTAssertEqual(viewport.summary?.homeCounts.dueTodayCount, 499)
        XCTAssertEqual(viewport.summary?.homeCounts.highPriorityCount, 499)
        XCTAssertEqual(Set(api.anchorReads.map(\.id)), [42, 1_042])
        XCTAssertTrue(api.anchorReads.allSatisfy { $0.query.collectionVersion == "one" && $0.query.asOf == instant })
        XCTAssertNil(viewport.errorMessage)
        viewport.close()
    }

    func testHeldMissingRowProofPreservesNewerViewportIntentAtPublication() async {
        let api = HomeViewportFixture()
        let viewport = HomeAgendaViewport(now: { self.instant })
        await refresh(viewport, api: api)
        let previous = viewport.tasks[.dueToday]!
        previous.visibleTaskID = 42; previous.pinnedTaskIDs = [31, 42]
        api.removedTaskIDs = [.dueToday: [42]]
        api.holdAnchorID = 42
        let held = Task { await self.refresh(viewport, api: api, force: true) }
        guard await waitForHold({ api.anchorContinuation != nil }) else { held.cancel(); viewport.close(); return }
        previous.visibleTaskID = 41; previous.pinnedTaskIDs = [31, 41]
        api.anchorContinuation?.resume()
        await held.value
        XCTAssertEqual(viewport.tasks[.dueToday]?.visibleTaskID, 41)
        XCTAssertEqual(viewport.tasks[.dueToday]?.restorationID, 41)
        XCTAssertEqual(viewport.tasks[.dueToday]?.pinnedTaskIDs, [31, 41])
        XCTAssertEqual(viewport.summary?.homeCounts.dueTodayCount, 499)
        XCTAssertNil(viewport.errorMessage)
        viewport.close()
    }

    func testMembershipLookupDenialIsNotMistakenForMissingPredicateRow() async {
        let api = HomeViewportFixture()
        let viewport = HomeAgendaViewport(now: { self.instant })
        await refresh(viewport, api: api)
        viewport.tasks[.dueToday]?.visibleTaskID = 42
        api.removedTaskIDs = [.dueToday: [42]]
        api.anchorFailure = APIError.requestFailed(404, "Unavailable")
        await refresh(viewport, api: api, force: true)
        XCTAssertNil(viewport.summary)
        XCTAssertTrue(viewport.tasks.isEmpty)
        XCTAssertNil(viewport.listItems)
        XCTAssertNotNil(viewport.errorMessage)
    }

    func testHeldSameCodeMissingAnchorAndRevokedMembershipRequireFreshPinnedAuthority() async {
        let api = HomeViewportFixture()
        let viewport = HomeAgendaViewport(now: { self.instant })
        await refresh(viewport, api: api)
        let prior = viewport.tasks[.dueToday]!
        prior.visibleTaskID = 42
        api.removedTaskIDs = [.dueToday: [42]]
        api.holdAnchorID = 42
        let held = Task { await self.refresh(viewport, api: api, force: true) }
        guard await waitForHold({ api.anchorContinuation != nil }) else { held.cancel(); viewport.close(); return }
        XCTAssertEqual(viewport.summary?.homeCounts.dueTodayCount, 500)
        XCTAssertTrue(viewport.tasks[.dueToday] === prior)
        api.pinnedSummaryFailure = APIError.requestFailed(404, "Unavailable",
            rawBody: #"{"code":"paging_resource_not_found"}"#)
        api.anchorContinuation?.resume()
        await held.value
        XCTAssertEqual(api.summaryReads, 3)
        XCTAssertNotNil(api.queries.last?.collectionVersion)
        XCTAssertNil(viewport.summary)
        XCTAssertTrue(viewport.tasks.isEmpty)
        XCTAssertNil(viewport.listItems)
        XCTAssertNotNil(viewport.errorMessage)
        XCTAssertTrue(prior.items.isEmpty)
    }

    func testClosingOwnerResetsItsOneAutomaticRebaseAllowance() async {
        let api = HomeViewportFixture()
        let viewport = HomeAgendaViewport(now: { self.instant })
        await refresh(viewport, api: api)
        api.failureSection = .dueToday; api.failure = APIError.requestFailed(409, "Changed")
        await viewport.tasks[.dueToday]?.loadNext()
        XCTAssertTrue(viewport.needsAutomaticRebase())
        XCTAssertFalse(viewport.needsAutomaticRebase())
        viewport.close()
        api.failure = nil
        await refresh(viewport, api: api)
        api.failure = APIError.requestFailed(409, "Changed")
        await viewport.tasks[.dueToday]?.loadNext()
        XCTAssertTrue(viewport.needsAutomaticRebase())
        viewport.close()
    }

    func testAmbiguousRow404FollowedByUnavailableAuthorityDoesNotLeaveProtectedCloudData() async {
        for status in [503, 429] {
            let api = HomeViewportFixture()
            let viewport = HomeAgendaViewport(now: { self.instant })
            await refresh(viewport, api: api)
            viewport.tasks[.dueToday]?.visibleTaskID = 42
            api.removedTaskIDs = [.dueToday: [42]]
            api.pinnedSummaryFailure = APIError.requestFailed(status, "Unavailable")
            await refresh(viewport, api: api, force: true)
            XCTAssertEqual(api.summaryReads, 3)
            XCTAssertNil(viewport.summary)
            XCTAssertTrue(viewport.tasks.isEmpty)
            XCTAssertNil(viewport.listItems)
            XCTAssertNotNil(viewport.errorMessage)
            XCTAssertEqual(viewport.retryAt != nil, status == 429)
            viewport.close()
        }
    }

    func testLaterProofFailureCannotLoseEarlierAmbiguousAuthorityFlag() async {
        let api = HomeViewportFixture()
        let viewport = HomeAgendaViewport(now: { self.instant })
        await refresh(viewport, api: api)
        viewport.tasks[.dueToday]?.visibleTaskID = 41
        viewport.tasks[.dueToday]?.pinnedTaskIDs = [31, 41, 42]
        api.removedTaskIDs = [.dueToday: [41, 42]]
        api.anchorFailureID = 42
        api.anchorFailure = APIError.requestFailed(503, "Unavailable")
        await refresh(viewport, api: api, force: true)
        XCTAssertEqual(api.anchorReads.map(\.id), [41, 42])
        XCTAssertEqual(api.summaryReads, 2, "The later failed proof precedes authority confirmation")
        XCTAssertNil(viewport.summary)
        XCTAssertTrue(viewport.tasks.isEmpty)
        XCTAssertNil(viewport.listItems)
        XCTAssertNotNil(viewport.errorMessage)
        viewport.close()
    }

    private func waitForHold(_ condition: () -> Bool) async -> Bool {
        let deadline = ContinuousClock.now + .seconds(3)
        while !condition(), ContinuousClock.now < deadline { await Task.yield() }
        guard condition() else { XCTFail("Expected held Home read did not arrive within three seconds"); return false }
        return true
    }

    private func refresh(_ viewport: HomeAgendaViewport, api: HomeViewportFixture, force: Bool = false) async {
        await viewport.refresh(api: api, scope: .current, workspaceID: 7, timeZoneID: "America/New_York",
            revision: 1, accountIdentity: "account-owner", force: force)
    }
}

@MainActor
private final class HomeViewportFixture: HomePagingAPIProviding {
    var version = "one"
    var pageLength = 50
    var summaryReads = 0, taskReads = 0, listReads = 0
    var queries: [HomePageQuery] = []
    var failureSection: HomeTaskSection?
    var failure: Error?
    var holdSection: HomeTaskSection?
    var continuation: CheckedContinuation<Void, Never>?
    var conflictReadsRemaining = 0
    var removedTaskIDs: [HomeTaskSection: Set<Int>] = [:]
    var removedListIDs: Set<Int> = []
    var anchorReads: [(id: Int, query: HomePageQuery)] = []
    var holdAnchorID: Int?
    var anchorContinuation: CheckedContinuation<Void, Never>?
    var anchorFailure: Error?
    var anchorFailureID: Int?
    var pinnedSummaryFailure: Error?
    var blockedStreams: Set<String> = []
    var startedStreams: Set<String> = []
    var activeReads = 0
    var maximumActiveReads = 0
    var cancelledReads = 0
    var failures: [HomeTaskSection: APIError] = [:]

    private func waitAtBarrier(_ stream: String) async throws {
        startedStreams.insert(stream)
        maximumActiveReads = max(maximumActiveReads, activeReads)
        do {
            while blockedStreams.contains(stream) { try await Task.sleep(for: .milliseconds(2)) }
            try Task.checkCancellation()
        } catch {
            cancelledReads += 1
            throw error
        }
    }

    func getHomeAgendaSummary(_ query: HomePageQuery) async throws -> HomeAgendaSummary {
        summaryReads += 1
        queries.append(query)
        if query.collectionVersion != nil, let pinnedSummaryFailure { throw pinnedSummaryFailure }
        let counts = HomeTaskSection.allCases.map { taskIDs($0).count }
        let union = Set(HomeTaskSection.allCases.flatMap { taskIDs($0) }).count
        return HomeAgendaSummary(homeCounts: HomeAgendaCounts(dueTodayCount: counts[0], attentionCount: counts[1],
            upcomingCount: counts[2], highPriorityCount: counts[3], listItemsDueTodayCount: 500 - removedListIDs.count,
            distinctTaskUnionCount: union, allFocusCount: union + 500 - removedListIDs.count), collectionVersion: version)
    }

    func getHomeTaskPage(section: HomeTaskSection, query: HomePageQuery,
                         page: BoardPageRequest) async throws -> CollectionPageResponse<KanbanTask> {
        taskReads += 1
        activeReads += 1
        defer { activeReads -= 1 }
        try await waitAtBarrier(section.rawValue)
        queries.append(query)
        if holdSection == section {
            holdSection = nil
            await withCheckedContinuation { continuation = $0 }
        }
        if conflictReadsRemaining > 0 {
            conflictReadsRemaining -= 1
            throw APIError.requestFailed(409, "Changed revision", rawBody: #"{"code":"paging_collection_changed"}"#)
        }
        if failureSection == section, let failure { throw failure }
        if let failure = failures[section] { throw failure }
        let rows = taskIDs(section).map { id in
            var task = KanbanTask.blank(boardId: 3, columnName: "Open")
            task.id = id
            task.workspaceId = 7
            return task
        }
        try await checkAnchor(page, query: query, ids: Set(rows.map(\.id)))
        return makePage(rows, page: page)
    }

    func getHomeListItemPage(query: HomePageQuery,
                             page: BoardPageRequest) async throws -> CollectionPageResponse<TaskListItem> {
        listReads += 1
        activeReads += 1
        defer { activeReads -= 1 }
        try await waitAtBarrier("list")
        queries.append(query)
        let rows = (1...500).filter { !removedListIDs.contains($0) }.map { index in
            var item = TaskListItem.blank(listId: 2)
            item.id = index
            item.workspaceId = 7
            return item
        }
        try await checkAnchor(page, query: query, ids: Set(rows.map(\.id)))
        return makePage(rows, page: page)
    }

    private func taskIDs(_ section: HomeTaskSection) -> [Int] {
        let offset = section == .upcoming ? 500 : section == .highPriority ? 1_000 : 0
        return (1...500).map { offset + $0 }.filter { !(removedTaskIDs[section]?.contains($0) ?? false) }
    }

    private func checkAnchor(_ page: BoardPageRequest, query: HomePageQuery, ids: Set<Int>) async throws {
        guard let anchor = page.anchorID, page.cursor == nil else { return }
        anchorReads.append((anchor, query))
        if holdAnchorID == anchor {
            holdAnchorID = nil
            await withCheckedContinuation { anchorContinuation = $0 }
        }
        if let anchorFailure, anchorFailureID == nil || anchorFailureID == anchor { throw anchorFailure }
        guard ids.contains(anchor) else {
            throw APIError.requestFailed(404, "Missing member", rawBody: #"{"code":"paging_resource_not_found"}"#)
        }
    }

    private func makePage<Item: Decodable & Identifiable>(_ rows: [Item], page: BoardPageRequest)
        -> CollectionPageResponse<Item> where Item.ID == Int {
        let start = page.cursor.flatMap(Int.init) ?? page.anchorID.flatMap { anchor in rows.firstIndex { $0.id == anchor } } ?? 0
        let end = min(rows.count, start + min(pageLength, page.pageSize))
        return CollectionPageResponse(items: Array(rows[start..<end]), nextCursor: end < rows.count ? String(end) : nil,
            collectionVersion: version, totalCount: page.cursor == nil ? rows.count : nil,
            isAnchoredWindow: page.anchorID != nil || page.beforeID != nil)
    }
}
