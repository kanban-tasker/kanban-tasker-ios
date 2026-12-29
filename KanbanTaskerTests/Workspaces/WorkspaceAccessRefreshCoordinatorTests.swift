import XCTest
@testable import KanbanTasker

@MainActor
final class WorkspaceAccessRefreshCoordinatorTests: XCTestCase {
    func testFreshForegroundSkipsWhileInitialTriggerStillRuns() async {
        let clock = WorkspaceAccessRefreshTestClock()
        let coordinator = makeCoordinator(clock: clock)
        var operationCount = 0

        let firstResult = await coordinator.refresh(trigger: .foreground) {
            operationCount += 1
            return true
        }

        clock.advance(by: 29)
        let foregroundResult = await coordinator.refresh(trigger: .foreground) {
            operationCount += 1
            return true
        }
        let initialResult = await coordinator.refresh(trigger: .initial) {
            operationCount += 1
            return true
        }

        XCTAssertTrue(firstResult)
        XCTAssertTrue(foregroundResult)
        XCTAssertTrue(initialResult)
        XCTAssertEqual(operationCount, 2)
    }

    func testForegroundRefreshRunsAtFreshnessBoundary() async {
        let clock = WorkspaceAccessRefreshTestClock()
        let coordinator = makeCoordinator(clock: clock)
        var operationCount = 0

        _ = await coordinator.refresh(trigger: .foreground) {
            operationCount += 1
            return true
        }
        clock.advance(by: 30)
        _ = await coordinator.refresh(trigger: .foreground) {
            operationCount += 1
            return true
        }

        XCTAssertEqual(operationCount, 2)
    }

    func testExplicitAndBillingRevisionTriggersBypassFreshness() async {
        let clock = WorkspaceAccessRefreshTestClock()
        let coordinator = makeCoordinator(clock: clock)
        var operationCount = 0

        _ = await coordinator.refresh(trigger: .foreground) {
            operationCount += 1
            return true
        }
        _ = await coordinator.refresh(trigger: .explicit) {
            operationCount += 1
            return true
        }
        _ = await coordinator.refresh(trigger: .billingRevision(1)) {
            operationCount += 1
            return true
        }

        XCTAssertEqual(operationCount, 3)
    }

    func testSuppressedRefreshDoesNotRunOrAdvanceFreshness() async {
        let clock = WorkspaceAccessRefreshTestClock()
        let coordinator = makeCoordinator(clock: clock)
        var operationCount = 0

        let suppressedResult = await coordinator.refresh(
            trigger: .foreground,
            isSuppressed: true
        ) {
            operationCount += 1
            return true
        }
        let nextResult = await coordinator.refresh(trigger: .foreground) {
            operationCount += 1
            return true
        }

        XCTAssertFalse(suppressedResult)
        XCTAssertTrue(nextResult)
        XCTAssertEqual(operationCount, 1)
    }

    func testOnlySuccessfulRefreshStartsFreshnessWindow() async {
        let clock = WorkspaceAccessRefreshTestClock()
        let coordinator = makeCoordinator(clock: clock)
        var operationCount = 0

        let failedResult = await coordinator.refresh(trigger: .foreground) {
            operationCount += 1
            return false
        }
        let successfulResult = await coordinator.refresh(trigger: .foreground) {
            operationCount += 1
            return true
        }
        let freshResult = await coordinator.refresh(trigger: .foreground) {
            operationCount += 1
            return true
        }

        XCTAssertFalse(failedResult)
        XCTAssertTrue(successfulResult)
        XCTAssertTrue(freshResult)
        XCTAssertEqual(operationCount, 2)
    }

    func testFailedCycleClearsOlderFreshness() async {
        let clock = WorkspaceAccessRefreshTestClock()
        let coordinator = makeCoordinator(clock: clock)
        var operationCount = 0

        _ = await coordinator.refresh(trigger: .foreground) {
            operationCount += 1
            return true
        }
        clock.advance(by: 10)
        let failedResult = await coordinator.refresh(trigger: .explicit) {
            operationCount += 1
            return false
        }
        let retryResult = await coordinator.refresh(trigger: .foreground) {
            operationCount += 1
            return true
        }

        XCTAssertFalse(failedResult)
        XCTAssertTrue(retryResult)
        XCTAssertEqual(operationCount, 3)
    }

