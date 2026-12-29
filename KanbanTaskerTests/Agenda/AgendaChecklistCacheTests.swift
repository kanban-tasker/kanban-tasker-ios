import XCTest

@testable import KanbanTasker

@MainActor
final class AgendaChecklistCacheTests: XCTestCase {
    private let key = AgendaChecklistCache.Key(workspaceID: 7, taskID: 9)

    func testExpansionLabelsUseExactRemainingCounts() {
        XCTAssertEqual(AgendaDetailCopy.moreChecklist(1), "+1 more checklist item")
        XCTAssertEqual(AgendaDetailCopy.moreChecklist(97), "+97 more checklist items")
        XCTAssertEqual(AgendaDetailCopy.moreTags(1), "+1 more tag")
        XCTAssertEqual(AgendaDetailCopy.moreTags(5), "+5 more tags")
    }

    func testIndependentPreferencesDefaultToCompactAndPersist() throws {
        let name = "AgendaDetailTests.\(UUID())"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: name))
        defer { defaults.removePersistentDomain(forName: name) }
        let keys = [AgendaDetailPreference.today, AgendaDetailPreference.myPlate,
            AgendaDetailPreference.calendar, AgendaDetailPreference.board]

        XCTAssertEqual(Set(keys).count, 4)
        for key in keys { XCTAssertFalse(defaults.bool(forKey: key)) }
        defaults.set(true, forKey: keys[0])

        XCTAssertTrue(try XCTUnwrap(UserDefaults(suiteName: name)).bool(forKey: keys[0]))
        XCTAssertFalse(defaults.bool(forKey: keys[1]))
        XCTAssertFalse(defaults.bool(forKey: keys[2]))
        XCTAssertFalse(defaults.bool(forKey: keys[3]))
        defaults.set(true, forKey: keys[3])
        XCTAssertTrue(try XCTUnwrap(UserDefaults(suiteName: name)).bool(forKey: keys[3]))
    }

    func testVisiblePreviewSingleFlightAndReuseAcrossPages() async throws {
        let cache = AgendaChecklistCache()
        let fixture = Fixture()
        configure(cache, fixture)
        let first = UUID()
        let second = UUID()

        cache.register(first, key: key, revision: 1)
        cache.register(second, key: key, revision: 1)
        try await settle(cache)

        XCTAssertEqual(fixture.reads, [3])
        XCTAssertEqual(cache.entries[key]?.items.count, 3)

        cache.unregister(first)
        cache.unregister(second)

        cache.register(UUID(), key: key, revision: 1)
        try await settle(cache)

        XCTAssertEqual(fixture.reads, [3])

        cache.close()
    }

    func testSummaryRetiresOnRefreshAndDoesNotCrossWorkspaceOrOwner() async throws {
        let cache = AgendaChecklistCache()
        let fixture = Fixture()
        configure(cache, fixture)
        let registration = UUID()
        cache.register(registration, key: key, revision: 1)
        try await settle(cache)

        XCTAssertEqual(cache.summary(for: key)?.total, 100)
        XCTAssertEqual(cache.summary(for: key)?.completed, 0)
        XCTAssertNil(cache.summary(for: .init(workspaceID: 8, taskID: key.taskID)))
        cache.unregister(registration)
        cache.refreshCachedPreviews(revision: 1)
        XCTAssertNil(cache.summary(for: key), "An invisible stale preview must not override fresh board counts")

        fixture.firstComplete = true
        cache.register(registration, key: key, revision: 1)
        try await settle(cache)
        XCTAssertEqual(cache.summary(for: key)?.completed, 1)
        cache.close()
        XCTAssertNil(cache.summary(for: key))
    }

    func testPageRefreshRevalidatesExternalEditsWithoutLocalRevisionChange() async throws {
        let cache = AgendaChecklistCache()
        var serverStep = TaskStep(id: 1, taskId: 9, title: "Original", isComplete: false, position: 1)
        var reads = 0
        cache.configure(
            owner: "A",
            read: { _, _ in
                reads += 1
                return TaskStepPage(
                    items: [serverStep], nextCursor: nil, collectionVersion: "v\(reads)",
                    totalCount: 1, isAnchoredWindow: false,
                    stepCounts: .init(completedCount: serverStep.isComplete ? 1 : 0))
            }, save: { _, step in step })

        cache.register(UUID(), key: key, revision: 1)
        try await settle(cache)
        serverStep.title = "Edited in another client"
        serverStep.isComplete = true

        cache.refreshCachedPreviews(revision: 1)

        XCTAssertEqual(cache.entries[key]?.items.first?.title, "Original", "Keep usable content while refreshing")
        try await settle(cache)

        XCTAssertEqual(reads, 2)
        XCTAssertEqual(cache.entries[key]?.items.first?.title, serverStep.title)
        XCTAssertEqual(cache.entries[key]?.completed, 1)

        XCTAssertEqual(cache.summary(for: key)?.completed, 1)
        XCTAssertFalse(try XCTUnwrap(cache.entries[key]).needsRefresh)

        cache.close()
    }

    func testPageRefreshDefersInvisiblePreviewsUntilTheyReappear() async throws {
        let cache = AgendaChecklistCache()
        let fixture = Fixture()
        configure(cache, fixture)
        let registration = UUID()

        cache.register(registration, key: key, revision: 1)
        try await settle(cache)

        cache.unregister(registration)

        cache.refreshCachedPreviews(revision: 1)
        try await settle(cache)

        XCTAssertEqual(fixture.reads, [3])
        XCTAssertTrue(try XCTUnwrap(cache.entries[key]).needsRefresh)

        cache.register(UUID(), key: key, revision: 1)
        try await settle(cache)

        XCTAssertEqual(fixture.reads, [3, 3])

        cache.close()
    }

    func testRepeatedRefreshDuringSavePreservesOptimisticRowAndCoalescesRead() async throws {
        let cache = AgendaChecklistCache()
        let fixture = Fixture()
        configure(cache, fixture)

        cache.register(UUID(), key: key, revision: 1)
        try await settle(cache)

        fixture.holdSave = true

        let saving = Task { await cache.toggle(1, key: key) }
        try await eventually { fixture.saveContinuation != nil }
        for _ in 0..<5 { cache.refreshCachedPreviews(revision: 1) }

        XCTAssertEqual(fixture.reads, [3])
        XCTAssertEqual(cache.entries[key]?.items.first?.isComplete, true)
        XCTAssertEqual(cache.entries[key]?.savingStepIDs, [1])

        fixture.saveContinuation?.resume(
            returning: .init(id: 1, taskId: 9, title: "Step 1", isComplete: true, position: 1))
        fixture.saveContinuation = nil
        await saving.value
        try await settle(cache)

        XCTAssertEqual(fixture.reads, [3, 3])
        XCTAssertFalse(try XCTUnwrap(cache.entries[key]).needsRefresh)

        cache.close()
    }

    func testOffscreenExplicitRefreshRetriesFailedPreviewOnlyOnceOnReturn() async throws {
        for stillOffline in [false, true] {
            let cache = AgendaChecklistCache()
            let fixture = Fixture()
            configure(cache, fixture)
            let view = UUID()

            cache.register(view, key: key, revision: 1)
            try await settle(cache)
            let entry = try XCTUnwrap(cache.entries[key])
            fixture.failure = APIError.requestFailed(503, "Unavailable")
            cache.refreshCachedPreviews(revision: 1)
            try await settle(cache)
            XCTAssertNotNil(entry.error)

            cache.unregister(view)
            cache.register(view, key: key, revision: 1)
            try await settle(cache)
            XCTAssertEqual(fixture.reads.count, 2, "Scrolling alone must not retry the failure")

            cache.unregister(view)
            if !stillOffline { fixture.failure = nil }
            for _ in 0..<3 { cache.refreshCachedPreviews(revision: 1) }
            try await settle(cache)
            XCTAssertEqual(fixture.reads.count, 2, "Wait until visible")

            cache.register(view, key: key, revision: 1)
            try await settle(cache)
            cache.unregister(view)
            cache.register(view, key: key, revision: 1)
            try await settle(cache)

            XCTAssertEqual(fixture.reads.count, 3, "Coalesce explicit refreshes into one retry")
            XCTAssertEqual(entry.error != nil, stillOffline)
            XCTAssertEqual(entry.items.count, 3)
            cache.close()
        }
    }

    func testOffscreenRefreshDuringRateLimitStillHonorsCooldownOnReturn() async throws {
        let cache = AgendaChecklistCache()
        let fixture = Fixture()
        fixture.failure = APIError.requestFailed(429, "Wait")
        configure(cache, fixture)
        let view = UUID()
        cache.register(view, key: key, revision: 1)
        try await settle(cache)
        let entry = try XCTUnwrap(cache.entries[key])

        cache.unregister(view)
        cache.refreshCachedPreviews(revision: 1)
        fixture.failure = nil
        cache.register(view, key: key, revision: 1)
        try await settle(cache)
        XCTAssertEqual(fixture.reads.count, 1)
        XCTAssertNotNil(entry.error)

        entry.retryAt = .distantPast
        cache.register(view, key: key, revision: 1)
        try await settle(cache)
        XCTAssertEqual(fixture.reads.count, 2)
        XCTAssertNil(entry.error)
        cache.close()
    }

    func testDeletionDuringPreviewReadCannotPublishAnErrorOrQueueAnotherRead() async throws {
        let cache = AgendaChecklistCache(), fixture = Fixture()
        fixture.holdRead = true
        configure(cache, fixture)
        cache.register(UUID(), key: key, revision: 1)
        try await eventually { fixture.readContinuations.count == 1 }
        cache.retireDeletedTask(key)
        cache.refreshCachedPreviews(revision: 2)
        fixture.releaseReads()
        try await settle(cache)
        XCTAssertNil(cache.entries[key])
        XCTAssertEqual(fixture.reads, [3])
        cache.close()
    }

    func testRefreshDuringReadDoesNotPublishSupersededSnapshot() async throws {
        let cache = AgendaChecklistCache()
        let fixture = Fixture()

        fixture.holdRead = true
        configure(cache, fixture)

        cache.register(UUID(), key: key, revision: 1)
        try await eventually { fixture.readContinuations.count == 1 }
        for _ in 0..<5 { cache.refreshCachedPreviews(revision: 1) }
        fixture.releaseReads()
        try await eventually { fixture.reads.count == 2 }

        XCTAssertNil(cache.entries[key]?.total, "The superseded snapshot must not flash into view")

        fixture.holdRead = false
        fixture.releaseReads()
        try await settle(cache)

        XCTAssertEqual(fixture.reads, [3, 3])
        XCTAssertEqual(cache.entries[key]?.total, 100)

        cache.close()
    }

    func testWaitingToggleUsesLatestTitleAndDoesNotUndoAnExternalCompletion() async throws {
        for alreadyCompleted in [false, true] {
            let cache = AgendaChecklistCache()
            let fixture = Fixture()
            var submitted: [TaskStep] = []
            cache.configure(owner: "A", read: fixture.read, save: { _, step in
                submitted.append(step)
                return step
            })

            cache.register(UUID(), key: key, revision: 1)
            try await settle(cache)
            fixture.holdRead = true
            cache.refreshCachedPreviews(revision: 1)
            try await eventually { fixture.readContinuations.count == 1 }

            let tap = Task { await cache.toggle(1, key: key) }
            try await eventually { cache.entries[key]?.isSaving == true }
            cache.refreshCachedPreviews(revision: 1)
            fixture.firstTitle = "Renamed elsewhere"
            fixture.firstComplete = alreadyCompleted
            fixture.holdRead = false
            fixture.releaseReads()
            await tap.value

            XCTAssertEqual(fixture.reads, [3, 3, 3])
            XCTAssertEqual(submitted.map(\.title), alreadyCompleted ? [] : ["Renamed elsewhere"])
            XCTAssertEqual(cache.entries[key]?.items.first?.isComplete, true)
            XCTAssertEqual(cache.entries[key]?.completed, 1)
            XCTAssertEqual(cache.entries[key]?.savingStepIDs, [])
            cache.close()
        }
    }

    func testSuperseded503HonorsOneExplicitRefreshEvenIfItAlsoFails() async throws {
        for stillOffline in [false, true] {
            let cache = AgendaChecklistCache()
            let fixture = Fixture()
            fixture.holdRead = true
            configure(cache, fixture)
            cache.register(UUID(), key: key, revision: 1)
            try await eventually { fixture.readContinuations.count == 1 }

            for _ in 0..<5 { cache.refreshCachedPreviews(revision: 1) }
            let failure = APIError.requestFailed(503, "Unavailable")
            fixture.failure = stillOffline ? failure : nil
            fixture.holdRead = false
            fixture.failHeldRead(failure)
            try await settle(cache)

            XCTAssertEqual(fixture.reads, [3, 3])
            XCTAssertEqual(cache.entries[key]?.error != nil, stillOffline)
            XCTAssertEqual(cache.entries[key]?.total, stillOffline ? nil : 100)
            cache.close()
        }
    }

    func testToggleWaitsForQueuedRefreshWithoutTakingAFourthReadSlot() async throws {
        let cache = AgendaChecklistCache()
        let fixture = Fixture()
        let view = UUID()
        var submitted: [TaskStep] = []
        cache.configure(owner: "A", read: fixture.read, save: { _, step in
            submitted.append(step)
            return step
        })

        cache.register(view, key: key, revision: 1)
        try await settle(cache)
        fixture.holdRead = true

        for taskID in 101...103 {
            cache.register(UUID(), key: .init(workspaceID: 7, taskID: taskID), revision: 1)
        }
        try await eventually { fixture.readContinuations.count == 3 }
        fixture.firstTitle = "Updated before the read slot opened"
        cache.register(view, key: key, revision: 2)

        let tap = Task { await cache.toggle(1, key: key) }
        try await eventually { cache.entries[key]?.isSaving == true }
        XCTAssertTrue(submitted.isEmpty)
        XCTAssertEqual(fixture.reads.count, 4, "Only the initial preview and the three held reads have started")

        fixture.holdRead = false
        fixture.releaseReads()
        await tap.value

        XCTAssertEqual(fixture.reads.count, 5)
        XCTAssertEqual(submitted.map(\.title), [fixture.firstTitle])
        XCTAssertEqual(submitted.map(\.isComplete), [true])
        cache.close()
    }

    func testSupersessionDoesNotBypassAccessDenialOrRateLimit() async throws {
        for status in [401, 402, 403, 404, 429] {
            let cache = AgendaChecklistCache()
            let fixture = Fixture()
            configure(cache, fixture)
            cache.register(UUID(), key: key, revision: 1)
            try await settle(cache)
            fixture.holdRead = true
            cache.refreshCachedPreviews(revision: 1)
            try await eventually { fixture.readContinuations.count == 1 }

            let tap = Task { await cache.toggle(1, key: key) }
            try await eventually { cache.entries[key]?.isSaving == true }
            cache.refreshCachedPreviews(revision: 1)
            fixture.holdRead = false
            fixture.failHeldRead(APIError.requestFailed(status, "Rejected"))
            await tap.value
            try await settle(cache)

            XCTAssertEqual(fixture.reads, [3, 3])
            XCTAssertEqual(fixture.saves, 0)
            XCTAssertNotNil(cache.entries[key]?.error)
            XCTAssertEqual(cache.entries[key]?.items.count, status == 429 ? 3 : 0)
            XCTAssertEqual(cache.entries[key]?.total, status == 429 ? 100 : nil)
            XCTAssertEqual(cache.entries[key]?.completed, status == 429 ? 0 : nil)
            XCTAssertEqual(cache.entries[key]?.retryAt != nil, status == 429)
            cache.close()
        }
    }

    func test402SaveClearsRowsAndCountsUntilAccessIsRevalidated() async throws {
        let cache = AgendaChecklistCache()
        let fixture = Fixture()
        var saves = 0
        cache.configure(owner: "A", read: fixture.read, save: { _, _ in
            saves += 1
            throw APIError.requestFailed(402, "Workspace access denied")
        })
        cache.register(UUID(), key: key, revision: 1)
        try await settle(cache)
        let entry = try XCTUnwrap(cache.entries[key])

        await cache.toggle(1, key: key)
        await cache.toggle(2, key: key)
        XCTAssertEqual(saves, 1)
        XCTAssertNotNil(entry.error)
        XCTAssertTrue(entry.items.isEmpty)
        XCTAssertNil(entry.total)
        XCTAssertNil(entry.completed)

        cache.refreshCachedPreviews(revision: 1)
        try await settle(cache)
        XCTAssertNil(entry.error)
        XCTAssertEqual(entry.items.count, 3)
        cache.close()
    }

    func testWaitingToggleStopsWhenLastViewLeavesOrOwnerCloses() async throws {
        for retireOwner in [false, true] {
            let cache = AgendaChecklistCache()
            let fixture = Fixture()
            let view = UUID()
            configure(cache, fixture)
            cache.register(view, key: key, revision: 1)
            try await settle(cache)
            fixture.holdRead = true
            cache.refreshCachedPreviews(revision: 1)
            try await eventually { fixture.readContinuations.count == 1 }

            let tap = Task { await cache.toggle(1, key: key) }
            try await eventually { cache.entries[key]?.isSaving == true }
            if retireOwner {
                cache.close()
            } else {
                cache.unregister(view)
            }
            await tap.value
            fixture.releaseReads()
            try await settle(cache)

            XCTAssertEqual(fixture.saves, 0)
            cache.close()
        }
    }

    func testExpansionStaysBoundedWithoutHidingFullChecklist() async throws {
        let cache = AgendaChecklistCache()
        let fixture = Fixture()
        configure(cache, fixture)

        cache.register(UUID(), key: key, revision: 1)
        try await settle(cache)
        for _ in 0..<10 {
            cache.request(key, revision: 1, expand: true)
            try await settle(cache)
        }

        XCTAssertEqual(cache.entries[key]?.items.count, 30)
        XCTAssertEqual(cache.entries[key]?.total, 100)
        XCTAssertFalse(cache.entries[key]?.canExpand ?? true)
        XCTAssertTrue(fixture.reads.allSatisfy { $0 <= 30 })

        cache.close()
    }

    func testOptimisticSaveSingleFlightAndRollback() async throws {
        let cache = AgendaChecklistCache()
        let fixture = Fixture()
        configure(cache, fixture)

        cache.register(UUID(), key: key, revision: 1)
        try await settle(cache)

        fixture.holdSave = true

        let save = Task { await cache.toggle(1, key: key) }
        try await eventually { fixture.saveContinuation != nil }

        XCTAssertEqual(cache.entries[key]?.items.first?.isComplete, true)
        XCTAssertEqual(cache.entries[key]?.completed, 1)
        XCTAssertEqual(cache.summary(for: key)?.completed, 1, "Compact count follows the optimistic checkbox")

        await cache.toggle(1, key: key)

        XCTAssertEqual(fixture.saves, 1)

        fixture.saveContinuation?.resume(throwing: APIError.requestFailed(503, "offline"))
        fixture.saveContinuation = nil
        await save.value

        XCTAssertEqual(cache.entries[key]?.items.first?.isComplete, false)
        XCTAssertEqual(cache.entries[key]?.completed, 0)
        XCTAssertNotNil(cache.entries[key]?.error)
        XCTAssertNil(cache.summary(for: key), "A failed mutation cannot override authoritative card counts")
        cache.request(key, revision: 1)
        try await settle(cache)

        fixture.holdSave = false

        await cache.toggle(1, key: key)

        XCTAssertEqual(cache.entries[key]?.items.first?.isComplete, true)
        XCTAssertNil(cache.entries[key]?.error)

        cache.close()
    }

    func testOwnerChangeDropsLateSave() async throws {
        let cache = AgendaChecklistCache()
        let fixture = Fixture()
        configure(cache, fixture)

        cache.register(UUID(), key: key, revision: 1)
        try await settle(cache)

        fixture.holdSave = true

        let save = Task { await cache.toggle(1, key: key) }
        try await eventually { fixture.saveContinuation != nil }

        cache.close()
        configure(cache, Fixture(), owner: "B")

        cache.register(UUID(), key: key, revision: 1)
        try await settle(cache)

        fixture.saveContinuation?.resume(
            returning: .init(id: 1, taskId: 9, title: "Old owner", isComplete: true, position: 1))
        fixture.saveContinuation = nil
        await save.value

        XCTAssertEqual(cache.owner, "B")
        XCTAssertEqual(cache.entries[key]?.items.first?.isComplete, false)

        cache.close()
    }

    func testExpansionDuringSaveIsRetainedAndRepeatedTapsCoalesce() async throws {
        let cache = AgendaChecklistCache()
        let fixture = Fixture()
        configure(cache, fixture)

        cache.register(UUID(), key: key, revision: 1)
        try await settle(cache)

        fixture.holdSave = true

        let saving = Task { await cache.toggle(1, key: key) }
        try await eventually { fixture.saveContinuation != nil }
        for _ in 0..<5 { cache.request(key, revision: 1, expand: true) }

        XCTAssertEqual(cache.entries[key]?.limit, 8)
        XCTAssertEqual(fixture.reads, [3], "Do not race a snapshot read with a pending save")

        fixture.saveContinuation?.resume(
            returning: .init(id: 1, taskId: 9, title: "Step 1", isComplete: true, position: 1))
        fixture.saveContinuation = nil
        await saving.value
        try await settle(cache)

        XCTAssertEqual(fixture.reads, [3, 8])
        XCTAssertEqual(cache.entries[key]?.items.count, 8)

        cache.close()
    }

    func testIndependentRowsSaveWithoutLockingOrRollingBackOtherRows() async throws {
        let cache = AgendaChecklistCache()
        let fixture = Fixture()
        var receipts: [Int: CheckedContinuation<TaskStep, Error>] = [:]
        cache.configure(
            owner: "A", read: { key, limit in try await fixture.read(key, limit: limit) },
            save: { _, step in try await withCheckedThrowingContinuation { receipts[step.id] = $0 } })

        cache.register(UUID(), key: key, revision: 1)
        try await settle(cache)
        let first = Task { await cache.toggle(1, key: key) }
        try await eventually { receipts[1] != nil }

        XCTAssertEqual(cache.entries[key]?.savingStepIDs, [1])
        let second = Task { await cache.toggle(2, key: key) }
        try await eventually { receipts[2] != nil }

        XCTAssertEqual(cache.entries[key]?.completed, 2)
        receipts[2]?.resume(returning: .init(id: 2, taskId: 9, title: "Step 2", isComplete: true, position: 2))
        await second.value
        receipts[1]?.resume(throwing: APIError.requestFailed(503, "offline"))
        await first.value

        XCTAssertEqual(cache.entries[key]?.completed, 1)
        XCTAssertEqual(cache.entries[key]?.items[0].isComplete, false)
        XCTAssertEqual(cache.entries[key]?.items[1].isComplete, true)
        XCTAssertEqual(cache.entries[key]?.savingStepIDs, [])

        cache.close()
    }

    func testOwnerChangeDropsLateRead() async throws {
        let cache = AgendaChecklistCache()
        let old = Fixture()
        let fresh = Fixture()
        old.holdRead = true
        configure(cache, old)

        cache.register(UUID(), key: key, revision: 1)
        try await eventually { !old.readContinuations.isEmpty }
        configure(cache, fresh, owner: "B")

        cache.register(UUID(), key: key, revision: 2)
        try await settle(cache)
        old.releaseReads()
        try await settle(cache)

        XCTAssertEqual(cache.owner, "B")
        XCTAssertEqual(cache.entries[key]?.revision, 2)

        cache.close()
    }

    func testTransportCancellationOffersRecoveryInsteadOfEndlessSpinner() async throws {
        let cache = AgendaChecklistCache()
        let fixture = Fixture()

        fixture.failure = CancellationError()
        configure(cache, fixture)

        cache.register(UUID(), key: key, revision: 1)
        try await settle(cache)

        XCTAssertFalse(cache.entries[key]?.isLoading ?? true)
        XCTAssertNotNil(cache.entries[key]?.error)

        fixture.failure = nil
        cache.request(key, revision: 1)
        try await settle(cache)

        XCTAssertEqual(cache.entries[key]?.items.count, 3)
        XCTAssertNil(cache.entries[key]?.error)

        cache.close()
    }

    func testWrongTaskSaveReceiptRollsBackWithoutAcceptingItsData() async throws {
        let cache = AgendaChecklistCache()
        let fixture = Fixture()
        cache.configure(
            owner: "A", read: fixture.read,
            save: { _, step in
                var invalid = step
                invalid.taskId = 999
                return invalid
            })

        cache.register(UUID(), key: key, revision: 1)
        try await settle(cache)

        await cache.toggle(1, key: key)

        XCTAssertEqual(cache.entries[key]?.items.first?.taskId, key.taskID)
        XCTAssertEqual(cache.entries[key]?.items.first?.isComplete, false)
        XCTAssertNotNil(cache.entries[key]?.error)

        cache.close()
    }

    func testRevisionDuringHeldReadGetsOneFollowup() async throws {
        let cache = AgendaChecklistCache()
        let fixture = Fixture()

        fixture.holdRead = true
        configure(cache, fixture)
        let id = UUID()

        cache.register(id, key: key, revision: 1)
        try await eventually { !fixture.readContinuations.isEmpty }

        cache.register(id, key: key, revision: 2)

        fixture.holdRead = false
        fixture.releaseReads()
        try await settle(cache)

        XCTAssertEqual(fixture.reads, [3, 3])
        XCTAssertEqual(cache.entries[key]?.revision, 2)

        cache.close()
    }

    func testConcurrencyLimitAndOffscreenQueueRemoval() async throws {
        let cache = AgendaChecklistCache()
        let fixture = Fixture()

        fixture.holdRead = true
        configure(cache, fixture)
        let ids = (0..<10).map { _ in UUID() }
        for index in ids.indices {
            cache.register(ids[index], key: .init(workspaceID: 7, taskID: index + 1), revision: 1)
        }
        try await eventually { fixture.reads.count == 3 }

        XCTAssertEqual(fixture.reads.count, 3)
        ids.forEach { cache.unregister($0) }

        fixture.holdRead = false
        fixture.releaseReads()
        try await settle(cache)

        XCTAssertEqual(fixture.reads.count, 3)

        cache.close()
    }

    func testTransientPreservesRowsButDeniedClearsAnd429BacksOff() async throws {
        let cache = AgendaChecklistCache()
        let fixture = Fixture()
        configure(cache, fixture)

        cache.register(UUID(), key: key, revision: 1)
        try await settle(cache)

        fixture.failure = APIError.requestFailed(503, "offline")
        cache.request(key, revision: 2)
        try await settle(cache)

        XCTAssertEqual(cache.entries[key]?.items.count, 3)

        fixture.failure = APIError.requestFailed(403, "denied")
        cache.request(key, revision: 2)
        try await settle(cache)

        XCTAssertEqual(cache.entries[key]?.items.count, 0)
        XCTAssertNil(cache.entries[key]?.total)

        fixture.failure = APIError.requestFailed(429, "wait")
        cache.request(key, revision: 2)
        try await settle(cache)
        let reads = fixture.reads.count
        cache.request(key, revision: 2)

        cache.register(UUID(), key: key, revision: 3)
        try await settle(cache)

        XCTAssertEqual(fixture.reads.count, reads)
        XCTAssertNotNil(cache.entries[key]?.retryAt)

        cache.close()
    }

    func testLRUEvictsOnlyNonvisibleEntries() async throws {
        let cache = AgendaChecklistCache()
        let fixture = Fixture()
        configure(cache, fixture)

        cache.register(UUID(), key: key, revision: 1)
        for index in 100..<160 {
            let id = UUID()
            cache.register(id, key: .init(workspaceID: 7, taskID: index), revision: 1)
            try await settle(cache)
            cache.unregister(id)
        }

        XCTAssertLessThanOrEqual(cache.entries.count, 48)
        XCTAssertNotNil(cache.entries[key])

        cache.close()
    }

    private func configure(_ cache: AgendaChecklistCache, _ fixture: Fixture, owner: String = "A") {
        cache.configure(owner: owner, read: fixture.read, save: fixture.save)
    }

    private func settle(_ cache: AgendaChecklistCache) async throws {
        // Let newly queued main-actor flights start before checking completion.
        try await Task.sleep(for: .milliseconds(5))
        try await eventually { cache.entries.values.allSatisfy { !$0.isLoading } }
    }

    private func eventually(_ condition: () -> Bool) async throws {
        for _ in 0..<200 {
            if condition() { return }
            try await Task.sleep(for: .milliseconds(5))
        }
        XCTFail("Operation did not settle")
    }

    @MainActor private final class Fixture {
        var reads: [Int] = []
        var saves = 0
        var holdRead = false
        var holdSave = false
        var failure: Error?
        var firstTitle = "Step 1"
        var firstComplete = false
        var readContinuations: [(CheckedContinuation<TaskStepPage, Error>, TaskStepPage)] = []
        var saveContinuation: CheckedContinuation<TaskStep, Error>?

        func read(_ key: AgendaChecklistCache.Key, limit: Int) async throws -> TaskStepPage {
            reads.append(limit)
            if let failure { throw failure }
            let page = TaskStepPage(
                items: (1...limit).map {
                    TaskStep(id: $0, taskId: key.taskID, title: $0 == 1 ? firstTitle : "Step \($0)",
                             isComplete: $0 == 1 && firstComplete, position: $0)
                }, nextCursor: "next", collectionVersion: "one", totalCount: 100,
                isAnchoredWindow: false, stepCounts: .init(completedCount: firstComplete ? 1 : 0))
            if holdRead { return try await withCheckedThrowingContinuation { readContinuations.append(($0, page)) } }
            return page
        }

        func releaseReads() {
            let held = readContinuations
            readContinuations = []
            held.forEach { $0.0.resume(returning: $0.1) }
        }

        func failHeldRead(_ error: Error) {
            let held = readContinuations
            readContinuations = []
            held.forEach { $0.0.resume(throwing: error) }
        }

        func save(_ key: AgendaChecklistCache.Key, step: TaskStep) async throws -> TaskStep {
            saves += 1
            if holdSave { return try await withCheckedThrowingContinuation { saveContinuation = $0 } }
            return step
        }
    }
}
