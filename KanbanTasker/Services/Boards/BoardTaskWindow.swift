import Foundation
import Observation

/// Lightweight logical slots survive DTO eviction. No display/relationship data
/// is retained here; positions are exclusively supplied by the backend.
struct BoardTaskLayoutIdentity: Identifiable, Equatable, Sendable {
    let id: Int
    var positionKey: Int64

    static func displayedIDs(layoutIDs: [Int], retainedIDs: Set<Int>, displayedIDs: [Int]) -> [Int] {
        let displayed = Set(displayedIDs)
        // A pending source removal is not an evicted slot; remove it visually.
        var result = layoutIDs.filter { !retainedIDs.contains($0) || displayed.contains($0) }
        var known = Set(result)
        // Compose same-column optimistic ordering too. Keep evicted slots in
        // place, but let the currently displayed rows own their relative order.
        var reordered = displayedIDs.filter { known.contains($0) }.makeIterator()
        for index in result.indices where displayed.contains(result[index]) {
            if let id = reordered.next() { result[index] = id }
        }
        // Overlay-only destination rows remain local-first in the store's
        // neighbor order. Do not calculate or invent a backend position key.
        for (index, id) in displayedIDs.enumerated() where !known.contains(id) {
            if let following = displayedIDs.dropFirst(index + 1).first(where: known.contains),
               let insertion = result.firstIndex(of: following) {
                result.insert(id, at: insertion)
            } else {
                result.append(id)
            }
            known.insert(id)
        }
        return result
    }
}

/// One reversible column viewport. The reader owns account/workspace authorization.
@MainActor
@Observable
final class BoardTaskWindow {
    // Keep teardown off the early-iOS-26 isolated-deinit runtime path (swift#88036).
    // Cancellation and authority retirement remain explicit lifecycle operations.
    nonisolated deinit {}
    private(set) var items: [KanbanTask] = []
    private(set) var layoutItems: [BoardTaskLayoutIdentity] = []
    private(set) var totalCount = 0
    private(set) var collectionVersion: String?
    private(set) var hasEarlier = false
    private(set) var isLoading = false
    private(set) var errorMessage: String?
    private(set) var needsCommittedRecovery = false
    var visibleTaskID: Int?
    private(set) var retainedDragTask: KanbanTask?

    /// One native drag source may outlive the 300-row data window. Keep it
    /// separate from cursor/boundary arithmetic and release it with the gesture.
    var presentationItems: [KanbanTask] {
        guard let retainedDragTask, !items.contains(where: { $0.id == retainedDragTask.id }) else { return items }
        return (items + [retainedDragTask]).sorted { ($0.positionKey, $0.id) < ($1.positionKey, $1.id) }
    }

    func retainDragSource(taskID: Int) {
        retainedDragTask = items.first { $0.id == taskID }
    }

    func releaseDragSource() { retainedDragTask = nil }

    var hasMore: Bool { nextCursor != nil || forwardTailNeedsSeek }
    var canWrite: Bool { collectionVersion != nil && !isSuspended && !isLoading && errorMessage == nil && !needsCommittedRecovery }
    var needsVisibleLoadingPlaceholder: Bool {
        !isClosed && items.isEmpty && errorMessage == nil && (isLoading || isSuspended || collectionVersion == nil)
    }

    @ObservationIgnored private let readPage: (BoardPageRequest) async throws -> BoardTaskPage
    @ObservationIgnored private var nextCursor: String?
    @ObservationIgnored private var forwardAnchorID: Int?
    @ObservationIgnored private var continuationTailID: Int?
    @ObservationIgnored private var receiptOnlyIDs: Set<Int> = []
    @ObservationIgnored private var hasAuthoritativeTotal = false
    @ObservationIgnored private var generation = UUID()
    @ObservationIgnored private var activeRead: UUID?
    @ObservationIgnored private var pendingRefresh = false
    @ObservationIgnored private var pendingRefreshTask: Task<Void, Never>?
    @ObservationIgnored private var refreshWaiters: [CheckedContinuation<Void, Never>] = []
    @ObservationIgnored private var isClosed = false
    @ObservationIgnored private var isSuspended = false
    private let maximumRetained = 300

    private enum Direction: Equatable { case replace, next, previous }
    private enum ReadFailure: Error { case changedRevision, invalidContinuation }

    init(readPage: @escaping (BoardPageRequest) async throws -> BoardTaskPage) {
        self.readPage = readPage
    }

