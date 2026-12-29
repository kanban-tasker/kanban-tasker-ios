import Foundation
import Testing
@testable import KanbanTaskerWatch

@MainActor
struct WatchAgendaEnvelopeTests {
    @Test
    func watchCanReadBundledNoticesWithoutThePhone() throws {
        #expect(SoftwareNotice.allCases.count == 3)
        for notice in SoftwareNotice.allCases {
            let text = try #require(notice.contents())
            #expect(!text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
        }
    }

    @Test
    func appStartsInDedicatedSynchronizationBeforeNavigationIsConstructed() {
        #expect(WatchAgendaPresentationPolicy.showsDedicatedInitialSynchronization(
            hasStarted: false,
            hasSnapshot: false,
            isReachable: false,
            isInitialSynchronizing: false
        ))
        #expect(!WatchAgendaPresentationPolicy.showsDedicatedInitialSynchronization(
            hasStarted: true,
            hasSnapshot: true,
            isReachable: true,
            isInitialSynchronizing: false
        ))
    }

    @Test
    func firstSynchronizationKeepsReadyDataBehindItsDedicatedLoadingState() async throws {
        let transport = RecordingWatchTransport()
        transport.suspendRefresh = true
        let refreshed = envelope(
            installation: UUID(),
            revision: 1,
            state: .ready,
            tasks: [task(id: 42)]
        )
        transport.refreshData = try WatchAgendaEnvelopeCodec.encode(refreshed)
        let store = WatchAgendaStore(
            transport: transport,
            readEnvelope: { nil },
            writeEnvelope: { _ in }
        )

        let synchronization = Task { await store.synchronizeInitially() }
        await Task.yield()
        #expect(store.isInitialSynchronizing)
        #expect(!store.isManuallyRefreshing)

        store.receive(try WatchAgendaEnvelopeCodec.encode(refreshed))

        #expect(store.snapshot?.state == .ready)
        #expect(WatchAgendaPresentationPolicy.showsDedicatedInitialSynchronization(
            hasStarted: true,
            hasSnapshot: store.snapshot != nil,
            isReachable: true,
            isInitialSynchronizing: store.isInitialSynchronizing
        ))

        transport.completeRefresh()
        await synchronization.value

        #expect(!store.isInitialSynchronizing)
        #expect(!store.isManuallyRefreshing)
        #expect(!WatchAgendaPresentationPolicy.showsDedicatedInitialSynchronization(
            hasStarted: true,
            hasSnapshot: store.snapshot != nil,
            isReachable: true,
            isInitialSynchronizing: store.isInitialSynchronizing
        ))
    }

    @Test
    func readyAgendaRefreshUsesManualActivityInsteadOfInitialSynchronization() async throws {
        let installation = UUID()
        let transport = RecordingWatchTransport()
        transport.suspendRefresh = true
        let current = envelope(
            installation: installation,
            revision: 1,
            state: .ready,
            tasks: [task(id: 1)]
        )
        transport.refreshData = try WatchAgendaEnvelopeCodec.encode(current)
        let store = WatchAgendaStore(
            transport: transport,
            readEnvelope: { current },
            writeEnvelope: { _ in }
        )

        let refresh = Task { await store.refresh() }
        await Task.yield()

        #expect(store.isRefreshing)
        #expect(store.isManuallyRefreshing)
        #expect(!store.isInitialSynchronizing)

        transport.completeRefresh()
        await refresh.value

        #expect(!store.isRefreshing)
        #expect(!store.isManuallyRefreshing)
    }

    @Test
    func cachedAgendaRefreshesAutomaticallyOnLaunch() async throws {
        let installation = UUID()
        let transport = RecordingWatchTransport()
        transport.suspendRefresh = true
        let cached = envelope(
            installation: installation,
            revision: 1,
            state: .ready,
            tasks: [task(id: 1)]
        )
        let refreshed = envelope(
            installation: installation,
            revision: 2,
            state: .ready,
            tasks: [task(id: 2)]
        )
        transport.refreshData = try WatchAgendaEnvelopeCodec.encode(refreshed)
        let store = WatchAgendaStore(
            transport: transport,
            readEnvelope: { cached },
            writeEnvelope: { _ in }
        )
        store.start()

        let synchronization = Task { await store.synchronizeOnLaunch() }
        await Task.yield()

        #expect(store.visibleTasks.map(\.id) == [1])
        #expect(store.isAutomaticallyRefreshing)
        #expect(!store.isInitialSynchronizing)
        #expect(!store.isManuallyRefreshing)

        transport.completeRefresh()
        await synchronization.value

        #expect(store.visibleTasks.map(\.id) == [2])
        #expect(store.snapshot?.generatedAt == refreshed.snapshot.generatedAt)
        #expect(!store.isRefreshing)
    }

    @Test
    func cachedLaunchWaitsForPhoneReachabilityWithoutShowingAnError() async throws {
        let installation = UUID()
        let transport = RecordingWatchTransport()
        transport.isReachable = false
        let cached = envelope(
            installation: installation,
            revision: 1,
            state: .ready,
            tasks: [task(id: 1)]
        )
        let refreshed = envelope(
            installation: installation,
            revision: 2,
            state: .ready,
            tasks: [task(id: 2)]
        )
        transport.refreshData = try WatchAgendaEnvelopeCodec.encode(refreshed)
        let store = WatchAgendaStore(
            transport: transport,
            readEnvelope: { cached },
            writeEnvelope: { _ in }
        )
        store.start()

        await store.synchronizeOnLaunch()

        #expect(transport.refreshCount == 0)
        #expect(store.visibleTasks.map(\.id) == [1])
        #expect(store.synchronizationMessage == nil)

        transport.setReachable(true)
        await Task.yield()
        await Task.yield()

        #expect(transport.refreshCount == 1)
        #expect(store.visibleTasks.map(\.id) == [2])
        #expect(store.synchronizationMessage == nil)
    }

    @Test
    func freshApplicationContextSuppressesARejectedReplyWarning() async throws {
        let installation = UUID()
        let transport = RecordingWatchTransport()
        transport.refreshError = WatchAgendaTransportError.rejected
        let fallbackGate = RefreshFallbackGate()
        let store = WatchAgendaStore(
            transport: transport,
            readEnvelope: { nil },
            writeEnvelope: { _ in },
            waitForRejectedReplyFallback: { await fallbackGate.wait() }
        )
        store.receive(try WatchAgendaEnvelopeCodec.encode(envelope(
            installation: installation,
            revision: 1,
            tasks: [task(id: 1)]
        )))

        let refresh = Task { await store.refresh() }
        await Task.yield()
        store.receive(try WatchAgendaEnvelopeCodec.encode(envelope(
            installation: installation,
            revision: 2,
            tasks: [task(id: 2)]
        )))
        fallbackGate.resume()
        await refresh.value

        #expect(store.visibleTasks.map(\.id) == [2])
        #expect(store.synchronizationMessage == nil)
    }

    @Test
    func rejectedReplyWithoutFreshDataRemainsVisibleAndHonest() async throws {
        let installation = UUID()
        let transport = RecordingWatchTransport()
        transport.refreshError = WatchAgendaTransportError.rejected
        let store = WatchAgendaStore(
            transport: transport,
            readEnvelope: { nil },
            writeEnvelope: { _ in },
            waitForRejectedReplyFallback: {}
        )
        store.receive(try WatchAgendaEnvelopeCodec.encode(envelope(
            installation: installation,
            revision: 1,
            tasks: [task(id: 1)]
        )))

        await store.refresh()

        #expect(store.synchronizationMessage == "The iPhone could not refresh the agenda.")
        #expect(WatchAgendaRefreshPolicy.updateLabel(
            isReachable: true,
            hasSynchronizationIssue: true
        ) == "Last updated")
    }

    @Test
    func envelopeRoundTripsAndCapsAgenda() throws {
        let installation = UUID()
        let tasks = (1...24).map { task(id: $0, date: Date(timeIntervalSince1970: TimeInterval($0))) }
        let snapshot = WidgetAgendaSnapshot(
            generatedAt: Date(timeIntervalSince1970: 100),
            state: .ready,
            scopeLabel: "Product Launch",
            selectedWorkspaceName: "Product Launch",
            message: nil,
            tasks: tasks
        )

        let envelope = WatchAgendaEnvelope.bounded(
            snapshot: snapshot,
            phoneInstallationID: installation,
            revision: 7,
            transferredAt: Date(timeIntervalSince1970: 200)
        )

        #expect(envelope.totalTaskCount == 24)
        #expect(envelope.snapshot.tasks.count == 20)
        #expect(try WatchAgendaEnvelopeCodec.decode(WatchAgendaEnvelopeCodec.encode(envelope)) == envelope)
    }

    @Test
    func acceptanceRejectsDuplicateStaleAndUnsupportedEnvelopes() {
        let installation = UUID()
        let current = envelope(installation: installation, revision: 4)

        #expect(WatchAgendaEnvelopeAcceptance.evaluate(
            incoming: envelope(installation: installation, revision: 5),
            current: current
        ) == .accepted)
        #expect(WatchAgendaEnvelopeAcceptance.evaluate(
            incoming: envelope(installation: installation, revision: 4),
            current: current
        ) == .duplicate)
        #expect(WatchAgendaEnvelopeAcceptance.evaluate(
            incoming: envelope(installation: installation, revision: 3),
            current: current
        ) == .stale)
        #expect(WatchAgendaEnvelopeAcceptance.evaluate(
            incoming: envelope(installation: UUID(), revision: 1),
            current: current
        ) == .accepted)

        var unsupported = envelope(installation: installation, revision: 6)
        unsupported.schemaVersion = 999
        #expect(WatchAgendaEnvelopeAcceptance.evaluate(incoming: unsupported, current: current) == .unsupported)
    }

    @Test
    func accessStatesHideCachedTasks() {
        let transport = RecordingWatchTransport()
        let store = WatchAgendaStore(
            transport: transport,
            readEnvelope: { nil },
            writeEnvelope: { _ in }
        )

        store.receive(try! WatchAgendaEnvelopeCodec.encode(envelope(
            installation: UUID(),
            revision: 1,
            state: .ready,
            tasks: [task(id: 1)]
        )))
        #expect(store.visibleTasks.map(\.id) == [1])

        store.receive(try! WatchAgendaEnvelopeCodec.encode(envelope(
            installation: store.envelope!.phoneInstallationID,
            revision: 2,
            state: .locked,
            tasks: [task(id: 1)]
        )))
        #expect(store.visibleTasks.isEmpty)
        #expect(store.snapshot?.state == .locked)
    }

    @Test(arguments: [
        WidgetAgendaSnapshotState.checking,
        .signedOut,
        .locked,
        .unavailable
    ])
    func everyNonContentAccessStateHidesTasks(_ state: WidgetAgendaSnapshotState) throws {
        let installation = UUID()
        let store = WatchAgendaStore(
            transport: RecordingWatchTransport(),
            readEnvelope: { nil },
            writeEnvelope: { _ in }
        )

        store.receive(try WatchAgendaEnvelopeCodec.encode(envelope(
            installation: installation,
            revision: 1,
            state: .ready,
            tasks: [task(id: 1)]
        )))
        store.receive(try WatchAgendaEnvelopeCodec.encode(envelope(
            installation: installation,
            revision: 2,
            state: state,
            tasks: [task(id: 1)]
        )))

        #expect(store.snapshot?.state == state)
        #expect(store.visibleTasks.isEmpty)
        #expect(store.hiddenTaskCount == 1)
    }

    @Test
    func corruptPayloadPreservesTheLastValidEnvelope() throws {
        let installation = UUID()
        var persisted: [WatchAgendaEnvelope] = []
        let store = WatchAgendaStore(
            transport: RecordingWatchTransport(),
            readEnvelope: { nil },
            writeEnvelope: { persisted.append($0) }
        )
        let valid = envelope(
            installation: installation,
            revision: 1,
            state: .ready,
            tasks: [task(id: 9)]
        )
        store.receive(try WatchAgendaEnvelopeCodec.encode(valid))

        store.receive(Data("not-json".utf8))

        #expect(store.envelope == valid)
        #expect(store.visibleTasks.map(\.id) == [9])
        #expect(persisted == [valid])
        #expect(store.synchronizationMessage == "The latest agenda could not be read. Try syncing again.")
    }

    @Test
    func unsupportedSchemaPreservesTheLastValidEnvelopeAndRequestsAnUpdate() throws {
        let installation = UUID()
        let store = WatchAgendaStore(
            transport: RecordingWatchTransport(),
            readEnvelope: { nil },
            writeEnvelope: { _ in }
        )
        let valid = envelope(
            installation: installation,
            revision: 1,
            state: .ready,
            tasks: [task(id: 7)]
        )
        store.receive(try WatchAgendaEnvelopeCodec.encode(valid))
        var unsupported = envelope(
            installation: installation,
            revision: 2,
            state: .ready,
            tasks: [task(id: 8)]
        )
        unsupported.schemaVersion = 999

        store.receive(try WatchAgendaEnvelopeCodec.encode(unsupported))

        #expect(store.envelope == valid)
        #expect(store.visibleTasks.map(\.id) == [7])
        #expect(store.synchronizationMessage == "Update Kanban Tasker on your iPhone and Apple Watch.")
    }

    @Test
    func offlineCacheRemainsVisibleAndRefreshFailureIsCustomerSafe() async throws {
        let transport = RecordingWatchTransport()
        transport.isReachable = false
        transport.refreshError = WatchAgendaTransportError.phoneUnavailable
        let cached = envelope(
            installation: UUID(),
            revision: 1,
            state: .ready,
            tasks: [task(id: 5)]
        )
        let store = WatchAgendaStore(
            transport: transport,
            readEnvelope: { cached },
            writeEnvelope: { _ in }
        )
        store.start()

        await store.refresh()

        #expect(store.visibleTasks.map(\.id) == [5])
        #expect(store.isReachable == false)
        #expect(store.isRefreshing == false)
        #expect(store.synchronizationMessage == "Open Kanban Tasker on your iPhone and try again.")
    }

    @Test
    func encodedEnvelopeContainsNoCredentialOrBackendFields() throws {
        let encoded = try WatchAgendaEnvelopeCodec.encode(envelope(
            installation: UUID(),
            revision: 1,
            state: .ready,
            tasks: [task(id: 1)]
        ))
        let json = try #require(String(data: encoded, encoding: .utf8)?.lowercased())

        for restrictedKey in [
            "accesstoken",
            "refreshtoken",
            "authorization",
            "transaction",
            "signedurl",
            "billingoverview",
            "servicesecret"
        ] {
            #expect(!json.contains(restrictedKey))
        }
    }

    @Test
    func repeatedRefreshesCoalesce() async {
        let transport = RecordingWatchTransport()
        transport.suspendRefresh = true
        let refreshEnvelope = envelope(
            installation: UUID(),
            revision: 1,
            state: .empty
        )
        transport.refreshData = try! WatchAgendaEnvelopeCodec.encode(refreshEnvelope)
        let store = WatchAgendaStore(
            transport: transport,
            readEnvelope: { nil },
            writeEnvelope: { _ in }
        )

        let first = Task { await store.refresh() }
        await Task.yield()
        let second = Task { await store.refresh() }
        await Task.yield()

        #expect(transport.refreshCount == 1)
        transport.completeRefresh()
        await first.value
        await second.value
        #expect(transport.refreshCount == 1)
    }

    @Test
    func firstSyncConsumesEnvelopeFromImmediateRefreshReply() async throws {
        let transport = RecordingWatchTransport()
        let refreshed = envelope(
            installation: UUID(),
            revision: 1,
            state: .ready,
            tasks: [task(id: 42)]
        )
        transport.refreshData = try WatchAgendaEnvelopeCodec.encode(refreshed)
        var persisted: [WatchAgendaEnvelope] = []
        let store = WatchAgendaStore(
            transport: transport,
            readEnvelope: { nil },
            writeEnvelope: { persisted.append($0) }
        )

        await store.refresh()

        #expect(store.envelope == refreshed)
        #expect(store.visibleTasks.map(\.id) == [42])
        #expect(store.synchronizationMessage == nil)
        #expect(persisted == [refreshed])
    }

    @Test
    func dateBoundaryRegroupsWithoutTransfer() {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(secondsFromGMT: 0)!
        let now = Date(timeIntervalSince1970: 1_786_147_200)
        let yesterday = calendar.date(byAdding: .day, value: -1, to: now)!
        let tomorrow = calendar.date(byAdding: .day, value: 1, to: now)!
        let tasks = [task(id: 1, date: yesterday), task(id: 2, date: now), task(id: 3, date: tomorrow)]

        let grouped = WatchAgendaTaskGrouping.grouped(tasks, now: now, calendar: calendar)
        #expect(grouped[.overdue]?.map(\.id) == [1])
        #expect(grouped[.today]?.map(\.id) == [2])
        #expect(grouped[.upcoming]?.map(\.id) == [3])
    }

    @Test
    func cachedTaskRouteSurvivesStartupAndReopensAfterBack() async throws {
        let transport = RecordingWatchTransport()
        let cached = envelope(installation: UUID(), revision: 1, tasks: [task(id: 10)])
        transport.refreshData = try WatchAgendaEnvelopeCodec.encode(cached)
        let store = WatchAgendaStore(
            transport: transport,
            readEnvelope: { cached },
            writeEnvelope: { _ in }
        )

        // A complication can deliver its route while the root still shows loading.
        #expect(!store.hasStarted)
        store.handle(.task(10))
        #expect(store.navigationPath == [10])
        store.start()
        await store.synchronizeOnLaunch()
        #expect(store.navigationPath == [10])

        // NavigationStack writes Back directly into the same state owner.
        store.navigationPath = []
        #expect(store.requestedTaskID == nil)
        store.handle(.task(10))
        #expect(store.navigationPath == [10])
        store.handle(.task(10))
        #expect(store.navigationPath == [10])

        store.receive(try WatchAgendaEnvelopeCodec.encode(envelope(
            installation: cached.phoneInstallationID, revision: 2, state: .signedOut
        )))
        #expect(store.navigationPath.isEmpty)
        store.handle(.task(10))
        #expect(store.navigationPath.isEmpty)
    }

    @Test
    func missingTaskRouteFallsBackToAgenda() throws {
        let transport = RecordingWatchTransport()
        let store = WatchAgendaStore(
            transport: transport,
            readEnvelope: { nil },
            writeEnvelope: { _ in }
        )
        let installation = UUID()
        store.receive(try WatchAgendaEnvelopeCodec.encode(envelope(
            installation: installation,
            revision: 1,
            state: .ready,
            tasks: [task(id: 10)]
        )))

        store.handle(.task(10))
        #expect(store.requestedTaskID == 10)
        store.handle(.task(999))
        #expect(store.requestedTaskID == nil)
        #expect(WatchAgendaRoute.parse(WatchAgendaRoute.task(10).url) == .task(10))
        #expect(WatchAgendaRoute.parse(WatchAgendaRoute.agenda.url) == .agenda)
        #if BOARDS_COMMUNITY
        #expect(WatchAgendaRoute.task(10).url.scheme == "boards-apple-watch")
        #expect(WatchAgendaRoute.parse(URL(string: "kanbantasker-watch://agenda")!) == nil)
        #else
        #expect(WatchAgendaRoute.task(10).url.scheme == "kanbantasker-watch")
        #endif
    }

    @Test
    func hostedChecklistTraversesThousandRowsWithOneFiftyRowPageAndRealReverseKeys() async throws {
        let transport = RecordingWatchTransport()
        var current = envelope(installation: UUID(), revision: 1, tasks: [task(id: 42)])
        current.snapshot.isServerOrdered = true
        let store = WatchAgendaStore(transport: transport, readEnvelope: { current }, writeEnvelope: { _ in })
        transport.detailHandler = { request in
            let start = request.beforeStepID.map { max($0 - 50, 1) } ?? request.anchorStepID ?? 1
            let end = request.beforeStepID.map { $0 - 1 } ?? min(start + 49, 1000)
            let items = start <= end ? (start...end).map {
                WidgetChecklistItemSnapshot(id: $0, title: " Raw \($0) ", isComplete: $0 % 2 == 0, position: $0)
            } : []
            return try WatchTaskDetailCodec.encode(WatchTaskDetailPage(request: request, items: items,
                totalCount: 1000, completedCount: 500, collectionVersion: "v1", hasMore: end < 1000, hasPrevious: start > 1))
        }
        await store.loadTaskDetail(taskID: 42)
        #expect(store.taskDetail?.items.map(\.id) == Array(1...50))
        for _ in 0..<12 {
            await store.loadTaskDetail(taskID: 42, forward: true)
            #expect((store.taskDetail?.items.count ?? 0) <= 50)
        }
        let first = try #require(store.taskDetail?.items.first?.id)
        await store.loadTaskDetail(taskID: 42, forward: false)
        #expect(transport.detailRequests.last?.beforeStepID == first)
        #expect(store.taskDetail?.items.map(\.id) == Array((first - 50)..<first))
        #expect(store.taskDetail?.totalCount == 1000)
        #expect(store.taskDetail?.completedCount == 500)
        #expect(transport.detailRequests.count == 14)
        #expect(transport.detailRequests.allSatisfy { $0.workspaceID == 1 && $0.taskID == 42 && $0.snapshotRevision == 1 })
    }

    @Test
    func obsoleteRenderedChecklistCallbackCannotPageAReplacementWindow() async throws {
        let transport = RecordingWatchTransport()
        var current = envelope(installation: UUID(), revision: 1, tasks: [task(id: 42)])
        current.snapshot.isServerOrdered = true
        let store = WatchAgendaStore(transport: transport, readEnvelope: { current }, writeEnvelope: { _ in })
        transport.detailHandler = { request in
            try WatchTaskDetailCodec.encode(WatchTaskDetailPage(request: request,
                items: [WidgetChecklistItemSnapshot(id: 1, title: "One", isComplete: false, position: 1)],
                totalCount: 1000, completedCount: 0, collectionVersion: "v1", hasMore: true))
        }
        await store.loadTaskDetail(taskID: 42)
        let previous = try #require(store.taskDetail?.request.requestID)
        await store.loadTaskDetail(taskID: 42)
        await store.loadTaskDetail(taskID: 42, forward: true, expectedPageRequestID: previous)
        #expect(transport.detailRequests.count == 2)
    }

    @Test
    func obsoleteRenderedSnapshotLoadAndDismissCannotAffectReplacementChecklist() async throws {
        let transport = RecordingWatchTransport()
        let installation = UUID()
        var current = envelope(installation: installation, revision: 1, tasks: [task(id: 42), task(id: 43)])
        current.snapshot.isServerOrdered = true
        let store = WatchAgendaStore(transport: transport, readEnvelope: { current }, writeEnvelope: { _ in })
        transport.detailHandler = { request in
            try WatchTaskDetailCodec.encode(WatchTaskDetailPage(
                request: request,
                items: [WidgetChecklistItemSnapshot(id: 1, title: "Raw checklist", isComplete: false, position: 1)],
                totalCount: 1000,
                completedCount: 0,
                collectionVersion: "v1",
                hasMore: true
            ))
        }
        await store.loadTaskDetail(taskID: 42, expectedPhoneInstallationID: installation, expectedSnapshotRevision: 1)
        current.revision = 2
        store.receive(try WatchAgendaEnvelopeCodec.encode(current))
        await store.loadTaskDetail(taskID: 43, expectedPhoneInstallationID: installation, expectedSnapshotRevision: 2)
        let acceptedRequest = try #require(store.taskDetail?.request.requestID)

        await store.loadTaskDetail(taskID: 42, expectedPhoneInstallationID: installation, expectedSnapshotRevision: 1)
        store.closeTaskDetail(taskID: 42, expectedPhoneInstallationID: installation, expectedSnapshotRevision: 1)
        store.closeTaskDetail(taskID: 42, expectedPhoneInstallationID: installation, expectedSnapshotRevision: 2)
        #expect(transport.detailRequests.count == 2)
        #expect(store.taskDetail?.request.requestID == acceptedRequest)
        #expect(store.taskDetail?.request.taskID == 43)

        store.closeTaskDetail(taskID: 43, expectedPhoneInstallationID: installation, expectedSnapshotRevision: 2)
        #expect(store.taskDetail == nil)
        #expect(!store.isLoadingTaskDetail)
    }

    @Test
    func detailResponseAfterNewSnapshotCannotRestoreOldRowsAndOfflineMessageIsTruthful() async throws {
        let transport = RecordingWatchTransport()
        var current = envelope(installation: UUID(), revision: 1, tasks: [task(id: 42)])
        current.snapshot.isServerOrdered = true
        let store = WatchAgendaStore(transport: transport, readEnvelope: { current }, writeEnvelope: { _ in })
        transport.detailHandler = { request in
            var newer = current
            newer.revision = 2
            store.receive(try WatchAgendaEnvelopeCodec.encode(newer))
            return try WatchTaskDetailCodec.encode(WatchTaskDetailPage(request: request,
                items: [WidgetChecklistItemSnapshot(id: 1, title: "Old", isComplete: false, position: 1)],
                totalCount: 1000, completedCount: 0, collectionVersion: "v1", hasMore: true))
        }
        await store.loadTaskDetail(taskID: 42)
        #expect(store.taskDetail == nil)
        #expect(!store.isLoadingTaskDetail)
        transport.detailHandler = { _ in throw WatchAgendaTransportError.phoneUnavailable }
        await store.loadTaskDetail(taskID: 42)
        #expect(store.taskDetail == nil)
        #expect(store.taskDetailMessage?.contains("iPhone") == true)
    }

    private func envelope(
        installation: UUID,
        revision: UInt64,
        state: WidgetAgendaSnapshotState = .ready,
        tasks: [WidgetTaskSnapshot] = []
    ) -> WatchAgendaEnvelope {
        WatchAgendaEnvelope(
            phoneInstallationID: installation,
            revision: revision,
            transferredAt: Date(timeIntervalSince1970: TimeInterval(revision)),
            totalTaskCount: tasks.count,
            snapshot: WidgetAgendaSnapshot(
                generatedAt: Date(timeIntervalSince1970: TimeInterval(revision)),
                state: state,
                scopeLabel: "Workspace",
                selectedWorkspaceName: "Workspace",
                message: nil,
                tasks: tasks
            )
        )
    }

    private func task(id: Int, date: Date? = nil) -> WidgetTaskSnapshot {
        WidgetTaskSnapshot(
            id: id,
            workspaceId: 1,
            workspaceName: "Workspace",
            title: "Task \(id)",
            boardName: "Board",
            columnName: "Ready",
            priority: "medium",
            dueAt: date,
            startAt: nil,
            endAt: nil,
            checklistCount: 2,
            completedChecklistCount: 1,
            tags: ["Launch"]
        )
    }
}

