import Foundation

nonisolated enum DiscoveryArchive: String, Sendable { case active, archived, all }
nonisolated enum DiscoveryWriteKind: String, Sendable { case workspace, board }

nonisolated enum DiscoveryEditorDraft {
    static func sameBoard(_ left: Board, _ right: Board) -> Bool {
        left.id == right.id && left.workspaceId == right.workspaceId && same(left.name, right.name)
            && same(left.notes, right.notes) && same(left.description, right.description)
    }
    @MainActor static func sameWorkspace(_ left: Workspace, _ right: Workspace) -> Bool {
        left.id == right.id && same(left.name, right.name) && same(left.description, right.description)
    }
    private static func same(_ left: String?, _ right: String?) -> Bool {
        switch (left, right) {
        case (nil, nil): true
        case (.some(let left), .some(let right)): left.utf8.elementsEqual(right.utf8)
        default: false
        }
    }
}

nonisolated struct DiscoveryCounts: Decodable, Equatable, Sendable {
    let activeCount: Int
    let archivedCount: Int
}

nonisolated struct DiscoveryPage<Item: Decodable & Sendable>: Decodable, Sendable {
    let items: [Item]
    let nextCursor: String?
    let collectionVersion: String
    let totalCount: Int?
    let counts: DiscoveryCounts?
    let isAnchoredWindow: Bool?

    var windowPage: CollectionPageResponse<Item> {
        CollectionPageResponse(items: items, nextCursor: nextCursor, collectionVersion: collectionVersion,
            totalCount: totalCount, isAnchoredWindow: isAnchoredWindow)
    }
}

nonisolated struct DiscoveryWorkspace: Decodable, Identifiable, Sendable {
    let id: Int
    let name: String
    let description: String
    let slug: String
    let role: String
    let createdAt: Date?
    let archivedAt: Date?
    let boardCount: Int
    let listCount: Int

    @MainActor var details: Workspace {
        Workspace(id: id, name: name, description: description, slug: slug, role: role,
            createdAt: createdAt, archivedAt: archivedAt, boardCount: boardCount, listCount: listCount)
    }
}

nonisolated struct DiscoveryBoard: Decodable, Identifiable, Sendable {
    let id: Int
    let workspaceId: Int?
    let name: String
    let createdAt: Date?
    let archivedAt: Date?
    let taskCount: Int
    let columnCount: Int?
    let metadata: Board?
}

protocol DiscoveryCatalogAPIProviding: Sendable {
    func getWorkspaceDiscoveryPage(query: String, archive: DiscoveryArchive, page: BoardPageRequest) async throws -> DiscoveryPage<DiscoveryWorkspace>
    func getBoardDiscoveryPage(workspaceID: Int, query: String, archive: DiscoveryArchive, page: BoardPageRequest) async throws -> DiscoveryPage<DiscoveryBoard>
    func getDiscoveryWorkspace(id: Int) async throws -> DiscoveryWorkspace
}

extension DiscoveryCatalogAPIProviding {
    func getWorkspaceDiscoveryPage(query: String, archive: DiscoveryArchive, page: BoardPageRequest) async throws -> DiscoveryPage<DiscoveryWorkspace> { throw unavailableDiscoveryCatalog() }
    func getBoardDiscoveryPage(workspaceID: Int, query: String, archive: DiscoveryArchive, page: BoardPageRequest) async throws -> DiscoveryPage<DiscoveryBoard> { throw unavailableDiscoveryCatalog() }
    func getDiscoveryWorkspace(id: Int) async throws -> DiscoveryWorkspace { throw unavailableDiscoveryCatalog() }
    private func unavailableDiscoveryCatalog() -> Error { APIError.requestFailed(501, "Workspace discovery is unavailable on this server.") }
}
