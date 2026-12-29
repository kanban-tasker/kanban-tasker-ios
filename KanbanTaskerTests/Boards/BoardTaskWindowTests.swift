import XCTest
@testable import KanbanTasker

@MainActor
final class BoardTaskWindowTests: XCTestCase {
    func testDragSourceSurvivesForwardAndReverseEvictionWithBoundedDestinationPages() async {
        var reads = 0
        let window = BoardTaskWindow { request in
            reads += 1
            let start = request.beforeID.map { max(1, $0 - request.pageSize) }
                ?? request.cursor.flatMap(Int.init) ?? request.anchorID ?? 1
            let end = min(450, request.beforeID.map { $0 - 1 } ?? (start + request.pageSize - 1))
            let rows = (start...end).map { id in
                var task = KanbanTask.blank(boardId: 3, columnName: "Open")
                task.id = id
                task.positionKey = Int64(id)
                return task
            }
            let more = request.beforeID == nil ? end < 450 : start > 1
            return BoardTaskPage(items: rows, nextCursor: more ? String(end + 1) : nil,
                collectionVersion: "v1", totalCount: 450, isAnchoredWindow: request.anchorID != nil)
        }
        defer { window.close() }
        await window.refresh()
        window.retainDragSource(taskID: 1)
        for _ in 0..<8 {
            window.visibleTaskID = window.items.last?.id
            let previousReads = reads
            await window.continueAtViewport()
            XCTAssertEqual(reads, previousReads + 1, "One bounded page per visibility event")
            XCTAssertLessThanOrEqual(window.items.count, 300)
            XCTAssertLessThanOrEqual(window.presentationItems.count, 301)
            XCTAssertEqual(window.presentationItems.first?.id, 1)
        }
        XCTAssertEqual(window.items.last?.id, 450)
        XCTAssertFalse(window.items.contains { $0.id == 1 })
        XCTAssertFalse(window.hasMore)
        XCTAssertTrue(window.hasEarlier, "A retained source is not a contiguous earlier page")
        // Continue the same gesture backwards; no source release/restart needed.
        for _ in 0..<3 {
            window.visibleTaskID = window.items.first?.id
            await window.continueAtViewport()
            XCTAssertLessThanOrEqual(window.items.count, 300)
            XCTAssertEqual(window.presentationItems.first?.id, 1)
        }
        XCTAssertEqual(window.items.first?.id, 1)
        XCTAssertFalse(window.hasEarlier)
        XCTAssertTrue(window.hasMore)
        XCTAssertEqual(Set(window.presentationItems.map(\.id)).count, window.presentationItems.count)
        window.releaseDragSource()
        XCTAssertNil(window.retainedDragTask)
        XCTAssertEqual(window.presentationItems.map(\.id), window.items.map(\.id))
    }

    func testAuthorizationDenialRemovesRetainedNativeDragSource() async {
        var denied = false
        let window = BoardTaskWindow { _ in
            if denied { throw APIError.requestFailed(403, "Forbidden") }
            var task = KanbanTask.blank(boardId: 3, columnName: "Open")
            task.id = 1
            return BoardTaskPage(items: [task], nextCursor: nil, collectionVersion: "v1",
                totalCount: 1, isAnchoredWindow: false)
        }
        await window.refresh()
        window.retainDragSource(taskID: 1)
        denied = true
        await window.refresh()
        XCTAssertNil(window.retainedDragTask)
        XCTAssertTrue(window.presentationItems.isEmpty)
        window.close()
    }

