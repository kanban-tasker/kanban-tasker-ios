import XCTest
@testable import KanbanTasker

@MainActor
final class RecoveryPresentationTests: XCTestCase {
    private enum TeardownContext {
        @TaskLocal static var marker = 0
    }

    func testStoresReleaseSynchronouslyInsideTaskLocalScope() {
        // Reproduces the early-iOS-26 isolated-deinit runtime failure. Keep this
        // synchronous: moving release to an async test can conceal the crash.
        TeardownContext.$marker.withValue(1) {
            for _ in 0..<10 {
                var billing: BillingStore? = BillingStore(configuration: .current)
                var workspace: WorkspaceStore? = WorkspaceStore(configuration: .current)
                var kora: KoraPresentationCoordinator? = KoraPresentationCoordinator()
                var plans: SubscriptionPresentationCoordinator? = SubscriptionPresentationCoordinator()
                var capabilities: OwnedPagingCapabilityObservation? = OwnedPagingCapabilityObservation()
                var discovery: DiscoveryCatalogViewport<DiscoveryWorkspace>? = DiscoveryCatalogViewport()
                var agenda: AgendaTaskWindow? = AgendaTaskWindow(readPage: { _ in throw CancellationError() })
                var home: HomeAgendaViewport? = HomeAgendaViewport()
                var personal: MyPlateAgendaViewport? = MyPlateAgendaViewport()
                weak let releasedBilling = billing
                weak let releasedWorkspace = workspace
                weak let releasedKora = kora
                weak let releasedModel = kora?.viewModel
                weak let releasedPlans = plans
                weak let releasedCapabilities = capabilities
                weak let releasedDiscovery = discovery
                weak let releasedAgenda = agenda
                weak let releasedHome = home
                weak let releasedPersonal = personal
                billing = nil
                workspace = nil
                kora = nil
                plans = nil
                capabilities = nil
                discovery = nil
                agenda = nil
                home = nil
                personal = nil
                XCTAssertNil(releasedBilling)
                XCTAssertNil(releasedWorkspace)
                XCTAssertNil(releasedKora)
                XCTAssertNil(releasedModel)
                XCTAssertNil(releasedPlans)
                XCTAssertNil(releasedCapabilities)
                XCTAssertNil(releasedDiscovery)
                XCTAssertNil(releasedAgenda)
                XCTAssertNil(releasedHome)
                XCTAssertNil(releasedPersonal)
            }
        }
    }

    func testNotificationTaskRoutingWaitsForAuthoritativeWorkspaceAccess() {
        XCTAssertEqual(
            HostedWorkspaceAccessResolution(presentation: .available)
                .notificationTaskRoutingDecision,
            .deliver
        )
        XCTAssertEqual(
            HostedWorkspaceAccessResolution(presentation: .checking)
                .notificationTaskRoutingDecision,
            .deferUntilAccessResolves
        )
    }

    func testNotificationTaskRoutingDiscardsTerminalAccessDenials() {
        let deniedPresentations: [HostedWorkspaceAccessResolution.Presentation] = [
            .subscriptionRequired(message: "Upgrade on iPhone."),
            .billingUnavailable(message: "Try again later."),
            .workspaceUnavailable(message: "Workspace unavailable.")
        ]

        for presentation in deniedPresentations {
            XCTAssertEqual(
                HostedWorkspaceAccessResolution(presentation: presentation)
                    .notificationTaskRoutingDecision,
                .discard
            )
        }
    }

    func testSubscriptionCoordinatorKeepsOneStableRequestPerSource() {
        let coordinator = SubscriptionPresentationCoordinator()

        coordinator.present(.attachments, commerceVisible: true)
        let first = coordinator.request
        coordinator.present(.attachments, commerceVisible: true)

        XCTAssertEqual(coordinator.request, first)

        coordinator.dismiss(.aiCredits)
        XCTAssertEqual(coordinator.request, first)

        coordinator.dismiss(.attachments)
        XCTAssertNil(coordinator.request)
    }

    func testDisabledCommerceSuppressesWorkspaceLimitAndOtherPlanSheets() {
        let coordinator = SubscriptionPresentationCoordinator()
        for source in [SubscriptionPresentationSource.workspaceLimit, .attachments, .aiCredits, .workspaceGate, .microsoftTodo] {
            coordinator.present(source, commerceVisible: false)
            XCTAssertNil(coordinator.request)
            coordinator.present(source, commerceVisible: true)
            XCTAssertEqual(coordinator.request?.source, source)
            coordinator.present(source, commerceVisible: false)
            XCTAssertNil(coordinator.request)
        }
    }