    func testSecondSceneInitialDoesNotRenewExpiredFreshness() async {
        let clock = WorkspaceAccessRefreshTestClock()
        let coordinator = makeCoordinator(clock: clock)
        var initialOperationCount = 0
        var foregroundOperationCount = 0

        _ = await coordinator.refresh(trigger: .initial) {
            initialOperationCount += 1
            return true
        }
        clock.advance(by: 31)
        _ = await coordinator.refresh(trigger: .initial) {
            initialOperationCount += 1
            return true
        }
        _ = await coordinator.refresh(trigger: .foreground) {
            foregroundOperationCount += 1
            return true
        }

        XCTAssertEqual(initialOperationCount, 1)
        XCTAssertEqual(foregroundOperationCount, 1)
    }

    func testSecondSceneBootstrapJoinsUnfinishedInitialAccessDecision() async {
        let coordinator = makeCoordinator(clock: WorkspaceAccessRefreshTestClock())
        let gate = WorkspaceAccessRefreshOperationGate(result: false)
        let first = Task {
            await coordinator.refresh(trigger: .initial) { await gate.run() }
        }
        await gate.waitUntilEntered()
        var joinedResult: Bool?
        var secondStarted = false
        let second = Task {
            secondStarted = true
            joinedResult = await coordinator.refresh(trigger: .initial) {
                XCTFail("A second scene should join, not start a new read")
                return true
            }
        }
        while !secondStarted { await Task.yield() }
        XCTAssertNil(joinedResult)
        await gate.resume()
        let firstResult = await first.value
        await second.value
        XCTAssertFalse(firstResult)
        XCTAssertEqual(joinedResult, false)
    }

    #if os(iOS)
    func testClosingNewestWindowDoesNotStrandSharedForegroundCheck() async throws {
        PushNotificationAppDelegate.clearPendingNotificationDelivery()
        defer { PushNotificationAppDelegate.clearPendingNotificationDelivery() }
        let coordinator = makeCoordinator(clock: WorkspaceAccessRefreshTestClock())
        let gate = WorkspaceAccessRefreshOperationGate()
        let older = try XCTUnwrap(PushNotificationAppDelegate.beginForegroundAccessCheck(isSceneActive: true))
        let first = Task {
            await PushNotificationAppDelegate.verifyForegroundAccess(ticket: older, storeKitIsBusy: { false }) { _ in
                _ = await coordinator.refresh(trigger: .initial) { await gate.run() }
            }
        }
        await gate.waitUntilEntered()

        let current = try XCTUnwrap(PushNotificationAppDelegate.beginForegroundAccessCheck(isSceneActive: true))
        var waiting = false
        let second = Task {
            await PushNotificationAppDelegate.verifyForegroundAccess(ticket: current, storeKitIsBusy: { false }) { _ in
                waiting = true
                _ = await coordinator.refresh(trigger: .initial) {
                    XCTFail("Windows share one access decision")
                    return false
                }
            }
        }
        while !waiting { await Task.yield() }
        second.cancel()
        XCTAssertFalse(PushNotificationAppDelegate.isForegroundReady)
        await gate.resume()
        await first.value
        await second.value
        XCTAssertTrue(PushNotificationAppDelegate.isForegroundReady)
    }
    #endif

    func testExternalAuthoritativeCompletionRefreshesForegroundFreshness() async {
        let clock = WorkspaceAccessRefreshTestClock()
        let coordinator = makeCoordinator(clock: clock)
        var operationCount = 0

        coordinator.align(toAccountSessionGeneration: 51)
        coordinator.noteExternalAuthoritativeCycleCompleted(
            forAccountSessionGeneration: 51
        )
        let result = await coordinator.refresh(trigger: .foreground) {
            operationCount += 1
            return true
        }

        XCTAssertTrue(result)
        XCTAssertEqual(operationCount, 0)
    }

    func testExternalCompletionCannotMakeActiveFailedCycleFresh() async {
        let clock = WorkspaceAccessRefreshTestClock()
        let coordinator = makeCoordinator(clock: clock)
        let gate = WorkspaceAccessRefreshOperationGate(result: false)
        var retryOperationCount = 0

        coordinator.align(toAccountSessionGeneration: 61)
        let failedCycle = Task { @MainActor in
            await coordinator.refresh(trigger: .foreground) {
                await gate.run()
            }
        }
        await gate.waitUntilEntered()
        coordinator.noteExternalAuthoritativeCycleCompleted(
            forAccountSessionGeneration: 61
        )
        await gate.resume()

        let failedCycleResult = await failedCycle.value
        XCTAssertFalse(failedCycleResult)
        _ = await coordinator.refresh(trigger: .foreground) {
            retryOperationCount += 1
            return true
        }
        XCTAssertEqual(retryOperationCount, 1)
    }

