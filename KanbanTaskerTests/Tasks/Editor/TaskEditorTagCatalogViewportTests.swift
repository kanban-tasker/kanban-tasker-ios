import XCTest
import Observation
@testable import KanbanTasker

@MainActor
final class TaskEditorTagCatalogViewportTests: XCTestCase {
    func testStandaloneContextPublishesInitialConfigurationAndRetirement() async {
        let owner = TaskEditorTagCatalogViewport()
        let configured = expectation(description: "Initial context invalidates the loading-only view")
        withObservationTracking {
            XCTAssertNil(owner.contextIdentity)
        } onChange: { configured.fulfill() }
        owner.configure(api: VisibleTagsFixture(), workspaceID: 9, ownerIdentity: "account",
            initialNames: "", didMutate: {})
        await fulfillment(of: [configured], timeout: 0.2)
        XCTAssertEqual(owner.contextIdentity, "account:9")
        let loaded = await owner.loadCatalog(query: "")
        XCTAssertTrue(loaded)
        XCTAssertEqual(owner.catalog.window?.totalCount, 0)
        XCTAssertFalse(owner.catalog.window?.isLoading ?? true)

        let retired = expectation(description: "Retiring context hides prior-account rows")
        withObservationTracking { _ = owner.contextIdentity } onChange: { retired.fulfill() }
        owner.close()
        await fulfillment(of: [retired], timeout: 0.2)
        XCTAssertNil(owner.contextIdentity)
        XCTAssertNil(owner.catalog.window)
    }

    func testSelectedFieldAppendAdmitsExact2000BoundaryAndRejectsWithoutChangingDraft() {
        let names = [String(repeating: "x", count: 1_997)]
        let admitted = EditorTagDraftNames.appending("a", to: names)
        XCTAssertEqual(admitted, names + ["a"])
        XCTAssertEqual(admitted.map { EditorTagDraftNames.serialize($0).utf16.count }, 2_000)
        XCTAssertNil(EditorTagDraftNames.appending("ab", to: names))
        XCTAssertEqual(names.first?.utf16.count, 1_997)
        XCTAssertTrue(EditorTagDraftNames.fieldLimitMessage.contains("Remove a tag before adding another"))
    }

    func testSelectedFieldAppendCountsSurrogatePairsAndRejectsAlreadyOverLimit() {
        let exact = [String(repeating: "x", count: 1_996)]
        XCTAssertEqual(EditorTagDraftNames.appending("😀", to: exact), exact + ["😀"])
        let over = [String(repeating: "x", count: 1_997)]
        XCTAssertNil(EditorTagDraftNames.appending("😀", to: over))
        let existingOver = [String(repeating: "😀", count: 1_001)]
        XCTAssertNil(EditorTagDraftNames.appending("a", to: existingOver))
        XCTAssertEqual(existingOver.first?.utf16.count, 2_002)
    }

    func testSelectedFieldAppendPreservesRawDuplicatesSpacesCaseAndCanonicalVariants() {
        let names = [" İ raw ", "e\u{0301}", "\u{00E9}", " İ raw ", "UNKNOWN"]
        guard let appended = EditorTagDraftNames.appending(" Added ", to: names) else { return XCTFail("Expected bounded admission") }
        XCTAssertEqual(appended.count, names.count + 1)
        XCTAssertEqual(Array(appended.dropLast()).map { Data($0.utf8) }, names.map { Data($0.utf8) })
        XCTAssertEqual(appended.last, " Added ")
        XCTAssertEqual(appended.filter { EditorTagDraftNames.same($0, " İ raw ") }.count, 2)
    }

    private func owner(_ api: EditorTagsFixture, names: String = "Tag 999, Orphan") -> TaskEditorTagCatalogViewport {
        let owner = TaskEditorTagCatalogViewport()
        owner.configure(api: api, workspaceID: 9, ownerIdentity: "account:task", initialNames: names, didMutate: {})
        return owner
    }

    func testIdenticalViewDraftPublicationDoesNotInvalidateHeldInitialMetadataRead() async {
        for initialNames in ["", "Tag 999, Orphan", "Tag 999,Tag 999, Orphan"] {
            let api = EditorTagsFixture(), viewport = owner(api, names: initialNames)
            api.holdSelection = true
            let initialRead = Task { await viewport.refresh() }
            guard await wait({ api.selectionContinuation != nil }) else {
                initialRead.cancel(); viewport.close(); continue
            }
            await viewport.synchronizeDraftNames(EditorTagDraftNames.distinctInput(initialNames))
            api.selectionContinuation?.resume()
            let loaded = await initialRead.value
            XCTAssertTrue(loaded, "A view echo must not fail the opening metadata read")
            XCTAssertEqual(api.selectionRequestCount, 1)
            XCTAssertEqual(viewport.selectedNames, initialNames, "Do not rewrite the stored draft on a view echo")
            XCTAssertNil(viewport.errorMessage)
            XCTAssertNotNil(viewport.selection)
            viewport.close()
        }
    }

    func testChangedViewDraftSupersedesHeldReadAndPreservesExactRawNameBytes() async {
        let api = EditorTagsFixture(), viewport = owner(api, names: "\u{00E9}")
        api.holdSelection = true
        let initialRead = Task { await viewport.refresh() }
        guard await wait({ api.selectionContinuation != nil }) else {
            initialRead.cancel(); viewport.close(); return
        }
        await viewport.synchronizeDraftNames(["e\u{0301}", " Missing ", " Missing "])
        api.selectionContinuation?.resume()
        let loaded = await initialRead.value
        XCTAssertFalse(loaded)
        XCTAssertEqual(api.selectionRequestCount, 2)
        XCTAssertEqual(Data(viewport.selectedNames.utf8), Data("e\u{0301},  Missing ,  Missing ".utf8))
        XCTAssertEqual(viewport.selection?.items.map { Data($0.name.utf8) }, [Data("e\u{0301}".utf8), Data("Missing".utf8)])
        await viewport.synchronizeDraftNames(["e\u{0301}", " Missing ", " Missing "])
        XCTAssertEqual(api.selectionRequestCount, 2, "Exact raw draft echoes must also preserve the current read")
        viewport.close()
    }

    func testExplicitSelectionRefreshStillRetriesUnchangedNamesAfterFailure() async {
        let api = EditorTagsFixture(), viewport = owner(api)
        api.selectionError = .requestFailed(429, "Busy")
        let failed = await viewport.refreshSelection()
        XCTAssertFalse(failed)
        XCTAssertNotNil(viewport.errorMessage)
        await viewport.synchronizeDraftNames(["Tag 999", "Orphan"])
        XCTAssertEqual(api.selectionRequestCount, 1, "View echoes must not bypass explicit recovery")
        api.selectionError = nil
        let recovered = await viewport.refreshSelection()
        XCTAssertTrue(recovered)
        XCTAssertEqual(api.selectionRequestCount, 2)
        XCTAssertNil(viewport.errorMessage)
        viewport.close()
    }

    func testDraftSynchronizationTreatsCanonicalBytesCaseAndOrderAsRealChanges() async {
        let api = EditorTagsFixture(), viewport = owner(api, names: "\u{00E9}")
        await viewport.synchronizeDraftNames(["e\u{0301}"])
        XCTAssertEqual(api.selectionRequestCount, 1, "Swift canonical equality must not suppress a raw-name change")
        XCTAssertEqual(Data(viewport.selectedNames.utf8), Data("e\u{0301}".utf8))
        await viewport.synchronizeDraftNames(["tag 42", "Tag 43"])
        await viewport.synchronizeDraftNames(["Tag 43", "Tag 42"])
        XCTAssertEqual(api.selectionRequestCount, 3)
        XCTAssertEqual(viewport.selectedNames, "Tag 43, Tag 42")
        viewport.close()
    }

    func testActualPickerAndCRUDHaveIndependentBoundedWindowsAndOffPageRawColors() async {
        let api = EditorTagsFixture(), viewport = owner(api)
        _ = await viewport.loadPicker(query: "")
        _ = await viewport.loadCatalog(query: "")
        guard let picker = viewport.picker.window, let catalog = viewport.catalog.window else { return XCTFail("Actual windows missing") }
        XCTAssertEqual(viewport.metadata(forRawName: "Tag 999")?.id, 999)
        XCTAssertNil(viewport.metadata(forRawName: "Orphan"))
        viewport.selectForEditing(EditorTagsFixture.tag(777))
        for _ in 0..<24 {
            picker.visibleTaskID = picker.items.last?.id
            await viewport.continuePicker(previous: false)
            XCTAssertLessThanOrEqual(picker.items.count, 300)
        }
        XCTAssertEqual(picker.items.last?.id, 1_000)
        XCTAssertEqual(catalog.items.count, 50)
        for _ in 0..<24 {
            picker.visibleTaskID = picker.items.first?.id
            await viewport.continuePicker(previous: true)
            XCTAssertLessThanOrEqual(picker.items.count, 300)
        }
        XCTAssertEqual(picker.items.first?.id, 1)
        XCTAssertEqual(viewport.editor.tagID, 777)
        XCTAssertEqual(viewport.selectedNames, "Tag 999, Orphan")
        XCTAssertTrue(viewport.pickerSelectionIsCurrent)
        XCTAssertTrue(api.requests.contains { $0.1.beforeID != nil })
        viewport.close()
    }

