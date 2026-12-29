import Foundation
import Observation

struct CalendarAgendaPresentation {
    var selectedTasks: [KanbanTask] = []
    var selectedTaskCount: Int?
    var summary: CalendarDaysSummary?
    var errorMessage: String?

    var dayLabel: String {
        if let selectedTaskCount { return CountLabelText.tasks(selectedTaskCount) }
        return errorMessage == nil ? "Loading tasks…" : "Tasks unavailable"
    }
}

@MainActor
@Observable
final class CalendarAgendaViewport {
    // Keep teardown off the early-iOS-26 isolated-deinit runtime path (swift#88036).
    // Cancellation and authority retirement remain explicit lifecycle operations.
    nonisolated deinit {}
    private(set) var summary: CalendarDaysSummary?
    private(set) var tasks: AgendaTaskWindow?
    private(set) var isLoading = false
    private(set) var errorMessage: String?
    private(set) var retryAt: Date?
    @ObservationIgnored private let now: () -> Date
    @ObservationIgnored private var generation = UUID()
    private var selectionIdentity: String?
    private var summaryIdentity: String?
    @ObservationIgnored private var revision: Int?
    @ObservationIgnored private var dayReadRevision: Int?
    @ObservationIgnored private var summaryRequest: (api: any CalendarPagingAPIProviding, query: CalendarPageQuery)?
    private var contextIdentity: String?
    private enum ReconciliationFailure: Error { case changedWindow }

    init(now: @escaping () -> Date = Date.init) { self.now = now }

    // SwiftUI draws a new selection before its .task starts. A window's initial
    // zero is not an accepted count, and a previous selection is not a cache hit.
    func presentation(summaryQuery: CalendarPageQuery, dayQuery: CalendarPageQuery,
                      date: String, accountIdentity: String) -> CalendarAgendaPresentation {
        guard contextIdentity == "\(accountIdentity):\(dayQuery.projectionIdentity)" else { return .init() }
        let matchesDay = selectionIdentity == "\(accountIdentity):\(dayQuery.identity):\(date)"
        let window = matchesDay ? tasks : nil
        let accepted = window?.collectionVersion != nil ? window : nil
        let matchesMonth = summaryIdentity == summaryQuery.identity
            && tasks?.authorityDenied != true
            && (tasks?.collectionVersion == nil || tasks?.collectionVersion == summary?.collectionVersion)
        return CalendarAgendaPresentation(
            selectedTasks: accepted?.items ?? [],
            selectedTaskCount: accepted?.totalCount,
            summary: matchesMonth ? summary : nil,
            errorMessage: matchesDay ? (errorMessage ?? window?.errorMessage) : nil
        )
    }

    func close() {
        generation = UUID()
        tasks?.close()
        tasks = nil
        summary = nil
        selectionIdentity = nil
        summaryIdentity = nil
        revision = nil
        dayReadRevision = nil
        summaryRequest = nil
        contextIdentity = nil
        isLoading = false
        errorMessage = nil
        retryAt = nil
    }

    func refresh(api: any CalendarPagingAPIProviding, summaryQuery: CalendarPageQuery,
                 dayQuery: CalendarPageQuery, date: String, revision: Int, accountIdentity: String, force: Bool = false,
                 isDeleted: (Int, Int) -> Bool = { _, _ in false }) async {
        let owner = UUID()
        generation = owner
        let selected = "\(accountIdentity):\(dayQuery.identity):\(date)"
        let context = "\(accountIdentity):\(dayQuery.projectionIdentity)"
        let contextChanged = contextIdentity != context
        if contextChanged {
            summary = nil
            summaryIdentity = nil
            contextIdentity = context
            retryAt = nil
        } else if let window = tasks, let deadline = window.retryAt, deadline > now() {
            // Replacing a day window must not bypass its rate limit or hide Retry.
            retryAt = max(retryAt ?? deadline, deadline)
            errorMessage = window.errorMessage
        }
        let selectionChanged = selectionIdentity != selected || tasks == nil
        if !selectionChanged, let window = tasks {
            // A confirmed deletion can still be the visible or pinned anchor.
            // Retire only that receipt before the page validates surviving pins.
            for task in window.items {
                guard let workspace = task.workspaceId ?? (dayQuery.scope == .current ? dayQuery.workspaceID : nil),
                      isDeleted(task.id, workspace) else { continue }
                window.retireAcknowledgedCatalogItem(task.id)
                summary = nil
                summaryIdentity = nil
                self.revision = nil
            }
        }
        let dataChanged = self.revision != revision || force
        if selectionChanged {
            // Once the day proved a newer version, replacing its window must
            // not make the old month valid again, even during a cooldown.
            if let window = tasks, window.authorityDenied ||
                (window.collectionVersion != nil && window.collectionVersion != summary?.collectionVersion) {
                summary = nil
                summaryIdentity = nil
            }
            tasks?.close()
            tasks = AgendaTaskWindow(readPage: { page in
                try await api.getCalendarDayTaskPage(dayQuery, date: date, page: page)
            }, now: now, retireMissingPinsOnCompleteRefresh: true)
            selectionIdentity = selected
            self.revision = nil
            dayReadRevision = nil
        }
        summaryRequest = (api, summaryQuery)
        guard retryAt.map({ $0 <= now() }) ?? true else {
            isLoading = false
            return
        }
        isLoading = true
        errorMessage = nil
        defer { if generation == owner { isLoading = false } }
        do {
            guard let window = tasks else { return }
            if selectionChanged || dataChanged || window.hasPendingRefill {
                // Accepted rows and staged work have separate revision ownership.
                // Retrying a bounded refill must not discard its progress.
                let continuingRefill = dayReadRevision == revision && window.hasPendingRefill
                if dayReadRevision != revision || (force && !continuingRefill) {
                    window.invalidateAcknowledgedCatalogRead()
                    dayReadRevision = revision
                }
                guard await window.refresh() else {
                    guard generation == owner else { return }
                    if window.errorMessage == nil {
                        // AgendaItemWindow intentionally swallows cancellation. A provider
                        // can cancel its own read without cancelling the owning screen.
                        recordFailure(CancellationError(), owner: owner)
                    } else {
                        synchronizeFailure()
                    }
                    return
                }
            }
            try Task.checkCancellation()
            guard generation == owner else { return }
            if summaryIdentity != summaryQuery.identity || dataChanged || summary?.collectionVersion != window.collectionVersion {
                try await reconcileSummary(api: api, query: summaryQuery, window: window, owner: owner)
                guard generation == owner else { return }
            }
            self.revision = revision
            retryAt = nil
        } catch {
            recordFailure(error, owner: owner)
        }
    }

