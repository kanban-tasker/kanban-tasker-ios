import Foundation

struct TaskStepCompletionRequest: Encodable, Sendable {
    let isComplete: Bool
}

struct TaskStepTitleRequest: Encodable, Sendable {
    let title: String
    let expectedTitle: String
}

extension KanbanAPIClient {
    func setStepCompletion(workspaceID: Int, taskID: Int, stepID: Int, isComplete: Bool) async throws -> TaskStep {
        try await mutateStepField(workspaceID: workspaceID, taskID: taskID, stepID: stepID,
            field: "completion", body: TaskStepCompletionRequest(isComplete: isComplete))
    }

    func renameStep(workspaceID: Int, taskID: Int, stepID: Int, title: String, expectedTitle: String) async throws -> TaskStep {
        guard !title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              title.utf16.count <= 500, expectedTitle.utf16.count <= 500 else {
            throw APIError.requestFailed(400, "A checklist title of up to 500 characters is required.")
        }

        return try await mutateStepField(workspaceID: workspaceID, taskID: taskID, stepID: stepID,
            field: "title", body: TaskStepTitleRequest(title: title, expectedTitle: expectedTitle))
    }

    private func mutateStepField(workspaceID: Int, taskID: Int, stepID: Int,
                                 field: String, body: any Encodable) async throws -> TaskStep {
        guard workspaceID > 0, taskID > 0, stepID > 0 else {
            throw APIError.requestFailed(400, "Invalid checklist entry.")
        }

        let saved: TaskStep = try await readOwnedResponse(
            "api/v1/workspaces/\(workspaceID)/tasks/\(taskID)/steps/\(stepID)/\(field)", query: [],
            requiredCapabilities: ["task-step-field-mutations-v1"], method: "PATCH", body: body)
        guard saved.id == stepID, saved.taskId == taskID else {
            throw APIError.requestFailed(502, "The saved checklist item could not be confirmed.")
        }

        return saved
    }
}
