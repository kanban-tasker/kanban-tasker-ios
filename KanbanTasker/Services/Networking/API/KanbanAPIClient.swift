import Foundation

/// A positive decision permits workspace discovery only. Plan, credits and
/// membership are authoritative only in their respective full responses.
nonisolated struct BillingStartupAccess: Decodable, Sendable {
    let workspaceAccess: Bool
    let billingEnabled: Bool
}

protocol MicrosoftTodoConnectionAPIProviding: Sendable {
    func startMicrosoftTodoConnect(returnURL: URL) async throws -> ProviderAuthorizeURL
    func refreshMicrosoftTodo() async throws -> MicrosoftTodoSnapshot
}

protocol AppleTransactionServicing: Sendable {
    func applyMissedApplePurchase(_ proof: AppleSignedProof, accountScope: String) async throws -> AppleMissedPurchaseResponse
    func getApplePurchaseContext() async throws -> ApplePurchaseContextResponse
    func resolveAppleTransaction(_ proof: AppleSignedProof) async throws -> AppleResolution
    func recoverAppleSubscription(_ proof: AppleSignedProof, accountScope: String) async throws -> AppleTransactionVerifyResponse
    func verifyAppleProof(_ proof: AppleSignedProof, accountScope: String) async throws -> AppleTransactionVerifyResponse
    func verifyAppleTransaction(signedTransactionInfo: String?, transactionId: String?) async throws -> AppleTransactionVerifyResponse
}

extension AppleTransactionServicing {
    func applyMissedApplePurchase(_ proof: AppleSignedProof, accountScope: String) async throws -> AppleMissedPurchaseResponse {
        throw BillingServiceError.resolution(.unsupported)
    }
}

protocol KanbanAPIProviding: AnnouncementAPIProviding, AppleTransactionServicing, AiAvailabilityProviding, MicrosoftTodoConnectionAPIProviding, AgendaPagingAPIProviding, CalendarPagingAPIProviding, MyPlatePagingAPIProviding, TaskEditorCatalogAPIProviding, TaskEditorTagCatalogAPIProviding, SchedulerPagingAPIProviding, DiscoveryCatalogAPIProviding, TaskAttachmentPagingAPIProviding, AiWorkspaceContextAPIProviding, ListPagingAPIProviding, TaskStepPagingAPIProviding, WidgetAgendaAPIProviding, AiHistoryAPIProviding {
    func getWorkspaces() async throws -> [Workspace]
    func getWorkspaces(includeArchived: Bool) async throws -> [Workspace]
    func getWorkspace(_ workspaceId: Int) async throws -> Workspace
    func ensureDefaultWorkspace() async throws -> Workspace
    func ensureDefaultWorkspace(admission: @escaping @MainActor @Sendable () throws -> Void) async throws -> Workspace
    func saveWorkspace(_ workspace: Workspace) async throws -> Workspace
    func archiveWorkspace(_ workspaceId: Int) async throws
    func restoreWorkspace(_ workspaceId: Int) async throws -> Workspace
    func getWorkspaceDeletionImpact(_ workspaceId: Int) async throws -> WorkspaceDeletionImpact
    func deleteWorkspacePermanently(_ workspaceId: Int) async throws
    func createWorkspaceExport(_ workspaceId: Int) async throws -> WorkspaceExportJob
    func getWorkspaceExport(_ exportId: UUID) async throws -> WorkspaceExportJob
    func getWorkspaceExportDownloadLink(_ exportId: UUID) async throws -> WorkspaceExportDownloadLink
    func cancelWorkspaceExport(_ exportId: UUID) async throws
    func getBoards(workspaceId: Int) async throws -> [Board]
    func saveBoard(_ board: Board, workspaceId: Int) async throws -> Board
    func deleteBoard(_ boardId: Int, workspaceId: Int) async throws
    func getColumns(boardId: Int, workspaceId: Int) async throws -> [KanbanColumn]
    func getConfiguredColumnPage(boardId: Int, page: BoardPageRequest, workspaceId: Int) async throws -> ConfiguredColumnPage
    func writeColumn(_ request: ColumnWriteRequest, workspaceId: Int) async throws -> ColumnMutationResult
    func removeColumn(boardId: Int, columnId: Int, request: ColumnRemoveRequest, workspaceId: Int) async throws -> ColumnMutationResult
    func positionColumns(boardId: Int, request: ColumnOrderRequest, workspaceId: Int) async throws -> ColumnMutationResult
    func getTasks(options: TaskSearchOptions, workspaceId: Int) async throws -> [KanbanTask]
    func getBoardTaskPage(boardId: Int, effectiveColumnId: Int, query: String?, page: BoardPageRequest, workspaceId: Int) async throws -> BoardTaskPage
    func getBoardColumnPage(boardId: Int, query: String?, page: BoardPageRequest, workspaceId: Int) async throws -> BoardColumnPage
    func getTask(taskId: Int, workspaceId: Int) async throws -> KanbanTask
    func getTaskMetadata(taskId: Int, workspaceId: Int) async throws -> KanbanTask
    func saveTask(_ task: KanbanTask, workspaceId: Int) async throws -> KanbanTask
    func moveTask(taskId: Int, request: MoveTaskRequest, workspaceId: Int) async throws -> MoveTaskResult
    func moveTask(taskId: Int, request: MoveTaskRequest, workspaceId: Int,
                  admission: @escaping @MainActor @Sendable () throws -> Void) async throws -> MoveTaskResult
    func archiveTask(_ taskId: Int, workspaceId: Int) async throws
    func deleteTask(_ taskId: Int, workspaceId: Int) async throws
    func getSteps(taskId: Int, workspaceId: Int) async throws -> [TaskStep]
    func saveStep(_ step: TaskStep, workspaceId: Int) async throws -> TaskStep
    func reorderSteps(taskId: Int, orderedStepIds: [Int]) async throws
    func deleteStep(taskId: Int, stepId: Int, workspaceId: Int) async throws
    func getTaskActivityPage(taskId: Int, page: BoardPageRequest, workspaceId: Int) async throws -> CollectionPageResponse<TaskActivityEntry>
    func addTaskActivity(taskId: Int, body: String, workspaceId: Int) async throws -> TaskActivityEntry
    func updateTaskActivity(taskId: Int, activityId: Int, body: String, workspaceId: Int) async throws -> TaskActivityEntry
    func deleteTaskActivity(taskId: Int, activityId: Int, workspaceId: Int) async throws
    func getTaskAttachments(taskId: Int, workspaceId: Int) async throws -> [TaskAttachment]
    func createAttachmentUpload(taskId: Int, request: CreateAttachmentUploadRequest, workspaceId: Int) async throws -> AttachmentUploadSession
    func completeAttachmentUpload(taskId: Int, attachmentId: Int, request: CompleteAttachmentUploadRequest, workspaceId: Int) async throws -> TaskAttachment
    func cancelAttachmentUpload(taskId: Int, attachmentId: Int, workspaceId: Int) async throws
    func getAttachmentDownloadLink(taskId: Int, attachmentId: Int, workspaceId: Int) async throws -> AttachmentDownloadLink
    func deleteAttachment(taskId: Int, attachmentId: Int, workspaceId: Int) async throws
    func getTags(workspaceId: Int) async throws -> [TaskTag]
    func saveTag(_ tag: TaskTag, workspaceId: Int) async throws -> TaskTag
    func deleteTag(_ tagId: Int, removeFromTasks: Bool, workspaceId: Int) async throws
    func getLists(workspaceId: Int) async throws -> [TaskList]
    func saveList(_ list: TaskList, workspaceId: Int) async throws -> TaskList
    func deleteList(_ listId: Int, workspaceId: Int) async throws
    func getListItems(listId: Int, options: TaskListItemSearchOptions, workspaceId: Int) async throws -> [TaskListItem]
    func saveListItem(listId: Int, item: TaskListItem, workspaceId: Int) async throws -> TaskListItem
    func deleteListItem(listId: Int, itemId: Int, workspaceId: Int) async throws
    func toggleListItem(listId: Int, itemId: Int, isCompleted: Bool, workspaceId: Int) async throws -> TaskListItem
    func reorderListItems(listId: Int, orderedItemIds: [Int], workspaceId: Int) async throws
    func convertListItemToTask(listId: Int, itemId: Int, boardId: Int, columnName: String?, workspaceId: Int) async throws -> KanbanTask
    func convertTaskToListItem(listId: Int, taskId: Int, workspaceId: Int) async throws -> TaskListItem
    func getTodayAgenda(_ query: AgendaQuery) async throws -> TodayAgenda
    func getMyPlateAgenda(_ query: AgendaQuery) async throws -> MyPlateAgenda
    func getCalendarAgenda(_ query: AgendaQuery) async throws -> CalendarAgenda
    func getAuthUser() async throws -> KanbanAuthUser
    func getLinkedIdentities() async throws -> [UserIdentity]
    func getAccountDeletionSummary() async throws -> AccountDeletionSummary
    func deleteAccount(_ request: AccountDeletionRequest) async throws -> AccountDeletionResult
    func disconnectMicrosoftTodo() async throws -> MicrosoftTodoStatus
    func getMicrosoftTodoStatus() async throws -> MicrosoftTodoStatus
    func getMicrosoftTodoLists() async throws -> [MicrosoftTodoList]
    func getMicrosoftTodoTasks() async throws -> [MicrosoftTodoTask]
    func setMicrosoftTodoCompleted(listId: String, taskId: String, isCompleted: Bool) async throws -> MicrosoftTodoTask
    func importMicrosoftTodoTask(listId: String, taskId: String, options: MicrosoftTodoAddOptions) async throws -> KanbanTask
    func importMicrosoftTodoTasks(_ request: MicrosoftTodoBulkImportRequest) async throws -> MicrosoftTodoBulkResult
    func chat(_ request: AiChatRequest, workspaceId: Int) async throws -> AiChatResponse
    func getAiConversations(workspaceId: Int) async throws -> [AiConversationSummary]
    func createAiConversation(_ request: CreateAiConversationRequest, workspaceId: Int) async throws -> AiConversationDetail
    func getAiConversation(_ conversationId: Int64, workspaceId: Int) async throws -> AiConversationDetail
    func deleteAiConversation(_ conversationId: Int64, workspaceId: Int) async throws
    func sendAiConversationMessage(_ conversationId: Int64, request: SendAiConversationMessageRequest, workspaceId: Int) async throws -> SendAiConversationMessageResponse
    func executeAiConversationAction(_ conversationId: Int64, actionId: Int64, workspaceId: Int) async throws -> ExecuteAiConversationActionResponse
    func deleteAllAiConversations() async throws
    func submitFeedback(_ request: SubmitUserFeedbackRequest) async throws -> UserFeedback
    func getFeedbackScreenshotConfig() async throws -> FeedbackScreenshotConfig
    func createFeedbackSubmission(_ request: CreateFeedbackSubmissionRequest) async throws -> FeedbackSubmission
    func completeFeedbackSubmission(_ feedbackId: Int64) async throws -> UserFeedback
    func cancelFeedbackSubmission(_ feedbackId: Int64) async throws
    func getBillingOverview(refresh: Bool) async throws -> BillingOverview
    func getBillingStartupAccess() async throws -> BillingStartupAccess?
    func getBillingPlans() async throws -> [BackendBillingPlan]
    func getBillingStatus(refresh: Bool) async throws -> BackendBillingStatus
    func getBillingEntitlements(refresh: Bool) async throws -> BackendBillingEntitlements
    func getBillingUsageSummary(meterCode: String?) async throws -> BillingUsageSummary
    func getBillingStorageUsage() async throws -> AttachmentStorageUsage
    func quoteAiChatUsage(_ request: AiChatRequest) async throws -> BillingUsageQuoteResponse
    func createBillingPortal(returnURL: URL) async throws -> BillingPortalResponse
    func getApplePurchaseContext() async throws -> ApplePurchaseContextResponse
    func resolveAppleTransaction(_ proof: AppleSignedProof) async throws -> AppleResolution
    func verifyAppleTransaction(signedTransactionInfo: String?, transactionId: String?) async throws -> AppleTransactionVerifyResponse
    func getNotificationPushConfig() async throws -> NotificationPushConfig
    func getNotificationPushEndpoints() async throws -> [NotificationPushEndpoint]
    func registerNotificationPushEndpoint(_ request: RegisterNotificationPushEndpointRequest) async throws -> NotificationPushEndpoint
    func unregisterNotificationPushEndpoint(_ request: UnregisterNotificationPushEndpointRequest) async throws
    func deleteNotificationPushEndpoint(_ endpointId: Int64) async throws
    func getNotificationPreferences() async throws -> NotificationPreferences
    func updateNotificationPreferences(_ request: UpdateNotificationPreferencesRequest) async throws -> NotificationPreferences
}

extension KanbanAPIProviding {
    func getTaskActivityPage(taskId: Int, page: BoardPageRequest, workspaceId: Int) async throws -> CollectionPageResponse<TaskActivityEntry> {
        throw APIError.requestFailed(501, "Activity paging is not supported by this API client.")
    }

    func getConfiguredColumnPage(boardId: Int, page: BoardPageRequest, workspaceId: Int) async throws -> ConfiguredColumnPage {
        throw APIError.requestFailed(501, "Column paging is not supported by this API client.")
    }

    func writeColumn(_ request: ColumnWriteRequest, workspaceId: Int) async throws -> ColumnMutationResult {
        throw APIError.requestFailed(501, "Guarded column editing is not supported by this API client.")
    }

    func removeColumn(boardId: Int, columnId: Int, request: ColumnRemoveRequest, workspaceId: Int) async throws -> ColumnMutationResult {
        throw APIError.requestFailed(501, "Guarded column editing is not supported by this API client.")
    }

