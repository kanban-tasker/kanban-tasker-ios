#if os(iOS)
import Foundation
import Testing
@testable import KanbanTasker

@MainActor
struct PhoneWatchAgendaCoordinatorTests {
    @Test
    func publishesMonotonicBoundedEnvelopesAndWritesWidgetSnapshot() throws {
        let transport = RecordingPhoneWatchTransport()
        let fileWriter = RecordingPhoneWidgetWriter()
        let defaults = UserDefaults(suiteName: "PhoneWatchAgendaCoordinatorTests.\(UUID().uuidString)")!
        let coordinator = PhoneWatchAgendaCoordinator(
            transport: transport,
            fileWriter: fileWriter,
            defaults: defaults,
            now: { Date(timeIntervalSince1970: 2_000) }
        )
        transport.isActivated = true
        transport.isPaired = true
        transport.isWatchAppInstalled = true

        let first = snapshot(taskCount: 24)
        let signedOut = WidgetAgendaSnapshot.signedOut
        try coordinator.write(first)
        try coordinator.write(signedOut)

        #expect(fileWriter.snapshots == [first, signedOut])
        #expect(transport.contexts.count == 2)
        let firstEnvelope = try envelope(from: transport.contexts[0])
        let secondEnvelope = try envelope(from: transport.contexts[1])
        #expect(firstEnvelope.revision == 1)
        #expect(secondEnvelope.revision == 2)
        #expect(firstEnvelope.phoneInstallationID == secondEnvelope.phoneInstallationID)
        #expect(firstEnvelope.snapshot.tasks.count == 20)
        #expect(firstEnvelope.totalTaskCount == 24)
        #expect(firstEnvelope.transferredAt == Date(timeIntervalSince1970: 2_000))
        #expect(secondEnvelope.snapshot.state == .signedOut)
    }

    @Test
    func defersUntilWatchIsAvailableAndPublishesOnlyLatestState() throws {
        let transport = RecordingPhoneWatchTransport()
        let defaults = UserDefaults(suiteName: "PhoneWatchAgendaCoordinatorTests.\(UUID().uuidString)")!
        let coordinator = PhoneWatchAgendaCoordinator(
            transport: transport,
            fileWriter: RecordingPhoneWidgetWriter(),
            defaults: defaults
        )

        try coordinator.write(snapshot(taskCount: 1))
        try coordinator.write(.locked(message: "Review access on iPhone."))
        #expect(transport.contexts.isEmpty)

        transport.isActivated = true
        transport.isPaired = true
        transport.isWatchAppInstalled = true
        transport.onActivationChanged?(true)

        #expect(transport.contexts.count == 1)
        #expect(try envelope(from: transport.contexts[0]).snapshot.state == .locked)
    }

    @Test
    func installationAndRevisionSurviveCoordinatorReplacement() throws {
        let transport = RecordingPhoneWatchTransport()
        transport.isActivated = true
        transport.isPaired = true
        transport.isWatchAppInstalled = true
        let defaults = UserDefaults(suiteName: "PhoneWatchAgendaCoordinatorTests.\(UUID().uuidString)")!

        let first = PhoneWatchAgendaCoordinator(
            transport: transport,
            fileWriter: RecordingPhoneWidgetWriter(),
            defaults: defaults
        )
        try first.write(snapshot(taskCount: 1))
        let firstEnvelope = try envelope(from: transport.contexts.last!)

        let second = PhoneWatchAgendaCoordinator(
            transport: transport,
            fileWriter: RecordingPhoneWidgetWriter(),
            defaults: defaults
        )
        try second.write(snapshot(taskCount: 2))
        let secondEnvelope = try envelope(from: transport.contexts.last!)

        #expect(secondEnvelope.phoneInstallationID == firstEnvelope.phoneInstallationID)
        #expect(secondEnvelope.revision == firstEnvelope.revision + 1)
    }

    @Test
    func publishesWatchStateEvenWhenLocalWidgetPersistenceFails() throws {
        let transport = RecordingPhoneWatchTransport()
        transport.isActivated = true
        transport.isPaired = true
        transport.isWatchAppInstalled = true
        let defaults = UserDefaults(suiteName: "PhoneWatchAgendaCoordinatorTests.\(UUID().uuidString)")!
        let coordinator = PhoneWatchAgendaCoordinator(
            transport: transport,
            fileWriter: FailingPhoneWidgetWriter(),
            defaults: defaults
        )

        #expect(throws: PhoneWidgetWriterTestError.expected) {
            try coordinator.write(.signedOut)
        }

