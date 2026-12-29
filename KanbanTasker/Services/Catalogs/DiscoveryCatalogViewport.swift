import Foundation
import Observation

/// Independent catalog rows and full counts. Selected/editor values live outside
/// this reversible window, so an off-page selection never pins a discovery row.
@MainActor
@Observable
final class DiscoveryCatalogViewport<Item: Decodable & Identifiable & Sendable> where Item.ID == Int {
    // Keep teardown off the early-iOS-26 isolated-deinit runtime path (swift#88036).
    // Cancellation and authority retirement remain explicit lifecycle operations.
    nonisolated deinit {}
    private(set) var window: AgendaItemWindow<Item>?
    private(set) var counts: DiscoveryCounts?
    private(set) var query = ""
    private(set) var archive: DiscoveryArchive = .active
    private(set) var errorMessage: String?
    private(set) var hasLostAuthority = false
    private(set) var isLoading = false
    private(set) var retryAt: Date?
    @ObservationIgnored private var context: String?
    @ObservationIgnored private var generation = UUID()
    @ObservationIgnored private var observedCounts: [UUID: (version: String, counts: DiscoveryCounts)] = [:]
    @ObservationIgnored private var acceptedReadID: UUID?
    @ObservationIgnored private var pendingRefresh: (id: UUID, window: AgendaItemWindow<Item>)?
    @ObservationIgnored private var activeCatalogReadIDs: Set<UUID> = []
    @ObservationIgnored private var read: ((String, DiscoveryArchive, BoardPageRequest) async throws -> DiscoveryPage<Item>)?

    var items: [Item] { window?.items ?? [] }
    var totalCount: Int? { counts == nil ? nil : window?.totalCount }

    func close() {
        pendingRefresh?.window.close(); pendingRefresh = nil
        generation = UUID(); window?.close(); window = nil; counts = nil; observedCounts = [:]; acceptedReadID = nil; activeCatalogReadIDs = []
        context = nil; read = nil; query = ""; archive = .active
        errorMessage = nil; hasLostAuthority = false; isLoading = false; retryAt = nil
    }

    @discardableResult
    func load(context nextContext: String, query nextQuery: String, archive nextArchive: DiscoveryArchive,
              read: @escaping (String, DiscoveryArchive, BoardPageRequest) async throws -> DiscoveryPage<Item>) async -> Bool {
        let changed = context != nextContext || query != nextQuery || archive != nextArchive || hasLostAuthority
        if changed {
            let cooldown = context == nextContext ? retryAt : nil
            close(); context = nextContext; query = nextQuery; archive = nextArchive; retryAt = cooldown
        }
        self.read = read
        return await refresh()
    }

    @discardableResult
    func refresh() async -> Bool {
        guard let read, !isLoading else { return false }
        guard retryAt.map({ $0 <= Date() }) ?? true else {
            errorMessage = "Workspace discovery is temporarily limited. Try again after the cooldown."
            return false
        }
        let owner = generation, readID = pendingRefresh?.id ?? UUID(), search = query, status = archive, previous = window
        isLoading = true; errorMessage = nil
        activeCatalogReadIDs = Set([acceptedReadID, readID].compactMap { $0 })
        defer { if generation == owner { isLoading = false } }
        let candidate = pendingRefresh?.window ?? AgendaItemWindow<Item>(readPage: { [weak self] page in
            guard let self, self.generation == owner, self.activeCatalogReadIDs.contains(readID) else { throw CancellationError() }
            let result = try await self.authorized(owner: owner, readID: readID, page: page) {
                try await read(search, status, page)
            } confirm: {
                let proof = try await read(search, status, BoardPageRequest(pageSize: 1))
                guard !proof.collectionVersion.isEmpty, proof.items.count <= 1,
                      proof.items.allSatisfy({ $0.id > 0 }), proof.totalCount.map({ $0 >= proof.items.count }) == true,
                      proof.nextCursor.map({ !$0.isEmpty }) ?? true,
                      !proof.items.isEmpty || proof.nextCursor == nil,
                      let counts = proof.counts, counts.activeCount >= 0, counts.archivedCount >= 0 else {
                    throw APIError.requestFailed(502, "Catalog authority could not be confirmed.")
                }
            }
            guard self.generation == owner, self.activeCatalogReadIDs.contains(readID) else { throw CancellationError() }
            if page.cursor == nil {
                guard let counts = result.counts, counts.activeCount >= 0, counts.archivedCount >= 0 else {
                    throw APIError.requestFailed(502, "Catalog counts could not be reconciled.")
                }
                self.observedCounts[readID] = (result.collectionVersion, counts)
            }
            return result.windowPage
        }, retaining: previous)
        let accepted = await candidate.refresh()
        guard generation == owner else { candidate.close(); observedCounts.removeValue(forKey: readID); return false }
        if accepted, !hasLostAuthority, previous.map({ candidate.retainViewport(from: $0) }) ?? true {
            pendingRefresh = nil
            previous?.close(); window = candidate; acceptedReadID = readID
            activeCatalogReadIDs = [readID]
            observedCounts = observedCounts.filter { $0.key == readID }; publishCounts(); errorMessage = nil; retryAt = nil
            return true
        }
        errorMessage = candidate.errorMessage ?? "Catalog changed near your visible rows. Refresh again."
        retryAt = candidate.retryAt
        if candidate.authorityDenied || hasLostAuthority { retireAuthority() }
        else if candidate.hasPendingRefill { pendingRefresh = (readID, candidate) }
        else if previous == nil { window = candidate; acceptedReadID = readID }
        else { pendingRefresh = nil; candidate.close(); observedCounts.removeValue(forKey: readID); activeCatalogReadIDs.remove(readID) }
        return false
    }