    func testCompleteAnchoredColumnRemainsDroppableAcrossRepeatedEmptying() async {
        var task = KanbanTask.blank(boardId: 3, columnName: "Open")
        task.id = 1
        let window = BoardTaskWindow { _ in
            BoardTaskPage(items: [task], nextCursor: nil, collectionVersion: "v1",
                totalCount: 1, isAnchoredWindow: true)
        }
        defer { window.close() }
        await window.refresh()
        XCTAssertFalse(window.hasEarlier, "All authoritative rows are already retained")
        for revision in 2...6 {
            let result = MoveTaskResult(task: task, affectedTasks: [],
                clientMoveId: "move-\(revision)", collectionVersion: "v\(revision)")
            window.applyCommittedMove(result, movedTask: task, containsTask: false, countDelta: -1)
            XCTAssertTrue(window.items.isEmpty)
            XCTAssertFalse(window.hasEarlier)
            XCTAssertFalse(window.hasMore)
            XCTAssertTrue(window.canWrite)
            XCTAssertEqual(BoardDragPreviewGeometry.slot(ids: [], sourceID: 1, frames: [:], y: 150,
                hasEarlier: window.hasEarlier, hasMore: window.hasMore, current: nil,
                placeholder: nil), .end)
            window.applyCommittedMove(result, movedTask: task, containsTask: true, countDelta: 1)
            XCTAssertEqual(window.items.map(\.id), [1])
            XCTAssertFalse(window.hasEarlier)
        }
    }

    func testPartialOrUnknownAnchoredColumnDoesNotInventCompleteBoundary() async {
        for total: Int? in [nil, 10] {
            var task = KanbanTask.blank(boardId: 3, columnName: "Open")
            task.id = 1
            let window = BoardTaskWindow { _ in
                BoardTaskPage(items: [task], nextCursor: nil, collectionVersion: "v1",
                    totalCount: total, isAnchoredWindow: true)
            }
            await window.refresh()
            XCTAssertTrue(window.hasEarlier)
            window.applyCommittedMove(MoveTaskResult(task: task, affectedTasks: [],
                clientMoveId: "move", collectionVersion: "v2"), movedTask: task,
                containsTask: false, countDelta: -1)
            XCTAssertTrue(window.hasEarlier)
            XCTAssertNil(BoardDragPreviewGeometry.slot(ids: [], sourceID: 1, frames: [:], y: 150,
                hasEarlier: window.hasEarlier, hasMore: window.hasMore, current: nil,
                placeholder: nil))
            window.close()
        }
    }

    func testMetadataRefreshSurvivesHeldIndependentContinuation() async throws {
        try await verifyQueuedMetadataRefresh(commitMoves: false)
    }

    func testMetadataRefreshSurvivesUnrelatedSuccessiveMovesDuringHeldContinuation() async throws {
        try await verifyQueuedMetadataRefresh(commitMoves: true)
    }

    private func verifyQueuedMetadataRefresh(commitMoves: Bool) async throws {
        let gate = HostedListsGate()
        var color = "#123456"
        var requests: [BoardPageRequest] = []
        let window = BoardTaskWindow { request in
            requests.append(request)
            let capturedColor = color
            if request.cursor != nil { await gate.hold() }
            var task = KanbanTask.blank(boardId: 3, columnName: "Open")
            task.id = request.cursor == nil ? 1 : 2
            task.positionKey = Int64(task.id)
            task.tags = "Exact"
            task.tagDisplay = [TagDisplay(workspaceId: 7, rawName: "Exact", tagId: 3, name: "Exact", colorHex: capturedColor)]
            return BoardTaskPage(items: [task], nextCursor: request.cursor == nil ? "next" : nil,
                collectionVersion: "v1", totalCount: 2, isAnchoredWindow: request.anchorID != nil)
        }
        await window.refresh()
        window.visibleTaskID = 1
        let continuation = Task { await window.loadNext() }
        defer { gate.release(); window.close() }
        try await gate.waitUntilEntered()
        color = "#abcdef"
        var refreshesStarted = 0
        let firstRefresh = Task { refreshesStarted += 1; await window.refresh() }
        let secondRefresh = Task { refreshesStarted += 1; await window.refresh() }
        let startDeadline = ContinuousClock.now.advanced(by: .seconds(3))
        while refreshesStarted < 2 {
            guard ContinuousClock.now < startDeadline else {
                XCTFail("Refresh callers did not enter")
                return
            }
            try await Task.sleep(for: .milliseconds(1))
        }
        XCTAssertEqual(requests.count, 2)

        if commitMoves {
            var unrelated = KanbanTask.blank(boardId: 3, columnName: "Elsewhere")
            unrelated.id = 99
            for _ in 0..<2 {
                window.applyCommitted(MoveTaskResult(task: unrelated, affectedTasks: [],
                    clientMoveId: UUID().uuidString, collectionVersion: "v1"))
            }
        }

        gate.release()
        await continuation.value
        await firstRefresh.value
        await secondRefresh.value
        let deadline = ContinuousClock.now.advanced(by: .seconds(3))
        while window.isLoading || requests.count < 3 {
            guard ContinuousClock.now < deadline else {
                XCTFail("Queued column refresh did not complete")
                return
            }
            try await Task.sleep(for: .milliseconds(1))
        }
        XCTAssertEqual(requests.count, 3)
        XCTAssertEqual(requests.last?.anchorID, 1)
        XCTAssertEqual(window.items.first?.tagDisplay?.first?.colorHex, "#abcdef")
        XCTAssertNil(window.errorMessage)
    }

