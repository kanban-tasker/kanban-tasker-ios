import Foundation
import Observation

/// Stable logical column slots outlive bounded header/task windows.
nonisolated struct BoardColumnLayoutIdentity: Identifiable, Equatable, Sendable {
    let id: Int
    let position: Int
    let name: String
    let taskCount: Int
    var colorHex: String = "#0C66E4"
}

/// One board surface: bounded reads/windows and a local-first move queue.
/// Other workspace consumers have independent ownership and are not used as its data source.
@MainActor
@Observable
final class BoardViewport {
    // Keep teardown off the early-iOS-26 isolated-deinit runtime path (swift#88036).
    // Cancellation and authority retirement remain explicit lifecycle operations.
    nonisolated deinit {}
    private(set) var columns: [BoardColumnCollectionItem] = []
    private(set) var layoutColumns: [BoardColumnLayoutIdentity] = []
    var visibleColumnID: Int?
    private(set) var taskWindows: [Int: BoardTaskWindow] = [:]
    private(set) var matchedTaskCount = 0
    private(set) var isLoading = false {
        didSet { scheduleTagMetadataRefresh() }
    }
    private(set) var errorMessage: String?
    // A successful recovery read must not erase the rejected write's outcome.
    private(set) var moveConflictNotice: String?
    private(set) var hasEarlier = false
    private(set) var hasMore = false
    var isSaving: Bool { !pendingMoves.isEmpty }
    var hasPendingMoveWork: Bool { moveTask != nil }
    private var checklistReconciliations = 0
    var isForegroundLoading: Bool { isLoading && checklistReconciliations == 0 }

    /// A checklist receipt can advance the board's ordering revision. Revalidate
    /// the bounded windows before admitting another move, retaining their rows.
    /// This is background reconciliation, not a user-requested toolbar refresh.
    func reconcileChecklistMutation() async {
        guard !isClosed, !Task.isCancelled else { return }
        checklistReconciliations += 1
        defer { checklistReconciliations -= 1 }
        await refresh()
    }

    @ObservationIgnored private let readColumns: (BoardPageRequest) async throws -> BoardColumnPage
    @ObservationIgnored private let makeTaskWindow: (Int) -> BoardTaskWindow
    @ObservationIgnored private let persistMove: (Int, MoveTaskRequest) async throws -> MoveTaskResult
    @ObservationIgnored private let onDeparture: (BoardViewport) -> Void
    @ObservationIgnored private var nextCursor: String?
    @ObservationIgnored private var forwardAnchorID: Int?
    @ObservationIgnored private var collectionVersion: String?
    @ObservationIgnored private var generation = UUID()
    @ObservationIgnored private var isClosed = false
    @ObservationIgnored private var requestedRefresh = 0
    @ObservationIgnored private var completedRefresh = 0
    @ObservationIgnored private var centeredRefresh: (request: Int, columnID: Int)?
    @ObservationIgnored private var moveTask: Task<Void, Never>?
    @ObservationIgnored private var isReplacingColumns = false
    @ObservationIgnored private let continuousScrolling: Bool
    @ObservationIgnored private var dormantWindows: [Int: BoardTaskWindow] = [:]
    @ObservationIgnored private var warmColumns: [(id: Int, date: Date)] = []
    @ObservationIgnored private let now: () -> Date
    @ObservationIgnored private var visibleColumnIDs: Set<Int> = []
    @ObservationIgnored private var prefetchColumnIDs: Set<Int> = []
    // A phone drag can outlive its source column's lazy view. Keep that one
    // window within the ordinary budget until the native session ends.
    @ObservationIgnored var phoneDragSourceColumnID: Int?
    // Bounded, width-aware working set plus three recent reversal windows.
    // Each task window independently retains at most 300 DTOs.
    private let maximumActiveWindows = 9
    private let maximumWarmWindows = 3
    private let warmLifetime: TimeInterval = 30
    var retainedTaskWindowCount: Int { taskWindows.count + warmColumns.count }
    private enum ColumnRead { case replace, append, prepend, hydrate }
    private var pendingMoves: [MoveIntent] = [] {
        didSet { scheduleTagMetadataRefresh() }
    }
    @ObservationIgnored private var pendingTagMetadataRefresh = false
    @ObservationIgnored private var tagMetadataRefreshTask: Task<Void, Never>?

