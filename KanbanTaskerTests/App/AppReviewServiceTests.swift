import XCTest
@testable import KanbanTasker

@MainActor
final class AppReviewServiceTests: XCTestCase {
    func testWriteReviewURLRequiresConfiguredAppStoreId() {
        XCTAssertNil(AppReviewService.writeReviewURL(appStoreAppId: nil))
        XCTAssertNil(AppReviewService.writeReviewURL(appStoreAppId: ""))
        XCTAssertNil(AppReviewService.writeReviewURL(appStoreAppId: "abc123"))
    }

    func testWriteReviewURLUsesAppStoreId() {
        XCTAssertEqual(
            AppReviewService.writeReviewURL(appStoreAppId: " 123456789 ")?.absoluteString,
            "https://apps.apple.com/app/id123456789?action=write-review"
        )
    }
}
