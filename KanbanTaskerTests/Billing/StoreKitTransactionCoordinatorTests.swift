import Foundation
import StoreKit
import Synchronization
import XCTest
@testable import KanbanTasker

@MainActor
final class StoreKitTransactionCoordinatorTests: XCTestCase {
    private let subscriptionProductId = "com.johnsontech.kanbantasker.personal.monthly"
    private let creditProductId = "com.johnsontech.kanbantasker.ai.credits.500"

    private func fixture(_ steps: [String], credit: Bool = false, current: Bool = true,
                         deployment: URL? = nil, configurationKey: String = UUID().uuidString, source: FakeStoreKitTransactionSource = .init(),
                         clock: ResolverTestClock = .init(),
                         wait: (@Sendable (TimeInterval) async throws -> Void)? = nil) async -> (StoreKitTransactionCoordinator, ResolutionFixture, StoreKitTransactionPayload, LockedCounter) {
        let finished = LockedCounter()
        let product = credit ? creditProductId : subscriptionProductId
        var p = makePayload(id: "period", productId: product, finished: finished)
        if !current { p.purchaseDate = Date().addingTimeInterval(-7200) }
        p.productType = credit ? "Consumable" : "Auto-Renewable Subscription"
        p.expiry = credit ? nil : Date().addingTimeInterval(current ? 3600 : -3600)
        p.purchased = true
        source.setCurrentEntitlements(current && !credit ? [p] : [])
        source.setUnfinished([p])
        let api = ResolutionFixture(steps, product: product, type: p.productType!, active: current)
        let c = StoreKitTransactionCoordinator(source: source, resolverTime: { clock.now },
                                                wait: wait ?? { clock.advance($0) })
        await c.configure(api: api, configurationKey: configurationKey, subscriptionProductIds: [subscriptionProductId],
                          creditProductIds: [creditProductId], deployment: deployment ?? URL(string: "https://" + UUID().uuidString + ".invalid")!)
        _ = await c.updateAuthentication(true)
        return (c, api, p, finished)
    }

    func testEmptyOrUnknownStartupProofsSkipContextButExplicitPurchaseStillGetsIt() async throws {
        let source = FakeStoreKitTransactionSource()
        let (c, api, _, finishes) = await fixture([], source: source)
        source.setCurrentEntitlements([])
        source.setUnfinished([])
        _ = await c.discoverAndReconcile()
        source.setUnfinished([makePayload(id: "unknown", productId: "different.product", finished: finishes)])
        _ = await c.discoverAndReconcile()
        XCTAssertTrue(api.calls.isEmpty)
        let (token, _) = try await c.purchaseSession()
        XCTAssertEqual(token, api.token)
        XCTAssertEqual(api.calls, ["context"])
        XCTAssertEqual(finishes.value, 0)
    }

    func testContextFailureStopsBacklogAndLeavesProofsRecoverable() async {
        let source = FakeStoreKitTransactionSource()
        let (c, api, p, finishes) = await fixture(["delivered"], source: source)
        let second = makePayload(id: "credit", productId: creditProductId, finished: finishes)
        source.setUnfinished([p, second])
        api.contextFailure = .requestFailed(429, "Slow down")
        let first = await c.discoverAndReconcile()
        XCTAssertNotNil(first.lastFailure)
        XCTAssertEqual(api.calls, ["context"])
        XCTAssertEqual(finishes.value, 0)
        api.contextFailure = nil
        source.setUnfinished([p])
        let retry = await c.discoverAndReconcile()
        XCTAssertEqual(retry.processedCount, 1)
        XCTAssertEqual(finishes.value, 1)
        XCTAssertEqual(api.calls, ["context", "context", "resolve"])
    }

    func testConcurrentDiscoveryAndPurchaseShareContext() async throws {
        let (c, api, _, finishes) = await fixture(["delivered"], credit: true)
        let gate = StoreKitEnumerationGate()
        api.contextGate = gate
        let discovery = Task { await c.discoverAndReconcile() }
        try await gate.waitForStart(timeout: .seconds(2))
        let purchase = Task { try await c.purchaseSession() }
        await gate.release()
        let (token, _) = try await purchase.value
        XCTAssertEqual(token, api.token)
        _ = await discovery.value
        XCTAssertEqual(api.calls, ["context", "resolve"])
        XCTAssertEqual(finishes.value, 1)
    }

    func testStartupBacklogFinishesEachConfirmedPeriodWithoutRefreshingWorkspaceForHistory() async {
        let source = FakeStoreKitTransactionSource()
        let api = ResolutionFixture([], product: subscriptionProductId, type: "Auto-Renewable Subscription", active: false)
        let finishes = (0..<11).map { _ in LockedCounter() }
        let proofs = finishes.enumerated().map { i, finished in
            var p = makePayload(id: "old-\(i)", originalId: "chain", productId: subscriptionProductId,
                                purchaseDate: Date().addingTimeInterval(-7200), finished: finished)
            p.productType = "Auto-Renewable Subscription"
            p.purchased = true
            p.expiry = Date().addingTimeInterval(-3600)
            return p
        }
        api.groupOutcomes = Dictionary(uniqueKeysWithValues: proofs.map { ($0.id, "expired_previously_delivered") })
        source.setUnfinished(proofs + proofs)
        let c = StoreKitTransactionCoordinator(source: source, wait: { _ in })
        await c.configure(api: api, configurationKey: UUID().uuidString, subscriptionProductIds: [subscriptionProductId],
                          creditProductIds: [], deployment: URL(string: "https://" + UUID().uuidString + ".invalid")!)
        _ = await c.updateAuthentication(true)
        let backlog = await c.discoverAndReconcile()
        XCTAssertEqual(backlog.processedCount, 11)
        XCTAssertNil(backlog.lastFailure)
        XCTAssertTrue(backlog.processed.compactMap(\.backgroundBillingUpdate).isEmpty)
        _ = await c.reconcilePending()
        XCTAssertEqual(api.calls.filter { $0 == "resolve" }.count, 11)
        XCTAssertEqual(finishes.map(\.value), Array(repeating: 1, count: 11))
        var mixed = backlog
        mixed.record(.purchaseAccountMismatch)
        XCTAssertEqual(mixed.failureRequiringActivationRecovery, .purchaseAccountMismatch)
    }

    func testRestoreDefersUnavailableHistoryWithoutSkippingCurrentAccessOrFinishingEarly() async throws {
        let gate = StoreKitEnumerationGate()
        let clock = ResolverTestClock()
        let source = FakeStoreKitTransactionSource()
        let (c, api, old, finished) = await fixture(["expired_previously_delivered"], current: false,
                                                  source: source, wait: { delay in
            clock.advance(delay)
            await gate.suspend()
        })
        let freshFinish = LockedCounter()
        var current = makePayload(id: "current", originalId: old.originalId, productId: old.productId, finished: freshFinish)
        current.productType = old.productType
        current.expiry = Date().addingTimeInterval(7200)
        current.purchased = true
        source.setCurrentEntitlements([current])
        source.setUnfinished([old, current, old])
        api.groupOutcomes = [old.id: "expired_previously_delivered", current.id: "delivered"]
        api.statusUnavailableFor = old.id
        let restore = Task { await c.retryActivation() }
        try await gate.waitForStart(timeout: .seconds(2))
        let result = await restore.value
        XCTAssertTrue(result.hasDeferredHistory)
        XCTAssertEqual(result.processed.map(\.transactionId), [current.id])
        XCTAssertEqual(freshFinish.value, 1)
        XCTAssertEqual(finished.value, 0)
        XCTAssertEqual(clock.intervals, [17])
        let second = await c.retryActivation()
        XCTAssertTrue(second.hasDeferredHistory)
        XCTAssertEqual(api.calls.filter { $0 == "resolve" }.count, 2)
        await gate.release()
        try await waitUntil { finished.value == 1 }
        _ = await c.reconcilePending()
        XCTAssertEqual(api.calls.filter { $0 == "resolve" }.count, 3)
        XCTAssertFalse(api.calls.contains("verify"))
        XCTAssertEqual(freshFinish.value, 1)
        XCTAssertEqual(finished.value, 1)
    }

    func testRestoreJoinsDelayedStartupWithoutInheritingItsSleepOrCrossingSignOut() async throws {
        for signOut in [false, true] {
            let gate = StoreKitEnumerationGate()
            let (c, api, p, finished) = await fixture(["expired_previously_delivered"], current: false,
                                                      wait: { _ in await gate.suspend() })
            api.statusUnavailableFor = p.id
            let background = Task { await c.reconcilePending() }
            try await gate.waitForStart(timeout: .seconds(2))
            let restore = await c.retryActivation()
            XCTAssertTrue(restore.hasDeferredHistory)
            XCTAssertEqual(finished.value, 0)
            XCTAssertEqual(api.calls.filter { $0 == "resolve" }.count, 1)
            if signOut {
                _ = await c.updateAuthentication(false)
                _ = await c.updateAuthentication(true)
            }
            await gate.release()
            _ = await background.value
            XCTAssertEqual(finished.value, signOut ? 0 : 1)
            XCTAssertEqual(api.calls.filter { $0 == "resolve" }.count, signOut ? 1 : 2)
        }
    }

    func testDeferredHistoryRetainsBoundedRetriesAndDoesNotClaimOrLoseFailedPurchase() async throws {
        let clock = ResolverTestClock()
        let (c, api, _, finished) = await fixture(["expired_previously_delivered"], current: false, clock: clock)
        api.resolveDelays = Array(repeating: .init(seconds: 5, commandRejectedBeforeProcessing: false,
                                                  isStatusReadUnavailable: true), count: 4)
        var events = await c.events().makeAsyncIterator()
        let restored = await c.retryActivation()
        XCTAssertTrue(restored.hasDeferredHistory)
        let failure = await events.next()
        XCTAssertEqual(failure, .processingFailed(.resolution(.retryLater)))
        XCTAssertEqual(clock.intervals, [5, 10, 20])
        XCTAssertEqual(api.calls.filter { $0 == "resolve" }.count, 4)
        XCTAssertEqual(finished.value, 0)
        let retried = await c.retryActivation()
        XCTAssertFalse(retried.hasDeferredHistory)
        XCTAssertEqual(retried.processedCount, 1)
        XCTAssertEqual(finished.value, 1)
    }

    func testRestoreDoesNotDeferCurrentSubscriptionConsumableRateLimitOrPendingWrite() async {
        for scenario in ["current", "credit", "limited", "write"] {
            let clock = ResolverTestClock()
            let (c, api, _, finished) = await fixture(scenario == "write" ? ["verify_required", "delivered"] : ["delivered"],
                                                     credit: scenario == "credit", current: scenario == "current", clock: clock)
            if scenario == "write" {
                api.delayAfterVerify = true
            } else {
                api.resolveDelays = [.init(seconds: 12, commandRejectedBeforeProcessing: scenario == "limited",
                                           isResolverRateLimit: scenario == "limited", isStatusReadUnavailable: scenario != "limited")]
            }
            let restored = await c.retryActivation()
            XCTAssertFalse(restored.hasDeferredHistory, scenario)
            XCTAssertEqual(clock.intervals, [12], scenario)
            XCTAssertEqual(finished.value, 1, scenario)
            XCTAssertEqual(api.calls.filter { $0 == "verify" }.count, scenario == "write" ? 1 : 0)
        }
    }

    func testDetachedRestoreCannotIssueANewWriteAndKeepsOwnershipGuidance() async {
        for outcome in ["verify_required", "different_owner"] {
            let (c, api, p, finished) = await fixture([outcome], current: false)
            api.statusUnavailableFor = p.id
            var events = await c.events().makeAsyncIterator()
            let result = await c.retryActivation()
            XCTAssertTrue(result.hasDeferredHistory)
            let changed = await events.next()
            XCTAssertEqual(changed, .subscriptionDeliveryChanged)
            let failure = await events.next()
            XCTAssertEqual(failure, .processingFailed(.resolution(outcome == "verify_required" ? .pending : .differentOwner)))
            XCTAssertEqual(api.calls, ["context", "resolve", "resolve"])
            XCTAssertEqual(finished.value, 0)
        }
    }

    func testRestoreBoundsRetryWorkForMultipleDelayedPeriods() async throws {
        let source = FakeStoreKitTransactionSource()
        let gate = StoreKitEnumerationGate()
        let (c, api, p, finished) = await fixture(["expired_previously_delivered"], current: false, source: source,
                                                  wait: { _ in try await gate.suspendOnce() })
        var other = p
        other.id = "second"
        other.signedTransactionInfo = "signed-second"
        source.setUnfinished([p, other])
        api.groupOutcomes = [p.id: "expired_previously_delivered", other.id: "expired_previously_delivered"]
        api.resolveDelays = Array(repeating: .init(seconds: 5, commandRejectedBeforeProcessing: false,
                                                  isStatusReadUnavailable: true), count: 2)
        let check = Task { await c.retryActivation() }
        try await gate.waitForStart(timeout: .seconds(2))
        let first = await check.value
        XCTAssertTrue(first.hasDeferredHistory)
        XCTAssertEqual(first.lastFailure, .resolution(.retryLater))
        XCTAssertEqual(api.calls, ["context", "resolve", "resolve"])
        XCTAssertEqual(finished.value, 0)
        await gate.release()
        try await waitUntil { finished.value == 1 }
        let retry = await c.retryActivation()
        XCTAssertEqual(retry.processed.map(\.transactionId), [other.id])
        XCTAssertEqual(finished.value, 2)
    }

