import Foundation

actor AttachmentTransferClient {
    private let session: URLSession
    private let directBlobTransferClient: DirectBlobTransferClient
    private let maxRetries = 3

    init(session: URLSession = .shared) {
        self.session = session
        self.directBlobTransferClient = DirectBlobTransferClient(session: session)
    }

    func upload(
        source: AttachmentUploadSource,
        session uploadSession: AttachmentUploadSession,
        staged: StagedAttachmentUpload? = nil,
        progress: @escaping @Sendable (Double) -> Void
    ) async throws -> AttachmentTransferResult {
        // The editor can close or cancel while URLSession or a block retry
        // still reads the file. Release this second owner only after I/O ends.
        defer { withExtendedLifetime(staged) {} }
        guard let uploadURL = uploadSession.uploadUrl else { throw URLError(.badURL) }
        if uploadSession.usesBlockUpload {
            return try await uploadBlocks(source: source, uploadSession: uploadSession, uploadURL: uploadURL, progress: progress)
        }
        return try await uploadSingle(source: source, uploadSession: uploadSession, uploadURL: uploadURL, progress: progress)
    }

    private func uploadSingle(
        source: AttachmentUploadSource,
        uploadSession: AttachmentUploadSession,
        uploadURL: URL,
        progress: @escaping @Sendable (Double) -> Void
    ) async throws -> AttachmentTransferResult {
        try await directBlobTransferClient.upload(
            fileURL: source.fileURL,
            sizeBytes: source.sizeBytes,
            contentType: source.contentType,
            uploadURL: uploadURL,
            requiredHeaders: uploadSession.requiredHeaders ?? [:],
            progress: progress
        )
    }

    // The Azure Put Block List limit applies to block transfers only. Check it
    // before allocating IDs and descriptors, without rounding up via addition.
    nonisolated static func blockCount(sizeBytes: Int64, blockSizeBytes: Int64) throws -> Int {
        guard sizeBytes >= 0, blockSizeBytes > 0 else { throw URLError(.badServerResponse) }
        let count = sizeBytes == 0 ? 0 : 1 + (sizeBytes - 1) / blockSizeBytes
        guard count <= 50_000 else { throw URLError(.dataLengthExceedsMaximum) }
        return Int(count)
    }

    private func uploadBlocks(
        source: AttachmentUploadSource,
        uploadSession: AttachmentUploadSession,
        uploadURL: URL,
        progress: @escaping @Sendable (Double) -> Void
    ) async throws -> AttachmentTransferResult {
        let blockSizeBytes = uploadSession.blockSizeBytes ?? 8 * 1024 * 1024
        let totalBlocks = try Self.blockCount(sizeBytes: source.sizeBytes, blockSizeBytes: blockSizeBytes)
        let blockSize = Int(blockSizeBytes)
        let totalBytes = max(1, source.sizeBytes)
        let blockIds = (0..<totalBlocks).map(Self.blockId(for:))
        var uploadedBytes: Int64 = 0
        let concurrency = max(1, min(uploadSession.blockUploadConcurrency ?? 2, 3))
        let blockDescriptors = (0..<totalBlocks).map { index in
            BlockUploadDescriptor(
                index: index,
                id: blockIds[index],
                offset: Int64(index * blockSize),
                byteCount: min(blockSize, max(0, Int(source.sizeBytes - Int64(index * blockSize))))
            )
        }
        var nextIndex = 0

        try await withThrowingTaskGroup(of: BlockUploadResult.self) { group in
            func enqueueNext() {
                guard nextIndex < blockDescriptors.count else { return }
                let descriptor = blockDescriptors[nextIndex]
                nextIndex += 1
                group.addTask {
                    try await self.uploadBlock(source: source, uploadSession: uploadSession,
                        uploadURL: uploadURL, descriptor: descriptor)
                }
            }

            for _ in 0..<min(concurrency, blockDescriptors.count) {
                enqueueNext()
            }

            while let result = try await group.next() {
                uploadedBytes += result.byteCount
                progress(min(0.95, Double(uploadedBytes) / Double(totalBytes)))
                enqueueNext()
            }
        }

        let commitResponse = try await commitBlockList(
            blockIds: blockIds,
            contentType: source.contentType,
            uploadSession: uploadSession,
            uploadURL: uploadURL
        )
        progress(1)
        return AttachmentTransferResult(
            eTag: (commitResponse as? HTTPURLResponse)?.value(forHTTPHeaderField: "ETag"),
            sizeBytes: source.sizeBytes
        )
    }

    private func commitBlockList(
        blockIds: [String],
        contentType: String,
        uploadSession: AttachmentUploadSession,
        uploadURL: URL
    ) async throws -> URLResponse {
        let xml = """
        <?xml version="1.0" encoding="utf-8"?><BlockList>\(blockIds.map { "<Latest>\($0)</Latest>" }.joined())</BlockList>
        """
        let url = try Self.urlByAddingQueryItems([URLQueryItem(name: "comp", value: "blocklist")], to: uploadURL)
        var request = URLRequest(url: url)
        request.httpMethod = "PUT"
        Self.applyBlockHeaders(uploadSession.requiredHeaders, to: &request)
        request.setValue("application/xml", forHTTPHeaderField: "Content-Type")
        request.setValue(contentType, forHTTPHeaderField: "x-ms-blob-content-type")
        let commitRequest = request

        return try await retrying {
            try Task.checkCancellation()
            let (_, response) = try await self.session.upload(for: commitRequest, from: Data(xml.utf8))
            try Self.validateBlobResponse(response)
            return response
        }
    }

    private func uploadBlock(
        source: AttachmentUploadSource,
        uploadSession: AttachmentUploadSession,
        uploadURL: URL,
        descriptor: BlockUploadDescriptor
    ) async throws -> BlockUploadResult {
        try Task.checkCancellation()
        let data = try Self.readBlock(from: source.fileURL, offset: descriptor.offset, byteCount: descriptor.byteCount)
        guard !data.isEmpty else {
            return BlockUploadResult(index: descriptor.index, byteCount: 0)
        }

        let url = try Self.urlByAddingQueryItems(
            [
                URLQueryItem(name: "comp", value: "block"),
                URLQueryItem(name: "blockid", value: descriptor.id)
            ],
            to: uploadURL
        )
        var request = URLRequest(url: url)
        request.httpMethod = "PUT"
        Self.applyBlockHeaders(uploadSession.requiredHeaders, to: &request)
        request.setValue("application/octet-stream", forHTTPHeaderField: "Content-Type")
        let blockRequest = request

        try await retrying {
            try Task.checkCancellation()
            let (_, response) = try await self.session.upload(for: blockRequest, from: data)
            try Self.validateBlobResponse(response)
        }
        return BlockUploadResult(index: descriptor.index, byteCount: Int64(data.count))
    }

    private func retrying<T>(_ operation: @escaping @Sendable () async throws -> T) async throws -> T {
        var lastError: Error?
        for attempt in 0..<maxRetries {
            do {
                return try await operation()
            } catch {
                if error is CancellationError { throw error }
                lastError = error
                guard Self.isTransient(error), attempt < maxRetries - 1 else { throw error }
                try await Task.sleep(nanoseconds: UInt64(250_000_000 * (attempt + 1)))
            }
        }
        throw lastError ?? URLError(.unknown)
    }

    private static func readBlock(from fileURL: URL, offset: Int64, byteCount: Int) throws -> Data {
        guard byteCount > 0 else { return Data() }
        let handle = try FileHandle(forReadingFrom: fileURL)
        defer { try? handle.close() }
        try handle.seek(toOffset: UInt64(offset))
        return try handle.read(upToCount: byteCount) ?? Data()
    }

    private static func applyBlockHeaders(_ headers: [String: String]?, to request: inout URLRequest) {
        for (name, value) in headers ?? [:] {
            // x-ms-blob-type selects Put Blob. Sending it with a block list can
            // store the XML itself instead of committing the uploaded blocks.
            if name.caseInsensitiveCompare("x-ms-blob-type") == .orderedSame ||
                name.caseInsensitiveCompare("Content-Type") == .orderedSame { continue }
            request.setValue(value, forHTTPHeaderField: name)
        }
    }

    private static func validateBlobResponse(_ response: URLResponse) throws {
        guard let http = response as? HTTPURLResponse else { return }
        guard (200..<300).contains(http.statusCode) else {
            throw AttachmentTransferError.blobRequestFailed(http.statusCode)
        }
    }

    private static func isTransient(_ error: Error) -> Bool {
        if let transferError = error as? AttachmentTransferError {
            return transferError.isTransient
        }
        if let urlError = error as? URLError {
            switch urlError.code {
            case .timedOut, .cannotFindHost, .cannotConnectToHost, .networkConnectionLost, .notConnectedToInternet, .dnsLookupFailed:
                return true
            default:
                return false
            }
        }
        return false
    }

    private static func blockId(for index: Int) -> String {
        Data(String(format: "block-%08d", index).utf8).base64EncodedString()
    }

    private static func urlByAddingQueryItems(_ items: [URLQueryItem], to url: URL) throws -> URL {
        guard var components = URLComponents(url: url, resolvingAgainstBaseURL: false) else {
            throw AttachmentTransferError.invalidUploadURL
        }
        // Decoding and rebuilding a signed query can turn %2B into "+", which
        // Azure interprets as a space. Encode only the new block parameters.
        var parameters = URLComponents()
        parameters.queryItems = items
        guard let suffix = parameters.percentEncodedQuery else {
            throw AttachmentTransferError.invalidUploadURL
        }
        let original = components.percentEncodedQuery ?? ""
        components.percentEncodedQuery = (original.isEmpty ? "" : original + "&")
            + suffix.replacingOccurrences(of: "+", with: "%2B")
        guard let result = components.url else {
            throw AttachmentTransferError.invalidUploadURL
        }
        return result
    }
}

private struct BlockUploadDescriptor: Sendable {
    var index: Int
    var id: String
    var offset: Int64
    var byteCount: Int
}

private struct BlockUploadResult: Sendable {
    var index: Int
    var byteCount: Int64
}

enum AttachmentTransferError: LocalizedError, Equatable {
    case invalidUploadURL
    case blobRequestFailed(Int)

    var errorDescription: String? {
        switch self {
        case .invalidUploadURL:
            "Attachment upload URL is invalid."
        case .blobRequestFailed(let status):
            "Attachment upload failed with status \(status)."
        }
    }

    var isTransient: Bool {
        switch self {
        case .blobRequestFailed(let status):
            status == 408 || status == 429 || status >= 500
        case .invalidUploadURL:
            false
        }
    }
}
