import XCTest
@testable import KanbanTasker

@MainActor
final class KoraPresentationPolicyTests: XCTestCase {
    func testCheckingPreservesActiveConversationAndDismissesSecondaryPresentations() {
        let resolution = KoraAccessTransitionPolicy.resolve(
            previousAccess: .allowed,
            currentAccess: .checking,
            isPresentingPlans: false,
            conversationHistoryNeedsInitialLoad: true
        )

        XCTAssertEqual(resolution.activeConversationAction, .preserve)
        XCTAssertTrue(resolution.shouldDismissSecondaryPresentations)
        XCTAssertFalse(resolution.shouldLoadConversationHistory)
        XCTAssertFalse(resolution.shouldRestoreTranscriptScroll)
    }

    func testUnavailablePreservesActiveConversationAndDismissesSecondaryPresentations() {
        let resolution = KoraAccessTransitionPolicy.resolve(
            previousAccess: .allowed,
            currentAccess: .unavailable,
            isPresentingPlans: false,
            conversationHistoryNeedsInitialLoad: true
        )

        XCTAssertEqual(resolution.activeConversationAction, .preserve)
        XCTAssertTrue(resolution.shouldDismissSecondaryPresentations)
        XCTAssertFalse(resolution.shouldLoadConversationHistory)
        XCTAssertFalse(resolution.shouldRestoreTranscriptScroll)
    }

    func testPersonalDenialClearsActiveConversationWhenPlansDoesNotOwnPresentation() {
        let resolution = KoraAccessTransitionPolicy.resolve(
            previousAccess: .allowed,
            currentAccess: .requiresPersonal,
            isPresentingPlans: false,
            conversationHistoryNeedsInitialLoad: false
        )

        XCTAssertEqual(resolution.activeConversationAction, .clear)
        XCTAssertTrue(resolution.shouldDismissSecondaryPresentations)
        XCTAssertFalse(resolution.shouldLoadConversationHistory)
        XCTAssertFalse(resolution.shouldRestoreTranscriptScroll)
    }

    func testPersonalDenialDefersCleanupWhilePlansOwnsPresentation() {
        let resolution = KoraAccessTransitionPolicy.resolve(
            previousAccess: .allowed,
            currentAccess: .requiresPersonal,
            isPresentingPlans: true,
            conversationHistoryNeedsInitialLoad: false
        )

        XCTAssertEqual(resolution.activeConversationAction, .deferCleanup)
        XCTAssertFalse(resolution.shouldDismissSecondaryPresentations)
        XCTAssertFalse(resolution.shouldLoadConversationHistory)
        XCTAssertFalse(resolution.shouldRestoreTranscriptScroll)
    }

    func testAllowedLoadsConversationHistoryOnlyWhenInitialLoadIsNeeded() {
        let initialResolution = KoraAccessTransitionPolicy.resolve(
            previousAccess: nil,
            currentAccess: .allowed,
            isPresentingPlans: false,
            conversationHistoryNeedsInitialLoad: true
        )
        let currentResolution = KoraAccessTransitionPolicy.resolve(
            previousAccess: .allowed,
            currentAccess: .allowed,
            isPresentingPlans: false,
            conversationHistoryNeedsInitialLoad: false
        )

        XCTAssertEqual(initialResolution.activeConversationAction, .preserve)
        XCTAssertTrue(initialResolution.shouldLoadConversationHistory)
        XCTAssertFalse(initialResolution.shouldRestoreTranscriptScroll)
        XCTAssertFalse(currentResolution.shouldLoadConversationHistory)
        XCTAssertFalse(currentResolution.shouldRestoreTranscriptScroll)
    }

    func testAllowedRecoveryRestoresTranscriptWithoutForcingHistoryReload() {
        for previousAccess in [BillingFeatureAccess.checking, .unavailable] {
            let resolution = KoraAccessTransitionPolicy.resolve(
                previousAccess: previousAccess,
                currentAccess: .allowed,
                isPresentingPlans: false,
                conversationHistoryNeedsInitialLoad: false
            )

            XCTAssertEqual(resolution.activeConversationAction, .preserve)
            XCTAssertFalse(resolution.shouldDismissSecondaryPresentations)
            XCTAssertFalse(resolution.shouldLoadConversationHistory)
            XCTAssertTrue(resolution.shouldRestoreTranscriptScroll)
        }
    }

    func testAllowedRecoveryLoadsHistoryOnlyWhenItHasNeverCompleted() {
        let resolution = KoraAccessTransitionPolicy.resolve(
            previousAccess: .checking,
            currentAccess: .allowed,
            isPresentingPlans: false,
            conversationHistoryNeedsInitialLoad: true
        )

        XCTAssertTrue(resolution.shouldLoadConversationHistory)
        XCTAssertTrue(resolution.shouldRestoreTranscriptScroll)
    }

