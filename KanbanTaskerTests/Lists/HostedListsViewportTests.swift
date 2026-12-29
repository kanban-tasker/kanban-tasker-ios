import XCTest
@testable import KanbanTasker

@MainActor
final class HostedListsViewportTests: XCTestCase {
    func testAcceptedListResultsBelongOnlyToCurrentFilters() async {
        let api = HostedListsFixture(), model = configured(api)
        await model.loadCatalog(query: "", selectedID: 1)
        XCTAssertFalse(model.matchesItems(query: "", showCompleted: true, manual: true))
        await model.refreshItems(query: "", showCompleted: true, manual: true, date: api.date)
        XCTAssertTrue(model.matchesItems(query: "", showCompleted: true, manual: true))
        XCTAssertFalse(model.matchesItems(query: "new", showCompleted: true, manual: true))
        XCTAssertFalse(model.matchesItems(query: "", showCompleted: false, manual: true))
        XCTAssertFalse(model.matchesItems(query: "", showCompleted: true, manual: false))
        model.close()
        XCTAssertFalse(model.matchesItems(query: "", showCompleted: true, manual: true))
    }

    func testAcknowledgedToggleRetainsMatchingRowsWhenRefillFailsButNotForOtherFilters() async throws {
        let api = HostedListsFixture(), model = configured(api)
        await model.loadCatalog(query: "", selectedID: 1)
        await model.refreshItems(query: "", showCompleted: true, manual: true, date: api.date)
        let item = try XCTUnwrap(model.windows[.manual]?.items.first)
        let toggled = await model.toggle(item)
        XCTAssertTrue(toggled)
        XCTAssertNil(model.shownCount)
        XCTAssertTrue(model.matchesItems(query: "", showCompleted: true, manual: true))
        api.headerError = .requestFailed(503, "fixture")
        await model.refreshItems(query: "", showCompleted: true, manual: true, date: api.date)
        XCTAssertNotNil(model.errorMessage)
        XCTAssertTrue(model.matchesItems(query: "", showCompleted: true, manual: true))
        XCTAssertEqual(model.windows[.manual]?.items.first?.isCompleted, !item.isCompleted)
        XCTAssertFalse(model.matchesItems(query: "other", showCompleted: true, manual: true))
        XCTAssertFalse(model.matchesItems(query: "", showCompleted: false, manual: true))
        XCTAssertNil(model.shownCount)
    }

    func testMetadataRevisionRefillsShortPagesWithoutReusingStaleTailOrLosingDraftPins() async throws {
        try await assertShortPageRecolor(metadataRevision: 1)
    }

    func testOrdinaryRefreshRefillsColorsChangedByAnotherClientWithoutLocalRevisionChange() async throws {
        try await assertShortPageRecolor(metadataRevision: 0)
    }

    private func assertShortPageRecolor(metadataRevision: UInt) async throws {
        let api = HostedListsFixture(), model = configured(api)
        setInlineColor("#112233", in: api)

        await model.loadCatalog(query: "", selectedID: 1)
        await model.refreshItems(query: "", showCompleted: true, manual: true, date: api.date)
        for _ in 0..<5 { await model.advance(.manual, forward: true) }

        let previous = try XCTUnwrap(model.windows[.manual])
        let ids = previous.items.map(\.id)
        let bookmark = try XCTUnwrap(ids.last)
        XCTAssertEqual(ids.count, 300)
        model.setVisible(.manual, id: bookmark, visible: true)
        model.pinDraft(bookmark, active: true)

        api.pageLength = 20
        setInlineColor("#abcdef", in: api)
        for _ in 0..<2 {
            let reads = api.requests.count
            await model.refreshItems(query: "", showCompleted: true, manual: true,
                                     date: api.date, metadataRevision: metadataRevision)

            XCTAssertEqual(api.requests.count - reads, 7, "Six refill reads plus the Today count")
            XCTAssertTrue(model.windows[.manual] === previous)
            XCTAssertEqual(model.errorMessage, PagedRefillPolicy.continuationMessage)
        }

        let reads = api.requests.count
        await model.refreshItems(query: "", showCompleted: true, manual: true,
                                 date: api.date, metadataRevision: metadataRevision)

        let refreshed = try XCTUnwrap(model.windows[.manual])
        XCTAssertLessThanOrEqual(api.requests.count - reads, 7)
        XCTAssertFalse(refreshed === previous)
        XCTAssertEqual(refreshed.items.map(\.id), ids)
        XCTAssertEqual(refreshed.restorationID, bookmark)
        XCTAssertTrue(refreshed.pinnedTaskIDs.contains(bookmark))
        XCTAssertTrue(refreshed.items.allSatisfy { $0.tagDisplay?.first?.colorHex == "#abcdef" })
        XCTAssertEqual(refreshed.collectionVersion, "v1", "A recolor need not change collection membership")
        XCTAssertEqual(model.shownCount, 1000)
        XCTAssertNil(model.errorMessage)
        model.close()
    }

    func testMetadataRevisionMayPublishFreshShortWindowWithoutOldUnpinnedTail() async throws {
        let api = HostedListsFixture(), model = configured(api)
        setInlineColor("#112233", in: api)

        await model.loadCatalog(query: "", selectedID: 1)
        await model.refreshItems(query: "", showCompleted: true, manual: true, date: api.date)
        for _ in 0..<5 { await model.advance(.manual, forward: true) }
        XCTAssertEqual(model.windows[.manual]?.items.count, 300)

        api.pageLength = 20
        setInlineColor("#abcdef", in: api)
        let reads = api.requests.count
        await model.refreshItems(query: "", showCompleted: true, manual: true,
                                 date: api.date, metadataRevision: 1)

        let refreshed = try XCTUnwrap(model.windows[.manual])
        XCTAssertEqual(api.requests.count - reads, 7)
        XCTAssertEqual(refreshed.items.count, 120)
        XCTAssertTrue(refreshed.items.allSatisfy { $0.tagDisplay?.first?.colorHex == "#abcdef" })
        XCTAssertTrue(refreshed.hasMore)
        XCTAssertNil(model.errorMessage)

        await model.advance(.manual, forward: true)
        XCTAssertEqual(refreshed.items.count, 140)
        XCTAssertTrue(refreshed.items.allSatisfy { $0.tagDisplay?.first?.colorHex == "#abcdef" })
        model.close()
    }

    private func setInlineColor(_ color: String, in api: HostedListsFixture) {
        for var item in api.rows {
            item.tags = "Exact"
            item.tagDisplay = [TagDisplay(workspaceId: 9, rawName: "Exact", tagId: 3,
                                          name: "Exact", colorHex: color)]
            api.savedRows[item.id] = item
        }
    }

    func testCancelledMetadataReadDoesNotEraseReplacementShortPageRefill() async throws {
        let api = HostedListsFixture(), model = configured(api), gate = HostedListsGate()
        defer { gate.release(); model.close() }
        setInlineColor("#112233", in: api)
        await model.loadCatalog(query: "", selectedID: 1)
        await model.refreshItems(query: "", showCompleted: true, manual: true, date: api.date)
        for _ in 0..<5 { await model.advance(.manual, forward: true) }

        let previous = try XCTUnwrap(model.windows[.manual])
        let bookmark = try XCTUnwrap(previous.items.last?.id)
        model.setVisible(.manual, id: bookmark, visible: true)
        model.pinDraft(bookmark, active: true)
        api.headerGate = gate
        let obsolete = Task {
            await model.refreshItems(query: "", showCompleted: true, manual: true, date: api.date)
        }
        try await gate.waitUntilEntered()

        obsolete.cancel()
        api.headerGate = nil
        api.pageLength = 20
        setInlineColor("#abcdef", in: api)
        await model.refreshItems(query: "", showCompleted: true, manual: true,
                                 date: api.date, metadataRevision: 1)
        XCTAssertEqual(model.errorMessage, PagedRefillPolicy.continuationMessage)
        gate.release()
        await obsolete.value

        for _ in 0..<2 {
            let reads = api.requests.count
            await model.refreshItems(query: "", showCompleted: true, manual: true,
                                     date: api.date, metadataRevision: 1)
            XCTAssertLessThanOrEqual(api.requests.count - reads, 7)
        }

        let refreshed = try XCTUnwrap(model.windows[.manual])
        XCTAssertFalse(refreshed === previous)
        XCTAssertEqual(refreshed.items.count, 300)
        XCTAssertEqual(refreshed.restorationID, bookmark)
        XCTAssertTrue(refreshed.pinnedTaskIDs.contains(bookmark))
        XCTAssertTrue(refreshed.items.allSatisfy { $0.tagDisplay?.first?.colorHex == "#abcdef" })
        XCTAssertNil(model.errorMessage)
    }

