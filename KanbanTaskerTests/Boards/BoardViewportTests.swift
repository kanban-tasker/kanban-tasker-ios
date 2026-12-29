import XCTest
@testable import KanbanTasker

@MainActor
final class BoardViewportTests: XCTestCase {
    func testAcceptedPhoneDropKeepsBothWindowsAfterNativeDragEndsDuringEdgePrefetch() async throws {
        let fixture = BoardViewportFixture()
        fixture.columnCount = 32
        let viewport = fixture.makeViewport(continuous: true)
        let gate = HostedListsGate()
        defer { gate.release(); viewport.close() }

        await viewport.refresh()
        let source = try XCTUnwrap(viewport.taskWindows[1])
        source.retainDragSource(taskID: 101)
        viewport.phoneDragSourceColumnID = 1
        for column in 2...7 { await viewport.continueAtVisibleColumns([column]) }

        fixture.headerReadGate = gate
        let read = Task { await viewport.continueAtVisibleColumns([8, 9]) }
        try await gate.waitUntilEntered()
        await viewport.continueAtVisibleColumns([10])
        XCTAssertTrue(viewport.move(taskID: 101, to: 10, beforeID: 1002))
        XCTAssertEqual(viewport.items(in: 10).map(\.id), [1001, 101, 1002, 1003])
        XCTAssertTrue(fixture.moveRequests.isEmpty)

        source.releaseDragSource()
        viewport.phoneDragSourceColumnID = nil
        // Scroll back before the page finishes: neither endpoint is on screen.
        await viewport.continueAtVisibleColumns([6])
        gate.release()
        await read.value
        _ = await viewport.waitForPendingMoves()

        XCTAssertNil(viewport.errorMessage)
        XCTAssertEqual(fixture.moveRequests.map { $0.request.beforeTaskId }, [1002])
        XCTAssertEqual(viewport.items(in: 1).map(\.id), [102, 103])
        XCTAssertEqual(viewport.items(in: 10).map(\.id), [1001, 101, 1002, 1003])
        XCTAssertLessThanOrEqual(viewport.taskWindows.count, 9)
        XCTAssertLessThanOrEqual(viewport.columns.count, 15)

        for column in 7...22 { await viewport.continueAtVisibleColumns([column]) }
        XCTAssertNil(viewport.taskWindows[1])
        XCTAssertNil(viewport.taskWindows[10])
    }

    func testDepartingBoardFinishesDropBeforeReplacementReadsSavedOrder() async throws {
        let fixture = BoardViewportFixture()
        let departures = DepartingBoardMoves()
        let viewport = fixture.makeViewport(continuous: true) { leaving in
            departures.finish(leaving, boardID: 1) { XCTFail($0) }
        }
        let gate = HostedListsGate()
        defer { gate.release(); departures.invalidate() }
        await viewport.refresh()
        viewport.taskWindows[1]?.retainDragSource(taskID: 101)
        viewport.phoneDragSourceColumnID = 1
        fixture.headerReadGate = gate
        let read = Task { await viewport.nextColumns() }
        try await gate.waitUntilEntered()
        XCTAssertTrue(viewport.move(taskID: 101, to: 2, beforeID: 202))
        viewport.leavePresentation()
        viewport.leavePresentation()

        let replacement = fixture.makeViewport(continuous: true)
        defer { replacement.close() }
        let reopen = Task {
            await departures.wait(for: 1)
            await replacement.refresh()
        }
        await departures.wait(for: 2)
        await Task.yield()
        XCTAssertTrue(replacement.columns.isEmpty)
        XCTAssertTrue(fixture.moveRequests.isEmpty)

        gate.release()
        await read.value
        await reopen.value
        XCTAssertEqual(fixture.moveRequests.map { $0.request.beforeTaskId }, [202])
        XCTAssertEqual(replacement.items(in: 2).map(\.id), [201, 101, 202, 203])
        XCTAssertTrue(viewport.columns.isEmpty)
    }

    func testDepartingMoveIsDiscardedOnSignOutOrWorkspaceSwitch() async throws {
        for signOut in [false, true] {
            var configuration = AppConfiguration.current
            configuration.apiBaseURL = URL(string: "https://board-handoff.example.test")!
            let store = WorkspaceStore(configuration: configuration)
            store.authService = LocalDevAuthService(userName: "board-handoff@example.test")
            store.selectedWorkspaceId = 9
            let fixture = BoardViewportFixture()
            let viewport = fixture.makeViewport(continuous: true) { leaving in
                store.departingBoardMoves.finish(leaving, boardID: 1) { XCTFail($0) }
            }
            let gate = HostedListsGate()
            defer { gate.release(); viewport.close() }
            await viewport.refresh()
            viewport.taskWindows[1]?.retainDragSource(taskID: 101)
            viewport.phoneDragSourceColumnID = 1
            fixture.headerReadGate = gate
            let read = Task { await viewport.nextColumns() }
            try await gate.waitUntilEntered()
            XCTAssertTrue(viewport.move(taskID: 101, to: 2, beforeID: 202))
            viewport.leavePresentation()
            if signOut { await store.signOut() }
            else { store.selectedWorkspaceId = 10; store.selectedWorkspaceId = 9 }
            gate.release()
            await read.value
            _ = await viewport.waitForPendingMoves()
            XCTAssertTrue(fixture.moveRequests.isEmpty)
            XCTAssertTrue(viewport.columns.isEmpty)
        }
    }

    func testFailedDepartingSaveReportsErrorOnceWithoutRetrying() async {
        let fixture = BoardViewportFixture()
        fixture.moveFailure = APIError.requestFailed(503, "Unavailable")
        let departures = DepartingBoardMoves()
        var errors: [String] = []
        let viewport = fixture.makeViewport { leaving in
            departures.finish(leaving, boardID: 1) { errors.append($0) }
        }
        await viewport.refresh()
        XCTAssertTrue(viewport.move(taskID: 101, to: 2, beforeID: 202))
        viewport.leavePresentation()
        await departures.wait(for: 1)
        XCTAssertEqual(fixture.moveRequests.count, 1)
        XCTAssertEqual(errors.count, 1)
        XCTAssertTrue(viewport.columns.isEmpty)
    }

    func testDepartureReportsConflictOnceBeforeOrDuringRecoveryRead() async throws {
        for leaveDuringRead in [false, true] {
            let fixture = BoardViewportFixture()
            let departures = DepartingBoardMoves()
            var reports: [String] = []
            let viewport = fixture.makeViewport(continuous: true) { leaving in
                departures.finish(leaving, boardID: 1) { reports.append($0) }
            }
            let gate = HostedListsGate()
            defer { gate.release(); departures.invalidate() }
            await viewport.refresh()
            fixture.moveFailure = APIError.requestFailed(409, "Conflict")
            fixture.headerReadGate = gate
            XCTAssertTrue(viewport.move(taskID: 101, to: 2, beforeID: 202))
            if !leaveDuringRead { viewport.leavePresentation() }

            try await gate.waitUntilEntered()
            let notice = try XCTUnwrap(viewport.moveConflictNotice)
            XCTAssertFalse(viewport.isSaving)
            viewport.leavePresentation()
            gate.release()
            await departures.wait(for: 1)

            XCTAssertEqual(reports, [notice])
            XCTAssertEqual(fixture.headerRequests.count, 2)
            XCTAssertEqual(fixture.moveRequests.count, 1)
        }
    }

    func testConflictNoticeSurvivesReadRecoveryWithoutBlockingTheNextMove() async throws {
        let fixture = BoardViewportFixture()
        let viewport = fixture.makeViewport(continuous: true)
        defer { viewport.close() }
        await viewport.refresh()
        fixture.moveFailure = APIError.requestFailed(409, "Conflict")
        fixture.nextHeaderFailure = APIError.requestFailed(503, "Unavailable")
        XCTAssertTrue(viewport.move(taskID: 101, to: 2, beforeID: 202))
        _ = await viewport.waitForPendingMoves()
        let notice = try XCTUnwrap(viewport.moveConflictNotice)
        XCTAssertNotNil(viewport.errorMessage)

        await viewport.refresh()
        XCTAssertNil(viewport.errorMessage)
        XCTAssertEqual(viewport.moveConflictNotice, notice)
        XCTAssertEqual(viewport.items(in: 1).map(\.id), [101, 102, 103])
        XCTAssertEqual(fixture.moveRequests.count, 1)

        fixture.moveFailure = nil
        XCTAssertTrue(viewport.move(taskID: 101, to: 2, beforeID: 202))
        _ = await viewport.waitForPendingMoves()
        XCTAssertNil(viewport.moveConflictNotice)
        XCTAssertEqual(viewport.items(in: 2).map(\.id), [201, 101, 202, 203])
    }

