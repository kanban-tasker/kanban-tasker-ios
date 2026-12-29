import XCTest
@testable import KanbanTasker

@MainActor
final class TaskStepCatalogViewportTests: XCTestCase {
    func testInitialPresentationDoesNotFlashEmptyBeforeReadStarts() async throws {
        let fixture = StepCatalogFixture(), viewport = TaskStepCatalogViewport()
        fixture.rows = Array(fixture.rows.prefix(2))
        XCTAssertTrue(viewport.isAwaitingInitialPage)
        let gate = StepReadGate()
        fixture.gate = gate
        let loading = Task { await viewport.load(context: "A", read: fixture.read) }
        do { try await gate.entered() }
        catch { await gate.release(); await loading.value; throw error }
        XCTAssertTrue(viewport.isAwaitingInitialPage)
        await gate.release()
        await loading.value
        XCTAssertFalse(viewport.isAwaitingInitialPage)
        XCTAssertEqual(viewport.items.count, 2)
        XCTAssertEqual(viewport.window?.hasMore, false)
        XCTAssertEqual(viewport.window?.hasEarlier, false)
    }

    func testInitialFailureOffersRecoveryInsteadOfIndefiniteLoading() async {
        let fixture = StepCatalogFixture(), viewport = TaskStepCatalogViewport()
        fixture.error = URLError(.notConnectedToInternet)
        await viewport.load(context: "A", read: fixture.read)
        XCTAssertFalse(viewport.isAwaitingInitialPage)
        XCTAssertNotNil(viewport.errorMessage)
        fixture.error = nil
        fixture.rows = []
        await viewport.refresh()
        XCTAssertFalse(viewport.isAwaitingInitialPage)
        XCTAssertEqual(viewport.totalCount, 0)
        XCTAssertNil(viewport.errorMessage)
    }

    func testVisibleEdgeLoadsNextBoundedPageWithoutDrainingChecklist() async {
        let fixture = StepCatalogFixture(), viewport = TaskStepCatalogViewport()
        await viewport.load(context: "A", read: fixture.read)
        viewport.setVisible(40, visible: true)
        await viewport.continueVisible()
        XCTAssertEqual(viewport.items.count, 100)
        XCTAssertEqual(fixture.requests.count, 2)
        XCTAssertEqual(viewport.totalCount, 1000)
        await viewport.continueVisible()
        XCTAssertEqual(fixture.requests.count, 2)
    }

    func testFreshRenameAfterRevertedDraftUsesNewlyDisplayedTitle() async throws {
        let fixture = StepCatalogFixture(), viewport = TaskStepCatalogViewport()
        await viewport.load(context: "A", read: fixture.read)
        let first = try XCTUnwrap(viewport.items.first)
        var edit = first
        edit.title = "Temporary typing"
        viewport.edit(edit)
        viewport.edit(first)
        XCTAssertTrue(viewport.dirtySteps.isEmpty)
        fixture.rows[0].title = "Renamed remotely"
        fixture.revision = "two"
        await viewport.refresh()
        var next = try XCTUnwrap(viewport.items.first)
        XCTAssertEqual(next.title, "Renamed remotely")
        next.title = "Fresh edit"
        viewport.edit(next)
        XCTAssertEqual(viewport.originalTitle(for: next.id), "Renamed remotely")
    }

    func testCompletionReceiptPreservesTitleDraftAndOriginalRenamePrecondition() async throws {
        let fixture = StepCatalogFixture(), viewport = TaskStepCatalogViewport()
        await viewport.load(context: "A", read: fixture.read)
        var draft = try XCTUnwrap(viewport.items.first)
        let original = draft.title
        draft.title = "My unsaved title"
        viewport.edit(draft)
        var receipt = draft
        receipt.title = "Renamed elsewhere"
        receipt.isComplete = true
        receipt.completedAt = Date()
        viewport.acknowledgeFieldMutation(receipt)
        XCTAssertEqual(viewport.items.first?.title, draft.title)
        XCTAssertEqual(viewport.items.first?.isComplete, true)
        XCTAssertEqual(viewport.originalTitle(for: draft.id), original)
        fixture.rows[0] = receipt
        await viewport.refresh()
        XCTAssertEqual(viewport.originalTitle(for: draft.id), original)
        XCTAssertEqual(viewport.items.first?.title, draft.title)
    }

