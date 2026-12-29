import Foundation
import Observation

/// Lists discovery, six disjoint manual-order buckets and reorder each have
/// independent windows. Editable scalars and write receipts are not discovery rows.
@MainActor @Observable
final class HostedListsViewport {
    // Keep teardown off the early-iOS-26 isolated-deinit runtime path (swift#88036).
    // Cancellation and authority retirement remain explicit lifecycle operations.
    nonisolated deinit {}
    let catalog = DiscoveryCatalogViewport<HostedListSummary>()
    let destination = TaskEditorCatalogViewport()
    private(set) var selected: HostedListSummary?
    private(set) var windows: [HostedListBucket: AgendaListItemWindow] = [:]
    private(set) var todayCount: Int?
    private(set) var errorMessage: String?
    private(set) var isLoading = false
    private(set) var isWriting = false
    private(set) var hasLostAuthority = false
    private(set) var requiresWriteReconciliation = false
    private(set) var retryAt: Date?
    @ObservationIgnored private var generation = UUID()
    private var selection = UUID()
    @ObservationIgnored private var activeReads: Set<UUID> = []
    @ObservationIgnored private var readEpoch = UUID()
    @ObservationIgnored private var conversionPreflight = false
    @ObservationIgnored private var context = ""
    @ObservationIgnored private var api: (any ListPagingAPIProviding)?
    @ObservationIgnored private var workspaceID = 0
    @ObservationIgnored private var ensureOwner: (() throws -> Void)?
    @ObservationIgnored private var acknowledge: (() -> Void)?
    private var acceptedVersion: String?
    private var acceptedQuery: HostedListQuery?
    private var manual = false
    @ObservationIgnored private var desiredQuery: HostedListQuery?
    @ObservationIgnored private var desiredManual = false
    @ObservationIgnored private var desiredMetadataRevision: UInt = 0
    @ObservationIgnored private var refreshIdentity = UUID()
    @ObservationIgnored private var visible: [HostedListBucket: Set<Int>] = [:]
    @ObservationIgnored private var draftPins: Set<Int> = []
    @ObservationIgnored private var pendingRefill: RefillStage?
    private struct RefillStage {
        let query: HostedListQuery
        let manual: Bool
        let readID: UUID
        let version: String
        let windows: [HostedListBucket: AgendaListItemWindow]
    }

    private func discardPendingRefill() {
        pendingRefill?.windows.values.forEach { $0.close() }; pendingRefill = nil
    }

    var owner: UUID { generation }
    var selectionIdentity: UUID { selection }
    var openCount: Int? { acceptedVersion == nil ? nil : selected?.openCount }
    var completedCount: Int? { acceptedVersion == nil ? nil : selected?.completedItemCount }
    var shownCount: Int? {
        guard acceptedVersion != nil else { return nil }
        return aggregateCount(windows)
    }
    func matchesItems(query: String, showCompleted: Bool, manual: Bool) -> Bool {
        // A write invalidates totals, not the remaining rows for this exact list and filter.
        guard let acceptedQuery, !hasLostAuthority else { return false }
        return acceptedQuery.workspaceID == workspaceID && acceptedQuery.listID == selected?.id
            && acceptedQuery.query == query && acceptedQuery.showCompleted == showCompleted && self.manual == manual
    }

    func owns(_ owner: UUID) -> Bool { generation == owner && !context.isEmpty && !hasLostAuthority }
    func isContext(_ identity: String) -> Bool { context == identity }

    func configure(api: any ListPagingAPIProviding, workspaceID: Int, context: String,
                   ensureOwner: @escaping () throws -> Void, acknowledge: @escaping () -> Void) {
        if self.context != context || hasLostAuthority { close(); self.context = context }
        self.api = api; self.workspaceID = workspaceID; self.ensureOwner = ensureOwner; self.acknowledge = acknowledge
    }

    func close() {
        discardPendingRefill()
        generation = UUID(); selection = UUID(); activeReads = []; readEpoch = UUID()
        catalog.close(); destination.close(); windows.values.forEach { $0.close() }; windows = [:]
        selected = nil; todayCount = nil; acceptedVersion = nil; acceptedQuery = nil; visible = [:]; draftPins = []
        context = ""; api = nil; ensureOwner = nil; acknowledge = nil; workspaceID = 0
        isLoading = false; errorMessage = nil; hasLostAuthority = false; retryAt = nil
        // An uncertain original write never becomes replayable just because
        // the user changes workspace or closes this screen.
    }

