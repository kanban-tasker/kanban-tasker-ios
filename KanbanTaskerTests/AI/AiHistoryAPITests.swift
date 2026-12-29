import XCTest
@testable import KanbanTasker

@MainActor
final class AiHistoryAPITests: XCTestCase {
    override func tearDown() {
        URLProtocolMock.requestHandler = nil
        super.tearDown()
    }

    func testAiValueGraphSupportsNonisolatedEqualityAndHashing() {
        let date = Date(timeIntervalSince1970: 1)
        let action = AiConversationAction(id: 3_000_000_002, conversationMessageId: 3_000_000_001,
            name: "update_task", description: "Saved action", arguments: .object(["taskId": .number(1)]),
            status: "pending", resultContent: nil, success: nil, isAutoApplied: false,
            createdAt: date, appliedAt: nil)
        let message = AiConversationMessage(id: action.conversationMessageId, conversationId: 99,
            role: .assistant, content: "Saved response", createdAt: date, actions: [action])
        XCTAssertTrue(aiValueGraphMatches(message, message))
    }

    func testActualConversationPageCarriesInt64SeekAndOnlyOneBoundedRead() async throws {
        let fixture = AiHistoryHTTPFixture()
        let client = fixture.client()
        let page = try await client.getAiConversationPage(workspaceID: 5,
            page: AiHistoryPageRequest(anchorID: 900, collectionVersion: "local-only"))
        XCTAssertEqual(page.items.first?.id, 900)
        XCTAssertEqual(page.items.count, 50)
        XCTAssertEqual(page.totalCount, 1000)
        let request = try XCTUnwrap(fixture.requests.last)
        XCTAssertEqual(AiHistoryHTTPFixture.query(request.url!) ["anchorConversationId"], "900")
        XCTAssertNil(AiHistoryHTTPFixture.query(request.url!) ["collectionVersion"])
        XCTAssertEqual(fixture.dataRequests.count, 1)
    }

    func testBeforeAndItsCursorRetainExactDirectionBinding() async throws {
        let fixture = AiHistoryHTTPFixture()
        let client = fixture.client()
        let first = try await client.getAiMessagePage(workspaceID: 5, conversationID: 99,
            page: AiHistoryPageRequest(beforeID: 800))
        XCTAssertEqual(first.items.map(\.id), Array(Int64(801)...Int64(850)).reversed().map { $0 })
        let cursor = try XCTUnwrap(first.nextCursor)
        let second = try await client.getAiMessagePage(workspaceID: 5, conversationID: 99,
            page: AiHistoryPageRequest(cursor: cursor, beforeID: 800))
        XCTAssertEqual(second.items.first?.id, 900)
        XCTAssertNil(second.totalCount)
        XCTAssertEqual(AiHistoryHTTPFixture.query(fixture.requests.last!.url!) ["beforeMessageId"], "800")
    }

    func testActualWirePreservesIdsBeyondInt32WithoutCasting() async throws {
        let fixture = AiHistoryHTTPFixture()
        let id: Int64 = 5_000_000_900
        fixture.overrideBody = AiHistoryHTTPFixture.page([AiHistoryHTTPFixture.summary(id)], total: 1, cursor: nil, anchored: true)
        let page = try await fixture.client().getAiConversationPage(workspaceID: 5, page: AiHistoryPageRequest(anchorID: id))
        XCTAssertEqual(page.items.first?.id, id)
        XCTAssertEqual(AiHistoryHTTPFixture.query(fixture.dataRequests.last!.url!) ["anchorConversationId"], String(id))
    }

    func testMissingSeekCapabilityCannotDispatchLegacyDetailOrCollectionFallback() async {
        let fixture = AiHistoryHTTPFixture()
        fixture.capabilities = #"{"version":1,"defaultPageSize":50,"maxPageSize":100,"collections":["ai-conversations","ai-messages"]}"#
        do {
            _ = try await fixture.client().getAiConversationPage(workspaceID: 5, page: AiHistoryPageRequest())
            XCTFail("Missing real-ID capabilities must be explicit")
        } catch { }
        XCTAssertTrue(fixture.dataRequests.isEmpty)
    }

