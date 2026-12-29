import Foundation
import Observation

@MainActor
@Observable
final class HomeAgendaViewport {
    // Keep teardown off the early-iOS-26 isolated-deinit runtime path (swift#88036).
    // Cancellation and authority retirement remain explicit lifecycle operations.
    nonisolated deinit {}
    private(set) var summary: HomeAgendaSummary?
    private(set) var tasks: [HomeTaskSection: AgendaTaskWindow] = [:]
    private(set) var listItems: AgendaListItemWindow?
    private(set) var isLoading = false
    private(set) var errorMessage: String?
    private(set) var retryAt: Date?
    var pendingListItemIDs: Set<Int> = []
    @ObservationIgnored private let now: () -> Date
    @ObservationIgnored private var generation = UUID()
    @ObservationIgnored private var contextIdentity: String?
    @ObservationIgnored private var acceptedRevision: Int?
    @ObservationIgnored private var refreshTask: Task<Void, Never>?
    @ObservationIgnored private var activeRevision: Int?
    @ObservationIgnored private var pendingRefresh: RefreshInput?
    @ObservationIgnored private var automaticRebaseUsed = false
    @ObservationIgnored private var refillStage: RefillStage?

    private struct RefillStage {
        let revision: Int
        let query: HomePageQuery
        let summary: HomeAgendaSummary
        let tasks: [HomeTaskSection: AgendaTaskWindow]
        let list: AgendaListItemWindow?
    }

    private struct RefreshInput {
        let api: any HomePagingAPIProviding
        let scope: AgendaScope
        let workspaceID: Int?
        let timeZoneID: String
        let revision: Int
    }

    init(now: @escaping () -> Date = Date.init) { self.now = now }

    func close() {
        refillStage?.tasks.values.forEach { $0.close() }
        refillStage?.list?.close()
        refillStage = nil
        generation = UUID()
        refreshTask?.cancel()
        refreshTask = nil
        pendingRefresh = nil
        activeRevision = nil
        clearRows()
        contextIdentity = nil
        isLoading = false
        errorMessage = nil
        retryAt = nil
        automaticRebaseUsed = false
        pendingListItemIDs = []
    }

    func refresh(api: any HomePagingAPIProviding, scope: AgendaScope, workspaceID: Int?,
                 timeZoneID: String, revision: Int, accountIdentity: String, force: Bool = false,
                 automatic: Bool = false) async {
        let context = "\(accountIdentity):\(scope.rawValue):\(scope == .current ? workspaceID ?? 0 : 0):\(timeZoneID)"
        if contextIdentity != context { close(); contextIdentity = context }
        let input = RefreshInput(api: api, scope: scope, workspaceID: workspaceID, timeZoneID: timeZoneID, revision: revision)
        if let refreshTask {
            if activeRevision != revision || force { pendingRefresh = input }
            await refreshTask.value
            return
        }
        guard force || acceptedRevision != revision || summary == nil else { return }
        guard retryAt.map({ $0 <= now() }) ?? true else { return }
        if force && !automatic { automaticRebaseUsed = false }
        let owner = generation
        let task = Task { @MainActor [weak self] in
            guard let self else { return }
            var next: RefreshInput? = input
            while let current = next, self.generation == owner, !Task.isCancelled {
                self.activeRevision = current.revision
                self.pendingRefresh = nil
                await self.load(current, owner: owner)
                next = self.pendingRefresh
            }
            if self.generation == owner { self.activeRevision = nil; self.refreshTask = nil }
        }
        refreshTask = task
        await task.value
    }

    func synchronizeFailure() {
        let denied = tasks.values.first(where: { $0.authorityDenied })
        if denied != nil || listItems?.authorityDenied == true {
            let message = denied?.errorMessage ?? listItems?.errorMessage
            clearRows()
            errorMessage = message
        }
    }

    func needsAutomaticRebase() -> Bool {
        synchronizeFailure()
        guard !automaticRebaseUsed,
              tasks.values.contains(where: { $0.failureStatusCode == 409 }) || listItems?.failureStatusCode == 409 else { return false }
        automaticRebaseUsed = true
        return true
    }

