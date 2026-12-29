import Foundation
#if canImport(WidgetKit)
import WidgetKit
#endif

@MainActor
protocol WidgetAgendaSnapshotWriting: AnyObject {
    func write(_ snapshot: WidgetAgendaSnapshot) throws
}

@MainActor
final class WidgetAgendaSnapshotFileWriter: WidgetAgendaSnapshotWriting {
    // WorkspaceStore owns this helper; avoid synthesized isolated teardown on
    // early iOS 26 runtimes (swift#88036). Snapshot publication stays explicit.
    nonisolated deinit {}

    func write(_ snapshot: WidgetAgendaSnapshot) throws {
        try WidgetAgendaSnapshotStore.write(snapshot)
        #if canImport(WidgetKit)
        WidgetCenter.shared.reloadAllTimelines()
        #endif
    }
}

extension WorkspaceStore {
    func refreshWidgetAgendaSnapshot(
        expectedAccountGeneration: UInt? = nil,
        expectedWorkspaceLoadGeneration: UInt? = nil
    ) async {
        let widgetGeneration = beginWidgetSnapshotOperation()
        let accountGeneration = expectedAccountGeneration ?? captureAccountOperationGeneration()
        let operationAPI = api
        guard isAuthenticated else {
            writeWidgetSnapshot(.signedOut)
            return
        }
        guard widgetOperationIsCurrent(
            accountGeneration: accountGeneration,
            workspaceLoadGeneration: expectedWorkspaceLoadGeneration
        ) else {
            return
        }
        if writeWidgetAccessSnapshotIfNeeded() {
            return
        }
        let labelOwner = widgetBoardLabelIdentity
        let taskRevision = taskDataRevision
        let allWorkspaces = showAgendaAcrossWorkspaces
        do {
            let verifyOwner = { [self] in
                try Task.checkCancellation()
                guard widgetOperationIsCurrent(
                    accountGeneration: accountGeneration,
                    workspaceLoadGeneration: expectedWorkspaceLoadGeneration,
                    widgetGeneration: widgetGeneration
                ), widgetBoardLabelIdentity == labelOwner,
                   taskDataRevision == taskRevision, showAgendaAcrossWorkspaces == allWorkspaces,
                   ObjectIdentifier(api as AnyObject) == ObjectIdentifier(operationAPI as AnyObject) else {
                    throw CancellationError()
                }
            }
            let snapshot = try await makeWidgetAgendaSnapshot(api: operationAPI, verifyOwner: verifyOwner)
            try verifyOwner()
            guard widgetOperationIsCurrent(
                accountGeneration: accountGeneration,
                workspaceLoadGeneration: expectedWorkspaceLoadGeneration
            ), isCurrentWidgetSnapshotOperation(widgetGeneration) else {
                return
            }
            widgetBoardLabelFailedOwner = nil
            if usesBoundedDiscoveryCatalogs {
                hostedWidgetSnapshot = snapshot
                hostedWidgetSnapshotOwner = hostedWidgetSnapshotIdentity
            }
            writeWidgetSnapshot(snapshot)
        } catch {
            guard !Self.isCancellation(error),
                  widgetOperationIsCurrent(
                accountGeneration: accountGeneration,
                workspaceLoadGeneration: expectedWorkspaceLoadGeneration
            ), isCurrentWidgetSnapshotOperation(widgetGeneration) else {
                return
            }
            guard widgetBoardLabelIdentity == labelOwner,
                  taskDataRevision == taskRevision, showAgendaAcrossWorkspaces == allWorkspaces,
                  ObjectIdentifier(api as AnyObject) == ObjectIdentifier(operationAPI as AnyObject) else { return }
            if let labelOwner {
                widgetBoardLabelFailedOwner = usesBoundedDiscoveryCatalogs ? hostedWidgetSnapshotIdentity : labelOwner
                widgetBoardLabelOwner = nil
                widgetBoardLabels = [:]
            }
            writeWidgetSnapshot(.unavailable(message: "Open Kanban Tasker to refresh your agenda."))
        }
    }

