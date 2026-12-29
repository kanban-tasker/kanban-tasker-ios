import XCTest
@testable import KanbanTasker

@MainActor
final class TaskActivityWindowTests: XCTestCase {
    func testEveryAccessDenialHidesCachedActivity() async throws {
        for status in [401, 402, 403] {
            let fixture = ActivityWindowFixture(count: 80)
            let window = TaskActivityWindow(taskID: 42, read: fixture.read)
            try await window.refresh()
            fixture.error = APIError.requestFailed(status, "Denied")
            do { try await window.older(); XCTFail("Expected denial") } catch {}
            XCTAssertTrue(window.items.isEmpty)
            XCTAssertFalse(window.hasOlder)
            XCTAssertFalse(window.hasNewer)
            XCTAssertFalse(window.isLoading)
        }
    }

    func testEntireHistoryRemainsReachableInBothDirectionsWithOnlyOnePageRetained() async throws {
        let fixture = ActivityWindowFixture(count: 1_030)
        let window = TaskActivityWindow(taskID: 42, read: fixture.read)
        try await window.refresh()
        var seen = Set(window.items.map(\.id))
        while window.hasOlder && fixture.requests.count < 30 {
            try await window.older()
            seen.formUnion(window.items.map(\.id))
            XCTAssertLessThanOrEqual(window.items.count, 50)
        }
        XCTAssertEqual(seen, Set(1...1_030))
        XCTAssertEqual(window.items.last?.id, 1)
        seen = Set(window.items.map(\.id))
        while window.hasNewer && fixture.requests.count < 60 {
            try await window.newer()
            seen.formUnion(window.items.map(\.id))
            XCTAssertLessThanOrEqual(window.items.count, 50)
        }
        XCTAssertEqual(seen, Set(1...1_030))
        XCTAssertEqual(window.items.first?.id, 1_030)
        XCTAssertTrue(window.hasOlder)
        try await window.older()
        XCTAssertLessThan(window.items.first?.id ?? 1_030, 1_030)
        XCTAssertTrue(fixture.requests.allSatisfy { $0.pageSize <= 51 && $0.cursor == nil })
        XCTAssertTrue(fixture.requests.contains { $0.anchorID != nil })
        XCTAssertTrue(fixture.requests.contains { $0.beforeID != nil })
    }

    func testTransientFailureKeepsCurrentPageAndDeniedReadClearsIt() async throws {
        let fixture = ActivityWindowFixture(count: 80)
        let window = TaskActivityWindow(taskID: 42, read: fixture.read)
        try await window.refresh()
        let original = window.items
        fixture.error = APIError.requestFailed(503, "Unavailable")
        do { try await window.older(); XCTFail("Expected failure") } catch {}
        XCTAssertEqual(window.items, original)
        XCTAssertFalse(window.isLoading)
        fixture.error = APIError.requestFailed(403, "Denied")
        do { try await window.older(); XCTFail("Expected denial") } catch {}
        XCTAssertTrue(window.items.isEmpty)
        XCTAssertFalse(window.hasOlder)
        XCTAssertFalse(window.hasNewer)
    }

    func testForeignDuplicateOrUnsortedPageCannotReplaceUsableHistory() async throws {
        let fixture = ActivityWindowFixture(count: 80)
        let window = TaskActivityWindow(taskID: 42, read: fixture.read)
        try await window.refresh()
        let original = window.items
        for malformed in 1...3 {
            fixture.malformed = malformed
            do { try await window.older(); XCTFail("Expected invalid page") } catch {}
            XCTAssertEqual(window.items, original)
        }
    }

    func testLateReadCannotPublishAfterCloseAndNavigationIsSingleFlight() async throws {
        let fixture = ActivityWindowFixture(count: 80)
        let window = TaskActivityWindow(taskID: 42, read: fixture.read)
        try await window.refresh()
        fixture.hold = true
        let read = Task { try await window.older() }
        try await fixture.waitUntilHeld()
        try await window.older()
        XCTAssertEqual(fixture.requests.count, 2)
        window.close()
        fixture.release()
        do { try await read.value; XCTFail("Expected superseded read") } catch is CancellationError {} catch { XCTFail("\(error)") }
        XCTAssertTrue(window.items.isEmpty)
        XCTAssertFalse(window.isLoading)
    }

