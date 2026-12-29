import XCTest
@testable import KanbanTasker

@MainActor
final class HomePagingAPITests: XCTestCase {
    nonisolated private static var smallSummary: String {
        let empty = #"{"items":[],"collectionVersion":"one","totalCount":0}"#
        let task = #"{"items":[{"id":42,"boardId":3,"workspaceId":7,"title":"Task","category":"Open","positionKey":42}],"collectionVersion":"one","totalCount":1}"#
        return """
        {"homeCounts":{"dueTodayCount":1,"attentionCount":0,"upcomingCount":1,"highPriorityCount":1,
        "listItemsDueTodayCount":0,"distinctTaskUnionCount":1,"allFocusCount":1},"collectionVersion":"one",
        "homeBootstrap":{"dueToday":\(task),"attention":\(empty),"upcoming":\(task),"highPriority":\(task),"listItems":\(empty)}}
        """
    }

    func testColdHomeAcceptsCompletePinnedPagesOnceWithoutSectionFanout() async throws {
        let recorder = HomeRequestRecorder()
        install(recorder, body: Self.smallSummary)
        let viewport = HomeAgendaViewport()
        defer { viewport.close() }
        await viewport.refresh(api: makeClient(), scope: .current, workspaceID: 7,
            timeZoneID: "America/New_York", revision: 1, accountIdentity: "A")
        XCTAssertNil(viewport.errorMessage)
        XCTAssertEqual(viewport.tasks[.highPriority]?.items.map(\.id), [42])
        XCTAssertEqual(viewport.tasks[.attention]?.totalCount, 0)
        XCTAssertEqual(viewport.listItems?.collectionVersion, "one")
        XCTAssertEqual(viewport.summary?.homeCounts.allFocusCount, 1)
        XCTAssertNil(viewport.summary?.homeBootstrap)
        XCTAssertEqual(recorder.snapshot.map(\.path), ["/api/v1/paging/capabilities", "/api/v1/agenda/today/summary"])
        let summaryURL = try XCTUnwrap(recorder.snapshot.last)
        XCTAssertEqual(Self.parameters(summaryURL)["includeHomeBootstrap"], "true")
        // A later read must reach the server. This fixture intentionally returns no page.
        _ = await viewport.tasks[.highPriority]?.refresh()
        XCTAssertEqual(recorder.snapshot.last?.path, "/api/v1/agenda/today-high/tasks")
    }

