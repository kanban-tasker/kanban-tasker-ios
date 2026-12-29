import XCTest
@testable import KanbanTasker

@MainActor
final class AgendaPagingAPITests: XCTestCase {
    func testNearestBeforeCarriesDuePriorityScopeAndFullCount() async throws {
        let recorder = AgendaRequestRecorder()
        URLProtocolMock.requestHandler = { @Sendable request in
            recorder.append(request.url!)
            return Self.response(request, body: request.url?.path == "/api/v1/paging/capabilities"
                ? Self.capabilities : Self.taskPage())
        }
        let page = try await makeClient().getAgendaTaskPage(section: .myPlate,
            query: AgendaPageQuery(scope: .current, workspaceID: 7, query: "needle", priority: "High", boardID: 3),
            page: BoardPageRequest(beforeID: 200))
        XCTAssertEqual(page.items.map(\.id), [42])
        XCTAssertEqual(page.totalCount, 10_000)
        XCTAssertEqual(page.nextCursor, "older")
        XCTAssertEqual(recorder.snapshot.count, 2)
        let parameters = Self.parameters(recorder.snapshot[1])
        XCTAssertEqual(parameters["scope"], "current")
        XCTAssertEqual(parameters["workspaceId"], "7")
        XCTAssertEqual(parameters["boardId"], "3")
        XCTAssertEqual(parameters["query"], "needle")
        XCTAssertEqual(parameters["priority"], "High")
        XCTAssertEqual(parameters["beforeTaskId"], "200")
        XCTAssertEqual(parameters["order"], "duePriority")
        XCTAssertEqual(parameters["pageSize"], "50")
        XCTAssertNil(parameters["anchorTaskId"])
        XCTAssertNil(parameters["cursor"])
    }

    func testAnchoredContinuationKeepsItsOriginalQueryWithoutCapabilityFanout() async throws {
        let recorder = AgendaRequestRecorder()
        URLProtocolMock.requestHandler = { @Sendable request in
            recorder.append(request.url!)
            return Self.response(request, body: Self.taskPage(cursor: "next", count: false))
        }
        let page = try await makeClient().getAgendaTaskPage(section: .todayDue,
            query: AgendaPageQuery(scope: .all, workspaceID: 7, date: Date(timeIntervalSince1970: 1_800_000_000)),
            page: BoardPageRequest(cursor: "owned", anchorID: 200))
        XCTAssertNil(page.totalCount)
        XCTAssertEqual(recorder.snapshot.count, 1)
        let parameters = Self.parameters(recorder.snapshot[0])
        XCTAssertEqual(parameters["scope"], "all")
        XCTAssertNil(parameters["workspaceId"])
        XCTAssertNotNil(parameters["date"])
        XCTAssertEqual(parameters["anchorTaskId"], "200")
        XCTAssertEqual(parameters["cursor"], "owned")
        XCTAssertEqual(parameters["order"], "duePriority")
    }

    func testInvalidSeekAndCurrentScopeAreRejectedBeforeHTTP() async {
        let recorder = AgendaRequestRecorder()
        URLProtocolMock.requestHandler = { @Sendable request in
            recorder.append(request.url!)
            return Self.response(request, body: "{}")
        }
        for seek in [BoardPageRequest(pageSize: 51), BoardPageRequest(anchorID: 0),
                     BoardPageRequest(cursor: ""), BoardPageRequest(anchorID: 42, beforeID: 200)] {
            do {
                _ = try await makeClient().getAgendaTaskPage(section: .myPlate,
                    query: AgendaPageQuery(scope: .current, workspaceID: 7), page: seek)
                XCTFail("Invalid positions cannot dispatch a read")
            } catch { }
        }
        do {
            _ = try await makeClient().getBoundedTodaySummary(AgendaPageQuery(scope: .current, workspaceID: 0, date: Date()))
            XCTFail("Invalid current scope cannot dispatch a read")
        } catch { }
        XCTAssertTrue(recorder.snapshot.isEmpty)
    }

