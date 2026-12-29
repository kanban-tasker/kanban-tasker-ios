import XCTest
import Security
#if os(macOS)
import AppKit
import SwiftUI
#endif
@testable import KanbanTasker

/// Explicitly opted-in acceptance against the signed-in Development simulator.
/// Ordinary CI is read-only/offline and skips this suite. Never export credentials.
@MainActor
final class LivePagingAcceptanceTests: XCTestCase {
    func testLiveChecklistFieldMutationRace() async throws {
        guard ProcessInfo.processInfo.environment["KT_LIVE_CHECKLIST_FIELDS"] == "1" else {
            throw XCTSkip("Disposable Development checklist race writes require explicit opt-in")
        }
        let (configuration, auth, api) = try await context()
        let workspaces = try await api.getWorkspaceDiscoveryPage(query: "", archive: .active, page: BoardPageRequest())
        let workspace = try XCTUnwrap(workspaces.items.first { $0.name == "My Workspace" })
        let boards = try await api.getBoardDiscoveryPage(workspaceID: workspace.id, query: "", archive: .active, page: BoardPageRequest())
        let board = try XCTUnwrap(boards.items.first { $0.name == "yyryryr" })
        let columns = try await api.getConfiguredColumnPage(boardId: board.id, page: BoardPageRequest(), workspaceId: workspace.id)
        let column = try XCTUnwrap(columns.items.first { !$0.isCompleted && $0.isArchive != true })
        var draft = KanbanTask.blank(boardId: board.id, columnName: column.columnName)
        draft.title = "KT Checklist field QA \(UUID().uuidString.prefix(8))"
        draft.description = "Disposable Apple checklist field-mutation race acceptance; no customer content."
        let task = try await api.saveTask(draft, workspaceId: workspace.id)
        do {
            let empty = try await api.getStepPage(workspaceID: workspace.id, taskID: task.id, page: BoardPageRequest())
            let receipt = try await api.appendStep(workspaceID: workspace.id, taskID: task.id,
                request: TaskStepAppendRequest(title: "Draft", collectionVersion: empty.collectionVersion))
            let step = receipt.step
            let store = WorkspaceStore(configuration: configuration, deletionRecoveryAccountLoader: { _ in nil })
            store.authService = auth
            store.api = api
            store.isSignedIn = true
            store.selectedWorkspaceId = workspace.id
            store.workspaces = [try await api.getWorkspace(workspace.id)]
            store.configureAgendaChecklist()
            let key = AgendaChecklistCache.Key(workspaceID: workspace.id, taskID: task.id)
            store.agendaChecklist.register(UUID(), key: key, revision: store.taskDataRevision)
            for _ in 0..<200 where store.agendaChecklist.entries[key]?.isLoading == true {
                try await Task.sleep(for: .milliseconds(50))
            }
            XCTAssertEqual(store.agendaChecklist.entries[key]?.items.first?.title, "Draft")
            _ = try await api.renameStep(workspaceID: workspace.id, taskID: task.id, stepID: step.id,
                title: "Approved elsewhere", expectedTitle: "Draft")
            await store.agendaChecklist.toggle(step.id, key: key)
            XCTAssertNil(store.agendaChecklist.entries[key]?.error)
            let completed = try await api.getStep(workspaceID: workspace.id, taskID: task.id, stepID: step.id)
            XCTAssertEqual(completed.title, "Approved elsewhere")
            XCTAssertTrue(completed.isComplete)
            XCTAssertNotNil(completed.completedAt)
            XCTAssertEqual(completed.position, step.position)
            XCTAssertEqual(store.agendaChecklist.entries[key]?.items.first?.title, completed.title)
            let repeated = try await api.setStepCompletion(workspaceID: workspace.id, taskID: task.id, stepID: step.id, isComplete: true)
            XCTAssertEqual(repeated.completedAt, completed.completedAt)
            let renamed = try await api.renameStep(workspaceID: workspace.id, taskID: task.id, stepID: step.id,
                title: "Final title", expectedTitle: "Approved elsewhere")
            XCTAssertTrue(renamed.isComplete)
            XCTAssertEqual(renamed.completedAt, completed.completedAt)
            do {
                _ = try await api.renameStep(workspaceID: workspace.id, taskID: task.id, stepID: step.id,
                    title: "Stale title", expectedTitle: "Approved elsewhere")
                XCTFail("Stale rename must conflict")
            } catch {
                XCTAssertEqual((error as? APIError)?.statusCode, 409)
                XCTAssertEqual((error as? APIError)?.problemCode, "step_title_changed")
            }
            let reopened = try await api.setStepCompletion(workspaceID: workspace.id, taskID: task.id, stepID: step.id, isComplete: false)
            XCTAssertEqual(reopened.title, "Final title")
            XCTAssertFalse(reopened.isComplete)
            XCTAssertNil(reopened.completedAt)
            XCTAssertEqual(reopened.position, step.position)
            store.agendaChecklist.close()
            try await api.archiveTask(task.id, workspaceId: workspace.id)
            print("LIVE_CHECKLIST_FIELDS task=\(task.id) rename-after-preview/checkbox/repeated-true/title-conflict/uncomplete passed; disposable task archived")
        } catch {
            do { try await api.archiveTask(task.id, workspaceId: workspace.id) }
            catch { XCTFail("Archive cleanup required for generated checklist QA task \(task.id)") }
            throw error
        }
    }

    func testLiveChecklistFieldMutationCapability() async throws {
        let (configuration, auth, _) = try await context()
        var request = URLRequest(url: configuration.apiBaseURL.appendingPathComponent("api/v1/paging/capabilities"))
        for (name, value) in try await auth.authenticationHeaders() { request.setValue(value, forHTTPHeaderField: name) }
        let (data, response) = try await URLSession.shared.data(for: request)
        XCTAssertEqual((response as? HTTPURLResponse)?.statusCode, 200)
        let capabilities = try JSONDecoder().decode(AgendaPagingCapabilities.self, from: data)
        try capabilities.validate()
        XCTAssertTrue(capabilities.collections.contains("task-step-field-mutations-v1"),
            "Development must run the candidate backend before checklist field-mutation acceptance")
        print("LIVE_CHECKLIST_FIELD_CAPABILITY supported=\(capabilities.collections.contains("task-step-field-mutations-v1")); read-only, no credentials exported")
    }

    /// User approved this exact disposable item even if DELETE is permanent.
    func testLiveDeleteApprovedAppleListFixture() async throws {
        guard ProcessInfo.processInfo.environment["KT_LIVE_TAG_LIST_DELETE"] == "1" else {
            throw XCTSkip("Exact disposable list item deletion requires separate approval")
        }
        let (_, _, api) = try await context()
        let lists = try await api.getHostedListPage(workspaceID: 7, query: "", page: BoardPageRequest())
        let list = try XCTUnwrap(lists.items.first)
        let item = try await api.getHostedListItem(workspaceID: 7, listID: list.id, itemID: 20)
        guard item.title == "KT Apple tagged list QA 2F2C9F",
              item.notes == "Disposable Apple tag display metadata acceptance 2026-10-15; no customer content.",
              item.tagList.isEmpty else {
            XCTFail("Refusing deletion: exact disposable list item differs"); return
        }
        try await api.deleteListItem(listId: list.id, itemId: 20, workspaceId: 7)
        let active = try await api.getHostedListItemPage(query: HostedListQuery(workspaceID: 7,
            listID: list.id, query: item.title, showCompleted: true), page: BoardPageRequest())
        XCTAssertFalse(active.items.contains { $0.id == 20 })
        print("LIVE_APPLE_LIST_CLEANUP approved listItem20 DELETE acknowledged and absent from active page; recovery not claimed")
    }

    /// Explicitly approved cleanup of this run's exact disposable fixtures only.
    /// Delete reconciliation and task archival are separate opt-ins so
    /// native clients can inspect the still-visible rows between these steps.
    func testLiveAppleTagDeletionAndCleanup() async throws {
        guard ProcessInfo.processInfo.environment["KT_LIVE_TAG_WRITES"] == "1" else {
            throw XCTSkip("Disposable Development fixture cleanup requires explicit opt-in")
        }
        let (_, _, api) = try await context()
        let workspaceID = 7
        let tagName = "KT Apple Tag 20261015-2F2C9F Renamed"
        let task = try await api.getTaskMetadata(taskId: 30, workspaceId: workspaceID)
        guard task.title == "KT Apple tag metadata QA 2026-10-15 2F2C9F",
              task.description == "Disposable Apple tag display metadata acceptance 2026-10-15; no customer content." else {
            XCTFail("Refusing cleanup: disposable task identity or canceled draft differs"); return
        }
        let lists = try await api.getHostedListPage(workspaceID: workspaceID, query: "", page: BoardPageRequest())
        let list = try XCTUnwrap(lists.items.first)
        let item = try await api.getHostedListItem(workspaceID: workspaceID, listID: list.id, itemID: 20)
        guard item.title == "KT Apple tagged list QA 2F2C9F",
              item.notes == task.description else {
            XCTFail("Refusing cleanup: disposable list item identity differs"); return
        }
        let tags = try await api.getEditorTagPage(workspaceID: workspaceID, query: tagName, page: BoardPageRequest())
        if let tag = tags.items.first(where: { $0.id == 38 }) {
            guard tag.name == tagName, tag.workspaceId == workspaceID,
                  task.tagList == [tagName], item.tagList == [tagName] else {
                XCTFail("Refusing deletion: exact tag ownership changed"); return
            }
            XCTAssertEqual(task.tagDisplay?.first?.colorHex?.uppercased(), "#A855F7")
            XCTAssertEqual(item.tagDisplay?.first?.colorHex?.uppercased(), "#A855F7")
            try await api.deleteTag(38, removeFromTasks: true, workspaceId: workspaceID)
        }
        let remainingTags = try await api.getEditorTagPage(workspaceID: workspaceID, query: tagName, page: BoardPageRequest())
        XCTAssertFalse(remainingTags.items.contains { $0.id == 38 })
        let cleanTask = try await api.getTaskMetadata(taskId: 30, workspaceId: workspaceID)
        let cleanItem = try await api.getHostedListItem(workspaceID: workspaceID, listID: list.id, itemID: 20)
        XCTAssertTrue(cleanTask.tagList.isEmpty)
        XCTAssertTrue(cleanItem.tagList.isEmpty)
        XCTAssertTrue(cleanTask.tagDisplay?.isEmpty == true)
        XCTAssertTrue(cleanItem.tagDisplay?.isEmpty == true)
        XCTAssertEqual(cleanTask.description, task.description)
        if ProcessInfo.processInfo.environment["KT_LIVE_TAG_ARCHIVE"] == "1" {
            guard cleanTask.tagList.isEmpty, cleanItem.tagList.isEmpty else { return }
            try await api.archiveTask(30, workspaceId: workspaceID)
            var taskQuery = TaskSearchOptions()
            taskQuery.query = task.title; taskQuery.includeArchived = true
            let archivedTasks = try await api.getTasks(options: taskQuery, workspaceId: workspaceID)
            let archivedTask = try XCTUnwrap(archivedTasks.first { $0.id == 30 })
            XCTAssertNotNil(archivedTask.archivedAt)
            XCTAssertTrue(archivedTask.tagList.isEmpty)
            print("LIVE_APPLE_TAG_CLEANUP exact tag38 removed; task30 archive verified; listItem20 retained pending separate deletion approval; canceled native draft remained unsaved")
        } else {
            print("LIVE_APPLE_TAG_DELETION exact tag38 removed; scalar task30/listItem20 reconciled; rows retained for native refresh checks")
        }
    }

    /// Writes only newly created, uniquely named Development fixtures. Retained
    /// afterward for native UI/restart checks; no existing task/tag is edited.
    func testLiveTagMetadataCreateMoveRename() async throws {
        guard ProcessInfo.processInfo.environment["KT_LIVE_TAG_WRITES"] == "1" else {
            throw XCTSkip("Unique Development tag fixtures require explicit write opt-in")
        }
        let (_, _, api) = try await context()
        let workspaces = try await api.getWorkspaceDiscoveryPage(query: "", archive: .active, page: BoardPageRequest())
        let workspace = try XCTUnwrap(workspaces.items.first { $0.name == "My Workspace" })
        let boards = try await api.getBoardDiscoveryPage(workspaceID: workspace.id, query: "", archive: .active, page: BoardPageRequest())
        let board = try XCTUnwrap(boards.items.first { $0.name == "yyryryr" })
        let columns = try await api.getBoardColumnPage(boardId: board.id, query: nil, page: BoardPageRequest(), workspaceId: workspace.id)
        let source = try XCTUnwrap(columns.items.first { !$0.isArchive && !$0.isCompleted && ($0.maxTaskLimit == 0 || $0.taskCount < $0.maxTaskLimit) })
        let destination = try XCTUnwrap(columns.items.first { $0.id != source.id && !$0.isArchive && !$0.isCompleted && ($0.maxTaskLimit == 0 || $0.taskCount < $0.maxTaskLimit) })
        var options = TaskSearchOptions(); options.query = "KT Apple tag metadata QA 2026-10-15"
        let prior = try await api.getTasks(options: options, workspaceId: workspace.id).first {
            $0.description == "Disposable Apple tag display metadata acceptance 2026-10-15; no customer content."
        }
        let suffix = prior.map { String($0.title.suffix(6)) } ?? String(UUID().uuidString.prefix(6))
        let name = "KT Apple Tag 20261015-\(suffix)"
        let existingTags = try await api.getEditorTagPage(workspaceID: workspace.id, query: name, page: BoardPageRequest())
        var tag: TaskTag
        if let existing = existingTags.items.first(where: { $0.name == name || $0.name == name + " Renamed" }) {
            tag = existing
        } else {
            tag = try await api.saveEditorTag(TaskTag(id: 0, workspaceId: workspace.id, name: name,
                colorHex: "#8000FF"), workspaceID: workspace.id)
        }
        XCTAssertGreaterThan(tag.id, 0)
        var draft = KanbanTask.blank(boardId: board.id, columnName: source.name)
        draft.workspaceId = workspace.id
        draft.title = "KT Apple tag metadata QA 2026-10-15 \(suffix)"
        draft.description = "Disposable Apple tag display metadata acceptance 2026-10-15; no customer content."
        draft.tags = tag.name; draft.priority = "High"; draft.colorKey = "High"
        draft.dueAt = Calendar.current.date(byAdding: .day, value: 1, to: Date())
        var saved: KanbanTask
        if let prior { saved = prior } else { saved = try await api.saveTask(draft, workspaceId: workspace.id) }
        XCTAssertGreaterThan(saved.id, 0)
        XCTAssertEqual(saved.tagDisplay?.first?.colorHex, tag.colorHex, "Save acknowledgement must already contain display metadata")
        for column in [destination, source, destination] {
            let revision = try await api.getBoardColumnPage(boardId: board.id, query: nil, page: BoardPageRequest(), workspaceId: workspace.id)
            let result = try await api.moveTask(taskId: saved.id,
                request: MoveTaskRequest(category: column.name, beforeTaskId: nil, afterTaskId: nil,
                    clientMoveId: UUID().uuidString, collectionVersion: revision.collectionVersion,
                    effectiveColumnId: column.id), workspaceId: workspace.id)
            XCTAssertEqual(result.task.tagDisplay?.first?.colorHex, tag.colorHex)
            XCTAssertEqual(result.task.tags, tag.name)
            saved = result.task
        }
        if !tag.name.hasSuffix(" Renamed") { tag.name += " Renamed" }
        tag.colorHex = "#FEA362"
        tag = try await api.saveEditorTag(tag, workspaceID: workspace.id)
        let reopened = try await api.getTaskMetadata(taskId: saved.id, workspaceId: workspace.id)
        XCTAssertEqual(reopened.tagList, [tag.name])
        XCTAssertEqual(reopened.tagDisplay?.first?.colorHex, tag.colorHex)
        let lists = try await api.getHostedListPage(workspaceID: workspace.id, query: "", page: BoardPageRequest())
        let list = try XCTUnwrap(lists.items.first)
        var item = TaskListItem.blank(listId: list.id)
        item.workspaceId = workspace.id; item.title = "KT Apple tagged list QA \(suffix)"
        item.notes = "Disposable Apple tag display metadata acceptance 2026-10-15; no customer content."
        item.tags = tag.name; item.dueAt = draft.dueAt
        let savedItem = try await api.saveListItem(listId: list.id, item: item, workspaceId: workspace.id)
        XCTAssertEqual(savedItem.tagDisplay?.first?.colorHex, tag.colorHex)
        print("LIVE_APPLE_TAG_FIXTURE task=\(saved.id) tag=\(tag.id) listItem=\(savedItem.id) suffix=\(suffix) save/three-moves/rename/recolor/list-save passed; fixtures retained for native checks")
    }

