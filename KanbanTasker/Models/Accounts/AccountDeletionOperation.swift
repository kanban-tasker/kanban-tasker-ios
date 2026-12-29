import Foundation

nonisolated struct AccountDeletionOperation: Codable, Equatable, Sendable {
    var state: String
    var deleted: Bool
    var failureCode: String?
    var retryAfterSeconds: Int
    var statusReceipt: String?
    var operationId: String? = nil
    var warnings: [String]? = nil
    var warningCodes: [String]? = nil
    // Client-only deadline derived from Retry-After; never used as server authority.
    var retryNotBefore: Date? = nil

    var isComplete: Bool { state == "completed" && deleted }
    var needsAppleAuthorization: Bool { state == "reauthorization_required" && !deleted }
    var completionNotice: String {
        (["Account deleted."] + (warnings ?? []).filter { !$0.isEmpty }).joined(separator: " ")
    }

    func validated() throws -> Self {
        guard ["pending", "reauthorization_required", "reconciliation_required", "completed"].contains(state),
              deleted == (state == "completed"), (0...300).contains(retryAfterSeconds),
              (statusReceipt?.count ?? 0) <= 2048,
              let operationId, !operationId.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty, operationId.count <= 128,
              (warnings?.count ?? 0) <= 20, warnings?.allSatisfy({ $0.count <= 2048 }) != false else {
            throw AccountDeletionClientError.invalidResponse
        }
        return self
    }
}

enum AccountDeletionClientError: LocalizedError {
    case invalidResponse
    case unavailable(Int)
    case secureStorage
    case ownershipChanged
    case retryDeferred(Date)

    var errorDescription: String? {
        switch self {
        case .invalidResponse: "The account deletion status could not be verified. Check its status again."
        case .unavailable: "Account deletion could not be reached. Check its status before trying again."
        case .secureStorage: "Deletion recovery could not be saved securely. Unlock this device and try again."
        case .ownershipChanged: "The signed-in account changed. Reopen account settings."
        case .retryDeferred: "Wait for the current deletion cooldown before checking again."
        }
    }
}
