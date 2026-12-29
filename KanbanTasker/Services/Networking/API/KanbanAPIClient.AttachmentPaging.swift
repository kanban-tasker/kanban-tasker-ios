import Foundation

protocol TaskAttachmentPagingAPIProviding: Sendable {
    func getAttachmentPage(workspaceID: Int, taskID: Int, page: BoardPageRequest) async throws -> CollectionPageResponse<TaskAttachment>
}

extension TaskAttachmentPagingAPIProviding {
    func getAttachmentPage(workspaceID: Int, taskID: Int, page: BoardPageRequest) async throws -> CollectionPageResponse<TaskAttachment> {
        throw APIError.requestFailed(501, "Bounded attachments are unavailable. Refresh after updating Kanban.")
    }
}

extension KanbanAPIClient {
    func getAttachmentPage(workspaceID: Int, taskID: Int, page: BoardPageRequest) async throws -> CollectionPageResponse<TaskAttachment> {
        guard workspaceID > 0, taskID > 0, page.pageSize <= 50 else {
            throw APIError.requestFailed(400, "This attachment position is unavailable.")
        }
        let query = try page.query(anchorName: "anchorAttachmentId", beforeName: "beforeAttachmentId")
        let result: CollectionPageResponse<TaskAttachment> = try await readOwnedResponse(
            "api/v1/workspaces/\(workspaceID)/tasks/\(taskID)/attachments", query: query,
            requiredCapabilities: ["task-attachments", "task-attachment-anchors", "task-attachment-before-anchors"])
        try TaskAttachmentCatalogViewport.validate(result, page: page, workspaceID: workspaceID, taskID: taskID)
        return result
    }
}
