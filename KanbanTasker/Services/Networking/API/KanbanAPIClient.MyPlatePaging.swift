import Foundation

extension KanbanAPIClient {
    func getMyPlateSummary(_ query: MyPlatePageQuery) async throws -> MyPlateSummary {
        let result: MyPlateSummary = try await readOwnedResponse("api/v1/agenda/my-plate/summary",
            query: query.parameters(), requiredCapabilities: ["personal-group-policy", "personal-group-before-anchors"])
        guard result.isValid, query.collectionVersion.map({ $0 == result.collectionVersion }) ?? true else { throw invalidMyPlate() }
        return result
    }

    func getMyPlateGroupPage(_ query: MyPlatePageQuery, page: MyPlateGroupRequest) async throws -> CollectionPageResponse<MyPlateGroup> {
        let result: CollectionPageResponse<MyPlateGroup> = try await readOwnedResponse("api/v1/agenda/my-plate/groups",
            query: query.parameters(requiresVersion: true) + page.parameters())
        guard validMyPlatePage(result, limit: page.pageSize, cursor: page.cursor, version: query.collectionVersion),
              Set(result.items.map(\.key)).count == result.items.count,
              result.items.allSatisfy({ !$0.key.isEmpty && $0.totalCount > 0 }),
              (page.anchorKey == nil && page.beforeKey == nil) || result.isAnchoredWindow == true,
              page.cursor != nil || page.anchorKey == nil || result.items.first?.key == page.anchorKey,
              page.beforeKey == nil || !result.items.contains(where: { $0.key == page.beforeKey }) else { throw invalidMyPlate() }
        return result
    }

    func getMyPlateGroupTaskPage(_ query: MyPlatePageQuery, groupKey: String, page: BoardPageRequest) async throws -> CollectionPageResponse<KanbanTask> {
        guard !groupKey.isEmpty, groupKey.count <= 4096, page.pageSize <= 50 else { throw invalidMyPlateRequest() }
        let parameters = try query.parameters(requiresVersion: true)
            + page.query(anchorName: "anchorTaskId", beforeName: "beforeTaskId")
            + [URLQueryItem(name: "groupKey", value: groupKey)]
        let result: CollectionPageResponse<KanbanTask> = try await readOwnedResponse("api/v1/agenda/my-plate/group-tasks", query: parameters)
        guard validMyPlatePage(result, limit: page.pageSize, cursor: page.cursor, version: query.collectionVersion),
              Set(result.items.map(\.id)).count == result.items.count,
              result.items.allSatisfy({ $0.id > 0 && $0.boardId > 0 && ($0.workspaceId ?? 0) > 0
                && (query.scope != .current || $0.workspaceId == query.workspaceID)
                && (query.boardID == nil || $0.boardId == query.boardID)
                && (query.includeArchived || $0.isArchived != true) }),
              (page.anchorID == nil && page.beforeID == nil) || result.isAnchoredWindow == true,
              page.cursor != nil || page.anchorID == nil || result.items.first?.id == page.anchorID,
              page.beforeID == nil || !result.items.contains(where: { $0.id == page.beforeID }) else { throw invalidMyPlate() }
        return result
    }

    func getMyPlateBoardChoicePage(_ query: MyPlatePageQuery, page: BoardPageRequest) async throws -> CollectionPageResponse<MyPlateBoardChoice> {
        guard page.pageSize <= 50 else { throw invalidMyPlateRequest() }
        let result: CollectionPageResponse<MyPlateBoardChoice> = try await readOwnedResponse("api/v1/agenda/boards",
            query: query.parameters(requiresVersion: true, boardChoices: true)
                + page.query(anchorName: "anchorBoardId", beforeName: "beforeBoardId"),
            requiredCapabilities: page.cursor == nil ? ["personal-board-choice-anchors"] : [])
        guard validMyPlatePage(result, limit: page.pageSize, cursor: page.cursor, version: query.collectionVersion),
              Set(result.items.map(\.id)).count == result.items.count,
              result.items.allSatisfy({ $0.id > 0 && $0.workspaceId > 0 && (query.scope != .current || $0.workspaceId == query.workspaceID) }),
              (page.anchorID == nil && page.beforeID == nil) || result.isAnchoredWindow == true,
              page.cursor != nil || page.anchorID == nil || result.items.first?.id == page.anchorID,
              page.beforeID == nil || !result.items.contains(where: { $0.id == page.beforeID }) else { throw invalidMyPlate() }
        return result
    }

    private func validMyPlatePage<Item>(_ page: CollectionPageResponse<Item>, limit: Int, cursor: String?, version: String?) -> Bool {
        page.collectionVersion == version && page.items.count <= limit
            && (page.nextCursor.map { !$0.isEmpty && $0 != cursor } ?? true)
            && (!page.items.isEmpty || page.nextCursor == nil)
            && (cursor != nil || page.totalCount.map { $0 >= page.items.count } == true)
    }
    private func invalidMyPlate() -> Error { APIError.requestFailed(502, "My Plate results could not be reconciled.") }
    private func invalidMyPlateRequest() -> Error { APIError.requestFailed(400, "This My Plate position is unavailable.") }
}
