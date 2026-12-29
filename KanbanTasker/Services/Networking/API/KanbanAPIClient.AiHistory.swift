import Foundation

protocol AiHistoryAPIProviding: Sendable {
    func getAiConversationPage(workspaceID: Int, page: AiHistoryPageRequest) async throws -> CollectionPageResponse<AiConversationSummary>
    func getAiConversationSummary(workspaceID: Int, conversationID: Int64) async throws -> AiConversationSummary
    func getAiMessagePage(workspaceID: Int, conversationID: Int64, page: AiHistoryPageRequest) async throws -> CollectionPageResponse<AiConversationMessage>
    func getAiQuoteContext(workspaceID: Int, conversationID: Int64) async throws -> AiConversationQuoteContext
    func createAiHistoryConversation(workspaceID: Int, request: CreateAiConversationRequest, admission: @escaping @MainActor @Sendable () throws -> Void) async throws -> AiConversationDetail
    func sendAiExchange(workspaceID: Int, conversationID: Int64, request: SendAiConversationMessageRequest, admission: @escaping @MainActor @Sendable () throws -> Void) async throws -> AiConversationExchangeResult
    func getAiExchangeStatus(workspaceID: Int, conversationID: Int64, clientMessageID: String) async throws -> AiConversationExchangeStatus
}

extension AiHistoryAPIProviding {
    func getAiConversationPage(workspaceID: Int, page: AiHistoryPageRequest) async throws -> CollectionPageResponse<AiConversationSummary> { throw unavailableAiHistory() }
    func getAiConversationSummary(workspaceID: Int, conversationID: Int64) async throws -> AiConversationSummary { throw unavailableAiHistory() }
    func getAiMessagePage(workspaceID: Int, conversationID: Int64, page: AiHistoryPageRequest) async throws -> CollectionPageResponse<AiConversationMessage> { throw unavailableAiHistory() }
    func getAiQuoteContext(workspaceID: Int, conversationID: Int64) async throws -> AiConversationQuoteContext { throw unavailableAiHistory() }
    func createAiHistoryConversation(workspaceID: Int, request: CreateAiConversationRequest, admission: @escaping @MainActor @Sendable () throws -> Void) async throws -> AiConversationDetail { throw unavailableAiHistory() }
    func sendAiExchange(workspaceID: Int, conversationID: Int64, request: SendAiConversationMessageRequest, admission: @escaping @MainActor @Sendable () throws -> Void) async throws -> AiConversationExchangeResult { throw unavailableAiHistory() }
    func getAiExchangeStatus(workspaceID: Int, conversationID: Int64, clientMessageID: String) async throws -> AiConversationExchangeStatus { throw unavailableAiHistory() }

    private func unavailableAiHistory() -> APIError {
        .requestFailed(501, "Bounded Kora history is unavailable. Refresh after updating Kanban.")
    }
}

extension KanbanAPIClient {
    func getAiConversationPage(workspaceID: Int, page: AiHistoryPageRequest) async throws -> CollectionPageResponse<AiConversationSummary> {
        let query = try aiHistoryQuery(page, anchor: "anchorConversationId", before: "beforeConversationId")
        let result: CollectionPageResponse<AiConversationSummary> = try await readOwnedResponse(
            aiHistoryPath(workspaceID), query: query,
            requiredCapabilities: ["ai-conversations", "ai-conversation-anchors", "ai-conversation-before-anchors"])
        try validateAiPage(result, request: page)
        guard result.items.allSatisfy({ $0.workspaceId == workspaceID }),
              zip(result.items, result.items.dropFirst()).allSatisfy({ left, right in
                  left.lastMessageAt > right.lastMessageAt || left.lastMessageAt == right.lastMessageAt && left.id > right.id
              }) else { throw invalidAiHistory() }
        return result
    }

    func getAiConversationSummary(workspaceID: Int, conversationID: Int64) async throws -> AiConversationSummary {
        let result: AiConversationSummary = try await readOwnedResponse(
            aiHistoryPath(workspaceID, conversationID: conversationID) + "/summary", query: [], requiredCapabilities: ["ai-messages"])
        guard result.id == conversationID, result.workspaceId == workspaceID else { throw invalidAiHistory() }
        return result
    }

    func getAiMessagePage(workspaceID: Int, conversationID: Int64, page: AiHistoryPageRequest) async throws -> CollectionPageResponse<AiConversationMessage> {
        let query = try aiHistoryQuery(page, anchor: "anchorMessageId", before: "beforeMessageId")
        let result: CollectionPageResponse<AiConversationMessage> = try await readOwnedResponse(
            aiHistoryPath(workspaceID, conversationID: conversationID) + "/messages", query: query,
            requiredCapabilities: ["ai-messages", "ai-message-anchors", "ai-message-before-anchors"])
        try validateAiPage(result, request: page)
        guard result.items.allSatisfy({ message in
                  message.conversationId == conversationID
                      && message.actions.allSatisfy { $0.id > 0 && $0.conversationMessageId == message.id }
              }),
              zip(result.items, result.items.dropFirst()).allSatisfy({ left, right in
                  left.createdAt > right.createdAt || left.createdAt == right.createdAt && left.id > right.id
              }) else { throw invalidAiHistory() }
        return result
    }