    func testUnrelatedDropCannotRestoreFailedColumnUntilSuccessfulRead() async throws {
        for status in [401, 402, 403, 503] {
            let fixture = BoardViewportFixture()
            let viewport = fixture.makeViewport(continuous: true)
            let gate = HostedListsGate()
            defer { gate.release(); viewport.close() }
            await viewport.refresh()
            let unrelated = try XCTUnwrap(viewport.taskWindows[1])
            viewport.taskWindows[2]?.retainDragSource(taskID: 201)
            viewport.phoneDragSourceColumnID = 2
            fixture.taskReadGate = gate
            let read = Task { await unrelated.refresh() }
            try await gate.waitUntilEntered()
            XCTAssertTrue(viewport.move(taskID: 201, to: 3, beforeID: 302))
            fixture.taskFailure = APIError.requestFailed(status, "Unavailable")
            gate.release()
            await read.value
            _ = await viewport.waitForPendingMoves()
            XCTAssertEqual(fixture.moveRequests.count, 1)
            XCTAssertEqual(unrelated.items.isEmpty, status != 503)
            XCTAssertNotNil(unrelated.errorMessage)
            XCTAssertFalse(unrelated.canWrite)
            XCTAssertFalse(viewport.move(taskID: 201, to: 1, beforeID: nil))
            XCTAssertFalse(viewport.move(taskID: 101, to: 2, beforeID: nil))
            fixture.taskFailure = nil
            await unrelated.refresh()
            XCTAssertNil(unrelated.errorMessage)
            XCTAssertTrue(unrelated.canWrite)
            XCTAssertEqual(unrelated.items.map(\.id), [101, 102, 103])
        }
    }

    func testPhoneDropDuringUnrelatedTaskReadIsLocalFirstAndWritesOnce() async throws {
        let fixture = BoardViewportFixture()
        let viewport = fixture.makeViewport(continuous: true)
        let gate = HostedListsGate()
        defer { gate.release(); viewport.close() }
        await viewport.refresh()
        let source = try XCTUnwrap(viewport.taskWindows[2])
        source.retainDragSource(taskID: 201)
        viewport.phoneDragSourceColumnID = 2
        fixture.taskReadGate = gate
        let read = Task { await viewport.taskWindows[1]?.refresh() }
        try await gate.waitUntilEntered()

        XCTAssertFalse(viewport.move(taskID: 201, to: 1, beforeID: 101), "The destination itself is loading")
        XCTAssertTrue(viewport.move(taskID: 201, to: 3, beforeID: 302))
        viewport.phoneDragSourceColumnID = nil
        source.releaseDragSource()
        await Task.yield()
        XCTAssertEqual(viewport.items(in: 3).map(\.id), [301, 201, 302, 303])
        XCTAssertTrue(fixture.moveRequests.isEmpty)

        gate.release()
        await read.value
        _ = await viewport.waitForPendingMoves()
        XCTAssertEqual(fixture.moveRequests.map { $0.request.beforeTaskId }, [302])
        XCTAssertEqual(viewport.items(in: 3).map(\.id), [301, 201, 302, 303])
    }

    func testPhoneDropDuringHeaderPrefetchRechecksRevisionBeforeWriting() async throws {
        for changesRevision in [false, true] {
            let fixture = BoardViewportFixture()
            let viewport = fixture.makeViewport(continuous: true)
            let gate = HostedListsGate()
            defer { gate.release(); viewport.close() }
            await viewport.refresh()
            viewport.taskWindows[1]?.retainDragSource(taskID: 101)
            viewport.phoneDragSourceColumnID = 1
            fixture.headerReadGate = gate
            let read = Task { await viewport.nextColumns() }
            try await gate.waitUntilEntered()

            XCTAssertTrue(viewport.move(taskID: 101, to: 2, beforeID: 202))
            await Task.yield()
            XCTAssertTrue(fixture.moveRequests.isEmpty)
            if changesRevision { fixture.advanceRevision() }
            gate.release()
            await read.value
            _ = await viewport.waitForPendingMoves()
            XCTAssertEqual(fixture.moveRequests.count, changesRevision ? 0 : 1)
            XCTAssertEqual(viewport.errorMessage != nil, changesRevision)
        }
    }

    func testClosingBoardDiscardsPhoneDropWaitingForPrefetch() async throws {
        let fixture = BoardViewportFixture()
        let viewport = fixture.makeViewport(continuous: true)
        let gate = HostedListsGate()
        defer { gate.release(); viewport.close() }
        await viewport.refresh()
        viewport.taskWindows[1]?.retainDragSource(taskID: 101)
        viewport.phoneDragSourceColumnID = 1
        fixture.headerReadGate = gate
        let read = Task { await viewport.nextColumns() }
        try await gate.waitUntilEntered()
        XCTAssertTrue(viewport.move(taskID: 101, to: 2, beforeID: 202))
        await Task.yield()

        viewport.close()
        let stillOpen = await viewport.waitForPendingMoves()
        XCTAssertFalse(stillOpen)
        gate.release()
        await read.value
        XCTAssertTrue(fixture.moveRequests.isEmpty)
    }

    func testPhoneDragAcrossPagedColumnsKeepsSourceWithinBudgetAndCommitsOnce() async throws {
        let fixture = BoardViewportFixture()
        fixture.columnCount = 32
        let viewport = fixture.makeViewport(continuous: true)
        defer { viewport.close() }
        await viewport.refresh()
        let source = try XCTUnwrap(viewport.taskWindows[1])
        source.retainDragSource(taskID: 101)
        viewport.phoneDragSourceColumnID = 1
        for id in 2...25 {
            await viewport.continueAtVisibleColumns([id])
            XCTAssertTrue(viewport.taskWindows[1] === source)
            XCTAssertLessThanOrEqual(viewport.taskWindows.count, 9)
            XCTAssertLessThanOrEqual(viewport.columns.count, 15)
        }
        // Column 11 has real rows; use the neighbor contract after reversing.
        for id in stride(from: 24, through: 11, by: -1) {
            await viewport.continueAtVisibleColumns([id])
        }
        XCTAssertTrue(viewport.move(taskID: 101, to: 11, beforeID: 1102))
        _ = await viewport.waitForPendingMoves()
        XCTAssertEqual(fixture.moveRequests.map { $0.request.beforeTaskId }, [1102])
        XCTAssertEqual(viewport.items(in: 11).map(\.id), [1101, 101, 1102, 1103])
        viewport.phoneDragSourceColumnID = nil
        source.releaseDragSource()
        await viewport.continueAtVisibleColumns([14])
        XCTAssertNil(viewport.taskWindows[1])
    }

    func testDropContinuationWaitsForServerCommittedButUnacknowledgedMove() async throws {
        let fixture = BoardViewportFixture()
        fixture.taskPageSize = 1
        fixture.holdFirstMove = true
        let viewport = fixture.makeViewport()
        defer { viewport.close() }
        await viewport.refresh()
        let destination = try XCTUnwrap(viewport.taskWindows[2])
        destination.visibleTaskID = 201
        XCTAssertTrue(viewport.move(taskID: 101, to: 2, beforeID: nil))
        await fixture.waitForHeldMove()
        fixture.commitHeldMoveOnServer()
        let reads = fixture.taskReads
        let continuation = Task { await viewport.continueTasks(in: 2) }
        try await Task.sleep(for: .milliseconds(30))
        XCTAssertEqual(fixture.taskReads, reads, "No newer total may arrive before the move delta")
        fixture.releaseMove()
        await continuation.value
        XCTAssertGreaterThan(fixture.taskReads, reads)
        XCTAssertEqual(destination.totalCount, 4)
        XCTAssertEqual(viewport.count(in: 2), 4)
        XCTAssertEqual(fixture.moveRequests.count, 1)
        XCTAssertNil(destination.errorMessage)
    }

    func testDeferredPagingRechecksGestureCancellationAndOwner() async throws {
        for invalidation in 0..<3 {
            let fixture = BoardViewportFixture()
            fixture.taskPageSize = 2
            fixture.holdFirstMove = true
            let viewport = fixture.makeViewport()
            await viewport.refresh()
            viewport.taskWindows[2]?.visibleTaskID = 201
            XCTAssertTrue(viewport.move(taskID: 101, to: 2, beforeID: nil))
            await fixture.waitForHeldMove()
            let reads = fixture.taskReads
            var sameGesture = true
            let continuation = Task { await viewport.continueTasks(in: 2, while: { sameGesture }) }
            await Task.yield()
            if invalidation == 0 { sameGesture = false }
            if invalidation == 1 { continuation.cancel() }
            if invalidation == 2 { viewport.close() }
            fixture.releaseMove()
            await continuation.value
            XCTAssertEqual(fixture.taskReads, reads)
            viewport.close()
        }
    }

    func testActiveDragCanPageDestinationAndSourceWithoutReleasingSource() async throws {
        let fixture = BoardViewportFixture()
        fixture.taskPageSize = 1
        let viewport = fixture.makeViewport()
        defer { viewport.close() }
        await viewport.refresh()
        let source = try XCTUnwrap(viewport.taskWindows[1])
        let destination = try XCTUnwrap(viewport.taskWindows[2])
        source.retainDragSource(taskID: 101)
        source.visibleTaskID = 101
        destination.visibleTaskID = 201
        await viewport.continueTasks(in: 2)
        XCTAssertEqual(destination.items.map(\.id), [201, 202])
        XCTAssertEqual(source.retainedDragTask?.id, 101)
        destination.visibleTaskID = 202
        await viewport.continueTasks(in: 2)
        XCTAssertEqual(destination.items.map(\.id), [201, 202, 203])
        XCTAssertFalse(destination.hasMore, "Append becomes valid only at the proven end")
        await viewport.continueTasks(in: 1)
        XCTAssertEqual(source.items.map(\.id), [101, 102])
        XCTAssertEqual(source.retainedDragTask?.id, 101)
        XCTAssertTrue(viewport.move(taskID: 101, to: 2, beforeID: 203))
        _ = await viewport.waitForPendingMoves()
        XCTAssertEqual(fixture.moveRequests.first?.request.beforeTaskId, 203)
        XCTAssertNil(source.retainedDragTask, "Receipt must not resurrect the pinned source")
        XCTAssertFalse(viewport.items(in: 1).contains { $0.id == 101 })
    }

