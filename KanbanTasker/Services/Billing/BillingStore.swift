import Foundation
import Observation

struct BillingDiagnostics: Equatable {
    var isEnabled: Bool
    var mode: String
    var bundleIdentifier: String
    var apiBaseURL: String
    var requestedProductIds: [String]
    var returnedProductIds: [String]
    var returnedProductCount: Int
    var missingProductIds: [String]
    var lastEvent: String
    var lastError: String?
}

struct BillingActivationIssue: Equatable {
    var message: String
    var traceId: String?
    var rawDetail: String?
    var needsOwnershipRecovery: Bool = false
    var recoveryOffer: AppleRecoveryOffer? = nil
    var isDeliveryNotice = false
    var requiresOwnershipGuidance = false
    var isEarlierPurchaseResult = false

    var hasRecoveryAction: Bool { recoveryOffer != nil || requiresOwnershipGuidance }

    func purchaseMessage(for plan: BillingPlanResolution) -> String {
        switch plan {
        case .personal: "Your Personal plan is active. " + message
        case .freeCloud: "Your current plan is Free Cloud. " + message
        case .unknown: message
        }
    }
}

enum ProductCatalogState: Equatable {
    case idle, loading, loaded, failed

    var isAwaitingResult: Bool { self == .idle || self == .loading }
}

enum BillingOverviewState: Equatable, Sendable {
    case disabled
    case unresolved
    case refreshing
    case current
    case accountDeletionPending
    case unavailable(BillingAvailabilityIssue)
}

enum BillingPlanResolution: Equatable, Sendable {
    case unknown
    case freeCloud
    case personal
}

enum BillingFeatureAccess: Equatable, Sendable {
    case checking
    case unavailable
    case allowed
    case requiresPersonal
}

struct BillingCreditPurchaseSuccessEvent: Equatable {
    var id = UUID()
    var message: String
}

@MainActor
@Observable
final class BillingStore {
    // Explicit nonisolated teardown avoids Swift's synthesized isolated-deinit
    // runtime crash inside task-local scopes on iOS 26.0–26.2 (swift#88036).
    // No actor-owned work belongs here; ARC still releases stored properties.
    nonisolated deinit {}

    typealias BillingOverviewLoader = @Sendable (_ forceRefresh: Bool) async throws -> BillingOverview
    typealias StartupAccessLoader = @Sendable () async throws -> BillingStartupAccess?
    typealias CreditPurchaseReconciliationWait = @Sendable () async throws -> Void

    private enum WorkspaceAccessAuthorizationFingerprint: Equatable {
        case allowed
        case requiresPersonal
        case unavailable
    }

    private struct BillingOverviewRefreshFlight {
        let id: UUID
        let generation: UInt
        let forceRefresh: Bool
        let previousState: BillingOverviewState
        let previousErrorMessage: String?
        let task: Task<Result<BillingOverview, any Error>, Never>
    }

    private struct BillingUsageSummaryRefreshFlight {
        let id: UUID
        let generation: UInt
        let requestRevision: UInt
        let task: Task<Result<BillingUsageRefreshSnapshot, any Error>, Never>
    }

    private struct BillingUsageRefreshSnapshot {
        let summary: BillingUsageSummary
        let canonicalOverview: BillingOverview?
    }

    private(set) var configuration: BillingConfiguration
    private var apiBaseURL: URL
    private var api: (any KanbanAPIProviding)?
    private var service: any BillingService
    private var billingOverviewLoader: BillingOverviewLoader?
    private var startupAccessLoader: StartupAccessLoader?
    private var startupRequest: UUID?
    private(set) var startupWorkspaceAccess: BillingFeatureAccess?
    private var overviewRefreshFlight: BillingOverviewRefreshFlight?
    private var overviewRefreshGeneration: UInt = 0
    private var pendingForcedOverviewRefreshGeneration: UInt?
    private var usageSummaryRefreshFlight: BillingUsageSummaryRefreshFlight?
    private var usageSummaryRefreshGeneration: UInt = 0
    private var usageSummaryRequestedRevision: UInt = 0
    private var usageSummaryCompletedRevision: UInt = 0
    private var isOverviewLoadingUsage = false
    private var isUsageSummaryLoading = false
    private let transactionCoordinator: StoreKitTransactionCoordinator
    private var transactionCoordinatorConfigurationKey: String
    private var transactionCoordinatorResetTask: Task<Void, Never>?
    private var checkedIncludedCreditExpiry: Date?
    private var refreshedDeliveryProofs: [String] = []
    private(set) var lastSuccessfulDeliveryReadStart: ContinuousClock.Instant?
    private var deliveryRefresh: (keys: Set<String>, task: Task<Bool, Never>)?
    private var transactionSessionGeneration: UInt = 0 {
        didSet {
            productLoadFlight?.cancel()
            productLoadFlight = nil
            products = []
            productCatalogState = .idle
            productLoadErrorMessage = nil
            productLoadDebugMessage = nil
            confirmingRecoveryOffer = nil
            earlierPurchaseCheckID = nil
            checkedIncludedCreditExpiry = nil
            refreshedDeliveryProofs.removeAll()
            lastSuccessfulDeliveryReadStart = nil
            deliveryRefresh?.task.cancel()
            deliveryRefresh = nil
        }
    }
    private var expiredAppleForSupportAccount: String?
    private var supportStatusRevision: UInt = 0
    private var transactionListener: Task<Void, Never>?
    private var sandboxExpiryRefreshTask: Task<Void, Never>?
    private var recentlyVerifiedSubscriptionProductId: String?
    private var recentlyVerifiedSubscriptionExpiresAt: Date?
    private var pendingCreditPurchaseDelta = 0
    private var pendingCreditPurchaseBaselinePurchasedRemaining: Int?
    private var pendingCreditPurchaseBaselineTotalRemaining: Int?
    private var creditPurchaseReconciliationTask: Task<Void, Never>?
    private let creditPurchaseReconciliationWait: CreditPurchaseReconciliationWait

    private(set) var products: [BillingProduct] = []
    private(set) var subscriptionState: BillingSubscriptionState = .disabled
    private(set) var overviewState: BillingOverviewState = .disabled
    private(set) var productCatalogState: ProductCatalogState = .idle
    @ObservationIgnored private var productLoadFlight: Task<Void, Never>?
    private(set) var isRefreshingEntitlement = false
    private(set) var isLoadingUsage = false
    private(set) var isRestoring = false
    private(set) var isRetryingActivation = false
    private(set) var confirmingRecoveryOffer: AppleRecoveryOffer?
    var isLinkingSubscription: Bool { confirmingRecoveryOffer?.isMissedPurchase == false }
    private var earlierPurchaseCheckID: UUID?
    var isCheckingEarlierPurchases: Bool { earlierPurchaseCheckID != nil }
    private(set) var isOpeningBillingPortal = false
    private(set) var purchasingProductId: String?
    private(set) var usageSummary: BillingUsageSummary?
    private(set) var usageSummaryErrorMessage: String?
    private(set) var usageSummaryDebugMessage: String?
    private(set) var overview: BillingOverview?
    private(set) var backendPlans: [BackendBillingPlan] = []
    private(set) var backendEntitlements: BackendBillingEntitlements?
    private(set) var storageUsage: AttachmentStorageUsage?
    private(set) var aiCredits: BillingAiCredits?
    private var overviewAiCredits: BillingAiCredits?
    private var localCreditBalance = 0
    var statusMessage: String?
    var errorMessage: String?
    var activationIssue: BillingActivationIssue?
    private(set) var hasUnconfirmedSubscriptionDelivery = false
    private var deliveryClearRevision: UInt = 0
    @ObservationIgnored private var earlierPurchaseRead: (session: UInt, clearance: UInt)?
    private var outstandingOwnershipIssue: BillingActivationIssue?
    var subscriptionPurchaseNotice: BillingActivationIssue? {
        if activationIssue?.isEarlierPurchaseResult == true, let outstandingOwnershipIssue {
            return outstandingOwnershipIssue
        }
        if let issue = activationIssue { return issue }
        if let outstandingOwnershipIssue { return outstandingOwnershipIssue }
        guard hasUnconfirmedSubscriptionDelivery else { return nil }
        return BillingActivationIssue(message: AppleResolutionIssue.unsupported.localizedDescription,
                                      needsOwnershipRecovery: true, isDeliveryNotice: true)
    }
    private(set) var creditPurchaseIssue: BillingActivationIssue?
    private(set) var creditPurchaseSuccessEvent: BillingCreditPurchaseSuccessEvent?
    private(set) var productLoadErrorMessage: String?
    var productLoadDebugMessage: String?
    private(set) var accountAccessRecovery: AccountAccessRecovery?
    private(set) var lastDiagnosticEvent = "Billing store initialized."
    private(set) var workspaceAccessRefreshRevision = 0
    private(set) var authoritativeBillingRefreshRevision = 0
    private var workspaceAccessAuthorizationFingerprint: WorkspaceAccessAuthorizationFingerprint?

    var isPerformingStoreKitOperation: Bool {
        isRestoring || isRetryingActivation || confirmingRecoveryOffer != nil || purchasingProductId != nil
    }

    var requiresSignIn: Bool {
        accountAccessRecovery != nil
    }

    init(
        configuration: AppConfiguration = .current,
        api: (any KanbanAPIProviding)? = nil,
        service: (any BillingService)? = nil,
        billingOverviewLoader: BillingOverviewLoader? = nil,
        startupAccessLoader: StartupAccessLoader? = nil,
        creditPurchaseReconciliationWait: @escaping CreditPurchaseReconciliationWait = {
            try await Task.sleep(for: .milliseconds(1_500))
        },
        transactionCoordinator: StoreKitTransactionCoordinator = StoreKitTransactionCoordinator()
    ) {
        let coordinatorConfigurationKey = UUID().uuidString
        self.configuration = configuration.billing
        self.apiBaseURL = configuration.apiBaseURL
        self.api = api
        self.billingOverviewLoader = billingOverviewLoader ?? Self.makeBillingOverviewLoader(api)
        self.startupAccessLoader = startupAccessLoader ?? Self.makeStartupAccessLoader(api)
        self.creditPurchaseReconciliationWait = creditPurchaseReconciliationWait
        self.transactionCoordinator = transactionCoordinator
        self.transactionCoordinatorConfigurationKey = coordinatorConfigurationKey
        self.service = service ?? Self.makeService(
            configuration.billing,
            api: api,
            transactionCoordinator: transactionCoordinator,
            coordinatorConfigurationKey: coordinatorConfigurationKey, deployment: configuration.apiBaseURL
        )
        subscriptionState = configuration.billing.isEnabled ? .notSubscribed : .disabled
        overviewState = configuration.billing.isEnabled ? .unresolved : .disabled
        logDiagnostics("Initialized billing. enabled=\(configuration.billing.isEnabled) mode=\(configuration.billing.mode.rawValue)")
    }

    var commerceVisible: Bool {
        guard configuration.isEnabled else { return false }
        if AppConfiguration.independent && overview == nil { return false }
        // A contradictory snapshot cannot advertise a plan. Access is verified separately.
        return overview?.billingEnabled != false && overview?.status?.subscriptionStatus != "disabled"
    }

    var isEnabled: Bool {
        configuration.isEnabled
    }

    var subscriptionProducts: [BillingProduct] {
        products.filter {
            ($0.kind == .subscription || configuration.subscriptionProductIds.contains($0.id))
                && !$0.id.localizedCaseInsensitiveContains(".pro.")
                && !$0.id.localizedCaseInsensitiveContains("pro_monthly")
        }
    }

    var creditProducts: [BillingProduct] {
        guard canUseAI else { return [] }
        return catalogCreditPacks
    }

    var plansCreditProducts: [BillingProduct] {
        guard plansDisplayAccess(for: "ai_assistant") == .allowed else { return [] }
        return catalogCreditPacks
    }

    private var catalogCreditPacks: [BillingProduct] {
        return products.filter { $0.kind == .creditPack || configuration.creditProductIds.contains($0.id) }
    }

    var creditBalance: Int? {
        if let aiCredits {
            return aiCredits.totalRemaining
        }
        if let usageSummary {
            return usageSummary.remaining
        }
        return configuration.mode == .storekitLocal ? localCreditBalance : nil
    }

    var activeProductId: String? {
        if case .active(let entitlement) = subscriptionState {
            return entitlement.productId
        }
        return nil
    }

    var scheduledProductId: String? {
        if case .active(let entitlement) = subscriptionState {
            return entitlement.pendingProductId
        }
        return nil
    }

    var scheduledEffectiveDate: Date? {
        if case .active(let entitlement) = subscriptionState {
            return entitlement.pendingEffectiveDate
        }
        return nil
    }

    var hasActiveSubscription: Bool {
        subscriptionState.isActive
    }

    /// Independent accounts may display server plan details, but do not own
    /// the store products or the official billing portal return scheme.
    var managedPurchaseControlsVisible: Bool {
        !AppConfiguration.independent && commerceVisible
    }

    var showsEarlierPurchaseGuidance: Bool {
        managedPurchaseControlsVisible && configuration.mode == .appleBackend &&
            plansDisplayPlan == .freeCloud && !subscriptionState.isActive && supportGrantAccount == nil &&
            subscriptionPurchaseNotice?.isEarlierPurchaseResult == true
    }

    func shouldShowCreditTopUp(region: AiRegionalOffer, needsTopUp: Bool) -> Bool {
        managedPurchaseControlsVisible && region == .available && (needsTopUp || creditBalance == 0)
    }

    var canStartSubscriptionPurchase: Bool {
        guard !AppConfiguration.independent else { return false }
        if configuration.mode == .appleBackend {
            guard overviewState == .current,
                  planResolution != .unknown else {
                return false
            }
        }
        guard !isComplimentaryAccess else {
            return false
        }
        if let account = supportGrantAccount { return expiredAppleForSupportAccount == account }
        if isActiveSubscriptionManagedOutsideApple {
            return false
        }
        return !(subscriptionState.isActive && planResolution == .unknown)
    }

    var canRestoreAppStorePurchases: Bool {
        managedPurchaseControlsVisible && startupWorkspaceAccess != .allowed && !isComplimentaryAccess
    }

    var hasPersonalAccess: Bool {
        isPersonalPlan
    }

    var hasResolvedEntitlement: Bool {
        switch overviewState {
        case .disabled, .current:
            true
        case .unresolved, .refreshing, .unavailable, .accountDeletionPending:
            false
        }
    }

    var hasPendingAccountDeletion: Bool { overviewState == .accountDeletionPending }

    var billingAvailabilityIssue: BillingAvailabilityIssue? {
        guard accountAccessRecovery == nil else { return nil }
        if case .unavailable(let issue) = overviewState {
            return issue
        }
        return nil
    }

    var accountVerificationErrorMessage: String? {
        // A starter decision can be authoritative while the plan is still unknown.
        // StoreKit recovery errors belong in Plans and must not hide Restore.
        guard overviewState == .unresolved, startupWorkspaceAccess == nil, !requiresSignIn else {
            return nil
        }
        return errorMessage
    }

    // Only the in-flight read's immediately preceding verified snapshot is safe
    // for display. Never use it to authorize purchases or workspace operations.
    private var displayOverviewState: BillingOverviewState {
        if overviewState == .refreshing, overviewRefreshFlight?.previousState == .current, overview != nil {
            return .current
        }
        return overviewState
    }

