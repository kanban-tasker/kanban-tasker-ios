import Foundation
import Observation

@MainActor
@Observable
final class AIChatViewModel {
    private let allowsSharing: (WorkspaceStore) -> Bool

    init(allowsSharing: @escaping (WorkspaceStore) -> Bool = { KoraSharingPermission(store: $0)?.isAllowed() == true }) {
        self.allowsSharing = allowsSharing
    }

    // Avoid synthesized isolated teardown on early iOS 26 runtimes (swift#88036).
    // Session cleanup remains explicit; this performs no actor-owned work.
    nonisolated deinit {}

    private struct ConversationOperationContext {
        let accountGeneration: UInt
        let workspaceId: Int
        let sessionGeneration: UInt
        let conversationGeneration: UInt
        let selectedConversation: AiConversationSummary?
        let boardId: Int?
    }

    var selectedBoardId: Int?
    var messages: [AiChatMessage] = []
    var conversations: [AiConversationSummary] = []
    var selectedConversation: AiConversationSummary?
    var isLoadingConversations = false
    var isLoadingConversation = false
    var conversationErrorMessage: String?
    var deletingConversationId: Int64?
    var isDeletingAllHistory = false
    var historyStatusMessage: String?
    var input = ""
    var isBusy = false
    private var requestError: String?
    private var rejectedRegion: AiAvailability?
    var errorMessage: String? {
        get {
            if let rejectedRegion, region.decision == rejectedRegion { return rejectedRegion.message }
            return requestError
        }
        set {
            requestError = newValue
            rejectedRegion = nil
        }
    }

    private func showRegionalDenial(_ denial: AiAvailability) {
        requestError = nil
        rejectedRegion = denial
    }
    var usageQuote: BillingUsageQuoteResponse?
    var quotedInput: String?
    var pendingReservedCredits = 0
    var needsCreditTopUp = false
    let region = AiRegionalAvailabilityState()
    private var sendPreflightID: UUID?

    var isSendingOrCheckingRegion: Bool {
        isBusy || sendPreflightID != nil
    }

    private(set) var hasLoadedConversationHistory = false
    private(set) var historyWindow: AiHistoryWindow<AiConversationSummary>?
    private(set) var transcriptWindow: AiHistoryWindow<AiConversationMessage>?
    private(set) var historyPagingRequestID = UUID()
    private(set) var transcriptPagingRequestID = UUID()
    private(set) var pendingExchangeMessage: String?
    private(set) var isCheckingExchange = false
    private(set) var outgoingMessage: AiChatMessage?
    private(set) var recentExchangeMessages: [AiChatMessage] = []
    private(set) var exchangeStatusRetryAt: Date?

    struct HistoryOwner: Equatable {
        let origin: URL
        let api: ObjectIdentifier
        let auth: ObjectIdentifier
        let userID: Int?
        let authGeneration: UInt64
        let accountGeneration: UInt
        let sessionGeneration: UInt
        let workspaceID: Int
    }

    private struct PendingExchange {
        let owner: HistoryOwner
        let api: any KanbanAPIProviding
        let conversationID: Int64
        let request: SendAiConversationMessageRequest
        let conversationGeneration: UInt
    }

    @MainActor private final class WriteDispatchProbe {
        var mayHaveDispatched = false
    }

    @ObservationIgnored private var historyOwner: HistoryOwner?
    @ObservationIgnored private var pendingExchange: PendingExchange?
    @ObservationIgnored private var uncertainCreateOwner: HistoryOwner?
    @ObservationIgnored private var transcriptServerIDs: [UUID: Int64] = [:]

    @ObservationIgnored private var activeConversationGeneration: UInt = 0
    @ObservationIgnored private var activeSessionGeneration: UInt = 0
    @ObservationIgnored private var activeConversationHistoryLoadID: UUID?
    @ObservationIgnored private var activeConversationLoadID: UUID?
    @ObservationIgnored private var conversationHistoryMutationGeneration: UInt = 0
    @ObservationIgnored private var activeSendID: UUID?

    var hasSelectedConversation: Bool {
        selectedConversation != nil
    }

    func loadConversations(using store: WorkspaceStore, billing: BillingStore? = nil, force: Bool = false) async {
        if store.usesBoundedDiscoveryCatalogs {
            await loadHostedHistory(using: store, billing: billing, force: force)
            return
        }
        guard !isLoadingConversations else { return }
        // Access presentation owns authoritative cleanup. A transient Billing
        // refresh or outage must not erase an already-loaded transcript.
        guard billing?.canUseAI ?? true else { return }
        guard let workspaceId = try? store.requireSelectedWorkspaceId() else { return }
        if !force, hasLoadedConversationHistory { return }
        let accountGeneration = store.captureAccountOperationGeneration()
        let sessionGeneration = activeSessionGeneration
        let historyMutationGeneration = conversationHistoryMutationGeneration
        let requestID = UUID()

        activeConversationHistoryLoadID = requestID
        isLoadingConversations = true
        conversationErrorMessage = nil
        defer {
            if activeConversationHistoryLoadID == requestID {
                activeConversationHistoryLoadID = nil
                isLoadingConversations = false
            }
        }

        do {
            let loaded = try await store.api.getAiConversations(workspaceId: workspaceId)
                .sorted { $0.lastMessageAt > $1.lastMessageAt }
            guard isAccountWorkspaceCurrent(
                accountGeneration: accountGeneration,
                workspaceId: workspaceId,
                store: store
            ), billing?.aiAccess != .requiresPersonal,
               activeConversationHistoryLoadID == requestID,
               activeSessionGeneration == sessionGeneration,
               conversationHistoryMutationGeneration == historyMutationGeneration
            else { return }
            conversations = loaded
            conversationHistoryMutationGeneration &+= 1
            hasLoadedConversationHistory = true
        } catch {
            guard isAccountWorkspaceCurrent(
                accountGeneration: accountGeneration,
                workspaceId: workspaceId,
                store: store
            ), billing?.aiAccess != .requiresPersonal,
               activeConversationHistoryLoadID == requestID,
               activeSessionGeneration == sessionGeneration,
               conversationHistoryMutationGeneration == historyMutationGeneration
            else { return }
            conversationErrorMessage = cleanError(APIError.userFacingMessage(for: error))
        }
    }

