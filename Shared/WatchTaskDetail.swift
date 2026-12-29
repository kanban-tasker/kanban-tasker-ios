import Foundation

nonisolated struct WatchTaskDetailRequest: Codable, Equatable, Sendable {
    let requestID: UUID
    let phoneInstallationID: UUID
    let snapshotRevision: UInt64
    let workspaceID: Int
    let taskID: Int
    var anchorStepID: Int? = nil
    var beforeStepID: Int? = nil
    var collectionVersion: String? = nil

    var isValid: Bool {
        workspaceID > 0 && taskID > 0
            && (anchorStepID == nil || beforeStepID == nil)
            && (anchorStepID.map { $0 > 0 } ?? true)
            && (beforeStepID.map { $0 > 0 } ?? true)
    }
}

nonisolated struct WatchTaskDetailPage: Codable, Equatable, Sendable {
    let request: WatchTaskDetailRequest
    let items: [WidgetChecklistItemSnapshot]
    let totalCount: Int
    let completedCount: Int
    let collectionVersion: String
    let hasMore: Bool
    var hasPrevious: Bool = false

    func validate(for expected: WatchTaskDetailRequest) throws {
        guard request == expected, expected.isValid, items.count <= 50,
              totalCount >= items.count, completedCount >= 0, completedCount <= totalCount,
              !collectionVersion.isEmpty, Set(items.map(\.id)).count == items.count,
              items.allSatisfy({ $0.id > 0 }),
              zip(items, items.dropFirst()).allSatisfy({
                  $0.0.position < $0.1.position || ($0.0.position == $0.1.position && $0.0.id < $0.1.id)
              }), !items.isEmpty || !hasMore,
              expected.collectionVersion.map({ $0 == collectionVersion }) ?? true,
              expected.anchorStepID.map({ items.first?.id == $0 }) ?? true,
              expected.beforeStepID.map({ anchor in !items.contains(where: { $0.id == anchor }) }) ?? true else {
            throw WatchTaskDetailError.invalidResponse
        }
    }
}

nonisolated enum WatchTaskDetailError: Error {
    case invalidResponse
}

nonisolated enum WatchTaskDetailCodec {
    static let requestKey = "watchTaskDetailRequest"
    static let responseKey = "watchTaskDetailPage"

    static func encode<T: Encodable>(_ value: T) throws -> Data {
        try JSONEncoder().encode(value)
    }

    static func decode<T: Decodable>(_ type: T.Type, from data: Data) throws -> T {
        try JSONDecoder().decode(type, from: data)
    }
}
