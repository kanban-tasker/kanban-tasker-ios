import XCTest
@testable import KanbanTasker

@MainActor final class MicrosoftTodoImportViewportTests: XCTestCase {
    func testActualImportOwnerHasThreeIndependentThousandRowWindowsAndOffPageScalars() async {
        let api = TodoDestinationFixture(), viewport = MicrosoftTodoImportViewport()
        await viewport.load(api: api, owner: "account", workspaceID: 900, boardID: 900, ensureOwner: {})
        XCTAssertEqual(viewport.workspaces.selected?.id, 900); XCTAssertEqual(viewport.destination.boards.selected?.id, 900)
        XCTAssertEqual(viewport.workspaces.window?.items.count, 50); XCTAssertNil(viewport.destination.lists.window)
        viewport.destination.columns.choose(api.column(900, board: 900))
        await traverse(viewport.workspaces.window)
        await traverse(viewport.destination.boards.window)
        await traverse(viewport.destination.columns.window)
        XCTAssertEqual(viewport.workspaces.selected?.id, 900); XCTAssertEqual(viewport.destination.columns.selected?.id, 900)
        XCTAssertTrue(api.boardArchivedReturned, "Preserve the original all-archive board scope")
        viewport.close()
    }

    func testRawSearchDoesNotFilterPartialProviderRowsOrDiscardSelection() async {
        let api = TodoDestinationFixture(), viewport = MicrosoftTodoImportViewport()
        await viewport.load(api: api, owner: "account", workspaceID: 900, boardID: 900, ensureOwner: {})
        _ = await viewport.loadWorkspaces(query: "  İ raw  ", selectedID: 900)
        XCTAssertEqual(api.searches.last, "  İ raw  "); XCTAssertEqual(viewport.workspaces.window?.items.count, 50)
        XCTAssertEqual(viewport.workspaces.selected?.id, 900)
        viewport.close()
    }

    func testHeldOldWorkspaceQueryCannotReplaceNewRawQuery() async {
        let api = TodoDestinationFixture(), viewport = MicrosoftTodoImportViewport()
        await viewport.load(api: api, owner: "account", workspaceID: 900, boardID: 900, ensureOwner: {})
        api.holdPage = true
        let old = Task { await viewport.loadWorkspaces(query: "old", selectedID: 900) }
        guard await entered(api) else { api.release(); old.cancel(); return }
        _ = await viewport.loadWorkspaces(query: "new", selectedID: 900)
        api.release(); _ = await old.value
        XCTAssertEqual(viewport.workspaces.query, "new"); XCTAssertFalse(viewport.hasLostAuthority)
        viewport.close()
    }

    func testHeldOriginalAccountCannotPublishAfterNewOwner() async {
        let api = TodoDestinationFixture(), viewport = MicrosoftTodoImportViewport()
        api.holdPage = true
        let old = Task { await viewport.load(api: api, owner: "old", workspaceID: 900, boardID: 900, ensureOwner: {}) }
        guard await entered(api) else { api.release(); old.cancel(); return }
        await viewport.load(api: api, owner: "new", workspaceID: 800, boardID: 800, ensureOwner: {})
        api.release(); await old.value
        XCTAssertEqual(viewport.workspaces.selected?.id, 800); XCTAssertEqual(viewport.destination.boards.selected?.id, 800)
        viewport.close()
    }

    func testTransientRetainsScalarsAndDenialRetiresProtectedChoices() async {
        let api = TodoDestinationFixture(), viewport = MicrosoftTodoImportViewport()
        await viewport.load(api: api, owner: "account", workspaceID: 900, boardID: 900, ensureOwner: {})
        api.pageFailure = .requestFailed(503, "Unavailable")
        _ = await viewport.loadWorkspaces(query: "", selectedID: 900, force: true)
        XCTAssertEqual(viewport.workspaces.selected?.id, 900); XCTAssertFalse(viewport.hasLostAuthority)
        api.pageFailure = .requestFailed(403, "Denied")
        _ = await viewport.loadWorkspaces(query: "", selectedID: 900, force: true)
        XCTAssertTrue(viewport.hasLostAuthority); XCTAssertNil(viewport.workspaces.selected); XCTAssertNil(viewport.destination.boards.selected)
        viewport.close()
    }