    func loadConversation(
        _ summary: AiConversationSummary,
        using store: WorkspaceStore,
        billing: BillingStore? = nil,
        expectedWindow: AiHistoryWindow<AiConversationSummary>? = nil
    ) async {
        if store.usesBoundedDiscoveryCatalogs {
            if let expectedWindow, !isHistoryWindowCurrent(expectedWindow, using: store) { return }
            await loadHostedConversation(summary, using: store, billing: billing)
            return
        }
        guard (billing?.aiAccess ?? .allowed) == .allowed,
              store.selectedWorkspaceId == summary.workspaceId
        else { return }
        activeConversationGeneration &+= 1
        let conversationGeneration = activeConversationGeneration
        let sessionGeneration = activeSessionGeneration
        let accountGeneration = store.captureAccountOperationGeneration()
        let requestID = UUID()
        activeConversationLoadID = requestID
        isLoadingConversation = true
        conversationErrorMessage = nil
        defer {
            if activeConversationLoadID == requestID {
                activeConversationLoadID = nil
                isLoadingConversation = false
            }
        }

        do {
            let detail = try await store.api.getAiConversation(summary.id, workspaceId: summary.workspaceId)
            guard activeConversationGeneration == conversationGeneration,
                  activeSessionGeneration == sessionGeneration,
                  billing?.aiAccess != .requiresPersonal,
                  isAccountWorkspaceCurrent(
                    accountGeneration: accountGeneration,
                    workspaceId: summary.workspaceId,
                    store: store
                  )
            else { return }
            selectedConversation = detail.summary
            selectedBoardId = detail.boardId
            messages = Self.uiMessages(from: detail.messages)
            upsertConversation(detail.summary)
            clearDraftQuote()
            errorMessage = nil
        } catch {
            guard activeConversationGeneration == conversationGeneration,
                  activeSessionGeneration == sessionGeneration,
                  billing?.aiAccess != .requiresPersonal,
                  isAccountWorkspaceCurrent(
                    accountGeneration: accountGeneration,
                    workspaceId: summary.workspaceId,
                    store: store
                  )
            else { return }
            conversationErrorMessage = cleanError(APIError.userFacingMessage(for: error))
        }
    }

    func startNewChat() {
        transcriptWindow?.close()
        transcriptWindow = nil
        transcriptServerIDs = [:]
        activeConversationGeneration &+= 1
        activeConversationLoadID = nil
        isLoadingConversation = false
        selectedConversation = nil
        messages = []
        recentExchangeMessages = []
        outgoingMessage = nil
        errorMessage = nil
        historyStatusMessage = nil
        clearDraftQuote()
    }

    func deleteConversation(_ summary: AiConversationSummary, using store: WorkspaceStore,
                            window: AiHistoryWindow<AiConversationSummary>? = nil) async {
        guard deletingConversationId == nil else { return }
        if store.usesBoundedDiscoveryCatalogs {
            guard let window, historyWindow === window, let owner = historyOwner,
                  ownsHistory(owner, store: store), summary.workspaceId == owner.workspaceID else { return }
        }
        let capturedOwner = historyOwner
        let selectionIntent = activeConversationGeneration
        let api = store.api
        deletingConversationId = summary.id
        conversationErrorMessage = nil
        defer { deletingConversationId = nil }

        do {
            try await api.deleteAiConversation(summary.id, workspaceId: summary.workspaceId)
            if store.usesBoundedDiscoveryCatalogs {
                guard let capturedOwner, ownsHistory(capturedOwner, store: store), historyWindow === window else { return }
                window?.acknowledgeDeletion(summary.id)
            }
            conversations.removeAll { $0.id == summary.id }
            conversationHistoryMutationGeneration &+= 1
            if selectedConversation?.id == summary.id, activeConversationGeneration == selectionIntent {
                startNewChat()
            }
        } catch {
            if let capturedOwner, !ownsHistory(capturedOwner, store: store) { return }
            conversationErrorMessage = cleanError(APIError.userFacingMessage(for: error))
        }
    }

    func deleteAllHistory(using store: WorkspaceStore) async {
        guard !isDeletingAllHistory else { return }
        let owner = makeHistoryOwner(store)
        let api = store.api
        isDeletingAllHistory = true
        historyStatusMessage = nil
        conversationErrorMessage = nil
        defer { isDeletingAllHistory = false }

        do {
            try await api.deleteAllAiConversations()
            if store.usesBoundedDiscoveryCatalogs {
                guard makeHistoryOwner(store) == owner else { return }
                historyWindow?.close()
                historyWindow = nil
                hasLoadedConversationHistory = false
            }
            conversations = []
            conversationHistoryMutationGeneration &+= 1
            startNewChat()
            historyStatusMessage = "Kora conversation history deleted."
        } catch {
            if store.usesBoundedDiscoveryCatalogs, makeHistoryOwner(store) != owner { return }
            conversationErrorMessage = cleanError(APIError.userFacingMessage(for: error))
        }
    }

    func refreshQuote(using store: WorkspaceStore, billing: BillingStore? = nil) async {
        if billing?.hasUnmeteredAI == true {
            clearDraftQuote()
            return
        }
        guard allowsSharing(store) else { return }
        let access = billing?.aiAccess ?? .allowed
        guard access == .allowed else {
            if access == .requiresPersonal {
                clearDraftQuote()
            }
            return
        }
        let content = input.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !content.isEmpty else {
            clearDraftQuote()
            return
        }
        guard let workspaceId = try? store.requireSelectedWorkspaceId() else { return }
        let accountGeneration = store.captureAccountOperationGeneration()
        let sessionGeneration = activeSessionGeneration
        let conversationGeneration = activeConversationGeneration
        let boardId = selectedBoardId, projectedMessages = messages
        do {
            let systemContent = try await workspaceContextContent(store: store, workspaceId: workspaceId, boardId: boardId)
            guard isAccountWorkspaceCurrent(accountGeneration: accountGeneration, workspaceId: workspaceId, store: store),
                  activeSessionGeneration == sessionGeneration, activeConversationGeneration == conversationGeneration,
                  selectedBoardId == boardId, input.trimmingCharacters(in: .whitespacesAndNewlines) == content,
                  billing?.aiAccess != .requiresPersonal else { return }
            let quoteMessages = try await hostedQuoteMessages(using: store, fallback: projectedMessages)
            guard allowsSharing(store), isAccountWorkspaceCurrent(accountGeneration: accountGeneration, workspaceId: workspaceId, store: store),
                  activeConversationGeneration == conversationGeneration else { return }
            let quote = try await store.api.quoteAiChatUsage(request(content: content, systemContent: systemContent,
                workspaceId: workspaceId, boardId: boardId, projectedMessages: quoteMessages))
            guard isAccountWorkspaceCurrent(
                accountGeneration: accountGeneration,
                workspaceId: workspaceId,
                store: store
            ), activeSessionGeneration == sessionGeneration,
               activeConversationGeneration == conversationGeneration,
               selectedBoardId == boardId,
               input.trimmingCharacters(in: .whitespacesAndNewlines) == content
            else { return }
            if billing?.aiAccess == .requiresPersonal {
                clearDraftQuote()
                return
            }
            usageQuote = quote
            quotedInput = content
            needsCreditTopUp = usageQuote?.allowed == false
        } catch {
            guard isAccountWorkspaceCurrent(
                accountGeneration: accountGeneration,
                workspaceId: workspaceId,
                store: store
            ), activeSessionGeneration == sessionGeneration,
               activeConversationGeneration == conversationGeneration,
               selectedBoardId == boardId,
               input.trimmingCharacters(in: .whitespacesAndNewlines) == content
            else { return }
            let currentAccess = billing?.aiAccess ?? .allowed
            if currentAccess == .allowed || currentAccess == .requiresPersonal {
                clearDraftQuote()
                if let denial = AiAvailability.rejection(from: error) {
                    region.recordDenial(denial)
                }
            }
        }
    }