    func writeCachedWidgetAgendaSnapshot() {
        guard isAuthenticated else {
            _ = beginWidgetSnapshotOperation()
            writeWidgetSnapshot(.signedOut)
            return
        }
        if writeWidgetAccessSnapshotIfNeeded() {
            _ = beginWidgetSnapshotOperation()
            return
        }
        if usesBoundedDiscoveryCatalogs {
            guard let identity = hostedWidgetSnapshotIdentity else { return }
            if hostedWidgetSnapshotOwner != identity || hostedWidgetSnapshot == nil {
                scheduleWidgetLabelRefresh(owner: identity)
            }
            return
        }
        if let owner = widgetBoardLabelIdentity, widgetBoardLabelFailedOwner == owner { return }
        let snapshots = WidgetAgendaSnapshotStore.orderedTasks(tasks.compactMap(widgetTaskSnapshot))
        if let owner = widgetBoardLabelIdentity,
           snapshots.prefix(WatchAgendaEnvelope.maximumTaskCount).contains(where: { $0.boardName == nil }) {
            scheduleWidgetLabelRefresh(owner: owner)
            return
        }
        _ = beginWidgetSnapshotOperation()
        let snapshot = WidgetAgendaSnapshot(
            generatedAt: Date(),
            state: snapshots.isEmpty ? .empty : .ready,
            scopeLabel: selectedWorkspaceName,
            selectedWorkspaceName: selectedWorkspaceName,
            message: snapshots.isEmpty ? "No upcoming tasks." : nil,
            tasks: snapshots
        )
        writeWidgetSnapshot(snapshot)
    }

    private var widgetBoardLabelIdentity: String? {
        guard let owner = aiBoardScopeIdentity else { return nil }
        return "\(owner):\(ObjectIdentifier(authService as AnyObject)):\(workspaceLoadGeneration):\(discoveryMutationRevision)"
    }

    var hostedWidgetSnapshotIdentity: String? {
        guard let owner = widgetBoardLabelIdentity else { return nil }
        return "\(owner):\(taskDataRevision):\(showAgendaAcrossWorkspaces)"
    }

    // A widget read is not part of workspace admission. Publish independently,
    // using the same single-flight and ownership checks as cached widget writes.
    func scheduleWidgetAgendaAfterAccess() {
        scheduleWidgetLabelRefresh(owner: widgetRefreshOwner, retryFailed: true)
    }

    private var widgetRefreshOwner: String {
        if let identity = usesBoundedDiscoveryCatalogs ? hostedWidgetSnapshotIdentity : widgetBoardLabelIdentity {
            return identity
        }
        return "local:\(accountSessionGeneration):\(workspaceLoadGeneration):\(selectedWorkspaceId):\(ObjectIdentifier(api as AnyObject)):\(ObjectIdentifier(authService as AnyObject))"
    }

    private func scheduleWidgetLabelRefresh(owner: String, retryFailed: Bool = false) {
        guard deferredWidgetRefresh?.owner != owner, retryFailed || widgetBoardLabelFailedOwner != owner else { return }
        deferredWidgetRefresh?.task.cancel()
        let id = UUID()
        let flight = Task { [weak self] in
            guard let self else { return }
            defer {
                if deferredWidgetRefresh?.id == id { deferredWidgetRefresh = nil }
            }
            guard widgetRefreshOwner == owner,
                  !Task.isCancelled else { return }
            await refreshWidgetAgendaSnapshot()
        }
        deferredWidgetRefresh = (id, owner, flight)
    }

    func writeWidgetBillingUnavailableSnapshot() {
        setWidgetAgendaAccessState(.unavailable(
            message: "Billing is temporarily unavailable. Open Kanban Tasker to try again."
        ))
    }

