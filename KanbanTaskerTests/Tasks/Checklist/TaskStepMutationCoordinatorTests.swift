import XCTest
@testable import KanbanTasker

@MainActor
final class TaskStepMutationCoordinatorTests: XCTestCase {
    private let key = TaskStepMutationCoordinator.Key(account: "A", workspaceID: 7, taskID: 9)
    private var step: TaskStep { TaskStep(id: 1, taskId: 9, title: "Current", isComplete: false, position: 5) }

    func testUncertainWriteMustReconcileBeforeNextExplicitIntentAndNeverReplays() async throws {
        let coordinator = TaskStepMutationCoordinator()
        var writes = 0
        var reads = 0
        do {
            _ = try await coordinator.perform(key: key, stepID: 1, isCurrent: { true }, reconcile: { _ in
                XCTFail("No uncertain outcome yet")
            }, write: {
                writes += 1
                throw URLError(.timedOut)
            })
            XCTFail("Expected timeout")
        } catch { }

        _ = try await coordinator.perform(key: key, stepID: 1, isCurrent: { true }, reconcile: { id in
            reads += 1
            XCTAssertEqual(id, 1)
        }, write: {
            XCTAssertEqual(reads, 1)
            writes += 1
            return self.step
        })
        XCTAssertEqual(writes, 2)
    }

    func testFailedReconciliationBlocksWriteAndRetainsUncertainty() async throws {
        let coordinator = TaskStepMutationCoordinator()
        do {
            _ = try await coordinator.perform(key: key, stepID: 1, isCurrent: { true }, reconcile: { _ in }, write: {
                throw APIError.requestFailed(503, "Response lost")
            })
        } catch { }
        for _ in 0..<2 {
            do {
                _ = try await coordinator.perform(key: key, stepID: 1, isCurrent: { true }, reconcile: { _ in
                    throw URLError(.notConnectedToInternet)
                }, write: { XCTFail("Must reconcile first"); return self.step })
                XCTFail("Read must fail")
            } catch { }
        }
    }

    func testDeletedUncertainRowDoesNotPermanentlyBlockOtherRows() async throws {
        let coordinator = TaskStepMutationCoordinator()
        do {
            _ = try await coordinator.perform(key: key, stepID: 1, isCurrent: { true }, reconcile: { _ in }, write: {
                throw URLError(.timedOut)
            })
        } catch { }

        do {
            _ = try await coordinator.perform(key: key, stepID: 2, isCurrent: { true }, reconcile: { _ in
                throw APIError.requestFailed(404, "Step no longer exists")
            }, write: { XCTFail("Do not dispatch during failed reconciliation"); return self.step })
            XCTFail("Report the missing row")
        } catch { XCTAssertEqual((error as? APIError)?.statusCode, 404) }

        var second = step
        second.id = 2
        let receipt = try await coordinator.perform(key: key, stepID: 2, isCurrent: { true }, reconcile: { _ in
            XCTFail("The missing row is no longer uncertain")
        }, write: { second })
        XCTAssertEqual(receipt.id, 2)
    }

    func testDefiniteConflictDoesNotCreateUncertainReplayOrBlockOtherFields() async throws {
        let coordinator = TaskStepMutationCoordinator()
        do {
            _ = try await coordinator.perform(key: key, stepID: 1, isCurrent: { true }, reconcile: { _ in }, write: {
                throw APIError.requestFailed(409, "Title changed")
            })
        } catch { }
        _ = try await coordinator.perform(key: key, stepID: 1, isCurrent: { true }, reconcile: { _ in
            XCTFail("Definite rejection is not uncertain")
        }, write: { self.step })
    }

    func testRetiredOwnerCannotDispatchAfterUncertainRead() async throws {
        let coordinator = TaskStepMutationCoordinator()
        var current = true
        do {
            _ = try await coordinator.perform(key: key, stepID: 1, isCurrent: { current }, reconcile: { _ in }, write: {
                throw URLError(.timedOut)
            })
        } catch { }
        do {
            _ = try await coordinator.perform(key: key, stepID: 1, isCurrent: { current }, reconcile: { _ in
                current = false
            }, write: { XCTFail("Retired owner"); return self.step })
            XCTFail("Expected cancellation")
        } catch { XCTAssertTrue(error is CancellationError) }
    }

    func testMutationsSerializeAcrossDifferentRowsOfSameChecklist() async throws {
        let coordinator = TaskStepMutationCoordinator()
        let gate = FieldMutationGate()
        var order: [Int] = []
        let first = Task {
            try await coordinator.perform(key: key, stepID: 1, isCurrent: { true }, reconcile: { _ in }, write: {
                order.append(1)
                await gate.hold()
                order.append(2)
                return self.step
            })
        }
        while order.isEmpty { await Task.yield() }
        let second = Task {
            try await coordinator.perform(key: key, stepID: 2, isCurrent: { true }, reconcile: { _ in }, write: {
                order.append(3)
                var receipt = self.step
                receipt.id = 2
                return receipt
            })
        }
        for _ in 0..<10 { await Task.yield() }
        XCTAssertEqual(order, [1])
        gate.release()
        _ = try await first.value
        _ = try await second.value
        XCTAssertEqual(order, [1, 2, 3])
    }
}

@MainActor
private final class FieldMutationGate {
    private var continuation: CheckedContinuation<Void, Never>?

    func hold() async { await withCheckedContinuation { continuation = $0 } }

    func release() { continuation?.resume(); continuation = nil }
}
