import Foundation

enum ColumnOrderDiscardRequest: Equatable {
    case closeSheet
    case resetOrder
}

nonisolated enum ColumnOrderDismissalPolicy {
    enum Decision: Equatable {
        case dismiss
        case confirmDiscard
        case blocked
    }

    static func hasDraft(isLoaded: Bool, currentIDs: [Int]?, desiredIDs: [Int]) -> Bool {
        guard isLoaded, let currentIDs else { return false }
        return currentIDs != desiredIDs
    }

    static func decision(hasDraft: Bool, isSaving: Bool) -> Decision {
        if isSaving { return .blocked }
        return hasDraft ? .confirmDiscard : .dismiss
    }
}