    func testMetadataRevisionSupersedesHeldSameQueryRefresh() async throws {
        let api = HostedListsFixture(), model = configured(api), gate = HostedListsGate()
        await model.loadCatalog(query: "", selectedID: 1)
        await model.refreshItems(query: "", showCompleted: true, manual: true, date: api.date)
        let original = try XCTUnwrap(model.windows[.manual]?.items.first)
        model.setVisible(.manual, id: original.id, visible: true)
        model.pinDraft(original.id, active: true)

        api.headerGate = gate
        let old = Task { await model.refreshItems(query: "", showCompleted: true, manual: true, date: api.date) }
        defer { gate.release() }
        try await gate.waitUntilEntered()
        old.cancel()
        api.headerGate = nil
        var updated = original
        updated.tags = "Exact"
        updated.tagDisplay = [TagDisplay(workspaceId: 9, rawName: "Exact", tagId: 3, name: "Exact", colorHex: "#abcdef")]
        api.savedRows[original.id] = updated
        await model.refreshItems(query: "", showCompleted: true, manual: true, date: api.date, metadataRevision: 1)
        let replacement = try XCTUnwrap(model.windows[.manual])
        XCTAssertEqual(replacement.items.first?.tagDisplay?.first?.colorHex, "#abcdef")
        XCTAssertEqual(replacement.restorationID, original.id)

        gate.release()
        await old.value
        XCTAssertTrue(model.windows[.manual] === replacement)
        XCTAssertFalse(model.isLoading)
        XCTAssertNil(model.errorMessage)
        model.close()
    }

    func testSameListReselectionChangesReloadIntentAndRefillsRows() async throws {
        let api = HostedListsFixture(), model = configured(api)
        await model.loadCatalog(query: "", selectedID: 1)
        await model.refreshItems(query: "", showCompleted: true, manual: true, date: api.date)
        let selected = try XCTUnwrap(model.selected), oldIntent = model.selectionIdentity
        let count = model.shownCount
        model.choose(selected)
        XCTAssertEqual(model.selected?.id, selected.id)
        XCTAssertNotEqual(model.selectionIdentity, oldIntent, "SwiftUI reload must observe an intent change even when the list ID is unchanged")
        XCTAssertTrue(model.windows.isEmpty)
        await model.refreshItems(query: "", showCompleted: true, manual: true, date: api.date)
        XCTAssertEqual(model.shownCount, count)
        XCTAssertFalse(model.windows[.manual]?.items.isEmpty ?? true)
        XCTAssertNil(model.errorMessage)
        model.close()
    }

    func testSameListReselectionDoesNotLetHeldRefreshSuppressReplacement() async throws {
        let api = HostedListsFixture(), model = configured(api), gate = HostedListsGate()
        await model.loadCatalog(query: "", selectedID: 1)
        let selected = try XCTUnwrap(model.selected)
        api.headerGate = gate
        let old = Task { await model.refreshItems(query: "", showCompleted: true, manual: true, date: api.date) }
        defer { gate.release() }
        try await gate.waitUntilEntered()
        XCTAssertTrue(model.isLoading)
        model.choose(selected)
        XCTAssertFalse(model.isLoading)
        let intent = model.selectionIdentity
        api.headerGate = nil
        await model.refreshItems(query: "", showCompleted: true, manual: true, date: api.date)
        let replacement = try XCTUnwrap(model.windows[.manual])
        XCTAssertEqual(model.shownCount, 1000)
        gate.release()
        await old.value
        XCTAssertEqual(model.selectionIdentity, intent)
        XCTAssertTrue(model.windows[.manual] === replacement)
        XCTAssertEqual(model.shownCount, 1000)
        XCTAssertFalse(model.isLoading)
        XCTAssertNil(model.errorMessage)
        model.close()
    }

    func testSparseBucketRefillResumesAndKeepsPinnedListDraftAndCounts() async {
        let api = HostedListsFixture(), model = configured(api)
        await model.loadCatalog(query: "", selectedID: 1)
        await model.refreshItems(query: "", showCompleted: true, manual: true, date: api.date)
        for _ in 0..<5 { await model.advance(.manual, forward: true) }
        let old = model.windows[.manual]!, ids = old.items.map(\.id)
        model.setVisible(.manual, id: ids.last!, visible: true); model.pinDraft(ids.last!, active: true)
        let total = model.shownCount
        api.version = "v2"; api.pageLength = 20
        for _ in 0..<2 {
            let reads = api.requests.count
            await model.refreshItems(query: "", showCompleted: true, manual: true, date: api.date)
            XCTAssertEqual(api.requests.count - reads, 7, "Six refill reads plus one independent Today count")
            XCTAssertTrue(model.windows[.manual] === old); XCTAssertEqual(old.items.map(\.id), ids)
            XCTAssertEqual(model.shownCount, total); XCTAssertEqual(model.errorMessage, PagedRefillPolicy.continuationMessage)
        }
        await model.refreshItems(query: "", showCompleted: true, manual: true, date: api.date)
        XCTAssertEqual(model.windows[.manual]?.items.map(\.id), ids)
        XCTAssertEqual(model.windows[.manual]?.restorationID, ids.last); XCTAssertNil(model.errorMessage)
        model.close()
    }
    func testThousandManualItemsTraverseBothWaysWithoutRetainingCompletePermutation() async {
        let api = HostedListsFixture(), model = configured(api)
        await model.loadCatalog(query: "", selectedID: 1)
        await model.refreshItems(query: "", showCompleted: true, manual: true, date: api.date)
        var seen = Set(model.windows[.manual]?.items.map(\.id) ?? [])
        for _ in 0..<24 where model.windows[.manual]?.hasMore == true {
            await model.advance(.manual, forward: true)
            seen.formUnion(model.windows[.manual]?.items.map(\.id) ?? [])
            XCTAssertLessThanOrEqual(model.windows[.manual]?.items.count ?? 0, 300)
        }
        XCTAssertEqual(seen.count, 1000)
        for _ in 0..<24 where model.windows[.manual]?.hasEarlier == true { await model.advance(.manual, forward: false) }
        XCTAssertEqual(model.windows[.manual]?.items.first?.id, 1)
        XCTAssertEqual(model.windows[.manual]?.totalCount, 1000)
        XCTAssertTrue(api.requests.contains { $0.beforeID != nil })
        XCTAssertTrue(api.requests.allSatisfy { $0.pageSize <= 50 })
    }

    func testSixBucketsAreDisjointManualOrderedAndMetricsRemainUnfiltered() async {
        let api = HostedListsFixture(), model = configured(api)
        await model.loadCatalog(query: "", selectedID: 1)
        await model.refreshItems(query: "Item", showCompleted: true, manual: false, date: api.date)
        XCTAssertEqual(model.windows.count, 6)
        XCTAssertEqual(model.shownCount, 1000)
        XCTAssertEqual(model.openCount, api.rows.filter { !$0.isCompleted }.count)
        XCTAssertEqual(model.completedCount, api.rows.filter(\.isCompleted).count)
        let summaryCounts = [model.openCount, model.completedCount, model.todayCount]
        await model.refreshItems(query: "does-not-match", showCompleted: false, manual: false, date: api.date)
        XCTAssertEqual(model.shownCount, 0)
        XCTAssertEqual([model.openCount, model.completedCount, model.todayCount], summaryCounts)
        XCTAssertTrue(model.windows.values.allSatisfy { $0.items.count <= 300 })
    }

