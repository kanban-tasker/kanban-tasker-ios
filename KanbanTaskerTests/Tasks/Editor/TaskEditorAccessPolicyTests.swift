import XCTest
@testable import KanbanTasker

@MainActor
final class TaskEditorAccessPolicyTests: XCTestCase {
    func testTemporaryChecksRetainEditorButDoNotAuthorizeEditingOrAttachments() {
        let states: [HostedWorkspaceAccessResolution.Presentation] = [
            .checking, .billingUnavailable(message: "Retry"), .workspaceUnavailable(message: "Retry")
        ]
        for state in states {
            let policy = TaskEditorAccessPolicy(workspace: state, attachments: .allowed)
            XCTAssertFalse(TaskEditorAccessPolicy.shouldDiscardEditor(for: state))
            XCTAssertFalse(policy.permitsEditing)
            XCTAssertNotEqual(policy.effectiveAttachmentAccess, .allowed)
            XCTAssertFalse(SubscriptionParentPresentationPolicy.shouldCloseTaskEditorAfterAttachmentsDismissal(
                workspaceAccess: HostedWorkspaceAccessResolution(presentation: state)
            ))
        }
    }

    func testConfirmedWorkspaceDenialDiscardsEditorAndAttachmentSources() {
        let state = HostedWorkspaceAccessResolution.Presentation.subscriptionRequired(message: "Access ended")
        let policy = TaskEditorAccessPolicy(workspace: state, attachments: .allowed)
        XCTAssertTrue(TaskEditorAccessPolicy.shouldDiscardEditor(for: state))
        XCTAssertFalse(policy.permitsEditing)
        XCTAssertEqual(policy.effectiveAttachmentAccess, .requiresPersonal)
        XCTAssertTrue(SubscriptionParentPresentationPolicy.shouldCloseTaskEditorAfterAttachmentsDismissal(
            workspaceAccess: HostedWorkspaceAccessResolution(presentation: state)
        ))
    }

    func testAvailableWorkspaceStillRequiresIndependentAttachmentEntitlement() {
        for feature in [BillingFeatureAccess.allowed, .checking, .unavailable, .requiresPersonal] {
            let policy = TaskEditorAccessPolicy(workspace: .available, attachments: feature)
            XCTAssertTrue(policy.permitsEditing)
            XCTAssertEqual(policy.effectiveAttachmentAccess, feature)
        }
    }
}