        #expect(transport.contexts.count == 1)
        #expect(try envelope(from: transport.contexts[0]).snapshot.state == .signedOut)
    }

    @Test
    func immediateRefreshReplyReturnsTheAuthoritativeEnvelope() async throws {
        let transport = RecordingPhoneWatchTransport()
        let defaults = UserDefaults(suiteName: "PhoneWatchAgendaCoordinatorTests.\(UUID().uuidString)")!
        let coordinator = PhoneWatchAgendaCoordinator(
            transport: transport,
            fileWriter: RecordingPhoneWidgetWriter(),
            defaults: defaults
        )
        coordinator.onRefreshRequested = {
            try? coordinator.write(self.snapshot(taskCount: 3))
        }

        let data = try #require(await transport.onRefreshRequested?())
        let refreshed = try WatchAgendaEnvelopeCodec.decode(data)

        #expect(refreshed.snapshot.tasks.count == 3)
        #expect(refreshed.snapshot.state == .ready)
        #expect(transport.contexts.isEmpty)
    }

    @Test
    func taskDetailRequestsRequireCurrentSnapshotAndExactWorkspaceTask() async throws {
        let transport = RecordingPhoneWatchTransport()
        transport.isActivated = true
        transport.isPaired = true
        transport.isWatchAppInstalled = true
        let coordinator = PhoneWatchAgendaCoordinator(transport: transport,
            fileWriter: RecordingPhoneWidgetWriter(),
            defaults: UserDefaults(suiteName: "PhoneWatchDetail.\(UUID())")!)
        try coordinator.write(snapshot(taskCount: 1))
        let current = try envelope(from: transport.contexts.last!)
        var reads = 0
        coordinator.onTaskDetailRequested = { request in
            reads += 1
            return WatchTaskDetailPage(request: request,
                items: [WidgetChecklistItemSnapshot(id: 700, title: "Raw", isComplete: true, position: 1)],
                totalCount: 1000, completedCount: 600, collectionVersion: "v1", hasMore: true)
        }
        let request = WatchTaskDetailRequest(requestID: UUID(), phoneInstallationID: current.phoneInstallationID,
            snapshotRevision: current.revision, workspaceID: 1, taskID: 1)
        let encodedRequest = try WatchTaskDetailCodec.encode(request)
        let reply = await transport.onTaskDetailRequested?(encodedRequest)
        let data = try #require(reply)
        let page = try WatchTaskDetailCodec.decode(WatchTaskDetailPage.self, from: data)
        #expect(page.totalCount == 1000)
        #expect(page.items.map(\.id) == [700])
        let foreign = WatchTaskDetailRequest(requestID: UUID(), phoneInstallationID: current.phoneInstallationID,
            snapshotRevision: current.revision, workspaceID: 2, taskID: 1)
        let encodedForeign = try WatchTaskDetailCodec.encode(foreign)
        #expect(await transport.onTaskDetailRequested?(encodedForeign) == nil)
        try coordinator.write(snapshot(taskCount: 1))
        #expect(await transport.onTaskDetailRequested?(encodedRequest) == nil)
        #expect(reads == 1)
    }

    @Test
    func taskDetailResponseCannotPublishAfterSnapshotRetirement() async throws {
        let transport = RecordingPhoneWatchTransport()
        transport.isActivated = true
        transport.isPaired = true
        transport.isWatchAppInstalled = true
        let coordinator = PhoneWatchAgendaCoordinator(transport: transport,
            fileWriter: RecordingPhoneWidgetWriter(),
            defaults: UserDefaults(suiteName: "PhoneWatchDetail.\(UUID())")!)
        try coordinator.write(snapshot(taskCount: 1))
        let current = try envelope(from: transport.contexts.last!)
        coordinator.onTaskDetailRequested = { request in
            try coordinator.write(.signedOut)
            return WatchTaskDetailPage(request: request, items: [], totalCount: 0,
                completedCount: 0, collectionVersion: "v1", hasMore: false)
        }
        let request = WatchTaskDetailRequest(requestID: UUID(), phoneInstallationID: current.phoneInstallationID,
            snapshotRevision: current.revision, workspaceID: 1, taskID: 1)
        let encodedRequest = try WatchTaskDetailCodec.encode(request)
        #expect(await transport.onTaskDetailRequested?(encodedRequest) == nil)
    }

    private func envelope(from context: [String: Any]) throws -> WatchAgendaEnvelope {
        let decoded = try WatchAgendaEnvelopeCodec.envelope(from: context)
        return try #require(decoded)
    }

    private func snapshot(taskCount: Int) -> WidgetAgendaSnapshot {
        WidgetAgendaSnapshot(
            generatedAt: Date(timeIntervalSince1970: 1_000),
            state: taskCount == 0 ? .empty : .ready,
            scopeLabel: "Product Launch",
            selectedWorkspaceName: "Product Launch",
            message: nil,
            tasks: (0..<max(taskCount, 0)).map { offset in
                let id = offset + 1
                return WidgetTaskSnapshot(
                    id: id,
                    workspaceId: 1,
                    workspaceName: "Product Launch",
                    title: "Task \(id)",
                    boardName: "Launch",
                    columnName: "Ready",
                    priority: "medium",
                    dueAt: Date(timeIntervalSince1970: TimeInterval(1_000 + id)),
                    startAt: nil,
                    endAt: nil,
                    checklistCount: nil,
                    completedChecklistCount: nil,
                    tags: []
                )
            }
        )
    }
}

@MainActor
private final class RecordingPhoneWatchTransport: PhoneWatchAgendaTransport {
    var isActivated = false
    var isPaired = false
    var isWatchAppInstalled = false
    var onActivationChanged: ((Bool) -> Void)?
    var onWatchStateChanged: (() -> Void)?
    var onRefreshRequested: (@MainActor @Sendable () async -> Data?)?
    var onTaskDetailRequested: (@MainActor @Sendable (Data) async -> Data?)?
    private(set) var contexts: [[String: Any]] = []

    func activate() {
        onActivationChanged?(isActivated)
    }

    func updateApplicationContext(_ context: [String: Any]) throws {
        contexts.append(context)
    }
}

@MainActor
private final class RecordingPhoneWidgetWriter: WidgetAgendaSnapshotWriting {
    private(set) var snapshots: [WidgetAgendaSnapshot] = []

    func write(_ snapshot: WidgetAgendaSnapshot) throws {
        snapshots.append(snapshot)
    }
}

private enum PhoneWidgetWriterTestError: Error {
    case expected
}

@MainActor
private final class FailingPhoneWidgetWriter: WidgetAgendaSnapshotWriting {
    func write(_ snapshot: WidgetAgendaSnapshot) throws {
        throw PhoneWidgetWriterTestError.expected
    }
}
#endif