    var plansOverviewState: BillingOverviewState { displayOverviewState }

    var isRecheckingPreviouslyAllowedWorkspace: Bool {
        overviewState == .refreshing && accountAccessRecovery == nil
            && featureAccess(for: "workspace_access", state: displayOverviewState) == .allowed
    }

    var plansDisplayPlan: BillingPlanResolution { resolvePlan(state: plansOverviewState) }
    var planResolution: BillingPlanResolution { resolvePlan(state: overviewState) }

    private func resolvePlan(state: BillingOverviewState) -> BillingPlanResolution {
        // Only managed plans belong to the Personal / Free Cloud store catalog.
        guard !AppConfiguration.independent, state == .current else {
            return .unknown
        }

        if configuration.mode == .storekitLocal {
            return subscriptionState.isActive ? .personal : .freeCloud
        }

        if let planFamily = effectivePlanFamily {
            switch planFamily {
            case "free":
                return .freeCloud
            case "personal", "pro":
                return .personal
            default:
                return .unknown
            }
        }

        // A successful overview with no status or entitlement is the backend's
        // authoritative representation of a Free Cloud account.
        if overview != nil, overview?.status == nil, backendEntitlements == nil {
            return .freeCloud
        }

        return .unknown
    }

    var independentPlan: IndependentPlanSummary? {
        guard AppConfiguration.independent, commerceVisible, plansOverviewState == .current,
              let overview else { return nil }
        return IndependentPlanSummary(overview: overview)
    }

    var currentPlanName: String {
        if AppConfiguration.independent { return independentPlan?.name ?? "Plan unavailable" }
        return planName(planResolution)
    }

    private func planName(_ plan: BillingPlanResolution) -> String {
        switch plan {
        case .personal:
            return "Personal"
        case .freeCloud:
            return "Free Cloud"
        case .unknown:
            if case .unavailable = overviewState {
                return "Plan unavailable"
            }
            return "Checking"
        }
    }

    var isPersonalPlan: Bool {
        planResolution == .personal
    }

    var isFreeCloudPlan: Bool {
        planResolution == .freeCloud
    }

    func featureAccess(for key: String) -> BillingFeatureAccess {
        featureAccess(for: key, state: overviewState)
    }

    func plansDisplayAccess(for key: String) -> BillingFeatureAccess {
        featureAccess(for: key, state: plansOverviewState)
    }

    private func featureAccess(for key: String, state: BillingOverviewState) -> BillingFeatureAccess {
        switch state {
        case .disabled:
            // Billing-disabled/local configurations keep their pre-existing
            // behavior: hosted workspace access is not gated by Billing,
            // while paid feature surfaces remain unavailable without being
            // mislabeled as a Billing service outage.
            return key == "workspace_access" ? .allowed : .requiresPersonal
        case .unavailable, .accountDeletionPending:
            return .unavailable
        case .unresolved, .refreshing:
            return .checking
        case .current:
            break
        }

        if configuration.mode == .storekitLocal {
            if key == "workspace_access" {
                return .allowed
            }
            return subscriptionState.isActive ? .allowed : .requiresPersonal
        }

        guard ServerBillingPolicy.consistent(enabled: overview?.billingEnabled, status: overview?.status?.subscriptionStatus)
        else { return .unavailable }
        guard let value = backendEntitlements?.features[key],
              case .bool(let isAllowed) = value else {
            if key == "workspace_access" {
                return .requiresPersonal
            }
            return .unavailable
        }
        return isAllowed ? .allowed : .requiresPersonal
    }

    var aiAccess: BillingFeatureAccess {
        featureAccess(for: "ai_assistant")
    }

    // Only the server's explicit unmetered feature grant replaces a credit quote.
    // A hidden storefront, unavailable overview or local StoreKit mode never does.
    var hasUnmeteredAI: Bool {
        configuration.mode == .appleBackend &&
            ServerBillingPolicy.unmetered(enabled: overview?.billingEnabled, status: overview?.status?.subscriptionStatus) &&
            featureAccess(for: "workspace_access") == .allowed && aiAccess == .allowed
    }

    var microsoftTodoAccess: BillingFeatureAccess {
        featureAccess(for: "integrations.microsoft_todo")
    }

    var attachmentsAccess: BillingFeatureAccess {
        featureAccess(for: "attachments.enabled")
    }

    var workspaceAccess: BillingFeatureAccess {
        if let startupWorkspaceAccess, accountAccessRecovery == nil,
           overviewState == .unresolved || overviewState == .refreshing {
            return startupWorkspaceAccess
        }
        return featureAccess(for: "workspace_access")
    }

    var canUseAI: Bool {
        aiAccess == .allowed
    }

    var canStartCreditPackPurchase: Bool {
        !isPerformingStoreKitOperation && (canUseAI || configuration.mode == .storekitLocal)
    }

    var canUseMicrosoftTodo: Bool {
        microsoftTodoAccess == .allowed
    }

    var canUseAttachments: Bool {
        attachmentsAccess == .allowed
    }

    var monthlyIncludedAICredits: Int? {
        backendEntitlements?.monthlyAICredits
    }

    static func includedAICreditDisplayAmount(
        for summary: BillingUsageSummary,
        monthlyEntitlement: Int?
    ) -> Int {
        if let remainingAmount = summary.breakdown?.monthlyIncluded.remainingAmount {
            return remainingAmount
        }
        return max(monthlyEntitlement ?? 0, 0)
    }

    private var authoritativeEntitlementPlanFamily: String? {
        Self.normalizedPlanFamilyIfPresent(backendEntitlements?.planCode)
    }

    private var effectivePlanFamily: String? {
        if let authoritativeEntitlementPlanFamily {
            return authoritativeEntitlementPlanFamily
        }
        if let statusPlanFamily = Self.normalizedPlanFamilyIfPresent(overview?.status?.planCode) {
            return statusPlanFamily
        }
        guard configuration.mode == .storekitLocal || overview == nil else {
            return nil
        }
        if case .active(let entitlement) = subscriptionState {
            return Self.normalizedPlanFamilyIfPresent(entitlement.planCode ?? entitlement.productId) ?? "personal"
        }
        return nil
    }

    var activeSubscriptionProvider: String? {
        guard hasActiveSubscription else { return nil }
        if case .active(let entitlement) = subscriptionState {
            let provider = entitlement.provider?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            return provider.isEmpty ? nil : provider
        }
        return nil
    }

    var activeSubscriptionProviderDisplayName: String? {
        if isActiveSubscriptionManagedByGooglePlay {
            return "Google Play"
        }
        guard let provider = activeSubscriptionProvider else { return nil }
        switch provider.lowercased() {
        case "apple", "app_store", "appstore", "ios":
            return "Apple"
        case "stripe", "web", "stripe_checkout", "paypal":
            return "Web"
        case "manual", "lifetime", "admin":
            return provider.capitalized
        default:
            return provider.replacingOccurrences(of: "_", with: " ").capitalized
        }
    }

    var isActiveSubscriptionManagedByApple: Bool {
        guard let provider = activeSubscriptionProvider?.lowercased() else { return false }
        return provider == "apple" || provider == "app_store" || provider == "appstore" || provider == "ios"
    }

    var isActiveSubscriptionManagedOnWeb: Bool {
        guard let provider = activeSubscriptionProvider?.lowercased() else { return false }
        return provider == "stripe" || provider == "web" || provider == "stripe_checkout" || provider == "paypal"
    }

    var isActiveSubscriptionManagedByGooglePlay: Bool {
        let provider = activeSubscriptionProvider?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let managementMode = overview?.status?.managementMode?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        return provider == "google_play"
            || provider == "googleplay"
            || provider == "google play"
            || provider == "play_store"
            || managementMode == "play_store"
    }

    var isComplimentaryAccess: Bool {
        if supportGrantAccount != nil { return false }
        let status = overview?.status
        return status?.accessSource?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() == "complimentary"
            || status?.managementMode?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() == "complimentary"
    }

    var supportGrantAccount: String? {
        guard !AppConfiguration.independent, configuration.mode == .appleBackend, let s = overview?.status,
              s.accessSource == "complimentary", s.accessGrantType == "support",
              s.managementMode == "complimentary", s.provider == nil, s.subscriptionStatus == "active",
              authoritativeEntitlementPlanFamily == "personal" else { return nil }
        return s.accountId
    }

    func refreshSupportGrantAppleStatus() async {
        supportStatusRevision &+= 1
        let revision = supportStatusRevision
        let generation = transactionSessionGeneration
        guard let account = supportGrantAccount else { expiredAppleForSupportAccount = nil; return }
        let expired = await service.appleSubscriptionIsVerifiedExpired()
        guard !Task.isCancelled, revision == supportStatusRevision,
              generation == transactionSessionGeneration, supportGrantAccount == account else { return }
        expiredAppleForSupportAccount = expired ? account : nil
    }

    // App access and an Apple renewal are separate. Do not infer Apple expiry
    // from a missing provider, a local timer, or an unknown Billing response.
    var hasPersonalAccessWithExpiredAppleSubscription: Bool {
        if let account = supportGrantAccount { return expiredAppleForSupportAccount == account }
        guard configuration.mode == .appleBackend, plansOverviewState == .current,
              authoritativeEntitlementPlanFamily == "personal", let status = overview?.status,
              !isComplimentaryAccess else { return false }
        return ["apple", "app_store", "appstore", "ios"].contains(status.provider?.lowercased() ?? "")
            && status.subscriptionStatus.lowercased() == "expired"
    }

    var isActiveSubscriptionManagedOutsideApple: Bool {
        if isComplimentaryAccess {
            return false
        }
        if isActiveSubscriptionManagedByGooglePlay {
            return true
        }
        guard activeSubscriptionProvider != nil else { return false }
        return !isActiveSubscriptionManagedByApple
    }

    var expiredProductId: String? {
        if case .expired(let entitlement) = subscriptionState {
            return entitlement.productId
        }
        return nil
    }

    var modeSubtitle: String {
        switch configuration.mode {
        case .disabled:
            "Purchases are hidden in this build."
        case .storekitLocal:
            "Local StoreKit testing."
        case .appleBackend:
            "Personal unlocks unlimited workspace features."
        }
    }

    func isCurrentSubscriptionProduct(_ product: BillingProduct) -> Bool {
        guard !isComplimentaryAccess, supportGrantAccount == nil, !hasPersonalAccessWithExpiredAppleSubscription else {
            return false
        }
        return isCurrentSubscriptionProductId(product.id)
    }

    func isScheduledSubscriptionProduct(_ product: BillingProduct) -> Bool {
        isMatchingSubscriptionProduct(product.id, storedProductId: scheduledProductId, storedPlanCode: scheduledPlanCode)
    }

    func isExpiredSubscriptionProduct(_ product: BillingProduct) -> Bool {
        isMatchingSubscriptionProduct(product.id, storedProductId: expiredProductId, storedPlanCode: expiredPlanCode)
    }

    private var activePlanCode: String? {
        if let planCode = backendEntitlements?.planCode?.trimmingCharacters(in: .whitespacesAndNewlines),
           !planCode.isEmpty {
            return planCode
        }
        if case .active(let entitlement) = subscriptionState {
            return entitlement.planCode
        }
        return overview?.status?.planCode
    }

    private var expiredPlanCode: String? {
        if case .expired(let entitlement) = subscriptionState {
            return entitlement.planCode
        }
        return nil
    }

    private var scheduledPlanCode: String? {
        if case .active(let entitlement) = subscriptionState {
            return entitlement.pendingPlanCode
        }
        return overview?.status?.pendingPlanCode
    }

    private func isCurrentSubscriptionProductId(_ productId: String) -> Bool {
        if isRecentlyVerifiedSubscriptionProduct(productId) {
            return true
        }
        if hasPersonalAccess, Self.normalizedPlanFamily(productId) == "personal" {
            return true
        }
        guard hasActiveSubscription else { return false }
        return isMatchingSubscriptionProduct(productId, storedProductId: activeProductId, storedPlanCode: activePlanCode)
    }

    private func isMatchingSubscriptionProduct(_ productId: String, storedProductId: String?, storedPlanCode: String?) -> Bool {
        let normalizedProduct = Self.normalizedPlanFamily(productId)
        if let storedProductId {
            let normalizedStoredProduct = Self.normalizedPlanFamily(storedProductId)
            if productId == storedProductId || normalizedProduct == normalizedStoredProduct {
                return true
            }
        }
        if let storedPlanCode {
            let normalizedStoredPlan = Self.normalizedPlanFamily(storedPlanCode)
            if normalizedProduct == normalizedStoredPlan {
                return true
            }
        }
        return false
    }

    private func isRecentlyVerifiedSubscriptionProduct(_ productId: String) -> Bool {
        guard let recentlyVerifiedSubscriptionProductId, let expiresAt = recentlyVerifiedSubscriptionExpiresAt else {
            return false
        }
        guard expiresAt > Date() else {
            clearRecentlyVerifiedSubscriptionProduct()
            return false
        }
        return isMatchingSubscriptionProduct(
            productId,
            storedProductId: recentlyVerifiedSubscriptionProductId,
            storedPlanCode: recentlyVerifiedSubscriptionProductId
        )
    }

    private func markRecentlyVerifiedSubscriptionProduct(_ productId: String) {
        recentlyVerifiedSubscriptionProductId = productId
        recentlyVerifiedSubscriptionExpiresAt = Date(timeIntervalSinceNow: 5 * 60)
    }

    private func clearRecentlyVerifiedSubscriptionProduct() {
        recentlyVerifiedSubscriptionProductId = nil
        recentlyVerifiedSubscriptionExpiresAt = nil
    }

    private func productId(for status: BackendBillingStatus) -> String {
        if let pendingProductId = status.pendingProductId?.trimmingCharacters(in: .whitespacesAndNewlines),
           !pendingProductId.isEmpty {
            return pendingProductId
        }
        if let planCode = status.planCode?.trimmingCharacters(in: .whitespacesAndNewlines),
           !planCode.isEmpty {
            return Self.productId(forPlanCode: planCode, productIds: configuration.subscriptionProductIds)
        }
        return configuration.subscriptionProductIds.first ?? "personal_monthly"
    }

    private static func productId(forPlanCode planCode: String, productIds: [String]) -> String {
        let normalizedPlan = planCode
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .lowercased()
            .replacingOccurrences(of: "-", with: "_")
            .replacingOccurrences(of: ".", with: "_")
        if normalizedPlan.contains("year"), let yearly = productIds.first(where: { $0.lowercased().contains("year") }) {
            return yearly
        }
        if normalizedPlan.contains("month"), let monthly = productIds.first(where: { $0.lowercased().contains("month") }) {
            return monthly
        }
        if normalizedPlan.contains("personal"), let personal = productIds.first(where: { normalizedPlanFamily($0) == "personal" }) {
            return personal
        }
        return productIds.first ?? planCode
    }

    private static func normalizedPlanFamily(_ value: String) -> String {
        BillingPlanFamily.normalized(value)
    }

    private static func normalizedPlanFamilyIfPresent(_ value: String?) -> String? {
        guard let value else { return nil }
        let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        return normalizedPlanFamily(trimmed)
    }