    func testOnlyResolver429DelaysNextUnfinishedProofAfterPollExhaustion() async {
        for limited in [true, false] {
            let source = FakeStoreKitTransactionSource()
            let clock = ResolverTestClock()
            let (c, api, first, finished) = await fixture(["delivered"], current: false, source: source, clock: clock)
            var second = first
            second.id = "second"
            second.signedTransactionInfo = "signed-second"
            source.setUnfinished([first, second])
            api.groupOutcomes = [first.id: "expired_previously_delivered", second.id: "expired_previously_delivered"]
            api.resolveDelays = Array(repeating: .init(seconds: 9, commandRejectedBeforeProcessing: true,
                                                      isResolverRateLimit: limited), count: 4)
            let result = await c.reconcilePending()
            XCTAssertEqual(clock.intervals, limited ? [9, 10, 20, 9] : [9, 10, 20])
            XCTAssertEqual(result.processed.map(\.transactionId), [second.id])
            XCTAssertEqual(result.lastFailure, .resolution(.retryLater))
            XCTAssertEqual(finished.value, 1)
            let retry = await c.reconcilePending()
            XCTAssertEqual(retry.processed.map(\.transactionId), [first.id])
            XCTAssertEqual(finished.value, 2)
            XCTAssertEqual(api.calls, ["context"] + Array(repeating: "resolve", count: 6))
        }
    }

    func testConcurrentProofWaitsOnlyForRemainingResolverCooldown() async throws {
        let clock = ResolverTestClock()
        let gate = StoreKitEnumerationGate()
        let (c, api, first, finished) = await fixture(["delivered"], clock: clock, wait: { seconds in
            if seconds == 17 { try await gate.suspendOnce() }
            else { clock.advance(seconds) }
        })
        var second = first
        second.id = "second"
        second.signedTransactionInfo = "signed-second"
        api.groupOutcomes = [first.id: "delivered", second.id: "delivered"]
        api.resolveDelays = [.init(seconds: 17, commandRejectedBeforeProcessing: true, isResolverRateLimit: true)]
        let suspended = Task { try await c.processDirect(first) }
        try await gate.waitForStart(timeout: .seconds(2))
        clock.advance(3)
        let other = try? await c.processDirect(second)
        XCTAssertEqual(other?.transactionId, second.id)
        XCTAssertEqual(clock.intervals, [3, 14])
        XCTAssertEqual(finished.value, 1)
        await gate.release()
        let resumed = try await suspended.value
        XCTAssertEqual(resumed.transactionId, first.id)
        XCTAssertEqual(finished.value, 2)
        XCTAssertEqual(api.calls, ["context", "resolve", "resolve", "resolve"])
    }

    func testOverlappingResolverLimitsKeepTheLaterDeadlineRegardlessOfResponseOrder() async throws {
        for lateResponse in [65.0, 90.0] {
            let clock = ResolverTestClock()
            let gate = StoreKitEnumerationGate()
            let (c, api, first, finished) = await fixture(["delivered"], clock: clock)
            var second = first
            second.id = "second"
            second.signedTransactionInfo = "signed-second"
            api.groupOutcomes = [first.id: "delivered", second.id: "delivered"]
            api.resolveGate = gate
            let delayed = Task { try? await c.processDirect(first) }
            try await gate.waitForStart(timeout: .seconds(2))
            api.resolveGate = nil
            api.resolveDelays = [80, lateResponse].map {
                .init(seconds: $0, commandRejectedBeforeProcessing: true, isResolverRateLimit: true)
            }
            _ = try? await c.processDirect(second)
            clock.advance(3)
            await gate.release()
            let stale = await delayed.value
            XCTAssertNil(stale)
            XCTAssertEqual(finished.value, 0)
            clock.advance(37)
            _ = try await c.processDirect(second)
            XCTAssertEqual(clock.intervals, [3, 37, lateResponse == 65 ? 40 : 53])
            XCTAssertEqual(api.calls, ["context", "resolve", "resolve", "resolve"])
            XCTAssertEqual(finished.value, 1)
        }
    }

    func testResolverCooldownAndSleepingProofDoNotCrossLoginBoundary() async throws {
        let clock = ResolverTestClock()
        let gate = StoreKitEnumerationGate()
        let (c, api, p, finished) = await fixture(["delivered"], clock: clock, wait: { _ in
            try await gate.suspendOnce()
        })
        api.resolveDelays = [.init(seconds: 61, commandRejectedBeforeProcessing: true, isResolverRateLimit: true)]
        for _ in 0..<2 {
            do { _ = try await c.processDirect(p); XCTFail("Cannot retry before the long deadline") }
            catch { XCTAssertEqual(error as? BillingServiceError, .resolution(.retryLater)) }
        }
        XCTAssertEqual(api.calls, ["context", "resolve"])
        clock.advance(1)
        let old = Task { try? await c.processDirect(p) }
        try await gate.waitForStart(timeout: .seconds(2))
        _ = await c.updateAuthentication(false)
        _ = await c.updateAuthentication(true)
        await gate.release()
        let stale = await old.value
        XCTAssertNil(stale)
        XCTAssertEqual(finished.value, 0)
        _ = try await c.processDirect(p)
        XCTAssertEqual(api.calls, ["context", "resolve", "context", "resolve"])
        XCTAssertEqual(finished.value, 1)
    }

    func testHistoricalReceiptAfterVerificationStillReconcilesCurrentBilling() async throws {
        let (c, api, proof, finished) = await fixture(["verify_required", "expired_previously_delivered"], current: false)
        let result = try await c.processDirect(proof)
        XCTAssertEqual(api.calls, ["context", "resolve", "verify", "resolve"])
        XCTAssertNotNil(result.backgroundBillingUpdate)
        XCTAssertEqual(finished.value, 1)
    }

    func testDeletedOwnerAckCoalescesUpdateAndButtonAndLeavesOtherPeriodUnfinished() async throws {
        let source = FakeStoreKitTransactionSource()
        let disposition = "historical_delivery_acknowledged"
        let (c, api, p, finished) = await fixture([disposition], current: false, source: source)
        let otherFinished = LockedCounter()
        var other = makePayload(id: "unserved", originalId: p.originalId, productId: p.productId, purchaseDate: p.purchaseDate, finished: otherFinished)
        other.purchased = true
        other.expiry = p.expiry
        other.productType = p.productType
        api.groupOutcomes = [p.id: disposition, other.id: "expired_delivery_unconfirmed"]
        source.setUnfinished([p, other, p])
        let gate = StoreKitEnumerationGate()
        api.resolveGate = gate
        source.sendUpdate(p)
        await gate.waitForStart()
        let tap = Task { await c.retryActivation() }
        let deadline = ContinuousClock.now.advanced(by: .seconds(3))
        while source.snapshot().unfinishedCallCount == 0, ContinuousClock.now < deadline { await Task.yield() }
        await gate.release()
        let result = await tap.value
        let completion = try await c.processDirect(p)
        XCTAssertTrue(completion.finishedForDeletedOwner)
        XCTAssertNil(completion.response)
        XCTAssertNil(completion.deliveryProofKey)
        XCTAssertNil(completion.backgroundBillingUpdate)
        XCTAssertNotNil(result.failureRequiringActivationRecovery)
        XCTAssertEqual(api.calls.filter { $0 != "context" }, ["resolve", "resolve"])
        XCTAssertEqual(finished.value, 1)
        XCTAssertEqual(otherFinished.value, 0)
    }

    func testUnverifiedStoreKitValueCannotEnterResolutionOrFinish() throws {
        let result: VerificationResult<String> = .unverified("untrusted", .invalidSignature)
        XCTAssertThrowsError(try StoreKitTransactionPayload.verifiedValue(result)) { error in
            XCTAssertEqual(error as? BillingServiceError, .unverifiedTransaction)
        }
        XCTAssertEqual(try StoreKitTransactionPayload.verifiedValue(.verified("trusted")), "trusted")
    }

    func testSandboxDeclineCannotFinishOnAnotherDeployment() async {
        let source = FakeStoreKitTransactionSource(confirmsDeclinedSandboxTests: true)
        let (c, api, initial, finished) = await fixture(["sandbox_test_declined"], current: false, source: source)
        var p = initial
        #if DEBUG && STAGING && !BOARDS_COMMUNITY
        p.appAccountToken = api.token
        #endif
        _ = try? await c.processDirect(p)
        XCTAssertEqual(finished.value, 0)
        XCTAssertEqual(api.calls, ["context", "resolve"])
    }

    #if DEBUG && STAGING && !BOARDS_COMMUNITY
    private func stagingDeployment() throws -> URL {
        let bundled = try XCTUnwrap(Bundle.main.object(forInfoDictionaryKey: "API_BASE_URL") as? String)
        return try XCTUnwrap(URL(string: bundled))
    }

    func testStagingSubscriptionPreflightNeverReusesPermissionOrAdmitsAnotherAccount() async throws {
        let url = try stagingDeployment()
        let (c, api, _, _) = await fixture([], deployment: url, configurationKey: "bound")
        func check() async throws -> UUID {
            let (token, _) = try await c.stagingSubscriptionSession(productID: subscriptionProductId,
                                                                    configurationKey: "bound", deployment: url)
            return token
        }
        let allowed = ApplePurchaseContextResponse(appAccountToken: api.token, resolutionVersion: 1, accountScope: "42",
                                                   recoveryEnvironments: ["sandbox"], sandboxSubscriptionProducts: [subscriptionProductId])
        api.overrideContext = allowed
        let first = try await check()
        XCTAssertEqual(first, api.token)
        XCTAssertEqual(api.calls, ["context"])
        for defect in ["missing", "empty", "anotherSKU", "account", "token", "environment", "version"] {
            var changed = allowed
            switch defect {
            case "missing": changed.sandboxSubscriptionProducts = nil
            case "empty": changed.sandboxSubscriptionProducts = []
            case "anotherSKU": changed.sandboxSubscriptionProducts = [creditProductId]
            case "account": changed.accountScope = "other"
            case "token": changed.appAccountToken = UUID()
            case "environment": changed.recoveryEnvironments = ["production", "sandbox"]
            default: changed.resolutionVersion = nil
            }
            api.overrideContext = changed
            do {
                _ = try await check()
                XCTFail("Accepted \(defect)")
            } catch { XCTAssertTrue(error.localizedDescription.contains("Sandbox checkout"), defect) }
        }
        XCTAssertEqual(api.calls.count, 8)
        let (packToken, _) = try await c.purchaseSession()
        XCTAssertEqual(packToken, first)
        XCTAssertEqual(api.calls.count, 8)
        api.overrideContext = allowed
        let second = try await check()
        XCTAssertEqual(second, first)
        XCTAssertEqual(api.calls.count, 9)
        let gate = StoreKitEnumerationGate()
        api.contextGate = gate
        let request = Task { try? await check() }
        try await gate.waitForStart(timeout: .seconds(2))
        _ = await c.updateAuthentication(false)
        _ = await c.updateAuthentication(true)
        await gate.release()
        let stale = await request.value
        XCTAssertNil(stale)
    }

    func testStagingDeclinesNeedExplicitConsentAndExactExpiredSandboxProof() async throws {
        let url = try stagingDeployment()
        for defect in ["optOut", "unconfirmed", "id", "version", "allow", "account", "environment", "product", "type", "state", "active",
                       "credit", "shared", "revoked", "upgraded", "noExpiry", "future", "token", "noToken", "production"] {
            let source = FakeStoreKitTransactionSource(confirmsDeclinedSandboxTests: defect != "optOut")
            let disposition = defect == "unconfirmed" ? "expired_delivery_unconfirmed" : "sandbox_test_declined"
            let (c, api, initial, finished) = await fixture([disposition], credit: defect == "credit",
                                                           current: false, deployment: url, source: source)
            api.defect = defect
            var p = initial
            p.appAccountToken = api.token
            switch defect {
            case "shared": p.purchased = false
            case "revoked": p.revoked = true
            case "upgraded": p.upgraded = true
            case "noExpiry": p.expiry = nil
            case "future": p.expiry = Date().addingTimeInterval(60)
            case "token": p.appAccountToken = UUID()
            case "noToken": p.appAccountToken = nil
            case "production": p.environment = .production
            default: break
            }
            let result = try? await c.processDirect(p)
            XCTAssertNil(result, defect)
            XCTAssertEqual(finished.value, 0, defect)
            XCTAssertEqual(api.calls, ["context", "resolve"], defect)
            if defect == "optOut" || defect == "unconfirmed" {
                let pending = await c.hasUnconfirmedSubscriptionDelivery
                XCTAssertTrue(pending, defect)
            }
        }
    }

    func testStagingDeclinedBacklogObservesCooldownWithoutGrantingBenefitsOrFinishingTwice() async throws {
        let source = FakeStoreKitTransactionSource(confirmsDeclinedSandboxTests: true)
        let clock = ResolverTestClock()
        let url = try stagingDeployment()
        let (c, api, old, finished) = await fixture([], current: false, deployment: url, configurationKey: "bound",
                                                  source: source, clock: clock)
        let records = (0..<12).map { index in
            var p = old
            p.id = "old-\(index)"
            p.signedTransactionInfo = "signed-" + p.id
            p.appAccountToken = api.token
            p.purchaseDate = old.purchaseDate.addingTimeInterval(Double(index) * 300)
            p.expiry = p.purchaseDate.addingTimeInterval(300)
            return p
        }
        source.setUnfinished(records + records)
        api.groupOutcomes = Dictionary(uniqueKeysWithValues: records.map { ($0.id, "sandbox_test_declined") })
        api.rateLimitAtResolution = 11
        let result = await c.reconcilePending()
        XCTAssertEqual(result.processedCount, 12)
        XCTAssertNil(result.lastFailure)
        XCTAssertEqual(clock.intervals, [35])
        XCTAssertEqual(api.calls.filter { $0 == "resolve" }.count, 13)
        XCTAssertTrue(result.processed.allSatisfy { $0.finishedWithoutGrant && !$0.finishedForDeletedOwner &&
            $0.deliveryProofKey == nil && $0.response == nil && $0.backgroundBillingUpdate == nil })
        XCTAssertEqual(finished.value, 12)
        var revised = records[0]
        revised.signedTransactionInfo = "signed-reissued"
        api.groupOutcomes["reissued"] = "sandbox_test_declined"
        api.overrideID = revised.id
        _ = try await c.processDirect(revised)
        let retry = await c.retryActivation()
        XCTAssertEqual(retry.processedCount, 0)
        XCTAssertEqual(finished.value, 12)
        XCTAssertFalse(api.calls.contains("verify"))
        let notice = await c.hasUnconfirmedSubscriptionDelivery
        XCTAssertFalse(notice)
        api.overrideContext = .init(appAccountToken: api.token, resolutionVersion: 1, accountScope: "42",
                                    recoveryEnvironments: ["sandbox"], sandboxSubscriptionProducts: [subscriptionProductId])
        let (token, _) = try await c.stagingSubscriptionSession(productID: subscriptionProductId,
                                                                configurationKey: "bound", deployment: url)
        XCTAssertEqual(token, api.token)
        XCTAssertEqual(finished.value, 12)
    }
    #endif

