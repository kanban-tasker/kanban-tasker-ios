import XCTest
@testable import KanbanTasker

@MainActor
final class TaskAttachmentCatalogAPITests: XCTestCase {
    override func tearDown() { URLProtocolMock.requestHandler = nil; super.tearDown() }

    func testSingleUploadSupportsLargeIndependentServerThresholds() async throws {
        let recorder = AttachmentRequestRecorder()
        install(recorder, body: """
        {
          "attachment": {"id":401,"workspaceId":9,"taskId":1,"fileName":"fixture.txt","sizeBytes":7,"uploadStatus":"pending"},
          "uploadUrl":"https://storage.example.test/fixture","transferMode":"single",
          "singleUploadThresholdBytes":9007199254740991,"maxFileSizeBytes":9007199254740991
        }
        """)
        let upload = try await client().createAttachmentUpload(taskId: 1,
            request: CreateAttachmentUploadRequest(fileName: "fixture.txt", contentType: "text/plain", sizeBytes: 7,
                sha256: nil, clientUploadId: "large-limit"), workspaceId: 9)
        XCTAssertEqual(upload.singleUploadThresholdBytes, 9_007_199_254_740_991)
        XCTAssertEqual(upload.maxFileSizeBytes, 9_007_199_254_740_991)
        XCTAssertFalse(upload.usesBlockUpload)
    }

    func testCanonicalAttachmentBeforeRouteUsesExactScopeAndKeepsProviderOrderAndFullCount() async throws {
        let recorder = AttachmentRequestRecorder(); install(recorder, body: Self.page)
        let result = try await client().getAttachmentPage(workspaceID: 9, taskID: 1, page: BoardPageRequest(beforeID: 900))
        XCTAssertEqual(result.items.map(\.id), [42, 43]); XCTAssertEqual(result.totalCount, 1000)
        XCTAssertEqual(recorder.urls.last?.path, "/api/v1/workspaces/9/tasks/1/attachments")
        let query = Self.query(recorder.urls.last!)
        XCTAssertEqual(query["pageSize"], "50"); XCTAssertEqual(query["beforeAttachmentId"], "900"); XCTAssertNil(query["anchorAttachmentId"])
    }

    func testInclusiveAnchorAndContinuationKeepRealAttachmentCursorBinding() async throws {
        let recorder = AttachmentRequestRecorder(); install(recorder, body: Self.page)
        _ = try await client().getAttachmentPage(workspaceID: 9, taskID: 1, page: BoardPageRequest(anchorID: 42))
        XCTAssertEqual(Self.query(recorder.urls.last!)["anchorAttachmentId"], "42")
        _ = try await client().getAttachmentPage(workspaceID: 9, taskID: 1, page: BoardPageRequest(cursor: "opaque", beforeID: 900))
        XCTAssertEqual(Self.query(recorder.urls.last!)["cursor"], "opaque")
        XCTAssertEqual(Self.query(recorder.urls.last!)["beforeAttachmentId"], "900")
    }