    var diagnostics: BillingDiagnostics {
        BillingDiagnostics(
            isEnabled: configuration.isEnabled,
            mode: configuration.mode.rawValue,
            bundleIdentifier: Bundle.main.bundleIdentifier ?? "unknown",
            apiBaseURL: apiBaseURL.absoluteString,
            requestedProductIds: configuration.productIds,
            returnedProductIds: products.map(\.id),
            returnedProductCount: products.count,
            missingProductIds: missingProductIds,
            lastEvent: lastDiagnosticEvent,
            lastError: errorMessage ?? productLoadErrorMessage
        )
    }

    var missingProductIds: [String] {
        let returned = Set(products.map(\.id))
        return configuration.productIds.filter { !returned.contains($0) }
    }

    func configure(_ appConfiguration: AppConfiguration, api: (any KanbanAPIProviding)? = nil) {
        expiredAppleForSupportAccount = nil
        transactionSessionGeneration &+= 1
        hasUnconfirmedSubscriptionDelivery = false
        outstandingOwnershipIssue = nil
        transactionListener?.cancel()
        transactionListener = nil
        sandboxExpiryRefreshTask?.cancel()
        invalidateOverviewRefresh()
        let previousCoordinatorReset = transactionCoordinatorResetTask
        let transactionCoordinator = transactionCoordinator
        transactionCoordinatorResetTask = Task {
            await previousCoordinatorReset?.value
            await transactionCoordinator.clearConfiguration()
        }
        configuration = appConfiguration.billing
        apiBaseURL = appConfiguration.apiBaseURL
        self.api = api
        billingOverviewLoader = Self.makeBillingOverviewLoader(api)
        startupAccessLoader = Self.makeStartupAccessLoader(api)
        transactionCoordinatorConfigurationKey = UUID().uuidString
        service = Self.makeService(
            appConfiguration.billing,
            api: api,
            transactionCoordinator: transactionCoordinator,
            coordinatorConfigurationKey: transactionCoordinatorConfigurationKey, deployment: appConfiguration.apiBaseURL
        )
        products = []
        usageSummary = nil
        usageSummaryErrorMessage = nil
        usageSummaryDebugMessage = nil
        clearCreditPurchaseBridge()
        overviewAiCredits = nil
        aiCredits = nil
        overview = nil
        backendPlans = []
        backendEntitlements = nil
        storageUsage = nil
        localCreditBalance = 0
        statusMessage = nil
        errorMessage = nil
        accountAccessRecovery = nil
        activationIssue = nil
        creditPurchaseIssue = nil
        productLoadErrorMessage = nil
        productLoadDebugMessage = nil
        purchasingProductId = nil
        clearRecentlyVerifiedSubscriptionProduct()
        isRefreshingEntitlement = false
        lastDiagnosticEvent = "Billing configuration refreshed."
        subscriptionState = configuration.isEnabled ? .notSubscribed : .disabled
        overviewState = configuration.isEnabled ? .unresolved : .disabled
        resetWorkspaceAccessAuthorizationFingerprint()
        logDiagnostics("Configured billing. enabled=\(configuration.isEnabled) mode=\(configuration.mode.rawValue) api=\(appConfiguration.apiBaseURL.absoluteString)")
        start()
    }

    func start() {
        if AppConfiguration.independent { return }
        guard configuration.isEnabled else {
            subscriptionState = .disabled
            transactionListener?.cancel()
            transactionListener = nil
            sandboxExpiryRefreshTask?.cancel()
            sandboxExpiryRefreshTask = nil
            overviewState = .disabled
            logDiagnostics("Billing disabled; transaction listener stopped.")
            return
        }
        guard transactionListener == nil else {
            return
        }
        let productIds = configuration.subscriptionProductIds
        let entitlementId = configuration.entitlementId
        let service = service
        transactionListener = Task { [weak self] in
            for await update in service.transactionUpdates(productIds: productIds, entitlementId: entitlementId) {
                guard !Task.isCancelled else { return }
                guard let self else { return }
                switch update {
                case .subscriptionDeliveryChanged:
                    let generation = self.transactionSessionGeneration
                    let notice = await service.subscriptionDeliveryNotice()
                    guard generation == self.transactionSessionGeneration, !Task.isCancelled else { continue }
                    if self.activationIssue?.requiresOwnershipGuidance == true,
                       self.activationIssue == self.outstandingOwnershipIssue {
                        self.activationIssue = nil
                    }
                    self.outstandingOwnershipIssue = notice.ownership.map { Self.activationIssue(from: BillingServiceError.resolution($0)) }
                    if self.hasUnconfirmedSubscriptionDelivery && !notice.unconfirmed {
                        // A current plan alone is insufficient. The coordinator
                        // has now cleared its entire set of unresolved periods.
                        self.deliveryClearRevision &+= 1
                        if self.activationIssue?.isDeliveryNotice == true { self.activationIssue = nil }
                        let earlier = AppleResolutionIssue.earlier.localizedDescription
                        if self.errorMessage == earlier { self.errorMessage = nil }
                        if self.statusMessage == earlier { self.statusMessage = nil }
                    }
                    self.hasUnconfirmedSubscriptionDelivery = notice.unconfirmed
                case .confirmedDelivery(let key):
                    _ = await self.refreshAfterDelivery([key])
                case .entitlement(let entitlement):
                    if self.configuration.mode == .appleBackend {
                        if let entitlement {
                            self.apply(entitlement)
                        }
                        await self.refreshOverview(forceRefresh: true)
                    } else {
                        self.apply(entitlement)
                    }
                case .processingFailed(let failure):
                    self.handleTransactionProcessingFailure(
                        failure,
                        context: "Apple transaction update"
                    )
                }
            }
        }
        logDiagnostics("Transaction listener started for \(productIds.count) subscription products.")
    }

    func setSessionAuthenticated(_ isAuthenticated: Bool) async {
        guard await prepareSessionAuthenticated(isAuthenticated) else { return }
        _ = await recoverSessionTransactions()
    }

    /// Fast account boundary, independent of StoreKit's potentially slow enumeration.
    func prepareSessionAuthenticated(_ isAuthenticated: Bool) async -> Bool {
        transactionSessionGeneration &+= 1
        let generation = transactionSessionGeneration
        await transactionCoordinatorResetTask?.value
        guard generation == transactionSessionGeneration else { return false }
        transactionCoordinatorResetTask = nil
        guard !AppConfiguration.independent, configuration.mode == .appleBackend else { return false }
        let needsRecovery = await service.updateTransactionProcessingSession(isAuthenticated)
        return generation == transactionSessionGeneration && needsRecovery
    }

    /// Returns whether the lifecycle owner should reconcile newly fulfilled purchases.
    /// Late results must not change the replacement account's access or error state.
    func recoverSessionTransactions() async -> Bool {
        if AppConfiguration.independent { return false }
        let generation = transactionSessionGeneration
        let result = await service.recoverSessionTransactions()
        guard generation == transactionSessionGeneration, !Task.isCancelled else { return false }
        let failure = result.failureRequiringActivationRecovery
        switch failure {
        case .resolution, .purchaseAccountMismatch, nil: break
        case .some(let failure):
            handleTransactionProcessingFailure(failure, context: "Apple transaction recovery")
            return false
        }
        // A different proof can need support even though this pass delivered
        // benefits. Reconcile real deliveries, then present the unresolved issue.
        if result.processedCount > 0 {
            lastDiagnosticEvent = "Recovered \(result.processedCount) Apple transaction(s)."
            logDiagnostics(lastDiagnosticEvent)
        }
        let deliveries = result.processed.filter { !$0.isReadOnlyHistoricalAcknowledgement }
        if !deliveries.isEmpty {
            let keys = deliveries.compactMap(\.deliveryProofKey)
            if keys.count == deliveries.count { _ = await refreshAfterDelivery(Set(keys)) }
            else if failure == nil { return true } // Legacy lifecycle reconciliation.
            else { _ = await refreshBillingAfterPendingRead(session: generation) }
            guard generation == transactionSessionGeneration, !Task.isCancelled,
                  accountAccessRecovery == nil else { return false }
        }
        if let failure { handleTransactionProcessingFailure(failure, context: "Apple transaction recovery") }
        return false
    }

    // One authoritative read per acknowledged signed proof across direct purchase,
    // StoreKit updates and startup reconciliation. Distinct later deliveries cannot
    // be satisfied by a read that was already underway before they arrived.
    @discardableResult
    func refreshAfterDelivery(_ keys: Set<String>) async -> Bool {
        let generation = transactionSessionGeneration
        while !Task.isCancelled, generation == transactionSessionGeneration {
            let missing = keys.subtracting(refreshedDeliveryProofs)
            guard !missing.isEmpty else { return true }
            if let flight = deliveryRefresh {
                let success = await flight.task.value
                if missing.isSubset(of: flight.keys) { return success && generation == transactionSessionGeneration }
                continue
            }
            let task = Task { @MainActor in
                defer { if generation == transactionSessionGeneration { deliveryRefresh = nil } }
                if overviewRefreshFlight != nil { _ = await refreshOverview(forceRefresh: false) }
                let started = ContinuousClock.now
                guard !Task.isCancelled, generation == transactionSessionGeneration,
                      await refreshOverview(forceRefresh: true), generation == transactionSessionGeneration else { return false }
                lastSuccessfulDeliveryReadStart = started
                refreshedDeliveryProofs.append(contentsOf: missing)
                if refreshedDeliveryProofs.count > 256 { refreshedDeliveryProofs.removeFirst(refreshedDeliveryProofs.count - 256) }
                return true
            }
            deliveryRefresh = (missing, task)
            return await task.value
        }
        return false
    }

    private func handleTransactionProcessingFailure(
        _ failure: BillingTransactionReconciliationFailure,
        context: String
    ) {
        let error = failure.billingServiceError
        if transitionToAuthenticationRecoveryIfNeeded(error) {
            lastDiagnosticEvent = "\(context) requires account authentication."
        } else if transitionToBillingUnavailableIfNeeded(error) {
            lastDiagnosticEvent = "\(context) is waiting for Billing availability."
        } else if case .resolution(let issue) = failure {
            // A late read can time out or require a fresh explicit check. Preserve
            // actionable guidance for another purchase while that read settles.
            if issue == .retryLater, activationIssue != nil { return }
            // The same StoreKit transaction can reach the updates listener and
            // the Subscribe callback in either order. Keep the tap's result
            // and any recovery action ahead of generic delivery notices.
            if let current = subscriptionPurchaseNotice, current.isEarlierPurchaseResult || current.hasRecoveryAction {
                if issue == .pending { return }
                if case .endedPeriod(_, let reason) = issue, reason != .recoveryPeriodEnded { return }
            }
            if case .offer(let incoming) = issue, incoming.isMissedPurchase, earlierPurchaseCheckID == incoming.id {
                // A parallel listener may deliver the same ticket the user already applied.
                // The sweep's fresh result, after this marker is cleared, still surfaces normally.
                return
            }
            if case .offer(let incoming) = issue,
               let current = activationIssue?.recoveryOffer, current.supersedes(incoming) {
                return
            }
            if case .offer(let incoming) = issue, incoming.isMissedPurchase,
               let current = activationIssue?.recoveryOffer, current.isMissedPurchase,
               current.period.chain == incoming.period.chain, current.account == incoming.account,
               current.period.environment == incoming.period.environment, current.period.product == incoming.period.product,
               current.period.transaction != incoming.period.transaction {
                // Group settlement may offer many individual periods. Keep the selected
                // proof stable while the user reads its confirmation.
                return
            }
            if case .endedPeriod(let ended, _) = issue, let current = activationIssue?.recoveryOffer,
               ended.precedes(current.period, now: Date()) {
                // Still unresolved in StoreKit. Only its background banner is superseded.
                return
            }
            let next = Self.activationIssue(from: error)
            let changed = activationIssue != next
            if changed { activationIssue = next }
            if changed && (issue == .revoked || issue == .unavailable) {
                let generation = transactionSessionGeneration
                Task { [weak self] in
                    guard let self, generation == transactionSessionGeneration else { return }
                    _ = await refreshOverview(forceRefresh: true)
                }
            }
            // A background result belongs in Plans, not a new global purchase error.
        } else if failure == .purchaseAccountMismatch {
            let next = Self.activationIssue(from: error)
            if activationIssue != next { activationIssue = next }
        } else {
            activationIssue = Self.activationIssue(from: error)
            errorMessage = activationIssue?.message ?? APIError.userFacingMessage(for: error)
            lastDiagnosticEvent = "\(context) failed."
        }
        logDiagnostics("\(lastDiagnosticEvent) \(APIError.userFacingMessage(for: error))")
    }

    /// A read started before a billing event may describe the previous balance or plan,
    /// even when it was forced. Only join it to drain it, not as evidence for this event.
    private func refreshBillingAfterPendingRead(session: UInt) async -> Bool {
        if overviewRefreshFlight != nil { _ = await refreshOverview(forceRefresh: false) }
        guard session == transactionSessionGeneration, !Task.isCancelled else { return false }
        return await refreshOverview(forceRefresh: true)
    }

    /// A lagging overview can still contain the same elapsed deadline. Reopening
    /// Plans is not another expiry; ordinary foreground/manual refreshes still run.
    func refreshAtIncludedCreditExpiry(_ expiry: Date) async {
        guard expiry <= Date(), overview?.aiCredits?.nextIncludedCreditExpiryAt == expiry,
              checkedIncludedCreditExpiry != expiry else { return }
        let session = transactionSessionGeneration
        checkedIncludedCreditExpiry = expiry
        let success = configuration.mode == .appleBackend
            ? await refreshBillingAfterPendingRead(session: session)
            : await refreshAccountBilling(forceRefresh: true)
        if !success, session == transactionSessionGeneration, checkedIncludedCreditExpiry == expiry {
            checkedIncludedCreditExpiry = nil
        }
    }

    /// A catalog lookup is read-only, but don't start it while Plans is gated.
    func productCatalogLoadKey(for access: HostedWorkspaceAccessResolution.Presentation) -> UInt? {
        guard configuration.isEnabled, overviewState == .current else { return nil }
        switch access {
        case .available, .subscriptionRequired: return transactionSessionGeneration
        default: return nil
        }
    }

    func loadProducts() async {
        if AppConfiguration.independent { return }
        guard configuration.isEnabled else {
            products = []
            usageSummary = nil
            usageSummaryErrorMessage = nil
            clearCreditPurchaseBridge()
            overviewAiCredits = nil
            aiCredits = nil
            subscriptionState = .disabled
            overviewState = .disabled
            lastDiagnosticEvent = "Skipped product load because billing is disabled."
            logDiagnostics(lastDiagnosticEvent)
            return
        }
        if let productLoadFlight { await productLoadFlight.value; return }
        let generation = transactionSessionGeneration
        productCatalogState = .loading
        let flight = Task { await self.fetchProductCatalog(generation: generation) }
        productLoadFlight = flight
        await flight.value
    }

