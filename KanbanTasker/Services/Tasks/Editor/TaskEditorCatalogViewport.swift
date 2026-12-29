import Foundation
import Observation

/// Selected values are scalar draft choices, never pinned discovery rows.
@MainActor
@Observable
final class EditorCatalogChoices<Item: Decodable & Identifiable & Sendable> where Item.ID == Int {
    // Keep teardown off the early-iOS-26 isolated-deinit runtime path (swift#88036).
    // Cancellation and authority retirement remain explicit lifecycle operations.
    nonisolated deinit {}
    private(set) var window: AgendaItemWindow<Item>?
    private(set) var selected: Item?
    private(set) var query = ""
    private(set) var errorMessage: String?
    @ObservationIgnored private var generation = UUID()
    @ObservationIgnored private var selectionGeneration = UUID()
    var selectionIdentity: UUID { selectionGeneration }

    func close() {
        generation = UUID(); selectionGeneration = UUID()
        window?.close(); window = nil; selected = nil; query = ""; errorMessage = nil
    }

    func choose(_ item: Item?) { selectionGeneration = UUID(); selected = item }

    func acceptResolved(_ item: Item?, matching identity: UUID) {
        if selectionGeneration == identity { selected = item }
    }

    func retainSelection(from previous: EditorCatalogChoices<Item>) {
        selected = previous.selected; selectionGeneration = previous.selectionGeneration
    }

    @discardableResult
    func load(query next: String, selectedID: Int?, force: Bool = false,
              retaining previous: AgendaItemWindow<Item>? = nil,
              read: @escaping (String, BoardPageRequest) async throws -> CollectionPageResponse<Item>,
              resolve: @escaping (Int) async throws -> Item) async -> Bool {
        let changedQuery = query != next || window == nil
        if changedQuery {
            generation = UUID(); window?.close(); query = next
            window = AgendaItemWindow(readPage: { request in try await read(next, request) }, retaining: previous)
        }
        let owner = generation, draftOwner = selectionGeneration
        guard let window else { return false }
        if changedQuery || force {
            guard await window.refresh(), generation == owner else {
                if generation == owner { errorMessage = window.errorMessage }
                return false
            }
        }
        guard generation == owner else { return false }
        do {
            if let selectedID, selectedID > 0, force || selected?.id != selectedID {
                let item: Item
                if let loaded = window.items.first(where: { $0.id == selectedID }) { item = loaded }
                else { item = try await resolve(selectedID) }
                guard generation == owner, selectionGeneration == draftOwner else { return true }
                guard item.id == selectedID else { throw APIError.requestFailed(502, "The selected option could not be reconciled.") }
                selected = item
            }
            errorMessage = nil
            return true
        } catch is CancellationError { return false }
        catch {
            guard generation == owner else { return false }
            if selectionGeneration == draftOwner { errorMessage = APIError.userFacingMessage(for: error) }
            return false
        }
    }
}

@MainActor
@Observable
final class TaskEditorCatalogViewport {
    // Keep teardown off the early-iOS-26 isolated-deinit runtime path (swift#88036).
    // Cancellation and authority retirement remain explicit lifecycle operations.
    nonisolated deinit {}
    let boards = EditorCatalogChoices<Board>()
    let lists = EditorCatalogChoices<TaskList>()
    let columns = EditorCatalogChoices<KanbanColumn>()
    private(set) var workspaceID = 0
    private(set) var boardID = 0
    private(set) var isLoading = false
    private(set) var errorMessage: String?
    private(set) var hasLostAuthority = false
    private(set) var defaultCategory = ""
    private(set) var columnQuery = ""
    @ObservationIgnored private var context: String?
    @ObservationIgnored private var generation = UUID()
    @ObservationIgnored private var columnGeneration = UUID()
    @ObservationIgnored private var columnSelectionRead = UUID()
    @ObservationIgnored private var boardQueryRead = UUID()
    @ObservationIgnored private var columnQueryRead = UUID()
    @ObservationIgnored private var api: (any TaskEditorCatalogAPIProviding)?
    @ObservationIgnored private var unconfirmedAuthority = false
    @ObservationIgnored private var columnSelectionError: String?

    var selectionOwner: UUID { generation }
    var contextIdentity: String? { context }

    func ownsSelection(_ owner: UUID) -> Bool {
        generation == owner && context != nil && !hasLostAuthority
    }

