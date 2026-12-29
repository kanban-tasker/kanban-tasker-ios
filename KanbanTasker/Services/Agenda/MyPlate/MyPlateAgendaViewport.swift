import Foundation
import Observation

@MainActor
private final class MyPlateAuthorityFence {
    // Keep teardown off the early-iOS-26 isolated-deinit runtime path (swift#88036).
    // Cancellation and authority retirement remain explicit lifecycle operations.
    nonisolated deinit {}
    var unconfirmed = false
}

/// A bounded server-ordered surface. Header identity is opaque and never a write destination.
@MainActor
@Observable
final class MyPlateAgendaViewport {
    // Keep teardown off the early-iOS-26 isolated-deinit runtime path (swift#88036).
    // Cancellation and authority retirement remain explicit lifecycle operations.
    nonisolated deinit {}
    private(set) var summary: MyPlateSummary?
    private(set) var groups: [MyPlateDisplayGroup] = []
    private(set) var tasks: [String: AgendaTaskWindow] = [:]
    private(set) var query: MyPlatePageQuery?
    private(set) var hasEarlier = false
    private(set) var hasMore = false
    private(set) var isLoading = false
    private(set) var errorMessage: String?
    private(set) var retryAt: Date?
    private(set) var failureStatusCode: Int?
    private(set) var hasLostAuthority = false
    private(set) var retiredPresentationNeighbors: [String: String] = [:]
    var visibleGroupKeys: Set<String> = []
    @ObservationIgnored private let now: () -> Date
    @ObservationIgnored private var generation = UUID()
    @ObservationIgnored private var context: String?
    @ObservationIgnored private var acceptedRevision: Int?
    @ObservationIgnored private var api: (any MyPlatePagingAPIProviding)?
    @ObservationIgnored private var refreshTask: Task<Void, Never>?
    @ObservationIgnored private var activeInput: Input?
    @ObservationIgnored private var pendingInput: Input?
    @ObservationIgnored private var headerRead = false
    @ObservationIgnored private var headerIdleWaiter: CheckedContinuation<Void, Never>?
    @ObservationIgnored private var automaticRecoveryUsed = false
    @ObservationIgnored private var authorityFence: MyPlateAuthorityFence?
    @ObservationIgnored private var refillStage: RefillStage?
    private let pageSize = 5
    private let maximumHeaders = 10

    private struct Input {
        let api: any MyPlatePagingAPIProviding
        let query: MyPlatePageQuery
        let revision: Int
    }

    private struct RefillStage {
        let revision: Int
        let query: MyPlatePageQuery
        let summary: MyPlateSummary
        let headers: CollectionPageResponse<MyPlateGroup>
        let windows: [String: AgendaTaskWindow]
        let authority: MyPlateAuthorityFence
    }

    init(now: @escaping () -> Date = Date.init) { self.now = now }

    func close() {
        generation = UUID()
        refreshTask?.cancel(); refreshTask = nil
        headerIdleWaiter?.resume(); headerIdleWaiter = nil
        activeInput = nil; pendingInput = nil; context = nil; api = nil
        clearRows()
        isLoading = false; headerRead = false; errorMessage = nil; retryAt = nil; failureStatusCode = nil
        automaticRecoveryUsed = false
    }

    func refresh(api: any MyPlatePagingAPIProviding, selection: MyPlatePageQuery, revision: Int,
                 accountIdentity: String, force: Bool = false, automatic: Bool = false) async {
        let identity = "\(accountIdentity):\(selection.selectionIdentity)"
        if context != identity { close(); context = identity }
        let input = Input(api: api, query: selection, revision: revision)
        if let refreshTask {
            if activeInput?.revision != revision || force { pendingInput = input }
            await refreshTask.value
            return
        }
        guard force || acceptedRevision != revision || summary == nil,
              retryAt.map({ $0 <= now() }) ?? true else { return }
        if force && !automatic { automaticRecoveryUsed = false }
        let owner = generation
        let task = Task { @MainActor [weak self] in
            guard let self else { return }
            if self.headerRead { await withCheckedContinuation { self.headerIdleWaiter = $0 } }
            var next: Input? = self.pendingInput ?? input
            self.pendingInput = nil
            while let current = next, self.generation == owner, !Task.isCancelled {
                self.activeInput = current; self.pendingInput = nil
                await self.load(current, owner: owner)
                next = self.pendingInput
            }
            if self.generation == owner { self.activeInput = nil; self.refreshTask = nil }
        }
        refreshTask = task
        await task.value
    }

