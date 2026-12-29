import XCTest
@testable import KanbanTasker

@MainActor
final class APIRequestOwnershipTests: XCTestCase {
    func testStaleBillingAccessReadNeverRetriesForAReplacedSession() async throws {
        let dispatched = expectation(description: "Original owner's request")
        var calls = 0
        OwnershipURLProtocolMock.requestHandler = { request in
            calls += 1
            dispatched.fulfill()
            let response = HTTPURLResponse(url: request.url!, statusCode: 503, httpVersion: nil,
                                           headerFields: ["Retry-After": "1"])!
            return (response, Data(#"{"code":"billing_access_refresh_required"}"#.utf8))
        }
        let auth = EpochChangingAuthService(changeOnHeaders: false)
        let client = makeClient(auth)
        let read = Task { try await client.getDiscoveryWorkspace(id: 5) }
        await fulfillment(of: [dispatched], timeout: 2)
        await auth.signOut()

        do {
            _ = try await read.value
            XCTFail("A retired owner's read must not be replayed.")
        } catch is CancellationError { }
        XCTAssertEqual(calls, 1)
        XCTAssertEqual(auth.refreshCount, 0)
    }

    func testCancelledTransportReadUsesSwiftCancellationAndCanBeRetried() async throws {
        var calls = 0
        OwnershipURLProtocolMock.requestHandler = { request in
            calls += 1
            XCTAssertEqual(request.httpMethod, "GET")
            if calls == 1 { throw URLError(.cancelled) }
            let body = #"{"items":[],"nextCursor":null,"collectionVersion":"fixture"}"#
            return (HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!, Data(body.utf8))
        }
        let auth = EpochChangingAuthService(changeOnHeaders: false)
        let client = makeClient(auth)
        do {
            _ = try await client.getWorkspaces()
            XCTFail("A retired transport read must propagate cancellation, not a customer-visible error.")
        } catch is CancellationError { }
        let workspaces = try await client.getWorkspaces()
        XCTAssertTrue(workspaces.isEmpty)
        XCTAssertEqual(calls, 2)
        XCTAssertEqual(auth.refreshCount, 0)
    }

    func testCancelledTransportWritePreservesUncertainOutcomeWithoutRetry() async throws {
        var calls = 0
        OwnershipURLProtocolMock.requestHandler = { request in
            calls += 1
            XCTAssertEqual(request.httpMethod, "POST")
            throw URLError(.cancelled)
        }
        let auth = EpochChangingAuthService(changeOnHeaders: false)
        do {
            _ = try await makeClient(auth).createAiConversation(
                CreateAiConversationRequest(boardId: nil, title: "Fixture"), workspaceId: 7)
            XCTFail("A cancelled write must not be reported as acknowledged.")
        } catch let error as URLError {
            XCTAssertEqual(error.code, .cancelled)
        }
        XCTAssertEqual(calls, 1)
        XCTAssertEqual(auth.refreshCount, 0)
    }

    func testSessionChangeWhileAcquiringHeadersPreventsDispatch() async throws {
        var calls = 0
        OwnershipURLProtocolMock.requestHandler = { request in
            calls += 1
            return (HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!, Data())
        }
        let auth = EpochChangingAuthService(changeOnHeaders: true)
        do {
            _ = try await makeClient(auth).getWorkspaces()
            XCTFail("An older session must not dispatch a collection read.")
        } catch is CancellationError { }
        XCTAssertEqual(calls, 0)
    }

    func testUnauthorizedWriteIsNotRetriedAfterSessionReplacement() async throws {
        var calls = 0
        OwnershipURLProtocolMock.requestHandler = { request in
            calls += 1
            XCTAssertEqual(request.httpMethod, "POST")
            return (HTTPURLResponse(url: request.url!, statusCode: 401, httpVersion: nil, headerFields: nil)!, Data())
        }
        let auth = EpochChangingAuthService(changeOnHeaders: false)
        do {
            _ = try await makeClient(auth).createAiConversation(
                CreateAiConversationRequest(boardId: nil, title: "Fixture"), workspaceId: 7)
            XCTFail("A write cannot be retried under a replacement session.")
        } catch is CancellationError { }
        XCTAssertEqual(calls, 1)
        XCTAssertEqual(auth.refreshCount, 1)
    }

    func testAgendaSessionChangeBeforeNextSectionPreventsDispatch() async throws {
        var calls = 0
        OwnershipURLProtocolMock.requestHandler = { request in
            calls += 1
            XCTAssertEqual(request.url?.path, "/api/v1/agenda/today/summary")
            let data = Data(#"{"upcoming":[],"highPriority":[],"listItemsDueToday":[],"dueTodayCount":0,"overdueCount":0,"collectionVersion":"r1"}"#.utf8)
            return (HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!, data)
        }
        let auth = EpochChangingAuthService(changeOnHeaders: false, changeOnHeaderNumber: 2)
        do {
            _ = try await makeClient(auth).getTodayAgenda(AgendaQuery(scope: .all, date: Date()))
            XCTFail("The next section cannot dispatch under a replacement session.")
        } catch is CancellationError { }
        XCTAssertEqual(calls, 1)
    }

    func testMoveMetadataRequiresCapabilityAndReadsOnlyTheExactScalarRoute() async throws {
        var paths: [String] = []
        OwnershipURLProtocolMock.requestHandler = { request in
            paths.append(request.url!.path)
            let body = request.url!.path == "/api/v1/paging/capabilities"
                ? #"{"version":1,"defaultPageSize":50,"maxPageSize":100,"collections":["task-metadata"]}"#
                : #"{"id":42,"boardId":3,"title":"Scalar","description":"Full description","category":"Open","positionKey":8}"#
            return (HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!, Data(body.utf8))
        }
        let task = try await makeClient(EpochChangingAuthService(changeOnHeaders: false))
            .getTaskMetadata(taskId: 42, workspaceId: 7)
        XCTAssertEqual(task.id, 42)
        XCTAssertEqual(task.boardId, 3)
        XCTAssertEqual(paths, ["/api/v1/paging/capabilities", "/api/v1/workspaces/7/tasks/42/metadata"])
        XCTAssertNil(task.steps)
    }

    func testMoveMetadataRejectsUnsupportedCapabilityBeforeScalarDispatch() async throws {
        var calls = 0
        OwnershipURLProtocolMock.requestHandler = { request in
            calls += 1
            XCTAssertEqual(request.url?.path, "/api/v1/paging/capabilities")
            let body = #"{"version":1,"defaultPageSize":50,"maxPageSize":100,"collections":[]}"#
            return (HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!, Data(body.utf8))
        }
        do {
            _ = try await makeClient(EpochChangingAuthService(changeOnHeaders: false))
                .getTaskMetadata(taskId: 42, workspaceId: 7)
            XCTFail("Unsupported exact metadata must not fall back to a complete task reader")
        } catch {
            XCTAssertEqual((error as? APIError)?.statusCode, 501)
        }
        XCTAssertEqual(calls, 1)
    }

    func testGuardedMoveRechecksAdmissionAfterHeldHeadersBeforeDispatch() async throws {
        var calls = 0
        OwnershipURLProtocolMock.requestHandler = { request in
            calls += 1
            return self.moveResponse(request)
        }
        let auth = EpochChangingAuthService(changeOnHeaders: false)
        let gate = MoveHeadersGate()
        auth.headerGate = gate
        let state = MoveAdmissionState()
        let operation = Task {
            try await makeClient(auth).moveTask(taskId: 42, request: moveRequest(), workspaceId: 7) {
                guard state.isCurrent else { throw CancellationError() }
            }
        }
        do { try await gate.waitUntilEntered() }
        catch {
            await gate.release()
            _ = try? await operation.value
            throw error
        }
        state.isCurrent = false
        await gate.release()
        do {
            _ = try await operation.value
            XCTFail("Retired column proof cannot dispatch after held headers")
        }
        catch is CancellationError { }
        XCTAssertEqual(calls, 0)
    }

    func testGuardedMoveRechecksAdmissionBeforeAuthorizedRetry() async throws {
        var calls = 0
        let state = MoveAdmissionState()
        OwnershipURLProtocolMock.requestHandler = { request in
            calls += 1
            return (HTTPURLResponse(url: request.url!, statusCode: 401, httpVersion: nil, headerFields: nil)!, Data())
        }
        let auth = EpochChangingAuthService(changeOnHeaders: false)
        auth.retiresAdmissionOnRefresh = { state.isCurrent = false }
        do {
            _ = try await makeClient(auth).moveTask(taskId: 42, request: moveRequest(), workspaceId: 7) {
                guard state.isCurrent else { throw CancellationError() }
            }
            XCTFail("The retired original proof cannot authorize a retry")
        } catch is CancellationError { }
        XCTAssertEqual(calls, 1)
        XCTAssertEqual(auth.refreshCount, 1)
    }

    func testCommittedMoveKeepsValidatedAcknowledgementAfterOwnerReplacement() async throws {
        for guarded in [true, false] {
            var calls = 0
            let replacement = MoveResponseOwnerReplacement()
            OwnershipURLProtocolMock.requestHandler = { request in
                calls += 1
                replacement.replace()
                return self.moveResponse(request)
            }
            let auth = EpochChangingAuthService(changeOnHeaders: false)
            auth.responseReplacement = replacement
            let client = makeClient(auth)
            if guarded {
                let receipt = try await client.moveTask(taskId: 42, request: moveRequest(), workspaceId: 7, admission: {})
                XCTAssertEqual(receipt.task.id, 42)
                XCTAssertEqual(receipt.clientMoveId, "original")
            } else {
                do {
                    _ = try await client.moveTask(taskId: 42, request: moveRequest(), workspaceId: 7)
                    XCTFail("The legacy default response-owner contract must remain unchanged")
                } catch is CancellationError { }
            }
            XCTAssertEqual(calls, 1)
            XCTAssertEqual(auth.refreshCount, 0)
        }
    }

    private func moveRequest() -> MoveTaskRequest {
        MoveTaskRequest(category: "Review", beforeTaskId: nil, afterTaskId: nil,
            clientMoveId: "original", collectionVersion: "displayed", effectiveColumnId: 9)
    }

    nonisolated private func moveResponse(_ request: URLRequest) -> (HTTPURLResponse, Data) {
        let body = #"{"task":{"id":42,"boardId":3,"title":"Task","category":"Review","positionKey":8},"affectedTasks":[],"clientMoveId":"original","collectionVersion":"saved"}"#
        return (HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!, Data(body.utf8))
    }

    private func makeClient(_ auth: AuthService) -> KanbanAPIClient {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [OwnershipURLProtocolMock.self]
        return KanbanAPIClient(baseURL: URL(string: "http://localhost:5002")!, authService: auth,
            session: URLSession(configuration: configuration))
    }
}

@MainActor
private final class EpochChangingAuthService: AuthService {
    var isAuthenticated: Bool { true }
    var accountName: String { "Fixture" }
    var sessionGeneration: UInt64 { generation + (responseReplacement?.isReplaced == true ? 1 : 0) }
    private var generation: UInt64 = 0
    var responseReplacement: MoveResponseOwnerReplacement?
    var headerGate: MoveHeadersGate?
    var retiresAdmissionOnRefresh: (() -> Void)?
    private(set) var refreshCount = 0
    private let changeOnHeaders: Bool
    private let changeOnHeaderNumber: Int?
    private var headerCount = 0

    init(changeOnHeaders: Bool, changeOnHeaderNumber: Int? = nil) {
        self.changeOnHeaders = changeOnHeaders
        self.changeOnHeaderNumber = changeOnHeaderNumber
    }
    func signIn() async throws { generation &+= 1 }
    func signOut() async { generation &+= 1 }
    func authenticationHeaders() async throws -> [String: String] {
        headerCount += 1
        if let headerGate { await headerGate.wait() }
        if changeOnHeaders || headerCount == changeOnHeaderNumber { generation &+= 1 }
        return ["Authorization": "Bearer fixture-token"]
    }
    func refreshAuthentication() async throws {
        refreshCount += 1
        if let retiresAdmissionOnRefresh { retiresAdmissionOnRefresh() }
        else { generation &+= 1 }
    }
}

@MainActor
private final class MoveAdmissionState {
    var isCurrent = true
}

private actor MoveHeadersGate {
    private var entered = false
    private var continuation: CheckedContinuation<Void, Never>?
    private enum Failure: Error { case didNotEnter }
    func wait() async {
        entered = true
        await withCheckedContinuation { continuation = $0 }
    }
    func waitUntilEntered() async throws {
        let deadline = ContinuousClock.now.advanced(by: .seconds(2))
        while !entered {
            guard ContinuousClock.now < deadline else { throw Failure.didNotEnter }
            try await Task.sleep(for: .milliseconds(5))
        }
    }
    func release() { continuation?.resume(); continuation = nil }
}

private final class MoveResponseOwnerReplacement: @unchecked Sendable {
    private let lock = NSLock()
    private var replaced = false
    var isReplaced: Bool { lock.withLock { replaced } }
    func replace() { lock.withLock { replaced = true } }
}

private final class OwnershipURLProtocolMock: URLProtocol {
    nonisolated(unsafe) static var requestHandler: ((URLRequest) throws -> (HTTPURLResponse, Data))?

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() {
        guard let handler = Self.requestHandler else {
            XCTFail("Missing ownership request handler")
            return
        }
        do {
            let (response, data) = try handler(request)
            client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            client?.urlProtocol(self, didLoad: data)
            client?.urlProtocolDidFinishLoading(self)
        } catch {
            client?.urlProtocol(self, didFailWithError: error)
        }
    }
    override func stopLoading() {}
}