    func close() {
        retainedDragTask = nil
        isClosed = true
        pendingRefresh = false
        pendingRefreshTask?.cancel()
        completeRefreshWaiters()
        generation = UUID()
        activeRead = nil
        items = []
        layoutItems = []
        nextCursor = nil
        forwardAnchorID = nil
        continuationTailID = nil
        receiptOnlyIDs = []
        forwardTailNeedsSeek = false
        collectionVersion = nil
        totalCount = 0
        hasAuthoritativeTotal = false
        hasEarlier = false
        visibleTaskID = nil
        isLoading = false
        errorMessage = nil
        needsCommittedRecovery = false
    }

    func refresh() async {
        guard !isClosed, !isSuspended else { return }
        if activeRead != nil || pendingRefreshTask != nil {
            pendingRefresh = true
            await waitForPendingRefresh()
            return
        }
        pendingRefresh = false
        await load(BoardPageRequest(anchorID: visibleTaskID), direction: .replace)
        if pendingRefresh || pendingRefreshTask != nil { await waitForPendingRefresh() }
    }

    /// Release full DTOs for an off-screen column, not its lightweight logical
    /// positions/bookmark. Fence any in-flight read before archiving the window.
    func suspend() {
        retainedDragTask = nil
        pendingRefresh = false
        pendingRefreshTask?.cancel()
        completeRefreshWaiters()
        generation = UUID()
        activeRead = nil
        isSuspended = true
        items = []
        nextCursor = nil
        receiptOnlyIDs = []
        isLoading = false
    }

    /// A tiny viewport-owned warm cache may keep an acknowledged page through
    /// a short reversal. Parking fences work and disables writes while hidden.
    @discardableResult
    func park() -> Bool {
        retainedDragTask = nil
        let reusable = canWrite && !pendingRefresh && pendingRefreshTask == nil
        pendingRefresh = false
        pendingRefreshTask?.cancel()
        completeRefreshWaiters()
        generation = UUID()
        activeRead = nil
        isSuspended = true
        isLoading = false
        return reusable
    }

    func resume(reusingRevision: String? = nil) async {
        guard !isClosed else { return }
        isSuspended = false
        if let reusingRevision, collectionVersion == reusingRevision,
           errorMessage == nil, !needsCommittedRecovery { return }
        if errorMessage == nil { await refresh() }
    }

    /// A successfully authorized header page already proves an empty column at
    /// this revision. Avoid redundant task reads, and fence any older in-flight
    /// page before installing that authoritative empty state.
    func replaceWithEmptyColumn(collectionVersion version: String) {
        guard !isClosed, !version.isEmpty else { return }
        retainedDragTask = nil
        pendingRefresh = false
        pendingRefreshTask?.cancel()
        completeRefreshWaiters()
        generation = UUID()
        activeRead = nil
        isSuspended = false
        items = []
        layoutItems = []
        nextCursor = nil
        forwardAnchorID = nil
        continuationTailID = nil
        receiptOnlyIDs = []
        forwardTailNeedsSeek = false
        collectionVersion = version
        totalCount = 0
        hasAuthoritativeTotal = true
        hasEarlier = false
        visibleTaskID = nil
        isLoading = false
        errorMessage = nil
        needsCommittedRecovery = false
    }

    func loadNext() async {
        if forwardTailNeedsSeek {
            await loadForwardAfterEviction()
            return
        }
        guard let nextCursor else { return }
        await load(BoardPageRequest(cursor: nextCursor, anchorID: forwardAnchorID), direction: .next)
    }

    func loadPrevious() async {
        guard hasEarlier, let firstID = items.first?.id else { return }
        await load(BoardPageRequest(beforeID: firstID), direction: .previous)
    }

    func continueAtViewport() async {
        guard errorMessage == nil, let visibleTaskID else { return }
        guard let index = items.firstIndex(where: { $0.id == visibleTaskID }) else {
            // A fast reverse scroll can reach an evicted logical slot before
            // its nearby prefetch finishes. Rehydrate by the real server anchor.
            if layoutItems.contains(where: { $0.id == visibleTaskID }) { await refresh() }
            return
        }
        if index < 10 && hasEarlier {
            await loadPrevious()
        } else if index >= items.count - 15 {
            await loadNext()
        }
    }