    private struct MoveIntent {
        let id: String
        let task: KanbanTask
        let sourceColumnID: Int
        let destinationColumnID: Int
        let beforeID: Int?
        let deferredReadRevision: String?
    }

    init(readColumns: @escaping (BoardPageRequest) async throws -> BoardColumnPage,
         makeTaskWindow: @escaping (Int) -> BoardTaskWindow,
         persistMove: @escaping (Int, MoveTaskRequest) async throws -> MoveTaskResult,
         continuousScrolling: Bool = false,
         onDeparture: @escaping (BoardViewport) -> Void = { $0.close() },
         now: @escaping () -> Date = Date.init) {
        self.readColumns = readColumns
        self.makeTaskWindow = makeTaskWindow
        self.persistMove = persistMove
        self.continuousScrolling = continuousScrolling
        self.onDeparture = onDeparture
        self.now = now
    }

    func leavePresentation() {
        onDeparture(self)
    }

    func dismissMoveConflictNotice() {
        moveConflictNotice = nil
    }

    func close() {
        isClosed = true
        pendingTagMetadataRefresh = false
        tagMetadataRefreshTask?.cancel()
        tagMetadataRefreshTask = nil
        generation = UUID()
        taskWindows.values.forEach { $0.close() }
        dormantWindows.values.forEach { $0.close() }
        dormantWindows = [:]
        warmColumns = []
        taskWindows = [:]
        columns = []
        layoutColumns = []
        visibleColumnID = nil
        visibleColumnIDs = []
        prefetchColumnIDs = []
        pendingMoves = []
        collectionVersion = nil
        matchedTaskCount = 0
        hasEarlier = false
        hasMore = false
        nextCursor = nil
        forwardAnchorID = nil
        errorMessage = nil
        moveConflictNotice = nil
        isLoading = false
    }

    func refresh(centeredColumnID: Int? = nil) async {
        guard !isClosed, !Task.isCancelled else { return }
        requestedRefresh += 1
        let request = requestedRefresh

        // Coalesced reads share the latest explicit bookmark, even if a
        // background refresh without a bookmark starts the shared read.
        if let centeredColumnID { centeredRefresh = (request, centeredColumnID) }
        defer {
            if centeredRefresh?.request == request { centeredRefresh = nil }
        }

        // An older response cannot cover a newer edit. Requests waiting behind
        // the same work can share one read started after all of them.
        while !isClosed, !Task.isCancelled, completedRefresh < request {
            if let moveTask {
                await moveTask.value
            } else if hasActiveReads {
                let reading = Observations { self.hasActiveReads }
                for await busy in reading {
                    if !busy || isClosed || Task.isCancelled { break }
                }
            } else {
                let covers = requestedRefresh
                let centeredID = centeredRefresh?.columnID
                centeredRefresh = nil
                await reloadColumnsNow(centeredColumnID: centeredID)
                if !Task.isCancelled { completedRefresh = max(completedRefresh, covers) }
                return
            }
        }
    }

    private func reloadColumnsNow(centeredColumnID: Int? = nil) async {
        retireWarmTagMetadata()
        defer { retireWarmTagMetadata() }

        let anchor = continuousScrolling ? (centeredColumnID ?? visibleColumnID) : (hasEarlier ? columns.first?.id : nil)
        await loadColumns(BoardPageRequest(pageSize: 5, anchorID: anchor), centeredRefreshID: centeredColumnID)
    }

    /// Lets presentation capture its current scroll bookmark after the wait,
    /// rather than restoring a bookmark from before the user's latest scroll.
    func waitForPendingMoves() async -> Bool {
        while let moveTask {
            await moveTask.value
            guard !isClosed, !Task.isCancelled else { return false }
        }
        return !isClosed && !Task.isCancelled
    }

    /// Visibility callbacks and drag completion share the same save barrier.
    /// Recheck presentation ownership after waiting: a new drag or replacement
    /// window must not inherit work queued by the previous gesture.
    func continueTasks(in columnID: Int, while isCurrent: () -> Bool = { true }) async {
        guard isCurrent(), let window = taskWindows[columnID],
              await waitForPendingMoves(), isCurrent(),
              taskWindows[columnID] === window else { return }
        await window.continueAtViewport()
    }