    private func fetchProductCatalog(generation: UInt) async {
        guard generation == transactionSessionGeneration else { return }
        defer { if generation == transactionSessionGeneration { productLoadFlight = nil } }
        logDiagnostics("Loading StoreKit products. requested=\(configuration.productIds.joined(separator: ","))")
        do {
            let fetched = try await service.loadProducts(productIds: configuration.productIds)
            guard generation == transactionSessionGeneration else { return }
            products = fetched
            productCatalogState = .loaded
            if products.isEmpty {
                productLoadDebugMessage = "Requested: \(configuration.productIds.joined(separator: ", "))"
                lastDiagnosticEvent = "StoreKit returned 0 products."
            } else {
                let missing = missingProductIds
                productLoadDebugMessage = missing.isEmpty
                    ? nil
                    : "Missing from StoreKit: \(missing.joined(separator: ", "))"
                lastDiagnosticEvent = missing.isEmpty
                    ? "StoreKit returned \(products.count) products: \(products.map(\.id).joined(separator: ", "))."
                    : "StoreKit returned \(products.count) products; missing \(missing.joined(separator: ", "))."
            }
            productLoadErrorMessage = nil
            logDiagnostics(lastDiagnosticEvent)
        } catch {
            guard generation == transactionSessionGeneration else { return }
            productCatalogState = .failed
            productLoadErrorMessage = APIError.userFacingMessage(for: error)
            lastDiagnosticEvent = "StoreKit product load failed."
            logDiagnostics("Product load error: \(APIError.userFacingMessage(for: error))")
        }
    }

    /// Reconciles the AI ledger after Kanban has already authorized and completed
    /// a message. Balance reconciliation must not put every hosted surface back
    /// into the global checking state. Incompatible legacy summaries fall back
    /// to a forced canonical overview within the same generation-guarded flight.
    @discardableResult
    func reconcileAIUsageAfterAuthorizedResponse() async -> Bool {
        guard configuration.isEnabled else { return true }

        if configuration.mode == .appleBackend {
            // A message that was already authorized may finish while some
            // other lifecycle owner is refreshing the authoritative overview.
            // Join that existing flight, then perform the balance-only read so
            // a snapshot requested before the charge cannot leave credits stale.
            if overviewState == .refreshing, overviewRefreshFlight != nil {
                guard await refreshOverview(forceRefresh: false) else {
                    return false
                }
            }
            guard overviewState == .current, aiAccess == .allowed else {
                lastDiagnosticEvent = "Skipped AI usage reconciliation because an authoritative access check owns Billing state."
                logDiagnostics(lastDiagnosticEvent)
                return false
            }
        }

        return await refreshUsageSummary()
    }

    @discardableResult
    func refreshUsageSummary() async -> Bool {
        guard configuration.isEnabled else {
            invalidateUsageSummaryRefresh()
            usageSummary = nil
            clearCreditPurchaseBridge()
            overviewAiCredits = nil
            aiCredits = nil
            return true
        }
        guard let api else {
            return false
        }

        usageSummaryRequestedRevision &+= 1
        let requestedRevision = usageSummaryRequestedRevision

        while usageSummaryCompletedRevision < requestedRevision {
            let flight: BillingUsageSummaryRefreshFlight
            if let activeFlight = usageSummaryRefreshFlight,
               activeFlight.generation == usageSummaryRefreshGeneration {
                flight = activeFlight
            } else {
                let id = UUID()
                let generation = usageSummaryRefreshGeneration
                let flightRevision = usageSummaryRequestedRevision
                let task: Task<Result<BillingUsageRefreshSnapshot, any Error>, Never> = Task {
                    do {
                        let summary = try await api.getBillingUsageSummary(meterCode: "ai_credits")
                        try Task.checkCancellation()
                        guard generation == self.usageSummaryRefreshGeneration else {
                            throw CancellationError()
                        }
                        var canonicalOverview: BillingOverview?
                        if self.configuration.mode == .appleBackend,
                           self.overviewAiCredits != nil,
                           self.normalizedCreditsCompatibleWithCurrentSnapshot(from: summary) == nil {
                            // Do not loosen the legacy ledger guards or silently
                            // report success while retaining a pre-charge balance.
                            guard let loader = self.billingOverviewLoader else {
                                throw APIError.requestFailed(503, "Credit balance could not be refreshed.")
                            }
                            canonicalOverview = try await loader(true)
                            try Task.checkCancellation()
                        }
                        return .success(BillingUsageRefreshSnapshot(
                            summary: summary, canonicalOverview: canonicalOverview
                        ))
                    } catch {
                        return .failure(error)
                    }
                }
                flight = BillingUsageSummaryRefreshFlight(
                    id: id,
                    generation: generation,
                    requestRevision: flightRevision,
                    task: task
                )
                usageSummaryRefreshFlight = flight
                isUsageSummaryLoading = true
                updateUsageLoadingState()
            }

            let result = await flight.task.value
            guard flight.generation == usageSummaryRefreshGeneration else {
                return false
            }

            var shouldRefreshAuthoritativeOverview = false
            if usageSummaryRefreshFlight?.id == flight.id {
                usageSummaryRefreshFlight = nil
                isUsageSummaryLoading = false
                updateUsageLoadingState()

                switch result {
                case .success(let snapshot):
                    if configuration.mode == .appleBackend,
                       (overviewState != .current || aiAccess != .allowed) {
                        // End the entire balance-only generation, not just the
                        // owning flight. Other callers may be awaiting this
                        // same result and must not start a trailing request
                        // after authoritative access has changed.
                        invalidateUsageSummaryRefresh()
                        lastDiagnosticEvent = "Discarded AI usage reconciliation because authoritative access changed."
                        logDiagnostics(lastDiagnosticEvent)
                        return false
                    }
                    if let canonicalOverview = snapshot.canonicalOverview {
                        // Apply authoritative access changes if present, without
                        // an intermediate global checking state. Account resets
                        // and newer overview flights invalidate this generation.
                        applyOverviewSnapshot(canonicalOverview)
                    } else {
                        applyUsageSummarySnapshot(snapshot.summary)
                    }
                    usageSummaryCompletedRevision = max(
                        usageSummaryCompletedRevision,
                        flight.requestRevision
                    )
                case .failure(let error):
                    shouldRefreshAuthoritativeOverview = recordUsageSummaryFailure(error)
                }
            }

            if case .failure = result {
                if shouldRefreshAuthoritativeOverview {
                    return await refreshOverview(forceRefresh: true)
                }
                return false
            }
        }

        return true
    }

    static func usageSummaryDisplayMessage(for error: any Error) -> String {
        if let apiError = error as? APIError {
            switch apiError {
            case .backendUnavailable, .wrongBackend:
                return "Kanban is temporarily unavailable. Try again in a moment."
            case .requestFailed:
                if apiError.displayMessage == APIError.backendUnavailableMessage
                    || apiError.displayMessage == APIError.wrongBackendMessage {
                    return "Kanban is temporarily unavailable. Try again in a moment."
                }
            case .invalidURL:
                break
            }
        }

        let message = APIError.userFacingMessage(for: error)
        if message == APIError.backendUnavailableMessage || message == APIError.wrongBackendMessage {
            return "Kanban is temporarily unavailable. Try again in a moment."
        }
        return message
    }

    private func applyUsageSummarySnapshot(_ summary: BillingUsageSummary) {
        usageSummary = summary
        usageSummaryErrorMessage = nil
        usageSummaryDebugMessage = nil

        if let normalizedCredits = normalizedCreditsCompatibleWithCurrentSnapshot(from: summary) {
            reconcileCreditPurchaseBridge(with: normalizedCredits)
            overviewAiCredits = normalizedCredits
            aiCredits = optimisticAiCredits(from: overviewAiCredits)
            lastDiagnosticEvent = "AI credit usage summary refreshed and normalized balance reconciled."
        } else {
            // `billing/overview.aiCredits` normalizes ledger details that older
            // usage-summary responses can overcount. Keep that canonical model
            // unless the newer ledger response proves it is structurally and
            // monotonically compatible. With no normalized model, the public
            // `usageSummary` remains the existing fallback.
            lastDiagnosticEvent = overviewAiCredits == nil
                ? "AI credit usage summary refreshed."
                : "AI credit usage summary refreshed; retained the normalized overview balance."
        }
        logDiagnostics(lastDiagnosticEvent)
    }

    private func normalizedCreditsCompatibleWithCurrentSnapshot(
        from summary: BillingUsageSummary
    ) -> BillingAiCredits? {
        guard configuration.mode == .appleBackend,
              let current = overviewAiCredits,
              summary.meterCode.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() == "ai_credits",
              let breakdown = summary.breakdown,
              summary.granted >= 0,
              summary.used >= 0,
              summary.reserved >= 0,
              summary.remaining >= 0
        else {
            return nil
        }

        let expectedAccountId = backendEntitlements?.accountId
            ?? overview?.status?.accountId
        if !summary.accountId.isEmpty,
           let expectedAccountId,
           !expectedAccountId.isEmpty,
           summary.accountId.caseInsensitiveCompare(expectedAccountId) != .orderedSame {
            return nil
        }

        let expectedProductCode = backendEntitlements?.productCode
            ?? overview?.status?.productCode
        if !summary.productCode.isEmpty,
           let expectedProductCode,
           !expectedProductCode.isEmpty,
           summary.productCode.caseInsensitiveCompare(expectedProductCode) != .orderedSame {
            return nil
        }

        let buckets = [
            breakdown.monthlyIncluded,
            breakdown.purchasedTopUp,
            breakdown.promo,
            breakdown.adminGrant,
            breakdown.other
        ]
        guard (buckets + [breakdown.totalActive]).allSatisfy({ bucket in
            bucket.originalAmount >= 0
                && bucket.remainingAmount >= 0
                && bucket.remainingAmount <= bucket.originalAmount
                && bucket.grantCount >= 0
        }) else {
            return nil
        }

        let currentIncluded = breakdown.currentPeriodIncluded
            ?? (current.rolloverEnabled ? nil : breakdown.monthlyIncluded)
        guard let currentIncluded,
              let bucketOriginalTotal = sumWithoutOverflow(buckets.map(\.originalAmount)),
              let bucketRemainingTotal = sumWithoutOverflow(buckets.map(\.remainingAmount)),
              currentIncluded.originalAmount == max(current.currentPeriodIncludedGranted, current.monthlyIncludedAmount),
              bucketOriginalTotal == breakdown.totalActive.originalAmount,
              bucketRemainingTotal == breakdown.totalActive.remainingAmount,
              breakdown.totalActive.remainingAmount == summary.remaining
        else {
            return nil
        }

        let bonusRemaining = breakdown.promo.remainingAmount
        let otherRemaining = breakdown.adminGrant.remainingAmount
            + breakdown.other.remainingAmount
        let rolledOverRemaining = breakdown.rolledOverIncluded?.remainingAmount
            ?? max(0, breakdown.monthlyIncluded.remainingAmount - currentIncluded.remainingAmount)
        let candidate = BillingAiCredits(
            aiEnabled: current.aiEnabled,
            monthlyIncludedAmount: current.monthlyIncludedAmount,
            monthlyIncludedRemaining: currentIncluded.remainingAmount,
            purchasedRemaining: breakdown.purchasedTopUp.remainingAmount,
            bonusRemaining: bonusRemaining,
            otherRemaining: otherRemaining,
            used: summary.used,
            reserved: summary.reserved,
            totalRemaining: summary.remaining,
            refreshesAt: summary.periodEnd ?? current.refreshesAt,
            currentPeriodIncludedGranted: currentIncluded.originalAmount,
            rolledOverIncludedRemaining: rolledOverRemaining,
            totalIncludedRemaining: breakdown.monthlyIncluded.remainingAmount,
            nextIncludedGrantAt: summary.periodEnd ?? current.nextIncludedGrantAt,
            rolloverEnabled: current.rolloverEnabled,
            nextIncludedCreditExpiryAt: current.nextIncludedCreditExpiryAt
        )

        guard candidate.used >= current.used,
              candidate.bonusRemaining <= current.bonusRemaining,
              candidate.otherRemaining <= current.otherRemaining
        else {
            return nil
        }

        if pendingCreditPurchaseDelta == 0 {
            guard candidate.purchasedRemaining <= current.purchasedRemaining,
                  candidate.totalRemaining <= current.totalRemaining else {
                return nil
            }
        }

        return candidate
    }

    private func sumWithoutOverflow(_ values: [Int]) -> Int? {
        var total = 0
        for value in values {
            let (next, overflowed) = total.addingReportingOverflow(value)
            guard !overflowed else { return nil }
            total = next
        }
        return total
    }

    /// Returns whether a current backend-mode overview should be revalidated.
    @discardableResult
    private func recordUsageSummaryFailure(_ error: any Error) -> Bool {
        if transitionToAuthenticationRecoveryIfNeeded(error) {
            usageSummaryErrorMessage = nil
            usageSummaryDebugMessage = nil
            lastDiagnosticEvent = "AI credit usage reconciliation requires account authentication."
            logDiagnostics(lastDiagnosticEvent)
            return false
        }
        if transitionToBillingUnavailableIfNeeded(error) {
            usageSummaryErrorMessage = nil
            usageSummaryDebugMessage = nil
            lastDiagnosticEvent = "AI credit usage reconciliation found Billing unavailable."
            logDiagnostics(lastDiagnosticEvent)
            return false
        }

        if configuration.mode == .storekitLocal {
            usageSummary = nil
            clearCreditPurchaseBridge()
            overviewAiCredits = nil
            aiCredits = nil
        }
        if error is DecodingError {
            usageSummaryErrorMessage = "Credit balance could not be read from this backend version."
            usageSummaryDebugMessage = APIError.userFacingMessage(for: error)
        } else {
            usageSummaryErrorMessage = Self.usageSummaryDisplayMessage(for: error)
            usageSummaryDebugMessage = (error as? APIError)?.debugBody
        }
        lastDiagnosticEvent = "AI credit usage summary refresh failed."
        logDiagnostics("Usage summary error: \(APIError.userFacingMessage(for: error))")

        guard configuration.mode == .appleBackend,
              let apiError = error as? APIError,
              apiError.statusCode == 402 else {
            return false
        }
        return true
    }

    func refreshEntitlement(forceRefresh: Bool = false) async {
        if AppConfiguration.independent { _ = await refreshOverview(forceRefresh: forceRefresh); return }
        guard configuration.isEnabled else {
            subscriptionState = .disabled
            overviewState = .disabled
            return
        }
        isRefreshingEntitlement = true
        defer { isRefreshingEntitlement = false }
        do {
            let entitlement = try await service.currentEntitlement(
                productIds: configuration.subscriptionProductIds,
                entitlementId: configuration.entitlementId,
                forceRefresh: forceRefresh
            )
            apply(entitlement)
            if configuration.mode == .storekitLocal {
                overviewState = .current
            } else {
                _ = await refreshOverview(forceRefresh: true)
            }
            lastDiagnosticEvent = "Entitlement refreshed: \(statusTitle())."
            logDiagnostics(lastDiagnosticEvent)
        } catch {
            if configuration.mode == .appleBackend {
                if transitionToAuthenticationRecoveryIfNeeded(error)
                    || transitionToBillingUnavailableIfNeeded(error) {
                    lastDiagnosticEvent = "Entitlement refresh could not verify backend Billing."
                    logDiagnostics("Entitlement refresh error: \(APIError.userFacingMessage(for: error))")
                    return
                }
                guard accountAccessRecovery == nil else {
                    overviewState = .unresolved
                    return
                }
                let issue = Self.overviewAvailabilityIssue(for: error)
                overviewState = .unavailable(issue)
                publishWorkspaceAccessAuthorization(.unavailable)
                errorMessage = issue.message
                clearRecentlyVerifiedSubscriptionProduct()
                lastDiagnosticEvent = "Entitlement refresh failed because Billing is unavailable."
                logDiagnostics("Entitlement refresh error: \(APIError.userFacingMessage(for: error))")
                return
            }
            recordBillingError(error)
            if configuration.mode == .storekitLocal {
                if Self.accountAccessRecovery(from: error) != nil {
                    overviewState = .unresolved
                    resetWorkspaceAccessAuthorizationFingerprint()
                } else {
                    overviewState = .unavailable(Self.overviewAvailabilityIssue(for: error))
                    publishWorkspaceAccessAuthorization(.unavailable)
                }
            }
            lastDiagnosticEvent = "Entitlement refresh failed."
            logDiagnostics("Entitlement refresh error: \(APIError.userFacingMessage(for: error))")
        }
    }

