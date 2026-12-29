import XCTest
@testable import KanbanTasker

@MainActor
final class AccountDeletionCoordinatorTests: XCTestCase {
    func testFiveSecondPendingObservationStopsAtTwelveReadsAndSixtySeconds() async {
        let api = DeletionTransportStub()
        let pending = AccountDeletionOperation(state: "pending", deleted: false, failureCode: nil,
            retryAfterSeconds: 5, statusReceipt: "opaque-status-receipt", operationId: "42")
        api.currentValue = pending
        api.statusValue = pending
        var clock = Date()
        var waits: [Int] = []
        let subject = AccountDeletionCoordinator(api: api, persistence: DeletionRecoveryStub(), ownsContext: { true },
            now: { clock }, sleep: { waits.append($0); clock = clock.addingTimeInterval(TimeInterval($0)) })
        await subject.restore()
        await subject.poll()
        XCTAssertEqual(api.statusCalls, 12)
        XCTAssertEqual(waits.reduce(0, +), 60)
        XCTAssertFalse(subject.isObserving)
        XCTAssertFalse(subject.isComplete)
        XCTAssertEqual(api.beginCalls, 0)
    }

    func testRestoredReceiptWaitsForCooldownThenConfirmsCompletionWithoutAnotherDelete() async {
        let api = DeletionTransportStub()
        api.statusValue = AccountDeletionOperation(state: "completed", deleted: true, failureCode: nil,
            retryAfterSeconds: 0, statusReceipt: nil, operationId: "42")
        let storage = DeletionRecoveryStub()
        var clock = Date()
        storage.value = .init(receipt: "opaque-status-receipt", requestMayHaveBeenAccepted: true,
            operationID: "42", receiptAcknowledged: true, nextCheckAt: clock.addingTimeInterval(5))
        var waits: [Int] = []
        let subject = AccountDeletionCoordinator(api: api, persistence: storage, ownsContext: { true },
            now: { clock }, sleep: { waits.append($0); clock = clock.addingTimeInterval(TimeInterval($0)) })
        await subject.restore()
        XCTAssertEqual(api.statusCalls, 0)
        await subject.poll()
        XCTAssertEqual(waits, [5])
        XCTAssertTrue(subject.isComplete)
        XCTAssertEqual(api.statusCalls, 1)
        XCTAssertEqual(api.beginCalls, 0)
        XCTAssertNotNil(storage.value?.completedOperationID)
        await subject.refresh()
        XCTAssertEqual(api.statusCalls, 1)
        XCTAssertTrue(subject.isComplete)
    }

    func testOwnerChangeDuringScheduledWaitStopsObservation() async {
        let api = DeletionTransportStub()
        api.currentValue = api.pending
        var owns = true
        let subject = AccountDeletionCoordinator(api: api, persistence: DeletionRecoveryStub(), ownsContext: { owns },
            sleep: { _ in owns = false })
        await subject.restore()
        await subject.poll()
        XCTAssertEqual(api.statusCalls, 0)
        XCTAssertFalse(subject.isObserving)
        XCTAssertFalse(subject.isComplete)
    }

    func testPendingKeepsRecoveryAndBoundsPollingWithoutResubmitting() async {
        let api = DeletionTransportStub()
        let storage = DeletionRecoveryStub()
        var delays: [Int] = []
        var now = Date()
        let subject = AccountDeletionCoordinator(api: api, persistence: storage, ownsContext: { true }, now: { now },
            sleep: { delays.append($0); now = now.addingTimeInterval(TimeInterval($0)) })
        await subject.restore()
        await subject.start(.init(confirmation: "DELETE", saveLocalFirst: false))
        await subject.poll()
        XCTAssertFalse(subject.isComplete)
        XCTAssertEqual(api.beginCalls, 1)
        XCTAssertEqual(api.statusCalls, 2)
        XCTAssertEqual(delays, [30, 30])
        XCTAssertEqual(storage.value?.receipt, "opaque-status-receipt")
        XCTAssertFalse(subject.canStart)
    }

    func testFailedCapabilityNeverFallsBackToLegacy() async {
        for status in [401, 403, 429, 503] {
            let api = DeletionTransportStub()
            api.capabilityFailure = AccountDeletionClientError.unavailable(status)
            let subject = AccountDeletionCoordinator(api: api, persistence: DeletionRecoveryStub(), ownsContext: { true })
            await subject.restore()
            await subject.start(.init(confirmation: "DELETE", saveLocalFirst: false))
            XCTAssertEqual(api.legacyCalls, 0)
            XCTAssertEqual(api.beginCalls, 0)
            XCTAssertFalse(subject.canStart)
        }
    }

