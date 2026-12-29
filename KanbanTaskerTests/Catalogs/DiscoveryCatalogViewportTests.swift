import XCTest
@testable import KanbanTasker

@MainActor
final class DiscoveryCatalogViewportTests: XCTestCase {
    func testSparseChangedRevisionResumesWithoutRestartingCatalogOrLosingViewport() async {
        let fixture = DiscoveryViewportFixture(), viewport = DiscoveryCatalogViewport<DiscoveryViewportRow>()
        _ = await viewport.load(context: "owner", query: "raw", archive: .active, read: fixture.read)
        for _ in 0..<5 { await viewport.next() }
        let old = viewport.window!, ids = viewport.items.map(\.id)
        old.visibleTaskID = ids.last; old.pinnedTaskIDs = [ids.last!]
        fixture.version = "two"; fixture.pageLength = 20
        for _ in 0..<2 {
            let before = fixture.requests.count
            let accepted = await viewport.refresh()
            XCTAssertFalse(accepted); XCTAssertEqual(fixture.requests.count - before, 6)
            XCTAssertTrue(viewport.window === old); XCTAssertEqual(viewport.items.map(\.id), ids)
            XCTAssertEqual(viewport.totalCount, 1000); XCTAssertEqual(viewport.errorMessage, PagedRefillPolicy.continuationMessage)
        }
        let accepted = await viewport.refresh()
        XCTAssertTrue(accepted); XCTAssertEqual(viewport.items.map(\.id), ids)
        XCTAssertEqual(viewport.window?.restorationID, ids.last); XCTAssertNil(viewport.errorMessage)
        viewport.close()
    }
    func testWorkspaceThousandRowForwardReverseRetainsThreeHundredAndCompleteArchiveCounts() async {
        let fixture = DiscoveryViewportFixture(), viewport = DiscoveryCatalogViewport<DiscoveryViewportRow>()
        let loaded = await viewport.load(context: "owner", query: "", archive: .active, read: fixture.read)
        XCTAssertTrue(loaded); XCTAssertEqual(viewport.items.count, 50)
        XCTAssertEqual(viewport.counts, DiscoveryCounts(activeCount: 1_000, archivedCount: 17))
        await traverse(viewport)
        XCTAssertEqual(viewport.totalCount, 1_000)
        XCTAssertTrue(fixture.requests.contains { $0.page.beforeID != nil })
        XCTAssertTrue(fixture.requests.allSatisfy { $0.page.pageSize <= 50 })
        viewport.close()
    }

    func testBoardAndWorkspaceCatalogsOwnIndependentQueriesWindowsAndCounts() async {
        let workspace = DiscoveryCatalogViewport<DiscoveryViewportRow>(), board = DiscoveryCatalogViewport<DiscoveryViewportRow>()
        let workspaces = DiscoveryViewportFixture(), boards = DiscoveryViewportFixture()
        boards.archiveCount = 37
        _ = await workspace.load(context: "account", query: "Workspace raw", archive: .active, read: workspaces.read)
        _ = await board.load(context: "account:workspace9", query: " Board raw ", archive: .all, read: boards.read)
        await traverse(board)
        XCTAssertEqual(workspace.items.count, 50); XCTAssertEqual(workspace.query, "Workspace raw")
        XCTAssertEqual(board.query, " Board raw "); XCTAssertEqual(board.counts?.archivedCount, 37)
        XCTAssertEqual(workspaces.requests.count, 1)
        workspace.close(); board.close()
    }

    func testServerSearchIsRawAndNeverRefiltersOrResortsPartialRows() async {
        let fixture = DiscoveryViewportFixture(), viewport = DiscoveryCatalogViewport<DiscoveryViewportRow>()
        fixture.labels = " İ Different server fold "
        fixture.archiveCount = 1_000
        _ = await viewport.load(context: "owner", query: "  İ RAW  ", archive: .archived, read: fixture.read)
        XCTAssertEqual(viewport.items.map(\.id), Array(1...50))
        XCTAssertEqual(viewport.items.first?.name, fixture.labels)
        XCTAssertEqual(fixture.requests.first?.query, "  İ RAW  ")
        XCTAssertEqual(fixture.requests.first?.archive, .archived)
        viewport.close()
    }

