import XCTest
@testable import KanbanTasker

@MainActor
final class AccountDeletionAPITests: XCTestCase {
    func testOnlyCapabilities404AllowsLegacyFallback() async throws {
        let client = makeClient()
        DeletionURLProtocol.handler = { request in
            XCTAssertEqual(request.url?.path, "/api/v1/account/deletion/capabilities")
            return Self.response(request, status: 404, json: "{}")
        }
        let supported = try await client.supportsDurableDeletion()
        XCTAssertFalse(supported)
        for status in [401, 403, 429, 503] {
            DeletionURLProtocol.handler = { Self.response($0, status: status, json: "{}") }
            do {
                _ = try await client.supportsDurableDeletion()
                XCTFail("An authorization or dependency failure must not enable fallback")
            } catch { }
        }
    }

    func testCurrentRequiresTypedNoOperation404() async throws {
        let client = makeClient()
        DeletionURLProtocol.handler = { Self.response($0, status: 404, json: #"{"code":"account_deletion_operation_not_found"}"#) }
        let current = try await client.current()
        XCTAssertNil(current)
        DeletionURLProtocol.handler = { Self.response($0, status: 404, json: "{}") }
        do { _ = try await client.current(); XCTFail("An unknown404 is not an empty operation") }
        catch { }
    }

    func testReceiptStatusDoesNotSendSessionCredentials() async throws {
        DeletionURLProtocol.handler = { request in
            XCTAssertEqual(request.url?.path, "/api/v1/account/deletion/operations/status")
            XCTAssertEqual(request.httpMethod, "POST")
            XCTAssertNil(request.value(forHTTPHeaderField: "Authorization"))
            XCTAssertEqual(try Self.payload(request)["statusReceipt"] as? String, "synthetic-receipt")
            return Self.response(request, status: 200, json: Self.pending)
        }
        let result = try await makeClient().status(receipt: "synthetic-receipt")
        XCTAssertEqual(result.operationId, "42")
    }

    func testAcknowledgeIsAuthenticatedAndAcceptsPending() async throws {
        DeletionURLProtocol.handler = { request in
            XCTAssertEqual(request.url?.path, "/api/v1/account/deletion/operations/acknowledge")
            XCTAssertEqual(request.value(forHTTPHeaderField: "Authorization"), "Bearer synthetic-owner")
            XCTAssertEqual(try Self.payload(request)["statusReceipt"] as? String, "synthetic-receipt")
            return Self.response(request, status: 200, json: Self.pending)
        }
        let result = try await makeClient().acknowledge(receipt: "synthetic-receipt")
        XCTAssertFalse(result.deleted)
    }

    func testFreshNativeAppleResumeIsOneRequestWithExplicitIOSBinding() async throws {
        var requests = 0
        DeletionURLProtocol.handler = { request in
            requests += 1
            XCTAssertEqual(request.url?.path, "/api/v1/account/deletion/operations/reauthorize")
            let body = try Self.payload(request)
            XCTAssertEqual(body["appleAuthorizationCode"] as? String, "fresh-synthetic-code")
            XCTAssertEqual(body["appleAuthorizationCodeClient"] as? String, "ios")
            XCTAssertNil(body["skipAppleAuthorization"])
            return Self.response(request, status: 401, json: "{}")
        }
        do { _ = try await makeClient().reauthorize(appleCode: "fresh-synthetic-code"); XCTFail("Expected401") }
        catch { }
        XCTAssertEqual(requests, 1)
    }

    func testBegin202IsPendingNotDeletedAndHonorsRetryAfter() async throws {
        DeletionURLProtocol.handler = { request in
            XCTAssertEqual(request.url?.path, "/api/v1/account/deletion/operations")
            return (HTTPURLResponse(url: request.url!, statusCode: 202, httpVersion: nil,
                                    headerFields: ["Retry-After": "60"])!, Data(Self.pending.utf8))
        }
        let result = try await makeClient().begin(.init(confirmation: "DELETE", saveLocalFirst: false))
        XCTAssertFalse(result.isComplete)
        XCTAssertEqual(result.retryAfterSeconds, 30)
        XCTAssertGreaterThan(result.retryNotBefore?.timeIntervalSinceNow ?? 0, 55)
    }

    func test429RetryAfterPreservesLongCooldownWithoutResponseBody() async throws {
        DeletionURLProtocol.handler = { request in
            (HTTPURLResponse(url: request.url!, statusCode: 429, httpVersion: nil,
                             headerFields: ["Retry-After": "600"])!, Data())
        }
        do {
            _ = try await makeClient().status(receipt: "receipt")
            XCTFail("Expected cooldown")
        } catch AccountDeletionClientError.retryDeferred(let deadline) {
            XCTAssertGreaterThan(deadline.timeIntervalSinceNow, 595)
        }
    }

    func testSavedReceiptAndCompletionMarkerRestoreWithoutAuthenticationRefresh() async {
        var credentialCalls = 0
        var statusCalls = 0
        let api = makeClient(authenticatedHeaders: {
            credentialCalls += 1
            throw AccountDeletionClientError.unavailable(401)
        })
        DeletionURLProtocol.handler = { request in
            statusCalls += 1
            XCTAssertEqual(request.url?.path, "/api/v1/account/deletion/operations/status")
            XCTAssertNil(request.value(forHTTPHeaderField: "Authorization"))
            return Self.response(request, status: 200, json: Self.pending)
        }
        let store = DeletionAPIRecoveryStore(.init(receipt: "synthetic-receipt", requestMayHaveBeenAccepted: true,
                                                  operationID: "42", receiptAcknowledged: true))
        let pending = AccountDeletionCoordinator(api: api, persistence: store, ownsContext: { true })
        await pending.restore()
        XCTAssertEqual(pending.operation?.state, "pending")
        XCTAssertNil(pending.message)
        XCTAssertEqual(statusCalls, 1)
        XCTAssertEqual(credentialCalls, 0)

        store.value = .init(receipt: nil, requestMayHaveBeenAccepted: false, completedOperationID: "42")
        let completed = AccountDeletionCoordinator(api: api, persistence: store, ownsContext: { true })
        await completed.restore()
        XCTAssertTrue(completed.isComplete)
        XCTAssertEqual(statusCalls, 1)
        XCTAssertEqual(credentialCalls, 0)
    }

    func testBeginAcknowledgementAndResumeRequireFreshCredentialsBeforeDispatch() async {
        var credentialCalls = 0
        var requests = 0
        let api = makeClient(authenticatedHeaders: {
            credentialCalls += 1
            throw AccountDeletionClientError.unavailable(401)
        })
        DeletionURLProtocol.handler = { request in
            requests += 1
            return Self.response(request, status: 200, json: Self.pending)
        }
        do { _ = try await api.begin(.init(confirmation: "DELETE", saveLocalFirst: false)); XCTFail("Expected authentication failure") }
        catch { }
        do { _ = try await api.acknowledge(receipt: "synthetic-receipt"); XCTFail("Expected authentication failure") }
        catch { }
        do { _ = try await api.reauthorize(appleCode: "fresh-synthetic-code"); XCTFail("Expected authentication failure") }
        catch { }
        XCTAssertEqual(credentialCalls, 3)
        XCTAssertEqual(requests, 0)
    }

    func testAccountChangeDuringCredentialRefreshPreventsDestructiveDispatch() async {
        var ownsContext = true
        var requests = 0
        let api = makeClient(authenticatedHeaders: {
            ownsContext = false
            return ["Authorization": "Bearer replacement-account"]
        }, ownsContext: { ownsContext })
        DeletionURLProtocol.handler = { request in
            requests += 1
            return Self.response(request, status: 200, json: Self.pending)
        }
        do { _ = try await api.acknowledge(receipt: "original-receipt"); XCTFail("Expected ownership failure") }
        catch { }
        XCTAssertEqual(requests, 0)
    }

    private func makeClient(authenticatedHeaders: (@MainActor () async throws -> [String: String])? = nil,
                            ownsContext: @escaping @MainActor () -> Bool = { true }) -> AccountDeletionAPI {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [DeletionURLProtocol.self]
        return AccountDeletionAPI(baseURL: URL(string: "https://fixture.invalid")!,
                                  headers: ["Authorization": "Bearer synthetic-owner"],
                                  session: URLSession(configuration: configuration),
                                  authenticatedHeaders: authenticatedHeaders, ownsContext: ownsContext)
    }

    nonisolated private static let pending = #"{"state":"pending","deleted":false,"failureCode":null,"retryAfterSeconds":30,"statusReceipt":"synthetic-receipt","operationId":"42"}"#

    nonisolated private static func response(_ request: URLRequest, status: Int, json: String) -> (HTTPURLResponse, Data) {
        (HTTPURLResponse(url: request.url!, statusCode: status, httpVersion: nil, headerFields: nil)!, Data(json.utf8))
    }

    nonisolated private static func payload(_ request: URLRequest) throws -> [String: Any] {
        var data = request.httpBody ?? Data()
        if data.isEmpty, let stream = request.httpBodyStream {
            stream.open()
            defer { stream.close() }
            var buffer = [UInt8](repeating: 0, count: 4096)
            while stream.hasBytesAvailable {
                let count = stream.read(&buffer, maxLength: buffer.count)
                guard count > 0 else { break }
                data.append(contentsOf: buffer.prefix(count))
            }
        }
        return try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
    }
}

@MainActor
private final class DeletionAPIRecoveryStore: AccountDeletionRecoveryStoring {
    var value: AccountDeletionRecoveryRecord?
    init(_ value: AccountDeletionRecoveryRecord) { self.value = value }
    func read() throws -> AccountDeletionRecoveryRecord? { value }
    func write(_ record: AccountDeletionRecoveryRecord) throws { value = record }
    func clear() throws { value = nil }
}

private final class DeletionURLProtocol: URLProtocol {
    nonisolated(unsafe) static var handler: ((URLRequest) throws -> (HTTPURLResponse, Data))?
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() {
        do {
            guard let handler = Self.handler else { throw URLError(.badServerResponse) }
            let (response, data) = try handler(request)
            client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            client?.urlProtocol(self, didLoad: data)
            client?.urlProtocolDidFinishLoading(self)
        } catch { client?.urlProtocol(self, didFailWithError: error) }
    }
    override func stopLoading() { }
}