    func testMoveCannotOverlapAnAlreadyRunningColumnRead() async throws {
        let fixture = BoardViewportFixture()
        let viewport = fixture.makeViewport()
        defer { viewport.close() }
        await viewport.refresh()
        let gate = HostedListsGate()
        fixture.taskReadGate = gate
        let read = Task { await viewport.taskWindows[1]?.refresh() }
        try await gate.waitUntilEntered()
        XCTAssertFalse(viewport.move(taskID: 101, to: 2, beforeID: nil))
        XCTAssertTrue(fixture.moveRequests.isEmpty)
        gate.release()
        await read.value
        XCTAssertTrue(viewport.move(taskID: 101, to: 2, beforeID: nil))
        _ = await viewport.waitForPendingMoves()
    }

    func testExplicitRefreshAfterFailedMoveReconcilesReadsWithoutRetryingWrite() async {
        let fixture = BoardViewportFixture()
        fixture.holdFirstMove = true
        let viewport = fixture.makeViewport()
        await viewport.refresh()
        XCTAssertTrue(viewport.move(taskID: 101, to: 2, beforeID: nil))
        await fixture.waitForHeldMove()
        let reads = fixture.headerRequests.count
        let refresh = Task { await viewport.refresh() }
        await Task.yield()
        fixture.failHeldMove(APIError.requestFailed(503, "Unavailable"))
        await refresh.value
        XCTAssertEqual(fixture.headerRequests.count, reads + 1)
        XCTAssertEqual(fixture.moveRequests.count, 1)
        XCTAssertEqual(viewport.items(in: 1).map(\.id), [101, 102, 103])
        XCTAssertNil(viewport.errorMessage)
        viewport.close()
    }

    func testOverlappingDismissalsReadOnceAfterOlderPageWithoutReplayingPickerSave() async throws {
        let fixture = BoardViewportFixture()
        let board = fixture.makeViewport(continuous: true)
        let picker = fixture.makeViewport(continuous: true)
        let gate = HostedListsGate()
        defer { gate.release(); board.close(); picker.close() }
        await board.refresh()
        await picker.refresh()

        fixture.headerResponseGate = gate
        let prefetch = Task { await board.nextColumns() }
        try await gate.waitUntilEntered()
        XCTAssertTrue(picker.move(taskID: 101, to: 2, beforeID: nil))
        _ = await picker.waitForPendingMoves()

        let reads = fixture.headerRequests.count
        let started = expectation(description: "Both requests queued before the older response")
        started.expectedFulfillmentCount = 2
        let dismissals = (0..<2).map { _ in
            Task {
                started.fulfill()
                await board.refresh()
            }
        }
        await fulfillment(of: [started], timeout: 5)
        XCTAssertEqual(fixture.headerRequests.count, reads)
        gate.release()
        await prefetch.value
        for dismissal in dismissals { await dismissal.value }

        XCTAssertEqual(fixture.headerRequests.count, reads + 1)
        XCTAssertEqual(fixture.moveRequests.count, 1)
        XCTAssertFalse(board.items(in: 1).contains { $0.id == 101 })
        XCTAssertTrue(board.items(in: 2).contains { $0.id == 101 })
    }

    func testNewRefreshDuringAnOlderFullRefreshGetsAFreshResponse() async throws {
        let fixture = BoardViewportFixture()
        let board = fixture.makeViewport(continuous: true)
        let gate = HostedListsGate()
        defer { gate.release(); board.close() }
        fixture.headerResponseGate = gate
        let older = Task { await board.refresh() }
        try await gate.waitUntilEntered()
        fixture.clearColumn(1)
        fixture.advanceRevision()

        let started = expectation(description: "Mutation dismissal requested a newer read")
        let newer = Task {
            started.fulfill()
            await board.refresh()
        }
        await fulfillment(of: [started], timeout: 5)
        gate.release()
        await older.value
        await newer.value

        XCTAssertEqual(fixture.headerRequests.count, 2)
        XCTAssertEqual(board.count(in: 1), 0)
        XCTAssertTrue(fixture.moveRequests.isEmpty)
    }

    func testMovePickerDismissalReadsLatestPlacementAfterDelayedDragAcknowledgement() async {
        let fixture = BoardViewportFixture()
        fixture.columnCount = 5
        fixture.holdFirstMove = true
        let board = fixture.makeViewport(continuous: true)
        let picker = fixture.makeViewport(continuous: true)
        defer { board.close(); picker.close() }

        await board.refresh()
        XCTAssertTrue(board.move(taskID: 101, to: 2, beforeID: nil))
        await fixture.waitForHeldMove()
        fixture.commitHeldMoveOnServer()

        // The picker has an independent, current server revision.
        await picker.refresh()
        XCTAssertTrue(picker.move(taskID: 101, to: 3, beforeID: nil))
        _ = await picker.waitForPendingMoves()
        XCTAssertTrue(board.isSaving)
        XCTAssertTrue(picker.items(in: 3).contains { $0.id == 101 })

        let reads = fixture.headerRequests.count
        let started = expectation(description: "Picker dismissal began while the drag response was held")
        let dismissal = Task {
            started.fulfill()
            await board.refresh()
        }
        await fulfillment(of: [started], timeout: 5)
        XCTAssertEqual(fixture.headerRequests.count, reads)
        fixture.releaseMove()
        await dismissal.value

        XCTAssertEqual(fixture.headerRequests.count, reads + 1)
        XCTAssertEqual(fixture.moveRequests.count, 2)
        XCTAssertFalse(board.items(in: 2).contains { $0.id == 101 })
        XCTAssertTrue(board.items(in: 3).contains { $0.id == 101 })
    }

    func testExplicitRefreshWaitsForMoveAcknowledgementWithoutReplayingMove() async {
        let fixture = BoardViewportFixture()
        fixture.holdFirstMove = true
        let viewport = fixture.makeViewport()
        await viewport.refresh()
        XCTAssertTrue(viewport.move(taskID: 101, to: 2, beforeID: nil))
        await fixture.waitForHeldMove()
        let reads = fixture.headerRequests.count
        let refresh = Task { await viewport.refresh() }
        await Task.yield()
        XCTAssertEqual(fixture.headerRequests.count, reads)
        XCTAssertTrue(viewport.items(in: 2).contains { $0.id == 101 })
        fixture.releaseMove()
        await refresh.value
        XCTAssertEqual(fixture.headerRequests.count, reads + 1)
        XCTAssertEqual(fixture.moveRequests.count, 1)
        XCTAssertTrue(viewport.items(in: 2).contains { $0.id == 101 })
        XCTAssertFalse(viewport.isSaving)
        XCTAssertNil(viewport.errorMessage)
        viewport.close()
    }

    func testDeferredExplicitRefreshDoesNotReadAfterOwnerCloses() async {
        let fixture = BoardViewportFixture()
        fixture.holdFirstMove = true
        let viewport = fixture.makeViewport()
        await viewport.refresh()
        XCTAssertTrue(viewport.move(taskID: 101, to: 2, beforeID: nil))
        await fixture.waitForHeldMove()
        let reads = fixture.headerRequests.count
        let refresh = Task { await viewport.refresh() }
        await Task.yield()
        viewport.close()
        fixture.releaseMove()
        await refresh.value
        XCTAssertEqual(fixture.headerRequests.count, reads)
        XCTAssertTrue(viewport.columns.isEmpty)
        XCTAssertEqual(fixture.moveRequests.count, 1)
    }

    func testCancelledDeferredRefreshDoesNotReadOrCancelAcknowledgedMove() async {
        let fixture = BoardViewportFixture()
        fixture.holdFirstMove = true
        let viewport = fixture.makeViewport()
        await viewport.refresh()
        XCTAssertTrue(viewport.move(taskID: 101, to: 2, beforeID: nil))
        await fixture.waitForHeldMove()
        let reads = fixture.headerRequests.count
        let refresh = Task { await viewport.refresh() }
        await Task.yield()
        refresh.cancel()
        fixture.releaseMove()
        await refresh.value
        XCTAssertEqual(fixture.headerRequests.count, reads)
        XCTAssertTrue(viewport.items(in: 2).contains { $0.id == 101 })
        XCTAssertEqual(fixture.moveRequests.count, 1)
        viewport.close()
    }

    func testTagMetadataRefreshRetiresWarmColumnsWithoutCollectionRevisionChange() async {
        await assertWarmColorsRefresh(metadataInvalidation: true)
    }

    func testOrdinaryRefreshRetiresWarmColorsChangedByAnotherClient() async {
        await assertWarmColorsRefresh(metadataInvalidation: false)
    }

