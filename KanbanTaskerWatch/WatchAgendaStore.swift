import Foundation
import Observation
import WidgetKit

enum WatchAgendaRefreshPolicy {
    static func receivedAuthoritativeUpdate(
        since previous: WatchAgendaEnvelope?,
        current: WatchAgendaEnvelope?
    ) -> Bool {
        guard let current else { return false }
        guard let previous else { return true }
        guard current.phoneInstallationID == previous.phoneInstallationID else { return true }
        return current.revision > previous.revision
    }

    static func updateLabel(isReachable: Bool, hasSynchronizationIssue: Bool) -> String {
        isReachable && !hasSynchronizationIssue ? "Updated" : "Last updated"
    }
}

private enum WatchAgendaRefreshActivity {
    case initialSynchronization
    case automatic
    case manual
}

@MainActor
@Observable
final class WatchAgendaStore {
    private let transport: any WatchAgendaTransport
    private let readEnvelope: () throws -> WatchAgendaEnvelope?
    private let writeEnvelope: (WatchAgendaEnvelope) throws -> Void
    private let waitForRejectedReplyFallback: @MainActor @Sendable () async -> Void
    private let isAppStoreScreenshotFixture: Bool
    private(set) var hasStarted = false
    private var refreshActivity: WatchAgendaRefreshActivity?
    private var hasRequestedLaunchSynchronization = false
    private var hasCompletedLaunchSynchronization = false

    private(set) var envelope: WatchAgendaEnvelope?
    private(set) var isReachable = false
    private(set) var synchronizationMessage: String?
    private(set) var taskDetail: WatchTaskDetailPage?
    private(set) var isLoadingTaskDetail = false
    private(set) var taskDetailMessage: String?
    private var taskDetailRead: UUID?
    private var taskDetailRequest: WatchTaskDetailRequest?
    // One navigation owner retains routes received before the initial loading
    // view is replaced and observes native Back navigation as well.
    var navigationPath: [Int] = []
    var requestedTaskID: Int? {
        get { navigationPath.last }
        set { navigationPath = newValue.map { [$0] } ?? [] }
    }

    init(
        transport: any WatchAgendaTransport = WatchConnectivityAgendaTransport(),
        readEnvelope: @escaping () throws -> WatchAgendaEnvelope? = { try WatchAgendaEnvelopeStore.read() },
        writeEnvelope: @escaping (WatchAgendaEnvelope) throws -> Void = { try WatchAgendaEnvelopeStore.write($0) },
        waitForRejectedReplyFallback: @escaping @MainActor @Sendable () async -> Void = {
            try? await Task.sleep(for: .milliseconds(500))
        }
    ) {
        self.transport = transport
        self.readEnvelope = readEnvelope
        self.writeEnvelope = writeEnvelope
        self.waitForRejectedReplyFallback = waitForRejectedReplyFallback
#if DEBUG
        if let fixture = WatchAppStoreScreenshotFixture.resolve() {
            isAppStoreScreenshotFixture = true
            envelope = fixture.envelope
            requestedTaskID = fixture.requestedTaskID
            isReachable = true
            return
        }
#endif
        isAppStoreScreenshotFixture = false
        do {
            let cached = try readEnvelope()
            envelope = cached?.isSupported == true ? cached : nil
        } catch {
            envelope = nil
        }
    }

    var snapshot: WidgetAgendaSnapshot? {
        envelope?.snapshot
    }

    var isRefreshing: Bool {
        refreshActivity != nil
    }

    var isInitialSynchronizing: Bool {
        refreshActivity == .initialSynchronization
    }

    var isManuallyRefreshing: Bool {
        refreshActivity == .manual
    }

    var isAutomaticallyRefreshing: Bool {
        refreshActivity == .automatic
    }

    var visibleTasks: [WidgetTaskSnapshot] {
        switch snapshot?.state {
        case .ready:
            snapshot?.tasks ?? []
        case .empty, .checking, .signedOut, .locked, .unavailable, nil:
            []
        }
    }

    var hiddenTaskCount: Int {
        max((envelope?.totalTaskCount ?? 0) - visibleTasks.count, 0)
    }

    func start() {
        guard !hasStarted else { return }
        hasStarted = true
        guard !isAppStoreScreenshotFixture else {
            isReachable = true
            return
        }
        transport.onEnvelopeData = { [weak self] data in
            self?.receive(data)
        }
        transport.onReachabilityChanged = { [weak self] reachable in
            self?.isReachable = reachable
            guard reachable else { return }
            Task { @MainActor [weak self] in
                await self?.synchronizeCachedAgendaOnLaunchIfPossible()
            }
        }
        isReachable = transport.isReachable
        transport.activate()
    }

    func refresh() async {
        await performRefresh(activity: envelope == nil ? .initialSynchronization : .manual)
    }

    func synchronizeInitially() async {
        guard envelope == nil else { return }
        await performRefresh(activity: .initialSynchronization)
    }