    func testDisabledCommerceKeepsHistoricalMessagesAndFeedbackWithoutPaidLabels() {
        let category = UserFeedbackCategory.billingAccount
        XCTAssertEqual(category.label(commerceVisible: false), "Account")
        XCTAssertEqual(category.label(commerceVisible: true), "Billing/account")
        XCTAssertEqual(category.rawValue, "billing_account")
        let message = AiChatMessage(role: .assistant, content: "Test reply", chargedCredits: 9)
        var bubble = ChatBubble(message: message, onCopy: { _ in }, onOpenTaskLink: { _ in })
        XCTAssertNil(bubble.displayedCharge)
        bubble.commerceVisible = true
        XCTAssertEqual(bubble.displayedCharge, 9)
        bubble.commerceVisible = false
        XCTAssertNil(bubble.displayedCharge)
        XCTAssertEqual(bubble.message.chargedCredits, 9)
        for reason in ["ai_region_unsupported", "ai_region_unverified"] {
            XCTAssertFalse(AiAvailability(available: false, reason: reason, policyVersion: "v1")
                .message.localizedCaseInsensitiveContains("credits"))
        }
    }

    func testSubscriptionCoordinatorReplacesARequestFromAnotherSource() {
        let coordinator = SubscriptionPresentationCoordinator()

        coordinator.present(.microsoftTodo, commerceVisible: true)
        let firstID = coordinator.request?.id
        coordinator.present(.workspaceLimit, commerceVisible: true)

        XCTAssertEqual(coordinator.request?.source, .workspaceLimit)
        XCTAssertNotEqual(coordinator.request?.id, firstID)
    }

    func testSubscriptionCoordinatorsKeepWindowPresentationStateIndependent() {
        let firstWindow = SubscriptionPresentationCoordinator()
        let secondWindow = SubscriptionPresentationCoordinator()

        firstWindow.present(.microsoftTodo, commerceVisible: true)

        XCTAssertEqual(firstWindow.request?.source, .microsoftTodo)
        XCTAssertNil(secondWindow.request)
    }

    func testWorkspaceGateAloneUsesFullScreenOnPhone() {
        XCTAssertEqual(
            SubscriptionPresentationStylePolicy.resolve(
                source: .workspaceGate,
                isPhone: true
            ),
            .fullScreen
        )
        XCTAssertEqual(
            SubscriptionPresentationStylePolicy.resolve(
                source: .workspaceGate,
                isPhone: false
            ),
            .sheet
        )
        XCTAssertEqual(
            SubscriptionPresentationStylePolicy.resolve(
                source: .attachments,
                isPhone: true
            ),
            .sheet
        )
    }

    func testAICreditPresentationPreservesEveryAccessState() {
        let allowed = AiAvailability(available: true, reason: nil, policyVersion: "test")
        XCTAssertEqual(
            AICreditSectionPresentation.resolve(access: .checking, hasProducts: true, region: nil),
            .checking
        )
        XCTAssertEqual(
            AICreditSectionPresentation.resolve(access: .unavailable, hasProducts: true, region: nil),
            .unavailable
        )
        XCTAssertEqual(
            AICreditSectionPresentation.resolve(access: .requiresPersonal, hasProducts: true, region: allowed),
            .requiresPersonal
        )
        XCTAssertEqual(
            AICreditSectionPresentation.resolve(access: .allowed, hasProducts: false, region: allowed),
            .allowedWithoutProducts
        )
        XCTAssertEqual(
            AICreditSectionPresentation.resolve(access: .allowed, hasProducts: true, region: allowed),
            .allowedWithProducts
        )
    }

    func testCreditSectionDoesNotOfferPacksOrUpgradeUntilRegionIsAllowed() {
        for access in [BillingFeatureAccess.requiresPersonal, .allowed] {
            for hasProducts in [false, true] {
                XCTAssertEqual(
                    AICreditSectionPresentation.resolve(access: access, hasProducts: hasProducts, region: nil),
                    access == .requiresPersonal ? .requiresPersonal : .checkingRegion
                )
                for reason in ["ai_region_unsupported", "ai_region_unverified", "ai_region_check_unavailable"] {
                    let denied = AiAvailability(available: false, reason: reason, policyVersion: "test")
                    XCTAssertEqual(
                        AICreditSectionPresentation.resolve(access: access, hasProducts: hasProducts, region: denied),
                        .regionUnavailable(denied.message)
                    )
                }
            }
        }
    }

    func testCreditPackRecheckKeepsOnlyPreviouslyVisibleRowsInTheSameSession() {
        let shown = PresentedCreditPacks(accountGeneration: 1, productIDs: ["pack500", "pack1500"])
        let otherAccount = PresentedCreditPacks(accountGeneration: 2, productIDs: shown.productIDs)
        let differentPacks = PresentedCreditPacks(accountGeneration: 1, productIDs: ["pack500"])
        let empty = PresentedCreditPacks(accountGeneration: 1, productIDs: [])
        XCTAssertFalse(shown.shouldShow(for: .checkingRegion, previous: nil))
        XCTAssertTrue(shown.shouldShow(for: .checkingRegion, previous: shown))
        XCTAssertFalse(otherAccount.shouldShow(for: .checkingRegion, previous: shown))
        XCTAssertFalse(differentPacks.shouldShow(for: .checkingRegion, previous: shown))
        XCTAssertFalse(empty.shouldShow(for: .checkingRegion, previous: empty))
        for state in [AICreditSectionPresentation.requiresPersonal, .unavailable, .checking,
                      .regionUnavailable("Not available")] {
            XCTAssertFalse(shown.shouldShow(for: state, previous: shown))
        }
        XCTAssertTrue(shown.shouldShow(for: .allowedWithProducts, previous: shown))
    }

