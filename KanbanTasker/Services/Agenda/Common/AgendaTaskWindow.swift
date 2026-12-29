import Foundation
import Observation

typealias AgendaTaskWindow = AgendaItemWindow<KanbanTask>
typealias AgendaListItemWindow = AgendaItemWindow<TaskListItem>

/// Bounds one refill attempt, not the collection. Short pages can resume on
/// the next explicit refresh without an automatic request loop.
nonisolated enum PagedRefillPolicy {
    static let maximumReads = 6
    static let continuationMessage = "Some updates are still loading. Refresh again to continue."
}

/// An independently owned, reversible agenda viewport in the server's display order.
@MainActor
@Observable
final class AgendaItemWindow<Item: Decodable & Identifiable & Sendable> where Item.ID == Int {
    // Keep teardown off the early-iOS-26 isolated-deinit runtime path (swift#88036).
    // Cancellation and authority retirement remain explicit lifecycle operations.
    nonisolated deinit {}
    private(set) var items: [Item] = []
    private(set) var totalCount = 0
    private(set) var collectionVersion: String?
    private(set) var hasEarlier = false
    private(set) var hasMore = false
    private(set) var isLoading = false
    private(set) var errorMessage: String?
    private(set) var retryAt: Date?
    private(set) var failureStatusCode: Int?
    private(set) var authorityDenied = false
    private(set) var restorationID: Int?
    private(set) var restorationGeneration = UUID()
    var visibleTaskID: Int?
    var pinnedTaskIDs: Set<Int> = []
    @ObservationIgnored var willPublishViewport: ((Int?) -> Void)? = nil

    @ObservationIgnored private let readPage: (BoardPageRequest) async throws -> CollectionPageResponse<Item>
    @ObservationIgnored private var initialPage: CollectionPageResponse<Item>?
    @ObservationIgnored private let now: () -> Date
    @ObservationIgnored private let retireMissingPinsOnCompleteRefresh: Bool
    @ObservationIgnored private var cursor: String?
    @ObservationIgnored private var forwardAnchorID: Int?
    @ObservationIgnored private var generation = UUID()
    @ObservationIgnored private var activeRead: UUID?
    @ObservationIgnored private var refreshTask: Task<Bool, Never>?
    @ObservationIgnored private var refreshID: UUID?
    @ObservationIgnored private var idleWaiter: CheckedContinuation<Void, Never>?
    @ObservationIgnored private weak var retainedViewportOwner: AgendaItemWindow<Item>?
    @ObservationIgnored private var isClosed = false
    @ObservationIgnored private var refreshAnchorOverride: Int?
    @ObservationIgnored private var pendingRefill: (request: BoardPageRequest, pages: [CollectionPageResponse<Item>])?
    private let maximumRetained = 300
    private let pageSize = 50
    private enum Direction: Equatable { case refresh, next, previous }
    private enum ReadFailure: Error { case changedRevision, invalidPage, refillPending }
    var hasPendingRefill: Bool { pendingRefill != nil }

    init(readPage: @escaping (BoardPageRequest) async throws -> CollectionPageResponse<Item>,
         now: @escaping () -> Date = Date.init, retaining previous: AgendaItemWindow<Item>? = nil,
         refreshAnchorID: Int? = nil, initialPage: CollectionPageResponse<Item>? = nil,
         retireMissingPinsOnCompleteRefresh: Bool = false) {
        self.readPage = readPage
        self.initialPage = previous == nil && refreshAnchorID == nil ? initialPage : nil
        self.now = now
        self.retireMissingPinsOnCompleteRefresh = retireMissingPinsOnCompleteRefresh
        refreshAnchorOverride = refreshAnchorID
        if let previous {
            items = previous.items
            totalCount = previous.totalCount
            collectionVersion = previous.collectionVersion
            hasEarlier = previous.hasEarlier
            hasMore = previous.hasMore
            visibleTaskID = previous.visibleTaskID
            pinnedTaskIDs = previous.pinnedTaskIDs
            retainedViewportOwner = previous
        }
    }

    func close() {
        initialPage = nil
        isClosed = true
        generation = UUID()
        activeRead = nil
        refreshTask?.cancel()
        refreshTask = nil
        refreshID = nil
        idleWaiter?.resume()
        idleWaiter = nil
        retainedViewportOwner = nil
        pendingRefill = nil
        clearAuthority()
        isLoading = false
        errorMessage = nil
        retryAt = nil
        failureStatusCode = nil
        authorityDenied = false
    }

