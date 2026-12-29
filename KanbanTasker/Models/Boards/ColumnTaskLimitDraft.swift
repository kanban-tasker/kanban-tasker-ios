import Foundation

/// Preserve saved positive values; ten is only a new limit's initial suggestion.
nonisolated struct ColumnTaskLimitDraft: Equatable, Sendable {
    var hasTaskLimit: Bool
    var limit: Int

    init(savedLimit: Int) {
        hasTaskLimit = savedLimit > 0
        limit = hasTaskLimit ? savedLimit : 10
    }

    var savedLimit: Int { hasTaskLimit ? limit : 0 }
}
