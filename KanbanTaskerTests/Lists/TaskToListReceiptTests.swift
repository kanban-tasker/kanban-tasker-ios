import XCTest
@testable import KanbanTasker

@MainActor
final class TaskToListReceiptTests: XCTestCase {
    func testHostedReceiptInvalidatesBoundedReadersWithoutReadingCompleteListOrMetadata() async throws {
        let fixture = TaskToListTransportFixture()
        fixture.failReads = true
        let (store, _) = makeStore(fixture)
        let original = store.selectedTask
        let revision = store.taskDataRevision
        var cached = TaskListItem.blank(listId: 9)
        cached.id = 1001
        cached.title = "Independent cached compatibility row"
        store.listItemsByList[9] = [cached]

        await store.convertTaskToListItem(taskId: 42, listId: 9)

        XCTAssertEqual(fixture.requests.map(\.httpMethod), ["POST"])
        XCTAssertEqual(fixture.requests.first?.url?.path, "/api/v1/workspaces/7/lists/9/items/from-task")
        let body = try XCTUnwrap(fixture.writeBody)
        let request = try XCTUnwrap(JSONSerialization.jsonObject(with: body) as? [String: Int])
        XCTAssertEqual(request["taskId"], 42)
        XCTAssertEqual(store.selectedListId, 9)
        XCTAssertEqual(store.listItemsByList[9], [cached])
        XCTAssertEqual(store.selectedTask, original)
        XCTAssertEqual(store.taskDataRevision, revision + 1)
        XCTAssertNil(store.errorMessage)
    }

    func testHostedCrossWorkspaceReceiptDoesNotRefreshOrReplaceEditorMetadata() async {
        let fixture = TaskToListTransportFixture()
        fixture.receipt.workspaceId = 8
        fixture.failReads = true
        let (store, _) = makeStore(fixture)
        store.selectedTaskWorkspaceId = 8
        store.selectedTask?.workspaceId = 8
        let original = store.selectedTask
        let revision = store.taskDataRevision

        await store.convertTaskToListItem(taskId: 42, listId: 9)

        XCTAssertEqual(fixture.requests.count, 1)
        XCTAssertEqual(fixture.requests.first?.url?.path, "/api/v1/workspaces/8/lists/9/items/from-task")
        XCTAssertEqual(store.selectedListId, 6)
        XCTAssertEqual(store.selectedTask, original)
        XCTAssertTrue(store.listItemsByList.isEmpty)
        XCTAssertEqual(store.taskDataRevision, revision + 1)
        XCTAssertNil(store.errorMessage)
    }

    func testLocalReceiptStillReconcilesTheCompleteThousandItemList() async {
        let fixture = TaskToListTransportFixture()
        let (store, _) = makeStore(fixture, local: true)

        await store.convertTaskToListItem(taskId: 42, listId: 9)

        XCTAssertEqual(fixture.requests.filter { $0.httpMethod == "POST" }.count, 1)
        XCTAssertEqual(fixture.requests.filter { $0.httpMethod == "GET" }.count, 10)
        XCTAssertEqual(store.listItemsByList[9]?.count, 1000)
        XCTAssertEqual(store.listItemsByList[9]?.first?.id, 1)
        XCTAssertEqual(store.listItemsByList[9]?.last?.id, 1000)
        XCTAssertEqual(store.selectedListId, 9)
        XCTAssertNil(store.errorMessage)
    }

    func testHeldReceiptCannotPublishIntoReplacedAPIAccountAuthOrWorkspace() async {
        for replacement in AuthorityReplacement.allCases {
            let fixture = TaskToListTransportFixture()
            fixture.holdsWrites = true
            let (store, auth) = makeStore(fixture)
            let operation = Task { await store.convertTaskToListItem(taskId: 42, listId: 9) }
            await fulfillment(of: [fixture.entered], timeout: 3)

            switch replacement {
            case .api:
                store.api = makeClient(auth)
            case .account:
                await store.signOut()
                store.isSignedIn = true
            case .auth:
                store.authService = TaskToListAuthFixture()
            case .workspace:
                store.selectedWorkspaceId = 8
            }
            store.selectedTask = task(id: 43, title: "New owner draft")
            store.selectedListId = 10
            store.errorMessage = "New owner message"
            let revision = store.taskDataRevision

            fixture.releaseWrite()
            await operation.value

            XCTAssertEqual(fixture.requests.count, 1, "\(replacement)")
            XCTAssertEqual(store.selectedTask?.title, "New owner draft", "\(replacement)")
            XCTAssertEqual(store.selectedListId, 10, "\(replacement)")
            XCTAssertEqual(store.taskDataRevision, revision, "\(replacement)")
            XCTAssertEqual(store.errorMessage, "New owner message", "\(replacement)")
            XCTAssertTrue(store.listItemsByList.isEmpty, "\(replacement)")
        }
    }