    func testServerSearchAndRawNameCorrespondenceNeverSwiftFoldPartialWindows() async {
        let api = EditorTagsFixture(), viewport = owner(api, names: "İ, i, Missing")
        api.aliases["İ"] = EditorTagsFixture.tag(999)
        api.aliases["i"] = EditorTagsFixture.tag(998)
        _ = await viewport.loadPicker(query: "İ raw ")
        XCTAssertEqual(api.requests.last?.0, "İ raw ")
        XCTAssertEqual(viewport.picker.window?.items.count, 50)
        XCTAssertEqual(viewport.metadata(forRawName: "İ")?.id, 999)
        XCTAssertEqual(viewport.metadata(forRawName: "i")?.id, 998)
        XCTAssertNil(viewport.metadata(forRawName: "I"))
        XCTAssertEqual(EditorTagDraftNames.serialize(["İ", "i", "Missing"]), "İ, i, Missing")
        viewport.close()
    }

    func testCanonicalEquivalentRawNamesHaveDistinctChipAndQueryIdentities() async {
        let composed = "\u{00E9}", decomposed = "e\u{0301}"
        XCTAssertEqual(composed, decomposed)
        XCTAssertNotEqual(EditorRawTagName(value: composed).id, EditorRawTagName(value: decomposed).id)
        XCTAssertEqual(EditorTagDraftNames.distinctInput("\(composed), \(decomposed)").count, 2)
        let draft = EditorTagEditDraft()
        var tag = EditorTagsFixture.tag(42); tag.name = composed
        draft.choose(tag)
        let intent = draft.intentIdentity
        draft.updateName(decomposed)
        XCTAssertTrue(draft.isDirty)
        XCTAssertNotEqual(draft.intentIdentity, intent)
        XCTAssertTrue(EditorTagDraftNames.same(draft.name, decomposed))
        let api = EditorTagsFixture(), viewport = owner(api, names: "")
        _ = await viewport.loadPicker(query: composed)
        let old = viewport.picker.window
        _ = await viewport.loadPicker(query: decomposed)
        XCTAssertFalse(old === viewport.picker.window)
        XCTAssertTrue(EditorTagDraftNames.same(api.requests.last?.0 ?? "", decomposed))
        XCTAssertTrue(viewport.pickerSelectionIsCurrent)
        viewport.close()
    }

    func testHeldSelectionDenialClearsNewerMetadataButPreservesRawDraftNames() async {
        for status in [401, 402, 403, 404] {
            let api = EditorTagsFixture(), viewport = owner(api)
            _ = await viewport.loadPicker(query: "")
            api.holdSelection = true; api.selectionError = .requestFailed(status, "Denied")
            let old = Task { await viewport.updateSelectedNames(["Tag 999"]) }
            guard await wait({ api.selectionContinuation != nil }) else { old.cancel(); viewport.close(); continue }
            api.selectionError = nil
            _ = await viewport.updateSelectedNames(["Tag 42", "Unsent orphan"])
            api.selectionContinuation?.resume(); _ = await old.value
            XCTAssertTrue(viewport.hasLostAuthority)
            XCTAssertNil(viewport.picker.window)
            XCTAssertNil(viewport.selection)
            XCTAssertEqual(viewport.selectedNames, "Tag 42, Unsent orphan")
            viewport.close()
        }
    }

    func testHeldOldQueryAndOwnerCannotRestoreReplacedCatalog() async {
        let api = EditorTagsFixture(), viewport = owner(api)
        api.holdPage = true
        let old = Task { await viewport.loadCatalog(query: "old") }
        guard await wait({ api.pageContinuation != nil }) else { old.cancel(); viewport.close(); return }
        _ = await viewport.loadCatalog(query: "latest")
        api.pageContinuation?.resume(); _ = await old.value
        XCTAssertEqual(viewport.catalog.query, "latest")
        XCTAssertEqual(viewport.catalog.window?.items.first?.name, "latest|Tag 1")
        api.holdSelection = true
        let oldOwner = Task { await viewport.refreshSelection() }
        guard await wait({ api.selectionContinuation != nil }) else { oldOwner.cancel(); viewport.close(); return }
        viewport.configure(api: api, workspaceID: 9, ownerIdentity: "new-account:task", initialNames: "Tag 42", didMutate: {})
        _ = await viewport.refreshSelection()
        api.selectionContinuation?.resume(); _ = await oldOwner.value
        XCTAssertEqual(viewport.metadata(forRawName: "Tag 42")?.id, 42)
        XCTAssertNil(viewport.metadata(forRawName: "Tag 999"))
        viewport.close()
    }

    func testAmbiguousPoint404RequiresValidatedAuthorityProofRegardlessNewerEditor() async {
        for status in [403, 404, 429, 503] {
            let api = EditorTagsFixture(), viewport = owner(api)
            viewport.selectForEditing(EditorTagsFixture.tag(999))
            api.holdPoint = true; api.pointError = EditorTagsFixture.missing; api.proofError = .requestFailed(status, "Unconfirmed")
            let old = Task { await viewport.loadCatalog(query: "", force: true) }
            guard await wait({ api.pointContinuation != nil }) else { old.cancel(); viewport.close(); continue }
            viewport.selectForEditing(EditorTagsFixture.tag(42)); viewport.editor.updateName("Unsent rename")
            api.pointContinuation?.resume(); _ = await old.value
            XCTAssertTrue(viewport.hasLostAuthority)
            XCTAssertNil(viewport.catalog.window)
            XCTAssertNil(viewport.editor.selected)
            XCTAssertEqual(viewport.editor.name, "Unsent rename")
            XCTAssertEqual(viewport.editor.tagID, 42)
            viewport.close()
        }
    }

    func testConfirmedMissingOldPointPreservesNewerEditorAndOrdinaryTransientRetainsRows() async {
        let api = EditorTagsFixture(), viewport = owner(api)
        viewport.selectForEditing(EditorTagsFixture.tag(999))
        api.holdPoint = true; api.pointError = EditorTagsFixture.missing
        let old = Task { await viewport.loadCatalog(query: "", force: true) }
        guard await wait({ api.pointContinuation != nil }) else { old.cancel(); viewport.close(); return }
        viewport.selectForEditing(EditorTagsFixture.tag(42)); viewport.editor.updateColor("#112233")
        api.pointContinuation?.resume(); _ = await old.value
        XCTAssertFalse(viewport.hasLostAuthority)
        XCTAssertEqual(viewport.editor.tagID, 42)
        XCTAssertEqual(viewport.editor.colorHex, "#112233")
        api.pointError = nil; api.pageError = .requestFailed(503, "Transient")
        _ = await viewport.loadCatalog(query: "", force: true)
        XCTAssertEqual(viewport.catalog.window?.items.count, 50)
        XCTAssertFalse(viewport.hasLostAuthority)
        viewport.close()
    }

    func testMalformedSuccessfulMissingAnchorProofCannotGrantRecovery() async {
        let api = EditorTagsFixture(), viewport = owner(api)
        viewport.selectForEditing(EditorTagsFixture.tag(999))
        api.pointError = EditorTagsFixture.missing; api.malformedProof = true
        _ = await viewport.loadCatalog(query: "", force: true)
        XCTAssertTrue(viewport.hasLostAuthority)
        XCTAssertNil(viewport.catalog.window)
        viewport.close()
    }

