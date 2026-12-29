import Foundation
import Observation

@MainActor
@Observable
final class SchedulerAgendaViewport {
    // Keep teardown off the early-iOS-26 isolated-deinit runtime path (swift#88036).
    // Cancellation and authority retirement remain explicit lifecycle operations.
    nonisolated deinit {}
    private(set) var window: AgendaItemWindow<SchedulerOccurrence>?
    private(set) var days: SchedulerDaysSummary?
    private(set) var projectionID: UUID?
    private(set) var isLoading = false
    private(set) var isPreparing = false
    private(set) var isFillingGrid = false
    private(set) var errorMessage: String?
    private(set) var retryAt: Date?
    private(set) var didResetProjection = false
    private(set) var deletedOccurrenceIDs: Set<Int> = []
    @ObservationIgnored private var deletionLookup: (Int, Int) -> Bool = { _, _ in false }
    @ObservationIgnored private var generation = UUID()
    @ObservationIgnored private var gridFillID: UUID?
    @ObservationIgnored private var gridFillTask: Task<Void, Never>?
    @ObservationIgnored private var contextGeneration = UUID()
    @ObservationIgnored private var identity: String?
    @ObservationIgnored private var revision: Int?
    @ObservationIgnored private var activeRevision: Int?
    @ObservationIgnored private var stagedProjectionID: UUID?
    @ObservationIgnored private var collectionVersion: String?
    @ObservationIgnored private var needsRebase = false
    @ObservationIgnored private var pendingRefresh: (revision: Int, window: AgendaItemWindow<SchedulerOccurrence>)?
    @ObservationIgnored private let now: () -> Date
    @ObservationIgnored private let sleep: (TimeInterval) async throws -> Void
    private enum ReadFailure: Error { case projectionChanged, preparationTimedOut, preparationFailed, inconsistentCounts, viewportChanged }

    init(now: @escaping () -> Date = Date.init,
         sleep: @escaping (TimeInterval) async throws -> Void = { try await Task.sleep(for: .seconds($0)) }) {
        self.now = now; self.sleep = sleep
    }

    func close() {
        retireGridFill()
        deletedOccurrenceIDs = []; deletionLookup = { _, _ in false }
        pendingRefresh?.window.close(); pendingRefresh = nil
        generation = UUID(); contextGeneration = UUID(); window?.close(); window = nil; days = nil; projectionID = nil
        stagedProjectionID = nil; collectionVersion = nil; identity = nil; revision = nil; activeRevision = nil; retryAt = nil
        isLoading = false; isPreparing = false; isFillingGrid = false; gridFillID = nil
        errorMessage = nil; needsRebase = false; didResetProjection = false
    }