    func testBootstrapRejectsForeignRowsVersionDriftAndIncompleteCounts() async throws {
        var initial = query
        initial.collectionVersion = nil
        initial.includeHomeBootstrap = true
        for body in [
            Self.smallSummary.replacingOccurrences(of: #""workspaceId":7"#, with: #""workspaceId":8"#),
            Self.smallSummary.replacingOccurrences(of: #""collectionVersion":"one","totalCount":0"#,
                                                  with: #""collectionVersion":"two","totalCount":0"#),
            Self.smallSummary.replacingOccurrences(of: #""totalCount":1"#, with: #""totalCount":2"#),
            Self.smallSummary.replacingOccurrences(of: #""totalCount":1"#, with: #""totalCount":1,"nextCursor":"more""#)
        ] {
            install(HomeRequestRecorder(), body: body)
            do {
                _ = try await makeClient().getHomeAgendaSummary(initial)
                XCTFail("Inconsistent bootstrap should fail")
            } catch let error as APIError {
                XCTAssertEqual(error.statusCode, 502)
            }
        }
        install(HomeRequestRecorder(), body: Self.summary)
        let fallback = try await makeClient().getHomeAgendaSummary(initial)
        XCTAssertNil(fallback.homeBootstrap)
    }

    func testHomeNamespacesSeparateDuplicateTaskSectionAndListIntegerIds() {
        let due = AgendaScrollTargetIdentity(namespace: "owner:task:today-due", itemID: 42).targetID
        let attention = AgendaScrollTargetIdentity(namespace: "owner:task:today-attention", itemID: 42).targetID
        let list = AgendaScrollTargetIdentity(namespace: "owner:list-item:today", itemID: 42).targetID
        XCTAssertEqual(Set([due, attention, list].compactMap { $0 }).count, 3)
        XCTAssertNil(AgendaScrollTargetIdentity(namespace: nil, itemID: 42).targetID,
            "Other callers retain their existing integer scroll identity")
    }

    func testFoundationSevenDayBoundaryPreservesDSTCivilTimeGapAndFold() throws {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = try XCTUnwrap(TimeZone(identifier: "America/New_York"))
        let cases: [(DateComponents, DateComponents, TimeInterval)] = [
            (DateComponents(year: 2026, month: 3, day: 1, hour: 10), DateComponents(year: 2026, month: 3, day: 8, hour: 10), 167 * 3_600),
            (DateComponents(year: 2026, month: 3, day: 1, hour: 2, minute: 30), DateComponents(year: 2026, month: 3, day: 8, hour: 3, minute: 30), 168 * 3_600),
            (DateComponents(year: 2026, month: 10, day: 25, hour: 1, minute: 30), DateComponents(year: 2026, month: 11, day: 1, hour: 1, minute: 30), 168 * 3_600)
        ]
        for (components, expected, elapsed) in cases {
            let start = try XCTUnwrap(calendar.date(from: components))
            let end = try XCTUnwrap(calendar.date(byAdding: .day, value: 7, to: start))
            let actual = calendar.dateComponents([.year, .month, .day, .hour, .minute], from: end)
            XCTAssertEqual(actual.year, expected.year); XCTAssertEqual(actual.month, expected.month)
            XCTAssertEqual(actual.day, expected.day); XCTAssertEqual(actual.hour, expected.hour)
            XCTAssertEqual(actual.minute, expected.minute ?? 0)
            XCTAssertEqual(end.timeIntervalSince(start), elapsed)
        }
    }

    private var query: HomePageQuery {
        HomePageQuery(scope: .current, workspaceID: 7, asOf: Date(timeIntervalSince1970: 1_791_007_200),
            timeZoneID: "America/New_York", collectionVersion: "one")
    }

    func testSummaryUsesStableHomeContractAndFullDistinctCountsWithoutPreviewReads() async throws {
        let recorder = HomeRequestRecorder()
        install(recorder, body: Self.summary)
        let result = try await makeClient().getHomeAgendaSummary(query)
        XCTAssertEqual(result.homeCounts.allFocusCount, 2_000)
        XCTAssertEqual(result.homeCounts.distinctTaskUnionCount, 1_500)
        XCTAssertEqual(recorder.snapshot.map(\.path), ["/api/v1/paging/capabilities", "/api/v1/agenda/today/summary"])
        let values = Self.parameters(recorder.snapshot[1])
        XCTAssertEqual(values["todayMode"], "Home")
        XCTAssertEqual(values["asOf"], "2026-10-03T06:00:00.000Z")
        XCTAssertEqual(values["timeZoneId"], "America/New_York")
        XCTAssertEqual(values["collectionVersion"], "one")
        XCTAssertNil(values["includeHomeBootstrap"])
        XCTAssertEqual(values["workspaceId"], "7")
        XCTAssertNil(values["date"])
        XCTAssertNil(values["from"])
        XCTAssertNil(values["to"])
    }

    func testTaskAndListReverseUseResourceSpecificAnchorsAndSamePinnedOwner() async throws {
        let taskRecorder = HomeRequestRecorder()
        install(taskRecorder, body: Self.taskPage)
        let tasks = try await makeClient().getHomeTaskPage(section: .attention, query: query,
            page: BoardPageRequest(beforeID: 200))
        XCTAssertEqual(tasks.totalCount, 500)
        XCTAssertEqual(tasks.items.first?.id, 42)
        let taskURL = taskRecorder.snapshot.last!
        XCTAssertEqual(taskURL.path, "/api/v1/agenda/today-attention/tasks")
        let taskValues = Self.parameters(taskURL)
        XCTAssertEqual(taskValues["beforeTaskId"], "200")
        XCTAssertEqual(taskValues["order"], "DuePriority")
        XCTAssertNil(taskValues["beforeItemId"])

        let listRecorder = HomeRequestRecorder()
        install(listRecorder, body: Self.listPage)
        let list = try await makeClient().getHomeListItemPage(query: query, page: BoardPageRequest(beforeID: 200))
        XCTAssertEqual(list.totalCount, 500)
        let listURL = listRecorder.snapshot.last!
        XCTAssertEqual(listURL.path, "/api/v1/agenda/today/list-items")
        let values = Self.parameters(listURL)
        XCTAssertEqual(values["beforeItemId"], "200")
        XCTAssertEqual(values["collectionVersion"], "one")
        XCTAssertEqual(values["asOf"], taskValues["asOf"])
        XCTAssertEqual(values["timeZoneId"], taskValues["timeZoneId"])
        XCTAssertEqual(values["pageSize"], "50")
        XCTAssertNil(values["beforeTaskId"])
        XCTAssertNil(values["anchorTaskId"])
        XCTAssertNil(values["order"])
        XCTAssertNil(values["todayMode"])
    }

    func testContinuationRetainsQueryPinAndAllScopeWithoutCapabilityFanout() async throws {
        let recorder = HomeRequestRecorder()
        install(recorder, body: Self.listPage.replacingOccurrences(of: ",\"totalCount\":500", with: ""))
        var all = query
        all.scope = .all
        _ = try await makeClient().getHomeListItemPage(query: all,
            page: BoardPageRequest(cursor: "owned", anchorID: 200))
        XCTAssertEqual(recorder.snapshot.count, 1)
        let values = Self.parameters(recorder.snapshot[0])
        XCTAssertEqual(values["scope"], "all")
        XCTAssertNil(values["workspaceId"])
        XCTAssertEqual(values["anchorItemId"], "200")
        XCTAssertEqual(values["cursor"], "owned")
        XCTAssertEqual(values["collectionVersion"], "one")
    }

    func testInvalidScopeVersionZoneAndSeekCannotDispatchHTTP() async {
        let recorder = HomeRequestRecorder()
        install(recorder, body: "{}")
        var noVersion = query; noVersion.collectionVersion = nil
        var badScope = query; badScope.workspaceID = 0
        var badZone = query; badZone.timeZoneID = "Not/AZone"
        for invalid in [noVersion, badScope, badZone] {
            do {
                _ = try await makeClient().getHomeListItemPage(query: invalid, page: BoardPageRequest())
                XCTFail("Invalid Home owner cannot dispatch")
            } catch { }
        }
        for invalid in [BoardPageRequest(pageSize: 51), BoardPageRequest(anchorID: 0),
                        BoardPageRequest(anchorID: 42, beforeID: 200)] {
            do {
                _ = try await makeClient().getHomeTaskPage(section: .dueToday, query: query, page: invalid)
                XCTFail("Invalid Home position cannot dispatch")
            } catch { }
        }
        XCTAssertTrue(recorder.snapshot.isEmpty)
    }

    func testWrongRevisionForeignRowsAndMalformedCountsFailClosed() async {
        for body in [Self.listPage.replacingOccurrences(of: "\"workspaceId\":7", with: "\"workspaceId\":8"),
                     Self.listPage.replacingOccurrences(of: "\"collectionVersion\":\"one\"", with: "\"collectionVersion\":\"two\""),
                     Self.listPage.replacingOccurrences(of: "\"isAnchoredWindow\":true", with: "\"isAnchoredWindow\":false"),
                     Self.listPage.replacingOccurrences(of: ",\"totalCount\":500", with: "")] {
            install(HomeRequestRecorder(), body: body)
            do {
                _ = try await makeClient().getHomeListItemPage(query: query, page: BoardPageRequest(beforeID: 200))
                XCTFail("Foreign, unpinned or ignored seek cannot publish")
            } catch { }
        }
        install(HomeRequestRecorder(), body: Self.summary.replacingOccurrences(of: "\"allFocusCount\":2000", with: "\"allFocusCount\":2001"))
        do {
            _ = try await makeClient().getHomeAgendaSummary(query)
            XCTFail("Distinct union counts cannot be inferred from partial rows")
        } catch { }
    }

    func testMissingHomeCapabilityNeverFallsBackToLegacyPreviewOrSnapshot() async {
        let recorder = HomeRequestRecorder()
        URLProtocolMock.requestHandler = { @Sendable request in
            recorder.append(request.url!)
            return Self.response(request, body: #"{"version":1,"defaultPageSize":50,"maxPageSize":100,"collections":["agenda-summary"]}"#)
        }
        do {
            _ = try await makeClient().getHomeAgendaSummary(query)
            XCTFail("Unsupported Home contract cannot publish partial previews")
        } catch { }
        XCTAssertEqual(recorder.snapshot.map(\.path), ["/api/v1/paging/capabilities"])
    }

    private func install(_ recorder: HomeRequestRecorder, body: String) {
        URLProtocolMock.requestHandler = { @Sendable request in
            recorder.append(request.url!)
            return Self.response(request, body: request.url?.path == "/api/v1/paging/capabilities" ? Self.capabilities : body)
        }
    }

    nonisolated private static var capabilities: String {
        #"{"version":1,"defaultPageSize":50,"maxPageSize":100,"collections":["today-home","today-home-list-items","today-home-before-anchors"]}"#
    }
    nonisolated private static var summary: String {
        #"{"homeCounts":{"dueTodayCount":500,"attentionCount":500,"upcomingCount":500,"highPriorityCount":500,"listItemsDueTodayCount":500,"distinctTaskUnionCount":1500,"allFocusCount":2000},"collectionVersion":"one"}"#
    }
    nonisolated private static var taskPage: String {
        #"{"items":[{"id":42,"boardId":3,"workspaceId":7,"title":"Task","category":"Open","positionKey":42}],"nextCursor":"older","collectionVersion":"one","totalCount":500,"isAnchoredWindow":true}"#
    }
    nonisolated private static var listPage: String {
        #"{"items":[{"id":42,"listId":2,"workspaceId":7,"title":"List item","isCompleted":false,"sortOrder":0,"recurrenceKind":"None","recurrenceInterval":1}],"nextCursor":"older","collectionVersion":"one","totalCount":500,"isAnchoredWindow":true}"#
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

nonisolated private final class HomeRequestRecorder: @unchecked Sendable {
    private let lock = NSLock()
    private var urls: [URL] = []
    func append(_ url: URL) { lock.withLock { urls.append(url) } }
    var snapshot: [URL] { lock.withLock { urls } }
}
