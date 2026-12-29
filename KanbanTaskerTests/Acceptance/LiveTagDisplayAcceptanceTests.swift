import SwiftUI
import XCTest
#if os(macOS)
import AppKit
#else
import UIKit
#endif
@testable import KanbanTasker

extension LivePagingAcceptanceTests {
    /// Separate action-time approval was obtained for generated tag42 only.
    func testLiveCleanupApprovedIsolatedTag42() async throws {
        guard ProcessInfo.processInfo.environment["KT_LIVE_DELETE_TAG42"] == "1" else {
            throw XCTSkip("Exact generated tag42 cleanup requires separate approval")
        }
        let (_, _, api) = try await context()
        let page = try await api.getEditorTagPage(workspaceID: 7, query: "KT Isolated Tag 20261016", page: BoardPageRequest())
        if let tag = page.items.first(where: { $0.id == 42 }) {
            guard tag.workspaceId == 7, tag.name.hasPrefix("KT Isolated Tag 20261016 board") else {
                XCTFail("Refusing cleanup: approved generated tag42 identity differs"); return
            }
            try await api.deleteTag(42, removeFromTasks: true, workspaceId: 7)
            try await Task.sleep(for: .seconds(2))
        }
        let verified = try await api.getEditorTagPage(workspaceID: 7, query: "KT Isolated Tag 20261016", page: BoardPageRequest())
        XCTAssertFalse(verified.items.contains { $0.id == 42 })
        print("TAG_TRACE approved isolated tag42 cleanup verified; no existing tags/tasks changed")
    }