    func testDSTCalendarBoundsAreRealLocalDaysAndDuePresenceDoesNotUseNullFallback() throws {
        var calendar = Calendar(identifier: .gregorian); calendar.timeZone = try XCTUnwrap(TimeZone(identifier: "America/New_York"))
        let spring = HostedListQuery(workspaceID: 9, listID: 1, bucket: .today,
            date: ISO8601DateFormatter().date(from: "2026-03-08T16:00:00Z")!, calendar: calendar)
        XCTAssertEqual(spring.tomorrow.timeIntervalSince(spring.today), 23 * 3600)
        let fall = HostedListQuery(workspaceID: 9, listID: 1, bucket: .today,
            date: ISO8601DateFormatter().date(from: "2026-11-01T16:00:00Z")!, calendar: calendar)
        XCTAssertEqual(fall.tomorrow.timeIntervalSince(fall.today), 25 * 3600)
        let query = Dictionary(uniqueKeysWithValues: spring.parameters().compactMap { parameter in
            parameter.value.map { (parameter.name, $0) }
        })
        XCTAssertEqual(query["duePresence"], "Dated"); XCTAssertEqual(query["completion"], "Open")
        XCTAssertNotNil(query["exclusiveBefore"]); XCTAssertNil(query["to"])
    }

    func testOffWindowSelectedListIsIndependentScalarAndCatalogIsBounded() async {
        let api = HostedListsFixture(); api.listCount = 1000
        let model = configured(api)
        await model.loadCatalog(query: "", selectedID: 999)
        XCTAssertEqual(model.selected?.id, 999)
        XCTAssertEqual(model.catalog.items.count, 50)
        XCTAssertFalse(model.catalog.items.contains { $0.id == 999 })
        XCTAssertEqual(model.catalog.totalCount, 1000)
    }

    func testStartupRestoresExactOffWindowScalarWithOnlyTwoBoundedReads() async {
        let api = HostedListsFixture()
        api.listCount = 1000
        let model = configured(api)
        let restored = await model.loadCatalog(query: "", selectedID: 999)
        XCTAssertEqual(restored, 999)
        XCTAssertEqual(model.selected?.id, 999)
        XCTAssertEqual(api.catalogRequests.count, 2)
        XCTAssertEqual(api.catalogRequests.map(\.pageSize), [50, 1])
        XCTAssertEqual(api.catalogRequests.last?.anchorID, 999)
        XCTAssertEqual(model.catalog.items.count, 50)
        XCTAssertFalse(model.catalog.items.contains { $0.id == 999 })
    }

    func testPersistedStartupFallbackDoesNotFenceLaterCatalogScrolling() async {
        let api = HostedListsFixture()
        api.listCount = 1000
        let model = configured(api)
        var selectedID = 2000
        let restored = await model.loadCatalog(query: "", selectedID: selectedID,
                                              isCurrent: { selectedID == 2000 })
        XCTAssertEqual(restored, 1)
        selectedID = restored ?? selectedID
        await model.advanceCatalog(forward: true)
        XCTAssertEqual(selectedID, 1)
        XCTAssertEqual(model.selected?.id, 1)
        XCTAssertEqual(model.catalog.items.last?.id, 100)
        XCTAssertEqual(model.catalog.totalCount, 1000)
        XCTAssertNil(model.catalog.errorMessage)
        XCTAssertFalse(model.hasLostAuthority)
    }

    func testStartupMissingOrArchivedSelectionUsesProvenFirstActiveList() async {
        for selectedID in [1, 2000] {
            let api = HostedListsFixture()
            api.listCount = 1000
            api.archivedListIDs = [1]
            let model = configured(api)
            let restored = await model.loadCatalog(query: "", selectedID: selectedID)
            XCTAssertEqual(restored, 2)
            XCTAssertEqual(model.selected?.id, 2)
            XCTAssertEqual(model.catalog.totalCount, 999)
            XCTAssertEqual(api.catalogRequests.map(\.pageSize), [50, 1, 1])
            XCTAssertEqual(api.catalogRequests[1].anchorID, selectedID)
            XCTAssertNil(api.catalogRequests.last?.anchorID)
            XCTAssertFalse(model.hasLostAuthority)
        }
    }

    func testStartupReturnsZeroOnlyForProvenEmptyActiveCatalog() async {
        let api = HostedListsFixture()
        api.listCount = 0
        let model = configured(api)
        let restored = await model.loadCatalog(query: "", selectedID: 777)
        XCTAssertEqual(restored, 0)
        XCTAssertNil(model.selected)
        XCTAssertEqual(model.catalog.totalCount, 0)
        XCTAssertEqual(api.catalogRequests.map(\.pageSize), [50, 1, 1])
        XCTAssertFalse(model.hasLostAuthority)
    }

    func testStartupUnconfirmedMissingProofDoesNotGrantFallbackOrEmptySelection() async {
        for code in [403, 404, 429, 503] {
            let api = HostedListsFixture()
            api.listCount = 1000
            api.catalogProofError = APIError.requestFailed(code, "fixture")
            let model = configured(api)
            let restored = await model.loadCatalog(query: "", selectedID: 2000)
            XCTAssertNil(restored)
            XCTAssertNil(model.selected)
            XCTAssertTrue(model.hasLostAuthority)
            XCTAssertTrue(model.catalog.items.isEmpty)
        }
    }

    func testStartupTransientSelectedHeaderFailureRetainsCatalogAndDoesNotResetSavedID() async {
        let api = HostedListsFixture()
        api.listCount = 1000
        api.headerError = APIError.requestFailed(503, "fixture")
        let model = configured(api)
        let restored = await model.loadCatalog(query: "", selectedID: 999)
        XCTAssertNil(restored)
        XCTAssertNil(model.selected)
        XCTAssertEqual(model.catalog.totalCount, 1000)
        XCTAssertEqual(model.catalog.items.count, 50)
        XCTAssertFalse(model.hasLostAuthority)
        XCTAssertEqual(api.catalogRequests.count, 2)
    }

    func testHeldStartupPointAndProofDenialsCannotRetireAcceptedEmptySearchWindow() async throws {
        for heldProof in [false, true] {
            let api = HostedListsFixture()
            api.listCount = 1000
            let model = configured(api)
            let gate = HostedListsGate()
            if heldProof {
                api.catalogProofGate = gate
                api.catalogProofError = APIError.requestFailed(503, "fixture")
            } else {
                api.headerGate = gate
                api.headerError = APIError.requestFailed(403, "fixture")
            }
            let old = Task { await model.loadCatalog(query: "", selectedID: heldProof ? 2000 : 999) }
            try await gate.waitUntilEntered()
            api.headerGate = nil
            api.headerError = nil
            api.catalogProofGate = nil
            api.catalogProofError = nil
            let fresh = await model.loadCatalog(query: "does-not-match", selectedID: nil)
            let acceptedWindow = model.catalog.window
            gate.release()
            let obsolete = await old.value
            XCTAssertNil(fresh, "A filtered empty slice cannot prove the workspace has no active lists")
            XCTAssertNil(obsolete)
            XCTAssertTrue(model.catalog.window === acceptedWindow)
            XCTAssertEqual(model.catalog.query, "does-not-match")
            XCTAssertEqual(model.catalog.totalCount, 0)
            XCTAssertNil(model.selected)
            XCTAssertFalse(model.hasLostAuthority)
        }
    }

    func testHeldStartupMissingHeaderCannotOverwriteNewExplicitSelection() async throws {
        let api = HostedListsFixture()
        api.listCount = 1000
        let model = configured(api)
        let gate = HostedListsGate()
        api.headerGate = gate
        let old = Task { await model.loadCatalog(query: "", selectedID: 2000) }
        try await gate.waitUntilEntered()
        model.choose(try XCTUnwrap(model.catalog.items.first { $0.id == 2 }))
        gate.release()
        let restored = await old.value
        XCTAssertNil(restored)
        XCTAssertEqual(model.selected?.id, 2)
        XCTAssertFalse(model.hasLostAuthority)
        XCTAssertEqual(api.catalogRequests.count, 2)
    }

