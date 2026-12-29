import XCTest
@testable import KanbanTasker

@MainActor
final class FullCollectionAPITests: XCTestCase {
    func testBoardCollectionRetainsFullEditableMetadataAcrossCanonicalPages() async throws {
        let fullNotes = String(repeating: "Complete editable notes ", count: 30)
        URLProtocolMock.requestHandler = { @Sendable request in
            XCTAssertEqual(request.url?.path, "/api/v1/workspaces/7/boards")
            let query = URLComponents(url: request.url!, resolvingAgainstBaseURL: false)!.queryItems!
            XCTAssertEqual(query.first { $0.name == "pageSize" }?.value, "100")
            XCTAssertEqual(query.first { $0.name == "archive" }?.value, "all")
            XCTAssertEqual(query.first { $0.name == "includeMetadata" }?.value, "true")
            let cursor = query.first { $0.name == "cursor" }?.value
            if let cursor { XCTAssertEqual(cursor, "next") }
            let id = cursor == nil ? 1 : 2
            let next = cursor == nil ? #""next""# : "null"
            let body = """
            {"items":[{"id":\(id),"workspaceId":7,"name":"Board","notesPreview":"Preview",
            "metadata":{"id":\(id),"workspaceId":7,"name":"Board","notes":"\(fullNotes)"}}],
            "nextCursor":\(next),"collectionVersion":"v1"}
            """.data(using: .utf8)!
            return (HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!, body)
        }
        let rows = try await makeClient().getBoards(workspaceId: 7)
        XCTAssertEqual(rows.map(\.id), [1, 2])
        XCTAssertTrue(rows.allSatisfy { $0.notes == fullNotes })
    }

    func testMissingBoardMetadataCannotBePublishedAsEditableData() async throws {
        URLProtocolMock.requestHandler = { @Sendable request in
            let body = #"{"items":[{"id":1,"workspaceId":7,"name":"Board","notesPreview":"Not full notes"}],"nextCursor":null,"collectionVersion":"v1"}"#.data(using: .utf8)!
            return (HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!, body)
        }
        do {
            _ = try await makeClient().getBoards(workspaceId: 7)
            XCTFail("Missing full metadata must not become editable board data")
        } catch { }
    }

    func testConfiguredColumnsRetainFullEditableDetailsAcrossPages() async throws {
        URLProtocolMock.requestHandler = { @Sendable request in
            XCTAssertEqual(request.url?.path, "/api/v1/workspaces/7/boards/9/configured-columns")
            let query = URLComponents(url: request.url!, resolvingAgainstBaseURL: false)!.queryItems!
            XCTAssertEqual(query.first { $0.name == "pageSize" }?.value, "100")
            let cursor = query.first { $0.name == "cursor" }?.value
            if let cursor { XCTAssertEqual(cursor, "next") }
            let id = cursor == nil ? 1 : 2
            let next = cursor == nil ? #""next""# : "null"
            let body = """
            {"items":[{"id":\(id),"boardId":9,"name":"Column","position":\(id),
            "details":{"id":\(id),"boardId":9,"columnName":"Column","position":\(id),
            "maxTaskLimit":21,"width":320,"colorHex":"#abcdef","isArchive":true,
            "isCompleted":true,"isFuture":true}}],"nextCursor":\(next),"collectionVersion":"v1"}
            """.data(using: .utf8)!
            return (HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!, body)
        }
        let rows = try await makeClient().getColumns(boardId: 9, workspaceId: 7)
        XCTAssertEqual(rows.map(\.id), [1, 2])
        for row in rows {
            XCTAssertEqual(row.maxTaskLimit, 21)
            XCTAssertEqual(row.width, 320)
            XCTAssertEqual(row.colorHex, "#abcdef")
            XCTAssertEqual(row.isArchive, true)
            XCTAssertTrue(row.isCompleted)
            XCTAssertEqual(row.isFuture, true)
        }
    }

