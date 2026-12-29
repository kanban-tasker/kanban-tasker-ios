import XCTest
import AuthenticationServices
@testable import KanbanTasker

@MainActor
final class MicrosoftTodoStoreTests: XCTestCase {
    func testActualSingleImportTaskDtoWithoutWorkspaceAcknowledgesButWrongNonNullScopeFailsClosed() async throws {
        let workspaces: [Int?] = [nil, 8]
        for workspace in workspaces {
            let recorder = TodoImportRequestRecorder(ackWorkspace: workspace), api = try importClient(recorder), store = MicrosoftTodoStore()
            let receipt = await store.importOwnedTasks([importTask("one")], options: importOptions(), api: api,
                owner: "owner", operation: UUID(), ensureOwner: {})
            if workspace == nil {
                if case .acknowledged(let succeeded, let failed, _) = receipt { XCTAssertEqual(succeeded, 1); XCTAssertEqual(failed, 0) }
                else { XCTFail("Actual TaskDto with absent workspaceId was rejected") }
            } else if case .unconfirmed = receipt {} else { XCTFail("Wrong nonnil scope admitted") }
            XCTAssertEqual(recorder.count, 1)
        }
    }

    func testDismissedHeldPreflightCannotPostOrReopenRetiredPresentation() async throws {
        let fixture = TodoDestinationFixture(), viewport = MicrosoftTodoImportViewport()
        await viewport.load(api: fixture, owner: "owner", workspaceID: 9, boardID: 900, ensureOwner: {})
        let recorder = TodoImportRequestRecorder(), api = try importClient(recorder), store = MicrosoftTodoStore()
        let lease = viewport.selectionOwner, options = importOptions()
        fixture.holdSelection = true
        let pending = Task {
            guard await viewport.proveDestination(options) else { return }
            _ = await store.importOwnedTasks([importTask("one")], options: options, api: api, owner: "owner", operation: UUID(),
                ensureOwner: { guard viewport.owns(lease) else { throw CancellationError() } })
        }
        defer { fixture.release() }
        for _ in 0..<2_000 { if fixture.held != nil { break }; await Task.yield() }
        guard fixture.held != nil else { XCTFail("Bounded preflight did not enter"); pending.cancel(); return }
        viewport.retirePresentation(); fixture.release(); await pending.value
        XCTAssertEqual(recorder.count, 0); XCTAssertFalse(viewport.owns(lease))
        let reads = fixture.searches.count
        await viewport.load(api: fixture, owner: "owner", workspaceID: 9, boardID: 900, ensureOwner: {})
        XCTAssertEqual(fixture.searches.count, reads); XCTAssertNil(viewport.workspaces.window)
    }

    func testAlreadyDispatchedImportKeepsKnownReceiptAfterPresentationRetirement() async throws {
        let fixture = TodoDestinationFixture(), viewport = MicrosoftTodoImportViewport()
        await viewport.load(api: fixture, owner: "owner", workspaceID: 9, boardID: 900, ensureOwner: {})
        let recorder = TodoImportRequestRecorder(hold: true), api = try importClient(recorder), store = MicrosoftTodoStore()
        let lease = viewport.selectionOwner, task = importTask("one"), operation = UUID()
        store.selectedTaskIds = [task.stableId]
        let pending = Task { await store.importOwnedTasks([task], options: importOptions(), api: api, owner: "owner", operation: operation,
            ensureOwner: { guard viewport.owns(lease) else { throw CancellationError() } }) }
        defer { recorder.release() }
        guard await enteredImport(recorder) else { recorder.release(); pending.cancel(); return }
        viewport.retirePresentation(); recorder.release(); let receipt = await pending.value
        if case .acknowledged(let succeeded, _, _) = receipt { XCTAssertEqual(succeeded, 1) } else { XCTFail("Dispatched receipt lost") }
        let remembered = await store.importOwnedTasks([task], options: importOptions(), api: api, owner: "owner", operation: operation, ensureOwner: {})
        if case .acknowledged = remembered {} else { XCTFail("Known receipt was replayed or discarded") }
        XCTAssertEqual(recorder.count, 1); XCTAssertEqual(store.selectedTaskIds, [task.stableId])
    }