    private func assertWarmColorsRefresh(metadataInvalidation: Bool) async {
        let fixture = BoardViewportFixture()
        fixture.taskColor = "#123456"
        let viewport = fixture.makeViewport(continuous: true)
        await viewport.refresh()
        let original = viewport.taskWindows[1]
        XCTAssertEqual(viewport.items(in: 1).first?.tagDisplay?.first?.colorHex, "#123456")

        await viewport.continueAtVisibleColumns([3, 4, 5])
        XCTAssertNil(viewport.taskWindows[1])
        fixture.taskColor = "#abcdef"
        if metadataInvalidation {
            await viewport.refreshTagMetadata()
        } else {
            await viewport.refresh()
        }
        let reads = fixture.taskReads

        await viewport.continueAtVisibleColumns([2, 3, 4])

        XCTAssertTrue(viewport.taskWindows[1] === original)
        XCTAssertGreaterThan(fixture.taskReads, reads)
        XCTAssertEqual(viewport.taskWindows[1]?.collectionVersion, "v1")
        XCTAssertEqual(viewport.items(in: 1).first?.tagDisplay?.first?.colorHex, "#abcdef")
        XCTAssertLessThanOrEqual(viewport.retainedTaskWindowCount, 12)
        viewport.close()
    }

    func testCommittedRecoveryWaitsForHeldChildReplacementBeforeNextQueuedMove() async throws {
        let fixture = BoardViewportFixture()
        fixture.holdFirstMove = true
        fixture.rebalanceFirstMove = true
        let viewport = fixture.makeViewport()
        await viewport.refresh()
        XCTAssertTrue(viewport.move(taskID: 101, to: 2, beforeID: nil))
        XCTAssertTrue(viewport.move(taskID: 102, to: 3, beforeID: nil))
        await fixture.waitForHeldMove()
        let child = try XCTUnwrap(viewport.taskWindows[1])
        let oldGate = HostedListsGate(), replacementGate = HostedListsGate()
        defer { oldGate.release(); replacementGate.release(); viewport.close() }
        fixture.taskReadGate = oldGate
        let original = Task { await child.refresh() }
        try await oldGate.waitUntilEntered()
        let metadata = Task { await child.refresh() }
        await Task.yield()

        fixture.taskReadGate = replacementGate
        fixture.releaseMove()
        try await replacementGate.waitUntilEntered()
        XCTAssertTrue(viewport.isSaving)
        XCTAssertNil(viewport.errorMessage)
        XCTAssertEqual(fixture.moveRequests.count, 1)

        oldGate.release()
        replacementGate.release()
        await original.value
        await metadata.value
        await waitForDrain(viewport)
        XCTAssertEqual(fixture.moveRequests.count, 2)
        XCTAssertEqual(fixture.moveRequests.map { $0.request.collectionVersion }, ["v1", "v2"])
        XCTAssertNil(viewport.errorMessage)
        XCTAssertTrue(viewport.items(in: 3).contains { $0.id == 102 })
    }

    func testChecklistReceiptRevalidatesOrderingWithoutForegroundLoadingOrClearingRows() async throws {
        let fixture = BoardViewportFixture()
        let viewport = fixture.makeViewport(continuous: true)
        await viewport.refresh()
        let originalIDs = viewport.items(in: 1).map(\.id)
        let anchor = viewport.visibleColumnID
        fixture.advanceRevision()
        let gate = HostedListsGate()
        fixture.headerReadGate = gate
        let refresh = Task { await viewport.reconcileChecklistMutation() }
        try await gate.waitUntilEntered()
        XCTAssertTrue(viewport.isLoading)
        XCTAssertFalse(viewport.isForegroundLoading)
        XCTAssertEqual(viewport.items(in: 1).map(\.id), originalIDs)
        XCTAssertFalse(viewport.move(taskID: 101, to: 2, beforeID: nil))
        gate.release()
        await refresh.value
        XCTAssertEqual(viewport.visibleColumnID, anchor)
        XCTAssertTrue(viewport.move(taskID: 101, to: 2, beforeID: nil))
        await waitForDrain(viewport)
        XCTAssertEqual(fixture.moveRequests.first?.request.collectionVersion, "v2")
        XCTAssertNil(viewport.moveConflictNotice)
        XCTAssertNil(viewport.errorMessage)
    }

    func testClosedBoardDoesNotReadForChecklistReceipt() async {
        let fixture = BoardViewportFixture()
        let viewport = fixture.makeViewport()
        await viewport.refresh()
        let reads = fixture.headerRequests.count
        viewport.close()
        await viewport.reconcileChecklistMutation()
        XCTAssertEqual(fixture.headerRequests.count, reads)
    }

    func testChecklistReceiptReadFailurePreservesRowsAndDoesNotWriteStaleRevision() async {
        let fixture = BoardViewportFixture()
        let viewport = fixture.makeViewport()
        await viewport.refresh()
        fixture.advanceRevision()
        fixture.headerFailure = APIError.requestFailed(503, "Unavailable")
        await viewport.reconcileChecklistMutation()
        XCTAssertFalse(viewport.items(in: 1).isEmpty)
        XCTAssertNotNil(viewport.errorMessage)
        XCTAssertFalse(viewport.move(taskID: 101, to: 2, beforeID: nil))
        XCTAssertTrue(fixture.moveRequests.isEmpty)
    }

    func testMetadataInvalidationsCoalesceBehindHeldMove() async throws {
        let fixture = BoardViewportFixture()
        fixture.taskColor = "#123456"
        fixture.holdFirstMove = true
        let viewport = fixture.makeViewport()
        await viewport.refresh()
        XCTAssertTrue(viewport.move(taskID: 101, to: 2, beforeID: nil))
        await fixture.waitForHeldMove()
        let reads = fixture.headerRequests.count
        fixture.taskColor = "#abcdef"
        await viewport.refreshTagMetadata()
        await viewport.refreshTagMetadata()
        XCTAssertEqual(fixture.headerRequests.count, reads)

        fixture.releaseMove()
        let deadline = ContinuousClock.now.advanced(by: .seconds(3))
        while viewport.isSaving || viewport.isLoading || fixture.headerRequests.count == reads {
            guard ContinuousClock.now < deadline else {
                XCTFail("Queued metadata refresh did not complete")
                viewport.close()
                return
            }
            try await Task.sleep(for: .milliseconds(1))
        }
        XCTAssertEqual(fixture.headerRequests.count, reads + 1)
        XCTAssertEqual(viewport.items(in: 2).first(where: { $0.id == 101 })?.tagDisplay?.first?.colorHex, "#abcdef")
        XCTAssertNil(viewport.errorMessage)
        viewport.close()
    }

    func testCompactPrefetchLoadsNearbySectionsWithoutChangingVisibleAnchorOrBounds() async {
        let fixture = BoardViewportFixture()
        fixture.columnCount = 61
        let viewport = fixture.makeViewport(continuous: true)
        await viewport.refresh()
        while viewport.hasMore { await viewport.nextColumns() }
        await viewport.continueAtVisibleColumns([30], prefetchIDs: Set(1...61))
        XCTAssertEqual(viewport.visibleColumnID, 30)
        XCTAssertTrue(Set(28...32).isSubset(of: Set(viewport.taskWindows.keys)))
        XCTAssertLessThanOrEqual(viewport.taskWindows.count, 9)
        XCTAssertLessThanOrEqual(viewport.retainedTaskWindowCount, 12)
        XCTAssertNil(viewport.errorMessage)
        await viewport.continueAtVisibleColumns(Set(20...28), prefetchIDs: Set(1...61))
        XCTAssertEqual(Set(viewport.taskWindows.keys), Set(20...28), "Visible columns take priority over anticipation")
    }

    func testCompactPrefetchBandLoadsBeforeEntryAndRejectsDistantGeometry() {
        let bounds = CGRect(x: 0, y: 100, width: 400, height: 600)
        XCTAssertTrue(BoardCompactColumnPrefetch.isNear(CGRect(x: 0, y: 740, width: 400, height: 180), viewport: bounds))
        XCTAssertTrue(BoardCompactColumnPrefetch.isNear(CGRect(x: 0, y: -180, width: 400, height: 180), viewport: bounds))
        XCTAssertFalse(BoardCompactColumnPrefetch.isNear(CGRect(x: 0, y: 1_100, width: 400, height: 180), viewport: bounds))
        XCTAssertFalse(BoardCompactColumnPrefetch.isNear(.zero, viewport: .zero))
    }

    func testClosingDuringParallelPreparationStopsRemainingReads() async throws {
        let fixture = BoardViewportFixture()
        fixture.delayTaskReads = true
        let viewport = fixture.makeViewport(continuous: true)
        let loading = Task { await viewport.refresh() }
        for _ in 0..<50 {
            if fixture.activeTaskReads == 2 { break }
            try await Task.sleep(for: .milliseconds(1))
        }
        XCTAssertEqual(fixture.activeTaskReads, 2)
        viewport.close()
        await loading.value
        XCTAssertEqual(fixture.taskReads, 2, "Retired board must not start the next pair")
        XCTAssertTrue(viewport.taskWindows.isEmpty)
        XCTAssertTrue(viewport.layoutColumns.isEmpty)
        XCTAssertFalse(viewport.isLoading)
    }
    func testContinuousTaskPreparationOverlapsAtMostTwoReads() async {
        let fixture = BoardViewportFixture()
        fixture.delayTaskReads = true
        let viewport = fixture.makeViewport(continuous: true)
        await viewport.refresh()
        XCTAssertEqual(fixture.taskReads, 5)
        XCTAssertEqual(fixture.peakTaskReads, 2)
        XCTAssertEqual(viewport.taskWindows.count, 5)
        XCTAssertTrue(viewport.taskWindows.values.allSatisfy { $0.items.count == 3 && !$0.isLoading })
        viewport.close()
        XCTAssertTrue(viewport.taskWindows.isEmpty)
    }
    func testHorizontalVisibilityUsesStableSlotsAtBeginningMiddleAndEnd() {
        let slots = (1...61).map {
            BoardColumnLayoutIdentity(id: $0, position: $0, name: "Column \($0)", taskCount: 0)
        }
        XCTAssertEqual(BoardHorizontalColumnLayout.visibleIDs(in: slots, offset: 0, viewportWidth: 620), [1, 2])
        XCTAssertEqual(BoardHorizontalColumnLayout.visibleIDs(in: slots, offset: 2688, viewportWidth: 620), [9, 10])
        XCTAssertEqual(BoardHorizontalColumnLayout.visibleIDs(in: slots, offset: 19772, viewportWidth: 620), [60, 61])
        // Insets are normalized before this calculation; a wide iPad viewport
        // includes the partially visible leading column and the final slot.
        XCTAssertEqual(BoardHorizontalColumnLayout.visibleIDs(in: slots, offset: 19336, viewportWidth: 1056), [58, 59, 60, 61])
        XCTAssertTrue(BoardHorizontalColumnLayout.visibleIDs(in: slots, offset: 0, viewportWidth: 0).isEmpty)
        XCTAssertTrue(BoardHorizontalColumnLayout.visibleIDs(in: slots, offset: .nan, viewportWidth: 620).isEmpty)
    }

