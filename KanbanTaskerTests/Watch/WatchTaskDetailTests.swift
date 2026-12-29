import XCTest
@testable import KanbanTasker

@MainActor
final class WatchTaskDetailTests: XCTestCase {
    func testTypedRequestRoundTripKeepsRealReverseKeyAndSnapshotIdentity() throws {
        let request = WatchTaskDetailRequest(requestID: UUID(), phoneInstallationID: UUID(),
            snapshotRevision: 42, workspaceID: 9, taskID: 800, beforeStepID: 701, collectionVersion: "43")
        let data = try WatchTaskDetailCodec.encode(request)
        XCTAssertEqual(try WatchTaskDetailCodec.decode(WatchTaskDetailRequest.self, from: data), request)
        XCTAssertTrue(request.isValid)
    }

    func testPageKeepsFullCountsAndRejectsWrongRequestRevisionDuplicateAndIgnoredRealAnchor() throws {
        let request = WatchTaskDetailRequest(requestID: UUID(), phoneInstallationID: UUID(),
            snapshotRevision: 42, workspaceID: 9, taskID: 800, anchorStepID: 701, collectionVersion: "43")
        let items = [WidgetChecklistItemSnapshot(id: 701, title: " Raw ", isComplete: true, position: 9)]
        let page = WatchTaskDetailPage(request: request, items: items, totalCount: 1000,
            completedCount: 600, collectionVersion: "43", hasMore: true)
        XCTAssertNoThrow(try page.validate(for: request))
        var wrong = request
        wrong = WatchTaskDetailRequest(requestID: UUID(), phoneInstallationID: wrong.phoneInstallationID,
            snapshotRevision: wrong.snapshotRevision, workspaceID: wrong.workspaceID, taskID: wrong.taskID)
        XCTAssertThrowsError(try page.validate(for: wrong))
        XCTAssertThrowsError(try WatchTaskDetailPage(request: request, items: items + items,
            totalCount: 1000, completedCount: 600, collectionVersion: "43", hasMore: true).validate(for: request))
        XCTAssertThrowsError(try WatchTaskDetailPage(request: request, items: items,
            totalCount: 1000, completedCount: 600, collectionVersion: "44", hasMore: true).validate(for: request))
        XCTAssertThrowsError(try WatchTaskDetailPage(request: request, items: [],
            totalCount: 1000, completedCount: 600, collectionVersion: "43", hasMore: true).validate(for: request))
    }
}
