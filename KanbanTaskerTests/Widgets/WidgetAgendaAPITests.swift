import XCTest
@testable import KanbanTasker

@MainActor
final class WidgetAgendaAPITests: XCTestCase {
    override func tearDown() {
        URLProtocolMock.requestHandler = nil
        super.tearDown()
    }

    func testActualScheduledProfileCarriesStableScopeAndPreservesProviderRowsAndFullTotal() async throws {
        let recorder = WidgetRequestRecorder()
        install(recorder, body: Self.page)
        let date = Date(timeIntervalSince1970: 1_790_980_000)
        let query = WidgetAgendaQuery(scope: .current, workspaceID: 9, asOf: date, timeZoneID: "America/New_York")
        let result = try await client().getWidgetAgendaPage(query)
        XCTAssertEqual(result.items.prefix(2).map(\.id), [2, 1])
        XCTAssertEqual(result.items.count, 20)
        XCTAssertEqual(result.totalCount, 1000)
        XCTAssertEqual(result.items.first?.startAt, ISO8601DateFormatter().date(from: "2026-10-02T10:26:40Z"))
        XCTAssertEqual(result.items.first?.checklistCount, 1000)
        XCTAssertNil(result.items.first?.steps, "Wire empty children are unhydrated, not a complete empty checklist")
        let url = try XCTUnwrap(recorder.urls.last)
        XCTAssertEqual(url.path, "/api/v1/agenda/my-plate/tasks")
        let parameters = Self.query(url)
        XCTAssertEqual(parameters["profile"], "scheduledWidget")
        XCTAssertEqual(parameters["pageSize"], "20")
        XCTAssertEqual(parameters["scope"], "current")
        XCTAssertEqual(parameters["workspaceId"], "9")
        XCTAssertEqual(parameters["timeZoneId"], "America/New_York")
        XCTAssertEqual(parameters["asOf"], ISO8601DateFormatter().string(from: date))
        XCTAssertEqual(recorder.urls.count, 2, "One capability observation and one bounded page, never a cursor drain")
    }