    func testLostBeginResponsePersistsMarkerAndRestartReadsCurrentWithoutReplaying() async {
        let api = DeletionTransportStub()
        let storage = DeletionRecoveryStub()
        api.beginFailure = AccountDeletionClientError.unavailable(503)
        let subject = AccountDeletionCoordinator(api: api, persistence: storage, ownsContext: { true })
        await subject.restore()
        await subject.start(.init(confirmation: "DELETE", appleAuthorizationCode: "one-use", saveLocalFirst: false))
        XCTAssertTrue(storage.value?.requestMayHaveBeenAccepted == true)
        XCTAssertTrue(subject.hasUncertainRequest)
        api.currentValue = api.pending
        let restored = AccountDeletionCoordinator(api: api, persistence: storage, ownsContext: { true })
        await restored.restore()
        XCTAssertEqual(restored.operation?.state, "pending")
        XCTAssertEqual(api.beginCalls, 1)
    }

    func testAlreadyOpenConfirmationCannotRepeatAnotherWindowsUncertainRequest() async {
        let api = DeletionTransportStub(), storage = DeletionRecoveryStub()
        let first = AccountDeletionCoordinator(api: api, persistence: storage, ownsContext: { true })
        let second = AccountDeletionCoordinator(api: api, persistence: storage, ownsContext: { true })
        await first.restore()
        await second.restore()
        XCTAssertTrue(second.canStart)
        api.beginFailure = AccountDeletionClientError.unavailable(503)
        await first.start(.init(confirmation: "DELETE", saveLocalFirst: false))
        await second.start(.init(confirmation: "DELETE", saveLocalFirst: false))
        XCTAssertEqual(api.beginCalls, 1)
        XCTAssertFalse(second.canStart)
        XCTAssertTrue(second.hasUncertainRequest)
    }

    func testStalePendingStatusCannotReplaceAnotherWindowsCompletionCheckpoint() async {
        let api = DeletionTransportStub(), storage = DeletionRecoveryStub()
        storage.value = .init(receipt: "original", requestMayHaveBeenAccepted: true, operationID: "42")
        api.onStatus = {
            storage.value = .init(receipt: nil, requestMayHaveBeenAccepted: false, completedOperationID: "42")
        }
        let subject = AccountDeletionCoordinator(api: api, persistence: storage, ownsContext: { true })
        await subject.restore()
        XCTAssertTrue(subject.isComplete)
        XCTAssertEqual(storage.value?.completedOperationID, "42")
        XCTAssertNil(storage.value?.receipt)
        XCTAssertEqual(api.acknowledgeCalls, 0)
    }

    func testStorageFailurePreventsDestructiveDispatch() async {
        let api = DeletionTransportStub()
        let storage = DeletionRecoveryStub()
        let subject = AccountDeletionCoordinator(api: api, persistence: storage, ownsContext: { true })
        await subject.restore()
        storage.failWrite = true
        await subject.start(.init(confirmation: "DELETE", saveLocalFirst: false))
        XCTAssertEqual(api.beginCalls, 0)
    }

    func testMissingCurrentCannotClearUnknownInFlightBeginOrPermitAnotherStart() async {
        let api = DeletionTransportStub()
        let storage = DeletionRecoveryStub()
        api.beginFailure = AccountDeletionClientError.unavailable(503)
        let subject = AccountDeletionCoordinator(api: api, persistence: storage, ownsContext: { true })
        await subject.restore()
        await subject.start(.init(confirmation: "DELETE", saveLocalFirst: false))
        let restarted = AccountDeletionCoordinator(api: api, persistence: storage, ownsContext: { true })
        await restarted.restore()
        await restarted.refresh()
        await restarted.start(.init(confirmation: "DELETE", saveLocalFirst: false))
        XCTAssertTrue(restarted.hasUncertainRequest)
        XCTAssertFalse(restarted.canStart)
        XCTAssertTrue(storage.value?.requestMayHaveBeenAccepted == true)
        XCTAssertEqual(api.beginCalls, 1)
        XCTAssertEqual(api.acknowledgeCalls, 0)
    }

