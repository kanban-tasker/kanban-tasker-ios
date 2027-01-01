import Foundation
import StoreKit

private extension Product {
    nonisolated var billingPeriodLabel: String {
        guard let period = subscription?.subscriptionPeriod else { return String(localized: "One-time") }
        let duration = period.formatted(subscriptionPeriodFormatStyle)
        return String(localized: "Every \(duration)", comment: "Recurring StoreKit billing interval, such as Every one month")
    }
}

struct BillingProduct: Identifiable, Equatable, Sendable {
    enum Kind: String, Sendable {
        case subscription
        case creditPack
    }

    var id: String
    var displayName: String
    var description: String
    var displayPrice: String
    var periodLabel: String
    var kind: Kind = .subscription
    var creditAmount: Int?
}

struct BillingEntitlement: Equatable, Sendable {
    var entitlementId: String
    var productId: String
    var planCode: String?
    var provider: String?
    var pendingProductId: String?
    var pendingPlanCode: String?
    var pendingEffectiveDate: Date?
    var transactionId: String
    var originalTransactionId: String
    var purchaseDate: Date
    var expirationDate: Date?
    var cancelAtPeriodEnd: Bool
    var revocationDate: Date?
    var signedJWS: String?
    var backendSubscriptionStatus: String? = nil

    nonisolated func isActive(at date: Date = Date()) -> Bool {
        if revocationDate != nil {
            return false
        }
        if let expirationDate {
            return expirationDate > date
        }
        return true
    }
}

enum BillingSubscriptionState: Equatable, Sendable {
    case disabled
    case notSubscribed
    case active(BillingEntitlement)
    case expired(BillingEntitlement)
    case revoked(BillingEntitlement)
    case pending

    var isActive: Bool {
        if case .active = self {
            return true
        }
        return false
    }
}

enum BillingPurchaseOutcome: Equatable, Sendable {
    #if DEBUG && STAGING && !BOARDS_COMMUNITY
    case declinedSandboxTest
    #endif
    case finishedEarlierPurchase
    case refreshCanonical(earlier: Bool, proofKey: String)
    case purchased(BillingEntitlement?, entitlementActive: Bool? = nil)
    case userCancelled
    case pending
}

struct BillingCreditPurchaseOutcome: Equatable, Sendable {
    var productId: String
    var planCode: String?
    var credits: Int
    var transactionId: String?
    var deliveryProofKey: String? = nil
}

enum BillingServiceError: LocalizedError, Equatable, Sendable {
    case disabled
    case productUnavailable(String)
    case unverifiedTransaction
    case userCancelled
    case sessionUnavailable
    case authenticatedRequestUnavailable
    case environmentAccessDenied(EnvironmentAccessIssue)
    case backendVerificationFailed(String)
    case purchaseAccountMismatch
    case resolution(AppleResolutionIssue)
    case billingUnavailable(BillingAvailabilityIssue)
    case localStoreKitNotBackendVerifiable(String)

    // Current plan access cannot settle a problem with a specific Apple proof.
    var isTransactionResolutionIssue: Bool {
        switch self {
        case .resolution, .purchaseAccountMismatch: true
        default: false
        }
    }

    var errorDescription: String? {
        switch self {
        case .disabled:
            "Billing is disabled for this build."
        case .productUnavailable(let productId):
            "The product \(productId) is not available in StoreKit."
        case .unverifiedTransaction:
            "StoreKit returned a transaction that could not be verified."
        case .userCancelled:
            "Request cancelled."
        case .sessionUnavailable:
            AuthError.sessionUnavailable.localizedDescription
        case .authenticatedRequestUnavailable:
            AuthError.authenticatedRequestUnavailable.localizedDescription
        case .environmentAccessDenied(let issue):
            issue.message
        case .backendVerificationFailed(let message):
            message
        case .purchaseAccountMismatch:
            "This Apple purchase couldn’t be linked to your signed-in Kanban account. Sign in to the Kanban account used for the purchase. If you deleted that account or need help, contact support. After the account link is resolved, choose Retry activation."
        case .resolution(let issue): issue.localizedDescription
        case .billingUnavailable(let issue):
            issue.message
        case .localStoreKitNotBackendVerifiable(let detail):
            detail.isEmpty
                ? "This local StoreKit purchase cannot be verified by the backend. Use storekitLocal for Xcode local purchase testing, or App Store sandbox/TestFlight for backend Apple verification."
                : "This local StoreKit purchase cannot be verified by the backend. Use storekitLocal for Xcode local purchase testing, or App Store sandbox/TestFlight for backend Apple verification. Backend detail: \(detail)"
        }
    }
}

