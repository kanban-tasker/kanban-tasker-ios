import Foundation
import Observation

/// The two Kora history surfaces share Int64 identities and descending server order.
@MainActor
@Observable
final class AiHistoryWindow<Item: Decodable & Identifiable & Sendable> where Item.ID == Int64 {
    // Keep teardown off the early-iOS-26 isolated-deinit runtime path (swift#88036).
    // Cancellation and authority retirement remain explicit lifecycle operations.
    nonisolated deinit {}
    private(set) var items: [Item] = []
    private(set) var totalCount: Int?
    private(set) var collectionVersion: String?
    private(set) var hasEarlier = false
    private(set) var hasMore = false
    private(set) var isLoading = false
    private(set) var authorityDenied = false
    private(set) var errorMessage: String?
    private(set) var retryAt: Date?
    private(set) var restorationID: Int64?
    private(set) var restorationGeneration = UUID()
    var visibleIDs: Set<Int64> = []
    var visibleID: Int64?
    var pinnedIDs: Set<Int64> = []

    @ObservationIgnored private let readPage: (AiHistoryPageRequest) async throws -> CollectionPageResponse<Item>
    @ObservationIgnored private let confirmAuthority: () async throws -> Void
    @ObservationIgnored private let now: () -> Date
    @ObservationIgnored private var generation = UUID()
    @ObservationIgnored private var activeRead: UUID?
    @ObservationIgnored private var cursor: String?
    @ObservationIgnored private var forwardAnchorID: Int64?
    @ObservationIgnored private var closed = false
    @ObservationIgnored private var pendingRefill: (request: AiHistoryPageRequest, pages: [CollectionPageResponse<Item>])?
    private enum Direction { case refresh, next, previous }
    private enum ReadFailure: Error { case shape, revision, protectedRows, missingAnchor, refillPending }

    init(readPage: @escaping (AiHistoryPageRequest) async throws -> CollectionPageResponse<Item>,
         confirmAuthority: @escaping () async throws -> Void, now: @escaping () -> Date = Date.init) {
        self.readPage = readPage
        self.confirmAuthority = confirmAuthority
        self.now = now
    }

    func close() {
        closed = true
        invalidateRead()
        clearRows()
    }

    func invalidateRead() {
        pendingRefill = nil
        generation = UUID()
        activeRead = nil
        isLoading = false
        cursor = nil
    }

    func invalidateAfterMutation() {
        invalidateRead()
        totalCount = nil
        collectionVersion = nil
    }

    @discardableResult
    func refresh() async -> Bool { await load(.refresh) }

    func next() async { if hasMore { _ = await load(.next) } }
    func previous() async { if hasEarlier { _ = await load(.previous) } }

    func acknowledgeDeletion(_ id: Int64) {
        invalidateRead()
        guard let index = items.firstIndex(where: { $0.id == id }) else { return }
        if visibleID == id {
            visibleID = items.dropFirst(index + 1).first?.id ?? items.prefix(index).last?.id
        }
        visibleIDs.remove(id)
        pinnedIDs.remove(id)
        items.remove(at: index)
        if let totalCount { self.totalCount = max(0, totalCount - 1) }
        restorationID = visibleID
        restorationGeneration = UUID()
    }

    private func load(_ direction: Direction) async -> Bool {
        guard !closed, !Task.isCancelled, activeRead == nil,
              retryAt.map({ $0 <= now() }) ?? true, canShift(direction) else { return false }
        let owner = generation
        let readID = UUID()
        activeRead = readID
        isLoading = true
        errorMessage = nil
        defer {
            if owns(owner, readID) {
                activeRead = nil
                isLoading = false
            }
        }
        let request = makeRequest(direction)
        if direction != .refresh { pendingRefill = nil }
        do {
            do {
                let pages = try await read(request, refill: direction == .refresh, owner: owner, readID: readID)
                guard owns(owner, readID) else { return false }
                try publish(pages, request: request, direction: direction)
            } catch {
                guard owns(owner, readID), recoverable(error, request: request) else { throw error }
                pendingRefill = nil
                let missing = (error as? APIError)?.statusCode == 404
                if missing {
                    try await proveAuthority()
                    guard owns(owner, readID) else { return false }
                }
                let anchor = missing ? recoveryNeighbor(request.anchorID ?? request.beforeID) : items.first?.id
                let recovery = AiHistoryPageRequest(anchorID: anchor)
                let pages: [CollectionPageResponse<Item>]
                do {
                    pages = try await read(recovery, refill: true, owner: owner, readID: readID,
                        missingID: missing ? request.anchorID ?? request.beforeID : nil)
                } catch {
                    if (error as? APIError)?.statusCode == 404 {
                        try await proveAuthority()
                        guard owns(owner, readID) else { return false }
                        throw ReadFailure.missingAnchor
                    }
                    throw error
                }
                guard owns(owner, readID) else { return false }
                if missing {
                    try await proveAuthority()
                    guard owns(owner, readID) else { return false }
                }
                try publish(pages, request: recovery, direction: .refresh,
                            missingID: missing ? request.anchorID ?? request.beforeID : nil)
            }
            authorityDenied = false
            pendingRefill = nil
            retryAt = nil
            return true
        } catch is CancellationError {
        } catch {
            if owns(owner, readID) { fail(error) }
        }
        return false
    }