    func testHeldOldQueryCannotPublishAfterNewRawQuery() async {
        let fixture = DiscoveryViewportFixture(), viewport = DiscoveryCatalogViewport<DiscoveryViewportRow>()
        fixture.holdNext = true
        let old = Task { await viewport.load(context: "owner", query: "old", archive: .active, read: fixture.read) }
        guard await entered(fixture) else { old.cancel(); return }
        fixture.labels = "New query"
        _ = await viewport.load(context: "owner", query: "new", archive: .active, read: fixture.read)
        fixture.release(); _ = await old.value
        XCTAssertEqual(viewport.query, "new"); XCTAssertEqual(viewport.items.first?.name, "New query")
        viewport.close()
    }

    func testHeldOldAccountCannotPublishAfterReplacementOwner() async {
        let fixture = DiscoveryViewportFixture(), viewport = DiscoveryCatalogViewport<DiscoveryViewportRow>()
        fixture.holdNext = true
        let old = Task { await viewport.load(context: "old-account", query: "", archive: .active, read: fixture.read) }
        guard await entered(fixture) else { old.cancel(); return }
        fixture.labels = "New account"
        _ = await viewport.load(context: "new-account", query: "", archive: .active, read: fixture.read)
        fixture.release(); _ = await old.value
        XCTAssertEqual(viewport.items.first?.name, "New account")
        viewport.close()
    }

    func testHeldRefreshResamplesLatestViewportAndDraftPinsBeforePublication() async {
        let fixture = DiscoveryViewportFixture(), viewport = DiscoveryCatalogViewport<DiscoveryViewportRow>()
        _ = await viewport.load(context: "owner", query: "", archive: .active, read: fixture.read)
        for _ in 0..<5 { viewport.window?.visibleTaskID = viewport.items.last?.id; await viewport.next() }
        let previous = viewport.window
        fixture.holdNext = true; fixture.returnOnlyFirstPage = true
        let refresh = Task { await viewport.refresh() }
        guard await entered(fixture) else { refresh.cancel(); return }
        previous?.visibleTaskID = 201; previous?.pinnedTaskIDs = [201, 202]
        fixture.release()
        let accepted = await refresh.value
        XCTAssertFalse(accepted); XCTAssertTrue(viewport.window === previous)
        XCTAssertEqual(viewport.window?.visibleTaskID, 201); XCTAssertEqual(viewport.window?.pinnedTaskIDs, [201, 202])
        XCTAssertEqual(viewport.items.count, 300)
        viewport.close()
    }

    func testTallVisibleRangeUsesLastRowForForwardButKeepsFirstRealAnchor() async {
        let fixture = DiscoveryViewportFixture(), viewport = DiscoveryCatalogViewport<DiscoveryViewportRow>()
        _ = await viewport.load(context: "owner", query: "", archive: .active, read: fixture.read)
        await viewport.continueVisible(first: 25, last: 50)
        XCTAssertEqual(viewport.items.last?.id, 100); XCTAssertEqual(viewport.window?.visibleTaskID, 25)
        await traverse(viewport)
        viewport.close()
    }

