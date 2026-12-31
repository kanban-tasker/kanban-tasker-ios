import XCTest
import Observation
import SwiftUI
#if os(iOS)
import UIKit
#elseif os(macOS)
import AppKit
#endif
@testable import KanbanTasker

private let expectedAccessDenial = AppConfiguration.independent
    ? "This account does not have workspace access on this server."
    : "Subscribe to use your cloud workspace."

/// Offline fixtures must never inherit a real Mac/simulator account's Keychain
/// session. Hosted tests still opt in explicitly with their mock AuthService.
@MainActor
private var isolatedWorkspaceConfiguration: AppConfiguration {
    var configuration = AppConfiguration.current
    configuration.apiBaseURL = URL(string: "https://workspace-fixtures.example.test")!
    return configuration
}

nonisolated private final class HeldAttachmentURLProtocol: URLProtocol {
    override class func canInit(with request: URLRequest) -> Bool { request.url?.host == "storage.example.test" }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() {} // Await cancellation without issuing any network request.
    override func stopLoading() {}
}

nonisolated private final class AttachmentReceiptURLProtocol: URLProtocol {
    override class func canInit(with request: URLRequest) -> Bool { request.url?.host == "storage.example.test" }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() {
        let response = HTTPURLResponse(url: request.url!, statusCode: 201, httpVersion: nil, headerFields: ["ETag": "fixture"])!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: Data()); client?.urlProtocolDidFinishLoading(self)
    }
    override func stopLoading() {}
}

@MainActor
final class WorkspaceStoreTests: XCTestCase {
    func testHostedConfiguredColumnReceiptNeverDrainsCompleteTaskGraph() async {
        let (store, api, _, renamed) = await columnReconciliationFixture()
        var configuration = isolatedWorkspaceConfiguration
        configuration.authMode = .microsoft
        let hosted = WorkspaceStore(configuration: configuration)
        hosted.api = api
        hosted.authService = MutableAuthService(isAuthenticated: true)
        hosted.isSignedIn = true
        hosted.selectedWorkspaceId = store.selectedWorkspaceId
        hosted.tasks = store.tasks
        let cached = hosted.tasks
        let window = hosted.makeConfiguredColumnWindow(boardId: 1)
        await window.refresh()
        let saved = await window.save(.write(renamed))
        XCTAssertTrue(saved)
        XCTAssertEqual(api.columnWrites, 1)
        XCTAssertEqual(api.fullTaskLoads, 0)
        XCTAssertTrue(api.taskReadBoardIDs.isEmpty)
        XCTAssertEqual(hosted.tasks, cached)
        XCTAssertEqual(hosted.columnsByBoard[1]?.first?.columnName, "Renamed")
    }

    func testColumnReconciliationReadsOnlyItsBoardAndPreservesUnrelatedStateAndChecklist() async {
        let (store, api, window, renamed) = await columnReconciliationFixture()
        let unrelated = store.tasks.first { $0.boardId == 2 }
        let saved = await window.save(.write(renamed))
        XCTAssertTrue(saved)
        XCTAssertEqual(api.columnWrites, 1)
        XCTAssertEqual(api.taskReadBoardIDs.compactMap { $0 }, [1])
        XCTAssertFalse(api.taskReadBoardIDs.contains { $0 == nil })
        XCTAssertEqual(store.tasks.first { $0.boardId == 2 }, unrelated)
        XCTAssertEqual(store.tasks.first { $0.id == 1 }?.category, "Renamed")
        XCTAssertEqual(store.tasks.first { $0.id == 1 }?.steps?.map(\.title), ["Keep checklist"])
        XCTAssertEqual(store.selectedBoardId, 2, "A background reconciliation cannot change navigation")
        XCTAssertEqual(store.tagCatalog.count, 1)
        XCTAssertNil(store.errorMessage)
    }

    func testColumnReconciliationFailureKeepsCacheAndCannotReplayAcknowledgedWrite() async {
        let (store, api, window, renamed) = await columnReconciliationFixture()
        let cached = store.tasks
        api.taskReadError = APIError.requestFailed(429, "Please wait a moment and try again.")
        let saved = await window.save(.write(renamed))
        XCTAssertTrue(saved)
        XCTAssertEqual(api.columnWrites, 1)
        XCTAssertEqual(store.tasks, cached)
        XCTAssertTrue(store.errorMessage?.hasPrefix("Column changes saved.") == true)
        await window.refresh()
        XCTAssertEqual(api.columnWrites, 1)
    }

    func testColumnReconciliationCannotPublishIntoAnotherWorkspace() async {
        let (store, api, window, renamed) = await columnReconciliationFixture()
        let gate = SuspendedWorkspaceLoadGate()
        api.taskLoadGate = gate
        let operation = Task { await window.save(.write(renamed)) }
        await gate.waitUntilEntered()
        store.selectedWorkspaceId = 9
        let replacement = task(id: 9, boardId: 7, workspaceId: 9, workspaceName: "Client", columnName: "Ready")
        store.tasks = [replacement]
        store.columnsByBoard = [:]
        await gate.resume()
        let saved = await operation.value
        XCTAssertTrue(saved)
        XCTAssertEqual(store.tasks, [replacement])
        XCTAssertTrue(store.columnsByBoard.isEmpty)
        XCTAssertNil(store.errorMessage)
    }

    func testColumnReconciliationAcknowledgementDoesNotBypassAuthoritativeAccessDenial() async {
        let (store, api, window, renamed) = await columnReconciliationFixture()
        api.taskReadError = APIError.requestFailed(402, "Subscribe to continue.",
            rawBody: #"{"code":"workspace_access","error":"Subscribe to continue."}"#,
            path: "api/v1/workspaces/5/tasks")
        let saved = await window.save(.write(renamed))
        XCTAssertTrue(saved, "The earlier acknowledged write must not be offered again")
        XCTAssertEqual(api.columnWrites, 1)
        guard case .subscriptionRequired = store.workspaceAccessState else {
            XCTFail("An authoritative denial must gate the cached workspace"); return
        }
        XCTAssertNil(store.errorMessage)
    }

    func testColumnReconciliationRejectsForeignMetadataAndClearsContradictedCachedSteps() async {
        let (store, api, window, renamed) = await columnReconciliationFixture()
        let cached = store.tasks
        api.scopedTasksOverride = [task(id: 20, boardId: 2, workspaceId: 5, workspaceName: "Personal", columnName: "Other")]
        let saved = await window.save(.write(renamed))
        XCTAssertTrue(saved)
        XCTAssertEqual(store.tasks, cached)
        XCTAssertNotNil(store.errorMessage)

        api.scopedTasksOverride = nil
        api.tasksByWorkspace[5]?[0].checklistCount = 0
        api.tasksByWorkspace[5]?[0].completedChecklistCount = 0
        let savedAgain = await window.save(.write(renamed))
        XCTAssertTrue(savedAgain)
        XCTAssertNil(store.tasks.first { $0.id == 1 }?.steps)
    }

    private func columnReconciliationFixture() async -> (WorkspaceStore, CrossWorkspaceTaskMockAPI, ConfiguredColumnWindow, KanbanColumn) {
        let api = CrossWorkspaceTaskMockAPI()
        let store = WorkspaceStore(configuration: isolatedWorkspaceConfiguration)
        store.api = api
        store.selectedWorkspaceId = 5
        store.selectedBoardId = 2
        store.tagCatalog = [TaskTag(id: 1, workspaceId: 5, name: "Unrelated", normalizedName: "unrelated",
                                   colorHex: "#0A84FF", createdAt: nil, updatedAt: nil)]
        var cached = task(id: 1, boardId: 1, workspaceId: 5, workspaceName: "Personal", columnName: "Open")
        cached.steps = [TaskStep(id: 1, taskId: 1, title: "Keep checklist", isComplete: false, position: 0)]
        cached.checklistCount = 1
        cached.completedChecklistCount = 0
        store.tasks = [cached, task(id: 2, boardId: 2, workspaceId: 5, workspaceName: "Personal", columnName: "Other")]
        var projection = cached
        projection.category = "Renamed"
        projection.steps = nil
        api.tasksByWorkspace[5] = [projection]
        let renamed = column(id: 10, boardId: 1, name: "Renamed")
        api.columnsOverride = [renamed]
        let window = store.makeConfiguredColumnWindow(boardId: 1)
        await window.refresh()
        return (store, api, window, renamed)
    }
    private func attachmentHostedStore(_ api: CrossWorkspaceTaskMockAPI, transfer: AttachmentTransferClient = AttachmentTransferClient()) -> WorkspaceStore {
        api.attachmentFixtureCount = 1000
        var configuration = isolatedWorkspaceConfiguration; configuration.authMode = .microsoft
        let store = WorkspaceStore(configuration: configuration, attachmentTransferClient: transfer)
        store.api = api; store.authService = MutableAuthService(isAuthenticated: true)
        store.isSignedIn = true; store.selectedWorkspaceId = 5
        store.workspaces = [workspace(id: 5, name: "Personal")]
        store.boards = [board(id: 1, workspaceId: 5, name: "Board")]
        return store
    }

    func testHostedAttachmentsUseBoundedActualEditorCatalogAndFullAuthoritativeCountWithoutDrain() async {
        let api = CrossWorkspaceTaskMockAPI(), store = attachmentHostedStore(api)
        await store.openTask(task(id: 42, boardId: 1, workspaceId: 5, workspaceName: "Personal"))
        store.reconcileTaskAttachmentAccess(.allowed); await store.loadSelectedTaskAttachments()
        XCTAssertEqual(store.editorAttachments.count, 50); XCTAssertEqual(store.editorAttachmentCount, 1000)
        XCTAssertTrue(store.selectedTaskAttachments.isEmpty); XCTAssertEqual(api.fullAttachmentReads, 0)
        XCTAssertTrue(api.attachmentPageRequests.allSatisfy { $0.pageSize <= 50 })
        for _ in 0..<10 { await store.continueAttachments(forward: true) }
        XCTAssertLessThanOrEqual(store.editorAttachments.count, 300)
    }

    func testLocalAttachmentsRetainCompleteLegacyCatalog() async {
        let api = CrossWorkspaceTaskMockAPI(); var configuration = isolatedWorkspaceConfiguration; configuration.authMode = .localDevelopment
        api.attachmentFixtureCount = 1000
        let store = WorkspaceStore(configuration: configuration); store.api = api; store.isSignedIn = true
        store.selectedWorkspaceId = 5; store.selectedTaskWorkspaceId = 5
        store.selectedTask = task(id: 42, boardId: 1, workspaceId: 5, workspaceName: "Personal")
        await store.loadSelectedTaskAttachments()
        XCTAssertEqual(store.editorAttachments.count, 1000); XCTAssertEqual(api.fullAttachmentReads, 1)
        XCTAssertTrue(api.attachmentPageRequests.isEmpty)
    }

    func testHeldSameTaskOldOpeningAttachmentDenialCannotRetireReopenedCatalog() async {
        let api = CrossWorkspaceTaskMockAPI(), store = attachmentHostedStore(api), gate = SuspendedWorkspaceLoadGate()
        let edited = task(id: 42, boardId: 1, workspaceId: 5, workspaceName: "Personal")
        await store.openTask(edited); store.reconcileTaskAttachmentAccess(.allowed)
        api.attachmentPageGate = gate; api.attachmentPageError = APIError.requestFailed(403, "Old opening")
        let old = Task { await store.loadSelectedTaskAttachments() }; await gate.waitUntilEntered()
        api.attachmentPageGate = nil; api.attachmentPageError = nil
        await store.openTask(edited); store.reconcileTaskAttachmentAccess(.allowed); await store.loadSelectedTaskAttachments()
        let fresh = store.editorAttachments
        await gate.resume(); await old.value
        XCTAssertEqual(store.editorAttachments, fresh); XCTAssertEqual(store.editorAttachmentCount, 1000)
        XCTAssertFalse(store.attachmentCatalogViewport.hasLostAuthority)
    }

    func testHeldAttachmentDownloadForOldSameTaskOpeningNeverStartsSignedURLDownload() async {
        let api = CrossWorkspaceTaskMockAPI(), store = attachmentHostedStore(api), gate = SuspendedWorkspaceLoadGate()
        let edited = task(id: 42, boardId: 1, workspaceId: 5, workspaceName: "Personal")
        await store.openTask(edited); store.reconcileTaskAttachmentAccess(.allowed)
        api.attachmentDownloadGate = gate
        let old = Task { await store.downloadAttachmentToTemporaryFile(api.attachment(id: 1000, taskID: 42, workspaceID: 5)) }
        await gate.waitUntilEntered(); await store.openTask(edited); store.reconcileTaskAttachmentAccess(.allowed)
        await gate.resume(); let result = await old.value
        XCTAssertNil(result); XCTAssertNil(store.taskAttachmentErrorMessage)
    }

    func testAttachmentDeleteAcknowledgementSurvivesFollowUpReadFailureWithoutReplayingOrResurrection() async {
        let api = CrossWorkspaceTaskMockAPI(), store = attachmentHostedStore(api)
        await store.openTask(task(id: 42, boardId: 1, workspaceId: 5, workspaceName: "Personal"))
        store.reconcileTaskAttachmentAccess(.allowed); await store.loadSelectedTaskAttachments()
        let removed = store.editorAttachments[0]; api.attachmentPageError = APIError.requestFailed(503, "Follow-up read")
        await store.deleteAttachment(removed)
        XCTAssertEqual(api.deletedAttachmentIDs, [removed.id]); XCTAssertFalse(store.editorAttachments.contains { $0.id == removed.id })
        XCTAssertNil(store.editorAttachmentCount); XCTAssertNotNil(store.editorAttachmentError)
    }

    func testKnownUploadCompletionFollowUpFailureKeepsIndependentReceiptAndCannotRetryUpload() async throws {
        let fixture = try await preparedAttachmentUploadStore(); let store = fixture.store, api = fixture.api
        defer { try? FileManager.default.removeItem(at: fixture.source.fileURL) }
        api.attachmentPageError = APIError.requestFailed(503, "Read only")
        let stagedURL = try startStagedUpload(store, copying: fixture.source)
        await assertEventually { store.attachmentUploadRows.first?.status == .complete && store.editorAttachmentError != nil }
        await assertEventually { !FileManager.default.fileExists(atPath: stagedURL.path) }
        XCTAssertEqual(try Data(contentsOf: fixture.source.fileURL), Data("fixture".utf8))
        let row = try XCTUnwrap(store.attachmentUploadRows.first)
        XCTAssertEqual(store.completedAttachmentReceipts[row.id]?.id, 401)
        XCTAssertNil(store.editorAttachmentCount); XCTAssertNotNil(store.editorAttachmentError)
        store.retryAttachmentUpload(row); await Task.yield()
        XCTAssertEqual(api.attachmentUploadRequests.count, 1); XCTAssertEqual(api.completedAttachmentIDs, [401])
        XCTAssertTrue(api.canceledAttachmentIDs.isEmpty)
    }

    func testHeldKnownUploadCompletionAfterSameTaskReopenNeverCancelsOrPublishesIntoNewOpening() async throws {
        let fixture = try await preparedAttachmentUploadStore(); let store = fixture.store, api = fixture.api
        defer { try? FileManager.default.removeItem(at: fixture.source.fileURL) }
        let gate = SuspendedWorkspaceLoadGate(); api.attachmentCompleteGate = gate
        store.startAttachmentUploads([fixture.source]); await gate.waitUntilEntered()
        await store.openTask(task(id: 42, boardId: 1, workspaceId: 5, workspaceName: "Personal"))
        store.reconcileTaskAttachmentAccess(.allowed); await store.loadSelectedTaskAttachments()
        let rows = store.editorAttachments; await gate.resume()
        await assertEventually { api.attachmentCompletionReturns == 1 }
        for _ in 0..<10 { await Task.yield() }
        XCTAssertEqual(store.editorAttachments, rows); XCTAssertTrue(store.attachmentUploadRows.isEmpty)
        XCTAssertTrue(store.completedAttachmentReceipts.isEmpty); XCTAssertTrue(api.canceledAttachmentIDs.isEmpty)
        XCTAssertEqual(api.attachmentUploadRequests.count, 1); XCTAssertEqual(api.completedAttachmentIDs, [401])
        store.closeTaskEditor()
        XCTAssertEqual(try Data(contentsOf: fixture.source.fileURL), Data("fixture".utf8),
                       "A borrowed source is not owned by the upload or the editor")
    }

    private func preparedAttachmentUploadStore(holdTransfer: Bool = false) async throws -> (store: WorkspaceStore, api: CrossWorkspaceTaskMockAPI, source: AttachmentUploadSource) {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = holdTransfer ? [HeldAttachmentURLProtocol.self] : [AttachmentReceiptURLProtocol.self]
        let transfer = AttachmentTransferClient(session: URLSession(configuration: configuration))
        let api = CrossWorkspaceTaskMockAPI(), store = attachmentHostedStore(api, transfer: transfer)
        await store.openTask(task(id: 42, boardId: 1, workspaceId: 5, workspaceName: "Personal"))
        store.reconcileTaskAttachmentAccess(.allowed); api.attachmentSuccessfulUpload = true
        let file = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try Data("fixture".utf8).write(to: file)
        return (store, api, AttachmentUploadSource(fileURL: file, fileName: "fixture.txt", contentType: "text/plain", sizeBytes: 7))
    }

    // Return a URL, not the lease: only the store and active transfer may keep the copy alive.
    private func startStagedUpload(_ store: WorkspaceStore, copying source: AttachmentUploadSource) throws -> URL {
        let staged = try StagedAttachmentUpload(copying: source.fileURL, fileName: source.fileName,
                                                contentType: source.contentType)
        XCTAssertNotEqual(staged.source.fileURL, source.fileURL)
        store.startStagedAttachmentUploads([staged])
        return staged.source.fileURL
    }

    func testStagedUploadFailureKeepsCopyDuringAccessRecheckAndReleasesOnTeardownOrFeatureLoss() async throws {
        for closeEditor in [true, false] {
            let (store, api, source) = try await preparedAttachmentUploadStore()
            defer { try? FileManager.default.removeItem(at: source.fileURL) }
            api.attachmentSuccessfulUpload = false
            let stagedURL = try startStagedUpload(store, copying: source)
            await assertEventually { store.attachmentUploadRows.first?.status == .failed }
            let failed = try XCTUnwrap(store.attachmentUploadRows.first)
            for access in [BillingFeatureAccess.checking, .unavailable] {
                store.reconcileTaskAttachmentAccess(access)
                store.retryAttachmentUpload(failed)
                XCTAssertEqual(try Data(contentsOf: stagedURL), Data("fixture".utf8))
            }
            XCTAssertEqual(api.attachmentUploadRequests.count, 1)
            if closeEditor { store.closeTaskEditor() }
            else { store.reconcileTaskAttachmentAccess(.requiresPersonal) }
            await assertEventually { !FileManager.default.fileExists(atPath: stagedURL.path) }
            XCTAssertTrue(store.attachmentUploadRows.isEmpty)
            XCTAssertEqual(try Data(contentsOf: source.fileURL), Data("fixture".utf8))
        }
    }

    func testStagedUploadLateDenialAfterCancelRetiresAccessWithoutRestoringRetry() async throws {
        let (store, api, source) = try await preparedAttachmentUploadStore()
        defer { try? FileManager.default.removeItem(at: source.fileURL) }
        let gate = SuspendedWorkspaceLoadGate()
        api.attachmentSuccessfulUpload = false
        api.attachmentUploadGate = gate
        api.attachmentUploadError = APIError.requestFailed(403, "Denied")
        let stagedURL = try startStagedUpload(store, copying: source)
        await gate.waitUntilEntered()
        let queued = try XCTUnwrap(store.attachmentUploadRows.first)
        store.cancelAttachmentUpload(queued)
        await gate.resume()
        await assertEventually { store.attachmentCatalogViewport.hasLostAuthority }
        XCTAssertFalse(FileManager.default.fileExists(atPath: stagedURL.path))
        XCTAssertEqual(store.attachmentUploadRows.first?.status, .canceled)
        XCTAssertTrue(api.completedAttachmentIDs.isEmpty)
    }

    func testCancelActiveStagedTransferStopsOnceAndDoesNotFinish() async throws {
        let (store, api, source) = try await preparedAttachmentUploadStore(holdTransfer: true)
        defer { try? FileManager.default.removeItem(at: source.fileURL) }
        let stagedURL = try startStagedUpload(store, copying: source)
        await assertEventually { store.attachmentUploadRows.first?.status == .uploading }
        let active = try XCTUnwrap(store.attachmentUploadRows.first)
        XCTAssertTrue(FileManager.default.fileExists(atPath: stagedURL.path))
        store.cancelAttachmentUpload(active)
        store.cancelAttachmentUpload(active)
        await assertEventually { !api.canceledAttachmentIDs.isEmpty && !FileManager.default.fileExists(atPath: stagedURL.path) }
        XCTAssertEqual(api.canceledAttachmentIDs, [401])
        XCTAssertTrue(api.completedAttachmentIDs.isEmpty)
        XCTAssertEqual(store.attachmentUploadRows.first?.status, .canceled)
        XCTAssertEqual(try Data(contentsOf: source.fileURL), Data("fixture".utf8))
    }

    func testStagedUploadImmediateCancellationReleasesCopyWithoutStartingTransfer() async throws {
        let (store, api, source) = try await preparedAttachmentUploadStore()
        defer { try? FileManager.default.removeItem(at: source.fileURL) }
        store.startStagedAttachmentUploads([try StagedAttachmentUpload(data: Data("fixture".utf8),
            fileName: source.fileName, contentType: source.contentType)])
        let queued = try XCTUnwrap(store.attachmentUploadRows.first)
        XCTAssertTrue(FileManager.default.fileExists(atPath: queued.source.fileURL.path))
        store.cancelAttachmentUpload(queued)
        await assertEventually { !FileManager.default.fileExists(atPath: queued.source.fileURL.path) }
        XCTAssertEqual(store.attachmentUploadRows.first?.status, .canceled)
        XCTAssertTrue(api.attachmentUploadRequests.isEmpty)
    }

    func testLocalAttachmentRetryTransfersOwnershipToReplacementRow() async throws {
        var config = isolatedWorkspaceConfiguration
        config.authMode = .localDevelopment
        let api = CrossWorkspaceTaskMockAPI()
        let store = WorkspaceStore(configuration: config)
        store.api = api
        store.isSignedIn = true
        store.selectedWorkspaceId = 5
        store.selectedTaskWorkspaceId = 5
        store.selectedTask = task(id: 42, boardId: 1, workspaceId: 5, workspaceName: "Personal")
        store.reconcileTaskAttachmentAccess(.allowed)
        let data = Data("local".utf8)
        store.startStagedAttachmentUploads([try StagedAttachmentUpload(data: data, fileName: "local.txt", contentType: "text/plain")])
        await assertEventually { store.attachmentUploadRows.first?.status == .failed }
        let first = try XCTUnwrap(store.attachmentUploadRows.first)
        store.retryAttachmentUpload(first)
        await assertEventually { store.attachmentUploadRows.first?.status == .failed }
        XCTAssertEqual(api.attachmentUploadRequests.count, 2)
        XCTAssertNotEqual(store.attachmentUploadRows.first?.id, first.id)
        XCTAssertEqual(store.attachmentUploadRows.first?.source, first.source)
        XCTAssertEqual(try Data(contentsOf: first.source.fileURL), data)
        store.closeTaskEditor()
        XCTAssertFalse(FileManager.default.fileExists(atPath: first.source.fileURL.path))
    }

    func testInvalidUploadReceiptRetainsBytesUntilSameIDProofWithoutReplay() async throws {
        for invalid in ["attachment", "task", "workspace", "pending", "size", "deleted"] {
            let (store, api, source) = try await preparedAttachmentUploadStore()
            defer { try? FileManager.default.removeItem(at: source.fileURL) }
            var receipt = api.attachment(id: 401, taskID: 42, workspaceID: 5)
            switch invalid {
            case "attachment": receipt.id = 402
            case "task": receipt.taskId = 43
            case "workspace": receipt.workspaceId = 6
            case "pending": receipt.uploadStatus = "pending"; receipt.completedAt = Date()
            case "size": receipt.sizeBytes += 1
            default: receipt.deletedAt = Date()
            }
            api.attachmentCompleteOverride = receipt
            api.attachmentPageError = APIError.requestFailed(503, "Unavailable")
            let stagedURL = try startStagedUpload(store, copying: source)
            await assertEventually { store.attachmentUploadRows.first.map { [.failed, .complete].contains($0.status) } == true }
            let failed = try XCTUnwrap(store.attachmentUploadRows.first)
            XCTAssertEqual(failed.status, .failed, invalid)
            XCTAssertTrue(store.completedAttachmentReceipts.isEmpty)
            guard failed.status == .failed else { continue }
            store.retryAttachmentUpload(failed)
            await assertEventually { store.attachmentUploadRows.first?.status == .failed }
            XCTAssertEqual(try Data(contentsOf: stagedURL), Data("fixture".utf8))
            api.attachmentPageError = nil
            store.retryAttachmentUpload(failed)
            await assertEventually { store.attachmentUploadRows.first?.status == .complete }
            XCTAssertEqual(store.completedAttachmentReceipts[failed.id]?.id, 401)
            XCTAssertFalse(FileManager.default.fileExists(atPath: stagedURL.path))
            XCTAssertEqual(api.attachmentUploadRequests.count, 1)
            XCTAssertEqual(api.completedAttachmentIDs, [401])
            XCTAssertTrue(api.canceledAttachmentIDs.isEmpty)
        }
    }

    func testLostCommittedCompletionExplicitRetryResolvesSameIDWithoutCreateTransferOrCompleteReplay() async throws {
        let fixture = try await preparedAttachmentUploadStore(); let store = fixture.store, api = fixture.api
        defer { try? FileManager.default.removeItem(at: fixture.source.fileURL) }
        api.attachmentCompleteError = APIError.requestFailed(503, "Lost completed response")
        store.startAttachmentUploads([fixture.source]); await assertEventually { store.attachmentUploadRows.first?.status == .failed }
        let failed = try XCTUnwrap(store.attachmentUploadRows.first), originalKey = failed.clientUploadId
        XCTAssertEqual(failed.attachmentId, 401); XCTAssertTrue(api.attachmentBackendActive); XCTAssertTrue(api.canceledAttachmentIDs.isEmpty)
        api.attachmentCompleteError = nil; store.retryAttachmentUpload(failed); store.retryAttachmentUpload(failed)
        await assertEventually { store.attachmentUploadRows.first?.status == .complete }
        XCTAssertEqual(store.attachmentUploadRows.first?.clientUploadId, originalKey)
        XCTAssertEqual(api.attachmentUploadRequests.count, 1); XCTAssertEqual(api.completedAttachmentIDs, [401])
        XCTAssertTrue(api.attachmentPageRequests.contains { $0.anchorID == 401 && $0.pageSize == 1 })
    }

    func testConfirmedAttachmentCompletionExpiryKeepsCopyForOneExplicitReplacement() async throws {
        let (store, api, source) = try await preparedAttachmentUploadStore()
        defer { try? FileManager.default.removeItem(at: source.fileURL) }
        api.attachmentFixtureCount = 0
        api.attachmentCompleteCommitsBeforeError = false
        api.attachmentCompleteError = APIError.requestFailed(410, "Expired",
            rawBody: #"{"error":"Expired","code":"upload_expired"}"#)
        let stagedURL = try startStagedUpload(store, copying: source)
        await assertEventually { store.attachmentUploadRows.first?.status == .failed }
        let failed = try XCTUnwrap(store.attachmentUploadRows.first)
        XCTAssertNil(failed.attachmentId)
        XCTAssertTrue(store.canRetryAttachmentUpload(failed))
        XCTAssertEqual(api.completedAttachmentIDs, [401])
        XCTAssertTrue(api.canceledAttachmentIDs.isEmpty)
        XCTAssertEqual(try Data(contentsOf: stagedURL), Data("fixture".utf8))

        api.attachmentCompleteError = nil
        api.attachmentReservationID = 402
        store.reconcileTaskAttachmentAccess(.checking)
        store.retryAttachmentUpload(failed)
        XCTAssertEqual(api.attachmentUploadRequests.count, 1)
        store.reconcileTaskAttachmentAccess(.allowed)
        store.retryAttachmentUpload(failed)
        store.retryAttachmentUpload(failed)
        await assertEventually { store.attachmentUploadRows.first?.status == .complete }
        XCTAssertEqual(api.completedAttachmentIDs, [401, 402])
        XCTAssertEqual(api.attachmentUploadRequests.count, 2)
        XCTAssertTrue(api.attachmentUploadRequests.allSatisfy { $0.clientUploadId == failed.clientUploadId })
        XCTAssertEqual(store.completedAttachmentReceipts[failed.id]?.id, 402)
        XCTAssertTrue(api.canceledAttachmentIDs.isEmpty)
        // The completed receipt is shown until a fresh catalog includes it.
        await assertEventually { !store.isLoadingEditorAttachments }
        api.attachmentCatalogIDs = [402]
        await store.loadSelectedTaskAttachments()
        XCTAssertEqual(store.editorAttachmentCount, 1)
        XCTAssertEqual(store.editorAttachments.map(\.id), [402])
        XCTAssertTrue(store.attachmentUploadRows.isEmpty)
        XCTAssertTrue(store.completedAttachmentReceipts.isEmpty)
        store.retryAttachmentUpload(failed)
        XCTAssertEqual(api.attachmentUploadRequests.count, 2)
        await assertEventually { !FileManager.default.fileExists(atPath: stagedURL.path) }
        XCTAssertEqual(try Data(contentsOf: source.fileURL), Data("fixture".utf8))
    }

    func testRepeatedAttachmentExpiryRequiresDistinctExplicitRetries() async throws {
        let (store, api, source) = try await preparedAttachmentUploadStore()
        defer { try? FileManager.default.removeItem(at: source.fileURL) }
        api.attachmentFixtureCount = 0
        api.attachmentCompleteCommitsBeforeError = false
        api.attachmentCompleteError = APIError.requestFailed(410, "Gone",
            rawBody: #"{"status":410,"extensions":{"code":"upload_expired"}}"#)
        let staged = try startStagedUpload(store, copying: source)
        await assertEventually { store.attachmentUploadRows.first?.status == .failed }
        let first = try XCTUnwrap(store.attachmentUploadRows.first)
        XCTAssertNil(first.attachmentId)
        let gate = SuspendedWorkspaceLoadGate()
        api.attachmentCompleteGate = gate
        api.attachmentReservationID = 402
        store.retryAttachmentUpload(first)
        try await gate.waitUntilEntered(before: .now.advanced(by: .seconds(3)))
        store.retryAttachmentUpload(first)
        XCTAssertEqual(store.attachmentUploadRows.first?.attachmentId, 402)
        await gate.resume()
        await assertEventually { store.attachmentUploadRows.first?.status == .failed }
        let second = try XCTUnwrap(store.attachmentUploadRows.first)
        XCTAssertNil(second.attachmentId)
        XCTAssertEqual(api.completedAttachmentIDs, [401, 402])
        XCTAssertEqual(try Data(contentsOf: staged), Data("fixture".utf8))

        api.attachmentCompleteGate = nil
        api.attachmentCompleteError = nil
        api.attachmentReservationID = 403
        store.retryAttachmentUpload(second)
        await assertEventually { store.attachmentUploadRows.first?.status == .complete }
        XCTAssertEqual(api.completedAttachmentIDs, [401, 402, 403])
        XCTAssertEqual(api.attachmentUploadRequests.count, 3)
        XCTAssertTrue(api.attachmentUploadRequests.allSatisfy { $0.clientUploadId == first.clientUploadId })
        XCTAssertTrue(api.canceledAttachmentIDs.isEmpty)
        await assertEventually { !FileManager.default.fileExists(atPath: staged.path) }
    }

    func testAttachmentTimeoutRechecksAccessAfterSuspendedLookup() async throws {
        let (store, api, source) = try await preparedAttachmentUploadStore()
        defer { try? FileManager.default.removeItem(at: source.fileURL) }
        api.attachmentFixtureCount = 0
        api.attachmentCompleteCommitsBeforeError = false
        api.attachmentCompleteError = URLError(.timedOut)
        let staged = try startStagedUpload(store, copying: source)
        await assertEventually { store.attachmentUploadRows.first?.status == .failed }
        let first = try XCTUnwrap(store.attachmentUploadRows.first)
        XCTAssertEqual(first.attachmentId, 401)
        let gate = SuspendedWorkspaceLoadGate()
        api.attachmentPageGate = gate
        api.attachmentCompleteError = nil
        store.retryAttachmentUpload(first)
        try await gate.waitUntilEntered(before: .now.advanced(by: .seconds(3)))
        store.reconcileTaskAttachmentAccess(.checking)
        api.attachmentPageGate = nil
        await gate.resume()
        await assertEventually { store.attachmentUploadRows.first?.status == .failed }
        XCTAssertFalse(store.canRetryAttachmentUpload(first))
        XCTAssertEqual(api.attachmentUploadRequests.count, 1)
        XCTAssertEqual(try Data(contentsOf: staged), Data("fixture".utf8))
        store.reconcileTaskAttachmentAccess(.allowed)
        store.retryAttachmentUpload(first)
        await assertEventually { store.attachmentUploadRows.first?.status == .complete }
        XCTAssertEqual(api.completedAttachmentIDs, [401, 401])
        XCTAssertTrue(api.canceledAttachmentIDs.isEmpty)
        await assertEventually { !FileManager.default.fileExists(atPath: staged.path) }
    }

    func testHeldAttachmentExpiryCannotPublishOrRetryAfterAccountSwitch() async throws {
        let (store, api, source) = try await preparedAttachmentUploadStore()
        defer { try? FileManager.default.removeItem(at: source.fileURL) }
        let gate = SuspendedWorkspaceLoadGate()
        api.attachmentCompleteGate = gate
        api.attachmentCompleteCommitsBeforeError = false
        api.attachmentCompleteError = APIError.requestFailed(410, "Expired", rawBody: #"{"code":"upload_expired"}"#)
        let staged = try startStagedUpload(store, copying: source)
        try await gate.waitUntilEntered(before: .now.advanced(by: .seconds(3)))
        let old = try XCTUnwrap(store.attachmentUploadRows.first)
        await store.signOut()
        let replacement = CrossWorkspaceTaskMockAPI()
        store.api = replacement
        store.authService = MutableAuthService(isAuthenticated: true)
        store.isSignedIn = true
        store.selectedWorkspaceId = 5
        store.workspaces = [workspace(id: 5, name: "Personal")]
        store.boards = [board(id: 1, workspaceId: 5, name: "Board")]
        await store.openTask(task(id: 42, boardId: 1, workspaceId: 5, workspaceName: "Personal"))
        store.reconcileTaskAttachmentAccess(.allowed)
        await gate.resume()
        await assertEventually { api.attachmentCompletionReturns == 1 }
        await assertEventually { !FileManager.default.fileExists(atPath: staged.path) }
        store.retryAttachmentUpload(old)
        XCTAssertEqual(store.selectedTask?.id, 42)
        XCTAssertTrue(store.attachmentUploadRows.isEmpty)
        XCTAssertTrue(store.completedAttachmentReceipts.isEmpty)
        XCTAssertEqual(api.attachmentUploadRequests.count, 1)
        XCTAssertTrue(api.canceledAttachmentIDs.isEmpty)
        XCTAssertTrue(replacement.attachmentUploadRequests.isEmpty)
        XCTAssertEqual(try Data(contentsOf: source.fileURL), Data("fixture".utf8))
    }

    func testAmbiguousAttachmentCompletionNeverAcceptsADifferentReservation() async throws {
        let cases: [(Int, String?)] = [
            (410, nil), (410, "invalid"), (410, #"{"code":"different"}"#),
            (410, #"{"code":"upload_expired","status":409}"#),
            (410, #"{"code":"upload_expired","status":null}"#),
            (410, #"{"code":"upload_expired","extensions":{"code":"different"}}"#),
            (410, #"{"code":"upload_expired","extensions":{"status":409}}"#),
            (410, #"{"code":1,"extensions":{"code":"upload_expired"}}"#),
            (503, #"{"code":"upload_expired"}"#)
        ]
        for (status, body) in cases {
            let (store, api, source) = try await preparedAttachmentUploadStore()
            defer { try? FileManager.default.removeItem(at: source.fileURL) }
            api.attachmentFixtureCount = 0
            api.attachmentCompleteCommitsBeforeError = false
            api.attachmentCompleteError = APIError.requestFailed(status, "Gone", rawBody: body)
            let stagedURL = try startStagedUpload(store, copying: source)
            await assertEventually { store.attachmentUploadRows.first?.status == .failed }
            let failed = try XCTUnwrap(store.attachmentUploadRows.first)
            XCTAssertEqual(failed.attachmentId, 401)
            api.attachmentCompleteError = nil
            api.attachmentReservationID = 402
            store.retryAttachmentUpload(failed)
            await assertEventually { store.attachmentUploadRows.first?.status == .failed }
            XCTAssertTrue(api.attachmentPageRequests.contains { $0.anchorID == 401 && $0.pageSize == 1 })
            XCTAssertEqual(api.attachmentUploadRequests.count, 2)
            XCTAssertEqual(store.attachmentUploadRows.first?.attachmentId, 401)
            XCTAssertEqual(api.completedAttachmentIDs, [401])
            XCTAssertTrue(api.canceledAttachmentIDs.isEmpty)
            XCTAssertEqual(try Data(contentsOf: stagedURL), Data("fixture".utf8))
            store.closeTaskEditor()
            await assertEventually { !FileManager.default.fileExists(atPath: stagedURL.path) }
        }
    }

    func testLostPendingCompletionExplicitRetryUsesOriginalClientKeyAndSamePendingID() async throws {
        let fixture = try await preparedAttachmentUploadStore(); let store = fixture.store, api = fixture.api
        defer { try? FileManager.default.removeItem(at: fixture.source.fileURL) }
        api.attachmentCompleteCommitsBeforeError = false; api.attachmentCompleteError = APIError.requestFailed(503, "Not confirmed")
        let stagedURL = try startStagedUpload(store, copying: fixture.source)
        await assertEventually { store.attachmentUploadRows.first?.status == .failed }
        XCTAssertEqual(try Data(contentsOf: stagedURL), Data("fixture".utf8))
        let failed = try XCTUnwrap(store.attachmentUploadRows.first), key = failed.clientUploadId
        XCTAssertFalse(api.attachmentBackendActive); XCTAssertTrue(api.canceledAttachmentIDs.isEmpty)
        api.attachmentCompleteError = nil; store.retryAttachmentUpload(failed); store.retryAttachmentUpload(failed)
        await assertEventually { store.attachmentUploadRows.first?.status == .complete }
        await assertEventually { !FileManager.default.fileExists(atPath: stagedURL.path) }
        XCTAssertEqual(api.attachmentUploadRequests.map(\.clientUploadId), [key, key])
        XCTAssertEqual(api.completedAttachmentIDs, [401, 401]); XCTAssertEqual(store.attachmentUploadRows.first?.attachmentId, 401)
        XCTAssertTrue(api.attachmentPageRequests.contains { $0.pageSize == 1 && $0.anchorID == nil })
    }

    func testUncertainCompletion503ProofRetainsOriginalIntentAndCannotDispatchNewUpload() async throws {
        let fixture = try await preparedAttachmentUploadStore(); let store = fixture.store, api = fixture.api
        defer { try? FileManager.default.removeItem(at: fixture.source.fileURL) }
        api.attachmentCompleteError = APIError.requestFailed(503, "Lost response")
        store.startAttachmentUploads([fixture.source]); await assertEventually { store.attachmentUploadRows.first?.status == .failed }
        let failed = try XCTUnwrap(store.attachmentUploadRows.first)
        api.attachmentPageError = APIError.requestFailed(503, "Read unavailable"); store.retryAttachmentUpload(failed)
        await assertEventually { store.attachmentUploadRows.first?.status == .failed }
        XCTAssertEqual(store.attachmentUploadRows.first?.clientUploadId, failed.clientUploadId)
        XCTAssertEqual(store.attachmentUploadRows.first?.attachmentId, 401)
        XCTAssertEqual(api.attachmentUploadRequests.count, 1); XCTAssertEqual(api.completedAttachmentIDs, [401])
        XCTAssertTrue(api.canceledAttachmentIDs.isEmpty)
        api.attachmentPageError = nil; store.retryAttachmentUpload(failed)
        await assertEventually { store.attachmentUploadRows.first?.status == .complete }
        XCTAssertEqual(api.attachmentUploadRequests.count, 1)
    }

    func testHeldLostCompletionAfterReplacedOpeningCannotCancelActiveOrRetargetRetry() async throws {
        let fixture = try await preparedAttachmentUploadStore(); let store = fixture.store, api = fixture.api
        defer { try? FileManager.default.removeItem(at: fixture.source.fileURL) }
        let gate = SuspendedWorkspaceLoadGate(); api.attachmentCompleteGate = gate
        api.attachmentCompleteError = APIError.requestFailed(503, "Lost response")
        store.startAttachmentUploads([fixture.source]); await gate.waitUntilEntered()
        let original = try XCTUnwrap(store.attachmentUploadRows.first)
        await store.openTask(task(id: 43, boardId: 1, workspaceId: 5, workspaceName: "Personal"))
        store.reconcileTaskAttachmentAccess(.allowed); await gate.resume()
        await assertEventually { api.attachmentCompletionReturns == 1 }
        store.retryAttachmentUpload(original); for _ in 0..<10 { await Task.yield() }
        XCTAssertEqual(store.selectedTask?.id, 43); XCTAssertTrue(store.attachmentUploadRows.isEmpty)
        XCTAssertTrue(store.completedAttachmentReceipts.isEmpty); XCTAssertTrue(api.canceledAttachmentIDs.isEmpty)
        XCTAssertEqual(api.attachmentUploadRequests.count, 1)
    }

    func testCancelledCompletionResponseKeepsSameUploadIntentForExplicitReconciliation() async throws {
        let fixture = try await preparedAttachmentUploadStore(); let store = fixture.store, api = fixture.api
        defer { try? FileManager.default.removeItem(at: fixture.source.fileURL) }
        api.attachmentCompleteError = CancellationError()
        store.startAttachmentUploads([fixture.source]); await assertEventually { store.attachmentUploadRows.first?.status == .failed }
        let failed = try XCTUnwrap(store.attachmentUploadRows.first)
        XCTAssertEqual(failed.attachmentId, 401); XCTAssertTrue(api.canceledAttachmentIDs.isEmpty)
        api.attachmentCompleteError = nil; store.retryAttachmentUpload(failed)
        await assertEventually { store.attachmentUploadRows.first?.status == .complete }
        XCTAssertEqual(api.attachmentUploadRequests.count, 1); XCTAssertEqual(api.completedAttachmentIDs, [401])
    }

    func testCancelDuringHeldCompletionCannotAdmitConcurrentRetryAndLaterReconcilesSameUpload() async throws {
        let fixture = try await preparedAttachmentUploadStore(); let store = fixture.store, api = fixture.api
        defer { try? FileManager.default.removeItem(at: fixture.source.fileURL) }
        let gate = SuspendedWorkspaceLoadGate(); api.attachmentCompleteGate = gate; api.attachmentCompleteError = CancellationError()
        let stagedURL = try startStagedUpload(store, copying: fixture.source)
        await gate.waitUntilEntered()
        let pending = try XCTUnwrap(store.attachmentUploadRows.first)
        store.cancelAttachmentUpload(pending)
        let canceled = try XCTUnwrap(store.attachmentUploadRows.first)
        XCTAssertEqual(canceled.status, .failed); XCTAssertFalse(store.canRetryAttachmentUpload(canceled))
        store.retryAttachmentUpload(canceled); await Task.yield()
        XCTAssertEqual(api.attachmentUploadRequests.count, 1); XCTAssertEqual(api.completedAttachmentIDs, [401])
        await gate.resume(); await assertEventually { store.canRetryAttachmentUpload(store.attachmentUploadRows[0]) }
        XCTAssertEqual(try Data(contentsOf: stagedURL), Data("fixture".utf8))
        api.attachmentCompleteError = nil; store.retryAttachmentUpload(canceled)
        await assertEventually { store.attachmentUploadRows.first?.status == .complete }
        await assertEventually { !FileManager.default.fileExists(atPath: stagedURL.path) }
        XCTAssertEqual(store.attachmentUploadRows.first?.clientUploadId, pending.clientUploadId)
        XCTAssertEqual(store.attachmentUploadRows.first?.attachmentId, pending.attachmentId)
        XCTAssertEqual(api.attachmentUploadRequests.count, 1); XCTAssertTrue(api.canceledAttachmentIDs.isEmpty)
    }

    private func tagHostedStore(_ api: CrossWorkspaceTaskMockAPI) -> WorkspaceStore {
        let store = hostedEditorStore(api)
        (store.authService as? MutableAuthService)?.currentUser = KanbanAuthUser(id: 42, displayName: "Fixture",
            email: "fixture@example.test", billingEmail: nil, billingDisplayName: nil, billingEmailUpdatedAt: nil, identities: [])
        return store
    }

    private func fixtureTags(_ count: Int, workspace: Int) -> [TaskTag] {
        (1...count).map { TaskTag(id: $0, workspaceId: workspace, name: "Tag \($0)", normalizedName: "TAG \($0)",
            colorHex: "#112233", createdAt: nil, updatedAt: nil) }
    }

    func testAiBoardScopeQueuedOldWorkspaceReaderDoesNotDispatchOrChangeEditorDraft() async throws {
        let api = CrossWorkspaceTaskMockAPI()
        let store = tagHostedStore(api)
        let identity = try XCTUnwrap(store.aiBoardScopeIdentity)
        let reader = try XCTUnwrap(store.aiBoardScopeAPI(matching: identity))
        var draft = task(id: 42, boardId: 1, workspaceId: 5,
                         workspaceName: "Personal", columnName: "Open")
        draft.title = " Unsent editor input "
        store.selectedTask = draft
        store.selectedWorkspaceId = 9
        do {
            _ = try await reader.getEditorBoardPage(workspaceID: 5, query: "", page: BoardPageRequest())
            XCTFail("Retired scope dispatched a page")
        } catch {
            XCTAssertTrue(error is CancellationError)
        }
        XCTAssertEqual(api.editorBoardReads, 0)
        XCTAssertNil(store.aiBoardScopeAPI(matching: identity))
        XCTAssertEqual(store.selectedTask?.title, draft.title)
    }

    func testAiBoardScopeHeldWorkspaceReadCannotPublishAfterReplacementAndFreshOwnerWorks() async throws {
        let api = CrossWorkspaceTaskMockAPI()
        let store = tagHostedStore(api)
        let identity = try XCTUnwrap(store.aiBoardScopeIdentity)
        let reader = try XCTUnwrap(store.aiBoardScopeAPI(matching: identity))
        let gate = SuspendedWorkspaceLoadGate()
        api.editorBoardGate = gate
        let old = Task { @MainActor () -> Bool in
            do {
                _ = try await reader.getEditorBoardPage(workspaceID: 5, query: "", page: BoardPageRequest())
                return true
            } catch {
                return false
            }
        }
        await gate.waitUntilEntered()
        store.selectedWorkspaceId = 9
        api.editorBoardGate = nil
        let freshIdentity = try XCTUnwrap(store.aiBoardScopeIdentity)
        let fresh = try XCTUnwrap(store.aiBoardScopeAPI(matching: freshIdentity))
        let page = try await fresh.getEditorBoardPage(workspaceID: 9, query: "", page: BoardPageRequest())
        XCTAssertEqual(page.items.first?.workspaceId, 9)
        await gate.resume()
        let oldAccepted = await old.value
        XCTAssertFalse(oldAccepted)
        XCTAssertEqual(api.editorBoardReads, 2)
        XCTAssertEqual(api.fullBoardLoads + api.fullColumnLoads + api.fullTaskLoads + api.fullListLoads, 0)
    }

    func testAiBoardScopeReaderRejectsReplacedApiAndAccountOnSameWorkspace() async throws {
        let api = CrossWorkspaceTaskMockAPI()
        let store = tagHostedStore(api)
        let identity = try XCTUnwrap(store.aiBoardScopeIdentity)
        let reader = try XCTUnwrap(store.aiBoardScopeAPI(matching: identity))
        let replacement = CrossWorkspaceTaskMockAPI()
        store.api = replacement
        XCTAssertNotEqual(store.aiBoardScopeIdentity, identity)
        do {
            _ = try await reader.getEditorBoard(workspaceID: 5, boardID: 999)
            XCTFail("Retired API resolved a selected scalar")
        } catch {
            XCTAssertTrue(error is CancellationError)
        }
        let freshIdentity = try XCTUnwrap(store.aiBoardScopeIdentity)
        let fresh = try XCTUnwrap(store.aiBoardScopeAPI(matching: freshIdentity))
        (store.authService as? MutableAuthService)?.currentUser = nil
        XCTAssertNil(store.aiBoardScopeIdentity)
        do {
            _ = try await fresh.getEditorBoardPage(workspaceID: 5, query: "", page: BoardPageRequest())
            XCTFail("Retired account dispatched")
        } catch {
            XCTAssertTrue(error is CancellationError)
        }
        XCTAssertEqual(replacement.editorBoardReads, 0)
    }

    func testHostedStartupDoesNotDrainTagsWhileLocalCompatibilityRetainsCompleteCatalog() async throws {
        let api = CrossWorkspaceTaskMockAPI(), hosted = tagHostedStore(api)
        api.tagsByWorkspace[5] = fixtureTags(1_000, workspace: 5)
        hosted.workspaceBootstrapState = .ready
        try await hosted.loadWorkspace()
        XCTAssertEqual(api.fullTagLoads, 0); XCTAssertTrue(hosted.tagCatalog.isEmpty)
        XCTAssertEqual(api.fullTaskLoads + api.fullListLoads, 0)
        XCTAssertTrue(hosted.tasks.isEmpty)
        XCTAssertEqual(api.widgetProfileQueries.count, 1)
        var configuration = isolatedWorkspaceConfiguration; configuration.authMode = .localDevelopment
        let local = WorkspaceStore(configuration: configuration)
        local.api = api; local.isSignedIn = true; local.selectedWorkspaceId = 5
        try await local.loadWorkspace()
        XCTAssertEqual(api.fullTagLoads, 1); XCTAssertEqual(local.tagCatalog.count, 1_000)
    }

    func testHostedStartupDoesNotDrainListsOrItemsAndRetainsOffWindowSelectedID() async throws {
        let api = CrossWorkspaceTaskMockAPI()
        let store = tagHostedStore(api)
        api.listsByWorkspace[5] = (1...1000).map { id in
            var list = TaskList.blank
            list.id = id
            list.workspaceId = 5
            list.name = "List \(id)"
            return list
        }
        store.selectedListId = 999
        store.taskLists = Array(api.listsByWorkspace[5]!.prefix(3))
        var item = TaskListItem.blank(listId: 1)
        item.id = 1001
        store.listItemsByList[1] = [item]
        store.workspaceBootstrapState = .ready
        try await store.loadWorkspace()
        XCTAssertEqual(api.fullListLoads, 0)
        XCTAssertTrue(api.fullListItemLoads.isEmpty)
        XCTAssertTrue(store.taskLists.isEmpty)
        XCTAssertTrue(store.listItemsByList.isEmpty)
        XCTAssertEqual(store.selectedListId, 999)
        XCTAssertEqual(api.fullTaskLoads, 0)
        XCTAssertTrue(store.tasks.isEmpty)
        XCTAssertEqual(api.widgetProfileQueries.count, 1)
    }

    func testLocalStartupRetainsCompleteListsAndCompletedItemsWithLegacySelectionFallback() async throws {
        let api = CrossWorkspaceTaskMockAPI()
        var configuration = isolatedWorkspaceConfiguration
        configuration.authMode = .localDevelopment
        let store = WorkspaceStore(configuration: configuration)
        store.api = api
        store.isSignedIn = true
        store.selectedWorkspaceId = 5
        store.selectedListId = 999
        let lists: [TaskList] = (1...3).map { id in
            var list = TaskList.blank
            list.id = id
            list.workspaceId = 5
            list.name = "Local list \(id)"
            var item = TaskListItem.blank(listId: id)
            item.id = 100 + id
            item.isCompleted = true
            api.listItemsByList[id] = [item]
            return list
        }
        api.listsByWorkspace[5] = lists
        try await store.loadWorkspace()
        XCTAssertEqual(api.fullListLoads, 1)
        XCTAssertEqual(api.fullListItemLoads.map { $0.1 }, [1, 2, 3])
        XCTAssertTrue(api.fullListItemLoads.allSatisfy { $0.0 == 5 && $0.2 == true })
        XCTAssertEqual(store.taskLists, lists)
        XCTAssertEqual(store.listItemsByList, api.listItemsByList)
        XCTAssertEqual(store.selectedListId, 1)
        XCTAssertEqual(api.fullColumnLoads, 1)
        XCTAssertEqual(store.columnsByBoard[1]?.first?.columnName, "Open")
    }

    func testHeldHostedStartupCannotResetNewWorkspaceListSelectionOrPublishCompatibilityRows() async throws {
        let api = CrossWorkspaceTaskMockAPI()
        let store = tagHostedStore(api)
        let gate = DiscoveryStoreGate()
        store.workspaceBootstrapState = .ready
        store.showAgendaAcrossWorkspaces = false
        store.selectedListId = 999
        api.discoveryCompatibilityGate = gate
        let old = Task { @MainActor () -> Bool in
            do {
                try await store.loadWorkspace()
                return true
            } catch {
                return false
            }
        }
        guard await enteredDiscovery(gate) else {
            gate.release()
            _ = await old.value
            return
        }
        store.selectedWorkspaceId = 9
        store.selectedListId = 777
        api.discoveryCompatibilityGate = nil
        do {
            try await store.loadWorkspace()
        } catch {
            gate.release()
            _ = await old.value
            throw error
        }
        gate.release()
        let obsoleteAccepted = await old.value
        XCTAssertFalse(obsoleteAccepted)
        XCTAssertEqual(store.selectedWorkspaceId, 9)
        XCTAssertEqual(store.selectedListId, 777)
        XCTAssertTrue(store.tasks.isEmpty)
        XCTAssertTrue(store.taskLists.isEmpty)
        XCTAssertTrue(store.listItemsByList.isEmpty)
        XCTAssertEqual(api.fullListLoads, 0)
        XCTAssertTrue(api.fullListItemLoads.isEmpty)
        XCTAssertEqual(api.fullTaskLoads, 0, "Hosted startup must never dispatch the retired complete task read")
        XCTAssertEqual(api.discoveryWorkspacePages.filter { $0.pageSize == 1 }.count, 2,
            "Both owners enter actual bounded startup discovery")
        XCTAssertEqual(api.widgetProfileQueries.count, 1, "The obsolete startup must stop before widget refresh")
        XCTAssertEqual(api.widgetProfileQueries.first?.workspaceID, 9)
    }

    func testHostedSettingsCountIsFullUnfilteredOneRowAuthorityWithoutCatalogDrain() async {
        let api = CrossWorkspaceTaskMockAPI(), store = tagHostedStore(api)
        api.tagsByWorkspace[5] = fixtureTags(1_000, workspace: 5)
        await store.refreshHostedTagCount()
        XCTAssertEqual(store.hostedTagCount, 1_000)
        XCTAssertEqual(api.editorTagPageRequests.count, 1)
        XCTAssertEqual(api.editorTagPageRequests.first?.1, "")
        XCTAssertEqual(api.editorTagPageRequests.first?.2.pageSize, 1)
        XCTAssertEqual(api.fullTagLoads + api.fullTaskLoads + api.fullBoardLoads + api.fullColumnLoads, 0)
    }

    func testHeldOldSettingsCountCannotReplaceNewWorkspaceOrExposeOtherAccountCount() async {
        let api = CrossWorkspaceTaskMockAPI(), store = tagHostedStore(api), gate = DiscoveryStoreGate()
        api.tagsByWorkspace[5] = fixtureTags(1_000, workspace: 5)
        api.tagsByWorkspace[9] = fixtureTags(17, workspace: 9)
        api.tagPageGate = gate; api.tagLoadError = APIError.requestFailed(403, "Old workspace denied")
        let old = Task { await store.refreshHostedTagCount() }
        guard await enteredDiscovery(gate) else { gate.release(); old.cancel(); return }
        store.selectedWorkspaceId = 9; api.tagPageGate = nil; api.tagLoadError = nil
        await store.refreshHostedTagCount()
        gate.release(); await old.value
        XCTAssertEqual(store.hostedTagCount, 17)
        (store.authService as? MutableAuthService)?.currentUser?.id = 43
        XCTAssertNil(store.hostedTagCount)
    }

    func testHostedSettingsCountRetainsTransientRejectsDenialAndNeverAcceptsNegativeCount() async {
        let api = CrossWorkspaceTaskMockAPI(), store = tagHostedStore(api)
        api.tagsByWorkspace[5] = fixtureTags(1_000, workspace: 5)
        await store.refreshHostedTagCount()
        api.tagLoadError = APIError.requestFailed(503, "Unavailable")
        await store.refreshHostedTagCount(); XCTAssertEqual(store.hostedTagCount, 1_000)
        api.tagLoadError = nil; api.tagTotalOverride = -1
        await store.refreshHostedTagCount(); XCTAssertEqual(store.hostedTagCount, 1_000)
        api.tagLoadError = APIError.requestFailed(403, "Denied")
        await store.refreshHostedTagCount(); XCTAssertNil(store.hostedTagCount)
        api.tagLoadError = nil
        await store.refreshHostedTagCount(); XCTAssertNil(store.hostedTagCount)
    }

    func testStandaloneTagKnownSaveReceiptSurvivesFollowupFailureWithoutEditorLossOrFullGraphReplay() async {
        let api = CrossWorkspaceTaskMockAPI(), store = tagHostedStore(api), owner = TaskEditorTagCatalogViewport()
        let tag = fixtureTags(1, workspace: 5)[0]
        store.selectedTask = task(id: 43, boardId: 1, workspaceId: 5, workspaceName: "Personal", columnName: "Open")
        let taskIdentity = store.taskEditorOperationIdentity
        store.configureStandaloneTagCatalog(owner)
        owner.selectForEditing(tag); owner.editor.updateName("Raw submitted rename")
        api.tagLoadError = APIError.requestFailed(503, "Followup unavailable")
        let saved = await owner.saveDraft(owner.editor)
        XCTAssertEqual(saved?.id, tag.id); XCTAssertEqual(api.editorTagSaveCount, 1)
        XCTAssertEqual(owner.editor.tagID, tag.id)
        XCTAssertEqual(owner.editor.name, "Raw submitted rename")
        XCTAssertEqual(store.selectedTask?.id, 43); XCTAssertEqual(store.taskEditorOperationIdentity, taskIdentity)
        XCTAssertEqual(api.fullTagLoads + api.fullTaskLoads + api.fullBoardLoads + api.fullColumnLoads, 0)
        owner.close()
    }

    func testHeldStandaloneTagReceiptInvalidatesOriginalScopeButKeepsNewWorkspaceCountAndDraft() async {
        let api = CrossWorkspaceTaskMockAPI(), store = tagHostedStore(api), owner = TaskEditorTagCatalogViewport(), gate = DiscoveryStoreGate()
        let first = fixtureTags(1, workspace: 5)[0], replacement = fixtureTags(2, workspace: 9)[1]
        store.configureStandaloneTagCatalog(owner); owner.selectForEditing(first); owner.editor.updateName("Submitted A")
        api.editorTagSaveGate = gate
        let save = Task { await owner.saveDraft(owner.editor) }
        guard await enteredDiscovery(gate) else { gate.release(); save.cancel(); owner.close(); return }
        store.selectedWorkspaceId = 9; api.tagsByWorkspace[9] = fixtureTags(17, workspace: 9)
        await store.refreshHostedTagCount()
        store.configureStandaloneTagCatalog(owner); owner.selectForEditing(replacement); owner.editor.updateName("New raw B draft")
        let revision = store.tagMetadataRevision
        gate.release(); let receipt = await save.value
        XCTAssertEqual(receipt?.id, first.id); XCTAssertEqual(api.editorTagSaveCount, 1)
        XCTAssertEqual(store.tagMetadataRevision, revision + 1)
        XCTAssertEqual(store.hostedTagCount, 17)
        XCTAssertEqual(owner.editor.tagID, replacement.id); XCTAssertEqual(owner.editor.name, "New raw B draft")
        XCTAssertEqual(api.fullTagLoads + api.fullTaskLoads, 0)
        owner.close()
    }

    func testHeldStandaloneTagReceiptCannotInvalidateReplacementAuthAccount() async {
        let api = CrossWorkspaceTaskMockAPI(), store = tagHostedStore(api), owner = TaskEditorTagCatalogViewport(), gate = DiscoveryStoreGate()
        store.configureStandaloneTagCatalog(owner)
        owner.selectForEditing(fixtureTags(1, workspace: 5)[0]); owner.editor.updateName("Submitted old account")
        api.editorTagSaveGate = gate
        let save = Task { await owner.saveDraft(owner.editor) }
        guard await enteredDiscovery(gate) else { gate.release(); save.cancel(); owner.close(); return }
        (store.authService as? MutableAuthService)?.currentUser?.id = 43
        api.tagsByWorkspace[5] = fixtureTags(17, workspace: 5)
        await store.refreshHostedTagCount()
        store.configureStandaloneTagCatalog(owner); owner.editor.updateName("New account draft")
        let revision = store.tagMetadataRevision
        gate.release(); let receipt = await save.value
        XCTAssertEqual(receipt?.id, 1); XCTAssertEqual(api.editorTagSaveCount, 1)
        XCTAssertEqual(store.tagMetadataRevision, revision); XCTAssertEqual(store.hostedTagCount, 17)
        XCTAssertEqual(owner.editor.name, "New account draft")
        owner.close()
    }

    func testStandaloneTagKnownDeleteReceiptRemainsCommittedWhenCompatibilityReconciliationFails() async {
        let api = CrossWorkspaceTaskMockAPI(), store = tagHostedStore(api), owner = TaskEditorTagCatalogViewport()
        let tag = fixtureTags(1, workspace: 5)[0], draft = EditorTagEditDraft()
        store.configureStandaloneTagCatalog(owner); draft.choose(tag)
        store.selectedTask = task(id: 43, boardId: 1, workspaceId: 5, workspaceName: "Personal", columnName: "Open")
        api.discoveryEnabled = true; api.discoveryCompatibilityError = .requestFailed(503, "Reconciliation unavailable")
        api.tagLoadError = APIError.requestFailed(503, "Count unavailable")
        let deleted = await owner.delete(draft)
        XCTAssertTrue(deleted); XCTAssertEqual(api.editorTagDeleteCount, 1)
        XCTAssertEqual(api.deletedTagID, tag.id); XCTAssertEqual(api.deletedTagWorkspaceID, 5)
        XCTAssertEqual(draft.tagID, 0); XCTAssertEqual(store.selectedTask?.id, 43)
        XCTAssertEqual(api.fullTagLoads, 0)
        owner.close()
    }

    func testTodoImportReceiptInvalidatesBoundedConsumersWithoutFullGraphReadOrEditorLoss() async {
        let api = CrossWorkspaceTaskMockAPI(), store = hostedEditorStore(api)
        api.discoveryEnabled = true
        await store.loadBoardDiscovery(query: "")
        await store.openTask(task(id: 43, boardId: 1, workspaceId: 5, workspaceName: "Personal", columnName: "Open"))
        let open = store.taskEditorOperationIdentity, revision = store.taskDataRevision
        let reads = api.fullBoardLoads + api.fullTaskLoads + api.fullColumnLoads
        store.acknowledgeTodoImport(account: store.accountSessionGeneration, workspace: 5, board: 1)
        XCTAssertEqual(store.taskDataRevision, revision + 1); XCTAssertNil(store.boardDiscovery.counts)
        XCTAssertEqual(store.selectedTask?.id, 43); XCTAssertEqual(store.taskEditorOperationIdentity, open)
        XCTAssertEqual(api.fullBoardLoads + api.fullTaskLoads + api.fullColumnLoads, reads)
        store.acknowledgeTodoImport(account: store.accountSessionGeneration &+ 1, workspace: 5, board: 1)
        XCTAssertEqual(store.taskDataRevision, revision + 1)
    }

    func testHostedWorkspaceDiscoveryKeepsOffPageSelectedScalarAndCompleteSnapshotsIndependent() async {
        let api = CrossWorkspaceTaskMockAPI(), store = hostedEditorStore(api)
        api.discoveryEnabled = true; store.selectedWorkspaceId = 900
        let cached = workspace(id: 900, name: "Old cached label")
        store.workspaces = [cached]
        await store.loadWorkspaceDiscovery(query: "", archive: .active)
        XCTAssertEqual(store.workspaceDiscovery.items.count, 50)
        XCTAssertEqual(store.workspaceDiscovery.counts?.activeCount, 1_000)
        XCTAssertEqual(store.selectedWorkspace?.id, 900); XCTAssertEqual(store.selectedWorkspace?.name, "Canonical 900")
        XCTAssertFalse(store.workspaceDiscovery.items.contains { $0.id == 900 })
        XCTAssertEqual(store.workspaces, [cached], "A bounded discovery window is not a partial global snapshot")
        XCTAssertEqual(api.fullBoardLoads + api.fullColumnLoads + api.fullTaskLoads, 0)
    }

    func testActualHostedBoardDiscoveryThousandRowsReverseCountsAndOffPageScalarWithoutColumnFanout() async {
        let api = CrossWorkspaceTaskMockAPI(), store = hostedEditorStore(api)
        api.discoveryEnabled = true; store.selectedBoardId = 900
        let cached = store.boards
        await store.loadBoardDiscovery(query: " raw search ")
        XCTAssertEqual(store.boardDiscovery.items.count, 50)
        XCTAssertEqual(store.boardDiscovery.items.first?.taskCount, 789)
        XCTAssertEqual(store.boardDiscovery.items.first?.columnCount, 12)
        XCTAssertEqual(store.selectedBoard?.id, 900); XCTAssertEqual(store.selectedBoard?.notes, "Full canonical notes")
        XCTAssertEqual(store.boards, cached); XCTAssertEqual(api.fullColumnLoads, 0)
        for _ in 0..<22 {
            store.boardDiscovery.window?.visibleTaskID = store.boardDiscovery.items.last?.id
            await store.boardDiscovery.next(); XCTAssertLessThanOrEqual(store.boardDiscovery.items.count, 300)
        }
        XCTAssertEqual(store.boardDiscovery.items.last?.id, 1_000)
        for _ in 0..<22 {
            store.boardDiscovery.window?.visibleTaskID = store.boardDiscovery.items.first?.id
            await store.boardDiscovery.previous(); XCTAssertLessThanOrEqual(store.boardDiscovery.items.count, 300)
        }
        XCTAssertEqual(store.boardDiscovery.items.first?.id, 1)
        XCTAssertEqual(store.selectedBoard?.id, 900); XCTAssertFalse(store.boardDiscovery.items.contains { $0.id == 900 })
        XCTAssertEqual(api.fullColumnLoads, 0)
        XCTAssertTrue(api.discoveryBoardPages.contains { $0.beforeID != nil })
    }

    func testDiscoveryPointReadCancellationNeverPublishesGlobalAlert() async {
        for failure: any Error in [CancellationError(), URLError(.cancelled)] {
            for boards in [true, false] {
                let api = CrossWorkspaceTaskMockAPI(), store = hostedEditorStore(api)
                api.discoveryEnabled = true; store.selectedBoardId = 900
                if boards { await store.loadBoardDiscovery(query: "") }
                else { await store.loadWorkspaceDiscovery(query: "", archive: .active) }
                let selectedBoard = store.selectedBoard, selectedWorkspace = store.selectedWorkspace
                api.discoveryPointReadCancellation = failure
                if boards { await store.loadBoardDiscovery(query: "") }
                else { await store.loadWorkspaceDiscovery(query: "", archive: .active) }
                XCTAssertNil(store.errorMessage, "A retired read must not open the app-wide error dialog")
                XCTAssertEqual(store.selectedBoard, selectedBoard)
                XCTAssertEqual(store.selectedWorkspace, selectedWorkspace)
                XCTAssertFalse(store.boardDiscovery.hasLostAuthority)
                XCTAssertFalse(store.workspaceDiscovery.hasLostAuthority)
                XCTAssertFalse(boards ? store.boardDiscovery.isLoading : store.workspaceDiscovery.isLoading)
                XCTAssertEqual(boards ? store.boardDiscovery.items.count : store.workspaceDiscovery.items.count, 50)
                api.discoveryPointReadCancellation = nil
                if boards { await store.loadBoardDiscovery(query: "") }
                else { await store.loadWorkspaceDiscovery(query: "", archive: .active) }
                XCTAssertNil(store.errorMessage, "Returning to the page must recover without an alert")
            }
        }
    }

    func testCanceledOffWindowSelectionReadKeepsCurrentSelectionWithoutGlobalAlert() async {
        for failure: any Error in [CancellationError(), URLError(.cancelled)] {
            let api = CrossWorkspaceTaskMockAPI(), store = hostedEditorStore(api)
            api.discoveryEnabled = true; store.selectedBoardId = 1
            let account = store.accountSessionGeneration
            api.discoveryPointReadCancellation = failure
            let board = await store.authorizeDiscoveredBoard(id: 900, account: account, workspace: 5)
            XCTAssertNil(board); XCTAssertNil(store.errorMessage)
            let selected = await store.selectDiscoveredWorkspace(id: 900, account: account)
            XCTAssertFalse(selected); XCTAssertNil(store.errorMessage)
            XCTAssertEqual(store.selectedBoardId, 1); XCTAssertEqual(store.selectedWorkspaceId, 5)
            XCTAssertFalse(store.boardDiscovery.hasLostAuthority)
            XCTAssertFalse(store.workspaceDiscovery.hasLostAuthority)
        }
    }

    func testLeavingDiscoveryDuringHeldSelectedPointReadDoesNotShowCancellationDialog() async {
        for boards in [true, false] {
            let api = CrossWorkspaceTaskMockAPI(), store = hostedEditorStore(api), gate = DiscoveryStoreGate()
            api.discoveryEnabled = true; store.selectedBoardId = 900; api.discoveryPointGate = gate
            let read = Task {
                if boards { await store.loadBoardDiscovery(query: "") }
                else { await store.loadWorkspaceDiscovery(query: "", archive: .active) }
            }
            guard await enteredDiscovery(gate) else { read.cancel(); gate.release(); return }
            read.cancel(); gate.release(); await read.value
            XCTAssertNil(store.errorMessage)
            XCTAssertEqual(boards ? store.boardDiscovery.items.count : store.workspaceDiscovery.items.count, 50)
            XCTAssertFalse(store.boardDiscovery.hasLostAuthority)
            XCTAssertFalse(store.workspaceDiscovery.hasLostAuthority)
            api.discoveryPointGate = nil
            if boards { await store.loadBoardDiscovery(query: "") }
            else { await store.loadWorkspaceDiscovery(query: "", archive: .active) }
            XCTAssertNil(store.errorMessage)
            XCTAssertEqual(boards ? store.selectedBoard?.id : store.selectedWorkspace?.id, boards ? 900 : 5)
        }
    }

    func testActualHostedHeldWorkspaceQueryCannotReplaceNewSearch() async {
        let api = CrossWorkspaceTaskMockAPI(), store = hostedEditorStore(api), gate = DiscoveryStoreGate()
        api.discoveryEnabled = true; api.discoveryPageGate = gate
        let old = Task { await store.loadWorkspaceDiscovery(query: "old", archive: .active) }
        guard await enteredDiscovery(gate) else { old.cancel(); return }
        api.discoveryPageGate = nil
        await store.loadWorkspaceDiscovery(query: "new", archive: .active)
        gate.release(); await old.value
        XCTAssertEqual(store.workspaceDiscovery.query, "new")
        XCTAssertEqual(api.discoveryQueries.last, "new")
        XCTAssertEqual(store.workspaceDiscovery.items.count, 50)
    }

    func testHeldDiscoveryOldAccountCannotPublishIntoReplacementSession() async {
        let api = CrossWorkspaceTaskMockAPI(), store = hostedEditorStore(api), gate = DiscoveryStoreGate()
        api.discoveryEnabled = true; api.discoveryPageGate = gate
        let old = Task { await store.loadBoardDiscovery(query: "old") }
        guard await enteredDiscovery(gate) else { old.cancel(); return }
        await store.signOut()
        store.authService = MutableAuthService(isAuthenticated: true)
        store.isSignedIn = true; store.selectedWorkspaceId = 9
        api.discoveryPageGate = nil
        await store.loadBoardDiscovery(query: "new")
        gate.release(); await old.value
        XCTAssertEqual(store.boardDiscovery.query, "new")
        XCTAssertEqual(store.boardDiscovery.items.first?.workspaceId, 9)
    }

    func testWorkspaceKnownCreateReceiptSurvivesReadFailureAndNewerIndependentTaskEditor() async {
        let api = CrossWorkspaceTaskMockAPI(), store = hostedEditorStore(api), gate = DiscoveryStoreGate()
        api.discoveryEnabled = true; api.discoveryWriteGate = gate
        var draft = Workspace.blank; draft.name = "Submitted"
        let save = Task { await store.saveDiscoveredWorkspace(draft, account: store.accountSessionGeneration) }
        guard await enteredDiscovery(gate) else { save.cancel(); return }
        draft.name = "Newer raw draft"
        await store.openTask(task(id: 43, boardId: 1, workspaceId: 5, workspaceName: "Personal", columnName: "Open"))
        let newOpen = store.taskEditorOperationIdentity
        api.discoveryCompatibilityError = .requestFailed(503, "Unavailable")
        gate.release(); let receipt = await save.value
        XCTAssertEqual(receipt?.id, 1_001); XCTAssertEqual(api.discoveryWorkspaceSaves, 1)
        XCTAssertEqual(store.selectedWorkspaceId, 5, "A held create cannot navigate over a newer editor intent")
        XCTAssertEqual(store.selectedTask?.id, 43); XCTAssertEqual(store.taskEditorOperationIdentity, newOpen)
        XCTAssertEqual(draft.name, "Newer raw draft")
    }

    func testBoardSaveHasStoreInFlightGuardAndKnownReceiptNotDependentOnColumnRead() async {
        let api = CrossWorkspaceTaskMockAPI(), store = hostedEditorStore(api), gate = DiscoveryStoreGate()
        api.discoveryEnabled = true; api.discoveryWriteGate = gate
        let submitted = board(id: 0, workspaceId: 5, name: "New")
        let account = store.accountSessionGeneration
        let first = Task { await store.saveDiscoveredBoard(submitted, account: account, workspace: 5) }
        guard await enteredDiscovery(gate) else { first.cancel(); return }
        let duplicate = await store.saveDiscoveredBoard(submitted, account: account, workspace: 5)
        XCTAssertNil(duplicate); XCTAssertEqual(api.savedBoardIDs.count, 1)
        gate.release(); let receipt = await first.value
        XCTAssertEqual(receipt?.id, 1_001); XCTAssertEqual(api.savedBoardIDs.count, 1)
    }

    func testDiscoveredBoardCountUsesWorkspaceReceiptOnCreateAndDeleteButNotRename() async {
        let api = CrossWorkspaceTaskMockAPI(), store = hostedEditorStore(api)
        api.discoveryEnabled = true
        api.discoveryWorkspaceIDs = [5]
        let account = store.accountSessionGeneration
        api.workspaceBoardCount = 17
        let receipt = await store.saveDiscoveredBoard(board(id: 0, workspaceId: 5, name: "New"), account: account, workspace: 5)
        guard var saved = receipt else { return XCTFail("Expected a confirmed create") }
        XCTAssertEqual(store.selectedWorkspace?.boardCount, 17)
        XCTAssertEqual(api.discoveryWorkspacePointIDs, [5])
        XCTAssertTrue(api.discoveryWorkspacePages.isEmpty)
        saved.name = "Renamed"
        let edit = await store.saveDiscoveredBoard(saved, account: account, workspace: 5)
        XCTAssertEqual(edit?.id, saved.id)
        XCTAssertEqual(api.discoveryWorkspacePointIDs, [5])
        api.workspaceBoardCount = 12
        let removed = await store.deleteDiscoveredBoard(saved, account: account, workspace: 5)
        XCTAssertTrue(removed)
        XCTAssertEqual(store.selectedWorkspace?.boardCount, 12)
        XCTAssertEqual(api.fullWorkspaceLoads, 0)
    }

    func testDiscoveredBoardCountRefreshesAfterAbandonedWorkspaceSwitch() async {
        for outcome in ["unavailable", "cancelled", "archived"] {
            let api = CrossWorkspaceTaskMockAPI(), store = hostedEditorStore(api)
            api.discoveryEnabled = true
            let account = store.accountSessionGeneration
            if outcome == "unavailable" { api.discoveryPointError = .requestFailed(503, "Try again") }
            if outcome == "cancelled" { api.discoveryPointReadCancellation = CancellationError() }
            if outcome == "archived" { api.discoveryArchivedIDs = [9] }
            let switched = await store.selectDiscoveredWorkspace(id: 9, account: account)
            XCTAssertFalse(switched, outcome)
            XCTAssertEqual(store.selectedWorkspaceId, 5, outcome)
            api.discoveryPointError = nil
            api.discoveryPointReadCancellation = nil
            api.workspaceBoardCount = 17
            let saved = await store.saveDiscoveredBoard(board(id: 0, workspaceId: 5, name: "New"), account: account, workspace: 5)
            XCTAssertNotNil(saved, outcome)
            XCTAssertEqual(api.discoveryWorkspacePointIDs, [9, 5], outcome)
            XCTAssertEqual(store.selectedWorkspace?.boardCount, 17, outcome)
        }
    }

    func testDiscoveredBoardCountCannotDisplaceNewerPendingWorkspaceSwitch() async {
        let api = CrossWorkspaceTaskMockAPI(), store = hostedEditorStore(api)
        api.discoveryEnabled = true
        let account = store.accountSessionGeneration
        let first = DiscoveryStoreGate(), second = DiscoveryStoreGate()
        api.discoveryPointGate = first
        let older = Task { await store.selectDiscoveredWorkspace(id: 9, account: account) }
        guard await enteredDiscovery(first) else { older.cancel(); first.release(); return }
        api.discoveryPointGate = second
        let newer = Task { await store.selectDiscoveredWorkspace(id: 10, account: account) }
        guard await enteredDiscovery(second) else {
            older.cancel(); newer.cancel(); first.release(); second.release(); return
        }
        api.discoveryPointGate = nil
        first.release()
        let switched = await older.value
        XCTAssertFalse(switched)
        let saved = await store.saveDiscoveredBoard(board(id: 0, workspaceId: 5, name: "New"), account: account, workspace: 5)
        XCTAssertNotNil(saved)
        XCTAssertEqual(api.discoveryWorkspacePointIDs, [9, 10])
        second.release()
        let selected = await newer.value
        XCTAssertTrue(selected)
        XCTAssertEqual(store.selectedWorkspaceId, 10)
    }

    func testDiscoveredBoardCountRejectsLateAccountWorkspaceAndNewerReads() async {
        for change in ["account", "workspace", "refresh"] {
            let api = CrossWorkspaceTaskMockAPI(), store = hostedEditorStore(api), gate = DiscoveryStoreGate()
            api.discoveryEnabled = true
            api.discoveryPointGate = gate
            api.workspaceBoardCount = 17
            let account = store.accountSessionGeneration
            let save = Task { await store.saveDiscoveredBoard(board(id: 0, workspaceId: 5, name: "New"), account: account, workspace: 5) }
            guard await enteredDiscovery(gate) else { save.cancel(); return }
            api.discoveryPointGate = nil
            api.workspaceBoardCount = 23
            if change == "account" {
                await store.signOut()
                store.authService = MutableAuthService(isAuthenticated: true)
                store.isSignedIn = true
                store.selectedWorkspaceId = 5
            } else if change == "workspace" {
                store.selectedWorkspaceId = 9
                api.discoveryPointError = .requestFailed(403, "Old workspace denied")
            }
            if change != "workspace" { await store.loadWorkspaceDiscovery(query: "", archive: .active) }
            gate.release()
            let receipt = await save.value
            XCTAssertNotNil(receipt)
            XCTAssertFalse(store.workspaceDiscovery.hasLostAuthority)
            XCTAssertEqual(store.selectedWorkspaceId, change == "workspace" ? 9 : 5)
            if change != "workspace" { XCTAssertEqual(store.selectedWorkspace?.boardCount, 23) }
        }
    }

    func testDiscoveredBoardCountFailureDoesNotReplayCreateOrRestoreDeniedAccess() async {
        for status in [403, 503] {
            let api = CrossWorkspaceTaskMockAPI(), store = hostedEditorStore(api)
            api.discoveryEnabled = true
            api.discoveryPointError = .requestFailed(status, "Read failed")
            let receipt = await store.saveDiscoveredBoard(board(id: 0, workspaceId: 5, name: "New"),
                account: store.accountSessionGeneration, workspace: 5)
            XCTAssertEqual(receipt?.id, 1_001)
            XCTAssertEqual(api.savedBoardIDs, [0])
            XCTAssertEqual(store.workspaceDiscovery.hasLostAuthority, status == 403)
            XCTAssertEqual(store.selectedWorkspace == nil, status == 403)
        }
    }

    func testHeldBoardSaveCannotOverwriteNewerBoardSelectionOrFreshScalar() async {
        let api = CrossWorkspaceTaskMockAPI(), store = hostedEditorStore(api), gate = DiscoveryStoreGate()
        api.discoveryEnabled = true; api.discoveryWriteGate = gate; store.selectedBoardId = 1
        let account = store.accountSessionGeneration
        let save = Task { await store.saveDiscoveredBoard(board(id: 42, workspaceId: 5, name: "Saved 42"), account: account, workspace: 5) }
        guard await enteredDiscovery(gate) else { save.cancel(); return }
        let fresh = await store.authorizeDiscoveredBoard(id: 800, account: account, workspace: 5)
        store.selectedBoardId = 800
        gate.release(); let receipt = await save.value
        XCTAssertEqual(receipt?.id, 42); XCTAssertEqual(store.selectedBoardId, 800)
        XCTAssertEqual(store.selectedBoard?.name, fresh?.name)
        XCTAssertEqual(store.discoveredBoardMetadata(id: 800)?.notes, "Full canonical notes")
        XCTAssertEqual(store.boardName(for: 800), store.discoveredBoardMetadata(id: 800)?.name,
            "A paged board's cards must use owned point metadata, not an unhydrated legacy array")
    }

    func testReceiptFencesHeldOldWorkspacePointMetadataWithoutReplacingSavedScalar() async {
        let api = CrossWorkspaceTaskMockAPI(), store = hostedEditorStore(api), gate = DiscoveryStoreGate()
        api.discoveryEnabled = true; api.discoveryPointGate = gate
        let old = Task { await store.loadWorkspaceDiscovery(query: "", archive: .active) }
        guard await enteredDiscovery(gate) else { old.cancel(); return }
        api.discoveryPointGate = nil; api.discoveryCompatibilityError = .requestFailed(503, "Unavailable")
        var edit = workspace(id: 5, name: "Saved exact label"); edit.description = "Saved exact description"
        let receipt = await store.saveDiscoveredWorkspace(edit, account: store.accountSessionGeneration)
        gate.release(); await old.value
        XCTAssertEqual(receipt?.name, "Saved exact label"); XCTAssertEqual(store.selectedWorkspace?.name, "Saved exact label")
    }

    func testCurrentOwnerCancelledCreateLatchesUnknownReceiptAndNeverAutomaticallyReplays() async {
        let api = CrossWorkspaceTaskMockAPI(), store = hostedEditorStore(api)
        api.discoveryEnabled = true; api.discoveryWriteError = CancellationError()
        var draft = Workspace.blank; draft.name = "Keep raw unknown create"
        let account = store.accountSessionGeneration
        let first = await store.saveDiscoveredWorkspace(draft, account: account)
        let second = await store.saveDiscoveredWorkspace(draft, account: account)
        XCTAssertNil(first); XCTAssertNil(second); XCTAssertEqual(api.discoveryWorkspaceSaves, 1)
        XCTAssertTrue(store.discoveryWriteNeedsRefresh(kind: .workspace, id: 0, account: account))
        let recheck = await store.recheckDiscoveryWrite(kind: .workspace, id: 0, account: account, workspace: 0)
        XCTAssertFalse(recheck); XCTAssertEqual(api.discoveryWorkspaceSaves, 1); XCTAssertEqual(draft.name, "Keep raw unknown create")
    }

    func testHeldUnknownBoardCreateStaysLatchedAcrossWorkspaceSwitchWithoutPublishingOldError() async {
        let failures: [Error] = [APIError.requestFailed(503, "Unknown old create"), CancellationError()]
        for failure in failures {
            let api = CrossWorkspaceTaskMockAPI(), store = hostedEditorStore(api), gate = DiscoveryStoreGate()
            api.discoveryEnabled = true; api.discoveryWriteGate = gate
            let account = store.accountSessionGeneration
            let submitted = board(id: 0, workspaceId: 5, name: "Keep raw create")
            let save = Task { await store.saveDiscoveredBoard(submitted, account: account, workspace: 5) }
            guard await enteredDiscovery(gate) else { gate.release(); save.cancel(); return }
            store.selectedWorkspaceId = 9; store.errorMessage = "New workspace status"
            api.discoveryWriteError = failure
            gate.release(); let receipt = await save.value
            XCTAssertNil(receipt); XCTAssertEqual(store.errorMessage, "New workspace status")
            store.selectedWorkspaceId = 5
            XCTAssertTrue(store.discoveryWriteNeedsRefresh(kind: .board, id: 0, account: account))
            let repeated = await store.saveDiscoveredBoard(submitted, account: account, workspace: 5)
            XCTAssertNil(repeated); XCTAssertEqual(api.savedBoardIDs.count, 1)
            XCTAssertEqual(submitted.name, "Keep raw create")
        }
    }

    func testHostedArchiveKnownReceiptRetiresSelectedScopeOnReadFailureButPreservesReplacementEditor() async throws {
        let api = CrossWorkspaceTaskMockAPI(), store = hostedEditorStore(api), gate = DiscoveryStoreGate()
        api.discoveryEnabled = true
        await store.loadWorkspaceDiscovery(query: "", archive: .active)
        api.discoveryLifecycleGate = gate
        let archive = Task { try await store.archiveWorkspace(workspace(id: 5, name: "Personal")) }
        guard await enteredDiscovery(gate) else { archive.cancel(); return }
        await store.openTask(task(id: 43, boardId: 1, workspaceId: 5, workspaceName: "Personal", columnName: "Open"))
        let newOpen = store.taskEditorOperationIdentity
        api.discoveryCompatibilityError = .requestFailed(503, "Unavailable")
        gate.release(); try await archive.value
        XCTAssertEqual(api.discoveryWorkspaceArchives, 1); XCTAssertEqual(store.selectedWorkspaceId, 0)
        XCTAssertFalse(store.workspaceDiscovery.items.contains { $0.id == 5 }); XCTAssertNil(store.workspaceDiscovery.counts)
        XCTAssertEqual(store.selectedTask?.id, 43); XCTAssertEqual(store.taskEditorOperationIdentity, newOpen)
    }

    func testReplacementEditorDuringHeldCompatibilityReadIsResampledAtPublication() async throws {
        let api = CrossWorkspaceTaskMockAPI(), store = hostedEditorStore(api), gate = DiscoveryStoreGate()
        api.discoveryEnabled = true; api.discoveryCompatibilityGate = gate
        await store.openTask(task(id: 42, boardId: 1, workspaceId: 5, workspaceName: "Personal", columnName: "Open"))
        let archive = Task { try await store.archiveWorkspace(workspace(id: 5, name: "Personal")) }
        guard await enteredDiscovery(gate) else { archive.cancel(); return }
        await store.openTask(task(id: 43, boardId: 7, workspaceId: 9, workspaceName: "Client", columnName: "Ready"))
        let newOpen = store.taskEditorOperationIdentity
        gate.release(); try await archive.value
        XCTAssertEqual(store.selectedTask?.id, 43); XCTAssertEqual(store.taskEditorOperationIdentity, newOpen)
        XCTAssertTrue(store.isTaskEditorPresented)
    }

    func testHostedRestoreAndPermanentDeleteRemainKnownReceiptsWhenCompatibilityReadsFail() async throws {
        let api = CrossWorkspaceTaskMockAPI(), store = hostedEditorStore(api)
        api.discoveryEnabled = true; api.discoveryArchivedIDs = [900]
        await store.loadWorkspaceDiscovery(query: "", archive: .archived)
        api.discoveryCompatibilityError = .requestFailed(503, "Unavailable")
        var archived = workspace(id: 900, name: "Archived"); archived.archivedAt = Date(timeIntervalSince1970: 1)
        try await store.restoreWorkspace(archived)
        XCTAssertEqual(api.discoveryWorkspaceRestores, 1)
        XCTAssertFalse(store.workspaceDiscovery.items.contains { $0.id == 900 }); XCTAssertNil(store.workspaceDiscovery.counts)
        api.discoveryArchivedIDs = [900]
        try await store.deleteWorkspacePermanently(archived)
        XCTAssertEqual(api.discoveryWorkspaceDeletes, 1)
        XCTAssertTrue(api.discoveryDeletedIDs.contains(900))
    }

    func testQueuedStaleDiscoveryOwnerRejectsBeforeWriteAndLocalPathDoesNotLoadWindows() async {
        let api = CrossWorkspaceTaskMockAPI(), store = hostedEditorStore(api)
        api.discoveryEnabled = true
        let account = store.accountSessionGeneration
        await store.signOut(); store.isSignedIn = true; store.selectedWorkspaceId = 9
        let stale = await store.saveDiscoveredWorkspace(Workspace.blank, account: account)
        let wrongScope = await store.saveDiscoveredBoard(board(id: 0, workspaceId: 5, name: "Old"), account: store.accountSessionGeneration, workspace: 5)
        XCTAssertNil(stale); XCTAssertNil(wrongScope); XCTAssertEqual(api.discoveryWorkspaceSaves, 0); XCTAssertTrue(api.savedBoardIDs.isEmpty)
        var configuration = isolatedWorkspaceConfiguration; configuration.authMode = .localDevelopment
        let local = WorkspaceStore(configuration: configuration); local.api = api; local.isSignedIn = true
        local.boards = [board(id: 1, workspaceId: 5, name: "Local")]
        await local.loadWorkspaceDiscovery(query: "", archive: .active); await local.loadBoardDiscovery(query: "")
        XCTAssertNil(local.workspaceDiscovery.window); XCTAssertNil(local.boardDiscovery.window); XCTAssertEqual(local.boards.count, 1)
    }

    func testActualSelectedPointDenialRetiresCountsRowsAndCachedLabelWithoutErasingTaskDraft() async {
        let api = CrossWorkspaceTaskMockAPI(), store = hostedEditorStore(api)
        api.discoveryEnabled = true
        await store.openTask(task(id: 43, boardId: 1, workspaceId: 5, workspaceName: "Personal", columnName: "Open"))
        let open = store.taskEditorOperationIdentity
        api.discoveryPointError = .requestFailed(403, "Denied")
        await store.loadWorkspaceDiscovery(query: "", archive: .active)
        XCTAssertTrue(store.workspaceDiscovery.hasLostAuthority); XCTAssertTrue(store.workspaceDiscovery.items.isEmpty)
        XCTAssertNil(store.workspaceDiscovery.counts); XCTAssertNil(store.selectedWorkspace)
        XCTAssertEqual(store.selectedWorkspaceName, "Workspace")
        XCTAssertEqual(store.selectedTask?.id, 43); XCTAssertEqual(store.taskEditorOperationIdentity, open)
    }

    func testHostedDiscoveryWithoutCurrentUserRefusesBeforeDispatch() async {
        let api = CrossWorkspaceTaskMockAPI(), store = hostedEditorStore(api)
        (store.authService as? MutableAuthService)?.currentUser = nil

        await store.loadWorkspaceDiscovery(query: "", archive: .active)
        await store.loadBoardDiscovery(query: "")

        XCTAssertTrue(api.discoveryWorkspacePages.isEmpty)
        XCTAssertTrue(api.discoveryBoardPages.isEmpty)
        XCTAssertTrue(store.workspaceDiscovery.items.isEmpty)
        XCTAssertTrue(store.boardDiscovery.items.isEmpty)
    }

    func testHostedDiscoveryWithSignedOutAuthRefusesBeforeDispatch() async {
        let api = CrossWorkspaceTaskMockAPI(), store = hostedEditorStore(api)
        store.authService = MutableAuthService(isAuthenticated: false)

        await store.loadWorkspaceDiscovery(query: "", archive: .active)
        await store.loadBoardDiscovery(query: "")

        XCTAssertTrue(api.discoveryWorkspacePages.isEmpty)
        XCTAssertTrue(api.discoveryBoardPages.isEmpty)
        XCTAssertTrue(store.workspaceDiscovery.items.isEmpty)
        XCTAssertTrue(store.boardDiscovery.items.isEmpty)
    }

    private func enteredDiscovery(_ gate: DiscoveryStoreGate) async -> Bool {
        for _ in 0..<2_000 { if gate.entered { return true }; await Task.yield() }
        XCTFail("Bounded discovery fixture did not enter"); return false
    }

    private func hostedEditorStore(_ api: CrossWorkspaceTaskMockAPI,
        widgetWriter: (any WidgetAgendaSnapshotWriting)? = nil) -> WorkspaceStore {
        var configuration = isolatedWorkspaceConfiguration
        configuration.authMode = .microsoft
        let store = WorkspaceStore(configuration: configuration,
            widgetSnapshotWriter: widgetWriter ?? WidgetAgendaSnapshotFileWriter())
        store.api = api; store.authService = MutableAuthService(isAuthenticated: true)
        store.isSignedIn = true; store.selectedWorkspaceId = 5
        store.workspaces = [workspace(id: 5, name: "Personal")]
        store.boards = [board(id: 1, workspaceId: 5, name: "Cached Board")]
        return store
    }

    func testAgendaCheckboxAfterConcurrentRenameUsesOnlyCompletionAndAdoptsReceipt() async throws {
        let api = CrossWorkspaceTaskMockAPI(), store = hostedEditorStore(api)
        api.stepsOverride = [TaskStep(id: 1, taskId: 42, title: "Draft", isComplete: false, position: 10)]
        store.configureAgendaChecklist()
        let key = AgendaChecklistCache.Key(workspaceID: 5, taskID: 42)
        store.agendaChecklist.register(UUID(), key: key, revision: 0)
        for _ in 0..<200 where store.agendaChecklist.entries[key]?.isLoading == true {
            try await Task.sleep(for: .milliseconds(5))
        }
        XCTAssertEqual(store.agendaChecklist.entries[key]?.items.first?.title, "Draft")
        api.stepsOverride?[0].title = "Approved elsewhere"

        await store.agendaChecklist.toggle(1, key: key)

        XCTAssertEqual(api.completionStepCalls, 1)
        XCTAssertEqual(api.legacyStepSaveCalls, 0)
        XCTAssertEqual(api.stepsOverride?.first?.title, "Approved elsewhere")
        XCTAssertEqual(store.agendaChecklist.entries[key]?.items.first?.title, "Approved elsewhere")
        XCTAssertEqual(store.agendaChecklist.entries[key]?.items.first?.isComplete, true)
        XCTAssertEqual(store.agendaChecklist.entries[key]?.completed, 1)
        XCTAssertEqual(store.checklistPreviewReceipt?.workspaceID, 5)
        XCTAssertEqual(store.checklistPreviewReceipt?.taskID, 42)
        store.agendaChecklist.close()
    }

    func testCompletionAfterConcurrentRenamePreservesServerTitleAndEditorDraft() async throws {
        let api = CrossWorkspaceTaskMockAPI(), store = hostedEditorStore(api)
        api.stepsOverride = [TaskStep(id: 1, taskId: 42, title: "Draft", isComplete: false, position: 10)]
        let task = task(id: 42, boardId: 1, workspaceId: 5, workspaceName: "Personal", columnName: "Open")
        await store.openTask(task)
        var draft = try XCTUnwrap(store.stepCatalogViewport.items.first)
        draft.title = "Unsaved Apple title"
        store.stepCatalogViewport.edit(draft)
        api.stepsOverride?[0].title = "Approved elsewhere"
        draft.isComplete = true

        let accepted = await store.saveEditorStep(draft, completionOnly: true)

        XCTAssertTrue(accepted)
        XCTAssertEqual(api.stepsOverride?.first?.title, "Approved elsewhere")
        XCTAssertEqual(api.stepsOverride?.first?.isComplete, true)
        XCTAssertEqual(api.stepsOverride?.first?.position, 10)
        XCTAssertEqual(store.stepCatalogViewport.items.first?.title, "Unsaved Apple title")
        XCTAssertEqual(store.stepCatalogViewport.originalTitle(for: 1), "Draft")
        XCTAssertEqual(api.completionStepCalls, 1)
        XCTAssertEqual(api.legacyStepSaveCalls, 0)

        let rename = await store.saveEditorStep(store.stepCatalogViewport.items[0])
        XCTAssertFalse(rename)
        XCTAssertEqual(api.stepsOverride?.first?.title, "Approved elsewhere")
        XCTAssertEqual(store.stepCatalogViewport.items.first?.title, "Unsaved Apple title")
        XCTAssertNotNil(store.stepCatalogViewport.errorMessage)
    }

    func testAgendaReceiptWhileEditorOpenPreservesMainSaveReadiness() async throws {
        let api = CrossWorkspaceTaskMockAPI(), store = hostedEditorStore(api)
        api.stepsOverride = [TaskStep(id: 1, taskId: 42, title: "Original", isComplete: false, position: 10)]
        let current = task(id: 42, boardId: 1, workspaceId: 5, workspaceName: "Personal", columnName: "Open")
        store.configureAgendaChecklist()
        let key = AgendaChecklistCache.Key(workspaceID: 5, taskID: 42)
        store.agendaChecklist.register(UUID(), key: key, revision: 0)
        for _ in 0..<200 where store.agendaChecklist.entries[key]?.isLoading == true {
            try await Task.sleep(for: .milliseconds(5))
        }
        let gate = SuspendedWorkspaceLoadGate()
        api.saveStepGate = gate
        let pending = Task { await store.agendaChecklist.toggle(1, key: key) }
        await gate.waitUntilEntered()
        await store.openTask(current)
        var draft = try XCTUnwrap(store.stepCatalogViewport.items.first)
        draft.title = "Preserve me"
        store.stepCatalogViewport.edit(draft)
        XCTAssertTrue(store.hasCoherentEditorSteps)
        await gate.resume()
        await pending.value
        XCTAssertEqual(store.stepCatalogViewport.items.first?.title, draft.title)
        XCTAssertEqual(store.stepCatalogViewport.items.first?.isComplete, true)
        XCTAssertTrue(store.hasCoherentEditorSteps)
        XCTAssertEqual(store.stepCatalogViewport.totalCount, 1)
        XCTAssertEqual(store.stepCatalogViewport.completedCount, 1)
        XCTAssertEqual(store.stepCatalogViewport.originalTitle(for: 1), "Original")
        let accepted = await store.saveTask(current, steps: store.stepCatalogViewport.dirtySteps)
        XCTAssertTrue(accepted)
        XCTAssertEqual(api.stepsOverride?.first?.title, "Preserve me")
        XCTAssertEqual(api.stepsOverride?.first?.isComplete, true)
        XCTAssertEqual(api.renameStepCalls, 1)
        XCTAssertEqual(api.completionStepCalls, 1)
        XCTAssertEqual(api.fullStepLoads, 0)
        store.agendaChecklist.close()
    }

    func testCheckboxReceiptDuringMainSaveCannotTurnTitleEditIntoUncheck() async throws {
        let api = CrossWorkspaceTaskMockAPI(), store = hostedEditorStore(api)
        let step = TaskStep(id: 1, taskId: 42, title: "Original", isComplete: false, position: 10)
        api.stepsOverride = [step]
        let current = task(id: 42, boardId: 1, workspaceId: 5, workspaceName: "Personal", columnName: "Open")
        let checkGate = SuspendedWorkspaceLoadGate(), taskGate = SuspendedWorkspaceLoadGate()
        api.saveStepGate = checkGate
        let pending = Task { await store.toggleChecklistStep(step, for: current) }
        await checkGate.waitUntilEntered()

        await store.openTask(current)
        var draft = try XCTUnwrap(store.stepCatalogViewport.items.first)
        draft.title = "Renamed"
        store.stepCatalogViewport.edit(draft)
        api.saveTaskGate = taskGate
        let save = Task { await store.saveTask(current, steps: store.stepCatalogViewport.dirtySteps) }
        await taskGate.waitUntilEntered()

        api.saveStepGate = nil
        await checkGate.resume()
        await pending.value
        XCTAssertEqual(api.stepsOverride?.first?.isComplete, true)
        let completedAt = api.stepsOverride?.first?.completedAt
        await taskGate.resume()
        let saved = await save.value

        XCTAssertTrue(saved)
        XCTAssertEqual(api.stepsOverride?.first?.title, "Renamed")
        XCTAssertEqual(api.stepsOverride?.first?.isComplete, true)
        XCTAssertNotNil(completedAt)
        XCTAssertEqual(api.stepsOverride?.first?.completedAt, completedAt)
        XCTAssertEqual(api.completionStepCalls, 1)
        XCTAssertEqual(api.renameStepCalls, 1)
    }

    func testResolvingRenameConflictRestoresMainSaveWithoutAutomaticallyWriting() async throws {
        for keepDraft in [true, false] {
            let api = CrossWorkspaceTaskMockAPI(), store = hostedEditorStore(api)
            api.stepsOverride = [TaskStep(id: 1, taskId: 42, title: "Original", isComplete: false, position: 10)]
            let current = task(id: 42, boardId: 1, workspaceId: 5, workspaceName: "Personal", columnName: "Open")
            await store.openTask(current)
            var draft = try XCTUnwrap(store.stepCatalogViewport.items.first)
            draft.title = "My title"
            store.stepCatalogViewport.edit(draft)
            api.stepsOverride?[0].title = "Their title"
            let first = await store.saveEditorStep(draft)
            XCTAssertFalse(first)
            XCTAssertEqual(store.stepCatalogViewport.conflictingTitles[1], "Their title")

            let reads = api.stepPageRequests.count, writes = api.renameStepCalls
            await store.resolveEditorStepTitleConflict(1, keepDraft: keepDraft, context: "retired editor")
            XCTAssertEqual(api.stepPageRequests.count, reads)
            XCTAssertEqual(store.stepCatalogViewport.conflictingTitles[1], "Their title")
            await store.resolveEditorStepTitleConflict(1, keepDraft: keepDraft, context: store.stepOwnerIdentity)
            XCTAssertEqual(api.stepPageRequests.count, reads + 1)
            XCTAssertEqual(api.renameStepCalls, writes)
            XCTAssertEqual(api.stepsOverride?.first?.title, "Their title")
            XCTAssertTrue(store.hasCoherentEditorSteps)
            XCTAssertEqual(store.stepCatalogViewport.dirtySteps.isEmpty, !keepDraft)

            let saved = await store.saveTask(current, steps: store.stepCatalogViewport.dirtySteps)
            XCTAssertTrue(saved)
            XCTAssertEqual(api.stepsOverride?.first?.title, keepDraft ? "My title" : "Their title")
            XCTAssertEqual(api.renameStepCalls, writes + (keepDraft ? 1 : 0))
            XCTAssertEqual(api.completionStepCalls, 0)
            XCTAssertEqual(api.fullStepLoads, 0)
        }
    }

    func testRenderedChecklistConflictAndRecovery() async throws {
        let api = CrossWorkspaceTaskMockAPI(), store = hostedEditorStore(api)
        api.stepsOverride = [TaskStep(id: 1, taskId: 42, title: "Original checklist title", isComplete: false, position: 10)]
        let current = task(id: 42, boardId: 1, workspaceId: 5, workspaceName: "Personal", columnName: "Open")
        await store.openTask(current)

        let billing = BillingStore(configuration: store.configuration, api: api)
        billing.apply(overview: BillingOverview(plans: [], status: nil, entitlements: BackendBillingEntitlements(
            productCode: "kanban_tasker", accountId: "fixture", planCode: "personal",
            subscriptionStatus: "active", features: ["workspace_access": .bool(true)]
        ), usageSummary: nil, storageUsage: nil, aiCredits: nil))
        let allowed = await store.revalidateHostedWorkspaceAccess(for: billing.workspaceAccessRefreshRevision)
        XCTAssertTrue(allowed)

        let editor = TaskEditorView(presentationMode: .edit(taskID: 42))
            .environment(store).environment(billing).environment(SubscriptionPresentationCoordinator())
            .environment(\.ktPlatformContext, KTPlatformContext.current(horizontalSizeClass: .regular))

        #if os(macOS)
        let host = NSHostingView(rootView: editor)
        let window = NSWindow(contentRect: NSRect(x: 100, y: 100, width: 760, height: 1100),
            styleMask: [.titled, .resizable], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = host
        window.makeKeyAndOrderFront(nil)
        defer { window.orderOut(nil); window.contentView = nil; store.closeTaskEditor() }
        #else
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let host = UIHostingController(rootView: editor)
        let window = UIWindow(windowScene: scene)
        window.rootViewController = host
        window.makeKeyAndVisible()
        defer { window.isHidden = true; window.rootViewController = nil; store.closeTaskEditor() }
        #endif

        func capture(_ state: String) async throws {
            for fraction in [CGFloat(0), 0.4, 0.7, 1] {
                #if os(macOS)
                func views(_ view: NSView) -> [NSView] { [view] + view.subviews.flatMap { views($0) } }
                if let scroll = views(host).compactMap({ $0 as? NSScrollView })
                    .max(by: { ($0.documentView?.frame.height ?? 0) < ($1.documentView?.frame.height ?? 0) }) {
                    let distance = max(0, (scroll.documentView?.frame.height ?? 0) - scroll.contentView.bounds.height)
                    scroll.contentView.scroll(to: NSPoint(x: 0, y: distance * fraction))
                    scroll.reflectScrolledClipView(scroll.contentView)
                }
                #else
                host.view.endEditing(true)
                if let scroll = descendants(of: host.view).compactMap({ $0 as? UIScrollView })
                    .max(by: { $0.contentSize.height < $1.contentSize.height }) {
                    let distance = max(0, scroll.contentSize.height - scroll.bounds.height + scroll.adjustedContentInset.bottom)
                    scroll.setContentOffset(CGPoint(x: 0, y: distance * fraction), animated: false)
                }
                #endif
                try await Task.sleep(for: .milliseconds(150))
                #if os(macOS)
                captureMacEditor(host, name: "\(state) \(fraction)")
                #else
                captureEditor(window, name: "\(state) \(fraction)")
                #endif
            }
        }

        try await Task.sleep(for: .milliseconds(300))
        var draft = try XCTUnwrap(store.stepCatalogViewport.items.first)
        draft.title = "Keep my checklist title"
        store.stepCatalogViewport.edit(draft)
        api.stepsOverride?[0].title = "Renamed by another client"
        let rejected = await store.saveEditorStep(draft)
        XCTAssertFalse(rejected)
        try await Task.sleep(for: .milliseconds(200))
        try await capture("Checklist conflict")

        await store.resolveEditorStepTitleConflict(1, keepDraft: true, context: store.stepOwnerIdentity)
        try await Task.sleep(for: .milliseconds(200))
        XCTAssertTrue(store.hasCoherentEditorSteps)
        XCTAssertEqual(store.stepCatalogViewport.items.first?.title, draft.title)
        XCTAssertEqual(api.renameStepCalls, 1)
        try await capture("Checklist resolved")
    }

    func testQueuedEditorRenameAcknowledgesAfterAnotherSurfaceCompletionReceipt() async throws {
        let api = CrossWorkspaceTaskMockAPI(), store = hostedEditorStore(api)
        let step = TaskStep(id: 1, taskId: 42, title: "Original", isComplete: false, position: 10)
        api.stepsOverride = [step]
        let current = task(id: 42, boardId: 1, workspaceId: 5, workspaceName: "Personal", columnName: "Open")
        await store.openTask(current)
        var draft = step
        draft.title = "Apple rename"
        store.stepCatalogViewport.edit(draft)
        let gate = SuspendedWorkspaceLoadGate()
        api.saveStepGate = gate
        let completion = Task { await store.toggleChecklistStep(step, for: current) }
        await gate.waitUntilEntered()
        let rename = Task { await store.saveEditorStep(draft) }
        for _ in 0..<100 where !store.isEditorStepMutationBusy { await Task.yield() }
        XCTAssertTrue(store.isEditorStepMutationBusy)
        XCTAssertEqual(api.renameStepCalls, 0)
        api.saveStepGate = nil
        await gate.resume()
        await completion.value
        let accepted = await rename.value

        XCTAssertTrue(accepted)
        XCTAssertEqual(api.stepsOverride?.first?.title, "Apple rename")
        XCTAssertEqual(api.stepsOverride?.first?.isComplete, true)
        XCTAssertTrue(store.stepCatalogViewport.dirtySteps.isEmpty)
        XCTAssertEqual(store.stepCatalogViewport.originalTitle(for: 1), "Apple rename")
        XCTAssertFalse(store.isEditorStepMutationBusy)
    }

    func testBoardCompletionReceiptPreservesAuthoritativePartialChecklistCounts() async {
        let api = CrossWorkspaceTaskMockAPI(), store = hostedEditorStore(api)
        let step = TaskStep(id: 1, taskId: 42, title: "Visible", isComplete: false, position: 10)
        api.stepsOverride = [step]
        var current = task(id: 42, boardId: 1, workspaceId: 5, workspaceName: "Personal", columnName: "Open")
        current.steps = [step]
        current.checklistCount = 1000
        current.completedChecklistCount = 500
        store.tasks = [current]
        store.selectedTask = current

        await store.toggleChecklistStep(step, for: current)

        XCTAssertEqual(store.tasks.first?.checklistCount, 1000)
        XCTAssertEqual(store.tasks.first?.completedChecklistCount, 501)
        XCTAssertEqual(store.tasks.first?.steps?.count, 1)
        XCTAssertEqual(store.selectedTask?.checklistCount, 1000)
        XCTAssertEqual(store.selectedTask?.completedChecklistCount, 501)
        XCTAssertEqual(api.legacyStepSaveCalls, 0)
    }

    func testRenameFromOlderEditorPreservesNewerServerCompletion() async throws {
        let api = CrossWorkspaceTaskMockAPI(), store = hostedEditorStore(api)
        api.stepsOverride = [TaskStep(id: 1, taskId: 42, title: "Original", isComplete: false, position: 10)]
        await store.openTask(task(id: 42, boardId: 1, workspaceId: 5, workspaceName: "Personal", columnName: "Open"))
        var draft = try XCTUnwrap(store.stepCatalogViewport.items.first)
        draft.title = "New title"
        store.stepCatalogViewport.edit(draft)
        let timestamp = Date(timeIntervalSince1970: 1_800_000_000)
        api.stepsOverride?[0].isComplete = true
        api.stepsOverride?[0].completedAt = timestamp

        let accepted = await store.saveEditorStep(draft)

        XCTAssertTrue(accepted)
        XCTAssertEqual(api.stepsOverride?.first?.title, "New title")
        XCTAssertEqual(api.stepsOverride?.first?.isComplete, true)
        XCTAssertEqual(api.stepsOverride?.first?.completedAt, timestamp)
        XCTAssertEqual(api.renameStepCalls, 1)
        XCTAssertEqual(api.legacyStepSaveCalls, 0)
    }

    func testHostedChecklistLoadsWhileWorkspaceOptionsAreHeldAndPreservesDraft() async throws {
        let api = CrossWorkspaceTaskMockAPI(), store = hostedEditorStore(api)
        let metadata = StepStoreReadGate(), checklist = StepStoreReadGate()
        api.editorWorkspaceGate = metadata
        api.stepPageGate = checklist
        let current = task(id: 42, boardId: 1, workspaceId: 5, workspaceName: "Personal", columnName: "Open")
        let opening = Task { await store.openTask(current) }
        do {
            try await metadata.waitUntilEntered()
            try await checklist.waitUntilEntered()
        } catch {
            await metadata.resume()
            await checklist.resume()
            await opening.value
            throw error
        }
        XCTAssertTrue(store.isTaskEditorPresented)
        XCTAssertTrue(store.stepCatalogViewport.isAwaitingInitialPage)
        await checklist.resume()
        for _ in 0..<200 where store.stepCatalogViewport.isLoading {
            try await Task.sleep(for: .milliseconds(5))
        }
        XCTAssertEqual(store.stepCatalogViewport.items.count, 1)
        XCTAssertEqual(store.selectedTaskWorkspaceData?.isLoading, true)
        var draft = try XCTUnwrap(store.stepCatalogViewport.items.first)
        draft.title = "Typed before workspace options finished"
        store.stepCatalogViewport.edit(draft)
        await metadata.resume()
        await opening.value
        XCTAssertEqual(store.stepCatalogViewport.items.first?.title, draft.title)
        XCTAssertEqual(store.selectedTaskSteps.count, 1)
        XCTAssertEqual(api.stepPageRequests.count, 1)
        XCTAssertEqual(api.fullStepLoads, 0)
    }

    func testHostedStepOpenUsesBoundedRowsAndAuthoritativeCountsWithoutFullChildDrainOrPartialTaskProjection() async {
        let api = CrossWorkspaceTaskMockAPI(), store = hostedEditorStore(api)
        api.stepsOverride = (1...1000).map { TaskStep(id: $0, taskId: 42, title: "Step \($0)", isComplete: $0 % 2 == 0, position: $0, completedAt: nil) }
        var current = task(id: 42, boardId: 1, workspaceId: 5, workspaceName: "Personal", columnName: "Open")
        current.steps = [api.stepsOverride![0]]; current.checklistCount = 1000; current.completedChecklistCount = 500
        store.tasks = [current]; await store.openTask(current)
        XCTAssertTrue(store.usesBoundedEditorSteps); XCTAssertEqual(store.stepCatalogViewport.items.count, 50)
        XCTAssertEqual(store.stepCatalogViewport.totalCount, 1000); XCTAssertEqual(store.stepCatalogViewport.completedCount, 500)
        XCTAssertEqual(store.tasks.first?.steps, current.steps); XCTAssertTrue(store.selectedTaskSteps.isEmpty)
        XCTAssertEqual(api.fullStepLoads, 0); XCTAssertEqual(api.stepPageRequests.count, 1)
    }

    func testHostedDirtyStepSaveKeepsActualPositionAndDoesNotResubmitUntouchedWindowOrDrainAfterReceipt() async {
        let api = CrossWorkspaceTaskMockAPI(), store = hostedEditorStore(api)
        api.stepsOverride = (1...1000).map { TaskStep(id: $0, taskId: 42, title: "Step \($0)", isComplete: false, position: $0 * 2, completedAt: nil) }
        let current = task(id: 42, boardId: 1, workspaceId: 5, workspaceName: "Personal", columnName: "Open")
        await store.openTask(current)
        var edited = api.stepsOverride![10]; edited.title = "Raw newest title"; store.stepCatalogViewport.edit(edited)
        let accepted = await store.saveTask(current, steps: store.stepCatalogViewport.dirtySteps)
        XCTAssertTrue(accepted); XCTAssertEqual(api.saveStepCalls, 1); XCTAssertEqual(api.savedSteps.first?.position, 22)
        XCTAssertEqual(api.fullStepLoads, 0); XCTAssertNil(store.selectedTask?.steps)
        XCTAssertEqual(store.selectedTask?.checklistCount, 1000)
    }

    func testHostedSingleStepKnownReceiptStaysSuccessfulAfterFollowup503AndKeepsNewerRawDraft() async {
        let api = CrossWorkspaceTaskMockAPI(), store = hostedEditorStore(api)
        api.stepsOverride = [TaskStep(id: 1, taskId: 42, title: "Original", isComplete: false, position: 10, completedAt: nil)]
        await store.openTask(task(id: 42, boardId: 1, workspaceId: 5, workspaceName: "Personal", columnName: "Open"))
        var submitted = api.stepsOverride![0]; submitted.title = "Submitted"; store.stepCatalogViewport.edit(submitted)
        let gate = SuspendedWorkspaceLoadGate(); api.saveStepGate = gate
        let held = Task { await store.saveEditorStep(submitted) }; await gate.waitUntilEntered()
        var newer = submitted; newer.title = "Latest raw"; store.stepCatalogViewport.edit(newer)
        api.stepsReadError = APIError.requestFailed(503, "read failed"); await gate.resume()
        let accepted = await held.value
        XCTAssertTrue(accepted); XCTAssertEqual(store.stepCatalogViewport.items.first?.title, newer.title)
        XCTAssertEqual(api.saveStepCalls, 1); XCTAssertEqual(api.fullStepLoads, 0); XCTAssertFalse(store.stepCatalogViewport.isWriting)
    }

    func testHostedQueuedOldStepCannotDispatchUnderReplacementEditor() async {
        let api = CrossWorkspaceTaskMockAPI(), store = hostedEditorStore(api)
        await store.openTask(task(id: 42, boardId: 1, workspaceId: 5, workspaceName: "Personal", columnName: "Open"))
        let old = store.stepCatalogViewport.items[0]
        await store.openTask(task(id: 43, boardId: 1, workspaceId: 5, workspaceName: "Personal", columnName: "Open"))
        let accepted = await store.saveEditorStep(old)
        XCTAssertFalse(accepted); XCTAssertEqual(api.saveStepCalls, 0); XCTAssertEqual(store.selectedTask?.id, 43)
    }

    func testHeldAppendKnownReceiptDoesNotReopenOrOverwriteReplacementEditor() async {
        let api = CrossWorkspaceTaskMockAPI(), store = hostedEditorStore(api)
        api.stepsOverride = [TaskStep(id: 1, taskId: 42, title: "Existing", isComplete: false, position: 10, completedAt: nil)]
        await store.openTask(task(id: 42, boardId: 1, workspaceId: 5, workspaceName: "Personal", columnName: "Open"))
        let gate = SuspendedWorkspaceLoadGate(); api.checklistMutationGate = gate
        let held = Task { await store.appendEditorStep(title: "New original item") }; await gate.waitUntilEntered()
        api.stepsOverride = [TaskStep(id: 99, taskId: 43, title: "New editor", isComplete: false, position: 0, completedAt: nil)]
        await store.openTask(task(id: 43, boardId: 1, workspaceId: 5, workspaceName: "Personal", columnName: "Open"))
        let replacement = store.stepCatalogViewport.items
        let blockedReplacementAppend = await store.appendEditorStep(title: "New editor intent")
        XCTAssertNil(blockedReplacementAppend); XCTAssertEqual(api.appendStepCalls, 1)
        await gate.resume(); _ = await held.value
        XCTAssertEqual(store.selectedTask?.id, 43); XCTAssertEqual(store.stepCatalogViewport.items, replacement)
        XCTAssertEqual(api.appendStepCalls, 1); XCTAssertEqual(api.fullStepLoads, 0)
        XCTAssertTrue(store.stepCatalogViewport.canAppend)
    }

    func testUnknownAppend503AndCancellationKeepOriginalIntentBlockedAcrossCloseWithoutReplay() async {
        for failure in [APIError.requestFailed(503, "unknown") as any Error, CancellationError()] {
            let api = CrossWorkspaceTaskMockAPI(), store = hostedEditorStore(api)
            let current = task(id: 42, boardId: 1, workspaceId: 5, workspaceName: "Personal", columnName: "Open")
            await store.openTask(current); api.stepAppendError = failure
            let first = await store.appendEditorStep(title: "Duplicate legal title"); XCTAssertNil(first)
            store.closeTaskEditor(); api.stepAppendError = nil; await store.openTask(current)
            let second = await store.appendEditorStep(title: "Duplicate legal title"); XCTAssertNil(second)
            XCTAssertEqual(api.appendStepCalls, 1); XCTAssertNotNil(store.stepCatalogViewport.appendUncertaintyMessage)
        }
    }

    func testHostedThousandStepNeighborReorderUsesSingleGuardedCommandNotTruncatedPermutation() async {
        let api = CrossWorkspaceTaskMockAPI(), store = hostedEditorStore(api)
        api.stepsOverride = (1...1000).map { TaskStep(id: $0, taskId: 42, title: "Item \($0)", isComplete: false, position: $0, completedAt: nil) }
        await store.openTask(task(id: 42, boardId: 1, workspaceId: 5, workspaceName: "Personal", columnName: "Open"))
        let accepted = await store.positionEditorStep(store.stepCatalogViewport.items[1], direction: -1)
        XCTAssertTrue(accepted); XCTAssertEqual(api.positionStepCalls, 1); XCTAssertEqual(api.reorderCalls, 0)
        XCTAssertEqual(store.stepCatalogViewport.items.prefix(2).map(\.id), [2, 1]); XCTAssertEqual(store.stepCatalogViewport.totalCount, 1000)
        XCTAssertEqual(api.fullStepLoads, 0)
    }

    func testHostedDeleteKnownReceiptRemovesOnlyAcknowledgedRowEvenIfRefreshFails() async {
        let api = CrossWorkspaceTaskMockAPI(), store = hostedEditorStore(api)
        api.stepsOverride = [TaskStep(id: 1, taskId: 42, title: "First", isComplete: false, position: 0, completedAt: nil)]
        await store.openTask(task(id: 42, boardId: 1, workspaceId: 5, workspaceName: "Personal", columnName: "Open"))
        let selected = store.stepCatalogViewport.items[0]; api.stepsReadError = APIError.requestFailed(503, "read")
        let accepted = await store.deleteEditorStep(selected)
        XCTAssertTrue(accepted); XCTAssertTrue(store.stepCatalogViewport.items.isEmpty); XCTAssertNil(store.stepCatalogViewport.totalCount)
        XCTAssertEqual(api.deleteStepCalls, 1); XCTAssertEqual(api.fullStepLoads, 0)
    }

    func testLocalTaskEditorRetainsCompleteChecklistLoadWithoutBoundedRoute() async {
        let api = CrossWorkspaceTaskMockAPI()
        var configuration = isolatedWorkspaceConfiguration; configuration.authMode = .localDevelopment
        let store = WorkspaceStore(configuration: configuration); store.api = api; store.isSignedIn = true; store.selectedWorkspaceId = 5
        api.stepsOverride = (1...1000).map { TaskStep(id: $0, taskId: 42, title: "Item", isComplete: false, position: $0, completedAt: nil) }
        await store.openTask(task(id: 42, boardId: 1, workspaceId: 5, workspaceName: "Personal", columnName: "Open"))
        XCTAssertFalse(store.usesBoundedEditorSteps); XCTAssertEqual(store.selectedTaskSteps.count, 1000)
        XCTAssertEqual(api.fullStepLoads, 1); XCTAssertTrue(api.stepPageRequests.isEmpty)
    }

    func testHostedDirtyMovedAndAffectedStepSaveAdoptsFreshNormalizedPositions() async {
        let api = CrossWorkspaceTaskMockAPI(), store = hostedEditorStore(api)
        api.stepsOverride = (1...1000).map { TaskStep(id: $0, taskId: 42, title: "Item", isComplete: false, position: $0 * 10, completedAt: nil) }
        let current = task(id: 42, boardId: 1, workspaceId: 5, workspaceName: "Personal", columnName: "Open")
        await store.openTask(current)
        var moved = store.stepCatalogViewport.items[1]; moved.title = " Raw moved "; store.stepCatalogViewport.edit(moved)
        var suffix = store.stepCatalogViewport.items[2]; suffix.title = " Raw suffix "; store.stepCatalogViewport.edit(suffix)
        let positioned = await store.positionEditorStep(moved, direction: -1)
        XCTAssertTrue(positioned); XCTAssertTrue(store.hasCoherentEditorSteps)
        let accepted = await store.saveTask(current, steps: store.stepCatalogViewport.dirtySteps)
        XCTAssertTrue(accepted); XCTAssertEqual(api.savedSteps.first { $0.id == 2 }?.position, 0)
        XCTAssertEqual(api.savedSteps.first { $0.id == 3 }?.position, 2)
        XCTAssertEqual(api.savedSteps.first { $0.id == 2 }?.title, moved.title)
        XCTAssertEqual(api.fullStepLoads, 0)
    }

    func testHostedCompletionSavePublishesAuthoritativeCountsWithoutPartialChildren() async {
        let api = CrossWorkspaceTaskMockAPI(), store = hostedEditorStore(api)
        api.stepsOverride = (1...1000).map { TaskStep(id: $0, taskId: 42, title: "Item", isComplete: false, position: $0, completedAt: nil) }
        let current = task(id: 42, boardId: 1, workspaceId: 5, workspaceName: "Personal", columnName: "Open")
        store.tasks = [current]; await store.openTask(current)
        var edited = store.stepCatalogViewport.items[0]; edited.isComplete = true; store.stepCatalogViewport.edit(edited)
        let accepted = await store.saveTask(current, steps: store.stepCatalogViewport.dirtySteps)
        XCTAssertTrue(accepted); XCTAssertEqual(store.selectedTask?.completedChecklistCount, 1)
        XCTAssertEqual(store.tasks.first?.completedChecklistCount, 1); XCTAssertEqual(store.selectedTask?.checklistCount, 1000)
        XCTAssertNil(store.selectedTask?.steps); XCTAssertTrue(store.selectedTaskSteps.isEmpty)
        XCTAssertEqual(api.fullStepLoads, 0)
    }

    func testHostedExistingSavePublishesOnlyGenuinelyCompleteSmallOrEmptyChildren() async {
        for count in [0, 3] {
            let api = CrossWorkspaceTaskMockAPI()
            let store = hostedEditorStore(api)
            api.stepsOverride = (0..<count).map {
                TaskStep(id: $0 + 1, taskId: 42, title: "Step \($0 + 1)",
                         isComplete: $0 == 0, position: $0 * 10, completedAt: nil)
            }
            let current = task(id: 42, boardId: 1, workspaceId: 5,
                               workspaceName: "Personal", columnName: "Open")
            store.tasks = [current]
            await store.openTask(current)

            let accepted = await store.saveTask(current, steps: [])

            XCTAssertTrue(accepted)
            XCTAssertEqual(store.selectedTask?.steps, api.stepsOverride)
            XCTAssertEqual(store.tasks.first?.steps, api.stepsOverride)
            XCTAssertEqual(store.selectedTask?.checklistCount, count)
            XCTAssertEqual(store.selectedTask?.completedChecklistCount, count == 0 ? 0 : 1)
            XCTAssertEqual(api.fullStepLoads, 0)
        }
    }

    func testHostedExistingSaveCannotPublishScalarEmptyChildrenAfterChecklistReadFailure() async {
        let api = CrossWorkspaceTaskMockAPI()
        let store = hostedEditorStore(api)
        api.stepsOverride = (1...1000).map {
            TaskStep(id: $0, taskId: 42, title: "Step \($0)",
                     isComplete: false, position: $0, completedAt: nil)
        }
        let current = task(id: 42, boardId: 1, workspaceId: 5,
                           workspaceName: "Personal", columnName: "Open")
        store.tasks = [current]
        await store.openTask(current)
        var edited = store.stepCatalogViewport.items[0]
        edited.title = "Acknowledged raw title"
        store.stepCatalogViewport.edit(edited)
        api.stepsReadError = APIError.requestFailed(503, "Read unavailable")

        let accepted = await store.saveTask(current, steps: store.stepCatalogViewport.dirtySteps)

        XCTAssertTrue(accepted)
        XCTAssertNil(store.selectedTask?.steps)
        XCTAssertNil(store.tasks.first?.steps)
        XCTAssertEqual(store.selectedTask?.checklistCount, 1000)
        XCTAssertEqual(store.stepCatalogViewport.items.first?.title, edited.title)
        XCTAssertEqual(api.saveTaskCalls, 1)
        XCTAssertEqual(api.saveStepCalls, 1)
        XCTAssertEqual(api.fullStepLoads, 0)
    }

    func testHostedScalarAcknowledgementKeepsIncompleteChildrenNilDuringHeldStepWriteAndRefresh() async throws {
        let api = CrossWorkspaceTaskMockAPI()
        let store = hostedEditorStore(api)
        api.stepsOverride = (1...1000).map {
            TaskStep(id: $0, taskId: 42, title: "Step \($0)",
                     isComplete: false, position: $0, completedAt: nil)
        }
        let current = task(id: 42, boardId: 1, workspaceId: 5,
                           workspaceName: "Personal", columnName: "Open")
        store.tasks = [current]
        await store.openTask(current)
        var edited = store.stepCatalogViewport.items[0]
        edited.isComplete = true
        store.stepCatalogViewport.edit(edited)
        let writeGate = SuspendedWorkspaceLoadGate()
        let readGate = StepStoreReadGate()
        api.saveStepGate = writeGate
        let save = Task { @MainActor in
            await store.saveTask(current, steps: store.stepCatalogViewport.dirtySteps)
        }
        await writeGate.waitUntilEntered()

        XCTAssertNil(store.selectedTask?.steps)
        XCTAssertNil(store.tasks.first?.steps)
        XCTAssertEqual(store.selectedTask?.checklistCount, 1000)
        XCTAssertEqual(store.selectedTask?.completedChecklistCount, 0)
        api.stepPageGate = readGate
        await writeGate.resume()
        try await readGate.waitUntilEntered()

        XCTAssertNil(store.selectedTask?.steps)
        XCTAssertNil(store.tasks.first?.steps)
        XCTAssertEqual(store.selectedTask?.checklistCount, 1000)
        XCTAssertEqual(store.selectedTask?.completedChecklistCount, 0)
        await readGate.resume()
        let accepted = await save.value

        XCTAssertTrue(accepted)
        XCTAssertNil(store.selectedTask?.steps)
        XCTAssertEqual(store.selectedTask?.checklistCount, 1000)
        XCTAssertEqual(store.selectedTask?.completedChecklistCount, 1)
        XCTAssertEqual(api.saveTaskCalls, 1)
        XCTAssertEqual(api.saveStepCalls, 1)
        XCTAssertEqual(api.fullStepLoads, 0)
    }

    func testHostedPartialDirtyReceiptReconciliationPreservesAdditionalLatestRealIDInput() async {
        let api = CrossWorkspaceTaskMockAPI(), store = hostedEditorStore(api)
        api.stepsOverride = (1...10).map { TaskStep(id: $0, taskId: 42, title: "Item", isComplete: false, position: $0, completedAt: nil) }
        let current = task(id: 42, boardId: 1, workspaceId: 5, workspaceName: "Personal", columnName: "Open")
        await store.openTask(current)
        for row in store.stepCatalogViewport.items.prefix(2) { var edited = row; edited.title = "Submitted"; store.stepCatalogViewport.edit(edited) }
        api.saveStepFailureAt = 2
        let accepted = await store.saveTask(current, steps: store.stepCatalogViewport.dirtySteps); XCTAssertFalse(accepted)
        var latest = store.stepCatalogViewport.items[2]; latest.title = " Latest extra "; store.stepCatalogViewport.edit(latest)
        let reconciled = await store.reconcileTaskEditorSaveReceipt(); XCTAssertTrue(reconciled)
        let raw = store.stepCatalogViewport.dirtySteps
        let merged = store.applyTaskEditorSaveReceipt(to: current, steps: raw)
        XCTAssertEqual(merged?.1, raw); XCTAssertNil(store.taskEditorSaveReceipt)
        XCTAssertEqual(merged?.1.first { $0.id == 3 }?.title, latest.title)
        XCTAssertEqual(api.saveStepCalls, 2); XCTAssertEqual(api.fullStepLoads, 0)
        XCTAssertEqual(api.taskMetadataRequests, ["5:42"])
        XCTAssertTrue(api.exactTaskRequests.isEmpty)
    }

    func testHostedOrderWindowTraversesThousandWhileMainVisibleAndDraftPinsRemainIndependent() async {
        let api = CrossWorkspaceTaskMockAPI(), store = hostedEditorStore(api)
        api.stepsOverride = (1...1000).map { TaskStep(id: $0, taskId: 42, title: "Item", isComplete: false, position: $0, completedAt: nil) }
        await store.openTask(task(id: 42, boardId: 1, workspaceId: 5, workspaceName: "Personal", columnName: "Open"))
        store.stepCatalogViewport.setVisible(1, visible: true)
        var dirty = store.stepCatalogViewport.items[1]; dirty.title = "Raw main draft"; store.stepCatalogViewport.edit(dirty)
        await store.loadEditorStepOrder(); var seen = Set(store.stepOrderCatalogViewport.items.map(\.id))
        for _ in 0..<24 where store.stepOrderCatalogViewport.window?.hasMore == true {
            await store.stepOrderCatalogViewport.next(); seen.formUnion(store.stepOrderCatalogViewport.items.map(\.id))
            XCTAssertLessThanOrEqual(store.stepOrderCatalogViewport.items.count, 300)
        }
        XCTAssertEqual(seen.count, 1000)
        for _ in 0..<24 where store.stepOrderCatalogViewport.window?.hasEarlier == true { await store.stepOrderCatalogViewport.previous() }
        XCTAssertEqual(store.stepOrderCatalogViewport.items.first?.id, 1)
        XCTAssertEqual(store.stepCatalogViewport.window?.visibleTaskID, 1); XCTAssertEqual(store.stepCatalogViewport.dirtySteps, [dirty])
        XCTAssertEqual(store.stepCatalogViewport.items.count, 50); XCTAssertEqual(api.fullStepLoads, 0)
    }

    func testHostedHeldOrderRefreshAndFailedPositionRefreshBlockDirtyTaskSaveWithoutStalePositionWrite() async throws {
        let api = CrossWorkspaceTaskMockAPI(), store = hostedEditorStore(api)
        api.stepsOverride = (1...1000).map { TaskStep(id: $0, taskId: 42, title: "Item", isComplete: false, position: $0 * 10, completedAt: nil) }
        let current = task(id: 42, boardId: 1, workspaceId: 5, workspaceName: "Personal", columnName: "Open")
        await store.openTask(current); await store.loadEditorStepOrder()
        var dirty = store.stepCatalogViewport.items[2]; dirty.title = "New suffix"; store.stepCatalogViewport.edit(dirty)
        let moving = store.stepOrderCatalogViewport.items[1], gate = StepStoreReadGate(); api.stepPageGate = gate
        let held = Task { await store.positionEditorStep(moving, direction: -1, inOrderSheet: true) }
        try await gate.waitUntilEntered()
        XCTAssertTrue(store.isEditorStepMutationBusy); XCTAssertFalse(store.hasCoherentEditorSteps)
        let whileHeld = await store.saveTask(current, steps: store.stepCatalogViewport.dirtySteps)
        XCTAssertFalse(whileHeld); XCTAssertEqual(api.saveTaskCalls, 0); XCTAssertEqual(api.saveStepCalls, 0)
        api.stepPageGate = nil; api.stepsReadError = APIError.requestFailed(503, "Fresh positions unavailable")
        await gate.resume(); let known = await held.value
        XCTAssertTrue(known); XCTAssertFalse(store.isEditorStepMutationBusy); XCTAssertFalse(store.hasCoherentEditorSteps)
        let afterFailure = await store.saveTask(current, steps: store.stepCatalogViewport.dirtySteps)
        XCTAssertFalse(afterFailure); XCTAssertEqual(api.saveTaskCalls, 0); XCTAssertEqual(api.saveStepCalls, 0)
        XCTAssertEqual(store.stepCatalogViewport.dirtySteps.first?.title, dirty.title)
        api.stepsReadError = nil; await store.loadEditorSteps()
        XCTAssertTrue(store.hasCoherentEditorSteps); XCTAssertEqual(store.stepCatalogViewport.dirtySteps.first?.position, 2)
        let afterProof = await store.saveTask(current, steps: store.stepCatalogViewport.dirtySteps)
        XCTAssertTrue(afterProof); XCTAssertEqual(api.savedSteps.first?.position, 2); XCTAssertEqual(api.positionStepCalls, 1)
    }

    func testHostedSingleStepMutationPublishesCompleteSmallChildrenAndFullCountsAfterReceipt() async throws {
        let api = CrossWorkspaceTaskMockAPI(), store = hostedEditorStore(api)
        api.stepsOverride = [TaskStep(id: 1, taskId: 42, title: "Item", isComplete: false, position: 10, completedAt: nil)]
        let current = task(id: 42, boardId: 1, workspaceId: 5, workspaceName: "Personal", columnName: "Open")
        store.tasks = [current]; await store.openTask(current)
        var edited = store.stepCatalogViewport.items[0]; edited.isComplete = true
        let accepted = await store.saveEditorStep(edited, completionOnly: true)
        XCTAssertTrue(accepted)
        let persisted = try XCTUnwrap(api.stepsOverride?.first)
        edited.completedAt = try XCTUnwrap(persisted.completedAt)
        XCTAssertEqual(store.selectedTaskSteps, [edited])
        XCTAssertEqual(store.selectedTask?.steps, [edited])
        XCTAssertEqual(store.tasks.first?.completedChecklistCount, 1)
        XCTAssertEqual(api.fullStepLoads, 0)
    }

    func testHostedCurrentEditorUsesCanonicalIndependentCatalogsWithoutReplacingSnapshots() async {
        let api = CrossWorkspaceTaskMockAPI(), store = hostedEditorStore(api)
        let cached = board(id: 999, workspaceId: 5, name: "Unrelated cached board")
        store.boards = [cached]
        let edited = task(id: 42, boardId: 1, workspaceId: 5, workspaceName: "Personal", columnName: "Open")
        await store.openTask(edited)
        XCTAssertTrue(store.editorUsesSelectedWorkspace)
        XCTAssertTrue(store.usesBoundedEditorCatalogs)
        XCTAssertEqual(store.editorCatalogViewport.boards.selected?.id, 1)
        XCTAssertEqual(store.editorBoards.map(\.id), [1])
        XCTAssertEqual(store.boards, [cached], "A bounded editor window is not a partial bootstrap array")
        XCTAssertEqual(api.fullBoardLoads + api.fullColumnLoads + api.fullTaskLoads + api.fullListLoads + api.fullTagLoads, 0)
        XCTAssertGreaterThan(api.editorBoardReads, 0)
        let awaitedResult1 = await store.retryTaskEditorWorkspaceMetadata()
        XCTAssertTrue(awaitedResult1)
    }

    func testVerifiedScheduleOpenKeepsFreshScalarInsteadOfStaleWorkspaceSnapshotWithoutNavigating() async {
        let api = CrossWorkspaceTaskMockAPI(), store = hostedEditorStore(api)
        var cached = task(id: 42, boardId: 1, workspaceId: 5, workspaceName: "Personal", columnName: "Open")
        cached.title = "Stale cached title"; cached.startAt = SchedulerFixture.date("2026-09-01T12:00:00Z")
        store.tasks = [cached]
        var fresh = cached; fresh.title = "Exact metadata title"; fresh.startAt = SchedulerFixture.date("2026-09-26T12:00:00Z")
        let selectedBoard = store.selectedBoardId, page = store.requestedAppPage
        await store.openVerifiedAgendaTask(fresh, workspaceId: 5,
            expectedAccountGeneration: store.accountSessionGeneration, expectedOpenID: store.taskEditorOperationIdentity)
        XCTAssertEqual(store.selectedTask?.title, fresh.title); XCTAssertEqual(store.selectedTask?.startAt, fresh.startAt)
        XCTAssertEqual(store.tasks.first?.title, fresh.title)
        XCTAssertEqual(store.selectedBoardId, selectedBoard); XCTAssertEqual(store.requestedAppPage, page)
        XCTAssertEqual(api.fullBoardLoads + api.fullColumnLoads + api.fullTaskLoads + api.fullListLoads + api.fullTagLoads, 0)
    }

    func testQueuedVerifiedScheduleOpenCannotReplaceNewerEditorDraft() async {
        let api = CrossWorkspaceTaskMockAPI(), store = hostedEditorStore(api)
        let generation = store.accountSessionGeneration, oldOpen = store.taskEditorOperationIdentity
        let scheduled = task(id: 42, boardId: 1, workspaceId: 5, workspaceName: "Personal", columnName: "Open")
        let newer = task(id: 43, boardId: 1, workspaceId: 5, workspaceName: "Personal", columnName: "Open")
        await store.openTask(newer)
        let newOpen = store.taskEditorOperationIdentity
        await store.openVerifiedAgendaTask(scheduled, workspaceId: 5, expectedAccountGeneration: generation, expectedOpenID: oldOpen)
        XCTAssertEqual(store.selectedTask?.id, 43); XCTAssertEqual(store.taskEditorOperationIdentity, newOpen)
    }

    func testVerifiedScheduleOpenRejectsLockedCurrentWorkspaceWithoutEditorReads() async {
        let api = CrossWorkspaceTaskMockAPI(), store = hostedEditorStore(api)
        store.workspaceAccessState = .subscriptionRequired(message: "Current workspace unavailable")
        let fresh = task(id: 42, boardId: 1, workspaceId: 5, workspaceName: "Personal", columnName: "Open")
        await store.openVerifiedAgendaTask(fresh, workspaceId: 5,
            expectedAccountGeneration: store.accountSessionGeneration, expectedOpenID: store.taskEditorOperationIdentity)
        XCTAssertNil(store.selectedTask); XCTAssertNil(store.taskEditorOperationIdentity)
        XCTAssertFalse(store.isTaskEditorPresented); XCTAssertEqual(api.editorBoardReads, 0)
        XCTAssertNil(api.stepsWorkspaceId)
    }

    func testVerifiedDifferentWorkspaceScheduleOpenUsesExactOwnerDespiteCurrentWorkspaceLock() async {
        let api = CrossWorkspaceTaskMockAPI(), store = hostedEditorStore(api)
        store.workspaceAccessState = .subscriptionRequired(message: "Current workspace unavailable")
        let fresh = task(id: 42, boardId: 7, workspaceId: 9, workspaceName: "Client", columnName: "Ready")
        let selectedBoard = store.selectedBoardId, page = store.requestedAppPage
        await store.openVerifiedAgendaTask(fresh, workspaceId: 9,
            expectedAccountGeneration: store.accountSessionGeneration, expectedOpenID: store.taskEditorOperationIdentity)
        XCTAssertEqual(store.selectedTask?.id, 42); XCTAssertEqual(store.selectedTaskWorkspaceId, 9)
        XCTAssertTrue(store.isTaskEditorPresented); XCTAssertEqual(api.stepsWorkspaceId, 9)
        XCTAssertNil(store.selectedTaskWorkspaceData?.errorMessage)
        XCTAssertEqual(store.selectedWorkspaceId, 5); XCTAssertEqual(store.selectedBoardId, selectedBoard)
        XCTAssertEqual(store.requestedAppPage, page); XCTAssertTrue(store.isWorkspaceAccessLocked)
        XCTAssertEqual(api.fullBoardLoads + api.fullColumnLoads + api.fullTaskLoads + api.fullListLoads + api.fullTagLoads, 0)
    }

    func testLocalCurrentEditorKeepsLegacyCatalogRouting() async {
        let api = CrossWorkspaceTaskMockAPI()
        var configuration = isolatedWorkspaceConfiguration; configuration.authMode = .localDevelopment
        let store = WorkspaceStore(configuration: configuration)
        store.api = api; store.isSignedIn = true; store.selectedWorkspaceId = 5
        let cached = board(id: 1, workspaceId: 5, name: "Local board")
        store.boards = [cached]
        await store.openTask(task(id: 42, boardId: 1, workspaceId: 5, workspaceName: "Personal"))
        XCTAssertFalse(store.usesBoundedEditorCatalogs)
        XCTAssertEqual(store.editorBoards, [cached])
        XCTAssertEqual(api.editorBoardReads, 0)
        let awaitedResult2 = await store.retryTaskEditorWorkspaceMetadata()
        XCTAssertFalse(awaitedResult2)
    }

    func testHostedNewTaskHasIndependentOpenIdentityAndHeldCatalogCannotReopenClosedEditor() async {
        let api = CrossWorkspaceTaskMockAPI(), store = hostedEditorStore(api)
        let gate = SuspendedWorkspaceLoadGate(); api.editorBoardGate = gate
        store.startTask(boardId: 1, columnName: "Open")
        await waitForTaskCreation(store)
        let openID = store.taskEditorOperationIdentity
        XCTAssertNotNil(openID)
        XCTAssertTrue(store.usesBoundedEditorCatalogs)
        await gate.waitUntilEntered()
        store.closeTaskEditor()
        await gate.resume()
        XCTAssertNil(store.taskEditorOperationIdentity)
        XCTAssertNil(store.selectedTask)
        XCTAssertEqual(api.fullBoardLoads + api.fullColumnLoads + api.fullTaskLoads + api.fullListLoads, 0)
    }

    private func waitForTaskCreation(_ store: WorkspaceStore) async {
        let deadline = ContinuousClock.now.advanced(by: .seconds(2))
        while store.isPreparingTaskCreation && ContinuousClock.now < deadline {
            await Task.yield()
        }
        XCTAssertFalse(store.isPreparingTaskCreation, "Owned task creation did not finish")
    }

    func testHostedStartupSkipsConfiguredColumnAndTaskFanoutForThousandBoards() async throws {
        let api = CrossWorkspaceTaskMockAPI()
        let store = hostedEditorStore(api)
        api.discoveryEnabled = true
        store.selectedBoardId = 800
        store.workspaceBootstrapState = .ready
        try await store.loadWorkspace()
        XCTAssertTrue(store.boards.isEmpty)
        XCTAssertEqual(store.hostedBoardCount, 1000)
        XCTAssertEqual(store.selectedBoardId, 800)
        XCTAssertEqual(api.fullColumnLoads, 0)
        XCTAssertTrue(store.columnsByBoard.isEmpty)
        XCTAssertEqual(api.fullBoardLoads, 0)
        XCTAssertEqual(api.fullWorkspaceLoads, 0)
        XCTAssertEqual(api.fullTaskLoads, 0)
        XCTAssertEqual(api.widgetProfileQueries.count, 1)
    }

    func testHostedStartupUsesFreshActiveSwitcherDetailsAndAnExplicitRefreshStillReauthorizes() async throws {
        let api = CrossWorkspaceTaskMockAPI()
        let store = hostedEditorStore(api)
        let board = StepStoreReadGate()
        api.bootstrapBoardGate = board
        let load = Task { try await store.loadWorkspace(refreshWidget: false) }
        try await board.waitUntilEntered()
        // Change the role after the size-one bootstrap proof, before the switcher is populated.
        api.discoveryRoles[5] = "Contributor"
        await board.resume()
        try await load.value
        XCTAssertEqual(api.discoveryWorkspacePages.map(\.pageSize), [1, 50])
        XCTAssertTrue(api.discoveryWorkspacePointIDs.isEmpty)
        XCTAssertEqual(store.selectedWorkspace?.id, 5)
        XCTAssertEqual(store.selectedWorkspace?.role, "Contributor")
        XCTAssertEqual(store.selectedWorkspace?.description, "Complete raw description")
        XCTAssertEqual(store.workspaceDiscovery.items.map(\.id), [5, 9])

        api.discoveryPointError = .requestFailed(403, "Denied")
        await store.loadWorkspaceDiscovery(query: "", archive: .active)
        XCTAssertEqual(api.discoveryWorkspacePointIDs, [5])
        XCTAssertTrue(store.workspaceDiscovery.hasLostAuthority)
        XCTAssertNil(store.selectedWorkspace)
    }

    func testHostedStartupResolvesThousandWorkspaceAndBoardScalarsWithoutCompleteCatalogs() async throws {
        let api = CrossWorkspaceTaskMockAPI()
        let store = hostedEditorStore(api)
        api.discoveryEnabled = true
        api.discoveryRoles[900] = "Contributor"
        api.discoveryBoardArchivedIDs = [800]
        store.selectedWorkspaceId = 900
        store.selectedBoardId = 800
        store.workspaceBootstrapState = .ready
        try await store.loadWorkspace()
        XCTAssertEqual(store.selectedWorkspace?.id, 900)
        XCTAssertEqual(store.selectedWorkspace?.role, "Contributor")
        XCTAssertEqual(store.selectedWorkspace?.description, "Complete raw description")
        XCTAssertEqual(store.selectedBoard?.id, 800)
        XCTAssertNotNil(store.selectedBoard?.archivedAt)
        XCTAssertEqual(store.selectedBoard?.notes, "Full canonical notes")
        XCTAssertEqual(store.hostedBoardCount, 1000)
        XCTAssertTrue(store.workspaces.isEmpty)
        XCTAssertTrue(store.workspaceCatalog.isEmpty)
        XCTAssertTrue(store.boards.isEmpty)
        XCTAssertEqual(store.workspaceDiscovery.items.count, 50)
        XCTAssertFalse(store.workspaceDiscovery.items.contains { $0.id == 900 })
        XCTAssertEqual(api.discoveryWorkspacePointIDs, [900, 900], "An off-page selection needs its own current proof")
        XCTAssertEqual(api.fullWorkspaceLoads + api.fullBoardLoads + api.fullColumnLoads, 0)
        XCTAssertEqual(api.fullTaskLoads, 0)
        XCTAssertTrue(store.tasks.isEmpty)
        XCTAssertEqual(api.widgetProfileQueries.count, 1)
        XCTAssertTrue(store.hasCompletedInitialAccessCheck)
        XCTAssertFalse(store.shouldShowWorkspaceLoading)
    }

    func testHostedMissingSelectedWorkspaceAndBoardUseFreshUnfilteredAuthorityBeforeFallback() async throws {
        let api = CrossWorkspaceTaskMockAPI()
        let store = hostedEditorStore(api)
        api.discoveryEnabled = true
        api.discoveryDeletedIDs = [900]
        api.discoveryBoardDeletedIDs = [800]
        store.selectedWorkspaceId = 900
        store.selectedBoardId = 800
        try await store.loadWorkspace()
        XCTAssertEqual(store.selectedWorkspaceId, 1)
        XCTAssertEqual(store.selectedWorkspace?.id, 1)
        XCTAssertEqual(store.selectedBoardId, 1)
        XCTAssertEqual(store.selectedBoard?.workspaceId, 1)
        XCTAssertEqual(api.discoveryWorkspacePages.filter { $0.pageSize == 1 }.count, 2)
        XCTAssertEqual(api.discoveryBoardPages.filter { $0.pageSize == 1 }.count, 2)
        XCTAssertEqual(api.fullWorkspaceLoads + api.fullBoardLoads, 0)
        XCTAssertEqual(api.discoveryWorkspaceSaves, 0)
    }

    func testHostedArchivedWorkspaceFallsBackButArchivedBoardRemainsAnAuthorizedSelection() async throws {
        let api = CrossWorkspaceTaskMockAPI()
        let store = hostedEditorStore(api)
        api.discoveryEnabled = true
        api.discoveryArchivedIDs = [900]
        api.discoveryBoardArchivedIDs = [800]
        store.selectedWorkspaceId = 900
        store.selectedBoardId = 800
        try await store.loadWorkspace()
        XCTAssertEqual(store.selectedWorkspaceId, 1)
        XCTAssertEqual(store.selectedBoardId, 800)
        XCTAssertNotNil(store.selectedBoard?.archivedAt)
        XCTAssertTrue(api.discoveryBoardPages.allSatisfy { $0.pageSize <= 50 })
        XCTAssertEqual(store.hostedBoardCount, 1000)
        XCTAssertEqual(api.discoveryWorkspaceSaves, 0)
    }

    func testHostedMissingWorkspaceWithUnconfirmedFallbackProofPreservesSelectionAndDraft() async throws {
        let api = CrossWorkspaceTaskMockAPI()
        let store = hostedEditorStore(api)
        api.discoveryEnabled = true
        api.discoveryDeletedIDs = [900]
        store.selectedWorkspaceId = 900
        let draft = task(id: 43, boardId: 1, workspaceId: 900, workspaceName: "Raw", columnName: "Raw category")
        store.selectedTask = draft
        let gate = DiscoveryStoreGate()
        api.discoveryPointGate = gate
        let load = Task { try await store.loadWorkspace() }
        guard await enteredDiscovery(gate) else { gate.release(); load.cancel(); return }
        api.bootstrapWorkspaceError = APIError.requestFailed(503, "Proof unavailable")
        api.discoveryPointGate = nil
        gate.release()
        do { try await load.value; XCTFail("Unconfirmed proof was accepted") }
        catch { XCTAssertEqual((error as? APIError)?.statusCode, 503) }
        XCTAssertEqual(store.selectedWorkspaceId, 900)
        XCTAssertEqual(store.selectedTask, draft)
        XCTAssertEqual(api.discoveryWorkspaceSaves, 0)
        XCTAssertEqual(api.fullWorkspaceLoads + api.fullBoardLoads, 0)
    }

    func testHostedHeldWorkspacePageRejectsNewApiAuthAndSelectionBeforePublishingScalars() async throws {
        for replacement in 0..<3 {
            let api = CrossWorkspaceTaskMockAPI()
            let store = hostedEditorStore(api)
            api.discoveryEnabled = true
            let gate = StepStoreReadGate()
            api.bootstrapWorkspaceGate = gate
            let load = Task { try await store.loadWorkspace() }
            try await gate.waitUntilEntered()
            if replacement == 0 { store.api = CrossWorkspaceTaskMockAPI() }
            if replacement == 1 { store.authService = MutableAuthService(isAuthenticated: true) }
            if replacement == 2 { store.selectedWorkspaceId = 900 }
            let expectedID = store.selectedWorkspaceId
            await gate.resume()
            do { try await load.value; XCTFail("Obsolete workspace read was accepted") }
            catch { XCTAssertTrue(error is CancellationError) }
            XCTAssertEqual(store.selectedWorkspaceId, expectedID)
            XCTAssertTrue(api.discoveryBoardPages.isEmpty)
            XCTAssertEqual(api.fullWorkspaceLoads + api.fullBoardLoads + api.fullTaskLoads, 0)
        }
    }

    func testHostedHeldBoardDefaultReadCannotOverwriteNewSelectedBoardOrDispatchTasks() async throws {
        let api = CrossWorkspaceTaskMockAPI()
        let store = hostedEditorStore(api)
        api.discoveryEnabled = true
        let gate = StepStoreReadGate()
        api.bootstrapBoardGate = gate
        let load = Task { try await store.loadWorkspace() }
        try await gate.waitUntilEntered()
        store.selectedBoardId = 800
        await gate.resume()
        do { try await load.value; XCTFail("Obsolete board selection was accepted") }
        catch { XCTAssertTrue(error is CancellationError) }
        XCTAssertEqual(store.selectedBoardId, 800)
        XCTAssertEqual(api.fullTaskLoads, 0)
        XCTAssertEqual(api.fullBoardLoads, 0)
    }

    func testHostedEmptyWorkspaceCreatesOnceAndNeverTreatsBoundedRowsAsCompleteArrays() async throws {
        let api = CrossWorkspaceTaskMockAPI()
        let store = hostedEditorStore(api)
        api.discoveryEnabled = true
        api.discoveryWorkspaceIDs = []
        api.discoveryBoardIDs = []
        store.selectedWorkspaceId = 0
        store.selectedBoardId = 0
        XCTAssertFalse(store.canOfferFirstBoard)
        try await store.loadWorkspace()
        XCTAssertEqual(store.selectedWorkspaceId, 1001)
        XCTAssertEqual(store.selectedWorkspace?.name, "My Workspace")
        XCTAssertNil(store.selectedBoard)
        XCTAssertEqual(store.hostedBoardCount, 0)
        XCTAssertTrue(store.canOfferFirstBoard)
        let route = BoardEditorRoute.create(in: store)
        XCTAssertEqual(route.workspace, 1001)
        XCTAssertEqual(route.board.id, 0)
        store.isLoading = true
        XCTAssertFalse(store.canOfferFirstBoard)
        store.isLoading = false
        XCTAssertFalse(store.canStartTask)
        XCTAssertTrue(store.hasCompletedInitialAccessCheck)
        try await store.loadWorkspace()
        XCTAssertEqual(api.defaultWorkspaceEnsures, 1)
        XCTAssertEqual(api.discoveryWorkspaceSaves, 0)
        XCTAssertEqual(api.fullWorkspaceLoads + api.fullBoardLoads, 0)
        XCTAssertTrue(store.workspaces.isEmpty)
        XCTAssertTrue(store.boards.isEmpty)
        api.discoveryBoardIDs = [9]
        await store.loadBoardDiscovery(query: "")
        XCTAssertEqual(store.boardDiscovery.items.first?.id, 9)
        XCTAssertFalse(store.canOfferFirstBoard)
    }

    private func onboardingFixture() -> (WorkspaceStore, CrossWorkspaceTaskMockAPI) {
        let api = CrossWorkspaceTaskMockAPI()
        let store = hostedEditorStore(api)
        store.configuration.billing.isEnabled = false
        store.selectedWorkspaceId = 0
        store.selectedBoardId = 0
        store.workspaces = []
        store.boards = []
        api.discoveryEnabled = true
        api.discoveryWorkspaceIDs = []
        api.discoveryBoardIDs = []
        return (store, api)
    }

    private func ensureFailure(status: Int = 503, code: String = "billing_cache_authority_unavailable",
        retryAfter: String? = nil) -> DefaultWorkspaceFailure {
        DefaultWorkspaceFailure(statusCode: status, code: code, retryAfter: retryAfter,
            underlying: .requestFailed(status, "Workspace setup is temporarily unavailable."))
    }

    func testHostedEnsureRetriesExact503OnceAndSelectsServerID() async throws {
        let (store, api) = onboardingFixture()
        api.defaultWorkspaceID = 732
        api.defaultWorkspaceFailures = [ensureFailure(retryAfter: "2")]
        var delays: [TimeInterval] = []
        store.workspaceEnsureDelay = { delays.append($0) }
        try await store.loadWorkspace()
        XCTAssertEqual(delays, [2])
        XCTAssertEqual(api.defaultWorkspaceEnsures, 2)
        XCTAssertEqual(store.selectedWorkspaceId, 732)
        XCTAssertEqual(api.discoveryWorkspaceSaves, 0)
        XCTAssertTrue(api.savedBoardIDs.isEmpty)
    }

    func testHostedEnsureTwo503sLeaveRecoverableBootstrapAndManualRetrySucceeds() async {
        let (store, api) = onboardingFixture()
        api.defaultWorkspaceFailures = [ensureFailure(), ensureFailure()]
        var delays: [TimeInterval] = []
        store.workspaceEnsureDelay = { delays.append($0) }
        await store.retryWorkspaceBootstrap()
        guard case .failed(let message) = store.workspaceBootstrapState else {
            return XCTFail("Onboarding must expose its existing Try Again state")
        }
        XCTAssertFalse(message.isEmpty)
        XCTAssertEqual(store.selectedWorkspaceId, 0)
        XCTAssertEqual(api.defaultWorkspaceEnsures, 2)
        XCTAssertEqual(delays, [1])
        XCTAssertFalse(store.discoveryWriteNeedsRefresh(kind: .workspace, id: 0, account: store.accountSessionGeneration))
        await store.retryWorkspaceBootstrap()
        XCTAssertEqual(store.workspaceBootstrapState, .ready)
        XCTAssertEqual(store.selectedWorkspaceId, 1001)
        XCTAssertEqual(api.defaultWorkspaceEnsures, 3)
        XCTAssertEqual(api.discoveryWorkspaceSaves, 0)
    }

    func testHostedEnsureNeverAutomaticallyRetriesDenialsUnrelated503OrLongWait() async {
        for failure in [ensureFailure(status: 402), ensureFailure(status: 403), ensureFailure(status: 429),
            ensureFailure(code: "other_unavailable"), ensureFailure(retryAfter: "60"), ensureFailure(retryAfter: "invalid")] {
            let (store, api) = onboardingFixture()
            api.defaultWorkspaceFailures = [failure]
            store.workspaceEnsureDelay = { _ in XCTFail("No automatic delay/retry permitted") }
            await store.retryWorkspaceBootstrap()
            guard case .failed = store.workspaceBootstrapState else { XCTFail("Expected retryable failure"); continue }
            XCTAssertEqual(api.defaultWorkspaceEnsures, 1)
            XCTAssertEqual(api.discoveryWorkspaceSaves, 0)
            XCTAssertEqual(store.selectedWorkspaceId, 0)
        }
    }

    func testHostedEnsureDroppedResponseAfterCommitIsRecoveredByFreshDiscovery() async {
        let (store, api) = onboardingFixture()
        api.defaultWorkspaceCommitsBeforeFailure = true
        api.defaultWorkspaceFailures = [URLError(.networkConnectionLost)]
        await store.retryWorkspaceBootstrap()
        guard case .failed = store.workspaceBootstrapState else { return XCTFail("Expected manual retry") }
        XCTAssertEqual(store.selectedWorkspaceId, 0)
        XCTAssertEqual(api.defaultWorkspaceEnsures, 1)
        await store.retryWorkspaceBootstrap()
        XCTAssertEqual(store.workspaceBootstrapState, .ready)
        XCTAssertEqual(store.selectedWorkspaceId, 1001)
        XCTAssertEqual(api.defaultWorkspaceEnsures, 1, "Fresh discovery finds the committed workspace")
        XCTAssertEqual(api.discoveryWorkspaceSaves, 0)
    }

    func testHostedExistingWorkspaceDoesNotCallEnsureOrGenericCreate() async throws {
        let (store, api) = onboardingFixture()
        api.discoveryWorkspaceIDs = [801]
        try await store.loadWorkspace()
        XCTAssertEqual(store.selectedWorkspaceId, 801)
        XCTAssertEqual(api.defaultWorkspaceEnsures, 0)
        XCTAssertEqual(api.discoveryWorkspaceSaves, 0)
    }

    func testDefaultWorkspaceLimitAllowsRecoveryWithoutCreatingAnExistingWorkspace() async throws {
        let (store, api) = onboardingFixture()
        api.defaultWorkspaceFailures = [DefaultWorkspaceFailure(statusCode: 402, code: nil, retryAfter: nil,
            underlying: .requestFailed(402, "", rawBody: #"{"feature":"max_workspaces","billingState":"limited"}"#))]
        await store.retryWorkspaceBootstrap()
        let denied = await store.retryHostedWorkspaceAccess(billingIsEnabled: true,
            force: true, retryWorkspaceLimit: true) { .notAllowed }
        XCTAssertFalse(denied)
        do { try await store.loadWorkspace(); XCTFail("A passive load must not retry a denied create") }
        catch { XCTAssertEqual((error as? APIError)?.statusCode, 402) }
        XCTAssertEqual(api.defaultWorkspaceEnsures, 1)
        api.discoveryWorkspaceIDs = [803] // Created elsewhere in the meantime.
        let recovered = await store.retryHostedWorkspaceAccess(billingIsEnabled: true,
            force: true, retryWorkspaceLimit: true) { .allowed(revision: 2) }
        XCTAssertTrue(recovered)
        XCTAssertEqual(store.selectedWorkspaceId, 803)
        XCTAssertEqual(api.defaultWorkspaceEnsures, 1)
        XCTAssertEqual(api.discoveryWorkspaceSaves, 0)
    }

    func testWorkspaceLimitRetryCannotCrossAnAccountSwitchDuringBillingRead() async throws {
        let (store, api) = onboardingFixture()
        api.defaultWorkspaceFailures = [DefaultWorkspaceFailure(statusCode: 402, code: nil, retryAfter: nil,
            underlying: .requestFailed(402, "", rawBody: #"{"feature":"max_workspaces","billingState":"limited"}"#))]
        await store.retryWorkspaceBootstrap()
        let stale = await store.retryHostedWorkspaceAccess(billingIsEnabled: true,
            force: true, retryWorkspaceLimit: true) {
                store.authService = MutableAuthService(isAuthenticated: true)
                return .allowed(revision: 2)
            }
        XCTAssertFalse(stale)
        XCTAssertEqual(api.defaultWorkspaceEnsures, 1)
        try await store.loadWorkspace()
        XCTAssertEqual(api.defaultWorkspaceEnsures, 2)
        XCTAssertEqual(store.selectedWorkspaceId, 1001)
    }

    func testStartupAccessStartsDiscoveryBeforeOverviewAndChecksAgainBeforeDefaultCreation() async {
        for revoke in [true, false] {
            let (store, api) = onboardingFixture()
            store.configuration.billing.isEnabled = true
            store.configuration.billing.mode = .appleBackend
            let discoveryGate = DiscoveryStoreGate(), overviewGate = DiscoveryStoreGate()
            api.discoveryPageGate = discoveryGate
            let allowed = koraBillingOverview(aiAllowed: false)
            let billing = BillingStore(configuration: store.configuration, api: api,
                billingOverviewLoader: { _ in
                    await overviewGate.wait()
                    return allowed
                },
                startupAccessLoader: { BillingStartupAccess(workspaceAccess: true, billingEnabled: true) })
            await billing.resolveStartupAccess()
            guard await enteredDiscovery(overviewGate) else { overviewGate.release(); return }
            let load = Task { await store.revalidateStartupWorkspaceAccess(using: billing) }
            guard await enteredDiscovery(discoveryGate) else {
                overviewGate.release()
                discoveryGate.release()
                load.cancel()
                return
            }
            XCTAssertEqual(billing.overviewState, .refreshing)
            XCTAssertNil(billing.overview)
            XCTAssertEqual(api.defaultWorkspaceEnsures, 0)
            var result = allowed
            result.entitlements?.features["workspace_access"] = .bool(!revoke)
            billing.apply(overview: result)
            overviewGate.release()
            discoveryGate.release()
            let success = await load.value
            XCTAssertEqual(success, !revoke)
            XCTAssertEqual(api.defaultWorkspaceEnsures, revoke ? 0 : 1)
            XCTAssertEqual(store.selectedWorkspaceId, revoke ? 0 : 1001)
            XCTAssertEqual(api.discoveryWorkspaceSaves, 0)
            XCTAssertEqual(store.hasCompletedHostedWorkspaceRevalidation(for: billing.workspaceAccessRefreshRevision), !revoke)
        }
    }

    func testResumedEmptyDiscoveryRechecksBillingBeforeEnsuringDefault() async {
        await verifyResumedEmptyDiscovery(revoke: true)
    }

    func testSecondInterruptionLeavesRetryInsteadOfCheckingForever() async {
        await verifyResumedEmptyDiscovery(revoke: false)
    }

    private func verifyResumedEmptyDiscovery(revoke: Bool) async {
        let (store, api) = onboardingFixture()
        store.configuration.billing.isEnabled = true
        store.configuration.billing.mode = .appleBackend
        let initial = DiscoveryStoreGate(), resumed = DiscoveryStoreGate()
        let background = DiscoveryStoreGate(), forced = DiscoveryStoreGate(), repeated = DiscoveryStoreGate()
        defer {
            initial.release()
            resumed.release()
            background.release()
            forced.release()
            repeated.release()
        }
        api.discoveryPageGate = initial
        let allowed = koraBillingOverview(aiAllowed: false)
        let billing = BillingStore(configuration: store.configuration, api: api,
            billingOverviewLoader: { force in
                if !force {
                    await background.wait()
                } else if await forced.entered {
                    await repeated.wait()
                } else {
                    await forced.wait()
                }
                return allowed
            },
            startupAccessLoader: { BillingStartupAccess(workspaceAccess: true, billingEnabled: true) })
        await billing.resolveStartupAccess()
        guard await enteredDiscovery(background) else { return }
        let revision = billing.workspaceAccessRefreshRevision
        let load = Task { await store.revalidateStartupWorkspaceAccess(using: billing) }
        defer { load.cancel() }
        guard await enteredDiscovery(initial) else { return }
        background.release()
        let confirmed = await billing.refreshOverview(forceRefresh: false)
        XCTAssertTrue(confirmed)
        XCTAssertEqual(billing.workspaceAccessRefreshRevision, revision)

        // Interrupt the first read with a forced check, then reconfirm the same grant.
        let refresh = Task { await billing.refreshOverview(forceRefresh: true) }
        guard await enteredDiscovery(forced) else { return }
        XCTAssertTrue(billing.isRecheckingPreviouslyAllowedWorkspace)
        api.discoveryPageGate = resumed
        initial.release()
        for _ in 0..<2_000 {
            if store.hostedWorkspaceValidationRevision == nil { break }
            await Task.yield()
        }
        XCTAssertNil(store.hostedWorkspaceValidationRevision)
        forced.release()
        let refreshed = await refresh.value
        XCTAssertTrue(refreshed)
        guard await enteredDiscovery(resumed) else { return }
        XCTAssertEqual(api.defaultWorkspaceEnsures, 0)

        if !revoke {
            let again = Task { await billing.refreshOverview(forceRefresh: true) }
            guard await enteredDiscovery(repeated) else { return }
            resumed.release()
            let interrupted = await load.value
            XCTAssertFalse(interrupted)
            XCTAssertEqual(api.defaultWorkspaceEnsures, 0)
            repeated.release()
            let verified = await again.value
            XCTAssertTrue(verified)
            guard case .failed = store.hostedWorkspaceRevalidationState(for: revision, billingIsEnabled: true)
            else { return XCTFail("Interrupted discovery needs a retry action") }
            let retried = await store.revalidateHostedWorkspaceAccess(for: revision, force: true)
            XCTAssertTrue(retried)
            XCTAssertEqual(api.defaultWorkspaceEnsures, 1)
            return
        }

        var denied = allowed
        denied.entitlements?.features["workspace_access"] = .bool(false)
        billing.apply(overview: denied)
        resumed.release()
        let success = await load.value
        XCTAssertFalse(success)
        XCTAssertEqual(api.defaultWorkspaceEnsures, 0)
        XCTAssertEqual(store.selectedWorkspaceId, 0)
        XCTAssertFalse(store.hasCompletedHostedWorkspaceRevalidation(for: revision))
    }

    func testHostedConcurrentOnboardingCoalescesDiscoveryAndEnsure() async throws {
        let (store, api) = onboardingFixture()
        let gate = DiscoveryStoreGate()
        api.defaultWorkspaceGate = gate
        let first = Task { try await store.loadWorkspace() }
        guard await enteredDiscovery(gate) else { first.cancel(); return }
        let second = Task { try await store.loadWorkspace() }
        for _ in 0..<20 { await Task.yield() }
        XCTAssertEqual(api.defaultWorkspaceEnsures, 1)
        gate.release()
        try await first.value
        try await second.value
        XCTAssertEqual(api.defaultWorkspaceEnsures, 1)
        XCTAssertEqual(api.discoveryWorkspacePages.filter { $0.pageSize == 1 }.count, 1)
        XCTAssertEqual(api.discoveryWorkspaceSaves, 0)
        XCTAssertEqual(store.selectedWorkspaceId, 1001)
    }

    func testHostedEnsureDelayRejectsCancellationAndChangedOwnerBeforeSecondSend() async throws {
        for change in 0..<7 {
            let (store, api) = onboardingFixture()
            api.defaultWorkspaceFailures = [ensureFailure()]
            let gate = DiscoveryStoreGate()
            store.workspaceEnsureDelay = { _ in await gate.wait() }
            let load = Task { try await store.loadWorkspace() }
            guard await enteredDiscovery(gate) else { load.cancel(); return }
            switch change {
            case 0: load.cancel()
            case 1: await store.authService.signOut()
            case 2: store.authService = MutableAuthService(isAuthenticated: true)
            case 3: store.api = CrossWorkspaceTaskMockAPI()
            case 4: store.selectedWorkspaceId = 900
            case 5:
                api.discoveryWorkspaceIDs = [901]
                let refreshed = await store.refresh()
                XCTAssertTrue(refreshed)
            default:
                (store.authService as? MutableAuthService)?.currentUser = KanbanAuthUser(id: 99,
                    displayName: "Other", email: "other@example.test", billingEmail: nil,
                    billingDisplayName: nil, billingEmailUpdatedAt: nil, identities: [])
            }
            let expectedID = store.selectedWorkspaceId
            gate.release()
            do { try await load.value; XCTFail("Retired operation succeeded") }
            catch { XCTAssertTrue(error is CancellationError) }
            XCTAssertEqual(api.defaultWorkspaceEnsures, 1)
            XCTAssertEqual(api.discoveryWorkspaceSaves, 0)
            XCTAssertEqual(store.selectedWorkspaceId, expectedID)
        }
    }

    func testHostedEnsureReceiptCannotApplyAfterOwnerOrSelectionChanges() async {
        for change in 0..<4 {
            let (store, api) = onboardingFixture()
            let gate = DiscoveryStoreGate()
            api.defaultWorkspaceGate = gate
            let load = Task { try await store.loadWorkspace() }
            guard await enteredDiscovery(gate) else { load.cancel(); return }
            switch change {
            case 0: load.cancel()
            case 1: await store.authService.signOut()
            case 2: store.api = CrossWorkspaceTaskMockAPI()
            default: store.selectedWorkspaceId = 900
            }
            let expectedID = store.selectedWorkspaceId
            gate.release()
            do { try await load.value; XCTFail("Stale result applied") }
            catch { XCTAssertTrue(error is CancellationError) }
            XCTAssertEqual(store.selectedWorkspaceId, expectedID)
            XCTAssertEqual(api.defaultWorkspaceEnsures, 1)
            XCTAssertEqual(api.discoveryWorkspaceSaves, 0)
        }
    }

    func testHostedIncompleteOrInconsistentEmptyDiscoveryNeverEnsures() async {
        let pages: [DiscoveryPage<DiscoveryWorkspace>] = [
            .init(items: [], nextCursor: "next", collectionVersion: "v1", totalCount: 0,
                counts: .init(activeCount: 0, archivedCount: 0), isAnchoredWindow: false),
            .init(items: [], nextCursor: nil, collectionVersion: "v1", totalCount: nil,
                counts: .init(activeCount: 0, archivedCount: 0), isAnchoredWindow: false),
            .init(items: [], nextCursor: nil, collectionVersion: "v1", totalCount: 1,
                counts: .init(activeCount: 1, archivedCount: 0), isAnchoredWindow: false),
            .init(items: [], nextCursor: nil, collectionVersion: "v1", totalCount: 0,
                counts: .init(activeCount: 1, archivedCount: 0), isAnchoredWindow: false),
            .init(items: [], nextCursor: nil, collectionVersion: "v1", totalCount: 0,
                counts: .init(activeCount: 0, archivedCount: 0), isAnchoredWindow: true),
            .init(items: [], nextCursor: nil, collectionVersion: "", totalCount: 0,
                counts: .init(activeCount: 0, archivedCount: 0), isAnchoredWindow: false),
            .init(items: [], nextCursor: nil, collectionVersion: "v1", totalCount: 0, counts: nil, isAnchoredWindow: false)
        ]
        for page in pages {
            let (store, api) = onboardingFixture()
            api.bootstrapPageOverride = page
            do { try await store.loadWorkspace(); XCTFail("Unproven absence accepted") } catch {}
            XCTAssertEqual(api.defaultWorkspaceEnsures, 0)
            XCTAssertEqual(api.discoveryWorkspaceSaves, 0)
            XCTAssertEqual(store.selectedWorkspaceId, 0)
        }
    }

    func testHostedFilteredCatalogDoesNotSupplyBootstrapAbsenceProof() async throws {
        let (store, api) = onboardingFixture()
        api.discoveryWorkspaceIDs = [801]
        api.emptyWorkspaceSearchResults = true
        await store.loadWorkspaceDiscovery(query: "no matching workspace", archive: .active)
        XCTAssertTrue(store.workspaceDiscovery.items.isEmpty)
        api.discoveryWorkspacePages.removeAll()
        api.discoveryQueries.removeAll()
        try await store.loadWorkspace()
        XCTAssertEqual(api.discoveryWorkspacePages.first?.pageSize, 1)
        XCTAssertEqual(api.discoveryQueries.first, "")
        XCTAssertEqual(store.selectedWorkspaceId, 801)
        XCTAssertEqual(api.defaultWorkspaceEnsures, 0)
        XCTAssertEqual(api.discoveryWorkspaceSaves, 0)
    }

    func testHostedFailedDiscoveryNeverEnsures() async {
        let (store, api) = onboardingFixture()
        api.bootstrapWorkspaceError = APIError.requestFailed(503, "Discovery unavailable")
        await store.retryWorkspaceBootstrap()
        XCTAssertEqual(api.defaultWorkspaceEnsures, 0)
        XCTAssertEqual(api.discoveryWorkspaceSaves, 0)
        XCTAssertEqual(store.selectedWorkspaceId, 0)
    }

    func testHostedLifecycleCreateWhenEmptyFalseDoesNotEnsure() async throws {
        let (store, api) = onboardingFixture()
        api.discoveryWorkspaceIDs = [801]
        try await store.loadWorkspace()
        try await store.archiveWorkspace(workspace(id: 801, name: "Disposable"))
        XCTAssertEqual(store.selectedWorkspaceId, 0)
        XCTAssertEqual(api.defaultWorkspaceEnsures, 0)
        XCTAssertEqual(api.discoveryWorkspaceSaves, 0)
    }

    func testHostedUnknownDefaultWorkspaceResponseAllowsManualRetryWithoutGenericLatch() async throws {
        for failure in [APIError.requestFailed(503, "Unknown write") as Error, CancellationError()] {
            let api = CrossWorkspaceTaskMockAPI()
            let store = hostedEditorStore(api)
            api.discoveryEnabled = true
            api.discoveryWorkspaceIDs = []
            api.defaultWorkspaceFailures = [failure]
            let draft = task(id: 43, boardId: 1, workspaceId: 5, workspaceName: "Raw", columnName: "Raw category")
            store.selectedTask = draft
            do { try await store.loadWorkspace(); XCTFail("Unknown create reported ready") } catch {}
            XCTAssertFalse(store.discoveryWriteNeedsRefresh(kind: .workspace, id: 0, account: store.accountSessionGeneration))
            try await store.loadWorkspace()
            XCTAssertEqual(api.defaultWorkspaceEnsures, 2)
            XCTAssertEqual(api.discoveryWorkspaceSaves, 0)
            XCTAssertEqual(store.selectedTask, draft)
            XCTAssertEqual(api.fullWorkspaceLoads, 0)
        }
    }

    func testHostedKnownAutomaticWorkspaceReceiptSurvivesFollowupFailureWithoutSecondCreate() async throws {
        let api = CrossWorkspaceTaskMockAPI()
        let store = hostedEditorStore(api)
        api.discoveryEnabled = true
        api.discoveryWorkspaceIDs = []
        api.discoveryBoardIDs = []
        api.bootstrapBoardError = APIError.requestFailed(503, "Board read unavailable")
        store.selectedWorkspaceId = 0
        do { try await store.loadWorkspace(); XCTFail("Failed follow-up reported ready") }
        catch { XCTAssertEqual((error as? APIError)?.statusCode, 503) }
        XCTAssertEqual(store.selectedWorkspaceId, 1001)
        XCTAssertFalse(store.discoveryWriteNeedsRefresh(kind: .workspace, id: 0, account: store.accountSessionGeneration))
        api.bootstrapBoardError = nil
        try await store.loadWorkspace()
        XCTAssertEqual(api.defaultWorkspaceEnsures, 1)
        XCTAssertEqual(api.discoveryWorkspaceSaves, 0)
        XCTAssertEqual(store.selectedWorkspace?.id, 1001)
        XCTAssertEqual(api.fullWorkspaceLoads + api.fullBoardLoads, 0)
    }

    func testHostedWorkspaceLifecycleReceiptsReconcileBoundedScalarsAndKeepReplacementEditor() async throws {
        let api = CrossWorkspaceTaskMockAPI()
        let store = hostedEditorStore(api)
        api.discoveryEnabled = true
        try await store.loadWorkspace()
        let gate = DiscoveryStoreGate()
        api.discoveryLifecycleGate = gate
        let archive = Task { try await store.archiveWorkspace(workspace(id: 5, name: "Personal")) }
        guard await enteredDiscovery(gate) else { archive.cancel(); return }
        await store.openTask(task(id: 43, boardId: 1, workspaceId: 9, workspaceName: "Client", columnName: "Ready"))
        let open = store.taskEditorOperationIdentity
        gate.release()
        try await archive.value
        XCTAssertEqual(api.discoveryWorkspaceArchives, 1)
        XCTAssertEqual(store.selectedWorkspaceId, 1)
        XCTAssertEqual(store.selectedTask?.id, 43)
        XCTAssertEqual(store.taskEditorOperationIdentity, open)
        XCTAssertEqual(api.fullWorkspaceLoads + api.fullBoardLoads + api.fullColumnLoads, 0)
        XCTAssertTrue(store.workspaces.isEmpty)
        XCTAssertTrue(store.workspaceCatalog.isEmpty)
    }

    func testHostedBoardCountIsOwnerScopedAndRefreshDoesNotDrainBoardMetadata() async {
        let api = CrossWorkspaceTaskMockAPI()
        let store = hostedEditorStore(api)
        api.discoveryEnabled = true
        await store.loadHostedBoardCount()
        XCTAssertEqual(store.hostedBoardCount, 1000)
        XCTAssertEqual(api.discoveryBoardPages.map(\.pageSize), [1])
        await store.loadHostedBoardCount()
        XCTAssertEqual(api.discoveryBoardPages.count, 1)
        store.api = CrossWorkspaceTaskMockAPI()
        XCTAssertNil(store.hostedBoardCount)
        XCTAssertEqual(api.fullBoardLoads, 0)
    }

    func testHostedBoardCountRetryRecoversIndependentCountWithoutRestoringDeniedCatalogOrWrites() async {
        let api = CrossWorkspaceTaskMockAPI()
        let store = hostedEditorStore(api)
        api.discoveryEnabled = true
        store.selectedBoardId = 1
        await store.loadBoardDiscovery(query: "")
        XCTAssertFalse(store.boardDiscovery.items.isEmpty)
        XCTAssertFalse(store.boardDiscovery.hasLostAuthority)
        XCTAssertEqual(store.selectedBoard?.id, 1)
        api.bootstrapBoardError = APIError.requestFailed(403, "Board count denied")
        await store.loadHostedBoardCount()
        XCTAssertNil(store.hostedBoardCount)
        XCTAssertTrue(store.boardDiscovery.hasLostAuthority)
        XCTAssertTrue(store.boardDiscovery.items.isEmpty)
        XCTAssertNil(store.selectedBoard)
        XCTAssertFalse(store.canStartTask)

        api.bootstrapBoardError = nil
        await store.loadHostedBoardCount()
        XCTAssertEqual(store.hostedBoardCount, 1000)
        XCTAssertTrue(store.boardDiscovery.hasLostAuthority)
        XCTAssertTrue(store.boardDiscovery.items.isEmpty)
        XCTAssertNil(store.selectedBoard)
        XCTAssertFalse(store.canStartTask)
        let reads = api.discoveryBoardPages.count
        await store.loadHostedBoardCount()
        XCTAssertEqual(api.discoveryBoardPages.count, reads)
        XCTAssertEqual(api.fullBoardLoads, 0)
    }

    func testHostedWidgetProfileSuppliesTwentyCanonicalLabelsAndPreservesFullCountWithoutTaskGraph() async throws {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        let json = #"{"id":1,"boardId":1,"title":"Actual metadata","category":"Ready","positionKey":7,"dueAt":"2026-06-14T12:00:00Z","priority":"high","isArchived":false,"checklistCount":25,"completedChecklistCount":17}"#
        let actual = try decoder.decode(KanbanTask.self, from: Data(json.utf8))
        XCTAssertNil(actual.boardName)
        XCTAssertNil(actual.workspaceId)
        for boardCount in [4, 1000] {
            let api = CrossWorkspaceTaskMockAPI()
            api.discoveryEnabled = true
            let writer = WorkspaceStoreRecordingWidgetWriter()
            let store = hostedEditorStore(api, widgetWriter: writer)
            store.boards = []
            store.workspaceBootstrapState = .ready
            store.hasCompletedInitialAccessCheck = true
            store.tasks = (1...1000).map { id in
                var task = actual
                task.id = id
                task.boardId = (id - 1) % boardCount + 1
                task.dueAt = actual.dueAt?.addingTimeInterval(TimeInterval(id))
                return task
            }
            var finished = actual
            finished.id = 1001
            finished.finishedAt = Date()
            var archived = actual
            archived.id = 1002
            archived.isArchived = true
            var undated = actual
            undated.id = 1003
            undated.dueAt = nil
            store.tasks += [finished, archived, undated]
            api.widgetProfileRows = store.tasks
            await store.refreshWidgetAgendaSnapshot()
            let snapshot = try XCTUnwrap(writer.snapshots.last)
            XCTAssertEqual(snapshot.state, .ready)
            XCTAssertEqual(snapshot.tasks.map(\.id), Array(1...20))
            XCTAssertEqual(snapshot.fullTaskCount, 1000)
            XCTAssertEqual(snapshot.isServerOrdered, true)
            XCTAssertEqual(snapshot.tasks.first?.checklistCount, 25)
            XCTAssertEqual(snapshot.tasks.first?.completedChecklistCount, 17)
            XCTAssertEqual(snapshot.tasks.first?.columnName, "Ready")
            XCTAssertEqual(snapshot.tasks.prefix(20).map(\.boardName), (1...20).map { Optional("Canonical \(($0 - 1) % boardCount + 1)") })
            XCTAssertTrue(api.creationBoardRequests.isEmpty)
            XCTAssertTrue(store.widgetBoardLabels.isEmpty)
            XCTAssertEqual(api.widgetProfileQueries.count, 1)
            let watch = WatchAgendaEnvelope.bounded(snapshot: snapshot,
                phoneInstallationID: UUID(), revision: 1)
            XCTAssertEqual(watch.totalTaskCount, 1000)
            XCTAssertEqual(watch.snapshot.tasks.map(\.id), Array(1...20))
            let reads = api.widgetProfileQueries.count
            store.writeCachedWidgetAgendaSnapshot()
            XCTAssertEqual(writer.snapshots.last?.tasks, snapshot.tasks)
            XCTAssertEqual(api.widgetProfileQueries.count, reads)
            XCTAssertEqual(api.fullBoardLoads + api.fullTaskLoads + api.fullWorkspaceLoads, 0)
        }
    }

    func testHostedHeldWidgetProfileCannotPublishAcrossApiAuthOrWorkspaceReplacement() async throws {
        for replacement in 0...2 {
            let api = CrossWorkspaceTaskMockAPI()
            api.discoveryEnabled = true
            let gate = DiscoveryStoreGate()
            api.widgetProfileGate = gate
            let writer = WorkspaceStoreRecordingWidgetWriter()
            let store = hostedEditorStore(api, widgetWriter: writer)
            store.boards = []
            store.workspaceBootstrapState = .ready
            store.hasCompletedInitialAccessCheck = true
            var row = task(id: 42, boardId: 1, workspaceId: 5,
                workspaceName: "Personal", columnName: "Open")
            row.dueAt = Date()
            store.tasks = [row]
            api.widgetProfileRows = [row]
            let held = Task { await store.refreshWidgetAgendaSnapshot() }
            guard await enteredDiscovery(gate) else { held.cancel(); return }
            let freshAPI = CrossWorkspaceTaskMockAPI()
            freshAPI.discoveryEnabled = true
            if replacement == 0 { store.api = freshAPI }
            if replacement == 1 { store.authService = MutableAuthService(isAuthenticated: true) }
            if replacement == 2 {
                store.selectedWorkspaceId = 9
                store.workspaces = [workspace(id: 9, name: "Client")]
                row.workspaceId = 9
                row.workspaceName = "Client"
                store.tasks = [row]
            }
            api.widgetProfileGate = nil
            freshAPI.widgetProfileRows = [row]
            api.widgetProfileRows = [row]
            await store.refreshWidgetAgendaSnapshot()
            let fresh = try XCTUnwrap(writer.snapshots.last)
            let writes = writer.snapshots.count
            api.widgetProfileError = .requestFailed(403, "Old owner denied")
            gate.release()
            await held.value
            XCTAssertEqual(writer.snapshots.count, writes)
            XCTAssertEqual(writer.snapshots.last, fresh)
            XCTAssertEqual(fresh.state, .ready)
            XCTAssertEqual(fresh.tasks.first?.boardName, "Canonical 1")
            XCTAssertEqual(fresh.tasks.first?.workspaceId, replacement == 2 ? 9 : 5)
        }
    }

    func testHostedWidgetProfileFailureDoesNotFanOutOnCachedWritesAndExplicitRefreshRecovers() async throws {
        for status in [403, 429, 503] {
            let api = CrossWorkspaceTaskMockAPI()
            api.discoveryEnabled = true
            api.widgetProfileError = .requestFailed(status, "Agenda unavailable")
            let writer = WorkspaceStoreRecordingWidgetWriter()
            let store = hostedEditorStore(api, widgetWriter: writer)
            store.boards = []
            store.workspaceBootstrapState = .ready
            store.hasCompletedInitialAccessCheck = true
            var row = task(id: 42, boardId: 1, workspaceId: 5,
                workspaceName: "Personal", columnName: "Open")
            row.dueAt = Date()
            store.tasks = [row]
            api.widgetProfileRows = [row]
            await store.refreshWidgetAgendaSnapshot()
            XCTAssertEqual(writer.snapshots.last?.state, .unavailable)
            XCTAssertTrue(writer.snapshots.last?.tasks.isEmpty == true)
            for _ in 0..<10 { store.writeCachedWidgetAgendaSnapshot() }
            XCTAssertNil(store.deferredWidgetRefresh)
            XCTAssertEqual(api.widgetProfileQueries.count, 1)
            api.widgetProfileError = nil
            await store.refreshWidgetAgendaSnapshot()
            XCTAssertEqual(api.widgetProfileQueries.count, 2)
            XCTAssertEqual(writer.snapshots.last?.tasks.first?.boardName, "Canonical 1")
            XCTAssertEqual(writer.snapshots.last?.state, .ready)
        }
    }

    func testHostedCachedWidgetWritesCoalesceMissingProfileIntoOneOwnedRefresh() async throws {
        let api = CrossWorkspaceTaskMockAPI()
        api.discoveryEnabled = true
        let gate = DiscoveryStoreGate()
        api.widgetProfileGate = gate
        let writer = WorkspaceStoreRecordingWidgetWriter()
        let store = hostedEditorStore(api, widgetWriter: writer)
        store.boards = []
        store.workspaceBootstrapState = .ready
        store.hasCompletedInitialAccessCheck = true
        var row = task(id: 42, boardId: 1, workspaceId: 5,
            workspaceName: "Personal", columnName: "Open")
        row.dueAt = Date()
        store.tasks = [row]
        api.widgetProfileRows = [row]
        for _ in 0..<20 { store.writeCachedWidgetAgendaSnapshot() }
        let flight = try XCTUnwrap(store.deferredWidgetRefresh?.task)
        guard await enteredDiscovery(gate) else { flight.cancel(); return }
        XCTAssertTrue(writer.snapshots.isEmpty)
        XCTAssertEqual(api.widgetProfileQueries.count, 1)
        for _ in 0..<20 { store.writeCachedWidgetAgendaSnapshot() }
        XCTAssertEqual(api.widgetProfileQueries.count, 1)
        gate.release()
        await flight.value
        XCTAssertNil(store.deferredWidgetRefresh)
        XCTAssertEqual(writer.snapshots.count, 1)
        XCTAssertEqual(writer.snapshots.last?.tasks.first?.boardName, "Canonical 1")
        store.writeCachedWidgetAgendaSnapshot()
        XCTAssertEqual(writer.snapshots.count, 1, "Unchanged publication must not invalidate an owned Watch detail read")
        XCTAssertEqual(api.widgetProfileQueries.count, 1)
    }

    func testHostedStartupThousandTasksUsesOneWidgetProfileAndNoCompleteTaskGraph() async throws {
        let api = CrossWorkspaceTaskMockAPI()
        let writer = WorkspaceStoreRecordingWidgetWriter()
        let store = hostedEditorStore(api, widgetWriter: writer)
        api.tasksByWorkspace[5] = (1...1000).map { id in
            var row = task(id: id, boardId: 1, workspaceId: 5, workspaceName: "Personal", columnName: "Open")
            row.startAt = Date(timeIntervalSince1970: 1_800_000_000 + Double(id))
            row.checklistCount = 1000
            row.completedChecklistCount = 600
            return row
        }
        store.workspaceBootstrapState = .ready
        try await store.loadWorkspace()
        let snapshot = try XCTUnwrap(writer.snapshots.last)
        XCTAssertTrue(store.tasks.isEmpty)
        XCTAssertEqual(api.fullTaskLoads, 0)
        XCTAssertEqual(api.widgetProfileQueries.count, 1)
        XCTAssertEqual(snapshot.tasks.map(\.id), Array(1...20))
        XCTAssertEqual(snapshot.fullTaskCount, 1000)
        XCTAssertTrue(snapshot.tasks.allSatisfy { $0.checklistItems == nil })
        XCTAssertTrue(store.hasCompletedInitialAccessCheck)
    }

    func testHostedStartupWidgetProfileWaitsForReadyAdmissionBeforeReadingFullCount() async throws {
        let api = CrossWorkspaceTaskMockAPI()
        let writer = WorkspaceStoreRecordingWidgetWriter()
        let store = hostedEditorStore(api, widgetWriter: writer)
        api.tasksByWorkspace[5] = (1...1000).map { id in
            var row = task(id: id, boardId: 1, workspaceId: 5,
                workspaceName: "Personal", columnName: "Open")
            row.startAt = Date(timeIntervalSince1970: 1_800_000_000 + Double(id))
            return row
        }

        XCTAssertEqual(store.workspaceBootstrapState, .idle)
        try await store.loadWorkspace()
        XCTAssertTrue(store.hasCompletedInitialAccessCheck)
        XCTAssertTrue(api.widgetProfileQueries.isEmpty, "Incomplete bootstrap cannot dispatch a protected agenda read")
        XCTAssertEqual(writer.snapshots.last?.state, .unavailable)
        XCTAssertTrue(writer.snapshots.last?.tasks.isEmpty == true)

        store.workspaceBootstrapState = .ready
        await store.refreshWidgetAgendaSnapshot()
        let snapshot = try XCTUnwrap(writer.snapshots.last)
        XCTAssertEqual(api.widgetProfileQueries.count, 1)
        XCTAssertEqual(snapshot.state, .ready)
        XCTAssertEqual(snapshot.tasks.map(\.id), Array(1...20))
        XCTAssertEqual(snapshot.fullTaskCount, 1000)
        XCTAssertTrue(store.tasks.isEmpty)
        XCTAssertEqual(api.fullTaskLoads, 0)
    }

    func testHostedKnownTaskReceiptPreservesEditorWithoutGrowingCompatibilityGraph() async {
        let api = CrossWorkspaceTaskMockAPI()
        let store = hostedEditorStore(api)
        let row = task(id: 42, boardId: 1, workspaceId: 5, workspaceName: "Personal", columnName: "Open")
        api.tasksByWorkspace[5] = [row]
        await store.openTask(row)
        var submitted = row
        submitted.title = "Acknowledged title"
        let accepted = await store.saveTask(submitted, steps: [])
        XCTAssertTrue(accepted)
        XCTAssertEqual(api.saveTaskCalls, 1)
        XCTAssertEqual(store.selectedTask?.title, submitted.title)
        XCTAssertTrue(store.tasks.isEmpty)
        XCTAssertEqual(api.fullTaskLoads, 0)
        XCTAssertNil(store.taskEditorSaveReceipt, "All acknowledged writes do not leave an uncertain-save latch")
    }

    func testHostedTaskCountRecoversOnlyItsScalarAndDoesNotRepeatOrRestoreDeniedCatalog() async {
        let api = CrossWorkspaceTaskMockAPI()
        let store = hostedEditorStore(api)
        store.boardDiscovery.denyAuthority()
        api.taskCountError = .requestFailed(403, "Count denied")
        await store.loadHostedTaskCount()
        XCTAssertNil(store.hostedTaskCount)
        api.taskCountError = .requestFailed(503, "Count unavailable")
        await store.loadHostedTaskCount()
        XCTAssertNil(store.hostedTaskCount)
        api.taskCountError = nil
        api.taskCountOverride = 1000
        await store.loadHostedTaskCount()
        XCTAssertEqual(store.hostedTaskCount, 1000)
        XCTAssertTrue(store.boardDiscovery.hasLostAuthority)
        XCTAssertNil(store.selectedBoard)
        XCTAssertFalse(store.canStartTask)
        await store.loadHostedTaskCount()
        XCTAssertEqual(api.taskCountRequests, [5, 5, 5])
        XCTAssertEqual(api.fullTaskLoads, 0)
    }

    func testHeldTaskCountCoalescesAndCannotRetireFreshApiAuthOrWorkspaceScalar() async throws {
        for replacement in 0...2 {
            let api = CrossWorkspaceTaskMockAPI()
            let store = hostedEditorStore(api)
            let gate = DiscoveryStoreGate()
            api.taskCountOverride = 1000
            api.taskCountGate = gate
            let held = Task { await store.loadHostedTaskCount() }
            guard await enteredDiscovery(gate) else { gate.release(); await held.value; return }
            await store.loadHostedTaskCount()
            XCTAssertEqual(api.taskCountRequests.count, 1)
            let freshAPI = CrossWorkspaceTaskMockAPI()
            if replacement == 0 { store.api = freshAPI }
            if replacement == 1 { store.authService = MutableAuthService(isAuthenticated: true) }
            if replacement == 2 { store.selectedWorkspaceId = 9 }
            api.taskCountGate = nil
            api.taskCountOverride = 2000
            freshAPI.taskCountOverride = 2000
            await store.loadHostedTaskCount()
            XCTAssertEqual(store.hostedTaskCount, 2000)
            api.taskCountError = .requestFailed(403, "Obsolete owner denied")
            gate.release()
            await held.value
            XCTAssertEqual(store.hostedTaskCount, 2000)
            XCTAssertEqual(api.fullTaskLoads + freshAPI.fullTaskLoads, 0)
        }
    }

    func testWatchDetailActualStoreBridgeUsesFiftyRowsCountsAndRejectsOwnerReplacement() async throws {
        let api = CrossWorkspaceTaskMockAPI()
        let writer = WorkspaceStoreRecordingWidgetWriter()
        let store = hostedEditorStore(api, widgetWriter: writer)
        var row = task(id: 42, boardId: 1, workspaceId: 5, workspaceName: "Personal", columnName: "Open")
        row.dueAt = Date()
        api.widgetProfileRows = [row]
        api.stepsOverride = (1...1000).map {
            TaskStep(id: $0, taskId: 42, title: " Raw \($0) ", isComplete: $0 % 2 == 0, position: $0, completedAt: nil)
        }
        store.workspaceBootstrapState = .ready
        store.hasCompletedInitialAccessCheck = true
        await store.refreshWidgetAgendaSnapshot()
        let request = WatchTaskDetailRequest(requestID: UUID(), phoneInstallationID: UUID(),
            snapshotRevision: 1, workspaceID: 5, taskID: 42, anchorStepID: 500)
        let page = try await store.readWatchTaskDetail(request)
        XCTAssertEqual(page.items.map(\.id), Array(500...549))
        XCTAssertEqual(page.totalCount, 1000)
        XCTAssertEqual(page.completedCount, 500)
        XCTAssertTrue(page.hasMore)
        XCTAssertTrue(page.hasPrevious)
        XCTAssertEqual(api.fullStepLoads, 0)
        let gate = StepStoreReadGate()
        api.stepPageGate = gate
        let held = Task { try await store.readWatchTaskDetail(request) }
        do { try await gate.waitUntilEntered() }
        catch { await gate.resume(); _ = try? await held.value; throw error }
        store.api = CrossWorkspaceTaskMockAPI()
        await gate.resume()
        do { _ = try await held.value; XCTFail("Old API detail published") }
        catch { XCTAssertTrue(error is CancellationError) }
        XCTAssertTrue(store.tasks.isEmpty)
    }

    func testWatchDetailRejectsUnpublishedTaskAndReversePageKeepsForwardReachabilityAtBeginning() async throws {
        let api = CrossWorkspaceTaskMockAPI()
        let store = hostedEditorStore(api, widgetWriter: WorkspaceStoreRecordingWidgetWriter())
        var row = task(id: 42, boardId: 1, workspaceId: 5, workspaceName: "Personal", columnName: "Open")
        row.dueAt = Date()
        api.widgetProfileRows = [row]
        api.stepsOverride = (1...1000).map {
            TaskStep(id: $0, taskId: 42, title: "Step \($0)", isComplete: false, position: $0, completedAt: nil)
        }
        store.workspaceBootstrapState = .ready
        store.hasCompletedInitialAccessCheck = true
        await store.refreshWidgetAgendaSnapshot()
        let request = WatchTaskDetailRequest(requestID: UUID(), phoneInstallationID: UUID(),
            snapshotRevision: 1, workspaceID: 5, taskID: 42, beforeStepID: 50)
        let page = try await store.readWatchTaskDetail(request)
        XCTAssertEqual(page.items.map(\.id), Array(1...49))
        XCTAssertFalse(page.hasPrevious)
        XCTAssertTrue(page.hasMore, "Before's reverse cursor is not a forward continuation flag")
        let foreign = WatchTaskDetailRequest(requestID: UUID(), phoneInstallationID: UUID(),
            snapshotRevision: 1, workspaceID: 5, taskID: 43)
        do { _ = try await store.readWatchTaskDetail(foreign); XCTFail("Unpublished task admitted") }
        catch { XCTAssertTrue(error is CancellationError) }
        XCTAssertEqual(api.stepPageRequests.count, 1)
        XCTAssertEqual(api.fullStepLoads, 0)
    }

    func testHostedStartupUnsupportedCanonicalCatalogNeverFallsBackToCompleteReader() async {
        let api = CrossWorkspaceTaskMockAPI()
        let store = hostedEditorStore(api)
        api.bootstrapWorkspaceError = APIError.requestFailed(501, "Unsupported")
        do { try await store.loadWorkspace(); XCTFail("Unsupported canonical discovery was bypassed") }
        catch { XCTAssertEqual((error as? APIError)?.statusCode, 501) }
        XCTAssertEqual(api.fullWorkspaceLoads + api.fullBoardLoads + api.fullTaskLoads, 0)
        XCTAssertFalse(store.hasCompletedInitialAccessCheck)
    }

    func testLocalStartupRetainsCompleteWorkspaceBoardAndConfiguredColumnGraph() async throws {
        let api = CrossWorkspaceTaskMockAPI()
        var configuration = isolatedWorkspaceConfiguration
        configuration.authMode = .localDevelopment
        let store = WorkspaceStore(configuration: configuration)
        store.api = api
        store.isSignedIn = true
        store.selectedWorkspaceId = 5
        try await store.loadWorkspace()
        XCTAssertEqual(store.workspaces.map(\.id), [5, 9])
        XCTAssertEqual(store.boards.map(\.id), [1])
        XCTAssertEqual(store.columnsByBoard[1]?.first?.columnName, "Open")
        XCTAssertEqual(api.fullWorkspaceLoads, 1)
        XCTAssertEqual(api.fullBoardLoads, 1)
        XCTAssertEqual(api.fullColumnLoads, 1)
        XCTAssertTrue(api.discoveryWorkspacePages.isEmpty)
        XCTAssertTrue(api.discoveryBoardPages.isEmpty)
    }

    func testSchedulerDraftKeepsStartWithoutInventingEndOrDueDate() async {
        let api = CrossWorkspaceTaskMockAPI()
        let store = hostedEditorStore(api)
        store.selectedBoardId = 1
        let start = Date(timeIntervalSince1970: 1_800_000_000)
        store.startTask(startAt: start)
        await waitForTaskCreation(store)
        XCTAssertTrue(store.isTaskEditorPresented)
        XCTAssertEqual(store.selectedTask?.startAt, start)
        XCTAssertNil(store.selectedTask?.endAt)
        XCTAssertNil(store.selectedTask?.dueAt)
        store.closeTaskEditor()
    }

    func testHostedCreationUsesExactOffWindowSelectedBoardAndAuthoritativeFirstConfiguredColumn() async {
        let api = CrossWorkspaceTaskMockAPI()
        let store = hostedEditorStore(api)
        store.selectedBoardId = 800
        let first = column(id: 8009, boardId: 800, name: "  Next  ")
        api.creationSelectionOverride = creationSelection(first: first, defaultCategory: "Other")
        let due = Date(timeIntervalSince1970: 2_000_000_000)
        store.startTask(dueAt: due)
        await waitForTaskCreation(store)
        XCTAssertEqual(api.creationBoardRequests.first?.1, 800)
        XCTAssertEqual(api.creationSelectionRequests.first?.1, 800)
        XCTAssertEqual(store.selectedTask?.boardId, 800)
        XCTAssertEqual(store.selectedTask?.category, "  Next  ")
        XCTAssertEqual(store.selectedTask?.dueAt, due)
        XCTAssertTrue(store.isTaskEditorPresented)
        XCTAssertEqual(api.fullColumnLoads, 0)
        store.closeTaskEditor()
    }

    func testHostedCreationPreservesAuthoritativeEmptyBoardDefaultAndExplicitOrphanRawCategory() async {
        let explicitCategories: [String?] = [nil, "  Orphan  "]
        for explicit in explicitCategories {
            let api = CrossWorkspaceTaskMockAPI()
            let store = hostedEditorStore(api)
            api.creationSelectionOverride = creationSelection(first: nil, defaultCategory: "  Inbox  ")
            store.startTask(boardId: 1, columnName: explicit)
            await waitForTaskCreation(store)
            XCTAssertEqual(store.selectedTask?.category, explicit ?? "  Inbox  ")
            XCTAssertNil(store.selectedTask?.dueAt, "Ordinary creation must not invent a deadline")
            XCTAssertEqual(api.creationSelectionRequests.first?.2, explicit ?? "")
            XCTAssertEqual(api.fullColumnLoads, 0)
            store.closeTaskEditor()
        }
    }

    func testHostedHeldCreationShowsNoProvisionalDraftAndRejectsDuplicateAdmission() async throws {
        let api = CrossWorkspaceTaskMockAPI()
        let store = hostedEditorStore(api)
        let gate = StepStoreReadGate()
        api.creationBoardGate = gate
        store.startTask(boardId: 1)
        try await gate.waitUntilEntered()
        XCTAssertTrue(store.isPreparingTaskCreation)
        XCTAssertFalse(store.canStartTask)
        XCTAssertNil(store.selectedTask)
        XCTAssertFalse(store.isTaskEditorPresented)
        store.startTask(boardId: 1)
        XCTAssertEqual(api.creationBoardRequests.count, 1)
        await gate.resume()
        await waitForTaskCreation(store)
        XCTAssertTrue(store.isTaskEditorPresented)
        store.closeTaskEditor()
    }

    func testHostedHeldCreationCloseRetiresReadBeforeDefaultLookupAndAllowsFreshIntent() async throws {
        let api = CrossWorkspaceTaskMockAPI()
        let store = hostedEditorStore(api)
        let gate = StepStoreReadGate()
        api.creationBoardGate = gate
        store.startTask(boardId: 1)
        let original = try XCTUnwrap(store.taskCreationFlight)
        try await gate.waitUntilEntered()
        store.closeTaskEditor()
        store.startTask(boardId: 1, columnName: "New intent")
        await waitForTaskCreation(store)
        let openID = store.taskEditorOperationIdentity
        await gate.resume()
        await original.value
        XCTAssertEqual(store.selectedTask?.category, "New intent")
        XCTAssertEqual(store.taskEditorOperationIdentity, openID)
        XCTAssertFalse(api.creationSelectionRequests.contains { $0.2.isEmpty })
        store.closeTaskEditor()
    }

    func testHostedHeldCreationRejectsWorkspaceAPIAuthAndBoardIntentReplacement() async throws {
        for replacement in 0..<4 {
            let api = CrossWorkspaceTaskMockAPI()
            let store = hostedEditorStore(api)
            let gate = StepStoreReadGate()
            api.creationSelectionGate = gate
            store.startTask(boardId: 1)
            let original = try XCTUnwrap(store.taskCreationFlight)
            try await gate.waitUntilEntered()
            switch replacement {
            case 0: store.selectedWorkspaceId = 9
            case 1: store.api = CrossWorkspaceTaskMockAPI()
            case 2: store.authService = MutableAuthService(isAuthenticated: true)
            default: store.selectedBoardId = 2
            }
            await gate.resume()
            await original.value
            await waitForTaskCreation(store)
            XCTAssertNil(store.selectedTask)
            XCTAssertFalse(store.isTaskEditorPresented)
            XCTAssertNil(store.errorMessage)
        }
    }

    func testHostedHeldDefaultCannotReplaceNewerEditorOrPublishedTaskSnapshot() async throws {
        for replaceEditor in [false, true] {
            let api = CrossWorkspaceTaskMockAPI()
            let store = hostedEditorStore(api)
            let gate = StepStoreReadGate()
            api.creationSelectionGate = gate
            store.startTask(boardId: 1)
            let original = try XCTUnwrap(store.taskCreationFlight)
            try await gate.waitUntilEntered()
            var newer = task(id: 43, boardId: 1, workspaceId: 5, workspaceName: "Personal", columnName: "Raw newer")
            newer.title = "Unsubmitted newer title"
            if replaceEditor {
                await store.openTask(newer)
            } else {
                store.selectedTask = newer
            }
            let openID = store.taskEditorOperationIdentity
            await gate.resume()
            await original.value
            await waitForTaskCreation(store)
            XCTAssertEqual(store.selectedTask?.title, newer.title)
            XCTAssertEqual(store.selectedTask?.category, newer.category)
            XCTAssertEqual(store.taskEditorOperationIdentity, openID)
            store.closeTaskEditor()
        }
    }

    func testHostedCreationFailedOrMalformedProofNeverPresentsFallbackCategory() async {
        for failure in 0..<6 {
            let api = CrossWorkspaceTaskMockAPI()
            let store = hostedEditorStore(api)
            switch failure {
            case 0: api.creationBoardError = APIError.requestFailed(403, "Denied")
            case 1: api.creationSelectionError = APIError.requestFailed(503, "Unavailable")
            case 2:
                var wrong = board(id: 1, workspaceId: 9, name: "Foreign")
                wrong.notes = "Metadata"
                api.creationBoardOverride = wrong
            case 3:
                api.creationSelectionOverride = creationSelection(first: column(id: 9, boardId: 2, name: "Wrong"), defaultCategory: "Open")
            case 4:
                api.creationBoardOverride = board(id: 1, workspaceId: 5, name: "Incomplete metadata")
            default:
                api.creationSelectionOverride = TaskEditorColumnSelection(selected: nil, defaultCategory: "Open",
                    collectionVersion: "", firstConfiguredColumn: nil)
            }
            store.startTask(boardId: 1)
            await waitForTaskCreation(store)
            XCTAssertNil(store.selectedTask)
            XCTAssertFalse(store.isTaskEditorPresented)
            XCTAssertNotNil(store.errorMessage)
        }
    }

    func testLocalCreationStillOpensSynchronouslyWithCompleteConfiguredColumnsAndDefault() {
        var configuration = isolatedWorkspaceConfiguration
        configuration.authMode = .localDevelopment
        let store = WorkspaceStore(configuration: configuration)
        let api = CrossWorkspaceTaskMockAPI()
        store.api = api
        store.selectedWorkspaceId = 5
        store.boards = [board(id: 1, workspaceId: 5, name: "Local")]
        store.columnsByBoard = [1: [column(id: 20, boardId: 1, name: "Local first")]]
        XCTAssertTrue(store.canStartTask)
        store.startTask()
        XCTAssertTrue(store.isTaskEditorPresented)
        XCTAssertEqual(store.selectedTask?.category, "Local first")
        XCTAssertFalse(store.isPreparingTaskCreation)
        XCTAssertTrue(api.creationBoardRequests.isEmpty)
        store.closeTaskEditor()
        store.columnsByBoard = [:]
        store.startTask()
        XCTAssertEqual(store.selectedTask?.category, "Open")
        store.closeTaskEditor()
    }

    func testHeldKnownSaveReceiptDuringFailedCreatePreflightKeepsOriginalOwnershipAndBusyCleanup() async throws {
        let api = CrossWorkspaceTaskMockAPI()
        let store = hostedEditorStore(api)
        let submitted = task(id: 42, boardId: 1, workspaceId: 5, workspaceName: "Personal", columnName: "Open")
        await store.openTask(submitted)
        let account = store.accountSessionGeneration
        let openID = store.taskEditorOperationIdentity
        let writeGate = SuspendedWorkspaceLoadGate()
        api.saveTaskGate = writeGate
        var uiSaving = true
        let write = Task { @MainActor in
            let accepted = await store.saveTask(submitted, steps: [])
            if store.ownsTaskEditorOperation(accountGeneration: account, openID: openID) {
                uiSaving = false
            }
            return accepted
        }
        try await writeGate.waitUntilEntered(before: ContinuousClock.now.advanced(by: .seconds(2)))
        let createGate = StepStoreReadGate()
        api.creationBoardGate = createGate
        api.creationBoardError = APIError.requestFailed(503, "Metadata unavailable")
        store.startTask(boardId: 1)
        let creation = try XCTUnwrap(store.taskCreationFlight)
        try await createGate.waitUntilEntered()
        XCTAssertTrue(store.ownsTaskEditorOperation(accountGeneration: account, openID: openID))
        XCTAssertFalse(store.canDispatchTaskEditorOperation(accountGeneration: account, openID: openID))
        await writeGate.resume()
        let accepted = await write.value
        XCTAssertTrue(accepted)
        XCTAssertFalse(uiSaving)
        XCTAssertEqual(api.saveTaskCalls, 1)
        XCTAssertEqual(store.taskEditorOperationIdentity, openID)
        store.selectedTask?.title = "Newer raw draft"
        await createGate.resume()
        await creation.value
        XCTAssertEqual(store.selectedTask?.id, 42)
        XCTAssertEqual(store.selectedTask?.title, "Newer raw draft")
        XCTAssertEqual(store.taskEditorOperationIdentity, openID)
        XCTAssertFalse(store.isPreparingTaskCreation)
        XCTAssertTrue(store.canDispatchTaskEditorOperation(accountGeneration: account, openID: openID))
        store.closeTaskEditor()
    }

    func testHostedNilOpenCreateEditorCannotFallThroughToLegacyWriterDuringHeldPreflight() async throws {
        let api = CrossWorkspaceTaskMockAPI()
        let store = hostedEditorStore(api)
        var draft = KanbanTask.blank(boardId: 1, columnName: "Original raw category")
        draft.title = "Original create title"
        store.selectedTask = draft
        store.selectedTaskWorkspaceId = 5
        store.isTaskEditorPresented = true
        XCTAssertNil(store.taskEditorOperationIdentity)
        let gate = StepStoreReadGate()
        api.creationBoardGate = gate
        api.creationBoardError = APIError.requestFailed(503, "Metadata unavailable")
        store.startTask(boardId: 1)
        let creation = try XCTUnwrap(store.taskCreationFlight)
        try await gate.waitUntilEntered()
        let accepted = await store.saveTask(draft, steps: [])
        XCTAssertFalse(accepted)
        XCTAssertEqual(api.saveTaskCalls, 0)
        XCTAssertEqual(store.selectedTask, draft)
        XCTAssertTrue(store.isTaskEditorPresented)
        await gate.resume()
        await creation.value
        XCTAssertEqual(store.selectedTask, draft)
        XCTAssertNil(store.taskEditorOperationIdentity)
        XCTAssertNotNil(store.errorMessage)
        XCTAssertFalse(store.isPreparingTaskCreation)
        store.closeTaskEditor()
    }

    private func creationSelection(first: KanbanColumn?, defaultCategory: String) -> TaskEditorColumnSelection {
        let item = first.map { column in
            ConfiguredColumnCollectionItem(id: column.id, boardId: column.boardId, name: column.columnName,
                position: column.position, details: column)
        }
        return TaskEditorColumnSelection(selected: nil, defaultCategory: defaultCategory,
            collectionVersion: "fixture", firstConfiguredColumn: item)
    }

    func testOwnedTaskMoveConflictRetainsDraftWithoutUncertainReceiptOrAutomaticRead() async {
        let api = CrossWorkspaceTaskMockAPI()
        let store = hostedEditorStore(api)
        let current = task(id: 42, boardId: 1, workspaceId: 5, workspaceName: "Personal", columnName: "Open")
        api.tasksByWorkspace[5] = [current]
        await store.openTask(current)
        let openID = store.taskEditorOperationIdentity
        let reads = api.taskMetadataRequests.count
        let childReads = [api.stepPageRequests.count, api.attachmentPageRequests.count, api.activityPageRequests.count]
        var draft = current
        draft.title = "Retained content draft"
        draft.updatedAt = "2026-10-09T19:10:20.1234567Z"
        api.saveTaskError = APIError.requestFailed(409, "Refresh before changing its location.",
            rawBody: #"{"code":"task_move_conflict"}"#)

        let accepted = await store.saveTask(draft, steps: [])

        XCTAssertFalse(accepted)
        XCTAssertNil(store.taskEditorSaveReceipt)
        XCTAssertEqual(store.errorMessage, "Refresh before changing its location.")
        XCTAssertEqual(store.taskEditorOperationIdentity, openID)
        XCTAssertTrue(store.isTaskEditorPresented)
        XCTAssertEqual(store.selectedTask?.id, current.id)
        XCTAssertEqual(draft.title, "Retained content draft")
        XCTAssertEqual(draft.updatedAt, "2026-10-09T19:10:20.1234567Z")
        XCTAssertEqual(api.tasksByWorkspace[5], [current], "Rejected save cannot alter server fixture records")
        XCTAssertEqual(api.taskMetadataRequests.count, reads)
        XCTAssertEqual([api.stepPageRequests.count, api.attachmentPageRequests.count, api.activityPageRequests.count], childReads)
        XCTAssertEqual(api.saveTaskCalls, 1)
        XCTAssertEqual(api.saveStepCalls, 0)
    }

    func testOwnedSaveUnknownAndOtherConflictsKeepConservativeReceiptWithoutReplay() async {
        let failures: [any Error] = [
            APIError.requestFailed(409, "Unclassified conflict"),
            APIError.requestFailed(409, "Other conflict", rawBody: #"{"code":"other_conflict"}"#),
            APIError.requestFailed(503, "Unknown acknowledgement", rawBody: #"{"code":"task_move_conflict"}"#),
            CancellationError()
        ]
        for failure in failures {
            let api = CrossWorkspaceTaskMockAPI()
            let store = hostedEditorStore(api)
            let draft = task(id: 42, boardId: 1, workspaceId: 5, workspaceName: "Personal", columnName: "Open")
            api.tasksByWorkspace[5] = [draft]
            await store.openTask(draft)
            api.saveTaskError = failure

            let accepted = await store.saveTask(draft, steps: [])
            let repeated = await store.saveTask(draft, steps: [])

            XCTAssertFalse(accepted)
            XCTAssertFalse(repeated)
            XCTAssertNotNil(store.taskEditorSaveReceipt)
            XCTAssertEqual(api.saveTaskCalls, 1)
            XCTAssertEqual(api.saveStepCalls, 0)
        }
    }

    func testTaskMoveConflictAfterTaskAcknowledgementKeepsChecklistReceipt() async {
        let api = CrossWorkspaceTaskMockAPI()
        let store = hostedEditorStore(api)
        let draft = task(id: 0, boardId: 1, workspaceId: 5, workspaceName: "Personal", columnName: "Open")
        await store.openTask(draft)
        api.saveStepError = APIError.requestFailed(409, "Checklist conflict",
            rawBody: #"{"code":"task_move_conflict"}"#)
        let step = TaskStep(id: 0, taskId: 0, title: "Unacknowledged step", isComplete: false, position: 0, completedAt: nil)

        let accepted = await store.saveTask(draft, steps: [step])

        XCTAssertFalse(accepted)
        XCTAssertEqual(store.taskEditorSaveReceipt?.taskID, 100)
        XCTAssertNotNil(store.taskEditorSaveReceipt)
        XCTAssertEqual(api.saveTaskCalls, 1)
        XCTAssertEqual(api.saveStepCalls, 1)
    }

    func testRetiredOwnedTaskMoveConflictCannotReplaceNewEditorErrorOrReceipt() async {
        let api = CrossWorkspaceTaskMockAPI()
        let store = hostedEditorStore(api)
        let draft = task(id: 42, boardId: 1, workspaceId: 5, workspaceName: "Personal", columnName: "Open")
        let replacement = task(id: 43, boardId: 1, workspaceId: 5, workspaceName: "Personal", columnName: "Open")
        api.tasksByWorkspace[5] = [draft, replacement]
        await store.openTask(draft)
        let gate = SuspendedWorkspaceLoadGate()
        api.saveTaskGate = gate
        api.saveTaskError = APIError.requestFailed(409, "Retired conflict",
            rawBody: #"{"code":"task_move_conflict"}"#)
        let held = Task { @MainActor in await store.saveTask(draft, steps: []) }
        await gate.waitUntilEntered()
        await store.openTask(replacement)
        let replacementError = store.errorMessage
        await gate.resume()

        let accepted = await held.value

        XCTAssertFalse(accepted)
        XCTAssertEqual(store.selectedTask?.id, replacement.id)
        XCTAssertEqual(store.errorMessage, replacementError)
        XCTAssertNil(store.taskEditorSaveReceipt)
        XCTAssertEqual(api.saveTaskCalls, 1)
        XCTAssertEqual(api.saveStepCalls, 0)
    }

    func testHostedAllAcknowledgedSaveSucceedsDespiteFinalChecklistReadFailure() async {
        let api = CrossWorkspaceTaskMockAPI(), store = hostedEditorStore(api)
        let draft = task(id: 0, boardId: 1, workspaceId: 5, workspaceName: "Personal", columnName: "Open")
        await store.openTask(draft)
        api.generatedStepIDs = true; api.stepsReadError = APIError.requestFailed(503, "Read unavailable")
        let step = TaskStep(id: 0, taskId: 0, title: "New step", isComplete: false, position: 0, completedAt: nil)
        let accepted = await store.saveTask(draft, steps: [step])
        XCTAssertTrue(accepted)
        XCTAssertEqual(store.selectedTask?.id, 100)
        XCTAssertEqual(store.selectedTaskSteps.map(\.id), [501])
        XCTAssertEqual(store.selectedTask?.steps?.map(\.id), [501])
        XCTAssertEqual(store.selectedTask?.checklistCount, 1)
        XCTAssertNil(store.taskEditorSaveReceipt)
        XCTAssertEqual(api.saveTaskCalls, 1); XCTAssertEqual(api.saveStepCalls, 1)
        XCTAssertEqual(api.fullBoardLoads + api.fullColumnLoads + api.fullTaskLoads + api.fullListLoads, 0)
    }

    func testAllKnownReceiptsStaySuccessfulWhenFinalReadIsCancelled() async {
        let api = CrossWorkspaceTaskMockAPI(), store = hostedEditorStore(api)
        let draft = task(id: 0, boardId: 1, workspaceId: 5, workspaceName: "Personal", columnName: "Open")
        await store.openTask(draft)
        api.generatedStepIDs = true; api.stepsReadError = CancellationError()
        let gate = SuspendedWorkspaceLoadGate(); api.saveStepGate = gate
        let step = TaskStep(id: 0, taskId: 0, title: "Acknowledged", isComplete: false, position: 0, completedAt: nil)
        let held = Task { @MainActor in await store.saveTask(draft, steps: [step]) }
        await gate.waitUntilEntered()
        held.cancel()
        await gate.resume()
        let accepted = await held.value
        XCTAssertTrue(accepted)
        XCTAssertNil(store.taskEditorSaveReceipt)
        XCTAssertEqual(store.selectedTaskSteps.map(\.id), [501])
        XCTAssertEqual(api.saveTaskCalls, 1); XCTAssertEqual(api.saveStepCalls, 1)
    }

    func testHeldHostedSaveRejectsProgrammaticDuplicateAndCannotReplaceNewEditor() async {
        let api = CrossWorkspaceTaskMockAPI(), store = hostedEditorStore(api)
        let draft = task(id: 0, boardId: 1, workspaceId: 5, workspaceName: "Personal", columnName: "Open")
        await store.openTask(draft)
        let originalOpen = store.taskEditorOperationIdentity
        let gate = SuspendedWorkspaceLoadGate(); api.saveTaskGate = gate
        let held = Task { @MainActor in await store.saveTask(draft, steps: []) }
        await gate.waitUntilEntered()
        let duplicate = await store.saveTask(draft, steps: [])
        XCTAssertFalse(duplicate); XCTAssertEqual(api.saveTaskCalls, 1)
        api.saveTaskGate = nil
        let newer = task(id: 43, boardId: 1, workspaceId: 5, workspaceName: "Personal", columnName: "Open")
        await store.openTask(newer)
        await gate.resume()
        let awaitedResult3 = await held.value
        XCTAssertFalse(awaitedResult3)
        XCTAssertNotEqual(store.taskEditorOperationIdentity, originalOpen)
        XCTAssertEqual(store.selectedTask?.id, 43)
        XCTAssertNil(store.taskEditorSaveReceipt)
        XCTAssertFalse(store.tasks.contains { $0.id == 100 })
    }

    func testPartialCreateRetainsKnownReceiptsAndNeverReplaysUnidentifiedChecklistCreate() async {
        let api = CrossWorkspaceTaskMockAPI(), store = hostedEditorStore(api)
        let draft = task(id: 0, boardId: 1, workspaceId: 5, workspaceName: "Personal", columnName: "Open")
        await store.openTask(draft)
        api.generatedStepIDs = true; api.saveStepFailureAt = 2
        let steps = ["Acknowledged", "Uncertain"].enumerated().map {
            TaskStep(id: 0, taskId: 0, title: $0.element, isComplete: false, position: $0.offset, completedAt: nil)
        }
        let awaitedResult4 = await store.saveTask(draft, steps: steps)
        XCTAssertFalse(awaitedResult4)
        XCTAssertEqual(store.taskEditorSaveReceipt?.taskID, 100)
        XCTAssertEqual(store.taskEditorSaveReceipt?.acknowledgedSteps[0]?.id, 501)
        XCTAssertTrue(store.taskEditorSaveReceipt?.hasUnidentifiedCreate == true)
        XCTAssertEqual(store.selectedTask?.id, 0, "Receipt does not replace the raw UI draft")
        api.stepsOverride = api.savedSteps
        let awaitedResult5 = await store.reconcileTaskEditorSaveReceipt()
        XCTAssertFalse(awaitedResult5)
        let awaitedResult6 = await store.saveTask(draft, steps: steps)
        XCTAssertFalse(awaitedResult6)
        XCTAssertEqual(api.saveTaskCalls, 1); XCTAssertEqual(api.saveStepCalls, 2)
    }

    func testKnownIDsReconcileReadOnlyAndMergeWithoutErasingNewerDraft() async {
        let api = CrossWorkspaceTaskMockAPI(), store = hostedEditorStore(api)
        let draft = task(id: 0, boardId: 1, workspaceId: 5, workspaceName: "Personal", columnName: "Open")
        await store.openTask(draft)
        let step = TaskStep(id: 8, taskId: 100, title: "Existing", isComplete: false, position: 0, completedAt: nil)
        api.saveStepFailureAt = 1
        let awaitedResult7 = await store.saveTask(draft, steps: [step])
        XCTAssertFalse(awaitedResult7)
        api.stepsOverride = [step]
        let awaitedResult8 = await store.reconcileTaskEditorSaveReceipt()
        XCTAssertTrue(awaitedResult8)
        var newer = draft; newer.title = "Latest raw title"; newer.tags = "  Raw, duplicate, Raw"
        let merged = store.applyTaskEditorSaveReceipt(to: newer, steps: [step])
        XCTAssertEqual(merged?.0.id, 100)
        XCTAssertEqual(merged?.0.title, newer.title); XCTAssertEqual(merged?.0.tags, newer.tags)
        XCTAssertEqual(merged?.1, [step])
        XCTAssertNil(store.taskEditorSaveReceipt)
        XCTAssertEqual(api.saveTaskCalls, 1)
        XCTAssertEqual(api.saveStepCalls, 0, "No existing step write without an original edit baseline")
    }

    func testUnknownPrimaryCreateAndCancellationKeepSavePausedWithoutReplay() async {
        for failure in [CancellationError() as any Error, APIError.requestFailed(503, "Unknown")] {
            let api = CrossWorkspaceTaskMockAPI(), store = hostedEditorStore(api)
            let draft = task(id: 0, boardId: 1, workspaceId: 5, workspaceName: "Personal", columnName: "Open")
            await store.openTask(draft); api.saveTaskError = failure
            let awaitedResult9 = await store.saveTask(draft, steps: [])
            XCTAssertFalse(awaitedResult9)
            XCTAssertTrue(store.taskEditorSaveReceipt?.hasUnidentifiedCreate == true)
            XCTAssertNil(store.taskEditorSaveReceipt?.taskID)
            let awaitedResult10 = await store.reconcileTaskEditorSaveReceipt()
            XCTAssertFalse(awaitedResult10)
            let awaitedResult11 = await store.saveTask(draft, steps: [])
            XCTAssertFalse(awaitedResult11)
            XCTAssertEqual(api.saveTaskCalls, 1)
        }
    }

    func testAcknowledgedUnsavedStepIDsMergeOnlyIntoExactUnreorderedDraftRows() async {
        let api = CrossWorkspaceTaskMockAPI(), store = hostedEditorStore(api)
        let draft = task(id: 42, boardId: 1, workspaceId: 5, workspaceName: "Personal", columnName: "Open")
        var existing = TaskStep(id: 8, taskId: 42, title: "Existing", isComplete: false, position: 1, completedAt: nil)
        api.stepsOverride = [existing]
        await store.openTask(draft)
        existing.title = "Edited existing"
        let unsaved = TaskStep(id: 0, taskId: 42, title: "Raw unsaved", isComplete: false, position: 0, completedAt: nil)
        api.generatedStepIDs = true; api.saveStepFailureAt = 2
        let accepted = await store.saveTask(draft, steps: [unsaved, existing])
        XCTAssertFalse(accepted)
        api.stepsOverride = api.savedSteps + [existing]
        let reconciled = await store.reconcileTaskEditorSaveReceipt()
        XCTAssertTrue(reconciled)
        var changed = unsaved; changed.title = "New raw input"
        XCTAssertNil(store.applyTaskEditorSaveReceipt(to: draft, steps: [changed, existing]))
        XCTAssertNil(store.applyTaskEditorSaveReceipt(to: draft, steps: [existing, unsaved]))
        XCTAssertNotNil(store.taskEditorSaveReceipt, "Rejected merges keep the independent draft and receipt")
        let merged = store.applyTaskEditorSaveReceipt(to: draft, steps: [unsaved, existing])
        XCTAssertEqual(merged?.1.map(\.id), [501, 8])
        XCTAssertEqual(merged?.1[0].title, unsaved.title)
        XCTAssertEqual(api.saveTaskCalls, 1); XCTAssertEqual(api.saveStepCalls, 2)
    }

    func testHostedReceiptReconciliationCannotPublishIntoReplacedAccount() async throws {
        let api = CrossWorkspaceTaskMockAPI(), store = hostedEditorStore(api)
        let draft = task(id: 42, boardId: 1, workspaceId: 5, workspaceName: "Personal", columnName: "Open")
        await store.openTask(draft)
        api.saveStepFailureAt = 1
        let step = TaskStep(id: 8, taskId: 42, title: "Existing", isComplete: false, position: 0, completedAt: nil)
        let awaitedResult12 = await store.saveTask(draft, steps: [step])
        XCTAssertFalse(awaitedResult12)
        let gate = StepStoreReadGate(); api.taskMetadataGate = gate
        let read = Task { @MainActor in await store.reconcileTaskEditorSaveReceipt() }
        try await gate.waitUntilEntered()
        await store.signOut()
        await gate.resume()
        let awaitedResult13 = await read.value
        XCTAssertFalse(awaitedResult13)
        XCTAssertNil(store.selectedTask)
        XCTAssertNil(store.applyTaskEditorSaveReceipt(to: draft, steps: [step]))
    }

    func testHeldReceiptMetadataCannotReconcileAgainstReplacementAPI() async throws {
        let api = CrossWorkspaceTaskMockAPI()
        let store = hostedEditorStore(api)
        let draft = task(id: 42, boardId: 1, workspaceId: 5, workspaceName: "Personal", columnName: "Open")
        await store.openTask(draft)
        api.saveStepFailureAt = 1
        let step = TaskStep(id: 8, taskId: 42, title: "Existing", isComplete: false, position: 0, completedAt: nil)
        let saved = await store.saveTask(draft, steps: [step])
        XCTAssertFalse(saved)
        let gate = StepStoreReadGate()
        api.taskMetadataGate = gate
        let read = Task { @MainActor in await store.reconcileTaskEditorSaveReceipt() }
        try await gate.waitUntilEntered()
        store.api = CrossWorkspaceTaskMockAPI()
        let message = store.errorMessage
        await gate.resume()
        let reconciled = await read.value
        XCTAssertFalse(reconciled)
        XCTAssertFalse(store.taskEditorSaveReceipt?.isReconciled == true)
        XCTAssertEqual(store.errorMessage, message)
        XCTAssertEqual(api.taskMetadataRequests, ["5:42"])
        XCTAssertTrue(api.exactTaskRequests.isEmpty)
        XCTAssertEqual(api.saveTaskCalls, 1)
        XCTAssertEqual(api.saveStepCalls, 0, "Step 8 was never loaded into the original editor")
    }

    func testActualEditorOpenPolicyRetiresHeldDestructiveBusyAndConfirmationOnlyOnReplacement() {
        let first = UUID(), replacement = UUID()
        var pending: TaskEditorDestructiveAction? = .delete
        var active: TaskEditorDestructiveAction? = .archive
        let unchanged = TaskEditorOpenIdentityPolicy.retireDestructiveActions(previous: first, current: first,
            pending: &pending, active: &active)
        XCTAssertFalse(unchanged)
        XCTAssertEqual(pending, .delete); XCTAssertEqual(active, .archive)
        let replaced = TaskEditorOpenIdentityPolicy.retireDestructiveActions(previous: first, current: replacement,
            pending: &pending, active: &active)
        XCTAssertTrue(replaced)
        XCTAssertNil(pending); XCTAssertNil(active)
    }

    func testQueuedEditorEntryRejectsCapturedOwnerBeforeAnyWriteOrReconciliation() async {
        let api = CrossWorkspaceTaskMockAPI(), store = hostedEditorStore(api)
        let draft = task(id: 0, boardId: 1, workspaceId: 5, workspaceName: "Personal", columnName: "Open")
        await store.openTask(draft)
        let account = store.accountSessionGeneration, openID = store.taskEditorOperationIdentity
        // Exactly the pre-dispatch policy used by all three actual editor actions.
        let queued = Task { @MainActor in
            guard store.ownsTaskEditorOperation(accountGeneration: account, openID: openID) else { return false }
            return await store.saveTask(draft, steps: [])
        }
        store.startTask(boardId: 1, columnName: "Open")
        let accepted = await queued.value
        XCTAssertFalse(accepted)
        XCTAssertEqual(api.saveTaskCalls, 0)
        await waitForTaskCreation(store)
        XCTAssertFalse(store.ownsTaskEditorOperation(accountGeneration: account, openID: openID))
        store.closeTaskEditor()
    }

    func testHostedRemovalAcknowledgementDoesNotNeedWorkspaceOrChecklistRead() async {
        for delete in [false, true] {
            let api = CrossWorkspaceTaskMockAPI(), store = hostedEditorStore(api)
            let current = task(id: 42, boardId: 1, workspaceId: 5, workspaceName: "Personal", columnName: "Open")
            let other = task(id: 43, boardId: 1, workspaceId: 5, workspaceName: "Personal", columnName: "Open")
            store.tasks = [current, other]
            await store.openTask(current)
            api.stepsReadError = APIError.requestFailed(503, "Read unavailable")
            let accepted = delete ? await store.deleteTask(current) : await store.archiveTask(current)
            XCTAssertTrue(accepted)
            XCTAssertEqual(store.tasks.map(\.id), [43])
            XCTAssertNil(store.selectedTask)
            XCTAssertEqual(api.deleteCalls + api.archiveCalls, 1)
            XCTAssertEqual(api.fullBoardLoads + api.fullColumnLoads + api.fullTaskLoads + api.fullListLoads, 0)
        }
    }

    func testConfirmedDeletionRetiresStalePagesButNotOtherWorkspacesBeforeDismissal() async {
        let api = CrossWorkspaceTaskMockAPI(), store = hostedEditorStore(api)
        let current = task(id: 42, boardId: 1, workspaceId: 5, workspaceName: "Personal", columnName: "Open")
        var otherWorkspace = current; otherWorkspace.workspaceId = 6
        var neighbor = current; neighbor.id = 43
        let stalePage = [current, otherWorkspace, neighbor]
        store.tasks = [current, neighbor]
        await store.openTask(current)
        let gate = SuspendedWorkspaceLoadGate(); api.removalGate = gate
        let deleting = Task { @MainActor in await store.deleteTask(current) }
        await gate.waitUntilEntered()
        XCTAssertTrue(store.isTaskEditorPresented)
        XCTAssertEqual(store.remainingTaskRows(stalePage), stalePage)
        await gate.resume()
        let accepted = await deleting.value
        XCTAssertTrue(accepted)
        XCTAssertFalse(store.isTaskEditorPresented)
        XCTAssertEqual(store.remainingTaskRows(stalePage), [otherWorkspace, neighbor])
        XCTAssertEqual(store.tasks, [neighbor])
        await store.openTask(current)
        XCTAssertFalse(store.isTaskEditorPresented, "A queued tap on a retired row must not reopen it")
        await store.signOut()
        XCTAssertFalse(store.taskWasDeleted(current.id, workspaceID: 5))
    }

    func testHeldHostedArchiveAndDeleteCannotCloseReplacementEditor() async {
        for delete in [false, true] {
            let api = CrossWorkspaceTaskMockAPI(), store = hostedEditorStore(api)
            let current = task(id: 42, boardId: 1, workspaceId: 5, workspaceName: "Personal", columnName: "Open")
            await store.openTask(current)
            let gate = SuspendedWorkspaceLoadGate(); api.removalGate = gate
            let held = Task { @MainActor in
                delete ? await store.deleteTask(current) : await store.archiveTask(current)
            }
            await gate.waitUntilEntered()
            await store.openTask(task(id: 43, boardId: 1, workspaceId: 5, workspaceName: "Personal", columnName: "Open"))
            await gate.resume()
            let accepted = await held.value
            XCTAssertFalse(accepted)
            XCTAssertTrue(store.isTaskEditorPresented)
            XCTAssertEqual(store.selectedTask?.id, 43)
            XCTAssertEqual(api.deleteCalls + api.archiveCalls, 1)
        }
    }

    func testHeldHostedChecklistMutationsCannotReplaceNewEditorChecklist() async {
        for operation in 0...2 {
            let api = CrossWorkspaceTaskMockAPI(), store = hostedEditorStore(api)
            let current = task(id: 42, boardId: 1, workspaceId: 5, workspaceName: "Personal", columnName: "Open")
            await store.openTask(current)
            let step = TaskStep(id: 1, taskId: 42, title: "Old", isComplete: false, position: 0, completedAt: nil)
            let gate = SuspendedWorkspaceLoadGate(); api.checklistMutationGate = gate
            let held = Task { @MainActor in
                switch operation {
                case 0: await store.saveStep(step)
                case 1: await store.reorderSteps(taskId: 42, orderedSteps: [step])
                default: await store.deleteStep(step)
                }
            }
            await gate.waitUntilEntered()
            await store.openTask(task(id: 43, boardId: 1, workspaceId: 5, workspaceName: "Personal", columnName: "Open"))
            let latestSteps = store.selectedTaskSteps
            await gate.resume(); await held.value
            XCTAssertEqual(store.selectedTask?.id, 43)
            XCTAssertEqual(store.selectedTaskSteps, latestSteps)
            XCTAssertEqual(api.saveStepCalls + api.reorderCalls + api.deleteStepCalls, 1)
        }
    }

    func testHostedReorderAcknowledgementSurvivesReadFailureAndDeleteProjectsCounts() async {
        let api = CrossWorkspaceTaskMockAPI(), store = hostedEditorStore(api)
        let current = task(id: 42, boardId: 1, workspaceId: 5, workspaceName: "Personal", columnName: "Open")
        let first = TaskStep(id: 1, taskId: 42, title: "First", isComplete: true, position: 0, completedAt: nil)
        let second = TaskStep(id: 2, taskId: 42, title: "Second", isComplete: false, position: 1, completedAt: nil)
        api.stepsOverride = [first, second]; store.tasks = [current]
        await store.openTask(current)
        api.stepsReadError = APIError.requestFailed(503, "Read unavailable")
        await store.reorderSteps(taskId: 42, orderedSteps: [second, first])
        XCTAssertEqual(store.selectedTaskSteps.map(\.id), [2, 1])
        XCTAssertEqual(store.selectedTaskSteps.map(\.position), [0, 1])
        XCTAssertEqual(store.tasks.first?.steps?.map(\.id), [2, 1])
        await store.deleteStep(store.selectedTaskSteps[1])
        XCTAssertEqual(store.selectedTaskSteps.map(\.id), [2])
        XCTAssertEqual(store.tasks.first?.checklistCount, 1)
        XCTAssertEqual(store.tasks.first?.completedChecklistCount, 0)
        XCTAssertEqual(api.reorderCalls, 1); XCTAssertEqual(api.deleteStepCalls, 1)
        XCTAssertEqual(api.fullBoardLoads + api.fullColumnLoads + api.fullTaskLoads + api.fullListLoads, 0)
    }

    func testHomeTaskRemovalUsesAcknowledgedBoundedCacheProjectionAndKeepsUnrelatedEditor() async {
        let api = WorkspaceAccessMockAPI(mode: .success)
        var first = KanbanTask.blank(boardId: 3, columnName: "Open")
        first.id = 42; first.workspaceId = 5
        var second = first; second.id = 43
        var draft = first; draft.id = 99
        let store = WorkspaceStore(configuration: isolatedWorkspaceConfiguration)
        store.api = api; store.selectedWorkspaceId = 5
        store.tasks = [first, second, draft]; store.selectedTask = draft
        let archived = await store.archiveTask(first, reloadWorkspace: false)
        XCTAssertTrue(archived)
        XCTAssertEqual(store.tasks.map(\.id), [43, 99])
        XCTAssertEqual(store.selectedTask?.id, 99)
        let deleted = await store.deleteTask(second, reloadWorkspace: false)
        XCTAssertTrue(deleted)
        XCTAssertEqual(store.tasks.map(\.id), [99])
        XCTAssertEqual(store.selectedTask?.id, 99)
        XCTAssertEqual(api.archiveTaskCalls, 1)
        XCTAssertEqual(api.deleteTaskCalls, 1)
        XCTAssertEqual(api.boardReads, 0, "Home removal does not rebuild the full workspace graph")
        api.taskRemovalError = APIError.requestFailed(503, "Unavailable")
        let failedDeletion = await store.deleteTask(draft, reloadWorkspace: false)
        XCTAssertFalse(failedDeletion)
        XCTAssertEqual(store.remainingTaskRows([draft, second]), [draft])
        let failed = await store.archiveTask(draft, reloadWorkspace: false)
        XCTAssertFalse(failed)
        XCTAssertEqual(store.tasks.map(\.id), [99])
        XCTAssertEqual(store.selectedTask?.id, 99)
    }

    func testHomeListToggleProjectsAcknowledgementWithoutCompleteListReload() async {
        let api = WorkspaceAccessMockAPI(mode: .success)
        var item = TaskListItem.blank(listId: 2)
        item.id = 42; item.workspaceId = 5
        var saved = item; saved.isCompleted = true
        api.listToggleResponse = saved
        let store = WorkspaceStore(configuration: isolatedWorkspaceConfiguration)
        store.api = api
        store.selectedWorkspaceId = 5
        store.listItemsByList[2] = [item]
        let revision = store.taskDataRevision
        let accepted = await store.toggleListItem(item, reloadCollection: false)
        XCTAssertTrue(accepted)
        XCTAssertEqual(store.listItemsByList[2], [saved])
        XCTAssertEqual(api.listToggleCalls, 1)
        XCTAssertEqual(api.listItemReads, 0)
        XCTAssertGreaterThan(store.taskDataRevision, revision)

        store.listItemsByList[2] = []
        let offPageAccepted = await store.toggleListItem(item, reloadCollection: false)
        XCTAssertTrue(offPageAccepted)
        XCTAssertTrue(store.listItemsByList[2]?.isEmpty == true, "Off-page acknowledgements do not grow global caches")
        XCTAssertEqual(api.listItemReads, 0)
    }

    func testHomeListToggleFailureAndForeignAcknowledgementNeverChangeCachedRows() async {
        let api = WorkspaceAccessMockAPI(mode: .success)
        var item = TaskListItem.blank(listId: 2)
        item.id = 42; item.workspaceId = 5
        let store = WorkspaceStore(configuration: isolatedWorkspaceConfiguration)
        store.api = api; store.selectedWorkspaceId = 5; store.listItemsByList[2] = [item]
        let revision = store.taskDataRevision
        api.listToggleError = APIError.requestFailed(503, "Unavailable")
        let failed = await store.toggleListItem(item, reloadCollection: false)
        XCTAssertFalse(failed)
        XCTAssertEqual(store.listItemsByList[2], [item])
        XCTAssertEqual(store.taskDataRevision, revision)
        api.listToggleError = nil
        var foreign = item; foreign.id = 43; foreign.isCompleted = true
        api.listToggleResponse = foreign
        let mismatched = await store.toggleListItem(item, reloadCollection: false)
        XCTAssertFalse(mismatched)
        XCTAssertEqual(store.listItemsByList[2], [item])
        XCTAssertEqual(store.taskDataRevision, revision)
        XCTAssertEqual(api.listItemReads, 0)
    }

    func testExistingListToggleDefaultStillReloadsTheCompleteList() async {
        let api = WorkspaceAccessMockAPI(mode: .success)
        var item = TaskListItem.blank(listId: 2)
        item.id = 42; item.workspaceId = 5
        var saved = item; saved.isCompleted = true
        api.listToggleResponse = saved; api.listItemResponse = [saved]
        let store = WorkspaceStore(configuration: isolatedWorkspaceConfiguration)
        store.api = api; store.selectedWorkspaceId = 5; store.listItemsByList[2] = [item]
        let accepted = await store.toggleListItem(item)
        XCTAssertTrue(accepted)
        XCTAssertEqual(store.listItemsByList[2], [saved])
        XCTAssertEqual(api.listItemReads, 1)
    }
    #if os(macOS)
    func testRenderedMacEditorRetainsRetryThroughOfflineRevalidation() async throws {
        let (store, api, row) = attachmentRecoveryFixture()
        let gate = SuspendedWorkspaceLoadGate()
        var configuration = store.configuration
        configuration.billing.isEnabled = true
        configuration.billing.mode = .appleBackend
        let overview = BillingOverview(plans: [], status: nil, entitlements: BackendBillingEntitlements(
            productCode: "kanban_tasker", accountId: "fixture", planCode: "personal",
            subscriptionStatus: "active", features: ["workspace_access": .bool(true), "attachments.enabled": .bool(true)]
        ), usageSummary: nil, storageUsage: nil, aiCredits: nil)
        let billing = BillingStore(configuration: configuration, api: api, billingOverviewLoader: { _ in
            await gate.wait()
            throw URLError(.notConnectedToInternet)
        })
        billing.apply(overview: overview)
        _ = await store.revalidateHostedWorkspaceAccess(for: billing.workspaceAccessRefreshRevision)
        let editor = TaskEditorView(presentationMode: .edit(taskID: 1))
            .environment(store).environment(billing).environment(SubscriptionPresentationCoordinator())
            .environment(\.ktPlatformContext, KTPlatformContext(deviceClass: .desktop, layoutWidth: .regular))
        let host = NSHostingView(rootView: editor)
        let window = NSWindow(contentRect: NSRect(x: 100, y: 100, width: 760, height: 780),
                              styleMask: [.titled, .resizable], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = host
        window.makeKeyAndOrderFront(nil)
        defer { window.orderOut(nil); window.contentView = nil; store.closeTaskEditor() }
        try await Task.sleep(for: .milliseconds(300))
        captureMacEditor(host, name: "Mac editor before revalidation")
        let refresh = Task { await billing.refreshOverview(forceRefresh: true) }
        await gate.waitUntilEntered()
        try await Task.sleep(for: .milliseconds(200))
        XCTAssertEqual(store.attachmentUploadRows, [row])
        captureMacEditor(host, name: "Mac editor protected during access check")
        await gate.resume()
        _ = await refresh.value
        try await Task.sleep(for: .milliseconds(200))
        XCTAssertEqual(store.attachmentUploadRows, [row])
        captureMacEditor(host, name: "Mac editor offline")
        billing.apply(overview: overview)
        _ = await store.revalidateHostedWorkspaceAccess(for: billing.workspaceAccessRefreshRevision)
        try await Task.sleep(for: .milliseconds(200))
        XCTAssertTrue(store.isTaskEditorPresented)
        XCTAssertEqual(store.selectedTask?.title, "Unsaved draft")
        XCTAssertEqual(store.attachmentUploadRows, [row])
        captureMacEditor(host, name: "Mac editor restored")
    }

    private func captureMacEditor(_ view: NSView, name: String) {
        view.layoutSubtreeIfNeeded()
        guard let representation = view.bitmapImageRepForCachingDisplay(in: view.bounds) else {
            XCTFail("Editor snapshot unavailable")
            return
        }
        view.cacheDisplay(in: view.bounds, to: representation)
        let image = NSImage(size: view.bounds.size)
        image.addRepresentation(representation)
        let attachment = XCTAttachment(image: image)
        attachment.name = name
        attachment.lifetime = .keepAlways
        add(attachment)
    }
    #endif

    #if os(iOS)
    func testRenderedEditorRetainsDraftAndFailedUploadThroughOfflineRevalidation() async throws {
        let (store, api, row) = attachmentRecoveryFixture()
        let gate = SuspendedWorkspaceLoadGate()
        var configuration = store.configuration
        configuration.billing.isEnabled = true
        configuration.billing.mode = .appleBackend
        let overview = BillingOverview(plans: [], status: nil, entitlements: BackendBillingEntitlements(
            productCode: "kanban_tasker", accountId: "fixture", planCode: "personal",
            subscriptionStatus: "active", features: ["workspace_access": .bool(true), "attachments.enabled": .bool(true)]
        ), usageSummary: nil, storageUsage: nil, aiCredits: nil)
        let billing = BillingStore(configuration: configuration, api: api, billingOverviewLoader: { _ in
            await gate.wait()
            throw URLError(.notConnectedToInternet)
        })
        billing.apply(overview: overview)
        let validated = await store.revalidateHostedWorkspaceAccess(for: billing.workspaceAccessRefreshRevision)
        XCTAssertTrue(validated)
        let editor = TaskEditorView(presentationMode: .edit(taskID: 1))
            .environment(store).environment(billing).environment(SubscriptionPresentationCoordinator())
            .environment(\.ktPlatformContext, KTPlatformContext.current(horizontalSizeClass: .regular))
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let window = UIWindow(windowScene: scene)
        let host = UIHostingController(rootView: editor)
        window.rootViewController = host
        window.makeKeyAndVisible()
        defer { window.isHidden = true; window.rootViewController = nil; store.closeTaskEditor() }
        // SwiftUI's Form mounts its UIKit text controls asynchronously. Wait for
        // the actual field rather than assuming a fixed 300 ms render delay.
        var renderedTitle: UITextView?
        for _ in 0..<40 {
            host.view.layoutIfNeeded()
            renderedTitle = descendants(of: host.view).compactMap { $0 as? UITextView }
                .first { $0.text == "Unsaved draft" }
            if renderedTitle != nil { break }
            try await Task.sleep(for: .milliseconds(100))
        }
        captureEditor(window, name: "Editor title readiness")
        let title = try XCTUnwrap(renderedTitle)
        title.text = "Draft retained after reconnect"
        title.delegate?.textViewDidChange?(title)
        try await Task.sleep(for: .milliseconds(100))
        XCTAssertEqual(store.selectedTask?.title, "Unsaved draft", "Editing must stay local until Save")
        captureEditor(window, name: "Editor before access refresh")

        let refresh = Task { await billing.refreshOverview(forceRefresh: true) }
        await gate.waitUntilEntered()
        try await Task.sleep(for: .milliseconds(200))
        XCTAssertEqual(store.attachmentUploadRows, [row])
        captureEditor(window, name: "Editor protected during access check")
        await gate.resume()
        _ = await refresh.value
        try await Task.sleep(for: .milliseconds(200))
        XCTAssertEqual(store.attachmentUploadRows, [row])
        captureEditor(window, name: "Editor protected while offline")

        billing.apply(overview: overview)
        _ = await store.revalidateHostedWorkspaceAccess(for: billing.workspaceAccessRefreshRevision)
        try await Task.sleep(for: .milliseconds(200))
        let restored = try XCTUnwrap(descendants(of: host.view).compactMap { $0 as? UITextView }
            .first { $0.text == "Draft retained after reconnect" })
        XCTAssertTrue(restored === title, "Access checks must not remount the draft editor")
        XCTAssertEqual(store.attachmentUploadRows, [row])
        XCTAssertTrue(store.isTaskEditorPresented)
        captureEditor(window, name: "Editor restored with unsaved draft and retry")
    }

    private func descendants(of view: UIView) -> [UIView] {
        [view] + view.subviews.flatMap { descendants(of: $0) }
    }

    private func captureEditor(_ window: UIWindow, name: String) {
        window.layoutIfNeeded()
        let image = UIGraphicsImageRenderer(bounds: window.bounds).image { _ in
            window.drawHierarchy(in: window.bounds, afterScreenUpdates: true)
        }
        let attachment = XCTAttachment(image: image)
        attachment.name = name
        attachment.lifetime = .keepAlways
        add(attachment)
    }
    #endif

    func testRetryAvailabilityUpdatesWhenAccessReturnsWithoutEditingTheTask() async {
        let (store, _, row) = attachmentRecoveryFixture()
        store.reconcileTaskAttachmentAccess(.checking)
        let restored = expectation(description: "Retry becomes available after the access check")
        withObservationTracking {
            XCTAssertFalse(store.canRetryAttachmentUpload(row))
        } onChange: { restored.fulfill() }
        store.reconcileTaskAttachmentAccess(.allowed)
        await fulfillment(of: [restored], timeout: 0.5)
        XCTAssertTrue(store.canRetryAttachmentUpload(row))
        XCTAssertEqual(store.attachmentUploadRows, [row])
    }

    func testAttachmentRetrySurvivesTemporaryAccessChangesAndCoalescesTaps() async throws {
        let (store, api, row) = attachmentRecoveryFixture()
        for access in [BillingFeatureAccess.checking, .unavailable] {
            store.reconcileTaskAttachmentAccess(access)
            store.retryAttachmentUpload(row)
            store.startAttachmentUploads([row.source])
            XCTAssertEqual(store.attachmentUploadRows, [row])
            XCTAssertTrue(store.isTaskEditorPresented)
            XCTAssertEqual(store.selectedTask?.title, "Unsaved draft")
            XCTAssertTrue(api.attachmentUploadRequests.isEmpty)
        }
        store.reconcileTaskAttachmentAccess(.allowed)
        store.retryAttachmentUpload(row)
        store.retryAttachmentUpload(row)
        XCTAssertEqual(store.attachmentUploadRows.count, 1)
        XCTAssertEqual(store.attachmentUploadRows.first?.source, row.source)
        await assertEventually { api.attachmentUploadRequests.count == 1 && store.attachmentUploadRows.first?.status == .failed }
        XCTAssertEqual(api.attachmentUploadRequests.count, 1)
        XCTAssertNotNil(store.attachmentUploadRows.first?.errorMessage)
        store.closeTaskEditor()
    }

    func testAttachmentSourcesClearOnConfirmedFeatureLossAndCannotRestartStaleRetry() {
        let (store, api, row) = attachmentRecoveryFixture()
        store.reconcileTaskAttachmentAccess(.requiresPersonal)
        XCTAssertTrue(store.attachmentUploadRows.isEmpty)
        XCTAssertTrue(store.isTaskEditorPresented, "Free Cloud can still edit a task")
        store.reconcileTaskAttachmentAccess(.allowed)
        store.retryAttachmentUpload(row)
        XCTAssertTrue(store.attachmentUploadRows.isEmpty)
        XCTAssertTrue(api.attachmentUploadRequests.isEmpty)
    }

    func testClosingEditorResetsAttachmentAuthorizationAndSources() {
        let (store, api, row) = attachmentRecoveryFixture()
        store.closeTaskEditor()
        store.selectedTask = task(id: 2, boardId: 1, workspaceId: 5, workspaceName: "Personal")
        store.selectedTaskWorkspaceId = 5
        store.isTaskEditorPresented = true
        store.startAttachmentUploads([row.source])
        XCTAssertTrue(store.attachmentUploadRows.isEmpty)
        XCTAssertTrue(api.attachmentUploadRequests.isEmpty)
    }

    func testExplicitWorkspaceRetryWithUnchangedBillingRevisionRetainsEditorAndUpload() async {
        let (store, _, row) = attachmentRecoveryFixture()
        _ = await store.revalidateHostedWorkspaceAccess(for: 23)
        store.workspaceBootstrapState = .failed(message: "Temporary network failure")
        let recovered = await store.retryHostedWorkspaceAccess(billingIsEnabled: true, force: true) {
            .allowed(revision: 23)
        }
        XCTAssertTrue(recovered)
        XCTAssertEqual(store.workspaceBootstrapState, .ready)
        XCTAssertTrue(store.isTaskEditorPresented)
        XCTAssertEqual(store.selectedTask?.title, "Unsaved draft")
        XCTAssertEqual(store.attachmentUploadRows, [row])
    }

    func testSignOutClearsAttachmentRetrySources() async {
        let (store, _, _) = attachmentRecoveryFixture()
        store.authService = MutableAuthService(isAuthenticated: true)
        await store.signOut()
        XCTAssertTrue(store.attachmentUploadRows.isEmpty)
        XCTAssertNil(store.selectedTask)
        XCTAssertFalse(store.isTaskEditorPresented)
    }

    func testUploadSessionReturningDuringRevalidationCannotStartTransfer() async {
        let (store, api, row) = attachmentRecoveryFixture()
        let gate = SuspendedWorkspaceLoadGate()
        api.attachmentUploadGate = gate
        store.retryAttachmentUpload(row)
        await gate.waitUntilEntered()
        store.reconcileTaskAttachmentAccess(.checking)
        await gate.resume()
        await assertEventually { store.attachmentUploadRows.first?.status == .failed }
        XCTAssertEqual(api.canceledAttachmentIDs, [401])
        XCTAssertEqual(api.completedAttachmentIDs, [])
        XCTAssertEqual(store.attachmentUploadRows.first?.source, row.source)
        XCTAssertEqual(store.attachmentUploadRows.first?.errorMessage,
                       "Access needs to be verified. Retry after your connection returns.")
        store.closeTaskEditor()
    }

    func testLateUploadSessionAfterConfirmedDenialCannotRestoreClearedRows() async {
        let (store, api, row) = attachmentRecoveryFixture()
        let gate = SuspendedWorkspaceLoadGate()
        api.attachmentUploadGate = gate
        store.retryAttachmentUpload(row)
        await gate.waitUntilEntered()
        store.reconcileTaskAttachmentAccess(.requiresPersonal)
        await gate.resume()
        await assertEventually { api.canceledAttachmentIDs == [401] }
        XCTAssertTrue(store.attachmentUploadRows.isEmpty)
        XCTAssertTrue(store.selectedTaskAttachments.isEmpty)
        XCTAssertTrue(api.completedAttachmentIDs.isEmpty)
    }

    private func attachmentRecoveryFixture() -> (WorkspaceStore, CrossWorkspaceTaskMockAPI, TaskAttachmentUploadRow) {
        let store = WorkspaceStore(configuration: isolatedWorkspaceConfiguration)
        let api = CrossWorkspaceTaskMockAPI()
        store.api = api
        store.authService = MutableAuthService(isAuthenticated: true)
        store.isSignedIn = true
        store.selectedWorkspaceId = 5
        store.selectedTaskWorkspaceId = 5
        store.selectedTask = task(id: 1, boardId: 1, workspaceId: 5, workspaceName: "Personal")
        store.selectedTask?.title = "Unsaved draft"
        store.isTaskEditorPresented = true
        let source = AttachmentUploadSource(fileURL: URL(fileURLWithPath: "/unused-test-source.txt"),
                                            fileName: "Retry.txt", contentType: "text/plain", sizeBytes: 10)
        let row = TaskAttachmentUploadRow(clientUploadId: UUID().uuidString, source: source,
                                         status: .failed, progress: 0, errorMessage: "Offline")
        store.attachmentUploadRows = [row]
        store.reconcileTaskAttachmentAccess(.allowed)
        return (store, api, row)
    }

    private func assertEventually(_ condition: @MainActor () -> Bool, file: StaticString = #filePath, line: UInt = #line) async {
        for _ in 0..<100 {
            if condition() { return }
            try? await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertTrue(condition(), file: file, line: line)
    }

    func testSaveBoardReportsSuccessAndMergesConfirmedBoardImmediately() async {
        let api = CrossWorkspaceTaskMockAPI()
        let store = WorkspaceStore(configuration: isolatedWorkspaceConfiguration)
        store.api = api
        store.isSignedIn = true
        store.selectedWorkspaceId = 5

        let didSave = await store.saveBoard(
            board(id: 1, workspaceId: 5, name: "Renamed Board")
        )

        XCTAssertTrue(didSave)
        XCTAssertEqual(api.savedBoardIDs, [1])
        XCTAssertEqual(store.boards.first(where: { $0.id == 1 })?.name, "Renamed Board")
        XCTAssertEqual(store.selectedBoardId, 1)
        XCTAssertNil(store.errorMessage)
    }

    func testSaveBoardReportsFailureWithoutClaimingCompletion() async {
        let api = CrossWorkspaceTaskMockAPI()
        api.boardSaveError = TestError.unimplemented
        let store = WorkspaceStore(configuration: isolatedWorkspaceConfiguration)
        store.api = api
        store.isSignedIn = true
        store.selectedWorkspaceId = 5

        let didSave = await store.saveBoard(
            board(id: 0, workspaceId: 5, name: "Failed Board")
        )

        XCTAssertFalse(didSave)
        XCTAssertEqual(api.savedBoardIDs, [0])
        XCTAssertNotNil(store.errorMessage)
    }

    func testSaveBoardDoesNotWaitForColumnReconciliation() async {
        let gate = SuspendedWorkspaceLoadGate()
        let api = CrossWorkspaceTaskMockAPI()
        api.columnLoadGate = gate
        let store = WorkspaceStore(configuration: isolatedWorkspaceConfiguration)
        store.api = api
        store.isSignedIn = true
        store.selectedWorkspaceId = 5

        let didSave = await store.saveBoard(
            board(id: 1, workspaceId: 5, name: "Responsive Save")
        )

        XCTAssertTrue(didSave)
        XCTAssertEqual(store.boards.first(where: { $0.id == 1 })?.name, "Responsive Save")
        await gate.waitUntilEntered()
        await gate.resume()
    }

    func testApplyingUnchangedConfigurationDoesNotResetAuthenticatedWorkspaceState() {
        let configuration = isolatedWorkspaceConfiguration
        let store = WorkspaceStore(configuration: configuration)
        let originalAPI = store.api as AnyObject
        store.isSignedIn = true
        store.hasCompletedAuthRestore = true
        store.workspaceBootstrapState = .ready
        store.hasCompletedInitialAccessCheck = true

        store.applyConfiguration(configuration)

        XCTAssertTrue(store.api as AnyObject === originalAPI)
        XCTAssertTrue(store.isSignedIn)
        XCTAssertTrue(store.hasCompletedAuthRestore)
        XCTAssertEqual(store.workspaceBootstrapState, .ready)
        XCTAssertTrue(store.hasCompletedInitialAccessCheck)
    }

    func testWorkspaceRefreshCannotRestorePreviousAccountDataAfterSignOut() async {
        let gate = SuspendedWorkspaceLoadGate()
        let api = WorkspaceAccessMockAPI(mode: .success)
        api.workspaceLoadGate = gate
        let auth = MutableAuthService(isAuthenticated: true)
        let store = WorkspaceStore(configuration: isolatedWorkspaceConfiguration)
        store.api = api
        store.authService = auth
        store.isSignedIn = true

        let refresh = Task { @MainActor in
            await store.refresh()
        }
        guard await awaitWorkspaceGate(gate, completing: refresh) else { return }

        await store.signOut()
        await gate.resume()

        let didRefresh = await refresh.value
        XCTAssertFalse(didRefresh)
        XCTAssertFalse(store.isSignedIn)
        XCTAssertTrue(store.workspaces.isEmpty)
        XCTAssertTrue(store.boards.isEmpty)
        XCTAssertTrue(store.tasks.isEmpty)
    }

    func testSupersededWorkspaceRefreshCannotEraseNewerFailure() async {
        let gate = SuspendedWorkspaceLoadGate()
        let api = WorkspaceAccessMockAPI(mode: .success)
        api.activeWorkspaces = [workspace(id: 5, name: "Previous")]
        api.workspaceLoadGate = gate
        let store = WorkspaceStore(configuration: isolatedWorkspaceConfiguration)
        store.api = api
        store.authService = MutableAuthService(isAuthenticated: true)
        store.isSignedIn = true

        let olderRefresh = Task { @MainActor in
            await store.refresh()
        }
        guard await awaitWorkspaceGate(gate, completing: olderRefresh) else { return }

        api.workspaceLoadGate = nil
        api.activeWorkspaces = nil
        api.mode = .serverError
        let newerRefreshSucceeded = await store.refresh()
        XCTAssertFalse(newerRefreshSucceeded)
        let newerError = try? XCTUnwrap(store.errorMessage)

        await gate.resume()
        let olderRefreshSucceeded = await olderRefresh.value
        XCTAssertFalse(olderRefreshSucceeded)
        XCTAssertEqual(store.errorMessage, newerError)
    }

    func testHostedWorkspaceRevalidationRequiresMatchingSuccessfulBillingRevision() async {
        let api = WorkspaceAccessMockAPI(mode: .success)
        let store = WorkspaceStore(configuration: isolatedWorkspaceConfiguration)
        store.api = api
        store.authService = MutableAuthService(isAuthenticated: true)
        store.isSignedIn = true
        store.selectedWorkspaceId = 5

        XCTAssertEqual(
            store.hostedWorkspaceRevalidationState(for: 7, billingIsEnabled: true),
            .checking
        )

        let didRevalidate = await store.revalidateHostedWorkspaceAccess(for: 7)

        XCTAssertTrue(didRevalidate)
        XCTAssertEqual(store.workspaceBootstrapState, .ready)
        XCTAssertEqual(
            store.hostedWorkspaceRevalidationState(for: 7, billingIsEnabled: true),
            .idle
        )
        XCTAssertEqual(
            store.hostedWorkspaceRevalidationState(for: 8, billingIsEnabled: true),
            .checking
        )
        XCTAssertEqual(
            store.hostedWorkspaceRevalidationState(for: 8, billingIsEnabled: false),
            .idle
        )
        XCTAssertEqual(api.workspaceSelectionReadCount, 1)
        XCTAssertEqual(api.workspaceCatalogReadCount, 1)
        XCTAssertEqual(store.selectedWorkspace?.id, 5)
        XCTAssertEqual(api.workspacePointReadCount, 0, "The cold switcher page already proved this selection")
        XCTAssertEqual(api.getWorkspacesCallCount, 0)

        await store.loadWorkspaceDiscovery(query: "", archive: .active)
        XCTAssertEqual(api.workspaceCatalogReadCount, 2)
        XCTAssertEqual(api.workspacePointReadCount, 1, "Explicit refresh must still reauthorize the selected workspace")
        XCTAssertEqual(store.selectedWorkspace?.id, 5)
    }

    func testHostedWorkspaceRevalidationSkipsCompletedSuccessfulRevisionWhenNotForced() async {
        let api = WorkspaceAccessMockAPI(mode: .success)
        let store = WorkspaceStore(configuration: isolatedWorkspaceConfiguration)
        store.api = api
        store.authService = MutableAuthService(isAuthenticated: true)
        store.isSignedIn = true
        store.selectedWorkspaceId = 5

        let first = await store.revalidateHostedWorkspaceAccess(for: 8)
        let second = await store.revalidateHostedWorkspaceAccess(for: 8)

        XCTAssertTrue(first)
        XCTAssertTrue(second)
        XCTAssertEqual(api.workspaceSelectionReadCount, 1)
        XCTAssertEqual(api.getWorkspacesCallCount, 0)
    }

    func testTodayRetainsSameVerifiedWorkspaceAcrossBothHalvesOfWarmCheck() async {
        let api = WorkspaceAccessMockAPI(mode: .success)
        let store = WorkspaceStore(configuration: isolatedWorkspaceConfiguration)
        store.api = api
        store.authService = MutableAuthService(isAuthenticated: true)
        store.isSignedIn = true
        store.selectedWorkspaceId = 5
        XCTAssertFalse(store.mayKeepTodayMounted(during: .checking, warmBillingRead: true, revision: 9))
        _ = await store.revalidateHostedWorkspaceAccess(for: 9)
        XCTAssertTrue(store.mayKeepTodayMounted(during: .checking, warmBillingRead: true, revision: 9))
        let gate = SuspendedWorkspaceLoadGate()
        api.workspaceLoadGate = gate
        let check = Task { await store.revalidateHostedWorkspaceAccess(for: 9, force: true) }
        guard await awaitWorkspaceGate(gate, completing: check) else { return }
        XCTAssertTrue(store.mayKeepTodayMounted(during: .allowed, warmBillingRead: false, revision: 9))
        XCTAssertFalse(store.mayKeepTodayMounted(during: .requiresPersonal, warmBillingRead: false, revision: 9))
        XCTAssertFalse(store.mayKeepTodayMounted(during: .allowed, warmBillingRead: false, revision: 10))
        store.selectedWorkspaceId = 88
        XCTAssertFalse(store.mayKeepTodayMounted(during: .allowed, warmBillingRead: false, revision: 9))
        await gate.resume()
        _ = await check.value
    }

    func testHostedWorkspaceRevalidationForceReloadsCompletedSuccessfulRevision() async {
        let api = WorkspaceAccessMockAPI(mode: .success)
        let store = WorkspaceStore(configuration: isolatedWorkspaceConfiguration)
        store.api = api
        store.authService = MutableAuthService(isAuthenticated: true)
        store.isSignedIn = true
        store.selectedWorkspaceId = 5

        let first = await store.revalidateHostedWorkspaceAccess(for: 9)
        let forced = await store.revalidateHostedWorkspaceAccess(
            for: 9,
            force: true
        )
        let completed = await store.revalidateHostedWorkspaceAccess(for: 9)

        XCTAssertTrue(first)
        XCTAssertTrue(forced)
        XCTAssertTrue(completed)
        XCTAssertEqual(api.workspaceSelectionReadCount, 2)
        XCTAssertEqual(api.getWorkspacesCallCount, 0)
    }

    func testHostedWorkspaceRevalidationLoadsEachNewRevisionOnlyOnce() async {
        let api = WorkspaceAccessMockAPI(mode: .success)
        let store = WorkspaceStore(configuration: isolatedWorkspaceConfiguration)
        store.api = api
        store.authService = MutableAuthService(isAuthenticated: true)
        store.isSignedIn = true
        store.selectedWorkspaceId = 5

        let firstRevision = await store.revalidateHostedWorkspaceAccess(for: 21)
        let secondRevision = await store.revalidateHostedWorkspaceAccess(for: 22)
        let repeatedSecondRevision = await store.revalidateHostedWorkspaceAccess(for: 22)

        XCTAssertTrue(firstRevision)
        XCTAssertTrue(secondRevision)
        XCTAssertTrue(repeatedSecondRevision)
        XCTAssertEqual(api.workspaceSelectionReadCount, 2)
        XCTAssertEqual(api.getWorkspacesCallCount, 0)
    }

    func testHostedWorkspaceRevalidationRetriesFailedRevisionWithoutForce() async {
        let api = WorkspaceAccessMockAPI(mode: .serverError)
        let store = WorkspaceStore(configuration: isolatedWorkspaceConfiguration)
        store.api = api
        store.authService = MutableAuthService(isAuthenticated: true)
        store.isSignedIn = true
        store.selectedWorkspaceId = 5

        let failed = await store.revalidateHostedWorkspaceAccess(for: 23)
        api.mode = .success
        let recovered = await store.revalidateHostedWorkspaceAccess(for: 23)
        let completed = await store.revalidateHostedWorkspaceAccess(for: 23)

        XCTAssertFalse(failed)
        XCTAssertTrue(recovered)
        XCTAssertTrue(completed)
        XCTAssertEqual(api.workspaceSelectionReadCount, 2)
        XCTAssertEqual(api.getWorkspacesCallCount, 0)
    }

    func testBillingSignalDoesNotImmediatelyRetryFailedWorkspaceRevision() async {
        let api = WorkspaceAccessMockAPI(mode: .serverError)
        let store = WorkspaceStore(configuration: isolatedWorkspaceConfiguration)
        store.api = api
        store.authService = MutableAuthService(isAuthenticated: true)
        store.isSignedIn = true
        store.selectedWorkspaceId = 5

        let failed = await store.revalidateHostedWorkspaceAccess(for: 24)
        api.mode = .success
        let repeatedSignal = await store.revalidateHostedWorkspaceAccessAfterBillingSignal(
            for: 24
        )
        let explicitRetry = await store.revalidateHostedWorkspaceAccess(
            for: 24,
            force: true
        )

        XCTAssertFalse(failed)
        XCTAssertFalse(repeatedSignal)
        XCTAssertTrue(explicitRetry)
        XCTAssertEqual(api.workspaceSelectionReadCount, 2)
        XCTAssertEqual(api.getWorkspacesCallCount, 0)
    }

    func testBillingSignalLoadsNewRevisionAfterEarlierRevisionFailed() async {
        let api = WorkspaceAccessMockAPI(mode: .serverError)
        let store = WorkspaceStore(configuration: isolatedWorkspaceConfiguration)
        store.api = api
        store.authService = MutableAuthService(isAuthenticated: true)
        store.isSignedIn = true
        store.selectedWorkspaceId = 5

        let failed = await store.revalidateHostedWorkspaceAccess(for: 25)
        api.mode = .success
        let newRevision = await store.revalidateHostedWorkspaceAccessAfterBillingSignal(
            for: 26
        )
        let repeatedSignal = await store.revalidateHostedWorkspaceAccessAfterBillingSignal(
            for: 26
        )

        XCTAssertFalse(failed)
        XCTAssertTrue(newRevision)
        XCTAssertTrue(repeatedSignal)
        XCTAssertEqual(api.workspaceSelectionReadCount, 2)
        XCTAssertEqual(api.getWorkspacesCallCount, 0)
    }

    func testBillingSignalReusesAuthoritativeWorkspaceSubscriptionDenial() async {
        let api = WorkspaceAccessMockAPI(mode: .workspaceAccessRequired)
        let store = WorkspaceStore(configuration: isolatedWorkspaceConfiguration)
        store.api = api
        store.authService = MutableAuthService(isAuthenticated: true)
        store.isSignedIn = true
        store.selectedWorkspaceId = 5

        let denied = await store.revalidateHostedWorkspaceAccess(for: 28)
        let repeatedSignal = await store.revalidateHostedWorkspaceAccessAfterBillingSignal(
            for: 28
        )

        XCTAssertFalse(denied)
        XCTAssertTrue(repeatedSignal)
        XCTAssertEqual(api.workspaceSelectionReadCount, 1)
        XCTAssertEqual(api.getWorkspacesCallCount, 0)
        guard case .subscriptionRequired = store.workspaceAccessState else {
            return XCTFail("Expected the authoritative subscription requirement to remain visible.")
        }
    }

    func testBillingSignalFollowUpJoinsThenDoesNotRepeatFailedWorkspaceLoad() async {
        let gate = SuspendedWorkspaceLoadGate()
        let api = WorkspaceAccessMockAPI(mode: .serverError)
        api.workspaceLoadGate = gate
        let store = WorkspaceStore(configuration: isolatedWorkspaceConfiguration)
        store.api = api
        store.authService = MutableAuthService(isAuthenticated: true)
        store.isSignedIn = true
        store.selectedWorkspaceId = 5
        let coordinator = WorkspaceAccessRefreshCoordinator()
        coordinator.align(toAccountSessionGeneration: store.accountSessionGeneration)

        let foreground = Task { @MainActor in
            await coordinator.refresh(trigger: .foreground) {
                await store.revalidateHostedWorkspaceAccess(for: 27)
            }
        }
        guard await awaitWorkspaceGate(gate, completing: foreground) else { return }
        let billingSignal = Task { @MainActor in
            await coordinator.refresh(trigger: .billingRevision(27)) {
                await store.revalidateHostedWorkspaceAccessAfterBillingSignal(for: 27)
            }
        }
        await Task.yield()

        await gate.resume()
        let results = await (foreground.value, billingSignal.value)

        XCTAssertFalse(results.0)
        XCTAssertFalse(results.1)
        XCTAssertEqual(api.workspaceSelectionReadCount, 1)
        XCTAssertEqual(api.getWorkspacesCallCount, 0)
        guard case .failed = store.hostedWorkspaceRevalidationState(
            for: 27,
            billingIsEnabled: true
        ) else {
            return XCTFail("Expected the failed revision to remain available for explicit retry.")
        }
    }

    func testHostedWorkspaceRevalidationCoalescesForcedCallerIntoActiveFlight() async {
        let gate = SuspendedWorkspaceLoadGate()
        let api = WorkspaceAccessMockAPI(mode: .success)
        api.workspaceLoadGate = gate
        let store = WorkspaceStore(configuration: isolatedWorkspaceConfiguration)
        store.api = api
        store.authService = MutableAuthService(isAuthenticated: true)
        store.isSignedIn = true
        store.selectedWorkspaceId = 5

        let first = Task { @MainActor in
            await store.revalidateHostedWorkspaceAccess(for: 11)
        }
        guard await awaitWorkspaceGate(gate, completing: first) else { return }
        let second = Task { @MainActor in
            await store.revalidateHostedWorkspaceAccess(
                for: 11,
                force: true
            )
        }
        await Task.yield()

        XCTAssertEqual(
            store.hostedWorkspaceRevalidationState(for: 11, billingIsEnabled: true),
            .checking
        )

        await gate.resume()
        let results = await (first.value, second.value)

        XCTAssertTrue(results.0)
        XCTAssertTrue(results.1)
        XCTAssertEqual(
            store.hostedWorkspaceRevalidationState(for: 11, billingIsEnabled: true),
            .idle
        )
        XCTAssertEqual(api.workspaceSelectionReadCount, 1)
        XCTAssertEqual(api.getWorkspacesCallCount, 0)
    }

    func testHostedWorkspaceRevalidationKeepsGenericFailureBehindUnavailableGate() async {
        let store = WorkspaceStore(configuration: isolatedWorkspaceConfiguration)
        store.api = WorkspaceAccessMockAPI(mode: .serverError)
        store.authService = MutableAuthService(isAuthenticated: true)
        store.isSignedIn = true

        let didRevalidate = await store.revalidateHostedWorkspaceAccess(for: 13)

        XCTAssertFalse(didRevalidate)
        guard case .failed(let message) = store.hostedWorkspaceRevalidationState(
            for: 13,
            billingIsEnabled: true
        ) else {
            return XCTFail("Expected workspace revalidation failure.")
        }
        XCTAssertFalse(message.isEmpty)
        XCTAssertNil(store.errorMessage)
        XCTAssertEqual(store.workspaceAccessState, .available)
    }

    func testHostedWorkspaceRevalidationRevealsOnlyAuthoritativeAccessDenial() async {
        let store = WorkspaceStore(configuration: isolatedWorkspaceConfiguration)
        store.api = WorkspaceAccessMockAPI(mode: .workspaceAccessRequired)
        store.authService = MutableAuthService(isAuthenticated: true)
        store.isSignedIn = true

        let didRevalidate = await store.revalidateHostedWorkspaceAccess(for: 17)

        XCTAssertFalse(didRevalidate)
        XCTAssertEqual(
            store.hostedWorkspaceRevalidationState(for: 17, billingIsEnabled: true),
            .idle
        )
        guard case .subscriptionRequired = store.workspaceAccessState else {
            return XCTFail("Expected authoritative subscription requirement.")
        }
        XCTAssertNil(store.errorMessage)
    }

    func testHostedWorkspaceRevalidationReturnsFalseWhenSignOutInvalidatesItsFlight() async {
        let gate = SuspendedWorkspaceLoadGate()
        let api = WorkspaceAccessMockAPI(mode: .success)
        api.workspaceLoadGate = gate
        let auth = MutableAuthService(isAuthenticated: true)
        let store = WorkspaceStore(configuration: isolatedWorkspaceConfiguration)
        store.api = api
        store.authService = auth
        store.isSignedIn = true

        let revalidation = Task { @MainActor in
            await store.revalidateHostedWorkspaceAccess(for: 19)
        }
        guard await awaitWorkspaceGate(gate, completing: revalidation) else { return }

        await store.signOut()
        await gate.resume()

        let didRevalidate = await revalidation.value
        XCTAssertFalse(didRevalidate)
        XCTAssertFalse(store.isSignedIn)
        XCTAssertNotEqual(store.workspaceBootstrapState, .ready)
    }

    func testSuspendedAuthenticationRestoreCannotUndoSignOut() async {
        let gate = SuspendedWorkspaceLoadGate()
        let auth = MutableAuthService(isAuthenticated: true)
        // A legacy stored session has no account identity until the held restore completes.
        auth.currentUser = nil
        auth.restoreStoredSessionResult = true
        auth.restoreGate = gate
        let store = WorkspaceStore(configuration: isolatedWorkspaceConfiguration, deletionRecoveryAccountLoader: { _ in nil })
        store.authService = auth

        let restore = Task { @MainActor in
            await store.restoreAuthenticationSession()
        }
        guard await awaitWorkspaceGate(gate, completing: restore) else { return }

        await store.signOut()
        await gate.resume()
        await restore.value

        XCTAssertFalse(store.isSignedIn)
        XCTAssertTrue(store.workspaces.isEmpty)
        XCTAssertTrue(store.tasks.isEmpty)
    }

    private func awaitWorkspaceGate<Value: Sendable>(
        _ gate: SuspendedWorkspaceLoadGate,
        completing task: Task<Value, Never>,
        file: StaticString = #filePath,
        line: UInt = #line
    ) async -> Bool {
        do {
            try await gate.waitUntilEntered(before: ContinuousClock.now.advanced(by: .seconds(5)))
            return true
        } catch {
            XCTFail("Workspace fixture did not enter its owned request gate.", file: file, line: line)
            task.cancel()
            await gate.resume()
            _ = await task.value
            return false
        }
    }

    func testKoraCoordinatorReusesModelAcrossPresentations() {
        let coordinator = KoraPresentationCoordinator()
        let originalModel = coordinator.viewModel

        coordinator.present()
        coordinator.dismiss()
        coordinator.present()

        XCTAssertTrue(coordinator.viewModel === originalModel)
        XCTAssertTrue(coordinator.isPresented)
    }

    func testKoraCoordinatorAppliesContextOnlyToIdleConversation() {
        let coordinator = KoraPresentationCoordinator()

        coordinator.present(boardId: 12)
        XCTAssertEqual(coordinator.viewModel.selectedBoardId, 12)

        coordinator.dismiss()
        coordinator.viewModel.messages = [AiChatMessage(role: .user, content: "Keep planning")]
        coordinator.present(boardId: 99)

        XCTAssertEqual(coordinator.viewModel.selectedBoardId, 12)
    }

    func testKoraCoordinatorAllBoardsClearsIdleBoardContext() {
        let coordinator = KoraPresentationCoordinator()
        coordinator.viewModel.selectedBoardId = 12

        coordinator.present()

        XCTAssertNil(coordinator.viewModel.selectedBoardId)
    }

    func testKoraCoordinatorResetReplacesSessionAndDismisses() {
        let coordinator = KoraPresentationCoordinator()
        let originalModel = coordinator.viewModel
        coordinator.present(boardId: 12)
        coordinator.viewModel.input = "Draft"

        coordinator.reset()

        XCTAssertFalse(coordinator.viewModel === originalModel)
        XCTAssertFalse(coordinator.isPresented)
        XCTAssertNil(coordinator.viewModel.selectedBoardId)
        XCTAssertTrue(coordinator.viewModel.input.isEmpty)
    }

    func testKoraCoordinatorPreservesStateForTemporaryAccessChanges() {
        let coordinator = KoraPresentationCoordinator()
        coordinator.viewModel.input = "Keep this draft"
        coordinator.viewModel.messages = Self.koraUIMessages(
            user: "Question",
            assistant: "Answer"
        )

        coordinator.reconcileAccess(.checking, defersAuthoritativeCleanup: false)
        coordinator.reconcileAccess(.unavailable, defersAuthoritativeCleanup: false)

        XCTAssertEqual(coordinator.viewModel.input, "Keep this draft")
        XCTAssertEqual(coordinator.viewModel.messages.count, 2)
    }

    func testKoraCoordinatorDefersThenAppliesAuthoritativeDenialCleanup() {
        let coordinator = KoraPresentationCoordinator()
        coordinator.viewModel.input = "Keep while Plans is open"
        coordinator.viewModel.messages = Self.koraUIMessages(
            user: "Question",
            assistant: "Answer"
        )

        coordinator.reconcileAccess(.requiresPersonal, defersAuthoritativeCleanup: true)

        XCTAssertEqual(coordinator.viewModel.input, "Keep while Plans is open")
        XCTAssertEqual(coordinator.viewModel.messages.count, 2)

        coordinator.reconcileAccess(.requiresPersonal, defersAuthoritativeCleanup: false)

        XCTAssertTrue(coordinator.viewModel.input.isEmpty)
        XCTAssertTrue(coordinator.viewModel.messages.isEmpty)
    }

    func testAiChatHistoryCheckingPreservesActiveTranscriptAndDraft() async {
        let api = WorkspaceAccessMockAPI(mode: .success)
        let store = WorkspaceStore(configuration: isolatedWorkspaceConfiguration)
        store.api = api
        store.selectedWorkspaceId = 5
        let billing = BillingStore(configuration: testConfiguration(billingMode: .appleBackend))
        let detail = koraConversationDetail(id: 42, title: "Existing chat")
        let viewModel = AIChatViewModel()
        viewModel.conversations = [detail.summary]
        viewModel.selectedConversation = detail.summary
        viewModel.messages = Self.koraUIMessages(user: "Question", assistant: "Answer")
        viewModel.input = "Keep this draft"

        await viewModel.loadConversations(using: store, billing: billing, force: true)

        XCTAssertEqual(api.getConversationsCallCount, 0)
        XCTAssertEqual(viewModel.conversations, [detail.summary])
        XCTAssertEqual(viewModel.selectedConversation, detail.summary)
        XCTAssertEqual(viewModel.messages.map(\.content), ["Question", "Answer"])
        XCTAssertEqual(viewModel.input, "Keep this draft")
        XCTAssertFalse(viewModel.hasLoadedConversationHistory)
    }

    func testAiChatSuccessfulEmptyHistoryLoadsOnlyOnceWithoutForce() async {
        let api = WorkspaceAccessMockAPI(mode: .success)
        let store = WorkspaceStore(configuration: isolatedWorkspaceConfiguration)
        store.api = api
        store.selectedWorkspaceId = 5
        let viewModel = AIChatViewModel()

        await viewModel.loadConversations(using: store)
        await viewModel.loadConversations(using: store)

        XCTAssertTrue(viewModel.hasLoadedConversationHistory)
        XCTAssertEqual(api.getConversationsCallCount, 1)
    }

    func testHostedAiQuoteUsesBoundedContextRatherThanLoadedWorkspaceArrays() async {
        let api = WorkspaceAccessMockAPI(mode: .success), store = hostedAiStore(api)
        api.aiContextResponse = hostedAiContext()
        let viewModel = AIChatViewModel(allowsSharing: { _ in true }); viewModel.input = "Estimate this request"
        await viewModel.refreshQuote(using: store)
        XCTAssertEqual(api.aiContextCallCount, 1); XCTAssertEqual(api.boardReads, 0)
        XCTAssertEqual(api.aiContextScopes.first?.0, 5)
        XCTAssertTrue(api.quotedRequests.first?.messages.first?.content.contains("Authoritative board") == true)
        XCTAssertTrue(api.quotedRequests.first?.messages.first?.content.contains("Showing 1 of 2500") == true)
        XCTAssertEqual(viewModel.usageQuote?.estimatedQuantity, 10)
        XCTAssertTrue(store.boards.isEmpty); XCTAssertTrue(store.tasks.isEmpty)
    }

    func testHostedAiSendUsesExactlySameBoundedContextForQuoteAndConversation() async {
        let api = WorkspaceAccessMockAPI(mode: .success), store = hostedAiStore(api)
        api.aiContextResponse = hostedAiContext()
        let viewModel = AIChatViewModel(allowsSharing: { _ in true }); viewModel.selectedBoardId = 7; viewModel.input = "What is due today?"
        await viewModel.send(using: store)
        XCTAssertEqual(api.aiContextCallCount, 1); XCTAssertEqual(api.quoteCallCount, 1)
        XCTAssertEqual(api.sendConversationMessageCallCount, 1); XCTAssertEqual(api.aiContextScopes.first?.1, 7)
        XCTAssertEqual(api.quotedRequests.first?.messages.first?.content, api.sentRequests.first?.contextMessages.first?.content)
        XCTAssertEqual(api.quotedRequests.first?.boardId, "7"); XCTAssertFalse(viewModel.isBusy)
        XCTAssertEqual(api.conversationPageRequests.first?.pageSize, 50)
        XCTAssertEqual(api.getConversationCallCount, 0, "The known exchange must not drain a complete conversation")
    }

    func testBoundedAiFixturePreservesInt64PagesCountsAndQuotePolicy() async throws {
        let api = WorkspaceAccessMockAPI(mode: .success)
        let conversationID = Int64(Int32.max) + 100
        var detail = koraConversationDetail(id: conversationID, title: "Bounded fixture")
        let timestamp = Date(timeIntervalSince1970: 1_750_000_000)
        detail.messages = (1...120).map { offset in
            AiConversationMessage(id: Int64(Int32.max) + Int64(offset), conversationId: conversationID,
                role: .user, content: "Message \(offset)", createdAt: timestamp)
        }
        api.conversationDetail = detail
        api.conversationSummaries = [detail.summary,
            koraConversationDetail(id: conversationID + 1, workspaceId: 9, title: "Foreign workspace").summary]

        let history = try await api.getAiConversationPage(workspaceID: 5, page: AiHistoryPageRequest())
        XCTAssertEqual(history.items.map(\.id), [conversationID])
        XCTAssertEqual(history.totalCount, 1)
        let first = try await api.getAiMessagePage(workspaceID: 5, conversationID: conversationID, page: AiHistoryPageRequest())
        XCTAssertEqual(first.items.count, 50)
        XCTAssertEqual(first.totalCount, 120)
        XCTAssertEqual(first.items.first?.id, Int64(Int32.max) + 120)
        let next = try await api.getAiMessagePage(workspaceID: 5, conversationID: conversationID,
            page: AiHistoryPageRequest(cursor: try XCTUnwrap(first.nextCursor), collectionVersion: first.collectionVersion))
        XCTAssertEqual(next.items.count, 50)
        XCTAssertNil(next.totalCount)
        XCTAssertTrue(Set(first.items.map(\.id)).isDisjoint(with: Set(next.items.map(\.id))))
        let newer = try await api.getAiMessagePage(workspaceID: 5, conversationID: conversationID,
            page: AiHistoryPageRequest(beforeID: try XCTUnwrap(next.items.first?.id), collectionVersion: first.collectionVersion))
        XCTAssertEqual(newer.items.map(\.id), first.items.map(\.id))
        let context = try await api.getAiQuoteContext(workspaceID: 5, conversationID: conversationID)
        XCTAssertEqual(context.conversation.id, conversationID)
        XCTAssertEqual(context.messages.count, 80)
        XCTAssertEqual(context.messages.first?.content, "Message 1")
        XCTAssertEqual(context.messages.last?.content, "Message 80")
        XCTAssertEqual(context.historyPolicy, "first-80-created-at-id-v1")
        XCTAssertEqual(api.conversationSummaryReadCount, 1)
        XCTAssertEqual(api.getConversationCallCount, 0, "Bounded summary/context reads must not count as legacy detail reads")
    }

    func testBoundedAiFixtureWriteAdmissionAndSavedPairNeverReplay() async throws {
        let api = WorkspaceAccessMockAPI(mode: .success)
        let create = CreateAiConversationRequest(boardId: nil, title: "Fixture chat")
        do {
            _ = try await api.createAiHistoryConversation(workspaceID: 5, request: create,
                admission: { throw CancellationError() })
            XCTFail("A denied creation admission must not dispatch")
        } catch is CancellationError {
        }
        XCTAssertEqual(api.createConversationCallCount, 0)
        let created = try await api.createAiHistoryConversation(workspaceID: 5, request: create, admission: {})
        XCTAssertTrue(created.messages.isEmpty)
        XCTAssertEqual(api.createConversationCallCount, 1)
        let request = SendAiConversationMessageRequest(content: "Question", clientMessageId: "fixture-request",
            boardId: nil, contextMessages: [])
        do {
            _ = try await api.sendAiExchange(workspaceID: 5, conversationID: 99, request: request,
                admission: { throw CancellationError() })
            XCTFail("A denied admission must not dispatch")
        } catch is CancellationError {
        }
        XCTAssertEqual(api.sendConversationMessageCallCount, 0)
        let pair = try await api.sendAiExchange(workspaceID: 5, conversationID: 99, request: request, admission: {})
        let status = try await api.getAiExchangeStatus(workspaceID: 5, conversationID: 99, clientMessageID: request.clientMessageId)
        XCTAssertEqual(status.state, "completed")
        XCTAssertEqual(status.result?.userMessage.id, pair.userMessage.id)
        XCTAssertEqual(status.result?.assistantMessage.id, pair.assistantMessage.id)
        XCTAssertEqual(api.sendConversationMessageCallCount, 1)
        let foreign = try await api.getAiExchangeStatus(workspaceID: 9, conversationID: 99, clientMessageID: request.clientMessageId)
        XCTAssertNil(foreign.result)
        XCTAssertEqual(api.sendConversationMessageCallCount, 1)
    }

    func testHeldBoundedAiHistoryCannotPublishIntoReplacementWorkspace() async throws {
        let api = WorkspaceAccessMockAPI(mode: .success), store = hostedAiStore(api)
        let gate = SuspendedWorkspaceLoadGate()
        api.conversationSummaries = [koraConversationDetail(id: 42, title: "Old workspace").summary]
        api.conversationListGate = gate
        let viewModel = AIChatViewModel()
        let old = Task { @MainActor in await viewModel.loadConversations(using: store, force: true) }
        do {
            try await gate.waitUntilEntered(before: ContinuousClock.now.advanced(by: .seconds(2)))
        } catch {
            await gate.resume()
            await old.value
            throw error
        }
        store.selectedWorkspaceId = 9
        api.conversationListGate = nil
        api.conversationSummaries = [koraConversationDetail(id: 84, workspaceId: 9, title: "Replacement workspace").summary]
        await viewModel.loadConversations(using: store, force: true)
        await gate.resume()
        await old.value
        XCTAssertEqual(viewModel.conversations.map(\.id), [84])
        XCTAssertEqual(api.conversationPageRequests.count, 2)
        XCTAssertTrue(viewModel.hasLoadedConversationHistory)
    }

    func testHostedAiContextFailureCannotQuoteSendOrEraseDraftAndTranscript() async {
        for status in [403, 429, 503] {
            let api = WorkspaceAccessMockAPI(mode: .success), store = hostedAiStore(api)
            api.aiContextError = APIError.requestFailed(status, "Context unavailable")
            let viewModel = AIChatViewModel(allowsSharing: { _ in true }); viewModel.input = "Preserve my draft"
            await viewModel.loadConversations(using: store)
            viewModel.messages = [AiChatMessage(role: .user, content: "Previous question")]
            await viewModel.send(using: store)
            XCTAssertEqual(api.aiContextCallCount, 1); XCTAssertEqual(api.quoteCallCount, 0)
            XCTAssertEqual(api.createConversationCallCount, 0); XCTAssertEqual(api.sendConversationMessageCallCount, 0)
            XCTAssertEqual(viewModel.input, "Preserve my draft"); XCTAssertEqual(viewModel.messages.first?.content, "Previous question")
            XCTAssertNotNil(viewModel.errorMessage); XCTAssertFalse(viewModel.isBusy)
        }
    }

    func testHeldHostedAiContextCannotQuoteChangedWorkspaceBoardOrInput() async {
        for change in 0..<3 {
            let api = WorkspaceAccessMockAPI(mode: .success), store = hostedAiStore(api), gate = SuspendedWorkspaceLoadGate()
            api.aiContextResponse = hostedAiContext(); api.aiContextGate = gate
            let viewModel = AIChatViewModel(allowsSharing: { _ in true }); viewModel.input = "Original question"
            let quote = Task { await viewModel.refreshQuote(using: store) }; await gate.waitUntilEntered()
            switch change { case 0: store.selectedWorkspaceId = 9; case 1: viewModel.selectedBoardId = 8; default: viewModel.input = "New question" }
            await gate.resume(); await quote.value
            XCTAssertEqual(api.quoteCallCount, 0); XCTAssertNil(viewModel.usageQuote)
        }
    }

    func testHeldHostedAiContextCannotSendAfterAuthoritativeSessionRetirement() async {
        let api = WorkspaceAccessMockAPI(mode: .success), store = hostedAiStore(api), gate = SuspendedWorkspaceLoadGate()
        api.aiContextResponse = hostedAiContext(); api.aiContextGate = gate
        let viewModel = AIChatViewModel(allowsSharing: { _ in true }); viewModel.input = "Original question"
        let send = Task { await viewModel.send(using: store) }; await gate.waitUntilEntered()
        viewModel.clearForAuthoritativeAccessDenial()
        await gate.resume(); await send.value
        XCTAssertEqual(api.quoteCallCount, 0); XCTAssertEqual(api.createConversationCallCount, 0)
        XCTAssertEqual(api.sendConversationMessageCallCount, 0); XCTAssertFalse(viewModel.isBusy)
    }

    func testLocalAiContextPreservesExistingSnapshotWithoutHostedRead() async {
        let api = WorkspaceAccessMockAPI(mode: .success), store = hostedAiStore(api)
        store.configuration.authMode = .localDevelopment
        let viewModel = AIChatViewModel(allowsSharing: { _ in true }); viewModel.input = "Local question"
        await viewModel.refreshQuote(using: store)
        XCTAssertEqual(api.aiContextCallCount, 0); XCTAssertEqual(api.quoteCallCount, 1)
        XCTAssertTrue(api.quotedRequests.first?.messages.first?.content.contains("Context includes all loaded boards.") == true)
    }

    private func hostedAiStore(_ api: WorkspaceAccessMockAPI) -> WorkspaceStore {
        var configuration = isolatedWorkspaceConfiguration; configuration.authMode = .microsoft
        let store = WorkspaceStore(configuration: configuration); store.api = api
        store.isSignedIn = true; store.selectedWorkspaceId = 5
        return store
    }

    func testServerRegionalRejectionAfterAllowedPreflightPreservesDraftAndWithdrawsOffer() async {
        for hosted in [false, true] {
            let api = WorkspaceAccessMockAPI(mode: .success)
            api.aiContextResponse = hostedAiContext()
            api.conversationMessageError = APIError.requestFailed(
                403, "Unavailable", rawBody: #"{"code":"ai_region_unsupported"}"#, path: "api/v1/ai/chat"
            )
            let store = hostedAiStore(api)
            if !hosted { store.configuration.authMode = .localDevelopment }
            let model = AIChatViewModel(allowsSharing: { _ in true })
            model.input = "Keep my draft"

            await model.send(using: store)

            XCTAssertEqual(api.sendConversationMessageCallCount, 1)
            XCTAssertEqual(model.input, "Keep my draft")
            XCTAssertTrue(model.displayedMessages.isEmpty)
            XCTAssertNil(model.pendingExchangeMessage)
            XCTAssertEqual(model.region.decision?.reason, "ai_region_unsupported")
        }
    }

    func testIdlePersonalCreditBalanceSurvivesRepeatedSuspendedRegionReads() async throws {
        let api = WorkspaceAccessMockAPI(mode: .success)
        let store = hostedAiStore(api)
        let region = AiRegionalAvailabilityState()
        let rows = PresentedCreditPacks(accountGeneration: store.accountSessionGeneration,
                                       productIDs: ["pack500", "pack1500"])
        func presentation() -> AICreditSectionPresentation {
            .resolve(access: .allowed, hasProducts: true, region: region.decision)
        }
        XCTAssertFalse(rows.shouldShow(for: presentation(), previous: nil))
        await region.refresh(using: store)
        XCTAssertTrue(rows.shouldShow(for: presentation(), previous: nil))
        for _ in 0..<3 {
            let gate = SuspendedWorkspaceLoadGate()
            api.regionalAvailabilityGate = gate
            let read = Task { await region.refresh(using: store) }
            try await gate.waitUntilEntered(before: .now.advanced(by: .seconds(4)))
            let pending = presentation()
            XCTAssertEqual(pending, .checkingRegion)
            XCTAssertTrue(rows.shouldShow(for: pending, previous: rows))
            XCTAssertFalse(rows.shouldShow(for: pending, previous: nil))
            let balanceVisible = pending.showsBalance(access: .allowed, hasBalance: true)
            XCTAssertTrue(balanceVisible)
            XCTAssertNil(pending.regionNotice(hasVisibleBalance: balanceVisible))
            await gate.resume()
            await read.value
            let current = presentation()
            XCTAssertEqual(current, .allowedWithProducts)
            XCTAssertTrue(rows.shouldShow(for: current, previous: rows))
            XCTAssertTrue(current.showsBalance(access: .allowed, hasBalance: true))
        }
    }

    func testIdleFreeCreditRequirementStaysStableDuringRepeatedRegionReads() async throws {
        let api = WorkspaceAccessMockAPI(mode: .success)
        let store = hostedAiStore(api)
        let region = AiRegionalAvailabilityState()
        func assertFreeRequirement() {
            let state = AICreditSectionPresentation.resolve(access: .requiresPersonal, hasProducts: true,
                                                            region: region.decision)
            XCTAssertEqual(state, .requiresPersonal)
            XCTAssertNil(state.regionNotice(hasVisibleBalance: false))
            XCTAssertFalse(state.showsBalance(access: .requiresPersonal, hasBalance: true))
        }
        assertFreeRequirement()
        for _ in 0..<3 {
            let gate = SuspendedWorkspaceLoadGate()
            api.regionalAvailabilityGate = gate
            let read = Task { await region.refresh(using: store) }
            try await gate.waitUntilEntered(before: .now.advanced(by: .seconds(4)))
            assertFreeRequirement()
            await gate.resume()
            await read.value
            assertFreeRequirement()
        }
        region.recordDenial(.unavailable)
        XCTAssertEqual(AICreditSectionPresentation.resolve(access: .requiresPersonal, hasProducts: true,
                                                            region: region.decision),
                       .regionUnavailable(AiAvailability.unavailable.message))
    }

    func testDefinitiveRegionalDenialSurvivesOlderDisplayRead() async throws {
        let api = WorkspaceAccessMockAPI(mode: .success)
        let store = hostedAiStore(api)
        let region = AiRegionalAvailabilityState()
        let gate = SuspendedWorkspaceLoadGate()
        api.regionalAvailabilityGate = gate
        let refresh = Task { await region.refresh(using: store) }
        try await gate.waitUntilEntered(before: .now.advanced(by: .seconds(4)))

        let denied = AiAvailability(available: false, reason: "ai_region_unverified", policyVersion: "test")
        region.recordDenial(denied)
        await gate.resume()
        await refresh.value

        XCTAssertEqual(region.decision, denied)
    }

    func testRegionalSendRejectionDoesNotReplaceNewerDraft() async throws {
        let api = WorkspaceAccessMockAPI(mode: .success)
        let store = hostedAiStore(api)
        store.configuration.authMode = .localDevelopment
        let gate = SuspendedWorkspaceLoadGate()
        api.conversationMessageGate = gate
        api.conversationMessageError = APIError.requestFailed(
            503, "Unavailable", rawBody: #"{"code":"ai_region_check_unavailable"}"#, path: "api/v1/ai/chat"
        )
        let model = AIChatViewModel(allowsSharing: { _ in true })
        model.input = "Original draft"
        let send = Task { await model.send(using: store) }
        try await gate.waitUntilEntered(before: .now.advanced(by: .seconds(4)))
        model.input = "New draft"
        await gate.resume()
        await send.value

        XCTAssertEqual(model.input, "New draft")
        XCTAssertTrue(model.displayedMessages.isEmpty)
        XCTAssertEqual(model.region.decision?.reason, "ai_region_check_unavailable")
    }

    func testAmbiguousGatewayErrorDoesNotDiscardPendingExchange() async {
        let api = WorkspaceAccessMockAPI(mode: .success)
        api.aiContextResponse = hostedAiContext()
        api.conversationMessageError = APIError.requestFailed(
            502, "Bad gateway", rawBody: #"{"code":"ai_region_unsupported"}"#, path: "api/v1/ai/chat"
        )
        let store = hostedAiStore(api)
        let model = AIChatViewModel(allowsSharing: { _ in true })
        model.input = "Do not replay"

        await model.send(using: store)
        await model.send(using: store)

        XCTAssertEqual(api.sendConversationMessageCallCount, 1)
        XCTAssertNotNil(model.pendingExchangeMessage)
        XCTAssertEqual(model.input, "Do not replay")
    }

    func testRegionDenialPreservesDraftAndMakesNoNewAiWrites() async {
        for reason in ["ai_region_unsupported", "ai_region_unverified", "ai_region_check_unavailable"] {
            let api = WorkspaceAccessMockAPI(mode: .success)
            api.regionalAvailability = AiAvailability(available: false, reason: reason, policyVersion: "test")
            let store = hostedAiStore(api)
            let model = AIChatViewModel(allowsSharing: { _ in true })
            model.input = "Keep this draft"

            await model.send(using: store)

            XCTAssertEqual(model.input, "Keep this draft")
            XCTAssertEqual(model.errorMessage, api.regionalAvailability.message)
            XCTAssertEqual(api.createConversationCallCount, 0)
            XCTAssertEqual(api.sendConversationMessageCallCount, 0)
            XCTAssertFalse(model.isBusy)
            api.regionalAvailability = .init(available: true, reason: nil, policyVersion: "test")
            await model.region.refresh(using: store)
            XCTAssertNil(model.errorMessage)
            XCTAssertEqual(model.input, "Keep this draft")
            model.errorMessage = "Unrelated request failure"
            await model.region.refresh(using: store)
            XCTAssertEqual(model.errorMessage, "Unrelated request failure")
        }
    }

    func testSendUsesNewerRegionalReadWithoutDroppingOrDuplicatingTap() async throws {
        for allowed in [true, false] {
            let api = WorkspaceAccessMockAPI(mode: .success)
            api.aiContextResponse = hostedAiContext()
            let store = hostedAiStore(api)
            let model = AIChatViewModel(allowsSharing: { _ in true })
            model.input = "Regional test draft"

            let gate = SuspendedWorkspaceLoadGate()
            api.regionalAvailabilityGate = gate
            let send = Task { await model.send(using: store) }
            try await gate.waitUntilEntered(before: .now.advanced(by: .seconds(4)))
            api.regionalAvailabilityGate = nil
            await model.send(using: store) // A second tap cannot dispatch independently.
            let newer = AiAvailability(available: allowed, reason: allowed ? nil : "ai_region_unsupported", policyVersion: "new")
            api.regionalAvailability = newer
            await model.region.refresh(using: store)
            await gate.resume()
            await send.value

            XCTAssertEqual(model.region.decision, newer)
            XCTAssertEqual(api.quoteCallCount, allowed ? 1 : 0)
            if !allowed {
                XCTAssertEqual(api.createConversationCallCount, 0)
                XCTAssertEqual(api.sendConversationMessageCallCount, 0)
                XCTAssertEqual(model.input, "Regional test draft")
                XCTAssertEqual(model.errorMessage, newer.message)
            }
        }
    }

    func testCreditOfferAvailabilityIsHiddenUntilAllowedAndNeverWrites() async {
        let api = WorkspaceAccessMockAPI(mode: .success)
        let store = hostedAiStore(api)
        let model = AiRegionalAvailabilityState()
        XCTAssertEqual(AiRegionalOffer(model.decision), .checking)

        for reason in ["ai_region_unsupported", "ai_region_unverified", "ai_region_check_unavailable"] {
            api.regionalAvailability = AiAvailability(available: false, reason: reason, policyVersion: "test")
            await model.refresh(using: store)
            XCTAssertEqual(AiRegionalOffer(model.decision), .blocked(api.regionalAvailability.message))
        }

        api.regionalAvailability = AiAvailability(available: true, reason: nil, policyVersion: "test")
        await model.refresh(using: store)
        XCTAssertEqual(AiRegionalOffer(model.decision), .available)
        XCTAssertEqual(api.createConversationCallCount, 0)
        XCTAssertEqual(api.sendConversationMessageCallCount, 0)
        XCTAssertEqual(api.quoteCallCount, 0)
    }

    func testRegionalPreflightCannotSendAfterContextChanges() async {
        for change in 0..<4 {
            let api = WorkspaceAccessMockAPI(mode: .success)
            let store = hostedAiStore(api)
            let gate = SuspendedWorkspaceLoadGate()
            api.regionalAvailabilityGate = gate
            let model = AIChatViewModel(allowsSharing: { _ in true })
            model.input = "Original draft"

            let send = Task { await model.send(using: store) }
            await gate.waitUntilEntered()
            switch change {
            case 0: store.selectedWorkspaceId = 9
            case 1: model.selectedBoardId = 8
            case 2: model.input = "New draft"
            default: model.clearForAuthoritativeAccessDenial()
            }
            await gate.resume()
            await send.value

            XCTAssertEqual(api.quoteCallCount, 0)
            XCTAssertEqual(api.createConversationCallCount, 0)
            XCTAssertEqual(api.sendConversationMessageCallCount, 0)
            XCTAssertFalse(model.isBusy)
        }
    }

    private func hostedAiContext() -> AiWorkspaceContext {
        AiWorkspaceContext(workspaceId: 5, workspaceName: "Authoritative workspace", profile: "ios-v1", collectionVersion: "v1",
            activeTaskCount: 2500, boards: [AiContextBoard(id: 7, name: "Authoritative board", columns: [AiContextColumn(id: 11, columnName: "Open", position: 0)])],
            tasks: [AiContextTask(id: 42, boardId: 7, title: "Authoritative task", category: "Open", colorKey: nil, tags: "Important",
                positionKey: 1000, dueAt: nil, activityEntries: [])])
    }

    func testAiChatQuoteSurvivesTransientBillingCheckingState() async {
        let gate = SuspendedWorkspaceLoadGate()
        let api = WorkspaceAccessMockAPI(mode: .success)
        api.quoteGate = gate
        let configuration = testConfiguration(billingMode: .appleBackend)
        let store = WorkspaceStore(configuration: configuration)
        store.api = api
        store.selectedWorkspaceId = 5
        let billing = BillingStore(configuration: configuration)
        billing.apply(overview: koraBillingOverview(aiAllowed: true))
        let viewModel = AIChatViewModel(allowsSharing: { _ in true })
        viewModel.input = "Estimate this request"

        let refresh = Task { @MainActor in
            await viewModel.refreshQuote(using: store, billing: billing)
        }
        await gate.waitUntilEntered()
        billing.resetAccountBillingSnapshot()
        XCTAssertEqual(billing.aiAccess, .checking)
        await gate.resume()
        await refresh.value

        XCTAssertEqual(viewModel.usageQuote?.estimatedQuantity, 10)
        XCTAssertEqual(viewModel.quotedInput, "Estimate this request")
        XCTAssertEqual(viewModel.input, "Estimate this request")
    }

    func testAiChatHistoryFetchCannotPublishAfterPersonalAccessDenial() async {
        let gate = SuspendedWorkspaceLoadGate()
        let api = WorkspaceAccessMockAPI(mode: .success)
        api.conversationListGate = gate
        api.conversationSummaries = [koraConversationDetail(id: 42, title: "Old account chat").summary]
        let configuration = testConfiguration(billingMode: .appleBackend)
        let store = WorkspaceStore(configuration: configuration)
        store.api = api
        store.selectedWorkspaceId = 5
        let billing = BillingStore(configuration: configuration)
        billing.apply(overview: koraBillingOverview(aiAllowed: true))
        let viewModel = AIChatViewModel()

        let load = Task { @MainActor in
            await viewModel.loadConversations(using: store, billing: billing, force: true)
        }
        await gate.waitUntilEntered()
        billing.apply(overview: koraBillingOverview(aiAllowed: false))
        await gate.resume()
        await load.value

        XCTAssertTrue(viewModel.conversations.isEmpty)
        XCTAssertFalse(viewModel.hasLoadedConversationHistory)
    }

    func testAiChatHistoryReloadCanStartAfterDenialBeforeStaleLoadCompletes() async {
        let gate = SuspendedWorkspaceLoadGate()
        let api = WorkspaceAccessMockAPI(mode: .success)
        api.conversationListGate = gate
        api.conversationSummaries = [koraConversationDetail(id: 42, title: "Old account chat").summary]
        let configuration = testConfiguration(billingMode: .appleBackend)
        let store = WorkspaceStore(configuration: configuration)
        store.api = api
        store.selectedWorkspaceId = 5
        let billing = BillingStore(configuration: configuration)
        billing.apply(overview: koraBillingOverview(aiAllowed: true))
        let viewModel = AIChatViewModel()

        let staleLoad = Task { @MainActor in
            await viewModel.loadConversations(using: store, billing: billing, force: true)
        }
        await gate.waitUntilEntered()

        billing.apply(overview: koraBillingOverview(aiAllowed: false))
        viewModel.clearForAuthoritativeAccessDenial()
        XCTAssertFalse(viewModel.isLoadingConversations)

        billing.apply(overview: koraBillingOverview(aiAllowed: true))
        api.conversationListGate = nil
        let recovered = koraConversationDetail(id: 84, title: "Recovered chat").summary
        api.conversationSummaries = [recovered]
        await viewModel.loadConversations(using: store, billing: billing, force: true)

        XCTAssertEqual(viewModel.conversations, [recovered])
        XCTAssertTrue(viewModel.hasLoadedConversationHistory)
        XCTAssertFalse(viewModel.isLoadingConversations)

        await gate.resume()
        await staleLoad.value

        XCTAssertEqual(api.getConversationsCallCount, 2)
        XCTAssertEqual(viewModel.conversations, [recovered])
        XCTAssertTrue(viewModel.hasLoadedConversationHistory)
        XCTAssertFalse(viewModel.isLoadingConversations)
    }

    func testAiChatSendSurvivesTransientBillingCheckingState() async {
        let gate = SuspendedWorkspaceLoadGate()
        let api = WorkspaceAccessMockAPI(mode: .success)
        api.conversationMessageGate = gate
        let configuration = testConfiguration(billingMode: .appleBackend)
        let store = WorkspaceStore(configuration: configuration)
        store.api = api
        store.selectedWorkspaceId = 5
        let allowedOverview = koraBillingOverview(aiAllowed: true)
        let billing = BillingStore(
            configuration: configuration,
            billingOverviewLoader: { _ in allowedOverview }
        )
        billing.apply(overview: allowedOverview)
        let viewModel = AIChatViewModel(allowsSharing: { _ in true })
        viewModel.input = "What is due today?"

        let send = Task { @MainActor in
            await viewModel.send(using: store, billing: billing)
        }
        await gate.waitUntilEntered()
        billing.resetAccountBillingSnapshot()
        XCTAssertEqual(billing.aiAccess, .checking)
        await gate.resume()
        await send.value

        XCTAssertEqual(viewModel.messages.map(\.role), [.user, .assistant])
        XCTAssertEqual(viewModel.messages.last?.content, "Kora response")
        XCTAssertEqual(viewModel.selectedConversation?.id, 99)
        XCTAssertEqual(billing.aiAccess, .checking)
    }

    func testAiChatSuccessfulResponseKeepsTranscriptVisibleDuringSuspendedUsageReconciliation() async throws {
        let usageGate = SuspendedWorkspaceLoadGate()
        let api = WorkspaceAccessMockAPI(mode: .success)
        api.billingUsageSummaryGate = usageGate
        api.billingUsageSummaryResponse = try koraBillingUsageSummary(
            remaining: 90,
            monthlyIncludedAmount: 100
        )
        let configuration = testConfiguration(billingMode: .appleBackend)
        let store = WorkspaceStore(configuration: configuration)
        store.api = api
        store.selectedWorkspaceId = 5
        let billing = BillingStore(configuration: configuration, api: api)
        billing.apply(overview: koraBillingOverview(
            aiAllowed: true,
            aiCredits: koraNormalizedCredits(remaining: 100)
        ))
        let workspaceAccessRevision = billing.workspaceAccessRefreshRevision
        let authoritativeRefreshRevision = billing.authoritativeBillingRefreshRevision
        let viewModel = AIChatViewModel(allowsSharing: { _ in true })
        viewModel.input = "What is due today?"

        let send = Task { @MainActor in
            await viewModel.send(using: store, billing: billing)
        }
        await usageGate.waitUntilEntered()

        let visibleMessageIDs = viewModel.messages.map(\.id)
        XCTAssertEqual(viewModel.messages.map(\.role), [.user, .assistant])
        XCTAssertEqual(viewModel.messages.last?.content, "Kora response")
        XCTAssertEqual(viewModel.selectedConversation?.id, 99)
        XCTAssertEqual(billing.overviewState, .current)
        XCTAssertEqual(billing.aiAccess, .allowed)
        XCTAssertEqual(billing.creditBalance, 100)
        XCTAssertEqual(billing.workspaceAccessRefreshRevision, workspaceAccessRevision)
        XCTAssertEqual(billing.authoritativeBillingRefreshRevision, authoritativeRefreshRevision)
        XCTAssertTrue(viewModel.isBusy)
        XCTAssertEqual(api.billingUsageSummaryCallCount, 1)

        await usageGate.resume()
        await send.value

        XCTAssertEqual(viewModel.messages.map(\.id), visibleMessageIDs)
        XCTAssertEqual(viewModel.messages.map(\.role), [.user, .assistant])
        XCTAssertEqual(viewModel.messages.last?.content, "Kora response")
        XCTAssertEqual(viewModel.selectedConversation?.id, 99)
        XCTAssertEqual(billing.overviewState, .current)
        XCTAssertEqual(billing.aiAccess, .allowed)
        XCTAssertEqual(billing.creditBalance, 90)
        XCTAssertEqual(billing.aiCredits?.monthlyIncludedRemaining, 90)
        XCTAssertEqual(billing.workspaceAccessRefreshRevision, workspaceAccessRevision)
        XCTAssertEqual(billing.authoritativeBillingRefreshRevision, authoritativeRefreshRevision)
        XCTAssertEqual(api.billingUsageSummaryCallCount, 1)
        XCTAssertFalse(viewModel.isBusy)
    }

    func testAiUsageReconciliationFailureKeepsCurrentAccessAndLastGoodBalance() async {
        let api = WorkspaceAccessMockAPI(mode: .success)
        api.billingUsageSummaryError = APIError.requestFailed(
            500,
            "Temporary usage read failure.",
            path: "api/v1/billing/usage-summary"
        )
        let configuration = testConfiguration(billingMode: .appleBackend)
        let billing = BillingStore(configuration: configuration, api: api)
        billing.apply(overview: koraBillingOverview(
            aiAllowed: true,
            aiCredits: koraNormalizedCredits(remaining: 100)
        ))
        let workspaceAccessRevision = billing.workspaceAccessRefreshRevision
        let authoritativeRefreshRevision = billing.authoritativeBillingRefreshRevision

        let didReconcile = await billing.reconcileAIUsageAfterAuthorizedResponse()

        XCTAssertFalse(didReconcile)
        XCTAssertEqual(billing.overviewState, .current)
        XCTAssertEqual(billing.aiAccess, .allowed)
        XCTAssertEqual(billing.creditBalance, 100)
        XCTAssertNotNil(billing.usageSummaryErrorMessage)
        XCTAssertEqual(billing.workspaceAccessRefreshRevision, workspaceAccessRevision)
        XCTAssertEqual(billing.authoritativeBillingRefreshRevision, authoritativeRefreshRevision)
    }

    func testAiUsageReconciliationFetchesCanonicalBalanceForIncompatibleLegacySummary() async throws {
        let api = WorkspaceAccessMockAPI(mode: .success)
        api.billingUsageSummaryResponse = try koraBillingUsageSummary(
            remaining: 475,
            monthlyIncludedAmount: 500
        )
        let configuration = testConfiguration(billingMode: .appleBackend)
        let canonical = koraBillingOverview(aiAllowed: true, aiCredits: koraNormalizedCredits(remaining: 90))
        let billing = BillingStore(configuration: configuration, api: api, billingOverviewLoader: { force in
            XCTAssertTrue(force)
            return canonical
        })
        billing.apply(overview: koraBillingOverview(
            aiAllowed: true,
            aiCredits: koraNormalizedCredits(remaining: 100)
        ))
        let workspaceAccessRevision = billing.workspaceAccessRefreshRevision
        let authoritativeRefreshRevision = billing.authoritativeBillingRefreshRevision

        let didReconcile = await billing.reconcileAIUsageAfterAuthorizedResponse()

        XCTAssertTrue(didReconcile)
        XCTAssertNil(billing.usageSummary)
        XCTAssertEqual(billing.creditBalance, 90)
        XCTAssertEqual(billing.aiCredits, koraNormalizedCredits(remaining: 90))
        XCTAssertEqual(billing.overviewState, .current)
        XCTAssertEqual(billing.aiAccess, .allowed)
        XCTAssertEqual(billing.workspaceAccessRefreshRevision, workspaceAccessRevision)
        XCTAssertEqual(billing.authoritativeBillingRefreshRevision, authoritativeRefreshRevision + 1)
        XCTAssertEqual(api.billingUsageSummaryCallCount, 1)
    }

    func testAiChatCanonicalFallbackKeepsAccessAndClearsEstimateAfterFreshBalance() async throws {
        let gate = SuspendedWorkspaceLoadGate()
        let api = WorkspaceAccessMockAPI(mode: .success)
        api.billingUsageSummaryResponse = try koraBillingUsageSummary(remaining: 475, monthlyIncludedAmount: 500)
        let configuration = testConfiguration(billingMode: .appleBackend)
        let store = WorkspaceStore(configuration: configuration)
        store.api = api
        store.selectedWorkspaceId = 5
        let canonical = koraBillingOverview(aiAllowed: true, aiCredits: koraNormalizedCredits(remaining: 90))
        let billing = BillingStore(configuration: configuration, api: api, billingOverviewLoader: { force in
            XCTAssertTrue(force)
            await gate.wait()
            return canonical
        })
        billing.apply(overview: koraBillingOverview(aiAllowed: true, aiCredits: koraNormalizedCredits(remaining: 100)))
        let accessRevision = billing.workspaceAccessRefreshRevision
        let viewModel = AIChatViewModel(allowsSharing: { _ in true })
        viewModel.input = "What is due today?"
        let send = Task { await viewModel.send(using: store, billing: billing) }
        await gate.waitUntilEntered()
        XCTAssertTrue(billing.isLoadingUsage)
        XCTAssertTrue(viewModel.isBusy)
        XCTAssertEqual(billing.aiAccess, .allowed)
        XCTAssertEqual(billing.overviewState, .current)
        XCTAssertEqual(viewModel.messages.last?.content, "Kora response")
        await gate.resume()
        await send.value
        XCTAssertFalse(billing.isLoadingUsage)
        XCTAssertFalse(viewModel.isBusy)
        XCTAssertEqual(viewModel.pendingReservedCredits, 0)
        XCTAssertEqual(billing.creditBalance, 90)
        XCTAssertEqual(billing.workspaceAccessRefreshRevision, accessRevision)
    }

    func testAiCanonicalFallbackCannotOverwriteNewAccountOrNewerOverview() async throws {
        for resetAccount in [false, true] {
            let gate = SuspendedWorkspaceLoadGate()
            let api = WorkspaceAccessMockAPI(mode: .success)
            api.billingUsageSummaryResponse = try koraBillingUsageSummary(remaining: 475, monthlyIncludedAmount: 500)
            let configuration = testConfiguration(billingMode: .appleBackend)
            let oldResponse = koraBillingOverview(aiAllowed: true, aiCredits: koraNormalizedCredits(remaining: 90))
            let billing = BillingStore(configuration: configuration, api: api, billingOverviewLoader: { _ in
                await gate.wait()
                return oldResponse
            })
            billing.apply(overview: koraBillingOverview(aiAllowed: true, aiCredits: koraNormalizedCredits(remaining: 100)))
            let read = Task { await billing.reconcileAIUsageAfterAuthorizedResponse() }
            await gate.waitUntilEntered()
            if resetAccount { billing.resetAccountBillingSnapshot() }
            else { billing.apply(overview: koraBillingOverview(aiAllowed: true, aiCredits: koraNormalizedCredits(remaining: 80))) }
            await gate.resume()
            let result = await read.value
            XCTAssertFalse(result)
            XCTAssertEqual(billing.creditBalance, resetAccount ? nil : 80)
            XCTAssertFalse(billing.isLoadingUsage)
        }
    }

    func testAiCanonicalFallbackFailureKeepsCacheAndReportsRefreshFailure() async throws {
        let api = WorkspaceAccessMockAPI(mode: .success)
        api.billingUsageSummaryResponse = try koraBillingUsageSummary(remaining: 475, monthlyIncludedAmount: 500)
        let configuration = testConfiguration(billingMode: .appleBackend)
        let billing = BillingStore(configuration: configuration, api: api, billingOverviewLoader: { _ in
            throw APIError.requestFailed(500, "Temporary failure")
        })
        billing.apply(overview: koraBillingOverview(aiAllowed: true, aiCredits: koraNormalizedCredits(remaining: 100)))
        let result = await billing.reconcileAIUsageAfterAuthorizedResponse()
        XCTAssertFalse(result)
        XCTAssertEqual(billing.creditBalance, 100)
        XCTAssertNotNil(billing.usageSummaryErrorMessage)
        XCTAssertEqual(billing.aiAccess, .allowed)
        XCTAssertFalse(billing.isLoadingUsage)
    }

    func testAiCanonicalFallbackAppliesAuthoritativeAccessLoss() async throws {
        let api = WorkspaceAccessMockAPI(mode: .success)
        api.billingUsageSummaryResponse = try koraBillingUsageSummary(remaining: 475, monthlyIncludedAmount: 500)
        let configuration = testConfiguration(billingMode: .appleBackend)
        let denied = koraBillingOverview(aiAllowed: false)
        let billing = BillingStore(configuration: configuration, api: api, billingOverviewLoader: { _ in denied })
        billing.apply(overview: koraBillingOverview(aiAllowed: true, aiCredits: koraNormalizedCredits(remaining: 100)))
        _ = await billing.reconcileAIUsageAfterAuthorizedResponse()
        XCTAssertEqual(billing.aiAccess, .requiresPersonal)
        XCTAssertNil(billing.creditBalance)
        XCTAssertFalse(billing.isLoadingUsage)
    }

    func testAiUsageReconciliationWaitsForActiveOverviewThenRefreshesBalance() async throws {
        let overviewGate = SuspendedWorkspaceLoadGate()
        let api = WorkspaceAccessMockAPI(mode: .success)
        api.billingUsageSummaryResponse = try koraBillingUsageSummary(
            remaining: 90,
            monthlyIncludedAmount: 100
        )
        let configuration = testConfiguration(billingMode: .appleBackend)
        let unchangedOverview = koraBillingOverview(
            aiAllowed: true,
            aiCredits: koraNormalizedCredits(remaining: 100)
        )
        let billing = BillingStore(
            configuration: configuration,
            api: api,
            billingOverviewLoader: { _ in
                await overviewGate.wait()
                return unchangedOverview
            }
        )
        billing.apply(overview: unchangedOverview)

        let overviewRefresh = Task { @MainActor in
            await billing.refreshOverview(forceRefresh: true)
        }
        await overviewGate.waitUntilEntered()
        XCTAssertEqual(billing.overviewState, .refreshing)

        let usageReconciliation = Task { @MainActor in
            await billing.reconcileAIUsageAfterAuthorizedResponse()
        }
        await Task.yield()
        XCTAssertEqual(api.billingUsageSummaryCallCount, 0)

        await overviewGate.resume()

        let didRefreshOverview = await overviewRefresh.value
        let didReconcileUsage = await usageReconciliation.value
        XCTAssertTrue(didRefreshOverview)
        XCTAssertTrue(didReconcileUsage)
        XCTAssertEqual(api.billingUsageSummaryCallCount, 1)
        XCTAssertEqual(billing.creditBalance, 90)
        XCTAssertEqual(billing.overviewState, .current)
        XCTAssertEqual(billing.aiAccess, .allowed)
    }

    func testSuspendedAiUsageResponseCannotOverwriteNewerOverviewSnapshot() async throws {
        let gate = SuspendedWorkspaceLoadGate()
        let api = WorkspaceAccessMockAPI(mode: .success)
        api.billingUsageSummaryGate = gate
        api.billingUsageSummaryResponse = try koraBillingUsageSummary(
            remaining: 90,
            monthlyIncludedAmount: 100
        )
        let configuration = testConfiguration(billingMode: .appleBackend)
        let billing = BillingStore(configuration: configuration, api: api)
        billing.apply(overview: koraBillingOverview(
            aiAllowed: true,
            aiCredits: koraNormalizedCredits(remaining: 100)
        ))

        let reconciliation = Task { @MainActor in
            await billing.reconcileAIUsageAfterAuthorizedResponse()
        }
        await gate.waitUntilEntered()

        billing.apply(overview: koraBillingOverview(
            aiAllowed: true,
            aiCredits: koraNormalizedCredits(remaining: 80)
        ))
        await gate.resume()

        let didReconcile = await reconciliation.value
        XCTAssertFalse(didReconcile)
        XCTAssertEqual(billing.overviewState, .current)
        XCTAssertEqual(billing.aiAccess, .allowed)
        XCTAssertEqual(billing.creditBalance, 80)
        XCTAssertNil(billing.usageSummary)
    }

    func testOverlappingAiUsageRequestsPerformOneTrailingReconciliation() async throws {
        let gate = SuspendedWorkspaceLoadGate()
        let api = WorkspaceAccessMockAPI(mode: .success)
        api.billingUsageSummaryGate = gate
        api.billingUsageSummaryResponse = try koraBillingUsageSummary(
            remaining: 90,
            monthlyIncludedAmount: 100
        )
        let configuration = testConfiguration(billingMode: .appleBackend)
        let billing = BillingStore(configuration: configuration, api: api)
        billing.apply(overview: koraBillingOverview(
            aiAllowed: true,
            aiCredits: koraNormalizedCredits(remaining: 100)
        ))

        let first = Task { @MainActor in
            await billing.reconcileAIUsageAfterAuthorizedResponse()
        }
        await gate.waitUntilEntered()
        let second = Task { @MainActor in
            await billing.reconcileAIUsageAfterAuthorizedResponse()
        }
        await Task.yield()

        api.billingUsageSummaryGate = nil
        api.billingUsageSummaryResponse = try koraBillingUsageSummary(
            remaining: 80,
            monthlyIncludedAmount: 100
        )
        await gate.resume()

        let firstDidReconcile = await first.value
        let secondDidReconcile = await second.value
        XCTAssertTrue(firstDidReconcile)
        XCTAssertTrue(secondDidReconcile)
        XCTAssertEqual(api.billingUsageSummaryCallCount, 2)
        XCTAssertEqual(billing.creditBalance, 80)
        XCTAssertEqual(billing.overviewState, .current)
        XCTAssertEqual(billing.aiAccess, .allowed)
    }

    func testAiChatFailedSendCannotPublishOrRefreshAfterPersonalAccessDenial() async {
        let gate = SuspendedWorkspaceLoadGate()
        let billingRefreshes = AsyncCallCounter()
        let api = WorkspaceAccessMockAPI(mode: .success)
        api.conversationMessageGate = gate
        api.conversationMessageError = APIError.requestFailed(500, "Kora request failed.")
        let configuration = testConfiguration(billingMode: .appleBackend)
        let allowedOverview = koraBillingOverview(aiAllowed: true)
        let store = WorkspaceStore(configuration: configuration)
        store.api = api
        store.selectedWorkspaceId = 5
        let billing = BillingStore(
            configuration: configuration,
            billingOverviewLoader: { _ in
                await billingRefreshes.increment()
                return allowedOverview
            }
        )
        billing.apply(overview: allowedOverview)
        let viewModel = AIChatViewModel(allowsSharing: { _ in true })
        viewModel.input = "Plan the release"

        let send = Task { @MainActor in
            await viewModel.send(using: store, billing: billing)
        }
        await gate.waitUntilEntered()
        billing.apply(overview: koraBillingOverview(aiAllowed: false))
        await gate.resume()
        await send.value
        let billingRefreshCount = await billingRefreshes.value

        XCTAssertEqual(billingRefreshCount, 0)
        XCTAssertEqual(billing.aiAccess, .requiresPersonal)
        XCTAssertNil(viewModel.errorMessage)
        XCTAssertEqual(viewModel.messages.last?.role, .user)
    }

    func testAiChatLateSendAfterNewChatUpdatesHistoryWithoutReopeningTranscript() async {
        let gate = SuspendedWorkspaceLoadGate()
        let api = WorkspaceAccessMockAPI(mode: .success)
        api.conversationMessageGate = gate
        let store = WorkspaceStore(configuration: isolatedWorkspaceConfiguration)
        store.api = api
        store.selectedWorkspaceId = 5
        let viewModel = AIChatViewModel(allowsSharing: { _ in true })
        viewModel.input = "Plan release"

        let send = Task { @MainActor in
            await viewModel.send(using: store)
        }
        await gate.waitUntilEntered()
        viewModel.startNewChat()
        await gate.resume()
        await send.value

        XCTAssertNil(viewModel.selectedConversation)
        XCTAssertTrue(viewModel.messages.isEmpty)
        XCTAssertEqual(viewModel.conversations.first(where: { $0.id == 99 })?.title, "What is due today?")
    }

    func testAiChatAuthoritativeDenialInvalidatesOldSendWithoutClearingNewSendState() async {
        let gate = SuspendedWorkspaceLoadGate()
        let api = WorkspaceAccessMockAPI(mode: .success)
        api.conversationMessageGate = gate
        let original = koraConversationDetail(id: 42, title: "Original chat")
        let configuration = testConfiguration(billingMode: .appleBackend)
        let store = WorkspaceStore(configuration: configuration)
        store.api = api
        store.selectedWorkspaceId = 5
        let allowedOverview = koraBillingOverview(aiAllowed: true)
        let billing = BillingStore(
            configuration: configuration,
            billingOverviewLoader: { _ in allowedOverview }
        )
        billing.apply(overview: allowedOverview)
        let viewModel = AIChatViewModel(allowsSharing: { _ in true })
        viewModel.selectedConversation = original.summary
        viewModel.conversations = [original.summary]
        viewModel.messages = Self.koraUIMessages(user: "Original question", assistant: "Original answer")
        viewModel.input = "Old follow up"

        let oldSend = Task { @MainActor in
            await viewModel.send(using: store, billing: billing)
        }
        await gate.waitUntilEntered()
        billing.apply(overview: koraBillingOverview(aiAllowed: false))
        viewModel.clearForAuthoritativeAccessDenial()
        XCTAssertFalse(viewModel.isBusy)
        XCTAssertFalse(viewModel.hasLoadedConversationHistory)

        billing.apply(overview: allowedOverview)
        api.conversationMessageGate = nil
        viewModel.input = "New conversation"
        await viewModel.send(using: store, billing: billing)
        let replacementMessages = viewModel.messages
        let replacementConversationID = viewModel.selectedConversation?.id

        await gate.resume()
        await oldSend.value

        XCTAssertEqual(replacementConversationID, 99)
        XCTAssertEqual(viewModel.selectedConversation?.id, replacementConversationID)
        XCTAssertEqual(viewModel.messages, replacementMessages)
        XCTAssertFalse(viewModel.isBusy)
    }

    func testAiChatLateSendCannotReplaceNewlySelectedHistoryConversation() async {
        let gate = SuspendedWorkspaceLoadGate()
        let api = WorkspaceAccessMockAPI(mode: .success)
        api.conversationMessageGate = gate
        let original = koraConversationDetail(id: 99, title: "Original chat")
        let replacement = koraConversationDetail(
            id: 42,
            title: "Selected chat",
            user: "Selected question",
            assistant: "Selected answer"
        )
        api.conversationDetail = replacement
        let store = WorkspaceStore(configuration: isolatedWorkspaceConfiguration)
        store.api = api
        store.selectedWorkspaceId = 5
        let viewModel = AIChatViewModel(allowsSharing: { _ in true })
        viewModel.selectedConversation = original.summary
        viewModel.conversations = [original.summary, replacement.summary]
        viewModel.messages = Self.koraUIMessages(user: "Original question", assistant: "Original answer")
        viewModel.input = "Follow up"

        let send = Task { @MainActor in
            await viewModel.send(using: store)
        }
        await gate.waitUntilEntered()
        await viewModel.loadConversation(replacement.summary, using: store)
        await gate.resume()
        await send.value

        XCTAssertEqual(viewModel.selectedConversation?.id, 42)
        XCTAssertEqual(viewModel.messages.map(\.content), ["Selected question", "Selected answer"])
        XCTAssertEqual(viewModel.conversations.first(where: { $0.id == 99 })?.title, "What is due today?")
    }

    func testAiChatLateSendCannotPublishIntoReplacementWorkspace() async {
        let gate = SuspendedWorkspaceLoadGate()
        let api = WorkspaceAccessMockAPI(mode: .success)
        api.conversationMessageGate = gate
        let original = koraConversationDetail(id: 99, title: "Original chat")
        let store = WorkspaceStore(configuration: isolatedWorkspaceConfiguration)
        store.api = api
        store.selectedWorkspaceId = 5
        let viewModel = AIChatViewModel(allowsSharing: { _ in true })
        viewModel.selectedConversation = original.summary
        viewModel.conversations = [original.summary]
        viewModel.messages = Self.koraUIMessages(user: "Original question", assistant: "Original answer")
        viewModel.input = "Follow up"

        let send = Task { @MainActor in
            await viewModel.send(using: store)
        }
        await gate.waitUntilEntered()
        store.selectedWorkspaceId = 9
        await gate.resume()
        await send.value

        XCTAssertEqual(viewModel.selectedConversation?.id, 99)
        XCTAssertEqual(viewModel.messages.last?.role, .user)
        XCTAssertEqual(viewModel.conversations.first?.title, "Original chat")
    }

    func testAiChatStaleHistoryFetchCannotOverwriteConversationUpsert() async {
        let gate = SuspendedWorkspaceLoadGate()
        let api = WorkspaceAccessMockAPI(mode: .success)
        api.conversationListGate = gate
        api.conversationSummaries = [koraConversationDetail(id: 42, title: "Older history").summary]
        let store = WorkspaceStore(configuration: isolatedWorkspaceConfiguration)
        store.api = api
        store.selectedWorkspaceId = 5
        let viewModel = AIChatViewModel(allowsSharing: { _ in true })

        let load = Task { @MainActor in
            await viewModel.loadConversations(using: store, force: true)
        }
        await gate.waitUntilEntered()
        viewModel.input = "What is due today?"
        await viewModel.send(using: store)
        await gate.resume()
        await load.value

        XCTAssertEqual(viewModel.conversations.map(\.id), [99])
        XCTAssertFalse(viewModel.hasLoadedConversationHistory)
    }

    func testAiChatAuthoritativeDenialDuringAutoActionSkipsLateBillingRefresh() async {
        let actionGate = SuspendedWorkspaceLoadGate()
        let billingRefreshes = AsyncCallCounter()
        let api = WorkspaceAccessMockAPI(mode: .success)
        api.executeActionGate = actionGate
        api.conversationResponseActions = [
            AiConversationAction(
                id: 501,
                conversationMessageId: 2,
                name: "move_task",
                description: "Move a task",
                arguments: .object(["taskId": .number(52)]),
                status: "pending",
                resultContent: nil,
                success: nil,
                isAutoApplied: true,
                createdAt: Date(),
                appliedAt: nil
            )
        ]
        let configuration = testConfiguration(billingMode: .appleBackend)
        let allowedOverview = koraBillingOverview(aiAllowed: true)
        let store = WorkspaceStore(configuration: configuration)
        store.api = api
        store.selectedWorkspaceId = 5
        let billing = BillingStore(
            configuration: configuration,
            billingOverviewLoader: { _ in
                await billingRefreshes.increment()
                return allowedOverview
            }
        )
        billing.apply(overview: allowedOverview)
        let viewModel = AIChatViewModel(allowsSharing: { _ in true })
        viewModel.input = "Move the task"

        let send = Task { @MainActor in
            await viewModel.send(using: store, billing: billing)
        }
        await actionGate.waitUntilEntered()
        billing.apply(overview: koraBillingOverview(aiAllowed: false))
        viewModel.clearForAuthoritativeAccessDenial()
        await actionGate.resume()
        await send.value
        let billingRefreshCount = await billingRefreshes.value

        XCTAssertEqual(api.executeActionCallCount, 1)
        XCTAssertEqual(billingRefreshCount, 0)
        XCTAssertEqual(billing.aiAccess, .requiresPersonal)
        XCTAssertTrue(viewModel.messages.isEmpty)
    }

    private static func koraUIMessages(user: String, assistant: String) -> [AiChatMessage] {
        [
            AiChatMessage(role: .user, content: user),
            AiChatMessage(role: .assistant, content: assistant)
        ]
    }

    func testAiChatRejectsConcurrentSendWhileQuoteIsInFlight() async {
        let api = WorkspaceAccessMockAPI(mode: .success)
        api.quoteDelayNanoseconds = 150_000_000
        let store = WorkspaceStore(configuration: isolatedWorkspaceConfiguration)
        store.api = api
        store.selectedWorkspaceId = 5
        let viewModel = AIChatViewModel(allowsSharing: { _ in true })
        viewModel.input = "What is due today?"

        async let first: Void = viewModel.send(using: store)
        async let second: Void = viewModel.send(using: store)
        _ = await (first, second)

        XCTAssertEqual(api.quoteCallCount, 1)
        XCTAssertEqual(api.createConversationCallCount, 1)
        XCTAssertEqual(api.sendConversationMessageCallCount, 1)
        XCTAssertEqual(viewModel.messages.map(\.role), [.user, .assistant])
        XCTAssertEqual(viewModel.messages.first?.content, "What is due today?")
        XCTAssertFalse(viewModel.isBusy)
        XCTAssertEqual(viewModel.pendingReservedCredits, 0)
    }

    func testLoadedAiConversationKeepsStableMessageIDs() async {
        let api = WorkspaceAccessMockAPI(mode: .success)
        let now = Date()
        api.conversationDetail = AiConversationDetail(
            id: 42,
            workspaceId: 5,
            boardId: nil,
            title: "Long planning chat",
            createdAt: now,
            updatedAt: now,
            lastMessageAt: now.addingTimeInterval(1),
            messages: [
                AiConversationMessage(
                    id: 100,
                    conversationId: 42,
                    role: .user,
                    content: "Plan my week.",
                    createdAt: now
                ),
                AiConversationMessage(
                    id: 101,
                    conversationId: 42,
                    role: .assistant,
                    content: "Here is a plan.",
                    createdAt: now.addingTimeInterval(1),
                    chargedCredits: 7
                )
            ]
        )
        let store = WorkspaceStore(configuration: isolatedWorkspaceConfiguration)
        store.api = api
        store.selectedWorkspaceId = 5
        let viewModel = AIChatViewModel()
        let summary = try! XCTUnwrap(api.conversationDetail?.summary)

        await viewModel.loadConversation(summary, using: store)
        let firstIDs = viewModel.messages.map(\.id)
        await viewModel.loadConversation(summary, using: store)
        let secondIDs = viewModel.messages.map(\.id)

        XCTAssertEqual(firstIDs, secondIDs)
        XCTAssertEqual(viewModel.messages.map(\.content), ["Plan my week.", "Here is a plan."])
        XCTAssertNil(viewModel.messages.first?.chargedCredits)
        XCTAssertEqual(viewModel.messages.last?.chargedCredits, 7)
    }

    func testAiChatHistorySelectionCannotRepopulateAfterPersonalAccessDenial() async {
        let api = WorkspaceAccessMockAPI(mode: .success)
        let detail = koraConversationDetail(id: 42, title: "Denied chat")
        api.conversationDetail = detail
        let configuration = testConfiguration(billingMode: .appleBackend)
        let store = WorkspaceStore(configuration: configuration)
        store.api = api
        store.selectedWorkspaceId = 5
        let billing = BillingStore(configuration: configuration)
        billing.apply(overview: koraBillingOverview(aiAllowed: false))
        let viewModel = AIChatViewModel()
        viewModel.clearForAuthoritativeAccessDenial()

        await viewModel.loadConversation(detail.summary, using: store, billing: billing)

        XCTAssertEqual(api.getConversationCallCount, 0)
        XCTAssertNil(viewModel.selectedConversation)
        XCTAssertTrue(viewModel.messages.isEmpty)
    }

    func testLoadedAiConversationKeepsActionsOutOfAssistantMarkdown() async {
        let api = WorkspaceAccessMockAPI(mode: .success)
        let now = Date()
        let action = AiConversationAction(
            id: 501,
            conversationMessageId: 101,
            name: "move_task",
            description: "Move Review mobile QA to Done",
            arguments: .object(["taskId": .number(52)]),
            status: "applied",
            resultContent: "Task moved to Done.",
            success: true,
            isAutoApplied: true,
            createdAt: now,
            appliedAt: now
        )
        api.conversationDetail = AiConversationDetail(
            id: 42,
            workspaceId: 5,
            boardId: nil,
            title: "Update a task",
            createdAt: now,
            updatedAt: now,
            lastMessageAt: now,
            messages: [
                AiConversationMessage(
                    id: 101,
                    conversationId: 42,
                    role: .assistant,
                    content: "I moved the task.",
                    createdAt: now,
                    actions: [action]
                )
            ]
        )
        let store = WorkspaceStore(configuration: isolatedWorkspaceConfiguration)
        store.api = api
        store.selectedWorkspaceId = 5
        let viewModel = AIChatViewModel()
        let summary = try! XCTUnwrap(api.conversationDetail?.summary)

        await viewModel.loadConversation(summary, using: store)

        XCTAssertEqual(viewModel.messages.first?.content, "I moved the task.")
        XCTAssertEqual(viewModel.messages.first?.actions, [action])
        XCTAssertFalse(viewModel.messages.first?.content.contains("Actions") == true)
        XCTAssertFalse(viewModel.messages.first?.content.contains("Task moved to Done") == true)
    }

    func testSignInWithWorkspaceAccessRequiredKeepsUserSignedInAndShowsGate() async {
        let auth = MutableAuthService()
        let store = WorkspaceStore(configuration: testConfiguration(billingMode: .appleBackend))
        store.authService = auth
        store.api = WorkspaceAccessMockAPI(mode: .workspaceAccessRequired)
        store.isSignedIn = auth.isAuthenticated

        await store.signInWithApple()
        let didRevalidate = await store.revalidateHostedWorkspaceAccess(for: 1)

        XCTAssertFalse(didRevalidate)
        XCTAssertTrue(store.isSignedIn)
        XCTAssertTrue(store.isWorkspaceAccessLocked)
        XCTAssertTrue(store.hasCompletedInitialAccessCheck)
        XCTAssertEqual(store.workspaceBootstrapState, .idle)
        XCTAssertEqual(
            store.workspaceAccessState,
            .subscriptionRequired(message: expectedAccessDenial)
        )
        XCTAssertEqual(store.workspaceAccessMessage, expectedAccessDenial)
        XCTAssertNil(store.errorMessage)
    }

    func testSignInWithBillingUnavailableKeepsSessionAndShowsRetryableGate() async {
        let auth = MutableAuthService()
        let store = WorkspaceStore(configuration: testConfiguration(billingMode: .appleBackend))
        store.authService = auth
        store.api = WorkspaceAccessMockAPI(mode: .workspaceAccessUnavailable)
        store.isSignedIn = auth.isAuthenticated

        await store.signInWithApple()
        let didRevalidate = await store.revalidateHostedWorkspaceAccess(for: 1)

        let expectedIssue = WorkspaceAccessMockAPI.billingUnavailableIssue
        XCTAssertFalse(didRevalidate)
        XCTAssertTrue(store.isSignedIn)
        XCTAssertTrue(store.isWorkspaceAccessLocked)
        XCTAssertTrue(store.hasCompletedInitialAccessCheck)
        XCTAssertEqual(store.workspaceBootstrapState, .idle)
        XCTAssertEqual(store.workspaceAccessState, .billingUnavailable(expectedIssue))
        XCTAssertEqual(store.workspaceAccessMessage, expectedIssue.message)
        XCTAssertNil(store.errorMessage)
    }

    func testHostedSignInDefersWorkspaceBootstrapUntilBillingRevalidation() async {
        let auth = MutableAuthService()
        let store = WorkspaceStore(configuration: testConfiguration(billingMode: .appleBackend))
        store.authService = auth
        store.api = WorkspaceAccessMockAPI(mode: .success)

        await store.signInWithApple()

        XCTAssertTrue(store.isSignedIn)
        XCTAssertEqual(store.workspaceBootstrapState, .idle)
        XCTAssertTrue(store.workspaces.isEmpty)
        XCTAssertTrue(store.boards.isEmpty)
        XCTAssertFalse(store.hasCompletedInitialAccessCheck)

        let didRevalidate = await store.revalidateHostedWorkspaceAccess(for: 1)

        XCTAssertTrue(didRevalidate)
        XCTAssertEqual(store.workspaceBootstrapState, .ready)
        XCTAssertEqual(store.selectedWorkspaceId, 5)
        XCTAssertNil(store.errorMessage)
    }

    func testBillingDisabledSignInStillBootstrapsWorkspaceImmediately() async {
        let auth = MutableAuthService()
        let store = WorkspaceStore(configuration: testConfiguration(billingMode: .disabled))
        store.authService = auth
        store.api = WorkspaceAccessMockAPI(mode: .success)

        await store.signInWithApple()

        XCTAssertTrue(store.isSignedIn)
        XCTAssertEqual(store.workspaceBootstrapState, .ready)
        XCTAssertEqual(store.selectedWorkspaceId, 5)
        XCTAssertNil(store.errorMessage)
    }

    func testStoreKitLocalSignInStillBootstrapsWorkspaceImmediately() async {
        let auth = MutableAuthService()
        let store = WorkspaceStore(configuration: testConfiguration(billingMode: .storekitLocal))
        store.authService = auth
        store.api = WorkspaceAccessMockAPI(mode: .success)

        await store.signInWithApple()

        XCTAssertTrue(store.isSignedIn)
        XCTAssertEqual(store.workspaceBootstrapState, .ready)
        XCTAssertEqual(store.selectedWorkspaceId, 5)
        XCTAssertNil(store.errorMessage)
    }

    func testTemporaryBootstrapFailureKeepsSessionAndRetryRecovers() async {
        let auth = MutableAuthService()
        let api = WorkspaceAccessMockAPI(mode: .serverError)
        let store = WorkspaceStore(configuration: testConfiguration(billingMode: .disabled))
        store.authService = auth
        store.api = api

        await store.signInWithApple()

        XCTAssertTrue(store.isSignedIn)
        guard case .failed(let message) = store.workspaceBootstrapState else {
            return XCTFail("Expected failed bootstrap state.")
        }
        XCTAssertFalse(message.isEmpty)

        api.mode = .success
        await store.retryWorkspaceBootstrap()

        XCTAssertTrue(store.isSignedIn)
        XCTAssertEqual(store.workspaceBootstrapState, .ready)
        XCTAssertEqual(store.selectedWorkspaceId, 5)
    }

    func testSharedHostedRetryUsesWorkspaceBootstrapWhenBillingIsDisabled() async {
        let auth = MutableAuthService(isAuthenticated: true)
        let api = WorkspaceAccessMockAPI(mode: .success)
        let store = WorkspaceStore(
            configuration: testConfiguration(billingMode: .disabled)
        )
        store.authService = auth
        store.api = api
        store.isSignedIn = true
        store.selectedWorkspaceId = 5
        store.workspaceBootstrapState = .failed(message: "Temporary failure.")
        var billingRefreshCount = 0

        let didRecover = await store.retryHostedWorkspaceAccess(
            billingIsEnabled: false
        ) {
            billingRefreshCount += 1
            return .notAllowed
        }

        XCTAssertTrue(didRecover)
        XCTAssertEqual(billingRefreshCount, 0)
        XCTAssertEqual(store.workspaceBootstrapState, .ready)
        XCTAssertTrue(store.hasCompletedInitialAccessCheck)
        XCTAssertEqual(api.workspaceSelectionReadCount, 1)
        XCTAssertEqual(api.getWorkspacesCallCount, 0)
    }

    func testSharedHostedRetryReusesCompletedWorkspaceWhenBillingIsDisabledAndNotForced() async {
        let auth = MutableAuthService(isAuthenticated: true)
        let api = WorkspaceAccessMockAPI(mode: .success)
        let store = WorkspaceStore(
            configuration: testConfiguration(billingMode: .disabled)
        )
        store.authService = auth
        store.api = api
        store.isSignedIn = true
        store.selectedWorkspaceId = 5

        let first = await store.retryHostedWorkspaceAccess(
            billingIsEnabled: false
        ) {
            XCTFail("Billing-disabled refresh must not invoke Billing.")
            return .notAllowed
        }
        let second = await store.retryHostedWorkspaceAccess(
            billingIsEnabled: false
        ) {
            XCTFail("Billing-disabled refresh must not invoke Billing.")
            return .notAllowed
        }

        XCTAssertTrue(first)
        XCTAssertTrue(second)
        XCTAssertEqual(api.workspaceSelectionReadCount, 1)
        XCTAssertEqual(api.getWorkspacesCallCount, 0)
    }

    func testSharedHostedRetryForceRefreshesCompletedWorkspaceWhenBillingIsDisabled() async {
        let auth = MutableAuthService(isAuthenticated: true)
        let api = WorkspaceAccessMockAPI(mode: .success)
        let store = WorkspaceStore(
            configuration: testConfiguration(billingMode: .disabled)
        )
        store.authService = auth
        store.api = api
        store.isSignedIn = true
        store.selectedWorkspaceId = 5

        let first = await store.retryHostedWorkspaceAccess(
            billingIsEnabled: false
        ) {
            XCTFail("Billing-disabled refresh must not invoke Billing.")
            return .notAllowed
        }
        let forced = await store.retryHostedWorkspaceAccess(
            billingIsEnabled: false,
            force: true
        ) {
            XCTFail("Billing-disabled refresh must not invoke Billing.")
            return .notAllowed
        }

        XCTAssertTrue(first)
        XCTAssertTrue(forced)
        XCTAssertEqual(api.workspaceSelectionReadCount, 2)
        XCTAssertEqual(api.getWorkspacesCallCount, 0)
    }

    func testSharedHostedRetryRequiresAllowedBillingRefreshBeforeWorkspaceLoad() async {
        let auth = MutableAuthService(isAuthenticated: true)
        let store = WorkspaceStore(
            configuration: testConfiguration(billingMode: .appleBackend)
        )
        store.authService = auth
        store.api = WorkspaceAccessMockAPI(mode: .success)
        store.isSignedIn = true

        let didRecover = await store.retryHostedWorkspaceAccess(
            billingIsEnabled: true
        ) {
            .notAllowed
        }

        XCTAssertFalse(didRecover)
        XCTAssertEqual(store.workspaceBootstrapState, .idle)
        XCTAssertFalse(store.hasCompletedInitialAccessCheck)
    }

    func testSharedHostedRetryRevalidatesAllowedBillingRevision() async {
        let auth = MutableAuthService(isAuthenticated: true)
        let store = WorkspaceStore(
            configuration: testConfiguration(billingMode: .appleBackend)
        )
        store.authService = auth
        store.api = WorkspaceAccessMockAPI(mode: .success)
        store.isSignedIn = true

        let didRecover = await store.retryHostedWorkspaceAccess(
            billingIsEnabled: true
        ) {
            .allowed(revision: 23)
        }

        XCTAssertTrue(didRecover)
        XCTAssertEqual(store.workspaceBootstrapState, .ready)
        XCTAssertEqual(
            store.hostedWorkspaceRevalidationState(
                for: 23,
                billingIsEnabled: true
            ),
            .idle
        )
    }

    func testBootstrapSessionExpirationReturnsToSignInWithFriendlyCopy() async {
        let auth = MutableAuthService()
        let store = WorkspaceStore(configuration: testConfiguration(billingMode: .disabled))
        store.authService = auth
        store.api = WorkspaceAccessMockAPI(mode: .sessionUnavailable)

        await store.signInWithApple()

        XCTAssertFalse(store.isSignedIn)
        XCTAssertFalse(auth.isAuthenticated)
        XCTAssertEqual(store.workspaceBootstrapState, .idle)
        XCTAssertEqual(store.errorMessage, "Your session expired. Sign in again.")
    }

    func testRejectedStoredRefreshSessionReturnsToSignInWithFriendlyCopy() async {
        let auth = MutableAuthService()
        auth.restoreStoredSessionError = AuthError.sessionUnavailable
        let store = WorkspaceStore(configuration: isolatedWorkspaceConfiguration, deletionRecoveryAccountLoader: { _ in nil })
        store.authService = auth

        await store.restoreAuthenticationSession()

        XCTAssertFalse(store.isSignedIn)
        XCTAssertTrue(store.hasCompletedAuthRestore)
        XCTAssertEqual(store.workspaceBootstrapState, .idle)
        XCTAssertEqual(store.errorMessage, "Your session expired. Sign in again.")
    }

    func testRejectedStoredSessionShowsRestrictedEnvironmentInsteadOfBillingFailure() async {
        let issue = EnvironmentAccessIssue(
            statusCode: 403,
            code: "environment_access_denied",
            traceId: "startup-restriction"
        )
        let auth = MutableAuthService()
        auth.restoreStoredSessionError = AuthError.environmentAccessDenied(issue)
        let store = WorkspaceStore(configuration: isolatedWorkspaceConfiguration, deletionRecoveryAccountLoader: { _ in nil })
        store.authService = auth

        await store.restoreAuthenticationSession()

        XCTAssertFalse(store.isSignedIn)
        XCTAssertTrue(store.hasCompletedAuthRestore)
        XCTAssertEqual(store.workspaceBootstrapState, .idle)
        XCTAssertEqual(store.signInAccessIssue, issue)
        XCTAssertNil(store.errorMessage)
        XCTAssertEqual(store.workspaceAccessState, .available)
        XCTAssertTrue(store.workspaces.isEmpty)
    }

    func testDirectSignInRestrictionUsesSameRecoveryAndApprovedRetryClearsIt() async {
        let issue = EnvironmentAccessIssue(
            statusCode: 403,
            code: "environment_access_denied",
            traceId: "direct-restriction"
        )
        let auth = MutableAuthService()
        auth.signInWithAppleError = AuthError.environmentAccessDenied(issue)
        let store = WorkspaceStore(
            configuration: testConfiguration(billingMode: .appleBackend)
        )
        store.authService = auth

        await store.signInWithApple()

        XCTAssertFalse(store.isSignedIn)
        XCTAssertEqual(store.signInAccessIssue, issue)
        XCTAssertNil(store.errorMessage)
        XCTAssertEqual(auth.signOutCount, 1)

        auth.signInWithAppleError = nil
        await store.signInWithApple()

        XCTAssertTrue(store.isSignedIn)
        XCTAssertNil(store.signInAccessIssue)
        XCTAssertNil(store.errorMessage)
    }

    func testActiveRestrictedSessionClearsWorkspaceAndIsIdempotent() async {
        let issue = EnvironmentAccessIssue(
            statusCode: 403,
            code: "environment_access_denied",
            traceId: "active-restriction"
        )
        let duplicateIssue = EnvironmentAccessIssue(
            statusCode: 403,
            code: "environment_access_denied",
            traceId: "another-request-trace"
        )
        let auth = MutableAuthService(isAuthenticated: true)
        let store = WorkspaceStore(configuration: isolatedWorkspaceConfiguration)
        store.authService = auth
        store.isSignedIn = true
        store.workspaces = [workspace(id: 5, name: "Personal")]
        store.selectedWorkspaceId = 5
        store.boards = [board(id: 8, workspaceId: 5, name: "Board")]

        await store.handleAccountAccessRecovery(.environmentRestricted(issue))
        await store.handleAccountAccessRecovery(.environmentRestricted(duplicateIssue))

        XCTAssertFalse(store.isSignedIn)
        XCTAssertFalse(auth.isAuthenticated)
        XCTAssertEqual(auth.signOutCount, 1)
        XCTAssertEqual(store.signInAccessIssue, issue)
        XCTAssertNil(store.errorMessage)
        XCTAssertTrue(store.workspaces.isEmpty)
        XCTAssertTrue(store.boards.isEmpty)
        XCTAssertTrue(store.tasks.isEmpty)
    }

    func testConcurrentRestrictedRecoveryRunsSignOutLifecycleOnce() async {
        let issue = EnvironmentAccessIssue(
            statusCode: 403,
            code: "environment_access_denied",
            traceId: "concurrent-restriction"
        )
        let duplicateIssue = EnvironmentAccessIssue(
            statusCode: 403,
            code: "environment_access_denied",
            traceId: "concurrent-restriction-second-request"
        )
        let gate = SuspendedWorkspaceLoadGate()
        let counter = AsyncCallCounter()
        let auth = MutableAuthService(isAuthenticated: true)
        let store = WorkspaceStore(configuration: isolatedWorkspaceConfiguration)
        store.authService = auth
        store.isSignedIn = true
        store.willSignOut = {
            await counter.increment()
            await gate.wait()
        }

        let callbackRecovery = Task { @MainActor in
            await store.handleAccountAccessRecovery(.environmentRestricted(issue))
        }
        await gate.waitUntilEntered()

        let originatingRequestRecovery = Task { @MainActor in
            await store.handleAccountAccessRecovery(.environmentRestricted(duplicateIssue))
        }
        await originatingRequestRecovery.value
        await gate.resume()
        await callbackRecovery.value

        let lifecycleCallCount = await counter.value
        XCTAssertEqual(lifecycleCallCount, 1)
        XCTAssertEqual(auth.signOutCount, 1)
        XCTAssertFalse(store.isSignedIn)
        XCTAssertEqual(store.signInAccessIssue, issue)
    }

    func testLateSessionExpirationCannotReplaceRestrictedEnvironmentRecovery() async {
        let issue = EnvironmentAccessIssue(
            statusCode: 403,
            code: "environment_access_denied",
            traceId: "terminal-restriction"
        )
        let auth = MutableAuthService(isAuthenticated: true)
        let store = WorkspaceStore(configuration: isolatedWorkspaceConfiguration)
        store.authService = auth
        store.isSignedIn = true

        await store.handleAccountAccessRecovery(.environmentRestricted(issue))
        await store.handleAccountAccessRecovery(.sessionExpired)

        XCTAssertFalse(store.isSignedIn)
        XCTAssertEqual(auth.signOutCount, 1)
        XCTAssertEqual(store.signInAccessIssue, issue)
        XCTAssertNil(store.errorMessage)
    }

    func testAuthenticationRestoreCallersJoinOneStartupFlight() async {
        let gate = SuspendedWorkspaceLoadGate()
        let auth = MutableAuthService(isAuthenticated: false)
        auth.restoreStoredSessionResult = false
        auth.restoreGate = gate
        let store = WorkspaceStore(configuration: isolatedWorkspaceConfiguration, deletionRecoveryAccountLoader: { _ in nil })
        store.authService = auth

        let first = Task { @MainActor in
            await store.restoreAuthenticationSession()
        }
        await gate.waitUntilEntered()
        let second = Task { @MainActor in
            await store.restoreAuthenticationSession()
        }
        await Task.yield()
        await gate.resume()
        await first.value
        await second.value

        XCTAssertEqual(auth.restoreStoredSessionCallCount, 1)
        XCTAssertTrue(store.hasCompletedAuthRestore)
        XCTAssertFalse(store.isSignedIn)
    }

    func testDeletionRecoveryStorageFailureCompletesRestoreWithoutStartingAuthentication() async {
        let auth = MutableAuthService(isAuthenticated: false)
        let store = WorkspaceStore(configuration: isolatedWorkspaceConfiguration, deletionRecoveryAccountLoader: { _ in
            throw AccountDeletionClientError.secureStorage
        })
        store.authService = auth

        await store.restoreAuthenticationSession()

        XCTAssertEqual(auth.restoreStoredSessionCallCount, 0)
        XCTAssertTrue(store.hasCompletedAuthRestore)
        XCTAssertFalse(store.isSignedIn)
        XCTAssertEqual(store.workspaceBootstrapState, .idle)
        XCTAssertNotNil(store.errorMessage)
    }

    func testSignOutClearsObservableSignedInState() async {
        let auth = MutableAuthService(isAuthenticated: true)
        let store = WorkspaceStore(configuration: isolatedWorkspaceConfiguration)
        store.authService = auth
        store.isSignedIn = auth.isAuthenticated
        store.workspaces = [workspace(id: 5, name: "Personal")]
        store.selectedWorkspaceId = 5

        await store.signOut()

        XCTAssertFalse(store.isSignedIn)
        XCTAssertFalse(auth.isAuthenticated)
        XCTAssertTrue(store.workspaces.isEmpty)
        XCTAssertEqual(store.selectedWorkspaceId, 0)
    }

    func testConfirmedCleanupFailureAtLaunchKeepsRecoveryAvailableAndSurvivesSheetCancellation() async throws {
        var configuration = isolatedWorkspaceConfiguration
        configuration.apiBaseURL = try XCTUnwrap(URL(string: "https://cleanup-\(UUID().uuidString).invalid"))
        let auth = MutableAuthService(isAuthenticated: true)
        let id = try XCTUnwrap(auth.currentUser?.id)
        let storage = AccountDeletionReceiptStore(baseURL: configuration.apiBaseURL, accountID: id)
        try await storage.write(.init(receipt: nil, requestMayHaveBeenAccepted: false, completedOperationID: "42"))
        addTeardownBlock {
            _ = try await storage.read()
            try await storage.clear()
        }
        let store = WorkspaceStore(configuration: configuration)
        store.authService = auth
        await store.restoreAuthenticationSession()
        XCTAssertTrue(store.hasCompletedAuthRestore)
        XCTAssertTrue(store.hasPendingAccountDeletion)
        XCTAssertTrue(store.isSignedIn)
        XCTAssertNotNil(store.errorMessage)
        XCTAssertEqual(auth.restoreStoredSessionCallCount, 0)
        auth.allowConfirmedCleanup = true
        let sheet = Task { @MainActor in await store.handleAccountDeleted() }
        sheet.cancel()
        await sheet.value
        XCTAssertFalse(store.isSignedIn)
        XCTAssertNil(auth.currentUser)
        XCTAssertNil(store.errorMessage)
        let saved = try await storage.read()
        XCTAssertNil(saved)
    }

    func testRecoverySignOutPreservesReceiptWithoutClaimingDeletionCompleted() async throws {
        var configuration = isolatedWorkspaceConfiguration
        configuration.apiBaseURL = try XCTUnwrap(URL(string: "https://deletion-signout-\(UUID().uuidString).invalid"))
        let auth = MutableAuthService(isAuthenticated: true)
        let accountID = try XCTUnwrap(auth.currentUser?.id)
        let persistence = AccountDeletionReceiptStore(baseURL: configuration.apiBaseURL, accountID: accountID)
        let record = AccountDeletionRecoveryRecord(receipt: "fixture-recovery-receipt",
                                                    requestMayHaveBeenAccepted: true, operationID: "qa")
        try await persistence.write(record)
        addTeardownBlock { try await persistence.clear() }
        let store = WorkspaceStore(configuration: configuration)
        store.authService = auth
        store.isSignedIn = true
        let generation = store.accountSessionGeneration

        await store.signOut()

        XCTAssertFalse(store.isSignedIn)
        XCTAssertFalse(auth.isAuthenticated)
        XCTAssertGreaterThan(store.accountSessionGeneration, generation)
        XCTAssertNil(store.signInNoticeMessage)
        XCTAssertNil(store.errorMessage)
        let saved = try await persistence.read()
        let available = try await AccountDeletionReceiptStore.hasSavedRecovery(baseURL: configuration.apiBaseURL)
        XCTAssertEqual(saved, record)
        XCTAssertTrue(available)
    }

    func testAppleAuthorizationCancellationIsQuiet() async {
        let auth = MutableAuthService()
        auth.signInWithAppleError = NSError(
            domain: "com.apple.AuthenticationServices.AuthorizationError",
            code: 1001
        )
        let store = WorkspaceStore(configuration: isolatedWorkspaceConfiguration)
        store.authService = auth
        store.isSignedIn = auth.isAuthenticated

        await store.signInWithApple()

        XCTAssertFalse(store.isSignedIn)
        XCTAssertNil(store.errorMessage)
        XCTAssertFalse(store.isWorkspaceAccessLocked)
    }

    func testMicrosoftAuthorizationCancellationIsQuiet() async {
        let auth = MutableAuthService()
        auth.signInWithMicrosoftError = CancellationError()
        let store = WorkspaceStore(configuration: isolatedWorkspaceConfiguration)
        store.authService = auth
        store.isSignedIn = auth.isAuthenticated

        await store.signInWithMicrosoft()

        XCTAssertFalse(store.isSignedIn)
        XCTAssertNil(store.errorMessage)
        XCTAssertFalse(store.isWorkspaceAccessLocked)
    }

    func testAppleAuthorizationCancellationPreservesRestrictedEnvironmentWarning() async {
        let issue = EnvironmentAccessIssue(
            statusCode: 403,
            code: "environment_access_denied",
            traceId: "prior-restriction"
        )
        let auth = MutableAuthService()
        auth.signInWithAppleError = NSError(
            domain: "com.apple.AuthenticationServices.AuthorizationError",
            code: 1001
        )
        let store = WorkspaceStore(configuration: isolatedWorkspaceConfiguration)
        store.authService = auth
        store.isSignedIn = auth.isAuthenticated
        store.signInAccessIssue = issue

        await store.signInWithApple()

        XCTAssertFalse(store.isSignedIn)
        XCTAssertEqual(store.signInAccessIssue, issue)
        XCTAssertNil(store.errorMessage)
    }

    func testRefreshLocksWorkspaceAccessInsteadOfShowingAlert() async {
        let store = WorkspaceStore(configuration: isolatedWorkspaceConfiguration)
        store.api = WorkspaceAccessMockAPI(mode: .workspaceAccessRequired)

        await store.refresh()

        XCTAssertTrue(store.isWorkspaceAccessLocked)
        XCTAssertTrue(store.hasCompletedInitialAccessCheck)
        XCTAssertNil(store.errorMessage)
        XCTAssertEqual(
            store.workspaceAccessState,
            .subscriptionRequired(message: expectedAccessDenial)
        )
        XCTAssertEqual(store.workspaceAccessMessage, expectedAccessDenial)
    }

    func testRefreshClassifiesBillingUnavailableSeparatelyFromSubscriptionRequired() async {
        let store = WorkspaceStore(configuration: isolatedWorkspaceConfiguration)
        store.api = WorkspaceAccessMockAPI(mode: .workspaceAccessUnavailable)

        await store.refresh()

        let expectedIssue = WorkspaceAccessMockAPI.billingUnavailableIssue
        XCTAssertTrue(store.isWorkspaceAccessLocked)
        XCTAssertTrue(store.hasCompletedInitialAccessCheck)
        XCTAssertEqual(store.workspaceAccessState, .billingUnavailable(expectedIssue))
        XCTAssertEqual(store.workspaceAccessMessage, expectedIssue.message)
        XCTAssertNil(store.errorMessage)
    }

    func testRefreshSuccessClearsWorkspaceAccessLock() async {
        let store = WorkspaceStore(configuration: isolatedWorkspaceConfiguration)
        store.api = WorkspaceAccessMockAPI(mode: .workspaceAccessRequired)
        await store.refresh()
        XCTAssertTrue(store.isWorkspaceAccessLocked)

        store.api = WorkspaceAccessMockAPI(mode: .success)
        let didRefresh = await store.refresh()

        XCTAssertTrue(didRefresh)
        XCTAssertFalse(store.isWorkspaceAccessLocked)
        XCTAssertTrue(store.hasCompletedInitialAccessCheck)
        XCTAssertNil(store.errorMessage)
        XCTAssertEqual(store.selectedWorkspaceId, 5)
    }

    func testNonWorkspaceAccessErrorStillShowsAlertMessage() async {
        let store = WorkspaceStore(configuration: isolatedWorkspaceConfiguration)
        store.api = WorkspaceAccessMockAPI(mode: .serverError)

        let didRefresh = await store.refresh()

        XCTAssertFalse(didRefresh)
        XCTAssertFalse(store.isWorkspaceAccessLocked)
        XCTAssertEqual(store.errorMessage, "Temporary failure.")
    }

    func testKoraLinkUsesFreshExactTaskAndWaitsForCoverDismissal() async throws {
        let (store, api, coordinator, message, url) = try koraTaskLinkFixture()
        await coordinator.openTaskLink(url, messageID: message.id, using: store, waitsForDismissal: true)
        XCTAssertEqual(api.taskMetadataRequests, ["5:42"])
        XCTAssertTrue(api.exactTaskRequests.isEmpty)
        XCTAssertFalse(coordinator.isPresented)
        XCTAssertFalse(store.isTaskEditorPresented)
        await coordinator.completeTaskNavigation(using: store)
        XCTAssertTrue(store.isTaskEditorPresented)
        XCTAssertEqual(store.selectedTask?.id, 42)
        XCTAssertEqual(store.selectedTask?.title, "Fresh exact task")
        XCTAssertEqual(store.selectedTask?.boardId, 7)
        XCTAssertEqual(store.selectedBoardId, 7)
        XCTAssertEqual(store.selectedTaskWorkspaceId, 5)
        XCTAssertEqual(coordinator.viewModel.messages.count, 1)
        store.closeTaskEditor()
        coordinator.present()
        await coordinator.openTaskLink(url, messageID: message.id, using: store, waitsForDismissal: false)
        XCTAssertEqual(api.taskMetadataRequests, ["5:42", "5:42"])
        XCTAssertTrue(api.exactTaskRequests.isEmpty)
        XCTAssertEqual(store.selectedTask?.id, 42)
    }

    func testKoraMissingTaskDoesNotUseCacheOrDismissChat() async throws {
        let (store, api, coordinator, message, url) = try koraTaskLinkFixture()
        api.tasksByWorkspace = [:]
        await coordinator.openTaskLink(url, messageID: message.id, using: store, waitsForDismissal: false)
        XCTAssertTrue(coordinator.isPresented)
        XCTAssertFalse(store.isTaskEditorPresented)
        XCTAssertNotNil(coordinator.viewModel.errorMessage)
        XCTAssertEqual(api.taskMetadataRequests, ["5:42"])
        XCTAssertTrue(api.exactTaskRequests.isEmpty)
    }

    func testKoraRejectsForeignWorkspaceAndGuessedTaskBeforeLookup() async throws {
        let (store, api, coordinator, message, url) = try koraTaskLinkFixture()
        store.selectedWorkspaceId = 9
        await coordinator.openTaskLink(url, messageID: message.id, using: store, waitsForDismissal: false)
        store.selectedWorkspaceId = 5
        coordinator.viewModel.messages[0].actions = []
        await coordinator.openTaskLink(url, messageID: message.id, using: store, waitsForDismissal: false)
        XCTAssertTrue(api.exactTaskRequests.isEmpty)
        XCTAssertTrue(api.taskMetadataRequests.isEmpty)
        XCTAssertFalse(store.isTaskEditorPresented)
        XCTAssertTrue(coordinator.isPresented)
    }

    func testKoraMissingSavedLinkUsesTaskSpecificErrorAndCanRetry() async throws {
        for status in [404, 410] {
            let (store, api, coordinator, message, url) = try koraTaskLinkFixture()
            api.exactTaskError = APIError.requestFailed(status, APIError.workspaceRouteMissingMessage)
            await coordinator.openTaskLink(url, messageID: message.id, using: store, waitsForDismissal: false)
            XCTAssertEqual(coordinator.viewModel.errorMessage,
                           "This task is no longer available. It may have been deleted or you may no longer have access.")
            XCTAssertTrue(coordinator.isPresented)
            XCTAssertFalse(store.isTaskEditorPresented)
            XCTAssertEqual(store.tasks[0].boardId, 1)
            api.exactTaskError = nil
            await coordinator.openTaskLink(url, messageID: message.id, using: store, waitsForDismissal: false)
            XCTAssertNil(coordinator.viewModel.errorMessage)
            XCTAssertTrue(store.isTaskEditorPresented)
            XCTAssertEqual(store.selectedTask?.id, 42)
        }
    }

    func testKoraTransientLookupErrorIsNotMisreportedAsDeletedTask() async throws {
        let (store, api, coordinator, message, url) = try koraTaskLinkFixture()
        api.exactTaskError = APIError.requestFailed(503, "Service is temporarily unavailable.")
        await coordinator.openTaskLink(url, messageID: message.id, using: store, waitsForDismissal: false)
        XCTAssertEqual(coordinator.viewModel.errorMessage, "Service is temporarily unavailable.")
        XCTAssertTrue(coordinator.isPresented)
        XCTAssertFalse(store.isTaskEditorPresented)
    }

    func testKoraDropsLookupWhenAccountWorkspaceConversationOrPresentationChanges() async throws {
        for change in ["account", "workspace", "conversation", "dismiss"] {
            let (store, api, coordinator, message, url) = try koraTaskLinkFixture()
            let gate = SuspendedWorkspaceLoadGate()
            api.taskLinkMetadataGate = gate
            let open = Task { @MainActor in
                await coordinator.openTaskLink(url, messageID: message.id, using: store, waitsForDismissal: false)
            }
            guard await awaitWorkspaceGate(gate, completing: open) else { return }
            switch change {
            case "account": coordinator.reset()
            case "workspace": store.selectedWorkspaceId = 9
            case "conversation": coordinator.viewModel.startNewChat()
            default: coordinator.dismiss()
            }
            await gate.resume()
            await open.value
            XCTAssertFalse(store.isTaskEditorPresented, change)
        }
    }

    func testKoraRechecksWorkspaceAfterCoverDismissal() async throws {
        let (store, _, coordinator, message, url) = try koraTaskLinkFixture()
        await coordinator.openTaskLink(url, messageID: message.id, using: store, waitsForDismissal: true)
        store.selectedWorkspaceId = 9
        await coordinator.completeTaskNavigation(using: store)
        XCTAssertFalse(store.isTaskEditorPresented)
    }

    func testKoraRepeatedTapCoalescesExactLookup() async throws {
        let (store, api, coordinator, message, url) = try koraTaskLinkFixture()
        let gate = SuspendedWorkspaceLoadGate()
        api.taskLinkMetadataGate = gate
        let first = Task { @MainActor in
            await coordinator.openTaskLink(url, messageID: message.id, using: store, waitsForDismissal: true)
        }
        guard await awaitWorkspaceGate(gate, completing: first) else { return }
        await coordinator.openTaskLink(url, messageID: message.id, using: store, waitsForDismissal: true)
        XCTAssertEqual(api.taskMetadataRequests, ["5:42"])
        XCTAssertTrue(api.exactTaskRequests.isEmpty)
        await gate.resume()
        await first.value
        await coordinator.completeTaskNavigation(using: store)
        XCTAssertEqual(store.selectedTask?.id, 42)
    }

    func testKoraRejectsMismatchedAuthenticatedResponse() async throws {
        for mismatch in ["task", "workspace", "board"] {
            let (store, api, coordinator, message, url) = try koraTaskLinkFixture()
            var response = api.tasksByWorkspace[5]![0]
            switch mismatch {
            case "task": response.id = 43
            case "workspace": response.workspaceId = 9
            default: response.boardId = 0
            }
            api.exactTaskOverride = response
            await coordinator.openTaskLink(url, messageID: message.id, using: store, waitsForDismissal: false)
            XCTAssertFalse(store.isTaskEditorPresented, mismatch)
            XCTAssertTrue(coordinator.isPresented, mismatch)
            XCTAssertNotNil(coordinator.viewModel.errorMessage, mismatch)
        }
    }

    func testKoraDropsLookupOnCancellationMessageRemovalOrRealAccountGenerationChange() async throws {
        for change in ["cancel", "message", "account"] {
            let (store, api, coordinator, message, url) = try koraTaskLinkFixture()
            let gate = SuspendedWorkspaceLoadGate()
            api.taskLinkMetadataGate = gate
            let open = Task { @MainActor in
                await coordinator.openTaskLink(url, messageID: message.id, using: store, waitsForDismissal: false)
            }
            guard await awaitWorkspaceGate(gate, completing: open) else { return }
            switch change {
            case "cancel": open.cancel()
            case "message": coordinator.viewModel.messages = []
            default:
                var configuration = store.configuration
                configuration.apiBaseURL = URL(string: "https://example.invalid")!
                store.applyConfiguration(configuration)
            }
            await gate.resume()
            await open.value
            XCTAssertFalse(store.isTaskEditorPresented, change)
        }
    }

    func testKoraExactTaskProjectionDoesNotEraseBoardChecklist() async throws {
        let (store, _, coordinator, message, url) = try koraTaskLinkFixture()
        store.configuration.authMode = .localDevelopment
        let step = TaskStep(id: 1, taskId: 42, title: "Step", isComplete: false, position: 0, completedAt: nil)
        store.tasks[0].steps = [step]
        store.tasks[0].checklistCount = 1
        store.tasks[0].completedChecklistCount = 0
        await coordinator.openTaskLink(url, messageID: message.id, using: store, waitsForDismissal: false)
        XCTAssertEqual(store.selectedTaskSteps, [step])
        store.closeTaskEditor()
        XCTAssertEqual(store.tasks.first(where: { $0.id == 42 })?.steps, [step])
        XCTAssertEqual(store.tasks.first(where: { $0.id == 42 })?.checklistCount, 1)
    }

    func testKoraDeniedTaskKeepsChatOpenWithoutCachedFallback() async throws {
        let (store, api, coordinator, message, url) = try koraTaskLinkFixture()
        api.exactTaskError = APIError.requestFailed(403, "You do not have access to this task.")
        await coordinator.openTaskLink(url, messageID: message.id, using: store, waitsForDismissal: false)
        XCTAssertTrue(coordinator.isPresented)
        XCTAssertFalse(store.isTaskEditorPresented)
        XCTAssertNotNil(coordinator.viewModel.errorMessage)
        XCTAssertEqual(store.tasks[0].boardId, 1)
    }

    func testKoraAuthoritativeEmptyChecklistReplacesCachedSteps() async throws {
        let (store, api, coordinator, message, url) = try koraTaskLinkFixture()
        store.configuration.authMode = .localDevelopment
        store.tasks[0].steps = [TaskStep(id: 1, taskId: 42, title: "Old", isComplete: false, position: 0, completedAt: nil)]
        api.stepsOverride = []
        await coordinator.openTaskLink(url, messageID: message.id, using: store, waitsForDismissal: false)
        XCTAssertEqual(store.selectedTaskSteps, [])
        XCTAssertEqual(store.tasks[0].steps, [])
        XCTAssertEqual(store.tasks[0].checklistCount, 0)
    }

    func testKoraWorkspaceRefreshInvalidatesPendingLookup() async throws {
        let (store, api, coordinator, message, url) = try koraTaskLinkFixture()
        let gate = SuspendedWorkspaceLoadGate()
        api.taskLinkMetadataGate = gate
        let open = Task { @MainActor in
            await coordinator.openTaskLink(url, messageID: message.id, using: store, waitsForDismissal: false)
        }
        guard await awaitWorkspaceGate(gate, completing: open) else { return }
        api.taskLinkMetadataGate = nil
        do {
            try await store.loadWorkspace(forceBoardId: 7)
        } catch {
            open.cancel()
            await gate.resume()
            await open.value
            throw error
        }
        await gate.resume()
        await open.value
        XCTAssertFalse(store.isTaskEditorPresented)
    }

    func testKoraMetadataLookupRejectsReplacedAPISessionOrNewEditorOnSuccessAndFailure() async throws {
        for failure in [false, true] {
            for change in ["api", "auth", "session", "editor"] {
                let (store, api, coordinator, message, url) = try koraTaskLinkFixture()
                let gate = SuspendedWorkspaceLoadGate()
                api.taskLinkMetadataGate = gate
                api.exactTaskError = failure ? APIError.requestFailed(401, "Old session denied") : nil
                let opening = Task { @MainActor in
                    await coordinator.openTaskLink(url, messageID: message.id, using: store, waitsForDismissal: false)
                }
                guard await awaitWorkspaceGate(gate, completing: opening) else { return }
                switch change {
                case "api": store.api = CrossWorkspaceTaskMockAPI()
                case "auth": store.authService = MutableAuthService(isAuthenticated: true)
                case "session": try await store.authService.signIn()
                default:
                    api.taskLinkMetadataGate = nil
                    await store.openTask(task(id: 43, boardId: 1, workspaceId: 5, workspaceName: "Personal"))
                    store.selectedTask?.description = "New independent draft"
                }
                await gate.resume()
                await opening.value
                XCTAssertEqual(api.taskMetadataRequests, ["5:42"])
                XCTAssertTrue(api.exactTaskRequests.isEmpty)
                XCTAssertNil(coordinator.viewModel.errorMessage, change)
                XCTAssertTrue(coordinator.isPresented, change)
                if change == "editor" {
                    XCTAssertEqual(store.selectedTask?.id, 43)
                    XCTAssertEqual(store.selectedTask?.description, "New independent draft")
                } else {
                    XCTAssertFalse(store.isTaskEditorPresented, change)
                }
            }
        }
    }

    func testKoraPendingCoverNavigationRechecksAPIAuthAndEditorOwnership() async throws {
        for change in ["api", "auth", "editor"] {
            let (store, _, coordinator, message, url) = try koraTaskLinkFixture()
            await coordinator.openTaskLink(url, messageID: message.id, using: store, waitsForDismissal: true)
            switch change {
            case "api": store.api = CrossWorkspaceTaskMockAPI()
            case "auth": store.authService = MutableAuthService(isAuthenticated: true)
            default:
                await store.openTask(task(id: 43, boardId: 1, workspaceId: 5, workspaceName: "Personal"))
            }
            await coordinator.completeTaskNavigation(using: store)
            XCTAssertNotEqual(store.selectedTask?.id, 42, change)
        }
    }

    func testLocalKoraLinkKeepsExactTaskReadWithoutMetadata() async throws {
        let (store, api, coordinator, message, url) = try koraTaskLinkFixture()
        store.configuration.authMode = .localDevelopment
        store.authService = MutableAuthService()
        await coordinator.openTaskLink(url, messageID: message.id, using: store, waitsForDismissal: false)
        XCTAssertEqual(api.exactTaskRequests, ["5:42"])
        XCTAssertTrue(api.taskMetadataRequests.isEmpty)
        XCTAssertEqual(store.selectedTask?.title, "Fresh exact task")
    }

    private func koraTaskLinkFixture() throws -> (WorkspaceStore, CrossWorkspaceTaskMockAPI, KoraPresentationCoordinator, AiChatMessage, URL) {
        let api = CrossWorkspaceTaskMockAPI()
        let store = WorkspaceStore(configuration: isolatedWorkspaceConfiguration)
        store.configuration.authMode = .microsoft
        store.api = api
        store.authService = MutableAuthService(isAuthenticated: true)
        store.isSignedIn = true
        store.selectedWorkspaceId = 5
        store.workspaces = [workspace(id: 5, name: "Personal")]
        store.boards = [board(id: 1, workspaceId: 5, name: "Old"), board(id: 7, workspaceId: 5, name: "Current")]
        store.tasks = [task(id: 42, boardId: 1, workspaceId: 5, workspaceName: "Personal")]
        var fresh = task(id: 42, boardId: 7, workspaceId: 5, workspaceName: "Personal")
        fresh.title = "Fresh exact task"
        api.tasksByWorkspace[5] = [fresh]
        let link = "/boards?workspaceId=5&taskId=42&boardId=1"
        let action = AiConversationAction(id: 1, conversationMessageId: 2, name: "search_tasks", description: "Search",
                                          status: "applied", resultContent: "Found 1 task.\n\n- [Task](\(link))",
                                          success: true, isAutoApplied: true, createdAt: Date())
        let message = AiChatMessage(role: .assistant, content: "Found tasks", actions: [action])
        let coordinator = KoraPresentationCoordinator()
        coordinator.viewModel.selectedConversation = koraConversationDetail(id: 12, title: "Search").summary
        coordinator.viewModel.messages = [message]
        coordinator.present()
        return (store, api, coordinator, message, try XCTUnwrap(URL(string: link)))
    }

    func testOpeningCrossWorkspaceTaskDoesNotChangeSelectedWorkspace() async {
        let api = CrossWorkspaceTaskMockAPI()
        let store = WorkspaceStore(configuration: isolatedWorkspaceConfiguration)
        store.api = api
        store.workspaces = [
            workspace(id: 5, name: "Personal"),
            workspace(id: 9, name: "Client")
        ]
        store.selectedWorkspaceId = 5
        store.boards = [board(id: 1, name: "Personal Board")]
        store.columnsByBoard = [1: [column(id: 11, boardId: 1, name: "Open")]]
        store.tasks = [task(id: 1, boardId: 1, workspaceId: 5, workspaceName: "Personal")]

        await store.openTask(task(id: 42, boardId: 7, workspaceId: 9, workspaceName: "Client", boardName: "Client Board", columnName: "Ready"))

        XCTAssertEqual(store.selectedWorkspaceId, 5)
        XCTAssertEqual(store.selectedTaskWorkspaceId, 9)
        XCTAssertEqual(api.stepsWorkspaceId, 9)
        XCTAssertEqual(store.selectedTask?.id, 42)
        XCTAssertEqual(store.editorCatalogViewport.boards.selected?.name, "Client Board")
        XCTAssertEqual(store.editorBoards.first?.name, "Client Board")
        XCTAssertTrue(store.selectedTaskWorkspaceData?.boards.isEmpty == true)
    }

    func testRetryTaskEditorWorkspaceMetadataReloadsCurrentCrossWorkspaceCatalog() async {
        let api = CrossWorkspaceTaskMockAPI()
        api.tagsByWorkspace[9] = [
            TaskTag(
                id: 1,
                workspaceId: 9,
                name: "Initial",
                normalizedName: "initial",
                colorHex: "#0A84FF",
                createdAt: nil,
                updatedAt: nil
            )
        ]
        let store = WorkspaceStore(configuration: isolatedWorkspaceConfiguration)
        store.api = api
        store.workspaces = [
            workspace(id: 5, name: "Personal"),
            workspace(id: 9, name: "Client")
        ]
        store.selectedWorkspaceId = 5

        await store.openTask(
            task(
                id: 42,
                boardId: 7,
                workspaceId: 9,
                workspaceName: "Client",
                boardName: "Client Board",
                columnName: "Ready"
            )
        )
        _ = await store.editorTagCatalogViewport.loadCatalog(query: "")
        api.tagsByWorkspace[9] = [
            TaskTag(
                id: 2,
                workspaceId: 9,
                name: "Reloaded",
                normalizedName: "reloaded",
                colorHex: "#30D158",
                createdAt: nil,
                updatedAt: nil
            )
        ]

        let didRetry = await store.retryTaskEditorWorkspaceMetadata()

        XCTAssertTrue(didRetry)
        XCTAssertEqual(store.selectedWorkspaceId, 5)
        XCTAssertEqual(store.selectedTaskWorkspaceData?.workspaceId, 9)
        XCTAssertTrue(store.selectedTaskWorkspaceData?.tagCatalog.isEmpty == true)
        XCTAssertEqual(store.editorTagCatalogViewport.catalog.window?.items.map(\.name), ["Reloaded"])
        XCTAssertEqual(api.fullTagLoads, 0)
        XCTAssertNil(store.selectedTaskWorkspaceData?.errorMessage)
    }

    func testRetryTaskEditorWorkspaceMetadataReportsFailureAndRetainsCachedCatalog() async {
        let cachedTag = TaskTag(
            id: 1,
            workspaceId: 9,
            name: "Cached",
            normalizedName: "cached",
            colorHex: "#0A84FF",
            createdAt: nil,
            updatedAt: nil
        )
        let api = CrossWorkspaceTaskMockAPI()
        api.tagsByWorkspace[9] = [cachedTag]
        let store = WorkspaceStore(configuration: isolatedWorkspaceConfiguration)
        store.api = api
        store.workspaces = [
            workspace(id: 5, name: "Personal"),
            workspace(id: 9, name: "Client")
        ]
        store.selectedWorkspaceId = 5

        await store.openTask(
            task(
                id: 42,
                boardId: 7,
                workspaceId: 9,
                workspaceName: "Client",
                boardName: "Client Board",
                columnName: "Ready"
            )
        )
        _ = await store.editorTagCatalogViewport.loadCatalog(query: "")
        api.tagLoadError = TestError.unimplemented

        let didRetry = await store.retryTaskEditorWorkspaceMetadata()

        XCTAssertFalse(didRetry)
        XCTAssertEqual(store.selectedWorkspaceId, 5)
        XCTAssertTrue(store.selectedTaskWorkspaceData?.tagCatalog.isEmpty == true)
        XCTAssertEqual(store.editorTagCatalogViewport.catalog.window?.items, [cachedTag])
        XCTAssertFalse(store.selectedTaskWorkspaceData?.isLoading ?? true)
        XCTAssertNotNil(store.selectedTaskWorkspaceData?.errorMessage)
    }

    func testRetryTaskEditorWorkspaceMetadataReturnsFalseForSelectedWorkspaceTask() async {
        let api = CrossWorkspaceTaskMockAPI()
        let store = WorkspaceStore(configuration: isolatedWorkspaceConfiguration)
        store.api = api
        store.selectedWorkspaceId = 5
        store.workspaces = [workspace(id: 5, name: "Personal")]
        store.boards = [board(id: 1, workspaceId: 5, name: "Personal Board")]
        let currentTask = task(id: 1, boardId: 1, workspaceId: 5, workspaceName: "Personal")
        store.tasks = [currentTask]
        await store.openTask(currentTask)

        let didRetry = await store.retryTaskEditorWorkspaceMetadata()

        XCTAssertFalse(didRetry)
    }

    func testClosingTaskEditorInvalidatesSuspendedMetadataRetry() async {
        let api = CrossWorkspaceTaskMockAPI()
        let store = WorkspaceStore(configuration: isolatedWorkspaceConfiguration)
        store.api = api
        store.workspaces = [
            workspace(id: 5, name: "Personal"),
            workspace(id: 9, name: "Client")
        ]
        store.selectedWorkspaceId = 5
        await store.openTask(
            task(
                id: 42,
                boardId: 7,
                workspaceId: 9,
                workspaceName: "Client",
                boardName: "Client Board",
                columnName: "Ready"
            )
        )

        let gate = SuspendedWorkspaceLoadGate()
        api.tagLoadGate = gate
        let retry = Task { @MainActor in
            await store.retryTaskEditorWorkspaceMetadata()
        }
        await gate.waitUntilEntered()

        store.closeTaskEditor()
        await gate.resume()
        let didRetry = await retry.value

        XCTAssertFalse(didRetry)
        XCTAssertNil(store.selectedTaskWorkspaceData)
        XCTAssertNil(store.selectedTask)
    }

    func testPagedTaskEditorIsPresentedOnlyWithAuthoritativeChecklist() async {
        let controlledSteps = ControlledStepResponses()
        let api = CrossWorkspaceTaskMockAPI()
        api.controlledStepResponses = controlledSteps
        let store = WorkspaceStore(configuration: isolatedWorkspaceConfiguration)
        store.api = api
        store.selectedWorkspaceId = 5
        store.workspaces = [workspace(id: 5, name: "Personal")]
        let projection = task(id: 1, boardId: 1, workspaceId: 5, workspaceName: "Personal")
        store.tasks = [projection]

        let open = Task { @MainActor in await store.openTask(projection) }
        await controlledSteps.waitUntilPendingCount(1)
        XCTAssertFalse(store.isTaskEditorPresented)
        XCTAssertNil(store.selectedTask, "An unloaded projection must not become an editable draft")
        await controlledSteps.succeed(taskID: projection.id, title: "Loaded checklist")
        await open.value

        XCTAssertTrue(store.isTaskEditorPresented)
        XCTAssertEqual(store.selectedTaskSteps.map(\.title), ["Loaded checklist"])
        XCTAssertEqual(store.selectedTask?.steps, store.selectedTaskSteps)
        XCTAssertEqual(store.selectedTask?.checklistCount, 1)
    }

    func testAuthoritativelyEmptyChecklistReplacesCachedStepsBeforeEditorOpens() async {
        let api = CrossWorkspaceTaskMockAPI()
        api.stepsOverride = []
        let store = WorkspaceStore(configuration: isolatedWorkspaceConfiguration)
        store.api = api
        store.selectedWorkspaceId = 5
        store.workspaces = [workspace(id: 5, name: "Personal")]
        var cached = task(id: 1, boardId: 1, workspaceId: 5, workspaceName: "Personal")
        cached.steps = [TaskStep(id: 10, taskId: 1, title: "Removed remotely", isComplete: false, position: 0)]
        store.tasks = [cached]

        await store.openTask(cached)

        XCTAssertTrue(store.isTaskEditorPresented)
        XCTAssertEqual(store.selectedTask?.steps, [])
        XCTAssertTrue(store.selectedTaskSteps.isEmpty)
        XCTAssertEqual(store.selectedTask?.checklistCount, 0)
    }

    func testLaterTaskOpenWinsWhenEarlierStepLoadCompletesLast() async {
        let controlledSteps = ControlledStepResponses()
        let api = CrossWorkspaceTaskMockAPI()
        api.controlledStepResponses = controlledSteps
        let store = WorkspaceStore(configuration: isolatedWorkspaceConfiguration)
        store.api = api
        store.selectedWorkspaceId = 5
        store.workspaces = [workspace(id: 5, name: "Personal")]
        store.boards = [board(id: 1, workspaceId: 5, name: "Personal Board")]
        let firstTask = task(id: 1, boardId: 1, workspaceId: 5, workspaceName: "Personal")
        let secondTask = task(id: 2, boardId: 1, workspaceId: 5, workspaceName: "Personal")
        store.tasks = [firstTask, secondTask]

        let firstOpen = Task { @MainActor in
            await store.openTask(firstTask)
        }
        await controlledSteps.waitUntilPendingCount(1)
        let secondOpen = Task { @MainActor in
            await store.openTask(secondTask)
        }
        await controlledSteps.waitUntilPendingCount(2)

        await controlledSteps.succeed(taskID: secondTask.id, title: "Second task step")
        await secondOpen.value
        await controlledSteps.succeed(taskID: firstTask.id, title: "First task step")
        await firstOpen.value

        XCTAssertTrue(store.isTaskEditorPresented)
        XCTAssertEqual(store.selectedTask?.id, secondTask.id)
        XCTAssertEqual(store.selectedTaskSteps.map(\.taskId), [secondTask.id])
        XCTAssertEqual(store.selectedTaskSteps.map(\.title), ["Second task step"])
        XCTAssertNil(store.errorMessage)
    }

    func testClosingTaskEditorInvalidatesSuspendedTaskOpen() async {
        let controlledSteps = ControlledStepResponses()
        let api = CrossWorkspaceTaskMockAPI()
        api.controlledStepResponses = controlledSteps
        let store = WorkspaceStore(configuration: isolatedWorkspaceConfiguration)
        store.api = api
        store.selectedWorkspaceId = 5
        store.workspaces = [workspace(id: 5, name: "Personal")]
        store.boards = [board(id: 1, workspaceId: 5, name: "Personal Board")]
        let pendingTask = task(id: 1, boardId: 1, workspaceId: 5, workspaceName: "Personal")
        store.tasks = [pendingTask]

        let open = Task { @MainActor in
            await store.openTask(pendingTask)
        }
        await controlledSteps.waitUntilPendingCount(1)

        store.closeTaskEditor()
        await controlledSteps.succeed(taskID: pendingTask.id, title: "Late step")
        await open.value

        XCTAssertFalse(store.isTaskEditorPresented)
        XCTAssertNil(store.selectedTask)
        XCTAssertTrue(store.selectedTaskSteps.isEmpty)
        XCTAssertNil(store.errorMessage)
    }

    func testSavingCrossWorkspaceTaskUsesEditorWorkspace() async {
        let api = CrossWorkspaceTaskMockAPI()
        let store = WorkspaceStore(configuration: isolatedWorkspaceConfiguration)
        store.api = api
        store.workspaces = [
            workspace(id: 5, name: "Personal"),
            workspace(id: 9, name: "Client")
        ]
        store.selectedWorkspaceId = 5
        store.selectedTaskWorkspaceId = 9
        store.selectedTaskWorkspaceName = "Client"
        store.selectedTaskWorkspaceData = TaskEditorWorkspaceData(
            workspaceId: 9,
            workspaceName: "Client",
            boards: [board(id: 7, workspaceId: 9, name: "Client Board")],
            columnsByBoard: [7: [column(id: 77, boardId: 7, name: "Ready")]],
            tagCatalog: [],
            taskLists: [],
            isLoading: false,
            errorMessage: nil
        )

        await store.saveTask(task(id: 42, boardId: 7, workspaceId: 9, workspaceName: "Client", boardName: "Client Board", columnName: "Ready"), steps: [])

        XCTAssertEqual(store.selectedWorkspaceId, 5)
        XCTAssertEqual(api.savedTaskWorkspaceId, 9)
        XCTAssertEqual(store.selectedTaskWorkspaceId, 9)
    }

    func testDeleteTagReturnsExistingRunResultAndUsesEditorWorkspace() async {
        let tag = TaskTag(
            id: 17,
            workspaceId: 9,
            name: "Client tag",
            normalizedName: "client tag",
            colorHex: "#0A84FF",
            createdAt: nil,
            updatedAt: nil
        )
        let api = CrossWorkspaceTaskMockAPI()
        let store = WorkspaceStore(configuration: isolatedWorkspaceConfiguration)
        store.api = api
        store.selectedWorkspaceId = 5
        store.selectedTaskWorkspaceId = 9
        store.selectedTaskWorkspaceName = "Client"

        await store.openTask(task(id: 42, boardId: 7, workspaceId: 9, workspaceName: "Client"))
        let didDelete = await store.deleteTag(tag, removeFromTasks: true)

        XCTAssertTrue(didDelete)
        XCTAssertEqual(api.deletedTagID, tag.id)
        XCTAssertEqual(api.deletedTagWorkspaceID, 9)
        XCTAssertTrue(api.deletedTagRemovedFromTasks)
    }

    func testSaveTagSuccessClearsPriorErrorAndReturnsSavedTag() async {
        let tag = TaskTag(
            id: 17,
            workspaceId: 5,
            name: "Important",
            normalizedName: "important",
            colorHex: "#0A84FF",
            createdAt: nil,
            updatedAt: nil
        )
        let store = WorkspaceStore(configuration: isolatedWorkspaceConfiguration)
        store.api = CrossWorkspaceTaskMockAPI()
        store.selectedWorkspaceId = 5
        store.errorMessage = "Previous failure."

        let savedTag = await store.saveTag(tag)

        XCTAssertEqual(savedTag, tag)
        XCTAssertNil(store.errorMessage)
    }

    func testDeleteTagReturnsFalseWhenExistingRunFails() async {
        let tag = TaskTag(
            id: 17,
            workspaceId: 9,
            name: "Client tag",
            normalizedName: "client tag",
            colorHex: "#0A84FF",
            createdAt: nil,
            updatedAt: nil
        )
        let api = CrossWorkspaceTaskMockAPI()
        api.tagDeleteError = TestError.unimplemented
        let store = WorkspaceStore(configuration: isolatedWorkspaceConfiguration)
        store.api = api
        store.selectedWorkspaceId = 5
        store.selectedTaskWorkspaceId = 9
        store.selectedTaskWorkspaceName = "Client"

        await store.openTask(task(id: 42, boardId: 7, workspaceId: 9, workspaceName: "Client"))
        let didDelete = await store.deleteTag(tag, removeFromTasks: true)

        XCTAssertFalse(didDelete)
        XCTAssertNotNil(store.editorTagCatalogViewport.errorMessage)
    }

    func testOpeningCrossWorkspaceTaskLoadsActivityWithEditorWorkspace() async {
        let api = CrossWorkspaceTaskMockAPI()
        api.activityByTaskId[42] = [
            TaskActivityEntry(
                id: 10,
                taskId: 42,
                authorUserProfileId: 7,
                authorDisplayName: "Alex",
                body: "Checked from mobile.",
                createdAt: Date(timeIntervalSince1970: 1_780_000_000),
                updatedAt: nil,
                deletedAt: nil
            )
        ]
        let store = WorkspaceStore(configuration: isolatedWorkspaceConfiguration)
        store.api = api
        store.workspaces = [
            workspace(id: 5, name: "Personal"),
            workspace(id: 9, name: "Client")
        ]
        store.selectedWorkspaceId = 5

        await store.openTask(task(id: 42, boardId: 7, workspaceId: 9, workspaceName: "Client", boardName: "Client Board", columnName: "Ready"))

        XCTAssertEqual(api.activityWorkspaceId, 9)
        XCTAssertEqual(store.selectedTaskActivityEntries.first?.body, "Checked from mobile.")
        XCTAssertEqual(store.selectedTask?.activityEntries?.first?.id, 10)
    }

    func testActualEditorActivityNavigationKeepsOnlyOnePageAndDoesNotPopulateBoardHistoryCaches() async {
        let api = CrossWorkspaceTaskMockAPI()
        api.activityByTaskId[42] = (1...150).reversed().map { id in
            TaskActivityEntry(id: id, taskId: 42, authorUserProfileId: 1, authorDisplayName: "Fixture",
                body: "Entry \(id)", createdAt: Date(timeIntervalSince1970: Double(id)), updatedAt: nil, deletedAt: nil)
        }
        let store = WorkspaceStore(configuration: isolatedWorkspaceConfiguration)
        store.api = api
        store.selectedWorkspaceId = 5
        let current = task(id: 42, boardId: 7, workspaceId: 5, workspaceName: "Personal", boardName: "Board", columnName: "Ready")
        store.tasks = [current]
        await store.openTask(current)
        XCTAssertEqual(store.selectedTaskActivityEntries.map(\.id), Array((101...150).reversed()))
        XCTAssertEqual(api.activityPageRequests.count, 1)
        XCTAssertNil(store.tasks.first?.activityEntries)
        await store.loadOlderTaskActivity()
        XCTAssertEqual(store.selectedTaskActivityEntries.map(\.id), Array((51...100).reversed()))
        await store.loadNewerTaskActivity()
        XCTAssertEqual(store.selectedTaskActivityEntries.map(\.id), Array((101...150).reversed()))
        XCTAssertEqual(api.activityPageRequests.count, 3)
        XCTAssertLessThanOrEqual(store.selectedTask?.activityEntries?.count ?? 0, 50)
        XCTAssertNil(store.tasks.first?.activityEntries)
        XCTAssertNil(store.selectedTaskActivityErrorMessage)
    }

    func testCrossEditorTagDenialRetiresOwnedMetadataWithoutDiscardingIndependentDraft() async {
        let api = CrossWorkspaceTaskMockAPI(), store = WorkspaceStore(configuration: isolatedWorkspaceConfiguration)
        store.api = api; store.selectedWorkspaceId = 5
        await store.openTask(task(id: 42, boardId: 7, workspaceId: 9, workspaceName: "Client"))
        let tag = TaskTag(id: 17, workspaceId: 9, name: "Old name", normalizedName: "OLD", colorHex: "#112233", createdAt: nil, updatedAt: nil)
        store.editorTagCatalogViewport.selectForEditing(tag)
        store.editorTagCatalogViewport.editor.updateName("Unsent rename")
        guard var draft = store.selectedTask else { return XCTFail("Missing actual task editor") }
        draft.title = "Keep unsent task title"
        api.tagLoadError = APIError.requestFailed(403, "Denied")
        let retried = await store.retryTaskEditorWorkspaceMetadata()
        XCTAssertFalse(retried)
        XCTAssertTrue(store.editorCatalogViewport.hasLostAuthority)
        XCTAssertTrue(store.editorTagCatalogViewport.hasLostAuthority)
        XCTAssertNil(store.editorCatalogViewport.boards.selected)
        XCTAssertNil(store.editorTagCatalogViewport.editor.selected)
        XCTAssertEqual(store.editorTagCatalogViewport.editor.name, "Unsent rename")
        XCTAssertEqual(draft.title, "Keep unsent task title")
        XCTAssertEqual(store.selectedTask?.id, 42)
        XCTAssertEqual(api.fullTagLoads, 0)
        store.closeTaskEditor()
    }

    func testAcknowledgedActivityPostRemainsSavedWhenTheBoundedReadFails() async {
        let api = CrossWorkspaceTaskMockAPI()
        api.activityByTaskId[42] = (1...80).reversed().map { id in
            TaskActivityEntry(id: id, taskId: 42, authorUserProfileId: 1, authorDisplayName: "Fixture",
                body: "Entry \(id)", createdAt: Date(timeIntervalSince1970: Double(id)), updatedAt: nil, deletedAt: nil)
        }
        let store = WorkspaceStore(configuration: isolatedWorkspaceConfiguration)
        store.api = api
        store.selectedWorkspaceId = 5
        store.selectedTaskWorkspaceId = 5
        store.selectedTask = task(id: 42, boardId: 7, workspaceId: 5, workspaceName: "Personal", boardName: "Board", columnName: "Ready")
        await store.loadSelectedTaskActivity()
        await store.loadOlderTaskActivity()
        api.activityPageError = APIError.requestFailed(503, "Unavailable")
        let didSave = await store.saveTaskActivity(body: "Acknowledged post")
        XCTAssertTrue(didSave)
        XCTAssertEqual(store.selectedTaskActivityEntries.map(\.body), ["Acknowledged post"])
        XCTAssertNotNil(store.selectedTaskActivityErrorMessage)
        XCTAssertEqual(api.activityByTaskId[42]?.filter { $0.body == "Acknowledged post" }.count, 1)
        XCTAssertEqual(store.selectedTaskActivityWindow?.hasNewer, false)
        XCTAssertEqual(store.selectedTaskActivityWindow?.hasOlder, true)
    }

    func testSavingTaskActivityTrimsBodyAndUsesEditorWorkspace() async {
        let api = CrossWorkspaceTaskMockAPI()
        let store = WorkspaceStore(configuration: isolatedWorkspaceConfiguration)
        store.api = api
        store.selectedWorkspaceId = 5
        store.selectedTaskWorkspaceId = 9
        store.selectedTask = task(id: 42, boardId: 7, workspaceId: 9, workspaceName: "Client", boardName: "Client Board", columnName: "Ready")

        let didSave = await store.saveTaskActivity(body: "  Posted from test.  ")

        XCTAssertTrue(didSave)
        XCTAssertEqual(api.savedActivityWorkspaceId, 9)
        XCTAssertEqual(api.savedActivityBody, "Posted from test.")
        XCTAssertEqual(store.selectedTaskActivityEntries.first?.body, "Posted from test.")
    }

    func testTaskActivityValidationRejectsEmptyAndLongBodies() async {
        let api = CrossWorkspaceTaskMockAPI()
        let store = WorkspaceStore(configuration: isolatedWorkspaceConfiguration)
        store.api = api
        store.selectedWorkspaceId = 5
        store.selectedTaskWorkspaceId = 9
        store.selectedTask = task(id: 42, boardId: 7, workspaceId: 9, workspaceName: "Client", boardName: "Client Board", columnName: "Ready")

        let emptySaved = await store.saveTaskActivity(body: "   ")
        let longSaved = await store.saveTaskActivity(body: String(repeating: "x", count: 4_001))

        XCTAssertFalse(emptySaved)
        XCTAssertFalse(longSaved)
        XCTAssertNil(api.savedActivityBody)
        XCTAssertEqual(store.selectedTaskActivityErrorMessage, "Activity updates must be 4000 characters or fewer.")
    }

    func testDeletingTaskActivityRemovesEntryUsingEditorWorkspace() async {
        let api = CrossWorkspaceTaskMockAPI()
        let entry = TaskActivityEntry(
            id: 18,
            taskId: 42,
            authorUserProfileId: 1,
            authorDisplayName: "Tester",
            body: "Remove me",
            createdAt: Date(timeIntervalSince1970: 1_780_000_000),
            updatedAt: nil,
            deletedAt: nil
        )
        let store = WorkspaceStore(configuration: isolatedWorkspaceConfiguration)
        store.api = api
        store.selectedWorkspaceId = 5
        store.selectedTaskWorkspaceId = 9
        store.selectedTask = task(id: 42, boardId: 7, workspaceId: 9, workspaceName: "Client", boardName: "Client Board", columnName: "Ready")
        store.selectedTaskActivityEntries = [entry]

        let didDelete = await store.deleteTaskActivity(entry)

        XCTAssertTrue(didDelete)
        XCTAssertEqual(api.savedActivityWorkspaceId, 9)
        XCTAssertEqual(api.deletedActivityId, 18)
        XCTAssertTrue(store.selectedTaskActivityEntries.isEmpty)
        XCTAssertTrue(store.selectedTask?.activityEntries?.isEmpty == true)
    }

    func testSavingActiveWorkspaceTaskUpdatesVisibleTaskAndBumpsRevision() async {
        let api = CrossWorkspaceTaskMockAPI()
        var original = task(id: 12, boardId: 1, workspaceId: 5, workspaceName: "Personal", boardName: "Personal Board", columnName: "Open")
        original.title = "Original title"
        api.tasksByWorkspace[5] = [original]

        let store = WorkspaceStore(configuration: isolatedWorkspaceConfiguration)
        store.api = api
        store.workspaces = [workspace(id: 5, name: "Personal")]
        store.selectedWorkspaceId = 5
        store.selectedTaskWorkspaceId = 5
        store.selectedTaskWorkspaceName = "Personal"
        store.boards = [board(id: 1, workspaceId: 5, name: "Personal Board")]
        store.columnsByBoard = [1: [column(id: 10, boardId: 1, name: "Open")]]
        store.tasks = [original]
        store.selectedTask = original

        var edited = original
        edited.title = "Updated title"
        edited.dueAt = Date(timeIntervalSince1970: 1_780_000_000)
        let revisionBeforeSave = store.taskDataRevision

        await store.saveTask(edited, steps: [])

        XCTAssertGreaterThan(store.taskDataRevision, revisionBeforeSave)
        XCTAssertEqual(store.tasks.first(where: { $0.id == original.id })?.title, "Updated title")
        XCTAssertEqual(store.tasks.first(where: { $0.id == original.id })?.dueAt, edited.dueAt)
        XCTAssertEqual(store.selectedTask?.title, "Updated title")
    }

    func testOpenSelectedTaskWorkspaceExplicitlySwitchesWorkspace() async {
        let api = CrossWorkspaceTaskMockAPI()
        let store = WorkspaceStore(configuration: isolatedWorkspaceConfiguration)
        store.api = api
        store.workspaces = [
            workspace(id: 5, name: "Personal"),
            workspace(id: 9, name: "Client")
        ]
        store.selectedWorkspaceId = 5
        store.selectedTaskWorkspaceId = 9
        store.selectedTaskWorkspaceName = "Client"
        store.selectedTask = task(id: 42, boardId: 7, workspaceId: 9, workspaceName: "Client", boardName: "Client Board", columnName: "Ready")

        await store.openSelectedTaskWorkspace()

        XCTAssertEqual(store.selectedWorkspaceId, 9)
        XCTAssertEqual(store.selectedTaskWorkspaceId, 9)
        XCTAssertEqual(store.selectedBoardId, 7)
        XCTAssertEqual(store.selectedTask?.id, 42)
    }

    func testHostedWidgetLinkUsesFreshMetadataEvenWhenSameWorkspaceTaskIsCached() async {
        let api = CrossWorkspaceTaskMockAPI()
        let store = dueTaskLinkFixture(api)
        store.tasks = [task(id: 42, boardId: 1, workspaceId: 5, workspaceName: "Personal")]
        var fresh = task(id: 42, boardId: 7, workspaceId: 5, workspaceName: "Personal")
        fresh.title = "Authoritative scalar"
        fresh.description = "  Raw description\nSecond line  "
        fresh.workspaceId = nil
        fresh.checklistCount = 1
        fresh.completedChecklistCount = 1
        api.exactTaskOverride = fresh
        api.stepsOverride = [TaskStep(id: 1, taskId: 42, title: "Saved", isComplete: true, position: 0, completedAt: nil)]

        await store.openWidgetTask(taskId: 42, workspaceId: 5)

        XCTAssertEqual(api.taskMetadataRequests, ["5:42"])
        XCTAssertTrue(api.exactTaskRequests.isEmpty)
        XCTAssertEqual(api.fullTaskLoads, 0)
        XCTAssertEqual(store.selectedTask?.title, fresh.title)
        XCTAssertEqual(store.selectedTask?.description, fresh.description)
        XCTAssertEqual(store.selectedTask?.checklistCount, 1)
        XCTAssertEqual(store.selectedTask?.completedChecklistCount, 1)
        XCTAssertEqual(store.selectedTaskWorkspaceId, 5)
        XCTAssertEqual(store.requestedAppPage, .today)
    }

    func testHeldWidgetMetadataCannotPublishAfterAPIAuthWorkspaceOrEditorReplacement() async throws {
        for failure in [false, true] {
            for change in ["api", "auth", "session", "workspace", "editor", "cancel"] {
                let api = CrossWorkspaceTaskMockAPI()
                let store = dueTaskLinkFixture(api)
                api.tasksByWorkspace[9] = [task(id: 42, boardId: 7, workspaceId: 9, workspaceName: "Client")]
                api.exactTaskError = failure ? APIError.requestFailed(503, "Old lookup unavailable") : nil
                let gate = SuspendedWorkspaceLoadGate()
                api.taskLinkMetadataGate = gate
                let opening = Task { @MainActor in await store.openWidgetTask(taskId: 42, workspaceId: 9) }
                guard await awaitWorkspaceGate(gate, completing: opening) else { return }
                switch change {
                case "api": store.api = CrossWorkspaceTaskMockAPI()
                case "auth": store.authService = MutableAuthService(isAuthenticated: true)
                case "session": try await store.authService.signIn()
                case "workspace": store.selectedWorkspaceId = 9
                case "cancel": opening.cancel()
                default:
                    api.taskLinkMetadataGate = nil
                    await store.openTask(task(id: 43, boardId: 1, workspaceId: 5, workspaceName: "Personal"))
                    store.selectedTask?.description = "New independent draft"
                }
                let currentError = store.errorMessage
                await gate.resume()
                await opening.value
                XCTAssertEqual(api.taskMetadataRequests, ["9:42"])
                XCTAssertTrue(api.exactTaskRequests.isEmpty)
                XCTAssertEqual(store.errorMessage, currentError, change)
                if change == "editor" {
                    XCTAssertEqual(store.selectedTask?.id, 43)
                    XCTAssertEqual(store.selectedTask?.description, "New independent draft")
                } else {
                    XCTAssertFalse(store.isTaskEditorPresented, change)
                }
            }
        }
    }

    func testHostedWidgetLinkDenialCannotOpenCachedTask() async {
        for status in [401, 403, 404] {
            let api = CrossWorkspaceTaskMockAPI()
            let store = dueTaskLinkFixture(api)
            store.tasks = [task(id: 42, boardId: 1, workspaceId: 5, workspaceName: "Personal")]
            api.exactTaskError = APIError.requestFailed(status, "Task is unavailable")
            await store.openWidgetTask(taskId: 42, workspaceId: 5)
            XCTAssertEqual(api.taskMetadataRequests, ["5:42"])
            XCTAssertTrue(api.exactTaskRequests.isEmpty)
            XCTAssertFalse(store.isTaskEditorPresented)
            XCTAssertNotNil(store.errorMessage)
        }
    }

    func testLocalWidgetLinkKeepsCacheAndUncachedExactTaskPathsWithoutMetadata() async {
        let api = CrossWorkspaceTaskMockAPI()
        let store = dueTaskLinkFixture(api)
        store.configuration.authMode = .localDevelopment
        store.authService = MutableAuthService()
        store.tasks = [task(id: 42, boardId: 1, workspaceId: 5, workspaceName: "Personal")]
        await store.openWidgetTask(taskId: 42, workspaceId: 5)
        XCTAssertEqual(store.selectedTask?.id, 42)
        XCTAssertTrue(api.exactTaskRequests.isEmpty)
        XCTAssertTrue(api.taskMetadataRequests.isEmpty)
        store.closeTaskEditor()
        api.tasksByWorkspace[9] = [task(id: 43, boardId: 7, workspaceId: 9, workspaceName: "Client")]
        await store.openNotificationTask(taskId: 43, workspaceId: 9)
        XCTAssertEqual(api.exactTaskRequests, ["9:43"])
        XCTAssertTrue(api.taskMetadataRequests.isEmpty)
        XCTAssertEqual(store.selectedTask?.id, 43)
    }

    private func dueTaskLinkFixture(_ api: CrossWorkspaceTaskMockAPI) -> WorkspaceStore {
        let store = hostedEditorStore(api)
        store.workspaceBootstrapState = .ready
        store.hasCompletedInitialAccessCheck = true
        return store
    }

    #if os(iOS)
    func testShellForegroundAccessFinishesWhileNotificationSetupIsSuspended() async throws {
        let api = CrossWorkspaceTaskMockAPI()
        let gate = SuspendedWorkspaceLoadGate()
        api.notificationPreferencesGate = gate
        let store = dueTaskLinkFixture(api)
        var configuration = isolatedWorkspaceConfiguration
        configuration.billing = .disabled
        let billing = BillingStore(configuration: configuration, api: api)
        let push = PushNotificationManager()
        push.configure(api: api)
        let announcements = AnnouncementStore()
        let kora = KoraPresentationCoordinator()
        let subscriptions = SubscriptionPresentationCoordinator()
        var clockReads = 0
        let refresh = WorkspaceAccessRefreshCoordinator(freshnessInterval: 0, now: {
            clockReads += 1
            return Date()
        })

        func shell(_ phase: ScenePhase) -> some View {
            AppShellView()
                .environment(WhatsNewStore())
                .environment(store).environment(billing).environment(push)
                .environment(announcements).environment(kora).environment(subscriptions)
                .environment(refresh).environment(\.scenePhase, phase)
        }

        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let host = UIHostingController(rootView: shell(.inactive))
        let window = UIWindow(windowScene: scene)
        window.rootViewController = host
        window.makeKeyAndVisible()
        defer { window.isHidden = true; window.rootViewController = nil }

        do {
            let initialDeadline = ContinuousClock.now.advanced(by: .seconds(5))
            while clockReads == 0 && ContinuousClock.now < initialDeadline {
                try await Task.sleep(for: .milliseconds(10))
            }
            XCTAssertGreaterThan(clockReads, 0, "The initial access cycle must have finished")
            let initialReads = clockReads
            host.rootView = shell(.active)
            try await gate.waitUntilEntered(before: .now.advanced(by: .seconds(5)))

            let deadline = ContinuousClock.now.advanced(by: .seconds(3))
            while (clockReads == initialReads || refresh.isRefreshing) && ContinuousClock.now < deadline {
                try await Task.sleep(for: .milliseconds(10))
            }
            XCTAssertGreaterThan(clockReads, initialReads, "The foreground access cycle must have started")
            XCTAssertFalse(refresh.isRefreshing, "A held push request must not hold the foreground access cycle")
        } catch {
            await gate.resume()
            throw error
        }
        await gate.resume()
    }
    #endif

    func testOpenNotificationTaskSelectsTodayAndOpensFetchedCrossWorkspaceTask() async {
        let api = CrossWorkspaceTaskMockAPI()
        api.tasksByWorkspace[9] = [
            task(id: 42, boardId: 7, workspaceId: 9, workspaceName: "Client", boardName: "Client Board", columnName: "Ready")
        ]
        let store = WorkspaceStore(configuration: isolatedWorkspaceConfiguration)
        store.configuration.authMode = .microsoft
        store.api = api
        store.authService = MutableAuthService(isAuthenticated: true)
        store.isSignedIn = true
        store.workspaceBootstrapState = .ready
        store.hasCompletedInitialAccessCheck = true
        store.selectedWorkspaceId = 5
        store.workspaces = [
            workspace(id: 5, name: "Personal"),
            workspace(id: 9, name: "Client")
        ]

        await store.openNotificationTask(taskId: 42, workspaceId: 9)

        XCTAssertEqual(api.taskMetadataRequests, ["9:42"])
        XCTAssertTrue(api.exactTaskRequests.isEmpty)
        XCTAssertEqual(store.requestedAppPage, .today)
        XCTAssertEqual(store.selectedWorkspaceId, 5)
        XCTAssertEqual(store.selectedTask?.id, 42)
        XCTAssertEqual(store.selectedTaskWorkspaceId, 9)
        XCTAssertEqual(api.stepsWorkspaceId, 9)
    }

    func testOpenNotificationTaskShowsFriendlyMissingTaskMessage() async {
        let api = CrossWorkspaceTaskMockAPI()
        let store = WorkspaceStore(configuration: isolatedWorkspaceConfiguration)
        store.configuration.authMode = .microsoft
        store.api = api
        store.authService = MutableAuthService(isAuthenticated: true)
        store.isSignedIn = true
        store.workspaceBootstrapState = .ready
        store.hasCompletedInitialAccessCheck = true
        store.selectedWorkspaceId = 5

        await store.openNotificationTask(taskId: 404, workspaceId: 9)

        XCTAssertEqual(store.requestedAppPage, .today)
        XCTAssertNil(store.selectedTask)
        XCTAssertEqual(store.errorMessage, "That task is no longer available.")
    }

    func testNotificationCanOpenBeforeHostedWidgetPublicationFinishes() async throws {
        let api = CrossWorkspaceTaskMockAPI()
        let writer = WorkspaceStoreRecordingWidgetWriter()
        let store = hostedEditorStore(api, widgetWriter: writer)
        let gate = DiscoveryStoreGate()
        api.widgetProfileGate = gate
        api.tasksByWorkspace[5] = [task(id: 42, boardId: 1, workspaceId: 5, workspaceName: "Personal")]

        var didValidate = false
        let validation = Task { didValidate = await store.revalidateHostedWorkspaceAccess(for: 1) }
        defer { gate.release() }
        guard await enteredDiscovery(gate) else { return }
        let deadline = ContinuousClock.now.advanced(by: .seconds(2))
        while !didValidate && ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(5))
        }
        XCTAssertTrue(didValidate, "The protected widget read must not hold foreground access")
        guard didValidate else { return }
        await validation.value
        let publication = try XCTUnwrap(store.deferredWidgetRefresh?.task)
        await store.openNotificationTask(taskId: 42, workspaceId: 5)
        XCTAssertTrue(store.isTaskEditorPresented)
        XCTAssertEqual(store.selectedTask?.id, 42)
        XCTAssertEqual(store.selectedTaskWorkspaceId, 5)

        store.writeWidgetWorkspaceAccessRequiredSnapshot()
        gate.release()
        await publication.value
        XCTAssertEqual(writer.snapshots.last?.state, .locked)
    }

    func testNotificationTapOpensExactEditorDespiteOverlappingWidgetRefresh() async {
        let api = CrossWorkspaceTaskMockAPI()
        let store = dueTaskLinkFixture(api)
        let gate = SuspendedWorkspaceLoadGate()
        api.taskLinkMetadataGate = gate
        api.tasksByWorkspace[5] = [task(id: 42, boardId: 1, workspaceId: 5, workspaceName: "Personal")]

        let opening = Task { @MainActor in await store.openNotificationTask(taskId: 42, workspaceId: 5) }
        guard await awaitWorkspaceGate(gate, completing: opening) else { return }
        await store.refreshWidgetAgendaSnapshot()
        await gate.resume()
        await opening.value

        XCTAssertEqual(store.requestedAppPage, .today)
        XCTAssertTrue(store.isTaskEditorPresented)
        XCTAssertEqual(store.selectedTask?.id, 42)
        XCTAssertEqual(store.selectedTaskWorkspaceId, 5)
        XCTAssertEqual(api.taskMetadataRequests, ["5:42"])
    }

    func testEarlierNotificationCannotOpenOverNewerPendingTap() async {
        let api = CrossWorkspaceTaskMockAPI()
        let store = dueTaskLinkFixture(api)
        api.tasksByWorkspace[5] = [42, 43].map {
            task(id: $0, boardId: 1, workspaceId: 5, workspaceName: "Personal")
        }

        let firstGate = SuspendedWorkspaceLoadGate()
        api.taskLinkMetadataGate = firstGate
        let first = Task { @MainActor in await store.openNotificationTask(taskId: 42, workspaceId: 5) }
        guard await awaitWorkspaceGate(firstGate, completing: first) else { return }

        let secondGate = SuspendedWorkspaceLoadGate()
        api.taskLinkMetadataGate = secondGate
        let second = Task { @MainActor in await store.openNotificationTask(taskId: 43, workspaceId: 5) }
        guard await awaitWorkspaceGate(secondGate, completing: second) else {
            await firstGate.resume()
            await first.value
            return
        }

        await firstGate.resume()
        await first.value
        XCTAssertFalse(store.isTaskEditorPresented)
        await secondGate.resume()
        await second.value
        XCTAssertTrue(store.isTaskEditorPresented)
        XCTAssertEqual(store.selectedTask?.id, 43)
    }

    func testRestoringAccessDoesNotReplayRevokedNotificationTap() async {
        let api = CrossWorkspaceTaskMockAPI()
        let store = dueTaskLinkFixture(api)
        let gate = SuspendedWorkspaceLoadGate()
        api.taskLinkMetadataGate = gate
        api.tasksByWorkspace[5] = [task(id: 42, boardId: 1, workspaceId: 5, workspaceName: "Personal")]

        let opening = Task { @MainActor in await store.openNotificationTask(taskId: 42, workspaceId: 5) }
        guard await awaitWorkspaceGate(gate, completing: opening) else { return }
        store.writeWidgetWorkspaceAccessRequiredSnapshot()
        store.allowWidgetAgendaContent()
        await gate.resume()
        await opening.value

        XCTAssertFalse(store.isTaskEditorPresented)
        XCTAssertNil(store.selectedTask)
    }

    func testSuspendedNotificationTaskCannotOpenAfterWorkspaceAccessIsRevoked() async {
        let gate = SuspendedWorkspaceLoadGate()
        let api = CrossWorkspaceTaskMockAPI()
        api.taskLinkMetadataGate = gate
        api.tasksByWorkspace[9] = [
            task(
                id: 42,
                boardId: 7,
                workspaceId: 9,
                workspaceName: "Client",
                boardName: "Client Board",
                columnName: "Ready"
            )
        ]
        let store = WorkspaceStore(configuration: isolatedWorkspaceConfiguration)
        store.configuration.authMode = .microsoft
        store.api = api
        store.authService = MutableAuthService(isAuthenticated: true)
        store.isSignedIn = true
        store.workspaceBootstrapState = .ready
        store.hasCompletedInitialAccessCheck = true
        store.selectedWorkspaceId = 5

        let opening = Task { @MainActor in
            await store.openNotificationTask(taskId: 42, workspaceId: 9)
        }
        guard await awaitWorkspaceGate(gate, completing: opening) else { return }

        store.applyHostedWorkspaceAccessResolutionToWidget(
            HostedWorkspaceAccessResolution(
                presentation: .billingUnavailable(message: "Try again.")
            )
        )
        await gate.resume()
        await opening.value

        XCTAssertFalse(store.isTaskEditorPresented)
        XCTAssertNil(store.selectedTask)
    }

    func testSuspendedWidgetRefreshCannotPublishTasksAfterAccessIsRevoked() async throws {
        let responses = ControlledAgendaResponses()
        let writer = WorkspaceStoreRecordingWidgetWriter()
        let api = WorkspaceAccessMockAPI(mode: .success)
        api.controlledAgendaResponses = responses
        var configuration = isolatedWorkspaceConfiguration
        configuration.authMode = .localDevelopment
        let store = WorkspaceStore(
            configuration: configuration,
            widgetSnapshotWriter: writer
        )
        store.api = api
        store.isSignedIn = true
        store.workspaceBootstrapState = .ready
        store.hasCompletedInitialAccessCheck = true
        store.showAgendaAcrossWorkspaces = true

        let refresh = Task { @MainActor in
            await store.refreshWidgetAgendaSnapshot()
        }
        await responses.waitUntilPendingCount(1)

        store.applyHostedWorkspaceAccessResolutionToWidget(
            HostedWorkspaceAccessResolution(
                presentation: .billingUnavailable(message: "Try again.")
            )
        )
        await responses.succeed(requestID: 0, tasks: [widgetTask(id: 42)])
        await refresh.value

        let snapshot = try XCTUnwrap(writer.snapshots.last)
        XCTAssertEqual(snapshot.state, .unavailable)
        XCTAssertTrue(snapshot.tasks.isEmpty)
    }

    func testOlderWidgetRefreshFailureCannotOverwriteNewerSuccess() async throws {
        let responses = ControlledAgendaResponses()
        let writer = WorkspaceStoreRecordingWidgetWriter()
        let api = WorkspaceAccessMockAPI(mode: .success)
        api.controlledAgendaResponses = responses
        var configuration = isolatedWorkspaceConfiguration
        configuration.authMode = .localDevelopment
        let store = WorkspaceStore(
            configuration: configuration,
            widgetSnapshotWriter: writer
        )
        store.api = api
        store.isSignedIn = true
        store.workspaceBootstrapState = .ready
        store.hasCompletedInitialAccessCheck = true
        store.showAgendaAcrossWorkspaces = true

        let older = Task { @MainActor in
            await store.refreshWidgetAgendaSnapshot()
        }
        await responses.waitUntilPendingCount(1)
        let newer = Task { @MainActor in
            await store.refreshWidgetAgendaSnapshot()
        }
        await responses.waitUntilPendingCount(2)

        await responses.succeed(requestID: 1, tasks: [widgetTask(id: 99)])
        await newer.value
        await responses.fail(requestID: 0)
        await older.value

        let snapshot = try XCTUnwrap(writer.snapshots.last)
        XCTAssertEqual(snapshot.state, .ready)
        XCTAssertEqual(snapshot.tasks.map(\.id), [99])
    }

    func testToggleChecklistStepUpdatesVisibleTaskAndSelectedTask() async {
        let api = CrossWorkspaceTaskMockAPI()
        var visibleTask = task(id: 42, boardId: 1, workspaceId: 5, workspaceName: "Personal")
        visibleTask.steps = [
            TaskStep(id: 7, taskId: 42, title: "Measure counter", isComplete: false, position: 0, completedAt: nil)
        ]
        visibleTask.checklistCount = 1
        visibleTask.completedChecklistCount = 0

        let store = WorkspaceStore(configuration: isolatedWorkspaceConfiguration)
        store.api = api
        store.workspaces = [workspace(id: 5, name: "Personal")]
        store.selectedWorkspaceId = 5
        store.tasks = [visibleTask]
        store.selectedTask = visibleTask
        store.selectedTaskSteps = visibleTask.steps ?? []
        let revisionBeforeToggle = store.taskDataRevision

        await store.toggleChecklistStep(visibleTask.steps![0], for: visibleTask)

        XCTAssertEqual(api.savedStepWorkspaceId, 5)
        XCTAssertTrue(store.tasks[0].steps?[0].isComplete == true)
        XCTAssertEqual(store.tasks[0].effectiveCompletedChecklistCount, 1)
        XCTAssertTrue(store.selectedTask?.steps?[0].isComplete == true)
        XCTAssertTrue(store.selectedTaskSteps[0].isComplete)
        XCTAssertGreaterThan(store.taskDataRevision, revisionBeforeToggle)
    }

    func testCancellationDoesNotShowRefreshAlert() async {
        let store = WorkspaceStore(configuration: isolatedWorkspaceConfiguration)
        store.api = WorkspaceAccessMockAPI(mode: .cancelled)

        await store.refresh()

        XCTAssertNil(store.errorMessage)
        XCTAssertFalse(store.isWorkspaceAccessLocked)
        XCTAssertFalse(store.hasCompletedInitialAccessCheck)
    }

    func testDownstreamUnauthorizedWorkspaceRefreshPreservesSessionAndShowsSafeMessage() async {
        let auth = MutableAuthService(isAuthenticated: true)
        let store = WorkspaceStore(configuration: isolatedWorkspaceConfiguration)
        store.authService = auth
        store.api = WorkspaceAccessMockAPI(mode: .unauthorized)
        store.isSignedIn = true

        await store.refresh()

        XCTAssertTrue(store.isSignedIn)
        XCTAssertTrue(auth.isAuthenticated)
        XCTAssertEqual(store.errorMessage, "Kanban could not load your account right now. Try again.")
    }

    func testSessionUnavailableWorkspaceRefreshSignsOutWithFriendlyMessage() async {
        let auth = MutableAuthService(isAuthenticated: true)
        let store = WorkspaceStore(configuration: isolatedWorkspaceConfiguration)
        store.authService = auth
        store.api = WorkspaceAccessMockAPI(mode: .sessionUnavailable)
        store.isSignedIn = true

        await store.refresh()

        XCTAssertFalse(store.isSignedIn)
        XCTAssertFalse(auth.isAuthenticated)
        XCTAssertEqual(store.errorMessage, "Your session expired. Sign in again.")
    }

    func testAccountDeletedClearsSessionWorkspaceStateAndShowsNotice() async {
        let auth = MutableAuthService(isAuthenticated: true)
        // This legacy cleanup callback predates persisted account-specific deletion receipts.
        auth.currentUser = nil
        let store = WorkspaceStore(configuration: isolatedWorkspaceConfiguration)
        store.authService = auth
        store.isSignedIn = true
        store.hasCompletedInitialAccessCheck = true
        store.workspaces = [workspace(id: 5, name: "Personal")]
        store.selectedWorkspaceId = 5
        store.boards = [board(id: 1, workspaceId: 5, name: "Board")]
        store.tasks = [task(id: 1, boardId: 1, workspaceId: 5, workspaceName: "Personal")]
        store.tagCatalog = [TaskTag(id: 1, workspaceId: 5, name: "Tag", normalizedName: "tag", colorHex: "#0A84FF", createdAt: nil, updatedAt: nil)]
        store.errorMessage = "Old error"

        await store.handleAccountDeleted(message: "Account deleted.")

        XCTAssertFalse(store.isSignedIn)
        XCTAssertFalse(auth.isAuthenticated)
        XCTAssertEqual(store.signInNoticeMessage, "Account deleted.")
        XCTAssertTrue(store.workspaces.isEmpty)
        XCTAssertTrue(store.boards.isEmpty)
        XCTAssertTrue(store.tasks.isEmpty)
        XCTAssertTrue(store.tagCatalog.isEmpty)
        XCTAssertEqual(store.selectedWorkspaceId, 0)
        XCTAssertFalse(store.hasCompletedInitialAccessCheck)
        XCTAssertNil(store.errorMessage)
    }

    func testMoveTaskAppendsUsingPositionKeyOrder() async {
        let api = CrossWorkspaceTaskMockAPI()
        let store = WorkspaceStore(configuration: isolatedWorkspaceConfiguration)
        store.api = api
        store.selectedWorkspaceId = 5
        store.boards = [board(id: 1, workspaceId: 5, name: "Personal Board")]
        store.columnsByBoard = [1: [
            column(id: 11, boardId: 1, name: "Open"),
            column(id: 12, boardId: 1, name: "Done")
        ]]
        store.tasks = [
            task(id: 1, boardId: 1, workspaceId: 5, workspaceName: "Personal", columnName: "Open", positionKey: 1_000),
            task(id: 2, boardId: 1, workspaceId: 5, workspaceName: "Personal", columnName: "Done", positionKey: 1_000),
            task(id: 3, boardId: 1, workspaceId: 5, workspaceName: "Personal", columnName: "Done", positionKey: 3_000)
        ]

        await store.moveTask(store.tasks[0], to: column(id: 12, boardId: 1, name: "Done"))

        XCTAssertEqual(api.moveRequests.first?.taskId, 1)
        XCTAssertEqual(api.moveRequests.first?.request.category, "Done")
        XCTAssertEqual(api.moveRequests.first?.request.afterTaskId, 3)
        XCTAssertNil(api.moveRequests.first?.request.beforeTaskId)
    }

    func testMoveTaskToExactPlacementUsesNeighborTaskIDs() async {
        let api = CrossWorkspaceTaskMockAPI()
        let store = WorkspaceStore(configuration: isolatedWorkspaceConfiguration)
        store.api = api
        store.selectedWorkspaceId = 5
        let doneColumn = column(id: 12, boardId: 1, name: "Done")
        store.boards = [board(id: 1, workspaceId: 5, name: "Personal Board")]
        store.columnsByBoard = [1: [doneColumn]]
        store.tasks = [
            task(id: 1, boardId: 1, workspaceId: 5, workspaceName: "Personal", columnName: "Open", positionKey: 1_000),
            task(id: 2, boardId: 1, workspaceId: 5, workspaceName: "Personal", columnName: "Done", positionKey: 1_000),
            task(id: 3, boardId: 1, workspaceId: 5, workspaceName: "Personal", columnName: "Done", positionKey: 3_000)
        ]

        await store.moveTask(
            store.tasks[0],
            placement: TaskDropPlacement(
                destinationColumn: doneColumn,
                beforeTaskId: 3,
                afterTaskId: 2
            )
        )

        XCTAssertEqual(api.moveRequests.first?.taskId, 1)
        XCTAssertEqual(api.moveRequests.first?.workspaceId, 5)
        XCTAssertEqual(api.moveRequests.first?.request.category, "Done")
        XCTAssertEqual(api.moveRequests.first?.request.beforeTaskId, 3)
        XCTAssertEqual(api.moveRequests.first?.request.afterTaskId, 2)
    }

    func testMoveTaskPreservesLoadedRelationshipsWhenMoveProjectionReturnsEmptyValues() async {
        let api = CrossWorkspaceTaskMockAPI()
        api.moveProjectionReturnsEmptyRelationships = true
        let store = WorkspaceStore(configuration: isolatedWorkspaceConfiguration)
        store.api = api
        store.selectedWorkspaceId = 5
        let doneColumn = column(id: 12, boardId: 1, name: "Done")
        store.boards = [board(id: 1, workspaceId: 5, name: "Personal Board")]
        store.columnsByBoard = [1: [
            column(id: 11, boardId: 1, name: "Open"),
            doneColumn
        ]]
        var enrichedTask = task(
            id: 1,
            boardId: 1,
            workspaceId: 5,
            workspaceName: "Personal",
            columnName: "Open",
            positionKey: 1_000
        )
        enrichedTask.steps = [
            TaskStep(id: 101, taskId: 1, title: "First step", isComplete: true, position: 0, completedAt: Date()),
            TaskStep(id: 102, taskId: 1, title: "Second step", isComplete: false, position: 1, completedAt: nil)
        ]
        enrichedTask.checklistCount = 2
        enrichedTask.completedChecklistCount = 1
        enrichedTask.activityEntries = [
            TaskActivityEntry(
                id: 201,
                taskId: 1,
                authorUserProfileId: 7,
                authorDisplayName: "Alex",
                body: "Keep this activity.",
                createdAt: Date(timeIntervalSince1970: 1_780_000_000),
                updatedAt: nil,
                deletedAt: nil
            )
        ]
        store.tasks = [enrichedTask]
        store.selectedTask = enrichedTask

        await store.moveTask(enrichedTask, to: doneColumn)

        let movedTask = store.tasks.first(where: { $0.id == enrichedTask.id })
        XCTAssertEqual(movedTask?.category, "Done")
        XCTAssertEqual(movedTask?.steps?.map(\.title), ["First step", "Second step"])
        XCTAssertEqual(movedTask?.effectiveChecklistCount, 2)
        XCTAssertEqual(movedTask?.effectiveCompletedChecklistCount, 1)
        XCTAssertEqual(movedTask?.activityEntries?.map(\.body), ["Keep this activity."])
        XCTAssertEqual(store.selectedTask?.steps?.map(\.title), ["First step", "Second step"])
        XCTAssertEqual(store.selectedTask?.effectiveChecklistCount, 2)
        XCTAssertEqual(store.selectedTask?.effectiveCompletedChecklistCount, 1)
        XCTAssertEqual(store.selectedTask?.activityEntries?.map(\.body), ["Keep this activity."])
    }

    func testMoveTaskImmediatelyAppliesOptimisticMoveBeforeReturning() {
        let api = CrossWorkspaceTaskMockAPI()
        let store = WorkspaceStore(configuration: isolatedWorkspaceConfiguration)
        store.api = api
        store.selectedWorkspaceId = 5
        let doneColumn = column(id: 12, boardId: 1, name: "Done")
        store.boards = [board(id: 1, workspaceId: 5, name: "Personal Board")]
        store.columnsByBoard = [1: [
            column(id: 11, boardId: 1, name: "Open"),
            doneColumn
        ]]
        store.tasks = [
            task(id: 1, boardId: 1, workspaceId: 5, workspaceName: "Personal", columnName: "Open", positionKey: 1_000),
            task(id: 2, boardId: 1, workspaceId: 5, workspaceName: "Personal", columnName: "Done", positionKey: 2_000)
        ]

        let moved = store.moveTaskImmediately(
            store.tasks[0],
            placement: TaskDropPlacement(
                destinationColumn: doneColumn,
                beforeTaskId: 2,
                afterTaskId: nil
            )
        )

        XCTAssertTrue(moved)
        XCTAssertEqual(store.tasks.first(where: { $0.id == 1 })?.category, "Done")
        XCTAssertEqual(store.tasks.first(where: { $0.id == 1 })?.columnName, "Done")
        XCTAssertEqual(store.optimisticOrderIndex(for: store.tasks[0]), 0)
    }

    func testMoveTaskImmediatelyKeepsOptimisticPlacementWhilePersistenceIsSuspended() async {
        let gate = SuspendedMoveGate()
        let api = CrossWorkspaceTaskMockAPI()
        api.moveGate = gate
        let store = WorkspaceStore(configuration: isolatedWorkspaceConfiguration)
        store.api = api
        store.selectedWorkspaceId = 5
        let doneColumn = column(id: 12, boardId: 1, name: "Done")
        store.boards = [board(id: 1, workspaceId: 5, name: "Personal Board")]
        store.columnsByBoard = [1: [
            column(id: 11, boardId: 1, name: "Open"),
            doneColumn
        ]]
        store.tasks = [
            task(id: 1, boardId: 1, workspaceId: 5, workspaceName: "Personal", columnName: "Open", positionKey: 1_000),
            task(id: 2, boardId: 1, workspaceId: 5, workspaceName: "Personal", columnName: "Done", positionKey: 2_000)
        ]

        let moved = store.moveTaskImmediately(
            store.tasks[0],
            placement: TaskDropPlacement(
                destinationColumn: doneColumn,
                beforeTaskId: 2,
                afterTaskId: nil
            )
        )
        await gate.waitUntilEntered()

        XCTAssertTrue(moved)
        XCTAssertEqual(store.tasks.first(where: { $0.id == 1 })?.category, "Done")
        XCTAssertEqual(store.optimisticOrderIndex(for: store.tasks[0]), 0)
        XCTAssertEqual(api.moveRequests.count, 1)

        await gate.resume()
        await Task.yield()
    }

    func testMoveFailurePreservesConcurrentTaskAndEditorFields() async {
        let controller = ControlledMoveResponses()
        let api = CrossWorkspaceTaskMockAPI()
        api.controlledMoveResponses = controller
        let store = WorkspaceStore(configuration: isolatedWorkspaceConfiguration)
        store.api = api
        store.selectedWorkspaceId = 5
        let doneColumn = column(id: 12, boardId: 1, name: "Done")
        store.boards = [board(id: 1, workspaceId: 5, name: "Personal Board")]
        store.tasks = [task(id: 1, boardId: 1, workspaceId: 5, workspaceName: "Personal", columnName: "Open", positionKey: 1_000)]
        store.selectedTask = store.tasks[0]
        let move = Task { @MainActor in
            await store.moveTask(store.tasks[0], placement: TaskDropPlacement(destinationColumn: doneColumn, beforeTaskId: nil, afterTaskId: nil))
        }
        await controller.waitUntilPendingCount(1)
        store.tasks[0].title = "Concurrent board edit"
        store.tasks[0].description = "Keep current notes"
        store.tasks[0].priority = "High"
        store.selectedTask?.title = "Independent editor state"
        store.selectedTask?.description = "Keep editor notes"
        await controller.fail(taskID: 1)
        await move.value
        XCTAssertEqual(store.tasks[0].category, "Open")
        XCTAssertEqual(store.tasks[0].columnName, "Open")
        XCTAssertEqual(store.tasks[0].title, "Concurrent board edit")
        XCTAssertEqual(store.tasks[0].description, "Keep current notes")
        XCTAssertEqual(store.tasks[0].priority, "High")
        XCTAssertEqual(store.selectedTask?.title, "Independent editor state")
        XCTAssertEqual(store.selectedTask?.description, "Keep editor notes")
    }

    func testMoveSuccessPreservesConcurrentTaskAndEditorFields() async {
        let controller = ControlledMoveResponses()
        let api = CrossWorkspaceTaskMockAPI()
        api.controlledMoveResponses = controller
        let store = WorkspaceStore(configuration: isolatedWorkspaceConfiguration)
        store.api = api
        store.selectedWorkspaceId = 5
        let doneColumn = column(id: 12, boardId: 1, name: "Done")
        store.boards = [board(id: 1, workspaceId: 5, name: "Personal Board")]
        store.tasks = [task(id: 1, boardId: 1, workspaceId: 5, workspaceName: "Personal", columnName: "Open", positionKey: 1_000)]
        store.selectedTask = store.tasks[0]
        let move = Task { @MainActor in
            await store.moveTask(store.tasks[0], placement: TaskDropPlacement(destinationColumn: doneColumn, beforeTaskId: nil, afterTaskId: nil))
        }
        await controller.waitUntilPendingCount(1)
        store.tasks[0].title = "Concurrent board edit"
        store.tasks[0].description = "Keep current notes"
        store.tasks[0].tags = "keep-tag"
        store.selectedTask?.title = "Independent editor state"
        store.selectedTask?.description = "Keep editor notes"
        await controller.succeed(taskID: 1, category: "Done")
        await move.value
        XCTAssertEqual(store.tasks[0].category, "Done")
        XCTAssertEqual(store.tasks[0].positionKey, 9_999)
        XCTAssertEqual(store.tasks[0].title, "Concurrent board edit")
        XCTAssertEqual(store.tasks[0].description, "Keep current notes")
        XCTAssertEqual(store.tasks[0].tags, "keep-tag")
        XCTAssertEqual(store.selectedTask?.category, "Done")
        XCTAssertEqual(store.selectedTask?.positionKey, 9_999)
        XCTAssertEqual(store.selectedTask?.title, "Independent editor state")
        XCTAssertEqual(store.selectedTask?.description, "Keep editor notes")
    }

    func testMoveSuccessFromPreviousAccountCannotOverwriteCollidingTaskInNewAccount() async {
        let controller = ControlledMoveResponses()
        let api = CrossWorkspaceTaskMockAPI()
        api.controlledMoveResponses = controller
        let auth = MutableAuthService(isAuthenticated: true)
        let store = WorkspaceStore(configuration: isolatedWorkspaceConfiguration)
        store.api = api
        store.authService = auth
        store.isSignedIn = true
        store.selectedWorkspaceId = 5
        let doneColumn = column(id: 12, boardId: 1, name: "Done")
        store.boards = [board(id: 1, workspaceId: 5, name: "Account A Board")]
        store.columnsByBoard = [1: [
            column(id: 11, boardId: 1, name: "Open"),
            doneColumn
        ]]
        store.tasks = [
            task(
                id: 1,
                boardId: 1,
                workspaceId: 5,
                workspaceName: "Account A",
                columnName: "Open",
                positionKey: 1_000
            )
        ]

        let previousAccountMove = Task { @MainActor in
            await store.moveTask(
                store.tasks[0],
                placement: TaskDropPlacement(
                    destinationColumn: doneColumn,
                    beforeTaskId: nil,
                    afterTaskId: nil
                )
            )
        }
        await controller.waitUntilPendingCount(1)

        await store.signOut()
        var newAccountTask = task(
            id: 1,
            boardId: 1,
            workspaceId: 5,
            workspaceName: "Account B",
            columnName: "Review",
            positionKey: 7_000
        )
        newAccountTask.title = "Account B Task"
        store.isSignedIn = true
        store.selectedWorkspaceId = 5
        store.boards = [board(id: 1, workspaceId: 5, name: "Account B Board")]
        store.columnsByBoard = [1: [column(id: 13, boardId: 1, name: "Review")]]
        store.tasks = [newAccountTask]
        store.selectedTask = newAccountTask

        await controller.succeed(taskID: 1, category: "Done")
        await previousAccountMove.value

        XCTAssertEqual(store.tasks, [newAccountTask])
        XCTAssertEqual(store.selectedTask, newAccountTask)
        XCTAssertNil(store.errorMessage)
    }

    func testMoveFailureFromPreviousAccountCannotRollbackCollidingTaskInNewAccount() async {
        let controller = ControlledMoveResponses()
        let api = CrossWorkspaceTaskMockAPI()
        api.controlledMoveResponses = controller
        let auth = MutableAuthService(isAuthenticated: true)
        let store = WorkspaceStore(configuration: isolatedWorkspaceConfiguration)
        store.api = api
        store.authService = auth
        store.isSignedIn = true
        store.selectedWorkspaceId = 5
        let doneColumn = column(id: 12, boardId: 1, name: "Done")
        store.boards = [board(id: 1, workspaceId: 5, name: "Account A Board")]
        store.columnsByBoard = [1: [
            column(id: 11, boardId: 1, name: "Open"),
            doneColumn
        ]]
        store.tasks = [
            task(
                id: 1,
                boardId: 1,
                workspaceId: 5,
                workspaceName: "Account A",
                columnName: "Open",
                positionKey: 1_000
            )
        ]

        let previousAccountMove = Task { @MainActor in
            await store.moveTask(
                store.tasks[0],
                placement: TaskDropPlacement(
                    destinationColumn: doneColumn,
                    beforeTaskId: nil,
                    afterTaskId: nil
                )
            )
        }
        await controller.waitUntilPendingCount(1)

        await store.signOut()
        var newAccountTask = task(
            id: 1,
            boardId: 1,
            workspaceId: 5,
            workspaceName: "Account B",
            columnName: "Review",
            positionKey: 7_000
        )
        newAccountTask.title = "Account B Task"
        store.isSignedIn = true
        store.selectedWorkspaceId = 5
        store.boards = [board(id: 1, workspaceId: 5, name: "Account B Board")]
        store.columnsByBoard = [1: [column(id: 13, boardId: 1, name: "Review")]]
        store.tasks = [newAccountTask]
        store.selectedTask = newAccountTask

        await controller.fail(taskID: 1)
        await previousAccountMove.value

        XCTAssertEqual(store.tasks, [newAccountTask])
        XCTAssertEqual(store.selectedTask, newAccountTask)
        XCTAssertNil(store.errorMessage)
    }

    func testOverlappingMovesBuildOnExistingOptimisticOrder() async {
        let controller = ControlledMoveResponses()
        let api = CrossWorkspaceTaskMockAPI()
        api.controlledMoveResponses = controller
        let store = WorkspaceStore(configuration: isolatedWorkspaceConfiguration)
        store.api = api
        store.selectedWorkspaceId = 5
        let openColumn = column(id: 11, boardId: 1, name: "Open")
        store.boards = [board(id: 1, workspaceId: 5, name: "Personal Board")]
        store.columnsByBoard = [1: [openColumn]]
        store.tasks = [
            task(id: 1, boardId: 1, workspaceId: 5, workspaceName: "Personal", columnName: "Open", positionKey: 1_000),
            task(id: 2, boardId: 1, workspaceId: 5, workspaceName: "Personal", columnName: "Open", positionKey: 2_000),
            task(id: 3, boardId: 1, workspaceId: 5, workspaceName: "Personal", columnName: "Open", positionKey: 3_000)
        ]

        let firstMove = Task {
            await store.moveTask(
                store.tasks.first(where: { $0.id == 3 })!,
                placement: TaskDropPlacement(
                    destinationColumn: openColumn,
                    beforeTaskId: 1,
                    afterTaskId: nil
                )
            )
        }
        await controller.waitUntilPendingCount(1)

        let secondMove = Task {
            await store.moveTask(
                store.tasks.first(where: { $0.id == 2 })!,
                placement: TaskDropPlacement(
                    destinationColumn: openColumn,
                    beforeTaskId: 1,
                    afterTaskId: 3
                )
            )
        }
        await controller.waitUntilPendingCount(2)

        XCTAssertEqual(store.optimisticOrderIndex(for: store.tasks.first(where: { $0.id == 3 })!), 0)
        XCTAssertEqual(store.optimisticOrderIndex(for: store.tasks.first(where: { $0.id == 2 })!), 1)
        XCTAssertEqual(store.optimisticOrderIndex(for: store.tasks.first(where: { $0.id == 1 })!), 2)

        await controller.succeed(taskID: 3, category: "Open")
        await firstMove.value
        await controller.succeed(taskID: 2, category: "Open")
        await secondMove.value
    }

    func testOlderMoveCompletionCannotOverwriteNewerScopeState() async {
        let controller = ControlledMoveResponses()
        let api = CrossWorkspaceTaskMockAPI()
        api.controlledMoveResponses = controller
        let store = WorkspaceStore(configuration: isolatedWorkspaceConfiguration)
        store.api = api
        store.selectedWorkspaceId = 5
        let openColumn = column(id: 11, boardId: 1, name: "Open")
        let doneColumn = column(id: 12, boardId: 1, name: "Done")
        store.boards = [board(id: 1, workspaceId: 5, name: "Personal Board")]
        store.columnsByBoard = [1: [openColumn, doneColumn]]
        store.tasks = [
            task(id: 1, boardId: 1, workspaceId: 5, workspaceName: "Personal", columnName: "Open", positionKey: 1_000),
            task(id: 2, boardId: 1, workspaceId: 5, workspaceName: "Personal", columnName: "Done", positionKey: 2_000)
        ]

        let olderMove = Task {
            await store.moveTask(
                store.tasks.first(where: { $0.id == 1 })!,
                placement: TaskDropPlacement(
                    destinationColumn: doneColumn,
                    beforeTaskId: nil,
                    afterTaskId: 2
                )
            )
        }
        await controller.waitUntilPendingCount(1)

        let newerMove = Task {
            await store.moveTask(
                store.tasks.first(where: { $0.id == 2 })!,
                placement: TaskDropPlacement(
                    destinationColumn: openColumn,
                    beforeTaskId: nil,
                    afterTaskId: nil
                )
            )
        }
        await controller.waitUntilPendingCount(2)

        await controller.succeed(
            taskID: 1,
            category: "Done",
            affectedTasks: [
                TaskOrder(id: 1, category: "Done", positionKey: 2_000),
                TaskOrder(id: 2, category: "Done", positionKey: 3_000)
            ]
        )
        await olderMove.value

        XCTAssertEqual(store.tasks.first(where: { $0.id == 1 })?.category, "Done")
        XCTAssertEqual(store.tasks.first(where: { $0.id == 2 })?.category, "Open")
        XCTAssertEqual(store.optimisticOrderIndex(for: store.tasks.first(where: { $0.id == 2 })!), 0)

        await controller.succeed(
            taskID: 2,
            category: "Open",
            affectedTasks: [
                TaskOrder(id: 2, category: "Open", positionKey: 1_000),
                TaskOrder(id: 1, category: "Done", positionKey: 1_000)
            ]
        )
        await newerMove.value
    }

    func testOlderMoveCompletionArrivingAfterNewerCompletionCannotOverwriteFinalState() async {
        let controller = ControlledMoveResponses()
        let api = CrossWorkspaceTaskMockAPI()
        api.controlledMoveResponses = controller
        let store = WorkspaceStore(configuration: isolatedWorkspaceConfiguration)
        store.api = api
        store.selectedWorkspaceId = 5
        let openColumn = column(id: 11, boardId: 1, name: "Open")
        let doneColumn = column(id: 12, boardId: 1, name: "Done")
        store.boards = [board(id: 1, workspaceId: 5, name: "Personal Board")]
        store.columnsByBoard = [1: [openColumn, doneColumn]]
        store.tasks = [
            task(id: 1, boardId: 1, workspaceId: 5, workspaceName: "Personal", columnName: "Open", positionKey: 1_000),
            task(id: 2, boardId: 1, workspaceId: 5, workspaceName: "Personal", columnName: "Done", positionKey: 2_000)
        ]

        let olderMove = Task {
            await store.moveTask(
                store.tasks.first(where: { $0.id == 1 })!,
                placement: TaskDropPlacement(
                    destinationColumn: doneColumn,
                    beforeTaskId: nil,
                    afterTaskId: 2
                )
            )
        }
        await controller.waitUntilPendingCount(1)

        let newerMove = Task {
            await store.moveTask(
                store.tasks.first(where: { $0.id == 2 })!,
                placement: TaskDropPlacement(
                    destinationColumn: openColumn,
                    beforeTaskId: nil,
                    afterTaskId: nil
                )
            )
        }
        await controller.waitUntilPendingCount(2)

        await controller.succeed(
            taskID: 2,
            category: "Open",
            affectedTasks: [
                TaskOrder(id: 2, category: "Open", positionKey: 1_000),
                TaskOrder(id: 1, category: "Done", positionKey: 1_000)
            ]
        )
        await newerMove.value

        XCTAssertEqual(store.tasks.first(where: { $0.id == 1 })?.category, "Done")
        XCTAssertEqual(store.tasks.first(where: { $0.id == 2 })?.category, "Open")

        await controller.succeed(
            taskID: 1,
            category: "Done",
            affectedTasks: [
                TaskOrder(id: 1, category: "Done", positionKey: 2_000),
                TaskOrder(id: 2, category: "Done", positionKey: 3_000)
            ]
        )
        await olderMove.value

        XCTAssertEqual(store.tasks.first(where: { $0.id == 1 })?.category, "Done")
        XCTAssertEqual(store.tasks.first(where: { $0.id == 2 })?.category, "Open")
    }

    func testOlderMoveFailureCannotRollbackNewerScopeState() async {
        let controller = ControlledMoveResponses()
        let api = CrossWorkspaceTaskMockAPI()
        api.controlledMoveResponses = controller
        let store = WorkspaceStore(configuration: isolatedWorkspaceConfiguration)
        store.api = api
        store.selectedWorkspaceId = 5
        let openColumn = column(id: 11, boardId: 1, name: "Open")
        let doneColumn = column(id: 12, boardId: 1, name: "Done")
        store.boards = [board(id: 1, workspaceId: 5, name: "Personal Board")]
        store.columnsByBoard = [1: [openColumn, doneColumn]]
        store.tasks = [
            task(id: 1, boardId: 1, workspaceId: 5, workspaceName: "Personal", columnName: "Open", positionKey: 1_000),
            task(id: 2, boardId: 1, workspaceId: 5, workspaceName: "Personal", columnName: "Done", positionKey: 2_000)
        ]

        let olderMove = Task {
            await store.moveTask(
                store.tasks.first(where: { $0.id == 1 })!,
                placement: TaskDropPlacement(
                    destinationColumn: doneColumn,
                    beforeTaskId: nil,
                    afterTaskId: 2
                )
            )
        }
        await controller.waitUntilPendingCount(1)

        let newerMove = Task {
            await store.moveTask(
                store.tasks.first(where: { $0.id == 2 })!,
                placement: TaskDropPlacement(
                    destinationColumn: openColumn,
                    beforeTaskId: nil,
                    afterTaskId: nil
                )
            )
        }
        await controller.waitUntilPendingCount(2)

        await controller.fail(taskID: 1)
        await olderMove.value

        XCTAssertEqual(store.tasks.first(where: { $0.id == 1 })?.category, "Done")
        XCTAssertEqual(store.tasks.first(where: { $0.id == 2 })?.category, "Open")
        XCTAssertEqual(store.optimisticOrderIndex(for: store.tasks.first(where: { $0.id == 2 })!), 0)
        XCTAssertNil(store.errorMessage)

        await controller.succeed(
            taskID: 2,
            category: "Open",
            affectedTasks: [
                TaskOrder(id: 2, category: "Open", positionKey: 1_000),
                TaskOrder(id: 1, category: "Done", positionKey: 1_000)
            ]
        )
        await newerMove.value
    }

    func testReorderTasksUsesMoveNeighbors() async {
        let api = CrossWorkspaceTaskMockAPI()
        let store = WorkspaceStore(configuration: isolatedWorkspaceConfiguration)
        store.api = api
        store.selectedWorkspaceId = 5
        store.tasks = [
            task(id: 1, boardId: 1, workspaceId: 5, workspaceName: "Personal", columnName: "Open", positionKey: 1_000),
            task(id: 2, boardId: 1, workspaceId: 5, workspaceName: "Personal", columnName: "Open", positionKey: 2_000),
            task(id: 3, boardId: 1, workspaceId: 5, workspaceName: "Personal", columnName: "Open", positionKey: 3_000)
        ]

        let rows = store.tasks
        let window = BoardTaskWindow { _ in BoardTaskPage(items: rows, nextCursor: nil,
            collectionVersion: "v1", totalCount: rows.count, isAnchoredWindow: false) }
        await window.refresh()
        let column = KanbanColumn(id: 9, boardId: 1, columnName: "Open", position: 0,
            maxTaskLimit: 0, width: nil, colorHex: nil, isArchive: false, isCompleted: false, isFuture: false)
        _ = await store.saveBoardTaskOrder(column: column, desiredIDs: [2, 1, 3], window: window)

        XCTAssertEqual(api.moveRequests.first?.taskId, 2)
        XCTAssertEqual(api.moveRequests.first?.request.category, "Open")
        XCTAssertNil(api.moveRequests.first?.request.afterTaskId)
        XCTAssertEqual(api.moveRequests.first?.request.beforeTaskId, 1)
        XCTAssertEqual(api.moveRequests.first?.request.collectionVersion, "v1")
        XCTAssertEqual(api.moveRequests.first?.request.effectiveColumnId, 9)
    }

    func testBoundedMovePickerUsesTheDisplayedRevisionAndServerAppend() async {
        let api = CrossWorkspaceTaskMockAPI()
        let store = WorkspaceStore(configuration: isolatedWorkspaceConfiguration)
        store.api = api
        store.selectedWorkspaceId = 5
        store.tasks = [task(id: 1, boardId: 1, workspaceId: 5,
            workspaceName: "Personal", columnName: "Open", positionKey: 1_000)]
        let destination = column(id: 12, boardId: 1, name: "Done")
        let window = movePickerWindow(columns: [destination])
        await window.refresh()

        let saved = await store.moveTask(store.tasks[0], to: destination, from: window)

        XCTAssertTrue(saved)
        XCTAssertEqual(api.moveRequests.count, 1)
        XCTAssertEqual(api.moveRequests.first?.request.collectionVersion, "displayed")
        XCTAssertEqual(api.moveRequests.first?.request.effectiveColumnId, 12)
        XCTAssertNil(api.moveRequests.first?.request.beforeTaskId)
        XCTAssertNil(api.moveRequests.first?.request.afterTaskId,
            "Appending must not require a complete destination task snapshot")
        XCTAssertEqual(store.tasks[0].category, "Done")
        XCTAssertFalse(window.canWrite, "The consumed read proof cannot authorize another selection")
    }

    func testMovePickerRejectsStaleUnavailableAndForeignSelectionsWithoutWriting() async {
        let api = CrossWorkspaceTaskMockAPI()
        let store = WorkspaceStore(configuration: isolatedWorkspaceConfiguration)
        store.api = api
        store.selectedWorkspaceId = 5
        store.tasks = [task(id: 1, boardId: 1, workspaceId: 5,
            workspaceName: "Personal", columnName: "Open", positionKey: 1_000)]
        let destination = column(id: 12, boardId: 1, name: "Done")
        let window = movePickerWindow(columns: [destination])
        let unloaded = await store.moveTask(store.tasks[0], to: destination, from: window)
        XCTAssertFalse(unloaded)
        await window.refresh()
        let foreign = await store.moveTask(store.tasks[0],
            to: column(id: 13, boardId: 1, name: "Review"), from: window)
        XCTAssertFalse(foreign)
        let renamed = await store.moveTask(store.tasks[0],
            to: column(id: 12, boardId: 1, name: "Renamed"), from: window)
        XCTAssertFalse(renamed)
        window.requireRefresh()
        let stale = await store.moveTask(store.tasks[0], to: destination, from: window)
        XCTAssertFalse(stale)
        await window.refresh()
        store.selectedWorkspaceId = 9
        let switched = await store.moveTask(store.tasks[0], to: destination, from: window)
        XCTAssertFalse(switched)
        store.selectedWorkspaceId = 5
        window.close()
        let closed = await store.moveTask(store.tasks[0], to: destination, from: window)
        XCTAssertFalse(closed)
        XCTAssertTrue(api.moveRequests.isEmpty)
        XCTAssertEqual(store.tasks[0].category, "Open")
    }

    func testFailedPickerMoveKeepsTheSourceAndRequiresReadRecoveryWithoutReplay() async {
        let api = CrossWorkspaceTaskMockAPI()
        let controller = ControlledMoveResponses()
        api.controlledMoveResponses = controller
        let store = WorkspaceStore(configuration: isolatedWorkspaceConfiguration)
        store.api = api
        store.selectedWorkspaceId = 5
        store.tasks = [task(id: 1, boardId: 1, workspaceId: 5,
            workspaceName: "Personal", columnName: "Open", positionKey: 1_000)]
        let destination = column(id: 12, boardId: 1, name: "Done")
        let window = movePickerWindow(columns: [destination])
        await window.refresh()
        let operation = Task { await store.moveTask(store.tasks[0], to: destination, from: window) }
        await controller.waitUntilPendingCount(1)
        XCTAssertEqual(store.tasks[0].category, "Done", "Accepted selection remains local-first")
        await controller.fail(taskID: 1)
        let saved = await operation.value
        XCTAssertFalse(saved)
        XCTAssertEqual(store.tasks[0].category, "Open")
        XCTAssertFalse(window.canWrite)
        XCTAssertEqual(api.moveRequests.count, 1)
        let repeated = await store.moveTask(store.tasks[0], to: destination, from: window)
        XCTAssertFalse(repeated)
        XCTAssertEqual(api.moveRequests.count, 1)
    }

    func testAcknowledgedPickerMoveRemainsSavedAfterAccountChangesWithoutPublishing() async {
        let controller = ControlledMoveResponses()
        let api = CrossWorkspaceTaskMockAPI()
        api.controlledMoveResponses = controller
        let store = WorkspaceStore(configuration: isolatedWorkspaceConfiguration)
        store.api = api
        store.authService = MutableAuthService(isAuthenticated: true)
        store.isSignedIn = true
        store.selectedWorkspaceId = 5
        store.tasks = [task(id: 1, boardId: 1, workspaceId: 5,
            workspaceName: "Account A", columnName: "Open", positionKey: 1_000)]
        // Hosted move admission authorizes the exact scalar even when the board cache contains it.
        api.tasksByWorkspace[5] = store.tasks
        let destination = column(id: 12, boardId: 1, name: "Done")
        let window = movePickerWindow(columns: [destination])
        await window.refresh()
        let operation = Task { await store.moveTask(store.tasks[0], to: destination, from: window) }
        do {
            try await controller.waitUntilPendingCount(1, before: ContinuousClock.now.advanced(by: .seconds(5)))
        } catch {
            XCTFail("Acknowledged move fixture did not dispatch its owned request.")
            operation.cancel()
            await controller.cancelPending()
            _ = await operation.value
            return
        }
        await store.signOut()
        let replacement = task(id: 1, boardId: 1, workspaceId: 5,
            workspaceName: "Account B", columnName: "Review", positionKey: 2_000)
        store.tasks = [replacement]
        store.selectedWorkspaceId = 5

        await controller.succeed(taskID: 1, category: "Done")
        let saved = await operation.value

        XCTAssertTrue(saved, "Acknowledgement cannot become a retryable write failure")
        XCTAssertEqual(api.moveRequests.count, 1)
        XCTAssertEqual(store.tasks, [replacement])
        XCTAssertNil(store.errorMessage)
        XCTAssertFalse(window.canWrite)
    }

    func testHostedMovePickerReadsOffCacheScalarWithoutBuildingACompleteGraph() async {
        let api = CrossWorkspaceTaskMockAPI()
        let store = hostedEditorStore(api)
        let source = task(id: 42, boardId: 1, workspaceId: 5,
            workspaceName: "Personal", columnName: "Open")
        api.exactTaskOverride = source
        let destination = column(id: 12, boardId: 1, name: "Done")
        let window = movePickerWindow(columns: [destination])
        await window.refresh()
        XCTAssertTrue(store.tasks.isEmpty)
        XCTAssertNil(store.selectedTask)
        let saved = await store.moveTask(source, to: destination, from: window)
        XCTAssertTrue(saved)
        XCTAssertEqual(api.taskMetadataRequests, ["5:42"])
        XCTAssertEqual(api.fullTaskLoads, 0)
        XCTAssertEqual(api.moveRequests.count, 1)
        XCTAssertEqual(api.moveRequests.first?.request.collectionVersion, "displayed")
        XCTAssertEqual(api.moveRequests.first?.request.effectiveColumnId, 12)
        XCTAssertNil(api.moveRequests.first?.request.beforeTaskId)
        XCTAssertNil(api.moveRequests.first?.request.afterTaskId)
        XCTAssertFalse(window.canWrite)
    }

    func testHostedMovePickerHeldScalarRetiresBeforeDispatchOnOwnerOrColumnReplacement() async throws {
        for replacement in 0..<5 {
            let api = CrossWorkspaceTaskMockAPI()
            let store = hostedEditorStore(api)
            let source = task(id: 42, boardId: 1, workspaceId: 5,
                workspaceName: "Personal", columnName: "Open")
            api.exactTaskOverride = source
            let gate = StepStoreReadGate()
            api.taskMetadataGate = gate
            let destination = column(id: 12, boardId: 1, name: "Done")
            let window = movePickerWindow(columns: [destination])
            await window.refresh()
            let operation = Task { await store.moveTask(source, to: destination, from: window) }
            do { try await gate.waitUntilEntered() }
            catch {
                await gate.resume()
                _ = await operation.value
                throw error
            }
            XCTAssertTrue(store.tasks.isEmpty, "Scalar admission must not populate the graph")
            switch replacement {
            case 0: store.api = CrossWorkspaceTaskMockAPI()
            case 1: store.authService = MutableAuthService(isAuthenticated: true)
            case 2: store.selectedWorkspaceId = 9
            case 3: window.requireRefresh()
            default: window.close()
            }
            await gate.resume()
            let saved = await operation.value
            XCTAssertFalse(saved)
            XCTAssertTrue(api.moveRequests.isEmpty)
            XCTAssertTrue(store.tasks.isEmpty)
        }
    }

    func testHostedMovePickerRejectsDeniedMissingAndMismatchedScalarWithoutMutation() async {
        for failure in 0..<8 {
            let api = CrossWorkspaceTaskMockAPI()
            let store = hostedEditorStore(api)
            let source = task(id: 42, boardId: 1, workspaceId: 5,
                workspaceName: "Personal", columnName: "Open")
            var scalar = source
            if failure < 5 {
                api.exactTaskError = APIError.requestFailed([401, 402, 403, 404, 503][failure], "Unavailable")
            }
            if failure == 5 { scalar.id = 43 }
            if failure == 6 { scalar.boardId = 2 }
            if failure == 7 { scalar.workspaceId = 9 }
            api.exactTaskOverride = scalar
            let destination = column(id: 12, boardId: 1, name: "Done")
            let window = movePickerWindow(columns: [destination])
            await window.refresh()
            let saved = await store.moveTask(source, to: destination, from: window)
            XCTAssertFalse(saved)
            XCTAssertTrue(api.moveRequests.isEmpty)
            XCTAssertTrue(store.tasks.isEmpty)
            XCTAssertFalse(window.canWrite)
            if failure < 3 {
                XCTAssertTrue(window.items.isEmpty, "Denied metadata must retire protected choices")
                XCTAssertNil(window.collectionVersion)
            } else {
                XCTAssertEqual(window.items.map(\.id), [12])
                XCTAssertEqual(window.collectionVersion, "displayed")
            }
            await window.refresh()
            XCTAssertTrue(window.canWrite, "A denied window is recoverable, not permanently closed")
            XCTAssertEqual(window.items.map(\.id), [12])
            XCTAssertEqual(window.collectionVersion, "displayed")
        }
    }

    func testHostedMovePickerPreservesFinishedAndArchivedTaskAdmission() async {
        for archived in [false, true] {
            let api = CrossWorkspaceTaskMockAPI()
            let store = hostedEditorStore(api)
            var source = task(id: 42, boardId: 1, workspaceId: 5,
                workspaceName: "Personal", columnName: "Open")
            source.finishedAt = Date(timeIntervalSince1970: 1_750_000_000)
            source.isArchived = archived
            api.exactTaskOverride = source
            let destination = column(id: 12, boardId: 1, name: "Done")
            let window = movePickerWindow(columns: [destination])
            await window.refresh()

            let saved = await store.moveTask(source, to: destination, from: window)

            XCTAssertTrue(saved, "Task lifecycle acceptance remains server-authoritative")
            XCTAssertEqual(api.taskMetadataRequests, ["5:42"])
            XCTAssertEqual(api.moveRequests.count, 1)
            XCTAssertEqual(api.fullTaskLoads, 0)
        }
    }

    func testHostedMovePickerHeldPostFailureUsesRecoverableColumnAuthorityPolicy() async throws {
        for status in [401, 402, 403, 404, 503] {
            let api = CrossWorkspaceTaskMockAPI()
            let store = hostedEditorStore(api)
            let source = task(id: 42, boardId: 1, workspaceId: 5,
                workspaceName: "Personal", columnName: "Open")
            api.exactTaskOverride = source
            let gate = StepStoreReadGate()
            api.pickerMoveGate = gate
            api.pickerMoveError = APIError.requestFailed(status, "Unavailable")
            let destination = column(id: 12, boardId: 1, name: "Done")
            let window = movePickerWindow(columns: [destination])
            await window.refresh()
            let operation = Task { await store.moveTask(source, to: destination, from: window) }
            do { try await gate.waitUntilEntered() }
            catch {
                await gate.resume()
                _ = await operation.value
                throw error
            }
            XCTAssertEqual(api.moveRequests.count, 1)
            await gate.resume()
            let saved = await operation.value

            XCTAssertFalse(saved)
            XCTAssertFalse(window.canWrite)
            XCTAssertTrue(window.needsRefresh)
            if status < 404 {
                XCTAssertTrue(window.items.isEmpty)
                XCTAssertNil(window.collectionVersion)
            } else {
                XCTAssertEqual(window.items.map(\.id), [12])
                XCTAssertEqual(window.collectionVersion, "displayed")
            }
            var projected = source
            projected.category = destination.columnName
            XCTAssertNil(store.optimisticOrderIndex(for: projected))
            await window.refresh()
            XCTAssertTrue(window.canWrite)
            XCTAssertEqual(window.items.map(\.id), [12])
            XCTAssertEqual(window.collectionVersion, "displayed")
            XCTAssertEqual(api.moveRequests.count, 1, "Read recovery cannot replay a failed move")
        }
    }

    func testHostedMovePickerKeepsAcknowledgementAcrossApiReplacementWithoutReplay() async throws {
        let api = CrossWorkspaceTaskMockAPI()
        let store = hostedEditorStore(api)
        let source = task(id: 42, boardId: 1, workspaceId: 5,
            workspaceName: "Personal", columnName: "Open")
        api.exactTaskOverride = source
        let gate = StepStoreReadGate()
        api.pickerMoveGate = gate
        let destination = column(id: 12, boardId: 1, name: "Done")
        let window = movePickerWindow(columns: [destination])
        await window.refresh()
        let operation = Task { await store.moveTask(source, to: destination, from: window) }
        do { try await gate.waitUntilEntered() }
        catch {
            await gate.resume()
            _ = await operation.value
            throw error
        }
        var projected = source
        projected.category = destination.columnName
        XCTAssertEqual(store.optimisticOrderIndex(for: projected), 0)
        store.api = CrossWorkspaceTaskMockAPI()
        await gate.resume()
        let saved = await operation.value
        XCTAssertTrue(saved)
        XCTAssertTrue(store.tasks.isEmpty)
        XCTAssertEqual(api.moveRequests.count, 1)
        XCTAssertNil(store.optimisticOrderIndex(for: projected), "Old guarded ACK retires its own move marker")
        let repeated = await store.moveTask(source, to: destination, from: window)
        XCTAssertFalse(repeated)
        XCTAssertEqual(api.moveRequests.count, 1)
    }

    func testHostedMovePickerOldAcknowledgementDoesNotRetireNewerMoveMarkers() async throws {
        let oldAPI = CrossWorkspaceTaskMockAPI()
        let store = hostedEditorStore(oldAPI)
        let source = task(id: 42, boardId: 1, workspaceId: 5,
            workspaceName: "Personal", columnName: "Open")
        store.selectedTask = source
        oldAPI.exactTaskOverride = source
        let oldGate = StepStoreReadGate()
        oldAPI.pickerMoveGate = oldGate
        let oldDestination = column(id: 12, boardId: 1, name: "Done")
        let oldWindow = movePickerWindow(columns: [oldDestination])
        await oldWindow.refresh()
        let oldMove = Task { await store.moveTask(source, to: oldDestination, from: oldWindow) }
        do { try await oldGate.waitUntilEntered() }
        catch {
            await oldGate.resume()
            _ = await oldMove.value
            throw error
        }

        let newAPI = CrossWorkspaceTaskMockAPI()
        newAPI.exactTaskOverride = source
        let newGate = StepStoreReadGate()
        newAPI.pickerMoveGate = newGate
        store.api = newAPI
        let newDestination = column(id: 13, boardId: 1, name: "Review")
        let newWindow = movePickerWindow(columns: [newDestination])
        await newWindow.refresh()
        let newMove = Task { await store.moveTask(source, to: newDestination, from: newWindow) }
        do { try await newGate.waitUntilEntered() }
        catch {
            await oldGate.resume()
            await newGate.resume()
            _ = await oldMove.value
            _ = await newMove.value
            throw error
        }
        var projected = source
        projected.category = newDestination.columnName
        XCTAssertEqual(store.optimisticOrderIndex(for: projected), 0)

        await oldGate.resume()
        let oldSaved = await oldMove.value
        XCTAssertTrue(oldSaved)
        XCTAssertEqual(store.optimisticOrderIndex(for: projected), 0, "Old ACK cannot retire the new transaction")
        XCTAssertTrue(store.tasks.isEmpty, "Old ACK cannot publish in the new API owner")

        await newGate.resume()
        let newSaved = await newMove.value
        XCTAssertTrue(newSaved)
        XCTAssertNil(store.optimisticOrderIndex(for: projected))
        XCTAssertEqual(oldAPI.moveRequests.count, 1)
        XCTAssertEqual(newAPI.moveRequests.count, 1)
        XCTAssertEqual(store.selectedTask?.category, "Review")
        XCTAssertTrue(store.tasks.isEmpty, "The current ACK updates the independent scalar without growing the hosted graph")
    }

    private func movePickerWindow(columns: [KanbanColumn]) -> ConfiguredColumnWindow {
        ConfiguredColumnWindow(read: { _ in
            ConfiguredColumnPage(items: columns, nextCursor: nil,
                collectionVersion: "displayed", totalCount: columns.count, isAnchoredWindow: false)
        }, mutate: { _, _ in
            XCTFail("A move picker must not mutate the configured-column catalog")
            throw CancellationError()
        })
    }

    func testArchiveCurrentWorkspaceKeepsActiveAndManagementCatalogsSeparate() async throws {
        let api = WorkspaceAccessMockAPI(mode: .success)
        let personal = workspace(id: 5, name: "Personal")
        let client = workspace(id: 9, name: "Client")
        api.activeWorkspaces = [personal, client]
        api.catalogWorkspaces = [personal, client]
        let store = WorkspaceStore(configuration: isolatedWorkspaceConfiguration)
        store.api = api
        store.workspaces = [personal, client]
        store.workspaceCatalog = [personal, client]
        store.selectedWorkspaceId = personal.id

        try await store.archiveWorkspace(personal)

        XCTAssertEqual(api.archivedWorkspaceIDs, [personal.id])
        XCTAssertEqual(store.workspaces.map(\.id), [client.id])
        XCTAssertEqual(store.selectedWorkspaceId, client.id)
        XCTAssertNil(store.workspaces.first(where: { $0.archivedAt != nil }))
        XCTAssertNotNil(store.workspaceCatalog.first(where: { $0.id == personal.id })?.archivedAt)
        XCTAssertEqual(store.workspaceLifecycleRevision, 1)
    }

    func testRestoreWorkspaceDoesNotChangeCurrentWorkspace() async throws {
        let api = WorkspaceAccessMockAPI(mode: .success)
        let client = workspace(id: 9, name: "Client")
        var archived = workspace(id: 5, name: "Personal")
        archived.archivedAt = Date(timeIntervalSince1970: 1_750_000_000)
        api.activeWorkspaces = [client]
        api.catalogWorkspaces = [client, archived]
        let store = WorkspaceStore(configuration: isolatedWorkspaceConfiguration)
        store.api = api
        store.workspaces = [client]
        store.workspaceCatalog = [client, archived]
        store.selectedWorkspaceId = client.id

        try await store.restoreWorkspace(archived)

        XCTAssertEqual(api.restoredWorkspaceIDs, [archived.id])
        XCTAssertEqual(store.selectedWorkspaceId, client.id)
        XCTAssertEqual(Set(store.workspaces.map(\.id)), Set([client.id, archived.id]))
        XCTAssertNil(store.workspaceCatalog.first(where: { $0.id == archived.id })?.archivedAt)
    }

    func testRestoreWorkspaceBillingOutageLocksHostedWorkspaceWithoutOpeningALimitPath() async {
        let api = WorkspaceAccessMockAPI(mode: .success)
        var archived = workspace(id: 5, name: "Personal")
        archived.archivedAt = Date(timeIntervalSince1970: 1_750_000_000)
        api.restoreError = .requestFailed(
            402,
            "Internal billing detail.",
            traceId: WorkspaceAccessMockAPI.billingUnavailableIssue.traceId,
            rawBody: """
            {
              "code": "billing_service_unavailable",
              "feature": "max_workspaces",
              "billingState": "unavailable"
            }
            """
        )
        let store = WorkspaceStore(configuration: isolatedWorkspaceConfiguration)
        store.api = api

        do {
            try await store.restoreWorkspace(archived)
            XCTFail("Expected Billing outage")
        } catch {
            XCTAssertEqual(
                store.workspaceAccessState,
                .billingUnavailable(WorkspaceAccessMockAPI.billingUnavailableIssue)
            )
        }
    }

    func testLifecycleReconciliationCannotOverrideASelectionMadeWhileItLoads() async throws {
        let gate = SuspendedWorkspaceLoadGate()
        let api = WorkspaceAccessMockAPI(mode: .success)
        let personal = workspace(id: 5, name: "Personal")
        let client = workspace(id: 9, name: "Client")
        var archived = workspace(id: 12, name: "Archive")
        archived.archivedAt = Date(timeIntervalSince1970: 1_750_000_000)
        api.activeWorkspaces = [personal, client]
        api.catalogWorkspaces = [personal, client, archived]
        api.workspaceLoadGate = gate
        let store = WorkspaceStore(configuration: isolatedWorkspaceConfiguration)
        store.api = api
        store.workspaces = [personal, client]
        store.workspaceCatalog = [personal, client, archived]
        store.selectedWorkspaceId = personal.id

        let restore = Task { @MainActor in
            try await store.restoreWorkspace(archived)
        }
        await gate.waitUntilEntered()

        api.workspaceLoadGate = nil
        await store.selectWorkspace(client)
        await gate.resume()
        try await restore.value

        XCTAssertEqual(store.selectedWorkspaceId, client.id)
        XCTAssertEqual(store.selectedWorkspace?.id, client.id)
    }

    func testPermanentDeleteRemovesArchivedWorkspaceFromManagementCatalog() async throws {
        let api = WorkspaceAccessMockAPI(mode: .success)
        let client = workspace(id: 9, name: "Client")
        var archived = workspace(id: 5, name: "Personal")
        archived.archivedAt = Date(timeIntervalSince1970: 1_750_000_000)
        api.activeWorkspaces = [client]
        api.catalogWorkspaces = [client, archived]
        let store = WorkspaceStore(configuration: isolatedWorkspaceConfiguration)
        store.api = api
        store.workspaces = [client]
        store.workspaceCatalog = [client, archived]
        store.selectedWorkspaceId = client.id

        try await store.deleteWorkspacePermanently(archived)

        XCTAssertEqual(api.deletedWorkspaceIDs, [archived.id])
        XCTAssertEqual(store.workspaceCatalog.map(\.id), [client.id])
        XCTAssertEqual(store.selectedWorkspaceId, client.id)
    }

    func testWorkspaceExportDownloadsSignedURLWithoutAuthorizationHeader() async throws {
        let exportID = UUID(uuidString: "13A4EED5-D75A-4DB1-85A4-8CC513A30DB7")!
        let api = WorkspaceAccessMockAPI(mode: .success)
        api.createdExportJob = workspaceExportJob(id: exportID, status: "queued")
        api.polledExportJobs = [workspaceExportJob(id: exportID, status: "completed")]
        api.exportDownloadLink = WorkspaceExportDownloadLink(
            url: URL(string: "https://storage.example.test/export.zip?sig=signed")!,
            expiresAt: Date().addingTimeInterval(900),
            fileName: "Client/Workspace:Backup"
        )
        WorkspaceExportURLProtocolMock.requestHandler = { request in
            XCTAssertEqual(request.url?.host, "storage.example.test")
            XCTAssertNil(request.value(forHTTPHeaderField: "Authorization"))
            let response = HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: ["Content-Type": "application/zip"])!
            return (response, Data("zip-content".utf8))
        }
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [WorkspaceExportURLProtocolMock.self]
        let coordinator = WorkspaceExportCoordinator(
            downloader: WorkspaceExportDownloadClient(session: URLSession(configuration: configuration))
        )

        coordinator.start(workspace: workspace(id: 5, name: "Client"), api: api)
        let timeout = ContinuousClock.now + .seconds(3)
        while coordinator.progress.isWorking, ContinuousClock.now < timeout {
            try await Task.sleep(for: .milliseconds(50))
        }

        XCTAssertEqual(coordinator.progress, .ready)
        let package = try XCTUnwrap(coordinator.package)
        XCTAssertEqual(package.fileName, "Client-Workspace-Backup.zip")
        XCTAssertTrue(FileManager.default.fileExists(atPath: package.fileURL.path))
        coordinator.reset()
    }
}

private final class MutableAuthService: AuthService, @unchecked Sendable {
    var authenticated: Bool
    var allowConfirmedCleanup = false
    func clearConfirmedDeletedSession(accountID: Int) throws {
        guard allowConfirmedCleanup, currentUser?.id == accountID else { throw AccountDeletionClientError.secureStorage }
        authenticated = false
        currentUser = nil
        sessionGeneration &+= 1
    }
    var signInWithMicrosoftError: Error?
    var signInWithAppleError: Error?
    var restoreStoredSessionError: Error?
    var restoreStoredSessionResult: Bool?
    var restoreGate: SuspendedWorkspaceLoadGate?
    var currentUser: KanbanAuthUser?
    private(set) var restoreStoredSessionCallCount = 0
    private(set) var signOutCount = 0
    private(set) var sessionGeneration: UInt64 = 0

    init(isAuthenticated: Bool = false) {
        authenticated = isAuthenticated
        currentUser = isAuthenticated ? Self.fixtureUser() : nil
    }

    var isAuthenticated: Bool { authenticated }
    var accountName: String { "tester@kanbantasker.dev" }

    func signIn() async throws {
        establishSession()
    }

    func signInWithMicrosoft() async throws {
        if let signInWithMicrosoftError {
            throw signInWithMicrosoftError
        }
        establishSession()
    }

    func signInWithApple() async throws {
        if let signInWithAppleError {
            throw signInWithAppleError
        }
        establishSession()
    }

    func restoreStoredSession() async throws -> Bool {
        restoreStoredSessionCallCount += 1
        let generation = sessionGeneration
        let result = restoreStoredSessionResult ?? authenticated
        if let restoreGate {
            await restoreGate.wait()
        }
        if let restoreStoredSessionError {
            throw restoreStoredSessionError
        }
        guard sessionGeneration == generation else { throw CancellationError() }
        if result {
            authenticated = true
            if currentUser == nil { currentUser = Self.fixtureUser() }
        }
        return result
    }

    func signOut() async {
        signOutCount += 1
        authenticated = false
        currentUser = nil
        sessionGeneration &+= 1
    }

    private func establishSession() {
        authenticated = true
        currentUser = Self.fixtureUser()
        sessionGeneration &+= 1
    }

    private static func fixtureUser() -> KanbanAuthUser {
        KanbanAuthUser(id: 42, displayName: "Fixture", email: "fixture@example.test",
            billingEmail: nil, billingDisplayName: nil, billingEmailUpdatedAt: nil, identities: [])
    }

    func authenticationHeaders() async throws -> [String: String] {
        ["Authorization": "Bearer test"]
    }
}

private final class WorkspaceAccessMockAPI: KanbanAPIProviding, @unchecked Sendable {
    var regionalAvailability = AiAvailability(available: true, reason: nil, policyVersion: "synthetic-test")
    var regionalAvailabilityGate: SuspendedWorkspaceLoadGate?

    func getAiAvailability() async throws -> AiAvailability {
        let snapshot = regionalAvailability
        if let regionalAvailabilityGate { await regionalAvailabilityGate.wait() }
        return snapshot
    }

    enum Mode {
        case success
        case workspaceAccessRequired
        case workspaceAccessUnavailable
        case serverError
        case cancelled
        case unauthorized
        case sessionUnavailable
    }

    static let billingUnavailableIssue = BillingAvailabilityIssue(
        message: "Billing status is temporarily unavailable. Try again shortly.",
        statusCode: 402,
        code: "billing_service_unavailable",
        traceId: "workspace-billing-trace"
    )

    var mode: Mode
    var quoteDelayNanoseconds: UInt64 = 0
    var quoteCallCount = 0
    var aiContextCallCount = 0
    var aiContextResponse: AiWorkspaceContext?
    var aiContextError: Error?
    var aiContextGate: SuspendedWorkspaceLoadGate?
    var aiContextScopes: [(Int, Int?)] = []
    var quotedRequests: [AiChatRequest] = []
    var sentRequests: [SendAiConversationMessageRequest] = []
    var chatCallCount = 0
    var getConversationsCallCount = 0
    var createConversationCallCount = 0
    var getConversationCallCount = 0
    private(set) var conversationSummaryReadCount = 0
    var sendConversationMessageCallCount = 0
    var conversationSummaries: [AiConversationSummary] = []
    var conversationDetail: AiConversationDetail?
    var conversationResponseActions: [AiConversationAction] = []
    var conversationListGate: SuspendedWorkspaceLoadGate?
    var conversationMessageGate: SuspendedWorkspaceLoadGate?
    var conversationMessageError: Error?
    var conversationPageRequests: [AiHistoryPageRequest] = []
    var messagePageRequests: [(Int64, AiHistoryPageRequest)] = []
    var quoteContextRequests: [Int64] = []
    var exchangeStatusRequests: [(Int, Int64, String)] = []
    var exchangeStatusResponse: AiConversationExchangeStatus?
    private var acceptedExchange: AiConversationExchangeResult?
    var executeActionGate: SuspendedWorkspaceLoadGate?
    var quoteGate: SuspendedWorkspaceLoadGate?
    var billingUsageSummaryGate: SuspendedWorkspaceLoadGate?
    var billingUsageSummaryResponse: BillingUsageSummary?
    var billingUsageSummaryError: Error?
    private(set) var billingUsageSummaryCallCount = 0
    var executeActionCallCount = 0
    var activeWorkspaces: [Workspace]?
    var catalogWorkspaces: [Workspace]?
    var archivedWorkspaceIDs: [Int] = []
    var restoredWorkspaceIDs: [Int] = []
    var restoreError: APIError?
    var controlledAgendaResponses: ControlledAgendaResponses?
    var listToggleResponse: TaskListItem?
    var listToggleError: Error?
    var listItemResponse: [TaskListItem] = []
    var listToggleCalls = 0, listItemReads = 0
    var taskRemovalError: Error?
    var archiveTaskCalls = 0, deleteTaskCalls = 0, boardReads = 0
    var deletedWorkspaceIDs: [Int] = []
    var createdExportJob: WorkspaceExportJob?
    var polledExportJobs: [WorkspaceExportJob] = []
    var exportDownloadLink: WorkspaceExportDownloadLink?
    var canceledExportIDs: [UUID] = []
    var workspaceLoadGate: SuspendedWorkspaceLoadGate?
    private(set) var getWorkspacesCallCount = 0
    private(set) var workspaceSelectionReadCount = 0
    private(set) var workspaceCatalogReadCount = 0
    private(set) var workspacePointReadCount = 0

    init(mode: Mode) {
        self.mode = mode
    }

    func getWorkspaces() async throws -> [Workspace] {
        getWorkspacesCallCount += 1
        return try await readWorkspaceRows()
    }

    private func readWorkspaceRows() async throws -> [Workspace] {
        let gatedWorkspaces = activeWorkspaces
        if let workspaceLoadGate {
            self.workspaceLoadGate = nil
            await workspaceLoadGate.wait()
        }
        if let gatedWorkspaces {
            return gatedWorkspaces
        }
        switch mode {
        case .success:
            return [
                Workspace(
                    id: 5,
                    name: "Personal",
                    description: "",
                    slug: "personal",
                    role: "Owner",
                    createdAt: nil,
                    archivedAt: nil,
                    boardCount: 0,
                    listCount: 0
                )
            ]
        case .workspaceAccessRequired:
            throw APIError.requestFailed(
                402,
                "Subscribe to continue.",
                rawBody: #"{"code":"workspace_access","error":"Subscribe to continue."}"#,
                path: "api/v1/workspaces"
            )
        case .workspaceAccessUnavailable:
            throw APIError.requestFailed(
                402,
                "Internal billing service detail.",
                traceId: Self.billingUnavailableIssue.traceId,
                rawBody: """
                {
                  "error": "Internal billing service detail.",
                  "code": "billing_service_unavailable",
                  "feature": "workspace_access",
                  "billingState": "unavailable"
                }
                """,
                path: "api/v1/workspaces"
            )
        case .serverError:
            throw APIError.requestFailed(500, "Temporary failure.", path: "api/v1/workspaces")
        case .cancelled:
            throw CancellationError()
        case .unauthorized:
            throw APIError.requestFailed(401, "Unauthorized.", path: "api/v1/workspaces")
        case .sessionUnavailable:
            throw AuthError.sessionUnavailable
        }
    }

    func getWorkspaces(includeArchived: Bool) async throws -> [Workspace] {
        if includeArchived, let catalogWorkspaces {
            return catalogWorkspaces
        }
        return try await getWorkspaces()
    }

    func getWorkspaceDiscoveryPage(query: String, archive: DiscoveryArchive, page: BoardPageRequest) async throws -> DiscoveryPage<DiscoveryWorkspace> {
        if page.pageSize == 1 { workspaceSelectionReadCount += 1 }
        else { workspaceCatalogReadCount += 1 }
        let all: [Workspace]
        if archive != .active, let catalogWorkspaces { all = catalogWorkspaces }
        else { all = try await readWorkspaceRows() }
        let scoped = all.filter { archive == .all || (archive == .active ? $0.archivedAt == nil : $0.archivedAt != nil) }
        let rows = scoped.map(discoveryWorkspace)
        return DiscoveryPage(items: Array(rows.prefix(page.pageSize)), nextCursor: rows.count > page.pageSize ? "more" : nil,
            collectionVersion: "access-fixture", totalCount: scoped.count,
            counts: DiscoveryCounts(activeCount: all.filter { $0.archivedAt == nil }.count,
                archivedCount: all.filter { $0.archivedAt != nil }.count), isAnchoredWindow: false)
    }

    func getDiscoveryWorkspace(id: Int) async throws -> DiscoveryWorkspace {
        workspacePointReadCount += 1
        let candidates = catalogWorkspaces ?? activeWorkspaces
        if let value = candidates?.first(where: { $0.id == id }) { return discoveryWorkspace(value) }
        if let value = try await readWorkspaceRows().first(where: { $0.id == id }) { return discoveryWorkspace(value) }
        throw APIError.requestFailed(404, "Workspace missing")
    }

    private func discoveryWorkspace(_ workspace: Workspace) -> DiscoveryWorkspace {
        DiscoveryWorkspace(id: workspace.id, name: workspace.name, description: workspace.description,
            slug: workspace.slug, role: workspace.role, createdAt: workspace.createdAt, archivedAt: workspace.archivedAt,
            boardCount: workspace.boardCount, listCount: workspace.listCount)
    }

    func getBoardDiscoveryPage(workspaceID: Int, query: String, archive: DiscoveryArchive, page: BoardPageRequest) async throws -> DiscoveryPage<DiscoveryBoard> {
        boardReads += 1
        return DiscoveryPage(items: [], nextCursor: nil, collectionVersion: "access-fixture", totalCount: 0,
            counts: DiscoveryCounts(activeCount: 0, archivedCount: 0), isAnchoredWindow: false)
    }

    func getEditorBoard(workspaceID: Int, boardID: Int) async throws -> Board {
        throw APIError.requestFailed(404, "Board missing")
    }

    func getWorkspace(_ workspaceId: Int) async throws -> Workspace { throw TestError.unimplemented }
    func saveWorkspace(_ workspace: Workspace) async throws -> Workspace { workspace }
    func archiveWorkspace(_ workspaceId: Int) async throws {
        archivedWorkspaceIDs.append(workspaceId)
        activeWorkspaces?.removeAll { $0.id == workspaceId }
        if let index = catalogWorkspaces?.firstIndex(where: { $0.id == workspaceId }) {
            catalogWorkspaces?[index].archivedAt = Date(timeIntervalSince1970: 1_750_000_000)
        }
    }
    func restoreWorkspace(_ workspaceId: Int) async throws -> Workspace {
        restoredWorkspaceIDs.append(workspaceId)
        if let restoreError {
            throw restoreError
        }
        guard let index = catalogWorkspaces?.firstIndex(where: { $0.id == workspaceId }),
              var restored = catalogWorkspaces?[index] else {
            throw TestError.unimplemented
        }
        restored.archivedAt = nil
        catalogWorkspaces?[index] = restored
        activeWorkspaces?.append(restored)
        return restored
    }
    func deleteWorkspacePermanently(_ workspaceId: Int) async throws {
        deletedWorkspaceIDs.append(workspaceId)
        activeWorkspaces?.removeAll { $0.id == workspaceId }
        catalogWorkspaces?.removeAll { $0.id == workspaceId }
    }
    func createWorkspaceExport(_ workspaceId: Int) async throws -> WorkspaceExportJob {
        guard let createdExportJob else { throw TestError.unimplemented }
        return createdExportJob
    }
    func getWorkspaceExport(_ exportId: UUID) async throws -> WorkspaceExportJob {
        guard !polledExportJobs.isEmpty else { throw TestError.unimplemented }
        return polledExportJobs.removeFirst()
    }
    func getWorkspaceExportDownloadLink(_ exportId: UUID) async throws -> WorkspaceExportDownloadLink {
        guard let exportDownloadLink else { throw TestError.unimplemented }
        return exportDownloadLink
    }
    func cancelWorkspaceExport(_ exportId: UUID) async throws {
        canceledExportIDs.append(exportId)
    }
    func getBoards(workspaceId: Int) async throws -> [Board] { boardReads += 1; return [] }
    func saveBoard(_ board: Board, workspaceId: Int) async throws -> Board { throw TestError.unimplemented }
    func deleteBoard(_ boardId: Int, workspaceId: Int) async throws {}
    func getColumns(boardId: Int, workspaceId: Int) async throws -> [KanbanColumn] { [] }
    func getTasks(options: TaskSearchOptions, workspaceId: Int) async throws -> [KanbanTask] { [] }
    func saveTask(_ task: KanbanTask, workspaceId: Int) async throws -> KanbanTask { throw TestError.unimplemented }
    func moveTask(taskId: Int, request: MoveTaskRequest, workspaceId: Int) async throws -> MoveTaskResult {
        var task = KanbanTask.blank(boardId: 1, columnName: request.category)
        task.id = taskId
        return MoveTaskResult(task: task, affectedTasks: [TaskOrder(id: taskId, category: request.category, positionKey: task.positionKey)],
            clientMoveId: request.clientMoveId, collectionVersion: request.collectionVersion.map { "\($0)-saved" })
    }
    func archiveTask(_ taskId: Int, workspaceId: Int) async throws {
        archiveTaskCalls += 1
        if let taskRemovalError { throw taskRemovalError }
    }
    func deleteTask(_ taskId: Int, workspaceId: Int) async throws {
        deleteTaskCalls += 1
        if let taskRemovalError { throw taskRemovalError }
    }
    func getSteps(taskId: Int, workspaceId: Int) async throws -> [TaskStep] { [] }
    func saveStep(_ step: TaskStep, workspaceId: Int) async throws -> TaskStep { throw TestError.unimplemented }
    func reorderSteps(taskId: Int, orderedStepIds: [Int]) async throws {}
    func deleteStep(taskId: Int, stepId: Int, workspaceId: Int) async throws {}
    func getTags(workspaceId: Int) async throws -> [TaskTag] { [] }
    func saveTag(_ tag: TaskTag, workspaceId: Int) async throws -> TaskTag { throw TestError.unimplemented }
    func deleteTag(_ tagId: Int, removeFromTasks: Bool, workspaceId: Int) async throws {}
    func getLists(workspaceId: Int) async throws -> [TaskList] { [] }
    func saveList(_ list: TaskList, workspaceId: Int) async throws -> TaskList { throw TestError.unimplemented }
    func deleteList(_ listId: Int, workspaceId: Int) async throws {}
    func getListItems(listId: Int, options: TaskListItemSearchOptions, workspaceId: Int) async throws -> [TaskListItem] {
        listItemReads += 1
        return listItemResponse
    }
    func saveListItem(listId: Int, item: TaskListItem, workspaceId: Int) async throws -> TaskListItem { throw TestError.unimplemented }
    func deleteListItem(listId: Int, itemId: Int, workspaceId: Int) async throws {}
    func toggleListItem(listId: Int, itemId: Int, isCompleted: Bool, workspaceId: Int) async throws -> TaskListItem {
        listToggleCalls += 1
        if let listToggleError { throw listToggleError }
        guard let listToggleResponse else { throw TestError.unimplemented }
        return listToggleResponse
    }
    func reorderListItems(listId: Int, orderedItemIds: [Int], workspaceId: Int) async throws {}
    func convertListItemToTask(listId: Int, itemId: Int, boardId: Int, columnName: String?, workspaceId: Int) async throws -> KanbanTask { throw TestError.unimplemented }
    func convertTaskToListItem(listId: Int, taskId: Int, workspaceId: Int) async throws -> TaskListItem { throw TestError.unimplemented }
    func getTodayAgenda(_ query: AgendaQuery) async throws -> TodayAgenda {
        guard let controlledAgendaResponses else {
            throw TestError.unimplemented
        }
        return try await controlledAgendaResponses.wait()
    }
    func getMyPlateAgenda(_ query: AgendaQuery) async throws -> MyPlateAgenda { throw TestError.unimplemented }
    func getCalendarAgenda(_ query: AgendaQuery) async throws -> CalendarAgenda { throw TestError.unimplemented }
    func getAuthUser() async throws -> KanbanAuthUser { throw TestError.unimplemented }
    func getLinkedIdentities() async throws -> [UserIdentity] { [] }
    func getAccountDeletionSummary() async throws -> AccountDeletionSummary { throw TestError.unimplemented }
    func deleteAccount(_ request: AccountDeletionRequest) async throws -> AccountDeletionResult { throw TestError.unimplemented }
    func startMicrosoftTodoConnect(returnURL: URL) async throws -> ProviderAuthorizeURL { throw TestError.unimplemented }
    func disconnectMicrosoftTodo() async throws -> MicrosoftTodoStatus { throw TestError.unimplemented }
    func getMicrosoftTodoStatus() async throws -> MicrosoftTodoStatus { throw TestError.unimplemented }
    func refreshMicrosoftTodo() async throws -> MicrosoftTodoSnapshot { throw TestError.unimplemented }
    func getMicrosoftTodoLists() async throws -> [MicrosoftTodoList] { [] }
    func getMicrosoftTodoTasks() async throws -> [MicrosoftTodoTask] { [] }
    func setMicrosoftTodoCompleted(listId: String, taskId: String, isCompleted: Bool) async throws -> MicrosoftTodoTask { throw TestError.unimplemented }
    func importMicrosoftTodoTask(listId: String, taskId: String, options: MicrosoftTodoAddOptions) async throws -> KanbanTask { throw TestError.unimplemented }
    func importMicrosoftTodoTasks(_ request: MicrosoftTodoBulkImportRequest) async throws -> MicrosoftTodoBulkResult { throw TestError.unimplemented }
    func chat(_ request: AiChatRequest, workspaceId: Int) async throws -> AiChatResponse {
        chatCallCount += 1
        return AiChatResponse(assistantMessage: "Kora response", pendingActions: nil, toolResults: nil)
    }
    func getAiConversationPage(workspaceID: Int, page: AiHistoryPageRequest) async throws -> CollectionPageResponse<AiConversationSummary> {
        getConversationsCallCount += 1
        conversationPageRequests.append(page)
        let rows = conversationSummaries.filter { $0.workspaceId == workspaceID }.sorted {
            $0.lastMessageAt == $1.lastMessageAt ? $0.id > $1.id : $0.lastMessageAt > $1.lastMessageAt
        }
        let result = try aiFixturePage(rows, page: page, version: "conversations:\(workspaceID)")
        if let conversationListGate { await conversationListGate.wait() }
        return result
    }

    func getAiConversationSummary(workspaceID: Int, conversationID: Int64) async throws -> AiConversationSummary {
        conversationSummaryReadCount += 1
        if let detail = conversationDetail, detail.id == conversationID, detail.workspaceId == workspaceID {
            return detail.summary
        }
        guard let summary = conversationSummaries.first(where: { $0.id == conversationID && $0.workspaceId == workspaceID }) else {
            throw APIError.requestFailed(404, "Conversation not found")
        }
        return summary
    }

    func getAiMessagePage(workspaceID: Int, conversationID: Int64, page: AiHistoryPageRequest) async throws -> CollectionPageResponse<AiConversationMessage> {
        messagePageRequests.append((conversationID, page))
        guard let detail = conversationDetail, detail.id == conversationID, detail.workspaceId == workspaceID else {
            throw APIError.requestFailed(404, "Conversation not found")
        }
        let rows = detail.messages.filter { $0.conversationId == conversationID }.sorted {
            $0.createdAt == $1.createdAt ? $0.id > $1.id : $0.createdAt > $1.createdAt
        }
        return try aiFixturePage(rows, page: page, version: "messages:\(workspaceID):\(conversationID)")
    }

    func getAiQuoteContext(workspaceID: Int, conversationID: Int64) async throws -> AiConversationQuoteContext {
        quoteContextRequests.append(conversationID)
        let summary = try await getAiConversationSummary(workspaceID: workspaceID, conversationID: conversationID)
        let messages = conversationDetail?.workspaceId == workspaceID ? conversationDetail?.messages ?? [] : []
        let rows = messages.filter { $0.conversationId == conversationID }.sorted {
            $0.createdAt == $1.createdAt ? $0.id < $1.id : $0.createdAt < $1.createdAt
        }
        return AiConversationQuoteContext(conversation: summary, messages: rows.prefix(80).map {
            AiConversationContextMessage(role: $0.role, content: $0.content)
        }, historyPolicy: "first-80-created-at-id-v1")
    }

    func createAiHistoryConversation(workspaceID: Int, request: CreateAiConversationRequest,
        admission: @escaping @MainActor @Sendable () throws -> Void) async throws -> AiConversationDetail {
        try admission()
        let detail = try await createAiConversation(request, workspaceId: workspaceID)
        conversationDetail = detail
        conversationSummaries.removeAll { $0.id == detail.id }
        conversationSummaries.append(detail.summary)
        return detail
    }

    func sendAiExchange(workspaceID: Int, conversationID: Int64, request: SendAiConversationMessageRequest,
        admission: @escaping @MainActor @Sendable () throws -> Void) async throws -> AiConversationExchangeResult {
        try admission()
        let response = try await sendAiConversationMessage(conversationID, request: request, workspaceId: workspaceID)
        let result = AiConversationExchangeResult(conversation: response.conversation.summary,
            userMessage: response.userMessage, assistantMessage: response.assistantMessage)
        acceptedExchange = result
        conversationDetail = response.conversation
        conversationSummaries.removeAll { $0.id == conversationID }
        conversationSummaries.append(result.conversation)
        return result
    }

    func getAiExchangeStatus(workspaceID: Int, conversationID: Int64, clientMessageID: String) async throws -> AiConversationExchangeStatus {
        exchangeStatusRequests.append((workspaceID, conversationID, clientMessageID))
        if let exchangeStatusResponse { return exchangeStatusResponse }
        guard let result = acceptedExchange, result.conversation.workspaceId == workspaceID,
              result.conversation.id == conversationID, result.userMessage.clientMessageId == clientMessageID else {
            return AiConversationExchangeStatus(state: "not_found", failureCode: "", retryAfterSeconds: nil, result: nil)
        }
        return AiConversationExchangeStatus(state: "completed", failureCode: "", retryAfterSeconds: nil, result: result)
    }

    // Array slicing is confined to this synthetic fixture; hosted callers receive only a bounded page.
    private func aiFixturePage<Row: Identifiable & Decodable & Sendable>(_ rows: [Row], page: AiHistoryPageRequest,
        version: String) throws -> CollectionPageResponse<Row> where Row.ID == Int64 {
        guard page.pageSize == 50, page.anchorID == nil || page.beforeID == nil,
              page.collectionVersion == nil || page.collectionVersion == version else {
            throw APIError.requestFailed(409, "Invalid fixture page")
        }
        let offset: Int
        if let cursor = page.cursor {
            guard let parsed = Int(cursor), parsed >= 0, parsed <= rows.count else {
                throw APIError.requestFailed(400, "Invalid fixture cursor")
            }
            offset = parsed
        } else if let id = page.beforeID ?? page.anchorID {
            guard let found = rows.firstIndex(where: { $0.id == id }) else {
                throw APIError.requestFailed(404, "Fixture anchor not found")
            }
            offset = found
        } else {
            offset = 0
        }
        let start = page.beforeID == nil ? offset : max(0, offset - page.pageSize)
        let end = page.beforeID == nil ? min(rows.count, start + page.pageSize) : offset
        let next = page.beforeID == nil ? (end < rows.count ? String(end) : nil) : (start > 0 ? String(start) : nil)
        return CollectionPageResponse(items: Array(rows[start..<end]), nextCursor: next,
            collectionVersion: version, totalCount: page.cursor == nil ? rows.count : nil,
            isAnchoredWindow: page.anchorID != nil || page.beforeID != nil)
    }

    func getAiConversations(workspaceId: Int) async throws -> [AiConversationSummary] {
        getConversationsCallCount += 1
        let result = conversationSummaries
        if let conversationListGate {
            await conversationListGate.wait()
        }
        return result
    }
    func createAiConversation(_ request: CreateAiConversationRequest, workspaceId: Int) async throws -> AiConversationDetail {
        createConversationCallCount += 1
        let now = Date()
        return AiConversationDetail(
            id: 99,
            workspaceId: workspaceId,
            boardId: request.boardId,
            title: request.title ?? "New chat",
            createdAt: now,
            updatedAt: now,
            lastMessageAt: now,
            messages: []
        )
    }
    func getAiConversation(_ conversationId: Int64, workspaceId: Int) async throws -> AiConversationDetail {
        getConversationCallCount += 1
        if let conversationDetail {
            return conversationDetail
        }
        throw TestError.unimplemented
    }
    func deleteAiConversation(_ conversationId: Int64, workspaceId: Int) async throws {}
    func sendAiConversationMessage(_ conversationId: Int64, request: SendAiConversationMessageRequest, workspaceId: Int) async throws -> SendAiConversationMessageResponse {
        sendConversationMessageCallCount += 1
        sentRequests.append(request)
        if let conversationMessageGate {
            await conversationMessageGate.wait()
        }
        if let conversationMessageError {
            throw conversationMessageError
        }
        let now = Date()
        let user = AiConversationMessage(
            id: 1,
            conversationId: conversationId,
            role: .user,
            content: request.content,
            createdAt: now,
            clientMessageId: request.clientMessageId
        )
        let assistant = AiConversationMessage(
            id: 2,
            conversationId: conversationId,
            role: .assistant,
            content: "Kora response",
            createdAt: now.addingTimeInterval(1),
            actions: conversationResponseActions
        )
        let detail = AiConversationDetail(
            id: conversationId,
            workspaceId: workspaceId,
            boardId: request.boardId,
            title: "What is due today?",
            createdAt: now,
            updatedAt: now,
            lastMessageAt: now.addingTimeInterval(1),
            messages: [user, assistant]
        )
        return SendAiConversationMessageResponse(conversation: detail, userMessage: user, assistantMessage: assistant)
    }
    func executeAiConversationAction(_ conversationId: Int64, actionId: Int64, workspaceId: Int) async throws -> ExecuteAiConversationActionResponse {
        executeActionCallCount += 1
        guard var action = conversationResponseActions.first(where: { $0.id == actionId }) else {
            throw TestError.unimplemented
        }
        if let executeActionGate {
            await executeActionGate.wait()
        }
        action.status = "applied"
        action.success = true
        action.appliedAt = Date()
        return ExecuteAiConversationActionResponse(
            action: action,
            result: AiConversationActionResult(success: true, content: "Done.", data: nil)
        )
    }
    func deleteAllAiConversations() async throws {}
    func getBillingPlans() async throws -> [BackendBillingPlan] { [] }
    func getBillingStatus(refresh: Bool) async throws -> BackendBillingStatus { throw TestError.unimplemented }
    func getBillingEntitlements(refresh: Bool) async throws -> BackendBillingEntitlements { throw TestError.unimplemented }
    func getBillingUsageSummary(meterCode: String?) async throws -> BillingUsageSummary {
        billingUsageSummaryCallCount += 1
        let response = billingUsageSummaryResponse
        if let billingUsageSummaryGate {
            await billingUsageSummaryGate.wait()
        }
        if let billingUsageSummaryError {
            throw billingUsageSummaryError
        }
        guard let response else {
            throw TestError.unimplemented
        }
        return response
    }
    func quoteAiChatUsage(_ request: AiChatRequest) async throws -> BillingUsageQuoteResponse {
        quoteCallCount += 1
        quotedRequests.append(request)
        if let quoteGate {
            await quoteGate.wait()
        }
        if quoteDelayNanoseconds > 0 {
            try await Task.sleep(nanoseconds: quoteDelayNanoseconds)
        }
        return BillingUsageQuoteResponse(
            productCode: nil,
            accountId: nil,
            meterCode: "ai_credits",
            featureKey: "ai_assistant",
            estimatedQuantity: 10,
            availableQuantity: 100,
            allowed: true,
            insufficientQuantity: nil,
            breakdown: nil
        )
    }
    func getAiWorkspaceContext(workspaceID: Int, boardID: Int?) async throws -> AiWorkspaceContext {
        aiContextCallCount += 1; aiContextScopes.append((workspaceID, boardID))
        let response = aiContextResponse, error = aiContextError
        if let aiContextGate { await aiContextGate.wait() }
        if let error { throw error }
        guard let response else { throw TestError.unimplemented }
        return response
    }
    func createBillingPortal(returnURL: URL) async throws -> BillingPortalResponse { throw TestError.unimplemented }
    func verifyAppleTransaction(signedTransactionInfo: String?, transactionId: String?) async throws -> AppleTransactionVerifyResponse { throw TestError.unimplemented }
}

private actor StepStoreReadGate {
    private var entered = false
    private var continuation: CheckedContinuation<Void, Never>?
    private enum Failure: Error { case didNotEnter }
    func wait() async { entered = true; await withCheckedContinuation { continuation = $0 } }
    func waitUntilEntered() async throws {
        let deadline = ContinuousClock.now.advanced(by: .seconds(2))
        while !entered {
            guard ContinuousClock.now < deadline else { throw Failure.didNotEnter }
            try await Task.sleep(for: .milliseconds(5))
        }
    }
    func resume() { continuation?.resume(); continuation = nil }
}

private actor SuspendedWorkspaceLoadGate {
    private var hasEntered = false
    private var hasReleased = false
    private var entryContinuations: [CheckedContinuation<Void, Never>] = []
    private var releaseContinuation: CheckedContinuation<Void, Never>?

    func wait() async {
        hasEntered = true
        entryContinuations.forEach { $0.resume() }
        entryContinuations.removeAll()
        guard !hasReleased else { return }
        await withCheckedContinuation { continuation in
            releaseContinuation = continuation
        }
    }

    func waitUntilEntered() async {
        guard !hasEntered else { return }
        await withCheckedContinuation { continuation in
            entryContinuations.append(continuation)
        }
    }

    func waitUntilEntered(before deadline: ContinuousClock.Instant) async throws {
        while !hasEntered {
            guard ContinuousClock.now < deadline else { throw TestError.unimplemented }
            try await Task.sleep(for: .milliseconds(5))
        }
    }

    func resume() {
        hasReleased = true
        releaseContinuation?.resume()
        releaseContinuation = nil
    }
}

private actor AsyncCallCounter {
    private(set) var value = 0

    func increment() {
        value += 1
    }
}

private actor SuspendedMoveGate {
    private var hasEntered = false
    private var entryWaiters: [CheckedContinuation<Void, Never>] = []
    private var releaseContinuation: CheckedContinuation<Void, Never>?

    func wait() async {
        hasEntered = true
        entryWaiters.forEach { $0.resume() }
        entryWaiters.removeAll()
        await withCheckedContinuation { continuation in
            releaseContinuation = continuation
        }
    }

    func waitUntilEntered() async {
        guard !hasEntered else { return }
        await withCheckedContinuation { continuation in
            entryWaiters.append(continuation)
        }
    }

    func resume() {
        releaseContinuation?.resume()
        releaseContinuation = nil
    }
}

private actor ControlledAgendaResponses {
    private var nextRequestID = 0
    private var pending: [
        Int: CheckedContinuation<TodayAgenda, any Error>
    ] = [:]
    private var pendingCountWaiters: [
        (count: Int, continuation: CheckedContinuation<Void, Never>)
    ] = []

    func wait() async throws -> TodayAgenda {
        let requestID = nextRequestID
        nextRequestID += 1
        return try await withCheckedThrowingContinuation { continuation in
            pending[requestID] = continuation
            resumeSatisfiedWaiters()
        }
    }

    func waitUntilPendingCount(_ count: Int) async {
        guard pending.count < count else { return }
        await withCheckedContinuation { continuation in
            pendingCountWaiters.append((count, continuation))
        }
    }

    func succeed(requestID: Int, tasks: [KanbanTask]) {
        guard let continuation = pending.removeValue(forKey: requestID) else {
            return
        }
        continuation.resume(returning: TodayAgenda(
            dueToday: tasks,
            overdue: [],
            upcoming: [],
            highPriority: [],
            listItemsDueToday: []
        ))
    }

    func fail(requestID: Int) {
        guard let continuation = pending.removeValue(forKey: requestID) else {
            return
        }
        continuation.resume(
            throwing: APIError.requestFailed(500, "Older widget request failed.")
        )
    }

    private func resumeSatisfiedWaiters() {
        var remaining: [
            (count: Int, continuation: CheckedContinuation<Void, Never>)
        ] = []
        for waiter in pendingCountWaiters {
            if pending.count >= waiter.count {
                waiter.continuation.resume()
            } else {
                remaining.append(waiter)
            }
        }
        pendingCountWaiters = remaining
    }
}

@MainActor
private final class WorkspaceStoreRecordingWidgetWriter: WidgetAgendaSnapshotWriting {
    private(set) var snapshots: [WidgetAgendaSnapshot] = []

    func write(_ snapshot: WidgetAgendaSnapshot) throws {
        snapshots.append(snapshot)
    }
}

private actor ControlledStepResponses {
    private var pendingSteps: [
        Int: CheckedContinuation<[TaskStep], any Error>
    ] = [:]
    private var pendingCountWaiters: [
        (count: Int, continuation: CheckedContinuation<Void, Never>)
    ] = []

    func wait(taskID: Int) async throws -> [TaskStep] {
        try await withCheckedThrowingContinuation { continuation in
            pendingSteps[taskID] = continuation
            resumeSatisfiedWaiters()
        }
    }

    func waitUntilPendingCount(_ count: Int) async {
        guard pendingSteps.count < count else { return }
        await withCheckedContinuation { continuation in
            pendingCountWaiters.append((count, continuation))
        }
    }

    func succeed(taskID: Int, title: String) {
        guard let continuation = pendingSteps.removeValue(forKey: taskID) else {
            return
        }
        continuation.resume(
            returning: [
                TaskStep(
                    id: taskID * 10,
                    taskId: taskID,
                    title: title,
                    isComplete: false,
                    position: 0,
                    completedAt: nil
                )
            ]
        )
    }

    private func resumeSatisfiedWaiters() {
        var remaining: [
            (count: Int, continuation: CheckedContinuation<Void, Never>)
        ] = []
        for waiter in pendingCountWaiters {
            if pendingSteps.count >= waiter.count {
                waiter.continuation.resume()
            } else {
                remaining.append(waiter)
            }
        }
        pendingCountWaiters = remaining
    }
}

private actor ControlledMoveResponses {
    private struct PendingMove {
        var clientMoveId: String
        var continuation: CheckedContinuation<MoveTaskResult, any Error>
    }

    private var pendingMoves: [Int: PendingMove] = [:]
    private var pendingCountWaiters: [(count: Int, continuation: CheckedContinuation<Void, Never>)] = []
    private var canceled = false

    func wait(
        taskID: Int,
        clientMoveId: String
    ) async throws -> MoveTaskResult {
        guard !canceled else { throw CancellationError() }
        return try await withCheckedThrowingContinuation { continuation in
            pendingMoves[taskID] = PendingMove(
                clientMoveId: clientMoveId,
                continuation: continuation
            )
            resumeSatisfiedWaiters()
        }
    }

    func waitUntilPendingCount(_ count: Int) async {
        guard pendingMoves.count < count else { return }
        await withCheckedContinuation { continuation in
            pendingCountWaiters.append((count, continuation))
        }
    }

    func waitUntilPendingCount(_ count: Int, before deadline: ContinuousClock.Instant) async throws {
        while pendingMoves.count < count {
            guard ContinuousClock.now < deadline else { throw TestError.unimplemented }
            try await Task.sleep(for: .milliseconds(5))
        }
    }

    func cancelPending() {
        canceled = true
        pendingMoves.values.forEach { $0.continuation.resume(throwing: CancellationError()) }
        pendingMoves.removeAll()
        pendingCountWaiters.forEach { $0.continuation.resume() }
        pendingCountWaiters.removeAll()
    }

    func succeed(
        taskID: Int,
        category: String,
        affectedTasks: [TaskOrder]? = nil
    ) async {
        guard let pending = pendingMoves.removeValue(forKey: taskID) else { return }
        let clientMoveId = pending.clientMoveId
        let result = await MainActor.run {
            var movedTask = KanbanTask.blank(
                boardId: 1,
                columnName: category
            )
            movedTask.id = taskID
            movedTask.positionKey = 9_999
            return MoveTaskResult(
                task: movedTask,
                affectedTasks: affectedTasks ?? [
                    TaskOrder(id: taskID, category: category, positionKey: movedTask.positionKey)
                ],
                clientMoveId: clientMoveId
            )
        }
        pending.continuation.resume(returning: result)
    }

    func fail(taskID: Int) {
        guard let pending = pendingMoves.removeValue(forKey: taskID) else { return }
        pending.continuation.resume(throwing: TestError.unimplemented)
    }

    private func resumeSatisfiedWaiters() {
        var remaining: [(count: Int, continuation: CheckedContinuation<Void, Never>)] = []
        for waiter in pendingCountWaiters {
            if pendingMoves.count >= waiter.count {
                waiter.continuation.resume()
            } else {
                remaining.append(waiter)
            }
        }
        pendingCountWaiters = remaining
    }
}

@MainActor private final class DiscoveryStoreGate {
    private(set) var entered = false
    private var released = false
    private var continuation: CheckedContinuation<Void, Never>?
    func wait() async {
        entered = true
        guard !released else { return }
        await withCheckedContinuation { continuation = $0 }
    }

    func release() { released = true; continuation?.resume(); continuation = nil }
}

private final class CrossWorkspaceTaskMockAPI: KanbanAPIProviding, @unchecked Sendable {
    var defaultWorkspaceEnsures = 0
    var defaultWorkspaceFailures: [Error] = []
    var defaultWorkspaceGate: DiscoveryStoreGate?
    var defaultWorkspaceID = 1_001
    var defaultWorkspaceCommitsBeforeFailure = false
    var bootstrapPageOverride: DiscoveryPage<DiscoveryWorkspace>?

    func ensureDefaultWorkspace() async throws -> Workspace {
        defaultWorkspaceEnsures += 1
        if let defaultWorkspaceGate { await defaultWorkspaceGate.wait() }
        if defaultWorkspaceCommitsBeforeFailure { discoveryWorkspaceIDs = [defaultWorkspaceID] }
        if !defaultWorkspaceFailures.isEmpty { throw defaultWorkspaceFailures.removeFirst() }
        discoveryWorkspaceIDs = [defaultWorkspaceID]
        discoveryNames[defaultWorkspaceID] = "My Workspace"
        return workspace(id: defaultWorkspaceID, name: "My Workspace")
    }

    func getAiAvailability() async throws -> AiAvailability {
        AiAvailability(available: true, reason: nil, policyVersion: "synthetic-test")
    }

    var notificationPreferencesGate: SuspendedWorkspaceLoadGate?

    func getNotificationPreferences() async throws -> NotificationPreferences {
        guard let notificationPreferencesGate else { throw TestError.unimplemented }
        await notificationPreferencesGate.wait()
        return NotificationPreferences(dueRemindersPushEnabled: false)
    }

    var discoveryEnabled = false
    var discoveryWorkspaceSaves = 0, discoveryWorkspaceArchives = 0
    var emptyWorkspaceSearchResults = false
    var discoveryWorkspaceRestores = 0, discoveryWorkspaceDeletes = 0
    var discoveryQueries: [String] = [], discoveryBoardPages: [BoardPageRequest] = []
    var discoveryPageGate: DiscoveryStoreGate?, discoveryPointGate: DiscoveryStoreGate?
    var discoveryWriteGate: DiscoveryStoreGate?, discoveryLifecycleGate: DiscoveryStoreGate?, discoveryCompatibilityGate: DiscoveryStoreGate?
    var discoveryCompatibilityError: APIError?, discoveryPointError: APIError?, discoveryWriteError: Error?
    var discoveryPointReadCancellation: (any Error)?
    var discoveryNames: [Int: String] = [:]
    var discoveryArchivedIDs: Set<Int> = [], discoveryDeletedIDs: Set<Int> = []
    var editorBoardReads = 0
    var editorBoardGate: SuspendedWorkspaceLoadGate?
    var editorWorkspaceGate: StepStoreReadGate?
    var creationBoardRequests: [(Int, Int)] = []
    var creationSelectionRequests: [(Int, Int, String)] = []
    var creationBoardGate: StepStoreReadGate?
    var creationSelectionGate: StepStoreReadGate?
    var creationBoardError: Error?
    var creationSelectionError: Error?
    var creationBoardOverride: Board?
    var creationSelectionOverride: TaskEditorColumnSelection?
    var fullBoardLoads = 0
    var fullWorkspaceLoads = 0
    var discoveryWorkspacePages: [BoardPageRequest] = []
    var discoveryWorkspacePointIDs: [Int] = []
    var workspaceBoardCount = 1_000
    var bootstrapWorkspaceGate: StepStoreReadGate?
    var bootstrapBoardGate: StepStoreReadGate?
    var bootstrapWorkspaceError: Error?
    var bootstrapBoardError: Error?
    var discoveryWorkspaceIDs: [Int]?
    var discoveryBoardIDs: [Int]?
    var discoveryBoardArchivedIDs: Set<Int> = []
    var discoveryBoardDeletedIDs: Set<Int> = []
    var discoveryRoles: [Int: String] = [:]
    var fullColumnLoads = 0
    var fullTaskLoads = 0
    var widgetProfileRows: [KanbanTask]?
    var widgetProfileQueries: [WidgetAgendaQuery] = []
    var widgetProfileGate: DiscoveryStoreGate?
    var widgetProfileError: APIError?
    var taskCountRequests: [Int] = []
    var taskCountOverride: Int?
    var taskCountError: APIError?
    var taskCountGate: DiscoveryStoreGate?
    var fullListLoads = 0
    var listsByWorkspace: [Int: [TaskList]] = [:]
    var listItemsByList: [Int: [TaskListItem]] = [:]
    var fullListItemLoads: [(Int, Int, Bool?)] = []
    var saveTaskCalls = 0
    var saveStepCalls = 0
    var legacyStepSaveCalls = 0
    var completionStepCalls = 0
    var renameStepCalls = 0
    var saveTaskGate: SuspendedWorkspaceLoadGate?
    var saveStepGate: SuspendedWorkspaceLoadGate?
    var removalGate: SuspendedWorkspaceLoadGate?
    var checklistMutationGate: SuspendedWorkspaceLoadGate?
    var archiveCalls = 0
    var deleteCalls = 0
    var reorderCalls = 0
    var deleteStepCalls = 0
    var saveTaskError: Error?
    var saveStepFailureAt: Int?
    var saveStepError: (any Error)?
    var stepsReadError: Error?
    var stepPageRequests: [BoardPageRequest] = []
    var stepPageGate: StepStoreReadGate?
    var fullStepLoads = 0
    var stepRevision = 0
    var appendStepCalls = 0
    var stepAppendError: Error?
    var positionStepCalls = 0
    var generatedStepIDs = false
    var savedSteps: [TaskStep] = []
    var fullTagLoads = 0
    var editorTagPageRequests: [(Int, String, BoardPageRequest)] = []
    var tagPageGate: DiscoveryStoreGate?, editorTagSaveGate: DiscoveryStoreGate?
    var tagTotalOverride: Int?
    var editorTagSaveCount = 0
    var editorTagDeleteCount = 0
    func getEditorTagPage(workspaceID: Int, query: String, page: BoardPageRequest) async throws -> CollectionPageResponse<TaskTag> {
        editorTagPageRequests.append((workspaceID, query, page))
        let rows = tagsByWorkspace[workspaceID] ?? [], failure = tagLoadError, total = tagTotalOverride
        if let tagPageGate { await tagPageGate.wait() }
        if let tagLoadGate { await tagLoadGate.wait() }
        if let failure { throw failure }
        return CollectionPageResponse(items: Array(rows.prefix(page.pageSize)), nextCursor: nil,
            collectionVersion: "fixture", totalCount: total ?? rows.count, isAnchoredWindow: page.anchorID != nil || page.beforeID != nil)
    }
    func getEditorTagSelection(workspaceID: Int, tags: String) async throws -> EditorTagSelection {
        if let tagLoadGate { await tagLoadGate.wait() }
        if let tagLoadError { throw tagLoadError }
        return EditorTagSelection(collectionVersion: "fixture", items: EditorTagDraftNames.distinctInput(tags).map { name in
            EditorSelectedTag(name: name, selected: tagsByWorkspace[workspaceID]?.first { EditorTagDraftNames.same($0.name, name) })
        })
    }
    func saveEditorTag(_ tag: TaskTag, workspaceID: Int) async throws -> TaskTag {
        editorTagSaveCount += 1
        if let editorTagSaveGate { await editorTagSaveGate.wait() }
        var saved = tag; saved.workspaceId = workspaceID; saved.normalizedName = "BACKEND \(tag.name)"
        if saved.id == 0 { saved.id = 1_001 }
        return saved
    }
    func deleteEditorTag(tagID: Int, workspaceID: Int) async throws {
        editorTagDeleteCount += 1
        try await deleteTag(tagID, removeFromTasks: true, workspaceId: workspaceID)
    }
    func getEditorBoardPage(workspaceID: Int, query: String, page: BoardPageRequest) async throws -> CollectionPageResponse<Board> {
        editorBoardReads += 1
        if let editorBoardGate { await editorBoardGate.wait() }
        let row = board(id: workspaceID == 9 ? 7 : 1, workspaceId: workspaceID,
            name: workspaceID == 9 ? "Client Board" : "Personal Board")
        return CollectionPageResponse(items: [row], nextCursor: nil, collectionVersion: "fixture",
            totalCount: 1, isAnchoredWindow: page.anchorID != nil || page.beforeID != nil)
    }

    func getEditorBoard(workspaceID: Int, boardID: Int) async throws -> Board {
        creationBoardRequests.append((workspaceID, boardID))
        let failure = creationBoardError
        let replacement = creationBoardOverride
        if let gate = creationBoardGate {
            creationBoardGate = nil
            await gate.wait()
        }
        if let failure { throw failure }
        if let replacement { return replacement }
        if discoveryBoardDeletedIDs.contains(boardID) { throw APIError.requestFailed(404, "Board missing") }
        if discoveryEnabled {
            var scalar = board(id: boardID, workspaceId: workspaceID, name: "Canonical \(boardID)")
            scalar.notes = "Full canonical notes"
            scalar.archivedAt = discoveryBoardArchivedIDs.contains(boardID) ? Date(timeIntervalSince1970: 1) : nil
            if let discoveryPointGate { await discoveryPointGate.wait() }
            if let discoveryPointReadCancellation { throw discoveryPointReadCancellation }
            if let discoveryPointError { throw discoveryPointError }
            return scalar
        }
        var result = board(id: boardID, workspaceId: workspaceID, name: workspaceID == 9 ? "Client Board" : "Personal Board")
        result.notes = "Full canonical notes"
        return result
    }

    func getEditorListPage(workspaceID: Int, query: String, page: BoardPageRequest) async throws -> CollectionPageResponse<TaskList> {
        CollectionPageResponse(items: [], nextCursor: nil, collectionVersion: "fixture", totalCount: 0, isAnchoredWindow: false)
    }

    func getEditorColumnPage(workspaceID: Int, boardID: Int, query: String, page: BoardPageRequest) async throws -> CollectionPageResponse<KanbanColumn> {
        if let columnLoadGate { await columnLoadGate.wait() }
        let row = column(id: boardID * 10, boardId: boardID, name: workspaceID == 9 ? "Ready" : "Open")
        return CollectionPageResponse(items: [row], nextCursor: nil, collectionVersion: "fixture",
            totalCount: 1, isAnchoredWindow: page.anchorID != nil || page.beforeID != nil)
    }

    func getEditorColumnSelection(workspaceID: Int, boardID: Int, name: String) async throws -> TaskEditorColumnSelection {
        creationSelectionRequests.append((workspaceID, boardID, name))
        let failure = creationSelectionError
        let replacement = creationSelectionOverride
        if let gate = creationSelectionGate {
            creationSelectionGate = nil
            await gate.wait()
        }
        if let failure { throw failure }
        if let replacement { return replacement }
        let row = column(id: boardID * 10, boardId: boardID, name: workspaceID == 9 ? "Ready" : "Open")
        let item = ConfiguredColumnCollectionItem(id: row.id, boardId: boardID, name: row.columnName, position: row.position, details: row)
        return TaskEditorColumnSelection(selected: name == row.columnName ? item : nil,
            defaultCategory: row.columnName, collectionVersion: "fixture", firstConfiguredColumn: item)
    }

    var attachmentUploadRequests: [CreateAttachmentUploadRequest] = []
    var fullAttachmentReads = 0
    var attachmentFixtureCount = 0
    var attachmentCatalogIDs: [Int]?
    var attachmentPageRequests: [BoardPageRequest] = []
    var attachmentPageGate: SuspendedWorkspaceLoadGate?
    var attachmentPageError: Error?
    var attachmentDownloadGate: SuspendedWorkspaceLoadGate?
    var attachmentSuccessfulUpload = false
    var attachmentCompleteGate: SuspendedWorkspaceLoadGate?
    var attachmentCompleteError: Error?
    var attachmentCompleteOverride: TaskAttachment?
    var attachmentCompleteCommitsBeforeError = true
    var attachmentReservationID = 401
    var attachmentBackendActive = false
    var attachmentCompletionReturns = 0
    var deletedAttachmentIDs: [Int] = []
    func attachment(id: Int, taskID: Int, workspaceID: Int) -> TaskAttachment {
        TaskAttachment(id: id, workspaceId: workspaceID, taskId: taskID, fileName: "File \(id)",
            sizeBytes: 7, uploadStatus: "active", createdAt: Date(timeIntervalSince1970: Double(id)))
    }

    func getAttachmentPage(workspaceID: Int, taskID: Int, page: BoardPageRequest) async throws -> CollectionPageResponse<TaskAttachment> {
        attachmentPageRequests.append(page)
        let error = attachmentPageError, gate = attachmentPageGate
        if let gate { await gate.wait() }; if let error { throw error }
        let ids = attachmentCatalogIDs ?? (attachmentFixtureCount > 0 ? Array(1...attachmentFixtureCount).reversed().map { $0 } : [])
        let all = ids
            .filter { !deletedAttachmentIDs.contains($0)
                && !($0 == attachmentReservationID && !attachmentUploadRequests.isEmpty && attachmentSuccessfulUpload && !attachmentBackendActive) }
            .map { attachment(id: $0, taskID: taskID, workspaceID: workspaceID) }
        var start = Int(page.cursor ?? "0") ?? 0, end = all.count
        if page.cursor == nil, let anchor = page.anchorID {
            guard let index = all.firstIndex(where: { $0.id == anchor }) else { throw APIError.requestFailed(404, "Attachment missing") }; start = index
        }
        if page.cursor == nil, let before = page.beforeID {
            guard let index = all.firstIndex(where: { $0.id == before }) else { throw APIError.requestFailed(404, "Attachment missing") }
            end = index; start = max(0, end - page.pageSize)
        }
        end = min(end, start + page.pageSize)
        return CollectionPageResponse(items: Array(all[start..<end]), nextCursor: page.beforeID != nil ? (start > 0 ? String(start) : nil) : (end < all.count ? String(end) : nil),
            collectionVersion: "attachments", totalCount: page.cursor == nil ? all.count : nil,
            isAnchoredWindow: page.anchorID != nil || page.beforeID != nil)
    }

    func deleteAttachment(taskId: Int, attachmentId: Int, workspaceId: Int) async throws { deletedAttachmentIDs.append(attachmentId) }
    func getAttachmentDownloadLink(taskId: Int, attachmentId: Int, workspaceId: Int) async throws -> AttachmentDownloadLink {
        if let attachmentDownloadGate { await attachmentDownloadGate.wait() }
        return AttachmentDownloadLink(downloadUrl: URL(string: "https://invalid.example/never-download")!, fileName: "fixture.txt")
    }
    var attachmentUploadGate: SuspendedWorkspaceLoadGate?
    var attachmentUploadError: APIError?
    var canceledAttachmentIDs: [Int] = []
    var completedAttachmentIDs: [Int] = []

    func createAttachmentUpload(taskId: Int, request: CreateAttachmentUploadRequest, workspaceId: Int) async throws -> AttachmentUploadSession {
        attachmentUploadRequests.append(request)
        if attachmentSuccessfulUpload {
            var pending = attachment(id: attachmentReservationID, taskID: taskId, workspaceID: workspaceId)
            pending.uploadStatus = attachmentBackendActive ? "active" : "pending"
            return AttachmentUploadSession(attachment: pending, uploadUrl: URL(string: "https://storage.example.test/fixture")!)
        }
        guard let attachmentUploadGate else { throw URLError(.notConnectedToInternet) }
        await attachmentUploadGate.wait()
        if let attachmentUploadError { throw attachmentUploadError }
        return AttachmentUploadSession(
            attachment: TaskAttachment(id: 401, workspaceId: workspaceId, taskId: taskId,
                                       fileName: request.fileName, sizeBytes: request.sizeBytes, uploadStatus: "pending"),
            uploadUrl: URL(string: "https://invalid.example/never-upload")!
        )
    }

    func cancelAttachmentUpload(taskId: Int, attachmentId: Int, workspaceId: Int) async throws {
        canceledAttachmentIDs.append(attachmentId)
    }

    func completeAttachmentUpload(taskId: Int, attachmentId: Int, request: CompleteAttachmentUploadRequest, workspaceId: Int) async throws -> TaskAttachment {
        completedAttachmentIDs.append(attachmentId)
        if attachmentSuccessfulUpload {
            let gate = attachmentCompleteGate, error = attachmentCompleteError
            let commitsBeforeError = attachmentCompleteCommitsBeforeError
            if let gate { await gate.wait() }
            if error == nil || commitsBeforeError { attachmentBackendActive = true }
            attachmentCompletionReturns += 1
            if let error { throw error }
            return attachmentCompleteOverride ?? attachment(id: attachmentId, taskID: taskId, workspaceID: workspaceId)
        }
        throw TestError.unimplemented
    }

    var exactTaskRequests: [String] = []
    var exactTaskOverride: KanbanTask?
    var exactTaskError: Error?
    var stepsOverride: [TaskStep]?
    struct MoveRequestRecord {
        var taskId: Int
        var request: MoveTaskRequest
        var workspaceId: Int
    }

    var stepsWorkspaceId: Int?
    var savedStepWorkspaceId: Int?
    var savedTaskWorkspaceId: Int?
    var activityWorkspaceId: Int?
    var savedActivityWorkspaceId: Int?
    var savedActivityBody: String?
    var deletedActivityId: Int?
    var moveRequests: [MoveRequestRecord] = []
    var moveProjectionReturnsEmptyRelationships = false
    var moveGate: SuspendedMoveGate?
    var controlledMoveResponses: ControlledMoveResponses?
    var controlledStepResponses: ControlledStepResponses?
    var tasksByWorkspace: [Int: [KanbanTask]] = [:]
    var taskLoadGate: SuspendedWorkspaceLoadGate?
    var taskMetadataGate: StepStoreReadGate?
    var taskLinkMetadataGate: SuspendedWorkspaceLoadGate?
    var pickerMoveGate: StepStoreReadGate?
    var pickerMoveError: APIError?
    var taskMetadataRequests: [String] = []
    var tagsByWorkspace: [Int: [TaskTag]] = [:]
    var tagLoadError: Error?
    var tagLoadGate: SuspendedWorkspaceLoadGate?
    var tagDeleteError: Error?
    var deletedTagID: Int?
    var deletedTagWorkspaceID: Int?
    var deletedTagRemovedFromTasks = false
    var activityByTaskId: [Int: [TaskActivityEntry]] = [:]
    var activityPageRequests: [BoardPageRequest] = []
    var activityPageError: APIError?
    var boardSaveError: Error?
    var savedBoardIDs: [Int] = []
    var columnLoadGate: SuspendedWorkspaceLoadGate?
    var columnsOverride: [KanbanColumn]?
    var columnWrites = 0
    var taskReadBoardIDs: [Int?] = []
    var taskReadError: Error?
    var scopedTasksOverride: [KanbanTask]?

    func getConfiguredColumnPage(boardId: Int, page: BoardPageRequest, workspaceId: Int) async throws -> ConfiguredColumnPage {
        ConfiguredColumnPage(items: columnsOverride ?? [column(id: boardId * 10, boardId: boardId, name: "Open")],
                             nextCursor: nil, collectionVersion: "fixture", totalCount: 1, isAnchoredWindow: false)
    }

    func writeColumn(_ request: ColumnWriteRequest, workspaceId: Int) async throws -> ColumnMutationResult {
        columnWrites += 1
        return ColumnMutationResult(column: request.column, collectionVersion: "saved")
    }

    func getWorkspaceDiscoveryPage(query: String, archive: DiscoveryArchive, page: BoardPageRequest) async throws -> DiscoveryPage<DiscoveryWorkspace> {
        discoveryQueries.append(query)
        discoveryWorkspacePages.append(page)
        if page.pageSize == 1 {
            if let gate = bootstrapWorkspaceGate {
                bootstrapWorkspaceGate = nil
                await gate.wait()
            }
            if let discoveryCompatibilityGate { await discoveryCompatibilityGate.wait() }
            if let discoveryCompatibilityError { throw discoveryCompatibilityError }
            if let bootstrapWorkspaceError { throw bootstrapWorkspaceError }
            if let bootstrapPageOverride { return bootstrapPageOverride }
        }
        let all = (discoveryWorkspaceIDs ?? (discoveryEnabled ? Array(1...1_000) : [5, 9]))
            .filter { !discoveryDeletedIDs.contains($0) }
        let scope = all.filter { !(emptyWorkspaceSearchResults && !query.isEmpty) &&
            (archive == .all || (archive == .active ? !discoveryArchivedIDs.contains($0) : discoveryArchivedIDs.contains($0))) }
        let slice = discoverySlice(scope, page: page)
        let result = DiscoveryPage(items: slice.ids.map(discoveryWorkspace), nextCursor: slice.cursor,
            collectionVersion: "discovery:\(query):\(discoveryArchivedIDs.count):\(discoveryDeletedIDs.count)", totalCount: page.cursor == nil ? scope.count : nil,
            counts: page.cursor == nil ? DiscoveryCounts(activeCount: all.count - discoveryArchivedIDs.count, archivedCount: discoveryArchivedIDs.count) : nil,
            isAnchoredWindow: page.anchorID != nil || page.beforeID != nil)
        if let discoveryPageGate { await discoveryPageGate.wait() }
        return result
    }

    func getBoardDiscoveryPage(workspaceID: Int, query: String, archive: DiscoveryArchive, page: BoardPageRequest) async throws -> DiscoveryPage<DiscoveryBoard> {
        discoveryQueries.append(query); discoveryBoardPages.append(page)
        if page.pageSize == 1 {
            if let gate = bootstrapBoardGate {
                bootstrapBoardGate = nil
                await gate.wait()
            }
            if let bootstrapBoardError { throw bootstrapBoardError }
        }
        let all = (discoveryBoardIDs ?? (discoveryEnabled ? Array(1...1_000) : [workspaceID == 9 ? 7 : 1]))
            .filter { !discoveryBoardDeletedIDs.contains($0) }
        let scoped = all.filter { archive == .all || (archive == .active ? !discoveryBoardArchivedIDs.contains($0) : discoveryBoardArchivedIDs.contains($0)) }
        let slice = discoverySlice(scoped, page: page)
        let rows = slice.ids.map { id in
            var scalar = board(id: id, workspaceId: workspaceID,
                name: discoveryEnabled ? "Canonical \(id)" : workspaceID == 9 ? "Client Board" : "Personal Board")
            scalar.notes = "Full canonical notes"
            scalar.archivedAt = discoveryBoardArchivedIDs.contains(id) ? Date(timeIntervalSince1970: 1) : nil
            return DiscoveryBoard(id: id, workspaceId: workspaceID, name: scalar.name, createdAt: nil, archivedAt: scalar.archivedAt,
                taskCount: 789, columnCount: 12, metadata: scalar)
        }
        let result = DiscoveryPage(items: rows, nextCursor: slice.cursor, collectionVersion: "discovery:\(query)",
            totalCount: page.cursor == nil ? scoped.count : nil,
            counts: page.cursor == nil ? DiscoveryCounts(activeCount: all.count - discoveryBoardArchivedIDs.count, archivedCount: discoveryBoardArchivedIDs.count) : nil,
            isAnchoredWindow: page.anchorID != nil || page.beforeID != nil)
        if let discoveryPageGate { await discoveryPageGate.wait() }
        return result
    }

    func getDiscoveryWorkspace(id: Int) async throws -> DiscoveryWorkspace {
        discoveryWorkspacePointIDs.append(id)
        let scalar = discoveryWorkspace(id)
        if let discoveryPointGate { await discoveryPointGate.wait() }
        if let discoveryPointReadCancellation { throw discoveryPointReadCancellation }
        if let discoveryPointError { throw discoveryPointError }
        let available = discoveryWorkspaceIDs ?? (discoveryEnabled ? Array(1...1_000) : [5, 9])
        if discoveryDeletedIDs.contains(id) || !available.contains(id) { throw APIError.requestFailed(404, "Missing") }
        return scalar
    }

    private func discoveryWorkspace(_ id: Int) -> DiscoveryWorkspace {
        DiscoveryWorkspace(id: id, name: discoveryNames[id] ?? (discoveryEnabled ? "Canonical \(id)" : id == 9 ? "Client" : "Personal"), description: "Complete raw description",
            slug: "workspace-\(id)", role: discoveryRoles[id] ?? "Owner", createdAt: nil,
            archivedAt: discoveryArchivedIDs.contains(id) ? Date(timeIntervalSince1970: 1) : nil, boardCount: workspaceBoardCount, listCount: 0)
    }

    private func discoverySlice(_ ids: [Int], page: BoardPageRequest) -> (ids: [Int], cursor: String?) {
        let start = page.beforeID.flatMap { ids.firstIndex(of: $0) }.map { max(0, $0 - page.pageSize) }
            ?? page.cursor.flatMap(Int.init) ?? page.anchorID.flatMap { ids.firstIndex(of: $0) } ?? 0
        let end = page.beforeID.flatMap { ids.firstIndex(of: $0) } ?? min(ids.count, start + page.pageSize)
        return (Array(ids[start..<end]), page.beforeID != nil ? (start > 0 ? String(start) : nil) : (end < ids.count ? String(end) : nil))
    }

    func getWorkspaces() async throws -> [Workspace] {
        fullWorkspaceLoads += 1
        if discoveryEnabled {
            if let discoveryCompatibilityGate { await discoveryCompatibilityGate.wait() }
            if let discoveryCompatibilityError { throw discoveryCompatibilityError }
            return Array(1...1_000).filter { !discoveryArchivedIDs.contains($0) && !discoveryDeletedIDs.contains($0) }.map { discoveryWorkspace($0).details }
        }
        return [
            workspace(id: 5, name: "Personal"),
            workspace(id: 9, name: "Client")
        ]
    }

    func getWorkspace(_ workspaceId: Int) async throws -> Workspace {
        if let editorWorkspaceGate { await editorWorkspaceGate.wait() }
        return workspace(id: workspaceId, name: workspaceId == 9 ? "Client" : "Personal")
    }

    func saveWorkspace(_ workspace: Workspace) async throws -> Workspace {
        guard discoveryEnabled else { return workspace }
        discoveryWorkspaceSaves += 1
        if let discoveryWriteGate { await discoveryWriteGate.wait() }
        if let discoveryWriteError { throw discoveryWriteError }
        var saved = workspace; if saved.id == 0 { saved.id = 1_001 }
        discoveryNames[saved.id] = saved.name
        if var ids = discoveryWorkspaceIDs, !ids.contains(saved.id) {
            ids.append(saved.id)
            discoveryWorkspaceIDs = ids
        }
        return saved
    }
    func archiveWorkspace(_ workspaceId: Int) async throws {
        if discoveryEnabled {
            discoveryWorkspaceArchives += 1
            if let discoveryLifecycleGate { await discoveryLifecycleGate.wait() }
            discoveryArchivedIDs.insert(workspaceId)
        }
    }
    func restoreWorkspace(_ workspaceId: Int) async throws -> Workspace {
        guard discoveryEnabled else { throw TestError.unimplemented }
        discoveryWorkspaceRestores += 1; discoveryArchivedIDs.remove(workspaceId)
        return discoveryWorkspace(workspaceId).details
    }
    func deleteWorkspacePermanently(_ workspaceId: Int) async throws {
        guard discoveryEnabled else { throw TestError.unimplemented }
        discoveryWorkspaceDeletes += 1; discoveryArchivedIDs.remove(workspaceId); discoveryDeletedIDs.insert(workspaceId)
    }

    func getBoards(workspaceId: Int) async throws -> [Board] {
        fullBoardLoads += 1
        if discoveryEnabled {
            return Array(1...1_000).map { board(id: $0, workspaceId: workspaceId, name: "Canonical \($0)") }
        }
        if workspaceId == 9 {
            return [board(id: 7, workspaceId: 9, name: "Client Board")]
        }
        return [board(id: 1, workspaceId: 5, name: "Personal Board")]
    }

    func saveBoard(_ board: Board, workspaceId: Int) async throws -> Board {
        savedBoardIDs.append(board.id)
        if discoveryEnabled, let discoveryWriteGate { await discoveryWriteGate.wait() }
        if discoveryEnabled, let discoveryWriteError { throw discoveryWriteError }
        if let boardSaveError {
            throw boardSaveError
        }
        if discoveryEnabled, board.id == 0 { var saved = board; saved.id = 1_001; return saved }
        return board
    }
    func deleteBoard(_ boardId: Int, workspaceId: Int) async throws {
        discoveryBoardDeletedIDs.insert(boardId)
    }

    func getColumns(boardId: Int, workspaceId: Int) async throws -> [KanbanColumn] {
        fullColumnLoads += 1
        if let columnLoadGate {
            await columnLoadGate.wait()
        }
        if let columnsOverride { return columnsOverride }
        return [column(id: boardId * 10, boardId: boardId, name: workspaceId == 9 ? "Ready" : "Open")]
    }

    func getTasks(options: TaskSearchOptions, workspaceId: Int) async throws -> [KanbanTask] {
        taskReadBoardIDs.append(options.boardId)
        fullTaskLoads += 1
        if let taskLoadGate {
            await taskLoadGate.wait()
        }
        if let taskReadError { throw taskReadError }
        if options.boardId != nil, let scopedTasksOverride { return scopedTasksOverride }
        return (tasksByWorkspace[workspaceId] ?? []).filter { options.boardId == nil || $0.boardId == options.boardId }
    }

    func getWidgetAgendaPage(_ query: WidgetAgendaQuery) async throws -> CollectionPageResponse<KanbanTask> {
        widgetProfileQueries.append(query)
        let source = widgetProfileRows ?? (query.scope == .current
            ? tasksByWorkspace[query.workspaceID ?? 0] ?? [] : tasksByWorkspace.values.flatMap { $0 })
        let rows = source.filter { $0.isActive && $0.finishedAt == nil && ($0.startAt != nil || $0.dueAt != nil) }.map { task in
            var row = task
            row.workspaceId = row.workspaceId ?? query.workspaceID ?? 5
            row.workspaceName = row.workspaceName ?? "Canonical workspace"
            row.boardName = "Canonical \(row.boardId)"
            row.columnName = row.columnName ?? row.category
            row.checklistCount = row.checklistCount ?? row.steps?.count ?? 0
            row.completedChecklistCount = row.completedChecklistCount ?? row.steps?.filter(\.isComplete).count ?? 0
            row.steps = nil
            return row
        }
        if let widgetProfileGate { await widgetProfileGate.wait() }
        if let widgetProfileError { throw widgetProfileError }
        return CollectionPageResponse(items: Array(rows.prefix(20)), nextCursor: rows.count > 20 ? "profile" : nil,
            collectionVersion: "fixture", totalCount: rows.count, isAnchoredWindow: false)
    }

    func getWorkspaceTaskCount(workspaceID: Int) async throws -> Int {
        taskCountRequests.append(workspaceID)
        let result = taskCountOverride ?? tasksByWorkspace[workspaceID]?.filter(\.isActive).count ?? 0
        if let taskCountGate { await taskCountGate.wait() }
        if let taskCountError { throw taskCountError }
        return result
    }

    func getTask(taskId: Int, workspaceId: Int) async throws -> KanbanTask {
        exactTaskRequests.append("\(workspaceId):\(taskId)")
        if let taskLoadGate { await taskLoadGate.wait() }
        if let exactTaskError { throw exactTaskError }
        if let exactTaskOverride { return exactTaskOverride }
        guard let task = tasksByWorkspace[workspaceId]?.first(where: { $0.id == taskId }) else {
            throw APIError.requestFailed(404, "That task is no longer available.")
        }
        return task
    }

    func getTaskMetadata(taskId: Int, workspaceId: Int) async throws -> KanbanTask {
        taskMetadataRequests.append("\(workspaceId):\(taskId)")
        if let taskLinkMetadataGate { await taskLinkMetadataGate.wait() }
        if let taskMetadataGate { await taskMetadataGate.wait() }
        if let exactTaskError { throw exactTaskError }
        if let exactTaskOverride { return exactTaskOverride }
        guard let task = tasksByWorkspace[workspaceId]?.first(where: { $0.id == taskId }) else {
            throw APIError.requestFailed(404, "Task metadata is unavailable.")
        }
        return task
    }

    func saveTask(_ task: KanbanTask, workspaceId: Int) async throws -> KanbanTask {
        saveTaskCalls += 1
        if let saveTaskGate { await saveTaskGate.wait() }
        if let saveTaskError { throw saveTaskError }
        savedTaskWorkspaceId = workspaceId
        var saved = task
        saved.id = task.id == 0 ? 100 : task.id
        if let index = tasksByWorkspace[workspaceId]?.firstIndex(where: { $0.id == saved.id }) {
            tasksByWorkspace[workspaceId]?[index] = saved
        } else {
            tasksByWorkspace[workspaceId, default: []].append(saved)
        }
        return saved
    }

    func moveTask(taskId: Int, request: MoveTaskRequest, workspaceId: Int) async throws -> MoveTaskResult {
        moveRequests.append(MoveRequestRecord(taskId: taskId, request: request, workspaceId: workspaceId))
        if let pickerMoveGate { await pickerMoveGate.wait() }
        if let pickerMoveError { throw pickerMoveError }
        if let controlledMoveResponses {
            return try await controlledMoveResponses.wait(
                taskID: taskId,
                clientMoveId: request.clientMoveId
            )
        }
        if let moveGate {
            await moveGate.wait()
        }
        var task = KanbanTask.blank(boardId: 1, columnName: request.category)
        task.id = taskId
        task.positionKey = 9_999
        if moveProjectionReturnsEmptyRelationships {
            task.steps = []
            task.checklistCount = 0
            task.completedChecklistCount = 0
            task.activityEntries = []
        } else {
            task.steps = nil
        }
        return MoveTaskResult(task: task, affectedTasks: [TaskOrder(id: taskId, category: request.category, positionKey: task.positionKey)], clientMoveId: request.clientMoveId)
    }
    func archiveTask(_ taskId: Int, workspaceId: Int) async throws {
        archiveCalls += 1
        if let removalGate { await removalGate.wait() }
    }
    func deleteTask(_ taskId: Int, workspaceId: Int) async throws {
        deleteCalls += 1
        if let removalGate { await removalGate.wait() }
    }

    func getSteps(taskId: Int, workspaceId: Int) async throws -> [TaskStep] {
        fullStepLoads += 1
        return try await mockSteps(taskId: taskId, workspaceId: workspaceId)
    }

    private func mockSteps(taskId: Int, workspaceId: Int) async throws -> [TaskStep] {
        if let stepsReadError { throw stepsReadError }
        stepsWorkspaceId = workspaceId
        if let stepsOverride { return stepsOverride }
        if let controlledStepResponses {
            return try await controlledStepResponses.wait(taskID: taskId)
        }
        return [TaskStep(id: 1, taskId: taskId, title: "Step", isComplete: false, position: 0, completedAt: nil)]
    }

    func getStepPage(workspaceID: Int, taskID: Int, page: BoardPageRequest) async throws -> TaskStepPage {
        stepPageRequests.append(page)
        let rows = try await mockSteps(taskId: taskID, workspaceId: workspaceID).sorted {
            $0.position == $1.position ? $0.id < $1.id : $0.position < $1.position
        }
        if let stepPageGate { await stepPageGate.wait() }
        if let stepsReadError { throw stepsReadError }
        var start = 0, end = rows.count
        if let cursor = page.cursor { start = Int(cursor) ?? 0 }
        else if let anchor = page.anchorID {
            guard let index = rows.firstIndex(where: { $0.id == anchor }) else { throw APIError.requestFailed(404, "Missing step") }
            start = index
        } else if let before = page.beforeID {
            guard let index = rows.firstIndex(where: { $0.id == before }) else { throw APIError.requestFailed(404, "Missing step") }
            end = index; start = max(0, end - page.pageSize)
        }
        end = min(end, start + page.pageSize)
        return TaskStepPage(items: Array(rows[start..<end]),
            nextCursor: page.beforeID != nil ? (start > 0 ? String(start) : nil) : (end < rows.count ? String(end) : nil),
            collectionVersion: String(stepRevision), totalCount: page.cursor == nil ? rows.count : nil,
            isAnchoredWindow: page.anchorID != nil || page.beforeID != nil,
            stepCounts: page.cursor == nil ? TaskStepPageCounts(completedCount: rows.filter(\.isComplete).count) : nil)
    }

    func getStep(workspaceID: Int, taskID: Int, stepID: Int) async throws -> TaskStep {
        let rows = try await mockSteps(taskId: taskID, workspaceId: workspaceID)
        guard let step = rows.first(where: { $0.id == stepID && $0.taskId == taskID }) else { throw APIError.requestFailed(404, "Missing step") }
        return step
    }

    func appendStep(workspaceID: Int, taskID: Int, request: TaskStepAppendRequest) async throws -> TaskStepAppendReceipt {
        appendStepCalls += 1
        let existing = stepsOverride ?? []
        if let checklistMutationGate { await checklistMutationGate.wait() }
        if let stepAppendError { throw stepAppendError }
        guard request.collectionVersion == String(stepRevision) else { throw APIError.requestFailed(409, "Changed checklist") }
        let saved = TaskStep(id: (existing.map(\.id).max() ?? 0) + 1, taskId: taskID, title: request.title,
            isComplete: false, position: (existing.map(\.position).max() ?? -1) + 1, completedAt: nil)
        if stepsOverride?.allSatisfy({ $0.taskId == taskID }) ?? true { stepsOverride = existing + [saved] }
        stepRevision += 1
        return TaskStepAppendReceipt(step: saved, collectionVersion: String(stepRevision))
    }

    func positionStep(workspaceID: Int, taskID: Int, stepID: Int, request: TaskStepPositionRequest) async throws -> TaskStepAppendReceipt {
        positionStepCalls += 1
        if let checklistMutationGate { await checklistMutationGate.wait() }
        guard request.collectionVersion == String(stepRevision), var rows = stepsOverride,
              let index = rows.firstIndex(where: { $0.id == stepID && $0.taskId == taskID }) else { throw APIError.requestFailed(409, "Changed checklist") }
        let destination = max(0, min(rows.count - 1, index + (request.direction ?? 0)))
        let moved = rows.remove(at: index); rows.insert(moved, at: destination)
        for index in rows.indices { rows[index].position = index }
        stepsOverride = rows; stepRevision += 1
        return TaskStepAppendReceipt(step: rows[destination], collectionVersion: String(stepRevision))
    }

    func saveStep(_ step: TaskStep, workspaceId: Int) async throws -> TaskStep {
        legacyStepSaveCalls += 1
        return try await persistStepFixture(step, workspaceId: workspaceId)
    }

    func setStepCompletion(workspaceID: Int, taskID: Int, stepID: Int, isComplete: Bool) async throws -> TaskStep {
        completionStepCalls += 1
        var current = stepsOverride?.first(where: { $0.id == stepID && $0.taskId == taskID })
            ?? TaskStep(id: stepID, taskId: taskID, title: "Step", isComplete: false, position: 0)
        current.isComplete = isComplete
        current.completedAt = isComplete ? (current.completedAt ?? Date()) : nil
        return try await persistStepFixture(current, workspaceId: workspaceID)
    }

    func renameStep(workspaceID: Int, taskID: Int, stepID: Int, title: String, expectedTitle: String) async throws -> TaskStep {
        renameStepCalls += 1
        var current = stepsOverride?.first(where: { $0.id == stepID && $0.taskId == taskID })
            ?? TaskStep(id: stepID, taskId: taskID, title: expectedTitle, isComplete: false, position: 0)
        guard current.title == expectedTitle else {
            throw APIError.requestFailed(409, "This step was renamed elsewhere. Review the current title before saving your draft.",
                rawBody: #"{"code":"step_title_changed"}"#)
        }
        current.title = title
        return try await persistStepFixture(current, workspaceId: workspaceID)
    }

    private func persistStepFixture(_ step: TaskStep, workspaceId: Int) async throws -> TaskStep {
        saveStepCalls += 1
        if let checklistMutationGate { await checklistMutationGate.wait() }
        if let saveStepGate { await saveStepGate.wait() }
        if saveStepFailureAt == saveStepCalls { throw APIError.requestFailed(503, "Unknown acknowledgement") }
        if let saveStepError { throw saveStepError }
        savedStepWorkspaceId = workspaceId
        var saved = step
        if generatedStepIDs && saved.id == 0 { saved.id = 500 + saveStepCalls }
        savedSteps.append(saved)
        if var rows = stepsOverride, rows.allSatisfy({ $0.taskId == step.taskId }) {
            if let index = rows.firstIndex(where: { $0.id == saved.id }) { rows[index] = saved }
            else { rows.append(saved) }
            stepsOverride = rows.sorted { $0.position == $1.position ? $0.id < $1.id : $0.position < $1.position }
        }
        return saved
    }
    func reorderSteps(taskId: Int, orderedStepIds: [Int]) async throws {
        reorderCalls += 1
        if let checklistMutationGate { await checklistMutationGate.wait() }
    }
    func deleteStep(taskId: Int, stepId: Int, workspaceId: Int) async throws {
        deleteStepCalls += 1
        if let checklistMutationGate { await checklistMutationGate.wait() }
    }
    func getTaskActivityPage(taskId: Int, page: BoardPageRequest, workspaceId: Int) async throws -> CollectionPageResponse<TaskActivityEntry> {
        activityWorkspaceId = workspaceId
        activityPageRequests.append(page)
        if let activityPageError { throw activityPageError }
        let all = (activityByTaskId[taskId] ?? []).sorted {
            $0.createdAt == $1.createdAt ? $0.id > $1.id : $0.createdAt > $1.createdAt
        }
        let offset: Int
        let end: Int
        let more: Bool
        if let before = page.beforeID {
            guard let index = all.firstIndex(where: { $0.id == before }) else { throw APIError.requestFailed(404, "Missing") }
            offset = max(0, index - page.pageSize)
            end = index
            more = offset > 0
        } else {
            offset = page.anchorID.flatMap { id in all.firstIndex { $0.id == id } } ?? 0
            end = min(all.count, offset + page.pageSize)
            more = end < all.count
        }
        return CollectionPageResponse(items: Array(all[offset..<end]), nextCursor: more ? "more" : nil,
            collectionVersion: "fixture", totalCount: all.count, isAnchoredWindow: page.anchorID != nil || page.beforeID != nil)
    }

    func addTaskActivity(taskId: Int, body: String, workspaceId: Int) async throws -> TaskActivityEntry {
        savedActivityWorkspaceId = workspaceId
        savedActivityBody = body
        let entry = TaskActivityEntry(
            id: (activityByTaskId[taskId]?.map(\.id).max() ?? 0) + 1,
            taskId: taskId,
            authorUserProfileId: 1,
            authorDisplayName: "Tester",
            body: body,
            createdAt: Date(timeIntervalSince1970: 1_780_000_100),
            updatedAt: nil,
            deletedAt: nil
        )
        activityByTaskId[taskId, default: []].insert(entry, at: 0)
        return entry
    }

    func updateTaskActivity(taskId: Int, activityId: Int, body: String, workspaceId: Int) async throws -> TaskActivityEntry {
        savedActivityWorkspaceId = workspaceId
        savedActivityBody = body
        let entry = TaskActivityEntry(
            id: activityId,
            taskId: taskId,
            authorUserProfileId: 1,
            authorDisplayName: "Tester",
            body: body,
            createdAt: Date(timeIntervalSince1970: 1_780_000_100),
            updatedAt: Date(timeIntervalSince1970: 1_780_000_200),
            deletedAt: nil
        )
        activityByTaskId[taskId, default: []].removeAll { $0.id == activityId }
        activityByTaskId[taskId, default: []].insert(entry, at: 0)
        return entry
    }

    func deleteTaskActivity(taskId: Int, activityId: Int, workspaceId: Int) async throws {
        savedActivityWorkspaceId = workspaceId
        deletedActivityId = activityId
        activityByTaskId[taskId, default: []].removeAll { $0.id == activityId }
    }

    func getTaskAttachments(taskId: Int, workspaceId: Int) async throws -> [TaskAttachment] {
        fullAttachmentReads += 1
        return attachmentFixtureCount > 0 ? (1...attachmentFixtureCount).reversed().map { attachment(id: $0, taskID: taskId, workspaceID: workspaceId) } : []
    }

    func getTags(workspaceId: Int) async throws -> [TaskTag] {
        fullTagLoads += 1
        if let tagLoadGate {
            await tagLoadGate.wait()
        }
        if let tagLoadError {
            throw tagLoadError
        }
        return tagsByWorkspace[workspaceId] ?? []
    }
    func saveTag(_ tag: TaskTag, workspaceId: Int) async throws -> TaskTag { tag }
    func deleteTag(_ tagId: Int, removeFromTasks: Bool, workspaceId: Int) async throws {
        if let tagDeleteError {
            throw tagDeleteError
        }
        deletedTagID = tagId
        deletedTagWorkspaceID = workspaceId
        deletedTagRemovedFromTasks = removeFromTasks
    }
    func getLists(workspaceId: Int) async throws -> [TaskList] {
        fullListLoads += 1
        return listsByWorkspace[workspaceId] ?? []
    }
    func saveList(_ list: TaskList, workspaceId: Int) async throws -> TaskList { list }
    func deleteList(_ listId: Int, workspaceId: Int) async throws {}
    func getListItems(listId: Int, options: TaskListItemSearchOptions, workspaceId: Int) async throws -> [TaskListItem] {
        fullListItemLoads.append((workspaceId, listId, options.includeCompleted))
        return listItemsByList[listId] ?? []
    }
    func saveListItem(listId: Int, item: TaskListItem, workspaceId: Int) async throws -> TaskListItem { item }
    func deleteListItem(listId: Int, itemId: Int, workspaceId: Int) async throws {}
    func toggleListItem(listId: Int, itemId: Int, isCompleted: Bool, workspaceId: Int) async throws -> TaskListItem { throw TestError.unimplemented }
    func reorderListItems(listId: Int, orderedItemIds: [Int], workspaceId: Int) async throws {}
    func convertListItemToTask(listId: Int, itemId: Int, boardId: Int, columnName: String?, workspaceId: Int) async throws -> KanbanTask { throw TestError.unimplemented }
    func convertTaskToListItem(listId: Int, taskId: Int, workspaceId: Int) async throws -> TaskListItem { throw TestError.unimplemented }
    func getTodayAgenda(_ query: AgendaQuery) async throws -> TodayAgenda { throw TestError.unimplemented }
    func getMyPlateAgenda(_ query: AgendaQuery) async throws -> MyPlateAgenda { throw TestError.unimplemented }
    func getCalendarAgenda(_ query: AgendaQuery) async throws -> CalendarAgenda { throw TestError.unimplemented }
    func getAuthUser() async throws -> KanbanAuthUser { throw TestError.unimplemented }
    func getLinkedIdentities() async throws -> [UserIdentity] { [] }
    func getAccountDeletionSummary() async throws -> AccountDeletionSummary { throw TestError.unimplemented }
    func deleteAccount(_ request: AccountDeletionRequest) async throws -> AccountDeletionResult { throw TestError.unimplemented }
    func startMicrosoftTodoConnect(returnURL: URL) async throws -> ProviderAuthorizeURL { throw TestError.unimplemented }
    func disconnectMicrosoftTodo() async throws -> MicrosoftTodoStatus { throw TestError.unimplemented }
    func getMicrosoftTodoStatus() async throws -> MicrosoftTodoStatus { throw TestError.unimplemented }
    func refreshMicrosoftTodo() async throws -> MicrosoftTodoSnapshot { throw TestError.unimplemented }
    func getMicrosoftTodoLists() async throws -> [MicrosoftTodoList] { [] }
    func getMicrosoftTodoTasks() async throws -> [MicrosoftTodoTask] { [] }
    func setMicrosoftTodoCompleted(listId: String, taskId: String, isCompleted: Bool) async throws -> MicrosoftTodoTask { throw TestError.unimplemented }
    func importMicrosoftTodoTask(listId: String, taskId: String, options: MicrosoftTodoAddOptions) async throws -> KanbanTask { throw TestError.unimplemented }
    func importMicrosoftTodoTasks(_ request: MicrosoftTodoBulkImportRequest) async throws -> MicrosoftTodoBulkResult { throw TestError.unimplemented }
    func chat(_ request: AiChatRequest, workspaceId: Int) async throws -> AiChatResponse { throw TestError.unimplemented }
    func getBillingPlans() async throws -> [BackendBillingPlan] { [] }
    func getBillingStatus(refresh: Bool) async throws -> BackendBillingStatus { throw TestError.unimplemented }
    func getBillingEntitlements(refresh: Bool) async throws -> BackendBillingEntitlements { throw TestError.unimplemented }
    func getBillingUsageSummary(meterCode: String?) async throws -> BillingUsageSummary { throw TestError.unimplemented }
    func quoteAiChatUsage(_ request: AiChatRequest) async throws -> BillingUsageQuoteResponse { throw TestError.unimplemented }
    func createBillingPortal(returnURL: URL) async throws -> BillingPortalResponse { throw TestError.unimplemented }
    func verifyAppleTransaction(signedTransactionInfo: String?, transactionId: String?) async throws -> AppleTransactionVerifyResponse { throw TestError.unimplemented }
}

private func workspace(id: Int, name: String) -> Workspace {
    Workspace(
        id: id,
        name: name,
        description: "",
        slug: name.lowercased(),
        role: "Owner",
        createdAt: nil,
        archivedAt: nil,
        boardCount: 0,
        listCount: 0
    )
}

private func workspaceExportJob(id: UUID, status: String) -> WorkspaceExportJob {
    WorkspaceExportJob(
        id: id,
        workspaceId: 5,
        status: status,
        sizeBytes: 4096,
        errorCode: nil,
        errorMessage: nil,
        createdAt: Date(),
        completedAt: status.lowercased() == "completed" ? Date() : nil,
        expiresAt: Date().addingTimeInterval(3600)
    )
}

private final class WorkspaceExportURLProtocolMock: URLProtocol {
    nonisolated(unsafe) static var requestHandler: ((URLRequest) throws -> (HTTPURLResponse, Data))?

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        guard let handler = Self.requestHandler else {
            XCTFail("Missing workspace export request handler")
            return
        }
        do {
            let (response, data) = try handler(request)
            client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            client?.urlProtocol(self, didLoad: data)
            client?.urlProtocolDidFinishLoading(self)
        } catch {
            client?.urlProtocol(self, didFailWithError: error)
        }
    }

    override func stopLoading() {}
}

private func board(id: Int, workspaceId: Int? = nil, name: String) -> Board {
    Board(
        id: id,
        workspaceId: workspaceId,
        workspaceName: nil,
        name: name,
        notes: nil,
        description: nil,
        createdAt: nil,
        archivedAt: nil,
        tasks: nil
    )
}

private func column(id: Int, boardId: Int, name: String) -> KanbanColumn {
    KanbanColumn(
        id: id,
        boardId: boardId,
        columnName: name,
        position: 0,
        maxTaskLimit: 10,
        width: nil,
        colorHex: nil,
        isArchive: false,
        isCompleted: false,
        isFuture: false
    )
}

private func task(
    id: Int,
    boardId: Int,
    workspaceId: Int,
    workspaceName: String,
    boardName: String? = nil,
    columnName: String? = nil,
    positionKey: Int64 = 0
) -> KanbanTask {
    var task = KanbanTask.blank(boardId: boardId, columnName: columnName ?? "Open")
    task.id = id
    task.title = "Task \(id)"
    task.category = columnName ?? "Open"
    task.positionKey = positionKey
    task.workspaceId = workspaceId
    task.workspaceName = workspaceName
    task.boardName = boardName
    task.columnName = columnName
    return task
}

private func widgetTask(id: Int) -> KanbanTask {
    var value = task(
        id: id,
        boardId: 1,
        workspaceId: 5,
        workspaceName: "Personal",
        boardName: "Board",
        columnName: "Ready"
    )
    value.dueAt = Date().addingTimeInterval(3_600)
    return value
}

@MainActor
private func testConfiguration(billingMode: BillingMode) -> AppConfiguration {
    var configuration = isolatedWorkspaceConfiguration
    configuration.billing.isEnabled = billingMode != .disabled
    configuration.billing.mode = billingMode
    return configuration
}

@MainActor
private func koraConversationDetail(
    id: Int64,
    workspaceId: Int = 5,
    title: String,
    user: String? = nil,
    assistant: String? = nil
) -> AiConversationDetail {
    let createdAt = Date(timeIntervalSince1970: 1_750_000_000)
    var messages: [AiConversationMessage] = []
    if let user {
        messages.append(AiConversationMessage(
            id: id * 10 + 1,
            conversationId: id,
            role: .user,
            content: user,
            createdAt: createdAt
        ))
    }
    if let assistant {
        messages.append(AiConversationMessage(
            id: id * 10 + 2,
            conversationId: id,
            role: .assistant,
            content: assistant,
            createdAt: createdAt.addingTimeInterval(1)
        ))
    }
    return AiConversationDetail(
        id: id,
        workspaceId: workspaceId,
        boardId: nil,
        title: title,
        createdAt: createdAt,
        updatedAt: createdAt.addingTimeInterval(1),
        lastMessageAt: createdAt.addingTimeInterval(1),
        messages: messages
    )
}

@MainActor
private func koraBillingOverview(
    aiAllowed: Bool,
    aiCredits: BillingAiCredits? = nil
) -> BillingOverview {
    BillingOverview(
        plans: [],
        status: nil,
        entitlements: BackendBillingEntitlements(
            productCode: aiAllowed ? "personal" : "free",
            accountId: "kora-tests",
            planCode: aiAllowed ? "personal_monthly" : "free",
            subscriptionStatus: aiAllowed ? "active" : "inactive",
            features: [
                "workspace_access": .bool(true),
                "ai_assistant": .bool(aiAllowed)
            ]
        ),
        usageSummary: nil,
        storageUsage: nil,
        aiCredits: aiCredits
    )
}

@MainActor
private func koraNormalizedCredits(remaining: Int) -> BillingAiCredits {
    BillingAiCredits(
        aiEnabled: true,
        monthlyIncludedAmount: 100,
        monthlyIncludedRemaining: remaining,
        purchasedRemaining: 0,
        bonusRemaining: 0,
        otherRemaining: 0,
        used: 100 - remaining,
        reserved: 0,
        totalRemaining: remaining,
        refreshesAt: nil
    )
}

@MainActor
private func koraBillingUsageSummary(
    remaining: Int,
    monthlyIncludedAmount: Int
) throws -> BillingUsageSummary {
    let data = Data(
        """
        {
          "productCode": "personal",
          "accountId": "kora-tests",
          "meterCode": "ai_credits",
          "granted": \(monthlyIncludedAmount),
          "used": \(monthlyIncludedAmount - remaining),
          "reserved": 0,
          "remaining": \(remaining),
          "breakdown": {
            "monthlyIncluded": {
              "originalAmount": \(monthlyIncludedAmount),
              "remainingAmount": \(remaining),
              "grantCount": 1
            },
            "purchasedTopUp": {
              "originalAmount": 0,
              "remainingAmount": 0,
              "grantCount": 0
            },
            "promo": {
              "originalAmount": 0,
              "remainingAmount": 0,
              "grantCount": 0
            },
            "adminGrant": {
              "originalAmount": 0,
              "remainingAmount": 0,
              "grantCount": 0
            },
            "other": {
              "originalAmount": 0,
              "remainingAmount": 0,
              "grantCount": 0
            },
            "totalActive": {
              "originalAmount": \(monthlyIncludedAmount),
              "remainingAmount": \(remaining),
              "grantCount": 1
            }
          }
        }
        """.utf8
    )
    return try JSONDecoder().decode(BillingUsageSummary.self, from: data)
}

private enum TestError: Error {
    case unimplemented
}
