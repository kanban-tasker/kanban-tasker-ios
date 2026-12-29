import XCTest
@testable import KanbanTasker

@MainActor
final class WidgetAgendaSnapshotTests: XCTestCase {
    func testWidgetTaskDeepLinkIncludesWorkspaceId() throws {
        let task = WidgetTaskSnapshot(
            id: 42,
            workspaceId: 7,
            workspaceName: "Client",
            title: "Send proposal",
            boardName: "Launch",
            columnName: "Ready",
            priority: "high",
            dueAt: nil,
            startAt: nil,
            endAt: nil,
            checklistCount: 3,
            completedChecklistCount: 1,
            tags: ["Review"]
        )

        let url = try XCTUnwrap(task.deepLinkURL)
        let types = try XCTUnwrap(Bundle.main.object(forInfoDictionaryKey: "CFBundleURLTypes") as? [[String: Any]])
        let schemes = types.flatMap { $0["CFBundleURLSchemes"] as? [String] ?? [] }
        XCTAssertTrue(schemes.contains(WidgetLinkScheme.app))
        XCTAssertEqual(url.absoluteString, "\(WidgetLinkScheme.app)://widget/task/42?workspaceId=7")
        XCTAssertEqual(AppDeepLink(url: url), .widgetTask(taskId: 42, workspaceId: 7))
        XCTAssertEqual(AppDeepLink(url: WidgetLinkScheme.today), .widgetToday)
        let other = WidgetLinkScheme.app == "boards-apple" ? "kanbantasker" : "boards-apple"
        XCTAssertNil(AppDeepLink(url: try XCTUnwrap(URL(string: "\(other)://widget/today"))))
    }

    func testWidgetTaskOrderingPrioritizesOverdueTodayUpcomingAndPriority() throws {
        let calendar = Calendar(identifier: .gregorian)
        let now = try XCTUnwrap(DateComponents(
            calendar: calendar,
            timeZone: TimeZone(secondsFromGMT: 0),
            year: 2026,
            month: 6,
            day: 14,
            hour: 12
        ).date)

        let tasks = [
            snapshot(id: 4, title: "Tomorrow", priority: "high", dueAt: now.addingTimeInterval(86_400)),
            snapshot(id: 3, title: "Today low", priority: "low", dueAt: now.addingTimeInterval(3_600)),
            snapshot(id: 1, title: "Overdue", priority: "low", dueAt: now.addingTimeInterval(-3_600)),
            snapshot(id: 2, title: "Today high", priority: "high", dueAt: now.addingTimeInterval(3_600))
        ]

        let orderedIds = WidgetAgendaSnapshotStore
            .orderedTasks(tasks, now: now, calendar: calendar)
            .map(\.id)

        XCTAssertEqual(orderedIds, [1, 2, 3, 4])
    }

    func testSnapshotRoundTripsJSON() throws {
        let snapshot = WidgetAgendaSnapshot(
            generatedAt: Date(timeIntervalSince1970: 1_780_000_000),
            state: .ready,
            scopeLabel: "All workspaces",
            selectedWorkspaceName: "Personal",
            message: nil,
            tasks: [
                snapshot(id: 9, title: "Pay utility bill", priority: "medium", dueAt: Date(timeIntervalSince1970: 1_780_010_000))
            ]
        )
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601

        let data = try encoder.encode(snapshot)
        let decoded = try decoder.decode(WidgetAgendaSnapshot.self, from: data)

        XCTAssertEqual(decoded, snapshot)
    }

