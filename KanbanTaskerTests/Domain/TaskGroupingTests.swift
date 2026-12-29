import XCTest
@testable import KanbanTasker

final class TaskGroupingTests: XCTestCase {
    @MainActor
    func testFloatingDatesRetainTheirDayAcrossDSTAndLocalMidnight() throws {
        for zone in ["America/Detroit", "America/Phoenix", "Asia/Kathmandu", "Australia/Lord_Howe", "UTC"] {
            var local = utcCalendar
            local.timeZone = try XCTUnwrap(TimeZone(identifier: zone))
            for (month, day) in [(3, 8), (11, 1), (12, 13), (10, 4), (4, 5)] {
                let wire = date(month: month, day: day, hour: 0)
                var task = makeTask(id: 1, dueAt: wire)
                let start = try XCTUnwrap(task.displayDueDate(calendar: local))
                let next = try XCTUnwrap(local.date(byAdding: .day, value: 1, to: start))
                XCTAssertEqual(local.component(.day, from: start), day)
                XCTAssertEqual(local.component(.hour, from: start), 0)
                XCTAssertFalse(TaskDateGrouping.isOverdue(task, now: next.addingTimeInterval(-1), calendar: local))
                XCTAssertTrue(TaskDateGrouping.isOverdue(task, now: next, calendar: local))
                XCTAssertEqual(TaskDateGrouping.overdueDetailText(task, now: next, calendar: local), "Overdue by 1 day")
                XCTAssertEqual(TaskDateGrouping.dueText(task, calendar: local), TaskDateGrouping.dueText(task, calendar: utcCalendar))
                XCTAssertEqual(TaskSaveRequest(task: task).dueAt, wire)
                task.addDueTime(calendar: local)
                XCTAssertFalse(task.hasDateOnlyDue)
                XCTAssertTrue(local.isDate(try XCTUnwrap(task.dueAt), inSameDayAs: start))
            }
        }
    }

    func testMidnightWithStartOrEndAndFractionalDeadlinesRemainTimed() throws {
        let midnight = date(month: 12, day: 14, hour: 0)
        for (start, end, due) in [(midnight.addingTimeInterval(-3600), nil as Date?, midnight),
                                 (nil as Date?, midnight.addingTimeInterval(3600), midnight),
                                 (nil, nil, midnight.addingTimeInterval(0.001))] {
            var task = makeTask(id: 1, dueAt: due)
            task.startAt = start
            task.endAt = end
            XCTAssertFalse(task.hasDateOnlyDue)
            XCTAssertEqual(task.displayDueDate(), due)
            XCTAssertFalse(TaskDateGrouping.isOverdue(task, now: due))
            XCTAssertTrue(TaskDateGrouping.isOverdue(task, now: due.addingTimeInterval(1)))
            task.addDueTime()
            XCTAssertEqual(task.dueAt, due)
        }
    }

    func testTodayMixedFloatingAndTimedDeadlinesInDetroit() throws {
        var local = utcCalendar
        local.timeZone = try XCTUnwrap(TimeZone(identifier: "America/Detroit"))
        let tasks = [makeTask(id: 1, dueAt: date(month: 12, day: 12, hour: 0)),
                     makeTask(id: 2, dueAt: date(month: 12, day: 13, hour: 0), priority: .high),
                     makeTask(id: 3, dueAt: date(month: 12, day: 14, hour: 0), priority: .high),
                     makeTask(id: 4, dueAt: date(month: 12, day: 13, hour: 15, minute: 15)),
                     makeTask(id: 5, dueAt: date(month: 12, day: 14, hour: 1, minute: 30))]
        let buckets = TodayTaskBuckets(tasks: tasks, now: date(month: 12, day: 13, hour: 23), calendar: local)
        XCTAssertEqual(buckets.dueToday.map(\.id), [2, 4, 5])
        XCTAssertEqual(buckets.attention.map(\.id), [1, 4])
        XCTAssertEqual(buckets.upcoming.map(\.id), [2, 3, 5])
        XCTAssertEqual(buckets.highPriority.map(\.id), [2, 3])
    }