    /// Candidate-only, bounded reads. Never rotates the application's session.
    func testLiveTagDisplayMetadataReadOnly() async throws {
        let (configuration, auth, api) = try await context()
        var request = URLRequest(url: configuration.apiBaseURL.appendingPathComponent("api/v1/paging/capabilities"))
        for (name, value) in try await auth.authenticationHeaders() { request.setValue(value, forHTTPHeaderField: name) }
        let (data, response) = try await URLSession.shared.data(for: request)
        XCTAssertEqual((response as? HTTPURLResponse)?.statusCode, 200)
        let capabilities = try JSONDecoder().decode(AgendaPagingCapabilities.self, from: data)
        try capabilities.validate()
        XCTAssertTrue(capabilities.collections.contains("tag-display-metadata-v1"), "Matching candidate backend is required")
        let workspaces = try await api.getWorkspaceDiscoveryPage(query: "", archive: .active, page: BoardPageRequest())
        let workspace = try XCTUnwrap(workspaces.items.first { $0.name == "My Workspace" })
        let boards = try await api.getBoardDiscoveryPage(workspaceID: workspace.id, query: "", archive: .active, page: BoardPageRequest())
        let board = try XCTUnwrap(boards.items.first { $0.name == "yyryryr" })
        let columns = try await api.getEditorColumnPage(workspaceID: workspace.id, boardID: board.id, query: "", page: BoardPageRequest())
        var taggedTasks: [KanbanTask] = []
        for column in columns.items.prefix(8) {
            let page = try await api.getBoardTaskPage(boardId: board.id, effectiveColumnId: column.id,
                query: nil, page: BoardPageRequest(), workspaceId: workspace.id)
            for task in page.items where !task.tagList.isEmpty {
                XCTAssertNotNil(task.tagDisplay, "Board rows must be render-ready")
                XCTAssertEqual(Set(task.tagDisplay?.map(\.rawName) ?? []), Set(task.tagList))
                XCTAssertTrue(task.tagDisplay?.allSatisfy { $0.workspaceId == workspace.id } == true)
                taggedTasks.append(task)
            }
        }
        XCTAssertFalse(taggedTasks.isEmpty, "Candidate needs at least one tagged task")
        let fixture = try XCTUnwrap(taggedTasks.first { $0.title == "Tag metadata acceptance 2026-10-15" })
        print("LIVE_TAG_FIXTURE id=\(fixture.id) tags=\(fixture.tagList) display=\(fixture.tagDisplay?.map { "\($0.rawName):\($0.colorHex ?? "unresolved")" } ?? [])")
        XCTAssertTrue(fixture.tagDisplay?.contains { $0.rawName == "TagDisplayAcceptance" && $0.colorHex != nil } == true)
        let metadata = try await api.getTaskMetadata(taskId: fixture.id, workspaceId: workspace.id)
        XCTAssertEqual(metadata.tagDisplay, fixture.tagDisplay)
        let catalog = try await api.getEditorTagPage(workspaceID: workspace.id, query: "TagDisplayAcceptance", page: BoardPageRequest())
        let persistedTag = try XCTUnwrap(catalog.items.first { $0.name == "TagDisplayAcceptance" })
        for _ in 0..<3 {
            let repeated = try await api.getTaskMetadata(taskId: fixture.id, workspaceId: workspace.id)
            XCTAssertEqual(repeated.tagDisplay?.first { $0.rawName == persistedTag.name }?.colorHex, persistedTag.colorHex,
                "Render-ready metadata must consistently match the persisted catalog")
        }
        var home = HomePageQuery(scope: .current, workspaceID: workspace.id, asOf: Date(), timeZoneID: TimeZone.current.identifier)
        let summary = try await api.getHomeAgendaSummary(home)
        home.collectionVersion = summary.collectionVersion
        for section in HomeTaskSection.allCases {
            let page = try await api.getHomeTaskPage(section: section, query: home, page: BoardPageRequest())
            for row in page.items where !row.tagList.isEmpty { XCTAssertNotNil(row.tagDisplay) }
        }
        let lists = try await api.getHostedListPage(workspaceID: workspace.id, query: "", page: BoardPageRequest())
        var coloredListRows = 0
        for list in lists.items.prefix(4) {
            let page = try await api.getHostedListItemPage(query: HostedListQuery(workspaceID: workspace.id, listID: list.id,
                showCompleted: true), page: BoardPageRequest())
            XCTAssertNotNil(page.tagDisplay)
            for row in page.items where !row.tagList.isEmpty {
                XCTAssertNotNil(row.tagDisplay)
                XCTAssertEqual(Set(row.tagDisplay?.map(\.rawName) ?? []), Set(row.tagList))
                coloredListRows += 1
            }
        }
        let due = try XCTUnwrap(fixture.displayDueDate())
        let date = CalendarPageQuery.dayKey(due)
        let end = CalendarPageQuery.dayKey(try XCTUnwrap(Calendar.current.date(byAdding: .day, value: 1, to: due)))
        var calendar = CalendarPageQuery(scope: .current, workspaceID: workspace.id, fromDate: date,
            toDate: end, timeZoneID: TimeZone.current.identifier)
        calendar.collectionVersion = try await api.getCalendarDaysSummary(calendar).collectionVersion
        let day = try await api.getCalendarDayTaskPage(calendar, date: date, page: BoardPageRequest())
        XCTAssertEqual(day.items.first { $0.id == fixture.id }?.tagDisplay, fixture.tagDisplay)
        var plate = MyPlatePageQuery(scope: .current, workspaceID: workspace.id, asOf: Date(), timeZoneID: TimeZone.current.identifier)
        plate.collectionVersion = try await api.getMyPlateSummary(plate).collectionVersion
        let groups = try await api.getMyPlateGroupPage(plate, page: MyPlateGroupRequest())
        for group in groups.items.prefix(5) {
            let page = try await api.getMyPlateGroupTaskPage(plate, groupKey: group.key, page: BoardPageRequest())
            for row in page.items where !row.tagList.isEmpty { XCTAssertNotNil(row.tagDisplay) }
        }
        let query = try SchedulerPageQuery(scope: .current, workspaceID: workspace.id, selectedDate: due, mode: .day)
        // Exercise the real bounded status polling/rebase owner, not a second
        // implementation that incorrectly treats a queued projection as ready.
        let schedule = SchedulerAgendaViewport()
        defer { schedule.close() }
        await schedule.refresh(api: api, query: query, accountIdentity: "live-tag-metadata", revision: 1)
        XCTAssertNil(schedule.errorMessage)
        let scheduled = try XCTUnwrap(schedule.window)
        XCTAssertTrue(scheduled.items.contains { $0.taskId == fixture.id })
        for row in scheduled.items where !TagFormatting.split(row.tags).isEmpty { XCTAssertNotNil(row.tagDisplay) }
        _ = try await api.getBillingOverview(refresh: false)
        print("LIVE_TAG_METADATA capability verified; board/metadata/Today/Lists/Calendar/MyPlate/Scheduler/Billing reads passed; taggedTasks=\(taggedTasks.count) taggedListRows=\(coloredListRows); no writes or display-selection calls")
    }