    func testUnconfirmedMissingWorkspaceProofFailsClosed() async {
        for code in [403, 404, 429, 503] {
            let api = TodoDestinationFixture(), viewport = MicrosoftTodoImportViewport()
            api.pointFailure = .requestFailed(404, "Missing"); api.proofFailure = .requestFailed(code, "Unconfirmed")
            await viewport.load(api: api, owner: "account", workspaceID: 900, boardID: 900, ensureOwner: {})
            XCTAssertTrue(viewport.hasLostAuthority); XCTAssertNil(viewport.workspaces.window)
            viewport.close()
        }
    }

    func testExactRawColumnAndRevisionMustMatchBeforeImportAdmission() async {
        let api = TodoDestinationFixture(), viewport = MicrosoftTodoImportViewport()
        await viewport.load(api: api, owner: "account", workspaceID: 900, boardID: 900, ensureOwner: {})
        let options = options(viewport)
        let admitted = await viewport.proveDestination(options); XCTAssertTrue(admitted)
        api.proofColumnID = 2
        let wrongID = await viewport.proveDestination(options); XCTAssertFalse(wrongID)
        api.proofColumnID = nil; api.selectionVersion = "changed"
        let wrongRevision = await viewport.proveDestination(options); XCTAssertFalse(wrongRevision)
        api.selectionVersion = "one"
        let decomposed = api.column(1, board: 900, name: "e\u{301}")
        viewport.destination.columns.choose(decomposed)
        api.proofName = "é"
        let rawMismatch = await viewport.proveDestination(self.options(viewport)); XCTAssertFalse(rawMismatch)
        viewport.close()
    }

    func testHeldColumnProofRejectsLatestWorkspaceOrColumnChoice() async {
        let api = TodoDestinationFixture(), viewport = MicrosoftTodoImportViewport()
        await viewport.load(api: api, owner: "account", workspaceID: 900, boardID: 900, ensureOwner: {})
        let submitted = options(viewport); api.holdSelection = true
        let proof = Task { await viewport.proveDestination(submitted) }
        guard await entered(api) else { api.release(); proof.cancel(); return }
        viewport.destination.columns.choose(api.column(42, board: 900))
        api.release(); let accepted = await proof.value
        XCTAssertFalse(accepted); XCTAssertEqual(viewport.destination.columns.selected?.id, 42)
        viewport.close()
    }

    func testHeldSameQueryContinuationDenialCannotRetireAcceptedRefresh() async {
        let api = TodoDestinationFixture(), viewport = MicrosoftTodoImportViewport()
        await viewport.load(api: api, owner: "account", workspaceID: 900, boardID: 900, ensureOwner: {})
        guard let oldWindow = viewport.workspaces.window else { return XCTFail("Missing window") }
        oldWindow.visibleTaskID = 42; oldWindow.pinnedTaskIDs = [43]
        api.holdPage = true; api.heldPageFailure = .requestFailed(403, "Old denial")
        let old = Task { await oldWindow.loadNext() }
        guard await entered(api) else { api.release(); old.cancel(); return }
        let refreshed = await viewport.loadWorkspaces(query: "", selectedID: 900, force: true)
        XCTAssertTrue(refreshed)
        let accepted = viewport.workspaces.window
        let ids = accepted?.items.map(\.id)
        api.release(); await old.value; viewport.synchronizeFailures()
        XCTAssertTrue(viewport.workspaces.window === accepted)
        XCTAssertEqual(accepted?.items.map(\.id), ids); XCTAssertEqual(accepted?.totalCount, 1_000)
        XCTAssertEqual(accepted?.visibleTaskID, 42); XCTAssertEqual(accepted?.pinnedTaskIDs, [43])
        XCTAssertEqual(viewport.workspaces.selected?.id, 900); XCTAssertEqual(viewport.destination.boards.selected?.id, 900)
        XCTAssertFalse(viewport.hasLostAuthority); viewport.close()
    }