    func testHeldKnownReceiptInvalidatesWithoutOverwritingNewerEditorOrListChoice() async {
        let fixture = TaskToListTransportFixture()
        fixture.holdsWrites = true
        let (store, _) = makeStore(fixture)
        let operation = Task { await store.convertTaskToListItem(taskId: 42, listId: 9) }
        await fulfillment(of: [fixture.entered], timeout: 3)
        store.closeTaskEditor()
        store.selectedTask = task(id: 43, title: "New raw title")
        store.selectedTask?.description = "New raw description"
        store.selectedTaskWorkspaceId = 7
        store.isTaskEditorPresented = true
        store.selectedListId = 10
        let revision = store.taskDataRevision

        fixture.releaseWrite()
        await operation.value

        XCTAssertEqual(fixture.requests.count, 1)
        XCTAssertEqual(store.selectedTask?.id, 43)
        XCTAssertEqual(store.selectedTask?.title, "New raw title")
        XCTAssertEqual(store.selectedTask?.description, "New raw description")
        XCTAssertEqual(store.selectedListId, 10)
        XCTAssertEqual(store.taskDataRevision, revision + 1)
        XCTAssertTrue(store.listItemsByList.isEmpty)
    }

    func testHeldOldFailureDoesNotReplaceNewOwnerErrorOrReplayWrite() async {
        let fixture = TaskToListTransportFixture()
        fixture.holdsWrites = true
        fixture.writeStatus = 503
        let (store, auth) = makeStore(fixture)
        let operation = Task { await store.convertTaskToListItem(taskId: 42, listId: 9) }
        await fulfillment(of: [fixture.entered], timeout: 3)
        store.api = makeClient(auth)
        store.errorMessage = "New API message"
        let revision = store.taskDataRevision

        fixture.releaseWrite()
        await operation.value

        XCTAssertEqual(fixture.requests.count, 1)
        XCTAssertEqual(store.errorMessage, "New API message")
        XCTAssertEqual(store.taskDataRevision, revision)
        XCTAssertEqual(store.selectedListId, 6)
    }

    func testUncertainWriteDoesNotReadOrAutomaticallySubmitAgain() async {
        let fixture = TaskToListTransportFixture()
        fixture.writeError = URLError(.networkConnectionLost)
        let (store, _) = makeStore(fixture)
        let original = store.selectedTask
        let revision = store.taskDataRevision

        await store.convertTaskToListItem(taskId: 42, listId: 9)

        XCTAssertEqual(fixture.requests.count, 1)
        XCTAssertEqual(fixture.requests.first?.httpMethod, "POST")
        XCTAssertEqual(store.selectedTask, original)
        XCTAssertEqual(store.selectedListId, 6)
        XCTAssertEqual(store.taskDataRevision, revision)
        XCTAssertNotNil(store.errorMessage)
    }

    func testMalformedScalarReceiptDoesNotPublishSelectionOrInvalidateCounts() async {
        for mismatch in ReceiptMismatch.allCases {
            let fixture = TaskToListTransportFixture()
            switch mismatch {
            case .identity: fixture.receipt.id = 0
            case .list: fixture.receipt.listId = 10
            case .workspace: fixture.receipt.workspaceId = 8
            }
            let (store, _) = makeStore(fixture)
            let revision = store.taskDataRevision

            await store.convertTaskToListItem(taskId: 42, listId: 9)

            XCTAssertEqual(fixture.requests.count, 1)
            XCTAssertEqual(store.selectedListId, 6)
            XCTAssertEqual(store.taskDataRevision, revision)
            XCTAssertTrue(store.listItemsByList.isEmpty)
            XCTAssertNotNil(store.errorMessage)
        }
    }

