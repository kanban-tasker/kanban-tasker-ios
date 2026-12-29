import XCTest
@testable import KanbanTasker

@MainActor
final class HostedWorkspaceAccessResolverTests: XCTestCase {
    func testCheckingKeepsWorkspaceRefreshVisibleWithoutPermittingOperations() {
        var input = makeInput()
        for state in [HostedWorkspaceRevalidationState.checking, .idle] {
            input.revalidationState = state
            let access = HostedWorkspaceAccessResolver.resolve(input)
            XCTAssertFalse(access.presentation.blocksWorkspaceContent)
            XCTAssertEqual(access.permitsWorkspaceOperations, state == .idle)
        }
    }

    func testBillingDisabledStillRequiresSuccessfulWorkspaceBootstrap() {
        var input = makeInput(billingIsEnabled: false)
        input.bootstrapState = .loading
        input.hasCompletedInitialAccessCheck = false

        let loading = HostedWorkspaceAccessResolver.resolve(input)

        XCTAssertEqual(loading.presentation, .checking)
        XCTAssertFalse(loading.permitsWorkspaceOperations)

        input.bootstrapState = .failed(message: "Workspace could not load.")
        let failed = HostedWorkspaceAccessResolver.resolve(input)

        XCTAssertEqual(
            failed.presentation,
            .workspaceUnavailable(message: "Workspace could not load.")
        )
        XCTAssertFalse(failed.permitsWorkspaceOperations)
    }

    func testBillingDisabledPermitsOperationsOnlyAfterInitialBootstrapCompletes() {
        let resolution = HostedWorkspaceAccessResolver.resolve(
            makeInput(billingIsEnabled: false)
        )

        XCTAssertEqual(resolution.presentation, .available)
        XCTAssertTrue(resolution.permitsWorkspaceOperations)
    }

    func testBillingUnavailableWinsOverCachedWorkspaceSubscriptionRequirement() {
        var input = makeInput()
        input.billingAccess = .unavailable
        input.billingIssue = BillingAvailabilityIssue(
            message: "Billing is temporarily unavailable.",
            statusCode: 503,
            code: "billing_service_unavailable",
            traceId: nil
        )
        input.workspaceState = .subscriptionRequired(message: "Subscribe.")

        let resolution = HostedWorkspaceAccessResolver.resolve(input)

        XCTAssertEqual(
            resolution.presentation,
            .billingUnavailable(message: "Billing is temporarily unavailable.")
        )
        XCTAssertFalse(resolution.permitsWorkspaceOperations)
    }

    func testCurrentBillingSubscriptionRequirementWinsOverCachedWorkspaceOutage() {
        var input = makeInput()
        input.billingAccess = .requiresPersonal
        input.revalidationState = .checking
        input.workspaceState = .billingUnavailable(BillingAvailabilityIssue(
            message: "Previous outage.",
            statusCode: 503,
            code: "billing_service_unavailable",
            traceId: nil
        ))

        let resolution = HostedWorkspaceAccessResolver.resolve(input)

        XCTAssertEqual(
            resolution.presentation,
            .subscriptionRequired(
                message: AppConfiguration.independent
                    ? "This account does not have workspace access on this server."
                    : "This workspace requires an active Personal plan."
            )
        )
    }

    func testAccountVerificationFailurePrecedesCheckingWorkspaceRevalidation() {
        var input = makeInput()
        input.accountVerificationErrorMessage = "Sign in again to verify this account."
        input.revalidationState = .checking

        let resolution = HostedWorkspaceAccessResolver.resolve(input)

        XCTAssertEqual(
            resolution.presentation,
            .workspaceUnavailable(
                message: "Sign in again to verify this account."
            )
        )
        XCTAssertFalse(resolution.permitsWorkspaceOperations)
    }

    func testCheckingBillingOrRevalidationNeverPermitsWorkspaceOperations() {
        var input = makeInput()
        input.billingAccess = .checking

        let billingChecking = HostedWorkspaceAccessResolver.resolve(input)

        XCTAssertEqual(billingChecking.presentation, .checking)
        XCTAssertFalse(billingChecking.permitsWorkspaceOperations)

        input.billingAccess = .allowed
        input.revalidationState = .checking

        let revalidationChecking = HostedWorkspaceAccessResolver.resolve(input)

        XCTAssertEqual(revalidationChecking.presentation, .checking)
        XCTAssertFalse(revalidationChecking.permitsWorkspaceOperations)
    }

    func testWorkspaceDenialsAndRevalidationFailuresRemainDistinct() {
        var input = makeInput()
        input.workspaceState = .subscriptionRequired(message: "Workspace plan required.")

        XCTAssertEqual(
            HostedWorkspaceAccessResolver.resolve(input).presentation,
            .subscriptionRequired(message: "Workspace plan required.")
        )

        input.workspaceState = .available
        input.revalidationState = .failed(message: "Workspace could not refresh.")

        XCTAssertEqual(
            HostedWorkspaceAccessResolver.resolve(input).presentation,
            .workspaceUnavailable(message: "Workspace could not refresh.")
        )
    }

    func testSignedOutStateNeverPermitsWorkspaceOperations() {
        var input = makeInput()
        input.isAuthenticated = false

        let resolution = HostedWorkspaceAccessResolver.resolve(input)

        XCTAssertEqual(resolution.presentation, .checking)
        XCTAssertFalse(resolution.permitsWorkspaceOperations)
    }

    private func makeInput(
        billingIsEnabled: Bool = true
    ) -> HostedWorkspaceAccessResolver.Input {
        HostedWorkspaceAccessResolver.Input(
            isAuthenticated: true,
            billingIsEnabled: billingIsEnabled,
            billingAccess: .allowed,
            billingIssue: nil,
            accountVerificationErrorMessage: nil,
            workspaceState: .available,
            bootstrapState: .ready,
            hasCompletedInitialAccessCheck: true,
            revalidationState: .idle
        )
    }
}