    func close() {
        generation = UUID(); columnGeneration = UUID(); columnSelectionRead = UUID(); context = nil; api = nil
        boardQueryRead = UUID(); columnQueryRead = UUID()
        boards.close(); lists.close(); columns.close()
        workspaceID = 0; boardID = 0; defaultCategory = ""; columnQuery = ""
        isLoading = false; errorMessage = nil; hasLostAuthority = false; unconfirmedAuthority = false
        columnSelectionError = nil
    }

    @discardableResult
    func loadBoardScope(api: any TaskEditorCatalogAPIProviding, workspaceID: Int,
                        ownerIdentity: String, selectedID: Int?, query: String = "",
                        force: Bool = false) async -> Bool {
        let identity = "\(ownerIdentity):\(workspaceID)"
        if context != identity || hasLostAuthority {
            close()
            context = identity
        }
        self.api = api
        self.workspaceID = workspaceID
        let owner = generation
        isLoading = true
        defer {
            if generation == owner { isLoading = false }
        }
        if selectedID == nil { boards.choose(nil) }
        let accepted = await loadBoards(query: query, selectedID: selectedID, force: force)
        return accepted && generation == owner && !hasLostAuthority
    }

    @discardableResult
    func selectBoardScope(_ board: Board?, from window: AgendaItemWindow<Board>?, owner: UUID) -> Bool {
        guard ownsSelection(owner), boards.window === window else { return false }
        if let board {
            guard let current = window?.items.first(where: { $0.id == board.id }) else { return false }
            boards.choose(current)
        } else {
            boards.choose(nil)
        }
        return true
    }

    @discardableResult
    func loadDestination(api: any TaskEditorCatalogAPIProviding, workspaceID: Int, ownerIdentity: String,
                         boardID: Int?, columnName: String,
                         selectFirstColumnWhenUnresolved: Bool = false) async -> Bool {
        let identity = "\(ownerIdentity):\(workspaceID)"
        if context != identity || hasLostAuthority { close(); context = identity }
        self.api = api; self.workspaceID = workspaceID
        let owner = generation
        isLoading = true; errorMessage = nil
        defer { if generation == owner { isLoading = false } }
        let loaded = await loadBoards(query: boards.query, selectedID: boardID, force: true)
        guard generation == owner, loaded, !hasLostAuthority else { return false }
        if boards.selected == nil { boards.choose(boards.window?.items.first) }
        guard let selected = boards.selected else { return false }
        let boardIntent = boards.selectionIdentity
        let liveName = self.boardID == selected.id ? columns.selected?.columnName ?? columnName : columnName
        let accepted = await loadColumns(boardID: selected.id, name: liveName, query: columnQuery, force: true,
                                         selectFirstColumnWhenUnresolved: selectFirstColumnWhenUnresolved)
        return accepted && generation == owner && boards.selectionIdentity == boardIntent
            && boards.selected?.id == selected.id
    }

    @discardableResult
    func load(api: any TaskEditorCatalogAPIProviding, workspaceID: Int, ownerIdentity: String, task: KanbanTask) async -> Bool {
        let identity = "\(ownerIdentity):\(workspaceID)"
        if context != identity || hasLostAuthority { close(); context = identity }
        self.api = api; self.workspaceID = workspaceID
        let owner = generation
        isLoading = true; errorMessage = nil
        defer { if generation == owner { isLoading = false } }
        let chosenBoardID = boards.selected?.id ?? task.boardId
        let loadedBoards = await loadBoards(query: boards.query, selectedID: chosenBoardID, force: true)
        guard generation == owner else { return false }
        let loadedLists = await loadLists(query: lists.query, selectedID: lists.selected?.id, force: true)
        guard generation == owner else { return false }
        // Sample live choices after held board/list reads; a refresh must not
        // reopen the original task's board over a newer location draft.
        let liveBoardID = boards.selected?.id ?? chosenBoardID
        let liveCategory = boardID == liveBoardID ? columns.selected?.columnName ?? task.category : task.category
        let loadedColumns = await loadColumns(boardID: liveBoardID, name: liveCategory, query: columnQuery, force: true)
        guard generation == owner else { return false }
        synchronizeFailures()
        return loadedBoards && loadedLists && loadedColumns && !hasLostAuthority
    }