    @discardableResult
    func refresh() async -> Bool {
        guard !isClosed else { return false }
        if let refreshTask { return await refreshTask.value }
        let owner = generation, id = UUID()
        let task = Task { @MainActor [weak self] in
            guard let self, !self.isClosed, self.generation == owner else { return false }
            if self.activeRead != nil {
                await withCheckedContinuation { self.idleWaiter = $0 }
            }
            guard !Task.isCancelled, !self.isClosed, self.generation == owner else { return false }
            return await self.load(.refresh)
        }
        refreshID = id
        refreshTask = task
        let accepted = await task.value
        if refreshID == id { refreshTask = nil; refreshID = nil }
        return accepted
    }

    func loadNext() async {
        guard hasMore, canShift(.next) else { return }
        _ = await load(.next)
    }

    func loadPrevious() async {
        guard hasEarlier, !items.isEmpty, canShift(.previous) else { return }
        _ = await load(.previous)
    }

    func continueAtViewport() async {
        guard errorMessage == nil, let visibleTaskID,
              let index = items.firstIndex(where: { $0.id == visibleTaskID }) else { return }
        if index < 10 && hasEarlier { await loadPrevious() }
        else if index >= items.count - 15 { await loadNext() }
    }

    /// Retire only an acknowledged row; a newer visible row or unrelated draft remains owned.
    @discardableResult
    func retireAcknowledgedItem(_ id: Int, survivingIDs: Set<Int>? = nil) -> Int? {
        pinnedTaskIDs.remove(id)
        guard visibleTaskID == id else { return visibleTaskID }
        let neighbor = items.firstIndex(where: { $0.id == id }).flatMap { index in
            items.dropFirst(index + 1).first(where: { survivingIDs?.contains($0.id) ?? true })?.id
                ?? items.prefix(index).last(where: { survivingIDs?.contains($0.id) ?? true })?.id
        }
        visibleTaskID = neighbor
        restorationID = neighbor
        restorationGeneration = UUID()
        return neighbor
    }

    /// Only confirmed catalog writes invalidate these reads. Other callers and
    /// the latest viewport/draft pins retain their existing behavior.
    func invalidateAcknowledgedCatalogRead() {
        guard !isClosed else { return }
        // A pre-receipt page owns neither the acknowledged row nor its old
        // count/cursor. Retire that read without clearing newer viewport pins.
        generation = UUID()
        pendingRefill = nil
        activeRead = nil
        refreshTask?.cancel()
        refreshTask = nil
        refreshID = nil
        idleWaiter?.resume()
        idleWaiter = nil
        isLoading = false
        cursor = nil
        forwardAnchorID = items.last?.id
    }

    /// A confirmed catalog deletion removes only its receipt row. Repeated or
    /// off-page acknowledgements cannot guess the current query's full count.
    func retireAcknowledgedCatalogItem(_ id: Int) {
        guard !isClosed else { return }
        invalidateAcknowledgedCatalogRead()
        guard items.contains(where: { $0.id == id }) else { return }
        _ = retireAcknowledgedItem(id)
        items.removeAll { $0.id == id }
        totalCount = max(0, totalCount - 1)
        forwardAnchorID = items.last?.id
    }

    /// Replace only an already loaded row using a validated write receipt.
    /// Discovery order, counts and unloaded membership remain server-owned.
    func mergeAcknowledgedCatalogItem(_ item: Item) {
        guard !isClosed, let index = items.firstIndex(where: { $0.id == item.id }) else { return }
        invalidateAcknowledgedCatalogRead()
        items[index] = item
    }

    /// A validated receipt can enter a fully loaded collection immediately.
    /// Partial windows cannot establish its rank relative to unloaded rows.
    @discardableResult
    func insertAcknowledgedCatalogItem(_ item: Item, orderedBefore: (Item, Item) -> Bool) -> Bool {
        guard !isClosed, !authorityDenied, collectionVersion != nil,
              !hasEarlier, !hasMore, totalCount == items.count,
              items.count < maximumRetained, !items.contains(where: { $0.id == item.id }),
              zip(items, items.dropFirst()).allSatisfy({ orderedBefore($0.0, $0.1) }) else { return false }
        invalidateAcknowledgedCatalogRead()
        let index = items.firstIndex { orderedBefore(item, $0) } ?? items.endIndex
        items.insert(item, at: index)
        totalCount += 1
        forwardAnchorID = items.last?.id
        return true
    }