    func send(using store: WorkspaceStore, billing: BillingStore? = nil, prompt: String? = nil) async {
        guard allowsSharing(store) else { return }
        guard !isSendingOrCheckingRegion else { return }
        let preflightID = UUID()
        sendPreflightID = preflightID
        defer {
            if sendPreflightID == preflightID { sendPreflightID = nil }
            if outgoingMessage?.id == preflightID { outgoingMessage = nil }
        }
        // This is local feedback only. Keep the draft and all server admission checks intact.
        if store.usesBoundedDiscoveryCatalogs, store.isAuthenticated, store.selectedWorkspaceId > 0,
           (billing?.aiAccess ?? .allowed) == .allowed, pendingExchange == nil, uncertainCreateOwner == nil {
            let text = (prompt ?? input).trimmingCharacters(in: .whitespacesAndNewlines)
            if !text.isEmpty {
                _ = configureHistory(using: store)
                outgoingMessage = AiChatMessage(id: preflightID, role: .user, content: text)
            }
        }
        let generation = store.captureAccountOperationGeneration()
        let workspaceIdBeforeCheck = store.selectedWorkspaceId
        let sessionGenerationBeforeCheck = activeSessionGeneration
        let conversationGenerationBeforeCheck = activeConversationGeneration
        let boardIdBeforeCheck = selectedBoardId
        let inputBeforeCheck = input
        let availability = await region.checkForSend(using: store)
        guard generation == store.captureAccountOperationGeneration(),
              workspaceIdBeforeCheck == store.selectedWorkspaceId,
              sessionGenerationBeforeCheck == activeSessionGeneration,
              conversationGenerationBeforeCheck == activeConversationGeneration,
              boardIdBeforeCheck == selectedBoardId,
              inputBeforeCheck == input,
              !Task.isCancelled, allowsSharing(store) else { return }
        guard availability.available else {
            showRegionalDenial(availability)
            return
        }
        if store.usesBoundedDiscoveryCatalogs {
            await sendHosted(using: store, billing: billing, prompt: prompt)
            return
        }
        guard (billing?.aiAccess ?? .allowed) == .allowed else {
            errorMessage = nil
            return
        }
        let content = (prompt ?? input).trimmingCharacters(in: .whitespacesAndNewlines)
        guard !content.isEmpty else { return }
        guard !isBusy else { return }
        let workspaceId: Int
        do {
            workspaceId = try store.requireSelectedWorkspaceId()
        } catch {
            errorMessage = cleanError(APIError.userFacingMessage(for: error))
            return
        }
        let context = ConversationOperationContext(
            accountGeneration: store.captureAccountOperationGeneration(),
            workspaceId: workspaceId,
            sessionGeneration: activeSessionGeneration,
            conversationGeneration: activeConversationGeneration,
            selectedConversation: selectedConversation,
            boardId: selectedBoardId
        )
        let projectedMessages = messages
        let sendID = UUID()
        activeSendID = sendID
        isBusy = true
        errorMessage = nil
        defer {
            if activeSendID == sendID {
                activeSendID = nil
                isBusy = false
                pendingReservedCredits = 0
            }
        }
        let systemContent: String
        do {
            systemContent = try await workspaceContextContent(store: store, workspaceId: workspaceId, boardId: context.boardId)
        } catch {
            guard !(error is CancellationError), canContinue(context, store: store, billing: billing) else { return }
            if isVisible(context, store: store) { errorMessage = cleanError(APIError.userFacingMessage(for: error)) }
            return
        }
        guard canContinue(context, store: store, billing: billing) else { return }
        let request = request(content: content, systemContent: systemContent, workspaceId: workspaceId,
            boardId: context.boardId, projectedMessages: projectedMessages)
        let conversationContext = AiConversationContextMessage(role: .system, content: systemContent)
        if billing?.hasUnmeteredAI == true {
            clearDraftQuote()
        } else {
            do {
                guard allowsSharing(store) else { return }
                let quote = try await store.api.quoteAiChatUsage(request)
                guard canContinue(context, store: store, billing: billing) else { return }
                if isVisible(context, store: store) {
                    usageQuote = quote
                    quotedInput = content
                    needsCreditTopUp = !quote.allowed
                }
                guard quote.allowed else {
                    if isVisible(context, store: store) {
                        errorMessage = "You're out of AI credits. Add credits to keep using Kora."
                    }
                    await billing?.refreshAccountBilling(forceRefresh: true)
                    return
                }
                pendingReservedCredits = quote.estimatedQuantity
                if isVisible(context, store: store) {
                    clearDraftQuote(keepTopUpState: true)
                }
            } catch {
                guard !(error is CancellationError),
                      canContinue(context, store: store, billing: billing)
                else { return }
                if let denial = AiAvailability.rejection(from: error) {
                    if isVisible(context, store: store) {
                        region.recordDenial(denial)
                        showRegionalDenial(denial)
                    }
                    return
                }
                if let apiError = error as? APIError, apiError.statusCode == 402 {
                    if isVisible(context, store: store) {
                        needsCreditTopUp = apiError.billingAvailabilityIssue == nil
                        errorMessage = APIError.userFacingMessage(for: error)
                    }
                    await billing?.refreshAccountBilling(forceRefresh: true)
                }
                return
            }
        }
        guard allowsSharing(store), canContinue(context, store: store, billing: billing) else { return }
        let userMessage = AiChatMessage(role: .user, content: content)
        var clearedDraft: String?
        if isVisible(context, store: store) {
            messages.append(userMessage)
            if input.trimmingCharacters(in: .whitespacesAndNewlines) == content {
                clearedDraft = input
                input = ""
            }
        }

        do {
            let conversation = try await conversationForSend(
                context,
                using: store,
                billing: billing,
                titleSeed: content
            )
            guard allowsSharing(store), canContinue(context, store: store, billing: billing) else { return }
            let response = try await store.api.sendAiConversationMessage(
                conversation.id,
                request: SendAiConversationMessageRequest(
                    content: content,
                    clientMessageId: "ios-\(UUID().uuidString)",
                    boardId: context.boardId,
                    contextMessages: [conversationContext]
                ),
                workspaceId: workspaceId
            )
            guard canContinue(context, store: store, billing: billing) else { return }
            upsertConversation(response.conversation.summary)
            if isVisible(context, store: store) {
                selectedConversation = response.conversation.summary
                selectedBoardId = response.conversation.boardId
                messages = Self.uiMessages(from: response.conversation.messages)
            }

            let executedActions = await executeAutoActions(
                response.assistantMessage.actions,
                conversationId: response.conversation.id,
                workspaceId: workspaceId,
                boardId: context.boardId,
                context: context,
                billing: billing,
                store: store
            )
            if executedActions,
               canContinue(context, store: store, billing: billing) {
                if let refreshed = try? await store.api.getAiConversation(response.conversation.id, workspaceId: workspaceId) {
                    guard canContinue(context, store: store, billing: billing) else { return }
                    upsertConversation(refreshed.summary)
                    if isVisible(context, store: store) {
                        selectedConversation = refreshed.summary
                        selectedBoardId = refreshed.boardId
                        messages = Self.uiMessages(from: refreshed.messages)
                    }
                }
            }
            if canContinue(context, store: store, billing: billing) {
                await billing?.reconcileAIUsageAfterAuthorizedResponse()
            }
        } catch {
            guard !(error is CancellationError),
                  canContinue(context, store: store, billing: billing)
            else { return }
            if let apiError = error as? APIError, apiError.statusCode == 402 {
                if isVisible(context, store: store) {
                    needsCreditTopUp = apiError.billingAvailabilityIssue == nil
                }
            }
            if isVisible(context, store: store) {
                if let denial = AiAvailability.rejection(from: error) {
                    messages.removeAll { $0.id == userMessage.id }
                    if input.isEmpty, let clearedDraft { input = clearedDraft }
                    region.recordDenial(denial)
                    showRegionalDenial(denial)
                    return
                }
                errorMessage = cleanError(APIError.userFacingMessage(for: error))
            }
            await billing?.refreshAccountBilling(forceRefresh: true)
        }
    }

