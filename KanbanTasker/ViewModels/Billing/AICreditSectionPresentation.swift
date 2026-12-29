import Foundation

/// Identifies rows already shown on this visit, not permission to buy.
struct PresentedCreditPacks: Equatable {
    let accountGeneration: UInt
    let productIDs: [String]

    func shouldShow(for presentation: AICreditSectionPresentation, previous: Self?) -> Bool {
        switch presentation {
        case .allowedWithProducts, .allowedWithoutProducts:
            return true
        case .checkingRegion:
            return previous == self && !productIDs.isEmpty
        default:
            return false
        }
    }
}

enum AICreditSectionPresentation: Equatable, Sendable {
    case checking
    case unavailable
    case checkingRegion
    case regionUnavailable(String)
    case requiresPersonal
    case allowedWithoutProducts
    case allowedWithProducts

    static func resolve(
        access: BillingFeatureAccess,
        hasProducts: Bool,
        region: AiAvailability?
    ) -> AICreditSectionPresentation {
        switch access {
        case .checking:
            return .checking
        case .unavailable:
            return .unavailable
        case .requiresPersonal, .allowed:
            switch AiRegionalOffer(region) {
            // A known plan requirement is informative, not an offer. Keep it
            // stable while checking the region; only an allow may expose packs.
            case .checking: return access == .requiresPersonal ? .requiresPersonal : .checkingRegion
            case .blocked(let message): return .regionUnavailable(message)
            case .available:
                if access == .requiresPersonal { return .requiresPersonal }
                return hasProducts ? .allowedWithProducts : .allowedWithoutProducts
            }
        }
    }

    // A region read gates new offers, not an existing user's balance. Free users
    // must not briefly see counters just because an overview carries usage data.
    func showsBalance(access: BillingFeatureAccess, hasBalance: Bool) -> Bool {
        switch self {
        case .allowedWithProducts, .allowedWithoutProducts, .checkingRegion: access == .allowed
        case .regionUnavailable: access == .allowed || (access == .requiresPersonal && hasBalance)
        default: false
        }
    }

    func regionNotice(hasVisibleBalance: Bool) -> String? {
        switch self {
        case .checkingRegion where !hasVisibleBalance: "Checking Kora availability."
        case .regionUnavailable(let message): message
        default: nil
        }
    }

    var subtitle: String {
        switch self {
        case .checking:
            return "Checking AI credit access with Kanban."
        case .unavailable:
            return "AI credit availability could not be verified."
        case .checkingRegion, .regionUnavailable:
            return "AI credits for Kora."
        case .requiresPersonal:
            return "AI credits for Kora."
        case .allowedWithoutProducts, .allowedWithProducts:
            return "AI credits for Kora."
        }
    }
}
