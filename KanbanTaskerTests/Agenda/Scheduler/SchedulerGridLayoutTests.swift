import XCTest
@testable import KanbanTasker

final class SchedulerGridLayoutTests: XCTestCase {
    func testMonthAdaptsWithoutShrinkingDateTextOrTouchTargets() {
        for width in [320.0, 375, 600, 1024, 1440] {
            XCTAssertFalse(SchedulerGridLayout.monthUsesDayList(width: width, minimumDayWidth: 44))
        }
        XCTAssertTrue(SchedulerGridLayout.monthUsesDayList(width: 300, minimumDayWidth: 44))
        XCTAssertTrue(SchedulerGridLayout.monthUsesDayList(width: 375, minimumDayWidth: 100))
        XCTAssertTrue(SchedulerGridLayout.monthUsesDayList(width: 600, minimumDayWidth: 100))
        XCTAssertFalse(SchedulerGridLayout.monthUsesDayList(width: 1024, minimumDayWidth: 100))
        XCTAssertFalse(SchedulerGridLayout.monthUsesDayList(width: 706, minimumDayWidth: 100))
        XCTAssertTrue(SchedulerGridLayout.monthUsesDayList(width: 705, minimumDayWidth: 100))
    }

    func testMonthCountsDistinguishUnavailableAndSparseAuthoritativeSummary() {
        XCTAssertEqual(SchedulerGridLayout.monthCount(dayKey: "2026-11-11", summary: nil, loadedCount: 3, isStale: false), 3)
        XCTAssertEqual(SchedulerGridLayout.monthCount(dayKey: "2026-11-11", summary: [:], loadedCount: 3, isStale: false), 0)
        XCTAssertEqual(SchedulerGridLayout.monthCount(dayKey: "2026-11-11", summary: ["2026-11-12": 9], loadedCount: 3, isStale: false), 0)
        XCTAssertEqual(SchedulerGridLayout.monthCount(dayKey: "2026-11-11", summary: ["2026-11-11": 50], loadedCount: 3, isStale: false), 50)
        XCTAssertNil(SchedulerGridLayout.monthCount(dayKey: "2026-11-11", summary: [:], loadedCount: 3, isStale: true))
    }

    private var calendar: Calendar {
        var value = Calendar(identifier: .gregorian)
        value.timeZone = TimeZone(identifier: "America/New_York")!
        value.firstWeekday = 2
        return value
    }
    private func date(_ text: String) -> Date { ISO8601DateFormatter().date(from: text)! }
    private var day: Date { date("2026-11-11T00:00:00-05:00") }
    private func item(_ id: Int, _ start: String, _ end: String, deadline: Bool = false) -> SchedulerGridEntry {
        SchedulerGridEntry(id: id, title: "Task \(id)", start: date(start), end: date(end), isDeadline: deadline)
    }

    func testDraftSlotsUseWallTimeAtDifferentScalesAndStopAtMidnight() {
        for height in [72.0, 108, 144] {
            func slot(_ hour: Double) -> Date? {
                SchedulerGridLayout.draftStart(day: day, y: hour * height, hourHeight: height, calendar: calendar)
            }
            XCTAssertEqual(slot(0), day)
            XCTAssertEqual(slot(9.6), date("2026-11-11T09:30:00-05:00"))
            XCTAssertEqual(slot(23.99), date("2026-11-11T23:45:00-05:00"))
            XCTAssertNil(slot(24))
            XCTAssertNil(slot(-1))
        }
    }

    func testDraftSlotsAdvanceThroughDSTGapAndChooseFirstRepeatedQuarter() {
        let spring = date("2026-03-08T00:00:00-05:00")
        let fall = date("2026-11-01T00:00:00-04:00")
        XCTAssertEqual(SchedulerGridLayout.draftStart(day: spring, y: 150, hourHeight: 60, calendar: calendar),
                       date("2026-03-08T03:00:00-04:00"))
        XCTAssertEqual(SchedulerGridLayout.draftStart(day: fall, y: 90, hourHeight: 60, calendar: calendar),
                       date("2026-11-01T01:30:00-04:00"))
    }

