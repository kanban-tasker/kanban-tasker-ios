import Foundation

nonisolated struct TaskEditorColumnSelection: Decodable, Sendable {
    let selected: ConfiguredColumnCollectionItem?
    let defaultCategory: String
    let collectionVersion: String
    let firstConfiguredColumn: ConfiguredColumnCollectionItem?
}

protocol TaskEditorCatalogAPIProviding: Sendable {
    func getEditorBoardPage(workspaceID: Int, query: String, page: BoardPageRequest) async throws -> CollectionPageResponse<Board>
    func getEditorListPage(workspaceID: Int, query: String, page: BoardPageRequest) async throws -> CollectionPageResponse<TaskList>
    func getEditorColumnPage(workspaceID: Int, boardID: Int, query: String, page: BoardPageRequest) async throws -> CollectionPageResponse<KanbanColumn>
    func getEditorBoard(workspaceID: Int, boardID: Int) async throws -> Board
    func getEditorList(workspaceID: Int, listID: Int) async throws -> TaskList
    func getEditorColumnSelection(workspaceID: Int, boardID: Int, name: String) async throws -> TaskEditorColumnSelection
}

extension TaskEditorCatalogAPIProviding {
    func getEditorBoardPage(workspaceID: Int, query: String, page: BoardPageRequest) async throws -> CollectionPageResponse<Board> { throw unavailableEditorCatalog() }
    func getEditorListPage(workspaceID: Int, query: String, page: BoardPageRequest) async throws -> CollectionPageResponse<TaskList> { throw unavailableEditorCatalog() }
    func getEditorColumnPage(workspaceID: Int, boardID: Int, query: String, page: BoardPageRequest) async throws -> CollectionPageResponse<KanbanColumn> { throw unavailableEditorCatalog() }
    func getEditorBoard(workspaceID: Int, boardID: Int) async throws -> Board { throw unavailableEditorCatalog() }
    func getEditorList(workspaceID: Int, listID: Int) async throws -> TaskList { throw unavailableEditorCatalog() }
    func getEditorColumnSelection(workspaceID: Int, boardID: Int, name: String) async throws -> TaskEditorColumnSelection { throw unavailableEditorCatalog() }
    private func unavailableEditorCatalog() -> Error { APIError.requestFailed(501, "Editor options are unavailable on this server.") }
}