    func testRetiredEditorAuthorityPreventsCopyDispatch() async {
        let fixture = TaskToListTransportFixture()
        let (store, _) = makeStore(fixture)
        store.editorCatalogViewport.retireDeniedAuthority()

        await store.convertTaskToListItem(taskId: 42, listId: 9)

        XCTAssertTrue(fixture.requests.isEmpty)
        XCTAssertEqual(store.selectedListId, 6)
    }

    func testKnownReceiptDoesNotRestoreASelectionRetiredDuringTheWrite() async {
        let fixture = TaskToListTransportFixture()
        fixture.holdsWrites = true
        let (store, _) = makeStore(fixture)
        let operation = Task { await store.convertTaskToListItem(taskId: 42, listId: 9) }
        await fulfillment(of: [fixture.entered], timeout: 3)
        store.editorCatalogViewport.retireDeniedAuthority()
        let revision = store.taskDataRevision

        fixture.releaseWrite()
        await operation.value

        XCTAssertEqual(fixture.requests.count, 1)
        XCTAssertTrue(store.editorCatalogViewport.hasLostAuthority)
        XCTAssertEqual(store.selectedListId, 6)
        XCTAssertTrue(store.listItemsByList.isEmpty)
        XCTAssertEqual(store.taskDataRevision, revision + 1)
    }

    func testHeldOldFailureDoesNotOverwriteANewerEditorDraftError() async {
        let fixture = TaskToListTransportFixture()
        fixture.holdsWrites = true
        fixture.writeStatus = 503
        let (store, _) = makeStore(fixture)
        let operation = Task { await store.convertTaskToListItem(taskId: 42, listId: 9) }
        await fulfillment(of: [fixture.entered], timeout: 3)
        store.selectedTask = task(id: 43, title: "New raw title")
        store.errorMessage = "New editor message"
        let revision = store.taskDataRevision

        fixture.releaseWrite()
        await operation.value

        XCTAssertEqual(fixture.requests.count, 1)
        XCTAssertEqual(store.selectedTask?.title, "New raw title")
        XCTAssertEqual(store.errorMessage, "New editor message")
        XCTAssertEqual(store.taskDataRevision, revision)
    }

    private func makeStore(
        _ fixture: TaskToListTransportFixture,
        local: Bool = false
    ) -> (WorkspaceStore, TaskToListAuthFixture) {
        TaskToListURLProtocol.fixture = fixture
        let auth = TaskToListAuthFixture()
        var configuration = AppConfiguration.current
        configuration.authMode = local ? .localDevelopment : .microsoft
        configuration.billing = .disabled
        let store = WorkspaceStore(
            configuration: configuration,
            widgetSnapshotWriter: TaskToListSnapshotWriter(),
            deletionRecoveryAccountLoader: { _ in nil }
        )
        store.authService = auth
        store.api = makeClient(auth)
        store.isSignedIn = true
        store.selectedWorkspaceId = 7
        store.selectedTaskWorkspaceId = 7
        store.selectedTask = task(id: 42, title: "Original title")
        store.isTaskEditorPresented = true
        store.selectedListId = 6
        return (store, auth)
    }

    private func makeClient(_ auth: AuthService) -> KanbanAPIClient {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [TaskToListURLProtocol.self]
        return KanbanAPIClient(
            baseURL: URL(string: "https://task-to-list.invalid")!,
            authService: auth,
            session: URLSession(configuration: configuration)
        )
    }

    private func task(id: Int, title: String) -> KanbanTask {
        var value = KanbanTask.blank(boardId: 3, columnName: "Open")
        value.id = id
        value.title = title
        value.description = "Raw description"
        value.workspaceId = 7
        value.checklistCount = 1000
        value.completedChecklistCount = 400
        return value
    }

    private enum AuthorityReplacement: CaseIterable {
        case api, account, auth, workspace
    }

    private enum ReceiptMismatch: CaseIterable {
        case identity, list, workspace
    }
}

