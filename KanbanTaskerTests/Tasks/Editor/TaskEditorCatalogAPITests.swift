import XCTest
@testable import KanbanTasker

@MainActor
final class TaskEditorCatalogAPITests: XCTestCase {
    func testBoardBeforeSeekUsesCanonicalOwnerQueryMetadataAndProviderOrder() async throws {
        let recorder = EditorCatalogRequestRecorder(); install(recorder, body: Self.boards)
        let result = try await client().getEditorBoardPage(workspaceID: 9, query: " İ raw ", page: BoardPageRequest(beforeID: 900))
        XCTAssertEqual(result.items.map(\.id), [42, 43])
        XCTAssertEqual(result.items.map(\.name), ["Equal ", "Equal "])
        let parameters = Self.parameters(recorder.urls.last!)
        XCTAssertEqual(recorder.urls.last?.path, "/api/v1/workspaces/9/boards")
        XCTAssertEqual(parameters["beforeBoardId"], "900")
        XCTAssertNil(parameters["anchorBoardId"])
        XCTAssertEqual(parameters["query"], " İ raw ")
        XCTAssertEqual(parameters["archive"], "all")
        XCTAssertEqual(parameters["includeMetadata"], "true")
    }

    func testListBeforeSeekKeepsRealListIdentityAndFullMetadata() async throws {
        let recorder = EditorCatalogRequestRecorder(); install(recorder, body: Self.lists)
        let result = try await client().getEditorListPage(workspaceID: 9, query: "List", page: BoardPageRequest(beforeID: 900))
        XCTAssertEqual(result.items.first?.id, 42)
        XCTAssertEqual(result.items.first?.notes, "Selected notes")
        let parameters = Self.parameters(recorder.urls.last!)
        XCTAssertEqual(parameters["beforeListId"], "900")
        XCTAssertNil(parameters["beforeBoardId"])
        XCTAssertEqual(result.totalCount, 500)
    }

    func testColumnNameSelectionKeepsExactRawNameAndAuthoritativeDefault() async throws {
        let recorder = EditorCatalogRequestRecorder(); install(recorder,
            body: #"{"selected":null,"firstConfiguredColumn":null,"defaultCategory":"Canonical default ","collectionVersion":"one"}"#)
        let result = try await client().getEditorColumnSelection(workspaceID: 9, boardID: 42, name: " Orphan raw ")
        XCTAssertNil(result.selected)
        XCTAssertEqual(result.defaultCategory, "Canonical default ")
        XCTAssertEqual(Self.parameters(recorder.urls.last!)["name"], " Orphan raw ")
        XCTAssertEqual(recorder.urls.last?.path, "/api/v1/workspaces/9/boards/42/configured-columns/selection")
    }

    func testIgnoredAnchorForeignMetadataAndMalformedPointIdentityFailClosed() async {
        for body in [Self.boards, Self.boards.replacingOccurrences(of: "\"workspaceId\":9", with: "\"workspaceId\":8")] {
            let recorder = EditorCatalogRequestRecorder(); install(recorder, body: body)
            do { _ = try await client().getEditorBoardPage(workspaceID: 9, query: "", page: BoardPageRequest(anchorID: 900)); XCTFail("Ignored anchor or foreign metadata") }
            catch { }
        }
        let recorder = EditorCatalogRequestRecorder()
        install(recorder, body: #"{"id":43,"workspaceId":9,"name":"Wrong board","notes":""}"#)
        do { _ = try await client().getEditorBoard(workspaceID: 9, boardID: 42); XCTFail("Wrong selected identity") }
        catch { }
        XCTAssertEqual(recorder.urls.last?.path, "/api/v1/workspaces/9/boards/42/metadata")
    }

    func testInvalidOpposingSeekAndOversizedSearchNeverDispatch() async {
        let recorder = EditorCatalogRequestRecorder(); install(recorder, body: Self.boards)
        do {
            _ = try await client().getEditorBoardPage(workspaceID: 9, query: "", page: BoardPageRequest(anchorID: 42, beforeID: 43))
            XCTFail("Opposing seek")
        } catch { }
        do {
            _ = try await client().getEditorListPage(workspaceID: 9, query: String(repeating: "x", count: 501), page: BoardPageRequest())
            XCTFail("Unbounded query")
        } catch { }
        XCTAssertTrue(recorder.urls.isEmpty)
    }

    func testMissingReverseCapabilityCannotDrainOrFallbackToCompleteCatalog() async {
        let recorder = EditorCatalogRequestRecorder()
        URLProtocolMock.requestHandler = { @Sendable request in
            recorder.append(request.url!)
            return Self.response(request, #"{"version":1,"defaultPageSize":50,"maxPageSize":100,"collections":["boards","board-anchors"]}"#)
        }
        do { _ = try await client().getEditorBoardPage(workspaceID: 9, query: "", page: BoardPageRequest()); XCTFail("Unsupported reversible catalog") }
        catch { }
        XCTAssertEqual(recorder.urls.map(\.path), ["/api/v1/paging/capabilities"])
    }

    private func install(_ recorder: EditorCatalogRequestRecorder, body: String) {
        URLProtocolMock.requestHandler = { @Sendable request in
            recorder.append(request.url!)
            return Self.response(request, request.url?.path == "/api/v1/paging/capabilities" ? Self.capabilities : body)
        }
    }
    nonisolated private static var capabilities: String {
        #"{"version":1,"defaultPageSize":50,"maxPageSize":100,"collections":["board-anchors","board-before-anchors","list-anchors","list-before-anchors","configured-column-anchors","configured-column-details","configured-column-by-id"]}"#
    }
    nonisolated private static var boards: String {
        #"{"items":[{"id":42,"workspaceId":9,"name":"Equal ","metadata":{"id":42,"workspaceId":9,"name":"Equal ","notes":""}},{"id":43,"workspaceId":9,"name":"Equal ","metadata":{"id":43,"workspaceId":9,"name":"Equal ","notes":""}}],"nextCursor":null,"collectionVersion":"one","totalCount":500,"isAnchoredWindow":true}"#
    }
    nonisolated private static var lists: String {
        ##"{"items":[{"id":42,"workspaceId":9,"name":"List","colorHex":"#112233","iconKey":"list","sortOrder":2,"metadata":{"id":42,"workspaceId":9,"name":"List","notes":"Selected notes","colorHex":"#112233","iconKey":"list","sortOrder":2}}],"nextCursor":null,"collectionVersion":"one","totalCount":500,"isAnchoredWindow":true}"##
    }
    nonisolated private static func parameters(_ url: URL) -> [String: String] {
        Dictionary(uniqueKeysWithValues: URLComponents(url: url, resolvingAgainstBaseURL: false)!.queryItems!.map { ($0.name, $0.value ?? "") })
    }
    nonisolated private static func response(_ request: URLRequest, _ body: String) -> (HTTPURLResponse, Data) {
        (HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!, Data(body.utf8))
    }
    private func client() -> KanbanAPIClient {
        let configuration = URLSessionConfiguration.ephemeral; configuration.protocolClasses = [URLProtocolMock.self]
        return KanbanAPIClient(baseURL: URL(string: "http://localhost:5002")!,
            authService: LocalDevAuthService(userName: "fixture@example.test"), session: URLSession(configuration: configuration))
    }
}

nonisolated private final class EditorCatalogRequestRecorder: @unchecked Sendable {
    private let lock = NSLock()
    private var requests: [URL] = []
    func append(_ url: URL) { lock.withLock { requests.append(url) } }
    var urls: [URL] { lock.withLock { requests } }
}