    /// Called once by the shared authenticated-session lifecycle. Only a forced,
    /// positive gate can release workspace discovery before the first overview.
    /// No paid feature, plan, balance or specific workspace is granted here.
    func resolveStartupAccess() async {
        guard configuration.isEnabled, configuration.mode == .appleBackend,
              overviewState == .unresolved, accountAccessRecovery == nil,
              let startupAccessLoader, billingOverviewLoader != nil else {
            await refreshAccountBilling(forceRefresh: true)
            return
        }
        let request = UUID()
        startupRequest = request
        defer { if startupRequest == request { startupRequest = nil } }
        do {
            let decision = try await startupAccessLoader()
            guard startupRequest == request, accountAccessRecovery == nil else { return }
            try Task.checkCancellation()
            // Older servers and disabled gateways keep the existing full check.
            guard let decision else {
                await refreshAccountBilling(forceRefresh: true)
                return
            }
            guard decision.workspaceAccess else {
                recordStartupDenial()
                return
            }
            guard decision.billingEnabled else {
                await refreshAccountBilling(forceRefresh: true)
                return
            }
            startupWorkspaceAccess = .allowed
            publishWorkspaceAccessAuthorization(.allowed)
            // Populate plan and credit UI in parallel with authorized discovery.
            // Do not force a second entitlement invalidation after the forced gate.
            // A foreground or purchase refresh still uses the normal forced path.
            let generation = overviewRefreshGeneration
            Task { @MainActor [weak self] in
                guard let self, generation == self.overviewRefreshGeneration,
                      self.startupWorkspaceAccess == .allowed else { return }
                await self.refreshOverview(forceRefresh: false)
            }
        } catch {
            guard startupRequest == request, accountAccessRecovery == nil else { return }
            if let failure = error as? APIError,
               case .subscriptionRequired = failure.workspaceAccessDenial {
                recordStartupDenial()
            } else {
                recordOverviewFailure(error)
            }
        }
    }

    private func recordStartupDenial() {
        startupWorkspaceAccess = .requiresPersonal
        publishWorkspaceAccessAuthorization(.requiresPersonal)
    }

    @discardableResult
    func refreshOverview(forceRefresh: Bool = false) async -> Bool {
        startupRequest = nil
        guard configuration.isEnabled else {
            invalidateOverviewRefresh()
            overview = nil
            backendPlans = []
            backendEntitlements = nil
            storageUsage = nil
            clearCreditPurchaseBridge()
            overviewAiCredits = nil
            aiCredits = nil
            subscriptionState = .disabled
            overviewState = .disabled
            return true
        }
        guard configuration.mode == .appleBackend else {
            return overviewState == .current
        }
        guard accountAccessRecovery == nil else {
            overviewState = .unresolved
            resetWorkspaceAccessAuthorizationFingerprint()
            return false
        }
        guard let billingOverviewLoader else {
            let issue = Self.genericOverviewAvailabilityIssue
            overviewState = .unavailable(issue)
            publishWorkspaceAccessAuthorization(.unavailable)
            errorMessage = issue.message
            lastDiagnosticEvent = "Billing overview refresh unavailable because no API session is configured."
            logDiagnostics(lastDiagnosticEvent)
            return false
        }

        let flight: BillingOverviewRefreshFlight
        if let activeFlight = overviewRefreshFlight,
           activeFlight.generation == overviewRefreshGeneration {
            flight = activeFlight
            if forceRefresh, !activeFlight.forceRefresh {
                pendingForcedOverviewRefreshGeneration = activeFlight.generation
            }
        } else {
            // A full overview supersedes any balance-only read and is the sole
            // authority for access plus the next normalized credit baseline.
            invalidateUsageSummaryRefresh()
            let id = UUID()
            let generation = overviewRefreshGeneration
            let task: Task<Result<BillingOverview, any Error>, Never> = Task {
                do {
                    return Result.success(try await billingOverviewLoader(forceRefresh))
                } catch {
                    return Result.failure(error)
                }
            }
            flight = BillingOverviewRefreshFlight(
                id: id,
                generation: generation,
                forceRefresh: forceRefresh,
                previousState: overviewState,
                previousErrorMessage: errorMessage,
                task: task
            )
            overviewRefreshFlight = flight
            overviewState = .refreshing
            errorMessage = nil
            isRefreshingEntitlement = true
            isOverviewLoadingUsage = true
            updateUsageLoadingState()
        }

        let result = await flight.task.value
        guard flight.generation == overviewRefreshGeneration else {
            return false
        }

        if overviewRefreshFlight?.id == flight.id {
            overviewRefreshFlight = nil
            startupWorkspaceAccess = nil
            isRefreshingEntitlement = false
            isOverviewLoadingUsage = false
            updateUsageLoadingState()
            switch result {
            case .success(let overview):
                applyOverviewSnapshot(overview)
            case .failure(let error):
                if Self.isOverviewCancellation(error) {
                    // A canceled read conveys no new authority or outage. Only
                    // this account generation's owning flight may restore its
                    // prior state; genuine failures still fail closed below.
                    overviewState = flight.previousState
                    errorMessage = flight.previousErrorMessage
                    if overviewState == .unresolved, errorMessage == nil {
                        // With no verified snapshot, access stays unknown. Offer
                        // the existing account-check retry instead of leaving
                        // the cold-start shell indefinitely on a busy spinner.
                        errorMessage = "The account check was interrupted. Try again."
                    }
                } else {
                    recordOverviewFailure(error)
                }
            }
        }

        if !flight.forceRefresh,
           pendingForcedOverviewRefreshGeneration == flight.generation {
            return await refreshOverview(forceRefresh: true)
        }
        if flight.forceRefresh,
           pendingForcedOverviewRefreshGeneration == flight.generation {
            pendingForcedOverviewRefreshGeneration = nil
        }

        switch result {
        case .success:
            lastDiagnosticEvent = "Billing overview refreshed: \(statusTitle())."
            logDiagnostics(lastDiagnosticEvent)
            return overviewState == .current
        case .failure(let error):
            if Self.isOverviewCancellation(error) {
                lastDiagnosticEvent = "Billing overview refresh cancelled; prior account state retained."
                logDiagnostics(lastDiagnosticEvent)
                return false
            }
            lastDiagnosticEvent = "Billing overview refresh failed."
            logDiagnostics("Billing overview error: \(APIError.userFacingMessage(for: error))")
            return false
        }
    }

    func retryActivation() async {
        guard !AppConfiguration.independent else { return }
        let generation = transactionSessionGeneration
        guard configuration.isEnabled else {
            subscriptionState = .disabled
            return
        }
        guard !isPerformingStoreKitOperation else { return }
        isRetryingActivation = true
        defer { isRetryingActivation = false }
        statusMessage = nil
        errorMessage = nil
        logDiagnostics("Retrying Apple purchase activation.")
        do {
            let check = try await service.checkPurchaseStatus(
                productIds: configuration.subscriptionProductIds,
                entitlementId: configuration.entitlementId
            )
            let entitlement = check.entitlement
            guard generation == transactionSessionGeneration else { return }
            apply(entitlement)
            let didResolveOverview = await refreshBillingAfterPendingRead(session: generation)
            guard generation == transactionSessionGeneration else { return }
            if configuration.mode == .appleBackend, !didResolveOverview {
                activationIssue = nil
                statusMessage = nil
                lastDiagnosticEvent = "Activation retry is waiting for billing availability."
                logDiagnostics(lastDiagnosticEvent)
                return
            }
            if check.hasDeferredHistory {
                showDeferredHistory()
            } else if check.finishedEarlierPurchase {
                activationIssue = nil
                statusMessage = BillingStatusCheck.historicalMessage
            } else if subscriptionState.isActive {
                activationIssue = nil
                statusMessage = "Personal is active."
            } else if entitlement != nil {
                activationIssue = nil
                statusMessage = "Renew to continue Personal."
            } else {
                activationIssue = nil
                statusMessage = "No active Personal purchase was found."
            }
            lastDiagnosticEvent = "Activation retry finished: \(statusTitle())."
            logDiagnostics(lastDiagnosticEvent)
        } catch {
            guard generation == transactionSessionGeneration else { return }
            if transitionToAuthenticationRecoveryIfNeeded(error) {
                lastDiagnosticEvent = "Activation retry failed because account authentication is unavailable."
                logDiagnostics("Activation retry error: \(APIError.userFacingMessage(for: error))")
                return
            }
            if transitionToBillingUnavailableIfNeeded(error) {
                lastDiagnosticEvent = "Activation retry failed because Billing is unavailable."
                logDiagnostics("Activation retry error: \(APIError.userFacingMessage(for: error))")
                return
            }
            // A status check can deliver one transaction and report a different
            // unresolved transaction in the same pass. Read the resulting plan
            // and balance without treating them as delivery of the unresolved one.
            if (error as? BillingServiceError)?.isTransactionResolutionIssue == true, configuration.mode == .appleBackend {
                _ = await refreshBillingAfterPendingRead(session: generation)
                guard generation == transactionSessionGeneration, !Task.isCancelled, accountAccessRecovery == nil else { return }
            }
            activationIssue = Self.activationIssue(from: error)
            errorMessage = activationIssue?.message ?? APIError.userFacingMessage(for: error)
            lastDiagnosticEvent = "Activation retry failed."
            logDiagnostics("Activation retry error: \(APIError.userFacingMessage(for: error))")
        }
    }

    func refreshAll(forceRefresh: Bool = true) async {
        start()
        if configuration.mode == .appleBackend {
            guard await refreshOverview(forceRefresh: forceRefresh) else {
                return
            }
            await loadProducts()
        } else {
            await loadProducts()
            await refreshEntitlement(forceRefresh: forceRefresh)
            await refreshUsageSummary()
        }
    }

    @discardableResult
    func refreshAccountBilling(forceRefresh: Bool = true) async -> Bool {
        guard configuration.isEnabled else {
            subscriptionState = .disabled
            overviewState = .disabled
            usageSummary = nil
            clearCreditPurchaseBridge()
            overviewAiCredits = nil
            aiCredits = nil
            return true
        }
        if configuration.mode == .appleBackend {
            return await refreshOverview(forceRefresh: forceRefresh)
        } else {
            await refreshEntitlement(forceRefresh: forceRefresh)
            return true
        }
    }

    func resetAccountBillingSnapshot() {
        expiredAppleForSupportAccount = nil
        hasUnconfirmedSubscriptionDelivery = false
        outstandingOwnershipIssue = nil
        transactionSessionGeneration &+= 1
        invalidateOverviewRefresh()
        usageSummary = nil
        usageSummaryErrorMessage = nil
        usageSummaryDebugMessage = nil
        clearCreditPurchaseBridge()
        overviewAiCredits = nil
        aiCredits = nil
        overview = nil
        backendPlans = []
        backendEntitlements = nil
        storageUsage = nil
        statusMessage = nil
        errorMessage = nil
        accountAccessRecovery = nil
        activationIssue = nil
        creditPurchaseIssue = nil
        creditPurchaseSuccessEvent = nil
        clearRecentlyVerifiedSubscriptionProduct()
        isRefreshingEntitlement = false
        subscriptionState = configuration.isEnabled ? .notSubscribed : .disabled
        overviewState = configuration.isEnabled ? .unresolved : .disabled
        resetWorkspaceAccessAuthorizationFingerprint()
        lastDiagnosticEvent = "Billing account snapshot reset."
        logDiagnostics(lastDiagnosticEvent)
    }

    func refreshAfterBillingPortalReturn() async {
        guard !AppConfiguration.independent else { return }
        guard configuration.isEnabled else {
            subscriptionState = .disabled
            return
        }
        statusMessage = nil
        errorMessage = nil
        let previousState = subscriptionState
        if configuration.mode == .appleBackend {
            await refreshOverview(forceRefresh: true)
        } else {
            await refreshEntitlement(forceRefresh: true)
            await refreshUsageSummary()
        }
        if overviewState == .current, errorMessage == nil, previousState == subscriptionState {
            statusMessage = "Billing changes may take a moment to appear."
        }
        lastDiagnosticEvent = "Billing refreshed after portal return."
        logDiagnostics(lastDiagnosticEvent)
    }