    @discardableResult
    func loadBoards(query: String, selectedID: Int?, force: Bool = false) async -> Bool {
        guard let api, workspaceID > 0, !hasLostAuthority else { return false }
        if boards.query != query || boards.window == nil { boardQueryRead = UUID() }
        let owner = generation, workspace = workspaceID, readID = boardQueryRead
        let result = await boards.load(query: query, selectedID: selectedID, force: force, read: { [weak self] search, page in
            guard let self else { throw CancellationError() }
            return try await self.authorized(owner: owner, seek: page.anchorID != nil || page.beforeID != nil,
                isCurrentRead: { self.boardQueryRead == readID }) {
                try await api.getEditorBoardPage(workspaceID: workspace, query: search, page: page)
            } confirm: {
                _ = try await api.getEditorBoardPage(workspaceID: workspace, query: search, page: BoardPageRequest(pageSize: 1))
            }
        }, resolve: { [weak self] id in
            guard let self else { throw CancellationError() }
            return try await self.authorized(owner: owner, seek: true, isCurrentRead: { self.boardQueryRead == readID }) {
                try await api.getEditorBoard(workspaceID: workspace, boardID: id)
            } confirm: {
                _ = try await api.getEditorBoardPage(workspaceID: workspace, query: "", page: BoardPageRequest(pageSize: 1))
            }
        })
        guard generation == owner, boardQueryRead == readID else { return false }
        synchronizeFailures(); return result && !hasLostAuthority
    }

    @discardableResult
    func loadLists(query: String, selectedID: Int?, force: Bool = false) async -> Bool {
        guard let api, workspaceID > 0, !hasLostAuthority else { return false }
        let owner = generation, workspace = workspaceID
        let result = await lists.load(query: query, selectedID: selectedID, force: force, read: { [weak self] search, page in
            guard let self else { throw CancellationError() }
            return try await self.authorized(owner: owner, seek: page.anchorID != nil || page.beforeID != nil) {
                try await api.getEditorListPage(workspaceID: workspace, query: search, page: page)
            } confirm: {
                _ = try await api.getEditorListPage(workspaceID: workspace, query: search, page: BoardPageRequest(pageSize: 1))
            }
        }, resolve: { [weak self] id in
            guard let self else { throw CancellationError() }
            return try await self.authorized(owner: owner, seek: true) {
                try await api.getEditorList(workspaceID: workspace, listID: id)
            } confirm: {
                _ = try await api.getEditorListPage(workspaceID: workspace, query: "", page: BoardPageRequest(pageSize: 1))
            }
        })
        guard generation == owner else { return false }
        synchronizeFailures(); return result && !hasLostAuthority
    }

    @discardableResult
    func loadColumns(boardID: Int, name: String, query: String, force: Bool = false,
                     selectFirstColumnWhenUnresolved: Bool = false) async -> Bool {
        guard let api, workspaceID > 0, !hasLostAuthority else { return false }
        columnSelectionError = nil
        if self.boardID != boardID {
            columnGeneration = UUID(); columns.close(); self.boardID = boardID; defaultCategory = ""
        }
        columnQuery = query
        let selectionRead = UUID(); columnSelectionRead = selectionRead
        let owner = generation, columnOwner = columnGeneration, workspace = workspaceID
        let draftOwner = columns.selectionIdentity
        let boardIntent = boards.selectionIdentity
        do {
            for attempt in 0..<2 {
                let selection = try await authorized(owner: owner, seek: true,
                    isCurrentRead: { self.columnSelectionRead == selectionRead && self.columnGeneration == columnOwner }) {
                    try await api.getEditorColumnSelection(workspaceID: workspace, boardID: boardID, name: name)
                } confirm: {
                    _ = try await api.getEditorColumnPage(workspaceID: workspace, boardID: boardID, query: "", page: BoardPageRequest(pageSize: 1))
                }
                try Task.checkCancellation()
                guard columnGeneration == columnOwner, columnSelectionRead == selectionRead else { throw CancellationError() }
                // Stage metadata until the accepted discovery window proves the same
                // revision; no old default is acknowledged into the live task draft.
                let result = await loadColumnWindow(api: api, workspace: workspace, boardID: boardID,
                    owner: owner, columnOwner: columnOwner, query: query, force: force || attempt > 0)
                guard generation == owner, columnGeneration == columnOwner, columnSelectionRead == selectionRead else { return false }
                synchronizeFailures()
                guard result, !hasLostAuthority else { return false }
                if columns.window?.collectionVersion == selection.collectionVersion {
                    // Conversion starts at the authoritative first column, not
                    // the first retained row of an anchored discovery window.
                    // A newer explicit choice still owns its raw draft.
                    let first = selectFirstColumnWhenUnresolved && name.isEmpty
                        && boards.selectionIdentity == boardIntent && boards.selected?.id == boardID
                        ? selection.firstConfiguredColumn?.details : nil
                    columns.acceptResolved(selection.selected?.details ?? first, matching: draftOwner)
                    if columns.selectionIdentity == draftOwner { defaultCategory = selection.defaultCategory }
                    return true
                }
            }
            columnSelectionError = "Workspace columns changed while loading. Retry workspace options."
            synchronizeFailures(); return false
        } catch is CancellationError { return false }
        catch {
            guard generation == owner, columnGeneration == columnOwner else { return false }
            guard columnSelectionRead == selectionRead else { synchronizeFailures(); return false }
            columnSelectionError = APIError.userFacingMessage(for: error); synchronizeFailures(); return false
        }
    }

