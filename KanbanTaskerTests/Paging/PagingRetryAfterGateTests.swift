import XCTest
@testable import KanbanTasker

@MainActor
final class PagingRetryAfterGateTests: XCTestCase {
    private let now = Date(timeIntervalSince1970: 1_000_000)
    private let owner = PagingRetryAfterGate.Owner(userID: 7, generation: 1)

    func testParsesSecondsAndHTTPDateButRejectsInvalidValues() {
        XCTAssertEqual(PagingRetryAfterGate.deadline(" 30 ", now: now), now.addingTimeInterval(30))
        XCTAssertEqual(PagingRetryAfterGate.deadline("Thu, 01 Jan 1970 00:00:30 GMT", now: now), Date(timeIntervalSince1970: 30))
        for value in [nil, "", "-1", "+1", "1.5", "NaN", "inf", "not a date"] as [String?] {
            XCTAssertNil(PagingRetryAfterGate.deadline(value, now: now))
        }
    }

    func test429BlocksOtherPagedRoutesUntilDeadlineWithoutShorteningIt() async throws {
        let gate = PagingRetryAfterGate()
        await gate.record(status: 429, retryAfter: "30", owner: owner, path: "/a/page", now: now)
        await gate.record(status: 429, retryAfter: "2", owner: owner, path: "/b/page", now: now)
        await assertBlocked(gate, path: "/b/page", status: 429, at: now.addingTimeInterval(29))
        try await gate.check(owner: owner, path: "/b/page", now: now.addingTimeInterval(30))
    }

    func test503IsRouteScopedAndOwnerChangesDoNotInheritDeadline() async throws {
        let gate = PagingRetryAfterGate()
        await gate.record(status: 503, retryAfter: "30", owner: owner, path: "/a/page", now: now)
        await assertBlocked(gate, path: "/a/page", status: 503, at: now)
        try await gate.check(owner: owner, path: "/b/page", now: now)
        try await gate.check(owner: .init(userID: 7, generation: 2), path: "/a/page", now: now)
        try await gate.check(owner: .init(userID: 8, generation: 1), path: "/a/page", now: now)
    }

    func testMissingInvalidPastAndSuccessHeadersDoNotInstallDeadline() async throws {
        let gate = PagingRetryAfterGate()
        for (status, header) in [(429, nil), (503, "invalid"), (429, "0"),
                                 (503, "Thu, 01 Jan 1970 00:00:30 GMT"), (200, "30")] as [(Int, String?)] {
            await gate.record(status: status, retryAfter: header, owner: owner, path: "/a/page", now: now)
        }
        try await gate.check(owner: owner, path: "/a/page", now: now)
    }

    func testScopeExcludesWritesAuthenticationAndPushEndpointRemoval() {
        XCTAssertTrue(PagingRetryAfterGate.isPagedRead(method: "GET", path: "/api/v1/paging/capabilities"))
        XCTAssertTrue(PagingRetryAfterGate.isPagedRead(method: "GET", path: "/a/page"))
        XCTAssertTrue(PagingRetryAfterGate.isPagedRead(method: "GET", path: "/api/v1/agenda/today/summary"))
        XCTAssertTrue(PagingRetryAfterGate.isPagedRead(method: "GET", path: "/api/v1/workspaces", hasPageSize: true))
        XCTAssertFalse(PagingRetryAfterGate.isPagedRead(method: "POST", path: "/a/page", hasPageSize: true))
        XCTAssertFalse(PagingRetryAfterGate.isPagedRead(method: "DELETE", path: "/api/v1/notifications/endpoints/7"))
        XCTAssertFalse(PagingRetryAfterGate.isPagedRead(method: "GET", path: "/api/v1/auth/session"))
    }

    private func assertBlocked(_ gate: PagingRetryAfterGate, path: String, status: Int, at date: Date) async {
        do {
            try await gate.check(owner: owner, path: path, now: date)
            XCTFail("A request before the server deadline must not dispatch")
        } catch let error as APIError {
            XCTAssertEqual(error.statusCode, status)
        } catch { XCTFail("Unexpected error: \(error)") }
    }
}
