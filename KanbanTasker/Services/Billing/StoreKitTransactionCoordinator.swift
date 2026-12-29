import Foundation
import StoreKit
import CryptoKit

#if DEBUG
nonisolated enum StoreKitBindingInvestigation {
    static var enabled: Bool { ProcessInfo.processInfo.environment["KT_STOREKIT_BINDING_DIAGNOSTICS"] == "1" }

    static func log(_ message: String) {
        guard enabled else { return }
        print("[StoreKitBindingInvestigation] \(Date().ISO8601Format()) \(message)")
    }
}
#endif

struct StoreKitTransactionPayload: @unchecked Sendable {
    var id: String
    var originalId: String
    var productId: String
    var purchaseDate: Date
    var environment: AppStore.Environment
    var signedTransactionInfo: String
    var productType: String? = nil
    var expiry: Date? = nil
    var purchased = false
    var revoked = false
    var upgraded = false
    #if DEBUG && STAGING && !BOARDS_COMMUNITY
    var appAccountToken: UUID?
    #endif
    private let finishAction: @Sendable () async -> Void

    nonisolated init(
        id: String,
        originalId: String,
        productId: String,
        purchaseDate: Date,
        environment: AppStore.Environment,
        signedTransactionInfo: String,
        finishAction: @escaping @Sendable () async -> Void
    ) {
        self.id = id
        self.originalId = originalId
        self.productId = productId
        self.purchaseDate = purchaseDate
        self.environment = environment
        self.signedTransactionInfo = signedTransactionInfo
        self.finishAction = finishAction
    }

    nonisolated static func verifiedValue<T>(_ result: VerificationResult<T>) throws -> T {
        guard case .verified(let value) = result else { throw BillingServiceError.unverifiedTransaction }
        return value
    }

    nonisolated init(verification: VerificationResult<Transaction>, source: String = "directPurchase") throws {
        let transaction = try Self.verifiedValue(verification)
#if DEBUG
        StoreKitBindingInvestigation.log("source=\(source) transaction=\(transaction.id) original=\(transaction.originalID) product=\(transaction.productID) purchase=\(transaction.purchaseDate.ISO8601Format()) expiration=\(transaction.expirationDate?.ISO8601Format() ?? "none") environment=\(transaction.environment.rawValue)")
#endif
        self.init(
            id: String(transaction.id),
            originalId: String(transaction.originalID),
            productId: transaction.productID,
            purchaseDate: transaction.purchaseDate,
            environment: transaction.environment,
            signedTransactionInfo: verification.jwsRepresentation,
            finishAction: { await transaction.finish() }
        )
        productType = transaction.productType == .autoRenewable ? "Auto-Renewable Subscription"
            : transaction.productType == .consumable ? "Consumable" : nil
        expiry = transaction.expirationDate
        purchased = transaction.ownershipType == .purchased
        revoked = transaction.revocationDate != nil
        upgraded = transaction.isUpgraded
        #if DEBUG && STAGING && !BOARDS_COMMUNITY
        appAccountToken = transaction.appAccountToken
        #endif
    }

    nonisolated func finish() async {
        await finishAction()
    }
}

protocol StoreKitTransactionSource: Sendable {
    #if DEBUG && STAGING && !BOARDS_COMMUNITY
    nonisolated var confirmsDeclinedSandboxTests: Bool { get }
    #endif
    nonisolated func updates() -> AsyncStream<StoreKitTransactionPayload>
    nonisolated func currentEntitlements() async -> [StoreKitTransactionPayload]
    nonisolated func unfinished() async -> [StoreKitTransactionPayload]
    nonisolated func sync() async throws
}

struct LiveStoreKitTransactionSource: StoreKitTransactionSource {
    #if DEBUG && STAGING && !BOARDS_COMMUNITY
    // Deliberately process-local. Never persist this choice or read it from preferences.
    nonisolated var confirmsDeclinedSandboxTests: Bool {
        ProcessInfo.processInfo.arguments.contains("-KTConfirmDeclinedSandboxTests")
    }
    #endif
    nonisolated func updates() -> AsyncStream<StoreKitTransactionPayload> {
        AsyncStream { continuation in
            let task = Task {
                for await verification in Transaction.updates {
                    guard let payload = try? StoreKitTransactionPayload(verification: verification, source: "updates") else {
                        continue
                    }
                    continuation.yield(payload)
                }
                continuation.finish()
            }
            continuation.onTermination = { _ in task.cancel() }
        }
    }

    nonisolated func currentEntitlements() async -> [StoreKitTransactionPayload] {
        var payloads: [StoreKitTransactionPayload] = []
        for await verification in Transaction.currentEntitlements {
            if let payload = try? StoreKitTransactionPayload(verification: verification, source: "currentEntitlements") {
                payloads.append(payload)
            }
        }
        return payloads
    }

    nonisolated func unfinished() async -> [StoreKitTransactionPayload] {
        var payloads: [StoreKitTransactionPayload] = []
        for await verification in Transaction.unfinished {
            if let payload = try? StoreKitTransactionPayload(verification: verification, source: "unfinished") {
                payloads.append(payload)
            }
        }
        return payloads
    }

    nonisolated func sync() async throws {
        try await AppStore.sync()
    }
}

struct StoreKitProcessedTransaction: Equatable, Sendable {
    nonisolated static let historicalCompletion = "historical_delivery_acknowledged"
    nonisolated var finishedForDeletedOwner: Bool { exactDisposition == Self.historicalCompletion }
    #if DEBUG && STAGING && !BOARDS_COMMUNITY
    nonisolated static let sandboxDecline = "sandbox_test_declined"
    #endif
    nonisolated var finishedWithoutGrant: Bool {
        #if DEBUG && STAGING && !BOARDS_COMMUNITY
        if exactDisposition == Self.sandboxDecline { return true }
        #endif
        return finishedForDeletedOwner
    }
    nonisolated enum Kind: Equatable, Sendable {
        case subscription
        case creditPack
    }

    var transactionId: String
    var productId: String
    var kind: Kind
    var response: AppleTransactionVerifyResponse?
    var exactDisposition: String? = nil
    var deliveryProofKey: String? = nil
    // Only a validated server decision about a past period, never local expiry alone.
    var isReadOnlyHistoricalAcknowledgement = false
}

enum StoreKitTransactionCoordinatorEvent: Equatable, Sendable {
    case subscriptionDeliveryChanged
    case processed(StoreKitProcessedTransaction)
    case processingFailed(BillingTransactionReconciliationFailure)
}

enum BillingTransactionReconciliationFailure: Equatable, Sendable {
    case environmentAccessDenied(EnvironmentAccessIssue)
    case sessionUnavailable
    case authenticatedRequestUnavailable
    case billingUnavailable(BillingAvailabilityIssue)
    case localStoreKitNotBackendVerifiable(String)
    case verificationFailed(String)
    case resolution(AppleResolutionIssue)
    case purchaseAccountMismatch

    nonisolated var billingServiceError: BillingServiceError {
        switch self {
        case .environmentAccessDenied(let issue):
            .environmentAccessDenied(issue)
        case .sessionUnavailable:
            .sessionUnavailable
        case .authenticatedRequestUnavailable:
            .authenticatedRequestUnavailable
        case .billingUnavailable(let issue):
            .billingUnavailable(issue)
        case .localStoreKitNotBackendVerifiable(let detail):
            .localStoreKitNotBackendVerifiable(detail)
        case .verificationFailed(let message):
            .backendVerificationFailed(message)
        case .resolution(let issue):
            .resolution(issue)
        case .purchaseAccountMismatch:
            .purchaseAccountMismatch
        }
    }

