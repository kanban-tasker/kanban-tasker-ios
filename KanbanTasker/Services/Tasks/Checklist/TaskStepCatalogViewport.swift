import Foundation
import Observation

/// The editable checklist is a server-ordered window, not a complete task.steps projection.
@MainActor @Observable
final class TaskStepCatalogViewport {
    // Keep teardown off the early-iOS-26 isolated-deinit runtime path (swift#88036).
    // Cancellation and authority retirement remain explicit lifecycle operations.
    nonisolated deinit {}
    private(set) var window: AgendaItemWindow<TaskStep>?
    private(set) var totalCount: Int?
    private(set) var completedCount: Int?
    private(set) var errorMessage: String?
    private(set) var hasLostAuthority = false
    private(set) var isLoading = false
    private(set) var isWriting = false
    private(set) var retryAt: Date?
    private(set) var drafts: [Int: TaskStep] = [:]
    private(set) var titleBaselines: [Int: String] = [:]
    private(set) var conflictingTitles: [Int: String] = [:]
    private var completionBaselines: [Int: Bool] = [:]
    @ObservationIgnored private var acknowledged: [Int: TaskStep] = [:]
    @ObservationIgnored private var context: String?
    @ObservationIgnored private var generation = UUID()
    @ObservationIgnored private var activeReads: Set<UUID> = []
    @ObservationIgnored private var acceptedRead: UUID?
    @ObservationIgnored private var pendingRefresh: (id: UUID, anchor: Int?, window: AgendaItemWindow<TaskStep>)?
    @ObservationIgnored private var counts: [String: Int] = [:]
    @ObservationIgnored private var visibleIDs: Set<Int> = []
    @ObservationIgnored private var read: ((BoardPageRequest) async throws -> TaskStepPage)?
    // A lost append cannot be identified by title (duplicate titles are legal).
    // Keep this single original-intent latch across presentation replacement; never replay it.
    @ObservationIgnored private var uncertainAppendContext: String?
    @ObservationIgnored private var appendOutcomeUnknown = false

    var items: [TaskStep] { (window?.items ?? []).map { row in
        var displayed = drafts[row.id] ?? acknowledged[row.id] ?? row
        displayed.position = acknowledged[row.id]?.position ?? row.position
        return displayed
    } }
    var dirtySteps: [TaskStep] { drafts.values.sorted { $0.position == $1.position ? $0.id < $1.id : $0.position < $1.position } }
    var canAppend: Bool { context != nil && uncertainAppendContext == nil && !hasLostAuthority && !isWriting && window?.collectionVersion != nil }
    var operationIdentity: UUID { generation }
    /// An unstarted read is not an empty checklist. Keep one loading presentation
    /// from the editor's first frame until a page or a recoverable error arrives.
    var isAwaitingInitialPage: Bool {
        window == nil && errorMessage == nil && !hasLostAuthority
    }

    func isOwned(by identity: String) -> Bool { context == identity }

    func close() {
        pendingRefresh?.window.close(); pendingRefresh = nil
        generation = UUID(); window?.close(); window = nil; context = nil; read = nil
        totalCount = nil; completedCount = nil; counts = [:]; drafts = [:]; titleBaselines = [:]; completionBaselines = [:]; acknowledged = [:]; visibleIDs = []
        conflictingTitles = [:]
        activeReads = []; acceptedRead = nil; errorMessage = nil; retryAt = nil
        isLoading = false; isWriting = false; hasLostAuthority = false
    }

    func load(context next: String, read: @escaping (BoardPageRequest) async throws -> TaskStepPage) async {
        if context != next { close(); context = next }
        self.read = read
        await refresh()
    }