    func purchase(_ product: BillingProduct, onCreditRegionDenial: ((AiAvailability) -> Void)? = nil) async {
        if AppConfiguration.independent { return }
        guard configuration.isEnabled else {
            subscriptionState = .disabled
            return
        }
        guard !isPerformingStoreKitOperation else { return }
        let sessionGeneration = transactionSessionGeneration
        let isCreditPurchase = product.kind == .creditPack
            || configuration.creditProductIds.contains(product.id)
        purchasingProductId = product.id
        statusMessage = nil
        errorMessage = nil
        // A status preflight or unrelated credit purchase does not settle a link offer.
        if !isCreditPurchase, activationIssue?.recoveryOffer == nil, activationIssue?.requiresOwnershipGuidance != true { activationIssue = nil }
        if isCreditPurchase {
            creditPurchaseIssue = nil
        }
        creditPurchaseSuccessEvent = nil
        logDiagnostics("Starting purchase for \(product.id).")
        defer { purchasingProductId = nil }

        if configuration.mode == .appleBackend,
           overviewState != .current {
            logDiagnostics("Purchase is waiting for a current Billing overview.")
            guard await refreshOverview(forceRefresh: false) else {
                lastDiagnosticEvent = "Purchase did not start because Billing could not be verified."
                logDiagnostics(lastDiagnosticEvent)
                return
            }
        }

        if isCreditPurchase,
           configuration.mode == .appleBackend,
           aiAccess != .allowed {
            statusMessage = nil
            return
        }
        if !isCreditPurchase, let account = supportGrantAccount {
            let purchaseCheck = supportStatusRevision &+ 1
            await refreshSupportGrantAppleStatus()
            guard sessionGeneration == transactionSessionGeneration, !Task.isCancelled,
                  supportGrantAccount == account, supportStatusRevision == purchaseCheck else { return }
        }
        guard isCreditPurchase || canStartSubscriptionPurchase else {
            if isComplimentaryAccess {
                statusMessage = "Personal is active through complimentary review access. No App Store subscription purchase is needed."
            } else if isActiveSubscriptionManagedByGooglePlay {
                statusMessage = "Your subscription is managed by Google Play. Manage or cancel it there before choosing another subscription."
            } else {
                statusMessage = "Manage your current subscription before choosing another plan."
            }
            return
        }

        do {
            let service = service
            if isCreditPurchase {
                let outcome = try await service.purchaseCreditPack(productId: product.id)
                guard sessionGeneration == transactionSessionGeneration else { return }
                if let key = outcome.deliveryProofKey {
                    let current = await refreshAfterDelivery([key])
                    guard sessionGeneration == transactionSessionGeneration else { return }
                    if current {
                        statusMessage = "Purchase verified. Your credit balance is up to date."
                        creditPurchaseSuccessEvent = BillingCreditPurchaseSuccessEvent(message: "Credits added")
                    }
                    return
                }
                let purchasedCredits = max(outcome.credits, product.creditAmount ?? 0)
                if configuration.mode == .storekitLocal {
                    localCreditBalance += purchasedCredits
                }
                bridgeVerifiedCreditPurchase(credits: purchasedCredits)
                let immediateReconciliationSucceeded = await refreshOverview(forceRefresh: true)
                if configuration.mode != .appleBackend || immediateReconciliationSucceeded {
                    scheduleCreditPurchaseReconciliation()
                }
                statusMessage = "Added \(purchasedCredits) AI credits."
                creditPurchaseSuccessEvent = BillingCreditPurchaseSuccessEvent(message: "Credits added")
                lastDiagnosticEvent = "Credit pack purchase finished for \(product.id)."
                logDiagnostics(lastDiagnosticEvent)
                return
            }

            let entitlementId = configuration.entitlementId
            let outcome = try await service.purchase(productId: product.id, entitlementId: entitlementId)
            guard sessionGeneration == transactionSessionGeneration else { return }
            switch outcome {
            #if DEBUG && STAGING && !BOARDS_COMMUNITY
            case .declinedSandboxTest:
                statusMessage = "An earlier Sandbox test was declined. No new subscription was started."
            #endif
            case .finishedEarlierPurchase:
                // Acknowledging the prior owner's delivery does not grant this account anything.
                _ = await refreshOverview(forceRefresh: true)
                guard sessionGeneration == transactionSessionGeneration else { return }
                statusMessage = BillingStatusCheck.historicalMessage
            case .refreshCanonical(let earlier, let key):
                let current = await refreshAfterDelivery([key])
                guard sessionGeneration == transactionSessionGeneration else { return }
                if current {
                    statusMessage = earlier ? "An earlier subscription was confirmed. No new period was started." :
                        (subscriptionState.isActive ? "Personal is active." : "Purchase verified. Your plan is up to date.")
                }
            case .purchased(let entitlement, let entitlementActive):
                // Only an explicit active acknowledgement or a local StoreKit
                // entitlement can mark a product current while Billing refreshes.
                if entitlementActive ?? (entitlement != nil) {
                    markRecentlyVerifiedSubscriptionProduct(product.id)
                    if let entitlement {
                        apply(entitlement)
                    }
                } else {
                    clearRecentlyVerifiedSubscriptionProduct()
                }
                let refreshed = await refreshOverview(forceRefresh: true)
                guard sessionGeneration == transactionSessionGeneration else { return }
                if !refreshed, entitlementActive == nil, entitlement == nil {
                    statusMessage = "Purchase verified. Refresh your plan to check your subscription."
                } else if scheduledProductId == product.id {
                    statusMessage = "Plan change scheduled."
                } else {
                    statusMessage = isCurrentSubscriptionProduct(product)
                        ? "Personal is active."
                        : "The Personal purchase was verified, but it is not currently active."
                }
                lastDiagnosticEvent = "Purchase finished for \(product.id): purchased."
            case .userCancelled:
                clearRecentlyVerifiedSubscriptionProduct()
                statusMessage = "Purchase cancelled."
                lastDiagnosticEvent = "Purchase cancelled for \(product.id)."
            case .pending:
                clearRecentlyVerifiedSubscriptionProduct()
                subscriptionState = .pending
                statusMessage = "Purchase is pending approval."
                lastDiagnosticEvent = "Purchase pending for \(product.id)."
            }
            logDiagnostics(lastDiagnosticEvent)
        } catch let rejection as AiRegionUnavailableError where isCreditPurchase {
            // StoreKit was never opened. This is not a failed transaction or a
            // subscription activation issue, and it must not change entitlements.
            guard sessionGeneration == transactionSessionGeneration else { return }
            if let onCreditRegionDenial {
                onCreditRegionDenial(rejection.availability)
            } else {
                statusMessage = rejection.availability.message
            }
        } catch {
            guard sessionGeneration == transactionSessionGeneration else { return }
            if case BillingServiceError.resolution(let issue) = error, issue == .unavailable || issue == .revoked {
                _ = await refreshOverview(forceRefresh: true)
                guard sessionGeneration == transactionSessionGeneration else { return }
            }
            if Self.isUserCancelled(error) {
                clearRecentlyVerifiedSubscriptionProduct()
                statusMessage = "Purchase cancelled."
                errorMessage = nil
                if isCreditPurchase {
                    creditPurchaseIssue = nil
                } else if activationIssue?.recoveryOffer == nil, activationIssue?.requiresOwnershipGuidance != true {
                    activationIssue = nil
                }
                lastDiagnosticEvent = "Purchase cancelled for \(product.id)."
                logDiagnostics(lastDiagnosticEvent)
                return
            }
            if transitionToAuthenticationRecoveryIfNeeded(error) {
                clearRecentlyVerifiedSubscriptionProduct()
                lastDiagnosticEvent = "Purchase failed because account authentication is unavailable."
                logDiagnostics("Purchase error for \(product.id): \(APIError.userFacingMessage(for: error))")
                return
            }
            if transitionToBillingUnavailableIfNeeded(error) {
                clearRecentlyVerifiedSubscriptionProduct()
                lastDiagnosticEvent = "Purchase failed because Billing is unavailable."
                logDiagnostics("Purchase error for \(product.id): \(APIError.userFacingMessage(for: error))")
                return
            }
            if !isCreditPurchase, configuration.mode == .appleBackend,
               case BillingServiceError.resolution(.earlier) = error {
                await presentEarlierSubscription(session: sessionGeneration)
                return
            }
            let issue = Self.activationIssue(from: error)
            errorMessage = issue.message
            if isCreditPurchase {
                creditPurchaseIssue = issue
            } else {
                activationIssue = issue
            }
            clearRecentlyVerifiedSubscriptionProduct()
            lastDiagnosticEvent = "Purchase failed for \(product.id)."
            logDiagnostics("Purchase error for \(product.id): \(APIError.userFacingMessage(for: error))")
        }
    }

    private func presentEarlierSubscription(session: UInt) async {
        lastDiagnosticEvent = "Refreshing Billing for an earlier subscription period."
        // A previous period tells us nothing about access from a later one.
        // Drain any older overview, then read the signed-in account again.
        let revision = deliveryClearRevision
        earlierPurchaseRead = (session, revision)
        defer { if earlierPurchaseRead?.session == session { earlierPurchaseRead = nil } }
        clearRecentlyVerifiedSubscriptionProduct()
        if overviewRefreshFlight != nil { _ = await refreshOverview(forceRefresh: false) }
        guard session == transactionSessionGeneration, !Task.isCancelled, accountAccessRecovery == nil,
              !hasPendingAccountDeletion, overviewState != .unresolved else { return }
        _ = await refreshOverview(forceRefresh: true)
        guard session == transactionSessionGeneration, !Task.isCancelled, accountAccessRecovery == nil,
              revision == deliveryClearRevision else { return }
        let issue = Self.activationIssue(from: BillingServiceError.resolution(.earlier))
        switch overviewState {
        case .current:
            errorMessage = issue.message
        case .unavailable:
            break // Keep the overview's outage message.
        default:
            return
        }
        if subscriptionPurchaseNotice?.hasRecoveryAction == true {
            statusMessage = issue.message
        } else {
            activationIssue = issue
        }
        lastDiagnosticEvent = "StoreKit returned an earlier subscription period."
    }

    func expireRecoveryOfferIfNeeded(_ offer: AppleRecoveryOffer, now: Date = Date()) {
        guard !offer.isMissedPurchase, activationIssue?.recoveryOffer == offer, now >= offer.period.end else { return }
        activationIssue = Self.activationIssue(from: BillingServiceError.resolution(.endedPeriod(offer.period, .recoveryPeriodEnded)))
    }

    func confirmSubscriptionRecovery(_ offer: AppleRecoveryOffer) async {
        if AppConfiguration.independent { return }
        expireRecoveryOfferIfNeeded(offer)
        guard activationIssue?.recoveryOffer == offer, !isPerformingStoreKitOperation else { return }
        guard !offer.isMissedPurchase || !isCheckingEarlierPurchases else { return }
        let generation = transactionSessionGeneration
        confirmingRecoveryOffer = offer
        let confirmationStarted = ContinuousClock.now
        defer {
            if generation == transactionSessionGeneration, confirmingRecoveryOffer?.id == offer.id {
                confirmingRecoveryOffer = nil
            }
        }
        do {
            try await service.recoverConfirmed(offer)
            guard generation == transactionSessionGeneration else { return }
            if activationIssue?.recoveryOffer == offer { activationIssue = nil }
            errorMessage = nil
            if offer.isMissedPurchase {
                earlierPurchaseCheckID = offer.id
                statusMessage = "Earlier purchase applied. No new subscription was started."
                logDiagnostics("Earlier purchase acknowledgement took \(confirmationStarted.duration(to: .now)).")
            }
            // A read already in progress when the write completed can only
            // describe the earlier state. Join it, then require a post-write read.
            let current = await refreshBillingAfterPendingRead(session: generation)
            guard generation == transactionSessionGeneration, !Task.isCancelled else { return }
            if offer.isMissedPurchase {
                // One Apply can settle multiple periods. Acknowledge each only via
                // its own resolver decision; never infer delivery for the group.
                // The write and its exact acknowledgement are complete. Keep the
                // sweep scoped to this session without locking unrelated controls.
                confirmingRecoveryOffer = nil
                let started = ContinuousClock.now
                let result = await service.reconcileAfterMissedPurchase()
                guard generation == transactionSessionGeneration else { return }
                let deliveries = result.processed.filter { !$0.isReadOnlyHistoricalAcknowledgement }
                if !deliveries.isEmpty {
                    let keys = deliveries.compactMap(\.deliveryProofKey)
                    if keys.count == deliveries.count { _ = await refreshAfterDelivery(Set(keys)) }
                    else { _ = await refreshBillingAfterPendingRead(session: generation) }
                    guard generation == transactionSessionGeneration else { return }
                }
                earlierPurchaseCheckID = nil
                logDiagnostics("Earlier purchase checks took \(started.duration(to: .now)); processed \(result.processedCount).")
                if let failure = result.failureRequiringActivationRecovery, activationIssue == nil {
                    handleTransactionProcessingFailure(failure, context: "Earlier Apple purchases")
                }
            } else if current { statusMessage = "Recovery checked. Your plan is up to date." }
        } catch {
            guard generation == transactionSessionGeneration else { return }
            if transitionToAuthenticationRecoveryIfNeeded(error) || transitionToBillingUnavailableIfNeeded(error) { return }
            _ = await refreshOverview(forceRefresh: true)
            guard generation == transactionSessionGeneration else { return }
            if let other = activationIssue?.recoveryOffer, other != offer { return }
            activationIssue = Self.activationIssue(from: error)
        }
    }

    private func showDeferredHistory() {
        // A late recovery offer or ownership warning must remain actionable.
        guard activationIssue == nil else { return }
        statusMessage = "An earlier purchase needed more time to verify."
    }

    func restorePurchases() async {
        if AppConfiguration.independent { return }
        let generation = transactionSessionGeneration
        guard configuration.isEnabled else {
            subscriptionState = .disabled
            return
        }
        guard !isPerformingStoreKitOperation else { return }
        isRestoring = true
        defer { isRestoring = false }
        // A denied startup can present Restore before any plan information
        // exists. Check the account before starting a user-initiated StoreKit
        // sync, including complimentary review access and session changes.
        if startupWorkspaceAccess != nil {
            guard await refreshAccountBilling(forceRefresh: true), !Task.isCancelled,
                  generation == transactionSessionGeneration, accountAccessRecovery == nil else { return }
        }
        guard canRestoreAppStorePurchases else {
            activationIssue = nil
            errorMessage = nil
            statusMessage = "Complimentary review access has no App Store subscription to restore."
            lastDiagnosticEvent = "Restore skipped for complimentary review access."
            logDiagnostics(lastDiagnosticEvent)
            return
        }
        statusMessage = nil
        errorMessage = nil
        logDiagnostics("Starting restore purchases.")
        do {
            try await service.restorePurchases()
            guard generation == transactionSessionGeneration else { return }
            let check = try await service.checkPurchaseStatus(
                productIds: configuration.subscriptionProductIds,
                entitlementId: configuration.entitlementId
            )
            let entitlement = check.entitlement
            guard generation == transactionSessionGeneration else { return }
            apply(entitlement)
            let didResolveOverview = await refreshBillingAfterPendingRead(session: generation)
            guard generation == transactionSessionGeneration else { return }
            if configuration.mode == .appleBackend, !didResolveOverview {
                activationIssue = nil
                statusMessage = nil
                lastDiagnosticEvent = "Restore is waiting for billing availability."
                logDiagnostics(lastDiagnosticEvent)
                return
            }
            if check.hasDeferredHistory {
                showDeferredHistory()
            } else if subscriptionState.isActive {
                activationIssue = nil
                statusMessage = "Purchases restored."
            } else if entitlement != nil {
                activationIssue = nil
                statusMessage = "Renew to continue Personal."
            } else {
                activationIssue = nil
                statusMessage = "No active Personal purchase was found."
            }
            lastDiagnosticEvent = "Restore finished: \(statusTitle())."
            logDiagnostics(lastDiagnosticEvent)
        } catch {
            guard generation == transactionSessionGeneration else { return }
            if (error as? BillingServiceError)?.isTransactionResolutionIssue == true {
                _ = await refreshBillingAfterPendingRead(session: generation)
                guard generation == transactionSessionGeneration, !Task.isCancelled, accountAccessRecovery == nil else { return }
                activationIssue = Self.activationIssue(from: error)
                return
            }
            if transitionToAuthenticationRecoveryIfNeeded(error) {
                lastDiagnosticEvent = "Restore failed because account authentication is unavailable."
                logDiagnostics("Restore error: \(APIError.userFacingMessage(for: error))")
                return
            }
            if transitionToBillingUnavailableIfNeeded(error) {
                lastDiagnosticEvent = "Restore failed because Billing is unavailable."
                logDiagnostics("Restore error: \(APIError.userFacingMessage(for: error))")
                return
            }
            if let entitlement = try? await service.currentEntitlement(
                productIds: configuration.subscriptionProductIds,
                entitlementId: configuration.entitlementId,
                forceRefresh: true
            ) {
                guard generation == transactionSessionGeneration else { return }
                apply(entitlement)
                if subscriptionState.isActive {
                    activationIssue = nil
                    errorMessage = nil
                    statusMessage = "Personal is active."
                    let didResolveOverview = await refreshOverview(forceRefresh: true)
                    if configuration.mode == .appleBackend, !didResolveOverview {
                        statusMessage = nil
                        lastDiagnosticEvent = "Restore is waiting for billing availability."
                        logDiagnostics(lastDiagnosticEvent)
                        return
                    }
                    lastDiagnosticEvent = "Restore recovered from backend status: \(statusTitle())."
                    logDiagnostics(lastDiagnosticEvent)
                    return
                }
            }
            if Self.isUserCancelled(error) {
                activationIssue = nil
                errorMessage = nil
                statusMessage = subscriptionState.isActive ? "Personal is active." : "Restore cancelled."
                lastDiagnosticEvent = "Restore cancelled."
                logDiagnostics(lastDiagnosticEvent)
                return
            }
            activationIssue = Self.activationIssue(from: error)
            errorMessage = activationIssue?.message ?? APIError.userFacingMessage(for: error)
            lastDiagnosticEvent = "Restore failed."
            logDiagnostics("Restore error: \(APIError.userFacingMessage(for: error))")
        }
    }

