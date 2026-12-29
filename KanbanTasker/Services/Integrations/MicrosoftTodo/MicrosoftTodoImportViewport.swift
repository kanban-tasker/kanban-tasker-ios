import Foundation
import Observation

/// Import-owned choices are independent of workspace startup and task-editor drafts.
@MainActor @Observable
final class MicrosoftTodoImportViewport {
    // Keep teardown off the early-iOS-26 isolated-deinit runtime path (swift#88036).
    // Cancellation and authority retirement remain explicit lifecycle operations.
    nonisolated deinit {}
    private(set) var workspaces = EditorCatalogChoices<DiscoveryWorkspace>()
    let destination = TaskEditorCatalogViewport()
    private(set) var isLoading = false
    private(set) var hasLostAuthority = false
    private(set) var errorMessage: String?
    @ObservationIgnored private var generation = UUID()
    @ObservationIgnored private var workspaceRead = UUID()
    @ObservationIgnored private var acceptedWorkspaceRead: UUID?
    @ObservationIgnored private var stagedWorkspaces: EditorCatalogChoices<DiscoveryWorkspace>?
    @ObservationIgnored private var api: (any DiscoveryCatalogAPIProviding & TaskEditorCatalogAPIProviding)?
    @ObservationIgnored private var ensureOwner: (() throws -> Void)?
    @ObservationIgnored private var identity = ""
    @ObservationIgnored private var presentationRetired = false

    var selectionOwner: UUID { generation }
    func owns(_ owner: UUID) -> Bool { generation == owner && !hasLostAuthority && !presentationRetired }

    func retirePresentation() { close(); presentationRetired = true }

    func close() {
        generation = UUID(); workspaceRead = UUID(); acceptedWorkspaceRead = nil
        stagedWorkspaces?.close(); stagedWorkspaces = nil
        workspaces.close(); destination.close()
        api = nil; ensureOwner = nil; identity = ""; isLoading = false; hasLostAuthority = false; errorMessage = nil
    }

    func load(api: any DiscoveryCatalogAPIProviding & TaskEditorCatalogAPIProviding, owner: String,
              workspaceID: Int, boardID: Int?, ensureOwner: @escaping () throws -> Void) async {
        guard !presentationRetired else { return }
        if identity != owner || hasLostAuthority { close(); identity = owner }
        self.api = api; self.ensureOwner = ensureOwner
        let lease = generation
        isLoading = true
        defer { if generation == lease { isLoading = false } }
        guard await loadWorkspaces(query: workspaces.query, selectedID: workspaceID, force: true), owns(lease) else { return }
        if workspaces.selected == nil { workspaces.choose(workspaces.window?.items.first) }
        guard let selected = workspaces.selected else { return }
        await loadDestination(workspaceID: selected.id, boardID: boardID)
    }

    @discardableResult
    func loadWorkspaces(query: String, selectedID: Int?, force: Bool = false) async -> Bool {
        guard let api, let ensureOwner, !hasLostAuthority else { return false }
        let previous = workspaces, previousRead = acceptedWorkspaceRead ?? workspaceRead
        let replacement = force || previous.query != query || previous.window == nil
        if !replacement, stagedWorkspaces != nil { return false }
        if previous.query == query, let retryAt = previous.window?.retryAt, retryAt > Date() { return false }
        let choices: EditorCatalogChoices<DiscoveryWorkspace>
        if replacement {
            stagedWorkspaces?.close()
            choices = EditorCatalogChoices<DiscoveryWorkspace>(); choices.retainSelection(from: previous)
            stagedWorkspaces = choices; workspaceRead = UUID()
        } else { choices = previous }
        let selectedGeneration = previous.selectionIdentity
        let lease = generation, readID = workspaceRead
        let result = await choices.load(query: query, selectedID: selectedID, force: force,
            retaining: previous.query == query ? previous.window : nil, read: { [weak self] search, page in
            guard let self else { throw CancellationError() }
            return try await self.workspaceAuthorized(lease: lease, readID: readID, seek: page.anchorID != nil || page.beforeID != nil) {
                try ensureOwner()
                let result = try await api.getWorkspaceDiscoveryPage(query: search, archive: .active, page: page)
                try ensureOwner(); return result.windowPage
            } confirm: {
                try ensureOwner()
                _ = try await api.getWorkspaceDiscoveryPage(query: search, archive: .active, page: BoardPageRequest(pageSize: 1))
                try ensureOwner()
            }
        }, resolve: { [weak self] id in
            guard let self else { throw CancellationError() }
            return try await self.workspaceAuthorized(lease: lease, readID: readID, seek: true) {
                try ensureOwner(); let scalar = try await api.getDiscoveryWorkspace(id: id); try ensureOwner()
                guard scalar.id == id, scalar.archivedAt == nil else { throw APIError.requestFailed(404, "This workspace is unavailable.") }
                return scalar
            } confirm: {
                try ensureOwner()
                _ = try await api.getWorkspaceDiscoveryPage(query: "", archive: .active, page: BoardPageRequest(pageSize: 1))
                try ensureOwner()
            }
        })
        guard owns(lease), workspaceRead == readID else { return false }
        if replacement {
            if !result {
                errorMessage = choices.errorMessage ?? choices.window?.errorMessage
                choices.close(); stagedWorkspaces = nil; workspaceRead = previousRead
                return false
            }
            if previous.query == query, let old = previous.window, let fresh = choices.window,
               !fresh.retainViewport(from: old) {
                errorMessage = "The visible workspace changed. Refresh again before continuing."
                choices.close(); stagedWorkspaces = nil; workspaceRead = previousRead
                return false
            }
            if previous.selectionIdentity != selectedGeneration { choices.retainSelection(from: previous) }
            previous.close(); workspaces = choices; stagedWorkspaces = nil; acceptedWorkspaceRead = readID
        }
        synchronizeFailures(); return result && !hasLostAuthority
    }

