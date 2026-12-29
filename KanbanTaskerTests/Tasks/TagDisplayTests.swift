import Foundation
import XCTest
@testable import KanbanTasker

@MainActor
final class TagDisplayTests: XCTestCase {
    func testHostedAndAgendaListPagesHydrateBeforeReturningRows() throws {
        var item = TaskListItem.blank(listId: 2)
        item.id = 3; item.workspaceId = 7; item.tags = "Exact"
        let row = try JSONSerialization.jsonObject(with: JSONEncoder().encode(item))
        let data = try JSONSerialization.data(withJSONObject: ["items": [row], "collectionVersion": "v1",
            "tagDisplay": [displayJSON(workspace: 7)]])
        let hosted = try JSONDecoder().decode(HostedListItemPage.self, from: data)
        let agenda = try JSONDecoder().decode(CollectionPageResponse<TaskListItem>.self, from: data)
        XCTAssertEqual(hosted.items.first?.tagDisplay?.first?.colorHex, "#123456")
        XCTAssertEqual(hosted.windowPage.items.first?.tagDisplay, agenda.items.first?.tagDisplay)
        XCTAssertEqual(hosted.items.first?.tags, "Exact")
    }

    func testBoardEnvelopeHydratesItsNestedTaskRatherThanOnlyThePage() throws {
        let row: [String: Any] = ["id": 1, "boardId": 2, "title": "Tagged", "category": "Open",
            "positionKey": 10, "isArchived": false, "stepCount": 0, "completedStepCount": 0,
            "metadata": ["id": 1, "workspaceId": 7, "boardId": 2, "title": "Tagged", "category": "Open", "tags": "Exact"]]
        let data = try JSONSerialization.data(withJSONObject: ["items": [row], "collectionVersion": "v1",
            "tagDisplay": [displayJSON(workspace: 7)]])
        let page = try JSONDecoder().decode(CollectionPageResponse<TaskCollectionItem>.self, from: data)
        XCTAssertEqual(page.items.first?.metadata?.tagDisplay?.first?.colorHex, "#123456")
        XCTAssertEqual(page.items.first?.metadata?.tags, "Exact")
    }

