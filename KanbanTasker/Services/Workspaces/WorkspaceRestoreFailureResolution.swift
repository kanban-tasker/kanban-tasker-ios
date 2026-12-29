import Foundation

enum WorkspaceRestoreFailureResolution: Equatable, Sendable {
    case billingUnavailable(BillingAvailabilityIssue)
    case workspaceLimit(message: String)
    case other(message: String)

    static func resolve(_ error: any Error) -> WorkspaceRestoreFailureResolution {
        if let apiError = error as? APIError,
           let issue = apiError.billingAvailabilityIssue {
            return .billingUnavailable(issue)
        }

        if let apiError = error as? APIError,
           apiError.statusCode == 402,
           apiError.problemFeature == "max_workspaces" {
            return .workspaceLimit(message: APIError.userFacingMessage(for: apiError))
        }

        return .other(message: APIError.userFacingMessage(for: error))
    }
}