    func testListCollectionPreservesEditableMetadataAcrossCanonicalPages() async throws {
        let notes = String(repeating: "Full notes ", count: 50)
        URLProtocolMock.requestHandler = { @Sendable request in
            XCTAssertEqual(request.url?.path, "/api/v1/workspaces/7/lists")
            let query = URLComponents(url: request.url!, resolvingAgainstBaseURL: false)!.queryItems!
            XCTAssertEqual(query.first { $0.name == "pageSize" }?.value, "100")
            XCTAssertEqual(query.first { $0.name == "archive" }?.value, "all")
            XCTAssertEqual(query.first { $0.name == "includeMetadata" }?.value, "true")
            let cursor = query.first { $0.name == "cursor" }?.value
            if let cursor { XCTAssertEqual(cursor, "next") }
            let id = cursor == nil ? 1 : 2
            let next = cursor == nil ? #""next""# : "null"
            let body = """
            {"items":[{"id":\(id),"workspaceId":7,"name":"List","colorHex":"#abcdef","iconKey":"List","sortOrder":8,
            "metadata":{"id":\(id),"workspaceId":7,"name":"List","notes":"\(notes)","colorHex":"#abcdef","iconKey":"List","sortOrder":8}}],
            "nextCursor":\(next),"collectionVersion":"v1"}
            """.data(using: .utf8)!
            return (HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!, body)
        }
        let rows = try await makeClient().getLists(workspaceId: 7)
        XCTAssertEqual(rows.map(\.id), [1, 2])
        XCTAssertTrue(rows.allSatisfy { $0.notes == notes && $0.colorHex == "#abcdef" && $0.sortOrder == 8 })
    }

    func testListItemsUseCanonicalPagesAndPreserveFullNotesAndCompletion() async throws {
        URLProtocolMock.requestHandler = { @Sendable request in
            XCTAssertEqual(request.url?.path, "/api/v1/workspaces/7/lists/9/items")
            let query = URLComponents(url: request.url!, resolvingAgainstBaseURL: false)!.queryItems!
            XCTAssertEqual(query.first { $0.name == "pageSize" }?.value, "100")
            XCTAssertEqual(query.first { $0.name == "IncludeCompleted" }?.value, "true")
            let cursor = query.first { $0.name == "cursor" }?.value
            if let cursor { XCTAssertEqual(cursor, "next") }
            let id = cursor == nil ? 1 : 2
            let next = cursor == nil ? #""next""# : "null"
            let body = """
            {"items":[{"id":\(id),"listId":9,"title":"Item","notes":"Full notes",
            "isCompleted":true,"sortOrder":\(id),"recurrenceKind":"Weekly","recurrenceInterval":2}],
            "nextCursor":\(next),"collectionVersion":"v1"}
            """.data(using: .utf8)!
            return (HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!, body)
        }
        let rows = try await makeClient().getListItems(listId: 9,
            options: TaskListItemSearchOptions(includeCompleted: true), workspaceId: 7)
        XCTAssertEqual(rows.map(\.id), [1, 2])
        XCTAssertTrue(rows.allSatisfy { $0.notes == "Full notes" && $0.isCompleted && $0.recurrenceInterval == 2 })
    }