    private func owns(_ owner: UUID, _ readID: UUID) -> Bool {
        !closed && generation == owner && activeRead == readID
    }

    private func makeRequest(_ direction: Direction) -> AiHistoryPageRequest {
        switch direction {
        case .refresh: pendingRefill?.request ?? AiHistoryPageRequest(anchorID: hasEarlier ? items.first?.id : nil)
        case .next: AiHistoryPageRequest(cursor: cursor, anchorID: cursor == nil ? items.last?.id : forwardAnchorID,
                                         collectionVersion: collectionVersion)
        case .previous: AiHistoryPageRequest(beforeID: items.first?.id, collectionVersion: collectionVersion)
        }
    }

    private func recoveryNeighbor(_ missing: Int64?) -> Int64? {
        if let visibleID, visibleID != missing, items.contains(where: { $0.id == visibleID }) { return visibleID }
        if let neighbor = items.first(where: { visibleIDs.contains($0.id) && $0.id != missing }) { return neighbor.id }
        guard let index = items.firstIndex(where: { $0.id == missing }) else { return items.first?.id }
        return items.dropFirst(index + 1).first?.id ?? items.prefix(index).last?.id
    }

    private func proveAuthority() async throws {
        do { try await confirmAuthority() }
        catch is CancellationError { throw CancellationError() }
        catch { throw APIError.requestFailed(403, "Kora history access could not be confirmed. Refresh to try again.") }
    }

    private func read(_ request: AiHistoryPageRequest, refill: Bool, owner: UUID,
                      readID: UUID, missingID: Int64? = nil) async throws -> [CollectionPageResponse<Item>] {
        var pages: [CollectionPageResponse<Item>]
        var reads = 0
        if refill, let pendingRefill {
            pages = pendingRefill.pages
        } else {
            pages = [try await validated(request)]
            reads = 1
        }
        guard owns(owner, readID), let first = pages.first else { throw CancellationError() }
        var next = pages.last?.nextCursor
        var seen = Set(pages.dropLast().compactMap(\.nextCursor))
        var rowIDs = Set(pages.flatMap(\.items).map(\.id))
        var count = pages.reduce(0) { $0 + $1.items.count }
        let target = refill ? min(300, items.count) : 0
        // A newer head can contain more rows than the old window yet still
        // omit its visible/pinned anchor. Refill to preserve those rows too,
        // with the same per-operation request budget and retention bound.
        let protected = refill ? protectedIDs.subtracting(missingID.map { [$0] } ?? [])
            .intersection(Set(items.map(\.id))) : []
        while count < 300, count < target || !protected.isSubset(of: rowIDs),
              reads < PagedRefillPolicy.maximumReads, let nextCursor = next {
            try Task.checkCancellation()
            guard owns(owner, readID) else { throw CancellationError() }
            guard seen.insert(nextCursor).inserted else { throw ReadFailure.shape }
            let page = try await validated(AiHistoryPageRequest(cursor: nextCursor,
                anchorID: request.anchorID, collectionVersion: first.collectionVersion))
            guard owns(owner, readID) else { throw CancellationError() }
            reads += 1
            guard first.collectionVersion == page.collectionVersion else { throw ReadFailure.revision }
            guard page.items.allSatisfy({ rowIDs.insert($0.id).inserted }) else { throw ReadFailure.shape }
            pages.append(page)
            count += page.items.count
            next = page.nextCursor
        }
        if refill, count >= 300, !protected.isSubset(of: rowIDs) {
            // Do not accumulate an unbounded staged head or trap refresh at
            // the same 300-row boundary. Rebase at the old owned anchor;
            // Newer chats keeps the newly inserted head reachable.
            throw ReadFailure.protectedRows
        }
        return pages
    }

    private func validated(_ request: AiHistoryPageRequest) async throws -> CollectionPageResponse<Item> {
        let page = try await readPage(request)
        try Task.checkCancellation()
        guard !page.collectionVersion.isEmpty, page.items.count <= 50,
              page.items.allSatisfy({ $0.id > 0 }), Set(page.items.map(\.id)).count == page.items.count,
              page.nextCursor.map({ !$0.isEmpty && $0 != request.cursor }) ?? true,
              !page.items.isEmpty || page.nextCursor == nil,
              request.cursor != nil || page.totalCount.map({ $0 >= page.items.count }) == true,
              request.anchorID == nil && request.beforeID == nil || page.isAnchoredWindow == true,
              request.cursor != nil || request.anchorID == nil || page.items.first?.id == request.anchorID,
              request.beforeID == nil || !page.items.contains(where: { $0.id == request.beforeID }) else {
            throw ReadFailure.shape
        }
        return page
    }