    func testOverdueDetailUsesWholeDaysWithoutHours() {
        let due = date(day: 1, hour: 12)
        var task = makeTask(id: 1, dueAt: due)

        XCTAssertEqual(
            TaskDateGrouping.overdueDetailText(task, now: due.addingTimeInterval(60), calendar: utcCalendar),
            "Overdue by less than a day")
        XCTAssertEqual(
            TaskDateGrouping.overdueDetailText(task, now: due.addingTimeInterval(86_400), calendar: utcCalendar),
            "Overdue by 1 day")
        XCTAssertEqual(
            TaskDateGrouping.overdueDetailText(
                task, now: due.addingTimeInterval(50 * 86_400 + 10 * 3_600), calendar: utcCalendar),
            "Overdue by 50 days")
        XCTAssertNil(TaskDateGrouping.overdueDetailText(task, now: due))
        XCTAssertNil(TaskDateGrouping.overdueDetailText(task, now: due.addingTimeInterval(-60)))

        task.finishedAt = due
        XCTAssertNil(TaskDateGrouping.overdueDetailText(task, now: due.addingTimeInterval(60)))

        task.finishedAt = nil
        task.isArchived = true
        XCTAssertNil(TaskDateGrouping.overdueDetailText(task, now: due.addingTimeInterval(60)))

        task.isArchived = false
        task.dueAt = nil
        XCTAssertNil(TaskDateGrouping.overdueDetailText(task))
    }

    func testOverdueDetailHandlesDaylightSavingAndMidnight() {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "America/New_York")!
        let due = calendar.date(from: DateComponents(year: 2026, month: 3, day: 7, hour: 12))!
        let nextNoon = calendar.date(byAdding: .day, value: 1, to: due)!
        let task = makeTask(id: 1, dueAt: due)

        XCTAssertEqual(nextNoon.timeIntervalSince(due), 23 * 3_600)
        XCTAssertEqual(TaskDateGrouping.overdueDetailText(task, now: nextNoon, calendar: calendar), "Overdue by 1 day")

