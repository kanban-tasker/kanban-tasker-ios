import XCTest
@testable import KanbanTasker

@MainActor
final class AgendaListItemWindowTests: XCTestCase {
    func testListItemsRemainBoundedAndReachableWithIndependentTaskIdentity() async {
        let fixture = ListAgendaWindowFixture()
        let list = AgendaListItemWindow(readPage: fixture.read)
        let task = AgendaTaskWindow { _ in
            var row = KanbanTask.blank(boardId: 3, columnName: "Open")
            row.id = 1
            row.workspaceId = 99
            return CollectionPageResponse(items: [row], nextCursor: nil, collectionVersion: "task-owner",
                                          totalCount: 1, isAnchoredWindow: false)
        }
        let listAccepted = await list.refresh(), taskAccepted = await task.refresh()
        XCTAssertTrue(listAccepted)
        XCTAssertTrue(taskAccepted)
        for reverse in [false, true, false] {
            var seen = Set(list.items.map(\.id))
            var gestures = 0
            while reverse ? list.hasEarlier : list.hasMore {
                gestures += 1
                guard gestures < 100 else { XCTFail("List window did not progress"); return }
                list.visibleTaskID = reverse ? list.items.prefix(6).last?.id : list.items.suffix(10).first?.id
                if reverse { await list.loadPrevious() } else { await list.loadNext() }
                XCTAssertLessThanOrEqual(list.items.count, 300)
                XCTAssertNil(list.errorMessage)
                seen.formUnion(list.items.map(\.id))
            }
            XCTAssertEqual(seen.count, 1_000)
            XCTAssertEqual(list.totalCount, 1_000)
        }
        XCTAssertEqual(task.items.map(\.id), [1])
        XCTAssertEqual(task.collectionVersion, "task-owner")
        list.close()
        XCTAssertEqual(task.items.map(\.id), [1], "Closing a list owner cannot clear the same task integer identity")
        task.close()
    }

    func testHeldListReadRespectsLatestDraftPinAndDisposedOwner() async {
        let fixture = ListAgendaWindowFixture()
        var hold = false
        var continuation: CheckedContinuation<Void, Never>?
        let window = AgendaListItemWindow { request in
            if hold {
                hold = false
                await withCheckedContinuation { continuation = $0 }
            }
            return try await fixture.read(request)
        }
        await window.refresh()
        for _ in 0..<5 {
            window.visibleTaskID = window.items.last?.id
            await window.loadNext()
        }
        let retained = window.items
        hold = true
        let held = Task { await window.loadNext() }
        guard await waitForHold({ continuation != nil }) else { held.cancel(); window.close(); return }
        window.pinnedTaskIDs = [retained[5].id]
        window.visibleTaskID = retained[30].id
        continuation?.resume()
        await held.value
        XCTAssertEqual(window.items, retained, "A draft acquired during the await cannot be evicted")
        XCTAssertNotNil(window.errorMessage)
        continuation = nil
        hold = true
        let refresh = Task { await window.refresh() }
        guard await waitForHold({ continuation != nil }) else { refresh.cancel(); window.close(); return }
        window.close()
        continuation?.resume()
        let accepted = await refresh.value
        XCTAssertFalse(accepted)
        XCTAssertTrue(window.items.isEmpty)
        XCTAssertNil(window.collectionVersion)
    }

    private func waitForHold(_ condition: () -> Bool) async -> Bool {
        let deadline = ContinuousClock.now + .seconds(3)
        while !condition(), ContinuousClock.now < deadline { await Task.yield() }
        guard condition() else { XCTFail("Expected held list read did not arrive within three seconds"); return false }
        return true
    }
}

@MainActor
private final class ListAgendaWindowFixture {
    private let rows: [TaskListItem] = (1...1_000).map { id in
        var item = TaskListItem.blank(listId: 2)
        item.id = id
        item.workspaceId = 1
        item.title = "List entry \(id)"
        return item
    }

    func read(_ request: BoardPageRequest) async throws -> CollectionPageResponse<TaskListItem> {
        if let before = request.beforeID {
            let end = before - 1, start = max(0, end - request.pageSize)
            return CollectionPageResponse(items: Array(rows[start..<end]), nextCursor: start > 0 ? "older" : nil,
                collectionVersion: "list-owner", totalCount: rows.count, isAnchoredWindow: true)
        }
        let start = request.cursor.flatMap(Int.init) ?? request.anchorID.map { $0 - 1 } ?? 0
        let end = min(rows.count, start + request.pageSize)
        return CollectionPageResponse(items: Array(rows[start..<end]), nextCursor: end < rows.count ? String(end) : nil,
            collectionVersion: "list-owner", totalCount: request.cursor == nil ? rows.count : nil,
            isAnchoredWindow: request.anchorID != nil)
    }
}
