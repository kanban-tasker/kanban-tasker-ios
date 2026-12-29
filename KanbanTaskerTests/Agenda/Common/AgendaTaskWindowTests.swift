import XCTest
@testable import KanbanTasker

@MainActor
final class AgendaTaskWindowTests: XCTestCase {
    func testShortPageTaskRefreshDoesNotReuseInlineColorsAtUnchangedCollectionVersion() async {
        let fixture = AgendaWindowFixture()
        fixture.tagColor = "#112233"
        let window = AgendaTaskWindow(readPage: fixture.read)
        _ = await window.refresh()
        for _ in 0..<5 { await window.loadNext() }
        let ids = window.items.map(\.id)
        window.visibleTaskID = ids.last
        window.pinnedTaskIDs = [ids.last!]

        fixture.tagColor = "#abcdef"
        fixture.pageLength = 20
        for _ in 0..<2 {
            let reads = fixture.requests.count
            let accepted = await window.refresh()
            XCTAssertFalse(accepted)
            XCTAssertEqual(fixture.requests.count - reads, PagedRefillPolicy.maximumReads)
            XCTAssertEqual(window.items.map(\.id), ids)
            XCTAssertEqual(window.errorMessage, PagedRefillPolicy.continuationMessage)
        }

        let accepted = await window.refresh()
        XCTAssertTrue(accepted)
        XCTAssertEqual(window.collectionVersion, "one")
        XCTAssertEqual(window.items.map(\.id), ids)
        XCTAssertEqual(window.restorationID, ids.last)
        XCTAssertTrue(window.items.allSatisfy { $0.tagDisplay?.first?.colorHex == "#abcdef" })
        XCTAssertNil(window.errorMessage)
        window.close()
    }

    func testShortPagesReuseOnlyAnUnchangedRevisionAndKeepForwardAccess() async {
        let fixture = AgendaWindowFixture()
        let window = AgendaTaskWindow(readPage: fixture.read)
        _ = await window.refresh()
        for _ in 0..<5 { await window.loadNext() }
        let rows = window.items.map(\.id)
        window.visibleTaskID = rows[250]
        window.pinnedTaskIDs = [rows[250]]
        fixture.pageLength = 1
        let before = fixture.requests.count
        let accepted = await window.refresh()
        XCTAssertTrue(accepted)
        XCTAssertEqual(fixture.requests.count - before, PagedRefillPolicy.maximumReads)
        XCTAssertEqual(window.items.map(\.id), rows)
        XCTAssertEqual(window.totalCount, 10_000)
        XCTAssertEqual(window.restorationID, rows[250])
        XCTAssertTrue(window.hasMore)
        XCTAssertNil(window.errorMessage)
        fixture.pageLength = 20
        await window.loadNext()
        XCTAssertGreaterThan(window.items.last!.id, rows.last!)
        XCTAssertTrue(window.items.contains { $0.id == rows[250] })
    }

    func testChangedRevisionShortRefillResumesRatherThanRestartingOrDroppingDraft() async {
        let fixture = AgendaWindowFixture()
        let window = AgendaTaskWindow(readPage: fixture.read)
        _ = await window.refresh()
        for _ in 0..<5 { await window.loadNext() }
        let rows = window.items.map(\.id)
        window.visibleTaskID = rows.last
        window.pinnedTaskIDs = [rows.last!]
        fixture.revision = "two"
        fixture.pageLength = 20
        for _ in 0..<2 {
            let before = fixture.requests.count
            let accepted = await window.refresh()
            XCTAssertFalse(accepted)
            XCTAssertEqual(fixture.requests.count - before, PagedRefillPolicy.maximumReads)
            XCTAssertEqual(window.items.map(\.id), rows)
            XCTAssertEqual(window.collectionVersion, "one")
            XCTAssertEqual(window.errorMessage, PagedRefillPolicy.continuationMessage)
            XCTAssertFalse(window.isLoading)
            XCTAssertFalse(window.authorityDenied)
        }
        let before = fixture.requests.count
        let accepted = await window.refresh()
        XCTAssertTrue(accepted)
        XCTAssertEqual(fixture.requests.count - before, 3)
        XCTAssertEqual(window.items.map(\.id), rows)
        XCTAssertEqual(window.collectionVersion, "two")
        XCTAssertEqual(window.restorationID, rows.last)
        XCTAssertEqual(window.pinnedTaskIDs, [rows.last!])
        XCTAssertNil(window.errorMessage)
        await window.loadNext()
        XCTAssertEqual(window.items.last?.id, 320)
    }