    func testLiveReadOnlyTagConsistencyWorkspaceSwitchAndScreenTrace() async throws {
        guard ProcessInfo.processInfo.environment["KT_LIVE_TAG_TRACE"] == "1" else {
            throw XCTSkip("Read-only Development native screen tracing requires opt-in")
        }
        let (configuration, auth, _) = try await context()
        let trace = TagAcceptanceRequestTrace()
        let session = URLSession(configuration: .ephemeral, delegate: trace, delegateQueue: nil)
        defer { session.invalidateAndCancel() }
        let api = KanbanAPIClient(baseURL: configuration.apiBaseURL, authService: auth, session: session)
        let workspaces = try await api.getWorkspaceDiscoveryPage(query: "", archive: .active, page: BoardPageRequest())
        let workspace = try XCTUnwrap(workspaces.items.first { $0.name == "My Workspace" })
        var search = TaskSearchOptions(); search.query = "Tag metadata acceptance 2026-10-15"
        let candidates = try await api.getTasks(options: search, workspaceId: workspace.id)
        let task = try XCTUnwrap(candidates.first { $0.title == search.query })
        var compared = 0
        for round in 0..<6 {
            let before = try await api.getEditorTagPage(workspaceID: workspace.id, query: "TagDisplayAcceptance", page: BoardPageRequest())
            let tag = try XCTUnwrap(before.items.first { $0.name == "TagDisplayAcceptance" })
            var request = URLRequest(url: configuration.apiBaseURL.appendingPathComponent("api/v1/workspaces/\(workspace.id)/tasks/\(task.id)/metadata"))
            for (key, value) in try await auth.authenticationHeaders() { request.setValue(value, forHTTPHeaderField: key) }
            let (data, response) = try await session.data(for: request)
            XCTAssertEqual((response as? HTTPURLResponse)?.statusCode, 200)
            let json = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
            let display = try XCTUnwrap(json["tagDisplay"] as? [[String: Any]])
            let after = try await api.getEditorTagPage(workspaceID: workspace.id, query: tag.name, page: BoardPageRequest())
            guard let stable = after.items.first(where: { $0.id == tag.id }), stable.colorHex == tag.colorHex,
                  TagFormatting.split(json["tags"] as? String).contains(tag.name) else {
                print("TAG_TRACE sample \(round) changed concurrently; not counted as stable evidence"); continue
            }
            let rawColor = display.first { $0["rawName"] as? String == tag.name }?["colorHex"] as? String
            let decoder = JSONDecoder(); decoder.dateDecodingStrategy = .iso8601WithFallback
            let decoded = try decoder.decode(KanbanTask.self, from: data)
            XCTAssertEqual(rawColor, tag.colorHex, "Received wire metadata differs from stable catalog on sample \(round)")
            XCTAssertEqual(decoded.tagDisplay?.first { $0.rawName == tag.name }?.colorHex, rawColor,
                "The Swift decoder must preserve the exact color in this response")
            compared += 1
            try await Task.sleep(for: .milliseconds(150))
        }
        XCTAssertGreaterThanOrEqual(compared, 3)
        trace.report(label: "wire-catalog-comparison")
        let store = WorkspaceStore(configuration: configuration)
        store.authService = auth; store.api = api; store.isSignedIn = true; store.hasCompletedAuthRestore = true
        store.workspaces = workspaces.items.map(\.details); store.selectedWorkspaceId = workspace.id
        store.showAgendaAcrossWorkspaces = false
        defer { store.selectedWorkspaceId = workspace.id; store.visibleTagMetadata.close() }
        for entry in Array(workspaces.items.prefix(3)) + [workspace] {
            store.selectedWorkspaceId = entry.id; store.configureVisibleTagMetadata()
            let boards = try await api.getBoardDiscoveryPage(workspaceID: entry.id, query: "", archive: .active, page: BoardPageRequest())
            guard let board = boards.items.first else { continue }
            let columns = try await api.getBoardColumnPage(boardId: board.id, query: nil, page: BoardPageRequest(), workspaceId: entry.id)
            guard let column = columns.items.first else { continue }
            let window = store.makeBoardTaskWindow(boardId: board.id, columnId: column.id)
            await window.refresh()
            XCTAssertNil(window.errorMessage)
            for row in window.items {
                // Older board metadata can omit its optional workspace ID; the
                // endpoint and every inline entry must still own this workspace.
                XCTAssertEqual(row.workspaceId ?? entry.id, entry.id)
                XCTAssertTrue(row.tagDisplay?.allSatisfy { $0.workspaceId == entry.id } == true)
            }
            window.close()
        }
        store.selectedWorkspaceId = workspace.id
        let surfaces: [(String, AnyView, String)] = [
            ("Today", AnyView(HomeDashboardView()), "/agenda/"),
            ("My Plate", AnyView(MyPlateView()), "/agenda/my-plate/"),
            ("Lists", AnyView(HostedListsView()), "/lists"),
            ("Board", AnyView(BoardDetailView(boardId: task.boardId) {}), "/tasks")
        ]
        for (name, surface, expectedPath) in surfaces {
            store.configureVisibleTagMetadata(); trace.reset()
            let content = surface.environment(store).environment(AnnouncementStore()).environment(KoraPresentationCoordinator())
                .environment(\.ktPlatformContext, KTPlatformContext.current(horizontalSizeClass: .regular))
            try await renderLiveTagSurface(AnyView(content), name: "Live traced \(name)", wait: .seconds(3))
            await store.visibleTagMetadata.flush()
            let events = trace.events
            XCTAssertTrue(events.contains { $0.path.contains(expectedPath) && $0.status == 200 }, "\(name) must actually read its live paged data")
            XCTAssertFalse(events.contains { $0.path.hasSuffix("/tags/selection") }, "\(name) should not request separate display selection for inline rows")
            XCTAssertFalse(events.contains { $0.status >= 400 }, "\(name) trace contains an HTTP failure")
            trace.report(label: "native-screen-\(name)")
        }
        let orphan = try await api.getEditorTagPage(workspaceID: workspace.id, query: "KT Isolated Tag 20261016", page: BoardPageRequest())
        print("TAG_TRACE completed stableSamples=\(compared) workspaceVisits=\(min(3, workspaces.items.count) + 1) generatedUnattachedTagIDs=\(orphan.items.map(\.id)); no writes")
    }

