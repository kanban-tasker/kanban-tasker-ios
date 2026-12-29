import XCTest
@testable import KanbanTasker

@MainActor
final class HostedListCompletionTests: XCTestCase {
    func testVisibleCompletionAndReopeningReconcileEveryDateBucket() async throws {
        for showCompleted in [false, true] {
            for (bucket, id) in [(HostedListBucket.pastDue, 1), (.today, 2), (.tomorrow, 3), (.upcoming, 4), (.undated, 5)] {
                let api = HostedListsFixture(), model = configured(api)
                defer { model.close() }
                await load(model, api: api, showCompleted: showCompleted)
                let old = try XCTUnwrap(model.windows[bucket])
                let item = try XCTUnwrap(old.items.first { $0.id == id })
                let neighbor = try XCTUnwrap(old.items.first { $0.id != id })
                model.setVisible(bucket, id: id, visible: true)
                model.setVisible(bucket, id: neighbor.id, visible: true)
                model.pinDraft(neighbor.id, active: true)
                let toggled = await model.toggle(item)
                XCTAssertTrue(toggled)
                XCTAssertFalse(old.items.contains { $0.id == id }, "Known completion must not remain an unchecked open row")
                XCTAssertTrue(old.pinnedTaskIDs.contains(neighbor.id))
                XCTAssertNil(model.openCount, "No guessed global counts between receipt and authoritative refresh")
                await load(model, api: api, showCompleted: showCompleted)
                XCTAssertNil(model.errorMessage)
                XCTAssertEqual(model.openCount, 833)
                XCTAssertEqual(model.completedCount, 167)
                XCTAssertFalse(model.windows[bucket]?.items.contains { $0.id == id } == true)
                XCTAssertTrue(model.windows[bucket]?.pinnedTaskIDs.contains(neighbor.id) == true)
                let saved = try XCTUnwrap(api.savedRows[id])
                if showCompleted {
                    XCTAssertTrue(model.windows[.completed]?.items.contains { $0.id == id && $0.isCompleted } == true)
                    model.setVisible(.completed, id: id, visible: true)
                }
                let reopened = await model.toggle(saved)
                XCTAssertTrue(reopened)
                await load(model, api: api, showCompleted: showCompleted)
                XCTAssertNil(model.errorMessage)
                XCTAssertEqual(model.openCount, 834)
                XCTAssertTrue(model.windows[bucket]?.items.contains { $0.id == id && !$0.isCompleted } == true)
                XCTAssertEqual(api.writes, 2)
            }
        }
    }

    func testManualAllKeepsAcknowledgedRowAndPinsWhileOpenOnlyRetiresIt() async throws {
        for showCompleted in [false, true] {
            let api = HostedListsFixture(), model = configured(api)
            defer { model.close() }
            await load(model, api: api, showCompleted: showCompleted, manual: true)
            let old = try XCTUnwrap(model.windows[.manual])
            let item = try XCTUnwrap(old.items.first)
            model.setVisible(.manual, id: item.id, visible: true)
            let accepted = await model.toggle(item)
            XCTAssertTrue(accepted)
            XCTAssertEqual(old.items.contains { $0.id == item.id }, showCompleted)
            if showCompleted {
                XCTAssertTrue(old.items.first { $0.id == item.id }?.isCompleted == true)
                XCTAssertEqual(old.visibleTaskID, item.id)
                XCTAssertTrue(old.pinnedTaskIDs.contains(item.id))
            }
            await load(model, api: api, showCompleted: showCompleted, manual: true)
            XCTAssertNil(model.errorMessage)
            XCTAssertEqual(model.shownCount, showCompleted ? 1000 : 833)
        }
    }

    func testSaveDueDateMovesOnlyAcknowledgedItemAndPreservesOtherDraft() async throws {
        let api = HostedListsFixture(), model = configured(api)
        defer { model.close() }
        await load(model, api: api, showCompleted: true)
        let old = try XCTUnwrap(model.windows[.undated])
        var item = try XCTUnwrap(old.items.first)
        model.setVisible(.undated, id: item.id, visible: true)
        model.pinDraft(11, active: true)
        item.dueAt = Calendar.current.startOfDay(for: api.date)
        let saved = await model.saveItem(item)
        XCTAssertNotNil(saved)
        XCTAssertFalse(old.items.contains { $0.id == item.id })
        XCTAssertTrue(old.pinnedTaskIDs.contains(11))
        await load(model, api: api, showCompleted: true)
        XCTAssertNil(model.errorMessage)
        XCTAssertTrue(model.windows[.today]?.items.contains { $0.id == item.id } == true)
    }

