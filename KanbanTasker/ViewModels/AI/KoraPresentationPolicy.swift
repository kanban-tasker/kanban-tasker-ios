import Foundation

enum KoraActiveConversationAction: Equatable, Sendable {
    case preserve
    case clear
    case deferCleanup
}

struct KoraAccessTransitionResolution: Equatable, Sendable {
    let activeConversationAction: KoraActiveConversationAction
    let shouldDismissSecondaryPresentations: Bool
    let shouldLoadConversationHistory: Bool
    let shouldRestoreTranscriptScroll: Bool
}

enum KoraAccessTransitionPolicy {
    static func resolve(
        previousAccess: BillingFeatureAccess?,
        currentAccess: BillingFeatureAccess,
        isPresentingPlans: Bool,
        conversationHistoryNeedsInitialLoad: Bool
    ) -> KoraAccessTransitionResolution {
        switch currentAccess {
        case .checking, .unavailable:
            return KoraAccessTransitionResolution(
                activeConversationAction: .preserve,
                shouldDismissSecondaryPresentations: true,
                shouldLoadConversationHistory: false,
                shouldRestoreTranscriptScroll: false
            )
        case .requiresPersonal:
            if isPresentingPlans {
                return KoraAccessTransitionResolution(
                    activeConversationAction: .deferCleanup,
                    shouldDismissSecondaryPresentations: false,
                    shouldLoadConversationHistory: false,
                    shouldRestoreTranscriptScroll: false
                )
            }

            return KoraAccessTransitionResolution(
                activeConversationAction: .clear,
                shouldDismissSecondaryPresentations: true,
                shouldLoadConversationHistory: false,
                shouldRestoreTranscriptScroll: false
            )
        case .allowed:
            return KoraAccessTransitionResolution(
                activeConversationAction: .preserve,
                shouldDismissSecondaryPresentations: false,
                shouldLoadConversationHistory: conversationHistoryNeedsInitialLoad,
                shouldRestoreTranscriptScroll: previousAccess == .checking || previousAccess == .unavailable
            )
        }
    }
}

enum KoraWorkspaceGatePresentationPolicy {
    static func keepsKoraDetailMounted(
        workspacePresentation: HostedWorkspaceAccessResolution.Presentation,
        aiAccess: BillingFeatureAccess,
        isInitialAccessCheck: Bool,
        isPresentingPlans: Bool
    ) -> Bool {
        // The Plans sheet is hosted by AiAssistantView. Keep that host mounted
        // until the user dismisses it, then enforce the latest access result.
        if isPresentingPlans {
            return true
        }
        if workspacePresentation == .available {
            return !isInitialAccessCheck
        }
        return retainsKoraPresentation(
            workspacePresentation: workspacePresentation,
            aiAccess: aiAccess
        )
    }

    static func retainsKoraPresentation(
        workspacePresentation: HostedWorkspaceAccessResolution.Presentation,
        aiAccess: BillingFeatureAccess
    ) -> Bool {
        if workspacePresentation.isChecking, aiAccess == .checking {
            return true
        }
        return workspacePresentation.isBillingUnavailable && aiAccess == .unavailable
    }
}

enum KoraUserBubbleWidthBehavior: Equatable, Sendable {
    case legacyPhone
    case contentHugging
}

struct KoraLayoutPolicy: Equatable, Sendable {
    let conversationRailMaximumWidth: CGFloat?
    let userBubbleMaximumWidth: CGFloat
    let userBubbleWidthBehavior: KoraUserBubbleWidthBehavior

    static func resolve(for platform: KTPlatformContext) -> KoraLayoutPolicy {
        switch platform.deviceClass {
        case .phone:
            return KoraLayoutPolicy(
                conversationRailMaximumWidth: nil,
                userBubbleMaximumWidth: 330,
                userBubbleWidthBehavior: .legacyPhone
            )
        case .tablet where platform.layoutWidth == .compact:
            return KoraLayoutPolicy(
                conversationRailMaximumWidth: nil,
                userBubbleMaximumWidth: 330,
                userBubbleWidthBehavior: .contentHugging
            )
        case .tablet, .desktop:
            return KoraLayoutPolicy(
                conversationRailMaximumWidth: 760,
                userBubbleMaximumWidth: 460,
                userBubbleWidthBehavior: .contentHugging
            )
        }
    }
}
