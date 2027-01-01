import XCTest
@testable import KanbanTasker

@MainActor
final class IndependentBillingTests: XCTestCase {
    func testIndependentLimitsDoNotAdvertiseManagedPlans() throws {
        try XCTSkipUnless(AppConfiguration.independent)
        for key in ["max_workspaces", "max_boards", "max_tasks", "max_lists", "max_list_items",
                    "attachments.enabled", "attachments.storage_bytes", "ai_assistant", "ai_credits",
                    "integrations.microsoft_todo", "unknown"] {
            let message = BillingFeatureGate(featureKey: key).message.lowercased()
            XCTAssertFalse(message.isEmpty, key)
            for phrase in ["personal", "free cloud", "upgrade", "subscribe"] {
                XCTAssertFalse(message.contains(phrase), key)
                XCTAssertFalse(BillingFeatureGate(featureKey: key).title.lowercased().contains(phrase), key)
            }
        }
    }

    func testIndependentCatalogUsesExactCurrentEntitlementAndOnlyServerPermissions() async throws {
        try XCTSkipUnless(AppConfiguration.independent)
        let service = MockBillingService()
        let store = BillingStore(configuration: testConfiguration(mode: .appleBackend), service: service)
        var snapshot = testBackendOverview(planCode: "pro_monthly", workspaceAccess: .bool(false))
        snapshot.billingEnabled = true
        snapshot.status?.planCode = "personal_monthly"
        snapshot.status?.pendingPlanCode = "future"
        snapshot.status?.subscriptionStatus = "active"
        snapshot.entitlements?.subscriptionStatus = "past_due"
        snapshot.entitlements?.features["ai_assistant"] = .string("true")
        snapshot.entitlements?.features["attachments.enabled"] = .bool(true)
        let current = BackendBillingPlan(
            planCode: "pro_monthly", displayName: "  Studio  ", billingInterval: "month",
            features: ["workspace_access": .bool(true), "attachments.enabled": .bool(false)],
            checkoutAvailable: true
        )
        var another = current
        another.planCode = "personal_monthly"
        another.displayName = "Future"
        snapshot.plans = [another, current]
        store.apply(overview: snapshot)
        XCTAssertEqual(store.independentPlan?.name, "Studio")
        XCTAssertEqual(store.currentPlanName, "Studio")
        XCTAssertEqual(store.independentPlan?.status, "Past Due")
        XCTAssertEqual(store.planResolution, .unknown)
        XCTAssertEqual(store.workspaceAccess, .requiresPersonal)
        XCTAssertEqual(store.aiAccess, .unavailable)
        XCTAssertEqual(store.attachmentsAccess, .allowed)
        XCTAssertFalse(store.canStartSubscriptionPurchase)
        XCTAssertFalse(store.managedPurchaseControlsVisible)
        await store.purchase(testCreditProduct())
        await store.retryActivation()
        XCTAssertEqual(service.creditPurchaseCallCount, 0)
        XCTAssertEqual(service.purchaseCallCount, 0)
        XCTAssertEqual(service.retryActivationCallCount, 0)
        store.resetAccountBillingSnapshot()
        XCTAssertNil(store.independentPlan)
    }

    func testIndependentPlanRejectsMismatchesAndIgnoresAmbiguousNames() throws {
        var snapshot = testBackendOverview(planCode: "fleet")
        let plan = BackendBillingPlan(
            planCode: "FLEET", displayName: "Wrong case", billingInterval: "year", features: [:]
        )
        snapshot.plans = [plan]
        XCTAssertEqual(IndependentPlanSummary(overview: snapshot)?.name, "fleet")
        snapshot.plans[0].planCode = "fleet"
        snapshot.plans[0].displayName = " "
        XCTAssertEqual(IndependentPlanSummary(overview: snapshot)?.name, "fleet")
        snapshot.plans[0].displayName = "Enterprise"
        snapshot.plans.append(snapshot.plans[0])
        XCTAssertEqual(IndependentPlanSummary(overview: snapshot)?.name, "fleet")
        snapshot.plans.removeLast()
        snapshot.status?.accountId = "other"
        XCTAssertNil(IndependentPlanSummary(overview: snapshot))
        snapshot.status = nil
        XCTAssertEqual(IndependentPlanSummary(overview: snapshot)?.name, "Enterprise")
        snapshot.billingEnabled = false
        XCTAssertNil(IndependentPlanSummary(overview: snapshot))
    }

    func testServerEntitlementsNeverStartStoreKit() async throws {
        try XCTSkipUnless(AppConfiguration.independent, "Run with the default server sign-in host.")
        for (enabled, status) in [(false, "disabled"), (true, "active"), (false, "active"), (true, "disabled")] {
            var fixture = testBackendOverview(planCode: "personal_monthly")
            fixture.billingEnabled = enabled
            fixture.status?.subscriptionStatus = status
            let service = MockBillingService()
            let store = BillingStore(
                configuration: testConfiguration(mode: .appleBackend), service: service,
                billingOverviewLoader: { [fixture] _ in fixture }
            )
            XCTAssertFalse(store.commerceVisible)
            let loaded = await store.refreshOverview(forceRefresh: true)
            XCTAssertTrue(loaded)
            XCTAssertEqual(store.workspaceAccess, enabled == (status == "active") ? .allowed : .unavailable)
            XCTAssertEqual(store.commerceVisible, enabled && status != "disabled")
            XCTAssertFalse(store.canRestoreAppStorePurchases)
            XCTAssertFalse(store.managedPurchaseControlsVisible)
            XCTAssertFalse(store.shouldShowCreditTopUp(region: .available, needsTopUp: true))
            XCTAssertFalse(store.canStartSubscriptionPurchase)
            let portal = await store.createBillingPortalURL(returnURL: try XCTUnwrap(URL(string: "boards-apple://billing/portal/return")))
            XCTAssertNil(portal)
            let revision = store.workspaceAccessRefreshRevision
            store.statusMessage = "Current server status"
            await store.refreshAfterBillingPortalReturn()
            XCTAssertEqual(store.statusMessage, "Current server status")
            XCTAssertEqual(store.workspaceAccessRefreshRevision, revision)
            XCTAssertEqual(store.independentPlan != nil, enabled && status == "active")
            let needsRecovery = await store.prepareSessionAuthenticated(true)
            XCTAssertFalse(needsRecovery)
            await store.retryActivation()
            await store.refreshSupportGrantAppleStatus()
            await store.loadProducts()
            await store.restorePurchases()
            _ = await store.recoverSessionTransactions()
            XCTAssertTrue(service.transactionProcessingRequests.isEmpty)
            XCTAssertEqual(service.retryActivationCallCount, 0)
            XCTAssertEqual(service.loadProductsCallCount, 0)
            XCTAssertEqual(service.restoreCallCount, 0)
            XCTAssertEqual(service.sessionRecoveryCalls, 0)
        }
    }
}

@MainActor
final class BillingStoreTests: XCTestCase {
    override func setUpWithError() throws {
        try super.setUpWithError()
        // These mocks deliberately suspend until the store client makes a call.
        // Run the suite in the separate store fixture pass in checks/community.sh.
        #if BOARDS_COMMUNITY
        throw XCTSkip("StoreKit fixtures require the store test host.")
        #endif
    }

    func testManagedCreditTopUpStillRequiresAnAvailableRegion() {
        let store = BillingStore(configuration: testConfiguration(mode: .appleBackend), service: MockBillingService())
        XCTAssertTrue(store.shouldShowCreditTopUp(region: .available, needsTopUp: true))
        XCTAssertFalse(store.shouldShowCreditTopUp(region: .checking, needsTopUp: true))
        XCTAssertFalse(store.shouldShowCreditTopUp(region: .blocked("Unavailable"), needsTopUp: true))
    }

    func testStartupReleasesOnlyWorkspaceDiscoveryWhilePlanAndCreditsArePending() async {
        let loader = BillingOverviewLoaderHarness()
        let store = BillingStore(
            configuration: testConfiguration(mode: .appleBackend), service: MockBillingService(),
            billingOverviewLoader: { try await loader.load(forceRefresh: $0) },
            startupAccessLoader: { BillingStartupAccess(workspaceAccess: true, billingEnabled: true) }
        )
        let lifecycle = BillingSessionLifecycle()
        await lifecycle.synchronize(store, isAuthenticated: true)
        await loader.waitForCallCount(1)
        XCTAssertTrue(lifecycle.isReadyForAuthenticatedContent)
        XCTAssertEqual(store.workspaceAccess, .allowed)
        let revision = store.workspaceAccessRefreshRevision
        XCTAssertEqual(store.planResolution, .unknown)
        XCTAssertNil(store.aiCredits)
        XCTAssertEqual(store.aiAccess, .checking)
        XCTAssertEqual(store.attachmentsAccess, .checking)
        XCTAssertEqual(store.microsoftTodoAccess, .checking)
        XCTAssertFalse(store.canStartSubscriptionPurchase)
        XCTAssertFalse(store.canStartCreditPackPurchase)
        XCTAssertFalse(store.canRestoreAppStorePurchases)
        await lifecycle.synchronize(store, isAuthenticated: true)
        let requests = await loader.forceRefreshRequests
        XCTAssertEqual(requests, [false])
        await loader.succeed(call: 1, with: testCreditOverview(purchasedRemaining: 20, totalRemaining: 220))
        for _ in 0..<2_000 where store.overviewState == .refreshing { await Task.yield() }
        XCTAssertNil(store.startupWorkspaceAccess)
        XCTAssertEqual(store.workspaceAccessRefreshRevision, revision)
        XCTAssertEqual(store.planResolution, .personal)
        XCTAssertEqual(store.aiCredits?.totalRemaining, 220)
        XCTAssertTrue(store.canUseAI)
    }

    func testOverviewRevocationOrFailureOverridesEarlierStartupGrant() async {
        for unavailable in [false, true] {
            let loader = BillingOverviewLoaderHarness()
            let store = BillingStore(
                configuration: testConfiguration(mode: .appleBackend), service: MockBillingService(),
                billingOverviewLoader: { try await loader.load(forceRefresh: $0) },
                startupAccessLoader: { BillingStartupAccess(workspaceAccess: true, billingEnabled: true) }
            )
            await store.resolveStartupAccess()
            await loader.waitForCallCount(1)
            let revision = store.workspaceAccessRefreshRevision
            if unavailable {
                await loader.fail(call: 1, with: APIError.requestFailed(503, "Unavailable"))
            } else {
                await loader.succeed(call: 1, with: testBackendOverview(planCode: "free", workspaceAccess: .bool(false)))
            }
            for _ in 0..<2_000 where store.overviewState == .refreshing { await Task.yield() }
            XCTAssertNil(store.startupWorkspaceAccess)
            XCTAssertEqual(store.workspaceAccess, unavailable ? .unavailable : .requiresPersonal)
            XCTAssertGreaterThan(store.workspaceAccessRefreshRevision, revision)
            XCTAssertFalse(store.canUseAI)
        }
    }