    func testDayWeekMonthUseCalendarBoundariesAndLeapYear() {
        XCTAssertEqual(SchedulerGridLayout.days(containing: day, mode: .day, calendar: calendar).count, 1)
        let week = SchedulerGridLayout.days(containing: day, mode: .week, calendar: calendar)
        XCTAssertEqual(week.count, 7)
        XCTAssertEqual(calendar.component(.weekday, from: week[0]), 2)
        XCTAssertEqual(SchedulerGridLayout.days(containing: date("2028-02-15T12:00:00Z"), mode: .month, calendar: calendar).count, 29)
        XCTAssertEqual(SchedulerGridLayout.monthLeadingSpaces(day, calendar: calendar), 6)
    }

    func testDSTDaysAreNotAssumedToBe86400Seconds() {
        for (text, hours) in [("2026-03-08T12:00:00Z", 23), ("2026-11-01T12:00:00Z", 25)] {
            let days = SchedulerGridLayout.days(containing: date(text), mode: .week, calendar: calendar)
            XCTAssertEqual(days.count, 7)
            XCTAssertTrue(days.contains { calendar.dateInterval(of: .day, for: $0)!.duration == Double(hours) * 3600 })
        }
    }

    func testMidnightDSTGapDoesNotShiftFollowingDayIdentities() {
        var zoneCalendar = Calendar(identifier: .gregorian)
        zoneCalendar.timeZone = TimeZone(identifier: "America/Santiago")!
        zoneCalendar.firstWeekday = 1
        // The transition day begins at 01:00; subsequent days begin at midnight.
        // Their IDs must match startOfDay, which the selected-date scroll uses.
        let selected = date("2026-09-06T12:00:00Z")
        for mode in [SchedulerMode.week, .month] {
            let days = SchedulerGridLayout.days(containing: selected, mode: mode, calendar: zoneCalendar)
            XCTAssertEqual(days.count, mode == .week ? 7 : 30)
            XCTAssertTrue(days.allSatisfy { $0 == zoneCalendar.startOfDay(for: $0) },
                          "A midnight gap must not carry 01:00 into later day IDs")
            for pair in zip(days, days.dropFirst()) {
                XCTAssertEqual(zoneCalendar.dateInterval(of: .day, for: pair.0)?.end, pair.1)
            }
        }
    }

    func testOverlapsGetSeparateLanesAndIndependentGroupsReturnToFullWidth() {
        let entries = [item(1, "2026-11-11T09:00:00-05:00", "2026-11-11T11:00:00-05:00"),
                       item(2, "2026-11-11T10:00:00-05:00", "2026-11-11T12:00:00-05:00"),
                       item(3, "2026-11-11T12:00:00-05:00", "2026-11-11T13:00:00-05:00")]
        let result = SchedulerGridLayout.placements(entries: entries, day: day, calendar: calendar)
        XCTAssertEqual(result.map(\.lane), [0, 1, 0])
        XCTAssertEqual(result.map(\.laneCount), [2, 2, 1])
        XCTAssertEqual(result[0].top, 9 * 72)
        XCTAssertEqual(result[0].height, 2 * 72)
    }

    func testShortBlocksHave44PointTargetsAndDoNotVisuallyOverlap() {
        let entries = [item(1, "2026-11-11T09:00:00-05:00", "2026-11-11T09:05:00-05:00"),
                       item(2, "2026-11-11T09:10:00-05:00", "2026-11-11T09:15:00-05:00")]
        let result = SchedulerGridLayout.placements(entries: entries, day: day, calendar: calendar)
        XCTAssertEqual(result.map(\.height), [44, 44])
        XCTAssertEqual(result.map(\.laneCount), [2, 2])
    }

    func testDeadlineDoesNotInventDurationAndMidnightBelongsToNextDay() {
        let entry = item(1, "2026-11-11T23:59:00-05:00", "2026-11-12T02:00:00-05:00", deadline: true)
        let next = item(2, "2026-11-12T00:00:00-05:00", "2026-11-12T01:00:00-05:00")
        let result = SchedulerGridLayout.placements(entries: [entry, next], day: day, calendar: calendar)
        XCTAssertEqual(result.map(\.id), [1]); XCTAssertEqual(result[0].height, 44)
        XCTAssertLessThanOrEqual(result[0].top + result[0].height, 24 * 72)
    }