    func testHeldSameQueryMissingScalarProofCannotRetireAcceptedRefresh() async {
        let api = TodoDestinationFixture(), viewport = MicrosoftTodoImportViewport()
        await viewport.load(api: api, owner: "account", workspaceID: 900, boardID: 900, ensureOwner: {})
        viewport.workspaces.window?.visibleTaskID = 42; viewport.workspaces.window?.pinnedTaskIDs = [43]
        api.pointFailure = .requestFailed(404, "Missing old selection")
        api.holdProof = true; api.proofFailure = .requestFailed(503, "Old unconfirmed proof")
        let old = Task { await viewport.loadWorkspaces(query: "", selectedID: 900, force: true) }
        guard await entered(api) else { api.release(); old.cancel(); return }
        api.pointFailure = nil; api.proofFailure = nil
        let refreshed = await viewport.loadWorkspaces(query: "", selectedID: 900, force: true)
        XCTAssertTrue(refreshed)
        let accepted = viewport.workspaces.window
        api.release(); _ = await old.value; viewport.synchronizeFailures()
        XCTAssertTrue(viewport.workspaces.window === accepted); XCTAssertEqual(accepted?.totalCount, 1_000)
        XCTAssertEqual(accepted?.visibleTaskID, 42); XCTAssertEqual(accepted?.pinnedTaskIDs, [43])
        XCTAssertEqual(viewport.workspaces.selected?.id, 900); XCTAssertEqual(viewport.destination.boards.selected?.id, 900)
        XCTAssertFalse(viewport.hasLostAuthority); viewport.close()
    }

    func testHeldSameAuthorityDenialRetiresProtectedChoicesDespiteNewColumnIntent() async {
        let api = TodoDestinationFixture(), viewport = MicrosoftTodoImportViewport()
        await viewport.load(api: api, owner: "account", workspaceID: 900, boardID: 900, ensureOwner: {})
        let submitted = options(viewport)
        api.holdSelection = true; api.heldSelectionFailure = .requestFailed(403, "Old column denied")
        let old = Task { await viewport.proveDestination(submitted) }
        guard await entered(api) else { api.release(); old.cancel(); return }
        let newerDraft = api.column(42, board: 900)
        viewport.destination.columns.choose(newerDraft)
        api.release(); let admitted = await old.value
        XCTAssertFalse(admitted); XCTAssertTrue(viewport.hasLostAuthority)
        XCTAssertNil(viewport.destination.columns.selected); XCTAssertNil(viewport.workspaces.selected)
        XCTAssertNil(viewport.destination.boards.selected)
        XCTAssertEqual(newerDraft.columnName, "Column 42", "Independent submitted/draft values are not rewritten by denial")
        viewport.close()
    }

    func testHeldColumnDenialCannotRetireNewAcceptedWorkspaceAuthorityRead() async {
        let api = TodoDestinationFixture(), viewport = MicrosoftTodoImportViewport()
        await viewport.load(api: api, owner: "account", workspaceID: 900, boardID: 900, ensureOwner: {})
        let submitted = options(viewport)
        api.holdSelection = true; api.heldSelectionFailure = .requestFailed(403, "Retired authority read")
        let old = Task { await viewport.proveDestination(submitted) }
        guard await entered(api) else { api.release(); old.cancel(); return }
        let refreshed = await viewport.loadWorkspaces(query: "", selectedID: 900, force: true)
        XCTAssertTrue(refreshed)
        viewport.destination.columns.choose(api.column(42, board: 900))
        let accepted = viewport.workspaces.window
        api.release(); let admitted = await old.value
        XCTAssertFalse(admitted); XCTAssertFalse(viewport.hasLostAuthority)
        XCTAssertTrue(viewport.workspaces.window === accepted); XCTAssertEqual(viewport.destination.columns.selected?.id, 42)
        viewport.close()
    }

