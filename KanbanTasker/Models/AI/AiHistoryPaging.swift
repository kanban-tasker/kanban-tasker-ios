import Foundation

nonisolated struct AiHistoryPageRequest: Sendable {
    var cursor: String? = nil
    var anchorID: Int64? = nil
    var beforeID: Int64? = nil
    var collectionVersion: String? = nil
    var pageSize: Int = 50
}

nonisolated struct AiConversationQuoteContext: Decodable, Sendable {
    let conversation: AiConversationSummary
    let messages: [AiConversationContextMessage]
    let historyPolicy: String
}

nonisolated struct AiConversationExchangeResult: Decodable, Sendable {
    let conversation: AiConversationSummary
    let userMessage: AiConversationMessage
    let assistantMessage: AiConversationMessage
}

nonisolated struct AiConversationExchangeStatus: Decodable, Sendable {
    let state: String
    let failureCode: String
    let retryAfterSeconds: Int?
    let result: AiConversationExchangeResult?
}