    func testAnchorOnlyContinuationRejectsFalseProgressButAcceptsEnd() async {
        for claimsMore in [true, false] {
            let fixture = AgendaWindowFixture()
            let window = AgendaTaskWindow(readPage: fixture.read)
            _ = await window.refresh()
            let rows = window.items.map(\.id)
            window.invalidateAcknowledgedCatalogRead()
            fixture.pageOverride = { _ in
                CollectionPageResponse(items: [fixture.rows[49]], nextCursor: claimsMore ? "phantom" : nil,
                    collectionVersion: "one", totalCount: 10_000, isAnchoredWindow: true)
            }
            let before = fixture.requests.count
            await window.loadNext()
            XCTAssertEqual(fixture.requests.count - before, 1)
            XCTAssertEqual(window.items.map(\.id), rows)
            XCTAssertEqual(window.errorMessage != nil, claimsMore)
            XCTAssertEqual(window.hasMore, claimsMore)
        }
    }

    func testManyRefreshesCoalesceBehindHeldContinuationAndUseLatestViewport() async {
        let fixture = AgendaWindowFixture()
        var holdNext = false
        var continuation: CheckedContinuation<Void, Never>?
        let window = AgendaTaskWindow { request in
            if holdNext {
                holdNext = false
                await withCheckedContinuation { continuation = $0 }
            }
            return try await fixture.read(request)
        }
        await expectRefresh(window, accepted: true)
        let reads = fixture.requests.count
        holdNext = true
        let held = Task { await window.loadNext() }
        while continuation == nil { await Task.yield() }
        var refreshStarts = 0
        let refreshes = (0..<20).map { _ in Task {
            refreshStarts += 1
            return await window.refresh()
        } }
        while refreshStarts < refreshes.count { await Task.yield() }
        await window.loadNext()
        XCTAssertEqual(fixture.requests.count, reads, "Queued refresh does not start concurrent reads")
        window.visibleTaskID = fixture.rows[30].id
        window.pinnedTaskIDs = [fixture.rows[5].id]
        var publications: [Int?] = []
        window.willPublishViewport = { publications.append($0) }
        continuation?.resume()
        await held.value
        for refresh in refreshes {
            let accepted = await refresh.value
            XCTAssertTrue(accepted)
        }
        XCTAssertEqual(fixture.requests.count - reads, 3, "One continuation plus one two-page refresh")
        XCTAssertEqual(window.items.map(\.id), Array(fixture.rows.prefix(100).map(\.id)))
        XCTAssertEqual(window.restorationID, fixture.rows[30].id)
        XCTAssertEqual(publications, [fixture.rows[30].id, fixture.rows[30].id])
        XCTAssertEqual(window.pinnedTaskIDs, [fixture.rows[5].id])
        XCTAssertFalse(window.isLoading)
        XCTAssertNil(window.failureStatusCode)
        XCTAssertFalse(window.authorityDenied)
        window.willPublishViewport = nil
        window.close()
    }