    @discardableResult
    func loadCatalog(query: String, selectedID: Int?, isCurrent: @escaping () -> Bool = { true }) async -> Int? {
        guard let api, !hasLostAuthority, isCurrent() else { return nil }
        let owner = generation, workspace = workspaceID, intent = selection
        let loaded = await catalog.load(context: context, query: query, archive: .active) { [weak self] search, _, page in
            guard let self, self.owns(owner) else { throw CancellationError() }
            try self.ensureOwner?()
            let value = try await api.getHostedListPage(workspaceID: workspace, query: search, page: page)
            try self.ensureOwner?()
            guard self.owns(owner) else { throw CancellationError() }
            return value
        }
        guard owns(owner), isCurrent() else { return nil }
        if catalog.hasLostAuthority {
            deny()
            return nil
        }
        guard loaded, selection == intent else { return nil }
        let window = catalog.window
        let isCurrentSelection = { [weak self] in
            isCurrent() && self?.catalog.window === window && self?.catalog.query == query
        }
        if let selected { return selected.id }
        guard selected == nil, let row = catalog.items.first(where: { $0.id == selectedID }) ?? (selectedID == nil || selectedID == 0 ? catalog.items.first : nil) else {
            if let selectedID, selectedID > 0 {
                guard let restored = await resolveSelection(selectedID, fallbackOnMissing: true, isCurrent: isCurrentSelection),
                      owns(owner), selection == restored else { return nil }
                return selected?.id ?? 0
            }
            return query.isEmpty && catalog.totalCount == 0 ? 0 : nil
        }
        choose(row)
        errorMessage = nil
        return row.id
    }

    func choose(_ list: HostedListSummary) {
        guard list.workspaceId == workspaceID, list.archivedAt == nil, !hasLostAuthority else { return }
        discardPendingRefill()
        // Every explicit selection is a new authority intent, even for the same
        // list ID. Retire the old refresh so it cannot suppress its replacement.
        refreshIdentity = UUID(); desiredQuery = nil; isLoading = false
        selection = UUID(); selected = list; todayCount = nil; acceptedVersion = nil; acceptedQuery = nil
        activeReads = []; windows.values.forEach { $0.close() }; windows = [:]; visible = [:]; draftPins = []
    }

    func advanceCatalog(forward: Bool) async {
        let owner = generation
        if forward { await catalog.next() } else { await catalog.previous() }
        if owns(owner), catalog.hasLostAuthority { deny() }
    }
    func advanceCatalog(forward: Bool, owner: UUID, window: AgendaItemWindow<HostedListSummary>) async {
        guard owns(owner), catalog.window === window else { return }
        await advanceCatalog(forward: forward)
    }
    func continueCatalogVisible(first: Int?, last: Int?, owner: UUID, window: AgendaItemWindow<HostedListSummary>) async {
        guard owns(owner), catalog.window === window else { return }
        await continueCatalogVisible(first: first, last: last)
    }
    func continueCatalogVisible(first: Int?, last: Int?) async {
        let owner = generation
        await catalog.continueVisible(first: first, last: last)
        if owns(owner), catalog.hasLostAuthority { deny() }
    }

    @discardableResult
    func selectID(_ id: Int, isCurrent: () -> Bool = { true }) async -> UUID? {
        guard isCurrent() else { return nil }
        discardPendingRefill()
        selection = UUID(); selected = nil; activeReads = []; readEpoch = UUID()
        todayCount = nil; acceptedVersion = nil; acceptedQuery = nil
        windows.values.forEach { $0.close() }; windows = [:]
        return await resolveSelection(id, isCurrent: isCurrent)
    }

    /// A known receipt remains valid, but it cannot navigate a replacement editor.
    func selectSavedList(_ id: Int, owner: UUID, intent: UUID, isCurrent: () -> Bool) async -> Bool {
        guard owns(owner), selection == intent, isCurrent() else { return false }
        guard let acceptedIntent = await selectID(id, isCurrent: isCurrent) else { return false }
        return owns(owner) && selection == acceptedIntent && selected?.id == id && isCurrent()
    }

