import XCTest
@testable import KanbanTasker

@MainActor
final class ConfiguredColumnWindowTests: XCTestCase {
    func testClosingOrderSaveWaitsForReceiptAndDoesNotReloadFromOldLeadingColumn() async {
        var reads = 0, writes = 0
        var held: CheckedContinuation<ColumnMutationResult, Never>?
        let window = ConfiguredColumnWindow(read: { _ in
            reads += 1
            return self.page(1...3)
        }, mutate: { _, version in
            XCTAssertEqual(version, "original")
            writes += 1
            return await withCheckedContinuation { held = $0 }
        })
        await window.refresh()
        let moves = [ColumnOrderIntent(columnId: 3, beforeColumnId: 1, afterColumnId: nil)]
        let operation = Task { await window.saveOrderForDismissal(moves) }
        while held == nil { await Task.yield() }
        XCTAssertTrue(window.isBusy)
        let duplicate = await window.saveOrderForDismissal(moves)
        XCTAssertFalse(duplicate)
        held?.resume(returning: ColumnMutationResult(column: nil, collectionVersion: "confirmed"))
        let saved = await operation.value
        XCTAssertTrue(saved)
        XCTAssertEqual(reads, 1)
        XCTAssertEqual(writes, 1)
        XCTAssertEqual(window.collectionVersion, "confirmed")
        XCTAssertFalse(window.canWrite, "A skipped editor read must not authorize another write")
    }

    func testRejectedClosingOrderSaveKeepsRowsAndExposesFailure() async {
        let window = ConfiguredColumnWindow(read: { _ in self.page(1...3) },
            mutate: { _, _ in throw APIError.requestFailed(409, "Order changed") })
        await window.refresh()
        let saved = await window.saveOrderForDismissal([
            ColumnOrderIntent(columnId: 2, beforeColumnId: 1, afterColumnId: nil)
        ])
        XCTAssertFalse(saved)
        XCTAssertEqual(window.items.map(\.id), [1, 2, 3])
        XCTAssertNotNil(window.errorMessage)
        XCTAssertFalse(window.canWrite)
    }

    func testNavigationReplacesBoundedPagesAndReversesUsingRealIdentity() async {
        var requests: [BoardPageRequest] = []
        let window = ConfiguredColumnWindow(read: { request in
            requests.append(request)
            if request.beforeID != nil { return self.page(1...50, cursor: nil, anchored: true) }
            if request.anchorID == 50 { return self.page(50...99, cursor: "forward", anchored: true) }
            return request.cursor == nil ? self.page(1...50, cursor: "next") : self.page(51...100, cursor: "next2")
        }, mutate: { _, _ in XCTFail("Navigation cannot mutate"); throw CancellationError() })
        await window.refresh()
        await window.next()
        XCTAssertEqual(window.items.map(\.id), Array(51...100))
        await window.previous()
        XCTAssertEqual(requests.last?.beforeID, 51)
        XCTAssertEqual(window.items.map(\.id), Array(1...50))
        XCTAssertFalse(window.hasEarlier)
        await window.next()
        XCTAssertEqual(requests.last?.anchorID, 50)
        XCTAssertEqual(window.items.map(\.id), Array(51...99))
        XCTAssertLessThanOrEqual(window.items.count, 50)
    }

    func testSavedMutationIsNotReplayedWhenItsFollowUpReadFails() async {
        var reads = 0
        var writes = 0
        let window = ConfiguredColumnWindow(read: { _ in
            reads += 1
            if reads > 1 { throw APIError.requestFailed(503, "Unavailable") }
            return self.page(1...3)
        }, mutate: { _, version in
            XCTAssertEqual(version, "original")
            writes += 1
            return ColumnMutationResult(column: nil, collectionVersion: "saved")
        })
        await window.refresh()
        let saved = await window.save(.order([ColumnOrderIntent(columnId: 2, beforeColumnId: 1, afterColumnId: nil)]))
        XCTAssertTrue(saved)
        XCTAssertEqual(window.collectionVersion, "saved")
        XCTAssertEqual(window.items.count, 3)
        XCTAssertTrue(window.needsRefresh)
        XCTAssertFalse(window.canWrite)
        await window.refresh()
        XCTAssertEqual(writes, 1)
    }

