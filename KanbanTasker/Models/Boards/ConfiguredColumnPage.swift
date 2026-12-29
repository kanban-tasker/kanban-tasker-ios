import Foundation

nonisolated struct ConfiguredColumnPage: Sendable {
    let items: [KanbanColumn]
    let nextCursor: String?
    let collectionVersion: String
    let totalCount: Int?
    let isAnchoredWindow: Bool
}

nonisolated struct ColumnWriteRequest: Encodable, Sendable {
    let column: KanbanColumn
    let collectionVersion: String
}

nonisolated struct ColumnRemoveRequest: Encodable, Sendable {
    let collectionVersion: String
    let deleteTasks: Bool
}

nonisolated struct ColumnOrderIntent: Codable, Equatable, Sendable {
    let columnId: Int
    let beforeColumnId: Int?
    let afterColumnId: Int?
}

nonisolated struct ColumnOrderRequest: Encodable, Sendable {
    let collectionVersion: String
    let moves: [ColumnOrderIntent]
}

nonisolated struct ColumnMutationResult: Decodable, Sendable {
    let column: KanbanColumn?
    let collectionVersion: String
}

nonisolated enum ColumnOrderPlanner {
    static func intents(current: [Int], desired: [Int]) throws -> [ColumnOrderIntent] {
        guard current.count <= 100, current.count == desired.count,
              Set(current).count == current.count, Set(current) == Set(desired),
              current.allSatisfy({ $0 > 0 }) else {
            throw APIError.requestFailed(400, "This column order is unavailable.")
        }
        var working = current
        var result: [ColumnOrderIntent] = []
        for index in desired.indices {
            guard working[index] != desired[index] else { continue }
            guard let previous = working.firstIndex(of: desired[index]) else {
                throw APIError.requestFailed(400, "This column order is unavailable.")
            }
            let moved = working.remove(at: previous)
            working.insert(moved, at: index)
            result.append(ColumnOrderIntent(columnId: moved,
                beforeColumnId: index + 1 < working.count ? working[index + 1] : nil,
                afterColumnId: index > 0 ? working[index - 1] : nil))
        }
        return result
    }
}