    func positionColumns(boardId: Int, request: ColumnOrderRequest, workspaceId: Int) async throws -> ColumnMutationResult {
        throw APIError.requestFailed(501, "Guarded column ordering is not supported by this API client.")
    }

    func getBoardTaskPage(boardId: Int, effectiveColumnId: Int, query: String?,
        page: BoardPageRequest, workspaceId: Int) async throws -> BoardTaskPage {
        throw APIError.requestFailed(501, "Board paging is not supported by this API client.")
    }

    func getBoardColumnPage(boardId: Int, query: String?, page: BoardPageRequest,
        workspaceId: Int) async throws -> BoardColumnPage {
        throw APIError.requestFailed(501, "Board paging is not supported by this API client.")
    }
    func getTask(taskId: Int, workspaceId: Int) async throws -> KanbanTask {
        throw APIError.requestFailed(501, "Exact task lookup is not supported by this API client.")
    }

    func getTaskMetadata(taskId: Int, workspaceId: Int) async throws -> KanbanTask {
        throw APIError.requestFailed(501, "Exact task metadata is not supported by this API client.")
    }

    func moveTask(taskId: Int, request: MoveTaskRequest, workspaceId: Int,
                  admission: @escaping @MainActor @Sendable () throws -> Void) async throws -> MoveTaskResult {
        try admission()
        return try await moveTask(taskId: taskId, request: request, workspaceId: workspaceId)
    }

    func getApplePurchaseContext() async throws -> ApplePurchaseContextResponse {
        throw APIError.requestFailed(501, "Apple purchase context is not supported by this API client.")
    }

    func resolveAppleTransaction(_ proof: AppleSignedProof) async throws -> AppleResolution {
        throw APIError.requestFailed(501, "Apple transaction resolution is unavailable.")
    }

    func verifyAppleProof(_ proof: AppleSignedProof, accountScope: String) async throws -> AppleTransactionVerifyResponse {
        throw APIError.requestFailed(501, "Account-scoped Apple verification is unavailable.")
    }

    func recoverAppleSubscription(_ proof: AppleSignedProof, accountScope: String) async throws -> AppleTransactionVerifyResponse {
        throw APIError.requestFailed(501, "Apple subscription recovery is unavailable.")
    }

    func getWorkspaces(includeArchived: Bool) async throws -> [Workspace] {
        try await getWorkspaces()
    }

    func restoreWorkspace(_ workspaceId: Int) async throws -> Workspace {
        throw APIError.requestFailed(501, "Workspace restore is not supported by this API client.")
    }

    func getWorkspaceDeletionImpact(_ workspaceId: Int) async throws -> WorkspaceDeletionImpact {
        throw APIError.requestFailed(501, "Workspace deletion review is not supported by this API client.")
    }

    func deleteWorkspacePermanently(_ workspaceId: Int) async throws {
        throw APIError.requestFailed(501, "Permanent workspace deletion is not supported by this API client.")
    }

    func createWorkspaceExport(_ workspaceId: Int) async throws -> WorkspaceExportJob {
        throw APIError.requestFailed(501, "Workspace export is not supported by this API client.")
    }

    func getWorkspaceExport(_ exportId: UUID) async throws -> WorkspaceExportJob {
        throw APIError.requestFailed(501, "Workspace export is not supported by this API client.")
    }

    func getWorkspaceExportDownloadLink(_ exportId: UUID) async throws -> WorkspaceExportDownloadLink {
        throw APIError.requestFailed(501, "Workspace export is not supported by this API client.")
    }

    func cancelWorkspaceExport(_ exportId: UUID) async throws {
        throw APIError.requestFailed(501, "Workspace export is not supported by this API client.")
    }

    func addTaskActivity(taskId: Int, body: String, workspaceId: Int) async throws -> TaskActivityEntry {
        throw APIError.requestFailed(501, "Task activity is not supported by this API client.")
    }

    func updateTaskActivity(taskId: Int, activityId: Int, body: String, workspaceId: Int) async throws -> TaskActivityEntry {
        throw APIError.requestFailed(501, "Task activity is not supported by this API client.")
    }

    func deleteTaskActivity(taskId: Int, activityId: Int, workspaceId: Int) async throws {
        throw APIError.requestFailed(501, "Task activity is not supported by this API client.")
    }

    func getAiConversations(workspaceId: Int) async throws -> [AiConversationSummary] {
        throw APIError.requestFailed(501, "Kora conversation history is not supported by this API client.")
    }

    func createAiConversation(_ request: CreateAiConversationRequest, workspaceId: Int) async throws -> AiConversationDetail {
        throw APIError.requestFailed(501, "Kora conversation history is not supported by this API client.")
    }

    func getAiConversation(_ conversationId: Int64, workspaceId: Int) async throws -> AiConversationDetail {
        throw APIError.requestFailed(501, "Kora conversation history is not supported by this API client.")
    }

    func deleteAiConversation(_ conversationId: Int64, workspaceId: Int) async throws {
        throw APIError.requestFailed(501, "Kora conversation history is not supported by this API client.")
    }

    func sendAiConversationMessage(_ conversationId: Int64, request: SendAiConversationMessageRequest, workspaceId: Int) async throws -> SendAiConversationMessageResponse {
        throw APIError.requestFailed(501, "Kora conversation history is not supported by this API client.")
    }

    func executeAiConversationAction(_ conversationId: Int64, actionId: Int64, workspaceId: Int) async throws -> ExecuteAiConversationActionResponse {
        throw APIError.requestFailed(501, "Kora conversation actions are not supported by this API client.")
    }

    func deleteAllAiConversations() async throws {
        throw APIError.requestFailed(501, "Kora conversation history is not supported by this API client.")
    }

    func submitFeedback(_ request: SubmitUserFeedbackRequest) async throws -> UserFeedback {
        throw APIError.requestFailed(501, "Feedback is not supported by this API client.")
    }

    func getFeedbackScreenshotConfig() async throws -> FeedbackScreenshotConfig {
        throw APIError.requestFailed(501, "Feedback screenshots are not supported by this API client.")
    }

    func createFeedbackSubmission(_ request: CreateFeedbackSubmissionRequest) async throws -> FeedbackSubmission {
        throw APIError.requestFailed(501, "Feedback screenshots are not supported by this API client.")
    }

    func completeFeedbackSubmission(_ feedbackId: Int64) async throws -> UserFeedback {
        throw APIError.requestFailed(501, "Feedback screenshots are not supported by this API client.")
    }

    func cancelFeedbackSubmission(_ feedbackId: Int64) async throws {}

    func getActiveAnnouncements() async throws -> [AppAnnouncement] {
        throw APIError.requestFailed(501, "App announcements are not supported by this API client.")
    }

    func dismissAnnouncement(_ announcementId: Int64) async throws {
        throw APIError.requestFailed(501, "App announcements are not supported by this API client.")
    }

    func getTaskAttachments(taskId: Int, workspaceId: Int) async throws -> [TaskAttachment] {
        throw APIError.requestFailed(501, "Attachments are not supported by this API client.")
    }

    func createAttachmentUpload(taskId: Int, request: CreateAttachmentUploadRequest, workspaceId: Int) async throws -> AttachmentUploadSession {
        throw APIError.requestFailed(501, "Attachments are not supported by this API client.")
    }

    func completeAttachmentUpload(taskId: Int, attachmentId: Int, request: CompleteAttachmentUploadRequest, workspaceId: Int) async throws -> TaskAttachment {
        throw APIError.requestFailed(501, "Attachments are not supported by this API client.")
    }

    func cancelAttachmentUpload(taskId: Int, attachmentId: Int, workspaceId: Int) async throws {}

    func getAttachmentDownloadLink(taskId: Int, attachmentId: Int, workspaceId: Int) async throws -> AttachmentDownloadLink {
        throw APIError.requestFailed(501, "Attachments are not supported by this API client.")
    }

    func deleteAttachment(taskId: Int, attachmentId: Int, workspaceId: Int) async throws {
        throw APIError.requestFailed(501, "Attachments are not supported by this API client.")
    }

    func getNotificationPushConfig() async throws -> NotificationPushConfig {
        throw APIError.requestFailed(501, "Push notifications are not supported by this API client.")
    }

    func getNotificationPushEndpoints() async throws -> [NotificationPushEndpoint] {
        throw APIError.requestFailed(501, "Push notifications are not supported by this API client.")
    }

    func registerNotificationPushEndpoint(_ request: RegisterNotificationPushEndpointRequest) async throws -> NotificationPushEndpoint {
        throw APIError.requestFailed(501, "Push notifications are not supported by this API client.")
    }

    func unregisterNotificationPushEndpoint(_ request: UnregisterNotificationPushEndpointRequest) async throws {}

    func deleteNotificationPushEndpoint(_ endpointId: Int64) async throws {}

    func getNotificationPreferences() async throws -> NotificationPreferences {
        throw APIError.requestFailed(501, "Notification preferences are not supported by this API client.")
    }

    func updateNotificationPreferences(_ request: UpdateNotificationPreferencesRequest) async throws -> NotificationPreferences {
        throw APIError.requestFailed(501, "Notification preferences are not supported by this API client.")
    }

    func getBillingOverview(refresh: Bool = false) async throws -> BillingOverview {
        throw APIError.requestFailed(501, "Billing overview is not supported by this API client.")
    }

    func getBillingStartupAccess() async throws -> BillingStartupAccess? { nil }

    func getBillingStorageUsage() async throws -> AttachmentStorageUsage {
        throw APIError.requestFailed(501, "Attachment storage usage is not supported by this API client.")
    }
}

nonisolated struct EnvironmentAccessIssue: Equatable, Sendable {
    static let customerMessage = "This environment is restricted to approved testers."

    let statusCode: Int
    let code: String
    let traceId: String?

    var message: String { Self.customerMessage }
}

nonisolated struct APIRestrictedEnvironmentDiagnosticMetadata: Equatable, Sendable {
    private static let canonicalCode = "environment_access_denied"
    private static let maximumHostLength = 255
    private static let maximumTraceIDLength = 128

    let host: String
    let statusCode: Int
    let code: String
    let traceId: String?

    static func resolve(
        host: String?,
        statusCode: Int,
        problem: APIProblemDetails
    ) -> APIRestrictedEnvironmentDiagnosticMetadata? {
        resolve(
            host: host,
            statusCode: statusCode,
            code: problem.code,
            traceId: problem.traceId
        )
    }

    static func resolve(
        host: String?,
        statusCode: Int,
        code: String?,
        traceId: String?
    ) -> APIRestrictedEnvironmentDiagnosticMetadata? {
        guard statusCode == 403,
              code?.normalizedProblemValue == canonicalCode
        else {
            return nil
        }

        return APIRestrictedEnvironmentDiagnosticMetadata(
            host: boundedComponent(host, maximumLength: maximumHostLength) ?? "unknown",
            statusCode: statusCode,
            code: canonicalCode,
            traceId: boundedComponent(traceId, maximumLength: maximumTraceIDLength)
        )
    }

    var debugLogMessage: String {
        let trace = traceId.map { " trace=\($0)" } ?? ""
        return "[APIDiagnostics] request failed host=\(host) status=\(statusCode) code=\(code)\(trace)"
    }

    private static func boundedComponent(_ value: String?, maximumLength: Int) -> String? {
        guard let value else { return nil }
        let singleLine = value
            .split(whereSeparator: \Character.isWhitespace)
            .joined(separator: " ")
        guard !singleLine.isEmpty else { return nil }
        return String(singleLine.prefix(maximumLength))
    }
}

nonisolated struct BillingAvailabilityIssue: Equatable, Sendable {
    let message: String
    let statusCode: Int?
    let code: String?
    let traceId: String?
}

nonisolated enum WorkspaceAccessDenial: Equatable, Sendable {
    case subscriptionRequired(message: String)
    case billingUnavailable(BillingAvailabilityIssue)

    nonisolated var message: String {
        switch self {
        case .subscriptionRequired(let message):
            message
        case .billingUnavailable(let issue):
            issue.message
        }
    }
}

enum APIError: LocalizedError {
    static let backendUnavailableMessage = "Kanban is temporarily unavailable. Check your connection and try again."
    static let wrongBackendMessage = "Kanban API route was not found. In Debug, confirm the API base URL points to the Kanban backend and that the backend version includes this route."
    static let workspaceRouteMissingMessage = "This feature is temporarily unavailable. Please update Kanban Tasker or try again later."

    case invalidURL
    case requestFailed(Int, String, traceId: String? = nil, rawBody: String? = nil, path: String? = nil)
    case backendUnavailable(String? = nil, path: String? = nil)
    case wrongBackend(String? = nil, path: String? = nil)

    var errorDescription: String? {
        switch self {
        case .invalidURL:
            return "The API URL is invalid."
        case .requestFailed(let status, let detail, let traceId, _, _):
            let message = detail.isEmpty ? "Request failed with status \(status)." : detail
            guard let traceId, !traceId.isEmpty else { return message }
            return "\(message) Trace ID: \(traceId)"
        case .backendUnavailable:
            return Self.backendUnavailableMessage
        case .wrongBackend:
            return Self.wrongBackendMessage
        }
    }

    var displayMessage: String {
        switch self {
        case .invalidURL:
            "The API URL is invalid."
        case .requestFailed(let status, let detail, _, _, let path):
            // Preserve local reconciliation errors (which have no request path),
            // but never describe a gateway response as an expired auth session.
            if path != nil, Self.isGatewayAvailabilityStatus(status) {
                Self.backendUnavailableMessage
            } else {
                detail.isEmpty ? "Request failed with status \(status)." : detail
            }
        case .backendUnavailable:
            Self.backendUnavailableMessage
        case .wrongBackend:
            Self.wrongBackendMessage
        }
    }

    var traceId: String? {
        if case .requestFailed(_, _, let traceId, _, _) = self {
            return traceId
        }
        return nil
    }