    func testBoundedServerRowsPreserveFullCountAndProviderOrder() throws {
        let date = Date(timeIntervalSince1970: 1_780_010_000)
        let rows = [snapshot(id: 2, title: "Z", priority: "high", dueAt: date),
                    snapshot(id: 1, title: "A", priority: "high", dueAt: date)]
        let bounded = WidgetAgendaSnapshot(
            generatedAt: date, state: .ready, scopeLabel: "Workspace",
            selectedWorkspaceName: "Workspace", message: nil, tasks: rows,
            totalTaskCount: 1000, isServerOrdered: true
        )
        XCTAssertEqual(bounded.orderedTaskRows.map(\.id), [2, 1])
        XCTAssertEqual(bounded.fullTaskCount, 1000)
        let envelope = WatchAgendaEnvelope.bounded(snapshot: bounded, phoneInstallationID: UUID(), revision: 1)
        XCTAssertEqual(envelope.snapshot.tasks.map(\.id), [2, 1])
        XCTAssertEqual(envelope.totalTaskCount, 1000)
        let grouped = WatchAgendaTaskGrouping.grouped(rows, preservingOrder: true)
        XCTAssertTrue(grouped.values.contains { $0.map(\.id) == [2, 1] })
    }

    func testLegacySnapshotWithoutBoundedMetadataStillUsesCompleteLocalOrderAndCount() throws {
        let date = Date(timeIntervalSince1970: 1_780_010_000)
        let legacy = WidgetAgendaSnapshot(
            generatedAt: date, state: .ready, scopeLabel: "Local",
            selectedWorkspaceName: "Local", message: nil,
            tasks: [snapshot(id: 2, title: "Z", priority: "high", dueAt: date),
                    snapshot(id: 1, title: "A", priority: "high", dueAt: date)]
        )
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        let decoded = try decoder.decode(WidgetAgendaSnapshot.self, from: encoder.encode(legacy))
        XCTAssertNil(decoded.totalTaskCount)
        XCTAssertNil(decoded.isServerOrdered)
        XCTAssertEqual(decoded.fullTaskCount, 2)
        XCTAssertEqual(decoded.orderedTaskRows.map(\.id), [1, 2])
    }

    func testSignedOutSnapshotContainsNoTasks() {
        let snapshot = WidgetAgendaSnapshot.signedOut

        XCTAssertEqual(snapshot.state, .signedOut)
        XCTAssertTrue(snapshot.tasks.isEmpty)
        XCTAssertEqual(snapshot.scopeLabel, "Kanban Tasker")
    }

    func testInjectedWriterReceivesCachedAgendaOnlyAfterWorkspaceIsReady() throws {
        let writer = RecordingWidgetAgendaSnapshotWriter()
        var configuration = AppConfiguration.current
        configuration.authMode = .localDevelopment
        let store = WorkspaceStore(
            configuration: configuration,
            widgetSnapshotWriter: writer
        )
        var workspace = Workspace.blank
        workspace.id = 7
        workspace.name = "Client"
        var task = KanbanTask.blank(boardId: 12, columnName: "Ready")
        task.id = 42
        task.title = "Send proposal"
        task.workspaceId = workspace.id
        task.workspaceName = workspace.name
        task.dueAt = Date().addingTimeInterval(3_600)
        store.isSignedIn = true
        store.workspaces = [workspace]
        store.selectedWorkspaceId = workspace.id
        store.tasks = [task]
        store.workspaceBootstrapState = .ready
        store.hasCompletedInitialAccessCheck = true

        store.writeCachedWidgetAgendaSnapshot()

        let snapshot = try XCTUnwrap(writer.snapshots.last)
        XCTAssertEqual(snapshot.state, .ready)
        XCTAssertEqual(snapshot.tasks.map(\.id), [task.id])
        XCTAssertEqual(snapshot.scopeLabel, workspace.name)
    }

    func testCachedAgendaFailsClosedWhileBootstrapOrInitialCheckIsIncomplete() throws {
        let writer = RecordingWidgetAgendaSnapshotWriter()
        let store = WorkspaceStore(
            configuration: .current,
            widgetSnapshotWriter: writer
        )
        var task = KanbanTask.blank(boardId: 12, columnName: "Ready")
        task.id = 42
        task.title = "Private task"
        task.dueAt = Date().addingTimeInterval(3_600)
        store.isSignedIn = true
        store.tasks = [task]
        store.workspaceBootstrapState = .loading
        store.hasCompletedInitialAccessCheck = false

        store.writeCachedWidgetAgendaSnapshot()

        let snapshot = try XCTUnwrap(writer.snapshots.last)
        XCTAssertEqual(snapshot.state, .unavailable)
        XCTAssertTrue(snapshot.tasks.isEmpty)
    }

