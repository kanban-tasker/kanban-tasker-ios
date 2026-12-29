import XCTest
@testable import KanbanTasker

@MainActor
final class SchedulerPagingAPITests: XCTestCase {
    func testPositiveOffsetsAndLiteralPlusInCursorArePercentEncodedOnce() async throws {
        let recorder = SchedulerURLRecorder()
        URLProtocolMock.requestHandler = { @Sendable request in
            recorder.append(request.url!)
            return Self.response(request, body: request.url!.path.hasSuffix("capabilities") ? SchedulerFixture.capabilities : SchedulerFixture.pageJSON())
        }
        for zone in ["Europe/Berlin", "Asia/Kathmandu"] {
            var calendar = Calendar(identifier: .gregorian)
            calendar.timeZone = TimeZone(identifier: zone)!
            let query = try SchedulerPageQuery(scope: .current, workspaceID: 7,
                selectedDate: SchedulerFixture.date("2026-10-03T12:00:00Z"), mode: .day, calendar: calendar)
            _ = try await client().getSchedulePage(query, page: BoardPageRequest(cursor: "fixture+cursor%2B"),
                projectionID: SchedulerFixture.projection, collectionVersion: "one")
            let url = try XCTUnwrap(recorder.urls.last)
            let components = try XCTUnwrap(URLComponents(url: url, resolvingAgainstBaseURL: false))
            let encoded = try XCTUnwrap(components.percentEncodedQuery)
            XCTAssertFalse(encoded.contains("+"))
            XCTAssertTrue(encoded.contains("%2B"))
            let fields = Dictionary(uniqueKeysWithValues: components.queryItems!.map { ($0.name, $0.value!) })
            XCTAssertEqual(fields["from"], query.parameters().first { $0.name == "from" }?.value)
            XCTAssertEqual(fields["to"], query.parameters().first { $0.name == "to" }?.value)
            XCTAssertEqual(fields["cursor"], "fixture+cursor%2B")
        }
    }

    func testNamedZoneIsSentOnInitialCursorSeekAndDaysRequests() async throws {
        let recorder = SchedulerURLRecorder()
        URLProtocolMock.requestHandler = { @Sendable request in
            recorder.append(request.url!)
            if request.url!.path.hasSuffix("capabilities") { return Self.response(request, body: SchedulerFixture.capabilities) }
            if request.url!.path.hasSuffix("/days") {
                return Self.response(request, body: #"{"projectionId":"11111111-1111-1111-1111-111111111111","days":[{"date":"2026-10-03","totalCount":1}],"collectionVersion":"one"}"#)
            }
            return Self.response(request, body: SchedulerFixture.pageJSON(anchored: true))
        }
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "America/Detroit")!
        let query = try SchedulerPageQuery(scope: .current, workspaceID: 7,
            selectedDate: SchedulerFixture.date("2026-10-03T12:00:00Z"), mode: .day, calendar: calendar)
        let api = client()
        _ = try await api.getSchedulePage(query, page: BoardPageRequest(), projectionID: nil, collectionVersion: nil)
        for page in [BoardPageRequest(cursor: "fixture-cursor"), BoardPageRequest(anchorID: 51), BoardPageRequest(beforeID: 99)] {
            _ = try await api.getSchedulePage(query, page: page, projectionID: SchedulerFixture.projection, collectionVersion: "one")
        }
        _ = try await api.getScheduleDays(query, projectionID: SchedulerFixture.projection)
        let requests = recorder.urls.filter { !$0.path.hasSuffix("capabilities") }
        XCTAssertEqual(requests.count, 5)
        for url in requests {
            let fields = URLComponents(url: url, resolvingAgainstBaseURL: false)!.queryItems!
            XCTAssertEqual(fields.filter { $0.name == "timeZoneId" }.map(\.value), ["America/Detroit"])
        }
    }

    func testReadyInitial200RetainsProjectionAndServerOccurrences() async throws {
        install(body: SchedulerFixture.pageJSON())
        guard case .ready(let result) = try await client().getSchedulePage(SchedulerFixture.query(), page: BoardPageRequest(), projectionID: nil, collectionVersion: nil) else { return XCTFail("Ready200 must not become preparation") }
        XCTAssertEqual(result.projectionId, SchedulerFixture.projection)
        XCTAssertEqual(result.items.first?.id, 51); XCTAssertEqual(result.totalCount, 1000)
    }

    func test202PreparationRetainsRetryAfterWithoutEmptyReadyPublication() async throws {
        install(body: SchedulerFixture.statusJSON, status: 202, headers: ["Retry-After": "7"])
        guard case .preparing(let status, let delay) = try await client().getSchedulePage(SchedulerFixture.query(), page: BoardPageRequest(), projectionID: nil, collectionVersion: nil) else { return XCTFail("202 is not an empty schedule") }
        XCTAssertEqual(status.projectionId, SchedulerFixture.projection); XCTAssertEqual(delay, 7)
    }