    func testHeldSaveAcknowledgesBaselineWithoutReplacingLatestNameColorOrOtherEditor() async {
        for replaceSelection in [false, true] {
            let api = EditorTagsFixture(), viewport = owner(api)
            viewport.selectForEditing(EditorTagsFixture.tag(42)); viewport.editor.updateName("Submitted")
            api.holdSave = true
            let held = Task { await viewport.saveDraft(viewport.editor) }
            guard await wait({ api.saveContinuation != nil }) else { held.cancel(); viewport.close(); continue }
            if replaceSelection { viewport.selectForEditing(EditorTagsFixture.tag(43)) }
            viewport.editor.updateName("Newer unsent"); viewport.editor.updateColor("#112233")
            api.saveContinuation?.resume(); let receipt = await held.value
            XCTAssertEqual(receipt?.name, "Submitted")
            XCTAssertEqual(api.saveCount, 1)
            XCTAssertEqual(viewport.editor.name, "Newer unsent")
            XCTAssertEqual(viewport.editor.colorHex, "#112233")
            XCTAssertEqual(viewport.editor.tagID, replaceSelection ? 43 : 42)
            if !replaceSelection { XCTAssertEqual(viewport.editor.selected?.name, "Submitted") }
            viewport.close()
        }
    }

    func testAcknowledgedCreateDoesNotReplayAfterFailedReadAndUnconfirmedWriteRequiresRefresh() async {
        let api = EditorTagsFixture(), viewport = owner(api)
        let draft = EditorTagEditDraft(); draft.updateName("Created once")
        api.selectionError = .requestFailed(503, "Read failed")
        let receipt = await viewport.saveDraft(draft)
        XCTAssertNotNil(receipt)
        XCTAssertEqual(draft.tagID, 1_001)
        XCTAssertEqual(api.saveCount, 1)
        XCTAssertNotNil(viewport.errorMessage)
        api.saveError = .requestFailed(503, "Unknown acknowledgement")
        _ = await viewport.saveDraft(draft)
        _ = await viewport.saveDraft(draft)
        XCTAssertEqual(api.saveCount, 2)
        XCTAssertTrue(viewport.requiresWriteRefresh)
        api.selectionError = nil; api.saveError = nil
        _ = await viewport.refresh()
        XCTAssertTrue(viewport.canWrite)
        viewport.close()
    }

    func testHeldDeletePreservesNewerDraftAndOtherEditorAndAcknowledgedReceiptIsIndependent() async {
        for replaceSelection in [false, true] {
            let api = EditorTagsFixture(), viewport = owner(api)
            _ = await viewport.loadCatalog(query: "")
            viewport.selectForEditing(EditorTagsFixture.tag(42))
            let intent = viewport.editor.intentIdentity
            api.holdDelete = true
            let held = Task { await viewport.delete(viewport.editor) }
            guard await wait({ api.deleteContinuation != nil }) else { held.cancel(); viewport.close(); continue }
            if replaceSelection { viewport.selectForEditing(EditorTagsFixture.tag(43)) }
            viewport.editor.updateName("Newer unsent"); viewport.editor.updateColor("#112233")
            api.deleteContinuation?.resume(); let acknowledged = await held.value
            XCTAssertTrue(acknowledged)
            XCTAssertEqual(api.deleteCount, 1)
            XCTAssertEqual(viewport.editor.tagID, replaceSelection ? 43 : 0)
            XCTAssertEqual(viewport.editor.name, "Newer unsent")
            XCTAssertEqual(viewport.editor.colorHex, "#112233")
            XCTAssertNotEqual(viewport.editor.deletionReceiptIdentity, intent)
            XCTAssertFalse(viewport.catalog.window?.items.contains { $0.id == 42 } ?? true)
            viewport.close()
        }
    }

    func testAcknowledgedFirstVisibleAndOffPageDeletionDoesNotGuessCountOrDiscardUnrelatedPins() async {
        for count in [500, 1_000] {
            let api = EditorTagsFixture(count: count), viewport = owner(api, names: "")
            _ = await viewport.loadCatalog(query: "")
            guard let window = viewport.catalog.window else { return XCTFail("Actual window missing") }
            for _ in 0..<5 { window.visibleTaskID = window.items.last?.id; await window.loadNext() }
            window.visibleTaskID = 42; window.pinnedTaskIDs = [43]
            api.pageError = .requestFailed(503, "Followup failed")
            let first = EditorTagEditDraft(); first.choose(EditorTagsFixture.tag(1))
            let removedFirst = await viewport.delete(first)
            XCTAssertTrue(removedFirst)
            XCTAssertEqual(window.totalCount, count - 1)
            XCTAssertEqual(window.visibleTaskID, 42)
            XCTAssertEqual(window.pinnedTaskIDs, [43])
            XCTAssertFalse(window.items.contains { $0.id == 1 })
            window.retireAcknowledgedCatalogItem(1)
            window.retireAcknowledgedCatalogItem(count)
            XCTAssertEqual(window.totalCount, count - 1)
            let visible = EditorTagEditDraft(); visible.choose(EditorTagsFixture.tag(42))
            _ = await viewport.delete(visible)
            XCTAssertEqual(window.visibleTaskID, 43)
            XCTAssertEqual(window.totalCount, count - 2)
            XCTAssertEqual(window.pinnedTaskIDs, [43])
            viewport.close()
        }
    }

    func testDeleteReceiptInvalidatesHeldPreDeletePageAndPreservesLatestViewportOnReadFailure() async {
        for count in [500, 1_000] {
            let api = EditorTagsFixture(count: count), viewport = owner(api, names: "")
            _ = await viewport.loadCatalog(query: "")
            guard let window = viewport.catalog.window else { return XCTFail("Actual window missing") }
            api.holdPage = true
            let old = Task { await window.refresh() }
            guard await wait({ api.pageContinuation != nil }) else { old.cancel(); viewport.close(); continue }
            window.visibleTaskID = 42; window.pinnedTaskIDs = [43]
            let draft = EditorTagEditDraft(); draft.choose(EditorTagsFixture.tag(1))
            api.pageError = .requestFailed(503, "New read failed")
            let acknowledged = await viewport.delete(draft)
            XCTAssertTrue(acknowledged)
            api.pageContinuation?.resume(); _ = await old.value
            XCTAssertFalse(window.items.contains { $0.id == 1 })
            XCTAssertEqual(window.totalCount, count - 1)
            XCTAssertEqual(window.visibleTaskID, 42)
            XCTAssertEqual(window.pinnedTaskIDs, [43])
            XCTAssertNotNil(window.errorMessage)
            window.retireAcknowledgedCatalogItem(1)
            XCTAssertEqual(window.totalCount, count - 1)
            viewport.close()
        }
    }

    func testConfirmedCreateAfterAuthorityLossAdvancesOnlyIndependentReceiptIdentity() async {
        let api = EditorTagsFixture(), viewport = owner(api)
        let draft = EditorTagEditDraft(); draft.updateName("Create once")
        api.holdSave = true
        let held = Task { await viewport.saveDraft(draft) }
        guard await wait({ api.saveContinuation != nil }) else { held.cancel(); viewport.close(); return }
        viewport.retireAuthority(); draft.updateColor("#112233")
        api.saveContinuation?.resume(); _ = await held.value
        XCTAssertEqual(draft.tagID, 1_001)
        XCTAssertNil(draft.selected)
        XCTAssertEqual(draft.colorHex, "#112233")
        XCTAssertFalse(viewport.isWriting)
        viewport.close()
    }

    func testOffPageReceiptAlsoInvalidatesHeldContinuationWithoutGuessingCount() async {
        let api = EditorTagsFixture(), viewport = owner(api, names: "")
        _ = await viewport.loadCatalog(query: "")
        guard let window = viewport.catalog.window else { return XCTFail("Actual window missing") }
        api.holdPage = true
        let held = Task { await window.loadNext() }
        guard await wait({ api.pageContinuation != nil }) else { held.cancel(); viewport.close(); return }
        window.visibleTaskID = 42; window.pinnedTaskIDs = [43]
        let draft = EditorTagEditDraft(); draft.choose(EditorTagsFixture.tag(51))
        api.pageError = .requestFailed(503, "Followup failed")
        let receipt = await viewport.delete(draft)
        XCTAssertTrue(receipt)
        api.pageContinuation?.resume(); await held.value
        XCTAssertEqual(window.items.count, 50)
        XCTAssertFalse(window.items.contains { $0.id == 51 })
        XCTAssertEqual(window.totalCount, 1_000)
        XCTAssertEqual(window.visibleTaskID, 42)
        XCTAssertEqual(window.pinnedTaskIDs, [43])
        viewport.close()
    }

