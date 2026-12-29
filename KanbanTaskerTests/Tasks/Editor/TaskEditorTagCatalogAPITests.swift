import XCTest
@testable import KanbanTasker

@MainActor
final class TaskEditorTagCatalogAPITests: XCTestCase {
    func testCanonicalReverseTagSeekKeepsRawQueryFullCountAndProviderOrder() async throws {
        let recorder = EditorTagsRequestRecorder(); install(recorder, body: Self.page)
        let result = try await client().getEditorTagPage(workspaceID: 9, query: " İ raw ", page: BoardPageRequest(beforeID: 900))
        XCTAssertEqual(result.items.map(\.id), [42, 43])
        XCTAssertEqual(result.items.map(\.name), ["İ", "i"])
        XCTAssertEqual(result.totalCount, 1_000)
        let request = try XCTUnwrap(recorder.requests.last)
        XCTAssertEqual(request.url?.path, "/api/v1/workspaces/9/tags")
        let query = Self.parameters(request)
        XCTAssertEqual(query["beforeTagId"], "900")
        XCTAssertEqual(query["q"], " İ raw ")
        XCTAssertEqual(query["pageSize"], "50")
        XCTAssertNil(query["anchorTagId"])
    }

    func testSelectedRawNamesUseCanonicalPostAndPreserveOffPageColorsAndOrphans() async throws {
        let recorder = EditorTagsRequestRecorder(); install(recorder, body: Self.selection)
        let result = try await client().getEditorTagSelection(workspaceID: 9, tags: "İ, i, Orphan")
        XCTAssertEqual(result.items.map(\.name), ["İ", "i", "Orphan"])
        XCTAssertEqual(result.items.first?.selected?.colorHex, "#112233")
        XCTAssertNil(result.items.last?.selected)
        let request = try XCTUnwrap(recorder.requests.last)
        XCTAssertEqual(request.httpMethod, "POST")
        XCTAssertEqual(request.url?.path, "/api/v1/workspaces/9/tags/selection")
        let data = Self.payload(request)
        let body = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: String])
        XCTAssertEqual(body["tags"], "İ, i, Orphan")
    }

    func testSelectedNameFieldUsesExisting2000UTF16BoundWithoutTruncatingOrDispatching() async {
        let recorder = EditorTagsRequestRecorder(); install(recorder, body: Self.selection)
        for tags in [String(repeating: "x", count: 2_001), String(repeating: "😀", count: 1_001)] {
            do { _ = try await client().getEditorTagSelection(workspaceID: 9, tags: tags); XCTFail("Oversized selected-name field") }
            catch { }
        }
        XCTAssertTrue(recorder.requests.isEmpty)
    }

    func testForeignIdentityIgnoredAnchorAndMalformedFullCountFailClosed() async {
        for body in [Self.page, Self.page.replacingOccurrences(of: "\"workspaceId\":9", with: "\"workspaceId\":8"),
                     Self.page.replacingOccurrences(of: "\"totalCount\":1000", with: "\"totalCount\":-1")] {
            let recorder = EditorTagsRequestRecorder(); install(recorder, body: body)
            do { _ = try await client().getEditorTagPage(workspaceID: 9, query: "", page: BoardPageRequest(anchorID: 900)); XCTFail("Unreconciled page") }
            catch { }
        }
    }

    func testSelectedProofRequiresAllExactRawNamesAndValidForeignMetadata() async {
        for body in [Self.selection.replacingOccurrences(of: "\"Orphan\"", with: "\"Wrong\""),
                     Self.selection.replacingOccurrences(of: "\"workspaceId\":9", with: "\"workspaceId\":8"),
                     Self.selection.replacingOccurrences(of: "\"collectionVersion\":\"one\"", with: "\"collectionVersion\":\"\"")] {
            let recorder = EditorTagsRequestRecorder(); install(recorder, body: body)
            do { _ = try await client().getEditorTagSelection(workspaceID: 9, tags: "İ, i, Orphan"); XCTFail("Unreconciled selected names") }
            catch { }
        }
    }

    func testOpposingSeekAndOversizedServerQueryNeverDispatch() async {
        let recorder = EditorTagsRequestRecorder(); install(recorder, body: Self.page)
        do { _ = try await client().getEditorTagPage(workspaceID: 9, query: "", page: BoardPageRequest(anchorID: 42, beforeID: 43)); XCTFail("Opposing seek") }
        catch { }
        do { _ = try await client().getEditorTagPage(workspaceID: 9, query: String(repeating: "x", count: 501), page: BoardPageRequest()); XCTFail("Oversized query") }
        catch { }
        XCTAssertTrue(recorder.requests.isEmpty)
    }

    func testUnsupportedCapabilitiesNeverFallbackToCompleteTags() async {
        let recorder = EditorTagsRequestRecorder()
        URLProtocolMock.requestHandler = { @Sendable request in
            recorder.append(request)
            return Self.response(request, #"{"version":1,"defaultPageSize":50,"maxPageSize":100,"collections":["tags"]}"#)
        }
        do { _ = try await client().getEditorTagPage(workspaceID: 9, query: "", page: BoardPageRequest()); XCTFail("Unsupported real-ID seeks") }
        catch { }
        XCTAssertEqual(recorder.requests.map { $0.url?.path }, ["/api/v1/paging/capabilities"])
    }

    private func install(_ recorder: EditorTagsRequestRecorder, body: String) {
        URLProtocolMock.requestHandler = { @Sendable request in
            recorder.append(request)
            return Self.response(request, request.url?.path == "/api/v1/paging/capabilities" ? Self.capabilities : body)
        }
    }
    nonisolated private static var capabilities: String { #"{"version":1,"defaultPageSize":50,"maxPageSize":100,"collections":["tags","tag-catalog-anchors"]}"# }
    nonisolated private static var page: String {
        ##"{"items":[{"id":42,"workspaceId":9,"name":"İ","normalizedName":"SERVER A","colorHex":"#112233"},{"id":43,"workspaceId":9,"name":"i","normalizedName":"SERVER B","colorHex":"#445566"}],"collectionVersion":"one","totalCount":1000,"nextCursor":null,"isAnchoredWindow":true}"##
    }
    nonisolated private static var selection: String {
        ##"{"collectionVersion":"one","items":[{"name":"İ","selected":{"id":999,"workspaceId":9,"name":"İ","normalizedName":"SERVER A","colorHex":"#112233"}},{"name":"i","selected":{"id":998,"workspaceId":9,"name":"i","normalizedName":"SERVER B","colorHex":"#445566"}},{"name":"Orphan","selected":null}]}"##
    }
    nonisolated private static func parameters(_ request: URLRequest) -> [String: String] {
        Dictionary(uniqueKeysWithValues: (URLComponents(url: request.url!, resolvingAgainstBaseURL: false)?.queryItems ?? []).map { ($0.name, $0.value ?? "") })
    }
    nonisolated private static func payload(_ request: URLRequest) -> Data {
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
        return data
    }
    nonisolated private static func response(_ request: URLRequest, _ body: String) -> (HTTPURLResponse, Data) {
        (HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!, Data(body.utf8))
    }
    private func client() -> KanbanAPIClient {
        let configuration = URLSessionConfiguration.ephemeral; configuration.protocolClasses = [URLProtocolMock.self]
        return KanbanAPIClient(baseURL: URL(string: "http://localhost:5002")!,
            authService: LocalDevAuthService(userName: "fixture@example.test"), session: URLSession(configuration: configuration))
    }
}

nonisolated private final class EditorTagsRequestRecorder: @unchecked Sendable {
    private let lock = NSLock()
    private var stored: [URLRequest] = []
    func append(_ request: URLRequest) { lock.withLock { stored.append(request) } }
    var requests: [URLRequest] { lock.withLock { stored } }
}