    func chooseWorkspace(_ workspace: DiscoveryWorkspace) async {
        guard !hasLostAuthority else { return }
        workspaces.choose(workspace); destination.close()
        await loadDestination(workspaceID: workspace.id, boardID: nil)
    }

    func loadDestination(workspaceID: Int, boardID: Int?) async {
        guard let api, let ensureOwner, !hasLostAuthority else { return }
        let lease = generation, selected = workspaces.selectionIdentity
        let adapter = OwnedTodoDestinationAPI(base: api, ensureOwner: { [weak self] in
            try ensureOwner()
            guard let self, self.owns(lease), self.workspaces.selectionIdentity == selected,
                  self.workspaces.selected?.id == workspaceID else { throw CancellationError() }
        })
        let loaded = await destination.loadDestination(api: adapter, workspaceID: workspaceID,
            ownerIdentity: "\(identity):\(selected)", boardID: boardID,
            columnName: destination.columns.selected?.columnName ?? "")
        guard owns(lease), workspaces.selectionIdentity == selected else { return }
        if loaded, destination.columns.selected == nil {
            destination.columns.choose(destination.columns.window?.items.first)
        }
        synchronizeFailures()
    }

    func chooseBoard(_ board: Board) async {
        guard !hasLostAuthority else { return }
        destination.boards.choose(board)
        let owner = destination.selectionOwner, selection = destination.boards.selectionIdentity
        let loaded = await destination.loadColumns(boardID: board.id, name: "", query: "", force: true)
        guard destination.ownsSelection(owner), destination.boards.selectionIdentity == selection else { return }
        if loaded { destination.columns.choose(destination.columns.window?.items.first) }
        synchronizeFailures()
    }

