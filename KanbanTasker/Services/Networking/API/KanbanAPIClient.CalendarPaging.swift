import Foundation

extension KanbanAPIClient {
    func getCalendarDaysSummary(_ query: CalendarPageQuery) async throws -> CalendarDaysSummary {
        let parameters = try query.parameters()
        let result: CalendarDaysSummary = try await readOwnedResponse("api/v1/agenda/calendar/days", query: parameters,
                                                                     requiredCapabilities: calendarPagingCapabilities)
        guard CalendarPageQuery.isValidVersion(result.collectionVersion), result.days.count <= 366,
              Set(result.days.map(\.date)).count == result.days.count,
              result.days.allSatisfy({ CalendarPageQuery.isDayKey($0.date) && $0.totalCount > 0 && $0.date >= query.fromDate && $0.date < query.toDate }),
              query.collectionVersion.map({ $0 == result.collectionVersion }) ?? true else {
            throw APIError.requestFailed(502, "The calendar day counts are unavailable.")
        }
        return result
    }

    func getCalendarDayTaskPage(_ query: CalendarPageQuery, date: String,
                                page: BoardPageRequest) async throws -> CollectionPageResponse<KanbanTask> {
        let parameters = try query.parameters() + page.query(anchorName: "anchorTaskId", beforeName: "beforeTaskId")
        guard page.pageSize <= 50, CalendarPageQuery.isDayKey(date), date >= query.fromDate, date < query.toDate else {
            throw APIError.requestFailed(400, "This bounded calendar day is unavailable.")
        }
        let result: CollectionPageResponse<KanbanTask> = try await readOwnedResponse("api/v1/agenda/calendar/days/\(date)/tasks", query: parameters,
            requiredCapabilities: page.cursor == nil ? calendarPagingCapabilities : [])
        let zone = TimeZone(identifier: query.timeZoneID)!
        guard CalendarPageQuery.isValidVersion(result.collectionVersion), result.items.count <= page.pageSize,
              Set(result.items.map(\.id)).count == result.items.count,
              result.items.allSatisfy({ task in
                  task.id > 0 && task.boardId > 0 && (task.workspaceId ?? 0) > 0 && task.isActive
                      && (query.scope != .current || task.workspaceId == query.workspaceID)
                      && task.dueAt.map({ CalendarPageQuery.dayKey($0, timeZone: task.hasDateOnlyDue ? .gmt : zone) == date }) == true
              }), result.nextCursor.map({ !$0.isEmpty && $0 != page.cursor }) ?? true,
              !result.items.isEmpty || result.nextCursor == nil,
              page.cursor != nil || result.totalCount.map({ $0 >= result.items.count }) == true,
              (page.anchorID == nil && page.beforeID == nil) || result.isAnchoredWindow == true,
              page.cursor != nil || page.anchorID == nil || result.items.first?.id == page.anchorID,
              page.beforeID == nil || !result.items.contains(where: { $0.id == page.beforeID }) else {
            throw APIError.requestFailed(502, "The calendar task window is unavailable.")
        }
        return result
    }

    private var calendarPagingCapabilities: [String] {
        ["calendar-days", "calendar-day-anchors", "calendar-day-before-anchors",
         "calendar-day-raw-due-priority"]
    }
}