@MainActor
private final class TaskToListAuthFixture: AuthService {
    var isAuthenticated = true
    var accountName = "Synthetic account"
    var sessionGeneration: UInt64 = 0
    var currentUser: KanbanAuthUser? = KanbanAuthUser(
        id: 71, displayName: "Synthetic account", email: "fixture@example.invalid",
        billingEmail: nil, billingDisplayName: nil, billingEmailUpdatedAt: nil, identities: []
    )

    func signIn() async throws { isAuthenticated = true }
    func signOut() async {
        isAuthenticated = false
        currentUser = nil
        sessionGeneration &+= 1
    }
    func authenticationHeaders() async throws -> [String: String] { [:] }
}

@MainActor
private final class TaskToListSnapshotWriter: WidgetAgendaSnapshotWriting {
    func write(_ snapshot: WidgetAgendaSnapshot) throws {}
}

private final class TaskToListTransportFixture: @unchecked Sendable {
    private let lock = NSLock()
    private var recorded: [URLRequest] = []
    private var capturedWriteBody: Data?
    private var held: TaskToListURLProtocol?
    let entered = XCTestExpectation(description: "Original copy POST dispatched")
    var holdsWrites = false
    var failReads = false
    var writeStatus = 200
    var writeError: Error?
    var receipt: TaskListItem = {
        var item = TaskListItem.blank(listId: 9)
        item.id = 77
        item.title = "Copied raw title"
        item.notes = "Copied raw description"
        item.workspaceId = 7
        return item
    }()

    var requests: [URLRequest] { lock.withLock { recorded } }
    var writeBody: Data? { lock.withLock { capturedWriteBody } }

    func start(_ transport: TaskToListURLProtocol) {
        let request = transport.request
        let body = request.httpMethod == "POST" ? requestBody(request) : nil
        let shouldHold = lock.withLock {
            recorded.append(request)
            if request.httpMethod == "POST" { capturedWriteBody = body }
            if holdsWrites && request.httpMethod == "POST" {
                held = transport
                return true
            }
            return false
        }
        if request.httpMethod == "POST" { entered.fulfill() }
        if !shouldHold { respond(transport) }
    }

    func releaseWrite() {
        let transport = lock.withLock {
            holdsWrites = false
            defer { held = nil }
            return held
        }
        if let transport { respond(transport) }
    }

    private func respond(_ transport: TaskToListURLProtocol) {
        let request = transport.request
        do {
            if request.httpMethod == "POST" {
                if let writeError { throw writeError }
                transport.finish(status: writeStatus, data: try JSONEncoder().encode(receipt))
            } else if failReads {
                transport.finish(status: 503, data: Data())
            } else if request.url?.path.hasSuffix("/items") == true {
                transport.finish(status: 200, data: try itemPage(request))
            } else {
                transport.finish(status: 503, data: Data())
            }
        } catch {
            transport.fail(error)
        }
    }

    private func itemPage(_ request: URLRequest) throws -> Data {
        let cursor = URLComponents(url: request.url!, resolvingAgainstBaseURL: false)?
            .queryItems?.first { $0.name == "cursor" }?.value
        let start = cursor.flatMap(Int.init) ?? 0
        let items = (start + 1...min(start + 100, 1000)).map { id in
            var item = TaskListItem.blank(listId: 9)
            item.id = id
            item.title = "Item \(id)"
            return item
        }
        let encoded = try JSONEncoder().encode(items)
        var page: [String: Any] = [
            "items": try JSONSerialization.jsonObject(with: encoded),
            "collectionVersion": "local-complete-list",
            "totalCount": 1000
        ]
        if start + 100 < 1000 { page["nextCursor"] = String(start + 100) }
        return try JSONSerialization.data(withJSONObject: page)
    }
}

private final class TaskToListURLProtocol: URLProtocol {
    nonisolated(unsafe) static var fixture: TaskToListTransportFixture?

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() {
        guard let fixture = Self.fixture else {
            fail(URLError(.badServerResponse))
            return
        }
        fixture.start(self)
    }
    override func stopLoading() {}

    func finish(status: Int, data: Data) {
        let response = HTTPURLResponse(
            url: request.url!, statusCode: status, httpVersion: nil, headerFields: nil
        )!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: data)
        client?.urlProtocolDidFinishLoading(self)
    }

    func fail(_ error: Error) {
        client?.urlProtocol(self, didFailWithError: error)
    }
}
