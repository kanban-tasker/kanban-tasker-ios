import Foundation

enum BillingPlanFamily {
    nonisolated static func normalized(_ value: String) -> String {
        let normalized = value
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .lowercased()
            .replacingOccurrences(of: "-", with: "_")
            .replacingOccurrences(of: ".", with: "_")
        let tokens = Set(normalized.split(separator: "_").map(String.init))
        if tokens.contains("personal") { return "personal" }
        if tokens.contains("free") { return "free" }
        if tokens.contains("pro") { return "pro" }
        return normalized
    }
}

enum FreeCloudPlanPresentation {
    static func rows(overview: BillingOverview?) -> [String] {
        let plan = overview?.plans.first { isFree($0.planCode) }
        let current = isFree(overview?.entitlements?.planCode) ? overview?.entitlements : nil
        func limit(_ key: String, fallback: Int) -> Int {
            for value in [current?.features[key], plan?.features[key]] {
                if let amount = quotaValue(value), amount >= 0 { return amount }
            }
            return fallback
        }
        let workspaces = limit("max_workspaces", fallback: 1)
        let boards = limit("max_boards", fallback: 3)
        let tasks = limit("max_tasks", fallback: 75)
        let lists = limit("max_lists", fallback: 3)
        let items = limit("max_list_items", fallback: 30)
        return [
            "\(workspaces) \(workspaces == 1 ? "workspace" : "workspaces") and \(boards) \(boards == 1 ? "board" : "boards")",
            "\(tasks) \(tasks == 1 ? "task" : "tasks") total across your account",
            "Completed tasks count until archived",
            "\(lists) \(lists == 1 ? "list" : "lists"), \(items) \(items == 1 ? "list item" : "list items")",
            "Cloud sync and task reminders",
            "No attachments, Kora, or Microsoft To Do"
        ]
    }

    private static func isFree(_ code: String?) -> Bool {
        BillingPlanFamily.normalized(code ?? "") == "free"
    }

    private static func quotaValue(_ value: BillingFeatureValue?) -> Int? {
        // Quotas must be whole, representable numbers; do not truncate fractions or trap on overflow.
        switch value {
        case .int(let amount): amount
        case .double(let amount): Int(exactly: amount)
        case .string(let amount): Int(amount.trimmingCharacters(in: .whitespacesAndNewlines))
        default: nil
        }
    }
}

struct BackendBillingPlan: Decodable, Equatable, Sendable {
    var planCode: String
    var displayName: String
    var description: String?
    var billingInterval: String
    var currency: String?
    var unitAmount: Int?
    var features: [String: BillingFeatureValue]
    var checkoutAvailable: Bool?
    var checkoutUnavailableReason: String?
}

extension BackendBillingPlan {
    var topUpCredits: Int? {
        guard let value = features["usage.ai_credits.topup"] else { return nil }
        switch value {
        case .int(let amount):
            return amount
        case .double(let amount):
            return Int(amount)
        case .string(let value):
            return Int(value)
        default:
            return nil
        }
    }

    var monthlyCredits: Int? {
        guard let value = features["usage.ai_credits.monthly"] else { return nil }
        switch value {
        case .int(let amount):
            return amount
        case .double(let amount):
            return Int(amount)
        case .string(let value):
            return Int(value)
        default:
            return nil
        }
    }
}

struct BackendBillingStatus: Decodable, Equatable, Sendable {
    var productCode: String
    var accountId: String
    var planCode: String?
    var subscriptionStatus: String
    var currentPeriodEnd: Date?
    var cancelAtPeriodEnd: Bool
    var provider: String?
    var pendingPlanCode: String?
    var pendingProductId: String?
    var pendingEffectiveDate: Date?
    var managementMode: String?
    var managementMessage: String?
    var accessSource: String?
    var accessGrantType: String?
    var accessExpiresAt: Date?