    func refresh(anchorID: Int? = nil) async {
        guard let read, !isLoading, !isWriting, retryAt.map({ $0 <= Date() }) ?? true else { return }
        if let pendingRefresh, pendingRefresh.anchor != anchorID {
            pendingRefresh.window.close(); self.pendingRefresh = nil
        }
        let owner = generation, readID = pendingRefresh?.id ?? UUID(), previous = window
        isLoading = true; errorMessage = nil; hasLostAuthority = false
        activeReads = Set([acceptedRead, readID].compactMap { $0 })
        defer { if generation == owner { isLoading = false } }
        let candidate = pendingRefresh?.window ?? AgendaItemWindow<TaskStep>(readPage: { [weak self] page in
            guard let self else { throw CancellationError() }
            return try await self.authorized(owner: owner, readID: readID, page: page, read: read)
        }, retaining: previous, refreshAnchorID: anchorID)
        let accepted = await candidate.refresh()
        guard generation == owner, activeReads.contains(readID) else { candidate.close(); return }
        if accepted, !hasLostAuthority, previous.map({ candidate.retainViewport(from: $0) }) ?? true,
           let version = candidate.collectionVersion, let completed = counts[version] {
            pendingRefresh = nil
            previous?.close(); window = candidate; acceptedRead = readID; activeReads = [readID]
            totalCount = candidate.totalCount; completedCount = completed; counts = [version: completed]
            adoptPositions(candidate.items)
            for id in candidate.items.map(\.id) { acknowledged[id] = nil }
            retryAt = nil; errorMessage = nil
        } else {
            errorMessage = candidate.errorMessage ?? "Checklist changed near your visible items. Your drafts are retained."
            retryAt = candidate.retryAt
            if candidate.authorityDenied || hasLostAuthority { retireAuthority() }
            else if candidate.hasPendingRefill { pendingRefresh = (readID, anchorID, candidate) }
            else { pendingRefresh = nil; candidate.close(); activeReads.remove(readID) }
        }
    }

    func edit(_ step: TaskStep) {
        guard let retained = window?.items.first(where: { $0.id == step.id }) else { return }
        let persisted = acknowledged[step.id] ?? retained
        if step == persisted {
            retireDraft(step.id)
        } else {
            if drafts[step.id] == nil {
                titleBaselines[step.id] = persisted.title
                completionBaselines[step.id] = persisted.isComplete
            }
            drafts[step.id] = step
        }
        updatePins()
    }

    private func retireDraft(_ id: Int) {
        drafts[id] = nil
        titleBaselines[id] = nil
        completionBaselines[id] = nil
    }

    func setVisible(_ id: Int, visible: Bool) {
        guard !visible || window?.items.contains(where: { $0.id == id }) == true else { return }
        if visible { visibleIDs.insert(id) } else { visibleIDs.remove(id) }
        let ordered = items.filter { visibleIDs.contains($0.id) }.map(\.id)
        window?.visibleTaskID = ordered.first; updatePins()
    }

    private func updatePins() { window?.pinnedTaskIDs = visibleIDs.union(drafts.keys) }
    func next() async { await advance(forward: true) }
    func previous() async { await advance(forward: false) }
    func continueVisible() async {
        guard let window, errorMessage == nil else { return }
        let indices = items.indices.filter { visibleIDs.contains(items[$0].id) }
        if let first = indices.first, first < 10, window.hasEarlier { await previous() }
        else if let last = indices.last, last >= items.count - 15 { await next() }
    }

    /// Acknowledgements invalidate held reads without changing a newer raw draft.
    func acknowledgeFieldMutation(_ saved: TaskStep, renamedTitle: String? = nil) {
        if var draft = drafts[saved.id] {
            // Completion receipts must never turn a pending title edit into a
            // rename of a newer server title. Only our own rename advances it.
            draft.isComplete = saved.isComplete
            draft.completedAt = saved.completedAt
            completionBaselines[saved.id] = saved.isComplete
            draft.position = saved.position
            if let renamedTitle {
                titleBaselines[saved.id] = saved.title
                if draft.title == renamedTitle { draft.title = saved.title }
            }
            if draft == saved { retireDraft(saved.id) }
            else { drafts[saved.id] = draft }
        }
        acknowledge(saved, submitted: nil)
    }

    func originalTitle(for id: Int) -> String? {
        titleBaselines[id] ?? acknowledged[id]?.title ?? window?.items.first(where: { $0.id == id })?.title
    }

    func persistedStep(for id: Int) -> TaskStep? {
        acknowledged[id] ?? window?.items.first(where: { $0.id == id })
    }

    func originalCompletion(for id: Int) -> Bool? {
        completionBaselines[id] ?? persistedStep(for: id)?.isComplete
    }