    func testConcurrentTriggersJoinOneRefreshFlight() async {
        let clock = WorkspaceAccessRefreshTestClock()
        let coordinator = makeCoordinator(clock: clock)
        let gate = WorkspaceAccessRefreshOperationGate()
        var joinedOperationRan = false

        let first = Task { @MainActor in
            await coordinator.refresh(trigger: .foreground) {
                await gate.run()
            }
        }
        await gate.waitUntilEntered()

        let joined = Task { @MainActor in
            await coordinator.refresh(trigger: .foreground) {
                joinedOperationRan = true
                return true
            }
        }
        await Task.yield()

        XCTAssertTrue(coordinator.isRefreshing)
        XCTAssertFalse(joinedOperationRan)

        await gate.resume()
        let results = await (first.value, joined.value)

        XCTAssertTrue(results.0)
        XCTAssertTrue(results.1)
        XCTAssertFalse(joinedOperationRan)
        XCTAssertFalse(coordinator.isRefreshing)
        let operationCount = await gate.callCount
        XCTAssertEqual(operationCount, 1)
    }

    func testPostStoreKitRefreshCannotReusePrePurchaseDecision() async {
        for previous in [WorkspaceAccessRefreshTrigger.explicit, .postStoreKit(1), .postStoreKit(2)] {
            let coordinator = makeCoordinator(clock: WorkspaceAccessRefreshTestClock())
            let gate = WorkspaceAccessRefreshOperationGate(result: true)
            let old = Task {
                await coordinator.refresh(trigger: previous) { await gate.run() }
            }
            await gate.waitUntilEntered()
            var started = false
            var freshReads = 0
            let retry = Task {
                started = true
                return await coordinator.refresh(trigger: .postStoreKit(2)) {
                    freshReads += 1
                    return false
                }
            }
            while !started { await Task.yield() }
            await gate.resume()
            let previousResult = await old.value
            let result = await retry.value
            XCTAssertTrue(previousResult)
            let samePurchase = previous == .postStoreKit(2)
            XCTAssertEqual(freshReads, samePurchase ? 0 : 1)
            XCTAssertEqual(result, samePurchase, "Only the same post-purchase decision may be reused")
        }
    }

    func testExplicitTriggerFollowingAutomaticFlightRunsOneForcedFollowUp() async {
        let clock = WorkspaceAccessRefreshTestClock()
        let coordinator = makeCoordinator(clock: clock)
        let gate = WorkspaceAccessRefreshOperationGate()
        var explicitOperationCount = 0

        let automatic = Task { @MainActor in
            await coordinator.refresh(trigger: .foreground) {
                await gate.run()
            }
        }
        await gate.waitUntilEntered()

        let explicit = Task { @MainActor in
            await coordinator.refresh(trigger: .explicit) {
                explicitOperationCount += 1
                return true
            }
        }
        await gate.resume()

        let automaticResult = await automatic.value
        let explicitResult = await explicit.value
        XCTAssertTrue(automaticResult)
        XCTAssertTrue(explicitResult)
        XCTAssertEqual(explicitOperationCount, 1)
        let automaticOperationCount = await gate.callCount
        XCTAssertEqual(automaticOperationCount, 1)
    }

    func testNewBillingRevisionFollowingActiveRevisionRunsOneFollowUp() async {
        let clock = WorkspaceAccessRefreshTestClock()
        let coordinator = makeCoordinator(clock: clock)
        let gate = WorkspaceAccessRefreshOperationGate()
        var newerRevisionOperationCount = 0

        let olderRevision = Task { @MainActor in
            await coordinator.refresh(trigger: .billingRevision(17)) {
                await gate.run()
            }
        }
        await gate.waitUntilEntered()

        let newerRevision = Task { @MainActor in
            await coordinator.refresh(trigger: .billingRevision(18)) {
                newerRevisionOperationCount += 1
                return true
            }
        }
        await gate.resume()

        let olderResult = await olderRevision.value
        let newerResult = await newerRevision.value
        XCTAssertTrue(olderResult)
        XCTAssertTrue(newerResult)
        XCTAssertEqual(newerRevisionOperationCount, 1)
    }