    func testMalformedParentOrderCountDuplicateAndSeekShapesAreRejected() async {
        let valid = AiHistoryHTTPFixture.messagePage([3, 2, 1], total: 3)
        let bodies = [valid.replacingOccurrences(of: "\"conversationId\":99", with: "\"conversationId\":100"),
                      valid.replacingOccurrences(of: "\"id\":2,", with: "\"id\":3,"),
                      valid.replacingOccurrences(of: "\"totalCount\":3", with: "\"totalCount\":2"),
                      valid.replacingOccurrences(of: "\"collectionVersion\":\"v1\"", with: "\"collectionVersion\":\"\""),
                      AiHistoryHTTPFixture.messagePage([1, 2, 3], total: 3)]
        for body in bodies {
            let fixture = AiHistoryHTTPFixture()
            fixture.overrideBody = body
            do {
                _ = try await fixture.client().getAiMessagePage(workspaceID: 5, conversationID: 99, page: AiHistoryPageRequest())
                XCTFail("Invalid canonical page")
            } catch { }
        }
        let fixture = AiHistoryHTTPFixture()
        do {
            _ = try await fixture.client().getAiConversationPage(workspaceID: 5,
                page: AiHistoryPageRequest(anchorID: 1, beforeID: 2))
            XCTFail("Mutually exclusive seeks")
        } catch { }
        XCTAssertTrue(fixture.requests.isEmpty)
    }

    func testMessagePageRejectsNonpositiveOrForeignActionIdentityAndPreservesValidChildren() async throws {
        let validAction = #"{"id":42,"conversationMessageId":2,"name":"read","description":"Read","status":"pending","isAutoApplied":false,"createdAt":"2026-10-03T12:00:00Z"}"#
        let validPage = AiHistoryHTTPFixture.messagePage([2], total: 1)
            .replacingOccurrences(of: "\"actions\":[]", with: "\"actions\":[\(validAction)]")
        let fixture = AiHistoryHTTPFixture()
        fixture.overrideBody = validPage
        let page = try await fixture.client().getAiMessagePage(workspaceID: 5, conversationID: 99,
            page: AiHistoryPageRequest())
        XCTAssertEqual(page.items.first?.actions.first?.id, 42)
        XCTAssertEqual(page.items.first?.actions.first?.conversationMessageId, 2)
        for body in [validPage.replacingOccurrences(of: "\"id\":42", with: "\"id\":0"),
                     validPage.replacingOccurrences(of: "\"conversationMessageId\":2", with: "\"conversationMessageId\":3")] {
            fixture.overrideBody = body
            do {
                _ = try await fixture.client().getAiMessagePage(workspaceID: 5, conversationID: 99,
                    page: AiHistoryPageRequest())
                XCTFail("Invalid embedded action identity")
            } catch { }
        }
    }

    func testFixedQuoteContextDoesNotDependOnVisibleTranscriptOrDrainMessages() async throws {
        let fixture = AiHistoryHTTPFixture()
        let context = try await fixture.client().getAiQuoteContext(workspaceID: 5, conversationID: 99)
        XCTAssertEqual(context.messages.count, 80)
        XCTAssertEqual(context.messages.first?.content, "Message 1")
        XCTAssertEqual(context.messages.last?.content, "Message 80")
        XCTAssertEqual(context.historyPolicy, "first-80-created-at-id-v1")
        XCTAssertEqual(fixture.dataRequests.map { $0.url!.path }, ["/api/v1/workspaces/5/ai/conversations/99/context"])
    }