    func testContinuousShortSectionsPrefetchAtTrailingVisibleEdge() async {
        let fixture = BoardViewportFixture()
        fixture.columnCount = 61
        let viewport = fixture.makeViewport(continuous: true)
        await viewport.refresh()
        await viewport.continueAtVisibleColumns(Set(1...5))
        XCTAssertEqual(viewport.layoutColumns.count, 10)
        await viewport.continueAtVisibleColumns(Set(6...10))
        XCTAssertEqual(viewport.layoutColumns.count, 15)
        XCTAssertEqual(viewport.visibleColumnID, 6)
        XCTAssertTrue(Set(6...10).isSubset(of: Set(viewport.taskWindows.keys)))
        XCTAssertLessThanOrEqual(viewport.taskWindows.count, 9)
    }

    func testContinuousColumnsKeepLogicalSlotsAndBoundFullWindowsInBothDirections() async {
        let fixture = BoardViewportFixture()
        fixture.columnCount = 61
        let viewport = fixture.makeViewport(continuous: true)
        await viewport.refresh()
        for id in 1...61 {
            await viewport.continueAtColumn(id)
            XCTAssertTrue(viewport.layoutColumns.contains { $0.id == id })
            XCTAssertNotNil(viewport.taskWindows[id], "Visible column must be rehydrated")
            XCTAssertLessThanOrEqual(viewport.taskWindows.count, 5)
            XCTAssertLessThanOrEqual(viewport.columns.count, 15)
            XCTAssertNil(viewport.errorMessage)
        }
        XCTAssertEqual(viewport.layoutColumns.map(\.id), Array(1...61))
        XCTAssertFalse(viewport.hasMore)
        XCTAssertFalse(viewport.columns.contains { $0.id == 1 })
        for id in stride(from: 61, through: 1, by: -1) {
            await viewport.continueAtColumn(id)
            XCTAssertNotNil(viewport.taskWindows[id])
            XCTAssertLessThanOrEqual(viewport.taskWindows.count, 5)
            XCTAssertLessThanOrEqual(viewport.columns.count, 15)
        }
        XCTAssertEqual(viewport.layoutColumns.map(\.id), Array(1...61))
        XCTAssertEqual(viewport.items(in: 1).map(\.id), [101, 102, 103])
        XCTAssertTrue(fixture.headerRequests.allSatisfy { $0.pageSize == 5 })
    }

    func testContinuousCachedLeadingHeaderStillHydratesTrailingVisibleColumns() async {
        let fixture = BoardViewportFixture()
        fixture.columnCount = 61
        fixture.populateColumn(60)
        let viewport = fixture.makeViewport(continuous: true)
        await viewport.refresh()
        while viewport.hasMore { await viewport.nextColumns() }
        await viewport.continueAtColumn(56)
        XCTAssertTrue(viewport.columns.contains { $0.id == 57 })
        XCTAssertFalse(viewport.columns.contains { $0.id == 60 })
        let reads = fixture.headerRequests.count
        await viewport.continueAtVisibleColumns(Set(57...60))
        XCTAssertEqual(fixture.headerRequests.count, reads + 1)
        XCTAssertEqual(fixture.headerRequests.last?.anchorID, 60)
        XCTAssertNotNil(viewport.taskWindows[60])
        XCTAssertEqual(viewport.items(in: 60).count, 3)
        XCTAssertEqual(viewport.visibleColumnID, 57)
        XCTAssertLessThanOrEqual(viewport.columns.count, 15)
        XCTAssertLessThanOrEqual(viewport.taskWindows.count, 9)
    }

    func testWideViewportLoadsPartialEdgesAndBothNearbyColumns() async {
        let fixture = BoardViewportFixture()
        fixture.columnCount = 61
        let viewport = fixture.makeViewport(continuous: true)
        await viewport.refresh()
        while viewport.hasMore { await viewport.nextColumns() }
        for id in 19...26 { fixture.populateColumn(id) }
        let reads = fixture.headerRequests.count
        await viewport.continueAtVisibleColumns(Set(20...25))
        XCTAssertTrue(Set(19...26).isSubset(of: Set(viewport.taskWindows.keys)))
        XCTAssertEqual(viewport.items(in: 25).count, 3, "A sliver of the trailing column must load too")
        XCTAssertEqual(viewport.items(in: 26).count, 3, "Load before the next column enters view")
        XCTAssertLessThanOrEqual(fixture.headerRequests.count - reads, 2)
        XCTAssertLessThanOrEqual(viewport.taskWindows.count, 9)
        XCTAssertLessThanOrEqual(viewport.retainedTaskWindowCount, 12)
    }

    func testQuickReversalReusesWarmDataAndNearbyMotionMakesNoReads() async {
        let fixture = BoardViewportFixture()
        let viewport = fixture.makeViewport(continuous: true)
        await viewport.refresh()
        let original = viewport.taskWindows[1]
        await viewport.continueAtVisibleColumns([3, 4, 5])
        let reads = fixture.taskReads
        let headers = fixture.headerRequests.count
        for _ in 0..<5 {
            await viewport.continueAtVisibleColumns([2, 3, 4])
            await viewport.continueAtVisibleColumns([3, 4, 5])
        }
        XCTAssertEqual(fixture.taskReads, reads, "Quick reversal must not refetch acknowledged pages")
        XCTAssertEqual(fixture.headerRequests.count, headers)
        await viewport.continueAtVisibleColumns([2, 3, 4])
        XCTAssertTrue(viewport.taskWindows[1] === original)
        XCTAssertEqual(viewport.items(in: 1).count, 3)
        XCTAssertLessThanOrEqual(viewport.retainedTaskWindowCount, 12)
        viewport.close()
        XCTAssertEqual(viewport.retainedTaskWindowCount, 0)
    }

    func testExpiredWarmPageAndChangedRevisionCannotSkipAuthoritativeReads() async {
        let fixture = BoardViewportFixture()
        let viewport = fixture.makeViewport(continuous: true)
        await viewport.refresh()
        await viewport.continueAtVisibleColumns([3, 4, 5])
        fixture.date = fixture.date.addingTimeInterval(31)
        let reads = fixture.taskReads
        await viewport.continueAtVisibleColumns([2, 3, 4])
        XCTAssertEqual(fixture.taskReads, reads + 1)
        await viewport.continueAtVisibleColumns([3, 4, 5])
        fixture.clearColumn(1)
        fixture.advanceRevision()
        await viewport.refresh()
        await viewport.continueAtVisibleColumns([1, 2, 3])
        XCTAssertTrue(viewport.items(in: 1).isEmpty)
        XCTAssertEqual(viewport.taskWindows[1]?.collectionVersion, "v2")
        XCTAssertTrue(viewport.taskWindows[1]?.canWrite == true)
    }

    func testWideWindowAndReversalRetentionStayBoundedAcrossFullBoard() async {
        let fixture = BoardViewportFixture()
        fixture.columnCount = 61
        let viewport = fixture.makeViewport(continuous: true)
        await viewport.refresh()
        while viewport.hasMore { await viewport.nextColumns() }
        for id in 1...55 {
            await viewport.continueAtVisibleColumns(Set(id...(id + 6)))
            XCTAssertTrue(Set(id...(id + 6)).isSubset(of: Set(viewport.taskWindows.keys)))
            XCTAssertLessThanOrEqual(viewport.taskWindows.count, 9)
            XCTAssertLessThanOrEqual(viewport.retainedTaskWindowCount, 12)
            XCTAssertLessThanOrEqual(viewport.columns.count, 15)
            XCTAssertNil(viewport.errorMessage)
        }
        for id in stride(from: 55, through: 1, by: -1) {
            await viewport.continueAtVisibleColumns(Set(id...(id + 6)))
            XCTAssertTrue(Set(id...(id + 6)).isSubset(of: Set(viewport.taskWindows.keys)))
            XCTAssertLessThanOrEqual(viewport.retainedTaskWindowCount, 12)
            XCTAssertNil(viewport.errorMessage)
        }
    }