    /// Catalog acknowledgements must survive an overlapping load or queued move.
    func refreshTagMetadata() async {
        guard !isClosed else { return }
        retireWarmTagMetadata()
        pendingTagMetadataRefresh = true
        scheduleTagMetadataRefresh()
        await tagMetadataRefreshTask?.value
    }

    private func scheduleTagMetadataRefresh() {
        guard !isClosed, pendingTagMetadataRefresh, !isLoading, !isSaving,
              tagMetadataRefreshTask == nil else { return }
        tagMetadataRefreshTask = Task { [weak self] in
            guard let self, !Task.isCancelled, !self.isClosed else { return }
            guard !self.isLoading, !self.isSaving else {
                self.tagMetadataRefreshTask = nil
                return
            }
            self.pendingTagMetadataRefresh = false
            await self.refresh()
            self.retireWarmTagMetadata()
            self.tagMetadataRefreshTask = nil
            self.scheduleTagMetadataRefresh()
        }
    }

    private func retireWarmTagMetadata() {
        for entry in warmColumns {
            dormantWindows[entry.id]?.suspend()
        }
        warmColumns = []
    }

    func nextColumns() async {
        guard hasMore else { return }
        let anchor = nextCursor == nil ? (continuousScrolling ? layoutColumns.last?.id : columns.last?.id) : forwardAnchorID
        await loadColumns(BoardPageRequest(pageSize: 5, cursor: nextCursor, anchorID: anchor),
                          excludingID: nextCursor == nil ? anchor : nil,
                          direction: continuousScrolling ? .append : .replace)
    }

    func previousColumns() async {
        guard hasEarlier, let first = continuousScrolling ? layoutColumns.first?.id : columns.first?.id else { return }
        await loadColumns(BoardPageRequest(pageSize: 5, beforeID: first),
                          direction: continuousScrolling ? .prepend : .replace)
    }

    /// Visibility, not appearance of prefetched lazy views, owns continuation.
    /// Never resume an unchanged failed cursor automatically.
    func continueAtVisibleColumns(_ ids: Set<Int>, prefetchIDs: Set<Int> = []) async {
        visibleColumnIDs = ids
        prefetchColumnIDs = prefetchIDs
        let visible = layoutColumns.filter { ids.contains($0.id) }
        guard let first = visible.first else { return }
        await continueAtColumn(first.id)
        guard !isClosed, !isLoading, !isSaving, errorMessage == nil,
              let last = visible.last,
              let index = layoutColumns.firstIndex(where: { $0.id == last.id }) else { return }
        // Short/empty compact sections can all fit on screen. The trailing
        // visible edge must prefetch even when the leading edge cannot advance.
        if index >= layoutColumns.count - 3 && hasMore { await nextColumns() }
    }

    func continueAtColumn(_ id: Int) async {
        guard continuousScrolling, !isClosed, layoutColumns.contains(where: { $0.id == id }) else { return }
        if !visibleColumnIDs.contains(id) {
            visibleColumnIDs = []
            prefetchColumnIDs = []
        }
        visibleColumnID = id
        guard !isLoading, !isSaving, errorMessage == nil else { return }
        if !desiredTaskIDs.isSubset(of: Set(columns.map(\.id))) {
            // A cached leading header does not prove the remaining visible
            // columns are cached. Prefetch/eviction may leave a hole farther
            // along the same viewport. Hydrate the complete desired window.
            // Up to nine nearby windows may span two five-header pages. Seek
            // only missing real IDs; never drain the board or retry no progress.
            for _ in 0..<2 {
                let missing = desiredTaskIDs.subtracting(Set(columns.map(\.id)))
                guard let anchor = layoutColumns.first(where: { missing.contains($0.id) })?.id else { break }
                await loadColumns(BoardPageRequest(pageSize: 5, anchorID: anchor), direction: .hydrate)
                guard !isClosed, errorMessage == nil, !Task.isCancelled else { return }
                let remaining = desiredTaskIDs.subtracting(Set(columns.map(\.id)))
                if !remaining.isEmpty && remaining == missing {
                    errorMessage = "This board could not load more columns. Try refreshing."
                    return
                }
            }
        } else if needsTaskWindows {
            let owner = generation
            isLoading = true
            await prepareTaskWindows()
            guard generation == owner else { return }
            isLoading = false
        }
        guard !isClosed, !isLoading, !isSaving, errorMessage == nil,
              let current = visibleColumnID,
              let index = layoutColumns.firstIndex(where: { $0.id == current }) else { return }
        if index >= layoutColumns.count - 3 && hasMore {
            await nextColumns()
        } else if index < 2 && hasEarlier {
            await previousColumns()
        }
    }