    private func load(_ input: RefreshInput, owner: UUID) async {
        isLoading = true
        errorMessage = nil
        defer { if generation == owner { isLoading = false } }
        var authorityUnconfirmed = false
        if refillStage?.revision != input.revision {
            refillStage?.tasks.values.forEach { $0.close() }
            refillStage?.list?.close()
            refillStage = nil
        }
        for attempt in 0..<2 {
            var stagedTasks = refillStage?.tasks ?? [:]
            var stagedList = refillStage?.list
            var frozenQuery: HomePageQuery?
            var frozenSummary: HomeAgendaSummary?
            var accepted = false
            var keptStage = false
            defer {
                if !accepted && !keptStage { stagedTasks.values.forEach { $0.close() }; stagedList?.close() }
            }
            do {
                // A resumed cursor must keep its original predicate/asOf and
                // revision. Confirm that pinned summary before using staged rows.
                var query = refillStage?.query ?? HomePageQuery(scope: input.scope, workspaceID: input.workspaceID,
                    asOf: now(), timeZoneID: input.timeZoneID)
                query.includeHomeBootstrap = refillStage == nil && tasks.isEmpty && listItems == nil
                var fresh = try await input.api.getHomeAgendaSummary(query)
                try Task.checkCancellation()
                guard generation == owner else { return }
                let bootstrap = query.includeHomeBootstrap ? fresh.homeBootstrap : nil
                fresh.homeBootstrap = nil
                query.includeHomeBootstrap = false
                let counts = fresh.homeCounts
                let version = fresh.collectionVersion
                guard !fresh.collectionVersion.isEmpty, fresh.homeCounts.isValid else { throw mismatch() }
                if let stage = refillStage,
                   stage.summary.collectionVersion != fresh.collectionVersion || stage.summary.homeCounts != fresh.homeCounts {
                    throw APIError.requestFailed(409, "Updates changed while refreshing. Please try again.")
                }
                query.collectionVersion = fresh.collectionVersion
                let pinnedQuery = query
                frozenQuery = pinnedQuery
                frozenSummary = fresh
                var reads: [@MainActor @Sendable () async throws -> Void] = []
                for section in HomeTaskSection.allCases {
                    let resumed = stagedTasks[section]
                    let window = resumed ?? AgendaTaskWindow(readPage: { page in
                        try await input.api.getHomeTaskPage(section: section, query: pinnedQuery, page: page)
                    }, retaining: tasks[section], initialPage: bootstrap?.page(for: section))
                    stagedTasks[section] = window
                    let needsRefresh = resumed == nil || window.errorMessage != nil || window.hasPendingRefill
                    reads.append {
                        if needsRefresh { try await self.refreshStagedWindow(window) }
                        try Task.checkCancellation()
                        guard window.collectionVersion == version,
                              window.totalCount == counts.count(for: section) else { throw self.mismatch() }
                    }
                }
                let resumedList = stagedList
                let list = resumedList ?? AgendaListItemWindow(readPage: { page in
                    try await input.api.getHomeListItemPage(query: pinnedQuery, page: page)
                }, retaining: listItems, initialPage: bootstrap?.listItems)
                stagedList = list
                let needsListRefresh = resumedList == nil || list.errorMessage != nil || list.hasPendingRefill
                reads.append {
                    if needsListRefresh { try await self.refreshStagedWindow(list) }
                    try Task.checkCancellation()
                    guard list.collectionVersion == version,
                          list.totalCount == counts.listItemsDueTodayCount else { throw self.mismatch() }
                }
                try await loadSections(reads)
                try Task.checkCancellation()
                guard generation == owner else { return }
                // Four task streams permit one visible row plus two editor/move pins each;
                // the list stream permits one visible row, never a batch of pending mutations.
                var lookupBudget = 13
                for (section, staged) in stagedTasks {
                    if let previous = tasks[section] {
                        try await reconcileRetiredRows(previous: previous, staged: staged, owner: owner,
                            maximumLookups: 3, excludedIDs: [], budget: &lookupBudget,
                            authorityUnconfirmed: &authorityUnconfirmed) { id in
                            try await input.api.getHomeTaskPage(section: section, query: pinnedQuery,
                                page: BoardPageRequest(anchorID: id))
                        }
                    }
                }
                if let previous = listItems {
                    try await reconcileRetiredRows(previous: previous, staged: list, owner: owner,
                        maximumLookups: 1, excludedIDs: pendingListItemIDs, budget: &lookupBudget,
                        authorityUnconfirmed: &authorityUnconfirmed) { id in
                        try await input.api.getHomeListItemPage(query: pinnedQuery, page: BoardPageRequest(anchorID: id))
                    }
                }
                if authorityUnconfirmed {
                    // Missing-anchor and revoked-current-workspace replies deliberately share
                    // a404 code. A fresh pinned summary establishes current authority before
                    // any staged rows publish; it cannot be inferred from the missing row.
                    let authorized = try await input.api.getHomeAgendaSummary(pinnedQuery)
                    try Task.checkCancellation()
                    guard generation == owner else { return }
                    guard authorized.collectionVersion == fresh.collectionVersion,
                          authorized.homeCounts == fresh.homeCounts else { throw mismatch() }
                    authorityUnconfirmed = false
                }
                try Task.checkCancellation()
                guard generation == owner else { return }
                if let pendingRefresh, pendingRefresh.revision != input.revision { return }
                // No further await after sampling every latest viewport and draft owner.
                for (section, staged) in stagedTasks {
                    if let previous = tasks[section], !staged.retainViewport(from: previous) { throw mismatch() }
                }
                if let previous = listItems, !list.retainViewport(from: previous) { throw mismatch() }
                // Counts and all independent windows become visible in one actor turn.
                refillStage = nil
                clearRows()
                tasks = stagedTasks
                listItems = list
                summary = fresh
                acceptedRevision = input.revision
                retryAt = nil
                accepted = true
                return
            } catch is CancellationError { return }
            catch {
                guard generation == owner else { return }
                let status = (error as? APIError)?.statusCode
                if attempt == 0 && status == 409 { refillStage = nil; continue }
                if !authorityUnconfirmed, status == 503,
                   stagedTasks.values.contains(where: { $0.hasPendingRefill }) || stagedList?.hasPendingRefill == true,
                   let frozenQuery, let frozenSummary {
                    refillStage = RefillStage(revision: input.revision, query: frozenQuery,
                        summary: frozenSummary, tasks: stagedTasks, list: stagedList)
                    keptStage = true
                } else { refillStage = nil }
                if authorityUnconfirmed && status != 409 { clearRows() }
                else if let status, [401, 402, 403, 404].contains(status) { clearRows() }
                errorMessage = keptStage ? PagedRefillPolicy.continuationMessage : APIError.userFacingMessage(for: error)
                if status == 429 { retryAt = now().addingTimeInterval(60) }
                return
            }
        }
    }