    func synchronizeFailures() {
        if authorityFence?.unconfirmed == true || tasks.values.contains(where: { $0.authorityDenied }) {
            let message = tasks.values.first(where: { $0.errorMessage != nil })?.errorMessage
            clearRows(); hasLostAuthority = true; errorMessage = message
        }
    }

    func needsAutomaticRecovery() -> Bool {
        synchronizeFailures()
        guard !automaticRecoveryUsed, failureStatusCode == 409 || tasks.values.contains(where: { $0.failureStatusCode == 409 }) else { return false }
        automaticRecoveryUsed = true
        return true
    }

    func loadNextGroups() async { await shiftHeaders(backward: false) }
    func loadPreviousGroups() async { await shiftHeaders(backward: true) }

    private func load(_ input: Input, owner: UUID) async {
        isLoading = true; errorMessage = nil; failureStatusCode = nil
        defer { if generation == owner { isLoading = false } }
        if refillStage?.revision != input.revision {
            refillStage?.windows.values.forEach { $0.close() }
            refillStage = nil
        }
        for attempt in 0..<2 {
            let authority = refillStage?.authority ?? MyPlateAuthorityFence()
            var staged = refillStage?.windows ?? [:]
            var frozenQuery: MyPlatePageQuery?
            var frozenSummary: MyPlateSummary?
            var frozenHeaders: CollectionPageResponse<MyPlateGroup>?
            var accepted = false
            var keptStage = false
            var unconfirmedAuthority = false
            defer { if !accepted && !keptStage { staged.values.forEach { $0.close() } } }
            do {
                var freshQuery = refillStage?.query ?? input.query
                if refillStage == nil { freshQuery.collectionVersion = nil }
                let fresh = try await input.api.getMyPlateSummary(freshQuery)
                try ensureOwner(owner)
                guard fresh.isValid else { throw mismatch() }
                if let stage = refillStage, stage.summary != fresh {
                    throw APIError.requestFailed(409, "Updates changed while refreshing. Please try again.")
                }
                freshQuery.collectionVersion = fresh.collectionVersion
                let pinned = freshQuery
                let anchor = hasEarlier ? groups.first?.key : nil
                let page: CollectionPageResponse<MyPlateGroup>
                if let stage = refillStage { page = stage.headers }
                else {
                    page = try await readHeaders(api: input.api, query: pinned, anchor: anchor,
                        targetCount: max(pageSize, groups.count), owner: owner, unconfirmedAuthority: &unconfirmedAuthority)
                }
                frozenQuery = pinned
                frozenSummary = fresh
                frozenHeaders = page
                try ensureOwner(owner)
                var previousWindows: [String: AgendaTaskWindow] = [:]
                var retainedOldKeys = Set<String>()
                var displayed: [MyPlateDisplayGroup] = []
                let matchedGroups = previousGroups(for: page.items, grouping: pinned.grouping)
                for group in page.items {
                    let previousGroup = matchedGroups[group.key]
                    let previous = previousGroup.flatMap { tasks[$0.key] }
                    if let previousGroup { retainedOldKeys.insert(previousGroup.key) }
                    if let previous { previousWindows[group.key] = previous }
                    displayed.append(MyPlateDisplayGroup(header: group, id: previousGroup?.id ?? UUID().uuidString))
                    let resumed = staged[group.key]
                    let window = resumed ?? AgendaTaskWindow(readPage: { request in
                        try await Self.readTaskPage(api: input.api, query: pinned, groupKey: group.key, page: request, authority: authority)
                    }, retaining: previous)
                    staged[group.key] = window
                    if resumed == nil || window.errorMessage != nil || window.hasPendingRefill {
                        guard await window.refresh() else { throw windowFailure(window) }
                    }
                    try ensureOwner(owner)
                    guard window.collectionVersion == fresh.collectionVersion, window.totalCount == group.totalCount else { throw mismatch() }
                }
                try await reconcileMissingPins(api: input.api, query: pinned, previous: previousWindows, staged: staged, owner: owner,
                    unconfirmedAuthority: &unconfirmedAuthority)
                let retiredKeys = try await proveMissingGroups(api: input.api, query: pinned,
                    retainedOldKeys: retainedOldKeys, headersComplete: page.isAnchoredWindow != true && page.nextCursor == nil,
                    owner: owner, unconfirmedAuthority: &unconfirmedAuthority)
                if unconfirmedAuthority {
                    let proof = try await input.api.getMyPlateSummary(pinned)
                    try ensureOwner(owner)
                    guard proof == fresh else { throw mismatch() }
                    unconfirmedAuthority = false
                }
                if pendingInput != nil { return }
                // No await follows this sample of the latest scroll/editor owners.
                for (key, window) in staged {
                    if let previous = previousWindows[key], !window.retainViewport(from: previous) { throw mismatch() }
                }
                let retainedKeys = Set(page.items.map(\.key))
                guard groups.filter({ !retainedOldKeys.contains($0.key) && !retiredKeys.contains($0.key) })
                    .allSatisfy({ !isProtected($0.key) }) else { throw mismatch() }
                let earlier = page.isAnchoredWindow == true
                let liveVisibleKeys = Set(displayed.filter { fresh in
                    groups.contains { old in old.id == fresh.id && visibleGroupKeys.contains(old.key) }
                }.map(\.key)).intersection(retainedKeys)
                let neighbors = retiredNeighbors(for: displayed)
                refillStage = nil
                clearRows()
                groups = displayed; tasks = staged; summary = fresh; query = pinned; api = input.api
                authorityFence = authority
                visibleGroupKeys = liveVisibleKeys
                retiredPresentationNeighbors = neighbors
                hasEarlier = earlier; hasMore = page.nextCursor != nil
                acceptedRevision = input.revision; retryAt = nil; failureStatusCode = nil; accepted = true
                return
            } catch is CancellationError { return }
            catch {
                guard generation == owner else { return }
                let status = (error as? APIError)?.statusCode
                if attempt == 0 && status == 409 && !unconfirmedAuthority && !authority.unconfirmed {
                    refillStage = nil; continue
                }
                if !unconfirmedAuthority, !authority.unconfirmed, status == 503,
                   staged.values.contains(where: { $0.hasPendingRefill }),
                   let frozenQuery, let frozenSummary, let frozenHeaders {
                    refillStage = RefillStage(revision: input.revision, query: frozenQuery,
                        summary: frozenSummary, headers: frozenHeaders, windows: staged, authority: authority)
                    keptStage = true
                } else { refillStage = nil }
                if unconfirmedAuthority || authority.unconfirmed || error is AuthError || status.map({ [401, 402, 403, 404].contains($0) }) == true {
                    clearRows(); hasLostAuthority = true
                }
                record(error)
                if keptStage { errorMessage = PagedRefillPolicy.continuationMessage }
                return
            }
        }
    }