    func testRefreshRehydratesInlineColorsAtTheVisibleBookmark() async {
        var color = "#123456"
        var requests: [BoardPageRequest] = []
        let window = BoardTaskWindow { request in
            requests.append(request)
            var task = KanbanTask.blank(boardId: 3, columnName: "Open")
            task.id = 1
            task.tags = "Exact"
            task.tagDisplay = [TagDisplay(workspaceId: 7, rawName: "Exact", tagId: 3, name: "Exact", colorHex: color)]
            return BoardTaskPage(items: [task], nextCursor: nil, collectionVersion: color,
                totalCount: 1, isAnchoredWindow: request.anchorID != nil)
        }

        await window.refresh()
        window.visibleTaskID = 1
        color = "#abcdef"
        await window.refresh()

        XCTAssertEqual(window.items.first?.tagDisplay?.first?.colorHex, color)
        XCTAssertEqual(requests.last?.anchorID, 1)
        XCTAssertEqual(window.items.map(\.id), [1])
    }

    func testCancelledContinuationPreservesRowsAndCanRetryWithoutAnError() async {
        let fixture = TaskWindowFixture()
        var cancelNext = false
        let window = BoardTaskWindow { request in
            if cancelNext { throw CancellationError() }
            return try await fixture.read(request)
        }
        await window.refresh()
        let rows = window.items
        let layout = window.layoutItems
        let total = window.totalCount
        cancelNext = true
        await window.loadNext()
        XCTAssertEqual(window.items, rows)
        XCTAssertEqual(window.layoutItems, layout)
        XCTAssertEqual(window.totalCount, total)
        XCTAssertNil(window.errorMessage)
        XCTAssertFalse(window.isLoading)
        XCTAssertTrue(window.hasMore)
        cancelNext = false
        await window.loadNext()
        XCTAssertGreaterThan(window.items.count, rows.count)
        XCTAssertNil(window.errorMessage)
    }

    func testParkedAcknowledgedPageResumesOnlyAtMatchingRevisionWithoutRead() async {
        let fixture = TaskWindowFixture()
        let window = BoardTaskWindow(readPage: fixture.read)
        await window.refresh()
        let version = window.collectionVersion
        let items = window.items
        let reads = fixture.requests.count
        XCTAssertTrue(window.park())
        XCTAssertFalse(window.canWrite)
        XCTAssertEqual(window.items, items)
        await window.continueAtViewport()
        XCTAssertEqual(fixture.requests.count, reads)
        await window.resume(reusingRevision: version)
        XCTAssertEqual(fixture.requests.count, reads)
        XCTAssertTrue(window.canWrite)
        XCTAssertTrue(window.park())
        await window.resume(reusingRevision: "a-new-board-revision")
        XCTAssertEqual(fixture.requests.count, reads + 1)
        window.close()
        XCTAssertTrue(window.items.isEmpty)
    }

