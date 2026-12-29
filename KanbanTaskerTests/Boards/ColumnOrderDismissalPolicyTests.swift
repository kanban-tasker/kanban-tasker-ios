import XCTest
@testable import KanbanTasker

final class ColumnOrderDismissalPolicyTests: XCTestCase {
    func testUninitializedOrUnloadedSheetDoesNotInventAnOrderDraft() {
        XCTAssertFalse(ColumnOrderDismissalPolicy.hasDraft(isLoaded: false, currentIDs: nil, desiredIDs: []))
        XCTAssertFalse(ColumnOrderDismissalPolicy.hasDraft(isLoaded: true, currentIDs: nil, desiredIDs: []))
        XCTAssertFalse(ColumnOrderDismissalPolicy.hasDraft(isLoaded: false, currentIDs: [1, 2], desiredIDs: []))
    }

    func testOnlyChangedOwnedOrderNeedsDiscardConfirmation() {
        XCTAssertFalse(ColumnOrderDismissalPolicy.hasDraft(isLoaded: true, currentIDs: [1, 2], desiredIDs: [1, 2]))
        XCTAssertTrue(ColumnOrderDismissalPolicy.hasDraft(isLoaded: true, currentIDs: [1, 2], desiredIDs: [2, 1]))
        XCTAssertEqual(ColumnOrderDismissalPolicy.decision(hasDraft: false, isSaving: false), .dismiss)
        XCTAssertEqual(ColumnOrderDismissalPolicy.decision(hasDraft: true, isSaving: false), .confirmDiscard)
    }

    func testSavingBlocksBothCleanAndDirtyDismissal() {
        XCTAssertEqual(ColumnOrderDismissalPolicy.decision(hasDraft: false, isSaving: true), .blocked)
        XCTAssertEqual(ColumnOrderDismissalPolicy.decision(hasDraft: true, isSaving: true), .blocked)
    }
}