    /// Home stages multiple streams; sample live pins again at their shared publication.
    func retainViewport(from previous: AgendaItemWindow<Item>) -> Bool {
        let oldIDs = Set(previous.items.map(\.id)), freshIDs = Set(items.map(\.id))
        var protected = previous.pinnedTaskIDs.intersection(oldIDs)
        if let visible = previous.visibleTaskID, oldIDs.contains(visible) { protected.insert(visible) }
        guard protected.isSubset(of: freshIDs) else { return false }
        visibleTaskID = previous.visibleTaskID
        pinnedTaskIDs = previous.pinnedTaskIDs
        restorationID = visibleTaskID.flatMap { freshIDs.contains($0) ? $0 : nil }
        return true
    }

    private func load(_ direction: Direction) async -> Bool {
        guard !isClosed, !Task.isCancelled, activeRead == nil,
              direction == .refresh || refreshTask == nil,
              retryAt.map({ $0 <= now() }) ?? true else { return false }
        let owner = generation, readID = UUID()
        activeRead = readID
        isLoading = true
        errorMessage = nil
        retryAt = nil
        failureStatusCode = nil
        defer {
            if owns(owner, readID) {
                activeRead = nil
                isLoading = false
                idleWaiter?.resume()
                idleWaiter = nil
            }
        }
        let request = request(for: direction)
        if direction != .refresh { pendingRefill = nil }
        do {
            do {
                let pages = try await read(direction: direction, request: request, owner: owner, readID: readID)
                try Task.checkCancellation()
                guard owns(owner, readID) else { return false }
                try accept(pages, request: request, direction: direction)
            } catch {
                guard owns(owner, readID), shouldRecover(error, request: request) else { throw error }
                pendingRefill = nil
                let missing = isMissingAnchor(error, request: request)
                let recovery = BoardPageRequest(anchorID: missing ? nil : items.first?.id)
                let pages = try await read(direction: .refresh, request: recovery, singlePage: missing,
                                           owner: owner, readID: readID)
                try Task.checkCancellation()
                guard owns(owner, readID) else { return false }
                try accept(pages, request: recovery, direction: .refresh, canStageRefill: !missing)
            }
            authorityDenied = false
            pendingRefill = nil
            return true
        } catch is CancellationError {
        } catch {
            if owns(owner, readID) { recordFailure(error) }
        }
        return false
    }

    private func owns(_ owner: UUID, _ readID: UUID) -> Bool {
        !isClosed && generation == owner && activeRead == readID
    }

    private func request(for direction: Direction) -> BoardPageRequest {
        switch direction {
        case .refresh: pendingRefill?.request ?? BoardPageRequest(anchorID: refreshAnchorOverride ?? (hasEarlier ? items.first?.id : nil))
        case .next: BoardPageRequest(cursor: cursor, anchorID: forwardAnchorID)
        case .previous: BoardPageRequest(beforeID: items.first?.id)
        }
    }

    private func read(direction: Direction, request: BoardPageRequest, singlePage: Bool = false,
                      owner: UUID, readID: UUID) async throws -> [CollectionPageResponse<Item>] {
        var pages: [CollectionPageResponse<Item>]
        var reads = 0
        if direction == .refresh, !singlePage, let pendingRefill {
            pages = pendingRefill.pages
        } else {
            pages = [try await readValidated(request)]
            reads = 1
        }
        guard owns(owner, readID), let first = pages.first else { throw CancellationError() }
        var next = pages.last?.nextCursor
        let target = direction == .refresh && !singlePage ? min(maximumRetained, items.count) : 0
        var count = pages.reduce(0) { $0 + $1.items.count }
        var seen = Set(pages.dropLast().compactMap(\.nextCursor))
        var rowIDs = Set(pages.flatMap(\.items).map(\.id))
        while count < target, reads < PagedRefillPolicy.maximumReads, let continuation = next {
            try Task.checkCancellation()
            guard owns(owner, readID) else { throw CancellationError() }
            guard seen.insert(continuation).inserted else { throw ReadFailure.invalidPage }
            let query = BoardPageRequest(cursor: continuation, anchorID: request.anchorID)
            let page = try await readValidated(query)
            reads += 1
            guard owns(owner, readID) else { throw CancellationError() }
            guard page.collectionVersion == first.collectionVersion else { throw ReadFailure.changedRevision }
            guard page.items.allSatisfy({ rowIDs.insert($0.id).inserted }) else { throw ReadFailure.invalidPage }
            pages.append(page)
            count += page.items.count
            next = page.nextCursor
        }
        return pages
    }