    func writeWidgetWorkspaceAccessRequiredSnapshot() {
        setWidgetAgendaAccessState(.subscriptionRequired(
            message: "Open Kanban Tasker to review workspace access."
        ))
    }

    func writeWidgetWorkspaceUnavailableSnapshot() {
        setWidgetAgendaAccessState(.unavailable(
            message: "Workspace access is temporarily unavailable. Open Kanban Tasker to try again."
        ))
    }

    func allowWidgetAgendaContent() {
        setWidgetAgendaAccessState(.allowed)
    }

    func applyHostedWorkspaceAccessResolutionToWidget(
        _ resolution: HostedWorkspaceAccessResolution
    ) {
        let state: WidgetAgendaAccessState
        switch resolution.presentation {
        case .available:
            state = .allowed
        case .checking:
            state = .checking(
                message: "Workspace access is still being checked. Open Kanban Tasker to finish refreshing."
            )
        case .subscriptionRequired:
            state = .subscriptionRequired(
                message: "Open Kanban Tasker to review workspace access."
            )
        case .billingUnavailable:
            state = .unavailable(
                message: "Billing is temporarily unavailable. Open Kanban Tasker to try again."
            )
        case .workspaceUnavailable:
            state = .unavailable(
                message: "Workspace access is temporarily unavailable. Open Kanban Tasker to try again."
            )
        case .workspaceLimitReached:
            state = .unavailable(message: BillingFeatureGate(featureKey: "max_workspaces").title)
        }
        setWidgetAgendaAccessState(state)
    }

    private func setWidgetAgendaAccessState(_ state: WidgetAgendaAccessState) {
        guard widgetAgendaAccessState != state else { return }
        widgetAgendaAccessState = state
        deferredWidgetRefresh?.task.cancel()
        deferredWidgetRefresh = nil
        pendingDueTaskLinkID = nil
        _ = beginWidgetSnapshotOperation()
        guard isAuthenticated else {
            writeWidgetSnapshot(.signedOut)
            return
        }
        switch state {
        case .allowed:
            break
        case .checking(let message):
            writeWidgetSnapshot(.checking(message: message))
        case .unavailable(let message):
            writeWidgetSnapshot(.unavailable(message: message))
        case .subscriptionRequired(let message):
            writeWidgetSnapshot(.locked(message: message))
        }
    }

    func openWidgetTask(taskId: Int, workspaceId: Int?) async {
        await openDueTaskDeepLink(taskId: taskId, workspaceId: workspaceId, missingMessage: "Task could not be opened.")
    }

    func openNotificationTask(taskId: Int, workspaceId: Int?) async {
        await openDueTaskDeepLink(taskId: taskId, workspaceId: workspaceId, missingMessage: "That task is no longer available.")
    }