    func testStartupDenialsAndOutagesCannotFallThroughToAnAllowingOverview() async {
        let overview = testBackendOverview(planCode: "personal_monthly")
        for status in [200, 402, 429, 503] {
            let store = BillingStore(
                configuration: testConfiguration(mode: .appleBackend), service: MockBillingService(),
                billingOverviewLoader: { _ in XCTFail("Unexpected fallback"); return overview },
                startupAccessLoader: {
                    if status == 200 { return BillingStartupAccess(workspaceAccess: false, billingEnabled: true) }
                    throw APIError.requestFailed(status, "Denied", rawBody: #"{"feature":"workspace_access"}"#)
                }
            )
            await store.resolveStartupAccess()
            XCTAssertEqual(store.workspaceAccess, status <= 402 ? .requiresPersonal : .unavailable)
            XCTAssertFalse(store.canUseAI)
            XCTAssertNil(store.overview)
        }
    }

    func testBackgroundRecoveryFailureCannotHidePlansOrRestoreAfterStartupDenial() async {
        let service = MockBillingService()
        service.transactionProcessingResult = .init(lastFailure: .verificationFailed("Retry after cooldown."))
        let denied = testBackendOverview(planCode: "free", workspaceAccess: .bool(false))
        let store = BillingStore(
            configuration: testConfiguration(mode: .appleBackend), service: service,
            billingOverviewLoader: { _ in XCTFail("Unexpected overview"); return denied },
            startupAccessLoader: { BillingStartupAccess(workspaceAccess: false, billingEnabled: true) }
        )
        await store.resolveStartupAccess()
        _ = await store.recoverSessionTransactions()
        XCTAssertNotNil(store.errorMessage)
        XCTAssertNil(store.accountVerificationErrorMessage)
        let resolution = HostedWorkspaceAccessResolver.resolve(.init(
            isAuthenticated: true, billingIsEnabled: true,
            billingAccess: store.workspaceAccess, billingIssue: store.billingAvailabilityIssue,
            accountVerificationErrorMessage: store.accountVerificationErrorMessage,
            workspaceState: .available, bootstrapState: .loading,
            hasCompletedInitialAccessCheck: false, revalidationState: .checking
        ))
        XCTAssertTrue(resolution.presentation.showsSubscriptionActions)
        XCTAssertTrue(store.managedPurchaseControlsVisible)
        XCTAssertTrue(store.canRestoreAppStorePurchases)
        XCTAssertFalse(store.canStartSubscriptionPurchase)
        XCTAssertFalse(resolution.permitsWorkspaceOperations)
    }

    func testDeniedStartupOffersRestoreAndForcesPlansBeforeEnablingUpgrade() async {
        let overview = testBackendOverview(planCode: "free", workspaceAccess: .bool(false))
        let store = BillingStore(
            configuration: testConfiguration(mode: .appleBackend), service: MockBillingService(),
            billingOverviewLoader: { forced in XCTAssertTrue(forced); return overview },
            startupAccessLoader: { throw APIError.requestFailed(402, "Denied", rawBody: #"{"code":"workspace_access"}"#) }
        )
        await store.resolveStartupAccess()
        XCTAssertEqual(store.workspaceAccess, .requiresPersonal)
        XCTAssertTrue(store.canRestoreAppStorePurchases)
        XCTAssertFalse(store.canStartSubscriptionPurchase)
        XCTAssertEqual(SubscriptionInitialLoadPolicy.resolve(presentationContext: .modal,
            overviewState: store.overviewState, startupWorkspaceAccess: store.startupWorkspaceAccess),
            .forceBillingAndWorkspaceAccess)
        await store.refreshAccountBilling(forceRefresh: true)
        XCTAssertEqual(store.workspaceAccess, .requiresPersonal)
        XCTAssertTrue(store.canStartSubscriptionPurchase)
        XCTAssertNotNil(store.productCatalogLoadKey(for: .subscriptionRequired(message: "Upgrade")))
    }

    func testDeniedStartupRestoreChecksAccountBeforeSyncAndReconcilesAccess() async {
        for unavailable in [false, true] {
            let service = MockBillingService()
            let loader = BillingOverviewLoaderHarness()
            let store = BillingStore(
                configuration: testConfiguration(mode: .appleBackend), service: service,
                billingOverviewLoader: { try await loader.load(forceRefresh: $0) },
                startupAccessLoader: { BillingStartupAccess(workspaceAccess: false, billingEnabled: true) }
            )
            await store.resolveStartupAccess()
            let restore = Task { await store.restorePurchases() }
            await loader.waitForCallCount(1)
            XCTAssertEqual(service.restoreCallCount, 0)
            if unavailable {
                await loader.fail(call: 1, with: APIError.requestFailed(503, "Unavailable"))
            } else {
                await loader.succeed(call: 1, with: testBackendOverview(planCode: "free", workspaceAccess: .bool(false)))
                await loader.waitForCallCount(2)
                await loader.succeed(call: 2, with: testBackendOverview(planCode: "personal_monthly"))
            }
            await restore.value
            XCTAssertEqual(service.restoreCallCount, unavailable ? 0 : 1)
            XCTAssertEqual(store.workspaceAccess, unavailable ? .unavailable : .allowed)
            let requests = await loader.forceRefreshRequests
            XCTAssertEqual(requests, unavailable ? [true] : [true, true])
        }
    }

    func testOlderServerAndDisabledGatewayUseForcedOverviewBeforeAllowingContent() async {
        let overview = testBackendOverview(planCode: "free")
        for legacy in [true, false] {
            let store = BillingStore(
                configuration: testConfiguration(mode: .appleBackend), service: MockBillingService(),
                billingOverviewLoader: { forced in XCTAssertTrue(forced); return overview },
                startupAccessLoader: { legacy ? nil : BillingStartupAccess(workspaceAccess: true, billingEnabled: false) }
            )
            await store.resolveStartupAccess()
            XCTAssertNil(store.startupWorkspaceAccess)
            XCTAssertEqual(store.planResolution, .freeCloud)
            XCTAssertEqual(store.workspaceAccess, .allowed)
        }
    }

    func testLateStartupGrantCannotOverrideAccountResetOrNewerOverview() async {
        for reset in [false, true] {
            let gate = BillingOperationGate()
            let denied = testBackendOverview(planCode: "free", workspaceAccess: .bool(false))
            let store = BillingStore(
                configuration: testConfiguration(mode: .appleBackend), service: MockBillingService(),
                billingOverviewLoader: { _ in denied },
                startupAccessLoader: {
                    await gate.suspend()
                    return BillingStartupAccess(workspaceAccess: true, billingEnabled: true)
                }
            )
            let request = Task { await store.resolveStartupAccess() }
            await gate.waitForCallCount(1)
            if reset { store.resetAccountBillingSnapshot() }
            else { await store.refreshOverview(forceRefresh: true) }
            await gate.releaseAll()
            await request.value
            XCTAssertNil(store.startupWorkspaceAccess)
            XCTAssertEqual(store.workspaceAccess, reset ? .checking : .requiresPersonal)
        }
    }

    func testHistoricalStartupSweepKeepsTodaysVerifiedWorkspaceUntilRealDelivery() async {
        let service = MockBillingService()
        let personal = testBackendOverview(planCode: "personal_monthly")
        let store = BillingStore(configuration: testConfiguration(mode: .appleBackend), service: service,
                                 billingOverviewLoader: { _ in personal })
        store.apply(overview: testBackendOverview(planCode: "free"))
        let originalRevision = store.authoritativeBillingRefreshRevision
        let history = (0..<11).map {
            StoreKitProcessedTransaction(transactionId: "old-\($0)", productId: "monthly", kind: .subscription,
                                         response: nil, exactDisposition: "expired_previously_delivered",
                                         deliveryProofKey: "old-\($0)", isReadOnlyHistoricalAcknowledgement: true)
        }
        service.transactionProcessingResult = .init(processed: history)
        let needsAnotherRead = await store.recoverSessionTransactions()
        XCTAssertFalse(needsAnotherRead)
        XCTAssertEqual(store.authoritativeBillingRefreshRevision, originalRevision)
        XCTAssertEqual(store.planResolution, .freeCloud)
        XCTAssertEqual(store.workspaceAccess, .allowed)

        let renewal = StoreKitProcessedTransaction(transactionId: "new", productId: "monthly", kind: .subscription,
                                                  response: nil, exactDisposition: "delivered", deliveryProofKey: "new-proof")
        service.transactionProcessingResult = .init(processed: history + [renewal])
        _ = await store.recoverSessionTransactions()
        XCTAssertEqual(store.authoritativeBillingRefreshRevision, originalRevision + 1)
        XCTAssertEqual(store.planResolution, .personal)
        XCTAssertEqual(store.workspaceAccess, .allowed)
    }

    func testMixedStartupRecoveryRefreshesDeliveredProofButRetainsReviewNotice() async {
        let service = MockBillingService()
        let personal = testBackendOverview(planCode: "personal_monthly")
        let store = BillingStore(configuration: testConfiguration(mode: .appleBackend), service: service,
                                 billingOverviewLoader: { _ in personal })
        store.apply(overview: testBackendOverview(planCode: "free"))
        service.transactionProcessingResult = .init(processed: [
            .init(transactionId: "1", productId: "monthly", kind: .subscription, response: nil,
                  exactDisposition: "delivered", deliveryProofKey: "proof")
        ], lastFailure: .resolution(.review))
        _ = await store.recoverSessionTransactions()
        XCTAssertEqual(store.planResolution, .personal)
        XCTAssertEqual(store.subscriptionPurchaseNotice?.message, AppleResolutionIssue.review.localizedDescription)
        let revision = store.authoritativeBillingRefreshRevision
        _ = await store.recoverSessionTransactions()
        XCTAssertEqual(store.authoritativeBillingRefreshRevision, revision)
    }

    func testVerifiedPlansStayVisibleDuringRefreshButActionsStayGated() async {
        for code in ["free", "personal_monthly"] {
            let loader = BillingOverviewLoaderHarness()
            let store = BillingStore(configuration: testConfiguration(mode: .appleBackend), service: MockBillingService(),
                                     billingOverviewLoader: { try await loader.load(forceRefresh: $0) })
            let overview = testBackendOverview(planCode: code)
            let cold = Task { await store.refreshOverview() }
            await loader.waitForCallCount(1)
            XCTAssertEqual(store.plansOverviewState, .refreshing)
            XCTAssertFalse(store.isRecheckingPreviouslyAllowedWorkspace)
            await loader.succeed(call: 1, with: overview)
            _ = await cold.value
            let title = store.statusTitle()
            let warm = Task { await store.refreshOverview(forceRefresh: true) }
            await loader.waitForCallCount(2)
            XCTAssertEqual(store.plansOverviewState, .current)
            XCTAssertEqual(store.plansDisplayPlan, code == "free" ? .freeCloud : .personal)
            XCTAssertEqual(store.plansDisplayAccess(for: "ai_assistant"), code == "free" ? .requiresPersonal : .allowed)
            let displayAccess = store.plansDisplayAccess(for: "ai_assistant")
            let presentation = AICreditSectionPresentation.resolve(access: displayAccess, hasProducts: true,
                                                                   region: AiAvailability(available: true, reason: nil, policyVersion: "test"))
            XCTAssertEqual(presentation.showsBalance(access: displayAccess, hasBalance: true), code != "free")
            XCTAssertEqual(store.aiAccess, .checking)
            XCTAssertEqual(store.statusTitle(forPlans: true), title)
            XCTAssertEqual(store.workspaceAccess, .checking)
            XCTAssertTrue(store.isRecheckingPreviouslyAllowedWorkspace)
            XCTAssertFalse(store.canStartSubscriptionPurchase)
            await loader.fail(call: 2, with: URLError(.cannotConnectToHost))
            _ = await warm.value
            XCTAssertEqual(store.plansDisplayPlan, .unknown)
            XCTAssertFalse(store.isRecheckingPreviouslyAllowedWorkspace)
            XCTAssertEqual(store.plansOverviewState, store.overviewState)
        }
    }

    func testDeliveryRefreshFromDeniedWorkspaceCannotRetainToday() async {
        let loader = BillingOverviewLoaderHarness()
        let store = BillingStore(configuration: testConfiguration(mode: .appleBackend), service: MockBillingService(),
                                 billingOverviewLoader: { try await loader.load(forceRefresh: $0) })
        let denied = testBackendOverview(planCode: "personal_monthly", workspaceAccess: .bool(false))
        store.apply(overview: denied)
        let read = Task { await store.refreshAfterDelivery(["renewal"]) }
        await loader.waitForCallCount(1)
        XCTAssertEqual(store.workspaceAccess, .checking)
        XCTAssertFalse(store.isRecheckingPreviouslyAllowedWorkspace)
        await loader.succeed(call: 1, with: denied)
        _ = await read.value
        XCTAssertEqual(store.workspaceAccess, .requiresPersonal)
        XCTAssertFalse(store.isRecheckingPreviouslyAllowedWorkspace)
    }

    func testReopeningPlansCannotRepeatAnAlreadyCheckedCreditExpiry() async {
        let expiry = Date().addingTimeInterval(-60)
        var snapshot = testCreditOverview(purchasedRemaining: 0, totalRemaining: 250)
        snapshot.aiCredits?.nextIncludedCreditExpiryAt = expiry
        let loader = BillingOverviewLoaderHarness()
        let store = BillingStore(configuration: testConfiguration(mode: .appleBackend), service: MockBillingService(),
                                 billingOverviewLoader: { try await loader.load(forceRefresh: $0) })
        store.apply(overview: snapshot)
        let check = Task { await store.refreshAtIncludedCreditExpiry(expiry) }
        await loader.waitForCallCount(1)
        await loader.succeed(call: 1, with: snapshot)
        await check.value
        await store.refreshAtIncludedCreditExpiry(expiry)
        let calls = await loader.callCount
        XCTAssertEqual(calls, 1)
    }

    func testPurchaseAndUpdateShareOverviewButNextRenewalGetsItsOwn() async {
        let service = MockBillingService()
        let loader = BillingOverviewLoaderHarness()
        let store = BillingStore(configuration: testConfiguration(mode: .appleBackend), service: service,
                                 billingOverviewLoader: { try await loader.load(forceRefresh: $0) })
        let personal = testBackendOverview(planCode: "personal_monthly")
        store.apply(overview: testBackendOverview(planCode: "free"))
        service.purchaseOutcome = .refreshCanonical(earlier: false, proofKey: "purchase")
        store.start()
        let product = BillingProduct(id: "monthly", displayName: "Monthly", description: "", displayPrice: "$4.99", periodLabel: "Every month")
        let purchase = Task { await store.purchase(product) }
        await loader.waitForCallCount(1)
        service.sendTransactionUpdate(.confirmedDelivery(proofKey: "purchase"))
        await loader.succeed(call: 1, with: personal)
        await purchase.value
        service.sendTransactionUpdate(.confirmedDelivery(proofKey: "purchase"))
        service.sendTransactionUpdate(.confirmedDelivery(proofKey: "renewal"))
        await loader.waitForCallCount(2)
        XCTAssertEqual(store.plansDisplayPlan, .personal)
        await loader.succeed(call: 2, with: personal)
        let renewal = await store.refreshAfterDelivery(["renewal"])
        XCTAssertTrue(renewal)
        let requests = await loader.forceRefreshRequests
        XCTAssertEqual(requests, [true, true])
    }

    func testCreditDeadlineDoesNotConsumeAnOlderForcedRead() async {
        let expiry = Date().addingTimeInterval(-1)
        var stale = testCreditOverview(purchasedRemaining: 0, totalRemaining: 250)
        stale.aiCredits?.nextIncludedCreditExpiryAt = expiry
        let fresh = testCreditOverview(purchasedRemaining: 0, totalRemaining: 0)
        let loader = BillingOverviewLoaderHarness()
        let store = BillingStore(configuration: testConfiguration(mode: .appleBackend), service: MockBillingService(),
                                 billingOverviewLoader: { try await loader.load(forceRefresh: $0) })
        store.apply(overview: stale)
        let old = Task { await store.refreshOverview(forceRefresh: true) }
        await loader.waitForCallCount(1)
        let drain = Task { @MainActor in
            await loader.succeed(call: 1, with: stale)
            await loader.waitForCallCount(2)
            await loader.succeed(call: 2, with: fresh)
        }
        await store.refreshAtIncludedCreditExpiry(expiry)
        await drain.value
        _ = await old.value
        XCTAssertEqual(store.aiCredits?.totalRemaining, 0)
        await store.refreshAtIncludedCreditExpiry(expiry)
        let requests = await loader.forceRefreshRequests
        XCTAssertEqual(requests, [true, true])
    }

    func testStatusCheckWithSeparateDeliveryAndReviewRefreshesAfterAnOlderRead() async throws {
        let loader = BillingOverviewLoaderHarness(), service = MockBillingService()
        let free = testBackendOverview(planCode: "free")
        // The status service throws for the unresolved proof; only the overview
        // reports the plan delivered by the other proof in that pass.
        service.restoreError = BillingServiceError.resolution(.review)
        let store = BillingStore(configuration: testConfiguration(mode: .appleBackend), service: service,
                                 billingOverviewLoader: { try await loader.load(forceRefresh: $0) })
        store.apply(overview: free)
        let old = Task { await store.refreshOverview(forceRefresh: true) }
        await loader.waitForCallCount(1)
        let status = Task { await store.retryActivation() }
        try await waitUntil { service.retryActivationCallCount == 1 }
        await loader.succeed(call: 1, with: free)
        _ = await old.value
        await loader.waitForCallCount(2)
        await loader.succeed(call: 2, with: testBackendOverview(planCode: "personal_monthly"))
        await status.value
        XCTAssertEqual(store.planResolution, .personal)
        XCTAssertEqual(store.subscriptionPurchaseNotice?.message, AppleResolutionIssue.review.localizedDescription)
        XCTAssertEqual(service.purchaseCallCount, 0)
    }

    #if DEBUG && STAGING && !BOARDS_COMMUNITY
    func testDeclinedSandboxTestLeavesFreeEligibleWithNoPurchaseOrCreditSuccess() async {
        let service = MockBillingService()
        let free = testBackendOverview(planCode: "free")
        let store = BillingStore(configuration: testConfiguration(mode: .appleBackend), service: service,
                                 billingOverviewLoader: { _ in free })
        store.apply(overview: free)
        let balance = store.creditBalance
        service.purchaseOutcome = .declinedSandboxTest
        await store.purchase(BillingProduct(id: "monthly", displayName: "Personal", description: "",
                                            displayPrice: "$5.99", periodLabel: "Every month"))
        XCTAssertFalse(store.subscriptionState.isActive)
        XCTAssertTrue(store.canStartSubscriptionPurchase)
        XCTAssertEqual(store.statusMessage, "An earlier Sandbox test was declined. No new subscription was started.")
        XCTAssertEqual(store.creditBalance, balance)
        XCTAssertNil(store.creditPurchaseSuccessEvent)
        XCTAssertEqual(service.purchaseCallCount, 1)
        XCTAssertEqual(service.creditPurchaseCallCount, 0)
        XCTAssertEqual(service.restoreCallCount, 0)
    }
    #endif

    func testFinishOnlyReplayNeverActivatesPersonalOrStartsAnotherPurchase() async {
        for explicitPurchase in [false, true] {
            let service = MockBillingService()
            let free = testBackendOverview(planCode: "free")
            let store = BillingStore(configuration: testConfiguration(mode: .appleBackend), service: service,
                                     billingOverviewLoader: { _ in free })
            store.apply(overview: free)
            if explicitPurchase {
                service.purchaseOutcome = .finishedEarlierPurchase
                await store.purchase(BillingProduct(id: "monthly", displayName: "Monthly", description: "",
                                                    displayPrice: "$4.99", periodLabel: "Every month"))
            } else {
                service.finishedEarlierPurchase = true
                await store.retryActivation()
            }
            XCTAssertEqual(store.statusMessage, BillingStatusCheck.historicalMessage)
            XCTAssertFalse(store.subscriptionState.isActive)
            XCTAssertEqual(service.purchaseCallCount, explicitPurchase ? 1 : 0)
            XCTAssertEqual(service.confirmCalls, 0)
            XCTAssertEqual(service.creditPurchaseCallCount, 0)
            XCTAssertEqual(service.restoreCallCount, 0)
        }
    }

    func testFailedDeliveryReadCanRetryAndCompletedProofDoesNotCrossAccountBoundary() async {
        let loader = BillingOverviewLoaderHarness()
        let store = BillingStore(configuration: testConfiguration(mode: .appleBackend), service: MockBillingService(),
                                 billingOverviewLoader: { try await loader.load(forceRefresh: $0) })
        for call in 1...3 {
            if call == 3 { _ = await store.prepareSessionAuthenticated(false) }
            let read = Task { await store.refreshAfterDelivery(["same-proof"]) }
            await loader.waitForCallCount(call)
            if call == 1 { await loader.fail(call: call, with: URLError(.timedOut)) }
            else { await loader.succeed(call: call, with: testBackendOverview(planCode: "free")) }
            let success = await read.value
            XCTAssertEqual(success, call > 1)
        }
    }

    func testPriorWarningCanBeCheckedAndOneExpiredMissedPurchaseCanBeConfirmedOnlyOnce() async throws {
        let service = MockBillingService()
        let free = testBackendOverview(planCode: "free")
        let store = BillingStore(configuration: testConfiguration(mode: .appleBackend), service: service,
                                 billingOverviewLoader: { _ in free })
        store.apply(overview: free)
        let period = AppleSubscriptionPeriod(account: "42", environment: "sandbox", product: "monthly",
            chain: "chain", transaction: "old", start: .distantPast, end: Date().addingTimeInterval(-60))
        let offer = AppleRecoveryOffer(id: UUID(), period: period, resume: false, isMissedPurchase: true)
        service.unconfirmedSubscriptionDelivery = true
        service.transactionProcessingResult = .init(lastFailure: .resolution(
            .endedPeriod(period, .unconfirmedDeliveryOnExpiredChain)))
        _ = await store.recoverSessionTransactions()
        let warning = try XCTUnwrap(store.subscriptionPurchaseNotice)
        XCTAssertTrue(warning.isDeliveryNotice)
        XCTAssertNil(warning.recoveryOffer)

        // Checking the old warning must surface the new action without applying it.
        service.reconciliationError = .resolution(.offer(offer))
        await store.retryActivation()
        store.expireRecoveryOfferIfNeeded(offer)
        let action = try XCTUnwrap(store.subscriptionPurchaseNotice)
        XCTAssertTrue(action.needsOwnershipRecovery)
        XCTAssertEqual(action.recoveryOffer, offer)
        XCTAssertTrue(store.canRestoreAppStorePurchases)
        XCTAssertFalse(store.isActiveSubscriptionManagedOutsideApple)
        XCTAssertFalse(store.isCheckingEarlierPurchases)
        XCTAssertFalse(store.isPerformingStoreKitOperation)
        XCTAssertEqual(service.confirmCalls, 0)
        XCTAssertEqual(service.retryActivationCallCount, 1)

        await store.confirmSubscriptionRecovery(offer)
        await store.confirmSubscriptionRecovery(offer)
        XCTAssertEqual(service.confirmCalls, 1)
        XCTAssertEqual(service.purchaseCallCount, 0)
        XCTAssertEqual(service.restoreCallCount, 0)
        XCTAssertNil(store.activationIssue?.recoveryOffer)
        XCTAssertEqual(store.statusMessage, "Earlier purchase applied. No new subscription was started.")
        XCTAssertEqual(store.planResolution, .freeCloud)
    }

    func testAppliedPurchaseUnlocksControlsBeforeHistoricalChecksFinish() async {
        let service = MockBillingService()
        let applyGate = BillingOperationGate(), sweepGate = BillingOperationGate()
        service.confirmGate = applyGate
        service.sweepGate = sweepGate
        let overview = testBackendOverview(planCode: "personal_monthly")
        let store = BillingStore(configuration: testConfiguration(mode: .appleBackend), service: service,
                                 billingOverviewLoader: { _ in overview })
        let offer = AppleRecoveryOffer(id: UUID(), period: .init(account: "A", environment: "sandbox", product: "monthly",
            chain: "chain", transaction: "period", start: .distantPast, end: Date()), resume: false, isMissedPurchase: true)
        service.transactionProcessingResult = .init(lastFailure: .resolution(.offer(offer)))
        _ = await store.recoverSessionTransactions()
        let apply = Task { await store.confirmSubscriptionRecovery(offer) }
        await applyGate.waitForCallCount(1)
        XCTAssertTrue(store.isPerformingStoreKitOperation)
        XCTAssertFalse(store.isLinkingSubscription)
        XCTAssertNil(store.statusMessage)
        await store.confirmSubscriptionRecovery(offer)
        XCTAssertEqual(service.confirmCalls, 1)
        await applyGate.releaseAll()
        await sweepGate.waitForCallCount(1)
        XCTAssertEqual(store.statusMessage, "Earlier purchase applied. No new subscription was started.")
        XCTAssertEqual(store.planResolution, .personal)
        XCTAssertTrue(store.isCheckingEarlierPurchases)
        XCTAssertFalse(store.isPerformingStoreKitOperation)
        // An update can replay an offer while the previously applied group is settling.
        _ = await store.recoverSessionTransactions()
        XCTAssertNil(store.activationIssue)
        await store.confirmSubscriptionRecovery(offer)
        XCTAssertEqual(service.confirmCalls, 1)
        store.resetAccountBillingSnapshot()
        XCTAssertFalse(store.isCheckingEarlierPurchases)
        await sweepGate.releaseAll()
        await apply.value
        XCTAssertNil(store.statusMessage)
        XCTAssertNil(store.activationIssue)
    }

    func testHistoricalCheckCanStillSurfaceAnUnresolvedPurchaseAfterSuccess() async {
        let service = MockBillingService()
        let loader = BillingOverviewLoaderHarness()
        let store = BillingStore(configuration: testConfiguration(mode: .appleBackend), service: service,
                                 billingOverviewLoader: { try await loader.load(forceRefresh: $0) })
        let offer = AppleRecoveryOffer(id: UUID(), period: .init(account: "A", environment: "sandbox", product: "monthly",
            chain: "chain", transaction: "period", start: .distantPast, end: Date()), resume: false, isMissedPurchase: true)
        service.transactionProcessingResult = .init(lastFailure: .resolution(.offer(offer)))
        service.sweepResult = .init(processed: [
            .init(transactionId: "top-up", productId: "credits", kind: .creditPack, response: nil,
                  exactDisposition: "delivered", deliveryProofKey: "sweep-proof")
        ], lastFailure: .resolution(.review))
        _ = await store.recoverSessionTransactions()
        let apply = Task { await store.confirmSubscriptionRecovery(offer) }
        await loader.waitForCallCount(1)
        await loader.succeed(call: 1, with: testCreditOverview(purchasedRemaining: 0, totalRemaining: 250))
        await loader.waitForCallCount(2)
        await loader.succeed(call: 2, with: testCreditOverview(purchasedRemaining: 500, totalRemaining: 750))
        await apply.value
        XCTAssertEqual(store.aiCredits?.totalRemaining, 750)
        XCTAssertEqual(store.statusMessage, "Earlier purchase applied. No new subscription was started.")
        XCTAssertEqual(store.activationIssue?.message, AppleResolutionIssue.review.localizedDescription)
        XCTAssertFalse(store.isCheckingEarlierPurchases)
        XCTAssertFalse(store.isPerformingStoreKitOperation)
        let revision = store.authoritativeBillingRefreshRevision
        XCTAssertNotNil(store.lastSuccessfulDeliveryReadStart)
        _ = await store.refreshAfterDelivery(["sweep-proof"])
        XCTAssertEqual(store.authoritativeBillingRefreshRevision, revision)
    }
    func testReviewOfferSurvivesOnlyOlderPeriodsOnItsOwnChainUntilItExpires() async {
        let now = Date()
        func period(_ id: String, current: Bool = false, account: String = "A", chain: String = "C") -> AppleSubscriptionPeriod {
            .init(account: account, environment: "sandbox", product: "monthly", chain: chain, transaction: id,
                  start: now.addingTimeInterval(current ? -30 : -330), end: now.addingTimeInterval(current ? 270 : -30))
        }
        let offer = AppleRecoveryOffer(id: UUID(), period: period("new", current: true), resume: false)
        let service = MockBillingService()
        let store = BillingStore(configuration: testConfiguration(mode: .appleBackend), service: service)
        func receive(_ issue: AppleResolutionIssue) async {
            service.transactionProcessingResult = .init(lastFailure: .resolution(issue))
            _ = await store.recoverSessionTransactions()
        }
        for reason in [AppleResolutionIssue.EndedReason.recoveryPeriodEnded, .unconfirmedDelivery, .unconfirmedDeliveryOnExpiredChain] {
            let old = AppleResolutionIssue.endedPeriod(period("old"), reason)
            await receive(old)
            await receive(.offer(offer))
            await receive(old)
            XCTAssertEqual(store.activationIssue?.recoveryOffer, offer)
        }
        for other in [period("old", account: "B"), period("old", chain: "D"), period("new")] {
            await receive(.offer(offer))
            await receive(.endedPeriod(other, .recoveryPeriodEnded))
            XCTAssertNil(store.activationIssue?.recoveryOffer)
        }
        await receive(.offer(offer))
        await receive(.review)
        XCTAssertNil(store.activationIssue?.recoveryOffer)
        let replacement = AppleRecoveryOffer(id: UUID(), period: offer.period, resume: true)
        await receive(.offer(replacement))
        store.expireRecoveryOfferIfNeeded(offer, now: offer.period.end)
        XCTAssertEqual(store.activationIssue?.recoveryOffer, replacement)
        store.expireRecoveryOfferIfNeeded(replacement, now: offer.period.end)
        XCTAssertNil(store.activationIssue?.recoveryOffer)
        XCTAssertEqual(service.purchaseCallCount, 0)
        XCTAssertEqual(service.restoreCallCount, 0)
    }

    func testReviewAccountSurvivesSupportGrantRefreshAndBlockedSubscribe() async {
        let service = MockBillingService()
        var replacement = testBackendOverview(planCode: "personal_monthly")
        replacement.status?.accessSource = "complimentary"
        replacement.status?.accessGrantType = "support"
        replacement.status?.managementMode = "complimentary"
        replacement.status?.provider = nil
        let snapshot = replacement
        let store = BillingStore(configuration: testConfiguration(mode: .appleBackend), service: service,
                                 billingOverviewLoader: { _ in snapshot })
        store.apply(overview: snapshot)
        let now = Date()
        func offer(_ id: String, _ offset: Double) -> AppleRecoveryOffer {
            .init(id: UUID(), period: .init(account: "A", environment: "sandbox", product: "monthly",
                chain: "C", transaction: id, start: now.addingTimeInterval(offset),
                end: now.addingTimeInterval(offset + 300)), resume: false)
        }
        let previous = offer("previous", -280), newest = offer("renewal", 20)
        var batch = BillingTransactionReconciliationResult()
        for ticket in [previous, newest, previous] {
            batch.record(.resolution(.offer(ticket)))
            service.transactionProcessingResult = .init(lastFailure: .resolution(.offer(ticket)))
            _ = await store.recoverSessionTransactions()
        }
        XCTAssertEqual(batch.lastFailure, .resolution(.offer(newest)))
        _ = await store.refreshOverview(forceRefresh: true)
        XCTAssertEqual(store.subscriptionPurchaseNotice?.recoveryOffer, newest)
        service.supportStatusExpired = false
        await store.purchase(.init(id: "monthly", displayName: "Personal Monthly", description: "", displayPrice: "$1", periodLabel: "Monthly"))
        XCTAssertEqual(store.subscriptionPurchaseNotice?.recoveryOffer, newest)
        XCTAssertEqual(service.purchaseCallCount, 0)
        XCTAssertEqual(service.confirmCalls, 0)
        for issue in [AppleResolutionIssue.review, .unknownOwner] {
            service.transactionProcessingResult = .init(lastFailure: .resolution(issue))
            _ = await store.recoverSessionTransactions()
            _ = await store.refreshOverview(forceRefresh: true)
            XCTAssertEqual(store.subscriptionPurchaseNotice?.message, issue.localizedDescription)
        }
        store.resetAccountBillingSnapshot()
        XCTAssertNil(store.subscriptionPurchaseNotice)
    }

    func testColdLaunchMixedRenewalsRetainBackgroundGuidanceUntilExactReceipt() async throws {
        for olderFirst in [false, true] {
            let (startup, unresolved, resolved) = await mixedAppleRenewalStartup(olderFirst: olderFirst)
            XCTAssertTrue(unresolved.unconfirmed)
            XCTAssertFalse(resolved.unconfirmed)
            let service = MockBillingService()
            let personal = testBackendOverview(planCode: "personal_monthly")
            let store = BillingStore(configuration: testConfiguration(mode: .appleBackend), service: service,
                                     billingOverviewLoader: { _ in personal })
            store.apply(overview: testBackendOverview(planCode: "free"))
            store.start()
            service.unconfirmedSubscriptionDelivery = unresolved.unconfirmed
            service.sendTransactionUpdate(.subscriptionDeliveryChanged)
            try await waitUntil { store.hasUnconfirmedSubscriptionDelivery }
            service.transactionProcessingResult = startup
            _ = await store.recoverSessionTransactions()
            XCTAssertEqual(store.planResolution, .personal)
            let notice = try XCTUnwrap(store.subscriptionPurchaseNotice)
            XCTAssertTrue(notice.isDeliveryNotice)
            XCTAssertFalse(notice.isEarlierPurchaseResult)
            XCTAssertFalse(store.showsEarlierPurchaseGuidance)
            XCTAssertNil(store.errorMessage)
            store.apply(overview: testBackendOverview(planCode: "free"))
            XCTAssertEqual(store.planResolution, .freeCloud)
            XCTAssertEqual(store.subscriptionPurchaseNotice, notice)
            XCTAssertFalse(store.showsEarlierPurchaseGuidance)
            XCTAssertTrue(store.canRestoreAppStorePurchases)
            XCTAssertTrue(store.canStartSubscriptionPurchase)
            service.unconfirmedSubscriptionDelivery = resolved.unconfirmed
            service.sendTransactionUpdate(.subscriptionDeliveryChanged)
            try await waitUntil { store.subscriptionPurchaseNotice == nil }
            XCTAssertEqual(service.purchaseCallCount, 0)
            XCTAssertEqual(service.confirmCalls, 0)
            XCTAssertEqual(service.restoreCallCount, 0)
        }
    }

    func testPendingDeliveryNoticeFollowsCurrentPlanWithoutInferringDelivery() async throws {
        let service = MockBillingService()
        let store = BillingStore(configuration: testConfiguration(mode: .appleBackend), service: service)
        store.start()
        service.unconfirmedSubscriptionDelivery = true
        service.sendTransactionUpdate(.subscriptionDeliveryChanged)
        try await waitUntil { store.subscriptionPurchaseNotice != nil }
        let issue = try XCTUnwrap(store.subscriptionPurchaseNotice)
        XCTAssertEqual(issue.purchaseMessage(for: store.planResolution), issue.message)
        store.apply(overview: testBackendOverview(planCode: "personal_monthly"))
        XCTAssertEqual(store.subscriptionPurchaseNotice?.purchaseMessage(for: store.planResolution),
                       "Your Personal plan is active. " + issue.message)
        store.apply(overview: testBackendOverview(planCode: "free"))
        XCTAssertEqual(store.subscriptionPurchaseNotice?.purchaseMessage(for: store.planResolution),
                       "Your current plan is Free Cloud. " + issue.message)
        service.unconfirmedSubscriptionDelivery = false
        service.sendTransactionUpdate(.subscriptionDeliveryChanged)
        try await waitUntil { store.subscriptionPurchaseNotice == nil }
        XCTAssertEqual(store.planResolution, .freeCloud)
        XCTAssertEqual(service.purchaseCallCount, 0)
    }
    func testDeletionProblemBlocksAccessWithoutReportingBillingOutage() async {
        let store = BillingStore(
            configuration: testConfiguration(mode: .appleBackend), service: MockBillingService(),
            billingOverviewLoader: { _ in
                throw APIError.requestFailed(409, "Deletion pending",
                    rawBody: "{\"code\":\"account_deletion_in_progress\"}")
            })
        store.apply(overview: testBackendOverview(planCode: "personal_monthly"))
        let refreshed = await store.refreshOverview(forceRefresh: true)
        XCTAssertFalse(refreshed)
        XCTAssertTrue(store.hasPendingAccountDeletion)
        XCTAssertEqual(store.workspaceAccess, .unavailable)
        XCTAssertNil(store.billingAvailabilityIssue)
        XCTAssertNil(store.errorMessage)
        XCTAssertEqual(store.statusTitle(), "Account deletion in progress")
    }

    func testMicrosoftToDoGateDescribesImportWithoutPromisingSync() {
        let gate = BillingFeatureGate(featureKey: "integrations.microsoft_todo")
        XCTAssertEqual(gate.title, "Personal required")
        XCTAssertEqual(gate.message, "Upgrade to the Personal plan to import from Microsoft To Do.")
    }
    func testQuotaDenialsDoNotInventLimitsWithoutAnOverview() {
        XCTAssertEqual(BillingFeatureGate(featureKey: "max_boards").message,
            "Your account's board limit has been reached. Review your plan or upgrade to Personal for unlimited boards.")
        XCTAssertEqual(BillingFeatureGate(featureKey: "max_tasks").message,
            "Your account's shared task limit has been reached. Archive tasks to free capacity or upgrade to Personal for unlimited tasks.")
    }

    func testFreeCloudPlanFallbackUsesAccountWideThreeBoardsAndSeventyFiveTasks() {
        let rows = FreeCloudPlanPresentation.rows(overview: nil)
        XCTAssertTrue(rows.contains("1 workspace and 3 boards"))
        XCTAssertTrue(rows.contains("75 tasks total across your account"))
        XCTAssertTrue(rows.contains("Completed tasks count until archived"))
        XCTAssertTrue(rows.contains("3 lists, 30 list items"))
    }

    func testFreeCloudPlanPreservesAuthoritativeZeroAndPluralization() {
        for amount in [0, 1, 3] {
            let overview = BillingOverview(
                plans: [], status: nil,
                entitlements: BackendBillingEntitlements(
                    productCode: "kanban_tasker", accountId: "test", planCode: "free",
                    subscriptionStatus: "inactive",
                    features: ["max_boards": .int(amount), "max_tasks": .int(amount)]
                ),
                usageSummary: nil, storageUsage: nil, aiCredits: nil
            )
            let rows = FreeCloudPlanPresentation.rows(overview: overview)
            XCTAssertTrue(rows.contains("1 workspace and \(amount) \(amount == 1 ? "board" : "boards")"))
            XCTAssertTrue(rows.contains("\(amount) \(amount == 1 ? "task" : "tasks") total across your account"))
        }
    }

    func testFreeCloudAliasAndNumericFormsPreserveEntitlementAuthority() {
        for code in ["free_cloud", " FREE_CLOUD ", " FREE ", "free-cloud", "free.cloud"] {
            let overview = BillingOverview(
                plans: [BackendBillingPlan(planCode: "free_cloud", displayName: "Free Cloud", billingInterval: "none",
                    features: ["max_boards": .int(3), "max_tasks": .int(75)])], status: nil,
                entitlements: BackendBillingEntitlements(productCode: "kanban_tasker", accountId: "test", planCode: code,
                    subscriptionStatus: "inactive", features: ["max_boards": .double(1), "max_tasks": .string("0"),
                        "max_lists": .int(1), "max_list_items": .string("1")]),
                usageSummary: nil, storageUsage: nil, aiCredits: nil
            )
            let rows = FreeCloudPlanPresentation.rows(overview: overview)
            XCTAssertTrue(rows.contains("1 workspace and 1 board"))
            XCTAssertTrue(rows.contains("0 tasks total across your account"))
            XCTAssertTrue(rows.contains("1 list, 1 list item"))
        }
    }

    func testFreeCloudCatalogAliasSuppliesLimitsWithoutCurrentFreeEntitlements() {
        let overview = BillingOverview(
            plans: [BackendBillingPlan(planCode: "free-cloud", displayName: "Free Cloud", billingInterval: "none",
                features: ["max_boards": .string("2"), "max_tasks": .double(60)])], status: nil, entitlements: nil,
            usageSummary: nil, storageUsage: nil, aiCredits: nil
        )
        let rows = FreeCloudPlanPresentation.rows(overview: overview)
        XCTAssertTrue(rows.contains("1 workspace and 2 boards"))
        XCTAssertTrue(rows.contains("60 tasks total across your account"))
    }

    func testInvalidQuotaNumbersUseNextAuthoritativeSourceOrFallback() {
        let invalid: [BillingFeatureValue] = [.double(1.5), .double(.infinity), .double(.nan),
            .double(Double.greatestFiniteMagnitude), .double(-1), .string("999999999999999999999999999999"), .string("1.5")]
        for value in invalid {
            for hasCatalog in [true, false] {
                let overview = BillingOverview(
                    plans: hasCatalog ? [BackendBillingPlan(planCode: "free", displayName: "Free Cloud", billingInterval: "none",
                        features: ["max_boards": .int(2), "max_tasks": .int(60)])] : [], status: nil,
                    entitlements: BackendBillingEntitlements(productCode: "kanban_tasker", accountId: "test", planCode: "free",
                        subscriptionStatus: "inactive", features: ["max_boards": value, "max_tasks": value]),
                    usageSummary: nil, storageUsage: nil, aiCredits: nil)
                let rows = FreeCloudPlanPresentation.rows(overview: overview)
                XCTAssertTrue(rows.contains(hasCatalog ? "1 workspace and 2 boards" : "1 workspace and 3 boards"))
                XCTAssertTrue(rows.contains(hasCatalog ? "60 tasks total across your account" : "75 tasks total across your account"))
            }
        }
    }

    func testPersonalEntitlementsDoNotReplaceFreeComparisonLimits() {
        for hasFreeCatalog in [true, false] {
            let overview = BillingOverview(
                plans: hasFreeCatalog ? [BackendBillingPlan(
                    planCode: "free_cloud", displayName: "Free Cloud", billingInterval: "none",
                    features: ["max_boards": .int(2), "max_tasks": .int(60)]
                )] : [], status: nil,
                entitlements: BackendBillingEntitlements(
                    productCode: "kanban_tasker", accountId: "test", planCode: "personal_monthly",
                    subscriptionStatus: "active", features: ["max_boards": .int(999), "max_tasks": .int(999)]
                ),
                usageSummary: nil, storageUsage: nil, aiCredits: nil
            )
            let rows = FreeCloudPlanPresentation.rows(overview: overview)
            XCTAssertTrue(rows.contains(hasFreeCatalog ? "1 workspace and 2 boards" : "1 workspace and 3 boards"))
            XCTAssertTrue(rows.contains(hasFreeCatalog ? "60 tasks total across your account" : "75 tasks total across your account"))
            XCTAssertFalse(rows.contains(where: { $0.contains("999") }))
        }
    }

    func testPersonalStorageMetadataSupportsTwentyFiveGBAndReservations() throws {
        let gib: Int64 = 1_073_741_824
        for usedGB: Int64 in [12, 24] {
            let usage = try JSONDecoder().decode(AttachmentStorageUsage.self, from: Data("""
                {"usedBytes": \(usedGB * gib), "reservedBytes": \(gib),
                 "limitBytes": \(25 * gib), "availableBytes": \((24 - usedGB) * gib),
                 "attachmentsEnabled": true}
                """.utf8))
            XCTAssertEqual(usage.usedBytes, usedGB * gib)
            XCTAssertEqual(usage.reservedBytes, gib)
            XCTAssertEqual(usage.limitBytes, 25 * gib)
            XCTAssertEqual(usage.availableBytes, (24 - usedGB) * gib)
            XCTAssertEqual(BillingByteFormatter.string(fromByteCount: try XCTUnwrap(usage.limitBytes)), "25 GB")
            XCTAssertEqual(BillingByteFormatter.string(fromByteCount: usage.usedBytes), "\(usedGB) GB")
            XCTAssertEqual(usage.usedBytes + usage.reservedBytes + (try XCTUnwrap(usage.availableBytes)), 25 * gib)
        }
    }

    func testBillingConfigParsesYesNoAndProductIds() {
        XCTAssertEqual(AppConfiguration.boolValue("YES"), true)
        XCTAssertEqual(AppConfiguration.boolValue("no"), false)
        XCTAssertEqual(BillingMode(configurationValue: "appleBackend"), .appleBackend)
        XCTAssertEqual(BillingMode(configurationValue: "backendVerifiedApple"), .appleBackend)
        XCTAssertEqual(BillingMode(configurationValue: "backendApple"), .appleBackend)
        XCTAssertEqual(
            AppConfiguration.listValue("one, two,three"),
            ["one", "two", "three"]
        )
    }

    func testCurrentDebugConfigurationReadsBillingKeys() {
        XCTAssertTrue(AppConfiguration.current.billing.isEnabled)
        XCTAssertEqual(AppConfiguration.current.billing.mode, .appleBackend)
        XCTAssertEqual(AppConfiguration.current.billing.subscriptionProductIds, BillingConfiguration.defaultSubscriptionProductIds)
        XCTAssertEqual(AppConfiguration.current.billing.creditProductIds, BillingConfiguration.defaultCreditProductIds)
        XCTAssertEqual(BillingConfiguration.defaultSubscriptionProductIds, [
            "com.johnsontech.kanbantasker.personal.monthly"
        ])
    }

    private var monthlyCatalogProduct: BillingProduct {
        .init(id: "monthly", displayName: "Monthly", description: "", displayPrice: "$4.99", periodLabel: "Every month")
    }

    func testPlansLoadsCatalogOnceWhenWorkspaceBecomesReadyWithoutAnotherPageVisit() async throws {
        let service = MockBillingService()
        let store = BillingStore(configuration: testConfiguration(mode: .appleBackend), service: service)
        var visit = PlansCatalogVisit()
        XCTAssertNil(store.productCatalogLoadKey(for: .available))
        store.apply(overview: testBackendOverview(planCode: "personal_monthly"))
        XCTAssertNil(store.productCatalogLoadKey(for: .checking))
        XCTAssertFalse(visit.beginIfReady(store.productCatalogLoadKey(for: .checking)))
        XCTAssertNil(store.productCatalogLoadKey(for: .workspaceUnavailable(message: "Unavailable")))
        XCTAssertEqual(store.productCatalogState, .idle)
        XCTAssertTrue(store.productCatalogState.isAwaitingResult)
        let key = try XCTUnwrap(store.productCatalogLoadKey(for: .available))
        service.products = [monthlyCatalogProduct]
        if visit.beginIfReady(key) { await store.loadProducts() }
        XCTAssertFalse(visit.beginIfReady(nil))
        XCTAssertFalse(visit.beginIfReady(key))
        XCTAssertEqual(store.subscriptionProducts, [monthlyCatalogProduct])
        XCTAssertEqual(store.productCatalogState, .loaded)
        XCTAssertEqual(service.loadProductsCallCount, 1)
        XCTAssertEqual(store.planResolution, .personal)
    }

    func testEmptyAndFailedCatalogCanBeRetriedWithoutRecheckingAccessOrMakingAPurchase() async throws {
        let service = MockBillingService()
        let store = BillingStore(configuration: testConfiguration(mode: .appleBackend), service: service)
        store.apply(overview: testBackendOverview(planCode: "free"))
        let key = try XCTUnwrap(store.productCatalogLoadKey(for: .subscriptionRequired(message: "Upgrade")))
        var visit = PlansCatalogVisit()
        if visit.beginIfReady(key) { await store.loadProducts() }
        XCTAssertEqual(store.productCatalogState, .loaded)
        XCTAssertTrue(store.subscriptionProducts.isEmpty)
        XCTAssertNil(store.statusMessage)
        service.loadError = URLError(.notConnectedToInternet)
        await store.loadProducts()
        XCTAssertEqual(store.productCatalogState, .failed)
        XCTAssertFalse(visit.beginIfReady(key))
        XCTAssertEqual(service.loadProductsCallCount, 2)
        service.loadError = nil
        service.products = [monthlyCatalogProduct]
        await store.loadProducts()
        XCTAssertEqual(store.subscriptionProducts, [monthlyCatalogProduct])
        XCTAssertEqual(store.planResolution, .freeCloud)
        XCTAssertEqual(service.purchaseCallCount, 0)
        XCTAssertEqual(service.restoreCallCount, 0)
    }

    func testConcurrentCatalogRequestsJoinTheSameStoreKitLookup() async {
        let service = MockBillingService()
        let store = BillingStore(configuration: testConfiguration(), service: service)
        let gate = BillingOperationGate()
        service.catalogGate = gate
        let first = Task { await store.loadProducts() }
        await gate.waitForCallCount(1)
        service.catalogGate = nil
        let started = expectation(description: "Second caller joined while the first lookup was suspended")
        let second = Task { started.fulfill(); await store.loadProducts() }
        await fulfillment(of: [started], timeout: 2)
        await gate.releaseAll()
        await first.value
        await second.value
        XCTAssertEqual(service.loadProductsCallCount, 1)
        XCTAssertEqual(store.productCatalogState, .loaded)
    }

    func testCatalogRetainsCardsDuringRefreshAndRejectsLateSessionResult() async {
        let service = MockBillingService()
        let store = BillingStore(configuration: testConfiguration(mode: .appleBackend), service: service)
        service.products = [monthlyCatalogProduct]
        await store.loadProducts()
        let gate = BillingOperationGate()
        service.catalogGate = gate
        let refresh = Task { await store.loadProducts() }
        await gate.waitForCallCount(1)
        XCTAssertEqual(store.subscriptionProducts, [monthlyCatalogProduct])
        XCTAssertEqual(store.productCatalogState, .loading)
        _ = await store.prepareSessionAuthenticated(false)
        await gate.releaseAll()
        await refresh.value
        XCTAssertEqual(store.productCatalogState, .idle)
        XCTAssertTrue(store.products.isEmpty)
    }

    func testLoadProductsSuccess() async {
        let service = MockBillingService()
        service.products = [
            BillingProduct(
                id: "monthly",
                displayName: "Monthly",
                description: "Month plan",
                displayPrice: "$4.99",
                periodLabel: "Every month"
            )
        ]
        let store = BillingStore(configuration: testConfiguration(), service: service)

        await store.loadProducts()

        XCTAssertEqual(store.products.map(\.id), ["monthly"])
        XCTAssertNil(store.errorMessage)
    }

    func testLoadProductsReportsMissingConfiguredProducts() async {
        let service = MockBillingService()
        service.products = [
            BillingProduct(
                id: "credits500",
                displayName: "500 AI Credits",
                description: "AI credit pack",
                displayPrice: "$4.99",
                periodLabel: "One-time",
                kind: .creditPack,
                creditAmount: 500
            )
        ]
        let store = BillingStore(configuration: testConfiguration(), service: service)

        await store.loadProducts()

        XCTAssertEqual(store.products.map(\.id), ["credits500"])
        XCTAssertTrue(store.missingProductIds.contains("credits1500"))
        XCTAssertTrue(store.productLoadDebugMessage?.contains("credits1500") ?? false)
        XCTAssertTrue(store.diagnostics.missingProductIds.contains("credits1500"))
    }

    func testLoadProductsFailureStoresError() async {
        let service = MockBillingService()
        service.loadError = BillingServiceError.productUnavailable("monthly")
        let store = BillingStore(configuration: testConfiguration(), service: service)

        await store.loadProducts()

        XCTAssertEqual(store.products, [])
        XCTAssertNil(store.errorMessage)
        XCTAssertEqual(
            store.productLoadErrorMessage,
            BillingServiceError.productUnavailable("monthly").localizedDescription
        )
    }

    func testPurchaseSuccessActivatesEntitlement() async {
        let entitlement = testEntitlement(productId: "monthly")
        let service = MockBillingService()
        service.purchaseOutcome = .purchased(entitlement)
        let store = BillingStore(configuration: testConfiguration(), service: service)
        let revision = store.workspaceAccessRefreshRevision

        await store.purchase(BillingProduct(id: "monthly", displayName: "Monthly", description: "", displayPrice: "$4.99", periodLabel: "Every month"))

        XCTAssertEqual(store.subscriptionState, .active(entitlement))
        XCTAssertEqual(store.statusMessage, "Personal is active.")
        XCTAssertNil(store.creditPurchaseSuccessEvent)
        XCTAssertGreaterThan(store.workspaceAccessRefreshRevision, revision)
    }

    func testPurchaseCancelledKeepsCurrentState() async {
        let service = MockBillingService()
        service.purchaseOutcome = .userCancelled
        let store = BillingStore(configuration: testConfiguration(), service: service)
        let revision = store.workspaceAccessRefreshRevision

        await store.purchase(BillingProduct(id: "monthly", displayName: "Monthly", description: "", displayPrice: "$4.99", periodLabel: "Every month"))

        XCTAssertEqual(store.subscriptionState, .notSubscribed)
        XCTAssertEqual(store.statusMessage, "Purchase cancelled.")
        XCTAssertNil(store.creditPurchaseSuccessEvent)
        XCTAssertEqual(store.workspaceAccessRefreshRevision, revision)
    }

    func testPurchasePendingSetsPendingState() async {
        let service = MockBillingService()
        service.purchaseOutcome = .pending
        let store = BillingStore(configuration: testConfiguration(), service: service)

        await store.purchase(BillingProduct(id: "monthly", displayName: "Monthly", description: "", displayPrice: "$4.99", periodLabel: "Every month"))

        XCTAssertEqual(store.subscriptionState, .pending)
        XCTAssertEqual(store.statusMessage, "Purchase is pending approval.")
        XCTAssertNil(store.creditPurchaseSuccessEvent)
    }

    func testSubscriptionPurchaseDoesNotRetryActivationBeforePurchase() async {
        let entitlement = testEntitlement(productId: "monthly")
        let service = MockBillingService(entitlement: entitlement)
        service.purchaseOutcome = .purchased(entitlement)
        let store = BillingStore(configuration: testConfiguration(), service: service)

        await store.purchase(BillingProduct(
            id: "monthly",
            displayName: "Monthly",
            description: "",
            displayPrice: "$4.99",
            periodLabel: "Every month"
        ))

        XCTAssertEqual(service.purchaseCallCount, 1)
        XCTAssertEqual(service.retryActivationCallCount, 0)
        XCTAssertEqual(store.subscriptionState, .active(entitlement))
    }

    func testPurchaseWaitsForInFlightOverviewRefreshInsteadOfConsumingTap() async throws {
        let loader = BillingOverviewLoaderHarness()
        let service = MockBillingService()
        service.purchaseOutcome = .pending
        let store = BillingStore(
            configuration: testConfiguration(mode: .appleBackend),
            service: service,
            billingOverviewLoader: { forceRefresh in
                try await loader.load(forceRefresh: forceRefresh)
            }
        )
        store.apply(overview: testBackendOverview(planCode: "free"))
        let product = BillingProduct(
            id: "monthly",
            displayName: "Monthly",
            description: "",
            displayPrice: "$4.99",
            periodLabel: "Every month"
        )

        let refresh = Task { @MainActor in
            await store.refreshOverview(forceRefresh: true)
        }
        await loader.waitForCallCount(1)

        let purchase = Task { @MainActor in
            await store.purchase(product)
        }
        try await waitUntil {
            store.purchasingProductId == product.id
        }

        XCTAssertEqual(store.overviewState, .refreshing)
        XCTAssertEqual(service.purchaseCallCount, 0)

        await loader.succeed(call: 1, with: testBackendOverview(planCode: "free"))
        let refreshResult = await refresh.value
        XCTAssertTrue(refreshResult)
        await purchase.value

        XCTAssertEqual(service.purchaseCallCount, 1)
        XCTAssertEqual(store.subscriptionState, .pending)
        XCTAssertNil(store.purchasingProductId)
    }

    func testStoreKitOperationsAreMutuallyExclusiveWhilePurchaseIsPending() async {
        let gate = BillingOperationGate()
        let service = MockBillingService()
        service.purchaseOutcome = .pending
        service.purchaseGate = gate
        let store = BillingStore(
            configuration: testConfiguration(mode: .appleBackend),
            service: service
        )
        store.apply(overview: testBackendOverview(planCode: "free"))
        let product = BillingProduct(
            id: "monthly",
            displayName: "Monthly",
            description: "",
            displayPrice: "$4.99",
            periodLabel: "Every month"
        )

        let firstPurchase = Task { @MainActor in
            await store.purchase(product)
        }
        await gate.waitForCallCount(1)
        XCTAssertTrue(store.isPerformingStoreKitOperation)

        let duplicatePurchase = Task { @MainActor in
            await store.purchase(product)
        }
        let overlappingRestore = Task { @MainActor in
            await store.restorePurchases()
        }
        let overlappingRetry = Task { @MainActor in
            await store.retryActivation()
        }
        await duplicatePurchase.value
        await overlappingRestore.value
        await overlappingRetry.value

        XCTAssertEqual(service.purchaseCallCount, 1)
        XCTAssertEqual(service.restoreCallCount, 0)
        XCTAssertEqual(service.retryActivationCallCount, 0)

        await gate.releaseAll()
        await firstPurchase.value

        XCTAssertEqual(store.subscriptionState, .pending)
        XCTAssertFalse(store.isPerformingStoreKitOperation)
    }

    func testCreditPackPurchaseAddsLocalCreditsInStoreKitLocalMode() async {
        let service = MockBillingService()
        let store = BillingStore(configuration: testConfiguration(mode: .storekitLocal), service: service)

        await store.purchase(BillingProduct(
            id: "credits500",
            displayName: "500 Credits",
            description: "AI credit pack",
            displayPrice: "$4.99",
            periodLabel: "One-time",
            kind: .creditPack,
            creditAmount: 500
        ))

        XCTAssertEqual(store.creditBalance, 500)
        XCTAssertEqual(store.statusMessage, "Added 500 AI credits.")
        XCTAssertEqual(store.creditPurchaseSuccessEvent?.message, "Credits added")
    }

    func testExactCreditReceiptShowsSuccessOnlyAfterCurrentBalanceRead() async {
        for succeeded in [true, false] {
            let service = MockBillingService(), loader = BillingOverviewLoaderHarness()
            service.creditDeliveryProof = "proof"
            let store = BillingStore(configuration: testConfiguration(mode: .appleBackend), service: service,
                                     billingOverviewLoader: { try await loader.load(forceRefresh: $0) })
            store.apply(overview: testCreditOverview(purchasedRemaining: 25, totalRemaining: 25))
            let purchase = Task { await store.purchase(testCreditProduct()) }
            await loader.waitForCallCount(1)
            XCTAssertEqual(store.creditBalance, 25)
            XCTAssertNil(store.creditPurchaseSuccessEvent)
            if succeeded { await loader.succeed(call: 1, with: testCreditOverview(purchasedRemaining: 525, totalRemaining: 525)) }
            else { await loader.fail(call: 1, with: URLError(.timedOut)) }
            await purchase.value
            XCTAssertEqual(store.creditPurchaseSuccessEvent?.message, succeeded ? "Credits added" : nil)
            if succeeded { XCTAssertEqual(store.creditBalance, 525) }
        }
    }

    func testCreditPackPurchaseUsesBillingServiceInBackendMode() async {
        let service = MockBillingService()
        let store = BillingStore(configuration: testConfiguration(mode: .appleBackend), service: service)
        store.apply(overview: testBackendOverview(planCode: "personal_monthly"))

        await store.purchase(BillingProduct(
            id: "credits500",
            displayName: "500 Credits",
            description: "AI credit pack",
            displayPrice: "$4.99",
            periodLabel: "One-time",
            kind: .creditPack,
            creditAmount: 500
        ))

        XCTAssertEqual(store.statusMessage, "Added 500 AI credits.")
        XCTAssertEqual(store.creditBalance, 500)
        XCTAssertNil(store.activationIssue)
        XCTAssertEqual(store.creditPurchaseSuccessEvent?.message, "Credits added")
    }

    func testVisiblePackCanStartOnePurchaseDuringRegionalRecheckAndHonorsDenial() async {
        let service = MockBillingService()
        let denial = AiAvailability(available: false, reason: "ai_region_unverified", policyVersion: "test")
        service.purchaseError = AiRegionUnavailableError(availability: denial)
        let store = BillingStore(configuration: testConfiguration(mode: .appleBackend), service: service)
        store.apply(overview: testBackendOverview(planCode: "personal_monthly"))
        let region = AiRegionalAvailabilityState()
        let product = testCreditProduct()
        let rows = PresentedCreditPacks(accountGeneration: 1, productIDs: [product.id])
        func showsPacks() -> Bool {
            let presentation = AICreditSectionPresentation.resolve(
                access: store.plansDisplayAccess(for: "ai_assistant"), hasProducts: true, region: region.decision
            )
            return rows.shouldShow(for: presentation, previous: rows)
        }

        XCTAssertTrue(showsPacks())
        XCTAssertTrue(store.canStartCreditPackPurchase)
        let balance = store.creditBalance
        service.onFirstCreditPurchase = {
            XCTAssertTrue(showsPacks())
            XCTAssertFalse(store.canStartCreditPackPurchase)
            await store.purchase(product)
        }
        await store.purchase(product, onCreditRegionDenial: region.recordDenial)

        XCTAssertEqual(service.creditPurchaseCallCount, 1)
        XCTAssertEqual(region.decision, denial)
        XCTAssertFalse(showsPacks())
        XCTAssertEqual(store.creditBalance, balance)
        XCTAssertNil(store.creditPurchaseSuccessEvent)
        XCTAssertFalse(store.isPerformingStoreKitOperation)
    }

    func testRegionalPackDenialIsNotAnActivationOrPurchaseFailure() async {
        let service = MockBillingService()
        let denied = AiAvailability(available: false, reason: "ai_region_unsupported", policyVersion: "test")
        service.purchaseError = AiRegionUnavailableError(availability: denied)
        let store = BillingStore(configuration: testConfiguration(mode: .appleBackend), service: service)
        store.apply(overview: testBackendOverview(planCode: "personal_monthly"))

        let region = AiRegionalAvailabilityState()
        await store.purchase(testCreditProduct(), onCreditRegionDenial: region.recordDenial)

        XCTAssertEqual(region.decision, denied)
        XCTAssertNil(store.activationIssue)
        XCTAssertNil(store.creditPurchaseIssue)
        XCTAssertNil(store.creditPurchaseSuccessEvent)
        XCTAssertEqual(store.aiAccess, .allowed)
    }

    func testCreditErrorAndCancellationCannotDismissReviewOrApplyOnAnActivePlan() async {
        let service = MockBillingService()
        let plan = testBackendOverview(planCode: "personal_monthly")
        let store = BillingStore(configuration: testConfiguration(mode: .appleBackend), service: service,
                                 billingOverviewLoader: { _ in plan })
        for missed in [false, true] {
            let offer = AppleRecoveryOffer(id: UUID(), period: .init(account: "A", environment: "sandbox", product: "monthly",
                chain: "C", transaction: "T", start: .distantPast, end: missed ? .distantPast : .distantFuture),
                resume: false, isMissedPurchase: missed)
            service.transactionProcessingResult = .init(lastFailure: .resolution(.offer(offer)))
            _ = await store.recoverSessionTransactions()
            _ = await store.refreshOverview(forceRefresh: true)
            for error in [BillingServiceError.backendVerificationFailed("Not delivered"), .userCancelled] {
                service.purchaseError = error
                await store.purchase(testCreditProduct())
                XCTAssertEqual(store.subscriptionPurchaseNotice?.recoveryOffer, offer)
                XCTAssertEqual(store.creditPurchaseIssue == nil, error == .userCancelled)
            }
            store.resetAccountBillingSnapshot()
        }
    }

    func testLinkCompletionKeepsNewerTicketAndReadsAfterOlderForcedOverview() async throws {
        let service = MockBillingService(), loader = BillingOverviewLoaderHarness(), gate = BillingOperationGate()
        service.confirmGate = gate
        let store = BillingStore(configuration: testConfiguration(mode: .appleBackend), service: service,
                                 billingOverviewLoader: { try await loader.load(forceRefresh: $0) })
        let free = testBackendOverview(planCode: "free")
        store.apply(overview: free)
        func offer(_ index: Int) -> AppleRecoveryOffer {
            .init(id: UUID(), period: .init(account: "A", environment: "sandbox", product: "monthly", chain: "C",
                  transaction: String(index), start: Date().addingTimeInterval(Double(index) * 300 - 60),
                  end: Date().addingTimeInterval(Double(index + 1) * 300 - 60)), resume: false)
        }
        let first = offer(0), next = offer(1)
        service.transactionProcessingResult = .init(lastFailure: .resolution(.offer(first)))
        _ = await store.recoverSessionTransactions()
        let oldRead = Task { await store.refreshOverview(forceRefresh: true) }
        await loader.waitForCallCount(1)
        let link = Task { await store.confirmSubscriptionRecovery(first) }
        await gate.waitForCallCount(1)
        XCTAssertTrue(store.isLinkingSubscription)
        await store.confirmSubscriptionRecovery(first)
        service.transactionProcessingResult = .init(lastFailure: .resolution(.offer(next)))
        _ = await store.recoverSessionTransactions()
        await gate.releaseAll()
        await Task.yield()
        await loader.succeed(call: 1, with: free)
        _ = await oldRead.value
        await loader.waitForCallCount(2)
        XCTAssertTrue(store.isLinkingSubscription, "Keep progress visible until the post-link plan read completes.")
        await loader.succeed(call: 2, with: testBackendOverview(planCode: "personal_monthly"))
        await link.value
        XCTAssertFalse(store.isLinkingSubscription)
        XCTAssertEqual(store.planResolution, .personal)
        XCTAssertEqual(store.subscriptionPurchaseNotice?.recoveryOffer, next)
        XCTAssertEqual(service.confirmCalls, 1)
    }

    func testCreditPackPurchaseFailureDoesNotEmitSuccessEvent() async {
        let service = MockBillingService()
        service.purchaseError = BillingServiceError.backendVerificationFailed("Credit verification failed.")
        let store = BillingStore(configuration: testConfiguration(mode: .appleBackend), service: service)
        store.apply(overview: testBackendOverview(planCode: "personal_monthly"))

        await store.purchase(BillingProduct(
            id: "credits500",
            displayName: "500 Credits",
            description: "AI credit pack",
            displayPrice: "$4.99",
            periodLabel: "One-time",
            kind: .creditPack,
            creditAmount: 500
        ))

        XCTAssertNil(store.creditPurchaseSuccessEvent)
        XCTAssertNotNil(store.errorMessage)
        XCTAssertEqual(
            store.creditPurchaseIssue,
            BillingActivationIssue(
                message: "Credit verification failed.",
                traceId: nil,
                rawDetail: "Credit verification failed."
            )
        )
    }

    func testDirectEarlierPeriodExplainsNextStepsAndPreservesActionableRecovery() async {
        let offer = AppleRecoveryOffer(id: UUID(), period: .init(account: "A", environment: "sandbox", product: "monthly",
            chain: "chain", transaction: "period", start: .distantPast, end: Date()), resume: false, isMissedPurchase: true)
        let message = "The App Store returned an earlier subscription period. We couldn’t confirm a new purchase. Check your Apple subscriptions or contact support before trying again."
        for prior in [nil, BillingActivationIssue(message: "Review your account", needsOwnershipRecovery: true,
                                                 requiresOwnershipGuidance: true),
                      BillingActivationIssue(message: "Apply an earlier purchase", needsOwnershipRecovery: true,
                                             recoveryOffer: offer)] {
            let service = MockBillingService()
            service.purchaseError = BillingServiceError.resolution(.earlier)
            let free = testBackendOverview(planCode: "free")
            let store = BillingStore(configuration: testConfiguration(mode: .appleBackend), service: service,
                                     billingOverviewLoader: { _ in free })
            store.apply(overview: free)
            store.activationIssue = prior
            await store.purchase(BillingProduct(id: "monthly", displayName: "Personal", description: "",
                                                 displayPrice: "$5.99", periodLabel: "Every month"))
            XCTAssertFalse(store.hasPersonalAccess)
            XCTAssertTrue(store.canRestoreAppStorePurchases)
            XCTAssertEqual(store.errorMessage, message)
            XCTAssertEqual(store.showsEarlierPurchaseGuidance, prior == nil)
            if let prior {
                XCTAssertEqual(store.subscriptionPurchaseNotice, prior)
                XCTAssertEqual(store.statusMessage, message)
            } else {
                XCTAssertEqual(store.subscriptionPurchaseNotice?.message, message)
                XCTAssertTrue(store.subscriptionPurchaseNotice?.isDeliveryNotice == true)
            }
        }
    }

    func testDirectEarlierPeriodRefreshesCurrentPlanWithoutSettlingTheOldPeriod() async {
        let service = MockBillingService()
        service.purchaseError = BillingServiceError.resolution(.earlier)
        let personal = testBackendOverview(planCode: "personal_monthly")
        let store = BillingStore(configuration: testConfiguration(mode: .appleBackend), service: service,
                                 billingOverviewLoader: { force in XCTAssertTrue(force); return personal })
        store.apply(overview: testBackendOverview(planCode: "free"))
        let product = BillingProduct(id: "monthly", displayName: "Personal", description: "",
                                     displayPrice: "$5.99", periodLabel: "Every month")
        await store.purchase(product)
        XCTAssertEqual(store.planResolution, .personal)
        XCTAssertTrue(store.isCurrentSubscriptionProduct(product))
        XCTAssertEqual(store.subscriptionPurchaseNotice?.message, AppleResolutionIssue.earlier.localizedDescription)
        XCTAssertFalse(store.showsEarlierPurchaseGuidance)
        XCTAssertEqual(service.purchaseCallCount, 1)
        XCTAssertEqual(service.retryActivationCallCount, 0)
        XCTAssertEqual(service.restoreCallCount, 0)
        XCTAssertEqual(service.confirmCalls, 0)
        XCTAssertEqual(service.sessionRecoveryCalls, 0)
    }

    func testDirectEarlierPeriodOutranksDuplicateDeliveryUpdatesButNotRecovery() async throws {
        let period = AppleSubscriptionPeriod(account: "A", environment: "sandbox", product: "monthly",
            chain: "chain", transaction: "old", start: .distantPast, end: Date())
        let delivery = AppleResolutionIssue.endedPeriod(period, .unconfirmedDelivery)
        let service = MockBillingService()
        service.purchaseError = BillingServiceError.resolution(.earlier)
        let free = testBackendOverview(planCode: "free")
        let store = BillingStore(configuration: testConfiguration(mode: .appleBackend), service: service,
                                 billingOverviewLoader: { _ in free })
        store.apply(overview: free)
        store.start()
        service.unconfirmedSubscriptionDelivery = true
        service.sendTransactionUpdate(.subscriptionDeliveryChanged)
        service.sendTransactionUpdate(.processingFailed(.resolution(delivery)))
        try await waitUntil { store.activationIssue?.message == delivery.localizedDescription }
        XCTAssertFalse(store.showsEarlierPurchaseGuidance)
        XCTAssertTrue(store.hasUnconfirmedSubscriptionDelivery)
        await store.purchase(BillingProduct(id: "monthly", displayName: "Personal", description: "",
                                             displayPrice: "$5.99", periodLabel: "Every month"))
        let result = try XCTUnwrap(store.subscriptionPurchaseNotice)
        XCTAssertTrue(result.isEarlierPurchaseResult)
        for late in [delivery, .pending] {
            service.transactionProcessingResult = .init(lastFailure: .resolution(late))
            _ = await store.recoverSessionTransactions()
            XCTAssertEqual(store.subscriptionPurchaseNotice, result)
        }
        XCTAssertTrue(store.showsEarlierPurchaseGuidance)
        var support = testBackendOverview(planCode: "personal_monthly")
        support.status?.accessSource = "complimentary"
        support.status?.accessGrantType = "support"
        support.status?.managementMode = "complimentary"
        support.status?.provider = nil
        store.apply(overview: support)
        XCTAssertNotNil(store.supportGrantAccount)
        XCTAssertFalse(store.showsEarlierPurchaseGuidance)
        XCTAssertEqual(store.subscriptionPurchaseNotice, result)
        let offer = AppleRecoveryOffer(id: UUID(), period: period, resume: false, isMissedPurchase: true)
        service.sendTransactionUpdate(.processingFailed(.resolution(.offer(offer))))
        try await waitUntil { store.subscriptionPurchaseNotice?.recoveryOffer == offer }
        service.sendTransactionUpdate(.processingFailed(.resolution(.review)))
        try await waitUntil { store.subscriptionPurchaseNotice?.requiresOwnershipGuidance == true }
        store.resetAccountBillingSnapshot()
        XCTAssertNil(store.subscriptionPurchaseNotice)
    }

    func testOnlyClearedDeliveryRemovesEarlierResultDuringOrAfterOverviewRead() async throws {
        for clearsDuringRead in [false, true] {
            let service = MockBillingService()
            service.purchaseError = BillingServiceError.resolution(.earlier)
            let loader = BillingOverviewLoaderHarness()
            let store = BillingStore(configuration: testConfiguration(mode: .appleBackend), service: service,
                                     billingOverviewLoader: { try await loader.load(forceRefresh: $0) })
            store.apply(overview: testBackendOverview(planCode: "free"))
            store.start()
            service.unconfirmedSubscriptionDelivery = true
            service.sendTransactionUpdate(.subscriptionDeliveryChanged)
            try await waitUntil { store.hasUnconfirmedSubscriptionDelivery }
            let purchase = Task { await store.purchase(BillingProduct(id: "monthly", displayName: "Personal",
                description: "", displayPrice: "$5.99", periodLabel: "Every month")) }
            await loader.waitForCallCount(1)
            let personal = testBackendOverview(planCode: "personal_monthly")
            if !clearsDuringRead {
                await loader.succeed(call: 1, with: personal)
                await purchase.value
                XCTAssertEqual(store.planResolution, .personal)
                XCTAssertTrue(store.subscriptionPurchaseNotice?.isEarlierPurchaseResult == true)
            }
            service.unconfirmedSubscriptionDelivery = false
            service.sendTransactionUpdate(.subscriptionDeliveryChanged)
            try await waitUntil { !store.hasUnconfirmedSubscriptionDelivery }
            if clearsDuringRead {
                await loader.succeed(call: 1, with: personal)
                await purchase.value
            }
            XCTAssertEqual(store.planResolution, .personal)
            XCTAssertNil(store.subscriptionPurchaseNotice)
            XCTAssertNil(store.errorMessage)
            XCTAssertNil(store.statusMessage)
        }
    }

    func testDirectEarlierPeriodWaitsForAnOlderReadBeforeForcingCurrentPlan() async {
        let service = MockBillingService()
        let gate = BillingOperationGate()
        service.purchaseGate = gate
        service.purchaseError = BillingServiceError.resolution(.earlier)
        let loader = BillingOverviewLoaderHarness()
        let store = BillingStore(configuration: testConfiguration(mode: .appleBackend), service: service,
                                 billingOverviewLoader: { try await loader.load(forceRefresh: $0) })
        let free = testBackendOverview(planCode: "free")
        store.apply(overview: free)
        let purchase = Task { await store.purchase(BillingProduct(id: "monthly", displayName: "Personal",
            description: "", displayPrice: "$5.99", periodLabel: "Every month")) }
        await gate.waitForCallCount(1)
        let older = Task { await store.refreshOverview(forceRefresh: true) }
        await loader.waitForCallCount(1)
        await gate.releaseAll()
        await loader.succeed(call: 1, with: free)
        _ = await older.value
        await loader.waitForCallCount(2)
        await loader.succeed(call: 2, with: testBackendOverview(planCode: "personal_monthly"))
        await purchase.value
        let requests = await loader.forceRefreshRequests
        XCTAssertEqual(requests, [true, true])
        XCTAssertEqual(store.planResolution, .personal)
        XCTAssertEqual(store.subscriptionPurchaseNotice?.message, AppleResolutionIssue.earlier.localizedDescription)
        XCTAssertEqual(service.purchaseCallCount, 1)
    }

    func testEarlierPurchaseKeepsMissedOfferThroughJoinedOutageAndFreshFreeRead() async throws {
        let service = MockBillingService()
        let gate = BillingOperationGate()
        service.purchaseGate = gate
        service.purchaseError = BillingServiceError.resolution(.earlier)
        let loader = BillingOverviewLoaderHarness()
        let store = BillingStore(configuration: testConfiguration(mode: .appleBackend), service: service,
                                 billingOverviewLoader: { try await loader.load(forceRefresh: $0) })
        let free = testBackendOverview(planCode: "free")
        store.apply(overview: free)
        let offer = AppleRecoveryOffer(id: UUID(), period: .init(account: "A", environment: "sandbox",
            product: "monthly", chain: "chain", transaction: "period", start: .distantPast, end: Date()),
            resume: false, isMissedPurchase: true)
        store.activationIssue = BillingActivationIssue(message: "Apply a missed purchase", needsOwnershipRecovery: true,
                                                       recoveryOffer: offer)
        let purchase = Task { await store.purchase(BillingProduct(id: "monthly", displayName: "Personal",
            description: "", displayPrice: "$5.99", periodLabel: "Every month")) }
        await gate.waitForCallCount(1)
        let older = Task { await store.refreshOverview(forceRefresh: true) }
        await loader.waitForCallCount(1)
        await gate.releaseAll()
        try await waitUntil { store.lastDiagnosticEvent == "Refreshing Billing for an earlier subscription period." }
        await loader.fail(call: 1, with: BillingOverviewTestError.unavailable)
        _ = await older.value
        await loader.waitForCallCount(2)
        await loader.succeed(call: 2, with: free)
        await purchase.value
        XCTAssertEqual(store.planResolution, .freeCloud)
        XCTAssertEqual(store.subscriptionPurchaseNotice?.recoveryOffer, offer)
        XCTAssertEqual(store.statusMessage, AppleResolutionIssue.earlier.localizedDescription)
        XCTAssertFalse(store.showsEarlierPurchaseGuidance)
        XCTAssertEqual(service.purchaseCallCount, 1)
        XCTAssertEqual(service.confirmCalls, 0)
    }

    func testEarlierPurchaseReadOutageNeverReinstatesSupersededRecovery() async throws {
        let service = MockBillingService()
        service.purchaseError = BillingServiceError.resolution(.earlier)
        let loader = BillingOverviewLoaderHarness()
        let store = BillingStore(configuration: testConfiguration(mode: .appleBackend), service: service,
                                 billingOverviewLoader: { try await loader.load(forceRefresh: $0) })
        store.apply(overview: testBackendOverview(planCode: "free"))
        store.activationIssue = BillingActivationIssue(message: "Old", needsOwnershipRecovery: true,
                                                       requiresOwnershipGuidance: true)
        let purchase = Task { await store.purchase(BillingProduct(id: "monthly", displayName: "Personal",
            description: "", displayPrice: "$5.99", periodLabel: "Every month")) }
        await loader.waitForCallCount(1)
        service.transactionProcessingResult = .init(lastFailure: .resolution(.review))
        _ = await store.recoverSessionTransactions()
        let latest = try XCTUnwrap(store.subscriptionPurchaseNotice)
        XCTAssertEqual(latest.message, AppleResolutionIssue.review.localizedDescription)
        await loader.fail(call: 1, with: BillingOverviewTestError.unavailable)
        await purchase.value
        XCTAssertEqual(store.subscriptionPurchaseNotice, latest)
        XCTAssertEqual(store.statusMessage, AppleResolutionIssue.earlier.localizedDescription)
        XCTAssertEqual(store.errorMessage, store.billingAvailabilityIssue?.message)
        XCTAssertFalse(store.canStartSubscriptionPurchase)
    }

    func testEarlierReadDoesNotReviveRecoveryAfterDeliveryClearanceDeletionOrLostAuthentication() async throws {
        enum Interruption: CaseIterable { case deliveryCleared, deletion, authentication }
        for interruption in Interruption.allCases {
            let service = MockBillingService()
            service.purchaseError = BillingServiceError.resolution(.earlier)
            let loader = BillingOverviewLoaderHarness()
            let store = BillingStore(configuration: testConfiguration(mode: .appleBackend), service: service,
                                     billingOverviewLoader: { try await loader.load(forceRefresh: $0) })
            store.apply(overview: testBackendOverview(planCode: "free"))
            if interruption == .deliveryCleared {
                store.start()
                service.unconfirmedSubscriptionDelivery = true
                service.sendTransactionUpdate(.subscriptionDeliveryChanged)
                try await waitUntil { store.hasUnconfirmedSubscriptionDelivery }
            }
            store.activationIssue = BillingActivationIssue(message: "Old account", needsOwnershipRecovery: true,
                                                           requiresOwnershipGuidance: true)
            let purchase = Task { await store.purchase(BillingProduct(id: "monthly", displayName: "Personal",
                description: "", displayPrice: "$5.99", periodLabel: "Every month")) }
            await loader.waitForCallCount(1)
            switch interruption {
            case .deliveryCleared:
                service.unconfirmedSubscriptionDelivery = false
                service.sendTransactionUpdate(.subscriptionDeliveryChanged)
                try await waitUntil { !store.hasUnconfirmedSubscriptionDelivery }
                await loader.fail(call: 1, with: BillingOverviewTestError.unavailable)
            case .deletion:
                await loader.fail(call: 1, with: APIError.requestFailed(409, "Deletion pending",
                    rawBody: #"{"code":"account_deletion_in_progress"}"#))
            case .authentication:
                await loader.fail(call: 1, with: AuthError.authenticatedRequestUnavailable)
            }
            await purchase.value
            XCTAssertEqual(store.hasPendingAccountDeletion, interruption == .deletion)
            XCTAssertNil(store.subscriptionPurchaseNotice)
            XCTAssertNil(store.statusMessage)
            XCTAssertFalse(store.canStartSubscriptionPurchase)
            XCTAssertEqual(service.confirmCalls, 0)
        }
    }

    func testDirectEarlierPeriodRefreshFailureIsNotAuthorityAndPreservesRecovery() async {
        for authFailure in [false, true] {
            let service = MockBillingService()
            service.purchaseError = BillingServiceError.resolution(.earlier)
            let store = BillingStore(configuration: testConfiguration(mode: .appleBackend), service: service,
                                     billingOverviewLoader: { _ in
                if authFailure { throw AuthError.sessionUnavailable }
                throw BillingOverviewTestError.unavailable
            })
            store.apply(overview: testBackendOverview(planCode: "free"))
            let prior = BillingActivationIssue(message: "Review", needsOwnershipRecovery: true, requiresOwnershipGuidance: true)
            store.activationIssue = prior
            await store.purchase(BillingProduct(id: "monthly", displayName: "Personal", description: "",
                                                 displayPrice: "$5.99", periodLabel: "Every month"))
            XCTAssertEqual(store.planResolution, .unknown)
            XCTAssertFalse(store.canStartSubscriptionPurchase)
            XCTAssertEqual(service.purchaseCallCount, 1)
            XCTAssertEqual(store.requiresSignIn, authFailure)
            XCTAssertFalse(store.showsEarlierPurchaseGuidance)
            if authFailure {
                XCTAssertNil(store.errorMessage)
                XCTAssertNil(store.activationIssue)
                XCTAssertNil(store.statusMessage)
            } else {
                XCTAssertNotNil(store.billingAvailabilityIssue)
                XCTAssertEqual(store.errorMessage, store.billingAvailabilityIssue?.message)
                XCTAssertEqual(store.subscriptionPurchaseNotice, prior)
                XCTAssertEqual(store.statusMessage, AppleResolutionIssue.earlier.localizedDescription)
            }
        }
    }

    func testDirectEarlierPeriodRefreshCannotPublishToAnotherSession() async {
        let service = MockBillingService()
        service.purchaseError = BillingServiceError.resolution(.earlier)
        let loader = BillingOverviewLoaderHarness()
        let store = BillingStore(configuration: testConfiguration(mode: .appleBackend), service: service,
                                 billingOverviewLoader: { try await loader.load(forceRefresh: $0) })
        let free = testBackendOverview(planCode: "free")
        store.apply(overview: free)
        store.activationIssue = BillingActivationIssue(message: "Previous account", needsOwnershipRecovery: true,
                                                       requiresOwnershipGuidance: true)
        let purchase = Task { await store.purchase(BillingProduct(id: "monthly", displayName: "Personal",
            description: "", displayPrice: "$5.99", periodLabel: "Every month")) }
        await loader.waitForCallCount(1)
        store.resetAccountBillingSnapshot()
        store.apply(overview: free)
        store.statusMessage = "New session"
        await loader.succeed(call: 1, with: testBackendOverview(planCode: "personal_monthly"))
        await purchase.value
        XCTAssertEqual(store.planResolution, .freeCloud)
        XCTAssertNil(store.subscriptionPurchaseNotice)
        XCTAssertNil(store.errorMessage)
        XCTAssertEqual(store.statusMessage, "New session")
        XCTAssertEqual(service.purchaseCallCount, 1)
    }

    func testSubscriptionPurchaseFailureDoesNotCreateCreditPurchaseIssue() async {
        let service = MockBillingService()
        service.purchaseError = BillingServiceError.backendVerificationFailed("Subscription verification failed.")
        let store = BillingStore(configuration: testConfiguration(mode: .appleBackend), service: service)
        store.apply(overview: testBackendOverview(planCode: "free"))

        await store.purchase(BillingProduct(
            id: "monthly",
            displayName: "Personal",
            description: "",
            displayPrice: "$7.99",
            periodLabel: "Every month"
        ))

        XCTAssertNotNil(store.activationIssue)
        XCTAssertNil(store.creditPurchaseIssue)
    }

    func testOwnershipMismatchExplainsRecoveryWithoutGrantingPersonalOrInvalidatingFreeAccess() async {
        let service = MockBillingService()
        service.purchaseError = BillingServiceError.purchaseAccountMismatch
        let store = BillingStore(configuration: testConfiguration(mode: .appleBackend), service: service)
        store.apply(overview: testBackendOverview(planCode: "free"))
        await store.purchase(BillingProduct(id: "monthly", displayName: "Personal", description: "", displayPrice: "$7.99", periodLabel: "Every month"))
        XCTAssertEqual(store.activationIssue?.needsOwnershipRecovery, true)
        XCTAssertEqual(store.activationIssue?.message, BillingServiceError.purchaseAccountMismatch.localizedDescription)
        XCTAssertNil(store.activationIssue?.rawDetail)
        XCTAssertFalse(store.subscriptionState.isActive)
        XCTAssertFalse(store.requiresSignIn)
        XCTAssertEqual(store.overviewState, .current)
        XCTAssertNil(store.billingAvailabilityIssue)
    }

    func testLiveOwnershipMismatchPreservesTypedRecoveryGuidance() async throws {
        let service = MockBillingService()
        let store = BillingStore(configuration: testConfiguration(mode: .appleBackend), service: service)
        store.apply(overview: testBackendOverview(planCode: "free"))
        store.start()
        service.sendTransactionUpdate(.processingFailed(.purchaseAccountMismatch))
        try await waitUntil { store.activationIssue?.needsOwnershipRecovery == true }
        XCTAssertFalse(store.subscriptionState.isActive)
        XCTAssertEqual(store.overviewState, .current)
        XCTAssertNil(store.billingAvailabilityIssue)
    }

    func testUnrelatedPersonalOverviewPreservesBothOwnershipMismatchNotices() async {
        for failure: BillingTransactionReconciliationFailure in [.purchaseAccountMismatch, .resolution(.differentOwner)] {
            let service = MockBillingService()
            let personal = testBackendOverview(planCode: "personal_monthly")
            let store = BillingStore(configuration: testConfiguration(mode: .appleBackend), service: service,
                                     billingOverviewLoader: { _ in personal })
            store.apply(overview: testBackendOverview(planCode: "free"))
            service.transactionProcessingResult = .init(lastFailure: failure)
            _ = await store.recoverSessionTransactions()
            _ = await store.refreshOverview(forceRefresh: true)
            XCTAssertEqual(store.planResolution, .personal)
            XCTAssertEqual(store.subscriptionPurchaseNotice?.message, failure.billingServiceError.localizedDescription)
            XCTAssertNil(store.subscriptionPurchaseNotice?.recoveryOffer)
        }
    }

    func testCancelledCreditPackRetryClearsPreviousCreditPurchaseIssue() async {
        let service = MockBillingService()
        service.purchaseError = BillingServiceError.backendVerificationFailed("Credit verification failed.")
        let store = BillingStore(configuration: testConfiguration(mode: .appleBackend), service: service)
        store.apply(overview: testBackendOverview(planCode: "personal_monthly"))
        let product = BillingProduct(
            id: "credits500",
            displayName: "500 Credits",
            description: "AI credit pack",
            displayPrice: "$4.99",
            periodLabel: "One-time",
            kind: .creditPack,
            creditAmount: 500
        )

        await store.purchase(product)
        XCTAssertNotNil(store.creditPurchaseIssue)

        service.purchaseError = BillingServiceError.userCancelled
        await store.purchase(product)

        XCTAssertEqual(store.statusMessage, "Purchase cancelled.")
        XCTAssertNil(store.creditPurchaseIssue)
    }

    func testCreditPackPurchasePreservesNormalizedAuthenticatedRequestFailure() async {
        let service = MockBillingService()
        service.purchaseError = BillingServiceError.authenticatedRequestUnavailable
        let store = BillingStore(
            configuration: testConfiguration(mode: .appleBackend),
            service: service
        )
        store.apply(overview: testBackendOverview(planCode: "personal_monthly"))

        await store.purchase(BillingProduct(
            id: "credits500",
            displayName: "500 Credits",
            description: "AI credit pack",
            displayPrice: "$4.99",
            periodLabel: "One-time",
            kind: .creditPack,
            creditAmount: 500
        ))

        XCTAssertEqual(store.overviewState, .unresolved)
        XCTAssertFalse(store.requiresSignIn)
        XCTAssertEqual(
            store.accountVerificationErrorMessage,
            AuthError.authenticatedRequestUnavailable.localizedDescription
        )
        XCTAssertNil(store.creditPurchaseSuccessEvent)
        XCTAssertNil(store.activationIssue)
    }

    func testBackendCreditPurchaseRequiresCurrentOverviewAndAIAccess() async {
        let service = MockBillingService()
        let store = BillingStore(
            configuration: testConfiguration(mode: .appleBackend),
            service: service
        )
        let product = BillingProduct(
            id: "credits500",
            displayName: "500 Credits",
            description: "AI credit pack",
            displayPrice: "$4.99",
            periodLabel: "One-time",
            kind: .creditPack,
            creditAmount: 500
        )

        await store.purchase(product)
        XCTAssertEqual(service.creditPurchaseCallCount, 0)

        store.apply(overview: testBackendOverview(planCode: "free"))
        await store.purchase(product)
        XCTAssertEqual(service.creditPurchaseCallCount, 0)

        store.apply(overview: testBackendOverview(planCode: "personal_monthly"))
        await store.purchase(product)
        XCTAssertEqual(service.creditPurchaseCallCount, 1)
    }

    func testStructuredPurchaseBillingOutageInvalidatesCurrentOverview() async {
        let service = MockBillingService()
        service.purchaseError = APIError.requestFailed(
            503,
            "Billing upstream failed.",
            traceId: "trace-purchase",
            rawBody: """
            {
              "code": "billing_service_unavailable",
              "billingState": "unavailable"
            }
            """
        )
        let store = BillingStore(
            configuration: testConfiguration(mode: .appleBackend),
            service: service
        )
        store.apply(overview: testBackendOverview(planCode: "personal_monthly"))

        await store.purchase(
            BillingProduct(
                id: "monthly",
                displayName: "Personal",
                description: "",
                displayPrice: "$4.99",
                periodLabel: "Every month"
            )
        )

        XCTAssertEqual(store.overviewState, .unavailable(BillingAvailabilityIssue(
            message: "Billing status is temporarily unavailable. Try again shortly.",
            statusCode: 503,
            code: "billing_service_unavailable",
            traceId: "trace-purchase"
        )))
        XCTAssertNil(store.activationIssue)
        XCTAssertNil(store.statusMessage)
        XCTAssertEqual(
            store.errorMessage,
            "Billing status is temporarily unavailable. Try again shortly."
        )
        XCTAssertEqual(store.planResolution, .unknown)
        XCTAssertEqual(store.workspaceAccess, .unavailable)
    }

    func testSubscriptionPurchasePreservesNormalizedSessionFailure() async {
        let service = MockBillingService()
        service.purchaseError = BillingServiceError.sessionUnavailable
        let store = BillingStore(
            configuration: testConfiguration(mode: .appleBackend),
            service: service
        )
        store.apply(overview: testBackendOverview(planCode: "free"))

        await store.purchase(
            BillingProduct(
                id: "monthly",
                displayName: "Personal",
                description: "",
                displayPrice: "$4.99",
                periodLabel: "Every month"
            )
        )

        XCTAssertEqual(store.overviewState, .unresolved)
        XCTAssertTrue(store.requiresSignIn)
        XCTAssertNil(store.errorMessage)
        XCTAssertNil(store.activationIssue)
    }

    func testStructuredBackendVerificationOutageIsNotShownAsActivationFailure() async {
        let service = MockBillingService()
        service.restoreError = BillingServiceError.backendVerificationFailed(
            """
            {
              "status": 503,
              "code": "billing_request_timeout",
              "billingState": "unavailable",
              "traceId": "trace-activation"
            }
            """
        )
        let store = BillingStore(
            configuration: testConfiguration(mode: .appleBackend),
            service: service
        )
        store.apply(overview: testBackendOverview(planCode: "personal_monthly"))

        await store.retryActivation()

        XCTAssertEqual(store.billingAvailabilityIssue?.code, "billing_request_timeout")
        XCTAssertEqual(store.billingAvailabilityIssue?.traceId, "trace-activation")
        XCTAssertEqual(store.overviewState, .unavailable(store.billingAvailabilityIssue!))
        XCTAssertNil(store.activationIssue)
        XCTAssertNil(store.statusMessage)
    }

    func testTypedBackendVerificationOutageIsNotShownAsActivationFailure() async {
        let expectedIssue = BillingAvailabilityIssue(
            message: "Billing status is temporarily unavailable. Try again shortly.",
            statusCode: 503,
            code: "billing_service_unavailable",
            traceId: "trace-typed-activation"
        )
        let service = MockBillingService()
        service.restoreError = BillingServiceError.billingUnavailable(expectedIssue)
        let store = BillingStore(
            configuration: testConfiguration(mode: .appleBackend),
            service: service
        )
        store.apply(overview: testBackendOverview(planCode: "personal_monthly"))

        await store.retryActivation()

        XCTAssertEqual(store.billingAvailabilityIssue, expectedIssue)
        XCTAssertEqual(store.overviewState, .unavailable(expectedIssue))
        XCTAssertEqual(
            BillingServiceError.billingUnavailable(expectedIssue).localizedDescription,
            expectedIssue.message
        )
        XCTAssertNil(store.activationIssue)
        XCTAssertNil(store.statusMessage)
    }

    func testRetryActivationPreservesNormalizedSessionFailure() async {
        let service = MockBillingService()
        service.restoreError = BillingServiceError.sessionUnavailable
        let store = BillingStore(
            configuration: testConfiguration(mode: .appleBackend),
            service: service
        )
        store.apply(overview: testBackendOverview(planCode: "personal_monthly"))

        await store.retryActivation()

        XCTAssertEqual(store.overviewState, .unresolved)
        XCTAssertTrue(store.requiresSignIn)
        XCTAssertNil(store.errorMessage)
        XCTAssertNil(store.activationIssue)
    }

    func testRetryActivationPreservesNormalizedAuthenticatedRequestFailure() async {
        let service = MockBillingService()
        service.restoreError = BillingServiceError.authenticatedRequestUnavailable
        let store = BillingStore(
            configuration: testConfiguration(mode: .appleBackend),
            service: service
        )
        store.apply(overview: testBackendOverview(planCode: "personal_monthly"))

        await store.retryActivation()

        XCTAssertEqual(store.overviewState, .unresolved)
        XCTAssertFalse(store.requiresSignIn)
        XCTAssertEqual(
            store.accountVerificationErrorMessage,
            AuthError.authenticatedRequestUnavailable.localizedDescription
        )
        XCTAssertNil(store.activationIssue)
    }

    func testBackendCreditsRemainUnavailableWithoutUsageSummary() async {
        let service = MockBillingService()
        let store = BillingStore(configuration: testConfiguration(mode: .appleBackend), service: service)

        XCTAssertNil(store.creditBalance)
        XCTAssertNil(store.usageSummary)
    }

    func testDelayedHistoryPreservesRecoveryOffersAndOwnershipGuidance() async {
        let offer = AppleRecoveryOffer(id: UUID(), period: .init(account: "A", environment: "sandbox", product: "monthly",
            chain: "C", transaction: "T", start: .distantPast, end: .distantFuture), resume: false, isMissedPurchase: false)
        for failure: BillingTransactionReconciliationFailure in [
            .resolution(.offer(offer)), .resolution(.differentOwner), .purchaseAccountMismatch
        ] {
            let service = MockBillingService()
            let store = BillingStore(configuration: testConfiguration(mode: .appleBackend), service: service)
            store.apply(overview: testBackendOverview(planCode: "free"))
            service.transactionProcessingResult = .init(lastFailure: failure)
            _ = await store.recoverSessionTransactions()
            let original = store.activationIssue
            XCTAssertNotNil(original)
            for late: BillingTransactionReconciliationFailure in [.resolution(.pending), .resolution(.retryLater)] {
                service.transactionProcessingResult = .init(lastFailure: late)
                _ = await store.recoverSessionTransactions()
                XCTAssertEqual(store.activationIssue, original)
                XCTAssertFalse(store.subscriptionState.isActive)
            }
        }
    }

    func testDeferredHistoryPreservesTheCurrentPlanWithoutClaimingAllPurchasesRestored() async {
        for active in [true, false] {
            let service = MockBillingService()
            service.hasDeferredHistory = true
            if active { service.entitlement = testEntitlement(productId: "monthly") }
            let store = BillingStore(configuration: testConfiguration(), service: service)
            await store.restorePurchases()
            XCTAssertEqual(service.restoreCallCount, 1)
            XCTAssertEqual(store.subscriptionState.isActive, active)
            XCTAssertEqual(store.statusMessage, "An earlier purchase needed more time to verify.")
        }
    }

    func testRestoreWithoutPurchasesShowsNoPurchaseMessage() async {
        let service = MockBillingService()
        let store = BillingStore(configuration: testConfiguration(), service: service)

        await store.restorePurchases()

        XCTAssertEqual(store.subscriptionState, .notSubscribed)
        XCTAssertEqual(store.statusMessage, "No active Personal purchase was found.")
    }

    func testRestoreKeepsUnrelatedPersonalAccessAndReadsCreditsAfterReconciliation() async throws {
        for mismatch in [false, true] {
            let service = MockBillingService(), loader = BillingOverviewLoaderHarness()
            service.entitlement = testEntitlement(productId: "monthly")
            service.reconciliationError = mismatch ? BillingServiceError.purchaseAccountMismatch : nil
            let stale = testCreditOverview(purchasedRemaining: 0, totalRemaining: 200)
            let fresh = testCreditOverview(purchasedRemaining: 500, totalRemaining: 700)
            let store = BillingStore(configuration: testConfiguration(mode: .appleBackend), service: service,
                                     billingOverviewLoader: { try await loader.load(forceRefresh: $0) })
            store.apply(overview: stale)
            let olderRead = Task { await store.refreshOverview(forceRefresh: true) }
            await loader.waitForCallCount(1)
            let restore = Task { await store.restorePurchases() }
            try await waitUntil { service.retryActivationCallCount == 1 }
            await loader.succeed(call: 1, with: stale)
            _ = await olderRead.value
            await loader.waitForCallCount(2)
            await loader.succeed(call: 2, with: fresh)
            await restore.value
            XCTAssertEqual(store.planResolution, .personal)
            XCTAssertEqual(store.aiCredits?.totalRemaining, 700)
            if mismatch {
                XCTAssertEqual(store.subscriptionPurchaseNotice?.message, BillingServiceError.purchaseAccountMismatch.localizedDescription)
                XCTAssertNil(store.statusMessage)
            } else {
                XCTAssertNil(store.subscriptionPurchaseNotice)
                XCTAssertEqual(store.statusMessage, "Purchases restored.")
            }
        }
    }

    func testRestorePreservesNormalizedSessionFailure() async {
        let service = MockBillingService()
        service.restoreError = BillingServiceError.sessionUnavailable
        let store = BillingStore(
            configuration: testConfiguration(mode: .appleBackend),
            service: service
        )
        store.apply(overview: testBackendOverview(planCode: "personal_monthly"))

        await store.restorePurchases()

        XCTAssertEqual(store.overviewState, .unresolved)
        XCTAssertTrue(store.requiresSignIn)
        XCTAssertNil(store.errorMessage)
        XCTAssertNil(store.activationIssue)
    }

    func testRestoreErrorStoresError() async {
        let service = MockBillingService()
        service.restoreError = BillingServiceError.disabled
        let store = BillingStore(configuration: testConfiguration(), service: service)

        await store.restorePurchases()

        XCTAssertEqual(store.errorMessage, BillingServiceError.disabled.localizedDescription)
    }

    func testRestoreCancellationDoesNotCreateActivationIssue() async {
        let active = testEntitlement(productId: "monthly")
        let service = MockBillingService()
        service.restoreError = BillingServiceError.userCancelled
        service.entitlement = active
        let store = BillingStore(configuration: testConfiguration(), service: service)

        await store.refreshEntitlement()
        await store.restorePurchases()

        XCTAssertEqual(store.subscriptionState, .active(active))
        XCTAssertEqual(store.statusMessage, "Personal is active.")
        XCTAssertNil(store.activationIssue)
        XCTAssertNil(store.errorMessage)
    }

    func testActiveBackendStatusSuppressesRestoreActivationIssue() async {
        let active = testEntitlement(productId: "monthly")
        let service = MockBillingService()
        service.restoreError = BillingServiceError.backendVerificationFailed("Request cancelled.")
        service.entitlement = active
        let store = BillingStore(configuration: testConfiguration(), service: service)

        await store.restorePurchases()

        XCTAssertEqual(store.subscriptionState, .active(active))
        XCTAssertEqual(store.statusMessage, "Personal is active.")
        XCTAssertNil(store.activationIssue)
        XCTAssertNil(store.errorMessage)
    }

    func testExplicitRestoreSyncsStoreKitEvenWhenAlreadyActive() async {
        let active = testEntitlement(productId: "monthly")
        let service = MockBillingService()
        service.entitlement = active
        let store = BillingStore(configuration: testConfiguration(), service: service)
        let revision = store.workspaceAccessRefreshRevision

        await store.restorePurchases()

        XCTAssertEqual(store.subscriptionState, .active(active))
        XCTAssertEqual(service.restoreCallCount, 1)
        XCTAssertEqual(store.statusMessage, "Purchases restored.")
        XCTAssertNil(store.activationIssue)
        XCTAssertGreaterThan(store.workspaceAccessRefreshRevision, revision)
    }

    func testLegacySubscriptionAcknowledgementRespectsBothFieldNames() throws {
        let cases: [(String, Bool?)] = [
            (#","subscriptionEntitled":true"#, true),
            (#","subscriptionEntitled":false"#, false),
            (#","entitlementActive":true"#, true),
            (#","entitlementActive":false"#, false),
            (#","subscriptionEntitled":false,"entitlementActive":true"#, false),
            (#","subscriptionEntitled":true,"entitlementActive":false"#, false),
            (#","subscriptionEntitled":null"#, nil),
            ("", nil)
        ]
        for (fields, expected) in cases {
            let json = """
            {"provider":"apple","productCode":"kanban_tasker","planCode":"personal_monthly",
             "status":"active","fulfilled":true\(fields)}
            """
            let response = try JSONDecoder().decode(AppleTransactionVerifyResponse.self, from: Data(json.utf8))
            XCTAssertEqual(response.legacySubscriptionActive, expected, fields)
        }
    }

    func testLegacyPurchaseCannotShowPersonalOnFreeAfterCancelledOrFailedRefresh() async {
        let product = BillingProduct(id: "monthly", displayName: "Monthly", description: "",
                                     displayPrice: "$5.99", periodLabel: "Every month")
        for active: Bool? in [false, nil] {
            for cancelled in [true, false] {
                let service = MockBillingService()
                service.purchaseOutcome = .purchased(nil, entitlementActive: active)
                let store = BillingStore(configuration: testConfiguration(mode: .appleBackend), service: service,
                                         billingOverviewLoader: { force in
                    XCTAssertTrue(force)
                    if cancelled { throw CancellationError() }
                    throw BillingOverviewTestError.unavailable
                })
                store.apply(overview: testBackendOverview(planCode: "free"))

                await store.purchase(product)

                XCTAssertEqual(service.purchaseCallCount, 1)
                XCTAssertFalse(store.hasPersonalAccess)
                XCTAssertFalse(store.isCurrentSubscriptionProduct(product))
                XCTAssertNotEqual(store.statusMessage, "Personal is active.")
                if cancelled {
                    XCTAssertEqual(store.plansOverviewState, .current)
                    XCTAssertEqual(store.plansDisplayPlan, .freeCloud)
                } else {
                    XCTAssertEqual(store.workspaceAccess, .unavailable)
                }
            }
        }
    }

    func testFreshPersonalOverviewWinsOverInactiveOrMissingLegacyFlag() async {
        let personal = testBackendOverview(planCode: "personal_monthly")
        for active: Bool? in [false, nil] {
            let service = MockBillingService()
            service.purchaseOutcome = .purchased(nil, entitlementActive: active)
            let store = BillingStore(configuration: testConfiguration(mode: .appleBackend), service: service,
                                     billingOverviewLoader: { _ in personal })
            store.apply(overview: testBackendOverview(planCode: "free"))

            await store.purchase(BillingProduct(id: "monthly", displayName: "Monthly", description: "",
                                                displayPrice: "$5.99", periodLabel: "Every month"))

            XCTAssertEqual(service.purchaseCallCount, 1)
            XCTAssertTrue(store.hasPersonalAccess)
            XCTAssertEqual(store.statusMessage, "Personal is active.")
        }
    }

    func testAcknowledgedInactivePurchaseDoesNotBridgeOrApplyPersonal() async {
        let service = MockBillingService()
        service.purchaseOutcome = .purchased(
            testEntitlement(productId: "monthly", planCode: "personal_monthly"),
            entitlementActive: false
        )
        let store = BillingStore(configuration: testConfiguration(mode: .appleBackend), service: service)
        store.apply(overview: testBackendOverview(planCode: "free"))
        let product = BillingProduct(
            id: "monthly",
            displayName: "Personal Monthly",
            description: "",
            displayPrice: "$7.99",
            periodLabel: "Every month"
        )

        await store.purchase(product)

        XCTAssertEqual(store.subscriptionState, .notSubscribed)
        XCTAssertFalse(store.hasPersonalAccess)
        XCTAssertFalse(store.isCurrentSubscriptionProduct(product))
        XCTAssertEqual(
            store.statusMessage,
            "The Personal purchase was verified, but it is not currently active."
        )
    }

    func testRefreshEntitlementSignalsWorkspaceAccessRefresh() async {
        let active = testEntitlement(productId: "monthly")
        let service = MockBillingService()
        service.entitlement = active
        let store = BillingStore(configuration: testConfiguration(), service: service)
        let revision = store.workspaceAccessRefreshRevision

        await store.refreshEntitlement()

        XCTAssertEqual(store.subscriptionState, .active(active))
        XCTAssertGreaterThan(store.workspaceAccessRefreshRevision, revision)
    }

    func testBillingStatusChecksSubscriptionBeforeShowingNotSubscribed() {
        let store = BillingStore(configuration: testConfiguration(), service: MockBillingService())

        XCTAssertFalse(store.hasResolvedEntitlement)
        XCTAssertEqual(store.statusTitle(), "Checking subscription")
        XCTAssertEqual(store.statusDetail(), "Checking plan status for this account.")
    }

    func testRefreshAccountBillingResolvesActiveOverviewWithoutEntitlementFallback() async throws {
        let overview = try decodeBillingOverview(
            """
            {
              "plans": [],
              "status": {
                "productCode": "kanban_tasker",
                "accountId": "account-42",
                "planCode": "personal_monthly",
                "subscriptionStatus": "active",
                "cancelAtPeriodEnd": false,
                "provider": "stripe"
              },
              "entitlements": {
                "productCode": "kanban_tasker",
                "accountId": "account-42",
                "planCode": "personal_monthly",
                "subscriptionStatus": "active",
                "features": {
                  "workspace_access": true,
                  "ai_assistant": true,
                  "attachments.enabled": true,
                  "integrations.microsoft_todo": true
                }
              }
            }
            """
        )
        let service = MockBillingService()
        let store = BillingStore(
            configuration: testConfiguration(mode: .appleBackend),
            service: service,
            billingOverviewLoader: { _ in overview }
        )

        await store.refreshAccountBilling()

        XCTAssertTrue(store.hasResolvedEntitlement)
        XCTAssertEqual(store.overviewState, .current)
        XCTAssertEqual(store.planResolution, .personal)
        XCTAssertEqual(store.statusTitle(), "Personal active")
        XCTAssertEqual(store.statusDetail(), "Personal is managed on web.")
        XCTAssertEqual(service.currentEntitlementForceRefreshRequests, [])
    }

    func testComplimentaryOverviewUsesAccurateNonProviderPresentation() async throws {
        let overview = try decodeBillingOverview(
            """
            {
              "plans": [],
              "status": {
                "productCode": "kanban_tasker",
                "accountId": "account-42",
                "planCode": "personal_monthly",
                "subscriptionStatus": "active",
                "cancelAtPeriodEnd": false,
                "provider": null,
                "accessSource": "complimentary",
                "accessGrantType": "store_review",
                "accessExpiresAt": "2027-02-01T00:00:00Z",
                "managementMode": "complimentary"
              },
              "entitlements": {
                "productCode": "kanban_tasker",
                "accountId": "account-42",
                "planCode": "personal_monthly",
                "subscriptionStatus": "active",
                "features": { "workspace_access": true }
              }
            }
            """
        )
        let store = BillingStore(
            configuration: testConfiguration(mode: .appleBackend),
            service: MockBillingService(),
            billingOverviewLoader: { _ in overview }
        )

        await store.refreshAccountBilling()

        XCTAssertTrue(store.isComplimentaryAccess)
        XCTAssertFalse(store.isActiveSubscriptionManagedOutsideApple)
        XCTAssertEqual(store.statusTitle(), "Personal - complimentary access")
        XCTAssertTrue(store.statusDetail().contains("Complimentary review access"))
    }

    func testCurrentPersonalAccessDoesNotHideSubscribeWhenAppleIsExplicitlyExpired() async {
        let loader = BillingOverviewLoaderHarness()
        let store = BillingStore(configuration: testConfiguration(mode: .appleBackend), service: MockBillingService(),
                                 billingOverviewLoader: { try await loader.load(forceRefresh: $0) })
        var overview = testBackendOverview(planCode: "personal_monthly")
        overview.status?.subscriptionStatus = "expired"
        let product = BillingProduct(id: "com.example.personal.monthly", displayName: "Personal Monthly",
                                     description: "", displayPrice: "$1", periodLabel: "Monthly")
        store.apply(overview: overview)
        XCTAssertTrue(store.hasPersonalAccessWithExpiredAppleSubscription)
        XCTAssertTrue(store.hasPersonalAccess)
        XCTAssertTrue(store.canStartSubscriptionPurchase)
        XCTAssertFalse(store.isCurrentSubscriptionProduct(product))
        let refresh = Task { await store.refreshOverview(forceRefresh: true) }
        await loader.waitForCallCount(1)
        XCTAssertTrue(store.hasPersonalAccessWithExpiredAppleSubscription)
        XCTAssertFalse(store.canStartSubscriptionPurchase)
        XCTAssertFalse(store.isCurrentSubscriptionProduct(product))
        overview.status?.subscriptionStatus = "active"
        await loader.succeed(call: 1, with: overview)
        _ = await refresh.value
        XCTAssertFalse(store.hasPersonalAccessWithExpiredAppleSubscription)
        XCTAssertTrue(store.isCurrentSubscriptionProduct(product))
    }

    func testReplacementAccessSurvivesRestartButPurchaseRequiresFreshAppleExpiry() async {
        let service = MockBillingService()
        var overview = testBackendOverview(planCode: "personal_monthly")
        overview.status?.accessSource = "complimentary"
        overview.status?.accessGrantType = "support"
        overview.status?.managementMode = "complimentary"
        overview.status?.provider = nil
        let finalEnd = Date().addingTimeInterval(3600)
        overview.status?.accessExpiresAt = finalEnd
        overview.status?.currentPeriodEnd = finalEnd.addingTimeInterval(-3300)
        let product = BillingProduct(id: "monthly", displayName: "Personal Monthly", description: "", displayPrice: "$1", periodLabel: "Monthly")
        for _ in 0..<2 {
            let store = BillingStore(configuration: testConfiguration(mode: .appleBackend), service: service)
            store.apply(overview: overview)
            XCTAssertTrue(store.hasPersonalAccess)
            XCTAssertEqual(store.statusDetail(), "Personal access through \(finalEnd.formatted(date: .abbreviated, time: .shortened)). Does not renew.")
            XCTAssertFalse(store.isComplimentaryAccess)
            XCTAssertFalse(store.isCurrentSubscriptionProduct(product))
            XCTAssertFalse(store.canStartSubscriptionPurchase)
            service.supportStatusExpired = true
            await store.refreshSupportGrantAppleStatus()
            XCTAssertTrue(store.canStartSubscriptionPurchase)
            XCTAssertTrue(store.canRestoreAppStorePurchases)
            service.supportStatusExpired = false  // active, unavailable, or unverified at tap time
            await store.purchase(product)
            XCTAssertEqual(service.purchaseCallCount, 0)
            XCTAssertFalse(store.canStartSubscriptionPurchase)
        }
        let store = BillingStore(configuration: testConfiguration(mode: .appleBackend), service: service)
        overview.status?.accessExpiresAt = nil
        store.apply(overview: overview)
        XCTAssertEqual(store.statusDetail(), "Your Personal access is non-renewing.")
        overview.status?.accessGrantType = "store_review"
        store.apply(overview: overview)
        service.supportStatusExpired = true
        await store.refreshSupportGrantAppleStatus()
        XCTAssertTrue(store.isComplimentaryAccess)
        XCTAssertFalse(store.canStartSubscriptionPurchase)
    }

    func testCreditExpiryOnlyUsesExplicitOverviewField() throws {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .secondsSince1970
        for (field, expiry) in [("", nil), (",\"nextIncludedCreditExpiryAt\":null", nil),
                                (",\"nextIncludedCreditExpiryAt\":300", Date(timeIntervalSince1970: 300))] {
            let json = "{\"nextIncludedGrantAt\":100,\"refreshesAt\":200\(field)}"
            let credits = try decoder.decode(BillingAiCredits.self, from: Data(json.utf8))
            XCTAssertEqual(AICreditDisplayValues(credits: credits, pendingReservedCredits: 0).nextIncludedCreditExpiryAt, expiry)
        }
    }

    func testSuccessfulFreeOverviewResolvesWithoutEntitlementFallback() async throws {
        let overview = try decodeBillingOverview(
            """
            {
              "plans": [],
              "entitlements": {
                "productCode": "kanban_tasker",
                "accountId": "account-42",
                "planCode": "free",
                "subscriptionStatus": "inactive",
                "features": {
                  "workspace_access": true,
                  "ai_assistant": false,
                  "attachments.enabled": false,
                  "integrations.microsoft_todo": false
                }
              }
            }
            """
        )
        let service = MockBillingService()
        let store = BillingStore(
            configuration: testConfiguration(mode: .appleBackend),
            service: service,
            billingOverviewLoader: { _ in overview }
        )

        await store.refreshAccountBilling()

        XCTAssertTrue(store.hasResolvedEntitlement)
        XCTAssertEqual(store.overviewState, .current)
        XCTAssertEqual(store.planResolution, .freeCloud)
        XCTAssertEqual(store.subscriptionState, .notSubscribed)
        XCTAssertEqual(store.statusTitle(), "Free Cloud")
        XCTAssertEqual(service.currentEntitlementForceRefreshRequests, [])
    }

    func testBillingOverview503BecomesAvailabilityIssueWithoutFreeOrEntitlementFallback() async {
        let service = MockBillingService(entitlement: testEntitlement(productId: "monthly"))
        let store = BillingStore(
            configuration: testConfiguration(mode: .appleBackend),
            service: service,
            billingOverviewLoader: { _ in
                throw APIError.requestFailed(
                    503,
                    "Raw upstream billing detail",
                    traceId: "trace-503",
                    rawBody: """
                    {
                      "code": "billing_service_unavailable",
                      "billingState": "unavailable"
                    }
                    """,
                    path: "api/v1/billing/overview"
                )
            }
        )

        await store.refreshAccountBilling()

        XCTAssertEqual(
            store.overviewState,
            .unavailable(
                BillingAvailabilityIssue(
                    message: "Billing status is temporarily unavailable. Try again shortly.",
                    statusCode: 503,
                    code: "billing_service_unavailable",
                    traceId: "trace-503"
                )
            )
        )
        XCTAssertEqual(store.planResolution, .unknown)
        XCTAssertFalse(store.isFreeCloudPlan)
        XCTAssertEqual(store.workspaceAccess, .unavailable)
        XCTAssertEqual(store.aiAccess, .unavailable)
        XCTAssertFalse(store.canUseAI)
        XCTAssertEqual(service.currentEntitlementForceRefreshRequests, [])
        XCTAssertEqual(store.errorMessage, "Billing status is temporarily unavailable. Try again shortly.")
        XCTAssertNil(store.activationIssue)
    }

    func testRestoreOverviewFailureRemainsAvailabilityIssueInsteadOfActivationIssue() async {
        let service = MockBillingService(
            entitlement: testEntitlement(productId: "monthly", planCode: "personal_monthly")
        )
        let store = BillingStore(
            configuration: testConfiguration(mode: .appleBackend),
            service: service,
            billingOverviewLoader: { _ in
                throw APIError.requestFailed(
                    503,
                    "Billing upstream timed out.",
                    rawBody: """
                    {
                      "code": "billing_request_timeout",
                      "billingState": "unavailable"
                    }
                    """
                )
            }
        )

        await store.restorePurchases()

        XCTAssertEqual(store.workspaceAccess, .unavailable)
        XCTAssertEqual(store.planResolution, .unknown)
        XCTAssertEqual(store.billingAvailabilityIssue?.code, "billing_request_timeout")
        XCTAssertNil(store.activationIssue)
        XCTAssertNil(store.statusMessage)
        XCTAssertEqual(store.errorMessage, "Billing status is temporarily unavailable. Try again shortly.")
    }

    func testCancelledOverviewRefreshPreservesCurrentAuthority() async {
        for error: any Error in [CancellationError(), URLError(.cancelled)] {
            let store = BillingStore(
                configuration: testConfiguration(mode: .appleBackend),
                service: MockBillingService(),
                billingOverviewLoader: { _ in throw error }
            )
            store.apply(overview: testBackendOverview(planCode: "personal_monthly"))
            let access = store.workspaceAccess
            let revision = store.workspaceAccessRefreshRevision
            let authoritativeRevision = store.authoritativeBillingRefreshRevision

            let refreshed = await store.refreshOverview(forceRefresh: true)

            XCTAssertFalse(refreshed, "Cancellation is not a verified refresh")
            XCTAssertEqual(store.overviewState, .current)
            XCTAssertEqual(store.workspaceAccess, access)
            XCTAssertEqual(store.workspaceAccessRefreshRevision, revision)
            XCTAssertEqual(store.authoritativeBillingRefreshRevision, authoritativeRevision)
            XCTAssertNil(store.billingAvailabilityIssue)
            XCTAssertNil(store.errorMessage)
            XCTAssertFalse(store.isRefreshingEntitlement)
        }
    }

    func testCancelledInitialOverviewDoesNotInventAvailabilityOrAccess() async {
        let store = BillingStore(
            configuration: testConfiguration(mode: .appleBackend),
            service: MockBillingService(),
            billingOverviewLoader: { _ in throw CancellationError() }
        )
        let priorState = store.overviewState
        let revision = store.workspaceAccessRefreshRevision

        let refreshed = await store.refreshOverview()
        XCTAssertFalse(refreshed)

        XCTAssertEqual(store.overviewState, priorState)
        XCTAssertEqual(store.workspaceAccess, .checking)
        XCTAssertEqual(store.workspaceAccessRefreshRevision, revision)
        XCTAssertNil(store.billingAvailabilityIssue)
        XCTAssertEqual(store.accountVerificationErrorMessage, "The account check was interrupted. Try again.")
        let resolution = HostedWorkspaceAccessResolver.resolve(.init(
            isAuthenticated: true, billingIsEnabled: true,
            billingAccess: store.workspaceAccess, billingIssue: store.billingAvailabilityIssue,
            accountVerificationErrorMessage: store.accountVerificationErrorMessage,
            workspaceState: .available, bootstrapState: .loading,
            hasCompletedInitialAccessCheck: false, revalidationState: .checking
        ))
        XCTAssertEqual(resolution.presentation, .workspaceUnavailable(message: "The account check was interrupted. Try again."))
        XCTAssertFalse(resolution.permitsWorkspaceOperations)
        XCTAssertFalse(resolution.presentation.showsSubscriptionActions)
    }

    func testCancelledOverviewDoesNotClearExistingServerFailure() async {
        let loader = BillingOverviewLoaderHarness()
        let store = BillingStore(
            configuration: testConfiguration(mode: .appleBackend),
            service: MockBillingService(),
            billingOverviewLoader: { force in try await loader.load(forceRefresh: force) }
        )
        let first = Task { await store.refreshOverview() }
        await loader.waitForCallCount(1)
        await loader.fail(call: 1, with: BillingOverviewTestError.unavailable)
        _ = await first.value
        let priorState = store.overviewState
        let priorMessage = store.errorMessage
        let revision = store.workspaceAccessRefreshRevision
        let second = Task { await store.refreshOverview(forceRefresh: true) }
        await loader.waitForCallCount(2)
        await loader.fail(call: 2, with: CancellationError())
        _ = await second.value

        XCTAssertEqual(store.overviewState, priorState)
        XCTAssertEqual(store.errorMessage, priorMessage)
        XCTAssertEqual(store.workspaceAccess, .unavailable)
        XCTAssertEqual(store.workspaceAccessRefreshRevision, revision)
    }

    func testCancelledAccountRefreshDoesNotMakeForegroundCycleFresh() async {
        let store = BillingStore(
            configuration: testConfiguration(mode: .appleBackend),
            service: MockBillingService(),
            billingOverviewLoader: { _ in throw CancellationError() }
        )
        store.apply(overview: testBackendOverview(planCode: "personal_monthly"))
        let coordinator = WorkspaceAccessRefreshCoordinator()
        var attempts = 0
        for _ in 0..<2 {
            let refreshed = await coordinator.refresh(trigger: .foreground) {
                attempts += 1
                return await store.refreshAccountBilling(forceRefresh: false)
            }
            XCTAssertFalse(refreshed)
        }
        XCTAssertEqual(attempts, 2, "Retained cached access must not skip the next canonical read")
        XCTAssertEqual(store.overviewState, .current)
        XCTAssertNil(store.billingAvailabilityIssue)
    }

    func testOldCancelledOverviewCannotRestorePreviousAccountsPersonalAccess() async {
        let loader = BillingOverviewLoaderHarness()
        let store = BillingStore(
            configuration: testConfiguration(mode: .appleBackend),
            service: MockBillingService(),
            billingOverviewLoader: { force in try await loader.load(forceRefresh: force) }
        )
        store.apply(overview: testBackendOverview(planCode: "personal_monthly"))
        let stale = Task { await store.refreshOverview() }
        await loader.waitForCallCount(1)
        store.resetAccountBillingSnapshot()
        let current = Task { await store.refreshOverview(forceRefresh: true) }
        await loader.waitForCallCount(2)
        await loader.succeed(call: 2, with: testBackendOverview(planCode: "free"))
        _ = await current.value
        await loader.fail(call: 1, with: CancellationError())
        _ = await stale.value

        XCTAssertEqual(store.overviewState, .current)
        XCTAssertEqual(store.planResolution, .freeCloud)
        XCTAssertFalse(store.canUseAI)
        XCTAssertNil(store.billingAvailabilityIssue)
    }

    func testCancelledInitialOverviewCanResolveOnNextRead() async {
        let loader = BillingOverviewLoaderHarness()
        let store = BillingStore(
            configuration: testConfiguration(mode: .appleBackend),
            service: MockBillingService(),
            billingOverviewLoader: { force in try await loader.load(forceRefresh: force) }
        )
        let cancelled = Task { await store.refreshOverview() }
        await loader.waitForCallCount(1)
        await loader.fail(call: 1, with: URLError(.cancelled))
        _ = await cancelled.value
        let retry = Task { await store.refreshOverview(forceRefresh: true) }
        await loader.waitForCallCount(2)
        await loader.succeed(call: 2, with: testBackendOverview(planCode: "free"))
        let resolved = await retry.value

        XCTAssertTrue(resolved)
        XCTAssertEqual(store.overviewState, .current)
        XCTAssertEqual(store.planResolution, .freeCloud)
        XCTAssertNil(store.errorMessage)
    }

    func testAnyNonAuthOverviewFailureUsesGenericSafeAvailabilityIssue() async {
        let store = BillingStore(
            configuration: testConfiguration(mode: .appleBackend),
            service: MockBillingService(),
            billingOverviewLoader: { _ in throw BillingOverviewTestError.unavailable }
        )

        await store.refreshOverview()

        let expectedIssue = BillingAvailabilityIssue(
            message: "Billing status is temporarily unavailable. Try again shortly.",
            statusCode: nil,
            code: nil,
            traceId: nil
        )
        XCTAssertEqual(store.billingAvailabilityIssue, expectedIssue)
        XCTAssertEqual(store.overviewState, .unavailable(expectedIssue))
        XCTAssertFalse(store.requiresSignIn)
        XCTAssertFalse(store.hasResolvedEntitlement)
    }

    func testAuthOverviewFailureRemainsSeparateFromAvailabilityIssue() async {
        let store = BillingStore(
            configuration: testConfiguration(mode: .appleBackend),
            service: MockBillingService(),
            billingOverviewLoader: { _ in throw AuthError.sessionUnavailable }
        )

        await store.refreshOverview()

        XCTAssertEqual(store.overviewState, .unresolved)
        XCTAssertTrue(store.requiresSignIn)
        XCTAssertNil(store.billingAvailabilityIssue)
        XCTAssertNil(store.errorMessage)
        XCTAssertNil(store.accountVerificationErrorMessage)
        XCTAssertEqual(store.planResolution, .unknown)
        XCTAssertEqual(store.workspaceAccess, .checking)
    }

    func testAuthenticatedRequestUnavailableRemainsOnAccountRecoveryPath() async {
        let store = BillingStore(
            configuration: testConfiguration(mode: .appleBackend),
            service: MockBillingService(),
            billingOverviewLoader: { _ in throw AuthError.authenticatedRequestUnavailable }
        )

        await store.refreshOverview()

        XCTAssertEqual(store.overviewState, .unresolved)
        XCTAssertFalse(store.requiresSignIn)
        XCTAssertNil(store.billingAvailabilityIssue)
        XCTAssertEqual(
            store.errorMessage,
            AuthError.authenticatedRequestUnavailable.localizedDescription
        )
        XCTAssertEqual(
            store.accountVerificationErrorMessage,
            AuthError.authenticatedRequestUnavailable.localizedDescription
        )
        XCTAssertEqual(store.planResolution, .unknown)
        XCTAssertEqual(store.workspaceAccess, .checking)
    }

    func testUnauthorizedOverviewTakesAuthPrecedenceOverBillingProblemMetadata() async {
        let store = BillingStore(
            configuration: testConfiguration(mode: .appleBackend),
            service: MockBillingService(),
            billingOverviewLoader: { _ in
                throw APIError.requestFailed(
                    401,
                    "Unauthorized",
                    rawBody: """
                    {
                      "code": "billing_service_auth_unavailable",
                      "billingState": "unavailable"
                    }
                    """
                )
            }
        )

        await store.refreshOverview()

        XCTAssertEqual(store.overviewState, .unresolved)
        XCTAssertFalse(store.requiresSignIn)
        XCTAssertNil(store.billingAvailabilityIssue)
        XCTAssertEqual(
            store.errorMessage,
            AuthError.authenticatedRequestUnavailable.localizedDescription
        )
        XCTAssertEqual(
            store.accountVerificationErrorMessage,
            AuthError.authenticatedRequestUnavailable.localizedDescription
        )
        XCTAssertEqual(store.workspaceAccess, .checking)
    }

    func testNewOverviewFlightClearsTransientAccountVerificationError() async {
        let loader = BillingOverviewLoaderHarness()
        let store = BillingStore(
            configuration: testConfiguration(mode: .appleBackend),
            service: MockBillingService(),
            billingOverviewLoader: { forceRefresh in
                try await loader.load(forceRefresh: forceRefresh)
            }
        )

        let failedRefresh = Task { @MainActor in
            await store.refreshOverview()
        }
        await loader.waitForCallCount(1)
        await loader.fail(call: 1, with: AuthError.authenticatedRequestUnavailable)
        let failedResult = await failedRefresh.value

        XCTAssertFalse(failedResult)
        XCTAssertEqual(
            store.accountVerificationErrorMessage,
            AuthError.authenticatedRequestUnavailable.localizedDescription
        )

        let retry = Task { @MainActor in
            await store.refreshOverview(forceRefresh: true)
        }
        await loader.waitForCallCount(2)

        XCTAssertEqual(store.overviewState, .refreshing)
        XCTAssertNil(store.errorMessage)
        XCTAssertNil(store.accountVerificationErrorMessage)

        await loader.succeed(call: 2, with: testBackendOverview(planCode: "free"))
        let retryResult = await retry.value

        XCTAssertTrue(retryResult)
        XCTAssertEqual(store.overviewState, .current)
        XCTAssertNil(store.accountVerificationErrorMessage)
    }

    func testFailedRefreshPreservesSnapshotButGatesAllHostedAccess() async {
        let cachedOverview = testBackendOverview(planCode: "personal_monthly")
        let store = BillingStore(
            configuration: testConfiguration(mode: .appleBackend),
            service: MockBillingService(),
            billingOverviewLoader: { _ in throw BillingOverviewTestError.unavailable }
        )
        store.apply(overview: cachedOverview)
        XCTAssertEqual(store.planResolution, .personal)
        XCTAssertEqual(store.workspaceAccess, .allowed)
        XCTAssertTrue(store.canUseAI)

        await store.refreshOverview(forceRefresh: true)

        XCTAssertEqual(store.overview, cachedOverview)
        XCTAssertEqual(store.backendEntitlements, cachedOverview.entitlements)
        XCTAssertEqual(store.planResolution, .unknown)
        XCTAssertEqual(store.workspaceAccess, .unavailable)
        XCTAssertEqual(store.aiAccess, .unavailable)
        XCTAssertFalse(store.canUseAI)
        XCTAssertFalse(store.hasPersonalAccess)
    }

    func testWorkspaceAccessRevisionAdvancesOnlyForSemanticAuthorizationChanges() throws {
        let store = BillingStore(
            configuration: testConfiguration(mode: .appleBackend),
            service: MockBillingService()
        )
        var initialOverview = testCreditOverview(
            purchasedRemaining: 100,
            totalRemaining: 300
        )
        initialOverview.storageUsage = try decodeBillingOverview(
            """
            {
              "plans": [],
              "storageUsage": {
                "usedBytes": 0,
                "reservedBytes": 0,
                "limitBytes": 5368709120,
                "availableBytes": 5368709120,
                "attachmentsEnabled": true,
                "percentUsed": 0
              }
            }
            """
        ).storageUsage

        XCTAssertEqual(store.workspaceAccessRefreshRevision, 0)

        store.apply(overview: initialOverview)
        let firstAuthoritativeRevision = store.workspaceAccessRefreshRevision
        XCTAssertEqual(firstAuthoritativeRevision, 1)

        store.apply(overview: initialOverview)
        XCTAssertEqual(store.workspaceAccessRefreshRevision, firstAuthoritativeRevision)

        var creditAndStorageUpdate = testCreditOverview(
            purchasedRemaining: 600,
            totalRemaining: 800
        )
        creditAndStorageUpdate.storageUsage = try decodeBillingOverview(
            """
            {
              "plans": [],
              "storageUsage": {
                "usedBytes": 1024,
                "reservedBytes": 2048,
                "limitBytes": 5368709120,
                "availableBytes": 5368706048,
                "attachmentsEnabled": true,
                "percentUsed": 0.000057
              }
            }
            """
        ).storageUsage
        store.apply(overview: creditAndStorageUpdate)
        XCTAssertEqual(store.workspaceAccessRefreshRevision, firstAuthoritativeRevision)

        store.apply(
            overview: testBackendOverview(
                planCode: "personal_monthly",
                workspaceAccess: .bool(false)
            )
        )
        let requiredRevision = store.workspaceAccessRefreshRevision
        XCTAssertEqual(requiredRevision, firstAuthoritativeRevision + 1)

        store.apply(
            overview: testBackendOverview(
                planCode: "personal_monthly",
                workspaceAccess: nil
            )
        )
        XCTAssertEqual(store.workspaceAccessRefreshRevision, requiredRevision)

        store.apply(overview: testBackendOverview(planCode: "personal_monthly"))
        XCTAssertEqual(store.workspaceAccessRefreshRevision, requiredRevision + 1)
    }

    func testAuthoritativeBillingRefreshRevisionTracksSuccessfulBackendCyclesIndependently() throws {
        let store = BillingStore(
            configuration: testConfiguration(mode: .appleBackend),
            service: MockBillingService()
        )
        let initialOverview = testBackendOverview(planCode: "personal_monthly")

        XCTAssertEqual(store.authoritativeBillingRefreshRevision, 0)
        store.apply(overview: initialOverview)
        let authorizationRevision = store.workspaceAccessRefreshRevision
        XCTAssertEqual(store.authoritativeBillingRefreshRevision, 1)

        store.apply(overview: initialOverview)
        XCTAssertEqual(store.workspaceAccessRefreshRevision, authorizationRevision)
        XCTAssertEqual(store.authoritativeBillingRefreshRevision, 2)

        var usageOnlyUpdate = initialOverview
        usageOnlyUpdate.storageUsage = try decodeBillingOverview(
            """
            {
              "plans": [],
              "storageUsage": {
                "usedBytes": 4096,
                "reservedBytes": 0,
                "limitBytes": 5368709120,
                "availableBytes": 5368705024,
                "attachmentsEnabled": true,
                "percentUsed": 0.000076
              }
            }
            """
        ).storageUsage
        store.apply(overview: usageOnlyUpdate)

        XCTAssertEqual(store.workspaceAccessRefreshRevision, authorizationRevision)
        XCTAssertEqual(store.authoritativeBillingRefreshRevision, 3)
    }

    func testFailedBackendOverviewDoesNotPublishAuthoritativeBillingRefreshCompletion() async {
        let loader = BillingOverviewLoaderHarness()
        let store = BillingStore(
            configuration: testConfiguration(mode: .appleBackend),
            service: MockBillingService(),
            billingOverviewLoader: { forceRefresh in
                try await loader.load(forceRefresh: forceRefresh)
            }
        )

        let refresh = Task { @MainActor in
            await store.refreshOverview(forceRefresh: true)
        }
        await loader.waitForCallCount(1)
        await loader.fail(call: 1, with: BillingOverviewTestError.unavailable)
        let didRefresh = await refresh.value

        XCTAssertFalse(didRefresh)
        XCTAssertEqual(store.authoritativeBillingRefreshRevision, 0)
    }

    func testStoreKitLocalEntitlementRefreshPublishesAuthoritativeBillingCompletion() async {
        let service = MockBillingService()
        let store = BillingStore(
            configuration: testConfiguration(mode: .storekitLocal),
            service: service
        )

        await store.refreshEntitlement()
        XCTAssertEqual(store.authoritativeBillingRefreshRevision, 1)

        service.entitlement = testEntitlement(productId: "monthly")
        await store.refreshEntitlement()
        XCTAssertEqual(store.authoritativeBillingRefreshRevision, 2)
    }

    func testWorkspaceAccessRevisionPublishesUnavailableOnceAndRecovery() async {
        let loader = BillingOverviewLoaderHarness()
        let allowedOverview = testBackendOverview(planCode: "personal_monthly")
        let store = BillingStore(
            configuration: testConfiguration(mode: .appleBackend),
            service: MockBillingService(),
            billingOverviewLoader: { forceRefresh in
                try await loader.load(forceRefresh: forceRefresh)
            }
        )

        let initialRefresh = Task { @MainActor in
            await store.refreshOverview(forceRefresh: true)
        }
        await loader.waitForCallCount(1)
        XCTAssertEqual(store.workspaceAccessRefreshRevision, 0)
        await loader.succeed(call: 1, with: allowedOverview)
        let initialResult = await initialRefresh.value
        XCTAssertTrue(initialResult)
        let allowedRevision = store.workspaceAccessRefreshRevision
        XCTAssertEqual(allowedRevision, 1)

        let failedRefresh = Task { @MainActor in
            await store.refreshOverview(forceRefresh: true)
        }
        await loader.waitForCallCount(2)
        XCTAssertEqual(store.overviewState, .refreshing)
        XCTAssertEqual(store.workspaceAccessRefreshRevision, allowedRevision)
        await loader.fail(call: 2, with: BillingOverviewTestError.unavailable)
        let failedResult = await failedRefresh.value
        XCTAssertFalse(failedResult)
        let unavailableRevision = store.workspaceAccessRefreshRevision
        XCTAssertEqual(unavailableRevision, allowedRevision + 1)

        let repeatedFailure = Task { @MainActor in
            await store.refreshOverview(forceRefresh: true)
        }
        await loader.waitForCallCount(3)
        XCTAssertEqual(store.workspaceAccessRefreshRevision, unavailableRevision)
        await loader.fail(call: 3, with: BillingOverviewTestError.unavailable)
        let repeatedFailureResult = await repeatedFailure.value
        XCTAssertFalse(repeatedFailureResult)
        XCTAssertEqual(store.workspaceAccessRefreshRevision, unavailableRevision)

        let recovery = Task { @MainActor in
            await store.refreshOverview(forceRefresh: true)
        }
        await loader.waitForCallCount(4)
        XCTAssertEqual(store.workspaceAccessRefreshRevision, unavailableRevision)
        await loader.succeed(call: 4, with: allowedOverview)
        let recoveryResult = await recovery.value
        XCTAssertTrue(recoveryResult)
        XCTAssertEqual(store.workspaceAccessRefreshRevision, unavailableRevision + 1)
    }

    func testAccountResetClearsWorkspaceAccessAuthorizationFingerprint() {
        let store = BillingStore(
            configuration: testConfiguration(mode: .appleBackend),
            service: MockBillingService()
        )
        let allowedOverview = testBackendOverview(planCode: "personal_monthly")

        store.apply(overview: allowedOverview)
        let firstAccountRevision = store.workspaceAccessRefreshRevision

        store.resetAccountBillingSnapshot()
        XCTAssertEqual(store.workspaceAccessRefreshRevision, firstAccountRevision)
        XCTAssertEqual(store.overviewState, .unresolved)

        store.apply(overview: allowedOverview)
        XCTAssertEqual(store.workspaceAccessRefreshRevision, firstAccountRevision + 1)
    }

    func testCurrentOverviewRequiresExplicitWorkspaceAccess() {
        let missingWorkspaceAccess = testBackendOverview(
            planCode: "personal_monthly",
            workspaceAccess: nil
        )
        let malformedWorkspaceAccess = testBackendOverview(
            planCode: "personal_monthly",
            workspaceAccess: .string("true")
        )
        let store = BillingStore(
            configuration: testConfiguration(mode: .appleBackend),
            service: MockBillingService()
        )

        XCTAssertFalse(missingWorkspaceAccess.entitlements?.hasWorkspaceAccess ?? true)
        XCTAssertFalse(malformedWorkspaceAccess.entitlements?.hasWorkspaceAccess ?? true)

        store.apply(overview: missingWorkspaceAccess)
        XCTAssertEqual(store.workspaceAccess, .requiresPersonal)

        store.apply(overview: malformedWorkspaceAccess)
        XCTAssertEqual(store.workspaceAccess, .requiresPersonal)

        store.apply(overview: testBackendOverview(planCode: "personal_monthly", workspaceAccess: .bool(false)))
        XCTAssertEqual(store.workspaceAccess, .requiresPersonal)

        store.apply(overview: testBackendOverview(planCode: "personal_monthly", workspaceAccess: .bool(true)))
        XCTAssertEqual(store.workspaceAccess, .allowed)
        XCTAssertTrue(store.backendEntitlements?.hasWorkspaceAccess == true)
    }

    func testUnknownBackendPlanDoesNotResolveAsPersonalOrAllowAnotherSubscription() async {
        let service = MockBillingService()
        let store = BillingStore(
            configuration: testConfiguration(mode: .appleBackend),
            service: service
        )

        store.apply(overview: testBackendOverview(planCode: "future_enterprise"))

        XCTAssertEqual(store.overviewState, .current)
        XCTAssertEqual(store.planResolution, .unknown)
        XCTAssertFalse(store.isPersonalPlan)
        XCTAssertFalse(store.hasPersonalAccess)
        XCTAssertEqual(store.statusTitle(), "Subscription active")
        XCTAssertFalse(store.statusDetail().localizedCaseInsensitiveContains("personal"))
        XCTAssertTrue(store.hasActiveSubscription)
        XCTAssertTrue(store.isActiveSubscriptionManagedByApple)
        XCTAssertFalse(store.canStartSubscriptionPurchase)

        await store.purchase(
            BillingProduct(
                id: "com.johnsontech.kanbantasker.personal.monthly",
                displayName: "Personal Monthly",
                description: "Personal",
                displayPrice: "$7.99",
                periodLabel: "Every month"
            )
        )

        XCTAssertEqual(service.purchaseCallCount, 0)
        XCTAssertEqual(
            store.statusMessage,
            "Manage your current subscription before choosing another plan."
        )

        store.apply(overview: testBackendOverview(planCode: "pro_monthly"))

        XCTAssertEqual(store.planResolution, .personal)
        XCTAssertTrue(store.isPersonalPlan)
    }

    func testEntitlementOnlyActiveFuturePlanFailsClosedForPurchases() {
        let store = BillingStore(
            configuration: testConfiguration(mode: .appleBackend),
            service: MockBillingService()
        )
        let overview = BillingOverview(
            plans: [],
            status: nil,
            entitlements: BackendBillingEntitlements(
                productCode: "kanban_tasker",
                accountId: "account-42",
                planCode: "professional",
                subscriptionStatus: "active",
                features: [
                    "workspace_access": .bool(true)
                ]
            ),
            usageSummary: nil,
            storageUsage: nil,
            aiCredits: nil
        )

        store.apply(overview: overview)

        XCTAssertEqual(store.overviewState, .current)
        XCTAssertEqual(store.planResolution, .unknown)
        XCTAssertTrue(store.hasActiveSubscription)
        XCTAssertFalse(store.hasPersonalAccess)
        XCTAssertFalse(store.canStartSubscriptionPurchase)
    }

    func testActiveStatusWithoutPlanCodeRemainsUnknown() {
        let store = BillingStore(
            configuration: testConfiguration(mode: .appleBackend),
            service: MockBillingService()
        )
        let overview = BillingOverview(
            plans: [],
            status: BackendBillingStatus(
                productCode: "kanban_tasker",
                accountId: "account-42",
                planCode: nil,
                subscriptionStatus: "active",
                currentPeriodEnd: nil,
                cancelAtPeriodEnd: false,
                provider: "apple",
                pendingPlanCode: nil,
                pendingProductId: nil,
                pendingEffectiveDate: nil,
                managementMode: "app_store",
                managementMessage: nil
            ),
            entitlements: nil,
            usageSummary: nil,
            storageUsage: nil,
            aiCredits: nil
        )

        store.apply(overview: overview)

        XCTAssertEqual(store.overviewState, .current)
        XCTAssertEqual(store.planResolution, .unknown)
        XCTAssertFalse(store.hasPersonalAccess)
        XCTAssertEqual(store.workspaceAccess, .requiresPersonal)
    }

    func testDisabledBillingBypassesWorkspaceResolutionOnly() {
        let store = BillingStore(
            configuration: testConfiguration(isBillingEnabled: false, mode: .disabled),
            service: MockBillingService()
        )

        XCTAssertEqual(store.overviewState, .disabled)
        XCTAssertEqual(store.planResolution, .unknown)
        XCTAssertEqual(store.workspaceAccess, .allowed)
        XCTAssertEqual(store.aiAccess, .requiresPersonal)
        XCTAssertFalse(store.canUseAI)
    }

    func testForcedOverviewRefreshFollowingCachedFlightIssuesForcedFollowUp() async {
        let loader = BillingOverviewLoaderHarness()
        let cachedOverview = testBackendOverview(planCode: "personal_monthly")
        let refreshedOverview = testBackendOverview(planCode: "free")
        let store = BillingStore(
            configuration: testConfiguration(mode: .appleBackend),
            service: MockBillingService(),
            billingOverviewLoader: { forceRefresh in
                try await loader.load(forceRefresh: forceRefresh)
            }
        )
        store.apply(overview: cachedOverview)

        let firstRefresh = Task { @MainActor in
            await store.refreshOverview(forceRefresh: false)
        }
        await loader.waitForCallCount(1)

        XCTAssertEqual(store.overviewState, .refreshing)
        XCTAssertEqual(store.planResolution, .unknown)
        XCTAssertEqual(store.workspaceAccess, .checking)
        XCTAssertEqual(store.aiAccess, .checking)

        let joinedRefresh = Task { @MainActor in
            await store.refreshOverview(forceRefresh: true)
        }
        await Task.yield()
        let callCountWhileJoined = await loader.callCount
        XCTAssertEqual(callCountWhileJoined, 1)
        let initialForceRequests = await loader.forceRefreshRequests
        XCTAssertEqual(initialForceRequests, [false])

        await loader.succeed(call: 1, with: refreshedOverview)
        await loader.waitForCallCount(2)
        let forceRequests = await loader.forceRefreshRequests
        XCTAssertEqual(forceRequests, [false, true])
        await loader.succeed(call: 2, with: refreshedOverview)

        let firstResult = await firstRefresh.value
        let joinedResult = await joinedRefresh.value
        XCTAssertTrue(firstResult)
        XCTAssertTrue(joinedResult)
        XCTAssertEqual(store.overviewState, .current)
        XCTAssertEqual(store.planResolution, .freeCloud)
        let finalCallCount = await loader.callCount
        XCTAssertEqual(finalCallCount, 2)
    }

    func testCachedOverviewRefreshCanJoinActiveForcedFlight() async {
        let loader = BillingOverviewLoaderHarness()
        let overview = testBackendOverview(planCode: "free")
        let store = BillingStore(
            configuration: testConfiguration(mode: .appleBackend),
            service: MockBillingService(),
            billingOverviewLoader: { forceRefresh in
                try await loader.load(forceRefresh: forceRefresh)
            }
        )

        let forcedRefresh = Task { @MainActor in
            await store.refreshOverview(forceRefresh: true)
        }
        await loader.waitForCallCount(1)

        let cachedRefresh = Task { @MainActor in
            await store.refreshOverview(forceRefresh: false)
        }
        await Task.yield()

        let joinedCallCount = await loader.callCount
        let joinedForceRequests = await loader.forceRefreshRequests
        XCTAssertEqual(joinedCallCount, 1)
        XCTAssertEqual(joinedForceRequests, [true])

        await loader.succeed(call: 1, with: overview)

        let forcedResult = await forcedRefresh.value
        let cachedResult = await cachedRefresh.value
        let finalCallCount = await loader.callCount
        XCTAssertTrue(forcedResult)
        XCTAssertTrue(cachedResult)
        XCTAssertEqual(finalCallCount, 1)
    }

    func testAccountCheckingWaitsOnlyForCanonicalOverviewWhileStoreKitIsSuspended() async {
        let gate = BillingOperationGate()
        let loader = BillingOverviewLoaderHarness()
        let service = MockBillingService()
        service.transactionProcessingGate = gate
        let store = BillingStore(
            configuration: testConfiguration(mode: .appleBackend), service: service,
            billingOverviewLoader: { try await loader.load(forceRefresh: $0) }
        )
        let lifecycle = BillingSessionLifecycle()
        let signIn = Task { await lifecycle.synchronize(store, isAuthenticated: true) }
        await loader.waitForCallCount(1)
        XCTAssertFalse(lifecycle.isReadyForAuthenticatedContent)
        await loader.succeed(call: 1, with: testBackendOverview(planCode: "free"))
        await signIn.value
        await gate.waitForCallCount(1)
        XCTAssertTrue(lifecycle.isReadyForAuthenticatedContent)
        XCTAssertEqual(store.planResolution, .freeCloud)
        // Recovery is still blocked here; startup and repeat synchronization finish.
        await lifecycle.synchronize(store, isAuthenticated: true)
        await gate.releaseAll()
    }

    func testAccountCheckingEndsOnOverviewFailureAndBillingCanRecoverWithoutReinstall() async {
        let loader = BillingOverviewLoaderHarness()
        let store = BillingStore(
            configuration: testConfiguration(mode: .appleBackend), service: MockBillingService(),
            billingOverviewLoader: { try await loader.load(forceRefresh: $0) }
        )
        let lifecycle = BillingSessionLifecycle()
        let signIn = Task { await lifecycle.synchronize(store, isAuthenticated: true) }
        await loader.waitForCallCount(1)
        await loader.fail(call: 1, with: BillingOverviewTestError.unavailable)
        await signIn.value
        // A completed failure opens the shell, not paid access; the shell can show recovery UI.
        XCTAssertTrue(lifecycle.isReadyForAuthenticatedContent)
        XCTAssertNotEqual(store.workspaceAccess, .allowed)

        let retry = Task { await store.refreshAccountBilling(forceRefresh: true) }
        await loader.waitForCallCount(2)
        await loader.succeed(call: 2, with: testBackendOverview(planCode: "free"))
        _ = await retry.value
        XCTAssertEqual(store.planResolution, .freeCloud)
    }

    func testLogoutDoesNotWaitForSuspendedStartupRecovery() async {
        let gate = BillingOperationGate()
        let service = MockBillingService()
        service.transactionProcessingGate = gate
        let store = BillingStore(
            configuration: testConfiguration(mode: .appleBackend), service: service,
            billingOverviewLoader: { _ in testBackendOverview(planCode: "free") }
        )
        let lifecycle = BillingSessionLifecycle()
        await lifecycle.synchronize(store, isAuthenticated: true)
        await gate.waitForCallCount(1)
        XCTAssertTrue(lifecycle.isReadyForAuthenticatedContent)
        lifecycle.noteAuthenticationState(false)
        await lifecycle.synchronize(store, isAuthenticated: false)
        XCTAssertFalse(lifecycle.isReadyForAuthenticatedContent)
        XCTAssertEqual(service.transactionProcessingRequests, [true, false])
        await gate.releaseAll()
    }

    func testLateRecoveryFailureCannotReplaceNewAccountSnapshot() async {
        let gate = BillingOperationGate()
        let service = MockBillingService()
        service.transactionProcessingGate = gate
        service.transactionProcessingResult = .init(lastFailure: .sessionUnavailable)
        let store = BillingStore(configuration: testConfiguration(mode: .appleBackend), service: service)
        _ = await store.prepareSessionAuthenticated(true)
        let recovery = Task { await store.recoverSessionTransactions() }
        await gate.waitForCallCount(1)
        store.resetAccountBillingSnapshot()
        _ = await store.prepareSessionAuthenticated(false)
        _ = await store.prepareSessionAuthenticated(true)
        store.apply(overview: testBackendOverview(planCode: "personal_monthly"))
        await gate.releaseAll()
        let needsRefresh = await recovery.value
        XCTAssertFalse(needsRefresh)
        XCTAssertFalse(store.requiresSignIn)
        XCTAssertTrue(store.hasPersonalAccess)
        XCTAssertNil(store.activationIssue)
    }

    func testBackgroundRecoveryReconcilesFulfilledPurchaseWithoutReclosingShell() async throws {
        let gate = BillingOperationGate()
        let loader = BillingOverviewLoaderHarness()
        let service = MockBillingService()
        service.transactionProcessingGate = gate
        service.transactionProcessingResult = .init(processed: [StoreKitProcessedTransaction(
            transactionId: "startup-recovery", productId: "monthly", kind: .subscription,
            response: AppleTransactionVerifyResponse(provider: "apple", productCode: "kanban_tasker",
                planCode: "personal_monthly", status: "active", fulfilled: true)
        )])
        let store = BillingStore(configuration: testConfiguration(mode: .appleBackend), service: service,
            billingOverviewLoader: { try await loader.load(forceRefresh: $0) })
        let lifecycle = BillingSessionLifecycle()
        let signIn = Task { await lifecycle.synchronize(store, isAuthenticated: true) }
        await loader.waitForCallCount(1)
        await loader.succeed(call: 1, with: testBackendOverview(planCode: "free"))
        await signIn.value
        await gate.waitForCallCount(1)
        XCTAssertTrue(lifecycle.isReadyForAuthenticatedContent)
        XCTAssertFalse(store.hasPersonalAccess)
        await gate.releaseAll()
        await loader.waitForCallCount(2)
        XCTAssertTrue(lifecycle.isReadyForAuthenticatedContent)
        await loader.succeed(call: 2, with: testBackendOverview(planCode: "personal_monthly"))
        // Observe completion without accidentally starting a third overview request.
        try await waitUntil { store.hasPersonalAccess }
        XCTAssertTrue(store.hasPersonalAccess)
        XCTAssertTrue(lifecycle.isReadyForAuthenticatedContent)
        XCTAssertEqual(service.transactionProcessingRequests, [true])
    }

    func testBillingSessionLifecyclePreservesRapidLogoutBoundary() async {
        let loader = BillingOverviewLoaderHarness()
        let service = MockBillingService()
        let store = BillingStore(
            configuration: testConfiguration(mode: .appleBackend),
            service: service,
            billingOverviewLoader: { forceRefresh in
                try await loader.load(forceRefresh: forceRefresh)
            }
        )
        let lifecycle = BillingSessionLifecycle()

        let firstSignIn = Task { @MainActor in
            await lifecycle.synchronize(store, isAuthenticated: true)
        }
        await loader.waitForCallCount(1)

        lifecycle.noteAuthenticationState(false)
        let signOut = Task { @MainActor in
            await lifecycle.synchronize(store, isAuthenticated: false)
        }
        lifecycle.noteAuthenticationState(true)
        let secondSignIn = Task { @MainActor in
            await lifecycle.synchronize(store, isAuthenticated: true)
        }

        await loader.succeed(call: 1, with: testBackendOverview(planCode: "personal_monthly"))
        await loader.waitForCallCount(2)
        await loader.succeed(call: 2, with: testBackendOverview(planCode: "free"))

        await firstSignIn.value
        await signOut.value
        await secondSignIn.value

        XCTAssertEqual(service.transactionProcessingRequests, [true, false, true])
        XCTAssertTrue(lifecycle.isReadyForAuthenticatedContent)
        XCTAssertEqual(store.planResolution, .freeCloud)
    }

    func testSessionTransactionReconciliationDefersOverviewRefreshToLifecycleOwner() async {
        let loader = BillingOverviewLoaderHarness()
        let service = MockBillingService()
        service.transactionProcessingResult = BillingTransactionReconciliationResult(
            processed: [
                StoreKitProcessedTransaction(
                    transactionId: "transaction-1",
                    productId: "monthly",
                    kind: .subscription,
                    response: AppleTransactionVerifyResponse(
                        provider: "apple",
                        productCode: "kanban_tasker",
                        planCode: "personal_monthly",
                        status: "active",
                        fulfilled: true
                    )
                )
            ]
        )
        let store = BillingStore(
            configuration: testConfiguration(mode: .appleBackend),
            service: service,
            billingOverviewLoader: { forceRefresh in
                try await loader.load(forceRefresh: forceRefresh)
            }
        )

        await store.setSessionAuthenticated(true)

        let callCount = await loader.callCount
        XCTAssertEqual(callCount, 0)
        XCTAssertEqual(
            store.lastDiagnosticEvent,
            "Recovered 1 Apple transaction(s)."
        )
    }

    func testSessionTransactionReconciliationFailureEntersSignInRecoveryWithoutProcessedTransactions() async {
        let service = MockBillingService()
        service.transactionProcessingResult = BillingTransactionReconciliationResult(
            lastFailure: .sessionUnavailable
        )
        let store = BillingStore(
            configuration: testConfiguration(mode: .appleBackend),
            service: service
        )
        store.apply(overview: testBackendOverview(planCode: "personal_monthly"))

        await store.setSessionAuthenticated(true)

        XCTAssertEqual(service.transactionProcessingRequests, [true])
        XCTAssertEqual(store.overviewState, .unresolved)
        XCTAssertTrue(store.requiresSignIn)
        XCTAssertNil(store.errorMessage)
        XCTAssertNil(store.activationIssue)
        XCTAssertEqual(
            store.lastDiagnosticEvent,
            "Apple transaction recovery requires account authentication."
        )
    }

    func testSessionTransactionReconciliationFailureEntersAccountRecoveryWithoutProcessedTransactions() async {
        let service = MockBillingService()
        service.transactionProcessingResult = BillingTransactionReconciliationResult(
            lastFailure: .authenticatedRequestUnavailable
        )
        let store = BillingStore(
            configuration: testConfiguration(mode: .appleBackend),
            service: service
        )
        store.apply(overview: testBackendOverview(planCode: "personal_monthly"))

        await store.setSessionAuthenticated(true)

        XCTAssertEqual(service.transactionProcessingRequests, [true])
        XCTAssertEqual(store.overviewState, .unresolved)
        XCTAssertFalse(store.requiresSignIn)
        XCTAssertEqual(
            store.accountVerificationErrorMessage,
            AuthError.authenticatedRequestUnavailable.localizedDescription
        )
        XCTAssertNil(store.activationIssue)
        XCTAssertEqual(
            store.lastDiagnosticEvent,
            "Apple transaction recovery requires account authentication."
        )
    }

    func testSessionTransactionReconciliationDoesNotSurfaceGenericFailureAfterSuccessfulRecovery() async {
        let service = MockBillingService()
        service.transactionProcessingResult = BillingTransactionReconciliationResult(
            processed: [
                StoreKitProcessedTransaction(
                    transactionId: "successful-transaction",
                    productId: "monthly",
                    kind: .subscription,
                    response: AppleTransactionVerifyResponse(
                        provider: "apple",
                        productCode: "kanban_tasker",
                        planCode: "personal_monthly",
                        status: "active",
                        fulfilled: true
                    )
                )
            ],
            lastFailure: .verificationFailed("An older transaction could not be verified.")
        )
        let store = BillingStore(
            configuration: testConfiguration(mode: .appleBackend),
            service: service
        )

        await store.setSessionAuthenticated(true)

        XCTAssertEqual(service.transactionProcessingRequests, [true])
        XCTAssertNil(store.activationIssue)
        XCTAssertNil(store.errorMessage)
        XCTAssertEqual(
            store.lastDiagnosticEvent,
            "Recovered 1 Apple transaction(s)."
        )
    }

    func testLiveTransactionSessionFailureImmediatelyEntersSignInRecovery() async throws {
        let service = MockBillingService()
        let store = BillingStore(
            configuration: testConfiguration(mode: .appleBackend),
            service: service
        )
        store.apply(overview: testBackendOverview(planCode: "personal_monthly"))
        store.start()

        service.sendTransactionUpdate(.processingFailed(.sessionUnavailable))
        try await waitUntil {
            store.requiresSignIn && store.overviewState == .unresolved
        }

        XCTAssertNil(store.errorMessage)
        XCTAssertNil(store.activationIssue)
        XCTAssertEqual(
            store.lastDiagnosticEvent,
            "Apple transaction update requires account authentication."
        )
    }

    func testLiveTransactionBillingFailureImmediatelyEntersUnavailableRecovery() async throws {
        let issue = BillingAvailabilityIssue(
            message: "Billing status is temporarily unavailable. Try again shortly.",
            statusCode: 503,
            code: "billing_service_unavailable",
            traceId: "trace-live-update"
        )
        let service = MockBillingService()
        let store = BillingStore(
            configuration: testConfiguration(mode: .appleBackend),
            service: service
        )
        store.apply(overview: testBackendOverview(planCode: "personal_monthly"))
        store.start()

        service.sendTransactionUpdate(.processingFailed(.billingUnavailable(issue)))
        try await waitUntil {
            store.overviewState == .unavailable(issue)
        }

        XCTAssertFalse(store.requiresSignIn)
        XCTAssertEqual(store.errorMessage, issue.message)
        XCTAssertNil(store.activationIssue)
        XCTAssertEqual(
            store.lastDiagnosticEvent,
            "Apple transaction update is waiting for Billing availability."
        )
    }

    func testBackendRefreshAllResolvesOverviewBeforeLoadingStoreKitProducts() async {
        let loader = BillingOverviewLoaderHarness()
        let service = MockBillingService()
        service.products = [
            BillingProduct(
                id: "monthly",
                displayName: "Personal",
                description: "",
                displayPrice: "$4.99",
                periodLabel: "Every month"
            )
        ]
        let store = BillingStore(
            configuration: testConfiguration(mode: .appleBackend),
            service: service,
            billingOverviewLoader: { forceRefresh in
                try await loader.load(forceRefresh: forceRefresh)
            }
        )

        let refresh = Task { @MainActor in
            await store.refreshAll(forceRefresh: true)
        }
        await loader.waitForCallCount(1)

        XCTAssertEqual(store.overviewState, .refreshing)
        XCTAssertEqual(service.loadProductsCallCount, 0)

        await loader.succeed(
            call: 1,
            with: testBackendOverview(planCode: "free")
        )
        await refresh.value

        XCTAssertEqual(store.overviewState, .current)
        XCTAssertEqual(service.loadProductsCallCount, 1)
        XCTAssertEqual(store.products.map(\.id), ["monthly"])
    }

    func testBackendRefreshAllDoesNotLoadProductsAfterOverviewFailure() async {
        let service = MockBillingService()
        let store = BillingStore(
            configuration: testConfiguration(mode: .appleBackend),
            service: service,
            billingOverviewLoader: { _ in throw BillingOverviewTestError.unavailable }
        )

        await store.refreshAll(forceRefresh: true)

        XCTAssertEqual(store.overviewState, .unavailable(store.billingAvailabilityIssue!))
        XCTAssertEqual(service.loadProductsCallCount, 0)
    }

    func testAccountResetPreventsStaleOverviewCompletionFromOverwritingNewGeneration() async {
        let loader = BillingOverviewLoaderHarness()
        let stalePersonalOverview = testBackendOverview(planCode: "personal_monthly")
        let currentFreeOverview = testBackendOverview(planCode: "free")
        let store = BillingStore(
            configuration: testConfiguration(mode: .appleBackend),
            service: MockBillingService(),
            billingOverviewLoader: { forceRefresh in
                try await loader.load(forceRefresh: forceRefresh)
            }
        )

        let staleRefresh = Task { @MainActor in
            await store.refreshOverview(forceRefresh: false)
        }
        await loader.waitForCallCount(1)

        store.resetAccountBillingSnapshot()

        let currentRefresh = Task { @MainActor in
            await store.refreshOverview(forceRefresh: true)
        }
        await loader.waitForCallCount(2)
        await loader.succeed(call: 2, with: currentFreeOverview)

        let currentResult = await currentRefresh.value
        XCTAssertTrue(currentResult)
        XCTAssertEqual(store.planResolution, .freeCloud)

        await loader.succeed(call: 1, with: stalePersonalOverview)

        let staleResult = await staleRefresh.value
        XCTAssertFalse(staleResult)
        XCTAssertEqual(store.overview, currentFreeOverview)
        XCTAssertEqual(store.planResolution, .freeCloud)
        XCTAssertEqual(store.subscriptionState, .notSubscribed)
    }

    func testRefreshEntitlementCanForceBackendFreshness() async {
        let service = MockBillingService(entitlement: testEntitlement(productId: "monthly"))
        let store = BillingStore(configuration: testConfiguration(mode: .appleBackend), service: service)

        await store.refreshEntitlement(forceRefresh: true)

        XCTAssertEqual(service.currentEntitlementForceRefreshRequests, [true])
    }

    func testBackendEntitlementRefreshFailureInvalidatesPriorOverview() async {
        let service = MockBillingService(entitlement: testEntitlement(productId: "monthly"))
        service.currentEntitlementError = APIError.requestFailed(
            503,
            "Private Billing failure.",
            rawBody: """
            {
              "code": "billing_service_unavailable",
              "billingState": "unavailable"
            }
            """
        )
        let store = BillingStore(
            configuration: testConfiguration(mode: .appleBackend),
            service: service
        )
        store.apply(overview: testBackendOverview(planCode: "personal_monthly"))

        await store.refreshEntitlement(forceRefresh: true)

        XCTAssertEqual(store.workspaceAccess, .unavailable)
        XCTAssertEqual(store.overviewState, .unavailable(BillingAvailabilityIssue(
            message: "Billing status is temporarily unavailable. Try again shortly.",
            statusCode: 503,
            code: "billing_service_unavailable",
            traceId: nil
        )))
    }

    func testBackendEntitlementRefreshAuthenticationFailureUsesSessionRecovery() async {
        let service = MockBillingService(entitlement: testEntitlement(productId: "monthly"))
        service.currentEntitlementError = APIError.requestFailed(401, "Unauthorized")
        let store = BillingStore(
            configuration: testConfiguration(mode: .appleBackend),
            service: service
        )
        store.apply(overview: testBackendOverview(planCode: "personal_monthly"))

        await store.refreshEntitlement(forceRefresh: true)

        XCTAssertFalse(store.requiresSignIn)
        XCTAssertEqual(store.overviewState, .unresolved)
        XCTAssertEqual(store.workspaceAccess, .checking)
        XCTAssertEqual(
            store.accountVerificationErrorMessage,
            AuthError.authenticatedRequestUnavailable.localizedDescription
        )
    }

    func testConfigureResetsResolvedEntitlementForNewSession() async {
        let active = testEntitlement(productId: "monthly")
        let service = MockBillingService(entitlement: active)
        let store = BillingStore(configuration: testConfiguration(), service: service)

        await store.refreshEntitlement()
        XCTAssertTrue(store.hasResolvedEntitlement)

        store.configure(testConfiguration(), api: nil)

        XCTAssertFalse(store.hasResolvedEntitlement)
        XCTAssertEqual(store.statusTitle(), "Checking subscription")
    }

    func testPurchaseWithScheduledPlanKeepsCurrentBackendPlanActive() async {
        let activeWithScheduledYearly = testEntitlement(
            productId: "monthly",
            pendingProductId: "personal-next",
            pendingPlanCode: "personal_monthly",
            pendingEffectiveDate: Date(timeIntervalSinceNow: 300)
        )
        let service = MockBillingService()
        service.purchaseOutcome = .purchased(activeWithScheduledYearly)
        let store = BillingStore(configuration: testConfiguration(), service: service)

        await store.purchase(BillingProduct(id: "personal-next", displayName: "Personal", description: "", displayPrice: "$2.99", periodLabel: "Every month"))

        XCTAssertEqual(store.activeProductId, "monthly")
        XCTAssertEqual(store.scheduledProductId, "personal-next")
        XCTAssertEqual(store.statusMessage, "Plan change scheduled.")
    }

    func testExpiredRefreshClearsStaleActiveStatusMessage() async {
        let active = testEntitlement(productId: "monthly")
        let expired = testEntitlement(productId: "monthly", expirationDate: Date(timeIntervalSinceNow: -60))
        let service = MockBillingService()
        service.entitlement = active
        let store = BillingStore(configuration: testConfiguration(), service: service)

        await store.retryActivation()
        XCTAssertEqual(store.statusMessage, "Personal is active.")

        service.entitlement = expired
        await store.refreshEntitlement()

        XCTAssertEqual(store.subscriptionState, .expired(expired))
        XCTAssertNil(store.statusMessage)
    }

    func testExpiredRetryShowsRenewInsteadOfActiveMessage() async {
        let expired = testEntitlement(productId: "monthly", expirationDate: Date(timeIntervalSinceNow: -60))
        let service = MockBillingService()
        service.entitlement = expired
        let store = BillingStore(configuration: testConfiguration(), service: service)

        await store.retryActivation()

        XCTAssertEqual(store.subscriptionState, .expired(expired))
        XCTAssertEqual(store.statusMessage, "Renew to continue Personal.")
    }

    func testStatusFormattingForExpiredAndRevokedStates() async {
        let expired = testEntitlement(productId: "monthly", expirationDate: Date(timeIntervalSinceNow: -60))
        let revoked = testEntitlement(productId: "monthly", revocationDate: Date(timeIntervalSinceNow: -60))
        let expiredService = MockBillingService()
        expiredService.entitlement = expired
        let expiredStore = BillingStore(configuration: testConfiguration(), service: expiredService)

        let revokedService = MockBillingService()
        revokedService.entitlement = revoked
        let revokedStore = BillingStore(configuration: testConfiguration(), service: revokedService)

        await expiredStore.refreshEntitlement()
        await revokedStore.refreshEntitlement()

        XCTAssertEqual(expiredStore.statusTitle(), "Subscription expired")
        XCTAssertTrue(expiredStore.statusDetail().contains("Expired"))
        XCTAssertEqual(revokedStore.statusTitle(), "Purchase revoked")
        XCTAssertTrue(revokedStore.statusDetail().contains("Purchase revoked"))
    }

    func testExpiredBackendStatusWithoutPeriodEndDoesNotRenderEpochDate() async {
        let expired = testEntitlement(
            productId: "monthly",
            expirationDate: nil,
            backendSubscriptionStatus: "expired"
        )
        let service = MockBillingService()
        service.entitlement = expired
        let store = BillingStore(configuration: testConfiguration(), service: service)

        await store.refreshEntitlement()

        XCTAssertEqual(store.statusTitle(), "Subscription expired")
        XCTAssertEqual(store.statusDetail(), "The subscription is no longer active.")
        XCTAssertFalse(store.statusDetail().contains("1969"))
        XCTAssertFalse(store.statusDetail().contains("1970"))
    }

    func testEpochExpirationDateIsNotRenderedInStatusDetail() async {
        let expired = testEntitlement(
            productId: "monthly",
            expirationDate: Date(timeIntervalSince1970: 0)
        )
        let service = MockBillingService()
        service.entitlement = expired
        let store = BillingStore(configuration: testConfiguration(), service: service)

        await store.refreshEntitlement()

        XCTAssertEqual(store.statusTitle(), "Subscription expired")
        XCTAssertEqual(store.statusDetail(), "The subscription is no longer active.")
    }

    func testAppleTransactionConfirmsAccessWithoutPromisingRenewal() async {
        let renewalDate = Date(timeIntervalSinceNow: 3600)
        let service = MockBillingService()
        service.entitlement = testEntitlement(productId: "monthly", provider: "apple", expirationDate: renewalDate)
        let store = BillingStore(configuration: testConfiguration(), service: service)

        await store.refreshEntitlement()

        XCTAssertEqual(store.statusDetail(), "Access through \(renewalDate.formatted(date: .abbreviated, time: .shortened)).")
        XCTAssertTrue(store.hasActiveSubscription)
    }

    func testBackendPeriodLabelsOnAccountAndPlansRespectProviderAndCancellation() {
        let end = Date(timeIntervalSinceNow: 3600)
        let date = end.formatted(date: .abbreviated, time: .shortened)
        for provider in ["apple", "App_Store", "appstore", "ios", "stripe", "google_play"] {
            let store = BillingStore(configuration: testConfiguration(mode: .appleBackend), service: MockBillingService())
            var overview = testBackendOverview(planCode: "personal_monthly")
            overview.status?.provider = provider
            overview.status?.currentPeriodEnd = end
            store.apply(overview: overview)

            let external = provider == "stripe" || provider == "google_play"
            let detail = external ? "Renews \(date)." : "Access through \(date)."
            XCTAssertEqual(store.statusDetail(), detail, provider)
            XCTAssertEqual(store.statusDetail(forPlans: true), detail, provider)

            overview.status?.cancelAtPeriodEnd = true
            store.apply(overview: overview)
            XCTAssertTrue(store.hasActiveSubscription, provider)
            XCTAssertEqual(store.statusDetail(), "Access ends \(date).", provider)
            XCTAssertEqual(store.statusDetail(forPlans: true), "Access ends \(date).", provider)
        }
    }

    func testAppleProviderShowsAppleManagementPolicy() async {
        let active = testEntitlement(productId: "monthly", provider: "apple")
        let service = MockBillingService()
        service.entitlement = active
        let store = BillingStore(configuration: testConfiguration(mode: .storekitLocal), service: service)

        await store.refreshEntitlement()

        XCTAssertEqual(store.activeSubscriptionProviderDisplayName, "Apple")
        XCTAssertTrue(store.isActiveSubscriptionManagedByApple)
        XCTAssertFalse(store.isActiveSubscriptionManagedOutsideApple)
        XCTAssertFalse(store.isActiveSubscriptionManagedOnWeb)
    }

    func testStripeProviderShowsExternalManagementPolicy() async {
        let active = testEntitlement(productId: "monthly", provider: "stripe")
        let service = MockBillingService()
        service.entitlement = active
        let store = BillingStore(configuration: testConfiguration(mode: .storekitLocal), service: service)

        await store.refreshEntitlement()

        XCTAssertEqual(store.activeSubscriptionProviderDisplayName, "Web")
        XCTAssertFalse(store.isActiveSubscriptionManagedByApple)
        XCTAssertTrue(store.isActiveSubscriptionManagedOutsideApple)
        XCTAssertTrue(store.isActiveSubscriptionManagedOnWeb)
    }

    func testGooglePlayProviderBlocksStoreKitSubscriptionAndShowsPlayManagementPolicy() async {
        let active = testEntitlement(
            productId: "monthly",
            provider: "google_play",
            expirationDate: nil
        )
        let service = MockBillingService()
        service.entitlement = active
        let store = BillingStore(configuration: testConfiguration(mode: .storekitLocal), service: service)

        await store.refreshEntitlement()

        XCTAssertEqual(store.activeSubscriptionProviderDisplayName, "Google Play")
        XCTAssertFalse(store.isActiveSubscriptionManagedByApple)
        XCTAssertTrue(store.isActiveSubscriptionManagedByGooglePlay)
        XCTAssertTrue(store.isActiveSubscriptionManagedOutsideApple)
        XCTAssertFalse(store.isActiveSubscriptionManagedOnWeb)
        XCTAssertFalse(store.canStartSubscriptionPurchase)
        XCTAssertEqual(store.statusDetail(), "Personal is managed by Google Play.")
    }

    func testPlayStoreManagementModeStillBlocksStoreKitDuringAccountHold() {
        let store = BillingStore(
            configuration: testConfiguration(mode: .appleBackend),
            service: MockBillingService()
        )
        let overview = BillingOverview(
            plans: [],
            status: BackendBillingStatus(
                productCode: "kanban_tasker",
                accountId: "account-42",
                planCode: "personal_monthly",
                subscriptionStatus: "past_due",
                currentPeriodEnd: nil,
                cancelAtPeriodEnd: false,
                provider: "google_play",
                pendingPlanCode: nil,
                pendingProductId: nil,
                pendingEffectiveDate: nil,
                managementMode: "play_store",
                managementMessage: "This subscription is managed by Google Play."
            ),
            entitlements: BackendBillingEntitlements(
                productCode: "kanban_tasker",
                accountId: "account-42",
                planCode: "personal_monthly",
                subscriptionStatus: "past_due",
                features: ["workspace_access": .bool(false)]
            ),
            usageSummary: nil,
            storageUsage: nil,
            aiCredits: nil
        )

        store.apply(overview: overview)

        XCTAssertFalse(store.hasActiveSubscription)
        XCTAssertTrue(store.isActiveSubscriptionManagedByGooglePlay)
        XCTAssertTrue(store.isActiveSubscriptionManagedOutsideApple)
        XCTAssertFalse(store.canStartSubscriptionPurchase)
        XCTAssertEqual(store.activeSubscriptionProviderDisplayName, "Google Play")
    }

    func testStripeCancelAtPeriodEndRemainsActiveAndShowsAccessEnds() async {
        let ending = testEntitlement(
            productId: "monthly",
            provider: "stripe",
            expirationDate: Date(timeIntervalSinceNow: 3600),
            cancelAtPeriodEnd: true
        )
        let service = MockBillingService()
        service.entitlement = ending
        let store = BillingStore(configuration: testConfiguration(mode: .storekitLocal), service: service)

        await store.refreshEntitlement()

        XCTAssertEqual(store.subscriptionState, .active(ending))
        XCTAssertTrue(store.isActiveSubscriptionManagedOnWeb)
        XCTAssertTrue(store.statusDetail().contains("Access ends"))
    }

    func testSuccessfulEntitlementRefreshDoesNotConflateProductLoadingError() async {
        let active = testEntitlement(productId: "monthly", provider: "apple")
        let service = MockBillingService()
        service.loadError = BillingServiceError.productUnavailable("monthly")
        service.entitlement = active
        let store = BillingStore(configuration: testConfiguration(mode: .storekitLocal), service: service)

        await store.loadProducts()
        XCTAssertNil(store.errorMessage)
        XCTAssertNotNil(store.productLoadErrorMessage)

        service.loadError = nil
        await store.refreshEntitlement()

        XCTAssertNil(store.errorMessage)
        XCTAssertNotNil(store.productLoadErrorMessage)
        XCTAssertFalse(store.requiresSignIn)
    }

    func testActiveProviderCopyWithoutPeriodEndIsNotLifetimeByDefault() async {
        let stripe = testEntitlement(productId: "monthly", provider: "stripe", expirationDate: nil)
        let apple = testEntitlement(productId: "monthly", provider: "apple", expirationDate: nil)
        let manual = testEntitlement(productId: "monthly", provider: "manual", expirationDate: nil)

        let stripeStore = BillingStore(configuration: testConfiguration(mode: .storekitLocal), service: MockBillingService(entitlement: stripe))
        let appleStore = BillingStore(configuration: testConfiguration(mode: .storekitLocal), service: MockBillingService(entitlement: apple))
        let manualStore = BillingStore(configuration: testConfiguration(mode: .storekitLocal), service: MockBillingService(entitlement: manual))

        await stripeStore.refreshEntitlement()
        await appleStore.refreshEntitlement()
        await manualStore.refreshEntitlement()

        XCTAssertEqual(stripeStore.statusDetail(), "Personal is managed on web.")
        XCTAssertEqual(appleStore.statusDetail(), "Personal is active.")
        XCTAssertEqual(manualStore.statusDetail(), "Personal access is active.")
        XCTAssertFalse(stripeStore.statusDetail().contains("Lifetime entitlement"))
        XCTAssertFalse(appleStore.statusDetail().contains("Lifetime entitlement"))
        XCTAssertFalse(manualStore.statusDetail().contains("Lifetime entitlement"))
    }

    func testBillingAuthSessionFailuresAreClassifiedSeparately() {
        let unauthorized = APIError.requestFailed(401, "Unauthorized")

        XCTAssertTrue(BillingStore.isAuthSessionFailure(AuthError.sessionUnavailable))
        XCTAssertTrue(BillingStore.isAuthSessionFailure(BillingServiceError.sessionUnavailable))
        XCTAssertFalse(BillingStore.isAuthSessionFailure(unauthorized))
        XCTAssertFalse(BillingStore.isAuthSessionFailure(AuthError.authenticatedRequestUnavailable))
        XCTAssertFalse(
            BillingStore.isAuthSessionFailure(
                BillingServiceError.authenticatedRequestUnavailable
            )
        )
        XCTAssertFalse(BillingStore.isAuthSessionFailure(BillingServiceError.disabled))
        XCTAssertTrue(BillingStore.isAuthenticatedRequestUnavailable(unauthorized))
        XCTAssertTrue(
            BillingStore.isAuthenticatedRequestUnavailable(
                AuthError.authenticatedRequestUnavailable
            )
        )
        XCTAssertTrue(
            BillingStore.isAuthenticatedRequestUnavailable(
                BillingServiceError.authenticatedRequestUnavailable
            )
        )
        XCTAssertFalse(
            BillingStore.isAuthenticatedRequestUnavailable(
                AuthError.sessionUnavailable
            )
        )
        XCTAssertFalse(
            BillingStore.isAuthenticatedRequestUnavailable(
                BillingServiceError.sessionUnavailable
            )
        )
    }

    func testUsageSummaryDisplayMessageHidesBackendDebugDetails() {
        let html = """
        <!DOCTYPE html>
        <html><body>ngrok tunnel offline</body></html>
        """
        let unavailable = APIError.backendUnavailable(html, path: "api/v1/billing/usage-summary")
        let wrongBackend = APIError.wrongBackend(#"{"title":"Not Found"}"#, path: "api/v1/billing/status")

        XCTAssertEqual(
            BillingStore.usageSummaryDisplayMessage(for: unavailable),
            "Kanban is temporarily unavailable. Try again in a moment."
        )
        XCTAssertEqual(
            BillingStore.usageSummaryDisplayMessage(for: wrongBackend),
            "Kanban is temporarily unavailable. Try again in a moment."
        )
        XCTAssertFalse(BillingStore.usageSummaryDisplayMessage(for: unavailable).contains("<html"))
        XCTAssertFalse(BillingStore.usageSummaryDisplayMessage(for: unavailable).contains("api/v1"))
    }

    func testBillingFeatureGateUsesPersonalPlanCopy() {
        let gate = BillingFeatureGate(featureKey: "ai_assistant")

        XCTAssertEqual(gate.title, "Personal required")
        XCTAssertTrue(gate.message.contains("Personal plan"))
        XCTAssertFalse(gate.message.contains("is in Personal"))
    }

    func testStorageFormatterUsesBinaryUnitsWithProductLabels() {
        XCTAssertEqual(BillingByteFormatter.string(fromByteCount: 10_737_418_240), "10 GB")
        XCTAssertEqual(BillingByteFormatter.string(fromByteCount: 26_843_545_600), "25 GB")
        XCTAssertEqual(BillingByteFormatter.string(fromByteCount: 5_368_709_120), "5 GB")
        XCTAssertEqual(BillingByteFormatter.string(fromByteCount: 100_348_723), "95.7 MB")
        XCTAssertEqual(BillingByteFormatter.string(fromByteCount: 0), "0 B")
    }

    func testStoragePercentUsedAcceptsFractionOrPercentValues() throws {
        let decoder = JSONDecoder()
        let fractional = try decoder.decode(
            AttachmentStorageUsage.self,
            from: """
            {
              "usedBytes": 3,
              "reservedBytes": 0,
              "limitBytes": 100,
              "attachmentsEnabled": true,
              "percentUsed": 0.03
            }
            """.data(using: .utf8)!
        )
        let percent = try decoder.decode(
            AttachmentStorageUsage.self,
            from: """
            {
              "usedBytes": 3,
              "reservedBytes": 0,
              "limitBytes": 100,
              "attachmentsEnabled": true,
              "percentUsed": 3
            }
            """.data(using: .utf8)!
        )

        XCTAssertEqual(try XCTUnwrap(fractional.normalizedPercentUsedFraction), 0.03, accuracy: 0.0001)
        XCTAssertEqual(try XCTUnwrap(percent.normalizedPercentUsedFraction), 0.03, accuracy: 0.0001)
    }

    func testAttachmentStorageProgressHidesOnlyAnEmptyFilledSegment() {
        XCTAssertFalse(AttachmentStorageProgressAppearance.showsFilledSegment(for: 0))
        XCTAssertFalse(AttachmentStorageProgressAppearance.showsFilledSegment(for: -0.01))
        XCTAssertTrue(AttachmentStorageProgressAppearance.showsFilledSegment(for: 0.000_001))
        XCTAssertTrue(AttachmentStorageProgressAppearance.showsFilledSegment(for: 1))
    }

    func testIncludedAICreditDisplayShowsAggregateRolloverBalance() throws {
        let summary = try JSONDecoder().decode(
            BillingUsageSummary.self,
            from: """
            {
              "meterCode": "ai_credits",
              "granted": 500,
              "used": 0,
              "reserved": 0,
              "remaining": 500,
              "breakdown": {
                "monthlyIncluded": {
                  "originalAmount": 500,
                  "remainingAmount": 500,
                  "grantCount": 2
                },
                "purchasedTopUp": {
                  "originalAmount": 0,
                  "remainingAmount": 0,
                  "grantCount": 0
                },
                "promo": {
                  "originalAmount": 0,
                  "remainingAmount": 0,
                  "grantCount": 0
                },
                "adminGrant": {
                  "originalAmount": 0,
                  "remainingAmount": 0,
                  "grantCount": 0
                },
                "other": {
                  "originalAmount": 0,
                  "remainingAmount": 0,
                  "grantCount": 0
                },
                "totalActive": {
                  "originalAmount": 500,
                  "remainingAmount": 500,
                  "grantCount": 2
                }
              }
            }
            """.data(using: .utf8)!
        )

        XCTAssertEqual(
            BillingStore.includedAICreditDisplayAmount(for: summary, monthlyEntitlement: 250),
            500
        )
        XCTAssertEqual(
            BillingStore.includedAICreditDisplayAmount(for: summary, monthlyEntitlement: nil),
            500
        )
    }

    @MainActor
    func testOverviewAiCreditsOverrideConflictingLegacyUsageSummary() throws {
        let overview = try decodeBillingOverview(
            """
            {
              "plans": [],
              "usageSummary": {
                "meterCode": "ai_credits",
                "granted": 500,
                "used": 0,
                "reserved": 0,
                "remaining": 500,
                "breakdown": {
                  "monthlyIncluded": {
                    "originalAmount": 500,
                    "remainingAmount": 500,
                    "grantCount": 2
                  },
                  "purchasedTopUp": {
                    "originalAmount": 0,
                    "remainingAmount": 0,
                    "grantCount": 0
                  },
                  "promo": {
                    "originalAmount": 0,
                    "remainingAmount": 0,
                    "grantCount": 0
                  },
                  "adminGrant": {
                    "originalAmount": 0,
                    "remainingAmount": 0,
                    "grantCount": 0
                  },
                  "other": {
                    "originalAmount": 0,
                    "remainingAmount": 0,
                    "grantCount": 0
                  },
                  "totalActive": {
                    "originalAmount": 500,
                    "remainingAmount": 500,
                    "grantCount": 2
                  }
                }
              },
              "aiCredits": {
                "aiEnabled": true,
                "monthlyIncludedAmount": 250,
                "monthlyIncludedRemaining": 240,
                "currentPeriodIncludedGranted": 250,
                "rolledOverIncludedRemaining": 100,
                "totalIncludedRemaining": 340,
                "rolloverEnabled": true,
                "purchasedRemaining": 25,
                "bonusRemaining": 10,
                "otherRemaining": 5,
                "used": 10,
                "reserved": 4,
                "totalRemaining": 280,
                "refreshesAt": "2026-07-01T00:00:00Z"
              }
            }
            """
        )
        let service = MockBillingService()
        let store = BillingStore(configuration: testConfiguration(mode: .appleBackend), service: service)

        store.apply(overview: overview)

        XCTAssertEqual(store.aiCredits?.monthlyIncludedAmount, 250)
        XCTAssertEqual(store.aiCredits?.monthlyIncludedRemaining, 240)
        XCTAssertEqual(store.aiCredits?.reserved, 4)
        XCTAssertEqual(store.aiCredits?.totalRemaining, 280)
        XCTAssertEqual(store.creditBalance, 280)
        XCTAssertEqual(store.usageSummary?.remaining, 500)
    }

    @MainActor
    func testVerifiedCreditPackPurchaseBridgesStaleOverviewUntilReconciled() async throws {
        let staleOverview = try decodeBillingOverview(
            """
            {
              "plans": [],
              "entitlements": {
                "productCode": "kanban_tasker",
                "accountId": "account-42",
                "planCode": "personal_monthly",
                "subscriptionStatus": "active",
                "features": {
                  "workspace_access": true,
                  "ai_assistant": true
                }
              },
              "aiCredits": {
                "aiEnabled": true,
                "monthlyIncludedAmount": 250,
                "monthlyIncludedRemaining": 200,
                "purchasedRemaining": 100,
                "bonusRemaining": 0,
                "otherRemaining": 0,
                "used": 50,
                "reserved": 0,
                "totalRemaining": 300
              }
            }
            """
        )
        let reconciledOverview = try decodeBillingOverview(
            """
            {
              "plans": [],
              "entitlements": {
                "productCode": "kanban_tasker",
                "accountId": "account-42",
                "planCode": "personal_monthly",
                "subscriptionStatus": "active",
                "features": {
                  "workspace_access": true,
                  "ai_assistant": true
                }
              },
              "aiCredits": {
                "aiEnabled": true,
                "monthlyIncludedAmount": 250,
                "monthlyIncludedRemaining": 200,
                "purchasedRemaining": 600,
                "bonusRemaining": 0,
                "otherRemaining": 0,
                "used": 50,
                "reserved": 0,
                "totalRemaining": 800
              }
            }
            """
        )
        let service = MockBillingService()
        let store = BillingStore(configuration: testConfiguration(mode: .appleBackend), service: service)
        store.apply(overview: staleOverview)

        await store.purchase(BillingProduct(
            id: "credits500",
            displayName: "500 Credits",
            description: "AI credit pack",
            displayPrice: "$4.99",
            periodLabel: "One-time",
            kind: .creditPack,
            creditAmount: 500
        ))

        XCTAssertEqual(store.aiCredits?.totalRemaining, 800)
        XCTAssertEqual(store.aiCredits?.purchasedRemaining, 600)
        XCTAssertEqual(store.creditPurchaseSuccessEvent?.message, "Credits added")

        store.apply(overview: staleOverview)

        XCTAssertEqual(store.aiCredits?.totalRemaining, 800)
        XCTAssertEqual(store.aiCredits?.purchasedRemaining, 600)

        store.apply(overview: reconciledOverview)

        XCTAssertEqual(store.aiCredits?.totalRemaining, 800)
        XCTAssertEqual(store.aiCredits?.purchasedRemaining, 600)
    }

    func testCreditPurchaseSkipsDelayedReconciliationWhenImmediateOverviewIncludesCredits() async {
        let loader = BillingOverviewLoaderHarness()
        let reconciliationWait = CreditPurchaseReconciliationWaitHarness()
        let service = MockBillingService()
        let staleOverview = testCreditOverview(
            purchasedRemaining: 100,
            totalRemaining: 300
        )
        let reconciledOverview = testCreditOverview(
            purchasedRemaining: 600,
            totalRemaining: 800
        )
        let store = BillingStore(
            configuration: testConfiguration(mode: .appleBackend),
            service: service,
            billingOverviewLoader: { forceRefresh in
                try await loader.load(forceRefresh: forceRefresh)
            },
            creditPurchaseReconciliationWait: {
                try await reconciliationWait.wait()
            }
        )
        store.apply(overview: staleOverview)
        let revision = store.workspaceAccessRefreshRevision

        let purchase = Task { @MainActor in
            await store.purchase(testCreditProduct())
        }
        await loader.waitForCallCount(1)

        XCTAssertEqual(store.creditBalance, 800)
        await loader.succeed(call: 1, with: reconciledOverview)
        await purchase.value

        let overviewRequestCount = await loader.callCount
        let reconciliationWaitCount = await reconciliationWait.callCount
        XCTAssertEqual(overviewRequestCount, 1)
        XCTAssertEqual(reconciliationWaitCount, 0)
        XCTAssertEqual(store.workspaceAccessRefreshRevision, revision)
        XCTAssertEqual(store.creditBalance, 800)
        XCTAssertEqual(store.aiCredits?.purchasedRemaining, 600)
    }

    func testCreditPurchaseRecognizesAuthoritativeIncreaseWithConcurrentConsumption() async {
        let loader = BillingOverviewLoaderHarness()
        let reconciliationWait = CreditPurchaseReconciliationWaitHarness()
        let service = MockBillingService()
        let baselineOverview = testCreditOverview(
            purchasedRemaining: 100,
            totalRemaining: 300
        )
        let purchasedWithConcurrentConsumption = testCreditOverview(
            purchasedRemaining: 550,
            totalRemaining: 750
        )
        let store = BillingStore(
            configuration: testConfiguration(mode: .appleBackend),
            service: service,
            billingOverviewLoader: { forceRefresh in
                try await loader.load(forceRefresh: forceRefresh)
            },
            creditPurchaseReconciliationWait: {
                try await reconciliationWait.wait()
            }
        )
        store.apply(overview: baselineOverview)

        let purchase = Task { @MainActor in
            await store.purchase(testCreditProduct())
        }
        await loader.waitForCallCount(1)

        XCTAssertEqual(store.creditBalance, 800)
        XCTAssertEqual(store.aiCredits?.purchasedRemaining, 600)

        await loader.succeed(call: 1, with: purchasedWithConcurrentConsumption)
        await purchase.value

        let overviewRequestCount = await loader.callCount
        let reconciliationWaitCount = await reconciliationWait.callCount
        XCTAssertEqual(overviewRequestCount, 1)
        XCTAssertEqual(reconciliationWaitCount, 0)
        XCTAssertEqual(store.creditBalance, 750)
        XCTAssertEqual(store.aiCredits?.purchasedRemaining, 550)
    }

    func testCreditPurchaseRetriesOnceWhenImmediateOverviewIsStale() async throws {
        let loader = BillingOverviewLoaderHarness()
        let reconciliationWait = CreditPurchaseReconciliationWaitHarness()
        let service = MockBillingService()
        let staleOverview = testCreditOverview(
            purchasedRemaining: 100,
            totalRemaining: 300
        )
        let reconciledOverview = testCreditOverview(
            purchasedRemaining: 600,
            totalRemaining: 800
        )
        let store = BillingStore(
            configuration: testConfiguration(mode: .appleBackend),
            service: service,
            billingOverviewLoader: { forceRefresh in
                try await loader.load(forceRefresh: forceRefresh)
            },
            creditPurchaseReconciliationWait: {
                try await reconciliationWait.wait()
            }
        )
        store.apply(overview: staleOverview)
        let revision = store.workspaceAccessRefreshRevision

        let purchase = Task { @MainActor in
            await store.purchase(testCreditProduct())
        }
        await loader.waitForCallCount(1)
        await loader.succeed(call: 1, with: staleOverview)
        await reconciliationWait.waitForCallCount(1)
        await purchase.value

        XCTAssertEqual(store.creditBalance, 800)
        XCTAssertEqual(store.workspaceAccessRefreshRevision, revision)

        await reconciliationWait.releaseAll()
        await loader.waitForCallCount(2)
        await loader.succeed(call: 2, with: reconciledOverview)
        try await waitUntil {
            store.aiCredits?.purchasedRemaining == 600
        }
        for _ in 0..<3 {
            await Task.yield()
        }

        let overviewRequestCount = await loader.callCount
        let reconciliationWaitCount = await reconciliationWait.callCount
        XCTAssertEqual(overviewRequestCount, 2)
        XCTAssertEqual(reconciliationWaitCount, 1)
        XCTAssertEqual(store.workspaceAccessRefreshRevision, revision)
        XCTAssertEqual(store.creditBalance, 800)
        XCTAssertEqual(store.aiCredits?.purchasedRemaining, 600)
    }

    func testCreditPurchaseDoesNotScheduleDelayedReconciliationWhenImmediateOverviewFails() async {
        let loader = BillingOverviewLoaderHarness()
        let reconciliationWait = CreditPurchaseReconciliationWaitHarness()
        let service = MockBillingService()
        let staleOverview = testCreditOverview(
            purchasedRemaining: 100,
            totalRemaining: 300
        )
        let store = BillingStore(
            configuration: testConfiguration(mode: .appleBackend),
            service: service,
            billingOverviewLoader: { forceRefresh in
                try await loader.load(forceRefresh: forceRefresh)
            },
            creditPurchaseReconciliationWait: {
                try await reconciliationWait.wait()
            }
        )
        store.apply(overview: staleOverview)

        let purchase = Task { @MainActor in
            await store.purchase(testCreditProduct())
        }
        await loader.waitForCallCount(1)
        await loader.fail(call: 1, with: APIError.backendUnavailable())
        await purchase.value
        for _ in 0..<3 {
            await Task.yield()
        }

        let overviewRequestCount = await loader.callCount
        let reconciliationWaitCount = await reconciliationWait.callCount
        XCTAssertEqual(overviewRequestCount, 1)
        XCTAssertEqual(reconciliationWaitCount, 0)
        XCTAssertEqual(store.creditBalance, 800)
        XCTAssertNotNil(store.billingAvailabilityIssue)
    }

    func testCreditPurchaseSuppressesDelayedRequestWhenAnotherOverviewReconcilesDuringWait() async throws {
        let loader = BillingOverviewLoaderHarness()
        let reconciliationWait = CreditPurchaseReconciliationWaitHarness()
        let service = MockBillingService()
        let staleOverview = testCreditOverview(
            purchasedRemaining: 100,
            totalRemaining: 300
        )
        let reconciledOverview = testCreditOverview(
            purchasedRemaining: 600,
            totalRemaining: 800
        )
        let store = BillingStore(
            configuration: testConfiguration(mode: .appleBackend),
            service: service,
            billingOverviewLoader: { forceRefresh in
                try await loader.load(forceRefresh: forceRefresh)
            },
            creditPurchaseReconciliationWait: {
                try await reconciliationWait.wait()
            }
        )
        store.apply(overview: staleOverview)

        let purchase = Task { @MainActor in
            await store.purchase(testCreditProduct())
        }
        await loader.waitForCallCount(1)
        await loader.succeed(call: 1, with: staleOverview)
        await reconciliationWait.waitForCallCount(1)
        await purchase.value

        store.apply(overview: reconciledOverview)
        await reconciliationWait.releaseAll()
        for _ in 0..<3 {
            await Task.yield()
        }

        let overviewRequestCount = await loader.callCount
        let reconciliationWaitCount = await reconciliationWait.callCount
        XCTAssertEqual(overviewRequestCount, 1)
        XCTAssertEqual(reconciliationWaitCount, 1)
        XCTAssertEqual(store.creditBalance, 800)
        XCTAssertEqual(store.aiCredits?.purchasedRemaining, 600)
    }

    @MainActor
    func testAiCreditDisplayPendingReservationOnlyAdjustsRemainingAndReserved() throws {
        let overview = try decodeBillingOverview(
            """
            {
              "plans": [],
              "aiCredits": {
                "aiEnabled": true,
                "monthlyIncludedAmount": 250,
                "monthlyIncludedRemaining": 240,
                "currentPeriodIncludedGranted": 250,
                "rolledOverIncludedRemaining": 100,
                "totalIncludedRemaining": 340,
                "rolloverEnabled": true,
                "purchasedRemaining": 25,
                "bonusRemaining": 10,
                "otherRemaining": 5,
                "used": 10,
                "reserved": 4,
                "totalRemaining": 280,
                "refreshesAt": "2026-07-01T00:00:00Z"
              }
            }
            """
        )
        let credits = try XCTUnwrap(overview.aiCredits)

        let values = AICreditDisplayValues(credits: credits, pendingReservedCredits: 12)

        XCTAssertEqual(values.remaining, 268)
        XCTAssertEqual(values.reserved, 16)
        XCTAssertEqual(values.used, 10)
        XCTAssertEqual(values.included, 240)
        XCTAssertEqual(values.includedTotal, 250)
        XCTAssertEqual(values.rolledOverIncluded, 100)
        XCTAssertEqual(values.totalIncluded, 340)
        XCTAssertEqual(values.includedUsed, 10)
        XCTAssertEqual(values.purchased, 25)
        XCTAssertEqual(values.bonus, 10)
        XCTAssertEqual(values.other, 5)
    }

    @MainActor
    func testAiCreditDisplayDoesNotClampRolloverBalanceToPeriodAllowance() throws {
        let overview = try decodeBillingOverview(
            """
            {
              "plans": [],
              "aiCredits": {
                "aiEnabled": true,
                "monthlyIncludedAmount": 250,
                "monthlyIncludedRemaining": 250,
                "currentPeriodIncludedGranted": 250,
                "rolledOverIncludedRemaining": 50,
                "totalIncludedRemaining": 300,
                "rolloverEnabled": true,
                "purchasedRemaining": -5,
                "bonusRemaining": -10,
                "otherRemaining": 8,
                "used": -3,
                "reserved": -2,
                "totalRemaining": 260
              }
            }
            """
        )
        let credits = try XCTUnwrap(overview.aiCredits)

        let values = AICreditDisplayValues(credits: credits, pendingReservedCredits: 0)

        XCTAssertEqual(values.included, 250)
        XCTAssertEqual(values.includedTotal, 250)
        XCTAssertEqual(values.rolledOverIncluded, 50)
        XCTAssertEqual(values.totalIncluded, 300)
        XCTAssertEqual(values.includedUsed, 0)
        XCTAssertEqual(values.purchased, 0)
        XCTAssertEqual(values.bonus, 0)
        XCTAssertEqual(values.other, 8)
        XCTAssertEqual(values.used, 0)
        XCTAssertEqual(values.reserved, 0)
    }

    @MainActor
    func testOverviewWithoutAiCreditsFallsBackToUsageSummary() throws {
        let overview = try decodeBillingOverview(
            """
            {
              "plans": [],
              "usageSummary": {
                "meterCode": "ai_credits",
                "remaining": 125,
                "reserved": 3,
                "used": 20,
                "included": 250
              }
            }
            """
        )
        let service = MockBillingService()
        let store = BillingStore(configuration: testConfiguration(mode: .appleBackend), service: service)

        store.apply(overview: overview)

        XCTAssertNil(store.aiCredits)
        XCTAssertEqual(store.creditBalance, 125)
        XCTAssertEqual(store.usageSummary?.reserved, 3)
    }

    func testActivePersonalPlanCodeMarksAppStoreProductCurrent() async {
        let active = testEntitlement(
            productId: "personal_monthly",
            planCode: "personal_monthly",
            provider: "apple"
        )
        let service = MockBillingService(entitlement: active)
        let store = BillingStore(configuration: testConfiguration(mode: .storekitLocal), service: service)

        await store.refreshEntitlement()

        let appStoreProduct = BillingProduct(
            id: "com.johnsontech.kanbantasker.personal.monthly",
            displayName: "Kanban Tasker Personal Monthly",
            description: "A monthly subscription to Kanban Tasker Personal",
            displayPrice: "$7.99",
            periodLabel: "Every month"
        )
        XCTAssertTrue(store.hasActiveSubscription)
        XCTAssertTrue(store.isCurrentSubscriptionProduct(appStoreProduct))
    }

    func testPersonalOverviewMarksAppStoreProductCurrentWhileSubscriptionSettles() throws {
        let overview = try decodeBillingOverview(
            """
            {
              "plans": [],
              "entitlements": {
                "productCode": "kanban_tasker",
                "accountId": "42",
                "planCode": "personal_monthly",
                "subscriptionStatus": "active",
                "features": {
                  "ai_assistant": true,
                  "attachments.enabled": true,
                  "integrations.microsoft_todo": true
                }
              }
            }
            """
        )
        let store = BillingStore(configuration: testConfiguration(mode: .appleBackend), service: MockBillingService())
        store.apply(overview: overview)

        let appStoreProduct = BillingProduct(
            id: "com.johnsontech.kanbantasker.personal.monthly",
            displayName: "Kanban Tasker Personal Monthly",
            description: "A monthly subscription to Kanban Tasker Personal",
            displayPrice: "$7.99",
            periodLabel: "Every month"
        )

        XCTAssertTrue(store.hasPersonalAccess)
        XCTAssertTrue(store.isCurrentSubscriptionProduct(appStoreProduct))
        XCTAssertFalse(store.isActiveSubscriptionManagedByApple)
    }

    func testFreeEntitlementsOverrideStaleActivePersonalStatusAndStorage() throws {
        let overview = try decodeBillingOverview(
            """
            {
              "plans": [],
              "status": {
                "productCode": "kanban_tasker",
                "accountId": "account-42",
                "planCode": "personal_monthly",
                "subscriptionStatus": "active",
                "cancelAtPeriodEnd": false,
                "provider": "apple"
              },
              "entitlements": {
                "productCode": "kanban_tasker",
                "accountId": "account-42",
                "planCode": "free",
                "subscriptionStatus": "active",
                "features": {
                  "workspace_access": true,
                  "ai_assistant": false,
                  "attachments.enabled": false,
                  "integrations.microsoft_todo": false
                }
              },
              "storageUsage": {
                "usedBytes": 0,
                "reservedBytes": 0,
                "limitBytes": 5368709120,
                "availableBytes": 5368709120,
                "attachmentsEnabled": true,
                "percentUsed": 0
              }
            }
            """
        )
        let store = BillingStore(configuration: testConfiguration(mode: .appleBackend), service: MockBillingService())
        store.apply(overview: overview)

        let appStoreProduct = BillingProduct(
            id: "com.johnsontech.kanbantasker.personal.monthly",
            displayName: "Kanban Tasker Personal Monthly",
            description: "A monthly subscription to Kanban Tasker Personal",
            displayPrice: "$7.99",
            periodLabel: "Every month"
        )

        XCTAssertEqual(overview.entitlements?.planCode, "free")
        XCTAssertEqual(store.backendEntitlements?.planCode, "free")
        XCTAssertEqual(store.currentPlanName, "Free Cloud")
        XCTAssertEqual(store.subscriptionState, .notSubscribed)
        XCTAssertFalse(store.hasActiveSubscription)
        XCTAssertFalse(store.hasPersonalAccess)
        XCTAssertFalse(store.canUseAI)
        XCTAssertFalse(store.canUseMicrosoftTodo)
        XCTAssertFalse(store.canUseAttachments)
        XCTAssertNil(store.activeSubscriptionProvider)
        XCTAssertFalse(store.isActiveSubscriptionManagedByApple)
        XCTAssertFalse(store.isCurrentSubscriptionProduct(appStoreProduct))
        XCTAssertEqual(store.statusTitle(), "Free Cloud")
    }

    func testPersonalEntitlementsAndActiveStatusPreserveProviderManagement() throws {
        let overview = try decodeBillingOverview(
            """
            {
              "plans": [],
              "status": {
                "productCode": "kanban_tasker",
                "accountId": "account-42",
                "planCode": "personal_monthly",
                "subscriptionStatus": "active",
                "cancelAtPeriodEnd": false,
                "provider": "apple"
              },
              "entitlements": {
                "productCode": "kanban_tasker",
                "accountId": "account-42",
                "planCode": "personal_monthly",
                "subscriptionStatus": "active",
                "features": {
                  "ai_assistant": true,
                  "attachments.enabled": true,
                  "integrations.microsoft_todo": true
                }
              }
            }
            """
        )
        let store = BillingStore(configuration: testConfiguration(mode: .appleBackend), service: MockBillingService())

        store.apply(overview: overview)

        XCTAssertEqual(store.currentPlanName, "Personal")
        XCTAssertTrue(store.hasActiveSubscription)
        XCTAssertTrue(store.canUseAI)
        XCTAssertTrue(store.canUseMicrosoftTodo)
        XCTAssertTrue(store.canUseAttachments)
        XCTAssertEqual(store.activeSubscriptionProviderDisplayName, "Apple")
        XCTAssertTrue(store.isActiveSubscriptionManagedByApple)
    }

    func testAuthoritativeFreeOverviewClearsVerifiedPurchaseBridge() async throws {
        let service = MockBillingService()
        service.purchaseOutcome = .purchased(nil, entitlementActive: true)
        service.entitlement = nil
        let store = BillingStore(configuration: testConfiguration(mode: .appleBackend), service: service)
        store.apply(overview: testBackendOverview(planCode: "free"))
        let appStoreProduct = BillingProduct(
            id: "com.johnsontech.kanbantasker.personal.monthly",
            displayName: "Kanban Tasker Personal Monthly",
            description: "A monthly subscription to Kanban Tasker Personal",
            displayPrice: "$7.99",
            periodLabel: "Every month"
        )

        await store.purchase(appStoreProduct)
        XCTAssertTrue(store.isCurrentSubscriptionProduct(appStoreProduct))

        let freeOverview = try decodeBillingOverview(
            """
            {
              "plans": [],
              "entitlements": {
                "productCode": "kanban_tasker",
                "accountId": "account-42",
                "planCode": "free",
                "subscriptionStatus": "inactive",
                "features": {
                  "ai_assistant": false,
                  "attachments.enabled": false,
                  "integrations.microsoft_todo": false
                }
              }
            }
            """
        )

        store.apply(overview: freeOverview)

        XCTAssertEqual(store.currentPlanName, "Free Cloud")
        XCTAssertFalse(store.isCurrentSubscriptionProduct(appStoreProduct))
    }

    func testBackendProductCodeDoesNotBecomeActiveSubscriptionProductId() throws {
        let overview = try decodeBillingOverview(
            """
            {
              "plans": [],
              "status": {
                "productCode": "kanban_tasker",
                "accountId": "account-42",
                "planCode": "personal_monthly",
                "subscriptionStatus": "active",
                "cancelAtPeriodEnd": false,
                "provider": "apple"
              }
            }
            """
        )
        let store = BillingStore(configuration: testConfiguration(mode: .appleBackend), service: MockBillingService())

        store.apply(overview: overview)

        XCTAssertEqual(store.activeProductId, "monthly")
        XCTAssertNotEqual(store.activeProductId, "kanban_tasker")
    }

    func testVerifiedPersonalPurchaseMarksProductCurrentWhileOverviewSettles() async {
        let service = MockBillingService()
        service.purchaseOutcome = .purchased(nil, entitlementActive: true)
        service.entitlement = nil
        let store = BillingStore(configuration: testConfiguration(mode: .appleBackend), service: service)
        store.apply(overview: testBackendOverview(planCode: "free"))
        let appStoreProduct = BillingProduct(
            id: "com.johnsontech.kanbantasker.personal.monthly",
            displayName: "Kanban Tasker Personal Monthly",
            description: "A monthly subscription to Kanban Tasker Personal",
            displayPrice: "$7.99",
            periodLabel: "Every month"
        )

        await store.purchase(appStoreProduct)

        XCTAssertEqual(service.purchaseCallCount, 1)
        XCTAssertFalse(store.hasPersonalAccess)
        XCTAssertTrue(store.isCurrentSubscriptionProduct(appStoreProduct))
    }

    func testCancelledPersonalPurchaseDoesNotMarkProductCurrent() async {
        let service = MockBillingService()
        service.purchaseOutcome = .userCancelled
        let store = BillingStore(configuration: testConfiguration(mode: .appleBackend), service: service)
        store.apply(overview: testBackendOverview(planCode: "free"))
        let appStoreProduct = BillingProduct(
            id: "com.johnsontech.kanbantasker.personal.monthly",
            displayName: "Kanban Tasker Personal Monthly",
            description: "A monthly subscription to Kanban Tasker Personal",
            displayPrice: "$7.99",
            periodLabel: "Every month"
        )

        await store.purchase(appStoreProduct)

        XCTAssertEqual(service.purchaseCallCount, 1)
        XCTAssertFalse(store.hasPersonalAccess)
        XCTAssertFalse(store.isCurrentSubscriptionProduct(appStoreProduct))
    }

    func testLifetimeProviderShowsStatusOnlyPolicy() async {
        let active = testEntitlement(productId: "monthly", provider: "lifetime", expirationDate: nil)
        let service = MockBillingService()
        service.entitlement = active
        let store = BillingStore(configuration: testConfiguration(mode: .storekitLocal), service: service)

        await store.refreshEntitlement()

        XCTAssertEqual(store.activeSubscriptionProviderDisplayName, "Lifetime")
        XCTAssertFalse(store.isActiveSubscriptionManagedByApple)
        XCTAssertTrue(store.isActiveSubscriptionManagedOutsideApple)
        XCTAssertFalse(store.isActiveSubscriptionManagedOnWeb)
        XCTAssertEqual(store.statusDetail(), "Personal access is active.")
    }

    private func waitUntil(
        timeout: Duration = .seconds(1),
        condition: @escaping @MainActor () -> Bool
    ) async throws {
        let clock = ContinuousClock()
        let deadline = clock.now.advanced(by: timeout)
        while !condition() {
            if clock.now >= deadline {
                XCTFail("Timed out waiting for asynchronous BillingStore work.")
                return
            }
            try await Task.sleep(for: .milliseconds(10))
        }
    }
}

private enum BillingOverviewTestError: Error, Sendable {
    case unavailable
}

private actor BillingOverviewLoaderHarness {
    private struct CallWaiter {
        let target: Int
        let continuation: CheckedContinuation<Void, Never>
    }

    private(set) var callCount = 0
    private(set) var forceRefreshRequests: [Bool] = []
    private var pendingCalls: [Int: CheckedContinuation<BillingOverview, any Error>] = [:]
    private var callWaiters: [CallWaiter] = []

    func load(forceRefresh: Bool) async throws -> BillingOverview {
        forceRefreshRequests.append(forceRefresh)
        callCount += 1
        let call = callCount
        let readyWaiters = callWaiters.filter { $0.target <= callCount }
        callWaiters.removeAll { $0.target <= callCount }
        readyWaiters.forEach { $0.continuation.resume() }

        return try await withCheckedThrowingContinuation { continuation in
            pendingCalls[call] = continuation
        }
    }

    func waitForCallCount(_ target: Int) async {
        guard callCount < target else { return }
        await withCheckedContinuation { continuation in
            callWaiters.append(CallWaiter(target: target, continuation: continuation))
        }
    }

    func succeed(call: Int, with overview: BillingOverview) {
        guard let continuation = pendingCalls.removeValue(forKey: call) else {
            preconditionFailure("No pending billing overview call \(call).")
        }
        continuation.resume(returning: overview)
    }

    func fail(call: Int, with error: any Error) {
        guard let continuation = pendingCalls.removeValue(forKey: call) else {
            preconditionFailure("No pending billing overview call \(call).")
        }
        continuation.resume(throwing: error)
    }
}

private actor BillingOperationGate {
    private struct CallWaiter {
        let target: Int
        let continuation: CheckedContinuation<Void, Never>
    }

    private var callCount = 0
    private var pendingOperations: [CheckedContinuation<Void, Never>] = []
    private var callWaiters: [CallWaiter] = []

    func suspend() async {
        callCount += 1
        let readyWaiters = callWaiters.filter { $0.target <= callCount }
        callWaiters.removeAll { $0.target <= callCount }
        readyWaiters.forEach { $0.continuation.resume() }

        await withCheckedContinuation { continuation in
            pendingOperations.append(continuation)
        }
    }

    func waitForCallCount(_ target: Int) async {
        guard callCount < target else { return }
        await withCheckedContinuation { continuation in
            callWaiters.append(CallWaiter(target: target, continuation: continuation))
        }
    }

    func releaseAll() {
        let operations = pendingOperations
        pendingOperations.removeAll()
        operations.forEach { $0.resume() }
    }
}

private actor CreditPurchaseReconciliationWaitHarness {
    private struct CallWaiter {
        let target: Int
        let continuation: CheckedContinuation<Void, Never>
    }

    private(set) var callCount = 0
    private var pendingWaits: [CheckedContinuation<Void, Never>] = []
    private var callWaiters: [CallWaiter] = []

    func wait() async throws {
        try Task.checkCancellation()
        callCount += 1
        let readyWaiters = callWaiters.filter { $0.target <= callCount }
        callWaiters.removeAll { $0.target <= callCount }
        readyWaiters.forEach { $0.continuation.resume() }

        await withCheckedContinuation { continuation in
            pendingWaits.append(continuation)
        }
        try Task.checkCancellation()
    }

    func waitForCallCount(_ target: Int) async {
        guard callCount < target else { return }
        await withCheckedContinuation { continuation in
            callWaiters.append(CallWaiter(target: target, continuation: continuation))
        }
    }

    func releaseAll() {
        let waits = pendingWaits
        pendingWaits.removeAll()
        waits.forEach { $0.resume() }
    }
}

private final class MockBillingService: BillingService, @unchecked Sendable {
    var confirmGate: BillingOperationGate?
    var sweepGate: BillingOperationGate?
    var sweepResult = BillingTransactionReconciliationResult()
    var confirmCalls = 0
    func recoverConfirmed(_ offer: AppleRecoveryOffer) async throws {
        confirmCalls += 1
        if let confirmGate { await confirmGate.suspend() }
    }
    func reconcileAfterMissedPurchase() async -> BillingTransactionReconciliationResult {
        if let sweepGate { await sweepGate.suspend() }
        return sweepResult
    }
    var supportStatusExpired = false
    func appleSubscriptionIsVerifiedExpired() async -> Bool { supportStatusExpired }
    var unconfirmedSubscriptionDelivery = false
    func subscriptionDeliveryNotice() async -> SubscriptionDeliveryNotice { .init(unconfirmed: unconfirmedSubscriptionDelivery) }
    private let transactionUpdateStream = AsyncStream<BillingTransactionUpdate>.makeStream()
    var products: [BillingProduct] = []
    var loadProductsCallCount = 0
    var catalogGate: BillingOperationGate?
    var loadError: Error?
    var purchaseOutcome: BillingPurchaseOutcome = .userCancelled
    var purchaseError: Error?
    var purchaseGate: BillingOperationGate?
    var restoreError: Error?
    var reconciliationError: BillingServiceError?
    var entitlement: BillingEntitlement?
    var purchaseCallCount = 0
    var creditPurchaseCallCount = 0
    var onFirstCreditPurchase: (@MainActor () async -> Void)?
    var creditDeliveryProof: String?
    var restoreCallCount = 0
    var retryActivationCallCount = 0
    var finishedEarlierPurchase = false
    var hasDeferredHistory = false
    func checkPurchaseStatus(productIds: [String], entitlementId: String) async throws -> BillingStatusCheck {
        .init(entitlement: try await retryActivation(productIds: productIds, entitlementId: entitlementId),
              finishedEarlierPurchase: finishedEarlierPurchase, hasDeferredHistory: hasDeferredHistory)
    }
    var currentEntitlementForceRefreshRequests: [Bool] = []
    var currentEntitlementError: Error?
    var transactionProcessingResult = BillingTransactionReconciliationResult()
    var transactionProcessingRequests: [Bool] = []
    var transactionProcessingGate: BillingOperationGate?

    init(entitlement: BillingEntitlement? = nil) {
        self.entitlement = entitlement
    }

    func loadProducts(productIds: [String]) async throws -> [BillingProduct] {
        loadProductsCallCount += 1
        if let catalogGate { await catalogGate.suspend() }
        if let loadError {
            throw loadError
        }
        return products
    }

    func purchase(productId: String, entitlementId: String) async throws -> BillingPurchaseOutcome {
        purchaseCallCount += 1
        if let purchaseGate {
            await purchaseGate.suspend()
        }
        if let purchaseError {
            throw purchaseError
        }
        return purchaseOutcome
    }

    func purchaseCreditPack(productId: String) async throws -> BillingCreditPurchaseOutcome {
        creditPurchaseCallCount += 1
        let onFirst = onFirstCreditPurchase
        onFirstCreditPurchase = nil
        await onFirst?()
        if let purchaseError {
            throw purchaseError
        }
        return BillingCreditPurchaseOutcome(productId: productId, credits: 500, transactionId: "credit-transaction", deliveryProofKey: creditDeliveryProof)
    }

    func restorePurchases() async throws {
        restoreCallCount += 1
        if let restoreError {
            throw restoreError
        }
    }

    func retryActivation(productIds: [String], entitlementId: String) async throws -> BillingEntitlement? {
        retryActivationCallCount += 1
        if let reconciliationError { throw reconciliationError }
        if let restoreError {
            throw restoreError
        }
        return entitlement
    }

    func currentEntitlement(productIds: [String], entitlementId: String, forceRefresh: Bool) async throws -> BillingEntitlement? {
        currentEntitlementForceRefreshRequests.append(forceRefresh)
        if let currentEntitlementError {
            throw currentEntitlementError
        }
        return entitlement
    }

    func transactionUpdates(productIds: [String], entitlementId: String) -> AsyncStream<BillingTransactionUpdate> {
        transactionUpdateStream.stream
    }

    func sendTransactionUpdate(_ update: BillingTransactionUpdate) {
        transactionUpdateStream.continuation.yield(update)
    }

    func updateTransactionProcessingSession(_ enabled: Bool) async -> Bool {
        transactionProcessingRequests.append(enabled)
        return enabled
    }

    var sessionRecoveryCalls = 0
    func recoverSessionTransactions() async -> BillingTransactionReconciliationResult {
        sessionRecoveryCalls += 1
        if let transactionProcessingGate { await transactionProcessingGate.suspend() }
        return transactionProcessingResult
    }
}

private func testConfiguration(
    isBillingEnabled: Bool = true,
    mode: BillingMode = .storekitLocal
) -> AppConfiguration {
    AppConfiguration(
        apiBaseURL: URL(string: "http://localhost:5002")!,
        authMode: .localDevelopment,
        localDevUser: "tester@kanbantasker.dev",
        microsoftClientId: "client",
        microsoftAuthorityURL: "https://login.microsoftonline.com/common",
        microsoftRedirectURI: "msauth.test://auth",
        microsoftScopes: ["scope"],
        localDevAuthEnabled: true,
        billing: BillingConfiguration(
            isEnabled: isBillingEnabled,
            mode: mode,
            entitlementId: "cloud_pro",
            subscriptionProductIds: ["monthly"],
            creditProductIds: ["credits500", "credits1500"]
        )
    )
}

@MainActor
func makeKoraBillingFixture(unmetered: Bool, enabled: Bool = true) async -> BillingStore {
    var snapshot = testBackendOverview(planCode: "personal_monthly")
    snapshot.billingEnabled = !unmetered
    snapshot.status?.subscriptionStatus = unmetered ? "disabled" : "active"
    snapshot.entitlements?.features["ai_assistant"] = .bool(enabled)
    let store = BillingStore(
        configuration: testConfiguration(mode: .appleBackend), service: MockBillingService(),
        billingOverviewLoader: { [snapshot] _ in snapshot }
    )
    _ = await store.refreshOverview(forceRefresh: true)
    return store
}

private func testBackendOverview(
    planCode: String,
    workspaceAccess: BillingFeatureValue? = .bool(true)
) -> BillingOverview {
    let isPersonal = planCode != "free"
    var features: [String: BillingFeatureValue] = [
        "ai_assistant": .bool(isPersonal),
        "attachments.enabled": .bool(isPersonal),
        "integrations.microsoft_todo": .bool(isPersonal)
    ]
    if let workspaceAccess {
        features["workspace_access"] = workspaceAccess
    }

    let status = isPersonal
        ? BackendBillingStatus(
            productCode: "kanban_tasker",
            accountId: "account-42",
            planCode: planCode,
            subscriptionStatus: "active",
            currentPeriodEnd: nil,
            cancelAtPeriodEnd: false,
            provider: "apple",
            pendingPlanCode: nil,
            pendingProductId: nil,
            pendingEffectiveDate: nil,
            managementMode: nil,
            managementMessage: nil
        )
        : nil
    let entitlements = BackendBillingEntitlements(
        productCode: "kanban_tasker",
        accountId: "account-42",
        planCode: planCode,
        subscriptionStatus: isPersonal ? "active" : "inactive",
        features: features
    )
    return BillingOverview(
        plans: [],
        status: status,
        entitlements: entitlements,
        usageSummary: nil,
        storageUsage: nil,
        aiCredits: nil
    )
}

@MainActor
private func testCreditOverview(
    purchasedRemaining: Int,
    totalRemaining: Int
) -> BillingOverview {
    var overview = testBackendOverview(planCode: "personal_monthly")
    overview.aiCredits = BillingAiCredits(
        aiEnabled: true,
        monthlyIncludedAmount: 250,
        monthlyIncludedRemaining: 200,
        purchasedRemaining: purchasedRemaining,
        bonusRemaining: 0,
        otherRemaining: 0,
        used: 50,
        reserved: 0,
        totalRemaining: totalRemaining,
        refreshesAt: nil
    )
    return overview
}

private func testCreditProduct() -> BillingProduct {
    BillingProduct(
        id: "credits500",
        displayName: "500 Credits",
        description: "AI credit pack",
        displayPrice: "$4.99",
        periodLabel: "One-time",
        kind: .creditPack,
        creditAmount: 500
    )
}

private func testEntitlement(
    productId: String,
    planCode: String? = nil,
    pendingProductId: String? = nil,
    pendingPlanCode: String? = nil,
    pendingEffectiveDate: Date? = nil,
    provider: String? = "apple",
    expirationDate: Date? = Date(timeIntervalSinceNow: 3600),
    cancelAtPeriodEnd: Bool = false,
    revocationDate: Date? = nil,
    backendSubscriptionStatus: String? = nil
) -> BillingEntitlement {
        BillingEntitlement(
            entitlementId: "cloud_pro",
            productId: productId,
            planCode: planCode,
            provider: provider,
            pendingProductId: pendingProductId,
            pendingPlanCode: pendingPlanCode,
            pendingEffectiveDate: pendingEffectiveDate,
            transactionId: "100",
            originalTransactionId: "10",
            purchaseDate: Date(),
        expirationDate: expirationDate,
        cancelAtPeriodEnd: cancelAtPeriodEnd,
        revocationDate: revocationDate,
        signedJWS: "signed",
        backendSubscriptionStatus: backendSubscriptionStatus
    )
}

@MainActor
private func decodeBillingOverview(_ json: String) throws -> BillingOverview {
    let decoder = JSONDecoder()
    decoder.dateDecodingStrategy = .iso8601WithFallback
    return try decoder.decode(BillingOverview.self, from: Data(json.utf8))
}