    func testHeldStartupHeaderCannotPublishOrPersistAfterExternalSelectedIDChanges() async throws {
        let api = HostedListsFixture()
        api.listCount = 1000
        let model = configured(api)
        let gate = HostedListsGate()
        api.headerGate = gate
        var selectedID = 999
        let old = Task {
            await model.loadCatalog(query: "", selectedID: 999, isCurrent: { selectedID == 999 })
        }
        try await gate.waitUntilEntered()
        selectedID = 777
        gate.release()
        let obsolete = await old.value
        XCTAssertNil(obsolete)
        XCTAssertNil(model.selected)
        XCTAssertEqual(selectedID, 777)
        XCTAssertFalse(model.hasLostAuthority)
        XCTAssertEqual(model.catalog.totalCount, 1000)
    }

    func testHeldStartupFailedProofCannotRetireReplacementOwner() async throws {
        let api = HostedListsFixture()
        api.listCount = 1000
        let model = configured(api)
        let gate = HostedListsGate()
        api.catalogProofGate = gate
        api.catalogProofError = APIError.requestFailed(503, "fixture")
        let old = Task { await model.loadCatalog(query: "", selectedID: 2000) }
        try await gate.waitUntilEntered()
        model.configure(api: api, workspaceID: 9, context: "replacement", ensureOwner: {}, acknowledge: {})
        api.catalogProofGate = nil
        api.catalogProofError = nil
        let fresh = await model.loadCatalog(query: "", selectedID: 2)
        gate.release()
        let obsolete = await old.value
        XCTAssertEqual(fresh, 2)
        XCTAssertNil(obsolete)
        XCTAssertEqual(model.selected?.id, 2)
        XCTAssertEqual(model.catalog.totalCount, 1000)
        XCTAssertFalse(model.hasLostAuthority)
    }

    func testHeldStartupHeaderDenialCannotRetireReplacementQueryWindow() async throws {
        let api = HostedListsFixture()
        api.listCount = 1000
        let model = configured(api)
        let gate = HostedListsGate()
        api.headerGate = gate
        api.headerError = APIError.requestFailed(403, "fixture")
        let old = Task { await model.loadCatalog(query: "", selectedID: 999) }
        try await gate.waitUntilEntered()
        api.headerGate = nil
        api.headerError = nil
        let fresh = await model.loadCatalog(query: "List", selectedID: 2)
        gate.release()
        let obsolete = await old.value
        XCTAssertEqual(fresh, 2)
        XCTAssertNil(obsolete)
        XCTAssertEqual(model.selected?.id, 2)
        XCTAssertEqual(model.catalog.query, "List")
        XCTAssertEqual(model.catalog.totalCount, 1000)
        XCTAssertFalse(model.hasLostAuthority)
    }

    func testHeldOldQueryDenialCannotRetireAcceptedNewQueryOrCounts() async throws {
        let api = HostedListsFixture(), model = configured(api), gate = HostedListsGate()
        await model.loadCatalog(query: "", selectedID: 1)
        api.pageOverride = { query, _ in
            if query.query == "old" { await gate.hold(); throw APIError.requestFailed(403, "fixture") }
            return nil
        }
        let old = Task { await model.refreshItems(query: "old", showCompleted: true, manual: true, date: api.date) }
        try await gate.waitUntilEntered()
        await model.refreshItems(query: "Item", showCompleted: true, manual: true, date: api.date)
        gate.release(); await old.value
        XCTAssertFalse(model.hasLostAuthority); XCTAssertEqual(model.shownCount, 1000)
        XCTAssertEqual(model.windows[.manual]?.items.first?.id, 1)
    }

    func testHeldOldContinuationDenialCannotRetireAcceptedSameQueryRefresh() async throws {
        let api = HostedListsFixture(), model = configured(api), gate = HostedListsGate()
        await model.loadCatalog(query: "", selectedID: 1)
        await model.refreshItems(query: "", showCompleted: true, manual: true, date: api.date)
        api.pageOverride = { _, page in
            if page.cursor != nil { await gate.hold(); throw APIError.requestFailed(403, "fixture") }; return nil
        }
        let old = Task { await model.advance(.manual, forward: true) }
        try await gate.waitUntilEntered()
        await model.refreshItems(query: "", showCompleted: true, manual: true, date: api.date)
        gate.release(); await old.value
        XCTAssertFalse(model.hasLostAuthority); XCTAssertEqual(model.shownCount, 1000)
    }

    func testHeldPagePreservesLatestVisibleAndIndependentDraftPins() async throws {
        let api = HostedListsFixture(), model = configured(api), gate = HostedListsGate()
        await model.loadCatalog(query: "", selectedID: 1)
        await model.refreshItems(query: "", showCompleted: true, manual: true, date: api.date)
        for _ in 0..<5 { await model.advance(.manual, forward: true) }
        api.pageOverride = { _, page in if page.cursor != nil { await gate.hold() }; return nil }
        let held = Task { await model.advance(.manual, forward: true) }; try await gate.waitUntilEntered()
        model.setVisible(.manual, id: 1, visible: true); model.pinDraft(2, active: true)
        gate.release(); await held.value
        XCTAssertEqual(model.windows[.manual]?.visibleTaskID, 1)
        XCTAssertTrue(model.windows[.manual]?.items.contains { $0.id == 2 } == true)
        XCTAssertLessThanOrEqual(model.windows[.manual]?.items.count ?? 0, 300)
    }

    func testOrdinaryTransientRetainsRowsButCurrentDenialRetiresProtectedMetadata() async {
        let api = HostedListsFixture(), model = configured(api)
        await model.loadCatalog(query: "", selectedID: 1)
        await model.refreshItems(query: "", showCompleted: true, manual: true, date: api.date)
        api.pageOverride = { _, _ in throw APIError.requestFailed(503, "fixture") }
        await model.advance(.manual, forward: true)
        XCTAssertFalse(model.hasLostAuthority); XCTAssertFalse(model.windows[.manual]?.items.isEmpty ?? true)
        api.pageOverride = { _, _ in throw APIError.requestFailed(403, "fixture") }
        await model.refreshItems(query: "", showCompleted: true, manual: true, date: api.date)
        XCTAssertTrue(model.hasLostAuthority); XCTAssertNil(model.selected); XCTAssertTrue(model.windows.isEmpty)
    }

    func testAcknowledgedCreateSurvivesFollowupReadFailureAndDoesNotReplay() async {
        let api = HostedListsFixture(), model = configured(api)
        await model.loadCatalog(query: "", selectedID: 1)
        let receipt = await model.saveItem(TaskListItem.blank(listId: 1))
        XCTAssertEqual(receipt?.id, 2001); XCTAssertEqual(api.writes, 1)
        api.pageOverride = { _, _ in throw APIError.requestFailed(503, "fixture") }
        await model.refreshItems(query: "", showCompleted: true, manual: true, date: api.date)
        XCTAssertEqual(receipt?.id, 2001); XCTAssertEqual(api.writes, 1)
        XCTAssertFalse(model.requiresWriteReconciliation)
    }

    func testHeldCreateOwnerReplacementAcknowledgesOriginalAndCannotPublishIntoNewScope() async throws {
        let api = HostedListsFixture(), model = configured(api), gate = HostedListsGate()
        var receipts = 0
        model.configure(api: api, workspaceID: 9, context: "A", ensureOwner: {}, acknowledge: { receipts += 1 })
        await model.loadCatalog(query: "", selectedID: 1)
        api.writeGate = gate
        let held = Task { await model.saveItem(TaskListItem.blank(listId: 1)) }; try await gate.waitUntilEntered()
        model.configure(api: api, workspaceID: 10, context: "B", ensureOwner: {}, acknowledge: {})
        gate.release(); let receipt = await held.value
        XCTAssertEqual(receipt?.id, 2001); XCTAssertEqual(receipts, 1)
        XCTAssertNil(model.selected); XCTAssertTrue(model.windows.isEmpty)
    }