    func testDeletedOwnerAckRejectsMismatchedResponseAndIneligibleLocalProof() async {
        for defect in ["id", "version", "allow", "account", "environment", "product", "type", "state", "active", "unknown",
                       "credit", "shared", "revoked", "upgraded", "noExpiry", "future"] {
            let (c, api, initial, counter) = await fixture(["historical_delivery_acknowledged"], credit: defect == "credit", current: false)
            api.defect = defect
            var p = initial
            if defect == "shared" { p.purchased = false }
            if defect == "revoked" { p.revoked = true }
            if defect == "upgraded" { p.upgraded = true }
            if defect == "noExpiry" { p.expiry = nil }
            if defect == "future" { p.expiry = Date().addingTimeInterval(60) }
            _ = try? await c.processDirect(p)
            XCTAssertEqual(counter.value, 0, defect)
            XCTAssertEqual(api.calls, ["context", "resolve"], defect)
        }
    }

    func testDeletedOwnerAckIsDiscardedAfterDeploymentOrLoginChanges() async {
        for changeDeployment in [false, true] {
            let (c, api, p, counter) = await fixture(["historical_delivery_acknowledged"], current: false)
            let gate = StoreKitEnumerationGate()
            api.resolveGate = gate
            let task = Task { try? await c.processDirect(p) }
            await gate.waitForStart()
            if changeDeployment {
                await c.configure(api: api, configurationKey: "other", subscriptionProductIds: [p.productId],
                                  creditProductIds: [], deployment: URL(string: "https://other.invalid")!)
            } else {
                _ = await c.updateAuthentication(false)
            }
            _ = await c.updateAuthentication(true)
            await gate.release()
            let old = await task.value
            XCTAssertNil(old)
            XCTAssertEqual(counter.value, 0)
        }
    }

    func testHistoricalFinishRechecksAfterNetworkFailureAndRelaunch() async throws {
        let environment = URL(string: "https://" + UUID().uuidString + ".invalid")!
        let (first, api, old, before) = await fixture(["historical_delivery_acknowledged"], current: false, deployment: environment)
        api.readUnavailable = true
        _ = try? await first.processDirect(old)
        XCTAssertEqual(before.value, 0)
        XCTAssertFalse(api.calls.contains("verify"))
        let (relaunched, next, _, after) = await fixture(["historical_delivery_acknowledged"], current: false, deployment: environment)
        let recheck = await relaunched.retryActivation()
        XCTAssertEqual(recheck.processed.filter(\.finishedForDeletedOwner).count, 1)
        XCTAssertEqual(after.value, 1)
        XCTAssertEqual(next.calls, ["context", "resolve"])
    }

    func testDifferentSignedProofForSameHistoricalTransactionRequiresNewDecisionButOnlyOneFinish() async throws {
        let (c, api, p, counter) = await fixture(["historical_delivery_acknowledged"], current: false)
        var revised = p
        revised.signedTransactionInfo = "signed-reissued"
        api.groupOutcomes = [p.id: "historical_delivery_acknowledged", "reissued": "historical_delivery_acknowledged"]
        api.overrideID = p.id
        _ = try await c.processDirect(p)
        _ = try await c.processDirect(revised)
        XCTAssertEqual(api.calls, ["context", "resolve", "resolve"])
        XCTAssertEqual(counter.value, 1)
    }

    func testV1VerifyAcknowledgementRequiresReadAfterCommand() async throws {
        let (c, api, p, finished) = await fixture(["verify_required", "delivered"])
        let result = try await c.processDirect(p)
        XCTAssertEqual(result.exactDisposition, "delivered")
        XCTAssertEqual(api.calls, ["context", "resolve", "verify", "resolve"])
        XCTAssertEqual(finished.value, 1)
        _ = await c.reconcilePending()
        XCTAssertEqual(api.calls.count, 4)
    }

    func testV1VerifySuccessOrTimeoutWithoutDeliveryCannotFinishOrResend() async {
        for ambiguous in [false, true] {
            let (c, api, p, finished) = await fixture(["verify_required"])
            api.ambiguous = ambiguous
            _ = try? await c.processDirect(p)
            _ = await c.reconcilePending()
            XCTAssertEqual(api.calls.filter { $0 == "verify" }.count, 1)
            XCTAssertEqual(finished.value, 0)
        }
    }

    func testV1AcknowledgementCannotCrossTransactionAccountEnvironmentTypeProductOrVersion() async {
        for defect in ["id", "account", "environment", "type", "product", "version", "allow", "state", "unknown"] {
            let (c, api, p, finished) = await fixture(["delivered"])
            api.defect = defect
            _ = try? await c.processDirect(p)
            XCTAssertEqual(finished.value, 0, defect)
            XCTAssertEqual(api.calls, ["context", "resolve"], defect)
        }
    }

    func testVerifyRejectedBeforeProcessingCanRetryButAmbiguousDelayStaysFenced() async {
        for rejected in [true, false] {
            let deployment = URL(string: "https://" + UUID().uuidString + ".invalid")!
            let (first, api, p, finished) = await fixture(["verify_required"], deployment: deployment)
            api.verifyDelay = .init(seconds: 61, commandRejectedBeforeProcessing: rejected)
            _ = try? await first.processDirect(p)
            XCTAssertEqual(finished.value, 0)
            let (next, api2, same, completed) = await fixture(["verify_required", "delivered"], deployment: deployment)
            _ = try? await next.processDirect(same)
            XCTAssertEqual(api2.calls.filter { $0 == "verify" }.count, rejected ? 1 : 0)
            XCTAssertEqual(completed.value, 1)
        }
    }

    func testConfirmedLinkOverlappingBackgroundReadSubmitsOnce() async throws {
        let (c, api, _, finished) = await fixture(["recovery_required"])
        let first = await c.reconcilePending()
        guard case .resolution(.offer(let ticket)) = first.lastFailure else { return XCTFail("Expected offer") }
        let gate = StoreKitEnumerationGate()
        api.resolveGate = gate
        api.steps = ["recovery_required", "recovery_required", "delivered"]
        let background = Task { await c.reconcilePending() }
        await gate.waitForStart()
        let confirmation = Task { try await c.recoverConfirmed(ticket) }
        let deadline = ContinuousClock.now.advanced(by: .seconds(3))
        while await !c.isLinkingSubscription, ContinuousClock.now < deadline { await Task.yield() }
        let overlapping = await c.isLinkingSubscription
        XCTAssertTrue(overlapping, "Confirmation must overlap the suspended resolver")
        await gate.release()
        _ = await background.value
        try await confirmation.value
        XCTAssertEqual(api.calls.filter { $0 == "recover" }.count, 1)
        XCTAssertEqual(finished.value, 1)
    }

    func testV1RelaunchAfterAmbiguousVerifyPollsWithoutReplayingWrite() async {
        let deployment = URL(string: "https://" + UUID().uuidString + ".invalid")!
        let (first, api, p, _) = await fixture(["verify_required"], deployment: deployment)
        api.ambiguous = true
        _ = try? await first.processDirect(p)
        let (relaunched, next, same, finished) = await fixture(["verify_required"], deployment: deployment)
        _ = await relaunched.discoverAndReconcile()
        XCTAssertFalse(next.calls.contains("verify"))
        XCTAssertEqual(finished.value, 0)
        next.steps = ["delivered"]
        _ = try? await relaunched.processDirect(same)
        XCTAssertEqual(finished.value, 1)
        XCTAssertFalse(next.calls.contains("verify"))
    }

    func testDirectEarlierPeriodDoesNotRequirePriorObservationOrAnExpiredChain() async {
        for chainIsActive in [false, true] {
            let (c, api, p, finished) = await fixture(["expired_delivery_unconfirmed"], current: false)
            if chainIsActive { api.defect = "active" }
            for _ in 0..<2 {
                do { _ = try await c.processDirect(p); XCTFail("No new period was delivered") }
                catch { XCTAssertEqual(error as? BillingServiceError, .resolution(.earlier)) }
            }
            let expected: AppleResolutionIssue.EndedReason = chainIsActive
                ? .unconfirmedDelivery : .unconfirmedDeliveryOnExpiredChain
            let background = await c.discoverAndReconcile()
            let restore = await c.retryActivation()
            for check in [background, restore] {
                guard case .resolution(.endedPeriod(let period, let reason)) = check.lastFailure else {
                    return XCTFail("Only the direct purchase should use the earlier-period message")
                }
                XCTAssertEqual(period.transaction, p.id)
                XCTAssertEqual(reason, expected)
                XCTAssertEqual(check.processedCount, 0)
            }
            XCTAssertTrue(api.calls.allSatisfy { ["context", "resolve"].contains($0) })
            XCTAssertEqual(finished.value, 0)
            let unresolved = await c.hasUnconfirmedSubscriptionDelivery
            XCTAssertTrue(unresolved)
        }
    }

    func testDirectPeriodEndingDuringPurchaseKeepsItsUnconfirmedDeliveryNotice() async {
        let (c, api, p, finished) = await fixture(["expired_delivery_unconfirmed"], current: false)
        do {
            _ = try await c.processDirect(p, purchaseStartedAt: p.purchaseDate)
            XCTFail("No confirmed delivery")
        } catch {
            guard case BillingServiceError.resolution(.endedPeriod(let period, .unconfirmedDeliveryOnExpiredChain)) = error else {
                return XCTFail("A period that ended during the attempt is not an earlier purchase")
            }
            XCTAssertEqual(period.transaction, p.id)
        }
        XCTAssertEqual(api.calls, ["context", "resolve"])
        XCTAssertEqual(finished.value, 0)
    }

    func testDirectEarlierMessageRequiresExpiredPeriodAndDoesNotReplaceOwnershipOrRecovery() async {
        for (disposition, current, expected) in [
            ("expired_delivery_unconfirmed", true, AppleResolutionIssue.unsupported),
            ("ownership_unknown", false, .unknownOwner), ("different_owner", false, .differentOwner),
            ("recovery_review_required", false, .review), ("revoked", false, .revoked),
            ("unknown", false, .unsupported)
        ] {
            let (c, api, p, finished) = await fixture([disposition], current: current)
            do { _ = try await c.processDirect(p); XCTFail(disposition) }
            catch { XCTAssertEqual(error as? BillingServiceError, .resolution(expected), disposition) }
            XCTAssertEqual(api.calls, ["context", "resolve"])
            XCTAssertEqual(finished.value, 0)
        }
        let (c, api, p, finished) = await fixture(["missed_purchase_available"], current: false)
        do { _ = try await c.processDirect(p); XCTFail("A missed purchase requires confirmation") }
        catch {
            guard case BillingServiceError.resolution(.offer(let offer)) = error else {
                return XCTFail("Expected the missed purchase offer")
            }
            XCTAssertTrue(offer.isMissedPurchase)
        }
        XCTAssertEqual(api.calls, ["context", "resolve"])
        XCTAssertEqual(finished.value, 0)
    }

    func testFreshPaidPeriodAlongsideExpiredRenewalDoesNotRepeatVerificationAfterColdLaunch() async throws {
        let source = FakeStoreKitTransactionSource()
        let deployment = URL(string: "https://" + UUID().uuidString + ".invalid")!
        let (first, api, initial, oldFinishes) = await fixture(["expired_delivery_unconfirmed"], current: false,
                                                             deployment: deployment, source: source)
        var old = initial
        old.originalId = "chain"
        source.setUnfinished([old])
        let before = await first.discoverAndReconcile()
        XCTAssertTrue(before.processed.isEmpty)
        guard case .resolution(.endedPeriod(_, .unconfirmedDeliveryOnExpiredChain)) = before.lastFailure else {
            return XCTFail("Expected an unresolved expired period on launch")
        }
        let started = Date()
        let finishes = LockedCounter()
        var fresh = makePayload(id: "paid", originalId: old.originalId, productId: old.productId, finished: finishes)
        fresh.purchased = true
        fresh.productType = old.productType
        fresh.expiry = started.addingTimeInterval(3600)
        api.defect = "active"
        api.expectedProof = fresh.signedTransactionInfo
        api.returnedID = fresh.id
        api.steps = ["verify_required", "delivered"]
        let purchased = try await first.processDirect(fresh, purchaseStartedAt: started)
        XCTAssertEqual(purchased.exactDisposition, "delivered")
        let key = try XCTUnwrap(purchased.deliveryProofKey)
        let repeated = try await first.processDirect(fresh, purchaseStartedAt: started)
        XCTAssertEqual(repeated.deliveryProofKey, key)
        XCTAssertEqual(finishes.value, 1)
        XCTAssertEqual(oldFinishes.value, 0)
        XCTAssertEqual(api.verifiedProofs, [fresh.signedTransactionInfo])
        await first.clearConfiguration()

        // The paid proof remains a current entitlement but only the old proof
        // is unfinished. A new coordinator must ask for its own delivery receipt.
        let restartedSource = FakeStoreKitTransactionSource()
        restartedSource.setCurrentEntitlements([fresh])
        restartedSource.setUnfinished([old])
        api.groupOutcomes = [old.id: "expired_delivery_unconfirmed", fresh.id: "delivered"]
        let restarted = StoreKitTransactionCoordinator(source: restartedSource, wait: { _ in })
        await restarted.configure(api: api, configurationKey: UUID().uuidString,
                                  subscriptionProductIds: [old.productId], creditProductIds: [], deployment: deployment)
        _ = await restarted.updateAuthentication(true)
        let resumed = await restarted.discoverAndReconcile()
        XCTAssertEqual(resumed.processed.map(\.transactionId), [fresh.id])
        XCTAssertEqual(resumed.processed.compactMap(\.deliveryProofKey), [key])
        // Re-reading a current entitlement may acknowledge the same receipt
        // in a new process. It must never repeat the purchase or grant it twice.
        let acknowledgments = finishes.value
        XCTAssertLessThanOrEqual(acknowledgments, 2)
        let second = await restarted.discoverAndReconcile()
        XCTAssertTrue(second.processed.isEmpty)
        XCTAssertEqual(api.verifiedProofs, [fresh.signedTransactionInfo])
        XCTAssertTrue(api.calls.allSatisfy { ["context", "resolve", "verify"].contains($0) })
        XCTAssertEqual(oldFinishes.value, 0)
        XCTAssertEqual(finishes.value, acknowledgments)
        let outstanding = await restarted.hasUnconfirmedSubscriptionDelivery
        XCTAssertTrue(outstanding)
        await restarted.clearConfiguration()
    }