    nonisolated var isActive: Bool {
        switch subscriptionStatus.lowercased() {
        case "active", "trialing":
            true
        default:
            false
        }
    }
}

nonisolated struct ApplePurchaseContextResponse: Decodable, Equatable, Sendable {
    var appAccountToken: UUID
    var resolutionVersion: Int? = nil
    var accountScope: String? = nil
    var recoveryEnvironments: [String]? = nil
    #if DEBUG && STAGING && !BOARDS_COMMUNITY
    var sandboxSubscriptionProducts: [String]? = nil
    #endif
}

nonisolated struct AppleSignedProof: Encodable, Sendable {
    let signedTransactionInfo: String
}

nonisolated struct AppleResolution: Decodable, Sendable {
    let version: Int
    let disposition: String
    let finishAllowed: Bool
    let subscriptionState: String?
    let accountScope: String
    let transactionId: String
    let environment: String
    let productId: String
    let productType: String
}

struct BackendBillingEntitlements: Decodable, Equatable, Sendable {
    var productCode: String
    var accountId: String
    var planCode: String?
    var subscriptionStatus: String
    var features: [String: BillingFeatureValue]

    func bool(_ key: String, fallback: Bool = false) -> Bool {
        guard let value = features[key] else { return fallback }
        if case .bool(let bool) = value {
            return bool
        }
        return fallback
    }

    func number(_ key: String) -> Int? {
        guard let value = features[key] else { return nil }
        return value.intValue
    }

    func int64(_ key: String) -> Int64? {
        guard let value = features[key] else { return nil }
        return value.int64Value
    }

    var hasWorkspaceAccess: Bool {
        bool("workspace_access")
    }

    var canUseAI: Bool {
        bool("ai_assistant")
    }

    var canUseMicrosoftTodo: Bool {
        bool("integrations.microsoft_todo")
    }

    var canUseAttachments: Bool {
        bool("attachments.enabled")
    }

    var attachmentStorageLimitBytes: Int64? {
        int64("attachments.storage_bytes")
    }

    var monthlyAICredits: Int? {
        number("usage.ai_credits.monthly")
    }
}

enum BillingFeatureValue: Decodable, Equatable, Sendable {
    case bool(Bool)
    case int(Int)
    case double(Double)
    case string(String)
    case null

    init(from decoder: Decoder) throws {
        let container = try decoder.singleValueContainer()
        if container.decodeNil() {
            self = .null
        } else if let value = try? container.decode(Bool.self) {
            self = .bool(value)
        } else if let value = try? container.decode(Int.self) {
            self = .int(value)
        } else if let value = try? container.decode(Double.self) {
            self = .double(value)
        } else if let value = try? container.decode(String.self) {
            self = .string(value)
        } else {
            self = .null
        }
    }

    var intValue: Int? {
        switch self {
        case .int(let value):
            value
        case .double(let value):
            Int(value)
        case .string(let value):
            Int(value)
        case .bool, .null:
            nil
        }
    }

    var int64Value: Int64? {
        switch self {
        case .int(let value):
            Int64(value)
        case .double(let value):
            Int64(value)
        case .string(let value):
            Int64(value)
        case .bool, .null:
            nil
        }
    }

    var boolValue: Bool? {
        switch self {
        case .bool(let value):
            value
        case .string(let value):
            Bool(value)
        case .int(let value):
            value != 0
        case .double(let value):
            value != 0
        case .null:
            nil
        }
    }
}

struct BillingOverview: Decodable, Equatable, Sendable {
    var billingEnabled: Bool? = nil
    var plans: [BackendBillingPlan]
    var status: BackendBillingStatus?
    var entitlements: BackendBillingEntitlements?
    var usageSummary: BillingUsageSummary?
    var storageUsage: AttachmentStorageUsage?
    var aiCredits: BillingAiCredits?
}

/// Presentation only. An operator catalog entry cannot authorize a feature or a purchase.
struct IndependentPlanSummary: Equatable {
    let name: String
    let status: String

