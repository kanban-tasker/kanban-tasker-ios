import XCTest
@testable import KanbanTasker

@MainActor
final class AiWorkspaceContextTests: XCTestCase {
    override func tearDown() { URLProtocolMock.requestHandler = nil; super.tearDown() }

    func testCanonicalContextRouteUsesIosProfileAndScopedBoardWithoutCollectionDrain() async throws {
        let recorder = AiContextRequestRecorder(); install(recorder, body: Self.body)
        let context = try await client().getAiWorkspaceContext(workspaceID: 5, boardID: 7)
        XCTAssertEqual(context.activeTaskCount, 2500); XCTAssertEqual(context.tasks.map(\.id), [42])
        XCTAssertEqual(recorder.urls.map(\.path), ["/api/v1/paging/capabilities", "/api/v1/workspaces/5/ai/workspace-context"])
        let query = URLComponents(url: recorder.urls.last!, resolvingAgainstBaseURL: false)?.queryItems
        XCTAssertEqual(query?.first { $0.name == "profile" }?.value, "ios-v1")
        XCTAssertEqual(query?.first { $0.name == "boardId" }?.value, "7")
        XCTAssertNil(query?.first { $0.name == "cursor" })
    }

    func testMissingIosCapabilityCannotFallBackToFullTaskOrBoardCollections() async {
        let recorder = AiContextRequestRecorder()
        install(recorder, body: Self.body, capabilities: #"{"version":1,"defaultPageSize":50,"maxPageSize":100,"collections":["ai-workspace-context"]}"#)
        do { _ = try await client().getAiWorkspaceContext(workspaceID: 5, boardID: nil); XCTFail("Missing iOS context capability") } catch { }
        XCTAssertEqual(recorder.urls.map(\.path), ["/api/v1/paging/capabilities"])
    }

    func testInvalidWorkspaceAndBoardCannotDispatch() async {
        let recorder = AiContextRequestRecorder(); install(recorder, body: Self.body)
        for scope in [(0, nil as Int?), (5, 0), (5, -1)] {
            do { _ = try await client().getAiWorkspaceContext(workspaceID: scope.0, boardID: scope.1); XCTFail("Invalid selection") } catch { }
        }
        XCTAssertTrue(recorder.urls.isEmpty)
    }

    func testForeignScopeProfileVersionAndCountsFailClosed() async {
        for body in [Self.body.replacingOccurrences(of: "\"workspaceId\":5", with: "\"workspaceId\":6"),
                     Self.body.replacingOccurrences(of: "ios-v1", with: "winui-v1"),
                     Self.body.replacingOccurrences(of: "\"collectionVersion\":\"v1\"", with: "\"collectionVersion\":\"\""),
                     Self.body.replacingOccurrences(of: "\"activeTaskCount\":2500", with: "\"activeTaskCount\":0"),
                     Self.body.replacingOccurrences(of: "\"boardId\":7", with: "\"boardId\":8")] {
            let recorder = AiContextRequestRecorder(); install(recorder, body: body)
            do { _ = try await client().getAiWorkspaceContext(workspaceID: 5, boardID: nil); XCTFail("Malformed context") } catch { }
        }
    }

    func testSelectedBoardMismatchCannotPublish() async {
        let recorder = AiContextRequestRecorder(); install(recorder, body: Self.body)
        do { _ = try await client().getAiWorkspaceContext(workspaceID: 5, boardID: 8); XCTFail("Wrong selected board") } catch { }
    }

    func testTaskBoardColumnAndActivityBoundsCannotBecomeEditableSnapshots() throws {
        let board = AiContextBoard(id: 7, name: "Board", columns: []), task = Self.task(id: 1)
        for context in [Self.context(boards: [board, board], tasks: [task]),
                        Self.context(boards: [board], tasks: [task, task]),
                        Self.context(boards: [board], tasks: Array(repeating: task, count: 201)),
                        Self.context(boards: (1...201).map { AiContextBoard(id: $0, name: "Board", columns: []) }, tasks: []),
                        Self.context(boards: [AiContextBoard(id: 7, name: "Board", columns: (1...2001).map { AiContextColumn(id: $0, columnName: "Open", position: $0) })], tasks: []),
                        Self.context(boards: [AiContextBoard(id: 7, name: "Board", columns: [AiContextColumn(id: 1, columnName: "Open", position: 0), AiContextColumn(id: 1, columnName: "Other", position: 1)])], tasks: [])] {
            XCTAssertThrowsError(try context.validate(workspaceID: 5, boardID: nil))
        }
        let now = Date()
        let activity = (1...4).map { TaskActivityEntry(id: $0, taskId: 1, authorUserProfileId: 1, authorDisplayName: "Tester", body: "Body", createdAt: now, updatedAt: nil, deletedAt: nil) }
        XCTAssertThrowsError(try Self.context(boards: [board], tasks: [Self.task(id: 1, activity: activity)]).validate(workspaceID: 5, boardID: nil))
        let foreign = TaskActivityEntry(id: 1, taskId: 999, authorUserProfileId: 1, authorDisplayName: "Tester", body: "Body", createdAt: now, updatedAt: nil, deletedAt: nil)
        XCTAssertThrowsError(try Self.context(boards: [board], tasks: [Self.task(id: 1, activity: [foreign])]).validate(workspaceID: 5, boardID: nil))
    }

    func testFormattingUsesAuthoritativeNamesCountsAndBoundedActivityWithoutTaskGraph() throws {
        let decoder = JSONDecoder(); decoder.dateDecodingStrategy = .iso8601
        let context = try decoder.decode(AiWorkspaceContext.self, from: Data(Self.body.utf8))
        try context.validate(workspaceID: 5, boardID: nil)
        let content = AIChatViewModel.workspaceContextContent(context, boardId: nil)
        XCTAssertTrue(content.contains("Workspace: Server workspace (id 5)."))
        XCTAssertTrue(content.contains("Showing 1 of 2500 active tasks"))
        XCTAssertTrue(content.contains("board=Server board; column=Open"))
        XCTAssertTrue(content.contains("activity 9 by Tester: Original activity"))
    }

    private func install(_ recorder: AiContextRequestRecorder, body: String, capabilities: String? = nil) {
        let metadata = capabilities ?? #"{"version":1,"defaultPageSize":50,"maxPageSize":100,"collections":["ai-workspace-context-ios-v1"]}"#
        URLProtocolMock.requestHandler = { @Sendable request in
            recorder.append(request.url!)
            let json = request.url?.path == "/api/v1/paging/capabilities" ? metadata : body
            return (HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!, Data(json.utf8))
        }
    }

    private func client() -> KanbanAPIClient {
        let configuration = URLSessionConfiguration.ephemeral; configuration.protocolClasses = [URLProtocolMock.self]
        return KanbanAPIClient(baseURL: URL(string: "http://localhost:5002")!,
            authService: LocalDevAuthService(userName: "fixture@example.test"), session: URLSession(configuration: configuration))
    }

    private static func task(id: Int, activity: [TaskActivityEntry] = []) -> AiContextTask {
        AiContextTask(id: id, boardId: 7, title: "Task", category: "Open", colorKey: nil, tags: nil,
            positionKey: Int64(id), dueAt: nil, activityEntries: activity)
    }
    private static func context(boards: [AiContextBoard], tasks: [AiContextTask]) -> AiWorkspaceContext {
        AiWorkspaceContext(workspaceId: 5, workspaceName: "Workspace", profile: "ios-v1", collectionVersion: "v1",
            activeTaskCount: 2500, boards: boards, tasks: tasks)
    }
    nonisolated private static let body = #"{"workspaceId":5,"workspaceName":"Server workspace","profile":"ios-v1","collectionVersion":"v1","activeTaskCount":2500,"boards":[{"id":7,"name":"Server board","columns":[{"id":11,"columnName":"Open","position":0}]}],"tasks":[{"id":42,"boardId":7,"title":"Server task","category":"Open","colorKey":"blue","tags":"Important","positionKey":1000,"dueAt":null,"activityEntries":[{"id":9,"taskId":42,"authorUserProfileId":1,"authorDisplayName":"Tester","body":"Original activity","createdAt":"2026-10-03T12:00:00Z","updatedAt":null}]}]}"#
}

nonisolated private final class AiContextRequestRecorder: @unchecked Sendable {
    private let lock = NSLock()
    private var storage: [URL] = []
    var urls: [URL] { lock.lock(); defer { lock.unlock() }; return storage }
    func append(_ url: URL) { lock.lock(); defer { lock.unlock() }; storage.append(url) }
}
