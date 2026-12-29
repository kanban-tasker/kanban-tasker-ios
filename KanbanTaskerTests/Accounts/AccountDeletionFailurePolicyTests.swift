import XCTest
@testable import KanbanTasker

@MainActor
final class AccountDeletionFailurePolicyTests: XCTestCase {
    func testAuthoritativeDeletionProblemIsRecognizedWithoutGuessingFromStatus() {
        let deletion = APIError.requestFailed(409, "Deleting", rawBody: "{\"code\":\"account_deletion_in_progress\"}")
        XCTAssertTrue(AccountDeletionFailurePolicy.isPending(deletion))
        XCTAssertFalse(AccountDeletionFailurePolicy.isPending(APIError.requestFailed(409, "Conflict")))
        XCTAssertFalse(AccountDeletionFailurePolicy.isPending(APIError.requestFailed(503, "Unavailable",
            rawBody: "{\"code\":\"billing_unavailable\",\"billingState\":\"unavailable\"}")))
    }

    func testWrappedProviderVerificationProblemStillPreservesDeletionState() {
        XCTAssertTrue(AccountDeletionFailurePolicy.isPending(BillingServiceError.backendVerificationFailed(
            "{\"code\":\"account_deletion_in_progress\"}")))
        XCTAssertFalse(AccountDeletionFailurePolicy.isPending(BillingServiceError.backendVerificationFailed("unavailable")))
    }
}