    func testRefreshOutcomeSeparatesTransientFailureDenialAndDisposedQueue() async {
        let fixture = AgendaWindowFixture()
        let window = AgendaTaskWindow(readPage: fixture.read)
        await expectRefresh(window, accepted: true)
        let retained = window.items.map(\.id)
        fixture.failure = APIError.requestFailed(503, "Unavailable")
        await expectRefresh(window, accepted: false)
        XCTAssertEqual(window.failureStatusCode, 503)
        XCTAssertFalse(window.authorityDenied)
        XCTAssertEqual(window.items.map(\.id), retained)
        fixture.failure = APIError.requestFailed(403, "Unavailable")
        await expectRefresh(window, accepted: false)
        XCTAssertEqual(window.failureStatusCode, 403)
        XCTAssertTrue(window.authorityDenied)
        XCTAssertTrue(window.items.isEmpty)

        var holdNext = false
        var continuation: CheckedContinuation<Void, Never>?
        fixture.failure = nil
        let disposed = AgendaTaskWindow { request in
            if holdNext {
                holdNext = false
                await withCheckedContinuation { continuation = $0 }
            }
            return try await fixture.read(request)
        }
        await expectRefresh(disposed, accepted: true)
        holdNext = true
        let held = Task { await disposed.loadNext() }
        while continuation == nil { await Task.yield() }
        var started = false
        let queued = Task { started = true; return await disposed.refresh() }
        while !started { await Task.yield() }
        let reads = fixture.requests.count
        disposed.close()
        let accepted = await queued.value
        XCTAssertFalse(accepted, "Disposal wakes and rejects queued refresh without awaiting late I/O")
        XCTAssertEqual(fixture.requests.count, reads)
        continuation?.resume()
        await held.value
        XCTAssertEqual(fixture.requests.count, reads + 1)
        XCTAssertTrue(disposed.items.isEmpty)
        XCTAssertNil(disposed.collectionVersion)
        XCTAssertNil(disposed.failureStatusCode)
        XCTAssertFalse(disposed.authorityDenied)
        await expectRefresh(disposed, accepted: false)
    }

    private func expectRefresh(_ window: AgendaTaskWindow, accepted: Bool,
                               file: StaticString = #filePath, line: UInt = #line) async {
        let result = await window.refresh()
        XCTAssertEqual(result, accepted, file: file, line: line)
    }

    func testQueuedRefreshPreservesPinAcquiredDuringHeldContinuation() async {
        let fixture = AgendaWindowFixture()
        var holdNext = false
        var continuation: CheckedContinuation<Void, Never>?
        let window = AgendaTaskWindow { request in
            if holdNext {
                holdNext = false
                await withCheckedContinuation { continuation = $0 }
            }
            return try await fixture.read(request)
        }
        await expectRefresh(window, accepted: true)
        for _ in 0..<5 {
            window.visibleTaskID = window.items.last?.id
            await window.loadNext()
        }
        let retained = window.items.map(\.id), reads = fixture.requests.count
        holdNext = true
        let held = Task { await window.loadNext() }
        while continuation == nil { await Task.yield() }
        var started = false
        let queued = Task { started = true; return await window.refresh() }
        while !started { await Task.yield() }
        window.visibleTaskID = retained[30]
        window.pinnedTaskIDs = [retained[5]]
        var publications: [Int?] = []
        window.willPublishViewport = { publications.append($0) }
        continuation?.resume()
        await held.value
        let accepted = await queued.value
        XCTAssertTrue(accepted)
        XCTAssertEqual(fixture.requests.count - reads, 7)
        XCTAssertEqual(window.items.map(\.id), retained)
        XCTAssertEqual(window.pinnedTaskIDs, [retained[5]])
        XCTAssertEqual(window.restorationID, retained[30])
        XCTAssertEqual(publications, [retained[30]], "The unsafe continuation cannot publish")
        XCTAssertNil(window.errorMessage)
        window.willPublishViewport = nil
        window.close()
    }

    func testViewportCallbackSeesLatestOldRowsOnlyBeforeAcceptedPublication() async {
        let fixture = AgendaWindowFixture()
        let window = AgendaTaskWindow(readPage: fixture.read)
        await window.refresh()
        let retained = window.items.map(\.id)
        var publications: [Int?] = []
        window.willPublishViewport = { id in
            XCTAssertEqual(window.items.map(\.id), retained, "Geometry must be sampled before replacing rows")
            publications.append(id)
        }
        fixture.failure = APIError.requestFailed(503, "Unavailable")
        await window.loadNext()
        XCTAssertTrue(publications.isEmpty, "Failed reads do not schedule viewport restoration")
        fixture.failure = nil
        window.visibleTaskID = retained.last
        await window.loadNext()
        XCTAssertEqual(publications.count, 1)
        XCTAssertEqual(publications.first!, retained.last)
        XCTAssertEqual(window.restorationID, retained.last)
        window.willPublishViewport = nil
    }