    func testOwnedImportHeldPrimaryRejectsDuplicateAndKeepsKnownReceiptAfterOwnerReplacement() async throws {
        let recorder = TodoImportRequestRecorder(hold: true), api = try importClient(recorder), store = MicrosoftTodoStore()
        var current = "owner"; let operation = UUID(), task = importTask("one")
        store.selectedTaskIds = [task.stableId]
        let first = Task { await store.importOwnedTasks([task], options: importOptions(), api: api, owner: "owner", operation: operation,
            ensureOwner: { if current != "owner" { throw CancellationError() } }) }
        defer { recorder.release() }
        guard await enteredImport(recorder) else { recorder.release(); first.cancel(); return }
        let duplicate = await store.importOwnedTasks([task], options: importOptions(), api: api, owner: "owner", operation: UUID(), ensureOwner: {})
        if case .rejected = duplicate {} else { XCTFail("Duplicate import admitted") }
        current = "replacement"; store.statusMessage = "New owner status"
        recorder.release(); let receipt = await first.value
        if case .acknowledged(let succeeded, let failed, _) = receipt { XCTAssertEqual(succeeded, 1); XCTAssertEqual(failed, 0) }
        else { XCTFail("Known receipt lost after owner replacement") }
        XCTAssertEqual(recorder.count, 1); XCTAssertEqual(store.statusMessage, "New owner status")
        XCTAssertEqual(store.selectedTaskIds, [task.stableId])
    }

    func testOwnedImportKnownAcknowledgementIsNotRepostedWhenFollowupOwnerCheckFails() async throws {
        let recorder = TodoImportRequestRecorder(), api = try importClient(recorder), store = MicrosoftTodoStore()
        let operation = UUID(), task = importTask("one")
        let result = await store.importOwnedTasks([task], options: importOptions(), api: api, owner: "owner", operation: operation,
            ensureOwner: { if recorder.count > 0 { throw APIError.requestFailed(503, "Followup unavailable") } })
        if case .acknowledged = result {} else { XCTFail("Acknowledged write became a failed write") }
        let repeated = await store.importOwnedTasks([task], options: importOptions(), api: api, owner: "owner", operation: operation, ensureOwner: {})
        if case .acknowledged = repeated {} else { XCTFail("Receipt unavailable") }
        XCTAssertEqual(recorder.count, 1)
    }

    func testOwnedImportUnknown503AndCancellationLatchWithoutReplayOrSelectionLoss() async throws {
        for cancelled in [false, true] {
            let recorder = TodoImportRequestRecorder(status: 503, cancelled: cancelled), api = try importClient(recorder), store = MicrosoftTodoStore()
            let task = importTask("one"); store.selectedTaskIds = [task.stableId]
            let first = await store.importOwnedTasks([task], options: importOptions(), api: api, owner: "owner", operation: UUID(), ensureOwner: {})
            if case .unconfirmed = first {} else { XCTFail("Unknown outcome not latched") }
            let second = await store.importOwnedTasks([task], options: importOptions(), api: api, owner: "owner", operation: UUID(), ensureOwner: {})
            if case .unconfirmed = second {} else { XCTFail("Unknown batch replay admitted") }
            XCTAssertEqual(recorder.count, 1); XCTAssertEqual(store.selectedTaskIds, [task.stableId])
        }
    }

    func testOwnedPartialBulkReceiptPreservesUnmetSelectionAndNeverRepeatsAcknowledgedBatch() async throws {
        let recorder = TodoImportRequestRecorder(bulk: true), api = try importClient(recorder), store = MicrosoftTodoStore()
        let tasks = [importTask("one"), importTask("two")], operation = UUID()
        store.selectedTaskIds = Set(tasks.map(\.stableId))
        let receipt = await store.importOwnedTasks(tasks, options: importOptions(), api: api, owner: "owner", operation: operation, ensureOwner: {})
        if case .acknowledged(let succeeded, let failed, let message) = receipt {
            XCTAssertEqual(succeeded, 1); XCTAssertEqual(failed, 1); XCTAssertTrue(message.contains("1 failed"))
        } else { XCTFail("Partial receipt not acknowledged") }
        _ = await store.importOwnedTasks(tasks, options: importOptions(), api: api, owner: "owner", operation: operation, ensureOwner: {})
        XCTAssertEqual(recorder.count, 1); XCTAssertEqual(store.selectedTaskIds, Set(tasks.map(\.stableId)))
    }