enum BillingTransactionUpdate: Equatable, Sendable {
    case subscriptionDeliveryChanged
    case entitlement(BillingEntitlement?)
    case confirmedDelivery(proofKey: String)
    case processingFailed(BillingTransactionReconciliationFailure)
}

extension StoreKitProcessedTransaction {
    // This controls account UI reconciliation, not StoreKit verification or finish().
    // A read-only historical acknowledgement didn't change today's plan or credits.
    nonisolated var backgroundBillingUpdate: BillingTransactionUpdate? {
        guard !isReadOnlyHistoricalAcknowledgement else { return nil }
        if let deliveryProofKey { return .confirmedDelivery(proofKey: deliveryProofKey) }
        return .entitlement(nil)
    }
}

protocol BillingService: Sendable {
    func checkPurchaseStatus(productIds: [String], entitlementId: String) async throws -> BillingStatusCheck
    func appleSubscriptionIsVerifiedExpired() async -> Bool
    func subscriptionDeliveryNotice() async -> SubscriptionDeliveryNotice
    func recoverConfirmed(_ offer: AppleRecoveryOffer) async throws
    func loadProducts(productIds: [String]) async throws -> [BillingProduct]
    func purchase(productId: String, entitlementId: String) async throws -> BillingPurchaseOutcome
    func purchaseCreditPack(productId: String) async throws -> BillingCreditPurchaseOutcome
    func restorePurchases() async throws
    func retryActivation(productIds: [String], entitlementId: String) async throws -> BillingEntitlement?
    func currentEntitlement(productIds: [String], entitlementId: String, forceRefresh: Bool) async throws -> BillingEntitlement?
    func transactionUpdates(productIds: [String], entitlementId: String) -> AsyncStream<BillingTransactionUpdate>
    func setTransactionProcessingEnabled(_ enabled: Bool) async -> BillingTransactionReconciliationResult
    /// Changes the account boundary without enumerating StoreKit transactions.
    /// Returns whether the newly authenticated session needs recovery.
    func updateTransactionProcessingSession(_ enabled: Bool) async -> Bool
    func recoverSessionTransactions() async -> BillingTransactionReconciliationResult
    func reconcileAfterMissedPurchase() async -> BillingTransactionReconciliationResult
}

struct BillingStatusCheck: Sendable {
    let entitlement: BillingEntitlement?
    var finishedEarlierPurchase = false
    var hasDeferredHistory = false
    static let historicalMessage = "Earlier purchase completed. No new subscription has started."
}

extension BillingService {
    func checkPurchaseStatus(productIds: [String], entitlementId: String) async throws -> BillingStatusCheck {
        .init(entitlement: try await retryActivation(productIds: productIds, entitlementId: entitlementId))
    }
    func appleSubscriptionIsVerifiedExpired() async -> Bool { false }
    func subscriptionDeliveryNotice() async -> SubscriptionDeliveryNotice { .init() }
    func recoverConfirmed(_ offer: AppleRecoveryOffer) async throws { throw BillingServiceError.resolution(.unsupported) }
    func reconcileAfterMissedPurchase() async -> BillingTransactionReconciliationResult { .init() }
    func setTransactionProcessingEnabled(_ enabled: Bool) async -> BillingTransactionReconciliationResult {
        guard await updateTransactionProcessingSession(enabled) else {
            return BillingTransactionReconciliationResult()
        }
        return await recoverSessionTransactions()
    }

    func updateTransactionProcessingSession(_ enabled: Bool) async -> Bool { false }

    func recoverSessionTransactions() async -> BillingTransactionReconciliationResult {
        BillingTransactionReconciliationResult()
    }
}