    var problemCode: String? {
        problemMetadata?.code
    }

    var isAccountDeletionInProgress: Bool {
        problemCode?.normalizedProblemValue == "account_deletion_in_progress"
    }

    var problemType: String? {
        problemMetadata?.type
    }

    var problemFeature: String? {
        problemMetadata?.feature
    }

    var problemBillingState: String? {
        problemMetadata?.billingState
    }

    var billingAvailabilityIssue: BillingAvailabilityIssue? {
        Self.billingAvailabilityIssue(
            statusCode: statusCode,
            code: problemCode,
            billingState: problemBillingState,
            traceId: traceId
        )
    }

    var environmentAccessIssue: EnvironmentAccessIssue? {
        guard statusCode == 403,
              problemCode?.normalizedProblemValue == "environment_access_denied"
        else {
            return nil
        }
        return EnvironmentAccessIssue(
            statusCode: 403,
            code: "environment_access_denied",
            traceId: traceId
        )
    }

    static func billingAvailabilityIssue(
        statusCode: Int?,
        code: String?,
        billingState: String?,
        traceId: String?
    ) -> BillingAvailabilityIssue? {
        let normalizedBillingState = billingState?.normalizedProblemValue
        let normalizedCode = code?.normalizedProblemValue
        if statusCode == 503, normalizedCode == billingAccessRefreshRequiredCode {
            return BillingAvailabilityIssue(
                message: "Couldn’t refresh billing access. Try again.",
                statusCode: statusCode, code: code, traceId: traceId
            )
        }
        let isUnavailable = normalizedBillingState == "unavailable"
            || Self.billingUnavailableProblemCodes.contains(normalizedCode ?? "")
        guard isUnavailable else { return nil }

        return BillingAvailabilityIssue(
            message: "Billing status is temporarily unavailable. Try again shortly.",
            statusCode: statusCode,
            code: code,
            traceId: traceId
        )
    }

    var workspaceAccessDenial: WorkspaceAccessDenial? {
        guard statusCode == 402, isWorkspaceAccessProblem else { return nil }
        if problemBillingState?.normalizedProblemValue == "unavailable" {
            return .billingUnavailable(BillingAvailabilityIssue(
                message: "Billing status is temporarily unavailable. Try again shortly.",
                statusCode: statusCode,
                code: problemCode,
                traceId: traceId
            ))
        }
        return .subscriptionRequired(message: AppConfiguration.independent
            ? "This account does not have workspace access on this server."
            : "Subscribe to use your cloud workspace.")
    }

    var billingLimitMessage: String? {
        guard statusCode == 402, let feature = problemFeature else { return nil }
        return BillingFeatureGate(featureKey: feature).message
    }

    var workspaceLifecycleMessage: String? {
        switch problemCode?.lowercased() {
        case "last_workspace_required":
            "At least one active workspace is required for each member."
        case "workspace_must_be_archived":
            "Archive this workspace before deleting it permanently."
        case "workspace_deletion_in_progress":
            "This workspace is already being deleted."
        case "workspace_export_in_progress":
            "Cancel or finish the workspace export before deleting this workspace."
        case "workspace_export_not_ready":
            "The workspace export is not ready yet."
        case "workspace_export_unavailable":
            "Workspace export is temporarily unavailable. Please try again later."
        case "workspace_restore_state_changed":
            "This workspace changed while it was being restored. Refresh and try again."
        case "workspace_not_found":
            "That workspace is no longer available."
        case "workspace_name_required":
            "Enter the workspace name to continue."
        default:
            nil
        }
    }

    var requiresMicrosoftTodoConsent: Bool {
        statusCode == 409
            && (problemCode == "microsoft_todo_connection_required"
                || problemCode == "microsoft_todo_consent_required")
    }

    var isIdentityLinkConflict: Bool {
        problemCode == "identity_link_conflict"
    }

    var isAccountLinkRequired: Bool {
        problemCode == "account_link_required"
    }

    var isLastIdentityError: Bool {
        problemCode == "last_identity"
    }

    var identityReauthorizationMessage: String? {
        switch problemCode {
        case "identity_reauthentication_required":
            "Verify with another linked sign-in method before removing this one."
        case "identity_reauthentication_expired":
            "Identity verification expired. Verify again before removing this sign-in method."
        case "identity_reauthentication_wrong_identity":
            "Use a different linked sign-in method to verify this removal."
        case "identity_reauthentication_invalid", "identity_unlink_conflict":
            "Identity verification could not be accepted. Refresh the account and try again."
        default:
            nil
        }
    }

    var statusCode: Int? {
        if case .requestFailed(let status, _, _, _, _) = self {
            return status
        }
        return nil
    }

    var rawBody: String? {
        if case .requestFailed(_, _, _, let rawBody, _) = self {
            return rawBody
        }
        if case .backendUnavailable(let rawBody, _) = self {
            return rawBody
        }
        if case .wrongBackend(let rawBody, _) = self {
            return rawBody
        }
        return nil
    }

    var path: String? {
        if case .requestFailed(_, _, _, _, let path) = self {
            return path
        }
        if case .backendUnavailable(_, let path) = self {
            return path
        }
        if case .wrongBackend(_, let path) = self {
            return path
        }
        return nil
    }

    var debugBody: String? {
        let context = [statusCode.map { "status=\($0)" }, path.map { "path=\($0)" }]
            .compactMap(\.self)
            .joined(separator: " ")
        let body = rawBody.map(Self.redactedDebugBody)
        switch (context.isEmpty, body) {
        case (true, nil):
            return nil
        case (true, let body?):
            return body
        case (false, nil):
            return context
        case (false, let body?):
            return "\(context)\n\(body)"
        }
    }

    private var problemMetadata: (code: String?, type: String?, feature: String?, billingState: String?)? {
        guard let data = rawBody?.data(using: .utf8),
              let problem = try? JSONDecoder().decode(APIProblemDetails.self, from: data)
        else { return nil }
        return (problem.code, problem.type, problem.feature, problem.billingState)
    }

    var requiresWorkspaceAccess: Bool {
        workspaceAccessDenial != nil
    }

    private var isWorkspaceAccessProblem: Bool {
        if problemFeature?.normalizedProblemValue == "workspace_access"
            || problemCode?.normalizedProblemValue == "workspace_access" {
            return true
        }

        guard let problemType = problemType?.normalizedProblemValue else {
            return false
        }
        return problemType.contains("workspace_access")
            || problemType.contains("workspace-access")
    }

    static func userFacingMessage(for error: any Error) -> String {
        if let apiError = error as? APIError {
            if let denial = AiAvailability.rejection(from: apiError) {
                return denial.message
            }
            if apiError.path != nil, let status = apiError.statusCode,
               isGatewayAvailabilityStatus(status) {
                // Keep typed Billing availability guidance, but do not let a
                // gateway's body claim an authentication or account-link failure.
                return apiError.billingAvailabilityIssue?.message ?? backendUnavailableMessage
            }
            if apiError.isAccountLinkRequired {
                return "An account already uses this email. Sign in with Microsoft or Apple, then link Google in Account settings."
            }
            if apiError.isIdentityLinkConflict {
                return "That sign-in method is already linked to another Kanban account. Sign in with that account, or unlink it there before linking it here."
            }
            if apiError.problemCode?.normalizedProblemValue == "test_purchase_not_authorized" {
                return "This test purchase is not enabled for this review account. Use the supplied review account or contact support."
            }
            if let issue = apiError.environmentAccessIssue {
                return issue.message
            }
            if let denial = apiError.workspaceAccessDenial {
                return denial.message
            }
            if let issue = apiError.billingAvailabilityIssue {
                return issue.message
            }
            if let message = apiError.billingLimitMessage {
                return message
            }
            if let message = apiError.workspaceLifecycleMessage {
                return message
            }
            return apiError.displayMessage
        }
        if let urlError = error as? URLError {
            switch urlError.code {
            case .cannotFindHost, .cannotConnectToHost, .networkConnectionLost, .notConnectedToInternet, .timedOut, .dnsLookupFailed:
                return backendUnavailableMessage
            default:
                return urlError.localizedDescription
            }
        }
        return sanitizeMessage(error.localizedDescription)
    }

    static func isGatewayAvailabilityStatus(_ status: Int) -> Bool {
        status == 502 || status == 503 || status == 504
    }

    fileprivate static let billingAccessRefreshRequiredCode = "billing_access_refresh_required"

    private static let billingUnavailableProblemCodes: Set<String> = [
        "billing_catalog_incomplete",
        "billing_configuration_missing",
        "billing_request_timeout",
        "billing_service_auth_unavailable",
        "billing_service_unavailable",
        "billing_unavailable"
    ]

    static func sanitizeMessage(_ message: String) -> String {
        let trimmed = message.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return "The request could not be completed." }
        if looksLikeHTML(trimmed) || looksLikeNgrokError(trimmed) || containsTokenLikePayload(trimmed) {
            return backendUnavailableMessage
        }
        if looksLikeRawDiagnostics(trimmed) {
            return "The request could not be completed. Try again."
        }
        return trimmed
    }

    static func redactedDebugBody(_ body: String) -> String {
        let trimmed = body.trimmingCharacters(in: .whitespacesAndNewlines)
        let sensitiveFieldsRedacted = trimmed.replacingOccurrences(
            of: #"(?i)"(?:access_?token|refresh_?token|id_?token|authorization|password|secret|client_?secret|credential|signed_?url|sas_?token)"\s*:\s*"[^"]*""#,
            with: #""[redacted-sensitive-field]""#,
            options: .regularExpression
        )
        let redacted = sensitiveFieldsRedacted.replacingOccurrences(
            of: #"[A-Za-z0-9_-]{20,}\.[A-Za-z0-9_-]{20,}\.[A-Za-z0-9_-]{20,}"#,
            with: "[redacted-token]",
            options: .regularExpression
        ).replacingOccurrences(
            of: #"eyJ[A-Za-z0-9_-]{20,}"#,
            with: "[redacted-token]",
            options: .regularExpression
        ).replacingOccurrences(
            of: #"(?i)bearer\s+[A-Za-z0-9._~+/\-=]{12,}"#,
            with: "Bearer [redacted-token]",
            options: .regularExpression
        ).replacingOccurrences(
            of: #"https?://[^\s"'<>]+\?[^\s"'<>]+"#,
            with: "[redacted-url]",
            options: .regularExpression
        ).replacingOccurrences(
            of: #"\b[A-Za-z0-9_+\-/=]{40,}\b"#,
            with: "[redacted-opaque-value]",
            options: .regularExpression
        )
        let capped = String(redacted.prefix(800))
        return redacted.count > capped.count ? "\(capped)…" : capped
    }

    private static func looksLikeHTML(_ value: String) -> Bool {
        let lowercased = value.lowercased()
        return lowercased.contains("<!doctype html")
            || lowercased.contains("<html")
            || lowercased.contains("<body")
            || lowercased.contains("<script")
            || lowercased.contains("data-payload=")
    }

    private static func looksLikeNgrokError(_ value: String) -> Bool {
        let lowercased = value.lowercased()
        return lowercased.contains("ngrok")
            || lowercased.contains("err_ngrok")
            || lowercased.contains("failed to establish a connection to the upstream web service")
    }

    private static func containsTokenLikePayload(_ value: String) -> Bool {
        value.range(of: #"eyJ[A-Za-z0-9_-]{24,}"#, options: .regularExpression) != nil
    }

    private static func looksLikeRawDiagnostics(_ value: String) -> Bool {
        let lowercased = value.lowercased()
        if lowercased.hasPrefix("{") || lowercased.hasPrefix("[") {
            return true
        }
        if value.range(of: #"https?://\S+\?\S+"#, options: .regularExpression) != nil {
            return true
        }
        if value.range(of: #"\b[A-Za-z0-9_+\-/=]{40,}\b"#, options: .regularExpression) != nil {
            return true
        }
        let sensitiveMarkers = [
            "access_token",
            "accesstoken",
            "refresh_token",
            "refreshtoken",
            "client_secret",
            "clientsecret",
            "authorization:",
            "bearer ",
            "connectionstring",
            "connection string",
            "internal",
            "configuration",
            "signed url",
            "signature=",
            "sig=",
            "password",
            "credential",
            "stack trace",
            "stacktrace",
            "exception at",
            "sql failed"
        ]
        return sensitiveMarkers.contains { lowercased.contains($0) }
    }
}

/// Metadata retained before ordinary UI error mapping. Only onboarding consumes
/// this retry contract; generic workspace writes must never inherit it.
struct DefaultWorkspaceFailure: Error {
    let statusCode: Int
    let code: String?
    let retryAfter: String?
    let underlying: APIError

    func retryDelay(now: Date, budget: TimeInterval = 5) -> TimeInterval? {
        guard statusCode == 503, code == "billing_cache_authority_unavailable" else { return nil }
        guard let retryAfter else { return 1 }
        guard let deadline = PagingRetryAfterGate.deadline(retryAfter, now: now) else { return nil }
        let delay = max(0, deadline.timeIntervalSince(now))
        return delay <= budget ? delay : nil
    }
}

extension KanbanAPIProviding {
    // Explicit unsupported behavior, never a generic create fallback.
    func ensureDefaultWorkspace() async throws -> Workspace {
        throw APIError.requestFailed(501, "Workspace setup is unavailable. Try again later.")
    }

    func ensureDefaultWorkspace(admission: @escaping @MainActor @Sendable () throws -> Void) async throws -> Workspace {
        try admission()
        return try await ensureDefaultWorkspace()
    }
}

final class KanbanAPIClient: KanbanAPIProviding, @unchecked Sendable {
    private let baseURL: URL
    private let authService: AuthService
    private let session: URLSession
    private let encoder: JSONEncoder
    private let decoder: JSONDecoder
    private let pagingRetryGate: PagingRetryAfterGate
    private let pagingCapabilityObservation: OwnedPagingCapabilityObservation