    init?(overview: BillingOverview) {
        let subscription = overview.status
        let entitlements = overview.entitlements
        guard ServerBillingPolicy.consistent(enabled: overview.billingEnabled, status: subscription?.subscriptionStatus),
              !ServerBillingPolicy.unmetered(enabled: overview.billingEnabled, status: subscription?.subscriptionStatus)
        else { return nil }
        if let subscription, let entitlements {
            guard subscription.accountId == entitlements.accountId,
                  subscription.productCode == entitlements.productCode else { return nil }
        }

        // Entitlements describe access now, even during a scheduled subscription change.
        let rawCode = entitlements?.planCode ?? subscription?.planCode
        let rawStatus = entitlements?.subscriptionStatus ?? subscription?.subscriptionStatus
        guard let code = rawCode?.trimmingCharacters(in: .whitespacesAndNewlines),
              !code.isEmpty, let value = rawStatus?.trimmingCharacters(in: .whitespacesAndNewlines),
              !value.isEmpty, value != "disabled" else { return nil }
        let matches = overview.plans.filter { $0.planCode == code }
        let label = matches.count == 1 ? matches[0].displayName.trimmingCharacters(in: .whitespacesAndNewlines) : ""
        name = label.isEmpty ? code : label
        status = value.replacingOccurrences(of: "_", with: " ").capitalized
    }
}

struct BillingAiCredits: Decodable, Equatable, Sendable {
    var nextIncludedCreditExpiryAt: Date?
    var aiEnabled: Bool
    var monthlyIncludedAmount: Int
    var monthlyIncludedRemaining: Int
    var currentPeriodIncludedGranted: Int
    var rolledOverIncludedRemaining: Int
    var totalIncludedRemaining: Int
    var nextIncludedGrantAt: Date?
    var rolloverEnabled: Bool
    var purchasedRemaining: Int
    var bonusRemaining: Int
    var otherRemaining: Int
    var used: Int
    var reserved: Int
    var totalRemaining: Int
    var refreshesAt: Date?

    enum CodingKeys: String, CodingKey {
        case nextIncludedCreditExpiryAt
        case aiEnabled
        case monthlyIncludedAmount
        case monthlyIncludedRemaining
        case currentPeriodIncludedGranted
        case rolledOverIncludedRemaining
        case totalIncludedRemaining
        case nextIncludedGrantAt
        case rolloverEnabled
        case purchasedRemaining
        case bonusRemaining
        case otherRemaining
        case used
        case reserved
        case totalRemaining
        case refreshesAt
    }

