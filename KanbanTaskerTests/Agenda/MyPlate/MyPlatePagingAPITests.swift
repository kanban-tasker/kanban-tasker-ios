import XCTest
@testable import KanbanTasker

@MainActor
final class MyPlatePagingAPITests: XCTestCase {
    private var query: MyPlatePageQuery {
        MyPlatePageQuery(scope: .all, workspaceID: 7, asOf: Date(timeIntervalSince1970: 1_791_007_200),
            timeZoneID: "America/New_York", query: " İ raw ", boardID: 3, priority: "None",
            includeArchived: true, grouping: .column, collectionVersion: "one")
    }

    func testPersonalSummaryUsesStableInputsAndDistinctMembershipCounts() async throws {
        let recorder = MyPlateRequestRecorder(); install(recorder, body: Self.summary)
        let result = try await makeClient().getMyPlateSummary(query)
        XCTAssertEqual(result.matchingCount, 600)
        XCTAssertEqual(result.personalCounts.membershipCount, 800)
        XCTAssertEqual(result.personalCounts.unrepresentedTaskCount, 100)
        let values = Self.parameters(recorder.snapshot.last!)
        XCTAssertEqual(values["policy"], "Personal")
        XCTAssertEqual(values["boardLabelStyle"], "WorkspaceQualified")
        XCTAssertEqual(values["grouping"], "column")
        XCTAssertEqual(values["asOf"], "2026-10-03T06:00:00.000Z")
        XCTAssertEqual(values["query"], "İ raw", "No client casing or diacritic policy replaces provider Fold")
        XCTAssertEqual(values["priority"], "None")
        XCTAssertEqual(values["includeArchived"], "true")
        XCTAssertEqual(values["collectionVersion"], "one")
        XCTAssertNil(values["workspaceId"]); XCTAssertNil(values["todayMode"])
        XCTAssertEqual(recorder.snapshot.map(\.path), ["/api/v1/paging/capabilities", "/api/v1/agenda/my-plate/summary"])
    }

    func testHeaderAndTaskSeeksKeepTheirResourceSpecificIdentitiesAndPin() async throws {
        let recorder = MyPlateRequestRecorder(); install(recorder, body: Self.groups)
        let groups = try await makeClient().getMyPlateGroupPage(query, page: MyPlateGroupRequest(beforeKey: "c:900"))
        XCTAssertEqual(groups.items.first?.key, "c:42")
        let headers = Self.parameters(recorder.snapshot.last!)
        XCTAssertEqual(headers["beforeGroupKey"], "c:900")
        XCTAssertEqual(headers["pageSize"], "5")
        XCTAssertNil(headers["beforeTaskId"])
        install(recorder, body: Self.tasks)
        let tasks = try await makeClient().getMyPlateGroupTaskPage(query, groupKey: "c:42", page: BoardPageRequest(beforeID: 900))
        XCTAssertEqual(tasks.items.first?.id, 42)
        let values = Self.parameters(recorder.snapshot.last!)
        XCTAssertEqual(values["beforeTaskId"], "900")
        XCTAssertEqual(values["groupKey"], "c:42")
        XCTAssertEqual(values["collectionVersion"], "one")
        XCTAssertEqual(values["asOf"], headers["asOf"])
        XCTAssertEqual(values["pageSize"], "50")
        XCTAssertNil(values["beforeGroupKey"])
        XCTAssertEqual(recorder.snapshot.count, 2, "Already pinned pages never drain or request previews")
    }

    func testBoardChoicesKeepDistinctIdsExactAuthoritativeLabelsAndReverseSeeks() async throws {
        let recorder = MyPlateRequestRecorder(); install(recorder, body: Self.boards)
        let result = try await makeClient().getMyPlateBoardChoicePage(query, page: BoardPageRequest(beforeID: 900))
        XCTAssertEqual(result.items.map(\.id), [42, 43])
        XCTAssertEqual(result.items.map(\.displayLabel), [" - Board ", " - Board "])
        let values = Self.parameters(recorder.snapshot.last!)
        XCTAssertEqual(values["beforeBoardId"], "900")
        XCTAssertEqual(values["policy"], "Personal")
        XCTAssertEqual(values["collectionVersion"], "one")
        XCTAssertNil(values["boardId"]); XCTAssertNil(values["priority"])
        XCTAssertNil(values["includeArchived"]); XCTAssertNil(values["grouping"])
        XCTAssertNil(values["beforeTaskId"])
    }

    func testCursorRetainsOriginalSeekAndSummaryOwnerWithoutExtraReads() async throws {
        let recorder = MyPlateRequestRecorder(); install(recorder, body: Self.groups)
        _ = try await makeClient().getMyPlateGroupPage(query, page: MyPlateGroupRequest(cursor: "owned", anchorKey: "c:42"))
        let values = Self.parameters(recorder.snapshot.last!)
        XCTAssertEqual(values["cursor"], "owned")
        XCTAssertEqual(values["anchorGroupKey"], "c:42")
        XCTAssertEqual(values["query"], "İ raw")
        XCTAssertEqual(values["collectionVersion"], "one")
        XCTAssertEqual(recorder.snapshot.count, 1)
    }

