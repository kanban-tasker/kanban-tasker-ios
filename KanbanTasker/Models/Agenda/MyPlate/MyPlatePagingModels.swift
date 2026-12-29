import Foundation

nonisolated enum MyPlateGrouping: String, CaseIterable, Identifiable, Sendable {
    case due = "Due", board = "Board", priority = "Priority", column = "Column"
    var id: String { rawValue }
}

nonisolated struct MyPlatePageQuery: Sendable {
    var scope: AgendaScope
    var workspaceID: Int?
    var asOf: Date
    var timeZoneID: String
    var query = ""
    var boardID: Int? = nil
    var priority = ""
    var includeArchived = false
    var grouping: MyPlateGrouping = .due
    var collectionVersion: String? = nil

    var selectionIdentity: String {
        "\(scope.rawValue):\(scope == .current ? workspaceID ?? 0 : 0):\(timeZoneID):\(query):\(boardID ?? 0):\(priority):\(includeArchived):\(grouping.rawValue)"
    }

    func parameters(requiresVersion: Bool = false, boardChoices: Bool = false) throws -> [URLQueryItem] {
        guard query.count <= 500, boardID.map({ $0 > 0 }) ?? true,
              priority.isEmpty || Priority.allCases.contains(where: { $0.rawValue == priority }) else {
            throw APIError.requestFailed(400, "This My Plate selection is unavailable.")
        }
        var items = try HomePageQuery(scope: scope, workspaceID: workspaceID, asOf: asOf,
            timeZoneID: timeZoneID, collectionVersion: collectionVersion)
            .parameters(requiresVersion: requiresVersion, includesTodayMode: false)
        if boardChoices { items.removeAll { $0.name == "asOf" || $0.name == "timeZoneId" } }
        items.append(URLQueryItem(name: "policy", value: "Personal"))
        items.append(URLQueryItem(name: "boardLabelStyle", value: scope == .all ? "WorkspaceQualified" : "BoardName"))
        if !boardChoices {
            items.append(URLQueryItem(name: "grouping", value: grouping.rawValue.lowercased()))
            items.append(URLQueryItem(name: "includeArchived", value: String(includeArchived)))
            if let boardID { items.append(URLQueryItem(name: "boardId", value: String(boardID))) }
            if !priority.isEmpty { items.append(URLQueryItem(name: "priority", value: priority)) }
        }
        let search = query.trimmingCharacters(in: .whitespacesAndNewlines)
        if !search.isEmpty { items.append(URLQueryItem(name: "query", value: search)) }
        return items
    }
}

nonisolated struct MyPlateMembershipCounts: Decodable, Sendable, Equatable {
    let membershipCount: Int
    let representedTaskCount: Int
    let unrepresentedTaskCount: Int
}

nonisolated struct MyPlateSummary: Decodable, Sendable, Equatable {
    let totalCount: Int
    let matchingCount: Int
    let openCount: Int
    let overdueCount: Int
    let highCount: Int
    let collectionVersion: String
    let personalCounts: MyPlateMembershipCounts

    var isValid: Bool {
        let c = personalCounts
        let sum = c.representedTaskCount.addingReportingOverflow(c.unrepresentedTaskCount)
        return !collectionVersion.isEmpty && !sum.overflow && sum.partialValue == matchingCount
            && [totalCount, matchingCount, openCount, overdueCount, highCount, c.membershipCount,
                c.representedTaskCount, c.unrepresentedTaskCount].allSatisfy { $0 >= 0 }
            && matchingCount <= totalCount && openCount <= totalCount && overdueCount <= openCount
            && highCount <= totalCount && c.membershipCount >= c.representedTaskCount
    }
}

nonisolated struct MyPlateGroup: Decodable, Identifiable, Sendable {
    let key: String
    let title: String
    let totalCount: Int
    let workspaceId: Int?
    let boardId: Int?
    var id: String { key }
}