    private func openDueTaskDeepLink(taskId: Int, workspaceId: Int?, missingMessage: String) async {
        guard permitsWidgetAgendaOperations else { return }
        // Refreshing the widget's content does not supersede a user's navigation.
        // A newer tap or an access transition does, even if access is later restored.
        let linkID = UUID()
        pendingDueTaskLinkID = linkID
        defer {
            if pendingDueTaskLinkID == linkID { pendingDueTaskLinkID = nil }
        }

        let accountGeneration = captureAccountOperationGeneration()
        let operationAPI = api
        let workspaceGeneration = workspaceLoadGeneration
        let selectedWorkspace = selectedWorkspaceId
        let authIdentity = ObjectIdentifier(authService as AnyObject)
        let authGeneration = authService.sessionGeneration
        let userID = authService.currentUser?.id
        let editorOpenID = taskEditorOperationIdentity
        let usesMetadata = usesBoundedDiscoveryCatalogs

        func ownerIsCurrent() -> Bool {
            widgetOperationIsCurrent(
                accountGeneration: accountGeneration,
                workspaceLoadGeneration: workspaceGeneration
            ) && pendingDueTaskLinkID == linkID && permitsWidgetAgendaOperations
                && ObjectIdentifier(api as AnyObject) == ObjectIdentifier(operationAPI as AnyObject)
                && ObjectIdentifier(authService as AnyObject) == authIdentity
                && authService.sessionGeneration == authGeneration
                && authService.currentUser?.id == userID
                && selectedWorkspaceId == selectedWorkspace
                && taskEditorOperationIdentity == editorOpenID
                && usesBoundedDiscoveryCatalogs == usesMetadata
                && !Task.isCancelled
        }
        requestedAppPage = .today

        let resolvedWorkspaceId = workspaceId ?? selectedWorkspaceId
        if !usesMetadata, resolvedWorkspaceId == selectedWorkspaceId,
           let task = tasks.first(where: { $0.id == taskId }) {
            guard ownerIsCurrent() else { return }
            await openTask(task)
            return
        }
        do {
            guard ownerIsCurrent() else { return }
            var task: KanbanTask
            if usesMetadata {
                task = try await operationAPI.getTaskMetadata(taskId: taskId, workspaceId: resolvedWorkspaceId)
            } else {
                task = try await operationAPI.getTask(taskId: taskId, workspaceId: resolvedWorkspaceId)
            }
            guard ownerIsCurrent() else { return }
            guard task.id == taskId, task.boardId > 0,
                  task.workspaceId == nil || task.workspaceId == resolvedWorkspaceId else {
                errorMessage = missingMessage
                return
            }
            if usesMetadata {
                task.workspaceId = resolvedWorkspaceId
                await openVerifiedAgendaTask(task, workspaceId: resolvedWorkspaceId,
                                             expectedAccountGeneration: accountGeneration, expectedOpenID: editorOpenID)
            } else {
                await openTask(task)
            }
        } catch {
            guard !Self.isCancellation(error), ownerIsCurrent() else { return }
            errorMessage = (error as? APIError)?.statusCode == 404
                ? missingMessage : APIError.userFacingMessage(for: error)
        }
    }

    private func widgetOperationIsCurrent(
        accountGeneration: UInt,
        workspaceLoadGeneration: UInt? = nil,
        widgetGeneration: UInt? = nil
    ) -> Bool {
        do {
            try ensureAccountOperationIsCurrent(accountGeneration)
            guard isCurrentWorkspaceLoad(
                accountGeneration: accountGeneration,
                loadGeneration: workspaceLoadGeneration
            ) else {
                return false
            }
            if let widgetGeneration {
                guard isCurrentWidgetSnapshotOperation(widgetGeneration),
                      permitsWidgetAgendaOperations
                else {
                    return false
                }
            }
            return true
        } catch {
            return false
        }
    }

    private var permitsWidgetAgendaOperations: Bool {
        isAuthenticated && effectiveWidgetAgendaAccessState == .allowed
    }

    private var effectiveWidgetAgendaAccessState: WidgetAgendaAccessState {
        switch widgetAgendaAccessState {
        case .checking, .unavailable, .subscriptionRequired:
            return widgetAgendaAccessState
        case .allowed:
            break
        }

        switch workspaceAccessState {
        case .available:
            break
        case .subscriptionRequired(let message):
            return .subscriptionRequired(message: message)
        case .billingUnavailable(let issue):
            return .unavailable(message: issue.message)
        }

        if case .failed(let message) = workspaceBootstrapState {
            return .unavailable(message: message)
        }

        guard workspaceBootstrapState == .ready,
              hasCompletedInitialAccessCheck
        else {
            return .unavailable(
                message: "Workspace access is still being checked. Open Kanban Tasker to finish refreshing."
            )
        }
        return .allowed
    }

    @discardableResult
    private func writeWidgetAccessSnapshotIfNeeded() -> Bool {
        switch effectiveWidgetAgendaAccessState {
        case .allowed:
            return false
        case .checking(let message):
            writeWidgetSnapshot(.checking(message: message))
            return true
        case .unavailable(let message):
            writeWidgetSnapshot(.unavailable(message: message))
            return true
        case .subscriptionRequired(let message):
            writeWidgetSnapshot(.locked(message: message))
            return true
        }
    }

