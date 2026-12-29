import Foundation
import Observation

/// One owned history page. Real-ID seeks allow navigation after older pages are discarded.
@MainActor @Observable
final class TaskActivityWindow {
    // Keep teardown off the early-iOS-26 isolated-deinit runtime path (swift#88036).
    // Cancellation and authority retirement remain explicit lifecycle operations.
    nonisolated deinit {}
    typealias Reader = @MainActor (BoardPageRequest) async throws -> CollectionPageResponse<TaskActivityEntry>
    static let limit = 50
    private(set) var items: [TaskActivityEntry] = []
    private(set) var hasOlder = false
    private(set) var hasNewer = false
    private(set) var isLoading = false
    private let taskID: Int
    private let read: Reader
    private var generation: UInt64 = 0

    init(taskID: Int, read: @escaping Reader) {
        self.taskID = taskID
        self.read = read
    }

    func refresh() async throws {
        try await load(BoardPageRequest(pageSize: Self.limit), direction: .newest)
    }

    func older() async throws {
        guard hasOlder, let tail = items.last, !isLoading else { return }
        // The inclusive anchor is discarded, leaving up to fifty unseen older rows.
        try await load(BoardPageRequest(pageSize: Self.limit + 1, anchorID: tail.id), direction: .older)
    }

    func newer() async throws {
        guard hasNewer, let head = items.first, !isLoading else { return }
        try await load(BoardPageRequest(pageSize: Self.limit, beforeID: head.id), direction: .newer)
    }

    func close() {
        generation &+= 1
        items = []
        hasOlder = false
        hasNewer = false
        isLoading = false
    }

    func applySaved(_ entry: TaskActivityEntry, isNew: Bool = false) {
        guard entry.taskId == taskID else { return }
        invalidateRead()
        if isNew && hasNewer {
            // A new post belongs at the newest boundary, not beside an unrelated
            // older page. Its ID remains a safe seek if the follow-up read fails.
            items = [entry]
            hasNewer = false
            hasOlder = true
            return
        }
        var rows = items.filter { $0.id != entry.id }
        rows.append(entry)
        rows.sort(by: Self.precedes)
        if rows.count > Self.limit { hasOlder = true }
        items = Array(rows.prefix(Self.limit))
    }

    func remove(_ id: Int) {
        invalidateRead()
        items.removeAll { $0.id == id }
    }

    private func invalidateRead() {
        generation &+= 1
        isLoading = false
    }

    private enum Direction { case newest, older, newer }

    private func load(_ request: BoardPageRequest, direction: Direction) async throws {
        generation &+= 1
        let ownedGeneration = generation
        isLoading = true
        defer { if generation == ownedGeneration { isLoading = false } }
        let page: CollectionPageResponse<TaskActivityEntry>
        do {
            page = try await read(request)
        } catch {
            if generation == ownedGeneration, let apiError = error as? APIError,
               [401, 402, 403].contains(apiError.statusCode ?? 0) { close() }
            throw error
        }
        try Task.checkCancellation()
        guard generation == ownedGeneration else { throw CancellationError() }
        try validate(page, request: request)
        let rows = direction == .older ? page.items.filter { $0.id != request.anchorID } : page.items
        guard direction == .newest || !rows.isEmpty else {
            throw APIError.requestFailed(409, "Activity changed. Refresh to load its latest updates.")
        }
        items = Array(rows.prefix(Self.limit))
        switch direction {
        case .newest: hasNewer = false; hasOlder = page.nextCursor != nil
        case .older: hasNewer = true; hasOlder = page.nextCursor != nil
        case .newer: hasNewer = page.nextCursor != nil; hasOlder = true
        }
    }

    private func validate(_ page: CollectionPageResponse<TaskActivityEntry>, request: BoardPageRequest) throws {
        let anchored = request.anchorID != nil || request.beforeID != nil
        guard !page.collectionVersion.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              page.items.count <= request.pageSize, Set(page.items.map(\.id)).count == page.items.count,
              page.items.allSatisfy({ $0.id > 0 && $0.taskId == taskID && $0.deletedAt == nil }),
              (page.isAnchoredWindow == true) == anchored,
              page.totalCount.map({ $0 >= page.items.count }) ?? false,
              page.nextCursor.map({ !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }) ?? true,
              page.items == page.items.sorted(by: Self.precedes) else {
            throw APIError.requestFailed(502, "Activity could not be loaded safely.")
        }
        if let anchor = request.anchorID, page.items.first?.id != anchor {
            throw APIError.requestFailed(409, "Activity changed. Refresh to load its latest updates.")
        }
    }

    private static func precedes(_ left: TaskActivityEntry, _ right: TaskActivityEntry) -> Bool {
        left.createdAt == right.createdAt ? left.id > right.id : left.createdAt > right.createdAt
    }
}