    func refresh(api: any SchedulerPagingAPIProviding, query: SchedulerPageQuery,
                 accountIdentity: String, revision: Int, force: Bool = false, allowsRecovery: Bool = true,
                 isDeleted: ((Int, Int) -> Bool)? = nil) async {
        let key = "\(accountIdentity):\(query.identity)"
        let changed = identity != key
        if changed { close(); identity = key }
        if let isDeleted { deletionLookup = isDeleted }
        captureDeletedOccurrences()
        if isLoading, !changed, activeRevision == revision { return }
        if !force, !changed, self.revision == revision, window != nil { return }
        guard retryAt.map({ $0 <= now() }) ?? true else { return }
        if let pendingRefresh, pendingRefresh.revision != revision {
            pendingRefresh.window.close(); self.pendingRefresh = nil
        }
        retireGridFill()
        let owner = UUID(); generation = owner
        activeRevision = revision
        isLoading = true; errorMessage = nil; didResetProjection = false
        let previous = window, previousDays = days, previousProjection = projectionID, previousVersion = window?.collectionVersion
        if !allowsRecovery, previous != nil { didResetProjection = true }
        defer { if generation == owner { isLoading = false; isPreparing = false } }
        do {
            // A revision change requests a fresh projection; an ordinary same-query refresh retains its ordinals.
            if self.revision != revision, pendingRefresh == nil { stagedProjectionID = nil; collectionVersion = nil }
            for attempt in 0..<(allowsRecovery ? 2 : 1) {
                try ensure(owner)
                needsRebase = false
                let retained = stagedProjectionID == previousProjection && attempt == 0 ? previous : nil
                let candidate = pendingRefresh?.window ?? makeWindow(api: api, query: query, retaining: retained)
                let accepted = await refreshWindow(candidate)
                try ensure(owner)
                if !accepted {
                    if needsRebase, attempt == 0, allowsRecovery {
                        candidate.close(); pendingRefresh = nil
                        stagedProjectionID = nil; collectionVersion = nil; didResetProjection = true
                        continue
                    }
                    if candidate.authorityDenied { retireDenied(message: candidate.errorMessage); return }
                    if candidate.hasPendingRefill { pendingRefresh = (revision, candidate) }
                    else { pendingRefresh = nil; candidate.close() }
                    throw APIError.requestFailed(candidate.failureStatusCode ?? 503, candidate.errorMessage ?? "Schedule could not load. Refresh to try again.")
                }
                guard let acceptedProjection = stagedProjectionID, let version = candidate.collectionVersion else { throw ReadFailure.inconsistentCounts }
                do {
                    let counts = try await api.getScheduleDays(query, projectionID: acceptedProjection)
                    try ensure(owner)
                    guard counts.projectionId == acceptedProjection, counts.collectionVersion == version else { throw ReadFailure.inconsistentCounts }
                    if let previous, previousProjection == acceptedProjection, !candidate.retainViewport(from: previous) {
                        candidate.close(); throw ReadFailure.viewportChanged
                    }
                    if previous !== candidate { previous?.close() }
                    pendingRefresh = nil
                    if previousProjection != acceptedProjection || previousVersion != version {
                        deletedOccurrenceIDs = []
                    }
                    window = candidate; days = counts; projectionID = acceptedProjection; self.revision = revision; retryAt = nil
                    captureDeletedOccurrences()
                    didResetProjection = previousProjection != nil && previousProjection != acceptedProjection
                    return
                } catch {
                    if isChanged(error), attempt == 0, allowsRecovery {
                        pendingRefresh = nil
                        candidate.close(); stagedProjectionID = nil; collectionVersion = nil; didResetProjection = true
                        continue
                    }
                    throw error
                }
            }
        } catch is CancellationError {
        } catch {
            guard generation == owner else { return }
            if isDenied(error) { retireDenied(message: APIError.userFacingMessage(for: error)); return }
            if let previous, !previous.authorityDenied, !didResetProjection {
                window = previous; days = previousDays
                if pendingRefresh == nil { stagedProjectionID = previousProjection; collectionVersion = previousVersion }
            } else if didResetProjection {
                previous?.close(); window = nil; days = nil; projectionID = nil
            }
            errorMessage = error is ReadFailure ? "Schedule preparation could not finish. Refresh this date range to try again." : APIError.userFacingMessage(for: error)
            if let failure = error as? ReadFailure, case .viewportChanged = failure {
                errorMessage = "Schedule viewport changed. Refresh to retain the latest visible entries."
            }
            if (error as? APIError)?.statusCode == 429 { retryAt = now().addingTimeInterval(60) }
        }
    }

    func canOpen(_ occurrence: SchedulerOccurrence, projectionID: UUID) -> Bool {
        !isLoading && self.projectionID == projectionID && window?.items.contains(where: {
            $0.id == occurrence.id && $0.taskId == occurrence.taskId && $0.workspaceId == occurrence.workspaceId
        }) == true
    }

    func owns(query: SchedulerPageQuery, accountIdentity: String) -> Bool {
        identity == "\(accountIdentity):\(query.identity)"
    }

