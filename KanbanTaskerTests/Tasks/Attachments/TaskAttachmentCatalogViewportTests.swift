import XCTest
@testable import KanbanTasker

@MainActor
final class TaskAttachmentCatalogViewportTests: XCTestCase {
    func testSparseChangedRevisionResumesWithoutDiscardingPinnedPreviewFile() async {
        let fixture = AttachmentCatalogFixture(), owner = TaskAttachmentCatalogViewport()
        await owner.load(context: "A", read: fixture.read)
        for _ in 0..<5 { await owner.next() }
        let old = owner.window!, ids = owner.items.map(\.id)
        owner.setVisible(ids.last!, visible: true); owner.pin(ids.last!, active: true)
        fixture.revision = "two"; fixture.pageLength = 20
        for _ in 0..<2 {
            let before = fixture.requests.count
            await owner.refresh()
            XCTAssertEqual(fixture.requests.count - before, 6)
            XCTAssertTrue(owner.window === old); XCTAssertEqual(owner.items.map(\.id), ids)
            XCTAssertEqual(owner.totalCount, 1000); XCTAssertEqual(owner.errorMessage, PagedRefillPolicy.continuationMessage)
        }
        await owner.refresh()
        XCTAssertEqual(owner.items.map(\.id), ids); XCTAssertEqual(owner.window?.restorationID, ids.last)
        XCTAssertTrue(owner.window?.pinnedTaskIDs.contains(ids.last!) == true); XCTAssertNil(owner.errorMessage)
        owner.close()
    }
    func testThousandAttachmentsTraverseForwardAndReverseWithFullCountAndBoundedRetention() async {
        let api = AttachmentCatalogFixture(), owner = TaskAttachmentCatalogViewport()
        await owner.load(context: "A", read: api.read)
        XCTAssertEqual(owner.totalCount, 1000)
        var seen = Set(owner.items.map(\.id))
        for _ in 0..<24 where owner.window?.hasMore == true {
            await owner.next(); seen.formUnion(owner.items.map(\.id)); XCTAssertLessThanOrEqual(owner.items.count, 300)
        }
        XCTAssertEqual(seen.count, 1000); XCTAssertEqual(owner.items.last?.id, 1)
        for _ in 0..<24 where owner.window?.hasEarlier == true {
            await owner.previous(); XCTAssertLessThanOrEqual(owner.items.count, 300)
        }
        XCTAssertEqual(owner.items.first?.id, 1000); XCTAssertEqual(owner.totalCount, 1000)
        XCTAssertTrue(api.requests.contains { $0.beforeID != nil })
        XCTAssertTrue(api.requests.allSatisfy { $0.pageSize <= 50 })
    }

    func testHeldPageCannotEvictLatestVisibleAndActionPins() async throws {
        let api = AttachmentCatalogFixture(), owner = TaskAttachmentCatalogViewport()
        await owner.load(context: "A", read: api.read)
        for _ in 0..<5 { await owner.next() }
        let gate = AttachmentReadGate(); api.gate = gate
        let held = Task { await owner.next() }; try await gate.entered()
        owner.setVisible(1000, visible: true); owner.pin(999, active: true)
        await gate.release(); await held.value
        XCTAssertEqual(owner.items.first?.id, 1000)
        XCTAssertEqual(owner.window?.visibleTaskID, 1000)
        XCTAssertTrue(owner.window?.pinnedTaskIDs.contains(999) == true)
        XCTAssertLessThanOrEqual(owner.items.count, 300)
    }

    func testTallVisibleRangeUsesLastVisibleRowForForwardAndFirstForReverse() async {
        let api = AttachmentCatalogFixture(), owner = TaskAttachmentCatalogViewport()
        await owner.load(context: "A", read: api.read)
        for id in 951...975 { owner.setVisible(id, visible: true) }
        await owner.continueVisible()
        XCTAssertEqual(owner.items.count, 100)
        owner.setVisible(975, visible: false)
        XCTAssertEqual(owner.window?.visibleTaskID, 974)
    }

    func testLateOldContinuationDenialCannotRetireSameContextAcceptedReplacement() async throws {
        for status in [403, 404] {
            let api = AttachmentCatalogFixture(), owner = TaskAttachmentCatalogViewport()
            await owner.load(context: "A", read: api.read)
            let gate = AttachmentReadGate(); api.gate = gate; api.heldError = APIError.requestFailed(status, "old")
            let held = Task { await owner.next() }; try await gate.entered()
            api.gate = nil; api.heldError = nil
            await owner.refresh()
            let fresh = owner.items
            await gate.release(); await held.value
            XCTAssertEqual(owner.items, fresh); XCTAssertEqual(owner.totalCount, 1000); XCTAssertFalse(owner.hasLostAuthority)
        }
    }