    func testHeldSelectedNamePOSTCannotRestoreDeletedOrPreSaveMetadataAfterReceipt() async {
        for deleting in [false, true] {
            let api = EditorTagsFixture(), viewport = owner(api, names: "Tag 42, Orphan")
            _ = await viewport.loadPicker(query: "")
            api.holdSelection = true
            let old = Task { await viewport.refreshSelection() }
            guard await wait({ api.selectionContinuation != nil }) else { old.cancel(); viewport.close(); continue }
            let draft = EditorTagEditDraft(); draft.choose(EditorTagsFixture.tag(42))
            if deleting { _ = await viewport.delete(draft) }
            else { draft.updateColor("#445566"); _ = await viewport.saveDraft(draft) }
            api.selectionContinuation?.resume(); _ = await old.value
            XCTAssertEqual(viewport.selectedNames, "Tag 42, Orphan")
            XCTAssertNil(viewport.metadata(forRawName: "Orphan"))
            if deleting { XCTAssertNil(viewport.metadata(forRawName: "Tag 42")) }
            else { XCTAssertEqual(viewport.metadata(forRawName: "Tag 42")?.colorHex, "#445566") }
            XCTAssertEqual(api.saveCount, deleting ? 0 : 1)
            XCTAssertEqual(api.deleteCount, deleting ? 1 : 0)
            viewport.close()
        }
    }

    func testReceiptInvalidationPreservesNewerRawNamesAndCannotRestoreMetadataAfterReadFailure() async {
        let api = EditorTagsFixture(), viewport = owner(api, names: "Tag 42")
        _ = await viewport.refreshSelection()
        api.holdSelection = true
        let old = Task { await viewport.refreshSelection() }
        guard await wait({ api.selectionContinuation != nil }) else { old.cancel(); viewport.close(); return }
        _ = await viewport.updateSelectedNames(["Tag 43", "Unsent orphan"])
        let draft = EditorTagEditDraft(); draft.choose(EditorTagsFixture.tag(42))
        api.selectionError = .requestFailed(503, "Post-receipt read failed")
        _ = await viewport.delete(draft)
        api.selectionContinuation?.resume(); _ = await old.value
        XCTAssertNil(viewport.selection)
        XCTAssertEqual(viewport.selectedNames, "Tag 43, Unsent orphan")
        XCTAssertFalse(viewport.hasLostAuthority)
        XCTAssertNotNil(viewport.errorMessage)
        viewport.close()
    }

    func testHeldSameQueryCatalogPageCannotRestorePreSaveMetadataOrLatestViewport() async {
        let api = EditorTagsFixture(), viewport = owner(api, names: "Tag 42")
        _ = await viewport.loadCatalog(query: "")
        guard let window = viewport.catalog.window else { return XCTFail("Actual window missing") }
        api.holdPage = true
        let old = Task { await viewport.loadCatalog(query: "", force: true) }
        guard await wait({ api.pageContinuation != nil }) else { old.cancel(); viewport.close(); return }
        window.visibleTaskID = 43; window.pinnedTaskIDs = [44]
        let draft = EditorTagEditDraft(); draft.choose(EditorTagsFixture.tag(42)); draft.updateColor("#445566")
        _ = await viewport.saveDraft(draft)
        XCTAssertEqual(window.items.first(where: { $0.id == 42 })?.colorHex, "#445566")
        api.pageContinuation?.resume(); _ = await old.value
        XCTAssertEqual(window.items.first(where: { $0.id == 42 })?.colorHex, "#445566")
        XCTAssertEqual(window.visibleTaskID, 43)
        XCTAssertEqual(window.pinnedTaskIDs, [44])
        XCTAssertEqual(api.saveCount, 1)
        viewport.close()
    }

    func testHeldOffPageScalarAndOuterCatalogReadCannotAcknowledgeBeforeSavedReceipt() async {
        let api = EditorTagsFixture(), viewport = owner(api, names: "Tag 999")
        _ = await viewport.loadCatalog(query: "")
        viewport.selectForEditing(EditorTagsFixture.tag(999))
        api.holdPoint = true
        let old = Task { await viewport.loadCatalog(query: "", force: true) }
        guard await wait({ api.pointContinuation != nil }) else { old.cancel(); viewport.close(); return }
        viewport.editor.updateColor("#445566")
        _ = await viewport.saveDraft(viewport.editor)
        api.pointContinuation?.resume(); _ = await old.value
        XCTAssertEqual(viewport.editor.selected?.colorHex, "#445566")
        XCTAssertEqual(viewport.catalog.selected?.colorHex, "#445566")
        XCTAssertEqual(viewport.editor.colorHex, "#445566")
        XCTAssertEqual(api.saveCount, 1)
        viewport.close()
    }

    func testCurrentOwnerCancelledWritesLatchUnknownAcknowledgementWithoutReplay() async {
        for deleting in [false, true] {
            let api = EditorTagsFixture(), viewport = owner(api, names: "Tag 42")
            let draft = EditorTagEditDraft(); draft.choose(EditorTagsFixture.tag(42)); draft.updateName("Unsent name")
            if deleting { api.cancelDeleteAfterCommit = true; _ = await viewport.delete(draft); _ = await viewport.delete(draft) }
            else { api.cancelSaveAfterCommit = true; _ = await viewport.saveDraft(draft); _ = await viewport.saveDraft(draft) }
            XCTAssertEqual(api.deleteCount, deleting ? 1 : 0)
            XCTAssertEqual(api.saveCount, deleting ? 0 : 1)
            XCTAssertTrue(viewport.requiresWriteRefresh)
            XCTAssertFalse(viewport.canWrite)
            XCTAssertEqual(draft.name, "Unsent name")
            XCTAssertEqual(draft.tagID, 42)
            XCTAssertNotNil(viewport.errorMessage)
            _ = await viewport.refresh()
            XCTAssertFalse(viewport.requiresWriteRefresh)
            viewport.close()
        }
    }

    func testHeldContinuationSelectionCannotRestoreOldQueryAfterNewRevisionQuery() async {
        let api = EditorTagsFixture(), viewport = owner(api, names: "")
        _ = await viewport.loadPicker(query: "old")
        api.holdSelection = true
        let old = Task { await viewport.continuePicker(previous: false) }
        guard await wait({ api.selectionContinuation != nil }) else { old.cancel(); viewport.close(); return }
        api.version = "new"
        _ = await viewport.loadPicker(query: "latest")
        let current = viewport.picker.window
        api.selectionContinuation?.resume(); await old.value
        XCTAssertTrue(viewport.picker.window === current)
        XCTAssertEqual(viewport.picker.query, "latest")
        XCTAssertEqual(viewport.picker.window?.items.first?.name, "latest|Tag 1")
        XCTAssertEqual(viewport.picker.window?.collectionVersion, "new")
        XCTAssertTrue(viewport.pickerSelectionIsCurrent)
        viewport.close()
    }

    func testStandaloneCatalogThousandRowsReverseKeepsIndependentOffPageEditorDraft() async {
        let api = EditorTagsFixture(), viewport = owner(api, names: "")
        _ = await viewport.loadCatalog(query: "")
        viewport.selectForEditing(EditorTagsFixture.tag(777)); viewport.editor.updateName("Raw unsaved rename")
        guard let window = viewport.catalog.window else { return XCTFail("Catalog window missing") }
        for _ in 0..<24 {
            window.visibleTaskID = window.items.last?.id
            await viewport.continueCatalog(previous: false)
            XCTAssertLessThanOrEqual(window.items.count, 300)
        }
        XCTAssertEqual(window.items.last?.id, 1_000)
        for _ in 0..<24 {
            window.visibleTaskID = window.items.first?.id
            await viewport.continueCatalog(previous: true)
            XCTAssertLessThanOrEqual(window.items.count, 300)
        }
        XCTAssertEqual(window.items.first?.id, 1)
        XCTAssertEqual(window.totalCount, 1_000)
        XCTAssertEqual(viewport.catalog.selected?.id, 777)
        XCTAssertEqual(viewport.editor.name, "Raw unsaved rename")
        XCTAssertNil(viewport.picker.window)
        XCTAssertTrue(api.requests.contains { $0.1.beforeID != nil })
        viewport.close()
    }