    func testInvalidScopePinAndOpposingSeekNeverDispatchHTTP() async {
        let recorder = MyPlateRequestRecorder(); install(recorder, body: "{}")
        var missingPin = query; missingPin.collectionVersion = nil
        var invalidScope = query; invalidScope.scope = .current; invalidScope.workspaceID = 0
        var invalidZone = query; invalidZone.timeZoneID = "Not/AZone"
        for invalid in [missingPin, invalidScope, invalidZone] {
            do { _ = try await makeClient().getMyPlateGroupPage(invalid, page: MyPlateGroupRequest()); XCTFail("Invalid owner dispatched") }
            catch { }
        }
        do {
            _ = try await makeClient().getMyPlateGroupPage(query, page: MyPlateGroupRequest(anchorKey: "c:1", beforeKey: "c:2"))
            XCTFail("Opposing header seeks dispatched")
        } catch { }
        do {
            _ = try await makeClient().getMyPlateGroupTaskPage(query, groupKey: "c:1", page: BoardPageRequest(pageSize: 51))
            XCTFail("Oversized task page dispatched")
        } catch { }
        XCTAssertTrue(recorder.snapshot.isEmpty)
    }

    func testWrongRevisionIgnoredAnchorForeignTasksAndDistinctCountMismatchFailClosed() async {
        let recorder = MyPlateRequestRecorder()
        for body in [Self.tasks.replacingOccurrences(of: "\"collectionVersion\":\"one\"", with: "\"collectionVersion\":\"two\""),
                     Self.tasks.replacingOccurrences(of: "\"boardId\":3", with: "\"boardId\":4"),
                     Self.tasks.replacingOccurrences(of: "\"isAnchoredWindow\":true", with: "\"isAnchoredWindow\":false")] {
            install(recorder, body: body)
            do { _ = try await makeClient().getMyPlateGroupTaskPage(query, groupKey: "c:42", page: BoardPageRequest(beforeID: 900)); XCTFail("Invalid page accepted") }
            catch { }
        }
        install(recorder, body: Self.groups)
        do { _ = try await makeClient().getMyPlateGroupPage(query, page: MyPlateGroupRequest(anchorKey: "c:41")); XCTFail("Ignored header anchor accepted") }
        catch { }
        install(recorder, body: Self.summary.replacingOccurrences(of: "\"matchingCount\":600", with: "\"matchingCount\":800"))
        do { _ = try await makeClient().getMyPlateSummary(query); XCTFail("Membership is not a distinct denominator") }
        catch { }
    }

    func testMissingPersonalCapabilityCannotFallbackToLegacyMyPlateSnapshot() async {
        let recorder = MyPlateRequestRecorder()
        URLProtocolMock.requestHandler = { @Sendable request in
            recorder.append(request.url!)
            return Self.response(request, body: #"{"version":1,"defaultPageSize":50,"maxPageSize":100,"collections":["agenda-groups","agenda-summary"]}"#)
        }
        do { _ = try await makeClient().getMyPlateSummary(query); XCTFail("Legacy grouping cannot substitute Personal policy") }
        catch { }
        XCTAssertEqual(recorder.snapshot.map(\.path), ["/api/v1/paging/capabilities"])
    }

    private func install(_ recorder: MyPlateRequestRecorder, body: String) {
        URLProtocolMock.requestHandler = { @Sendable request in
            recorder.append(request.url!)
            return Self.response(request, body: request.url?.path == "/api/v1/paging/capabilities" ? Self.capabilities : body)
        }
    }
    nonisolated private static var capabilities: String {
        #"{"version":1,"defaultPageSize":50,"maxPageSize":100,"collections":["personal-group-policy","personal-group-before-anchors","personal-board-choice-anchors"]}"#
    }
    nonisolated private static var summary: String {
        #"{"totalCount":700,"matchingCount":600,"openCount":650,"overdueCount":100,"highCount":200,"collectionVersion":"one","personalCounts":{"membershipCount":800,"representedTaskCount":500,"unrepresentedTaskCount":100}}"#
    }
    nonisolated private static var groups: String {
        #"{"items":[{"key":"c:42","title":"Open ","totalCount":500}],"nextCursor":null,"collectionVersion":"one","totalCount":25,"isAnchoredWindow":true}"#
    }
    nonisolated private static var tasks: String {
        #"{"items":[{"id":42,"boardId":3,"workspaceId":7,"title":"Task","category":"Open ","positionKey":42}],"nextCursor":null,"collectionVersion":"one","totalCount":500,"isAnchoredWindow":true}"#
    }
    nonisolated private static var boards: String {
        #"{"items":[{"id":42,"workspaceId":7,"workspaceName":"","name":"Board ","displayLabel":" - Board "},{"id":43,"workspaceId":7,"workspaceName":"","name":"Board ","displayLabel":" - Board "}],"nextCursor":null,"collectionVersion":"one","totalCount":500,"isAnchoredWindow":true}"#
    }
    nonisolated private static func parameters(_ url: URL) -> [String: String] {
        Dictionary(uniqueKeysWithValues: URLComponents(url: url, resolvingAgainstBaseURL: false)!.queryItems!.map { ($0.name, $0.value ?? "") })
    }
    nonisolated private static func response(_ request: URLRequest, body: String) -> (HTTPURLResponse, Data) {
        (HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!, Data(body.utf8))
    }
    private func makeClient() -> KanbanAPIClient {
        let configuration = URLSessionConfiguration.ephemeral; configuration.protocolClasses = [URLProtocolMock.self]
        return KanbanAPIClient(baseURL: URL(string: "http://localhost:5002")!,
            authService: LocalDevAuthService(userName: "fixture@example.test"), session: URLSession(configuration: configuration))
    }
}

nonisolated private final class MyPlateRequestRecorder: @unchecked Sendable {
    private let lock = NSLock()
    private var urls: [URL] = []
    func append(_ url: URL) { lock.withLock { urls.append(url) } }
    var snapshot: [URL] { lock.withLock { urls } }
}
