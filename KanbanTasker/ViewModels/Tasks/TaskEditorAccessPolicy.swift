import Foundation

/// Retention is not authorization: a mounted editor can be hidden and disabled
/// while its same-account draft and retry sources survive revalidation.
struct TaskEditorAccessPolicy: Equatable, Sendable {
    let workspace: HostedWorkspaceAccessResolution.Presentation
    let attachments: BillingFeatureAccess

    var permitsEditing: Bool { workspace == .available }

    static func shouldDiscardEditor(for workspace: HostedWorkspaceAccessResolution.Presentation) -> Bool {
        if case .subscriptionRequired = workspace { return true }
        return false
    }

    var effectiveAttachmentAccess: BillingFeatureAccess {
        if Self.shouldDiscardEditor(for: workspace) || attachments == .requiresPersonal {
            return .requiresPersonal
        }
        switch workspace {
        case .available: return attachments
        case .checking: return .checking
        case .billingUnavailable, .workspaceUnavailable, .workspaceLimitReached: return .unavailable
        case .subscriptionRequired: return .requiresPersonal
        }
    }
}