    func recordTitleConflict(_ current: TaskStep) {
        acknowledgeFieldMutation(current)
        conflictingTitles[current.id] = current.title
        errorMessage = "This checklist item was renamed elsewhere. Review its current title before saving your draft."
    }

    /// An explicit user decision starts a new edit baseline; a background read never does.
    func resolveTitleConflict(_ id: Int, keepDraft: Bool) {
        guard let currentTitle = conflictingTitles.removeValue(forKey: id) else { return }
        if var draft = drafts[id] {
            titleBaselines[id] = currentTitle
            if !keepDraft {
                draft.title = currentTitle
                if draft == persistedStep(for: id) { retireDraft(id) }
                else { drafts[id] = draft }
            }
        }
        if conflictingTitles.isEmpty { errorMessage = nil }
        updatePins()
    }

    func acknowledge(_ saved: TaskStep, submitted: TaskStep?) {
        pendingRefresh?.window.close(); pendingRefresh = nil
        if let submitted, drafts[saved.id] == submitted { retireDraft(saved.id) }
        if window?.items.contains(where: { $0.id == saved.id }) == true { acknowledged[saved.id] = saved }
        if var draft = drafts[saved.id] { draft.position = saved.position; drafts[saved.id] = draft }
        window?.invalidateAcknowledgedCatalogRead()
        activeReads = []; acceptedRead = nil; generation = UUID(); isLoading = false; isWriting = false
        totalCount = nil; completedCount = nil; updatePins()
    }

    func acknowledgeDeletion(_ id: Int) {
        pendingRefresh?.window.close(); pendingRefresh = nil
        retireDraft(id); conflictingTitles[id] = nil
        acknowledged[id] = nil; visibleIDs.remove(id); window?.retireAcknowledgedCatalogItem(id)
        activeReads = []; acceptedRead = nil; generation = UUID(); isLoading = false; isWriting = false
        totalCount = nil; completedCount = nil; updatePins()
    }

    func beginWrite() -> UUID? {
        guard !isWriting, !isLoading, window?.isLoading != true, errorMessage == nil, !hasLostAuthority, context != nil else { return nil }
        isWriting = true; return generation
    }
    func finishWrite(_ owner: UUID) { if owner == generation { isWriting = false } }
    func ownsWrite(_ owner: UUID) -> Bool { owner == generation }
    func latchUnknownAppend(in originalContext: String) {
        uncertainAppendContext = originalContext; appendOutcomeUnknown = true
    }
    func beginAppendIntent(in originalContext: String) -> Bool {
        guard uncertainAppendContext == nil else { return false }
        uncertainAppendContext = originalContext; appendOutcomeUnknown = false; return true
    }
    func finishAppendIntent(in originalContext: String, unknown: Bool) {
        guard uncertainAppendContext == originalContext else { return }
        if unknown { appendOutcomeUnknown = true }
        else { uncertainAppendContext = nil; appendOutcomeUnknown = false }
    }
    var appendUncertaintyMessage: String? {
        uncertainAppendContext == nil || !appendOutcomeUnknown ? nil : "A checklist item may have been added. Its identity could not be confirmed; it will not be added again automatically."
    }
    func reportWriteFailure(_ error: any Error) {
        errorMessage = APIError.userFacingMessage(for: error)
        if error is AuthError || (error as? APIError)?.statusCode.map({ [401, 402, 403, 404].contains($0) }) == true { retireAuthority() }
    }

    private func advance(forward: Bool) async {
        guard let window, !isLoading, !isWriting, !hasLostAuthority, errorMessage == nil else { return }
        let owner = generation
        if forward { await window.loadNext() } else { await window.loadPrevious() }
        guard generation == owner, self.window === window else { return }
        errorMessage = window.errorMessage; retryAt = window.retryAt
        if window.authorityDenied || hasLostAuthority { retireAuthority() }
        else if errorMessage == nil, let version = window.collectionVersion, let completed = counts[version] {
            totalCount = window.totalCount; completedCount = completed; counts = [version: completed]
            adoptPositions(window.items)
            let retained = Set(window.items.map(\.id))
            acknowledged = acknowledged.filter { retained.contains($0.key) }
        }
    }

