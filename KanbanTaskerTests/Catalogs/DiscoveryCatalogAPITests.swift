import XCTest
@testable import KanbanTasker

@MainActor
final class DiscoveryCatalogAPITests: XCTestCase {
    func testBoardReceiptMatchingPreservesCanonicallyEqualButRawDifferentNewerInput() {
        let original = Board(id: 0, name: "é", notes: "Raw notes ", description: nil, createdAt: nil, archivedAt: nil, tasks: nil)
        var changed = original; changed.name = "e\u{301}"
        XCTAssertEqual(original.name, changed.name)
        XCTAssertFalse(DiscoveryEditorDraft.sameBoard(original, changed))
        changed = original; changed.notes = "Raw notes"
        XCTAssertFalse(DiscoveryEditorDraft.sameBoard(original, changed))
        XCTAssertTrue(DiscoveryEditorDraft.sameBoard(original, original))
    }

    func testWorkspaceReceiptMatchingPreservesExactRawNameAndDescription() {
        var original = Workspace.blank; original.name = "é"; original.description = "Keep trailing "
        var changed = original; changed.name = "e\u{301}"
        XCTAssertFalse(DiscoveryEditorDraft.sameWorkspace(original, changed))
        changed = original; changed.description = "Keep trailing"
        XCTAssertFalse(DiscoveryEditorDraft.sameWorkspace(original, changed))
        XCTAssertTrue(DiscoveryEditorDraft.sameWorkspace(original, original))
    }

    func testWorkspaceReverseUsesRealSeekRawServerQueryAndFullArchiveCounts() async throws {
        let recorder = DiscoveryRequestRecorder(); install(recorder, body: Self.workspaces)
        let result = try await client().getWorkspaceDiscoveryPage(query: " İ raw ", archive: .all, page: BoardPageRequest(beforeID: 900))
        XCTAssertEqual(result.items.map(\.id), [42, 43]); XCTAssertEqual(result.counts?.activeCount, 1_000)
        XCTAssertEqual(result.counts?.archivedCount, 17); XCTAssertEqual(result.items.first?.description, "Complete editable description")
        let parameters = Self.parameters(recorder.urls.last!)
        XCTAssertEqual(parameters["beforeWorkspaceId"], "900"); XCTAssertNil(parameters["anchorWorkspaceId"])
        XCTAssertEqual(parameters["archive"], "all"); XCTAssertEqual(parameters["query"], " İ raw ")
        XCTAssertEqual(parameters["pageSize"], "50")
    }

    func testBoardSummaryUsesCompleteTaskAndColumnCountsAndFullEditableMetadataWithoutFanout() async throws {
        let recorder = DiscoveryRequestRecorder(); install(recorder, body: Self.boards)
        let result = try await client().getBoardDiscoveryPage(workspaceID: 9, query: "", archive: .all, page: BoardPageRequest(anchorID: 42))
        XCTAssertEqual(result.items.first?.taskCount, 789); XCTAssertEqual(result.items.first?.columnCount, 12)
        XCTAssertEqual(result.items.first?.metadata?.notes, "Full editable board notes")
        XCTAssertEqual(result.totalCount, 1_000); XCTAssertEqual(result.counts?.archivedCount, 17)
        XCTAssertEqual(recorder.urls.filter { $0.path != "/api/v1/paging/capabilities" }.map(\.path), ["/api/v1/workspaces/9/boards"])
        let parameters = Self.parameters(recorder.urls.last!)
        XCTAssertEqual(parameters["includeMetadata"], "true"); XCTAssertEqual(parameters["anchorBoardId"], "42")
    }

