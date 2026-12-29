import XCTest
@testable import KanbanTasker

@MainActor
final class CalendarPagingAPITests: XCTestCase {
    private let query = CalendarPageQuery(scope: .current, workspaceID: 7,
        fromDate: "2026-10-01", toDate: "2026-11-01", timeZoneID: "America/New_York")

    private let invalidVersions = ["", " \t\n", "\u{2003}", String(repeating: "x", count: 257),
                                   String(repeating: "📅", count: 129)]

    private func stubCalendar(_ recorder: CalendarRequestRecorder, page: String, summary: String) {
        URLProtocolMock.requestHandler = { @Sendable request in
            let url = try XCTUnwrap(request.url)
            recorder.append(url)
            switch url.path {
            case "/api/v1/paging/capabilities": return Self.response(request, body: Self.capabilities)
            case "/api/v1/agenda/calendar/days": return Self.response(request, body: summary)
            case "/api/v1/agenda/calendar/days/2026-10-02/tasks": return Self.response(request, body: page)
            default: throw URLError(.badURL)
            }
        }
    }

    func testInvalidCalendarVersionsRejectedBeforeDispatchAndOnBothResponses() async throws {
        defer { URLProtocolMock.requestHandler = nil }
        let client = makeClient()
        for version in invalidVersions {
            let recorder = CalendarRequestRecorder()
            let encoded = String(decoding: try JSONEncoder().encode(version), as: UTF8.self)
            stubCalendar(recorder, page: Self.page.replacingOccurrences(of: #""one""#, with: encoded),
                         summary: Self.summary.replacingOccurrences(of: #""one""#, with: encoded))
            var pinned = query
            pinned.collectionVersion = version
            do {
                _ = try await client.getCalendarDaysSummary(pinned)
                XCTFail("Malformed pin dispatched")
            } catch let error as APIError { XCTAssertEqual(error.statusCode, 400) }
            XCTAssertTrue(recorder.snapshot.isEmpty)
            do {
                _ = try await client.getCalendarDaysSummary(query)
                XCTFail("Malformed summary version accepted")
            } catch let error as APIError { XCTAssertEqual(error.statusCode, 502) }
            do {
                _ = try await client.getCalendarDayTaskPage(query, date: "2026-10-02", page: BoardPageRequest())
                XCTFail("Malformed day version accepted")
            } catch let error as APIError { XCTAssertEqual(error.statusCode, 502) }
        }
    }

    func testCalendarVersionRoundTripPreservesExactUTF16BoundaryAndWhitespace() async throws {
        defer { URLProtocolMock.requestHandler = nil }
        let client = makeClient()
        for version in [String(repeating: "a", count: 256), String(repeating: "📅", count: 128), "  opaque  "] {
            let recorder = CalendarRequestRecorder()
            stubCalendar(recorder, page: Self.page.replacingOccurrences(of: "one", with: version),
                         summary: Self.summary.replacingOccurrences(of: "one", with: version))
            let page = try await client.getCalendarDayTaskPage(query, date: "2026-10-02", page: BoardPageRequest())
            var pinned = query
            pinned.collectionVersion = page.collectionVersion
            let summary = try await client.getCalendarDaysSummary(pinned)
            let url = try XCTUnwrap(recorder.snapshot.last)
            XCTAssertEqual(Self.parameters(url)["collectionVersion"], version)
            XCTAssertEqual(summary.collectionVersion, version)
        }
    }

    func testMalformedEmptyDayCannotRetireCalendarPinsBeforeValidatedRetryWithSurvivor() async throws {
        defer { URLProtocolMock.requestHandler = nil }
        let date = "2026-10-02"
        let all = CalendarPageQuery(scope: .all, workspaceID: nil, fromDate: query.fromDate,
                                    toDate: query.toDate, timeZoneID: query.timeZoneID)
        for scope in [query, all] {
            let recorder = CalendarRequestRecorder()
            let client = makeClient()
            let viewport = CalendarAgendaViewport()
            let current = #"{"id":42,"boardId":3,"workspaceId":7,"title":"Date only","category":"Open","positionKey":42,"dueAt":"2026-10-02T00:00:00Z"}"#
            let survivor = #"{"id":43,"boardId":4,"workspaceId":\#(scope.scope == .all ? 8 : 7),"title":"Timed","category":"Open","positionKey":43,"startAt":"2026-10-02T23:00:00Z","dueAt":"2026-10-03T00:00:00Z"}"#
            func refresh(_ revision: Int) async {
                await viewport.refresh(api: client, summaryQuery: scope, dayQuery: scope, date: date,
                                       revision: revision, accountIdentity: "fixture-account")
            }
            stubCalendar(recorder,
                page: #"{"items":[\#(current),\#(survivor)],"totalCount":2,"collectionVersion":"one"}"#,
                summary: #"{"days":[{"date":"2026-10-02","totalCount":2}],"collectionVersion":"one"}"#)
            await refresh(1)
            let window = try XCTUnwrap(viewport.tasks)
            XCTAssertEqual(window.items.map(\.id), [42, 43])
            window.visibleTaskID = 42
            window.pinnedTaskIDs = [42, 43, 99]
            for version in invalidVersions {
                let encoded = String(decoding: try JSONEncoder().encode(version), as: UTF8.self)
                stubCalendar(recorder,
                    page: #"{"items":[],"totalCount":0,"isAnchoredWindow":false,"collectionVersion":\#(encoded)}"#,
                    summary: #"{"days":[],"collectionVersion":\#(encoded)}"#)
                await refresh(2)
                let display = viewport.presentation(summaryQuery: scope, dayQuery: scope, date: date,
                                                    accountIdentity: "fixture-account")
                XCTAssertNotNil(display.errorMessage)
                XCTAssertEqual(window.failureStatusCode, 502)
                XCTAssertFalse(viewport.isLoading)
                XCTAssertEqual(display.selectedTasks.map(\.id), [42, 43])
                XCTAssertEqual(window.visibleTaskID, 42)
                XCTAssertEqual(window.pinnedTaskIDs, [42, 43, 99])
                XCTAssertEqual(display.selectedTaskCount, 2)
                XCTAssertEqual(display.summary?.count(on: date), 2)
                XCTAssertEqual(display.summary?.collectionVersion, "one")
            }
            XCTAssertEqual(recorder.snapshot.filter { $0.path.hasSuffix("/days") }.count, 1)
            XCTAssertEqual(recorder.snapshot.filter { $0.path.hasSuffix("/tasks") }.count, 1 + invalidVersions.count)

            // An unanchored complete response may omit isAnchoredWindow.
            stubCalendar(recorder,
                page: #"{"items":[\#(survivor)],"totalCount":1,"collectionVersion":"two"}"#,
                summary: #"{"days":[{"date":"2026-10-02","totalCount":1}],"collectionVersion":"two"}"#)
            await refresh(2)
            XCTAssertNil(viewport.errorMessage)
            XCTAssertNil(window.errorMessage)
            XCTAssertEqual(window.items.map(\.id), [43])
            XCTAssertEqual(window.visibleTaskID, 43)
            XCTAssertEqual(window.pinnedTaskIDs, [43, 99])
            XCTAssertEqual(window.totalCount, 1)
            XCTAssertEqual(viewport.summary?.count(on: date), 1)
            XCTAssertEqual(viewport.summary?.collectionVersion, "two")
        }
    }

    func testNearestBeforePreservesDateBasisOrderScopeAndFullCount() async throws {
        let recorder = CalendarRequestRecorder()
        URLProtocolMock.requestHandler = { @Sendable request in
            recorder.append(request.url!)
            return Self.response(request, body: request.url?.path == "/api/v1/paging/capabilities" ? Self.capabilities : Self.page)
        }
        let page = try await makeClient().getCalendarDayTaskPage(query, date: "2026-10-02", page: BoardPageRequest(beforeID: 200))
        XCTAssertEqual(page.items.map(\.id), [42])
        XCTAssertEqual(page.totalCount, 10_000)
        XCTAssertEqual(recorder.snapshot.count, 2)
        let url = recorder.snapshot[1]
        XCTAssertEqual(url.path, "/api/v1/agenda/calendar/days/2026-10-02/tasks")
        let parameters = Self.parameters(url)
        XCTAssertEqual(parameters["beforeTaskId"], "200")
        XCTAssertEqual(parameters["sort"], "raw-due-priority")
        XCTAssertEqual(parameters["dayBasis"], "CivilDueDate")
        XCTAssertTrue(query.identity.contains("CivilDueDate"))
        XCTAssertEqual(parameters["scope"], "current")
        XCTAssertEqual(parameters["workspaceId"], "7")
        XCTAssertEqual(parameters["timeZoneId"], "America/New_York")
        XCTAssertEqual(parameters["pageSize"], "50")
        XCTAssertNil(parameters["anchorTaskId"])
    }

    func testSummaryCarriesPinnedVersionWithoutLoadingTaskPages() async throws {
        let recorder = CalendarRequestRecorder()
        URLProtocolMock.requestHandler = { @Sendable request in
            recorder.append(request.url!)
            return Self.response(request, body: request.url?.path == "/api/v1/paging/capabilities" ? Self.capabilities : Self.summary)
        }
        var pinned = query
        pinned.collectionVersion = "one"
        let summary = try await makeClient().getCalendarDaysSummary(pinned)
        XCTAssertEqual(summary.count(on: "2026-10-02"), 10_000)
        XCTAssertEqual(recorder.snapshot.count, 2)
        XCTAssertEqual(recorder.snapshot[1].path, "/api/v1/agenda/calendar/days")
        XCTAssertEqual(Self.parameters(recorder.snapshot[1])["dayBasis"], "CivilDueDate")
        XCTAssertEqual(Self.parameters(recorder.snapshot[1])["sort"], "raw-due-priority")
        XCTAssertEqual(Self.parameters(recorder.snapshot[1])["collectionVersion"], "one")
    }

    func testMalformedPathDateAndInvalidSeekCannotDispatchHTTP() async {
        let recorder = CalendarRequestRecorder()
        URLProtocolMock.requestHandler = { @Sendable request in
            recorder.append(request.url!)
            return Self.response(request, body: "{}")
        }
        for date in ["2026-10-02/other", "2026-10-2", "2026-10-32", "2026-11-01"] {
            do {
                _ = try await makeClient().getCalendarDayTaskPage(query, date: date, page: BoardPageRequest())
                XCTFail("Malformed or out-of-range date cannot dispatch")
            } catch { }
        }
        for seek in [BoardPageRequest(pageSize: 51), BoardPageRequest(anchorID: 0), BoardPageRequest(anchorID: 200, beforeID: 42)] {
            do {
                _ = try await makeClient().getCalendarDayTaskPage(query, date: "2026-10-02", page: seek)
                XCTFail("Invalid seek cannot dispatch")
            } catch { }
        }
        XCTAssertTrue(recorder.snapshot.isEmpty)
    }

    func testForeignWrongDayAndIgnoredReverseResponsesCannotPublish() async {
        for invalid in [Self.page.replacingOccurrences(of: "\"workspaceId\":7", with: "\"workspaceId\":8"),
                        Self.page.replacingOccurrences(of: "2026-10-02T12:00:00Z", with: "2026-10-03T12:00:00Z"),
                        Self.page.replacingOccurrences(of: "\"id\":42", with: "\"id\":200"),
                        Self.page.replacingOccurrences(of: "\"isAnchoredWindow\":true", with: "\"isAnchoredWindow\":false")] {
            URLProtocolMock.requestHandler = { @Sendable request in
                Self.response(request, body: request.url?.path == "/api/v1/paging/capabilities" ? Self.capabilities : invalid)
            }
            do {
                _ = try await makeClient().getCalendarDayTaskPage(query, date: "2026-10-02", page: BoardPageRequest(beforeID: 200))
                XCTFail("Foreign, wrong-day or ignored seeks cannot publish")
            } catch { }
        }
    }

    func testFloatingAndTimedUTCNonLocalMidnightUseDifferentDays() async throws {
        for field in ["", #","startAt":"2026-10-02T23:00:00Z""#, #","endAt":"2026-10-03T01:00:00Z""#] {
            let body = Self.page.replacingOccurrences(of: #""2026-10-02T12:00:00Z""#,
                                                      with: #""2026-10-03T00:00:00Z""# + field)
            URLProtocolMock.requestHandler = { @Sendable request in
                Self.response(request, body: request.url?.path == "/api/v1/paging/capabilities" ? Self.capabilities : body)
            }
            let client = makeClient()
            let valid = field.isEmpty ? "2026-10-03" : "2026-10-02"
            let invalid = field.isEmpty ? "2026-10-02" : "2026-10-03"
            let page = try await client.getCalendarDayTaskPage(query, date: valid, page: BoardPageRequest())
            XCTAssertEqual(page.items.map(\.id), [42])
            do {
                _ = try await client.getCalendarDayTaskPage(query, date: invalid, page: BoardPageRequest())
                XCTFail("A wrong-day task must not be published")
            } catch let error as APIError { XCTAssertEqual(error.statusCode, 502) }
        }
    }

    func testAdjacentDayProjectionForOffsetsAndDST() async throws {
        for (zone, instant, expected) in [
            ("UTC", "2026-10-03T00:00:00Z", "2026-10-03"),
            ("Asia/Kathmandu", "2026-10-02T18:15:00Z", "2026-10-03"),
            ("America/Detroit", "2026-10-03T03:59:59Z", "2026-10-02"),
            ("America/Detroit", "2026-10-03T04:00:00Z", "2026-10-03"),
            ("Australia/Lord_Howe", "2026-10-04T13:00:00Z", "2026-10-05"),
            ("America/Los_Angeles", "2026-10-03T00:00:00Z", "2026-10-03")
        ] {
            let body = Self.page.replacingOccurrences(of: "2026-10-02T12:00:00Z", with: instant)
            URLProtocolMock.requestHandler = { @Sendable request in
                Self.response(request, body: request.url?.path == "/api/v1/paging/capabilities" ? Self.capabilities : body)
            }
            let local = CalendarPageQuery(scope: .all, workspaceID: nil, fromDate: query.fromDate,
                                          toDate: query.toDate, timeZoneID: zone)
            let page = try await makeClient().getCalendarDayTaskPage(local, date: expected, page: BoardPageRequest())
            XCTAssertEqual(page.items.map(\.id), [42], zone)
        }
    }

    func testUnsupportedServerHasNoCompleteSnapshotFallback() async {
        let recorder = CalendarRequestRecorder()
        URLProtocolMock.requestHandler = { @Sendable request in
            recorder.append(request.url!)
            return Self.response(request, body: #"{"version":1,"defaultPageSize":50,"maxPageSize":100,"collections":[]}"#)
        }
        do {
            _ = try await makeClient().getCalendarDaysSummary(query)
            XCTFail("Unsupported bounded Calendar cannot read complete snapshots")
        } catch { }
        XCTAssertEqual(recorder.snapshot.count, 1)
        XCTAssertEqual(recorder.snapshot.first?.path, "/api/v1/paging/capabilities")
    }

    nonisolated private static var capabilities: String {
        #"{"version":1,"defaultPageSize":50,"maxPageSize":100,"collections":["calendar-days","calendar-day-anchors","calendar-day-before-anchors","calendar-day-raw-due-priority"]}"#
    }
    nonisolated private static var summary: String {
        #"{"days":[{"date":"2026-10-02","totalCount":10000}],"collectionVersion":"one"}"#
    }
    nonisolated private static var page: String {
        #"{"items":[{"id":42,"boardId":3,"workspaceId":7,"title":"Task","category":"Open","positionKey":42,"dueAt":"2026-10-02T12:00:00Z"}],"nextCursor":"older","collectionVersion":"one","totalCount":10000,"isAnchoredWindow":true}"#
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

nonisolated private final class CalendarRequestRecorder: @unchecked Sendable {
    private let lock = NSLock()
    private var urls: [URL] = []
    func append(_ url: URL) { lock.withLock { urls.append(url) } }
    var snapshot: [URL] { lock.withLock { urls } }
}