    func testAcknowledgedPostFromOlderPageStartsAtASafeNewestBoundary() async throws {
        let fixture = ActivityWindowFixture(count: 180)
        let window = TaskActivityWindow(taskID: 42, read: fixture.read)
        try await window.refresh()
        try await window.older()
        XCTAssertTrue(window.hasNewer)
        let saved = fixture.entry(id: 181)
        window.applySaved(saved, isNew: true)
        XCTAssertEqual(window.items.map(\.id), [181])
        XCTAssertFalse(window.hasNewer)
        XCTAssertTrue(window.hasOlder)
        fixture.rows.insert(saved, at: 0)
        try await window.older()
        XCTAssertEqual(window.items.map(\.id), Array((131...180).reversed()))
        XCTAssertEqual(fixture.requests.last?.anchorID, 181)
    }

    func testSavedMutationInvalidatesAnOlderReadAndRetainsEditedBody() async throws {
        let fixture = ActivityWindowFixture(count: 80)
        let window = TaskActivityWindow(taskID: 42, read: fixture.read)
        try await window.refresh()
        fixture.hold = true
        let read = Task { try await window.older() }
        try await fixture.waitUntilHeld()
        var saved = try XCTUnwrap(window.items.first)
        saved.body = "Acknowledged edit"
        window.applySaved(saved)
        fixture.release()
        do { try await read.value; XCTFail("Expected superseded read") } catch is CancellationError {} catch { XCTFail("\(error)") }
        XCTAssertEqual(window.items.first?.body, "Acknowledged edit")
        XCTAssertEqual(window.items.count, 50)
    }
}

@MainActor
private final class ActivityWindowFixture {
    var rows: [TaskActivityEntry] = []
    var requests: [BoardPageRequest] = []
    var error: APIError?
    var malformed = 0
    var hold = false
    private var continuation: CheckedContinuation<Void, Never>?

    init(count: Int) { rows = (1...count).reversed().map { entry(id: $0) } }

    func entry(id: Int) -> TaskActivityEntry {
        TaskActivityEntry(id: id, taskId: 42, authorUserProfileId: 1, authorDisplayName: "Fixture",
            body: "Entry \(id)", createdAt: Date(timeIntervalSince1970: Double(id / 3)), updatedAt: nil, deletedAt: nil)
    }

    func read(_ request: BoardPageRequest) async throws -> CollectionPageResponse<TaskActivityEntry> {
        requests.append(request)
        if hold { await withCheckedContinuation { continuation = $0 } }
        if let error { throw error }
        var offset = 0
        var end = min(rows.count, request.pageSize)
        var more: Bool
        if let before = request.beforeID {
            guard let index = rows.firstIndex(where: { $0.id == before }) else { throw APIError.requestFailed(404, "Missing") }
            offset = max(0, index - request.pageSize)
            end = index
            more = offset > 0
        } else {
            if let anchor = request.anchorID {
                guard let index = rows.firstIndex(where: { $0.id == anchor }) else { throw APIError.requestFailed(404, "Missing") }
                offset = index
                end = min(rows.count, offset + request.pageSize)
            }
            more = end < rows.count
        }
        var items = Array(rows[offset..<end])
        if malformed == 1, !items.isEmpty { items[0].taskId = 99 }
        if malformed == 2, items.count > 1 { items[1] = items[0] }
        if malformed == 3 { items.reverse() }
        return CollectionPageResponse(items: items, nextCursor: more ? "continuation" : nil,
            collectionVersion: "v1", totalCount: rows.count, isAnchoredWindow: request.anchorID != nil || request.beforeID != nil)
    }

    func waitUntilHeld() async throws {
        for _ in 0..<2_000 {
            if continuation != nil { return }
            try await Task.sleep(for: .milliseconds(1))
        }
        XCTFail("Controlled activity read did not start")
        throw CancellationError()
    }

    func release() { hold = false; continuation?.resume(); continuation = nil }
}
