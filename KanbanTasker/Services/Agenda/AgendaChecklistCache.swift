import Foundation
import Observation

/// Small, shared previews; never drain a task's full checklist while scrolling.
@MainActor @Observable
final class AgendaChecklistCache {
    struct Key: Hashable {
        let workspaceID: Int
        let taskID: Int
    }

    @MainActor @Observable final class Entry {
        var items: [TaskStep] = []
        var total: Int?
        var completed: Int?

        var limit = 3
        var loadedLimit = 0
        var revision = -1
        var requestedRevision = -1
        var refreshID = UUID()
        var loadedRefreshID: UUID?

        var isLoading = false
        var savingStepIDs: Set<Int> = []
        // A tap waiting for fresh data reserves its row but must not block reads.
        @ObservationIgnored fileprivate var activeWrites = 0
        @ObservationIgnored fileprivate var snapshotWaiters: [CheckedContinuation<Void, Never>] = []
        fileprivate var failure: (refreshID: UUID, message: String)?
        var retryAt: Date?
        var lastUsed = Date()

        var error: String? { failure?.message }

        // A failure consumes this refresh, not a later explicit page refresh.
        fileprivate var canRevalidate: Bool { failure?.refreshID != refreshID }

        var needsRefresh: Bool { loadedRefreshID != refreshID }

        var isSaving: Bool { !savingStepIDs.isEmpty }

        var canExpand: Bool { items.count == loadedLimit && loadedLimit < 30 && (total ?? 0) > items.count }

        fileprivate func recordFailure(_ error: Error, message: String) {
            failure = (refreshID, message)
            let status = (error as? APIError)?.statusCode
            if status == 429 {
                retryAt = Date().addingTimeInterval(30)
            }

            if error is AuthError || status.map({ [401, 402, 403, 404].contains($0) }) == true {
                items = []
                total = nil
                completed = nil
                loadedRefreshID = nil
            }
        }

        fileprivate func wakeSnapshotWaiters() {
            let waiters = snapshotWaiters
            snapshotWaiters.removeAll()
            for waiter in waiters { waiter.resume() }
        }
    }

    private(set) var entries: [Key: Entry] = [:]
    private(set) var owner: String?

    /// Counts from a validated preview (including a reversible local mutation).
    /// Once a page refresh invalidates it, prefer that page's fresh task counts
    /// until this preview has independently revalidated.
    func summary(for key: Key) -> (total: Int, completed: Int)? {
        guard let entry = entries[key],
              (!entry.needsRefresh || entry.isSaving), entry.error == nil,
              let total = entry.total, let completed = entry.completed else { return nil }
        return (total, completed)
    }

    @ObservationIgnored private var read: ((Key, Int) async throws -> TaskStepPage)?
    @ObservationIgnored private var save: ((Key, TaskStep) async throws -> TaskStep)?
    @ObservationIgnored private var visible: [UUID: Key] = [:]
    @ObservationIgnored private var pending: [(Key, Int)] = []
    @ObservationIgnored private var flights: [Key: Task<Void, Never>] = [:]
    @ObservationIgnored private var generation = UUID()

    nonisolated deinit {}

    func configure(
        owner: String,
        read: @escaping (Key, Int) async throws -> TaskStepPage,
        save: @escaping (Key, TaskStep) async throws -> TaskStep
    ) {
        if self.owner != owner {
            close()
            self.owner = owner
        }

        self.read = read
        self.save = save
    }

    func close() {
        generation = UUID()
        flights.values.forEach { $0.cancel() }
        entries.values.forEach { $0.wakeSnapshotWaiters() }

        flights = [:]
        pending = []
        visible = [:]
        entries = [:]
        owner = nil
        read = nil
        save = nil
    }

    func register(_ id: UUID, key: Key, revision: Int) {
        if let previous = visible.updateValue(key, forKey: id), !visible.values.contains(previous) {
            entries[previous]?.wakeSnapshotWaiters()
        }
        let entry = entries[key] ?? Entry()
        entries[key] = entry
        entry.lastUsed = Date()
        trim()

        if entry.canRevalidate && (entry.needsRefresh || entry.revision != revision || entry.limit > entry.loadedLimit) {
            request(key, revision: revision)
        }
    }