    func testUnsupportedServerDoesNotFallBackToCompleteAgendaOrBoardMetadata() async {
        let recorder = AgendaRequestRecorder()
        URLProtocolMock.requestHandler = { @Sendable request in
            recorder.append(request.url!)
            return Self.response(request, body: #"{"version":1,"defaultPageSize":50,"maxPageSize":100,"collections":[]}"#)
        }
        let client = makeClient()
        do {
            _ = try await client.getAgendaTaskPage(section: .myPlate,
                query: AgendaPageQuery(scope: .current, workspaceID: 7), page: BoardPageRequest())
            XCTFail("Missing reversible contract cannot publish a fake complete result")
        } catch { }
        do {
            _ = try await client.getAgendaBoardChoicePage(query: AgendaPageQuery(scope: .all, workspaceID: 7), page: BoardPageRequest())
            XCTFail("Missing choices contract cannot load the complete board graph")
        } catch { }
        XCTAssertEqual(recorder.snapshot.count, 2)
        XCTAssertTrue(recorder.snapshot.allSatisfy { $0.path == "/api/v1/paging/capabilities" })
    }

    func testMismatchedOwnedPageCannotReplaceAgendaRows() async {
        let good = Self.taskPage()
        let invalid = [good.replacingOccurrences(of: "\"workspaceId\":7", with: "\"workspaceId\":8"),
                       good.replacingOccurrences(of: "\"id\":42", with: "\"id\":200"),
                       good.replacingOccurrences(of: "\"isAnchoredWindow\":true", with: "\"isAnchoredWindow\":false"),
                       good.replacingOccurrences(of: ",\"totalCount\":10000", with: "")]
        for body in invalid {
            URLProtocolMock.requestHandler = { @Sendable request in
                Self.response(request, body: request.url?.path == "/api/v1/paging/capabilities" ? Self.capabilities : body)
            }
            do {
                _ = try await makeClient().getAgendaTaskPage(section: .myPlate,
                    query: AgendaPageQuery(scope: .current, workspaceID: 7), page: BoardPageRequest(beforeID: 200))
                XCTFail("Foreign/ignored/countless reverse responses cannot publish")
            } catch { }
        }
    }

    func testBoardChoicesStayBoundedReadOnlyAndIndependentOfTaskFilters() async throws {
        let recorder = AgendaRequestRecorder()
        URLProtocolMock.requestHandler = { @Sendable request in
            recorder.append(request.url!)
            let body = request.url?.path == "/api/v1/paging/capabilities" ? Self.capabilities
                : #"{"items":[{"id":3,"workspaceId":7,"workspaceName":"Workspace","name":"Board","createdAt":"2026-10-02T00:00:00Z"}],"nextCursor":"boards-next","collectionVersion":"one","totalCount":1000}"#
            return Self.response(request, body: body)
        }
        let page = try await makeClient().getAgendaBoardChoicePage(
            query: AgendaPageQuery(scope: .all, workspaceID: 7, query: "Board", priority: "High", includeArchived: true, boardID: 99),
            page: BoardPageRequest())
        XCTAssertEqual(page.totalCount, 1000)
        XCTAssertEqual(page.items.count, 1)
        XCTAssertEqual(recorder.snapshot.count, 2)
        XCTAssertEqual(recorder.snapshot[1].path, "/api/v1/agenda/boards")
        let parameters = Self.parameters(recorder.snapshot[1])
        XCTAssertEqual(parameters["query"], "Board")
        XCTAssertEqual(parameters["includeArchived"], "false")
        XCTAssertNil(parameters["priority"])
        XCTAssertNil(parameters["boardId"])
        XCTAssertEqual(parameters["pageSize"], "50")
    }

    nonisolated private static var capabilities: String {
        #"{"version":1,"defaultPageSize":50,"maxPageSize":100,"collections":["agenda-summary","agenda-tasks","agenda-task-anchors","agenda-task-before-anchors","agenda-due-priority-order","agenda-boards"]}"#
    }

    nonisolated private static func taskPage(cursor: String = "older", count: Bool = true) -> String {
        """
        {"items":[{"id":42,"boardId":3,"workspaceId":7,"title":"Task","category":"Open","positionKey":42}],
        "nextCursor":"\(cursor)","collectionVersion":"one"\(count ? ",\"totalCount\":10000" : ""),"isAnchoredWindow":true}
        """
    }

    nonisolated private static func parameters(_ url: URL) -> [String: String] {
        Dictionary(uniqueKeysWithValues: URLComponents(url: url, resolvingAgainstBaseURL: false)!.queryItems!.map { ($0.name, $0.value ?? "") })
    }

    nonisolated private static func response(_ request: URLRequest, body: String) -> (HTTPURLResponse, Data) {
        (HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!, Data(body.utf8))
    }

    private func makeClient() -> KanbanAPIClient {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [URLProtocolMock.self]
        return KanbanAPIClient(baseURL: URL(string: "http://localhost:5002")!,
            authService: LocalDevAuthService(userName: "fixture@example.test"), session: URLSession(configuration: configuration))
    }
}

nonisolated private final class AgendaRequestRecorder: @unchecked Sendable {
    private let lock = NSLock()
    private var urls: [URL] = []
    func append(_ url: URL) { lock.withLock { urls.append(url) } }
    var snapshot: [URL] { lock.withLock { urls } }
}
