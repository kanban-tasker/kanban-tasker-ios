import Foundation
import Observation

@MainActor
@Observable
final class AccountDeletionCoordinator {
    private(set) var operation: AccountDeletionOperation?
    private(set) var legacyCompletion: AccountDeletionResult?
    private(set) var isBusy = false
    private(set) var isObserving = false
    private(set) var hasUncertainRequest = false
    private(set) var supportsDurable: Bool?
    private(set) var message: String?

    @ObservationIgnored private let api: any AccountDeletionTransport
    @ObservationIgnored private let persistence: any AccountDeletionRecoveryStoring
    @ObservationIgnored private let ownsContext: () -> Bool
    @ObservationIgnored private let sleep: (Int) async throws -> Void
    @ObservationIgnored private let now: () -> Date
    @ObservationIgnored private let acknowledgePending: Bool

    init(api: any AccountDeletionTransport, persistence: any AccountDeletionRecoveryStoring,
         ownsContext: @escaping () -> Bool,
         acknowledgePending: Bool = true,
         now: @escaping () -> Date = Date.init,
         sleep: @escaping (Int) async throws -> Void = { seconds in
             try await Task.sleep(for: .seconds(seconds))
         }) {
        self.api = api
        self.persistence = persistence
        self.ownsContext = ownsContext
        self.sleep = sleep
        self.now = now
        self.acknowledgePending = acknowledgePending
    }

    var canStart: Bool { !isBusy && !isObserving && operation == nil && !hasUncertainRequest && supportsDurable != nil }
    var isComplete: Bool { operation?.isComplete == true || legacyCompletion?.deleted == true }

    func restore() async {
        await perform { saved in
            if let receipt = saved?.receipt {
                try await save(try await api.status(receipt: receipt))
                return
            }
            let supported = try await api.supportsDurableDeletion()
            try requireOwner()
            supportsDurable = supported
            if supported {
                if let current = try await api.current() {
                    try await save(current)
                } else {
                    try requireOwner()
                    // The original request may still be in flight. Absence is not
                    // proof that an uncertain destructive request was rejected.
                    guard !hasUncertainRequest else {
                        message = "The original deletion request is still unverified. Check again later or contact support; do not submit another deletion."
                        return
                    }
                    try await clearOwned()
                    hasUncertainRequest = false
                }
            }
        }
    }

    func start(_ request: AccountDeletionRequest) async {
        guard canStart else { return }
        await perform { saved in
            // A different window may have started deletion since this form opened.
            guard !hasUncertainRequest, saved?.receipt == nil else {
                message = "Check the existing deletion request before continuing."
                return
            }
            guard supportsDurable == true else {
                try await writeOwned(.init(receipt: nil, requestMayHaveBeenAccepted: true))
                hasUncertainRequest = true
                let result = try await api.legacyDelete(request)
                try requireOwner()
                if result.deleted {
                    try await clearOwned()
                    legacyCompletion = result
                    hasUncertainRequest = false
                }
                return
            }
            if let current = try await api.current() {
                try await save(current)
                return
            }
            try requireOwner()
            try await writeOwned(.init(receipt: nil, requestMayHaveBeenAccepted: true))
            hasUncertainRequest = true
            try await save(try await api.begin(request))
        }
    }

    func refresh() async {
        // Confirmed server completion cannot become pending again. The caller
        // may still need to retry fenced local cleanup after a storage failure.
        guard !isComplete else { return }
        if supportsDurable == nil {
            await restore()
            return
        }
        await perform { saved in
            if let receipt = saved?.receipt {
                try await save(try await api.status(receipt: receipt))
            } else if let current = try await api.current() {
                try await save(current)
            } else {
                try requireOwner()
                guard !hasUncertainRequest else {
                    message = "The original deletion request is still unverified. Check again later or contact support; do not submit another deletion."
                    return
                }
                try await clearOwned()
                hasUncertainRequest = false
                operation = nil
            }
        }
    }

    func resume(appleCode: String) async {
        guard operation?.needsAppleAuthorization == true else { return }
        await perform { _ in try await save(try await api.reauthorize(appleCode: appleCode)) }
    }

    /// Bound both status reads and scheduled waits. Never start or replay deletion here.
    func poll() async {
        guard !isObserving, !isBusy, ownsContext() else { return }
        isObserving = true
        defer { isObserving = false }
        var waited = 0
        for _ in 0..<12 {
            guard ownsContext(), !isBusy, let delay = await nextPollDelay(), ownsContext(), !isBusy, waited + delay <= 60 else { return }
            waited += delay
            do { try await sleep(delay); try requireOwner() }
            catch { return }
            await refresh()
            if message != nil { return }
        }
    }