    /// A page reload must also revalidate previews changed by another client.
    /// Retain displayed rows and expansion limits; invisible entries refresh only
    /// when registered again, and in-flight saves finish before a new snapshot read.
    func refreshCachedPreviews(revision: Int) {
        let visibleKeys = Set(visible.values)

        for (key, entry) in entries {
            entry.refreshID = UUID()
            entry.requestedRevision = revision

            if visibleKeys.contains(key) {
                request(key, revision: revision)
            }
        }
    }

    func unregister(_ id: UUID) {
        if let previous = visible.removeValue(forKey: id), !visible.values.contains(previous) {
            entries[previous]?.wakeSnapshotWaiters()
        }
        pending.removeAll { !visible.values.contains($0.0) }
        trim()
    }

    /// All views of this exact task have lost their data source. Leave a
    /// canceled read in its concurrency slot until it actually returns.
    func retireDeletedTask(_ key: Key) {
        visible = visible.filter { $0.value != key }
        pending.removeAll { $0.0 == key }
        flights[key]?.cancel()
        entries.removeValue(forKey: key)?.wakeSnapshotWaiters()
    }

    func request(_ key: Key, revision: Int, expand: Bool = false) {
        guard let entry = entries[key],
            entry.retryAt.map({ $0 <= Date() }) ?? true
        else { return }

        entry.requestedRevision = revision

        // Repeated taps while a save/read is settling represent the same expansion,
        // not additional pages. Retain one bounded desired window until delivered.
        if expand && entry.limit <= entry.loadedLimit {
            entry.limit = min(30, max(entry.limit, entry.items.count) + 5)
        }

        guard entry.activeWrites == 0 else { return }
        guard flights[key] == nil, !pending.contains(where: { $0.0 == key }) else { return }

        pending.append((key, revision))
        pump()
    }

    private func pump() {
        guard let read else { return }

        while flights.count < 3 && !pending.isEmpty {
            let (key, _) = pending.removeFirst()
            guard visible.values.contains(key), let entry = entries[key], entry.activeWrites == 0 else { continue }

            let generation = generation
            let limit = entry.limit
            let revision = entry.requestedRevision
            let refreshID = entry.refreshID
            entry.isLoading = true
            entry.failure = nil

            // Cache-owned flights are bounded and cancelled on account retirement.
            // Scrolling a row out of view does not discard an already useful read.
            flights[key] = Task { [weak self] in
                do {
                    let page = try await read(key, limit)
                    try Task.checkCancellation()
                    guard let self, self.generation == generation else { return }

                    try TaskStepCatalogViewport.validate(
                        page, page: BoardPageRequest(pageSize: limit), taskID: key.taskID)

                    if entry.refreshID == refreshID {
                        entry.items = page.items
                        entry.total = page.totalCount
                        entry.completed = page.stepCounts?.completedCount
                        entry.loadedLimit = limit
                        entry.revision = revision
                        entry.loadedRefreshID = refreshID
                        entry.retryAt = nil
                    }
                } catch {
                    guard let self, self.generation == generation else { return }

                    // Only a newer explicit refresh may supersede a transient
                    // failure. Access denial and backoff always take effect.
                    if entry.refreshID == refreshID || !Self.isTransientReadFailure(error) {
                        let message = WorkspaceStore.isCancellation(error)
                            ? "The checklist couldn’t be loaded. Refresh to try again."
                            : APIError.userFacingMessage(for: error)
                        entry.recordFailure(error, message: message)
                    }
                }
                guard let self, self.generation == generation else { return }

                entry.isLoading = false
                self.flights[key] = nil
                entry.wakeSnapshotWaiters()

                if entry.error == nil, self.visible.values.contains(key),
                    entry.needsRefresh || entry.requestedRevision != revision || entry.limit != limit
                {
                    self.request(key, revision: entry.requestedRevision)
                }

                self.trim()
                self.pump()
            }
        }
    }

