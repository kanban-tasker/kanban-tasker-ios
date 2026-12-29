import Foundation

nonisolated struct PagingCapabilityOwner: Equatable, Sendable {
    let origin: URL
    let accountID: Int?
    let sessionGeneration: UInt64

    var isPinned: Bool { (accountID ?? 0) > 0 }
}

/// Discovery only: every product read still authenticates and validates its owner.
@MainActor
final class OwnedPagingCapabilityObservation {
    private struct Observation {
        let owner: PagingCapabilityOwner
        let capabilities: AgendaPagingCapabilities
        let observedAt: Date
    }

    private struct Waiter {
        let required: [String]
        let cancellation: PagingCapabilityCancellation
        let continuation: CheckedContinuation<AgendaPagingCapabilities, any Error>
    }

    private struct Flight {
        let id: UUID
        let owner: PagingCapabilityOwner
        let task: Task<Void, Never>
        var waiters: [UUID: Waiter]
    }

    private let now: () -> Date
    private var observation: Observation?
    private var flight: Flight?

    init(now: @escaping () -> Date = Date.init) { self.now = now }

    // Early iOS 26's synthesized isolated teardown corrupts TaskLocal state
    // (swift#88036). Ownership cancellation remains explicit in read/cancelWaiter.
    nonisolated deinit {}

    var pendingReadCount: Int { flight?.waiters.count ?? 0 }

    func read(owner: PagingCapabilityOwner, required: [String],
              fetch: @escaping @MainActor () async throws -> AgendaPagingCapabilities,
              ensureOwner: @escaping @MainActor () async throws -> Void) async throws -> AgendaPagingCapabilities {
        try Task.checkCancellation()
        try await ensureOwner()
        try Task.checkCancellation()
        discardReplacedOwner(owner)
        guard owner.isPinned else {
            let value = try await fetch()
            try await ensureOwner()
            try Task.checkCancellation()
            try value.require(required)
            return value
        }
        if let observed = observation {
            let age = now().timeIntervalSince(observed.observedAt)
            if age >= 0, age < 60 {
                try observed.capabilities.require(required)
                return observed.capabilities
            }
            observation = nil
        }
        let waiterID = UUID()
        let cancellation = PagingCapabilityCancellation()
        let value: AgendaPagingCapabilities = try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                guard !cancellation.isCancelled else {
                    continuation.resume(throwing: CancellationError())
                    return
                }
                register(Waiter(required: required, cancellation: cancellation, continuation: continuation),
                         id: waiterID, owner: owner, fetch: fetch, ensureOwner: ensureOwner)
            }
        } onCancel: {
            // Mark synchronously so a queued actor callback cannot publish a cancelled waiter.
            cancellation.cancel()
            Task { @MainActor [weak self] in self?.cancelWaiter(waiterID) }
        }
        try Task.checkCancellation()
        try await ensureOwner()
        try Task.checkCancellation()
        return value
    }

    private func discardReplacedOwner(_ owner: PagingCapabilityOwner) {
        if observation?.owner != owner { observation = nil }
        guard let active = flight, active.owner != owner || !owner.isPinned else { return }
        flight = nil
        active.task.cancel()
        for waiter in active.waiters.values { waiter.continuation.resume(throwing: CancellationError()) }
    }

    private func register(_ waiter: Waiter, id: UUID, owner: PagingCapabilityOwner,
                          fetch: @escaping @MainActor () async throws -> AgendaPagingCapabilities,
                          ensureOwner: @escaping @MainActor () async throws -> Void) {
        if flight != nil {
            flight?.waiters[id] = waiter
            return
        }
        let flightID = UUID()
        let task: Task<Void, Never> = Task { [weak self] in
            do {
                let value = try await fetch()
                try Task.checkCancellation()
                try value.validate()
                guard let observedAt = self?.now() else { return }
                let observed = Observation(owner: owner, capabilities: value, observedAt: observedAt)
                try await ensureOwner()
                try Task.checkCancellation()
                self?.finish(flightID, result: .success(observed))
            } catch {
                self?.finish(flightID, result: .failure(error))
            }
        }
        flight = Flight(id: flightID, owner: owner, task: task, waiters: [id: waiter])
    }

    private func finish(_ id: UUID, result: Result<Observation, any Error>) {
        guard let active = flight, active.id == id else { return }
        flight = nil
        for waiter in active.waiters.values {
            do {
                guard !waiter.cancellation.isCancelled else { throw CancellationError() }
                let observed = try result.get()
                observation = observed
                try observed.capabilities.require(waiter.required)
                waiter.continuation.resume(returning: observed.capabilities)
            } catch {
                waiter.continuation.resume(throwing: error)
            }
        }
    }

    private func cancelWaiter(_ id: UUID) {
        guard let waiter = flight?.waiters.removeValue(forKey: id) else { return }
        waiter.continuation.resume(throwing: CancellationError())
        if flight?.waiters.isEmpty == true {
            let task = flight?.task
            flight = nil
            task?.cancel()
        }
    }
}

nonisolated private final class PagingCapabilityCancellation: @unchecked Sendable {
    private let lock = NSLock()
    private var cancelled = false
    func cancel() { lock.withLock { cancelled = true } }
    var isCancelled: Bool { lock.withLock { cancelled } }
}