    func testUnconfirmedPeriodNeedsAnExplicitMissedPurchaseClaimAndItsOwnReceipt() async throws {
        let (c, api, proof, finished) = await fixture(["expired_delivery_unconfirmed"], current: false)
        let startup = await c.discoverAndReconcile()
        XCTAssertTrue(startup.processed.isEmpty)
        let unresolved = await c.hasUnconfirmedSubscriptionDelivery
        XCTAssertTrue(unresolved)
        api.steps = ["missed_purchase_available"]
        let offer = await c.retryActivation()
        guard case .resolution(.offer(let ticket)) = offer.lastFailure, ticket.isMissedPurchase else {
            return XCTFail("An eligible missed purchase needs explicit confirmation")
        }
        XCTAssertEqual(ticket.period.transaction, proof.id)
        _ = await c.discoverAndReconcile()
        XCTAssertTrue(api.calls.allSatisfy { ["context", "resolve"].contains($0) })
        XCTAssertEqual(finished.value, 0)
        api.steps = ["missed_purchase_available", "expired_previously_delivered"]
        try await c.recoverConfirmed(ticket)
        let cleared = await c.hasUnconfirmedSubscriptionDelivery
        XCTAssertFalse(cleared)
        XCTAssertEqual(finished.value, 1)
        _ = await c.retryActivation()
        XCTAssertEqual(api.calls.filter { $0 == "apply" }.count, 1)
        XCTAssertFalse(api.calls.contains("recover"))
        XCTAssertTrue(api.verifiedProofs.isEmpty)
        XCTAssertEqual(finished.value, 1)
    }

    func testV1ExpiredReplayDoesNotGrantANewPeriod() async {
        let (c, api, p, finished) = await fixture(["expired_delivery_unconfirmed"], current: false)
        let result = await c.reconcilePending()
        guard case .resolution(.endedPeriod(let period, .unconfirmedDeliveryOnExpiredChain)) = result.lastFailure else {
            return XCTFail("Expected an unresolved, exact expired period")
        }
        XCTAssertEqual(period.transaction, p.id)
        do { _ = try await c.processDirect(p); XCTFail("Not delivered") }
        catch { XCTAssertEqual(error as? BillingServiceError, .resolution(.earlier)) }
        XCTAssertFalse(api.calls.contains("verify"))
        XCTAssertEqual(finished.value, 0)
        api.steps = ["expired_previously_delivered"]
        let acknowledged = try? await c.processDirect(p)
        XCTAssertEqual(acknowledged?.exactDisposition, "expired_previously_delivered")
        XCTAssertNil(acknowledged?.response)
        XCTAssertEqual(finished.value, 1)
    }

    func testOwnershipGuidanceSurvivesUnrelatedDeliveryUntilExactPeriodAcknowledged() async throws {
        for (disposition, issue) in [("recovery_review_required", AppleResolutionIssue.review), ("ownership_unknown", .unknownOwner),
                                     ("different_owner", .differentOwner)] {
            let (c, api, original, _) = await fixture([disposition])
            _ = try? await c.processDirect(original)
            var notice = await c.deliveryNotice
            XCTAssertEqual(notice.ownership, issue)
            var renewal = original
            renewal.id = "another"
            api.returnedID = renewal.id
            api.steps = ["delivered"]
            _ = try await c.processDirect(renewal)
            notice = await c.deliveryNotice
            XCTAssertEqual(notice.ownership, issue)
            api.returnedID = original.id
            _ = try await c.processDirect(original)
            notice = await c.deliveryNotice
            XCTAssertFalse(notice.unconfirmed)
            XCTAssertNil(notice.ownership)
        }
    }

    func testDeliveryWarningClearsOnlyForMatchingPeriodOrSessionReset() async throws {
        let (c, api, original, finished) = await fixture(["expired_delivery_unconfirmed"], current: false)
        _ = await c.reconcilePending()
        var outstanding = await c.hasUnconfirmedSubscriptionDelivery
        XCTAssertTrue(outstanding)
        var renewal = original
        renewal.id = "renewal"
        api.returnedID = renewal.id
        api.steps = ["expired_previously_delivered"]
        _ = try await c.processDirect(renewal)
        outstanding = await c.hasUnconfirmedSubscriptionDelivery
        XCTAssertTrue(outstanding, "A receipt for a renewal cannot acknowledge the original period")
        XCTAssertEqual(finished.value, 1)
        api.returnedID = original.id
        _ = try await c.processDirect(original)
        outstanding = await c.hasUnconfirmedSubscriptionDelivery
        XCTAssertFalse(outstanding)
        XCTAssertEqual(finished.value, 2)

        var other = original
        other.id = "unresolved"
        api.returnedID = other.id
        api.steps = ["expired_delivery_unconfirmed"]
        _ = try? await c.processDirect(other)
        _ = await c.updateAuthentication(false)
        outstanding = await c.hasUnconfirmedSubscriptionDelivery
        XCTAssertFalse(outstanding)
        XCTAssertEqual(finished.value, 2)
    }

    func testV1RecoveryRequiresSeparateConfirmationAndExactPostRecoveryReceipt() async throws {
        let (c, api, _, finished) = await fixture(["recovery_required"])
        let pending = await c.reconcilePending()
        guard case .resolution(.offer(let ticket)) = pending.lastFailure else { return XCTFail("Missing confirmation") }
        XCTAssertEqual(api.calls, ["context", "resolve"])
        api.steps = ["recovery_required", "delivered"]
        try await c.recoverConfirmed(ticket)
        XCTAssertEqual(api.calls, ["context", "resolve", "resolve", "recover", "resolve"])
        XCTAssertEqual(finished.value, 1)
        do { try await c.recoverConfirmed(ticket); XCTFail("Ticket was already used") } catch { }
        XCTAssertEqual(api.calls.filter { $0 == "recover" }.count, 1)
    }

    func testReissuedLinkAndResumeRequireAnotherExplicitConfirmation() async throws {
        for state in ["recovery_required", "recovery_processing"] {
            let (c, api, _, finished) = await fixture([state])
            let pending = await c.reconcilePending()
            guard case .resolution(.offer(let first)) = pending.lastFailure else { return XCTFail("Missing initial offer") }
            api.recoveryConflict = "apple_recovery_conflict"
            let retry: AppleRecoveryOffer
            do { try await c.recoverConfirmed(first); return XCTFail("Expected another offer") }
            catch BillingServiceError.resolution(.offer(let next)) { retry = next }
            XCTAssertEqual(retry.resume, state == "recovery_processing")
            XCTAssertEqual(api.calls.filter { $0 == "recover" }.count, 1)
            XCTAssertEqual(finished.value, 0)

            api.recoveryConflict = nil
            api.steps = [state, "delivered"]
            try await c.recoverConfirmed(retry)
            XCTAssertEqual(api.calls.filter { $0 == "recover" }.count, 2)
            XCTAssertEqual(finished.value, 1)
            do { try await c.recoverConfirmed(retry); XCTFail("Delivered ticket must be retired") }
            catch { XCTAssertEqual(error as? BillingServiceError, .resolution(.unavailable)) }
            XCTAssertEqual(api.calls.filter { $0 == "recover" }.count, 2)
        }
    }

    func testLinkResolvesAndSubmitsFreshProofForExactlyTheReviewedPeriod() async throws {
        let source = FakeStoreKitTransactionSource()
        let (c, api, p, finished) = await fixture(["recovery_required"], source: source)
        let pending = await c.reconcilePending()
        guard case .resolution(.offer(let ticket)) = pending.lastFailure else { return XCTFail("Missing offer") }
        var fresh = p
        fresh.signedTransactionInfo = "re-signed-period"
        source.setCurrentEntitlements([fresh])
        api.expectedProof = fresh.signedTransactionInfo
        // A second resolver read must not invalidate the ticket already on screen.
        do { _ = try await c.processDirect(fresh); XCTFail("Expected the same offer") }
        catch { XCTAssertEqual(error as? BillingServiceError, .resolution(.offer(ticket))) }
        api.steps = ["recovery_required", "delivered"]
        try await c.recoverConfirmed(ticket)
        XCTAssertEqual(api.calls, ["context", "resolve", "resolve", "resolve", "recover", "resolve"])
        XCTAssertEqual(finished.value, 1)
    }

    func testLinkRejectsSubstitutedPeriodOrIneligibleEntitlementBeforeAnyWrite() async throws {
        let variants: [(inout StoreKitTransactionPayload) -> Void] = [
            { $0.id += "-renewal" }, { $0.originalId += "-other-chain" }, { $0.productId += ".other" },
            { $0.environment = .production }, { $0.purchaseDate.addTimeInterval(1) },
            { $0.expiry = $0.expiry?.addingTimeInterval(1) }, { $0.productType = "Consumable" },
            { $0.purchased = false }, { $0.revoked = true }, { $0.upgraded = true }
        ]
        for mutate in variants {
            let source = FakeStoreKitTransactionSource()
            let (c, api, p, finished) = await fixture(["recovery_required"], source: source)
            let pending = await c.reconcilePending()
            guard case .resolution(.offer(let ticket)) = pending.lastFailure else { return XCTFail("Missing offer") }
            var replacement = p
            mutate(&replacement)
            source.setCurrentEntitlements([replacement])
            do { try await c.recoverConfirmed(ticket); XCTFail("Must not substitute this entitlement") }
            catch { XCTAssertEqual(error as? BillingServiceError, .resolution(.unavailable)) }
            XCTAssertEqual(api.calls, ["context", "resolve"])
            XCTAssertEqual(finished.value, 0)
        }
    }

    func testMissedPurchaseRequiresExplicitConfirmationAndExactReadAfterWrite() async throws {
        for ambiguous in [false, true] {
            let (c, api, _, finished) = await fixture(["missed_purchase_available"], current: false)
            let result = await c.reconcilePending()
            guard case .resolution(.offer(let ticket)) = result.lastFailure, ticket.isMissedPurchase else { return XCTFail() }
            XCTAssertEqual(api.calls, ["context", "resolve"])
            api.ambiguous = ambiguous
            api.steps = ["missed_purchase_available", "missed_purchase_available", "expired_previously_delivered"]
            try await c.recoverConfirmed(ticket)
            _ = await c.reconcilePending()
            do { try await c.recoverConfirmed(ticket); XCTFail("Ticket must be consumed") } catch { }
            XCTAssertEqual(api.calls, ["context", "resolve", "resolve", "apply", "resolve", "resolve"])
            XCTAssertEqual(finished.value, 1)
        }
    }

    func testMissedPurchaseNeverAppliesOnScopeChangeOrFinishesUnacknowledgedDelivery() async {
        for outcome in ["signout", "different_owner", "expired_delivery_unconfirmed", "missed_purchase_available"] {
            let (c, api, _, finished) = await fixture(["missed_purchase_available"], current: false)
            let result = await c.reconcilePending()
            guard case .resolution(.offer(let ticket)) = result.lastFailure else { return XCTFail() }
            if outcome == "signout" {
                _ = await c.updateAuthentication(false)
                _ = await c.updateAuthentication(true)
            } else { api.steps = ["missed_purchase_available", outcome] }
            do { try await c.recoverConfirmed(ticket); XCTFail("No exact delivery") } catch { }
            XCTAssertEqual(api.calls.filter { $0 == "apply" }.count, outcome == "signout" ? 0 : 1)
            XCTAssertEqual(finished.value, 0)
        }
    }

    func testFinishOnlyReceiptCannotConfirmMissedBenefitsBeforeOrAfterApply() async throws {
        for afterApply in [false, true] {
            let (c, api, _, counter) = await fixture(["missed_purchase_available"], current: false)
            let result = await c.discoverAndReconcile()
            guard case .resolution(.offer(let ticket)) = result.lastFailure else { return XCTFail() }
            api.steps = afterApply
                ? ["missed_purchase_available", "historical_delivery_acknowledged"]
                : ["historical_delivery_acknowledged"]
            do {
                try await c.recoverConfirmed(ticket)
                XCTFail("Finishing a deleted owner's transaction cannot confirm a missed grant to this account")
            } catch {
                XCTAssertEqual(error as? BillingServiceError, .resolution(.unavailable))
            }
            let beforeReplay = api.calls
            do {
                try await c.recoverConfirmed(ticket)
                XCTFail("A finish-only receipt must consume the obsolete offer")
            } catch {
                XCTAssertEqual(error as? BillingServiceError, .resolution(.unavailable))
            }
            XCTAssertEqual(api.calls, beforeReplay)
            XCTAssertEqual(api.calls.filter { $0 == "apply" }.count, afterApply ? 1 : 0)
            XCTAssertEqual(counter.value, 1)
            XCTAssertTrue(api.verifiedProofs.isEmpty)
        }
    }

