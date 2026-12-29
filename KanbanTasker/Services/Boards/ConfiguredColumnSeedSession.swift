import Foundation

/// Disposable seeders edit a complete small column set under its original revision.
/// They refuse larger catalogs instead of silently ordering an incomplete snapshot.
@MainActor
final class ConfiguredColumnSeedSession {
    private let api: any KanbanAPIProviding
    private let workspaceID: Int
    private let boardID: Int
    private var version: String
    private(set) var items: [KanbanColumn]

    init(api: any KanbanAPIProviding, workspaceID: Int, boardID: Int) async throws {
        let page = try await api.getConfiguredColumnPage(boardId: boardID,
            page: BoardPageRequest(pageSize: 100), workspaceId: workspaceID)
        guard page.nextCursor == nil, page.totalCount == page.items.count else {
            throw APIError.requestFailed(400, "Use a dedicated small board for demo column setup.")
        }
        self.api = api
        self.workspaceID = workspaceID
        self.boardID = boardID
        self.version = page.collectionVersion
        self.items = page.items
    }

    func write(_ column: KanbanColumn) async throws -> KanbanColumn {
        guard column.boardId == boardID else { throw CancellationError() }
        let receipt = try await api.writeColumn(ColumnWriteRequest(column: column,
            collectionVersion: version), workspaceId: workspaceID)
        guard let saved = receipt.column else {
            throw APIError.requestFailed(502, "The saved demo column could not be confirmed.")
        }
        version = receipt.collectionVersion
        items.removeAll { $0.id == saved.id }
        items.append(saved)
        return saved
    }

    func remove(_ columnID: Int) async throws {
        let receipt = try await api.removeColumn(boardId: boardID, columnId: columnID,
            request: ColumnRemoveRequest(collectionVersion: version, deleteTasks: false), workspaceId: workspaceID)
        version = receipt.collectionVersion
        items.removeAll { $0.id == columnID }
    }

    func order(_ desired: [Int]) async throws {
        let current = items.sorted {
            $0.position == $1.position ? $0.id < $1.id : $0.position < $1.position
        }.map(\.id)
        let moves = try ColumnOrderPlanner.intents(current: current, desired: desired)
        guard !moves.isEmpty else { return }
        let receipt = try await api.positionColumns(boardId: boardID,
            request: ColumnOrderRequest(collectionVersion: version, moves: moves), workspaceId: workspaceID)
        version = receipt.collectionVersion
        let page = try await api.getConfiguredColumnPage(boardId: boardID,
            page: BoardPageRequest(pageSize: 100), workspaceId: workspaceID)
        guard page.nextCursor == nil, page.collectionVersion == version, page.totalCount == page.items.count else {
            throw APIError.requestFailed(409, "Demo columns changed during setup.")
        }
        items = page.items
    }
}