        let beforeMidnight = calendar.date(from: DateComponents(year: 2026, month: 6, day: 1, hour: 23, minute: 59))!
        let recent = makeTask(id: 2, dueAt: beforeMidnight)
        XCTAssertEqual(
            TaskDateGrouping.overdueDetailText(recent, now: beforeMidnight.addingTimeInterval(120), calendar: calendar),
            "Overdue by less than a day")
    }

    func testDueAccessibilityDoesNotDependOnRedColor() {
        let now = Date(timeIntervalSince1970: 1_800)
        var task = KanbanTask.blank(boardId: 1, columnName: "Open")
        task.dueAt = now.addingTimeInterval(-60)
        XCTAssertTrue(TaskDateGrouping.accessibleDueText(task, now: now).hasPrefix("Overdue,"))
        task.finishedAt = now
        XCTAssertTrue(TaskDateGrouping.accessibleDueText(task, now: now).hasPrefix("Due,"))
        task.finishedAt = nil
        task.dueAt = now.addingTimeInterval(60)
        XCTAssertTrue(TaskDateGrouping.accessibleDueText(task, now: now).hasPrefix("Due,"))
        task.dueAt = nil
        XCTAssertEqual(TaskDateGrouping.accessibleDueText(task, now: now), "No due date")
    }

    private var utcCalendar: Calendar {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(secondsFromGMT: 0)!
        return calendar
    }

    private func date(year: Int = 2026, month: Int = 6, day: Int, hour: Int, minute: Int = 0) -> Date {
        DateComponents(
            calendar: utcCalendar,
            timeZone: TimeZone(secondsFromGMT: 0),
            year: year,
            month: month,
            day: day,
            hour: hour,
            minute: minute
        ).date!
    }

    private func makeTask(
        id: Int,
        dueAt: Date?,
        priority: Priority = .none,
        isArchived: Bool = false,
        finishedAt: Date? = nil,
        workspaceId: Int? = nil
    ) -> KanbanTask {
        var task = KanbanTask.blank(boardId: 1, columnName: "Open")
        task.id = id
        task.title = "Task \(id)"
        task.dueAt = dueAt
        task.priority = priority.rawValue
        task.colorKey = priority.rawValue
        task.isArchived = isArchived
        task.finishedAt = finishedAt
        task.workspaceId = workspaceId
        return task
    }

    func testOverdueExcludesArchivedAndFinishedTasks() {
        let now = Date(timeIntervalSince1970: 1_800)
        var task = KanbanTask.blank(boardId: 1, columnName: "Open")
        task.dueAt = Date(timeIntervalSince1970: 1_000)

        XCTAssertTrue(TaskDateGrouping.isOverdue(task, now: now))

        task.isArchived = true
        XCTAssertFalse(TaskDateGrouping.isOverdue(task, now: now))

        task.isArchived = false
        task.finishedAt = now
        XCTAssertFalse(TaskDateGrouping.isOverdue(task, now: now))
    }

    @MainActor
    func testAppointmentsUseStartDueAndMinimumDuration() {
        let start = Date(timeIntervalSince1970: 1_000)
        let due = Date(timeIntervalSince1970: 900)
        var task = KanbanTask.blank(boardId: 1, columnName: "Open")
        task.id = 10
        task.title = "Plan"
        task.startAt = start
        task.dueAt = due
        task.endAt = due
        let board = Board(id: 1, name: "Mobile", notes: nil, description: nil, createdAt: nil, archivedAt: nil, tasks: nil)

        let appointments = SchedulerBuilder.appointments(tasks: [task], boards: [board], columnsByBoard: [1: []])

        XCTAssertEqual(appointments.count, 1)
        XCTAssertEqual(appointments[0].start, start)
        XCTAssertGreaterThan(appointments[0].end, appointments[0].start)
    }

    @MainActor
    func testSchedulerMonthGroupsUseSelectedCalendarMonth() {
        let julyFourth = makeTask(id: 4, dueAt: date(month: 7, day: 4, hour: 4))
        let julySixth = makeTask(id: 6, dueAt: date(month: 7, day: 6, hour: 9))
        let augustFirst = makeTask(id: 8, dueAt: date(month: 8, day: 1, hour: 9))
        let board = Board(id: 1, name: "Mobile", notes: nil, description: nil, createdAt: nil, archivedAt: nil, tasks: nil)
        let appointments = SchedulerBuilder.appointments(
            tasks: [augustFirst, julySixth, julyFourth],
            boards: [board],
            columnsByBoard: [1: []]
        )

        let groups = SchedulerAppointmentGrouping.monthGroups(
            appointments: appointments,
            selectedDate: date(month: 7, day: 6, hour: 12),
            calendar: utcCalendar
        )

        XCTAssertEqual(groups.map(\.date), [
            utcCalendar.startOfDay(for: date(month: 7, day: 4, hour: 0)),
            utcCalendar.startOfDay(for: date(month: 7, day: 6, hour: 0))
        ])
        XCTAssertEqual(groups.map { $0.appointments.map(\.id) }, [[4], [6]])
    }

    @MainActor
    func testSchedulerMonthGroupsSortAppointmentsByDateThenTime() {
        let later = makeTask(id: 2, dueAt: date(month: 7, day: 4, hour: 16))
        let earlier = makeTask(id: 1, dueAt: date(month: 7, day: 4, hour: 4))
        let tomorrow = makeTask(id: 3, dueAt: date(month: 7, day: 5, hour: 8))
        let board = Board(id: 1, name: "Mobile", notes: nil, description: nil, createdAt: nil, archivedAt: nil, tasks: nil)
        let appointments = SchedulerBuilder.appointments(
            tasks: [later, tomorrow, earlier],
            boards: [board],
            columnsByBoard: [1: []]
        )

        let groups = SchedulerAppointmentGrouping.monthGroups(
            appointments: appointments,
            selectedDate: date(month: 7, day: 6, hour: 12),
            calendar: utcCalendar
        )

        XCTAssertEqual(groups.map { $0.appointments.map(\.id) }, [[1, 2], [3]])
    }

    func testTodayBucketsIncludeFutureTodayInDueTodayAndUpcoming() {
        let now = date(day: 22, hour: 20)
        let task = makeTask(id: 1, dueAt: date(day: 22, hour: 22))

        let buckets = TodayTaskBuckets(tasks: [task], now: now, calendar: utcCalendar)

        XCTAssertEqual(buckets.dueToday.map(\.id), [1])
        XCTAssertEqual(buckets.upcoming.map(\.id), [1])
        XCTAssertTrue(buckets.attention.isEmpty)
    }

    func testTodayBucketsPutPastTodayInDueTodayAndAttentionOnly() {
        let now = date(day: 22, hour: 20)
        let task = makeTask(id: 2, dueAt: date(day: 22, hour: 18))

        let buckets = TodayTaskBuckets(tasks: [task], now: now, calendar: utcCalendar)

        XCTAssertEqual(buckets.dueToday.map(\.id), [2])
        XCTAssertEqual(buckets.attention.map(\.id), [2])
        XCTAssertTrue(buckets.upcoming.isEmpty)
    }

    func testTodayBucketsPutTomorrowOnlyInUpcoming() {
        let now = date(day: 22, hour: 20)
        let task = makeTask(id: 3, dueAt: date(day: 23, hour: 9))

        let buckets = TodayTaskBuckets(tasks: [task], now: now, calendar: utcCalendar)

        XCTAssertTrue(buckets.dueToday.isEmpty)
        XCTAssertTrue(buckets.attention.isEmpty)
        XCTAssertEqual(buckets.upcoming.map(\.id), [3])
    }

    func testTodayBucketsExcludeArchivedAndFinishedTasks() {
        let now = date(day: 22, hour: 20)
        let archived = makeTask(id: 4, dueAt: date(day: 22, hour: 22), priority: .high, isArchived: true)
        let finished = makeTask(id: 5, dueAt: date(day: 22, hour: 22), priority: .high, finishedAt: now)

        let buckets = TodayTaskBuckets(tasks: [archived, finished], now: now, calendar: utcCalendar)

        XCTAssertTrue(buckets.dueToday.isEmpty)
        XCTAssertTrue(buckets.attention.isEmpty)
        XCTAssertTrue(buckets.upcoming.isEmpty)
        XCTAssertTrue(buckets.highPriority.isEmpty)
    }

    func testTodayAgendaBucketsDedupeUnionAcrossBackendBuckets() {
        let now = date(day: 22, hour: 20)
        let task = makeTask(id: 42, dueAt: date(day: 22, hour: 22), priority: .high, workspaceId: 7)
        let agenda = TodayAgenda(
            dueToday: [task],
            overdue: [],
            upcoming: [task],
            highPriority: [task],
            listItemsDueToday: []
        )

        let buckets = TodayTaskBuckets(agenda: agenda, fallbackWorkspaceId: nil, now: now, calendar: utcCalendar)

        XCTAssertEqual(buckets.dueToday.map(\.id), [42])
        XCTAssertEqual(buckets.upcoming.map(\.id), [42])
        XCTAssertEqual(buckets.highPriority.map(\.id), [42])
    }

    func testSelectedWorkspaceContextSuppressesTransientWorkspaceMetadata() {
        XCTAssertNil(TaskWorkspaceContextPolicy.displayName(
            nil,
            showsWorkspaceContext: false
        ))
        XCTAssertNil(TaskWorkspaceContextPolicy.displayName(
            "My Workspace",
            showsWorkspaceContext: false
        ))
        XCTAssertEqual(
            TaskWorkspaceContextPolicy.contextualName(
                "Launch list",
                workspaceName: "My Workspace",
                showsWorkspaceContext: false
            ),
            "Launch list"
        )
    }

    func testAllWorkspacesContextShowsKnownWorkspaceMetadata() {
        XCTAssertEqual(TaskWorkspaceContextPolicy.displayName(
            " Client ",
            showsWorkspaceContext: true
        ), "Client")
        XCTAssertNil(TaskWorkspaceContextPolicy.displayName(
            "   ",
            showsWorkspaceContext: true
        ))
        XCTAssertEqual(
            TaskWorkspaceContextPolicy.contextualName(
                "Launch list",
                workspaceName: "Client",
                showsWorkspaceContext: true
            ),
            "Client - Launch list"
        )
    }
}