    private func makeWidgetAgendaSnapshot(
        api operationAPI: any KanbanAPIProviding,
        verifyOwner: () throws -> Void
    ) async throws -> WidgetAgendaSnapshot {
        if usesBoundedDiscoveryCatalogs {
            let query = WidgetAgendaQuery(scope: showAgendaAcrossWorkspaces ? .all : .current,
                workspaceID: showAgendaAcrossWorkspaces ? nil : selectedWorkspaceId,
                asOf: Date(), timeZoneID: TimeZone.current.identifier)
            try verifyOwner()
            let page = try await operationAPI.getWidgetAgendaPage(query)
            try verifyOwner()
            guard let total = page.totalCount, total >= page.items.count, page.items.count <= 20,
                  !page.collectionVersion.isEmpty else {
                throw APIError.requestFailed(502, "The scheduled agenda could not be reconciled.")
            }
            let rows = page.items.compactMap(widgetTaskSnapshot)
            guard rows.count == page.items.count, page.items.allSatisfy({ $0.steps == nil }),
                  Set(page.items.map(\.id)).count == page.items.count else {
                throw APIError.requestFailed(502, "The scheduled agenda could not be reconciled.")
            }
            return WidgetAgendaSnapshot(generatedAt: query.asOf, state: total == 0 ? .empty : .ready,
                scopeLabel: showAgendaAcrossWorkspaces ? "All workspaces" : selectedWorkspaceName,
                selectedWorkspaceName: selectedWorkspaceName, message: total == 0 ? "No upcoming tasks." : nil,
                tasks: rows, totalTaskCount: total, isServerOrdered: true)
        }
        let snapshots: [WidgetTaskSnapshot]
        let scopeLabel: String
        if showAgendaAcrossWorkspaces {
            let agenda = try await operationAPI.getTodayAgenda(AgendaQuery(
                scope: .all,
                workspaceId: nil,
                date: Date(),
                from: nil,
                to: nil,
                query: nil,
                priority: nil,
                includeArchived: false
            ))
            snapshots = uniqueWidgetTasks(agenda.overdue + agenda.dueToday + agenda.upcoming)
            scopeLabel = "All workspaces"
        } else {
            snapshots = tasks.compactMap(widgetTaskSnapshot)
            scopeLabel = selectedWorkspaceName
        }
        var ordered = WidgetAgendaSnapshotStore.orderedTasks(snapshots)
        if !showAgendaAcrossWorkspaces, let owner = widgetBoardLabelIdentity {
            ordered = try await resolvingDisplayedWidgetBoardLabels(
                ordered, owner: owner, api: operationAPI, verifyOwner: verifyOwner
            )
        }
        return WidgetAgendaSnapshot(
            generatedAt: Date(),
            state: ordered.isEmpty ? .empty : .ready,
            scopeLabel: scopeLabel,
            selectedWorkspaceName: selectedWorkspaceName,
            message: ordered.isEmpty ? "No upcoming tasks." : nil,
            tasks: ordered
        )
    }