    func testConfirmedDeleteRetiresHeldReadAndCannotResurrectRowCountOrAnchor() async {
        let fixture = DiscoveryViewportFixture(), viewport = DiscoveryCatalogViewport<DiscoveryViewportRow>()
        _ = await viewport.load(context: "owner", query: "", archive: .active, read: fixture.read)
        viewport.window?.visibleTaskID = 1
        fixture.holdNext = true
        let old = Task { await viewport.next() }
        guard await entered(fixture) else { old.cancel(); return }
        viewport.window?.visibleTaskID = 42; viewport.window?.pinnedTaskIDs = [42]
        viewport.acknowledgeMutation(removedID: 1)
        fixture.release(); await old.value
        XCTAssertFalse(viewport.items.contains { $0.id == 1 }); XCTAssertNil(viewport.counts)
        XCTAssertEqual(viewport.window?.visibleTaskID, 42); XCTAssertEqual(viewport.window?.pinnedTaskIDs, [42])
        viewport.acknowledgeMutation(removedID: 1); viewport.acknowledgeMutation(removedID: 900)
        XCTAssertEqual(viewport.window?.totalCount, 999, "Duplicate/off-page receipts do not guess counts")
        viewport.close()
    }

    func testSaveReceiptInvalidatesHeldOldMetadataAndCountBeforeFreshRead() async {
        let fixture = DiscoveryViewportFixture(), viewport = DiscoveryCatalogViewport<DiscoveryViewportRow>()
        _ = await viewport.load(context: "owner", query: "", archive: .active, read: fixture.read)
        fixture.holdNext = true
        let old = Task { await viewport.refresh() }
        guard await entered(fixture) else { old.cancel(); return }
        viewport.acknowledgeMutation(); fixture.labels = "Saved metadata"; fixture.version = "new"
        _ = await viewport.refresh()
        fixture.release(); _ = await old.value
        XCTAssertEqual(viewport.items.first?.name, "Saved metadata")
        XCTAssertEqual(viewport.window?.collectionVersion, "new")
        XCTAssertEqual(viewport.counts?.activeCount, 1_000)
        viewport.close()
    }

    func testOrdinaryTransientRefreshPreservesRowsAndCountsButDenialRetiresBoth() async {
        let fixture = DiscoveryViewportFixture(), viewport = DiscoveryCatalogViewport<DiscoveryViewportRow>()
        _ = await viewport.load(context: "owner", query: "", archive: .active, read: fixture.read)
        fixture.failure = .requestFailed(503, "Unavailable")
        _ = await viewport.refresh()
        XCTAssertEqual(viewport.items.count, 50); XCTAssertEqual(viewport.counts?.activeCount, 1_000)
        fixture.failure = .requestFailed(403, "Denied")
        _ = await viewport.refresh()
        XCTAssertTrue(viewport.hasLostAuthority); XCTAssertTrue(viewport.items.isEmpty); XCTAssertNil(viewport.counts)
        fixture.failure = nil
        let retry = await viewport.load(context: "owner", query: "", archive: .active, read: fixture.read)
        XCTAssertTrue(retry); XCTAssertFalse(viewport.hasLostAuthority)
        viewport.close()
    }

    func testAmbiguousMissingAnchorUnconfirmedProofFailsClosed() async {
        for status in [403, 404, 429, 503] {
            let fixture = DiscoveryViewportFixture(), viewport = DiscoveryCatalogViewport<DiscoveryViewportRow>()
            _ = await viewport.load(context: "owner", query: "", archive: .active, read: fixture.read)
            for _ in 0..<6 { viewport.window?.visibleTaskID = viewport.items.last?.id; await viewport.next() }
            fixture.missingAnchors = true; fixture.proofFailure = .requestFailed(status, "Unconfirmed")
            _ = await viewport.refresh()
            XCTAssertTrue(viewport.hasLostAuthority); XCTAssertTrue(viewport.items.isEmpty); XCTAssertNil(viewport.counts)
            XCTAssertTrue(fixture.requests.contains { $0.page.pageSize == 1 })
            viewport.close()
        }
    }

    func testContinuationCooldownCannotBeBypassedByManualRefreshOrQueryChange() async {
        let fixture = DiscoveryViewportFixture(), viewport = DiscoveryCatalogViewport<DiscoveryViewportRow>()
        _ = await viewport.load(context: "owner", query: "", archive: .active, read: fixture.read)
        fixture.failure = .requestFailed(429, "Limited")
        await viewport.next()
        let calls = fixture.requests.count
        _ = await viewport.refresh()
        _ = await viewport.load(context: "owner", query: "new query", archive: .active, read: fixture.read)
        XCTAssertEqual(fixture.requests.count, calls); XCTAssertNotNil(viewport.retryAt)
        viewport.close()
    }

