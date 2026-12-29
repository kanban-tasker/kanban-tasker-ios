import Foundation

/// Compare the original record and environment index before every local mutation.
/// A delayed read-only response may not displace another account's recovery entry.
@MainActor
final class ScopedDeletionRecoveryStore: AccountDeletionRecoveryStoring {
    private let inner: any AccountDeletionRecoveryStoring
    private let ownsIndex: () -> Bool
    private var expected: AccountDeletionRecoveryRecord?

    init(inner: any AccountDeletionRecoveryStoring, ownsIndex: @escaping () -> Bool) async throws {
        self.inner = inner
        self.ownsIndex = ownsIndex
        expected = try await inner.read()
        try await requireCurrent()
    }

    func read() async throws -> AccountDeletionRecoveryRecord? {
        try await requireCurrent()
        return expected
    }

    func write(_ record: AccountDeletionRecoveryRecord) async throws {
        try await requireCurrent()
        try await inner.write(record)
        expected = record
    }

    func clear() async throws {
        try await requireCurrent()
        try await inner.clear()
        expected = nil
    }

    private func requireCurrent() async throws {
        try Task.checkCancellation()
        guard ownsIndex(), try await inner.read() == expected, ownsIndex(), !Task.isCancelled else {
            throw AccountDeletionClientError.ownershipChanged
        }
    }
}