    func testUnknownCreateOrCancellationRemainsBlockedAcrossWorkspaceReplacement() async throws {
        for cancelled in [false, true] {
            let api = HostedListsFixture(), model = configured(api), gate = HostedListsGate()
            await model.loadCatalog(query: "", selectedID: 1)
            api.writeGate = gate; api.writeError = cancelled ? CancellationError() : APIError.requestFailed(503, "fixture")
            let held = Task { await model.saveItem(TaskListItem.blank(listId: 1)) }; try await gate.waitUntilEntered()
            model.configure(api: api, workspaceID: 10, context: "B", ensureOwner: {}, acknowledge: {})
            gate.release(); _ = await held.value
            model.configure(api: api, workspaceID: 9, context: "A", ensureOwner: {}, acknowledge: {})
            await model.loadCatalog(query: "", selectedID: 1)
            let second = await model.saveItem(TaskListItem.blank(listId: 1)); XCTAssertNil(second)
            XCTAssertTrue(model.requiresWriteReconciliation); XCTAssertEqual(api.writes, 1)
        }
    }

    func testSingleFlightAndQueuedOwnerPrecheckPreventSecondCreate() async throws {
        let api = HostedListsFixture(), model = configured(api), gate = HostedListsGate()
        await model.loadCatalog(query: "", selectedID: 1); api.writeGate = gate
        let held = Task { await model.saveItem(TaskListItem.blank(listId: 1)) }; try await gate.waitUntilEntered()
        let second = await model.saveItem(TaskListItem.blank(listId: 1)); XCTAssertNil(second); XCTAssertEqual(api.writes, 1)
        gate.release(); _ = await held.value
    }

    func testManualReorderUsesGuardedDirectionNotPartialPermutationAndIncludesCompleted() async {
        let api = HostedListsFixture(), model = configured(api)
        await model.loadCatalog(query: "", selectedID: 1)
        await model.refreshItems(query: "", showCompleted: true, manual: true, date: api.date)
        let item = api.rows.first { $0.isCompleted }!
        let moved = await model.move(item, direction: -1); XCTAssertTrue(moved)
        XCTAssertEqual(api.moves.first?.direction, -1); XCTAssertEqual(api.moves.first?.collectionVersion, "v1")
        XCTAssertEqual(api.writes, 1)
    }

    func testThousandListsTraverseBothWaysWithIndependentOffPageSelection() async {
        let api = HostedListsFixture(); api.listCount = 1000
        let model = configured(api); await model.loadCatalog(query: "", selectedID: 999)
        var seen = Set(model.catalog.items.map(\.id))
        for _ in 0..<24 where model.catalog.window?.hasMore == true {
            await model.catalog.next(); seen.formUnion(model.catalog.items.map(\.id))
            XCTAssertLessThanOrEqual(model.catalog.items.count, 300)
        }
        XCTAssertEqual(seen.count, 1000); XCTAssertEqual(model.selected?.id, 999)
        for _ in 0..<24 where model.catalog.window?.hasEarlier == true { await model.catalog.previous() }
        XCTAssertEqual(model.catalog.items.first?.id, 1); XCTAssertEqual(model.selected?.id, 999)
    }

    func testFailedReplacementRestoresOldWindowButLateOldDenialCannotRetireIt() async throws {
        let api = HostedListsFixture(), model = configured(api), gate = HostedListsGate()
        await model.loadCatalog(query: "", selectedID: 1)
        await model.refreshItems(query: "", showCompleted: true, manual: true, date: api.date)
        api.pageOverride = { query, page in
            if page.cursor != nil { await gate.hold(); throw APIError.requestFailed(403, "old") }
            if query.query == "replacement" { throw APIError.requestFailed(503, "replacement") }
            return nil
        }
        let old = Task { await model.advance(.manual, forward: true) }; try await gate.waitUntilEntered()
        await model.refreshItems(query: "replacement", showCompleted: true, manual: true, date: api.date)
        gate.release(); await old.value
        XCTAssertFalse(model.hasLostAuthority); XCTAssertEqual(model.windows[.manual]?.items.first?.id, 1)
        api.pageOverride = nil
        await model.refreshItems(query: "", showCompleted: true, manual: true, date: api.date)
        await model.advance(.manual, forward: true)
        XCTAssertEqual(model.windows[.manual]?.items.count, 100)
    }

    func testConversionRequiresExactRawColumnAndKnownReceiptSurvivesReadFailure() async {
        let api = HostedListsFixture(), model = configured(api)
        await model.loadCatalog(query: "", selectedID: 1)
        let item = api.rows[0]; _ = await model.loadConversionDestination(item)
        let saved = await model.convert(item)
        XCTAssertEqual(saved?.id, 3001); XCTAssertEqual(api.conversions.count, 1)
        XCTAssertEqual(api.conversions.first?.expectedColumnId, 77)
        XCTAssertEqual(api.conversions.first?.columnName, " Raw ")
        XCTAssertFalse(api.conversions.first?.useDefaultColumnWhenEmpty ?? true)
        api.pageOverride = { _, _ in throw APIError.requestFailed(503, "read") }
        await model.refreshItems(query: "", showCompleted: true, manual: true, date: api.date)
        XCTAssertFalse(model.requiresWriteReconciliation); XCTAssertEqual(api.conversions.count, 1)
    }

    func testEmptyBoardConversionUsesExplicitModeAndPositiveReceipt() async {
        let api = HostedListsFixture(); api.emptyBoard = true
        let model = configured(api); await model.loadCatalog(query: "", selectedID: 1)
        let item = api.rows[0]; _ = await model.loadConversionDestination(item)
        let saved = await model.convert(item)
        XCTAssertEqual(saved?.id, 3001); XCTAssertEqual(api.conversions.count, 1)
        XCTAssertEqual(api.conversions.first?.useDefaultColumnWhenEmpty, true)
        XCTAssertNil(api.conversions.first?.expectedColumnId); XCTAssertNil(api.conversions.first?.columnName)
    }

    func testHeldConversionProofDismissalAndDuplicatePreflightCannotDispatch() async throws {
        let api = HostedListsFixture(), model = configured(api), gate = HostedListsGate()
        await model.loadCatalog(query: "", selectedID: 1)
        let item = api.rows[0]; _ = await model.loadConversionDestination(item)
        api.proofGate = gate; var presented = true
        let held = Task { await model.convert(item, isCurrent: { presented }) }; try await gate.waitUntilEntered()
        let duplicate = await model.convert(item); XCTAssertNil(duplicate)
        presented = false; gate.release(); let result = await held.value
        XCTAssertNil(result); XCTAssertTrue(api.conversions.isEmpty)
    }

    func testUnknownConversionKeepsOriginalOperationAndUsesReadOnlyStatusAfterOwnerReturn() async throws {
        let api = HostedListsFixture(), model = configured(api), gate = HostedListsGate()
        await model.loadCatalog(query: "", selectedID: 1)
        let item = api.rows[0]; _ = await model.loadConversionDestination(item)
        api.conversionGate = gate; api.conversionError = APIError.requestFailed(503, "lost ACK")
        let held = Task { await model.convert(item) }; try await gate.waitUntilEntered()
        model.configure(api: api, workspaceID: 10, context: "B", ensureOwner: {}, acknowledge: {})
        gate.release(); _ = await held.value
        XCTAssertTrue(model.requiresWriteReconciliation)
        model.configure(api: api, workspaceID: 9, context: "A", ensureOwner: {}, acknowledge: {})
        await model.loadCatalog(query: "", selectedID: 1)
        let duplicate = await model.convert(item); XCTAssertNil(duplicate)
        let confirmed = await model.reconcileConversion(); XCTAssertTrue(confirmed)
        XCTAssertEqual(api.statusOperations, api.conversions.map(\.operationId)); XCTAssertEqual(api.conversions.count, 1)
    }