    private func publish(_ pages: [CollectionPageResponse<Item>], request: AiHistoryPageRequest,
                         direction: Direction, missingID: Int64? = nil) throws {
        guard let first = pages.first, let last = pages.last else { throw ReadFailure.shape }
        if direction != .refresh, collectionVersion != first.collectionVersion { throw ReadFailure.revision }
        var incoming = pages.flatMap(\.items)
        guard Set(incoming.map(\.id)).count == incoming.count else { throw ReadFailure.shape }
        if direction == .next, request.cursor == nil, let anchor = request.anchorID, anchor == items.last?.id {
            incoming.removeFirst()
            guard !incoming.isEmpty || last.nextCursor == nil else { throw ReadFailure.shape }
        }
        if direction != .refresh, !Set(incoming.map(\.id)).isDisjoint(with: Set(items.map(\.id))) { throw ReadFailure.shape }
        var combined: [Item]
        switch direction {
        case .refresh: combined = incoming
        case .next: combined = items + incoming
        case .previous: combined = incoming + items
        }
        var keptUnchangedTail = false
        if direction == .refresh, last.nextCursor != nil {
            if incoming.count < items.count, collectionVersion == first.collectionVersion,
               incoming.map(\.id) == Array(items.prefix(incoming.count).map(\.id)) {
                combined = incoming + items.dropFirst(incoming.count)
                keptUnchangedTail = true
            } else {
                let protected = protectedIDs.subtracting(missingID.map { [$0] } ?? [])
                    .intersection(Set(items.map(\.id)))
                if !protected.isSubset(of: Set(incoming.map(\.id))) {
                    pendingRefill = (request, pages)
                    throw ReadFailure.refillPending
                }
            }
        }
        let excess = max(0, combined.count - 300)
        let removed = direction == .previous ? Array(combined.suffix(excess)) : Array(combined.prefix(excess))
        guard Set(removed.map(\.id)).isDisjoint(with: protectedIDs) else { throw ReadFailure.protectedRows }
        let retained = direction == .previous ? Array(combined.prefix(300)) : Array(combined.suffix(300))
        if direction == .refresh {
            let oldProtected = protectedIDs.subtracting(missingID.map { [$0] } ?? [])
                .intersection(Set(items.map(\.id)))
            guard oldProtected.isSubset(of: Set(retained.map(\.id))) else { throw ReadFailure.protectedRows }
        }
        let droppedHead = retained.first?.id != combined.first?.id
        let droppedTail = retained.last?.id != combined.last?.id
        items = retained
        let retainedIDs = Set(retained.map(\.id))
        visibleIDs.formIntersection(retainedIDs)
        pinnedIDs.formIntersection(retainedIDs)
        if let missingID {
            visibleIDs.remove(missingID)
            pinnedIDs.remove(missingID)
            if visibleID == missingID { visibleID = request.anchorID }
        }
        totalCount = first.totalCount ?? totalCount
        collectionVersion = first.collectionVersion
        switch direction {
        case .refresh:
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
        restorationID = visibleID.flatMap { id in retained.contains(where: { $0.id == id }) ? id : nil }
        restorationGeneration = UUID()
    }

    private var protectedIDs: Set<Int64> {
        visibleIDs.union(pinnedIDs).union(visibleID.map { [$0] } ?? [])
    }

    private func canShift(_ direction: Direction) -> Bool {
        guard direction != .refresh, items.count >= 300 else { return true }
        let removed = direction == .previous ? Array(items.suffix(50)) : Array(items.prefix(50))
        return Set(removed.map(\.id)).isDisjoint(with: protectedIDs)
    }

    private func recoverable(_ error: Error, request: AiHistoryPageRequest) -> Bool {
        if let error = error as? ReadFailure, case .revision = error { return true }
        if let error = error as? ReadFailure, case .protectedRows = error,
           request.cursor == nil, request.anchorID == nil, request.beforeID == nil { return true }
        guard let api = error as? APIError else { return false }
        return api.statusCode == 409 && api.problemCode == "paging_collection_changed"
            || api.statusCode == 400 && api.problemCode == "paging_cursor_invalid" && request.cursor != nil
            || api.statusCode == 404 && api.problemCode == "paging_resource_not_found"
                && (request.anchorID != nil || request.beforeID != nil)
    }

    private func fail(_ error: Error) {
        if let failure = error as? ReadFailure, case .refillPending = failure {
            errorMessage = PagedRefillPolicy.continuationMessage
            return
        }
        pendingRefill = nil
        if error is ReadFailure {
            errorMessage = "Kora history could not be refreshed. Your loaded chats are unchanged. Refresh to try again."
            return
        }
        if let status = (error as? APIError)?.statusCode {
            if [401, 402, 403, 404].contains(status) { authorityDenied = true; clearRows() }
            if status == 429 { retryAt = now().addingTimeInterval(60) }
        }
        errorMessage = APIError.userFacingMessage(for: error)
    }

    private func clearRows() {
        pendingRefill = nil
        items = []
        totalCount = nil
        collectionVersion = nil
        cursor = nil
        forwardAnchorID = nil
        hasEarlier = false
        hasMore = false
        visibleIDs = []
        visibleID = nil
        pinnedIDs = []
        restorationID = nil
    }
}