    init(baseURL: URL, authService: AuthService, session: URLSession = .shared,
         pagingRetryGate: PagingRetryAfterGate = PagingRetryAfterGate(),
         capabilityNow: @escaping () -> Date = Date.init) {
        self.baseURL = baseURL
        self.authService = authService
        self.session = session
        self.pagingRetryGate = pagingRetryGate
        pagingCapabilityObservation = OwnedPagingCapabilityObservation(now: capabilityNow)
        encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601WithFallback
    }

    func getWorkspaces() async throws -> [Workspace] {
        try await getWorkspaces(includeArchived: false)
    }

    func getAiAvailability() async throws -> AiAvailability {
        var request = URLRequest(url: baseURL.appendingPathComponent("api/v1/ai/availability"))
        request.cachePolicy = .reloadIgnoringLocalCacheData
        request.timeoutInterval = 5
        request.httpShouldHandleCookies = false
        request.setValue("no-store", forHTTPHeaderField: "Cache-Control")
        do {
            let (data, response) = try await session.data(for: request)
            try Task.checkCancellation()
            guard let response = response as? HTTPURLResponse, response.statusCode == 200,
                  let result = try? decoder.decode(AiAvailability.self, from: data), result.isValid else {
                return .unavailable
            }
            return result
        } catch {
            try Task.checkCancellation()
            return .unavailable
        }
    }

    func getWorkspaces(includeArchived: Bool) async throws -> [Workspace] {
        try await readCollection(
            "api/v1/workspaces",
            query: [URLQueryItem(name: "includeArchived", value: includeArchived ? "true" : "false")]
        )
    }

    func getWorkspace(_ workspaceId: Int) async throws -> Workspace {
        try await send("api/v1/workspaces/\(workspaceId)")
    }

    func saveWorkspace(_ workspace: Workspace) async throws -> Workspace {
        if workspace.id == 0 {
            return try await send("api/v1/workspaces", method: "POST", body: workspace)
        }
        let request = UpdateWorkspaceRequest(name: workspace.name, description: workspace.description)
        return try await send("api/v1/workspaces/\(workspace.id)", method: "PATCH", body: request)
    }

    func ensureDefaultWorkspace() async throws -> Workspace {
        try await ensureDefaultWorkspace(admission: {})
    }

    func ensureDefaultWorkspace(admission: @escaping @MainActor @Sendable () throws -> Void) async throws -> Workspace {
        try await send("api/v1/workspaces/default", method: "POST", admission: admission,
            failureDecoder: { [decoder] data, response, error in
                DefaultWorkspaceFailure(statusCode: response.statusCode,
                    code: (try? decoder.decode(APIProblemDetails.self, from: data))?.code,
                    retryAfter: response.value(forHTTPHeaderField: "Retry-After"), underlying: error)
            })
    }

    func archiveWorkspace(_ workspaceId: Int) async throws {
        try await sendNoContent("api/v1/workspaces/\(workspaceId)/archive", method: "POST")
    }

    func restoreWorkspace(_ workspaceId: Int) async throws -> Workspace {
        try await send("api/v1/workspaces/\(workspaceId)/restore", method: "POST")
    }

    func getWorkspaceDeletionImpact(_ workspaceId: Int) async throws -> WorkspaceDeletionImpact {
        try await send("api/v1/workspaces/\(workspaceId)/deletion-impact")
    }

    func deleteWorkspacePermanently(_ workspaceId: Int) async throws {
        try await sendNoContent("api/v1/workspaces/\(workspaceId)", method: "DELETE")
    }

    func createWorkspaceExport(_ workspaceId: Int) async throws -> WorkspaceExportJob {
        try await send("api/v1/workspaces/\(workspaceId)/exports", method: "POST")
    }

    func getWorkspaceExport(_ exportId: UUID) async throws -> WorkspaceExportJob {
        try await send("api/v1/workspace-exports/\(exportId.uuidString.lowercased())")
    }

    func getWorkspaceExportDownloadLink(_ exportId: UUID) async throws -> WorkspaceExportDownloadLink {
        try await send("api/v1/workspace-exports/\(exportId.uuidString.lowercased())/download-link", method: "POST")
    }

    func cancelWorkspaceExport(_ exportId: UUID) async throws {
        try await sendNoContent("api/v1/workspace-exports/\(exportId.uuidString.lowercased())", method: "DELETE")
    }

    func getBoards(workspaceId: Int) async throws -> [Board] {
        let items: [BoardCollectionItem] = try await readCollection(workspacePath(workspaceId, "boards"),
            query: [URLQueryItem(name: "archive", value: "all"), URLQueryItem(name: "includeMetadata", value: "true")])
        guard Set(items.map(\.id)).count == items.count else {
            throw APIError.requestFailed(502, "Board metadata contains duplicate identities.")
        }
        return try items.map { item in
            guard let full = item.metadata, item.id > 0, item.id == full.id,
                  item.workspaceId == workspaceId, full.workspaceId == workspaceId, item.name == full.name,
                  item.createdAt == full.createdAt, item.archivedAt == full.archivedAt, full.notes != nil else {
                throw APIError.requestFailed(502, "Complete board metadata does not match its collection item.")
            }
            return full
        }
    }

    func saveBoard(_ board: Board, workspaceId: Int) async throws -> Board {
        if board.id == 0 {
            return try await send(workspacePath(workspaceId, "boards"), method: "POST", body: board)
        }
        return try await send(workspacePath(workspaceId, "boards/\(board.id)"), method: "PATCH", body: board)
    }

    func deleteBoard(_ boardId: Int, workspaceId: Int) async throws {
        try await sendNoContent(workspacePath(workspaceId, "boards/\(boardId)"), method: "DELETE")
    }

    func getColumns(boardId: Int, workspaceId: Int) async throws -> [KanbanColumn] {
        let configured: [ConfiguredColumnCollectionItem] = try await readCollection(
            workspacePath(workspaceId, "boards/\(boardId)/configured-columns"))
        return try configured.map { item in
            guard let full = item.details, item.id > 0, item.id == full.id, item.boardId == boardId,
                  full.boardId == boardId, item.name == full.columnName, item.position == full.position else {
                throw APIError.requestFailed(502, "Complete configured column details do not match this board.")
            }
            return full
        }
    }

    func getTasks(options: TaskSearchOptions = TaskSearchOptions(), workspaceId: Int) async throws -> [KanbanTask] {
        var query = [URLQueryItem(name: "includeMetadata", value: "true")]
        if let value = options.query, !value.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { query.append(URLQueryItem(name: "query", value: value)) }
        if let value = options.boardId { query.append(URLQueryItem(name: "boardId", value: String(value))) }
        if let value = options.column { query.append(URLQueryItem(name: "column", value: value)) }
        if let value = options.priority { query.append(URLQueryItem(name: "priority", value: value)) }
        if let value = options.includeArchived { query.append(URLQueryItem(name: "includeArchived", value: String(value))) }
        if let value = options.from { query.append(URLQueryItem(name: "from", value: ISO8601DateFormatter().string(from: value))) }
        if let value = options.to { query.append(URLQueryItem(name: "to", value: ISO8601DateFormatter().string(from: value))) }
        let items: [TaskCollectionItem] = try await readCollection(workspacePath(workspaceId, "tasks"), query: query)
        guard Set(items.map(\.id)).count == items.count else {
            throw APIError.requestFailed(502, "Task metadata contains duplicate identities.")
        }
        return try items.map { try requireTaskMetadata($0, boardId: options.boardId) }
    }

    func getConfiguredColumnPage(boardId: Int, page: BoardPageRequest, workspaceId: Int) async throws -> ConfiguredColumnPage {
        guard boardId > 0, workspaceId > 0 else {
            throw APIError.requestFailed(400, "This board is unavailable.")
        }
        let parameters = try page.query(anchorName: "anchorColumnId", beforeName: "beforeColumnId")
        let response: CollectionPageResponse<ConfiguredColumnCollectionItem> = try await send(
            workspacePath(workspaceId, "boards/\(boardId)/configured-columns"), query: parameters)
        try validateBoardPage(count: response.items.count, ids: response.items.map(\.id),
            cursor: response.nextCursor, version: response.collectionVersion, total: response.totalCount, request: page)
        try validateBoardSeek(isAnchored: response.isAnchoredWindow, request: page)
        let columns = try response.items.map { item in
            guard let full = item.details, item.id == full.id, item.boardId == boardId,
                  full.boardId == boardId, item.name == full.columnName, item.position == full.position else {
                throw APIError.requestFailed(502, "Column details do not match this board.")
            }
            return full
        }
        return ConfiguredColumnPage(items: columns, nextCursor: response.nextCursor,
            collectionVersion: response.collectionVersion, totalCount: response.totalCount,
            isAnchoredWindow: response.isAnchoredWindow == true)
    }

    func writeColumn(_ request: ColumnWriteRequest, workspaceId: Int) async throws -> ColumnMutationResult {
        try requireColumnRevision(request.collectionVersion)
        let result: ColumnMutationResult = try await send(
            workspacePath(workspaceId, "boards/\(request.column.boardId)/columns/write"), method: "POST", body: request)
        try requireColumnReceipt(result, boardId: request.column.boardId)
        guard let saved = result.column, saved.id > 0,
              request.column.id == 0 || saved.id == request.column.id else {
            throw APIError.requestFailed(502, "The saved column could not be confirmed.")
        }
        return result
    }

    func removeColumn(boardId: Int, columnId: Int, request: ColumnRemoveRequest, workspaceId: Int) async throws -> ColumnMutationResult {
        try requireColumnRevision(request.collectionVersion)
        let result: ColumnMutationResult = try await send(
            workspacePath(workspaceId, "boards/\(boardId)/columns/\(columnId)/remove"), method: "POST", body: request)
        try requireColumnReceipt(result, boardId: boardId)
        return result
    }

    func positionColumns(boardId: Int, request: ColumnOrderRequest, workspaceId: Int) async throws -> ColumnMutationResult {
        try requireColumnRevision(request.collectionVersion)
        guard (1...100).contains(request.moves.count), Set(request.moves.map(\.columnId)).count == request.moves.count,
              request.moves.allSatisfy({ $0.columnId > 0 }) else {
            throw APIError.requestFailed(400, "This column order is unavailable.")
        }
        let result: ColumnMutationResult = try await send(
            workspacePath(workspaceId, "boards/\(boardId)/columns/positions"), method: "POST", body: request)
        try requireColumnReceipt(result, boardId: boardId)
        return result
    }