    /// Grid presentation has no sequential row visibility callbacks. Fill a bounded
    /// initial window explicitly, keeping the existing version, authority and retry rules.
    /// Larger schedules remain visibly partial with explicit paging; never drain a month.
    func fillGrid(api: any SchedulerPagingAPIProviding, query: SchedulerPageQuery,
                  accountIdentity: String, revision: Int) async {
        guard !Task.isCancelled, !isLoading, identity == "\(accountIdentity):\(query.identity)" else { return }
        if let gridFillTask { await gridFillTask.value; return }
        let owner = generation, fillID = UUID()
        gridFillID = fillID; isFillingGrid = true
        // Owned by this projection, not the transient Agenda/Grid presentation task.
        // Layout changes join the bounded read; refresh/close explicitly cancel it.
        let task = Task { @MainActor [weak self] in
            guard let self else { return }
            await self.performGridFill(api: api, query: query, accountIdentity: accountIdentity,
                                       revision: revision, owner: owner, fillID: fillID)
        }
        gridFillTask = task
        await task.value
    }

    private func performGridFill(api: any SchedulerPagingAPIProviding, query: SchedulerPageQuery,
                                 accountIdentity: String, revision: Int, owner: UUID, fillID: UUID) async {
        defer {
            if gridFillID == fillID { isFillingGrid = false; gridFillID = nil; gridFillTask = nil }
        }
        for _ in 0..<5 {
            guard !Task.isCancelled, generation == owner, let window, window.hasMore,
                  window.items.count < 300, errorMessage == nil, !window.isLoading else { return }
            let last = window.items.last?.id
            await advanceWindow(previous: false, api: api, query: query, accountIdentity: accountIdentity,
                                revision: revision, gridFillOwner: fillID)
            guard generation == owner, self.window === window, window.items.last?.id != last else { return }
        }
    }

    func continueWindow(previous: Bool, api: any SchedulerPagingAPIProviding, query: SchedulerPageQuery,
                        accountIdentity: String, revision: Int) async {
        await advanceWindow(previous: previous, api: api, query: query, accountIdentity: accountIdentity,
                            revision: revision, gridFillOwner: nil)
    }

    private func advanceWindow(previous: Bool, api: any SchedulerPagingAPIProviding, query: SchedulerPageQuery,
                               accountIdentity: String, revision: Int, gridFillOwner: UUID?) async {
        guard !isLoading, let window, identity == "\(accountIdentity):\(query.identity)" else { return }
        let owner = generation
        captureDeletedOccurrences()
        if previous { await window.loadPrevious() } else { await window.loadNext() }
        guard generation == owner else { return }
        captureDeletedOccurrences()
        if window.authorityDenied { retireDenied(message: window.errorMessage); return }
        if needsRebase {
            // This owned read is handing off to recovery, not canceling itself. External
            // refresh/close still cancel fills; generation fencing owns the rebase below.
            if let gridFillOwner, gridFillID == gridFillOwner {
                gridFillTask = nil; gridFillID = nil; isFillingGrid = false
            }
            // Never send a prior projection's ordinal into its replacement.
            self.revision = nil
            await refresh(api: api, query: query, accountIdentity: accountIdentity, revision: revision, force: true, allowsRecovery: false)
        } else {
            errorMessage = window.errorMessage
            if let cooldown = window.retryAt { retryAt = cooldown }
        }
    }

    private func retireGridFill() {
        gridFillTask?.cancel(); gridFillTask = nil
        gridFillID = nil; isFillingGrid = false
    }

    private func captureDeletedOccurrences() {
        guard let window else { return }
        deletedOccurrenceIDs.formUnion(window.items.filter {
            deletionLookup($0.taskId, $0.workspaceId)
        }.map(\.id))
    }

    private func makeWindow(api: any SchedulerPagingAPIProviding, query: SchedulerPageQuery,
                            retaining previous: AgendaItemWindow<SchedulerOccurrence>?) -> AgendaItemWindow<SchedulerOccurrence> {
        let contextOwner = contextGeneration
        return AgendaItemWindow(readPage: { [weak self] page in
            guard let self, self.contextGeneration == contextOwner else { throw CancellationError() }
            return try await self.readPage(api: api, query: query, page: page, owner: self.generation)
        }, now: now, retaining: previous)
    }