    func testReceiptIsPersistedBeforeAcknowledgementAndLostAckDoesNotRepeatBegin() async {
        let api = DeletionTransportStub()
        let storage = DeletionRecoveryStub()
        api.onAcknowledge = {
            XCTAssertEqual(storage.value?.receipt, "opaque-status-receipt")
            XCTAssertFalse(storage.value?.receiptAcknowledged == true)
        }
        api.acknowledgeFailure = AccountDeletionClientError.unavailable(503)
        let subject = AccountDeletionCoordinator(api: api, persistence: storage, ownsContext: { true })
        await subject.restore()
        await subject.start(.init(confirmation: "DELETE", saveLocalFirst: false))
        XCTAssertEqual(api.beginCalls, 1)
        XCTAssertEqual(api.acknowledgeCalls, 1)
        api.acknowledgeFailure = nil
        storage.value?.nextCheckAt = .distantPast
        let restored = AccountDeletionCoordinator(api: api, persistence: storage, ownsContext: { true })
        await restored.restore()
        XCTAssertEqual(api.beginCalls, 1)
        XCTAssertEqual(api.acknowledgeCalls, 2)
        XCTAssertTrue(storage.value?.receiptAcknowledged == true)
    }

    func testChangedOwnerRejectsLateResponseAndDoesNotClearReceipt() async {
        let api = DeletionTransportStub()
        let storage = DeletionRecoveryStub()
        var owned = true
        let subject = AccountDeletionCoordinator(api: api, persistence: storage, ownsContext: { owned })
        await subject.restore()
        api.onBegin = { owned = false }
        api.beginValue = .init(state: "completed", deleted: true, failureCode: nil, retryAfterSeconds: 0, statusReceipt: nil, operationId: "42")
        await subject.start(.init(confirmation: "DELETE", saveLocalFirst: false))
        XCTAssertFalse(subject.isComplete)
        XCTAssertTrue(storage.value?.requestMayHaveBeenAccepted == true)
    }

    func testAttentionStopsPollingAndFreshAppleResumeDoesNotBeginAgain() async {
        let api = DeletionTransportStub()
        api.currentValue = .init(state: "reauthorization_required", deleted: false, failureCode: nil, retryAfterSeconds: 0, statusReceipt: "receipt", operationId: "42")
        let subject = AccountDeletionCoordinator(api: api, persistence: DeletionRecoveryStub(), ownsContext: { true }, sleep: { _ in XCTFail("Attention must not poll") })
        await subject.restore()
        await subject.poll()
        XCTAssertEqual(api.acknowledgeCalls, 0)
        api.currentValue = nil
        await subject.resume(appleCode: "fresh-code")
        XCTAssertEqual(api.resumeCalls, 1)
        XCTAssertEqual(api.beginCalls, 0)
        XCTAssertEqual(subject.operation?.state, "pending")
    }

    func testDifferentStatusOperationPreservesOriginalReceiptWithoutCleanupOrAck() async {
        let api = DeletionTransportStub()
        let storage = DeletionRecoveryStub()
        storage.value = .init(receipt: "original-receipt", requestMayHaveBeenAccepted: true, operationID: "42")
        api.statusValue = .init(state: "completed", deleted: true, failureCode: nil,
                                retryAfterSeconds: 0, statusReceipt: nil, operationId: "different")
        let subject = AccountDeletionCoordinator(api: api, persistence: storage, ownsContext: { true })
        await subject.restore()
        XCTAssertFalse(subject.isComplete)
        XCTAssertNil(subject.operation)
        XCTAssertEqual(storage.value?.receipt, "original-receipt")
        XCTAssertEqual(storage.value?.operationID, "42")
        XCTAssertEqual(api.acknowledgeCalls, 0)
        XCTAssertFalse(subject.canStart)
    }

    func testMalformedCompletionMarkerCannotConfirmLocalCleanup() async {
        let api = DeletionTransportStub()
        let storage = DeletionRecoveryStub()
        storage.value = .init(receipt: nil, requestMayHaveBeenAccepted: false, completedOperationID: " ")
        let subject = AccountDeletionCoordinator(api: api, persistence: storage, ownsContext: { true })
        await subject.restore()
        XCTAssertFalse(subject.isComplete)
        XCTAssertEqual(api.statusCalls, 0)
        XCTAssertFalse(subject.canStart)
    }

