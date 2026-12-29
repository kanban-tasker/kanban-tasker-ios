import XCTest
@testable import KanbanTasker

@MainActor
final class HostedListResponseLatencyTests: XCTestCase {
    func testSmallDestinationShowsReceiptBeforeHeldRefreshAndReadsAtMostTwoBuckets() async throws {
        let api = HostedListsFixture(); api.rowLimit = 12
        let model = configured(api), gate = ListConcurrentReadGate()
        defer { gate.release(); model.close() }
        await load(model, api: api)
        let destination = try XCTUnwrap(model.windows[.undated])
        let item = try XCTUnwrap(model.windows[.completed]?.items.first { $0.id == 6 })
        let reads = api.requests.count, catalogReads = api.catalogRequests.count
        let accepted = await model.toggle(item)
        XCTAssertTrue(accepted)
        XCTAssertEqual(destination.items.map(\.id), [5, 6, 11], "Use receipt SortOrder/ID; do not wait for all bucket pages")
        XCTAssertFalse(destination.items.first { $0.id == 6 }!.isCompleted)
        XCTAssertEqual(api.requests.count, reads, "Receipt presentation adds no lookup request")
        XCTAssertNil(model.openCount, "Totals still require authoritative reconciliation")

        var concurrent = 0, maximum = 0
        api.pageOverride = { _, page in
            guard page.pageSize == 50 else { return nil }
            concurrent += 1; maximum = max(maximum, concurrent)
            defer { concurrent -= 1 }
            await gate.hold()
            return nil
        }
        let refresh = Task { await self.load(model, api: api) }
        try await gate.waitUntilEntered()
        for _ in 0..<100 where maximum < 2 { try await Task.sleep(for: .milliseconds(5)) }
        XCTAssertEqual(maximum, 2, "Overlap exactly two reads, never fan out over six groups")
        XCTAssertTrue(model.windows[.undated] === destination, "Staged buckets publish atomically")
        XCTAssertTrue(destination.items.contains { $0.id == 6 && !$0.isCompleted })
        gate.release(); await refresh.value
        XCTAssertEqual(maximum, 2)
        XCTAssertEqual(api.requests.count - reads, 7, "Six buckets plus independent Today count; no extra reads")
        XCTAssertEqual(api.catalogRequests.count - catalogReads, 1, "Exact header only, no discovery round trip")
        XCTAssertEqual(model.openCount, 11)
        XCTAssertEqual(model.completedCount, 1)
        XCTAssertNil(model.errorMessage)
    }

    func testPartialDestinationDoesNotGuessUnloadedOrdering() async throws {
        let api = HostedListsFixture(), model = configured(api)
        defer { model.close() }
        await load(model, api: api)
        let destination = try XCTUnwrap(model.windows[.undated])
        XCTAssertTrue(destination.hasMore)
        let before = destination.items.map(\.id)
        let item = try XCTUnwrap(model.windows[.completed]?.items.first { $0.id == 6 })
        let accepted = await model.toggle(item)
        XCTAssertTrue(accepted)
        XCTAssertEqual(destination.items.map(\.id), before)
        await load(model, api: api)
        XCTAssertEqual(model.windows[.undated]?.items.prefix(3).map(\.id), [5, 6, 11])
        XCTAssertNil(model.errorMessage)
    }

    func testActiveSearchDefersNewMembershipToServer() async throws {
        let api = HostedListsFixture(); api.rowLimit = 12
        let model = configured(api)
        defer { model.close() }
        await load(model, api: api, query: "Item 6")
        let item = try XCTUnwrap(model.windows[.completed]?.items.first)
        let accepted = await model.toggle(item)
        XCTAssertTrue(accepted)
        XCTAssertTrue(model.windows[.undated]?.items.isEmpty == true)
        await load(model, api: api, query: "Item 6")
        XCTAssertEqual(model.windows[.undated]?.items.map(\.id), [6])
        XCTAssertNil(model.errorMessage)
    }

    func testFailedConcurrentBatchStopsWithoutPublishingOrExtraReads() async throws {
        for rateLimitedBucket in [HostedListBucket.pastDue, .today] {
            let api = HostedListsFixture(), model = configured(api), gate = HostedListsGate()
            defer { gate.release(); model.close() }
            await load(model, api: api)
            let old = try XCTUnwrap(model.windows[.undated]), total = model.openCount
            let reads = api.requests.count
            api.pageOverride = { query, page in
                guard page.pageSize == 50 else { return nil }
                if query.bucket == .pastDue {
                    throw APIError.requestFailed(rateLimitedBucket == .pastDue ? 429 : 409, "Retry later")
                }
                if query.bucket == .today {
                    await gate.hold()
                    if rateLimitedBucket == .today { throw APIError.requestFailed(429, "Retry later") }
                }
                return nil
            }
            let refresh = Task { await self.load(model, api: api) }
            try await gate.waitUntilEntered()
            XCTAssertTrue(model.windows[.undated] === old)
            gate.release(); await refresh.value
            XCTAssertEqual(api.requests.count - reads, 3, "Only independent Today and the first bounded pair")
            XCTAssertTrue(model.windows[.undated] === old)
            XCTAssertEqual(model.openCount, total)
            XCTAssertNotNil(model.retryAt)
            XCTAssertFalse(model.isLoading)
            let after = api.requests.count
            await load(model, api: api)
            XCTAssertEqual(api.requests.count, after, "Respect cooldown; no automatic retry loop")
        }
    }