    func clearConversation() {
        startNewChat()
        pendingReservedCredits = 0
    }

    func clearForAuthoritativeAccessDenial() {
        historyWindow?.close()
        historyWindow = nil
        historyOwner = nil
        activeSessionGeneration &+= 1
        sendPreflightID = nil
        activeConversationHistoryLoadID = nil
        isLoadingConversations = false
        activeSendID = nil
        isBusy = false
        conversations = []
        conversationHistoryMutationGeneration &+= 1
        hasLoadedConversationHistory = false
        input = ""
        startNewChat()
        pendingReservedCredits = 0
    }

    func clearDraftQuote(keepTopUpState: Bool = false) {
        usageQuote = nil
        quotedInput = nil
        if !keepTopUpState {
            needsCreditTopUp = false
        }
    }

    private func request(content: String, systemContent: String, workspaceId: Int, boardId: Int?,
                         projectedMessages: [AiChatMessage]) -> AiChatRequest {
        let system = AiChatMessage(role: .system, content: systemContent)
        let projectedMessages = projectedMessages + [AiChatMessage(role: .user, content: content)]
        return AiChatRequest(
            messages: [system] + projectedMessages.map { AiChatMessage(role: $0.role, content: $0.content) },
            workspaceId: String(workspaceId),
            boardId: boardId.map(String.init),
            allowDestructiveActions: false
        )
    }

    private func workspaceContextContent(store: WorkspaceStore, workspaceId: Int, boardId: Int?) async throws -> String {
        guard store.usesBoundedDiscoveryCatalogs else { return workspaceContextContent(store: store) }
        let owner = (origin: store.configuration.apiBaseURL, user: store.authService.currentUser?.id,
                     session: store.authService.sessionGeneration)
        let account = store.captureAccountOperationGeneration(), operationAPI = store.api
        let context = try await operationAPI.getAiWorkspaceContext(workspaceID: workspaceId, boardID: boardId)
        try Task.checkCancellation()
        guard store.usesBoundedDiscoveryCatalogs, store.configuration.apiBaseURL == owner.origin,
              store.authService.currentUser?.id == owner.user, store.authService.sessionGeneration == owner.session,
              isAccountWorkspaceCurrent(accountGeneration: account, workspaceId: workspaceId, store: store) else {
            throw CancellationError()
        }
        try context.validate(workspaceID: workspaceId, boardID: boardId)
        return Self.workspaceContextContent(context, boardId: boardId)
    }

    static func workspaceContextContent(_ context: AiWorkspaceContext, boardId: Int?) -> String {
        let boards = Dictionary(uniqueKeysWithValues: context.boards.map { ($0.id, $0.name) })
        let boardLines = context.boards.map { board in
            "- Board \(board.id): \(board.name); columns: \(board.columns.map(\.columnName).joined(separator: ", "))"
        }
        let taskLines = context.tasks.map { task in
            "- Task \(task.id): \(task.title.isEmpty ? "Untitled task" : task.title); board=\(boards[task.boardId] ?? String(task.boardId)); column=\(task.category); priority=\(Priority.normalized(task.colorKey).rawValue); due=\(task.dueAt?.formatted(date: .numeric, time: .shortened) ?? "none"); tags=\(task.tags ?? "")"
        }
        // Server selection already bounds three entries per task and thirty
        // overall; stable task-order ties preserve iOS's original context.
        let activity = context.tasks.flatMap { task in task.activityEntries.map { (task.id, $0) } }
            .sorted { $0.1.createdAt > $1.1.createdAt }
            .map { taskID, entry in
                "- Task \(taskID) activity \(entry.id) by \(entry.authorDisplayName): \(String(entry.body.trimmingCharacters(in: .whitespacesAndNewlines).prefix(200)))"
            }
        return [
            "Current Kanban Tasker workspace snapshot for answering the user.",
            "Workspace: \(context.workspaceName) (id \(context.workspaceId)).",
            "Today is \(Date().formatted(date: .numeric, time: .omitted)). Use this snapshot for due dates, priority, columns, board summaries, and recent activity.",
            boardId.map { "Context is limited to board id \($0)." } ?? "Context includes all active boards.",
            "Showing \(context.tasks.count) of \(context.activeTaskCount) active tasks in due-date order.",
            "Boards:", boardLines.isEmpty ? "- No boards loaded." : boardLines.joined(separator: "\n"),
            "Active tasks:", taskLines.isEmpty ? "- No active tasks loaded." : taskLines.joined(separator: "\n"),
            "Recent task activity:", activity.isEmpty ? "- No recent task activity loaded." : activity.joined(separator: "\n"),
            "If the user requests a change, use Kanban actions when the target is clear; ask a short follow-up when it is not."
        ].joined(separator: "\n")
    }