    func testConfirmedCompletionErasesSecretAndRestartUsesNonsecretMarker() async {
        let api = DeletionTransportStub()
        let storage = DeletionRecoveryStub()
        storage.value = .init(receipt: "receipt", requestMayHaveBeenAccepted: true)
        api.statusValue = .init(state: "completed", deleted: true, failureCode: nil, retryAfterSeconds: 0, statusReceipt: nil,
                                operationId: "42", warnings: ["Manage your Apple subscription in Settings."])
        let subject = AccountDeletionCoordinator(api: api, persistence: storage, ownsContext: { true })
        await subject.restore()
        XCTAssertTrue(subject.isComplete)
        XCTAssertNil(storage.value?.receipt)
        XCTAssertEqual(storage.value?.completedOperationID, "42")
        let restored = AccountDeletionCoordinator(api: api, persistence: storage, ownsContext: { true })
        await restored.restore()
        XCTAssertTrue(restored.isComplete)
        XCTAssertTrue(restored.operation?.completionNotice.contains("Manage your Apple subscription") == true)
        XCTAssertEqual(api.statusCalls, 1)
        XCTAssertFalse(restored.canStart)
    }

    func testCooldownSurvivesManualRefreshAndRestartIncluding429() async {
        let api = DeletionTransportStub()
        let storage = DeletionRecoveryStub()
        var now = Date(timeIntervalSince1970: 1000)
        storage.value = .init(receipt: "receipt", requestMayHaveBeenAccepted: true, operationID: "42", receiptAcknowledged: true)
        let subject = AccountDeletionCoordinator(api: api, persistence: storage, ownsContext: { true }, now: { now })
        await subject.restore()
        await subject.refresh()
        let restarted = AccountDeletionCoordinator(api: api, persistence: storage, ownsContext: { true }, now: { now })
        await restarted.restore()
        XCTAssertEqual(api.statusCalls, 1)
        now = now.addingTimeInterval(31)
        api.statusFailure = AccountDeletionClientError.retryDeferred(now.addingTimeInterval(600))
        await restarted.refresh()
        XCTAssertEqual(api.statusCalls, 2)
        XCTAssertEqual(storage.value?.nextCheckAt, now.addingTimeInterval(600))
        XCTAssertEqual(storage.value?.receipt, "opaque-status-receipt")
        await restarted.refresh()
        XCTAssertEqual(api.statusCalls, 2)
        now = now.addingTimeInterval(601)
        api.statusFailure = nil
        await restarted.refresh()
        XCTAssertEqual(api.statusCalls, 3)
    }

    func testSignedOutLateReplyCannotOverwriteChangedRecordOrIndexAndNeverAcknowledges() async throws {
        for changedIndex in [false, true] {
            let api = DeletionTransportStub()
            let storage = DeletionRecoveryStub()
            storage.value = .init(receipt: "original", requestMayHaveBeenAccepted: true, operationID: "42")
            var sameIndex = true
            let scoped = try await ScopedDeletionRecoveryStore(inner: storage, ownsIndex: { sameIndex })
            api.onStatus = {
                if changedIndex { sameIndex = false }
                else { storage.value?.receipt = "newer-receipt" }
            }
            api.statusValue = .init(state: "completed", deleted: true, failureCode: nil,
                                    retryAfterSeconds: 0, statusReceipt: nil, operationId: "42")
            let subject = AccountDeletionCoordinator(api: api, persistence: scoped,
                ownsContext: { sameIndex }, acknowledgePending: false)
            await subject.restore()
            XCTAssertFalse(subject.isComplete)
            XCTAssertNil(storage.value?.completedOperationID)
            XCTAssertEqual(api.acknowledgeCalls, 0)
        }
        let api = DeletionTransportStub()
        let storage = DeletionRecoveryStub()
        storage.value = .init(receipt: "original", requestMayHaveBeenAccepted: true, operationID: "42")
        let subject = AccountDeletionCoordinator(api: api, persistence: storage,
            ownsContext: { true }, acknowledgePending: false)
        await subject.restore()
        XCTAssertEqual(subject.operation?.state, "pending")
        XCTAssertEqual(api.acknowledgeCalls, 0)
    }

    func testCleanupStopsIfSameAccountStartsNewSessionDuringCheckpoint() async throws {
        let storage = DeletionRecoveryStub()
        storage.value = .init(receipt: nil, requestMayHaveBeenAccepted: false, completedOperationID: "42")
        var generation = 1
        storage.afterWrite = { generation += 1 }
        do {
            _ = try await AccountDeletionLocalCleanup.finish(accountID: 7, persistence: storage,
                ownsSession: { generation == 1 }, currentAccountID: { 7 },
                clearSession: { _ in XCTFail("Must not erase a newer session") },
                cleanup: { _ in XCTFail("Must not reset a newer session") })
            XCTFail("Expected ownership change")
        } catch AccountDeletionClientError.ownershipChanged { }
        XCTAssertEqual(storage.value?.cleanupStarted, true)
    }