    func testOnlyOwnConfirmedRenameAdvancesBaselineForNewerTypedDraft() async throws {
        let fixture = StepCatalogFixture(), viewport = TaskStepCatalogViewport()
        await viewport.load(context: "A", read: fixture.read)
        var submitted = try XCTUnwrap(viewport.items.first)
        submitted.title = "Submitted"
        viewport.edit(submitted)
        var newer = submitted
        newer.title = "Still typing"
        viewport.edit(newer)
        viewport.acknowledgeFieldMutation(submitted, renamedTitle: submitted.title)
        XCTAssertEqual(viewport.items.first?.title, "Still typing")
        XCTAssertEqual(viewport.originalTitle(for: submitted.id), "Submitted")
        fixture.error = URLError(.notConnectedToInternet)
        await viewport.refresh()
        XCTAssertEqual(viewport.items.first?.title, "Still typing")
        XCTAssertEqual(viewport.originalTitle(for: submitted.id), "Submitted")
    }

    func testConflictRequiresExplicitChoiceBeforeAdvancingTitleBaseline() async throws {
        let fixture = StepCatalogFixture(), viewport = TaskStepCatalogViewport()
        await viewport.load(context: "A", read: fixture.read)
        var draft = try XCTUnwrap(viewport.items.first)
        let original = draft.title
        draft.title = "My draft"
        viewport.edit(draft)
        var current = draft
        current.title = "Someone else's title"
        viewport.recordTitleConflict(current)
        XCTAssertEqual(viewport.originalTitle(for: draft.id), original)
        XCTAssertEqual(viewport.items.first?.title, "My draft")
        XCTAssertEqual(viewport.conflictingTitles[draft.id], current.title)
        viewport.resolveTitleConflict(draft.id, keepDraft: true)
        XCTAssertEqual(viewport.originalTitle(for: draft.id), current.title)
        XCTAssertEqual(viewport.items.first?.title, "My draft")
        XCTAssertNil(viewport.errorMessage)

        current.title = "Changed again"
        viewport.recordTitleConflict(current)
        viewport.resolveTitleConflict(draft.id, keepDraft: false)
        XCTAssertEqual(viewport.items.first?.title, "Changed again")
        XCTAssertTrue(viewport.dirtySteps.isEmpty)
    }

    func testSparseChangedRevisionResumesAndPreservesRawChecklistDraft() async throws {
        let fixture = StepCatalogFixture(), owner = TaskStepCatalogViewport()
        await owner.load(context: "A", read: fixture.read)
        for _ in 0..<5 { await owner.next() }
        let old = owner.window!, ids = owner.items.map(\.id)
        var edited = try XCTUnwrap(owner.items.last); edited.title = "  Unsubmitted raw checklist title  "
        owner.edit(edited); owner.setVisible(edited.id, visible: true)
        fixture.revision = "two"; fixture.pageLength = 20
        for _ in 0..<2 {
            let before = fixture.requests.count
            await owner.refresh()
            XCTAssertEqual(fixture.requests.count - before, 6)
            XCTAssertTrue(owner.window === old); XCTAssertEqual(owner.items.map(\.id), ids)
            XCTAssertEqual(owner.dirtySteps, [edited]); XCTAssertEqual(owner.totalCount, 1000)
            XCTAssertEqual(owner.errorMessage, PagedRefillPolicy.continuationMessage)
        }
        await owner.refresh()
        XCTAssertEqual(owner.items.map(\.id), ids); XCTAssertEqual(owner.dirtySteps, [edited])
        XCTAssertEqual(owner.window?.restorationID, edited.id); XCTAssertNil(owner.errorMessage)
        owner.close()
    }
    func testThousandStepsTraverseBothDirectionsWithCompleteCountsAndThreeHundredRetention() async {
        let fixture = StepCatalogFixture(), owner = TaskStepCatalogViewport()
        await owner.load(context: "A", read: fixture.read)
        var seen = Set(owner.items.map(\.id))
        for _ in 0..<24 where owner.window?.hasMore == true {
            await owner.next(); seen.formUnion(owner.items.map(\.id)); XCTAssertLessThanOrEqual(owner.items.count, 300)
        }
        XCTAssertEqual(seen.count, 1000); XCTAssertEqual(owner.items.last?.id, 1000)
        for _ in 0..<24 where owner.window?.hasEarlier == true {
            await owner.previous(); XCTAssertLessThanOrEqual(owner.items.count, 300)
        }
        XCTAssertEqual(owner.items.first?.id, 1); XCTAssertEqual(owner.totalCount, 1000); XCTAssertEqual(owner.completedCount, 500)
        XCTAssertTrue(fixture.requests.contains { $0.beforeID != nil }); XCTAssertTrue(fixture.requests.allSatisfy { $0.pageSize <= 50 })
    }

