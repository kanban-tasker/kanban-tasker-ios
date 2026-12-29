import XCTest

@testable import KanbanTasker

extension LivePagingAcceptanceTests {
  /// Read-only comparison of the server's day summary with its exact Day projection.
  func testLiveSchedulerDaySummaryConsistency() async throws {
    guard ProcessInfo.processInfo.environment["KT_LIVE_SCHEDULER_COUNTS"] == "1" else {
      throw XCTSkip("Development scheduler count inspection requires explicit opt-in")
    }
    let (_, _, api) = try await context()
    let spaces = try await api.getWorkspaceDiscoveryPage(query: "", archive: .active, page: BoardPageRequest())
    let workspace = try XCTUnwrap(spaces.items.first { $0.name == "My Workspace" })
    // Retained Development fixture; no source task changes or system timezone changes.
    let date = SchedulerFixture.date("2026-11-11T12:00:00Z")
    let monthViewport = SchedulerAgendaViewport(), dayViewport = SchedulerAgendaViewport()
    defer { monthViewport.close(); dayViewport.close() }
    var priorProjection: UUID?
    for zone in ["America/Detroit", "America/Los_Angeles", "Europe/Berlin"] {
      var calendar = Calendar(identifier: .gregorian)
      calendar.timeZone = try XCTUnwrap(TimeZone(identifier: zone))
      let month = try SchedulerPageQuery(scope: .current, workspaceID: workspace.id, selectedDate: date, mode: .month, calendar: calendar)
      await monthViewport.refresh(api: api, query: month, accountIdentity: "live-counts", revision: 0)
      await monthViewport.fillGrid(api: api, query: month, accountIdentity: "live-counts", revision: 0)
      XCTAssertNil(monthViewport.errorMessage)
      let window = try XCTUnwrap(monthViewport.window)
      XCTAssertFalse(window.hasMore, "This small fixture must be fully loaded for the intersection comparison")
      let projection = try XCTUnwrap(monthViewport.projectionID)
      XCTAssertNotEqual(priorProjection, projection, "Timezone changes must create a fresh projection")
      priorProjection = projection
      if zone == "America/Detroit" {
        let row = try XCTUnwrap(window.items.first { $0.taskId == 1217 && $0.kind == "WorkBlock" })
        XCTAssertEqual(row.startsAt, SchedulerFixture.date("2026-11-12T05:00:00Z"))
        XCTAssertEqual(row.endsAt, SchedulerFixture.date("2026-11-13T05:00:00Z"))
        let task = try await api.getScheduleTask(row.taskId, workspaceID: workspace.id)
        XCTAssertEqual(row.startsAt, task.startAt); XCTAssertEqual(row.endsAt, task.endAt)
        print("LIVE_SCHEDULER_COUNTS task=1217 exact metadata/occurrence boundaries matched")
      }
      for offset in 0...2 {
        let selected = try XCTUnwrap(calendar.date(byAdding: .day, value: offset, to: date))
        let key = CalendarPageQuery.dayKey(selected, timeZone: calendar.timeZone)
        let day = try SchedulerPageQuery(scope: .current, workspaceID: workspace.id, selectedDate: selected, mode: .day, calendar: calendar)
        await dayViewport.refresh(api: api, query: day, accountIdentity: "live-counts", revision: 0)
        XCTAssertNil(dayViewport.errorMessage)
        let summary = try XCTUnwrap(monthViewport.days?.days.first { $0.date == key }).totalCount
        let exact = try XCTUnwrap(dayViewport.window).totalCount
        let intersections = window.items.filter { $0.startsAt < day.to && $0.endsAt > day.from }
        print("LIVE_SCHEDULER_COUNTS day=\(key) zone=\(zone) summary=\(summary) exactDay=\(exact) monthIntersections=\(intersections.count)")
        XCTAssertEqual(summary, exact, "Server month day-summary and exact Day projection must agree")
        XCTAssertEqual(summary, intersections.count)
        if zone == "America/Detroit" {
          XCTAssertEqual(intersections.contains { $0.taskId == 1217 }, offset == 1, "Exclusive all-day ends must not spill into adjacent days")
        }
      }
    }
  }