    func testNineVisibleColumnsTakePriorityOverOffscreenBuffer() async {
        let fixture = BoardViewportFixture()
        fixture.columnCount = 61
        let viewport = fixture.makeViewport(continuous: true)
        await viewport.refresh()
        while viewport.hasMore { await viewport.nextColumns() }
        await viewport.continueAtVisibleColumns(Set(20...28))
        XCTAssertEqual(Set(viewport.taskWindows.keys), Set(20...28))
        XCTAssertLessThanOrEqual(viewport.retainedTaskWindowCount, 12)
    }

    func testWidePrefetchStillRunsAtMostTwoTaskReads() async {
        let fixture = BoardViewportFixture()
        fixture.delayTaskReads = true
        let viewport = fixture.makeViewport(continuous: true)
        await viewport.refresh()
        while viewport.hasMore { await viewport.nextColumns() }
        await viewport.continueAtVisibleColumns(Set(3...9))
        XCTAssertEqual(viewport.taskWindows.count, 9)
        XCTAssertEqual(fixture.peakTaskReads, 2)
        XCTAssertTrue(viewport.taskWindows.values.allSatisfy { !$0.isLoading })
    }

    func testMissingHeaderMakesNoProgressAndCannotAutomaticallyLoop() async {
        let fixture = BoardViewportFixture()
        fixture.columnCount = 61
        let viewport = fixture.makeViewport(continuous: true)
        await viewport.refresh()
        while viewport.hasMore { await viewport.nextColumns() }
        fixture.omittedColumnID = 24
        await viewport.continueAtVisibleColumns(Set(20...25))
        XCTAssertNotNil(viewport.errorMessage)
        let reads = fixture.headerRequests.count
        for _ in 0..<10 { await viewport.continueAtVisibleColumns(Set(20...25)) }
        XCTAssertEqual(fixture.headerRequests.count, reads)
        XCTAssertTrue(viewport.layoutColumns.contains { $0.id == 24 })
        fixture.omittedColumnID = nil
        await viewport.refresh()
        await viewport.continueAtVisibleColumns(Set(20...25))
        XCTAssertNil(viewport.errorMessage)
        XCTAssertNotNil(viewport.taskWindows[24])
    }

    func testDeniedBoardDiscardsWarmPagesAsWellAsActiveData() async {
        let fixture = BoardViewportFixture()
        let viewport = fixture.makeViewport(continuous: true)
        await viewport.refresh()
        await viewport.continueAtVisibleColumns([3, 4, 5])
        XCTAssertGreaterThan(viewport.retainedTaskWindowCount, viewport.taskWindows.count)
        fixture.headerFailure = APIError.requestFailed(403, "Denied")
        await viewport.refresh()
        XCTAssertEqual(viewport.retainedTaskWindowCount, 0)
        XCTAssertTrue(viewport.layoutColumns.isEmpty)
    }

    func testContinuousRefreshKeepsPositionAndDoesNotRestartAtFirstColumn() async {
        let fixture = BoardViewportFixture()
        let viewport = fixture.makeViewport(continuous: true)
        await viewport.refresh()
        for id in 1...8 { await viewport.continueAtColumn(id) }
        let identities = viewport.layoutColumns.map(\.id)
        await viewport.refresh()
        XCTAssertEqual(viewport.visibleColumnID, 8)
        XCTAssertEqual(fixture.headerRequests.last?.anchorID, 8)
        XCTAssertEqual(viewport.layoutColumns.map(\.id), identities)
        XCTAssertEqual(viewport.items(in: 8).count, 3)
    }

    func testCenteredRefreshSeeksTheSameLaneAfterTheServerChangesItsColumnRevision() async {
        let fixture = BoardViewportFixture()
        let viewport = fixture.makeViewport(continuous: true)
        await viewport.refresh()
        await viewport.continueAtVisibleColumns([2, 3, 4])
        XCTAssertEqual(viewport.visibleColumnID, 2)

        fixture.advanceRevision()
        fixture.nextHeaderFailure = APIError.requestFailed(409, "Changed",
            rawBody: "{\"code\":\"paging_collection_changed\"}")
        let reads = fixture.headerRequests.count
        await viewport.refresh(centeredColumnID: 3)

        XCTAssertEqual(fixture.headerRequests.dropFirst(reads).map(\.anchorID), [3, 3])
        XCTAssertEqual(viewport.layoutColumns.first?.id, 3)
        XCTAssertNil(viewport.errorMessage)
    }

    func testContinuousStaleRevisionRecoversOnceAtVisibleColumnWithoutReplayingWrites() async {
        let fixture = BoardViewportFixture()
        fixture.columnCount = 61
        let viewport = fixture.makeViewport(continuous: true)
        await viewport.refresh()
        await viewport.continueAtColumn(4)
        fixture.advanceRevision()
        fixture.nextHeaderFailure = APIError.requestFailed(409, "Changed",
            rawBody: "{\"code\":\"paging_collection_changed\"}")
        let reads = fixture.headerRequests.count
        await viewport.continueAtColumn(8)
        XCTAssertEqual(fixture.headerRequests.count - reads, 2)
        XCTAssertEqual(fixture.headerRequests.last?.anchorID, 8)
        XCTAssertEqual(viewport.visibleColumnID, 8)
        XCTAssertNil(viewport.errorMessage)
        XCTAssertTrue(fixture.moveRequests.isEmpty)
    }

    func testContinuousMissingAnchorRecoversOnceAndDenialClearsAllSlots() async {
        let fixture = BoardViewportFixture()
        let viewport = fixture.makeViewport(continuous: true)
        await viewport.refresh()
        await viewport.continueAtColumn(4)
        fixture.nextHeaderFailure = APIError.requestFailed(404, "Unavailable",
            rawBody: "{\"code\":\"paging_resource_not_found\"}")
        let reads = fixture.headerRequests.count
        await viewport.refresh()
        XCTAssertEqual(fixture.headerRequests.count - reads, 2)
        XCTAssertNil(fixture.headerRequests.last?.anchorID)
        XCTAssertEqual(viewport.visibleColumnID, 4)
        XCTAssertNil(viewport.errorMessage)
        fixture.headerFailure = APIError.requestFailed(403, "Access unavailable")
        await viewport.refresh()
        XCTAssertTrue(viewport.layoutColumns.isEmpty)
        XCTAssertTrue(viewport.taskWindows.isEmpty)
        XCTAssertTrue(viewport.columns.isEmpty)
        XCTAssertFalse(viewport.move(taskID: 101, to: 2, beforeID: nil))
        XCTAssertTrue(fixture.moveRequests.isEmpty)
    }

    func testContinuousMissingHydrationAnchorDiscardsUnreachableLogicalSlots() async {
        let fixture = BoardViewportFixture()
        fixture.columnCount = 61
        let viewport = fixture.makeViewport(continuous: true)
        await viewport.refresh()
        for id in 1...61 { await viewport.continueAtColumn(id) }
        fixture.nextHeaderFailure = APIError.requestFailed(404, "Unavailable",
            rawBody: "{\"code\":\"paging_resource_not_found\"}")
        fixture.omittedColumnID = 2
        await viewport.continueAtColumn(2)
        XCTAssertFalse(viewport.layoutColumns.contains { $0.id == 2 })
        XCTAssertEqual(viewport.visibleColumnID, 1)
        XCTAssertNil(viewport.errorMessage)
        XCTAssertTrue(fixture.moveRequests.isEmpty)
        XCTAssertLessThanOrEqual(viewport.taskWindows.count, 5)
    }

    func testContinuousFailuresRetainGeometryAndDoNotAutomaticallyRetry() async {
        let fixture = BoardViewportFixture()
        let viewport = fixture.makeViewport(continuous: true)
        await viewport.refresh()
        fixture.headerFailure = APIError.requestFailed(429, "Wait")
        await viewport.continueAtColumn(4)
        let reads = fixture.headerRequests.count
        let identities = viewport.layoutColumns.map(\.id)
        for _ in 0..<5 { await viewport.continueAtColumn(4) }
        XCTAssertEqual(fixture.headerRequests.count, reads)
        XCTAssertEqual(viewport.layoutColumns.map(\.id), identities)
        XCTAssertNotNil(viewport.errorMessage)
        fixture.headerFailure = nil
        await viewport.refresh()
        XCTAssertNil(viewport.errorMessage)
        viewport.close()
        await viewport.continueAtColumn(4)
        XCTAssertTrue(viewport.layoutColumns.isEmpty)
    }

    func testContinuousLocalFirstMoveStillChainsRevisionAndCounts() async {
        let fixture = BoardViewportFixture()
        let viewport = fixture.makeViewport(continuous: true)
        await viewport.refresh()
        XCTAssertTrue(viewport.move(taskID: 101, to: 2, beforeID: nil))
        XCTAssertFalse(viewport.items(in: 1).contains { $0.id == 101 })
        XCTAssertTrue(viewport.items(in: 2).contains { $0.id == 101 })
        await waitForDrain(viewport)
        XCTAssertEqual(fixture.moveRequests.count, 1)
        XCTAssertEqual(viewport.layoutColumns.first { $0.id == 1 }?.taskCount, 2)
        XCTAssertEqual(viewport.layoutColumns.first { $0.id == 2 }?.taskCount, 4)
        await viewport.continueAtColumn(3)
        XCTAssertNil(viewport.errorMessage)
    }