    func testServerPositionThenRealIDOrderIsNotResortedByTitleOrCompletion() async {
        let fixture = StepCatalogFixture(), owner = TaskStepCatalogViewport()
        fixture.rows = [step(42, title: "Z", position: -2), step(99, title: "A", position: -2), step(2, title: "B", position: 3)]
        await owner.load(context: "A", read: fixture.read)
        XCTAssertEqual(owner.items.map(\.id), [42, 99, 2]); XCTAssertEqual(owner.totalCount, 3)
    }

    func testHeldNextSamplesLatestVisibleAndDirtyDraftPinsWithoutEviction() async throws {
        let fixture = StepCatalogFixture(), owner = TaskStepCatalogViewport()
        await owner.load(context: "A", read: fixture.read); for _ in 0..<5 { await owner.next() }
        let gate = StepReadGate(); fixture.gate = gate
        let held = Task { await owner.next() }; try await gate.entered()
        owner.setVisible(2, visible: true)
        var edited = try XCTUnwrap(owner.items.first); edited.title = "  Latest raw title  "; owner.edit(edited)
        await gate.release(); await held.value
        XCTAssertEqual(owner.items.first?.title, edited.title); XCTAssertEqual(owner.window?.visibleTaskID, 2)
        XCTAssertTrue(owner.window?.pinnedTaskIDs.contains(1) == true); XCTAssertLessThanOrEqual(owner.items.count, 300)
    }

    func testTallVisibleTailContinuesFromLastWhileFirstRemainsLogicalAnchor() async {
        let fixture = StepCatalogFixture(), owner = TaskStepCatalogViewport()
        await owner.load(context: "A", read: fixture.read)
        for id in 26...50 { owner.setVisible(id, visible: true) }
        await owner.continueVisible()
        XCTAssertEqual(owner.items.count, 100); XCTAssertEqual(owner.window?.visibleTaskID, 26)
    }

    func testLateOldContinuationDenialCannotRetireAcceptedSameContextReplacement() async throws {
        for status in [403, 404] {
            let fixture = StepCatalogFixture(), owner = TaskStepCatalogViewport()
            await owner.load(context: "A", read: fixture.read)
            let gate = StepReadGate(); fixture.gate = gate; fixture.heldError = APIError.requestFailed(status, "old")
            let held = Task { await owner.next() }; try await gate.entered()
            fixture.gate = nil; fixture.heldError = nil; await owner.refresh(); let fresh = owner.items
            await gate.release(); await held.value
            XCTAssertEqual(owner.items, fresh); XCTAssertEqual(owner.totalCount, 1000); XCTAssertEqual(owner.completedCount, 500)
            XCTAssertFalse(owner.hasLostAuthority)
        }
    }

