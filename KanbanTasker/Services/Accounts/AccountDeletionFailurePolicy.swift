import Foundation

/// Match the authoritative problem code; an unrelated Billing outage is not deletion.
enum AccountDeletionFailurePolicy {
    static func isPending(_ error: any Error) -> Bool {
        if let apiError = error as? APIError { return apiError.isAccountDeletionInProgress }
        guard case BillingServiceError.backendVerificationFailed(let body) = error,
              let data = body.data(using: .utf8),
              let problem = try? JSONDecoder().decode(APIProblemDetails.self, from: data) else { return false }
        return problem.code?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            == "account_deletion_in_progress"
    }
}