    #if os(macOS)
    /// In-process native layout acceptance, not proof of pointer-resize gestures.
    /// Owns only its new window; the user's existing app/window is not resized.
    func testLiveMacTaskEditorAtIntermediateNativeWindowWidths() async throws {
        guard ProcessInfo.processInfo.environment["KT_LIVE_NATIVE_WINDOW_WIDTHS"] == "1" else {
            throw XCTSkip("Native window acceptance requires an explicit opt-in")
        }
        let (configuration, auth, api) = try await context()
        let task = try await api.getTaskMetadata(taskId: 2505, workspaceId: 1)
        XCTAssertEqual(task.title, "KT Attachment QA 2026-10-05")
        XCTAssertTrue(task.description?.contains("Disposable Apple attachment acceptance") == true)
        let store = WorkspaceStore(configuration: configuration)
        store.authService = auth
        store.api = api
        store.isSignedIn = true
        store.hasCompletedAuthRestore = true
        store.workspaces = try await api.getWorkspaces()
        store.selectedWorkspaceId = 1
        let billing = BillingStore(configuration: configuration)
        billing.apply(overview: try await api.getBillingOverview(refresh: false))
        XCTAssertEqual(billing.workspaceAccess, .allowed)
        let validated = await store.revalidateHostedWorkspaceAccess(
            for: billing.workspaceAccessRefreshRevision)
        XCTAssertTrue(validated, "Real workspace bootstrap must finish before layout acceptance")
        XCTAssertTrue(store.hostedWorkspaceAccessResolution(
            billingIsEnabled: billing.isEnabled, billingAccess: billing.workspaceAccess,
            billingIssue: billing.billingAvailabilityIssue,
            billingRevision: billing.workspaceAccessRefreshRevision).permitsWorkspaceOperations)
        let subscription = SubscriptionPresentationCoordinator()
        let root = Color.clear
            .sheet(isPresented: Binding(
                get: { store.isTaskEditorPresented },
                set: { if !$0 { store.closeTaskEditor() } }
            )) {
                TaskEditorView(presentationMode: .edit(taskID: task.id))
                    .ktAdaptiveSheetSizing(minimumWidth: 660, idealWidth: 760,
                        maximumWidth: 920, minimumHeight: 680, idealHeight: 780,
                        maximumHeight: 900)
            }
            .environment(store)
            .environment(billing)
            .environment(subscription)
        let window = NSWindow(contentRect: NSRect(x: 120, y: 120, width: 800, height: 740),
            styleMask: [.titled, .closable, .resizable], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.title = "KT native window width acceptance"
        window.contentViewController = NSHostingController(rootView: root)
        defer {
            store.closeTaskEditor()
            if let sheet = window.attachedSheet { window.endSheet(sheet) }
            window.close()
        }
        window.makeKeyAndOrderFront(nil)
        await store.openTask(task)
        XCTAssertEqual(store.selectedTask?.id, task.id)
        XCTAssertNil(store.selectedTaskWorkspaceData?.errorMessage)
        for _ in 0..<100 where window.attachedSheet == nil {
            try await Task.sleep(for: .milliseconds(50))
        }
        let sheet = try XCTUnwrap(window.attachedSheet, "Actual native sheet must be presented")
        for width: CGFloat in [800, 950, 1100] {
            window.setFrame(NSRect(x: 120, y: 120, width: width, height: 780), display: true)
            try await Task.sleep(for: .milliseconds(300))
            window.contentView?.layoutSubtreeIfNeeded()
            sheet.contentView?.layoutSubtreeIfNeeded()
            XCTAssertEqual(window.frame.width, width, accuracy: 1)
            XCTAssertLessThanOrEqual(sheet.frame.width, window.frame.width)
            XCTAssertEqual(store.selectedTask?.id, task.id)
            print("LIVE_MAC_NATIVE_WIDTH parent=\(Int(width)) sheet=\(Int(sheet.frame.width)) no save")
            // Native CUA inspects the actual sheet during this optional pause.
            // Geometry assertions alone do not prove individual control visibility.
            if ProcessInfo.processInfo.environment["KT_LIVE_NATIVE_WINDOW_OBSERVE"] == "1" {
                try await Task.sleep(for: .seconds(30))
            }
        }
    }
    #endif

    /// Read-only receipt for a native process kill while a real response is held.
    func testLiveNativeInterruptionReceipt() async throws {
        guard let mode = ProcessInfo.processInfo.environment["KT_LIVE_INTERRUPTION_RECEIPT"],
              ["baseline", "save", "upload", "restored"].contains(mode) else {
            throw XCTSkip("Native interruption receipt requires an explicit marked-fixture opt-in")
        }
        let (_, _, api) = try await context()
        let workspaces = try await api.getWorkspaces()
        let workspace = try XCTUnwrap(workspaces.first { $0.name == "My Workspace" })
        let task = try await api.getTaskMetadata(taskId: 2506, workspaceId: workspace.id)
        XCTAssertEqual(task.title, "KT boundary QA 2026-10-05 C")
        let original = "Disposable Apple unloaded-column and DST acceptance; no customer content."
        let held = original + "\nNative cold-save receipt QA 2026-10-06."
        XCTAssertEqual(task.description, mode == "save" || mode == "upload" ? held : original)
        XCTAssertEqual(task.category, "QA Column 055")
        XCTAssertNil(task.dueAt)
        let steps = try await api.getSteps(taskId: task.id, workspaceId: workspace.id)
        XCTAssertEqual(steps.map(\.title), ["Preserve boundary checklist"])
        var query = TaskSearchOptions(); query.query = task.title; query.includeArchived = true
        let matches = try await api.getTasks(options: query, workspaceId: workspace.id)
        XCTAssertEqual(matches.filter { $0.title == task.title }.map(\.id), [task.id])
        let attachmentTask = try await api.getTaskMetadata(taskId: 2505, workspaceId: workspace.id)
        XCTAssertEqual(attachmentTask.title, "KT Attachment QA 2026-10-05")
        XCTAssertTrue(attachmentTask.description?.contains("Disposable Apple attachment acceptance") == true)
        let name = "KT-native-cold-upload-QA-2026-10-06.txt"
        var items: [TaskAttachment] = []
        var cursor: String?
        for _ in 0..<10 {
            let page = try await api.getAttachmentPage(workspaceID: workspace.id, taskID: attachmentTask.id,
                page: BoardPageRequest(pageSize: 50, cursor: cursor))
            items += page.items; cursor = page.nextCursor
            if cursor == nil { break }
        }
        XCTAssertNil(cursor, "Receipt inventory must remain bounded")
        let found = items.filter { $0.displayName == name }
        XCTAssertEqual(found.count, mode == "upload" || mode == "restored" ? 1 : 0)
        if let file = found.first {
            XCTAssertTrue(file.isActive)
            let link = try await api.getAttachmentDownloadLink(taskId: attachmentTask.id,
                attachmentId: file.id, workspaceId: workspace.id)
            let (data, response) = try await URLSession.shared.data(from: link.downloadUrl)
            XCTAssertEqual((response as? HTTPURLResponse)?.statusCode, 200)
            XCTAssertEqual(data, Data("Disposable native cold-upload acceptance 2026-10-06. No customer content.\n".utf8))
        }
        print("LIVE_NATIVE_INTERRUPTION_RECEIPT mode=\(mode) exact-single task/checklist, attachmentMatches=\(found.count); read-only")
    }

    func testLiveUnloadedColumnPickerMoveAndDSTInstants() async throws {
        guard ProcessInfo.processInfo.environment["KT_LIVE_PAGING_WRITES"] == "1" else {
            throw XCTSkip("Named Development boundary fixture requires explicit opt-in")
        }
        let (configuration, auth, api) = try await context()
        let workspaces = try await api.getWorkspaces()
        let workspace = try XCTUnwrap(workspaces.first { $0.name == "My Workspace" })
        let boards = try await api.getBoardDiscoveryPage(workspaceID: workspace.id,
            query: "KT Apple columns QA 2026-10-02", archive: .active, page: BoardPageRequest())
        let board = try XCTUnwrap(boards.items.first {
            $0.name == "KT Apple columns QA 2026-10-02" && $0.metadata?.notes?.contains("Disposable") == true
        })
        let title = "KT boundary QA 2026-10-05 C"
        let marker = "Disposable Apple unloaded-column and DST acceptance; no customer content."
        let initial = try await api.getConfiguredColumnPage(boardId: board.id,
            page: BoardPageRequest(pageSize: 5), workspaceId: workspace.id)
        let source = try XCTUnwrap(initial.items.first { $0.columnName == "Backlog" })
        let targetCatalog = try await api.getEditorColumnPage(workspaceID: workspace.id,
            boardID: board.id, query: "QA Column 055", page: BoardPageRequest())
        let target = try XCTUnwrap(targetCatalog.items.first { $0.columnName == "QA Column 055" })
        XCTAssertFalse(initial.items.contains { $0.id == target.id })
        var inventoryQuery = TaskSearchOptions()
        inventoryQuery.query = title; inventoryQuery.boardId = board.id; inventoryQuery.includeArchived = true
        let inventory = try await api.getTasks(options: inventoryQuery, workspaceId: workspace.id)
        if ProcessInfo.processInfo.environment["KT_LIVE_BOUNDARY_RECEIPT_ONLY"] == "1" {
            let matching = inventory.filter { $0.title == title }
            XCTAssertEqual(matching.count, 1, "Native restore must not duplicate the owned task")
            let row = try XCTUnwrap(matching.first)
            let receipt = try await api.getTaskMetadata(taskId: row.id, workspaceId: workspace.id)
            XCTAssertEqual(receipt.description, marker)
            XCTAssertEqual(receipt.category, target.columnName)
            XCTAssertNil(receipt.dueAt)
            let steps = try await api.getSteps(taskId: row.id, workspaceId: workspace.id)
            XCTAssertEqual(steps.map(\.title), ["Preserve boundary checklist"])
            print("LIVE_BOUNDARY_RECEIPT exact-single task=\(row.id), original055 restored, actual checklist retained, due nil; read-only")
            return
        }
        // Never automatically replay an ambiguous create from an earlier attempt.
        guard inventory.allSatisfy({ $0.title != title }) else {
            throw XCTSkip("This uniquely named fixture already exists; inspect its receipt before rerunning")
        }
        var draft = KanbanTask.blank(boardId: board.id, columnName: source.columnName)
        draft.title = title; draft.description = marker; draft.dueAt = nil
        let created = try await api.saveTask(draft, workspaceId: workspace.id)
        print("LIVE_BOUNDARY created task=\(created.id); retained for native checks, never auto-deleted")
        let step = try await api.saveStep(TaskStep(id: 0, taskId: created.id,
            title: "Preserve boundary checklist", isComplete: false, position: 0), workspaceId: workspace.id)
        var owned = try await api.getTaskMetadata(taskId: created.id, workspaceId: workspace.id)
        guard owned.title == title, owned.description == marker else {
            return XCTFail("Only the exact owned Development fixture may be changed")
        }
        owned.steps = try await api.getSteps(taskId: owned.id, workspaceId: workspace.id)
        let store = WorkspaceStore(configuration: configuration, deletionRecoveryAccountLoader: { _ in nil })
        store.authService = auth; store.api = api; store.isSignedIn = true
        store.workspaces = [workspace]; store.selectedWorkspaceId = workspace.id; store.tasks = [owned]
        let picker = ConfiguredColumnWindow(read: { request in
            try await api.getConfiguredColumnPage(boardId: board.id,
                page: BoardPageRequest(pageSize: request.pageSize, anchorID: target.id), workspaceId: workspace.id)
        }, mutate: { _, _ in throw CancellationError() })
        await picker.refresh()
        let destination = try XCTUnwrap(picker.items.first { $0.id == target.id })
        let moved = await store.moveTask(owned, to: destination, from: picker)
        XCTAssertTrue(moved, "The catalog fallback must move to a column absent from the board's initial page")
        let confirmed = try await api.getTaskMetadata(taskId: owned.id, workspaceId: workspace.id)
        XCTAssertEqual(confirmed.category, target.columnName)
        XCTAssertEqual(store.tasks.first?.steps?.map(\.id), [step.id])
        let movedSteps = try await api.getSteps(taskId: owned.id, workspaceId: workspace.id)
        XCTAssertEqual(movedSteps.map(\.id), [step.id])
        picker.close()

        // Two distinct instants in Detroit's repeated 01:30 hour must not collapse.
        let formatter = ISO8601DateFormatter()
        let first = try XCTUnwrap(formatter.date(from: "2026-11-01T05:30:00Z"))
        let second = try XCTUnwrap(formatter.date(from: "2026-11-01T06:30:00Z"))
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = try XCTUnwrap(TimeZone(identifier: "America/Detroit"))
        XCTAssertEqual(calendar.component(.hour, from: first), 1)
        XCTAssertEqual(calendar.component(.hour, from: second), 1)
        for instant in [first, second] {
            var edit = try await api.getTaskMetadata(taskId: owned.id, workspaceId: workspace.id)
            guard edit.title == title, edit.description == marker else { return XCTFail("Fixture ownership changed") }
            edit.dueAt = instant
            _ = try await api.saveTask(edit, workspaceId: workspace.id)
            let receipt = try await api.getTaskMetadata(taskId: owned.id, workspaceId: workspace.id)
            XCTAssertEqual(try XCTUnwrap(receipt.dueAt).timeIntervalSince1970, instant.timeIntervalSince1970, accuracy: 0.001)
        }
        var final = try await api.getTaskMetadata(taskId: owned.id, workspaceId: workspace.id)
        guard final.title == title, final.description == marker else { return XCTFail("Fixture ownership changed") }
        final.dueAt = nil
        _ = try await api.saveTask(final, workspaceId: workspace.id)
        let cleared = try await api.getTaskMetadata(taskId: owned.id, workspaceId: workspace.id)
        XCTAssertNil(cleared.dueAt)
        let finalSteps = try await api.getSteps(taskId: owned.id, workspaceId: workspace.id)
        XCTAssertEqual(finalSteps.map(\.id), [step.id])
        print("LIVE_BOUNDARY unloaded-column move/checklist and both DST fold instants passed; due date restored nil")
    }

    func testLiveColdBoardReceipt() async throws {
        guard let expected = ProcessInfo.processInfo.environment["KT_LIVE_COLD_BOARD_EXPECTED"].flatMap(Int.init),
              expected == 0 || expected == 1 else {
            throw XCTSkip("Requires separately controlled native cold-board operation")
        }
        let (_, _, api) = try await context()
        let name = "KT cold-board QA 2026-10-05 A"
        let page = try await api.getBoardDiscoveryPage(workspaceID: 1, query: name,
            archive: .all, page: BoardPageRequest())
        XCTAssertNil(page.nextCursor, "Exact disposable-name inventory must be bounded")
        let matching = page.items.filter { $0.name == name }
        XCTAssertEqual(matching.count, expected, "Do not replay an ambiguous board create")
        print("LIVE_COLD_BOARD exact-name count=\(matching.count), expected=\(expected)")
    }
    func testLivePrepareConversationCatalogFixture() async throws {
        guard ProcessInfo.processInfo.environment["KT_LIVE_PAGING_WRITES"] == "1" else {
            throw XCTSkip("Named Development conversation fixtures require explicit opt-in")
        }
        let (_, _, api) = try await context()
        let billing = try await api.getBillingOverview(refresh: true)
        guard billing.aiCredits?.aiEnabled == true else { throw XCTSkip("Genuine Personal required") }
        let prefix = "KT QA history 2026-10-05 "
        var knownNames: Set<String> = []
        var cursor: String?
        for _ in 0..<10 {
            let page = try await api.getAiConversationPage(workspaceID: 1, page: AiHistoryPageRequest(cursor: cursor))
            knownNames.formUnion(page.items.map(\.title))
            cursor = page.nextCursor
            if cursor == nil { break }
        }
        guard cursor == nil else { return XCTFail("QA history inventory exceeded read budget") }
        for index in 1...65 {
            let title = prefix + String(format: "%03d", index)
            if knownNames.contains(title) { continue }
            try Task.checkCancellation()
            try await Task.sleep(for: .seconds(2))
            // Stop on any ambiguous failure. Never replay a create blindly.
            let receipt = try await api.createAiHistoryConversation(workspaceID: 1,
                request: CreateAiConversationRequest(boardId: nil, title: title), admission: {})
            XCTAssertEqual(receipt.title, title)
            XCTAssertTrue(receipt.messages.isEmpty)
            knownNames.insert(title)
        }
        let after = try await api.getBillingOverview(refresh: true)
        XCTAssertEqual(after.aiCredits?.totalRemaining, billing.aiCredits?.totalRemaining,
            "Empty catalog preparation must not call the model or debit credits")
        print("LIVE_HISTORY_FIXTURE65 retained empty named conversations; no model/debit")
    }

    func testLiveLargeConversationCatalogAnchors() async throws {
        let (_, _, api) = try await context()
        let first = try await api.getAiConversationPage(workspaceID: 1, page: AiHistoryPageRequest())
        guard (first.totalCount ?? 0) > 65 else { throw XCTSkip("Named live history fixture is not populated") }
        XCTAssertEqual(first.items.count, 50)
        let next = try await api.getAiConversationPage(workspaceID: 1,
            page: AiHistoryPageRequest(cursor: try XCTUnwrap(first.nextCursor)))
        // Continuations may omit the initial authoritative total.
        if let count = next.totalCount { XCTAssertEqual(first.totalCount, count) }
        XCTAssertTrue(Set(first.items.map(\.id)).isDisjoint(with: Set(next.items.map(\.id))))
        let boundary = try XCTUnwrap(next.items.first)
        let reverse = try await api.getAiConversationPage(workspaceID: 1,
            page: AiHistoryPageRequest(beforeID: boundary.id))
        XCTAssertEqual(reverse.items.map(\.id), first.items.map(\.id))
        let original = try XCTUnwrap(next.items.first { $0.title.hasPrefix("KT cold-send QA 2026-10-05 B.") })
        let anchored = try await api.getAiConversationPage(workspaceID: 1,
            page: AiHistoryPageRequest(anchorID: original.id))
        XCTAssertEqual(anchored.items.first?.id, original.id)
        let messages = try await api.getAiMessagePage(workspaceID: 1, conversationID: original.id, page: AiHistoryPageRequest())
        XCTAssertEqual(messages.items.filter { $0.role == .user }.count, 1)
        XCTAssertEqual(messages.items.filter { $0.role == .assistant }.count, 1)
        print("LIVE_HISTORY_PAGING total=\(first.totalCount ?? 0) first50/next/reverse/off-page original exchange passed; transcript is small, not many-message qualification")
    }
    func testLiveColdKoraSingleReceipt() async throws {
        guard let baseline = ProcessInfo.processInfo.environment["KT_LIVE_COLD_KORA_BASELINE"].flatMap(Int.init) else {
            throw XCTSkip("Cold-debit proof requires the separately observed pre-send balance")
        }
        let (_, _, api) = try await context()
        let marker = "KT cold-send QA 2026-10-05 B."
        var found: [AiConversationMessage] = []
        for _ in 0..<12 {
            var cursor: String?
            for _ in 0..<10 {
                let history = try await api.getAiConversationPage(workspaceID: 1, page: AiHistoryPageRequest(cursor: cursor))
                if let conversation = history.items.first(where: { $0.title.hasPrefix(marker) }) {
                    found = try await api.getAiMessagePage(workspaceID: 1,
                        conversationID: conversation.id, page: AiHistoryPageRequest()).items
                    break
                }
                cursor = history.nextCursor
                if cursor == nil { break }
            }
            if found.contains(where: { $0.role == .assistant }) { break }
            try await Task.sleep(for: .seconds(5))
        }
        let requests = found.filter { $0.role == .user && $0.content.hasPrefix(marker) }
        XCTAssertEqual(requests.count, 1, "Cold exchange must be present exactly once")
        let replies = found.filter { $0.role == .assistant }
        XCTAssertEqual(replies.count, 1, "Relaunch must not replay the model submission")
        let charged = try XCTUnwrap(replies.first?.chargedCredits)
        XCTAssertGreaterThan(charged, 0)
        let clientKey = try XCTUnwrap(requests.first?.clientMessageId)
        XCTAssertFalse(clientKey.isEmpty)
        let billing = try await api.getBillingOverview(refresh: true)
        // Supply the observed baseline explicitly, never assume it for later runs.
        XCTAssertEqual(billing.aiCredits?.totalRemaining, baseline - charged)
        print("LIVE_COLD_KORA one request/one reply charged=\(charged) remaining=\(billing.aiCredits?.totalRemaining ?? -1); no POST replay")
    }
    /// Bounded, repeatable, named Development-only fixtures. Never delete data
    /// or repeat an ambiguous write in this run. No model calls/credit debits.
    func testLivePrepareSecondaryCollectionFixtures() async throws {
        guard ProcessInfo.processInfo.environment["KT_LIVE_PAGING_WRITES"] == "1" else {
            throw XCTSkip("Disposable secondary fixtures require explicit opt-in")
        }
        let (_, _, api) = try await context()
        let billing = try await api.getBillingOverview(refresh: true)
        guard billing.aiCredits?.aiEnabled == true else {
            throw XCTSkip("Actual Personal access is required; no entitlement bypass")
        }
        let workspaces = try await api.getWorkspaceDiscoveryPage(query: "", archive: .active, page: BoardPageRequest())
        let workspace = try XCTUnwrap(workspaces.items.first { $0.name == "My Workspace" })
        let task = try await api.getTaskMetadata(taskId: 2505, workspaceId: workspace.id)
        guard task.title == "KT Attachment QA 2026-10-05",
              task.description == "Disposable Apple attachment acceptance 2026-10-05; no customer content." else {
            return XCTFail("The exact marked attachment fixture must still be owned")
        }
        var attachmentNames: Set<String> = []
        var cursor: String?
        for _ in 0..<10 {
            let page = try await api.getAttachmentPage(workspaceID: workspace.id, taskID: task.id,
                page: BoardPageRequest(cursor: cursor))
            attachmentNames.formUnion(page.items.filter(\.isActive).map(\.displayName))
            cursor = page.nextCursor
            if cursor == nil { break }
        }
        guard cursor == nil else { return XCTFail("Fixture inventory exceeded its bounded read budget") }
        let payload = Data("Disposable Apple paging QA. No customer content.\n".utf8)
        let file = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".txt")
        try payload.write(to: file, options: .atomic)
        defer { try? FileManager.default.removeItem(at: file) }
        for index in 2...65 {
            try Task.checkCancellation()
            let name = String(format: "KT-Apple-attachment-QA-2026-10-05-%03d.txt", index)
            if attachmentNames.contains(name) { continue }
            // Fixture preparation is deliberately slower than customer uploads.
            // Stop on 429; never disable the limiter or replay rejected writes.
            try await Task.sleep(for: .seconds(3))
            let upload = try await api.createAttachmentUpload(taskId: task.id,
                request: CreateAttachmentUploadRequest(fileName: name, contentType: "text/plain",
                    sizeBytes: Int64(payload.count), sha256: nil,
                    clientUploadId: String(format: "kt-apple-paging-20261005-%03d", index)), workspaceId: workspace.id)
            if !upload.attachment.isActive {
                let transfer: AttachmentTransferResult
                do {
                    transfer = try await AttachmentTransferClient().upload(
                        source: AttachmentUploadSource(fileURL: file, fileName: name, contentType: "text/plain",
                            sizeBytes: Int64(payload.count)), session: upload, progress: { _ in })
                } catch {
                    return XCTFail("QA transfer failed; retain its pending receipt and do not print signed URLs")
                }
                let receipt = try await api.completeAttachmentUpload(taskId: task.id, attachmentId: upload.attachment.id,
                    request: CompleteAttachmentUploadRequest(sha256: nil, eTag: transfer.eTag,
                        sizeBytes: transfer.sizeBytes), workspaceId: workspace.id)
                XCTAssertTrue(receipt.isActive)
            }
            attachmentNames.insert(name)
            if index.isMultiple(of: 10) { print("LIVE_SECONDARY_ATTACHMENT_PROGRESS through=\(index)") }
        }
        let tagPrefix = "KT QA paging 2026-10-05 Tag "
        var tagNames: Set<String> = []
        cursor = nil
        for _ in 0..<10 {
            let page = try await api.getEditorTagPage(workspaceID: workspace.id, query: tagPrefix,
                page: BoardPageRequest(cursor: cursor))
            tagNames.formUnion(page.items.map(\.name)); cursor = page.nextCursor
            if cursor == nil { break }
        }
        guard cursor == nil else { return XCTFail("Tag fixture inventory exceeded its bounded read budget") }
        for index in 1...65 {
            try Task.checkCancellation()
            let name = tagPrefix + String(format: "%03d", index)
            if tagNames.contains(name) { continue }
            try await Task.sleep(for: .seconds(2))
            let saved = try await api.saveEditorTag(TaskTag(id: 0, workspaceId: workspace.id,
                name: name, normalizedName: nil, colorHex: "#0C66E4", createdAt: nil, updatedAt: nil),
                workspaceID: workspace.id)
            XCTAssertEqual(saved.name, name); tagNames.insert(name)
        }
        print("LIVE_SECONDARY_FIXTURES task=\(task.id) attachmentNames=\(attachmentNames.count) qaTags=\(tagNames.count); retained, no model/deletion")
    }

    func testLiveSecondaryCollectionForwardReverseAndRefresh() async throws {
        let (_, _, api) = try await context()
        let workspaceID = 1, taskID = 2505
        let task = try await api.getTaskMetadata(taskId: taskID, workspaceId: workspaceID)
        guard task.title == "KT Attachment QA 2026-10-05",
              task.description == "Disposable Apple attachment acceptance 2026-10-05; no customer content." else {
            return XCTFail("Only the exact marked fixture may qualify attachment paging")
        }
        let attachments = TaskAttachmentCatalogViewport()
        await attachments.load(context: "live:\(workspaceID):\(taskID)", read: { page in
            try await api.getAttachmentPage(workspaceID: workspaceID, taskID: taskID, page: page)
        })
        guard (attachments.totalCount ?? 0) >= 65 else {
            throw XCTSkip("Populate the explicitly approved secondary fixtures first")
        }
        XCTAssertEqual(attachments.items.count, 50)
        let firstIDs = attachments.items.map(\.id)
        await attachments.next()
        XCTAssertNil(attachments.errorMessage)
        XCTAssertEqual(attachments.items.count, attachments.totalCount)
        XCTAssertEqual(Set(attachments.items.map(\.id)).count, attachments.items.count)
        let offPageID = try XCTUnwrap(attachments.items.dropFirst(50).first?.id)
        let reverse = try await api.getAttachmentPage(workspaceID: workspaceID, taskID: taskID,
            page: BoardPageRequest(beforeID: offPageID))
        XCTAssertEqual(reverse.items.map(\.id), firstIDs)
        attachments.setVisible(offPageID, visible: true)
        attachments.pin(offPageID, active: true)
        await attachments.refresh()
        XCTAssertNil(attachments.errorMessage)
        XCTAssertEqual(attachments.window?.restorationID, offPageID)
        XCTAssertTrue(attachments.items.contains { $0.id == offPageID })
        attachments.close()

        let tags = TaskEditorTagCatalogViewport()
        tags.configure(api: api, workspaceID: workspaceID, ownerIdentity: "live-qa",
            initialNames: "KT QA paging 2026-10-05 Tag 065", didMutate: {})
        let loadedTags = await tags.loadCatalog(query: "KT QA paging 2026-10-05 Tag ")
        XCTAssertTrue(loadedTags)
        let window = try XCTUnwrap(tags.catalog.window)
        XCTAssertEqual(window.totalCount, 65)
        let firstTagIDs = window.items.map(\.id)
        await tags.continueCatalog(previous: false)
        XCTAssertEqual(window.items.count, 65)
        XCTAssertEqual(Set(window.items.map(\.id)).count, 65)
        let oldTagID = try XCTUnwrap(window.items.dropFirst(50).first?.id)
        let previous = try await api.getEditorTagPage(workspaceID: workspaceID,
            query: "KT QA paging 2026-10-05 Tag ", page: BoardPageRequest(beforeID: oldTagID))
        XCTAssertEqual(previous.items.map(\.id), firstTagIDs)
        let searchedTags = await tags.loadCatalog(query: "KT QA paging 2026-10-05 Tag 065")
        XCTAssertTrue(searchedTags)
        XCTAssertEqual(tags.catalog.window?.totalCount, 1)
        XCTAssertEqual(tags.catalog.window?.items.first?.name, "KT QA paging 2026-10-05 Tag 065")
        tags.close()
        print("LIVE_SECONDARY_PAGING attachments65 tags65 forward/reverse/refresh and off-page tag search passed")
    }

