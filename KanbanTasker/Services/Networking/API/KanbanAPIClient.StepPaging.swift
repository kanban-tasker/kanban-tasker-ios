import Foundation

protocol TaskStepPagingAPIProviding: Sendable {
    func setStepCompletion(workspaceID: Int, taskID: Int, stepID: Int, isComplete: Bool) async throws -> TaskStep
    func renameStep(workspaceID: Int, taskID: Int, stepID: Int, title: String, expectedTitle: String) async throws -> TaskStep
    func getStepPage(workspaceID: Int, taskID: Int, page: BoardPageRequest) async throws -> TaskStepPage
    func getStep(workspaceID: Int, taskID: Int, stepID: Int) async throws -> TaskStep
    func appendStep(workspaceID: Int, taskID: Int, request: TaskStepAppendRequest) async throws -> TaskStepAppendReceipt
    func positionStep(workspaceID: Int, taskID: Int, stepID: Int, request: TaskStepPositionRequest) async throws -> TaskStepAppendReceipt
}

extension TaskStepPagingAPIProviding {
    func setStepCompletion(workspaceID: Int, taskID: Int, stepID: Int, isComplete: Bool) async throws -> TaskStep {
        throw APIError.requestFailed(501, "Safe checklist updates require an updated Kanban service.")
    }

    func renameStep(workspaceID: Int, taskID: Int, stepID: Int, title: String, expectedTitle: String) async throws -> TaskStep {
        throw APIError.requestFailed(501, "Safe checklist updates require an updated Kanban service.")
    }

    func getStepPage(workspaceID: Int, taskID: Int, page: BoardPageRequest) async throws -> TaskStepPage {
        throw APIError.requestFailed(501, "Bounded checklists are unavailable. Refresh after updating Kanban.")
    }
    func getStep(workspaceID: Int, taskID: Int, stepID: Int) async throws -> TaskStep {
        throw APIError.requestFailed(501, "Exact checklist entries are unavailable.")
    }
    func appendStep(workspaceID: Int, taskID: Int, request: TaskStepAppendRequest) async throws -> TaskStepAppendReceipt {
        throw APIError.requestFailed(501, "Checklist append is unavailable.")
    }
    func positionStep(workspaceID: Int, taskID: Int, stepID: Int, request: TaskStepPositionRequest) async throws -> TaskStepAppendReceipt {
        throw APIError.requestFailed(501, "Bounded checklist ordering is unavailable.")
    }
}

extension KanbanAPIClient {
    func positionStep(workspaceID: Int, taskID: Int, stepID: Int, request: TaskStepPositionRequest) async throws -> TaskStepAppendReceipt {
        guard workspaceID > 0, taskID > 0, stepID > 0, !request.collectionVersion.isEmpty,
              request.direction.map({ [-1, 1].contains($0) && request.beforeStepId == nil && request.afterStepId == nil }) ?? true,
              request.beforeStepId.map({ $0 > 0 && $0 != stepID }) ?? true,
              request.afterStepId.map({ $0 > 0 && $0 != stepID }) ?? true,
              request.beforeStepId == nil || request.beforeStepId != request.afterStepId else {
            throw APIError.requestFailed(400, "This checklist position is unavailable.")
        }
        let result: TaskStepAppendReceipt = try await readOwnedResponse(
            "api/v1/workspaces/\(workspaceID)/tasks/\(taskID)/steps/\(stepID)/position", query: [],
            requiredCapabilities: ["task-step-position"], method: "POST", body: request)
        guard result.step.id == stepID, result.step.taskId == taskID, !result.collectionVersion.isEmpty else {
            throw APIError.requestFailed(502, "The saved checklist position could not be confirmed.")
        }
        return result
    }
    func getStepPage(workspaceID: Int, taskID: Int, page: BoardPageRequest) async throws -> TaskStepPage {
        guard workspaceID > 0, taskID > 0, page.pageSize <= 50 else {
            throw APIError.requestFailed(400, "This checklist position is unavailable.")
        }
        let result: TaskStepPage = try await readOwnedResponse(
            "api/v1/workspaces/\(workspaceID)/tasks/\(taskID)/steps",
            query: page.query(anchorName: "anchorStepId", beforeName: "beforeStepId"),
            requiredCapabilities: ["task-steps", "task-step-anchors", "task-step-before-anchors", "task-step-counts"])
        try TaskStepCatalogViewport.validate(result, page: page, taskID: taskID)
        return result
    }

    func getStep(workspaceID: Int, taskID: Int, stepID: Int) async throws -> TaskStep {
        guard workspaceID > 0, taskID > 0, stepID > 0 else { throw APIError.requestFailed(400, "Invalid checklist entry.") }
        let result: TaskStep = try await readOwnedResponse(
            "api/v1/workspaces/\(workspaceID)/tasks/\(taskID)/steps/\(stepID)", query: [],
            requiredCapabilities: ["task-steps"])
        guard result.id == stepID, result.taskId == taskID else { throw APIError.requestFailed(502, "Checklist identity could not be confirmed.") }
        return result
    }

    func appendStep(workspaceID: Int, taskID: Int, request: TaskStepAppendRequest) async throws -> TaskStepAppendReceipt {
        guard workspaceID > 0, taskID > 0, !request.title.isEmpty, request.title.utf16.count <= 500,
              !request.collectionVersion.isEmpty else { throw APIError.requestFailed(400, "A checklist title and current revision are required.") }
        let result: TaskStepAppendReceipt = try await readOwnedResponse(
            "api/v1/workspaces/\(workspaceID)/tasks/\(taskID)/steps/append", query: [],
            requiredCapabilities: ["step-append"], method: "POST", body: request)
        guard result.step.id > 0, result.step.taskId == taskID, !result.collectionVersion.isEmpty else {
            throw APIError.requestFailed(502, "The saved checklist identity could not be confirmed.")
        }
        return result
    }
}