    func testHeldMissingAnchorProofFailureCannotRetireAcceptedReplacement() async throws {
        let api = HostedListsFixture(), model = configured(api), gate = HostedListsGate()
        await model.loadCatalog(query: "", selectedID: 1)
        await model.refreshItems(query: "", showCompleted: true, manual: true, date: api.date)
        for _ in 0..<6 { await model.advance(.manual, forward: true) }
        api.pageOverride = { query, page in
            if page.beforeID != nil { throw APIError.requestFailed(404, "missing anchor") }
            if query.bucket == .manual, page.pageSize == 1, page.anchorID == nil {
                await gate.hold(); throw APIError.requestFailed(503, "old proof")
            }
            return nil
        }
        let old = Task { await model.advance(.manual, forward: false) }; try await gate.waitUntilEntered()
        model.pinDraft(51, active: true)
        await model.refreshItems(query: "", showCompleted: true, manual: true, date: api.date)
        gate.release(); await old.value
        XCTAssertFalse(model.hasLostAuthority); XCTAssertEqual(model.shownCount, 1000)
        XCTAssertTrue(model.windows[.manual]?.pinnedTaskIDs.contains(51) == true)
    }

    func testRevisionMismatchPerformsOnlyOneReadOnlyRebase() async {
        let api = HostedListsFixture(), model = configured(api)
        await model.loadCatalog(query: "", selectedID: 1)
        var attempts = 0
        api.pageOverride = { _, _ in attempts += 1; throw APIError.requestFailed(409, "revision changed") }
        await model.refreshItems(query: "", showCompleted: true, manual: true, date: api.date)
        XCTAssertEqual(attempts, 2); XCTAssertTrue(model.windows.isEmpty); XCTAssertEqual(api.writes, 0)
    }

    func testKnownDeleteReceiptRemovesRowEvenWhenReconciliationFails() async {
        let api = HostedListsFixture(), model = configured(api)
        await model.loadCatalog(query: "", selectedID: 1)
        await model.refreshItems(query: "", showCompleted: true, manual: true, date: api.date)
        let deleted = await model.deleteItem(api.rows[0]); XCTAssertTrue(deleted)
        api.pageOverride = { _, _ in throw APIError.requestFailed(503, "read") }
        await model.refreshItems(query: "", showCompleted: true, manual: true, date: api.date)
        XCTAssertFalse(model.windows[.manual]?.items.contains { $0.id == 1 } ?? true)
        XCTAssertNil(model.openCount); XCTAssertNil(model.completedCount); XCTAssertEqual(api.writes, 1)
    }

    func testHeldListSaveKeepsReceiptWithoutOverwritingNewerSelection() async throws {
        let api = HostedListsFixture(), model = configured(api), gate = HostedListsGate()
        api.listCount = 2
        await model.loadCatalog(query: "", selectedID: 1)
        let draft = try XCTUnwrap(model.selected?.metadata)
        let newer = try XCTUnwrap(model.catalog.items.first { $0.id == 2 })
        let owner = model.owner, intent = model.selectionIdentity
        api.writeGate = gate
        let held = Task { await model.saveList(draft) }
        try await gate.waitUntilEntered()
        model.choose(newer)
        gate.release()
        let receipt = await held.value
        XCTAssertEqual(receipt?.id, 1)
        let adopted = await model.selectSavedList(1, owner: owner, intent: intent, isCurrent: { true })
        XCTAssertFalse(adopted)
        XCTAssertEqual(model.selected?.id, 2)
        XCTAssertEqual(api.writes, 1)
    }

    func testKnownListReceiptCannotNavigateDismissedPresentation() async {
        let api = HostedListsFixture(), model = configured(api)
        await model.loadCatalog(query: "", selectedID: 1)
        let owner = model.owner, intent = model.selectionIdentity
        let reads = api.catalogRequests.count
        let adopted = await model.selectSavedList(1, owner: owner, intent: intent, isCurrent: { false })
        XCTAssertFalse(adopted)
        XCTAssertEqual(model.selected?.id, 1)
        XCTAssertEqual(api.catalogRequests.count, reads)
    }

    func testHeldReceiptNavigationCannotAdoptNewerSameIDSelection() async throws {
        let api = HostedListsFixture(), model = configured(api), gate = HostedListsGate()
        await model.loadCatalog(query: "", selectedID: 1)
        let original = try XCTUnwrap(model.selected)
        let owner = model.owner, intent = model.selectionIdentity
        api.headerGate = gate
        let held = Task { await model.selectSavedList(1, owner: owner, intent: intent, isCurrent: { true }) }
        try await gate.waitUntilEntered()
        model.choose(original)
        let newerIntent = model.selectionIdentity
        gate.release()
        let adopted = await held.value
        XCTAssertFalse(adopted)
        XCTAssertEqual(model.selectionIdentity, newerIntent)
        XCTAssertEqual(model.selected?.id, 1)
    }

    func testQueuedItemCallbacksRejectReplacementWindowBeforeReading() async throws {
        let api = HostedListsFixture(), model = configured(api)
        await model.loadCatalog(query: "", selectedID: 1)
        await model.refreshItems(query: "", showCompleted: true, manual: true, date: api.date)
        let oldWindow = try XCTUnwrap(model.windows[.manual]), owner = model.owner
        await model.refreshItems(query: "", showCompleted: true, manual: true, date: api.date)
        let current = try XCTUnwrap(model.windows[.manual]), reads = api.requests.count
        await model.advance(.manual, forward: true, owner: owner, window: oldWindow)
        await model.continueVisible(.manual, owner: owner, window: oldWindow)
        XCTAssertEqual(api.requests.count, reads)
        XCTAssertTrue(model.windows[.manual] === current)
        XCTAssertEqual(current.items.count, 50)
    }

    func testHeldReceiptNavigationDoesNotPublishAfterPresentationDismissal() async throws {
        let api = HostedListsFixture(), model = configured(api), gate = HostedListsGate()
        await model.loadCatalog(query: "", selectedID: 1)
        let owner = model.owner, intent = model.selectionIdentity
        var presented = true
        api.headerGate = gate
        let held = Task { await model.selectSavedList(1, owner: owner, intent: intent, isCurrent: { presented }) }
        try await gate.waitUntilEntered()
        presented = false
        gate.release()
        let adopted = await held.value
        XCTAssertFalse(adopted)
        XCTAssertNil(model.selected)
    }

    func testQueuedCatalogCallbacksRejectReplacementWindowBeforeReading() async throws {
        let api = HostedListsFixture(), model = configured(api)
        api.listCount = 1000
        await model.loadCatalog(query: "", selectedID: 1)
        let oldWindow = try XCTUnwrap(model.catalog.window), owner = model.owner
        await model.loadCatalog(query: "List", selectedID: 1)
        let current = try XCTUnwrap(model.catalog.window), reads = api.catalogRequests.count
        await model.advanceCatalog(forward: true, owner: owner, window: oldWindow)
        await model.continueCatalogVisible(first: 1, last: 50, owner: owner, window: oldWindow)
        XCTAssertEqual(api.catalogRequests.count, reads)
        XCTAssertTrue(model.catalog.window === current)
        XCTAssertEqual(model.catalog.query, "List")
        XCTAssertEqual(current.items.count, 50)
    }

    func testQueuedPagingCallbacksRejectReplacementWorkspace() async throws {
        let api = HostedListsFixture(), model = configured(api)
        await model.loadCatalog(query: "", selectedID: 1)
        await model.refreshItems(query: "", showCompleted: true, manual: true, date: api.date)
        let oldWindow = try XCTUnwrap(model.windows[.manual]), owner = model.owner
        model.configure(api: api, workspaceID: 10, context: "B", ensureOwner: {}, acknowledge: {})
        await model.loadCatalog(query: "", selectedID: 1)
        let reads = api.requests.count
        await model.advance(.manual, forward: true, owner: owner, window: oldWindow)
        await model.continueVisible(.manual, owner: owner, window: oldWindow)
        XCTAssertEqual(api.requests.count, reads)
        XCTAssertEqual(model.selected?.workspaceId, 10)
    }