    func testIncrementalReceiptAndStatusUseSameImmutableClientIdWithoutDetailGet() async throws {
        let fixture = AiHistoryHTTPFixture()
        let client = fixture.client()
        let submitted = SendAiConversationMessageRequest(content: "Original", clientMessageId: "original-key",
            boardId: nil, contextMessages: [])
        let receipt = try await client.sendAiExchange(workspaceID: 5, conversationID: 99, request: submitted, admission: {})
        XCTAssertEqual(receipt.userMessage.clientMessageId, "original-key")
        XCTAssertEqual(receipt.assistantMessage.content, "Saved response")
        let status = try await client.getAiExchangeStatus(workspaceID: 5, conversationID: 99, clientMessageID: "original-key")
        XCTAssertEqual(status.result?.conversation.id, 99)
        XCTAssertEqual(fixture.dataRequests.map { $0.httpMethod }, ["POST", "GET"])
        XCTAssertTrue(fixture.dataRequests.allSatisfy { $0.url!.path.hasSuffix("/send") || $0.url!.path.hasSuffix("/status") })
    }

    func testWriterRechecksAdmissionAfterHeldAuthenticationHeadersBeforeDispatch() async throws {
        let fixture = AiHistoryHTTPFixture()
        let auth = AiHistoryHeadersAuth()
        let client = fixture.client(auth: auth)
        // Warm metadata before holding the actual write headers.
        _ = try await client.getAiConversationPage(workspaceID: 5, page: AiHistoryPageRequest())
        let gate = AiHistoryHeadersGate()
        auth.gate = gate
        let admission = AiHistoryAdmission()
        let pending = Task {
            try await client.sendAiExchange(workspaceID: 5, conversationID: 99,
                request: SendAiConversationMessageRequest(content: "Original", clientMessageId: "original-key", boardId: nil, contextMessages: []),
                admission: { guard admission.current else { throw CancellationError() } })
        }
        do {
            try await gate.waitUntilEntered()
        } catch {
            admission.current = false
            auth.gate = nil
            pending.cancel()
            gate.release()
            _ = try? await pending.value
            throw error
        }
        admission.current = false
        auth.gate = nil
        gate.release()
        do { _ = try await pending.value; XCTFail("Retired admission") } catch { }
        XCTAssertFalse(fixture.dataRequests.contains { $0.httpMethod == "POST" })
    }

    func testKnownReceiptSurvivesAuthGenerationReplacementAfterHttpDispatch() async throws {
        let fixture = AiHistoryHTTPFixture()
        let auth = AiHistoryHeadersAuth()
        let client = fixture.client(auth: auth)
        let hold = AiHistoryHTTPHold("/send")
        fixture.hold = hold
        let pending = Task {
            try await client.sendAiExchange(workspaceID: 5, conversationID: 99,
                request: SendAiConversationMessageRequest(content: "Original", clientMessageId: "original-key", boardId: nil, contextMessages: []),
                admission: {})
        }
        do {
            try await hold.waitUntilEntered()
        } catch {
            pending.cancel()
            hold.release()
            _ = try? await pending.value
            throw error
        }
        auth.sessionGeneration &+= 1
        hold.release()
        let receipt = try await pending.value
        XCTAssertEqual(receipt.userMessage.clientMessageId, "original-key")
        XCTAssertEqual(fixture.dataRequests.filter { $0.httpMethod == "POST" }.count, 1)
    }

