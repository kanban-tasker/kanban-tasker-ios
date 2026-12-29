import XCTest
@testable import KanbanTasker

@MainActor
final class TaskEditorCatalogViewportTests: XCTestCase {
    func testAiBoardScopeTraversesThousandBoardsWithIndependentOffWindowScalarAndNoMetadataFanout() async {
        let api = EditorCatalogFixture()
        let owner = TaskEditorCatalogViewport()
        let accepted = await owner.loadBoardScope(api: api, workspaceID: 9,
                                                 ownerIdentity: "ai", selectedID: 999)
        XCTAssertTrue(accepted)
        XCTAssertEqual(owner.boards.selected?.id, 999)
        guard let window = owner.boards.window else { return XCTFail("Missing AI choices") }
        var seen = Set(window.items.map(\.id))
        for _ in 0..<25 where window.hasMore {
            window.visibleTaskID = window.items.last?.id
            await window.loadNext()
            seen.formUnion(window.items.map(\.id))
            XCTAssertLessThanOrEqual(window.items.count, 300)
        }
        XCTAssertEqual(seen.count, 1000)
        for _ in 0..<25 where window.hasEarlier {
            window.visibleTaskID = window.items.first?.id
            await window.loadPrevious()
            XCTAssertLessThanOrEqual(window.items.count, 300)
        }
        XCTAssertEqual(window.items.first?.id, 1)
        XCTAssertEqual(owner.boards.selected?.id, 999)
        XCTAssertFalse(window.items.contains { $0.id == 999 })
        XCTAssertTrue(api.columnBoards.isEmpty)
        XCTAssertEqual(api.columnSelections, 0)
        XCTAssertEqual(api.listPageReads, 0)
        XCTAssertNil(owner.lists.window)
        XCTAssertNil(owner.columns.window)
        owner.close()
    }

    func testAiAllBoardsDoesNotSelectFirstResultOrRepeatCatalogReadOnUnchangedInput() async {
        let api = EditorCatalogFixture()
        let owner = TaskEditorCatalogViewport()
        _ = await owner.loadBoardScope(api: api, workspaceID: 9, ownerIdentity: "ai", selectedID: nil)
        _ = await owner.loadBoardScope(api: api, workspaceID: 9, ownerIdentity: "ai", selectedID: nil)
        XCTAssertNil(owner.boards.selected)
        XCTAssertEqual(api.boardPages.count, 1)
        XCTAssertEqual(api.listPageReads, 0)
        XCTAssertTrue(api.columnBoards.isEmpty)
        owner.close()
    }

    func testAiHeldSelectedLookupCannotReplaceNewerExplicitScopeChoice() async {
        let api = EditorCatalogFixture()
        let owner = TaskEditorCatalogViewport()
        api.holdBoardPoint = true
        let load = Task {
            await owner.loadBoardScope(api: api, workspaceID: 9, ownerIdentity: "ai", selectedID: 999)
        }
        guard await wait({ api.boardContinuation != nil }) else { load.cancel(); return }
        let selected = EditorCatalogFixture.board(42)
        XCTAssertTrue(owner.selectBoardScope(selected, from: owner.boards.window, owner: owner.selectionOwner))
        api.boardContinuation?.resume()
        _ = await load.value
        XCTAssertEqual(owner.boards.selected?.id, 42)
        owner.close()
    }

    func testAiObsoleteRenderedWindowAndOwnerCannotSelectOrClearCurrentScope() async {
        let api = EditorCatalogFixture()
        let owner = TaskEditorCatalogViewport()
        _ = await owner.loadBoardScope(api: api, workspaceID: 9, ownerIdentity: "first", selectedID: 999)
        let oldWindow = owner.boards.window
        let oldOwner = owner.selectionOwner
        _ = await owner.loadBoardScope(api: api, workspaceID: 9, ownerIdentity: "first", selectedID: 999, query: "server query")
        XCTAssertFalse(owner.selectBoardScope(EditorCatalogFixture.board(1), from: oldWindow, owner: oldOwner))
        XCTAssertFalse(owner.selectBoardScope(nil, from: oldWindow, owner: oldOwner))
        let replacedWindow = owner.boards.window
        _ = await owner.loadBoardScope(api: api, workspaceID: 9, ownerIdentity: "second", selectedID: 888)
        XCTAssertFalse(owner.selectBoardScope(nil, from: replacedWindow, owner: oldOwner))
        XCTAssertEqual(owner.boards.selected?.id, 888)
        owner.close()
    }