    func testAppShellRetainsKoraOnlyForMatchingTemporaryBillingGates() {
        XCTAssertTrue(
            KoraWorkspaceGatePresentationPolicy.retainsKoraPresentation(
                workspacePresentation: .checking,
                aiAccess: .checking
            )
        )
        XCTAssertTrue(
            KoraWorkspaceGatePresentationPolicy.retainsKoraPresentation(
                workspacePresentation: .billingUnavailable(message: "Try again."),
                aiAccess: .unavailable
            )
        )
        XCTAssertFalse(
            KoraWorkspaceGatePresentationPolicy.retainsKoraPresentation(
                workspacePresentation: .checking,
                aiAccess: .allowed
            )
        )
        XCTAssertFalse(
            KoraWorkspaceGatePresentationPolicy.retainsKoraPresentation(
                workspacePresentation: .workspaceUnavailable(message: "Try again."),
                aiAccess: .unavailable
            )
        )
        XCTAssertFalse(
            KoraWorkspaceGatePresentationPolicy.retainsKoraPresentation(
                workspacePresentation: .subscriptionRequired(message: "Upgrade."),
                aiAccess: .requiresPersonal
            )
        )
    }

    func testAppShellKeepsTheSameKoraDetailMountedAcrossTemporaryBillingGates() {
        XCTAssertTrue(
            KoraWorkspaceGatePresentationPolicy.keepsKoraDetailMounted(
                workspacePresentation: .available,
                aiAccess: .allowed,
                isInitialAccessCheck: false,
                isPresentingPlans: false
            )
        )
        XCTAssertTrue(
            KoraWorkspaceGatePresentationPolicy.keepsKoraDetailMounted(
                workspacePresentation: .checking,
                aiAccess: .checking,
                isInitialAccessCheck: true,
                isPresentingPlans: false
            )
        )
        XCTAssertTrue(
            KoraWorkspaceGatePresentationPolicy.keepsKoraDetailMounted(
                workspacePresentation: .billingUnavailable(message: "Try again."),
                aiAccess: .unavailable,
                isInitialAccessCheck: false,
                isPresentingPlans: false
            )
        )
        XCTAssertFalse(
            KoraWorkspaceGatePresentationPolicy.keepsKoraDetailMounted(
                workspacePresentation: .available,
                aiAccess: .checking,
                isInitialAccessCheck: true,
                isPresentingPlans: false
            )
        )
        XCTAssertFalse(
            KoraWorkspaceGatePresentationPolicy.keepsKoraDetailMounted(
                workspacePresentation: .subscriptionRequired(message: "Upgrade."),
                aiAccess: .requiresPersonal,
                isInitialAccessCheck: false,
                isPresentingPlans: false
            )
        )
        XCTAssertTrue(
            KoraWorkspaceGatePresentationPolicy.keepsKoraDetailMounted(
                workspacePresentation: .checking,
                aiAccess: .allowed,
                isInitialAccessCheck: false,
                isPresentingPlans: true
            )
        )
    }

    func testPhoneKeepsLegacyFullWidthTranscriptAndBubbleBehavior() {
        for width in [KTLayoutWidth.compact, .regular] {
            let policy = KoraLayoutPolicy.resolve(
                for: KTPlatformContext(deviceClass: .phone, layoutWidth: width)
            )

            XCTAssertNil(policy.conversationRailMaximumWidth)
            XCTAssertEqual(policy.userBubbleMaximumWidth, 330)
            XCTAssertEqual(policy.userBubbleWidthBehavior, .legacyPhone)
        }
    }

    func testCompactTabletUsesFullWidthRailWithContentHuggingBubbles() {
        let policy = KoraLayoutPolicy.resolve(
            for: KTPlatformContext(deviceClass: .tablet, layoutWidth: .compact)
        )

        XCTAssertNil(policy.conversationRailMaximumWidth)
        XCTAssertEqual(policy.userBubbleMaximumWidth, 330)
        XCTAssertEqual(policy.userBubbleWidthBehavior, .contentHugging)
    }

    func testRegularTabletUsesCenteredReadableRail() {
        let policy = KoraLayoutPolicy.resolve(
            for: KTPlatformContext(deviceClass: .tablet, layoutWidth: .regular)
        )

        XCTAssertEqual(policy.conversationRailMaximumWidth, 760)
        XCTAssertEqual(policy.userBubbleMaximumWidth, 460)
        XCTAssertEqual(policy.userBubbleWidthBehavior, .contentHugging)
    }

    func testDesktopUsesCenteredReadableRailAtEveryReportedWidth() {
        for width in [KTLayoutWidth.compact, .regular] {
            let policy = KoraLayoutPolicy.resolve(
                for: KTPlatformContext(deviceClass: .desktop, layoutWidth: width)
            )

            XCTAssertEqual(policy.conversationRailMaximumWidth, 760)
            XCTAssertEqual(policy.userBubbleMaximumWidth, 460)
            XCTAssertEqual(policy.userBubbleWidthBehavior, .contentHugging)
        }
    }
}