    func testOldOwnerReadCannotPublishRowsOrDenialAfterReplacement() async throws {
        let api = AttachmentCatalogFixture(), owner = TaskAttachmentCatalogViewport(), gate = AttachmentReadGate()
        api.gate = gate; api.heldError = APIError.requestFailed(403, "old")
        let old = Task { await owner.load(context: "A", read: api.read) }; try await gate.entered()
        api.gate = nil; api.heldError = nil; api.rows = Array(api.rows.suffix(10))
        await owner.load(context: "B", read: api.read)
        await gate.release(); await old.value
        XCTAssertEqual(owner.items.map(\.id), Array((1...10).reversed())); XCTAssertEqual(owner.totalCount, 10)
        XCTAssertFalse(owner.hasLostAuthority)
    }

    func testTransientRefreshRetainsRowsButDefinitiveDenialRetiresCountAndRows() async {
        let api = AttachmentCatalogFixture(), owner = TaskAttachmentCatalogViewport()
        await owner.load(context: "A", read: api.read); let original = owner.items
        api.error = APIError.requestFailed(503, "offline"); await owner.refresh()
        XCTAssertEqual(owner.items, original); XCTAssertEqual(owner.totalCount, 1000)
        api.error = APIError.requestFailed(403, "denied"); await owner.refresh()
        XCTAssertTrue(owner.items.isEmpty); XCTAssertNil(owner.totalCount); XCTAssertTrue(owner.hasLostAuthority)
        api.error = nil; await owner.refresh()
        XCTAssertEqual(owner.items.count, 50); XCTAssertFalse(owner.hasLostAuthority)
    }

    func testContinuation429CannotBeBypassedByRefreshOrSameContextLoad() async {
        let api = AttachmentCatalogFixture(), owner = TaskAttachmentCatalogViewport()
        await owner.load(context: "A", read: api.read)
        api.error = APIError.requestFailed(429, "Cooldown"); await owner.next()
        let reads = api.requests.count, retained = owner.items
        api.error = nil; await owner.refresh(); await owner.load(context: "A", read: api.read); await owner.next()
        XCTAssertEqual(api.requests.count, reads); XCTAssertEqual(owner.items, retained); XCTAssertNotNil(owner.retryAt)
    }

    func testChangedRevisionRebasesReadOnceFromRealRetainedAnchor() async {
        let api = AttachmentCatalogFixture(), owner = TaskAttachmentCatalogViewport()
        await owner.load(context: "A", read: api.read); let retained = owner.items, reads = api.requests.count
        owner.setVisible(990, visible: true); api.revision = "two"; await owner.next()
        XCTAssertEqual(owner.items, retained); XCTAssertEqual(owner.window?.collectionVersion, "two")
        XCTAssertEqual(owner.window?.visibleTaskID, 990); XCTAssertNil(owner.errorMessage)
        XCTAssertEqual(api.requests.count - reads, 2); XCTAssertEqual(api.requests.last?.anchorID, 1000)
    }

    func testConfirmedMissingAnchorMakesOnlyBoundedProofAndOneReadOnlyHeadRecovery() async throws {
        let api = AttachmentCatalogFixture(), owner = TaskAttachmentCatalogViewport()
        await owner.load(context: "A", read: api.read)
        for _ in 0..<6 { await owner.next() }
        XCTAssertTrue(owner.window?.hasEarlier == true)
        let anchor = try XCTUnwrap(owner.items.first?.id)
        let reads = api.requests.count
        api.rows.removeAll { $0.id == anchor }
        await owner.refresh()
        XCTAssertEqual(api.requests.count - reads, 3)
        let proof = try XCTUnwrap(api.requests.dropFirst(reads + 1).first)
        XCTAssertEqual(proof.pageSize, 1)
        XCTAssertNil(api.requests.last?.anchorID); XCTAssertEqual(owner.items.first?.id, 1000)
        XCTAssertEqual(owner.totalCount, 999); XCTAssertFalse(owner.hasLostAuthority)
    }

    func testMissingAnchorRequiresBoundedAuthorityProofAndUnconfirmedProofFailsClosed() async throws {
        let api = AttachmentCatalogFixture(), owner = TaskAttachmentCatalogViewport()
        await owner.load(context: "A", read: api.read)
        for _ in 0..<6 { await owner.next() }
        let anchor = try XCTUnwrap(owner.items.first?.id)
        api.rows.removeAll { $0.id == anchor }; api.proofError = APIError.requestFailed(503, "unconfirmed")
        await owner.refresh()
        XCTAssertTrue(api.requests.contains { $0.pageSize == 1 && $0.anchorID == nil })
        XCTAssertTrue(owner.items.isEmpty); XCTAssertNil(owner.totalCount); XCTAssertTrue(owner.hasLostAuthority)
    }

    func testReceiptInvalidatesHeldPageAndNeverResurrectsDeletedRowOrGuessesOffPageCount() async throws {
        let api = AttachmentCatalogFixture(), owner = TaskAttachmentCatalogViewport()
        await owner.load(context: "A", read: api.read)
        let gate = AttachmentReadGate(); api.gate = gate
        let held = Task { await owner.next() }; try await gate.entered()
        owner.setVisible(999, visible: true); owner.acknowledgeMutation(removedID: 1000)
        await gate.release(); await held.value
        XCTAssertFalse(owner.items.contains { $0.id == 1000 }); XCTAssertNil(owner.totalCount)
        XCTAssertEqual(owner.window?.visibleTaskID, 999)
        let retained = owner.items
        owner.acknowledgeMutation(removedID: 1000); owner.acknowledgeMutation(removedID: 1)
        XCTAssertEqual(owner.items, retained); XCTAssertNil(owner.totalCount)
    }