    func testAiLateOldOwnerDenialCannotRetireAcceptedReplacementScope() async {
        let api = EditorCatalogFixture()
        let owner = TaskEditorCatalogViewport()
        api.holdBoardPage = true
        api.heldBoardPageError = .requestFailed(403, "Old owner")
        let old = Task {
            await owner.loadBoardScope(api: api, workspaceID: 9, ownerIdentity: "old", selectedID: 999)
        }
        guard await wait({ api.boardPageContinuation != nil }) else { old.cancel(); return }
        _ = await owner.loadBoardScope(api: api, workspaceID: 9, ownerIdentity: "new", selectedID: 888)
        let accepted = owner.boards.window
        accepted?.visibleTaskID = 42
        accepted?.pinnedTaskIDs = [42]
        api.boardPageContinuation?.resume()
        _ = await old.value
        XCTAssertFalse(owner.hasLostAuthority)
        XCTAssertTrue(owner.boards.window === accepted)
        XCTAssertEqual(owner.boards.selected?.id, 888)
        XCTAssertEqual(accepted?.visibleTaskID, 42)
        XCTAssertEqual(accepted?.pinnedTaskIDs, [42])
        owner.close()
    }

    func testAiTransientRefreshRetainsSelectedScopeButCurrentDenialRetiresProtectedChoices() async {
        let api = EditorCatalogFixture()
        let owner = TaskEditorCatalogViewport()
        _ = await owner.loadBoardScope(api: api, workspaceID: 9, ownerIdentity: "ai", selectedID: 999)
        let window = owner.boards.window
        api.pageFailure = .requestFailed(503, "Temporary failure")
        let transient = await owner.loadBoardScope(api: api, workspaceID: 9,
                                                  ownerIdentity: "ai", selectedID: 999, force: true)
        XCTAssertFalse(transient)
        XCTAssertFalse(owner.hasLostAuthority)
        XCTAssertTrue(owner.boards.window === window)
        XCTAssertEqual(owner.boards.selected?.id, 999)
        api.pageFailure = .requestFailed(403, "Denied")
        let denied = await owner.loadBoardScope(api: api, workspaceID: 9,
                                               ownerIdentity: "ai", selectedID: 999, force: true)
        XCTAssertFalse(denied)
        XCTAssertTrue(owner.hasLostAuthority)
        XCTAssertNil(owner.boards.selected)
        XCTAssertNil(owner.boards.window)
        owner.close()
    }

    func testAiRenderedIdSelectionUsesCurrentAuthoritativeLabelNotCapturedStaleMetadata() async {
        let api = EditorCatalogFixture()
        let owner = TaskEditorCatalogViewport()
        _ = await owner.loadBoardScope(api: api, workspaceID: 9,
                                      ownerIdentity: "ai", selectedID: nil, query: "server query")
        XCTAssertTrue(owner.selectBoardScope(EditorCatalogFixture.board(42),
                                              from: owner.boards.window, owner: owner.selectionOwner))
        XCTAssertEqual(owner.boards.selected?.id, 42)
        XCTAssertEqual(owner.boards.selected?.name, "Server result")
        XCTAssertEqual(api.boardPages.count, 1)
        owner.close()
    }

    func testImportDestinationEntryUsesExistingBoardColumnWindowsWithoutLoadingListCatalog() async {
        let api = EditorCatalogFixture(), viewport = TaskEditorCatalogViewport()
        let loaded = await viewport.loadDestination(api: api, workspaceID: 9, ownerIdentity: "import", boardID: 999, columnName: "Column 77")
        XCTAssertTrue(loaded); XCTAssertEqual(viewport.boards.selected?.id, 999); XCTAssertEqual(viewport.columns.selected?.id, 77)
        XCTAssertNil(viewport.lists.window); XCTAssertEqual(viewport.boards.window?.items.count, 50)
        viewport.close()
    }