    func configureReorder(_ target: HostedListsViewport, isCurrent: @escaping () -> Bool = { true }) async {
        guard let api, let selected, owns(generation), isCurrent(), !Task.isCancelled else { return }
        let owner = generation, intent = selection, listID = selected.id
        target.configure(api: api, workspaceID: workspaceID, context: context + ":reorder", ensureOwner: { [weak self] in
            guard let self, self.owns(owner), self.selection == intent,
                  self.selected?.id == listID, isCurrent() else { throw CancellationError() }
            try self.ensureOwner?()
        }, acknowledge: { [weak self] in
            guard let self, self.owns(owner), self.selection == intent,
                  self.selected?.id == listID, isCurrent() else { return }
            self.acknowledge?()
        })
        target.choose(selected)
        await target.refreshItems(query: "", showCompleted: true, manual: true)
    }

    @discardableResult
    private func resolveSelection(_ id: Int, fallbackOnMissing: Bool = false,
                                  isCurrent: () -> Bool = { true }) async -> UUID? {
        guard let api else { return nil }
        let owner = generation, intent = selection, workspace = workspaceID, readID = UUID()
        activeReads.insert(readID); defer { activeReads.remove(readID) }
        do {
            let value = try await readHeader(api: api, workspace: workspace, listID: id, owner: owner,
                                            readID: readID, fallbackOnMissing: fallbackOnMissing, isCurrent: isCurrent)
            guard owns(owner), selection == intent, isCurrent() else { return nil }
            if fallbackOnMissing, value.items.isEmpty, value.totalCount == 0 {
                errorMessage = nil
                return selection
            }
            guard let row = value.items.first, row.id == id || fallbackOnMissing else { return nil }
            choose(row)
            errorMessage = nil
            return selection
        } catch {
            if owns(owner), selection == intent, isCurrent() {
                errorMessage = APIError.userFacingMessage(for: error)
            }
            return nil
        }
    }

