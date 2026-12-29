import Foundation

/// Collection transport is paged by default. A summary is not an editable entity.
nonisolated struct CollectionPageResponse<Item: Decodable>: Decodable {
    let items: [Item]
    let nextCursor: String?
    let collectionVersion: String
    let totalCount: Int?
    let isAnchoredWindow: Bool?
    let tagDisplay: [TagDisplay]?

    init(items: [Item], nextCursor: String?, collectionVersion: String, totalCount: Int?,
         isAnchoredWindow: Bool?, tagDisplay: [TagDisplay]? = nil) {
        self.items = items
        self.nextCursor = nextCursor
        self.collectionVersion = collectionVersion
        self.totalCount = totalCount
        self.isAnchoredWindow = isAnchoredWindow
        self.tagDisplay = tagDisplay
    }

    private enum CodingKeys: String, CodingKey {
        case items, nextCursor, collectionVersion, totalCount, isAnchoredWindow, tagDisplay
    }

    init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        tagDisplay = try container.decodeIfPresent([TagDisplay].self, forKey: .tagDisplay)
        items = try TagDisplayHydration.items(container.decode([Item].self, forKey: .items), display: tagDisplay)
        nextCursor = try container.decodeIfPresent(String.self, forKey: .nextCursor)
        collectionVersion = try container.decode(String.self, forKey: .collectionVersion)
        totalCount = try container.decodeIfPresent(Int.self, forKey: .totalCount)
        isAnchoredWindow = try container.decodeIfPresent(Bool.self, forKey: .isAnchoredWindow)
    }
}

extension CollectionPageResponse: Sendable where Item: Sendable {}

nonisolated struct ConfiguredColumnCollectionItem: Decodable {
    let id: Int
    let boardId: Int
    let name: String
    let position: Int
    let details: KanbanColumn?
}

nonisolated struct BoardCollectionItem: Decodable {
    let id: Int
    let workspaceId: Int?
    let name: String
    let createdAt: Date?
    let archivedAt: Date?
    let metadata: Board?
}

nonisolated struct ListCollectionItem: Decodable {
    let id: Int
    let workspaceId: Int?
    let name: String
    let colorHex: String
    let iconKey: String
    let sortOrder: Int
    let createdAt: Date?
    let updatedAt: Date?
    let archivedAt: Date?
    let metadata: TaskList?
}

nonisolated struct TaskCollectionItem: Decodable {
    let id: Int
    let boardId: Int
    let title: String
    let category: String
    let positionKey: Int64
    let isArchived: Bool
    let stepCount: Int
    let completedStepCount: Int
    var metadata: KanbanTask?
}

nonisolated struct TodayAgendaSummary: Decodable, Sendable {
    let upcoming: [KanbanTask]
    let highPriority: [KanbanTask]
    let listItemsDueToday: [TaskListItem]
    let dueTodayCount: Int
    let overdueCount: Int
    let collectionVersion: String
}

nonisolated struct AgendaBoardChoice: Decodable, Sendable {
    let id: Int
    let workspaceId: Int
    let workspaceName: String
    let name: String
    let createdAt: Date
    let archivedAt: Date?
}
