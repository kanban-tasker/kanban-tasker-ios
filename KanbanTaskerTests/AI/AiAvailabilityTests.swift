import XCTest
@testable import KanbanTasker

@MainActor
final class AiAvailabilityTests: XCTestCase {
    override func tearDown() {
        URLProtocolMock.requestHandler = nil
        super.tearDown()
    }

    func testAnonymousAvailabilityDoesNotSendSessionOrUseCookies() async throws {
        URLProtocolMock.requestHandler = { request in
            XCTAssertEqual(request.url?.path, "/api/v1/ai/availability")
            XCTAssertNil(request.value(forHTTPHeaderField: "Authorization"))
            XCTAssertFalse(request.httpShouldHandleCookies)
            XCTAssertEqual(request.value(forHTTPHeaderField: "Cache-Control"), "no-store")
            return (HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!,
                    Data(#"{"available":true,"reason":null,"policyVersion":"v1"}"#.utf8))
        }
        let result = try await client().getAiAvailability()
        XCTAssertTrue(result.available)
    }

    func testInvalidAndUnavailableResponsesFailClosed() async throws {
        for (status, body) in [(200, "{}"), (200, "invalid"), (401, "{}"), (429, "{}"), (503, "{}"),
                               (200, #"{"available":true,"reason":"denied","policyVersion":"v1"}"#)] {
            URLProtocolMock.requestHandler = { request in
                (HTTPURLResponse(url: request.url!, statusCode: status, httpVersion: nil, headerFields: nil)!, Data(body.utf8))
            }
            let result = try await client().getAiAvailability()
            XCTAssertEqual(result, .unavailable)
        }
    }

    func testRegionalProblemsHaveDistinctMessagesWithoutBillingOrSignOutAdvice() {
        for code in ["ai_region_unsupported", "ai_region_unverified", "ai_region_check_unavailable"] {
            let body = "{\"code\":\"\(code)\"}"
            let error = APIError.requestFailed(code == "ai_region_check_unavailable" ? 503 : 403,
                                               "Unavailable", rawBody: body, path: "api/v1/ai/chat")
            XCTAssertEqual(APIError.userFacingMessage(for: error),
                           AiAvailability(available: false, reason: code, policyVersion: "v1").message)
        }
    }

    private func client() -> KanbanAPIClient {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [URLProtocolMock.self]
        return KanbanAPIClient(baseURL: URL(string: "https://kanban.test")!,
            authService: LocalDevAuthService(userName: "fixture@kanban.test"), session: URLSession(configuration: configuration))
    }
}