    func testAmbiguousColumn404ConfirmsAuthorityAndPreservesNewIntentOnlyWhenProven() async {
        let codes: [Int?] = [nil, 429, 503]
        for code in codes {
            let api = TodoDestinationFixture(), viewport = MicrosoftTodoImportViewport()
            await viewport.load(api: api, owner: "account", workspaceID: 900, boardID: 900, ensureOwner: {})
            let submitted = options(viewport)
            api.holdSelection = true; api.heldSelectionFailure = .requestFailed(404, "Missing old column")
            api.columnProofFailure = code.map { .requestFailed($0, "Unconfirmed authority") }
            let old = Task { await viewport.proveDestination(submitted) }
            guard await entered(api) else { api.release(); old.cancel(); return }
            viewport.destination.columns.choose(api.column(42, board: 900))
            api.release(); let admitted = await old.value
            XCTAssertFalse(admitted); XCTAssertEqual(viewport.hasLostAuthority, code != nil)
            XCTAssertEqual(viewport.destination.columns.selected?.id, code == nil ? 42 : nil)
            XCTAssertEqual(api.columnProofReads, 1); viewport.close()
        }
    }

    func testHeldColumn404FailedProofCannotRetireNewAcceptedAuthorityRead() async {
        let api = TodoDestinationFixture(), viewport = MicrosoftTodoImportViewport()
        await viewport.load(api: api, owner: "account", workspaceID: 900, boardID: 900, ensureOwner: {})
        let submitted = options(viewport)
        api.selectionFailure = .requestFailed(404, "Missing old column")
        api.holdColumnProof = true; api.columnProofFailure = .requestFailed(503, "Old unconfirmed proof")
        let old = Task { await viewport.proveDestination(submitted) }
        guard await entered(api) else { api.release(); old.cancel(); return }
        let refreshed = await viewport.loadWorkspaces(query: "", selectedID: 900, force: true)
        XCTAssertTrue(refreshed)
        let accepted = viewport.workspaces.window
        api.release(); let admitted = await old.value
        XCTAssertFalse(admitted); XCTAssertFalse(viewport.hasLostAuthority)
        XCTAssertTrue(viewport.workspaces.window === accepted); XCTAssertEqual(viewport.workspaces.selected?.id, 900)
        viewport.close()
    }

    func testFailedCandidateRestoresAcceptedWindowContinuationAndSelection() async {
        let api = TodoDestinationFixture(), viewport = MicrosoftTodoImportViewport()
        await viewport.load(api: api, owner: "account", workspaceID: 900, boardID: 900, ensureOwner: {})
        let accepted = viewport.workspaces.window
        api.pageFailure = .requestFailed(503, "Transient candidate")
        let refreshed = await viewport.loadWorkspaces(query: "", selectedID: 900, force: true)
        XCTAssertFalse(refreshed); XCTAssertTrue(viewport.workspaces.window === accepted)
        XCTAssertEqual(viewport.workspaces.selected?.id, 900); XCTAssertFalse(viewport.hasLostAuthority)
        api.pageFailure = nil
        accepted?.visibleTaskID = 50; await accepted?.loadNext()
        XCTAssertEqual(accepted?.items.last?.id, 100); XCTAssertEqual(accepted?.totalCount, 1_000)
        XCTAssertNil(accepted?.errorMessage); viewport.close()
    }

    func testHeldCandidatePublicationResamplesLatestScalarAndViewportPins() async {
        let api = TodoDestinationFixture(), viewport = MicrosoftTodoImportViewport()
        await viewport.load(api: api, owner: "account", workspaceID: 900, boardID: 900, ensureOwner: {})
        api.holdPoint = true
        let refresh = Task { await viewport.loadWorkspaces(query: "", selectedID: 900, force: true) }
        guard await entered(api) else { api.release(); refresh.cancel(); return }
        viewport.workspaces.choose(api.workspace(800))
        let selected = viewport.workspaces.selectionIdentity
        viewport.workspaces.window?.visibleTaskID = 42; viewport.workspaces.window?.pinnedTaskIDs = [43]
        api.release(); let refreshed = await refresh.value
        XCTAssertTrue(refreshed); XCTAssertEqual(viewport.workspaces.selected?.id, 800)
        XCTAssertEqual(viewport.workspaces.selectionIdentity, selected)
        XCTAssertEqual(viewport.workspaces.window?.visibleTaskID, 42)
        XCTAssertEqual(viewport.workspaces.window?.pinnedTaskIDs, [43]); XCTAssertFalse(viewport.hasLostAuthority)
        viewport.close()
    }