    func testIndependentCreateReceiptSurvivesWorkspaceRoundTripWithoutReplayingIDZero() async {
        let api = EditorTagsFixture(), viewport = owner(api, names: ""), draft = EditorTagEditDraft()
        draft.updateName("Submitted original A"); api.holdSave = true
        let save = Task { await viewport.saveDraft(draft) }
        guard await wait({ api.saveContinuation != nil }) else { save.cancel(); viewport.close(); return }
        let replacement = EditorTagsFixture()
        replacement.rows = replacement.rows.map { var row = $0; row.workspaceId = 10; return row }
        viewport.configure(api: replacement, workspaceID: 10, ownerIdentity: "account:task", initialNames: "", didMutate: {})
        _ = await viewport.loadCatalog(query: "B")
        let accepted = viewport.catalog.window
        viewport.editor.updateName("New B draft")
        draft.updateName("Newer raw original A intent")
        api.saveContinuation?.resume(); let saved = await save.value
        XCTAssertEqual(saved?.id, 1_001); XCTAssertEqual(draft.tagID, 1_001)
        XCTAssertNil(draft.selected, "A receipt must not publish protected metadata while B owns the viewport")
        XCTAssertEqual(draft.name, "Newer raw original A intent")
        XCTAssertTrue(viewport.catalog.window === accepted); XCTAssertEqual(accepted?.totalCount, 1_000)
        XCTAssertEqual(viewport.editor.name, "New B draft"); XCTAssertFalse(draft.canSave(in: viewport.contextIdentity))
        let rejectedB = await viewport.saveDraft(draft)
        XCTAssertNil(rejectedB); XCTAssertEqual(replacement.saveCount, 0)
        viewport.configure(api: api, workspaceID: 9, ownerIdentity: "account:task", initialNames: "", didMutate: {})
        XCTAssertTrue(draft.canSave(in: viewport.contextIdentity)); XCTAssertEqual(draft.request.id, 1_001)
        XCTAssertEqual(api.saveCount, 1)
        draft.choose(nil); draft.updateName("Deliberate next tag")
        XCTAssertTrue(draft.canSave(in: viewport.contextIdentity)); XCTAssertEqual(draft.request.id, 0)
        viewport.close()
    }

    func testUnknownIndependentCreateSurvivesCloseWorkspaceRoundTripAndExplicitNewSelection() async {
        for cancellation in [false, true] {
            let api = EditorTagsFixture(), viewport = owner(api, names: ""), draft = EditorTagEditDraft()
            draft.updateName("Submitted A"); api.holdSave = true
            if cancellation { api.cancelSaveAfterCommit = true } else { api.saveError = .requestFailed(503, "Unknown") }
            let save = Task { await viewport.saveDraft(draft) }
            guard await wait({ api.saveContinuation != nil }) else { save.cancel(); viewport.close(); return }
            let replacement = EditorTagsFixture()
            replacement.rows = replacement.rows.map { var row = $0; row.workspaceId = 10; return row }
            viewport.configure(api: replacement, workspaceID: 10, ownerIdentity: "account:task", initialNames: "", didMutate: {})
            _ = await viewport.loadCatalog(query: "B")
            let accepted = viewport.catalog.window; viewport.editor.updateName("New raw B draft")
            api.saveContinuation?.resume(); let saved = await save.value
            XCTAssertNil(saved); XCTAssertTrue(viewport.catalog.window === accepted)
            XCTAssertEqual(viewport.editor.name, "New raw B draft"); XCTAssertNil(viewport.errorMessage)
            viewport.close()
            viewport.configure(api: api, workspaceID: 9, ownerIdentity: "account:task", initialNames: "", didMutate: {})
            _ = await viewport.refresh()
            XCTAssertFalse(draft.canSave(in: viewport.contextIdentity)); XCTAssertNotNil(draft.writeAdmissionMessage(in: viewport.contextIdentity))
            let blockedOriginal = await viewport.saveDraft(draft)
            XCTAssertNil(blockedOriginal); XCTAssertEqual(api.saveCount, 1)
            draft.choose(nil); draft.updateName("Explicit new raw intent")
            XCTAssertFalse(draft.canSave(in: viewport.contextIdentity))
            let blockedNewSelection = await viewport.saveDraft(draft)
            XCTAssertNil(blockedNewSelection); XCTAssertEqual(api.saveCount, 1)
            viewport.close()
        }
    }

    func testExplicitOriginalScopeCreateReconciliationUsesSubmittedNameAndMissingNeverAdmitsReplay() async {
        let api = EditorTagsFixture(), viewport = owner(api, names: ""), draft = EditorTagEditDraft()
        draft.updateName("Original submitted name"); api.cancelSaveAfterCommit = true
        let unknown = await viewport.saveDraft(draft)
        XCTAssertNil(unknown); XCTAssertEqual(api.saveCount, 1)
        draft.updateName("Newer raw unsent intent")
        api.selectionError = .requestFailed(503, "Unavailable")
        let unavailable = await viewport.reconcileDraftWrite(draft)
        XCTAssertFalse(unavailable); XCTAssertFalse(draft.canSave(in: viewport.contextIdentity))
        api.selectionError = nil
        let committed = api.rows.removeLast()
        let missing = await viewport.reconcileDraftWrite(draft)
        XCTAssertFalse(missing); XCTAssertFalse(draft.canSave(in: viewport.contextIdentity))
        api.rows.append(committed)
        let reconciled = await viewport.reconcileDraftWrite(draft)
        XCTAssertTrue(reconciled)
        XCTAssertEqual(draft.tagID, committed.id); XCTAssertEqual(draft.name, "Newer raw unsent intent")
        XCTAssertNil(draft.selected); XCTAssertEqual(api.saveCount, 1)
        viewport.close()
    }

    func testTwoSeparatelyAcknowledgedCreatesReuseDraftOnlyAfterExplicitNewSelection() async {
        let api = EditorTagsFixture(), viewport = owner(api, names: ""), draft = EditorTagEditDraft()
        draft.updateName("First explicit tag")
        let first = await viewport.saveDraft(draft)
        XCTAssertEqual(first?.id, 1_001)
        draft.choose(nil); draft.updateName("Second explicit tag")
        let second = await viewport.saveDraft(draft)
        XCTAssertEqual(second?.id, 1_002); XCTAssertEqual(api.saveCount, 2)
        XCTAssertEqual(draft.tagID, 1_002); viewport.close()
    }

    func testHeldKnownCreateReceiptReleasesOldSlotWithoutAdoptingIdentityIntoExplicitNewBDraft() async {
        let api = EditorTagsFixture(), viewport = owner(api, names: ""), draft = EditorTagEditDraft()
        draft.updateName("Original A create"); api.holdSave = true
        let save = Task { await viewport.saveDraft(draft) }
        guard await wait({ api.saveContinuation != nil }) else { save.cancel(); viewport.close(); return }
        let replacement = EditorTagsFixture()
        viewport.configure(api: replacement, workspaceID: 10, ownerIdentity: "account:task", initialNames: "", didMutate: {})
        draft.choose(nil); draft.updateName("Explicit new B draft")
        let blocked = await viewport.saveDraft(draft)
        XCTAssertNil(blocked); XCTAssertEqual(replacement.saveCount, 0)
        api.saveContinuation?.resume(); let receipt = await save.value
        XCTAssertEqual(receipt?.id, 1_001); XCTAssertEqual(api.saveCount, 1)
        XCTAssertEqual(draft.tagID, 0); XCTAssertEqual(draft.name, "Explicit new B draft")
        XCTAssertTrue(draft.canSave(in: viewport.contextIdentity)); viewport.close()
    }

    func testConfirmedOriginalCreateRecoveryReleasesSlotWithoutAdoptingIDIntoExplicitNewSelection() async {
        let api = EditorTagsFixture(), viewport = owner(api, names: ""), draft = EditorTagEditDraft()
        draft.updateName("Original A create"); api.cancelSaveAfterCommit = true
        let unknown = await viewport.saveDraft(draft)
        XCTAssertNil(unknown)
        draft.choose(nil); draft.updateName("Explicit next draft")
        XCTAssertFalse(draft.canSave(in: viewport.contextIdentity))
        let confirmed = await viewport.reconcileDraftWrite(draft)
        XCTAssertTrue(confirmed); XCTAssertEqual(draft.tagID, 0)
        XCTAssertEqual(draft.name, "Explicit next draft"); XCTAssertNil(draft.selected)
        XCTAssertEqual(api.saveCount, 1); viewport.close()
    }

    func testQueuedStandaloneWriteCapturedBeforeOwnerReplacementCannotDispatch() async {
        let api = EditorTagsFixture(), viewport = owner(api, names: "")
        viewport.editor.updateName("Submitted A")
        let captured = viewport.ownerIdentity, selection = viewport.editor.selectionIdentity, intent = viewport.editor.intentIdentity
        let queued = Task {
            guard viewport.owns(captured), viewport.editor.selectionIdentity == selection,
                  viewport.editor.intentIdentity == intent else { return }
            _ = await viewport.saveDraft(viewport.editor)
        }
        viewport.configure(api: api, workspaceID: 10, ownerIdentity: "replacement account/workspace", initialNames: "", didMutate: {})
        viewport.editor.updateName("New raw B draft")
        await queued.value
        XCTAssertEqual(api.saveCount, 0); XCTAssertEqual(viewport.editor.name, "New raw B draft")
        viewport.close()
    }