    func testMissedPurchaseRejectsActiveRevokedAndConsumableProofs() async {
        for variant in ["active", "revoked", "consumable"] {
            let (c, api, original, finished) = await fixture(["missed_purchase_available"], credit: variant == "consumable", current: variant == "active")
            var proof = original
            proof.revoked = variant == "revoked"
            do { _ = try await c.processDirect(proof); XCTFail() }
            catch { XCTAssertEqual(error as? BillingServiceError, .resolution(.unsupported)) }
            XCTAssertFalse(api.calls.contains("apply"))
            XCTAssertEqual(finished.value, 0)
        }
    }

    func testGroupSettlementSweepRequiresSeparateReceiptForEveryPeriod() async throws {
        let source = FakeStoreKitTransactionSource()
        let api = ResolutionFixture(["missed_purchase_available"], product: subscriptionProductId, type: "Auto-Renewable Subscription", active: false)
        let ids = ["submitted", "another-paid", "unconfirmed", "needs-verify"]
        let counters = ids.map { _ in LockedCounter() }
        let proofs = zip(ids, counters).map { id, finish in
            var p = makePayload(id: id, originalId: "chain", productId: subscriptionProductId,
                                purchaseDate: Date().addingTimeInterval(-7200), finished: finish)
            p.purchased = true; p.productType = "Auto-Renewable Subscription"; p.expiry = Date().addingTimeInterval(-3600)
            return p
        }
        api.groupOutcomes = Dictionary(uniqueKeysWithValues: ids.map { ($0, "missed_purchase_available") })
        api.afterApply = ["submitted": "expired_previously_delivered", "another-paid": "expired_previously_delivered",
                          "unconfirmed": "expired_delivery_unconfirmed", "needs-verify": "verify_required"]
        source.setUnfinished(proofs)
        let c = StoreKitTransactionCoordinator(source: source, wait: { _ in })
        await c.configure(api: api, configurationKey: UUID().uuidString, subscriptionProductIds: [subscriptionProductId],
                          creditProductIds: [], deployment: URL(string: "https://" + UUID().uuidString + ".invalid")!)
        _ = await c.updateAuthentication(true)
        do { _ = try await c.processDirect(proofs[0]); XCTFail() }
        catch BillingServiceError.resolution(.offer(let ticket)) { try await c.recoverConfirmed(ticket) }
        _ = await c.reconcileAfterMissedPurchase()
        _ = await c.reconcileAfterMissedPurchase()
        XCTAssertEqual(counters.map(\.value), [1, 1, 0, 0])
        XCTAssertEqual(api.calls.filter { $0 == "apply" }.count, 1)
        XCTAssertFalse(api.calls.contains("verify"))
        XCTAssertFalse(api.calls.contains("recover"))
    }

    func testActiveChainDoesNotOfferRecoveryForAnExpiredSignedPeriod() async {
        let (c, api, original, finished) = await fixture(["recovery_required"])
        var historical = original
        historical.purchaseDate = Date().addingTimeInterval(-7200)
        historical.expiry = Date().addingTimeInterval(-3600)
        do { _ = try await c.processDirect(historical); XCTFail("Expired proof cannot be linked") }
        catch {
            guard case BillingServiceError.resolution(.endedPeriod(let period, .recoveryPeriodEnded)) = error else {
                return XCTFail("Expected a scoped historical result")
            }
            XCTAssertEqual(period.transaction, original.id)
            XCTAssertEqual(period.account, "42")
        }
        XCTAssertEqual(api.calls, ["context", "resolve"])
        XCTAssertEqual(finished.value, 0)
    }

    func testV1RecoveryTicketCannotCrossSignOut() async {
        let (c, api, _, finished) = await fixture(["recovery_required"])
        let pending = await c.reconcilePending()
        guard case .resolution(.offer(let ticket)) = pending.lastFailure else { return XCTFail() }
        _ = await c.updateAuthentication(false)
        _ = await c.updateAuthentication(true)
        do { try await c.recoverConfirmed(ticket); XCTFail() } catch { }
        XCTAssertFalse(api.calls.contains("recover"))
        XCTAssertEqual(finished.value, 0)
    }

    func testV1RecoveryRejectionNeverRetriesFinancialCommand() async throws {
        for code in ["apple_recovery_processing", "apple_recovery_conflict", "apple_recovery_unavailable", "apple_recovery_review_required"] {
            let (c, api, _, finished) = await fixture(["recovery_required"])
            let pending = await c.reconcilePending()
            guard case .resolution(.offer(let ticket)) = pending.lastFailure else { return XCTFail() }
            api.recoveryConflict = code
            api.steps = ["recovery_required", "ownership_unknown"]
            do { try await c.recoverConfirmed(ticket); XCTFail("Never delivered") }
            catch {
                let expected: AppleResolutionIssue = code == "apple_recovery_review_required" ? .review : .unknownOwner
                XCTAssertEqual(error as? BillingServiceError, .resolution(expected), code)
            }
            XCTAssertEqual(api.calls.filter { $0 == "recover" }.count, 1)
            XCTAssertEqual(api.calls.filter { $0 == "context" }.count, code == "apple_recovery_unavailable" ? 2 : 1)
            XCTAssertEqual(finished.value, 0)
        }
    }

    func testV1ConsumablesRequireExactDeliveryAndCannotRecoverSubscriptions() async throws {
        let (c, api, p, finished) = await fixture(["recovery_required"], credit: true)
        _ = try? await c.processDirect(p)
        api.steps = ["expired_previously_delivered"]
        _ = try? await c.processDirect(p)
        XCTAssertEqual(finished.value, 0)
        api.steps = ["verify_required", "delivered"]
        let result = try await c.processDirect(p)
        XCTAssertEqual(result.kind, .creditPack)
        XCTAssertEqual(finished.value, 1)
        XCTAssertFalse(api.calls.contains("recover"))
    }

    func testV1RecoveryProcessingPollsOnlyReadsThenOffersManualResume() async {
        let (c, api, p, finished) = await fixture(["recovery_processing"])
        do { _ = try await c.processDirect(p); XCTFail() }
        catch {
            guard case BillingServiceError.resolution(.offer(let offer)) = error else { return XCTFail("Expected resume") }
            XCTAssertTrue(offer.resume)
        }
        XCTAssertEqual(api.calls, ["context", "resolve", "resolve", "resolve", "resolve"])
        XCTAssertEqual(finished.value, 0)
    }

    func testV1CrossLaunchBindingSuppressionExpiresOrAllowsExplicitRecheck() async {
        let deployment = URL(string: "https://" + UUID().uuidString + ".invalid")!
        let (a, first, p, _) = await fixture(["verify_required"], deployment: deployment)
        first.mismatch = true
        _ = try? await a.processDirect(p)
        let (b, second, next, finished) = await fixture(["delivered"], deployment: deployment)
        _ = try? await b.processDirect(next)
        XCTAssertEqual(second.calls, ["context"])
        XCTAssertEqual(finished.value, 0)
        let recovered = await b.retryActivation()
        XCTAssertEqual(recovered.processedCount, 1)
        XCTAssertEqual(finished.value, 1)
        _ = await b.updateAuthentication(false)
    }

    func testV1CacheCapacityExpiryAndAccountSeparation() {
        let defaults = UserDefaults(suiteName: UUID().uuidString)!
        let url = URL(string: "https://dev.example.test")!
        let cache = AppleBindingRejectionCache(deployment: url, bundle: "test", scope: "1", defaults: defaults)
        let other = AppleBindingRejectionCache(deployment: url, bundle: "test", scope: "2", defaults: defaults)
        let now = Date()
        for id in 0...128 { cache.insert(String(id), now: now) }
        XCTAssertFalse(cache.contains("0", now: now))
        XCTAssertTrue(cache.contains("128", now: now))
        XCTAssertFalse(other.contains("128", now: now))
        XCTAssertFalse(cache.contains("128", now: now.addingTimeInterval(86400)))
    }

    func testBindingMismatchIsNotReplayedByReconciliationOrRepeatedSubscribe() async {
        let source = FakeStoreKitTransactionSource()
        let verifier = VerificationRecorder(failure: bindingMismatch())
        let finished = LockedCounter()
        let payload = makePayload(id: "rejected", productId: subscriptionProductId, finished: finished)
        source.setUnfinished([payload])
        source.setCurrentEntitlements([payload])
        let coordinator = makeCoordinator(source: source, verifier: verifier)
        let first = await coordinator.setAuthenticated(true)
        let second = await coordinator.reconcilePending()
        _ = await coordinator.reconcileCurrent()
        do {
            _ = try await coordinator.processDirect(payload)
            XCTFail("A suppressed rejection must not be reported as a delivered purchase")
        } catch { }
        let calls = await verifier.callCount
        XCTAssertEqual(calls, 1)
        XCTAssertNotNil(first.lastFailure)
        XCTAssertEqual(second.lastFailure, first.lastFailure)
        XCTAssertEqual(finished.value, 0)
    }

    func testBindingMismatchDoesNotStopUpdatesOrBlockNewRenewal() async throws {
        let source = FakeStoreKitTransactionSource()
        let verifier = VerificationRecorder(failure: bindingMismatch())
        let rejectedFinished = LockedCounter()
        let deliveredFinished = LockedCounter()
        let rejected = makePayload(id: "old", originalId: "chain", productId: subscriptionProductId, finished: rejectedFinished)
        source.setUnfinished([rejected])
        let coordinator = makeCoordinator(source: source, verifier: verifier)
        await coordinator.start()
        _ = await coordinator.setAuthenticated(true)
        await verifier.setFailure(nil)
        source.sendUpdate(rejected)
        source.sendUpdate(makePayload(id: "new", originalId: "chain", productId: subscriptionProductId, finished: deliveredFinished))
        try await waitUntil { deliveredFinished.value == 1 }
        let calls = await verifier.callCount
        XCTAssertEqual(calls, 2)
        XCTAssertEqual(rejectedFinished.value, 0)
        XCTAssertEqual(source.snapshot().updatesCallCount, 1)
        source.finishUpdates()
    }

    func testChangedSignedTransactionCanRecoverSameTransactionID() async throws {
        let source = FakeStoreKitTransactionSource()
        let verifier = VerificationRecorder(failure: bindingMismatch())
        let finished = LockedCounter()
        var payload = makePayload(id: "updated-binding", productId: subscriptionProductId, finished: finished)
        let coordinator = makeCoordinator(source: source, verifier: verifier)
        _ = await coordinator.updateAuthentication(true)
        _ = try? await coordinator.processDirect(payload)
        await verifier.setFailure(nil)
        payload.signedTransactionInfo = "changed-signed-transaction"
        _ = try await coordinator.processDirect(payload)
        let calls = await verifier.callCount
        XCTAssertEqual(calls, 2)
        XCTAssertEqual(finished.value, 1)
    }

    func testBindingMismatchIsScopedToAuthenticatedSession() async {
        let source = FakeStoreKitTransactionSource()
        let verifier = VerificationRecorder(failure: bindingMismatch())
        let finished = LockedCounter()
        source.setUnfinished([makePayload(id: "account-switch", productId: subscriptionProductId, finished: finished)])
        let coordinator = makeCoordinator(source: source, verifier: verifier)
        _ = await coordinator.setAuthenticated(true)
        await verifier.setFailure(nil)
        _ = await coordinator.updateAuthentication(false)
        let result = await coordinator.setAuthenticated(true)
        let calls = await verifier.callCount
        XCTAssertEqual(calls, 2)
        XCTAssertEqual(result.processedCount, 1)
        XCTAssertEqual(finished.value, 1)
    }

