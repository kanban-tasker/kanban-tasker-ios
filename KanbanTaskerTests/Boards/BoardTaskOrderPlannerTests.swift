import XCTest
@testable import KanbanTasker

final class BoardTaskOrderPlannerTests: XCTestCase {
    func testMiddleWindowUsesRealNeighborIDsWithoutInventingColumnEdges() throws {
        let intents = try BoardTaskOrderPlanner.intents(currentIDs: [44, 45, 46], desiredIDs: [46, 44, 45])
        XCTAssertEqual(intents, [BoardTaskOrderIntent(taskID: 46, beforeID: 44, afterID: nil)])
        // The server resolves the predecessor of44. Nil does not claim a page edge.
    }

    func testUnchangedOrderDoesNotWriteAndInvalidDraftCannotDiscardTasks() throws {
        XCTAssertTrue(try BoardTaskOrderPlanner.intents(currentIDs: [44, 45], desiredIDs: [44, 45]).isEmpty)
        for desired in [[44], [44, 44], [44, 999]] {
            XCTAssertThrowsError(try BoardTaskOrderPlanner.intents(currentIDs: [44, 45], desiredIDs: desired))
        }
        XCTAssertThrowsError(try BoardTaskOrderPlanner.intents(currentIDs: [-1], desiredIDs: [-1]))
    }
}