    private func refreshWindow(_ candidate: AgendaItemWindow<SchedulerOccurrence>) async -> Bool {
        await withTaskCancellationHandler {
            await candidate.refresh()
        } onCancel: {
            Task { @MainActor in candidate.close() }
        }
    }

    private func readPage(api: any SchedulerPagingAPIProviding, query: SchedulerPageQuery,
                          page: BoardPageRequest, owner: UUID) async throws -> CollectionPageResponse<SchedulerOccurrence> {
        try ensure(owner)
        do {
            var result = try await api.getSchedulePage(query, page: page, projectionID: stagedProjectionID, collectionVersion: collectionVersion)
            try ensure(owner)
            if case .preparing(let preparation, let delay) = result {
                stagedProjectionID = preparation.projectionId; isPreparing = true
                let deadline = now().addingTimeInterval(60)
                var wait = delay
                for _ in 0..<30 {
                    guard wait.isFinite, wait >= 0, now().addingTimeInterval(wait) <= deadline else {
                        retryAt = now().addingTimeInterval(max(1, wait)); throw ReadFailure.preparationTimedOut
                    }
                    try await sleep(max(1, wait)); try ensure(owner)
                    guard now() <= deadline else { throw ReadFailure.preparationTimedOut }
                    let status = try await api.getScheduleProjectionStatus(preparation.projectionId)
                    try ensure(owner)
                    guard now() <= deadline else { throw ReadFailure.preparationTimedOut }
                    guard status.projectionId == preparation.projectionId else { throw ReadFailure.inconsistentCounts }
                    if status.status == "failed" { throw ReadFailure.preparationFailed }
                    if status.status == "ready" {
                        result = try await api.getSchedulePage(query, page: page, projectionID: preparation.projectionId, collectionVersion: collectionVersion)
                        try ensure(owner)
                        guard now() <= deadline else { throw ReadFailure.preparationTimedOut }
                        break
                    }
                    guard ["queued", "processing"].contains(status.status) else { throw ReadFailure.inconsistentCounts }
                    wait = status.retryAfter ?? 2
                }
            }
            guard case .ready(let ready) = result else { throw ReadFailure.preparationTimedOut }
            try ensure(owner)
            if let stagedProjectionID, stagedProjectionID != ready.projectionId { throw ReadFailure.inconsistentCounts }
            stagedProjectionID = ready.projectionId; collectionVersion = ready.collectionVersion; isPreparing = false
            return ready.windowPage
        } catch {
            try ensure(owner)
            if isChanged(error) {
                needsRebase = true
                // The shared task kernel may recover task anchors. Schedule ordinals cannot cross projections.
                throw ReadFailure.projectionChanged
            }
            if isDenied(error) { throw APIError.requestFailed((error as? APIError)?.statusCode ?? 401, APIError.userFacingMessage(for: error)) }
            throw error
        }
    }

    private func ensure(_ owner: UUID) throws {
        try Task.checkCancellation(); guard generation == owner else { throw CancellationError() }
    }
    private func isChanged(_ error: Error) -> Bool {
        (error as? APIError)?.statusCode == 409 && (error as? APIError)?.problemCode == "paging_collection_changed"
    }
    private func isDenied(_ error: Error) -> Bool {
        error is AuthError || (error as? APIError)?.statusCode.map({ [401, 402, 403, 404].contains($0) }) == true
    }
    private func retireDenied(message: String?) {
        retireGridFill(); deletedOccurrenceIDs = []
        pendingRefresh?.window.close(); pendingRefresh = nil
        window?.close(); window = nil; days = nil; projectionID = nil; stagedProjectionID = nil; collectionVersion = nil; revision = nil
        errorMessage = message ?? "This schedule is no longer accessible. Refresh to check access again."
    }
}