    private func resolvingDisplayedWidgetBoardLabels(
        _ ordered: [WidgetTaskSnapshot], owner: String,
        api operationAPI: any KanbanAPIProviding, verifyOwner: () throws -> Void
    ) async throws -> [WidgetTaskSnapshot] {
        try verifyOwner()
        let workspaceID = selectedWorkspaceId
        let displayed = ordered.prefix(WatchAgendaEnvelope.maximumTaskCount)
        let displayedTaskIDs = Set(displayed.map(\.id))
        let displayedTasks = tasks.filter { displayedTaskIDs.contains($0.id) }
        let boardByTask = Dictionary(uniqueKeysWithValues: displayedTasks.map { ($0.id, $0.boardId) })
        let visibleBoardIDs = Set(displayedTasks.map(\.boardId))
        var labels = widgetBoardLabelOwner == owner ? widgetBoardLabels : [:]
        labels = labels.filter { visibleBoardIDs.contains($0.key) }
        var requested = Set<Int>()
        for row in displayed where row.boardName == nil {
            guard row.workspaceId == workspaceID, let boardID = boardByTask[row.id], boardID > 0 else {
                throw APIError.requestFailed(502, "Agenda board context could not be reconciled.")
            }
            guard labels[boardID] == nil, requested.insert(boardID).inserted else { continue }
            try verifyOwner()
            let board = try await operationAPI.getEditorBoard(workspaceID: workspaceID, boardID: boardID)
            try verifyOwner()
            guard board.id == boardID, board.workspaceId == workspaceID else {
                throw APIError.requestFailed(502, "Agenda board context could not be reconciled.")
            }
            labels[boardID] = board.name
        }
        try verifyOwner()
        widgetBoardLabelOwner = owner
        widgetBoardLabels = labels
        widgetBoardLabelFailedOwner = nil
        var result = ordered
        for index in result.indices.prefix(WatchAgendaEnvelope.maximumTaskCount) where result[index].boardName == nil {
            if let boardID = boardByTask[result[index].id] { result[index].boardName = labels[boardID] }
        }
        return result
    }

    private func uniqueWidgetTasks(_ tasks: [KanbanTask]) -> [WidgetTaskSnapshot] {
        var seen = Set<Int>()
        var snapshots: [WidgetTaskSnapshot] = []
        for task in tasks where seen.insert(task.id).inserted {
            if let snapshot = widgetTaskSnapshot(task) {
                snapshots.append(snapshot)
            }
        }
        return snapshots
    }

    private func widgetTaskSnapshot(_ task: KanbanTask) -> WidgetTaskSnapshot? {
        guard task.isActive, task.finishedAt == nil, task.dueAt != nil || task.startAt != nil else {
            return nil
        }
        return WidgetTaskSnapshot(
            id: task.id,
            workspaceId: task.workspaceId ?? selectedWorkspaceId,
            workspaceName: task.workspaceName ?? selectedWorkspaceName,
            title: task.title,
            boardName: task.boardName ?? cachedWidgetBoardName(task.boardId)
                ?? legacyWidgetBoardName(task.boardId),
            columnName: task.columnName ?? task.category,
            priority: task.colorKey ?? task.priority,
            dueAt: task.dueAt,
            startAt: task.startAt,
            endAt: task.endAt,
            checklistCount: task.effectiveChecklistCount > 0 ? task.effectiveChecklistCount : nil,
            completedChecklistCount: task.effectiveChecklistCount > 0 ? task.effectiveCompletedChecklistCount : nil,
            tags: task.tagList,
            taskDescription: task.description,
            checklistItems: task.steps?.sorted { left, right in
                if left.position != right.position {
                    return left.position < right.position
                }
                return left.id < right.id
            }.map {
                WidgetChecklistItemSnapshot(
                    id: $0.id,
                    title: $0.title,
                    isComplete: $0.isComplete,
                    position: $0.position
                )
            }
        )
    }

    private func cachedWidgetBoardName(_ boardID: Int) -> String? {
        guard let owner = widgetBoardLabelIdentity, widgetBoardLabelOwner == owner else { return nil }
        return widgetBoardLabels[boardID]
    }

    private func legacyWidgetBoardName(_ boardID: Int) -> String? {
        guard !usesBoundedDiscoveryCatalogs else { return nil }
        return boards.first(where: { $0.id == boardID })?.name
    }

    private func writeWidgetSnapshot(_ snapshot: WidgetAgendaSnapshot) {
        do {
            try widgetSnapshotWriter.write(snapshot)
        } catch {
            #if DEBUG
            print("[WidgetAgenda] Failed to write snapshot: \(error.localizedDescription)")
            #endif
        }
    }
}