    func testRetiredBoardQueryLate403Or404CannotDenyAcceptedReplacement() async {
        for code in [403, 404] {
            let api = EditorCatalogFixture(), viewport = TaskEditorCatalogViewport()
            _ = await viewport.load(api: api, workspaceID: 9, ownerIdentity: "owner", task: task())
            api.holdBoardPage = true; api.heldBoardPageError = .requestFailed(code, "Retired query")
            let old = Task { await viewport.loadBoards(query: "old", selectedID: 999) }
            guard await wait({ api.boardPageContinuation != nil }) else { api.boardPageContinuation?.resume(); old.cancel(); return }
            api.heldBoardPageError = nil
            _ = await viewport.loadBoards(query: "new", selectedID: 999)
            let accepted = viewport.boards.window
            accepted?.visibleTaskID = 42; accepted?.pinnedTaskIDs = [42]
            api.boardPageContinuation?.resume(); api.boardPageContinuation = nil; _ = await old.value
            XCTAssertFalse(viewport.hasLostAuthority); XCTAssertTrue(viewport.boards.window === accepted)
            XCTAssertEqual(viewport.boards.query, "new"); XCTAssertEqual(viewport.boards.selected?.id, 999)
            XCTAssertEqual(accepted?.visibleTaskID, 42); XCTAssertEqual(accepted?.pinnedTaskIDs, [42])
            viewport.close()
        }
    }

    func testRetiredBoardQueryHeldFailedAuthorityProofCannotDenyReplacement() async {
        let api = EditorCatalogFixture(), viewport = TaskEditorCatalogViewport()
        _ = await viewport.load(api: api, workspaceID: 9, ownerIdentity: "owner", task: task())
        api.pointFailure = .requestFailed(404, "Missing old anchor")
        api.authorityFailure = .requestFailed(503, "Unconfirmed old proof"); api.holdAuthorityProof = true
        let old = Task { await viewport.loadBoards(query: "old", selectedID: 999, force: true) }
        guard await wait({ api.boardPageContinuation != nil }) else { api.boardPageContinuation?.resume(); old.cancel(); return }
        api.pointFailure = nil; api.authorityFailure = nil
        _ = await viewport.loadBoards(query: "new", selectedID: 999)
        let accepted = viewport.boards.window
        accepted?.visibleTaskID = 42; accepted?.pinnedTaskIDs = [42]
        api.boardPageContinuation?.resume(); api.boardPageContinuation = nil; _ = await old.value
        XCTAssertFalse(viewport.hasLostAuthority); XCTAssertTrue(viewport.boards.window === accepted)
        XCTAssertEqual(viewport.boards.selected?.id, 999); XCTAssertEqual(accepted?.pinnedTaskIDs, [42])
        viewport.close()
    }

    func testRetiredColumnSelectionLateDenialCannotEraseNewerQueryAndDraft() async {
        let api = EditorCatalogFixture(), viewport = TaskEditorCatalogViewport()
        _ = await viewport.load(api: api, workspaceID: 9, ownerIdentity: "owner", task: task())
        api.holdColumnSelection = true; api.heldColumnSelectionError = .requestFailed(403, "Old proof denied")
        let old = Task { await viewport.loadColumns(boardID: 999, name: "Column 77", query: "old", force: true) }
        guard await wait({ api.columnContinuation != nil }) else { api.columnContinuation?.resume(); old.cancel(); return }
        api.heldColumnSelectionError = nil
        _ = await viewport.loadColumns(boardID: 999, name: "Column 77", query: "new", force: true)
        viewport.columns.choose(EditorCatalogFixture.column(42, boardID: 999))
        let accepted = viewport.columns.window; accepted?.visibleTaskID = 42; accepted?.pinnedTaskIDs = [42]
        api.columnContinuation?.resume(); api.columnContinuation = nil; _ = await old.value
        XCTAssertFalse(viewport.hasLostAuthority); XCTAssertEqual(viewport.columnQuery, "new")
        XCTAssertEqual(viewport.columns.selected?.id, 42); XCTAssertTrue(viewport.columns.window === accepted)
        XCTAssertEqual(accepted?.pinnedTaskIDs, [42]); viewport.close()
    }

