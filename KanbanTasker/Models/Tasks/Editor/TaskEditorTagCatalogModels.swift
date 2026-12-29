import Foundation

nonisolated struct EditorSelectedTag: Decodable, Sendable {
    let name: String
    let selected: TaskTag?
}

nonisolated struct EditorTagSelection: Decodable, Sendable {
    let collectionVersion: String
    let items: [EditorSelectedTag]
}

nonisolated struct EditorTagSelectionRequest: Encodable, Sendable {
    let tags: String
}

nonisolated struct EditorRawTagName: Identifiable, Sendable {
    let value: String
    var id: Data { Data(value.utf8) }
}

nonisolated enum EditorTagDraftNames {
    static let fieldLimitMessage = "Tag selection is full (2,000-character limit). Remove a tag before adding another."

    static func serialize(_ names: [String]) -> String { names.joined(separator: ", ") }

    /// Admission uses the server's existing UTF-16 field bound. Never repair
    /// capacity by trimming, normalizing, deduplicating or truncating a draft.
    static func appending(_ name: String, to names: [String]) -> [String]? {
        let appended = names + [name]
        return serialize(appended).utf16.count <= 2000 ? appended : nil
    }

    static func same(_ lhs: String, _ rhs: String) -> Bool { lhs.utf8.elementsEqual(rhs.utf8) }

    static func distinctInput(_ text: String) -> [String] {
        var seen = Set<Data>()
        return TagFormatting.split(text).filter { seen.insert(Data($0.utf8)).inserted }
    }
}

nonisolated enum EditorTagCatalogValidation {
    static func validatePage(_ result: CollectionPageResponse<TaskTag>, workspaceID: Int, request: BoardPageRequest) throws {
        let ids = result.items.map(\.id)
        guard !result.collectionVersion.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              ids.count <= request.pageSize, Set(ids).count == ids.count,
              result.items.allSatisfy({ validTag($0, workspaceID: workspaceID) }),
              result.nextCursor.map({ !$0.isEmpty && $0 != request.cursor && $0.count <= 4096 }) ?? true,
              !ids.isEmpty || result.nextCursor == nil,
              request.cursor != nil || result.totalCount.map({ $0 >= ids.count }) == true,
              request.anchorID == nil && request.beforeID == nil || result.isAnchoredWindow == true,
              request.cursor != nil || request.anchorID == nil || ids.first == request.anchorID,
              request.beforeID == nil || !ids.contains(request.beforeID!) else { throw invalidResponse() }
    }

    static func validateSelection(_ result: EditorTagSelection, workspaceID: Int, input: String) throws {
        let expected = Set(EditorTagDraftNames.distinctInput(input).map { Data($0.utf8) })
        let actual = result.items.map { Data($0.name.utf8) }
        guard !result.collectionVersion.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              actual.count == expected.count, Set(actual) == expected,
              result.items.allSatisfy({ $0.selected.map { validTag($0, workspaceID: workspaceID) } ?? true })
        else { throw invalidResponse() }
    }

    static func validTag(_ tag: TaskTag, workspaceID: Int) -> Bool {
        tag.id > 0 && tag.workspaceId == workspaceID && !tag.name.isEmpty && tag.normalizedName != nil && !tag.colorHex.isEmpty
    }

    private static func invalidResponse() -> Error { APIError.requestFailed(502, "Tag options could not be reconciled.") }
}

protocol TaskEditorTagCatalogAPIProviding: Sendable {
    func getEditorTagPage(workspaceID: Int, query: String, page: BoardPageRequest) async throws -> CollectionPageResponse<TaskTag>
    func getEditorTagSelection(workspaceID: Int, tags: String) async throws -> EditorTagSelection
    func saveEditorTag(_ tag: TaskTag, workspaceID: Int) async throws -> TaskTag
    func deleteEditorTag(tagID: Int, workspaceID: Int) async throws
}

extension TaskEditorTagCatalogAPIProviding {
    func getEditorTagPage(workspaceID: Int, query: String, page: BoardPageRequest) async throws -> CollectionPageResponse<TaskTag> { throw unavailableEditorTags() }
    func getEditorTagSelection(workspaceID: Int, tags: String) async throws -> EditorTagSelection { throw unavailableEditorTags() }
    func saveEditorTag(_ tag: TaskTag, workspaceID: Int) async throws -> TaskTag { throw unavailableEditorTags() }
    func deleteEditorTag(tagID: Int, workspaceID: Int) async throws { throw unavailableEditorTags() }
    private func unavailableEditorTags() -> Error { APIError.requestFailed(501, "Tag options are unavailable on this server.") }
}