    func testLateOldContinuationDenialCannotRetireAcceptedSameOwnerReplacement() async {
        let fixture = DiscoveryViewportFixture(), viewport = DiscoveryCatalogViewport<DiscoveryViewportRow>()
        _ = await viewport.load(context: "owner", query: "", archive: .active, read: fixture.read)
        let previous = viewport.window
        fixture.holdNext = true; fixture.heldFailure = .requestFailed(403, "Old denied read")
        let old = Task { await viewport.next() }
        guard await entered(fixture) else { fixture.release(); old.cancel(); return }
        fixture.heldFailure = nil; fixture.labels = "New accepted"; fixture.archiveCount = 37
        _ = await viewport.refresh()
        let accepted = viewport.window
        accepted?.visibleTaskID = 42; accepted?.pinnedTaskIDs = [42]
        fixture.release(); await old.value
        XCTAssertFalse(accepted === previous); XCTAssertTrue(viewport.window === accepted)
        XCTAssertFalse(viewport.hasLostAuthority); XCTAssertNil(viewport.errorMessage)
        XCTAssertEqual(viewport.items.first?.name, "New accepted"); XCTAssertEqual(viewport.counts?.archivedCount, 37)
        XCTAssertEqual(viewport.window?.visibleTaskID, 42); XCTAssertEqual(viewport.window?.pinnedTaskIDs, [42])
        viewport.close()
    }

