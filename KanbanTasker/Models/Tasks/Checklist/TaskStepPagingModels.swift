import Foundation

nonisolated struct TaskStepPageCounts: Decodable, Sendable {
    let completedCount: Int
}

nonisolated struct TaskStepPage: Decodable, Sendable {
    let items: [TaskStep]
    let nextCursor: String?
    let collectionVersion: String
    let totalCount: Int?
    let isAnchoredWindow: Bool?
    let stepCounts: TaskStepPageCounts?

    var windowPage: CollectionPageResponse<TaskStep> {
        CollectionPageResponse(items: items, nextCursor: nextCursor, collectionVersion: collectionVersion,
            totalCount: totalCount, isAnchoredWindow: isAnchoredWindow)
    }
}

nonisolated struct TaskStepAppendRequest: Encodable, Sendable {
    let title: String
    let collectionVersion: String
}

nonisolated struct TaskStepAppendReceipt: Decodable, Sendable {
    let step: TaskStep
    let collectionVersion: String
}

nonisolated struct TaskStepPositionRequest: Encodable, Sendable {
    let collectionVersion: String
    var beforeStepId: Int? = nil
    var afterStepId: Int? = nil
    var direction: Int? = nil
}