    func getAiQuoteContext(workspaceID: Int, conversationID: Int64) async throws -> AiConversationQuoteContext {
        let result: AiConversationQuoteContext = try await readOwnedResponse(
            aiHistoryPath(workspaceID, conversationID: conversationID) + "/context", query: [], requiredCapabilities: ["ai-messages"])
        guard result.conversation.id == conversationID, result.conversation.workspaceId == workspaceID,
              result.historyPolicy == "first-80-created-at-id-v1", result.messages.count <= 80 else { throw invalidAiHistory() }
        return result
    }

    func createAiHistoryConversation(workspaceID: Int, request: CreateAiConversationRequest, admission: @escaping @MainActor @Sendable () throws -> Void) async throws -> AiConversationDetail {
        let result: AiConversationDetail = try await readOwnedResponse(aiHistoryPath(workspaceID), query: [],
            requiredCapabilities: ["ai-conversations", "ai-exchanges"], method: "POST", body: request,
            admission: admission, preservesCommittedReceipt: true)
        guard result.id > 0, result.workspaceId == workspaceID, result.messages.isEmpty else { throw invalidAiHistory() }
        return result
    }

    func sendAiExchange(workspaceID: Int, conversationID: Int64, request: SendAiConversationMessageRequest, admission: @escaping @MainActor @Sendable () throws -> Void) async throws -> AiConversationExchangeResult {
        guard !request.clientMessageId.isEmpty, request.clientMessageId.utf16.count <= 120 else { throw invalidAiHistory() }
        let result: AiConversationExchangeResult = try await readOwnedResponse(
            aiHistoryPath(workspaceID, conversationID: conversationID) + "/messages/send", query: [],
            requiredCapabilities: ["ai-exchanges"], method: "POST", body: request,
            admission: admission, preservesCommittedReceipt: true)
        try validateAiExchange(result, workspaceID: workspaceID, conversationID: conversationID, clientMessageID: request.clientMessageId)
        return result
    }

    func getAiExchangeStatus(workspaceID: Int, conversationID: Int64, clientMessageID: String) async throws -> AiConversationExchangeStatus {
        let result: AiConversationExchangeStatus = try await readOwnedResponse(
            aiHistoryPath(workspaceID, conversationID: conversationID) + "/messages/status",
            query: [URLQueryItem(name: "clientMessageId", value: clientMessageID)], requiredCapabilities: ["ai-exchanges"])
        if let receipt = result.result {
            guard result.state == "completed" else { throw invalidAiHistory() }
            try validateAiExchange(receipt, workspaceID: workspaceID, conversationID: conversationID, clientMessageID: clientMessageID)
        }
        return result
    }

    private func aiHistoryPath(_ workspaceID: Int, conversationID: Int64? = nil) -> String {
        let root = "api/v1/workspaces/\(workspaceID)/ai/conversations"
        return conversationID.map { root + "/\($0)" } ?? root
    }

    private func aiHistoryQuery(_ page: AiHistoryPageRequest, anchor: String, before: String) throws -> [URLQueryItem] {
        guard page.pageSize == 50, page.anchorID.map({ $0 > 0 }) ?? true,
              page.beforeID.map({ $0 > 0 }) ?? true, page.anchorID == nil || page.beforeID == nil else { throw invalidAiHistory() }
        var query = [URLQueryItem(name: "pageSize", value: "50")]
        if let cursor = page.cursor { query.append(URLQueryItem(name: "cursor", value: cursor)) }
        if let id = page.anchorID { query.append(URLQueryItem(name: anchor, value: String(id))) }
        if let id = page.beforeID { query.append(URLQueryItem(name: before, value: String(id))) }
        return query
    }

    private func validateAiPage<Item>(_ page: CollectionPageResponse<Item>, request: AiHistoryPageRequest) throws
        where Item: Decodable & Identifiable, Item.ID == Int64 {
        guard !page.collectionVersion.isEmpty, page.items.count <= 50,
              page.items.allSatisfy({ $0.id > 0 }), Set(page.items.map(\.id)).count == page.items.count,
              page.nextCursor.map({ !$0.isEmpty && $0 != request.cursor }) ?? true,
              !page.items.isEmpty || page.nextCursor == nil,
              request.cursor != nil || page.totalCount.map({ $0 >= page.items.count }) == true,
              request.anchorID == nil && request.beforeID == nil || page.isAnchoredWindow == true,
              request.cursor != nil || request.anchorID == nil || page.items.first?.id == request.anchorID,
              request.beforeID == nil || !page.items.contains(where: { $0.id == request.beforeID }) else { throw invalidAiHistory() }
    }

    private func validateAiExchange(_ result: AiConversationExchangeResult, workspaceID: Int,
                                    conversationID: Int64, clientMessageID: String) throws {
        guard result.conversation.id == conversationID, result.conversation.workspaceId == workspaceID,
              result.userMessage.id > 0, result.assistantMessage.id > 0,
              result.userMessage.id != result.assistantMessage.id,
              result.userMessage.conversationId == conversationID, result.assistantMessage.conversationId == conversationID,
              result.userMessage.role == .user, result.assistantMessage.role == .assistant,
              result.userMessage.clientMessageId == clientMessageID,
              result.userMessage.actions.allSatisfy({ $0.id > 0 && $0.conversationMessageId == result.userMessage.id }),
              result.assistantMessage.actions.allSatisfy({ $0.id > 0 && $0.conversationMessageId == result.assistantMessage.id }) else { throw invalidAiHistory() }
    }

    private func invalidAiHistory() -> APIError {
        .requestFailed(502, "Kora history could not be reconciled. Refresh to try again.")
    }
}