    private func requireColumnRevision(_ version: String) throws {
        guard !version.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            throw APIError.requestFailed(400, "Refresh columns before editing them.")
        }
    }

    private func requireColumnReceipt(_ result: ColumnMutationResult, boardId: Int) throws {
        guard !result.collectionVersion.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              result.column.map({ $0.boardId == boardId && $0.id > 0 }) ?? true else {
            throw APIError.requestFailed(502, "The saved columns could not be confirmed.")
        }
    }

    private func requireTaskMetadata(_ item: TaskCollectionItem, boardId: Int?) throws -> KanbanTask {
        guard var full = item.metadata, full.description != nil, item.id > 0, item.boardId > 0,
              full.id == item.id, full.boardId == item.boardId, boardId == nil || boardId == item.boardId else {
            throw APIError.requestFailed(502, "Complete task metadata has a different identity.")
        }
        guard full.title == item.title, full.category == item.category, full.positionKey == item.positionKey,
              (full.isArchived == true) == item.isArchived, item.stepCount >= 0,
              (0...item.stepCount).contains(item.completedStepCount) else {
            throw APIError.requestFailed(502, "Complete task metadata does not match its collection item.")
        }
        full.checklistCount = item.stepCount
        full.completedChecklistCount = item.completedStepCount
        return full
    }

    func getBoardTaskPage(boardId: Int, effectiveColumnId: Int, query: String?,
        page: BoardPageRequest, workspaceId: Int) async throws -> BoardTaskPage {
        guard boardId > 0, effectiveColumnId > 0, workspaceId > 0 else {
            throw APIError.requestFailed(400, "This board column is unavailable.")
        }
        var parameters = try page.query(anchorName: "anchorTaskId", beforeName: "beforeTaskId")
        parameters += [URLQueryItem(name: "boardId", value: String(boardId)),
            URLQueryItem(name: "effectiveColumnId", value: String(effectiveColumnId)),
            URLQueryItem(name: "includeArchived", value: "false"),
            URLQueryItem(name: "includeMetadata", value: "true")]
        if let query, !query.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            parameters.append(URLQueryItem(name: "query", value: query))
        }
        let response: CollectionPageResponse<TaskCollectionItem> = try await send(
            workspacePath(workspaceId, "tasks"), query: parameters)
        try validateBoardPage(count: response.items.count, ids: response.items.map(\.id),
            cursor: response.nextCursor, version: response.collectionVersion,
            total: response.totalCount, request: page)
        try validateBoardSeek(isAnchored: response.isAnchoredWindow, request: page)
        guard response.items.allSatisfy({ !$0.isArchived }) else {
            throw APIError.requestFailed(502, "This board page contains archived tasks.")
        }
        return BoardTaskPage(items: try response.items.map { try requireTaskMetadata($0, boardId: boardId) },
            nextCursor: response.nextCursor, collectionVersion: response.collectionVersion,
            totalCount: response.totalCount, isAnchoredWindow: response.isAnchoredWindow == true)
    }

    func getBoardColumnPage(boardId: Int, query: String?, page: BoardPageRequest,
        workspaceId: Int) async throws -> BoardColumnPage {
        guard boardId > 0, workspaceId > 0 else {
            throw APIError.requestFailed(400, "This board is unavailable.")
        }
        var parameters = try page.query(anchorName: "anchorColumnId", beforeName: "beforeColumnId")
        if let query, !query.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            parameters.append(URLQueryItem(name: "query", value: query))
        }
        let response: BoardColumnPage = try await send(
            workspacePath(workspaceId, "boards/\(boardId)/effective-columns"), query: parameters)
        try validateBoardPage(count: response.items.count, ids: response.items.map(\.id),
            cursor: response.nextCursor, version: response.collectionVersion,
            total: response.totalCount, request: page)
        try validateBoardSeek(isAnchored: response.isAnchoredWindow, request: page)
        guard page.cursor != nil || (response.totalCount != nil && response.boardColumnCounts != nil),
              response.items.allSatisfy({ $0.boardId == boardId && $0.taskCount >= 0 }),
              response.boardColumnCounts.map({ $0.matchedTaskCount >= 0 }) ?? true else {
            throw APIError.requestFailed(502, "This board page has invalid column details.")
        }
        return response
    }

    private func validateBoardPage(count: Int, ids: [Int], cursor: String?, version: String,
        total: Int?, request: BoardPageRequest) throws {
        guard count <= request.pageSize, Set(ids).count == count, ids.allSatisfy({ $0 > 0 }),
              !version.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              request.cursor != nil || request.beforeID != nil || total != nil,
              total.map({ $0 >= count }) ?? true,
              count > 0 || cursor == nil,
              cursor.map({ !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty && $0 != request.cursor }) ?? true else {
            throw APIError.requestFailed(502, "This board page is unavailable.")
        }
    }

    private func validateBoardSeek(isAnchored: Bool?, request: BoardPageRequest) throws {
        guard (request.anchorID == nil && request.beforeID == nil) || isAnchored == true else {
            throw APIError.requestFailed(502, "This board position could not be restored.")
        }
    }

    func getTask(taskId: Int, workspaceId: Int) async throws -> KanbanTask {
        guard taskId > 0 else { throw APIError.requestFailed(400, "This task link is unavailable.") }
        return try await send(workspacePath(workspaceId, "tasks/\(taskId)"))
    }

    func getTaskMetadata(taskId: Int, workspaceId: Int) async throws -> KanbanTask {
        guard taskId > 0, workspaceId > 0 else { throw APIError.requestFailed(400, "This task is unavailable.") }
        let result: KanbanTask = try await readOwnedResponse(workspacePath(workspaceId, "tasks/\(taskId)/metadata"),
            query: [], requiredCapabilities: ["task-metadata"])
        guard result.id == taskId, result.boardId > 0, result.description != nil,
              result.workspaceId == nil || result.workspaceId == workspaceId else {
            throw APIError.requestFailed(502, "Task metadata could not be reconciled.")
        }
        return result
    }

    func saveTask(_ task: KanbanTask, workspaceId: Int) async throws -> KanbanTask {
        let request = TaskSaveRequest(task: task)
        if task.id == 0 {
            return try await send(workspacePath(workspaceId, "tasks"), method: "POST", body: request)
        }
        return try await send(workspacePath(workspaceId, "tasks/\(task.id)"), method: "PATCH", body: request)
    }

    func moveTask(taskId: Int, request: MoveTaskRequest, workspaceId: Int) async throws -> MoveTaskResult {
        let result: MoveTaskResult = try await send(workspacePath(workspaceId, "tasks/\(taskId)/move"), method: "POST", body: request)
        return try validatedMoveReceipt(result, taskId: taskId, request: request)
    }

    func moveTask(taskId: Int, request: MoveTaskRequest, workspaceId: Int,
                  admission: @escaping @MainActor @Sendable () throws -> Void) async throws -> MoveTaskResult {
        let result: MoveTaskResult = try await send(workspacePath(workspaceId, "tasks/\(taskId)/move"),
            method: "POST", body: request, responseOwnership: .committedWrite, admission: admission)
        return try validatedMoveReceipt(result, taskId: taskId, request: request)
    }

    private func validatedMoveReceipt(_ result: MoveTaskResult, taskId: Int,
                                      request: MoveTaskRequest) throws -> MoveTaskResult {
        guard result.task.id == taskId, result.clientMoveId == request.clientMoveId,
              request.collectionVersion == nil || result.collectionVersion.map({ !$0.isEmpty }) == true else {
            throw APIError.requestFailed(502, "The saved move could not be confirmed.")
        }
        return result
    }

    func archiveTask(_ taskId: Int, workspaceId: Int) async throws {
        try await sendNoContent(workspacePath(workspaceId, "tasks/\(taskId)/archive"), method: "POST")
    }

    func deleteTask(_ taskId: Int, workspaceId: Int) async throws {
        try await sendNoContent(workspacePath(workspaceId, "tasks/\(taskId)"), method: "DELETE")
    }

    func getSteps(taskId: Int, workspaceId: Int) async throws -> [TaskStep] {
        try await readCollection(workspacePath(workspaceId, "tasks/\(taskId)/steps"))
    }

    func saveStep(_ step: TaskStep, workspaceId: Int) async throws -> TaskStep {
        guard step.id == 0 else {
            throw APIError.requestFailed(400, "Existing checklist items require a field-specific update.")
        }
        return try await send(workspacePath(workspaceId, "tasks/\(step.taskId)/steps"), method: "POST", body: step)
    }

    func reorderSteps(taskId: Int, orderedStepIds: [Int]) async throws {
        try await sendNoContent("api/v1/tasks/\(taskId)/steps/reorder", method: "POST", body: orderedStepIds)
    }

    func deleteStep(taskId: Int, stepId: Int, workspaceId: Int) async throws {
        try await sendNoContent(workspacePath(workspaceId, "tasks/\(taskId)/steps/\(stepId)"), method: "DELETE")
    }

    func getTaskActivityPage(taskId: Int, page: BoardPageRequest, workspaceId: Int) async throws -> CollectionPageResponse<TaskActivityEntry> {
        guard taskId > 0, workspaceId > 0 else {
            throw APIError.requestFailed(400, "This task is unavailable.")
        }
        return try await send(workspacePath(workspaceId, "tasks/\(taskId)/activity"),
            query: page.query(anchorName: "anchorActivityId", beforeName: "beforeActivityId"))
    }

    func addTaskActivity(taskId: Int, body: String, workspaceId: Int) async throws -> TaskActivityEntry {
        try await send(
            workspacePath(workspaceId, "tasks/\(taskId)/activity"),
            method: "POST",
            body: CreateTaskActivityEntryRequest(body: body)
        )
    }

    func updateTaskActivity(taskId: Int, activityId: Int, body: String, workspaceId: Int) async throws -> TaskActivityEntry {
        try await send(
            workspacePath(workspaceId, "tasks/\(taskId)/activity/\(activityId)"),
            method: "PATCH",
            body: UpdateTaskActivityEntryRequest(body: body)
        )
    }

    func deleteTaskActivity(taskId: Int, activityId: Int, workspaceId: Int) async throws {
        try await sendNoContent(workspacePath(workspaceId, "tasks/\(taskId)/activity/\(activityId)"), method: "DELETE")
    }

    func getTaskAttachments(taskId: Int, workspaceId: Int) async throws -> [TaskAttachment] {
        try await readCollection(workspacePath(workspaceId, "tasks/\(taskId)/attachments"))
    }

    func createAttachmentUpload(taskId: Int, request: CreateAttachmentUploadRequest, workspaceId: Int) async throws -> AttachmentUploadSession {
        try await send(workspacePath(workspaceId, "tasks/\(taskId)/attachments/uploads"), method: "POST", body: request)
    }

    func completeAttachmentUpload(taskId: Int, attachmentId: Int, request: CompleteAttachmentUploadRequest, workspaceId: Int) async throws -> TaskAttachment {
        try await send(workspacePath(workspaceId, "tasks/\(taskId)/attachments/\(attachmentId)/complete"), method: "POST", body: request)
    }

    func cancelAttachmentUpload(taskId: Int, attachmentId: Int, workspaceId: Int) async throws {
        try await sendNoContent(workspacePath(workspaceId, "tasks/\(taskId)/attachments/\(attachmentId)/cancel"), method: "POST")
    }

    func getAttachmentDownloadLink(taskId: Int, attachmentId: Int, workspaceId: Int) async throws -> AttachmentDownloadLink {
        try await send(workspacePath(workspaceId, "tasks/\(taskId)/attachments/\(attachmentId)/download-link"), method: "POST")
    }

    func deleteAttachment(taskId: Int, attachmentId: Int, workspaceId: Int) async throws {
        try await sendNoContent(workspacePath(workspaceId, "tasks/\(taskId)/attachments/\(attachmentId)"), method: "DELETE")
    }

    func getTags(workspaceId: Int) async throws -> [TaskTag] {
        try await readCollection(workspacePath(workspaceId, "tags"))
    }

    func saveTag(_ tag: TaskTag, workspaceId: Int) async throws -> TaskTag {
        if tag.id == 0 {
            return try await send(workspacePath(workspaceId, "tags"), method: "POST", body: tag)
        }
        return try await send(workspacePath(workspaceId, "tags/\(tag.id)"), method: "PATCH", body: tag)
    }

    func deleteTag(_ tagId: Int, removeFromTasks: Bool = true, workspaceId: Int) async throws {
        try await sendNoContent(workspacePath(workspaceId, "tags/\(tagId)?removeFromTasks=\(removeFromTasks)"), method: "DELETE")
    }

    func getLists(workspaceId: Int) async throws -> [TaskList] {
        let items: [ListCollectionItem] = try await readCollection(workspacePath(workspaceId, "lists"),
            query: [URLQueryItem(name: "archive", value: "all"), URLQueryItem(name: "includeMetadata", value: "true")])
        guard Set(items.map(\.id)).count == items.count else {
            throw APIError.requestFailed(502, "List metadata contains duplicate identities.")
        }
        return try items.map { item in
            guard let full = item.metadata, full.notes != nil, item.id > 0, item.id == full.id,
                  item.workspaceId == workspaceId, full.workspaceId == workspaceId, item.name == full.name,
                  item.colorHex == full.colorHex, item.iconKey == full.iconKey, item.sortOrder == full.sortOrder,
                  item.createdAt == full.createdAt, item.updatedAt == full.updatedAt, item.archivedAt == full.archivedAt
            else { throw APIError.requestFailed(502, "Complete list metadata does not match its collection item.") }
            return full
        }
    }

    func saveList(_ list: TaskList, workspaceId: Int) async throws -> TaskList {
        if list.id == 0 {
            return try await send(workspacePath(workspaceId, "lists"), method: "POST", body: list)
        }
        return try await send(workspacePath(workspaceId, "lists/\(list.id)"), method: "PATCH", body: list)
    }

    func deleteList(_ listId: Int, workspaceId: Int) async throws {
        try await sendNoContent(workspacePath(workspaceId, "lists/\(listId)"), method: "DELETE")
    }

    func getListItems(listId: Int, options: TaskListItemSearchOptions = TaskListItemSearchOptions(), workspaceId: Int) async throws -> [TaskListItem] {
        var query: [URLQueryItem] = []
        if let value = options.query, !value.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { query.append(URLQueryItem(name: "Query", value: value)) }
        if let value = options.includeCompleted { query.append(URLQueryItem(name: "IncludeCompleted", value: String(value))) }
        if let value = options.includeArchived { query.append(URLQueryItem(name: "IncludeArchived", value: String(value))) }
        if let value = options.from { query.append(URLQueryItem(name: "From", value: ISO8601DateFormatter().string(from: value))) }
        if let value = options.to { query.append(URLQueryItem(name: "To", value: ISO8601DateFormatter().string(from: value))) }
        return try await readCollection(workspacePath(workspaceId, "lists/\(listId)/items"), query: query)
    }

    func saveListItem(listId: Int, item: TaskListItem, workspaceId: Int) async throws -> TaskListItem {
        if item.id == 0 {
            return try await send(workspacePath(workspaceId, "lists/\(listId)/items"), method: "POST", body: item)
        }
        return try await send(workspacePath(workspaceId, "lists/\(listId)/items/\(item.id)"), method: "PATCH", body: item)
    }

    func deleteListItem(listId: Int, itemId: Int, workspaceId: Int) async throws {
        try await sendNoContent(workspacePath(workspaceId, "lists/\(listId)/items/\(itemId)"), method: "DELETE")
    }

    func toggleListItem(listId: Int, itemId: Int, isCompleted: Bool, workspaceId: Int) async throws -> TaskListItem {
        try await send(workspacePath(workspaceId, "lists/\(listId)/items/\(itemId)/toggle"), method: "POST", body: ["isCompleted": isCompleted])
    }

    func reorderListItems(listId: Int, orderedItemIds: [Int], workspaceId: Int) async throws {
        try await sendNoContent(workspacePath(workspaceId, "lists/\(listId)/items/reorder"), method: "POST", body: ReorderListItemsRequest(orderedItemIds: orderedItemIds))
    }

    func convertListItemToTask(listId: Int, itemId: Int, boardId: Int, columnName: String?, workspaceId: Int) async throws -> KanbanTask {
        try await send(
            workspacePath(workspaceId, "lists/\(listId)/items/\(itemId)/convert-to-task"),
            method: "POST",
            body: ConvertListItemToTaskRequest(boardId: boardId, columnName: columnName)
        )
    }

    func convertTaskToListItem(listId: Int, taskId: Int, workspaceId: Int) async throws -> TaskListItem {
        try await send(workspacePath(workspaceId, "lists/\(listId)/items/from-task"), method: "POST", body: ConvertTaskToListItemRequest(taskId: taskId))
    }

    func getTodayAgenda(_ query: AgendaQuery) async throws -> TodayAgenda {
        guard query.date != nil else { throw APIError.requestFailed(400, "A stable local date is required.") }
        let owner = await requestOwner()
        let parameters = agendaQueryItems(query)
        let summary: TodayAgendaSummary = try await send("api/v1/agenda/today/summary", query: parameters)
        try await ensureRequestOwner(owner)
        guard !summary.collectionVersion.isEmpty, summary.dueTodayCount >= 0, summary.overdueCount >= 0,
              summary.upcoming.count <= 8, summary.highPriority.count <= 8, summary.listItemsDueToday.count <= 8 else {
            throw APIError.requestFailed(502, "The agenda summary is invalid.")
        }
        let due: [KanbanTask] = try await readCollection("api/v1/agenda/today-due/tasks", query: parameters,
            requireCompleteCount: true, expectedVersion: summary.collectionVersion, expectedCount: summary.dueTodayCount)
        try await ensureRequestOwner(owner)
        let overdue: [KanbanTask] = try await readCollection("api/v1/agenda/today-overdue/tasks", query: parameters,
            requireCompleteCount: true, expectedVersion: summary.collectionVersion, expectedCount: summary.overdueCount)
        try await ensureRequestOwner(owner)
        try validateAgendaIdentities(due)
        try validateAgendaIdentities(overdue)
        return TodayAgenda(dueToday: due, overdue: overdue, upcoming: summary.upcoming,
            highPriority: summary.highPriority, listItemsDueToday: summary.listItemsDueToday)
    }

    func getMyPlateAgenda(_ query: AgendaQuery) async throws -> MyPlateAgenda {
        let owner = await requestOwner()
        let tasks: [KanbanTask] = try await readCollection("api/v1/agenda/my-plate/tasks", query: agendaQueryItems(query), requireCompleteCount: true)
        try await ensureRequestOwner(owner)
        try validateAgendaIdentities(tasks)
        // Board discovery is independent of task filters and includes empty active boards.
        let boardQuery = AgendaQuery(scope: query.scope, workspaceId: query.workspaceId, date: nil, from: nil, to: nil,
            query: nil, priority: nil, includeArchived: false)
        let choices: [AgendaBoardChoice] = try await readCollection("api/v1/agenda/boards", query: agendaQueryItems(boardQuery), requireCompleteCount: true)
        try await ensureRequestOwner(owner)
        guard Set(choices.map(\.id)).count == choices.count else { throw APIError.requestFailed(502, "Board choices contain duplicate identities.") }
        var boards: [Board] = []
        for choice in choices {
            guard choice.id > 0, choice.workspaceId > 0 else { throw APIError.requestFailed(502, "Board choice identity is invalid.") }
            try await ensureRequestOwner(owner)
            var full: Board = try await send(workspacePath(choice.workspaceId, "boards/\(choice.id)/metadata"))
            try await ensureRequestOwner(owner)
            guard full.id == choice.id, full.workspaceId == choice.workspaceId, full.name == choice.name,
                  full.createdAt == choice.createdAt, full.archivedAt == choice.archivedAt, full.notes != nil else {
                throw APIError.requestFailed(502, "The agenda board metadata changed during loading.")
            }
            full.workspaceName = choice.workspaceName
            boards.append(full)
        }
        return MyPlateAgenda(tasks: tasks, boards: boards)
    }

    func getCalendarAgenda(_ query: AgendaQuery) async throws -> CalendarAgenda {
        guard let from = query.from, let to = query.to, from < to, to.timeIntervalSince(from) <= 366 * 86_400 else {
            throw APIError.requestFailed(400, "An explicit calendar range of at most 366 days is required.")
        }
        let tasks: [KanbanTask] = try await readCollection("api/v1/agenda/calendar/tasks", query: agendaQueryItems(query), requireCompleteCount: true)
        try validateAgendaIdentities(tasks)
        return CalendarAgenda(tasks: tasks)
    }

    private func validateAgendaIdentities(_ tasks: [KanbanTask]) throws {
        guard Set(tasks.map(\.id)).count == tasks.count, tasks.allSatisfy({ $0.id > 0 && $0.boardId > 0 && ($0.workspaceId ?? 0) > 0 }) else {
            throw APIError.requestFailed(502, "The agenda collection identity is invalid.")
        }
    }

    func getAuthUser() async throws -> KanbanAuthUser {
        try await send("api/v1/auth/me")
    }

    func getLinkedIdentities() async throws -> [UserIdentity] {
        try await send("api/v1/auth/identities")
    }

    func getAccountDeletionSummary() async throws -> AccountDeletionSummary {
        try await send("api/v1/account/deletion")
    }

    func deleteAccount(_ request: AccountDeletionRequest) async throws -> AccountDeletionResult {
        try await send("api/v1/account/deletion", method: "POST", body: request)
    }

    func startMicrosoftTodoConnect(returnURL: URL) async throws -> ProviderAuthorizeURL {
        try await send(
            "api/v1/microsoft-todo/connect",
            method: "POST",
            body: ProviderConnectRequest(returnUrl: returnURL.absoluteString)
        )
    }

    func disconnectMicrosoftTodo() async throws -> MicrosoftTodoStatus {
        try await send("api/v1/microsoft-todo/connection", method: "DELETE")
    }

    func getMicrosoftTodoStatus() async throws -> MicrosoftTodoStatus {
        try await send("api/v1/microsoft-todo/status")
    }

    func refreshMicrosoftTodo() async throws -> MicrosoftTodoSnapshot {
        try await send("api/v1/microsoft-todo/refresh", method: "POST")
    }

    func getMicrosoftTodoLists() async throws -> [MicrosoftTodoList] {
        try await send("api/v1/microsoft-todo/lists")
    }

    func getMicrosoftTodoTasks() async throws -> [MicrosoftTodoTask] {
        try await send("api/v1/microsoft-todo/tasks")
    }

    func setMicrosoftTodoCompleted(listId: String, taskId: String, isCompleted: Bool) async throws -> MicrosoftTodoTask {
        try await send(
            "api/v1/microsoft-todo/tasks/\(Self.pathComponent(listId))/\(Self.pathComponent(taskId))/completion",
            method: "PATCH",
            body: MicrosoftTodoCompletionRequest(isCompleted: isCompleted)
        )
    }

    func importMicrosoftTodoTask(listId: String, taskId: String, options: MicrosoftTodoAddOptions) async throws -> KanbanTask {
        try await send(
            "api/v1/microsoft-todo/tasks/\(Self.pathComponent(listId))/\(Self.pathComponent(taskId))/import",
            method: "POST",
            body: options
        )
    }

    func importMicrosoftTodoTasks(_ request: MicrosoftTodoBulkImportRequest) async throws -> MicrosoftTodoBulkResult {
        try await send("api/v1/microsoft-todo/import", method: "POST", body: request)
    }

    func chat(_ request: AiChatRequest, workspaceId: Int) async throws -> AiChatResponse {
        try await send(workspacePath(workspaceId, "ai/chat"), method: "POST", body: request)
    }

    func getAiConversations(workspaceId: Int) async throws -> [AiConversationSummary] {
        try await readCollection(workspacePath(workspaceId, "ai/conversations"))
    }

    func createAiConversation(_ request: CreateAiConversationRequest, workspaceId: Int) async throws -> AiConversationDetail {
        try await send(workspacePath(workspaceId, "ai/conversations"), method: "POST", body: request)
    }

    func getAiConversation(_ conversationId: Int64, workspaceId: Int) async throws -> AiConversationDetail {
        try await send(workspacePath(workspaceId, "ai/conversations/\(conversationId)"))
    }

    func deleteAiConversation(_ conversationId: Int64, workspaceId: Int) async throws {
        try await sendNoContent(workspacePath(workspaceId, "ai/conversations/\(conversationId)"), method: "DELETE")
    }

    func sendAiConversationMessage(_ conversationId: Int64, request: SendAiConversationMessageRequest, workspaceId: Int) async throws -> SendAiConversationMessageResponse {
        try await send(workspacePath(workspaceId, "ai/conversations/\(conversationId)/messages"), method: "POST", body: request)
    }

    func executeAiConversationAction(_ conversationId: Int64, actionId: Int64, workspaceId: Int) async throws -> ExecuteAiConversationActionResponse {
        try await send(workspacePath(workspaceId, "ai/conversations/\(conversationId)/actions/\(actionId)/execute"), method: "POST")
    }

    func deleteAllAiConversations() async throws {
        try await sendNoContent("api/v1/ai/conversations", method: "DELETE")
    }

    func submitFeedback(_ request: SubmitUserFeedbackRequest) async throws -> UserFeedback {
        try await send("api/v1/feedback", method: "POST", body: request)
    }

    func getFeedbackScreenshotConfig() async throws -> FeedbackScreenshotConfig {
        try await send("api/v1/feedback/config")
    }

    func createFeedbackSubmission(_ request: CreateFeedbackSubmissionRequest) async throws -> FeedbackSubmission {
        try await send("api/v1/feedback/submissions", method: "POST", body: request)
    }

    func completeFeedbackSubmission(_ feedbackId: Int64) async throws -> UserFeedback {
        try await send("api/v1/feedback/\(feedbackId)/complete", method: "POST")
    }

    func cancelFeedbackSubmission(_ feedbackId: Int64) async throws {
        try await sendNoContent("api/v1/feedback/\(feedbackId)/cancel", method: "POST")
    }

    func getActiveAnnouncements() async throws -> [AppAnnouncement] {
        try await send("api/v1/announcements/active")
    }

    func dismissAnnouncement(_ announcementId: Int64) async throws {
        try await sendNoContent("api/v1/announcements/\(announcementId)/dismiss", method: "POST")
    }

    func getBillingOverview(refresh: Bool = false) async throws -> BillingOverview {
        try await send("api/v1/billing/overview", query: Self.refreshQuery(refresh))
    }

    func getBillingStartupAccess() async throws -> BillingStartupAccess? {
        let path = "api/v1/billing/startup-access"
        do {
            let access: BillingStartupAccess = try await readOwnedResponse(path, query: Self.refreshQuery(true))
            return access
        } catch APIError.wrongBackend(let body, let route) where route == path && Self.isMissingStartupRoute(body) {
            return nil
        }
    }

    // Only an absent endpoint permits a second, full access check. Never
    // reinterpret a structured account or Billing failure as a legacy server.
    private static func isMissingStartupRoute(_ body: String?) -> Bool {
        let text = body?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        if text.isEmpty || text.lowercased() == "not found" { return true }
        guard let fields = try? JSONSerialization.jsonObject(with: Data(text.utf8)) as? [String: Any],
              Set(fields.keys).isSubset(of: ["title", "type", "status", "instance", "traceId"]) else { return false }
        return fields.isEmpty || (fields["title"] as? String)?.lowercased() == "not found"
    }

    func getBillingPlans() async throws -> [BackendBillingPlan] {
        try await send("api/v1/billing/plans")
    }

    func getBillingStatus(refresh: Bool = false) async throws -> BackendBillingStatus {
        try await send("api/v1/billing/status", query: Self.refreshQuery(refresh))
    }

    func getBillingEntitlements(refresh: Bool = false) async throws -> BackendBillingEntitlements {
        try await send("api/v1/billing/entitlements", query: Self.refreshQuery(refresh))
    }

    func getBillingUsageSummary(meterCode: String? = "ai_credits") async throws -> BillingUsageSummary {
        let query = meterCode.map { [URLQueryItem(name: "meterCode", value: $0)] } ?? []
        return try await send("api/v1/billing/usage-summary", query: query)
    }

    func getBillingStorageUsage() async throws -> AttachmentStorageUsage {
        try await send("api/v1/billing/storage-usage")
    }

    func quoteAiChatUsage(_ request: AiChatRequest) async throws -> BillingUsageQuoteResponse {
        try await send("api/v1/billing/usage/ai-chat/quote", method: "POST", body: request)
    }

    func createBillingPortal(returnURL: URL) async throws -> BillingPortalResponse {
        try await send(
            "api/v1/billing/portal",
            method: "POST",
            body: BillingPortalRequest(returnUrl: returnURL.absoluteString)
        )
    }

    func getApplePurchaseContext() async throws -> ApplePurchaseContextResponse {
        let owner = await requestOwner()
        if let id = owner.id {
            try await AppleContextRetryGate.shared.check(deployment: baseURL, account: id)
        }
        let context: ApplePurchaseContextResponse = try await send("api/v1/billing/apple/purchase-context", method: "POST", expectedOwner: owner)
        if context.resolutionVersion == 1 {
            guard let id = owner.id, context.accountScope == String(id) else { throw BillingServiceError.resolution(.unsupported) }
        }
        return context
    }

    func resolveAppleTransaction(_ proof: AppleSignedProof) async throws -> AppleResolution {
        let path = "api/v1/billing/apple/transactions/resolve"
        let endpoint = baseURL.appendingPathComponent(path)
        return try await send(path, method: "POST", body: proof, responseDecoder: { data, response in
            guard let http = response as? HTTPURLResponse, http.statusCode == 200, http.url == endpoint else {
                throw BillingServiceError.resolution(.unsupported)
            }
            return try self.decoder.decode(AppleResolution.self, from: data)
        })
    }

    func recoverAppleSubscription(_ proof: AppleSignedProof, accountScope: String) async throws -> AppleTransactionVerifyResponse {
        try await appleCommand("subscriptions/recover", proof: proof, scope: accountScope)
    }

    func verifyAppleProof(_ proof: AppleSignedProof, accountScope: String) async throws -> AppleTransactionVerifyResponse {
        try await appleCommand("transactions/verify", proof: proof, scope: accountScope)
    }

    func applyMissedApplePurchase(_ proof: AppleSignedProof, accountScope: String) async throws -> AppleMissedPurchaseResponse {
        try await appleCommand("transactions/apply-missed", proof: proof, scope: accountScope)
    }

    private func appleCommand<T: Decodable>(_ suffix: String, proof: AppleSignedProof, scope: String) async throws -> T {
        let owner = await requestOwner()
        guard let id = owner.id, String(id) == scope else { throw BillingServiceError.sessionUnavailable }
        return try await send("api/v1/billing/apple/" + suffix, method: "POST", body: proof,
                              expectedOwner: owner, allowAuthRetry: false)
    }

    func verifyAppleTransaction(signedTransactionInfo: String?, transactionId: String?) async throws -> AppleTransactionVerifyResponse {
        try await send(
            "api/v1/billing/apple/transactions/verify",
            method: "POST",
            body: AppleTransactionVerifyRequest(
                signedTransactionInfo: signedTransactionInfo,
                transactionId: transactionId
            )
        )
    }

    func getNotificationPushConfig() async throws -> NotificationPushConfig {
        try await send("api/v1/notifications/push/config")
    }

    func getNotificationPushEndpoints() async throws -> [NotificationPushEndpoint] {
        try await send("api/v1/notifications/push/endpoints")
    }

    func registerNotificationPushEndpoint(_ request: RegisterNotificationPushEndpointRequest) async throws -> NotificationPushEndpoint {
        try await send("api/v1/notifications/push/endpoints", method: "POST", body: request)
    }

    func unregisterNotificationPushEndpoint(_ request: UnregisterNotificationPushEndpointRequest) async throws {
        try await sendNoContent("api/v1/notifications/push/endpoints/unregister", method: "POST", body: request)
    }

    func deleteNotificationPushEndpoint(_ endpointId: Int64) async throws {
        try await sendNoContent("api/v1/notifications/push/endpoints/\(endpointId)", method: "DELETE")
    }

    func getNotificationPreferences() async throws -> NotificationPreferences {
        try await send("api/v1/notifications/preferences")
    }

    func updateNotificationPreferences(_ request: UpdateNotificationPreferencesRequest) async throws -> NotificationPreferences {
        try await send("api/v1/notifications/preferences", method: "PATCH", body: request)
    }

    // Explicit complete snapshots, not incremental UI retention.
    private func readCollection<T: Decodable>(_ path: String, query: [URLQueryItem] = [], requireCompleteCount: Bool = false,
        expectedVersion: String? = nil, expectedCount: Int? = nil) async throws -> [T] {
        let owner = await requestOwner()
        var items: [T] = []
        var cursor: String?
        var version: String?
        var seen: Set<String> = []
        var totalCount: Int?
        repeat {
            try Task.checkCancellation()
            try await ensureRequestOwner(owner)
            var parameters = query + [URLQueryItem(name: "pageSize", value: "100")]
            if let cursor { parameters.append(URLQueryItem(name: "cursor", value: cursor)) }
            let page: CollectionPageResponse<T> = try await send(path, query: parameters)
            try await ensureRequestOwner(owner)
            guard page.isAnchoredWindow != true, page.items.count <= 100, !page.collectionVersion.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
                  version == nil || version == page.collectionVersion,
                  expectedVersion == nil || expectedVersion == page.collectionVersion else {
                throw APIError.requestFailed(409, "The collection changed during loading.")
            }
            if requireCompleteCount {
                if cursor == nil { totalCount = page.totalCount }
                guard let totalCount, totalCount >= 0, page.totalCount == nil || page.totalCount == totalCount else {
                    throw APIError.requestFailed(502, "The complete collection count is invalid.")
                }
            }
            version = page.collectionVersion
            // A continuation must make progress. Otherwise a malformed service
            // can keep bootstrap busy forever by returning fresh empty cursors.
            guard !page.items.isEmpty || page.nextCursor == nil else {
                throw APIError.requestFailed(502, "The collection continuation did not advance.")
            }
            items.append(contentsOf: page.items)
            cursor = page.nextCursor
            if let cursor, cursor.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || !seen.insert(cursor).inserted {
                throw APIError.requestFailed(502, "The collection continuation did not advance.")
            }
        } while cursor != nil
        try Task.checkCancellation()
        try await ensureRequestOwner(owner)
        if requireCompleteCount, totalCount != items.count || (expectedCount != nil && totalCount != expectedCount) {
            throw APIError.requestFailed(502, "The complete collection count is inconsistent.")
        }
        return items
    }

    private func requestOwner() async -> (id: Int?, generation: UInt64) {
        (authService.currentUser?.id, authService.sessionGeneration)
    }

    private func ensureRequestOwner(_ owner: (id: Int?, generation: UInt64)) async throws {
        try Task.checkCancellation()
        guard authService.currentUser?.id == owner.id,
              authService.sessionGeneration == owner.generation else { throw CancellationError() }
    }

    func readOwnedResponse<T: Decodable>(_ path: String, query: [URLQueryItem],
                                         requiredCapabilities: [String] = [], method: String = "GET",
                                         body: (any Encodable)? = nil,
                                         admission: (@MainActor @Sendable () throws -> Void)? = nil,
                                         preservesCommittedReceipt: Bool = false,
                                         responseDecoder: ((Data, URLResponse) throws -> T)? = nil) async throws -> T {
        let owner = await requestOwner()
        if !requiredCapabilities.isEmpty {
            _ = try await pagingCapabilityObservation.read(
                owner: PagingCapabilityOwner(origin: baseURL, accountID: owner.id, sessionGeneration: owner.generation),
                required: requiredCapabilities,
                fetch: { try await self.send("api/v1/paging/capabilities", expectedOwner: owner) },
                ensureOwner: { try await self.ensureRequestOwner(owner) })
        }
        let result: T = try await send(path, method: method, query: query, body: body, expectedOwner: owner,
                                      responseOwnership: preservesCommittedReceipt ? .committedWrite : .currentOwner,
                                      admission: admission, responseDecoder: responseDecoder)
        if !preservesCommittedReceipt { try await ensureRequestOwner(owner) }
        return result
    }

    private enum ResponseOwnership: Equatable {
        case currentOwner
        case committedWrite
    }

    private func send<T: Decodable>(_ path: String, method: String = "GET", query: [URLQueryItem] = [],
                                    body: (any Encodable)? = nil,
                                    expectedOwner: (id: Int?, generation: UInt64)? = nil,
                                    allowAuthRetry: Bool = true,
                                    responseOwnership: ResponseOwnership = .currentOwner,
                                    admission: (@MainActor @Sendable () throws -> Void)? = nil,
                                    failureDecoder: ((Data, HTTPURLResponse, APIError) -> Error)? = nil,
                                    responseDecoder: ((Data, URLResponse) throws -> T)? = nil) async throws -> T {
        let owner: (id: Int?, generation: UInt64)
        if let expectedOwner { owner = expectedOwner }
        else { owner = await requestOwner() }
        var didRetryBillingAccess = false
        var didRecoverAuthentication = false
        while true {
            try await ensureRequestOwner(owner)
            do {
                var request = try await makeRequest(path, method: method, query: query, body: body)
                #if KT_INTERNAL_PURCHASE_CAPTURE && os(iOS)
                let capture: InternalPurchaseCapture.Ticket?
                if path == "api/v1/billing/apple/transactions/resolve", let id = PurchaseCaptureOrigin.verifiedID {
                    capture = InternalPurchaseCapture.shared.begin(host: request.url?.host, account: owner.id, id: id, fromTap: PurchaseCaptureOrigin.statusTap)
                } else { capture = nil }
                if let capture {
                    let span = UUID().uuidString.replacingOccurrences(of: "-", with: "").lowercased().prefix(16)
                    request.setValue("00-\(capture.trace)-\(span)-01", forHTTPHeaderField: "traceparent")
                }
                #endif
                if didRetryBillingAccess { request.cachePolicy = .reloadIgnoringLocalCacheData }
                #if DEBUG && STAGING && !BOARDS_COMMUNITY
                if path == "api/v1/billing/apple/purchase-context" {
                    request.cachePolicy = .reloadIgnoringLocalCacheData
                    request.setValue("no-cache, no-store", forHTTPHeaderField: "Cache-Control")
                }
                #endif
                try await ensureRequestOwner(owner)
                let (data, response) = try await perform(request, owner: owner,
                    responseOwnership: responseOwnership, admission: admission)
                if responseOwnership == .currentOwner { try await ensureRequestOwner(owner) }
                #if KT_INTERNAL_PURCHASE_CAPTURE && os(iOS)
                if let capture {
                    let result = (response as? HTTPURLResponse).flatMap {
                        $0.statusCode == 200 && $0.url == request.url ? try? decoder.decode(AppleResolution.self, from: data) : nil
                    }
                    InternalPurchaseCapture.shared.record(capture, result: result)
                    try await ensureRequestOwner(owner)
                }
                #endif
                if path.hasPrefix("api/v1/billing/apple/"), let http = response as? HTTPURLResponse, http.statusCode == 404 {
                    throw APIError.requestFailed(404, "This purchase operation is unavailable.", path: path)
                }
                if !didRetryBillingAccess, method == "GET",
                   let delay = billingAccessRetryDelay(response: response, data: data) {
                    didRetryBillingAccess = true
                    try await Task.sleep(for: .seconds(delay))
                    continue
                }
                if path == "api/v1/billing/apple/purchase-context", let id = owner.id,
                   let http = response as? HTTPURLResponse, http.statusCode == 429 {
                    await AppleContextRetryGate.shared.record(deployment: baseURL, account: id,
                        retryAfter: http.value(forHTTPHeaderField: "Retry-After"))
                    try await ensureRequestOwner(owner)
                    throw APIError.requestFailed(429, "Please wait a moment and try again.", path: path)
                }
                let appleReadOrCommand = path == "api/v1/billing/apple/transactions/resolve" || path == "api/v1/billing/apple/subscriptions/recover" ||
                    path == "api/v1/billing/apple/transactions/apply-missed" ||
                    (path == "api/v1/billing/apple/transactions/verify" && !allowAuthRetry)
                if appleReadOrCommand, let http = response as? HTTPURLResponse,
                   http.statusCode == 429 || (http.statusCode == 503 && ["apple_status_unavailable", "apple_recovery_preflight_unavailable"]
                       .contains((try? decoder.decode(APIProblemDetails.self, from: data))?.code ?? "")) {
                    let now = Date()
                    let delay = PagingRetryAfterGate.deadline(http.value(forHTTPHeaderField: "Retry-After"), now: now)?.timeIntervalSince(now) ?? 5
                    let preflightRejected = http.statusCode == 429 ||
                        (try? decoder.decode(APIProblemDetails.self, from: data))?.code == "apple_recovery_preflight_unavailable"
                    throw AppleResolutionReadDelay(seconds: max(0, delay), commandRejectedBeforeProcessing: preflightRejected,
                        isResolverRateLimit: http.statusCode == 429 && path == "api/v1/billing/apple/transactions/resolve",
                        isStatusReadUnavailable: http.statusCode == 503 && !preflightRejected &&
                            path == "api/v1/billing/apple/transactions/resolve")
                }
                do {
                    try validate(response: response, data: data, path: path)
                } catch let error as APIError {
                    // Authentication/environment rejection keeps its normal session handling.
                    if let failureDecoder, let http = response as? HTTPURLResponse,
                       http.statusCode != 401, error.environmentAccessIssue == nil {
                        throw failureDecoder(data, http, error)
                    }
                    throw error
                }
                return try responseDecoder?(data, response) ?? decoder.decode(T.self, from: data)
            } catch let error as APIError {
                try await ensureRequestOwner(owner)
                if let issue = error.environmentAccessIssue {
                    await authService.invalidateSession(for: .environmentRestricted(issue))
                    throw AuthError.environmentAccessDenied(issue)
                }
                guard error.statusCode == 401 else { throw error }
                guard allowAuthRetry else { throw AuthError.sessionUnavailable }
                guard !didRecoverAuthentication else { throw AuthError.authenticatedRequestUnavailable }
                didRecoverAuthentication = true
                try await recoverAuthenticationForRetry()
            }
        }
    }

    private func billingAccessRetryDelay(response: URLResponse, data: Data) -> TimeInterval? {
        guard let http = response as? HTTPURLResponse, http.statusCode == 503,
              let problem = try? decoder.decode(APIProblemDetails.self, from: data),
              problem.code?.normalizedProblemValue == APIError.billingAccessRefreshRequiredCode else { return nil }

        // The access result was superseded. Wait briefly, but never retry before a
        // longer server deadline or keep a foreground read waiting indefinitely.
        guard let header = http.value(forHTTPHeaderField: "Retry-After") else { return 1 }
        let now = Date()
        guard let deadline = PagingRetryAfterGate.deadline(header, now: now) else { return nil }
        let delay = max(0, deadline.timeIntervalSince(now))
        return delay <= 5 ? delay : nil
    }

    private func sendNoContent(_ path: String, method: String, body: (any Encodable)? = nil) async throws {
        let owner = await requestOwner()
        do {
            let request = try await makeRequest(path, method: method, body: body)
            try await ensureRequestOwner(owner)
            let (data, response) = try await perform(request, owner: owner)
            try await ensureRequestOwner(owner)
            try validate(response: response, data: data, path: path)
        } catch let error as APIError {
            try await ensureRequestOwner(owner)
            if let issue = error.environmentAccessIssue {
                await authService.invalidateSession(for: .environmentRestricted(issue))
                throw AuthError.environmentAccessDenied(issue)
            }
            guard error.statusCode == 401 else { throw error }
            try await recoverAuthenticationForRetry()
            try await ensureRequestOwner(owner)
            do {
                let request = try await makeRequest(path, method: method, body: body)
                try await ensureRequestOwner(owner)
                let (data, response) = try await perform(request, owner: owner)
                try await ensureRequestOwner(owner)
                try validate(response: response, data: data, path: path)
            } catch let retryError as APIError {
                try await ensureRequestOwner(owner)
                if let issue = retryError.environmentAccessIssue {
                    await authService.invalidateSession(for: .environmentRestricted(issue))
                    throw AuthError.environmentAccessDenied(issue)
                }
                guard retryError.statusCode == 401 else { throw retryError }
                throw AuthError.authenticatedRequestUnavailable
            }
        }
    }

    private func recoverAuthenticationForRetry() async throws {
        do {
            try await authService.recoverAuthenticationAfterUnauthorized()
        } catch let authError as AuthError {
            switch authError {
            case .sessionUnavailable, .environmentAccessDenied:
                throw authError
            default:
                throw AuthError.authenticatedRequestUnavailable
            }
        } catch is CancellationError {
            throw CancellationError()
        } catch let apiError as APIError {
            if case .backendUnavailable = apiError { throw apiError }
            if let status = apiError.statusCode, APIError.isGatewayAvailabilityStatus(status) {
                throw apiError
            }
            throw AuthError.authenticatedRequestUnavailable
        } catch let urlError as URLError {
            if urlError.code == .cancelled { throw CancellationError() }
            throw urlError
        } catch {
            throw AuthError.authenticatedRequestUnavailable
        }
    }

    private func workspacePath(_ workspaceId: Int, _ suffix: String) -> String {
        "api/v1/workspaces/\(workspaceId)/\(suffix)"
    }

    private static func pathComponent(_ value: String) -> String {
        var allowed = CharacterSet.urlPathAllowed
        allowed.remove(charactersIn: "/?#[]@!$&'()*+,;=")
        return value.addingPercentEncoding(withAllowedCharacters: allowed) ?? value
    }

    private static func refreshQuery(_ refresh: Bool) -> [URLQueryItem] {
        refresh ? [URLQueryItem(name: "refresh", value: "true")] : []
    }

    private func agendaQueryItems(_ query: AgendaQuery) -> [URLQueryItem] {
        let formatter = ISO8601DateFormatter()
        var items = [URLQueryItem(name: "scope", value: query.scope.rawValue)]
        if let workspaceId = query.workspaceId, workspaceId > 0 {
            items.append(URLQueryItem(name: "workspaceId", value: String(workspaceId)))
        }
        if let date = query.date {
            let localDayFormatter = ISO8601DateFormatter()
            localDayFormatter.timeZone = .current
            items.append(URLQueryItem(name: "date", value: localDayFormatter.string(from: date)))
        }
        if let from = query.from {
            items.append(URLQueryItem(name: "from", value: formatter.string(from: from)))
        }
        if let to = query.to {
            items.append(URLQueryItem(name: "to", value: formatter.string(from: to)))
        }
        if let value = query.query?.trimmingCharacters(in: .whitespacesAndNewlines), !value.isEmpty {
            items.append(URLQueryItem(name: "query", value: value))
        }
        if let value = query.priority?.trimmingCharacters(in: .whitespacesAndNewlines), !value.isEmpty {
            items.append(URLQueryItem(name: "priority", value: value))
        }
        if let includeArchived = query.includeArchived {
            items.append(URLQueryItem(name: "includeArchived", value: String(includeArchived)))
        }
        return items
    }

    private func perform(_ request: URLRequest, owner: (id: Int?, generation: UInt64),
                         responseOwnership: ResponseOwnership = .currentOwner,
                         admission: (@MainActor @Sendable () throws -> Void)? = nil) async throws -> (Data, URLResponse) {
        let path = request.url?.path ?? ""
        let hasPageSize = request.url.flatMap { URLComponents(url: $0, resolvingAgainstBaseURL: false) }?
            .queryItems?.contains(where: { $0.name == "pageSize" }) == true
        let isPagedRead = PagingRetryAfterGate.isPagedRead(method: request.httpMethod, path: path, hasPageSize: hasPageSize)
        let retryOwner = PagingRetryAfterGate.Owner(userID: owner.id, generation: owner.generation)
        if isPagedRead {
            try await pagingRetryGate.check(owner: retryOwner, path: path)
            try await ensureRequestOwner(owner)
        }
        do {
            try await ensureRequestOwner(owner)
            try admission?()
            let result = try await session.data(for: request)
            if responseOwnership == .currentOwner { try await ensureRequestOwner(owner) }
            if isPagedRead, let response = result.1 as? HTTPURLResponse {
                await pagingRetryGate.record(status: response.statusCode,
                    retryAfter: response.value(forHTTPHeaderField: "Retry-After"),
                    owner: retryOwner, path: path)
            }
            return result
        } catch let error as URLError {
            switch error.code {
            case .cancelled where request.httpMethod == "GET":
                // URLSession reports cancelled reads as URLError rather than
                // Swift cancellation. Retired UI reads must not publish a
                // "cancelled" alert or turn a usable page into a retry error.
                // Preserve write errors: dispatch may have committed remotely.
                throw CancellationError()
            case .cannotFindHost, .cannotConnectToHost, .networkConnectionLost, .notConnectedToInternet, .timedOut, .dnsLookupFailed:
                throw APIError.backendUnavailable(error.localizedDescription, path: request.url?.path)
            default:
                throw error
            }
        }
    }

    private func makeRequest(_ path: String, method: String, query: [URLQueryItem] = [], body: (any Encodable)? = nil) async throws -> URLRequest {
        let pathParts = path.split(separator: "?", maxSplits: 1, omittingEmptySubsequences: false)
        let cleanPath = String(pathParts.first ?? "")
        var baseString = baseURL.absoluteString
        while baseString.hasSuffix("/") {
            baseString.removeLast()
        }
        guard var components = URLComponents(string: "\(baseString)/\(cleanPath)") else {
            throw APIError.invalidURL
        }
        if pathParts.count > 1 {
            components.percentEncodedQuery = String(pathParts[1])
        }
        if !query.isEmpty {
            components.queryItems = (components.queryItems ?? []) + query
            // URLComponents permits literal '+' in a query, but the API's form-style
            // query decoder treats it as a space. Preserve positive ISO8601 offsets,
            // search text and opaque cursors without double-encoding existing escapes.
            components.percentEncodedQuery = components.percentEncodedQuery?.replacingOccurrences(of: "+", with: "%2B")
        }
        guard let url = components.url else { throw APIError.invalidURL }
        var request = URLRequest(url: url)
        request.httpMethod = method
        for (key, value) in try await authService.authenticationHeaders() {
            request.setValue(value, forHTTPHeaderField: key)
        }
        if let body {
            request.httpBody = try encoder.encode(AnyEncodable(body))
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        }
        return request
    }

    private func validate(response: URLResponse, data: Data, path: String) throws {
        guard let http = response as? HTTPURLResponse else { return }
        guard (200..<300).contains(http.statusCode) else {
            let rawBody = String(data: data, encoding: .utf8)
            if http.statusCode == 404, isWorkspaceScopedRoute(path) {
                logFailedRequest(status: http.statusCode, path: path, detail: APIError.workspaceRouteMissingMessage)
                throw APIError.requestFailed(
                    http.statusCode,
                    APIError.workspaceRouteMissingMessage,
                    rawBody: rawBody,
                    path: path
                )
            }
            if let problem = try? decoder.decode(APIProblemDetails.self, from: data), problem.hasProblemContent {
                if http.statusCode == 404, path.hasPrefix("api/v1/"), problem.isPlainNotFound {
                    logFailedRequest(status: http.statusCode, path: path, detail: APIError.wrongBackendMessage)
                    throw APIError.wrongBackend(rawBody, path: path)
                }
                let detail = APIError.sanitizeMessage(problem.cleanDetail)
                if let diagnostic = APIRestrictedEnvironmentDiagnosticMetadata.resolve(
                    host: baseURL.host,
                    statusCode: http.statusCode,
                    problem: problem
                ) {
                    logRestrictedEnvironmentFailure(diagnostic)
                } else {
                    logFailedRequest(status: http.statusCode, path: path, detail: detail)
                }
                throw APIError.requestFailed(
                    http.statusCode,
                    detail,
                    traceId: problem.traceId,
                    rawBody: rawBody,
                    path: path
                )
            }
            if let backendError = try? decoder.decode(APIBackendErrorDetails.self, from: data), backendError.hasContent {
                let detail = APIError.sanitizeMessage(backendError.cleanDetail)
                logFailedRequest(status: http.statusCode, path: path, detail: detail)
                throw APIError.requestFailed(http.statusCode, detail, rawBody: rawBody, path: path)
            }
            if http.statusCode == 404, path.hasPrefix("api/v1/") {
                logFailedRequest(status: http.statusCode, path: path, detail: APIError.wrongBackendMessage)
                throw APIError.wrongBackend(rawBody, path: path)
            }
            let detail = APIError.sanitizeMessage(rawBody ?? "")
            logFailedRequest(status: http.statusCode, path: path, detail: detail)
            if detail == APIError.backendUnavailableMessage {
                throw APIError.backendUnavailable(rawBody, path: path)
            }
            throw APIError.requestFailed(http.statusCode, detail, rawBody: rawBody, path: path)
        }
    }

    private func isWorkspaceScopedRoute(_ path: String) -> Bool {
        let cleanPath = path.split(separator: "?", maxSplits: 1, omittingEmptySubsequences: false).first.map(String.init) ?? path
        return cleanPath == "api/v1/workspaces" || cleanPath.hasPrefix("api/v1/workspaces/")
    }

    private func logFailedRequest(status: Int, path: String, detail: String) {
        #if DEBUG
        let cleanDetail = APIError.sanitizeMessage(detail)
        print("[APIDiagnostics] request failed status=\(status) path=\(path) detail=\(cleanDetail)")
        #endif
    }

    private func logRestrictedEnvironmentFailure(_ metadata: APIRestrictedEnvironmentDiagnosticMetadata) {
        #if DEBUG
        print(metadata.debugLogMessage)
        #endif
    }
}