    func testOldOwnerHeld403CannotRetireNewOwnerRowsOrCounts() async throws {
        let fixture = StepCatalogFixture(), owner = TaskStepCatalogViewport(), gate = StepReadGate()
        fixture.gate = gate; fixture.heldError = APIError.requestFailed(403, "old")
        let held = Task { await owner.load(context: "A", read: fixture.read) }; try await gate.entered()
        fixture.gate = nil; fixture.heldError = nil; fixture.rows = Array(fixture.rows.suffix(10))
        await owner.load(context: "B", read: fixture.read); await gate.release(); await held.value
        XCTAssertEqual(owner.items.count, 10); XCTAssertEqual(owner.totalCount, 10); XCTAssertEqual(owner.completedCount, 5)
        XCTAssertFalse(owner.hasLostAuthority)
    }

    func testTransientRetainsRawDraftButDeniedRetiresProtectedRowsAndFullCounts() async throws {
        let fixture = StepCatalogFixture(), owner = TaskStepCatalogViewport()
        await owner.load(context: "A", read: fixture.read)
        var edited = try XCTUnwrap(owner.items.first); edited.title = "  Raw  "; owner.edit(edited)
        fixture.error = APIError.requestFailed(503, "offline"); await owner.refresh()
        XCTAssertEqual(owner.items.first?.title, edited.title); XCTAssertEqual(owner.totalCount, 1000)
        fixture.error = APIError.requestFailed(403, "denied"); await owner.refresh()
        XCTAssertTrue(owner.items.isEmpty); XCTAssertNil(owner.totalCount); XCTAssertNil(owner.completedCount)
        XCTAssertEqual(owner.dirtySteps, [edited]); XCTAssertTrue(owner.hasLostAuthority)
        fixture.error = nil; await owner.refresh()
        XCTAssertEqual(owner.items.first?.title, edited.title); XCTAssertFalse(owner.hasLostAuthority)
    }

    func testContinuation429CannotBeBypassedByRefreshOrSameContextLoad() async {
        let fixture = StepCatalogFixture(), owner = TaskStepCatalogViewport()
        await owner.load(context: "A", read: fixture.read)
        fixture.error = APIError.requestFailed(429, "Cooldown"); await owner.next(); let reads = fixture.requests.count
        fixture.error = nil; await owner.refresh(); await owner.load(context: "A", read: fixture.read)
        XCTAssertEqual(fixture.requests.count, reads); XCTAssertNotNil(owner.retryAt)
    }

    func testChangedRevisionReadRebasesOnceAtRealRetainedAnchorAndCoherentCounts() async {
        let fixture = StepCatalogFixture(), owner = TaskStepCatalogViewport()
        await owner.load(context: "A", read: fixture.read); let reads = fixture.requests.count
        owner.setVisible(25, visible: true); fixture.revision = "two"; await owner.next()
        XCTAssertEqual(fixture.requests.count - reads, 2); XCTAssertEqual(fixture.requests.last?.anchorID, 1)
        XCTAssertEqual(owner.window?.collectionVersion, "two"); XCTAssertEqual(owner.completedCount, 500)
        XCTAssertEqual(owner.window?.visibleTaskID, 25)
    }

    func testMissingMiddleAnchorMakesBoundedAuthorityProofThenOneReadOnlyRecovery() async throws {
        let fixture = StepCatalogFixture(), owner = TaskStepCatalogViewport()
        await owner.load(context: "A", read: fixture.read); for _ in 0..<6 { await owner.next() }
        let anchor = try XCTUnwrap(owner.items.first?.id), reads = fixture.requests.count
        fixture.rows.removeAll { $0.id == anchor }; await owner.refresh()
        XCTAssertEqual(fixture.requests.count - reads, 3); XCTAssertEqual(fixture.requests[reads + 1].pageSize, 1)
        XCTAssertNil(fixture.requests.last?.anchorID); XCTAssertEqual(owner.totalCount, 999)
    }

