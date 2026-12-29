import Foundation

nonisolated struct AiAvailability: Codable, Equatable, Sendable {
    let available: Bool
    let reason: String?
    let policyVersion: String

    static let unavailable = AiAvailability(available: false, reason: "ai_region_check_unavailable", policyVersion: "unknown")

    var isValid: Bool {
        !policyVersion.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty &&
            (available ? reason == nil : !(reason?.isEmpty ?? true))
    }

    var message: String {
        switch reason {
        case "ai_region_unsupported": "Kora isn't available in your current region. Your boards and existing credits are unchanged."
        case "ai_region_unverified": "Kora couldn't verify your current region. Your boards and existing credits are unchanged."
        default: "Kora's regional availability check is temporarily unavailable. Please try again later."
        }
    }

    /// Only the server's documented status/code pairs establish that no work was accepted.
    static func rejection(from error: any Error) -> Self? {
        guard let apiError = error as? APIError, let code = apiError.problemCode else { return nil }
        switch (apiError.statusCode, code) {
        case (403, "ai_region_unsupported"), (403, "ai_region_unverified"), (503, "ai_region_check_unavailable"):
            return Self(available: false, reason: code, policyVersion: "unknown")
        default:
            return nil
        }
    }
}

nonisolated struct AiRegionUnavailableError: LocalizedError {
    let availability: AiAvailability
    var errorDescription: String? { availability.message }
}

/// Only an explicit allow can advertise AI-specific upgrades or credit offers.
nonisolated enum AiRegionalOffer: Equatable {
    case checking
    case blocked(String)
    case available

    init(_ decision: AiAvailability?) {
        guard let decision else { self = .checking; return }
        self = decision.available ? .available : .blocked(decision.message)
    }
}

protocol AiAvailabilityProviding: Sendable {
    func getAiAvailability() async throws -> AiAvailability
}

extension AiAvailabilityProviding {
    // Older/local adapters fail closed until explicitly implemented; tests opt into synthetic decisions.
    func getAiAvailability() async throws -> AiAvailability { .unavailable }
}