nonisolated struct APIProblemDetails: Decodable {
    var type: String?
    var title: String?
    var detail: String?
    var error: String?
    var status: Int?
    var code: String?
    var feature: String?
    var billingState: String?
    var traceId: String?
    var errors: [String: [String]]?

    private enum CodingKeys: String, CodingKey {
        case type
        case title
        case detail
        case error
        case status
        case code
        case feature
        case featureKey
        case billingFeature
        case billingState
        case traceId
        case errors
        case extensions
    }

    private nonisolated struct Extensions: Decodable {
        var code: String?
        var feature: String?
        var featureKey: String?
        var billingFeature: String?
        var billingState: String?
        var traceId: String?
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let extensions = try container.decodeIfPresent(Extensions.self, forKey: .extensions)

        type = try container.decodeIfPresent(String.self, forKey: .type)
        title = try container.decodeIfPresent(String.self, forKey: .title)
        detail = try container.decodeIfPresent(String.self, forKey: .detail)
        error = try container.decodeIfPresent(String.self, forKey: .error)
        status = try container.decodeIfPresent(Int.self, forKey: .status)
        code = try container.decodeIfPresent(String.self, forKey: .code) ?? extensions?.code
        feature = try container.decodeIfPresent(String.self, forKey: .feature)
            ?? container.decodeIfPresent(String.self, forKey: .featureKey)
            ?? container.decodeIfPresent(String.self, forKey: .billingFeature)
            ?? extensions?.feature
            ?? extensions?.featureKey
            ?? extensions?.billingFeature
        billingState = try container.decodeIfPresent(String.self, forKey: .billingState)
            ?? extensions?.billingState
        traceId = try container.decodeIfPresent(String.self, forKey: .traceId)
            ?? extensions?.traceId
        errors = try container.decodeIfPresent([String: [String]].self, forKey: .errors)
    }

    var hasProblemContent: Bool {
        !(type ?? "").trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            || !(title ?? "").trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            || !(detail ?? "").trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            || !(error ?? "").trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            || status != nil
            || !(code ?? "").trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            || !(feature ?? "").trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            || !(billingState ?? "").trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            || !(traceId ?? "").trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            || !(errors ?? [:]).isEmpty
    }

    var cleanDetail: String {
        if let detail, !detail.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            return detail
        }
        if let error, !error.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            return error
        }
        if let title, !title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            return title
        }
        if let errors, !errors.isEmpty {
            return errors
                .sorted { $0.key < $1.key }
                .flatMap { key, values in values.map { "\(key): \($0)" } }
                .joined(separator: "\n")
        }
        if let status {
            return "Request failed with status \(status)."
        }
        return "The request could not be completed."
    }

    var isPlainNotFound: Bool {
        let hasDetail = !(detail ?? "").trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        let hasErrors = !(errors ?? [:]).isEmpty
        let titleText = (title ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        return !hasDetail && !hasErrors && titleText.localizedCaseInsensitiveCompare("Not Found") == .orderedSame
    }
}