    private func load(_ request: BoardPageRequest, direction: Direction) async {
        guard !isClosed, !isSuspended, activeRead == nil else { return }
        let owner = generation
        let readID = UUID()
        activeRead = readID
        isLoading = true
        errorMessage = nil
        defer {
            if generation == owner && activeRead == readID {
                activeRead = nil
                isLoading = false
                schedulePendingRefresh()
            }
        }
        do {
            let read = try await readRecoveringMissingAnchor(request, owner: owner, readID: readID)
            try Task.checkCancellation()
            guard generation == owner && activeRead == readID else { return }
            try accept(read.page, request: read.request,
                       direction: read.resetAnchor ? .replace : direction)
            if read.resetAnchor {
                visibleTaskID = nil
                layoutItems = []
                mergeLayout(read.page.items)
            }
        } catch is CancellationError {
            // A disposed presentation cannot publish a late page or failure.
        } catch {
            guard generation == owner && activeRead == readID else { return }
            if needsPositionRecovery(error, direction: direction) {
                await recoverPosition(owner: owner, readID: readID)
            } else {
                recordFailure(error)
            }
        }
    }

    private func schedulePendingRefresh() {
        // This is a queued explicit replacement, never a failed cursor retry.
        guard !isClosed, !isSuspended, errorMessage == nil else {
            pendingRefresh = false
            completeRefreshWaiters()
            return
        }
        guard pendingRefresh, pendingRefreshTask == nil, activeRead == nil,
              !isClosed, !isSuspended else { return }
        pendingRefreshTask = Task { [weak self] in
            guard let self else { return }
            if !Task.isCancelled, self.pendingRefresh, !self.isClosed, !self.isSuspended {
                if self.activeRead == nil {
                    self.pendingRefresh = false
                    await self.load(BoardPageRequest(anchorID: self.visibleTaskID), direction: .replace)
                }
            }
            self.pendingRefreshTask = nil
            self.schedulePendingRefresh()
            if !self.pendingRefresh, self.activeRead == nil { self.completeRefreshWaiters() }
        }
    }

    private func waitForPendingRefresh() async {
        guard !isClosed, !isSuspended, errorMessage == nil else { return }
        await withCheckedContinuation { continuation in
            refreshWaiters.append(continuation)
            schedulePendingRefresh()
        }
    }

    private func completeRefreshWaiters() {
        let completed = refreshWaiters
        refreshWaiters = []
        completed.forEach { $0.resume() }
    }

    /// A task can leave this column through an independently owned move picker
    /// or another client. Only the explicit missing-resource contract permits
    /// one unanchored read; denial, generic 404s and transient failures never do.
    private func readRecoveringMissingAnchor(_ request: BoardPageRequest,
                                            owner: UUID, readID: UUID) async throws
        -> (page: BoardTaskPage, request: BoardPageRequest, resetAnchor: Bool) {
        do {
            return (try await readPage(request), request, false)
        } catch let error as APIError where request.anchorID != nil &&
            error.statusCode == 404 && error.problemCode == "paging_resource_not_found" {
            try Task.checkCancellation()
            guard generation == owner && activeRead == readID else { throw CancellationError() }
            let replacement = BoardPageRequest(pageSize: request.pageSize)
            return (try await readPage(replacement), replacement, true)
        }
    }

    private func needsPositionRecovery(_ error: Error, direction: Direction) -> Bool {
        guard direction != .replace else { return false }
        if error is ReadFailure { return true }
        return (error as? APIError)?.statusCode == 409
    }

    private func recoverPosition(owner: UUID, readID: UUID) async {
        do {
            let request = BoardPageRequest(anchorID: visibleTaskID ?? items.first?.id)
            let read = try await readRecoveringMissingAnchor(request, owner: owner, readID: readID)
            try Task.checkCancellation()
            guard generation == owner && activeRead == readID else { return }
            try accept(read.page, request: read.request, direction: .replace)
            if read.resetAnchor {
                visibleTaskID = nil
                layoutItems = []
                mergeLayout(read.page.items)
            }
        } catch is CancellationError {
        } catch {
            guard generation == owner && activeRead == readID else { return }
            recordFailure(error)
        }
    }

    private func recordFailure(_ error: Error) {
        if let status = (error as? APIError)?.statusCode, [401, 402, 403].contains(status) {
            // Authorization/entitlement denial is not a customer-safe cached view.
            retainedDragTask = nil
            items = []
            layoutItems = []
            collectionVersion = nil
            totalCount = 0
            hasAuthoritativeTotal = false
            nextCursor = nil
            forwardAnchorID = nil
            continuationTailID = nil
            receiptOnlyIDs = []
            forwardTailNeedsSeek = false
            hasEarlier = false
            visibleTaskID = nil
            needsCommittedRecovery = false
        }
        errorMessage = APIError.userFacingMessage(for: error)
    }

