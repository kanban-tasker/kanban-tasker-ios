import Foundation
import Observation

/// The manager edits one owned page, not a complete board permutation.
@MainActor
@Observable
final class ConfiguredColumnWindow {
    // Keep teardown off the early-iOS-26 isolated-deinit runtime path (swift#88036).
    // Cancellation and authority retirement remain explicit lifecycle operations.
    nonisolated deinit {}
    enum Mutation {
        case write(KanbanColumn)
        case remove(Int)
        case order([ColumnOrderIntent])
    }

    private(set) var items: [KanbanColumn] = []
    private(set) var collectionVersion: String?
    private(set) var isBusy = false
    private(set) var hasEarlier = false
    private(set) var hasMore = false
    private(set) var errorMessage: String?
    private(set) var needsRefresh = false
    var canWrite: Bool { collectionVersion != nil && !isBusy && !needsRefresh }

    @ObservationIgnored private let read: (BoardPageRequest) async throws -> ConfiguredColumnPage
    @ObservationIgnored private let mutate: (Mutation, String) async throws -> ColumnMutationResult
    @ObservationIgnored private var nextCursor: String?
    @ObservationIgnored private var forwardAnchorID: Int?
    @ObservationIgnored private var generation = UUID()
    @ObservationIgnored private var isClosed = false

    init(read: @escaping (BoardPageRequest) async throws -> ConfiguredColumnPage,
         mutate: @escaping (Mutation, String) async throws -> ColumnMutationResult) {
        self.read = read
        self.mutate = mutate
    }

    func close() {
        isClosed = true
        generation = UUID()
        items = []
        collectionVersion = nil
        isBusy = false
        hasEarlier = false
        hasMore = false
        nextCursor = nil
        forwardAnchorID = nil
        errorMessage = nil
        needsRefresh = false
    }

    func refresh() async { await load(BoardPageRequest(anchorID: items.first?.id)) }

    func requireRefresh() {
        needsRefresh = true
    }

    func requireRefresh(after error: Error) {
        recordFailure(error)
    }

    func next() async {
        guard hasMore else { return }
        let anchor = nextCursor == nil ? items.last?.id : forwardAnchorID
        await load(BoardPageRequest(cursor: nextCursor, anchorID: anchor), excludingID: nextCursor == nil ? anchor : nil)
    }

    func previous() async {
        guard hasEarlier, let first = items.first?.id else { return }
        await load(BoardPageRequest(beforeID: first))
    }

    private func load(_ request: BoardPageRequest, excludingID: Int? = nil) async {
        guard !isClosed, !isBusy else { return }
        let owner = generation
        isBusy = true
        defer { if owner == generation { isBusy = false } }
        do {
            let result = try await read(request)
            try Task.checkCancellation()
            guard owner == generation else { return }
            guard result.items.count <= request.pageSize,
                  Set(result.items.map(\.id)).count == result.items.count else {
                throw APIError.requestFailed(502, "This column page is unavailable.")
            }
            let rows = result.items.filter { $0.id != excludingID }
            if rows.isEmpty && request.beforeID != nil {
                hasEarlier = false
                return
            }
            items = rows
            collectionVersion = result.collectionVersion
            needsRefresh = false
            errorMessage = nil
            if request.beforeID != nil {
                hasEarlier = result.nextCursor != nil
                hasMore = true
                nextCursor = nil // The returned cursor continues backwards, not forwards.
                forwardAnchorID = nil
            } else {
                hasEarlier = result.isAnchoredWindow || request.cursor != nil
                hasMore = result.nextCursor != nil
                nextCursor = result.nextCursor
                forwardAnchorID = request.anchorID
            }
        } catch is CancellationError {
        } catch {
            guard owner == generation else { return }
            recordFailure(error)
        }
    }

    @discardableResult
    func save(_ mutation: Mutation) async -> Bool {
        await save(mutation, reloadEditor: true)
    }

    /// The order editor closes after acknowledgement. Its parent reconciles the
    /// board instead of fetching another editor page anchored to the old order.
    func saveOrderForDismissal(_ moves: [ColumnOrderIntent]) async -> Bool {
        guard !moves.isEmpty else { return false }
        return await save(.order(moves), reloadEditor: false)
    }

    private func save(_ mutation: Mutation, reloadEditor: Bool) async -> Bool {
        guard !isClosed, canWrite, let version = collectionVersion else { return false }
        let owner = generation
        isBusy = true
        do {
            let receipt = try await mutate(mutation, version)
            // An acknowledged write stays successful even if its presentation
            // closes or is cancelled; neither outcome permits mutation replay.
            guard owner == generation else { return true }
            collectionVersion = receipt.collectionVersion
            if case .remove(let id) = mutation { items.removeAll { $0.id == id } }
            needsRefresh = true
            isBusy = false
            // The write is committed. A failed follow-up read must not replay it.
            if reloadEditor && !Task.isCancelled { await refresh() }
            return true
        } catch is CancellationError {
            if owner == generation { isBusy = false }
            return false
        } catch {
            guard owner == generation else { return false }
            isBusy = false
            recordFailure(error)
            return false
        }
    }

    private func recordFailure(_ error: Error) {
        needsRefresh = true
        errorMessage = APIError.userFacingMessage(for: error)
        if [401, 402, 403].contains((error as? APIError)?.statusCode ?? 0) {
            items = []
            collectionVersion = nil
            hasEarlier = false
            hasMore = false
            nextCursor = nil
            forwardAnchorID = nil
        }
    }
}