    func continueAtViewport(_ window: AgendaTaskWindow) async {
        guard tasks === window, let previous = window.collectionVersion else { return }
        await window.continueAtViewport()
        guard tasks === window else { return }
        if window.authorityDenied { synchronizeFailure(); return }
        // A stale cursor can recover by replacing the window without a new
        // screen refresh. Ordinary pages keep their version and cost no reads.
        guard !isLoading, !Task.isCancelled, let version = window.collectionVersion,
              version != previous, version != summary?.collectionVersion,
              let request = summaryRequest, retryAt.map({ $0 <= now() }) ?? true else { return }
        let owner = generation
        isLoading = true
        errorMessage = nil
        defer { if generation == owner { isLoading = false } }
        do {
            try await reconcileSummary(api: request.api, query: request.query, window: window, owner: owner)
        } catch {
            recordFailure(error, owner: owner)
        }
    }

    private func recordFailure(_ error: Error, owner: UUID) {
        guard generation == owner, tasks != nil else { return }
        if tasks?.authorityDenied == true { synchronizeFailure(); return }
        if let status = (error as? APIError)?.statusCode, [401, 402, 403, 404].contains(status) {
            clearDeniedAuthority()
        } else if Task.isCancelled {
            return
        }
        errorMessage = error is CancellationError ? "Calendar could not finish loading. Try again."
                                                 : APIError.userFacingMessage(for: error)
        if (error as? APIError)?.statusCode == 429 { retryAt = now().addingTimeInterval(60) }
    }

    func synchronizeFailure() {
        guard let window = tasks, window.authorityDenied else { return }
        let message = window.errorMessage
        clearDeniedAuthority()
        errorMessage = message
    }

    private func reconcileSummary(api: any CalendarPagingAPIProviding, query: CalendarPageQuery,
                                  window: AgendaTaskWindow, owner: UUID) async throws {
        // Counts and rows share the workspace revision. One concurrent change may
        // rebase the retained rows; never drain the collection or replay a mutation.
        for attempt in 0..<2 {
            try Task.checkCancellation()
            guard generation == owner, let version = window.collectionVersion else { throw CancellationError() }
            var pinned = query
            pinned.collectionVersion = version
            do {
                let fresh = try await api.getCalendarDaysSummary(pinned)
                try Task.checkCancellation()
                guard generation == owner, tasks === window else { throw CancellationError() }
                guard fresh.collectionVersion == version else {
                    throw APIError.requestFailed(502, "Calendar counts could not be reconciled.")
                }
                guard window.collectionVersion == version else { throw ReconciliationFailure.changedWindow }
                summary = fresh
                summaryIdentity = query.identity
                retryAt = nil
                return
            } catch {
                let changed = error is ReconciliationFailure || ((error as? APIError)?.statusCode == 409
                    && (error as? APIError)?.problemCode == "paging_collection_changed")
                guard attempt == 0, changed, generation == owner, await window.refresh() else { throw error }
            }
        }
        throw APIError.requestFailed(409, "Calendar changed while refreshing. Try again.")
    }

    private func clearDeniedAuthority() {
        tasks?.close()
        tasks = nil
        summary = nil
        // Keep the failed selection's identity for its warning and retry.
        summaryIdentity = nil
        summaryRequest = nil
        revision = nil
        dayReadRevision = nil
    }
}