    /// Lifting a finger ends the gesture, not an already accepted drop. Keep
    /// its two windows and headers available while prefetch finishes. Only
    /// the first intent can be admitted during a read; later ones are queued.
    private var pinnedColumnIDs: Set<Int> {
        var ids = Set<Int>()
        if let phoneDragSourceColumnID { ids.insert(phoneDragSourceColumnID) }
        if let intent = pendingMoves.first, intent.deferredReadRevision != nil {
            ids.insert(intent.sourceColumnID)
            ids.insert(intent.destinationColumnID)
        }
        return ids
    }

    private var desiredTaskIDs: Set<Int> {
        guard !layoutColumns.isEmpty else { return [] }
        let focus = layoutColumns.firstIndex { $0.id == visibleColumnID } ?? 0
        let visible = layoutColumns.indices.filter { visibleColumnIDs.contains(layoutColumns[$0].id) }
        let visibleFirst = visible.first ?? focus
        let visibleLast = visible.last ?? focus
        // Nearby compact sections can prepare before crossing the screen edge,
        // without changing the genuinely visible refresh/restoration anchor.
        // Cap anticipation at two neighbors in each direction, even for tiny
        // empty sections or stale geometry callbacks far outside this viewport.
        let pinned = pinnedColumnIDs
        let budget = maximumActiveWindows - pinned.count
        let spare = max(0, budget - (visibleLast - visibleFirst + 1))
        let leadingAllowance = min(2, spare / 2)
        let trailingAllowance = min(2, spare - leadingAllowance)
        let near = layoutColumns.indices.filter {
            prefetchColumnIDs.contains(layoutColumns[$0].id)
                && $0 >= visibleFirst - leadingAllowance && $0 <= visibleLast + trailingAllowance
        }
        let first = min(visibleFirst, near.first ?? visibleFirst)
        let last = max(visibleLast, near.last ?? visibleLast)
        let count = min(budget, max(5, last - first + 3))
        let leadingBuffer = last - first + 1 < count ? 1 : 0
        let start = max(0, min(first - leadingBuffer, layoutColumns.count - count))
        let desired = Set(layoutColumns.dropFirst(start).prefix(count).map(\.id))
        // Do not churn the working set for a few pixels of back-and-forth motion.
        let owned = Set(taskWindows.keys)
        let nearby = Set(layoutColumns[max(0, first - 1)...min(layoutColumns.count - 1, last + 1)].map(\.id))
        if !pinned.isEmpty { return desired.union(pinned) }
        return owned.count <= maximumActiveWindows && nearby.isSubset(of: owned) ? owned : desired
    }

    private var needsTaskWindows: Bool {
        let available = Set(columns.map(\.id)).intersection(desiredTaskIDs)
        return Set(taskWindows.keys) != available || taskWindows.values.contains {
            $0.errorMessage == nil && $0.collectionVersion != collectionVersion
        }
    }