    func testOwnedStaleEntryRejectsBeforeAnyPost() async throws {
        let recorder = TodoImportRequestRecorder(), api = try importClient(recorder), store = MicrosoftTodoStore()
        let result = await store.importOwnedTasks([importTask("one")], options: importOptions(), api: api, owner: "old", operation: UUID(),
            ensureOwner: { throw CancellationError() })
        if case .superseded = result {} else { XCTFail("Stale entry admitted") }
        XCTAssertEqual(recorder.count, 0)
    }

    func testOwnedCompleteReceiptOnlyRetiresItsSubmittedSelection() async throws {
        let recorder = TodoImportRequestRecorder(), api = try importClient(recorder), store = MicrosoftTodoStore()
        let one = importTask("one"), newer = importTask("newer")
        store.selectedTaskIds = [one.stableId, newer.stableId]
        _ = await store.importOwnedTasks([one], options: importOptions(), api: api, owner: "owner", operation: UUID(), ensureOwner: {})
        XCTAssertEqual(store.selectedTaskIds, [newer.stableId]); XCTAssertEqual(recorder.count, 1)
    }

    func testHeldAcknowledgementDoesNotEraseNewerRawSelectionIntent() async throws {
        let recorder = TodoImportRequestRecorder(hold: true), api = try importClient(recorder), store = MicrosoftTodoStore()
        let one = importTask("one"), newer = importTask("newer")
        store.selectedTaskIds = [one.stableId]
        let first = Task { await store.importOwnedTasks([one], options: importOptions(), api: api, owner: "owner", operation: UUID(), ensureOwner: {}) }
        defer { recorder.release() }
        guard await enteredImport(recorder) else { recorder.release(); first.cancel(); return }
        store.selectedTaskIds = []; store.selectedTaskIds = [one.stableId, newer.stableId]
        recorder.release(); _ = await first.value
        XCTAssertEqual(store.selectedTaskIds, [one.stableId, newer.stableId]); XCTAssertEqual(recorder.count, 1)
    }

