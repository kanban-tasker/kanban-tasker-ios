import Foundation

/// Store-owned serialization spans cards and editors, not the lifetime of a row.
@MainActor
final class TaskStepMutationCoordinator {
    struct Key: Hashable {
        let account: String
        let workspaceID: Int
        let taskID: Int
    }

    private var busy: Set<Key> = []
    private var waiters: [Key: [CheckedContinuation<Void, Never>]] = [:]
    private var uncertain: [Key: Set<Int>] = [:]

    func perform(key: Key, stepID: Int, isCurrent: () -> Bool,
                 reconcile: (Int) async throws -> Void,
                 write: () async throws -> TaskStep) async throws -> TaskStep {
        while busy.contains(key) {
            await withCheckedContinuation { waiters[key, default: []].append($0) }
            try Task.checkCancellation()
            guard isCurrent() else { throw CancellationError() }
        }

        try Task.checkCancellation()
        guard isCurrent() else { throw CancellationError() }
        uncertain = uncertain.filter { $0.key.account == key.account }
        busy.insert(key)
        defer {
            busy.remove(key)
            let pending = waiters.removeValue(forKey: key) ?? []
            pending.forEach { $0.resume() }
        }

        // A lost response is not proof of rejection. Never replay it; establish
        // persisted state before admitting the next explicit mutation.
        for id in uncertain[key] ?? [] {
            do {
                try await reconcile(id)
            } catch {
                // An owned 404 establishes absence, not an indefinitely unknown
                // save. Report it once without replaying; future explicit edits
                // to other rows must not remain blocked by the deleted row.
                if isCurrent(), (error as? APIError)?.statusCode == 404 {
                    uncertain[key]?.remove(id)
                }
                throw error
            }
            guard isCurrent() else { throw CancellationError() }
            uncertain[key]?.remove(id)
        }
        if uncertain[key]?.isEmpty == true { uncertain[key] = nil }

        try Task.checkCancellation()
        guard isCurrent() else { throw CancellationError() }
        do {
            let receipt = try await write()
            guard receipt.id == stepID, receipt.taskId == key.taskID else {
                throw APIError.requestFailed(502, "The saved checklist item could not be confirmed.")
            }
            return receipt
        } catch {
            let status = (error as? APIError)?.statusCode
            if isCurrent(), status == nil || status == 408 || ((status ?? 0) >= 500 && status != 501) {
                uncertain[key, default: []].insert(stepID)
            }
            throw error
        }
    }
}