  /// Exercises the same task mutation API used by Today/Boards and Scheduler's projection owner.
  /// Only a newly-created, uniquely marked disposable task is modified or deleted.
  func testLiveSchedulerTaskLifecycle() async throws {
    guard ProcessInfo.processInfo.environment["KT_LIVE_SCHEDULER_LIFECYCLE"] == "1" else {
      throw XCTSkip("Disposable Development scheduler lifecycle writes require explicit opt-in")
    }
    let (_, _, api) = try await context()
    let spaces = try await api.getWorkspaceDiscoveryPage(query: "", archive: .active, page: BoardPageRequest())
    let workspace = try XCTUnwrap(spaces.items.first { $0.name == "My Workspace" })
    let boards = try await api.getBoardDiscoveryPage(workspaceID: workspace.id, query: "", archive: .active, page: BoardPageRequest())
    let board = try XCTUnwrap(boards.items.first)
    let columns = try await api.getConfiguredColumnPage(boardId: board.id, page: BoardPageRequest(), workspaceId: workspace.id)
    let column = try XCTUnwrap(columns.items.first { !$0.isCompleted && $0.isArchive != true })
    let calendar = Calendar.current, today = Calendar.current.startOfDay(for: Date())
    let tomorrow = try XCTUnwrap(calendar.date(byAdding: .day, value: 1, to: today))
    let query = try SchedulerPageQuery(scope: .current, workspaceID: workspace.id, selectedDate: today, mode: .day)
    let viewport = SchedulerAgendaViewport()
    await viewport.refresh(api: api, query: query, accountIdentity: "live-lifecycle", revision: 0)
    XCTAssertNil(viewport.errorMessage)
    let baseline = try XCTUnwrap(viewport.window).totalCount
    var draft = KanbanTask.blank(boardId: board.id, columnName: column.columnName)
    draft.title = "Scheduler lifecycle QA \(UUID().uuidString.prefix(8))"
    draft.description = "Disposable Development scheduler lifecycle fixture; no customer content."
    draft.dueAt = calendar.date(bySettingHour: 16, minute: 0, second: 0, of: today)
    let created: KanbanTask
    do { created = try await api.saveTask(draft, workspaceId: workspace.id) }
    catch {
      print("LIVE_SCHEDULER_LIFECYCLE create status=\((error as? APIError)?.statusCode ?? 0) code=\((error as? APIError)?.problemCode ?? "none")")
      throw error
    }
    do {
      await viewport.refresh(api: api, query: query, accountIdentity: "live-lifecycle", revision: 1)
      await viewport.fillGrid(api: api, query: query, accountIdentity: "live-lifecycle", revision: 1)
      XCTAssertNil(viewport.errorMessage)
      XCTAssertTrue(viewport.window!.items.contains { $0.taskId == created.id })
      XCTAssertEqual(viewport.window?.totalCount, baseline + 1)
      let point = try await api.getScheduleTask(created.id, workspaceID: workspace.id)
      XCTAssertEqual(point.title, draft.title)
      var edited = point
      edited.title += " edited"
      edited.dueAt = calendar.date(bySettingHour: 16, minute: 0, second: 0, of: tomorrow)
      _ = try await api.saveTask(edited, workspaceId: workspace.id)
      await viewport.refresh(api: api, query: query, accountIdentity: "live-lifecycle", revision: 2)
      XCTAssertFalse(viewport.window!.items.contains { $0.taskId == created.id })
      XCTAssertEqual(viewport.window?.totalCount, baseline)
      let next = try SchedulerPageQuery(scope: .current, workspaceID: workspace.id, selectedDate: tomorrow, mode: .day)
      await viewport.refresh(api: api, query: next, accountIdentity: "live-lifecycle", revision: 2)
      await viewport.fillGrid(api: api, query: next, accountIdentity: "live-lifecycle", revision: 2)
      XCTAssertTrue(viewport.window!.items.contains { $0.taskId == created.id && $0.title == edited.title })
      let nextCount = viewport.window!.totalCount
      try await api.deleteTask(created.id, workspaceId: workspace.id)
      await viewport.refresh(api: api, query: next, accountIdentity: "live-lifecycle", revision: 3)
      XCTAssertFalse(viewport.window!.items.contains { $0.taskId == created.id })
      XCTAssertEqual(viewport.window?.totalCount, nextCount - 1)
      viewport.close()
      await viewport.refresh(api: api, query: next, accountIdentity: "live-lifecycle", revision: 3)
      XCTAssertFalse(viewport.window!.items.contains { $0.taskId == created.id }, "Deletion survives reopening")
      print("LIVE_SCHEDULER_LIFECYCLE create/exact-open/edit-date/delete/reopen passed; disposable task=\(created.id) removed")
    } catch {
      try? await api.deleteTask(created.id, workspaceId: workspace.id)
      throw error
    }
    viewport.close()
  }