    func testOffPageWorkspaceScalarUsesExactAuthorizedPointNotAnotherCatalogPage() async throws {
        let recorder = DiscoveryRequestRecorder()
        install(recorder, body: #"{"id":900,"name":"Selected raw ","description":"Full selected description","slug":"selected","role":"Owner","boardCount":87,"listCount":23}"#)
        let scalar = try await client().getDiscoveryWorkspace(id: 900)
        XCTAssertEqual(scalar.id, 900); XCTAssertEqual(scalar.details.name, "Selected raw "); XCTAssertEqual(scalar.boardCount, 87)
        XCTAssertEqual(recorder.urls.map(\.path), ["/api/v1/workspaces/900"])
    }

    func testMissingWorkspaceReverseOrColumnCountCapabilityNeverDispatchesOrFallsBack() async {
        for (feature, board) in [("workspace-before-anchors", false), ("board-summary-column-counts", true)] {
            let recorder = DiscoveryRequestRecorder()
            install(recorder, body: Self.boards, capabilities: Self.capabilities.replacingOccurrences(of: "\"\(feature)\",", with: ""))
            do {
                if board { _ = try await client().getBoardDiscoveryPage(workspaceID: 9, query: "", archive: .all, page: BoardPageRequest()) }
                else { _ = try await client().getWorkspaceDiscoveryPage(query: "", archive: .active, page: BoardPageRequest()) }
                XCTFail("Missing required bounded discovery contract")
            } catch { }
            XCTAssertEqual(recorder.urls.map(\.path), ["/api/v1/paging/capabilities"])
        }
    }

    func testMalformedCountsMissingColumnCountForeignMetadataAndIgnoredAnchorFailClosed() async {
        let malformed = [
            Self.boards.replacingOccurrences(of: "\"columnCount\":12,", with: ""),
            Self.boards.replacingOccurrences(of: "\"columnCount\":12", with: "\"columnCount\":-1"),
            Self.boards.replacingOccurrences(of: "\"taskCount\":789", with: "\"taskCount\":-1"),
            Self.boards.replacingOccurrences(of: "\"workspaceId\":9", with: "\"workspaceId\":8"),
            Self.boards.replacingOccurrences(of: "\"activeCount\":1000", with: "\"activeCount\":0"),
            Self.boards.replacingOccurrences(of: "\"archivedCount\":17", with: "\"archivedCount\":-1")
        ]
        for body in malformed {
            let recorder = DiscoveryRequestRecorder(); install(recorder, body: body)
            do { _ = try await client().getBoardDiscoveryPage(workspaceID: 9, query: "", archive: .all, page: BoardPageRequest()); XCTFail("Malformed discovery") }
            catch { }
        }
        let recorder = DiscoveryRequestRecorder(); install(recorder, body: Self.workspaces)
        do { _ = try await client().getWorkspaceDiscoveryPage(query: "", archive: .all, page: BoardPageRequest(anchorID: 900)); XCTFail("Ignored anchor") }
        catch { }
    }

    func testSearchUTF16LimitAndOpposingSeeksRejectBeforeAnyDispatch() async {
        let recorder = DiscoveryRequestRecorder(); install(recorder, body: Self.workspaces)
        for search in [String(repeating: "x", count: 501), String(repeating: "😀", count: 251)] {
            do { _ = try await client().getWorkspaceDiscoveryPage(query: search, archive: .active, page: BoardPageRequest()); XCTFail("Over field limit") }
            catch { }
        }
        do { _ = try await client().getBoardDiscoveryPage(workspaceID: 9, query: "", archive: .all, page: BoardPageRequest(anchorID: 42, beforeID: 43)); XCTFail("Opposing seeks") }
        catch { }
        XCTAssertTrue(recorder.urls.isEmpty)
    }

    func testArchiveScopeMismatchAndOverflowCountsFailClosed() async {
        let recorder = DiscoveryRequestRecorder()
        install(recorder, body: Self.workspaces.replacingOccurrences(of: "\"archivedCount\":17", with: "\"archivedCount\":9223372036854775807"))
        do { _ = try await client().getWorkspaceDiscoveryPage(query: "", archive: .all, page: BoardPageRequest()); XCTFail("Count overflow") }
        catch { }
        install(recorder, body: Self.workspaces)
        do { _ = try await client().getWorkspaceDiscoveryPage(query: "", archive: .archived, page: BoardPageRequest()); XCTFail("Wrong archive membership") }
        catch { }
    }

    private func install(_ recorder: DiscoveryRequestRecorder, body: String, capabilities: String = DiscoveryCatalogAPITests.capabilities) {
        URLProtocolMock.requestHandler = { @Sendable request in
            recorder.append(request.url!)
            let data = request.url?.path == "/api/v1/paging/capabilities" ? capabilities : body
            return (HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!, Data(data.utf8))
        }
    }
    private func client() -> KanbanAPIClient {
        let configuration = URLSessionConfiguration.ephemeral; configuration.protocolClasses = [URLProtocolMock.self]
        return KanbanAPIClient(baseURL: URL(string: "http://localhost:5002")!,
            authService: LocalDevAuthService(userName: "fixture@example.test"), session: URLSession(configuration: configuration))
    }
    nonisolated private static func parameters(_ url: URL) -> [String: String] {
        Dictionary(uniqueKeysWithValues: (URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems ?? []).map { ($0.name, $0.value ?? "") })
    }
    nonisolated private static var capabilities: String {
        #"{"version":1,"defaultPageSize":50,"maxPageSize":100,"collections":["workspaces","workspace-anchors","workspace-before-anchors","boards","board-anchors","board-before-anchors","board-summary-column-counts","fixture-end"]}"#
    }
    nonisolated private static var workspaces: String {
        #"{"items":[{"id":42,"name":"Equal ","description":"Complete editable description","slug":"one","role":"Owner","boardCount":8,"listCount":7},{"id":43,"name":"Equal ","description":"","slug":"two","role":"Member","boardCount":0,"listCount":0}],"nextCursor":null,"collectionVersion":"one","totalCount":1000,"counts":{"activeCount":1000,"archivedCount":17},"isAnchoredWindow":true}"#
    }
    nonisolated private static var boards: String {
        #"{"items":[{"id":42,"workspaceId":9,"name":"Equal ","taskCount":789,"columnCount":12,"notesPreview":"Clipped","metadata":{"id":42,"workspaceId":9,"name":"Equal ","notes":"Full editable board notes"}}],"nextCursor":null,"collectionVersion":"one","totalCount":1000,"counts":{"activeCount":1000,"archivedCount":17},"isAnchoredWindow":true}"#
    }
}

nonisolated private final class DiscoveryRequestRecorder: @unchecked Sendable {
    private let lock = NSLock()
    private var requests: [URL] = []
    func append(_ url: URL) { lock.withLock { requests.append(url) } }
    var urls: [URL] { lock.withLock { requests } }
}
