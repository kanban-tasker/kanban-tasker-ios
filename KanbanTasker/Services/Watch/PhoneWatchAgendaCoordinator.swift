#if os(iOS) && canImport(WatchConnectivity)
import Foundation
@preconcurrency import WatchConnectivity

@MainActor
protocol PhoneWatchAgendaTransport: AnyObject {
    var isActivated: Bool { get }
    var isPaired: Bool { get }
    var isWatchAppInstalled: Bool { get }
    var onActivationChanged: ((Bool) -> Void)? { get set }
    var onWatchStateChanged: (() -> Void)? { get set }
    var onRefreshRequested: (@MainActor @Sendable () async -> Data?)? { get set }
    var onTaskDetailRequested: (@MainActor @Sendable (Data) async -> Data?)? { get set }

    func activate()
    func updateApplicationContext(_ context: [String: Any]) throws
}

extension PhoneWatchAgendaTransport {
    var onTaskDetailRequested: (@MainActor @Sendable (Data) async -> Data?)? {
        get { nil }
        set { }
    }
}

@MainActor
final class PhoneWatchAgendaCoordinator: WidgetAgendaSnapshotWriting {
    private enum DefaultsKey {
        static let installationID = "WatchAgenda.PhoneInstallationID"
        static let revision = "WatchAgenda.PublicationRevision"
    }

    private let transport: any PhoneWatchAgendaTransport
    private let fileWriter: any WidgetAgendaSnapshotWriting
    private let defaults: UserDefaults
    private let now: @MainActor @Sendable () -> Date
    private let installationID: UUID
    private var latestEnvelope: WatchAgendaEnvelope?
    private var revision: UInt64
    private var isRefreshInFlight = false
    private var isDetailInFlight = false

    var onRefreshRequested: (@MainActor @Sendable () async -> Void)?
    var onTaskDetailRequested: (@MainActor @Sendable (WatchTaskDetailRequest) async throws -> WatchTaskDetailPage)?

    init(
        transport: any PhoneWatchAgendaTransport = PhoneWatchConnectivityTransport(),
        fileWriter: any WidgetAgendaSnapshotWriting = WidgetAgendaSnapshotFileWriter(),
        defaults: UserDefaults = .standard,
        now: @escaping @MainActor @Sendable () -> Date = Date.init
    ) {
        self.transport = transport
        self.fileWriter = fileWriter
        self.defaults = defaults
        self.now = now

        if let stored = defaults.string(forKey: DefaultsKey.installationID),
           let identifier = UUID(uuidString: stored) {
            installationID = identifier
        } else {
            let identifier = UUID()
            installationID = identifier
            defaults.set(identifier.uuidString, forKey: DefaultsKey.installationID)
        }
        let storedRevision = (defaults.object(forKey: DefaultsKey.revision) as? NSNumber)?.int64Value ?? 0
        revision = UInt64(max(storedRevision, 0))

        transport.onActivationChanged = { [weak self] _ in
            self?.publishLatestEnvelopeIfPossible()
        }
        transport.onWatchStateChanged = { [weak self] in
            self?.publishLatestEnvelopeIfPossible()
        }
        transport.onRefreshRequested = { [weak self] in
            await self?.handleRefreshRequest()
        }
        transport.onTaskDetailRequested = { [weak self] data in
            await self?.handleTaskDetailRequest(data)
        }
    }

    func activate() {
        transport.activate()
        publishLatestEnvelopeIfPossible()
    }

    func write(_ snapshot: WidgetAgendaSnapshot) throws {
        revision &+= 1
        defaults.set(Int64(clamping: revision), forKey: DefaultsKey.revision)
        latestEnvelope = WatchAgendaEnvelope.bounded(
            snapshot: snapshot,
            phoneInstallationID: installationID,
            revision: revision,
            transferredAt: now()
        )
        publishLatestEnvelopeIfPossible()
        try fileWriter.write(snapshot)
    }

    private func publishLatestEnvelopeIfPossible() {
        guard transport.isActivated,
              transport.isPaired,
              transport.isWatchAppInstalled,
              let latestEnvelope
        else {
            return
        }
        do {
            try transport.updateApplicationContext(
                WatchAgendaEnvelopeCodec.applicationContext(for: latestEnvelope)
            )
        } catch {
            #if DEBUG
            print("[WatchAgenda] Failed to publish the latest context: \(error.localizedDescription)")
            #endif
        }
    }

    private func handleRefreshRequest() async -> Data? {
        if !isRefreshInFlight {
            isRefreshInFlight = true
            await onRefreshRequested?()
            isRefreshInFlight = false
        }
        publishLatestEnvelopeIfPossible()
        guard let latestEnvelope else { return nil }
        return try? WatchAgendaEnvelopeCodec.encode(latestEnvelope)
    }