  /// Retains a small, clearly named fixture for native inspection. Never runs in CI or Production.
  func testLiveSchedulerGridFixtureAndProjection() async throws {
    guard ProcessInfo.processInfo.environment["KT_LIVE_SCHEDULER_GRID"] == "1" else {
      throw XCTSkip("Disposable Development scheduler writes require explicit opt-in")
    }
    let (_, _, api) = try await context()
    let spaces = try await api.getWorkspaceDiscoveryPage(
      query: "", archive: .active, page: BoardPageRequest())
    let workspace = try XCTUnwrap(spaces.items.first { $0.name == "My Workspace" })
    let calendar = Calendar.current
    let today = calendar.startOfDay(for: Date())
    let dayKey = CalendarPageQuery.dayKey(today, timeZone: calendar.timeZone)
    let name = "Scheduler grid QA \(dayKey)"
    let marker = "Disposable Development scheduler fixture; no customer content."
    let existing = try await api.getBoardDiscoveryPage(
      workspaceID: workspace.id, query: "",
      archive: .active, page: BoardPageRequest())
    let boardID: Int
    if let board = existing.items.first {
      boardID = board.id
    } else {
      let board = try await api.saveBoard(
        Board(id: 0, name: name, notes: marker, description: nil), workspaceId: workspace.id)
      boardID = board.id
    }
    let columns = try await api.getConfiguredColumnPage(
      boardId: boardID, page: BoardPageRequest(), workspaceId: workspace.id)
    let column = try XCTUnwrap(columns.items.first { !$0.isCompleted && $0.isArchive != true })
    let effective = try await api.getBoardColumnPage(
      boardId: boardID, query: nil, page: BoardPageRequest(), workspaceId: workspace.id)
    let effectiveColumn = try XCTUnwrap(
      effective.items.first { $0.name == column.columnName })
    let prefix = "Grid QA \(dayKey) · "
    let prior = try await api.getBoardTaskPage(
      boardId: boardID, effectiveColumnId: effectiveColumn.id,
      query: prefix, page: BoardPageRequest(), workspaceId: workspace.id)
    func time(_ hour: Int, _ minute: Int = 0) -> Date {
      calendar.date(bySettingHour: hour, minute: minute, second: 0, of: today)!
    }
    var fixtures: [(String, Date?, Date?, Date?, Priority)] = [
      ("Design review", time(9), time(10, 30), nil, .high),
      ("Plan next release", time(10), time(11), nil, .low),
      ("Team check-in", time(9, 30), time(10), nil, .medium),
      ("Send project update", nil, nil, time(12), .none),
      (
        "Release preparation", today, calendar.date(byAdding: .day, value: 1, to: today), nil, .none
      ),
      (
        "Tomorrow follow-up", calendar.date(byAdding: .day, value: 1, to: time(14)),
        calendar.date(byAdding: .day, value: 1, to: time(15)), nil, .none
      ),
    ]
    // Exercise the collapsed all-day rail, its overflow sheet, uneven day counts,
    // and multi-day boundaries without modifying any existing task.
    for index in 1...5 {
      fixtures.append(("All-day checklist \(index) — prepare the release and review handoff notes",
                       today, calendar.date(byAdding: .day, value: 1, to: today), nil, .none))
    }
    fixtures.append(("Multi-day release coordination", today,
                     calendar.date(byAdding: .day, value: 2, to: today), nil, .none))
    fixtures.append(("Tomorrow all-day planning", calendar.date(byAdding: .day, value: 1, to: today),
                     calendar.date(byAdding: .day, value: 2, to: today), nil, .none))
    fixtures.append(("Overnight handoff — verify the next morning with the delivery team",
                     time(23), calendar.date(byAdding: .day, value: 1, to: time(1)), nil, .none))
    for (title, start, end, due, priority) in fixtures {
      if prior.items.contains(where: { $0.title == prefix + title && $0.description == marker }) {
        continue
      }
      var task = KanbanTask.blank(boardId: boardID, columnName: column.columnName)
      task.title = prefix + title
      task.description = marker
      task.startAt = start
      task.endAt = end
      task.dueAt = due
      task.priority = priority.rawValue
      let saved = try await api.saveTask(task, workspaceId: workspace.id)
      XCTAssertEqual(saved.startAt, start)
      XCTAssertEqual(saved.endAt, end)
      XCTAssertEqual(saved.dueAt, due)
    }
    for mode in SchedulerMode.allCases {
      let query = try SchedulerPageQuery(
        scope: .current, workspaceID: workspace.id, selectedDate: today, mode: mode)
      let viewport = SchedulerAgendaViewport()
      await viewport.refresh(api: api, query: query, accountIdentity: "live-grid", revision: 1)
      await viewport.fillGrid(api: api, query: query, accountIdentity: "live-grid", revision: 1)
      XCTAssertNil(viewport.errorMessage)
      let rows = try XCTUnwrap(viewport.window).items.filter {
        $0.boardId == boardID && $0.title.hasPrefix(prefix)
      }
      XCTAssertFalse(rows.isEmpty, "Fixture must be in the selected projection")
      let entries = rows.map(SchedulerGridEntry.init)
      let placements = SchedulerGridLayout.placements(
        entries: entries, day: today, calendar: calendar)
      XCTAssertTrue(entries.contains { $0.title.hasSuffix("Send project update") && $0.isDeadline })
      XCTAssertTrue(placements.contains { $0.laneCount >= 2 })
      let interval = try XCTUnwrap(calendar.dateInterval(of: .day, for: today))
      XCTAssertGreaterThanOrEqual(entries.filter { $0.isAllDay && $0.intersects(interval) }.count, 7)
      let occurrence = try XCTUnwrap(rows.first { $0.title.hasSuffix("Design review") })
      let task = try await api.getTaskMetadata(taskId: occurrence.taskId, workspaceId: workspace.id)
      XCTAssertEqual(task.title, occurrence.title)
      print(
        "LIVE_SCHEDULER_GRID \(mode.rawValue) board=\(boardID) entries=\(rows.count) overlap/deadline/exact-task passed"
      )
      viewport.close()
    }
    print(
      "LIVE_SCHEDULER_GRID \(prefix) fixture retained on board \(boardID) for simulator inspection; no existing tasks changed"
    )
  }
}
