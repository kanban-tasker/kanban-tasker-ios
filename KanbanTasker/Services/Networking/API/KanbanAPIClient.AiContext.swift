import Foundation

protocol AiWorkspaceContextAPIProviding: Sendable {
    func getAiWorkspaceContext(workspaceID: Int, boardID: Int?) async throws -> AiWorkspaceContext
}

extension AiWorkspaceContextAPIProviding {
    func getAiWorkspaceContext(workspaceID: Int, boardID: Int?) async throws -> AiWorkspaceContext {
        throw APIError.requestFailed(501, "Bounded Kora context is unavailable. Refresh after updating Kanban.")
    }
}

extension KanbanAPIClient {
    func getAiWorkspaceContext(workspaceID: Int, boardID: Int?) async throws -> AiWorkspaceContext {
        guard workspaceID > 0, boardID.map({ $0 > 0 }) ?? true else {
            throw APIError.requestFailed(400, "This Kora workspace selection is unavailable.")
        }
        var query = [URLQueryItem(name: "profile", value: "ios-v1")]
        if let boardID { query.append(URLQueryItem(name: "boardId", value: String(boardID))) }
        let result: AiWorkspaceContext = try await readOwnedResponse(
            "api/v1/workspaces/\(workspaceID)/ai/workspace-context", query: query,
            requiredCapabilities: ["ai-workspace-context-ios-v1"])
        try result.validate(workspaceID: workspaceID, boardID: boardID)
        return result
    }
}
