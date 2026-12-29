import Foundation

@MainActor
enum AccountDeletionLocalCleanup {
    /// Revalidate after storage awaits. Session erasure and owner-scoped UI
    /// cleanup remain one synchronous MainActor operation.
    static func finish(accountID: Int, persistence: any AccountDeletionRecoveryStoring,
                       ownsSession: () -> Bool = { true },
                       currentAccountID: () -> Int?, clearSession: (Int) throws -> Void,
                       cleanup: (String) throws -> Void) async throws -> Bool {
        guard var record = try await persistence.read(), let operationID = record.completedOperationID,
              record.receipt == nil, !record.requestMayHaveBeenAccepted else { return false }
        let operation = try AccountDeletionOperation(state: "completed", deleted: true, failureCode: nil,
            retryAfterSeconds: 0, statusReceipt: nil, operationId: operationID,
            warnings: record.completionWarnings).validated()
        let current = currentAccountID()
        guard ownsSession(), current == accountID || (current == nil && record.cleanupStarted == true) else { return false }
        record.cleanupStarted = true
        try await persistence.write(record)
        try Task.checkCancellation()
        guard ownsSession(), currentAccountID() == current else { throw AccountDeletionClientError.ownershipChanged }
        if current == accountID { try clearSession(accountID) }
        guard currentAccountID() == nil else { throw AccountDeletionClientError.ownershipChanged }
        try cleanup(operation.completionNotice)
        guard currentAccountID() == nil, try await persistence.read() == record, currentAccountID() == nil else {
            throw AccountDeletionClientError.ownershipChanged
        }
        try await persistence.clear()
        return true
    }
}