@MainActor
private final class RecordingWatchTransport: WatchAgendaTransport {
    var onEnvelopeData: ((Data) -> Void)?
    var onReachabilityChanged: ((Bool) -> Void)?
    var isReachable = true
    var refreshCount = 0
    var suspendRefresh = false
    var refreshError: (any Error)?
    var refreshData = Data()
    var detailRequests: [WatchTaskDetailRequest] = []
    var detailHandler: (@MainActor (WatchTaskDetailRequest) async throws -> Data)?
    private var refreshContinuation: CheckedContinuation<Data, Never>?

    func activate() {}

    func requestTaskDetail(_ request: WatchTaskDetailRequest) async throws -> Data {
        detailRequests.append(request)
        guard let detailHandler else { throw WatchAgendaTransportError.phoneUnavailable }
        return try await detailHandler(request)
    }

    func requestRefresh() async throws -> Data {
        refreshCount += 1
        if let refreshError {
            throw refreshError
        }
        guard suspendRefresh else { return refreshData }
        return await withCheckedContinuation { continuation in
            refreshContinuation = continuation
        }
    }

    func completeRefresh() {
        refreshContinuation?.resume(returning: refreshData)
        refreshContinuation = nil
    }

    func setReachable(_ reachable: Bool) {
        isReachable = reachable
        onReachabilityChanged?(reachable)
    }
}

@MainActor
private final class RefreshFallbackGate {
    private var continuation: CheckedContinuation<Void, Never>?
    private var isOpen = false

    func wait() async {
        guard !isOpen else { return }
        await withCheckedContinuation { continuation in
            self.continuation = continuation
        }
    }

    func resume() {
        isOpen = true
        continuation?.resume()
        continuation = nil
    }
}