struct APIBackendErrorDetails: Decodable {
    var error: String?
    var code: String?

    var hasContent: Bool {
        !(error ?? "").trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            || !(code ?? "").trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    var cleanDetail: String {
        if let error, !error.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            return error
        }
        if let code, !code.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            return code.replacingOccurrences(of: "_", with: " ").capitalized
        }
        return "The request could not be completed."
    }
}

private extension String {
    nonisolated var normalizedProblemValue: String {
        trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
    }
}

private struct AnyEncodable: Encodable {
    private let encodeClosure: (Encoder) throws -> Void

    init(_ value: any Encodable) {
        encodeClosure = value.encode(to:)
    }

    func encode(to encoder: Encoder) throws {
        try encodeClosure(encoder)
    }
}

extension JSONDecoder.DateDecodingStrategy {
    static let iso8601WithFallback = JSONDecoder.DateDecodingStrategy.custom { decoder in
        let container = try decoder.singleValueContainer()
        let value = try container.decode(String.self)
        let iso = ISO8601DateFormatter()
        iso.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        if let date = iso.date(from: value) {
            return date
        }
        iso.formatOptions = [.withInternetDateTime]
        if let date = iso.date(from: value) {
            return date
        }
        throw DecodingError.dataCorruptedError(in: container, debugDescription: "Invalid ISO-8601 date: \(value)")
    }
}
