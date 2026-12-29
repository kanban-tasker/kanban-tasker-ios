import Foundation
import Observation

@MainActor
@Observable
final class KoraPresentationCoordinator {
    // Avoid synthesized isolated teardown on early iOS 26 runtimes (swift#88036).
    nonisolated deinit {}

    private(set) var viewModel = AIChatViewModel()
    var isPresented = false
    private var hasAppliedAuthoritativeAccessDenial = false
    private var taskLinkRequestID: UUID?
    private var pendingTaskNavigation: PendingTaskNavigation?

    private struct PendingTaskNavigation {
        let model: AIChatViewModel
        let conversationID: Int64?
        let messageID: UUID
        let workspaceID: Int
        let accountGeneration: UInt
        let workspaceGeneration: UInt
        let operationAPI: any KanbanAPIProviding
        let authIdentity: ObjectIdentifier
        let authSessionGeneration: UInt64
        let userID: Int?
        let editorOpenID: UUID?
        let usesMetadata: Bool
        var task: KanbanTask?
    }

    func present(boardId: Int? = nil) {
        if viewModel.selectedConversation == nil,
           viewModel.messages.isEmpty,
           !viewModel.isBusy {
            viewModel.selectedBoardId = boardId
        }
        isPresented = true
    }

    func dismiss() {
        taskLinkRequestID = nil
        isPresented = false
    }

    func openTaskLink(_ url: URL, messageID: UUID, using store: WorkspaceStore, waitsForDismissal: Bool) async {
        guard taskLinkRequestID == nil, pendingTaskNavigation == nil else { return }
        guard let message = viewModel.messages.first(where: { $0.id == messageID }),
              let target = KoraReadResult.taskLink(url, in: message),
              target.workspaceId == viewModel.selectedConversation?.workspaceId,
              store.selectedWorkspaceId == target.workspaceId,
              store.isAuthenticated, !store.isWorkspaceAccessLocked
        else {
            viewModel.errorMessage = "This task link is unavailable in the current conversation or workspace."
            return
        }
        let requestID = UUID()
        taskLinkRequestID = requestID
        defer { if taskLinkRequestID == requestID { taskLinkRequestID = nil } }
        var pending = PendingTaskNavigation(
            model: viewModel, conversationID: viewModel.selectedConversation?.id, messageID: messageID,
            workspaceID: target.workspaceId, accountGeneration: store.captureAccountOperationGeneration(),
            workspaceGeneration: store.workspaceLoadGeneration,
            operationAPI: store.api,
            authIdentity: ObjectIdentifier(store.authService as AnyObject),
            authSessionGeneration: store.authService.sessionGeneration,
            userID: store.authService.currentUser?.id,
            editorOpenID: store.taskEditorOperationIdentity,
            usesMetadata: store.usesBoundedDiscoveryCatalogs
        )
        viewModel.errorMessage = nil
        do {
            guard navigationIsCurrent(pending, store: store) else { return }
            let task: KanbanTask
            if pending.usesMetadata {
                task = try await pending.operationAPI.getTaskMetadata(taskId: target.taskId, workspaceId: target.workspaceId)
            } else {
                task = try await pending.operationAPI.getTask(taskId: target.taskId, workspaceId: target.workspaceId)
            }
            guard taskLinkRequestID == requestID, navigationIsCurrent(pending, store: store) else { return }
            guard task.id == target.taskId, task.boardId > 0,
                  task.workspaceId == nil || task.workspaceId == target.workspaceId
            else {
                viewModel.errorMessage = "That task is no longer available."
                return
            }
            pending.task = task
            pendingTaskNavigation = pending
            // On iPhone, wait for the actual full-screen-cover dismissal before
            // asking the shell to present its existing task editor.
            dismiss()
            if !waitsForDismissal { await completeTaskNavigation(using: store) }
        } catch {
            guard taskLinkRequestID == requestID, navigationIsCurrent(pending, store: store) else { return }
            if let apiError = error as? APIError,
               apiError.statusCode == 404 || apiError.statusCode == 410 {
                // A saved search can outlive its task. The generic API mapper
                // treats empty workspace 404s as missing feature routes, which
                // incorrectly tells the user to update the app in this context.
                viewModel.errorMessage = "This task is no longer available. It may have been deleted or you may no longer have access."
            } else {
                viewModel.errorMessage = APIError.userFacingMessage(for: error)
            }
        }
    }

    func completeTaskNavigation(using store: WorkspaceStore) async {
        guard let pending = pendingTaskNavigation else { return }
        pendingTaskNavigation = nil
        guard navigationIsCurrent(pending, store: store), let task = pending.task else { return }
        await store.openVerifiedKoraTask(task, workspaceId: pending.workspaceID)
    }

    private func navigationIsCurrent(_ pending: PendingTaskNavigation, store: WorkspaceStore) -> Bool {
        dataOwnerIsCurrent(pending, store: store) && pending.model === viewModel
            && viewModel.selectedConversation?.id == pending.conversationID
            && viewModel.messages.contains(where: { $0.id == pending.messageID })
            && store.workspaceLoadGeneration == pending.workspaceGeneration
            && store.selectedWorkspaceId == pending.workspaceID
            && store.isAuthenticated && !store.isWorkspaceAccessLocked
    }

    private func dataOwnerIsCurrent(_ pending: PendingTaskNavigation, store: WorkspaceStore) -> Bool {
        !Task.isCancelled
            && store.captureAccountOperationGeneration() == pending.accountGeneration
            && ObjectIdentifier(store.api as AnyObject) == ObjectIdentifier(pending.operationAPI as AnyObject)
            && ObjectIdentifier(store.authService as AnyObject) == pending.authIdentity
            && store.authService.sessionGeneration == pending.authSessionGeneration
            && store.authService.currentUser?.id == pending.userID
            && store.taskEditorOperationIdentity == pending.editorOpenID
            && store.usesBoundedDiscoveryCatalogs == pending.usesMetadata
    }

    func reconcileAccess(
        _ access: BillingFeatureAccess,
        defersAuthoritativeCleanup: Bool
    ) {
        switch access {
        case .allowed:
            hasAppliedAuthoritativeAccessDenial = false
        case .checking, .unavailable:
            break
        case .requiresPersonal:
            guard !defersAuthoritativeCleanup,
                  !hasAppliedAuthoritativeAccessDenial
            else {
                return
            }
            hasAppliedAuthoritativeAccessDenial = true
            viewModel.clearForAuthoritativeAccessDenial()
        }
    }

    func reset() {
        taskLinkRequestID = nil
        pendingTaskNavigation = nil
        isPresented = false
        hasAppliedAuthoritativeAccessDenial = false
        viewModel = AIChatViewModel()
    }
}
