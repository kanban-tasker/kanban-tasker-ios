import Foundation

/// Presentation only: admission, polling and cleanup remain coordinator-owned.
struct AccountDeletionPresentation {
    let showsConfirmation: Bool
    let showsRecoveryActions: Bool
    let allowsRecoverySignOut: Bool
    let progressLabel: String?
    let statusText: String

    init(operation: AccountDeletionOperation?, isComplete: Bool, isWorking: Bool,
         hasUncertainRequest: Bool, recoveryOnly: Bool) {
        showsConfirmation = !recoveryOnly && operation == nil
            && !hasUncertainRequest && !isComplete
        showsRecoveryActions = !isWorking && !isComplete
        allowsRecoverySignOut = !isWorking && !isComplete
            && (recoveryOnly || operation != nil || hasUncertainRequest)

        if isComplete {
            progressLabel = nil
            statusText = "Account deletion is complete. Finishing local cleanup."
        } else if operation?.state == "reconciliation_required" {
            progressLabel = isWorking ? "Checking deletion status…" : nil
            statusText = "Deletion needs support review. Contact support for help with the existing request; do not start another deletion."
        } else if operation?.needsAppleAuthorization == true {
            progressLabel = isWorking ? "Confirming with Apple…" : nil
            statusText = "Confirm with Apple again to continue the accepted deletion."
        } else if isWorking {
            progressLabel = operation == nil ? "Checking deletion status…" : "Deleting account…"
            statusText = "This may take a moment. We’ll check automatically and keep your local data until deletion is confirmed."
        } else {
            progressLabel = nil
            statusText = "Deletion is not confirmed yet. Check its status to continue. Your local data has been kept."
        }
    }
}
