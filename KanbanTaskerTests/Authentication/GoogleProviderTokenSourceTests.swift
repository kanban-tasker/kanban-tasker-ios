import Foundation
import XCTest
@testable import KanbanTasker

final class GoogleProviderTokenSourceTests: XCTestCase {
    func testExactGoogleChooserCancellationIsRecognized() {
        let error = NSError(domain: "com.google.GIDSignIn", code: -5)

        XCTAssertTrue(GoogleProviderTokenSource.isCancellation(error))
    }

    func testOtherGoogleErrorsAreNotTreatedAsCancellation() {
        XCTAssertFalse(
            GoogleProviderTokenSource.isCancellation(
                NSError(domain: "com.google.GIDSignIn", code: -2)
            )
        )
        XCTAssertFalse(
            GoogleProviderTokenSource.isCancellation(
                NSError(domain: "com.example", code: -5)
            )
        )
    }
}