    func testHeldOldCatalogQueryDenialCannotRetireAcceptedNewQueryOrDraft() async {
        for status in [403, 404] {
            let api = EditorTagsFixture(), viewport = owner(api, names: "")
            _ = await viewport.loadCatalog(query: "old")
            viewport.selectForEditing(EditorTagsFixture.tag(777)); viewport.editor.updateName("Raw unsaved rename")
            api.holdPage = true; api.pageError = .requestFailed(status, "Old query failure")
            let pending = Task { await viewport.continueCatalog(previous: false) }
            guard await wait({ api.pageContinuation != nil }) else { pending.cancel(); viewport.close(); return }
            api.pageError = nil
            _ = await viewport.loadCatalog(query: "latest")
            let accepted = viewport.catalog.window
            api.pageContinuation?.resume(); api.pageContinuation = nil; await pending.value
            XCTAssertFalse(viewport.hasLostAuthority); XCTAssertTrue(viewport.catalog.window === accepted)
            XCTAssertEqual(accepted?.items.first?.name, "latest|Tag 1")
            XCTAssertEqual(accepted?.totalCount, 1_000)
            XCTAssertEqual(viewport.editor.name, "Raw unsaved rename")
            viewport.close()
        }
    }

    func testHeldOldCatalogMissingPointProofFailureCannotRetireNewQuery() async {
        let api = EditorTagsFixture(), viewport = owner(api, names: "")
        _ = await viewport.loadCatalog(query: "old")
        viewport.selectForEditing(EditorTagsFixture.tag(777)); viewport.editor.updateName("Raw unsaved rename")
        api.pointError = EditorTagsFixture.missing; api.proofError = .requestFailed(503, "Old proof unavailable"); api.holdProof = true
        let pending = Task { await viewport.loadCatalog(query: "old", force: true) }
        guard await wait({ api.proofContinuation != nil }) else { pending.cancel(); viewport.close(); return }
        api.pointError = nil; api.proofError = nil
        _ = await viewport.loadCatalog(query: "latest")
        let accepted = viewport.catalog.window
        api.proofContinuation?.resume(); api.proofContinuation = nil; _ = await pending.value
        XCTAssertFalse(viewport.hasLostAuthority); XCTAssertTrue(viewport.catalog.window === accepted)
        XCTAssertEqual(accepted?.items.first?.name, "latest|Tag 1")
        XCTAssertEqual(viewport.editor.name, "Raw unsaved rename")
        viewport.close()
    }

    func testHeldSameQueryOldSelectedPointDenialCannotRetireAcceptedForceRefresh() async {
        let api = EditorTagsFixture(), viewport = owner(api, names: "")
        _ = await viewport.loadCatalog(query: "")
        viewport.selectForEditing(EditorTagsFixture.tag(777)); viewport.editor.updateName("Raw latest draft")
        api.holdPoint = true; api.pointError = .requestFailed(403, "Old point denied")
        let old = Task { await viewport.loadCatalog(query: "", force: true) }
        guard await wait({ api.pointContinuation != nil }) else { old.cancel(); viewport.close(); return }
        api.pointError = nil
        _ = await viewport.loadCatalog(query: "", force: true)
        let accepted = viewport.catalog.window
        api.pointContinuation?.resume(); _ = await old.value
        XCTAssertTrue(viewport.catalog.window === accepted); XCTAssertEqual(accepted?.totalCount, 1_000)
        XCTAssertEqual(viewport.catalog.selected?.id, 777)
        XCTAssertEqual(viewport.editor.name, "Raw latest draft"); XCTAssertFalse(viewport.hasLostAuthority)
        viewport.close()
    }

    func testHeldSameQueryOldSelectedProofFailureCannotRetireAcceptedForceRefresh() async {
        let api = EditorTagsFixture(), viewport = owner(api, names: "")
        _ = await viewport.loadCatalog(query: "")
        viewport.selectForEditing(EditorTagsFixture.tag(777)); viewport.editor.updateName("Raw latest draft")
        api.pointError = EditorTagsFixture.missing; api.holdProof = true
        api.proofError = .requestFailed(503, "Old proof unavailable")
        let old = Task { await viewport.loadCatalog(query: "", force: true) }
        guard await wait({ api.proofContinuation != nil }) else { old.cancel(); viewport.close(); return }
        api.pointError = nil; api.proofError = nil
        _ = await viewport.loadCatalog(query: "", force: true)
        let accepted = viewport.catalog.window
        api.proofContinuation?.resume(); _ = await old.value
        XCTAssertTrue(viewport.catalog.window === accepted); XCTAssertEqual(accepted?.totalCount, 1_000)
        XCTAssertEqual(viewport.catalog.selected?.id, 777)
        XCTAssertEqual(viewport.editor.name, "Raw latest draft"); XCTAssertFalse(viewport.hasLostAuthority)
        viewport.close()
    }

    func testExplicitDeniedScopeReacquisitionReconcilesUnknownOriginalCreateWithoutReplay() async {
        let api = EditorTagsFixture(), viewport = owner(api, names: ""), draft = EditorTagEditDraft()
        draft.updateName("Original submitted create"); api.cancelSaveAfterCommit = true
        let unknown = await viewport.saveDraft(draft)
        XCTAssertNil(unknown); XCTAssertEqual(api.saveCount, 1)
        draft.updateName("Newer raw unsent intent")
        api.selectionError = .requestFailed(403, "Denied")
        _ = await viewport.refreshSelection()
        XCTAssertTrue(viewport.hasLostAuthority)
        let denied = await viewport.reconcileDraftWrite(draft)
        XCTAssertFalse(denied); XCTAssertFalse(draft.canSave(in: viewport.contextIdentity))
        api.selectionError = nil
        viewport.configure(api: api, workspaceID: 9, ownerIdentity: "account:task", initialNames: "", didMutate: {})
        XCTAssertFalse(viewport.hasLostAuthority)
        let reconciled = await viewport.reconcileDraftWrite(draft)
        XCTAssertTrue(reconciled); XCTAssertEqual(draft.tagID, 1_001)
        XCTAssertEqual(draft.name, "Newer raw unsent intent"); XCTAssertNil(draft.selected)
        let refreshed = await viewport.refresh()
        XCTAssertTrue(refreshed); XCTAssertFalse(viewport.requiresWriteRefresh)
        XCTAssertEqual(api.saveCount, 1); viewport.close()
    }

    private func wait(_ condition: () -> Bool) async -> Bool {
        for _ in 0..<2_000 { if condition() { return true }; await Task.yield() }
        XCTFail("Expected held fixture read"); return false
    }
}

@MainActor
final class VisibleTagMetadataCoordinatorTests: XCTestCase {
    func testHeldMetadataHasNoFallbackColorAndPublishesOnlyItsActualColor() async {
        let api = VisibleTagsFixture(), owner = coordinator(api)
        api.color = "#FFAA00"; api.hold = true
        owner.register(UUID(), workspace: 9, names: ["Tag 1"])
        let read = Task { await owner.flush() }
        guard await entered(api) else { read.cancel(); owner.close(); return }
        XCTAssertNil(ColorParser.resolvedColor(hex: owner.metadata(workspace: 9, rawName: "Tag 1")?.colorHex))
        api.release(); await read.value
        XCTAssertEqual(owner.metadata(workspace: 9, rawName: "Tag 1")?.colorHex, "#FFAA00")
        XCTAssertNotNil(ColorParser.resolvedColor(hex: owner.metadata(workspace: 9, rawName: "Tag 1")?.colorHex))
        XCTAssertNil(ColorParser.resolvedColor(hex: owner.metadata(workspace: 10, rawName: "Tag 1")?.colorHex),
            "Never borrow another workspace's matching tag name/color")
        XCTAssertEqual(api.selections.count, 1); XCTAssertEqual(api.catalogReads, 0)
        owner.close()
    }

    private func coordinator(_ api: VisibleTagsFixture) -> VisibleTagMetadataCoordinator {
        let owner = VisibleTagMetadataCoordinator()
        owner.configure(api: api, ownerIdentity: "account:origin:session", ensureOwner: {})
        return owner
    }

    func testVisibleRowsCoalesceDistinctRawAliasesAndOffPageColorsWithoutCatalogReads() async {
        let api = VisibleTagsFixture(), owner = coordinator(api)
        let names = ["Tag 999", "İ", "\u{00E9}", "e\u{0301}"]
        for _ in 0..<40 { XCTAssertTrue(owner.register(UUID(), workspace: 9, names: names)) }
        await owner.flush()
        XCTAssertEqual(api.selections.count, 1)
        XCTAssertEqual(Set(EditorTagDraftNames.distinctInput(api.selections[0].1).map { Data($0.utf8) }), Set(names.map { Data($0.utf8) }))
        XCTAssertEqual(owner.metadata(workspace: 9, rawName: "Tag 999")?.id, 999)
        XCTAssertEqual(owner.metadata(workspace: 9, rawName: "İ")?.colorHex, "#112233")
        XCTAssertNotNil(owner.metadata(workspace: 9, rawName: "\u{00E9}"))
        XCTAssertNotNil(owner.metadata(workspace: 9, rawName: "e\u{0301}"))
        XCTAssertNil(owner.metadata(workspace: 9, rawName: "i"))
        XCTAssertEqual(api.catalogReads, 0); XCTAssertEqual(api.maximumActiveReads, 1)
        owner.close()
    }