    private func workspaceContextContent(store: WorkspaceStore) -> String {
        let scopedBoards = selectedBoardId.map { id in store.boards.filter { $0.id == id } } ?? store.boards
        let boardIds = Set(scopedBoards.map(\.id))
        let activeTasks = store.tasks
            .filter { $0.isActive && boardIds.contains($0.boardId) }
            .sorted { left, right in
                (left.dueAt ?? .distantFuture) < (right.dueAt ?? .distantFuture)
            }
            .prefix(200)

        let activityLines = recentActivityLines(from: Array(activeTasks))
        let boardLines = scopedBoards.map { board in
            let columns = store.columnsByBoard[board.id]?.map(\.columnName).joined(separator: ", ") ?? "No columns loaded"
            return "- Board \(board.id): \(board.name); columns: \(columns)"
        }
        let taskLines = activeTasks.map { task in
            let board = store.boards.first { $0.id == task.boardId }?.name ?? "\(task.boardId)"
            return "- Task \(task.id): \(task.title.isEmpty ? "Untitled task" : task.title); board=\(board); column=\(task.category); priority=\(task.effectivePriority.rawValue); due=\(task.dueAt?.formatted(date: .numeric, time: .shortened) ?? "none"); tags=\(task.tags ?? "")"
        }

        return [
            "Current Kanban Tasker workspace snapshot for answering the user.",
            "Workspace: \(store.selectedWorkspaceName) (id \(store.selectedWorkspaceId)).",
            "Today is \(Date().formatted(date: .numeric, time: .omitted)). Use this snapshot for due dates, priority, columns, board summaries, and recent activity.",
            selectedBoardId.map { "Context is limited to board id \($0)." } ?? "Context includes all loaded boards.",
            "Boards:",
            boardLines.isEmpty ? "- No boards loaded." : boardLines.joined(separator: "\n"),
            "Active tasks:",
            taskLines.isEmpty ? "- No active tasks loaded." : taskLines.joined(separator: "\n"),
            "Recent task activity:",
            activityLines.isEmpty ? "- No recent task activity loaded." : activityLines.joined(separator: "\n"),
            "If the user requests a change, use Kanban actions when the target is clear; ask a short follow-up when it is not."
        ].joined(separator: "\n")
    }

    private func cleanError(_ error: String) -> String {
        if error.range(of: "openai|api key|appsettings|byok", options: .regularExpression) != nil {
            return "Kora is not enabled for this workspace. Configure the backend AI provider to use it."
        }
        return error
    }

    private func conversationForSend(
        _ context: ConversationOperationContext,
        using store: WorkspaceStore,
        billing: BillingStore?,
        titleSeed: String
    ) async throws -> AiConversationSummary {
        if let selectedConversation = context.selectedConversation {
            return selectedConversation
        }
        let detail = try await store.api.createAiConversation(
            CreateAiConversationRequest(boardId: context.boardId, title: Self.title(from: titleSeed)),
            workspaceId: context.workspaceId
        )
        guard canContinue(context, store: store, billing: billing) else {
            throw CancellationError()
        }
        upsertConversation(detail.summary)
        if isVisible(context, store: store) {
            selectedConversation = detail.summary
            selectedBoardId = detail.boardId
        }
        return detail.summary
    }

    private func executeAutoActions(
        _ actions: [AiConversationAction],
        conversationId: Int64,
        workspaceId: Int,
        boardId: Int?,
        context: ConversationOperationContext,
        billing: BillingStore?,
        store: WorkspaceStore
    ) async -> Bool {
        let pending = actions.filter { $0.isAutoApplied && $0.status.lowercased() == "pending" }
        guard !pending.isEmpty else { return false }
        var didExecute = false
        for action in pending {
            guard canContinue(context, store: store, billing: billing) else { return didExecute }
            do {
                let result = try await store.api.executeAiConversationAction(conversationId, actionId: action.id, workspaceId: workspaceId)
                guard canContinue(context, store: store, billing: billing) else { return didExecute }
                if store.usesBoundedDiscoveryCatalogs, isVisible(context, store: store) {
                    applyActionReceipt(result.action)
                }
                didExecute = true
            } catch {
                guard !(error is CancellationError),
                      canContinue(context, store: store, billing: billing)
                else { return didExecute }
                if isVisible(context, store: store) {
                    errorMessage = cleanError(APIError.userFacingMessage(for: error))
                }
            }
        }
        if didExecute, canContinue(context, store: store, billing: billing) {
            try? await store.loadWorkspace(forceBoardId: boardId)
        }
        return didExecute
    }

    private func applyActionReceipt(_ action: AiConversationAction) {
        for index in messages.indices {
            if let actionIndex = messages[index].actions.firstIndex(where: { $0.id == action.id }) {
                messages[index].actions[actionIndex] = action
            }
        }
        for index in recentExchangeMessages.indices {
            if let actionIndex = recentExchangeMessages[index].actions.firstIndex(where: { $0.id == action.id }) {
                recentExchangeMessages[index].actions[actionIndex] = action
            }
        }
        transcriptWindow?.invalidateRead()
    }

    private func isAccountWorkspaceCurrent(
        _ context: ConversationOperationContext,
        store: WorkspaceStore
    ) -> Bool {
        isAccountWorkspaceCurrent(
            accountGeneration: context.accountGeneration,
            workspaceId: context.workspaceId,
            store: store
        )
    }

    private func isAccountWorkspaceCurrent(
        accountGeneration: UInt,
        workspaceId: Int,
        store: WorkspaceStore
    ) -> Bool {
        store.captureAccountOperationGeneration() == accountGeneration
            && store.selectedWorkspaceId == workspaceId
    }

    private func isVisible(_ context: ConversationOperationContext, store: WorkspaceStore) -> Bool {
        isAccountWorkspaceCurrent(context, store: store)
            && activeSessionGeneration == context.sessionGeneration
            && activeConversationGeneration == context.conversationGeneration
    }

    private func canContinue(
        _ context: ConversationOperationContext,
        store: WorkspaceStore,
        billing: BillingStore?
    ) -> Bool {
        isAccountWorkspaceCurrent(context, store: store)
            && activeSessionGeneration == context.sessionGeneration
            && billing?.aiAccess != .requiresPersonal
    }

    private func upsertConversation(_ summary: AiConversationSummary) {
        if let historyWindow {
            historyWindow.invalidateAfterMutation()
            conversationHistoryMutationGeneration &+= 1
            return
        }
        conversations.removeAll { $0.id == summary.id }
        conversations.insert(summary, at: 0)
        conversations.sort { $0.lastMessageAt > $1.lastMessageAt }
        conversationHistoryMutationGeneration &+= 1
    }

    private func makeHistoryOwner(_ store: WorkspaceStore) -> HistoryOwner {
        HistoryOwner(origin: store.configuration.apiBaseURL, api: ObjectIdentifier(store.api as AnyObject),
            auth: ObjectIdentifier(store.authService as AnyObject), userID: store.authService.currentUser?.id,
            authGeneration: store.authService.sessionGeneration,
            accountGeneration: store.captureAccountOperationGeneration(), sessionGeneration: activeSessionGeneration,
            workspaceID: store.selectedWorkspaceId)
    }

    var conversationSelectionGeneration: UInt { activeConversationGeneration }

    func historyCallbackOwner(using store: WorkspaceStore) -> HistoryOwner { makeHistoryOwner(store) }

    func isHistoryCallbackCurrent(_ owner: HistoryOwner, window: AiHistoryWindow<AiConversationSummary>?,
                                  using store: WorkspaceStore) -> Bool {
        guard store.usesBoundedDiscoveryCatalogs else { return true }
        return store.isAuthenticated && !Task.isCancelled && makeHistoryOwner(store) == owner && historyWindow === window
    }

    private func ownsHistory(_ owner: HistoryOwner, store: WorkspaceStore) -> Bool {
        store.usesBoundedDiscoveryCatalogs && store.isAuthenticated && !Task.isCancelled
            && makeHistoryOwner(store) == owner && historyOwner == owner
    }