    func testScheduleSidecarSurvivesWindowConversion() throws {
        var occurrence = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(SchedulerFixture.occurrenceJSON(1).utf8)) as? [String: Any])
        occurrence["tags"] = "Exact"
        let data = try JSONSerialization.data(withJSONObject: ["items": [occurrence], "collectionVersion": "v1",
            "projectionId": SchedulerFixture.projection.uuidString, "tagDisplay": [displayJSON(workspace: 7)]])
        let decoder = JSONDecoder(); decoder.dateDecodingStrategy = .iso8601WithFallback
        let page = try decoder.decode(SchedulerOccurrencePage.self, from: data)
        XCTAssertEqual(page.items.first?.tagDisplay?.first?.colorHex, "#123456")
        XCTAssertEqual(page.windowPage.items.first?.tagDisplay, page.items.first?.tagDisplay)
        XCTAssertEqual(page.items.first?.tags, "Exact")
    }

    func testInvalidOrMismatchedSidecarsFailClosedInsteadOfInventingColor() throws {
        var duplicate = displayJSON(workspace: 7)
        duplicate["colorHex"] = "#abcdef"
        for display in [[displayJSON(workspace: 8)], [displayJSON(workspace: 7), duplicate], []] {
            let row: [String: Any] = ["id": 1, "workspaceId": 7, "boardId": 2, "title": "Tagged", "category": "Open", "tags": "Exact"]
            let data = try JSONSerialization.data(withJSONObject: ["items": [row], "collectionVersion": "v1", "tagDisplay": display])
            XCTAssertThrowsError(try JSONDecoder().decode(CollectionPageResponse<KanbanTask>.self, from: data))
        }
    }

    private func displayJSON(workspace: Int) -> [String: Any] {
        ["workspaceId": workspace, "rawName": "Exact", "tagId": 3, "name": "Exact", "colorHex": "#123456"]
    }

    func testPageHydratesBeforePublicationAndPreservesRawTags() throws {
        let data = Data(#"""
        {
          "items": [{"id": 1, "boardId": 2, "title": "Tagged", "category": "Open", "tags": "Exact,unknown"}],
          "collectionVersion": "v1",
          "tagDisplay": [
            {"workspaceId": 7, "rawName": "Exact", "tagId": 3, "name": "EXACT", "colorHex": "#123456"},
            {"workspaceId": 7, "rawName": "unknown", "tagId": null, "name": "unknown", "colorHex": null}
          ]
        }
        """#.utf8)

        let page = try JSONDecoder().decode(CollectionPageResponse<KanbanTask>.self, from: data)

        XCTAssertEqual(page.items[0].tags, "Exact,unknown")
        XCTAssertEqual(page.items[0].tagDisplay?.count, 2)
        XCTAssertEqual(page.items[0].tagDisplay?[0].colorHex, "#123456")
        XCTAssertNil(page.items[0].tagDisplay?[1].tagId)
    }

    func testAbsentMetadataRetainsOlderBackendCompatibility() throws {
        let data = Data(#"{"items":[{"id":1,"boardId":2,"title":"Tagged","category":"Open","tags":"Exact"}],"collectionVersion":"v1"}"#.utf8)

        let page = try JSONDecoder().decode(CollectionPageResponse<KanbanTask>.self, from: data)

        XCTAssertNil(page.tagDisplay)
        XCTAssertNil(page.items[0].tagDisplay)
    }

    func testIdenticalNamesAreWorkspaceScoped() throws {
        let display = [
            TagDisplay(workspaceId: 7, rawName: "Exact", tagId: 3, name: "Exact", colorHex: "#123456"),
            TagDisplay(workspaceId: 8, rawName: "Exact", tagId: 4, name: "Exact", colorHex: "#abcdef")
        ]

        XCTAssertEqual(try TagDisplayHydration.select(display, workspaceID: 8, tags: "Exact").first?.tagId, 4)
        XCTAssertThrowsError(try TagDisplayHydration.select(display, workspaceID: 9, tags: "Exact"))
    }

    func testNoTagsIsAnAuthoritativeEmptyResolution() throws {
        XCTAssertTrue(try TagDisplayHydration.select([], workspaceID: 7, tags: " , ").isEmpty)
    }

    func testMutationMetadataSurvivesSerializationAndLocalMoves() throws {
        var task = KanbanTask.blank(boardId: 2, columnName: "Open")
        task.tags = "Exact"
        task.tagDisplay = [TagDisplay(workspaceId: 7, rawName: "Exact", tagId: 3, name: "Exact", colorHex: "#123456")]
        task.category = "Closed"

        let restored = try JSONDecoder().decode(KanbanTask.self, from: JSONEncoder().encode(task))

        XCTAssertEqual(restored.tagDisplay, task.tagDisplay)
        XCTAssertEqual(restored.category, "Closed")
    }

    func testMoveReconcilesColorsWithoutReplacingUnsavedTextOrLegacyMetadata() {
        var task = KanbanTask.blank(boardId: 2, columnName: "Open")
        task.title = "Unsaved title"
        task.tags = "Exact"
        var receipt = task
        receipt.title = "Server title"
        receipt.tagDisplay = [TagDisplay(workspaceId: 7, rawName: "Exact", tagId: 3, name: "Exact", colorHex: "#123456")]

        TagDisplayHydration.reconcile(&task, from: receipt)
        XCTAssertEqual(task.tagDisplay, receipt.tagDisplay)
        XCTAssertEqual(task.title, "Unsaved title")

        receipt.tagDisplay = nil
        TagDisplayHydration.reconcile(&task, from: receipt)
        XCTAssertNotNil(task.tagDisplay)

        task.tags = "Unsaved draft"
        receipt.tagDisplay = []
        TagDisplayHydration.reconcile(&task, from: receipt)
        XCTAssertEqual(task.tags, "Unsaved draft")
        XCTAssertEqual(task.tagDisplay?.first?.rawName, "Exact")
    }

    func testCanonicallyEquivalentButByteDistinctDraftRejectsMoveMetadata() {
        var task = KanbanTask.blank(boardId: 2, columnName: "Open")
        task.tags = "é"
        task.tagDisplay = [TagDisplay(workspaceId: 7, rawName: "é", tagId: 3, name: "é", colorHex: "#123456")]
        var receipt = task
        receipt.tags = "e\u{0301}"
        receipt.tagDisplay = [TagDisplay(workspaceId: 7, rawName: "e\u{0301}", tagId: 4, name: "e\u{0301}", colorHex: "#abcdef")]

        XCTAssertEqual(task.tags, receipt.tags)
        TagDisplayHydration.reconcile(&task, from: receipt)

        XCTAssertEqual(task.tagDisplay?.first?.tagId, 3)
        XCTAssertEqual(task.tagDisplay?.first?.rawName.utf8.map { $0 }, Array("é".utf8))
    }
}