    private func readValidated(_ request: BoardPageRequest) async throws -> CollectionPageResponse<Item> {
        // Never reuse a bootstrap for a retry, cursor, anchor, or a later refresh.
        let initial = initialPage
        initialPage = nil
        let page: CollectionPageResponse<Item>
        if let initial, request.cursor == nil, request.anchorID == nil, request.beforeID == nil,
           request.pageSize == pageSize {
            page = initial
        } else {
            page = try await readPage(request)
        }
        try Task.checkCancellation()
        guard !page.collectionVersion.isEmpty, page.items.count <= pageSize,
              Set(page.items.map(\.id)).count == page.items.count,
              page.items.allSatisfy({ $0.id > 0 }),
              page.nextCursor.map({ !$0.isEmpty && $0 != request.cursor }) ?? true,
              !page.items.isEmpty || page.nextCursor == nil,
              request.cursor != nil || page.totalCount.map({ $0 >= page.items.count }) == true,
              (request.anchorID == nil && request.beforeID == nil) || page.isAnchoredWindow == true,
              request.cursor != nil || request.anchorID == nil || page.items.first?.id == request.anchorID,
              request.beforeID == nil || !page.items.contains(where: { $0.id == request.beforeID }) else {
            throw ReadFailure.invalidPage
        }
        return page
    }

    private func accept(_ pages: [CollectionPageResponse<Item>], request: BoardPageRequest, direction: Direction,
                        canStageRefill: Bool = true) throws {
        guard let first = pages.first, let last = pages.last else { throw ReadFailure.invalidPage }
        if direction != .refresh, collectionVersion != first.collectionVersion { throw ReadFailure.changedRevision }
        var incoming = pages.flatMap(\.items)
        guard Set(incoming.map(\.id)).count == incoming.count else { throw ReadFailure.invalidPage }
        if direction == .next, request.cursor == nil, request.anchorID == items.last?.id {
            if !incoming.isEmpty { incoming.removeFirst() }
            guard !incoming.isEmpty || last.nextCursor == nil else { throw ReadFailure.invalidPage }
        }
        if direction != .refresh {
            let existing = Set(items.map(\.id))
            guard !incoming.contains(where: { existing.contains($0.id) }) else { throw ReadFailure.invalidPage }
        }
        var combined: [Item]
        switch direction {
        case .refresh: combined = incoming
        case .next: combined = items + incoming
        case .previous: combined = incoming + items
        }
        let coordinatesRetiredRows = retainedViewportOwner != nil
        if let previous = retainedViewportOwner {
            visibleTaskID = previous.visibleTaskID
            pinnedTaskIDs = previous.pinnedTaskIDs
        }
        var keptUnchangedTail = false
        if direction == .refresh, canStageRefill,
           incoming.count < items.count, last.nextCursor != nil {
            // Collection identity alone does not prove display metadata is
            // unchanged. Coordinators retain viewport pins while retiring stale content.
            if !TagDisplayHydration.containsInlineMetadata(items),
               !TagDisplayHydration.containsInlineMetadata(incoming),
               collectionVersion == first.collectionVersion,
               incoming.map(\.id) == Array(items.prefix(incoming.count).map(\.id)) {
                combined = incoming + items.dropFirst(incoming.count)
                keptUnchangedTail = true
            } else {
                var protected = pinnedTaskIDs.intersection(Set(items.map(\.id)))
                if let visibleTaskID, items.contains(where: { $0.id == visibleTaskID }) { protected.insert(visibleTaskID) }
                if !protected.isSubset(of: Set(incoming.map(\.id))) {
                    pendingRefill = (request, pages)
                    throw ReadFailure.refillPending
                }
            }
        }
        // Multi-stream coordinators prove removed membership before atomically
        // retaining their viewport. Do not preempt that authority check here.
        if direction == .refresh, canStageRefill, !coordinatesRetiredRows {
            var protected = pinnedTaskIDs.intersection(Set(items.map(\.id)))
            if let visibleTaskID, items.contains(where: { $0.id == visibleTaskID }) { protected.insert(visibleTaskID) }
            let surviving = Set(combined.map(\.id))
            let missing = protected.subtracting(surviving)
            if !missing.isEmpty {
                // Only a complete, revised collection proves a pin left its scope
                // (e.g. a rescheduled Calendar task). Never infer this from a slice.
                guard retireMissingPinsOnCompleteRefresh, collectionVersion != first.collectionVersion,
                      request.anchorID == nil, request.beforeID == nil, request.cursor == nil,
                      first.isAnchoredWindow != true, last.nextCursor == nil,
                      first.totalCount == combined.count, combined.count <= maximumRetained else {
                    throw ReadFailure.invalidPage
                }
                for id in missing { retireAcknowledgedItem(id, survivingIDs: surviving) }
            }
        }
        let retained = try retain(combined, direction: direction)
        let droppedHead = retained.first?.id != combined.first?.id
        let droppedTail = retained.last?.id != combined.last?.id
        willPublishViewport?(visibleTaskID)
        items = retained
        retainedViewportOwner = nil
        collectionVersion = first.collectionVersion
        totalCount = first.totalCount ?? totalCount
        switch direction {
        case .refresh:
            refreshAnchorOverride = nil
            hasEarlier = request.anchorID != nil || droppedHead
            hasMore = keptUnchangedTail ? hasMore : last.nextCursor != nil || droppedTail
            cursor = droppedTail || keptUnchangedTail ? nil : last.nextCursor
            forwardAnchorID = droppedTail || keptUnchangedTail ? retained.last?.id : request.anchorID
        case .next:
            hasEarlier = hasEarlier || droppedHead
            hasMore = last.nextCursor != nil || droppedTail
            cursor = droppedTail ? nil : last.nextCursor
            forwardAnchorID = droppedTail ? retained.last?.id : request.anchorID
        case .previous:
            hasEarlier = first.nextCursor != nil
            hasMore = hasMore || droppedTail
            if droppedTail { cursor = nil; forwardAnchorID = retained.last?.id }
        }
        restorationID = visibleTaskID.flatMap { id in retained.contains(where: { $0.id == id }) ? id : nil }
        restorationGeneration = UUID()
    }