    func testConfirmedUploadReadFailureKeepsCatalogAndDoesNotInventCanonicalInsertion() async {
        let api = AttachmentCatalogFixture(), owner = TaskAttachmentCatalogViewport()
        await owner.load(context: "A", read: api.read); let old = owner.items
        owner.acknowledgeMutation(); api.error = APIError.requestFailed(503, "offline")
        await owner.refresh()
        XCTAssertEqual(owner.items, old); XCTAssertNil(owner.totalCount)
        XCTAssertNotNil(owner.errorMessage)
    }

    func testHeldUnconfirmedMissingAnchorProofCannotRetireNewReceiptReconciledAuthority() async throws {
        let api = AttachmentCatalogFixture(), owner = TaskAttachmentCatalogViewport(), gate = AttachmentReadGate()
        await owner.load(context: "A", read: api.read)
        for _ in 0..<6 { await owner.next() }
        let anchor = try XCTUnwrap(owner.items.first?.id)
        api.rows.removeAll { $0.id == anchor }; api.proofGate = gate; api.proofError = APIError.requestFailed(503, "Old proof")
        let old = Task { await owner.refresh() }; try await gate.entered()
        owner.acknowledgeMutation(removedID: anchor)
        api.proofGate = nil; api.proofError = nil
        await owner.refresh(); let accepted = owner.items
        await gate.release(); await old.value
        XCTAssertEqual(owner.items, accepted); XCTAssertEqual(owner.totalCount, 999); XCTAssertFalse(owner.hasLostAuthority)
    }

    func testIgnoredAnchorForeignTaskPendingDeletedAndOversizedPagesAreRejected() throws {
        let api = AttachmentCatalogFixture()
        let good = Array(api.rows.prefix(50))
        for rows in [good, Array(api.rows.prefix(51)), good.map { row in var row = row; row.taskId = 2; return row },
                     good.map { row in var row = row; row.workspaceId = 8; return row },
                     good.map { row in var row = row; row.uploadStatus = "pending"; return row },
                     good.map { row in var row = row; row.deletedAt = Date(); return row }] {
            XCTAssertThrowsError(try TaskAttachmentCatalogViewport.validate(
                CollectionPageResponse(items: rows, nextCursor: nil, collectionVersion: "one", totalCount: 1000, isAnchoredWindow: true),
                page: BoardPageRequest(anchorID: 900), workspaceID: 9, taskID: 1))
        }
    }
}

@MainActor
private final class AttachmentCatalogFixture {
    var rows = (1...1000).reversed().map { id in TaskAttachment(id: id, workspaceId: 9, taskId: 1,
        fileName: "File \(id)", sizeBytes: 1, uploadStatus: "active", createdAt: Date(timeIntervalSince1970: Double(id))) }
    var requests: [BoardPageRequest] = []
    var revision = "one"
    var pageLength = 50
    var error: Error?
    var proofError: Error?
    var proofGate: AttachmentReadGate?
    var heldError: Error?
    var gate: AttachmentReadGate?
    func read(_ page: BoardPageRequest) async throws -> CollectionPageResponse<TaskAttachment> {
        requests.append(page)
        let snapshot = rows, heldGate = gate, heldFailure = heldError, version = revision
        if let heldGate { await heldGate.wait(); if let heldFailure { throw heldFailure } }
        if let error { throw error }
        if page.pageSize == 1 {
            let failure = proofError
            if let proofGate { await proofGate.wait() }
            if let failure { throw failure }
        }
        let reverse = page.beforeID != nil
        var start = 0, end = snapshot.count
        if let cursor = page.cursor { start = Int(cursor) ?? 0 }
        else if let anchor = page.anchorID {
            guard let index = snapshot.firstIndex(where: { $0.id == anchor }) else { throw APIError.requestFailed(404, "Attachment was not found.", rawBody: #"{"code":"paging_resource_not_found"}"#) }
            start = index
        } else if let before = page.beforeID {
            guard let index = snapshot.firstIndex(where: { $0.id == before }) else { throw APIError.requestFailed(404, "Attachment was not found.", rawBody: #"{"code":"paging_resource_not_found"}"#) }
            end = index; start = max(0, end - page.pageSize)
        }
        end = min(end, start + min(page.pageSize, pageLength))
        return CollectionPageResponse(items: Array(snapshot[start..<end]), nextCursor: reverse ? (start > 0 ? String(start) : nil) : (end < snapshot.count ? String(end) : nil),
            collectionVersion: version, totalCount: page.cursor == nil ? snapshot.count : nil,
            isAnchoredWindow: page.anchorID != nil || page.beforeID != nil)
    }
}

private actor AttachmentReadGate {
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
