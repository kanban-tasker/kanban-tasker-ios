import Foundation

extension KanbanAPIClient {
    func getEditorTagPage(workspaceID: Int, query: String, page: BoardPageRequest) async throws -> CollectionPageResponse<TaskTag> {
        guard workspaceID > 0, query.utf16.count <= 500, page.pageSize <= 50 else { throw invalidEditorTags(400) }
        let parameters = try page.query(anchorName: "anchorTagId", beforeName: "beforeTagId")
            + [URLQueryItem(name: "q", value: query)]
        let result: CollectionPageResponse<TaskTag> = try await readOwnedResponse("api/v1/workspaces/\(workspaceID)/tags",
            query: parameters, requiredCapabilities: page.cursor == nil ? ["tags", "tag-catalog-anchors"] : [])
        try EditorTagCatalogValidation.validatePage(result, workspaceID: workspaceID, request: page)
        return result
    }

    func getEditorTagSelection(workspaceID: Int, tags: String) async throws -> EditorTagSelection {
        guard workspaceID > 0, tags.utf16.count <= 2000 else { throw invalidEditorTags(400) }
        let result: EditorTagSelection = try await readOwnedResponse("api/v1/workspaces/\(workspaceID)/tags/selection",
            query: [], requiredCapabilities: ["tags", "tag-catalog-anchors"], method: "POST", body: EditorTagSelectionRequest(tags: tags))
        try EditorTagCatalogValidation.validateSelection(result, workspaceID: workspaceID, input: tags)
        return result
    }

    func saveEditorTag(_ tag: TaskTag, workspaceID: Int) async throws -> TaskTag {
        guard workspaceID > 0, tag.id >= 0, tag.workspaceId == nil || tag.workspaceId == workspaceID else { throw invalidEditorTags(400) }
        let result = try await saveTag(tag, workspaceId: workspaceID)
        guard EditorTagCatalogValidation.validTag(result, workspaceID: workspaceID), tag.id == 0 || tag.id == result.id else { throw invalidEditorTags(502) }
        return result
    }

    func deleteEditorTag(tagID: Int, workspaceID: Int) async throws {
        guard workspaceID > 0, tagID > 0 else { throw invalidEditorTags(400) }
        try await deleteTag(tagID, removeFromTasks: true, workspaceId: workspaceID)
    }

    private func invalidEditorTags(_ status: Int) -> Error {
        APIError.requestFailed(status, "Tag options could not be reconciled.")
    }
}