    func testRefreshedTailRemainsReversibleWithoutSkippingRows() async {
        let fixture = AgendaWindowFixture(permuted: true)
        let window = AgendaTaskWindow(readPage: fixture.read)
        await window.refresh()
        var gestures = 0
        while window.hasMore {
            gestures += 1
            guard gestures < 500 else { XCTFail("Window did not reach the tail"); return }
            window.visibleTaskID = window.items.suffix(10).first?.id
            await window.loadNext()
        }
        let tail = window.items.map(\.id), visible = window.visibleTaskID
        let reads = fixture.requests.count
        await window.refresh()
        XCTAssertEqual(window.items.map(\.id), tail)
        XCTAssertEqual(window.restorationID, visible)
        XCTAssertEqual(fixture.requests.count - reads, 6)
        XCTAssertFalse(window.hasMore)
        XCTAssertTrue(window.hasEarlier)

        window.visibleTaskID = window.items.prefix(6).last?.id
        await window.loadPrevious()
        XCTAssertEqual(window.items.map(\.id), Array(fixture.rows[9_650..<9_950].map(\.id)))
        XCTAssertTrue(window.hasMore)
        window.visibleTaskID = window.items.suffix(10).first?.id
        let forwardRead = fixture.requests.count
        await window.loadNext()
        XCTAssertNil(fixture.requests[forwardRead].cursor)
        XCTAssertEqual(fixture.requests[forwardRead].anchorID, fixture.rows[9_949].id)
        XCTAssertEqual(window.items.map(\.id), Array(fixture.rows[9_699..<9_999].map(\.id)))
        window.visibleTaskID = window.items.suffix(10).first?.id
        await window.loadNext()
        XCTAssertEqual(window.items.map(\.id), tail)
        XCTAssertFalse(window.hasMore)
        XCTAssertNil(window.errorMessage)
        window.close()
    }

    func testTenThousandServerOrderedRowsRemainReachableInBothDirections() async {
        for permuted in [false, true] {
            let fixture = AgendaWindowFixture(permuted: permuted)
            let window = AgendaTaskWindow(readPage: fixture.read)
            await window.refresh()
            for reverse in [false, true, false] {
                var seen = Set(window.items.map(\.id)), gestures = 0
                while reverse ? window.hasEarlier : window.hasMore {
                    gestures += 1
                    guard gestures < 500 else { XCTFail("Window did not progress"); break }
                    window.visibleTaskID = reverse ? window.items.prefix(6).last?.id : window.items.suffix(10).first?.id
                    let visible = window.visibleTaskID
                    if reverse { await window.loadPrevious() } else { await window.loadNext() }
                    XCTAssertLessThanOrEqual(window.items.count, 300)
                    XCTAssertNil(window.errorMessage)
                    XCTAssertTrue(window.items.contains { $0.id == visible })
                    seen.formUnion(window.items.map(\.id))
                    let offsets = window.items.map { fixture.indices[$0.id]! }
                    XCTAssertTrue(zip(offsets, offsets.dropFirst()).allSatisfy { $0.1 == $0.0 + 1 })
                }
                XCTAssertEqual(seen.count, 10_000)
                XCTAssertEqual(window.totalCount, 10_000)
                XCTAssertEqual(reverse ? window.items.first?.id : window.items.last?.id,
                               reverse ? fixture.rows.first?.id : fixture.rows.last?.id)
            }
            XCTAssertTrue(fixture.requests.contains { $0.beforeID != nil })
            XCTAssertTrue(fixture.requests.contains { $0.cursor != nil && $0.anchorID != nil })
            window.close()
        }
    }