    private func accept(_ page: BoardTaskPage, request: BoardPageRequest,
                        direction: Direction) throws {
        if direction != .replace && collectionVersion != page.collectionVersion {
            throw ReadFailure.changedRevision
        }
        guard Set(page.items.map(\.id)).count == page.items.count,
              page.items.count <= request.pageSize else { throw ReadFailure.invalidContinuation }
        let replacesRevision = direction == .replace && collectionVersion != page.collectionVersion
        // The pin preserves native presentation, not stale write authority.
        if replacesRevision { retainedDragTask = nil }
        switch direction {
        case .replace:
            replace(page, request: request)
        case .next:
            guard try append(page, request: request) else { return }
        case .previous:
            guard try prepend(page) else { return }
        }
        collectionVersion = page.collectionVersion
        totalCount = page.totalCount ?? totalCount
        if direction == .replace || page.totalCount != nil {
            hasAuthoritativeTotal = page.totalCount != nil
        }
        reconcileCompleteWindowBoundary()
        if replacesRevision { layoutItems = [] }
        mergeLayout(page.items)
    }

    private func mergeLayout(_ tasks: [KanbanTask]) {
        var positions = Dictionary(uniqueKeysWithValues: layoutItems.map { ($0.id, $0.positionKey) })
        for task in tasks { positions[task.id] = task.positionKey }
        layoutItems = positions.map { BoardTaskLayoutIdentity(id: $0.key, positionKey: $0.value) }
            .sorted { ($0.positionKey, $0.id) < ($1.positionKey, $1.id) }
    }

    private func replace(_ page: BoardTaskPage, request: BoardPageRequest) {
        items = page.items
        continuationTailID = page.items.last?.id
        receiptOnlyIDs = []
        nextCursor = page.nextCursor
        forwardAnchorID = request.anchorID
        forwardTailNeedsSeek = false
        hasEarlier = page.isAnchoredWindow
        needsCommittedRecovery = false
    }

    private func additions(_ page: BoardTaskPage) throws -> [KanbanTask] {
        let known = Set(items.map(\.id))
        let added = page.items.filter { !known.contains($0.id) }
        guard !added.isEmpty || page.nextCursor == nil else { throw ReadFailure.invalidContinuation }
        return added
    }

    private func append(_ page: BoardTaskPage, request: BoardPageRequest) throws -> Bool {
        let added = try additions(page)
        guard canEvictHead(adding: added.count) else { return false }
        items += added
        receiptOnlyIDs.subtract(page.items.map(\.id))
        items.sort { ($0.positionKey, $0.id) < ($1.positionKey, $1.id) }
        continuationTailID = page.items.last?.id ?? continuationTailID
        nextCursor = page.nextCursor
        if request.anchorID != nil { forwardAnchorID = request.anchorID }
        forwardTailNeedsSeek = false
        trimHead()
        return true
    }

    private func prepend(_ page: BoardTaskPage) throws -> Bool {
        let added = try additions(page)
        guard canEvictTail(adding: added.count) else { return false }
        items = added + items
        hasEarlier = page.nextCursor != nil
        trimTail()
        return true
    }

    private func canEvictHead(adding: Int) -> Bool {
        guard let visibleTaskID, let index = items.firstIndex(where: { $0.id == visibleTaskID }) else { return true }
        return index >= max(0, items.count + adding - maximumRetained)
    }

    private func canEvictTail(adding: Int) -> Bool {
        guard let visibleTaskID, let index = items.firstIndex(where: { $0.id == visibleTaskID }) else { return true }
        return index + adding < maximumRetained
    }

    private func trimHead() {
        guard items.count > maximumRetained else { return }
        items.removeFirst(items.count - maximumRetained)
        receiptOnlyIDs.formIntersection(items.map(\.id))
        hasEarlier = true
    }

    private func trimTail() {
        guard items.count > maximumRetained else { return }
        // Rebuild forward continuation from the retained tail's real identity on
        // the next viewport read; never reuse a cursor past discarded rows.
        items.removeLast(items.count - maximumRetained)
        receiptOnlyIDs.formIntersection(items.map(\.id))
        continuationTailID = items.last(where: { !receiptOnlyIDs.contains($0.id) })?.id
        nextCursor = nil
        forwardTailNeedsSeek = true
    }