    /// The name-based write contract must resolve the exact chosen real column.
    func proveDestination(_ options: MicrosoftTodoAddOptions) async -> Bool {
        guard let api, let ensureOwner, !hasLostAuthority, !isLoading,
              workspaces.selected?.id == options.workspaceId, destination.boards.selected?.id == options.boardId,
              let column = destination.columns.selected, column.boardId == options.boardId,
              column.columnName.utf8.elementsEqual(options.columnName.utf8) else { return false }
        let lease = generation, workspaceChoice = workspaces.selectionIdentity
        let authorityRead = acceptedWorkspaceRead, destinationOwner = destination.selectionOwner
        let boardChoice = destination.boards.selectionIdentity, columnChoice = destination.columns.selectionIdentity
        let stillAuthorized = {
            self.owns(lease) && self.workspaces.selectionIdentity == workspaceChoice
                && self.acceptedWorkspaceRead == authorityRead
                && self.workspaces.selected?.id == options.workspaceId
                && self.destination.ownsSelection(destinationOwner)
                && self.destination.boards.selectionIdentity == boardChoice
        }
        let stillSelected = { stillAuthorized() && self.destination.columns.selectionIdentity == columnChoice }
        do {
            try ensureOwner(); try Task.checkCancellation()
            let proof = try await api.getEditorColumnSelection(workspaceID: options.workspaceId, boardID: options.boardId, name: options.columnName)
            try ensureOwner(); try Task.checkCancellation()
            guard stillSelected() else { return false }
            guard let exact = proof.selected?.details, exact.id == column.id, exact.boardId == options.boardId,
                  exact.columnName.utf8.elementsEqual(column.columnName.utf8),
                  proof.collectionVersion == destination.columns.window?.collectionVersion else {
                errorMessage = "Destination changed. Refresh and select the exact column again before importing."
                return false
            }
            return true
        } catch is CancellationError { return false }
        catch {
            guard stillAuthorized() else { return false }
            if (error as? APIError)?.statusCode == 404 {
                do {
                    try ensureOwner(); try Task.checkCancellation()
                    _ = try await api.getEditorColumnPage(workspaceID: options.workspaceId, boardID: options.boardId,
                        query: "", page: BoardPageRequest(pageSize: 1))
                    try ensureOwner(); try Task.checkCancellation()
                    guard stillAuthorized() else { return false }
                } catch is CancellationError { return false }
                catch {
                    guard stillAuthorized() else { return false }
                    retireAuthority(); errorMessage = APIError.userFacingMessage(for: error); return false
                }
            } else if authorityFailure(error) { retireAuthority() }
            if stillSelected() || hasLostAuthority { errorMessage = APIError.userFacingMessage(for: error) }
            return false
        }
    }

    func synchronizeFailures() {
        destination.synchronizeFailures()
        if destination.hasLostAuthority || workspaces.window?.authorityDenied == true { retireAuthority() }
        else { errorMessage = workspaces.errorMessage ?? workspaces.window?.errorMessage ?? destination.errorMessage }
    }

    private func workspaceAuthorized<Value>(lease: UUID, readID: UUID, seek: Bool,
        read: () async throws -> Value, confirm: () async throws -> Void) async throws -> Value {
        do {
            guard owns(lease), workspaceRead == readID else { throw CancellationError() }
            let result = try await read()
            guard owns(lease), workspaceRead == readID else { throw CancellationError() }
            return result
        } catch {
            guard owns(lease), workspaceRead == readID else { throw CancellationError() }
            if (error as? APIError)?.statusCode == 404, seek {
                do { try await confirm(); guard owns(lease), workspaceRead == readID else { throw CancellationError() } }
                catch { guard owns(lease), workspaceRead == readID else { throw CancellationError() }; retireAuthority(); throw error }
            } else if authorityFailure(error) { retireAuthority() }
            throw error
        }
    }

    private func authorityFailure(_ error: Error) -> Bool {
        error is AuthError || (error as? APIError)?.statusCode.map { [401, 402, 403, 404].contains($0) } == true
    }
    private func retireAuthority() {
        hasLostAuthority = true; stagedWorkspaces?.close(); stagedWorkspaces = nil
        workspaces.close(); destination.close()
    }
}

@MainActor private struct OwnedTodoDestinationAPI: TaskEditorCatalogAPIProviding {
    let base: any TaskEditorCatalogAPIProviding
    let ensureOwner: () throws -> Void
    func getEditorBoardPage(workspaceID: Int, query: String, page: BoardPageRequest) async throws -> CollectionPageResponse<Board> {
        try await read { try await base.getEditorBoardPage(workspaceID: workspaceID, query: query, page: page) }
    }
    func getEditorBoard(workspaceID: Int, boardID: Int) async throws -> Board {
        try await read { try await base.getEditorBoard(workspaceID: workspaceID, boardID: boardID) }
    }
    func getEditorColumnPage(workspaceID: Int, boardID: Int, query: String, page: BoardPageRequest) async throws -> CollectionPageResponse<KanbanColumn> {
        try await read { try await base.getEditorColumnPage(workspaceID: workspaceID, boardID: boardID, query: query, page: page) }
    }
    func getEditorColumnSelection(workspaceID: Int, boardID: Int, name: String) async throws -> TaskEditorColumnSelection {
        try await read { try await base.getEditorColumnSelection(workspaceID: workspaceID, boardID: boardID, name: name) }
    }
    private func read<Value>(_ operation: () async throws -> Value) async throws -> Value {
        try ensureOwner()
        do { let value = try await operation(); try ensureOwner(); return value }
        catch { try ensureOwner(); throw error }
    }
}