    private func loadColumns(_ request: BoardPageRequest, excludingID: Int? = nil,
                             recoveringCommittedMove: Bool = false,
                             direction: ColumnRead = .replace, centeredRefreshID: Int? = nil) async {
        guard !isClosed, !isLoading, !isSaving || recoveringCommittedMove else { return }
        let owner = generation
        isReplacingColumns = direction == .replace
        isLoading = true
        defer {
            if generation == owner {
                isReplacingColumns = false
                isLoading = false
            }
        }
        do {
            var acceptedRequest = request
            var recoveredMissingAnchor = false
            var page: BoardColumnPage
            do {
                page = try await readColumns(request)
            } catch let error as APIError where continuousScrolling &&
                error.statusCode == 409 && error.problemCode == "paging_collection_changed" {
                // One read-only revision recovery, never replay a move or loop.
                try Task.checkCancellation()
                guard generation == owner else { return }
                acceptedRequest = BoardPageRequest(pageSize: 5, anchorID: centeredRefreshID ?? visibleColumnID)
                page = try await readColumns(acceptedRequest)
            } catch let error as APIError where continuousScrolling && request.anchorID != nil &&
                error.statusCode == 404 && error.problemCode == "paging_resource_not_found" {
                try Task.checkCancellation()
                guard generation == owner else { return }
                acceptedRequest = BoardPageRequest(pageSize: 5)
                recoveredMissingAnchor = true
                page = try await readColumns(acceptedRequest)
            }
            try Task.checkCancellation()
            guard generation == owner else { return }
            let rows = page.items.filter { $0.id != excludingID }
            guard page.items.count <= 5, Set(page.items.map(\.id)).count == page.items.count,
                  !page.collectionVersion.isEmpty else {
                throw APIError.requestFailed(502, "This board page is unavailable.")
            }
            if direction == .hydrate, let anchor = acceptedRequest.anchorID,
               !page.items.contains(where: { $0.id == anchor }) {
                // An inclusive seek that omits its anchor cannot hydrate that
                // slot. Do not let geometry callbacks retry it indefinitely.
                throw APIError.requestFailed(502, "This board page is unavailable.")
            }
            if rows.isEmpty && request.beforeID != nil { hasEarlier = false; return }
            if continuousScrolling {
                let changed = collectionVersion != nil && collectionVersion != page.collectionVersion
                if changed || recoveredMissingAnchor || (direction == .replace && acceptedRequest.anchorID == nil) { layoutColumns = [] }
                let resettingLayout = layoutColumns.isEmpty
                if changed || recoveredMissingAnchor {
                    columns = []
                    dormantWindows.values.forEach { $0.close() }
                    dormantWindows = [:]
                    warmColumns = []
                }
                var headers = Dictionary(uniqueKeysWithValues: columns.map { ($0.id, $0) })
                var slots = Dictionary(uniqueKeysWithValues: layoutColumns.map { ($0.id, $0) })
                for row in rows {
                    headers[row.id] = row
                    slots[row.id] = BoardColumnLayoutIdentity(id: row.id, position: row.position,
                        name: row.name, taskCount: row.taskCount, colorHex: row.colorHex)
                }
                layoutColumns = slots.values.sorted { ($0.position, $0.id) < ($1.position, $1.id) }
                columns = headers.values.sorted { ($0.position, $0.id) < ($1.position, $1.id) }
                if visibleColumnID == nil || !layoutColumns.contains(where: { $0.id == visibleColumnID }) {
                    visibleColumnID = rows.first?.id
                }
                collectionVersion = page.collectionVersion
                matchedTaskCount = page.boardColumnCounts?.matchedTaskCount ?? matchedTaskCount
                errorMessage = nil
                if direction == .prepend {
                    hasEarlier = page.nextCursor != nil
                } else if direction == .append || resettingLayout ||
                            (direction == .replace && rows.last?.id == layoutColumns.last?.id) {
                    hasMore = page.nextCursor != nil
                    nextCursor = page.nextCursor
                    forwardAnchorID = acceptedRequest.anchorID
                    if resettingLayout { hasEarlier = page.isAnchoredWindow == true }
                }
                trimHeaders()
                await prepareTaskWindows(refreshExisting: direction == .replace || changed)
                return
            }
            // A header refresh must not discard useful task rows before its
            // follow-up reads succeed. Reuse windows for the same effective IDs;
            // each window reconciles its revision and handles denial itself.
            let previousWindows = taskWindows
            let retainedIDs = Set(rows.map(\.id))
            for (id, window) in previousWindows where !retainedIDs.contains(id) {
                window.close()
            }
            columns = rows
            taskWindows = Dictionary(uniqueKeysWithValues: rows.map {
                ($0.id, previousWindows[$0.id] ?? makeTaskWindow($0.id))
            })
            collectionVersion = page.collectionVersion
            matchedTaskCount = page.boardColumnCounts?.matchedTaskCount ?? matchedTaskCount
            errorMessage = nil
            if request.beforeID != nil {
                hasEarlier = page.nextCursor != nil
                hasMore = true
                nextCursor = nil
                forwardAnchorID = nil
            } else {
                hasEarlier = page.isAnchoredWindow == true || request.cursor != nil
                hasMore = page.nextCursor != nil
                nextCursor = page.nextCursor
                forwardAnchorID = request.anchorID
            }
            // Keep the initial read fanout bounded too; cancellation/close fences
            // stop a superseded board from starting the next column read.
            for column in rows {
                guard generation == owner, !Task.isCancelled else { return }
                if column.taskCount == 0, taskWindows[column.id]?.errorMessage == nil {
                    taskWindows[column.id]?.replaceWithEmptyColumn(collectionVersion: page.collectionVersion)
                } else {
                    await taskWindows[column.id]?.refresh()
                }
            }
        } catch is CancellationError {
        } catch {
            guard generation == owner else { return }
            recordFailure(error)
        }
    }