    private func task(boardID: Int = 999) -> KanbanTask {
        var task = KanbanTask.blank(boardId: boardID, columnName: "Column 77")
        task.id = 8; task.workspaceId = 9; task.boardName = "Board \(boardID)"
        return task
    }

    func testActualCatalogOwnerHasIndependentBoundedDiscoveryAndOffPageSelectedScalar() async {
        let api = EditorCatalogFixture(), viewport = TaskEditorCatalogViewport()
        let loaded = await viewport.load(api: api, workspaceID: 9, ownerIdentity: "account:task", task: task())
        XCTAssertTrue(loaded)
        XCTAssertEqual(viewport.boards.selected?.id, 999)
        XCTAssertEqual(viewport.boards.window?.items.count, 50)
        XCTAssertEqual(viewport.columns.selected?.id, 77)
        XCTAssertEqual(api.columnBoards, [999])
        guard let window = viewport.boards.window else { return XCTFail("Missing actual board window") }
        for _ in 0..<22 {
            window.visibleTaskID = window.items.last?.id
            await window.loadNext()
            XCTAssertLessThanOrEqual(window.items.count, 300)
        }
        XCTAssertEqual(window.items.last?.id, 1_000)
        for _ in 0..<22 {
            window.visibleTaskID = window.items.first?.id
            await window.loadPrevious()
            XCTAssertLessThanOrEqual(window.items.count, 300)
        }
        XCTAssertEqual(window.items.first?.id, 1)
        XCTAssertEqual(viewport.boards.selected?.id, 999)
        XCTAssertFalse(window.items.contains { $0.id == 999 })
        XCTAssertTrue(api.boardPages.contains { $0.beforeID != nil })
        viewport.close()
    }

    func testHeldSelectedPointDenialRetiresNewerChoiceAndDiscoveryButNotIndependentTaskDraft() async {
        for proofStatus in [403, 404, 429, 503] {
            let api = EditorCatalogFixture(), viewport = TaskEditorCatalogViewport()
            api.holdBoardPoint = true; api.pointFailure = .requestFailed(404, "Missing")
            api.authorityFailure = .requestFailed(proofStatus, "Unconfirmed")
            var draft = task(); draft.title = "Keep unsent title"
            let held = Task { await viewport.load(api: api, workspaceID: 9, ownerIdentity: "owner", task: draft) }
            guard await wait({ api.boardContinuation != nil }) else { held.cancel(); viewport.close(); continue }
            viewport.boards.choose(EditorCatalogFixture.board(42))
            api.boardContinuation?.resume(); _ = await held.value
            XCTAssertTrue(viewport.hasLostAuthority)
            XCTAssertNil(viewport.boards.selected)
            XCTAssertNil(viewport.boards.window)
            XCTAssertEqual(draft.title, "Keep unsent title")
            viewport.close()
        }
    }

    func testConfirmedMissingOldPointCannotReplaceNewerSelection() async {
        let api = EditorCatalogFixture(), viewport = TaskEditorCatalogViewport()
        api.holdBoardPoint = true; api.pointFailure = .requestFailed(404, "Missing")
        let held = Task { await viewport.load(api: api, workspaceID: 9, ownerIdentity: "owner", task: task()) }
        guard await wait({ api.boardContinuation != nil }) else { held.cancel(); viewport.close(); return }
        viewport.boards.choose(EditorCatalogFixture.board(42))
        api.boardContinuation?.resume(); _ = await held.value
        XCTAssertFalse(viewport.hasLostAuthority)
        XCTAssertEqual(viewport.boards.selected?.id, 42)
        XCTAssertEqual(viewport.boardID, 42)
        XCTAssertEqual(viewport.boards.window?.items.count, 50)
        viewport.close()
    }

