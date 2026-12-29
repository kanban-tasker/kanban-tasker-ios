import Foundation

nonisolated enum AgendaTaskSection: String, Sendable {
    case todayDue = "today-due"
    case todayOverdue = "today-overdue"
    case myPlate = "my-plate"
}

/// Owns one server-ordered read query, never a complete editable task graph.
nonisolated struct AgendaPageQuery: Sendable {
    var scope: AgendaScope
    var workspaceID: Int?
    var date: Date? = nil
    var from: Date? = nil
    var to: Date? = nil
    var query = ""
    var priority = ""
    var includeArchived = false
    var boardID: Int? = nil
    var columnName = ""

    func parameters() throws -> [URLQueryItem] {
        guard scope != .current || (workspaceID ?? 0) > 0,
              boardID.map({ $0 > 0 }) ?? true,
              query.count <= 500, priority.count <= 100, columnName.count <= 200 else {
            throw APIError.requestFailed(400, "This agenda selection is unavailable.")
        }
        var result = [URLQueryItem(name: "scope", value: scope.rawValue),
                      URLQueryItem(name: "includeArchived", value: String(includeArchived))]
        if scope == .current, let workspaceID {
            result.append(URLQueryItem(name: "workspaceId", value: String(workspaceID)))
        }
        if let boardID { result.append(URLQueryItem(name: "boardId", value: String(boardID))) }
        for (name, value) in [("query", query), ("priority", priority), ("columnName", columnName)] {
            let normalized = value.trimmingCharacters(in: .whitespacesAndNewlines)
            if !normalized.isEmpty { result.append(URLQueryItem(name: name, value: normalized)) }
        }
        let formatter = ISO8601DateFormatter()
        if let date {
            formatter.timeZone = .current
            result.append(URLQueryItem(name: "date", value: formatter.string(from: date)))
        }
        formatter.timeZone = TimeZone(secondsFromGMT: 0)
        if let from { result.append(URLQueryItem(name: "from", value: formatter.string(from: from))) }
        if let to { result.append(URLQueryItem(name: "to", value: formatter.string(from: to))) }
        return result
    }
}

protocol AgendaPagingAPIProviding: HomePagingAPIProviding {
    func getBoundedTodaySummary(_ query: AgendaPageQuery) async throws -> TodayAgendaSummary
    func getAgendaTaskPage(section: AgendaTaskSection, query: AgendaPageQuery,
                           page: BoardPageRequest) async throws -> CollectionPageResponse<KanbanTask>
    func getAgendaBoardChoicePage(query: AgendaPageQuery,
                                 page: BoardPageRequest) async throws -> CollectionPageResponse<AgendaBoardChoice>
}

extension AgendaPagingAPIProviding {
    func getBoundedTodaySummary(_ query: AgendaPageQuery) async throws -> TodayAgendaSummary {
        throw APIError.requestFailed(501, "Bounded Today is not supported by this API client.")
    }

    func getAgendaTaskPage(section: AgendaTaskSection, query: AgendaPageQuery,
                           page: BoardPageRequest) async throws -> CollectionPageResponse<KanbanTask> {
        throw APIError.requestFailed(501, "Reversible agenda tasks are not supported by this API client.")
    }

    func getAgendaBoardChoicePage(query: AgendaPageQuery,
                                 page: BoardPageRequest) async throws -> CollectionPageResponse<AgendaBoardChoice> {
        throw APIError.requestFailed(501, "Bounded agenda board choices are not supported by this API client.")
    }
}

nonisolated struct AgendaPagingCapabilities: Decodable, Sendable {
    let version: Int
    let defaultPageSize: Int
    let maxPageSize: Int
    let collections: [String]

    func validate() throws {
        guard version == 1, defaultPageSize == 50, maxPageSize == 100,
              collections.allSatisfy({ !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }) else {
            throw APIError.requestFailed(501, "Reversible agenda is not available on this server yet.")
        }
    }

    func require(_ names: [String]) throws {
        try validate()
        guard version == 1, names.allSatisfy(collections.contains) else {
            throw APIError.requestFailed(501, "Reversible agenda is not available on this server yet.")
        }
    }
}