    func testUnconfirmedMissingAnchorProofRetiresCountsButRetainsIndependentDraft() async throws {
        let fixture = StepCatalogFixture(), owner = TaskStepCatalogViewport()
        await owner.load(context: "A", read: fixture.read); for _ in 0..<6 { await owner.next() }
        var draft = try XCTUnwrap(owner.items.last); draft.title = "Draft"; owner.edit(draft)
        let anchor = try XCTUnwrap(owner.items.first?.id)
        fixture.rows.removeAll { $0.id == anchor }; fixture.proofError = APIError.requestFailed(503, "unconfirmed")
        await owner.refresh()
        XCTAssertTrue(owner.hasLostAuthority); XCTAssertNil(owner.totalCount); XCTAssertEqual(owner.dirtySteps, [draft])
    }

    func testAcknowledgedDeleteFencesHeldPageAndPreservesLatestOtherDraft() async throws {
        let fixture = StepCatalogFixture(), owner = TaskStepCatalogViewport()
        await owner.load(context: "A", read: fixture.read)
        let gate = StepReadGate(); fixture.gate = gate
        let held = Task { await owner.next() }; try await gate.entered()
        var latest = try XCTUnwrap(owner.items.last); latest.title = "New input"; owner.edit(latest)
        owner.acknowledgeDeletion(1); await gate.release(); await held.value
        XCTAssertFalse(owner.items.contains { $0.id == 1 }); XCTAssertEqual(owner.items.last?.title, latest.title)
        XCTAssertNil(owner.totalCount); XCTAssertEqual(owner.dirtySteps, [latest])
        let retained = owner.items; owner.acknowledgeDeletion(1); owner.acknowledgeDeletion(1000)
        XCTAssertEqual(owner.items, retained); XCTAssertNil(owner.completedCount)
    }

    func testSavedReceiptSurvivesReadFailureAndCannotEraseNewerRawDraft() async throws {
        let fixture = StepCatalogFixture(), owner = TaskStepCatalogViewport()
        await owner.load(context: "A", read: fixture.read)
        var submitted = try XCTUnwrap(owner.items.first); submitted.title = "Submitted"; owner.edit(submitted)
        var newer = submitted; newer.title = "Newest raw"; owner.edit(newer)
        owner.acknowledge(submitted, submitted: submitted); fixture.error = APIError.requestFailed(503, "read")
        await owner.refresh()
        XCTAssertEqual(owner.items.first?.title, newer.title); XCTAssertEqual(owner.dirtySteps, [newer]); XCTAssertNil(owner.totalCount)
        XCTAssertFalse(owner.isWriting)
    }

    func testAcknowledgedExistingUpdateDisplaysReceiptEvenWhenRefreshFails() async throws {
        let fixture = StepCatalogFixture(), owner = TaskStepCatalogViewport()
        await owner.load(context: "A", read: fixture.read)
        var submitted = try XCTUnwrap(owner.items.first); submitted.title = "Saved"; owner.edit(submitted)
        owner.acknowledge(submitted, submitted: submitted); fixture.error = APIError.requestFailed(503, "read")
        await owner.refresh(); XCTAssertEqual(owner.items.first?.title, "Saved"); XCTAssertTrue(owner.dirtySteps.isEmpty)
    }

    func testUnknownAppendLatchSurvivesCloseReplacementAndNoTitleBasedReplay() async {
        let fixture = StepCatalogFixture(), owner = TaskStepCatalogViewport()
        await owner.load(context: "A", read: fixture.read); owner.latchUnknownAppend(in: "A"); owner.close()
        await owner.load(context: "B", read: fixture.read); XCTAssertFalse(owner.canAppend)
        await owner.load(context: "A", read: fixture.read); XCTAssertFalse(owner.canAppend)
        XCTAssertNotNil(owner.appendUncertaintyMessage)
    }