    func testSuspendedColumnDropsDTOsButKeepsLogicalRowsAndBookmark() async {
        let fixture = TaskWindowFixture()
        let window = BoardTaskWindow(readPage: fixture.read)
        await window.refresh()
        window.visibleTaskID = 25
        let positions = window.layoutItems
        let reads = fixture.requests.count
        window.suspend()
        XCTAssertTrue(window.items.isEmpty)
        XCTAssertEqual(window.layoutItems, positions)
        XCTAssertFalse(window.canWrite)
        await window.continueAtViewport()
        XCTAssertEqual(fixture.requests.count, reads)
        await window.resume()
        XCTAssertEqual(fixture.requests.last?.anchorID, 25)
        XCTAssertTrue(window.items.contains { $0.id == 25 })
        XCTAssertTrue(window.canWrite)
    }

    func testLogicalSlotsPreserveEvictionButComposePendingMoveOverlays() {
        XCTAssertEqual(BoardTaskLayoutIdentity.displayedIDs(layoutIDs: [1, 2, 3, 4, 5],
            retainedIDs: [3, 4, 5], displayedIDs: [3, 7, 4]), [1, 2, 3, 7, 4])
        XCTAssertEqual(BoardTaskLayoutIdentity.displayedIDs(layoutIDs: [1, 2, 3],
            retainedIDs: [2, 3], displayedIDs: [2, 3, 9]), [1, 2, 3, 9])
        XCTAssertEqual(BoardTaskLayoutIdentity.displayedIDs(layoutIDs: [],
            retainedIDs: [], displayedIDs: [7, 8]), [7, 8])
        XCTAssertEqual(BoardTaskLayoutIdentity.displayedIDs(layoutIDs: [1, 2, 3, 4, 5],
            retainedIDs: [3, 4, 5], displayedIDs: [5, 3, 4]), [1, 2, 5, 3, 4])
        XCTAssertEqual(BoardTaskLayoutIdentity.displayedIDs(layoutIDs: [1, 2, 3, 4],
            retainedIDs: [3, 4], displayedIDs: [4, 7, 3]), [1, 2, 4, 7, 3])
    }

    func testLogicalSlotsSurviveDTOEvictionAndRehydrateAnEvictedVisibleIdentity() async {
        let fixture = TaskWindowFixture()
        let window = BoardTaskWindow(readPage: fixture.read)
        await window.refresh()
        while window.hasMore {
            window.visibleTaskID = window.items.last?.id
            await window.loadNext()
        }
        XCTAssertEqual(window.items.count, 300)
        XCTAssertEqual(window.layoutItems.map(\.id), Array(1...500))
        XCTAssertFalse(window.items.contains(where: { $0.id == 25 }))
        window.visibleTaskID = 25
        await window.continueAtViewport()
        XCTAssertEqual(fixture.requests.last?.anchorID, 25)
        XCTAssertTrue(window.items.contains(where: { $0.id == 25 }))
        XCTAssertEqual(window.layoutItems.map(\.id), Array(1...500))
        window.close()
        XCTAssertTrue(window.layoutItems.isEmpty)
    }

    func testRevisionReplacementDropsOldLogicalIdentities() async {
        var version = "v1"
        let window = BoardTaskWindow { _ in
            let rows = TaskWindowFixture.page(start: version == "v1" ? 0 : 400,
                end: version == "v1" ? 50 : 450, cursor: nil).items
            return BoardTaskPage(items: rows, nextCursor: nil, collectionVersion: version,
                totalCount: 50, isAnchoredWindow: false)
        }
        await window.refresh()
        version = "v2"
        await window.refresh()
        XCTAssertEqual(window.layoutItems.map(\.id), Array(401...450))
    }