    private func loadColumnWindow(api: any TaskEditorCatalogAPIProviding, workspace: Int, boardID: Int,
                                  owner: UUID, columnOwner: UUID, query: String, force: Bool) async -> Bool {
        if columns.query != query || columns.window == nil { columnQueryRead = UUID() }
        let readID = columnQueryRead
        return await columns.load(query: query, selectedID: nil, force: force, read: { [weak self] search, page in
            guard let self, self.columnGeneration == columnOwner else { throw CancellationError() }
            let result = try await self.authorized(owner: owner, seek: page.anchorID != nil || page.beforeID != nil,
                isCurrentRead: { self.columnGeneration == columnOwner && self.columnQueryRead == readID }) {
                try await api.getEditorColumnPage(workspaceID: workspace, boardID: boardID, query: search, page: page)
            } confirm: {
                _ = try await api.getEditorColumnPage(workspaceID: workspace, boardID: boardID, query: search, page: BoardPageRequest(pageSize: 1))
            }
            guard self.columnGeneration == columnOwner, self.columnQueryRead == readID else { throw CancellationError() }
            return result
        }, resolve: { _ in throw APIError.requestFailed(404, "The selected column is unavailable.") })
    }

    func synchronizeFailures() {
        if unconfirmedAuthority || [boards.window?.authorityDenied, lists.window?.authorityDenied, columns.window?.authorityDenied].contains(true) {
            let message = currentCatalogError()
            boards.close(); lists.close(); columns.close()
            defaultCategory = ""; hasLostAuthority = true; errorMessage = message
        } else {
            errorMessage = currentCatalogError()
        }
    }

    private func currentCatalogError() -> String? {
        let boardError = boards.errorMessage ?? boards.window?.errorMessage
        let listError = lists.errorMessage ?? lists.window?.errorMessage
        let columnError = columns.errorMessage ?? columns.window?.errorMessage
        return columnSelectionError ?? boardError ?? listError ?? columnError
    }

    func retireDeniedAuthority() {
        unconfirmedAuthority = true; synchronizeFailures()
    }

    private func authorized<Value>(owner: UUID, seek: Bool, isCurrentRead: (() -> Bool)? = nil, read: () async throws -> Value,
                                    confirm: () async throws -> Void) async throws -> Value {
        guard generation == owner, !hasLostAuthority, isCurrentRead?() ?? true else { throw CancellationError() }
        do {
            let result = try await read()
            guard generation == owner, isCurrentRead?() ?? true else { throw CancellationError() }
            return result
        } catch {
            guard generation == owner, isCurrentRead?() ?? true else { throw CancellationError() }
            let failure = error as? APIError
            if error is AuthError || failure?.statusCode.map({ [401, 402, 403].contains($0) }) == true { unconfirmedAuthority = true }
            if seek, failure?.statusCode == 404 {
                do {
                    try await confirm()
                    guard generation == owner, isCurrentRead?() ?? true else { throw CancellationError() }
                } catch {
                    guard generation == owner, isCurrentRead?() ?? true else { throw CancellationError() }
                    unconfirmedAuthority = true
                    throw error
                }
            } else if failure?.statusCode == 404 { unconfirmedAuthority = true }
            throw error
        }
    }
}