    func testPersonalBalanceStaysVisibleDuringRegionalRecheckWithoutAuthorizingNewOffers() {
        let allow = AiAvailability(available: true, reason: nil, policyVersion: "test")
        for region in [allow, nil, .unavailable, allow] as [AiAvailability?] {
            let state = AICreditSectionPresentation.resolve(access: .allowed, hasProducts: true, region: region)
            XCTAssertTrue(state.showsBalance(access: .allowed, hasBalance: true))
            XCTAssertEqual(state.regionNotice(hasVisibleBalance: true), region == .unavailable ? AiAvailability.unavailable.message : nil)
            XCTAssertEqual(state == .allowedWithProducts, region == allow)
        }
        let pending = AICreditSectionPresentation.resolve(access: .requiresPersonal, hasProducts: true, region: nil)
        XCTAssertFalse(pending.showsBalance(access: .requiresPersonal, hasBalance: true))
        XCTAssertNil(pending.regionNotice(hasVisibleBalance: false))
        for state in [AICreditSectionPresentation.checking, .unavailable] {
            XCTAssertFalse(state.showsBalance(access: .checking, hasBalance: true))
        }
    }

    func testGatedParentsDeferCleanupAndEnforceWorkspaceAccessOnDismissal() {
        let available = HostedWorkspaceAccessResolution(presentation: .available)
        let unavailable = HostedWorkspaceAccessResolution(
            presentation: .workspaceUnavailable(message: "Try again.")
        )

        XCTAssertTrue(
            SubscriptionParentPresentationPolicy.defersFeatureCleanup(
                whilePresentingPlans: true
            )
        )
        XCTAssertFalse(
            SubscriptionParentPresentationPolicy
                .shouldCloseTaskEditorAfterAttachmentsDismissal(
                    workspaceAccess: available
                )
        )
        XCTAssertFalse(
            SubscriptionParentPresentationPolicy
                .shouldCloseTaskEditorAfterAttachmentsDismissal(
                    workspaceAccess: unavailable
                )
        )
        XCTAssertFalse(
            SubscriptionParentPresentationPolicy
                .shouldDismissKoraAfterCreditsDismissal(
                    aiAccess: .allowed,
                    workspaceAccess: available
                )
        )
        XCTAssertTrue(
            SubscriptionParentPresentationPolicy
                .shouldDismissKoraAfterCreditsDismissal(
                    aiAccess: .allowed,
                    workspaceAccess: unavailable
                )
        )
        XCTAssertTrue(
            SubscriptionParentPresentationPolicy
                .shouldDismissKoraAfterCreditsDismissal(
                    aiAccess: .checking,
                    workspaceAccess: available
                )
        )
    }

    func testMicrosoftTodoLoadsWhenAnUpgradeGrantsAccess() {
        XCTAssertEqual(
            MicrosoftTodoAccessTransitionAction.resolve(.allowed),
            .load
        )
        XCTAssertEqual(
            MicrosoftTodoAccessTransitionAction.resolve(.checking),
            .clear
        )
        XCTAssertEqual(
            MicrosoftTodoAccessTransitionAction.resolve(.unavailable),
            .clear
        )
        XCTAssertEqual(
            MicrosoftTodoAccessTransitionAction.resolve(.requiresPersonal),
            .clear
        )
    }

    func testWorkspaceRestoreBillingOutageWinsOverWorkspaceLimit() {
        let error = APIError.requestFailed(
            402,
            "Billing failed.",
            rawBody: """
            {
              "status": 402,
              "code": "billing_service_unavailable",
              "billingState": "unavailable",
              "feature": "max_workspaces"
            }
            """
        )

        guard case .billingUnavailable(let issue) = WorkspaceRestoreFailureResolution.resolve(error) else {
            return XCTFail("Expected Billing outage")
        }
        XCTAssertEqual(issue.code, "billing_service_unavailable")
    }

    func testWorkspaceRestoreGenuineLimitOpensLimitRecovery() {
        let error = APIError.requestFailed(
            402,
            "Your plan has reached its workspace limit.",
            rawBody: """
            {
              "status": 402,
              "code": "limit_exceeded",
              "feature": "max_workspaces"
            }
            """
        )

        XCTAssertEqual(
            WorkspaceRestoreFailureResolution.resolve(error),
            .workspaceLimit(
                message: AppConfiguration.independent
                    ? "This account has reached its workspace limit on this server."
                    : "Free Cloud includes one workspace. Upgrade to the Personal plan for unlimited workspaces."
            )
        )
    }

    func testWorkspaceRestoreOrdinaryFailureDoesNotBecomeAPlanLimit() {
        let error = APIError.requestFailed(500, "Workspace restore failed.")

        XCTAssertEqual(
            WorkspaceRestoreFailureResolution.resolve(error),
            .other(message: "Workspace restore failed.")
        )
    }
}