    func testTaskCollectionPreservesFullDescriptionAndCountsWithoutHydratingChildren() async throws {
        let description = String(repeating: "Full editable description ", count: 30)
        URLProtocolMock.requestHandler = { @Sendable request in
            XCTAssertEqual(request.url?.path, "/api/v1/workspaces/7/tasks")
            let query = URLComponents(url: request.url!, resolvingAgainstBaseURL: false)!.queryItems!
            XCTAssertEqual(query.first { $0.name == "pageSize" }?.value, "100")
            XCTAssertEqual(query.first { $0.name == "boardId" }?.value, "3")
            XCTAssertEqual(query.first { $0.name == "includeMetadata" }?.value, "true")
            let cursor = query.first { $0.name == "cursor" }?.value
            if let cursor { XCTAssertEqual(cursor, "next") }
            let id = cursor == nil ? 1 : 2
            let next = cursor == nil ? #""next""# : "null"
            let body = """
            {"items":[{"id":\(id),"boardId":3,"title":"Task","descriptionPreview":"Preview only",
            "category":"Review","positionKey":8,"isArchived":false,"stepCount":12,"completedStepCount":9,
            "metadata":{"id":\(id),"boardId":3,"title":"Task","description":"\(description)",
            "category":"Review","positionKey":8,"isArchived":false,"reminderOffsetMinutes":15,
            "recurrenceKind":"Weekly","recurrenceInterval":2}}],"nextCursor":\(next),"collectionVersion":"v1"}
            """.data(using: .utf8)!
            return (HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!, body)
        }
        let rows = try await makeClient().getTasks(options: TaskSearchOptions(boardId: 3), workspaceId: 7)
        XCTAssertEqual(rows.map(\.id), [1, 2])
        for row in rows {
            XCTAssertEqual(row.description, description)
            XCTAssertEqual(row.effectiveChecklistCount, 12)
            XCTAssertEqual(row.effectiveCompletedChecklistCount, 9)
            XCTAssertEqual(row.reminderOffsetMinutes, 15)
            XCTAssertEqual(row.recurrenceKind, "Weekly")
            XCTAssertTrue(row.steps?.isEmpty ?? true)
        }
    }

    func testTaskCollectionRejectsMissingOrForeignEditableMetadata() async throws {
        for metadata in ["null", #"{"id":1,"boardId":4,"title":"Task","description":"Foreign","category":"Review","positionKey":8}"#] {
            URLProtocolMock.requestHandler = { @Sendable request in
                let body = """
                {"items":[{"id":1,"boardId":3,"title":"Task","category":"Review","positionKey":8,
                "isArchived":false,"stepCount":0,"completedStepCount":0,"metadata":\(metadata)}],
                "nextCursor":null,"collectionVersion":"v1"}
                """.data(using: .utf8)!
                return (HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!, body)
            }
            do {
                _ = try await makeClient().getTasks(options: TaskSearchOptions(boardId: 3), workspaceId: 7)
                XCTFail("Invalid metadata cannot become editable task data")
            } catch { }
        }
    }

    func testTaskCatalogRejectsAnAnchoredSuffixEvenIfItHasNoContinuation() async throws {
        URLProtocolMock.requestHandler = { @Sendable request in
            let body = #"{"items":[],"nextCursor":null,"collectionVersion":"v1","isAnchoredWindow":true}"#.data(using: .utf8)!
            return (HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!, body)
        }
        do {
            _ = try await makeClient().getTasks(workspaceId: 7)
            XCTFail("An anchored suffix is not a complete catalog")
        } catch { }
    }

    func testCompleteCollectionRejectsEmptyNonterminalPageWithoutFollowingItsCursor() async throws {
        URLProtocolMock.requestHandler = { @Sendable request in
            let query = URLComponents(url: request.url!, resolvingAgainstBaseURL: false)?.queryItems ?? []
            XCTAssertNil(query.first { $0.name == "cursor" }, "An empty continuation must stop immediately")
            let body = #"{"items":[],"nextCursor":"fresh-but-empty","collectionVersion":"v1"}"#.data(using: .utf8)!
            return (HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!, body)
        }
        do {
            _ = try await makeClient().getTasks(workspaceId: 7)
            XCTFail("An empty nonterminal page must not keep bootstrap loading")
        } catch let error as APIError {
            XCTAssertEqual(error.statusCode, 502)
        }
    }

    func testCompleteCollectionAcceptsEmptyTerminalPage() async throws {
        URLProtocolMock.requestHandler = { @Sendable request in
            let body = #"{"items":[],"nextCursor":null,"collectionVersion":"v1"}"#.data(using: .utf8)!
            return (HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!, body)
        }
        let rows = try await makeClient().getTasks(workspaceId: 7)
        XCTAssertTrue(rows.isEmpty)
    }

    private func makeClient() -> KanbanAPIClient {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [URLProtocolMock.self]
        return KanbanAPIClient(baseURL: URL(string: "http://localhost:5002")!,
            authService: LocalDevAuthService(userName: "fixture@example.test"), session: URLSession(configuration: configuration))
    }
}