    func isHistoryWindowCurrent(_ window: AiHistoryWindow<AiConversationSummary>?, using store: WorkspaceStore) -> Bool {
        guard store.usesBoundedDiscoveryCatalogs else { return true }
        guard let window, historyWindow === window, let owner = historyOwner else { return false }
        return ownsHistory(owner, store: store)
    }

    private func configureHistory(using store: WorkspaceStore) -> HistoryOwner {
        let owner = makeHistoryOwner(store)
        if historyOwner != owner {
            historyWindow?.close()
            transcriptWindow?.close()
            historyWindow = nil
            transcriptWindow = nil
            conversations = []
            messages = []
            recentExchangeMessages = []
            outgoingMessage = nil
            selectedConversation = nil
            transcriptServerIDs = [:]
            hasLoadedConversationHistory = false
            activeConversationHistoryLoadID = nil
            activeConversationLoadID = nil
            historyOwner = owner
        }
        return owner
    }

    private func retireHistoryAuthority(_ window: AiHistoryWindow<AiConversationSummary>) -> Bool {
        guard window.authorityDenied else { return false }
        retireHostedAuthority(message: window.errorMessage)
        return true
    }

    private func retireHostedAuthority(message: String?) {
        historyWindow?.close()
        transcriptWindow?.close()
        historyWindow = nil
        transcriptWindow = nil
        historyOwner = nil
        conversations = []
        messages = []
        recentExchangeMessages = []
        selectedConversation = nil
        transcriptServerIDs = [:]
        activeConversationGeneration &+= 1
        hasLoadedConversationHistory = false
        isLoadingConversations = false
        isLoadingConversation = false
        conversationErrorMessage = message
    }

    private func loadHostedHistory(using store: WorkspaceStore, billing: BillingStore?, force: Bool) async {
        guard billing?.canUseAI ?? true, store.isAuthenticated, store.selectedWorkspaceId > 0 else { return }
        let owner = configureHistory(using: store)
        if !force, hasLoadedConversationHistory { return }
        let api = store.api
        if historyWindow == nil {
            historyWindow = AiHistoryWindow(readPage: { [weak self, weak store] request in
                guard let self, let store, self.ownsHistory(owner, store: store) else { throw CancellationError() }
                let result = try await api.getAiConversationPage(workspaceID: owner.workspaceID, page: request)
                guard self.ownsHistory(owner, store: store) else { throw CancellationError() }
                return result
            }, confirmAuthority: { [weak self, weak store] in
                guard let self, let store, self.ownsHistory(owner, store: store) else { throw CancellationError() }
                _ = try await api.getAiConversationPage(workspaceID: owner.workspaceID, page: AiHistoryPageRequest())
                guard self.ownsHistory(owner, store: store) else { throw CancellationError() }
            })
        }
        guard let window = historyWindow else { return }
        isLoadingConversations = true
        let accepted = await window.refresh()
        guard ownsHistory(owner, store: store), historyWindow === window else { return }
        guard !retireHistoryAuthority(window) else { return }
        isLoadingConversations = window.isLoading
        conversations = window.items
        conversationErrorMessage = window.errorMessage
        if accepted { hasLoadedConversationHistory = true }
    }

    private func loadHostedConversation(_ summary: AiConversationSummary, using store: WorkspaceStore,
                                        billing: BillingStore?) async {
        guard (billing?.aiAccess ?? .allowed) == .allowed, summary.workspaceId == store.selectedWorkspaceId else { return }
        let owner = configureHistory(using: store), api = store.api
        activeConversationGeneration &+= 1
        let intent = activeConversationGeneration
        isLoadingConversation = true
        conversationErrorMessage = nil
        defer { if activeConversationGeneration == intent { isLoadingConversation = false } }
        do {
            let selected = try await api.getAiConversationSummary(workspaceID: owner.workspaceID, conversationID: summary.id)
            guard ownsHistory(owner, store: store), activeConversationGeneration == intent else { return }
            transcriptWindow?.close()
            recentExchangeMessages = []
            outgoingMessage = nil
            selectedConversation = selected
            selectedBoardId = selected.boardId
            // Choosing an exact authoritative chat resolves only non-billable create uncertainty.
            if uncertainCreateOwner?.origin == owner.origin, uncertainCreateOwner?.userID == owner.userID,
               uncertainCreateOwner?.workspaceID == owner.workspaceID { uncertainCreateOwner = nil }
            messages = []
            transcriptServerIDs = [:]
            let window = AiHistoryWindow<AiConversationMessage>(readPage: { [weak self, weak store] request in
                guard let self, let store, self.ownsHistory(owner, store: store),
                      self.activeConversationGeneration == intent else { throw CancellationError() }
                let page = try await api.getAiMessagePage(workspaceID: owner.workspaceID, conversationID: selected.id, page: request)
                guard self.ownsHistory(owner, store: store), self.activeConversationGeneration == intent else { throw CancellationError() }
                return page
            }, confirmAuthority: { [weak self, weak store] in
                guard let self, let store, self.ownsHistory(owner, store: store),
                      self.activeConversationGeneration == intent else { throw CancellationError() }
                _ = try await api.getAiConversationSummary(workspaceID: owner.workspaceID, conversationID: selected.id)
                guard self.ownsHistory(owner, store: store), self.activeConversationGeneration == intent else { throw CancellationError() }
            })
            transcriptWindow = window
            _ = await window.refresh()
            guard ownsHistory(owner, store: store), transcriptWindow === window else { return }
            if window.authorityDenied {
                retireHostedAuthority(message: window.errorMessage)
                return
            }
            publishTranscript(window)
            clearDraftQuote()
        } catch {
            guard ownsHistory(owner, store: store), activeConversationGeneration == intent else { return }
            if let status = (error as? APIError)?.statusCode, [401, 402, 403].contains(status) {
                retireHostedAuthority(message: APIError.userFacingMessage(for: error))
                return
            }
            conversationErrorMessage = cleanError(APIError.userFacingMessage(for: error))
        }
    }

    func pageHistory(older: Bool, window: AiHistoryWindow<AiConversationSummary>, using store: WorkspaceStore) async {
        guard let owner = historyOwner, ownsHistory(owner, store: store), historyWindow === window else { return }
        if older { await window.next() } else { await window.previous() }
        guard ownsHistory(owner, store: store), historyWindow === window else { return }
        guard !retireHistoryAuthority(window) else { return }
        conversations = window.items
        conversationErrorMessage = window.errorMessage
        historyPagingRequestID = UUID()
    }

    func pageTranscript(older: Bool, window: AiHistoryWindow<AiConversationMessage>, using store: WorkspaceStore) async {
        guard let owner = historyOwner, ownsHistory(owner, store: store), transcriptWindow === window else { return }
        if older { await window.next() } else { await window.previous() }
        guard ownsHistory(owner, store: store), transcriptWindow === window else { return }
        if window.authorityDenied {
            retireHostedAuthority(message: window.errorMessage)
            return
        }
        publishTranscript(window)
    }