    /// One read-only diagnostic request. Retain only allowlisted correlation
    /// metadata, never authentication headers or an unrestricted response body.
    func testLiveDevelopmentBillingProblemDiagnostics() async throws {
        // One 60-second read needs less headroom than a multi-page acceptance run.
        let (configuration, auth, _) = try await context(minimumTokenLifetime: 90)
        var components = try XCTUnwrap(URLComponents(
            url: configuration.apiBaseURL.appendingPathComponent("api/v1/billing/overview"),
            resolvingAgainstBaseURL: false))
        let refresh = ProcessInfo.processInfo.environment["KT_LIVE_BILLING_REFRESH"] != "false"
        components.queryItems = refresh ? [URLQueryItem(name: "refresh", value: "true")] : nil
        var request = URLRequest(url: try XCTUnwrap(components.url))
        request.timeoutInterval = 60
        for (name, value) in try await auth.authenticationHeaders() {
            request.setValue(value, forHTTPHeaderField: name)
        }
        let began = Date()
        var diagnostics: [String] = []
        func record(_ line: String) { diagnostics.append(line); print(line) }
        defer {
            let attachment = XCTAttachment(string: diagnostics.joined(separator: "\n"))
            attachment.name = "Sanitized Development Billing response"
            attachment.lifetime = .keepAlways
            add(attachment)
        }
        let (data, response) = try await URLSession.shared.data(for: request)
        let http = try XCTUnwrap(response as? HTTPURLResponse)
        record("LIVE_BILLING_DIAGNOSTIC time=\(ISO8601DateFormatter().string(from: Date())) refresh=\(refresh) status=\(http.statusCode) seconds=\(Date().timeIntervalSince(began))")
        for name in ["Content-Type", "Date", "traceparent", "Request-Id", "X-Request-Id",
                     "X-Correlation-Id", "X-Trace-Id", "X-Billing-Trace-Id", "X-Billing-Request-Id"] {
            if let value = http.value(forHTTPHeaderField: name) {
                // These fields contain IDs/media types, not arbitrary headers.
                let safe = value.range(of: #"^[A-Za-z0-9:;.,+=/ _|\-]+$"#, options: .regularExpression) != nil
                record("LIVE_BILLING_DIAGNOSTIC header.\(name)=\(safe ? String(value.prefix(200)) : "[redacted unexpected format]")")
            }
        }
        guard !(200..<300).contains(http.statusCode) else { return }
        guard let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            record("LIVE_BILLING_DIAGNOSTIC structuredProblem=false; body not exported")
            XCTFail("Development Billing diagnostic captured HTTP \(http.statusCode)")
            return
        }
        let fields = ["type", "code", "title", "detail", "status", "traceId", "requestId",
                      "correlationId", "billingTraceId", "billingRequestId", "upstreamTraceId", "upstreamRequestId"]
        var containers: [(String, [String: Any])] = [("body", object)]
        for name in ["extensions", "billing", "upstream"] {
            if let nested = object[name] as? [String: Any] { containers.append(("body.\(name)", nested)) }
        }
        for (path, container) in containers {
            for name in fields {
                guard let value = container[name] else { continue }
                let safe: String
                if let value = value as? String {
                    safe = APIError.redactedDebugBody(APIError.sanitizeMessage(value))
                } else if let value = value as? Int {
                    safe = String(value)
                } else { continue }
                record("LIVE_BILLING_DIAGNOSTIC \(path).\(name)=\(safe)")
            }
        }
        // A captured failure is diagnostic evidence, not a readiness pass.
        XCTFail("Development Billing diagnostic captured HTTP \(http.statusCode)")
    }

    func testLiveDevelopmentBillingReadiness() async throws {
        let (_, _, api) = try await context()
        let overview: BillingOverview
        do {
            overview = try await api.getBillingOverview(refresh: true)
        } catch let error as APIError {
            // Preserve exact status/contract evidence without dumping a raw
            // response body or authentication material into test diagnostics.
            XCTFail("Development Billing readiness HTTP \(error.statusCode.map(String.init) ?? "unknown"), code \(error.problemCode ?? "unspecified")")
            return
        }
        print("LIVE_DEV_BILLING planCodes=\(overview.plans.map(\.planCode).sorted()) "
            + "currentPlan=\(overview.entitlements?.planCode ?? "none") "
            + "subscriptionStatus=\(overview.status?.subscriptionStatus ?? "none") "
            + "aiEnabled=\(overview.aiCredits?.aiEnabled == true) "
            + "remainingCredits=\(overview.aiCredits?.totalRemaining ?? 0)")
        guard overview.status?.subscriptionStatus != "disabled" else {
            throw XCTSkip("Development backend Billing is disabled; genuine Personal checkout/credit accounting remains blocked")
        }
        let personal = try XCTUnwrap(overview.plans.first { $0.planCode == "personal_monthly" },
            "Development Billing must expose its Personal catalog before checkout or paid acceptance")
        XCTAssertEqual(personal.monthlyCredits, 250)
        print("LIVE_DEV_BILLING personalCheckoutAvailable=\(personal.checkoutAvailable == true)")
    }

