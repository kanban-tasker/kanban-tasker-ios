import Foundation

/// A cursor continues a server-owned seek with its original filter binding.
nonisolated struct BoardPageRequest: Sendable {
    var pageSize: Int = 50
    var cursor: String? = nil
    var anchorID: Int? = nil
    var beforeID: Int? = nil

    func query(anchorName: String, beforeName: String) throws -> [URLQueryItem] {
        guard (1...100).contains(pageSize), anchorID == nil || beforeID == nil,
              anchorID.map({ $0 > 0 }) ?? true, beforeID.map({ $0 > 0 }) ?? true,
              cursor.map({ !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }) ?? true else {
            throw APIError.requestFailed(400, "This board position is unavailable.")
        }
        var result = [URLQueryItem(name: "pageSize", value: String(pageSize))]
        if let cursor { result.append(URLQueryItem(name: "cursor", value: cursor)) }
        if let anchorID { result.append(URLQueryItem(name: anchorName, value: String(anchorID))) }
        if let beforeID { result.append(URLQueryItem(name: beforeName, value: String(beforeID))) }
        return result
    }
}

nonisolated struct BoardColumnCollectionItem: Decodable, Identifiable, Sendable {
    let id: Int
    let boardId: Int
    let name: String
    let groupKey: String
    let position: Int
    let maxTaskLimit: Int
    let width: Double
    let colorHex: String
    let isArchive: Bool
    let isCompleted: Bool
    let isFuture: Bool
    let taskCount: Int
    let defaultCategory: String?

    var column: KanbanColumn {
        KanbanColumn(id: id, boardId: boardId, columnName: name, position: position,
            maxTaskLimit: maxTaskLimit, width: width, colorHex: colorHex,
            isArchive: isArchive, isCompleted: isCompleted, isFuture: isFuture)
    }

    func withTaskCount(_ count: Int) -> BoardColumnCollectionItem {
        BoardColumnCollectionItem(id: id, boardId: boardId, name: name, groupKey: groupKey,
            position: position, maxTaskLimit: maxTaskLimit, width: width, colorHex: colorHex,
            isArchive: isArchive, isCompleted: isCompleted, isFuture: isFuture,
            taskCount: count, defaultCategory: defaultCategory)
    }
}

nonisolated struct BoardColumnPageCounts: Decodable, Sendable {
    let matchedTaskCount: Int
}

nonisolated struct BoardColumnPage: Decodable, Sendable {
    let items: [BoardColumnCollectionItem]
    let nextCursor: String?
    let collectionVersion: String
    let totalCount: Int?
    let isAnchoredWindow: Bool?
    let boardColumnCounts: BoardColumnPageCounts?
}

nonisolated struct BoardTaskPage: Sendable {
    let items: [KanbanTask]
    let nextCursor: String?
    let collectionVersion: String
    let totalCount: Int?
    let isAnchoredWindow: Bool
}