    fileprivate nonisolated var precedence: Int {
        switch self {
        case .environmentAccessDenied:
            0
        case .sessionUnavailable:
            1
        case .authenticatedRequestUnavailable:
            2
        case .billingUnavailable:
            3
        case .resolution(.offer), .resolution(.review):
            4
        case .purchaseAccountMismatch, .resolution(.differentOwner), .resolution(.unknownOwner):
            5
        case .localStoreKitNotBackendVerifiable:
            6
        case .verificationFailed, .resolution:
            7
        }
    }

    nonisolated var requiresRecoveryEvenAfterProcessingAnotherTransaction: Bool {
        switch self {
        case .environmentAccessDenied, .sessionUnavailable, .authenticatedRequestUnavailable, .billingUnavailable:
            true
        case .resolution(.offer), .resolution(.review), .purchaseAccountMismatch, .resolution(.differentOwner), .resolution(.unknownOwner):
            true
        case .localStoreKitNotBackendVerifiable, .verificationFailed, .resolution:
            false
        }
    }
}

struct BillingTransactionReconciliationResult: Equatable, Sendable {
    var processed: [StoreKitProcessedTransaction] = []
    var hasDeferredHistory = false
    var lastFailure: BillingTransactionReconciliationFailure?

    nonisolated var processedCount: Int { processed.count }

    nonisolated var failureRequiringActivationRecovery: BillingTransactionReconciliationFailure? {
        guard let lastFailure else { return nil }
        guard processed.allSatisfy(\.isReadOnlyHistoricalAcknowledgement)
                || lastFailure.requiresRecoveryEvenAfterProcessingAnotherTransaction else {
            return nil
        }
        return lastFailure
    }

    nonisolated mutating func record(_ failure: BillingTransactionReconciliationFailure) {
        guard let existing = lastFailure else {
            lastFailure = failure
            return
        }
        if case .resolution(.offer(let next)) = failure, case .resolution(.offer(let old)) = existing,
           next.supersedes(old) {
            lastFailure = failure
        } else if failure.precedence < existing.precedence {
            lastFailure = failure
        }
    }
}