    func testForwardBackwardAndForwardAgainStayBoundedAndReachEveryRow() async {
        let fixture = TaskWindowFixture()
        let window = BoardTaskWindow(readPage: fixture.read)
        await window.refresh()
        while window.hasMore && fixture.requests.count < 80 {
            window.visibleTaskID = window.items.last?.id
            await window.loadNext()
            XCTAssertLessThanOrEqual(window.items.count, 300)
            XCTAssertNil(window.errorMessage)
        }
        XCTAssertEqual(window.items.last?.id, 500)
        XCTAssertGreaterThan(window.items.first?.id ?? 0, 1)
        while window.hasEarlier && fixture.requests.count < 80 {
            window.visibleTaskID = window.items.first?.id
            await window.loadPrevious()
            XCTAssertLessThanOrEqual(window.items.count, 300)
            XCTAssertNil(window.errorMessage)
        }
        XCTAssertEqual(window.items.first?.id, 1)
        XCTAssertTrue(window.hasMore, "Discarded tail rows must remain reachable")
        while window.hasMore && fixture.requests.count < 80 {
            window.visibleTaskID = window.items.last?.id
            await window.loadNext()
            XCTAssertLessThanOrEqual(window.items.count, 300)
            XCTAssertNil(window.errorMessage)
        }
        XCTAssertEqual(window.items.last?.id, 500)
        XCTAssertLessThan(fixture.requests.count, 80, "Navigation must make bounded progress")
        XCTAssertTrue(fixture.requests.contains { $0.beforeID != nil })
        XCTAssertTrue(fixture.requests.contains { $0.cursor != nil && $0.anchorID != nil })
    }

    func testLatePageCannotPublishAfterCloseAndReadsAreSingleFlight() async {
        var continuation: CheckedContinuation<BoardTaskPage, Never>?
        var reads = 0
        let window = BoardTaskWindow { _ in
            reads += 1
            return await withCheckedContinuation { continuation = $0 }
        }
        let first = Task { await window.refresh() }
        while continuation == nil { await Task.yield() }
        let second = Task { await window.refresh() }
        await Task.yield()
        XCTAssertEqual(reads, 1)
        window.close()
        continuation?.resume(returning: TaskWindowFixture.page(start: 0, end: 50, cursor: nil))
        await first.value
        await second.value
        XCTAssertTrue(window.items.isEmpty)
        XCTAssertFalse(window.isLoading)
        XCTAssertNil(window.collectionVersion)
    }

    func testFailedReadKeepsUsableRowsAndBlocksWrites() async {
        var reads = 0
        let window = BoardTaskWindow { _ in
            reads += 1
            if reads > 1 { throw APIError.requestFailed(503, "Temporarily unavailable") }
            return TaskWindowFixture.page(start: 0, end: 50, cursor: nil)
        }
        await window.refresh()
        let retained = window.items
        await window.refresh()
        XCTAssertEqual(window.items, retained)
        XCTAssertNotNil(window.errorMessage)
        XCTAssertFalse(window.canWrite)
        XCTAssertEqual(reads, 2, "A failed read must not start an unbounded retry loop")
    }

    func testMovedVisibleAnchorRecoversOnceWithoutRetainingItsLogicalSlot() async {
        var requests: [BoardPageRequest] = []
        let window = BoardTaskWindow { request in
            requests.append(request)
            if requests.count == 1 {
                return TaskWindowFixture.page(start: 0, end: 1, cursor: nil)
            }
            if request.anchorID != nil {
                throw APIError.requestFailed(404, "Unavailable", rawBody:
                    "{\"code\":\"paging_resource_not_found\"}")
            }
            return BoardTaskPage(items: [], nextCursor: nil, collectionVersion: "v2",
                totalCount: 0, isAnchoredWindow: false)
        }
        await window.refresh()
        window.visibleTaskID = 1
        await window.refresh()
        XCTAssertEqual(requests.count, 3)
        XCTAssertEqual(requests[1].anchorID, 1)
        XCTAssertNil(requests[2].anchorID)
        XCTAssertNil(requests[2].cursor)
        XCTAssertNil(requests[2].beforeID)
        XCTAssertTrue(window.items.isEmpty)
        XCTAssertTrue(window.layoutItems.isEmpty)
        XCTAssertNil(window.visibleTaskID)
        XCTAssertEqual(window.totalCount, 0)
        XCTAssertNil(window.errorMessage)
        XCTAssertTrue(window.canWrite)
    }