    func testAllScopeDoesNotInheritSelectedWorkspaceOrApplyClientDateHorizon() async throws {
        let recorder = WidgetRequestRecorder()
        install(recorder, body: #"{"items":[],"nextCursor":null,"collectionVersion":"43","totalCount":0}"#)
        _ = try await client().getWidgetAgendaPage(WidgetAgendaQuery(scope: .all,
            workspaceID: 9, asOf: Date(), timeZoneID: "UTC"))
        let parameters = Self.query(try XCTUnwrap(recorder.urls.last))
        XCTAssertNil(parameters["workspaceId"])
        XCTAssertNil(parameters["from"])
        XCTAssertNil(parameters["to"])
        XCTAssertNil(parameters["excludeCompleted"], "The profile owns exact top-eight-before-finished semantics")
    }

    func testUnsupportedProfileNeverDispatchesCompleteOrOrdinaryAgendaFallback() async {
        let recorder = WidgetRequestRecorder()
        install(recorder, body: Self.page, capabilities: #"{"version":1,"defaultPageSize":50,"maxPageSize":100,"collections":["agenda-tasks"]}"#)
        do {
            _ = try await client().getWidgetAgendaPage(WidgetAgendaQuery(scope: .current,
                workspaceID: 9, asOf: Date(), timeZoneID: "UTC"))
            XCTFail("Unsupported profile must fail closed")
        } catch { }
        XCTAssertEqual(recorder.urls.map(\.path), ["/api/v1/paging/capabilities"])
    }

    func testWrongScopeDuplicateCompletedAndIncompleteCountShapesAreRejected() async {
        let bodies = [Self.page.replacingOccurrences(of: "\"workspaceId\":9", with: "\"workspaceId\":8"),
                      Self.page.replacingOccurrences(of: "\"id\":1,", with: "\"id\":2,"),
                      Self.page.replacingOccurrences(of: "\"isArchived\":false", with: "\"isArchived\":true"),
                      Self.page.replacingOccurrences(of: "\"totalCount\":1000", with: "\"totalCount\":1"),
                      Self.page.replacingOccurrences(of: "\"checklistCount\":1000,", with: ""),
                      Self.page.replacingOccurrences(of: "\"completedChecklistCount\":600", with: "\"completedChecklistCount\":1001"),
                      Self.page.replacingOccurrences(of: "\"boardName\":\"Canonical\",", with: ""),
                      Self.page.replacingOccurrences(of: "\"workspaceName\":\"Raw workspace\",", with: ""),
                      Self.page.replacingOccurrences(of: "\"nextCursor\":\"bounded\"", with: "\"nextCursor\":null"),
                      #"{"items":[],"nextCursor":null,"collectionVersion":"43","totalCount":1000}"#]
        for body in bodies {
            let recorder = WidgetRequestRecorder()
            install(recorder, body: body)
            do {
                _ = try await client().getWidgetAgendaPage(WidgetAgendaQuery(scope: .current,
                    workspaceID: 9, asOf: Date(), timeZoneID: "UTC"))
                XCTFail("Invalid profile shape")
            } catch { }
        }
    }

    func testAuthoritativeTaskCountReadsOnlyUnfilteredOneRowWithoutMetadataOrContinuation() async throws {
        let recorder = WidgetRequestRecorder()
        install(recorder, body: Self.countPage)
        let count = try await client().getWorkspaceTaskCount(workspaceID: 9)
        XCTAssertEqual(count, 1000)
        let url = try XCTUnwrap(recorder.urls.last)
        XCTAssertEqual(url.path, "/api/v1/workspaces/9/tasks")
        XCTAssertEqual(Self.query(url), ["pageSize": "1"])
        XCTAssertEqual(recorder.urls.count, 2)
    }

    private func install(_ recorder: WidgetRequestRecorder, body: String, capabilities: String? = nil) {
        let metadata = capabilities ?? Self.capabilities
        URLProtocolMock.requestHandler = { @Sendable request in
            recorder.append(request)
            let json = request.url?.path == "/api/v1/paging/capabilities" ? metadata : body
            return (HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!, Data(json.utf8))
        }
    }

    private func client() -> KanbanAPIClient {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [URLProtocolMock.self]
        return KanbanAPIClient(baseURL: URL(string: "http://localhost:5002")!,
            authService: LocalDevAuthService(userName: "fixture@example.test"), session: URLSession(configuration: configuration))
    }

    nonisolated private static func query(_ url: URL) -> [String: String] {
        Dictionary(uniqueKeysWithValues: (URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems ?? []).map { ($0.name, $0.value ?? "") })
    }

    nonisolated private static var capabilities: String {
        #"{"version":1,"defaultPageSize":50,"maxPageSize":100,"collections":["tasks","agenda-tasks","agenda-scheduled-widget"]}"#
    }

    nonisolated private static var page: String {
        let first = #"{"id":2,"boardId":3,"title":"Z","category":"Raw","positionKey":0,"workspaceId":9,"workspaceName":"Raw workspace","boardName":"Canonical","isArchived":false,"startAt":"2026-10-02T10:26:40Z","checklistCount":1000,"completedChecklistCount":600,"steps":[]}"#
        let second = #"{"id":1,"boardId":3,"title":"A","category":"Raw","positionKey":0,"workspaceId":9,"workspaceName":"Raw workspace","boardName":"Canonical","isArchived":false,"dueAt":"2030-01-01T00:00:00Z","checklistCount":0,"completedChecklistCount":0}"#
        let remainder = (3...20).map { id in
            "{\"id\":\(id),\"boardId\":3,\"title\":\"Row \(id)\",\"category\":\"Raw\",\"positionKey\":0,\"workspaceId\":9,\"workspaceName\":\"Raw workspace\",\"boardName\":\"Canonical\",\"isArchived\":false,\"dueAt\":\"2030-01-01T00:00:00Z\",\"checklistCount\":0,\"completedChecklistCount\":0}"
        }
        return "{\"items\":[\(([first, second] + remainder).joined(separator: ","))],\"nextCursor\":\"bounded\",\"collectionVersion\":\"43\",\"totalCount\":1000}"
    }

    nonisolated private static var countPage: String {
        #"{"items":[{"id":42,"boardId":3,"title":"Raw","category":"Raw","positionKey":0,"isArchived":false,"stepCount":1000,"completedStepCount":600}],"nextCursor":"bounded","collectionVersion":"43","totalCount":1000}"#
    }
}

nonisolated private final class WidgetRequestRecorder: @unchecked Sendable {
    private let lock = NSLock()
    private var requests: [URLRequest] = []
    func append(_ request: URLRequest) { lock.withLock { requests.append(request) } }
    var urls: [URL] { lock.withLock { requests.compactMap(\.url) } }
}