    func createBillingPortalURL(returnURL: URL) async -> URL? {
        guard !AppConfiguration.independent else { return nil }
        guard isActiveSubscriptionManagedOnWeb else {
            statusMessage = "This subscription is not managed through the web billing portal."
            return nil
        }
        guard let api else {
            statusMessage = "Open the web app to manage this subscription."
            return nil
        }

        isOpeningBillingPortal = true
        statusMessage = nil
        errorMessage = nil
        defer { isOpeningBillingPortal = false }

        do {
            let response = try await api.createBillingPortal(returnURL: returnURL)
            guard
                let portalURLString = response.portalUrl?.trimmingCharacters(in: .whitespacesAndNewlines),
                !portalURLString.isEmpty,
                let portalURL = URL(string: portalURLString)
            else {
                statusMessage = response.message ?? "Open the web app to manage this subscription."
                return nil
            }
            statusMessage = response.message
            return portalURL
        } catch {
            if transitionToAuthenticationRecoveryIfNeeded(error) {
                lastDiagnosticEvent = "Billing portal failed because account authentication is unavailable."
            } else if transitionToBillingUnavailableIfNeeded(error) {
                lastDiagnosticEvent = "Billing portal failed because Billing is unavailable."
            } else {
                errorMessage = nil
                statusMessage = "Billing portal could not be opened. Try again."
                lastDiagnosticEvent = "Billing portal failed."
            }
            logDiagnostics("Billing portal error: \(APIError.userFacingMessage(for: error))")
            return nil
        }
    }

    func statusTitle(now: Date = Date(), forPlans: Bool = false) -> String {
        let state = forPlans ? plansOverviewState : overviewState
        switch state {
        case .accountDeletionPending:
            return "Account deletion in progress"
        case .disabled:
            return "Billing disabled"
        case .unresolved, .refreshing:
            return "Checking subscription"
        case .unavailable:
            return "Subscription unavailable"
        case .current:
            break
        }

        switch subscriptionState {
        case .disabled:
            return "Billing disabled"
        case .notSubscribed:
            return planName(resolvePlan(state: state))
        case .active:
            if isComplimentaryAccess {
                return "Personal - complimentary access"
            }
            return resolvePlan(state: state) == .personal ? "Personal active" : "Subscription active"
        case .expired:
            if hasPersonalAccessWithExpiredAppleSubscription { return "Personal active" }
            return "Subscription expired"
        case .revoked:
            return "Purchase revoked"
        case .pending:
            return "Purchase pending"
        }
    }

    func statusDetail(now: Date = Date(), forPlans: Bool = false) -> String {
        switch forPlans ? plansOverviewState : overviewState {
        case .accountDeletionPending:
            return "Your account deletion is being checked. Wait for confirmed completion."
        case .disabled:
            return "Purchases are hidden in this build."
        case .unresolved, .refreshing:
            return "Checking plan status for this account."
        case .unavailable(let issue):
            return issue.message
        case .current:
            break
        }

        switch subscriptionState {
        case .disabled:
            return "Purchases are hidden in this build."
        case .notSubscribed:
            return configuration.mode == .storekitLocal
                ? "Use the local StoreKit configuration to test purchase flows."
                : "Free Cloud includes limited workspaces, boards, tasks, lists, reminders, and sync."
        case .active(let entitlement):
            if supportGrantAccount != nil {
                if let end = overview?.status?.accessExpiresAt {
                    return "Personal access through \(end.formatted(date: .abbreviated, time: .shortened)). Does not renew."
                }
                return "Your Personal access is non-renewing."
            }
            if isComplimentaryAccess {
                if let expirationDate = overview?.status?.accessExpiresAt {
                    return "Complimentary review access through \(expirationDate.formatted(date: .abbreviated, time: .omitted))."
                }
                return "Complimentary review access is active. No App Store subscription is attached."
            }
            if let expirationDate = displayableBillingDate(entitlement.expirationDate) {
                let date = expirationDate.formatted(date: .abbreviated, time: .shortened)
                if entitlement.cancelAtPeriodEnd {
                    return "Access ends \(date)."
                }
                // An Apple transaction confirms the paid period. The cancellation flag
                // also defaults to false when renewal information is unavailable.
                if isActiveSubscriptionManagedByApple {
                    return "Access through \(date)."
                }
                return "Renews \(date)."
            }
            return activeAccessDetail(for: entitlement)
        case .expired(let entitlement):
            if hasPersonalAccessWithExpiredAppleSubscription { return "Personal access is available. Your Apple subscription has expired." }
            if let expirationDate = displayableBillingDate(entitlement.expirationDate) {
                return "Expired \(expirationDate.formatted(date: .abbreviated, time: .shortened))."
            }
            return "The subscription is no longer active."
        case .revoked(let entitlement):
            if let revocationDate = entitlement.revocationDate {
                return "Purchase revoked \(revocationDate.formatted(date: .abbreviated, time: .shortened))."
            }
            return "Purchase revoked."
        case .pending:
            return "Waiting for StoreKit to finish the purchase."
        }
    }

    private func apply(_ entitlement: BillingEntitlement?) {
        let publishesAuthoritativeCompletion = configuration.mode == .storekitLocal
        if publishesAuthoritativeCompletion {
            overviewState = .current
            clearTransientBillingError()
        }
        defer {
            if publishesAuthoritativeCompletion {
                publishCurrentWorkspaceAccessAuthorizationIfNeeded()
                publishAuthoritativeBillingRefreshCompletion()
            }
        }
        guard let entitlement else {
            subscriptionState = .notSubscribed
            reconcileBillingState()
            return
        }
        switch normalizedBackendSubscriptionStatus(entitlement.backendSubscriptionStatus) {
        case "revoked":
            subscriptionState = .revoked(entitlement)
        case "expired", "canceled", "cancelled", "inactive":
            subscriptionState = .expired(entitlement)
        case "pending":
            subscriptionState = .pending
        default:
            if entitlement.revocationDate != nil {
                subscriptionState = .revoked(entitlement)
            } else if let expirationDate = entitlement.expirationDate, expirationDate <= Date() {
                subscriptionState = .expired(entitlement)
            } else {
                subscriptionState = .active(entitlement)
            }
        }
        enforceAuthoritativeEntitlementPlan()
        reconcileBillingState()
    }

    func apply(overview: BillingOverview) {
        invalidateOverviewRefresh()
        applyOverviewSnapshot(overview)
    }

    private func applyOverviewSnapshot(_ overview: BillingOverview) {
        let oldSupportAccount = supportGrantAccount
        self.overview = overview
        backendPlans = overview.plans
        backendEntitlements = overview.entitlements
        if oldSupportAccount != supportGrantAccount {
            supportStatusRevision &+= 1
            expiredAppleForSupportAccount = nil
        }
        usageSummary = overview.usageSummary
        storageUsage = overview.storageUsage
        reconcileCreditPurchaseBridge(with: overview.aiCredits)
        overviewAiCredits = overview.aiCredits
        aiCredits = optimisticAiCredits(from: overviewAiCredits)
        usageSummaryErrorMessage = nil
        usageSummaryDebugMessage = nil
        overviewState = .current
        if AppConfiguration.independent {
            // Never synthesize StoreKit products or schedule Apple recovery for server plans.
            subscriptionState = .notSubscribed
        } else if let status = overview.status {
            apply(status: status)
        } else if let entitlements = overview.entitlements {
            apply(status: BackendBillingStatus(
                productCode: entitlements.productCode,
                accountId: entitlements.accountId,
                planCode: entitlements.planCode,
                subscriptionStatus: entitlements.subscriptionStatus,
                currentPeriodEnd: nil,
                cancelAtPeriodEnd: false,
                provider: nil,
                pendingPlanCode: nil,
                pendingProductId: nil,
                pendingEffectiveDate: nil,
                managementMode: nil,
                managementMessage: nil
            ))
        } else {
            apply(nil)
        }
        if authoritativeEntitlementPlanFamily != nil {
            clearRecentlyVerifiedSubscriptionProduct()
        }
        clearTransientBillingError()
        publishCurrentWorkspaceAccessAuthorizationIfNeeded()
        publishAuthoritativeBillingRefreshCompletion()
    }

    private func optimisticAiCredits(from credits: BillingAiCredits?) -> BillingAiCredits? {
        guard pendingCreditPurchaseDelta > 0 else {
            return credits
        }
        let purchasedRemainingFloor = max(
            0,
            (pendingCreditPurchaseBaselinePurchasedRemaining ?? 0) + pendingCreditPurchaseDelta
        )
        let totalRemainingFloor = max(
            0,
            (pendingCreditPurchaseBaselineTotalRemaining ?? 0) + pendingCreditPurchaseDelta
        )
        guard var credits else {
            return BillingAiCredits(
                aiEnabled: true,
                monthlyIncludedAmount: 0,
                monthlyIncludedRemaining: 0,
                purchasedRemaining: purchasedRemainingFloor,
                bonusRemaining: 0,
                otherRemaining: 0,
                used: 0,
                reserved: 0,
                totalRemaining: totalRemainingFloor,
                refreshesAt: nil
            )
        }
        credits.purchasedRemaining = max(credits.purchasedRemaining, purchasedRemainingFloor)
        credits.totalRemaining = max(credits.totalRemaining, totalRemainingFloor)
        return credits
    }

    private func bridgeVerifiedCreditPurchase(credits amount: Int) {
        let amount = max(0, amount)
        guard amount > 0 else { return }
        if pendingCreditPurchaseDelta == 0 {
            pendingCreditPurchaseBaselinePurchasedRemaining = overviewAiCredits?.purchasedRemaining ?? 0
            pendingCreditPurchaseBaselineTotalRemaining = overviewAiCredits?.totalRemaining
                ?? usageSummary?.remaining
                ?? (configuration.mode == .storekitLocal ? localCreditBalance - amount : 0)
        }
        pendingCreditPurchaseDelta += amount
        aiCredits = optimisticAiCredits(from: overviewAiCredits)
    }

    private func reconcileCreditPurchaseBridge(with credits: BillingAiCredits?) {
        guard pendingCreditPurchaseDelta > 0,
              let credits,
              let baselinePurchasedRemaining = pendingCreditPurchaseBaselinePurchasedRemaining,
              let baselineTotalRemaining = pendingCreditPurchaseBaselineTotalRemaining
        else {
            return
        }
        if credits.purchasedRemaining > baselinePurchasedRemaining
            || credits.totalRemaining > baselineTotalRemaining {
            clearCreditPurchaseBridge()
        }
    }

    private func scheduleCreditPurchaseReconciliation() {
        guard pendingCreditPurchaseDelta > 0 else {
            creditPurchaseReconciliationTask?.cancel()
            creditPurchaseReconciliationTask = nil
            return
        }
        creditPurchaseReconciliationTask?.cancel()
        let wait = creditPurchaseReconciliationWait
        creditPurchaseReconciliationTask = Task { [weak self] in
            do {
                try await wait()
            } catch {
                return
            }
            guard !Task.isCancelled,
                  let self,
                  self.pendingCreditPurchaseDelta > 0
            else {
                return
            }
            await self.refreshOverview(forceRefresh: true)
            try? await Task.sleep(for: .milliseconds(4_000))
            guard !Task.isCancelled else { return }
            await MainActor.run {
                self.clearCreditPurchaseBridge(cancelTask: false)
            }
        }
    }

    private func clearCreditPurchaseBridge(cancelTask: Bool = true) {
        pendingCreditPurchaseDelta = 0
        pendingCreditPurchaseBaselinePurchasedRemaining = nil
        pendingCreditPurchaseBaselineTotalRemaining = nil
        aiCredits = optimisticAiCredits(from: overviewAiCredits)
        if cancelTask {
            creditPurchaseReconciliationTask?.cancel()
        }
        creditPurchaseReconciliationTask = nil
    }

    private func apply(status: BackendBillingStatus) {
        clearTransientBillingError()
        let normalizedPlanCode = (status.planCode ?? "").trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let normalizedStatus = status.subscriptionStatus.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if normalizedPlanCode == "free" || normalizedPlanCode == "free_cloud" {
            subscriptionState = .notSubscribed
            reconcileBillingState()
            return
        }
        let productId = productId(for: status)
        let now = Date()
        let entitlement = BillingEntitlement(
            entitlementId: configuration.entitlementId,
            productId: productId,
            planCode: status.planCode,
            provider: status.provider,
            pendingProductId: status.pendingProductId,
            pendingPlanCode: status.pendingPlanCode,
            pendingEffectiveDate: status.pendingEffectiveDate,
            transactionId: status.accountId,
            originalTransactionId: status.accountId,
            purchaseDate: now,
            expirationDate: status.currentPeriodEnd,
            cancelAtPeriodEnd: status.cancelAtPeriodEnd,
            revocationDate: nil,
            signedJWS: nil,
            backendSubscriptionStatus: status.subscriptionStatus
        )
        switch normalizedStatus {
        case "active", "trialing":
            subscriptionState = .active(entitlement)
        case "expired", "canceled", "cancelled", "inactive":
            subscriptionState = .expired(entitlement)
        case "revoked":
            subscriptionState = .revoked(entitlement)
        case "pending":
            subscriptionState = .pending
        default:
            subscriptionState = .notSubscribed
        }
        enforceAuthoritativeEntitlementPlan()
        reconcileBillingState()
    }

    private func enforceAuthoritativeEntitlementPlan() {
        guard authoritativeEntitlementPlanFamily == "free" else { return }
        subscriptionState = .notSubscribed
    }

    private func clearTransientBillingError() {
        errorMessage = nil
    }

    private func displayableBillingDate(_ date: Date?) -> Date? {
        guard let date, date.timeIntervalSince1970 > 0 else {
            return nil
        }
        return date
    }

    private func normalizedBackendSubscriptionStatus(_ status: String?) -> String {
        status?
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .lowercased() ?? ""
    }

    private func recordBillingError(_ error: any Error) {
        if transitionToAccountDeletionIfNeeded(error) { return }
        if let recovery = Self.accountAccessRecovery(from: error) {
            recordAccountAccessRecovery(recovery)
            errorMessage = nil
        } else {
            guard accountAccessRecovery == nil else { return }
            errorMessage = APIError.userFacingMessage(for: error)
        }
    }

    private static func isOverviewCancellation(_ error: any Error) -> Bool {
        error is CancellationError || (error as? URLError)?.code == .cancelled
    }

