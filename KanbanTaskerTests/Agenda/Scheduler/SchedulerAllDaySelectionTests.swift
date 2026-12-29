import XCTest
@testable import KanbanTasker

final class SchedulerAllDaySelectionTests: XCTestCase {
    private let day = Date(timeIntervalSince1970: 1_794_369_600)
    private var entry: SchedulerGridEntry {
        SchedulerGridEntry(id: 7, title: "Release", start: day,
                           end: day.addingTimeInterval(86_400), isAllDay: true)
    }

    func testSelectionDismissesOverflowBeforeOpeningExactlyOnce() {
        var selection = SchedulerAllDaySelection()
        selection.show(day, scope: "account1:projection1")
        selection.select(entry)
        XCTAssertNil(selection.day)
        XCTAssertEqual(selection.pendingEntry, entry)
        XCTAssertEqual(selection.consume(in: [entry], scope: "account1:projection1"), 7)
        XCTAssertNil(selection.consume(in: [entry], scope: "account1:projection1"))
    }

    func testDoneAndInteractiveDismissalDoNotOpenATask() {
        var selection = SchedulerAllDaySelection()
        selection.show(day, scope: "scope")
        selection.cancel()
        XCTAssertNil(selection.consume(in: [entry], scope: "scope"))
        selection.show(day, scope: "scope")
        selection.day = nil
        XCTAssertNil(selection.consume(in: [entry], scope: "scope"))
    }

    func testChangedAccountOrProjectionCannotOpenReusedOccurrenceID() {
        for scope in ["otherAccount:projection1", "account1:projection2"] {
            var selection = SchedulerAllDaySelection()
            selection.show(day, scope: "account1:projection1")
            selection.select(entry)
            XCTAssertNil(selection.consume(in: [entry], scope: scope))
        }
    }

    func testRemovedOrChangedOccurrenceCannotOpenAfterDismissal() {
        let changed = SchedulerGridEntry(id: entry.id, title: "Different task",
                                        start: day, end: day, isAllDay: true)
        for entries in [[], [changed]] {
            var selection = SchedulerAllDaySelection()
            selection.show(day, scope: "scope")
            selection.select(entry)
            XCTAssertNil(selection.consume(in: entries, scope: "scope"))
        }
    }

    func testAllDayRailKeepsRoomForHourlySchedule() {
        XCTAssertEqual(SchedulerGridLayout.allDayPreviewLimit(width: 375, height: 600, rowHeight: 44, accessibility: false), 2)
        XCTAssertEqual(SchedulerGridLayout.allDayPreviewLimit(width: 1024, height: 720, rowHeight: 44, accessibility: false), 3)
        XCTAssertEqual(SchedulerGridLayout.allDayPreviewLimit(width: 1024, height: 300, rowHeight: 44, accessibility: false), 1)
        XCTAssertEqual(SchedulerGridLayout.allDayPreviewLimit(width: 375, height: 600, rowHeight: 90, accessibility: true), 1)
    }

    func testShortWindowsUseCountOnlyInsteadOfForcingAnAllDayPreview() {
        for width in [375.0, 600, 1024, 1440] {
            XCTAssertEqual(SchedulerGridLayout.allDayPreviewLimit(width: width, height: 240, rowHeight: 44, accessibility: false), 0)
            XCTAssertEqual(SchedulerGridLayout.allDayPreviewLimit(width: width, height: 240, rowHeight: 90, accessibility: true), 0)
        }
    }
}