    func testUnclassifiedAndTemporaryErrorsAreNotMemoizedAsOwnershipFailures() async {
        for error in [
            APIError.requestFailed(400, "Apple transaction is not bound to the authenticated Billing account."),
            APIError.requestFailed(403, "Not authorized", rawBody: #"{"code":"test_purchase_not_authorized"}"#),
            APIError.requestFailed(503, "Temporary", rawBody: #"{"code":"apple_account_binding_mismatch"}"#)
        ] {
            let source = FakeStoreKitTransactionSource()
            let verifier = VerificationRecorder(failure: error)
            let finished = LockedCounter()
            let payload = makePayload(id: "retryable", productId: subscriptionProductId, finished: finished)
            let coordinator = makeCoordinator(source: source, verifier: verifier)
            _ = await coordinator.updateAuthentication(true)
            _ = try? await coordinator.processDirect(payload)
            await verifier.setFailure(nil)
            let result = try? await coordinator.processDirect(payload)
            XCTAssertNotNil(result)
            let calls = await verifier.callCount
            XCTAssertEqual(calls, error.statusCode == 503 ? 4 : 2)
            XCTAssertEqual(finished.value, 1)
        }
    }

    private func bindingMismatch() -> APIError {
        .requestFailed(400, "Ownership mismatch", rawBody: #"{"code":"apple_account_binding_mismatch"}"#)
    }

    func testExplicitRecoveryRechecksExpiredUnfinishedPurchaseAndFinishesOnlyAfterAcknowledgement() async {
        let source = FakeStoreKitTransactionSource()
        let verifier = VerificationRecorder(failure: bindingMismatch())
        let finished = LockedCounter()
        source.setUnfinished([makePayload(id: "expired", productId: subscriptionProductId, finished: finished)])
        let coordinator = makeCoordinator(source: source, verifier: verifier)
        _ = await coordinator.setAuthenticated(true)
        let stillRejected = await coordinator.retryActivation()
        XCTAssertEqual(stillRejected.lastFailure, .purchaseAccountMismatch)
        XCTAssertEqual(finished.value, 0)
        _ = await coordinator.reconcilePending()
        var calls = await verifier.callCount
        XCTAssertEqual(calls, 2, "A manual failure must reinstate automatic suppression")
        await verifier.setFailure(nil)
        let recovered = await coordinator.retryActivation()
        calls = await verifier.callCount
        XCTAssertEqual(calls, 3)
        XCTAssertEqual(recovered.processedCount, 1)
        XCTAssertEqual(finished.value, 1)
        _ = await coordinator.reconcilePending()
        calls = await verifier.callCount
        XCTAssertEqual(calls, 3)
    }

    func testConcurrentRejectedDirectAndUpdateRemainSingleFlight() async throws {
        let source = FakeStoreKitTransactionSource()
        let verifier = VerificationRecorder(delay: .milliseconds(100), failure: bindingMismatch())
        let finished = LockedCounter()
        let payload = makePayload(id: "simultaneous-rejection", productId: subscriptionProductId, finished: finished)
        source.setUnfinished([payload])
        let coordinator = makeCoordinator(source: source, verifier: verifier)
        await coordinator.start()
        _ = await coordinator.updateAuthentication(true)
        let first = Task { try? await coordinator.processDirect(payload) }
        let second = Task { await coordinator.reconcilePending() }
        source.sendUpdate(payload)
        _ = await first.value
        _ = await second.value
        _ = await coordinator.reconcilePending()
        let calls = await verifier.callCount
        XCTAssertEqual(calls, 1)
        XCTAssertEqual(finished.value, 0)
        source.finishUpdates()
    }

    func testLateOwnershipRejectionDoesNotPoisonReplacementSession() async throws {
        let gate = StoreKitEnumerationGate()
        let calls = LockedCounter()
        let finished = LockedCounter()
        let mismatch = bindingMismatch()
        let coordinator = StoreKitTransactionCoordinator(
            source: FakeStoreKitTransactionSource(),
            verifier: { _, id in
                calls.increment()
                if calls.value == 1 {
                    await gate.suspend()
                    throw mismatch
                }
                return AppleTransactionVerifyResponse(provider: "apple", productCode: "kanban_tasker", planCode: "personal_monthly", status: "active", fulfilled: true, transactionId: id)
            }, subscriptionProductIds: [subscriptionProductId]
        )
        let payload = makePayload(id: "late-mismatch", productId: subscriptionProductId, finished: finished)
        _ = await coordinator.updateAuthentication(true)
        let old = Task { try? await coordinator.processDirect(payload) }
        await gate.waitForStart()
        _ = await coordinator.updateAuthentication(false)
        _ = await coordinator.updateAuthentication(true)
        await gate.release()
        _ = await old.value
        _ = try await coordinator.processDirect(payload)
        XCTAssertEqual(calls.value, 2)
        XCTAssertEqual(finished.value, 1)
    }

    func testRawNetworkTimeoutHasBoundedRetriesAndDoesNotFinish() async {
        let calls = LockedCounter()
        let finished = LockedCounter()
        let coordinator = StoreKitTransactionCoordinator(
            source: FakeStoreKitTransactionSource(),
            verifier: { _, _ in calls.increment(); throw URLError(.timedOut) },
            subscriptionProductIds: [subscriptionProductId]
        )
        _ = await coordinator.updateAuthentication(true)
        _ = try? await coordinator.processDirect(makePayload(id: "timeout", productId: subscriptionProductId, finished: finished))
        XCTAssertEqual(calls.value, 3)
        XCTAssertEqual(finished.value, 0)
    }

    func testAccountBoundaryDoesNotEnumerateStoreKit() async {
        let source = FakeStoreKitTransactionSource()
        let coordinator = makeCoordinator(source: source)
        let needsRecovery = await coordinator.updateAuthentication(true)
        XCTAssertTrue(needsRecovery)
        XCTAssertEqual(source.snapshot().currentEntitlementsCallCount, 0)
        XCTAssertEqual(source.snapshot().unfinishedCallCount, 0)
        let repeated = await coordinator.updateAuthentication(true)
        XCTAssertFalse(repeated)
        _ = await coordinator.updateAuthentication(false)
        XCTAssertEqual(source.snapshot().currentEntitlementsCallCount, 0)
    }

    func testLateEnumerationCannotVerifyForReplacementAccount() async {
        let gate = StoreKitEnumerationGate()
        let source = FakeStoreKitTransactionSource(currentGate: gate)
        let verifier = VerificationRecorder()
        let finished = LockedCounter()
        source.setCurrentEntitlements([makePayload(id: "old-session", productId: subscriptionProductId, finished: finished)])
        let coordinator = makeCoordinator(source: source, verifier: verifier)
        _ = await coordinator.updateAuthentication(true)
        let recovery = Task { await coordinator.reconcilePending() }
        await gate.waitForStart()
        _ = await coordinator.updateAuthentication(false)
        _ = await coordinator.updateAuthentication(true)
        await gate.release()
        let result = await recovery.value
        let calls = await verifier.callCount
        XCTAssertEqual(result.processedCount, 0)
        XCTAssertEqual(calls, 0)
        XCTAssertEqual(finished.value, 0)
        XCTAssertEqual(source.snapshot().unfinishedCallCount, 0)
    }

    func testLateVerificationIsNotFinishedAndCanBeRetriedByCurrentSession() async throws {
        let gate = StoreKitEnumerationGate()
        let source = FakeStoreKitTransactionSource()
        let verifier = VerificationRecorder()
        let finished = LockedCounter()
        let payload = makePayload(id: "in-flight-session", productId: subscriptionProductId, finished: finished)
        let coordinator = StoreKitTransactionCoordinator(source: source, verifier: { signed, id in
            await gate.suspend()
            return try await verifier.verify(signedTransactionInfo: signed, transactionId: id)
        }, subscriptionProductIds: [subscriptionProductId], creditProductIds: [creditProductId])
        _ = await coordinator.updateAuthentication(true)
        let oldRequest = Task { try await coordinator.processDirect(payload) }
        await gate.waitForStart()
        _ = await coordinator.updateAuthentication(false)
        _ = await coordinator.updateAuthentication(true)
        await gate.release()
        do {
            _ = try await oldRequest.value
            XCTFail("An old session must not acknowledge verification")
        } catch { /* The purchase remains unfinished for safe retry. */ }
        XCTAssertEqual(finished.value, 0)
        _ = try await coordinator.processDirect(payload)
        XCTAssertEqual(finished.value, 1)
        let calls = await verifier.callCount
        XCTAssertEqual(calls, 2)
    }

    func testRepeatedStartCreatesOneUpdatesListener() async throws {
        let source = FakeStoreKitTransactionSource()
        let coordinator = makeCoordinator(source: source)

        await coordinator.start()
        await coordinator.start()

        XCTAssertEqual(source.snapshot().updatesCallCount, 1)
        source.finishUpdates()
    }

    func testUpdateWaitsForAuthenticationBeforeVerification() async throws {
        let source = FakeStoreKitTransactionSource()
        let verifier = VerificationRecorder()
        let finished = LockedCounter()
        let payload = makePayload(id: "101", productId: subscriptionProductId, finished: finished)
        let coordinator = makeCoordinator(source: source, verifier: verifier)

        await coordinator.start()
        source.sendUpdate(payload)
        try await Task.sleep(for: .milliseconds(60))

        let callsBeforeAuthentication = await verifier.callCount
        XCTAssertEqual(callsBeforeAuthentication, 0)
        XCTAssertEqual(finished.value, 0)

        let result = await coordinator.setAuthenticated(true)

        XCTAssertEqual(result.processedCount, 1)
        let callsAfterAuthentication = await verifier.callCount
        XCTAssertEqual(callsAfterAuthentication, 1)
        XCTAssertEqual(finished.value, 1)
        source.finishUpdates()
    }

    func testNoCurrentEntitlementsProducesNoVerificationRequests() async {
        let source = FakeStoreKitTransactionSource()
        let verifier = VerificationRecorder()
        let coordinator = makeCoordinator(source: source, verifier: verifier)

        let result = await coordinator.setAuthenticated(true)

        XCTAssertEqual(result.processedCount, 0)
        let verificationCallCount = await verifier.callCount
        XCTAssertEqual(verificationCallCount, 0)
        XCTAssertEqual(source.snapshot().currentEntitlementsCallCount, 1)
        XCTAssertEqual(source.snapshot().unfinishedCallCount, 1)
    }

    func testCurrentAndUnfinishedOverlapIsVerifiedAndFinishedOnce() async {
        let source = FakeStoreKitTransactionSource()
        let verifier = VerificationRecorder()
        let finished = LockedCounter()
        let payload = makePayload(id: "201", productId: subscriptionProductId, finished: finished)
        source.setCurrentEntitlements([payload])
        source.setUnfinished([payload])
        let coordinator = makeCoordinator(source: source, verifier: verifier)

        let result = await coordinator.setAuthenticated(true)

        XCTAssertEqual(result.processedCount, 1)
        let verificationCallCount = await verifier.callCount
        XCTAssertEqual(verificationCallCount, 1)
        XCTAssertEqual(finished.value, 1)
    }

    func testSixteenRecoveredRenewalsDoNotReplayAfterFinishing() async {
        let source = FakeStoreKitTransactionSource()
        let verifier = VerificationRecorder()
        let finished = LockedCounter()
        let renewals = (1...16).map { index in
            makePayload(
                id: "renewal-\(index)",
                originalId: "subscription-family",
                productId: subscriptionProductId,
                purchaseDate: Date(timeIntervalSince1970: TimeInterval(index)),
                finished: finished
            )
        }
        source.setUnfinished(renewals)
        let coordinator = makeCoordinator(source: source, verifier: verifier)

        let firstResult = await coordinator.setAuthenticated(true)
        _ = await coordinator.setAuthenticated(false)
        let secondResult = await coordinator.setAuthenticated(true)

        XCTAssertEqual(firstResult.processedCount, 16)
        XCTAssertEqual(secondResult.processedCount, 0)
        let verificationCallCount = await verifier.callCount
        XCTAssertEqual(verificationCallCount, 16)
        XCTAssertEqual(finished.value, 16)
    }

    func testPurchaseAndUpdateForSameTransactionUseSingleVerification() async throws {
        let source = FakeStoreKitTransactionSource()
        let verifier = VerificationRecorder(delay: .milliseconds(120))
        let finished = LockedCounter()
        let payload = makePayload(id: "301", productId: subscriptionProductId, finished: finished)
        let coordinator = makeCoordinator(source: source, verifier: verifier)
        await coordinator.start()
        _ = await coordinator.setAuthenticated(true)

        async let direct = coordinator.processDirect(payload)
        source.sendUpdate(payload)
        _ = try await direct
        try await waitUntil { finished.value == 1 }

        let verificationCallCount = await verifier.callCount
        XCTAssertEqual(verificationCallCount, 1)
        XCTAssertEqual(finished.value, 1)
        source.finishUpdates()
    }

    func testLiveUpdatePublishesTypedFailureAndRetriesUnfinishedTransactionAfterSignIn() async throws {
        let source = FakeStoreKitTransactionSource()
        let verifier = LiveVerificationHarness(failure: .sessionUnavailable)
        let finished = LockedCounter()
        let payload = makePayload(
            id: "live-session-failure",
            productId: subscriptionProductId,
            finished: finished
        )
        let coordinator = StoreKitTransactionCoordinator(
            source: source,
            verifier: { signedTransactionInfo, transactionId in
                try await verifier.verify(
                    signedTransactionInfo: signedTransactionInfo,
                    transactionId: transactionId
                )
            },
            subscriptionProductIds: [subscriptionProductId],
            creditProductIds: [creditProductId]
        )
        let events = await coordinator.events()
        let firstEvent = Task<StoreKitTransactionCoordinatorEvent?, Never> {
            for await event in events {
                return event
            }
            return nil
        }

        await coordinator.start()
        _ = await coordinator.setAuthenticated(true)
        source.sendUpdate(payload)

        let failureEvent = await firstEvent.value
        XCTAssertEqual(failureEvent, .processingFailed(.sessionUnavailable))
        XCTAssertEqual(finished.value, 0)

        await verifier.setFailure(nil)
        _ = await coordinator.setAuthenticated(false)
        let recovered = await coordinator.setAuthenticated(true)

        XCTAssertEqual(recovered.processedCount, 1)
        XCTAssertEqual(recovered.processed.first?.transactionId, payload.id)
        XCTAssertEqual(finished.value, 1)
        source.finishUpdates()
    }

    func testFailedVerificationIsNotFinishedAndCanRecoverAfterNextSignIn() async {
        let source = FakeStoreKitTransactionSource()
        let verifier = VerificationRecorder(shouldFail: true)
        let finished = LockedCounter()
        let payload = makePayload(id: "401", productId: subscriptionProductId, finished: finished)
        source.setUnfinished([payload])
        let coordinator = makeCoordinator(source: source, verifier: verifier)

        let failedResult = await coordinator.setAuthenticated(true)
        _ = await coordinator.setAuthenticated(false)
        await verifier.setShouldFail(false)
        let recoveredResult = await coordinator.setAuthenticated(true)

        XCTAssertEqual(failedResult.processedCount, 0)
        XCTAssertEqual(failedResult.lastFailure, .verificationFailed("Verification failed."))
        XCTAssertEqual(recoveredResult.processedCount, 1)
        let verificationCallCount = await verifier.callCount
        XCTAssertEqual(verificationCallCount, 2)
        XCTAssertEqual(finished.value, 1)
    }

    func testReconciliationPreservesStructuredBillingAvailabilityIssue() async {
        let source = FakeStoreKitTransactionSource()
        let finished = LockedCounter()
        let payload = makePayload(
            id: "billing-outage",
            productId: subscriptionProductId,
            environment: .xcode,
            finished: finished
        )
        source.setCurrentEntitlements([payload])
        let expectedIssue = BillingAvailabilityIssue(
            message: "Billing status is temporarily unavailable. Try again shortly.",
            statusCode: 409,
            code: "billing_service_unavailable",
            traceId: "trace-storekit"
        )
        let coordinator = StoreKitTransactionCoordinator(
            source: source,
            verifier: { _, _ in
                throw APIError.requestFailed(
                    409,
                    "Billing upstream failed.",
                    traceId: "trace-storekit",
                    rawBody: """
                    {
                      "code": "billing_service_unavailable",
                      "billingState": "unavailable"
                    }
                    """
                )
            },
            subscriptionProductIds: [subscriptionProductId],
            creditProductIds: [creditProductId]
        )

        let result = await coordinator.setAuthenticated(true)

        XCTAssertEqual(result.processedCount, 0)
        XCTAssertEqual(result.lastFailure, .billingUnavailable(expectedIssue))
        XCTAssertEqual(finished.value, 0)
    }

    func testDirectProcessingWithoutAuthenticatedSessionPreservesSessionFailure() async {
        let source = FakeStoreKitTransactionSource()
        let finished = LockedCounter()
        let payload = makePayload(
            id: "missing-session",
            productId: subscriptionProductId,
            finished: finished
        )
        let coordinator = makeCoordinator(source: source)

        do {
            _ = try await coordinator.processDirect(payload)
            XCTFail("Expected direct processing to require an authenticated session.")
        } catch let error as BillingServiceError {
            XCTAssertEqual(error, .sessionUnavailable)
        } catch {
            XCTFail("Unexpected error: \(error)")
        }

        XCTAssertEqual(finished.value, 0)
    }

    func testDirectVerificationPreservesRawAuthenticationFailures() async {
        for (id, productId, sourceError, expectedError) in [
            (
                "expired-session",
                subscriptionProductId,
                AuthError.sessionUnavailable as any Error,
                BillingServiceError.sessionUnavailable
            ),
            (
                "request-authentication",
                creditProductId,
                AuthError.authenticatedRequestUnavailable as any Error,
                BillingServiceError.authenticatedRequestUnavailable
            )
        ] {
            let source = FakeStoreKitTransactionSource()
            let finished = LockedCounter()
            let payload = makePayload(
                id: id,
                productId: productId,
                finished: finished
            )
            let coordinator = StoreKitTransactionCoordinator(
                source: source,
                verifier: { _, _ in throw sourceError },
                subscriptionProductIds: [subscriptionProductId],
                creditProductIds: [creditProductId]
            )
            _ = await coordinator.setAuthenticated(true)

            do {
                _ = try await coordinator.processDirect(payload)
                XCTFail("Expected \(expectedError).")
            } catch let error as BillingServiceError {
                XCTAssertEqual(error, expectedError)
            } catch {
                XCTFail("Unexpected error: \(error)")
            }
            XCTAssertEqual(finished.value, 0)
        }
    }

    func testUnauthorizedVerificationPrecedesXcodeLocalFallback() async {
        let source = FakeStoreKitTransactionSource()
        let finished = LockedCounter()
        let payload = makePayload(
            id: "xcode-unauthorized",
            productId: subscriptionProductId,
            environment: .xcode,
            finished: finished
        )
        let coordinator = StoreKitTransactionCoordinator(
            source: source,
            verifier: { _, _ in throw APIError.requestFailed(401, "Unauthorized") },
            subscriptionProductIds: [subscriptionProductId],
            creditProductIds: [creditProductId]
        )
        _ = await coordinator.setAuthenticated(true)

        do {
            _ = try await coordinator.processDirect(payload)
            XCTFail("Expected authenticated-request recovery.")
        } catch let error as BillingServiceError {
            XCTAssertEqual(error, .authenticatedRequestUnavailable)
        } catch {
            XCTFail("Unexpected error: \(error)")
        }

        XCTAssertEqual(finished.value, 0)
    }

    func testReconciliationUsesDeterministicFailurePrecedence() async {
        let source = FakeStoreKitTransactionSource()
        let finished = LockedCounter()
        source.setCurrentEntitlements([
            makePayload(
                id: "session",
                originalId: "family-session",
                productId: subscriptionProductId,
                purchaseDate: Date(timeIntervalSince1970: 1),
                finished: finished
            ),
            makePayload(
                id: "generic",
                originalId: "family-generic",
                productId: subscriptionProductId,
                purchaseDate: Date(timeIntervalSince1970: 2),
                finished: finished
            )
        ])
        let coordinator = StoreKitTransactionCoordinator(
            source: source,
            verifier: { _, transactionId in
                if transactionId == "session" {
                    throw AuthError.sessionUnavailable
                }
                throw BillingServiceError.backendVerificationFailed("Generic verification failure.")
            },
            subscriptionProductIds: [subscriptionProductId],
            creditProductIds: [creditProductId]
        )

        let result = await coordinator.setAuthenticated(true)

        XCTAssertEqual(result.processedCount, 0)
        XCTAssertEqual(result.lastFailure, .sessionUnavailable)
        XCTAssertEqual(finished.value, 0)
    }

    func testReconciliationFailurePrecedenceIsIndependentOfRecordingOrder() {
        let issue = BillingAvailabilityIssue(
            message: "Billing unavailable.",
            statusCode: 503,
            code: "billing_service_unavailable",
            traceId: nil
        )
        let failures: [BillingTransactionReconciliationFailure] = [
            .verificationFailed("Generic verification failure."),
            .localStoreKitNotBackendVerifiable("Local transaction."),
            .billingUnavailable(issue),
            .authenticatedRequestUnavailable,
            .sessionUnavailable
        ]

        for order in [failures, Array(failures.reversed())] {
            var result = BillingTransactionReconciliationResult()
            for failure in order {
                result.record(failure)
            }
            XCTAssertEqual(result.lastFailure, .sessionUnavailable)
        }
    }

    func testActivationRecoveryKeepsAuthoritativeFailuresWhenAnotherTransactionSucceeds() {
        let processed = StoreKitProcessedTransaction(
            transactionId: "successful-transaction",
            productId: subscriptionProductId,
            kind: .subscription,
            response: AppleTransactionVerifyResponse(
                provider: "apple",
                productCode: "kanban_tasker",
                planCode: "personal_monthly",
                status: "active",
                fulfilled: true
            )
        )
        let issue = BillingAvailabilityIssue(
            message: "Billing unavailable.",
            statusCode: 503,
            code: "billing_service_unavailable",
            traceId: nil
        )

        for failure in [
            BillingTransactionReconciliationFailure.sessionUnavailable,
            .authenticatedRequestUnavailable,
            .billingUnavailable(issue)
        ] {
            let result = BillingTransactionReconciliationResult(
                processed: [processed],
                lastFailure: failure
            )
            XCTAssertEqual(result.failureRequiringActivationRecovery, failure)
        }
    }

    func testActivationRecoveryIgnoresNonAuthoritativeFailureAfterAnotherTransactionSucceeds() {
        let processed = StoreKitProcessedTransaction(
            transactionId: "successful-transaction",
            productId: subscriptionProductId,
            kind: .subscription,
            response: AppleTransactionVerifyResponse(
                provider: "apple",
                productCode: "kanban_tasker",
                planCode: "personal_monthly",
                status: "active",
                fulfilled: true
            )
        )

        for failure in [
            BillingTransactionReconciliationFailure.localStoreKitNotBackendVerifiable(
                "Local transaction."
            ),
            .verificationFailed("Generic verification failure.")
        ] {
            let mixedResult = BillingTransactionReconciliationResult(
                processed: [processed],
                lastFailure: failure
            )
            XCTAssertNil(mixedResult.failureRequiringActivationRecovery)

            let failedResult = BillingTransactionReconciliationResult(lastFailure: failure)
            XCTAssertEqual(failedResult.failureRequiringActivationRecovery, failure)
        }
    }

    func testOwnershipFailureSurvivesAnotherProofsDeliveryInEitherOrder() {
        let delivered = StoreKitProcessedTransaction(transactionId: "credit", productId: creditProductId, kind: .creditPack,
                                                     response: nil, exactDisposition: "delivered", deliveryProofKey: "proof")
        for owner: BillingTransactionReconciliationFailure in [.purchaseAccountMismatch, .resolution(.differentOwner), .resolution(.unknownOwner)] {
            let other = BillingTransactionReconciliationFailure.verificationFailed("Other proof")
            for failures in [[owner, other], [other, owner]] {
                var batch = BillingTransactionReconciliationResult(processed: [delivered])
                for failure in failures { batch.record(failure) }
                XCTAssertEqual(batch.failureRequiringActivationRecovery, owner)
                XCTAssertEqual(batch.processed, [delivered])
            }
        }
    }

    func testInterruptedCreditPackIsRecoveredFromUnfinishedTransactions() async throws {
        let source = FakeStoreKitTransactionSource()
        let verifier = VerificationRecorder()
        let finished = LockedCounter()
        let payload = makePayload(id: "501", productId: creditProductId, finished: finished)
        source.setUnfinished([payload])
        let coordinator = makeCoordinator(source: source, verifier: verifier)

        let result = await coordinator.setAuthenticated(true)
        let processed = try XCTUnwrap(result.processed.first)

        XCTAssertEqual(processed.kind, .creditPack)
        let verificationCallCount = await verifier.callCount
        XCTAssertEqual(verificationCallCount, 1)
        XCTAssertEqual(finished.value, 1)
    }

    func testExplicitSyncAndCurrentReconciliationDoNotInspectUnfinishedHistory() async throws {
        let source = FakeStoreKitTransactionSource()
        let verifier = VerificationRecorder()
        let currentFinished = LockedCounter()
        let unfinishedFinished = LockedCounter()
        source.setCurrentEntitlements([
            makePayload(id: "601", productId: subscriptionProductId, finished: currentFinished)
        ])
        source.setUnfinished([
            makePayload(id: "602", productId: creditProductId, finished: unfinishedFinished)
        ])
        let coordinator = makeCoordinator(source: source, verifier: verifier)
        _ = await coordinator.setAuthenticated(true)
        await verifier.resetCallCount()
        source.resetSequenceCallCounts()

        try await coordinator.sync()
        let result = await coordinator.reconcileCurrent()

        XCTAssertEqual(source.snapshot().syncCallCount, 1)
        XCTAssertEqual(source.snapshot().currentEntitlementsCallCount, 1)
        XCTAssertEqual(source.snapshot().unfinishedCallCount, 0)
        XCTAssertEqual(result.processedCount, 0)
        let verificationCallCount = await verifier.callCount
        XCTAssertEqual(verificationCallCount, 0)
        XCTAssertEqual(unfinishedFinished.value, 1)
    }

    func testLatestCurrentEntitlementIsSelectedPerOriginalSubscription() {
        let finished = LockedCounter()
        let older = makePayload(
            id: "701",
            originalId: "family-a",
            productId: subscriptionProductId,
            purchaseDate: Date(timeIntervalSince1970: 10),
            finished: finished
        )
        let newer = makePayload(
            id: "702",
            originalId: "family-a",
            productId: subscriptionProductId,
            purchaseDate: Date(timeIntervalSince1970: 20),
            finished: finished
        )

        let selected = StoreKitTransactionCoordinator.latestSubscriptions(from: [newer, older])

        XCTAssertEqual(selected.map(\.id), ["702"])
    }

    private func makeCoordinator(
        source: FakeStoreKitTransactionSource,
        verifier: VerificationRecorder = VerificationRecorder()
    ) -> StoreKitTransactionCoordinator {
        StoreKitTransactionCoordinator(
            source: source,
            verifier: { signedTransactionInfo, transactionId in
                try await verifier.verify(
                    signedTransactionInfo: signedTransactionInfo,
                    transactionId: transactionId
                )
            },
            subscriptionProductIds: [subscriptionProductId],
            creditProductIds: [creditProductId]
        )
    }

    private func makePayload(
        id: String,
        originalId: String? = nil,
        productId: String,
        purchaseDate: Date = Date(),
        environment: AppStore.Environment = .sandbox,
        finished: LockedCounter
    ) -> StoreKitTransactionPayload {
        StoreKitTransactionPayload(
            id: id,
            originalId: originalId ?? id,
            productId: productId,
            purchaseDate: purchaseDate,
            environment: environment,
            signedTransactionInfo: "signed-\(id)",
            finishAction: { finished.increment() }
        )
    }

    private func waitUntil(
        timeout: Duration = .seconds(1),
        condition: @escaping @Sendable () -> Bool
    ) async throws {
        let clock = ContinuousClock()
        let deadline = clock.now.advanced(by: timeout)
        while !condition() {
            if clock.now >= deadline {
                XCTFail("Timed out waiting for asynchronous StoreKit work.")
                return
            }
            try await Task.sleep(for: .milliseconds(10))
        }
    }
}

// Return a real coordinator's mixed batch and both notice states for the
// BillingStore presentation test. No StoreKit sheet or provider is involved.
@MainActor
func mixedAppleRenewalStartup(olderFirst: Bool) async
    -> (BillingTransactionReconciliationResult, SubscriptionDeliveryNotice, SubscriptionDeliveryNotice) {
    let product = "monthly"
    let oldFinishes = LockedCounter(), newFinishes = LockedCounter()
    func renewal(_ id: String, hoursAgo: Double, counter: LockedCounter) -> StoreKitTransactionPayload {
        let start = Date().addingTimeInterval(-hoursAgo * 3600)
        var proof = StoreKitTransactionPayload(id: id, originalId: "chain", productId: product,
            purchaseDate: start, environment: .sandbox, signedTransactionInfo: "signed-" + id,
            finishAction: { counter.increment() })
        proof.purchased = true
        proof.productType = "Auto-Renewable Subscription"
        proof.expiry = start.addingTimeInterval(3600)
        return proof
    }
    let old = renewal("old", hoursAgo: 2, counter: oldFinishes)
    let new = renewal("new", hoursAgo: 0.25, counter: newFinishes)
    let source = FakeStoreKitTransactionSource()
    source.setUnfinished(olderFirst ? [old, new] : [new, old])
    let api = ResolutionFixture(["unknown"], product: product, type: "Auto-Renewable Subscription", active: true)
    api.groupOutcomes = [old.id: "expired_delivery_unconfirmed", new.id: "delivered"]
    let c = StoreKitTransactionCoordinator(source: source, wait: { _ in })
    await c.configure(api: api, configurationKey: UUID().uuidString, subscriptionProductIds: [product],
                      creditProductIds: [], deployment: URL(string: "https://" + UUID().uuidString + ".invalid")!)
    _ = await c.updateAuthentication(true)
    let batch = await c.discoverAndReconcile()
    XCTAssertEqual(batch.processed.map(\.transactionId), [new.id])
    if case .resolution(.endedPeriod(let period, .unconfirmedDelivery)) = batch.lastFailure {
        XCTAssertEqual(period.transaction, old.id)
    } else {
        XCTFail("Expected an unconfirmed old period on a current chain")
    }
    XCTAssertNil(batch.failureRequiringActivationRecovery)
    XCTAssertEqual(newFinishes.value, 1)
    XCTAssertEqual(oldFinishes.value, 0)
    let unresolved = await c.deliveryNotice
    api.groupOutcomes[old.id] = "expired_previously_delivered"
    let acknowledged = await c.discoverAndReconcile()
    XCTAssertEqual(acknowledged.processed.map(\.transactionId), [old.id])
    XCTAssertEqual(oldFinishes.value, 1)
    XCTAssertEqual(newFinishes.value, 1)
    XCTAssertTrue(api.calls.allSatisfy { ["context", "resolve"].contains($0) })
    let resolved = await c.deliveryNotice
    await c.clearConfiguration()
    return (batch, unresolved, resolved)
}

private final class FakeStoreKitTransactionSource: StoreKitTransactionSource, @unchecked Sendable {
    struct Snapshot {
        var updatesCallCount: Int
        var currentEntitlementsCallCount: Int
        var unfinishedCallCount: Int
        var syncCallCount: Int
    }

    private struct State {
        var currentEntitlements: [StoreKitTransactionPayload] = []
        var unfinished: [StoreKitTransactionPayload] = []
        var updatesCallCount = 0
        var currentEntitlementsCallCount = 0
        var unfinishedCallCount = 0
        var syncCallCount = 0
    }

    private let queue = DispatchQueue(label: "StoreKitTransactionCoordinatorTests.source")
    private let updateStream: AsyncStream<StoreKitTransactionPayload>
    private let updateContinuation: AsyncStream<StoreKitTransactionPayload>.Continuation
    private let currentGate: StoreKitEnumerationGate?
    // Every access is serialized by queue, including nonisolated source callbacks.
    nonisolated(unsafe) private var state = State()

    nonisolated let confirmsDeclinedSandboxTests: Bool
    init(currentGate: StoreKitEnumerationGate? = nil, confirmsDeclinedSandboxTests: Bool = false) {
        self.confirmsDeclinedSandboxTests = confirmsDeclinedSandboxTests
        self.currentGate = currentGate
        let stream = AsyncStream<StoreKitTransactionPayload>.makeStream()
        updateStream = stream.stream
        updateContinuation = stream.continuation
    }

    nonisolated func updates() -> AsyncStream<StoreKitTransactionPayload> {
        queue.sync { state.updatesCallCount += 1 }
        return updateStream
    }

    nonisolated func currentEntitlements() async -> [StoreKitTransactionPayload] {
        await currentGate?.suspend()
        return queue.sync {
            state.currentEntitlementsCallCount += 1
            return state.currentEntitlements
        }
    }

    nonisolated func unfinished() async -> [StoreKitTransactionPayload] {
        queue.sync {
            state.unfinishedCallCount += 1
            return state.unfinished
        }
    }

    nonisolated func sync() async throws {
        queue.sync { state.syncCallCount += 1 }
    }

    func setCurrentEntitlements(_ payloads: [StoreKitTransactionPayload]) {
        queue.sync { state.currentEntitlements = payloads }
    }

    func setUnfinished(_ payloads: [StoreKitTransactionPayload]) {
        queue.sync { state.unfinished = payloads }
    }

    func sendUpdate(_ payload: StoreKitTransactionPayload) {
        updateContinuation.yield(payload)
    }

    func finishUpdates() {
        updateContinuation.finish()
    }

    func resetSequenceCallCounts() {
        queue.sync {
            state.currentEntitlementsCallCount = 0
            state.unfinishedCallCount = 0
        }
    }

    func snapshot() -> Snapshot {
        queue.sync {
            Snapshot(
                updatesCallCount: state.updatesCallCount,
                currentEntitlementsCallCount: state.currentEntitlementsCallCount,
                unfinishedCallCount: state.unfinishedCallCount,
                syncCallCount: state.syncCallCount
            )
        }
    }
}

private final class ResolverTestClock: Sendable {
    private let elapsed = Mutex<[TimeInterval]>([])
    var intervals: [TimeInterval] { elapsed.withLock { $0 } }
    var now: TimeInterval { intervals.reduce(0, +) }
    func advance(_ seconds: TimeInterval) { elapsed.withLock { $0.append(seconds) } }
}

private actor StoreKitEnumerationGate {
    private var released = false
    private var operation: CheckedContinuation<Void, Never>?
    private var startedWaiter: CheckedContinuation<Void, Never>?

    func suspend() async {
        guard !released else { return }
        await withCheckedContinuation { continuation in
            operation = continuation
            startedWaiter?.resume()
            startedWaiter = nil
        }
    }

    func waitForStart() async {
        guard operation == nil else { return }
        await withCheckedContinuation { startedWaiter = $0 }
    }

    func suspendOnce() async throws {
        guard operation == nil, !released else { throw URLError(.timedOut) }
        await suspend()
    }

    func waitForStart(timeout: Duration) async throws {
        let deadline = ContinuousClock.now.advanced(by: timeout)
        while operation == nil {
            guard ContinuousClock.now < deadline else {
                release()
                throw URLError(.timedOut)
            }
            try await Task.sleep(for: .milliseconds(1))
        }
    }

    func release() {
        released = true
        operation?.resume()
        operation = nil
    }
}

private actor VerificationRecorder {
    private(set) var callCount = 0
    private var shouldFail: Bool
    private let delay: Duration?
    private var failure: APIError?

    init(shouldFail: Bool = false, delay: Duration? = nil, failure: APIError? = nil) {
        self.shouldFail = shouldFail
        self.delay = delay
        self.failure = failure
    }

    func verify(
        signedTransactionInfo: String,
        transactionId: String
    ) async throws -> AppleTransactionVerifyResponse {
        callCount += 1
        if let delay {
            try await Task.sleep(for: delay)
        }
        if let failure { throw failure }
        if shouldFail {
            throw BillingServiceError.backendVerificationFailed("Verification failed.")
        }
        return AppleTransactionVerifyResponse(
            provider: "apple",
            productCode: "kanban_tasker",
            planCode: "personal_monthly",
            status: "active",
            fulfilled: true,
            entitlementActive: true,
            transactionId: transactionId
        )
    }

    func setShouldFail(_ value: Bool) {
        shouldFail = value
    }

    func setFailure(_ value: APIError?) {
        failure = value
    }

    func resetCallCount() {
        callCount = 0
    }
}

private actor LiveVerificationHarness {
    private var failure: BillingServiceError?

    init(failure: BillingServiceError?) {
        self.failure = failure
    }

    func verify(
        signedTransactionInfo: String,
        transactionId: String
    ) async throws -> AppleTransactionVerifyResponse {
        if let failure {
            throw failure
        }
        return AppleTransactionVerifyResponse(
            provider: "apple",
            productCode: "kanban_tasker",
            planCode: "personal_monthly",
            status: "active",
            fulfilled: true,
            entitlementActive: true,
            transactionId: transactionId
        )
    }

    func setFailure(_ failure: BillingServiceError?) {
        self.failure = failure
    }
}

@MainActor
private final class ResolutionFixture: AppleTransactionServicing {
    var verifiedProofs: [String] = []
    var groupOutcomes: [String: String] = [:]
    var afterApply: [String: String] = [:]
    var returnedID = "period"
    var steps: [String]
    var calls: [String] = []
    var defect = ""
    var ambiguous = false
    var verifyDelay: AppleResolutionReadDelay?
    var resolveDelays: [AppleResolutionReadDelay] = []
    var rateLimitAtResolution: Int?
    var statusUnavailableFor: String?
    var delayAfterVerify = false
    var resolveGate: StoreKitEnumerationGate?
    var contextGate: StoreKitEnumerationGate?
    var contextFailure: APIError?
    var overrideContext: ApplePurchaseContextResponse?
    var readUnavailable = false
    var overrideID: String?
    var recoveryConflict: String?
    var expectedProof = "signed-period"
    var mismatch = false
    let product: String
    let type: String
    let active: Bool
    let token = UUID()
    init(_ steps: [String], product: String, type: String, active: Bool) {
        self.steps = steps; self.product = product; self.type = type; self.active = active
    }
    func getApplePurchaseContext() async throws -> ApplePurchaseContextResponse {
        calls.append("context")
        await contextGate?.suspend()
        if let contextFailure { throw contextFailure }
        if let overrideContext { return overrideContext }
        return .init(appAccountToken: token, resolutionVersion: 1, accountScope: "42", recoveryEnvironments: ["sandbox"])
    }
    func resolveAppleTransaction(_ proof: AppleSignedProof) async throws -> AppleResolution {
        calls.append("resolve")
        if readUnavailable { throw URLError(.timedOut) }
        await resolveGate?.suspend()
        if let rateLimitAtResolution, calls.filter({ $0 == "resolve" }).count == rateLimitAtResolution {
            throw AppleResolutionReadDelay(seconds: 35, commandRejectedBeforeProcessing: true, isResolverRateLimit: true)
        }
        if !resolveDelays.isEmpty { throw resolveDelays.removeFirst() }
        let id = String(proof.signedTransactionInfo.dropFirst("signed-".count))
        if statusUnavailableFor == id {
            statusUnavailableFor = nil
            throw AppleResolutionReadDelay(seconds: 17, commandRejectedBeforeProcessing: false, isStatusReadUnavailable: true)
        }
        if groupOutcomes.isEmpty { XCTAssertEqual(proof.signedTransactionInfo, expectedProof) }
        let d = groupOutcomes[id] ?? (steps.count > 1 ? steps.removeFirst() : steps[0])
        return .init(version: defect == "version" ? 2 : 1, disposition: defect == "unknown" ? "future" : d,
                     finishAllowed: defect != "allow" && ["delivered", "expired_previously_delivered", "historical_delivery_acknowledged", "sandbox_test_declined"].contains(d),
                     subscriptionState: defect == "state" ? "new_state" : (active || defect == "active" ? "active" : "expired"),
                     accountScope: defect == "account" ? "43" : "42", transactionId: defect == "id" ? "another" : (overrideID ?? (groupOutcomes.isEmpty ? returnedID : id)),
                     environment: ["environment", "production"].contains(defect) ? "production" : "sandbox",
                     productId: defect == "product" ? "wrong" : product, productType: defect == "type" ? "other" : type)
    }
    func verifyAppleProof(_ proof: AppleSignedProof, accountScope: String) async throws -> AppleTransactionVerifyResponse {
        calls.append("verify")
        verifiedProofs.append(proof.signedTransactionInfo)
        if delayAfterVerify {
            resolveDelays.append(.init(seconds: 12, commandRejectedBeforeProcessing: false, isStatusReadUnavailable: true))
        }
        if let verifyDelay { throw verifyDelay }
        XCTAssertEqual(accountScope, "42")
        if mismatch { throw APIError.requestFailed(400, "Mismatch", rawBody: #"{"code":"apple_account_binding_mismatch"}"#) }
        if ambiguous { throw URLError(.timedOut) }
        return receipt
    }
    func verifyAppleTransaction(signedTransactionInfo: String?, transactionId: String?) async throws -> AppleTransactionVerifyResponse {
        XCTFail("v1 must not use legacy acknowledgement"); return receipt
    }
    func recoverAppleSubscription(_ proof: AppleSignedProof, accountScope: String) async throws -> AppleTransactionVerifyResponse {
        calls.append("recover")
        if groupOutcomes.isEmpty { XCTAssertEqual(proof.signedTransactionInfo, expectedProof) }
        XCTAssertEqual(accountScope, "42")
        if let code = recoveryConflict { throw APIError.requestFailed(409, "Conflict", rawBody: "{\"code\":\"\(code)\"}") }
        return receipt
    }
    func applyMissedApplePurchase(_ proof: AppleSignedProof, accountScope: String) async throws -> AppleMissedPurchaseResponse {
        calls.append("apply")
        XCTAssertEqual(accountScope, "42")
        if !afterApply.isEmpty {
            groupOutcomes = afterApply
            return .init(transactionId: String(proof.signedTransactionInfo.dropFirst("signed-".count)), status: "expired", fulfilled: true, subscriptionEntitled: false)
        }
        XCTAssertEqual(proof.signedTransactionInfo, "signed-period")
        if ambiguous { throw URLError(.timedOut) }
        return .init(transactionId: returnedID, status: "expired", fulfilled: true, subscriptionEntitled: false)
    }
    private var receipt: AppleTransactionVerifyResponse {
        .init(provider: "apple", productCode: "kanban_tasker", planCode: "personal_monthly", status: "active", fulfilled: true)
    }
}

private final class LockedCounter: @unchecked Sendable {
    private let queue = DispatchQueue(label: "StoreKitTransactionCoordinatorTests.counter")
    private var count = 0

    var value: Int {
        queue.sync { count }
    }

    func increment() {
        queue.sync { count += 1 }
    }
}
