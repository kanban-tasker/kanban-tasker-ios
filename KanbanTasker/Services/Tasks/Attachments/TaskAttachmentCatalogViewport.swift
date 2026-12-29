import Foundation
import Observation

/// Catalog data stays bounded; upload sources and an active preview are independent
/// editor drafts/scalars, not a second append-all attachment collection.
@MainActor
@Observable
final class TaskAttachmentCatalogViewport {
    // Keep teardown off the early-iOS-26 isolated-deinit runtime path (swift#88036).
    // Cancellation and authority retirement remain explicit lifecycle operations.
    nonisolated deinit {}
    private(set) var window: AgendaItemWindow<TaskAttachment>?
    private(set) var totalCount: Int?
    private(set) var errorMessage: String?
    private(set) var hasLostAuthority = false
    private(set) var isLoading = false
    private(set) var retryAt: Date?
    @ObservationIgnored private var context: String?
    @ObservationIgnored private var generation = UUID()
    @ObservationIgnored private var activeReads: Set<UUID> = []
    @ObservationIgnored private var acceptedRead: UUID?
    @ObservationIgnored private var pendingRefresh: (id: UUID, window: AgendaItemWindow<TaskAttachment>)?
    @ObservationIgnored private var visibleIDs: Set<Int> = []
    @ObservationIgnored private var actionPins: Set<Int> = []
    @ObservationIgnored private var read: ((BoardPageRequest) async throws -> CollectionPageResponse<TaskAttachment>)?

    var items: [TaskAttachment] { window?.items ?? [] }
    func isOwned(by identity: String) -> Bool { context == identity }
    func denyAuthority() { retireAuthority() }

    func close() {
        pendingRefresh?.window.close(); pendingRefresh = nil
        generation = UUID(); window?.close(); window = nil; totalCount = nil
        context = nil; read = nil; activeReads = []; acceptedRead = nil; visibleIDs = []; actionPins = []
        errorMessage = nil; hasLostAuthority = false; isLoading = false; retryAt = nil
    }

    func load(context next: String, read: @escaping (BoardPageRequest) async throws -> CollectionPageResponse<TaskAttachment>) async {
        if context != next { close(); context = next }
        self.read = read
        await refresh()
    }

    func refresh() async {
        guard let read, !isLoading, retryAt.map({ $0 <= Date() }) ?? true else { return }
        let owner = generation, readID = pendingRefresh?.id ?? UUID(), previous = window
        isLoading = true; errorMessage = nil; hasLostAuthority = false
        activeReads = Set([acceptedRead, readID].compactMap { $0 })
        defer { if generation == owner { isLoading = false } }
        let candidate = pendingRefresh?.window ?? AgendaItemWindow<TaskAttachment>(readPage: { [weak self] page in
            guard let self else { throw CancellationError() }
            return try await self.authorized(owner: owner, readID: readID, page: page, read: read)
        }, retaining: previous)
        let accepted = await candidate.refresh()
        guard generation == owner, activeReads.contains(readID) else { candidate.close(); return }
        if accepted, !hasLostAuthority, previous.map({ candidate.retainViewport(from: $0) }) ?? true {
            pendingRefresh = nil
            previous?.close(); window = candidate; acceptedRead = readID; activeReads = [readID]
            totalCount = candidate.totalCount; retryAt = nil; errorMessage = nil
        } else {
            errorMessage = candidate.errorMessage ?? "Attachments changed near your visible files. Refresh again."
            retryAt = candidate.retryAt
            if candidate.authorityDenied || hasLostAuthority { retireAuthority() }
            else if candidate.hasPendingRefill { pendingRefresh = (readID, candidate) }
            else if previous == nil { window = candidate; acceptedRead = readID }
            else { pendingRefresh = nil; candidate.close(); activeReads.remove(readID) }
        }
    }

    func next() async { await advance(forward: true) }
    func previous() async { await advance(forward: false) }

