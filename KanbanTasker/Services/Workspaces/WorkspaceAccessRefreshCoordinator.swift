import Foundation
import Observation

enum WorkspaceAccessRefreshTrigger: Equatable, Sendable {
    case initial
    case foreground
    case billingRevision(Int)
    case explicit
    case postStoreKit(UInt)

    fileprivate var bypassesFreshness: Bool {
        switch self {
        case .foreground:
            false
        case .initial, .billingRevision, .explicit, .postStoreKit:
            true
        }
    }

    fileprivate var diagnosticLabel: String {
        switch self {
        case .initial: "initial"
        case .foreground: "foreground"
        case .billingRevision(let revision): "billing_revision_\(revision)"
        case .explicit: "explicit"
        case .postStoreKit: "post_storekit"
        }
    }

    fileprivate func requiresFollowUp(
        after activeTrigger: WorkspaceAccessRefreshTrigger
    ) -> Bool {
        switch self {
        case .explicit:
            if case .postStoreKit = activeTrigger { return false }
            return activeTrigger != .explicit
        case .postStoreKit(let revision):
            // Only a check started for this purchase boundary (or a later one)
            // can satisfy it. Older forced checks must finish, then revalidate.
            guard case .postStoreKit(let activeRevision) = activeTrigger else { return true }
            return activeRevision < revision
        case .billingRevision(let revision):
            guard case .billingRevision(let activeRevision) = activeTrigger else {
                return true
            }
            return activeRevision != revision
        case .initial, .foreground:
            return false
        }
    }
}

enum WorkspaceAccessRefreshDiagnostics {
    nonisolated static func record(_ event: String) {
        #if DEBUG
        print("[WorkspaceAccessDiagnostics] \(event)")
        #endif
    }
}

@MainActor
@Observable
final class WorkspaceAccessRefreshCoordinator {
    private struct RefreshFlight {
        let id: UUID
        let generation: UInt
        let trigger: WorkspaceAccessRefreshTrigger
        let task: Task<Bool, Never>
    }

    private(set) var isRefreshing = false

    @ObservationIgnored private let freshnessInterval: TimeInterval
    @ObservationIgnored private let now: @MainActor () -> Date
    @ObservationIgnored private var generation: UInt = 0
    @ObservationIgnored private var accountSessionGeneration: UInt?
    @ObservationIgnored private var hasHandledInitialTrigger = false
    @ObservationIgnored private var lastSuccessfulRefresh: Date?
    @ObservationIgnored private var activeFlight: RefreshFlight?

    init(
        freshnessInterval: TimeInterval = 30,
        now: @escaping @MainActor () -> Date = Date.init
    ) {
        self.freshnessInterval = freshnessInterval
        self.now = now
    }

    func align(toAccountSessionGeneration accountSessionGeneration: UInt) {
        guard self.accountSessionGeneration != accountSessionGeneration else { return }
        let previousAccountSessionGeneration = self.accountSessionGeneration
        invalidateRefreshState()
        self.accountSessionGeneration = accountSessionGeneration
        WorkspaceAccessRefreshDiagnostics.record(
            "decision=account_scope previous=\(previousAccountSessionGeneration.map { String($0) } ?? "none") current=\(accountSessionGeneration)"
        )
    }

    @discardableResult
    func refresh(
        trigger: WorkspaceAccessRefreshTrigger,
        isSuppressed: Bool = false,
        operation: @escaping @MainActor () async -> Bool
    ) async -> Bool {
        guard !isSuppressed else {
            WorkspaceAccessRefreshDiagnostics.record(
                "trigger=\(trigger.diagnosticLabel) decision=suppressed"
            )
            return false
        }

        if trigger == .initial {
            // Starting the first check isn't the same as finishing it. A second
            // scene must join an in-flight decision, including a denial.
            guard !hasHandledInitialTrigger || activeFlight != nil else {
                WorkspaceAccessRefreshDiagnostics.record(
                    "trigger=\(trigger.diagnosticLabel) decision=account_initial_already_handled"
                )
                return true
            }
            hasHandledInitialTrigger = true
        }

        if let activeFlight, activeFlight.generation == generation {
            WorkspaceAccessRefreshDiagnostics.record(
                "trigger=\(trigger.diagnosticLabel) decision=join active=\(activeFlight.trigger.diagnosticLabel)"
            )
            let didSucceed = await activeFlight.task.value
            guard trigger.requiresFollowUp(after: activeFlight.trigger) else {
                return didSucceed
            }
            while self.activeFlight?.id == activeFlight.id,
                  activeFlight.generation == generation {
                await Task.yield()
            }
            guard activeFlight.generation == generation else {
                return false
            }
            return await refresh(trigger: trigger, operation: operation)
        }

        if !trigger.bypassesFreshness,
           let lastSuccessfulRefresh {
            let elapsed = now().timeIntervalSince(lastSuccessfulRefresh)
            if elapsed >= 0, elapsed < freshnessInterval {
                WorkspaceAccessRefreshDiagnostics.record(
                    "trigger=\(trigger.diagnosticLabel) decision=fresh elapsed_ms=\(Int(elapsed * 1_000))"
                )
                return true
            }
        }

        let id = UUID()
        let refreshGeneration = generation
        let task = Task { @MainActor in
            guard !Task.isCancelled else { return false }
            return await operation()
        }
        activeFlight = RefreshFlight(
            id: id,
            generation: refreshGeneration,
            trigger: trigger,
            task: task
        )
        isRefreshing = true
        WorkspaceAccessRefreshDiagnostics.record(
            "trigger=\(trigger.diagnosticLabel) decision=start generation=\(refreshGeneration)"
        )

        let didSucceed = await task.value
        guard refreshGeneration == generation else {
            return false
        }
        guard activeFlight?.id == id else {
            return didSucceed
        }

        activeFlight = nil
        isRefreshing = false
        lastSuccessfulRefresh = didSucceed ? now() : nil
        WorkspaceAccessRefreshDiagnostics.record(
            "trigger=\(trigger.diagnosticLabel) decision=complete success=\(didSucceed) generation=\(refreshGeneration)"
        )
        return didSucceed
    }

    func noteExternalAuthoritativeCycleCompleted(
        forAccountSessionGeneration accountSessionGeneration: UInt
    ) {
        align(toAccountSessionGeneration: accountSessionGeneration)
        guard activeFlight == nil else {
            WorkspaceAccessRefreshDiagnostics.record(
                "decision=external_completion_deferred active=\(activeFlight?.trigger.diagnosticLabel ?? "unknown")"
            )
            return
        }
        lastSuccessfulRefresh = now()
        WorkspaceAccessRefreshDiagnostics.record(
            "decision=external_completion_success generation=\(generation)"
        )
    }

    func reset() {
        accountSessionGeneration = nil
        invalidateRefreshState()
    }

    private func invalidateRefreshState() {
        generation &+= 1
        hasHandledInitialTrigger = false
        lastSuccessfulRefresh = nil
        activeFlight?.task.cancel()
        activeFlight = nil
        isRefreshing = false
        WorkspaceAccessRefreshDiagnostics.record(
            "decision=reset generation=\(generation)"
        )
    }
}
