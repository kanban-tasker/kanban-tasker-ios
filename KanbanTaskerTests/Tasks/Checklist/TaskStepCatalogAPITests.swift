import XCTest
@testable import KanbanTasker

@MainActor final class TaskStepCatalogAPITests: XCTestCase {
    override func tearDown() { URLProtocolMock.requestHandler = nil; super.tearDown() }

    func testCompletionPatchSendsOnlyDesiredBooleanAndReturnsCurrentTitle() async throws {
        let recorder = StepRequestRecorder()
        install(recorder, body: Self.step.replacingOccurrences(of: " Raw checklist title ", with: "Renamed elsewhere"))
        let saved = try await client().setStepCompletion(workspaceID: 9, taskID: 42, stepID: 81, isComplete: true)
        XCTAssertEqual(saved.title, "Renamed elsewhere")
        XCTAssertEqual(recorder.methods.last, "PATCH")
        XCTAssertEqual(recorder.urls.last?.path, "/api/v1/workspaces/9/tasks/42/steps/81/completion")
        let body = try XCTUnwrap(recorder.bodies.last.flatMap { $0 })
        let json = try XCTUnwrap(JSONSerialization.jsonObject(with: body) as? [String: Any])
        XCTAssertEqual(Set(json.keys), ["isComplete"])
        XCTAssertEqual(json["isComplete"] as? Bool, true)
    }

    func testRenamePatchSendsExactOriginalTitleAndNeverCompletion() async throws {
        let recorder = StepRequestRecorder()
        install(recorder, body: Self.step)
        _ = try await client().renameStep(workspaceID: 9, taskID: 42, stepID: 81,
            title: "New", expectedTitle: " Original ")
        XCTAssertEqual(recorder.methods.last, "PATCH")
        XCTAssertEqual(recorder.urls.last?.path, "/api/v1/workspaces/9/tasks/42/steps/81/title")
        let body = try XCTUnwrap(recorder.bodies.last.flatMap { $0 })
        let json = try XCTUnwrap(JSONSerialization.jsonObject(with: body) as? [String: String])
        XCTAssertEqual(json, ["title": "New", "expectedTitle": " Original "])
    }

    func testMissingMutationCapabilityAndLegacyExistingSaveNeverDispatchWrite() async {
        let recorder = StepRequestRecorder()
        install(recorder, body: Self.step, capabilities: Self.capabilities.replacingOccurrences(of: ",\"task-step-field-mutations-v1\"", with: ""))
        do {
            _ = try await client().setStepCompletion(workspaceID: 9, taskID: 42, stepID: 81, isComplete: false)
            XCTFail("Missing capability must fail closed")
        } catch { }
        do {
            _ = try await client().saveStep(TaskStep(id: 81, taskId: 42, title: "Stale", isComplete: true, position: 4), workspaceId: 9)
            XCTFail("Existing full-step save must fail closed")
        } catch { }
        XCTAssertEqual(recorder.methods, ["GET"])
        XCTAssertEqual(recorder.urls.map(\.path), ["/api/v1/paging/capabilities"])
    }

    func testMutationRejectsForeignReceiptAndInvalidScope() async {
        let recorder = StepRequestRecorder()
        install(recorder, body: Self.step.replacingOccurrences(of: "\"taskId\":42", with: "\"taskId\":43"))
        do {
            _ = try await client().setStepCompletion(workspaceID: 0, taskID: 42, stepID: 81, isComplete: true)
            XCTFail("Invalid scope")
        } catch { }
        XCTAssertTrue(recorder.urls.isEmpty)
        do {
            _ = try await client().setStepCompletion(workspaceID: 9, taskID: 42, stepID: 81, isComplete: true)
            XCTFail("Foreign receipt")
        } catch { XCTAssertEqual((error as? APIError)?.statusCode, 502) }
    }

    func testActualCanonicalBeforeStepWirePreservesPositionIDOrderAndWholeCompletionCounts() async throws {
        let recorder = StepRequestRecorder(); install(recorder, body: Self.page)
        let result = try await client().getStepPage(workspaceID: 9, taskID: 42, page: BoardPageRequest(beforeID: 900))
        XCTAssertEqual(result.items.map(\.id), [81, 6]); XCTAssertEqual(result.totalCount, 1000)
        XCTAssertEqual(result.stepCounts?.completedCount, 600)
        XCTAssertEqual(recorder.urls.last?.path, "/api/v1/workspaces/9/tasks/42/steps")
        let query = Self.query(recorder.urls.last!)
        XCTAssertEqual(query["pageSize"], "50"); XCTAssertEqual(query["beforeStepId"], "900"); XCTAssertNil(query["anchorStepId"])
    }