    func testMultiDayClipsAtMidnightWithoutDuplicatingAtExclusiveEnd() {
        let entry = item(1, "2026-11-10T23:00:00-05:00", "2026-11-12T00:00:00-05:00")
        let result = SchedulerGridLayout.placements(entries: [entry], day: day, calendar: calendar)
        XCTAssertEqual(result[0].top, 0); XCTAssertEqual(result[0].height, 24 * 72)
        XCTAssertTrue(SchedulerGridLayout.placements(entries: [entry], day: date("2026-11-12T12:00:00-05:00"), calendar: calendar).isEmpty)
    }

    func testAllDayExcludedFromHourlyGridAndDSTFoldHasPositiveTarget() {
        let start = date("2026-11-01T01:45:00-04:00"), end = date("2026-11-01T01:15:00-05:00")
        let entries = [SchedulerGridEntry(id: 1, title: "Fold", start: start, end: end),
                       SchedulerGridEntry(id: 2, title: "All day", start: start, end: end, isAllDay: true)]
        let result = SchedulerGridLayout.placements(entries: entries, day: start, calendar: calendar)
        XCTAssertEqual(result.map(\.id), [1]); XCTAssertEqual(result[0].height, 44)
        XCTAssertEqual(result[0].entry.end.timeIntervalSince(result[0].entry.start), 1800)
    }

    func testLayoutIsStableForTiedTimesAndThreeHundredCollisions() {
        let entries = (1...300).map { SchedulerGridEntry(id: $0, title: "Task", start: day, end: day.addingTimeInterval(3600)) }
        let result = SchedulerGridLayout.placements(entries: entries.reversed(), day: day, calendar: calendar)
        XCTAssertEqual(result.map(\.id), Array(1...300))
        XCTAssertTrue(result.allSatisfy { $0.laneCount == 300 })
        XCTAssertEqual(Set(result.map(\.lane)).count, 300)
    }

    @MainActor func testServerDueOccurrencePreservesIdentityButNotArtificialDuration() throws {
        let occurrence = try SchedulerFixture.decode(SchedulerOccurrence.self, SchedulerFixture.occurrenceJSON(11).replacingOccurrences(of: "WorkBlock", with: "Due"))
        let entry = SchedulerGridEntry(occurrence)
        XCTAssertEqual(entry.id, 11); XCTAssertTrue(entry.isDeadline)
        XCTAssertEqual(entry.end, entry.start)
    }

    @MainActor private func serverEntry(kind: String, start: String, end: String,
                                        allDay: Bool = false, recurring: Bool = false) throws -> SchedulerGridEntry {
        let json = SchedulerFixture.occurrenceJSON(11)
            .replacingOccurrences(of: "\"kind\":\"WorkBlock\"", with: "\"kind\":\"\(kind)\"")
            .replacingOccurrences(of: "\"startsAt\":\"2026-10-03T12:00:00Z\"", with: "\"startsAt\":\"\(start)\"")
            .replacingOccurrences(of: "\"endsAt\":\"2026-10-03T13:00:00Z\"", with: "\"endsAt\":\"\(end)\"")
            .replacingOccurrences(of: "\"isAllDay\":false", with: "\"isAllDay\":\(allDay)")
            .replacingOccurrences(of: "\"isRecurring\":true", with: "\"isRecurring\":\(recurring)")
        return try SchedulerGridEntry(SchedulerFixture.decode(SchedulerOccurrence.self, json))
    }

    @MainActor func testLateNightStartMarkerBelongsOnlyToAnchorDay() throws {
        for recurring in [false, true] {
            let entry = try serverEntry(kind: "Start", start: "2026-11-11T23:50:00-05:00",
                                        end: "2026-11-12T00:20:00-05:00", recurring: recurring)
            XCTAssertEqual(entry.id, 11)
            XCTAssertFalse(entry.isDeadline, "A Start marker must not acquire Due copy or a flag")
            XCTAssertEqual(entry.end, entry.start, "The server display interval is not work duration")
            let nextDay = date("2026-11-12T00:00:00-05:00")
            XCTAssertTrue(entry.intersects(calendar.dateInterval(of: .day, for: day)!))
            XCTAssertFalse(entry.intersects(calendar.dateInterval(of: .day, for: nextDay)!))
            let placements = SchedulerGridLayout.placements(entries: [entry], day: day, calendar: calendar)
            XCTAssertEqual(placements.map(\.id), [11])
            XCTAssertEqual(placements.first?.height, 44)
            XCTAssertLessThanOrEqual(try XCTUnwrap(placements.first).top + 44, 24 * 72)
            XCTAssertTrue(SchedulerGridLayout.placements(entries: [entry], day: nextDay, calendar: calendar).isEmpty)
        }
    }

