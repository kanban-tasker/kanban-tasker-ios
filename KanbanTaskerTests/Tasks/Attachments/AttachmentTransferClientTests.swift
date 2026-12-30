import XCTest
@testable import KanbanTasker

final class AttachmentTransferClientTests: XCTestCase {
    override func tearDown() {
        AttachmentURLProtocol.requestHandler = nil
        AttachmentURLProtocol.requests = []
        super.tearDown()
    }

    func testSingleUploadUsesRequiredHeadersWithoutKanbanAuthorization() async throws {
        AttachmentURLProtocol.requestHandler = { request in
            XCTAssertEqual(request.httpMethod, "PUT")
            XCTAssertEqual(request.value(forHTTPHeaderField: "x-ms-blob-type"), "BlockBlob")
            XCTAssertEqual(request.value(forHTTPHeaderField: "Content-Type"), "text/plain")
            XCTAssertNil(request.value(forHTTPHeaderField: "Authorization"))
            return HTTPURLResponse(
                url: request.url!,
                statusCode: 201,
                httpVersion: nil,
                headerFields: ["ETag": #""etag-single""#]
            )!
        }
        let client = AttachmentTransferClient(session: makeSession())
        let source = try makeSource(contents: Data("hello".utf8), contentType: "text/plain")
        let uploadSession = makeUploadSession(
            uploadUrl: URL(string: "https://storage.example.test/container/blob?sas=1")!,
            transferMode: "single",
            requiredHeaders: ["x-ms-blob-type": "BlockBlob"]
        )
        let progressRecorder = ProgressRecorder()

        let result = try await client.upload(source: source, session: uploadSession) { progress in
            progressRecorder.append(progress)
        }

        let resultETag = await MainActor.run { result.eTag }
        let resultSizeBytes = await MainActor.run { result.sizeBytes }
        let sourceSizeBytes = await MainActor.run { source.sizeBytes }
        XCTAssertEqual(resultETag, #""etag-single""#)
        XCTAssertEqual(resultSizeBytes, sourceSizeBytes)
        XCTAssertEqual(progressRecorder.last, 1)
        XCTAssertEqual(AttachmentURLProtocol.requests.count, 1)
    }

    func testBlockCountValidatesAzureLimitBeforeAllocatingDescriptors() throws {
        let block: Int64 = 8 * 1024 * 1024
        XCTAssertEqual(try AttachmentTransferClient.blockCount(sizeBytes: 0, blockSizeBytes: block), 0)
        XCTAssertEqual(try AttachmentTransferClient.blockCount(sizeBytes: block + 1, blockSizeBytes: block), 2)
        XCTAssertEqual(try AttachmentTransferClient.blockCount(sizeBytes: 50_000 * block, blockSizeBytes: block), 50_000)
        XCTAssertThrowsError(try AttachmentTransferClient.blockCount(sizeBytes: 50_000 * block + 1, blockSizeBytes: block)) {
            XCTAssertEqual(($0 as? URLError)?.code, .dataLengthExceedsMaximum)
        }
        XCTAssertThrowsError(try AttachmentTransferClient.blockCount(sizeBytes: .max, blockSizeBytes: block))
        XCTAssertThrowsError(try AttachmentTransferClient.blockCount(sizeBytes: -1, blockSizeBytes: block))
        XCTAssertThrowsError(try AttachmentTransferClient.blockCount(sizeBytes: 1, blockSizeBytes: 0))
    }

    func testBlockAndCommitPreserveEncodedSignatureOnStorageURL() async throws {
        let signedQuery = "sv=fixture&sig=A%2BB%2FC%3D&se=2026-12-30T01%3A02%3A03Z"
        AttachmentURLProtocol.requestHandler = { request in
            let url = try XCTUnwrap(request.url)
            let query = try XCTUnwrap(URLComponents(url: url, resolvingAgainstBaseURL: false)?.percentEncodedQuery)
            XCTAssertTrue(query.hasPrefix(signedQuery + "&comp="))
            XCTAssertNil(request.value(forHTTPHeaderField: "Authorization"))
            XCTAssertNil(request.value(forHTTPHeaderField: "x-ms-blob-type"))
            XCTAssertEqual(request.value(forHTTPHeaderField: "x-ms-version"), "2023-11-03")
            if query.hasSuffix("&comp=blocklist") {
                XCTAssertEqual(request.value(forHTTPHeaderField: "Content-Type"), "application/xml")
                XCTAssertEqual(request.value(forHTTPHeaderField: "x-ms-blob-content-type"), "text/plain")
            } else {
                XCTAssertEqual(request.value(forHTTPHeaderField: "Content-Type"), "application/octet-stream")
            }
            return HTTPURLResponse(url: url, statusCode: 201, httpVersion: nil, headerFields: nil)!
        }
        let source = try makeSource(contents: Data("abc".utf8), contentType: "text/plain")
        let fileURL = await MainActor.run { source.fileURL }
        defer { try? FileManager.default.removeItem(at: fileURL) }
        let session = makeUploadSession(
            uploadUrl: URL(string: "https://storage.example.test/container/blob?\(signedQuery)")!,
            transferMode: "block", blockSizeBytes: 2, blockUploadConcurrency: 1,
            requiredHeaders: ["X-Ms-Blob-Type": "BlockBlob", "Content-Type": "text/plain", "x-ms-version": "2023-11-03"]
        )
        _ = try await AttachmentTransferClient(session: makeSession()).upload(source: source, session: session) { _ in }
        XCTAssertEqual(AttachmentURLProtocol.requests.count, 3)
    }

    func testBlockUploadUsesDeterministicBlockIdsAndOrderedCommitList() async throws {
        var commitBody = ""
        AttachmentURLProtocol.requestHandler = { request in
            let components = URLComponents(url: request.url!, resolvingAgainstBaseURL: false)
            let query = Dictionary(uniqueKeysWithValues: (components?.queryItems ?? []).map { ($0.name, $0.value ?? "") })
            XCTAssertNil(request.value(forHTTPHeaderField: "Authorization"))
            if query["comp"] == "block" {
                XCTAssertTrue(["YmxvY2stMDAwMDAwMDA=", "YmxvY2stMDAwMDAwMDE=", "YmxvY2stMDAwMDAwMDI="].contains(query["blockid"] ?? ""))
                return HTTPURLResponse(url: request.url!, statusCode: 201, httpVersion: nil, headerFields: nil)!
            }
            XCTAssertEqual(query["comp"], "blocklist")
            commitBody = String(data: attachmentRequestBody(request) ?? Data(), encoding: .utf8) ?? ""
            return HTTPURLResponse(
                url: request.url!,
                statusCode: 201,
                httpVersion: nil,
                headerFields: ["ETag": #""etag-block""#]
            )!
        }
        let client = AttachmentTransferClient(session: makeSession())
        let source = try makeSource(contents: Data(repeating: 0x41, count: 5), contentType: "application/octet-stream")
        let uploadSession = makeUploadSession(
            uploadUrl: URL(string: "https://storage.example.test/container/blob?sas=1")!,
            transferMode: "block",
            blockSizeBytes: 2,
            blockUploadConcurrency: 4,
            requiredHeaders: ["x-ms-version": "2023-11-03"]
        )

        let result = try await client.upload(source: source, session: uploadSession) { _ in }

        let resultETag = await MainActor.run { result.eTag }
        XCTAssertEqual(resultETag, #""etag-block""#)
        XCTAssertTrue(commitBody.contains("<Latest>YmxvY2stMDAwMDAwMDA=</Latest>"))
        XCTAssertTrue(commitBody.contains("<Latest>YmxvY2stMDAwMDAwMDE=</Latest>"))
        XCTAssertTrue(commitBody.contains("<Latest>YmxvY2stMDAwMDAwMDI=</Latest>"))
        XCTAssertLessThan(
            commitBody.range(of: "YmxvY2stMDAwMDAwMDA=")!.lowerBound,
            commitBody.range(of: "YmxvY2stMDAwMDAwMDE=")!.lowerBound
        )
        XCTAssertLessThan(
            commitBody.range(of: "YmxvY2stMDAwMDAwMDE=")!.lowerBound,
            commitBody.range(of: "YmxvY2stMDAwMDAwMDI=")!.lowerBound
        )
    }

    func testTransientNetworkLossRetriesAndCompletesExactlyOnce() async throws {
        AttachmentURLProtocol.requestHandler = { request in
            XCTAssertNil(request.value(forHTTPHeaderField: "Authorization"))
            if AttachmentURLProtocol.requests.count == 1 {
                throw URLError(.networkConnectionLost)
            }
            return HTTPURLResponse(url: request.url!, statusCode: 201, httpVersion: nil,
                                   headerFields: ["ETag": "recovered"])!
        }
        let client = AttachmentTransferClient(session: makeSession())
        let source = try makeSource(contents: Data("recovery".utf8), contentType: "text/plain")
        let sourceURL = await MainActor.run { source.fileURL }
        defer { try? FileManager.default.removeItem(at: sourceURL) }
        let progress = ProgressRecorder()
        let result = try await client.upload(source: source, session: recoverySession()) { progress.append($0) }
        let eTag = await MainActor.run { result.eTag }
        XCTAssertEqual(eTag, "recovered")
        XCTAssertEqual(AttachmentURLProtocol.requests.count, 2)
        XCTAssertEqual(progress.completionCount, 1)
    }

    func testOfflineUploadStopsAfterBoundedRetriesWithoutReportingCompletion() async throws {
        AttachmentURLProtocol.requestHandler = { _ in throw URLError(.notConnectedToInternet) }
        let client = AttachmentTransferClient(session: makeSession())
        let source = try makeSource(contents: Data("offline".utf8), contentType: "text/plain")
        let sourceURL = await MainActor.run { source.fileURL }
        defer { try? FileManager.default.removeItem(at: sourceURL) }
        let progress = ProgressRecorder()
        do {
            _ = try await client.upload(source: source, session: recoverySession()) { progress.append($0) }
            XCTFail("An offline upload must not report success")
        } catch {
            XCTAssertEqual((error as? URLError)?.code, .notConnectedToInternet)
        }
        XCTAssertEqual(AttachmentURLProtocol.requests.count, 3)
        XCTAssertEqual(progress.completionCount, 0)
    }

    func testExpiredUploadAuthorizationDoesNotRetryOrReportCompletion() async throws {
        AttachmentURLProtocol.requestHandler = { request in
            HTTPURLResponse(url: request.url!, statusCode: 403, httpVersion: nil, headerFields: nil)!
        }
        let client = AttachmentTransferClient(session: makeSession())
        let source = try makeSource(contents: Data("expired".utf8), contentType: "text/plain")
        let sourceURL = await MainActor.run { source.fileURL }
        defer { try? FileManager.default.removeItem(at: sourceURL) }
        let progress = ProgressRecorder()
        do {
            _ = try await client.upload(source: source, session: recoverySession()) { progress.append($0) }
            XCTFail("An expired upload URL must not report success")
        } catch {
            XCTAssertEqual(error as? AttachmentTransferError, .blobRequestFailed(403))
        }
        XCTAssertEqual(AttachmentURLProtocol.requests.count, 1)
        XCTAssertEqual(progress.completionCount, 0)
    }

    func testCancellationDuringRetryBackoffStopsFurtherRequests() async throws {
        let firstRequest = expectation(description: "First request fails offline")
        AttachmentURLProtocol.requestHandler = { _ in
            firstRequest.fulfill()
            throw URLError(.notConnectedToInternet)
        }
        let client = AttachmentTransferClient(session: makeSession())
        let source = try makeSource(contents: Data("cancel".utf8), contentType: "text/plain")
        let sourceURL = await MainActor.run { source.fileURL }
        defer { try? FileManager.default.removeItem(at: sourceURL) }
        let uploadSession = recoverySession()
        let progress = ProgressRecorder()
        let upload = Task {
            try await client.upload(source: source, session: uploadSession) { progress.append($0) }
        }
        await fulfillment(of: [firstRequest], timeout: 2)
        upload.cancel()
        do {
            _ = try await upload.value
            XCTFail("Cancelled upload must not report success")
        } catch {
            XCTAssertTrue(error is CancellationError)
        }
        XCTAssertEqual(AttachmentURLProtocol.requests.count, 1)
        XCTAssertEqual(progress.completionCount, 0)
    }

    func testBlockCommitOutageRetriesCommitWithoutReuploadingBlocks() async throws {
        AttachmentURLProtocol.requestHandler = { request in
            let isCommit = request.url!.query!.contains("comp=blocklist")
            let commits = AttachmentURLProtocol.requests.filter { $0.url!.query!.contains("comp=blocklist") }.count
            return HTTPURLResponse(url: request.url!, statusCode: isCommit && commits == 1 ? 503 : 201,
                                   httpVersion: nil, headerFields: nil)!
        }
        let client = AttachmentTransferClient(session: makeSession())
        let source = try makeSource(contents: Data("block".utf8), contentType: "text/plain")
        let sourceURL = await MainActor.run { source.fileURL }
        defer { try? FileManager.default.removeItem(at: sourceURL) }
        let progress = ProgressRecorder()
        _ = try await client.upload(source: source, session: recoverySession(transferMode: "block")) { progress.append($0) }
        XCTAssertEqual(AttachmentURLProtocol.requests.count, 3, "One block and two commit attempts")
        XCTAssertEqual(progress.completionCount, 1)
    }

    func testFailedBlockNeverCommitsOrReportsCompletion() async throws {
        AttachmentURLProtocol.requestHandler = { request in
            XCTAssertFalse(request.url!.query!.contains("comp=blocklist"))
            return HTTPURLResponse(url: request.url!, statusCode: 503, httpVersion: nil, headerFields: nil)!
        }
        let client = AttachmentTransferClient(session: makeSession())
        let source = try makeSource(contents: Data("block".utf8), contentType: "text/plain")
        let sourceURL = await MainActor.run { source.fileURL }
        defer { try? FileManager.default.removeItem(at: sourceURL) }
        let progress = ProgressRecorder()
        do {
            _ = try await client.upload(source: source, session: recoverySession(transferMode: "block")) { progress.append($0) }
            XCTFail("A failed block must not report a completed attachment")
        } catch {
            XCTAssertEqual(error as? AttachmentTransferError, .blobRequestFailed(503))
        }
        XCTAssertEqual(AttachmentURLProtocol.requests.count, 3)
        XCTAssertEqual(progress.completionCount, 0)
    }

    private func recoverySession(transferMode: String = "single") -> AttachmentUploadSession {
        makeUploadSession(uploadUrl: URL(string: "https://storage.example.test/container/blob?sas=test")!,
                          transferMode: transferMode, blockSizeBytes: 8, blockUploadConcurrency: 1)
    }

    private func makeSession() -> URLSession {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [AttachmentURLProtocol.self]
        return URLSession(configuration: configuration)
    }

    private func makeSource(contents: Data, contentType: String) throws -> AttachmentUploadSource {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString)
            .appendingPathExtension("tmp")
        try contents.write(to: url)
        return AttachmentUploadSource(
            fileURL: url,
            fileName: url.lastPathComponent,
            contentType: contentType,
            sizeBytes: Int64(contents.count)
        )
    }

    private func makeUploadSession(
        uploadUrl: URL,
        transferMode: String,
        blockSizeBytes: Int64? = nil,
        blockUploadConcurrency: Int? = nil,
        requiredHeaders: [String: String]? = nil
    ) -> AttachmentUploadSession {
        AttachmentUploadSession(
            attachment: TaskAttachment(
                id: 10,
                workspaceId: 5,
                taskId: 20,
                fileName: "file.txt",
                originalFileName: "file.txt",
                contentType: nil,
                sizeBytes: 5,
                uploadStatus: "pending",
                isCloudAttachment: true,
                createdAt: nil,
                completedAt: nil,
                deletedAt: nil
            ),
            uploadUrl: uploadUrl,
            expiresAt: nil,
            transferMode: transferMode,
            singleUploadThresholdBytes: nil,
            blockSizeBytes: blockSizeBytes,
            blockUploadConcurrency: blockUploadConcurrency,
            maxFileSizeBytes: nil,
            requiredHeaders: requiredHeaders
        )
    }
}

private final class ProgressRecorder: @unchecked Sendable {
    private let lock = NSLock()
    private var values: [Double] = []

    func append(_ value: Double) {
        lock.lock()
        values.append(value)
        lock.unlock()
    }

    var last: Double? {
        lock.lock()
        let value = values.last
        lock.unlock()
        return value
    }

    var completionCount: Int {
        lock.lock()
        defer { lock.unlock() }
        return values.filter { $0 == 1 }.count
    }
}

private final class AttachmentURLProtocol: URLProtocol {
    nonisolated(unsafe) static var requestHandler: ((URLRequest) throws -> HTTPURLResponse)?
    nonisolated(unsafe) static var requests: [URLRequest] = []

    override class func canInit(with request: URLRequest) -> Bool {
        true
    }

    override class func canonicalRequest(for request: URLRequest) -> URLRequest {
        request
    }

    override func startLoading() {
        Self.requests.append(request)
        do {
            guard let response = try Self.requestHandler?(request) else {
                XCTFail("Missing request handler")
                return
            }
            client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            client?.urlProtocol(self, didLoad: Data())
            client?.urlProtocolDidFinishLoading(self)
        } catch {
            client?.urlProtocol(self, didFailWithError: error)
        }
    }

    override func stopLoading() {}
}

private func attachmentRequestBody(_ request: URLRequest) -> Data? {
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