    func testOwnerCheckBeforeReadPreventsStaleDestinationDispatch() async {
        let api = TodoDestinationFixture(), viewport = MicrosoftTodoImportViewport()
        await viewport.load(api: api, owner: "stale", workspaceID: 900, boardID: 900,
            ensureOwner: { throw CancellationError() })
        XCTAssertTrue(api.searches.isEmpty); XCTAssertNil(viewport.destination.boards.window)
        viewport.close()
    }

    private func options(_ viewport: MicrosoftTodoImportViewport) -> MicrosoftTodoAddOptions {
        MicrosoftTodoAddOptions(workspaceId: viewport.workspaces.selected!.id, boardId: viewport.destination.boards.selected!.id,
            columnName: viewport.destination.columns.selected!.columnName, priority: "None", mapImportantToHigh: true, preserveDates: true)
    }
    private func traverse<Item>(_ window: AgendaItemWindow<Item>?) async where Item: Decodable & Identifiable & Sendable, Item.ID == Int {
        guard let window else { return XCTFail("Missing actual window") }
        for _ in 0..<22 { window.visibleTaskID = window.items.last?.id; await window.loadNext(); XCTAssertLessThanOrEqual(window.items.count, 300) }
        XCTAssertEqual(window.items.last?.id, 1_000)
        for _ in 0..<22 { window.visibleTaskID = window.items.first?.id; await window.loadPrevious(); XCTAssertLessThanOrEqual(window.items.count, 300) }
        XCTAssertEqual(window.items.first?.id, 1)
    }
    private func entered(_ api: TodoDestinationFixture) async -> Bool {
        for _ in 0..<2_000 { if api.held != nil { return true }; await Task.yield() }
        XCTFail("Bounded fixture did not enter"); return false
    }
}

