import Foundation

extension KanbanAPIClient {
    func getWorkspaceDiscoveryPage(query: String, archive: DiscoveryArchive, page: BoardPageRequest) async throws -> DiscoveryPage<DiscoveryWorkspace> {
        let parameters = try discoveryParameters(query: query, archive: archive, page: page,
            anchor: "anchorWorkspaceId", before: "beforeWorkspaceId")
        let result: DiscoveryPage<DiscoveryWorkspace> = try await readOwnedResponse("api/v1/workspaces", query: parameters,
            requiredCapabilities: ["workspaces", "workspace-anchors", "workspace-before-anchors"])
        try validateDiscoveryPage(result, page: page, archive: archive, archived: result.items.map(\.archivedAt), ids: result.items.map(\.id))
        guard result.items.allSatisfy({ $0.boardCount >= 0 && $0.listCount >= 0 }) else { throw invalidDiscoveryCatalog() }
        return result
    }

    func getBoardDiscoveryPage(workspaceID: Int, query: String, archive: DiscoveryArchive, page: BoardPageRequest) async throws -> DiscoveryPage<DiscoveryBoard> {
        guard workspaceID > 0 else { throw invalidDiscoveryRequest() }
        let parameters = try discoveryParameters(query: query, archive: archive, page: page,
            anchor: "anchorBoardId", before: "beforeBoardId") + [URLQueryItem(name: "includeMetadata", value: "true")]
        let result: DiscoveryPage<DiscoveryBoard> = try await readOwnedResponse("api/v1/workspaces/\(workspaceID)/boards", query: parameters,
            requiredCapabilities: ["boards", "board-anchors", "board-before-anchors", "board-summary-column-counts"])
        try validateDiscoveryPage(result, page: page, archive: archive, archived: result.items.map(\.archivedAt), ids: result.items.map(\.id))
        for item in result.items {
            guard item.workspaceId == workspaceID, item.taskCount >= 0, let columns = item.columnCount, columns >= 0,
                  let full = item.metadata, full.id == item.id, full.workspaceId == workspaceID,
                  full.name == item.name, full.notes != nil, full.createdAt == item.createdAt,
                  full.archivedAt == item.archivedAt else { throw invalidDiscoveryCatalog() }
        }
        return result
    }

    func getDiscoveryWorkspace(id: Int) async throws -> DiscoveryWorkspace {
        guard id > 0 else { throw invalidDiscoveryRequest() }
        let result: DiscoveryWorkspace = try await readOwnedResponse("api/v1/workspaces/\(id)", query: [])
        guard result.id == id, result.boardCount >= 0, result.listCount >= 0 else { throw invalidDiscoveryCatalog() }
        return result
    }

    private func discoveryParameters(query: String, archive: DiscoveryArchive, page: BoardPageRequest,
                                     anchor: String, before: String) throws -> [URLQueryItem] {
        guard query.utf16.count <= 500, page.pageSize <= 50 else { throw invalidDiscoveryRequest() }
        return try page.query(anchorName: anchor, beforeName: before) + [URLQueryItem(name: "query", value: query),
            URLQueryItem(name: "archive", value: archive.rawValue)]
    }

    private func validateDiscoveryPage<Item: Decodable & Sendable>(_ result: DiscoveryPage<Item>, page: BoardPageRequest,
        archive: DiscoveryArchive, archived: [Date?], ids: [Int]) throws {
        guard !result.collectionVersion.isEmpty, ids.count <= page.pageSize, ids.allSatisfy({ $0 > 0 }), Set(ids).count == ids.count,
              result.nextCursor.map({ !$0.isEmpty && $0 != page.cursor }) ?? true,
              !ids.isEmpty || result.nextCursor == nil,
              page.cursor != nil || result.totalCount.map({ $0 >= ids.count }) == true,
              page.anchorID == nil && page.beforeID == nil || result.isAnchoredWindow == true,
              page.cursor != nil || page.anchorID == nil || ids.first == page.anchorID,
              page.beforeID == nil || !ids.contains(page.beforeID!),
              archive == .all || archived.allSatisfy({ archive == .active ? $0 == nil : $0 != nil }) else { throw invalidDiscoveryCatalog() }
        if page.cursor == nil {
            guard let counts = result.counts, counts.activeCount >= 0, counts.archivedCount >= 0,
                  let total = result.totalCount else { throw invalidDiscoveryCatalog() }
            let combined = counts.activeCount.addingReportingOverflow(counts.archivedCount)
            guard !combined.overflow else { throw invalidDiscoveryCatalog() }
            let available = archive == .active ? counts.activeCount : archive == .archived ? counts.archivedCount : combined.partialValue
            guard total <= available else { throw invalidDiscoveryCatalog() }
        }
    }

    private func invalidDiscoveryCatalog() -> Error { APIError.requestFailed(502, "Workspace discovery could not be reconciled.") }
    private func invalidDiscoveryRequest() -> Error { APIError.requestFailed(400, "Search must be at most 500 characters and use a valid catalog position.") }
}