    func testWrongReceiptWorkspaceParentClientKeyOrActionParentCannotBeAccepted() async {
        let valid = AiHistoryHTTPFixture.exchange(key: "original-key", content: "Original")
        let foreignAction = #"{"id":42,"conversationMessageId":1000,"name":"read","description":"Read","status":"pending","isAutoApplied":false,"createdAt":"2026-10-03T12:00:00Z"}"#
        for body in [valid.replacingOccurrences(of: "\"workspaceId\":5", with: "\"workspaceId\":6"),
                     valid.replacingOccurrences(of: "\"conversationId\":99", with: "\"conversationId\":100"),
                     valid.replacingOccurrences(of: "original-key", with: "foreign-key"),
                     valid.replacingOccurrences(of: "\"actions\":[]", with: "\"actions\":[\(foreignAction)]")] {
            let fixture = AiHistoryHTTPFixture()
            fixture.overrideBody = body
            do {
                _ = try await fixture.client().sendAiExchange(workspaceID: 5, conversationID: 99,
                    request: SendAiConversationMessageRequest(content: "Original", clientMessageId: "original-key", boardId: nil, contextMessages: []), admission: {})
                XCTFail("Wrong original receipt identity")
            } catch { }
        }
    }
}

nonisolated final class AiHistoryHTTPFixture: @unchecked Sendable {
    private let lock = NSLock()
    private var storage: [URLRequest] = []
    private var metadata = #"{"version":1,"defaultPageSize":50,"maxPageSize":100,"collections":["ai-conversations","ai-messages","ai-exchanges","ai-conversation-anchors","ai-conversation-before-anchors","ai-message-anchors","ai-message-before-anchors","ai-workspace-context-ios-v1"]}"#
    private var bodyOverride: String?
    private var failedPath: String?
    private var failedStatus = 503
    private var responseHold: AiHistoryHTTPHold?
    private var savedReceipt: String?
    var capabilities: String {
        get { lock.withLock { metadata } }
        set { lock.withLock { metadata = newValue } }
    }
    var overrideBody: String? {
        get { lock.withLock { bodyOverride } }
        set { lock.withLock { bodyOverride = newValue } }
    }
    var failurePath: String? {
        get { lock.withLock { failedPath } }
        set { lock.withLock { failedPath = newValue } }
    }
    var failureStatus: Int {
        get { lock.withLock { failedStatus } }
        set { lock.withLock { failedStatus = newValue } }
    }
    var hold: AiHistoryHTTPHold? {
        get { lock.withLock { responseHold } }
        set { lock.withLock { responseHold = newValue } }
    }
    var requests: [URLRequest] { lock.withLock { storage } }
    var dataRequests: [URLRequest] { requests.filter { !$0.url!.path.hasSuffix("/capabilities") } }

    @MainActor
    func client(auth: AuthService? = nil) -> KanbanAPIClient {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [URLProtocolMock.self]
        URLProtocolMock.requestHandler = { @Sendable request in try self.respond(request) }
        return KanbanAPIClient(baseURL: URL(string: "http://localhost:5002")!,
            authService: auth ?? LocalDevAuthService(userName: "fixture@example.test"), session: URLSession(configuration: configuration))
    }

    private func respond(_ request: URLRequest) throws -> (HTTPURLResponse, Data) {
        if request.url?.path == "/api/v1/ai/availability" {
            let body = #"{"available":true,"reason":null,"policyVersion":"test-supported"}"#
            return (HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!, Data(body.utf8))
        }

        var recorded = request
        if request.httpMethod == "POST" {
            let data = requestBody(request)
            recorded.httpBodyStream = nil
            recorded.httpBody = data
        }
        lock.withLock { storage.append(recorded) }
        let path = request.url!.path
        let query = Self.query(request.url!)
        var status = 200
        let body: String
        if path.hasSuffix("/capabilities") { body = capabilities }
        else if let overrideBody { body = overrideBody }
        else if path.hasSuffix("/workspace-context") {
            body = #"{"workspaceId":5,"workspaceName":"Workspace","profile":"ios-v1","collectionVersion":"v1","activeTaskCount":0,"boards":[],"tasks":[]}"#
        } else if path.hasSuffix("/billing/usage/ai-chat/quote") {
            body = #"{"estimatedQuantity":1,"availableQuantity":100,"allowed":true}"#
        } else if path.hasSuffix("/messages/send") {
            let data = try XCTUnwrap(recorded.httpBody)
            let object = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
            let key = try XCTUnwrap(object["clientMessageId"] as? String)
            let content = try XCTUnwrap(object["content"] as? String)
            body = Self.exchange(key: key, content: content)
            lock.withLock { savedReceipt = body }
        } else if path.hasSuffix("/messages/status") {
            let receipt = lock.withLock { savedReceipt }
            body = "{\"state\":\"completed\",\"failureCode\":\"\",\"result\":\(receipt ?? Self.exchange(key: query["clientMessageId"]!, content: "Original"))}"
        } else if path.hasSuffix("/context") {
            let conversationID = Int64(path.split(separator: "/").dropLast().last!)!
            let messages = (1...80).map { "{\"role\":\"user\",\"content\":\"Message \($0)\"}" }.joined(separator: ",")
            body = "{\"conversation\":\(Self.summary(conversationID)),\"historyPolicy\":\"first-80-created-at-id-v1\",\"messages\":[\(messages)]}"
        } else if path.hasSuffix("/summary") {
            body = Self.summary(Int64(path.split(separator: "/").dropLast().last!)!)
        } else if request.httpMethod == "POST", path.hasSuffix("/conversations") {
            body = String(Self.summary(99).dropLast()) + ",\"messages\":[]}"
        } else {
            let ids = Array((Int64(1)...Int64(1000)).reversed())
            let slice = Self.slice(ids, query: query)
            let conversationID = path.hasSuffix("/messages") ? Int64(path.split(separator: "/").dropLast().last!)! : 99
            body = path.hasSuffix("/messages") ? Self.messagePage(slice.ids, total: query["cursor"] == nil ? 1000 : nil,
                cursor: slice.cursor, anchored: slice.anchored, conversationID: conversationID)
                : Self.page(slice.ids.map(Self.summary), total: query["cursor"] == nil ? 1000 : nil, cursor: slice.cursor, anchored: slice.anchored)
        }
        if let hold, path.hasSuffix(hold.pathSuffix) { try hold.wait() }
        var responseBody = body
        if let failurePath, path.hasSuffix(failurePath) {
            status = failureStatus
            responseBody = #"{"code":"fixture_unavailable","detail":"Fixture unavailable"}"#
        }
        return (HTTPURLResponse(url: request.url!, statusCode: status, httpVersion: nil, headerFields: nil)!, Data(responseBody.utf8))
    }

    static func query(_ url: URL) -> [String: String] {
        Dictionary(uniqueKeysWithValues: (URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems ?? []).map { ($0.name, $0.value ?? "") })
    }
    static func summary(_ id: Int64) -> String {
        "{\"id\":\(id),\"workspaceId\":5,\"boardId\":null,\"title\":\"Chat \(id)\",\"createdAt\":\"2026-10-03T12:00:00Z\",\"updatedAt\":\"2026-10-03T12:00:00Z\",\"lastMessageAt\":\"2026-10-03T12:00:00Z\"}"
    }
    static func message(_ id: Int64, content: String? = nil, key: String? = nil, conversationID: Int64 = 99) -> String {
        let text = String(data: try! JSONEncoder().encode(content ?? "Message \(id)"), encoding: .utf8)!
        return "{\"id\":\(id),\"conversationId\":\(conversationID),\"role\":\"\(id.isMultiple(of: 2) ? "assistant" : "user")\",\"content\":\(text),\"createdAt\":\"2026-10-03T12:00:00Z\",\"clientMessageId\":\(key.map { "\"\($0)\"" } ?? "null"),\"actions\":[]}"
    }
    static func messagePage(_ ids: [Int64], total: Int?, cursor: String? = nil, anchored: Bool = false, conversationID: Int64 = 99) -> String {
        page(ids.map { message($0, conversationID: conversationID) }, total: total, cursor: cursor, anchored: anchored)
    }
    static func page(_ items: [String], total: Int?, cursor: String?, anchored: Bool) -> String {
        "{\"items\":[\(items.joined(separator: ","))],\"collectionVersion\":\"v1\",\"totalCount\":\(total.map(String.init) ?? "null"),\"nextCursor\":\(cursor.map { "\"\($0)\"" } ?? "null"),\"isAnchoredWindow\":\(anchored)}"
    }
    static func exchange(key: String, content: String) -> String {
        "{\"conversation\":\(summary(99)),\"userMessage\":\(message(1001, content: content, key: key)),\"assistantMessage\":\(message(1002, content: "Saved response"))}"
    }
    private static func slice(_ ids: [Int64], query: [String: String]) -> (ids: [Int64], cursor: String?, anchored: Bool) {
        let anchor = query["anchorConversationId"] ?? query["anchorMessageId"]
        let before = query["beforeConversationId"] ?? query["beforeMessageId"]
        var start = 0
        var end = ids.count
        if let cursor = query["cursor"] {
            let index = Int(cursor.split(separator: ":").last!)!
            if cursor.hasPrefix("newer:") { end = index; start = max(0, end - 50) }
            else { start = index }
        } else if let anchor { start = ids.firstIndex(of: Int64(anchor)!)! }
        else if let before { end = ids.firstIndex(of: Int64(before)!)!; start = max(0, end - 50) }
        end = min(end, start + 50)
        let reverse = before != nil
        let cursor = reverse ? (start > 0 ? "newer:\(start)" : nil) : (end < ids.count ? "older:\(end)" : nil)
        return (Array(ids[start..<end]), cursor, anchor != nil || before != nil)
    }
}

