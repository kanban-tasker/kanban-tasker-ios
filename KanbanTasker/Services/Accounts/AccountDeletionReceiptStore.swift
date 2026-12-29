import CryptoKit
import Foundation
import Observation
import Security

/// In-process invalidation only; never contains an account identifier or receipt.
@MainActor
@Observable
final class AccountDeletionRecoveryChanges {
    static let shared = AccountDeletionRecoveryChanges()
    private(set) var revision = 0

    fileprivate func invalidate() { revision &+= 1 }
}

nonisolated struct AccountDeletionRecoveryRecord: Codable, Equatable, Sendable {
    var receipt: String?
    var requestMayHaveBeenAccepted: Bool
    // This identifier cannot authorize status reads or deletion. Replacing the
    // record atomically removes the secret before matching-owner UI cleanup.
    var completedOperationID: String? = nil
    var operationID: String? = nil
    var receiptAcknowledged: Bool? = nil
    var completionWarnings: [String]? = nil
    var nextCheckAt: Date? = nil
    var cleanupStarted: Bool? = nil
}

@MainActor
protocol AccountDeletionRecoveryStoring {
    func read() async throws -> AccountDeletionRecoveryRecord?
    func write(_ record: AccountDeletionRecoveryRecord) async throws
    func clear() async throws
}

/// One FIFO for all accounts: the recovery index is shared per environment.
/// Keep record/index operations and conditional updates together off the main actor.
@MainActor
final class AccountDeletionReceiptStore: AccountDeletionRecoveryStoring {
    private static let queue = DispatchQueue(label: "KanbanTasker.account-recovery", qos: .userInitiated)
    private let keychain: RecoveryKeychain
    private let requiresIndex: Bool
    private enum Snapshot: Sendable {
        case unread
        case loaded(AccountDeletionRecoveryRecord?)
    }
    private var snapshot = Snapshot.unread

    init(baseURL: URL, accountID: Int, requiresIndex: Bool = false) {
        keychain = RecoveryKeychain(baseURL: baseURL, accountID: accountID)
        self.requiresIndex = requiresIndex
    }

    private static func perform<T: Sendable>(_ work: @escaping @Sendable () throws -> T) async throws -> T {
        try await withCheckedThrowingContinuation { continuation in
            queue.async { continuation.resume(with: Result { try work() }) }
        }
    }

    func read() async throws -> AccountDeletionRecoveryRecord? {
        let record = try await Self.perform { [keychain, requiresIndex] in
            if requiresIndex { try keychain.requireIndex() }
            return try keychain.read()
        }
        snapshot = .loaded(record)
        return record
    }

    func write(_ record: AccountDeletionRecoveryRecord) async throws {
        try await replace(with: record)
    }

    func clear() async throws {
        try await replace(with: nil)
    }

    private func replace(with record: AccountDeletionRecoveryRecord?) async throws {
        try Task.checkCancellation()
        // A write can change the record even if the subsequent index update fails.
        defer { AccountDeletionRecoveryChanges.shared.invalidate() }
        try await Self.perform { [keychain, requiresIndex, snapshot] in
            if requiresIndex { try keychain.requireIndex() }
            if case .loaded(let prior) = snapshot, try keychain.read() != prior {
                throw AccountDeletionClientError.ownershipChanged
            }
            if let record { try keychain.write(record) }
            else { try keychain.clear() }
        }
        snapshot = .loaded(record)
    }

    static func latestAccountID(baseURL: URL) async throws -> Int? {
        try await perform { try RecoveryKeychain.latestAccountID(baseURL: baseURL) }
    }

    static func hasSavedRecovery(baseURL: URL) async throws -> Bool {
        try await perform { try RecoveryKeychain.hasSavedRecovery(baseURL: baseURL) }
    }
}