    private func readHeaders(api: any MyPlatePagingAPIProviding, query: MyPlatePageQuery, anchor: String?,
                             targetCount: Int, owner: UUID, unconfirmedAuthority: inout Bool) async throws -> CollectionPageResponse<MyPlateGroup> {
        var first: CollectionPageResponse<MyPlateGroup>
        var requestedAnchor = anchor
        do {
            first = try await api.getMyPlateGroupPage(query, page: MyPlateGroupRequest(anchorKey: anchor))
        } catch {
            guard anchor != nil, isMissing(error) else { throw error }
            unconfirmedAuthority = true
            requestedAnchor = try await replacementHeaderAnchor(api: api, query: query, owner: owner)
            first = try await api.getMyPlateGroupPage(query, page: MyPlateGroupRequest(anchorKey: requestedAnchor))
        }
        try ensureOwner(owner)
        guard !first.items.isEmpty || first.nextCursor == nil else { throw mismatch() }
        var items = first.items, next = first.nextCursor, seen = Set<String>(), reads = 1
        while items.count < min(maximumHeaders, targetCount), let continuation = next {
            // Each short page must add at least one header. This caps a refill
            // at ten reads without limiting total forward/reverse reachability.
            guard reads < maximumHeaders, seen.insert(continuation).inserted else { throw mismatch() }
            let page = try await api.getMyPlateGroupPage(query,
                page: MyPlateGroupRequest(cursor: continuation, anchorKey: requestedAnchor))
            try ensureOwner(owner)
            reads += 1
            let known = Set(items.map(\.key))
            guard page.collectionVersion == first.collectionVersion,
                  !page.items.isEmpty || page.nextCursor == nil,
                  page.items.allSatisfy({ !known.contains($0.key) }),
                  Set(page.items.map(\.key)).count == page.items.count else { throw mismatch() }
            items += page.items; next = page.nextCursor
        }
        guard items.count <= maximumHeaders, Set(items.map(\.key)).count == items.count else { throw mismatch() }
        return CollectionPageResponse(items: items, nextCursor: next, collectionVersion: first.collectionVersion,
            totalCount: first.totalCount, isAnchoredWindow: requestedAnchor != nil)
    }