    init(
        aiEnabled: Bool,
        monthlyIncludedAmount: Int,
        monthlyIncludedRemaining: Int,
        purchasedRemaining: Int,
        bonusRemaining: Int,
        otherRemaining: Int,
        used: Int,
        reserved: Int,
        totalRemaining: Int,
        refreshesAt: Date?,
        currentPeriodIncludedGranted: Int = 0,
        rolledOverIncludedRemaining: Int = 0,
        totalIncludedRemaining: Int = 0,
        nextIncludedGrantAt: Date? = nil,
        rolloverEnabled: Bool = false,
        nextIncludedCreditExpiryAt: Date? = nil
    ) {
        self.nextIncludedCreditExpiryAt = nextIncludedCreditExpiryAt
        self.aiEnabled = aiEnabled
        self.monthlyIncludedAmount = monthlyIncludedAmount
        self.monthlyIncludedRemaining = monthlyIncludedRemaining
        self.currentPeriodIncludedGranted = currentPeriodIncludedGranted
        self.rolledOverIncludedRemaining = rolledOverIncludedRemaining
        self.totalIncludedRemaining = totalIncludedRemaining
        self.nextIncludedGrantAt = nextIncludedGrantAt
        self.rolloverEnabled = rolloverEnabled
        self.purchasedRemaining = purchasedRemaining
        self.bonusRemaining = bonusRemaining
        self.otherRemaining = otherRemaining
        self.used = used
        self.reserved = reserved
        self.totalRemaining = totalRemaining
        self.refreshesAt = refreshesAt
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        aiEnabled = try container.decodeIfPresent(Bool.self, forKey: .aiEnabled) ?? false
        nextIncludedCreditExpiryAt = try container.decodeIfPresent(Date.self, forKey: .nextIncludedCreditExpiryAt)
        monthlyIncludedAmount = try container.decodeFlexibleIntIfPresent(forKey: .monthlyIncludedAmount) ?? 0
        monthlyIncludedRemaining = try container.decodeFlexibleIntIfPresent(forKey: .monthlyIncludedRemaining) ?? 0
        currentPeriodIncludedGranted = try container.decodeFlexibleIntIfPresent(forKey: .currentPeriodIncludedGranted) ?? 0
        rolledOverIncludedRemaining = try container.decodeFlexibleIntIfPresent(forKey: .rolledOverIncludedRemaining) ?? 0
        totalIncludedRemaining = try container.decodeFlexibleIntIfPresent(forKey: .totalIncludedRemaining)
            ?? (monthlyIncludedRemaining + rolledOverIncludedRemaining)
        nextIncludedGrantAt = try container.decodeIfPresent(Date.self, forKey: .nextIncludedGrantAt)
        rolloverEnabled = try container.decodeIfPresent(Bool.self, forKey: .rolloverEnabled) ?? false
        purchasedRemaining = try container.decodeFlexibleIntIfPresent(forKey: .purchasedRemaining) ?? 0
        bonusRemaining = try container.decodeFlexibleIntIfPresent(forKey: .bonusRemaining) ?? 0
        otherRemaining = try container.decodeFlexibleIntIfPresent(forKey: .otherRemaining) ?? 0
        used = try container.decodeFlexibleIntIfPresent(forKey: .used) ?? 0
        reserved = try container.decodeFlexibleIntIfPresent(forKey: .reserved) ?? 0
        totalRemaining = try container.decodeFlexibleIntIfPresent(forKey: .totalRemaining) ?? 0
        refreshesAt = try container.decodeIfPresent(Date.self, forKey: .refreshesAt)
    }
}

struct AttachmentStorageUsage: Decodable, Equatable, Sendable {
    var usedBytes: Int64
    var reservedBytes: Int64
    var limitBytes: Int64?
    var availableBytes: Int64?
    var attachmentsEnabled: Bool
    var percentUsed: Double?

    enum CodingKeys: String, CodingKey {
        case usedBytes
        case reservedBytes
        case limitBytes
        case availableBytes
        case attachmentsEnabled
        case percentUsed
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        usedBytes = try container.decodeFlexibleInt64(forKey: .usedBytes)
        reservedBytes = try container.decodeFlexibleInt64(forKey: .reservedBytes)
        limitBytes = try container.decodeFlexibleInt64IfPresent(forKey: .limitBytes)
        availableBytes = try container.decodeFlexibleInt64IfPresent(forKey: .availableBytes)
        attachmentsEnabled = try container.decodeIfPresent(Bool.self, forKey: .attachmentsEnabled) ?? false
        percentUsed = try container.decodeIfPresent(Double.self, forKey: .percentUsed)
    }

    nonisolated var normalizedPercentUsedFraction: Double? {
        guard let percentUsed else { return nil }
        let fraction = percentUsed > 1 ? percentUsed / 100 : percentUsed
        return min(max(fraction, 0), 1)
    }
}

struct BillingFeatureGate: Equatable, Sendable {
    var featureKey: String

    nonisolated var title: String {
        switch normalizedKey {
        case "max_workspaces":
            "Workspace limit reached"
        case "max_boards":
            "Board limit reached"
        case "max_tasks":
            "Task limit reached"
        case "max_lists":
            "List limit reached"
        case "max_list_items":
            "List item limit reached"
        case "attachments.storage_bytes":
            "Attachment storage is full"
        default:
            AppConfiguration.independent ? "Access required" : "Personal required"
        }
    }