    func testDeniedReadClearsOwnedRowsAndWriteProof() async {
        for status in [401, 402, 403] {
            var reads = 0
            let window = ConfiguredColumnWindow(read: { _ in
                reads += 1
                if reads > 1 { throw APIError.requestFailed(status, "Denied") }
                return self.page(1...3)
            }, mutate: { _, _ in XCTFail("Denial cannot write"); throw CancellationError() })
            await window.refresh()
            await window.refresh()
            XCTAssertTrue(window.items.isEmpty)
            XCTAssertNil(window.collectionVersion)
            XCTAssertFalse(window.canWrite)
            XCTAssertEqual(reads, 2)
        }
    }

    func testAcknowledgedMutationRemainsSavedAfterPresentationCloses() async {
        var writes = 0
        var window: ConfiguredColumnWindow!
        window = ConfiguredColumnWindow(read: { _ in self.page(1...3) }, mutate: { _, _ in
            writes += 1
            window.close()
            return ColumnMutationResult(column: nil, collectionVersion: "saved")
        })
        await window.refresh()
        let saved = await window.save(.remove(2))
        XCTAssertTrue(saved)
        XCTAssertEqual(writes, 1)
        XCTAssertTrue(window.items.isEmpty)
        XCTAssertNil(window.collectionVersion)
        XCTAssertFalse(window.canWrite)
    }

    func testAcknowledgedMutationRemainsSavedWhenOnlyReadRecoveryIsCancelled() async {
        var reads = 0
        var writes = 0
        var held: CheckedContinuation<ColumnMutationResult, Never>?
        let window = ConfiguredColumnWindow(read: { _ in
            reads += 1
            return self.page(1...3)
        }, mutate: { _, _ in
            writes += 1
            return await withCheckedContinuation { held = $0 }
        })
        await window.refresh()
        let operation = Task { await window.save(.remove(2)) }
        while held == nil { await Task.yield() }
        operation.cancel()
        held?.resume(returning: ColumnMutationResult(column: nil, collectionVersion: "saved"))
        let saved = await operation.value
        XCTAssertTrue(saved)
        XCTAssertEqual(writes, 1)
        XCTAssertEqual(reads, 1, "Cancellation should defer read recovery, not replay the saved mutation")
        XCTAssertEqual(window.items.map(\.id), [1, 3])
        XCTAssertEqual(window.collectionVersion, "saved")
        XCTAssertTrue(window.needsRefresh)
        XCTAssertFalse(window.canWrite)
    }

    func testCloseFencesLateReadPublication() async {
        var held: CheckedContinuation<ConfiguredColumnPage, Never>?
        let window = ConfiguredColumnWindow(read: { _ in
            await withCheckedContinuation { held = $0 }
        }, mutate: { _, _ in throw CancellationError() })
        let operation = Task { await window.refresh() }
        while held == nil { await Task.yield() }
        window.close()
        held?.resume(returning: page(1...3))
        await operation.value
        XCTAssertTrue(window.items.isEmpty)
        XCTAssertNil(window.collectionVersion)
    }

    func testExternalMoveFailureRequiresAnExplicitFreshReadBeforeAnotherSelection() async {
        var reads = 0
        let window = ConfiguredColumnWindow(read: { _ in
            reads += 1
            return self.page(1...3)
        }, mutate: { _, _ in throw CancellationError() })
        await window.refresh()
        window.requireRefresh()
        XCTAssertEqual(window.items.count, 3)
        XCTAssertFalse(window.canWrite)
        XCTAssertEqual(reads, 1, "Failure cannot automatically replay or refresh the selected move")
        await window.refresh()
        XCTAssertTrue(window.canWrite)
        XCTAssertEqual(reads, 2)
    }

    func testOrderPlannerPreservesUnloadedNeighborsAndRejectsForeignDrafts() throws {
        let result = try ColumnOrderPlanner.intents(current: [100, 101, 102], desired: [102, 100, 101])
        XCTAssertEqual(result, [ColumnOrderIntent(columnId: 102, beforeColumnId: 100, afterColumnId: nil)])
        XCTAssertThrowsError(try ColumnOrderPlanner.intents(current: [1, 2], desired: [1, 3]))
        XCTAssertThrowsError(try ColumnOrderPlanner.intents(current: [1, 1], desired: [1, 1]))
        XCTAssertThrowsError(try ColumnOrderPlanner.intents(current: Array(1...101), desired: Array(1...101)))
    }

    private func page(_ ids: ClosedRange<Int>, cursor: String? = nil, anchored: Bool = false) -> ConfiguredColumnPage {
        ConfiguredColumnPage(items: ids.map { KanbanColumn(id: $0, boardId: 3,
            columnName: "Column \($0)", position: $0, maxTaskLimit: 0, isCompleted: false) },
            nextCursor: cursor, collectionVersion: "original", totalCount: 1000, isAnchoredWindow: anchored)
    }
}