    /// Creates only uniquely named disposable Development resources. Never
    /// bypasses Free Cloud limits or changes another client's shared QA fixture.
    func testLiveIsolatedTagColorTraceAndBoardEviction() async throws {
        guard ProcessInfo.processInfo.environment["KT_LIVE_ISOLATED_TAGS"] == "1" else {
            throw XCTSkip("Development-only isolated tag fixture requires explicit opt-in")
        }
        let (configuration, auth, _) = try await context()
        let trace = TagAcceptanceRequestTrace()
        let session = URLSession(configuration: .ephemeral, delegate: trace, delegateQueue: nil)
        defer { session.invalidateAndCancel() }
        let api = KanbanAPIClient(baseURL: configuration.apiBaseURL, authService: auth, session: session)
        let workspaces = try await api.getWorkspaceDiscoveryPage(query: "", archive: .active, page: BoardPageRequest())
        let workspace = try XCTUnwrap(workspaces.items.first { $0.name == "My Workspace" })
        let overview = try await api.getBillingOverview(refresh: false)
        let entitlement = try XCTUnwrap(overview.entitlements)
        print("TAG_ACCEPTANCE capacity maxWorkspaces=\(entitlement.number("max_workspaces").map(String.init) ?? "unspecified") discovered=\(workspaces.items.count); no entitlement changes")
        let boards = try await api.getBoardDiscoveryPage(workspaceID: workspace.id, query: "", archive: .active, page: BoardPageRequest())
        let marker = "KT Tag isolated QA 20261016"
        let notes = "Disposable Apple isolated tag metadata acceptance; no customer content."
        let board: Board
        let ownsBoard: Bool
        print("TAG_ACCEPTANCE activeBoards=\(boards.totalCount ?? -1) maxBoards=\(entitlement.number("max_boards") ?? -1) columnCounts=\(boards.items.map { $0.columnCount ?? -1 })")
        if let prior = boards.items.first(where: { $0.name.hasPrefix(marker) }) {
            let value = try await api.getEditorBoardPage(workspaceID: workspace.id, query: prior.name, page: BoardPageRequest())
            board = try XCTUnwrap(value.items.first { $0.id == prior.id })
            guard board.notes == notes else { XCTFail("Refusing unrelated board fixture"); return }
            ownsBoard = true
        } else {
            if boards.totalCount.map({ $0 < (entitlement.number("max_boards") ?? 0) }) == true {
                board = try await api.saveBoard(Board(id: 0, name: marker + " " + String(UUID().uuidString.prefix(6)), notes: notes), workspaceId: workspace.id)
                ownsBoard = true
            } else {
                // A full Free Cloud board allowance must not prevent an isolated
                // tag/task test. Read existing structure, never edit its columns.
                guard ProcessInfo.processInfo.environment["KT_LIVE_EXISTING_BOARD_TAG_FIXTURE"] == "1" else {
                    throw XCTSkip("No isolated board capacity; adding a QA task/tag to an existing board requires separate approval")
                }
                board = try XCTUnwrap(boards.items.max { ($0.columnCount ?? 0) < ($1.columnCount ?? 0) }?.metadata)
                ownsBoard = false
            }
        }
        var configured = try await api.getConfiguredColumnPage(boardId: board.id, page: BoardPageRequest(), workspaceId: workspace.id)
        for index in configured.items.count..<max(configured.items.count, ownsBoard ? 13 : 0) {
            let column = KanbanColumn(id: 0, boardId: board.id, columnName: "Isolated QA \(index + 1)", position: index,
                maxTaskLimit: 0, isCompleted: false)
            _ = try await api.writeColumn(ColumnWriteRequest(column: column, collectionVersion: configured.collectionVersion), workspaceId: workspace.id)
            configured = try await api.getConfiguredColumnPage(boardId: board.id, page: BoardPageRequest(), workspaceId: workspace.id)
        }
        let available = try await api.getBoardColumnPage(boardId: board.id, query: nil, page: BoardPageRequest(), workspaceId: workspace.id)
        let availableColumn = try XCTUnwrap(available.items.first { !$0.isArchive && !$0.isCompleted && ($0.maxTaskLimit == 0 || $0.taskCount < $0.maxTaskLimit) })
        let column = try XCTUnwrap(configured.items.first { $0.id == availableColumn.id })
        let taskTitle = ownsBoard ? board.name : marker + " task"
        let tagName = "KT Isolated Tag 20261016 board\(board.id)"
        var options = TaskSearchOptions(); options.boardId = board.id; options.query = taskTitle
        let priorTasks = try await api.getTasks(options: options, workspaceId: workspace.id)
        if !priorTasks.contains(where: { $0.description == notes }) {
            guard workspaces.nextCursor == nil, let maximum = entitlement.number("max_tasks") else {
                throw XCTSkip("Complete bounded task capacity proof is required before fixture creation")
            }
            var activeCount = 0
            for entry in workspaces.items { activeCount += try await api.getWorkspaceTaskCount(workspaceID: entry.id) }
            guard activeCount < maximum else {
                throw XCTSkip("Account is at its authoritative task limit; existing tasks and entitlements remain untouched")
            }
        }
        let tagPage = try await api.getEditorTagPage(workspaceID: workspace.id, query: tagName, page: BoardPageRequest())
        var tag = tagPage.items.first { $0.name == tagName }
            ?? TaskTag(id: 0, workspaceId: workspace.id, name: tagName, colorHex: "#8000FF")
        tag.colorHex = "#8000FF"
        tag = try await api.saveEditorTag(tag, workspaceID: workspace.id)
        var task = priorTasks.first { $0.description == notes } ?? KanbanTask.blank(boardId: board.id, columnName: column.columnName)
        task.title = taskTitle; task.description = notes; task.workspaceId = workspace.id
        task.tags = tagName; task.priority = "High"; task.colorKey = "High"; task.dueAt = Date()
        task = try await api.saveTask(task, workspaceId: workspace.id)
        XCTAssertEqual(task.tagDisplay?.first?.colorHex, tag.colorHex)
        print("TAG_ACCEPTANCE owned fixture workspace=\(workspace.id) board=\(board.id) task=\(task.id) tag=\(tag.id); retained for native checks")

        // Compare the received JSON with the decoded scalar and paged models.
        // Only QA comparison booleans/counts are logged, never full responses.
        for round in 0..<6 {
            var request = URLRequest(url: configuration.apiBaseURL.appendingPathComponent("api/v1/workspaces/\(workspace.id)/tasks/\(task.id)/metadata"))
            for (key, value) in try await auth.authenticationHeaders() { request.setValue(value, forHTTPHeaderField: key) }
            let (data, response) = try await session.data(for: request)
            XCTAssertEqual((response as? HTTPURLResponse)?.statusCode, 200)
            let json = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
            let display = try XCTUnwrap(json["tagDisplay"] as? [[String: Any]])
            XCTAssertEqual(display.first { $0["rawName"] as? String == tagName }?["colorHex"] as? String, tag.colorHex,
                "Raw QA scalar metadata differs on round \(round)")
            let decoded = try await api.getTaskMetadata(taskId: task.id, workspaceId: workspace.id)
            XCTAssertEqual(decoded.tagDisplay?.first?.colorHex, tag.colorHex)
            let page = try await api.getBoardTaskPage(boardId: board.id, effectiveColumnId: column.id, query: nil,
                page: BoardPageRequest(), workspaceId: workspace.id)
            XCTAssertEqual(page.items.first { $0.id == task.id }?.tagDisplay?.first?.colorHex, tag.colorHex)
            try await Task.sleep(for: .milliseconds(150))
        }

        let store = WorkspaceStore(configuration: configuration)
        store.authService = auth; store.api = api; store.isSignedIn = true; store.hasCompletedAuthRestore = true
        store.workspaces = try await api.getWorkspaces(); store.selectedWorkspaceId = workspace.id
        store.configureVisibleTagMetadata()
        let viewport = store.makeBoardViewport(boardId: board.id, query: nil)
        defer { viewport.close(); store.visibleTagMetadata.close() }
        await viewport.refresh()
        for _ in 0..<10 where viewport.hasMore { await viewport.nextColumns() }
        guard !viewport.hasMore else { XCTFail("QA board exceeds the bounded column-read budget"); return }
        XCTAssertGreaterThanOrEqual(viewport.layoutColumns.count, configured.items.count)
        let original = try XCTUnwrap(viewport.taskWindows[column.id])
        for value in viewport.layoutColumns {
            await viewport.continueAtVisibleColumns([value.id])
            XCTAssertNil(viewport.errorMessage)
            XCTAssertLessThanOrEqual(viewport.retainedTaskWindowCount, 12)
        }
        if configured.items.count >= 13 {
            XCTAssertFalse(original.items.contains { $0.id == task.id }, "Task DTO must actually be evicted before the color edit")
        } else {
            print("TAG_ACCEPTANCE live eviction unavailable: existing board has only \(configured.items.count) columns and no new board capacity; deterministic eviction required")
        }
        tag.colorHex = "#FEA362"
        tag = try await api.saveEditorTag(tag, workspaceID: workspace.id)
        await viewport.refreshTagMetadata()
        await viewport.continueAtVisibleColumns([column.id])
        XCTAssertEqual(viewport.items(in: column.id).first { $0.id == task.id }?.tagDisplay?.first?.colorHex, tag.colorHex)
        XCTAssertLessThanOrEqual(viewport.retainedTaskWindowCount, 12)

        // Native rows use actual live-decoded data and the app's configured
        // coordinator/session. This measures requests admitted by real views.
        trace.reset()
        let reopened = try await api.getTaskMetadata(taskId: task.id, workspaceId: workspace.id)
        try await renderLiveTagSurface(AnyView(VStack(spacing: 16) {
            TaskCardView(task: reopened, tagCatalog: [], onOpen: {})
            CompactTaskRowView(task: reopened, tagCatalog: [], onOpen: {})
        }.padding().environment(store)), name: "Isolated live tagged rows after eviction")
        await store.visibleTagMetadata.flush()
        XCTAssertEqual(store.visibleTagMetadata.registrationCount, 0)
        XCTAssertFalse(trace.events.contains { $0.path.hasSuffix("/tags/selection") })
        trace.report(label: "live-native-rows")
        // Keep the fixture for real screen tours; do not hard-delete a tag or
        // invoke an ambiguously named DELETE as automatic cleanup.
        print("TAG_ACCEPTANCE six raw/scalar/page comparisons and reverse recolor completed; columns=\(configured.items.count) fullEviction=\(configured.items.count >= 13)")
    }