    func testRejectedRegistrationUpdatesRetireOldNamesAndCapacityInsteadOfKeepingGhosts() async {
        let api = VisibleTagsFixture(), owner = coordinator(api), row = UUID()
        owner.register(row, workspace: 9, names: ["Tag 1"]); await owner.flush()
        XCTAssertFalse(owner.register(row, workspace: 9, names: [])); await owner.flush()
        XCTAssertEqual(owner.registrationCount, 0); XCTAssertEqual(owner.retainedMetadataCount, 0)
        owner.register(row, workspace: 9, names: ["Tag 2"])
        XCTAssertFalse(owner.register(row, workspace: 9, names: [String(repeating: "😀", count: 1_001)]))
        await owner.flush()
        XCTAssertEqual(owner.registrationCount, 0); XCTAssertEqual(api.selections.count, 1)
        XCTAssertNil(owner.metadata(workspace: 9, rawName: "Tag 1")); owner.close()
    }

    func test429SuspensionSurvivesAllRowsLeavingAndReturningUntilExplicitInvalidation() async {
        let api = VisibleTagsFixture(), owner = coordinator(api), row = UUID()
        api.failure = .requestFailed(429, "Cooldown")
        owner.register(row, workspace: 9, names: ["Tag 1"]); await owner.flush()
        owner.unregister(row); await owner.flush()
        api.failure = nil
        owner.register(row, workspace: 9, names: ["Tag 2"]); await owner.flush()
        XCTAssertEqual(api.selections.count, 1); XCTAssertNil(owner.metadata(workspace: 9, rawName: "Tag 2"))
        owner.invalidate(workspace: 9); await owner.flush()
        XCTAssertEqual(api.selections.count, 2); XCTAssertNotNil(owner.metadata(workspace: 9, rawName: "Tag 2"))
        owner.close()
    }

    func testNoMountedInvisibleRegistrationsProduceNoRequests() async {
        let api = VisibleTagsFixture(), owner = coordinator(api)
        await owner.flush()
        XCTAssertEqual(api.selections.count, 0); XCTAssertEqual(owner.registrationCount, 0)
        owner.close()
    }

    func testThreeHundredRegistrationsFourWorkspaceCachesAndRawFieldBoundsHaveNeutralOverflow() async {
        let api = VisibleTagsFixture(), owner = coordinator(api)
        for index in 0..<300 {
            XCTAssertTrue(owner.register(UUID(), workspace: index % 5 + 1,
                names: (0..<4).map { "Tag \(index * 4 + $0 + 1)" }))
        }
        XCTAssertFalse(owner.register(UUID(), workspace: 9, names: ["Tag 999"]))
        await owner.flush()
        XCTAssertEqual(owner.registrationCount, 300)
        XCTAssertLessThanOrEqual(owner.retainedWorkspaceCount, 4)
        XCTAssertLessThanOrEqual(owner.retainedMetadataCount, 4 * 300)
        XCTAssertNil(owner.metadata(workspace: 5, rawName: "Tag 17"))
        XCTAssertTrue(owner.deniedWorkspaces.isEmpty)
        XCTAssertTrue(api.selections.allSatisfy { $0.1.utf16.count <= 2_000 })
        XCTAssertLessThanOrEqual(api.selections.count, 8)
        XCTAssertEqual(api.maximumActiveReads, 1)
        let previous = api.selections.count
        await owner.flush(); XCTAssertEqual(api.selections.count, previous)
        owner.close()
    }

    func testUtf16BatchingKeepsSurrogateNamesAndDoesNotTruncate() async {
        let api = VisibleTagsFixture(), owner = coordinator(api)
        let first = String(repeating: "x", count: 1_997), second = String(repeating: "😀", count: 999)
        owner.register(UUID(), workspace: 9, names: [first])
        owner.register(UUID(), workspace: 9, names: [second])
        await owner.flush()
        XCTAssertEqual(api.selections.count, 2)
        XCTAssertEqual(api.selections.map { Data($0.1.utf8) }, [Data(first.utf8), Data(second.utf8)])
        XCTAssertTrue(api.selections.allSatisfy { $0.1.utf16.count <= 2_000 })
        XCTAssertFalse(owner.register(UUID(), workspace: 9, names: [String(repeating: "😀", count: 1_001)]))
        owner.close()
    }

    func testRepeatedVisibilityAnd429CannotReplayOrLoseAcceptedOtherColors() async {
        let api = VisibleTagsFixture(), owner = coordinator(api), row = UUID()
        owner.register(row, workspace: 9, names: ["Tag 1"]); await owner.flush()
        api.failure = .requestFailed(429, "Cooldown")
        owner.register(row, workspace: 9, names: ["Tag 1", "Tag 2"]); await owner.flush()
        XCTAssertEqual(api.selections.count, 2)
        XCTAssertNotNil(owner.metadata(workspace: 9, rawName: "Tag 1"))
        for index in 3..<30 { owner.register(row, workspace: 9, names: ["Tag 1", "Tag \(index)"]) }
        await owner.flush()
        XCTAssertEqual(api.selections.count, 2, "A changed layout/name cannot bypass a failed batch suspension")
        api.failure = nil; owner.invalidate(workspace: 9); await owner.flush()
        XCTAssertNotNil(owner.metadata(workspace: 9, rawName: "Tag 29"))
        owner.close()
    }

    func testDenialRetiresColorsWithoutDiscardingCallerNamesWhileTransientPreservesAcceptedColors() async {
        for status in [403, 503] {
            let api = VisibleTagsFixture(), owner = coordinator(api), row = UUID(), names = ["Tag 1", "Tag 2"]
            owner.register(row, workspace: 9, names: [names[0]]); await owner.flush()
            api.failure = .requestFailed(status, "Unavailable")
            owner.register(row, workspace: 9, names: names); await owner.flush()
            XCTAssertEqual(owner.metadata(workspace: 9, rawName: "Tag 1") == nil, status == 403)
            XCTAssertEqual(owner.deniedWorkspaces.contains(9), status == 403)
            XCTAssertEqual(names, ["Tag 1", "Tag 2"])
            owner.close()
        }
    }

    func testHeldOldOwnerCannotPublishColorsIntoReplacementAccountAndWorkspace() async {
        let api = VisibleTagsFixture(), owner = coordinator(api)
        api.hold = true; owner.register(UUID(), workspace: 9, names: ["Tag 999"])
        let old = Task { await owner.flush() }
        guard await entered(api) else { old.cancel(); owner.close(); return }
        owner.configure(api: api, ownerIdentity: "newaccount:origin:session", ensureOwner: {})
        owner.register(UUID(), workspace: 10, names: ["Tag 999"]); await owner.flush()
        api.release(); await old.value
        XCTAssertNil(owner.metadata(workspace: 9, rawName: "Tag 999"))
        XCTAssertEqual(owner.metadata(workspace: 10, rawName: "Tag 999")?.workspaceId, 10)
        owner.close()
    }

    func testOwnerFailureHidesExistingMetadataBeforeAnyReplacementRead() async {
        let api = VisibleTagsFixture(), owner = VisibleTagMetadataCoordinator()
        var current = true
        owner.configure(api: api, ownerIdentity: "owner", ensureOwner: { if !current { throw CancellationError() } })
        owner.register(UUID(), workspace: 9, names: ["Tag 1"]); await owner.flush()
        XCTAssertNotNil(owner.metadata(workspace: 9, rawName: "Tag 1"))
        current = false
        XCTAssertNil(owner.metadata(workspace: 9, rawName: "Tag 1"))
        owner.close()
    }

    func testHeldPreReceiptReadCannotResurrectPriorColorAfterAcknowledgedInvalidation() async {
        let api = VisibleTagsFixture(), owner = coordinator(api), row = UUID()
        owner.register(row, workspace: 9, names: ["Tag 1"]); await owner.flush()
        api.hold = true; owner.register(row, workspace: 9, names: ["Tag 1", "Tag 2"])
        let old = Task { await owner.flush() }
        guard await entered(api) else { old.cancel(); owner.close(); return }
        api.color = "#445566"; owner.invalidate(workspace: 9); await owner.flush()
        api.release(); await old.value
        XCTAssertEqual(owner.metadata(workspace: 9, rawName: "Tag 1")?.colorHex, "#445566")
        XCTAssertEqual(owner.metadata(workspace: 9, rawName: "Tag 2")?.colorHex, "#445566")
        owner.close()
    }