    private func trimHeaders() {
        let focus = layoutColumns.firstIndex { $0.id == visibleColumnID } ?? 0
        // Fifteen small editable headers; at most nine active task windows. Logical
        // slot names/counts/positions are not task DTOs or relationship graphs.
        let pinned = pinnedColumnIDs
        let budget = 15 - pinned.count
        let start = max(0, min(focus - 5, layoutColumns.count - budget))
        let retained = Set(layoutColumns.dropFirst(start).prefix(budget).map(\.id))
        columns.removeAll { !retained.contains($0.id) && !pinned.contains($0.id) }
    }

    private func prepareTaskWindows(refreshExisting: Bool = false) async {
        let owner = generation
        let ids = desiredTaskIDs
        var reads: [(BoardTaskWindow, Bool, String?)] = []
        retireExpiredWarmWindows()
        for id in taskWindows.keys.sorted() where !ids.contains(id) {
            if let window = taskWindows.removeValue(forKey: id) {
                if continuousScrolling && window.park() {
                    warmColumns.append((id, now()))
                } else { window.suspend() }
                dormantWindows[id] = window
            }
        }
        for column in columns where ids.contains(column.id) {
            guard generation == owner, !Task.isCancelled else { return }
            let existing = taskWindows[column.id]
            let archived = dormantWindows.removeValue(forKey: column.id)
            let warm = warmColumns.first { $0.id == column.id }
            warmColumns.removeAll { $0.id == column.id }
            let window = existing ?? archived ?? makeTaskWindow(column.id)
            taskWindows[column.id] = window
            if existing == nil || refreshExisting || window.collectionVersion != collectionVersion {
                if column.taskCount == 0, window.errorMessage == nil, let collectionVersion {
                    window.replaceWithEmptyColumn(collectionVersion: collectionVersion)
                } else {
                    let reusableRevision = !refreshExisting && warm != nil ? collectionVersion : nil
                    reads.append((window, archived != nil, reusableRevision))
                }
            }
        }
        while warmColumns.count > maximumWarmWindows {
            dormantWindows[warmColumns.removeFirst().id]?.suspend()
        }
        // Publish all bounded owned windows before awaiting I/O. Two structured
        // reads overlap latency without unbounded fanout or retaining more DTOs.
        for start in stride(from: 0, to: reads.count, by: 2) {
            guard generation == owner, !Task.isCancelled else { return }
            let first = reads[start]
            if start + 1 < reads.count {
                let second = reads[start + 1]
                async let left: Void = prepareTaskWindow(first.0, resuming: first.1, revision: first.2)
                async let right: Void = prepareTaskWindow(second.0, resuming: second.1, revision: second.2)
                _ = await (left, right)
            } else {
                await prepareTaskWindow(first.0, resuming: first.1, revision: first.2)
            }
        }
    }

    private func retireExpiredWarmWindows() {
        let expired = warmColumns.filter { now().timeIntervalSince($0.date) >= warmLifetime }
        expired.forEach { dormantWindows[$0.id]?.suspend() }
        warmColumns.removeAll { entry in expired.contains { $0.id == entry.id } }
    }

    private func prepareTaskWindow(_ window: BoardTaskWindow, resuming: Bool, revision: String?) async {
        guard !Task.isCancelled, !isClosed else { return }
        if resuming { await window.resume(reusingRevision: revision) }
        else { await window.refresh() }
    }