    func testLiveDisposableAttachmentUploadAndDownload() async throws {
        guard ProcessInfo.processInfo.environment["KT_LIVE_PAGING_WRITES"] == "1" else {
            throw XCTSkip("Disposable Development attachment writes require explicit opt-in")
        }
        let (_, _, api) = try await context()
        let workspaces = try await api.getWorkspaceDiscoveryPage(query: "", archive: .active,
            page: BoardPageRequest(pageSize: 50))
        let workspace = try XCTUnwrap(workspaces.items.first { $0.name == "My Workspace" })
        // Use owned metadata, not the sparse task projection. Leave the earlier
        // Watch fixture untouched if its user-editable marker has changed.
        let boards = try await api.getBoardDiscoveryPage(workspaceID: workspace.id,
            query: "Local UX scroll", archive: .active, page: BoardPageRequest())
        let board = try XCTUnwrap(boards.items.first {
            $0.name == "Local UX scroll - 500 per column" && $0.metadata?.notes?.contains("Disposable") == true
        })
        let columns = try await api.getEditorColumnPage(workspaceID: workspace.id,
            boardID: board.id, query: "", page: BoardPageRequest())
        let column = try XCTUnwrap(columns.items.first { $0.columnName == "Backlog" })
        let title = "KT Attachment QA 2026-10-05"
        let marker = "Disposable Apple attachment acceptance 2026-10-05; no customer content."
        let candidates = try await api.getBoardTaskPage(boardId: board.id,
            effectiveColumnId: column.id, query: title, page: BoardPageRequest(), workspaceId: workspace.id)
        let task: KanbanTask
        if let existing = candidates.items.first(where: { $0.title == title }) {
            task = try await api.getTaskMetadata(taskId: existing.id, workspaceId: workspace.id)
        } else {
            var draft = KanbanTask.blank(boardId: board.id, columnName: column.columnName)
            draft.title = title
            draft.description = marker
            let created = try await api.saveTask(draft, workspaceId: workspace.id)
            task = try await api.getTaskMetadata(taskId: created.id, workspaceId: workspace.id)
        }
        guard task.title == title, task.description == marker else {
            return XCTFail("Only the exact owned disposable fixture may receive QA attachments")
        }
        print("LIVE_ATTACHMENT owned task=\(task.id); earlier Watch fixture untouched")
        // A default rerun is idempotent. The final acceptance pass may opt into
        // one fresh harmless transfer, rather than counting an old receipt as
        // proof that today's upload path works.
        let freshTransfer = ProcessInfo.processInfo.environment["KT_LIVE_ATTACHMENT_FRESH"] == "1"
        let uploadIdentity = freshTransfer ? UUID().uuidString.lowercased() : "kt-apple-attachment-qa-20261004-001"
        let name = freshTransfer ? "KT-final-attachment-QA-\(uploadIdentity).txt" : "KT-Apple-attachment-QA-2026-10-04-001.txt"
        let payload = Data("Disposable Apple attachment acceptance. No customer content.\n".utf8)
        let file = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".txt")
        try payload.write(to: file, options: .atomic)
        defer { try? FileManager.default.removeItem(at: file) }
        // The owned original may be beyond page one after scale fixtures.
        // Inventory bounded pages before deciding whether a write is needed.
        var existingItems: [TaskAttachment] = []
        var inventoryCursor: String?
        for _ in 0..<10 {
            let page = try await api.getAttachmentPage(workspaceID: workspace.id, taskID: task.id,
                page: BoardPageRequest(pageSize: 50, cursor: inventoryCursor))
            existingItems.append(contentsOf: page.items)
            inventoryCursor = page.nextCursor
            if inventoryCursor == nil { break }
        }
        guard inventoryCursor == nil else { return XCTFail("Owned attachment inventory exceeded its read budget") }
        let saved: TaskAttachment
        if let active = existingItems.first(where: { $0.displayName == name && $0.isActive }) {
            saved = active
        } else {
            let upload: AttachmentUploadSession
            do {
                upload = try await api.createAttachmentUpload(taskId: task.id,
                    request: CreateAttachmentUploadRequest(fileName: name, contentType: "text/plain",
                        sizeBytes: Int64(payload.count), sha256: nil,
                        clientUploadId: uploadIdentity), workspaceId: workspace.id)
            } catch let error as APIError {
                return XCTFail("Development upload create failed HTTP \(error.statusCode ?? -1); inspect backend logs, not raw provider payloads")
            }
            if upload.attachment.isActive {
                saved = upload.attachment
            } else {
                let transfer: AttachmentTransferResult
                do {
                    transfer = try await AttachmentTransferClient().upload(
                        source: AttachmentUploadSource(fileURL: file, fileName: name,
                            contentType: "text/plain", sizeBytes: Int64(payload.count)),
                        session: upload, progress: { _ in })
                } catch {
                    return XCTFail("Development blob transfer failed; retain pending receipt, never log signed transfer URLs")
                }
                saved = try await api.completeAttachmentUpload(taskId: task.id,
                    attachmentId: upload.attachment.id,
                    request: CompleteAttachmentUploadRequest(sha256: nil, eTag: transfer.eTag,
                        sizeBytes: transfer.sizeBytes), workspaceId: workspace.id)
            }
        }
        XCTAssertTrue(saved.isActive)
        XCTAssertEqual(saved.sizeBytes, Int64(payload.count))
        var refreshedItems: [TaskAttachment] = []
        inventoryCursor = nil
        for _ in 0..<10 {
            let page = try await api.getAttachmentPage(workspaceID: workspace.id, taskID: task.id,
                page: BoardPageRequest(pageSize: 50, cursor: inventoryCursor))
            refreshedItems.append(contentsOf: page.items)
            inventoryCursor = page.nextCursor
            if inventoryCursor == nil { break }
        }
        guard inventoryCursor == nil else { return XCTFail("Owned attachment verification exceeded its read budget") }
        XCTAssertEqual(refreshedItems.filter { $0.displayName == name }.count, 1)
        XCTAssertTrue(refreshedItems.contains { $0.id == saved.id })
        let link = try await api.getAttachmentDownloadLink(taskId: task.id,
            attachmentId: saved.id, workspaceId: workspace.id)
        let downloaded: Data
        let response: URLResponse
        do { (downloaded, response) = try await URLSession.shared.data(from: link.downloadUrl) }
        catch { return XCTFail("Development blob download failed; never log the signed URL") }
        XCTAssertEqual((response as? HTTPURLResponse)?.statusCode, 200)
        XCTAssertEqual(downloaded, payload)
        print("LIVE_ATTACHMENT freshTransfer=\(freshTransfer) ACK/paged reopen/download byte identity passed; retained owned attachment=\(saved.id)")
    }

    func context(minimumTokenLifetime: TimeInterval = 180) async throws -> (AppConfiguration, LiveReadOnlyAuth, KanbanAPIClient) {
        guard ProcessInfo.processInfo.environment["KT_LIVE_PAGING"] == "1" else {
            throw XCTSkip("Opt-in live Development acceptance only")
        }
        let configuration = AppConfiguration.current
        guard configuration.apiBaseURL.host == "example.ngrok.invalid",
              configuration.apiBaseURL.scheme == "https" else {
            throw XCTSkip("Live acceptance is restricted to the local ngrok Development API")
        }
        // The hosted app owns refresh-token rotation. A second live auth service
        // would race that owner and could invalidate its newly rotated session.
        // Read only an already-restored access token; never refresh or write it.
        try await Task.sleep(for: .seconds(5))
        let host = try XCTUnwrap(configuration.apiBaseURL.host)
        guard !UserDefaults.standard.bool(forKey: "KanbanTasker.KanbanSessionInvalidated.KanbanTasker.KanbanSession.\(host)") else {
            throw XCTSkip("The app must restore its approved session first")
        }
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: "KanbanTasker.KanbanSession",
            kSecAttrAccount as String: host,
            kSecReturnData as String: true,
            kSecMatchLimit as String: kSecMatchLimitOne
        ]
        var item: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &item)
        guard status == errSecSuccess, let data = item as? Data else {
            throw XCTSkip("Sign into the isolated Development simulator first")
        }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601WithFallback
        let session = try decoder.decode(KanbanAuthSession.self, from: data)
        guard session.user.preferredEmail.lowercased() == "approved-user@example.invalid" else {
            throw XCTSkip("Sign into the isolated Development simulator with the approved account")
        }
        guard session.accessTokenExpiresAt > Date().addingTimeInterval(minimumTokenLifetime) else {
            throw XCTSkip("The app-owned access token is near expiry; let the app restore it before rerunning")
        }
        let auth = LiveReadOnlyAuth(user: session.user, token: session.accessToken,
                                    expiresAt: session.accessTokenExpiresAt)
        return (configuration, auth, KanbanAPIClient(baseURL: configuration.apiBaseURL, authService: auth))
    }

    /// Exercises the actual new projections, not legacy complete snapshots.
    /// Read-only and restricted by context() to the approved Development account.
    func testLiveIntegratedPagedConsumers() async throws {
        let (_, _, api) = try await context()
        let workspaces = try await api.getWorkspaceDiscoveryPage(query: "", archive: .active,
            page: BoardPageRequest(pageSize: 50))
        let workspace = try XCTUnwrap(workspaces.items.first { $0.name == "My Workspace" },
            "The populated acceptance fixture belongs to My Workspace, not the first discovery row")
        XCTAssertLessThanOrEqual(workspaces.items.count, 50)
        let boards = try await api.getBoardDiscoveryPage(workspaceID: workspace.id, query: "",
            archive: .active, page: BoardPageRequest(pageSize: 50))
        XCTAssertLessThanOrEqual(boards.items.count, 50)
        let board = try XCTUnwrap(boards.items.first { $0.name == "Local UX scroll - 500 per column" })
        XCTAssertGreaterThan(board.taskCount, 2_000)
        let columns = try await api.getEditorColumnPage(workspaceID: workspace.id, boardID: board.id,
            query: "", page: BoardPageRequest(pageSize: 50))
        XCTAssertLessThanOrEqual(columns.items.count, 50)
        _ = try await api.getEditorBoardPage(workspaceID: workspace.id, query: "",
            page: BoardPageRequest(pageSize: 50))
        _ = try await api.getEditorListPage(workspaceID: workspace.id, query: "",
            page: BoardPageRequest(pageSize: 50))
        _ = try await api.getEditorTagPage(workspaceID: workspace.id, query: "",
            page: BoardPageRequest(pageSize: 50))
        let taskCount = try await api.getWorkspaceTaskCount(workspaceID: workspace.id)
        XCTAssertGreaterThan(taskCount, 2_000)
        var home = HomePageQuery(scope: .current, workspaceID: workspace.id, asOf: Date(),
            timeZoneID: TimeZone.current.identifier)
        let summary = try await api.getHomeAgendaSummary(home)
        home.collectionVersion = summary.collectionVersion
        for section in HomeTaskSection.allCases {
            let page = try await api.getHomeTaskPage(section: section, query: home,
                page: BoardPageRequest(pageSize: 50))
            XCTAssertEqual(page.totalCount, summary.homeCounts.count(for: section))
            XCTAssertLessThanOrEqual(page.items.count, 50)
        }
        let homeLists = try await api.getHomeListItemPage(query: home, page: BoardPageRequest(pageSize: 50))
        XCTAssertEqual(homeLists.totalCount, summary.homeCounts.listItemsDueTodayCount)
        let from = Calendar.current.startOfDay(for: home.asOf)
        let to = try XCTUnwrap(Calendar.current.date(byAdding: .day, value: 7, to: from))
        var calendar = CalendarPageQuery(scope: .current, workspaceID: workspace.id,
            fromDate: CalendarPageQuery.dayKey(from), toDate: CalendarPageQuery.dayKey(to),
            timeZoneID: home.timeZoneID)
        let days = try await api.getCalendarDaysSummary(calendar)
        calendar.collectionVersion = days.collectionVersion
        let day = try await api.getCalendarDayTaskPage(calendar, date: calendar.fromDate,
            page: BoardPageRequest(pageSize: 50))
        XCTAssertEqual(day.totalCount, days.count(on: calendar.fromDate))
        let lists = try await api.getHostedListPage(workspaceID: workspace.id, query: "",
            page: BoardPageRequest(pageSize: 50))
        for list in lists.items.prefix(1) {
            let page = try await api.getHostedListItemPage(query: HostedListQuery(workspaceID: workspace.id,
                listID: list.id, showCompleted: true), page: BoardPageRequest(pageSize: 50))
            XCTAssertEqual(page.totalCount, list.itemCount)
        }
        var checklistTask: KanbanTask?
        for column in columns.items {
            let checklist = try await api.getBoardTaskPage(boardId: board.id, effectiveColumnId: column.id,
                query: "KT Apple paging QA 2026-10-02 F5410B", page: BoardPageRequest(pageSize: 50),
                workspaceId: workspace.id)
            if let task = checklist.items.first { checklistTask = task; break }
        }
        let task = try XCTUnwrap(checklistTask)
        let steps = try await api.getStepPage(workspaceID: workspace.id, taskID: task.id,
            page: BoardPageRequest(pageSize: 50))
        XCTAssertEqual(steps.totalCount, 2)
        XCTAssertEqual(Set(steps.items.map(\.title)), ["Preserve completed step", "Preserve pending step"])
        let attachments = try await api.getAttachmentPage(workspaceID: workspace.id, taskID: task.id,
            page: BoardPageRequest(pageSize: 50))
        XCTAssertLessThanOrEqual(attachments.items.count, 50)
        print("LIVE_INTEGRATED_PAGED_READS completed: discovery, editor catalogs, counts, Home, Calendar, Lists, checklist, attachments")
    }

    func testLiveSchedulerPopulatedProjectionAndDays() async throws {
        let (_, _, api) = try await context()
        let workspaces = try await api.getWorkspaceDiscoveryPage(query: "", archive: .active,
            page: BoardPageRequest(pageSize: 50))
        let workspace = try XCTUnwrap(workspaces.items.first { $0.name == "My Workspace" })
        let fixture = try await populatedAgendaFixture(api, workspaceID: workspace.id)
        let fixtureDate = try XCTUnwrap(fixture.displayDueDate())
        let query = try SchedulerPageQuery(scope: .current, workspaceID: workspace.id,
            selectedDate: fixtureDate, mode: .week)
        var result = try await api.getSchedulePage(query, page: BoardPageRequest(pageSize: 50),
            projectionID: nil, collectionVersion: nil)
        let deadline = Date().addingTimeInterval(60)
        for _ in 0..<30 {
            guard case .preparing(let preparation, let delay) = result else { break }
            try Task.checkCancellation()
            guard delay.isFinite, Date().addingTimeInterval(max(1, delay)) <= deadline else {
                return XCTFail("Schedule preparation exceeded the bounded live probe")
            }
            try await Task.sleep(for: .seconds(max(1, delay)))
            result = try await api.getSchedulePage(query, page: BoardPageRequest(pageSize: 50),
                projectionID: preparation.projectionId, collectionVersion: nil)
        }
        guard case .ready(let page) = result else { return XCTFail("Schedule preparation did not complete within the bounded live probe") }
        XCTAssertLessThanOrEqual(page.items.count, 50)
        XCTAssertTrue(page.items.contains { $0.title == "KT Integrated Watch QA 2026-10-04" })
        let raw: SchedulerDaysSummary = try await api.readOwnedResponse(
            "api/v1/agenda/schedule/projections/\(page.projectionId.uuidString.lowercased())/days",
            query: [URLQueryItem(name: "fromDate", value: query.fromDate),
                    URLQueryItem(name: "toDate", value: query.toDate),
                    URLQueryItem(name: "timeZoneId", value: query.timeZoneID)],
            requiredCapabilities: ["schedule-days"])
        // Only structural diagnostics; never export credentials or task payloads.
        print("LIVE_SCHEDULE_DAYS rows=\(raw.days.count) zero=\(raw.days.filter { $0.totalCount == 0 }.count) negative=\(raw.days.filter { $0.totalCount < 0 }.count) outside=\(raw.days.filter { $0.date < query.fromDate || $0.date >= query.toDate }.count) projectionMatches=\(raw.projectionId == page.projectionId) versionMatches=\(raw.collectionVersion == page.collectionVersion)")
        let days = try await api.getScheduleDays(query, projectionID: page.projectionId)
        XCTAssertEqual(days.collectionVersion, page.collectionVersion)
        XCTAssertGreaterThan(days.count(on: CalendarPageQuery.dayKey(fixtureDate)), 0)
    }

    /// Read back the approved fixtures through each canonical consumer. This
    /// never creates data and must not mistake an empty response for coverage.
    func testLivePopulatedAgendaListAndWatchConsumers() async throws {
        let (_, _, api) = try await context()
        let workspaces = try await api.getWorkspaceDiscoveryPage(query: "", archive: .active,
            page: BoardPageRequest(pageSize: 50))
        let workspace = try XCTUnwrap(workspaces.items.first { $0.name == "My Workspace" })
        let savedFixture = try await populatedAgendaFixture(api, workspaceID: workspace.id)
        // Existing disposable fixtures must remain useful after their creation day.
        // Query their persisted due date, never rewrite dates just to make Today green.
        var home = HomePageQuery(scope: .current, workspaceID: workspace.id,
            asOf: try XCTUnwrap(savedFixture.dueAt),
            timeZoneID: TimeZone.current.identifier)
        let summary = try await api.getHomeAgendaSummary(home)
        XCTAssertTrue(summary.homeCounts.isValid)
        XCTAssertGreaterThan(summary.homeCounts.listItemsDueTodayCount, 50)
        home.collectionVersion = summary.collectionVersion
        let due = try await api.getHomeTaskPage(section: .dueToday, query: home,
            page: BoardPageRequest(pageSize: 50))
        let fixture = try XCTUnwrap(due.items.first { $0.title == "KT Integrated Watch QA 2026-10-04" })
        XCTAssertEqual(due.totalCount, summary.homeCounts.dueTodayCount)
        let firstLists = try await api.getHomeListItemPage(query: home, page: BoardPageRequest(pageSize: 50))
        XCTAssertEqual(firstLists.totalCount, summary.homeCounts.listItemsDueTodayCount)
        let secondLists = try await api.getHomeListItemPage(query: home,
            page: BoardPageRequest(pageSize: 50, cursor: try XCTUnwrap(firstLists.nextCursor)))
        XCTAssertEqual(secondLists.collectionVersion, firstLists.collectionVersion)
        let listIDs = firstLists.items.map(\.id) + secondLists.items.map(\.id)
        XCTAssertEqual(Set(listIDs).count, listIDs.count)
        XCTAssertEqual(listIDs.count, summary.homeCounts.listItemsDueTodayCount)
        XCTAssertNil(secondLists.nextCursor)

        let day = CalendarPageQuery.dayKey(home.asOf)
        let nextDay = CalendarPageQuery.dayKey(try XCTUnwrap(
            Calendar.current.date(byAdding: .day, value: 1, to: home.asOf)))
        var calendar = CalendarPageQuery(scope: .current, workspaceID: workspace.id,
            fromDate: day, toDate: nextDay, timeZoneID: home.timeZoneID)
        let days = try await api.getCalendarDaysSummary(calendar)
        calendar.collectionVersion = days.collectionVersion
        let tasks = try await api.getCalendarDayTaskPage(calendar, date: day,
            page: BoardPageRequest(pageSize: 50))
        XCTAssertEqual(tasks.totalCount, days.count(on: day))
        XCTAssertTrue(tasks.items.contains { $0.id == fixture.id })

        let widget = try await api.getWidgetAgendaPage(WidgetAgendaQuery(scope: .current,
            workspaceID: workspace.id, asOf: home.asOf, timeZoneID: home.timeZoneID))
        XCTAssertLessThanOrEqual(widget.items.count, 20)
        XCTAssertGreaterThanOrEqual(try XCTUnwrap(widget.totalCount), widget.items.count)
        XCTAssertTrue(widget.items.contains { $0.id == fixture.id })
        let firstSteps = try await api.getStepPage(workspaceID: workspace.id, taskID: fixture.id,
            page: BoardPageRequest(pageSize: 50))
        let lastSteps = try await api.getStepPage(workspaceID: workspace.id, taskID: fixture.id,
            page: BoardPageRequest(pageSize: 50, cursor: try XCTUnwrap(firstSteps.nextCursor)))
        XCTAssertEqual(firstSteps.totalCount, 65)
        // Continuations may omit the count; the owned first page supplies it.
        if let count = lastSteps.totalCount { XCTAssertEqual(count, 65) }
        XCTAssertEqual(firstSteps.collectionVersion, lastSteps.collectionVersion)
        XCTAssertEqual(Set((firstSteps.items + lastSteps.items).map(\.id)).count, 65)
        XCTAssertTrue(lastSteps.items.contains { $0.title == "KT Watch QA step 065" })
        XCTAssertNil(lastSteps.nextCursor)
        print("LIVE_POPULATED_CONSUMERS Today/Calendar/widget agree; list continuation and all65 steps validated read-only")
    }

    private func populatedAgendaFixture(_ api: KanbanAPIClient, workspaceID: Int) async throws -> KanbanTask {
        let title = "KT Integrated Watch QA 2026-10-04"
        let tasks = try await api.getTasks(options: TaskSearchOptions(query: title), workspaceId: workspaceID)
        let match = try XCTUnwrap(tasks.first { $0.title == title }, "Persisted disposable agenda task is required")
        let task = try await api.getTaskMetadata(taskId: match.id, workspaceId: workspaceID)
        XCTAssertTrue(task.description?.hasPrefix("Disposable Apple integrated paging acceptance 2026-10-04;") == true)
        return task
    }

    func testLiveScheduledWidgetProfile() async throws {
        let (_, _, api) = try await context()
        let page = try await api.getWorkspaceDiscoveryPage(query: "", archive: .active,
            page: BoardPageRequest(pageSize: 50))
        let workspace = try XCTUnwrap(page.items.first)
        let widget = try await api.getWidgetAgendaPage(WidgetAgendaQuery(scope: .current,
            workspaceID: workspace.id, asOf: Date(), timeZoneID: TimeZone.current.identifier))
        XCTAssertLessThanOrEqual(widget.items.count, 20)
        XCTAssertGreaterThanOrEqual(try XCTUnwrap(widget.totalCount), widget.items.count)
    }

    func testLiveRequiredIntegratedCapabilities() async throws {
        let (configuration, auth, _) = try await context()
        var request = URLRequest(url: configuration.apiBaseURL.appendingPathComponent("api/v1/paging/capabilities"))
        for (name, value) in try await auth.authenticationHeaders() { request.setValue(value, forHTTPHeaderField: name) }
        let (data, response) = try await URLSession.shared.data(for: request)
        XCTAssertEqual((response as? HTTPURLResponse)?.statusCode, 200)
        let capability = try JSONDecoder().decode(AgendaPagingCapabilities.self, from: data)
        try capability.validate()
        let required = ["agenda-scheduled-widget", "ai-conversation-anchors",
            "ai-conversation-before-anchors", "ai-message-anchors", "ai-message-before-anchors"]
        let missing = required.filter { !capability.collections.contains($0) }.sorted()
        XCTAssertTrue(missing.isEmpty, "Matching Development backend required; missing capabilities: \(missing.joined(separator: ", "))")
    }

    /// Read existing history only: no model calls, credits, conversation creation
    /// or deletion. An empty/plan-gated account does not qualify populated history.
    func testLiveKoraHistoryAnchorsAndContext() async throws {
        let (_, _, api) = try await context()
        let workspaces = try await api.getWorkspaceDiscoveryPage(query: "", archive: .active,
            page: BoardPageRequest(pageSize: 50))
        let workspace = try XCTUnwrap(workspaces.items.first { $0.name == "My Workspace" },
            "The saved QA conversations belong to My Workspace")
        let conversations: CollectionPageResponse<AiConversationSummary>
        do {
            conversations = try await api.getAiConversationPage(workspaceID: workspace.id,
                page: AiHistoryPageRequest())
        } catch let error as APIError where error.statusCode == 402 {
            throw XCTSkip("Populated live Kora acceptance requires an eligible account; no entitlement bypass")
        }
        XCTAssertLessThanOrEqual(conversations.items.count, 50)
        XCTAssertGreaterThanOrEqual(try XCTUnwrap(conversations.totalCount), conversations.items.count)
        guard let selected = conversations.items.last else {
            throw XCTSkip("No saved Kora conversations: populated history/anchors remain unverified")
        }
        let anchored = try await api.getAiConversationPage(workspaceID: workspace.id,
            page: AiHistoryPageRequest(anchorID: selected.id,
                collectionVersion: conversations.collectionVersion))
        XCTAssertEqual(anchored.items.first?.id, selected.id)
        XCTAssertEqual(anchored.isAnchoredWindow, true)
        XCTAssertEqual(anchored.totalCount, conversations.totalCount)
        let newer = try await api.getAiConversationPage(workspaceID: workspace.id,
            page: AiHistoryPageRequest(beforeID: selected.id,
                collectionVersion: conversations.collectionVersion))
        XCTAssertEqual(newer.items.map(\.id), conversations.items.dropLast().map(\.id))
        var messageAnchors = 0
        for conversation in conversations.items.prefix(2) {
            let summary = try await api.getAiConversationSummary(workspaceID: workspace.id,
                conversationID: conversation.id)
            XCTAssertEqual(summary.id, conversation.id)
            let messages = try await api.getAiMessagePage(workspaceID: workspace.id,
                conversationID: conversation.id, page: AiHistoryPageRequest())
            XCTAssertLessThanOrEqual(messages.items.count, 50)
            XCTAssertGreaterThanOrEqual(try XCTUnwrap(messages.totalCount), messages.items.count)
            let quote = try await api.getAiQuoteContext(workspaceID: workspace.id,
                conversationID: conversation.id)
            XCTAssertLessThanOrEqual(quote.messages.count, 80)
            if let message = messages.items.last {
                let anchoredMessages = try await api.getAiMessagePage(workspaceID: workspace.id,
                    conversationID: conversation.id,
                    page: AiHistoryPageRequest(anchorID: message.id,
                        collectionVersion: messages.collectionVersion))
                XCTAssertEqual(anchoredMessages.items.first?.id, message.id)
                XCTAssertEqual(anchoredMessages.isAnchoredWindow, true)
                XCTAssertEqual(anchoredMessages.totalCount, messages.totalCount)
                let newerMessages = try await api.getAiMessagePage(workspaceID: workspace.id,
                    conversationID: conversation.id,
                    page: AiHistoryPageRequest(beforeID: message.id,
                        collectionVersion: messages.collectionVersion))
                XCTAssertEqual(newerMessages.items.map(\.id), messages.items.dropLast().map(\.id))
                messageAnchors += 1
            }
        }
        let workspaceContext = try await api.getAiWorkspaceContext(workspaceID: workspace.id, boardID: nil)
        XCTAssertLessThanOrEqual(workspaceContext.tasks.count, 200)
        XCTAssertGreaterThanOrEqual(workspaceContext.activeTaskCount, workspaceContext.tasks.count)
        print("LIVE_KORA_READS conversations=\(conversations.items.count) messageAnchorCases=\(messageAnchors) contextTasks=\(workspaceContext.tasks.count); no model submission")
    }

    /// Idempotent, explicitly opted-in Development fixtures. Keep every accepted
    /// row on failure: ambiguous writes are never replayed or cleaned up blindly.
    func testLivePreparePopulatedListAndWatchFixtures() async throws {
        guard ProcessInfo.processInfo.environment["KT_LIVE_PAGING_WRITES"] == "1" else {
            throw XCTSkip("Disposable Development fixture writes require explicit opt-in")
        }
        let (_, _, api) = try await context()
        let workspaces = try await api.getWorkspaceDiscoveryPage(query: "", archive: .active,
            page: BoardPageRequest(pageSize: 50))
        let workspace = try XCTUnwrap(workspaces.items.first { $0.name == "My Workspace" })
        let marker = "Disposable Apple integrated paging acceptance 2026-10-04; no customer content."
        let listName = "KT Integrated Lists QA 2026-10-04"
        let lists = try await api.getHostedListPage(workspaceID: workspace.id, query: listName,
            page: BoardPageRequest(pageSize: 50))
        let list: TaskList
        if let existing = lists.items.first(where: { $0.name == listName }) {
            list = try XCTUnwrap(existing.metadata)
            XCTAssertEqual(list.notes, marker)
            guard list.notes == marker else { return }
        } else {
            var draft = TaskList.blank
            draft.name = listName
            draft.notes = marker
            list = try await api.saveHostedList(draft, workspaceID: workspace.id)
        }
        var query = HostedListQuery(workspaceID: workspace.id, listID: list.id, showCompleted: true)
        var page = try await api.getHostedListItemPage(query: query, page: BoardPageRequest())
        var names = Set(page.items.map(\.title))
        for _ in 0..<3 {
            guard let cursor = page.nextCursor else { break }
            page = try await api.getHostedListItemPage(query: query,
                page: BoardPageRequest(cursor: cursor))
            names.formUnion(page.items.map(\.title))
        }
        for index in 1...65 {
            let title = String(format: "KT List QA item %03d", index)
            if names.contains(title) { continue }
            var item = TaskListItem.blank(listId: list.id)
            item.title = title
            item.notes = marker
            item.dueAt = Date().addingTimeInterval(3600)
            item.isCompleted = index % 10 == 0
            let saved = try await api.saveListItem(listId: list.id, item: item, workspaceId: workspace.id)
            XCTAssertEqual(saved.title, title)
            names.insert(title)
            try await Task.sleep(for: .seconds(1))
        }
        page = try await api.getHostedListItemPage(query: query, page: BoardPageRequest())
        XCTAssertEqual(page.totalCount, 65)
        XCTAssertEqual(page.items.count, 50)
        let next = try XCTUnwrap(page.nextCursor)
        let second = try await api.getHostedListItemPage(query: query,
            page: BoardPageRequest(cursor: next))
        XCTAssertEqual(second.collectionVersion, page.collectionVersion)
        XCTAssertEqual(second.items.count, 15)
        XCTAssertNil(second.nextCursor)
        let all = page.items + second.items
        XCTAssertEqual(Set(all.map(\.id)).count, 65)
        let tail = try XCTUnwrap(second.items.last)
        query.query = tail.title
        let searched = try await api.getHostedListItemPage(query: query, page: BoardPageRequest())
        XCTAssertEqual(searched.items.map(\.id), [tail.id])

        let boards = try await api.getBoardDiscoveryPage(workspaceID: workspace.id,
            query: "Local UX scroll", archive: .active, page: BoardPageRequest())
        let board = try XCTUnwrap(boards.items.first {
            $0.name == "Local UX scroll - 500 per column" && $0.metadata?.notes?.contains("Disposable") == true
        })
        let columns = try await api.getEditorColumnPage(workspaceID: workspace.id,
            boardID: board.id, query: "", page: BoardPageRequest())
        let title = "KT Integrated Watch QA 2026-10-04"
        var existing: KanbanTask?
        for column in columns.items {
            let tasks = try await api.getBoardTaskPage(boardId: board.id, effectiveColumnId: column.id,
                query: title, page: BoardPageRequest(), workspaceId: workspace.id)
            existing = tasks.items.first { $0.title == title } ?? existing
        }
        let task: KanbanTask
        if let existing {
            XCTAssertEqual(existing.description, marker)
            guard existing.description == marker else { return }
            task = existing
        } else {
            var draft = KanbanTask.blank(boardId: board.id, columnName: "Backlog")
            draft.title = title
            draft.description = marker
            draft.dueAt = Date().addingTimeInterval(7200)
            draft.reminderTime = nil
            draft.reminderOffsetMinutes = nil
            task = try await api.saveTask(draft, workspaceId: workspace.id)
        }
        var steps = try await api.getStepPage(workspaceID: workspace.id, taskID: task.id, page: BoardPageRequest())
        var stepNames = Set(steps.items.map(\.title))
        var revision = steps.collectionVersion
        if let cursor = steps.nextCursor {
            let second = try await api.getStepPage(workspaceID: workspace.id, taskID: task.id,
                page: BoardPageRequest(cursor: cursor))
            XCTAssertEqual(second.collectionVersion, revision)
            stepNames.formUnion(second.items.map(\.title))
        }
        for index in 1...65 {
            let name = String(format: "KT Watch QA step %03d", index)
            if stepNames.contains(name) { continue }
            let receipt = try await api.appendStep(workspaceID: workspace.id, taskID: task.id,
                request: TaskStepAppendRequest(title: name, collectionVersion: revision))
            revision = receipt.collectionVersion
            stepNames.insert(name)
            try await Task.sleep(for: .seconds(1))
        }
        steps = try await api.getStepPage(workspaceID: workspace.id, taskID: task.id, page: BoardPageRequest())
        XCTAssertEqual(steps.totalCount, 65)
        XCTAssertEqual(steps.items.count, 50)
        let stepCursor = try XCTUnwrap(steps.nextCursor)
        let remaining = try await api.getStepPage(workspaceID: workspace.id, taskID: task.id,
            page: BoardPageRequest(cursor: stepCursor))
        XCTAssertEqual(remaining.collectionVersion, steps.collectionVersion)
        XCTAssertEqual(remaining.items.count, 15)
        XCTAssertNil(remaining.nextCursor)
        print("LIVE_POPULATED_FIXTURES list=\(list.id) task=\(task.id) listItems=65 checklistRows=65; retained, no deletion")
    }

    func testLiveCanonicalReadConsumers() async throws {
        let (_, _, api) = try await context()
        // This probe deliberately drains complete compatibility snapshots. Keep
        // it out of the real app's startup burst; do not retry denied responses.
        try await Task.sleep(for: .seconds(60))
        let workspaces = try await api.getWorkspaces()
        XCTAssertFalse(workspaces.isEmpty)
        for workspace in workspaces where workspace.archivedAt == nil {
            try await Task.sleep(for: .seconds(2))
            let boards = try await api.getBoards(workspaceId: workspace.id)
            let tasks = try await api.getTasks(workspaceId: workspace.id)
            print("Live complete task snapshot: workspace=\(workspace.id) tasks=\(tasks.count)")
            XCTAssertEqual(Set(tasks.map(\.id)).count, tasks.count)
            _ = try await api.getTags(workspaceId: workspace.id)
            let lists = try await api.getLists(workspaceId: workspace.id)
            for list in lists {
                _ = try await api.getListItems(listId: list.id, workspaceId: workspace.id)
            }
            for board in boards where board.archivedAt == nil {
                try await Task.sleep(for: .seconds(2))
                _ = try await api.getColumns(boardId: board.id, workspaceId: workspace.id)
                let columns = try await api.getBoardColumnPage(boardId: board.id, query: nil,
                    page: BoardPageRequest(pageSize: 5), workspaceId: workspace.id)
                for column in columns.items {
                    let page = try await api.getBoardTaskPage(boardId: board.id, effectiveColumnId: column.id,
                        query: nil, page: BoardPageRequest(pageSize: 50), workspaceId: workspace.id)
                    XCTAssertLessThanOrEqual(page.items.count, 50)
                    XCTAssertEqual(page.totalCount, column.taskCount)
                }
            }
        }
        _ = try await api.getTodayAgenda(AgendaQuery(scope: .all, date: Date()))
        try await Task.sleep(for: .seconds(60))
        _ = try await api.getMyPlateAgenda(AgendaQuery(scope: .all))
        let start = Calendar.current.startOfDay(for: Date())
        let end = try XCTUnwrap(Calendar.current.date(byAdding: .day, value: 7, to: start))
        _ = try await api.getCalendarAgenda(AgendaQuery(scope: .all, from: start, to: end))
    }

    func testLiveReversibleLargeTaskWindowAndServerSearch() async throws {
        let (_, _, api) = try await context()
        let workspaces = try await api.getWorkspaces()
        let workspace = try XCTUnwrap(workspaces.first {
            $0.name == "My Workspace" && $0.archivedAt == nil
        }, "The populated task fixture belongs to My Workspace")
        let boards = try await api.getBoards(workspaceId: workspace.id)
        let board = try XCTUnwrap(boards.first(where: { $0.name == "Local UX scroll - 500 per column" }))
        let columns = try await api.getBoardColumnPage(boardId: board.id, query: nil,
            page: BoardPageRequest(pageSize: 5), workspaceId: workspace.id)
        let column = try XCTUnwrap(columns.items.first(where: { $0.name == "Backlog" }))
        var taskPageReads = 0
        let window = BoardTaskWindow { request in
            taskPageReads += 1
            return try await api.getBoardTaskPage(boardId: board.id, effectiveColumnId: column.id,
                query: nil, page: request, workspaceId: workspace.id)
        }
        defer { window.close() }
        await window.refresh()
        XCTAssertNil(window.errorMessage)
        guard window.errorMessage == nil else { return }
        XCTAssertGreaterThan(window.totalCount, 300, "Acceptance needs data beyond the retained window")
        var seen = Set(window.items.map(\.id))
        for _ in 0..<30 where window.hasMore {
            window.visibleTaskID = window.items.last?.id
            await window.loadNext()
            XCTAssertNil(window.errorMessage)
            guard window.errorMessage == nil else { return }
            XCTAssertLessThanOrEqual(window.items.count, 300)
            seen.formUnion(window.items.map(\.id))
            try await Task.sleep(for: .milliseconds(600))
        }
        XCTAssertFalse(window.hasMore)
        XCTAssertEqual(seen.count, window.totalCount, "Forward traversal must not skip tasks")
        let forwardReads = taskPageReads
        var reverse = Set(window.items.map(\.id))
        for _ in 0..<30 where window.hasEarlier {
            window.visibleTaskID = window.items.first?.id
            await window.loadPrevious()
            XCTAssertNil(window.errorMessage)
            guard window.errorMessage == nil else { return }
            XCTAssertLessThanOrEqual(window.items.count, 300)
            reverse.formUnion(window.items.map(\.id))
            try await Task.sleep(for: .milliseconds(600))
        }
        XCTAssertFalse(window.hasEarlier)
        XCTAssertEqual(reverse, seen, "Evicted tasks must remain seekable in reverse")
        let result = try await api.getBoardTaskPage(boardId: board.id, effectiveColumnId: column.id,
            query: "Backlog - 450", page: BoardPageRequest(pageSize: 50), workspaceId: workspace.id)
        XCTAssertEqual(result.totalCount, 1)
        XCTAssertEqual(result.items.count, 1)
        XCTAssertTrue(result.items.allSatisfy { $0.title.contains("Backlog - 450") })
        print("Live reversible window passed: \(seen.count) tasks, at most 300 retained, search beyond the first page")
        print("LIVE_PAGING_READ_COUNTS forward=\(forwardReads), reverse=\(taskPageReads - forwardReads), windowTotal=\(taskPageReads), separateSearch=1; real API reads, not native gesture telemetry")
    }

    func testLiveBoundedBoardInventory() async throws {
        let (_, _, api) = try await context()
        let workspaces = try await api.getWorkspaces()
        for workspace in workspaces where workspace.archivedAt == nil {
            let boards = try await api.getBoards(workspaceId: workspace.id)
            for board in boards where board.archivedAt == nil {
                let columns = try await api.getBoardColumnPage(boardId: board.id, query: nil,
                    page: BoardPageRequest(pageSize: 5), workspaceId: workspace.id)
                print("Live bounded inventory: workspace=\(workspace.id) board=\(board.id) columnTotal=\(columns.totalCount ?? -1) taskTotal=\(columns.boardColumnCounts?.matchedTaskCount ?? -1)")
                for column in columns.items.prefix(1) {
                    let tasks = try await api.getBoardTaskPage(boardId: board.id, effectiveColumnId: column.id,
                        query: nil, page: BoardPageRequest(pageSize: 50), workspaceId: workspace.id)
                    print("Live bounded task window: column=\(column.id) loaded=\(tasks.items.count) total=\(tasks.totalCount ?? -1) continuation=\(tasks.nextCursor != nil)")
                    XCTAssertLessThanOrEqual(tasks.items.count, 50)
                }
            }
        }
    }

    func testLiveDisposableManyColumnFixture() async throws {
        guard ProcessInfo.processInfo.environment["KT_LIVE_PAGING_WRITES"] == "1" else {
            throw XCTSkip("Disposable local fixture writes require explicit acceptance opt-in")
        }
        let (_, _, api) = try await context()
        let workspaces = try await api.getWorkspaces()
        let workspace = try XCTUnwrap(workspaces.first { $0.archivedAt == nil })
        let name = "KT Apple columns QA 2026-10-02"
        let marker = "Disposable Apple many-column acceptance; no customer content."
        let boards = try await api.getBoards(workspaceId: workspace.id)
        let board: Board
        if let existing = boards.first(where: { $0.name == name }) {
            guard existing.notes == marker else { throw XCTSkip("Do not modify an unowned board") }
            board = existing
        } else {
            board = try await api.saveBoard(Board(id: 0, workspaceId: workspace.id,
                name: name, notes: marker, description: nil, createdAt: nil,
                archivedAt: nil, tasks: nil), workspaceId: workspace.id)
        }
        print("PAGING_QA_COLUMNS_BOARD id=\(board.id) name=\(board.name)")
        var columns = try await api.getColumns(boardId: board.id, workspaceId: workspace.id)
        let initialPage = try await api.getConfiguredColumnPage(boardId: board.id,
            page: BoardPageRequest(), workspaceId: workspace.id)
        var version = initialPage.collectionVersion
        for index in 1...55 {
            let columnName = String(format: "QA Column %03d", index)
            if columns.contains(where: { $0.columnName == columnName }) { continue }
            try await Task.sleep(for: .seconds(6))
            let column = KanbanColumn(id: 0, boardId: board.id, columnName: columnName,
                position: columns.count, maxTaskLimit: 0, width: 260, colorHex: "#0C66E4",
                isArchive: false, isCompleted: false, isFuture: false)
            let receipt = try await api.writeColumn(ColumnWriteRequest(column: column,
                collectionVersion: version), workspaceId: workspace.id)
            version = receipt.collectionVersion
            let saved = try XCTUnwrap(receipt.column)
            XCTAssertEqual(saved.columnName, columnName)
            columns.append(saved)
            print("PAGING_QA_COLUMNS_CREATED \(columnName)")
        }
        let window = ConfiguredColumnWindow(read: { request in
            try await api.getConfiguredColumnPage(boardId: board.id, page: request, workspaceId: workspace.id)
        }, mutate: { _, _ in
            throw APIError.requestFailed(400, "This acceptance reader does not mutate columns.")
        })
        await window.refresh()
        XCTAssertNil(window.errorMessage)
        XCTAssertEqual(window.items.count, 50)
        XCTAssertTrue(window.hasMore)
        let firstIDs = Set(window.items.map(\.id))
        await window.next()
        XCTAssertNil(window.errorMessage)
        XCTAssertTrue(window.hasEarlier)
        XCTAssertFalse(window.hasMore)
        XCTAssertLessThanOrEqual(window.items.count, 50)
        XCTAssertEqual(firstIDs.union(window.items.map(\.id)).count, columns.count)
        await window.previous()
        XCTAssertNil(window.errorMessage)
        XCTAssertEqual(Set(window.items.map(\.id)), firstIDs)

        var effective = try await api.getBoardColumnPage(boardId: board.id, query: nil,
            page: BoardPageRequest(pageSize: 5), workspaceId: workspace.id)
        var effectiveIDs = Set(effective.items.map(\.id))
        while let cursor = effective.nextCursor {
            try await Task.sleep(for: .seconds(1))
            effective = try await api.getBoardColumnPage(boardId: board.id, query: nil,
                page: BoardPageRequest(pageSize: 5, cursor: cursor), workspaceId: workspace.id)
            XCTAssertLessThanOrEqual(effective.items.count, 5)
            for column in effective.items { XCTAssertTrue(effectiveIDs.insert(column.id).inserted) }
        }
        XCTAssertEqual(effectiveIDs.count, columns.count)
        let currentTasks = try await api.getTasks(workspaceId: workspace.id).filter { $0.boardId == board.id }
        for columnName in ["QA Column 001", "QA Column 055"] {
            let title = "KT column paging task \(columnName)"
            if currentTasks.contains(where: { $0.title == title }) { continue }
            var task = KanbanTask.blank(boardId: board.id, columnName: columnName)
            task.title = title
            task.description = marker
            task.dueAt = nil
            let saved = try await api.saveTask(task, workspaceId: workspace.id)
            _ = try await api.saveStep(TaskStep(id: 0, taskId: saved.id,
                title: "Keep off-page checklist", isComplete: false, position: 0), workspaceId: workspace.id)
            print("PAGING_QA_COLUMNS_TASK id=\(saved.id) column=\(columnName)")
            try await Task.sleep(for: .seconds(2))
        }
        print("PAGING_QA_COLUMNS passed configured/effective forward and reverse; fixture retained for native checks")
    }

    func testLiveOwnedOffPageColumnRenameGuard() async throws {
        guard ProcessInfo.processInfo.environment["KT_LIVE_PAGING_WRITES"] == "1" else {
            throw XCTSkip("Owned Development column write requires explicit acceptance opt-in")
        }
        let (_, _, api) = try await context()
        let workspaces = try await api.getWorkspaces()
        let workspace = try XCTUnwrap(workspaces.first { $0.archivedAt == nil })
        let boards = try await api.getBoards(workspaceId: workspace.id)
        let board = try XCTUnwrap(boards.first {
            $0.name == "KT Apple columns QA 2026-10-02" &&
                $0.notes == "Disposable Apple many-column acceptance; no customer content."
        })
        let first = try await api.getConfiguredColumnPage(boardId: board.id,
            page: BoardPageRequest(), workspaceId: workspace.id)
        let all = try await api.getColumns(boardId: board.id, workspaceId: workspace.id)
        let column = try XCTUnwrap(all.first { $0.columnName == "KT QA Native Column 2026-10-02" })
        let anchored = try await api.getConfiguredColumnPage(boardId: board.id,
            page: BoardPageRequest(anchorID: column.id), workspaceId: workspace.id)
        print("PAGING_QA_COLUMN_REVISIONS equal=\(first.collectionVersion == anchored.collectionVersion)")
        var updated = try XCTUnwrap(anchored.items.first { $0.id == column.id })
        updated.columnName = "KT QA Native Column edited 2026-10-02"
        do {
            let receipt = try await api.writeColumn(ColumnWriteRequest(column: updated,
                collectionVersion: anchored.collectionVersion), workspaceId: workspace.id)
            XCTAssertEqual(receipt.column?.columnName, updated.columnName)
        } catch let error as APIError {
            print("PAGING_QA_COLUMN_WRITE status=\(error.statusCode ?? -1) code=\(error.problemCode ?? "unknown") path=\(error.path ?? "unknown")")
            throw error // Never replay a rejected or ambiguous write.
        }
    }

    func testLiveOffPageTaskLocationAndAnchor() async throws {
        let (_, _, api) = try await context()
        let workspaces = try await api.getWorkspaces()
        let workspace = try XCTUnwrap(workspaces.first {
            $0.name == "My Workspace" && $0.archivedAt == nil
        }, "The owned off-page task fixture belongs to My Workspace")
        let boards = try await api.getBoards(workspaceId: workspace.id)
        let board = try XCTUnwrap(boards.first {
            $0.name == "KT Apple columns QA 2026-10-02" &&
                $0.notes == "Disposable Apple many-column acceptance; no customer content."
        })
        let task = try await api.getTask(taskId: 2502, workspaceId: workspace.id)
        XCTAssertEqual(task.boardId, board.id)
        XCTAssertEqual(task.title, "KT column paging task QA Column 001")
        print("PAGING_QA_OFFPAGE task=\(task.id) column=\(task.category)")
        let steps = try await api.getSteps(taskId: task.id, workspaceId: workspace.id)
        XCTAssertEqual(steps.map(\.title), ["Keep off-page checklist"])
        let columns = try await api.getColumns(boardId: board.id, workspaceId: workspace.id)
        // Native acceptance or the user's drag may leave this owned task in
        // any valid fixture column, including Closed. No move is necessary.
        // Probe the *other* owned column so success cannot masquerade as proof
        // that the missing-anchor contract was exercised.
        XCTAssertTrue(columns.contains { $0.columnName == task.category },
            "The exact task must resolve to a current fixture column")
        let otherName = task.category == "QA Column 001" ? "QA Column 055" : "QA Column 001"
        let source = try XCTUnwrap(columns.first { $0.columnName == otherName })
        do {
            _ = try await api.getBoardTaskPage(boardId: board.id, effectiveColumnId: source.id,
                query: nil, page: BoardPageRequest(anchorID: task.id), workspaceId: workspace.id)
            XCTFail("A task outside the requested column must reject that anchor")
        } catch let error as APIError {
            print("PAGING_QA_OFFPAGE old-anchor status=\(error.statusCode ?? -1) code=\(error.problemCode ?? "unknown") path=\(error.path ?? "unknown")")
            XCTAssertEqual(error.statusCode, 404)
            XCTAssertEqual(error.problemCode, "paging_resource_not_found")
        }
    }

    func testLiveDisposableTaskMovesChecklistAndActivity() async throws {
        guard ProcessInfo.processInfo.environment["KT_LIVE_PAGING_WRITES"] == "1" else {
            throw XCTSkip("Disposable local fixture writes require explicit acceptance opt-in")
        }
        let (configuration, auth, api) = try await context()
        let workspaces = try await api.getWorkspaces()
        let workspace = try XCTUnwrap(workspaces.first {
            $0.name == "My Workspace" && $0.archivedAt == nil
        }, "Disposable writes are restricted to the named acceptance workspace")
        let boards = try await api.getBoards(workspaceId: workspace.id)
        let board = try XCTUnwrap(boards.first(where: {
            $0.name == "Local UX scroll - 500 per column" && $0.notes?.contains("Disposable") == true
        }))
        var draft = KanbanTask.blank(boardId: board.id, columnName: "Backlog")
        draft.title = "KT Apple paging QA 2026-10-02 \(UUID().uuidString.prefix(6))"
        draft.description = "Disposable Apple paging acceptance; not customer content."
        draft.dueAt = nil
        let created = try await api.saveTask(draft, workspaceId: workspace.id)
        print("PAGING_QA_TASK id=\(created.id) title=\(created.title)")
        do {
            let first = try await api.saveStep(TaskStep(id: 0, taskId: created.id,
                title: "Preserve completed step", isComplete: true, position: 0), workspaceId: workspace.id)
            let second = try await api.saveStep(TaskStep(id: 0, taskId: created.id,
                title: "Preserve pending step", isComplete: false, position: 1), workspaceId: workspace.id)
            var enriched = try await api.getTask(taskId: created.id, workspaceId: workspace.id)
            enriched.steps = try await api.getSteps(taskId: created.id, workspaceId: workspace.id)
            XCTAssertEqual(Set(enriched.steps?.map(\.id) ?? []), Set([first.id, second.id]))
            let store = WorkspaceStore(configuration: configuration, deletionRecoveryAccountLoader: { _ in nil })
            store.authService = auth
            store.api = api
            store.isSignedIn = true
            store.workspaces = [workspace]
            store.selectedWorkspaceId = workspace.id
            store.tasks = [enriched]
            let viewport = store.makeBoardViewport(boardId: board.id, query: created.title)
            await viewport.refresh()
            XCTAssertNil(viewport.errorMessage)
            let open = try XCTUnwrap(viewport.columns.first { $0.name == "Open" })
            let progress = try XCTUnwrap(viewport.columns.first { $0.name == "In Progress" })
            XCTAssertTrue(viewport.move(taskID: created.id, to: open.id, beforeID: nil))
            XCTAssertTrue(viewport.move(taskID: created.id, to: progress.id, beforeID: nil))
            for _ in 0..<400 where viewport.isSaving { try await Task.sleep(for: .milliseconds(50)) }
            XCTAssertFalse(viewport.isSaving)
            XCTAssertNil(viewport.errorMessage)
            XCTAssertEqual(store.tasks.first?.steps, enriched.steps, "Real receipts cannot erase loaded checklist items")
            let saved = try await api.getTask(taskId: created.id, workspaceId: workspace.id)
            XCTAssertEqual(saved.category, "In Progress")
            let steps = try await api.getSteps(taskId: created.id, workspaceId: workspace.id)
            XCTAssertEqual(steps, enriched.steps)
            var postedIDs: Set<Int> = []
            for index in 1...55 {
                let entry = try await api.addTaskActivity(taskId: created.id, body: "Disposable paging QA entry \(index)", workspaceId: workspace.id)
                XCTAssertTrue(postedIDs.insert(entry.id).inserted)
                try await Task.sleep(for: .milliseconds(1200))
            }
            let history = TaskActivityWindow(taskID: created.id) { request in
                try await api.getTaskActivityPage(taskId: created.id, page: request, workspaceId: workspace.id)
            }
            try await history.refresh()
            XCTAssertEqual(history.items.count, 50)
            var seen = Set(history.items.map(\.id))
            XCTAssertTrue(history.hasOlder)
            for _ in 0..<4 where history.hasOlder {
                try await history.older()
                seen.formUnion(history.items.map(\.id))
                XCTAssertLessThanOrEqual(history.items.count, 50)
            }
            XCTAssertTrue(postedIDs.isSubset(of: seen))
            XCTAssertFalse(history.hasOlder)
            try await history.newer()
            XCTAssertEqual(history.items.count, 50)
            print("PAGING_QA_WRITES passed queued moves, loaded checklist retention, and 55-entry activity navigation")
        } catch {
            do { try await api.deleteTask(created.id, workspaceId: workspace.id) }
            catch { XCTFail("Disposable task cleanup remains required: task \(created.id)") }
            throw error
        }
        if ProcessInfo.processInfo.environment["KT_LIVE_PAGING_KEEP_FIXTURE"] != "1" {
            try await api.deleteTask(created.id, workspaceId: workspace.id)
            print("PAGING_QA_TASK cleaned id=\(created.id)")
        }
    }

    /// Real save/version and stale-location recovery; only a newly owned QA task is mutated.
    func testLiveVersionedSaveAndStaleMoveConflictRecovery() async throws {
        guard ProcessInfo.processInfo.environment["KT_LIVE_PAGING_WRITES"] == "1" else {
            throw XCTSkip("Disposable Development conflict writes require explicit opt-in")
        }
        let (configuration, auth, api) = try await context()
        let workspaces = try await api.getWorkspaces()
        let workspace = try XCTUnwrap(workspaces.first { $0.name == "My Workspace" && $0.archivedAt == nil })
        let boards = try await api.getBoards(workspaceId: workspace.id)
        let board = try XCTUnwrap(boards.first {
            $0.name == "Local UX scroll - 500 per column" && $0.notes?.contains("Disposable") == true
        })
        var newTask = KanbanTask.blank(boardId: board.id, columnName: "Backlog")
        newTask.title = "KT version conflict QA \(UUID().uuidString.prefix(8))"
        newTask.description = "Disposable Development save-version acceptance; no customer content."
        let created = try await api.saveTask(newTask, workspaceId: workspace.id)
        print("LIVE_VERSION_CONFLICT created owned task=\(created.id)")
        do {
            let first = try await api.saveStep(TaskStep(id: 0, taskId: created.id,
                title: "Preserve completed conflict step", isComplete: true, position: 0), workspaceId: workspace.id)
            let second = try await api.saveStep(TaskStep(id: 0, taskId: created.id,
                title: "Preserve pending conflict step", isComplete: false, position: 1), workspaceId: workspace.id)
            let store = WorkspaceStore(configuration: configuration, deletionRecoveryAccountLoader: { _ in nil })
            store.authService = auth
            store.api = api
            store.isSignedIn = true
            store.hasCompletedAuthRestore = true
            store.workspaces = workspaces
            store.selectedWorkspaceId = workspace.id
            let billing = BillingStore(configuration: configuration)
            billing.apply(overview: try await api.getBillingOverview(refresh: false))
            XCTAssertEqual(billing.workspaceAccess, .allowed)
            let permitted = await store.revalidateHostedWorkspaceAccess(for: billing.workspaceAccessRefreshRevision)
            XCTAssertTrue(permitted)

            var initial = try await api.getTaskMetadata(taskId: created.id, workspaceId: workspace.id)
            XCTAssertNotNil(initial.updatedAt, "Qualified backend must expose its exact concurrency version")
            store.tasks = [initial]
            await store.openTask(initial)
            XCTAssertNil(store.selectedTaskWorkspaceData?.errorMessage)
            initial = try XCTUnwrap(store.selectedTask)
            initial.title += " saved"
            let normalSave = await store.saveTask(initial, steps: [])
            XCTAssertTrue(normalSave, "Current-version scalar save must succeed")
            let saved = try await api.getTaskMetadata(taskId: created.id, workspaceId: workspace.id)
            XCTAssertEqual(saved.title, initial.title)
            XCTAssertNotNil(saved.updatedAt)
            store.closeTaskEditor()
            store.tasks = [saved]
            await store.openTask(saved)
            let owner = store.taskEditorOperationIdentity
            var staleDraft = try XCTUnwrap(store.selectedTask)
            staleDraft.title += " retained draft"

            // Another owner acknowledges a real move while this editor retains its original version.
            let viewport = store.makeBoardViewport(boardId: board.id, query: created.title)
            await viewport.refresh()
            let destination = try XCTUnwrap(viewport.columns.first { $0.name == "Open" })
            XCTAssertTrue(viewport.move(taskID: created.id, to: destination.id, beforeID: nil))
            for _ in 0..<400 where viewport.isSaving { try await Task.sleep(for: .milliseconds(50)) }
            XCTAssertFalse(viewport.isSaving)
            XCTAssertNil(viewport.errorMessage)
            let moved = try await api.getTaskMetadata(taskId: created.id, workspaceId: workspace.id)
            XCTAssertEqual(moved.category, "Open")
            XCTAssertNotEqual(moved.updatedAt, staleDraft.updatedAt)
            let rejected = await store.saveTask(staleDraft, steps: [])
            XCTAssertFalse(rejected)
            XCTAssertNil(store.taskEditorSaveReceipt, "Definite rejection must not enter unknown-ack recovery")
            XCTAssertEqual(store.taskEditorOperationIdentity, owner)
            XCTAssertTrue(store.isTaskEditorPresented)
            XCTAssertNotNil(store.errorMessage)
            let unchanged = try await api.getTaskMetadata(taskId: created.id, workspaceId: workspace.id)
            XCTAssertEqual(unchanged.title, saved.title)
            XCTAssertEqual(unchanged.category, moved.category)
            XCTAssertEqual(unchanged.updatedAt, moved.updatedAt)
            XCTAssertEqual(staleDraft.title, saved.title + " retained draft")

            // Explicit authoritative reopen, then reapply content only: never replay stale location.
            store.closeTaskEditor()
            store.tasks = [unchanged]
            await store.openTask(unchanged)
            var recovered = try XCTUnwrap(store.selectedTask)
            recovered.title = staleDraft.title
            let recoveredSave = await store.saveTask(recovered, steps: [])
            XCTAssertTrue(recoveredSave)
            let recoveredReceipt = try await api.getTaskMetadata(taskId: created.id, workspaceId: workspace.id)
            XCTAssertEqual(recoveredReceipt.title, staleDraft.title)
            XCTAssertEqual(recoveredReceipt.category, "Open")

            // A deliberate editor location change with the current exact version remains supported.
            store.closeTaskEditor()
            store.tasks = [recoveredReceipt]
            await store.openTask(recoveredReceipt)
            var pickerDraft = try XCTUnwrap(store.selectedTask)
            pickerDraft.category = "In Progress"
            pickerDraft.columnName = "In Progress"
            let pickerSave = await store.saveTask(pickerDraft, steps: [])
            XCTAssertTrue(pickerSave)
            let final = try await api.getTaskMetadata(taskId: created.id, workspaceId: workspace.id)
            XCTAssertEqual(final.category, "In Progress")
            XCTAssertEqual(final.title, staleDraft.title)
            let retainedSteps = try await api.getSteps(taskId: created.id, workspaceId: workspace.id)
            XCTAssertEqual(retainedSteps.map(\.id), [first.id, second.id])
            XCTAssertEqual(retainedSteps.map(\.isComplete), [true, false])
            store.closeTaskEditor()
            print("LIVE_VERSION_CONFLICT current save/optimistic move/stale owned rejection/explicit reopen/content recovery/picker move/checklist passed")
        } catch {
            do { try await api.archiveTask(created.id, workspaceId: workspace.id) }
            catch { XCTFail("Archive cleanup required for owned conflict QA task \(created.id)") }
            throw error
        }
        try await api.archiveTask(created.id, workspaceId: workspace.id)
        print("LIVE_VERSION_CONFLICT archived owned task=\(created.id)")
    }

    /// Broad real-API mutation coverage without touching existing user content.
    /// The new workspace is archived, never permanently removed, on either path.
    /// Free Cloud cannot create a second workspace. Exercise only newly owned
    /// resources inside the approved workspace, without altering customer rows.
    func testLiveFreeCloudDisposableLifecycle() async throws {
        guard ProcessInfo.processInfo.environment["KT_LIVE_PAGING_WRITES"] == "1" else {
            throw XCTSkip("Disposable Development lifecycle writes require explicit opt-in")
        }
        let (_, _, api) = try await context()
        let overview = try await api.getBillingOverview(refresh: false)
        let entitlements = try XCTUnwrap(overview.entitlements)
        guard BillingPlanFamily.normalized(entitlements.planCode ?? "") == "free" else {
            throw XCTSkip("This acceptance specifically requires an authoritative Free Cloud account")
        }
        XCTAssertFalse(entitlements.canUseAI)
        XCTAssertFalse(entitlements.canUseAttachments)
        XCTAssertFalse(entitlements.canUseMicrosoftTodo)
        let workspaces = try await api.getWorkspaceDiscoveryPage(query: "", archive: .active, page: BoardPageRequest())
        let workspace = try XCTUnwrap(workspaces.items.first { $0.name == "My Workspace" })
        let boards = try await api.getBoardDiscoveryPage(workspaceID: workspace.id, query: "", archive: .active, page: BoardPageRequest())
        let lists = try await api.getHostedListPage(workspaceID: workspace.id, query: "", page: BoardPageRequest())
        let taskCount = try await api.getWorkspaceTaskCount(workspaceID: workspace.id)
        let boardCount = try XCTUnwrap(boards.totalCount)
        let listCount = try XCTUnwrap(lists.totalCount)
        print("LIVE_FREE_CAPACITY boards=\(boardCount) limit=\(entitlements.number("max_boards").map(String.init) ?? "unspecified") lists=\(listCount) limit=\(entitlements.number("max_lists").map(String.init) ?? "unspecified") tasks=\(taskCount) limit=\(entitlements.number("max_tasks").map(String.init) ?? "unspecified")")
        guard listCount < (entitlements.number("max_lists") ?? 0),
              taskCount < (entitlements.number("max_tasks") ?? 0) else {
            throw XCTSkip("Free account has insufficient capacity for a disposable list/task; do not remove customer data")
        }
        let canCreateBoard = boardCount < (entitlements.number("max_boards") ?? 0)
        let existingBoardID = boards.items.first?.id
        guard canCreateBoard || existingBoardID != nil else {
            throw XCTSkip("No board available for an owned QA task; do not bypass board capacity")
        }
        let marker = "KT Free Cloud QA \(UUID().uuidString.prefix(8))"
        var boardID: Int?
        var listID: Int?
        var tagID: Int?
        var taskID: Int?
        func cleanup() async throws {
            // IDs are assigned only from successful create receipts in this run.
            if let id = listID { try await api.deleteList(id, workspaceId: workspace.id); listID = nil }
            if let id = taskID { try await api.archiveTask(id, workspaceId: workspace.id); taskID = nil }
            if let id = boardID { try await api.deleteBoard(id, workspaceId: workspace.id); boardID = nil }
            if let id = tagID { try await api.deleteEditorTag(tagID: id, workspaceID: workspace.id); tagID = nil }
        }
        do {
            let board: Board
            if canCreateBoard {
                var created = try await api.saveBoard(Board(id: 0, name: marker, notes: "Disposable Free Cloud acceptance", description: nil), workspaceId: workspace.id)
                boardID = created.id
                created.name += " edited"
                created = try await api.saveBoard(created, workspaceId: workspace.id)
                board = try await api.getEditorBoard(workspaceID: workspace.id, boardID: created.id)
                XCTAssertEqual(board.name, created.name)
            } else {
                // Use an existing container without editing or deleting its metadata.
                board = try await api.getEditorBoard(workspaceID: workspace.id, boardID: XCTUnwrap(existingBoardID))
                print("LIVE_FREE_BOARD_CRUD skipped: authoritative board capacity is full; existing container remains unchanged")
            }
            let columns = try await api.getConfiguredColumnPage(boardId: board.id, page: BoardPageRequest(), workspaceId: workspace.id)
            let source = try XCTUnwrap(columns.items.first)
            let target = try XCTUnwrap(columns.items.first { $0.id != source.id })
            var task = KanbanTask.blank(boardId: board.id, columnName: source.columnName)
            task.title = marker; task.description = "Disposable QA, no customer content"
            task.priority = "High"; task.dueAt = Date().addingTimeInterval(86_400)
            task = try await api.saveTask(task, workspaceId: workspace.id)
            taskID = task.id
            var tag = try await api.saveEditorTag(TaskTag(id: 0, name: marker, colorHex: "#0C66E4"), workspaceID: workspace.id)
            tagID = tag.id
            tag.name += " edited"; tag.colorHex = "#16A34A"
            tag = try await api.saveEditorTag(tag, workspaceID: workspace.id)
            task.title += " edited"; task.tags = tag.name
            task = try await api.saveTask(task, workspaceId: workspace.id)
            let steps = try await api.getStepPage(workspaceID: workspace.id, taskID: task.id, page: BoardPageRequest())
            let added = try await api.appendStep(workspaceID: workspace.id, taskID: task.id,
                request: TaskStepAppendRequest(title: "Preserve Free Cloud checklist", collectionVersion: steps.collectionVersion))
            _ = try await api.setStepCompletion(workspaceID: workspace.id, taskID: task.id,
                stepID: added.step.id, isComplete: true)
            let movePage = try await api.getBoardColumnPage(boardId: board.id, query: nil, page: BoardPageRequest(), workspaceId: workspace.id)
            _ = try await api.moveTask(taskId: task.id, request: MoveTaskRequest(category: target.columnName,
                beforeTaskId: nil, afterTaskId: nil, clientMoveId: UUID().uuidString,
                collectionVersion: movePage.collectionVersion, effectiveColumnId: target.id), workspaceId: workspace.id)
            let reopenedTask = try await api.getTaskMetadata(taskId: task.id, workspaceId: workspace.id)
            XCTAssertEqual(reopenedTask.title, task.title)
            XCTAssertEqual(reopenedTask.category, target.columnName)
            XCTAssertEqual(reopenedTask.tagList, [tag.name])
            XCTAssertEqual(try XCTUnwrap(reopenedTask.dueAt).timeIntervalSince1970,
                try XCTUnwrap(task.dueAt).timeIntervalSince1970, accuracy: 1)
            let movedSteps = try await api.getStepPage(workspaceID: workspace.id, taskID: task.id, page: BoardPageRequest())
            XCTAssertEqual(movedSteps.items.map(\.id), [added.step.id])
            XCTAssertEqual(movedSteps.stepCounts?.completedCount, 1)
            var draft = TaskList.blank; draft.name = marker
            var list = try await api.saveHostedList(draft, workspaceID: workspace.id)
            listID = list.id
            list.name += " edited"; list = try await api.saveHostedList(list, workspaceID: workspace.id)
            var item = TaskListItem.blank(listId: list.id); item.title = marker
            item = try await api.saveListItem(listId: list.id, item: item, workspaceId: workspace.id)
            item.title += " edited"; item = try await api.saveListItem(listId: list.id, item: item, workspaceId: workspace.id)
            let checked = try await api.toggleListItem(listId: list.id, itemId: item.id, isCompleted: true, workspaceId: workspace.id)
            XCTAssertTrue(checked.isCompleted)
            _ = try await api.toggleListItem(listId: list.id, itemId: item.id, isCompleted: false, workspaceId: workspace.id)
            try await api.deleteListItem(listId: list.id, itemId: item.id, workspaceId: workspace.id)
            try await api.deleteStep(taskId: task.id, stepId: added.step.id, workspaceId: workspace.id)
            try await cleanup()
            let after = try await api.getBillingOverview(refresh: false)
            XCTAssertEqual(BillingPlanFamily.normalized(after.entitlements?.planCode ?? ""), "free")
            print("LIVE_FREE_LIFECYCLE task/tag/list CRUD, due date, move/checklist completion and cleanup passed; boardCRUD=\(canCreateBoard); account stays Free")
        } catch {
            let original = error
            do { try await cleanup() }
            catch { XCTFail("Cleanup required for owned QA IDs: board=\(boardID.map(String.init) ?? "none") task=\(taskID.map(String.init) ?? "none") list=\(listID.map(String.init) ?? "none") tag=\(tagID.map(String.init) ?? "none")") }
            throw original
        }
    }

    func testLiveDisposableFeatureLifecycle() async throws {
        guard ProcessInfo.processInfo.environment["KT_LIVE_PAGING_WRITES"] == "1" else {
            throw XCTSkip("Disposable Development lifecycle writes require explicit opt-in")
        }
        let (_, _, api) = try await context()
        let marker = "KT full regression QA \(UUID().uuidString.prefix(8))"
        var workspaceDraft = Workspace.blank
        workspaceDraft.name = marker
        workspaceDraft.description = "Disposable Development acceptance; no customer content."
        var workspace = try await api.saveWorkspace(workspaceDraft)
        print("LIVE_LIFECYCLE created disposable workspace=\(workspace.id)")
        do {
            workspace.name += " edited"
            workspace = try await api.saveWorkspace(workspace)
            let reopenedWorkspace = try await api.getWorkspace(workspace.id)
            XCTAssertEqual(reopenedWorkspace.name, workspace.name)
            var board = try await api.saveBoard(Board(id: 0, name: marker,
                notes: "Disposable Development acceptance", description: nil), workspaceId: workspace.id)
            board.name += " edited"
            board = try await api.saveBoard(board, workspaceId: workspace.id)
            var columns = try await api.getConfiguredColumnPage(boardId: board.id,
                page: BoardPageRequest(), workspaceId: workspace.id)
            let originalColumn = try XCTUnwrap(columns.items.first)
            var extra = KanbanColumn(id: 0, boardId: board.id, columnName: "QA Review",
                position: columns.items.count, maxTaskLimit: 0, isCompleted: false)
            let columnReceipt = try await api.writeColumn(ColumnWriteRequest(column: extra,
                collectionVersion: columns.collectionVersion), workspaceId: workspace.id)
            extra = try XCTUnwrap(columnReceipt.column)
            extra.columnName = "QA Reviewed"
            columns = try await api.getConfiguredColumnPage(boardId: board.id,
                page: BoardPageRequest(), workspaceId: workspace.id)
            let renamed = try await api.writeColumn(ColumnWriteRequest(column: extra,
                collectionVersion: columns.collectionVersion), workspaceId: workspace.id)
            extra = try XCTUnwrap(renamed.column)
            let reordered = try await api.positionColumns(boardId: board.id,
                request: ColumnOrderRequest(collectionVersion: renamed.collectionVersion,
                    moves: [ColumnOrderIntent(columnId: extra.id, beforeColumnId: originalColumn.id, afterColumnId: nil)]),
                workspaceId: workspace.id)
            XCTAssertFalse(reordered.collectionVersion.isEmpty)
            var task = KanbanTask.blank(boardId: board.id, columnName: originalColumn.columnName)
            task.title = marker; task.description = "QA task description"; task.priority = "High"
            task.startAt = Date().addingTimeInterval(3600)
            task.dueAt = Date().addingTimeInterval(7200)
            task.endAt = Date().addingTimeInterval(10800)
            task.reminderOffsetMinutes = 15; task.recurrenceKind = "Weekly"; task.recurrenceInterval = 2
            task = try await api.saveTask(task, workspaceId: workspace.id)
            var tag = try await api.saveEditorTag(TaskTag(id: 0, name: marker,
                colorHex: "#0C66E4"), workspaceID: workspace.id)
            tag.name += " edited"; tag.colorHex = "#16A34A"
            tag = try await api.saveEditorTag(tag, workspaceID: workspace.id)
            task.title += " edited"; task.tags = tag.name
            task = try await api.saveTask(task, workspaceId: workspace.id)
            let metadata = try await api.getTaskMetadata(taskId: task.id, workspaceId: workspace.id)
            XCTAssertEqual(metadata.title, task.title)
            XCTAssertEqual(metadata.recurrenceKind, "Weekly")
            XCTAssertEqual(metadata.reminderOffsetMinutes, 15)
            XCTAssertEqual(metadata.tagList, [tag.name])
            let emptySteps = try await api.getStepPage(workspaceID: workspace.id, taskID: task.id, page: BoardPageRequest())
            let first = try await api.appendStep(workspaceID: workspace.id, taskID: task.id,
                request: TaskStepAppendRequest(title: "QA first step", collectionVersion: emptySteps.collectionVersion))
            let second = try await api.appendStep(workspaceID: workspace.id, taskID: task.id,
                request: TaskStepAppendRequest(title: "QA second step", collectionVersion: first.collectionVersion))
            _ = try await api.positionStep(workspaceID: workspace.id, taskID: task.id, stepID: second.step.id,
                request: TaskStepPositionRequest(collectionVersion: second.collectionVersion, direction: -1))
            _ = try await api.renameStep(workspaceID: workspace.id, taskID: task.id, stepID: first.step.id,
                title: first.step.title + " edited", expectedTitle: first.step.title)
            _ = try await api.setStepCompletion(workspaceID: workspace.id, taskID: task.id,
                stepID: first.step.id, isComplete: true)
            let movePage = try await api.getBoardColumnPage(boardId: board.id, query: nil,
                page: BoardPageRequest(), workspaceId: workspace.id)
            _ = try await api.moveTask(taskId: task.id,
                request: MoveTaskRequest(category: extra.columnName, beforeTaskId: nil, afterTaskId: nil,
                    clientMoveId: UUID().uuidString, collectionVersion: movePage.collectionVersion,
                    effectiveColumnId: extra.id), workspaceId: workspace.id)
            let moved = try await api.getTaskMetadata(taskId: task.id, workspaceId: workspace.id)
            XCTAssertEqual(moved.category, extra.columnName)
            let movedSteps = try await api.getStepPage(workspaceID: workspace.id, taskID: task.id, page: BoardPageRequest())
            XCTAssertEqual(movedSteps.items.map(\.id), [second.step.id, first.step.id])
            XCTAssertEqual(movedSteps.stepCounts?.completedCount, 1)
            var activity = try await api.addTaskActivity(taskId: task.id, body: "QA comment", workspaceId: workspace.id)
            activity = try await api.updateTaskActivity(taskId: task.id, activityId: activity.id,
                body: "QA comment edited", workspaceId: workspace.id)
            try await api.deleteTaskActivity(taskId: task.id, activityId: activity.id, workspaceId: workspace.id)
            var listDraft = TaskList.blank; listDraft.name = marker; listDraft.notes = "Disposable QA list"
            var list = try await api.saveHostedList(listDraft, workspaceID: workspace.id)
            list.name += " edited"; list = try await api.saveHostedList(list, workspaceID: workspace.id)
            var item = TaskListItem.blank(listId: list.id); item.title = "QA list item"; item.notes = "QA notes"
            item.dueAt = task.dueAt; item = try await api.saveListItem(listId: list.id, item: item, workspaceId: workspace.id)
            item.title += " edited"; item = try await api.saveListItem(listId: list.id, item: item, workspaceId: workspace.id)
            let checked = try await api.toggleListItem(listId: list.id, itemId: item.id, isCompleted: true, workspaceId: workspace.id)
            XCTAssertTrue(checked.isCompleted)
            _ = try await api.toggleListItem(listId: list.id, itemId: item.id, isCompleted: false, workspaceId: workspace.id)
            let operation = UUID()
            let converted = try await api.convertHostedListItem(workspaceID: workspace.id, listID: list.id, itemID: item.id,
                request: HostedListConversionRequest(boardId: board.id, columnName: originalColumn.columnName,
                    expectedColumnId: originalColumn.id, operationId: operation, useDefaultColumnWhenEmpty: false))
            let conversion = try await api.getHostedListConversionStatus(workspaceID: workspace.id,
                listID: list.id, itemID: item.id, operationID: operation)
            XCTAssertEqual(conversion.taskId, converted.id)
            let backToList = try await api.convertTaskToListItem(listId: list.id, taskId: converted.id, workspaceId: workspace.id)
            XCTAssertEqual(backToList.title, item.title)
            try await api.deleteListItem(listId: list.id, itemId: backToList.id, workspaceId: workspace.id)
            try await api.deleteList(list.id, workspaceId: workspace.id)
            try await api.deleteEditorTag(tagID: tag.id, workspaceID: workspace.id)
            try await api.deleteStep(taskId: task.id, stepId: second.step.id, workspaceId: workspace.id)
            try await api.archiveTask(task.id, workspaceId: workspace.id)
            try await api.deleteBoard(board.id, workspaceId: workspace.id)
            try await api.archiveWorkspace(workspace.id)
            workspace = try await api.restoreWorkspace(workspace.id)
            XCTAssertNil(workspace.archivedAt)
            try await api.archiveWorkspace(workspace.id)
            print("LIVE_LIFECYCLE workspace/board/column/task/dates/recurrence/tag/checklist/activity/list/conversion passed; QA workspace archived=\(workspace.id)")
        } catch {
            do { try await api.archiveWorkspace(workspace.id) }
            catch { XCTFail("Archive cleanup required for disposable QA workspace \(workspace.id)") }
            throw error
        }
    }

    func testLiveCapabilitiesAndReadOnlyDeletionDiscovery() async throws {
        let (configuration, auth, _) = try await context()
        try await Task.sleep(for: .seconds(10))
        var request = URLRequest(url: configuration.apiBaseURL.appendingPathComponent("api/v1/paging/capabilities"))
        for (name, value) in try await auth.authenticationHeaders() {
            request.setValue(value, forHTTPHeaderField: name)
        }
        let (data, response) = try await URLSession.shared.data(for: request)
        XCTAssertEqual((response as? HTTPURLResponse)?.statusCode, 200)
        guard (response as? HTTPURLResponse)?.statusCode == 200 else {
            XCTFail("The local candidate did not return its paging capabilities")
            return
        }
        let object = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
        let attachment = XCTAttachment(string: "Paging capability keys: \(object.keys.sorted().joined(separator: ", "))")
        attachment.lifetime = .keepAlways
        add(attachment)
        print("Live paging capabilities: \(object)")
        let deletion = AccountDeletionAPI(baseURL: configuration.apiBaseURL,
            headers: try await auth.authenticationHeaders())
        let supported = try await deletion.supportsDurableDeletion()
        XCTAssertTrue(supported)
        let current = try await deletion.current()
        XCTAssertNil(current, "Do not start deletion for the acceptance account")
    }
}

@MainActor
final class LiveReadOnlyAuth: AuthService {
    private let user: KanbanAuthUser
    private let token: String
    private let expiresAt: Date
    nonisolated deinit {}

    init(user: KanbanAuthUser, token: String, expiresAt: Date) {
        self.user = user
        self.token = token
        self.expiresAt = expiresAt
    }

    var isAuthenticated: Bool { expiresAt > Date() }
    var accountName: String { user.preferredEmail }
    var currentUser: KanbanAuthUser? { user }
    func signIn() async throws { throw AuthError.authenticatedRequestUnavailable }
    func signOut() async {}
    func refreshAuthentication() async throws { throw AuthError.authenticatedRequestUnavailable }
    func authenticationHeaders() async throws -> [String: String] {
        guard isAuthenticated else { throw AuthError.sessionUnavailable }
        return ["Authorization": "Bearer \(token)"]
    }
}
