import Foundation

/// Presentation-only reconciliation of a retained projection with confirmed local deletions.
/// Never rewrites the server projection, cursor, or authoritative summary.
nonisolated struct SchedulerVisibleSnapshot {
    let items: [SchedulerOccurrence]
    let totalCount: Int
    let dayCountsAreStale: Bool

    init(items: [SchedulerOccurrence], totalCount: Int,
         knownDeletedOccurrenceIDs: Set<Int> = [],
         isDeleted: (Int, Int) -> Bool) {
        self.items = items.filter { !isDeleted($0.taskId, $0.workspaceId) }
        let removedIDs = Set(items.filter { isDeleted($0.taskId, $0.workspaceId) }.map(\.id))
            .union(knownDeletedOccurrenceIDs)
        let removed = removedIDs.count
        self.totalCount = max(0, totalCount - removed)
        // A paged window cannot establish the server's complete per-day attribution
        // (including unloaded recurring/multi-day occurrences). Do not guess it.
        dayCountsAreStale = removed > 0
    }
}