    nonisolated var message: String {
        if AppConfiguration.independent {
            return switch normalizedKey {
            case "max_workspaces": "This account has reached its workspace limit on this server."
            case "max_boards": "This account has reached its board limit on this server."
            case "max_tasks": "This account has reached its task limit. Archive tasks to free capacity."
            case "max_lists": "This account has reached its list limit on this server."
            case "max_list_items": "This account has reached its list item limit on this server."
            case "attachments.storage_bytes": "Attachment storage is full. Delete attachments to free space."
            default: "This feature is unavailable for this account on this server."
            }
        }
        return switch normalizedKey {
        case "max_workspaces":
            "Free Cloud includes one workspace. Upgrade to the Personal plan for unlimited workspaces."
        case "max_boards":
            "Your account's board limit has been reached. Review your plan or upgrade to Personal for unlimited boards."
        case "max_tasks":
            "Your account's shared task limit has been reached. Archive tasks to free capacity or upgrade to Personal for unlimited tasks."
        case "max_lists":
            "Free Cloud includes three lists. Upgrade to the Personal plan for unlimited lists."
        case "max_list_items":
            "Free Cloud includes 30 list items. Upgrade to the Personal plan for unlimited list items."
        case "attachments.enabled":
            "Upgrade to the Personal plan to upload attachments."
        case "attachments.storage_bytes":
            "Your account attachment storage is full. Delete attachments or review your Personal plan to keep uploading."
        case "ai_assistant", "ai_credits":
            "Upgrade to the Personal plan to use Kora."
        case "integrations.microsoft_todo":
            "Upgrade to the Personal plan to import from Microsoft To Do."
        default:
            "Upgrade to the Personal plan to use this feature."
        }
    }

    nonisolated var systemImage: String {
        switch normalizedKey {
        case "attachments.enabled", "attachments.storage_bytes":
            "paperclip"
        case "ai_assistant", "ai_credits":
            "sparkles"
        case "integrations.microsoft_todo":
            "checklist"
        default:
            "crown"
        }
    }

    private nonisolated var normalizedKey: String {
        featureKey.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
    }
}

struct AppleTransactionVerifyRequest: Encodable, Sendable {
    var signedTransactionInfo: String?
    var transactionId: String?
}

struct BillingPortalRequest: Encodable, Sendable {
    var returnUrl: String
}

struct BillingPortalResponse: Decodable, Equatable, Sendable {
    var portalUrl: String?
    var provider: String?
    var managementMode: String?
    var message: String?
}

struct AppleTransactionVerifyResponse: Decodable, Equatable, Sendable {
    var provider: String
    var productCode: String
    var planCode: String
    var status: String
    var fulfilled: Bool
    var entitlementActive: Bool? = nil
    var subscriptionEntitled: Bool? = nil
    var purchaseId: Int?
    var subscriptionId: String?
    var originalTransactionId: String?
    var transactionId: String?
    var productId: String?

    // Legacy acknowledgements have used both names. A delivery receipt by
    // itself says nothing about whether the subscription is still active.
    nonisolated var legacySubscriptionActive: Bool? {
        if subscriptionEntitled == false || entitlementActive == false { return false }
        return subscriptionEntitled ?? entitlementActive
    }
}

nonisolated struct AppleMissedPurchaseResponse: Decodable, Sendable {
    let transactionId: String
    let status: String
    let fulfilled: Bool
    let subscriptionEntitled: Bool
}

struct BillingUsageSummary: Decodable, Equatable, Sendable {
    var productCode: String
    var accountId: String
    var meterCode: String
    var periodStart: Date?
    var periodEnd: Date?
    var granted: Int
    var used: Int
    var reserved: Int
    var remaining: Int
    var breakdown: BillingUsageGrantBreakdown?
    var grants: [BillingUsageGrant]?
    var recentEvents: [BillingUsageEvent]?
    var daily: [BillingUsageDaily]?