    private func admits(_ request: WatchTaskDetailRequest) -> Bool {
        guard request.isValid, let envelope = latestEnvelope,
              envelope.phoneInstallationID == request.phoneInstallationID,
              envelope.revision == request.snapshotRevision,
              envelope.snapshot.state == .ready else { return false }
        return envelope.snapshot.tasks.contains {
            $0.id == request.taskID && $0.workspaceId == request.workspaceID
        }
    }

    private func handleTaskDetailRequest(_ data: Data) async -> Data? {
        guard !isDetailInFlight,
              let request = try? WatchTaskDetailCodec.decode(WatchTaskDetailRequest.self, from: data),
              admits(request) else { return nil }
        isDetailInFlight = true
        defer { isDetailInFlight = false }
        do {
            guard let page = try await onTaskDetailRequested?(request) else { return nil }
            try Task.checkCancellation()
            guard admits(request) else { return nil }
            try page.validate(for: request)
            return try WatchTaskDetailCodec.encode(page)
        } catch {
            return nil
        }
    }
}

@MainActor
final class PhoneWatchConnectivityTransport: NSObject, PhoneWatchAgendaTransport {
    private let session: WCSession

    var onActivationChanged: ((Bool) -> Void)?
    var onWatchStateChanged: (() -> Void)?
    var onRefreshRequested: (@MainActor @Sendable () async -> Data?)?
    var onTaskDetailRequested: (@MainActor @Sendable (Data) async -> Data?)?

    var isActivated: Bool {
        session.activationState == .activated
    }

    var isPaired: Bool {
        session.isPaired
    }

    var isWatchAppInstalled: Bool {
        session.isWatchAppInstalled
    }

    init(session: WCSession = .default) {
        self.session = session
        super.init()
        session.delegate = self
    }

    func activate() {
        guard WCSession.isSupported(), session.activationState != .activated else {
            onActivationChanged?(session.activationState == .activated)
            return
        }
        session.activate()
    }

    func updateApplicationContext(_ context: [String: Any]) throws {
        try session.updateApplicationContext(context)
    }
}

extension PhoneWatchConnectivityTransport: WCSessionDelegate {
    nonisolated func session(
        _ session: WCSession,
        activationDidCompleteWith activationState: WCSessionActivationState,
        error: (any Error)?
    ) {
        Task { @MainActor [weak self] in
            self?.onActivationChanged?(activationState == .activated && error == nil)
        }
    }

    nonisolated func sessionDidBecomeInactive(_ session: WCSession) {
        Task { @MainActor [weak self] in
            self?.onActivationChanged?(false)
        }
    }

    nonisolated func sessionDidDeactivate(_ session: WCSession) {
        session.activate()
        Task { @MainActor [weak self] in
            self?.onActivationChanged?(false)
        }
    }

    nonisolated func sessionWatchStateDidChange(_ session: WCSession) {
        Task { @MainActor [weak self] in
            self?.onWatchStateChanged?()
        }
    }

    nonisolated func session(
        _ session: WCSession,
        didReceiveMessage message: [String: Any],
        replyHandler: @escaping ([String: Any]) -> Void
    ) {
        if let detail = message[WatchTaskDetailCodec.requestKey] as? Data {
            let replyGate = PhoneWatchReplyGate(replyHandler: replyHandler)
            Task { @MainActor [weak self] in
                guard let data = await self?.onTaskDetailRequested?(detail) else {
                    replyGate.reply([WatchAgendaEnvelopeCodec.refreshAcceptedKey: false])
                    return
                }
                replyGate.reply([
                    WatchAgendaEnvelopeCodec.refreshAcceptedKey: true,
                    WatchTaskDetailCodec.responseKey: data
                ])
            }
            return
        }
        guard message[WatchAgendaEnvelopeCodec.refreshRequestKey] as? Bool == true else {
            replyHandler([WatchAgendaEnvelopeCodec.refreshAcceptedKey: false])
            return
        }
        let replyGate = PhoneWatchReplyGate(replyHandler: replyHandler)
        Task { @MainActor [weak self] in
            guard let data = await self?.onRefreshRequested?() else {
                replyGate.reply([WatchAgendaEnvelopeCodec.refreshAcceptedKey: false])
                return
            }
            replyGate.reply([
                WatchAgendaEnvelopeCodec.refreshAcceptedKey: true,
                WatchAgendaEnvelopeCodec.applicationContextKey: data
            ])
        }
    }
}

private final class PhoneWatchReplyGate: @unchecked Sendable {
    private let lock = NSLock()
    nonisolated(unsafe) private var replyHandler: (([String: Any]) -> Void)?

    nonisolated init(replyHandler: @escaping ([String: Any]) -> Void) {
        self.replyHandler = replyHandler
    }

    nonisolated func reply(_ payload: [String: Any]) {
        lock.lock()
        guard let replyHandler else {
            lock.unlock()
            return
        }
        self.replyHandler = nil
        lock.unlock()
        replyHandler(payload)
    }
}
#endif