nonisolated final class AiHistoryHTTPHold: @unchecked Sendable {
    let pathSuffix: String
    private let semaphore = DispatchSemaphore(value: 0)
    private let lock = NSLock()
    private var entered = false
    init(_ pathSuffix: String) { self.pathSuffix = pathSuffix }
    func wait() throws {
        lock.withLock { entered = true }
        guard semaphore.wait(timeout: .now() + 3) == .success else { throw APIError.requestFailed(500, "Fixture hold timed out") }
    }
    func waitUntilEntered() async throws {
        let deadline = ContinuousClock.now.advanced(by: .seconds(2))
        while !lock.withLock({ entered }) {
            guard ContinuousClock.now < deadline else { throw APIError.requestFailed(500, "Fixture hold not entered") }
            try await Task.sleep(for: .milliseconds(5))
        }
    }
    func release() { semaphore.signal() }
}

@MainActor
private final class AiHistoryAdmission { var current = true }

@MainActor
final class AiHistoryHeadersAuth: AuthService {
    var isAuthenticated: Bool { true }
    var accountName: String { "Fixture" }
    var sessionGeneration: UInt64 = 0
    fileprivate var gate: AiHistoryHeadersGate?
    func signIn() async throws { }
    func signOut() async { }
    func authenticationHeaders() async throws -> [String: String] {
        if let gate { await gate.wait() }
        return [:]
    }
}

@MainActor
private final class AiHistoryHeadersGate {
    private var entered = false
    private var released = false
    private var continuation: CheckedContinuation<Void, Never>?
    func wait() async {
        entered = true
        guard !released else { return }
        await withCheckedContinuation { continuation = $0 }
    }
    func waitUntilEntered() async throws {
        let deadline = ContinuousClock.now.advanced(by: .seconds(2))
        while !entered {
            guard ContinuousClock.now < deadline else { throw APIError.requestFailed(500, "Fixture headers not entered") }
            await Task.yield()
        }
    }
    func release() {
        released = true
        continuation?.resume()
        continuation = nil
    }
}

nonisolated private func aiValueGraphMatches(_ lhs: AiConversationMessage, _ rhs: AiConversationMessage) -> Bool {
    lhs == rhs && lhs.actions == rhs.actions
        && lhs.actions.first?.arguments == rhs.actions.first?.arguments && Set([lhs]).contains(rhs)
}
