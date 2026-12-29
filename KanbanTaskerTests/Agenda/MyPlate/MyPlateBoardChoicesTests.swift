import XCTest
@testable import KanbanTasker

@MainActor
final class MyPlateBoardChoicesTests: XCTestCase {
    private var query: MyPlatePageQuery {
        MyPlatePageQuery(scope: .all, workspaceID: nil, asOf: Date(), timeZoneID: "America/New_York",
            query: "task search", boardID: 3, priority: "High", includeArchived: true,
            grouping: .priority, collectionVersion: "one")
    }

    func testOpeningDuringRegroupingWaitsForVersionAndRetiresOldRows() async {
        let api = MyPlateChoicesFixture()
        let choices = MyPlateBoardChoices()
        var pending = query
        pending.collectionVersion = nil
        await choices.load(api: api, query: pending, accountIdentity: "owner", selectedID: 42, retainedSelection: nil)
        XCTAssertNil(choices.window)
        XCTAssertNil(choices.errorMessage)
        XCTAssertTrue(api.requests.isEmpty)
        await choices.load(api: api, query: query, accountIdentity: "owner", selectedID: 42, retainedSelection: nil)
        XCTAssertEqual(api.requests.count, 1)
        XCTAssertEqual(api.queries.first?.collectionVersion, "one")
        XCTAssertEqual(choices.selected?.id, 42)
        pending.collectionVersion = ""
        await choices.load(api: api, query: pending, accountIdentity: "owner", selectedID: 42, retainedSelection: nil)
        XCTAssertNil(choices.window)
        XCTAssertNil(choices.selected)
        XCTAssertNil(choices.errorMessage)
        XCTAssertEqual(api.requests.count, 1)
        XCTAssertThrowsError(try pending.parameters(requiresVersion: true, boardChoices: true))
    }

    func testChosenBoardIsIndependentFromThreeHundredRowDiscoveryWindow() async {
        let api = MyPlateChoicesFixture()
        let choices = MyPlateBoardChoices()
        await choices.load(api: api, query: query, accountIdentity: "owner", selectedID: 0, retainedSelection: nil)
        choices.choose(api.board(42))
        for _ in 0..<12 { await choices.window?.loadNext() }
        XCTAssertEqual(choices.selected?.id, 42)
        XCTAssertEqual(choices.selected?.displayLabel, " - Board ")
        XCTAssertFalse(choices.window?.items.contains { $0.id == 42 } ?? true)
        XCTAssertLessThanOrEqual(choices.window?.items.count ?? 0, 300)
        XCTAssertTrue(api.queries.allSatisfy { $0.query.isEmpty && $0.boardID == nil && $0.priority.isEmpty && !$0.includeArchived })
        await choices.window?.loadPrevious()
        XCTAssertTrue(api.requests.contains { $0.beforeID != nil })
        choices.close()
    }

    func testLatestChoiceWinsWhileOriginalSelectedLookupIsHeld() async {
        let api = MyPlateChoicesFixture(); api.holdAnchor = true
        let choices = MyPlateBoardChoices()
        let held = Task {
            await choices.load(api: api, query: self.query, accountIdentity: "owner", selectedID: 450, retainedSelection: nil)
        }
        guard await wait({ api.continuation != nil }) else { held.cancel(); choices.close(); return }
        choices.choose(api.board(42))
        api.continuation?.resume(); await held.value
        XCTAssertEqual(choices.selected?.id, 42)
        XCTAssertEqual(choices.window?.items.count, 50)
        choices.close()
    }

    func testOwnerReplacementCannotPublishOldChoiceOrWindow() async {
        let api = MyPlateChoicesFixture(); api.holdAnchor = true
        let choices = MyPlateBoardChoices()
        let held = Task {
            await choices.load(api: api, query: self.query, accountIdentity: "old", selectedID: 450, retainedSelection: nil)
        }
        guard await wait({ api.continuation != nil }) else { held.cancel(); choices.close(); return }
        await choices.load(api: api, query: query, accountIdentity: "new", selectedID: 43, retainedSelection: nil)
        api.continuation?.resume(); await held.value
        XCTAssertEqual(choices.selected?.id, 43)
        XCTAssertEqual(choices.window?.items.first?.id, 1)
        choices.close()
    }

    func testDeniedDiscoveryClearsWindowAndRetainedSelection() async {
        let api = MyPlateChoicesFixture()
        let choices = MyPlateBoardChoices()
        await choices.load(api: api, query: query, accountIdentity: "owner", selectedID: 42, retainedSelection: api.board(42))
        api.failure = APIError.requestFailed(403, "Unavailable")
        _ = await choices.window?.refresh()
        choices.synchronizeFailures()
        XCTAssertTrue(choices.window?.items.isEmpty == true)
        XCTAssertTrue(choices.window?.authorityDenied == true)
        XCTAssertNil(choices.selected)
        choices.close()
        XCTAssertNil(choices.selected)
    }

