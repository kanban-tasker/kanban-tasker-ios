import Foundation
@preconcurrency import WatchConnectivity

@MainActor
protocol WatchAgendaTransport: AnyObject {
    var isReachable: Bool { get }
    var onEnvelopeData: ((Data) -> Void)? { get set }
    var onReachabilityChanged: ((Bool) -> Void)? { get set }

    func activate()
    func requestRefresh() async throws -> Data
    func requestTaskDetail(_ request: WatchTaskDetailRequest) async throws -> Data
}

extension WatchAgendaTransport {
    func requestTaskDetail(_ request: WatchTaskDetailRequest) async throws -> Data {
        throw WatchAgendaTransportError.phoneUnavailable
    }
}

enum WatchAgendaTransportError: LocalizedError {
    case unsupported
    case phoneUnavailable
    case timedOut
    case rejected

    var errorDescription: String? {
        switch self {
        case .unsupported:
            "This Apple Watch cannot connect to its companion app."
        case .phoneUnavailable:
            "Open Kanban Tasker on your iPhone and try again."
        case .timedOut:
            "The iPhone did not respond. Try again shortly."
        case .rejected:
            "The iPhone could not refresh the agenda."
        }
    }
}

@MainActor
final class WatchConnectivityAgendaTransport: NSObject, WatchAgendaTransport {
    private let session: WCSession
    private let refreshTimeout: TimeInterval

    var onEnvelopeData: ((Data) -> Void)?
    var onReachabilityChanged: ((Bool) -> Void)?

    var isReachable: Bool {
        session.activationState == .activated && session.isReachable
    }

    init(session: WCSession = .default, refreshTimeout: TimeInterval = 8) {
        self.session = session
        self.refreshTimeout = refreshTimeout
        super.init()
        session.delegate = self
    }

    func activate() {
        guard WCSession.isSupported() else {
            onReachabilityChanged?(false)
            return
        }
        session.activate()
        deliver(session.applicationContext)
    }

    func requestRefresh() async throws -> Data {
        try await requestMessage([WatchAgendaEnvelopeCodec.refreshRequestKey: true],
                                 responseKey: WatchAgendaEnvelopeCodec.applicationContextKey)
    }

    func requestTaskDetail(_ request: WatchTaskDetailRequest) async throws -> Data {
        guard request.isValid else { throw WatchTaskDetailError.invalidResponse }
        return try await requestMessage([WatchTaskDetailCodec.requestKey: try WatchTaskDetailCodec.encode(request)],
                                        responseKey: WatchTaskDetailCodec.responseKey)
    }

    private func requestMessage(_ message: [String: Any], responseKey: String) async throws -> Data {
        guard WCSession.isSupported() else {
            throw WatchAgendaTransportError.unsupported
        }
        guard isReachable else {
            throw WatchAgendaTransportError.phoneUnavailable
        }

        return try await withCheckedThrowingContinuation { continuation in
            let gate = WatchRefreshContinuationGate(continuation: continuation)
            let replyHandler: @Sendable ([String: Any]) -> Void = { reply in
                let accepted = reply[WatchAgendaEnvelopeCodec.refreshAcceptedKey] as? Bool == true
                let data = reply[responseKey] as? Data
                Task { @MainActor in
                    guard accepted, let data else {
                        gate.finish(.failure(WatchAgendaTransportError.rejected))
                        return
                    }
                    gate.finish(.success(data))
                }
            }
            let errorHandler: @Sendable (any Error) -> Void = { error in
                Task { @MainActor in
                    gate.finish(.failure(error))
                }
            }
            DispatchQueue.main.asyncAfter(deadline: .now() + refreshTimeout) {
                gate.finish(.failure(WatchAgendaTransportError.timedOut))
            }
            session.sendMessage(
                message,
                replyHandler: replyHandler,
                errorHandler: errorHandler
            )
        }
    }

    private func deliver(_ applicationContext: [String: Any]) {
        guard let data = applicationContext[WatchAgendaEnvelopeCodec.applicationContextKey] as? Data else {
            return
        }
        onEnvelopeData?(data)
    }
}

extension WatchConnectivityAgendaTransport: WCSessionDelegate {
    nonisolated func session(
        _ session: WCSession,
        activationDidCompleteWith activationState: WCSessionActivationState,
        error: (any Error)?
    ) {
        let context = session.applicationContext
        let data = context[WatchAgendaEnvelopeCodec.applicationContextKey] as? Data
        let reachable = activationState == .activated && session.isReachable
        Task { @MainActor [weak self] in
            guard let self else { return }
            onReachabilityChanged?(reachable)
            if let data {
                onEnvelopeData?(data)
            }
        }
    }

    nonisolated func sessionReachabilityDidChange(_ session: WCSession) {
        let reachable = session.activationState == .activated && session.isReachable
        Task { @MainActor [weak self] in
            self?.onReachabilityChanged?(reachable)
        }
    }

    nonisolated func session(
        _ session: WCSession,
        didReceiveApplicationContext applicationContext: [String: Any]
    ) {
        guard let data = applicationContext[WatchAgendaEnvelopeCodec.applicationContextKey] as? Data else {
            return
        }
        Task { @MainActor [weak self] in
            self?.onEnvelopeData?(data)
        }
    }
}

private final class WatchRefreshContinuationGate: @unchecked Sendable {
    private let lock = NSLock()
    private var continuation: CheckedContinuation<Data, any Error>?

    init(continuation: CheckedContinuation<Data, any Error>) {
        self.continuation = continuation
    }

    func finish(_ result: Result<Data, any Error>) {
        lock.lock()
        guard let continuation else {
            lock.unlock()
            return
        }
        self.continuation = nil
        lock.unlock()
        continuation.resume(with: result)
    }
}