private nonisolated struct RecoveryKeychain: Sendable {
    private let account: String
    private let accountID: Int
    private let environment: String
    private let service = "KanbanTasker.AccountDeletionRecovery.v1"

    init(baseURL: URL, accountID: Int) {
        self.accountID = accountID
        environment = Self.environmentKey(baseURL)
        let scope = "\(baseURL.absoluteString.trimmingCharacters(in: CharacterSet(charactersIn: "/")))|\(accountID)"
        account = SHA256.hash(data: Data(scope.utf8)).map { String(format: "%02x", $0) }.joined()
    }

    func read() throws -> AccountDeletionRecoveryRecord? {
        var query = itemQuery
        query[kSecReturnData as String] = true
        query[kSecMatchLimit as String] = kSecMatchLimitOne
        var result: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &result)
        if status == errSecItemNotFound { return nil }
        guard status == errSecSuccess, let data = result as? Data,
              let record = try? JSONDecoder().decode(AccountDeletionRecoveryRecord.self, from: data) else {
            throw AccountDeletionClientError.secureStorage
        }
        if let operationID = record.completedOperationID {
            guard record.receipt == nil, !record.requestMayHaveBeenAccepted else {
                throw AccountDeletionClientError.secureStorage
            }
            _ = try AccountDeletionOperation(state: "completed", deleted: true, failureCode: nil,
                retryAfterSeconds: 0, statusReceipt: nil, operationId: operationID,
                warnings: record.completionWarnings).validated()
        }
        return record
    }

    func write(_ record: AccountDeletionRecoveryRecord) throws {
        let data = try JSONEncoder().encode(record)
        let update = SecItemUpdate(itemQuery as CFDictionary, [kSecValueData as String: data] as CFDictionary)
        if update != errSecSuccess {
            guard update == errSecItemNotFound else { throw AccountDeletionClientError.secureStorage }
            var query = itemQuery
            query[kSecValueData as String] = data
            query[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
            guard SecItemAdd(query as CFDictionary, nil) == errSecSuccess else { throw AccountDeletionClientError.secureStorage }
        }
        let pointer = try JSONEncoder().encode(accountID)
        let query = Self.indexQuery(environment)
        let indexed = SecItemUpdate(query as CFDictionary, [kSecValueData as String: pointer] as CFDictionary)
        if indexed == errSecSuccess { return }
        guard indexed == errSecItemNotFound else { throw AccountDeletionClientError.secureStorage }
        var index = query
        index[kSecValueData as String] = pointer
        index[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
        guard SecItemAdd(index as CFDictionary, nil) == errSecSuccess else { throw AccountDeletionClientError.secureStorage }
    }

    func clear() throws {
        let indexedOwner = try Self.readIndex(environment)
        let status = SecItemDelete(itemQuery as CFDictionary)
        guard status == errSecSuccess || status == errSecItemNotFound else { throw AccountDeletionClientError.secureStorage }
        if indexedOwner == accountID {
            // Only an index is removed here. Another account's receipt is untouched.
            _ = SecItemDelete(Self.indexQuery(environment) as CFDictionary)
        }
    }

    func requireIndex() throws {
        guard try Self.readIndex(environment) == accountID else { throw AccountDeletionClientError.ownershipChanged }
    }

    private var itemQuery: [String: Any] {
        [kSecClass as String: kSecClassGenericPassword, kSecAttrService as String: service, kSecAttrAccount as String: account]
    }

    /// A device-local environment index permits read-only recovery after the server
    /// revokes the session. It is not used to choose credentials or mutate an account.
    static func latestAccountID(baseURL: URL) throws -> Int? {
        try readIndex(environmentKey(baseURL))
    }

    /// An index alone can outlive its record if secure-storage cleanup is interrupted.
    /// Completed checkpoints are retained for owner-fenced local cleanup, but are
    /// not unresolved requests. Reading never clears or chooses an identity.
    static func hasSavedRecovery(baseURL: URL) throws -> Bool {
        guard let owner = try latestAccountID(baseURL: baseURL) else { return false }
        guard let record = try RecoveryKeychain(baseURL: baseURL, accountID: owner).read() else { return false }
        return record.completedOperationID == nil
    }

    private static func readIndex(_ environment: String) throws -> Int? {
        var query = indexQuery(environment)
        query[kSecReturnData as String] = true
        query[kSecMatchLimit as String] = kSecMatchLimitOne
        var result: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &result)
        if status == errSecItemNotFound { return nil }
        guard status == errSecSuccess, let data = result as? Data,
              let accountID = try? JSONDecoder().decode(Int.self, from: data), accountID > 0 else {
            throw AccountDeletionClientError.secureStorage
        }
        return accountID
    }

    private static func environmentKey(_ url: URL) -> String {
        SHA256.hash(data: Data(url.absoluteString.utf8)).map { String(format: "%02x", $0) }.joined()
    }

    private static func indexQuery(_ environment: String) -> [String: Any] {
        [kSecClass as String: kSecClassGenericPassword, kSecAttrService as String: "KanbanTasker.AccountDeletionRecovery.Index.v1", kSecAttrAccount as String: environment]
    }
}