    func testFullReceiptInsertionIsBoundedAndUsesStableServerTieBreak() async {
        var a = TaskListItem.blank(listId: 1); a.id = 1; a.sortOrder = 10
        var b = a; b.id = 3
        var middle = a; middle.id = 2
        let initial = [a, b]
        let window = AgendaListItemWindow(readPage: { _ in
            CollectionPageResponse(items: initial, nextCursor: nil, collectionVersion: "v1", totalCount: 2, isAnchoredWindow: false)
        })
        defer { window.close() }
        _ = await window.refresh()
        let compare: (TaskListItem, TaskListItem) -> Bool = { ($0.sortOrder, $0.id) < ($1.sortOrder, $1.id) }
        XCTAssertTrue(window.insertAcknowledgedCatalogItem(middle, orderedBefore: compare))
        XCTAssertEqual(window.items.map(\.id), [1, 2, 3])
        XCTAssertFalse(window.insertAcknowledgedCatalogItem(middle, orderedBefore: compare))
        XCTAssertEqual(window.totalCount, 3)
    }

    func testReceiptInsertionNeverExceedsRetainedWindowLimit() async {
        let rows = (1...300).map { id in
            var item = TaskListItem.blank(listId: 1); item.id = id; item.sortOrder = id
            return item
        }
        let window = AgendaListItemWindow(readPage: { page in
            let start = page.cursor.flatMap(Int.init) ?? 0
            let end = min(rows.count, start + page.pageSize)
            return CollectionPageResponse(items: Array(rows[start..<end]),
                nextCursor: end < rows.count ? String(end) : nil,
                collectionVersion: "v1", totalCount: rows.count, isAnchoredWindow: false)
        })
        defer { window.close() }
        _ = await window.refresh()
        for _ in 0..<5 { await window.loadNext() }
        XCTAssertEqual(window.items.count, 300)
        XCTAssertFalse(window.hasMore)
        var item = TaskListItem.blank(listId: 1); item.id = 301; item.sortOrder = 301
        XCTAssertFalse(window.insertAcknowledgedCatalogItem(item) { ($0.sortOrder, $0.id) < ($1.sortOrder, $1.id) })
        XCTAssertEqual(window.items.count, 300)
        XCTAssertEqual(window.totalCount, 300)
    }

    func testSecondReceiptSupersedesHeldRefreshWithoutSuppressingReplacement() async throws {
        let api = HostedListsFixture(); api.rowLimit = 12
        let model = configured(api), gate = HostedListsGate()
        defer { gate.release(); model.close() }
        await load(model, api: api)
        let item = try XCTUnwrap(model.windows[.completed]?.items.first { $0.id == 6 })
        let first = await model.toggle(item)
        XCTAssertTrue(first)
        api.version = "v2"
        api.pageOverride = { query, page in
            if query.bucket == .today, page.pageSize == 1 { await gate.hold() }
            return nil
        }
        let old = Task { await self.load(model, api: api) }
        try await gate.waitUntilEntered()
        let reopened = try XCTUnwrap(api.savedRows[6])
        let second = await model.toggle(reopened)
        XCTAssertTrue(second)
        XCTAssertFalse(model.isLoading, "An invalidated refresh cannot suppress its successor")
        api.version = "v3"; api.pageOverride = nil
        await load(model, api: api)
        let replacement = try XCTUnwrap(model.windows[.completed])
        XCTAssertEqual(model.openCount, 10)
        XCTAssertEqual(model.completedCount, 2)
        gate.release(); await old.value
        XCTAssertTrue(model.windows[.completed] === replacement)
        XCTAssertEqual(replacement.items.map(\.id), [6, 12])
        XCTAssertNil(model.errorMessage)
        XCTAssertFalse(model.isLoading)
        XCTAssertEqual(api.writes, 2)
    }

    private func configured(_ api: HostedListsFixture) -> HostedListsViewport {
        let model = HostedListsViewport()
        model.configure(api: api, workspaceID: 9, context: "latency", ensureOwner: {}, acknowledge: {})
        return model
    }
    private func load(_ model: HostedListsViewport, api: HostedListsFixture, query: String = "") async {
        if model.selected == nil { await model.loadCatalog(query: "", selectedID: 1) }
        await model.refreshItems(query: query, showCompleted: true, manual: false, date: api.date)
    }
}

/// Unlike the single-held-request fixture, this gate owns every concurrent
/// continuation and stays open after release so later bounded batches proceed.
@MainActor
private final class ListConcurrentReadGate {
    private var continuations: [CheckedContinuation<Void, Never>] = []
    private var entered = false
    private var released = false
    func hold() async {
        guard !released else { return }
        await withCheckedContinuation { continuation in
            continuations.append(continuation)
            entered = true
        }
    }
    func waitUntilEntered() async throws {
        let clock = ContinuousClock(), deadline = clock.now.advanced(by: .seconds(3))
        while !entered {
            guard clock.now < deadline else { throw NSError(domain: "ListConcurrentReadGate", code: 1) }
            try await Task.sleep(for: .milliseconds(1))
        }
    }
    func release() {
        released = true
        let waiting = continuations
        continuations = []
        waiting.forEach { $0.resume() }
    }
}