    enum CodingKeys: String, CodingKey {
        case productCode
        case accountId
        case meterCode
        case periodStart
        case periodEnd
        case granted
        case used
        case reserved
        case remaining
        case breakdown
        case grants
        case recentEvents
        case daily
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        productCode = try container.decodeIfPresent(String.self, forKey: .productCode) ?? "kanban_tasker"
        accountId = try container.decodeIfPresent(String.self, forKey: .accountId) ?? ""
        meterCode = try container.decodeIfPresent(String.self, forKey: .meterCode) ?? "ai_credits"
        periodStart = try container.decodeIfPresent(Date.self, forKey: .periodStart)
        periodEnd = try container.decodeIfPresent(Date.self, forKey: .periodEnd)
        granted = try container.decodeFlexibleIntIfPresent(forKey: .granted) ?? 0
        used = try container.decodeFlexibleIntIfPresent(forKey: .used) ?? 0
        reserved = try container.decodeFlexibleIntIfPresent(forKey: .reserved) ?? 0
        remaining = try container.decodeFlexibleIntIfPresent(forKey: .remaining) ?? 0
        breakdown = try container.decodeIfPresent(BillingUsageGrantBreakdown.self, forKey: .breakdown)
        grants = try container.decodeIfPresent([BillingUsageGrant].self, forKey: .grants)
        recentEvents = try container.decodeIfPresent([BillingUsageEvent].self, forKey: .recentEvents)
        daily = try container.decodeIfPresent([BillingUsageDaily].self, forKey: .daily)
    }
}

struct BillingUsageGrantBreakdown: Decodable, Equatable, Sendable {
    var monthlyIncluded: BillingUsageGrantBucket
    var currentPeriodIncluded: BillingUsageGrantBucket?
    var rolledOverIncluded: BillingUsageGrantBucket?
    var purchasedTopUp: BillingUsageGrantBucket
    var promo: BillingUsageGrantBucket
    var adminGrant: BillingUsageGrantBucket
    var other: BillingUsageGrantBucket
    var totalActive: BillingUsageGrantBucket
}

struct BillingUsageGrantBucket: Decodable, Equatable, Sendable {
    var originalAmount: Int
    var remainingAmount: Int
    var grantCount: Int

    init(originalAmount: Int, remainingAmount: Int, grantCount: Int) {
        self.originalAmount = originalAmount
        self.remainingAmount = remainingAmount
        self.grantCount = grantCount
    }

    init(from decoder: Decoder) throws {
        let singleValueContainer = try decoder.singleValueContainer()
        if let legacyAmount = try? singleValueContainer.decode(Int.self) {
            originalAmount = legacyAmount
            remainingAmount = legacyAmount
            grantCount = legacyAmount > 0 ? 1 : 0
            return
        }

        let container = try decoder.container(keyedBy: CodingKeys.self)
        originalAmount = try container.decodeFlexibleInt(forKey: .originalAmount)
        remainingAmount = try container.decodeFlexibleInt(forKey: .remainingAmount)
        grantCount = try container.decodeFlexibleInt(forKey: .grantCount)
    }

    private enum CodingKeys: String, CodingKey {
        case originalAmount
        case remainingAmount
        case grantCount
    }
}

struct BillingUsageGrant: Decodable, Equatable, Sendable, Identifiable {
    var id: String
    var source: String
    var quantity: Int
    var remaining: Int
    var periodStart: Date?
    var periodEnd: Date?
    var expiresAt: Date?