    func next() async { await continueWindow(forward: true) }
    func previous() async { await continueWindow(forward: false) }

    func continueVisible(first: Int?, last: Int?) async {
        guard let window, errorMessage == nil else { return }
        window.visibleTaskID = first
        if let first, let index = items.firstIndex(where: { $0.id == first }), index < 10, window.hasEarlier {
            await previous()
        } else if let last, let index = items.firstIndex(where: { $0.id == last }), index >= items.count - 15 {
            await next()
        }
    }

    /// Receipt epochs reject held pre-write pages without erasing unrelated pins.
    func acknowledgeMutation(removedID: Int? = nil) {
        pendingRefresh?.window.close(); pendingRefresh = nil
        generation = UUID(); isLoading = false; counts = nil; observedCounts = [:]; activeCatalogReadIDs = []
        if let removedID { window?.retireAcknowledgedCatalogItem(removedID) }
        else { window?.invalidateAcknowledgedCatalogRead() }
        // The old window's read closure has the retired epoch. Refresh builds a
        // fresh closure; no bound cursor is reused after a confirmed write.
    }

    func denyAuthority() { retireAuthority() }

    private func continueWindow(forward: Bool) async {
        guard let window, !isLoading, !hasLostAuthority, errorMessage == nil else { return }
        let owner = generation
        if forward { await window.loadNext() } else { await window.loadPrevious() }
        guard generation == owner, self.window === window else { return }
        errorMessage = window.errorMessage
        retryAt = window.retryAt
        if window.authorityDenied || hasLostAuthority { retireAuthority() }
        else { publishCounts() }
    }

    private func publishCounts() {
        guard let acceptedReadID, let observed = observedCounts[acceptedReadID] else { return }
        if observed.version == window?.collectionVersion { counts = observed.counts }
    }

    private func authorized<Value>(owner: UUID, readID: UUID, page: BoardPageRequest,
        read: () async throws -> Value, confirm: () async throws -> Void) async throws -> Value {
        do {
            let value = try await read()
            guard generation == owner, activeCatalogReadIDs.contains(readID) else { throw CancellationError() }
            return value
        } catch {
            guard generation == owner, activeCatalogReadIDs.contains(readID) else { throw CancellationError() }
            let status = (error as? APIError)?.statusCode
            if error is AuthError || status.map({ [401, 402, 403].contains($0) }) == true { hasLostAuthority = true }
            if status == 404 {
                if page.anchorID != nil || page.beforeID != nil {
                    do { try await confirm(); guard generation == owner, activeCatalogReadIDs.contains(readID) else { throw CancellationError() } }
                    catch { guard generation == owner, activeCatalogReadIDs.contains(readID) else { throw CancellationError() }; hasLostAuthority = true; throw error }
                } else { hasLostAuthority = true }
            }
            throw error
        }
    }

    private func retireAuthority() {
        pendingRefresh?.window.close(); pendingRefresh = nil
        generation = UUID(); isLoading = false
        errorMessage = errorMessage ?? "Workspace discovery access could not be confirmed. Refresh to retry."
        window?.close(); window = nil; counts = nil; observedCounts = [:]; acceptedReadID = nil; activeCatalogReadIDs = []; hasLostAuthority = true
    }
}
