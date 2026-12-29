import Foundation

nonisolated enum HostedListBucket: String, CaseIterable, Sendable {
    case pastDue, today, tomorrow, upcoming, undated, completed, manual
    var title: String {
        switch self {
        case .pastDue: "Past due"
        case .today: "Today"
        case .tomorrow: "Tomorrow"
        case .upcoming: "Upcoming"
        case .undated: "No due date"
        case .completed: "Completed"
        case .manual: "Manual order"
        }
    }
}

nonisolated struct HostedListQuery: Equatable, Sendable {
    let workspaceID: Int
    let listID: Int
    var query = ""
    var showCompleted = false
    var bucket: HostedListBucket = .manual
    let today: Date
    let tomorrow: Date
    let followingDay: Date

    init(workspaceID: Int, listID: Int, query: String = "", showCompleted: Bool = false,
         bucket: HostedListBucket = .manual, date: Date = Date(), calendar: Calendar = .current) {
        self.workspaceID = workspaceID; self.listID = listID; self.query = query
        self.showCompleted = showCompleted; self.bucket = bucket
        today = calendar.startOfDay(for: date)
        tomorrow = calendar.date(byAdding: .day, value: 1, to: today)!
        followingDay = calendar.date(byAdding: .day, value: 2, to: today)!
    }

    func parameters() -> [URLQueryItem] {
        var parameters = [URLQueryItem(name: "query", value: query),
            URLQueryItem(name: "includeArchived", value: "false"),
            URLQueryItem(name: "order", value: "Manual"),
            URLQueryItem(name: "searchScope", value: "TitleAndNotes")]
        let completion = bucket == .completed ? "Completed" : bucket == .manual && showCompleted ? "All" : "Open"
        parameters.append(URLQueryItem(name: "completion", value: completion))
        let presence = bucket == .undated ? "Undated" : [.pastDue, .today, .tomorrow, .upcoming].contains(bucket) ? "Dated" : "Any"
        parameters.append(URLQueryItem(name: "duePresence", value: presence))
        let formatter = ISO8601DateFormatter()
        let from: Date? = bucket == .today ? today : bucket == .tomorrow ? tomorrow : bucket == .upcoming ? followingDay : nil
        let before: Date? = bucket == .pastDue ? today : bucket == .today ? tomorrow : bucket == .tomorrow ? followingDay : nil
        if let from { parameters.append(URLQueryItem(name: "from", value: formatter.string(from: from))) }
        if let before { parameters.append(URLQueryItem(name: "exclusiveBefore", value: formatter.string(from: before))) }
        return parameters
    }
}

nonisolated struct HostedListSummary: Decodable, Identifiable, Sendable {
    let id: Int
    let workspaceId: Int?
    let name: String
    let itemCount: Int
    let completedItemCount: Int
    let archivedAt: Date?
    let metadata: TaskList?
    var openCount: Int { itemCount - completedItemCount }
}

nonisolated struct HostedListItemCounts: Decodable, Sendable {
    let openCount: Int
    let completedCount: Int
    let dueTodayCount: Int?
}

nonisolated struct HostedListItemPage: Decodable, Sendable {
    let items: [TaskListItem]
    let nextCursor: String?
    let collectionVersion: String
    let totalCount: Int?
    let itemCounts: HostedListItemCounts?
    let isAnchoredWindow: Bool?
    var tagDisplay: [TagDisplay]? = nil

    private enum CodingKeys: String, CodingKey {
        case items, nextCursor, collectionVersion, totalCount, itemCounts, isAnchoredWindow, tagDisplay
    }

    init(items: [TaskListItem], nextCursor: String?, collectionVersion: String, totalCount: Int?,
         itemCounts: HostedListItemCounts?, isAnchoredWindow: Bool?, tagDisplay: [TagDisplay]? = nil) {
        self.items = items
        self.nextCursor = nextCursor
        self.collectionVersion = collectionVersion
        self.totalCount = totalCount
        self.itemCounts = itemCounts
        self.isAnchoredWindow = isAnchoredWindow
        self.tagDisplay = tagDisplay
    }

    init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        tagDisplay = try container.decodeIfPresent([TagDisplay].self, forKey: .tagDisplay)
        items = try TagDisplayHydration.items(container.decode([TaskListItem].self, forKey: .items), display: tagDisplay)
        nextCursor = try container.decodeIfPresent(String.self, forKey: .nextCursor)
        collectionVersion = try container.decode(String.self, forKey: .collectionVersion)
        totalCount = try container.decodeIfPresent(Int.self, forKey: .totalCount)
        itemCounts = try container.decodeIfPresent(HostedListItemCounts.self, forKey: .itemCounts)
        isAnchoredWindow = try container.decodeIfPresent(Bool.self, forKey: .isAnchoredWindow)
    }
    var windowPage: CollectionPageResponse<TaskListItem> {
        CollectionPageResponse(items: items, nextCursor: nextCursor, collectionVersion: collectionVersion,
            totalCount: totalCount, isAnchoredWindow: isAnchoredWindow, tagDisplay: tagDisplay)
    }
}