    func refreshTranscript(window: AiHistoryWindow<AiConversationMessage>, using store: WorkspaceStore) async {
        guard let owner = historyOwner, ownsHistory(owner, store: store), transcriptWindow === window else { return }
        _ = await window.refresh()
        guard ownsHistory(owner, store: store), transcriptWindow === window else { return }
        if window.authorityDenied {
            retireHostedAuthority(message: window.errorMessage)
            return
        }
        publishTranscript(window)
    }

    func observeTranscript(_ id: UUID, visible: Bool, window: AiHistoryWindow<AiConversationMessage>) {
        guard transcriptWindow === window, let realID = transcriptServerIDs[id] else { return }
        if visible { window.visibleIDs.insert(realID) } else { window.visibleIDs.remove(realID) }
        window.visibleID = window.items.reversed().first(where: { window.visibleIDs.contains($0.id) })?.id
    }

    var displayedMessages: [AiChatMessage] {
        var result = messages
        let retained = Set(result.map(\.id))
        result.append(contentsOf: recentExchangeMessages.filter { !retained.contains($0.id) })
        if let outgoingMessage { result.append(outgoingMessage) }
        return result
    }

    func transcriptPresentationID(for id: Int64) -> UUID? {
        transcriptServerIDs.first(where: { $0.value == id })?.key
    }

    private func publishTranscript(_ window: AiHistoryWindow<AiConversationMessage>) {
        // Reverse the canonical descending page; never sort a partial transcript by another policy.
        var rendered = window.items.reversed().filter { $0.role == .user || $0.role == .assistant }.map { message in
            AiChatMessage(id: Self.stableMessageID(for: message), role: message.role,
                content: Self.displayContent(for: message), createdAt: message.createdAt,
                actions: message.actions, chargedCredits: message.chargedCredits)
        }
        let represented = Set(rendered.map(\.id))
        rendered.append(contentsOf: recentExchangeMessages.filter { !represented.contains($0.id) })
        messages = rendered
        transcriptServerIDs = Dictionary(uniqueKeysWithValues: window.items.map { (Self.stableMessageID(for: $0), $0.id) })
        conversationErrorMessage = window.errorMessage
        transcriptPagingRequestID = UUID()
    }

    private func hostedQuoteMessages(using store: WorkspaceStore, fallback: [AiChatMessage]) async throws -> [AiChatMessage] {
        guard store.usesBoundedDiscoveryCatalogs else { return fallback }
        guard let selected = selectedConversation else { return [] }
        let owner = makeHistoryOwner(store), intent = activeConversationGeneration, api = store.api
        let context = try await api.getAiQuoteContext(workspaceID: owner.workspaceID, conversationID: selected.id)
        guard makeHistoryOwner(store) == owner, activeConversationGeneration == intent,
              selectedConversation?.id == selected.id, !Task.isCancelled else { throw CancellationError() }
        return context.messages.map { AiChatMessage(role: $0.role, content: $0.content) }
    }

    private func sendHosted(using store: WorkspaceStore, billing: BillingStore?, prompt: String?) async {
        guard (billing?.aiAccess ?? .allowed) == .allowed, !isBusy else { return }
        guard pendingExchange == nil, uncertainCreateOwner == nil else {
            errorMessage = pendingExchange != nil ? "Check the saved request status before sending another message."
                : "Choose the saved chat from history before sending. Chat creation could not be confirmed."
            return
        }
        let content = (prompt ?? input).trimmingCharacters(in: .whitespacesAndNewlines)
        guard !content.isEmpty, store.isAuthenticated, store.selectedWorkspaceId > 0 else { return }
        let owner = configureHistory(using: store), api = store.api
        let intent = activeConversationGeneration, boardID = selectedBoardId
        let unmetered = billing?.hasUnmeteredAI == true
        let selected = selectedConversation, sendID = UUID()
        activeSendID = sendID
        isBusy = true
        errorMessage = nil
        defer {
            if activeSendID == sendID {
                activeSendID = nil
                isBusy = false
                pendingReservedCredits = 0
            }
        }
        let admission: @MainActor @Sendable () throws -> Void = { [weak self, weak store] in
            guard let self, let store, self.allowsSharing(store), self.ownsHistory(owner, store: store),
                  self.activeConversationGeneration == intent, self.selectedBoardId == boardID,
                  prompt != nil || self.input.trimmingCharacters(in: .whitespacesAndNewlines) == content,
                  (billing?.aiAccess ?? .allowed) == .allowed,
                  (billing?.hasUnmeteredAI == true) == unmetered else { throw CancellationError() }
        }
        do {
            let system = try await workspaceContextContent(store: store, workspaceId: owner.workspaceID, boardId: boardID)
            if unmetered {
                try admission()
                clearDraftQuote()
            } else {
                let quoteHistory = try await hostedQuoteMessages(using: store, fallback: [])
                try admission()
                let quote = try await api.quoteAiChatUsage(request(content: content, systemContent: system,
                    workspaceId: owner.workspaceID, boardId: boardID, projectedMessages: quoteHistory))
                try admission()
                usageQuote = quote
                quotedInput = content
                needsCreditTopUp = !quote.allowed
                guard quote.allowed else { return }
                pendingReservedCredits = quote.estimatedQuantity
            }
            let conversation: AiConversationSummary
            if let selected {
                conversation = selected
            } else {
                uncertainCreateOwner = owner
                let createProbe = WriteDispatchProbe()
                let created: AiConversationDetail
                do {
                    created = try await api.createAiHistoryConversation(workspaceID: owner.workspaceID,
                        request: CreateAiConversationRequest(boardId: boardID, title: Self.title(from: content)), admission: {
                            try admission()
                            createProbe.mayHaveDispatched = true
                        })
                } catch {
                    if uncertainCreateOwner == owner,
                       !createProbe.mayHaveDispatched || AiAvailability.rejection(from: error) != nil {
                        uncertainCreateOwner = nil
                    }
                    throw error
                }
                if uncertainCreateOwner == owner { uncertainCreateOwner = nil }
                try admission()
                conversation = created.summary
                selectedConversation = conversation
            }
            let submitted = SendAiConversationMessageRequest(content: content, clientMessageId: "ios-\(UUID().uuidString)",
                boardId: boardID, contextMessages: [AiConversationContextMessage(role: .system, content: system)])
            let slot = PendingExchange(owner: owner, api: api, conversationID: conversation.id,
                request: submitted, conversationGeneration: intent)
            try admission()
            pendingExchange = slot
            let sendProbe = WriteDispatchProbe()
            let result: AiConversationExchangeResult
            do {
                result = try await api.sendAiExchange(workspaceID: owner.workspaceID, conversationID: conversation.id,
                    request: submitted, admission: {
                        try admission()
                        sendProbe.mayHaveDispatched = true
                    })
            } catch {
                if (!sendProbe.mayHaveDispatched || AiAvailability.rejection(from: error) != nil),
                   pendingExchange?.request.clientMessageId == submitted.clientMessageId {
                    pendingExchange = nil
                }
                throw error
            }
            acceptExchangeReceipt(result, slot: slot, using: store)
            guard ownsHistory(owner, store: store), activeConversationGeneration == intent else { return }
            if input.trimmingCharacters(in: .whitespacesAndNewlines) == content { input = "" }
            let context = ConversationOperationContext(accountGeneration: owner.accountGeneration, workspaceId: owner.workspaceID,
                sessionGeneration: activeSessionGeneration, conversationGeneration: intent, selectedConversation: conversation, boardId: boardID)
            _ = await executeAutoActions(result.assistantMessage.actions, conversationId: conversation.id,
                workspaceId: owner.workspaceID, boardId: boardID, context: context, billing: billing, store: store)
            guard ownsHistory(owner, store: store), activeConversationGeneration == intent else { return }
            await loadHostedHistory(using: store, billing: billing, force: true)
            await billing?.reconcileAIUsageAfterAuthorizedResponse()
        } catch {
            if pendingExchange?.owner == owner {
                pendingExchangeMessage = "This request may have completed. Check its saved status; it will not be sent again."
            }
            guard ownsHistory(owner, store: store), activeConversationGeneration == intent else { return }
            if let denial = AiAvailability.rejection(from: error) {
                region.recordDenial(denial)
            }
            if !(error is CancellationError) { errorMessage = cleanError(APIError.userFacingMessage(for: error)) }
        }
    }

