import Foundation

@MainActor
protocol AccountDeletionTransport {
    func supportsDurableDeletion() async throws -> Bool
    func current() async throws -> AccountDeletionOperation?
    func begin(_ request: AccountDeletionRequest) async throws -> AccountDeletionOperation
    func status(receipt: String) async throws -> AccountDeletionOperation
    func acknowledge(receipt: String) async throws -> AccountDeletionOperation
    func reauthorize(appleCode: String) async throws -> AccountDeletionOperation
    func legacyDelete(_ request: AccountDeletionRequest) async throws -> AccountDeletionResult
}

/// A frozen account/environment owns the credential source. Receipt-only reads never
/// refresh authentication; destructive requests are never automatically replayed.
@MainActor
final class AccountDeletionAPI: AccountDeletionTransport {
    private let baseURL: URL
    private let headers: [String: String]
    private let session: URLSession
    private let authenticatedHeaders: (@MainActor () async throws -> [String: String])?
    private let ownsContext: @MainActor () -> Bool

    init(baseURL: URL, headers: [String: String], session: URLSession = .shared,
         authenticatedHeaders: (@MainActor () async throws -> [String: String])? = nil,
         ownsContext: @escaping @MainActor () -> Bool = { true }) {
        self.baseURL = baseURL
        self.headers = headers
        self.session = session
        self.authenticatedHeaders = authenticatedHeaders
        self.ownsContext = ownsContext
    }

    func supportsDurableDeletion() async throws -> Bool {
        let (data, response) = try await request("capabilities")
        if response.statusCode == 404 { return false }
        try requireSuccess(response)
        let capabilities = try JSONDecoder().decode(Capabilities.self, from: data)
        guard capabilities.durableDeletion, capabilities.version == 1 else {
            throw AccountDeletionClientError.invalidResponse
        }
        return true
    }

    func current() async throws -> AccountDeletionOperation? {
        let (data, response) = try await request("operations/current")
        if response.statusCode == 404,
           (try? JSONDecoder().decode(Problem.self, from: data).code) == "account_deletion_operation_not_found" {
            return nil
        }
        try requireSuccess(response)
        return try withRetryDeadline(decode(data), response: response)
    }

    func begin(_ body: AccountDeletionRequest) async throws -> AccountDeletionOperation {
        try await operation("operations", body: JSONEncoder().encode(body))
    }

    func status(receipt: String) async throws -> AccountDeletionOperation {
        try await operation("operations/status", body: JSONEncoder().encode(StatusRequest(statusReceipt: receipt)), authenticated: false)
    }

    func reauthorize(appleCode: String) async throws -> AccountDeletionOperation {
        try await operation("operations/reauthorize", body: JSONEncoder().encode(AppleRequest(
            appleAuthorizationCode: appleCode, appleAuthorizationCodeClient: "ios")))
    }

    func acknowledge(receipt: String) async throws -> AccountDeletionOperation {
        try await operation("operations/acknowledge", body: JSONEncoder().encode(StatusRequest(statusReceipt: receipt)))
    }

    func legacyDelete(_ body: AccountDeletionRequest) async throws -> AccountDeletionResult {
        let (data, response) = try await request("", body: JSONEncoder().encode(body))
        try requireSuccess(response)
        return try JSONDecoder().decode(AccountDeletionResult.self, from: data)
    }

    private func operation(_ suffix: String, body: Data, authenticated: Bool = true) async throws -> AccountDeletionOperation {
        let (data, response) = try await request(suffix, body: body, authenticated: authenticated)
        try requireSuccess(response)
        return try withRetryDeadline(decode(data), response: response)
    }

    private func decode(_ data: Data) throws -> AccountDeletionOperation {
        try JSONDecoder().decode(AccountDeletionOperation.self, from: data).validated()
    }

    private func request(_ suffix: String, body: Data? = nil, authenticated: Bool = true) async throws -> (Data, HTTPURLResponse) {
        try requireOwner()
        let path = "api/v1/account/deletion" + (suffix.isEmpty ? "" : "/" + suffix)
        var request = URLRequest(url: baseURL.appendingPathComponent(path))
        request.httpMethod = body == nil ? "GET" : "POST"
        request.httpBody = body
        request.timeoutInterval = 30
        request.cachePolicy = .reloadIgnoringLocalCacheData
        if authenticated {
            var currentHeaders = headers
            if let authenticatedHeaders { currentHeaders = try await authenticatedHeaders() }
            try requireOwner()
            for (name, value) in currentHeaders { request.setValue(value, forHTTPHeaderField: name) }
        }
        if body != nil { request.setValue("application/json", forHTTPHeaderField: "Content-Type") }
        let (data, response) = try await session.data(for: request)
        try requireOwner()
        guard let http = response as? HTTPURLResponse else { throw AccountDeletionClientError.invalidResponse }
        return (data, http)
    }

    private func requireOwner() throws {
        try Task.checkCancellation()
        guard ownsContext() else { throw AccountDeletionClientError.ownershipChanged }
    }

    private func requireSuccess(_ response: HTTPURLResponse) throws {
        guard (200..<300).contains(response.statusCode) else {
            if let deadline = retryDeadline(response) {
                throw AccountDeletionClientError.retryDeferred(deadline)
            }
            throw AccountDeletionClientError.unavailable(response.statusCode)
        }
    }

    private func withRetryDeadline(_ value: AccountDeletionOperation, response: HTTPURLResponse) -> AccountDeletionOperation {
        var result = value
        result.retryNotBefore = retryDeadline(response)
        return result
    }

    private func retryDeadline(_ response: HTTPURLResponse) -> Date? {
        guard let value = response.value(forHTTPHeaderField: "Retry-After") else { return nil }
        if let seconds = TimeInterval(value), seconds.isFinite, seconds >= 0 {
            return Date().addingTimeInterval(seconds)
        }
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = TimeZone(secondsFromGMT: 0)
        formatter.dateFormat = "EEE, dd MMM yyyy HH:mm:ss zzz"
        return formatter.date(from: value)
    }

    private struct Capabilities: Decodable { var durableDeletion: Bool; var version: Int }
    private struct Problem: Decodable { var code: String? }
    private struct StatusRequest: Encodable { var statusReceipt: String }
    private struct AppleRequest: Encodable { var appleAuthorizationCode: String; var appleAuthorizationCodeClient: String }
}