nonisolated struct HostedListMoveRequest: Encodable, Sendable {
    let direction: Int
    let collectionVersion: String
}

protocol ListPagingAPIProviding: TaskEditorCatalogAPIProviding {
    func saveHostedList(_ list: TaskList, workspaceID: Int) async throws -> TaskList
    func getHostedListPage(workspaceID: Int, query: String, page: BoardPageRequest) async throws -> DiscoveryPage<HostedListSummary>
    func getHostedListItemPage(query: HostedListQuery, page: BoardPageRequest) async throws -> HostedListItemPage
    func getHostedListItem(workspaceID: Int, listID: Int, itemID: Int) async throws -> TaskListItem
    func moveHostedListItem(workspaceID: Int, listID: Int, itemID: Int, request: HostedListMoveRequest) async throws -> TaskListItem
    func saveListItem(listId: Int, item: TaskListItem, workspaceId: Int) async throws -> TaskListItem
    func toggleListItem(listId: Int, itemId: Int, isCompleted: Bool, workspaceId: Int) async throws -> TaskListItem
    func deleteListItem(listId: Int, itemId: Int, workspaceId: Int) async throws
    func deleteList(_ listId: Int, workspaceId: Int) async throws
    func convertHostedListItem(workspaceID: Int, listID: Int, itemID: Int, request: HostedListConversionRequest) async throws -> KanbanTask
    func getHostedListConversionStatus(workspaceID: Int, listID: Int, itemID: Int, operationID: UUID) async throws -> HostedListConversionStatus
    func getHostedEmptyBoard(workspaceID: Int, boardID: Int) async throws -> String
}

extension ListPagingAPIProviding {
    func saveListItem(listId: Int, item: TaskListItem, workspaceId: Int) async throws -> TaskListItem { throw unsupportedHostedLists() }
    func toggleListItem(listId: Int, itemId: Int, isCompleted: Bool, workspaceId: Int) async throws -> TaskListItem { throw unsupportedHostedLists() }
    func deleteListItem(listId: Int, itemId: Int, workspaceId: Int) async throws { throw unsupportedHostedLists() }
    func deleteList(_ listId: Int, workspaceId: Int) async throws { throw unsupportedHostedLists() }
    func convertHostedListItem(workspaceID: Int, listID: Int, itemID: Int, request: HostedListConversionRequest) async throws -> KanbanTask { throw unsupportedHostedLists() }
    func getHostedListConversionStatus(workspaceID: Int, listID: Int, itemID: Int, operationID: UUID) async throws -> HostedListConversionStatus { throw unsupportedHostedLists() }
    func getHostedEmptyBoard(workspaceID: Int, boardID: Int) async throws -> String { throw unsupportedHostedLists() }
    func saveHostedList(_ list: TaskList, workspaceID: Int) async throws -> TaskList { throw unsupportedHostedLists() }
    func getHostedListPage(workspaceID: Int, query: String, page: BoardPageRequest) async throws -> DiscoveryPage<HostedListSummary> { throw unsupportedHostedLists() }
    func getHostedListItemPage(query: HostedListQuery, page: BoardPageRequest) async throws -> HostedListItemPage { throw unsupportedHostedLists() }
    func getHostedListItem(workspaceID: Int, listID: Int, itemID: Int) async throws -> TaskListItem { throw unsupportedHostedLists() }
    func moveHostedListItem(workspaceID: Int, listID: Int, itemID: Int, request: HostedListMoveRequest) async throws -> TaskListItem { throw unsupportedHostedLists() }
    private func unsupportedHostedLists() -> Error { APIError.requestFailed(501, "Bounded lists are not available on this server yet.") }
}

nonisolated struct HostedListConversionRequest: Encodable, Sendable {
    let boardId: Int
    let columnName: String?
    let expectedColumnId: Int?
    let operationId: UUID
    let useDefaultColumnWhenEmpty: Bool
}
nonisolated struct HostedListConversionStatus: Decodable, Sendable {
    let operationId: UUID
    let outcome: String
    let taskId: Int?
}

nonisolated struct HostedListSaveRequest: Encodable, Sendable {
    let id: Int
    let name: String
    let notes: String?
    let colorHex: String
    let iconKey: String
    let sortOrder: Int
    let appendToEnd: Bool
    init(_ list: TaskList) {
        id = list.id; name = list.name; notes = list.notes; colorHex = list.colorHex
        iconKey = list.iconKey; sortOrder = list.sortOrder; appendToEnd = list.id == 0
    }
}