    private func replacementHeaderAnchor(api: any MyPlatePagingAPIProviding, query: MyPlatePageQuery,
                                          owner: UUID) async throws -> String? {
        guard let oldFirst = groups.first, let surviving = groups.dropFirst().first else { return nil }
        let predecessor = try await api.getMyPlateGroupPage(query,
            page: MyPlateGroupRequest(pageSize: 1, beforeKey: surviving.key))
        try ensureOwner(owner)
        if let nearest = predecessor.items.first, nearest.title.utf8.elementsEqual(oldFirst.title.utf8) {
            return nearest.key
        }
        return surviving.key
    }

    private func reconcileMissingPins(api: any MyPlatePagingAPIProviding, query: MyPlatePageQuery,
                                      previous: [String: AgendaTaskWindow], staged: [String: AgendaTaskWindow], owner: UUID,
                                      unconfirmedAuthority: inout Bool) async throws {
        var budget = maximumHeaders * 4
        for (key, previous) in previous {
            guard let fresh = staged[key] else { continue }
            let oldIDs = Set(previous.items.map(\.id)), freshIDs = Set(fresh.items.map(\.id))
            var protected = previous.pinnedTaskIDs.intersection(oldIDs)
            if let id = previous.visibleTaskID, oldIDs.contains(id) { protected.insert(id) }
            let missing = protected.subtracting(freshIDs)
            guard missing.count <= 4, missing.count <= budget else { throw mismatch() }
            for id in missing.sorted() {
                budget -= 1
                do {
                    _ = try await api.getMyPlateGroupTaskPage(query, groupKey: key, page: BoardPageRequest(anchorID: id))
                    throw mismatch()
                } catch {
                    try ensureOwner(owner)
                    guard isMissing(error) else { throw error }
                    unconfirmedAuthority = true
                    previous.retireAcknowledgedItem(id, survivingIDs: freshIDs)
                }
            }
        }
    }

    private func previousGroups(for fresh: [MyPlateGroup], grouping: MyPlateGrouping) -> [String: MyPlateDisplayGroup] {
        var matches: [String: MyPlateDisplayGroup] = [:]
        var used = Set<String>()
        if grouping == .board || grouping == .column {
            for group in fresh {
                let old = groups.filter { $0.title.utf8.elementsEqual(group.title.utf8) }
                let sameTitle = fresh.filter { $0.title.utf8.elementsEqual(group.title.utf8) }
                if old.count == 1, sameTitle.count == 1, let previous = old.first, used.insert(previous.key).inserted {
                    matches[group.key] = previous
                }
            }
        }
        // A still-present key may represent a renamed group, but cannot take the
        // presentation already matched to another group's exact surviving label.
        for group in fresh where matches[group.key] == nil {
            if let previous = groups.first(where: { $0.key == group.key && !used.contains($0.key) }) {
                matches[group.key] = previous; used.insert(previous.key)
            }
        }
        return matches
    }