    func testContinuousRefreshDoesNotReplaceTailCursorWithMiddlePageCursor() async {
        let fixture = BoardViewportFixture()
        fixture.columnCount = 61
        let viewport = fixture.makeViewport(continuous: true)
        await viewport.refresh()
        for id in 1...60 { await viewport.continueAtColumn(id) }
        XCTAssertFalse(viewport.hasMore)
        await viewport.continueAtColumn(8)
        await viewport.refresh()
        XCTAssertFalse(viewport.hasMore)
        let reads = fixture.headerRequests.count
        await viewport.continueAtColumn(60)
        // One real-ID rehydration, not a drain of middle-page continuations.
        XCTAssertLessThanOrEqual(fixture.headerRequests.count - reads, 1)
        XCTAssertEqual(viewport.visibleColumnID, 60)
        XCTAssertEqual(viewport.layoutColumns.count, 61)
    }

    func testAuthoritativeEmptyColumnsNeedNoTaskReadsAndClearRemovedTasks() async {
        let fixture = BoardViewportFixture()
        fixture.clearColumn(2)
        let viewport = fixture.makeViewport()
        await viewport.refresh()
        XCTAssertEqual(fixture.taskReads, 4)
        XCTAssertTrue(viewport.hasAuthoritativeEmptyColumn(2))
        XCTAssertFalse(viewport.hasAuthoritativeEmptyColumn(1))
        XCTAssertFalse(viewport.hasAuthoritativeEmptyColumn(999))
        XCTAssertTrue(viewport.taskWindows[2]?.canWrite == true)
        XCTAssertEqual(viewport.taskWindows[2]?.collectionVersion, "v1")
        XCTAssertTrue(viewport.move(taskID: 101, to: 2, beforeID: nil))
        XCTAssertFalse(viewport.hasAuthoritativeEmptyColumn(2), "Optimistic moves must immediately remove the empty presentation")
        await waitForDrain(viewport)
        XCTAssertEqual(viewport.items(in: 2).map(\.id), [101])
        fixture.clearColumn(2)
        await viewport.refresh()
        XCTAssertEqual(fixture.taskReads, 8)
        XCTAssertTrue(viewport.items(in: 2).isEmpty)
        XCTAssertTrue(viewport.taskWindows[2]?.layoutItems.isEmpty == true)
        XCTAssertEqual(viewport.taskWindows[2]?.totalCount, 0)
        XCTAssertTrue(viewport.taskWindows[2]?.canWrite == true)
        viewport.close()
        XCTAssertFalse(viewport.hasAuthoritativeEmptyColumn(2), "Retired metadata cannot claim authoritative emptiness")
    }

    func testTransientTaskReadAfterHeaderRefreshPreservesUsableRowsButBlocksWrites() async {
        let fixture = BoardViewportFixture()
        let viewport = fixture.makeViewport()
        await viewport.refresh()
        let original = viewport.taskWindows[1]
        fixture.taskFailure = APIError.requestFailed(503, "Unavailable")
        await viewport.refresh()
        XCTAssertTrue(viewport.taskWindows[1] === original)
        XCTAssertEqual(viewport.items(in: 1).map(\.id), [101, 102, 103])
        XCTAssertNotNil(original?.errorMessage)
        XCTAssertFalse(viewport.move(taskID: 101, to: 2, beforeID: nil))
        fixture.taskFailure = nil
        await viewport.refresh()
        XCTAssertNil(original?.errorMessage)
        XCTAssertTrue(original?.canWrite == true)
    }

    func testActualSurfaceHeadersReadBothDirectionsWithoutKeepingEveryColumn() async {
        let fixture = BoardViewportFixture()
        let viewport = fixture.makeViewport()
        await viewport.refresh()
        XCTAssertEqual(viewport.columns.map(\.id), Array(1...5))
        XCTAssertEqual(viewport.matchedTaskCount, 33)
        XCTAssertEqual(viewport.taskWindows.count, 5)
        XCTAssertFalse(viewport.hasEarlier)
        await viewport.nextColumns()
        XCTAssertEqual(viewport.columns.map(\.id), Array(6...10))
        XCTAssertEqual(viewport.taskWindows.count, 5)
        XCTAssertTrue(viewport.hasEarlier)
        await viewport.nextColumns()
        XCTAssertEqual(viewport.columns.map(\.id), [11])
        XCTAssertFalse(viewport.hasMore)
        await viewport.previousColumns()
        XCTAssertEqual(viewport.columns.map(\.id), Array(6...10))
        await viewport.previousColumns()
        XCTAssertEqual(viewport.columns.map(\.id), Array(1...5))
        XCTAssertFalse(viewport.hasEarlier)
        await viewport.nextColumns()
        XCTAssertEqual(viewport.columns.first?.id, 6)
        XCTAssertLessThanOrEqual(viewport.columns.count, 5)
        XCTAssertLessThanOrEqual(viewport.taskWindows.count, 5)
        XCTAssertTrue(fixture.headerRequests.contains { $0.beforeID != nil })
        XCTAssertTrue(fixture.headerRequests.allSatisfy { $0.pageSize == 5 })
        XCTAssertNil(viewport.errorMessage)
    }

    func testRapidQueuedMovesAreLocalFirstAndUseEachAcknowledgedRevisionWithoutReload() async {
        let fixture = BoardViewportFixture()
        fixture.holdFirstMove = true
        let viewport = fixture.makeViewport()
        await viewport.refresh()
        XCTAssertTrue(viewport.move(taskID: 101, to: 2, beforeID: nil))
        XCTAssertTrue(viewport.move(taskID: 102, to: 2, beforeID: 201))
        XCTAssertTrue(viewport.move(taskID: 101, to: 3, beforeID: nil))
        XCTAssertFalse(viewport.items(in: 1).contains { $0.id == 101 || $0.id == 102 })
        XCTAssertEqual(viewport.items(in: 2).first?.id, 102)
        XCTAssertEqual(viewport.items(in: 3).last?.id, 101)
        XCTAssertEqual(viewport.count(in: 1), 1)
        XCTAssertEqual(viewport.count(in: 2), 4)
        XCTAssertEqual(viewport.count(in: 3), 4)
        await fixture.waitForHeldMove()
        fixture.releaseMove()
        await waitForDrain(viewport)
        XCTAssertEqual(fixture.moveRequests.map { $0.request.collectionVersion }, ["v1", "v2", "v3"])
        XCTAssertEqual(Set(fixture.moveRequests.map { $0.request.clientMoveId }).count, 3)
        XCTAssertTrue(fixture.moveRequests.allSatisfy { $0.request.afterTaskId == nil })
        XCTAssertEqual(fixture.moveRequests.map { $0.request.effectiveColumnId }, [2, 2, 3])
        XCTAssertEqual(fixture.headerRequests.count, 1)
        XCTAssertEqual(fixture.taskReads, 5)
        XCTAssertEqual(viewport.items(in: 2).first?.id, 102)
        XCTAssertEqual(viewport.items(in: 3).last?.id, 101)
        XCTAssertEqual(viewport.count(in: 1), 1)
        XCTAssertEqual(viewport.count(in: 2), 4)
        XCTAssertEqual(viewport.count(in: 3), 4)
        XCTAssertNil(viewport.errorMessage)
    }

    func testCommittedRebalanceRecoversReadsThenContinuesQueuedIntentWithoutReplay() async {
        let fixture = BoardViewportFixture()
        fixture.holdFirstMove = true
        fixture.rebalanceFirstMove = true
        let viewport = fixture.makeViewport()
        await viewport.refresh()
        XCTAssertTrue(viewport.move(taskID: 101, to: 2, beforeID: nil))
        XCTAssertTrue(viewport.move(taskID: 102, to: 3, beforeID: nil))
        await fixture.waitForHeldMove()
        fixture.releaseMove()
        await waitForDrain(viewport)
        XCTAssertEqual(fixture.moveRequests.count, 2)
        XCTAssertEqual(fixture.moveRequests.map { $0.request.collectionVersion }, ["v1", "v2"])
        XCTAssertEqual(fixture.headerRequests.count, 2)
        XCTAssertEqual(viewport.count(in: 1), 1)
        XCTAssertEqual(viewport.count(in: 2), 4)
        XCTAssertEqual(viewport.count(in: 3), 4)
        XCTAssertNil(viewport.errorMessage)
    }

    func testClosingSurfaceDuringAcknowledgedMoveCannotPublishOrReplay() async {
        let fixture = BoardViewportFixture()
        fixture.holdFirstMove = true
        let viewport = fixture.makeViewport()
        await viewport.refresh()
        XCTAssertTrue(viewport.move(taskID: 101, to: 2, beforeID: nil))
        await fixture.waitForHeldMove()
        viewport.close()
        fixture.releaseMove()
        await Task.yield()
        XCTAssertTrue(viewport.columns.isEmpty)
        XCTAssertTrue(viewport.taskWindows.isEmpty)
        XCTAssertFalse(viewport.isSaving)
        XCTAssertEqual(fixture.moveRequests.count, 1)
        XCTAssertFalse(viewport.move(taskID: 101, to: 2, beforeID: nil))
    }

    func testTransientMoveFailureKeepsCommittedRowsAndDoesNotRetryMutation() async {
        let fixture = BoardViewportFixture()
        fixture.moveFailure = APIError.requestFailed(503, "Unavailable")
        let viewport = fixture.makeViewport()
        await viewport.refresh()
        XCTAssertTrue(viewport.move(taskID: 101, to: 2, beforeID: nil))
        await waitForDrain(viewport)
        XCTAssertEqual(viewport.items(in: 1).map(\.id), [101, 102, 103])
        XCTAssertEqual(viewport.items(in: 2).map(\.id), [201, 202, 203])
        XCTAssertEqual(fixture.moveRequests.count, 1)
        XCTAssertEqual(fixture.headerRequests.count, 1)
        XCTAssertNotNil(viewport.errorMessage)
        XCTAssertFalse(viewport.move(taskID: 102, to: 2, beforeID: nil))
    }