    func synchronizeOnLaunch() async {
        guard !hasRequestedLaunchSynchronization else { return }
        hasRequestedLaunchSynchronization = true

        guard !isAppStoreScreenshotFixture else {
            hasCompletedLaunchSynchronization = true
            return
        }

        guard envelope != nil else {
            hasCompletedLaunchSynchronization = true
            await performRefresh(activity: .initialSynchronization)
            return
        }

        await synchronizeCachedAgendaOnLaunchIfPossible()
    }

    private func synchronizeCachedAgendaOnLaunchIfPossible() async {
        guard hasRequestedLaunchSynchronization,
              !hasCompletedLaunchSynchronization,
              envelope != nil,
              isReachable,
              refreshActivity == nil
        else {
            return
        }
        hasCompletedLaunchSynchronization = true
        await performRefresh(activity: .automatic)
    }

    private func performRefresh(activity: WatchAgendaRefreshActivity) async {
        guard refreshActivity == nil else { return }
        let envelopeBeforeRefresh = envelope
        refreshActivity = activity
        synchronizationMessage = nil
        defer { refreshActivity = nil }
        do {
            let data = try await transport.requestRefresh()
            receive(data)
        } catch {
            if let transportError = error as? WatchAgendaTransportError,
               case .rejected = transportError {
                // WatchConnectivity can deliver the authoritative application context
                // immediately before or after a negative message reply. Give that
                // supported latest-state channel a brief chance to win before showing
                // a failure that fresh data has already made obsolete.
                await waitForRejectedReplyFallback()
                if WatchAgendaRefreshPolicy.receivedAuthoritativeUpdate(
                    since: envelopeBeforeRefresh,
                    current: envelope
                ) {
                    synchronizationMessage = nil
                    return
                }
            }
            synchronizationMessage = (error as? LocalizedError)?.errorDescription
                ?? "Open Kanban Tasker on your iPhone and try again."
        }
    }

    func task(withID id: Int) -> WidgetTaskSnapshot? {
        visibleTasks.first { $0.id == id }
    }

    func loadTaskDetail(
        taskID: Int,
        forward: Bool? = nil,
        expectedPageRequestID: UUID? = nil,
        expectedPhoneInstallationID: UUID? = nil,
        expectedSnapshotRevision: UInt64? = nil
    ) async {
        guard expectedPageRequestID == nil || taskDetail?.request.requestID == expectedPageRequestID else { return }
        guard expectedPhoneInstallationID == nil || envelope?.phoneInstallationID == expectedPhoneInstallationID,
              expectedSnapshotRevision == nil || envelope?.revision == expectedSnapshotRevision else { return }
        guard !isLoadingTaskDetail, let envelope,
              envelope.snapshot.isServerOrdered == true,
              let task = task(withID: taskID), let workspaceID = task.workspaceId, workspaceID > 0 else { return }
        let previous = taskDetail?.request.taskID == taskID ? taskDetail : nil
        let read = UUID()
        let request = WatchTaskDetailRequest(
            requestID: read, phoneInstallationID: envelope.phoneInstallationID,
            snapshotRevision: envelope.revision, workspaceID: workspaceID, taskID: taskID,
            anchorStepID: forward == true ? previous?.items.last?.id : nil,
            beforeStepID: forward == false ? previous?.items.first?.id : nil,
            collectionVersion: forward == nil ? nil : previous?.collectionVersion)
        guard forward == nil || previous != nil else { return }
        taskDetailRead = read
        taskDetailRequest = request
        isLoadingTaskDetail = true
        taskDetailMessage = nil
        if previous == nil { taskDetail = nil }
        defer {
            if taskDetailRead == read { isLoadingTaskDetail = false }
        }
        do {
            let data = try await transport.requestTaskDetail(request)
            try Task.checkCancellation()
            guard ownsTaskDetail(request) else { return }
            let page = try WatchTaskDetailCodec.decode(WatchTaskDetailPage.self, from: data)
            try page.validate(for: request)
            // A reverse request at the beginning keeps the current useful page.
            if forward == false, page.items.isEmpty { return }
            taskDetail = page
        } catch {
            guard ownsTaskDetail(request) else { return }
            if case WatchAgendaTransportError.rejected = error {
                taskDetail = nil
            } else if error is WatchTaskDetailError {
                taskDetail = nil
            }
            taskDetailMessage = "Connect to your iPhone and refresh to load this checklist."
        }
    }

    func closeTaskDetail(
        taskID: Int? = nil,
        expectedPhoneInstallationID: UUID? = nil,
        expectedSnapshotRevision: UInt64? = nil
    ) {
        guard taskID == nil || taskDetailRequest?.taskID == taskID,
              expectedPhoneInstallationID == nil || taskDetailRequest?.phoneInstallationID == expectedPhoneInstallationID,
              expectedSnapshotRevision == nil || taskDetailRequest?.snapshotRevision == expectedSnapshotRevision else { return }
        taskDetailRead = nil
        taskDetailRequest = nil
        taskDetail = nil
        isLoadingTaskDetail = false
        taskDetailMessage = nil
    }

