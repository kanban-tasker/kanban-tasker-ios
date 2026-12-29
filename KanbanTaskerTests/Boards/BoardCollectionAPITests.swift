import XCTest
@testable import KanbanTasker

@MainActor
final class BoardCollectionAPITests: XCTestCase {
    func testConfiguredColumnsReadOneReversePageWithFullEditableDetails() async throws {
        var reads = 0
        URLProtocolMock.requestHandler = { request in
            reads += 1
            XCTAssertEqual(request.url?.path, "/api/v1/workspaces/7/boards/3/configured-columns")
            XCTAssertEqual(self.parameters(request)["beforeColumnId"], "200")
            XCTAssertEqual(self.parameters(request)["pageSize"], "50")
            return self.response(request, body: #"{"items":[{"id":9,"boardId":3,"name":"Review","position":8,"details":{"id":9,"boardId":3,"columnName":"Review","position":8,"maxTaskLimit":10,"isCompleted":false}}],"nextCursor":"earlier","collectionVersion":"original","totalCount":1000,"isAnchoredWindow":true}"#)
        }
        let page = try await makeClient().getConfiguredColumnPage(boardId: 3,
            page: BoardPageRequest(beforeID: 200), workspaceId: 7)
        XCTAssertEqual(reads, 1)
        XCTAssertEqual(page.items[0].maxTaskLimit, 10)
        XCTAssertEqual(page.collectionVersion, "original")
        XCTAssertTrue(page.isAnchoredWindow)
    }

    func testColumnWriteCarriesTheOriginalReadProofWithoutFetchingANewOne() async throws {
        var requests = 0
        URLProtocolMock.requestHandler = { request in
            requests += 1
            XCTAssertEqual(request.httpMethod, "POST")
            XCTAssertEqual(request.url?.path, "/api/v1/workspaces/7/boards/3/columns/write")
            let body = try JSONSerialization.jsonObject(with: requestBody(request)!) as! [String: Any]
            XCTAssertEqual(body["collectionVersion"] as? String, "original")
            XCTAssertEqual((body["column"] as? [String: Any])?["id"] as? Int, 9)
            return self.response(request, body: #"{"column":{"id":9,"boardId":3,"columnName":"Review","position":8,"maxTaskLimit":10,"isCompleted":false},"collectionVersion":"saved"}"#)
        }
        let column = KanbanColumn(id: 9, boardId: 3, columnName: "Review", position: 8,
            maxTaskLimit: 10, isCompleted: false)
        let receipt = try await makeClient().writeColumn(ColumnWriteRequest(column: column,
            collectionVersion: "original"), workspaceId: 7)
        XCTAssertEqual(receipt.collectionVersion, "saved")
        XCTAssertEqual(requests, 1)
    }

    func testColumnPositionsSendNeighborIntentsNotACompletePermutation() async throws {
        URLProtocolMock.requestHandler = { request in
            XCTAssertEqual(request.url?.path, "/api/v1/workspaces/7/boards/3/columns/positions")
            let body = try JSONSerialization.jsonObject(with: requestBody(request)!) as! [String: Any]
            XCTAssertEqual(body["collectionVersion"] as? String, "original")
            let move = (body["moves"] as! [[String: Any]])[0]
            XCTAssertEqual(move["columnId"] as? Int, 9)
            XCTAssertEqual(move["beforeColumnId"] as? Int, 8)
            XCTAssertNil(move["position"])
            return self.response(request, body: #"{"column":null,"collectionVersion":"saved"}"#)
        }
        _ = try await makeClient().positionColumns(boardId: 3,
            request: ColumnOrderRequest(collectionVersion: "original", moves: [
                ColumnOrderIntent(columnId: 9, beforeColumnId: 8, afterColumnId: nil)]), workspaceId: 7)
    }

    func testColumnRemoveUsesGuardedDeleteIntent() async throws {
        URLProtocolMock.requestHandler = { request in
            XCTAssertEqual(request.httpMethod, "POST")
            XCTAssertEqual(request.url?.path, "/api/v1/workspaces/7/boards/3/columns/9/remove")
            let body = try JSONSerialization.jsonObject(with: requestBody(request)!) as! [String: Any]
            XCTAssertEqual(body["deleteTasks"] as? Bool, true)
            XCTAssertEqual(body["collectionVersion"] as? String, "original")
            return self.response(request, body: #"{"column":null,"collectionVersion":"saved"}"#)
        }
        _ = try await makeClient().removeColumn(boardId: 3, columnId: 9,
            request: ColumnRemoveRequest(collectionVersion: "original", deleteTasks: true), workspaceId: 7)
    }

    func testTaskPageReadsOnlyOneScopedPageAndPreservesContinuation() async throws {
        var reads = 0
        URLProtocolMock.requestHandler = { request in
            reads += 1
            XCTAssertEqual(request.url?.path, "/api/v1/workspaces/7/tasks")
            let query = self.parameters(request)
            XCTAssertEqual(query["pageSize"], "50")
            XCTAssertEqual(query["boardId"], "3")
            XCTAssertEqual(query["effectiveColumnId"], "9")
            XCTAssertEqual(query["includeMetadata"], "true")
            XCTAssertEqual(query["includeArchived"], "false")
            XCTAssertEqual(query["query"], "fixture")
            return self.response(request, body: self.taskPage(cursor: "next", anchored: false))
        }
        let page = try await makeClient().getBoardTaskPage(boardId: 3, effectiveColumnId: 9,
            query: "fixture", page: BoardPageRequest(), workspaceId: 7)
        XCTAssertEqual(reads, 1)
        XCTAssertEqual(page.items.map(\.id), [42])
        XCTAssertEqual(page.items[0].description, "Complete description")
        XCTAssertEqual(page.items[0].effectiveChecklistCount, 2)
        XCTAssertEqual(page.nextCursor, "next")
        XCTAssertEqual(page.totalCount, 500)
        XCTAssertFalse(page.isAnchoredWindow)
    }

    func testTaskReverseSeekUsesRealIdentityAndKeepsAnchoredMeaning() async throws {
        URLProtocolMock.requestHandler = { request in
            let query = self.parameters(request)
            XCTAssertEqual(query["beforeTaskId"], "200")
            XCTAssertNil(query["cursor"])
            XCTAssertNil(query["anchorTaskId"])
            return self.response(request, body: self.taskPage(cursor: nil, anchored: true))
        }
        let page = try await makeClient().getBoardTaskPage(boardId: 3, effectiveColumnId: 9,
            query: nil, page: BoardPageRequest(beforeID: 200), workspaceId: 7)
        XCTAssertTrue(page.isAnchoredWindow)
    }

    func testColumnReverseSeekPreservesCountsAndConfiguredIdentity() async throws {
        URLProtocolMock.requestHandler = { request in
            XCTAssertEqual(request.url?.path, "/api/v1/workspaces/7/boards/3/effective-columns")
            let query = self.parameters(request)
            XCTAssertEqual(query["beforeColumnId"], "200")
            XCTAssertNil(query["cursor"])
            let body = ##"{"items":[{"id":9,"boardId":3,"name":"Review","groupKey":"review","position":8,"maxTaskLimit":0,"width":320,"colorHex":"#abcdef","isArchive":false,"isCompleted":false,"isFuture":false,"taskCount":500}],"nextCursor":"earlier","collectionVersion":"v1","totalCount":1000,"isAnchoredWindow":true,"boardColumnCounts":{"matchedTaskCount":2500}}"##
            return self.response(request, body: body)
        }
        let page = try await makeClient().getBoardColumnPage(boardId: 3, query: nil,
            page: BoardPageRequest(beforeID: 200), workspaceId: 7)
        XCTAssertEqual(page.items[0].id, 9)
        XCTAssertEqual(page.items[0].taskCount, 500)
        XCTAssertEqual(page.boardColumnCounts?.matchedTaskCount, 2500)
        XCTAssertEqual(page.nextCursor, "earlier")
    }

    func testInvalidSeekIsRejectedBeforeTransport() async throws {
        var reads = 0
        URLProtocolMock.requestHandler = { request in
            reads += 1
            return self.response(request, body: "{}")
        }
        for seek in [BoardPageRequest(pageSize: 101), BoardPageRequest(cursor: ""),
                     BoardPageRequest(anchorID: 0), BoardPageRequest(anchorID: 42, beforeID: 200)] {
            do {
                _ = try await makeClient().getBoardTaskPage(boardId: 3, effectiveColumnId: 9,
                    query: nil, page: seek, workspaceId: 7)
                XCTFail("Invalid seeks must not reach the backend")
            } catch { }
        }
        XCTAssertEqual(reads, 0)
    }

    func testAnchoredContinuationKeepsTheOriginalServerFilterBinding() async throws {
        URLProtocolMock.requestHandler = { request in
            let query = self.parameters(request)
            XCTAssertEqual(query["cursor"], "next")
            XCTAssertEqual(query["anchorTaskId"], "42")
            return self.response(request, body: self.taskPage(cursor: nil, anchored: true))
        }
        _ = try await makeClient().getBoardTaskPage(boardId: 3, effectiveColumnId: 9,
            query: nil, page: BoardPageRequest(cursor: "next", anchorID: 42), workspaceId: 7)
    }

    func testForeignMetadataAndRepeatedCursorCannotBecomeBoardRows() async throws {
        for body in [taskPage(cursor: "same", anchored: true),
                     taskPage(cursor: nil, anchored: false).replacingOccurrences(of: "\"boardId\":3", with: "\"boardId\":4")] {
            URLProtocolMock.requestHandler = { request in self.response(request, body: body) }
            do {
                _ = try await makeClient().getBoardTaskPage(boardId: 3, effectiveColumnId: 9,
                    query: nil, page: BoardPageRequest(cursor: "same"), workspaceId: 7)
                XCTFail("Foreign data and nonadvancing cursors must be rejected")
            } catch { }
        }
    }

    func testGuardedMoveCarriesRevisionAndDecodesRebalanceReceipt() async throws {
        URLProtocolMock.requestHandler = { request in
            XCTAssertEqual(request.url?.path, "/api/v1/workspaces/7/tasks/42/move")
            XCTAssertEqual(request.httpMethod, "POST")
            let body = try XCTUnwrap(JSONSerialization.jsonObject(with: XCTUnwrap(requestBody(request))) as? [String: Any])
            XCTAssertEqual(body["effectiveColumnId"] as? Int, 9)
            XCTAssertEqual(body["collectionVersion"] as? String, "v1")
            return self.response(request, body: #"{"task":{"id":42,"boardId":3,"title":"Task","category":"Review","positionKey":1000000},"affectedTasks":[],"clientMoveId":"move","collectionVersion":"v2","requiresColumnRefresh":true}"#)
        }
        let receipt = try await makeClient().moveTask(taskId: 42,
            request: MoveTaskRequest(category: "Review", clientMoveId: "move",
                collectionVersion: "v1", effectiveColumnId: 9), workspaceId: 7)
        XCTAssertTrue(receipt.requiresColumnRefresh)
        XCTAssertEqual(receipt.collectionVersion, "v2")
    }

    func testExplicitTaskSeekMustBeConfirmedByTheServer() async throws {
        URLProtocolMock.requestHandler = { request in
            self.response(request, body: self.taskPage(cursor: nil, anchored: false))
        }
        for seek in [BoardPageRequest(anchorID: 42), BoardPageRequest(beforeID: 200)] {
            do {
                _ = try await makeClient().getBoardTaskPage(boardId: 3, effectiveColumnId: 9,
                    query: nil, page: seek, workspaceId: 7)
                XCTFail("An ignored seek must not replace the current viewport")
            } catch { }
        }
    }

    func testActiveTaskPageRejectsArchivedRowsAndEmptyContinuation() async throws {
        let archived = taskPage(cursor: nil, anchored: false)
            .replacingOccurrences(of: "\"isArchived\":false", with: "\"isArchived\":true")
        let empty = #"{"items":[],"nextCursor":"next","collectionVersion":"v1","totalCount":500}"#
        for body in [archived, empty] {
            URLProtocolMock.requestHandler = { request in self.response(request, body: body) }
            do {
                _ = try await makeClient().getBoardTaskPage(boardId: 3, effectiveColumnId: 9,
                    query: nil, page: BoardPageRequest(), workspaceId: 7)
                XCTFail("Invalid active rows and nonadvancing empty pages must not publish")
            } catch { }
        }
    }

    func testFirstAndReverseColumnPagesRequireAuthoritativeCounts() async throws {
        let missingCounts = #"{"items":[],"nextCursor":null,"collectionVersion":"v1","totalCount":0,"isAnchoredWindow":true}"#
        URLProtocolMock.requestHandler = { request in self.response(request, body: missingCounts) }
        for seek in [BoardPageRequest(), BoardPageRequest(beforeID: 200)] {
            do {
                _ = try await makeClient().getBoardColumnPage(boardId: 3, query: nil,
                    page: seek, workspaceId: 7)
                XCTFail("A partial header response must not invent complete board counts")
            } catch { }
        }
    }

    func testNonRebalancedReceiptHasNoRecoveryRequirement() throws {
        let body = #"{"task":{"id":42,"boardId":3,"title":"Task","category":"Review","positionKey":8},"affectedTasks":[],"clientMoveId":"move"}"#
        let receipt = try JSONDecoder().decode(MoveTaskResult.self, from: Data(body.utf8))
        XCTAssertFalse(receipt.requiresColumnRefresh)
        XCTAssertNil(receipt.collectionVersion)
    }

    nonisolated private func taskPage(cursor: String?, anchored: Bool) -> String {
        let continuation = cursor.map { "\"\($0)\"" } ?? "null"
        return """
        {"items":[{"id":42,"boardId":3,"title":"Task","category":"Review","positionKey":8,
        "isArchived":false,"stepCount":2,"completedStepCount":1,
        "metadata":{"id":42,"boardId":3,"title":"Task","description":"Complete description","category":"Review","positionKey":8}}],
        "nextCursor":\(continuation),"collectionVersion":"v1","totalCount":500,"isAnchoredWindow":\(anchored)}
        """
    }

    nonisolated private func parameters(_ request: URLRequest) -> [String: String] {
        Dictionary(uniqueKeysWithValues: URLComponents(url: request.url!, resolvingAgainstBaseURL: false)!
            .queryItems!.map { ($0.name, $0.value ?? "") })
    }

    nonisolated private func response(_ request: URLRequest, body: String) -> (HTTPURLResponse, Data) {
        (HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!, Data(body.utf8))
    }

    private func makeClient() -> KanbanAPIClient {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [URLProtocolMock.self]
        return KanbanAPIClient(baseURL: URL(string: "http://localhost:5002")!,
            authService: LocalDevAuthService(userName: "fixture@example.test"),
            session: URLSession(configuration: configuration))
    }
}
