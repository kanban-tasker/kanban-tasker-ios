import Foundation

enum NotificationTaskRoutingDecision: Equatable, Sendable {
    case deliver
    case deferUntilAccessResolves
    case discard
}

struct HostedWorkspaceAccessResolution: Equatable, Sendable {
    enum Presentation: Equatable, Sendable {
        case available
        case checking
        case subscriptionRequired(message: String)
        case billingUnavailable(message: String)
        case workspaceUnavailable(message: String)
        case workspaceLimitReached

        var blocksWorkspaceContent: Bool {
            switch self {
            case .subscriptionRequired, .billingUnavailable, .workspaceUnavailable, .workspaceLimitReached:
                return true
            case .available, .checking:
                return false
            }
        }

        var isChecking: Bool {
            self == .checking
        }

        var showsSubscriptionActions: Bool {
            if case .subscriptionRequired = self {
                return true
            }
            return false
        }

        var isBillingUnavailable: Bool {
            if case .billingUnavailable = self {
                return true
            }
            return false
        }

        var isTemporarilyUnavailable: Bool {
            switch self {
            case .billingUnavailable, .workspaceUnavailable:
                return true
            case .available, .checking, .subscriptionRequired, .workspaceLimitReached:
                return false
            }
        }
    }

    let presentation: Presentation
    let permitsWorkspaceOperations: Bool

    init(presentation: Presentation) {
        self.presentation = presentation
        permitsWorkspaceOperations = presentation == .available
    }

    var notificationTaskRoutingDecision: NotificationTaskRoutingDecision {
        switch presentation {
        case .available:
            return .deliver
        case .checking:
            return .deferUntilAccessResolves
        case .subscriptionRequired, .billingUnavailable, .workspaceUnavailable, .workspaceLimitReached:
            return .discard
        }
    }
}

struct HostedWorkspaceAccessResolver {
    struct Input: Equatable, Sendable {
        var isAuthenticated: Bool
        var billingIsEnabled: Bool
        var billingAccess: BillingFeatureAccess
        var billingIssue: BillingAvailabilityIssue?
        var accountVerificationErrorMessage: String?
        var workspaceState: WorkspaceAccessState
        var bootstrapState: WorkspaceBootstrapState
        var defaultWorkspaceLimitReached = false
        var hasCompletedInitialAccessCheck: Bool
        var revalidationState: HostedWorkspaceRevalidationState
    }

    static func resolve(_ input: Input) -> HostedWorkspaceAccessResolution {
        if input.billingIsEnabled {
            if input.billingAccess == .unavailable || input.billingIssue != nil {
                return HostedWorkspaceAccessResolution(
                    presentation: .billingUnavailable(
                        message: input.billingIssue?.message
                            ?? "Kanban could not verify billing right now. Your account has not been changed."
                    )
                )
            }

            if !input.isAuthenticated {
                return HostedWorkspaceAccessResolution(presentation: .checking)
            }

            if let accountVerificationErrorMessage = input.accountVerificationErrorMessage {
                return HostedWorkspaceAccessResolution(
                    presentation: .workspaceUnavailable(
                        message: accountVerificationErrorMessage
                    )
                )
            }

            if input.billingAccess == .checking {
                return HostedWorkspaceAccessResolution(presentation: .checking)
            }

            // A current Billing overview is authoritative over a denial cached
            // from an earlier workspace request and does not need a workspace
            // reload to confirm that access is denied.
            if input.billingAccess == .requiresPersonal {
                return HostedWorkspaceAccessResolution(
                    presentation: .subscriptionRequired(
                        message: AppConfiguration.independent
                            ? "This account does not have workspace access on this server."
                            : "This workspace requires an active Personal plan."
                    )
                )
            }

            if input.revalidationState == .checking && !input.defaultWorkspaceLimitReached {
                return HostedWorkspaceAccessResolution(presentation: .checking)
            }
        } else if !input.isAuthenticated {
            return HostedWorkspaceAccessResolution(presentation: .checking)
        }

        switch input.workspaceState {
        case .available:
            break
        case .billingUnavailable(let issue):
            return HostedWorkspaceAccessResolution(
                presentation: .billingUnavailable(message: issue.message)
            )
        case .subscriptionRequired:
            break
        }

        if input.defaultWorkspaceLimitReached, input.workspaceState == .available {
            return HostedWorkspaceAccessResolution(presentation: .workspaceLimitReached)
        }

        if case .failed(let message) = input.revalidationState {
            return HostedWorkspaceAccessResolution(
                presentation: .workspaceUnavailable(message: message)
            )
        }

        if case .subscriptionRequired(let message) = input.workspaceState {
            return HostedWorkspaceAccessResolution(
                presentation: .subscriptionRequired(message: message)
            )
        }

        if case .failed(let message) = input.bootstrapState {
            return HostedWorkspaceAccessResolution(
                presentation: .workspaceUnavailable(message: message)
            )
        }

        guard input.bootstrapState == .ready,
              input.hasCompletedInitialAccessCheck
        else {
            return HostedWorkspaceAccessResolution(presentation: .checking)
        }

        return HostedWorkspaceAccessResolution(presentation: .available)
    }
}

enum HostedWorkspaceBillingRetryOutcome: Equatable, Sendable {
    case allowed(revision: Int)
    case notAllowed
}