    func testLateOldEditorOwnerCannotPublishOverReplacementTask() async {
        let api = EditorCatalogFixture(), viewport = TaskEditorCatalogViewport()
        api.holdBoardPoint = true
        let old = Task { await viewport.load(api: api, workspaceID: 9, ownerIdentity: "old", task: task()) }
        guard await wait({ api.boardContinuation != nil }) else { old.cancel(); viewport.close(); return }
        viewport.close()
        let loaded = await viewport.load(api: api, workspaceID: 9, ownerIdentity: "new", task: task(boardID: 42))
        XCTAssertTrue(loaded)
        api.boardContinuation?.resume(); _ = await old.value
        XCTAssertEqual(viewport.boards.selected?.id, 42)
        XCTAssertEqual(viewport.boardID, 42)
        viewport.close()
    }

    func testHeldColumnSelectionKeepsNewerColumnAndCanonicalDefaultNotPartialFirstRow() async {
        let api = EditorCatalogFixture(), viewport = TaskEditorCatalogViewport()
        _ = await viewport.load(api: api, workspaceID: 9, ownerIdentity: "owner", task: task())
        XCTAssertEqual(viewport.columns.selected?.id, 77)
        api.holdColumnSelection = true
        let held = Task { await viewport.loadColumns(boardID: 999, name: "Column 77", query: "", force: true) }
        guard await wait({ api.columnContinuation != nil }) else { held.cancel(); viewport.close(); return }
        viewport.columns.choose(EditorCatalogFixture.column(777, boardID: 999))
        api.columnContinuation?.resume(); _ = await held.value
        XCTAssertEqual(viewport.columns.selected?.id, 777)
        _ = await viewport.loadColumns(boardID: 999, name: "Orphan raw category", query: "", force: true)
        XCTAssertNil(viewport.columns.selected)
        XCTAssertEqual(viewport.defaultCategory, "Canonical default")
        viewport.close()
    }

    func testHeldRefreshSamplesLatestBoardDraftBeforeOpeningOnlyItsColumns() async {
        let api = EditorCatalogFixture(), viewport = TaskEditorCatalogViewport()
        _ = await viewport.load(api: api, workspaceID: 9, ownerIdentity: "owner", task: task())
        api.columnBoards.removeAll(); api.holdBoardPage = true
        let held = Task { await viewport.load(api: api, workspaceID: 9, ownerIdentity: "owner", task: task()) }
        guard await wait({ api.boardPageContinuation != nil }) else { held.cancel(); viewport.close(); return }
        viewport.boards.choose(EditorCatalogFixture.board(42))
        api.boardPageContinuation?.resume(); _ = await held.value
        XCTAssertEqual(viewport.boards.selected?.id, 42)
        XCTAssertEqual(viewport.boardID, 42)
        XCTAssertEqual(api.columnBoards, [42])
        viewport.close()
    }

    func testActualPickerOwnerRejectsClosedReplacementAndDeniedSelections() async {
        let api = EditorCatalogFixture(), viewport = TaskEditorCatalogViewport()
        _ = await viewport.load(api: api, workspaceID: 9, ownerIdentity: "old", task: task())
        let old = viewport.selectionOwner
        XCTAssertTrue(viewport.ownsSelection(old))
        viewport.close()
        XCTAssertFalse(viewport.ownsSelection(old))
        _ = await viewport.load(api: api, workspaceID: 9, ownerIdentity: "new", task: task(boardID: 42))
        XCTAssertFalse(viewport.ownsSelection(old))
        let current = viewport.selectionOwner
        XCTAssertTrue(viewport.ownsSelection(current))
        viewport.retireDeniedAuthority()
        XCTAssertFalse(viewport.ownsSelection(current))
        XCTAssertNil(viewport.boards.selected)
        viewport.close()
    }

    func testHeldOldColumnLookupCannotRestoreOlderSearchQuery() async {
        let api = EditorCatalogFixture(), viewport = TaskEditorCatalogViewport()
        _ = await viewport.load(api: api, workspaceID: 9, ownerIdentity: "owner", task: task())
        api.holdColumnSelection = true
        let old = Task { await viewport.loadColumns(boardID: 999, name: "Column 77", query: "Old search", force: true) }
        guard await wait({ api.columnContinuation != nil }) else { old.cancel(); viewport.close(); return }
        let newer = await viewport.loadColumns(boardID: 999, name: "Column 77", query: "Latest search", force: true)
        XCTAssertTrue(newer)
        api.columnContinuation?.resume(); _ = await old.value
        XCTAssertEqual(viewport.columnQuery, "Latest search")
        XCTAssertEqual(viewport.columns.query, "Latest search")
        XCTAssertEqual(api.columnQueries.last, "Latest search")
        viewport.close()
    }