    private func retain(_ combined: [Item], direction: Direction) throws -> [Item] {
        guard combined.count > maximumRetained else { return combined }
        let excess = combined.count - maximumRetained
        let dropping = direction == .previous ? combined.suffix(excess) : combined.prefix(excess)
        guard !dropping.contains(where: { $0.id == visibleTaskID || pinnedTaskIDs.contains($0.id) }) else {
            throw ReadFailure.invalidPage
        }
        return direction == .previous ? Array(combined.prefix(maximumRetained)) : Array(combined.suffix(maximumRetained))
    }

    private func canShift(_ direction: Direction) -> Bool {
        guard items.count >= maximumRetained else { return true }
        let dropping = direction == .next ? items.prefix(pageSize) : items.suffix(pageSize)
        return !dropping.contains(where: { $0.id == visibleTaskID || pinnedTaskIDs.contains($0.id) })
    }

    private func shouldRecover(_ error: Error, request: BoardPageRequest) -> Bool {
        if let failure = error as? ReadFailure, case .changedRevision = failure { return true }
        guard let api = error as? APIError else { return false }
        return (api.statusCode == 409 && api.problemCode == "paging_collection_changed")
            || (api.statusCode == 400 && api.problemCode == "paging_cursor_invalid" && request.cursor != nil)
            || isMissingAnchor(error, request: request)
    }

    private func isMissingAnchor(_ error: Error, request: BoardPageRequest) -> Bool {
        let api = error as? APIError
        return (request.anchorID != nil || request.beforeID != nil)
            && api?.statusCode == 404 && api?.problemCode == "paging_resource_not_found"
    }

    private func recordFailure(_ error: Error) {
        if let failure = error as? ReadFailure, case .refillPending = failure {
            errorMessage = PagedRefillPolicy.continuationMessage
            return
        }
        pendingRefill = nil
        if let status = (error as? APIError)?.statusCode {
            failureStatusCode = status
            if [401, 402, 403, 404].contains(status) { authorityDenied = true; clearAuthority() }
            if status == 429 { retryAt = now().addingTimeInterval(60) }
        }
        errorMessage = APIError.userFacingMessage(for: error)
    }

    private func clearAuthority() {
        pendingRefill = nil
        if !items.isEmpty || visibleTaskID != nil { willPublishViewport?(nil) }
        items = []
        totalCount = 0
        collectionVersion = nil
        cursor = nil
        forwardAnchorID = nil
        hasEarlier = false
        hasMore = false
        visibleTaskID = nil
        pinnedTaskIDs = []
        restorationID = nil
    }
}