    func refreshItems(query: String, showCompleted: Bool, manual: Bool, date: Date = Date(), calendar: Calendar = .current,
                      metadataRevision: UInt = 0) async {
        guard let api, let selected, owns(generation), retryAt.map({ $0 <= Date() }) ?? true else { return }
        let owner = generation, intent = selection, workspace = workspaceID, listID = selected.id
        let base = HostedListQuery(workspaceID: workspace, listID: listID, query: query, showCompleted: showCompleted, date: date, calendar: calendar)
        if let stage = pendingRefill, stage.query != base || stage.manual != manual { discardPendingRefill() }
        if desiredQuery == base && desiredManual == manual && desiredMetadataRevision == metadataRevision && isLoading { return }
        if desiredMetadataRevision != metadataRevision { discardPendingRefill() }
        desiredQuery = base; desiredManual = manual; desiredMetadataRevision = metadataRevision
        let refresh = UUID(); refreshIdentity = refresh
        let previousReads = activeReads
        readEpoch = UUID(); activeReads = []
        let retained = acceptedQuery == base && self.manual == manual ? windows : [:]
        let buckets: [HostedListBucket] = manual ? [.manual] : [.pastDue, .today, .tomorrow, .upcoming, .undated] + (showCompleted ? [.completed] : [])
        isLoading = true; errorMessage = nil
        defer { if generation == owner, refreshIdentity == refresh { isLoading = false } }
        // One bounded read-only rebase if independently read revision pins differ.
        for attempt in 0..<2 {
            var candidates: [HostedListBucket: AgendaListItemWindow] = pendingRefill?.windows ?? [:]
            let readID = pendingRefill?.readID ?? UUID(); activeReads = [readID]
            var stagedVersion: String?
            do {
                let header = try await readHeader(api: api, workspace: workspace, listID: listID, owner: owner, readID: readID)
                guard let summary = header.items.first, summary.id == listID else { throw unavailable() }
                let version = header.collectionVersion
                stagedVersion = version
                if let stage = pendingRefill, stage.version != version {
                    throw APIError.requestFailed(409, "Lists changed while refreshing. Try again.")
                }
                var todayQuery = base; todayQuery.query = ""; todayQuery.bucket = .today
                let todayPage = try await readItems(api: api, query: todayQuery, page: BoardPageRequest(pageSize: 1), owner: owner, readID: readID, version: version)
                var refills: [AgendaListItemWindow] = []
                for bucket in buckets {
                    var scoped = base; scoped.bucket = bucket
                    let resumed = candidates[bucket]
                    let candidate = resumed ?? AgendaListItemWindow(readPage: { [weak self] page in
                        guard let self else { throw CancellationError() }
                        return try await self.readItems(api: api, query: scoped, page: page, owner: owner, readID: readID, version: version).windowPage
                    }, retaining: retained[bucket])
                    candidates[bucket] = candidate
                    if resumed == nil || candidate.errorMessage != nil || candidate.hasPendingRefill {
                        refills.append(candidate)
                    }
                }
                // Overlap latency with at most two owned reads, not a six-bucket
                // burst. Publish only after the entire revision is validated.
                for start in stride(from: 0, to: refills.count, by: 2) {
                    guard owns(owner), selection == intent, refreshIdentity == refresh else { throw CancellationError() }
                    try Task.checkCancellation()
                    let first = refills[start]
                    if start + 1 < refills.count {
                        let second = refills[start + 1]
                        async let left = first.refresh()
                        async let right = second.refresh()
                        let (firstAccepted, secondAccepted) = await (left, right)
                        // A sibling's revision failure must not immediately
                        // rebase past a rate-limit response from this same pair.
                        if !secondAccepted, second.failureStatusCode == 429 {
                            try requireAcceptedRefill(second, accepted: false)
                        }
                        try requireAcceptedRefill(first, accepted: firstAccepted)
                        try requireAcceptedRefill(second, accepted: secondAccepted)
                    } else {
                        let accepted = await first.refresh()
                        try requireAcceptedRefill(first, accepted: accepted)
                    }
                }
                guard owns(owner), selection == intent, refreshIdentity == refresh else { throw CancellationError() }
                try ensureOwner?()
                let maximum = showCompleted ? summary.itemCount : summary.openCount
                guard let count = aggregateCount(candidates), count <= maximum,
                      todayPage.totalCount.map({ $0 >= 0 && $0 <= summary.openCount }) == true else { throw unavailable() }
                for (bucket, previous) in retained {
                    if let candidate = candidates[bucket], !candidate.retainViewport(from: previous) { throw unavailable() }
                }
                pendingRefill = nil
                windows.values.forEach { $0.close() }; windows = candidates; self.selected = summary
                todayCount = todayPage.totalCount; acceptedVersion = version; acceptedQuery = base; self.manual = manual
                activeReads = [readID]; retryAt = nil; errorMessage = nil; return
            } catch {
                if candidates.values.contains(where: { $0.hasPendingRefill }),
                   (error as? APIError)?.statusCode == 503, let stagedVersion,
                   owns(owner), selection == intent, refreshIdentity == refresh {
                    pendingRefill = RefillStage(query: base, manual: manual, readID: readID,
                        version: stagedVersion, windows: candidates)
                    activeReads = previousReads.union([readID])
                    errorMessage = PagedRefillPolicy.continuationMessage
                    return
                }
                candidates.values.forEach { $0.close() }; activeReads.remove(readID)
                guard owns(owner), selection == intent, refreshIdentity == refresh else { return }
                pendingRefill = nil
                if (error as? APIError)?.statusCode == 409, attempt == 0 { continue }
                activeReads = previousReads
                errorMessage = APIError.userFacingMessage(for: error)
                if (error as? APIError)?.statusCode == 429 { retryAt = Date().addingTimeInterval(60) }
                return
            }
        }
    }

    private func requireAcceptedRefill(_ window: AgendaListItemWindow, accepted: Bool) throws {
        guard accepted else {
            throw APIError.requestFailed(window.hasPendingRefill ? 503 : (window.failureStatusCode ?? 502),
                window.errorMessage ?? "Lists changed. Refresh again.")
        }
    }

