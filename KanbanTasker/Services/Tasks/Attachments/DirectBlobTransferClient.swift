import Foundation

actor DirectBlobTransferClient {
    private let session: URLSession
    private let maxRetries = 3

    init(session: URLSession = .shared) {
        self.session = session
    }

    func upload(
        fileURL: URL,
        sizeBytes: Int64,
        contentType: String,
        uploadURL: URL,
        requiredHeaders: [String: String],
        progress: @escaping @Sendable (Double) -> Void
    ) async throws -> AttachmentTransferResult {
        try Task.checkCancellation()
        var request = URLRequest(url: uploadURL)
        request.httpMethod = "PUT"
        for (name, value) in requiredHeaders {
            request.setValue(value, forHTTPHeaderField: name)
        }
        request.setValue(contentType, forHTTPHeaderField: "Content-Type")
        let uploadRequest = request

        let response = try await retrying {
            try Task.checkCancellation()
            let response = try await self.uploadFile(uploadRequest, from: fileURL, progress: progress)
            try Self.validate(response)
            return response
        }

        progress(1)
        return AttachmentTransferResult(
            eTag: (response as? HTTPURLResponse)?.value(forHTTPHeaderField: "ETag"),
            sizeBytes: sizeBytes
        )
    }

    private func uploadFile(
        _ request: URLRequest,
        from fileURL: URL,
        progress: @escaping @Sendable (Double) -> Void
    ) async throws -> URLResponse {
        let taskBox = DirectBlobUploadTaskBox()
        let progressTaskBox = DirectBlobProgressTaskBox()

        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                let task = session.uploadTask(with: request, fromFile: fileURL) { _, response, error in
                    progressTaskBox.cancel()
                    if let error {
                        continuation.resume(throwing: error)
                        return
                    }
                    guard let response else {
                        continuation.resume(throwing: URLError(.badServerResponse))
                        return
                    }
                    continuation.resume(returning: response)
                }
                taskBox.set(task)
                progressTaskBox.set(Task {
                    while !Task.isCancelled {
                        let fraction = taskBox.fractionCompleted
                        if fraction.isFinite, fraction > 0 {
                            progress(min(0.95, max(0, fraction)))
                        }
                        try? await Task.sleep(nanoseconds: 100_000_000)
                    }
                })
                task.resume()
            }
        } onCancel: {
            taskBox.cancel()
            progressTaskBox.cancel()
        }
    }

    private func retrying<T>(_ operation: @escaping @Sendable () async throws -> T) async throws -> T {
        var lastError: Error?
        for attempt in 0..<maxRetries {
            do {
                return try await operation()
            } catch {
                if error is CancellationError || Task.isCancelled || Self.isCancelled(error) {
                    throw CancellationError()
                }
                lastError = error
                guard Self.isTransient(error), attempt < maxRetries - 1 else { throw error }
                try await Task.sleep(nanoseconds: UInt64(250_000_000 * (attempt + 1)))
            }
        }
        throw lastError ?? URLError(.unknown)
    }

    private static func validate(_ response: URLResponse) throws {
        guard let response = response as? HTTPURLResponse else { return }
        guard (200..<300).contains(response.statusCode) else {
            throw AttachmentTransferError.blobRequestFailed(response.statusCode)
        }
    }

    private static func isTransient(_ error: Error) -> Bool {
        if let transferError = error as? AttachmentTransferError {
            return transferError.isTransient
        }
        guard let urlError = error as? URLError else { return false }
        switch urlError.code {
        case .timedOut, .cannotFindHost, .cannotConnectToHost, .networkConnectionLost,
             .notConnectedToInternet, .dnsLookupFailed:
            return true
        default:
            return false
        }
    }

    private static func isCancelled(_ error: Error) -> Bool {
        (error as? URLError)?.code == .cancelled
    }
}

private final class DirectBlobUploadTaskBox: @unchecked Sendable {
    private let lock = NSLock()
    nonisolated(unsafe) private var task: URLSessionUploadTask?

    nonisolated func set(_ task: URLSessionUploadTask) {
        lock.lock()
        self.task = task
        lock.unlock()
    }

    nonisolated func cancel() {
        lock.lock()
        let task = task
        self.task = nil
        lock.unlock()
        task?.cancel()
    }

    nonisolated var fractionCompleted: Double {
        lock.lock()
        let value = task?.progress.fractionCompleted ?? 0
        lock.unlock()
        return value
    }
}

private final class DirectBlobProgressTaskBox: @unchecked Sendable {
    private let lock = NSLock()
    nonisolated(unsafe) private var task: Task<Void, Never>?

    nonisolated func set(_ task: Task<Void, Never>) {
        lock.lock()
        self.task = task
        lock.unlock()
    }

    nonisolated func cancel() {
        lock.lock()
        let task = task
        self.task = nil
        lock.unlock()
        task?.cancel()
    }
}