    private func ownsTaskDetail(_ request: WatchTaskDetailRequest) -> Bool {
        taskDetailRead == request.requestID && envelope?.phoneInstallationID == request.phoneInstallationID
            && envelope?.revision == request.snapshotRevision && task(withID: request.taskID)?.workspaceId == request.workspaceID
    }

    func handle(_ route: WatchAgendaRoute) {
        switch route {
        case .agenda:
            requestedTaskID = nil
        case .task(let id):
            requestedTaskID = task(withID: id) == nil ? nil : id
        }
    }

    func receive(_ data: Data) {
        do {
            let incoming = try WatchAgendaEnvelopeCodec.decode(data)
            switch WatchAgendaEnvelopeAcceptance.evaluate(incoming: incoming, current: envelope) {
            case .accepted:
                try writeEnvelope(incoming)
                closeTaskDetail()
                envelope = incoming
                synchronizationMessage = nil
                WidgetCenter.shared.reloadAllTimelines()
                if let requestedTaskID, task(withID: requestedTaskID) == nil {
                    self.requestedTaskID = nil
                }
            case .duplicate:
                synchronizationMessage = nil
            case .stale:
                break
            case .unsupported:
                synchronizationMessage = "Update Kanban Tasker on your iPhone and Apple Watch."
            }
        } catch {
            synchronizationMessage = "The latest agenda could not be read. Try syncing again."
        }
    }
}

#if DEBUG
private struct WatchAppStoreScreenshotFixture {
    static let launchArgument = "-AppStoreScreenshotWatchRoute"
    static let representativeTaskID = 90_001

    let envelope: WatchAgendaEnvelope
    let requestedTaskID: Int?

    static func resolve(
        arguments: [String] = ProcessInfo.processInfo.arguments,
        now: Date = Date(),
        calendar: Calendar = .current
    ) -> WatchAppStoreScreenshotFixture? {
        guard let argumentIndex = arguments.firstIndex(of: launchArgument),
              arguments.indices.contains(argumentIndex + 1)
        else {
            return nil
        }

        let route = arguments[argumentIndex + 1].lowercased()
        guard route == "agenda" || route == "task" else { return nil }

        let startOfToday = calendar.startOfDay(for: now)
        let generatedAt = now
        let tasks = [
            WidgetTaskSnapshot(
                id: representativeTaskID,
                workspaceId: 1,
                workspaceName: "App Store Demo",
                title: "Finalize launch day checklist",
                boardName: "Product Launch",
                columnName: "Ready",
                priority: "high",
                dueAt: calendar.date(byAdding: .minute, value: 14 * 60 + 30, to: startOfToday),
                startAt: nil,
                endAt: nil,
                checklistCount: 4,
                completedChecklistCount: 2,
                tags: ["Launch", "Urgent"],
                taskDescription: "Turn the final release plan into a concise, owner-ready checklist for launch day.",
                checklistItems: [
                    WidgetChecklistItemSnapshot(id: 1, title: "Confirm release owner", isComplete: true, position: 1),
                    WidgetChecklistItemSnapshot(id: 2, title: "Verify feedback notes", isComplete: true, position: 2),
                    WidgetChecklistItemSnapshot(id: 3, title: "Schedule status update", isComplete: false, position: 3),
                    WidgetChecklistItemSnapshot(id: 4, title: "Notify launch team", isComplete: false, position: 4),
                ]
            ),
            WidgetTaskSnapshot(
                id: 90_002,
                workspaceId: 1,
                workspaceName: "App Store Demo",
                title: "Prepare App Store release notes",
                boardName: "Product Launch",
                columnName: "Ready",
                priority: "medium",
                dueAt: calendar.date(byAdding: .hour, value: 16, to: startOfToday),
                startAt: nil,
                endAt: nil,
                checklistCount: 3,
                completedChecklistCount: 1,
                tags: ["Content", "Launch"]
            ),
            WidgetTaskSnapshot(
                id: 90_003,
                workspaceId: 1,
                workspaceName: "App Store Demo",
                title: "Schedule customer announcement",
                boardName: "Product Launch",
                columnName: "In Progress",
                priority: "low",
                dueAt: calendar.date(byAdding: .hour, value: 33, to: startOfToday),
                startAt: nil,
                endAt: nil,
                checklistCount: 3,
                completedChecklistCount: 0,
                tags: ["Marketing"]
            ),
        ]
        let snapshot = WidgetAgendaSnapshot(
            generatedAt: generatedAt,
            state: .ready,
            scopeLabel: "App Store Demo",
            selectedWorkspaceName: "App Store Demo",
            message: nil,
            tasks: tasks
        )
        return WatchAppStoreScreenshotFixture(
            envelope: WatchAgendaEnvelope.bounded(
                snapshot: snapshot,
                phoneInstallationID: UUID(uuidString: "7AE7E67D-B57C-428C-B16A-D2FC83465DF4")!,
                revision: 1,
                transferredAt: generatedAt
            ),
            requestedTaskID: route == "task" ? representativeTaskID : nil
        )
    }
}
#endif