    func advance(_ bucket: HostedListBucket, forward: Bool) async {
        guard let window = windows[bucket], !hasLostAuthority, !isLoading else { return }
        let owner = generation
        if forward { await window.loadNext() } else { await window.loadPrevious() }
        guard owns(owner), windows[bucket] === window else { return }
        retryAt = window.retryAt
        if window.authorityDenied { deny() }
        else if window.failureStatusCode == 409, let query = acceptedQuery {
            await refreshItems(query: query.query, showCompleted: query.showCompleted, manual: manual)
        } else { errorMessage = window.errorMessage }
    }
    func advance(_ bucket: HostedListBucket, forward: Bool, owner: UUID, window: AgendaListItemWindow) async {
        guard owns(owner), windows[bucket] === window else { return }
        await advance(bucket, forward: forward)
    }

    func setVisible(_ bucket: HostedListBucket, id: Int, visible: Bool) {
        if visible { self.visible[bucket, default: []].insert(id) } else { self.visible[bucket]?.remove(id) }
        guard let window = windows[bucket] else { return }
        let rows = window.items.filter { self.visible[bucket]?.contains($0.id) == true }.map(\.id)
        window.visibleTaskID = rows.first; window.pinnedTaskIDs = Set(rows).union(draftPins)
    }
    func pinDraft(_ id: Int, active: Bool) {
        if active { draftPins.insert(id) } else { draftPins.remove(id) }
        for (bucket, window) in windows { window.pinnedTaskIDs = (visible[bucket] ?? []).union(draftPins) }
    }
    func continueVisible(_ bucket: HostedListBucket) async {
        guard let window = windows[bucket], errorMessage == nil else { return }
        let indices = window.items.indices.filter { visible[bucket]?.contains(window.items[$0].id) == true }
        if let first = indices.first, first < 10, window.hasEarlier { await advance(bucket, forward: false) }
        else if let last = indices.last, last >= window.items.count - 15, window.hasMore { await advance(bucket, forward: true) }
    }
    func continueVisible(_ bucket: HostedListBucket, owner: UUID, window: AgendaListItemWindow) async {
        guard owns(owner), windows[bucket] === window else { return }
        await continueVisible(bucket)
    }

    private func readItems(api: any ListPagingAPIProviding, query: HostedListQuery, page: BoardPageRequest,
                           owner: UUID, readID: UUID, version: String) async throws -> HostedListItemPage {
        let epoch = readEpoch
        do {
            let value = try await authorized(owner: owner, readID: readID) { try await api.getHostedListItemPage(query: query, page: page) }
            guard value.collectionVersion == version else { throw APIError.requestFailed(409, "Lists changed. Refresh again.") }
            return value
        } catch {
            guard owns(owner), activeReads.contains(readID), readEpoch == epoch else { throw CancellationError() }
            if (error as? APIError)?.statusCode == 404, page.anchorID != nil || page.beforeID != nil {
                do {
                    _ = try await authorized(owner: owner, readID: readID) {
                        try await api.getHostedListItemPage(query: query, page: BoardPageRequest(pageSize: 1))
                    }
                } catch { if owns(owner), activeReads.contains(readID), readEpoch == epoch { deny() }; throw error }
            }
            throw error
        }
    }
    private func readHeader(api: any ListPagingAPIProviding, workspace: Int, listID: Int, owner: UUID,
                            readID: UUID, fallbackOnMissing: Bool = false,
                            isCurrent: () -> Bool = { true }) async throws -> DiscoveryPage<HostedListSummary> {
        let epoch = readEpoch
        do {
            return try await authorized(owner: owner, readID: readID, isCurrent: isCurrent) {
                try await api.getHostedListPage(workspaceID: workspace, query: "", page: BoardPageRequest(pageSize: 1, anchorID: listID))
            }
        } catch {
            guard owns(owner), activeReads.contains(readID), readEpoch == epoch, isCurrent() else { throw CancellationError() }
            if (error as? APIError)?.statusCode == 404 {
                do {
                    let proof = try await authorized(owner: owner, readID: readID, isCurrent: isCurrent) {
                        try await api.getHostedListPage(workspaceID: workspace, query: "", page: BoardPageRequest(pageSize: 1))
                    }
                    if fallbackOnMissing { return proof }
                } catch {
                    if owns(owner), activeReads.contains(readID), readEpoch == epoch, isCurrent() { deny() }
                    throw error
                }
                if selected?.id == listID {
                    selected = nil; todayCount = nil; acceptedVersion = nil
                    windows.values.forEach { $0.close() }; windows = [:]
                }
            }
            throw error
        }
    }
    private func authorized<Value>(owner: UUID, readID: UUID, isCurrent: () -> Bool = { true },
                                   read: () async throws -> Value) async throws -> Value {
        let epoch = readEpoch
        do {
            guard owns(owner), activeReads.contains(readID), readEpoch == epoch, isCurrent() else { throw CancellationError() }
            try Task.checkCancellation(); try ensureOwner?()
            let value = try await read()
            guard owns(owner), activeReads.contains(readID), readEpoch == epoch, isCurrent() else { throw CancellationError() }
            try Task.checkCancellation(); try ensureOwner?(); return value
        } catch {
            guard owns(owner), activeReads.contains(readID), readEpoch == epoch, isCurrent() else { throw CancellationError() }
            if error is AuthError || (error as? APIError)?.statusCode.map({ [401, 402, 403].contains($0) }) == true { deny() }
            throw error
        }
    }
    private func deny() {
        discardPendingRefill()
        generation = UUID(); activeReads = []; windows.values.forEach { $0.close() }; windows = [:]
        catalog.denyAuthority(); destination.close(); selected = nil; todayCount = nil; acceptedVersion = nil
        hasLostAuthority = true; isLoading = false; errorMessage = "List access could not be confirmed. Refresh to try again."
    }
    private func unavailable() -> Error { APIError.requestFailed(502, "List data changed near your selection. Refresh again.") }
    private func aggregateCount(_ values: [HostedListBucket: AgendaListItemWindow]) -> Int? {
        var total = 0
        for window in values.values {
            let sum = total.addingReportingOverflow(window.totalCount)
            guard !sum.overflow else { return nil }; total = sum.partialValue
        }
        return total
    }