    func testMissingAnchorRecoveryFailureKeepsCacheAndDoesNotLoop() async {
        var reads = 0
        let window = BoardTaskWindow { request in
            reads += 1
            if reads == 1 { return TaskWindowFixture.page(start: 0, end: 1, cursor: nil) }
            if request.anchorID != nil {
                throw APIError.requestFailed(404, "Unavailable", rawBody:
                    "{\"code\":\"paging_resource_not_found\"}")
            }
            throw APIError.requestFailed(503, "Temporarily unavailable")
        }
        await window.refresh()
        window.visibleTaskID = 1
        await window.refresh()
        XCTAssertEqual(reads, 3)
        XCTAssertEqual(window.items.map(\.id), [1])
        XCTAssertEqual(window.layoutItems.map(\.id), [1])
        XCTAssertNotNil(window.errorMessage)
        XCTAssertFalse(window.canWrite)
    }

    func testGenericMissingResourceAndDenialsDoNotTriggerAnchorFallback() async {
        for status in [401, 402, 403, 404, 429, 503] {
            var reads = 0
            let window = BoardTaskWindow { _ in
                reads += 1
                if reads == 1 { return TaskWindowFixture.page(start: 0, end: 1, cursor: nil) }
                throw APIError.requestFailed(status, "Unavailable")
            }
            await window.refresh()
            window.visibleTaskID = 1
            await window.refresh()
            XCTAssertEqual(reads, 2)
            XCTAssertNotNil(window.errorMessage)
            XCTAssertFalse(window.canWrite)
        }
    }

    func testClosedWindowCannotStartMissingAnchorFallback() async {
        var reads = 0
        var continuation: CheckedContinuation<BoardTaskPage, Error>?
        let window = BoardTaskWindow { _ in
            reads += 1
            if reads == 1 { return TaskWindowFixture.page(start: 0, end: 1, cursor: nil) }
            return try await withCheckedThrowingContinuation { continuation = $0 }
        }
        await window.refresh()
        window.visibleTaskID = 1
        let pending = Task { await window.refresh() }
        while continuation == nil { await Task.yield() }
        window.close()
        continuation?.resume(throwing: APIError.requestFailed(404, "Unavailable", rawBody:
            "{\"code\":\"paging_resource_not_found\"}"))
        await pending.value
        XCTAssertEqual(reads, 2)
        XCTAssertTrue(window.items.isEmpty)
        XCTAssertNil(window.errorMessage)
    }

    func testAuthoritativeEmptyHeaderFencesLateTaskPageAndKeepsRevisionForWrites() async {
        var continuation: CheckedContinuation<BoardTaskPage, Never>?
        let window = BoardTaskWindow { _ in
            await withCheckedContinuation { continuation = $0 }
        }
        let pending = Task { await window.refresh() }
        while continuation == nil { await Task.yield() }
        window.replaceWithEmptyColumn(collectionVersion: "empty-v2")
        continuation?.resume(returning: TaskWindowFixture.page(start: 0, end: 50, cursor: "more"))
        await pending.value
        XCTAssertTrue(window.items.isEmpty)
        XCTAssertTrue(window.layoutItems.isEmpty)
        XCTAssertEqual(window.collectionVersion, "empty-v2")
        XCTAssertEqual(window.totalCount, 0)
        XCTAssertNil(window.visibleTaskID)
        XCTAssertFalse(window.hasMore)
        XCTAssertFalse(window.isLoading)
        XCTAssertTrue(window.canWrite)
        window.close()
        window.replaceWithEmptyColumn(collectionVersion: "late-v3")
        XCTAssertNil(window.collectionVersion)
        XCTAssertFalse(window.canWrite)
    }

    func testDirectionChangeDoesNotEvictTheLatestVisibleRow() async {
        let fixture = TaskWindowFixture()
        let window = BoardTaskWindow(readPage: fixture.read)
        await window.refresh()
        for _ in 0..<5 {
            window.visibleTaskID = window.items.last?.id
            await window.loadNext()
        }
        XCTAssertEqual(window.items.count, 300)
        window.visibleTaskID = window.items.first?.id
        let retained = window.items.map(\.id)
        await window.loadNext()
        XCTAssertEqual(window.items.map(\.id), retained)
        XCTAssertTrue(window.hasMore)
    }