    private func nextPollDelay() async -> Int? {
        guard !isComplete else { return nil }
        let saved = try? await readOwned()
        let remaining = max(0, Int(ceil((saved?.nextCheckAt ?? now()).timeIntervalSince(now()))))
        if operation?.state == "pending" {
            return max(1, max(operation?.retryAfterSeconds ?? 0, remaining))
        }
        // A restored receipt may be cooling down before its first status read.
        guard operation == nil, hasUncertainRequest, saved?.receipt != nil else { return nil }
        return max(1, remaining)
    }

    private func save(_ value: AccountDeletionOperation) async throws {
        try requireOwner()
        let validated = try value.validated()
        let prior = try await readOwned()
        if let expectedID = prior?.completedOperationID ?? prior?.operationID,
           expectedID != validated.operationId {
            throw AccountDeletionClientError.invalidResponse
        }
        // A late pending status must not put the secret back after completion.
        if try restoreCompletion(prior) { return }
        let acknowledged = prior?.operationID == validated.operationId && prior?.receiptAcknowledged == true
        try await persist(validated, acknowledged: acknowledged)
        operation = validated
        supportsDurable = true
        hasUncertainRequest = false
        // The backend cannot start destructive work until the receipt has been
        // durably saved. Replaying only this acknowledgement is idempotent.
        if acknowledgePending, validated.state == "pending", !acknowledged, let receipt = validated.statusReceipt {
            let accepted = try await api.acknowledge(receipt: receipt).validated()
            try requireOwner()
            guard accepted.operationId == validated.operationId else { throw AccountDeletionClientError.invalidResponse }
            try await persist(accepted, acknowledged: true)
            operation = accepted
        }
    }

    private func persist(_ validated: AccountDeletionOperation, acknowledged: Bool) async throws {
        if validated.isComplete {
            try await writeOwned(.init(receipt: nil, requestMayHaveBeenAccepted: false,
                                        completedOperationID: validated.operationId,
                                        completionWarnings: validated.warnings))
        }
        else {
            try await writeOwned(.init(receipt: validated.statusReceipt, requestMayHaveBeenAccepted: true,
                                        operationID: validated.operationId, receiptAcknowledged: acknowledged,
                                        nextCheckAt: max(now().addingTimeInterval(TimeInterval(validated.retryAfterSeconds)),
                                                         validated.retryNotBefore ?? .distantPast)))
        }
    }

    private func restoreCompletion(_ saved: AccountDeletionRecoveryRecord?) throws -> Bool {
        guard let saved, let id = saved.completedOperationID else { return false }
        guard saved.receipt == nil, !saved.requestMayHaveBeenAccepted else {
            throw AccountDeletionClientError.invalidResponse
        }
        operation = try AccountDeletionOperation(state: "completed", deleted: true, failureCode: nil,
            retryAfterSeconds: 0, statusReceipt: nil, operationId: id, warnings: saved.completionWarnings).validated()
        hasUncertainRequest = false
        return true
    }

    private func perform(_ body: (AccountDeletionRecoveryRecord?) async throws -> Void) async {
        guard !isBusy, ownsContext() else { return }
        isBusy = true
        message = nil
        defer { isBusy = false }
        do {
            try requireOwner()
            let record = try await readOwned()
            if try restoreCompletion(record) { return }
            if let saved = record {
                hasUncertainRequest = saved.requestMayHaveBeenAccepted || saved.receipt != nil
                if let deadline = saved.nextCheckAt, deadline > now() {
                    message = "Check deletion status after \(deadline.formatted(date: .omitted, time: .standard))."
                    return
                }
            }
            try await body(record)
            try requireOwner()
        }
        catch is CancellationError { }
        catch AccountDeletionClientError.retryDeferred(let deadline) {
            guard ownsContext() else { return }
            do {
                var saved = try await readOwned() ?? .init(receipt: nil, requestMayHaveBeenAccepted: false)
                if try restoreCompletion(saved) { return }
                saved.nextCheckAt = max(saved.nextCheckAt ?? .distantPast, deadline)
                try await writeOwned(saved)
                message = "Check deletion status after \(deadline.formatted(date: .omitted, time: .standard))."
            } catch {
                message = "The deletion cooldown could not be saved. Keep this installation and contact support."
            }
        }
        catch { if ownsContext() { message = "Deletion status could not be verified. Your session and local data have been kept. Check status before trying again." } }
    }

    private func readOwned() async throws -> AccountDeletionRecoveryRecord? {
        try requireOwner()
        let saved = try await persistence.read()
        try requireOwner()
        return saved
    }

    private func writeOwned(_ record: AccountDeletionRecoveryRecord) async throws {
        try requireOwner()
        try await persistence.write(record)
        try requireOwner()
    }

    private func clearOwned() async throws {
        try requireOwner()
        try await persistence.clear()
        try requireOwner()
    }

    private func requireOwner() throws {
        try Task.checkCancellation()
        guard ownsContext() else { throw AccountDeletionClientError.ownershipChanged }
    }
}
