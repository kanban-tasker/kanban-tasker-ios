import XCTest
@testable import KanbanTasker

@MainActor
final class ListRecurrencePresentationTests: XCTestCase {
    func testNoRecurrenceDoesNotDisplayAnInactiveInterval() {
        XCTAssertNil(RecurrenceIntervalPresentation.intervalLabel(kind: nil, interval: 1))
        XCTAssertNil(RecurrenceIntervalPresentation.intervalLabel(kind: "None", interval: 1))
        XCTAssertNil(RecurrenceIntervalPresentation.intervalLabel(kind: "None", interval: 14))
        XCTAssertNil(RecurrenceIntervalPresentation.intervalLabel(kind: "none", interval: 30))
    }

    func testRecurringCopyUsesUnitsAndPluralization() {
        for (kind, unit) in [("Daily", "day"), ("Weekly", "week"), ("Monthly", "month")] {
            XCTAssertEqual(RecurrenceIntervalPresentation.intervalLabel(kind: kind, interval: 1), "Every 1 \(unit)")
            XCTAssertEqual(RecurrenceIntervalPresentation.intervalLabel(kind: kind, interval: 2), "Every 2 \(unit)s")
            XCTAssertEqual(RecurrenceIntervalPresentation.intervalLabel(kind: kind, interval: 365), "Every 365 \(unit)s")
        }
    }

    func testUnknownFutureRecurrenceHasSafeIntervalCopy() {
        XCTAssertEqual(RecurrenceIntervalPresentation.intervalLabel(kind: "Custom", interval: 3), "Repeat interval: 3")
    }

    func testTaskDraftPresentationDoesNotResetItsSavedIntervalOrKind() {
        var task = KanbanTask.blank(boardId: 7, columnName: "Open")
        task.recurrenceKind = "None"
        task.recurrenceInterval = 12
        XCTAssertNil(RecurrenceIntervalPresentation.intervalLabel(kind: task.recurrenceKind, interval: task.recurrenceInterval ?? 1))
        XCTAssertEqual(task.recurrenceKind, "None")
        XCTAssertEqual(task.recurrenceInterval, 12)
        task.recurrenceKind = "Weekly"
        XCTAssertEqual(RecurrenceIntervalPresentation.intervalLabel(kind: task.recurrenceKind, interval: task.recurrenceInterval ?? 1), "Every 12 weeks")
    }
}