    func saveList(_ draft: TaskList) async -> TaskList? {
        guard let api else { return nil }
        let workspace = workspaceID
        return await write {
            let value = try await api.saveHostedList(draft, workspaceID: workspace)
            guard value.id > 0, value.workspaceId == workspace, draft.id == 0 || value.id == draft.id else { throw self.unavailable() }
            return value
        }
    }
    func saveItem(_ draft: TaskListItem) async -> TaskListItem? {
        guard let api, draft.listId == selected?.id else { return nil }
        let workspace = workspaceID, owner = generation, intent = selection
        let value: TaskListItem? = await write {
            let value = try await api.saveListItem(listId: draft.listId, item: draft, workspaceId: workspace)
            guard value.id > 0, value.listId == draft.listId, value.workspaceId == nil || value.workspaceId == workspace,
                  draft.id == 0 || value.id == draft.id else { throw self.unavailable() }
            return value
        }
        if let value, owns(owner), selection == intent, selected?.id == value.listId {
            reconcileAcknowledgedItem(value)
        }
        return value
    }
    func toggle(_ item: TaskListItem) async -> Bool {
        guard let api, item.listId == selected?.id else { return false }
        let workspace = workspaceID, owner = generation, intent = selection
        let value: TaskListItem? = await write {
            let saved = try await api.toggleListItem(listId: item.listId, itemId: item.id, isCompleted: !item.isCompleted, workspaceId: workspace)
            guard saved.id == item.id, saved.listId == item.listId, saved.isCompleted == !item.isCompleted,
                  saved.workspaceId == nil || saved.workspaceId == workspace else { throw self.unavailable() }
            return saved
        }
        if let value, owns(owner), selection == intent, selected?.id == value.listId {
            reconcileAcknowledgedItem(value)
        }
        return value != nil
    }