    func testConfirmedCleanupRestartsAfterSessionErasureAndCannotClearReplacementAccount() async throws {
        let storage = DeletionRecoveryStub()
        storage.value = .init(receipt: nil, requestMayHaveBeenAccepted: false, completedOperationID: "42",
                              completionWarnings: ["Provider warning"])
        var account: Int? = 7
        do {
            _ = try await AccountDeletionLocalCleanup.finish(accountID: 7, persistence: storage,
            currentAccountID: { account }, clearSession: { _ in account = nil },
            cleanup: { _ in throw AccountDeletionClientError.secureStorage })
            XCTFail("Cleanup failure must propagate")
        } catch AccountDeletionClientError.secureStorage { }
        XCTAssertNil(account)
        XCTAssertTrue(storage.value?.cleanupStarted == true)
        var cleanups = 0
        account = 8
        let replaced = try await AccountDeletionLocalCleanup.finish(accountID: 7, persistence: storage,
            currentAccountID: { account }, clearSession: { _ in XCTFail("Do not clear replacement") },
            cleanup: { _ in cleanups += 1 })
        XCTAssertFalse(replaced)
        XCTAssertEqual(cleanups, 0)
        account = nil
        let finished = try await AccountDeletionLocalCleanup.finish(accountID: 7, persistence: storage,
            currentAccountID: { account }, clearSession: { _ in XCTFail("No provider/session action on restart") },
            cleanup: { notice in XCTAssertTrue(notice.contains("Provider warning")); cleanups += 1 })
        XCTAssertTrue(finished)
        XCTAssertEqual(cleanups, 1)
        XCTAssertNil(storage.value)
    }
}

@MainActor
private final class DeletionRecoveryStub: AccountDeletionRecoveryStoring {
    var value: AccountDeletionRecoveryRecord?
    var failWrite = false
    var afterWrite: (() -> Void)?
    func read() throws -> AccountDeletionRecoveryRecord? { value }
    func write(_ record: AccountDeletionRecoveryRecord) throws {
        if failWrite { throw AccountDeletionClientError.secureStorage }
        value = record
        afterWrite?()
    }
    func clear() throws { value = nil }
}

@MainActor
private final class DeletionTransportStub: AccountDeletionTransport {
    let pending = AccountDeletionOperation(state: "pending", deleted: false, failureCode: nil, retryAfterSeconds: 30, statusReceipt: "opaque-status-receipt", operationId: "42")
    var capabilityFailure: Error?
    var beginFailure: Error?
    var currentValue: AccountDeletionOperation?
    var beginValue: AccountDeletionOperation?
    var statusValue: AccountDeletionOperation?
    var statusFailure: Error?
    var onStatus: (() -> Void)?
    var onBegin: (() -> Void)?
    var onAcknowledge: (() -> Void)?
    var acknowledgeFailure: Error?
    var acknowledgeCalls = 0
    var beginCalls = 0
    var statusCalls = 0
    var legacyCalls = 0
    var resumeCalls = 0
    func supportsDurableDeletion() async throws -> Bool {
        if let capabilityFailure { throw capabilityFailure }
        return true
    }
    func current() async throws -> AccountDeletionOperation? { currentValue }
    func begin(_ request: AccountDeletionRequest) async throws -> AccountDeletionOperation {
        beginCalls += 1
        onBegin?()
        if let beginFailure { throw beginFailure }
        return beginValue ?? pending
    }
    func status(receipt: String) async throws -> AccountDeletionOperation {
        statusCalls += 1
        onStatus?()
        if let statusFailure { throw statusFailure }
        return statusValue ?? pending
    }
    func acknowledge(receipt: String) async throws -> AccountDeletionOperation {
        acknowledgeCalls += 1
        onAcknowledge?()
        if let acknowledgeFailure { throw acknowledgeFailure }
        return currentValue ?? pending
    }
    func reauthorize(appleCode: String) async throws -> AccountDeletionOperation { resumeCalls += 1; return pending }
    func legacyDelete(_ request: AccountDeletionRequest) async throws -> AccountDeletionResult {
        legacyCalls += 1
        throw AccountDeletionClientError.unavailable(500)
    }
}