    private func proveMissingGroups(api: any MyPlatePagingAPIProviding, query: MyPlatePageQuery,
                                    retainedOldKeys: Set<String>, headersComplete: Bool, owner: UUID,
                                    unconfirmedAuthority: inout Bool) async throws -> Set<String> {
        var retired = Set<String>()
        for group in groups where !retainedOldKeys.contains(group.key) && isProtected(group.key) {
            guard retired.count < maximumHeaders else { throw mismatch() }
            do {
                _ = try await api.getMyPlateGroupTaskPage(query, groupKey: group.key, page: BoardPageRequest())
                throw mismatch()
            } catch {
                try ensureOwner(owner)
                guard isMissing(error) else { throw error }
                unconfirmedAuthority = true
                // A revision-bound key404 cannot establish semantic absence when
                // the surviving exact-label header might be outside this slice.
                if !headersComplete {
                    _ = try await api.getMyPlateSummary(query)
                    try ensureOwner(owner)
                    unconfirmedAuthority = false
                    throw mismatch()
                }
                retired.insert(group.key)
            }
        }
        return retired
    }

    private func retiredNeighbors(for fresh: [MyPlateDisplayGroup]) -> [String: String] {
        let surviving = Set(fresh.map(\.id))
        var neighbors: [String: String] = [:]
        for (index, group) in groups.enumerated() where !surviving.contains(group.id) {
            let next = groups.dropFirst(index + 1).first(where: { surviving.contains($0.id) })
                ?? groups.prefix(index).last(where: { surviving.contains($0.id) })
            if let next { neighbors[group.id] = next.id }
        }
        return neighbors
    }

    private func shiftHeaders(backward: Bool) async {
        guard !headerRead, refreshTask == nil, !isLoading, errorMessage == nil,
              backward ? hasEarlier : hasMore, let api, let query, let authority = authorityFence else { return }
        let safeIncoming = safeHeaderCapacity(backward: backward)
        guard safeIncoming > 0 else { return }
        let owner = generation
        headerRead = true
        defer {
            if generation == owner {
                headerRead = false
                headerIdleWaiter?.resume(); headerIdleWaiter = nil
            }
        }
        var staged: [String: AgendaTaskWindow] = [:]
        var accepted = false
        defer { if !accepted { staged.values.forEach { $0.close() } } }
        do {
            // Cursor signatures bind page size. Adaptive reads always seek real
            // boundaries; the inclusive forward read reserves one repeated tail.
            let request = backward ? MyPlateGroupRequest(pageSize: safeIncoming, beforeKey: groups.first?.key)
                : MyPlateGroupRequest(pageSize: safeIncoming + 1, anchorKey: groups.last?.key)
            let page = try await readShiftPage(api: api, query: query, request: request, authority: authority)
            try ensureOwner(owner)
            var incoming = page.items
            if !backward, incoming.first?.key == request.anchorKey { incoming.removeFirst() }
            let oldKeys = Set(groups.map(\.key))
            guard incoming.allSatisfy({ !oldKeys.contains($0.key) }) else { throw mismatch() }
            for group in incoming {
                let window = AgendaTaskWindow(readPage: { request in
                    try await Self.readTaskPage(api: api, query: query, groupKey: group.key, page: request, authority: authority)
                })
                staged[group.key] = window
                guard await window.refresh() else { throw windowFailure(window) }
                try ensureOwner(owner)
                guard window.totalCount == group.totalCount, window.collectionVersion == query.collectionVersion else { throw mismatch() }
            }
            let displayed = incoming.map { MyPlateDisplayGroup(header: $0, id: UUID().uuidString) }
            let combined = backward ? displayed + groups : groups + displayed
            let excess = max(0, combined.count - maximumHeaders)
            let removed = backward ? Array(combined.suffix(excess)) : Array(combined.prefix(excess))
            guard removed.allSatisfy({ !isProtected($0.key) }) else { throw mismatch() }
            let retained = backward ? Array(combined.prefix(maximumHeaders)) : Array(combined.suffix(maximumHeaders))
            for group in removed { tasks.removeValue(forKey: group.key)?.close() }
            tasks.merge(staged) { _, fresh in fresh }; groups = retained
            if backward {
                hasEarlier = page.nextCursor != nil
                if excess > 0 { hasMore = true }
            } else {
                hasEarlier = hasEarlier || excess > 0
                hasMore = page.nextCursor != nil
            }
            accepted = true
        } catch is CancellationError { }
        catch {
            guard generation == owner else { return }
            if authority.unconfirmed || error is AuthError || (error as? APIError)?.statusCode.map({ [401, 402, 403, 404].contains($0) }) == true {
                clearRows(); hasLostAuthority = true
            }
            record(error)
        }
    }