    func testRevisionRecoveryRetainsWindowAndVisibleIdentityWithBoundedReads() async {
        let fixture = AgendaWindowFixture()
        let window = AgendaTaskWindow(readPage: fixture.read)
        await window.refresh()
        for _ in 0..<8 { window.visibleTaskID = window.items.suffix(10).first?.id; await window.loadNext() }
        let retained = window.items.map(\.id), visible = window.visibleTaskID
        fixture.revision = "two"
        let reads = fixture.requests.count
        await window.loadNext()
        XCTAssertEqual(window.items.map(\.id), retained)
        XCTAssertEqual(window.restorationID, visible)
        XCTAssertEqual(window.collectionVersion, "two")
        XCTAssertLessThanOrEqual(fixture.requests.count - reads, 7)
        XCTAssertEqual(fixture.requests[reads + 1].anchorID, retained.first)
        XCTAssertNil(window.errorMessage)
    }

    func testMissingAnchorMakesOneBoundedUnanchoredAuthorityRead() async {
        let fixture = AgendaWindowFixture()
        let window = AgendaTaskWindow(readPage: fixture.read)
        await window.refresh()
        for _ in 0..<8 { window.visibleTaskID = window.items.last?.id; await window.loadNext() }
        fixture.missingAnchors = true
        let reads = fixture.requests.count
        window.visibleTaskID = window.items.prefix(6).last?.id
        await window.loadPrevious()
        XCTAssertEqual(fixture.requests.count - reads, 2)
        XCTAssertNil(fixture.requests.last?.anchorID)
        XCTAssertNil(fixture.requests.last?.beforeID)
        XCTAssertNil(fixture.requests.last?.cursor)
        XCTAssertEqual(window.items.count, 50)
        XCTAssertNil(window.errorMessage)
        fixture.failure = APIError.requestFailed(404, "Unavailable")
        await window.refresh()
        XCTAssertTrue(window.items.isEmpty)
        XCTAssertNil(window.collectionVersion)
        XCTAssertNotNil(window.errorMessage)
    }

    func testTransientAndCooldownKeepUsableRowsWithoutReadLoop() async {
        let fixture = AgendaWindowFixture()
        var now = Date(timeIntervalSince1970: 1000)
        let window = AgendaTaskWindow(readPage: fixture.read, now: { now })
        await window.refresh()
        let retained = window.items.map(\.id)
        fixture.failure = APIError.requestFailed(503, "Unavailable")
        await window.loadNext()
        XCTAssertEqual(window.items.map(\.id), retained)
        fixture.failure = APIError.requestFailed(429, "Cooldown")
        let reads = fixture.requests.count
        await window.refresh(); await window.refresh(); await window.loadNext(); await window.loadPrevious()
        XCTAssertEqual(fixture.requests.count - reads, 1)
        XCTAssertEqual(window.items.map(\.id), retained)
        XCTAssertEqual(window.retryAt, now.addingTimeInterval(60))
        now = now.addingTimeInterval(61)
        fixture.failure = nil
        await window.refresh()
        XCTAssertNil(window.errorMessage)
        XCTAssertNil(window.retryAt)
    }

    func testPinnedAndVisibleRowsCannotBeEvicted() async {
        let fixture = AgendaWindowFixture()
        let window = AgendaTaskWindow(readPage: fixture.read)
        await window.refresh()
        for _ in 0..<5 { window.visibleTaskID = window.items.last?.id; await window.loadNext() }
        let retained = window.items.map(\.id), reads = fixture.requests.count
        window.visibleTaskID = window.items.first?.id
        await window.loadNext()
        XCTAssertEqual(fixture.requests.count, reads)
        window.visibleTaskID = window.items.last?.id
        window.pinnedTaskIDs = [retained[0]]
        await window.loadNext()
        XCTAssertEqual(fixture.requests.count, reads)
        XCTAssertEqual(window.items.map(\.id), retained)
    }