    func testClippedRecurringOccurrencesWithSameLegacyIDRemainDistinctOrdinals() async throws {
        let first = SchedulerFixture.occurrenceJSON(51)
        let second = SchedulerFixture.occurrenceJSON(52).replacingOccurrences(of: "occurrence-52", with: "occurrence-51")
        install(body: SchedulerFixture.pageJSON().replacingOccurrences(of: first, with: "\(first),\(second)"))
        guard case .ready(let result) = try await client().getSchedulePage(SchedulerFixture.query(), page: BoardPageRequest(), projectionID: nil, collectionVersion: nil) else { return XCTFail("Ready occurrences required") }
        XCTAssertEqual(result.items.map(\.id), [51, 52])
        XCTAssertEqual(result.items.map(\.occurrenceID), ["occurrence-51", "occurrence-51"])
    }

    func testReverseUsesProjectionOrdinalVersionAndNoTaskAnchor() async throws {
        let recorder = SchedulerURLRecorder()
        URLProtocolMock.requestHandler = { @Sendable request in
            recorder.append(request.url!)
            return Self.response(request, body: request.url!.path.hasSuffix("capabilities") ? SchedulerFixture.capabilities : SchedulerFixture.pageJSON(anchored: true))
        }
        _ = try await client().getSchedulePage(SchedulerFixture.query(), page: BoardPageRequest(beforeID: 99), projectionID: SchedulerFixture.projection, collectionVersion: "one")
        let url = try XCTUnwrap(recorder.urls.last)
        let values = Dictionary(uniqueKeysWithValues: URLComponents(url: url, resolvingAgainstBaseURL: false)!.queryItems!.map { ($0.name, $0.value!) })
        XCTAssertEqual(values["beforeOccurrenceOrdinal"], "99"); XCTAssertEqual(values["collectionVersion"], "one")
        XCTAssertEqual(values["pageSize"], "50"); XCTAssertEqual(values["displayMode"], "All")
        XCTAssertNil(values["anchorTaskId"])
    }

    func testInvalidSeekAndOversizedPageCannotDispatch() async throws {
        let recorder = SchedulerURLRecorder()
        URLProtocolMock.requestHandler = { @Sendable request in recorder.append(request.url!); return Self.response(request, body: "{}") }
        for page in [BoardPageRequest(pageSize: 51), BoardPageRequest(anchorID: 1), BoardPageRequest(anchorID: 1, beforeID: 2)] {
            do { _ = try await client().getSchedulePage(SchedulerFixture.query(), page: page, projectionID: nil, collectionVersion: nil); XCTFail("Invalid schedule seek") } catch { }
        }
        XCTAssertTrue(recorder.urls.isEmpty)
    }

    func testForeignProjectionWorkspaceAndIgnoredSeekCannotPublish() async throws {
        for bad in [SchedulerFixture.pageJSON().replacingOccurrences(of: "\"workspaceId\":7", with: "\"workspaceId\":8"),
                    SchedulerFixture.pageJSON().replacingOccurrences(of: "11111111-1111-1111-1111-111111111111", with: SchedulerFixture.replacement.uuidString),
                    SchedulerFixture.pageJSON(), SchedulerFixture.pageJSON(anchored: true).replacingOccurrences(of: "\"projectionOrdinal\":51", with: "\"projectionOrdinal\":99")] {
            install(body: bad)
            do { _ = try await client().getSchedulePage(SchedulerFixture.query(), page: BoardPageRequest(beforeID: 99), projectionID: SchedulerFixture.projection, collectionVersion: "one"); XCTFail("Malformed schedule window") } catch { }
        }
    }