    func testAccessDenialClearsCachedRowsWithoutAnAutomaticRetry() async {
        for status in [401, 402, 403] {
            var reads = 0
            let window = BoardTaskWindow { _ in
                reads += 1
                if reads > 1 { throw APIError.requestFailed(status, "Access unavailable") }
                return TaskWindowFixture.page(start: 0, end: 50, cursor: "more")
            }
            await window.refresh()
            window.visibleTaskID = window.items.last?.id
            await window.loadNext()
            XCTAssertTrue(window.items.isEmpty)
            XCTAssertTrue(window.layoutItems.isEmpty)
            XCTAssertNil(window.collectionVersion)
            XCTAssertNil(window.visibleTaskID)
            XCTAssertFalse(window.hasMore)
            XCTAssertFalse(window.hasEarlier)
            XCTAssertFalse(window.canWrite)
            XCTAssertEqual(reads, 2)
            XCTAssertNotNil(window.errorMessage)
        }
    }

    func testCommittedRebalanceNeverRollsBackAndRequiresSuccessfulReadRecovery() async {
        var failRead = false
        let window = BoardTaskWindow { _ in
            if failRead { throw APIError.requestFailed(503, "Temporarily unavailable") }
            return TaskWindowFixture.page(start: 0, end: 50, cursor: nil)
        }
        await window.refresh()
        var moved = window.items[0]
        moved.positionKey = 12345
        window.applyCommitted(MoveTaskResult(task: moved, affectedTasks: [], clientMoveId: "saved",
            collectionVersion: "v2", requiresColumnRefresh: true))
        XCTAssertEqual(window.items[0].positionKey, 12345)
        XCTAssertFalse(window.canWrite)
        failRead = true
        await window.refresh()
        XCTAssertEqual(window.items[0].positionKey, 12345)
        XCTAssertFalse(window.canWrite)
        failRead = false
        await window.refresh()
        XCTAssertTrue(window.canWrite)
    }

    func testCommittedOrderDiscardsOldCursorAndContinuesFromRetainedTail() async {
        var requests: [BoardPageRequest] = []
        let window = BoardTaskWindow { request in
            requests.append(request)
            if requests.count == 1 {
                return TaskWindowFixture.page(start: 0, end: 50, cursor: "old-revision-cursor")
            }
            XCTAssertNil(request.cursor)
            XCTAssertEqual(request.anchorID, 50)
            let page = TaskWindowFixture.page(start: 49, end: 99, cursor: "new-revision-cursor", anchored: true)
            return BoardTaskPage(items: page.items, nextCursor: page.nextCursor,
                collectionVersion: "v2", totalCount: 500, isAnchoredWindow: true)
        }
        await window.refresh()
        window.visibleTaskID = 25
        let retained = window.items.map(\.id)
        window.applyCommitted(MoveTaskResult(task: window.items[0], affectedTasks: [],
            clientMoveId: "saved", collectionVersion: "v2", requiresColumnRefresh: false))
        XCTAssertEqual(window.items.map(\.id), retained)
        XCTAssertTrue(window.hasMore)
        XCTAssertTrue(window.canWrite)
        await window.loadNext()
        XCTAssertEqual(requests.count, 2, "A committed order should not force a stale-cursor recovery read")
        XCTAssertEqual(window.items.map(\.id), Array(1...99))
        XCTAssertEqual(window.visibleTaskID, 25)
        XCTAssertEqual(window.collectionVersion, "v2")
        XCTAssertNil(window.errorMessage)
        XCTAssertTrue(window.hasMore)
        XCTAssertLessThanOrEqual(window.items.count, 300)
    }