    func testDeniedAndDisposedOwnersNeverPublishUsableCloudRows() async {
        for status in [401, 402, 403, 404] {
            let fixture = AgendaWindowFixture()
            let window = AgendaTaskWindow(readPage: fixture.read)
            await window.refresh()
            fixture.failure = APIError.requestFailed(status, "Unavailable")
            await window.loadNext()
            XCTAssertTrue(window.items.isEmpty)
            XCTAssertNil(window.collectionVersion)
            XCTAssertFalse(window.hasMore)
        }
        var continuation: CheckedContinuation<CollectionPageResponse<KanbanTask>, Never>?
        var reads = 0
        let window = AgendaTaskWindow { _ in
            reads += 1
            return await withCheckedContinuation { continuation = $0 }
        }
        var publications = 0
        window.willPublishViewport = { _ in publications += 1 }
        let held = Task { await window.refresh() }
        while continuation == nil { await Task.yield() }
        var secondStarted = false
        let coalesced = Task { secondStarted = true; return await window.refresh() }
        while !secondStarted { await Task.yield() }
        XCTAssertEqual(reads, 1)
        window.close()
        continuation?.resume(returning: CollectionPageResponse(items: [], nextCursor: nil,
            collectionVersion: "late", totalCount: 0, isAnchoredWindow: false))
        let firstAccepted = await held.value
        let secondAccepted = await coalesced.value
        XCTAssertFalse(firstAccepted)
        XCTAssertFalse(secondAccepted)
        XCTAssertTrue(window.items.isEmpty)
        XCTAssertNil(window.collectionVersion)
        XCTAssertFalse(window.isLoading)
        XCTAssertEqual(publications, 0, "Canceled/late reads cannot sample or restore a disposed viewport")
        await window.refresh()
        XCTAssertEqual(reads, 1)
    }
}

@MainActor
private final class AgendaWindowFixture {
    let rows: [KanbanTask]
    let indices: [Int: Int]
    var requests: [BoardPageRequest] = []
    var revision = "one"
    var missingAnchors = false
    var failure: Error?
    var pageLength = 50
    var tagColor: String?
    var pageOverride: ((BoardPageRequest) -> CollectionPageResponse<KanbanTask>)?
    private var issued: [String: (offset: Int, anchor: Int?, revision: String)] = [:]

    init(permuted: Bool = false) {
        var ids = Array(1...10_000)
        if permuted { ids.sort { ($0 * 7919 % 10_000) < ($1 * 7919 % 10_000) } }
        rows = ids.map { id in
            var task = KanbanTask.blank(boardId: 3, columnName: "Open")
            task.id = id
            task.workspaceId = 1
            return task
        }
        indices = Dictionary(uniqueKeysWithValues: ids.enumerated().map { ($0.element, $0.offset) })
    }

    func read(_ request: BoardPageRequest) async throws -> CollectionPageResponse<KanbanTask> {
        requests.append(request)
        if let failure { throw failure }
        if let pageOverride { return pageOverride(request) }
        if missingAnchors && (request.anchorID != nil || request.beforeID != nil) {
            throw APIError.requestFailed(404, "Unavailable", rawBody: "{\"code\":\"paging_resource_not_found\"}")
        }
        if let before = request.beforeID {
            let end = indices[before]!, start = max(0, end - request.pageSize)
            return CollectionPageResponse(items: Array(rows[start..<end]), nextCursor: start > 0 ? "older" : nil,
                collectionVersion: revision, totalCount: rows.count, isAnchoredWindow: true)
        }
        var start = request.anchorID.flatMap { indices[$0] } ?? 0
        if let cursor = request.cursor {
            let position = issued[cursor]!
            XCTAssertEqual(position.anchor, request.anchorID)
            if position.revision != revision {
                throw APIError.requestFailed(409, "Changed", rawBody: "{\"code\":\"paging_collection_changed\"}")
            }
            start = position.offset
        }
        let end = min(rows.count, start + min(pageLength, request.pageSize))
        let cursor = end < rows.count ? "next-\(requests.count)" : nil
        if let cursor { issued[cursor] = (end, request.anchorID, revision) }
        let items = rows[start..<end].map { row in
            var task = row
            if let tagColor {
                task.tags = "Exact"
                task.tagDisplay = [TagDisplay(workspaceId: 1, rawName: "Exact", tagId: 3,
                                               name: "Exact", colorHex: tagColor)]
            }
            return task
        }
        return CollectionPageResponse(items: items, nextCursor: cursor, collectionVersion: revision,
            totalCount: request.cursor == nil ? rows.count : nil, isAnchoredWindow: request.anchorID != nil)
    }
}