    func testUnsupportedCapabilitiesNeverFallBackToCalendarOrTasks() async throws {
        let recorder = SchedulerURLRecorder()
        URLProtocolMock.requestHandler = { @Sendable request in recorder.append(request.url!); return Self.response(request, body: #"{"version":1,"defaultPageSize":50,"maxPageSize":100,"collections":[]}"#) }
        do { _ = try await client().getSchedulePage(SchedulerFixture.query(), page: BoardPageRequest(), projectionID: nil, collectionVersion: nil); XCTFail("Unsupported server") } catch { }
        XCTAssertEqual(recorder.urls.map(\.path), ["/api/v1/paging/capabilities"])
    }

    func testStatusRetryAfterAndCompleteDayCountsRemainOwned() async throws {
        install(body: SchedulerFixture.statusJSON, headers: ["Retry-After": "9"])
        let status = try await client().getScheduleProjectionStatus(SchedulerFixture.projection)
        XCTAssertEqual(status.retryAfter, 9)
        install(body: #"{"projectionId":"11111111-1111-1111-1111-111111111111","days":[{"date":"2026-10-03","totalCount":1000}],"collectionVersion":"one"}"#)
        let days = try await client().getScheduleDays(SchedulerFixture.query(), projectionID: SchedulerFixture.projection)
        XCTAssertEqual(days.count(on: "2026-10-03"), 1000)
    }

    func test422IsTerminalFailureAndNotSuccessfulPreparation() async throws {
        install(body: SchedulerFixture.statusJSON.replacingOccurrences(of: "processing", with: "failed"), status: 422)
        do { _ = try await client().getSchedulePage(SchedulerFixture.query(), page: BoardPageRequest(), projectionID: nil, collectionVersion: nil); XCTFail("422 must not publish rows") }
        catch { XCTAssertEqual((error as? APIError)?.statusCode, 422) }
    }

    func testDaySummaryAcceptsEmptyDaysAlongsidePopulatedDays() async throws {
        install(body: #"{"projectionId":"11111111-1111-1111-1111-111111111111","days":[{"date":"2026-10-03","totalCount":0},{"date":"2026-10-04","totalCount":1}],"collectionVersion":"one"}"#)
        let days = try await client().getScheduleDays(SchedulerFixture.query(.month), projectionID: SchedulerFixture.projection)
        XCTAssertEqual(days.days.count, 2)
        XCTAssertEqual(days.count(on: "2026-10-03"), 0)
        XCTAssertEqual(days.count(on: "2026-10-04"), 1)
    }

    func testEmptyDayAcceptanceDoesNotPermitInvalidDaySummary() async throws {
        let valid = #"{"projectionId":"11111111-1111-1111-1111-111111111111","days":[{"date":"2026-10-03","totalCount":0}],"collectionVersion":"one"}"#
        for invalid in [
            valid.replacingOccurrences(of: "\"totalCount\":0", with: "\"totalCount\":-1"),
            valid.replacingOccurrences(of: "2026-10-03", with: "1900-01-01"),
            valid.replacingOccurrences(of: "11111111-1111-1111-1111-111111111111", with: SchedulerFixture.replacement.uuidString),
            valid.replacingOccurrences(of: "\"collectionVersion\":\"one\"", with: "\"collectionVersion\":\"\""),
            valid.replacingOccurrences(of: "[{\"date\":\"2026-10-03\",\"totalCount\":0}]",
                with: "[{\"date\":\"2026-10-03\",\"totalCount\":0},{\"date\":\"2026-10-03\",\"totalCount\":0}]")
        ] {
            install(body: invalid)
            do {
                _ = try await client().getScheduleDays(SchedulerFixture.query(), projectionID: SchedulerFixture.projection)
                XCTFail("Invalid summary must remain rejected")
            } catch {
                XCTAssertEqual((error as? APIError)?.statusCode, 502)
            }
        }
    }

    func testScheduledTaskOpenUsesExactScalarMetadataNotOccurrenceOrCompleteChildren() async throws {
        let recorder = SchedulerURLRecorder()
        URLProtocolMock.requestHandler = { @Sendable request in
            recorder.append(request.url!)
            return Self.response(request, body: request.url!.path.hasSuffix("capabilities") ? SchedulerFixture.capabilities :
                #"{"id":42,"boardId":3,"title":"Original task","description":"Full scalar","category":"Open","positionKey":42,"startAt":"2026-09-26T12:00:00Z"}"#)
        }
        let task = try await client().getScheduleTask(42, workspaceID: 7)
        XCTAssertEqual(task.id, 42); XCTAssertEqual(task.workspaceId, 7)
        XCTAssertEqual(task.startAt, SchedulerFixture.date("2026-09-26T12:00:00Z")); XCTAssertNil(task.steps)
        XCTAssertEqual(recorder.urls.last?.path, "/api/v1/workspaces/7/tasks/42/metadata")
        XCTAssertEqual(recorder.urls.count, 2)
    }

    private func install(body: String, status: Int = 200, headers: [String: String]? = nil) {
        URLProtocolMock.requestHandler = { @Sendable request in
            Self.response(request, body: request.url!.path.hasSuffix("capabilities") ? SchedulerFixture.capabilities : body,
                          status: request.url!.path.hasSuffix("capabilities") ? 200 : status, headers: headers)
        }
    }
    nonisolated private static func response(_ request: URLRequest, body: String, status: Int = 200, headers: [String: String]? = nil) -> (HTTPURLResponse, Data) {
        (HTTPURLResponse(url: request.url!, statusCode: status, httpVersion: nil, headerFields: headers)!, Data(body.utf8))
    }
    private func client() -> KanbanAPIClient {
        let config = URLSessionConfiguration.ephemeral; config.protocolClasses = [URLProtocolMock.self]
        return KanbanAPIClient(baseURL: URL(string: "http://localhost:5002")!, authService: LocalDevAuthService(userName: "fixture@example.test"), session: URLSession(configuration: config))
    }
}

nonisolated private final class SchedulerURLRecorder: @unchecked Sendable {
    private let lock = NSLock(); private var storage: [URL] = []
    func append(_ url: URL) { lock.withLock { storage.append(url) } }
    var urls: [URL] { lock.withLock { storage } }
}