    func testFailedToggleDoesNotRetireRowAndKnownReceiptSurvivesFailedRefresh() async throws {
        let api = HostedListsFixture(), model = configured(api)
        defer { model.close() }
        await load(model, api: api, showCompleted: false)
        let old = try XCTUnwrap(model.windows[.undated]), item = try XCTUnwrap(old.items.first)
        model.setVisible(.undated, id: item.id, visible: true)
        api.writeError = APIError.requestFailed(400, "Rejected")
        let failed = await model.toggle(item)
        XCTAssertFalse(failed)
        XCTAssertTrue(old.items.contains { $0.id == item.id && !$0.isCompleted })
        XCTAssertTrue(old.pinnedTaskIDs.contains(item.id))
        api.writeError = nil
        let accepted = await model.toggle(item)
        XCTAssertTrue(accepted)
        api.pageOverride = { _, _ in throw APIError.requestFailed(503, "Unavailable") }
        await load(model, api: api, showCompleted: false)
        XCTAssertFalse(old.items.contains { $0.id == item.id })
        XCTAssertNil(model.openCount)
        XCTAssertNotNil(model.errorMessage)
        XCTAssertFalse(model.requiresWriteReconciliation, "A failed read must not turn a known receipt into an unknown write")
        api.pageOverride = nil
        await load(model, api: api, showCompleted: false)
        XCTAssertNil(model.errorMessage)
        XCTAssertEqual(model.openCount, 833)
    }

    func testHeldToggleCannotChangeNewerListSelection() async throws {
        let api = HostedListsFixture(), model = configured(api), gate = HostedListsGate()
        api.listCount = 2
        defer { gate.release(); model.close() }
        await load(model, api: api, showCompleted: true, manual: true)
        let item = try XCTUnwrap(model.windows[.manual]?.items.first)
        let newer = try XCTUnwrap(model.catalog.items.first { $0.id == 2 })
        api.writeGate = gate
        let held = Task { await model.toggle(item) }
        try await gate.waitUntilEntered()
        model.choose(newer)
        gate.release()
        let accepted = await held.value
        XCTAssertTrue(accepted)
        XCTAssertEqual(model.selected?.id, 2)
        XCTAssertTrue(model.windows.isEmpty)
        XCTAssertEqual(api.writes, 1)
    }

    func testUnrelatedMissingVisibleRowStillRejectsRefreshAfterKnownCompletion() async throws {
        let api = HostedListsFixture(), model = configured(api)
        defer { model.close() }
        await load(model, api: api, showCompleted: false)
        let old = try XCTUnwrap(model.windows[.undated]), item = try XCTUnwrap(old.items.first)
        model.setVisible(.undated, id: item.id, visible: true)
        model.setVisible(.undated, id: 11, visible: true)
        model.pinDraft(11, active: true)
        let accepted = await model.toggle(item)
        XCTAssertTrue(accepted)
        api.pageOverride = { query, page in
            guard query.bucket == .undated else { return nil }
            let rows = api.rows.filter { !$0.isCompleted && $0.dueAt == nil && $0.id != 11 }
            return HostedListItemPage(items: Array(rows.prefix(page.pageSize)), nextCursor: "50",
                collectionVersion: api.version, totalCount: rows.count,
                itemCounts: HostedListItemCounts(openCount: rows.count, completedCount: 0, dueTodayCount: nil),
                isAnchoredWindow: false)
        }
        await load(model, api: api, showCompleted: false)
        XCTAssertEqual(model.errorMessage, "List data changed near your selection. Refresh again.")
        XCTAssertTrue(model.windows[.undated] === old)
        XCTAssertTrue(old.pinnedTaskIDs.contains(11))
        XCTAssertNil(model.openCount)
    }

    func testDuplicateHeldToggleRemainsSingleFlight() async throws {
        let api = HostedListsFixture(), model = configured(api), gate = HostedListsGate()
        defer { gate.release(); model.close() }
        await load(model, api: api, showCompleted: false)
        let item = try XCTUnwrap(model.windows[.undated]?.items.first)
        api.writeGate = gate
        let held = Task { await model.toggle(item) }
        try await gate.waitUntilEntered()
        let duplicate = await model.toggle(item)
        XCTAssertFalse(duplicate)
        XCTAssertEqual(api.writes, 1)
        gate.release()
        let accepted = await held.value
        XCTAssertTrue(accepted)
        await load(model, api: api, showCompleted: false)
        XCTAssertNil(model.errorMessage)
        XCTAssertEqual(model.openCount, 833)
    }

    private func configured(_ api: HostedListsFixture) -> HostedListsViewport {
        let model = HostedListsViewport()
        model.configure(api: api, workspaceID: 9, context: "completion", ensureOwner: {}, acknowledge: {})
        return model
    }
    private func load(_ model: HostedListsViewport, api: HostedListsFixture, showCompleted: Bool, manual: Bool = false) async {
        if model.selected == nil { await model.loadCatalog(query: "", selectedID: 1) }
        await model.refreshItems(query: "", showCompleted: showCompleted, manual: manual, date: api.date)
    }
}
