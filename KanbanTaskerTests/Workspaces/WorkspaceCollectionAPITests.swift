import XCTest
@testable import KanbanTasker

@MainActor
final class WorkspaceCollectionAPITests: XCTestCase {
    func testWorkspaceCollectionConsumesContinuation() async throws {
        URLProtocolMock.requestHandler = { @Sendable request in
            XCTAssertEqual(request.url?.path, "/api/v1/workspaces")
            let query = URLComponents(url: request.url!, resolvingAgainstBaseURL: false)!.queryItems!
            XCTAssertEqual(query.first { $0.name == "pageSize" }?.value, "100")
            let continuation = query.first { $0.name == "cursor" }?.value
            let id = continuation == nil ? 1 : 2
            if let continuation { XCTAssertEqual(continuation, "next") }
            let cursor = continuation == nil ? #""next""# : "null"
            let body = """
            {"items":[{"id":\(id),"name":"Workspace","description":"","slug":"workspace-\(id)",
            "role":"Owner","createdAt":"2026-09-30T12:00:00Z","boardCount":0,"listCount":0}],
            "nextCursor":\(cursor),"collectionVersion":"1"}
            """.data(using: .utf8)!
            return (HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!, body)
        }
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [URLProtocolMock.self]
        let client = KanbanAPIClient(baseURL: URL(string: "http://localhost:5002")!,
            authService: LocalDevAuthService(userName: "fixture@example.test"), session: URLSession(configuration: configuration))
        let workspaces = try await client.getWorkspaces()
        XCTAssertEqual(workspaces.map(\.id), [1, 2])
    }
}