    func testWriteAdmissionIsSingleFlightAndRequiresExplicitReadAfterError() async {
        let fixture = StepCatalogFixture(), owner = TaskStepCatalogViewport()
        await owner.load(context: "A", read: fixture.read)
        let first = owner.beginWrite(); XCTAssertNotNil(first); XCTAssertNil(owner.beginWrite())
        if let first { owner.finishWrite(first) }
        owner.reportWriteFailure(APIError.requestFailed(503, "unknown")); XCTAssertNil(owner.beginWrite())
        await owner.refresh(); XCTAssertNotNil(owner.beginWrite())
    }

    func testFreshPositionsAdoptMovedAndAffectedDirtyRowsWithoutReplacingRawFields() async throws {
        let fixture = StepCatalogFixture(), owner = TaskStepCatalogViewport()
        await owner.load(context: "A", read: fixture.read)
        var moved = try XCTUnwrap(owner.items.first { $0.id == 2 }); moved.title = "  Raw moved  "; owner.edit(moved)
        var affected = try XCTUnwrap(owner.items.first { $0.id == 3 }); affected.isComplete.toggle(); owner.edit(affected)
        var saved = moved; saved.position = 0; owner.acknowledge(saved, submitted: nil)
        fixture.rows.swapAt(0, 1)
        for index in fixture.rows.indices { fixture.rows[index].position = index }
        fixture.revision = "two"; await owner.refresh()
        XCTAssertEqual(owner.dirtySteps.first { $0.id == 2 }?.position, 0)
        XCTAssertEqual(owner.dirtySteps.first { $0.id == 3 }?.position, 2)
        XCTAssertEqual(owner.items.first?.title, moved.title)
        XCTAssertEqual(owner.items.first { $0.id == 3 }?.isComplete, affected.isComplete)
    }

    func testMiddlePredecessorRefreshAnchorPreservesLatestRealVisibleAndDirtyPins() async throws {
        let fixture = StepCatalogFixture(), owner = TaskStepCatalogViewport()
        await owner.load(context: "A", read: fixture.read); for _ in 0..<6 { await owner.next() }
        let first = try XCTUnwrap(owner.items.first?.id)
        var moved = try XCTUnwrap(owner.items.dropFirst().first); moved.title = "Raw move"; owner.edit(moved)
        let oldIndex = try XCTUnwrap(fixture.rows.firstIndex { $0.id == moved.id })
        fixture.rows.swapAt(oldIndex, oldIndex - 1)
        for index in fixture.rows.indices { fixture.rows[index].position = index }
        var receipt = moved; receipt.position = oldIndex - 1; owner.acknowledge(receipt, submitted: nil)
        fixture.revision = "two"
        let predecessor = try await fixture.read(BoardPageRequest(pageSize: 1, beforeID: first))
        let anchor = try XCTUnwrap(predecessor.items.last?.id)
        let gate = StepReadGate(); fixture.gate = gate
        let held = Task { await owner.refresh(anchorID: anchor) }; try await gate.entered()
        owner.setVisible(first + 10, visible: true)
        fixture.gate = nil; await gate.release(); await held.value
        XCTAssertNil(owner.errorMessage); XCTAssertEqual(fixture.requests.last?.anchorID, anchor)
        XCTAssertEqual(owner.window?.visibleTaskID, first + 10)
        XCTAssertEqual(owner.items.first?.id, moved.id); XCTAssertEqual(owner.items.first?.title, moved.title)
        XCTAssertLessThanOrEqual(owner.items.count, 300)
    }

    func testHeldExplicitRefreshAnchorCannotPublishIntoReplacementOwner() async throws {
        let fixture = StepCatalogFixture(), owner = TaskStepCatalogViewport()
        await owner.load(context: "A", read: fixture.read)
        let gate = StepReadGate(); fixture.gate = gate
        let held = Task { await owner.refresh(anchorID: 1) }; try await gate.entered()
        fixture.gate = nil; fixture.rows = Array(fixture.rows.suffix(10))
        await owner.load(context: "B", read: fixture.read)
        let accepted = owner.items; await gate.release(); await held.value
        XCTAssertEqual(owner.items, accepted); XCTAssertEqual(owner.totalCount, 10)
        XCTAssertFalse(owner.hasLostAuthority); XCTAssertNil(owner.errorMessage)
    }