    func testColumnDefaultCannotBeAcknowledgedAcrossRevisionMismatchAndRecoveryIsBounded() async {
        let api = EditorCatalogFixture(), viewport = TaskEditorCatalogViewport()
        api.columnSelectionVersion = "v1"; api.columnPageVersion = "v2"
        let draft = task()
        let loaded = await viewport.load(api: api, workspaceID: 9, ownerIdentity: "owner", task: draft)
        XCTAssertFalse(loaded)
        XCTAssertEqual(api.columnSelections, 2)
        XCTAssertEqual(api.columnBoards.count, 2)
        XCTAssertNil(viewport.columns.selected)
        XCTAssertTrue(viewport.defaultCategory.isEmpty)
        XCTAssertEqual(draft.category, "Column 77")
        XCTAssertNotNil(viewport.errorMessage)
        viewport.close()
    }

    func testRevisionRecoveryAfterHeldSelectionPreservesNewerOffPageColumnDraft() async {
        let api = EditorCatalogFixture(), viewport = TaskEditorCatalogViewport()
        _ = await viewport.load(api: api, workspaceID: 9, ownerIdentity: "owner", task: task())
        api.columnSelectionVersion = "v1"; api.columnPageVersion = "v2"; api.holdColumnSelection = true
        let held = Task { await viewport.loadColumns(boardID: 999, name: "Column 77", query: "", force: true) }
        guard await wait({ api.columnContinuation != nil }) else { held.cancel(); viewport.close(); return }
        viewport.columns.choose(EditorCatalogFixture.column(777, boardID: 999))
        api.columnSelectionVersion = "v2"
        api.columnContinuation?.resume()
        let loaded = await held.value
        XCTAssertTrue(loaded)
        XCTAssertEqual(viewport.columns.selected?.id, 777)
        XCTAssertEqual(viewport.columns.window?.collectionVersion, "v2")
        XCTAssertEqual(viewport.defaultCategory, "Canonical default")
        viewport.close()
    }

    func testIndependentListWindowIsReversibleBoundedAndKeepsOffPageDraftValue() async {
        let api = EditorCatalogFixture(), viewport = TaskEditorCatalogViewport()
        api.listCount = 1_000
        _ = await viewport.load(api: api, workspaceID: 9, ownerIdentity: "owner", task: task())
        _ = await viewport.loadLists(query: "", selectedID: 999)
        guard let window = viewport.lists.window else { return XCTFail("Missing actual list window") }
        for _ in 0..<22 {
            window.visibleTaskID = window.items.last?.id
            await window.loadNext(); XCTAssertLessThanOrEqual(window.items.count, 300)
        }
        XCTAssertEqual(window.items.last?.id, 1_000)
        for _ in 0..<22 {
            window.visibleTaskID = window.items.first?.id
            await window.loadPrevious(); XCTAssertLessThanOrEqual(window.items.count, 300)
        }
        XCTAssertEqual(window.items.first?.id, 1)
        XCTAssertEqual(viewport.lists.selected?.id, 999)
        XCTAssertFalse(window.items.contains { $0.id == 999 })
        viewport.close()
    }

    func testActualCurrentBoardColumnWindowTraversesBothWaysWithinBoundAndKeepsScalar() async {
        let api = EditorCatalogFixture(), viewport = TaskEditorCatalogViewport()
        _ = await viewport.load(api: api, workspaceID: 9, ownerIdentity: "owner", task: task())
        viewport.columns.choose(EditorCatalogFixture.column(999, boardID: 999))
        guard let window = viewport.columns.window else { return XCTFail("Missing actual column window") }
        for _ in 0..<22 {
            window.visibleTaskID = window.items.last?.id
            await window.loadNext(); XCTAssertLessThanOrEqual(window.items.count, 300)
        }
        XCTAssertEqual(window.items.last?.id, 1_000)
        for _ in 0..<22 {
            window.visibleTaskID = window.items.first?.id
            await window.loadPrevious(); XCTAssertLessThanOrEqual(window.items.count, 300)
        }
        XCTAssertEqual(window.items.first?.id, 1)
        XCTAssertEqual(viewport.columns.selected?.id, 999)
        XCTAssertFalse(window.items.contains { $0.id == 999 })
        XCTAssertEqual(Set(api.columnBoards), [999])
        XCTAssertTrue(api.columnPages.contains { $0.beforeID != nil })
        viewport.close()
    }