    func testSameBillingRevisionJoinsWithoutFollowUp() async {
        let clock = WorkspaceAccessRefreshTestClock()
        let coordinator = makeCoordinator(clock: clock)
        let gate = WorkspaceAccessRefreshOperationGate()
        var joinedOperationRan = false

        let first = Task { @MainActor in
            await coordinator.refresh(trigger: .billingRevision(23)) {
                await gate.run()
            }
        }
        await gate.waitUntilEntered()

        let joined = Task { @MainActor in
            await coordinator.refresh(trigger: .billingRevision(23)) {
                joinedOperationRan = true
                return true
            }
        }
        await gate.resume()

        let firstResult = await first.value
        let joinedResult = await joined.value
        XCTAssertTrue(firstResult)
        XCTAssertTrue(joinedResult)
        XCTAssertFalse(joinedOperationRan)
    }

    func testResetClearsFreshnessForANewAccountOrConfiguration() async {
        let clock = WorkspaceAccessRefreshTestClock()
        let coordinator = makeCoordinator(clock: clock)
        var operationCount = 0

        _ = await coordinator.refresh(trigger: .foreground) {
            operationCount += 1
            return true
        }
        coordinator.reset()
        _ = await coordinator.refresh(trigger: .foreground) {
            operationCount += 1
            return true
        }

        XCTAssertEqual(operationCount, 2)
    }

    func testAccountSessionGenerationChangeClearsFreshness() async {
        let clock = WorkspaceAccessRefreshTestClock()
        let coordinator = makeCoordinator(clock: clock)
        var operationCount = 0

        coordinator.align(toAccountSessionGeneration: 41)
        _ = await coordinator.refresh(trigger: .foreground) {
            operationCount += 1
            return true
        }
        coordinator.align(toAccountSessionGeneration: 42)
        _ = await coordinator.refresh(trigger: .foreground) {
            operationCount += 1
            return true
        }

        XCTAssertEqual(operationCount, 2)
    }

    func testResetInvalidatesAnActiveFlightWithoutMakingItFresh() async {
        let clock = WorkspaceAccessRefreshTestClock()
        let coordinator = makeCoordinator(clock: clock)
        let gate = WorkspaceAccessRefreshOperationGate()
        var replacementOperationCount = 0

        let stale = Task { @MainActor in
            await coordinator.refresh(trigger: .foreground) {
                await gate.run()
            }
        }
        await gate.waitUntilEntered()
        coordinator.reset()
        await gate.resume()

        let staleResult = await stale.value
        XCTAssertFalse(staleResult)

        let replacementResult = await coordinator.refresh(trigger: .foreground) {
            replacementOperationCount += 1
            return true
        }

        XCTAssertTrue(replacementResult)
        XCTAssertEqual(replacementOperationCount, 1)
    }

    private func makeCoordinator(
        clock: WorkspaceAccessRefreshTestClock
    ) -> WorkspaceAccessRefreshCoordinator {
        WorkspaceAccessRefreshCoordinator(
            freshnessInterval: 30,
            now: { clock.now }
        )
    }
}

@MainActor
private final class WorkspaceAccessRefreshTestClock {
    private(set) var now = Date(timeIntervalSince1970: 1_000)

    func advance(by interval: TimeInterval) {
        now = now.addingTimeInterval(interval)
    }
}

private actor WorkspaceAccessRefreshOperationGate {
    private(set) var callCount = 0
    private let result: Bool
    private var enteredContinuation: CheckedContinuation<Void, Never>?
    private var operationContinuation: CheckedContinuation<Void, Never>?

    init(result: Bool = true) {
        self.result = result
    }

    func run() async -> Bool {
        callCount += 1
        enteredContinuation?.resume()
        enteredContinuation = nil
        await withCheckedContinuation { continuation in
            operationContinuation = continuation
        }
        return result
    }

    func waitUntilEntered() async {
        guard callCount == 0 else { return }
        await withCheckedContinuation { continuation in
            enteredContinuation = continuation
        }
    }

    func resume() {
        operationContinuation?.resume()
        operationContinuation = nil
    }
}