actor DisabledBillingService: BillingService {
    func loadProducts(productIds: [String]) async throws -> [BillingProduct] {
        []
    }

    func purchase(productId: String, entitlementId: String) async throws -> BillingPurchaseOutcome {
        throw BillingServiceError.disabled
    }

    func purchaseCreditPack(productId: String) async throws -> BillingCreditPurchaseOutcome {
        throw BillingServiceError.disabled
    }

    func restorePurchases() async throws {
        throw BillingServiceError.disabled
    }

    func retryActivation(productIds: [String], entitlementId: String) async throws -> BillingEntitlement? {
        nil
    }

    func currentEntitlement(productIds: [String], entitlementId: String, forceRefresh: Bool) async throws -> BillingEntitlement? {
        nil
    }

    nonisolated func transactionUpdates(productIds: [String], entitlementId: String) -> AsyncStream<BillingTransactionUpdate> {
        AsyncStream { continuation in
            continuation.finish()
        }
    }
}

actor StoreKitLocalBillingService: BillingService {
    private var productsById: [String: Product] = [:]

    func loadProducts(productIds: [String]) async throws -> [BillingProduct] {
        let products = try await Product.products(for: productIds)
        Self.logDiagnostics("local loadProducts requested=\(productIds.joined(separator: ",")) returned=\(products.map(\.id).joined(separator: ",")) count=\(products.count)")
        productsById = Dictionary(uniqueKeysWithValues: products.map { ($0.id, $0) })
        return products
            .map(Self.billingProduct)
            .sorted { lhs, rhs in
                let leftIndex = productIds.firstIndex(of: lhs.id) ?? productIds.endIndex
                let rightIndex = productIds.firstIndex(of: rhs.id) ?? productIds.endIndex
                return leftIndex < rightIndex
            }
    }

    func purchase(productId: String, entitlementId: String) async throws -> BillingPurchaseOutcome {
        let product: Product
        if let cached = productsById[productId] {
            product = cached
        } else if let loaded = try await Product.products(for: [productId]).first {
            productsById[productId] = loaded
            product = loaded
        } else {
            throw BillingServiceError.productUnavailable(productId)
        }

        let result = try await product.purchase()
        switch result {
        case .success(let verification):
            let entitlement = try Self.entitlement(from: verification, entitlementId: entitlementId)
            let transaction = try Self.verified(verification)
            Self.logDiagnostics("local purchase success product=\(transaction.productID) environment=\(transaction.environment.rawValue)")
            await transaction.finish()
            return .purchased(entitlement)
        case .userCancelled:
            Self.logDiagnostics("local purchase cancelled product=\(productId)")
            return .userCancelled
        case .pending:
            Self.logDiagnostics("local purchase pending product=\(productId)")
            return .pending
        @unknown default:
            return .pending
        }
    }

    func purchaseCreditPack(productId: String) async throws -> BillingCreditPurchaseOutcome {
        let product: Product
        if let cached = productsById[productId] {
            product = cached
        } else if let loaded = try await Product.products(for: [productId]).first {
            productsById[productId] = loaded
            product = loaded
        } else {
            throw BillingServiceError.productUnavailable(productId)
        }

        let result = try await product.purchase()
        switch result {
        case .success(let verification):
            let transaction = try Self.verified(verification)
            Self.logDiagnostics("local credit purchase success product=\(transaction.productID) environment=\(transaction.environment.rawValue)")
            await transaction.finish()
            return BillingCreditPurchaseOutcome(
                productId: transaction.productID,
                planCode: Self.planCode(for: transaction.productID),
                credits: Self.creditAmount(for: transaction.productID),
                transactionId: String(transaction.id)
            )
        case .userCancelled:
            Self.logDiagnostics("local credit purchase cancelled product=\(productId)")
            throw BillingServiceError.userCancelled
        case .pending:
            Self.logDiagnostics("local credit purchase pending product=\(productId)")
            throw BillingServiceError.backendVerificationFailed("Credit pack purchase is pending approval.")
        @unknown default:
            throw BillingServiceError.backendVerificationFailed("Credit pack purchase is pending approval.")
        }
    }

    func restorePurchases() async throws {
        do {
            try await AppStore.sync()
        } catch {
            if Self.isUserCancelled(error) {
                throw BillingServiceError.userCancelled
            }
            throw error
        }
    }

    func retryActivation(productIds: [String], entitlementId: String) async throws -> BillingEntitlement? {
        try await currentEntitlement(productIds: productIds, entitlementId: entitlementId, forceRefresh: true)
    }

    func currentEntitlement(productIds: [String], entitlementId: String, forceRefresh: Bool) async throws -> BillingEntitlement? {
        var bestEntitlement: BillingEntitlement?
        for await verification in Transaction.currentEntitlements {
            let entitlement = try Self.entitlement(from: verification, entitlementId: entitlementId)
            guard productIds.contains(entitlement.productId) else {
                continue
            }
            if let current = bestEntitlement {
                if entitlement.purchaseDate > current.purchaseDate {
                    bestEntitlement = entitlement
                }
            } else {
                bestEntitlement = entitlement
            }
        }
        return bestEntitlement
    }

    nonisolated func transactionUpdates(productIds: [String], entitlementId: String) -> AsyncStream<BillingTransactionUpdate> {
        AsyncStream { continuation in
            let task = Task {
                for await verification in Transaction.updates {
                    do {
                        let entitlement = try Self.entitlement(from: verification, entitlementId: entitlementId)
                        guard productIds.contains(entitlement.productId) else {
                            continue
                        }
                        Self.logDiagnostics("local transaction update product=\(entitlement.productId)")
                        let transaction = try Self.verified(verification)
                        await transaction.finish()
                        continuation.yield(.entitlement(entitlement))
                    } catch {
                        continue
                    }
                }
                continuation.finish()
            }
            continuation.onTermination = { _ in task.cancel() }
        }
    }

    nonisolated private static func billingProduct(_ product: Product) -> BillingProduct {
        let isCreditPack = product.subscription == nil
        return BillingProduct(
            id: product.id,
            displayName: isCreditPack ? creditDisplayName(for: product.id, fallback: product.displayName) : product.displayName,
            description: product.description,
            displayPrice: product.displayPrice,
            periodLabel: product.billingPeriodLabel,
            kind: isCreditPack ? .creditPack : .subscription,
            creditAmount: isCreditPack ? creditAmount(for: product.id) : nil
        )
    }

    nonisolated private static func logDiagnostics(_ message: String) {
        #if DEBUG
        print("[BillingDiagnostics] \(message)")
        #endif
    }

    nonisolated private static func creditAmount(for productId: String) -> Int {
        if productId.contains("1500") { return 1500 }
        if productId.contains("500") { return 500 }
        return 0
    }

    nonisolated private static func creditDisplayName(for productId: String, fallback: String) -> String {
        let credits = creditAmount(for: productId)
        guard credits > 0 else { return fallback }
        return credits >= 1000 ? "\(credits.formatted()) AI Credits" : "\(credits) AI Credits"
    }

    nonisolated private static func planCode(for productId: String) -> String? {
        if productId.contains("1500") { return "ai_credits_1500" }
        if productId.contains("500") { return "ai_credits_500" }
        return nil
    }

    nonisolated private static func entitlement(
        from verification: VerificationResult<Transaction>,
        entitlementId: String
    ) throws -> BillingEntitlement {
        let transaction = try verified(verification)
        return BillingEntitlement(
            entitlementId: entitlementId,
            productId: transaction.productID,
            planCode: nil,
            provider: "apple",
            pendingProductId: nil,
            pendingPlanCode: nil,
            pendingEffectiveDate: nil,
            transactionId: String(transaction.id),
            originalTransactionId: String(transaction.originalID),
            purchaseDate: transaction.purchaseDate,
            expirationDate: transaction.expirationDate,
            cancelAtPeriodEnd: false,
            revocationDate: transaction.revocationDate,
            signedJWS: verification.jwsRepresentation
        )
    }

    nonisolated private static func isUserCancelled(_ error: any Error) -> Bool {
        if case StoreKitError.userCancelled = error {
            return true
        }
        return error.localizedDescription.localizedCaseInsensitiveContains("cancel")
    }

    nonisolated private static func verified<T>(_ verification: VerificationResult<T>) throws -> T {
        switch verification {
        case .verified(let value):
            return value
        case .unverified:
            throw BillingServiceError.unverifiedTransaction
        }
    }
}