    private static func isTransientReadFailure(_ error: Error) -> Bool {
        if let apiError = error as? APIError {
            if case .backendUnavailable = apiError { return true }
            return apiError.statusCode.map { $0 == 408 || (500...599).contains($0) } ?? false
        }

        guard let urlError = error as? URLError else { return false }
        return [.timedOut, .cannotFindHost, .cannotConnectToHost, .dnsLookupFailed,
                .networkConnectionLost, .notConnectedToInternet].contains(urlError.code)
    }

    func toggle(_ stepID: Int, key: Key) async {
        guard let entry = entries[key], !entry.savingStepIDs.contains(stepID), entry.error == nil,
            let tapped = entry.items.first(where: { $0.id == stepID }), let save
        else { return }

        let generation = generation
        let desiredCompletion = !tapped.isComplete
        entry.savingStepIDs.insert(stepID)
        defer { entry.savingStepIDs.remove(stepID) }

        // Preserve tap intent, but wait for current counts. The store serializes
        // field mutations across the checklist while other rows remain usable.
        // The transport changes only completion, never this snapshot's title.
        while flights[key] != nil || entry.needsRefresh || entry.revision != entry.requestedRevision {
            guard self.generation == generation, visible.values.contains(key),
                entry.error == nil, !Task.isCancelled
            else { return }

            await withCheckedContinuation { continuation in
                entry.snapshotWaiters.append(continuation)
                request(key, revision: entry.requestedRevision)
            }
        }

        guard self.generation == generation, visible.values.contains(key), !Task.isCancelled,
            entry.error == nil, let index = entry.items.firstIndex(where: { $0.id == stepID }),
            entry.items[index].isComplete != desiredCompletion
        else { return }

        entry.activeWrites += 1
        defer {
            entry.activeWrites -= 1
            entry.wakeSnapshotWaiters()

            if self.generation == generation, entry.canRevalidate, visible.values.contains(key),
                entry.needsRefresh || entry.requestedRevision != entry.revision || entry.limit > entry.loadedLimit
            {
                request(key, revision: entry.requestedRevision)
            }
        }

        let original = entry.items[index]
        var submitted = original
        submitted.isComplete = desiredCompletion
        submitted.completedAt = submitted.isComplete ? Date() : nil
        entry.items[index] = submitted
        if let count = entry.completed { entry.completed = count + (submitted.isComplete ? 1 : -1) }
        let delta = submitted.isComplete ? 1 : -1

        do {
            let saved = try await save(key, submitted)
            guard self.generation == generation else { return }
            guard saved.id == original.id, saved.taskId == key.taskID else {
                throw APIError.requestFailed(502, "The saved checklist item could not be confirmed.")
            }

            if let currentIndex = entry.items.firstIndex(where: { $0.id == stepID }) {
                entry.items[currentIndex] = saved
            }
            if saved.isComplete != submitted.isComplete, let count = entry.completed { entry.completed = count - delta }
        } catch {
            guard self.generation == generation else { return }
            if let currentIndex = entry.items.firstIndex(where: { $0.id == stepID }) {
                entry.items[currentIndex] = original
            }
            if let count = entry.completed { entry.completed = count - delta }
            entry.recordFailure(error, message: APIError.userFacingMessage(for: error))
        }
    }

    func receive(_ saved: TaskStep, key: Key) {
        guard let entry = entries[key], !entry.savingStepIDs.contains(saved.id),
              let index = entry.items.firstIndex(where: { $0.id == saved.id }) else { return }
        let previous = entry.items[index]
        entry.items[index] = saved
        if let count = entry.completed, previous.isComplete != saved.isComplete {
            entry.completed = max(0, count + (saved.isComplete ? 1 : -1))
        }
        // A held pre-write read must not overwrite this authoritative receipt.
        if flights[key] != nil { entry.refreshID = UUID() }
    }

    private func trim() {
        let protected = Set(visible.values).union(flights.keys)

        for (key, entry) in entries.sorted(by: { $0.value.lastUsed < $1.value.lastUsed }) where entries.count > 48 {
            if !protected.contains(key), !entry.isSaving { entries[key] = nil }
        }
    }
}