    enum CodingKeys: String, CodingKey {
        case id
        case source
        case quantity
        case remaining
        case periodStart
        case periodEnd
        case expiresAt
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        id = try container.decodeFlexibleString(forKey: .id)
        source = try container.decode(String.self, forKey: .source)
        quantity = try container.decode(Int.self, forKey: .quantity)
        remaining = try container.decode(Int.self, forKey: .remaining)
        periodStart = try container.decodeIfPresent(Date.self, forKey: .periodStart)
        periodEnd = try container.decodeIfPresent(Date.self, forKey: .periodEnd)
        expiresAt = try container.decodeIfPresent(Date.self, forKey: .expiresAt)
    }
}

struct BillingUsageEvent: Decodable, Equatable, Sendable, Identifiable {
    var id: String
    var eventType: String
    var quantity: Int
    var createdAt: Date?

    enum CodingKeys: String, CodingKey {
        case id
        case eventType
        case quantity
        case createdAt
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        id = try container.decodeFlexibleString(forKey: .id)
        eventType = try container.decode(String.self, forKey: .eventType)
        quantity = try container.decode(Int.self, forKey: .quantity)
        createdAt = try container.decodeIfPresent(Date.self, forKey: .createdAt)
    }
}

struct BillingUsageDaily: Decodable, Equatable, Sendable, Identifiable {
    var date: String
    var used: Int
    var reserved: Int?

    var id: String { date }
}

struct BillingUsageQuoteRequest: Encodable, Sendable {
    var messages: [AiChatMessage]
    var workspaceId: String?
    var boardId: String?
    var allowDestructiveActions: Bool
}

struct BillingUsageQuoteResponse: Decodable, Equatable, Sendable {
    var productCode: String?
    var accountId: String?
    var meterCode: String?
    var featureKey: String?
    var estimatedQuantity: Int
    var availableQuantity: Int
    var allowed: Bool
    var insufficientQuantity: Int?
    var breakdown: BillingUsageQuoteBreakdown?
}

struct BillingUsageQuoteBreakdown: Decodable, Equatable, Sendable {
    var baseCredits: Int?
    var freshInputTokens: Int?
    var cachedInputTokens: Int?
    var estimatedOutputTokens: Int?
    var cachedInputWeight: Double?
    var outputTokenWeight: Double?
    var weightedTokens: Double?
    var weightedTokenUnit: Int?
    var variableCredits: Int?
}

private extension KeyedDecodingContainer {
    func decodeFlexibleInt(forKey key: Key) throws -> Int {
        if let value = try? decode(Int.self, forKey: key) {
            return value
        }
        if let value = try? decode(Double.self, forKey: key) {
            return Int(value)
        }
        if let value = try? decode(String.self, forKey: key), let intValue = Int(value) {
            return intValue
        }
        return try decode(Int.self, forKey: key)
    }

    func decodeFlexibleIntIfPresent(forKey key: Key) throws -> Int? {
        guard contains(key), !(try decodeNil(forKey: key)) else { return nil }
        return try decodeFlexibleInt(forKey: key)
    }

    func decodeFlexibleInt64(forKey key: Key) throws -> Int64 {
        if let value = try? decode(Int64.self, forKey: key) {
            return value
        }
        if let value = try? decode(Int.self, forKey: key) {
            return Int64(value)
        }
        if let value = try? decode(Double.self, forKey: key) {
            return Int64(value)
        }
        if let value = try? decode(String.self, forKey: key), let intValue = Int64(value) {
            return intValue
        }
        return try decode(Int64.self, forKey: key)
    }

    func decodeFlexibleInt64IfPresent(forKey key: Key) throws -> Int64? {
        guard contains(key), !(try decodeNil(forKey: key)) else { return nil }
        return try decodeFlexibleInt64(forKey: key)
    }

    func decodeFlexibleString(forKey key: Key) throws -> String {
        if let value = try? decode(String.self, forKey: key) {
            return value
        }
        if let value = try? decode(Int.self, forKey: key) {
            return String(value)
        }
        if let value = try? decode(Int64.self, forKey: key) {
            return String(value)
        }
        if let value = try? decode(UUID.self, forKey: key) {
            return value.uuidString
        }
        return try decode(String.self, forKey: key)
    }
}