    private func acceptExchangeReceipt(_ result: AiConversationExchangeResult, slot: PendingExchange, using store: WorkspaceStore) {
        guard pendingExchange?.request.clientMessageId == slot.request.clientMessageId else { return }
        pendingExchange = nil
        pendingExchangeMessage = nil
        exchangeStatusRetryAt = nil
        guard ownsHistory(slot.owner, store: store), activeConversationGeneration == slot.conversationGeneration else { return }
        outgoingMessage = nil
        selectedConversation = result.conversation
        selectedBoardId = result.conversation.boardId
        recentExchangeMessages = Self.uiMessages(from: [result.userMessage, result.assistantMessage])
        let receiptIDs = Set(recentExchangeMessages.map(\.id))
        messages.removeAll { receiptIDs.contains($0.id) }
        messages.append(contentsOf: recentExchangeMessages)
        if input.trimmingCharacters(in: .whitespacesAndNewlines) == slot.request.content { input = "" }
        transcriptWindow?.invalidateAfterMutation()
        historyWindow?.invalidateAfterMutation()
    }

    func checkPendingExchange(using store: WorkspaceStore) async {
        guard let slot = pendingExchange, !isCheckingExchange,
              exchangeStatusRetryAt.map({ $0 <= Date() }) ?? true,
              store.configuration.apiBaseURL == slot.owner.origin,
              store.authService.currentUser?.id == slot.owner.userID,
              store.selectedWorkspaceId == slot.owner.workspaceID, store.isAuthenticated else { return }
        isCheckingExchange = true
        defer { isCheckingExchange = false }
        let owner = makeHistoryOwner(store)
        do {
            let api = store.api
            let status = try await api.getAiExchangeStatus(workspaceID: slot.owner.workspaceID,
                conversationID: slot.conversationID, clientMessageID: slot.request.clientMessageId)
            guard makeHistoryOwner(store) == owner, pendingExchange?.request.clientMessageId == slot.request.clientMessageId,
                  !Task.isCancelled else { return }
            if status.state == "completed", let receipt = status.result {
                acceptExchangeReceipt(receipt, slot: slot, using: store)
            } else {
                if let seconds = status.retryAfterSeconds, seconds > 0 {
                    exchangeStatusRetryAt = Date().addingTimeInterval(TimeInterval(seconds))
                }
                pendingExchangeMessage = "The saved request is not confirmed complete. No new request has been sent."
            }
        } catch {
            guard makeHistoryOwner(store) == owner,
                  pendingExchange?.request.clientMessageId == slot.request.clientMessageId,
                  !Task.isCancelled else { return }
            if (error as? APIError)?.statusCode == 429 {
                exchangeStatusRetryAt = Date().addingTimeInterval(60)
            }
            pendingExchangeMessage = "Request status could not be confirmed. No new request has been sent."
        }
    }

    private func recentActivityLines(from tasks: [KanbanTask]) -> [String] {
        tasks.flatMap { task in
            (task.activityEntries ?? [])
                .sorted { $0.createdAt > $1.createdAt }
                .prefix(3)
                .map { entry -> (Date, String) in
                    let body = String(entry.body.trimmingCharacters(in: .whitespacesAndNewlines).prefix(200))
                    return (entry.createdAt, "- Task \(task.id) activity \(entry.id) by \(entry.authorDisplayName): \(body)")
                }
        }
        .sorted { $0.0 > $1.0 }
        .prefix(30)
        .map(\.1)
    }

    private static func uiMessages(from messages: [AiConversationMessage]) -> [AiChatMessage] {
        messages
            .filter { $0.role == .user || $0.role == .assistant }
            .sorted {
                if $0.createdAt == $1.createdAt { return $0.id < $1.id }
                return $0.createdAt < $1.createdAt
            }
            .map { message in
                AiChatMessage(
                    id: stableMessageID(for: message),
                    role: message.role,
                    content: displayContent(for: message),
                    createdAt: message.createdAt,
                    actions: message.actions,
                    chargedCredits: message.chargedCredits
                )
            }
    }

    private static func stableMessageID(for message: AiConversationMessage) -> UUID {
        let conversationBits = UInt64(bitPattern: message.conversationId)
        let messageBits = UInt64(bitPattern: message.id)
        let folded = (conversationBits ^ messageBits)
            &* 0x9E37_79B9_7F4A_7C15
        let suffix = String(format: "%012llx", folded & 0x0000_FFFF_FFFF_FFFF)
        return UUID(uuidString: "00000000-0000-0000-0000-\(suffix)") ?? UUID()
    }

    private static func displayContent(for message: AiConversationMessage) -> String {
        guard message.role == .assistant else { return message.content }
        let stripped = strippingActionPayloads(message.content)
        if !stripped.isEmpty {
            return stripped
        }
        if !message.actions.isEmpty {
            return ""
        }
        return message.content.isEmpty ? "Kora returned an empty response. Please try again." : message.content
    }

    private static func strippingActionPayloads(_ content: String) -> String {
        let lines = content.components(separatedBy: .newlines)
        let filtered = lines.filter { line in
            let trimmed = line.trimmingCharacters(in: .whitespacesAndNewlines)
            return !(trimmed.hasPrefix("{") && trimmed.contains("\"action\""))
                && !(trimmed.hasPrefix("```json") || trimmed == "```")
        }
        return filtered.joined(separator: "\n").trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private static func title(from prompt: String) -> String {
        let collapsed = prompt
            .split(whereSeparator: \.isWhitespace)
            .joined(separator: " ")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard !collapsed.isEmpty else { return "New chat" }
        let title = String(collapsed.prefix(48))
        return collapsed.count > title.count ? "\(title)..." : title
    }
}