    func testOriginalAppendPendingIntentSurvivesReplacementUntilExactKnownReceipt() async {
        let fixture = StepCatalogFixture(), owner = TaskStepCatalogViewport()
        await owner.load(context: "A", read: fixture.read)
        XCTAssertTrue(owner.beginAppendIntent(in: "A")); owner.close()
        await owner.load(context: "B", read: fixture.read)
        XCTAssertFalse(owner.canAppend); XCTAssertFalse(owner.beginAppendIntent(in: "B"))
        owner.finishAppendIntent(in: "A", unknown: false)
        XCTAssertTrue(owner.canAppend); XCTAssertTrue(owner.beginAppendIntent(in: "B"))
        owner.finishAppendIntent(in: "A", unknown: true)
        XCTAssertNil(owner.appendUncertaintyMessage)
        owner.finishAppendIntent(in: "B", unknown: true); XCTAssertNotNil(owner.appendUncertaintyMessage)
    }

    private func step(_ id: Int, title: String, position: Int) -> TaskStep {
        TaskStep(id: id, taskId: 42, title: title, isComplete: false, position: position, completedAt: nil)
    }
}

@MainActor private final class StepCatalogFixture {
    var rows = (1...1000).map { TaskStep(id: $0, taskId: 42, title: "Item \($0)", isComplete: $0 % 2 == 0, position: $0, completedAt: nil) }
    var requests: [BoardPageRequest] = []
    var revision = "one"
    var pageLength = 50
    var error: Error?, proofError: Error?, heldError: Error?
    var gate: StepReadGate?
    func read(_ page: BoardPageRequest) async throws -> TaskStepPage {
        requests.append(page)
        let snapshot = rows, version = revision, held = gate, heldFailure = heldError
        if let held { await held.wait(); if let heldFailure { throw heldFailure } }
        if let error { throw error }; if page.pageSize == 1, let proofError { throw proofError }
        var start = 0, end = snapshot.count
        if let cursor = page.cursor { start = Int(cursor) ?? 0 }
        else if let anchor = page.anchorID {
            guard let index = snapshot.firstIndex(where: { $0.id == anchor }) else { throw APIError.requestFailed(404, "Missing", rawBody: #"{"code":"paging_resource_not_found"}"#) }
            start = index
        } else if let before = page.beforeID {
            guard let index = snapshot.firstIndex(where: { $0.id == before }) else { throw APIError.requestFailed(404, "Missing", rawBody: #"{"code":"paging_resource_not_found"}"#) }
            end = index; start = max(0, end - page.pageSize)
        }
        end = min(end, start + min(page.pageSize, pageLength))
        return TaskStepPage(items: Array(snapshot[start..<end]), nextCursor: page.beforeID != nil ? (start > 0 ? String(start) : nil) : (end < snapshot.count ? String(end) : nil),
            collectionVersion: version, totalCount: page.cursor == nil ? snapshot.count : nil,
            isAnchoredWindow: page.anchorID != nil || page.beforeID != nil,
            stepCounts: page.cursor == nil ? TaskStepPageCounts(completedCount: snapshot.filter(\.isComplete).count) : nil)
    }
}

private actor StepReadGate {
    private var didEnter = false
    private var waiter: CheckedContinuation<Void, Never>?
    private enum Failure: Error { case readDidNotEnter }
    func wait() async { didEnter = true; await withCheckedContinuation { waiter = $0 } }
    func entered() async throws {
        let deadline = ContinuousClock.now.advanced(by: .seconds(2))
        while !didEnter {
            guard ContinuousClock.now < deadline else { throw Failure.readDidNotEnter }
            try await Task.sleep(for: .milliseconds(5))
        }
    }
    func release() { waiter?.resume(); waiter = nil }
}