@MainActor final class TodoDestinationFixture: DiscoveryCatalogAPIProviding, TaskEditorCatalogAPIProviding {
    var searches: [String] = [], boardArchivedReturned = false
    var holdPage = false, holdSelection = false, holdProof = false, holdPoint = false
    var held: CheckedContinuation<Void, Never>?
    var pageFailure: APIError?, pointFailure: APIError?, proofFailure: APIError?
    var heldPageFailure: APIError?, heldSelectionFailure: APIError?
    var selectionFailure: APIError?, columnProofFailure: APIError?
    var holdColumnProof = false, columnProofReads = 0
    var selectionVersion = "one", proofColumnID: Int?, proofName: String?
    func getWorkspaceDiscoveryPage(query: String, archive: DiscoveryArchive, page: BoardPageRequest) async throws -> DiscoveryPage<DiscoveryWorkspace> {
        searches.append(query)
        if page.pageSize == 1 {
            let failure = proofFailure
            if holdProof { holdProof = false; await withCheckedContinuation { held = $0 } }
            if let failure { throw failure }
        }
        if let pageFailure { throw pageFailure }
        let rows = slice(page), result = DiscoveryPage(items: rows.ids.map(workspace), nextCursor: rows.cursor,
            collectionVersion: "one", totalCount: 1_000, counts: DiscoveryCounts(activeCount: 1_000, archivedCount: 17),
            isAnchoredWindow: page.anchorID != nil || page.beforeID != nil)
        if holdPage {
            let failure = heldPageFailure
            holdPage = false; await withCheckedContinuation { held = $0 }
            if let failure { throw failure }
        }
        return result
    }
    func getDiscoveryWorkspace(id: Int) async throws -> DiscoveryWorkspace {
        if let pointFailure { throw pointFailure }
        let result = workspace(id)
        if holdPoint { holdPoint = false; await withCheckedContinuation { held = $0 } }
        return result
    }
    func getEditorBoardPage(workspaceID: Int, query: String, page: BoardPageRequest) async throws -> CollectionPageResponse<Board> {
        let rows = slice(page); boardArchivedReturned = true
        return CollectionPageResponse(items: rows.ids.map { board($0, workspace: workspaceID) }, nextCursor: rows.cursor,
            collectionVersion: "one", totalCount: 1_000, isAnchoredWindow: page.anchorID != nil || page.beforeID != nil)
    }
    func getEditorBoard(workspaceID: Int, boardID: Int) async throws -> Board { board(boardID, workspace: workspaceID) }
    func getEditorColumnPage(workspaceID: Int, boardID: Int, query: String, page: BoardPageRequest) async throws -> CollectionPageResponse<KanbanColumn> {
        if page.pageSize == 1 {
            columnProofReads += 1
            let failure = columnProofFailure
            if holdColumnProof { holdColumnProof = false; await withCheckedContinuation { held = $0 } }
            if let failure { throw failure }
        }
        let rows = slice(page)
        return CollectionPageResponse(items: rows.ids.map { column($0, board: boardID) }, nextCursor: rows.cursor,
            collectionVersion: "one", totalCount: 1_000, isAnchoredWindow: page.anchorID != nil || page.beforeID != nil)
    }
    func getEditorColumnSelection(workspaceID: Int, boardID: Int, name: String) async throws -> TaskEditorColumnSelection {
        if let selectionFailure { throw selectionFailure }
        let id = proofColumnID ?? Int(name.replacingOccurrences(of: "Column ", with: "")) ?? 1
        let row = column(id, board: boardID, name: proofName ?? (name.isEmpty ? "Column 1" : name))
        let item = ConfiguredColumnCollectionItem(id: row.id, boardId: boardID, name: row.columnName, position: row.position, details: row)
        let result = TaskEditorColumnSelection(selected: name.isEmpty ? nil : item, defaultCategory: "Column 1", collectionVersion: selectionVersion, firstConfiguredColumn: item)
        if holdSelection {
            let failure = heldSelectionFailure
            holdSelection = false; await withCheckedContinuation { held = $0 }
            if let failure { throw failure }
        }
        return result
    }
    func column(_ id: Int, board: Int, name: String? = nil) -> KanbanColumn {
        KanbanColumn(id: id, boardId: board, columnName: name ?? "Column \(id)", position: id, maxTaskLimit: 0,
            width: nil, colorHex: nil, isArchive: false, isCompleted: false, isFuture: false)
    }
    func workspace(_ id: Int) -> DiscoveryWorkspace {
        DiscoveryWorkspace(id: id, name: "Workspace \(id)", description: "Full raw description", slug: "workspace", role: "Owner",
            createdAt: nil, archivedAt: nil, boardCount: 1_000, listCount: 0)
    }
    private func board(_ id: Int, workspace: Int) -> Board {
        Board(id: id, workspaceId: workspace, name: "Board \(id)", notes: "Full notes", description: nil,
            createdAt: nil, archivedAt: id == 900 ? Date(timeIntervalSince1970: 1) : nil, tasks: nil)
    }
    private func slice(_ page: BoardPageRequest) -> (ids: [Int], cursor: String?) {
        let start = page.beforeID.map { max(1, $0 - page.pageSize) } ?? page.cursor.flatMap(Int.init).map { $0 + 1 } ?? page.anchorID ?? 1
        let end = page.beforeID.map { $0 - 1 } ?? min(1_000, start + page.pageSize - 1)
        return (start <= end ? Array(start...end) : [], page.beforeID != nil ? (start > 1 ? String(start) : nil) : (end < 1_000 ? String(end) : nil))
    }
    func release() { held?.resume(); held = nil }
}