    private func importOptions() -> MicrosoftTodoAddOptions {
        MicrosoftTodoAddOptions(workspaceId: 9, boardId: 900, columnName: "Column 1", priority: "None", mapImportantToHigh: true, preserveDates: true)
    }
    private func importTask(_ id: String) -> MicrosoftTodoTask {
        MicrosoftTodoTask(id: nil, accountName: nil, externalListId: "list", externalListName: "List", externalTaskId: id,
            eTag: nil, title: id, body: nil, importance: "normal", status: "notStarted", categories: nil,
            createdAt: nil, lastModifiedAt: nil, startAt: nil, dueAt: nil, reminderAt: nil, isReminderOn: false,
            checklistCount: 0, completedChecklistCount: 0, lastRefreshedAt: nil)
    }
    private func importClient(_ recorder: TodoImportRequestRecorder) throws -> KanbanAPIClient {
        var saved = KanbanTask.blank(boardId: 900, columnName: "Column 1"); saved.id = 42; saved.workspaceId = recorder.ackWorkspace
        let body: Data
        if recorder.ackWorkspace == nil {
            body = Data(#"{"id":42,"boardId":900,"title":"one","category":"Column 1","positionKey":0,"priority":"None","isArchived":false,"steps":[]}"#.utf8)
        } else {
            let encoder = JSONEncoder()
            encoder.dateEncodingStrategy = .iso8601
            body = try encoder.encode(saved)
        }
        URLProtocolMock.requestHandler = { @Sendable request in
            recorder.receive()
            if recorder.cancelled { throw URLError(.cancelled) }
            let response = recorder.bulk ? Data(#"{"succeeded":1,"failed":1,"messages":["One task failed"]}"#.utf8) : body
            return (HTTPURLResponse(url: request.url!, statusCode: recorder.status, httpVersion: nil, headerFields: nil)!, response)
        }
        let configuration = URLSessionConfiguration.ephemeral; configuration.protocolClasses = [URLProtocolMock.self]
        return KanbanAPIClient(baseURL: URL(string: "http://localhost:5002")!, authService: LocalDevAuthService(userName: "fixture@example.test"), session: URLSession(configuration: configuration))
    }
    private func enteredImport(_ recorder: TodoImportRequestRecorder) async -> Bool {
        for _ in 0..<200 { if recorder.count > 0 { return true }; try? await Task.sleep(nanoseconds: 10_000_000) }
        XCTFail("Bounded import fixture did not enter"); return false
    }

    func testConnectUsesInjectedAuthenticatorAndRefreshesConnection() async {
        let api = MicrosoftTodoConnectionAPIStub()
        let store = MicrosoftTodoStore()
        store.needsConnection = true
        let recorder = WebAuthenticationURLRecorder()

        await store.connect(api: api) { authorizeURL in
            await recorder.record(authorizeURL)
            return URL(string: "kanbantasker://microsoft-todo/connect?todoConnected=1")!
        }

        let calls = api.callCounts()
        let authorizeURL = await recorder.url
        XCTAssertEqual(authorizeURL?.absoluteString, "https://example.com/connect")
        XCTAssertEqual(calls.start, 1)
        XCTAssertEqual(calls.refresh, 1)
        XCTAssertFalse(store.needsConnection)
        XCTAssertFalse(store.isConnecting)
        XCTAssertEqual(store.status?.isConnected, true)
        XCTAssertNil(store.errorMessage)
    }

    func testConnectIgnoresDuplicateAttemptWhileAuthenticationIsActive() async {
        let api = MicrosoftTodoConnectionAPIStub()
        let store = MicrosoftTodoStore()
        store.needsConnection = true
        let authenticator = SuspendedWebAuthenticator()

        let firstAttempt = Task { @MainActor in
            await store.connect(api: api) { authorizeURL in
                try await authenticator.authenticate(authorizeURL)
            }
        }

        for _ in 0..<100 {
            if await authenticator.isWaiting {
                break
            }
            await Task.yield()
        }
        XCTAssertTrue(store.isConnecting)

        await store.connect(api: api) { _ in
            XCTFail("A duplicate connection attempt must not start authentication.")
            return URL(string: "kanbantasker://microsoft-todo/connect?todoConnected=1")!
        }

        let callsWhileSuspended = api.callCounts()
        XCTAssertEqual(callsWhileSuspended.start, 1)
        await authenticator.resume(
            with: URL(string: "kanbantasker://microsoft-todo/connect?todoConnected=1")!
        )
        await firstAttempt.value

        let finalCalls = api.callCounts()
        XCTAssertEqual(finalCalls.start, 1)
        XCTAssertEqual(finalCalls.refresh, 1)
        XCTAssertFalse(store.isConnecting)
    }

    func testConnectTreatsWebAuthenticationCancellationAsNeutral() async {
        let api = MicrosoftTodoConnectionAPIStub()
        let store = MicrosoftTodoStore()
        store.needsConnection = true
        let cancellation = NSError(
            domain: ASWebAuthenticationSessionErrorDomain,
            code: ASWebAuthenticationSessionError.Code.canceledLogin.rawValue
        )

        await store.connect(api: api) { _ in
            throw cancellation
        }

        let calls = api.callCounts()
        XCTAssertEqual(calls.start, 1)
        XCTAssertEqual(calls.refresh, 0)
        XCTAssertTrue(store.needsConnection)
        XCTAssertFalse(store.isConnecting)
        XCTAssertNil(store.errorMessage)
    }

    func testConnectReportsCallbackFailureWithoutRefreshing() async {
        let api = MicrosoftTodoConnectionAPIStub()
        let store = MicrosoftTodoStore()
        store.needsConnection = true

        await store.connect(api: api) { _ in
            URL(
                string: "kanbantasker://microsoft-todo/connect?todoError=connection_conflict"
            )!
        }

        let calls = api.callCounts()
        XCTAssertEqual(calls.start, 1)
        XCTAssertEqual(calls.refresh, 0)
        XCTAssertTrue(store.needsConnection)
        XCTAssertFalse(store.isConnecting)
        XCTAssertEqual(
            store.errorMessage,
            "This Microsoft To Do account is already connected to another Kanban account."
        )
    }

    func testConnectReportsPresentationFailureAndAllowsRetry() async {
        let api = MicrosoftTodoConnectionAPIStub()
        let store = MicrosoftTodoStore()
        store.needsConnection = true
        let failure = NSError(
            domain: ASWebAuthenticationSessionErrorDomain,
            code: ASWebAuthenticationSessionError.Code.presentationContextInvalid.rawValue
        )

        await store.connect(api: api) { _ in
            throw failure
        }

        XCTAssertTrue(store.needsConnection)
        XCTAssertFalse(store.isConnecting)
        XCTAssertNotNil(store.errorMessage)

        await store.connect(api: api) { _ in
            URL(string: "kanbantasker://microsoft-todo/connect?todoConnected=1")!
        }

        let calls = api.callCounts()
        XCTAssertEqual(calls.start, 2)
        XCTAssertEqual(calls.refresh, 1)
        XCTAssertFalse(store.needsConnection)
        XCTAssertNil(store.errorMessage)
    }

    func testRefreshFailureAfterAuthenticationDoesNotRequestAnotherSignIn() async {
        let api = MicrosoftTodoConnectionAPIStub(shouldFailRefresh: true)
        let store = MicrosoftTodoStore()
        store.needsConnection = true

        await store.connect(api: api) { _ in
            URL(string: "kanbantasker://microsoft-todo/connect?todoConnected=1")!
        }

        XCTAssertFalse(store.needsConnection)
        XCTAssertFalse(store.isConnecting)
        XCTAssertNotNil(store.errorMessage)
    }
}

@MainActor
private final class MicrosoftTodoConnectionAPIStub: MicrosoftTodoConnectionAPIProviding {
    private let shouldFailRefresh: Bool
    private var startCallCount = 0
    private var refreshCallCount = 0

    init(shouldFailRefresh: Bool = false) {
        self.shouldFailRefresh = shouldFailRefresh
    }

    func startMicrosoftTodoConnect(returnURL: URL) async throws -> ProviderAuthorizeURL {
        startCallCount += 1
        return ProviderAuthorizeURL(authorizeUrl: "https://example.com/connect")
    }

    func refreshMicrosoftTodo() async throws -> MicrosoftTodoSnapshot {
        refreshCallCount += 1
        if shouldFailRefresh {
            throw APIError.backendUnavailable()
        }
        return MicrosoftTodoSnapshot(
            accountName: "Test account",
            lists: [],
            tasks: [],
            summary: MicrosoftTodoSyncSummary(
                accountName: "Test account",
                lastRefreshAt: Date(),
                cachedTaskCount: 0
            )
        )
    }

    func callCounts() -> (start: Int, refresh: Int) {
        (startCallCount, refreshCallCount)
    }
}

private actor WebAuthenticationURLRecorder {
    private(set) var url: URL?

    func record(_ url: URL) {
        self.url = url
    }
}

private actor SuspendedWebAuthenticator {
    private var continuation: CheckedContinuation<URL, any Error>?

    var isWaiting: Bool {
        continuation != nil
    }

    func authenticate(_ authorizeURL: URL) async throws -> URL {
        try await withCheckedThrowingContinuation { continuation in
            self.continuation = continuation
        }
    }

    func resume(with callbackURL: URL) {
        continuation?.resume(returning: callbackURL)
        continuation = nil
    }
}

nonisolated private final class TodoImportRequestRecorder: @unchecked Sendable {
    private let lock = NSLock(), gate = DispatchSemaphore(value: 0)
    private var received = 0
    let hold: Bool, status: Int, cancelled: Bool, bulk: Bool
    let ackWorkspace: Int?
    init(hold: Bool = false, status: Int = 200, cancelled: Bool = false, bulk: Bool = false, ackWorkspace: Int? = 9) {
        self.hold = hold; self.status = status; self.cancelled = cancelled; self.bulk = bulk
        self.ackWorkspace = ackWorkspace
    }
    var count: Int { lock.withLock { received } }
    func receive() { lock.withLock { received += 1 }; if hold { _ = gate.wait(timeout: .now() + 5) } }
    func release() { gate.signal() }
}