    func testReceiptPastAnUnseenTailCannotSkipRowsOnForwardContinuation() async {
        var requests: [BoardPageRequest] = []
        var version = "v1"
        let window = BoardTaskWindow { request in
            requests.append(request)
            let start = request.cursor.flatMap(Int.init) ?? request.anchorID ?? 1
            let end = min(500, start + request.pageSize - 1)
            var page = TaskWindowFixture.page(start: start - 1, end: end,
                cursor: end < 500 ? String(end + 1) : nil, anchored: request.anchorID != nil)
            page = BoardTaskPage(items: page.items, nextCursor: page.nextCursor,
                collectionVersion: version, totalCount: 502, isAnchoredWindow: page.isAnchoredWindow)
            return page
        }
        await window.refresh()
        window.visibleTaskID = 25
        version = "v2"
        var appended = KanbanTask.blank(boardId: 3, columnName: "Review")
        appended.id = 1001
        appended.positionKey = 1001
        window.applyCommittedMove(MoveTaskResult(task: appended, affectedTasks: [],
            clientMoveId: "first", collectionVersion: version), movedTask: appended,
            containsTask: true, countDelta: 1)
        appended.id = 1002
        appended.positionKey = 1002
        window.applyCommittedMove(MoveTaskResult(task: appended, affectedTasks: [],
            clientMoveId: "second", collectionVersion: version), movedTask: appended,
            containsTask: true, countDelta: 1)
        await window.loadNext()
        XCTAssertEqual(requests.count, 2)
        XCTAssertEqual(requests.last?.anchorID, 50, "Receipt-only cards cannot move the page seek past unseen rows")
        XCTAssertEqual(window.items.map(\.id), Array(1...99) + [1001, 1002])
        await window.loadNext()
        XCTAssertEqual(window.items.map(\.id), Array(1...149) + [1001, 1002])
        XCTAssertEqual(window.visibleTaskID, 25)
        XCTAssertNil(window.errorMessage)
    }

    func testCommittedOrderDoesNotInventContinuationForTerminalWindow() async {
        var reads = 0
        let window = BoardTaskWindow { _ in
            reads += 1
            return TaskWindowFixture.page(start: 0, end: 3, cursor: nil)
        }
        await window.refresh()
        window.applyCommitted(MoveTaskResult(task: window.items[0], affectedTasks: [],
            clientMoveId: "saved", collectionVersion: "v2", requiresColumnRefresh: false))
        await window.loadNext()
        XCTAssertFalse(window.hasMore)
        XCTAssertEqual(reads, 1)
        XCTAssertEqual(window.items.count, 3)
        XCTAssertTrue(window.canWrite)
    }
}

@MainActor
private final class TaskWindowFixture {
    var requests: [BoardPageRequest] = []
    private var issued: [String: (offset: Int, anchor: Int?)] = [:]

    func read(_ request: BoardPageRequest) async throws -> BoardTaskPage {
        requests.append(request)
        if let before = request.beforeID {
            let end = before - 1
            let start = max(0, end - request.pageSize)
            return Self.page(start: start, end: end, cursor: start > 0 ? "earlier" : nil, anchored: true)
        }
        var start = (request.anchorID ?? 1) - 1
        if let cursor = request.cursor {
            guard let position = issued[cursor], position.anchor == request.anchorID else {
                throw APIError.requestFailed(400, "Cursor filter binding changed")
            }
            start = position.offset
        }
        let end = min(500, start + request.pageSize)
        let cursor = end < 500 ? "next-\(requests.count)" : nil
        if let cursor { issued[cursor] = (end, request.anchorID) }
        return Self.page(start: start, end: end, cursor: cursor, anchored: request.anchorID != nil)
    }

    static func page(start: Int, end: Int, cursor: String?, anchored: Bool = false) -> BoardTaskPage {
        let rows = (start..<end).map { index in
            var task = KanbanTask.blank(boardId: 3, columnName: "Review")
            task.id = index + 1
            task.positionKey = Int64(index + 1)
            return task
        }
        return BoardTaskPage(items: rows, nextCursor: cursor, collectionVersion: "v1",
            totalCount: 500, isAnchoredWindow: anchored)
    }
}