    private func safeHeaderCapacity(backward: Bool) -> Int {
        let edge = backward ? Array(groups.reversed()) : groups
        let evictable = edge.prefix(while: { !isProtected($0.key) }).count
        return min(pageSize, max(0, maximumHeaders - groups.count) + evictable)
    }

    private func isProtected(_ key: String) -> Bool {
        visibleGroupKeys.contains(key) || tasks[key].map({ window in
            let ids = Set(window.items.map(\.id))
            return window.visibleTaskID.map(ids.contains) == true || !window.pinnedTaskIDs.intersection(ids).isEmpty
        }) == true
    }
    private func ensureOwner(_ owner: UUID) throws {
        try Task.checkCancellation()
        guard generation == owner else { throw CancellationError() }
    }
    private func isMissing(_ error: Error) -> Bool {
        let api = error as? APIError
        return api?.statusCode == 404 && api?.problemCode == "paging_resource_not_found"
    }
    private func mismatch() -> Error { APIError.requestFailed(409, "My Plate changed while refreshing. Try again.") }
    private func windowFailure(_ window: AgendaTaskWindow) -> Error {
        APIError.requestFailed(window.failureStatusCode ?? 503, window.errorMessage ?? "My Plate could not be refreshed.")
    }
    private func record(_ error: Error) {
        errorMessage = APIError.userFacingMessage(for: error)
        failureStatusCode = (error as? APIError)?.statusCode
        if (error as? APIError)?.statusCode == 429 { retryAt = now().addingTimeInterval(60) }
    }

    private func readShiftPage(api: any MyPlatePagingAPIProviding, query: MyPlatePageQuery,
                               request: MyPlateGroupRequest, authority: MyPlateAuthorityFence) async throws -> CollectionPageResponse<MyPlateGroup> {
        do { return try await api.getMyPlateGroupPage(query, page: request) }
        catch {
            guard isMissing(error), request.anchorKey != nil || request.beforeKey != nil else { throw error }
            do { _ = try await api.getMyPlateSummary(query) }
            catch { authority.unconfirmed = true; throw error }
            throw mismatch()
        }
    }

    private static func readTaskPage(api: any MyPlatePagingAPIProviding, query: MyPlatePageQuery,
                                     groupKey: String, page: BoardPageRequest,
                                     authority: MyPlateAuthorityFence) async throws -> CollectionPageResponse<KanbanTask> {
        do { return try await api.getMyPlateGroupTaskPage(query, groupKey: groupKey, page: page) }
        catch {
            if error is AuthError { authority.unconfirmed = true; throw error }
            let failure = error as? APIError
            guard failure?.statusCode == 404, failure?.problemCode == "paging_resource_not_found",
                  page.anchorID != nil || page.beforeID != nil else { throw error }
            // The transport intentionally shares missing-anchor and lost-membership404.
            // Authorize the pinned owner before the generic window's one read recovery.
            do { _ = try await api.getMyPlateSummary(query) }
            catch { authority.unconfirmed = true; throw error }
            throw error
        }
    }
    private func clearRows() {
        refillStage?.windows.values.forEach { $0.close() }
        refillStage = nil
        tasks.values.forEach { $0.close() }; tasks = [:]; groups = []; summary = nil; query = nil
        hasEarlier = false; hasMore = false; acceptedRevision = nil
        visibleGroupKeys = []; authorityFence = nil; retiredPresentationNeighbors = [:]; hasLostAuthority = false
    }
}
