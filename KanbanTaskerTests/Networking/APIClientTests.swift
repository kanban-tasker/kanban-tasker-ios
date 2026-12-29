import XCTest
@testable import KanbanTasker

private let expectedAccessDenial = AppConfiguration.independent
    ? "This account does not have workspace access on this server."
    : "Subscribe to use your cloud workspace."

@MainActor
final class APIClientTests: XCTestCase {
    func testDefaultWorkspaceOnboardingUsesRealTransportFor503RecoveryAndCreateLimitDenial() async throws {
        for denied in [false, true] {
            let requests = LockedStringArray()
            URLProtocolMock.requestHandler = { @Sendable request in
                let path = request.url!.path
                requests.append("\(request.httpMethod!) \(path)")
                var status = 200
                let body: Data
                switch path {
                case "/api/v1/paging/capabilities":
                    body = Data(#"{"version":1,"defaultPageSize":50,"maxPageSize":100,"collections":["workspaces","workspace-anchors","workspace-before-anchors","boards","board-anchors","board-before-anchors","board-summary-column-counts"]}"#.utf8)
                case "/api/v1/workspaces/default":
                    XCTAssertEqual(request.httpMethod, "POST")
                    XCTAssertNil(request.httpBody)
                    XCTAssertNil(request.httpBodyStream)
                    let attempt = requests.snapshot.filter { $0 == "POST /api/v1/workspaces/default" }.count
                    status = denied ? 402 : (attempt == 1 ? 503 : 200)
                    body = status == 200 ? workspaceResponseData() : Data((denied
                        ? #"{"status":402,"feature":"max_workspaces","billingState":"limited"}"#
                        : #"{"status":503,"extensions":{"code":"billing_cache_authority_unavailable"}}"#).utf8)
                case "/api/v1/workspaces/5":
                    XCTAssertEqual(request.httpMethod, "GET")
                    body = workspaceResponseData()
                case "/api/v1/workspaces", "/api/v1/workspaces/5/boards":
                    XCTAssertEqual(request.httpMethod, "GET", "No generic workspace or board create")
                    let query = URLComponents(url: request.url!, resolvingAgainstBaseURL: false)?.queryItems ?? []
                    XCTAssertEqual(query.first { $0.name == "query" }?.value, "")
                    if path == "/api/v1/workspaces", !requests.snapshot.contains("POST /api/v1/workspaces/default") {
                        XCTAssertEqual(query.first { $0.name == "archive" }?.value, "active")
                    }
                    let committed = !denied && path == "/api/v1/workspaces" && requests.snapshot.filter { $0 == "POST /api/v1/workspaces/default" }.count == 2
                    let items = committed ? String(decoding: workspaceResponseData(), as: UTF8.self) : ""
                    let count = committed ? 1 : 0
                    body = Data("{\"items\":[\(items)],\"collectionVersion\":\"fixture\",\"totalCount\":\(count),\"counts\":{\"activeCount\":\(count),\"archivedCount\":0}}".utf8)
                default:
                    XCTFail("Unexpected onboarding request: \(path)")
                    throw URLError(.unsupportedURL)
                }
                return (HTTPURLResponse(url: request.url!, statusCode: status, httpVersion: nil,
                    headerFields: ["Retry-After": "0"])!, body)
            }
            var configuration = AppConfiguration.current
            configuration.apiBaseURL = URL(string: "https://onboarding.example.test")!
            configuration.authMode = .microsoft
            configuration.billing.isEnabled = false
            let auth = StaticAuthService(headers: ["Authorization": "Bearer fixture"])
            auth.currentUser = KanbanAuthUser(id: 42, displayName: "Fixture", email: "fixture@example.test",
                billingEmail: nil, billingDisplayName: nil, billingEmailUpdatedAt: nil, identities: [])
            let sessionConfiguration = URLSessionConfiguration.ephemeral
            sessionConfiguration.protocolClasses = [URLProtocolMock.self]
            let store = WorkspaceStore(configuration: configuration)
            store.api = KanbanAPIClient(baseURL: configuration.apiBaseURL, authService: auth,
                session: URLSession(configuration: sessionConfiguration))
            store.authService = auth
            store.isSignedIn = true
            store.selectedWorkspaceId = 0
            var delays: [TimeInterval] = []
            store.workspaceEnsureDelay = { delays.append($0) }
            do {
                try await store.loadWorkspace(refreshWidget: false)
                XCTAssertFalse(denied)
                XCTAssertEqual(store.selectedWorkspaceId, 5)
            } catch let error as APIError {
                XCTAssertTrue(denied)
                XCTAssertEqual(error.statusCode, 402)
                XCTAssertEqual(store.selectedWorkspaceId, 0)
                func presentation() -> HostedWorkspaceAccessResolution.Presentation {
                    store.hostedWorkspaceAccessResolution(billingIsEnabled: true, billingAccess: .allowed,
                        billingIssue: nil, billingRevision: 1).presentation
                }
                XCTAssertEqual(presentation(), .workspaceLimitReached)
                let passive = await store.retryHostedWorkspaceAccess(billingIsEnabled: true) { .allowed(revision: 1) }
                XCTAssertFalse(passive)
                let signal = await store.revalidateHostedWorkspaceAccessAfterBillingSignal(for: 2)
                XCTAssertFalse(signal)
                XCTAssertEqual(requests.snapshot.filter { $0.hasPrefix("POST") }.count, 1)
                let retry = await store.retryHostedWorkspaceAccess(billingIsEnabled: true, force: true,
                    retryWorkspaceLimit: true) { .allowed(revision: 2) }
                XCTAssertFalse(retry)
                XCTAssertEqual(presentation(), .workspaceLimitReached)
            }
            XCTAssertEqual(delays, denied ? [] : [0])
            XCTAssertEqual(requests.snapshot.filter { $0.hasPrefix("POST") },
                Array(repeating: "POST /api/v1/workspaces/default", count: 2))
        }
    }

    func testEnsureDefaultWorkspacePostsAuthenticatedEmptyBodyAndUsesReturnedID() async throws {
        let requests = LockedStringArray()
        URLProtocolMock.requestHandler = { request in
            requests.append("\(request.httpMethod!) \(request.url!.path)")
            XCTAssertEqual(request.value(forHTTPHeaderField: "Authorization"), "Bearer fixture")
            XCTAssertNil(request.httpBody)
            XCTAssertNil(request.httpBodyStream)
            XCTAssertNil(request.url?.query)
            return (HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!, workspaceResponseData())
        }
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [URLProtocolMock.self]
        let client = KanbanAPIClient(baseURL: URL(string: "https://kanban.example")!,
            authService: StaticAuthService(headers: ["Authorization": "Bearer fixture"]), session: URLSession(configuration: config))
        let result = try await client.ensureDefaultWorkspace()
        XCTAssertEqual(result.id, 5)
        XCTAssertEqual(requests.snapshot, ["POST /api/v1/workspaces/default"])
    }

    func testEnsurePreservesActualStatusCodeAndRetryAfterWithoutTransportReplay() async {
        for status in [503, 402, 403, 429, 404] {
            for nested in [false, true] {
                let requests = LockedStringArray()
                URLProtocolMock.requestHandler = { request in
                    requests.append(request.httpMethod!)
                    let code = #""code":"billing_cache_authority_unavailable""#
                    let body = nested ? "{\"status\":503,\"extensions\":{\(code)}}" : "{\"status\":503,\(code)}"
                    return (HTTPURLResponse(url: request.url!, statusCode: status, httpVersion: nil,
                        headerFields: ["Retry-After": "3"])!, Data(body.utf8))
                }
                do { _ = try await agendaCollectionClient().ensureDefaultWorkspace(); XCTFail("Expected failure") }
                catch let error as DefaultWorkspaceFailure {
                    XCTAssertEqual(error.statusCode, status)
                    XCTAssertEqual(error.code, "billing_cache_authority_unavailable")
                    XCTAssertEqual(error.retryAfter, "3")
                    XCTAssertEqual(error.underlying.statusCode, status)
                    XCTAssertEqual(error.retryDelay(now: Date()), status == 503 ? 3 : nil)
                } catch { XCTFail("Unexpected \(error)") }
                XCTAssertEqual(requests.snapshot, ["POST"])
            }
        }
    }

    func testEnsureRetryPolicyHonorsDateDefaultBudgetAndExactCode() {
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = TimeZone(secondsFromGMT: 0)
        formatter.dateFormat = "EEE, dd MMM yyyy HH:mm:ss zzz"
        for (header, expected) in [(nil, 1.0), ("0", 0), ("5", 5), ("6", nil), ("invalid", nil),
            (formatter.string(from: now.addingTimeInterval(3)), 3),
            (formatter.string(from: now.addingTimeInterval(60)), nil)] as [(String?, Double?)] {
            let error = DefaultWorkspaceFailure(statusCode: 503, code: "billing_cache_authority_unavailable",
                retryAfter: header, underlying: .requestFailed(503, "Unavailable"))
            XCTAssertEqual(error.retryDelay(now: now), expected)
        }
        for code in [nil, "billing_access_refresh_required", "billing_service_unavailable", "BILLING_CACHE_AUTHORITY_UNAVAILABLE"] as [String?] {
            XCTAssertNil(DefaultWorkspaceFailure(statusCode: 503, code: code, retryAfter: "0",
                underlying: .requestFailed(503, "Unavailable")).retryDelay(now: now))
        }
    }

    func testEnsureAdmissionRejectsRetiredOperationBeforeSending() async {
        let requests = LockedStringArray()
        URLProtocolMock.requestHandler = { request in
            requests.append(request.httpMethod!)
            return (HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!, workspaceResponseData())
        }
        do {
            _ = try await agendaCollectionClient().ensureDefaultWorkspace(admission: { throw CancellationError() })
            XCTFail("Retired owner sent a command")
        } catch is CancellationError {} catch { XCTFail("Unexpected \(error)") }
        XCTAssertTrue(requests.snapshot.isEmpty)
    }

    func testWorkspaceReadRetriesStaleBillingAccessOnceAfterServerDelay() async throws {
        let requests = LockedStringArray()
        URLProtocolMock.requestHandler = { request in
            requests.append(request.url!.path)
            let first = requests.snapshot.count == 1
            return (HTTPURLResponse(url: request.url!, statusCode: first ? 503 : 200,
                                    httpVersion: nil, headerFields: ["Retry-After": "1"])!,
                    first ? Data(#"{"extensions":{"code":"billing_access_refresh_required","billingState":"unavailable"}}"#.utf8)
                          : workspaceResponseData())
        }
        let start = ContinuousClock.now
        let workspace = try await agendaCollectionClient().getDiscoveryWorkspace(id: 5)

        XCTAssertEqual(workspace.id, 5)
        XCTAssertEqual(requests.snapshot, Array(repeating: "/api/v1/workspaces/5", count: 2))
        XCTAssertGreaterThanOrEqual(start.duration(to: .now), .seconds(1))
    }

    func testBillingAccessRetrySurfacesTheLastResponse() async {
        for (status, code, state, expectedMessage) in [
            (503, "billing_access_refresh_required", "unavailable", "Couldn’t refresh billing access. Try again."),
            (503, "billing_service_unavailable", "unavailable", "Billing status is temporarily unavailable. Try again shortly."),
            (402, "workspace_access", "inactive", expectedAccessDenial)
        ] {
            let requests = stubBillingResponses([
                (503, "billing_access_refresh_required", "unavailable", "0"),
                (status, code, state, "0")
            ])
            do {
                _ = try await agendaCollectionClient().getDiscoveryWorkspace(id: 5)
                XCTFail("Expected the second response to be authoritative.")
            } catch let error as APIError {
                XCTAssertEqual(error.statusCode, status)
                XCTAssertEqual(error.problemCode, code)
                XCTAssertEqual(APIError.userFacingMessage(for: error), expectedMessage)
            } catch { XCTFail("Unexpected error: \(error)") }
            XCTAssertEqual(requests.snapshot, ["GET", "GET"])
        }
    }

    func testBillingAccessRetryDoesNotReplayOtherFailuresOrLongBackoff() async {
        for (status, code, header) in [
            (503, "billing_service_unavailable", "0"),
            (503, "", "0"), (502, "billing_access_refresh_required", "0"),
            (429, "billing_access_refresh_required", "0"), (402, "workspace_access", "0"),
            (503, "billing_access_refresh_required", "60"), (503, "billing_access_refresh_required", "invalid")
        ] {
            let requests = stubBillingResponses([(status, code, "", header)])
            do {
                _ = try await agendaCollectionClient().getDiscoveryWorkspace(id: 5)
                XCTFail("Unexpected recovery.")
            } catch let error as APIError {
                XCTAssertEqual(error.statusCode, status)
            } catch { XCTFail("Unexpected error: \(error)") }
            XCTAssertEqual(requests.snapshot, ["GET"])
        }
    }

    func testBillingAccessRetryNeverResubmitsAWrittenTask() async {
        let requests = stubBillingResponses([(503, "billing_access_refresh_required", "unavailable", "0")])
        var task = KanbanTask.blank(boardId: 7, columnName: "Open")
        task.id = 42
        do {
            _ = try await agendaCollectionClient().saveTask(task, workspaceId: 5)
            XCTFail("A failed write must not be retried.")
        } catch let error as APIError {
            XCTAssertEqual(error.problemCode, "billing_access_refresh_required")
        } catch { XCTFail("Unexpected error: \(error)") }
        XCTAssertEqual(requests.snapshot, ["PATCH"])
    }

    func testAuthenticationRecoveryDoesNotResetTheBillingRetryBudget() async {
        let requests = stubBillingResponses([
            (503, "billing_access_refresh_required", "unavailable", "0"),
            (401, "", "", "0"),
            (503, "billing_access_refresh_required", "unavailable", "0")
        ])
        let auth = RefreshingAuthService()
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [URLProtocolMock.self]
        let client = KanbanAPIClient(baseURL: URL(string: "https://kanban.example")!,
                                     authService: auth, session: URLSession(configuration: config))
        do {
            _ = try await client.getDiscoveryWorkspace(id: 5)
            XCTFail("Authentication recovery must not permit a second billing retry.")
        } catch let error as APIError {
            XCTAssertEqual(error.problemCode, "billing_access_refresh_required")
        } catch { XCTFail("Unexpected error: \(error)") }
        XCTAssertEqual(auth.refreshCount, 1)
        XCTAssertEqual(requests.snapshot, ["GET", "GET", "GET"])
    }

    func testCancelledStaleBillingReadDoesNotSendAgain() async {
        let received = expectation(description: "The first GET was dispatched")
        let requests = LockedStringArray()
        URLProtocolMock.requestHandler = { request in
            requests.append(request.httpMethod ?? "")
            received.fulfill()
            return (HTTPURLResponse(url: request.url!, statusCode: 503, httpVersion: nil,
                                    headerFields: ["Retry-After": "5"])!,
                    Data(#"{"code":"billing_access_refresh_required"}"#.utf8))
        }
        let client = agendaCollectionClient()
        let read = Task { try await client.getDiscoveryWorkspace(id: 5) }
        await fulfillment(of: [received], timeout: 2)
        read.cancel()
        do {
            _ = try await read.value
            XCTFail("The cancelled read must not complete.")
        } catch is CancellationError {
            XCTAssertEqual(requests.snapshot, ["GET"])
        } catch { XCTFail("Unexpected error: \(error)") }
    }

    private func stubBillingResponses(_ responses: [(Int, String, String, String)]) -> LockedStringArray {
        let requests = LockedStringArray()
        URLProtocolMock.requestHandler = { request in
            requests.append(request.httpMethod ?? "")
            let index = requests.snapshot.count - 1
            XCTAssertLessThan(index, responses.count, "Unexpected additional request")
            let (status, code, state, header) = responses[min(index, responses.count - 1)]
            let data = try JSONSerialization.data(withJSONObject: ["code": code, "billingState": state])
            return (HTTPURLResponse(url: request.url!, statusCode: status, httpVersion: nil,
                                    headerFields: ["Retry-After": header])!, data)
        }
        return requests
    }

    func testTaskSavePreservesOpaqueServerVersionFromLookup() async throws {
        let version = "2026-10-09T19:10:20.1234567+00:00"
        let response = Data("""
        {"id":42,"boardId":7,"title":"Versioned task","category":"Open","positionKey":0,"updatedAt":"\(version)"}
        """.utf8)
        URLProtocolMock.requestHandler = { request in
            XCTAssertEqual(request.url?.path, "/api/v1/workspaces/5/tasks/42")
            if request.httpMethod == "PATCH" {
                let body = try XCTUnwrap(requestBody(request))
                let payload = try XCTUnwrap(JSONSerialization.jsonObject(with: body) as? [String: Any])
                XCTAssertEqual(payload["updatedAt"] as? String, version)
                XCTAssertEqual(payload["category"] as? String, "Closed")
            } else {
                XCTAssertEqual(request.httpMethod, "GET")
            }
            return (HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!, response)
        }
        let client = agendaCollectionClient()
        var task = try await client.getTask(taskId: 42, workspaceId: 5)
        XCTAssertEqual(task.updatedAt, version)
        let encoded = try JSONEncoder().encode(task)
        let transferred = try JSONDecoder().decode(KanbanTask.self, from: encoded)
        XCTAssertEqual(transferred.updatedAt, version)
        task.category = "Closed"

        let saved = try await client.saveTask(task, workspaceId: 5)

        XCTAssertEqual(saved.updatedAt, version)
    }

    func testTaskSaveOmitsLegacyAbsentOrNullServerVersion() throws {
        for versionField in ["", ",\"updatedAt\":null"] {
            let data = Data("""
            {"id":42,"boardId":7,"title":"Legacy task","category":"Open","positionKey":0\(versionField)}
            """.utf8)
            let task = try JSONDecoder().decode(KanbanTask.self, from: data)
            XCTAssertNil(task.updatedAt)
            let body = try JSONEncoder().encode(TaskSaveRequest(task: task))
            let payload = try XCTUnwrap(JSONSerialization.jsonObject(with: body) as? [String: Any])
            XCTAssertNil(payload["updatedAt"])
        }
    }

    func testTaskSaveConflictPreservesSubmittedVersionAndDraft() async throws {
        URLProtocolMock.requestHandler = { request in
            XCTAssertEqual(request.httpMethod, "PATCH")
            let body = try XCTUnwrap(requestBody(request))
            let payload = try XCTUnwrap(JSONSerialization.jsonObject(with: body) as? [String: Any])
            XCTAssertEqual(payload["updatedAt"] as? String, "2026-10-09T19:10:20.1234567Z")
            let response = Data(#"{"status":409,"title":"Task changed","code":"task_move_conflict"}"#.utf8)
            return (HTTPURLResponse(url: request.url!, statusCode: 409, httpVersion: nil, headerFields: nil)!, response)
        }
        var task = KanbanTask.blank(boardId: 7, columnName: "Closed")
        task.id = 42
        task.title = "Unsaved draft"
        task.updatedAt = "2026-10-09T19:10:20.1234567Z"
        do {
            _ = try await agendaCollectionClient().saveTask(task, workspaceId: 5)
            XCTFail("A stale location must not be accepted")
        } catch let error as APIError {
            XCTAssertEqual(error.statusCode, 409)
        }
        XCTAssertEqual(task.title, "Unsaved draft")
        XCTAssertEqual(task.category, "Closed")
        XCTAssertEqual(task.updatedAt, "2026-10-09T19:10:20.1234567Z")
    }

    func testExactTaskLookupUsesAuthenticatedWorkspaceRoute() async throws {
        URLProtocolMock.requestHandler = { request in
            XCTAssertEqual(request.url?.path, "/api/v1/workspaces/5/tasks/42")
            XCTAssertEqual(request.httpMethod, "GET")
            XCTAssertNil(request.url?.query)
            XCTAssertEqual(request.value(forHTTPHeaderField: "X-Kanban-Dev-User"), "tester@kanbantasker.dev")
            let data = #"{"id":42,"boardId":7,"title":"Exact task","category":"Backlog","positionKey":0}"#.data(using: .utf8)!
            return (HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!, data)
        }
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [URLProtocolMock.self]
        let client = KanbanAPIClient(
            baseURL: URL(string: "http://localhost:5002")!,
            authService: LocalDevAuthService(userName: "tester@kanbantasker.dev"),
            session: URLSession(configuration: configuration)
        )
        let task = try await client.getTask(taskId: 42, workspaceId: 5)
        XCTAssertEqual(task.id, 42)
        XCTAssertEqual(task.boardId, 7)
    }

    func testLocalDevHeadersAreSentToBackend() async throws {
        URLProtocolMock.requestHandler = { request in
            XCTAssertEqual(request.value(forHTTPHeaderField: "X-Kanban-Dev-User"), "tester@kanbantasker.dev")
            let data = #"{"items":[],"nextCursor":null,"collectionVersion":"fixture"}"#.data(using: .utf8)!
            return (HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!, data)
        }
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [URLProtocolMock.self]
        let client = KanbanAPIClient(
            baseURL: URL(string: "http://localhost:5002")!,
            authService: LocalDevAuthService(userName: "tester@kanbantasker.dev"),
            session: URLSession(configuration: configuration)
        )

        _ = try await client.getBoards(workspaceId: 5)
    }

    func testWorkspaceRoutesDecodeAndSave() async throws {
        var call = 0
        URLProtocolMock.requestHandler = { request in
            call += 1
            if call == 1 {
                XCTAssertEqual(request.url?.path, "/api/v1/workspaces")
                let data = """
                {"items":[
                  {
                    "id": 5,
                    "name": "Client Work",
                    "description": "Launch projects",
                    "slug": "client-work",
                    "role": "Owner",
                    "createdAt": "2026-05-18T12:00:00Z",
                    "archivedAt": null,
                    "boardCount": 3,
                    "listCount": 2
                  }
                ],"nextCursor":null,"collectionVersion":"1"}
                """.data(using: .utf8)!
                return (HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!, data)
            }
            XCTAssertEqual(request.url?.path, "/api/v1/workspaces/5")
            XCTAssertEqual(request.httpMethod, "PATCH")
            let body = try XCTUnwrap(requestBody(request))
            let payload = try XCTUnwrap(JSONSerialization.jsonObject(with: body) as? [String: Any])
            XCTAssertEqual(payload["name"] as? String, "Client Work")
            XCTAssertEqual(payload["description"] as? String, "Launch projects")
            XCTAssertNil(payload["id"])
            XCTAssertNil(payload["slug"])
            XCTAssertNil(payload["role"])
            XCTAssertNil(payload["boardCount"])
            XCTAssertNil(payload["listCount"])
            let data = """
            {
              "id": 5,
              "name": "Client Work",
              "description": "Launch projects",
              "slug": "client-work",
              "role": "Owner",
              "createdAt": "2026-05-18T12:00:00Z",
              "archivedAt": null,
              "boardCount": 3,
              "listCount": 2
            }
            """.data(using: .utf8)!
            return (HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!, data)
        }
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [URLProtocolMock.self]
        let client = KanbanAPIClient(
            baseURL: URL(string: "http://localhost:5002")!,
            authService: LocalDevAuthService(userName: "tester@kanbantasker.dev"),
            session: URLSession(configuration: configuration)
        )

        let workspaces = try await client.getWorkspaces()
        XCTAssertEqual(workspaces.first?.boardCount, 3)
        let saved = try await client.saveWorkspace(workspaces[0])
        XCTAssertEqual(saved.slug, "client-work")
    }

    func testWorkspaceCatalogIncludesArchivedQuery() async throws {
        let values = LockedStringArray()
        URLProtocolMock.requestHandler = { request in
            var value = "missing"
            if let url = request.url,
               let queryItems = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems {
                for queryItem in queryItems where queryItem.name == "includeArchived" {
                    value = queryItem.value ?? "missing"
                    break
                }
            }
            values.append(value)
            let data = #"{"items":[],"nextCursor":null,"collectionVersion":"1"}"#.data(using: .utf8)!
            return (HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!, data)
        }
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [URLProtocolMock.self]
        let client = KanbanAPIClient(
            baseURL: URL(string: "http://localhost:5002")!,
            authService: LocalDevAuthService(userName: "tester@kanbantasker.dev"),
            session: URLSession(configuration: configuration)
        )

        _ = try await client.getWorkspaces(includeArchived: false)
        _ = try await client.getWorkspaces(includeArchived: true)

        XCTAssertEqual(values.snapshot, ["false", "true"])
    }

    func testWorkspaceLifecycleRoutesUseDedicatedArchiveAndPermanentDelete() async throws {
        var call = 0
        URLProtocolMock.requestHandler = { request in
            call += 1
            switch call {
            case 1:
                XCTAssertEqual(request.url?.path, "/api/v1/workspaces/5/archive")
                XCTAssertEqual(request.httpMethod, "POST")
                return (HTTPURLResponse(url: request.url!, statusCode: 204, httpVersion: nil, headerFields: nil)!, Data())
            case 2:
                XCTAssertEqual(request.url?.path, "/api/v1/workspaces/5/restore")
                XCTAssertEqual(request.httpMethod, "POST")
                return (HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!, workspaceResponseData())
            case 3:
                XCTAssertEqual(request.url?.path, "/api/v1/workspaces/5/deletion-impact")
                XCTAssertEqual(request.httpMethod, "GET")
                let data = """
                {
                  "workspaceId": 5,
                  "workspaceName": "Client Work",
                  "archivedAt": "2026-07-19T12:00:00Z",
                  "memberCount": 2,
                  "boardCount": 3,
                  "taskCount": 25,
                  "listCount": 4,
                  "listItemCount": 30,
                  "attachmentCount": 6,
                  "attachmentBytes": 5368709120,
                  "aiConversationCount": 7,
                  "reminderCount": 8
                }
                """.data(using: .utf8)!
                return (HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!, data)
            default:
                XCTAssertEqual(request.url?.path, "/api/v1/workspaces/5")
                XCTAssertEqual(request.httpMethod, "DELETE")
                return (HTTPURLResponse(url: request.url!, statusCode: 204, httpVersion: nil, headerFields: nil)!, Data())
            }
        }
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [URLProtocolMock.self]
        let client = KanbanAPIClient(
            baseURL: URL(string: "http://localhost:5002")!,
            authService: LocalDevAuthService(userName: "tester@kanbantasker.dev"),
            session: URLSession(configuration: configuration)
        )

        try await client.archiveWorkspace(5)
        let restored = try await client.restoreWorkspace(5)
        let impact = try await client.getWorkspaceDeletionImpact(5)
        try await client.deleteWorkspacePermanently(5)

        XCTAssertEqual(restored.id, 5)
        XCTAssertNil(restored.archivedAt)
        XCTAssertEqual(impact.taskCount, 25)
        XCTAssertEqual(impact.attachmentBytes, 5_368_709_120)
        XCTAssertEqual(call, 4)
    }

    func testWorkspaceExportRoutesAndStatusNormalization() async throws {
        let exportID = UUID(uuidString: "13A4EED5-D75A-4DB1-85A4-8CC513A30DB7")!
        var call = 0
        URLProtocolMock.requestHandler = { request in
            call += 1
            switch call {
            case 1:
                XCTAssertEqual(request.url?.path, "/api/v1/workspaces/5/exports")
                XCTAssertEqual(request.httpMethod, "POST")
                return (HTTPURLResponse(url: request.url!, statusCode: 202, httpVersion: nil, headerFields: nil)!, exportJobData(id: exportID, status: "Queued"))
            case 2:
                XCTAssertEqual(request.url?.path, "/api/v1/workspace-exports/13a4eed5-d75a-4db1-85a4-8cc513a30db7")
                XCTAssertEqual(request.httpMethod, "GET")
                return (HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!, exportJobData(id: exportID, status: "COMPLETED"))
            case 3:
                XCTAssertEqual(request.url?.path, "/api/v1/workspace-exports/13a4eed5-d75a-4db1-85a4-8cc513a30db7/download-link")
                XCTAssertEqual(request.httpMethod, "POST")
                let data = """
                {
                  "url": "https://storage.example.test/export.zip?sig=secret",
                  "expiresAt": "2026-07-19T12:15:00Z",
                  "fileName": "Client Work.zip"
                }
                """.data(using: .utf8)!
                return (HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!, data)
            default:
                XCTAssertEqual(request.url?.path, "/api/v1/workspace-exports/13a4eed5-d75a-4db1-85a4-8cc513a30db7")
                XCTAssertEqual(request.httpMethod, "DELETE")
                return (HTTPURLResponse(url: request.url!, statusCode: 204, httpVersion: nil, headerFields: nil)!, Data())
            }
        }
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [URLProtocolMock.self]
        let client = KanbanAPIClient(
            baseURL: URL(string: "http://localhost:5002")!,
            authService: LocalDevAuthService(userName: "tester@kanbantasker.dev"),
            session: URLSession(configuration: configuration)
        )

        let created = try await client.createWorkspaceExport(5)
        let completed = try await client.getWorkspaceExport(exportID)
        let link = try await client.getWorkspaceExportDownloadLink(exportID)
        try await client.cancelWorkspaceExport(exportID)

        XCTAssertEqual(created.state, .queued)
        XCTAssertEqual(completed.state, .completed)
        XCTAssertEqual(link.fileName, "Client Work.zip")
        XCTAssertEqual(WorkspaceExportState.normalized("not-a-status"), .unknown)
        XCTAssertEqual(call, 4)
    }

    func testWorkspaceUpdateCanClearDescription() async throws {
        URLProtocolMock.requestHandler = { request in
            XCTAssertEqual(request.url?.path, "/api/v1/workspaces/5")
            XCTAssertEqual(request.httpMethod, "PATCH")
            let body = try XCTUnwrap(requestBody(request))
            let payload = try XCTUnwrap(JSONSerialization.jsonObject(with: body) as? [String: Any])
            XCTAssertEqual(payload["name"] as? String, "Client Work")
            XCTAssertEqual(payload["description"] as? String, "")
            XCTAssertEqual(payload.count, 2)
            let data = """
            {
              "id": 5,
              "name": "Client Work",
              "description": "",
              "slug": "client-work",
              "role": "Owner",
              "createdAt": "2026-05-18T12:00:00Z",
              "archivedAt": null,
              "boardCount": 3,
              "listCount": 2
            }
            """.data(using: .utf8)!
            return (HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!, data)
        }
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [URLProtocolMock.self]
        let client = KanbanAPIClient(
            baseURL: URL(string: "http://localhost:5002")!,
            authService: LocalDevAuthService(userName: "tester@kanbantasker.dev"),
            session: URLSession(configuration: configuration)
        )
        var workspace = Workspace.blank
        workspace.id = 5
        workspace.name = "Client Work"
        workspace.description = ""

        let saved = try await client.saveWorkspace(workspace)

        XCTAssertEqual(saved.description, "")
    }

    func testMoveTaskUsesExpectedPathAndBody() async throws {
        URLProtocolMock.requestHandler = { request in
            XCTAssertEqual(request.url?.path, "/api/v1/workspaces/5/tasks/12/move")
            XCTAssertEqual(request.httpMethod, "POST")
            let body = try XCTUnwrap(requestBody(request))
            let payload = try XCTUnwrap(JSONSerialization.jsonObject(with: body) as? [String: Any])
            XCTAssertEqual(payload["category"] as? String, "Done")
            XCTAssertEqual(payload["afterTaskId"] as? Int, 42)
            XCTAssertNil(payload["beforeTaskId"] as? Int)
            XCTAssertEqual(payload["clientMoveId"] as? String, "move-1")
            let response = """
            {
              "task": {
                "id": 12,
                "boardId": 7,
                "title": "Moved",
                "category": "Done",
                "positionKey": 3000000,
                "isArchived": false
              },
              "affectedTasks": [
                { "id": 12, "category": "Done", "positionKey": 3000000 }
              ],
              "clientMoveId": "move-1"
            }
            """.data(using: .utf8)!
            return (HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!, response)
        }
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [URLProtocolMock.self]
        let client = KanbanAPIClient(
            baseURL: URL(string: "http://localhost:5002")!,
            authService: LocalDevAuthService(userName: "tester@kanbantasker.dev"),
            session: URLSession(configuration: configuration)
        )

        let result = try await client.moveTask(
            taskId: 12,
            request: MoveTaskRequest(category: "Done", beforeTaskId: nil, afterTaskId: 42, clientMoveId: "move-1"),
            workspaceId: 5
        )

        XCTAssertEqual(result.task.positionKey, 3_000_000)
        XCTAssertEqual(result.affectedTasks.first?.id, 12)
    }

    func testSaveTaskSendsReminderOffsetMinutes() async throws {
        URLProtocolMock.requestHandler = { request in
            XCTAssertEqual(request.url?.path, "/api/v1/workspaces/5/tasks/12")
            XCTAssertEqual(request.httpMethod, "PATCH")
            let body = try XCTUnwrap(requestBody(request))
            let payload = try XCTUnwrap(JSONSerialization.jsonObject(with: body) as? [String: Any])
            XCTAssertEqual(payload["id"] as? Int, 12)
            XCTAssertEqual(payload["boardId"] as? Int, 7)
            XCTAssertEqual(payload["title"] as? String, "Reminder task")
            XCTAssertEqual(payload["category"] as? String, "Open")
            XCTAssertEqual(payload["positionKey"] as? Int, 0)
            XCTAssertEqual(payload["reminderOffsetMinutes"] as? Int, 0)
            XCTAssertNil(payload["reminderTime"])
            XCTAssertNil(payload["steps"])
            XCTAssertNil(payload["checklistCount"])
            XCTAssertNil(payload["completedChecklistCount"])
            XCTAssertNil(payload["workspaceId"])
            XCTAssertNil(payload["workspaceName"])
            XCTAssertNil(payload["boardName"])
            XCTAssertNil(payload["columnName"])
            let response = """
            {
              "id": 12,
              "boardId": 7,
              "title": "Reminder task",
              "category": "Open",
              "positionKey": 1500000,
              "isArchived": false,
              "reminderOffsetMinutes": 0
            }
            """.data(using: .utf8)!
            return (HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!, response)
        }
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [URLProtocolMock.self]
        let client = KanbanAPIClient(
            baseURL: URL(string: "http://localhost:5002")!,
            authService: LocalDevAuthService(userName: "tester@kanbantasker.dev"),
            session: URLSession(configuration: configuration)
        )
        var task = KanbanTask.blank(boardId: 7, columnName: "Open")
        task.id = 12
        task.title = "Reminder task"
        task.reminderOffsetMinutes = 0
        task.reminderTime = "2026-06-22T17:00:00Z"
        task.steps = [TaskStep(id: 1, taskId: 12, title: "Step", isComplete: false, position: 1, completedAt: nil)]
        task.checklistCount = 3
        task.completedChecklistCount = 1
        task.workspaceId = 99
        task.workspaceName = "Client workspace"
        task.boardName = "Client board"
        task.columnName = "Ready"

        let saved = try await client.saveTask(task, workspaceId: 5)

        XCTAssertEqual(saved.reminderOffsetMinutes, 0)
    }

    func testSaveTaskEncodesNoReminderAsNegativeOneInNarrowPayload() async throws {
        URLProtocolMock.requestHandler = { request in
            XCTAssertEqual(request.url?.path, "/api/v1/workspaces/5/tasks/12")
            XCTAssertEqual(request.httpMethod, "PATCH")
            let body = try XCTUnwrap(requestBody(request))
            let payload = try XCTUnwrap(JSONSerialization.jsonObject(with: body) as? [String: Any])
            XCTAssertEqual(payload["reminderOffsetMinutes"] as? Int, -1)
            XCTAssertNil(payload["reminderTime"])
            let response = """
            {
              "id": 12,
              "boardId": 7,
              "title": "No reminder task",
              "category": "Open",
              "positionKey": 1500000,
              "isArchived": false,
              "reminderOffsetMinutes": -1
            }
            """.data(using: .utf8)!
            return (HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!, response)
        }
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [URLProtocolMock.self]
        let client = KanbanAPIClient(
            baseURL: URL(string: "http://localhost:5002")!,
            authService: LocalDevAuthService(userName: "tester@kanbantasker.dev"),
            session: URLSession(configuration: configuration)
        )
        var task = KanbanTask.blank(boardId: 7, columnName: "Open")
        task.id = 12
        task.title = "No reminder task"
        task.reminderOffsetMinutes = nil
        task.reminderTime = "2026-06-22T17:00:00Z"

        let saved = try await client.saveTask(task, workspaceId: 5)

        XCTAssertNil(saved.reminderOffsetMinutes)
    }

    func testAttachmentRoutesUseWorkspaceScopedPathsAndBodies() async throws {
        var call = 0
        URLProtocolMock.requestHandler = { request in
            call += 1
            switch call {
            case 1:
                XCTAssertEqual(request.url?.path, "/api/v1/workspaces/5/tasks/12/attachments")
                XCTAssertEqual(request.httpMethod, "GET")
                let data = """
                {"items":[{
                  "id": 101,
                  "taskId": 12,
                  "workspaceId": 5,
                  "fileName": "brief.pdf",
                  "contentType": "application/pdf",
                  "sizeBytes": 2048,
                  "uploadStatus": "active",
                  "createdAt": "2026-06-01T12:00:00Z",
                  "completedAt": "2026-06-01T12:01:00Z"
                }],"nextCursor":null,"collectionVersion":"1"}
                """.data(using: .utf8)!
                return (HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!, data)
            case 2:
                XCTAssertEqual(request.url?.path, "/api/v1/workspaces/5/tasks/12/attachments/uploads")
                XCTAssertEqual(request.httpMethod, "POST")
                let body = try XCTUnwrap(requestBody(request))
                let payload = try XCTUnwrap(JSONSerialization.jsonObject(with: body) as? [String: Any])
                XCTAssertEqual(payload["fileName"] as? String, "brief.pdf")
                XCTAssertEqual(payload["contentType"] as? String, "application/pdf")
                XCTAssertEqual(payload["sizeBytes"] as? Int, 2048)
                XCTAssertEqual(payload["clientUploadId"] as? String, "upload-1")
                let data = """
                {
                  "attachment": {
                    "id": 101,
                    "taskId": 12,
                    "workspaceId": 5,
                    "fileName": "brief.pdf",
                    "contentType": "application/pdf",
                    "sizeBytes": 2048,
                    "uploadStatus": "pending",
                    "createdAt": "2026-06-01T12:00:00Z"
                  },
                  "uploadUrl": "https://storage.example/blob?sas=1",
                  "expiresAt": "2026-06-01T12:10:00Z",
                  "transferMode": "single",
                  "singleUploadThresholdBytes": 8388608,
                  "blockSizeBytes": 4194304,
                  "blockUploadConcurrency": 2,
                  "maxFileSizeBytes": 104857600,
                  "requiredHeaders": { "x-ms-blob-type": "BlockBlob" }
                }
                """.data(using: .utf8)!
                return (HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!, data)
            case 3:
                XCTAssertEqual(request.url?.path, "/api/v1/workspaces/5/tasks/12/attachments/101/complete")
                XCTAssertEqual(request.httpMethod, "POST")
                let body = try XCTUnwrap(requestBody(request))
                let payload = try XCTUnwrap(JSONSerialization.jsonObject(with: body) as? [String: Any])
                XCTAssertEqual(payload["eTag"] as? String, "\"etag\"")
                XCTAssertEqual(payload["sizeBytes"] as? Int, 2048)
                let data = """
                {
                  "id": 101,
                  "taskId": 12,
                  "workspaceId": 5,
                  "fileName": "brief.pdf",
                  "contentType": "application/pdf",
                  "sizeBytes": 2048,
                  "uploadStatus": "active",
                  "createdAt": "2026-06-01T12:00:00Z",
                  "completedAt": "2026-06-01T12:01:00Z"
                }
                """.data(using: .utf8)!
                return (HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!, data)
            case 4:
                XCTAssertEqual(request.url?.path, "/api/v1/workspaces/5/tasks/12/attachments/101/download-link")
                XCTAssertEqual(request.httpMethod, "POST")
                let data = """
                {
                  "downloadUrl": "https://storage.example/blob?download=1",
                  "expiresAt": "2026-06-01T12:10:00Z",
                  "fileName": "brief.pdf",
                  "contentType": "application/pdf",
                  "sizeBytes": 2048
                }
                """.data(using: .utf8)!
                return (HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!, data)
            case 5:
                XCTAssertEqual(request.url?.path, "/api/v1/workspaces/5/tasks/12/attachments/101/cancel")
                XCTAssertEqual(request.httpMethod, "POST")
                let data = """
                {
                  "id": 101,
                  "taskId": 12,
                  "workspaceId": 5,
                  "fileName": "brief.pdf",
                  "contentType": "application/pdf",
                  "sizeBytes": 2048,
                  "uploadStatus": "canceled",
                  "createdAt": "2026-06-01T12:00:00Z"
                }
                """.data(using: .utf8)!
                return (HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!, data)
            default:
                XCTAssertEqual(request.url?.path, "/api/v1/workspaces/5/tasks/12/attachments/101")
                XCTAssertEqual(request.httpMethod, "DELETE")
                return (HTTPURLResponse(url: request.url!, statusCode: 204, httpVersion: nil, headerFields: nil)!, Data())
            }
        }
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [URLProtocolMock.self]
        let client = KanbanAPIClient(
            baseURL: URL(string: "http://localhost:5002")!,
            authService: LocalDevAuthService(userName: "tester@kanbantasker.dev"),
            session: URLSession(configuration: configuration)
        )

        let attachments = try await client.getTaskAttachments(taskId: 12, workspaceId: 5)
        XCTAssertEqual(attachments.first?.displayName, "brief.pdf")

        let session = try await client.createAttachmentUpload(
            taskId: 12,
            request: CreateAttachmentUploadRequest(
                fileName: "brief.pdf",
                contentType: "application/pdf",
                sizeBytes: 2048,
                sha256: nil,
                clientUploadId: "upload-1"
            ),
            workspaceId: 5
        )
        XCTAssertFalse(session.usesBlockUpload)
        XCTAssertEqual(session.requiredHeaders?["x-ms-blob-type"], "BlockBlob")

        let completed = try await client.completeAttachmentUpload(
            taskId: 12,
            attachmentId: 101,
            request: CompleteAttachmentUploadRequest(sha256: nil, eTag: "\"etag\"", sizeBytes: 2048),
            workspaceId: 5
        )
        XCTAssertTrue(completed.isActive)

        let download = try await client.getAttachmentDownloadLink(taskId: 12, attachmentId: 101, workspaceId: 5)
        XCTAssertEqual(download.fileName, "brief.pdf")

        try await client.cancelAttachmentUpload(taskId: 12, attachmentId: 101, workspaceId: 5)

        try await client.deleteAttachment(taskId: 12, attachmentId: 101, workspaceId: 5)
    }

    func testTaskActivityRoutesUseWorkspaceScopedPathsAndBodies() async throws {
        var call = 0
        URLProtocolMock.requestHandler = { request in
            call += 1
            switch call {
            case 1:
                XCTAssertEqual(request.url?.path, "/api/v1/workspaces/5/tasks/12/activity")
                XCTAssertEqual(request.httpMethod, "GET")
                let data = """
                {"items":[{
                  "id": 201,
                  "taskId": 12,
                  "authorUserProfileId": 9,
                  "authorDisplayName": "Alex",
                  "body": "Initial update",
                  "createdAt": "2026-07-01T14:30:00Z",
                  "updatedAt": null,
                  "deletedAt": null
                }],"nextCursor":null,"collectionVersion":"1"}
                """.data(using: .utf8)!
                return (HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!, data)
            case 2:
                XCTAssertEqual(request.url?.path, "/api/v1/workspaces/5/tasks/12/activity")
                XCTAssertEqual(request.httpMethod, "POST")
                let body = try XCTUnwrap(requestBody(request))
                let payload = try XCTUnwrap(JSONSerialization.jsonObject(with: body) as? [String: Any])
                XCTAssertEqual(payload["body"] as? String, "Posted from mobile")
                let data = """
                {
                  "id": 202,
                  "taskId": 12,
                  "authorUserProfileId": 9,
                  "authorDisplayName": "Alex",
                  "body": "Posted from mobile",
                  "createdAt": "2026-07-01T15:00:00Z",
                  "updatedAt": null,
                  "deletedAt": null
                }
                """.data(using: .utf8)!
                return (HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!, data)
            case 3:
                XCTAssertEqual(request.url?.path, "/api/v1/workspaces/5/tasks/12/activity/202")
                XCTAssertEqual(request.httpMethod, "PATCH")
                let body = try XCTUnwrap(requestBody(request))
                let payload = try XCTUnwrap(JSONSerialization.jsonObject(with: body) as? [String: Any])
                XCTAssertEqual(payload["body"] as? String, "Edited from mobile")
                let data = """
                {
                  "id": 202,
                  "taskId": 12,
                  "authorUserProfileId": 9,
                  "authorDisplayName": "Alex",
                  "body": "Edited from mobile",
                  "createdAt": "2026-07-01T15:00:00Z",
                  "updatedAt": "2026-07-01T15:05:00Z",
                  "deletedAt": null
                }
                """.data(using: .utf8)!
                return (HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!, data)
            default:
                XCTAssertEqual(request.url?.path, "/api/v1/workspaces/5/tasks/12/activity/202")
                XCTAssertEqual(request.httpMethod, "DELETE")
                return (HTTPURLResponse(url: request.url!, statusCode: 204, httpVersion: nil, headerFields: nil)!, Data())
            }
        }
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [URLProtocolMock.self]
        let client = KanbanAPIClient(
            baseURL: URL(string: "http://localhost:5002")!,
            authService: LocalDevAuthService(userName: "tester@kanbantasker.dev"),
            session: URLSession(configuration: configuration)
        )

        let entries = try await client.getTaskActivityPage(taskId: 12, page: BoardPageRequest(), workspaceId: 5).items
        XCTAssertEqual(entries.first?.body, "Initial update")

        let created = try await client.addTaskActivity(taskId: 12, body: "Posted from mobile", workspaceId: 5)
        XCTAssertEqual(created.id, 202)

        let updated = try await client.updateTaskActivity(taskId: 12, activityId: 202, body: "Edited from mobile", workspaceId: 5)
        XCTAssertEqual(updated.body, "Edited from mobile")
        XCTAssertNotNil(updated.updatedAt)

        try await client.deleteTaskActivity(taskId: 12, activityId: 202, workspaceId: 5)
    }

    func testReorderStepsUsesExpectedPathAndBody() async throws {
        URLProtocolMock.requestHandler = { request in
            XCTAssertEqual(request.url?.path, "/api/v1/tasks/42/steps/reorder")
            XCTAssertEqual(request.httpMethod, "POST")
            let body = try XCTUnwrap(requestBody(request))
            let payload = try JSONDecoder().decode([Int].self, from: body)
            XCTAssertEqual(payload, [8, 5, 13])
            return (HTTPURLResponse(url: request.url!, statusCode: 204, httpVersion: nil, headerFields: nil)!, Data())
        }
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [URLProtocolMock.self]
        let client = KanbanAPIClient(
            baseURL: URL(string: "http://localhost:5002")!,
            authService: LocalDevAuthService(userName: "tester@kanbantasker.dev"),
            session: URLSession(configuration: configuration)
        )

        try await client.reorderSteps(taskId: 42, orderedStepIds: [8, 5, 13])
    }

    func testMicrosoftTodoRoutesUseExpectedPathsAndBodies() async throws {
        var call = 0
        URLProtocolMock.requestHandler = { request in
            call += 1
            switch call {
            case 1:
                XCTAssertEqual(request.url?.path, "/api/v1/microsoft-todo/status")
                let data = #"{"isAvailable":true,"requiresMicrosoftSignIn":false,"accountName":"tester@example.com","message":"Available"}"#.data(using: .utf8)!
                return (HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!, data)
            case 2:
                XCTAssertEqual(request.url?.path, "/api/v1/microsoft-todo/refresh")
                XCTAssertEqual(request.httpMethod, "POST")
                let data = """
                {
                  "accountName": "tester@example.com",
                  "lists": [{ "externalListId": "list/one", "displayName": "Tasks" }],
                  "tasks": [{
                    "externalListId": "list/one",
                    "externalListName": "Tasks",
                    "externalTaskId": "task/one",
                    "title": "Pay bills",
                    "body": "",
                    "importance": "high",
                    "status": "notStarted",
                    "categories": "",
                    "startAt": null,
                    "dueAt": "2026-06-01T20:00:00Z",
                    "reminderAt": null,
                    "isReminderOn": false,
                    "checklistCount": 2,
                    "completedChecklistCount": 1
                  }],
                  "summary": {
                    "accountName": "tester@example.com",
                    "lastRefreshAt": "2026-06-01T20:00:00Z",
                    "cachedTaskCount": 1
                  }
                }
                """.data(using: .utf8)!
                return (HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!, data)
            case 3:
                XCTAssertEqual(URLComponents(url: request.url!, resolvingAgainstBaseURL: false)?.percentEncodedPath, "/api/v1/microsoft-todo/tasks/list%2Fone/task%2Fone/completion")
                XCTAssertEqual(request.httpMethod, "PATCH")
                let body = try XCTUnwrap(requestBody(request))
                let payload = try XCTUnwrap(JSONSerialization.jsonObject(with: body) as? [String: Any])
                XCTAssertEqual(payload["isCompleted"] as? Bool, true)
                let data = """
                {
                  "externalListId": "list/one",
                  "externalListName": "Tasks",
                  "externalTaskId": "task/one",
                  "title": "Pay bills",
                  "importance": "high",
                  "status": "completed",
                  "isReminderOn": false,
                  "checklistCount": 2,
                  "completedChecklistCount": 2
                }
                """.data(using: .utf8)!
                return (HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!, data)
            case 4:
                XCTAssertEqual(URLComponents(url: request.url!, resolvingAgainstBaseURL: false)?.percentEncodedPath, "/api/v1/microsoft-todo/tasks/list%2Fone/task%2Fone/import")
                XCTAssertEqual(request.httpMethod, "POST")
                let body = try XCTUnwrap(requestBody(request))
                let payload = try XCTUnwrap(JSONSerialization.jsonObject(with: body) as? [String: Any])
                XCTAssertEqual(payload["workspaceId"] as? Int, 5)
                XCTAssertEqual(payload["boardId"] as? Int, 7)
                XCTAssertEqual(payload["columnName"] as? String, "Backlog")
                let data = """
                {
                  "id": 99,
                  "boardId": 7,
                  "title": "Pay bills",
                  "category": "Backlog",
                  "positionKey": 1000,
                  "isArchived": false
                }
                """.data(using: .utf8)!
                return (HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!, data)
            default:
                XCTAssertEqual(request.url?.path, "/api/v1/microsoft-todo/import")
                XCTAssertEqual(request.httpMethod, "POST")
                let body = try XCTUnwrap(requestBody(request))
                let payload = try XCTUnwrap(JSONSerialization.jsonObject(with: body) as? [String: Any])
                let tasks = try XCTUnwrap(payload["tasks"] as? [[String: Any]])
                XCTAssertEqual(tasks.first?["listId"] as? String, "list/one")
                let data = #"{"succeeded":1,"failed":0,"messages":[]}"#.data(using: .utf8)!
                return (HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!, data)
            }
        }
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [URLProtocolMock.self]
        let client = KanbanAPIClient(
            baseURL: URL(string: "http://localhost:5002")!,
            authService: LocalDevAuthService(userName: "tester@kanbantasker.dev"),
            session: URLSession(configuration: configuration)
        )

        let status = try await client.getMicrosoftTodoStatus()
        XCTAssertEqual(status.accountName, "tester@example.com")
        let snapshot = try await client.refreshMicrosoftTodo()
        XCTAssertEqual(snapshot.tasks.first?.checklistCount, 2)
        let completed = try await client.setMicrosoftTodoCompleted(listId: "list/one", taskId: "task/one", isCompleted: true)
        XCTAssertTrue(completed.isCompleted)
        let options = MicrosoftTodoAddOptions(workspaceId: 5, boardId: 7, columnName: "Backlog", priority: "None", mapImportantToHigh: true, preserveDates: true)
        let imported = try await client.importMicrosoftTodoTask(listId: "list/one", taskId: "task/one", options: options)
        XCTAssertEqual(imported.id, 99)
        let result = try await client.importMicrosoftTodoTasks(
            MicrosoftTodoBulkImportRequest(tasks: [MicrosoftTodoTaskReference(listId: "list/one", taskId: "task/one")], options: options)
        )
        XCTAssertEqual(result.succeeded, 1)
    }

    func testMicrosoftTodoUnavailableStatusDecodes() async throws {
        URLProtocolMock.requestHandler = { request in
            XCTAssertEqual(request.url?.path, "/api/v1/microsoft-todo/status")
            let data = """
            {
              "isAvailable": false,
              "requiresMicrosoftSignIn": false,
              "isConnected": false,
              "accountName": "Microsoft To Do",
              "message": "Microsoft To Do connection is temporarily unavailable.",
              "code": "provider_unavailable"
            }
            """.data(using: .utf8)!
            return (HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!, data)
        }
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [URLProtocolMock.self]
        let client = KanbanAPIClient(
            baseURL: URL(string: "http://localhost:5002")!,
            authService: LocalDevAuthService(userName: "tester@kanbantasker.dev"),
            session: URLSession(configuration: configuration)
        )

        let status = try await client.getMicrosoftTodoStatus()

        XCTAssertFalse(status.isAvailable)
        XCTAssertFalse(status.isConnected == true)
        XCTAssertEqual(status.message, "Microsoft To Do connection is temporarily unavailable.")
        XCTAssertEqual(status.code, "provider_unavailable")
    }

    func testMicrosoftTodoConnectionRequiredStatusDecodesSeparatelyFromUnavailable() async throws {
        URLProtocolMock.requestHandler = { request in
            XCTAssertEqual(request.url?.path, "/api/v1/microsoft-todo/status")
            let data = """
            {
              "isAvailable": false,
              "requiresMicrosoftSignIn": true,
              "isConnected": false,
              "accountName": "Microsoft To Do",
              "message": "Connect Microsoft To Do to import tasks.",
              "code": "microsoft_todo_connection_required"
            }
            """.data(using: .utf8)!
            return (HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!, data)
        }
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [URLProtocolMock.self]
        let client = KanbanAPIClient(
            baseURL: URL(string: "http://localhost:5002")!,
            authService: LocalDevAuthService(userName: "tester@kanbantasker.dev"),
            session: URLSession(configuration: configuration)
        )

        let status = try await client.getMicrosoftTodoStatus()

        XCTAssertFalse(status.isAvailable)
        XCTAssertTrue(status.requiresMicrosoftSignIn)
        XCTAssertFalse(status.isConnected == true)
        XCTAssertEqual(status.code, "microsoft_todo_connection_required")
    }

    func testAuthUserAndIdentityRoutesDecode() async throws {
        var call = 0
        URLProtocolMock.requestHandler = { request in
            call += 1
            switch call {
            case 1:
                XCTAssertEqual(request.url?.path, "/api/v1/auth/me")
                let data = """
                {
                  "id": 1,
                  "displayName": "Alex",
                  "email": "alex@example.com",
                  "billingEmail": "billing@example.com",
                  "createdAt": "2026-06-01T12:00:00Z",
                  "lastSignedInAt": "2026-06-02T12:00:00Z",
                  "identities": [
                    {
                      "id": 1,
                      "provider": "microsoft",
                      "issuer": "https://login.microsoftonline.com/common",
                      "subject": "ms-subject",
                      "tenantId": "tenant-1",
                      "email": "alex@example.com",
                      "displayName": "Alex",
                      "emailVerified": true,
                      "createdAt": "2026-06-01T12:00:00Z",
                      "lastUsedAt": "2026-06-02T12:00:00Z"
                    }
                  ]
                }
                """.data(using: .utf8)!
                return (HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!, data)
            default:
                XCTAssertEqual(request.url?.path, "/api/v1/auth/identities")
                let data = """
                [
                  {
                    "id": 1,
                    "provider": "microsoft",
                    "issuer": "https://login.microsoftonline.com/common",
                    "subject": "ms-subject",
                    "tenantId": "tenant-1",
                    "email": "alex@example.com",
                    "displayName": "Alex",
                    "emailVerified": true,
                    "createdAt": "2026-06-01T12:00:00Z",
                    "lastUsedAt": "2026-06-02T12:00:00Z"
                  },
                  {
                    "id": 2,
                    "provider": "apple",
                    "issuer": "https://appleid.apple.com",
                    "subject": "apple-subject",
                    "tenantId": null,
                    "email": "relay@privaterelay.appleid.com",
                    "displayName": "Alex",
                    "emailVerified": true,
                    "createdAt": "2026-06-03T12:00:00Z",
                    "lastUsedAt": null
                  }
                ]
                """.data(using: .utf8)!
                return (HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!, data)
            }
        }
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [URLProtocolMock.self]
        let client = KanbanAPIClient(
            baseURL: URL(string: "http://localhost:5002")!,
            authService: LocalDevAuthService(userName: "tester@kanbantasker.dev"),
            session: URLSession(configuration: configuration)
        )

        let user = try await client.getAuthUser()
        XCTAssertEqual(user.preferredEmail, "alex@example.com")
        XCTAssertEqual(user.signInEmail, "alex@example.com")
        XCTAssertEqual(user.billingContactEmail, "billing@example.com")
        XCTAssertEqual(user.identities.first?.provider, "microsoft")
        let identities = try await client.getLinkedIdentities()
        XCTAssertEqual(identities.map(\.provider), ["microsoft", "apple"])
        XCTAssertTrue(identities[1].emailVerified)
    }

    func testAccountDeletionRoutesDecodeAndSendExpectedBody() async throws {
        var call = 0
        URLProtocolMock.requestHandler = { request in
            call += 1
            switch call {
            case 1:
                XCTAssertEqual(request.url?.path, "/api/v1/account/deletion")
                XCTAssertEqual(request.httpMethod, "GET")
                let data = """
                {
                  "canDelete": true,
                  "confirmationText": "DELETE",
                  "linkedIdentityCount": 2,
                  "connectedMicrosoftTodoCount": 1,
                  "workspaceCount": 3,
                  "soleMemberWorkspaceCount": 2,
                  "sharedWorkspaceCount": 1,
                  "boardCount": 4,
                  "taskCount": 42,
                  "listCount": 5,
                  "billingProvider": "apple",
                  "billingManagementMode": "app_store",
                  "billingSubscriptionStatus": "active",
                  "billingCanCancelSubscription": false,
                  "billingRequiresExternalSubscriptionManagement": true,
                  "externalSubscriptionManagementMessage": "Manage App Store subscriptions in Apple settings.",
                  "deletedData": ["Only-member workspaces", "Personal boards"],
                  "retainedData": ["Shared workspaces", "Billing audit records"]
                }
                """.data(using: .utf8)!
                return (HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!, data)
            default:
                XCTAssertEqual(request.url?.path, "/api/v1/account/deletion")
                XCTAssertEqual(request.httpMethod, "POST")
                let body = try XCTUnwrap(requestBody(request))
                let payload = try XCTUnwrap(JSONSerialization.jsonObject(with: body) as? [String: Any])
                XCTAssertEqual(payload["confirmation"] as? String, "DELETE")
                XCTAssertEqual(payload["appleAuthorizationCode"] as? String, "apple-code")
                XCTAssertEqual(payload["appleAuthorizationCodeClient"] as? String, "ios")
                XCTAssertEqual(payload["saveLocalFirst"] as? Bool, false)
                let data = """
                {
                  "deleted": true,
                  "message": "Account deleted.",
                  "billing": {
                    "productCode": "kanban_tasker",
                    "accountId": "acct_1",
                    "deleted": true,
                    "contactAnonymized": true,
                    "canceledSubscriptions": [
                      {
                        "provider": "apple",
                        "providerSubscriptionId": "sub_1",
                        "status": "canceled"
                      }
                    ],
                    "warnings": ["App Store subscription must be managed through Apple."],
                    "warningCodes": ["apple_subscription_external_management_required"]
                  },
                  "warnings": ["App Store subscription must be managed through Apple."]
                }
                """.data(using: .utf8)!
                return (HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!, data)
            }
        }
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [URLProtocolMock.self]
        let client = KanbanAPIClient(
            baseURL: URL(string: "http://localhost:5002")!,
            authService: LocalDevAuthService(userName: "tester@kanbantasker.dev"),
            session: URLSession(configuration: configuration)
        )

        let summary = try await client.getAccountDeletionSummary()
        XCTAssertTrue(summary.canDelete)
        XCTAssertEqual(summary.confirmationText, "DELETE")
        XCTAssertEqual(summary.connectedMicrosoftTodoCount, 1)
        XCTAssertEqual(summary.billingProvider, "apple")
        XCTAssertEqual(summary.deletedData.first, "Only-member workspaces")

        let result = try await client.deleteAccount(
            AccountDeletionRequest(
                confirmation: "DELETE",
                appleAuthorizationCode: "apple-code",
                saveLocalFirst: false
            )
        )
        XCTAssertTrue(result.deleted)
        XCTAssertEqual(result.billing?.canceledSubscriptions.first?.provider, "apple")
        XCTAssertEqual(result.warnings.first, "App Store subscription must be managed through Apple.")
        XCTAssertEqual(result.billing?.warningCodes?.first, "apple_subscription_external_management_required")
    }

    func testAccountDeletionInvalidConfirmationProblemIsDecoded() async throws {
        URLProtocolMock.requestHandler = { request in
            XCTAssertEqual(request.url?.path, "/api/v1/account/deletion")
            XCTAssertEqual(request.httpMethod, "POST")
            let body = try XCTUnwrap(requestBody(request))
            let payload = try XCTUnwrap(JSONSerialization.jsonObject(with: body) as? [String: Any])
            XCTAssertEqual(payload["confirmation"] as? String, "delete")
            XCTAssertNil(payload["appleAuthorizationCode"])
            XCTAssertNil(payload["appleAuthorizationCodeClient"])
            XCTAssertEqual(payload["saveLocalFirst"] as? Bool, false)
            let data = """
            {
              "type": "https://kanbantasker.app/problems/account_deletion_confirmation_invalid",
              "title": "Invalid confirmation",
              "detail": "Type DELETE to confirm deletion.",
              "status": 400,
              "code": "account_deletion_confirmation_invalid"
            }
            """.data(using: .utf8)!
            return (HTTPURLResponse(url: request.url!, statusCode: 400, httpVersion: nil, headerFields: ["Content-Type": "application/problem+json"])!, data)
        }
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [URLProtocolMock.self]
        let client = KanbanAPIClient(
            baseURL: URL(string: "http://localhost:5002")!,
            authService: LocalDevAuthService(userName: "tester@kanbantasker.dev"),
            session: URLSession(configuration: configuration)
        )

        do {
            _ = try await client.deleteAccount(
                AccountDeletionRequest(confirmation: "delete", appleAuthorizationCode: nil, saveLocalFirst: false)
            )
            XCTFail("Expected invalid confirmation problem.")
        } catch let error as APIError {
            XCTAssertEqual(error.statusCode, 400)
            XCTAssertEqual(error.problemCode, "account_deletion_confirmation_invalid")
            XCTAssertEqual(error.displayMessage, "Type DELETE to confirm deletion.")
        }
    }

    func testMicrosoftTodoConnectionRoutesUseExpectedPathsAndBodies() async throws {
        var call = 0
        URLProtocolMock.requestHandler = { request in
            call += 1
            switch call {
            case 1:
                XCTAssertEqual(request.url?.path, "/api/v1/microsoft-todo/connect")
                XCTAssertEqual(request.httpMethod, "POST")
                let body = try XCTUnwrap(requestBody(request))
                let payload = try XCTUnwrap(JSONSerialization.jsonObject(with: body) as? [String: Any])
                XCTAssertEqual(payload["returnUrl"] as? String, "kanbantasker://microsoft-todo/connect")
                XCTAssertEqual(payload["clientKind"] as? String, "ios")
                let data = #"{"authorizeUrl":"https://login.microsoftonline.com/common/oauth2/v2.0/authorize?state=abc"}"#.data(using: .utf8)!
                return (HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!, data)
            default:
                XCTAssertEqual(request.url?.path, "/api/v1/microsoft-todo/connection")
                XCTAssertEqual(request.httpMethod, "DELETE")
                let data = #"{"isAvailable":true,"isConnected":false,"requiresMicrosoftSignIn":false,"accountName":"","message":"Disconnected"}"#.data(using: .utf8)!
                return (HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!, data)
            }
        }
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [URLProtocolMock.self]
        let client = KanbanAPIClient(
            baseURL: URL(string: "http://localhost:5002")!,
            authService: LocalDevAuthService(userName: "tester@kanbantasker.dev"),
            session: URLSession(configuration: configuration)
        )

        let authorize = try await client.startMicrosoftTodoConnect(returnURL: URL(string: "kanbantasker://microsoft-todo/connect")!)
        XCTAssertEqual(URL(string: authorize.authorizeUrl)?.host, "login.microsoftonline.com")
        _ = try await client.disconnectMicrosoftTodo()
    }

    func testMicrosoftTodoConnectionProblemIsDetected() async throws {
        URLProtocolMock.requestHandler = { request in
            let data = """
            {
              "type": "https://kanbantasker.local/problems/microsoft-todo-auth",
              "title": "Microsoft To Do needs permission",
              "status": 409,
              "detail": "Connect Microsoft To Do to import tasks.",
              "code": "microsoft_todo_connection_required",
              "traceId": "trace-1"
            }
            """.data(using: .utf8)!
            return (HTTPURLResponse(url: request.url!, statusCode: 409, httpVersion: nil, headerFields: nil)!, data)
        }
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [URLProtocolMock.self]
        let client = KanbanAPIClient(
            baseURL: URL(string: "http://localhost:5002")!,
            authService: LocalDevAuthService(userName: "tester@kanbantasker.dev"),
            session: URLSession(configuration: configuration)
        )

        do {
            _ = try await client.refreshMicrosoftTodo()
            XCTFail("Expected consent error.")
        } catch let error as APIError {
            XCTAssertTrue(error.requiresMicrosoftTodoConsent)
            XCTAssertEqual(error.problemCode, "microsoft_todo_connection_required")
            XCTAssertEqual(error.traceId, "trace-1")
        }
    }

    func testLegacyMicrosoftTodoConsentProblemIsStillDetected() async throws {
        URLProtocolMock.requestHandler = { request in
            let data = """
            {
              "title": "Microsoft To Do needs permission",
              "status": 409,
              "detail": "Connect Microsoft To Do to import tasks.",
              "code": "microsoft_todo_consent_required"
            }
            """.data(using: .utf8)!
            return (HTTPURLResponse(url: request.url!, statusCode: 409, httpVersion: nil, headerFields: nil)!, data)
        }
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [URLProtocolMock.self]
        let client = KanbanAPIClient(
            baseURL: URL(string: "http://localhost:5002")!,
            authService: LocalDevAuthService(userName: "tester@kanbantasker.dev"),
            session: URLSession(configuration: configuration)
        )

        do {
            _ = try await client.refreshMicrosoftTodo()
            XCTFail("Expected consent error.")
        } catch let error as APIError {
            XCTAssertTrue(error.requiresMicrosoftTodoConsent)
            XCTAssertEqual(error.problemCode, "microsoft_todo_consent_required")
        }
    }

    func testExpiredAccessTokenRefreshesAndRetriesOnce() async throws {
        var call = 0
        let auth = RefreshingAuthService()
        URLProtocolMock.requestHandler = { request in
            call += 1
            if call == 1 {
                XCTAssertEqual(request.value(forHTTPHeaderField: "Authorization"), "Bearer expired-token")
                let data = #"{"title":"Unauthorized","status":401}"#.data(using: .utf8)!
                return (HTTPURLResponse(url: request.url!, statusCode: 401, httpVersion: nil, headerFields: nil)!, data)
            }
            XCTAssertEqual(request.value(forHTTPHeaderField: "Authorization"), "Bearer refreshed-token")
            let data = #"{"items":[],"nextCursor":null,"collectionVersion":"fixture"}"#.data(using: .utf8)!
            return (HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!, data)
        }
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [URLProtocolMock.self]
        let client = KanbanAPIClient(
            baseURL: URL(string: "http://localhost:5002")!,
            authService: auth,
            session: URLSession(configuration: configuration)
        )

        _ = try await client.getBoards(workspaceId: 5)

        XCTAssertEqual(call, 2)
        XCTAssertEqual(auth.refreshCount, 1)
    }

    func testSecondUnauthorizedAfterRecoveryReturnsTemporaryAccessError() async {
        var call = 0
        let auth = RefreshingAuthService()
        URLProtocolMock.requestHandler = { request in
            call += 1
            let data = #"{"title":"Unauthorized","status":401}"#.data(using: .utf8)!
            return (HTTPURLResponse(url: request.url!, statusCode: 401, httpVersion: nil, headerFields: nil)!, data)
        }
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [URLProtocolMock.self]
        let client = KanbanAPIClient(
            baseURL: URL(string: "http://localhost:5002")!,
            authService: auth,
            session: URLSession(configuration: configuration)
        )

        do {
            _ = try await client.getBoards(workspaceId: 5)
            XCTFail("Expected temporary authenticated request failure.")
        } catch let error as AuthError {
            guard case .authenticatedRequestUnavailable = error else {
                return XCTFail("Unexpected auth error: \(error)")
            }
        } catch {
            XCTFail("Unexpected error: \(error)")
        }

        XCTAssertEqual(call, 2)
        XCTAssertEqual(auth.refreshCount, 1)
    }

    func testRefreshSessionRejectionDoesNotRetryResourceRequest() async {
        var call = 0
        let auth = RefreshingAuthService(recoveryError: AuthError.sessionUnavailable)
        URLProtocolMock.requestHandler = { request in
            call += 1
            let data = #"{"title":"Unauthorized","status":401}"#.data(using: .utf8)!
            return (HTTPURLResponse(url: request.url!, statusCode: 401, httpVersion: nil, headerFields: nil)!, data)
        }
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [URLProtocolMock.self]
        let client = KanbanAPIClient(
            baseURL: URL(string: "http://localhost:5002")!,
            authService: auth,
            session: URLSession(configuration: configuration)
        )

        do {
            _ = try await client.getBoards(workspaceId: 5)
            XCTFail("Expected expired session.")
        } catch let error as AuthError {
            guard case .sessionUnavailable = error else {
                return XCTFail("Unexpected auth error: \(error)")
            }
        } catch {
            XCTFail("Unexpected error: \(error)")
        }

        XCTAssertEqual(call, 1)
        XCTAssertEqual(auth.refreshCount, 1)
    }

    func testAuthenticationRecoveryServerFailureUsesAuthenticationRecoveryPath() async {
        var call = 0
        let auth = RefreshingAuthService(
            recoveryError: APIError.requestFailed(
                500,
                "Identity provider refresh failed.",
                rawBody: #"{"error":"refreshToken exchange failed"}"#,
                path: "api/v1/auth/session/refresh"
            )
        )
        URLProtocolMock.requestHandler = { request in
            call += 1
            let data = #"{"title":"Unauthorized","status":401}"#.data(using: .utf8)!
            return (HTTPURLResponse(url: request.url!, statusCode: 401, httpVersion: nil, headerFields: nil)!, data)
        }
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [URLProtocolMock.self]
        let client = KanbanAPIClient(
            baseURL: URL(string: "http://localhost:5002")!,
            authService: auth,
            session: URLSession(configuration: configuration)
        )

        do {
            _ = try await client.getBillingOverview(refresh: true)
            XCTFail("Expected temporary authenticated request failure.")
        } catch let error as AuthError {
            guard case .authenticatedRequestUnavailable = error else {
                return XCTFail("Unexpected auth error: \(error)")
            }
        } catch {
            XCTFail("Unexpected error: \(error)")
        }

        XCTAssertEqual(call, 1)
        XCTAssertEqual(auth.refreshCount, 1)
    }

    func testAuthenticationRecoveryTimeoutRemainsAvailabilityError() async {
        var call = 0
        let auth = RefreshingAuthService(recoveryError: URLError(.timedOut))
        URLProtocolMock.requestHandler = { request in
            call += 1
            return (HTTPURLResponse(url: request.url!, statusCode: 401, httpVersion: nil,
                headerFields: nil)!, Data(#"{"title":"Unauthorized"}"#.utf8))
        }
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [URLProtocolMock.self]
        let client = KanbanAPIClient(baseURL: URL(string: "https://example.test")!,
            authService: auth, session: URLSession(configuration: configuration))
        do {
            _ = try await client.getBoards(workspaceId: 5)
            XCTFail("Expected unavailable renewal")
        } catch let error as URLError {
            XCTAssertEqual(error.code, .timedOut)
            XCTAssertEqual(APIError.userFacingMessage(for: error), APIError.backendUnavailableMessage)
        } catch { XCTFail("Unexpected error: \(error)") }
        XCTAssertEqual(call, 1)
        XCTAssertEqual(auth.refreshCount, 1)
    }

    func testGatewayAvailabilityCopyDoesNotMaskLocalReconciliationErrors() {
        let local = APIError.requestFailed(502, "The page did not advance. Refresh again.")
        XCTAssertEqual(APIError.userFacingMessage(for: local), "The page did not advance. Refresh again.")
        let gateway = APIError.requestFailed(502, "Session expired", traceId: "fixture-trace",
            rawBody: #"{"status":401,"detail":"Session expired"}"#, path: "api/v1/agenda/summary")
        XCTAssertEqual(APIError.userFacingMessage(for: gateway), APIError.backendUnavailableMessage)
        XCTAssertEqual(gateway.statusCode, 502)
        XCTAssertEqual(gateway.traceId, "fixture-trace")
        let misleadingCode = APIError.requestFailed(502, "Sign in again",
            rawBody: #"{"status":401,"code":"account_link_required"}"#, path: "api/v1/agenda/summary")
        XCTAssertEqual(APIError.userFacingMessage(for: misleadingCode), APIError.backendUnavailableMessage)
    }

    func testEnvironmentAccessIssueRequiresExact403AndTopLevelStructuredCode() {
        let error = APIError.requestFailed(
            403,
            "Private environment policy detail.",
            traceId: "environment-trace-1",
            rawBody: """
            {
              "title": "Environment access denied",
              "detail": "Private environment policy detail.",
              "status": 403,
              "code": "environment_access_denied",
              "traceId": "environment-trace-1"
            }
            """,
            path: "api/v1/workspaces"
        )

        XCTAssertEqual(
            error.environmentAccessIssue,
            EnvironmentAccessIssue(
                statusCode: 403,
                code: "environment_access_denied",
                traceId: "environment-trace-1"
            )
        )
        XCTAssertEqual(
            APIError.userFacingMessage(for: error),
            "This environment is restricted to approved testers."
        )
        XCTAssertNil(error.billingAvailabilityIssue)
        XCTAssertNil(error.workspaceAccessDenial)
    }

    func testUnauthorizedReviewPurchaseUsesFixedCustomerSafeCopy() {
        let error = APIError.requestFailed(
            403,
            "Internal test-account policy detail.",
            traceId: "review-purchase-trace",
            rawBody: """
            {
              "title": "Purchase unavailable",
              "detail": "Internal test-account policy detail.",
              "status": 403,
              "code": "test_purchase_not_authorized",
              "traceId": "review-purchase-trace"
            }
            """,
            path: "api/v1/billing/apple/transactions/verify"
        )

        let message = APIError.userFacingMessage(for: error)

        XCTAssertEqual(
            message,
            "This test purchase is not enabled for this review account. Use the supplied review account or contact support."
        )
        XCTAssertFalse(message.localizedCaseInsensitiveContains("internal"))
        XCTAssertNil(error.billingAvailabilityIssue)
        XCTAssertNil(error.environmentAccessIssue)
    }

    func testTaskActivityPageUsesCanonicalSeekParametersWithoutDrainingItsContinuation() async throws {
        let paths = LockedStringArray()
        URLProtocolMock.requestHandler = { @Sendable request in
            paths.append(request.url!.path)
            XCTAssertEqual(request.url?.path, "/api/v1/workspaces/5/tasks/12/activity")
            let parameters = URLComponents(url: request.url!, resolvingAgainstBaseURL: false)?.queryItems ?? []
            XCTAssertEqual(parameters.first { $0.name == "pageSize" }?.value, "50")
            XCTAssertEqual(parameters.first { $0.name == "beforeActivityId" }?.value, "123")
            XCTAssertNil(parameters.first { $0.name == "anchorActivityId" })
            let data = #"{"items":[],"nextCursor":"opaque","collectionVersion":"v1","totalCount":300,"isAnchoredWindow":true}"#.data(using: .utf8)!
            return (HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!, data)
        }
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [URLProtocolMock.self]
        let client = KanbanAPIClient(baseURL: URL(string: "http://localhost:5002")!,
            authService: LocalDevAuthService(userName: "tester@kanbantasker.dev"), session: URLSession(configuration: configuration))
        let page = try await client.getTaskActivityPage(taskId: 12, page: BoardPageRequest(beforeID: 123), workspaceId: 5)
        XCTAssertEqual(page.nextCursor, "opaque")
        XCTAssertEqual(paths.snapshot, ["/api/v1/workspaces/5/tasks/12/activity"])
    }

    func testGoogleAccountLinkRequiredUsesExplicitLinkingGuidance() {
        let error = APIError.requestFailed(
            409,
            "Provider detail must not leak.",
            traceId: nil,
            rawBody: """
            {
              "status": 409,
              "code": "account_link_required"
            }
            """,
            path: "api/v1/auth/google/exchange"
        )

        XCTAssertTrue(error.isAccountLinkRequired)
        XCTAssertEqual(
            APIError.userFacingMessage(for: error),
            "An account already uses this email. Sign in with Microsoft or Apple, then link Google in Account settings."
        )
    }

    func testGoogleIdentityLinkConflictUsesTransferGuidance() {
        let error = APIError.requestFailed(
            409,
            "Provider detail must not leak.",
            traceId: nil,
            rawBody: """
            {
              "status": 409,
              "code": "identity_link_conflict"
            }
            """,
            path: "api/v1/auth/identities/google/link"
        )

        XCTAssertTrue(error.isIdentityLinkConflict)
        XCTAssertEqual(
            APIError.userFacingMessage(for: error),
            "That sign-in method is already linked to another Kanban account. Sign in with that account, or unlink it there before linking it here."
        )
    }

    func testEnvironmentAccessIssueAcceptsStructuredCodeFromExtensions() {
        let error = APIError.requestFailed(
            403,
            "Private environment policy detail.",
            traceId: "environment-trace-2",
            rawBody: """
            {
              "title": "Environment access denied",
              "status": 403,
              "extensions": {
                "code": "environment_access_denied",
                "traceId": "environment-trace-2"
              }
            }
            """,
            path: "api/v1/auth/session/refresh"
        )

        XCTAssertEqual(
            error.environmentAccessIssue,
            EnvironmentAccessIssue(
                statusCode: 403,
                code: "environment_access_denied",
                traceId: "environment-trace-2"
            )
        )
    }

    func testEnvironmentAccessIssueRejectsWrongStatusWrongCodeAndDetailLookalikes() {
        let wrongStatus = APIError.requestFailed(
            401,
            "Environment access denied.",
            rawBody: #"{"code":"environment_access_denied"}"#,
            path: "api/v1/auth/session/refresh"
        )
        let wrongCode = APIError.requestFailed(
            403,
            "Environment access denied.",
            rawBody: #"{"code":"account_disabled"}"#,
            path: "api/v1/auth/session/refresh"
        )
        let detailLookalike = APIError.requestFailed(
            403,
            "This environment is restricted to approved testers. environment_access_denied",
            rawBody: #"{"detail":"environment_access_denied"}"#,
            path: "api/v1/auth/session/refresh"
        )
        let malformedBody = APIError.requestFailed(
            403,
            "environment_access_denied",
            rawBody: "not-json",
            path: "api/v1/auth/session/refresh"
        )

        XCTAssertNil(wrongStatus.environmentAccessIssue)
        XCTAssertNil(wrongCode.environmentAccessIssue)
        XCTAssertNil(detailLookalike.environmentAccessIssue)
        XCTAssertNil(malformedBody.environmentAccessIssue)
    }

    func testRestrictedEnvironmentDiagnosticMetadataContainsOnlyBoundedSafeFields() throws {
        let privateDetail = "Approved identity tester@example.com is missing from the Development allowlist."
        let problem = try JSONDecoder().decode(
            APIProblemDetails.self,
            from: """
            {
              "title": "Environment access denied",
              "detail": "\(privateDetail)",
              "status": 403,
              "code": "environment_access_denied",
              "traceId": "environment-trace-5"
            }
            """.data(using: .utf8)!
        )

        let metadata = try XCTUnwrap(
            APIRestrictedEnvironmentDiagnosticMetadata.resolve(
                host: "development.kanbantasker.example",
                statusCode: 403,
                problem: problem
            )
        )

        XCTAssertEqual(metadata.host, "development.kanbantasker.example")
        XCTAssertEqual(metadata.statusCode, 403)
        XCTAssertEqual(metadata.code, "environment_access_denied")
        XCTAssertEqual(metadata.traceId, "environment-trace-5")
        XCTAssertEqual(
            metadata.debugLogMessage,
            "[APIDiagnostics] request failed host=development.kanbantasker.example status=403 code=environment_access_denied trace=environment-trace-5"
        )
        XCTAssertFalse(metadata.debugLogMessage.contains(privateDetail))
        XCTAssertFalse(metadata.debugLogMessage.contains("tester@example.com"))
        XCTAssertFalse(metadata.debugLogMessage.contains("allowlist"))
        XCTAssertFalse(metadata.debugLogMessage.contains("api/v1"))
    }

    func testRestrictedEnvironmentDiagnosticMetadataAcceptsExtensionsAndBoundsLogComponents() throws {
        let problem = try JSONDecoder().decode(
            APIProblemDetails.self,
            from: """
            {
              "detail": "Private environment policy detail.",
              "status": 403,
              "extensions": {
                "code": "environment_access_denied",
                "traceId": "trace\\n\(String(repeating: "x", count: 200))"
              }
            }
            """.data(using: .utf8)!
        )
        let longHost = "\(String(repeating: "h", count: 300))\nlog-injection"

        let metadata = try XCTUnwrap(
            APIRestrictedEnvironmentDiagnosticMetadata.resolve(
                host: longHost,
                statusCode: 403,
                problem: problem
            )
        )

        XCTAssertEqual(metadata.host.count, 255)
        XCTAssertEqual(metadata.traceId?.count, 128)
        XCTAssertFalse(metadata.host.contains("\n"))
        XCTAssertFalse(metadata.traceId?.contains("\n") ?? true)
        XCTAssertFalse(metadata.debugLogMessage.contains("\n"))
        XCTAssertFalse(metadata.debugLogMessage.contains("Private environment policy detail"))
    }

    func testRestrictedEnvironmentDiagnosticMetadataRejectsUnstructuredLookalikes() throws {
        let detailLookalike = try JSONDecoder().decode(
            APIProblemDetails.self,
            from: #"{"detail":"environment_access_denied","status":403}"#.data(using: .utf8)!
        )
        let wrongCode = try JSONDecoder().decode(
            APIProblemDetails.self,
            from: #"{"code":"account_disabled","status":403}"#.data(using: .utf8)!
        )
        let correctCode = try JSONDecoder().decode(
            APIProblemDetails.self,
            from: #"{"code":"environment_access_denied","status":403}"#.data(using: .utf8)!
        )

        XCTAssertNil(APIRestrictedEnvironmentDiagnosticMetadata.resolve(
            host: "localhost",
            statusCode: 403,
            problem: detailLookalike
        ))
        XCTAssertNil(APIRestrictedEnvironmentDiagnosticMetadata.resolve(
            host: "localhost",
            statusCode: 403,
            problem: wrongCode
        ))
        XCTAssertNil(APIRestrictedEnvironmentDiagnosticMetadata.resolve(
            host: "localhost",
            statusCode: 401,
            problem: correctCode
        ))
    }

    func testEnvironmentAccessDenialInvalidatesSessionAndStopsLaterRequestsLocally() async {
        var requestCount = 0
        let auth = TerminalTrackingAuthService()
        URLProtocolMock.requestHandler = { request in
            requestCount += 1
            let data = """
            {
              "title": "Environment access denied",
              "detail": "Internal allowlist diagnostics that must not reach the UI.",
              "status": 403,
              "code": "environment_access_denied",
              "traceId": "environment-trace-3"
            }
            """.data(using: .utf8)!
            return (
                HTTPURLResponse(
                    url: request.url!,
                    statusCode: 403,
                    httpVersion: nil,
                    headerFields: ["Content-Type": "application/problem+json"]
                )!,
                data
            )
        }
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [URLProtocolMock.self]
        let client = KanbanAPIClient(
            baseURL: URL(string: "http://localhost:5002")!,
            authService: auth,
            session: URLSession(configuration: configuration)
        )

        for _ in 0..<2 {
            do {
                _ = try await client.getBoards(workspaceId: 5)
                XCTFail("Expected restricted-environment authentication failure.")
            } catch let error as AuthError {
                guard case .environmentAccessDenied(let issue) = error else {
                    return XCTFail("Unexpected auth error: \(error)")
                }
                XCTAssertEqual(issue.statusCode, 403)
                XCTAssertEqual(issue.code, "environment_access_denied")
                XCTAssertEqual(issue.traceId, "environment-trace-3")
                XCTAssertEqual(issue.message, "This environment is restricted to approved testers.")
            } catch {
                XCTFail("Unexpected error: \(error)")
            }
        }

        XCTAssertFalse(auth.isAuthenticated)
        XCTAssertEqual(requestCount, 1)
        XCTAssertEqual(
            auth.terminalRecoveries,
            [
                .environmentRestricted(EnvironmentAccessIssue(
                    statusCode: 403,
                    code: "environment_access_denied",
                    traceId: "environment-trace-3"
                ))
            ]
        )
    }

    func testEnvironmentAccessDenialFromAuthenticationRecoveryKeepsItsType() async {
        var requestCount = 0
        let issue = EnvironmentAccessIssue(
            statusCode: 403,
            code: "environment_access_denied",
            traceId: "environment-trace-4"
        )
        let auth = RefreshingAuthService(recoveryError: AuthError.environmentAccessDenied(issue))
        URLProtocolMock.requestHandler = { request in
            requestCount += 1
            let data = #"{"title":"Unauthorized","status":401}"#.data(using: .utf8)!
            return (
                HTTPURLResponse(url: request.url!, statusCode: 401, httpVersion: nil, headerFields: nil)!,
                data
            )
        }
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [URLProtocolMock.self]
        let client = KanbanAPIClient(
            baseURL: URL(string: "http://localhost:5002")!,
            authService: auth,
            session: URLSession(configuration: configuration)
        )

        do {
            _ = try await client.getBillingOverview(refresh: true)
            XCTFail("Expected restricted-environment authentication failure.")
        } catch let error as AuthError {
            guard case .environmentAccessDenied(let receivedIssue) = error else {
                return XCTFail("Unexpected auth error: \(error)")
            }
            XCTAssertEqual(receivedIssue, issue)
        } catch {
            XCTFail("Unexpected error: \(error)")
        }

        XCTAssertEqual(requestCount, 1)
        XCTAssertEqual(auth.refreshCount, 1)
    }

    func testBearerHeadersAreSentToBillingBackend() async throws {
        URLProtocolMock.requestHandler = { request in
            XCTAssertEqual(request.url?.path, "/api/v1/billing/status")
            XCTAssertEqual(request.value(forHTTPHeaderField: "Authorization"), "Bearer token-123")
            let data = """
            {
              "productCode": "kanban_tasker",
              "accountId": "42",
              "planCode": "personal_monthly",
              "subscriptionStatus": "active",
              "currentPeriodEnd": "2026-06-13T21:50:00Z",
              "cancelAtPeriodEnd": false,
              "provider": "apple",
              "pendingPlanCode": "personal_monthly",
              "pendingProductId": "com.johnsontech.kanbantasker.personal.monthly",
              "pendingEffectiveDate": "2026-06-13T21:50:00Z",
              "managementMode": "app_store",
              "managementMessage": "This subscription is managed by the App Store."
            }
            """.data(using: .utf8)!
            return (HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!, data)
        }
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [URLProtocolMock.self]
        let client = KanbanAPIClient(
            baseURL: URL(string: "http://localhost:5002")!,
            authService: StaticAuthService(headers: ["Authorization": "Bearer token-123"]),
            session: URLSession(configuration: configuration)
        )

        let status = try await client.getBillingStatus()

        XCTAssertEqual(status.planCode, "personal_monthly")
        XCTAssertEqual(status.provider, "apple")
        XCTAssertEqual(status.pendingPlanCode, "personal_monthly")
        XCTAssertEqual(status.pendingProductId, "com.johnsontech.kanbantasker.personal.monthly")
        XCTAssertNotNil(status.pendingEffectiveDate)
        XCTAssertEqual(status.managementMode, "app_store")
        XCTAssertEqual(status.managementMessage, "This subscription is managed by the App Store.")
        XCTAssertTrue(status.isActive)
    }

    func testBillingStatusRefreshUsesRefreshQuery() async throws {
        URLProtocolMock.requestHandler = { request in
            XCTAssertEqual(request.url?.path, "/api/v1/billing/status")
            XCTAssertEqual(request.url?.query, "refresh=true")
            let data = """
            {
              "productCode": "kanban_tasker",
              "accountId": "42",
              "subscriptionStatus": "active",
              "cancelAtPeriodEnd": false,
              "provider": "stripe",
              "managementMode": "portal",
              "managementMessage": "Use the billing portal to manage this subscription."
            }
            """.data(using: .utf8)!
            return (HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!, data)
        }
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [URLProtocolMock.self]
        let client = KanbanAPIClient(
            baseURL: URL(string: "http://localhost:5002")!,
            authService: StaticAuthService(headers: ["Authorization": "Bearer token-123"]),
            session: URLSession(configuration: configuration)
        )

        let status = try await client.getBillingStatus(refresh: true)

        XCTAssertEqual(status.managementMode, "portal")
        XCTAssertEqual(status.managementMessage, "Use the billing portal to manage this subscription.")
    }

    func testBillingEntitlementsRefreshUsesRefreshQuery() async throws {
        URLProtocolMock.requestHandler = { request in
            XCTAssertEqual(request.url?.path, "/api/v1/billing/entitlements")
            XCTAssertEqual(request.url?.query, "refresh=true")
            let data = """
            {
              "productCode": "kanban_tasker",
              "accountId": "42",
              "subscriptionStatus": "active",
              "features": {
                "workspace_access": true
              }
            }
            """.data(using: .utf8)!
            return (HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!, data)
        }
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [URLProtocolMock.self]
        let client = KanbanAPIClient(
            baseURL: URL(string: "http://localhost:5002")!,
            authService: StaticAuthService(headers: ["Authorization": "Bearer token-123"]),
            session: URLSession(configuration: configuration)
        )

        let entitlements = try await client.getBillingEntitlements(refresh: true)

        XCTAssertTrue(entitlements.bool("workspace_access"))
    }

    func testBillingOverviewRefreshUsesRefreshQueryAndDecodesStorage() async throws {
        URLProtocolMock.requestHandler = { request in
            XCTAssertEqual(request.url?.path, "/api/v1/billing/overview")
            XCTAssertEqual(request.url?.query, "refresh=true")
            let data = """
            {
              "plans": [
                {
                  "planCode": "free_cloud",
                  "displayName": "Free Cloud",
                  "description": "Included",
                  "billingInterval": "none",
                  "features": {
                    "max_workspaces": 1,
                    "attachments.enabled": false
                  },
                  "checkoutAvailable": false,
                  "checkoutUnavailableReason": "included"
                },
                {
                  "planCode": "personal_monthly",
                  "displayName": "Personal",
                  "description": "Monthly Personal plan",
                  "billingInterval": "month",
                  "currency": "USD",
                  "unitAmount": 299,
                  "features": {
                    "attachments.enabled": true,
                    "attachments.storage_bytes": 5368709120,
                    "ai_assistant": true,
                    "integrations.microsoft_todo": true,
                    "usage.ai_credits.monthly": 250
                  },
                  "checkoutAvailable": true
                }
              ],
              "status": {
                "productCode": "kanban_tasker",
                "accountId": "42",
                "planCode": "personal_monthly",
                "subscriptionStatus": "active",
                "cancelAtPeriodEnd": false,
                "provider": "apple"
              },
              "entitlements": {
                "productCode": "kanban_tasker",
                "accountId": "42",
                "planCode": "personal_monthly",
                "subscriptionStatus": "active",
                "features": {
                  "attachments.enabled": true,
                  "attachments.storage_bytes": 5368709120,
                  "ai_assistant": true,
                  "integrations.microsoft_todo": true,
                  "usage.ai_credits.monthly": 250
                }
              },
              "usageSummary": {
                "meterCode": "ai_credits",
                "remaining": 200,
                "reserved": 0,
                "used": 50,
                "included": 250
              },
              "aiCredits": {
                "aiEnabled": true,
                "monthlyIncludedAmount": 250,
                "monthlyIncludedRemaining": 240,
                "currentPeriodIncludedGranted": 250,
                "rolledOverIncludedRemaining": 100,
                "totalIncludedRemaining": 340,
                "nextIncludedGrantAt": "2026-07-01T00:00:00Z",
                "rolloverEnabled": true,
                "purchasedRemaining": 125,
                "bonusRemaining": 25,
                "otherRemaining": 5,
                "used": 50,
                "reserved": 10,
                "totalRemaining": 370,
                "refreshesAt": "2026-07-01T00:00:00Z"
              },
              "storageUsage": {
                "usedBytes": 1048576,
                "reservedBytes": 524288,
                "limitBytes": 5368709120,
                "availableBytes": 5367136256,
                "attachmentsEnabled": true,
                "percentUsed": 0.03
              }
            }
            """.data(using: .utf8)!
            return (HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!, data)
        }
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [URLProtocolMock.self]
        let client = KanbanAPIClient(
            baseURL: URL(string: "http://localhost:5002")!,
            authService: StaticAuthService(headers: ["Authorization": "Bearer token-123"]),
            session: URLSession(configuration: configuration)
        )

        let overview = try await client.getBillingOverview(refresh: true)

        XCTAssertEqual(overview.plans.count, 2)
        XCTAssertEqual(overview.plans.first?.checkoutAvailable, false)
        XCTAssertEqual(overview.plans.first?.checkoutUnavailableReason, "included")
        XCTAssertTrue(overview.entitlements?.canUseAttachments == true)
        XCTAssertEqual(overview.entitlements?.attachmentStorageLimitBytes, 5_368_709_120)
        XCTAssertEqual(overview.entitlements?.monthlyAICredits, 250)
        XCTAssertEqual(overview.storageUsage?.limitBytes, 5_368_709_120)
        XCTAssertEqual(overview.storageUsage?.usedBytes, 1_048_576)
        XCTAssertEqual(overview.aiCredits?.aiEnabled, true)
        XCTAssertEqual(overview.aiCredits?.monthlyIncludedAmount, 250)
        XCTAssertEqual(overview.aiCredits?.monthlyIncludedRemaining, 240)
        XCTAssertEqual(overview.aiCredits?.currentPeriodIncludedGranted, 250)
        XCTAssertEqual(overview.aiCredits?.rolledOverIncludedRemaining, 100)
        XCTAssertEqual(overview.aiCredits?.totalIncludedRemaining, 340)
        XCTAssertEqual(overview.aiCredits?.rolloverEnabled, true)
        XCTAssertEqual(overview.aiCredits?.purchasedRemaining, 125)
        XCTAssertEqual(overview.aiCredits?.bonusRemaining, 25)
        XCTAssertEqual(overview.aiCredits?.otherRemaining, 5)
        XCTAssertEqual(overview.aiCredits?.used, 50)
        XCTAssertEqual(overview.aiCredits?.reserved, 10)
        XCTAssertEqual(overview.aiCredits?.totalRemaining, 370)
        XCTAssertNotNil(overview.aiCredits?.refreshesAt)
    }

    func testBillingStorageUsageUsesExpectedPath() async throws {
        URLProtocolMock.requestHandler = { request in
            XCTAssertEqual(request.url?.path, "/api/v1/billing/storage-usage")
            let data = """
            {
              "usedBytes": "1048576",
              "reservedBytes": "0",
              "limitBytes": "5368709120",
              "availableBytes": "5367660544",
              "attachmentsEnabled": true,
              "percentUsed": 0.02
            }
            """.data(using: .utf8)!
            return (HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!, data)
        }
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [URLProtocolMock.self]
        let client = KanbanAPIClient(
            baseURL: URL(string: "http://localhost:5002")!,
            authService: StaticAuthService(headers: ["Authorization": "Bearer token-123"]),
            session: URLSession(configuration: configuration)
        )

        let usage = try await client.getBillingStorageUsage()

        XCTAssertTrue(usage.attachmentsEnabled)
        XCTAssertEqual(usage.limitBytes, 5_368_709_120)
    }

    func testStripeCancelAtPeriodEndStatusDecodesAsActiveAccessEnding() async throws {
        URLProtocolMock.requestHandler = { request in
            XCTAssertEqual(request.url?.path, "/api/v1/billing/status")
            let data = """
            {
              "productCode": "kanban_tasker",
              "accountId": "42",
              "planCode": "personal_monthly",
              "subscriptionStatus": "active",
              "currentPeriodEnd": "2026-07-10T12:00:00Z",
              "cancelAtPeriodEnd": true,
              "provider": "stripe"
            }
            """.data(using: .utf8)!
            return (HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!, data)
        }
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [URLProtocolMock.self]
        let client = KanbanAPIClient(
            baseURL: URL(string: "http://localhost:5002")!,
            authService: StaticAuthService(headers: ["Authorization": "Bearer token-123"]),
            session: URLSession(configuration: configuration)
        )

        let status = try await client.getBillingStatus()

        XCTAssertEqual(status.provider, "stripe")
        XCTAssertTrue(status.isActive)
        XCTAssertTrue(status.cancelAtPeriodEnd)
        XCTAssertNotNil(status.currentPeriodEnd)
    }

    func testVerifyAppleTransactionUsesExpectedPathAndBody() async throws {
        URLProtocolMock.requestHandler = { request in
            XCTAssertEqual(request.url?.path, "/api/v1/billing/apple/transactions/verify")
            XCTAssertEqual(request.httpMethod, "POST")
            XCTAssertEqual(request.value(forHTTPHeaderField: "X-Kanban-Dev-User"), "tester@kanbantasker.dev")
            let body = try XCTUnwrap(requestBody(request))
            let payload = try XCTUnwrap(JSONSerialization.jsonObject(with: body) as? [String: Any])
            XCTAssertEqual(payload["signedTransactionInfo"] as? String, "signed-jws")
            XCTAssertNil(payload["transactionId"] as? String)
            let data = """
            {
              "provider": "apple",
              "productCode": "kanban_tasker",
              "planCode": "personal_monthly",
              "status": "active",
              "fulfilled": true,
              "entitlementActive": false,
              "subscriptionId": "2000000123",
              "transactionId": "2000000456",
              "originalTransactionId": "2000000123",
              "productId": "com.johnsontech.kanbantasker.personal.monthly"
            }
            """.data(using: .utf8)!
            return (HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!, data)
        }
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [URLProtocolMock.self]
        let client = KanbanAPIClient(
            baseURL: URL(string: "http://localhost:5002")!,
            authService: LocalDevAuthService(userName: "tester@kanbantasker.dev"),
            session: URLSession(configuration: configuration)
        )

        let response = try await client.verifyAppleTransaction(signedTransactionInfo: "signed-jws", transactionId: nil)

        XCTAssertTrue(response.fulfilled)
        XCTAssertEqual(response.entitlementActive, false)
        XCTAssertEqual(response.planCode, "personal_monthly")
        XCTAssertEqual(response.productId, "com.johnsontech.kanbantasker.personal.monthly")
    }

    func testStartupAccessForcesRefreshAndFallsBackOnlyForMissingRoute() async throws {
        for status in [200, 402, 404, 429, 503] {
            URLProtocolMock.requestHandler = { request in
                XCTAssertEqual(request.url?.path, "/api/v1/billing/startup-access")
                XCTAssertEqual(request.url?.query, "refresh=true")
                XCTAssertEqual(request.httpMethod, "GET")
                let body = status == 200 ? #"{"workspaceAccess":true,"billingEnabled":true}"#
                    : (status == 404 ? "" : #"{"title":"Unavailable","code":"unavailable"}"#)
                return (HTTPURLResponse(url: request.url!, statusCode: status, httpVersion: nil, headerFields: nil)!,
                        Data(body.utf8))
            }
            do {
                let result = try await agendaCollectionClient().getBillingStartupAccess()
                if status == 404 { XCTAssertNil(result) }
                else {
                    XCTAssertEqual(status, 200)
                    XCTAssertEqual(result?.workspaceAccess, true)
                    XCTAssertEqual(result?.billingEnabled, true)
                }
            } catch let error as APIError {
                XCTAssertTrue([402, 429, 503].contains(status))
                XCTAssertEqual(error.statusCode, status)
            }
        }
    }

    func testOnlyPlainStartupRoute404CanUseLegacyOverview() async throws {
        let missingRoute = #"{"status":404,"title":"Not Found","traceId":"test"}"#
        for body in [missingRoute, #"{"status":404,"title":"Not Found","billingState":"unavailable"}"#,
                     #"{"status":404,"code":"workspace_missing","detail":"Workspace not found"}"#] {
            URLProtocolMock.requestHandler = { request in
                (HTTPURLResponse(url: request.url!, statusCode: 404, httpVersion: nil, headerFields: nil)!,
                 Data(body.utf8))
            }
            do {
                let result = try await agendaCollectionClient().getBillingStartupAccess()
                XCTAssertEqual(body, missingRoute)
                XCTAssertNil(result)
            } catch is APIError {
                XCTAssertNotEqual(body, missingRoute)
            }
        }
    }

    func testPurchaseContextCooldownSurvivesRelaunchAndIsolatesAccountAndDeployment() async throws {
        let base = URL(string: "https://\(UUID().uuidString).invalid")!
        let auth = StaticAuthService(headers: ["Authorization": "Bearer fixture"])
        auth.currentUser = KanbanAuthUser(id: 42, displayName: "Test", email: "test@example.invalid", identities: [])
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [URLProtocolMock.self]
        let session = URLSession(configuration: config)
        URLProtocolMock.requestHandler = { request in
            (HTTPURLResponse(url: request.url!, statusCode: 429, httpVersion: nil,
                             headerFields: ["Retry-After": "60"])!, Data("{}".utf8))
        }
        do {
            _ = try await KanbanAPIClient(baseURL: base, authService: auth, session: session).getApplePurchaseContext()
            XCTFail("Expected rate limit")
        } catch let error as APIError { XCTAssertEqual(error.statusCode, 429) }
        URLProtocolMock.requestHandler = { _ in
            XCTFail("A new client must not send another POST")
            throw URLError(.cancelled)
        }
        do {
            _ = try await KanbanAPIClient(baseURL: base, authService: auth, session: session).getApplePurchaseContext()
            XCTFail("Expected local hold")
        } catch let error as APIError { XCTAssertEqual(error.statusCode, 429) }
        let relaunched = AppleContextRetryGate()
        let now = Date()
        await relaunched.record(deployment: base, account: 42, retryAfter: "3", now: now)
        try await relaunched.check(deployment: base, account: 43)
        try await relaunched.check(deployment: base.appendingPathComponent("other"), account: 42)
        do {
            try await relaunched.check(deployment: base, account: 42, now: now.addingTimeInterval(30))
            XCTFail("Short response must not shorten existing hold")
        } catch let error as APIError { XCTAssertEqual(error.statusCode, 429) }
        try await relaunched.check(deployment: base, account: 42, now: now.addingTimeInterval(61))
    }

    func testApplePurchaseContextUsesAuthenticatedPostAndDecodesToken() async throws {
        let expectedToken = UUID(uuidString: "7F0E5A7D-E1B8-4D6A-A1AD-7D92A53886C4")!
        URLProtocolMock.requestHandler = { request in
            XCTAssertEqual(request.url?.path, "/api/v1/billing/apple/purchase-context")
            XCTAssertEqual(request.httpMethod, "POST")
            #if DEBUG && STAGING && !BOARDS_COMMUNITY
            XCTAssertEqual(request.cachePolicy, .reloadIgnoringLocalCacheData)
            XCTAssertEqual(request.value(forHTTPHeaderField: "Cache-Control"), "no-cache, no-store")
            #endif
            XCTAssertEqual(
                request.value(forHTTPHeaderField: "Authorization"),
                "Bearer token-123"
            )
            let data = """
            {
              "appAccountToken": "\(expectedToken.uuidString)",
              "sandboxSubscriptionProducts": ["monthly"]
            }
            """.data(using: .utf8)!
            return (
                HTTPURLResponse(
                    url: request.url!,
                    statusCode: 200,
                    httpVersion: nil,
                    headerFields: nil
                )!,
                data
            )
        }
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [URLProtocolMock.self]
        let client = KanbanAPIClient(
            baseURL: URL(string: "http://localhost:5002")!,
            authService: StaticAuthService(
                headers: ["Authorization": "Bearer token-123"]
            ),
            session: URLSession(configuration: configuration)
        )

        let response = try await client.getApplePurchaseContext()

        XCTAssertEqual(response.appAccountToken, expectedToken)
        #if DEBUG && STAGING && !BOARDS_COMMUNITY
        XCTAssertEqual(response.sandboxSubscriptionProducts, ["monthly"])
        #endif
    }

    func testAppleV1CommandsSendOnlySignedProofToAuthenticatedAccount() async throws {
        let auth = StaticAuthService(headers: ["Authorization": "Bearer fixture"])
        auth.currentUser = KanbanAuthUser(id: 42, displayName: "Test", email: "test@example.invalid", identities: [])
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [URLProtocolMock.self]
        let api = KanbanAPIClient(baseURL: URL(string: "https://fixture.invalid")!, authService: auth,
                                  session: URLSession(configuration: config))
        let requests = LockedStringArray()
        URLProtocolMock.requestHandler = { request in
            let path = request.url!.path
            requests.append(path)
            XCTAssertEqual(request.httpMethod, "POST")
            XCTAssertEqual(request.value(forHTTPHeaderField: "Authorization"), "Bearer fixture")
            let body = try XCTUnwrap(requestBody(request))
            XCTAssertEqual(try JSONDecoder().decode([String: String].self, from: body), ["signedTransactionInfo": "fixture-proof"])
            let response = path.hasSuffix("/resolve")
                ? #"{"version":1,"disposition":"ownership_unknown","finishAllowed":false,"accountScope":"42","transactionId":"101","environment":"sandbox","productId":"monthly","productType":"Auto-Renewable Subscription"}"#
                : path.hasSuffix("/apply-missed") ? #"{"transactionId":"101","status":"expired","fulfilled":true,"subscriptionEntitled":false}"#
                : #"{"provider":"apple","productCode":"kanban","planCode":"personal","status":"active","fulfilled":true}"#
            return (HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!, Data(response.utf8))
        }
        let proof = AppleSignedProof(signedTransactionInfo: "fixture-proof")
        _ = try await api.resolveAppleTransaction(proof)
        _ = try await api.verifyAppleProof(proof, accountScope: "42")
        _ = try await api.recoverAppleSubscription(proof, accountScope: "42")
        do { _ = try await api.recoverAppleSubscription(proof, accountScope: "43"); XCTFail() } catch { }
        _ = try await api.applyMissedApplePurchase(proof, accountScope: "42")
        do { _ = try await api.applyMissedApplePurchase(proof, accountScope: "43"); XCTFail() } catch { }
        XCTAssertEqual(requests.snapshot, ["/api/v1/billing/apple/transactions/resolve",
                                          "/api/v1/billing/apple/transactions/verify",
                                          "/api/v1/billing/apple/subscriptions/recover",
                                          "/api/v1/billing/apple/transactions/apply-missed"])
    }

    func testAppleV1ReadPreservesRetryAfterAndMissingEndpoint() async {
        for (status, code, rejected) in [(404, "", false), (429, "", true),
                                         (503, "apple_status_unavailable", false),
                                         (503, "apple_recovery_preflight_unavailable", true)] {
            let config = URLSessionConfiguration.ephemeral
            config.protocolClasses = [URLProtocolMock.self]
            let api = KanbanAPIClient(baseURL: URL(string: "https://fixture.invalid")!,
                                      authService: StaticAuthService(headers: [:]), session: URLSession(configuration: config))
            URLProtocolMock.requestHandler = { request in
                let response = HTTPURLResponse(url: request.url!, statusCode: status, httpVersion: nil, headerFields: ["Retry-After": "17"])!
                return (response, Data("{\"code\":\"\(code)\"}".utf8))
            }
            do { _ = try await api.resolveAppleTransaction(.init(signedTransactionInfo: "fixture")); XCTFail() }
            catch let wait as AppleResolutionReadDelay {
                XCTAssertTrue([429, 503].contains(status))
                XCTAssertEqual(wait.seconds, 17, accuracy: 0.1)
                XCTAssertEqual(wait.commandRejectedBeforeProcessing, rejected)
                XCTAssertEqual(wait.isResolverRateLimit, status == 429)
                XCTAssertEqual(wait.isStatusReadUnavailable, code == "apple_status_unavailable")
            }
            catch { XCTAssertEqual((error as? APIError)?.statusCode, 404); XCTAssertEqual(status, 404) }
        }
    }

    func testAppleCommandRateLimitsDoNotThrottleTheResolver() async throws {
        let auth = StaticAuthService(headers: ["Authorization": "Bearer fixture"])
        auth.currentUser = KanbanAuthUser(id: 42, displayName: "Test", email: "test@example.invalid", identities: [])
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [URLProtocolMock.self]
        let api = KanbanAPIClient(baseURL: URL(string: "https://fixture.invalid")!, authService: auth,
                                  session: URLSession(configuration: config))
        URLProtocolMock.requestHandler = { request in
            (HTTPURLResponse(url: request.url!, statusCode: 429, httpVersion: nil,
                             headerFields: ["Retry-After": "17"])!, Data())
        }
        let proof = AppleSignedProof(signedTransactionInfo: "fixture")
        for action in ["verify", "recover", "apply"] {
            do {
                switch action {
                case "verify": _ = try await api.verifyAppleProof(proof, accountScope: "42")
                case "recover": _ = try await api.recoverAppleSubscription(proof, accountScope: "42")
                default: _ = try await api.applyMissedApplePurchase(proof, accountScope: "42")
                }
                XCTFail("Expected the command's rate limit")
            } catch let delay as AppleResolutionReadDelay {
                XCTAssertEqual(delay.seconds, 17, accuracy: 0.1)
                XCTAssertTrue(delay.commandRejectedBeforeProcessing)
                XCTAssertFalse(delay.isResolverRateLimit)
            }
        }
    }

    func testHistoricalAcknowledgementRequires200FromConfiguredResolver() async throws {
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [URLProtocolMock.self]
        let api = KanbanAPIClient(baseURL: URL(string: "https://fixture.invalid")!, authService: StaticAuthService(headers: [:]),
                                  session: URLSession(configuration: config))
        let proof = AppleSignedProof(signedTransactionInfo: "fixture")
        for (status, foreign) in [(202, false), (200, true), (200, false)] {
            URLProtocolMock.requestHandler = { request in
                let url = foreign ? URL(string: "https://other.invalid/api/v1/billing/apple/transactions/resolve")! : request.url!
                let json = #"{"version":1,"disposition":"historical_delivery_acknowledged","finishAllowed":true,"subscriptionState":"expired","accountScope":"42","transactionId":"101","environment":"sandbox","productId":"monthly","productType":"Auto-Renewable Subscription"}"#
                return (HTTPURLResponse(url: url, statusCode: status, httpVersion: nil, headerFields: nil)!, Data(json.utf8))
            }
            if status == 200 && !foreign {
                let acknowledged = try await api.resolveAppleTransaction(proof)
                XCTAssertEqual(acknowledged.disposition, "historical_delivery_acknowledged")
            } else {
                do { _ = try await api.resolveAppleTransaction(proof); XCTFail("Non-authoritative response accepted") }
                catch BillingServiceError.resolution(.unsupported) { }
            }
        }
    }

    func testCreateBillingPortalUsesExpectedPathAndBody() async throws {
        URLProtocolMock.requestHandler = { request in
            XCTAssertEqual(request.url?.path, "/api/v1/billing/portal")
            XCTAssertEqual(request.httpMethod, "POST")
            XCTAssertEqual(request.value(forHTTPHeaderField: "X-Kanban-Dev-User"), "tester@kanbantasker.dev")
            let body = try XCTUnwrap(requestBody(request))
            let payload = try XCTUnwrap(JSONSerialization.jsonObject(with: body) as? [String: Any])
            XCTAssertEqual(payload["returnUrl"] as? String, "kanbantasker://billing/portal/return")
            let data = """
            {
              "portalUrl": "https://billing.example.test/session",
              "provider": "stripe",
              "managementMode": "portal",
              "message": "Portal ready."
            }
            """.data(using: .utf8)!
            return (HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!, data)
        }
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [URLProtocolMock.self]
        let client = KanbanAPIClient(
            baseURL: URL(string: "http://localhost:5002")!,
            authService: LocalDevAuthService(userName: "tester@kanbantasker.dev"),
            session: URLSession(configuration: configuration)
        )

        let response = try await client.createBillingPortal(returnURL: URL(string: "kanbantasker://billing/portal/return")!)

        XCTAssertEqual(response.portalUrl, "https://billing.example.test/session")
        XCTAssertEqual(response.provider, "stripe")
        XCTAssertEqual(response.managementMode, "portal")
    }

    func testBillingUsageSummaryUsesExpectedPathAndDecodesCredits() async throws {
        URLProtocolMock.requestHandler = { request in
            XCTAssertEqual(request.url?.path, "/api/v1/billing/usage-summary")
            XCTAssertEqual(request.url?.query, "meterCode=ai_credits")
            let data = """
            {
              "productCode": "kanban_tasker",
              "accountId": "42",
              "meterCode": "ai_credits",
              "periodStart": "2026-05-01T00:00:00Z",
              "periodEnd": "2026-06-01T00:00:00Z",
              "granted": 2000,
              "used": 275,
              "reserved": 25,
              "remaining": 1700,
              "breakdown": {
                "monthlyIncluded": { "originalAmount": 1000, "remainingAmount": 825, "grantCount": 1 },
                "purchasedTopUp": { "originalAmount": 1000, "remainingAmount": 875, "grantCount": 2 },
                "promo": { "originalAmount": 0, "remainingAmount": 0, "grantCount": 0 },
                "adminGrant": { "originalAmount": 0, "remainingAmount": 0, "grantCount": 0 },
                "other": { "originalAmount": 0, "remainingAmount": 0, "grantCount": 0 },
                "totalActive": { "originalAmount": 2000, "remainingAmount": 1700, "grantCount": 3 }
              },
              "grants": [],
              "recentEvents": [],
              "daily": []
            }
            """.data(using: .utf8)!
            return (HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!, data)
        }
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [URLProtocolMock.self]
        let client = KanbanAPIClient(
            baseURL: URL(string: "http://localhost:5002")!,
            authService: LocalDevAuthService(userName: "tester@kanbantasker.dev"),
            session: URLSession(configuration: configuration)
        )

        let summary = try await client.getBillingUsageSummary(meterCode: "ai_credits")

        XCTAssertEqual(summary.meterCode, "ai_credits")
        XCTAssertEqual(summary.remaining, 1700)
        XCTAssertEqual(summary.breakdown?.monthlyIncluded.remainingAmount, 825)
        XCTAssertEqual(summary.breakdown?.purchasedTopUp.originalAmount, 1000)
        XCTAssertEqual(summary.breakdown?.purchasedTopUp.remainingAmount, 875)
        XCTAssertEqual(summary.breakdown?.totalActive.grantCount, 3)
    }

    func testBillingUsageSummaryDecodesLegacyIntegerBreakdown() throws {
        let data = """
        {
          "productCode": "kanban_tasker",
          "accountId": "42",
          "meterCode": "ai_credits",
          "periodStart": null,
          "periodEnd": null,
          "granted": 500,
          "used": 25,
          "reserved": 0,
          "remaining": 475,
          "breakdown": {
            "monthlyIncluded": 0,
            "purchasedTopUp": 500,
            "promo": 0,
            "adminGrant": 0,
            "other": 0,
            "totalActive": 500
          }
        }
        """.data(using: .utf8)!
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601WithFallback

        let summary = try decoder.decode(BillingUsageSummary.self, from: data)

        XCTAssertEqual(summary.remaining, 475)
        XCTAssertEqual(summary.breakdown?.purchasedTopUp.originalAmount, 500)
        XCTAssertEqual(summary.breakdown?.purchasedTopUp.remainingAmount, 500)
        XCTAssertEqual(summary.breakdown?.purchasedTopUp.grantCount, 1)
    }

    func testQuoteAiChatUsageUsesExpectedPathAndBody() async throws {
        URLProtocolMock.requestHandler = { request in
            XCTAssertEqual(request.url?.path, "/api/v1/billing/usage/ai-chat/quote")
            XCTAssertEqual(request.httpMethod, "POST")
            let body = try XCTUnwrap(requestBody(request))
            let payload = try XCTUnwrap(JSONSerialization.jsonObject(with: body) as? [String: Any])
            XCTAssertNotNil(payload["messages"])
            let data = """
            {
              "productCode": "kanban_tasker",
              "accountId": "42",
              "meterCode": "ai_credits",
              "featureKey": "ai.assistant",
              "estimatedQuantity": 14,
              "availableQuantity": 1700,
              "allowed": true,
              "insufficientQuantity": null,
              "breakdown": {
                "baseCredits": 4,
                "freshInputTokens": 1000,
                "cachedInputTokens": 500,
                "estimatedOutputTokens": 250,
                "cachedInputWeight": 0.25,
                "outputTokenWeight": 4.0,
                "weightedTokens": 1400,
                "weightedTokenUnit": 1000,
                "variableCredits": 10
              }
            }
            """.data(using: .utf8)!
            return (HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!, data)
        }
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [URLProtocolMock.self]
        let client = KanbanAPIClient(
            baseURL: URL(string: "http://localhost:5002")!,
            authService: LocalDevAuthService(userName: "tester@kanbantasker.dev"),
            session: URLSession(configuration: configuration)
        )

        let quote = try await client.quoteAiChatUsage(AiChatRequest(
            messages: [
                AiChatMessage(role: .user, content: "What is due today?")
            ],
            workspaceId: nil,
            boardId: nil,
            allowDestructiveActions: false
        ))

        XCTAssertTrue(quote.allowed)
        XCTAssertEqual(quote.estimatedQuantity, 14)
    }

    func testAiConversationMessageDefaultsMissingActionsToEmpty() throws {
        let data = """
        {
          "id": 22,
          "conversationId": 11,
          "role": "assistant",
          "content": "Nothing is due today.",
          "createdAt": "2026-07-07T12:01:00Z",
          "chargedCredits": 10
        }
        """.data(using: .utf8)!
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601WithFallback

        let message = try decoder.decode(AiConversationMessage.self, from: data)

        XCTAssertEqual(message.role, .assistant)
        XCTAssertEqual(message.chargedCredits, 10)
        XCTAssertTrue(message.actions.isEmpty)
    }

    func testLegacyAiChatMessageEncodingOmitsPresentationActions() throws {
        let now = Date()
        let message = AiChatMessage(
            role: .assistant,
            content: "Task updated.",
            actions: [
                AiConversationAction(
                    id: 42,
                    conversationMessageId: 22,
                    name: "move_task",
                    description: "Move task",
                    arguments: .object(["taskId": .number(7)]),
                    status: "applied",
                    resultContent: "Moved.",
                    success: true,
                    isAutoApplied: true,
                    createdAt: now,
                    appliedAt: now
                )
            ]
        )

        let data = try JSONEncoder().encode(message)
        let payload = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])

        XCTAssertEqual(payload["role"] as? String, "assistant")
        XCTAssertEqual(payload["content"] as? String, "Task updated.")
        XCTAssertEqual(Set(payload.keys), ["role", "content"])
    }

    func testAiConversationRoutesUseWorkspaceScopedPathsAndBodies() async throws {
        var call = 0
        URLProtocolMock.requestHandler = { request in
            call += 1
            switch call {
            case 1:
                XCTAssertEqual(request.url?.path, "/api/v1/workspaces/5/ai/conversations")
                XCTAssertEqual(request.httpMethod, "GET")
                return (HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!,
                    #"{"items":[],"nextCursor":null,"collectionVersion":"v1"}"#.data(using: .utf8)!)
            case 2:
                XCTAssertEqual(request.url?.path, "/api/v1/workspaces/5/ai/conversations")
                XCTAssertEqual(request.httpMethod, "POST")
                let body = try XCTUnwrap(requestBody(request))
                let payload = try XCTUnwrap(JSONSerialization.jsonObject(with: body) as? [String: Any])
                XCTAssertEqual(payload["boardId"] as? Int, 7)
                XCTAssertEqual(payload["title"] as? String, "Plan launch")
                return (HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!, aiConversationDetailJSON(id: 11))
            case 3:
                XCTAssertEqual(request.url?.path, "/api/v1/workspaces/5/ai/conversations/11")
                XCTAssertEqual(request.httpMethod, "GET")
                return (HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!, aiConversationDetailJSON(id: 11))
            case 4:
                XCTAssertEqual(request.url?.path, "/api/v1/workspaces/5/ai/conversations/11/messages")
                XCTAssertEqual(request.httpMethod, "POST")
                let body = try XCTUnwrap(requestBody(request))
                let payload = try XCTUnwrap(JSONSerialization.jsonObject(with: body) as? [String: Any])
                XCTAssertEqual(payload["content"] as? String, "What is due today?")
                XCTAssertEqual(payload["clientMessageId"] as? String, "ios-test")
                XCTAssertEqual(payload["boardId"] as? Int, 7)
                XCTAssertNotNil(payload["contextMessages"])
                return (HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!, aiConversationSendJSON(id: 11))
            case 5:
                XCTAssertEqual(request.url?.path, "/api/v1/workspaces/5/ai/conversations/11/actions/42/execute")
                XCTAssertEqual(request.httpMethod, "POST")
                return (HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!, aiConversationActionResponseJSON())
            case 6:
                XCTAssertEqual(request.url?.path, "/api/v1/workspaces/5/ai/conversations/11")
                XCTAssertEqual(request.httpMethod, "DELETE")
                return (HTTPURLResponse(url: request.url!, statusCode: 204, httpVersion: nil, headerFields: nil)!, Data())
            case 7:
                XCTAssertEqual(request.url?.path, "/api/v1/ai/conversations")
                XCTAssertEqual(request.httpMethod, "DELETE")
                return (HTTPURLResponse(url: request.url!, statusCode: 204, httpVersion: nil, headerFields: nil)!, Data())
            default:
                XCTFail("Unexpected request \(String(describing: request.url))")
                return (HTTPURLResponse(url: request.url!, statusCode: 500, httpVersion: nil, headerFields: nil)!, Data())
            }
        }

        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [URLProtocolMock.self]
        let client = KanbanAPIClient(
            baseURL: URL(string: "http://localhost:5002")!,
            authService: LocalDevAuthService(userName: "tester@kanbantasker.dev"),
            session: URLSession(configuration: configuration)
        )

        _ = try await client.getAiConversations(workspaceId: 5)
        _ = try await client.createAiConversation(CreateAiConversationRequest(boardId: 7, title: "Plan launch"), workspaceId: 5)
        _ = try await client.getAiConversation(11, workspaceId: 5)
        _ = try await client.sendAiConversationMessage(
            11,
            request: SendAiConversationMessageRequest(
                content: "What is due today?",
                clientMessageId: "ios-test",
                boardId: 7,
                contextMessages: [AiConversationContextMessage(role: .system, content: "context")]
            ),
            workspaceId: 5
        )
        _ = try await client.executeAiConversationAction(11, actionId: 42, workspaceId: 5)
        try await client.deleteAiConversation(11, workspaceId: 5)
        try await client.deleteAllAiConversations()
        XCTAssertEqual(call, 7)
    }

    func testListReorderAndConvertUseExpectedPathsAndBodies() async throws {
        var call = 0
        URLProtocolMock.requestHandler = { request in
            call += 1
            if call == 1 {
                XCTAssertEqual(request.url?.path, "/api/v1/workspaces/5/lists/9/items/reorder")
                XCTAssertEqual(request.httpMethod, "POST")
                let body = try XCTUnwrap(requestBody(request))
                let payload = try XCTUnwrap(JSONSerialization.jsonObject(with: body) as? [String: Any])
                XCTAssertEqual(payload["orderedItemIds"] as? [Int], [3, 1, 2])
                return (HTTPURLResponse(url: request.url!, statusCode: 204, httpVersion: nil, headerFields: nil)!, Data())
            }
            XCTAssertEqual(request.url?.path, "/api/v1/workspaces/5/lists/9/items/3/convert-to-task")
            XCTAssertEqual(request.httpMethod, "POST")
            let body = try XCTUnwrap(requestBody(request))
            let payload = try XCTUnwrap(JSONSerialization.jsonObject(with: body) as? [String: Any])
            XCTAssertEqual(payload["boardId"] as? Int, 4)
            XCTAssertEqual(payload["columnName"] as? String, "Ready")
            let data = """
            {
              "id": 88,
              "boardId": 4,
              "title": "Converted task",
              "description": "",
              "category": "Ready",
              "positionKey": 1000000,
              "priority": "None",
              "colorKey": "None",
              "tags": "",
              "isArchived": false,
              "steps": []
            }
            """.data(using: .utf8)!
            return (HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!, data)
        }
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [URLProtocolMock.self]
        let client = KanbanAPIClient(
            baseURL: URL(string: "http://localhost:5002")!,
            authService: LocalDevAuthService(userName: "tester@kanbantasker.dev"),
            session: URLSession(configuration: configuration)
        )

        try await client.reorderListItems(listId: 9, orderedItemIds: [3, 1, 2], workspaceId: 5)
        let task = try await client.convertListItemToTask(listId: 9, itemId: 3, boardId: 4, columnName: "Ready", workspaceId: 5)

        XCTAssertEqual(task.id, 88)
        XCTAssertEqual(task.category, "Ready")
    }

    func testAgendaCalendarDrainsOpaqueContinuationWithoutChangingQuery() async throws {
        let requests = LockedStringArray()
        URLProtocolMock.requestHandler = { @Sendable request in
            XCTAssertEqual(request.url?.path, "/api/v1/agenda/calendar/tasks")
            let query = URLComponents(url: request.url!, resolvingAgainstBaseURL: false)?.queryItems ?? []
            XCTAssertEqual(query.first(where: { $0.name == "pageSize" })?.value, "100")
            XCTAssertEqual(query.first(where: { $0.name == "workspaceId" })?.value, "5")
            let cursor = query.first(where: { $0.name == "cursor" })?.value
            requests.append(cursor ?? "first")
            let payload = cursor == nil
                ? #"{"items":[{"id":1,"boardId":7,"workspaceId":5,"title":"First","category":"Review","positionKey":1}],"nextCursor":"opaque+/=","collectionVersion":"r1","totalCount":2}"#
                : #"{"items":[{"id":2,"boardId":7,"workspaceId":5,"title":"Second","category":"Review","positionKey":2}],"nextCursor":null,"collectionVersion":"r1"}"#
            return (HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!, Data(payload.utf8))
        }
        let agenda = try await agendaCollectionClient().getCalendarAgenda(agendaCalendarQuery())
        XCTAssertEqual(agenda.tasks.map(\.id), [1, 2])
        XCTAssertEqual(requests.snapshot, ["first", "opaque+/="])
    }

    func testAgendaCompleteCalendarRejectsMalformedOrIncompletePages() async throws {
        let payloads = [
            #"{"items":[],"nextCursor":null,"collectionVersion":"r1","totalCount":1}"#,
            #"{"items":[],"nextCursor":null,"collectionVersion":"r1"}"#,
            #"{"items":[],"nextCursor":null,"collectionVersion":"r1","totalCount":0,"isAnchoredWindow":true}"#,
            #"{"items":[{"id":1,"boardId":7,"workspaceId":5,"title":"First","category":"Review","positionKey":1},{"id":1,"boardId":7,"workspaceId":5,"title":"Duplicate","category":"Review","positionKey":2}],"nextCursor":null,"collectionVersion":"r1","totalCount":2}"#,
            #"{"items":[{"id":1,"boardId":7,"title":"Missing workspace","category":"Review","positionKey":1}],"nextCursor":null,"collectionVersion":"r1","totalCount":1}"#,
            #"{"items":[],"nextCursor":"loop","collectionVersion":"r1","totalCount":0}"#,
            #"{"items":[],"nextCursor":null,"collectionVersion":" ","totalCount":0}"#
        ]
        for payload in payloads {
            URLProtocolMock.requestHandler = { @Sendable request in
                (HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!, Data(payload.utf8))
            }
            do {
                _ = try await agendaCollectionClient().getCalendarAgenda(agendaCalendarQuery())
                XCTFail("Invalid complete agenda must not be returned: \(payload)")
            } catch is APIError {
                // Typed contract failure, not an empty successful snapshot.
            }
        }
    }

    func testAgendaCalendarRejectsRevisionChangeAcrossPages() async throws {
        URLProtocolMock.requestHandler = { @Sendable request in
            let hasCursor = URLComponents(url: request.url!, resolvingAgainstBaseURL: false)?.queryItems?.contains(where: { $0.name == "cursor" }) == true
            let payload = hasCursor
                ? #"{"items":[],"nextCursor":null,"collectionVersion":"r2"}"#
                : #"{"items":[{"id":1,"boardId":7,"workspaceId":5,"title":"First","category":"Review","positionKey":1}],"nextCursor":"next","collectionVersion":"r1","totalCount":1}"#
            return (HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!, Data(payload.utf8))
        }
        do {
            _ = try await agendaCollectionClient().getCalendarAgenda(agendaCalendarQuery())
            XCTFail("Changed collection must not be combined")
        } catch let error as APIError {
            XCTAssertEqual(error.statusCode, 409)
        }
    }

    func testAgendaTodayPinsSummaryVersionAndLocalDayOffset() async throws {
        let date = Date(timeIntervalSince1970: 1_791_000_000)
        let formatter = ISO8601DateFormatter()
        formatter.timeZone = .current
        let localDate = formatter.string(from: date)
        let paths = LockedStringArray()
        URLProtocolMock.requestHandler = { @Sendable request in
            paths.append(request.url!.path)
            let query = URLComponents(url: request.url!, resolvingAgainstBaseURL: false)?.queryItems ?? []
            XCTAssertEqual(query.first(where: { $0.name == "date" })?.value, localDate)
            let payload = request.url!.path.hasSuffix("summary")
                ? #"{"upcoming":[],"highPriority":[],"listItemsDueToday":[],"dueTodayCount":0,"overdueCount":0,"collectionVersion":"r1"}"#
                : #"{"items":[],"nextCursor":null,"collectionVersion":"r2","totalCount":0}"#
            return (HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!, Data(payload.utf8))
        }
        do {
            _ = try await agendaCollectionClient().getTodayAgenda(AgendaQuery(scope: .all, workspaceId: 5, date: date))
            XCTFail("Summary and tasks must share a revision")
        } catch let error as APIError {
            XCTAssertEqual(error.statusCode, 409)
        }
        XCTAssertEqual(paths.snapshot, ["/api/v1/agenda/today/summary", "/api/v1/agenda/today-due/tasks"])
    }

    func testAgendaMyPlateDiscoversEmptyBoardsIndependentlyAndKeepsEditableNotes() async throws {
        let notes = String(repeating: "n", count: 800)
        URLProtocolMock.requestHandler = { @Sendable request in
            let query = URLComponents(url: request.url!, resolvingAgainstBaseURL: false)?.queryItems ?? []
            let payload: [String: Any]
            switch request.url!.path {
            case "/api/v1/agenda/my-plate/tasks":
                XCTAssertEqual(query.first(where: { $0.name == "query" })?.value, "missing-task")
                payload = ["items": [], "nextCursor": NSNull(), "collectionVersion": "r1", "totalCount": 0]
            case "/api/v1/agenda/boards":
                XCTAssertFalse(query.contains(where: { $0.name == "query" || $0.name == "priority" }))
                XCTAssertEqual(query.first(where: { $0.name == "includeArchived" })?.value, "false")
                payload = ["items": [["id": 7, "workspaceId": 5, "workspaceName": "Work", "name": "Empty board", "createdAt": "2026-09-30T12:00:00Z"]],
                    "nextCursor": NSNull(), "collectionVersion": "b1", "totalCount": 1]
            case "/api/v1/workspaces/5/boards/7/metadata":
                payload = ["id": 7, "workspaceId": 5, "name": "Empty board", "notes": notes, "createdAt": "2026-09-30T12:00:00Z"]
            default:
                XCTFail("Unexpected aggregate or child fanout: \(request.url!.path)")
                payload = [:]
            }
            return (HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!, try JSONSerialization.data(withJSONObject: payload))
        }
        let agenda = try await agendaCollectionClient().getMyPlateAgenda(AgendaQuery(scope: .all, workspaceId: 5, query: "missing-task", priority: "High", includeArchived: true))
        XCTAssertTrue(agenda.tasks.isEmpty)
        XCTAssertEqual(agenda.boards.first?.notes, notes)
        XCTAssertEqual(agenda.boards.first?.workspaceName, "Work")
    }

    func testAgendaDependencyFailureDoesNotFallbackOrReturnEmptySnapshot() async throws {
        let paths = LockedStringArray()
        URLProtocolMock.requestHandler = { @Sendable request in
            paths.append(request.url!.path)
            return (HTTPURLResponse(url: request.url!, statusCode: 429, httpVersion: nil, headerFields: ["Retry-After": "3"])!, Data(#"{"error":"Too many requests"}"#.utf8))
        }
        do {
            _ = try await agendaCollectionClient().getCalendarAgenda(agendaCalendarQuery())
            XCTFail("Rate limit must not become an empty success")
        } catch let error as APIError {
            XCTAssertEqual(error.statusCode, 429)
        }
        XCTAssertEqual(paths.snapshot, ["/api/v1/agenda/calendar/tasks"])
    }

    func testPagingCooldownSuppressesNavigationReadButNeverReplaysWrite() async throws {
        let paths = LockedStringArray()
        URLProtocolMock.requestHandler = { @Sendable request in
            paths.append("\(request.httpMethod!) \(request.url!.path)")
            return (HTTPURLResponse(url: request.url!, statusCode: 429, httpVersion: nil,
                headerFields: ["Retry-After": "30"])!, Data())
        }
        let client = agendaCollectionClient()
        for read in 0..<2 {
            do {
                if read == 0 { _ = try await client.getCalendarAgenda(agendaCalendarQuery()) }
                else { _ = try await client.getWorkspaces() }
                XCTFail("A throttled read must remain a failure, not empty success")
            } catch let error as APIError { XCTAssertEqual(error.statusCode, 429) }
        }
        do {
            _ = try await client.createAiConversation(CreateAiConversationRequest(boardId: nil, title: "Fixture"), workspaceId: 7)
            XCTFail("The write response is also throttled")
        } catch let error as APIError { XCTAssertEqual(error.statusCode, 429) }
        XCTAssertEqual(paths.snapshot.count, 2)
        XCTAssertTrue(paths.snapshot[0].hasPrefix("GET /api/v1/agenda/"))
        XCTAssertTrue(paths.snapshot[1].hasPrefix("POST "))
    }

    func testPreparationCooldownIsRouteScopedAndPushRemovalStillDispatches() async throws {
        let paths = LockedStringArray()
        URLProtocolMock.requestHandler = { @Sendable request in
            paths.append("\(request.httpMethod!) \(request.url!.path)")
            let status = request.httpMethod == "DELETE" ? 204 : 503
            return (HTTPURLResponse(url: request.url!, statusCode: status, httpVersion: nil,
                headerFields: ["Retry-After": "30"])!, Data())
        }
        let client = agendaCollectionClient()
        for board in [9, 9, 10] {
            do {
                _ = try await client.getConfiguredColumnPage(boardId: board, page: BoardPageRequest(), workspaceId: 7)
                XCTFail("Preparation must not become an empty success")
            } catch let error as APIError { XCTAssertEqual(error.statusCode, 503) }
        }
        try await client.deleteNotificationPushEndpoint(7)
        XCTAssertEqual(paths.snapshot, [
            "GET /api/v1/workspaces/7/boards/9/configured-columns",
            "GET /api/v1/workspaces/7/boards/10/configured-columns",
            "DELETE /api/v1/notifications/push/endpoints/7"
        ])
    }

    private func agendaCollectionClient() -> KanbanAPIClient {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [URLProtocolMock.self]
        return KanbanAPIClient(baseURL: URL(string: "http://localhost:5002")!,
            authService: LocalDevAuthService(userName: "tester@kanbantasker.dev"), session: URLSession(configuration: configuration))
    }

    private func agendaCalendarQuery() -> AgendaQuery {
        let from = Date(timeIntervalSince1970: 1_791_000_000)
        return AgendaQuery(scope: .all, workspaceId: 5, from: from, to: from.addingTimeInterval(86_400))
    }

    func testAgendaTodayUsesAllWorkspaceScopeAndDecodesContext() async throws {
        URLProtocolMock.requestHandler = { request in
            XCTAssertTrue(["/api/v1/agenda/today/summary", "/api/v1/agenda/today-due/tasks", "/api/v1/agenda/today-overdue/tasks"].contains(request.url!.path))
            let components = try XCTUnwrap(URLComponents(url: try XCTUnwrap(request.url), resolvingAgainstBaseURL: false))
            let query = queryDictionary(components.queryItems)
            XCTAssertEqual(query["scope"], "all")
            XCTAssertEqual(query["workspaceId"], "5")
            XCTAssertNotNil(query["date"])
            if request.url!.path.hasSuffix("/tasks") { XCTAssertEqual(query["pageSize"], "100") }
            let data = """
            {
              "dueToday": [
                {
                  "id": 12,
                  "boardId": 7,
                  "title": "Cross workspace task",
                  "description": "",
                  "category": "Open",
                  "positionKey": 1000000,
                  "priority": "High",
                  "colorKey": "High",
                  "tags": "",
                  "isArchived": false,
                  "steps": [],
                  "workspaceId": 5,
                  "workspaceName": "Client",
                  "boardName": "Launch",
                  "columnName": "Ready"
                }
              ],
              "overdue": [],
              "upcoming": [],
              "highPriority": [],
              "listItemsDueToday": [
                {
                  "id": 3,
                  "listId": 9,
                  "title": "Buy snacks",
                  "notes": "",
                  "tags": "",
                  "isCompleted": false,
                  "sortOrder": 1,
                  "recurrenceKind": "None",
                  "recurrenceInterval": 1,
                  "workspaceId": 6,
                  "workspaceName": "Personal",
                  "listName": "Groceries"
                }
              ]
            }
            """.data(using: .utf8)!
            let source = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
            let response: [String: Any]
            switch request.url!.path {
            case "/api/v1/agenda/today/summary":
                response = ["upcoming": source["upcoming"]!, "highPriority": source["highPriority"]!,
                    "listItemsDueToday": source["listItemsDueToday"]!, "dueTodayCount": 1, "overdueCount": 0, "collectionVersion": "v1"]
            case "/api/v1/agenda/today-due/tasks":
                response = ["items": source["dueToday"]!, "nextCursor": NSNull(), "collectionVersion": "v1", "totalCount": 1]
            default:
                response = ["items": [], "nextCursor": NSNull(), "collectionVersion": "v1", "totalCount": 0]
            }
            return (HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!, try JSONSerialization.data(withJSONObject: response))
        }
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [URLProtocolMock.self]
        let client = KanbanAPIClient(
            baseURL: URL(string: "http://localhost:5002")!,
            authService: LocalDevAuthService(userName: "tester@kanbantasker.dev"),
            session: URLSession(configuration: configuration)
        )

        let agenda = try await client.getTodayAgenda(AgendaQuery(
            scope: .all,
            workspaceId: 5,
            date: Date(timeIntervalSince1970: 0),
            from: nil,
            to: nil,
            query: nil,
            priority: nil,
            includeArchived: false
        ))

        XCTAssertEqual(agenda.dueToday.first?.workspaceName, "Client")
        XCTAssertEqual(agenda.dueToday.first?.boardName, "Launch")
        XCTAssertEqual(agenda.dueToday.first?.columnName, "Ready")
        XCTAssertEqual(agenda.listItemsDueToday.first?.workspaceName, "Personal")
        XCTAssertEqual(agenda.listItemsDueToday.first?.listName, "Groceries")
    }

    func testAgendaMyPlateUsesCurrentWorkspaceQueryParams() async throws {
        URLProtocolMock.requestHandler = { request in
            XCTAssertTrue(["/api/v1/agenda/my-plate/tasks", "/api/v1/agenda/boards"].contains(request.url!.path))
            let components = try XCTUnwrap(URLComponents(url: try XCTUnwrap(request.url), resolvingAgainstBaseURL: false))
            let query = queryDictionary(components.queryItems)
            XCTAssertEqual(query["scope"], "current")
            XCTAssertEqual(query["workspaceId"], "5")
            XCTAssertEqual(query["pageSize"], "100")
            if request.url!.path.hasSuffix("/tasks") {
                XCTAssertEqual(query["query"], "launch")
                XCTAssertEqual(query["priority"], "High")
                XCTAssertEqual(query["includeArchived"], "true")
            } else {
                XCTAssertNil(query["query"])
                XCTAssertNil(query["priority"])
                XCTAssertEqual(query["includeArchived"], "false")
            }
            let data = #"{"items":[],"nextCursor":null,"collectionVersion":"v1","totalCount":0}"#.data(using: .utf8)!
            return (HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!, data)
        }
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [URLProtocolMock.self]
        let client = KanbanAPIClient(
            baseURL: URL(string: "http://localhost:5002")!,
            authService: LocalDevAuthService(userName: "tester@kanbantasker.dev"),
            session: URLSession(configuration: configuration)
        )

        _ = try await client.getMyPlateAgenda(AgendaQuery(
            scope: .current,
            workspaceId: 5,
            date: nil,
            from: nil,
            to: nil,
            query: "launch",
            priority: "High",
            includeArchived: true
        ))
    }

    func testAgendaMyPlateAllWorkspacesKeepsWorkspaceContext() async throws {
        URLProtocolMock.requestHandler = { request in
            XCTAssertTrue(["/api/v1/agenda/my-plate/tasks", "/api/v1/agenda/boards"].contains(request.url!.path))
            let components = try XCTUnwrap(URLComponents(url: try XCTUnwrap(request.url), resolvingAgainstBaseURL: false))
            let query = queryDictionary(components.queryItems)
            XCTAssertEqual(query["scope"], "all")
            XCTAssertEqual(query["workspaceId"], "5")
            XCTAssertEqual(query["pageSize"], "100")
            if request.url!.path.hasSuffix("/tasks") { XCTAssertEqual(query["query"], "launch") }
            else { XCTAssertNil(query["query"]) }
            let data = #"{"items":[],"nextCursor":null,"collectionVersion":"v1","totalCount":0}"#.data(using: .utf8)!
            return (HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!, data)
        }
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [URLProtocolMock.self]
        let client = KanbanAPIClient(
            baseURL: URL(string: "http://localhost:5002")!,
            authService: LocalDevAuthService(userName: "tester@kanbantasker.dev"),
            session: URLSession(configuration: configuration)
        )

        _ = try await client.getMyPlateAgenda(AgendaQuery(
            scope: .all,
            workspaceId: 5,
            date: nil,
            from: nil,
            to: nil,
            query: "launch",
            priority: nil,
            includeArchived: false
        ))
    }

    func testAgendaMyPlateAllWorkspacesBaseLoadOmitsLocalFilters() async throws {
        URLProtocolMock.requestHandler = { request in
            XCTAssertTrue(["/api/v1/agenda/my-plate/tasks", "/api/v1/agenda/boards"].contains(request.url!.path))
            let components = try XCTUnwrap(URLComponents(url: try XCTUnwrap(request.url), resolvingAgainstBaseURL: false))
            let query = queryDictionary(components.queryItems)
            XCTAssertEqual(query["scope"], "all")
            XCTAssertEqual(query["workspaceId"], "5")
            XCTAssertEqual(query["includeArchived"], "false")
            XCTAssertNil(query["query"])
            XCTAssertNil(query["priority"])
            XCTAssertEqual(query["pageSize"], "100")
            let data = #"{"items":[],"nextCursor":null,"collectionVersion":"v1","totalCount":0}"#.data(using: .utf8)!
            return (HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!, data)
        }
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [URLProtocolMock.self]
        let client = KanbanAPIClient(
            baseURL: URL(string: "http://localhost:5002")!,
            authService: LocalDevAuthService(userName: "tester@kanbantasker.dev"),
            session: URLSession(configuration: configuration)
        )

        _ = try await client.getMyPlateAgenda(AgendaQuery(
            scope: .all,
            workspaceId: 5,
            date: nil,
            from: nil,
            to: nil,
            query: nil,
            priority: nil,
            includeArchived: false
        ))
    }

    func testAgendaOmitsInvalidWorkspaceContext() async throws {
        URLProtocolMock.requestHandler = { request in
            XCTAssertTrue(["/api/v1/agenda/my-plate/tasks", "/api/v1/agenda/boards"].contains(request.url!.path))
            let components = try XCTUnwrap(URLComponents(url: try XCTUnwrap(request.url), resolvingAgainstBaseURL: false))
            let query = queryDictionary(components.queryItems)
            XCTAssertEqual(query["scope"], "all")
            XCTAssertNil(query["workspaceId"])
            let data = #"{"items":[],"nextCursor":null,"collectionVersion":"v1","totalCount":0}"#.data(using: .utf8)!
            return (HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!, data)
        }
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [URLProtocolMock.self]
        let client = KanbanAPIClient(
            baseURL: URL(string: "http://localhost:5002")!,
            authService: LocalDevAuthService(userName: "tester@kanbantasker.dev"),
            session: URLSession(configuration: configuration)
        )

        _ = try await client.getMyPlateAgenda(AgendaQuery(
            scope: .all,
            workspaceId: 0,
            date: nil,
            from: nil,
            to: nil,
            query: nil,
            priority: nil,
            includeArchived: false
        ))
    }

    func testAgendaCalendarUsesRangeQueryParamsAndDecodesContext() async throws {
        URLProtocolMock.requestHandler = { request in
            XCTAssertEqual(request.url?.path, "/api/v1/agenda/calendar/tasks")
            let components = try XCTUnwrap(URLComponents(url: try XCTUnwrap(request.url), resolvingAgainstBaseURL: false))
            let query = queryDictionary(components.queryItems)
            XCTAssertEqual(query["scope"], "all")
            XCTAssertEqual(query["workspaceId"], "5")
            XCTAssertNotNil(query["from"])
            XCTAssertNotNil(query["to"])
            XCTAssertEqual(query["pageSize"], "100")
            let data = """
            {
              "items": [
                {
                  "id": 23,
                  "boardId": 11,
                  "title": "Calendar task",
                  "description": "",
                  "category": "Scheduled",
                  "positionKey": 1000000,
                  "priority": "Normal",
                  "colorKey": "Normal",
                  "tags": "",
                  "dueAt": "2026-05-18T14:00:00Z",
                  "isArchived": false,
                  "steps": [],
                  "workspaceId": 8,
                  "workspaceName": "Operations",
                  "boardName": "Runbook",
                  "columnName": "Scheduled"
                }
              ], "nextCursor": null, "collectionVersion": "v1", "totalCount": 1
            }
            """.data(using: .utf8)!
            return (HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!, data)
        }
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [URLProtocolMock.self]
        let client = KanbanAPIClient(
            baseURL: URL(string: "http://localhost:5002")!,
            authService: LocalDevAuthService(userName: "tester@kanbantasker.dev"),
            session: URLSession(configuration: configuration)
        )

        let agenda = try await client.getCalendarAgenda(AgendaQuery(
            scope: .all,
            workspaceId: 5,
            date: nil,
            from: Date(timeIntervalSince1970: 0),
            to: Date(timeIntervalSince1970: 86_400),
            query: nil,
            priority: nil,
            includeArchived: nil
        ))

        XCTAssertEqual(agenda.tasks.first?.workspaceName, "Operations")
        XCTAssertEqual(agenda.tasks.first?.boardName, "Runbook")
        XCTAssertEqual(agenda.tasks.first?.columnName, "Scheduled")
    }

    func testHtmlErrorBodyIsSanitized() async throws {
        URLProtocolMock.requestHandler = { request in
            let data = """
            <!DOCTYPE html>
            <html>
              <body id="ngrok">
                <div data-payload="eyJzdHlsZSI6ImhpZGRlbi10b2tlbiJ9">ERR_NGROK_8012</div>
              </body>
            </html>
            """.data(using: .utf8)!
            return (HTTPURLResponse(url: request.url!, statusCode: 502, httpVersion: nil, headerFields: ["Content-Type": "text/html"])!, data)
        }
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [URLProtocolMock.self]
        let client = KanbanAPIClient(
            baseURL: URL(string: "http://localhost:5002")!,
            authService: LocalDevAuthService(userName: "tester@kanbantasker.dev"),
            session: URLSession(configuration: configuration)
        )

        do {
            _ = try await client.getBoards(workspaceId: 5)
            XCTFail("Expected sanitized backend unavailable error.")
        } catch let error as APIError {
            XCTAssertEqual(error.displayMessage, APIError.backendUnavailableMessage)
            XCTAssertFalse(error.localizedDescription.contains("<!DOCTYPE html>"))
            XCTAssertFalse(error.localizedDescription.contains("eyJ"))
            XCTAssertTrue(error.debugBody?.contains("[redacted-token]") ?? false)
        }
    }

    func testStructuredBackendDiagnosticsNeverBecomeCustomerCopy() async {
        URLProtocolMock.requestHandler = { request in
            let data = """
            {
              "title": "Request failed",
              "detail": "SQL failed because ClientSecret and refreshToken were rejected.",
              "status": 500,
              "traceId": "trace-safe-123"
            }
            """.data(using: .utf8)!
            return (HTTPURLResponse(url: request.url!, statusCode: 500, httpVersion: nil, headerFields: ["Content-Type": "application/problem+json"])!, data)
        }
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [URLProtocolMock.self]
        let client = KanbanAPIClient(
            baseURL: URL(string: "http://localhost:5002")!,
            authService: LocalDevAuthService(userName: "tester@kanbantasker.dev"),
            session: URLSession(configuration: configuration)
        )

        do {
            _ = try await client.getBoards(workspaceId: 5)
            XCTFail("Expected a safe API error.")
        } catch let error as APIError {
            let message = APIError.userFacingMessage(for: error)
            XCTAssertEqual(message, "The request could not be completed. Try again.")
            XCTAssertFalse(message.localizedCaseInsensitiveContains("sql"))
            XCTAssertFalse(message.localizedCaseInsensitiveContains("secret"))
            XCTAssertFalse(message.localizedCaseInsensitiveContains("token"))
            XCTAssertEqual(error.traceId, "trace-safe-123")
        } catch {
            XCTFail("Unexpected error: \(error)")
        }
    }

    func testUndecodableJSONAndSignedURLsNeverBecomeCustomerCopy() async {
        URLProtocolMock.requestHandler = { request in
            let data = #"{"message":"internal","refreshToken":"opaque-value","download":"https://storage.invalid/file?sig=secret"}"#.data(using: .utf8)!
            return (HTTPURLResponse(url: request.url!, statusCode: 500, httpVersion: nil, headerFields: ["Content-Type": "application/json"])!, data)
        }
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [URLProtocolMock.self]
        let client = KanbanAPIClient(
            baseURL: URL(string: "http://localhost:5002")!,
            authService: LocalDevAuthService(userName: "tester@kanbantasker.dev"),
            session: URLSession(configuration: configuration)
        )

        do {
            _ = try await client.getBoards(workspaceId: 5)
            XCTFail("Expected a safe API error.")
        } catch let error as APIError {
            XCTAssertEqual(
                APIError.userFacingMessage(for: error),
                "The request could not be completed. Try again."
            )
            XCTAssertFalse(error.displayMessage.contains("refreshToken"))
            XCTAssertFalse(error.displayMessage.contains("https://"))
            XCTAssertTrue(error.debugBody?.contains("[redacted-sensitive-field]") ?? false)
            XCTAssertTrue(error.debugBody?.contains("[redacted-url]") ?? false)
        } catch {
            XCTFail("Unexpected error: \(error)")
        }
    }

    func testWorkspaceRouteNotFoundShowsCustomerSafeMessage() async throws {
        URLProtocolMock.requestHandler = { request in
            let data = #"{"title":"Not Found","status":404}"#.data(using: .utf8)!
            return (HTTPURLResponse(url: request.url!, statusCode: 404, httpVersion: nil, headerFields: ["Content-Type": "application/problem+json"])!, data)
        }
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [URLProtocolMock.self]
        let client = KanbanAPIClient(
            baseURL: URL(string: "http://localhost:4001")!,
            authService: LocalDevAuthService(userName: "tester@kanbantasker.dev"),
            session: URLSession(configuration: configuration)
        )

        do {
            _ = try await client.getBoards(workspaceId: 5)
            XCTFail("Expected workspace route API error.")
        } catch let error as APIError {
            XCTAssertEqual(error.displayMessage, APIError.workspaceRouteMissingMessage)
            XCTAssertFalse(error.displayMessage.localizedCaseInsensitiveContains("restart"))
            XCTAssertFalse(error.displayMessage.localizedCaseInsensitiveContains("api"))
            XCTAssertFalse(error.displayMessage.localizedCaseInsensitiveContains(#"{"title":"Not Found""#))
            XCTAssertTrue(error.debugBody?.contains("path=api/v1/workspaces/5/boards") ?? false)
        }
    }

    func testKanbanRouteNotFoundShowsWrongBackendHint() async throws {
        URLProtocolMock.requestHandler = { request in
            let data = #"{"title":"Not Found","status":404}"#.data(using: .utf8)!
            return (HTTPURLResponse(url: request.url!, statusCode: 404, httpVersion: nil, headerFields: ["Content-Type": "application/problem+json"])!, data)
        }
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [URLProtocolMock.self]
        let client = KanbanAPIClient(
            baseURL: URL(string: "http://localhost:4001")!,
            authService: LocalDevAuthService(userName: "tester@kanbantasker.dev"),
            session: URLSession(configuration: configuration)
        )

        do {
            _ = try await client.getBillingStatus()
            XCTFail("Expected wrong-backend API error.")
        } catch let error as APIError {
            XCTAssertEqual(error.displayMessage, APIError.wrongBackendMessage)
            XCTAssertTrue(error.debugBody?.contains("path=api/v1/billing/status") ?? false)
        }
    }

    func testBackendErrorShapeIsDecodedForWorkspaceFailures() async throws {
        URLProtocolMock.requestHandler = { request in
            let data = #"{"error":"At least one workspace is required.","code":"last_workspace_required"}"#.data(using: .utf8)!
            return (HTTPURLResponse(url: request.url!, statusCode: 400, httpVersion: nil, headerFields: ["Content-Type": "application/json"])!, data)
        }
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [URLProtocolMock.self]
        let client = KanbanAPIClient(
            baseURL: URL(string: "http://localhost:5002")!,
            authService: LocalDevAuthService(userName: "tester@kanbantasker.dev"),
            session: URLSession(configuration: configuration)
        )

        do {
            try await client.archiveWorkspace(5)
            XCTFail("Expected backend-shaped API error.")
        } catch let error as APIError {
            XCTAssertEqual(error.displayMessage, "At least one workspace is required.")
            XCTAssertEqual(error.statusCode, 400)
            XCTAssertTrue(error.debugBody?.contains("path=api/v1/workspaces/5/archive") ?? false)
        }
    }

    func testWorkspaceAccessErrorShapeIsDetected() async throws {
        URLProtocolMock.requestHandler = { request in
            let data = #"{"error":"Subscribe to continue.","code":"workspace_access"}"#.data(using: .utf8)!
            return (HTTPURLResponse(url: request.url!, statusCode: 402, httpVersion: nil, headerFields: ["Content-Type": "application/json"])!, data)
        }
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [URLProtocolMock.self]
        let client = KanbanAPIClient(
            baseURL: URL(string: "http://localhost:5002")!,
            authService: LocalDevAuthService(userName: "tester@kanbantasker.dev"),
            session: URLSession(configuration: configuration)
        )

        do {
            _ = try await client.getWorkspaces()
            XCTFail("Expected workspace access error.")
        } catch let error as APIError {
            XCTAssertTrue(error.requiresWorkspaceAccess)
            XCTAssertEqual(error.statusCode, 402)
            XCTAssertEqual(error.displayMessage, "Subscribe to continue.")
            XCTAssertEqual(
                error.workspaceAccessDenial,
                .subscriptionRequired(message: expectedAccessDenial)
            )
        }
    }

    func testWorkspaceAccessProblemDetailsIsDetected() async throws {
        URLProtocolMock.requestHandler = { request in
            let data = """
            {
              "type": "https://kanbantasker.app/problems/workspace_access",
              "title": "Workspace access unavailable",
              "detail": "Workspace access is not available for this account.",
              "status": 402
            }
            """.data(using: .utf8)!
            return (HTTPURLResponse(url: request.url!, statusCode: 402, httpVersion: nil, headerFields: ["Content-Type": "application/problem+json"])!, data)
        }
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [URLProtocolMock.self]
        let client = KanbanAPIClient(
            baseURL: URL(string: "http://localhost:5002")!,
            authService: LocalDevAuthService(userName: "tester@kanbantasker.dev"),
            session: URLSession(configuration: configuration)
        )

        do {
            _ = try await client.getBoards(workspaceId: 5)
            XCTFail("Expected workspace access problem details.")
        } catch let error as APIError {
            XCTAssertTrue(error.requiresWorkspaceAccess)
            XCTAssertEqual(error.displayMessage, "Workspace access is not available for this account.")
            XCTAssertEqual(
                error.workspaceAccessDenial,
                .subscriptionRequired(message: expectedAccessDenial)
            )
        }
    }

    func testWorkspaceAccessCopyWithoutStructuredMetadataDoesNotCreateSubscriptionGate() {
        let error = APIError.requestFailed(
            402,
            "Workspace access is temporarily unavailable.",
            rawBody: #"{"detail":"Workspace access is temporarily unavailable."}"#,
            path: "api/v1/workspaces"
        )

        XCTAssertNil(error.workspaceAccessDenial)
        XCTAssertFalse(error.requiresWorkspaceAccess)
    }

    func testWorkspaceAccessUnavailableTopLevelMetadataProducesCustomerSafeIssue() async throws {
        URLProtocolMock.requestHandler = { request in
            let data = """
            {
              "error": "Billing failed because an internal service credential is missing.",
              "status": 402,
              "code": "billing_service_unavailable",
              "feature": "workspace_access",
              "billingState": "unavailable",
              "traceId": "billing-trace-1"
            }
            """.data(using: .utf8)!
            return (HTTPURLResponse(url: request.url!, statusCode: 402, httpVersion: nil, headerFields: ["Content-Type": "application/problem+json"])!, data)
        }
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [URLProtocolMock.self]
        let client = KanbanAPIClient(
            baseURL: URL(string: "http://localhost:5002")!,
            authService: LocalDevAuthService(userName: "tester@kanbantasker.dev"),
            session: URLSession(configuration: configuration)
        )

        do {
            _ = try await client.getWorkspaces()
            XCTFail("Expected workspace billing availability error.")
        } catch let error as APIError {
            let expectedIssue = BillingAvailabilityIssue(
                message: "Billing status is temporarily unavailable. Try again shortly.",
                statusCode: 402,
                code: "billing_service_unavailable",
                traceId: "billing-trace-1"
            )
            XCTAssertEqual(error.problemCode, "billing_service_unavailable")
            XCTAssertEqual(error.problemFeature, "workspace_access")
            XCTAssertEqual(error.problemBillingState, "unavailable")
            XCTAssertEqual(error.billingAvailabilityIssue, expectedIssue)
            XCTAssertEqual(error.workspaceAccessDenial, .billingUnavailable(expectedIssue))
            XCTAssertEqual(APIError.userFacingMessage(for: error), expectedIssue.message)
            XCTAssertFalse(expectedIssue.message.localizedCaseInsensitiveContains("credential"))
        }
    }

    func testWorkspaceAccessOutageCodeWithoutUnavailableStateRemainsSubscriptionRequired() {
        let error = APIError.requestFailed(
            402,
            "Internal Billing failure.",
            rawBody: """
            {
              "code": "billing_service_unavailable",
              "feature": "workspace_access"
            }
            """,
            path: "api/v1/workspaces"
        )

        XCTAssertEqual(
            error.workspaceAccessDenial,
            .subscriptionRequired(message: expectedAccessDenial)
        )
        XCTAssertTrue(error.requiresWorkspaceAccess)
    }

    func testWorkspaceAccessUnavailableNestedMetadataIsParsed() async throws {
        URLProtocolMock.requestHandler = { request in
            let data = """
            {
              "title": "Billing gateway failed",
              "detail": "Private upstream failure detail.",
              "status": 402,
              "extensions": {
                "code": "billing_service_auth_unavailable",
                "feature": "workspace_access",
                "billingState": "unavailable",
                "traceId": "billing-trace-2"
              }
            }
            """.data(using: .utf8)!
            return (HTTPURLResponse(url: request.url!, statusCode: 402, httpVersion: nil, headerFields: ["Content-Type": "application/problem+json"])!, data)
        }
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [URLProtocolMock.self]
        let client = KanbanAPIClient(
            baseURL: URL(string: "http://localhost:5002")!,
            authService: LocalDevAuthService(userName: "tester@kanbantasker.dev"),
            session: URLSession(configuration: configuration)
        )

        do {
            _ = try await client.getBoards(workspaceId: 5)
            XCTFail("Expected nested workspace billing availability error.")
        } catch let error as APIError {
            let expectedIssue = BillingAvailabilityIssue(
                message: "Billing status is temporarily unavailable. Try again shortly.",
                statusCode: 402,
                code: "billing_service_auth_unavailable",
                traceId: "billing-trace-2"
            )
            XCTAssertEqual(error.problemCode, "billing_service_auth_unavailable")
            XCTAssertEqual(error.problemFeature, "workspace_access")
            XCTAssertEqual(error.problemBillingState, "unavailable")
            XCTAssertEqual(error.workspaceAccessDenial, .billingUnavailable(expectedIssue))
        }
    }

    func testRecognizedBillingServiceUnavailableProblemProducesSafeAvailabilityIssue() async throws {
        URLProtocolMock.requestHandler = { request in
            let data = """
            {
              "title": "Billing configuration is incomplete.",
              "detail": "Billing is enabled, but Billing:ClientSecret is missing.",
              "status": 503,
              "extensions": {
                "code": "billing_configuration_missing",
                "billingState": "unavailable",
                "traceId": "billing-trace-3"
              }
            }
            """.data(using: .utf8)!
            return (HTTPURLResponse(url: request.url!, statusCode: 503, httpVersion: nil, headerFields: ["Content-Type": "application/problem+json"])!, data)
        }
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [URLProtocolMock.self]
        let client = KanbanAPIClient(
            baseURL: URL(string: "http://localhost:5002")!,
            authService: LocalDevAuthService(userName: "tester@kanbantasker.dev"),
            session: URLSession(configuration: configuration)
        )

        do {
            _ = try await client.getBillingOverview()
            XCTFail("Expected billing availability error.")
        } catch let error as APIError {
            let issue = try XCTUnwrap(error.billingAvailabilityIssue)
            XCTAssertEqual(issue.statusCode, 503)
            XCTAssertEqual(issue.code, "billing_configuration_missing")
            XCTAssertEqual(issue.traceId, "billing-trace-3")
            XCTAssertEqual(issue.message, "Billing status is temporarily unavailable. Try again shortly.")
            XCTAssertNil(error.workspaceAccessDenial)
            XCTAssertFalse(error.requiresWorkspaceAccess)
            XCTAssertFalse(APIError.userFacingMessage(for: error).contains("ClientSecret"))
        }
    }

    func testKnownBillingOutageCodesProduceSafeAvailabilityIssues() {
        let outageCodes = [
            "billing_service_unavailable",
            "billing_service_auth_unavailable",
            "billing_request_timeout",
            "billing_catalog_incomplete",
            "billing_configuration_missing",
            "billing_unavailable"
        ]

        for code in outageCodes {
            let error = APIError.requestFailed(
                code == "billing_request_timeout" ? 504 : 503,
                "Internal billing detail for \(code).",
                rawBody: #"{"code":"\#(code)"}"#,
                path: "api/v1/billing/overview"
            )

            let issue = error.billingAvailabilityIssue
            XCTAssertEqual(issue?.code, code)
            XCTAssertEqual(issue?.statusCode, code == "billing_request_timeout" ? 504 : 503)
            XCTAssertFalse(issue?.message.localizedCaseInsensitiveContains("internal") == true)
            XCTAssertNil(error.workspaceAccessDenial)
        }
    }

    func testUnknownBillingOverviewFailureIsNotPromotedWithoutAvailabilityMetadata() {
        let error = APIError.requestFailed(
            503,
            "Unknown upstream failure.",
            rawBody: #"{"code":"unexpected_gateway_failure"}"#,
            path: "api/v1/billing/overview"
        )

        XCTAssertNil(error.billingAvailabilityIssue)
        XCTAssertNil(error.workspaceAccessDenial)
        XCTAssertFalse(error.requiresWorkspaceAccess)
    }

    func testNotificationEndpointRoutesAndPayloads() async throws {
        var call = 0
        URLProtocolMock.requestHandler = { request in
            call += 1
            switch call {
            case 1:
                XCTAssertEqual(request.url?.path, "/api/v1/notifications/push/config")
                XCTAssertEqual(request.httpMethod, "GET")
                let data = """
                {
                  "webPushEnabled": true,
                  "webPushPublicKey": "web-key",
                  "serviceWorkerPath": "/sw.js",
                  "apnsEnabled": true
                }
                """.data(using: .utf8)!
                return (HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!, data)
            case 2:
                XCTAssertEqual(request.url?.path, "/api/v1/notifications/push/endpoints")
                XCTAssertEqual(request.httpMethod, "POST")
                let body = try XCTUnwrap(requestBody(request))
                let payload = try XCTUnwrap(JSONSerialization.jsonObject(with: body) as? [String: Any])
                XCTAssertEqual(payload["provider"] as? String, "apns")
                XCTAssertEqual(payload["deviceType"] as? String, "ios")
                XCTAssertEqual(payload["deviceId"] as? String, "device-1")
                XCTAssertEqual(payload["token"] as? String, "000fff")
                XCTAssertNil(payload["subscriptionJson"] as? String)
                let metadata = try XCTUnwrap(payload["metadata"] as? [String: String])
                XCTAssertEqual(metadata["bundleId"], "com.johnsontech.kanbantasker")
                XCTAssertEqual(metadata["environment"], "sandbox")
                let data = """
                {
                  "id": 42,
                  "provider": "apns",
                  "deviceType": "ios",
                  "deviceId": "device-1",
                  "status": "active",
                  "createdAt": "2026-06-20T12:00:00Z",
                  "updatedAt": "2026-06-20T12:01:00Z",
                  "lastDeliveryAt": null,
                  "lastFailureAt": null
                }
                """.data(using: .utf8)!
                return (HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!, data)
            case 3:
                XCTAssertEqual(request.url?.path, "/api/v1/notifications/push/endpoints/unregister")
                XCTAssertEqual(request.httpMethod, "POST")
                let body = try XCTUnwrap(requestBody(request))
                let payload = try XCTUnwrap(JSONSerialization.jsonObject(with: body) as? [String: Any])
                XCTAssertEqual(payload["provider"] as? String, "apns")
                XCTAssertEqual(payload["deviceId"] as? String, "device-1")
                return (HTTPURLResponse(url: request.url!, statusCode: 204, httpVersion: nil, headerFields: nil)!, Data())
            case 4:
                XCTAssertEqual(request.url?.path, "/api/v1/notifications/push/endpoints/42")
                XCTAssertEqual(request.httpMethod, "DELETE")
                return (HTTPURLResponse(url: request.url!, statusCode: 204, httpVersion: nil, headerFields: nil)!, Data())
            default:
                XCTFail("Unexpected notification API request")
                return (HTTPURLResponse(url: request.url!, statusCode: 500, httpVersion: nil, headerFields: nil)!, Data())
            }
        }
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [URLProtocolMock.self]
        let client = KanbanAPIClient(
            baseURL: URL(string: "http://localhost:5002")!,
            authService: LocalDevAuthService(userName: "tester@kanbantasker.dev"),
            session: URLSession(configuration: configuration)
        )

        let config = try await client.getNotificationPushConfig()
        XCTAssertTrue(config.apnsEnabled)
        let endpoint = try await client.registerNotificationPushEndpoint(
            RegisterNotificationPushEndpointRequest(
                provider: "apns",
                deviceType: "ios",
                deviceId: "device-1",
                token: "000fff",
                subscriptionJson: nil,
                userAgent: nil,
                metadata: [
                    "bundleId": "com.johnsontech.kanbantasker",
                    "environment": "sandbox"
                ]
            )
        )
        XCTAssertEqual(endpoint.id, 42)
        try await client.unregisterNotificationPushEndpoint(
            UnregisterNotificationPushEndpointRequest(provider: "apns", deviceId: "device-1")
        )
        try await client.deleteNotificationPushEndpoint(42)
        XCTAssertEqual(call, 4)
    }

    func testNotificationPreferencesRoutesAndPayload() async throws {
        var call = 0
        URLProtocolMock.requestHandler = { request in
            call += 1
            switch call {
            case 1:
                XCTAssertEqual(request.url?.path, "/api/v1/notifications/preferences")
                XCTAssertEqual(request.httpMethod, "GET")
                let data = """
                {
                  "dueRemindersPushEnabled": false,
                  "updatedAt": "2026-06-20T12:00:00Z"
                }
                """.data(using: .utf8)!
                return (HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!, data)
            case 2:
                XCTAssertEqual(request.url?.path, "/api/v1/notifications/preferences")
                XCTAssertEqual(request.httpMethod, "PATCH")
                let body = try XCTUnwrap(requestBody(request))
                let payload = try XCTUnwrap(JSONSerialization.jsonObject(with: body) as? [String: Any])
                XCTAssertEqual(payload["dueRemindersPushEnabled"] as? Bool, true)
                let data = """
                {
                  "dueRemindersPushEnabled": true,
                  "updatedAt": "2026-06-20T12:01:00Z"
                }
                """.data(using: .utf8)!
                return (HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!, data)
            default:
                XCTFail("Unexpected notification preferences request")
                return (HTTPURLResponse(url: request.url!, statusCode: 500, httpVersion: nil, headerFields: nil)!, Data())
            }
        }
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [URLProtocolMock.self]
        let client = KanbanAPIClient(
            baseURL: URL(string: "http://localhost:5002")!,
            authService: LocalDevAuthService(userName: "tester@kanbantasker.dev"),
            session: URLSession(configuration: configuration)
        )

        let initial = try await client.getNotificationPreferences()
        XCTAssertFalse(initial.dueRemindersPushEnabled)
        let updated = try await client.updateNotificationPreferences(
            UpdateNotificationPreferencesRequest(dueRemindersPushEnabled: true)
        )
        XCTAssertTrue(updated.dueRemindersPushEnabled)
        XCTAssertEqual(call, 2)
    }
    func testActiveAnnouncementsDecodeAndUseExpectedPath() async throws {
        URLProtocolMock.requestHandler = { request in
            XCTAssertEqual(request.url?.path, "/api/v1/announcements/active")
            XCTAssertEqual(request.httpMethod, "GET")
            let data = """
            [
              {
                "id": 123,
                "title": "Maintenance tonight",
                "body": "Kanban may be briefly unavailable.",
                "severity": "warning",
                "placement": "banner",
                "audience": "all",
                "startsAt": "2026-07-07T12:00:00Z",
                "endsAt": null,
                "dismissible": true,
                "actionText": "Follow updates",
                "actionUrl": "https://x.com/KanbanTasker",
                "createdAt": "2026-07-07T11:55:00Z",
                "updatedAt": "2026-07-07T11:56:00Z"
              },
              {
                "id": 124,
                "title": "Unknown style",
                "body": "Uses fallback info styling.",
                "severity": "something-new",
                "placement": "banner",
                "audience": "personal",
                "startsAt": "2026-07-07T12:01:00Z",
                "dismissible": false,
                "createdAt": "2026-07-07T12:01:00Z"
              }
            ]
            """.data(using: .utf8)!
            return (HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!, data)
        }
        let client = apiClientWithMockSession()

        let announcements = try await client.getActiveAnnouncements()

        XCTAssertEqual(announcements.count, 2)
        XCTAssertEqual(announcements[0].id, 123)
        XCTAssertEqual(announcements[0].normalizedSeverity, .warning)
        XCTAssertEqual(announcements[0].actionURL?.absoluteString, "https://x.com/KanbanTasker")
        XCTAssertEqual(announcements[1].normalizedSeverity, .info)
        XCTAssertFalse(announcements[1].dismissible)
    }

    func testDismissAnnouncementUsesExpectedPath() async throws {
        URLProtocolMock.requestHandler = { request in
            XCTAssertEqual(request.url?.path, "/api/v1/announcements/987/dismiss")
            XCTAssertEqual(request.httpMethod, "POST")
            return (HTTPURLResponse(url: request.url!, statusCode: 204, httpVersion: nil, headerFields: nil)!, Data())
        }
        let client = apiClientWithMockSession()

        try await client.dismissAnnouncement(987)
    }

    func testSubmitFeedbackPostsExpectedBodyAndDecodesResponse() async throws {
        URLProtocolMock.requestHandler = { request in
            XCTAssertEqual(request.url?.path, "/api/v1/feedback")
            XCTAssertEqual(request.httpMethod, "POST")

            let body = try XCTUnwrap(requestBody(request))
            let json = try XCTUnwrap(JSONSerialization.jsonObject(with: body) as? [String: Any])
            XCTAssertEqual(json["category"] as? String, "bug")
            XCTAssertEqual(json["message"] as? String, "The thing I tapped did not save.")
            XCTAssertEqual(json["canContact"] as? Bool, true)
            XCTAssertEqual(json["workspaceId"] as? Int, 5)
            XCTAssertEqual(json["clientKind"] as? String, "ios")
            XCTAssertEqual(json["appVersion"] as? String, "1.0 (7)")
            XCTAssertEqual(json["pageOrView"] as? String, "settings")
            XCTAssertEqual(json["osOrBrowser"] as? String, "iOS test")

            let data = """
            {
              "id": 42,
              "userProfileId": 9,
              "workspaceId": 5,
              "category": "bug",
              "message": "The thing I tapped did not save.",
              "canContact": true,
              "contactEmail": "alex@example.com",
              "displayName": "Alex",
              "clientKind": "ios",
              "appVersion": "1.0 (7)",
              "pageOrView": "settings",
              "osOrBrowser": "iOS test",
              "planCode": "personal",
              "status": "new",
              "metadataJson": null,
              "createdAt": "2026-07-07T12:00:00Z",
              "updatedAt": "2026-07-07T12:00:00Z"
            }
            """.data(using: .utf8)!
            return (HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!, data)
        }
        let client = apiClientWithMockSession()

        let feedback = try await client.submitFeedback(
            SubmitUserFeedbackRequest(
                category: "bug",
                message: "The thing I tapped did not save.",
                canContact: true,
                workspaceId: 5,
                clientKind: "ios",
                appVersion: "1.0 (7)",
                pageOrView: "settings",
                osOrBrowser: "iOS test"
            )
        )

        XCTAssertEqual(feedback.id, 42)
        XCTAssertEqual(feedback.status, "new")
        XCTAssertEqual(feedback.contactEmail, "alex@example.com")
    }

    func testSubmitFeedbackOmitsInvalidWorkspaceId() async throws {
        URLProtocolMock.requestHandler = { request in
            let body = try XCTUnwrap(requestBody(request))
            let json = try XCTUnwrap(JSONSerialization.jsonObject(with: body) as? [String: Any])
            XCTAssertNil(json["workspaceId"])

            let data = """
            {
              "id": 43,
              "userProfileId": 9,
              "workspaceId": null,
              "category": "other",
              "message": "Thanks.",
              "canContact": false,
              "status": "new",
              "createdAt": "2026-07-07T12:00:00Z",
              "updatedAt": "2026-07-07T12:00:00Z"
            }
            """.data(using: .utf8)!
            return (HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!, data)
        }
        let client = apiClientWithMockSession()

        _ = try await client.submitFeedback(
            SubmitUserFeedbackRequest(
                category: UserFeedbackCategory.other.rawValue,
                message: "Thanks.",
                canContact: false,
                workspaceId: FeedbackClientMetadata.workspaceId(0),
                clientKind: "ios",
                appVersion: "1.0",
                pageOrView: "settings",
                osOrBrowser: "iOS test"
            )
        )
    }

    func testFeedbackCategoryValuesAndValidationMatchBackendContract() {
        XCTAssertEqual(UserFeedbackCategory.allCases.map(\.rawValue), [
            "bug",
            "feature_request",
            "billing_account",
            "question_help",
            "other"
        ])

        XCTAssertEqual(
            FeedbackClientMetadata.validate(message: "   ").message,
            "Write a short message before sending feedback."
        )
        XCTAssertEqual(
            FeedbackClientMetadata.validate(message: String(repeating: "x", count: 8_001)).message,
            "Feedback must be 8,000 characters or fewer."
        )
        XCTAssertTrue(FeedbackClientMetadata.validate(message: "Useful note").isValid)
        for blank in ["", " ", "\n\t \r\n"] {
            XCTAssertFalse(FeedbackClientMetadata.validate(message: blank).isValid,
                "The Send control and submission guard must both reject blank text")
        }
        XCTAssertTrue(FeedbackClientMetadata.validate(message: "\n Useful note \t").isValid)
        XCTAssertTrue(FeedbackClientMetadata.validate(message: String(repeating: "x", count: 8_000)).isValid)
        XCTAssertEqual(FeedbackClientMetadata.workspaceId(-1), nil)
        XCTAssertEqual(FeedbackClientMetadata.workspaceId(8), 8)
    }

    func testFeedbackScreenshotConfigUsesExpectedRouteAndDecodesLimits() async throws {
        URLProtocolMock.requestHandler = { request in
            XCTAssertEqual(request.url?.path, "/api/v1/feedback/config")
            XCTAssertEqual(request.httpMethod, "GET")
            let data = """
            {
              "enabled": true,
              "available": true,
              "maxImages": 3,
              "maxImageSizeBytes": 5242880,
              "maxTotalSizeBytes": 15728640,
              "acceptedContentTypes": ["image/png", "image/jpeg", "image/webp"]
            }
            """.data(using: .utf8)!
            return (HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!, data)
        }

        let config = try await apiClientWithMockSession().getFeedbackScreenshotConfig()

        XCTAssertTrue(config.supportsUploads)
        XCTAssertEqual(config.effectiveMaxImages, 3)
        XCTAssertEqual(config.effectiveMaxImageSizeBytes, 5 * 1_024 * 1_024)
        XCTAssertEqual(config.effectiveMaxTotalSizeBytes, 15 * 1_024 * 1_024)
        XCTAssertEqual(config.effectiveAcceptedContentTypes, ["image/png", "image/jpeg", "image/webp"])
    }

    func testCreateFeedbackSubmissionPostsDescriptorsAndDecodesUploadSessions() async throws {
        let submissionId = UUID(uuidString: "11111111-1111-1111-1111-111111111111")!
        let attachmentId = UUID(uuidString: "22222222-2222-2222-2222-222222222222")!
        URLProtocolMock.requestHandler = { request in
            XCTAssertEqual(request.url?.path, "/api/v1/feedback/submissions")
            XCTAssertEqual(request.httpMethod, "POST")
            let body = try XCTUnwrap(requestBody(request))
            let json = try XCTUnwrap(JSONSerialization.jsonObject(with: body) as? [String: Any])
            XCTAssertEqual(json["category"] as? String, "bug")
            XCTAssertEqual(json["message"] as? String, "The layout is clipped.")
            XCTAssertEqual(json["canContact"] as? Bool, true)
            XCTAssertEqual(json["workspaceId"] as? Int, 5)
            XCTAssertEqual(json["clientSubmissionId"] as? String, submissionId.uuidString)
            let screenshots = try XCTUnwrap(json["screenshots"] as? [[String: Any]])
            XCTAssertEqual(screenshots.count, 1)
            XCTAssertEqual(screenshots[0]["clientAttachmentId"] as? String, attachmentId.uuidString)
            XCTAssertEqual(screenshots[0]["displayOrder"] as? Int, 1)
            XCTAssertEqual(screenshots[0]["fileName"] as? String, "layout.png")
            XCTAssertEqual(screenshots[0]["contentType"] as? String, "image/png")
            XCTAssertEqual(screenshots[0]["sizeBytes"] as? Int, 1234)
            XCTAssertEqual(screenshots[0]["sha256"] as? String, "abc123")

            let data = """
            {
              "feedbackId": 77,
              "clientSubmissionId": "\(submissionId.uuidString)",
              "submissionState": "pending_upload",
              "uploads": [
                {
                  "attachmentId": 88,
                  "clientAttachmentId": "\(attachmentId.uuidString)",
                  "displayOrder": 1,
                  "fileName": "layout.png",
                  "uploadUrl": "https://storage.example.test/feedback/layout.png?sas=1",
                  "expiresAt": "2026-07-19T12:00:00Z",
                  "requiredHeaders": { "x-ms-blob-type": "BlockBlob" }
                }
              ]
            }
            """.data(using: .utf8)!
            return (HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!, data)
        }

        let submission = try await apiClientWithMockSession().createFeedbackSubmission(
            CreateFeedbackSubmissionRequest(
                category: "bug",
                message: "The layout is clipped.",
                canContact: true,
                workspaceId: 5,
                clientKind: "ios",
                appVersion: "1.0 (1)",
                pageOrView: "settings",
                osOrBrowser: "iOS test",
                clientSubmissionId: submissionId,
                screenshots: [
                    FeedbackScreenshotDescriptor(
                        clientAttachmentId: attachmentId,
                        displayOrder: 1,
                        fileName: "layout.png",
                        contentType: "image/png",
                        sizeBytes: 1234,
                        sha256: "abc123"
                    )
                ]
            )
        )

        XCTAssertEqual(submission.feedbackId, 77)
        XCTAssertEqual(submission.clientSubmissionId, submissionId)
        XCTAssertEqual(submission.uploads.first?.clientAttachmentId, attachmentId)
        XCTAssertEqual(submission.uploads.first?.requiredHeaders["x-ms-blob-type"], "BlockBlob")
    }

    func testCompleteAndCancelFeedbackSubmissionUseExpectedRoutes() async throws {
        let attachmentId = UUID(uuidString: "33333333-3333-3333-3333-333333333333")!
        var call = 0
        URLProtocolMock.requestHandler = { request in
            call += 1
            if call == 1 {
                XCTAssertEqual(request.url?.path, "/api/v1/feedback/77/complete")
                XCTAssertEqual(request.httpMethod, "POST")
                let data = """
                {
                  "id": 77,
                  "userProfileId": 9,
                  "workspaceId": 5,
                  "category": "bug",
                  "message": "The layout is clipped.",
                  "canContact": true,
                  "status": "new",
                  "submissionState": "completed",
                  "attachments": [
                    {
                      "id": 88,
                      "clientAttachmentId": "\(attachmentId.uuidString)",
                      "displayOrder": 0,
                      "fileName": "layout.png",
                      "contentType": "image/png",
                      "sizeBytes": 1234,
                      "width": 1170,
                      "height": 2532,
                      "uploadState": "completed",
                      "retentionExpiresAt": "2026-08-18T12:00:00Z",
                      "expiredAt": null
                    }
                  ],
                  "createdAt": "2026-07-19T12:00:00Z",
                  "updatedAt": "2026-07-19T12:00:00Z"
                }
                """.data(using: .utf8)!
                return (HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!, data)
            }

            XCTAssertEqual(request.url?.path, "/api/v1/feedback/77/cancel")
            XCTAssertEqual(request.httpMethod, "POST")
            return (HTTPURLResponse(url: request.url!, statusCode: 204, httpVersion: nil, headerFields: nil)!, Data())
        }
        let client = apiClientWithMockSession()

        let feedback = try await client.completeFeedbackSubmission(77)
        try await client.cancelFeedbackSubmission(77)

        XCTAssertEqual(feedback.submissionState, "completed")
        XCTAssertEqual(feedback.attachments?.first?.clientAttachmentId, attachmentId)
        XCTAssertEqual(feedback.attachments?.first?.width, 1170)
        XCTAssertEqual(call, 2)
    }

    func testFeedbackCoordinatorRetriesTextOnlySubmissionWithStableIdentity() async throws {
        var call = 0
        var submissionIds: [String] = []
        URLProtocolMock.requestHandler = { request in
            call += 1
            switch call {
            case 1, 2:
                XCTAssertEqual(request.url?.path, "/api/v1/feedback/submissions")
                XCTAssertEqual(request.httpMethod, "POST")
                let body = try XCTUnwrap(requestBody(request))
                let payload = try XCTUnwrap(JSONSerialization.jsonObject(with: body) as? [String: Any])
                submissionIds.append(try XCTUnwrap(payload["clientSubmissionId"] as? String))
                XCTAssertEqual((payload["screenshots"] as? [Any])?.count, 0)

                if call == 1 {
                    let data = """
                    { "title": "Unavailable", "status": 503, "detail": "Try again later." }
                    """.data(using: .utf8)!
                    return (HTTPURLResponse(url: request.url!, statusCode: 503, httpVersion: nil, headerFields: nil)!, data)
                }

                let data = """
                {
                  "feedbackId": 91,
                  "clientSubmissionId": "\(submissionIds[1])",
                  "submissionState": "pending_upload",
                  "uploads": []
                }
                """.data(using: .utf8)!
                return (HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!, data)
            case 3:
                XCTAssertEqual(request.url?.path, "/api/v1/feedback/91/complete")
                XCTAssertEqual(request.httpMethod, "POST")
                let data = """
                {
                  "id": 91,
                  "userProfileId": 9,
                  "workspaceId": null,
                  "category": "other",
                  "message": "Text-only feedback",
                  "canContact": false,
                  "status": "new",
                  "submissionState": "completed",
                  "attachments": [],
                  "createdAt": "2026-07-19T12:00:00Z",
                  "updatedAt": "2026-07-19T12:00:00Z"
                }
                """.data(using: .utf8)!
                return (HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!, data)
            default:
                XCTFail("Unexpected feedback request")
                return (HTTPURLResponse(url: request.url!, statusCode: 500, httpVersion: nil, headerFields: nil)!, Data())
            }
        }

        let coordinator = FeedbackSubmissionCoordinator(api: apiClientWithMockSession())
        let request = SubmitUserFeedbackRequest(
            category: "other",
            message: "Text-only feedback",
            canContact: false,
            workspaceId: nil,
            clientKind: "ios",
            appVersion: "1.0 (1)",
            pageOrView: "settings",
            osOrBrowser: "iOS test"
        )

        do {
            _ = try await coordinator.submit(baseRequest: request)
            XCTFail("Expected the first staged submission to fail")
        } catch {
            XCTAssertFalse(coordinator.phase.isWorking)
        }

        let feedback = try await coordinator.submit(baseRequest: request)

        XCTAssertEqual(submissionIds.count, 2)
        XCTAssertEqual(submissionIds[0], submissionIds[1])
        XCTAssertEqual(feedback.id, 91)
        XCTAssertEqual(feedback.attachments, [])
        XCTAssertEqual(call, 3)
    }

    func testAnnouncementStoreRefreshAndDismissal() async throws {
        var call = 0
        URLProtocolMock.requestHandler = { request in
            call += 1
            switch call {
            case 1:
                XCTAssertEqual(request.url?.path, "/api/v1/announcements/active")
                let data = """
                [
                  {
                    "id": 10,
                    "title": "Launch note",
                    "body": "Thanks for testing.",
                    "severity": "info",
                    "placement": "banner",
                    "audience": "all",
                    "startsAt": "2026-07-07T12:00:00Z",
                    "dismissible": true,
                    "createdAt": "2026-07-07T12:00:00Z"
                  }
                ]
                """.data(using: .utf8)!
                return (HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!, data)
            case 2:
                XCTAssertEqual(request.url?.path, "/api/v1/announcements/10/dismiss")
                XCTAssertEqual(request.httpMethod, "POST")
                return (HTTPURLResponse(url: request.url!, statusCode: 204, httpVersion: nil, headerFields: nil)!, Data())
            default:
                XCTFail("Unexpected announcement request")
                return (HTTPURLResponse(url: request.url!, statusCode: 500, httpVersion: nil, headerFields: nil)!, Data())
            }
        }
        let store = AnnouncementStore()
        store.configure(api: apiClientWithMockSession())

        await store.refresh(isSignedIn: true)
        XCTAssertEqual(store.currentAnnouncement?.title, "Launch note")

        let announcement = try XCTUnwrap(store.currentAnnouncement)
        await store.dismiss(announcement)

        XCTAssertNil(store.currentAnnouncement)
        XCTAssertNil(store.dismissalMessage)
        XCTAssertEqual(call, 2)
    }

    func testAnnouncementStoreSkipsSignedOutAndHidesFetchFailures() async throws {
        let requests = LockedStringArray()
        URLProtocolMock.requestHandler = { request in
            XCTFail("Signed-out refresh should not call \(request.url?.path ?? "")")
            return (HTTPURLResponse(url: request.url!, statusCode: 500, httpVersion: nil, headerFields: nil)!, Data())
        }
        let store = AnnouncementStore()
        store.configure(api: apiClientWithMockSession())

        await store.refresh(isSignedIn: false)

        XCTAssertNil(store.currentAnnouncement)
        XCTAssertNil(store.dismissalMessage)

        URLProtocolMock.requestHandler = { request in
            XCTAssertEqual(request.url?.path, "/api/v1/announcements/active")
            requests.append(request.url!.path)
            let data = "<html>Not found</html>".data(using: .utf8)!
            return (HTTPURLResponse(url: request.url!, statusCode: 404, httpVersion: nil, headerFields: nil)!, data)
        }

        store.configure(api: apiClientWithMockSession())
        await store.refresh(isSignedIn: true)

        XCTAssertEqual(requests.snapshot, ["/api/v1/announcements/active"])
        XCTAssertNil(store.currentAnnouncement)
        XCTAssertNil(store.dismissalMessage)
    }

    func testAnnouncementStoreDismissFailureShowsSafeMessage() async throws {
        var call = 0
        URLProtocolMock.requestHandler = { request in
            call += 1
            switch call {
            case 1:
                let data = """
                [
                  {
                    "id": 10,
                    "title": "Launch note",
                    "body": "Thanks for testing.",
                    "severity": "info",
                    "placement": "banner",
                    "audience": "all",
                    "startsAt": "2026-07-07T12:00:00Z",
                    "dismissible": true,
                    "createdAt": "2026-07-07T12:00:00Z"
                  }
                ]
                """.data(using: .utf8)!
                return (HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!, data)
            case 2:
                XCTAssertEqual(request.url?.path, "/api/v1/announcements/10/dismiss")
                let data = "<html>Down</html>".data(using: .utf8)!
                return (HTTPURLResponse(url: request.url!, statusCode: 503, httpVersion: nil, headerFields: nil)!, data)
            default:
                XCTFail("Unexpected announcement request")
                return (HTTPURLResponse(url: request.url!, statusCode: 500, httpVersion: nil, headerFields: nil)!, Data())
            }
        }
        let store = AnnouncementStore()
        store.configure(api: apiClientWithMockSession())

        await store.refresh(isSignedIn: true)
        let announcement = try XCTUnwrap(store.currentAnnouncement)

        await store.dismiss(announcement)

        XCTAssertNil(store.currentAnnouncement)
        XCTAssertEqual(store.dismissalMessage, "Could not dismiss announcement. It may reappear later.")
    }

    private func apiClientWithMockSession() -> KanbanAPIClient {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [URLProtocolMock.self]
        return KanbanAPIClient(
            baseURL: URL(string: "http://localhost:5002")!,
            authService: LocalDevAuthService(userName: "tester@kanbantasker.dev"),
            session: URLSession(configuration: configuration)
        )
    }
}

nonisolated func requestBody(_ request: URLRequest) -> Data? {
    if let httpBody = request.httpBody {
        return httpBody
    }
    guard let stream = request.httpBodyStream else {
        return nil
    }
    stream.open()
    defer { stream.close() }
    var data = Data()
    var buffer = [UInt8](repeating: 0, count: 1024)
    while stream.hasBytesAvailable {
        let count = stream.read(&buffer, maxLength: buffer.count)
        if count <= 0 {
            break
        }
        data.append(buffer, count: count)
    }
    return data
}

private func queryDictionary(_ items: [URLQueryItem]?) -> [String: String] {
    var result: [String: String] = [:]
    for item in items ?? [] {
        result[item.name] = item.value ?? ""
    }
    return result
}

private func aiConversationDetailJSON(id: Int64) -> Data {
    """
    {
      "id": \(id),
      "workspaceId": 5,
      "boardId": 7,
      "title": "Plan launch",
      "createdAt": "2026-07-07T12:00:00Z",
      "updatedAt": "2026-07-07T12:00:00Z",
      "lastMessageAt": "2026-07-07T12:00:00Z",
      "messages": []
    }
    """.data(using: .utf8)!
}

private func aiConversationSendJSON(id: Int64) -> Data {
    """
    {
      "conversation": {
        "id": \(id),
        "workspaceId": 5,
        "boardId": 7,
        "title": "What is due today?",
        "createdAt": "2026-07-07T12:00:00Z",
        "updatedAt": "2026-07-07T12:01:00Z",
        "lastMessageAt": "2026-07-07T12:01:00Z",
        "messages": [
          {
            "id": 21,
            "conversationId": \(id),
            "role": "user",
            "content": "What is due today?",
            "createdAt": "2026-07-07T12:00:30Z",
            "actions": []
          },
          {
            "id": 22,
            "conversationId": \(id),
            "role": "assistant",
            "content": "Nothing is due today.",
            "createdAt": "2026-07-07T12:01:00Z",
            "chargedCredits": 10,
            "actions": [
              {
                "id": 42,
                "conversationMessageId": 22,
                "name": "search_tasks",
                "description": "Search tasks",
                "arguments": { "query": "due today" },
                "status": "pending",
                "resultContent": null,
                "success": null,
                "isAutoApplied": true,
                "createdAt": "2026-07-07T12:01:00Z",
                "appliedAt": null
              }
            ]
          }
        ]
      },
      "userMessage": {
        "id": 21,
        "conversationId": \(id),
        "role": "user",
        "content": "What is due today?",
        "createdAt": "2026-07-07T12:00:30Z",
        "actions": []
      },
      "assistantMessage": {
        "id": 22,
        "conversationId": \(id),
        "role": "assistant",
        "content": "Nothing is due today.",
        "createdAt": "2026-07-07T12:01:00Z",
        "chargedCredits": 10,
        "actions": []
      }
    }
    """.data(using: .utf8)!
}

private func aiConversationActionResponseJSON() -> Data {
    """
    {
      "action": {
        "id": 42,
        "conversationMessageId": 22,
        "name": "search_tasks",
        "description": "Search tasks",
        "arguments": { "query": "due today" },
        "status": "applied",
        "resultContent": "Found tasks.",
        "success": true,
        "isAutoApplied": true,
        "createdAt": "2026-07-07T12:01:00Z",
        "appliedAt": "2026-07-07T12:01:02Z"
      },
      "result": {
        "success": true,
        "content": "Found tasks.",
        "data": null
      }
    }
    """.data(using: .utf8)!
}

private func workspaceResponseData() -> Data {
    """
    {
      "id": 5,
      "name": "Client Work",
      "description": "Launch projects",
      "slug": "client-work",
      "role": "Owner",
      "createdAt": "2026-05-18T12:00:00Z",
      "archivedAt": null,
      "boardCount": 3,
      "listCount": 2
    }
    """.data(using: .utf8)!
}

private func exportJobData(id: UUID, status: String) -> Data {
    """
    {
      "id": "\(id.uuidString)",
      "workspaceId": 5,
      "status": "\(status)",
      "sizeBytes": 4096,
      "errorCode": null,
      "errorMessage": null,
      "createdAt": "2026-07-19T12:00:00Z",
      "completedAt": "2026-07-19T12:01:00Z",
      "expiresAt": "2026-07-20T12:00:00Z"
    }
    """.data(using: .utf8)!
}

nonisolated private final class LockedStringArray: @unchecked Sendable {
    private let lock = NSLock()
    private var values: [String] = []

    func append(_ value: String) {
        lock.withLock {
            values.append(value)
        }
    }

    var snapshot: [String] {
        lock.withLock { values }
    }
}

final class URLProtocolMock: URLProtocol {
    nonisolated(unsafe) static var requestHandler: ((URLRequest) throws -> (HTTPURLResponse, Data))?

    override class func canInit(with request: URLRequest) -> Bool {
        true
    }

    override class func canonicalRequest(for request: URLRequest) -> URLRequest {
        request
    }

    override func startLoading() {
        guard let handler = Self.requestHandler else {
            XCTFail("Missing request handler")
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

private final class StaticAuthService: AuthService {
    var currentUser: KanbanAuthUser?
    var isAuthenticated: Bool { true }
    var accountName: String { "Static auth" }
    private let headers: [String: String]

    init(headers: [String: String]) {
        self.headers = headers
    }

    func signIn() async throws {}
    func signOut() async {}
    func authenticationHeaders() async throws -> [String: String] {
        headers
    }
}

private final class RefreshingAuthService: AuthService {
    var isAuthenticated: Bool { true }
    var accountName: String { "Refreshing auth" }
    private(set) var refreshCount = 0
    private let recoveryError: Error?

    init(recoveryError: Error? = nil) {
        self.recoveryError = recoveryError
    }

    func signIn() async throws {}
    func signOut() async {}

    func authenticationHeaders() async throws -> [String: String] {
        [
            "Authorization": refreshCount == 0
                ? "Bearer expired-token"
                : "Bearer refreshed-token"
        ]
    }

    func refreshAuthentication() async throws {
        refreshCount += 1
        if let recoveryError {
            throw recoveryError
        }
    }
}

private final class TerminalTrackingAuthService: AuthService {
    private(set) var terminalRecoveries: [AccountAccessRecovery] = []

    var isAuthenticated: Bool {
        terminalRecoveries.isEmpty
    }

    var accountName: String { "Restricted environment test" }

    func signIn() async throws {}
    func signOut() async {}

    func authenticationHeaders() async throws -> [String: String] {
        if let lastRecovery = terminalRecoveries.last,
           case .environmentRestricted(let issue) = lastRecovery {
            throw AuthError.environmentAccessDenied(issue)
        }
        return ["Authorization": "Bearer environment-test-token"]
    }

    func invalidateSession(for recovery: AccountAccessRecovery) async {
        terminalRecoveries.append(recovery)
    }
}
