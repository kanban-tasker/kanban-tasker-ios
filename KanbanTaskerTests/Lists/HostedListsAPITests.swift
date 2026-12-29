import XCTest
@testable import KanbanTasker

@MainActor final class HostedListsAPITests: XCTestCase {
    override func tearDown() { URLProtocolMock.requestHandler = nil; super.tearDown() }

    func testCanonicalBucketUsesStrictBoundsAndProviderManualOrderWithoutPartialSort() async throws {
        let recorder = HostedListRequestRecorder(); install(recorder, body: Self.items)
        let query = HostedListQuery(workspaceID: 9, listID: 1, query: "raw needle", bucket: .today)
        let value = try await client().getHostedListItemPage(query: query, page: BoardPageRequest(beforeID: 900))
        XCTAssertEqual(value.items.map(\.id), [42, 41]); XCTAssertEqual(value.totalCount, 1000)
        let parameters = Self.query(recorder.requests.last!.url!)
        XCTAssertEqual(parameters["order"], "Manual"); XCTAssertEqual(parameters["searchScope"], "TitleAndNotes")
        XCTAssertEqual(parameters["completion"], "Open"); XCTAssertEqual(parameters["duePresence"], "Dated")
        XCTAssertEqual(parameters["beforeItemId"], "900"); XCTAssertNotNil(parameters["exclusiveBefore"]); XCTAssertNil(parameters["to"])
    }
    func testMissingAdditiveCapabilityRejectsBeforeAnyItemRead() async {
        let recorder = HostedListRequestRecorder()
        install(recorder, body: Self.items, capabilities: #"{"version":1,"defaultPageSize":50,"maxPageSize":100,"collections":["list-items","list-item-anchors","list-item-before-anchors"]}"#)
        do { _ = try await client().getHostedListItemPage(query: HostedListQuery(workspaceID: 9, listID: 1), page: BoardPageRequest()); XCTFail("Missing filter capability") } catch { }
        XCTAssertEqual(recorder.requests.map { $0.url!.path }, ["/api/v1/paging/capabilities"])
    }
    func testActualListItemDtoWithoutWorkspaceIdIsBoundToAuthorizedRoute() async throws {
        let recorder = HostedListRequestRecorder()
        install(recorder, body: Self.items.replacingOccurrences(of: "\"workspaceId\":9,", with: ""))
        let page = try await client().getHostedListItemPage(query: HostedListQuery(workspaceID: 9, listID: 1), page: BoardPageRequest())
        XCTAssertEqual(page.items.map(\.id), [42, 41]); XCTAssertTrue(page.items.allSatisfy { $0.workspaceId == nil })
        install(recorder, body: Self.item.replacingOccurrences(of: "\"workspaceId\":9,", with: ""))
        let item = try await client().getHostedListItem(workspaceID: 9, listID: 1, itemID: 42)
        XCTAssertEqual(item.id, 42); XCTAssertNil(item.workspaceId)
    }
    func testInvalidCountsForeignScopeDuplicateIDsAndIgnoredAnchorFailClosed() async {
        let bodies = [Self.items.replacingOccurrences(of: "\"workspaceId\":9", with: "\"workspaceId\":8"),
            Self.items.replacingOccurrences(of: "\"completedCount\":0", with: "\"completedCount\":1"),
            Self.items.replacingOccurrences(of: "\"id\":41", with: "\"id\":42"), Self.items]
        for body in bodies {
            let recorder = HostedListRequestRecorder(); install(recorder, body: body)
            do { _ = try await client().getHostedListItemPage(query: HostedListQuery(workspaceID: 9, listID: 1), page: BoardPageRequest(anchorID: 900)); XCTFail("Malformed/ignored anchor") } catch { }
        }
    }
    func testNewListUsesServerAppendInsteadOfClientSnapshotCount() async throws {
        let recorder = HostedListRequestRecorder(); var list = TaskList.blank; list.name = "Raw name"
        install(recorder, body: #"{"id":7,"workspaceId":9,"name":"Raw name","notes":"","colorHex":"blue","iconKey":"list","sortOrder":1200}"#)
        _ = try await client().saveHostedList(list, workspaceID: 9)
        let request = recorder.requests.last!
        XCTAssertEqual(request.httpMethod, "POST")
        let body = try XCTUnwrap(Self.body(request)), fields = try XCTUnwrap(JSONSerialization.jsonObject(with: body) as? [String: Any])
        XCTAssertEqual(fields["appendToEnd"] as? Bool, true)
    }
    func testGuardedMoveUsesDirectionAndRevisionNotLoadedPermutation() async throws {
        let recorder = HostedListRequestRecorder(); install(recorder, body: Self.item)
        _ = try await client().moveHostedListItem(workspaceID: 9, listID: 1, itemID: 42,
            request: HostedListMoveRequest(direction: -1, collectionVersion: "v17"))
        let request = recorder.requests.last!, fields = try XCTUnwrap(JSONSerialization.jsonObject(with: XCTUnwrap(Self.body(request))) as? [String: Any])
        XCTAssertEqual(request.url!.path, "/api/v1/workspaces/9/lists/1/items/42/position")
        XCTAssertEqual(fields["direction"] as? Int, -1); XCTAssertEqual(fields["collectionVersion"] as? String, "v17")
        XCTAssertNil(fields["orderedItemIds"])
    }
    func testEmptyBoardConversionCapabilityRejectsBeforePOST() async {
        let recorder = HostedListRequestRecorder(); install(recorder, body: "{}")
        let request = HostedListConversionRequest(boardId: 7, columnName: nil, expectedColumnId: nil, operationId: UUID(), useDefaultColumnWhenEmpty: true)
        do { _ = try await client().convertHostedListItem(workspaceID: 9, listID: 1, itemID: 42, request: request); XCTFail("Missing explicit empty-board capability") } catch { }
        XCTAssertFalse(recorder.requests.contains { $0.httpMethod == "POST" })
    }
    private func install(_ recorder: HostedListRequestRecorder, body: String, capabilities: String? = nil) {
        let capabilityBody = capabilities ?? Self.capabilities
        URLProtocolMock.requestHandler = { request in
            recorder.append(request)
            let json = request.url!.path.hasSuffix("/paging/capabilities") ? capabilityBody : body
            return (HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!, Data(json.utf8))
        }
    }
    private func client() -> KanbanAPIClient {
        let configuration = URLSessionConfiguration.ephemeral; configuration.protocolClasses = [URLProtocolMock.self]
        return KanbanAPIClient(baseURL: URL(string: "http://localhost:5002")!, authService: LocalDevAuthService(userName: "fixture@example.test"), session: URLSession(configuration: configuration))
    }
    nonisolated private static func query(_ url: URL) -> [String: String] {
        Dictionary(uniqueKeysWithValues: (URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems ?? []).map { ($0.name, $0.value ?? "") })
    }
    nonisolated private static func body(_ request: URLRequest) -> Data? {
        if let body = request.httpBody { return body }
        guard let stream = request.httpBodyStream else { return nil }
        stream.open(); defer { stream.close() }
        var data = Data(), buffer = [UInt8](repeating: 0, count: 1024)
        while stream.hasBytesAvailable { let count = stream.read(&buffer, maxLength: buffer.count); if count <= 0 { break }; data.append(contentsOf: buffer.prefix(count)) }
        return data
    }
    nonisolated private static var capabilities: String {
        #"{"version":1,"defaultPageSize":50,"maxPageSize":100,"collections":["lists","list-anchors","list-before-anchors","list-append","list-items","list-item-anchors","list-item-before-anchors","list-item-completion-due-filters","list-item-title-notes-search","list-item-position","list-item-step","list-item-exact-conversion","list-item-conversion-recovery"]}"#
    }
    nonisolated private static var item: String {
        #"{"id":42,"workspaceId":9,"listId":1,"title":"raw","isCompleted":false,"sortOrder":10,"recurrenceKind":"None","recurrenceInterval":1}"#
    }
    nonisolated private static var items: String {
        "{\"items\":[\(item),\(item.replacingOccurrences(of: "\"id\":42", with: "\"id\":41").replacingOccurrences(of: "\"sortOrder\":10", with: "\"sortOrder\":11"))],\"nextCursor\":null,\"collectionVersion\":\"v1\",\"totalCount\":1000,\"itemCounts\":{\"openCount\":1000,\"completedCount\":0},\"isAnchoredWindow\":true}"
    }
}
nonisolated private final class HostedListRequestRecorder: @unchecked Sendable {
    private let lock = NSLock()
    private var values: [URLRequest] = []
    func append(_ value: URLRequest) { lock.withLock { values.append(value) } }
    var requests: [URLRequest] { lock.withLock { values } }
}