    func testApplyingAccessResolutionInvalidatesOlderWidgetOperation() throws {
        let writer = RecordingWidgetAgendaSnapshotWriter()
        let store = WorkspaceStore(
            configuration: .current,
            widgetSnapshotWriter: writer
        )
        store.isSignedIn = true
        store.workspaceBootstrapState = .ready
        store.hasCompletedInitialAccessCheck = true
        let olderGeneration = store.beginWidgetSnapshotOperation()

        store.applyHostedWorkspaceAccessResolutionToWidget(
            HostedWorkspaceAccessResolution(
                presentation: .billingUnavailable(
                    message: "Internal detail must not appear."
                )
            )
        )

        XCTAssertFalse(store.isCurrentWidgetSnapshotOperation(olderGeneration))
        let snapshot = try XCTUnwrap(writer.snapshots.last)
        XCTAssertEqual(snapshot.state, .unavailable)
        XCTAssertEqual(
            snapshot.message,
            "Billing is temporarily unavailable. Open Kanban Tasker to try again."
        )
        XCTAssertFalse(snapshot.message?.contains("Internal detail") == true)
    }

    func testSubscriptionResolutionWritesLockedSnapshotWithoutTasks() throws {
        let writer = RecordingWidgetAgendaSnapshotWriter()
        let store = WorkspaceStore(
            configuration: .current,
            widgetSnapshotWriter: writer
        )
        store.isSignedIn = true
        store.workspaceBootstrapState = .ready
        store.hasCompletedInitialAccessCheck = true

        store.applyHostedWorkspaceAccessResolutionToWidget(
            HostedWorkspaceAccessResolution(
                presentation: .subscriptionRequired(message: "Backend detail.")
            )
        )

        let snapshot = try XCTUnwrap(writer.snapshots.last)
        XCTAssertEqual(snapshot.state, .locked)
        XCTAssertTrue(snapshot.tasks.isEmpty)
        XCTAssertEqual(
            snapshot.message,
            "Open Kanban Tasker to review workspace access."
        )
    }

    func testWidgetDeepLinkCannotOpenBeforeWorkspaceAccessCompletes() async {
        let writer = RecordingWidgetAgendaSnapshotWriter()
        let store = WorkspaceStore(
            configuration: .current,
            widgetSnapshotWriter: writer
        )
        var task = KanbanTask.blank(boardId: 12, columnName: "Ready")
        task.id = 42
        task.title = "Private task"
        task.workspaceId = 7
        task.dueAt = Date().addingTimeInterval(3_600)
        store.isSignedIn = true
        store.selectedWorkspaceId = 7
        store.tasks = [task]
        store.workspaceBootstrapState = .loading
        store.hasCompletedInitialAccessCheck = false

        await store.openWidgetTask(taskId: task.id, workspaceId: 7)

        XCTAssertFalse(store.isTaskEditorPresented)
        XCTAssertNil(store.requestedAppPage)
    }

    private func snapshot(id: Int, title: String, priority: String?, dueAt: Date?) -> WidgetTaskSnapshot {
        WidgetTaskSnapshot(
            id: id,
            workspaceId: 1,
            workspaceName: "Workspace",
            title: title,
            boardName: "Board",
            columnName: "Ready",
            priority: priority,
            dueAt: dueAt,
            startAt: nil,
            endAt: nil,
            checklistCount: nil,
            completedChecklistCount: nil,
            tags: []
        )
    }
}

@MainActor
private final class RecordingWidgetAgendaSnapshotWriter: WidgetAgendaSnapshotWriting {
    private(set) var snapshots: [WidgetAgendaSnapshot] = []

    func write(_ snapshot: WidgetAgendaSnapshot) throws {
        snapshots.append(snapshot)
    }
}