    func testTransientReadRetainsScalarButDenialClearsAllAndExplicitRetryReopensOwner() async {
        let api = EditorCatalogFixture(), viewport = TaskEditorCatalogViewport()
        _ = await viewport.load(api: api, workspaceID: 9, ownerIdentity: "owner", task: task())
        api.pageFailure = .requestFailed(503, "Unavailable")
        let failed = await viewport.loadBoards(query: "", selectedID: 999, force: true)
        XCTAssertFalse(failed)
        XCTAssertEqual(viewport.boards.selected?.id, 999)
        XCTAssertEqual(viewport.boards.window?.items.count, 50)
        api.pageFailure = nil
        let recovered = await viewport.loadBoards(query: "", selectedID: 999, force: true)
        XCTAssertTrue(recovered)
        XCTAssertNil(viewport.errorMessage)
        api.pageFailure = .requestFailed(403, "Denied")
        _ = await viewport.loadBoards(query: "", selectedID: 999, force: true)
        XCTAssertTrue(viewport.hasLostAuthority)
        XCTAssertNil(viewport.lists.window)
        api.pageFailure = nil
        let retried = await viewport.load(api: api, workspaceID: 9, ownerIdentity: "owner", task: task())
        XCTAssertTrue(retried)
        XCTAssertFalse(viewport.hasLostAuthority)
        XCTAssertEqual(viewport.boards.selected?.id, 999)
        viewport.close()
    }

    func testCanonicalSearchReplacesOnlyDiscoveryNotSelectedValue() async {
        let api = EditorCatalogFixture(), viewport = TaskEditorCatalogViewport()
        _ = await viewport.load(api: api, workspaceID: 9, ownerIdentity: "owner", task: task())
        _ = await viewport.loadBoards(query: "Beyond loaded window", selectedID: 999)
        XCTAssertEqual(viewport.boards.selected?.id, 999)
        XCTAssertEqual(viewport.boards.window?.items.first?.name, "Server result")
        XCTAssertEqual(api.searches.last, "Beyond loaded window")
        viewport.close()
    }

    private func wait(_ condition: () -> Bool) async -> Bool {
        for _ in 0..<2_000 { if condition() { return true }; await Task.yield() }
        XCTFail("Held request did not start"); return false
    }
}

@MainActor
private final class EditorCatalogFixture: TaskEditorCatalogAPIProviding {
    var boardPages: [BoardPageRequest] = [], searches: [String] = [], columnBoards: [Int] = []
    var holdBoardPoint = false, holdColumnSelection = false, holdBoardPage = false
    var holdAuthorityProof = false
    var heldBoardPageError: APIError?, heldColumnSelectionError: APIError?
    var listCount = 0
    var listPageReads = 0
    var columnSelectionVersion = "one", columnPageVersion = "one", columnSelections = 0
    var columnQueries: [String] = []
    var columnPages: [BoardPageRequest] = []
    var boardContinuation: CheckedContinuation<Void, Never>?, columnContinuation: CheckedContinuation<Void, Never>?
    var boardPageContinuation: CheckedContinuation<Void, Never>?
    var pointFailure: APIError?, authorityFailure: APIError?, pageFailure: APIError?