/// Presentation survives a representative-key change; reads always use header.key.
nonisolated struct MyPlateDisplayGroup: Identifiable, Sendable {
    let header: MyPlateGroup
    let id: String
    var key: String { header.key }
    var title: String { header.title }
    var totalCount: Int { header.totalCount }
}

nonisolated enum MyPlateTaskContinuation: Equatable {
    case none, previous, next

    static func direction(rowCount: Int, firstVisibleIndex: Int?, lastVisibleIndex: Int?,
                          hasEarlier: Bool, hasMore: Bool) -> MyPlateTaskContinuation {
        guard let firstVisibleIndex, let lastVisibleIndex,
              firstVisibleIndex >= 0, lastVisibleIndex < rowCount, firstVisibleIndex <= lastVisibleIndex else { return .none }
        if hasEarlier && firstVisibleIndex < 10 { return .previous }
        if hasMore && lastVisibleIndex >= rowCount - 15 { return .next }
        return .none
    }
}

nonisolated enum MyPlateHeaderRunway {
    // Layout space, not retained data: a full viewport lets natural scrolling
    // move a protected edge out even when all ten sparse sections fit onscreen.
    static func height(viewportHeight: CGFloat) -> CGFloat {
        viewportHeight.isFinite && viewportHeight > 0 ? max(44, viewportHeight) : 44
    }
}

nonisolated struct MyPlateGroupRequest: Sendable {
    var pageSize = 5
    var cursor: String? = nil
    var anchorKey: String? = nil
    var beforeKey: String? = nil

    func parameters() throws -> [URLQueryItem] {
        guard (1...50).contains(pageSize), anchorKey == nil || beforeKey == nil,
              [cursor, anchorKey, beforeKey].allSatisfy({ $0.map { !$0.isEmpty && $0.count <= 4096 } ?? true }) else {
            throw APIError.requestFailed(400, "This My Plate position is unavailable.")
        }
        var items = [URLQueryItem(name: "pageSize", value: String(pageSize))]
        for (name, value) in [("cursor", cursor), ("anchorGroupKey", anchorKey), ("beforeGroupKey", beforeKey)] {
            if let value { items.append(URLQueryItem(name: name, value: value)) }
        }
        return items
    }
}

nonisolated struct MyPlateBoardChoice: Decodable, Identifiable, Sendable {
    let id: Int
    let workspaceId: Int
    let workspaceName: String
    let name: String
    let displayLabel: String
}

protocol MyPlatePagingAPIProviding: Sendable {
    func getMyPlateSummary(_ query: MyPlatePageQuery) async throws -> MyPlateSummary
    func getMyPlateGroupPage(_ query: MyPlatePageQuery, page: MyPlateGroupRequest) async throws -> CollectionPageResponse<MyPlateGroup>
    func getMyPlateGroupTaskPage(_ query: MyPlatePageQuery, groupKey: String, page: BoardPageRequest) async throws -> CollectionPageResponse<KanbanTask>
    func getMyPlateBoardChoicePage(_ query: MyPlatePageQuery, page: BoardPageRequest) async throws -> CollectionPageResponse<MyPlateBoardChoice>
}

extension MyPlatePagingAPIProviding {
    func getMyPlateSummary(_ query: MyPlatePageQuery) async throws -> MyPlateSummary { throw unsupportedMyPlate() }
    func getMyPlateGroupPage(_ query: MyPlatePageQuery, page: MyPlateGroupRequest) async throws -> CollectionPageResponse<MyPlateGroup> { throw unsupportedMyPlate() }
    func getMyPlateGroupTaskPage(_ query: MyPlatePageQuery, groupKey: String, page: BoardPageRequest) async throws -> CollectionPageResponse<KanbanTask> { throw unsupportedMyPlate() }
    func getMyPlateBoardChoicePage(_ query: MyPlatePageQuery, page: BoardPageRequest) async throws -> CollectionPageResponse<MyPlateBoardChoice> { throw unsupportedMyPlate() }
    private func unsupportedMyPlate() -> Error { APIError.requestFailed(501, "My Plate paging is unavailable on this server.") }
}