actor BackendVerifiedAppleBillingService: BillingService {
    private let api: any KanbanAPIProviding
    private let transactionCoordinator: StoreKitTransactionCoordinator
    private let coordinatorConfigurationKey: String
    private let deployment: URL
    private let subscriptionProductIds: [String]
    private let creditProductIds: [String]
    private var productsById: [String: Product] = [:]
#if DEBUG
    private var didInspectSubscriptionBinding = false
#endif

    init(
        api: any KanbanAPIProviding,
        transactionCoordinator: StoreKitTransactionCoordinator,
        coordinatorConfigurationKey: String,
        subscriptionProductIds: [String],
        creditProductIds: [String],
        deployment: URL
    ) {
        self.api = api
        self.transactionCoordinator = transactionCoordinator
        self.coordinatorConfigurationKey = coordinatorConfigurationKey
        self.deployment = deployment
        self.subscriptionProductIds = subscriptionProductIds
        self.creditProductIds = creditProductIds
    }

    func loadProducts(productIds: [String]) async throws -> [BillingProduct] {
        let products = try await Product.products(for: productIds)
        Self.logDiagnostics("backend loadProducts requested=\(productIds.joined(separator: ",")) returned=\(products.map(\.id).joined(separator: ",")) count=\(products.count)")
        productsById = Dictionary(uniqueKeysWithValues: products.map { ($0.id, $0) })
#if DEBUG
        if StoreKitBindingInvestigation.enabled,
           ProcessInfo.processInfo.environment["KT_STOREKIT_READONLY_STATUS"] == "1",
           !didInspectSubscriptionBinding {
            didInspectSubscriptionBinding = true
            await inspectSubscriptionBinding(products)
        }
#endif
        return products
            .map(Self.billingProduct)
            .sorted { lhs, rhs in
                let leftIndex = productIds.firstIndex(of: lhs.id) ?? productIds.endIndex
                let rightIndex = productIds.firstIndex(of: rhs.id) ?? productIds.endIndex
                return leftIndex < rightIndex
            }
    }

    func purchase(productId: String, entitlementId: String) async throws -> BillingPurchaseOutcome {
        let product: Product
        if let cached = productsById[productId] {
            product = cached
        } else if let loaded = try await Product.products(for: [productId]).first {
            productsById[productId] = loaded
            product = loaded
        } else {
            throw BillingServiceError.productUnavailable(productId)
        }

        Self.logDiagnostics("backend purchase starting StoreKit purchase product=\(productId)")
        #if DEBUG && STAGING && !BOARDS_COMMUNITY
        let (appAccountToken, generation) = try await transactionCoordinator.stagingSubscriptionSession(
            productID: productId, configurationKey: coordinatorConfigurationKey, deployment: deployment
        )
        #else
        let (appAccountToken, generation) = try await transactionCoordinator.purchaseSession()
        #endif
        let purchaseStartedAt = Date()
        let result = try await product.purchase(options: [.appAccountToken(appAccountToken)])
        switch result {
        case .success(let verification):
            let transaction = try Self.verified(verification)
            Self.logDiagnostics("backend purchase StoreKit success product=\(transaction.productID) environment=\(transaction.environment.rawValue)")
#if DEBUG
            await diagnosePurchaseBinding(transaction, suppliedToken: appAccountToken)
#endif
            try await transactionCoordinator.checkSession(generation)
            let processed = try await transactionCoordinator.processDirect(
                StoreKitTransactionPayload(verification: verification), expectedGeneration: generation,
                purchaseStartedAt: purchaseStartedAt
            )
            if processed.finishedForDeletedOwner { return .finishedEarlierPurchase }
            #if DEBUG && STAGING && !BOARDS_COMMUNITY
            if processed.exactDisposition == StoreKitProcessedTransaction.sandboxDecline { return .declinedSandboxTest }
            #endif
            if let key = processed.deliveryProofKey {
                return .refreshCanonical(earlier: processed.exactDisposition == "expired_previously_delivered", proofKey: key)
            }
            return .purchased(nil, entitlementActive: processed.response?.legacySubscriptionActive)
        case .userCancelled:
            Self.logDiagnostics("backend purchase cancelled product=\(productId)")
            return .userCancelled
        case .pending:
            Self.logDiagnostics("backend purchase pending product=\(productId)")
            return .pending
        @unknown default:
            return .pending
        }
    }

    func purchaseCreditPack(productId: String) async throws -> BillingCreditPurchaseOutcome {
        let product: Product
        if let cached = productsById[productId] {
            product = cached
        } else if let loaded = try await Product.products(for: [productId]).first {
            productsById[productId] = loaded
            product = loaded
        } else {
            throw BillingServiceError.productUnavailable(productId)
        }

        let availability = try await api.getAiAvailability()
        guard availability.available else { throw AiRegionUnavailableError(availability: availability) }
        let (appAccountToken, generation) = try await transactionCoordinator.purchaseSession()
        let result = try await product.purchase(options: [.appAccountToken(appAccountToken)])
        switch result {
        case .success(let verification):
            let transaction = try Self.verified(verification)
            Self.logDiagnostics("backend credit purchase StoreKit success product=\(transaction.productID) environment=\(transaction.environment.rawValue)")
            try await transactionCoordinator.checkSession(generation)
            let processed = try await transactionCoordinator.processDirect(
                StoreKitTransactionPayload(verification: verification), expectedGeneration: generation
            )
            let response = processed.response
            if processed.exactDisposition != nil {
                return BillingCreditPurchaseOutcome(productId: transaction.productID, planCode: nil, credits: 0,
                                                    transactionId: String(transaction.id), deliveryProofKey: processed.deliveryProofKey)
            }
            guard let response else { throw BillingServiceError.resolution(.unsupported) }
            return BillingCreditPurchaseOutcome(
                productId: response.productId ?? transaction.productID,
                planCode: response.planCode,
                credits: Self.creditAmount(for: response.planCode),
                transactionId: response.transactionId ?? String(transaction.id)
            )
        case .userCancelled:
            Self.logDiagnostics("backend credit purchase cancelled product=\(productId)")
            throw BillingServiceError.userCancelled
        case .pending:
            Self.logDiagnostics("backend credit purchase pending product=\(productId)")
            throw BillingServiceError.backendVerificationFailed("Credit pack purchase is pending approval.")
        @unknown default:
            throw BillingServiceError.backendVerificationFailed("Credit pack purchase is pending approval.")
        }
    }

    func restorePurchases() async throws {
        await configureCoordinator()
        do {
            try await transactionCoordinator.sync()
        } catch {
            if Self.isUserCancelled(error) {
                throw BillingServiceError.userCancelled
            }
            throw error
        }
    }

    func retryActivation(productIds: [String], entitlementId: String) async throws -> BillingEntitlement? {
        try await checkPurchaseStatus(productIds: productIds, entitlementId: entitlementId).entitlement
    }

    func checkPurchaseStatus(productIds: [String], entitlementId: String) async throws -> BillingStatusCheck {
        await configureCoordinator()
        let result = await transactionCoordinator.retryActivation()
        if let failure = result.failureRequiringActivationRecovery {
            throw failure.billingServiceError
        }
        let entitlement = try await currentEntitlement(
            productIds: productIds,
            entitlementId: entitlementId,
            forceRefresh: true
        )
        return .init(entitlement: entitlement,
                     finishedEarlierPurchase: result.processed.contains(where: \.finishedForDeletedOwner),
                     hasDeferredHistory: result.hasDeferredHistory)
    }

    func currentEntitlement(productIds: [String], entitlementId: String, forceRefresh: Bool) async throws -> BillingEntitlement? {
        let status = try await api.getBillingStatus(refresh: forceRefresh)
        _ = try? await api.getBillingEntitlements(refresh: forceRefresh)
        return Self.entitlement(from: status, entitlementId: entitlementId, productIds: productIds)
    }

    nonisolated func transactionUpdates(productIds: [String], entitlementId: String) -> AsyncStream<BillingTransactionUpdate> {
        AsyncStream { continuation in
            let task = Task {
                let events = await transactionCoordinator.events()
                await configureCoordinator()
                for await event in events {
                    switch event {
                    case .subscriptionDeliveryChanged:
                        continuation.yield(.subscriptionDeliveryChanged)
                    case .processed(let transaction):
                        if let update = transaction.backgroundBillingUpdate { continuation.yield(update) }
                    case .processingFailed(let failure):
                        continuation.yield(.processingFailed(failure))
                    }
                }
                continuation.finish()
            }
            continuation.onTermination = { _ in task.cancel() }
        }
    }

    func updateTransactionProcessingSession(_ enabled: Bool) async -> Bool {
        await configureCoordinator()
        return await transactionCoordinator.updateAuthentication(enabled)
    }

    func recoverSessionTransactions() async -> BillingTransactionReconciliationResult {
        await transactionCoordinator.discoverAndReconcile()
    }

    func subscriptionDeliveryNotice() async -> SubscriptionDeliveryNotice {
        await transactionCoordinator.deliveryNotice
    }

    func recoverConfirmed(_ offer: AppleRecoveryOffer) async throws {
        try await transactionCoordinator.recoverConfirmed(offer)
    }

    func reconcileAfterMissedPurchase() async -> BillingTransactionReconciliationResult {
        await transactionCoordinator.reconcileAfterMissedPurchase()
    }

    func appleSubscriptionIsVerifiedExpired() async -> Bool {
        // A support grant describes Kanban access, not the state of the Apple ID.
        // Read current group status only. An empty, mixed, or unverifiable result
        // is not evidence of expiry. Never sync, buy, or enumerate history here.
        do {
            let ids = Set(subscriptionProductIds)
            let products = try await Product.products(for: Array(ids))
            guard !ids.isEmpty, Set(products.map(\.id)) == ids else { return false }
            var groups = Set<String>()
            var sawExpired = false
            for product in products {
                guard let subscription = product.subscription else { return false }
                guard groups.insert(subscription.subscriptionGroupID).inserted else { continue }
                for status in try await subscription.status {
                    let txn = try Self.verified(status.transaction)
                    _ = try Self.verified(status.renewalInfo)
                    guard status.state == .expired, txn.revocationDate == nil,
                          txn.expirationDate.map({ $0 <= Date() }) == true else { return false }
                    if ids.contains(txn.productID), txn.ownershipType == .purchased { sawExpired = true }
                }
            }
            return sawExpired
        } catch { return false }
    }

    nonisolated private static func billingProduct(_ product: Product) -> BillingProduct {
        let isCreditPack = product.subscription == nil
        return BillingProduct(
            id: product.id,
            displayName: isCreditPack ? creditDisplayName(for: product.id, fallback: product.displayName) : product.displayName,
            description: product.description,
            displayPrice: product.displayPrice,
            periodLabel: product.billingPeriodLabel,
            kind: isCreditPack ? .creditPack : .subscription,
            creditAmount: isCreditPack ? creditAmount(for: product.id) : nil
        )
    }

    nonisolated private static func logDiagnostics(_ message: String) {
        #if DEBUG
        print("[BillingDiagnostics] \(message)")
        #endif
    }

    private func configureCoordinator() async {
        await transactionCoordinator.configure(
            api: api,
            configurationKey: coordinatorConfigurationKey,
            subscriptionProductIds: subscriptionProductIds,
            creditProductIds: creditProductIds,
            deployment: deployment
        )
    }

#if DEBUG
    // Explicit local diagnosis only: bounded product status/latest reads, never
    // full history, purchase, sync, finish, or backend transaction verification.
    private func inspectSubscriptionBinding(_ products: [Product]) async {
        do {
            let before = try await api.getBillingStatus(refresh: false)
            let context = try await api.getApplePurchaseContext()
            for product in products where subscriptionProductIds.contains(product.id) {
                try Task.checkCancellation()
                guard let subscription = product.subscription else { continue }
                let statuses = try await subscription.status
                StoreKitBindingInvestigation.log("readonly product=\(product.id) statusCount=\(statuses.count)")
                for status in statuses {
                    let transaction = try Self.verified(status.transaction)
                    let renewal = try Self.verified(status.renewalInfo)
                    StoreKitBindingInvestigation.log("readonly source=subscriptionStatus state=\(status.state.rawValue) transaction=\(transaction.id) original=\(transaction.originalID) purchase=\(transaction.purchaseDate.ISO8601Format()) expiration=\(transaction.expirationDate?.ISO8601Format() ?? "none") environment=\(transaction.environment.rawValue) willAutoRenew=\(renewal.willAutoRenew) tokenPresent=\(transaction.appAccountToken != nil) tokenMatchesContext=\(transaction.appAccountToken == context.appAccountToken)")
                }
                if let result = await Transaction.latest(for: product.id) {
                    let transaction = try Self.verified(result)
                    StoreKitBindingInvestigation.log("readonly source=latest transaction=\(transaction.id) original=\(transaction.originalID) purchase=\(transaction.purchaseDate.ISO8601Format()) expiration=\(transaction.expirationDate?.ISO8601Format() ?? "none") environment=\(transaction.environment.rawValue) tokenPresent=\(transaction.appAccountToken != nil) tokenMatchesContext=\(transaction.appAccountToken == context.appAccountToken)")
                } else {
                    StoreKitBindingInvestigation.log("readonly source=latest result=none")
                }
            }
            let after = try await api.getBillingStatus(refresh: false)
            let fresh = try await api.getApplePurchaseContext()
            StoreKitBindingInvestigation.log("readonly accountIdentityStable=\(before.accountId == after.accountId && before.productCode == after.productCode) contextStable=\(context.appAccountToken == fresh.appAccountToken)")
        } catch {
            StoreKitBindingInvestigation.log("readonly inspection=incomplete")
        }
    }

    // Local, opt-in investigation only. Never log token values or signed payloads.
    private func diagnosePurchaseBinding(_ transaction: Transaction, suppliedToken: UUID) async {
        guard StoreKitBindingInvestigation.enabled else { return }
        StoreKitBindingInvestigation.log("direct returnedTokenPresent=\(transaction.appAccountToken != nil) returnedMatchesSupplied=\(transaction.appAccountToken == suppliedToken)")
        do {
            let context = try await api.getApplePurchaseContext()
            StoreKitBindingInvestigation.log("direct suppliedMatchesFreshContext=\(context.appAccountToken == suppliedToken) returnedMatchesFreshContext=\(transaction.appAccountToken == context.appAccountToken)")
        } catch {
            StoreKitBindingInvestigation.log("direct freshContextComparison=unavailable")
        }
    }
#endif

    nonisolated private static func creditAmount(for productIdOrPlan: String) -> Int {
        if productIdOrPlan.contains("1500") { return 1500 }
        if productIdOrPlan.contains("500") { return 500 }
        return 0
    }

    nonisolated private static func creditDisplayName(for productId: String, fallback: String) -> String {
        let credits = creditAmount(for: productId)
        guard credits > 0 else { return fallback }
        return credits >= 1000 ? "\(credits.formatted()) AI Credits" : "\(credits) AI Credits"
    }

    nonisolated private static func entitlement(
        from status: BackendBillingStatus,
        entitlementId: String,
        productIds: [String]
    ) -> BillingEntitlement? {
        guard let planCode = status.planCode else {
            return nil
        }
        let productId = productId(for: planCode, productIds: productIds)
        return BillingEntitlement(
            entitlementId: entitlementId,
            productId: productId,
            planCode: planCode,
            provider: status.provider,
            pendingProductId: status.pendingProductId ?? status.pendingPlanCode.flatMap { Self.productId(for: $0, productIds: productIds) },
            pendingPlanCode: status.pendingPlanCode,
            pendingEffectiveDate: status.pendingEffectiveDate,
            transactionId: status.accountId,
            originalTransactionId: status.accountId,
            purchaseDate: Date(),
            expirationDate: status.currentPeriodEnd,
            cancelAtPeriodEnd: status.cancelAtPeriodEnd,
            revocationDate: nil,
            signedJWS: nil,
            backendSubscriptionStatus: status.subscriptionStatus
        )
    }

    nonisolated private static func isUserCancelled(_ error: any Error) -> Bool {
        if case StoreKitError.userCancelled = error {
            return true
        }
        return error.localizedDescription.localizedCaseInsensitiveContains("cancel")
    }

    nonisolated private static func productId(for planCode: String, productIds: [String]) -> String {
        let lowerPlan = planCode.lowercased()
        if lowerPlan.contains("year"), let yearly = productIds.first(where: { $0.lowercased().contains("year") }) {
            return yearly
        }
        if lowerPlan.contains("month"), let monthly = productIds.first(where: { $0.lowercased().contains("month") }) {
            return monthly
        }
        return productIds.first ?? planCode
    }

    nonisolated private static func verified<T>(_ verification: VerificationResult<T>) throws -> T {
        switch verification {
        case .verified(let value):
            return value
        case .unverified:
            throw BillingServiceError.unverifiedTransaction
        }
    }
}
