import Foundation

extension KanbanAPIClient {
    func getHostedEmptyBoard(workspaceID: Int, boardID: Int) async throws -> String {
        let value = try await getBoardDiscoveryPage(workspaceID: workspaceID, query: "", archive: .all, page: BoardPageRequest(pageSize: 1, anchorID: boardID))
        guard value.items.first?.id == boardID, value.items.first?.columnCount == 0 else { throw invalidListPage() }
        return value.collectionVersion
    }
    func convertHostedListItem(workspaceID: Int, listID: Int, itemID: Int, request: HostedListConversionRequest) async throws -> KanbanTask {
        guard workspaceID > 0, listID > 0, itemID > 0, request.boardId > 0,
              request.useDefaultColumnWhenEmpty ? request.columnName == nil && request.expectedColumnId == nil
                : request.expectedColumnId.map({ $0 > 0 }) == true && request.columnName != nil else { throw invalidListPage() }
        let capabilities = ["list-item-exact-conversion", "list-item-conversion-recovery"]
            + (request.useDefaultColumnWhenEmpty ? ["list-item-empty-board-conversion"] : [])
        return try await readOwnedResponse("api/v1/workspaces/\(workspaceID)/lists/\(listID)/items/\(itemID)/convert-to-task",
            query: [], requiredCapabilities: capabilities, method: "POST", body: request)
    }
    func getHostedListConversionStatus(workspaceID: Int, listID: Int, itemID: Int, operationID: UUID) async throws -> HostedListConversionStatus {
        try await readOwnedResponse("api/v1/workspaces/\(workspaceID)/lists/\(listID)/items/\(itemID)/conversion-operations/\(operationID.uuidString)",
            query: [], requiredCapabilities: ["list-item-conversion-recovery"])
    }
    func saveHostedList(_ list: TaskList, workspaceID: Int) async throws -> TaskList {
        guard workspaceID > 0 else { throw invalidListPage() }
        let path = "api/v1/workspaces/\(workspaceID)/lists" + (list.id == 0 ? "" : "/\(list.id)")
        return try await readOwnedResponse(path, query: [], requiredCapabilities: ["list-append"],
            method: list.id == 0 ? "POST" : "PATCH", body: HostedListSaveRequest(list))
    }
    func getHostedListPage(workspaceID: Int, query: String, page: BoardPageRequest) async throws -> DiscoveryPage<HostedListSummary> {
        guard workspaceID > 0, query.utf16.count <= 500, page.pageSize <= 50 else { throw invalidListPage() }
        let parameters = try page.query(anchorName: "anchorListId", beforeName: "beforeListId")
            + [URLQueryItem(name: "query", value: query), URLQueryItem(name: "archive", value: "active"),
               URLQueryItem(name: "includeMetadata", value: "true")]
        let result: DiscoveryPage<HostedListSummary> = try await readOwnedResponse("api/v1/workspaces/\(workspaceID)/lists",
            query: parameters, requiredCapabilities: ["lists", "list-anchors", "list-before-anchors"])
        try validateListWindow(result.windowPage, page: page)
        guard (result.counts.map({ $0.activeCount >= 0 && $0.archivedCount >= 0 }) ?? (page.cursor != nil)),
              result.items.allSatisfy({ item in
                  item.id > 0 && item.workspaceId == workspaceID && item.archivedAt == nil
                    && item.itemCount >= 0 && item.completedItemCount >= 0 && item.completedItemCount <= item.itemCount
                    && item.metadata.map({ $0.id == item.id && $0.workspaceId == workspaceID && $0.name == item.name && $0.notes != nil && $0.archivedAt == nil }) == true
              }) else { throw invalidListPage() }
        return result
    }

    func getHostedListItemPage(query: HostedListQuery, page: BoardPageRequest) async throws -> HostedListItemPage {
        guard query.workspaceID > 0, query.listID > 0, query.query.utf16.count <= 500, page.pageSize <= 50 else { throw invalidListPage() }
        let parameters = try page.query(anchorName: "anchorItemId", beforeName: "beforeItemId") + query.parameters()
        let result: HostedListItemPage = try await readOwnedResponse("api/v1/workspaces/\(query.workspaceID)/lists/\(query.listID)/items",
            query: parameters, requiredCapabilities: ["list-items", "list-item-anchors", "list-item-before-anchors",
                "list-item-completion-due-filters", "list-item-title-notes-search"])
        try validateListWindow(result.windowPage, page: page)
        guard result.items.allSatisfy({ $0.id > 0 && $0.listId == query.listID && ($0.workspaceId == nil || $0.workspaceId == query.workspaceID) && $0.archivedAt == nil }),
              page.cursor != nil || result.itemCounts.map({ $0.openCount >= 0 && $0.completedCount >= 0
                  && $0.openCount.addingReportingOverflow($0.completedCount).overflow == false
                  && $0.openCount + $0.completedCount == result.totalCount }) == true else { throw invalidListPage() }
        return result
    }

    func getHostedListItem(workspaceID: Int, listID: Int, itemID: Int) async throws -> TaskListItem {
        guard workspaceID > 0, listID > 0, itemID > 0 else { throw invalidListPage() }
        let item: TaskListItem = try await readOwnedResponse("api/v1/workspaces/\(workspaceID)/lists/\(listID)/items/\(itemID)", query: [])
        guard item.id == itemID, item.listId == listID, item.workspaceId == nil || item.workspaceId == workspaceID, item.archivedAt == nil else { throw invalidListPage() }
        return item
    }

    func moveHostedListItem(workspaceID: Int, listID: Int, itemID: Int, request: HostedListMoveRequest) async throws -> TaskListItem {
        guard workspaceID > 0, listID > 0, itemID > 0, [-1, 1].contains(request.direction), !request.collectionVersion.isEmpty else { throw invalidListPage() }
        let item: TaskListItem = try await readOwnedResponse("api/v1/workspaces/\(workspaceID)/lists/\(listID)/items/\(itemID)/position",
            query: [], requiredCapabilities: ["list-item-position", "list-item-step"], method: "POST", body: request)
        guard item.id == itemID, item.listId == listID, item.workspaceId == nil || item.workspaceId == workspaceID, item.archivedAt == nil else { throw invalidListPage() }
        return item
    }

    private func validateListWindow<Item: Decodable & Identifiable & Sendable>(_ result: CollectionPageResponse<Item>, page: BoardPageRequest) throws where Item.ID == Int {
        let ids = result.items.map(\.id)
        guard !result.collectionVersion.isEmpty, ids.count <= page.pageSize, ids.allSatisfy({ $0 > 0 }), Set(ids).count == ids.count,
              result.nextCursor.map({ !$0.isEmpty && $0 != page.cursor }) ?? true,
              !ids.isEmpty || result.nextCursor == nil,
              page.cursor != nil || result.totalCount.map({ $0 >= ids.count }) == true,
              page.anchorID == nil && page.beforeID == nil || result.isAnchoredWindow == true,
              page.cursor != nil || page.anchorID == nil || ids.first == page.anchorID,
              page.beforeID.map({ !ids.contains($0) }) ?? true else { throw invalidListPage() }
    }
    private func invalidListPage() -> Error { APIError.requestFailed(502, "Lists could not be reconciled. Refresh to try again.") }
}