    func testLateOldMissingAnchorCannotBeginProofAgainstAcceptedReplacement() async {
        let fixture = DiscoveryViewportFixture(), viewport = DiscoveryCatalogViewport<DiscoveryViewportRow>()
        _ = await viewport.load(context: "owner", query: "", archive: .active, read: fixture.read)
        fixture.holdNext = true
        fixture.heldFailure = .requestFailed(404, "Missing", rawBody: #"{"code":"paging_resource_not_found"}"#)
        let old = Task { await viewport.next() }
        guard await entered(fixture) else { fixture.release(); old.cancel(); return }
        fixture.heldFailure = nil; fixture.proofFailure = .requestFailed(503, "Unconfirmed old proof")
        fixture.labels = "New accepted"
        _ = await viewport.refresh()
        fixture.release(); await old.value
        XCTAssertFalse(viewport.hasLostAuthority); XCTAssertNil(viewport.errorMessage)
        XCTAssertEqual(viewport.items.first?.name, "New accepted"); XCTAssertNotNil(viewport.counts)
        XCTAssertFalse(fixture.requests.contains { $0.page.pageSize == 1 })
        viewport.close()
    }

    func testHeldOldAuthorityProofFailureCannotRetireAcceptedReplacement() async {
        let fixture = DiscoveryViewportFixture(), viewport = DiscoveryCatalogViewport<DiscoveryViewportRow>()
        _ = await viewport.load(context: "owner", query: "", archive: .active, read: fixture.read)
        for _ in 0..<6 { viewport.window?.visibleTaskID = viewport.items.last?.id; await viewport.next() }
        fixture.failure = .requestFailed(404, "Missing", rawBody: #"{"code":"paging_resource_not_found"}"#)
        fixture.holdProof = true; fixture.proofFailure = .requestFailed(503, "Unconfirmed old proof")
        let old = Task { await viewport.previous() }
        guard await entered(fixture) else { fixture.release(); old.cancel(); return }
        fixture.failure = nil; fixture.proofFailure = nil; fixture.labels = "New accepted"; fixture.archiveCount = 37
        _ = await viewport.refresh()
        let accepted = viewport.window
        accepted?.visibleTaskID = 201; accepted?.pinnedTaskIDs = [201]
        fixture.release(); await old.value
        XCTAssertTrue(viewport.window === accepted); XCTAssertFalse(viewport.hasLostAuthority); XCTAssertNil(viewport.errorMessage)
        XCTAssertEqual(viewport.items.first?.name, "New accepted"); XCTAssertEqual(viewport.counts?.archivedCount, 37)
        XCTAssertEqual(viewport.window?.visibleTaskID, 201); XCTAssertEqual(viewport.window?.pinnedTaskIDs, [201])
        XCTAssertTrue(fixture.requests.contains { $0.page.pageSize == 1 })
        viewport.close()
    }

    private func traverse(_ viewport: DiscoveryCatalogViewport<DiscoveryViewportRow>) async {
        for _ in 0..<22 {
            viewport.window?.visibleTaskID = viewport.items.last?.id; await viewport.next()
            XCTAssertLessThanOrEqual(viewport.items.count, 300)
        }
        XCTAssertEqual(viewport.items.last?.id, 1_000)
        for _ in 0..<22 {
            viewport.window?.visibleTaskID = viewport.items.first?.id; await viewport.previous()
            XCTAssertLessThanOrEqual(viewport.items.count, 300)
        }
        XCTAssertEqual(viewport.items.first?.id, 1)
    }

    private func entered(_ fixture: DiscoveryViewportFixture) async -> Bool {
        for _ in 0..<2_000 { if fixture.held != nil { return true }; await Task.yield() }
        XCTFail("Bounded held request did not enter"); return false
    }
}

nonisolated private struct DiscoveryViewportRow: Decodable, Identifiable, Sendable {
    let id: Int
    let name: String
}

@MainActor private final class DiscoveryViewportFixture {
    struct Request { let query: String; let archive: DiscoveryArchive; let page: BoardPageRequest }
    var requests: [Request] = []
    var labels = "Server row", version = "one", archiveCount = 17
    var pageLength = 50
    var holdNext = false, holdProof = false, returnOnlyFirstPage = false, missingAnchors = false
    var held: CheckedContinuation<Void, Never>?
    var failure: APIError?, proofFailure: APIError?, heldFailure: APIError?

    func read(query: String, archive: DiscoveryArchive, page: BoardPageRequest) async throws -> DiscoveryPage<DiscoveryViewportRow> {
        requests.append(Request(query: query, archive: archive, page: page))
        if page.pageSize == 1 {
            let error = proofFailure
            if holdProof { holdProof = false; await withCheckedContinuation { held = $0 } }
            if let error { throw error }
        }
        if missingAnchors, page.anchorID != nil || page.beforeID != nil {
            throw APIError.requestFailed(404, "Missing", rawBody: #"{"code":"paging_resource_not_found"}"#)
        }
        if let failure { throw failure }
        let before = page.beforeID
        let start = before.map { max(1, $0 - page.pageSize) } ?? page.cursor.flatMap(Int.init).map { $0 + 1 } ?? page.anchorID ?? 1
        let end = before.map { $0 - 1 } ?? min(1_000, start + min(page.pageSize, pageLength) - 1)
        let rows = start <= end ? Array(start...end).map { DiscoveryViewportRow(id: $0, name: labels) } : []
        let cursor = returnOnlyFirstPage ? nil : before != nil ? (start > 1 ? String(start) : nil) : (end < 1_000 ? String(end) : nil)
        let result = DiscoveryPage(items: rows, nextCursor: cursor, collectionVersion: version, totalCount: page.cursor == nil ? 1_000 : nil,
            counts: page.cursor == nil ? DiscoveryCounts(activeCount: 1_000, archivedCount: archiveCount) : nil,
            isAnchoredWindow: page.anchorID != nil || page.beforeID != nil)
        if holdNext {
            let error = heldFailure
            holdNext = false; await withCheckedContinuation { held = $0 }
            if let error { throw error }
        }
        return result
    }
    func release() { held?.resume(); held = nil }
}