    func testMissingReverseCapabilityCannotDispatchDataOrFallBackToCompleteReader() async {
        let recorder = AttachmentRequestRecorder()
        install(recorder, body: Self.page, capabilities: #"{"version":1,"defaultPageSize":50,"maxPageSize":100,"collections":["task-attachments","task-attachment-anchors"]}"#)
        do { _ = try await client().getAttachmentPage(workspaceID: 9, taskID: 1, page: BoardPageRequest()); XCTFail("Missing reverse capability") } catch { }
        XCTAssertEqual(recorder.urls.map(\.path), ["/api/v1/paging/capabilities"])
    }

    func testInvalidScopeOpposingAnchorsAndOversizedPageNeverDispatch() async {
        let recorder = AttachmentRequestRecorder(); install(recorder, body: Self.page)
        for page in [BoardPageRequest(pageSize: 51), BoardPageRequest(anchorID: 1, beforeID: 2)] {
            do { _ = try await client().getAttachmentPage(workspaceID: 9, taskID: 1, page: page); XCTFail("Invalid request") } catch { }
        }
        do { _ = try await client().getAttachmentPage(workspaceID: 0, taskID: 1, page: BoardPageRequest()); XCTFail("Invalid scope") } catch { }
        XCTAssertTrue(recorder.urls.isEmpty)
    }

    func testActualWireForeignTaskWorkspacePendingAndIgnoredAnchorFailClosed() async {
        for body in [Self.page.replacingOccurrences(of: "\"taskId\":1", with: "\"taskId\":2"),
                     Self.page.replacingOccurrences(of: "\"workspaceId\":9", with: "\"workspaceId\":8"),
                     Self.page.replacingOccurrences(of: "\"active\"", with: "\"pending\""), Self.page] {
            let recorder = AttachmentRequestRecorder(); install(recorder, body: body)
            do { _ = try await client().getAttachmentPage(workspaceID: 9, taskID: 1, page: BoardPageRequest(anchorID: 900)); XCTFail("Wrong row/ignored anchor") } catch { }
        }
    }

    func testActualIdempotentActiveUploadWireWithoutTransferURLCanBeDecodedWithoutStartingTransfer() async throws {
        let recorder = AttachmentRequestRecorder()
        install(recorder, body: #"{"attachment":{"id":401,"workspaceId":9,"taskId":1,"fileName":"fixture.txt","sizeBytes":7,"uploadStatus":"active"},"uploadUrl":"","expiresAt":"2026-10-03T00:00:00Z","transferMode":"single"}"#)
        let result = try await client().createAttachmentUpload(taskId: 1,
            request: CreateAttachmentUploadRequest(fileName: "fixture.txt", contentType: "text/plain", sizeBytes: 7,
                sha256: nil, clientUploadId: "same-original-client-key"), workspaceId: 9)
        XCTAssertEqual(result.attachment.id, 401); XCTAssertEqual(result.attachment.uploadStatus, "active")
        XCTAssertNil(result.uploadUrl)
        XCTAssertEqual(recorder.urls.count, 1)
    }

    func testMissingPendingTransferURLFailsBeforeFileOrHTTPAccess() async throws {
        let recorder = AttachmentRequestRecorder()
        install(recorder, body: #"{"attachment":{"id":401,"workspaceId":9,"taskId":1,"fileName":"fixture.txt","sizeBytes":7,"uploadStatus":"pending"},"uploadUrl":""}"#)
        let upload = try await client().createAttachmentUpload(taskId: 1,
            request: CreateAttachmentUploadRequest(fileName: "fixture.txt", contentType: "text/plain", sizeBytes: 7,
                sha256: nil, clientUploadId: "original-key"), workspaceId: 9)
        XCTAssertNil(upload.uploadUrl)
        let source = AttachmentUploadSource(fileURL: URL(fileURLWithPath: "/not-an-upload-source"),
            fileName: "fixture.txt", contentType: "text/plain", sizeBytes: 7)
        do {
            _ = try await AttachmentTransferClient().upload(source: source, session: upload, progress: { _ in })
            XCTFail("A transfer must require a real upload URL.")
        } catch {
            XCTAssertEqual((error as? URLError)?.code, .badURL)
        }
        XCTAssertEqual(recorder.urls.count, 1)
    }

    private func install(_ recorder: AttachmentRequestRecorder, body: String, capabilities: String? = nil) {
        let metadata = capabilities ?? Self.capabilities
        URLProtocolMock.requestHandler = { @Sendable request in
            recorder.append(request.url!)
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
        #"{"version":1,"defaultPageSize":50,"maxPageSize":100,"collections":["task-attachments","task-attachment-anchors","task-attachment-before-anchors"]}"#
    }
    nonisolated private static var page: String {
        #"{"items":[{"id":42,"workspaceId":9,"taskId":1,"fileName":"Raw older ID","sizeBytes":7,"uploadStatus":"active","createdAt":"2026-10-02T00:00:00Z"},{"id":43,"workspaceId":9,"taskId":1,"fileName":"Raw newer ID","sizeBytes":7,"uploadStatus":"active","createdAt":"2026-10-01T00:00:00Z"}],"nextCursor":null,"collectionVersion":"attachments","totalCount":1000,"isAnchoredWindow":true}"#
    }
}

nonisolated private final class AttachmentRequestRecorder: @unchecked Sendable {
    private let lock = NSLock()
    private var values: [URL] = []
    func append(_ url: URL) { lock.withLock { values.append(url) } }
    var urls: [URL] { lock.withLock { values } }
}
