import Foundation

extension KanbanAPIClient {
    func getWidgetAgendaPage(_ query: WidgetAgendaQuery) async throws -> CollectionPageResponse<KanbanTask> {
        guard query.scope != .current || (query.workspaceID ?? 0) > 0,
              TimeZone(identifier: query.timeZoneID) != nil else {
            throw APIError.requestFailed(400, "A stable agenda scope and time zone are required.")
        }
        var parameters = [URLQueryItem(name: "profile", value: "scheduledWidget"),
                          URLQueryItem(name: "scope", value: query.scope.rawValue),
                          URLQueryItem(name: "asOf", value: ISO8601DateFormatter().string(from: query.asOf)),
                          URLQueryItem(name: "timeZoneId", value: query.timeZoneID),
                          URLQueryItem(name: "pageSize", value: "20")]
        if query.scope == .current, let workspaceID = query.workspaceID {
            parameters.append(URLQueryItem(name: "workspaceId", value: String(workspaceID)))
        }
        let result: CollectionPageResponse<KanbanTask> = try await readOwnedResponse(
            "api/v1/agenda/my-plate/tasks", query: parameters,
            requiredCapabilities: ["agenda-tasks", "agenda-scheduled-widget"])
        guard !result.collectionVersion.isEmpty, let total = result.totalCount,
              total >= 0, result.items.count == min(total, 20),
              (result.nextCursor != nil) == (total > 20),
              Set(result.items.map(\.id)).count == result.items.count,
              result.items.allSatisfy({
                  $0.id > 0 && $0.boardId > 0 && ($0.workspaceId ?? 0) > 0
                      && (query.scope != .current || $0.workspaceId == query.workspaceID)
                      && $0.isArchived == false && $0.finishedAt == nil && ($0.startAt != nil || $0.dueAt != nil)
                      && $0.boardName != nil && $0.workspaceName != nil
                      && ($0.checklistCount ?? -1) >= 0 && ($0.completedChecklistCount ?? -1) >= 0
                      && ($0.completedChecklistCount ?? -1) <= ($0.checklistCount ?? -2)
                      && ($0.steps == nil || $0.steps?.isEmpty == true)
              }), result.nextCursor.map({ !$0.isEmpty }) ?? true,
              !result.items.isEmpty || result.nextCursor == nil else {
            throw APIError.requestFailed(502, "The scheduled agenda could not be reconciled.")
        }
        let scalars = result.items.map { task in
            var scalar = task
            scalar.steps = nil
            return scalar
        }
        return CollectionPageResponse(items: scalars, nextCursor: result.nextCursor,
            collectionVersion: result.collectionVersion, totalCount: result.totalCount,
            isAnchoredWindow: result.isAnchoredWindow)
    }

    func getWorkspaceTaskCount(workspaceID: Int) async throws -> Int {
        guard workspaceID > 0 else { throw APIError.requestFailed(400, "Select a workspace first.") }
        let page: CollectionPageResponse<TaskCollectionItem> = try await readOwnedResponse(
            "api/v1/workspaces/\(workspaceID)/tasks",
            query: [URLQueryItem(name: "pageSize", value: "1")], requiredCapabilities: ["tasks"])
        guard !page.collectionVersion.isEmpty, let total = page.totalCount, total >= 0,
              page.items.count == min(total, 1), (page.nextCursor != nil) == (total > 1),
              page.items.allSatisfy({ $0.id > 0 && $0.boardId > 0 }),
              page.nextCursor.map({ !$0.isEmpty }) ?? true,
              !page.items.isEmpty || page.nextCursor == nil else {
            throw APIError.requestFailed(502, "Task count could not be reconciled.")
        }
        return total
    }
}