actor StoreKitTransactionCoordinator {
    typealias VerificationHandler = @Sendable (String, String) async throws -> AppleTransactionVerifyResponse

    private let source: any StoreKitTransactionSource
    private var api: (any AppleTransactionServicing)?
    private var deployment: URL?
    private var contextTask: Task<ApplePurchaseContextResponse?, Error>?
    private var contextInFlight = false
    private var rejectionCache: AppleBindingRejectionCache?
    private var seenProofs = Set<String>()
    private var verifyAttempts = Set<String>()
    private var offers: [UUID: (AppleRecoveryOffer, StoreKitTransactionPayload)] = [:]
    private var applyingMissed: UUID?
    private var linkingTicket: UUID?
    var isLinkingSubscription: Bool { linkingTicket != nil }
    private let wait: @Sendable (TimeInterval) async throws -> Void
    private let resolverTime: @Sendable () -> TimeInterval
    private var resolverCooldown: (scope: String, until: TimeInterval)?
    private var verifier: VerificationHandler?
    private var configurationKey: String?
    private var subscriptionProductIds = Set<String>()
    private var creditProductIds = Set<String>()
    private var isAuthenticated = false
    private var configurationGeneration = 0
    private var updatesTask: Task<Void, Never>?
    private var pendingUpdates: [String: StoreKitTransactionPayload] = [:]
    // An explicit Restore or status check can join a read already running at startup.
    // Keep a single owner of verification and finish(), even if the UI stops waiting.
    private nonisolated struct Flight {
        let task: Task<StoreKitProcessedTransaction, Error>
        let startedByExplicitCheck: Bool
        var delayedHistory = false
        var detachedHistory: Bool { delayedHistory && startedByExplicitCheck }
        var waiters: [CheckedContinuation<StoreKitProcessedTransaction, Error>] = []
    }
    private nonisolated struct DeferredHistory: Error {}
    private var inFlight: [String: Flight] = [:]
    private var completed: [String: StoreKitProcessedTransaction] = [:]
    // StoreKit can re-sign the same transaction. Each proof must resolve independently,
    // but acknowledging that same period to StoreKit is one operation per session.
    private var historicalFinishes: [String: Task<Void, Error>] = [:]
    // Session-local, bounded negative cache, NOT acknowledgement or ownership state.
    // No receipts/tokens are persisted. A changed signed transaction, new account/config,
    // explicit recovery, or a fresh app session permits verification again.
    private var ownershipRejections: [String: SHA256.Digest] = [:]
    private var ownershipRejectionOrder: [String] = []
    // Presentation only, rebuilt from unfinished transactions on launch. A renewal
    // in the same chain is not proof of delivery for a different paid period.
    private var unresolvedPeriods: [String: AppleResolutionIssue] = [:]
    var hasUnconfirmedSubscriptionDelivery: Bool { !unresolvedPeriods.isEmpty }
    var deliveryNotice: SubscriptionDeliveryNotice {
        .init(unconfirmed: hasUnconfirmedSubscriptionDelivery,
              ownership: AppleResolutionIssue.ownershipGuidancePriority.first(where: unresolvedPeriods.values.contains))
    }
    private let ownershipRejectionLimit = 256
    private var eventContinuations: [UUID: AsyncStream<StoreKitTransactionCoordinatorEvent>.Continuation] = [:]

    init(
        source: any StoreKitTransactionSource = LiveStoreKitTransactionSource(),
        verifier: VerificationHandler? = nil,
        subscriptionProductIds: Set<String> = [],
        creditProductIds: Set<String> = [],
        resolverTime: @escaping @Sendable () -> TimeInterval = { ProcessInfo.processInfo.systemUptime },
        wait: @escaping @Sendable (TimeInterval) async throws -> Void = { try await Task.sleep(for: .seconds($0)) }
    ) {
        self.source = source
        self.wait = wait
        self.resolverTime = resolverTime
        self.verifier = verifier
        self.subscriptionProductIds = subscriptionProductIds
        self.creditProductIds = creditProductIds
    }

    func start() {
        startUpdatesIfNeeded()
    }

    func configure(
        api: any AppleTransactionServicing,
        configurationKey: String,
        subscriptionProductIds: [String],
        creditProductIds: [String],
        deployment: URL? = nil
    ) {
        let subscriptions = Set(subscriptionProductIds)
        let credits = Set(creditProductIds)
        guard self.configurationKey != configurationKey
                || self.deployment != deployment
                || self.subscriptionProductIds != subscriptions
                || self.creditProductIds != credits
                || verifier == nil
        else {
            startUpdatesIfNeeded()
            return
        }

        configurationGeneration += 1
        resetResolutionSession()
        self.api = api
        self.deployment = deployment
        self.configurationKey = configurationKey
        self.subscriptionProductIds = subscriptions
        self.creditProductIds = credits
        isAuthenticated = false
        pendingUpdates = [:]
        completed = [:]
        clearOwnershipRejections()
        verifier = { signedTransactionInfo, transactionId in
            try await api.verifyAppleTransaction(
                signedTransactionInfo: signedTransactionInfo,
                transactionId: transactionId
            )
        }
        startUpdatesIfNeeded()
    }

    func clearConfiguration() {
        configurationGeneration += 1
        resetResolutionSession()
        api = nil
        deployment = nil
        configurationKey = nil
        verifier = nil
        subscriptionProductIds = []
        creditProductIds = []
        isAuthenticated = false
        pendingUpdates = [:]
        completed = [:]
        clearOwnershipRejections()
    }

    func events() -> AsyncStream<StoreKitTransactionCoordinatorEvent> {
        let id = UUID()
        return AsyncStream { continuation in
            eventContinuations[id] = continuation
            if hasUnconfirmedSubscriptionDelivery { continuation.yield(.subscriptionDeliveryChanged) }
            continuation.onTermination = { [weak self] _ in
                Task { await self?.removeContinuation(id) }
            }
        }
    }

    func setAuthenticated(_ authenticated: Bool) async -> BillingTransactionReconciliationResult {
        guard updateAuthentication(authenticated) else { return BillingTransactionReconciliationResult() }
        return await reconcilePending()
    }

    /// Account changes must never wait for StoreKit enumeration or verification.
    func updateAuthentication(_ authenticated: Bool) -> Bool {
        guard isAuthenticated != authenticated else {
            return false
        }
        isAuthenticated = authenticated
        configurationGeneration += 1
        resetResolutionSession()
        // A replacement account must not join verification started by the old one.
        // Existing requests retain their generation checks and cannot finish late.
        clearOwnershipRejections()
        return authenticated
    }

    func reconcilePending() async -> BillingTransactionReconciliationResult {
        await reconcile(includeUnfinished: true)
    }

    /// Explicit user recovery, also used after Restore. Include unfinished purchases:
    /// an expired rejected purchase may not appear in currentEntitlements at all.
    func retryActivation() async -> BillingTransactionReconciliationResult {
        let generation = configurationGeneration
        if !contextInFlight { contextTask = nil }
        do { _ = try await sessionContext(generation); try checkSession(generation) }
        catch { return .init(lastFailure: Self.reconciliationFailure(from: error)) }
        clearOwnershipRejections()
        rejectionCache?.purge()
        verifyAttempts.removeAll()
        return await reconcile(includeUnfinished: true, explicitCheck: true)
    }

    func processDirect(_ payload: StoreKitTransactionPayload, expectedGeneration: Int? = nil,
                       purchaseStartedAt: Date = Date()) async throws -> StoreKitProcessedTransaction {
        if let expectedGeneration { try checkSession(expectedGeneration) }
        guard isAuthenticated else {
            pendingUpdates[payload.id] = payload
            throw BillingServiceError.sessionUnavailable
        }
        let known = seenProofs.contains(proofKey(payload))
        do { return try await process(payload) }
        catch BillingServiceError.resolution(let issue) {
            // StoreKit can return a prior period even before unfinished discovery
            // sees it. Never label a period that ended during this purchase as old.
            if subscriptionProductIds.contains(payload.productId), let end = payload.expiry, end <= purchaseStartedAt {
                switch issue {
                case .endedPeriod(_, .unconfirmedDelivery), .endedPeriod(_, .unconfirmedDeliveryOnExpiredChain):
                    throw BillingServiceError.resolution(.earlier)
                case .expired where known:
                    throw BillingServiceError.resolution(.earlier)
                default: break
                }
            }
            throw BillingServiceError.resolution(issue)
        }
    }

    func sync() async throws {
        try await source.sync()
    }

    func reconcileCurrent() async -> BillingTransactionReconciliationResult {
        await reconcile(includeUnfinished: false)
    }

    private func startUpdatesIfNeeded() {
        guard updatesTask == nil else { return }
        let stream = source.updates()
        updatesTask = Task { [weak self] in
            for await payload in stream {
                guard !Task.isCancelled else { return }
                await self?.receiveUpdate(payload)
            }
        }
    }

    private func receiveUpdate(_ payload: StoreKitTransactionPayload) async {
        guard accepts(payload.productId) else { return }
        guard !wasProcessed(payload) else { return }
        guard isAuthenticated, verifier != nil else {
            pendingUpdates[payload.id] = payload
            return
        }
        let generation = configurationGeneration
        do {
            let processed = try await process(payload)
            guard generation == configurationGeneration, isAuthenticated else { return }
            yield(.processed(processed))
        } catch {
            guard generation == configurationGeneration, isAuthenticated else { return }
            pendingUpdates[payload.id] = payload
            yield(.processingFailed(Self.reconciliationFailure(from: error)))
        }
    }

    func reconcileAfterMissedPurchase() async -> BillingTransactionReconciliationResult {
        await reconcile(includeUnfinished: true, resolutionOnly: true)
    }

    private func reconcile(includeUnfinished: Bool, resolutionOnly: Bool = false, explicitCheck: Bool = false) async -> BillingTransactionReconciliationResult {
        guard isAuthenticated, verifier != nil else {
            return BillingTransactionReconciliationResult()
        }

        let generation = configurationGeneration
        let current = await source.currentEntitlements()
        guard generation == configurationGeneration, isAuthenticated, !Task.isCancelled else {
            return BillingTransactionReconciliationResult()
        }
        let latestCurrent = Self.latestSubscriptions(
            from: current.filter { subscriptionProductIds.contains($0.productId) }
        )
        var candidates = latestCurrent
        if includeUnfinished {
            let unfinished = await source.unfinished()
            guard generation == configurationGeneration, isAuthenticated, !Task.isCancelled else {
                return BillingTransactionReconciliationResult()
            }
            candidates += unfinished.filter { accepts($0.productId) }
            candidates += pendingUpdates.values.filter { accepts($0.productId) }
        }

        var seen = Set<String>()
        var result = BillingTransactionReconciliationResult()
        var cursor = 0
        var checkedRemainder = false
        var checkedContext = false
        while cursor < candidates.count {
            let payload = candidates[cursor]
            cursor += 1
            guard seen.insert(proofKey(payload)).inserted, !wasProcessed(payload) else { continue }
            guard generation == configurationGeneration, isAuthenticated, !Task.isCancelled else { break }
            // Resolve only when the first unprocessed, accepted proof needs an owner.
            // An unavailable shared context applies to the entire backlog. Keep queued
            // updates and leave StoreKit transactions unfinished for a later pass.
            if !checkedContext {
                do {
                    _ = try await sessionContext(generation)
                    try checkSession(generation)
                    checkedContext = true
                } catch {
                    guard generation == configurationGeneration, isAuthenticated, !Task.isCancelled else { break }
                    result.record(Self.reconciliationFailure(from: error))
                    break
                }
            }
            do {
                let processed = try await process(payload, resolutionOnly: resolutionOnly, explicitCheck: explicitCheck)
                guard generation == configurationGeneration, isAuthenticated, !Task.isCancelled else { break }
                result.processed.append(processed)
                pendingUpdates[payload.id] = nil
                if includeUnfinished, processed.finishedWithoutGrant, !checkedRemainder {
                    checkedRemainder = true
                    let remaining = await source.unfinished()
                    guard generation == configurationGeneration, isAuthenticated, !Task.isCancelled else { break }
                    candidates += remaining.filter { accepts($0.productId) }
                }
            } catch is DeferredHistory {
                guard generation == configurationGeneration, isAuthenticated, !Task.isCancelled else { break }
                result.hasDeferredHistory = true
            } catch {
                guard generation == configurationGeneration, isAuthenticated, !Task.isCancelled else { break }
                pendingUpdates[payload.id] = payload
                result.record(Self.reconciliationFailure(from: error))
            }
        }
        return result
    }

    // Waiting for a current proof, a write acknowledgement or a rate limit remains
    // unchanged. Only explicit checks of an older subscription can finish the UI
    // pass before an unavailable, read-only status lookup completes its retries.
    private func flightResult(_ key: String, interactive: Bool, generation: Int) async throws -> StoreKitProcessedTransaction {
        try checkSession(generation)
        guard let flight = inFlight[key] else { throw BillingServiceError.sessionUnavailable }
        if !interactive { return try await flight.task.value }
        if flight.delayedHistory { throw DeferredHistory() }
        return try await withCheckedThrowingContinuation { continuation in
            guard inFlight[key] != nil else {
                continuation.resume(throwing: BillingServiceError.sessionUnavailable)
                return
            }
            inFlight[key]?.waiters.append(continuation)
        }
    }

    private func deferHistoryWaiters(_ key: String) {
        guard var flight = inFlight[key], !flight.delayedHistory else { return }
        flight.delayedHistory = true
        let waiting = flight.waiters
        flight.waiters.removeAll()
        inFlight[key] = flight
        for waiter in waiting { waiter.resume(throwing: DeferredHistory()) }
    }

    private func completeFlight(_ key: String, payload: StoreKitTransactionPayload,
                                result: Result<StoreKitProcessedTransaction, Error>) {
        guard let flight = inFlight.removeValue(forKey: key) else { return }
        for waiter in flight.waiters { waiter.resume(with: result) }
        // A background caller already publishes its result. A detached explicit
        // check needs to forward late delivery or ownership guidance itself.
        guard flight.detachedHistory else { return }
        switch result {
        case .success(let transaction): yield(.processed(transaction))
        case .failure(let error):
            pendingUpdates[payload.id] = payload
            yield(.processingFailed(Self.reconciliationFailure(from: error)))
        }
    }

    private func process(_ payload: StoreKitTransactionPayload, recovery: AppleRecoveryOffer? = nil,
                         resolutionOnly: Bool = false, explicitCheck: Bool = false) async throws -> StoreKitProcessedTransaction {
        let generation = configurationGeneration
        let context = try await sessionContext(generation)
        try checkSession(generation)
        let exact = context?.resolutionVersion == 1
        guard !resolutionOnly || exact else { throw BillingServiceError.resolution(.unsupported) }
        guard !exact || accepts(payload.productId) else { throw BillingServiceError.resolution(.unsupported) }
        let key = exact ? proofKey(payload) : payload.id
        if seenProofs.count >= 1024 { seenProofs.removeAll(keepingCapacity: true) }
        seenProofs.insert(proofKey(payload))
        if let completed = completed[key] {
            return completed
        }
        let interactive = explicitCheck && exact && subscriptionProductIds.contains(payload.productId)
            && payload.expiry.map { $0 <= Date() } == true
        while inFlight[key] != nil {
            do {
                let result = try await flightResult(key, interactive: interactive, generation: generation)
                try checkSession(generation)
                return result
            } catch BillingServiceError.resolution(.offer(let offer)) where recovery == offer {
                // The read-only flight has settled. Only this user-confirmed caller
                // may continue into a fresh eligibility check and recovery command.
                try checkSession(generation)
            }
        }
        let fingerprint = SHA256.hash(data: Data(payload.signedTransactionInfo.utf8))
        if exact ? rejectionCache?.contains(key) == true : ownershipRejections[payload.id] == fingerprint {
            throw BillingServiceError.purchaseAccountMismatch
        }
        guard let verifier else {
            throw BillingServiceError.backendVerificationFailed("Apple purchase verification is unavailable.")
        }
        let kind: StoreKitProcessedTransaction.Kind = creditProductIds.contains(payload.productId)
            ? .creditPack
            : .subscription
        let task = Task<StoreKitProcessedTransaction, Error> {
            do {
                try checkSession(generation)
                let processed = try await verifyPayload(payload, recovery: recovery, resolutionOnly: resolutionOnly,
                                                        context: context, generation: generation, kind: kind, verifier: verifier)
                guard generation == configurationGeneration, isAuthenticated else {
                    throw BillingServiceError.backendVerificationFailed("The account changed before Apple purchase verification completed.")
                }
                if processed.finishedWithoutGrant {
                    let id = commandKey(for: payload)
                    if let existing = historicalFinishes[id] {
                        try await existing.value
                    } else {
                        let finish = Task {
                            try checkSession(generation)
                            await payload.finish()
                        }
                        historicalFinishes[id] = finish
                        do { try await finish.value }
                        catch {
                            if generation == configurationGeneration { historicalFinishes[id] = nil }
                            throw error
                        }
                    }
                    try checkSession(generation)
                    rejectionCache?.clearVerifyIssued(id)
                } else {
                    try checkSession(generation)
                    await payload.finish()
                }
                try checkSession(generation)
                completed[key] = processed
                if kind == .subscription, processed.exactDisposition != nil {
                    updateDeliveryNotice(payload, issue: nil)
                }
                ownershipRejections[payload.id] = nil
                ownershipRejectionOrder.removeAll { $0 == payload.id }
                pendingUpdates[payload.id] = nil
                completeFlight(key, payload: payload, result: .success(processed))
                return processed
            } catch {
                if generation == configurationGeneration {
                    if kind == .subscription, case BillingServiceError.resolution(let issue) = error,
                       issue.isDeliveryNotice || issue.requiresOwnershipGuidance {
                        updateDeliveryNotice(payload, issue: issue)
                    }
                    if error as? BillingServiceError == .purchaseAccountMismatch {
                        if exact { rejectionCache?.insert(key) }
                        else { rememberOwnershipRejection(payload.id, fingerprint: fingerprint) }
                    }
                    completeFlight(key, payload: payload, result: .failure(error))
                }
                throw error
            }
        }
        inFlight[key] = Flight(task: task, startedByExplicitCheck: interactive)
        let processed = try await flightResult(key, interactive: interactive, generation: generation)
        try checkSession(generation)
        return processed
    }

    private func verifyPayload(_ payload: StoreKitTransactionPayload, recovery: AppleRecoveryOffer?, resolutionOnly: Bool,
                               context: ApplePurchaseContextResponse?, generation: Int, kind: StoreKitProcessedTransaction.Kind,
                               verifier: VerificationHandler) async throws -> StoreKitProcessedTransaction {
        if let context, context.resolutionVersion == 1, let api {
            do {
                return try await resolveForProcessing(payload, context: context, api: api, generation: generation, kind: kind, confirmation: recovery, resolutionOnly: resolutionOnly)
            } catch {
                try checkSession(generation)
                throw error
            }
        }
        // A legacy acknowledgement cannot establish exact delivery of an old disputed period.
        if api != nil, payload.expiry.map({ $0 <= Date() }) == true {
            throw BillingServiceError.resolution(.unsupported)
        }
        var lastError: (any Error)?
        for attempt in 0..<3 {
            try Task.checkCancellation()
            guard generation == configurationGeneration, isAuthenticated else {
                throw BillingServiceError.sessionUnavailable
            }
            do {
                let response = try await verifier(payload.signedTransactionInfo, payload.id)
                guard response.fulfilled else {
                    throw BillingServiceError.backendVerificationFailed("The backend could not acknowledge this Apple purchase.")
                }
                return StoreKitProcessedTransaction(
                    transactionId: payload.id,
                    productId: payload.productId,
                    kind: kind,
                    response: response
                )
            } catch {
#if DEBUG
                if case APIError.requestFailed(let status, _, let traceId, _, _) = error {
                    StoreKitBindingInvestigation.log("verification transaction=\(payload.id) status=\(status) trace=\(traceId ?? "none") attempt=\(attempt + 1)")
                }
#endif
                lastError = error
                guard attempt < 2, Self.isTransient(error) else { break }
                try await Task.sleep(for: .milliseconds(attempt == 0 ? 350 : 900))
            }
        }
        throw Self.backendVerificationError(from: lastError, environment: payload.environment)
    }

    private func updateDeliveryNotice(_ payload: StoreKitTransactionPayload, issue: AppleResolutionIssue?) {
        let key = payload.environment.rawValue + ":" + payload.id
        let before = deliveryNotice
        unresolvedPeriods[key] = issue
        if before != deliveryNotice { yield(.subscriptionDeliveryChanged) }
    }

    private func clearOwnershipRejections() {
        ownershipRejections.removeAll()
        ownershipRejectionOrder.removeAll()
    }

    private func rememberOwnershipRejection(_ id: String, fingerprint: SHA256.Digest) {
        ownershipRejectionOrder.removeAll { $0 == id }
        ownershipRejectionOrder.append(id)
        ownershipRejections[id] = fingerprint
        if ownershipRejectionOrder.count > ownershipRejectionLimit {
            ownershipRejections[ownershipRejectionOrder.removeFirst()] = nil
        }
    }

    private func accepts(_ productId: String) -> Bool {
        subscriptionProductIds.contains(productId) || creditProductIds.contains(productId)
    }

    func checkSession(_ generation: Int) throws {
        try Task.checkCancellation()
        guard generation == configurationGeneration, isAuthenticated else { throw BillingServiceError.sessionUnavailable }
    }

    private func resetResolutionSession() {
        for flight in inFlight.values {
            for waiter in flight.waiters { waiter.resume(throwing: BillingServiceError.sessionUnavailable) }
        }
        inFlight.removeAll()
        resolverCooldown = nil
        historicalFinishes.removeAll()
        if hasUnconfirmedSubscriptionDelivery {
            unresolvedPeriods.removeAll()
            yield(.subscriptionDeliveryChanged)
        }
        completed = completed.filter { $0.value.exactDisposition == nil }
        contextTask?.cancel()
        contextTask = nil
        contextInFlight = false
        rejectionCache?.purge()
        rejectionCache = nil
        offers.removeAll()
        applyingMissed = nil
        linkingTicket = nil
        seenProofs.removeAll()
        verifyAttempts.removeAll()
    }

    private func proofKey(_ p: StoreKitTransactionPayload) -> String {
        AppleBindingRejectionCache.hash([p.environment.rawValue.lowercased(), p.id, p.signedTransactionInfo])
    }

    private func commandKey(for p: StoreKitTransactionPayload) -> String {
        AppleBindingRejectionCache.hash([p.environment.rawValue.lowercased(), p.productId, p.id])
    }

    private func wasProcessed(_ p: StoreKitTransactionPayload) -> Bool {
        completed[p.id] != nil || completed[proofKey(p)] != nil
    }

    private func sessionContext(_ generation: Int) async throws -> ApplePurchaseContextResponse? {
        try checkSession(generation)
        guard let api else { return nil } // Injected verifier used by local coordinator tests.
        let task: Task<ApplePurchaseContextResponse?, Error>
        if let existing = contextTask { task = existing } else {
            task = Task {
                do { return try await api.getApplePurchaseContext() }
                catch let error as APIError where error.statusCode == 404 { return nil }
            }
            contextTask = task
            contextInFlight = true
        }
        let context: ApplePurchaseContextResponse?
        defer {
            if contextTask == task { contextInFlight = false }
        }
        do { context = try await task.value }
        catch {
            if contextTask == task {
                contextInFlight = false
                contextTask = nil
            }
            try checkSession(generation)
            throw Self.backendVerificationError(from: error, environment: .production)
        }
        try checkSession(generation)
        if let version = context?.resolutionVersion {
            guard version == 1, let scope = context?.accountScope, !scope.isEmpty,
                  scope == scope.trimmingCharacters(in: .whitespacesAndNewlines),
                  let deployment, let bundle = Bundle.main.bundleIdentifier else {
                throw BillingServiceError.resolution(.unsupported)
            }
            rejectionCache = AppleBindingRejectionCache(deployment: deployment, bundle: bundle, scope: scope)
        } else { rejectionCache?.purge(); rejectionCache = nil }
        return context
    }

    func purchaseSession() async throws -> (UUID, Int) {
        let generation = configurationGeneration
        guard let context = try await sessionContext(generation) else { throw BillingServiceError.resolution(.unsupported) }
        return (context.appAccountToken, generation)
    }

    #if DEBUG && STAGING && !BOARDS_COMMUNITY
    private var managedStaging: Bool {
        guard !AppConfiguration.independent, let deployment,
              let info = Bundle.main.infoDictionary,
              info["BILLING_MODE"] as? String == "appleBackend",
              let bundled = info["API_BASE_URL"] as? String,
              let url = URL(string: bundled), url.scheme == "https", url.host != nil,
              url.user == nil, url.password == nil, url.query == nil, url.fragment == nil,
              url.path.isEmpty || url.path == "/" else { return false }
        return deployment == url
    }

    // Only the subscription button performs this preflight. Listening to transactions,
    // Restore and credit purchases must still work when no new subscription is permitted.
    func stagingSubscriptionSession(productID: String, configurationKey: String, deployment: URL) async throws -> (UUID, Int) {
        let generation = configurationGeneration
        try checkSession(generation)
        let denied = BillingServiceError.backendVerificationFailed(
            "Sandbox checkout is unavailable. Check this Staging account’s test purchase permission and try again."
        )
        guard managedStaging, self.deployment == deployment, self.configurationKey == configurationKey,
              subscriptionProductIds.contains(productID), !creditProductIds.contains(productID),
              !productID.isEmpty, let api else { throw denied }
        do {
            // A cold session's first authenticated POST is already fresh. Never
            // use a cached or previously in-flight permission to open a new sheet.
            let hadContext = contextTask != nil
            guard let bound = try await sessionContext(generation), bound.resolutionVersion == 1 else { throw denied }
            try checkSession(generation)
            let fresh = hadContext ? try await api.getApplePurchaseContext() : bound
            try checkSession(generation)
            guard fresh.resolutionVersion == 1, fresh.accountScope == bound.accountScope,
                  fresh.appAccountToken == bound.appAccountToken, fresh.recoveryEnvironments == ["sandbox"],
                  fresh.sandboxSubscriptionProducts?.contains(productID) == true else { throw denied }
            return (fresh.appAccountToken, generation)
        } catch {
            try checkSession(generation)
            throw denied
        }
    }
    #endif

    func discoverAndReconcile() async -> BillingTransactionReconciliationResult {
        return await reconcilePending()
    }

    private func validate(_ r: AppleResolution, _ p: StoreKitTransactionPayload, scope: String,
                          kind: StoreKitProcessedTransaction.Kind) throws {
        let expectedType = kind == .subscription ? "Auto-Renewable Subscription" : "Consumable"
        let acknowledged = ["delivered", "expired_previously_delivered", StoreKitProcessedTransaction.historicalCompletion].contains(r.disposition)
        #if DEBUG && STAGING && !BOARDS_COMMUNITY
        let canFinish = acknowledged || r.disposition == StoreKitProcessedTransaction.sandboxDecline
        #else
        let canFinish = acknowledged
        #endif
        guard r.version == 1, r.transactionId == p.id, r.productId == p.productId,
              r.accountScope == scope, r.environment == p.environment.rawValue.lowercased(),
              r.productType == p.productType, r.productType == expectedType,
              r.subscriptionState.map({ ["active", "expired", "billing_retry", "grace_period", "revoked", "unknown"].contains($0) }) ?? true,
              r.finishAllowed == canFinish,
              r.disposition != "expired_previously_delivered" || (kind == .subscription && p.expiry.map({ $0 <= Date() }) == true)
        else { throw BillingServiceError.resolution(.unsupported) }
        if r.disposition == StoreKitProcessedTransaction.historicalCompletion {
            guard kind == .subscription, r.subscriptionState == "expired", p.purchased, !p.revoked, !p.upgraded,
                  let end = p.expiry, p.purchaseDate < end, end <= Date() else {
                throw BillingServiceError.resolution(.unsupported)
            }
        }
    }

    private func eligible(_ p: StoreKitTransactionPayload, _ r: AppleResolution, _ c: ApplePurchaseContextResponse) -> Bool {
        p.productType == "Auto-Renewable Subscription" && p.purchased && !p.revoked && !p.upgraded &&
            p.expiry.map { $0 > Date() } == true && r.subscriptionState == "active" &&
            c.recoveryEnvironments?.contains(r.environment) == true
    }

    private func offer(_ p: StoreKitTransactionPayload, scope: String, resume: Bool, missed: Bool = false) -> AppleResolutionIssue {
        guard let period = subscriptionPeriod(p, scope: scope) else { return .unavailable }
        let key = proofKey(p)
        // Link re-reads the current verified entitlement. Re-signing the same period
        // must not invalidate an open confirmation (or a concurrent read's offer).
        // Apply, in contrast, confirms the specific stored proof.
        if let old = offers.values.first(where: {
            $0.0.period == period && $0.0.resume == resume && $0.0.isMissedPurchase == missed &&
                (!missed || proofKey($0.1) == key)
        }) { return .offer(old.0) }
        let ticket = AppleRecoveryOffer(id: UUID(), period: period, resume: resume, isMissedPurchase: missed)
        offers = offers.filter { proofKey($0.value.1) != key && (missed || $0.value.0.period != period) }
        offers[ticket.id] = (ticket, p)
        return .offer(ticket)
    }

    private func subscriptionPeriod(_ p: StoreKitTransactionPayload, scope: String) -> AppleSubscriptionPeriod? {
        guard p.productType == "Auto-Renewable Subscription", p.purchased, !p.revoked,
              let end = p.expiry, p.purchaseDate < end else { return nil }
        return .init(account: scope, environment: p.environment.rawValue, product: p.productId,
                     chain: p.originalId, transaction: p.id, start: p.purchaseDate, end: end)
    }

    /// This is the only caller which passes a confirmation into the decision loop.
    /// Re-read a currently owned, locally verified entitlement after the user confirms.
    func recoverConfirmed(_ ticket: AppleRecoveryOffer) async throws {
        let generation = configurationGeneration
        try checkSession(generation)
        if ticket.isMissedPurchase {
            try await applyMissedConfirmed(ticket, generation: generation)
            return
        }
        guard offers[ticket.id]?.0 == ticket,
              let context = try await sessionContext(generation), context.accountScope == ticket.account,
              context.resolutionVersion == 1 else { throw BillingServiceError.resolution(.unavailable) }
        let current = await source.currentEntitlements()
        try checkSession(generation)
        guard !isLinkingSubscription, offers[ticket.id]?.0 == ticket else { throw BillingServiceError.resolution(.pending) }
        linkingTicket = ticket.id
        var reissued = false
        defer {
            if linkingTicket == ticket.id {
                linkingTicket = nil
                if !reissued { offers[ticket.id] = nil }
            }
        }
        guard ticket.period.end > Date(), let p = current.first(where: {
            !$0.upgraded && subscriptionPeriod($0, scope: ticket.account) == ticket.period
        }) else { throw BillingServiceError.resolution(.unavailable) }
        do {
            _ = try await process(p, recovery: ticket)
        } catch BillingServiceError.resolution(.offer(let next)) where next == ticket {
            // Billing still offers this action. Only another explicit confirmation
            // may submit it again; don't discard the ticket the UI is about to show.
            reissued = true
            throw BillingServiceError.resolution(.offer(next))
        }
        try checkSession(generation)
        rejectionCache?.purge()
    }

    // No launch, restore, retry, or transaction update calls this write path.
    // A confirmed ticket refers to the exact locally verified proof, not a caller-supplied ID.
    private func applyMissedConfirmed(_ ticket: AppleRecoveryOffer, generation: Int) async throws {
        guard applyingMissed == nil, let (known, p) = offers[ticket.id], known == ticket,
              let api, let context = try await sessionContext(generation),
              context.resolutionVersion == 1, context.accountScope == ticket.account else {
            throw BillingServiceError.resolution(.unavailable)
        }
        try checkSession(generation)
        guard applyingMissed == nil else { throw BillingServiceError.resolution(.pending) }
        applyingMissed = ticket.id
        defer { if applyingMissed == ticket.id { applyingMissed = nil } }
        func readDelivery() async throws {
            let receipt = try await process(p, resolutionOnly: true)
            try checkSession(generation)
            offers[ticket.id] = nil
            // A finish-only decision closes the StoreKit item but does not
            // acknowledge benefits for the current account.
            guard receipt.deliveryProofKey != nil else { throw BillingServiceError.resolution(.unavailable) }
        }
        // Join any background read already in flight. Recheck eligibility before writing.
        do { try await readDelivery(); return }
        catch BillingServiceError.resolution(.offer(let fresh)) where fresh == ticket {}
        try checkSession(generation)
        var minimumDelay: TimeInterval = 0
        do {
            let ack = try await api.applyMissedApplePurchase(.init(signedTransactionInfo: p.signedTransactionInfo), accountScope: ticket.account)
            guard ack.transactionId == p.id, ack.fulfilled, !ack.subscriptionEntitled, ack.status == "expired" else {
                throw BillingServiceError.resolution(.unsupported)
            }
        } catch let retry as AppleResolutionReadDelay { minimumDelay = retry.seconds }
        catch let error as APIError where error.problemCode == "apple_recovery_processing" || error.problemCode == "apple_recovery_conflict" {
            minimumDelay = 5
        } catch where Self.isTransient(error) || error is DecodingError { minimumDelay = 5 }
        catch let error as BillingServiceError { throw error }
        catch { throw Self.backendVerificationError(from: error, environment: p.environment) }

        // A response (including a lost one) is never a StoreKit acknowledgement.
        // Read again without reissuing the command. Normal processing validates
        // the exact resolver receipt and owns the single finish of this proof.
        let delays: [TimeInterval] = [0, 5, 10, 20]
        for delay in delays {
            try checkSession(generation)
            let interval = max(delay, minimumDelay)
            guard interval <= 60 else { throw BillingServiceError.resolution(.retryLater) }
            if interval > 0 { try await wait(interval); try checkSession(generation) }
            minimumDelay = 0
            do {
                try await readDelivery()
                return
            } catch BillingServiceError.resolution(.offer(let current)) where current == ticket { continue }
        }
        throw BillingServiceError.resolution(.pending)
    }

    private func resolveForProcessing(_ p: StoreKitTransactionPayload, context: ApplePurchaseContextResponse,
                                      api: any AppleTransactionServicing, generation: Int,
                                      kind: StoreKitProcessedTransaction.Kind,
                                      confirmation: AppleRecoveryOffer?, resolutionOnly: Bool) async throws -> StoreKitProcessedTransaction {
        var context = context
        guard let scope = context.accountScope else { throw BillingServiceError.resolution(.unsupported) }
        let proof = AppleSignedProof(signedTransactionInfo: p.signedTransactionInfo)
        let key = proofKey(p)
        guard let ledger = rejectionCache else { throw BillingServiceError.resolution(.unsupported) }
        let commandKey = commandKey(for: p)
        let delays: [TimeInterval] = [5, 10, 20]
        var polls = 0
        // A pending write from this or an earlier session may have changed benefits.
        var mayHaveChangedBenefits = confirmation != nil || ledger.verifyWasIssued(commandKey)
        var mayRecover = confirmation != nil
        var mayVerify = confirmation == nil
        func pause(_ index: Int, minimum: TimeInterval = 0) async throws -> Int {
            guard index < delays.count, minimum <= 60 else { throw BillingServiceError.resolution(.retryLater) }
            let delay = max(minimum, delays[index])
            try await wait(delay)
            try checkSession(generation)
            return index + 1
        }
        while true {
            try checkSession(generation)
            // All signed proofs for this account share the resolver's Retry-After.
            // A concurrent response can extend the deadline while this task sleeps.
            while let cooldown = resolverCooldown, cooldown.scope == scope {
                let remaining = cooldown.until - resolverTime()
                if remaining <= 0 { resolverCooldown = nil; break }
                guard remaining <= 60 else { throw BillingServiceError.resolution(.retryLater) }
                try await wait(remaining)
                try checkSession(generation)
            }
            let r: AppleResolution
            do {
                #if KT_INTERNAL_PURCHASE_CAPTURE && os(iOS)
                let id = p.environment == .sandbox && kind == .subscription && scope == "41" ? UInt64(p.id) : nil
                r = try await PurchaseCaptureOrigin.$verifiedID.withValue(id) { try await api.resolveAppleTransaction(proof) }
                #else
                r = try await api.resolveAppleTransaction(proof)
                #endif
            }
            catch let retry as AppleResolutionReadDelay {
                try checkSession(generation)
                if retry.isStatusReadUnavailable, !mayHaveChangedBenefits, !resolutionOnly,
                   kind == .subscription, let end = p.expiry, end <= Date(),
                   polls < delays.count, retry.seconds <= 60 {
                    // Let other proofs run their initial check, but do not create a
                    // parallel retry loop for every old period during an outage.
                    if inFlight[key]?.startedByExplicitCheck == true, inFlight[key]?.delayedHistory == false,
                       inFlight.values.contains(where: \.delayedHistory) {
                        throw BillingServiceError.resolution(.retryLater)
                    }
                    deferHistoryWaiters(key)
                }
                if retry.isResolverRateLimit, retry.seconds > 0 {
                    // Publish before pause can exhaust this proof's retry budget.
                    let until = resolverTime() + retry.seconds
                    if resolverCooldown?.scope != scope || until > (resolverCooldown?.until ?? 0) {
                        resolverCooldown = (scope, until)
                    }
                }
                polls = try await pause(polls, minimum: retry.seconds)
                continue
            }
            catch {
                try checkSession(generation)
                if Self.isTransient(error) { polls = try await pause(polls); continue }
                if error is DecodingError || (error as? APIError)?.statusCode == 404 { throw BillingServiceError.resolution(.unsupported) }
                throw Self.backendVerificationError(from: error, environment: p.environment)
            }
            try checkSession(generation)
            try validate(r, p, scope: scope, kind: kind)
            #if DEBUG
            if p.environment == .sandbox, kind == .subscription {
                // Opt-in test evidence only; never log the signed proof, account token, or recovery ticket.
                let outcome = ["missed_purchase_available", "recovery_required", "recovery_processing", "delivered", "expired_previously_delivered", StoreKitProcessedTransaction.historicalCompletion, "expired_delivery_unconfirmed", "verify_required", "recovery_unavailable"].contains(r.disposition) ? r.disposition : "other"
                StoreKitBindingInvestigation.log("resolve transaction=\(p.id) outcome=\(outcome) state=\(r.subscriptionState ?? "unknown") finishAllowed=\(r.finishAllowed) eligible=\(eligible(p, r, context))")
            }
            #endif
            switch r.disposition {
            #if DEBUG && STAGING && !BOARDS_COMMUNITY
            case StoreKitProcessedTransaction.sandboxDecline:
                // Only an explicit, account-bound terminal decision on an expired
                // simulated subscription can close it. Neither a 403 nor expiry is enough.
                guard managedStaging, p.environment == .sandbox, r.subscriptionState == "expired",
                      context.recoveryEnvironments == ["sandbox"], p.appAccountToken == context.appAccountToken,
                      kind == .subscription, subscriptionProductIds.contains(p.productId),
                      !p.upgraded, let period = subscriptionPeriod(p, scope: scope), period.end <= Date(),
                      !mayHaveChangedBenefits else { throw BillingServiceError.resolution(.unsupported) }
                guard source.confirmsDeclinedSandboxTests else {
                    throw BillingServiceError.resolution(.endedPeriod(period, .unconfirmedDeliveryOnExpiredChain))
                }
                return .init(transactionId: p.id, productId: p.productId, kind: kind, response: nil,
                             exactDisposition: r.disposition, isReadOnlyHistoricalAcknowledgement: true)
            #endif
            case StoreKitProcessedTransaction.historicalCompletion:
                // Finish the signed period only. No delivery proof or entitlement for this account.
                return .init(transactionId: p.id, productId: p.productId, kind: kind, response: nil,
                             exactDisposition: r.disposition, isReadOnlyHistoricalAcknowledgement: true)
            case "missed_purchase_available":
                guard kind == .subscription, r.subscriptionState == "expired",
                      let period = subscriptionPeriod(p, scope: scope), period.end <= Date(),
                      context.recoveryEnvironments?.contains(r.environment) == true else {
                    throw BillingServiceError.resolution(.unsupported)
                }
                throw BillingServiceError.resolution(offer(p, scope: scope, resume: false, missed: true))
            case "delivered", "expired_previously_delivered":
                ledger.clearVerifyIssued(commandKey)
                return .init(transactionId: p.id, productId: p.productId, kind: kind, response: nil,
                             exactDisposition: r.disposition, deliveryProofKey: AppleBindingRejectionCache.hash([scope, key]),
                             isReadOnlyHistoricalAcknowledgement: r.disposition == "expired_previously_delivered" && !mayHaveChangedBenefits)
            case "expired_delivery_unconfirmed":
                if let period = subscriptionPeriod(p, scope: scope), period.end <= Date() {
                    throw BillingServiceError.resolution(.endedPeriod(period, r.subscriptionState == "expired"
                        ? .unconfirmedDeliveryOnExpiredChain : .unconfirmedDelivery))
                }
                throw BillingServiceError.resolution(r.subscriptionState == "expired" ? .expired : .unsupported)
            case "different_owner": throw BillingServiceError.resolution(.differentOwner)
            case "ownership_unknown": throw BillingServiceError.resolution(.unknownOwner)
            case "recovery_review_required": throw BillingServiceError.resolution(.review)
            case "recovery_unavailable": throw BillingServiceError.resolution(.unavailable)
            case "revoked": throw BillingServiceError.resolution(.revoked)
            case "verify_required":
                mayHaveChangedBenefits = true
                // A deferred status read cannot start a new financial command.
                guard !resolutionOnly, inFlight[key]?.detachedHistory != true else {
                    throw BillingServiceError.resolution(.pending)
                }
                guard mayVerify, !ledger.verifyWasIssued(commandKey), verifyAttempts.insert(key).inserted else {
                    if polls < delays.count { polls = try await pause(polls); continue }
                    throw BillingServiceError.resolution(.pending)
                }
                mayVerify = false
                ledger.markVerifyIssued(commandKey)
                do { _ = try await api.verifyAppleProof(proof, accountScope: scope) }
                catch {
                    try checkSession(generation)
                    if let retry = error as? AppleResolutionReadDelay {
                        if retry.commandRejectedBeforeProcessing {
                            ledger.clearVerifyIssued(commandKey)
                            verifyAttempts.remove(key)
                            mayVerify = true
                        }
                        polls = try await pause(polls, minimum: retry.seconds)
                        continue
                    }
                    if Self.isTransient(error) { polls = try await pause(polls); continue }
                    // Only an explicit rejection is known not to have delivered a purchase.
                    // A lost or undecodable response leaves the write fenced on relaunch.
                    if let status = (error as? APIError)?.statusCode, (400..<500).contains(status) {
                        ledger.clearVerifyIssued(commandKey)
                    } else if error is AuthError {
                        ledger.clearVerifyIssued(commandKey)
                    } else if error is DecodingError || error is URLError {
                        polls = try await pause(polls); continue
                    }
                    verifyAttempts.remove(key)
                    throw Self.backendVerificationError(from: error, environment: p.environment)
                }
                // Even successful /verify is not the exact delivery acknowledgement on v1.
            case "recovery_required", "recovery_processing":
                let processing = r.disposition == "recovery_processing"
                if processing { mayHaveChangedBenefits = true }
                if !processing, let period = subscriptionPeriod(p, scope: scope), period.end <= Date() {
                    throw BillingServiceError.resolution(.endedPeriod(period, .recoveryPeriodEnded))
                }
                if processing && !mayRecover && polls < delays.count { polls = try await pause(polls); continue }
                guard eligible(p, r, context) else { throw BillingServiceError.resolution(processing ? .pending : .unavailable) }
                guard mayRecover, let confirmation, confirmation.account == scope,
                      !processing || confirmation.resume else {
                    throw BillingServiceError.resolution(offer(p, scope: scope, resume: processing))
                }
                mayRecover = false
                do { _ = try await api.recoverAppleSubscription(proof, accountScope: scope) }
                catch {
                    try checkSession(generation)
                    if let retry = error as? AppleResolutionReadDelay { polls = try await pause(polls, minimum: retry.seconds); continue }
                    if Self.isTransient(error) { polls = try await pause(polls); continue }
                    if let e = error as? APIError, e.statusCode == 409 {
                        switch e.problemCode {
                        case "apple_recovery_review_required": throw BillingServiceError.resolution(.review)
                        case "apple_recovery_unavailable":
                            if !contextInFlight { contextTask = nil }
                            guard let fresh = try await sessionContext(generation), fresh.resolutionVersion == 1, fresh.accountScope == scope else {
                                throw BillingServiceError.resolution(.unavailable)
                            }
                            context = fresh
                            continue
                        case "apple_recovery_processing", "apple_recovery_conflict": polls = try await pause(polls); continue
                        default: break
                        }
                    }
                    throw Self.backendVerificationError(from: error, environment: p.environment)
                }
            default: throw BillingServiceError.resolution(.unsupported)
            }
        }
    }

    private func yield(_ event: StoreKitTransactionCoordinatorEvent) {
        for continuation in eventContinuations.values {
            continuation.yield(event)
        }
    }

    private func removeContinuation(_ id: UUID) {
        eventContinuations[id] = nil
    }

    static func latestSubscriptions(from payloads: [StoreKitTransactionPayload]) -> [StoreKitTransactionPayload] {
        Dictionary(grouping: payloads, by: \.originalId)
            .values
            .compactMap { $0.max(by: { $0.purchaseDate < $1.purchaseDate }) }
            .sorted { $0.purchaseDate < $1.purchaseDate }
    }

    private static func isTransient(_ error: any Error) -> Bool {
        if let urlError = error as? URLError {
            return [.timedOut, .cannotFindHost, .cannotConnectToHost, .networkConnectionLost,
                    .notConnectedToInternet, .dnsLookupFailed].contains(urlError.code)
        }
        guard let apiError = error as? APIError else { return false }
        switch apiError {
        case .backendUnavailable:
            return true
        case .requestFailed(let status, _, _, _, _):
            return status == 408 || status == 429 || status >= 500
        case .invalidURL, .wrongBackend:
            return false
        }
    }

    private static func backendVerificationError(
        from error: (any Error)?,
        environment: AppStore.Environment
    ) -> BillingServiceError {
        if let billingError = error as? BillingServiceError {
            switch billingError {
            case .environmentAccessDenied, .sessionUnavailable, .authenticatedRequestUnavailable, .purchaseAccountMismatch:
                return billingError
            case .billingUnavailable(let issue):
                return issue.statusCode == 401
                    ? .authenticatedRequestUnavailable
                    : billingError
            default:
                break
            }
        }
        if let authError = error as? AuthError {
            switch authError {
            case .environmentAccessDenied(let issue):
                return .environmentAccessDenied(issue)
            case .sessionUnavailable:
                return .sessionUnavailable
            case .authenticatedRequestUnavailable:
                return .authenticatedRequestUnavailable
            default:
                break
            }
        }
        if let apiError = error as? APIError,
           let issue = apiError.environmentAccessIssue {
            return .environmentAccessDenied(issue)
        }
        if let apiError = error as? APIError, apiError.statusCode == 401 {
            return .authenticatedRequestUnavailable
        }
        if let apiError = error as? APIError,
           let issue = apiError.billingAvailabilityIssue {
            return .billingUnavailable(issue)
        }
        // Only the authoritative structured contract confirms an ownership mismatch.
        // Never infer this from HTTP 400 alone or from customer-facing error text.
        if let apiError = error as? APIError,
           apiError.statusCode == 400,
           apiError.problemCode == "apple_account_binding_mismatch" {
            return .purchaseAccountMismatch
        }
        let detail = error.map(APIError.userFacingMessage(for:)) ?? "The backend could not verify this Apple purchase."
        if environment == .xcode {
            return .localStoreKitNotBackendVerifiable(detail)
        }
        return .backendVerificationFailed(detail)
    }

    private static func reconciliationFailure(
        from error: any Error
    ) -> BillingTransactionReconciliationFailure {
        guard let billingError = error as? BillingServiceError else {
            return .verificationFailed(APIError.userFacingMessage(for: error))
        }

        switch billingError {
        case .environmentAccessDenied(let issue):
            return .environmentAccessDenied(issue)
        case .sessionUnavailable:
            return .sessionUnavailable
        case .authenticatedRequestUnavailable:
            return .authenticatedRequestUnavailable
        case .billingUnavailable(let issue):
            return .billingUnavailable(issue)
        case .localStoreKitNotBackendVerifiable(let detail):
            return .localStoreKitNotBackendVerifiable(detail)
        case .purchaseAccountMismatch:
            return .purchaseAccountMismatch
        case .resolution(let issue):
            return .resolution(issue)
        default:
            return .verificationFailed(APIError.userFacingMessage(for: billingError))
        }
    }
}
