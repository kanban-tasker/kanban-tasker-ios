import XCTest
@testable import KanbanTasker

@MainActor
final class SchedulerVisibleSnapshotTests: XCTestCase {
    func testNoDeletionPreservesServerTotalsForAPartialWindow() throws {
        let rows = try [SchedulerFixture.occurrence(1), SchedulerFixture.occurrence(2)]
        let snapshot = SchedulerVisibleSnapshot(items: rows, totalCount: 1_000) { _, _ in false }
        XCTAssertEqual(snapshot.items.map(\.id), [1, 2])
        XCTAssertEqual(snapshot.totalCount, 1_000)
        XCTAssertFalse(snapshot.dayCountsAreStale)
    }

    func testDeletionRemovesEveryLoadedOccurrenceButNotAnotherWorkspace() throws {
        let otherWorkspace = try SchedulerFixture.decode(SchedulerOccurrence.self,
            SchedulerFixture.occurrenceJSON(3).replacingOccurrences(of: "\"workspaceId\":7", with: "\"workspaceId\":8"))
        let rows = try [SchedulerFixture.occurrence(1), SchedulerFixture.occurrence(2), otherWorkspace]
        let snapshot = SchedulerVisibleSnapshot(items: rows, totalCount: 1_000) { task, workspace in
            task == 42 && workspace == 7
        }
        XCTAssertEqual(snapshot.items.map(\.id), [3])
        XCTAssertEqual(snapshot.totalCount, 998, "Subtract occurrences, not distinct task IDs or unloaded guesses")
        XCTAssertTrue(snapshot.dayCountsAreStale, "Do not pass stale day totals to Month as current counts")
        XCTAssertEqual(rows.count, 3, "The authoritative projection must remain untouched")
    }

    func testFreshProjectionClearsStalePresentationWithoutDoubleSubtracting() throws {
        let before = SchedulerVisibleSnapshot(items: [try SchedulerFixture.occurrence(1)], totalCount: 1) { _, _ in true }
        XCTAssertEqual(before.totalCount, 0)
        XCTAssertTrue(before.dayCountsAreStale)
        // The fresh server projection no longer contains the confirmed deletion.
        let after = SchedulerVisibleSnapshot(items: [], totalCount: 0) { _, _ in true }
        XCTAssertEqual(after.totalCount, 0)
        XCTAssertFalse(after.dayCountsAreStale)
    }

    func testMissingLoadedDeletionDoesNotInventAnAdjustment() throws {
        let snapshot = SchedulerVisibleSnapshot(items: [try SchedulerFixture.occurrence(1)], totalCount: 10) {
            task, _ in task == 99
        }
        XCTAssertEqual(snapshot.totalCount, 10)
        XCTAssertFalse(snapshot.dayCountsAreStale)
    }
}
