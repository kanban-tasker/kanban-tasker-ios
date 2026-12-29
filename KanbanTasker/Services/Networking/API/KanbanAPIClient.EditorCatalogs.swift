import Foundation

extension KanbanAPIClient {
    func getEditorBoardPage(workspaceID: Int, query: String, page: BoardPageRequest) async throws -> CollectionPageResponse<Board> {
        let parameters = try editorCatalogParameters(workspaceID: workspaceID, query: query, page: page,
            anchor: "anchorBoardId", before: "beforeBoardId")
            + [URLQueryItem(name: "archive", value: "all"), URLQueryItem(name: "includeMetadata", value: "true")]
        let result: CollectionPageResponse<BoardCollectionItem> = try await readOwnedResponse(
            "api/v1/workspaces/\(workspaceID)/boards", query: parameters,
            requiredCapabilities: page.cursor == nil ? ["board-anchors", "board-before-anchors"] : [])
        try validateEditorPage(result, page: page, ids: result.items.map(\.id))
        let items = try result.items.map { item in
            guard let full = item.metadata, full.id == item.id, item.workspaceId == workspaceID,
                  full.workspaceId == workspaceID, item.name == full.name, full.notes != nil,
                  item.createdAt == full.createdAt, item.archivedAt == full.archivedAt else { throw invalidEditorCatalog() }
            return full
        }
        return CollectionPageResponse(items: items, nextCursor: result.nextCursor, collectionVersion: result.collectionVersion,
            totalCount: result.totalCount, isAnchoredWindow: result.isAnchoredWindow)
    }

    func getEditorListPage(workspaceID: Int, query: String, page: BoardPageRequest) async throws -> CollectionPageResponse<TaskList> {
        let parameters = try editorCatalogParameters(workspaceID: workspaceID, query: query, page: page,
            anchor: "anchorListId", before: "beforeListId")
            + [URLQueryItem(name: "archive", value: "all"), URLQueryItem(name: "includeMetadata", value: "true")]
        let result: CollectionPageResponse<ListCollectionItem> = try await readOwnedResponse(
            "api/v1/workspaces/\(workspaceID)/lists", query: parameters,
            requiredCapabilities: page.cursor == nil ? ["list-anchors", "list-before-anchors"] : [])
        try validateEditorPage(result, page: page, ids: result.items.map(\.id))
        let items = try result.items.map { item in
            guard let full = item.metadata, full.id == item.id, item.workspaceId == workspaceID,
                  full.workspaceId == workspaceID, item.name == full.name, full.notes != nil,
                  item.colorHex == full.colorHex, item.iconKey == full.iconKey, item.sortOrder == full.sortOrder,
                  item.createdAt == full.createdAt, item.updatedAt == full.updatedAt,
                  item.archivedAt == full.archivedAt else { throw invalidEditorCatalog() }
            return full
        }
        return CollectionPageResponse(items: items, nextCursor: result.nextCursor, collectionVersion: result.collectionVersion,
            totalCount: result.totalCount, isAnchoredWindow: result.isAnchoredWindow)
    }

    func getEditorColumnPage(workspaceID: Int, boardID: Int, query: String, page: BoardPageRequest) async throws -> CollectionPageResponse<KanbanColumn> {
        guard boardID > 0 else { throw invalidEditorRequest() }
        let parameters = try editorCatalogParameters(workspaceID: workspaceID, query: query, page: page,
            anchor: "anchorColumnId", before: "beforeColumnId")
        let result: CollectionPageResponse<ConfiguredColumnCollectionItem> = try await readOwnedResponse(
            "api/v1/workspaces/\(workspaceID)/boards/\(boardID)/configured-columns", query: parameters,
            requiredCapabilities: page.cursor == nil ? ["configured-column-anchors", "configured-column-details"] : [])
        try validateEditorPage(result, page: page, ids: result.items.map(\.id))
        let items = try result.items.map { try editorColumn($0, boardID: boardID) }
        return CollectionPageResponse(items: items, nextCursor: result.nextCursor, collectionVersion: result.collectionVersion,
            totalCount: result.totalCount, isAnchoredWindow: result.isAnchoredWindow)
    }

    func getEditorBoard(workspaceID: Int, boardID: Int) async throws -> Board {
        guard workspaceID > 0, boardID > 0 else { throw invalidEditorRequest() }
        let result: Board = try await readOwnedResponse("api/v1/workspaces/\(workspaceID)/boards/\(boardID)/metadata", query: [])
        guard result.id == boardID, result.workspaceId == workspaceID, result.notes != nil else { throw invalidEditorCatalog() }
        return result
    }

    func getEditorList(workspaceID: Int, listID: Int) async throws -> TaskList {
        guard workspaceID > 0, listID > 0 else { throw invalidEditorRequest() }
        let result: TaskList = try await readOwnedResponse("api/v1/workspaces/\(workspaceID)/lists/\(listID)/metadata", query: [])
        guard result.id == listID, result.workspaceId == workspaceID, result.notes != nil else { throw invalidEditorCatalog() }
        return result
    }

    func getEditorColumnSelection(workspaceID: Int, boardID: Int, name: String) async throws -> TaskEditorColumnSelection {
        guard workspaceID > 0, boardID > 0, name.count <= 500 else { throw invalidEditorRequest() }
        let result: TaskEditorColumnSelection = try await readOwnedResponse(
            "api/v1/workspaces/\(workspaceID)/boards/\(boardID)/configured-columns/selection",
            query: [URLQueryItem(name: "name", value: name)], requiredCapabilities: ["configured-column-by-id"])
        guard !result.collectionVersion.isEmpty else { throw invalidEditorCatalog() }
        if let selected = result.selected { _ = try editorColumn(selected, boardID: boardID) }
        if let first = result.firstConfiguredColumn { _ = try editorColumn(first, boardID: boardID) }
        return result
    }

    private func editorColumn(_ item: ConfiguredColumnCollectionItem, boardID: Int) throws -> KanbanColumn {
        guard let full = item.details, item.id > 0, item.id == full.id, item.boardId == boardID,
              full.boardId == boardID, item.name == full.columnName, item.position == full.position else { throw invalidEditorCatalog() }
        return full
    }
    private func editorCatalogParameters(workspaceID: Int, query: String, page: BoardPageRequest,
                                         anchor: String, before: String) throws -> [URLQueryItem] {
        guard workspaceID > 0, query.count <= 500, page.pageSize <= 50 else { throw invalidEditorRequest() }
        return try page.query(anchorName: anchor, beforeName: before) + [URLQueryItem(name: "query", value: query)]
    }
    private func validateEditorPage<Item>(_ result: CollectionPageResponse<Item>, page: BoardPageRequest, ids: [Int]) throws {
        guard !result.collectionVersion.isEmpty, ids.count <= page.pageSize, ids.allSatisfy({ $0 > 0 }),
              Set(ids).count == ids.count, (result.nextCursor.map { !$0.isEmpty && $0 != page.cursor } ?? true),
              !ids.isEmpty || result.nextCursor == nil,
              page.cursor != nil || result.totalCount.map({ $0 >= ids.count }) == true,
              page.anchorID == nil && page.beforeID == nil || result.isAnchoredWindow == true,
              page.cursor != nil || page.anchorID == nil || ids.first == page.anchorID,
              page.beforeID == nil || !ids.contains(page.beforeID!) else { throw invalidEditorCatalog() }
    }
    private func invalidEditorCatalog() -> Error { APIError.requestFailed(502, "Editor options could not be reconciled.") }
    private func invalidEditorRequest() -> Error { APIError.requestFailed(400, "This editor position is unavailable.") }
}