    private func renderLiveTagSurface(_ content: AnyView, name: String, wait: Duration = .milliseconds(350)) async throws {
        #if os(macOS)
        let host = NSHostingView(rootView: content.frame(width: 600, height: 680))
        let window = NSWindow(contentRect: NSRect(x: 100, y: 100, width: 600, height: 680), styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false; window.contentView = host; window.makeKeyAndOrderFront(nil)
        defer { window.close(); window.contentView = nil }
        #else
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let host = UIHostingController(rootView: content.frame(width: 380, height: 680))
        let window = UIWindow(windowScene: scene); window.frame = CGRect(x: 0, y: 0, width: 380, height: 680)
        window.rootViewController = host; window.makeKeyAndVisible()
        defer { window.isHidden = true; window.rootViewController = nil }
        #endif
        try await Task.sleep(for: wait)
        #if os(macOS)
        host.layoutSubtreeIfNeeded()
        let rep = try XCTUnwrap(host.bitmapImageRepForCachingDisplay(in: host.bounds))
        host.cacheDisplay(in: host.bounds, to: rep)
        let image = NSImage(size: host.bounds.size); image.addRepresentation(rep)
        #else
        host.view.layoutIfNeeded()
        let image = UIGraphicsImageRenderer(bounds: host.view.bounds).image { _ in host.view.drawHierarchy(in: host.view.bounds, afterScreenUpdates: true) }
        #endif
        let capture = XCTAttachment(image: image); capture.name = name; capture.lifetime = .keepAlways; add(capture)
    }
}

/// Deliberately excludes headers, query text, bodies and credentials. Metrics
/// collection does not intercept, replay or alter normal TLS/authentication.
nonisolated final class TagAcceptanceRequestTrace: NSObject, URLSessionTaskDelegate, @unchecked Sendable {
    struct Event: Sendable { let path: String; let status: Int; let seconds: Double }
    private let lock = NSLock()
    private var recorded: [Event] = []
    var events: [Event] { lock.withLock { recorded } }
    func reset() { lock.withLock { recorded.removeAll() } }
    func urlSession(_ session: URLSession, task: URLSessionTask, didFinishCollecting metrics: URLSessionTaskMetrics) {
        let event = Event(path: task.originalRequest?.url?.path ?? "unknown",
            status: (task.response as? HTTPURLResponse)?.statusCode ?? 0, seconds: metrics.taskInterval.duration)
        lock.withLock { recorded.append(event) }
    }
    func report(label: String) {
        for event in events { print("TAG_TRACE \(label) path=\(event.path) status=\(event.status) seconds=\(String(format: "%.3f", event.seconds))") }
    }
}