    func testOtherWorkspaceInvalidationRetriesOnlyUnresolvedCurrentNamesWithoutOldPublication() async {
        let api = VisibleTagsFixture(), owner = coordinator(api), row = UUID()
        owner.register(row, workspace: 9, names: ["Tag 1"]); await owner.flush()
        api.hold = true; owner.register(row, workspace: 9, names: ["Tag 1", "Tag 2"])
        let old = Task { await owner.flush() }
        guard await entered(api) else { old.cancel(); owner.close(); return }
        api.color = "#445566"; owner.invalidate(workspace: 10); await owner.flush()
        XCTAssertEqual(api.selections.count, 3)
        XCTAssertEqual(api.selections[2].0, 9)
        XCTAssertEqual(api.selections[2].1, "Tag 2", "Accepted colors are not refetched after another workspace receipt")
        XCTAssertEqual(owner.metadata(workspace: 9, rawName: "Tag 1")?.colorHex, "#112233")
        XCTAssertEqual(owner.metadata(workspace: 9, rawName: "Tag 2")?.colorHex, "#445566")
        api.release(); await old.value; await owner.flush()
        XCTAssertEqual(api.activeReads, 0)
        XCTAssertEqual(api.selections.count, 3, "Only one replacement flight may resolve the canceled batch")
        XCTAssertEqual(owner.metadata(workspace: 9, rawName: "Tag 2")?.colorHex, "#445566")
        owner.close()
    }

    private func entered(_ api: VisibleTagsFixture) async -> Bool {
        for _ in 0..<1_000 {
            if api.held != nil { return true }
            try? await Task.sleep(nanoseconds: 2_000_000)
        }
        XCTFail("Coalesced fixture read did not enter within its bounded wait"); return false
    }
}

@MainActor
private final class VisibleTagsFixture: TaskEditorTagCatalogAPIProviding {
    var selections: [(Int, String)] = []
    var catalogReads = 0, activeReads = 0, maximumActiveReads = 0
    var color = "#112233", hold = false
    var failure: APIError?
    var held: CheckedContinuation<Void, Never>?
    func release() { held?.resume(); held = nil }
    func getEditorTagPage(workspaceID: Int, query: String, page: BoardPageRequest) async throws -> CollectionPageResponse<TaskTag> {
        catalogReads += 1
        return CollectionPageResponse(items: [], nextCursor: nil, collectionVersion: "one", totalCount: 0, isAnchoredWindow: false)
    }
    func getEditorTagSelection(workspaceID: Int, tags: String) async throws -> EditorTagSelection {
        selections.append((workspaceID, tags)); activeReads += 1; maximumActiveReads = max(maximumActiveReads, activeReads)
        defer { activeReads -= 1 }
        let failure = failure, color = color
        let result = EditorTagSelection(collectionVersion: "one", items: EditorTagDraftNames.distinctInput(tags).map { name in
            EditorSelectedTag(name: name, selected: TaskTag(id: Int(name.dropFirst(4)) ?? 1,
                workspaceId: workspaceID, name: name, normalizedName: "BACKEND", colorHex: color, createdAt: nil, updatedAt: nil))
        })
        if hold { hold = false; await withCheckedContinuation { held = $0 } }
        if let failure { throw failure }
        return result
    }
}

@MainActor
private final class EditorTagsFixture: TaskEditorTagCatalogAPIProviding, @unchecked Sendable {
    var rows: [TaskTag]
    var aliases: [String: TaskTag] = [:]
    var requests: [(String, BoardPageRequest)] = []
    var pageError: APIError?, pointError: APIError?, proofError: APIError?, selectionError: APIError?, saveError: APIError?
    var malformedProof = false
    var holdPage = false, holdPoint = false, holdSelection = false, holdSave = false, holdDelete = false
    var holdProof = false
    var proofContinuation: CheckedContinuation<Void, Never>?
    var pageContinuation: CheckedContinuation<Void, Never>?, pointContinuation: CheckedContinuation<Void, Never>?
    var selectionContinuation: CheckedContinuation<Void, Never>?, saveContinuation: CheckedContinuation<Void, Never>?, deleteContinuation: CheckedContinuation<Void, Never>?
    var saveCount = 0, deleteCount = 0, selectionRequestCount = 0
    var version = "one"
    var cancelSaveAfterCommit = false, cancelDeleteAfterCommit = false
    init(count: Int = 1_000) { rows = (1...count).map(Self.tag) }
    static var missing: APIError { .requestFailed(404, "Missing", rawBody: #"{"code":"paging_resource_not_found"}"#) }
    static func tag(_ id: Int) -> TaskTag {
        TaskTag(id: id, workspaceId: 9, name: "Tag \(id)", normalizedName: "TAG \(id)", colorHex: "#112233", createdAt: nil, updatedAt: nil)
    }
    func getEditorTagPage(workspaceID: Int, query: String, page: BoardPageRequest) async throws -> CollectionPageResponse<TaskTag> {
        requests.append((query, page))
        let snapshot = rows, failure = pageError, revision = version
        if holdPage { holdPage = false; await withCheckedContinuation { pageContinuation = $0 } }
        if page.pageSize == 1, page.anchorID != nil {
            let pointError = pointError
            if holdPoint { holdPoint = false; await withCheckedContinuation { pointContinuation = $0 } }
            if let pointError { throw pointError }
        }
        if page.pageSize == 1, page.anchorID == nil, page.beforeID == nil {
            let proofError = proofError
            if holdProof { holdProof = false; await withCheckedContinuation { proofContinuation = $0 } }
            if let proofError { throw proofError }
            if malformedProof { return CollectionPageResponse(items: [], nextCursor: nil, collectionVersion: "", totalCount: 0, isAnchoredWindow: false) }
        }
        if let failure { throw failure }
        let anchor = page.anchorID.flatMap { id in snapshot.firstIndex { $0.id == id } }
        let before = page.beforeID.flatMap { id in snapshot.firstIndex { $0.id == id } }
        if page.anchorID != nil && anchor == nil || page.beforeID != nil && before == nil { throw Self.missing }
        let start = before.map { max(0, $0 - page.pageSize) } ?? page.cursor.flatMap(Int.init) ?? anchor ?? 0
        let end = before ?? min(snapshot.count, start + page.pageSize)
        let incoming = (start < end ? Array(snapshot[start..<end]) : []).map { row in
            var item = row
            if !query.isEmpty { item.name = "\(query)|\(row.name)" }
            return item
        }
        let cursor = before != nil ? (start > 0 ? String(start) : nil) : (end < snapshot.count ? String(end) : nil)
        return CollectionPageResponse(items: incoming, nextCursor: cursor, collectionVersion: revision,
            totalCount: snapshot.count, isAnchoredWindow: page.anchorID != nil || page.beforeID != nil)
    }
    func getEditorTagSelection(workspaceID: Int, tags: String) async throws -> EditorTagSelection {
        selectionRequestCount += 1
        let failure = selectionError, revision = version
        let items = EditorTagDraftNames.distinctInput(tags).map { name in
            EditorSelectedTag(name: name, selected: aliases[name] ?? rows.first { EditorTagDraftNames.same($0.name, name) })
        }
        if holdSelection { holdSelection = false; await withCheckedContinuation { selectionContinuation = $0 } }
        if let failure { throw failure }
        return EditorTagSelection(collectionVersion: revision, items: items)
    }
    func saveEditorTag(_ tag: TaskTag, workspaceID: Int) async throws -> TaskTag {
        saveCount += 1
        if holdSave { holdSave = false; await withCheckedContinuation { saveContinuation = $0 } }
        if let saveError { throw saveError }
        var saved = tag; saved.workspaceId = workspaceID; saved.normalizedName = "BACKEND \(tag.name)"
        if saved.id == 0 { saved.id = (rows.map(\.id).max() ?? 0) + 1 }
        if let index = rows.firstIndex(where: { $0.id == saved.id }) { rows[index] = saved } else { rows.append(saved) }
        if cancelSaveAfterCommit { throw CancellationError() }
        return saved
    }
    func deleteEditorTag(tagID: Int, workspaceID: Int) async throws {
        deleteCount += 1
        if holdDelete { holdDelete = false; await withCheckedContinuation { deleteContinuation = $0 } }
        rows.removeAll { $0.id == tagID }
        if cancelDeleteAfterCommit { throw CancellationError() }
    }
}