    func testQueuedConversionBoardChoiceRejectsNewerSameIDIntentBeforeRead() async throws {
        let api = HostedListsFixture(), model = configured(api)
        await model.loadCatalog(query: "", selectedID: 1)
        _ = await model.loadConversionDestination(api.rows[0])
        let board = try XCTUnwrap(model.destination.boards.selected)
        let owner = model.owner, intent = model.destination.boards.selectionIdentity
        model.destination.boards.choose(board)
        let reads = api.columnReads, proofs = api.columnProofs
        let accepted = await model.loadConversionColumns(boardID: board.id, owner: owner, intent: intent, isCurrent: { true })
        XCTAssertFalse(accepted)
        XCTAssertEqual(api.columnReads, reads)
        XCTAssertEqual(api.columnProofs, proofs)
        XCTAssertEqual(model.destination.columns.selected?.id, 77)
    }

    func testQueuedConversionBoardChoiceRejectsReplacementBoardAndDismissal() async throws {
        let api = HostedListsFixture(), model = configured(api)
        await model.loadCatalog(query: "", selectedID: 1)
        _ = await model.loadConversionDestination(api.rows[0])
        let board = try XCTUnwrap(model.destination.boards.selected)
        let owner = model.owner, intent = model.destination.boards.selectionIdentity
        model.destination.boards.choose(Board(id: 8, workspaceId: 9, name: "New choice"))
        let reads = api.columnReads, proofs = api.columnProofs
        let obsolete = await model.loadConversionColumns(boardID: board.id, owner: owner, intent: intent, isCurrent: { true })
        XCTAssertFalse(obsolete)
        let currentIntent = model.destination.boards.selectionIdentity
        let dismissed = await model.loadConversionColumns(boardID: 8, owner: owner, intent: currentIntent, isCurrent: { false })
        XCTAssertFalse(dismissed)
        XCTAssertEqual(api.columnReads, reads)
        XCTAssertEqual(api.columnProofs, proofs)
        XCTAssertEqual(model.destination.boards.selected?.id, 8)
    }

    func testHeldInitialConversionDefaultCannotOverwriteNewerExplicitColumnChoice() async throws {
        let api = HostedListsFixture(), model = configured(api), gate = HostedListsGate()
        await model.loadCatalog(query: "", selectedID: 1)
        api.proofGate = gate
        let initial = Task { await model.loadConversionDestination(api.rows[0]) }
        try await gate.waitUntilEntered()
        let explicit = KanbanColumn(id: 88, boardId: 7, columnName: " New raw choice ", position: 9, maxTaskLimit: 0, isCompleted: false)
        model.destination.columns.choose(explicit)
        let selectedIntent = model.destination.columns.selectionIdentity
        api.proofGate = nil; gate.release(); let accepted = await initial.value
        XCTAssertTrue(accepted)
        XCTAssertEqual(model.destination.boards.selected?.id, 7)
        XCTAssertEqual(model.destination.columns.selected, explicit)
        XCTAssertEqual(model.destination.columns.selectionIdentity, selectedIntent)
        XCTAssertEqual(model.destination.columns.window?.items.map(\.id), [77])
        XCTAssertEqual(model.destination.columns.window?.collectionVersion, "v1")
        XCTAssertTrue(api.conversions.isEmpty); XCTAssertEqual(api.writes, 0)
    }

    func testHeldInitialConversionDefaultCannotRestoreOldBoardAfterNewBoardColumnsAccepted() async throws {
        let api = HostedListsFixture(), model = configured(api), gate = HostedListsGate()
        await model.loadCatalog(query: "", selectedID: 1)
        api.proofGate = gate
        let initial = Task { await model.loadConversionDestination(api.rows[0]) }
        try await gate.waitUntilEntered()
        model.destination.boards.choose(Board(id: 8, workspaceId: 9, name: "New board"))
        let boardIntent = model.destination.boards.selectionIdentity
        api.proofGate = nil
        let replacement = await model.loadConversionColumns(boardID: 8, owner: model.owner,
            intent: boardIntent, isCurrent: { true })
        XCTAssertTrue(replacement)
        let currentWindow = try XCTUnwrap(model.destination.columns.window)
        let selectedIntent = model.destination.columns.selectionIdentity
        gate.release(); let obsolete = await initial.value
        XCTAssertFalse(obsolete)
        XCTAssertEqual(model.destination.boards.selected?.id, 8)
        XCTAssertEqual(model.destination.boards.selectionIdentity, boardIntent)
        XCTAssertEqual(model.destination.columns.selected?.id, 88)
        XCTAssertEqual(model.destination.columns.selected?.boardId, 8)
        XCTAssertEqual(model.destination.columns.selected?.columnName, " New board raw ")
        XCTAssertEqual(model.destination.columns.selectionIdentity, selectedIntent)
        XCTAssertTrue(model.destination.columns.window === currentWindow)
        XCTAssertEqual(currentWindow.items.map(\.id), [88])
        XCTAssertEqual(model.destination.defaultCategory, " New board raw ")
        XCTAssertTrue(api.conversions.isEmpty); XCTAssertEqual(api.writes, 0)
    }

    private func configured(_ api: HostedListsFixture) -> HostedListsViewport {
        let model = HostedListsViewport(); model.configure(api: api, workspaceID: 9, context: "A", ensureOwner: {}, acknowledge: {})
        return model
    }
}

@MainActor final class HostedListsGate {
    private var continuation: CheckedContinuation<Void, Never>?
    private var entered = false
    func hold() async {
        await withCheckedContinuation {
            continuation = $0
            entered = true
        }
    }
    func waitUntilEntered() async throws {
        let clock = ContinuousClock()
        let deadline = clock.now.advanced(by: .seconds(3))
        while !entered {
            guard clock.now < deadline else { throw HostedListsFixtureError.didNotEnter }
            try await Task.sleep(for: .milliseconds(1))
        }
    }
    func release() { continuation?.resume(); continuation = nil }
}

private enum HostedListsFixtureError: Error {
    case didNotEnter
}

