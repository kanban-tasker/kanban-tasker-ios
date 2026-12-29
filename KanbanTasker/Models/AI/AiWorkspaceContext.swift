import Foundation

/// A model-context projection, never an editable workspace or task graph.
nonisolated struct AiWorkspaceContext: Decodable, Sendable {
    let workspaceId: Int
    let workspaceName: String
    let profile: String
    let collectionVersion: String
    let activeTaskCount: Int
    let boards: [AiContextBoard]
    let tasks: [AiContextTask]

    func validate(workspaceID: Int, boardID: Int?) throws {
        guard workspaceId == workspaceID, profile == "ios-v1", !collectionVersion.isEmpty,
              activeTaskCount >= tasks.count, validBoards(selectedBoardID: boardID), validTasks() else {
            throw APIError.requestFailed(502, "Kora workspace context could not be reconciled. Try again.")
        }
    }

    private func validBoards(selectedBoardID: Int?) -> Bool {
        boards.count <= 200 && Set(boards.map(\.id)).count == boards.count
            && boards.allSatisfy { $0.id > 0 && $0.validColumns }
            && (selectedBoardID == nil || boards.count == 1 && boards.first?.id == selectedBoardID)
            && boards.reduce(0, { $0 + $1.columns.count }) <= 2000
    }

    private func validTasks() -> Bool {
        let boardIDs = Set(boards.map(\.id)), activity = tasks.flatMap(\.activityEntries)
        return tasks.count <= 200 && Set(tasks.map(\.id)).count == tasks.count
            && tasks.allSatisfy { $0.valid(knownBoards: boardIDs) }
            && activity.count <= 30 && Set(activity.map(\.id)).count == activity.count
    }
}

nonisolated struct AiContextBoard: Decodable, Sendable {
    let id: Int
    let name: String
    let columns: [AiContextColumn]

    fileprivate var validColumns: Bool {
        columns.allSatisfy { $0.id > 0 } && Set(columns.map(\.id)).count == columns.count
    }
}

nonisolated struct AiContextColumn: Decodable, Sendable {
    let id: Int
    let columnName: String
    let position: Int
}

nonisolated struct AiContextTask: Decodable, Sendable {
    let id: Int
    let boardId: Int
    let title: String
    let category: String
    let colorKey: String?
    let tags: String?
    let positionKey: Int64
    let dueAt: Date?
    let activityEntries: [TaskActivityEntry]

    fileprivate func valid(knownBoards: Set<Int>) -> Bool {
        id > 0 && knownBoards.contains(boardId) && activityEntries.count <= 3
            && activityEntries.allSatisfy { $0.id > 0 && $0.taskId == id && $0.deletedAt == nil }
    }
}