    func setVisible(_ id: Int, visible: Bool) {
        if visible { visibleIDs.insert(id) } else { visibleIDs.remove(id) }
        let ordered = items.filter { visibleIDs.contains($0.id) }.map(\.id)
        window?.visibleTaskID = ordered.first
        // Every measured visible row is protected, not just the scroll anchor.
        window?.pinnedTaskIDs = Set(ordered).union(actionPins)
    }

    func pin(_ id: Int, active: Bool) {
        if active { actionPins.insert(id) } else { actionPins.remove(id) }
        window?.pinnedTaskIDs = visibleIDs.union(actionPins)
    }

    func continueVisible() async {
        guard let window, errorMessage == nil else { return }
        let indices = items.indices.filter { visibleIDs.contains(items[$0].id) }
        if let first = indices.first, first < 10, window.hasEarlier { await previous() }
        else if let last = indices.last, last >= items.count - 15 { await next() }
    }

    func acknowledgeMutation(removedID: Int? = nil) {
        pendingRefresh?.window.close(); pendingRefresh = nil
        generation = UUID(); activeReads = []; acceptedRead = nil; isLoading = false; totalCount = nil
        if let removedID { window?.retireAcknowledgedCatalogItem(removedID); visibleIDs.remove(removedID); actionPins.remove(removedID) }
        else { window?.invalidateAcknowledgedCatalogRead() }
    }

    private func advance(forward: Bool) async {
        guard let window, !isLoading, !hasLostAuthority, errorMessage == nil else { return }
        let owner = generation
        if forward { await window.loadNext() } else { await window.loadPrevious() }
        guard generation == owner, self.window === window else { return }
        errorMessage = window.errorMessage; retryAt = window.retryAt
        if window.authorityDenied || hasLostAuthority { retireAuthority() }
        else if errorMessage == nil { totalCount = window.totalCount }
    }

    private func authorized(owner: UUID, readID: UUID, page: BoardPageRequest,
        read: (BoardPageRequest) async throws -> CollectionPageResponse<TaskAttachment>) async throws -> CollectionPageResponse<TaskAttachment> {
        do {
            guard generation == owner, activeReads.contains(readID) else { throw CancellationError() }
            let value = try await read(page)
            guard generation == owner, activeReads.contains(readID) else { throw CancellationError() }
            return value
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
                              proof.items.allSatisfy({ $0.id > 0 }), proof.nextCursor.map({ !$0.isEmpty }) ?? true,
                              !proof.items.isEmpty || proof.nextCursor == nil else {
                            throw APIError.requestFailed(502, "Attachment access could not be confirmed.")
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
        generation = UUID(); window?.close(); window = nil; totalCount = nil
        activeReads = []; acceptedRead = nil; visibleIDs = []; actionPins = []; hasLostAuthority = true; isLoading = false
        errorMessage = errorMessage ?? "Attachment access could not be confirmed. Refresh to retry."
    }

    static func validate(_ result: CollectionPageResponse<TaskAttachment>, page: BoardPageRequest, workspaceID: Int, taskID: Int) throws {
        let ids = result.items.map(\.id)
        guard !result.collectionVersion.isEmpty, ids.count <= page.pageSize, Set(ids).count == ids.count,
              result.items.allSatisfy({ $0.id > 0 && $0.taskId == taskID && $0.workspaceId == workspaceID
                  && $0.uploadStatus == "active" && $0.deletedAt == nil && $0.sizeBytes >= 0 && !$0.fileName.isEmpty }),
              page.cursor != nil || result.totalCount.map({ $0 >= ids.count }) == true,
              result.totalCount.map({ $0 >= ids.count }) ?? true,
              result.nextCursor.map({ !$0.isEmpty && $0 != page.cursor }) ?? true,
              !result.items.isEmpty || result.nextCursor == nil,
              (page.anchorID == nil && page.beforeID == nil) || result.isAnchoredWindow == true,
              page.cursor != nil || page.anchorID == nil || ids.first == page.anchorID,
              page.beforeID.map({ !ids.contains($0) }) ?? true else {
            throw APIError.requestFailed(502, "Attachments could not be reconciled. Refresh to retry.")
        }
    }
}