    /// A known completion/date receipt may leave its old disjoint bucket. Retire
    /// only that row before a refill samples viewport pins; never relax protection
    /// for unrelated rows. Fully loaded, unsearched destinations can display
    /// the receipt in the documented server SortOrder/ID order immediately.
    private func reconcileAcknowledgedItem(_ item: TaskListItem) {
        guard let query = acceptedQuery else { return }
        for (bucket, window) in windows {
            let remains: Bool
            if item.archivedAt != nil { remains = false }
            else {
                switch bucket {
                case .manual: remains = query.showCompleted || !item.isCompleted
                case .completed: remains = item.isCompleted
                case .undated: remains = !item.isCompleted && item.dueAt == nil
                case .pastDue: remains = !item.isCompleted && item.dueAt.map { $0 < query.today } == true
                case .today: remains = !item.isCompleted && item.dueAt.map { $0 >= query.today && $0 < query.tomorrow } == true
                case .tomorrow: remains = !item.isCompleted && item.dueAt.map { $0 >= query.tomorrow && $0 < query.followingDay } == true
                case .upcoming: remains = !item.isCompleted && item.dueAt.map { $0 >= query.followingDay } == true
                }
            }
            if remains {
                if window.items.contains(where: { $0.id == item.id }) {
                    window.mergeAcknowledgedCatalogItem(item)
                } else if query.query.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
                          desiredQuery == nil || desiredQuery == query && desiredManual == manual {
                    window.insertAcknowledgedCatalogItem(item) {
                        ($0.sortOrder, $0.id) < ($1.sortOrder, $1.id)
                    }
                }
            }
            else {
                window.retireAcknowledgedCatalogItem(item.id)
                visible[bucket]?.remove(item.id)
            }
        }
    }
    func deleteItem(_ item: TaskListItem) async -> Bool {
        guard let api, item.listId == selected?.id else { return false }
        let workspace = workspaceID, owner = generation
        let value: Bool? = await write { try await api.deleteListItem(listId: item.listId, itemId: item.id, workspaceId: workspace); return true }
        if value == true, owns(owner) { windows.values.forEach { $0.retireAcknowledgedCatalogItem(item.id) } }
        return value == true
    }
    func archiveList(_ list: TaskList) async -> Bool {
        guard let api, list.workspaceId == workspaceID else { return false }
        let workspace = workspaceID, owner = generation
        let value: Bool? = await write { try await api.deleteList(list.id, workspaceId: workspace); return true }
        if value == true, owns(owner), selected?.id == list.id { selection = UUID(); selected = nil }
        return value == true
    }
    func move(_ item: TaskListItem, direction: Int) async -> Bool {
        guard let api, let version = windows[.manual]?.collectionVersion, manual, item.listId == selected?.id else { return false }
        let workspace = workspaceID
        let value: TaskListItem? = await write {
            try await api.moveHostedListItem(workspaceID: workspace, listID: item.listId, itemID: item.id,
                request: HostedListMoveRequest(direction: direction, collectionVersion: version))
        }
        return value != nil
    }
    func loadConversionDestination(_ item: TaskListItem) async -> Bool {
        guard let api, item.listId == selected?.id else { return false }
        let owner = generation, selectedIntent = selection
        let accepted = await destination.loadDestination(api: api, workspaceID: workspaceID, ownerIdentity: context,
            boardID: nil, columnName: "", selectFirstColumnWhenUnresolved: true)
        return accepted && owns(owner) && selection == selectedIntent && selected?.id == item.listId
    }
    func loadConversionColumns(boardID: Int, owner: UUID, intent: UUID, isCurrent: () -> Bool) async -> Bool {
        guard owns(owner), isCurrent(), destination.boards.selectionIdentity == intent,
              destination.boards.selected?.id == boardID else { return false }
        let accepted = await destination.loadColumns(boardID: boardID, name: "", query: "", force: true,
                                                     selectFirstColumnWhenUnresolved: true)
        return accepted && owns(owner) && isCurrent() && destination.boards.selectionIdentity == intent
            && destination.boards.selected?.id == boardID
    }
    func convert(_ item: TaskListItem, isCurrent: () -> Bool = { true }) async -> KanbanTask? {
        guard isCurrent(), let api, !isWriting, !conversionPreflight, !requiresWriteReconciliation, item.listId == selected?.id, let board = destination.boards.selected else { return nil }
        let column = destination.columns.selected
        let empty = column == nil && destination.columns.window?.totalCount == 0
        guard column != nil || empty else { return nil }
        conversionPreflight = true
        defer { conversionPreflight = false }
        let owner = generation, workspace = workspaceID, boardIntent = destination.boards.selectionIdentity,
            columnIntent = destination.columns.selectionIdentity, rawName = column?.columnName ?? ""
        do {
            try ensureOwner?()
            let proof = try await api.getEditorColumnSelection(workspaceID: workspace, boardID: board.id, name: rawName)
            let emptyVersion = empty ? try await api.getHostedEmptyBoard(workspaceID: workspace, boardID: board.id) : proof.collectionVersion
            try Task.checkCancellation(); try ensureOwner?()
            guard isCurrent(), owns(owner), !isWriting, !requiresWriteReconciliation, destination.boards.selectionIdentity == boardIntent,
                  destination.columns.selectionIdentity == columnIntent,
                  (empty ? proof.selected == nil && proof.firstConfiguredColumn == nil && emptyVersion == proof.collectionVersion
                    : proof.selected?.id == column?.id && proof.selected?.name.utf8.elementsEqual(rawName.utf8) == true),
                  proof.collectionVersion == destination.columns.window?.collectionVersion else { return nil }
        } catch {
            if owns(owner) {
                if error is AuthError || (error as? APIError)?.statusCode.map({ [401, 402, 403].contains($0) }) == true { deny() }
                else { errorMessage = APIError.userFacingMessage(for: error) }
            }
            return nil
        }
        let request = HostedListConversionRequest(boardId: board.id, columnName: empty ? nil : rawName,
            expectedColumnId: column?.id, operationId: UUID(), useDefaultColumnWhenEmpty: empty)
        originalConversion = (context, workspace, item.listId, item.id, request)
        return await write {
            let value = try await api.convertHostedListItem(workspaceID: workspace, listID: item.listId, itemID: item.id, request: request)
            guard value.id > 0, value.boardId == board.id, (empty || value.category.utf8.elementsEqual(rawName.utf8)),
                  value.workspaceId == nil || value.workspaceId == workspace else { throw self.unavailable() }
            return value
        }
    }
    @ObservationIgnored private var originalConversion: (context: String, workspace: Int, list: Int, item: Int, request: HostedListConversionRequest)?
    func reconcileConversion() async -> Bool {
        guard requiresWriteReconciliation, let originalConversion, originalConversion.context == context, let api, !isWriting else { return false }
        let owner = generation
        do {
            try ensureOwner?()
            let value = try await api.getHostedListConversionStatus(workspaceID: originalConversion.workspace,
                listID: originalConversion.list, itemID: originalConversion.item, operationID: originalConversion.request.operationId)
            try Task.checkCancellation(); try ensureOwner?()
            guard owns(owner), value.operationId == originalConversion.request.operationId,
                  value.outcome == "completed", value.taskId.map({ $0 > 0 }) == true else { return false }
            requiresWriteReconciliation = false; self.originalConversion = nil; acknowledge?(); return true
        } catch { if owns(owner) { errorMessage = APIError.userFacingMessage(for: error) }; return false }
    }
    private func write<Value>(_ operation: () async throws -> Value) async -> Value? {
        guard !isWriting, !requiresWriteReconciliation, owns(generation) else { return nil }
        let owner = generation, receipt = acknowledge
        isWriting = true
        defer { isWriting = false }
        do {
            try Task.checkCancellation(); try ensureOwner?()
        } catch { return nil }
        do {
            let result = try await operation()
            originalConversion = nil
            // Receipt is known even if presentation/workspace changed. The
            // captured account-global invalidator never targets a newer editor.
            receipt?()
            if owns(owner) {
                discardPendingRefill()
                // A newer receipt supersedes a held pre-receipt snapshot. Its
                // loading flag must not suppress the next reconciliation.
                refreshIdentity = UUID(); desiredQuery = nil; isLoading = false
                readEpoch = UUID(); activeReads = []; acceptedVersion = nil; todayCount = nil
                windows.values.forEach { $0.invalidateAcknowledgedCatalogRead() }
                catalog.acknowledgeMutation()
            }
            return result
        } catch {
            let status = (error as? APIError)?.statusCode
            if error is CancellationError || status == nil || status.map({ $0 >= 500 }) == true {
                requiresWriteReconciliation = true
            }
            if owns(owner) {
                if error is AuthError || status.map({ [401, 402, 403].contains($0) }) == true { deny() }
                else { errorMessage = requiresWriteReconciliation ? "The write outcome is unknown. Do not submit it again until its original identity is reconciled." : APIError.userFacingMessage(for: error) }
            }
            return nil
        }
    }
}