    func testDeniedReadClearsSurfaceAndBlocksAnyWrite() async {
        let fixture = BoardViewportFixture()
        let viewport = fixture.makeViewport()
        await viewport.refresh()
        fixture.headerFailure = APIError.requestFailed(403, "Access unavailable")
        await viewport.refresh()
        XCTAssertTrue(viewport.columns.isEmpty)
        XCTAssertTrue(viewport.taskWindows.isEmpty)
        XCTAssertFalse(viewport.move(taskID: 101, to: 2, beforeID: nil))
        XCTAssertEqual(fixture.moveRequests.count, 0)
    }

    func testPendingQueueIsBoundedAndHeadersCannotChangeWhileMovesAreOwned() async {
        let fixture = BoardViewportFixture()
        fixture.holdFirstMove = true
        let viewport = fixture.makeViewport()
        await viewport.refresh()
        for _ in 0..<32 { XCTAssertTrue(viewport.move(taskID: 101, to: 2, beforeID: nil)) }
        XCTAssertFalse(viewport.move(taskID: 101, to: 2, beforeID: nil))
        await viewport.nextColumns()
        XCTAssertEqual(fixture.headerRequests.count, 1)
        await fixture.waitForHeldMove()
        viewport.close()
        fixture.releaseMove()
    }

    private func waitForDrain(_ viewport: BoardViewport) async {
        for _ in 0..<5000 {
            if !viewport.isSaving { return }
            try? await Task.sleep(for: .milliseconds(1))
        }
        XCTFail("The bounded move queue did not complete")
    }
}

@MainActor
private final class BoardViewportFixture {
    var columnCount = 11
    struct RecordedMove { let id: Int; let request: MoveTaskRequest }
    var headerRequests: [BoardPageRequest] = []
    var taskReads = 0
    var taskPageSize: Int?
    var moveRequests: [RecordedMove] = []
    var holdFirstMove = false
    var rebalanceFirstMove = false
    var headerFailure: Error?
    var nextHeaderFailure: Error?
    var omittedColumnID: Int?
    var moveFailure: Error?
    var taskFailure: Error?
    var delayTaskReads = false
    var taskReadGate: HostedListsGate?
    var headerReadGate: HostedListsGate?
    var headerResponseGate: HostedListsGate?
    var taskColor: String?
    var activeTaskReads = 0
    var peakTaskReads = 0
    var date = Date(timeIntervalSince1970: 1_000)
    private var heldMove: CheckedContinuation<MoveTaskResult, Error>?
    private var heldResult: MoveTaskResult?
    private var revision = 1
    private var rows: [Int: [KanbanTask]] = Dictionary(uniqueKeysWithValues: (1...11).map { column in
        (column, (1...3).map { index in
            var task = KanbanTask.blank(boardId: 1, columnName: "Column \(column)")
            task.id = column * 100 + index
            task.positionKey = Int64(index)
            return task
        })
    })

    func makeViewport(continuous: Bool = false,
                      onDeparture: @escaping (BoardViewport) -> Void = { $0.close() }) -> BoardViewport {
        BoardViewport(readColumns: readHeaders, makeTaskWindow: { id in
            BoardTaskWindow { request in
                self.taskReads += 1
                self.activeTaskReads += 1
                self.peakTaskReads = max(self.peakTaskReads, self.activeTaskReads)
                defer { self.activeTaskReads -= 1 }
                if self.delayTaskReads { try await Task.sleep(for: .milliseconds(20)) }
                if id == 1, let gate = self.taskReadGate {
                    self.taskReadGate = nil
                    await gate.hold()
                }
                if let taskFailure = self.taskFailure { throw taskFailure }
                let items = (self.rows[id] ?? []).map { row in
                    guard let color = self.taskColor else { return row }
                    var tagged = row
                    tagged.tags = "Exact"
                    tagged.tagDisplay = [TagDisplay(workspaceId: 9, rawName: "Exact", tagId: 3, name: "Exact", colorHex: color)]
                    return tagged
                }
                let start = self.taskPageSize == nil ? 0 :
                    (request.cursor.flatMap(Int.init) ?? request.anchorID.flatMap { id in items.firstIndex { $0.id == id } } ?? 0)
                let size = self.taskPageSize ?? items.count
                let page = Array(items.dropFirst(start).prefix(size))
                let next = start + page.count
                return BoardTaskPage(items: page, nextCursor: next < items.count ? String(next) : nil,
                    collectionVersion: "v\(self.revision)", totalCount: items.count,
                    isAnchoredWindow: self.taskPageSize != nil && request.anchorID != nil)
            }
        }, persistMove: move, continuousScrolling: continuous, onDeparture: onDeparture, now: { self.date })
    }

    func clearColumn(_ id: Int) { rows[id] = [] }
    func populateColumn(_ id: Int) {
        rows[id] = (1...3).map { index in
            var task = KanbanTask.blank(boardId: 1, columnName: "Column \(id)")
            task.id = id * 100 + index
            task.positionKey = Int64(index)
            return task
        }
    }
    func advanceRevision() { revision += 1 }

    private func readHeaders(_ request: BoardPageRequest) async throws -> BoardColumnPage {
        headerRequests.append(request)
        if let gate = headerReadGate {
            headerReadGate = nil
            await gate.hold()
        }
        if let failure = nextHeaderFailure {
            nextHeaderFailure = nil
            throw failure
        }
        if let headerFailure { throw headerFailure }
        let first: Int
        let last: Int
        let cursor: String?
        if let before = request.beforeID {
            last = before - 1
            first = max(1, last - request.pageSize + 1)
            cursor = first > 1 ? "earlier" : nil
        } else {
            first = request.cursor.flatMap(Int.init) ?? request.anchorID ?? 1
            last = min(columnCount, first + request.pageSize - 1)
            cursor = last < columnCount ? String(last + 1) : nil
        }
        let items = first <= last ? (first...last).filter { $0 != omittedColumnID }.map { id in
            BoardColumnCollectionItem(id: id, boardId: 1, name: "Column \(id)", groupKey: "",
                position: id, maxTaskLimit: 0, width: 260, colorHex: "#0C66E4", isArchive: false,
                isCompleted: false, isFuture: false, taskCount: rows[id]?.count ?? 0, defaultCategory: "Column 1")
        } : []
        let response = BoardColumnPage(items: items, nextCursor: cursor, collectionVersion: "v\(revision)", totalCount: columnCount,
            isAnchoredWindow: request.anchorID != nil || request.beforeID != nil,
            boardColumnCounts: BoardColumnPageCounts(matchedTaskCount: 33))

        if let gate = headerResponseGate {
            headerResponseGate = nil
            await gate.hold()
        }
        return response
    }

    private func move(_ id: Int, _ request: MoveTaskRequest) async throws -> MoveTaskResult {
        moveRequests.append(RecordedMove(id: id, request: request))
        if let moveFailure { throw moveFailure }
        if holdFirstMove && moveRequests.count == 1 {
            return try await withCheckedThrowingContinuation { heldMove = $0 }
        }
        return commit(id, request)
    }

    private func commit(_ id: Int, _ request: MoveTaskRequest) -> MoveTaskResult {
        XCTAssertEqual(request.collectionVersion, "v\(revision)")
        let source = rows.keys.first { rows[$0]?.contains(where: { $0.id == id }) == true }!
        var task = rows[source]!.first { $0.id == id }!
        rows[source]?.removeAll { $0.id == id }
        let destination = request.effectiveColumnId!
        let insertion = request.beforeTaskId.flatMap { before in rows[destination]?.firstIndex { $0.id == before } }
            ?? rows[destination]!.count
        task.category = request.category
        task.columnName = request.category
        rows[destination]!.insert(task, at: insertion)
        for index in rows[destination]!.indices { rows[destination]![index].positionKey = Int64(index + 1) }
        task = rows[destination]!.first { $0.id == id }!
        revision += 1
        return MoveTaskResult(task: task, affectedTasks: rows[destination]!.map {
            TaskOrder(id: $0.id, category: $0.category, positionKey: $0.positionKey)
        }, clientMoveId: request.clientMoveId, collectionVersion: "v\(revision)",
            requiresColumnRefresh: rebalanceFirstMove && moveRequests.count == 1)
    }

    func waitForHeldMove() async {
        for _ in 0..<5000 {
            if heldMove != nil { return }
            try? await Task.sleep(for: .milliseconds(1))
        }
        XCTFail("The test move did not start")
    }

    func releaseMove() {
        guard let continuation = heldMove, let first = moveRequests.first else { return }
        heldMove = nil
        continuation.resume(returning: heldResult ?? commit(first.id, first.request))
        heldResult = nil
    }

    func commitHeldMoveOnServer() {
        guard heldResult == nil, let first = moveRequests.first else { return }
        heldResult = commit(first.id, first.request)
    }

    func failHeldMove(_ error: Error) {
        guard let continuation = heldMove else { return }
        heldMove = nil
        continuation.resume(throwing: error)
    }
}
