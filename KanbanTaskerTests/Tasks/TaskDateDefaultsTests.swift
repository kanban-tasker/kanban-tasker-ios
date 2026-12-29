import XCTest

@testable import KanbanTasker

final class TaskDateDefaultsTests: XCTestCase {
    func testNewTaskHasNoInventedDeadline() {
        XCTAssertNil(KanbanTask.blank(boardId: 1, columnName: "Open").dueAt)
    }

    func testSuggestionRoundsUpAfterOneHourIncludingMidnight() throws {
        let formatter = ISO8601DateFormatter()
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(secondsFromGMT: 0)!
        for (input, expected) in [
            ("2026-11-05T16:00:00Z", "2026-11-05T17:00:00Z"),
            ("2026-11-05T16:00:01Z", "2026-11-05T17:15:00Z"),
            ("2026-11-05T16:14:59Z", "2026-11-05T17:15:00Z"),
            ("2026-11-05T23:50:00Z", "2026-11-06T01:00:00Z")
        ] {
            let now = try XCTUnwrap(formatter.date(from: input))
            XCTAssertEqual(TaskDateDefaults.suggestedDueDate(now: now, calendar: calendar), formatter.date(from: expected))
        }
    }

    func testSuggestionRemainsInFutureAcrossDaylightSavingChanges() throws {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = try XCTUnwrap(TimeZone(identifier: "America/Detroit"))
        let formatter = ISO8601DateFormatter()
        for input in ["2026-03-08T06:50:13Z", "2026-11-01T05:50:13Z"] {
            let now = try XCTUnwrap(formatter.date(from: input))
            let suggestion = TaskDateDefaults.suggestedDueDate(now: now, calendar: calendar)
            XCTAssertGreaterThanOrEqual(suggestion.timeIntervalSince(now), 3600)
            XCTAssertLessThan(suggestion.timeIntervalSince(now), 4500)
            XCTAssertEqual(calendar.component(.minute, from: suggestion) % 15, 0)
            XCTAssertEqual(calendar.component(.second, from: suggestion), 0)
        }
    }
}
