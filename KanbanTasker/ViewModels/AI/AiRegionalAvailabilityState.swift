import Foundation
import Observation

/// A screen-local display hint; never use a previous presentation decision to authorize new work.
@MainActor @Observable
final class AiRegionalAvailabilityState {
    private struct Read {
        let id = UUID()
        let generation: UInt
        let task: Task<AiAvailability, Never>
    }

    private(set) var decision: AiAvailability?
    @ObservationIgnored private var latest: Read?

    func recordDenial(_ denial: AiAvailability) {
        guard !denial.available else { return }
        // An earlier display read must not republish an allow over this rejection.
        latest = nil
        decision = denial
    }

    private func begin(using store: WorkspaceStore) -> Read {
        let api = store.api
        let read = Read(generation: store.captureAccountOperationGeneration(), task: Task {
            (try? await api.getAiAvailability()) ?? .unavailable
        })
        latest = read
        return read
    }

    private func result(of read: Read, using store: WorkspaceStore) async -> AiAvailability? {
        let value = await read.task.value
        guard latest?.id == read.id, !Task.isCancelled,
              store.captureAccountOperationGeneration() == read.generation else { return nil }
        let result = read.task.isCancelled ? AiAvailability.unavailable : value
        decision = result
        return result
    }

    func refresh(using store: WorkspaceStore) async {
        decision = nil
        let read = begin(using: store)
        await withTaskCancellationHandler {
            _ = await result(of: read, using: store)
        } onCancel: {
            read.task.cancel()
        }
    }

    func checkForSend(using store: WorkspaceStore) async -> AiAvailability {
        let read = begin(using: store)
        if let value = await result(of: read, using: store) { return value }

        // A network/foreground refresh may have superseded Send. Join that newer
        // decision, never the old approval. Further churn fails with visible feedback.
        guard !Task.isCancelled, let newer = latest, newer.id != read.id,
              newer.generation == read.generation else { return .unavailable }
        return await result(of: newer, using: store) ?? .unavailable
    }
}