    func testHeldMissingSelectedAnchorWithRevokedOrUnconfirmedAuthorityClearsNewerChoice() async {
        for status in [403, 404, 429, 503] {
            let api = MyPlateChoicesFixture(); api.holdAnchor = true
            api.anchorFailure = APIError.requestFailed(404, "Missing", rawBody: #"{"code":"paging_resource_not_found"}"#)
            api.summaryFailure = APIError.requestFailed(status, "Unavailable")
            let choices = MyPlateBoardChoices()
            var selection = query; selection.scope = .current; selection.workspaceID = 7
            let held = Task {
                await choices.load(api: api, query: selection, accountIdentity: "owner", selectedID: 450, retainedSelection: nil)
            }
            guard await wait({ api.continuation != nil }) else { held.cancel(); choices.close(); return }
            choices.choose(api.board(42))
            api.continuation?.resume(); await held.value
            XCTAssertNil(choices.selected, "Newer selection is not authority: \(status)")
            XCTAssertTrue(choices.window?.items.isEmpty == true)
            XCTAssertNotNil(choices.errorMessage)
            XCTAssertEqual(api.summaryReads, 1)
            choices.close()
        }
    }

    func testHeldProvenMissingOldChoiceDoesNotReplaceNewerSelectionOrDiscovery() async {
        let api = MyPlateChoicesFixture(); api.holdAnchor = true
        api.anchorFailure = APIError.requestFailed(404, "Missing", rawBody: #"{"code":"paging_resource_not_found"}"#)
        let choices = MyPlateBoardChoices()
        let held = Task {
            await choices.load(api: api, query: self.query, accountIdentity: "owner", selectedID: 450, retainedSelection: nil)
        }
        guard await wait({ api.continuation != nil }) else { held.cancel(); choices.close(); return }
        choices.choose(api.board(42))
        api.continuation?.resume(); await held.value
        XCTAssertEqual(choices.selected?.id, 42)
        XCTAssertEqual(choices.window?.items.count, 50)
        XCTAssertNil(choices.errorMessage)
        XCTAssertEqual(api.summaryReads, 1)
        choices.close()
    }

    private func wait(_ condition: () -> Bool) async -> Bool {
        let deadline = ContinuousClock.now + .seconds(3)
        while !condition(), ContinuousClock.now < deadline { await Task.yield() }
        guard condition() else { XCTFail("Held board-choice read did not arrive"); return false }
        return true
    }
}

@MainActor
private final class MyPlateChoicesFixture: MyPlatePagingAPIProviding {
    var requests: [BoardPageRequest] = []
    var queries: [MyPlatePageQuery] = []
    var holdAnchor = false
    var continuation: CheckedContinuation<Void, Never>?
    var failure: Error?
    var anchorFailure: Error?
    var summaryFailure: Error?
    var summaryReads = 0
    func board(_ id: Int) -> MyPlateBoardChoice {
        MyPlateBoardChoice(id: id, workspaceId: 7, workspaceName: "", name: "Board ", displayLabel: " - Board ")
    }
    func getMyPlateBoardChoicePage(_ query: MyPlatePageQuery, page: BoardPageRequest) async throws -> CollectionPageResponse<MyPlateBoardChoice> {
        requests.append(page); queries.append(query)
        if holdAnchor && page.anchorID != nil { holdAnchor = false; await withCheckedContinuation { continuation = $0 } }
        if let failure { throw failure }
        if page.anchorID != nil, let anchorFailure { throw anchorFailure }
        let before = page.beforeID.map { $0 - 1 }
        let start = before.map { max(0, $0 - page.pageSize) } ?? page.cursor.flatMap(Int.init) ?? page.anchorID.map { $0 - 1 } ?? 0
        let end = before ?? min(500, start + page.pageSize)
        let next = before != nil ? (start > 0 ? String(start) : nil) : (end < 500 ? String(end) : nil)
        return CollectionPageResponse(items: (start..<end).map { board($0 + 1) }, nextCursor: next,
            collectionVersion: "one", totalCount: page.cursor == nil ? 500 : nil,
            isAnchoredWindow: page.anchorID != nil || page.beforeID != nil)
    }
    func getMyPlateSummary(_ query: MyPlatePageQuery) async throws -> MyPlateSummary {
        summaryReads += 1
        if let summaryFailure { throw summaryFailure }
        return MyPlateSummary(totalCount: 0, matchingCount: 0, openCount: 0, overdueCount: 0, highCount: 0,
            collectionVersion: "one", personalCounts: MyPlateMembershipCounts(membershipCount: 0,
                representedTaskCount: 0, unrepresentedTaskCount: 0))
    }
}