    func items(in columnID: Int) -> [KanbanTask] {
        var rows = taskWindows[columnID]?.presentationItems ?? []
        for intent in pendingMoves {
            rows.removeAll { $0.id == intent.task.id }
            guard intent.destinationColumnID == columnID,
                  let destination = columns.first(where: { $0.id == columnID }) else { continue }
            var task = intent.task
            task.category = destination.name
            task.columnName = destination.name
            let insertion = intent.beforeID.flatMap { id in rows.firstIndex { $0.id == id } } ?? rows.count
            rows.insert(task, at: insertion)
        }
        return rows
    }

    func task(id: Int) -> KanbanTask? {
        for column in columns {
            if let task = items(in: column.id).first(where: { $0.id == id }) { return task }
        }
        return nil
    }

    func count(in columnID: Int) -> Int {
        let base = columns.first(where: { $0.id == columnID })?.taskCount
            ?? layoutColumns.first(where: { $0.id == columnID })?.taskCount ?? 0
        return max(0, pendingMoves.reduce(base) { count, move in
            count + (move.destinationColumnID == columnID ? 1 : 0) - (move.sourceColumnID == columnID ? 1 : 0)
        })
    }

    func hasAuthoritativeEmptyColumn(_ columnID: Int) -> Bool {
        !isClosed && collectionVersion != nil && errorMessage == nil
            && (layoutColumns.contains(where: { $0.id == columnID }) || columns.contains(where: { $0.id == columnID }))
            && count(in: columnID) == 0 && items(in: columnID).isEmpty
    }

    private var hasActiveReads: Bool {
        isLoading || taskWindows.values.contains { $0.isLoading }
    }

    /// Only a pinned phone drag can be admitted during unrelated prefetch.
    /// Never admit from a loading source, into a loading target or across a full refresh.
    func allowsMoveReadState(taskID: Int, from sourceID: Int, to destinationID: Int) -> Bool {
        guard hasActiveReads else { return true }
        return !isReplacingColumns && !isSaving && sourceID == phoneDragSourceColumnID
            && taskWindows[sourceID]?.retainedDragTask?.id == taskID
            && isCurrentWindow(sourceID) && isCurrentWindow(destinationID)
    }

    private func isCurrentWindow(_ id: Int) -> Bool {
        guard let window = taskWindows[id], window.canWrite else { return false }
        return window.collectionVersion == collectionVersion
    }

    /// Placement is local-first; persistence is serialized so each acknowledged
    /// revision becomes the next queued intent's proof. External conflicts refresh
    /// reads only and never replay a possibly acknowledged mutation.
    @discardableResult
    func move(taskID: Int, to columnID: Int, beforeID: Int?) -> Bool {
        guard !isClosed, errorMessage == nil, pendingMoves.count < 32,
              !hasPendingMoveWork || isSaving,
              let task = task(id: taskID),
              let source = columns.first(where: { items(in: $0.id).contains { $0.id == taskID } }),
              isCurrentWindow(source.id),
              allowsMoveReadState(taskID: taskID, from: source.id, to: columnID),
              let destination = taskWindows[columnID], destination.canWrite,
              destination.collectionVersion == collectionVersion,
              beforeID == nil || items(in: columnID).contains(where: { $0.id == beforeID }) else { return false }
        let placement = BoardTaskOrderPlanner.insertionBeforeID(taskID: taskID,
            requestedBeforeID: beforeID, visibleIDs: items(in: columnID).map(\.id))
        let wasEmpty = pendingMoves.isEmpty
        moveConflictNotice = nil
        pendingMoves.append(MoveIntent(id: UUID().uuidString, task: task,
            sourceColumnID: source.id, destinationColumnID: columnID,
            beforeID: placement, deferredReadRevision: hasActiveReads ? collectionVersion : nil))
        if wasEmpty { moveTask = Task { await drainMoves() } }
        return true
    }