    /// Overlap independent windows, not cursor reads within a window. All outcomes
    /// settle before reconciliation/publication; an access denial must not be hidden
    /// by an earlier transient failure from a different section.
    private func loadSections(_ reads: [@MainActor @Sendable () async throws -> Void]) async throws {
        let failures = await withTaskGroup(of: (any Error)?.self) { group in
            var next = min(3, reads.count)
            var failures: [any Error] = []

            for read in reads.prefix(next) {
                group.addTask {
                    do {
                        try Task.checkCancellation()
                        try await read()
                        return nil
                    } catch { return error }
                }
            }

            for await failure in group {
                if let failure { failures.append(failure) }
                if next < reads.count, !Task.isCancelled {
                    let read = reads[next]
                    next += 1
                    group.addTask {
                        do {
                            try Task.checkCancellation()
                            try await read()
                            return nil
                        } catch { return error }
                    }
                }
            }
            return failures
        }

        try Task.checkCancellation()
        for statuses in [[401, 402, 403, 404], [429], [409]] {
            if let failure = failures.first(where: { statuses.contains(($0 as? APIError)?.statusCode ?? 0) }) {
                throw failure
            }
        }
        if let failure = failures.first { throw failure }
    }

    private func refreshStagedWindow<Item>(_ window: AgendaItemWindow<Item>) async throws {
        // Window refresh is single-flight and owns its own Task. Explicitly bridge
        // group cancellation to that staged owner, never to the visible old window.
        let accepted = await withTaskCancellationHandler {
            await window.refresh()
        } onCancel: {
            Task { @MainActor in window.close() }
        }
        try Task.checkCancellation()
        guard accepted else { throw stagedFailure(window) }
    }

    private func stagedFailure<Item: Decodable & Identifiable & Sendable>(_ window: AgendaItemWindow<Item>) -> Error where Item.ID == Int {
        APIError.requestFailed(window.failureStatusCode ?? 503, window.errorMessage ?? "Today could not be refreshed.")
    }

    private func reconcileRetiredRows<Item: Decodable & Identifiable & Sendable>(
        previous: AgendaItemWindow<Item>, staged: AgendaItemWindow<Item>, owner: UUID,
        maximumLookups: Int, excludedIDs: Set<Int>, budget: inout Int, authorityUnconfirmed: inout Bool,
        readAnchor: (Int) async throws -> CollectionPageResponse<Item>
    ) async throws where Item.ID == Int {
        let freshIDs = Set(staged.items.map(\.id)), oldIDs = Set(previous.items.map(\.id))
        var protected = previous.pinnedTaskIDs.intersection(oldIDs)
        if let visible = previous.visibleTaskID, oldIDs.contains(visible) { protected.insert(visible) }
        let missing = protected.subtracting(freshIDs)
        guard missing.isDisjoint(with: excludedIDs), missing.count <= maximumLookups,
              missing.count <= budget else { throw mismatch() }
        for id in missing.sorted() {
            budget -= 1
            do {
                _ = try await readAnchor(id)
                // An existing row moved outside this staged contiguous viewport. Keep usable
                // data/drafts rather than treating a reordered row as a removed member.
                throw mismatch()
            } catch {
                try Task.checkCancellation()
                guard generation == owner else { throw CancellationError() }
                guard let api = error as? APIError, api.statusCode == 404,
                      api.problemCode == "paging_resource_not_found" else { throw error }
                authorityUnconfirmed = true
                guard previous.pinnedTaskIDs.contains(id) || previous.visibleTaskID == id else { continue }
                // Neighbor retirement is tentative until the shared pinned authority
                // confirmation succeeds; this404 alone cannot distinguish denial.
                previous.retireAcknowledgedItem(id, survivingIDs: freshIDs)
            }
        }
    }

    private func mismatch() -> Error { APIError.requestFailed(502, "Today counts and rows could not be reconciled.") }

    private func clearRows() {
        refillStage?.tasks.values.forEach { $0.close() }
        refillStage?.list?.close()
        refillStage = nil
        tasks.values.forEach { $0.close() }
        listItems?.close()
        tasks = [:]
        listItems = nil
        summary = nil
        acceptedRevision = nil
    }
}