    private func recordOverviewFailure(_ error: any Error) {
        if transitionToAccountDeletionIfNeeded(error) { return }
        if let recovery = Self.accountAccessRecovery(from: error) {
            activationIssue = nil
            overviewState = .unresolved
            resetWorkspaceAccessAuthorizationFingerprint()
            recordAccountAccessRecovery(recovery)
            errorMessage = nil
            return
        }
        guard accountAccessRecovery == nil else {
            activationIssue = nil
            return
        }
        if Self.isAuthenticatedRequestUnavailable(error) {
            activationIssue = nil
            overviewState = .unresolved
            resetWorkspaceAccessAuthorizationFingerprint()
            errorMessage = AuthError.authenticatedRequestUnavailable.localizedDescription
            return
        }

        // Either read for an earlier purchase may fail. Keep only the action
        // still present when that read fails, never a snapshot from before it.
        if let read = earlierPurchaseRead, read.session == transactionSessionGeneration,
           read.clearance == deliveryClearRevision, let action = activationIssue, action.hasRecoveryAction {
            if let offer = action.recoveryOffer { expireRecoveryOfferIfNeeded(offer) }
        } else {
            activationIssue = nil
        }
        let issue = Self.overviewAvailabilityIssue(for: error)
        overviewState = .unavailable(issue)
        publishWorkspaceAccessAuthorization(.unavailable)
        errorMessage = issue.message
    }

    @discardableResult
    private func transitionToAuthenticationRecoveryIfNeeded(_ error: any Error) -> Bool {
        let recovery = Self.accountAccessRecovery(from: error)
        guard recovery != nil || Self.isAuthenticatedRequestUnavailable(error) else {
            return false
        }

        invalidateOverviewRefresh()
        overviewState = .unresolved
        resetWorkspaceAccessAuthorizationFingerprint()
        activationIssue = nil
        statusMessage = nil
        if let recovery {
            recordAccountAccessRecovery(recovery)
            errorMessage = nil
        } else {
            guard accountAccessRecovery == nil else { return true }
            errorMessage = AuthError.authenticatedRequestUnavailable.localizedDescription
        }
        return true
    }

    @discardableResult
    private func transitionToBillingUnavailableIfNeeded(_ error: any Error) -> Bool {
        if transitionToAccountDeletionIfNeeded(error) { return true }
        guard accountAccessRecovery == nil,
              configuration.mode == .appleBackend,
              let issue = Self.billingAvailabilityIssue(from: error) else {
            return false
        }

        invalidateOverviewRefresh()
        overviewState = .unavailable(issue)
        publishWorkspaceAccessAuthorization(.unavailable)
        activationIssue = nil
        statusMessage = nil
        errorMessage = issue.message
        clearRecentlyVerifiedSubscriptionProduct()
        return true
    }

    @discardableResult
    private func transitionToAccountDeletionIfNeeded(_ error: any Error) -> Bool {
        guard AccountDeletionFailurePolicy.isPending(error) else { return false }
        invalidateOverviewRefresh()
        overviewState = .accountDeletionPending
        publishWorkspaceAccessAuthorization(.unavailable)
        activationIssue = nil
        statusMessage = nil
        errorMessage = nil
        clearRecentlyVerifiedSubscriptionProduct()
        return true
    }

    private func recordAccountAccessRecovery(_ recovery: AccountAccessRecovery) {
        if let accountAccessRecovery,
           case .environmentRestricted = accountAccessRecovery {
            return
        }
        accountAccessRecovery = recovery
    }

    private func invalidateOverviewRefresh() {
        startupRequest = nil
        startupWorkspaceAccess = nil
        overviewRefreshGeneration &+= 1
        pendingForcedOverviewRefreshGeneration = nil
        overviewRefreshFlight?.task.cancel()
        overviewRefreshFlight = nil
        isRefreshingEntitlement = false
        isOverviewLoadingUsage = false
        invalidateUsageSummaryRefresh()
        updateUsageLoadingState()
    }

    private func invalidateUsageSummaryRefresh() {
        usageSummaryRefreshGeneration &+= 1
        usageSummaryRefreshFlight?.task.cancel()
        usageSummaryRefreshFlight = nil
        usageSummaryRequestedRevision = 0
        usageSummaryCompletedRevision = 0
        isUsageSummaryLoading = false
        updateUsageLoadingState()
    }

    private func updateUsageLoadingState() {
        isLoadingUsage = isOverviewLoadingUsage || isUsageSummaryLoading
    }

    private static func overviewAvailabilityIssue(for error: any Error) -> BillingAvailabilityIssue {
        guard let apiError = error as? APIError else {
            return genericOverviewAvailabilityIssue
        }
        if let issue = apiError.billingAvailabilityIssue {
            return issue
        }
        return BillingAvailabilityIssue(
            message: genericOverviewAvailabilityIssue.message,
            statusCode: apiError.statusCode,
            code: apiError.problemCode,
            traceId: apiError.traceId
        )
    }

    private static func billingAvailabilityIssue(from error: any Error) -> BillingAvailabilityIssue? {
        if let apiError = error as? APIError {
            return apiError.billingAvailabilityIssue
        }
        if case BillingServiceError.billingUnavailable(let issue) = error {
            return issue
        }
        guard case BillingServiceError.backendVerificationFailed(let message) = error,
              let data = message.data(using: .utf8),
              let problem = try? JSONDecoder().decode(APIProblemDetails.self, from: data)
        else {
            return nil
        }
        return APIError.billingAvailabilityIssue(
            statusCode: problem.status,
            code: problem.code,
            billingState: problem.billingState,
            traceId: problem.traceId
        )
    }

    private static var genericOverviewAvailabilityIssue: BillingAvailabilityIssue {
        BillingAvailabilityIssue(
            message: "Billing status is temporarily unavailable. Try again shortly.",
            statusCode: nil,
            code: nil,
            traceId: nil
        )
    }

    private static func makeStartupAccessLoader(_ api: (any KanbanAPIProviding)?) -> StartupAccessLoader? {
        guard let api else { return nil }
        return { try await api.getBillingStartupAccess() }
    }

    private static func makeBillingOverviewLoader(
        _ api: (any KanbanAPIProviding)?
    ) -> BillingOverviewLoader? {
        guard let api else { return nil }
        return { forceRefresh in
            try await api.getBillingOverview(refresh: forceRefresh)
        }
    }

    private static func makeService(
        _ configuration: BillingConfiguration,
        api: (any KanbanAPIProviding)? = nil,
        transactionCoordinator: StoreKitTransactionCoordinator,
        coordinatorConfigurationKey: String, deployment: URL
    ) -> any BillingService {
        guard !AppConfiguration.independent, configuration.isEnabled else {
            return DisabledBillingService()
        }
        switch configuration.mode {
        case .storekitLocal:
            return StoreKitLocalBillingService()
        case .appleBackend:
            if let api {
                return BackendVerifiedAppleBillingService(
                    api: api,
                    transactionCoordinator: transactionCoordinator,
                    coordinatorConfigurationKey: coordinatorConfigurationKey,
                    subscriptionProductIds: configuration.subscriptionProductIds,
                    creditProductIds: configuration.creditProductIds, deployment: deployment
                )
            }
            return DisabledBillingService()
        case .disabled:
            return DisabledBillingService()
        }
    }

    private static func activationIssue(from error: any Error) -> BillingActivationIssue {
        if let billingError = error as? BillingServiceError {
            switch billingError {
            case .resolution(let issue):
                let offer: AppleRecoveryOffer?
                if case .offer(let ticket) = issue { offer = ticket } else { offer = nil }
                return BillingActivationIssue(message: issue.localizedDescription, traceId: nil, rawDetail: nil,
                                              needsOwnershipRecovery: true, recoveryOffer: offer,
                                              isDeliveryNotice: issue.isDeliveryNotice, requiresOwnershipGuidance: issue.requiresOwnershipGuidance,
                                              isEarlierPurchaseResult: issue == .earlier)
            case .purchaseAccountMismatch:
                return BillingActivationIssue(
                    message: billingError.localizedDescription,
                    traceId: nil,
                    rawDetail: nil,
                    needsOwnershipRecovery: true, requiresOwnershipGuidance: true
                )
            case .backendVerificationFailed(let message), .localStoreKitNotBackendVerifiable(let message):
                let customerMessage = APIError.sanitizeMessage(readableBillingMessage(message))
                return BillingActivationIssue(
                    message: customerMessage,
                    traceId: traceId(in: message),
                    rawDetail: APIError.redactedDebugBody(message)
                )
            case .billingUnavailable(let issue):
                return BillingActivationIssue(
                    message: issue.message,
                    traceId: issue.traceId,
                    rawDetail: nil
                )
            default:
                return BillingActivationIssue(message: APIError.userFacingMessage(for: error), traceId: nil, rawDetail: nil)
            }
        }

        if let apiError = error as? APIError {
            return BillingActivationIssue(
                message: APIError.userFacingMessage(for: apiError),
                traceId: apiError.traceId,
                rawDetail: apiError.debugBody
            )
        }

        let message = APIError.userFacingMessage(for: error)
        return BillingActivationIssue(message: readableBillingMessage(message), traceId: traceId(in: message), rawDetail: nil)
    }

    private static func isUserCancelled(_ error: any Error) -> Bool {
        if let billingError = error as? BillingServiceError, billingError == .userCancelled {
            return true
        }
        return APIError.userFacingMessage(for: error).localizedCaseInsensitiveContains("cancel")
    }

    static func isAuthSessionFailure(_ error: any Error) -> Bool {
        if case AuthError.sessionUnavailable = error {
            return true
        }
        if case BillingServiceError.sessionUnavailable = error {
            return true
        }
        return false
    }

    static func accountAccessRecovery(from error: any Error) -> AccountAccessRecovery? {
        if case AuthError.environmentAccessDenied(let issue) = error {
            return .environmentRestricted(issue)
        }
        if case BillingServiceError.environmentAccessDenied(let issue) = error {
            return .environmentRestricted(issue)
        }
        if let apiError = error as? APIError,
           let issue = apiError.environmentAccessIssue {
            return .environmentRestricted(issue)
        }
        if isAuthSessionFailure(error) {
            return .sessionExpired
        }
        return nil
    }

    static func isAuthenticatedRequestUnavailable(_ error: any Error) -> Bool {
        if case AuthError.authenticatedRequestUnavailable = error {
            return true
        }
        if case BillingServiceError.authenticatedRequestUnavailable = error {
            return true
        }
        if let apiError = error as? APIError, apiError.statusCode == 401 {
            return true
        }
        return false
    }

    private func activeAccessDetail(for entitlement: BillingEntitlement) -> String {
        guard planResolution == .personal else {
            switch entitlement.provider?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() {
            case "google_play", "googleplay", "google play", "play_store":
                return "Your subscription is managed by Google Play."
            case "stripe", "web", "stripe_checkout", "paypal":
                return "Your subscription is managed on web."
            default:
                return "Your subscription is active."
            }
        }

        switch entitlement.provider?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() {
        case "apple", "app_store", "appstore", "ios":
            return "Personal is active."
        case "google_play", "googleplay", "google play", "play_store":
            return "Personal is managed by Google Play."
        case "stripe", "web", "stripe_checkout", "paypal":
            return "Personal is managed on web."
        case "manual", "admin", "lifetime":
            return "Personal access is active."
        default:
            return "Personal access is active."
        }
    }

    private static func readableBillingMessage(_ message: String) -> String {
        if let problem = problem(from: message) {
            if let detail = problem.detail, !detail.isEmpty {
                return detail
            }
            if let title = problem.title, !title.isEmpty {
                return title
            }
        }
        return message
    }

    private static func traceId(in message: String) -> String? {
        if let traceId = problem(from: message)?.traceId {
            return traceId
        }
        guard let range = message.range(of: #"Trace ID:\s*([A-Za-z0-9._:-]+)"#, options: .regularExpression) else {
            return nil
        }
        return String(message[range])
            .replacingOccurrences(of: "Trace ID:", with: "")
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private static func problem(from message: String) -> BillingProblem? {
        guard let data = message.data(using: .utf8) else { return nil }
        return try? JSONDecoder().decode(BillingProblem.self, from: data)
    }

    private func reconcileBillingState() {
        if subscriptionState.isActive {
            // Plan access alone never acknowledges the purchase behind an offer.
            if let offer = activationIssue?.recoveryOffer {
                expireRecoveryOfferIfNeeded(offer)
            } else if activationIssue?.requiresOwnershipGuidance != true, activationIssue?.isEarlierPurchaseResult != true {
                activationIssue = nil
            }
            if configuration.mode == .storekitLocal || overviewState == .current {
                clearTransientBillingError()
            }
            scheduleSandboxExpiryRefreshIfNeeded()
            return
        }

        if let statusMessage, Self.activeOnlyStatusMessages.contains(statusMessage) {
            self.statusMessage = nil
        }
        scheduleSandboxExpiryRefreshIfNeeded()
    }

    private func scheduleSandboxExpiryRefreshIfNeeded(now: Date = Date()) {
        sandboxExpiryRefreshTask?.cancel()
        sandboxExpiryRefreshTask = nil

        guard configuration.mode == .appleBackend,
              case .expired(let entitlement) = subscriptionState,
              let expirationDate = entitlement.expirationDate else {
            return
        }

        let elapsed = now.timeIntervalSince(expirationDate)
        guard elapsed >= 0, elapsed <= Self.sandboxRenewalGraceWindow else {
            return
        }

        sandboxExpiryRefreshTask = Task { [weak self] in
            try? await Task.sleep(for: .seconds(8))
            guard !Task.isCancelled else { return }
            await self?.refreshEntitlement(forceRefresh: true)
        }
    }

    private struct BillingProblem: Decodable {
        var title: String?
        var detail: String?
        var traceId: String?
    }

    private static let activeOnlyStatusMessages: Set<String> = [
        "Personal is active.",
        "Purchases restored."
    ]

    private static let sandboxRenewalGraceWindow: TimeInterval = 10 * 60

    private func publishCurrentWorkspaceAccessAuthorizationIfNeeded() {
        guard overviewState == .current else { return }
        switch workspaceAccess {
        case .allowed:
            publishWorkspaceAccessAuthorization(.allowed)
        case .requiresPersonal:
            publishWorkspaceAccessAuthorization(.requiresPersonal)
        case .checking, .unavailable:
            break
        }
    }

    private func publishWorkspaceAccessAuthorization(
        _ fingerprint: WorkspaceAccessAuthorizationFingerprint
    ) {
        guard workspaceAccessAuthorizationFingerprint != fingerprint else { return }
        workspaceAccessAuthorizationFingerprint = fingerprint
        workspaceAccessRefreshRevision &+= 1
        WorkspaceAccessRefreshDiagnostics.record(
            "authorization=\(String(describing: fingerprint)) revision=\(workspaceAccessRefreshRevision)"
        )
    }

    private func resetWorkspaceAccessAuthorizationFingerprint() {
        workspaceAccessAuthorizationFingerprint = nil
    }

    private func publishAuthoritativeBillingRefreshCompletion() {
        authoritativeBillingRefreshRevision &+= 1
        WorkspaceAccessRefreshDiagnostics.record(
            "billing_authoritative_completion revision=\(authoritativeBillingRefreshRevision)"
        )
    }

    private func logDiagnostics(_ message: String) {
        #if DEBUG
        print("[BillingDiagnostics] \(message)")
        print("[BillingDiagnostics] mode=\(configuration.mode.rawValue) enabled=\(configuration.isEnabled) bundle=\(Bundle.main.bundleIdentifier ?? "unknown") api=\(apiBaseURL.absoluteString)")
        print("[BillingDiagnostics] requested=\(configuration.productIds.joined(separator: ",")) returned=\(products.map(\.id).joined(separator: ",")) count=\(products.count)")
        #endif
    }

}