    func getEditorBoardPage(workspaceID: Int, query: String, page: BoardPageRequest) async throws -> CollectionPageResponse<Board> {
        boardPages.append(page); searches.append(query)
        if holdBoardPage {
            let error = heldBoardPageError
            holdBoardPage = false; await withCheckedContinuation { boardPageContinuation = $0 }
            if let error { throw error }
        }
        if page.pageSize == 1, holdAuthorityProof {
            let error = authorityFailure
            holdAuthorityProof = false; await withCheckedContinuation { boardPageContinuation = $0 }
            if let error { throw error }
        }
        if page.pageSize == 1, let authorityFailure { throw authorityFailure }
        if let pageFailure { throw pageFailure }
        let result = slice(page)
        return CollectionPageResponse(items: result.ids.map { id in
            var row = Self.board(id); if !query.isEmpty { row.name = "Server result" }; return row
        }, nextCursor: result.cursor, collectionVersion: "one:\(query)", totalCount: 1_000,
            isAnchoredWindow: page.anchorID != nil || page.beforeID != nil)
    }
    func getEditorBoard(workspaceID: Int, boardID: Int) async throws -> Board {
        if holdBoardPoint { holdBoardPoint = false; await withCheckedContinuation { boardContinuation = $0 } }
        if let pointFailure { throw pointFailure }; return Self.board(boardID)
    }
    func getEditorListPage(workspaceID: Int, query: String, page: BoardPageRequest) async throws -> CollectionPageResponse<TaskList> {
        listPageReads += 1
        let result = slice(page)
        return CollectionPageResponse(items: listCount == 0 ? [] : result.ids.map { Self.list($0) },
            nextCursor: listCount == 0 ? nil : result.cursor, collectionVersion: "one", totalCount: listCount,
            isAnchoredWindow: page.anchorID != nil || page.beforeID != nil)
    }
    func getEditorList(workspaceID: Int, listID: Int) async throws -> TaskList { Self.list(listID) }
    func getEditorColumnPage(workspaceID: Int, boardID: Int, query: String, page: BoardPageRequest) async throws -> CollectionPageResponse<KanbanColumn> {
        columnBoards.append(boardID); columnQueries.append(query); columnPages.append(page); let result = slice(page)
        return CollectionPageResponse(items: result.ids.map { Self.column($0, boardID: boardID) },
            nextCursor: result.cursor, collectionVersion: columnPageVersion, totalCount: 1_000,
            isAnchoredWindow: page.anchorID != nil || page.beforeID != nil)
    }
    func getEditorColumnSelection(workspaceID: Int, boardID: Int, name: String) async throws -> TaskEditorColumnSelection {
        columnSelections += 1
        let version = columnSelectionVersion
        if holdColumnSelection {
            let error = heldColumnSelectionError
            holdColumnSelection = false; await withCheckedContinuation { columnContinuation = $0 }
            if let error { throw error }
        }
        let row = Self.column(77, boardID: boardID)
        let item = ConfiguredColumnCollectionItem(id: 77, boardId: boardID, name: row.columnName, position: row.position, details: row)
        return TaskEditorColumnSelection(selected: name == "Column 77" ? item : nil,
            defaultCategory: "Canonical default", collectionVersion: version, firstConfiguredColumn: nil)
    }
    private func slice(_ page: BoardPageRequest) -> (ids: [Int], cursor: String?) {
        let start = page.beforeID.map { max(1, $0 - page.pageSize) }
            ?? page.cursor.flatMap(Int.init).map { $0 + 1 } ?? page.anchorID ?? 1
        let end = page.beforeID.map { $0 - 1 } ?? min(1_000, start + page.pageSize - 1)
        let ids = end >= start ? Array(start...end) : []
        return (ids, page.beforeID != nil ? (start > 1 ? String(start) : nil) : (end < 1_000 ? String(end) : nil))
    }
    static func board(_ id: Int) -> Board {
        Board(id: id, workspaceId: 9, workspaceName: nil, name: "Board \(id)", notes: "", description: nil,
            createdAt: nil, archivedAt: nil, tasks: nil)
    }
    static func column(_ id: Int, boardID: Int) -> KanbanColumn {
        KanbanColumn(id: id, boardId: boardID, columnName: "Column \(id)", position: id, maxTaskLimit: 0,
            width: nil, colorHex: nil, isArchive: false, isCompleted: false, isFuture: false)
    }

    static func list(_ id: Int) -> TaskList {
        TaskList(id: id, workspaceId: 9, name: "List \(id)", notes: "", colorHex: "#112233", iconKey: "list.bullet",
            sortOrder: id, createdAt: nil, updatedAt: nil, archivedAt: nil, items: nil)
    }
}