    @ObservationIgnored private var forwardTailNeedsSeek = false

    func loadForwardAfterEviction() async {
        guard forwardTailNeedsSeek, let lastID = continuationTailID else { return }
        await load(BoardPageRequest(anchorID: lastID), direction: .next)
    }

    /// A saved write is reconciled locally. Rebalance recovery only retries reads.
    func applyCommittedMove(_ result: MoveTaskResult, movedTask: KanbanTask,
                            containsTask: Bool, countDelta: Int) {
        // A receipt is proof of placement, not a successful read of every column.
        // Preserve failed windows, including their retry action and write gate.
        guard !isClosed, errorMessage == nil, collectionVersion != nil else { return }
        if retainedDragTask?.id == movedTask.id { retainedDragTask = nil }
        if !containsTask { layoutItems.removeAll { $0.id == movedTask.id } }
        let existing = items.first { $0.id == movedTask.id }
        items.removeAll { $0.id == movedTask.id }
        receiptOnlyIDs.remove(movedTask.id)
        if !containsTask && visibleTaskID == movedTask.id { visibleTaskID = nil }
        if containsTask {
            // A move receipt owns placement, not an editor's scalar/child fields.
            var task = existing ?? movedTask
            task.category = result.task.category
            task.columnName = result.task.columnName
            task.positionKey = result.task.positionKey
            TagDisplayHydration.reconcile(&task, from: result.task)
            if isPastContiguousTail(task) {
                // A server append can be past hundreds of unseen rows. Keep its
                // visible receipt separate from the contiguous continuation tail.
                receiptOnlyIDs.insert(task.id)
            }
            items.append(task)
        }
        totalCount = max(0, totalCount + countDelta)
        applyCommitted(result)
        // Insertions are bounded as well as reads. The moved row remains visible
        // in optimistic overlays; evicted tail rows remain seekable afterwards.
        trimTail()
        reconcileCompleteWindowBoundary()
    }

    /// An anchored read is conservatively treated as having earlier rows. Once
    /// every authoritative row is retained (including after the last row moves
    /// out), that boundary is proven complete, not an unseen paging edge.
    private func reconcileCompleteWindowBoundary() {
        if hasAuthoritativeTotal, collectionVersion != nil, !hasMore, items.count == totalCount {
            hasEarlier = false
        }
    }

    private func isPastContiguousTail(_ task: KanbanTask) -> Bool {
        guard hasMore else { return false }
        guard let tail = items.last(where: { !receiptOnlyIDs.contains($0.id) }) else { return true }
        return (task.positionKey, task.id) > (tail.positionKey, tail.id)
    }

    func applyCommitted(_ result: MoveTaskResult) {
        guard !isClosed else { return }
        pendingRefresh = pendingRefresh || pendingRefreshTask != nil
        let hadMore = hasMore
        generation = UUID()
        activeRead = nil
        isLoading = false
        if let index = items.firstIndex(where: { $0.id == result.task.id }) {
            items[index].category = result.task.category
            items[index].columnName = result.task.columnName
            items[index].positionKey = result.task.positionKey
            TagDisplayHydration.reconcile(&items[index], from: result.task)
        }
        for order in result.affectedTasks {
            if let index = items.firstIndex(where: { $0.id == order.id }) {
                items[index].category = order.category
                items[index].positionKey = order.positionKey
            }
            if let index = layoutItems.firstIndex(where: { $0.id == order.id }) {
                layoutItems[index].positionKey = order.positionKey
            }
        }
        mergeLayout(items)
        collectionVersion = result.collectionVersion
        // Opaque cursors belong to the pre-write revision. Continue from the
        // retained tail's real ID, without clearing rows or replaying the write.
        nextCursor = nil
        forwardAnchorID = nil
        forwardTailNeedsSeek = hadMore && !items.isEmpty
        errorMessage = nil
        needsCommittedRecovery = result.requiresColumnRefresh || result.collectionVersion?.isEmpty != false
        if !result.requiresColumnRefresh {
            items.sort { ($0.positionKey, $0.id) < ($1.positionKey, $1.id) }
        }
        continuationTailID = items.last(where: { !receiptOnlyIDs.contains($0.id) })?.id
        if hadMore && continuationTailID == nil { needsCommittedRecovery = true }
        schedulePendingRefresh()
    }
}