@MainActor final class HostedListsFixture: ListPagingAPIProviding {
    var version = "v1"
    var pageLength = 50
    var rowLimit = 1000
    let date = ISO8601DateFormatter().date(from: "2026-10-03T12:00:00Z")!
    var listCount = 1
    var requests: [BoardPageRequest] = []
    var catalogRequests: [BoardPageRequest] = []
    var headerGate: HostedListsGate?
    var headerError: APIError?
    var catalogProofGate: HostedListsGate?
    var catalogProofError: APIError?
    var archivedListIDs: Set<Int> = []
    var writes = 0
    var savedRows: [Int: TaskListItem] = [:]
    var moves: [HostedListMoveRequest] = []
    var writeGate: HostedListsGate?
    var writeError: Error?
    var pageOverride: ((HostedListQuery, BoardPageRequest) async throws -> HostedListItemPage?)?
    var emptyBoard = false
    var proofGate: HostedListsGate?
    var conversionGate: HostedListsGate?
    var conversionError: Error?
    var conversions: [HostedListConversionRequest] = []
    var statusOperations: [UUID] = []
    var columnReads = 0
    var columnProofs = 0
    private var board: Board { Board(id: 7, workspaceId: 9, name: "Board") }
    private var column: KanbanColumn { KanbanColumn(id: 77, boardId: 7, columnName: " Raw ", position: 0, maxTaskLimit: 0, isCompleted: false) }
    private func column(for boardID: Int) -> KanbanColumn {
        if boardID == 7 { return column }
        return KanbanColumn(id: 88, boardId: boardID, columnName: " New board raw ", position: 0, maxTaskLimit: 0, isCompleted: false)
    }
    func getEditorBoardPage(workspaceID: Int, query: String, page: BoardPageRequest) async throws -> CollectionPageResponse<Board> {
        CollectionPageResponse(items: [board], nextCursor: nil, collectionVersion: version, totalCount: 1, isAnchoredWindow: page.anchorID != nil || page.beforeID != nil)
    }
    func getEditorBoard(workspaceID: Int, boardID: Int) async throws -> Board { board }
    func getEditorColumnPage(workspaceID: Int, boardID: Int, query: String, page: BoardPageRequest) async throws -> CollectionPageResponse<KanbanColumn> {
        columnReads += 1
        return CollectionPageResponse(items: emptyBoard ? [] : [column(for: boardID)], nextCursor: nil, collectionVersion: version, totalCount: emptyBoard ? 0 : 1, isAnchoredWindow: page.anchorID != nil || page.beforeID != nil)
    }
    func getEditorColumnSelection(workspaceID: Int, boardID: Int, name: String) async throws -> TaskEditorColumnSelection {
        columnProofs += 1
        if let proofGate { await proofGate.hold() }
        let details = column(for: boardID)
        let value = emptyBoard ? nil : ConfiguredColumnCollectionItem(id: details.id, boardId: boardID, name: details.columnName, position: details.position, details: details)
        return TaskEditorColumnSelection(selected: name == details.columnName ? value : nil, defaultCategory: emptyBoard ? "To Do" : details.columnName, collectionVersion: version, firstConfiguredColumn: value)
    }
    func getHostedEmptyBoard(workspaceID: Int, boardID: Int) async throws -> String {
        guard emptyBoard else { throw APIError.requestFailed(409, "configured") }; return "v1"
    }
    func convertHostedListItem(workspaceID: Int, listID: Int, itemID: Int, request: HostedListConversionRequest) async throws -> KanbanTask {
        conversions.append(request)
        if let conversionGate { await conversionGate.hold() }
        if let conversionError { throw conversionError }
        var task = KanbanTask.blank(boardId: request.boardId, columnName: request.columnName ?? "To Do")
        task.id = 3001; task.workspaceId = workspaceID; return task
    }
    func getHostedListConversionStatus(workspaceID: Int, listID: Int, itemID: Int, operationID: UUID) async throws -> HostedListConversionStatus {
        statusOperations.append(operationID)
        return HostedListConversionStatus(operationId: operationID, outcome: "completed", taskId: 3001)
    }
    var rows: [TaskListItem] {
        let start = Calendar.current.startOfDay(for: date)
        return (1...rowLimit).map { id in
            var item = TaskListItem.blank(listId: 1, sortOrder: id); item.id = id; item.workspaceId = 9; item.title = "Item \(id)"
            item.isCompleted = id % 6 == 0
            switch id % 6 {
            case 1: item.dueAt = Calendar.current.date(byAdding: .day, value: -1, to: start)
            case 2: item.dueAt = start
            case 3: item.dueAt = Calendar.current.date(byAdding: .day, value: 1, to: start)
            case 4: item.dueAt = Calendar.current.date(byAdding: .day, value: 2, to: start)
            default: item.dueAt = nil
            }
            return savedRows[id] ?? item
        }
    }
    func getHostedListPage(workspaceID: Int, query: String, page: BoardPageRequest) async throws -> DiscoveryPage<HostedListSummary> {
        catalogRequests.append(page)
        if page.anchorID != nil {
            let failure = headerError
            if let headerGate { await headerGate.hold() }
            if let failure { throw failure }
        } else if page.pageSize == 1 {
            let failure = catalogProofError
            if let catalogProofGate { await catalogProofGate.hold() }
            if let failure { throw failure }
        }
        let activeIDs = (0..<listCount).map { $0 + 1 }.filter { !archivedListIDs.contains($0) }
        let ids = activeIDs.filter { query.isEmpty || "List \($0)".contains(query) }
        let range = try indices(ids, page: page)
        let items = range.indices.map { index in
            var list = TaskList.blank; list.id = ids[index]; list.workspaceId = workspaceID; list.name = "List \(list.id)"
            return HostedListSummary(id: list.id, workspaceId: workspaceID, name: list.name, itemCount: rows.count,
                completedItemCount: rows.filter(\.isCompleted).count, archivedAt: nil, metadata: list)
        }
        return DiscoveryPage(items: items, nextCursor: range.next, collectionVersion: version, totalCount: page.cursor == nil ? ids.count : nil,
            counts: page.cursor == nil ? DiscoveryCounts(activeCount: activeIDs.count, archivedCount: archivedListIDs.count) : nil,
            isAnchoredWindow: page.anchorID != nil || page.beforeID != nil)
    }
    func getHostedListItemPage(query: HostedListQuery, page: BoardPageRequest) async throws -> HostedListItemPage {
        requests.append(page)
        if let replacement = try await pageOverride?(query, page) { return replacement }
        let filtered = rows.filter { item in
            if !query.query.isEmpty, !item.title.contains(query.query) { return false }
            switch query.bucket {
            case .manual: return query.showCompleted || !item.isCompleted
            case .completed: return item.isCompleted
            case .undated: return !item.isCompleted && item.dueAt == nil
            case .pastDue: return !item.isCompleted && item.dueAt.map { $0 < query.today } == true
            case .today: return !item.isCompleted && item.dueAt.map { $0 >= query.today && $0 < query.tomorrow } == true
            case .tomorrow: return !item.isCompleted && item.dueAt.map { $0 >= query.tomorrow && $0 < query.followingDay } == true
            case .upcoming: return !item.isCompleted && item.dueAt.map { $0 >= query.followingDay } == true
            }
        }
        let range = try indices(filtered.map(\.id), page: page), complete = filtered.filter(\.isCompleted).count
        return HostedListItemPage(items: range.indices.map { filtered[$0] }, nextCursor: range.next, collectionVersion: version,
            totalCount: page.cursor == nil ? filtered.count : nil,
            itemCounts: page.cursor == nil ? HostedListItemCounts(openCount: filtered.count - complete, completedCount: complete, dueTodayCount: nil) : nil,
            isAnchoredWindow: page.anchorID != nil || page.beforeID != nil)
    }
    private func indices(_ ids: [Int], page: BoardPageRequest) throws -> (indices: Range<Int>, next: String?) {
        let anchor: Int?
        if let id = page.anchorID ?? page.beforeID {
            guard let index = ids.firstIndex(of: id) else { throw APIError.requestFailed(404, "The requested collection item was not found.") }; anchor = index
        } else { anchor = nil }
        if page.beforeID != nil {
            let end = page.cursor.flatMap(Int.init) ?? anchor ?? 0, start = max(0, end - page.pageSize)
            return (start..<end, start > 0 ? String(start) : nil)
        }
        let start = page.cursor.flatMap(Int.init) ?? anchor ?? 0, end = min(ids.count, start + min(page.pageSize, pageLength))
        return (start..<end, end < ids.count ? String(end) : nil)
    }
    func saveListItem(listId: Int, item: TaskListItem, workspaceId: Int) async throws -> TaskListItem {
        writes += 1; if let writeGate { await writeGate.hold() }; if let writeError { throw writeError }
        var saved = item; saved.id = item.id == 0 ? 2001 : item.id; saved.workspaceId = workspaceId
        savedRows[saved.id] = saved
        return saved
    }
    func toggleListItem(listId: Int, itemId: Int, isCompleted: Bool, workspaceId: Int) async throws -> TaskListItem {
        writes += 1; if let writeGate { await writeGate.hold() }; if let writeError { throw writeError }
        var saved = rows.first { $0.id == itemId }!
        saved.isCompleted = isCompleted; savedRows[itemId] = saved
        return saved
    }
    func saveHostedList(_ list: TaskList, workspaceID: Int) async throws -> TaskList {
        writes += 1; if let writeGate { await writeGate.hold() }; if let writeError { throw writeError }
        var saved = list; saved.id = list.id == 0 ? 2001 : list.id; saved.workspaceId = workspaceID; return saved
    }
    func moveHostedListItem(workspaceID: Int, listID: Int, itemID: Int, request: HostedListMoveRequest) async throws -> TaskListItem {
        writes += 1; moves.append(request); return rows.first { $0.id == itemID }!
    }
    func deleteListItem(listId: Int, itemId: Int, workspaceId: Int) async throws { writes += 1 }
}