    func testRealInclusiveAnchorAndOpaqueContinuationRemainBoundToOriginalSeek() async throws {
        let recorder = StepRequestRecorder(); install(recorder, body: Self.page)
        _ = try await client().getStepPage(workspaceID: 9, taskID: 42, page: BoardPageRequest(anchorID: 81))
        XCTAssertEqual(Self.query(recorder.urls.last!)["anchorStepId"], "81")
        _ = try await client().getStepPage(workspaceID: 9, taskID: 42, page: BoardPageRequest(cursor: "opaque", beforeID: 900))
        XCTAssertEqual(Self.query(recorder.urls.last!)["cursor"], "opaque")
        XCTAssertEqual(Self.query(recorder.urls.last!)["beforeStepId"], "900")
    }

    func testMissingCountsOrReverseCapabilityCannotDispatchDataOrCompleteFallback() async {
        let recorder = StepRequestRecorder()
        install(recorder, body: Self.page, capabilities: #"{"version":1,"defaultPageSize":50,"maxPageSize":100,"collections":["task-steps","task-step-anchors"]}"#)
        do { _ = try await client().getStepPage(workspaceID: 9, taskID: 42, page: BoardPageRequest()); XCTFail("Missing capability") } catch { }
        XCTAssertEqual(recorder.urls.map(\.path), ["/api/v1/paging/capabilities"])
    }

    func testForeignTaskDuplicateIgnoredAnchorAndInvalidCountsFailClosed() async {
        let bodies = [Self.page.replacingOccurrences(of: "\"taskId\":42", with: "\"taskId\":43"),
                     Self.page.replacingOccurrences(of: "\"id\":6", with: "\"id\":81"),
                     Self.page.replacingOccurrences(of: "600", with: "1001"),
                     Self.page.replacingOccurrences(of: ",\"stepCounts\":{\"completedCount\":600}", with: ""), Self.page]
        for (index, body) in bodies.enumerated() {
            let recorder = StepRequestRecorder(); install(recorder, body: body)
            do { _ = try await client().getStepPage(workspaceID: 9, taskID: 42, page: BoardPageRequest(anchorID: index == bodies.count - 1 ? 900 : 81)); XCTFail("Invalid checklist") } catch { }
        }
    }

    func testOversizedPageOpposingAnchorsAndBadScopeNeverDispatch() async {
        let recorder = StepRequestRecorder(); install(recorder, body: Self.page)
        for page in [BoardPageRequest(pageSize: 51), BoardPageRequest(anchorID: 1, beforeID: 2)] {
            do { _ = try await client().getStepPage(workspaceID: 9, taskID: 42, page: page); XCTFail("Invalid request") } catch { }
        }
        do { _ = try await client().getStepPage(workspaceID: 0, taskID: 42, page: BoardPageRequest()); XCTFail("Invalid scope") } catch { }
        XCTAssertTrue(recorder.urls.isEmpty)
    }

    func testExactStepPointReadsActualWireIdentityAndRejectsWrongTask() async throws {
        let recorder = StepRequestRecorder(); install(recorder, body: Self.step)
        let result = try await client().getStep(workspaceID: 9, taskID: 42, stepID: 81)
        XCTAssertEqual(result.id, 81); XCTAssertEqual(result.title, " Raw checklist title ")
        XCTAssertEqual(recorder.urls.last?.path, "/api/v1/workspaces/9/tasks/42/steps/81")
        install(recorder, body: Self.step.replacingOccurrences(of: "\"taskId\":42", with: "\"taskId\":43"))
        do { _ = try await client().getStep(workspaceID: 9, taskID: 42, stepID: 81); XCTFail("Foreign point") } catch { }
    }

    func testGuardedAppendSendsOnlyTitleAndRevisionAndDecodesPositiveReceipt() async throws {
        let recorder = StepRequestRecorder(); install(recorder, body: "{\"step\":\(Self.step),\"collectionVersion\":\"44\"}")
        let result = try await client().appendStep(workspaceID: 9, taskID: 42,
            request: TaskStepAppendRequest(title: "Raw title", collectionVersion: "43"))
        XCTAssertEqual(result.step.id, 81); XCTAssertEqual(result.collectionVersion, "44")
        XCTAssertEqual(recorder.methods.last, "POST"); XCTAssertEqual(recorder.urls.last?.path, "/api/v1/workspaces/9/tasks/42/steps/append")
        let body = try XCTUnwrap(recorder.bodies.last.flatMap { $0 })
        let json = try XCTUnwrap(JSONSerialization.jsonObject(with: body) as? [String: Any])
        XCTAssertEqual(json["title"] as? String, "Raw title"); XCTAssertEqual(json["collectionVersion"] as? String, "43")
        XCTAssertNil(json["position"]); XCTAssertNil(json["id"])
    }

    func testGuardedNeighborPositionSendsDirectionNotPartialPermutationAndRejectsMixedIntent() async throws {
        let recorder = StepRequestRecorder(); install(recorder, body: "{\"step\":\(Self.step),\"collectionVersion\":\"44\"}")
        let result = try await client().positionStep(workspaceID: 9, taskID: 42, stepID: 81,
            request: TaskStepPositionRequest(collectionVersion: "43", direction: -1))
        XCTAssertEqual(result.collectionVersion, "44"); XCTAssertEqual(recorder.urls.last?.path, "/api/v1/workspaces/9/tasks/42/steps/81/position")
        let body = try XCTUnwrap(recorder.bodies.last.flatMap { $0 })
        let json = try XCTUnwrap(JSONSerialization.jsonObject(with: body) as? [String: Any])
        XCTAssertEqual(json["direction"] as? Int, -1); XCTAssertNil(json["orderedStepIds"])
        let before = recorder.urls.count
        do { _ = try await client().positionStep(workspaceID: 9, taskID: 42, stepID: 81,
            request: TaskStepPositionRequest(collectionVersion: "43", beforeStepId: 6, direction: 1)); XCTFail("Mixed intent") } catch { }
        XCTAssertEqual(recorder.urls.count, before)
    }

    private func install(_ recorder: StepRequestRecorder, body: String, capabilities: String? = nil) {
        let metadata = capabilities ?? Self.capabilities
        URLProtocolMock.requestHandler = { @Sendable request in
            recorder.append(request)
            let json = request.url?.path == "/api/v1/paging/capabilities" ? metadata : body
            return (HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!, Data(json.utf8))
        }
    }
    private func client() -> KanbanAPIClient {
        let configuration = URLSessionConfiguration.ephemeral; configuration.protocolClasses = [URLProtocolMock.self]
        return KanbanAPIClient(baseURL: URL(string: "http://localhost:5002")!,
            authService: LocalDevAuthService(userName: "fixture@example.test"), session: URLSession(configuration: configuration))
    }
    nonisolated private static func query(_ url: URL) -> [String: String] {
        Dictionary(uniqueKeysWithValues: (URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems ?? []).map { ($0.name, $0.value ?? "") })
    }
    nonisolated private static var capabilities: String {
        #"{"version":1,"defaultPageSize":50,"maxPageSize":100,"collections":["task-steps","task-step-anchors","task-step-before-anchors","task-step-counts","step-append","task-step-position","task-step-field-mutations-v1"]}"#
    }
    nonisolated private static var step: String {
        #"{"id":81,"taskId":42,"title":" Raw checklist title ","isComplete":false,"position":4,"completedAt":null}"#
    }
    nonisolated private static var page: String {
        #"{"items":[{"id":81,"taskId":42,"title":"Z","isComplete":false,"position":4,"completedAt":null},{"id":6,"taskId":42,"title":"A","isComplete":true,"position":5,"completedAt":"2026-10-03T00:00:00Z"}],"nextCursor":null,"collectionVersion":"43","totalCount":1000,"stepCounts":{"completedCount":600},"isAnchoredWindow":true}"#
    }
}

nonisolated private final class StepRequestRecorder: @unchecked Sendable {
    private let lock = NSLock()
    private var requests: [URLRequest] = []
    private var capturedBodies: [Data?] = []
    func append(_ request: URLRequest) {
        let body = Self.body(request)
        lock.withLock { requests.append(request); capturedBodies.append(body) }
    }
    var urls: [URL] { lock.withLock { requests.compactMap(\.url) } }
    var methods: [String] { lock.withLock { requests.compactMap(\.httpMethod) } }
    var bodies: [Data?] { lock.withLock { capturedBodies } }
    private static func body(_ request: URLRequest) -> Data? {
        if let body = request.httpBody { return body }
        guard let stream = request.httpBodyStream else { return nil }
        stream.open(); defer { stream.close() }
        var data = Data(), buffer = [UInt8](repeating: 0, count: 1024)
        while stream.hasBytesAvailable {
            let count = stream.read(&buffer, maxLength: buffer.count)
            if count <= 0 { break }
            data.append(contentsOf: buffer.prefix(count))
        }
        return data
    }
}