    private func adoptPositions(_ rows: [TaskStep]) {
        for row in rows {
            if var draft = drafts[row.id] {
                draft.position = row.position
                if draft.isComplete == completionBaselines[row.id] {
                    draft.isComplete = row.isComplete
                    draft.completedAt = row.completedAt
                    completionBaselines[row.id] = row.isComplete
                }
                drafts[row.id] = draft
            }
        }
    }

    private func authorized(owner: UUID, readID: UUID, page: BoardPageRequest,
        read: (BoardPageRequest) async throws -> TaskStepPage) async throws -> CollectionPageResponse<TaskStep> {
        do {
            guard generation == owner, activeReads.contains(readID) else { throw CancellationError() }
            let value = try await read(page)
            guard generation == owner, activeReads.contains(readID) else { throw CancellationError() }
            if let completed = value.stepCounts?.completedCount {
                counts[value.collectionVersion] = completed
                if counts.count > 2 { counts = [value.collectionVersion: completed] }
            }
            return value.windowPage
        } catch {
            guard generation == owner, activeReads.contains(readID) else { throw CancellationError() }
            let status = (error as? APIError)?.statusCode
            if error is AuthError || status.map({ [401, 402, 403].contains($0) }) == true { hasLostAuthority = true }
            if status == 404 {
                if page.anchorID != nil || page.beforeID != nil {
                    do {
                        let proof = try await read(BoardPageRequest(pageSize: 1))
                        guard generation == owner, activeReads.contains(readID) else { throw CancellationError() }
                        guard proof.totalCount.map({ $0 >= proof.items.count }) == true,
                              !proof.collectionVersion.isEmpty, proof.items.count <= 1,
                              proof.stepCounts.map({ $0.completedCount >= 0 && $0.completedCount <= (proof.totalCount ?? -1) }) == true,
                              proof.items.allSatisfy({ $0.id > 0 }), proof.nextCursor.map({ !$0.isEmpty }) ?? true,
                              !proof.items.isEmpty || proof.nextCursor == nil else {
                            throw APIError.requestFailed(502, "Checklist access could not be confirmed.")
                        }
                    } catch {
                        guard generation == owner, activeReads.contains(readID) else { throw CancellationError() }
                        hasLostAuthority = true; throw error
                    }
                } else { hasLostAuthority = true }
            }
            throw error
        }
    }

    private func retireAuthority() {
        pendingRefresh?.window.close(); pendingRefresh = nil
        generation = UUID(); window?.close(); window = nil; totalCount = nil; completedCount = nil
        activeReads = []; acceptedRead = nil; visibleIDs = []; hasLostAuthority = true; isLoading = false; isWriting = false
        errorMessage = errorMessage ?? "Checklist access could not be confirmed. Refresh to retry; your drafts are retained."
    }

    static func validate(_ result: TaskStepPage, page: BoardPageRequest, taskID: Int) throws {
        let ids = result.items.map(\.id)
        let ordered = zip(result.items, result.items.dropFirst()).allSatisfy { pair in
            pair.0.position < pair.1.position || (pair.0.position == pair.1.position && pair.0.id < pair.1.id)
        }
        guard !result.collectionVersion.isEmpty, ids.count <= page.pageSize, Set(ids).count == ids.count, ordered,
              result.items.allSatisfy({ $0.id > 0 && $0.taskId == taskID }),
              page.cursor != nil || (result.totalCount != nil && result.stepCounts != nil),
              result.totalCount.map({ $0 >= ids.count }) ?? true,
              result.stepCounts.map({ $0.completedCount >= 0 && $0.completedCount <= (result.totalCount ?? -1) }) ?? true,
              result.nextCursor.map({ !$0.isEmpty && $0 != page.cursor }) ?? true,
              !result.items.isEmpty || result.nextCursor == nil,
              (page.anchorID == nil && page.beforeID == nil) || result.isAnchoredWindow == true,
              page.cursor != nil || page.anchorID == nil || ids.first == page.anchorID,
              page.beforeID.map({ !ids.contains($0) }) ?? true else {
            throw APIError.requestFailed(502, "Checklist could not be reconciled. Refresh to retry.")
        }
    }
}
