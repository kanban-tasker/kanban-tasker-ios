import Foundation

extension KanbanAPIClient {
    func getBoundedTodaySummary(_ query: AgendaPageQuery) async throws -> TodayAgendaSummary {
        guard query.date != nil, query.boardID == nil, query.query.isEmpty,
              query.priority.isEmpty, query.columnName.isEmpty, !query.includeArchived else {
            throw APIError.requestFailed(400, "A stable unfiltered Today scope is required.")
        }
        let parameters = try query.parameters()
        let result: TodayAgendaSummary = try await readOwnedResponse("api/v1/agenda/today/summary", query: parameters,
            requiredCapabilities: ["agenda-summary", "agenda-tasks", "agenda-task-anchors", "agenda-task-before-anchors", "agenda-due-priority-order"])
        guard !result.collectionVersion.isEmpty, result.dueTodayCount >= 0, result.overdueCount >= 0,
              result.upcoming.count <= 8, result.highPriority.count <= 8, result.listItemsDueToday.count <= 8,
              validAgendaTasks(result.upcoming, query: query), validAgendaTasks(result.highPriority, query: query) else {
            throw APIError.requestFailed(502, "The Today summary is unavailable.")
        }
        return result
    }

    func getAgendaTaskPage(section: AgendaTaskSection, query: AgendaPageQuery,
                           page: BoardPageRequest) async throws -> CollectionPageResponse<KanbanTask> {
        guard page.pageSize <= 50, section == .myPlate || query.date != nil else {
            throw APIError.requestFailed(400, "A bounded agenda position and stable date are required.")
        }
        var parameters = try query.parameters() + page.query(anchorName: "anchorTaskId", beforeName: "beforeTaskId")
        parameters.append(URLQueryItem(name: "order", value: "duePriority"))
        let result: CollectionPageResponse<KanbanTask> = try await readOwnedResponse("api/v1/agenda/\(section.rawValue)/tasks", query: parameters,
            requiredCapabilities: page.cursor == nil ? ["agenda-tasks", "agenda-task-anchors", "agenda-task-before-anchors", "agenda-due-priority-order"] : [])
        guard !result.collectionVersion.isEmpty, result.items.count <= page.pageSize,
              validAgendaTasks(result.items, query: query), validCursor(result.nextCursor, previous: page.cursor),
              !result.items.isEmpty || result.nextCursor == nil,
              page.cursor != nil || result.totalCount.map({ $0 >= result.items.count }) == true,
              (page.anchorID == nil && page.beforeID == nil) || result.isAnchoredWindow == true,
              page.cursor != nil || page.anchorID == nil || result.items.first?.id == page.anchorID,
              page.beforeID == nil || !result.items.contains(where: { $0.id == page.beforeID }) else {
            throw APIError.requestFailed(502, "The agenda task window is unavailable.")
        }
        return result
    }

    func getAgendaBoardChoicePage(query: AgendaPageQuery,
                                 page: BoardPageRequest) async throws -> CollectionPageResponse<AgendaBoardChoice> {
        guard page.pageSize <= 50, page.anchorID == nil, page.beforeID == nil else {
            throw APIError.requestFailed(400, "This bounded board selection is unavailable.")
        }
        // Board discovery is independent of task/priority/archive filters.
        let choices = AgendaPageQuery(scope: query.scope, workspaceID: query.workspaceID, query: query.query)
        let parameters = try choices.parameters() + page.query(anchorName: "anchorBoardId", beforeName: "beforeBoardId")
        let result: CollectionPageResponse<AgendaBoardChoice> = try await readOwnedResponse("api/v1/agenda/boards", query: parameters,
            requiredCapabilities: page.cursor == nil ? ["agenda-boards"] : [])
        guard !result.collectionVersion.isEmpty, result.items.count <= page.pageSize,
              result.items.allSatisfy({ $0.id > 0 && $0.workspaceId > 0 && (query.scope != .current || $0.workspaceId == query.workspaceID) }),
              Set(result.items.map(\.id)).count == result.items.count,
              validCursor(result.nextCursor, previous: page.cursor), !result.items.isEmpty || result.nextCursor == nil,
              page.cursor != nil || result.totalCount.map({ $0 >= result.items.count }) == true else {
            throw APIError.requestFailed(502, "The agenda board choices are unavailable.")
        }
        return result
    }

    private func validAgendaTasks(_ tasks: [KanbanTask], query: AgendaPageQuery) -> Bool {
        Set(tasks.map(\.id)).count == tasks.count && tasks.allSatisfy {
            $0.id > 0 && $0.boardId > 0 && ($0.workspaceId ?? 0) > 0
                && (query.scope != .current || $0.workspaceId == query.workspaceID)
                && (query.boardID == nil || $0.boardId == query.boardID)
        }
    }

    private func validCursor(_ cursor: String?, previous: String?) -> Bool {
        cursor.map({ !$0.isEmpty && $0 != previous }) ?? true
    }
}
