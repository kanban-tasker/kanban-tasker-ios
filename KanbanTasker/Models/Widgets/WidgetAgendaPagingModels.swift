import Foundation

nonisolated struct WidgetAgendaQuery: Sendable {
    let scope: AgendaScope
    let workspaceID: Int?
    let asOf: Date
    let timeZoneID: String
}

protocol WidgetAgendaAPIProviding: Sendable {
    func getWidgetAgendaPage(_ query: WidgetAgendaQuery) async throws -> CollectionPageResponse<KanbanTask>
    func getWorkspaceTaskCount(workspaceID: Int) async throws -> Int
}

extension WidgetAgendaAPIProviding {
    func getWidgetAgendaPage(_ query: WidgetAgendaQuery) async throws -> CollectionPageResponse<KanbanTask> {
        throw APIError.requestFailed(501, "The scheduled agenda is unavailable. Update Kanban and refresh.")
    }

    func getWorkspaceTaskCount(workspaceID: Int) async throws -> Int {
        throw APIError.requestFailed(501, "An authoritative task count is unavailable.")
    }
}