    private func drainMoves() async {
        defer { moveTask = nil }
        let owner = generation
        while !pendingMoves.isEmpty, generation == owner {
            let intent = pendingMoves[0]
            if let revision = intent.deferredReadRevision {
                // Show the drop immediately, but never race a page response against
                // its receipt. Observe the current reads rather than polling or replaying.
                let reading = Observations { self.hasActiveReads }
                for await busy in reading {
                    if generation != owner { return }
                    if !busy && !hasActiveReads { break }
                }
                guard generation == owner else { return }
                guard collectionVersion == revision, errorMessage == nil,
                      isCurrentWindow(intent.sourceColumnID), isCurrentWindow(intent.destinationColumnID),
                      intent.beforeID.map({ neighbor in
                          taskWindows[intent.destinationColumnID]?.items.contains { $0.id == neighbor } == true
                      }) ?? true else {
                    pendingMoves = []
                    errorMessage = errorMessage ?? "The board changed before the move was saved. Refresh and try again."
                    return
                }
            }
            guard let column = columns.first(where: { $0.id == intent.destinationColumnID }),
                  let version = collectionVersion else { pendingMoves = []; return }
            do {
                let result = try await persistMove(intent.task.id, MoveTaskRequest(category: column.name,
                    beforeTaskId: intent.beforeID, afterTaskId: nil, clientMoveId: intent.id,
                    collectionVersion: version, effectiveColumnId: column.id))
                // Cancellation/closure after acknowledgement is not write failure.
                guard generation == owner else { return }
                accept(result, intent: intent)
                pendingMoves.removeFirst()
                if result.requiresColumnRefresh || result.collectionVersion?.isEmpty != false
                    || taskWindows.values.contains(where: { $0.needsCommittedRecovery }) {
                    await loadColumns(BoardPageRequest(pageSize: 5, anchorID: columns.first?.id),
                                      recoveringCommittedMove: true)
                    guard generation == owner else { return }
                    if errorMessage != nil || taskWindows.values.contains(where: { !$0.canWrite }) {
                        pendingMoves = []
                        errorMessage = errorMessage ?? "This board could not refresh. Try again before moving another task."
                        return
                    }
                }
            } catch {
                guard generation == owner else { return }
                pendingMoves = [] // Remove only this surface's uncommitted overlays.
                // No mutation retry. Keep usable rows; explicit refresh is available
                // for transient failures, while stale revision recovery is read-only.
                if (error as? APIError)?.statusCode == 409 {
                    moveConflictNotice = "The task wasn’t moved. Check the board before trying again."
                    // Already inside the writer: recovery must not await itself.
                    await reloadColumnsNow()
                } else {
                    recordFailure(error)
                }
                return
            }
        }
    }

    private func accept(_ result: MoveTaskResult, intent: MoveIntent) {
        collectionVersion = result.collectionVersion
        nextCursor = nil
        forwardAnchorID = nil
        for column in columns {
            taskWindows[column.id]?.applyCommittedMove(result, movedTask: intent.task,
                containsTask: column.id == intent.destinationColumnID,
                countDelta: (column.id == intent.destinationColumnID ? 1 : 0) - (column.id == intent.sourceColumnID ? 1 : 0))
        }
        columns = columns.map { column in
            let count = max(0, column.taskCount + (column.id == intent.destinationColumnID ? 1 : 0)
                - (column.id == intent.sourceColumnID ? 1 : 0))
            return column.withTaskCount(count)
        }
        layoutColumns = layoutColumns.map { slot in
            BoardColumnLayoutIdentity(id: slot.id, position: slot.position, name: slot.name,
                taskCount: max(0, slot.taskCount + (slot.id == intent.destinationColumnID ? 1 : 0)
                    - (slot.id == intent.sourceColumnID ? 1 : 0)), colorHex: slot.colorHex)
        }
    }

    private func recordFailure(_ error: Error) {
        errorMessage = APIError.userFacingMessage(for: error)
        if [401, 402, 403].contains((error as? APIError)?.statusCode ?? 0) {
            taskWindows.values.forEach { $0.close() }
            dormantWindows.values.forEach { $0.close() }
            dormantWindows = [:]
            warmColumns = []
            taskWindows = [:]
            columns = []
            layoutColumns = []
            visibleColumnID = nil
            collectionVersion = nil
            matchedTaskCount = 0
            hasEarlier = false
            hasMore = false
            nextCursor = nil
            forwardAnchorID = nil
        }
    }
}