    @MainActor func testStartMarkerMembershipMatchesDayWeekAndMonthAcrossTimeZones() throws {
        let entry = try serverEntry(kind: "Start", start: "2026-12-01T04:50:00Z", end: "2026-12-01T05:20:00Z")
        for zone in ["America/Detroit", "America/Los_Angeles", "Europe/Berlin", "Asia/Kathmandu"] {
            var displayCalendar = calendar
            displayCalendar.timeZone = try XCTUnwrap(TimeZone(identifier: zone))
            let anchorDay = displayCalendar.startOfDay(for: entry.start)
            for mode in SchedulerMode.allCases {
                let days = SchedulerGridLayout.days(containing: entry.start, mode: mode, calendar: displayCalendar)
                let occupied = days.filter { entry.intersects(displayCalendar.dateInterval(of: .day, for: $0)!) }
                XCTAssertEqual(occupied, [anchorDay], "\(zone), \(mode)")
            }
            let nextDay = try XCTUnwrap(displayCalendar.dateInterval(of: .day, for: anchorDay)).end
            XCTAssertFalse(entry.intersects(displayCalendar.dateInterval(of: .day, for: nextDay)!))
        }
    }

    @MainActor func testMidnightAllDayStartStaysInItsCivilDayAcrossDST() throws {
        for (start, end) in [("2026-03-08T00:00:00-05:00", "2026-03-09T00:00:00-04:00"),
                             ("2026-11-01T00:00:00-04:00", "2026-11-02T00:00:00-05:00")] {
            let entry = try serverEntry(kind: "Start", start: start, end: end, allDay: true)
            let interval = try XCTUnwrap(calendar.dateInterval(of: .day, for: entry.start))
            XCTAssertTrue(entry.isAllDay)
            XCTAssertTrue(entry.intersects(interval))
            XCTAssertFalse(entry.intersects(calendar.dateInterval(of: .day, for: interval.start.addingTimeInterval(-1))!))
            XCTAssertFalse(entry.intersects(calendar.dateInterval(of: .day, for: interval.end)!))
            XCTAssertTrue(SchedulerGridLayout.placements(entries: [entry], day: entry.start, calendar: calendar).isEmpty)
        }
    }

    @MainActor func testServerOvernightWorkBlockKeepsBothDaysAndActualEnd() throws {
        for recurring in [false, true] {
            let entry = try serverEntry(kind: "WorkBlock", start: "2026-11-11T23:50:00-05:00",
                                        end: "2026-11-12T00:20:00-05:00", recurring: recurring)
            XCTAssertEqual(entry.end, date("2026-11-12T00:20:00-05:00"))
            for day in [day, date("2026-11-12T00:00:00-05:00")] {
                XCTAssertTrue(entry.intersects(calendar.dateInterval(of: .day, for: day)!))
                XCTAssertEqual(SchedulerGridLayout.placements(entries: [entry], day: day, calendar: calendar).map(\.id), [11])
            }
        }
    }

    @MainActor func testServerMultiDayWorkBlockPreservesExclusiveEndAcrossDST() throws {
        for allDay in [false, true] {
            for (start, end) in [("2026-03-07T23:00:00-05:00", "2026-03-09T00:00:00-04:00"),
                                 ("2026-10-31T23:00:00-04:00", "2026-11-02T00:00:00-05:00")] {
                let entry = try serverEntry(kind: "WorkBlock", start: start, end: end, allDay: allDay)
                let firstDay = try XCTUnwrap(calendar.dateInterval(of: .day, for: entry.start))
                let secondDay = try XCTUnwrap(calendar.dateInterval(of: .day, for: firstDay.end))
                XCTAssertEqual(entry.end, date(end))
                XCTAssertTrue(entry.intersects(firstDay))
                XCTAssertTrue(entry.intersects(secondDay))
                XCTAssertFalse(entry.intersects(calendar.dateInterval(of: .day, for: entry.end)!))
                let placements = SchedulerGridLayout.placements(entries: [entry], day: secondDay.start, calendar: calendar)
                XCTAssertEqual(placements.map(\.id), allDay ? [] : [11])
            }
        }
    }
}
