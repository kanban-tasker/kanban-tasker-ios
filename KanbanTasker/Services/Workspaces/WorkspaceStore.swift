import Foundation
import Observation
import OSLog

/// Receipts belong to one editor open; raw draft values stay in the view.
struct TaskEditorSaveReceipt {
    let accountGeneration: UInt
    let openID: UUID
    let workspaceID: Int
    let originalTaskID: Int
    var taskID: Int?
    let submittedSteps: [TaskStep]
    var acknowledgedSteps: [Int: TaskStep] = [:]
    var hasUnidentifiedCreate = false
    var isReconciled = false
}

struct KanbanDropTrace: Equatable, Sendable {
    let token: Int
    let taskID: Int
    let startUptime: TimeInterval
}

@MainActor
enum KanbanDropDiagnostics {
    private static var nextToken = 0

    static func begin(
        taskID: Int,
        sourceColumnID: Int
    ) -> KanbanDropTrace {
        makeTrace(
            taskID: taskID,
            event: "source.initial",
            details: "sourceColumn=\(sourceColumnID)"
        )
    }

    private static func makeTrace(
        taskID: Int,
        event: String,
        details: String
    ) -> KanbanDropTrace {
        nextToken += 1
        let trace = KanbanDropTrace(
            token: nextToken,
            taskID: taskID,
            startUptime: ProcessInfo.processInfo.systemUptime
        )
        record(
            event,
            trace: trace,
            details: details
        )
        return trace
    }

    static func record(
        _ event: String,
        trace: KanbanDropTrace?,
        details: String = ""
    ) {
        #if DEBUG
        guard let trace else { return }
        let elapsedMilliseconds = (
            ProcessInfo.processInfo.systemUptime - trace.startUptime
        ) * 1_000
        let suffix = details.isEmpty ? "" : " \(details)"
        let line = String(
            format: "[DragTiming] token=%d deltaMs=%.3f event=%@ task=%d%@",
            trace.token,
            elapsedMilliseconds,
            event,
            trace.taskID,
            suffix
        )
        logger.notice("\(line, privacy: .public)")
        #endif
    }

    static func optimisticMoveApplied(
        trace: KanbanDropTrace?,
        destinationColumnID: Int
    ) {
        record(
            "store.optimistic.applied",
            trace: trace,
            details: "destinationColumn=\(destinationColumnID)"
        )
    }

    static func cardRendered(
        trace: KanbanDropTrace,
        columnID: Int,
        index: Int
    ) {
        record(
            "view.destination.rendered",
            trace: trace,
            details: "destinationColumn=\(columnID) index=\(index)"
        )
    }

    #if DEBUG
    private static let logger = Logger(
        subsystem: "com.johnsontech.kanbantasker",
        category: "DragTiming"
    )
    #endif
}

enum WorkspaceAccessState: Equatable, Sendable {
    case available
    case subscriptionRequired(message: String)
    case billingUnavailable(BillingAvailabilityIssue)
}

enum WidgetAgendaAccessState: Equatable, Sendable {
    case allowed
    case checking(message: String)
    case unavailable(message: String)
    case subscriptionRequired(message: String)
}

enum WorkspaceBootstrapState: Equatable, Sendable {
    case idle
    case loading
    case ready
    case failed(message: String)
}

enum HostedWorkspaceRevalidationState: Equatable, Sendable {
    case idle
    case checking
    case failed(message: String)
}

enum TaskEditorPresentationMode: Equatable, Sendable {
    case create
    case edit(taskID: Int)

    var title: String {
        switch self {
        case .create:
            "New Task"
        case .edit:
            "Task Details"
        }
    }
}

struct TaskEditorWorkspaceData: Equatable {
    var workspaceId: Int
    var workspaceName: String
    var boards: [Board]
    var columnsByBoard: [Int: [KanbanColumn]]
    var tagCatalog: [TaskTag]
    var taskLists: [TaskList]
    var isLoading: Bool = false
    var errorMessage: String?
}

private struct TaskMoveTransaction {
    let id: UUID
    let task: KanbanTask
    let dropTrace: KanbanDropTrace?
    let accountGeneration: UInt
    let api: any KanbanAPIProviding
    let workspaceId: Int
    let placement: TaskDropPlacement
    let request: MoveTaskRequest
    let sourceScope: String
    let destinationScope: String
    let previousSourceOrder: [Int]?
    let previousDestinationOrder: [Int]?
}

private struct HostedWorkspaceRevalidationFlight {
    let id: UUID
    let billingRevision: Int
    let accountGeneration: UInt
    let authorizedWhile: (@MainActor @Sendable () -> Bool)?
    let task: Task<Bool, Never>
}

private struct AttachmentUploadOperationContext {
    let accountGeneration: UInt
    let taskOpenID: UUID?
    let ownerIdentity: String
    let accountIdentity: String
    let isHosted: Bool
    let api: any KanbanAPIProviding
    let taskID: Int
    let workspaceID: Int
}

/// A lost completion may already have committed. Only the completion endpoint's
/// explicit expiry permits a retry to accept a different reservation.
private struct AttachmentCompletionExpiry: Decodable {
    private enum Keys: String, CodingKey { case code, status, extensions }

    init(from decoder: Decoder) throws {
        let problem = try APIProblemDetails(from: decoder)
        let root = try decoder.container(keyedBy: Keys.self)
        var fields = [root]
        if root.contains(.extensions) {
            fields.append(try root.nestedContainer(keyedBy: Keys.self, forKey: .extensions))
        }
        // ProblemDetails normally prefers top-level fields. For this decision
        // reject contradictory or null fields rather than choosing one.
        guard problem.code == "upload_expired", fields.allSatisfy({ values in
            (!values.contains(.code) || (try? values.decode(String.self, forKey: .code)) == "upload_expired") &&
            (!values.contains(.status) || (try? values.decode(Int.self, forKey: .status)) == 410)
        }) else {
            throw DecodingError.dataCorrupted(.init(codingPath: decoder.codingPath,
                                                    debugDescription: "Unconfirmed attachment expiry"))
        }
    }

    static func confirmed(by error: APIError) -> Bool {
        guard error.statusCode == 410, let body = error.rawBody else { return false }
        return (try? JSONDecoder().decode(Self.self, from: Data(body.utf8))) != nil
    }
}

@MainActor
@Observable
final class WorkspaceStore {
    // Avoid synthesized isolated teardown on early iOS 26 runtimes (swift#88036).
    // Account/workspace cleanup remains in the explicit lifecycle operations.
    nonisolated deinit {}

    private static let selectedWorkspaceDefaultsKey = "WorkspaceSelection.SelectedWorkspaceId"
    private static let agendaAcrossWorkspacesDefaultsKey = "Agenda.ShowAcrossWorkspaces"
    @TaskLocal private static var accountOperationGeneration: UInt?

    var configuration: AppConfiguration
    var authService: AuthService
    var api: KanbanAPIProviding
    var isSignedIn: Bool
    var hasCompletedAuthRestore = false
    var workspaceBootstrapState: WorkspaceBootstrapState = .idle
    // Only an authoritative limit on the default-workspace command suppresses
    // future onboarding writes. Never share a denial across owners/selections.
    private struct DefaultWorkspaceLimit {
        let owner: String
        let selection: UInt
        let error: APIError
        let id = UUID()
    }
    private var defaultWorkspaceLimit: DefaultWorkspaceLimit?
    private var currentDefaultWorkspaceLimit: DefaultWorkspaceLimit? {
        guard let limit = defaultWorkspaceLimit, limit.owner == hostedStartupOwnerIdentity,
              limit.selection == workspaceSelectionGeneration else { return nil }
        return limit
    }
    var requestedAppPage: AppPage?
    var workspaces: [Workspace] = []
    var workspaceCatalog: [Workspace] = []
    var selectedWorkspaceId: Int = UserDefaults.standard.integer(forKey: WorkspaceStore.selectedWorkspaceDefaultsKey) {
        didSet {
            if selectedWorkspaceId != oldValue { departingBoardMoves.invalidate() }
        }
    }
    var boards: [Board] = []
    private var boardCount: Int?
    private var boardCountOwnerIdentity: String?
    @ObservationIgnored private var boardCountRead = UUID()
    private var taskCount: Int?
    private var taskCountOwnerIdentity: String?
    private var taskCountRevision: Int?
    @ObservationIgnored private var taskCountRead = UUID()
    @ObservationIgnored private var taskCountLoadingKey: String?
    var columnsByBoard: [Int: [KanbanColumn]] = [:]
    var tasks: [KanbanTask] = []
    // A confirmed hard delete cannot be undone by a stale page. Keep only IDs
    // deleted locally in this account session, never whole tasks or archive events.
    private var deletedTaskIDs: [Int: Set<Int>] = [:]

    func taskWasDeleted(_ id: Int, workspaceID: Int) -> Bool {
        deletedTaskIDs[workspaceID]?.contains(id) == true
    }

    func remainingTaskRows(_ rows: [KanbanTask], workspaceID: Int? = nil) -> [KanbanTask] {
        guard !deletedTaskIDs.isEmpty else { return rows }
        return rows.filter { !taskWasDeleted($0.id, workspaceID: $0.workspaceId ?? workspaceID ?? selectedWorkspaceId) }
    }
    var tagCatalog: [TaskTag] = []
    var taskLists: [TaskList] = []
    var listItemsByList: [Int: [TaskListItem]] = [:]
    var selectedListId: Int = 0
    var selectedBoardId: Int = 0 {
        didSet { if selectedBoardId != oldValue { boardSelectionGeneration &+= 1 } }
    }
    var isLoading = false
    var errorMessage: String?
    var signInNoticeMessage: String?
    var signInAccessIssue: EnvironmentAccessIssue?
    var workspaceAccessState: WorkspaceAccessState = .available
    var hasCompletedInitialAccessCheck = false
    private(set) var hostedWorkspaceValidationRevision: Int?
    // Presentation evidence only; never authorizes a workspace operation.
    private var verifiedTodayScope: (session: String, workspace: Int, billingRevision: Int)?
    private(set) var hostedWorkspaceRevalidationState: HostedWorkspaceRevalidationState = .idle
    var showAgendaAcrossWorkspaces = UserDefaults.standard.bool(forKey: WorkspaceStore.agendaAcrossWorkspacesDefaultsKey)
    private(set) var taskDataRevision = 0
    private(set) var workspaceLifecycleRevision = 0
    let workspaceDiscovery = DiscoveryCatalogViewport<DiscoveryWorkspace>()
    let boardDiscovery = DiscoveryCatalogViewport<DiscoveryBoard>()
    private(set) var discoveryMutationRevision = 0
    private var discoveredWorkspace: Workspace?
    private var discoveredBoard: Board?
    @ObservationIgnored private var workspaceDiscoverySelectionRead = UUID()
    @ObservationIgnored private var boardDiscoverySelectionRead = UUID()
    @ObservationIgnored private var workspaceDiscoveryPointID: Int?
    @ObservationIgnored private var boardDiscoveryPointID: Int?
    private var discoveryWritesInFlight: Set<String> = []
    private var unconfirmedDiscoveryWrites: Set<String> = []
    @ObservationIgnored private var workspaceOnboardingFlight: (id: UUID, key: String, task: Task<Void, Error>)?
    @ObservationIgnored var workspaceEnsureNow: @MainActor () -> Date = { Date() }
    @ObservationIgnored var workspaceEnsureDelay: @MainActor (TimeInterval) async throws -> Void = {
        try await Task.sleep(for: .seconds($0))
    }
    @ObservationIgnored let departingBoardMoves = DepartingBoardMoves()
    private(set) var hasPendingAccountDeletion = false
    @ObservationIgnored private(set) var accountSessionGeneration: UInt = 0 {
        didSet {
            workspaceOnboardingFlight?.task.cancel()
            workspaceOnboardingFlight = nil
            departingBoardMoves.invalidate()
            deletedTaskIDs.removeAll()
            hasPendingAccountDeletion = false
        }
    }
    @ObservationIgnored private(set) var workspaceLoadGeneration: UInt = 0
    @ObservationIgnored private var workspaceSelectionGeneration: UInt = 0
    @ObservationIgnored private var boardSelectionGeneration: UInt = 0
    @ObservationIgnored private var activeWorkspaceLoadID: UUID?
    @ObservationIgnored private var activeWorkspaceBootstrapID: UUID?
    @ObservationIgnored private var authenticationRestoreFlight: (id: UUID, task: Task<Void, Never>)?
    @ObservationIgnored private var activeAccountAccessRecovery: AccountAccessRecovery?
    @ObservationIgnored private var authenticationAttemptGeneration: UInt = 0
    @ObservationIgnored private var handledEnvironmentRestrictionGeneration: UInt?
    @ObservationIgnored private var authServiceGeneration: UInt = 0
    @ObservationIgnored private var hostedWorkspaceRevalidationFlight: HostedWorkspaceRevalidationFlight?
    @ObservationIgnored private var widgetSnapshotGeneration: UInt = 0
    @ObservationIgnored var pendingDueTaskLinkID: UUID?
    @ObservationIgnored var widgetAgendaAccessState: WidgetAgendaAccessState = .allowed
    @ObservationIgnored let widgetSnapshotWriter: any WidgetAgendaSnapshotWriting
    @ObservationIgnored var widgetBoardLabelOwner: String?
    @ObservationIgnored var widgetBoardLabels: [Int: String] = [:]
    @ObservationIgnored var widgetBoardLabelFailedOwner: String?
    @ObservationIgnored var deferredWidgetRefresh: (id: UUID, owner: String, task: Task<Void, Never>)?
    @ObservationIgnored var hostedWidgetSnapshot: WidgetAgendaSnapshot?
    @ObservationIgnored var hostedWidgetSnapshotOwner: String?
    var selectedTask: KanbanTask?
    var selectedTaskSteps: [TaskStep] = []
    let stepCatalogViewport = TaskStepCatalogViewport()
    let stepOrderCatalogViewport = TaskStepCatalogViewport()
    private var activeStepMutationID: UUID?
    private let stepMutations = TaskStepMutationCoordinator()
    private var legacyStepTitleBaselines: [Int: String] = [:]
    var selectedTaskWorkspaceId: Int = 0
    var selectedTaskWorkspaceName: String?
    var selectedTaskWorkspaceData: TaskEditorWorkspaceData?
    private(set) var taskEditorSaveReceipt: TaskEditorSaveReceipt?
    let editorCatalogViewport = TaskEditorCatalogViewport()
    let editorTagCatalogViewport = TaskEditorTagCatalogViewport()
    let visibleTagMetadata = VisibleTagMetadataCoordinator()
    private(set) var tagMetadataRevision: UInt = 0
    private var tagCount: Int?
    private var tagCountWorkspaceID = 0
    private var tagCountOwnerIdentity: String?
    var hostedTagCount: Int? {
        tagCountOwnerIdentity == hostedTagOwnerIdentity && tagCountWorkspaceID == selectedWorkspaceId ? tagCount : nil
    }
    @ObservationIgnored private var tagCountRead = UUID()
    var isTaskEditorPresented = false
    private(set) var isPreparingTaskCreation = false
    @ObservationIgnored private var taskCreationIntent = UUID()
    @ObservationIgnored private(set) var taskCreationFlight: Task<Void, Never>?
    var taskEditorPresentationMode: TaskEditorPresentationMode = .create
    let agendaChecklist = AgendaChecklistCache()
    private(set) var checklistPreviewReceipt: ChecklistPreviewReceipt?

    struct ChecklistPreviewReceipt: Equatable {
        let id = UUID()
        let workspaceID: Int
        let taskID: Int
    }

    var workspaceSessionIdentity: String {
        "\(configuration.apiBaseURL.absoluteString):\(authService.currentUser?.id ?? 0):\(authService.sessionGeneration):\(accountSessionGeneration):\(ObjectIdentifier(api as AnyObject))"
    }

    var agendaChecklistIdentity: String { workspaceSessionIdentity }

    func refreshAgendaChecklistPreviews() {
        guard agendaChecklist.owner == agendaChecklistIdentity else { return }
        agendaChecklist.refreshCachedPreviews(revision: taskDataRevision)
    }

    func checklistPreviewSummary(for task: KanbanTask) -> (total: Int, completed: Int)? {
        guard isSignedIn, agendaChecklist.owner == agendaChecklistIdentity else { return nil }
        return agendaChecklist.summary(for: .init(
            workspaceID: task.workspaceId ?? selectedWorkspaceId, taskID: task.id))
    }

    func configureAgendaChecklist() {
        let identity = agendaChecklistIdentity
        let operationAPI = api

        agendaChecklist.configure(
            owner: identity,
            read: { [weak self] key, limit in
                guard self?.agendaChecklistIdentity == identity else { throw CancellationError() }

                let value = try await operationAPI.getStepPage(
                    workspaceID: key.workspaceID,
                    taskID: key.taskID,
                    page: BoardPageRequest(pageSize: limit)
                )

                guard self?.agendaChecklistIdentity == identity else { throw CancellationError() }
                return value
            },
            save: { [weak self] key, step in
                guard let self, self.agendaChecklistIdentity == identity else { throw CancellationError() }

                let saved = try await self.setChecklistCompletion(step, workspaceID: key.workspaceID,
                    isComplete: step.isComplete, operationAPI: operationAPI)

                guard self.agendaChecklistIdentity == identity else { throw CancellationError() }
                guard saved.id == step.id, saved.taskId == key.taskID else {
                    throw APIError.requestFailed(502, "The saved checklist item could not be confirmed.")
                }

                // Do not turn a three-row preview into an authoritative complete checklist.
                // Agenda/editor owners reconcile their own counts through normal invalidation.
                self.markTaskDataChanged()
                self.checklistPreviewReceipt = ChecklistPreviewReceipt(
                    workspaceID: key.workspaceID, taskID: key.taskID)
                return saved
            }
        )
    }

    var selectedTaskAttachments: [TaskAttachment] = []
    let attachmentCatalogViewport = TaskAttachmentCatalogViewport()
    private(set) var completedAttachmentReceipts: [UUID: TaskAttachment] = [:]
    var attachmentUploadRows: [TaskAttachmentUploadRow] = []
    var isLoadingTaskAttachments = false
    var taskAttachmentErrorMessage: String?
    var selectedTaskActivityEntries: [TaskActivityEntry] = []
    var isLoadingSelectedTaskActivity = false
    var selectedTaskActivityErrorMessage: String?
    private(set) var selectedTaskActivityWindow: TaskActivityWindow?
    @ObservationIgnored private var activeTaskOpenID: UUID?
    @ObservationIgnored private var activeTaskEditorSaveOpenID: UUID?
    @ObservationIgnored private var selectedTaskAttachmentLoadID: UUID?
    @ObservationIgnored private var selectedTaskActivityLoadID: UUID?
    private var optimisticTaskOrders: [String: [Int]] = [:]
    @ObservationIgnored private var activeTaskMoveIDs: [Int: UUID] = [:]
    @ObservationIgnored private var activeTaskMoveScopes: [String: UUID] = [:]
    var isSeedingLoadTestData = false
    var loadTestSeedMessage: String?
    @ObservationIgnored var activeLoadTestSeedID: UUID?
    #if DEBUG
    var isSeedingAppStoreDemo = false
    var appStoreDemoSeedMessage: String?
    @ObservationIgnored var activeAppStoreDemoSeedID: UUID?
    #endif
    @ObservationIgnored var willSignOut: (() async -> Void)?
    @ObservationIgnored var didDeleteAccount: (() -> Void)?
    @ObservationIgnored private let attachmentTransferClient: AttachmentTransferClient
    @ObservationIgnored private let deletionRecoveryAccountLoader: @MainActor (URL) async throws -> Int?
    // Retry can become available without changing the row (access restored
    // or a canceled completion settling). SwiftUI must observe both inputs.
    private var attachmentUploadTasks: [UUID: Task<Void, Never>] = [:]
    @ObservationIgnored private var attachmentUploadContexts: [UUID: AttachmentUploadOperationContext] = [:]
    // Only retryable work owns a picker copy. Published rows and receipts carry metadata only.
    @ObservationIgnored private var stagedAttachmentUploads: [UUID: StagedAttachmentUpload] = [:]
    @ObservationIgnored private var uncertainAttachmentCompletions: Set<UUID> = []
    private var taskAttachmentAccess: BillingFeatureAccess = .checking

    private enum AttachmentAccessInterruption: Error { case awaitingVerification }

    func reconcileTaskAttachmentAccess(_ access: BillingFeatureAccess) {
        if access == .requiresPersonal {
            clearTaskAttachmentState()
        }
        taskAttachmentAccess = access
        // In-flight requests may finish, but no subsequent upload phase is
        // issued until access is allowed. Failed sources remain retryable.
    }

    private func ensureAttachmentAccess() throws {
        guard taskAttachmentAccess == .allowed,
              !usesBoundedDiscoveryCatalogs || !attachmentCatalogViewport.hasLostAuthority else {
            throw AttachmentAccessInterruption.awaitingVerification
        }
    }

    init(
        configuration: AppConfiguration = .current,
        widgetSnapshotWriter: any WidgetAgendaSnapshotWriting = WidgetAgendaSnapshotFileWriter(),
        deletionRecoveryAccountLoader: @escaping @MainActor (URL) async throws -> Int? = AccountDeletionReceiptStore.latestAccountID,
        attachmentTransferClient: AttachmentTransferClient = AttachmentTransferClient()
    ) {
        self.attachmentTransferClient = attachmentTransferClient
        self.configuration = configuration
        self.widgetSnapshotWriter = widgetSnapshotWriter
        self.deletionRecoveryAccountLoader = deletionRecoveryAccountLoader
        let auth = Self.makeAuthService(configuration)
        authService = auth
        api = KanbanAPIClient(baseURL: configuration.apiBaseURL, authService: auth)
        isSignedIn = auth.isAuthenticated
        installTerminalSessionHandler(on: auth)
        #if os(iOS) && canImport(WatchConnectivity)
        if let coordinator = widgetSnapshotWriter as? PhoneWatchAgendaCoordinator {
            coordinator.onTaskDetailRequested = { [weak self] request in
                guard let self else { throw CancellationError() }
                return try await readWatchTaskDetail(request)
            }
        }
        #endif
    }

    func readWatchTaskDetail(_ request: WatchTaskDetailRequest) async throws -> WatchTaskDetailPage {
        guard request.isValid, let owner = hostedTagOwnerIdentity,
              authService.isAuthenticated, let snapshotOwner = hostedWidgetSnapshotOwner,
              snapshotOwner == hostedWidgetSnapshotIdentity,
              hostedWidgetSnapshot?.tasks.contains(where: {
                  $0.id == request.taskID && $0.workspaceId == request.workspaceID
              }) == true else { throw CancellationError() }
        let operationAPI = api
        let verifyOwner = { [self] in
            try Task.checkCancellation()
            guard hostedTagOwnerIdentity == owner, authService.isAuthenticated,
                  hostedWidgetSnapshotOwner == snapshotOwner, hostedWidgetSnapshotIdentity == snapshotOwner,
                  ObjectIdentifier(api as AnyObject) == ObjectIdentifier(operationAPI as AnyObject) else {
                throw CancellationError()
            }
        }
        try verifyOwner()
        let pageRequest = BoardPageRequest(pageSize: 50, anchorID: request.anchorStepID, beforeID: request.beforeStepID)
        let page = try await operationAPI.getStepPage(workspaceID: request.workspaceID, taskID: request.taskID, page: pageRequest)
        try verifyOwner()
        try TaskStepCatalogViewport.validate(page, page: pageRequest, taskID: request.taskID)
        guard let total = page.totalCount, let counts = page.stepCounts else {
            throw WatchTaskDetailError.invalidResponse
        }
        let result = WatchTaskDetailPage(request: request, items: page.items.map {
            WidgetChecklistItemSnapshot(id: $0.id, title: $0.title, isComplete: $0.isComplete, position: $0.position)
        }, totalCount: total, completedCount: counts.completedCount,
            collectionVersion: page.collectionVersion,
            hasMore: request.beforeStepID != nil ? !page.items.isEmpty : page.nextCursor != nil,
            hasPrevious: request.beforeStepID != nil ? page.nextCursor != nil : request.anchorStepID != nil)
        try result.validate(for: request)
        return result
    }

    var isAuthenticated: Bool {
        isSignedIn
    }

    var selectedBoard: Board? {
        if usesBoundedDiscoveryCatalogs, boardDiscovery.hasLostAuthority { return nil }
        if let discoveredBoard, discoveredBoard.id == selectedBoardId,
           !usesBoundedDiscoveryCatalogs || discoveredBoard.workspaceId == selectedWorkspaceId { return discoveredBoard }
        if usesBoundedDiscoveryCatalogs { return boards.first { $0.id == selectedBoardId && $0.workspaceId == selectedWorkspaceId } }
        return boards.first { $0.id == selectedBoardId } ?? boards.first
    }

    var selectedWorkspace: Workspace? {
        if usesBoundedDiscoveryCatalogs, workspaceDiscovery.hasLostAuthority { return nil }
        if let discoveredWorkspace, discoveredWorkspace.id == selectedWorkspaceId { return discoveredWorkspace }
        if usesBoundedDiscoveryCatalogs { return workspaces.first { $0.id == selectedWorkspaceId } }
        return workspaces.first { $0.id == selectedWorkspaceId } ?? workspaces.first
    }

    var usesBoundedDiscoveryCatalogs: Bool { isSignedIn && configuration.authMode != .localDevelopment }

    var retainsCompleteTaskCompatibility: Bool {
        guard usesBoundedDiscoveryCatalogs else { return true }
        #if DEBUG
        return AppStoreScreenshotRoute.resolve() != nil || AppStorePreviewMode.resolve() != nil
        #else
        return false
        #endif
    }

    private var hostedStartupOwnerIdentity: String? {
        guard let account = hostedTagOwnerIdentity else { return nil }
        return "\(account):\(ObjectIdentifier(authService as AnyObject)):\(ObjectIdentifier(api as AnyObject))"
    }

    var hostedBoardCount: Int? {
        guard let owner = aiBoardScopeIdentity, boardCountOwnerIdentity == owner else { return nil }
        return boardCount
    }

    var shouldShowWorkspaceLoading: Bool {
        if usesBoundedDiscoveryCatalogs { return isLoading && selectedWorkspace == nil }
        return isLoading && boards.isEmpty
    }

    func loadHostedBoardCount() async {
        guard usesBoundedDiscoveryCatalogs, let owner = aiBoardScopeIdentity, hostedBoardCount == nil else { return }
        let workspace = selectedWorkspaceId
        let operationAPI = api
        let read = UUID()
        boardCountRead = read
        do {
            let result = try await operationAPI.getBoardDiscoveryPage(workspaceID: workspace, query: "", archive: .all,
                page: BoardPageRequest(pageSize: 1))
            guard aiBoardScopeIdentity == owner, boardCountRead == read else { return }
            guard let total = result.totalCount, total >= 0 else {
                throw APIError.requestFailed(502, "Board count could not be reconciled.")
            }
            boardCount = total
            boardCountOwnerIdentity = owner
        } catch {
            guard aiBoardScopeIdentity == owner, boardCountRead == read else { return }
            if isDiscoveryAuthorityFailure(error) {
                boardCount = nil
                boardDiscovery.denyAuthority()
                discoveredBoard = nil
            }
        }
    }

    // A missing selection or an empty filtered page isn't evidence of an empty workspace.
    var canOfferFirstBoard: Bool {
        guard selectedWorkspaceId > 0, selectedWorkspace?.id == selectedWorkspaceId,
              !isLoading, !isWorkspaceAccessLocked, selectedBoard == nil else { return false }
        guard usesBoundedDiscoveryCatalogs else {
            return configuration.authMode == .localDevelopment && boards.isEmpty
        }
        return authService.isAuthenticated && hostedBoardCount == 0 && boardDiscovery.items.isEmpty
            && (boardDiscovery.counts?.activeCount ?? 0) == 0 && (boardDiscovery.counts?.archivedCount ?? 0) == 0
            && canWriteDiscovery(kind: .board, id: 0, account: accountSessionGeneration)
    }

    var canStartTask: Bool {
        guard usesBoundedDiscoveryCatalogs else { return !boards.isEmpty }
        return !isPreparingTaskCreation && authService.isAuthenticated && !isWorkspaceAccessLocked
            && !boardDiscovery.hasLostAuthority && selectedWorkspaceId > 0
            && selectedBoard?.workspaceId == selectedWorkspaceId
    }

    var hostedTaskCount: Int? {
        guard let owner = hostedTaskCountIdentity, taskCountOwnerIdentity == owner,
              taskCountRevision == taskDataRevision else { return nil }
        return taskCount
    }

    var hostedTaskCountIdentity: String? {
        guard let owner = aiBoardScopeIdentity else { return nil }
        return "\(owner):\(ObjectIdentifier(authService as AnyObject)):\(workspaceLoadGeneration)"
    }

    func loadHostedTaskCount() async {
        guard let owner = hostedTaskCountIdentity, hostedTaskCount == nil else { return }
        let operationAPI = api
        let workspaceID = selectedWorkspaceId
        let revision = taskDataRevision
        let key = "\(owner):\(revision)"
        guard taskCountLoadingKey != key else { return }
        taskCountLoadingKey = key
        defer {
            if taskCountLoadingKey == key { taskCountLoadingKey = nil }
        }
        let read = UUID()
        taskCountRead = read
        do {
            let count = try await operationAPI.getWorkspaceTaskCount(workspaceID: workspaceID)
            try Task.checkCancellation()
            guard hostedTaskCountIdentity == owner, taskDataRevision == revision, taskCountRead == read else { return }
            guard count >= 0 else { throw APIError.requestFailed(502, "Task count could not be reconciled.") }
            taskCount = count
            taskCountOwnerIdentity = owner
            taskCountRevision = revision
        } catch {
            guard hostedTaskCountIdentity == owner, taskDataRevision == revision, taskCountRead == read else { return }
            if error is AuthError || (error as? APIError)?.statusCode.map({ [401, 402, 403, 404].contains($0) }) == true {
                taskCount = nil
            }
        }
    }

    var hostedTagOwnerIdentity: String? {
        guard usesBoundedDiscoveryCatalogs, let user = authService.currentUser else { return nil }
        return "\(configuration.apiBaseURL.absoluteString):\(user.id):\(authService.sessionGeneration):\(accountSessionGeneration)"
    }

    var aiBoardScopeIdentity: String? {
        guard authService.isAuthenticated, let account = hostedTagOwnerIdentity,
              selectedWorkspaceId > 0 else { return nil }
        return "\(account):\(ObjectIdentifier(api as AnyObject)):\(selectedWorkspaceId)"
    }

    func aiBoardScopeAPI(matching identity: String) -> (any TaskEditorCatalogAPIProviding)? {
        guard aiBoardScopeIdentity == identity else { return nil }
        return OwnedAiBoardScopeAPI(api: api, workspaceID: selectedWorkspaceId) { [weak self] in
            guard self?.aiBoardScopeIdentity == identity else { throw CancellationError() }
        }
    }

    func configureVisibleTagMetadata() {
        guard let identity = hostedTagOwnerIdentity else { visibleTagMetadata.close(); return }
        visibleTagMetadata.configure(api: api, ownerIdentity: identity) { [weak self] in
            guard self?.hostedTagOwnerIdentity == identity else { throw CancellationError() }
        }
    }

    func configureStandaloneTagCatalog(_ owner: TaskEditorTagCatalogViewport) {
        guard let identity = hostedTagOwnerIdentity, selectedWorkspaceId > 0 else { owner.close(); return }
        let account = accountSessionGeneration, workspace = selectedWorkspaceId, operationAPI = api
        let ownedAPI = OwnedWorkspaceTagAPI(api: operationAPI, ensureOwner: { [weak self] in
            guard self?.hostedTagOwnerIdentity == identity, self?.selectedWorkspaceId == workspace else { throw CancellationError() }
        }, acknowledged: { [weak self] deleted in
            await self?.acknowledgeHostedTagMutation(account: account, ownerIdentity: identity, workspace: workspace, deleted: deleted)
        })
        owner.configure(api: ownedAPI, workspaceID: workspace, ownerIdentity: identity,
            initialNames: "", didMutate: {})
    }

    func refreshHostedTagCount() async {
        guard let identity = hostedTagOwnerIdentity, selectedWorkspaceId > 0 else { tagCount = nil; return }
        let workspace = selectedWorkspaceId, operationAPI = api, read = UUID()
        tagCountRead = read
        do {
            let request = BoardPageRequest(pageSize: 1)
            let page = try await operationAPI.getEditorTagPage(workspaceID: workspace, query: "", page: request)
            guard hostedTagOwnerIdentity == identity, selectedWorkspaceId == workspace, tagCountRead == read else { return }
            try Task.checkCancellation()
            try EditorTagCatalogValidation.validatePage(page, workspaceID: workspace, request: request)
            tagCountOwnerIdentity = identity; tagCountWorkspaceID = workspace; tagCount = page.totalCount
        } catch {
            guard hostedTagOwnerIdentity == identity, selectedWorkspaceId == workspace, tagCountRead == read else { return }
            if error is AuthError || (error as? APIError)?.statusCode.map({ [401, 402, 403, 404].contains($0) }) == true {
                tagCount = nil
            }
        }
    }

    private func acknowledgeHostedTagMutation(account: UInt, ownerIdentity: String, workspace: Int, deleted: Bool) async {
        guard accountSessionGeneration == account, hostedTagOwnerIdentity == ownerIdentity else { return }
        visibleTagMetadata.invalidate(workspace: workspace); tagMetadataRevision &+= 1
        taskDataRevision &+= 1
        guard selectedWorkspaceId == workspace else { return }
        tagCountRead = UUID(); tagCount = nil
        // Lists still own a complete compatibility projection. Keep the old
        // authoritative remove-from-tasks reconciliation until Lists migrates;
        // its read failure can never turn this already acknowledged write into
        // a failed write or cause a repeat POST/DELETE.
        if deleted { try? await loadWorkspace(forceBoardId: selectedBoardId) }
        guard accountSessionGeneration == account, hostedTagOwnerIdentity == ownerIdentity, selectedWorkspaceId == workspace else { return }
        await refreshHostedTagCount()
    }

    func canWriteDiscovery(kind: DiscoveryWriteKind, id: Int, account: UInt) -> Bool {
        let key = discoveryWriteKey(kind: kind, id: id, account: account)
        let denied = kind == .workspace ? workspaceDiscovery.hasLostAuthority : boardDiscovery.hasLostAuthority
        return accountSessionGeneration == account && !denied && !discoveryWritesInFlight.contains(key) && !unconfirmedDiscoveryWrites.contains(key)
    }

    func discoveryWriteNeedsRefresh(kind: DiscoveryWriteKind, id: Int, account: UInt) -> Bool {
        unconfirmedDiscoveryWrites.contains(discoveryWriteKey(kind: kind, id: id, account: account))
    }

    private func discoveryWriteKey(kind: DiscoveryWriteKind, id: Int, account: UInt) -> String {
        "\(account):\(kind.rawValue):\(kind == .board ? selectedWorkspaceId : 0):\(id)"
    }

    private func beginDiscoveryWrite(kind: DiscoveryWriteKind, id: Int, account: UInt) -> String? {
        guard canWriteDiscovery(kind: kind, id: id, account: account) else { return nil }
        let key = discoveryWriteKey(kind: kind, id: id, account: account); discoveryWritesInFlight.insert(key); return key
    }

    private func recordDiscoveryWriteFailure(_ error: Error, key: String, account: UInt, publishError: Bool = true) {
        guard accountSessionGeneration == account else { return }
        let status = (error as? APIError)?.statusCode
        if error is CancellationError || status == nil || status == 408 || status.map({ $0 >= 500 }) == true {
            unconfirmedDiscoveryWrites.insert(key)
            if publishError { errorMessage = "The write was not confirmed. Your draft is retained. Refresh existing metadata before another write; do not repeat an unconfirmed create." }
        } else if publishError { errorMessage = APIError.userFacingMessage(for: error) }
    }

    func recheckDiscoveryWrite(kind: DiscoveryWriteKind, id: Int, account: UInt, workspace: Int) async -> Bool {
        guard id > 0, usesBoundedDiscoveryCatalogs, accountSessionGeneration == account,
              kind == .workspace || selectedWorkspaceId == workspace else { return false }
        let key = discoveryWriteKey(kind: kind, id: id, account: account), operationAPI = api
        guard !discoveryWritesInFlight.contains(key) else { return false }
        discoveryWritesInFlight.insert(key)
        defer { discoveryWritesInFlight.remove(key) }
        do {
            if kind == .workspace { _ = try await operationAPI.getDiscoveryWorkspace(id: id) }
            else { _ = try await operationAPI.getEditorBoard(workspaceID: workspace, boardID: id) }
            try ensureAccountOperationIsCurrent(account)
            guard kind == .workspace || selectedWorkspaceId == workspace else { return false }
            unconfirmedDiscoveryWrites.remove(key)
            return true // Read-only admission; never replay the original write.
        } catch {
            if accountSessionGeneration == account { errorMessage = APIError.userFacingMessage(for: error) }
            return false
        }
    }

    func loadWorkspaceDiscovery(query: String, archive: DiscoveryArchive) async {
        await loadWorkspaceDiscovery(query: query, archive: archive, initialLoad: nil)
    }

    private func loadWorkspaceDiscovery(query: String, archive: DiscoveryArchive, initialLoad: UInt?) async {
        guard usesBoundedDiscoveryCatalogs else { return }
        let account = accountSessionGeneration, operationAPI = api
        let owner = hostedStartupOwnerIdentity
        let initialSelection = workspaceSelectionGeneration, initialID = selectedWorkspaceId
        let newActiveWindow = workspaceDiscovery.window == nil && !workspaceDiscovery.hasLostAuthority &&
            workspaceDiscovery.errorMessage == nil && workspaceDiscovery.retryAt == nil &&
            !workspaceDiscovery.isLoading && query.isEmpty && archive == .active
        let readID = UUID(); workspaceDiscoverySelectionRead = readID; workspaceDiscoveryPointID = selectedWorkspaceId
        let loaded = await workspaceDiscovery.load(context: owner ?? "", query: query, archive: archive) { [weak self] search, status, page in
            guard let self else { throw CancellationError() }
            try self.ensureAccountOperationIsCurrent(account)
            try self.ensureHostedStartupOwner(owner)
            let result = try await operationAPI.getWorkspaceDiscoveryPage(query: search, archive: status, page: page)
            try self.ensureAccountOperationIsCurrent(account)
            try self.ensureHostedStartupOwner(owner)
            return result
        }
        guard loaded, hostedStartupOwnerIdentity == owner, accountSessionGeneration == account, workspaceDiscoverySelectionRead == readID, !workspaceDiscovery.hasLostAuthority else {
            if accountSessionGeneration == account, workspaceDiscoverySelectionRead == readID, workspaceDiscovery.hasLostAuthority { discoveredWorkspace = nil }
            return
        }
        let id = selectedWorkspaceId, selection = workspaceSelectionGeneration
        workspaceDiscoveryPointID = id
        guard id > 0 else { return }
        if let initialLoad {
            guard !Task.isCancelled, isCurrentWorkspaceLoad(accountGeneration: account, loadGeneration: initialLoad),
                  selection == initialSelection, id == initialID, authService.isAuthenticated else { return }
            // The just-accepted active page carries the same full DiscoveryWorkspace as the point endpoint.
            // Off-page selections, authority recovery and explicit switcher refreshes still reauthorize by ID.
            if newActiveWindow, let row = workspaceDiscovery.items.first(where: { $0.id == id && $0.archivedAt == nil }) {
                discoveredWorkspace = row.details
                return
            }
        }
        await refreshSelectedWorkspacePoint(id: id, account: account, owner: owner, api: operationAPI)
    }

    private func refreshSelectedWorkspacePoint(id: Int, account: UInt, owner: String?, api operationAPI: any KanbanAPIProviding) async {
        let selection = workspaceSelectionGeneration, readID = workspaceDiscoverySelectionRead
        let load = workspaceLoadGeneration
        func isCurrent() -> Bool {
            accountSessionGeneration == account && hostedStartupOwnerIdentity == owner &&
            workspaceSelectionGeneration == selection && selectedWorkspaceId == id && workspaceLoadGeneration == load &&
            workspaceDiscoverySelectionRead == readID && !workspaceDiscovery.hasLostAuthority
        }
        do {
            try ensureHostedStartupOwner(owner)
            let result = try await operationAPI.getDiscoveryWorkspace(id: id)
            try ensureAccountOperationIsCurrent(account)
            try ensureHostedStartupOwner(owner)
            guard isCurrent(), result.id == id else { return }
            discoveredWorkspace = result.details
        } catch {
            guard isCurrent(), !Self.isCancellation(error) else { return }
            if isDiscoveryAuthorityFailure(error) { discoveredWorkspace = nil; workspaceDiscovery.denyAuthority() }
            errorMessage = APIError.userFacingMessage(for: error)
        }
    }

    func loadBoardDiscovery(query: String) async {
        guard usesBoundedDiscoveryCatalogs else { return }
        let account = accountSessionGeneration, workspace = selectedWorkspaceId, operationAPI = api
        let owner = hostedStartupOwnerIdentity
        let readID = UUID(); boardDiscoverySelectionRead = readID; boardDiscoveryPointID = selectedBoardId
        guard workspace > 0 else { boardDiscovery.close(); return }
        let loaded = await boardDiscovery.load(context: "\(owner ?? ""):\(workspace)", query: query, archive: .all) { [weak self] search, status, page in
            guard let self else { throw CancellationError() }
            try self.ensureAccountOperationIsCurrent(account)
            guard self.selectedWorkspaceId == workspace else { throw CancellationError() }
            try self.ensureHostedStartupOwner(owner)
            let result = try await operationAPI.getBoardDiscoveryPage(workspaceID: workspace, query: search, archive: status, page: page)
            try self.ensureAccountOperationIsCurrent(account)
            guard self.selectedWorkspaceId == workspace else { throw CancellationError() }
            try self.ensureHostedStartupOwner(owner)
            return result
        }
        guard loaded, hostedStartupOwnerIdentity == owner, accountSessionGeneration == account, selectedWorkspaceId == workspace,
              boardDiscoverySelectionRead == readID, !boardDiscovery.hasLostAuthority else { return }
        let id = selectedBoardId
        guard id > 0 else { return }
        boardDiscoveryPointID = id
        do {
            let scalar = try await operationAPI.getEditorBoard(workspaceID: workspace, boardID: id)
            try ensureAccountOperationIsCurrent(account)
            try ensureHostedStartupOwner(owner)
            guard selectedWorkspaceId == workspace, selectedBoardId == id, boardDiscoverySelectionRead == readID,
                  !boardDiscovery.hasLostAuthority else { return }
            discoveredBoard = scalar
        } catch {
            guard hostedStartupOwnerIdentity == owner, accountSessionGeneration == account, selectedWorkspaceId == workspace, boardDiscoverySelectionRead == readID else { return }
            // SwiftUI retires this read when the user leaves Boards. The catalog
            // can remain usable; a canceled point lookup is not a customer error.
            guard !Self.isCancellation(error) else { return }
            if isDiscoveryAuthorityFailure(error) { boardDiscovery.denyAuthority(); discoveredBoard = nil }
            errorMessage = APIError.userFacingMessage(for: error)
        }
    }

    /// Reauthorize an off-window choice by its real ID, never by a cached name.
    @discardableResult
    func selectDiscoveredWorkspace(id: Int, account: UInt) async -> Bool {
        guard usesBoundedDiscoveryCatalogs, accountSessionGeneration == account, !workspaceDiscovery.hasLostAuthority else { return false }
        let operationAPI = api, readID = UUID(); workspaceDiscoverySelectionRead = readID
        workspaceDiscoveryPointID = id
        // A failed switch must not block count updates for the workspace still on screen.
        // A newer switch or catalog read owns its own selection target.
        defer {
            if accountSessionGeneration == account, workspaceDiscoverySelectionRead == readID {
                workspaceDiscoveryPointID = selectedWorkspaceId
            }
        }
        do {
            let scalar = try await operationAPI.getDiscoveryWorkspace(id: id).details
            try ensureAccountOperationIsCurrent(account)
            guard workspaceDiscoverySelectionRead == readID, scalar.archivedAt == nil, !workspaceDiscovery.hasLostAuthority else { return false }
            discoveredWorkspace = scalar
            await selectWorkspace(scalar)
            return accountSessionGeneration == account && selectedWorkspaceId == id
        } catch is CancellationError { return false }
        catch {
            guard accountSessionGeneration == account, workspaceDiscoverySelectionRead == readID else { return false }
            guard !Self.isCancellation(error) else { return false }
            if isDiscoveryAuthorityFailure(error) { workspaceDiscovery.denyAuthority(); discoveredWorkspace = nil }
            errorMessage = APIError.userFacingMessage(for: error); return false
        }
    }

    func authorizeDiscoveredBoard(id: Int, account: UInt, workspace: Int) async -> Board? {
        guard usesBoundedDiscoveryCatalogs, accountSessionGeneration == account, selectedWorkspaceId == workspace, !boardDiscovery.hasLostAuthority else { return nil }
        let operationAPI = api, readID = UUID(); boardDiscoverySelectionRead = readID
        boardDiscoveryPointID = id
        do {
            let scalar = try await operationAPI.getEditorBoard(workspaceID: workspace, boardID: id)
            try ensureAccountOperationIsCurrent(account)
            guard selectedWorkspaceId == workspace, boardDiscoverySelectionRead == readID, !boardDiscovery.hasLostAuthority else { return nil }
            discoveredBoard = scalar
            return scalar
        } catch is CancellationError { return nil }
        catch {
            guard accountSessionGeneration == account, selectedWorkspaceId == workspace, boardDiscoverySelectionRead == readID else { return nil }
            guard !Self.isCancellation(error) else { return nil }
            if isDiscoveryAuthorityFailure(error) { boardDiscovery.denyAuthority(); discoveredBoard = nil }
            errorMessage = APIError.userFacingMessage(for: error); return nil
        }
    }

    func discoveredBoardMetadata(id: Int) -> Board? {
        if usesBoundedDiscoveryCatalogs, boardDiscovery.hasLostAuthority { return nil }
        if let discoveredBoard, discoveredBoard.id == id { return discoveredBoard }
        return boards.first { $0.id == id }
    }

    private func isDiscoveryAuthorityFailure(_ error: Error) -> Bool {
        error is AuthError || (error as? APIError)?.statusCode.map({ [401, 402, 403, 404].contains($0) }) == true
    }

    private func invalidateDiscoveryPoint(kind: DiscoveryWriteKind, id: Int) {
        if kind == .workspace, workspaceDiscoveryPointID == id {
            workspaceDiscoverySelectionRead = UUID()
            workspaceDiscoveryPointID = selectedWorkspaceId
        }
        if kind == .board, boardDiscoveryPointID == id { boardDiscoverySelectionRead = UUID() }
    }

    var selectedWorkspaceName: String {
        selectedWorkspace?.name ?? "Workspace"
    }

    var isWorkspaceAccessLocked: Bool {
        switch workspaceAccessState {
        case .available:
            return false
        case .subscriptionRequired, .billingUnavailable:
            return true
        }
    }

    var workspaceAccessMessage: String {
        switch workspaceAccessState {
        case .available:
            return "Workspace access is not available for this account."
        case .subscriptionRequired(let message):
            return message
        case .billingUnavailable(let issue):
            return issue.message
        }
    }

    var selectedColumns: [KanbanColumn] {
        columnsByBoard[selectedBoard?.id ?? selectedBoardId] ?? []
    }

    var selectedTasks: [KanbanTask] {
        guard let boardId = selectedBoard?.id else { return [] }
        return tasks.filter { $0.boardId == boardId }
    }

    var editorUsesSelectedWorkspace: Bool {
        selectedTaskWorkspaceId == 0 || selectedTaskWorkspaceId == selectedWorkspaceId
    }

    var usesBoundedEditorCatalogs: Bool {
        !editorUsesSelectedWorkspace || (isTaskEditorPresented && selectedTask != nil &&
            isSignedIn && configuration.authMode != .localDevelopment)
    }

    var taskEditorOperationIdentity: UUID? { activeTaskOpenID }

    func ownsTaskEditorOperation(accountGeneration: UInt, openID: UUID?) -> Bool {
        accountSessionGeneration == accountGeneration && activeTaskOpenID == openID
    }

    func canDispatchTaskEditorOperation(accountGeneration: UInt, openID: UUID?) -> Bool {
        ownsTaskEditorOperation(accountGeneration: accountGeneration, openID: openID)
            && !isPreparingTaskCreation
    }

    private var hostedCurrentEditorOpenID: UUID? {
        usesBoundedEditorCatalogs && editorUsesSelectedWorkspace ? activeTaskOpenID : nil
    }

    private func ensureOwnedCurrentEditor(_ openID: UUID?, account: UInt, taskID: Int) throws {
        guard let openID else { return }
        try ensureAccountOperationIsCurrent(account)
        guard activeTaskOpenID == openID, selectedTask?.id == taskID else { throw CancellationError() }
    }

    var editorWorkspaceName: String {
        if editorUsesSelectedWorkspace {
            return selectedWorkspaceName
        }
        return selectedTaskWorkspaceData?.workspaceName
            ?? selectedTaskWorkspaceName
            ?? workspaces.first { $0.id == selectedTaskWorkspaceId }?.name
            ?? selectedTask?.workspaceName
            ?? "Workspace"
    }

    var editorBoards: [Board] {
        if !usesBoundedEditorCatalogs { return boards }
        return editorCatalogRows(editorCatalogViewport.boards)
    }

    var editorColumnsByBoard: [Int: [KanbanColumn]] {
        if !usesBoundedEditorCatalogs { return columnsByBoard }
        return editorCatalogViewport.boardID > 0
            ? [editorCatalogViewport.boardID: editorCatalogRows(editorCatalogViewport.columns)] : [:]
    }

    var editorTagCatalog: [TaskTag] {
        if !usesBoundedEditorCatalogs { return tagCatalog }
        guard !editorCatalogViewport.hasLostAuthority, !editorTagCatalogViewport.hasLostAuthority else { return [] }
        return editorTagCatalogViewport.selection?.items.compactMap(\.selected) ?? []
    }

    var editorTaskLists: [TaskList] {
        if !usesBoundedEditorCatalogs { return taskLists }
        return editorCatalogRows(editorCatalogViewport.lists)
    }

    private func editorCatalogRows<Item: Decodable & Identifiable & Sendable>(_ choices: EditorCatalogChoices<Item>) -> [Item] where Item.ID == Int {
        let items = choices.window?.items ?? []
        guard let selected = choices.selected, !items.contains(where: { $0.id == selected.id }) else { return items }
        return items + [selected]
    }

    var isEditorWorkspaceMetadataLoading: Bool {
        usesBoundedEditorCatalogs && (selectedTaskWorkspaceData?.isLoading ?? false)
    }

    var editorWorkspaceMetadataError: String? {
        !usesBoundedEditorCatalogs ? nil : editorCatalogViewport.errorMessage ?? editorTagCatalogViewport.errorMessage ?? selectedTaskWorkspaceData?.errorMessage
    }

    func reconcileEditorCatalogAuthority() {
        guard usesBoundedEditorCatalogs else { return }
        if editorCatalogViewport.hasLostAuthority, !editorTagCatalogViewport.hasLostAuthority {
            editorTagCatalogViewport.retireAuthority()
        } else if editorTagCatalogViewport.hasLostAuthority, !editorCatalogViewport.hasLostAuthority {
            editorCatalogViewport.retireDeniedAuthority()
        }
    }

    func applyConfiguration(_ next: AppConfiguration) {
        guard configuration != next else {
            next.save()
            return
        }
        accountSessionGeneration &+= 1
        authServiceGeneration &+= 1
        authenticationAttemptGeneration &+= 1
        handledEnvironmentRestrictionGeneration = nil
        authenticationRestoreFlight?.task.cancel()
        authenticationRestoreFlight = nil
        authService.setTerminalSessionHandler(nil)
        configuration = next
        configuration.save()
        let auth = Self.makeAuthService(next)
        authService = auth
        api = KanbanAPIClient(baseURL: next.apiBaseURL, authService: auth)
        installTerminalSessionHandler(on: auth)
        isSignedIn = auth.isAuthenticated
        hasCompletedAuthRestore = false
        signInAccessIssue = nil
        workspaceBootstrapState = .idle
        clearWorkspace()
    }

    func signIn() async {
        await signInWithMicrosoft()
    }

    func signInWithServer(_ open: @escaping (URL) async throws -> URL) async {
        await signInAndBootstrap { [self] in
            guard let service = authService as? KanbanSessionAuthService else { throw URLError(.userAuthenticationRequired) }
            try await service.signInWithServer(open)
        }
    }

    func signInWithMicrosoft() async {
        await signInAndBootstrap { [self] in
            try await authService.signInWithMicrosoft()
        }
    }

    func signInWithApple() async {
        await signInAndBootstrap { [self] in
            try await authService.signInWithApple()
        }
    }

    func signInWithGoogle() async {
        await signInAndBootstrap { [self] in
            try await authService.signInWithGoogle()
        }
    }

    func signInWithLocalDevelopment() async {
        await signInAndBootstrap { [self] in
            try await authService.signIn()
        }
    }

    func signOut() async {
        authenticationAttemptGeneration &+= 1
        handledEnvironmentRestrictionGeneration = authenticationAttemptGeneration
        await endSession(signInErrorMessage: nil, signInAccessIssue: nil)
    }

    func handleSessionExpired() async {
        await handleAccountAccessRecovery(.sessionExpired)
    }

    func handleEnvironmentAccessDenied(_ issue: EnvironmentAccessIssue) async {
        await handleAccountAccessRecovery(.environmentRestricted(issue))
    }

    func handleAccountAccessRecovery(_ recovery: AccountAccessRecovery) async {
        if let activeAccountAccessRecovery {
            // A structured environment denial is more specific than an ordinary
            // expiration and must win if both are observed by the same request.
            if case .environmentRestricted = recovery {
                if case .environmentRestricted = activeAccountAccessRecovery {
                    return
                }
                handledEnvironmentRestrictionGeneration = authenticationAttemptGeneration
                self.activeAccountAccessRecovery = recovery
            }
            return
        }

        switch recovery {
        case .sessionExpired:
            guard signInAccessIssue == nil else { return }
            guard isSignedIn || errorMessage != recovery.customerMessage else { return }
        case .environmentRestricted(let issue):
            guard handledEnvironmentRestrictionGeneration != authenticationAttemptGeneration else { return }
            handledEnvironmentRestrictionGeneration = authenticationAttemptGeneration
            if !isSignedIn,
               errorMessage == AccountAccessRecovery.sessionExpired.customerMessage {
                signInAccessIssue = issue
                errorMessage = nil
                return
            }
        }

        activeAccountAccessRecovery = recovery
        defer { activeAccountAccessRecovery = nil }
        await endSession(for: recovery)
    }

    private func endSession(for initialRecovery: AccountAccessRecovery) async {
        accountSessionGeneration &+= 1
        let expectedAccountGeneration = accountSessionGeneration
        let sessionAuthService = authService
        await willSignOut?()
        guard isCurrentWorkspaceLoad(accountGeneration: expectedAccountGeneration) else { return }
        await sessionAuthService.signOut()
        guard isCurrentWorkspaceLoad(accountGeneration: expectedAccountGeneration) else { return }

        let recovery = activeAccountAccessRecovery ?? initialRecovery
        isSignedIn = false
        hasCompletedAuthRestore = true
        workspaceBootstrapState = .idle
        signInNoticeMessage = nil
        switch recovery {
        case .sessionExpired:
            signInAccessIssue = nil
            errorMessage = recovery.customerMessage
        case .environmentRestricted(let issue):
            signInAccessIssue = issue
            errorMessage = nil
        }
        clearWorkspace()
        writeCachedWidgetAgendaSnapshot()
    }

    private func endSession(
        signInErrorMessage: String?,
        signInAccessIssue: EnvironmentAccessIssue?
    ) async {
        accountSessionGeneration &+= 1
        let expectedAccountGeneration = accountSessionGeneration
        let sessionAuthService = authService
        await willSignOut?()
        guard isCurrentWorkspaceLoad(accountGeneration: expectedAccountGeneration) else { return }
        await sessionAuthService.signOut()
        guard isCurrentWorkspaceLoad(accountGeneration: expectedAccountGeneration) else { return }
        isSignedIn = false
        hasCompletedAuthRestore = true
        workspaceBootstrapState = .idle
        signInNoticeMessage = nil
        self.signInAccessIssue = signInAccessIssue
        clearWorkspace()
        errorMessage = signInErrorMessage
        writeCachedWidgetAgendaSnapshot()
    }

    func handleAccountDeleted(message: String = "Account deleted.") async {
        // The sheet cancels its task on dismissal and when clearing the session.
        // Only confirmed local cleanup outlives it, never a request to delete.
        let generation = accountSessionGeneration
        let owner = authService.currentUser?.id
        let environment = configuration.apiBaseURL
        await Task { @MainActor in
            guard generation == accountSessionGeneration, owner == authService.currentUser?.id,
                  environment == configuration.apiBaseURL else { return }
            await finishConfirmedDeletion(message: message)
        }.value
    }

    private func finishConfirmedDeletion(message: String) async {
        let deletedAccountID = authService.currentUser?.id
        let deletionEnvironment = configuration.apiBaseURL
        let recovery = deletedAccountID.map { AccountDeletionReceiptStore(baseURL: deletionEnvironment, accountID: $0) }
        var cleanupGeneration = accountSessionGeneration
        do {
            let saved = try await recovery?.read()
            guard cleanupGeneration == accountSessionGeneration, authService.currentUser?.id == deletedAccountID,
                  configuration.apiBaseURL == deletionEnvironment else { return }
            if let recovery, saved?.completedOperationID != nil, let deletedAccountID {
                let finished = try await AccountDeletionLocalCleanup.finish(accountID: deletedAccountID, persistence: recovery,
                    ownsSession: { self.accountSessionGeneration == cleanupGeneration },
                    currentAccountID: { self.authService.currentUser?.id },
                    clearSession: { try self.authService.clearConfirmedDeletedSession(accountID: $0) },
                    cleanup: {
                        self.accountSessionGeneration &+= 1
                        cleanupGeneration = self.accountSessionGeneration
                        self.finishSignedOutDeletionCleanup(message: $0)
                    })
                guard finished else { throw AccountDeletionClientError.ownershipChanged }
                return
            }
        } catch {
            guard cleanupGeneration == accountSessionGeneration, configuration.apiBaseURL == deletionEnvironment else { return }
            if let deletedAccountID, authService.currentUser?.id == deletedAccountID {
                // Never bootstrap the workspace of a confirmed deleted account.
                isSignedIn = true
                hasPendingAccountDeletion = true
                hasCompletedAuthRestore = true
            }
            errorMessage = "Deletion is complete, but local cleanup could not finish. Keep this installation and retry recovery."
            return
        }
        accountSessionGeneration &+= 1
        let expectedAccountGeneration = accountSessionGeneration
        let sessionAuthService = authService
        await sessionAuthService.signOut()
        guard isCurrentWorkspaceLoad(accountGeneration: expectedAccountGeneration) else { return }
        isSignedIn = false
        hasCompletedAuthRestore = true
        workspaceBootstrapState = .idle
        errorMessage = nil
        signInAccessIssue = nil
        let trimmedMessage = message.trimmingCharacters(in: .whitespacesAndNewlines)
        signInNoticeMessage = trimmedMessage.isEmpty ? "Account deleted." : trimmedMessage
        clearWorkspace()
        didDeleteAccount?()
        writeCachedWidgetAgendaSnapshot()
        if let deletedAccountID {
            let recovery = AccountDeletionReceiptStore(baseURL: deletionEnvironment, accountID: deletedAccountID)
            if (try? await recovery.read())?.completedOperationID != nil,
               expectedAccountGeneration == accountSessionGeneration, authService.currentUser == nil {
                try? await recovery.clear()
            }
        }
    }

    func restoreAuthenticationSession() async {
        guard !hasCompletedAuthRestore else { return }
        if let authenticationRestoreFlight {
            await authenticationRestoreFlight.task.value
            return
        }
        let flightID = UUID()
        let task = Task { @MainActor [weak self] in
            guard let self else { return }
            await self.performAuthenticationSessionRestore()
        }
        authenticationRestoreFlight = (flightID, task)
        await task.value
        if authenticationRestoreFlight?.id == flightID {
            authenticationRestoreFlight = nil
        }
    }

    private func performAuthenticationSessionRestore() async {
        guard !hasCompletedAuthRestore else { return }
        accountSessionGeneration &+= 1
        let expectedAccountGeneration = accountSessionGeneration
        let sessionAuthService = authService
        do {
            let recoveryAccountID: Int?
            if let currentAccountID = sessionAuthService.currentUser?.id {
                recoveryAccountID = currentAccountID
            } else {
                recoveryAccountID = try await deletionRecoveryAccountLoader(configuration.apiBaseURL)
                guard isCurrentWorkspaceLoad(accountGeneration: expectedAccountGeneration) else { return }
            }
            if let accountID = recoveryAccountID {
                let recovery = AccountDeletionReceiptStore(baseURL: configuration.apiBaseURL, accountID: accountID)
                let saved = try await recovery.read()
                guard isCurrentWorkspaceLoad(accountGeneration: expectedAccountGeneration) else { return }
                if let confirmed = saved, confirmed.completedOperationID != nil {
                    let notice = (["Account deleted."] + (confirmed.completionWarnings ?? [])).joined(separator: " ")
                    if sessionAuthService.currentUser?.id == accountID {
                        await handleAccountDeleted(message: notice)
                    } else if confirmed.cleanupStarted == true, sessionAuthService.hasVerifiedEmptySession {
                        _ = try await AccountDeletionLocalCleanup.finish(accountID: accountID, persistence: recovery,
                            ownsSession: { self.accountSessionGeneration == expectedAccountGeneration },
                            currentAccountID: { self.authService.currentUser?.id },
                            clearSession: { _ in throw AccountDeletionClientError.ownershipChanged },
                            cleanup: { self.finishSignedOutDeletionCleanup(message: $0) })
                    } else {
                        // A read-only receipt may complete after sign-out. No active
                        // session is selected or cleared by the environment index.
                        signInNoticeMessage = notice
                        hasCompletedAuthRestore = true
                    }
                    return
                }
            }
            let restoredSession = try await sessionAuthService.restoreStoredSession()
            guard isCurrentWorkspaceLoad(accountGeneration: expectedAccountGeneration) else { return }
            isSignedIn = restoredSession
            if isSignedIn {
                await bootstrapWorkspaceAfterAuthenticationIfPermitted(
                    expectedAccountGeneration: expectedAccountGeneration
                )
            } else {
                workspaceBootstrapState = .idle
                clearWorkspace()
                writeCachedWidgetAgendaSnapshot()
            }
        } catch {
            guard isCurrentWorkspaceLoad(accountGeneration: expectedAccountGeneration) else { return }
            if let recovery = Self.accountAccessRecovery(for: error) {
                await handleAccountAccessRecovery(recovery)
                return
            }
            isSignedIn = sessionAuthService.isAuthenticated
            if isSignedIn {
                await bootstrapWorkspaceAfterAuthenticationIfPermitted(
                    expectedAccountGeneration: expectedAccountGeneration
                )
            } else {
                workspaceBootstrapState = .idle
                errorMessage = APIError.userFacingMessage(for: error)
                clearWorkspace()
                writeCachedWidgetAgendaSnapshot()
            }
        }
        guard isCurrentWorkspaceLoad(accountGeneration: expectedAccountGeneration) else { return }
        hasCompletedAuthRestore = true
    }

    private func finishSignedOutDeletionCleanup(message: String) {
        guard authService.currentUser == nil else { return }
        isSignedIn = false
        hasCompletedAuthRestore = true
        workspaceBootstrapState = .idle
        errorMessage = nil
        signInAccessIssue = nil
        signInNoticeMessage = message
        clearWorkspace()
        didDeleteAccount?()
        writeCachedWidgetAgendaSnapshot()
    }

    private func signInAndBootstrap(_ signIn: @escaping () async throws -> Void) async {
        authenticationAttemptGeneration &+= 1
        accountSessionGeneration &+= 1
        let expectedAccountGeneration = accountSessionGeneration
        let sessionAuthService = authService
        errorMessage = nil
        signInNoticeMessage = nil
        do {
            try await signIn()
            guard isCurrentWorkspaceLoad(accountGeneration: expectedAccountGeneration) else { return }
            isSignedIn = sessionAuthService.isAuthenticated
            hasCompletedAuthRestore = true
            if isSignedIn {
                signInAccessIssue = nil
                await bootstrapWorkspaceAfterAuthenticationIfPermitted(
                    expectedAccountGeneration: expectedAccountGeneration
                )
            }
        } catch {
            guard isCurrentWorkspaceLoad(accountGeneration: expectedAccountGeneration) else { return }
            if Self.isCancellation(error) {
                errorMessage = nil
                if sessionAuthService.isAuthenticated {
                    isSignedIn = true
                    hasCompletedAuthRestore = true
                    await bootstrapWorkspaceAfterAuthenticationIfPermitted(
                        expectedAccountGeneration: expectedAccountGeneration
                    )
                }
            } else if let recovery = Self.accountAccessRecovery(for: error) {
                await handleAccountAccessRecovery(recovery)
            } else {
                isSignedIn = sessionAuthService.isAuthenticated
                hasCompletedAuthRestore = true
                workspaceBootstrapState = isSignedIn ? .failed(message: Self.authenticatedFailureMessage(for: error)) : .idle
                errorMessage = APIError.userFacingMessage(for: error)
            }
        }
    }

    func retryWorkspaceBootstrap() async {
        guard isSignedIn else { return }
        guard !defersWorkspaceBootstrapForBillingVerification else {
            workspaceBootstrapState = .idle
            return
        }
        await bootstrapAuthenticatedWorkspace(
            expectedAccountGeneration: accountSessionGeneration
        )
    }

    @discardableResult
    func retryHostedWorkspaceAccess(
        billingIsEnabled: Bool,
        force: Bool = false,
        retryWorkspaceLimit: Bool = false,
        refreshBilling: @MainActor () async -> HostedWorkspaceBillingRetryOutcome
    ) async -> Bool {
        guard isAuthenticated else { return false }
        let requestedLimit = currentDefaultWorkspaceLimit?.id
        if retryWorkspaceLimit && requestedLimit == nil { return false }

        guard billingIsEnabled else {
            if currentDefaultWorkspaceLimit != nil {
                guard retryWorkspaceLimit else { return false }
                defaultWorkspaceLimit = nil
            }
            if !force, hasCompletedWorkspaceAccessValidation {
                WorkspaceAccessRefreshDiagnostics.record(
                    "workspace_billing=disabled decision=reuse"
                )
                return true
            }
            WorkspaceAccessRefreshDiagnostics.record(
                "workspace_billing=disabled decision=reload force=\(force)"
            )
            await retryWorkspaceBootstrap()
            return hasCompletedWorkspaceAccessValidation
        }

        guard case .allowed(let revision) = await refreshBilling() else {
            return false
        }
        if retryWorkspaceLimit {
            guard !Task.isCancelled, isAuthenticated, currentDefaultWorkspaceLimit?.id == requestedLimit else { return false }
            defaultWorkspaceLimit = nil
        }
        return await revalidateHostedWorkspaceAccess(
            for: revision,
            force: force
        )
    }

    private var defersWorkspaceBootstrapForBillingVerification: Bool {
        configuration.billing.isEnabled && configuration.billing.mode == .appleBackend
    }

    private func bootstrapWorkspaceAfterAuthenticationIfPermitted(
        expectedAccountGeneration: UInt
    ) async {
        guard isCurrentWorkspaceLoad(accountGeneration: expectedAccountGeneration),
              isSignedIn
        else {
            return
        }
        guard !defersWorkspaceBootstrapForBillingVerification else {
            activeWorkspaceBootstrapID = nil
            workspaceBootstrapState = .idle
            hasCompletedInitialAccessCheck = false
            return
        }
        await bootstrapAuthenticatedWorkspace(
            expectedAccountGeneration: expectedAccountGeneration
        )
    }

    private func bootstrapAuthenticatedWorkspace(expectedAccountGeneration: UInt) async {
        guard isCurrentWorkspaceLoad(accountGeneration: expectedAccountGeneration), isSignedIn else {
            workspaceBootstrapState = .idle
            return
        }
        let bootstrapID = UUID()
        activeWorkspaceBootstrapID = bootstrapID
        workspaceBootstrapState = .loading
        errorMessage = nil
        hasCompletedInitialAccessCheck = false
        defer {
            if activeWorkspaceBootstrapID == bootstrapID {
                activeWorkspaceBootstrapID = nil
            }
        }
        do {
            try await loadWorkspace(forceBoardId: selectedBoardId == 0 ? nil : selectedBoardId, refreshWidget: false)
            guard isCurrentWorkspaceLoad(accountGeneration: expectedAccountGeneration),
                  activeWorkspaceBootstrapID == bootstrapID
            else {
                return
            }
            workspaceBootstrapState = .ready
            scheduleWidgetAgendaAfterAccess()
        } catch {
            guard isCurrentWorkspaceLoad(accountGeneration: expectedAccountGeneration),
                  activeWorkspaceBootstrapID == bootstrapID
            else {
                return
            }
            if Self.isCancellation(error) {
                workspaceBootstrapState = .idle
                return
            }
            if applyWorkspaceAccessDenial(from: error) != nil {
                hasCompletedInitialAccessCheck = true
                workspaceBootstrapState = .ready
                errorMessage = nil
                writeCachedWidgetAgendaSnapshot()
                return
            }
            if let recovery = Self.accountAccessRecovery(for: error) {
                await handleAccountAccessRecovery(recovery)
                return
            }
            workspaceBootstrapState = .failed(message: Self.authenticatedFailureMessage(for: error))
        }
    }

    func loadWorkspace(forceBoardId: Int? = nil, refreshWidget: Bool = true) async throws {
        try Task.checkCancellation()
        // Join initial hosted discovery as well as the command. A second caller
        // must not supersede the generation of an in-flight onboarding command.
        guard let owner = hostedStartupOwnerIdentity, selectedWorkspace == nil || !hasCompletedInitialAccessCheck else {
            try await performWorkspaceLoad(forceBoardId: forceBoardId, refreshWidget: refreshWidget)
            return
        }
        let key = "\(owner):\(selectedWorkspaceId):\(workspaceSelectionGeneration)"
        let selection = workspaceSelectionGeneration, selectedID = selectedWorkspaceId
        let flight: (id: UUID, key: String, task: Task<Void, Error>)
        if let current = workspaceOnboardingFlight, current.key == key {
            flight = current
        } else {
            workspaceOnboardingFlight?.task.cancel()
            flight = (UUID(), key, Task { [self] in
                try Task.checkCancellation()
                try ensureHostedStartupOwner(owner)
                guard workspaceSelectionGeneration == selection, selectedWorkspaceId == selectedID else { throw CancellationError() }
                try await performWorkspaceLoad(forceBoardId: forceBoardId, refreshWidget: refreshWidget)
            })
            workspaceOnboardingFlight = flight
        }
        defer {
            if workspaceOnboardingFlight?.id == flight.id { workspaceOnboardingFlight = nil }
        }
        try await withTaskCancellationHandler {
            try await flight.task.value
            try Task.checkCancellation()
        } onCancel: {
            flight.task.cancel()
        }
    }

    private func performWorkspaceLoad(forceBoardId: Int?, refreshWidget: Bool) async throws {
        workspaceLoadGeneration &+= 1
        taskCount = nil
        taskCountOwnerIdentity = nil
        taskCountRead = UUID()
        taskCountLoadingKey = nil
        let expectedAccountGeneration = accountSessionGeneration
        let expectedLoadGeneration = workspaceLoadGeneration
        let operationAPI = api
        let hostedOwner = hostedStartupOwnerIdentity
        let usesHostedCatalogs = usesBoundedDiscoveryCatalogs
        let loadID = UUID()
        activeWorkspaceLoadID = loadID
        isLoading = true
        defer {
            if activeWorkspaceLoadID == loadID {
                activeWorkspaceLoadID = nil
                isLoading = false
            }
        }
        try ensureWorkspaceLoadIsCurrent(
            accountGeneration: expectedAccountGeneration,
            loadGeneration: expectedLoadGeneration
        )
        do {
            try await loadWorkspaceList(
                selecting: selectedWorkspaceId == 0 ? nil : selectedWorkspaceId,
                accountGeneration: expectedAccountGeneration,
                loadGeneration: expectedLoadGeneration,
                api: operationAPI
            )
            let workspaceId = try requireSelectedWorkspaceId()
            if usesHostedCatalogs { try ensureHostedStartupOwner(hostedOwner) }
            let loadedBoards: [Board]
            if usesBoundedDiscoveryCatalogs {
                try await loadHostedBoardSelection(preferredID: forceBoardId, workspaceID: workspaceId,
                    accountGeneration: expectedAccountGeneration, loadGeneration: expectedLoadGeneration,
                    api: operationAPI)
                loadedBoards = []
            } else {
                loadedBoards = try await operationAPI.getBoards(workspaceId: workspaceId)
            }
            try ensureWorkspaceLoadIsCurrent(
                accountGeneration: expectedAccountGeneration,
                loadGeneration: expectedLoadGeneration
            )
            let loadsCompleteTasks = retainsCompleteTaskCompatibility
            async let loadedTasks: [KanbanTask] = loadsCompleteTasks
                ? operationAPI.getTasks(options: TaskSearchOptions(), workspaceId: workspaceId) : []
            async let loadedTags: [TaskTag] = usesBoundedDiscoveryCatalogs ? [] : operationAPI.getTags(workspaceId: workspaceId)
            let usesHostedLists = usesBoundedDiscoveryCatalogs
            async let loadedLists: [TaskList] = usesHostedLists ? [] : operationAPI.getLists(workspaceId: workspaceId)
            var loadedColumns: [Int: [KanbanColumn]] = [:]
            if !usesHostedLists {
                for board in loadedBoards {
                    loadedColumns[board.id] = try await operationAPI.getColumns(boardId: board.id, workspaceId: workspaceId)
                    try ensureWorkspaceLoadIsCurrent(
                        accountGeneration: expectedAccountGeneration,
                        loadGeneration: expectedLoadGeneration
                    )
                }
            }
            let lists = try await loadedLists
            try ensureWorkspaceLoadIsCurrent(
                accountGeneration: expectedAccountGeneration,
                loadGeneration: expectedLoadGeneration
            )
            var loadedListItems: [Int: [TaskListItem]] = [:]
            for list in lists {
                loadedListItems[list.id] = try await operationAPI.getListItems(
                    listId: list.id,
                    options: TaskListItemSearchOptions(includeCompleted: true),
                    workspaceId: workspaceId
                )
                try ensureWorkspaceLoadIsCurrent(
                    accountGeneration: expectedAccountGeneration,
                    loadGeneration: expectedLoadGeneration
                )
            }
            let tasks = try await loadedTasks
            try ensureWorkspaceLoadIsCurrent(
                accountGeneration: expectedAccountGeneration,
                loadGeneration: expectedLoadGeneration
            )
            let tags = try await loadedTags
            try ensureWorkspaceLoadIsCurrent(
                accountGeneration: expectedAccountGeneration,
                loadGeneration: expectedLoadGeneration
            )
            if usesHostedCatalogs {
                try ensureHostedStartupOwner(hostedOwner)
                guard selectedWorkspaceId == workspaceId else { throw CancellationError() }
            }
            boards = loadedBoards
            self.tasks = remainingTaskRows(tasks, workspaceID: workspaceId)
            tagCatalog = usesBoundedDiscoveryCatalogs ? [] : tags
            taskLists = lists
            listItemsByList = loadedListItems
            columnsByBoard = loadedColumns
            if !usesHostedLists, let forceBoardId, loadedBoards.contains(where: { $0.id == forceBoardId }) {
                selectedBoardId = forceBoardId
            } else if !usesHostedLists, selectedBoardId == 0 || !loadedBoards.contains(where: { $0.id == selectedBoardId }) {
                selectedBoardId = loadedBoards.first?.id ?? 0
            }
            if !usesHostedLists, selectedListId == 0 || !lists.contains(where: { $0.id == selectedListId }) {
                selectedListId = lists.first?.id ?? 0
            }
            workspaceAccessState = .available
            hasCompletedInitialAccessCheck = true
            if usesHostedLists, workspaceDiscovery.window == nil || workspaceDiscovery.hasLostAuthority {
                // The actual switcher owns its bounded rows; no global array is substituted.
                await loadWorkspaceDiscovery(query: workspaceDiscovery.query, archive: workspaceDiscovery.archive,
                    initialLoad: expectedLoadGeneration)
                try ensureWorkspaceLoadIsCurrent(accountGeneration: expectedAccountGeneration, loadGeneration: expectedLoadGeneration)
            }
            if refreshWidget {
                await refreshWidgetAgendaSnapshot(
                    expectedAccountGeneration: expectedAccountGeneration,
                    expectedWorkspaceLoadGeneration: expectedLoadGeneration
                )
            }
        } catch {
            try ensureWorkspaceLoadIsCurrent(
                accountGeneration: expectedAccountGeneration,
                loadGeneration: expectedLoadGeneration
            )
            if usesHostedCatalogs { try ensureHostedStartupOwner(hostedOwner) }
            throw error
        }
    }

    @discardableResult
    func refresh() async -> Bool {
        await run { [self] in
            // An explicit refresh starts a new generation, unlike concurrent
            // initial onboarding callers, which join the same operation.
            workspaceOnboardingFlight?.task.cancel()
            workspaceOnboardingFlight = nil
            try await performWorkspaceLoad(forceBoardId: selectedBoardId, refreshWidget: true)
        }
    }

    func hostedWorkspaceRevalidationState(
        for billingRevision: Int,
        billingIsEnabled: Bool
    ) -> HostedWorkspaceRevalidationState {
        guard billingIsEnabled else {
            return .idle
        }
        guard hostedWorkspaceValidationRevision == billingRevision else {
            return .checking
        }
        return hostedWorkspaceRevalidationState
    }

    func hostedWorkspaceAccessResolution(
        billingIsEnabled: Bool,
        billingAccess: BillingFeatureAccess,
        billingIssue: BillingAvailabilityIssue?,
        accountVerificationErrorMessage: String? = nil,
        billingRevision: Int
    ) -> HostedWorkspaceAccessResolution {
        HostedWorkspaceAccessResolver.resolve(HostedWorkspaceAccessResolver.Input(
            isAuthenticated: isAuthenticated,
            billingIsEnabled: billingIsEnabled,
            billingAccess: billingAccess,
            billingIssue: billingIssue,
            accountVerificationErrorMessage: accountVerificationErrorMessage,
            workspaceState: workspaceAccessState,
            bootstrapState: workspaceBootstrapState,
            defaultWorkspaceLimitReached: currentDefaultWorkspaceLimit != nil,
            hasCompletedInitialAccessCheck: hasCompletedInitialAccessCheck,
            revalidationState: hostedWorkspaceRevalidationState(
                for: billingRevision,
                billingIsEnabled: billingIsEnabled
            )
        ))
    }

    @discardableResult
    func revalidateHostedWorkspaceAccessAfterBillingSignal(
        for billingRevision: Int
    ) async -> Bool {
        guard isAuthenticated else { return false }

        if hostedWorkspaceValidationRevision == billingRevision {
            if case .failed = hostedWorkspaceRevalidationState {
                WorkspaceAccessRefreshDiagnostics.record(
                    "workspace_revision=\(billingRevision) decision=skip_repeated_failed_billing_signal"
                )
                return false
            }
            if case .idle = hostedWorkspaceRevalidationState,
               case .subscriptionRequired = workspaceAccessState {
                WorkspaceAccessRefreshDiagnostics.record(
                    "workspace_revision=\(billingRevision) decision=reuse_authoritative_subscription_denial"
                )
                return true
            }
        }

        return await revalidateHostedWorkspaceAccess(for: billingRevision)
    }

    @discardableResult
    func revalidateStartupWorkspaceAccess(using billing: BillingStore) async -> Bool {
        guard billing.startupWorkspaceAccess == .allowed else { return false }
        let revision = billing.workspaceAccessRefreshRevision
        let generation = accountSessionGeneration
        let authorized: @MainActor @Sendable () -> Bool = { [weak billing] in
            guard let billing else { return false }
            return billing.workspaceAccessRefreshRevision == revision
                && billing.workspaceAccess == .allowed && billing.accountAccessRecovery == nil
        }
        let valid = await revalidateHostedWorkspaceAccess(for: revision, authorizedWhile: authorized)
        // An overlapping forced read (for example, a recovered delivery) can
        // temporarily withdraw admission without changing the final revision.
        // Join it and resume only that interrupted discovery, never a failed one.
        guard !valid, !Task.isCancelled, generation == accountSessionGeneration,
              hostedWorkspaceValidationRevision == nil, billing.isRecheckingPreviouslyAllowedWorkspace,
              revision == billing.workspaceAccessRefreshRevision else { return valid }
        // Resume at most once. Another temporary withdrawal can leave no
        // discovery running and no new revision to wake the shell. In that
        // case offer Retry once Billing settles instead of waiting forever.
        defer {
            if !Task.isCancelled, isAuthenticated, generation == accountSessionGeneration,
               hostedWorkspaceValidationRevision == nil, hostedWorkspaceRevalidationFlight == nil,
               revision == billing.workspaceAccessRefreshRevision, billing.accountAccessRecovery == nil,
               billing.isRecheckingPreviouslyAllowedWorkspace || billing.workspaceAccess == .allowed {
                hostedWorkspaceValidationRevision = revision
                hostedWorkspaceRevalidationState = .failed(message: "Workspace verification was interrupted. Try again.")
            }
        }
        guard await billing.refreshOverview(forceRefresh: false), !Task.isCancelled,
              generation == accountSessionGeneration, authorized() else { return false }
        return await revalidateHostedWorkspaceAccess(for: revision, authorizedWhile: authorized)
    }

    @discardableResult
    func revalidateHostedWorkspaceAccess(
        for billingRevision: Int,
        force: Bool = false,
        authorizedWhile: (@MainActor @Sendable () -> Bool)? = nil
    ) async -> Bool {
        guard isAuthenticated, authorizedWhile?() != false else { return false }
        guard currentDefaultWorkspaceLimit == nil else { return false }

        if let activeFlight = hostedWorkspaceRevalidationFlight {
            if activeFlight.billingRevision == billingRevision,
               activeFlight.accountGeneration == accountSessionGeneration {
                WorkspaceAccessRefreshDiagnostics.record(
                    "workspace_revision=\(billingRevision) decision=join force=\(force)"
                )
                let didRefresh = await activeFlight.task.value
                if finalizeHostedWorkspaceRevalidation(
                    activeFlight,
                    didRefresh: didRefresh
                ) {
                    allowWidgetAgendaContent()
                    scheduleWidgetAgendaAfterAccess()
                }
                return hostedWorkspaceRevalidationSucceeded(
                    activeFlight,
                    didRefresh: didRefresh
                )
            }
            activeFlight.task.cancel()
            hostedWorkspaceRevalidationFlight = nil
        }

        if !force,
           hasCompletedHostedWorkspaceRevalidation(for: billingRevision) {
            WorkspaceAccessRefreshDiagnostics.record(
                "workspace_revision=\(billingRevision) decision=reuse"
            )
            if widgetAgendaAccessState != .allowed {
                allowWidgetAgendaContent()
                scheduleWidgetAgendaAfterAccess()
            }
            return true
        }

        let accountGeneration = accountSessionGeneration
        hostedWorkspaceValidationRevision = billingRevision
        hostedWorkspaceRevalidationState = .checking
        WorkspaceAccessRefreshDiagnostics.record(
            "workspace_revision=\(billingRevision) decision=reload force=\(force)"
        )
        let flightID = UUID()
        let refreshTask = Task { [weak self] in
            guard let self else { return false }
            return await self.run {
                try await self.loadWorkspace(forceBoardId: self.selectedBoardId, refreshWidget: false)
            }
        }
        let flight = HostedWorkspaceRevalidationFlight(
            id: flightID,
            billingRevision: billingRevision,
            accountGeneration: accountGeneration,
            authorizedWhile: authorizedWhile,
            task: refreshTask
        )
        hostedWorkspaceRevalidationFlight = flight
        let didRefresh = await refreshTask.value
        if finalizeHostedWorkspaceRevalidation(flight, didRefresh: didRefresh) {
            allowWidgetAgendaContent()
            scheduleWidgetAgendaAfterAccess()
        }
        WorkspaceAccessRefreshDiagnostics.record(
            "workspace_revision=\(billingRevision) decision=complete success=\(didRefresh)"
        )
        return hostedWorkspaceRevalidationSucceeded(flight, didRefresh: didRefresh)
    }

    private var hasCompletedWorkspaceAccessValidation: Bool {
        workspaceBootstrapState == .ready
            && hasCompletedInitialAccessCheck
            && workspaceAccessState == .available
    }

    func hasCompletedHostedWorkspaceRevalidation(
        for billingRevision: Int
    ) -> Bool {
        hostedWorkspaceValidationRevision == billingRevision
            && hostedWorkspaceRevalidationState == .idle
            && hasCompletedWorkspaceAccessValidation
    }

    func mayKeepTodayMounted(during billingAccess: BillingFeatureAccess, warmBillingRead: Bool, revision: Int) -> Bool {
        guard let verifiedTodayScope, verifiedTodayScope.session == workspaceSessionIdentity,
              verifiedTodayScope.workspace == selectedWorkspaceId, verifiedTodayScope.billingRevision == revision,
              hostedWorkspaceValidationRevision == revision, hasCompletedWorkspaceAccessValidation else { return false }
        switch hostedWorkspaceRevalidationState {
        case .idle: return warmBillingRead
        case .checking: return billingAccess == .allowed || warmBillingRead
        case .failed: return false
        }
    }

    func selectWorkspace(_ workspace: Workspace) async {
        await run { [self] in
            guard workspace.id != selectedWorkspaceId else { return }
            updateSelectedWorkspaceID(workspace.id)
            clearWorkspaceContent()
            try await loadWorkspace()
        }
    }

    #if DEBUG
    func appStoreScreenshotOwnedDemoWorkspace() async -> Workspace? {
        let ownershipMarker = AppStoreScreenshotSeedOwnership.ownershipMarker(
            apiBaseURL: configuration.apiBaseURL,
            accountID: authService.currentUser?.id,
            accountName: authService.accountName
        )
        if let selectedWorkspace, selectedWorkspace.archivedAt == nil,
           AppStoreScreenshotSeedOwnership.owns(selectedWorkspace, marker: ownershipMarker) {
            return selectedWorkspace
        }
        let catalog: [Workspace]
        if usesBoundedDiscoveryCatalogs {
            let owner = hostedStartupOwnerIdentity
            let operationAPI = api
            do {
                // Opt-in capture compatibility, never ordinary workspace startup.
                catalog = try await operationAPI.getWorkspaces(includeArchived: false)
                try ensureHostedStartupOwner(owner)
            } catch { return nil }
        } else {
            catalog = workspaces
        }
        return catalog
            .filter { $0.archivedAt == nil }
            .filter { AppStoreScreenshotSeedOwnership.owns($0, marker: ownershipMarker) }
            .sorted { $0.id < $1.id }
            .first
    }

    func appStoreScreenshotBoards(workspaceID: Int) async -> [Board] {
        guard usesBoundedDiscoveryCatalogs else { return boards }
        let owner = hostedStartupOwnerIdentity
        let operationAPI = api
        let selection = workspaceSelectionGeneration
        do {
            // The explicitly requested screenshot fixture keeps its complete name lookup.
            let result = try await operationAPI.getBoards(workspaceId: workspaceID)
            try ensureHostedStartupOwner(owner)
            guard workspaceSelectionGeneration == selection else { return [] }
            return result
        } catch { return [] }
    }

    func selectAppStoreDemoWorkspace(
        _ workspace: Workspace,
        forceBoardId: Int?
    ) async throws {
        if workspace.id != selectedWorkspaceId {
            updateSelectedWorkspaceID(workspace.id)
            clearWorkspaceContent(preserveAppStoreDemoSeed: true)
        }
        try await loadWorkspace(forceBoardId: forceBoardId)
    }
    #endif

    func setShowAgendaAcrossWorkspaces(_ value: Bool) {
        showAgendaAcrossWorkspaces = value
        UserDefaults.standard.set(value, forKey: Self.agendaAcrossWorkspacesDefaultsKey)
        Task { await refreshWidgetAgendaSnapshot() }
    }

    func saveWorkspace(_ workspace: Workspace) async {
        await run { [self] in
            let operationAPI = api
            let saved = try await operationAPI.saveWorkspace(workspace)
            try ensureCurrentAccountOperation()
            updateSelectedWorkspaceID(saved.id)
            clearWorkspaceContent()
            try await loadWorkspace()
            try await refreshWorkspaceCatalog()
        }
    }

    /// Keep known writes successful even when legacy graph reconciliation fails.
    func saveDiscoveredWorkspace(_ workspace: Workspace, account: UInt) async -> Workspace? {
        guard usesBoundedDiscoveryCatalogs, accountSessionGeneration == account else { return nil }
        guard let writeKey = beginDiscoveryWrite(kind: .workspace, id: workspace.id, account: account) else { return nil }
        defer { discoveryWritesInFlight.remove(writeKey) }
        let operationAPI = api, selection = workspaceSelectionGeneration, editorOpen = activeTaskOpenID
        do {
            try ensureAccountOperationIsCurrent(account)
            let saved = try await operationAPI.saveWorkspace(workspace)
            guard saved.id > 0 else { throw APIError.requestFailed(502, "The saved workspace could not be reconciled.") }
            guard accountSessionGeneration == account else { return saved }
            invalidateDiscoveryPoint(kind: .workspace, id: saved.id); workspaceDiscovery.acknowledgeMutation(); discoveryMutationRevision &+= 1
            if workspaceSelectionGeneration == selection, activeTaskOpenID == editorOpen {
                discoveredWorkspace = saved; updateSelectedWorkspaceID(saved.id); clearWorkspaceContent()
            }
            do {
                try ensureAccountOperationIsCurrent(account)
                if selectedWorkspaceId == saved.id { try await loadWorkspace() }
                try await refreshWorkspaceCatalog()
            } catch {
                if accountSessionGeneration == account { errorMessage = APIError.userFacingMessage(for: error) }
            }
            return saved
        } catch {
            recordDiscoveryWriteFailure(error, key: writeKey, account: account)
            return nil
        }
    }

    func saveDiscoveredBoard(_ board: Board, account: UInt, workspace: Int) async -> Board? {
        guard usesBoundedDiscoveryCatalogs, accountSessionGeneration == account, selectedWorkspaceId == workspace else { return nil }
        guard let writeKey = beginDiscoveryWrite(kind: .board, id: board.id, account: account) else { return nil }
        defer { discoveryWritesInFlight.remove(writeKey) }
        let operationAPI = api
        let selection = boardSelectionGeneration, pointRead = boardDiscoverySelectionRead
        let owner = hostedStartupOwnerIdentity, workspaceSelection = workspaceSelectionGeneration
        do {
            try ensureAccountOperationIsCurrent(account)
            var saved = try await operationAPI.saveBoard(board, workspaceId: workspace)
            guard saved.id > 0, saved.workspaceId == nil || saved.workspaceId == workspace else { throw APIError.requestFailed(502, "The saved board could not be reconciled.") }
            guard accountSessionGeneration == account, selectedWorkspaceId == workspace else { return saved }
            saved.workspaceId = workspace
            if boardDiscoverySelectionRead == pointRead { discoveredBoard = saved }
            if boardSelectionGeneration == selection { selectedBoardId = saved.id }
            boardDiscovery.acknowledgeMutation(); invalidateDiscoveryPoint(kind: .board, id: saved.id); discoveryMutationRevision &+= 1
            boardCount = nil
            boardCountRead = UUID()
            // A rename leaves membership unchanged. For a creation, use the server's
            // workspace total, even if the visible board page is filtered or incomplete.
            if board.id == 0, workspaceSelectionGeneration == workspaceSelection, hostedStartupOwnerIdentity == owner,
               !workspaceDiscovery.hasLostAuthority, workspaceDiscoveryPointID == nil || workspaceDiscoveryPointID == workspace {
                workspaceDiscoveryPointID = workspace
                invalidateDiscoveryPoint(kind: .workspace, id: workspace)
                await refreshSelectedWorkspacePoint(id: workspace, account: account, owner: owner, api: operationAPI)
            }
            return saved
        } catch {
            recordDiscoveryWriteFailure(error, key: writeKey, account: account, publishError: selectedWorkspaceId == workspace)
            return nil
        }
    }

    func deleteDiscoveredBoard(_ board: Board, account: UInt, workspace: Int) async -> Bool {
        guard usesBoundedDiscoveryCatalogs, accountSessionGeneration == account, selectedWorkspaceId == workspace else { return false }
        guard let writeKey = beginDiscoveryWrite(kind: .board, id: board.id, account: account) else { return false }
        defer { discoveryWritesInFlight.remove(writeKey) }
        let operationAPI = api
        do {
            try ensureAccountOperationIsCurrent(account)
            try await operationAPI.deleteBoard(board.id, workspaceId: workspace)
            guard accountSessionGeneration == account, selectedWorkspaceId == workspace else { return true }
            boardDiscovery.acknowledgeMutation(removedID: board.id); invalidateDiscoveryPoint(kind: .board, id: board.id); discoveryMutationRevision &+= 1
            boards.removeAll { $0.id == board.id }; columnsByBoard.removeValue(forKey: board.id)
            tasks.removeAll { $0.boardId == board.id }
            if discoveredBoard?.id == board.id { discoveredBoard = nil }
            if selectedBoardId == board.id { selectedBoardId = 0 }
            boardCount = nil
            boardCountRead = UUID()
            do { try await loadWorkspace() }
            catch { if accountSessionGeneration == account, selectedWorkspaceId == workspace { errorMessage = APIError.userFacingMessage(for: error) } }
            return true
        } catch {
            recordDiscoveryWriteFailure(error, key: writeKey, account: account, publishError: selectedWorkspaceId == workspace)
            return false
        }
    }

    private func reconcileDiscoveredWorkspaceReceipt(id: Int, account: UInt,
        preferred: Int?, selection: UInt, editorOpen: UUID?, restored: Workspace? = nil,
        api operationAPI: any KanbanAPIProviding) async {
        guard accountSessionGeneration == account else { return }
        workspaceDiscovery.acknowledgeMutation(removedID: id)
        invalidateDiscoveryPoint(kind: .workspace, id: id); discoveryMutationRevision &+= 1
        if discoveredWorkspace?.id == id { discoveredWorkspace = nil }
        let ownedSelection = workspaceSelectionGeneration == selection
        if let restored {
            workspaces.removeAll { $0.id == restored.id }
        } else {
            workspaces.removeAll { $0.id == id }
            if selectedWorkspaceId == id, workspaceSelectionGeneration == selection {
                updateSelectedWorkspaceID(0)
                clearWorkspaceContent(preserveTaskEditorOwnership: activeTaskOpenID != editorOpen)
            }
        }
        let reconciliationSelection = ownedSelection ? workspaceSelectionGeneration : selection
        do {
            try ensureAccountOperationIsCurrent(account)
            try await reconcileWorkspaceLifecycle(preferredWorkspaceId: preferred,
                expectedSelectionGeneration: reconciliationSelection, api: operationAPI,
                preserveReplacementEditor: true, expectedEditorOpenID: editorOpen)
        } catch {
            if accountSessionGeneration == account { errorMessage = APIError.userFacingMessage(for: error) }
        }
    }

    func refreshWorkspaceCatalog() async throws {
        if usesBoundedDiscoveryCatalogs {
            await loadWorkspaceDiscovery(query: workspaceDiscovery.query, archive: workspaceDiscovery.archive)
            return
        }
        let expectedAccountGeneration = accountSessionGeneration
        let operationAPI = api
        let loaded = try await operationAPI.getWorkspaces(includeArchived: true)
        try ensureAccountOperationIsCurrent(expectedAccountGeneration)
        workspaceCatalog = loaded.sorted(by: Self.workspaceCatalogSort)
    }

    func archiveWorkspace(_ workspace: Workspace) async throws {
        let expectedAccountGeneration = accountSessionGeneration
        let expectedSelectionGeneration = workspaceSelectionGeneration
        let operationAPI = api
        let bounded = usesBoundedDiscoveryCatalogs, editorOpen = activeTaskOpenID
        let writeKey = bounded ? beginDiscoveryWrite(kind: .workspace, id: workspace.id, account: expectedAccountGeneration) : nil
        guard !bounded || writeKey != nil else { throw APIError.requestFailed(409, "Workspace write requires an explicit metadata recheck.") }
        defer { if let writeKey { discoveryWritesInFlight.remove(writeKey) } }
        do { try await operationAPI.archiveWorkspace(workspace.id) }
        catch { if let writeKey { recordDiscoveryWriteFailure(error, key: writeKey, account: expectedAccountGeneration) }; throw error }
        if bounded {
            await reconcileDiscoveredWorkspaceReceipt(id: workspace.id, account: expectedAccountGeneration,
                preferred: workspace.id == selectedWorkspaceId ? nil : selectedWorkspaceId,
                selection: expectedSelectionGeneration, editorOpen: editorOpen, api: operationAPI)
            return
        }
        try ensureAccountOperationIsCurrent(expectedAccountGeneration)
        try await reconcileWorkspaceLifecycle(
            preferredWorkspaceId: workspace.id == selectedWorkspaceId ? nil : selectedWorkspaceId,
            expectedSelectionGeneration: expectedSelectionGeneration,
            api: operationAPI
        )
    }

    func restoreWorkspace(_ workspace: Workspace) async throws {
        let expectedAccountGeneration = accountSessionGeneration
        let expectedSelectionGeneration = workspaceSelectionGeneration
        let operationAPI = api
        let currentWorkspaceId = selectedWorkspaceId
        let bounded = usesBoundedDiscoveryCatalogs, editorOpen = activeTaskOpenID
        let writeKey = bounded ? beginDiscoveryWrite(kind: .workspace, id: workspace.id, account: expectedAccountGeneration) : nil
        guard !bounded || writeKey != nil else { throw APIError.requestFailed(409, "Workspace write requires an explicit metadata recheck.") }
        defer { if let writeKey { discoveryWritesInFlight.remove(writeKey) } }
        do {
            let restored = try await operationAPI.restoreWorkspace(workspace.id)
            if bounded {
                await reconcileDiscoveredWorkspaceReceipt(id: workspace.id, account: expectedAccountGeneration,
                    preferred: currentWorkspaceId, selection: expectedSelectionGeneration, editorOpen: editorOpen, restored: restored, api: operationAPI)
                return
            }
            try ensureAccountOperationIsCurrent(expectedAccountGeneration)
            try await reconcileWorkspaceLifecycle(
                preferredWorkspaceId: currentWorkspaceId,
                expectedSelectionGeneration: expectedSelectionGeneration,
                api: operationAPI
            )
        } catch {
            if let writeKey { recordDiscoveryWriteFailure(error, key: writeKey, account: expectedAccountGeneration) }
            try ensureAccountOperationIsCurrent(expectedAccountGeneration)
            if case .billingUnavailable(let issue) = WorkspaceRestoreFailureResolution.resolve(error) {
                workspaceAccessState = .billingUnavailable(issue)
                writeWidgetBillingUnavailableSnapshot()
            }
            throw error
        }
    }

    func deleteWorkspacePermanently(_ workspace: Workspace) async throws {
        let expectedAccountGeneration = accountSessionGeneration
        let expectedSelectionGeneration = workspaceSelectionGeneration
        let operationAPI = api
        let currentWorkspaceID = selectedWorkspaceId
        let bounded = usesBoundedDiscoveryCatalogs, editorOpen = activeTaskOpenID
        let writeKey = bounded ? beginDiscoveryWrite(kind: .workspace, id: workspace.id, account: expectedAccountGeneration) : nil
        guard !bounded || writeKey != nil else { throw APIError.requestFailed(409, "Workspace write requires an explicit metadata recheck.") }
        defer { if let writeKey { discoveryWritesInFlight.remove(writeKey) } }
        do { try await operationAPI.deleteWorkspacePermanently(workspace.id) }
        catch { if let writeKey { recordDiscoveryWriteFailure(error, key: writeKey, account: expectedAccountGeneration) }; throw error }
        if bounded {
            await reconcileDiscoveredWorkspaceReceipt(id: workspace.id, account: expectedAccountGeneration,
                preferred: currentWorkspaceID, selection: expectedSelectionGeneration, editorOpen: editorOpen, api: operationAPI)
            return
        }
        try ensureAccountOperationIsCurrent(expectedAccountGeneration)
        try await reconcileWorkspaceLifecycle(
            preferredWorkspaceId: currentWorkspaceID,
            expectedSelectionGeneration: expectedSelectionGeneration,
            api: operationAPI
        )
    }

    func startTask(boardId: Int? = nil, columnName: String? = nil, dueAt: Date? = nil, startAt: Date? = nil) {
        if usesBoundedDiscoveryCatalogs {
            startHostedTask(boardId: boardId, columnName: columnName, dueAt: dueAt, startAt: startAt)
            return
        }
        let board = boardId.flatMap { id in boards.first { $0.id == id } } ?? selectedBoard ?? boards.first
        guard let board else { return }
        presentNewTask(board: board, columnName: columnName ?? columnsByBoard[board.id]?.first?.columnName ?? "Open", dueAt: dueAt, startAt: startAt)
    }

    private func startHostedTask(boardId: Int?, columnName: String?, dueAt: Date?, startAt: Date?) {
        // An explicit new-create intent keeps the existing editor intact until
        // the destination is proven, then intentionally opens a new presentation.
        guard !isPreparingTaskCreation, authService.isAuthenticated, !isWorkspaceAccessLocked,
              !boardDiscovery.hasLostAuthority, selectedWorkspaceId > 0,
              let boardID = boardId ?? (selectedBoardId > 0 ? selectedBoardId : selectedBoard?.id),
              boardID > 0 else { return }
        let account = accountSessionGeneration
        let workspaceID = selectedWorkspaceId
        let workspaceIntent = workspaceSelectionGeneration
        let boardIntent = boardSelectionGeneration
        let operationAPI = api
        let apiIdentity = ObjectIdentifier(operationAPI as AnyObject)
        let authIdentity = ObjectIdentifier(authService as AnyObject)
        let session = authService.sessionGeneration
        let editorOpen = activeTaskOpenID
        let editorTask = selectedTask
        let editorPresented = isTaskEditorPresented
        let intent = UUID()
        taskCreationIntent = intent
        isPreparingTaskCreation = true
        errorMessage = nil
        let verifyOwner = { [weak self] in
            guard let self else { throw CancellationError() }
            try self.ensureAccountOperationIsCurrent(account)
            guard self.usesBoundedDiscoveryCatalogs, self.authService.isAuthenticated,
                  !self.isWorkspaceAccessLocked, !self.boardDiscovery.hasLostAuthority,
                  self.taskCreationIntent == intent, self.selectedWorkspaceId == workspaceID,
                  self.workspaceSelectionGeneration == workspaceIntent,
                  self.boardSelectionGeneration == boardIntent,
                  ObjectIdentifier(self.api as AnyObject) == apiIdentity,
                  ObjectIdentifier(self.authService as AnyObject) == authIdentity,
                  self.authService.sessionGeneration == session,
                  self.activeTaskOpenID == editorOpen, self.selectedTask == editorTask,
                  self.isTaskEditorPresented == editorPresented else { throw CancellationError() }
        }
        taskCreationFlight = Task { [weak self] in
            guard let self else { return }
            defer {
                if self.taskCreationIntent == intent {
                    self.isPreparingTaskCreation = false
                    self.taskCreationFlight = nil
                }
            }
            do {
                try verifyOwner()
                let board = try await operationAPI.getEditorBoard(workspaceID: workspaceID, boardID: boardID)
                try verifyOwner()
                guard board.id == boardID, board.workspaceId == workspaceID, board.notes != nil else {
                    throw APIError.requestFailed(502, "Task destination could not be confirmed.")
                }
                let selection = try await operationAPI.getEditorColumnSelection(
                    workspaceID: workspaceID, boardID: boardID, name: columnName ?? "")
                try verifyOwner()
                try self.validateCreationColumnSelection(selection, boardID: boardID)
                let category = columnName ?? selection.firstConfiguredColumn?.name ?? selection.defaultCategory
                self.presentNewTask(board: board, columnName: category, dueAt: dueAt, startAt: startAt)
            } catch is CancellationError {
                return
            } catch {
                do { try verifyOwner() } catch { return }
                self.errorMessage = APIError.userFacingMessage(for: error)
            }
        }
    }

    private func validateCreationColumnSelection(_ selection: TaskEditorColumnSelection, boardID: Int) throws {
        guard !selection.collectionVersion.isEmpty else {
            throw APIError.requestFailed(502, "Task destination could not be confirmed.")
        }
        for item in [selection.selected, selection.firstConfiguredColumn].compactMap({ $0 }) {
            guard let column = item.details, item.id > 0, item.id == column.id,
                  item.boardId == boardID, column.boardId == boardID,
                  item.name == column.columnName, item.position == column.position else {
                throw APIError.requestFailed(502, "Task destination could not be confirmed.")
            }
        }
    }

    private func cancelTaskCreation() {
        taskCreationIntent = UUID()
        taskCreationFlight?.cancel()
        taskCreationFlight = nil
        isPreparingTaskCreation = false
    }

    private func presentNewTask(board: Board, columnName: String, dueAt: Date?, startAt: Date?) {
        legacyStepTitleBaselines = [:]
        activeTaskOpenID = nil
        stepCatalogViewport.close()
        stepOrderCatalogViewport.close()
        activeStepMutationID = nil
        taskEditorSaveReceipt = nil
        editorCatalogViewport.close()
        editorTagCatalogViewport.close()
        clearTaskAttachmentState()
        clearTaskActivityState()
        var task = KanbanTask.blank(boardId: board.id, columnName: columnName)
        task.startAt = startAt
        task.dueAt = dueAt
        selectedTask = task
        selectedTaskSteps = []
        selectedTaskWorkspaceId = selectedWorkspaceId
        selectedTaskWorkspaceName = selectedWorkspaceName
        selectedTaskWorkspaceData = nil
        taskEditorPresentationMode = .create
        isTaskEditorPresented = true
        if usesBoundedEditorCatalogs {
            let openID = UUID()
            activeTaskOpenID = openID
            selectedTaskWorkspaceData = TaskEditorWorkspaceData(workspaceId: selectedWorkspaceId,
                workspaceName: selectedWorkspaceName, boards: [], columnsByBoard: [:], tagCatalog: [], taskLists: [],
                isLoading: true, errorMessage: nil)
            let workspaceID = selectedWorkspaceId, name = selectedWorkspaceName
            Task { await loadTaskEditorWorkspaceMetadata(workspaceId: workspaceID, workspaceName: name, taskOpenID: openID) }
        }
    }

    func openVerifiedKoraTask(_ task: KanbanTask, workspaceId: Int) async {
        guard isAuthenticated, !isWorkspaceAccessLocked, selectedWorkspaceId == workspaceId,
              task.id > 0, task.boardId > 0, task.workspaceId == nil || task.workspaceId == workspaceId
        else { return }
        // The exact lookup owns scalar identity/location data, but may omit
        // checklist relationships. Keep them visible until getSteps reconciles them.
        var freshTask = task
        if let cached = tasks.first(where: { $0.id == task.id }), freshTask.steps == nil {
            freshTask.steps = cached.steps
            freshTask.checklistCount = task.checklistCount ?? cached.checklistCount
            freshTask.completedChecklistCount = task.completedChecklistCount ?? cached.completedChecklistCount
        }
        upsertTask(freshTask, workspaceId: workspaceId)
        selectedBoardId = task.boardId
        requestedAppPage = .boards
        await openTask(freshTask)
    }

    func openVerifiedAgendaTask(_ task: KanbanTask, workspaceId: Int,
                                  expectedAccountGeneration: UInt, expectedOpenID: UUID?) async {
        guard isSignedIn, configuration.authMode != .localDevelopment, isAuthenticated,
              workspaceId != selectedWorkspaceId || !isWorkspaceAccessLocked,
              accountSessionGeneration == expectedAccountGeneration, activeTaskOpenID == expectedOpenID,
              task.id > 0, task.boardId > 0, workspaceId > 0, task.workspaceId == workspaceId,
              !Task.isCancelled else { return }
        await openTask(task, prefersVerifiedScalar: true)
    }

    func openTask(_ task: KanbanTask) async {
        await openTask(task, prefersVerifiedScalar: false)
    }

    private func openTask(_ task: KanbanTask, prefersVerifiedScalar: Bool) async {
        guard !taskWasDeleted(task.id, workspaceID: resolvedWorkspaceId(for: task)) else { return }
        legacyStepTitleBaselines = [:]
        cancelTaskCreation()
        taskEditorSaveReceipt = nil
        stepCatalogViewport.close()
        stepOrderCatalogViewport.close()
        activeStepMutationID = nil
        editorCatalogViewport.close()
        editorTagCatalogViewport.close()
        let taskOpenID = UUID()
        activeTaskOpenID = taskOpenID
        clearTaskAttachmentState()
        clearTaskActivityState()
        var didFinishOpen = false
        let didOpen = await run { [self] in
            do {
                let operationAPI = api
                let workspaceId = resolvedWorkspaceId(for: task)
                let isCurrentWorkspace = workspaceId == selectedWorkspaceId
                let currentTask = isCurrentWorkspace && !prefersVerifiedScalar ? tasks.first { $0.id == task.id } ?? task : task
                try ensureTaskOpenIsCurrent(taskOpenID)
                selectedTaskWorkspaceId = workspaceId
                selectedTaskWorkspaceName = task.workspaceName ?? workspaces.first { $0.id == workspaceId }?.name
                let usesPagedSteps = isSignedIn && configuration.authMode != .localDevelopment && task.id > 0
                selectedTask = usesPagedSteps || !isCurrentWorkspace ? currentTask : nil
                if usesPagedSteps {
                    taskEditorPresentationMode = .edit(taskID: currentTask.id)
                    isTaskEditorPresented = true
                }
                selectedTaskWorkspaceData = !usesBoundedEditorCatalogs ? nil : TaskEditorWorkspaceData(
                    workspaceId: workspaceId,
                    workspaceName: selectedTaskWorkspaceName ?? "Workspace",
                    boards: [],
                    columnsByBoard: [:],
                    tagCatalog: [],
                    taskLists: [],
                    isLoading: true,
                    errorMessage: nil
                )
                selectedTaskSteps = []
                selectedTaskActivityEntries = []
                // Hosted checklists own a paged catalog; legacy editors still
                // wait for a complete graph before capturing their initial draft.
                let skipsCompleteStepRead = task.id == 0 || usesPagedSteps
                async let loadedSteps = skipsCompleteStepRead
                    ? []
                    : operationAPI.getSteps(taskId: task.id, workspaceId: workspaceId)
                // Checklist and destination/tag metadata have independent bounded
                // readers. Start both under the same editor lifetime instead of
                // leaving the visible checklist waiting for unrelated options.
                async let hostedStepsLoaded: Void = loadInitialEditorSteps(
                    enabled: usesPagedSteps, taskOpenID: taskOpenID
                )
                if usesBoundedEditorCatalogs {
                    await loadTaskEditorWorkspaceMetadata(
                        workspaceId: workspaceId,
                        workspaceName: selectedTaskWorkspaceName ?? "Workspace",
                        taskOpenID: taskOpenID
                    )
                    try ensureTaskOpenIsCurrent(taskOpenID)
                }
                let steps = try await loadedSteps
                await hostedStepsLoaded
                try ensureTaskOpenIsCurrent(taskOpenID)
                // Local editors capture a complete graph atomically. Hosted
                // editors render their independently owned catalog's loading
                // state and cannot save dirty steps before it is coherent.
                var editableTask = currentTask
                if !usesPagedSteps {
                    editableTask.steps = steps
                    editableTask.checklistCount = steps.count
                    editableTask.completedChecklistCount = steps.filter(\.isComplete).count
                }
                if !usesPagedSteps {
                    selectedTask = editableTask
                    selectedTaskSteps = steps
                    legacyStepTitleBaselines = Dictionary(uniqueKeysWithValues: steps.map { ($0.id, $0.title) })
                }
                taskEditorPresentationMode = .edit(taskID: currentTask.id)
                isTaskEditorPresented = true
                if !usesPagedSteps && isCurrentWorkspace {
                    // Keep the board card consistent with the editor's authoritative
                    // checklist, including a genuinely empty checklist.
                    var hydratedTask = prefersVerifiedScalar ? currentTask : tasks.first { $0.id == task.id } ?? currentTask
                    hydratedTask.steps = steps
                    hydratedTask.checklistCount = steps.count
                    hydratedTask.completedChecklistCount = steps.filter(\.isComplete).count
                    upsertTask(hydratedTask, workspaceId: workspaceId)
                }
                taskEditorPresentationMode = .edit(taskID: currentTask.id)
                isTaskEditorPresented = true
                didFinishOpen = true
            } catch {
                guard activeTaskOpenID == taskOpenID else {
                    throw CancellationError()
                }
                throw error
            }
        }
        guard didOpen, didFinishOpen, activeTaskOpenID == taskOpenID else { return }
        await loadSelectedTaskActivity()
    }

    @discardableResult
    func saveTask(_ task: KanbanTask, steps: [TaskStep]) async -> Bool {
        if usesBoundedDiscoveryCatalogs {
            guard canDispatchTaskEditorOperation(accountGeneration: accountSessionGeneration, openID: activeTaskOpenID) else {
                return false
            }
        }
        if usesBoundedEditorCatalogs, let openID = activeTaskOpenID {
            return await saveOwnedEditorTask(task, steps: steps, openID: openID)
        }
        return await run { [self] in
            var normalized = task
            normalized.title = task.title.trimmingCharacters(in: .whitespacesAndNewlines)
            normalized.colorKey = task.colorKey ?? task.priority ?? Priority.none.rawValue
            normalized.priority = task.priority ?? task.colorKey ?? Priority.none.rawValue
            let workspaceId = try requireEditorWorkspaceId()
            let saved = try await api.saveTask(normalized, workspaceId: workspaceId)
            try ensureCurrentAccountOperation()
            let savedWithContext = taskWithEditorWorkspaceContext(saved, workspaceId: workspaceId)
            upsertTask(savedWithContext, workspaceId: workspaceId)
            for (index, step) in steps.enumerated() where step.title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == false {
                if step.id == 0 {
                    _ = try await api.saveStep(TaskStep(id: 0, taskId: saved.id, title: step.title, isComplete: step.isComplete,
                        position: index, completedAt: step.completedAt), workspaceId: workspaceId)
                } else if let originalTitle = legacyStepTitleBaselines[step.id], originalTitle != step.title {
                    let receipt = try await renameChecklistStep(step, expectedTitle: originalTitle, workspaceID: workspaceId, operationAPI: api)
                    legacyStepTitleBaselines[step.id] = receipt.title
                }
                try ensureCurrentAccountOperation()
            }
            selectedTask = savedWithContext
            let loadedSteps = try await api.getSteps(taskId: saved.id, workspaceId: workspaceId)
            try ensureCurrentAccountOperation()
            selectedTaskSteps = loadedSteps
            if task.id == 0 {
                await loadSelectedTaskActivity()
                try ensureCurrentAccountOperation()
            }
            try await refreshAfterEditorMutation(forceBoardId: saved.boardId)
            markTaskDataChanged()
        }
    }

    private struct StepFieldIntent {
        let expectedTitleForRename: String?
        let desiredCompletion: Bool?
    }

    private func saveOwnedEditorTask(_ task: KanbanTask, steps: [TaskStep], openID: UUID) async -> Bool {
        guard taskEditorSaveReceipt == nil, activeTaskEditorSaveOpenID != openID,
              activeStepMutationID == nil, !stepCatalogViewport.isWriting, !stepOrderCatalogViewport.isWriting,
              !usesBoundedEditorSteps || !stepCatalogViewport.hasLostAuthority else { return false }
        if usesBoundedEditorSteps, !steps.isEmpty, !hasCoherentEditorSteps { return false }
        activeTaskEditorSaveOpenID = openID
        defer { if activeTaskEditorSaveOpenID == openID { activeTaskEditorSaveOpenID = nil } }
        let account = accountSessionGeneration, workspaceID = selectedTaskWorkspaceId
        let operationAPI = api
        let priorSteps = selectedTaskSteps
        let stepContext = stepOwnerIdentity
        let usesHostedSteps = isSignedIn && configuration.authMode != .localDevelopment
        // Freeze field intent before the parent save suspends. Its response can
        // arrive after a checkbox receipt or refresh has advanced the live baselines.
        var fieldIntents: [Int: StepFieldIntent] = [:]
        for step in steps where step.id > 0 && !step.title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            // A missing baseline remains a non-dispatchable child. Preserve the
            // existing parent acknowledgement/recovery path in the loop below.
            guard let original = stepCatalogViewport.persistedStep(for: step.id)
                ?? priorSteps.first(where: { $0.id == step.id }) else { continue }
            let title = stepCatalogViewport.originalTitle(for: step.id) ?? original.title
            let completion = stepCatalogViewport.originalCompletion(for: step.id) ?? original.isComplete
            fieldIntents[step.id] = StepFieldIntent(
                expectedTitleForRename: step.title == title ? nil : title,
                desiredCompletion: step.isComplete == completion ? nil : step.isComplete
            )
        }

        var receipt = TaskEditorSaveReceipt(accountGeneration: account, openID: openID, workspaceID: workspaceID,
            originalTaskID: task.id, taskID: task.id > 0 ? task.id : nil,
            submittedSteps: steps)
        var dispatchedWrite = false
        var acknowledgedTask = false
        errorMessage = nil
        do {
            try ensureTaskEditorMetadataOperationIsCurrent(accountGeneration: account, workspaceID: workspaceID, taskOpenID: openID)
            var normalized = task
            normalized.title = task.title.trimmingCharacters(in: .whitespacesAndNewlines)
            normalized.colorKey = task.colorKey ?? task.priority ?? Priority.none.rawValue
            normalized.priority = task.priority ?? task.colorKey ?? Priority.none.rawValue
            receipt.hasUnidentifiedCreate = task.id == 0
            dispatchedWrite = true
            let saved = try await operationAPI.saveTask(normalized, workspaceId: workspaceID)
            receipt.taskID = saved.id
            receipt.hasUnidentifiedCreate = false
            guard isTaskEditorMetadataOperationCurrent(accountGeneration: account, workspaceID: workspaceID, taskOpenID: openID) else { return false }
            guard saved.id > 0, task.id == 0 || saved.id == task.id else {
                receipt.hasUnidentifiedCreate = true
                throw APIError.requestFailed(502, "The saved task identity could not be confirmed.")
            }
            acknowledgedTask = true
            var contextualTask = taskWithEditorWorkspaceContext(saved, workspaceId: workspaceID)
            if usesHostedSteps && task.id > 0 {
                // Scalar receipts cannot temporarily advertise an empty complete graph.
                contextualTask.steps = nil
                contextualTask.checklistCount = stepCatalogViewport.totalCount
                    ?? selectedTask?.checklistCount ?? contextualTask.checklistCount
                contextualTask.completedChecklistCount = stepCatalogViewport.completedCount
                    ?? selectedTask?.completedChecklistCount ?? contextualTask.completedChecklistCount
            }
            upsertTask(contextualTask, workspaceId: workspaceID)
            for (index, step) in steps.enumerated() where !step.title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                try Task.checkCancellation()
                receipt.hasUnidentifiedCreate = step.id == 0
                let acknowledged: TaskStep
                if step.id == 0 {
                    acknowledged = try await operationAPI.saveStep(TaskStep(id: 0, taskId: saved.id,
                        title: step.title, isComplete: step.isComplete, position: index, completedAt: step.completedAt), workspaceId: workspaceID)
                } else {
                    guard let intent = fieldIntents[step.id],
                        let original = stepCatalogViewport.persistedStep(for: step.id)
                        ?? priorSteps.first(where: { $0.id == step.id }) else { throw CancellationError() }
                    var current = original
                    if let baseline = intent.expectedTitleForRename {
                        current = try await renameChecklistStep(step, expectedTitle: baseline, workspaceID: workspaceID,
                            operationAPI: operationAPI, editorContext: stepContext)
                    }
                    if let completion = intent.desiredCompletion {
                        current = try await setChecklistCompletion(step, workspaceID: workspaceID,
                            isComplete: completion, operationAPI: operationAPI, editorContext: stepContext)
                    }
                    acknowledged = current
                    if isTaskEditorMetadataOperationCurrent(accountGeneration: account, workspaceID: workspaceID, taskOpenID: openID) {
                        stepCatalogViewport.acknowledgeFieldMutation(acknowledged, renamedTitle: intent.expectedTitleForRename != nil ? step.title : nil)
                    }
                }
                receipt.acknowledgedSteps[index] = acknowledged
                receipt.hasUnidentifiedCreate = false
                guard isTaskEditorMetadataOperationCurrent(accountGeneration: account, workspaceID: workspaceID, taskOpenID: openID) else { return false }
                guard acknowledged.id > 0, acknowledged.taskId == saved.id,
                      step.id == 0 || acknowledged.id == step.id else {
                    receipt.hasUnidentifiedCreate = true
                    throw APIError.requestFailed(502, "The saved checklist identity could not be confirmed.")
                }
            }
            // All writes are acknowledged. A read outage must not invite another create.
            var reconciledSteps = priorSteps
            for acknowledged in receipt.acknowledgedSteps.sorted(by: { $0.key < $1.key }).map(\.value) {
                if let index = reconciledSteps.firstIndex(where: { $0.id == acknowledged.id }) {
                    reconciledSteps[index] = acknowledged
                } else { reconciledSteps.append(acknowledged) }
            }
            if !usesHostedSteps {
                do { reconciledSteps = try await operationAPI.getSteps(taskId: saved.id, workspaceId: workspaceID) }
                catch {
                    guard isTaskEditorMetadataOperationCurrent(accountGeneration: account, workspaceID: workspaceID, taskOpenID: openID) else { return false }
                    await handleOwnedEditorSaveFailure(error)
                }
            }
            guard isTaskEditorMetadataOperationCurrent(accountGeneration: account, workspaceID: workspaceID, taskOpenID: openID) else { return false }
            if !editorCatalogViewport.hasLostAuthority && !editorTagCatalogViewport.hasLostAuthority {
                var hydratedTask = contextualTask
                if !usesHostedSteps || task.id == 0 {
                    // The submitted new-task draft is genuinely complete; a retained existing window is not.
                    hydratedTask.steps = reconciledSteps
                    hydratedTask.checklistCount = reconciledSteps.count
                    hydratedTask.completedChecklistCount = reconciledSteps.filter(\.isComplete).count
                } else {
                    hydratedTask.steps = nil
                    hydratedTask.checklistCount = stepCatalogViewport.totalCount ?? selectedTask?.checklistCount
                    hydratedTask.completedChecklistCount = stepCatalogViewport.completedCount ?? selectedTask?.completedChecklistCount
                    for acknowledged in receipt.acknowledgedSteps.values {
                        stepCatalogViewport.acknowledge(acknowledged, submitted: steps.first { $0.id == acknowledged.id })
                    }
                    await loadEditorSteps()
                    guard isTaskEditorMetadataOperationCurrent(accountGeneration: account, workspaceID: workspaceID, taskOpenID: openID) else { return false }
                    // The task acknowledgement owns scalar fields, not a complete
                    // checklist graph. Only a coherent full window can supply children.
                    if hasCoherentEditorSteps,
                       stepCatalogViewport.totalCount == stepCatalogViewport.window?.items.count {
                        hydratedTask.steps = stepCatalogViewport.window?.items
                    } else {
                        hydratedTask.steps = nil
                    }
                    hydratedTask.checklistCount = stepCatalogViewport.totalCount
                        ?? selectedTask?.checklistCount ?? hydratedTask.checklistCount
                    hydratedTask.completedChecklistCount = stepCatalogViewport.completedCount
                        ?? selectedTask?.completedChecklistCount ?? hydratedTask.completedChecklistCount
                }
                upsertTask(hydratedTask, workspaceId: workspaceID)
                selectedTask = hydratedTask
                selectedTaskSteps = usesHostedSteps && task.id > 0 ? [] : reconciledSteps
            }
            markTaskDataChanged()
            return true
        } catch {
            guard isTaskEditorMetadataOperationCurrent(accountGeneration: account, workspaceID: workspaceID, taskOpenID: openID) else { return false }
            await handleOwnedEditorSaveFailure(error)
            guard isTaskEditorMetadataOperationCurrent(accountGeneration: account, workspaceID: workspaceID, taskOpenID: openID) else { return false }
            if acknowledgedTask { markTaskDataChanged() }
            if !acknowledgedTask && Self.isDefiniteTaskMoveConflict(error) {
                return false
            }
            guard dispatchedWrite else { return false }
            taskEditorSaveReceipt = receipt
            // Includes cancellation after dispatch: no automatic replay of an unknown acknowledgement.
            errorMessage = "Some task changes may have been saved. Check saved changes before saving again; your draft is retained."
            return false
        }
    }

    private static func isDefiniteTaskMoveConflict(_ error: any Error) -> Bool {
        guard let error = error as? APIError else { return false }
        return error.statusCode == 409 && error.problemCode == "task_move_conflict"
    }

    private func handleOwnedEditorSaveFailure(_ error: any Error) async {
        if error is AuthError || (error as? APIError)?.statusCode.map({ [401, 402, 403, 404].contains($0) }) == true {
            editorCatalogViewport.retireDeniedAuthority()
            editorTagCatalogViewport.retireAuthority()
            reconcileEditorCatalogAuthority()
        }
        await handleRefreshError(error, markInitialCheckComplete: true)
    }

    @discardableResult
    func reconcileTaskEditorSaveReceipt() async -> Bool {
        guard var receipt = taskEditorSaveReceipt, let openID = activeTaskOpenID,
              receipt.openID == openID, receipt.accountGeneration == accountSessionGeneration,
              receipt.workspaceID == selectedTaskWorkspaceId,
              let taskID = receipt.taskID, taskID > 0 else { return false }
        let account = accountSessionGeneration, workspaceID = selectedTaskWorkspaceId
        let operationAPI = api
        let usesHostedMetadata = usesBoundedDiscoveryCatalogs
        do {
            let task: KanbanTask
            if usesHostedMetadata {
                task = try await operationAPI.getTaskMetadata(taskId: taskID, workspaceId: workspaceID)
            } else {
                task = try await operationAPI.getTask(taskId: taskID, workspaceId: workspaceID)
            }
            try ensureTaskEditorMetadataOperationIsCurrent(accountGeneration: account, workspaceID: workspaceID, taskOpenID: openID)
            guard ObjectIdentifier(api as AnyObject) == ObjectIdentifier(operationAPI as AnyObject) else { return false }
            let requiredIDs = Set(receipt.submittedSteps.filter { $0.id > 0 }.map(\.id))
                .union(receipt.acknowledgedSteps.values.map(\.id))
            var freshSteps: [TaskStep] = []
            if usesHostedMetadata {
                for stepID in requiredIDs.sorted() {
                    freshSteps.append(try await operationAPI.getStep(workspaceID: workspaceID, taskID: taskID, stepID: stepID))
                    try ensureTaskEditorMetadataOperationIsCurrent(accountGeneration: account, workspaceID: workspaceID, taskOpenID: openID)
                    guard ObjectIdentifier(api as AnyObject) == ObjectIdentifier(operationAPI as AnyObject) else { return false }
                }
            } else {
                freshSteps = try await operationAPI.getSteps(taskId: taskID, workspaceId: workspaceID)
                try ensureTaskEditorMetadataOperationIsCurrent(accountGeneration: account, workspaceID: workspaceID, taskOpenID: openID)
            }
            guard ObjectIdentifier(api as AnyObject) == ObjectIdentifier(operationAPI as AnyObject) else { return false }
            guard task.id == taskID, task.workspaceId == nil || task.workspaceId == workspaceID,
                  freshSteps.allSatisfy({ $0.id > 0 && $0.taskId == taskID }),
                  Set(freshSteps.map(\.id)).count == freshSteps.count,
                  requiredIDs.isSubset(of: Set(freshSteps.map(\.id))), !receipt.hasUnidentifiedCreate else {
                errorMessage = "A checklist or task create could not be identified safely. Your draft is retained; it will not be created again automatically."
                return false
            }
            receipt.isReconciled = true
            taskEditorSaveReceipt = receipt
            return true
        } catch {
            guard isTaskEditorMetadataOperationCurrent(accountGeneration: account, workspaceID: workspaceID, taskOpenID: openID),
                  ObjectIdentifier(api as AnyObject) == ObjectIdentifier(operationAPI as AnyObject) else { return false }
            await handleOwnedEditorSaveFailure(error)
            guard isTaskEditorMetadataOperationCurrent(accountGeneration: account, workspaceID: workspaceID, taskOpenID: openID),
                  ObjectIdentifier(api as AnyObject) == ObjectIdentifier(operationAPI as AnyObject) else { return false }
            errorMessage = "Saved changes could not be checked. Your draft is retained and Save remains paused."
            return false
        }
    }

    /// Merge real IDs only. Never replace newer task fields or guess reordered unsaved rows.
    func applyTaskEditorSaveReceipt(to draft: KanbanTask, steps: [TaskStep]) -> (KanbanTask, [TaskStep])? {
        guard let receipt = taskEditorSaveReceipt, receipt.isReconciled, let taskID = receipt.taskID,
              isTaskEditorMetadataOperationCurrent(accountGeneration: receipt.accountGeneration,
                  workspaceID: receipt.workspaceID, taskOpenID: receipt.openID),
              draft.id == receipt.originalTaskID || draft.id == taskID else { return nil }
        if receipt.originalTaskID > 0 && receipt.submittedSteps.allSatisfy({ $0.id > 0 }) {
            taskEditorSaveReceipt = nil
            return (draft, steps)
        }
        guard steps.count == receipt.submittedSteps.count else { return nil }
        var updatedSteps = steps
        for (index, acknowledged) in receipt.acknowledgedSteps where receipt.submittedSteps[index].id == 0 {
            var current = steps[index]
            current.id = receipt.submittedSteps[index].id
            guard current == receipt.submittedSteps[index] else { return nil }
            updatedSteps[index].id = acknowledged.id
            updatedSteps[index].taskId = taskID
        }
        var updatedTask = draft
        updatedTask.id = taskID
        taskEditorSaveReceipt = nil
        return (updatedTask, updatedSteps)
    }

    func loadSelectedTaskActivity() async {
        await loadSelectedTaskActivityPage(.newest)
    }

    func loadOlderTaskActivity() async {
        await loadSelectedTaskActivityPage(.older)
    }

    func loadNewerTaskActivity() async {
        await loadSelectedTaskActivityPage(.newer)
    }

    private enum TaskActivityDirection { case newest, older, newer }

    private func loadSelectedTaskActivityPage(_ direction: TaskActivityDirection) async {
        if direction != .newest && isLoadingSelectedTaskActivity { return }
        guard let task = selectedTask, task.id > 0 else {
            selectedTaskActivityWindow?.close()
            selectedTaskActivityWindow = nil
            selectedTaskActivityEntries = []
            selectedTaskActivityErrorMessage = nil
            isLoadingSelectedTaskActivity = false
            selectedTaskActivityLoadID = nil
            return
        }
        let taskId = task.id
        let expectedAccountGeneration = accountSessionGeneration
        guard let workspaceId = try? requireEditorWorkspaceId() else { return }
        let operationAPI = api
        let loadID = UUID()
        selectedTaskActivityLoadID = loadID
        isLoadingSelectedTaskActivity = true
        selectedTaskActivityErrorMessage = nil
        defer {
            if selectedTaskActivityLoadID == loadID {
                isLoadingSelectedTaskActivity = false
                selectedTaskActivityLoadID = nil
            }
        }
        do {
            if selectedTaskActivityWindow == nil {
                selectedTaskActivityWindow = TaskActivityWindow(taskID: taskId) { page in
                    try await operationAPI.getTaskActivityPage(taskId: taskId, page: page, workspaceId: workspaceId)
                }
            }
            guard let window = selectedTaskActivityWindow else { return }
            switch direction {
            case .newest: try await window.refresh()
            case .older: try await window.older()
            case .newer: try await window.newer()
            }
            try ensureTaskEditorOperationIsCurrent(
                accountGeneration: expectedAccountGeneration,
                taskID: taskId,
                workspaceID: workspaceId
            )
            guard selectedTaskActivityLoadID == loadID else { return }
            selectedTaskActivityEntries = window.items
            applyActivityEntries(window.items, taskId: taskId)
        } catch {
            guard selectedTaskActivityLoadID == loadID,
                  isTaskEditorOperationCurrent(
                      accountGeneration: expectedAccountGeneration,
                      taskID: taskId,
                      workspaceID: workspaceId
                  )
            else {
                return
            }
            if let apiError = error as? APIError, apiError.statusCode == 401 || apiError.statusCode == 403 {
                selectedTaskActivityEntries = []
                applyActivityEntries([], taskId: taskId)
            }
            if Self.isCancellation(error) {
                return
            } else if let denial = applyWorkspaceAccessDenial(from: error) {
                selectedTaskActivityErrorMessage = denial.message
            } else {
                selectedTaskActivityErrorMessage = APIError.userFacingMessage(for: error)
            }
        }
    }

    @discardableResult
    func saveTaskActivity(body: String, activityId: Int? = nil) async -> Bool {
        let trimmed = body.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            selectedTaskActivityErrorMessage = "Write an update before posting."
            return false
        }
        guard trimmed.count <= 4_000 else {
            selectedTaskActivityErrorMessage = "Activity updates must be 4000 characters or fewer."
            return false
        }
        guard let task = selectedTask, task.id > 0 else {
            selectedTaskActivityErrorMessage = "Save the task before posting activity."
            return false
        }
        let expectedAccountGeneration = accountSessionGeneration
        guard let workspaceId = try? requireEditorWorkspaceId() else { return false }
        let operationAPI = api
        do {
            let saved: TaskActivityEntry
            if let activityId {
                saved = try await operationAPI.updateTaskActivity(
                    taskId: task.id,
                    activityId: activityId,
                    body: trimmed,
                    workspaceId: workspaceId
                )
            } else {
                saved = try await operationAPI.addTaskActivity(
                    taskId: task.id,
                    body: trimmed,
                    workspaceId: workspaceId
                )
            }
            try ensureTaskEditorOperationIsCurrent(
                accountGeneration: expectedAccountGeneration,
                taskID: task.id,
                workspaceID: workspaceId
            )
            upsertActivityEntry(saved, taskId: task.id, isNew: activityId == nil)
            selectedTaskActivityErrorMessage = nil
            // Keep a newly posted entry out of a discontinuous older history page.
            // Read failure after acknowledgement must not turn this into a retryable write.
            if activityId == nil { await loadSelectedTaskActivity() }
            return true
        } catch {
            guard isTaskEditorOperationCurrent(
                accountGeneration: expectedAccountGeneration,
                taskID: task.id,
                workspaceID: workspaceId
            ) else {
                return false
            }
            if Self.isCancellation(error) {
                return false
            } else if let denial = applyWorkspaceAccessDenial(from: error) {
                selectedTaskActivityErrorMessage = denial.message
            } else {
                selectedTaskActivityErrorMessage = APIError.userFacingMessage(for: error)
            }
            return false
        }
    }

    @discardableResult
    func deleteTaskActivity(_ entry: TaskActivityEntry) async -> Bool {
        guard let task = selectedTask, task.id > 0 else { return false }
        let expectedAccountGeneration = accountSessionGeneration
        guard let workspaceId = try? requireEditorWorkspaceId() else { return false }
        let operationAPI = api
        do {
            try await operationAPI.deleteTaskActivity(
                taskId: task.id,
                activityId: entry.id,
                workspaceId: workspaceId
            )
            try ensureTaskEditorOperationIsCurrent(
                accountGeneration: expectedAccountGeneration,
                taskID: task.id,
                workspaceID: workspaceId
            )
            selectedTaskActivityEntries.removeAll { $0.id == entry.id }
            selectedTaskActivityWindow?.remove(entry.id)
            selectedTaskActivityLoadID = nil
            isLoadingSelectedTaskActivity = false
            applyActivityEntries(selectedTaskActivityEntries, taskId: task.id)
            selectedTaskActivityErrorMessage = nil
            if selectedTaskActivityEntries.isEmpty { await loadSelectedTaskActivity() }
            return true
        } catch {
            guard isTaskEditorOperationCurrent(
                accountGeneration: expectedAccountGeneration,
                taskID: task.id,
                workspaceID: workspaceId
            ) else {
                return false
            }
            if Self.isCancellation(error) {
                return false
            } else if let denial = applyWorkspaceAccessDenial(from: error) {
                selectedTaskActivityErrorMessage = denial.message
            } else {
                selectedTaskActivityErrorMessage = APIError.userFacingMessage(for: error)
            }
            return false
        }
    }

    var usesBoundedEditorSteps: Bool {
        isSignedIn && configuration.authMode != .localDevelopment && isTaskEditorPresented && (selectedTask?.id ?? 0) > 0
    }

    var stepOwnerIdentity: String {
        "\(accountSessionGeneration):\(activeTaskOpenID?.uuidString ?? "none"):\(selectedTaskWorkspaceId):\(selectedTask?.id ?? 0)"
    }

    var isEditorStepMutationBusy: Bool { activeStepMutationID != nil }
    var hasCoherentEditorSteps: Bool {
        !stepCatalogViewport.hasLostAuthority && stepCatalogViewport.errorMessage == nil &&
        !stepCatalogViewport.isLoading && stepCatalogViewport.window?.isLoading != true && stepCatalogViewport.totalCount != nil
    }
    private func beginStepMutation(on viewport: TaskStepCatalogViewport) -> (writeID: UUID, viewportID: UUID)? {
        guard activeStepMutationID == nil, activeTaskEditorSaveOpenID != activeTaskOpenID,
              let owner = viewport.beginWrite() else { return nil }
        let id = UUID(); activeStepMutationID = id; return (id, owner)
    }
    private func finishStepMutation(_ write: (writeID: UUID, viewportID: UUID), on viewport: TaskStepCatalogViewport) {
        viewport.finishWrite(write.viewportID)
        if activeStepMutationID == write.writeID { activeStepMutationID = nil }
    }

    func loadEditorSteps() async {
        let context = stepOwnerIdentity, workspaceID = selectedTaskWorkspaceId
        await loadStepCatalog(stepCatalogViewport, context: context)
        publishEditorStepCounts(context: context, workspaceID: workspaceID)
    }

    private func loadInitialEditorSteps(enabled: Bool, taskOpenID: UUID) async {
        guard enabled, activeTaskOpenID == taskOpenID, !Task.isCancelled else { return }
        await loadEditorSteps()
    }

    func resolveEditorStepTitleConflict(_ id: Int, keepDraft: Bool, context: String) async {
        guard stepOwnerIdentity == context, stepCatalogViewport.isOwned(by: context),
              !stepCatalogViewport.hasLostAuthority, stepCatalogViewport.conflictingTitles[id] != nil else { return }

        stepCatalogViewport.resolveTitleConflict(id, keepDraft: keepDraft)
        // The single-row conflict response cannot establish collection counts.
        // Recovery is read-only; the user still decides when to save their draft.
        if stepCatalogViewport.conflictingTitles.isEmpty {
            await loadEditorSteps()
        }
    }

    func loadEditorStepOrder() async {
        await loadStepCatalog(stepOrderCatalogViewport, context: stepOwnerIdentity + ":order")
    }

    private func loadStepCatalog(_ viewport: TaskStepCatalogViewport, context: String) async {
        guard usesBoundedEditorSteps, let task = selectedTask, let openID = activeTaskOpenID else { return }
        let account = accountSessionGeneration, workspaceID = selectedTaskWorkspaceId, presentation = stepOwnerIdentity, operationAPI = api
        await viewport.load(context: context) { [weak self] page in
            guard let self, self.stepOwnerIdentity == presentation,
                  self.isTaskEditorMetadataOperationCurrent(accountGeneration: account, workspaceID: workspaceID, taskOpenID: openID) else { throw CancellationError() }
            let result = try await operationAPI.getStepPage(workspaceID: workspaceID, taskID: task.id, page: page)
            guard self.stepOwnerIdentity == presentation,
                  self.isTaskEditorMetadataOperationCurrent(accountGeneration: account, workspaceID: workspaceID, taskOpenID: openID) else { throw CancellationError() }
            try TaskStepCatalogViewport.validate(result, page: page, taskID: task.id)
            return result
        }
    }

    private func publishEditorStepCounts(context: String, workspaceID: Int) {
        guard stepOwnerIdentity == context, !stepCatalogViewport.hasLostAuthority,
              stepCatalogViewport.errorMessage == nil, let total = stepCatalogViewport.totalCount,
              let completed = stepCatalogViewport.completedCount else { return }
        // A genuinely complete small checklist (including empty) may reconcile
        // compatibility card/widget children. A large retained slice never may.
        if total == stepCatalogViewport.items.count {
            selectedTaskSteps = stepCatalogViewport.window?.items ?? []
            if var current = selectedTask {
                current.steps = selectedTaskSteps; current.checklistCount = total; current.completedChecklistCount = completed
                upsertTask(current, workspaceId: workspaceID)
            }
        } else if var current = selectedTask {
            current.checklistCount = total; current.completedChecklistCount = completed
            upsertTask(current, workspaceId: workspaceID)
        }
    }

    /// Exact acknowledgements survive read outages; only the original editor may publish them.
    @discardableResult
    func saveEditorStep(_ submitted: TaskStep, completionOnly: Bool = false) async -> Bool {
        guard usesBoundedEditorSteps, !stepOrderCatalogViewport.isWriting, submitted.id > 0, submitted.taskId == selectedTask?.id,
              let write = beginStepMutation(on: stepCatalogViewport) else { return false }
        let context = stepOwnerIdentity, account = accountSessionGeneration, workspaceID = selectedTaskWorkspaceId, operationAPI = api
        defer { finishStepMutation(write, on: stepCatalogViewport) }
        do {
            guard stepCatalogViewport.isOwned(by: context), !Task.isCancelled else { throw CancellationError() }
            let saved: TaskStep
            if completionOnly {
                saved = try await setChecklistCompletion(submitted, workspaceID: workspaceID,
                    isComplete: submitted.isComplete, operationAPI: operationAPI, editorContext: context)
            } else {
                guard let baseline = stepCatalogViewport.originalTitle(for: submitted.id) else { throw CancellationError() }
                saved = try await renameChecklistStep(submitted, expectedTitle: baseline, workspaceID: workspaceID,
                    operationAPI: operationAPI, editorContext: context)
            }
            guard saved.id == submitted.id, saved.taskId == submitted.taskId else { throw APIError.requestFailed(502, "Checklist identity could not be confirmed.") }
            if accountSessionGeneration == account { markTaskDataChanged() }
            // Another surface's acknowledged field write can invalidate held reads
            // while this serialized write waits. Its own editor operation still owns
            // this receipt unless the editor/account was retired.
            guard stepOwnerIdentity == context, activeStepMutationID == write.writeID else { return true }
            stepCatalogViewport.acknowledgeFieldMutation(saved, renamedTitle: completionOnly ? nil : submitted.title)
            await stepCatalogViewport.refresh()
            publishEditorStepCounts(context: context, workspaceID: workspaceID)
            return true
        } catch {
            guard stepOwnerIdentity == context, activeStepMutationID == write.writeID else { return false }
            stepCatalogViewport.reportWriteFailure(error); return false
        }
    }

    @discardableResult
    func appendEditorStep(title: String) async -> TaskStep? {
        let trimmed = title.trimmingCharacters(in: .whitespacesAndNewlines)
        guard usesBoundedEditorSteps, !stepOrderCatalogViewport.isWriting, !trimmed.isEmpty, trimmed.utf16.count <= 500,
              stepCatalogViewport.canAppend, let version = stepCatalogViewport.window?.collectionVersion,
              let task = selectedTask, let write = beginStepMutation(on: stepCatalogViewport) else { return nil }
        let owner = write.viewportID
        let context = stepOwnerIdentity, account = accountSessionGeneration, workspaceID = selectedTaskWorkspaceId, operationAPI = api
        var dispatched = false
        defer { finishStepMutation(write, on: stepCatalogViewport) }
        do {
            guard stepCatalogViewport.isOwned(by: context), !Task.isCancelled else { throw CancellationError() }
            guard stepCatalogViewport.beginAppendIntent(in: context) else { return nil }
            dispatched = true
            let receipt = try await operationAPI.appendStep(workspaceID: workspaceID, taskID: task.id,
                request: TaskStepAppendRequest(title: trimmed, collectionVersion: version))
            guard receipt.step.id > 0, receipt.step.taskId == task.id else { throw APIError.requestFailed(502, "Checklist identity could not be confirmed.") }
            stepCatalogViewport.finishAppendIntent(in: context, unknown: false)
            if accountSessionGeneration == account { markTaskDataChanged() }
            guard stepOwnerIdentity == context, stepCatalogViewport.ownsWrite(owner) else { return receipt.step }
            stepCatalogViewport.acknowledge(receipt.step, submitted: nil)
            await stepCatalogViewport.refresh()
            publishEditorStepCounts(context: context, workspaceID: workspaceID)
            return receipt.step
        } catch {
            let status = (error as? APIError)?.statusCode
            if dispatched, error is CancellationError || status == nil || (status ?? 0) >= 500 {
                stepCatalogViewport.finishAppendIntent(in: context, unknown: true)
            } else if dispatched {
                stepCatalogViewport.finishAppendIntent(in: context, unknown: false)
            }
            guard stepOwnerIdentity == context, stepCatalogViewport.ownsWrite(owner) else { return nil }
            stepCatalogViewport.reportWriteFailure(error); return nil
        }
    }

    @discardableResult
    func deleteEditorStep(_ step: TaskStep) async -> Bool {
        guard usesBoundedEditorSteps, !stepOrderCatalogViewport.isWriting, step.id > 0, step.taskId == selectedTask?.id,
              let write = beginStepMutation(on: stepCatalogViewport) else { return false }
        let owner = write.viewportID
        let context = stepOwnerIdentity, account = accountSessionGeneration, workspaceID = selectedTaskWorkspaceId, operationAPI = api
        defer { finishStepMutation(write, on: stepCatalogViewport) }
        do {
            guard stepCatalogViewport.isOwned(by: context), !Task.isCancelled else { throw CancellationError() }
            try await operationAPI.deleteStep(taskId: step.taskId, stepId: step.id, workspaceId: workspaceID)
            if accountSessionGeneration == account { markTaskDataChanged() }
            guard stepOwnerIdentity == context, stepCatalogViewport.ownsWrite(owner) else { return true }
            stepCatalogViewport.acknowledgeDeletion(step.id)
            await stepCatalogViewport.refresh()
            publishEditorStepCounts(context: context, workspaceID: workspaceID)
            return true
        } catch {
            guard stepOwnerIdentity == context, stepCatalogViewport.ownsWrite(owner) else { return false }
            stepCatalogViewport.reportWriteFailure(error); return false
        }
    }

    @discardableResult
    func positionEditorStep(_ step: TaskStep, direction: Int, inOrderSheet: Bool = false) async -> Bool {
        let viewport = inOrderSheet ? stepOrderCatalogViewport : stepCatalogViewport
        guard !(inOrderSheet ? stepCatalogViewport.isWriting : stepOrderCatalogViewport.isWriting) else { return false }
        guard usesBoundedEditorSteps, step.id > 0, step.taskId == selectedTask?.id,
              let version = viewport.window?.collectionVersion,
              let write = beginStepMutation(on: viewport) else { return false }
        let owner = write.viewportID
        let context = stepOwnerIdentity, account = accountSessionGeneration, workspaceID = selectedTaskWorkspaceId, operationAPI = api
        let viewportContext = inOrderSheet ? context + ":order" : context
        let first = viewport.window?.items.first?.id, hadEarlier = viewport.window?.hasEarlier == true
        defer { finishStepMutation(write, on: viewport) }
        do {
            guard viewport.isOwned(by: viewportContext), !Task.isCancelled else { throw CancellationError() }
            let result = try await operationAPI.positionStep(workspaceID: workspaceID, taskID: step.taskId, stepID: step.id,
                request: TaskStepPositionRequest(collectionVersion: version, direction: direction))
            guard result.step.id == step.id, result.step.taskId == step.taskId else { throw APIError.requestFailed(502, "Checklist position could not be confirmed.") }
            if accountSessionGeneration == account { markTaskDataChanged() }
            guard stepOwnerIdentity == context, viewport.ownsWrite(owner) else { return true }
            viewport.acknowledge(result.step, submitted: nil)
            if inOrderSheet { stepCatalogViewport.acknowledge(result.step, submitted: nil) }
            let receiptRead = viewport.operationIdentity
            let receiptWindow = viewport.window
            var anchor: Int?
            if hadEarlier, let first {
                do {
                    let predecessor = try await operationAPI.getStepPage(workspaceID: workspaceID, taskID: step.taskId,
                        page: BoardPageRequest(pageSize: 1, beforeID: first))
                    guard stepOwnerIdentity == context, viewport.isOwned(by: viewportContext), viewport.operationIdentity == receiptRead,
                          viewport.window === receiptWindow else { return true }
                    anchor = predecessor.items.last?.id
                } catch {
                    guard stepOwnerIdentity == context, viewport.isOwned(by: viewportContext), viewport.operationIdentity == receiptRead,
                          viewport.window === receiptWindow else { return true }
                    viewport.reportWriteFailure(error); return true
                }
            }
            await viewport.refresh(anchorID: anchor)
            guard stepOwnerIdentity == context, viewport.operationIdentity == receiptRead else { return true }
            if inOrderSheet { await stepCatalogViewport.refresh() }
            publishEditorStepCounts(context: context, workspaceID: workspaceID)
            return true
        } catch {
            guard stepOwnerIdentity == context, viewport.ownsWrite(owner) else { return false }
            viewport.reportWriteFailure(error); return false
        }
    }

    private func performStepFieldMutation(_ step: TaskStep, workspaceID: Int,
        operationAPI: any KanbanAPIProviding, editorContext: String?,
        write: () async throws -> TaskStep) async throws -> TaskStep {
        let account = accountSessionGeneration
        let key = TaskStepMutationCoordinator.Key(account: String(describing: account),
            workspaceID: workspaceID, taskID: step.taskId)
        let saved = try await stepMutations.perform(key: key, stepID: step.id, isCurrent: { [self] in
            accountSessionGeneration == account && (editorContext == nil || stepOwnerIdentity == editorContext)
        }, reconcile: { [self] id in
            let current = try await operationAPI.getStep(workspaceID: workspaceID, taskID: step.taskId, stepID: id)
            guard accountSessionGeneration == account,
                  editorContext == nil || stepOwnerIdentity == editorContext else { throw CancellationError() }
            await publishStepFieldReceipt(current, workspaceID: workspaceID, editorContext: editorContext)
        }, write: write)
        guard accountSessionGeneration == account else { throw CancellationError() }
        if editorContext == nil || stepOwnerIdentity == editorContext {
            await publishStepFieldReceipt(saved, workspaceID: workspaceID, editorContext: editorContext)
        }
        return saved
    }

    private func setChecklistCompletion(_ step: TaskStep, workspaceID: Int, isComplete: Bool,
        operationAPI: any KanbanAPIProviding, editorContext: String? = nil) async throws -> TaskStep {
        try await performStepFieldMutation(step, workspaceID: workspaceID, operationAPI: operationAPI,
            editorContext: editorContext) {
                try await operationAPI.setStepCompletion(workspaceID: workspaceID, taskID: step.taskId,
                    stepID: step.id, isComplete: isComplete)
            }
    }

    private func renameChecklistStep(_ step: TaskStep, expectedTitle: String, workspaceID: Int,
        operationAPI: any KanbanAPIProviding, editorContext: String? = nil) async throws -> TaskStep {
        do {
            return try await performStepFieldMutation(step, workspaceID: workspaceID, operationAPI: operationAPI,
                editorContext: editorContext) {
                try await operationAPI.renameStep(workspaceID: workspaceID, taskID: step.taskId,
                    stepID: step.id, title: step.title, expectedTitle: expectedTitle)
            }
        } catch {
            if (error as? APIError)?.problemCode == "step_title_changed",
               let editorContext, stepOwnerIdentity == editorContext {
                // Read only to display the conflict, never silently replace the
                // original precondition or retry the user's rename.
                if let current = try? await operationAPI.getStep(workspaceID: workspaceID, taskID: step.taskId, stepID: step.id),
                   stepOwnerIdentity == editorContext {
                    stepCatalogViewport.recordTitleConflict(current)
                }
            }
            throw error
        }
    }

    private func publishStepFieldReceipt(_ saved: TaskStep, workspaceID: Int, editorContext: String?) async {
        agendaChecklist.receive(saved, key: .init(workspaceID: workspaceID, taskID: saved.taskId))
        // Partial preview receipts must not replace authoritative whole-list counts.
        func merge(_ task: inout KanbanTask) {
            guard let index = task.steps?.firstIndex(where: { $0.id == saved.id }) else { return }
            let previous = task.steps![index]
            task.steps?[index] = saved
            if let count = task.completedChecklistCount, previous.isComplete != saved.isComplete {
                task.completedChecklistCount = max(0, count + (saved.isComplete ? 1 : -1))
            }
        }
        if selectedWorkspaceId == workspaceID, let index = tasks.firstIndex(where: { $0.id == saved.taskId }) {
            merge(&tasks[index])
        }
        if var task = selectedTask, task.id == saved.taskId,
           (selectedTaskWorkspaceId > 0 ? selectedTaskWorkspaceId : resolvedWorkspaceId(for: task)) == workspaceID {
            merge(&task)
            selectedTask = task
            if let index = selectedTaskSteps.firstIndex(where: { $0.id == saved.id }) { selectedTaskSteps[index] = saved }
        }

        // Editor-originated writes already revalidate their own window. A field
        // receipt arriving from a card also invalidates collection counts and
        // cursors, even though its single row is authoritative.
        let context = stepOwnerIdentity
        guard editorContext == nil, usesBoundedEditorSteps, selectedTaskWorkspaceId == workspaceID,
              selectedTask?.id == saved.taskId, stepCatalogViewport.isOwned(by: context),
              !stepCatalogViewport.hasLostAuthority else { return }
        stepCatalogViewport.acknowledgeFieldMutation(saved)
        await stepCatalogViewport.refresh()
        publishEditorStepCounts(context: context, workspaceID: workspaceID)
    }

    func saveStep(_ step: TaskStep) async {
        let openID = hostedCurrentEditorOpenID, account = accountSessionGeneration, operationAPI = api
        await run { [self] in
            try ensureOwnedCurrentEditor(openID, account: account, taskID: step.taskId)
            let workspaceId = try requireEditorWorkspaceId()
            guard let baseline = legacyStepTitleBaselines[step.id]
                ?? selectedTaskSteps.first(where: { $0.id == step.id })?.title else { throw CancellationError() }
            let saved = try await renameChecklistStep(step, expectedTitle: baseline,
                workspaceID: workspaceId, operationAPI: operationAPI)
            try ensureCurrentAccountOperation()
            try ensureOwnedCurrentEditor(openID, account: account, taskID: step.taskId)
            legacyStepTitleBaselines[step.id] = saved.title
            try await refreshAfterEditorMutation()
            markTaskDataChanged()
        }
    }

    func toggleChecklistStep(_ step: TaskStep, for task: KanbanTask) async {
        await run { [self] in
            guard task.id > 0, step.id > 0 else { return }
            let workspaceId = resolvedWorkspaceId(for: task)
            guard workspaceId > 0 else {
                throw WorkspaceStoreError.noWorkspaceSelected
            }
            var updated = step
            updated.taskId = task.id
            updated.isComplete.toggle()
            updated.completedAt = updated.isComplete ? Date() : nil
            _ = try await setChecklistCompletion(updated, workspaceID: workspaceId,
                isComplete: updated.isComplete, operationAPI: api)
            try ensureCurrentAccountOperation()
            markTaskDataChanged()
        }
    }

    func reorderSteps(taskId: Int, orderedSteps: [TaskStep]) async {
        let openID = hostedCurrentEditorOpenID, account = accountSessionGeneration, operationAPI = api
        await run { [self] in
            try ensureOwnedCurrentEditor(openID, account: account, taskID: taskId)
            let orderedStepIds = orderedSteps.map(\.id)
            guard taskId > 0, orderedStepIds.allSatisfy({ $0 > 0 }) else { return }
            let workspaceId = try requireEditorWorkspaceId()
            try await operationAPI.reorderSteps(taskId: taskId, orderedStepIds: orderedStepIds)
            try ensureCurrentAccountOperation()
            try ensureOwnedCurrentEditor(openID, account: account, taskID: taskId)
            var loadedSteps = orderedSteps.enumerated().map { index, step in
                var ordered = step; ordered.position = index; return ordered
            }
            if openID == nil {
                loadedSteps = try await operationAPI.getSteps(taskId: taskId, workspaceId: workspaceId)
            } else {
                do { loadedSteps = try await operationAPI.getSteps(taskId: taskId, workspaceId: workspaceId) }
                catch {
                    try ensureOwnedCurrentEditor(openID, account: account, taskID: taskId)
                    await handleOwnedEditorSaveFailure(error)
                }
            }
            try ensureCurrentAccountOperation()
            try ensureOwnedCurrentEditor(openID, account: account, taskID: taskId)
            if openID != nil && (editorCatalogViewport.hasLostAuthority || editorTagCatalogViewport.hasLostAuthority) {
                markTaskDataChanged(); return
            }
            selectedTaskSteps = loadedSteps
            try await refreshAfterEditorMutation()
            if var selectedTask, selectedTask.id == taskId {
                selectedTask.steps = selectedTaskSteps
                self.selectedTask = selectedTask
                if openID != nil { upsertTask(selectedTask, workspaceId: workspaceId) }
            }
            markTaskDataChanged()
        }
    }

    func deleteStep(_ step: TaskStep) async {
        let openID = hostedCurrentEditorOpenID, account = accountSessionGeneration, operationAPI = api
        await run { [self] in
            try ensureOwnedCurrentEditor(openID, account: account, taskID: step.taskId)
            if step.id > 0 {
                try await operationAPI.deleteStep(taskId: step.taskId, stepId: step.id, workspaceId: try requireEditorWorkspaceId())
                try ensureCurrentAccountOperation()
                try ensureOwnedCurrentEditor(openID, account: account, taskID: step.taskId)
            }
            selectedTaskSteps.removeAll { $0.id == step.id && $0.position == step.position }
            if openID != nil, var current = selectedTask {
                current.steps = selectedTaskSteps
                current.checklistCount = selectedTaskSteps.count
                current.completedChecklistCount = selectedTaskSteps.filter(\.isComplete).count
                upsertTask(current, workspaceId: try requireEditorWorkspaceId())
            }
            try await refreshAfterEditorMutation()
            markTaskDataChanged()
        }
    }

    @discardableResult
    func archiveTask(_ task: KanbanTask, reloadWorkspace: Bool = true) async -> Bool {
        let openID = reloadWorkspace ? hostedCurrentEditorOpenID : nil
        let account = accountSessionGeneration, operationAPI = api
        return await run { [self] in
            try ensureOwnedCurrentEditor(openID, account: account, taskID: task.id)
            guard task.id > 0 else { return }
            let workspaceId = try (reloadWorkspace ? requireEditorWorkspaceId() : task.workspaceId ?? requireSelectedWorkspaceId())
            try await operationAPI.archiveTask(task.id, workspaceId: workspaceId)
            try ensureCurrentAccountOperation()
            try ensureOwnedCurrentEditor(openID, account: account, taskID: task.id)
            if workspaceId == selectedWorkspaceId && reloadWorkspace && openID == nil {
                try await loadWorkspace(forceBoardId: task.boardId)
            } else if workspaceId == selectedWorkspaceId {
                tasks.removeAll { $0.id == task.id }
            }
            if reloadWorkspace || selectedTask?.id == task.id { closeTaskEditor() }
            markTaskDataChanged()
        }
    }

    @discardableResult
    func deleteTask(_ task: KanbanTask, reloadWorkspace: Bool = true) async -> Bool {
        let openID = reloadWorkspace && selectedTask?.id == task.id ? activeTaskOpenID : nil
        let account = accountSessionGeneration, operationAPI = api
        return await run { [self] in
            try ensureOwnedCurrentEditor(openID, account: account, taskID: task.id)
            guard task.id > 0 else { return }
            let workspaceId = try (openID != nil ? requireEditorWorkspaceId() : task.workspaceId ?? requireSelectedWorkspaceId())
            guard task.workspaceId == nil || task.workspaceId == workspaceId else { throw CancellationError() }
            try await operationAPI.deleteTask(task.id, workspaceId: workspaceId)
            try ensureCurrentAccountOperation()
            deletedTaskIDs[workspaceId, default: []].insert(task.id)
            agendaChecklist.retireDeletedTask(.init(workspaceID: workspaceId, taskID: task.id))
            if workspaceId == selectedWorkspaceId {
                tasks.removeAll { $0.id == task.id && ($0.workspaceId ?? workspaceId) == workspaceId }
            }
            markTaskDataChanged()
            // The receipt still retires the card if the user opened another
            // editor during the write, but it must not dismiss that editor.
            try ensureOwnedCurrentEditor(openID, account: account, taskID: task.id)
            if selectedTask?.id == task.id && (selectedTaskWorkspaceId == 0 ? selectedWorkspaceId : selectedTaskWorkspaceId) == workspaceId {
                closeTaskEditor()
            }
        }
    }

    func loadSelectedTaskAttachments() async {
        guard let task = selectedTask, task.id > 0 else {
            selectedTaskAttachments = []
            taskAttachmentErrorMessage = nil
            isLoadingTaskAttachments = false
            selectedTaskAttachmentLoadID = nil
            return
        }
        let expectedAccountGeneration = accountSessionGeneration
        let expectedOpenID = activeTaskOpenID
        guard let workspaceId = try? requireEditorWorkspaceId() else { return }
        let operationAPI = api
        if usesBoundedDiscoveryCatalogs {
            let context = attachmentOwnerIdentity
            await attachmentCatalogViewport.load(context: context) { [weak self] page in
                guard let self, self.attachmentOwnerIdentity == context, self.isAttachmentOperationCurrent(accountGeneration: expectedAccountGeneration,
                    taskOpenID: expectedOpenID, taskID: task.id, workspaceID: workspaceId) else { throw CancellationError() }
                let result = try await operationAPI.getAttachmentPage(workspaceID: workspaceId, taskID: task.id, page: page)
                guard self.attachmentOwnerIdentity == context, self.isAttachmentOperationCurrent(accountGeneration: expectedAccountGeneration,
                    taskOpenID: expectedOpenID, taskID: task.id, workspaceID: workspaceId) else { throw CancellationError() }
                try TaskAttachmentCatalogViewport.validate(result, page: page, workspaceID: workspaceId, taskID: task.id)
                return result
            }
            guard attachmentOwnerIdentity == context, isAttachmentOperationCurrent(accountGeneration: expectedAccountGeneration, taskOpenID: expectedOpenID,
                taskID: task.id, workspaceID: workspaceId) else { return }
            reconcileObservedAttachmentReceipts()
            return
        }
        let loadID = UUID()
        selectedTaskAttachmentLoadID = loadID
        isLoadingTaskAttachments = true
        taskAttachmentErrorMessage = nil
        defer {
            if selectedTaskAttachmentLoadID == loadID {
                isLoadingTaskAttachments = false
                selectedTaskAttachmentLoadID = nil
            }
        }
        do {
            let attachments = try await operationAPI.getTaskAttachments(
                taskId: task.id,
                workspaceId: workspaceId
            )
            try ensureTaskEditorOperationIsCurrent(
                accountGeneration: expectedAccountGeneration,
                taskID: task.id,
                workspaceID: workspaceId
            )
            guard selectedTaskAttachmentLoadID == loadID, activeTaskOpenID == expectedOpenID else { return }
            selectedTaskAttachments = attachments
        } catch {
            guard selectedTaskAttachmentLoadID == loadID, activeTaskOpenID == expectedOpenID,
                  isTaskEditorOperationCurrent(
                      accountGeneration: expectedAccountGeneration,
                      taskID: task.id,
                      workspaceID: workspaceId
                  )
            else {
                return
            }
            if Self.isCancellation(error) {
                return
            } else if let denial = applyWorkspaceAccessDenial(from: error) {
                taskAttachmentErrorMessage = denial.message
            } else {
                taskAttachmentErrorMessage = APIError.userFacingMessage(for: error)
            }
        }
    }

    var editorAttachments: [TaskAttachment] {
        usesBoundedDiscoveryCatalogs ? (isAttachmentCatalogCurrent ? attachmentCatalogViewport.items : []) : selectedTaskAttachments
    }

    var attachmentOwnerIdentity: String {
        "\(attachmentAccountIdentity):\(activeTaskOpenID?.uuidString ?? "none"):\(selectedTaskWorkspaceId):\(selectedTask?.id ?? 0)"
    }

    private var attachmentAccountIdentity: String {
        "\(configuration.apiBaseURL.absoluteString):\(ObjectIdentifier(api as AnyObject)):\(authService.currentUser?.id ?? 0):\(authService.sessionGeneration):\(accountSessionGeneration)"
    }

    var editorAttachmentCount: Int? {
        usesBoundedDiscoveryCatalogs ? (isAttachmentCatalogCurrent ? attachmentCatalogViewport.totalCount : nil) : selectedTaskAttachments.count
    }

    var isAttachmentCatalogCurrent: Bool { attachmentCatalogViewport.isOwned(by: attachmentOwnerIdentity) }
    var editorAttachmentError: String? { taskAttachmentErrorMessage ?? (isAttachmentCatalogCurrent ? attachmentCatalogViewport.errorMessage : nil) }
    var isLoadingEditorAttachments: Bool { isLoadingTaskAttachments || attachmentCatalogViewport.isLoading || attachmentCatalogViewport.window?.isLoading == true }

    func continueAttachments(forward: Bool) async {
        if forward { await attachmentCatalogViewport.next() } else { await attachmentCatalogViewport.previous() }
        reconcileObservedAttachmentReceipts()
    }

    private func reconcileObservedAttachmentReceipts() {
        let observed = Set(attachmentCatalogViewport.items.map(\.id))
        let settled = Set(completedAttachmentReceipts.filter { observed.contains($0.value.id) }.map(\.key))
        completedAttachmentReceipts = completedAttachmentReceipts.filter { !settled.contains($0.key) }
        attachmentUploadRows.removeAll { settled.contains($0.id) }
        for id in settled { attachmentUploadContexts[id] = nil; uncertainAttachmentCompletions.remove(id) }
    }

    private func isAttachmentOperationCurrent(accountGeneration: UInt, taskOpenID: UUID?, taskID: Int, workspaceID: Int) -> Bool {
        activeTaskOpenID == taskOpenID && isTaskEditorOperationCurrent(accountGeneration: accountGeneration, taskID: taskID, workspaceID: workspaceID)
    }

    private func ensureAttachmentOperationIsCurrent(_ context: AttachmentUploadOperationContext) throws {
        guard attachmentOwnerIdentity == context.ownerIdentity, isAttachmentOperationCurrent(accountGeneration: context.accountGeneration, taskOpenID: context.taskOpenID,
            taskID: context.taskID, workspaceID: context.workspaceID) else { throw CancellationError() }
        try Task.checkCancellation()
    }

    func startStagedAttachmentUploads(_ uploads: [StagedAttachmentUpload]) {
        for upload in uploads {
            startAttachmentUpload(upload.source, staged: upload)
        }
    }

    func startAttachmentUploads(_ sources: [AttachmentUploadSource]) {
        for source in sources {
            startAttachmentUpload(source)
        }
    }

    func cancelAttachmentUpload(_ row: TaskAttachmentUploadRow) {
        guard let row = attachmentUploadRows.first(where: { $0.id == row.id }),
              [.queued, .uploading, .verifying].contains(row.status) else { return }
        attachmentUploadTasks[row.id]?.cancel()
        // A lost completion response may already represent an active attachment.
        // Stopping the local operation cannot prove pending-only cancellation.
        if usesBoundedDiscoveryCatalogs, uncertainAttachmentCompletions.contains(row.id) {
            updateAttachmentUploadRow(row.id) { $0.status = .failed; $0.errorMessage = "Completion is unconfirmed. Retry checks this same upload; it will not create a new upload identity." }
            return
        }
        attachmentUploadTasks[row.id] = nil
        updateAttachmentUploadRow(row.id) { uploadRow in
            uploadRow.status = .canceled
            uploadRow.errorMessage = nil
        }
        // Only the operation that received the pending session owns remote
        // cancellation. A retry's displayed ID may belong to its prior attempt.
    }

    func retryAttachmentUpload(_ row: TaskAttachmentUploadRow) {
        guard let row = attachmentUploadRows.first(where: { $0.id == row.id }),
              canRetryAttachmentUpload(row)
        else { return }
        if usesBoundedDiscoveryCatalogs {
            guard let taskID = selectedTask?.id, let workspaceID = try? requireEditorWorkspaceId() else { return }
            let context = attachmentUploadContexts[row.id] ?? AttachmentUploadOperationContext(
                accountGeneration: accountSessionGeneration, taskOpenID: activeTaskOpenID, ownerIdentity: attachmentOwnerIdentity,
                accountIdentity: attachmentAccountIdentity,
                isHosted: usesBoundedDiscoveryCatalogs, api: api, taskID: taskID, workspaceID: workspaceID)
            guard context.ownerIdentity == attachmentOwnerIdentity else { return }
            attachmentUploadContexts[row.id] = context
            updateAttachmentUploadRow(row.id) { $0.status = .queued; $0.errorMessage = nil }
            attachmentUploadTasks[row.id] = Task { [weak self] in
                guard let self else { return }
                await self.performAttachmentUpload(rowId: row.id, clientUploadId: row.clientUploadId,
                    source: row.source, context: context)
            }
            return
        }
        let staged = stagedAttachmentUploads.removeValue(forKey: row.id)
        attachmentUploadContexts[row.id] = nil
        attachmentUploadRows.removeAll { $0.id == row.id }
        startAttachmentUpload(row.source, staged: staged)
    }

    func canRetryAttachmentUpload(_ row: TaskAttachmentUploadRow) -> Bool {
        row.status == .failed && taskAttachmentAccess == .allowed &&
            (!usesBoundedDiscoveryCatalogs || (!attachmentCatalogViewport.hasLostAuthority && attachmentUploadTasks[row.id] == nil))
    }

    func deleteAttachment(_ attachment: TaskAttachment) async {
        guard taskAttachmentAccess == .allowed else { return }
        guard let taskId = selectedTask?.id else { return }
        let expectedAccountGeneration = accountSessionGeneration
        let expectedOpenID = activeTaskOpenID
        let ownerIdentity = attachmentOwnerIdentity
        guard let workspaceId = try? requireEditorWorkspaceId() else { return }
        guard !usesBoundedDiscoveryCatalogs || (attachment.id > 0 && attachment.taskId == taskId && attachment.workspaceId == workspaceId
              && !attachmentCatalogViewport.hasLostAuthority) else { return }
        let operationAPI = api
        do {
            try await operationAPI.deleteAttachment(
                taskId: taskId,
                attachmentId: attachment.id,
                workspaceId: workspaceId
            )
            guard attachmentOwnerIdentity == ownerIdentity, activeTaskOpenID == expectedOpenID else { return }
            try ensureTaskEditorOperationIsCurrent(
                accountGeneration: expectedAccountGeneration,
                taskID: taskId,
                workspaceID: workspaceId
            )
            selectedTaskAttachments.removeAll { $0.id == attachment.id }
            completedAttachmentReceipts = completedAttachmentReceipts.filter { $0.value.id != attachment.id }
            attachmentUploadRows.removeAll { $0.attachmentId == attachment.id && $0.status == .complete }
            if usesBoundedDiscoveryCatalogs {
                attachmentCatalogViewport.acknowledgeMutation(removedID: attachment.id)
                await loadSelectedTaskAttachments()
            }
        } catch {
            guard attachmentOwnerIdentity == ownerIdentity, activeTaskOpenID == expectedOpenID, isTaskEditorOperationCurrent(
                accountGeneration: expectedAccountGeneration,
                taskID: taskId,
                workspaceID: workspaceId
            ) else {
                return
            }
            if let denial = applyWorkspaceAccessDenial(from: error) {
                taskAttachmentErrorMessage = denial.message
            } else if !Self.isCancellation(error) {
                taskAttachmentErrorMessage = APIError.userFacingMessage(for: error)
            }
        }
    }

    func downloadAttachmentToTemporaryFile(_ attachment: TaskAttachment) async -> AttachmentPreviewFile? {
        guard taskAttachmentAccess == .allowed else { return nil }
        guard let taskId = selectedTask?.id else { return nil }
        let expectedAccountGeneration = accountSessionGeneration
        let expectedOpenID = activeTaskOpenID
        let ownerIdentity = attachmentOwnerIdentity
        guard let workspaceId = try? requireEditorWorkspaceId() else { return nil }
        guard !usesBoundedDiscoveryCatalogs || (attachment.id > 0 && attachment.taskId == taskId && attachment.workspaceId == workspaceId
              && !attachmentCatalogViewport.hasLostAuthority) else { return nil }
        let operationAPI = api
        do {
            let link = try await operationAPI.getAttachmentDownloadLink(
                taskId: taskId,
                attachmentId: attachment.id,
                workspaceId: workspaceId
            )
            guard attachmentOwnerIdentity == ownerIdentity, activeTaskOpenID == expectedOpenID else { return nil }
            try ensureTaskEditorOperationIsCurrent(
                accountGeneration: expectedAccountGeneration,
                taskID: taskId,
                workspaceID: workspaceId
            )
            try ensureAttachmentAccess()
            let (downloadedURL, response) = try await URLSession.shared.download(from: link.downloadUrl)
            defer { try? FileManager.default.removeItem(at: downloadedURL) }
            try Task.checkCancellation()
            guard attachmentOwnerIdentity == ownerIdentity, activeTaskOpenID == expectedOpenID else { throw CancellationError() }
            try ensureTaskEditorOperationIsCurrent(
                accountGeneration: expectedAccountGeneration,
                taskID: taskId,
                workspaceID: workspaceId
            )
            try ensureAttachmentAccess()
            try AttachmentPreviewFile.validateDownload(downloadedURL, response: response,
                                                       expectedBytes: link.sizeBytes ?? attachment.sizeBytes)
            let file = try AttachmentPreviewFile(download: downloadedURL, displayName: attachment.displayName,
                                                 downloadName: link.fileName)
            taskAttachmentErrorMessage = nil
            return file
        } catch {
            guard attachmentOwnerIdentity == ownerIdentity, activeTaskOpenID == expectedOpenID, isTaskEditorOperationCurrent(
                accountGeneration: expectedAccountGeneration,
                taskID: taskId,
                workspaceID: workspaceId
            ) else {
                return nil
            }
            if let denial = applyWorkspaceAccessDenial(from: error) {
                taskAttachmentErrorMessage = denial.message
            } else if !Self.isCancellation(error) {
                taskAttachmentErrorMessage = APIError.userFacingMessage(for: error)
            }
            return nil
        }
    }

    private func startAttachmentUpload(_ source: AttachmentUploadSource, staged: StagedAttachmentUpload? = nil) {
        guard taskAttachmentAccess == .allowed else { return }
        guard !usesBoundedDiscoveryCatalogs || !attachmentCatalogViewport.hasLostAuthority else { return }
        guard let taskID = selectedTask?.id,
              taskID > 0,
              let workspaceID = try? requireEditorWorkspaceId()
        else {
            taskAttachmentErrorMessage = "Save the task before adding attachments."
            return
        }
        let context = AttachmentUploadOperationContext(
            accountGeneration: accountSessionGeneration,
            taskOpenID: activeTaskOpenID,
            ownerIdentity: attachmentOwnerIdentity,
            accountIdentity: attachmentAccountIdentity,
            isHosted: usesBoundedDiscoveryCatalogs,
            api: api,
            taskID: taskID,
            workspaceID: workspaceID
        )
        let clientUploadId = UUID().uuidString
        let row = TaskAttachmentUploadRow(
            clientUploadId: clientUploadId,
            source: source,
            status: .queued,
            progress: 0,
            attachmentId: nil,
            errorMessage: nil
        )
        attachmentUploadRows.append(row)
        let rowId = row.id
        stagedAttachmentUploads[rowId] = staged
        attachmentUploadContexts[rowId] = context
        let task = Task { [weak self] in
            guard let self else { return }
            await self.performAttachmentUpload(
                rowId: rowId,
                clientUploadId: clientUploadId,
                source: source,
                context: context
            )
        }
        attachmentUploadTasks[rowId] = task
    }

    private func performAttachmentUpload(
        rowId: UUID,
        clientUploadId: String,
        source: AttachmentUploadSource,
        context: AttachmentUploadOperationContext
    ) async {
        var createdAttachmentId: Int?
        var completionAttempted = false
        let uncertainOriginalID = uncertainAttachmentCompletions.contains(rowId)
            ? attachmentUploadRows.first(where: { $0.id == rowId })?.attachmentId : nil

        do {
            try ensureAttachmentOperationIsCurrent(context)
            updateAttachmentUploadRow(rowId) { row in
                row.status = .queued
                row.progress = 0
                row.errorMessage = nil
            }
            try ensureAttachmentAccess()
            if let uncertainOriginalID,
               let active = try await reconcileUncertainAttachment(id: uncertainOriginalID, context: context) {
                try acknowledgeCompletedAttachment(active, rowID: rowId)
                await loadSelectedTaskAttachments(); attachmentUploadTasks[rowId] = nil
                return
            }
            // Reconciliation can suspend while access or editor ownership changes.
            try ensureAttachmentOperationIsCurrent(context)
            try ensureAttachmentAccess()
            let uploadSession = try await context.api.createAttachmentUpload(
                taskId: context.taskID,
                request: CreateAttachmentUploadRequest(
                    fileName: source.fileName,
                    contentType: source.contentType,
                    sizeBytes: source.sizeBytes,
                    sha256: nil,
                    clientUploadId: clientUploadId
                ),
                workspaceId: context.workspaceID
            )
            // Never cancel a foreign, deleted, or already-delivered attachment,
            // even if access changed while the create response was in flight.
            let reservation = uploadSession.attachment
            let matchesTask = reservation.taskId == context.taskID &&
                reservation.workspaceId == context.workspaceID && reservation.id > 0
            let pending = matchesTask && reservation.deletedAt == nil && !reservation.isActive &&
                (!context.isHosted || (reservation.uploadStatus == "pending" && reservation.sizeBytes == source.sizeBytes))
            if pending {
                createdAttachmentId = uploadSession.attachment.id
            }
            try ensureAttachmentAccess()
            try ensureAttachmentOperationIsCurrent(context)
            if let uncertainOriginalID, uploadSession.attachment.id != uncertainOriginalID {
                throw APIError.requestFailed(409, "The original upload could not be confirmed. Keep this source and refresh; no new transfer was started.")
            }
            guard matchesTask else {
                throw APIError.requestFailed(502, "The upload response did not match this task.")
            }
            if context.isHosted, uploadSession.attachment.uploadStatus == "active" {
                updateAttachmentUploadRow(rowId) { $0.attachmentId = uploadSession.attachment.id }
                completionAttempted = true
                uncertainAttachmentCompletions.insert(rowId)
                try acknowledgeCompletedAttachment(uploadSession.attachment, rowID: rowId)
                await loadSelectedTaskAttachments(); attachmentUploadTasks[rowId] = nil
                return
            }
            guard !context.isHosted || pending else {
                throw APIError.requestFailed(502, "The original upload is not pending or active. No transfer was started.")
            }
            updateAttachmentUploadRow(rowId) { row in
                row.status = .uploading
                row.attachmentId = uploadSession.attachment.id
            }
            let transferResult = try await attachmentTransferClient.upload(source: source, session: uploadSession,
                staged: stagedAttachmentUploads[rowId]) { [weak self] progress in
                Task { @MainActor in
                    guard let self,
                          self.attachmentOwnerIdentity == context.ownerIdentity,
                          self.activeTaskOpenID == context.taskOpenID,
                          self.isTaskEditorOperationCurrent(
                              accountGeneration: context.accountGeneration,
                              taskID: context.taskID,
                              workspaceID: context.workspaceID
                          )
                    else {
                        return
                    }
                    self.updateAttachmentUploadRow(rowId) { row in
                        row.progress = progress
                    }
                }
            }
            try ensureAttachmentOperationIsCurrent(context)
            updateAttachmentUploadRow(rowId) { row in
                row.status = .verifying
                row.progress = 1
            }
            try ensureAttachmentAccess()
            completionAttempted = true
            if context.isHosted { uncertainAttachmentCompletions.insert(rowId) }
            let completed: TaskAttachment
            do {
                completed = try await context.api.completeAttachmentUpload(
                    taskId: context.taskID,
                    attachmentId: uploadSession.attachment.id,
                    request: CompleteAttachmentUploadRequest(
                        sha256: nil,
                        eTag: transferResult.eTag,
                        sizeBytes: transferResult.sizeBytes
                    ),
                    workspaceId: context.workspaceID
                )
            } catch let error as APIError where context.isHosted && AttachmentCompletionExpiry.confirmed(by: error) {
                // Only this completion's explicit expiry proves the reservation was retired.
                // Other failures still require proof of the original ID before any new transfer.
                try ensureAttachmentOperationIsCurrent(context)
                guard let row = attachmentUploadRows.first(where: { $0.id == rowId }),
                      row.clientUploadId == clientUploadId, row.attachmentId == uploadSession.attachment.id
                else { throw error }

                uncertainAttachmentCompletions.remove(rowId)
                updateAttachmentUploadRow(rowId) { row in
                    row.attachmentId = nil
                    row.status = .failed
                    row.progress = 0
                    row.errorMessage = "The upload expired. Retry to send the file again."
                }
                attachmentUploadTasks[rowId] = nil
                return
            }
            guard attachmentOwnerIdentity == context.ownerIdentity, isAttachmentOperationCurrent(accountGeneration: context.accountGeneration, taskOpenID: context.taskOpenID,
                taskID: context.taskID, workspaceID: context.workspaceID) else { return }
            try acknowledgeCompletedAttachment(completed, rowID: rowId)
            if usesBoundedDiscoveryCatalogs { await loadSelectedTaskAttachments() }
        } catch {
            if attachmentAccountIdentity == context.accountIdentity,
               !(context.isHosted && (completionAttempted || uncertainOriginalID != nil)), let createdAttachmentId {
                // A canceled transfer must not pass its canceled state into
                // URLSession's one best-effort cancellation request.
                await Task { @MainActor in
                    guard attachmentAccountIdentity == context.accountIdentity else { return }
                    try? await context.api.cancelAttachmentUpload(
                        taskId: context.taskID, attachmentId: createdAttachmentId, workspaceId: context.workspaceID
                    )
                }.value
            }
            guard attachmentOwnerIdentity == context.ownerIdentity, activeTaskOpenID == context.taskOpenID, isTaskEditorOperationCurrent(
                accountGeneration: context.accountGeneration,
                taskID: context.taskID,
                workspaceID: context.workspaceID
            ) else {
                return
            }
            let accessDenial = applyWorkspaceAccessDenial(from: error)
            if error is AuthError || (error as? APIError)?.statusCode.map({ [401, 402, 403].contains($0) }) == true {
                attachmentCatalogViewport.denyAuthority()
                taskAttachmentErrorMessage = "Attachment access could not be confirmed. Refresh attachments to retry."
            }
            // Still honor a late access denial, but never turn a canceled row
            // whose copy has been retired back into a retry.
            guard let row = attachmentUploadRows.first(where: { $0.id == rowId }), row.status != .canceled else { return }
            if context.isHosted, completionAttempted || uncertainOriginalID != nil {
                updateAttachmentUploadRow(rowId) { row in
                    row.status = .failed
                    row.errorMessage = "Completion could not be confirmed. Retry checks the original upload before sending anything again."
                }
            } else if Self.isCancellation(error) {
                updateAttachmentUploadRow(rowId) { row in
                    row.status = .canceled
                    row.errorMessage = nil
                }
            } else {
                updateAttachmentUploadRow(rowId) { row in
                    row.status = .failed
                    if error is AttachmentAccessInterruption {
                        row.errorMessage = "Access needs to be verified. Retry after your connection returns."
                    } else if let accessDenial {
                        row.errorMessage = accessDenial.message
                    } else {
                        row.errorMessage = APIError.userFacingMessage(for: error)
                    }
                }
            }
        }
        if attachmentOwnerIdentity == context.ownerIdentity, activeTaskOpenID == context.taskOpenID, isTaskEditorOperationCurrent(
            accountGeneration: context.accountGeneration,
            taskID: context.taskID,
            workspaceID: context.workspaceID
        ) {
            attachmentUploadTasks[rowId] = nil
        }
    }

    private func updateAttachmentUploadRow(_ rowId: UUID, mutate: (inout TaskAttachmentUploadRow) -> Void) {
        guard let index = attachmentUploadRows.firstIndex(where: { $0.id == rowId }) else { return }
        mutate(&attachmentUploadRows[index])
        if attachmentUploadRows[index].status == .canceled {
            stagedAttachmentUploads[rowId] = nil
        }
    }

    private func upsertAttachment(_ attachment: TaskAttachment) {
        // Only the complete local/demo projection uses client-side insertion.
        if let index = selectedTaskAttachments.firstIndex(where: { $0.id == attachment.id }) {
            selectedTaskAttachments[index] = attachment
        } else {
            selectedTaskAttachments.insert(attachment, at: 0)
        }
    }

    private func reconcileUncertainAttachment(id: Int, context: AttachmentUploadOperationContext) async throws -> TaskAttachment? {
        try ensureAttachmentOperationIsCurrent(context)
        do {
            let page = try await context.api.getAttachmentPage(workspaceID: context.workspaceID, taskID: context.taskID,
                page: BoardPageRequest(pageSize: 1, anchorID: id))
            try ensureAttachmentOperationIsCurrent(context)
            try TaskAttachmentCatalogViewport.validate(page, page: BoardPageRequest(pageSize: 1, anchorID: id),
                workspaceID: context.workspaceID, taskID: context.taskID)
            return page.items.first
        } catch {
            try ensureAttachmentOperationIsCurrent(context)
            guard (error as? APIError)?.statusCode == 404 else { throw error }
            try ensureAttachmentAccess()
            let request = BoardPageRequest(pageSize: 1)
            let priorAuthority = attachmentCatalogViewport.window
            do {
                let proof = try await context.api.getAttachmentPage(workspaceID: context.workspaceID, taskID: context.taskID, page: request)
                try ensureAttachmentOperationIsCurrent(context)
                try TaskAttachmentCatalogViewport.validate(proof, page: request, workspaceID: context.workspaceID, taskID: context.taskID)
            } catch {
                try ensureAttachmentOperationIsCurrent(context)
                if attachmentCatalogViewport.window === priorAuthority {
                    attachmentCatalogViewport.denyAuthority()
                    taskAttachmentErrorMessage = "Attachment access could not be confirmed. Refresh attachments to retry."
                }
                throw error
            }
            return nil
        }
    }

    private func acknowledgeCompletedAttachment(_ attachment: TaskAttachment, rowID: UUID) throws {
        if usesBoundedDiscoveryCatalogs {
            // A successful HTTP status alone cannot retire the retry copy.
            // A mismatched receipt follows the same path as a lost response.
            guard let row = attachmentUploadRows.first(where: { $0.id == rowID }),
                  row.attachmentId == attachment.id, attachment.taskId == selectedTask?.id,
                  attachment.workspaceId == selectedTaskWorkspaceId, attachment.id > 0,
                  attachment.uploadStatus == "active", attachment.deletedAt == nil,
                  attachment.sizeBytes == row.sizeBytes, !attachment.fileName.isEmpty else {
                throw APIError.requestFailed(502, "Upload completion could not be confirmed.")
            }
            completedAttachmentReceipts[rowID] = attachment
            updateAttachmentUploadRow(rowID) { $0.status = .complete; $0.progress = 1; $0.errorMessage = nil }
            attachmentCatalogViewport.acknowledgeMutation()
        } else {
            upsertAttachment(attachment); attachmentUploadRows.removeAll { $0.id == rowID }
            attachmentUploadContexts[rowID] = nil
        }
        taskAttachmentErrorMessage = nil
        uncertainAttachmentCompletions.remove(rowID)
        stagedAttachmentUploads[rowID] = nil
    }

    func moveTask(_ task: KanbanTask, to column: KanbanColumn) async {
        let targetTasks = orderedActiveTasks(boardId: task.boardId, category: column.columnName)
            .filter { $0.id != task.id }
        await moveTask(
            task,
            placement: TaskDropPlacement(
                destinationColumn: column,
                beforeTaskId: nil,
                afterTaskId: targetTasks.last?.id
            )
        )
    }

    func moveTask(_ task: KanbanTask, placement: TaskDropPlacement) async {
        guard let transaction = beginTaskMove(
            task,
            placement: placement,
            dropTrace: nil
        ) else {
            return
        }
        await persistTaskMove(transaction)
    }

    /// The picker submits the revision the user actually chose, not a later read.
    @discardableResult
    func moveTask(_ task: KanbanTask, to column: KanbanColumn,
                  from window: ConfiguredColumnWindow) async -> Bool {
        guard window.canWrite, let version = window.collectionVersion,
              column.boardId == task.boardId,
              resolvedWorkspaceId(for: task) == selectedWorkspaceId,
              window.items.contains(where: {
                  $0.id == column.id && $0.boardId == column.boardId &&
                      $0.columnName == column.columnName
              }) else { return false }
        if usesBoundedDiscoveryCatalogs {
            return await moveHostedPickerTask(task, to: column, from: window, version: version)
        }
        guard let transaction = beginTaskMove(task,
                  placement: TaskDropPlacement(destinationColumn: column,
                      beforeTaskId: nil, afterTaskId: nil),
                  dropTrace: nil, collectionVersion: version) else { return false }
        let saved = await persistTaskMove(transaction)
        window.requireRefresh()
        return saved
    }

    private func moveHostedPickerTask(_ task: KanbanTask, to column: KanbanColumn,
                                     from window: ConfiguredColumnWindow, version: String) async -> Bool {
        guard let owner = hostedStartupOwnerIdentity, isAuthenticated, !isWorkspaceAccessLocked,
              task.id > 0 else { return false }
        let workspaceID = selectedWorkspaceId
        let operationAPI = api
        let ownerIsCurrent: @MainActor @Sendable () -> Bool = { [self] in
            hostedStartupOwnerIdentity == owner && selectedWorkspaceId == workspaceID
        }
        let admission: @MainActor @Sendable () throws -> Void = { [self] in
            try Task.checkCancellation()
            guard ownerIsCurrent(), isAuthenticated, !isWorkspaceAccessLocked,
                  window.canWrite, window.collectionVersion == version,
                  window.items.contains(where: { $0.id == column.id && $0.boardId == column.boardId &&
                      $0.columnName == column.columnName }) else { throw CancellationError() }
        }
        do {
            try admission()
            var verified = try await operationAPI.getTaskMetadata(taskId: task.id, workspaceId: workspaceID)
            try admission()
            guard verified.id == task.id, verified.boardId == task.boardId,
                  verified.workspaceId == nil || verified.workspaceId == workspaceID else {
                throw APIError.requestFailed(502, "This task changed before it could be moved.")
            }
            verified.workspaceId = workspaceID
            guard let transaction = beginTaskMove(task,
                placement: TaskDropPlacement(destinationColumn: column, beforeTaskId: nil, afterTaskId: nil),
                dropTrace: nil, collectionVersion: version, verifiedTask: verified) else { return false }
            let saved = await persistTaskMove(transaction, admission: admission,
                ownerIsCurrent: ownerIsCurrent, onFailure: { window.requireRefresh(after: $0) })
            window.requireRefresh()
            return saved
        } catch {
            guard ownerIsCurrent() else { return false }
            window.requireRefresh(after: error)
            if !Self.isCancellation(error) { errorMessage = APIError.userFacingMessage(for: error) }
            return false
        }
    }

    @discardableResult
    func moveTaskImmediately(
        _ task: KanbanTask,
        placement: TaskDropPlacement,
        dropTrace: KanbanDropTrace? = nil
    ) -> Bool {
        guard let transaction = beginTaskMove(
            task,
            placement: placement,
            dropTrace: dropTrace
        ) else {
            return false
        }
        Task { await persistTaskMove(transaction) }
        return true
    }

    func optimisticOrderIndex(for task: KanbanTask) -> Int? {
        optimisticTaskOrders[taskOrderScope(boardId: task.boardId, category: task.category)]?
            .firstIndex(of: task.id)
    }

    func makeBoardTaskWindow(boardId: Int, columnId: Int, query: String? = nil) -> BoardTaskWindow {
        let operationAPI = api
        let workspaceID = selectedWorkspaceId
        let accountGeneration = accountSessionGeneration
        return BoardTaskWindow { [weak self] page in
            guard let self, self.selectedWorkspaceId == workspaceID else { throw CancellationError() }
            try self.ensureAccountOperationIsCurrent(accountGeneration)
            let result = try await operationAPI.getBoardTaskPage(boardId: boardId,
                effectiveColumnId: columnId, query: query, page: page, workspaceId: workspaceID)
            try self.ensureAccountOperationIsCurrent(accountGeneration)
            guard self.selectedWorkspaceId == workspaceID else { throw CancellationError() }
            return result
        }
    }

    func makeBoardViewport(boardId: Int, query: String?) -> BoardViewport {
        let operationAPI = api
        let workspaceID = selectedWorkspaceId
        let selection = workspaceSelectionGeneration
        let accountGeneration = accountSessionGeneration
        let ownsScope = { [weak self] in
            guard let self else { return false }
            return self.accountSessionGeneration == accountGeneration
                && self.workspaceSelectionGeneration == selection && self.selectedWorkspaceId == workspaceID
                && !self.isWorkspaceAccessLocked
        }
        let verifyOwner = { [weak self] in
            guard let self, ownsScope() else { throw CancellationError() }
            try self.ensureAccountOperationIsCurrent(accountGeneration)
        }
        return BoardViewport(readColumns: { page in
            try verifyOwner()
            let result = try await operationAPI.getBoardColumnPage(boardId: boardId,
                query: query, page: page, workspaceId: workspaceID)
            try verifyOwner()
            return result
        }, makeTaskWindow: { [weak self] columnID in
            guard let self else { return BoardTaskWindow { _ in throw CancellationError() } }
            return self.makeBoardTaskWindow(boardId: boardId, columnId: columnID, query: query)
        }, persistMove: { [weak self] taskID, request in
            try verifyOwner()
            let receipt = try await operationAPI.moveTask(taskId: taskID, request: request, workspaceId: workspaceID)
            do { try verifyOwner() }
            catch { return receipt }
            self?.applyMoveResult(receipt, workspaceId: workspaceID)
            self?.markTaskDataChanged()
            return receipt
        }, continuousScrolling: true, onDeparture: { [weak self] viewport in
            guard let self, ownsScope() else { viewport.close(); return }
            self.departingBoardMoves.finish(viewport, boardID: boardId) { [weak self] message in
                if ownsScope() { self?.errorMessage = message }
            }
        })
    }

    func makeConfiguredColumnWindow(boardId: Int) -> ConfiguredColumnWindow {
        let operationAPI = api
        let workspaceID = selectedWorkspaceId
        let accountGeneration = accountSessionGeneration
        let verifyOwner = { [weak self] in
            guard let self, self.selectedWorkspaceId == workspaceID else { throw CancellationError() }
            try self.ensureAccountOperationIsCurrent(accountGeneration)
        }
        return ConfiguredColumnWindow(read: { page in
            try verifyOwner()
            let result = try await operationAPI.getConfiguredColumnPage(boardId: boardId,
                page: page, workspaceId: workspaceID)
            try verifyOwner()
            return result
        }, mutate: { [weak self] mutation, version in
            try verifyOwner()
            let result: ColumnMutationResult
            switch mutation {
            case .write(let column):
                guard column.boardId == boardId else { throw CancellationError() }
                result = try await operationAPI.writeColumn(ColumnWriteRequest(column: column,
                    collectionVersion: version), workspaceId: workspaceID)
            case .remove(let columnID):
                result = try await operationAPI.removeColumn(boardId: boardId, columnId: columnID,
                    request: ColumnRemoveRequest(collectionVersion: version, deleteTasks: true), workspaceId: workspaceID)
            case .order(let moves):
                result = try await operationAPI.positionColumns(boardId: boardId,
                    request: ColumnOrderRequest(collectionVersion: version, moves: moves), workspaceId: workspaceID)
            }
            do { try verifyOwner() }
            catch { return result } // A changed owner cannot publish, but the write is saved.
            if let column = result.column { self?.mergeConfiguredColumns([column], boardId: boardId) }
            if case .remove(let id) = mutation {
                self?.columnsByBoard[boardId]?.removeAll { $0.id == id }
            }
            self?.markTaskDataChanged()
            await self?.reconcileConfiguredColumnMutation(boardId: boardId,
                workspaceID: workspaceID, accountGeneration: accountGeneration)
            return result
        })
    }

    private func reconcileConfiguredColumnMutation(boardId: Int, workspaceID: Int, accountGeneration: UInt) async {
        // Hosted boards own independent, paged task windows. The configured
        // window reconciles its receipt, and dismissing Columns refreshes the
        // visible board viewport. Do not drain the complete task/column graph
        // here or overwrite paged caches with a compatibility snapshot.
        guard retainsCompleteTaskCompatibility else { return }
        // Column rename/removal can change this board's task metadata. Reconcile
        // only that board, not every task/list/tag in the workspace. The window
        // still owns the acknowledged write and its revision; reads never replay it.
        let operationAPI = api
        let loadGeneration = workspaceLoadGeneration
        let dataRevision = taskDataRevision
        let selectionGeneration = workspaceSelectionGeneration
        let isCurrent = { [weak self] in
            guard let self else { return false }
            return self.isCurrentWorkspaceLoad(accountGeneration: accountGeneration,
                                               loadGeneration: loadGeneration)
                && self.selectedWorkspaceId == workspaceID
                && self.workspaceSelectionGeneration == selectionGeneration
                && self.taskDataRevision == dataRevision
        }
        do {
            try ensureAccountOperationIsCurrent(accountGeneration)
            guard isCurrent() else { return }
            let loadedColumns = try await operationAPI.getColumns(boardId: boardId, workspaceId: workspaceID)
            try Task.checkCancellation()
            guard isCurrent() else { return }
            let loadedTasks = try await operationAPI.getTasks(options: TaskSearchOptions(boardId: boardId),
                                                             workspaceId: workspaceID)
            try Task.checkCancellation()
            guard isCurrent() else { return }
            guard loadedColumns.allSatisfy({ $0.boardId == boardId }),
                  loadedTasks.allSatisfy({ $0.boardId == boardId && ($0.workspaceId == nil || $0.workspaceId == workspaceID) }),
                  Set(loadedTasks.map(\.id)).count == loadedTasks.count else {
                throw APIError.requestFailed(502, "This board could not refresh.")
            }
            let cached = Dictionary(tasks.filter { $0.boardId == boardId }.map { ($0.id, $0) },
                                    uniquingKeysWith: { _, newer in newer })
            let reconciled = loadedTasks.map { task in
                var next = task
                next.workspaceId = workspaceID
                // Metadata projections omit the loaded editor relationship. Keep
                // it only when its counts still agree; opening the editor loads
                // authoritative steps independently before publishing its draft.
                if next.steps == nil, let steps = cached[task.id]?.steps,
                   next.checklistCount == steps.count,
                   next.completedChecklistCount == steps.filter(\.isComplete).count {
                    next.steps = steps
                }
                return next
            }
            columnsByBoard[boardId] = loadedColumns
            tasks.removeAll { $0.boardId == boardId }
            tasks.append(contentsOf: reconciled)
        } catch {
            guard isCurrent(), !Self.isCancellation(error) else { return }
            if applyWorkspaceAccessDenial(from: error) != nil {
                // The mutation is acknowledged, but its subsequent authoritative
                // access denial must still gate the cached app/widget content.
                errorMessage = nil
                writeCachedWidgetAgendaSnapshot()
                return
            }
            errorMessage = "Column changes saved. " + APIError.userFacingMessage(for: error)
        }
    }

    private func mergeConfiguredColumns(_ columns: [KanbanColumn], boardId: Int) {
        var cached = columnsByBoard[boardId] ?? []
        let changedIDs = Set(columns.map(\.id))
        cached.removeAll { changedIDs.contains($0.id) }
        cached.append(contentsOf: columns)
        columnsByBoard[boardId] = cached.sorted {
            $0.position == $1.position ? $0.id < $1.id : $0.position < $1.position
        }
    }

    /// Saves only the owned viewport's neighbor intents, not an entire board snapshot.
    @discardableResult
    func saveBoardTaskOrder(column: KanbanColumn, desiredIDs: [Int], window: BoardTaskWindow) async -> Bool {
        guard window.canWrite, let intents = try? BoardTaskOrderPlanner.intents(
            currentIDs: window.items.map(\.id), desiredIDs: desiredIDs) else { return false }
        let workspaceID = selectedWorkspaceId
        let accountGeneration = accountSessionGeneration
        let operationAPI = api
        var committed = false
        defer { if committed { markTaskDataChanged() } }
        do {
            for intent in intents {
                let needsRecovery = try await saveBoardTaskOrderIntent(intent, column: column,
                    window: window, api: operationAPI, workspaceID: workspaceID,
                    accountGeneration: accountGeneration)
                committed = true
                if needsRecovery {
                    // The write is saved. Recover changed ranks with bounded reads;
                    // never roll it back or replay it because the read failed.
                    await window.refresh()
                    return false
                }
            }
            return true
        } catch is CancellationError {
            return false
        } catch {
            guard isCurrentWorkspaceLoad(accountGeneration: accountGeneration), selectedWorkspaceId == workspaceID else { return false }
            errorMessage = APIError.userFacingMessage(for: error)
            await window.refresh()
            return false
        }
    }

    private func saveBoardTaskOrderIntent(_ intent: BoardTaskOrderIntent, column: KanbanColumn,
        window: BoardTaskWindow, api: any KanbanAPIProviding, workspaceID: Int,
        accountGeneration: UInt) async throws -> Bool {
        try ensureAccountOperationIsCurrent(accountGeneration)
        guard selectedWorkspaceId == workspaceID, window.canWrite,
              let version = window.collectionVersion else { throw CancellationError() }
        let request = MoveTaskRequest(category: column.columnName, beforeTaskId: intent.beforeID,
            afterTaskId: intent.afterID, clientMoveId: UUID().uuidString,
            collectionVersion: version, effectiveColumnId: column.id)
        let result = try await api.moveTask(taskId: intent.taskID, request: request, workspaceId: workspaceID)
        try ensureAccountOperationIsCurrent(accountGeneration)
        guard selectedWorkspaceId == workspaceID else { throw CancellationError() }
        applyMoveResult(result, workspaceId: workspaceID)
        guard window.collectionVersion == version else { return true }
        window.applyCommitted(result)
        return window.needsCommittedRecovery
    }

    @discardableResult
    func saveBoard(_ board: Board) async -> Bool {
        let expectedAccountGeneration = accountSessionGeneration
        let operationAPI = api
        var savedBoard: Board?
        var savedWorkspaceID: Int?
        let didSave = await run { [self] in
            let workspaceID = try requireSelectedWorkspaceId()
            var saved = try await operationAPI.saveBoard(board, workspaceId: workspaceID)
            try ensureCurrentAccountOperation()
            if saved.workspaceId == nil {
                saved.workspaceId = workspaceID
            }
            if let index = boards.firstIndex(where: { $0.id == saved.id }) {
                if saved.tasks == nil {
                    saved.tasks = boards[index].tasks
                }
                boards[index] = saved
            } else {
                boards.append(saved)
            }
            if columnsByBoard[saved.id] == nil {
                columnsByBoard[saved.id] = []
            }
            selectedBoardId = saved.id
            savedBoard = saved
            savedWorkspaceID = workspaceID
        }

        if didSave, let savedBoard, let savedWorkspaceID {
            Task { [weak self] in
                await self?.reconcileSavedBoardColumns(
                    boardID: savedBoard.id,
                    workspaceID: savedWorkspaceID,
                    expectedAccountGeneration: expectedAccountGeneration,
                    api: operationAPI
                )
            }
        }
        return didSave
    }

    private func reconcileSavedBoardColumns(
        boardID: Int,
        workspaceID: Int,
        expectedAccountGeneration: UInt,
        api operationAPI: any KanbanAPIProviding
    ) async {
        do {
            let columns = try await operationAPI.getColumns(boardId: boardID, workspaceId: workspaceID)
            try ensureAccountOperationIsCurrent(expectedAccountGeneration)
            guard selectedWorkspaceId == workspaceID else { return }
            columnsByBoard[boardID] = columns
        } catch {
            // The confirmed board remains usable in the library. A later board refresh
            // reconciles columns if this best-effort follow-up is interrupted or offline.
        }
    }

    func deleteBoard(_ board: Board) async {
        await run { [self] in
            try await api.deleteBoard(board.id, workspaceId: try requireSelectedWorkspaceId())
            try ensureCurrentAccountOperation()
            try await loadWorkspace()
        }
    }

    func saveTag(_ tag: TaskTag) async -> TaskTag? {
        if usesBoundedEditorCatalogs {
            return await editorTagCatalogViewport.save(tag)
        }
        let expectedAccountGeneration = accountSessionGeneration
        errorMessage = nil
        do {
            let workspaceId = try requireEditorWorkspaceId()
            let saved = try await api.saveTag(tag, workspaceId: workspaceId)
            try ensureAccountOperationIsCurrent(expectedAccountGeneration)
            try await refreshAfterEditorMutation()
            try ensureAccountOperationIsCurrent(expectedAccountGeneration)
            markTaskDataChanged()
            return saved
        } catch {
            guard isCurrentWorkspaceLoad(accountGeneration: expectedAccountGeneration) else {
                return nil
            }
            if applyWorkspaceAccessDenial(from: error) != nil {
                errorMessage = nil
            } else {
                errorMessage = APIError.userFacingMessage(for: error)
            }
            return nil
        }
    }

    @discardableResult
    func deleteTag(_ tag: TaskTag, removeFromTasks: Bool) async -> Bool {
        if usesBoundedEditorCatalogs {
            guard removeFromTasks else { return false }
            let draft = EditorTagEditDraft()
            draft.choose(tag)
            return await editorTagCatalogViewport.delete(draft)
        }
        return await run { [self] in
            try await api.deleteTag(tag.id, removeFromTasks: removeFromTasks, workspaceId: try requireEditorWorkspaceId())
            try ensureCurrentAccountOperation()
            try await refreshAfterEditorMutation()
            markTaskDataChanged()
        }
    }

    /// An accepted hosted Lists receipt invalidates existing bounded consumers;
    /// it does not rebuild the complete compatibility graph or target a newer editor.
    func acknowledgeHostedListsMutation(account: UInt, workspaceID: Int) {
        guard usesBoundedDiscoveryCatalogs, accountSessionGeneration == account, workspaceID > 0 else { return }
        markTaskDataChanged()
    }

    func loadListItems(listId: Int, includeCompleted: Bool = true, query: String? = nil) async {
        await run { [self] in
            let items = try await api.getListItems(
                listId: listId,
                options: TaskListItemSearchOptions(query: query, includeCompleted: includeCompleted),
                workspaceId: try requireSelectedWorkspaceId()
            )
            try ensureCurrentAccountOperation()
            listItemsByList[listId] = items
        }
    }

    func saveList(_ list: TaskList) async {
        await run { [self] in
            let saved = try await api.saveList(list, workspaceId: try requireSelectedWorkspaceId())
            try ensureCurrentAccountOperation()
            try await loadWorkspace(forceBoardId: selectedBoardId)
            selectedListId = saved.id
        }
    }

    func deleteList(_ list: TaskList) async {
        await run { [self] in
            try await api.deleteList(list.id, workspaceId: try requireSelectedWorkspaceId())
            try ensureCurrentAccountOperation()
            try await loadWorkspace(forceBoardId: selectedBoardId)
        }
    }

    func saveListItem(_ item: TaskListItem) async {
        await run { [self] in
            let workspaceId = try requireSelectedWorkspaceId()
            let saved = try await api.saveListItem(listId: item.listId, item: item, workspaceId: workspaceId)
            try ensureCurrentAccountOperation()
            selectedListId = saved.listId
            let items = try await api.getListItems(listId: saved.listId, options: TaskListItemSearchOptions(includeCompleted: true), workspaceId: workspaceId)
            try ensureCurrentAccountOperation()
            listItemsByList[saved.listId] = items
            markTaskDataChanged()
        }
    }

    @discardableResult
    func toggleListItem(_ item: TaskListItem, reloadCollection: Bool = true) async -> Bool {
        await run { [self] in
            let workspaceId: Int
            if let itemWorkspaceId = item.workspaceId {
                workspaceId = itemWorkspaceId
            } else {
                workspaceId = try requireSelectedWorkspaceId()
            }
            let saved = try await api.toggleListItem(listId: item.listId, itemId: item.id, isCompleted: !item.isCompleted, workspaceId: workspaceId)
            try ensureCurrentAccountOperation()
            if !reloadCollection {
                guard saved.id == item.id, saved.listId == item.listId,
                      saved.workspaceId == nil || saved.workspaceId == workspaceId,
                      saved.isCompleted == !item.isCompleted else {
                    throw APIError.requestFailed(502, "The list item could not be reconciled. Refresh to try again.")
                }
            }
            if workspaceId == selectedWorkspaceId && reloadCollection {
                let items = try await api.getListItems(listId: item.listId, options: TaskListItemSearchOptions(includeCompleted: true), workspaceId: workspaceId)
                try ensureCurrentAccountOperation()
                listItemsByList[item.listId] = items
            } else if workspaceId == selectedWorkspaceId,
                      let index = listItemsByList[item.listId]?.firstIndex(where: { $0.id == saved.id }) {
                listItemsByList[item.listId]?[index] = saved
            }
            markTaskDataChanged()
        }
    }

    func deleteListItem(_ item: TaskListItem) async {
        await run { [self] in
            let workspaceId = try requireSelectedWorkspaceId()
            try await api.deleteListItem(listId: item.listId, itemId: item.id, workspaceId: workspaceId)
            try ensureCurrentAccountOperation()
            let items = try await api.getListItems(listId: item.listId, options: TaskListItemSearchOptions(includeCompleted: true), workspaceId: workspaceId)
            try ensureCurrentAccountOperation()
            listItemsByList[item.listId] = items
            markTaskDataChanged()
        }
    }

    func reorderListItems(listId: Int, orderedItems: [TaskListItem]) async {
        await run { [self] in
            let workspaceId = try requireSelectedWorkspaceId()
            try await api.reorderListItems(listId: listId, orderedItemIds: orderedItems.map(\.id), workspaceId: workspaceId)
            try ensureCurrentAccountOperation()
            let items = try await api.getListItems(listId: listId, options: TaskListItemSearchOptions(includeCompleted: true), workspaceId: workspaceId)
            try ensureCurrentAccountOperation()
            listItemsByList[listId] = items
            markTaskDataChanged()
        }
    }

    func convertListItemToTask(_ item: TaskListItem, boardId: Int, columnName: String?) async {
        await run { [self] in
            let task = try await api.convertListItemToTask(listId: item.listId, itemId: item.id, boardId: boardId, columnName: columnName, workspaceId: try requireSelectedWorkspaceId())
            try ensureCurrentAccountOperation()
            try await loadWorkspace(forceBoardId: task.boardId)
            markTaskDataChanged()
        }
    }

    func convertTaskToListItem(taskId: Int, listId: Int) async {
        if usesBoundedDiscoveryCatalogs {
            await convertHostedTaskToListItem(taskId: taskId, listId: listId)
            return
        }
        await run { [self] in
            let workspaceId = try requireEditorWorkspaceId()
            let item = try await api.convertTaskToListItem(listId: listId, taskId: taskId, workspaceId: workspaceId)
            try ensureCurrentAccountOperation()
            if workspaceId == selectedWorkspaceId {
                selectedListId = item.listId
                let items = try await api.getListItems(listId: item.listId, options: TaskListItemSearchOptions(includeCompleted: true), workspaceId: workspaceId)
                try ensureCurrentAccountOperation()
                listItemsByList[item.listId] = items
            } else {
                try await refreshTaskEditorWorkspaceMetadata()
            }
            markTaskDataChanged()
        }
    }

    private func convertHostedTaskToListItem(taskId: Int, listId: Int) async {
        let account = accountSessionGeneration
        let operationAPI = api
        let operationAuth = authService
        let authAccount = operationAuth.currentUser?.id
        let authSession = operationAuth.sessionGeneration
        let workspace = selectedWorkspaceId
        let selection = workspaceSelectionGeneration
        let editor = activeTaskOpenID
        let editorWorkspace = selectedTaskWorkspaceId
        let selectedList = selectedListId

        func ownsAuthority() -> Bool {
            isCurrentWorkspaceLoad(accountGeneration: account)
                && (api as AnyObject) === (operationAPI as AnyObject)
                && authService === operationAuth
                && operationAuth.currentUser?.id == authAccount
                && operationAuth.sessionGeneration == authSession
                && selectedWorkspaceId == workspace
                && workspaceSelectionGeneration == selection
                && usesBoundedDiscoveryCatalogs
                && operationAuth.isAuthenticated
        }

        guard ownsAuthority(), isAuthenticated, taskId > 0, listId > 0,
              !editorCatalogViewport.hasLostAuthority else { return }
        errorMessage = nil
        do {
            try Task.checkCancellation()
            let workspaceId = try requireEditorWorkspaceId()
            guard workspaceId != workspace || !isWorkspaceAccessLocked else { return }
            let item = try await operationAPI.convertTaskToListItem(
                listId: listId, taskId: taskId, workspaceId: workspaceId
            )
            guard ownsAuthority() else { return }
            guard item.id > 0, item.listId == listId,
                  item.workspaceId == nil || item.workspaceId == workspaceId else {
                throw APIError.requestFailed(502, "The copied list item could not be reconciled. Refresh to check its status before copying again.")
            }

            // A known receipt invalidates bounded readers without rebuilding the
            // list graph or overwriting a newer editor/selection intent.
            if workspaceId == workspace, activeTaskOpenID == editor,
               selectedTask?.id == taskId, selectedTaskWorkspaceId == editorWorkspace,
               selectedListId == selectedList, !editorCatalogViewport.hasLostAuthority {
                selectedListId = item.listId
            }
            acknowledgeHostedListsMutation(account: account, workspaceID: workspaceId)
        } catch {
            guard ownsAuthority(), activeTaskOpenID == editor,
                  selectedTaskWorkspaceId == editorWorkspace,
                  selectedTask?.id == taskId else { return }
            await handleRefreshError(error, markInitialCheckComplete: true)
        }
    }

    @discardableResult
    func run(_ operation: @escaping () async throws -> Void) async -> Bool {
        let expectedAccountGeneration = accountSessionGeneration
        errorMessage = nil
        do {
            try await Self.$accountOperationGeneration.withValue(expectedAccountGeneration) {
                try ensureCurrentAccountOperation()
                try await operation()
                try ensureCurrentAccountOperation()
            }
            return true
        } catch {
            guard isCurrentWorkspaceLoad(accountGeneration: expectedAccountGeneration) else {
                return false
            }
            await handleRefreshError(error, markInitialCheckComplete: true)
            return false
        }
    }

    func closeTaskEditor() {
        cancelTaskCreation()
        taskEditorSaveReceipt = nil
        stepCatalogViewport.close()
        stepOrderCatalogViewport.close()
        activeStepMutationID = nil
        editorCatalogViewport.close()
        editorTagCatalogViewport.close()
        activeTaskOpenID = nil
        clearTaskAttachmentState()
        clearTaskActivityState()
        isTaskEditorPresented = false
        taskEditorPresentationMode = .create
        selectedTask = nil
        selectedTaskSteps = []
        selectedTaskWorkspaceId = 0
        selectedTaskWorkspaceName = nil
        selectedTaskWorkspaceData = nil
    }

    private func clearTaskAttachmentState() {
        attachmentCatalogViewport.close()
        completedAttachmentReceipts = [:]
        taskAttachmentAccess = .checking
        for task in attachmentUploadTasks.values {
            task.cancel()
        }
        attachmentUploadTasks.removeAll()
        stagedAttachmentUploads.removeAll()
        attachmentUploadContexts = [:]; uncertainAttachmentCompletions = []
        selectedTaskAttachmentLoadID = nil
        selectedTaskAttachments = []
        attachmentUploadRows = []
        isLoadingTaskAttachments = false
        taskAttachmentErrorMessage = nil
    }

    private func clearTaskActivityState() {
        selectedTaskActivityWindow?.close()
        selectedTaskActivityWindow = nil
        selectedTaskActivityEntries = []
        isLoadingSelectedTaskActivity = false
        selectedTaskActivityErrorMessage = nil
        selectedTaskActivityLoadID = nil
    }

    func openSelectedTaskWorkspace() async {
        await run { [self] in
            guard selectedTaskWorkspaceId > 0, selectedTaskWorkspaceId != selectedWorkspaceId else { return }
            let task = selectedTask
            updateSelectedWorkspaceID(selectedTaskWorkspaceId)
            clearWorkspaceContent(clearTaskEditor: false)
            try await loadWorkspace(forceBoardId: task?.boardId)
            selectedTaskWorkspaceId = selectedWorkspaceId
            selectedTaskWorkspaceName = selectedWorkspaceName
            selectedTaskWorkspaceData = nil
            if let task {
                selectedTask = tasks.first { $0.id == task.id } ?? taskWithEditorWorkspaceContext(task, workspaceId: selectedWorkspaceId)
            }
        }
    }

    private func loadWorkspaceList(
        selecting preferredWorkspaceId: Int? = nil,
        accountGeneration: UInt,
        loadGeneration: UInt,
        api operationAPI: any KanbanAPIProviding
    ) async throws {
        if usesBoundedDiscoveryCatalogs {
            try await loadHostedWorkspaceSelection(preferredID: preferredWorkspaceId,
                accountGeneration: accountGeneration, loadGeneration: loadGeneration, api: operationAPI)
            return
        }
        var loaded = try await operationAPI.getWorkspaces(includeArchived: false).filter { $0.archivedAt == nil }
        try ensureWorkspaceLoadIsCurrent(
            accountGeneration: accountGeneration,
            loadGeneration: loadGeneration
        )
        if loaded.isEmpty {
            // Authenticated hosted onboarding takes the discovery/ensure path
            // above. Never let a missing hosted owner enter the legacy create
            // fallback; that fallback is only for local/offline workspaces.
            guard configuration.authMode == .localDevelopment else { throw CancellationError() }
            let fallback = Workspace(
                id: 0,
                name: "My Workspace",
                description: "",
                slug: "",
                role: "Owner",
                createdAt: nil,
                archivedAt: nil,
                boardCount: 0,
                listCount: 0
            )
            _ = try await operationAPI.saveWorkspace(fallback)
            try ensureWorkspaceLoadIsCurrent(
                accountGeneration: accountGeneration,
                loadGeneration: loadGeneration
            )
            loaded = try await operationAPI.getWorkspaces(includeArchived: false).filter { $0.archivedAt == nil }
            try ensureWorkspaceLoadIsCurrent(
                accountGeneration: accountGeneration,
                loadGeneration: loadGeneration
            )
        }
        workspaces = loaded
        let preferred = preferredWorkspaceId.flatMap { id in loaded.first { $0.id == id } }
        let persisted = loaded.first { $0.id == selectedWorkspaceId }
        updateSelectedWorkspaceID((preferred ?? persisted ?? loaded.first)?.id ?? 0)
    }

    private func ensureHostedStartupOwner(_ identity: String?) throws {
        try Task.checkCancellation()
        // During cold startup the full overview can revoke a previous discovery
        // grant while a page is in flight or before a default-workspace retry.
        guard let identity, hostedStartupOwnerIdentity == identity, authService.isAuthenticated,
              hostedWorkspaceRevalidationFlight?.authorizedWhile?() != false else {
            throw CancellationError()
        }
    }

    private func loadHostedWorkspaceSelection(preferredID: Int?, accountGeneration: UInt,
        loadGeneration: UInt, createWhenEmpty: Bool = true, api operationAPI: any KanbanAPIProviding) async throws {
        let owner = hostedStartupOwnerIdentity
        let selection = workspaceSelectionGeneration
        let selectedID = selectedWorkspaceId
        let verify: @MainActor @Sendable () throws -> Void = { [self] in
            try ensureWorkspaceLoadIsCurrent(accountGeneration: accountGeneration, loadGeneration: loadGeneration)
            try ensureHostedStartupOwner(owner)
            guard workspaceSelectionGeneration == selection, selectedWorkspaceId == selectedID,
                  ObjectIdentifier(api as AnyObject) == ObjectIdentifier(operationAPI as AnyObject) else { throw CancellationError() }
        }
        try verify()
        var first = try await operationAPI.getWorkspaceDiscoveryPage(query: "", archive: .active,
            page: BoardPageRequest(pageSize: 1))
        try verify()
        var selected = first.items.first?.details
        let wanted = preferredID ?? selectedWorkspaceId
        if wanted > 0, selected?.id != wanted {
            do {
                let exact = try await operationAPI.getDiscoveryWorkspace(id: wanted)
                try verify()
                guard exact.id == wanted else { throw APIError.requestFailed(502, "Workspace selection could not be reconciled.") }
                if exact.archivedAt == nil { selected = exact.details }
            } catch {
                try verify()
                guard (error as? APIError)?.statusCode == 404 else { throw error }
                first = try await operationAPI.getWorkspaceDiscoveryPage(query: "", archive: .active,
                    page: BoardPageRequest(pageSize: 1))
                try verify()
                selected = first.items.first?.details
                // Only the fresh unfiltered authority proof permits fallback.
            }
        }
        guard selected != nil || first.totalCount == 0 else {
            throw APIError.requestFailed(502, "Workspace selection could not be reconciled.")
        }
        if selected == nil, createWhenEmpty {
            // Only a complete, fresh, unfiltered active discovery can prove
            // absence. A cursor, anchored window or conflicting count cannot.
            guard first.items.isEmpty, first.totalCount == 0,
                  first.nextCursor == nil, first.isAnchoredWindow != true,
                  !first.collectionVersion.isEmpty,
                  first.counts?.activeCount == 0 else {
                throw APIError.requestFailed(502, "Workspace selection could not be reconciled. Try again.")
            }
            if let limit = currentDefaultWorkspaceLimit { throw limit.error }
            do {
                selected = try await createFirstHostedWorkspace(verifyOwner: verify, api: operationAPI)
            } catch let error as APIError {
                try verify()
                if let owner, error.statusCode == 402, error.problemFeature == "max_workspaces" {
                    defaultWorkspaceLimit = DefaultWorkspaceLimit(owner: owner, selection: selection, error: error)
                }
                throw error
            }
        }
        try verify()
        if selected != nil { defaultWorkspaceLimit = nil }
        discoveredWorkspace = selected
        workspaces = []
        workspaceCatalog = []
        updateSelectedWorkspaceID(selected?.id ?? 0)
    }

    private func createFirstHostedWorkspace(verifyOwner: @escaping @MainActor @Sendable () throws -> Void,
        api operationAPI: any KanbanAPIProviding) async throws -> Workspace {
        // The server owns idempotency. Ambiguous responses remain manually
        // recoverable and never poison the generic non-idempotent write latch.
        for attempt in 0...1 {
            try verifyOwner()
            do {
                let saved = try await operationAPI.ensureDefaultWorkspace(admission: verifyOwner)
                try verifyOwner()
                guard saved.id > 0, saved.archivedAt == nil else {
                    throw APIError.requestFailed(502, "Workspace setup could not be confirmed. Try again.")
                }
                return saved
            } catch let failure as DefaultWorkspaceFailure {
                try verifyOwner()
                guard attempt == 0, let delay = failure.retryDelay(now: workspaceEnsureNow()) else {
                    throw failure.underlying
                }
                try await workspaceEnsureDelay(delay)
                try verifyOwner()
            }
        }
        preconditionFailure("The bounded ensure loop always returns or throws.")
    }

    private func loadHostedBoardSelection(preferredID: Int?, workspaceID: Int,
        accountGeneration: UInt, loadGeneration: UInt, api operationAPI: any KanbanAPIProviding) async throws {
        let owner = hostedStartupOwnerIdentity
        let selection = boardSelectionGeneration
        let verify = { [self] in
            try ensureWorkspaceLoadIsCurrent(accountGeneration: accountGeneration, loadGeneration: loadGeneration)
            try ensureHostedStartupOwner(owner)
            guard selectedWorkspaceId == workspaceID, boardSelectionGeneration == selection else { throw CancellationError() }
            guard ObjectIdentifier(api as AnyObject) == ObjectIdentifier(operationAPI as AnyObject) else { throw CancellationError() }
        }
        try verify()
        var first = try await operationAPI.getBoardDiscoveryPage(workspaceID: workspaceID, query: "", archive: .all,
            page: BoardPageRequest(pageSize: 1))
        try verify()
        var selected = first.items.first?.metadata
        let wanted = preferredID ?? selectedBoardId
        if wanted > 0, selected?.id != wanted {
            do {
                let exact = try await operationAPI.getEditorBoard(workspaceID: workspaceID, boardID: wanted)
                try verify()
                guard exact.id == wanted else { throw APIError.requestFailed(502, "Board selection could not be reconciled.") }
                selected = exact
            } catch {
                try verify()
                guard (error as? APIError)?.statusCode == 404 else { throw error }
                first = try await operationAPI.getBoardDiscoveryPage(workspaceID: workspaceID, query: "", archive: .all,
                    page: BoardPageRequest(pageSize: 1))
                try verify()
                selected = first.items.first?.metadata
            }
        }
        if let selected {
            guard selected.id > 0, selected.workspaceId == workspaceID, selected.notes != nil else {
                throw APIError.requestFailed(502, "Board selection could not be reconciled.")
            }
        }
        guard let total = first.totalCount, total >= 0, selected != nil || total == 0 else {
            throw APIError.requestFailed(502, "Board count could not be reconciled.")
        }
        try verify()
        discoveredBoard = selected
        selectedBoardId = selected?.id ?? 0
        boardCount = total
        boardCountOwnerIdentity = aiBoardScopeIdentity
    }

    func isCurrentWorkspaceLoad(
        accountGeneration: UInt,
        loadGeneration: UInt? = nil
    ) -> Bool {
        guard accountSessionGeneration == accountGeneration else {
            return false
        }
        if let loadGeneration {
            return workspaceLoadGeneration == loadGeneration
        }
        return true
    }

    func beginWidgetSnapshotOperation() -> UInt {
        widgetSnapshotGeneration &+= 1
        return widgetSnapshotGeneration
    }

    func isCurrentWidgetSnapshotOperation(_ generation: UInt) -> Bool {
        widgetSnapshotGeneration == generation
    }

    private func ensureWorkspaceLoadIsCurrent(
        accountGeneration: UInt,
        loadGeneration: UInt
    ) throws {
        try Task.checkCancellation()
        guard isCurrentWorkspaceLoad(
            accountGeneration: accountGeneration,
            loadGeneration: loadGeneration
        ) else {
            throw CancellationError()
        }
    }

    private func ensureAccountSessionIsCurrent(_ accountGeneration: UInt) throws {
        guard isCurrentWorkspaceLoad(accountGeneration: accountGeneration) else {
            throw CancellationError()
        }
    }

    func captureAccountOperationGeneration() -> UInt {
        accountSessionGeneration
    }

    func ensureAccountOperationIsCurrent(_ accountGeneration: UInt) throws {
        try Task.checkCancellation()
        try ensureAccountSessionIsCurrent(accountGeneration)
    }

    private func ensureTaskOpenIsCurrent(_ taskOpenID: UUID) throws {
        try ensureCurrentAccountOperation()
        guard activeTaskOpenID == taskOpenID else {
            throw CancellationError()
        }
    }

    private func isTaskEditorOperationCurrent(
        accountGeneration: UInt,
        taskID: Int,
        workspaceID: Int
    ) -> Bool {
        let currentWorkspaceID = selectedTaskWorkspaceId > 0
            ? selectedTaskWorkspaceId
            : selectedWorkspaceId
        return isCurrentWorkspaceLoad(accountGeneration: accountGeneration)
            && selectedTask?.id == taskID
            && currentWorkspaceID == workspaceID
    }

    private func ensureTaskEditorOperationIsCurrent(
        accountGeneration: UInt,
        taskID: Int,
        workspaceID: Int
    ) throws {
        try Task.checkCancellation()
        guard isTaskEditorOperationCurrent(
            accountGeneration: accountGeneration,
            taskID: taskID,
            workspaceID: workspaceID
        ) else {
            throw CancellationError()
        }
    }

    private func isTaskEditorMetadataOperationCurrent(
        accountGeneration: UInt,
        workspaceID: Int,
        taskOpenID: UUID?
    ) -> Bool {
        guard isCurrentWorkspaceLoad(accountGeneration: accountGeneration),
              selectedTaskWorkspaceId == workspaceID
        else {
            return false
        }
        if let taskOpenID {
            return activeTaskOpenID == taskOpenID
        }
        return true
    }

    private func ensureTaskEditorMetadataOperationIsCurrent(
        accountGeneration: UInt,
        workspaceID: Int,
        taskOpenID: UUID?
    ) throws {
        try Task.checkCancellation()
        guard isTaskEditorMetadataOperationCurrent(
            accountGeneration: accountGeneration,
            workspaceID: workspaceID,
            taskOpenID: taskOpenID
        ) else {
            throw CancellationError()
        }
    }

    private func ensureCurrentAccountOperation() throws {
        try Task.checkCancellation()
        if let accountGeneration = Self.accountOperationGeneration {
            try ensureAccountSessionIsCurrent(accountGeneration)
        }
    }

    private func reconcileWorkspaceLifecycle(
        preferredWorkspaceId: Int?,
        expectedSelectionGeneration: UInt,
        api operationAPI: any KanbanAPIProviding,
        preserveReplacementEditor: Bool = false,
        expectedEditorOpenID: UUID? = nil
    ) async throws {
        let expectedAccountGeneration = accountSessionGeneration
        if usesBoundedDiscoveryCatalogs {
            guard workspaceSelectionGeneration == expectedSelectionGeneration else { return }
            try await loadHostedWorkspaceSelection(preferredID: preferredWorkspaceId,
                accountGeneration: expectedAccountGeneration, loadGeneration: workspaceLoadGeneration,
                createWhenEmpty: false, api: operationAPI)
            clearWorkspaceContent(preserveTaskEditorOwnership: preserveReplacementEditor && activeTaskOpenID != expectedEditorOpenID)
            if selectedWorkspaceId > 0 { try await loadWorkspace() }
            try ensureAccountOperationIsCurrent(expectedAccountGeneration)
            workspaceLifecycleRevision &+= 1
            markTaskDataChanged()
            return
        }
        let loadedActive = try await operationAPI.getWorkspaces(includeArchived: false)
            .filter { $0.archivedAt == nil }
        try ensureAccountOperationIsCurrent(expectedAccountGeneration)
        guard workspaceSelectionGeneration == expectedSelectionGeneration else { return }
        let catalog = try await operationAPI.getWorkspaces(includeArchived: true)
        try ensureAccountOperationIsCurrent(expectedAccountGeneration)
        guard workspaceSelectionGeneration == expectedSelectionGeneration else { return }
        workspaces = loadedActive
        workspaceCatalog = catalog.sorted(by: Self.workspaceCatalogSort)

        let preferred = preferredWorkspaceId.flatMap { id in loadedActive.first { $0.id == id } }
        let current = loadedActive.first { $0.id == selectedWorkspaceId }
        updateSelectedWorkspaceID((preferred ?? current ?? loadedActive.first)?.id ?? 0)
        clearWorkspaceContent(preserveTaskEditorOwnership: preserveReplacementEditor && activeTaskOpenID != expectedEditorOpenID)
        if selectedWorkspaceId > 0 {
            try await loadWorkspace(forceBoardId: nil)
        }
        try ensureAccountOperationIsCurrent(expectedAccountGeneration)
        workspaceLifecycleRevision &+= 1
        markTaskDataChanged()
    }

    nonisolated private static func workspaceCatalogSort(_ left: Workspace, _ right: Workspace) -> Bool {
        switch (left.archivedAt, right.archivedAt) {
        case (nil, .some): true
        case (.some, nil): false
        default: left.name.localizedCaseInsensitiveCompare(right.name) == .orderedAscending
        }
    }

    func requireSelectedWorkspaceId() throws -> Int {
        guard selectedWorkspaceId > 0 else {
            throw WorkspaceStoreError.noWorkspaceSelected
        }
        return selectedWorkspaceId
    }

    private func requireEditorWorkspaceId() throws -> Int {
        if selectedTaskWorkspaceId > 0 {
            return selectedTaskWorkspaceId
        }
        return try requireSelectedWorkspaceId()
    }

    private func resolvedWorkspaceId(for task: KanbanTask) -> Int {
        if let workspaceId = task.workspaceId, workspaceId > 0 {
            return workspaceId
        }
        return selectedWorkspaceId
    }

    private func orderedActiveTasks(boardId: Int, category: String) -> [KanbanTask] {
        tasks
            .filter { $0.isActive && $0.boardId == boardId && $0.category == category }
            .sorted(by: Self.compareManualTasks)
    }

    private func orderedActiveTaskIDs(boardId: Int, category: String) -> [Int] {
        let persistedIDs = orderedActiveTasks(boardId: boardId, category: category).map(\.id)
        let scope = taskOrderScope(boardId: boardId, category: category)
        guard let optimisticIDs = optimisticTaskOrders[scope] else {
            return persistedIDs
        }

        let activeIDs = Set(persistedIDs)
        let retainedOptimisticIDs = optimisticIDs.filter(activeIDs.contains)
        let retainedIDSet = Set(retainedOptimisticIDs)
        return retainedOptimisticIDs + persistedIDs.filter { !retainedIDSet.contains($0) }
    }

    private func taskOrderScope(boardId: Int, category: String) -> String {
        "\(boardId):\(category)"
    }

    private func beginTaskMove(
        _ task: KanbanTask,
        placement: TaskDropPlacement,
        dropTrace: KanbanDropTrace?,
        collectionVersion: String? = nil,
        verifiedTask: KanbanTask? = nil
    ) -> TaskMoveTransaction? {
        KanbanDropDiagnostics.record(
            "store.optimistic.begin",
            trace: dropTrace,
            details: "destinationColumn=\(placement.destinationColumn.id)"
        )
        guard task.id > 0,
              let currentTask = verifiedTask ?? tasks.first(where: { $0.id == task.id }) ?? (selectedTask?.id == task.id ? selectedTask : nil)
        else {
            KanbanDropDiagnostics.record(
                "store.optimistic.rejected",
                trace: dropTrace
            )
            return nil
        }

        errorMessage = nil
        let sourceScope = taskOrderScope(boardId: currentTask.boardId, category: currentTask.category)
        let destinationScope = taskOrderScope(
            boardId: currentTask.boardId,
            category: placement.destinationColumn.columnName
        )
        let transactionID = UUID()
        let transaction = TaskMoveTransaction(
            id: transactionID,
            task: currentTask,
            dropTrace: dropTrace,
            accountGeneration: accountSessionGeneration,
            api: api,
            workspaceId: resolvedWorkspaceId(for: currentTask),
            placement: placement,
            request: MoveTaskRequest(
                category: placement.destinationColumn.columnName,
                beforeTaskId: placement.beforeTaskId,
                afterTaskId: placement.afterTaskId,
                clientMoveId: transactionID.uuidString,
                collectionVersion: collectionVersion,
                effectiveColumnId: collectionVersion == nil ? nil : placement.destinationColumn.id
            ),
            sourceScope: sourceScope,
            destinationScope: destinationScope,
            previousSourceOrder: optimisticTaskOrders[sourceScope],
            previousDestinationOrder: optimisticTaskOrders[destinationScope]
        )

        activeTaskMoveIDs[currentTask.id] = transactionID
        activeTaskMoveScopes[sourceScope] = transactionID
        activeTaskMoveScopes[destinationScope] = transactionID
        applyOptimisticMove(currentTask, placement: placement)
        KanbanDropDiagnostics.optimisticMoveApplied(
            trace: dropTrace,
            destinationColumnID: placement.destinationColumn.id
        )
        return transaction
    }

    @discardableResult
    private func persistTaskMove(_ transaction: TaskMoveTransaction,
                                 admission: (@MainActor @Sendable () throws -> Void)? = nil,
                                 ownerIsCurrent: (@MainActor @Sendable () -> Bool)? = nil,
                                 onFailure: ((Error) -> Void)? = nil) async -> Bool {
        KanbanDropDiagnostics.record(
            "backend.persistence.begin",
            trace: transaction.dropTrace
        )
        do {
            try ensureAccountOperationIsCurrent(transaction.accountGeneration)
            let result: MoveTaskResult
            if let admission {
                result = try await transaction.api.moveTask(taskId: transaction.task.id,
                    request: transaction.request, workspaceId: transaction.workspaceId, admission: admission)
            } else {
                result = try await transaction.api.moveTask(taskId: transaction.task.id,
                    request: transaction.request, workspaceId: transaction.workspaceId)
            }
            guard isCurrentWorkspaceLoad(accountGeneration: transaction.accountGeneration), ownerIsCurrent?() != false else {
                if admission != nil { retireSupersededTaskMove(transaction) }
                return true // The old account's acknowledged write must not publish or invite replay.
            }
            guard activeTaskMoveIDs[transaction.task.id] == transaction.id else {
                retireSupersededTaskMove(transaction)
                KanbanDropDiagnostics.record(
                    "backend.persistence.superseded",
                    trace: transaction.dropTrace,
                    details: "scope=task"
                )
                return true // The backend saved it; a newer local move owns presentation.
            }
            guard ownsCurrentTaskMoveScopes(transaction) else {
                retireSupersededTaskMove(transaction)
                KanbanDropDiagnostics.record(
                    "backend.persistence.superseded",
                    trace: transaction.dropTrace,
                    details: "scope=ordering"
                )
                return true
            }

            applyMoveResult(result, workspaceId: transaction.workspaceId)
            finishTaskMove(transaction)
            markTaskDataChanged()
            KanbanDropDiagnostics.record(
                "backend.persistence.completed",
                trace: transaction.dropTrace
            )
            return true
        } catch {
            guard isCurrentWorkspaceLoad(accountGeneration: transaction.accountGeneration), ownerIsCurrent?() != false else {
                return false
            }
            guard activeTaskMoveIDs[transaction.task.id] == transaction.id else {
                retireSupersededTaskMove(transaction)
                KanbanDropDiagnostics.record(
                    "backend.persistence.supersededFailure",
                    trace: transaction.dropTrace,
                    details: "scope=task"
                )
                return false
            }
            guard ownsCurrentTaskMoveScopes(transaction) else {
                retireSupersededTaskMove(transaction)
                KanbanDropDiagnostics.record(
                    "backend.persistence.supersededFailure",
                    trace: transaction.dropTrace,
                    details: "scope=ordering"
                )
                return false
            }
            KanbanDropDiagnostics.record(
                "backend.persistence.failed",
                trace: transaction.dropTrace
            )
            rollbackTaskMove(transaction)
            onFailure?(error)
            await handleRefreshError(error, markInitialCheckComplete: true)
            return false
        }
    }

    private func ownsCurrentTaskMoveScopes(_ transaction: TaskMoveTransaction) -> Bool {
        activeTaskMoveScopes[transaction.sourceScope] == transaction.id &&
            activeTaskMoveScopes[transaction.destinationScope] == transaction.id
    }

    private func retireSupersededTaskMove(_ transaction: TaskMoveTransaction) {
        if activeTaskMoveIDs[transaction.task.id] == transaction.id {
            activeTaskMoveIDs[transaction.task.id] = nil
        }
        clearOptimisticScope(transaction.sourceScope, transactionID: transaction.id)
        clearOptimisticScope(transaction.destinationScope, transactionID: transaction.id)
    }

    private func finishTaskMove(_ transaction: TaskMoveTransaction) {
        activeTaskMoveIDs[transaction.task.id] = nil
        clearOptimisticScope(transaction.sourceScope, transactionID: transaction.id)
        clearOptimisticScope(transaction.destinationScope, transactionID: transaction.id)
    }

    private func rollbackTaskMove(_ transaction: TaskMoveTransaction) {
        let destinationCategory = transaction.placement.destinationColumn.columnName
        if let index = tasks.firstIndex(where: { $0.id == transaction.task.id }),
           tasks[index].category == destinationCategory {
            tasks[index].category = transaction.task.category
            if tasks[index].columnName == destinationCategory {
                tasks[index].columnName = transaction.task.columnName
            }
        }
        if selectedTask?.id == transaction.task.id,
           selectedTask?.category == destinationCategory {
            selectedTask?.category = transaction.task.category
            if selectedTask?.columnName == destinationCategory {
                selectedTask?.columnName = transaction.task.columnName
            }
        }
        restoreOptimisticScope(
            transaction.sourceScope,
            previousOrder: transaction.previousSourceOrder,
            transactionID: transaction.id
        )
        restoreOptimisticScope(
            transaction.destinationScope,
            previousOrder: transaction.previousDestinationOrder,
            transactionID: transaction.id
        )
        activeTaskMoveIDs[transaction.task.id] = nil
    }

    private func clearOptimisticScope(_ scope: String, transactionID: UUID) {
        guard activeTaskMoveScopes[scope] == transactionID else { return }
        activeTaskMoveScopes[scope] = nil
        optimisticTaskOrders[scope] = nil
    }

    private func restoreOptimisticScope(
        _ scope: String,
        previousOrder: [Int]?,
        transactionID: UUID
    ) {
        guard activeTaskMoveScopes[scope] == transactionID else { return }
        activeTaskMoveScopes[scope] = nil
        optimisticTaskOrders[scope] = previousOrder
    }

    private func applyOptimisticMove(_ task: KanbanTask, placement: TaskDropPlacement) {
        let sourceCategory = task.category
        let destinationCategory = placement.destinationColumn.columnName
        let sourceScope = taskOrderScope(boardId: task.boardId, category: sourceCategory)
        let destinationScope = taskOrderScope(boardId: task.boardId, category: destinationCategory)

        var sourceIDs = orderedActiveTaskIDs(boardId: task.boardId, category: sourceCategory)
        var destinationIDs = sourceCategory == destinationCategory
            ? sourceIDs
            : orderedActiveTaskIDs(boardId: task.boardId, category: destinationCategory)
        sourceIDs.removeAll { $0 == task.id }
        destinationIDs.removeAll { $0 == task.id }

        let insertionIndex: Int
        if let beforeTaskId = placement.beforeTaskId,
           let beforeIndex = destinationIDs.firstIndex(of: beforeTaskId) {
            insertionIndex = beforeIndex
        } else if let afterTaskId = placement.afterTaskId,
                  let afterIndex = destinationIDs.firstIndex(of: afterTaskId) {
            insertionIndex = afterIndex + 1
        } else {
            insertionIndex = destinationIDs.count
        }
        destinationIDs.insert(task.id, at: min(insertionIndex, destinationIDs.count))

        optimisticTaskOrders[sourceScope] = sourceCategory == destinationCategory ? destinationIDs : sourceIDs
        optimisticTaskOrders[destinationScope] = destinationIDs
        if let index = tasks.firstIndex(where: { $0.id == task.id }) {
            tasks[index].category = destinationCategory
            tasks[index].columnName = destinationCategory
        }
    }

    private static func compareManualTasks(_ left: KanbanTask, _ right: KanbanTask) -> Bool {
        if left.positionKey == right.positionKey {
            return left.id < right.id
        }
        return left.positionKey < right.positionKey
    }

    private func applyMoveResult(_ result: MoveTaskResult, workspaceId: Int) {
        upsertMovedTask(result.task, workspaceId: workspaceId)
        for order in result.affectedTasks {
            applyTaskOrder(order, workspaceId: workspaceId)
        }
    }

    private func upsertMovedTask(_ task: KanbanTask, workspaceId: Int) {
        let taskInCollection = tasks.first(where: { $0.id == task.id })
        let selectedTaskMatch = selectedTask?.id == task.id ? selectedTask : nil
        // A move owns placement, not editor fields changed while its request was pending.
        var next = taskInCollection ?? selectedTaskMatch ?? taskWithEditorWorkspaceContext(task, workspaceId: workspaceId)
        applyMovePlacement(task, to: &next)
        let preservedSteps = selectedTaskMatch?.steps ?? taskInCollection?.steps
        next.steps = preservedSteps
        next.checklistCount = selectedTaskMatch?.checklistCount
            ?? taskInCollection?.checklistCount
            ?? preservedSteps?.count
        next.completedChecklistCount = selectedTaskMatch?.completedChecklistCount
            ?? taskInCollection?.completedChecklistCount
            ?? preservedSteps?.filter(\.isComplete).count
        next.activityEntries = selectedTaskMatch?.activityEntries ?? taskInCollection?.activityEntries
        upsertTask(next, workspaceId: workspaceId)
        if var selectedTaskMatch {
            applyMovePlacement(task, to: &selectedTaskMatch)
            selectedTask = selectedTaskMatch
        }
    }

    private func applyMovePlacement(_ moved: KanbanTask, to current: inout KanbanTask) {
        current.category = moved.category
        current.columnName = moved.columnName ?? moved.category
        current.positionKey = moved.positionKey
        TagDisplayHydration.reconcile(&current, from: moved)
    }

    private func upsertTask(_ task: KanbanTask, workspaceId: Int) {
        var next = task
        next.workspaceId = workspaceId
        if next.workspaceName == nil {
            next.workspaceName = workspaceId == selectedWorkspaceId ? selectedWorkspaceName : editorWorkspaceName
        }
        if workspaceId == selectedWorkspaceId {
            if let index = tasks.firstIndex(where: { $0.id == next.id }) {
                tasks[index] = next
            } else if retainsCompleteTaskCompatibility {
                tasks.append(next)
            }
        }
        if selectedTask?.id == next.id {
            selectedTask = next
        }
    }

    private func applySavedStep(_ saved: TaskStep, taskId: Int, workspaceId: Int) {
        if let index = selectedTaskSteps.firstIndex(where: { $0.id == saved.id }) {
            selectedTaskSteps[index] = saved
        } else if selectedTask?.id == taskId {
            selectedTaskSteps.append(saved)
            selectedTaskSteps.sort { left, right in
                if left.position == right.position {
                    return left.id < right.id
                }
                return left.position < right.position
            }
        }

        func apply(to task: inout KanbanTask) {
            var steps = task.steps ?? []
            if let index = steps.firstIndex(where: { $0.id == saved.id }) {
                steps[index] = saved
            } else {
                steps.append(saved)
            }
            steps.sort { left, right in
                if left.position == right.position {
                    return left.id < right.id
                }
                return left.position < right.position
            }
            task.steps = steps
            task.checklistCount = steps.count
            task.completedChecklistCount = steps.filter(\.isComplete).count
        }

        if workspaceId == selectedWorkspaceId, let index = tasks.firstIndex(where: { $0.id == taskId }) {
            apply(to: &tasks[index])
        }

        if var current = selectedTask, current.id == taskId {
            apply(to: &current)
            selectedTask = current
        }
    }

    private func upsertActivityEntry(_ entry: TaskActivityEntry, taskId: Int, isNew: Bool = false) {
        selectedTaskActivityLoadID = nil
        isLoadingSelectedTaskActivity = false
        if let window = selectedTaskActivityWindow {
            window.applySaved(entry, isNew: isNew)
            selectedTaskActivityEntries = window.items
            applyActivityEntries(window.items, taskId: taskId)
            return
        }
        if let index = selectedTaskActivityEntries.firstIndex(where: { $0.id == entry.id }) {
            selectedTaskActivityEntries[index] = entry
        } else {
            selectedTaskActivityEntries.insert(entry, at: 0)
        }
        selectedTaskActivityEntries.sort { left, right in
            if left.createdAt == right.createdAt {
                return left.id > right.id
            }
            return left.createdAt > right.createdAt
        }
        selectedTaskActivityEntries = Array(selectedTaskActivityEntries.prefix(TaskActivityWindow.limit))
        applyActivityEntries(selectedTaskActivityEntries, taskId: taskId)
    }

    private func applyActivityEntries(_ entries: [TaskActivityEntry], taskId: Int) {
        if var current = selectedTask, current.id == taskId {
            current.activityEntries = entries
            selectedTask = current
        }

        // The board does not own history pages. Do not accumulate a feed for
        // every task the user opens in the workspace's cached graph.
    }

    private func markTaskDataChanged(refreshWidgetSnapshot: Bool = true) {
        taskDataRevision &+= 1
        if refreshWidgetSnapshot {
            if usesBoundedDiscoveryCatalogs {
                writeCachedWidgetAgendaSnapshot()
            } else {
                Task { await refreshWidgetAgendaSnapshot() }
            }
        }
    }

    func acknowledgeTodoImport(account: UInt, workspace: Int, board: Int) {
        guard usesBoundedDiscoveryCatalogs, accountSessionGeneration == account, workspace > 0, board > 0 else { return }
        markTaskDataChanged(refreshWidgetSnapshot: false)
        if selectedWorkspaceId == workspace {
            boardDiscovery.acknowledgeMutation()
            discoveryMutationRevision &+= 1
        }
        // Bounded consumers read their own fresh rows/counts. Never drain the
        // complete graph or replace an independent editor after an import receipt.
    }

    private func applyTaskOrder(_ order: TaskOrder, workspaceId: Int) {
        if workspaceId == selectedWorkspaceId, let index = tasks.firstIndex(where: { $0.id == order.id }) {
            tasks[index].category = order.category
            tasks[index].positionKey = order.positionKey
        }
        if selectedTask?.id == order.id {
            selectedTask?.category = order.category
            selectedTask?.positionKey = order.positionKey
        }
    }

    private func taskWithEditorWorkspaceContext(_ task: KanbanTask, workspaceId: Int) -> KanbanTask {
        var next = task
        next.workspaceId = workspaceId
        next.workspaceName = editorWorkspaceName
        next.boardName = editorBoards.first { $0.id == task.boardId }?.name ?? task.boardName
        next.columnName = editorColumnsByBoard[task.boardId]?.first { $0.columnName == task.category }?.columnName ?? task.columnName
        return next
    }

    private func refreshAfterEditorMutation(forceBoardId: Int? = nil) async throws {
        let workspaceId = try requireEditorWorkspaceId()
        if usesBoundedEditorCatalogs, workspaceId == selectedWorkspaceId {
            // Task/checklist receipts do not change discovery metadata. Their
            // callers publish receipts and invalidate bounded consumers directly.
            return
        } else if workspaceId == selectedWorkspaceId {
            try await loadWorkspace(forceBoardId: forceBoardId ?? selectedBoardId)
        } else {
            try await refreshTaskEditorWorkspaceMetadata()
        }
    }

    private func refreshTaskEditorWorkspaceMetadata() async throws {
        guard selectedTaskWorkspaceId > 0, usesBoundedEditorCatalogs else { return }
        await loadTaskEditorWorkspaceMetadata(workspaceId: selectedTaskWorkspaceId, workspaceName: editorWorkspaceName)
    }

    @discardableResult
    func retryTaskEditorWorkspaceMetadata() async -> Bool {
        let expectedAccountGeneration = accountSessionGeneration
        let workspaceID = selectedTaskWorkspaceId
        guard isTaskEditorPresented,
              selectedTask != nil,
              workspaceID > 0,
              usesBoundedEditorCatalogs,
              let taskOpenID = activeTaskOpenID
        else {
            return false
        }

        await loadTaskEditorWorkspaceMetadata(
            workspaceId: workspaceID,
            workspaceName: editorWorkspaceName,
            taskOpenID: taskOpenID
        )

        guard isTaskEditorMetadataOperationCurrent(
            accountGeneration: expectedAccountGeneration,
            workspaceID: workspaceID,
            taskOpenID: taskOpenID
        ),
            let metadata = selectedTaskWorkspaceData,
            metadata.workspaceId == workspaceID,
            !metadata.isLoading,
            metadata.errorMessage == nil
        else {
            return false
        }
        return true
    }

    private func loadTaskEditorWorkspaceMetadata(
        workspaceId: Int,
        workspaceName: String,
        taskOpenID: UUID? = nil
    ) async {
        let expectedAccountGeneration = accountSessionGeneration
        let operationAPI = api
        guard isTaskEditorMetadataOperationCurrent(accountGeneration: expectedAccountGeneration,
            workspaceID: workspaceId, taskOpenID: taskOpenID) else { return }
        selectedTaskWorkspaceData = TaskEditorWorkspaceData(
            workspaceId: workspaceId,
            workspaceName: workspaceName,
            boards: selectedTaskWorkspaceData?.boards ?? [],
            columnsByBoard: selectedTaskWorkspaceData?.columnsByBoard ?? [:],
            tagCatalog: selectedTaskWorkspaceData?.tagCatalog ?? [],
            taskLists: selectedTaskWorkspaceData?.taskLists ?? [],
            isLoading: true,
            errorMessage: nil
        )
        do {
            let workspace = try? await operationAPI.getWorkspace(workspaceId)
            try ensureTaskEditorMetadataOperationIsCurrent(
                accountGeneration: expectedAccountGeneration,
                workspaceID: workspaceId,
                taskOpenID: taskOpenID
            )
            guard let task = selectedTask, let openID = activeTaskOpenID else { throw CancellationError() }
            editorTagCatalogViewport.configure(api: operationAPI, workspaceID: workspaceId,
                ownerIdentity: "\(expectedAccountGeneration):\(openID)", initialNames: task.tags ?? "") { [weak self] in
                    guard let self, self.isTaskEditorMetadataOperationCurrent(accountGeneration: expectedAccountGeneration,
                        workspaceID: workspaceId, taskOpenID: openID) else { return }
                    self.visibleTagMetadata.invalidate(workspace: workspaceId)
                    self.tagMetadataRevision &+= 1
                    if self.selectedWorkspaceId == workspaceId { self.tagCountRead = UUID(); self.tagCount = nil }
                    self.markTaskDataChanged()
                }
            async let tagsLoaded = editorTagCatalogViewport.refresh()
            let optionsLoaded = await editorCatalogViewport.load(api: operationAPI, workspaceID: workspaceId,
                ownerIdentity: "\(expectedAccountGeneration):\(openID)", task: task)
            let selectedTagsLoaded = await tagsLoaded
            try ensureTaskEditorMetadataOperationIsCurrent(
                accountGeneration: expectedAccountGeneration,
                workspaceID: workspaceId,
                taskOpenID: taskOpenID
            )
            let resolvedName = workspace?.name ?? workspaceName
            reconcileEditorCatalogAuthority()
            selectedTaskWorkspaceName = resolvedName
            selectedTaskWorkspaceData = TaskEditorWorkspaceData(
                workspaceId: workspaceId,
                workspaceName: resolvedName,
                boards: [],
                columnsByBoard: [:],
                tagCatalog: [],
                taskLists: [],
                isLoading: false,
                errorMessage: optionsLoaded && selectedTagsLoaded ? nil : editorWorkspaceMetadataError ?? "Workspace options could not be refreshed."
            )
        } catch {
            guard isTaskEditorMetadataOperationCurrent(
                accountGeneration: expectedAccountGeneration,
                workspaceID: workspaceId,
                taskOpenID: taskOpenID
            )
            else {
                return
            }
            guard !Self.isCancellation(error) else { return }
            if error is AuthError || (error as? APIError)?.statusCode.map({ [401, 402, 403, 404].contains($0) }) == true {
                editorCatalogViewport.retireDeniedAuthority()
                editorTagCatalogViewport.retireAuthority()
            }
            selectedTaskWorkspaceData = TaskEditorWorkspaceData(
                workspaceId: workspaceId,
                workspaceName: workspaceName,
                boards: selectedTaskWorkspaceData?.boards ?? [],
                columnsByBoard: selectedTaskWorkspaceData?.columnsByBoard ?? [:],
                tagCatalog: [],
                taskLists: selectedTaskWorkspaceData?.taskLists ?? [],
                isLoading: false,
                errorMessage: APIError.userFacingMessage(for: error)
            )
        }
    }

    static func isCancellation(_ error: any Error) -> Bool {
        if error is CancellationError {
            return true
        }
        let nsError = error as NSError
        if nsError.domain.localizedCaseInsensitiveContains("AuthenticationServices"),
           nsError.code == 1001 {
            return true
        }
        if let urlError = error as? URLError, urlError.code == .cancelled {
            return true
        }
        if let billingError = error as? BillingServiceError, billingError == .userCancelled {
            return true
        }
        return false
    }

    private func handleRefreshError(_ error: any Error, markInitialCheckComplete: Bool) async {
        if AccountDeletionFailurePolicy.isPending(error) {
            markAccountDeletionPending()
            return
        }
        if Self.isCancellation(error) {
            return
        }
        if applyWorkspaceAccessDenial(from: error) != nil {
            if markInitialCheckComplete {
                hasCompletedInitialAccessCheck = true
            }
            errorMessage = nil
            writeCachedWidgetAgendaSnapshot()
            return
        }
        if let recovery = Self.accountAccessRecovery(for: error) {
            await handleAccountAccessRecovery(recovery)
            return
        }
        if markInitialCheckComplete {
            hasCompletedInitialAccessCheck = true
        }
        // The onboarding gate already presents this specific denial and its
        // retry action; don't also publish it to the shell's generic alert.
        if let apiError = error as? APIError, apiError.statusCode == 402,
           apiError.problemFeature == "max_workspaces", currentDefaultWorkspaceLimit != nil {
            return
        }
        errorMessage = Self.authenticatedFailureMessage(for: error)
    }

    @discardableResult
    private func applyWorkspaceAccessDenial(from error: any Error) -> WorkspaceAccessDenial? {
        if AccountDeletionFailurePolicy.isPending(error) {
            markAccountDeletionPending()
            return nil
        }
        guard let denial = (error as? APIError)?.workspaceAccessDenial else {
            return nil
        }

        switch denial {
        case .subscriptionRequired(let message):
            workspaceAccessState = .subscriptionRequired(message: message)
        case .billingUnavailable(let issue):
            workspaceAccessState = .billingUnavailable(issue)
        }
        return denial
    }

    func markAccountDeletionPending() {
        guard isAuthenticated else { return }
        hasPendingAccountDeletion = true
        errorMessage = nil
    }

    private static func accountAccessRecovery(for error: any Error) -> AccountAccessRecovery? {
        if let authError = error as? AuthError {
            switch authError {
            case .sessionUnavailable:
                return .sessionExpired
            case .environmentAccessDenied(let issue):
                return .environmentRestricted(issue)
            default:
                break
            }
        }
        if let issue = (error as? APIError)?.environmentAccessIssue {
            return .environmentRestricted(issue)
        }
        return nil
    }

    private static func authenticatedFailureMessage(for error: any Error) -> String {
        if case AuthError.authenticatedRequestUnavailable = error {
            return "Kanban could not load your account right now. Try again."
        }
        if let apiError = error as? APIError, apiError.statusCode == 401 {
            return "Kanban could not load your account right now. Try again."
        }
        return APIError.userFacingMessage(for: error)
    }

    private func persistSelectedWorkspaceId() {
        UserDefaults.standard.set(selectedWorkspaceId, forKey: Self.selectedWorkspaceDefaultsKey)
    }

    private func updateSelectedWorkspaceID(_ workspaceID: Int, persist: Bool = true) {
        if selectedWorkspaceId != workspaceID {
            workspaceSelectionGeneration &+= 1
            selectedWorkspaceId = workspaceID
        }
        if persist {
            persistSelectedWorkspaceId()
        }
    }

    private func clearWorkspaceContent(
        clearTaskEditor: Bool = true,
        preserveAppStoreDemoSeed: Bool = false,
        preserveTaskEditorOwnership: Bool = false
    ) {
        cancelTaskCreation()
        hostedWidgetSnapshot = nil
        hostedWidgetSnapshotOwner = nil
        taskCount = nil
        taskCountOwnerIdentity = nil
        taskCountRead = UUID()
        taskCountLoadingKey = nil
        boardDiscovery.close(); discoveredBoard = nil; boardDiscoverySelectionRead = UUID()
        if !preserveTaskEditorOwnership {
            stepCatalogViewport.close()
            stepOrderCatalogViewport.close()
            activeStepMutationID = nil
            editorCatalogViewport.close()
            editorTagCatalogViewport.close()
            activeTaskOpenID = nil
            taskEditorSaveReceipt = nil
        }
        boards = []
        boardCount = nil
        boardCountOwnerIdentity = nil
        boardCountRead = UUID()
        columnsByBoard = [:]
        tasks = []
        tagCatalog = []
        visibleTagMetadata.close(); tagCountRead = UUID(); tagCount = nil; tagCountWorkspaceID = 0
        taskLists = []
        listItemsByList = [:]
        selectedBoardId = 0
        selectedListId = 0
        optimisticTaskOrders = [:]
        activeTaskMoveIDs = [:]
        activeTaskMoveScopes = [:]
        if clearTaskEditor && !preserveTaskEditorOwnership {
            clearTaskAttachmentState()
            clearTaskActivityState()
            selectedTask = nil
            selectedTaskSteps = []
            selectedTaskWorkspaceId = 0
            selectedTaskWorkspaceName = nil
            selectedTaskWorkspaceData = nil
            isTaskEditorPresented = false
            taskEditorPresentationMode = .create
        }
        loadTestSeedMessage = nil
        activeLoadTestSeedID = nil
        isSeedingLoadTestData = false
        #if DEBUG
        if !preserveAppStoreDemoSeed {
            appStoreDemoSeedMessage = nil
            activeAppStoreDemoSeedID = nil
            isSeedingAppStoreDemo = false
        }
        #endif
    }

    private func clearWorkspace() {
        agendaChecklist.close()
        workspaceDiscovery.close(); boardDiscovery.close()
        discoveredWorkspace = nil; discoveredBoard = nil
        workspaceDiscoverySelectionRead = UUID(); boardDiscoverySelectionRead = UUID()
        workspaceDiscoveryPointID = nil
        discoveryWritesInFlight = []; unconfirmedDiscoveryWrites = []
        activeWorkspaceBootstrapID = nil
        workspaceLoadGeneration &+= 1
        activeWorkspaceLoadID = nil
        isLoading = false
        hostedWorkspaceRevalidationFlight?.task.cancel()
        hostedWorkspaceRevalidationFlight = nil
        hostedWorkspaceValidationRevision = nil
        verifiedTodayScope = nil
        hostedWorkspaceRevalidationState = .idle
        workspaces = []
        workspaceCatalog = []
        updateSelectedWorkspaceID(0, persist: false)
        workspaceLifecycleRevision = 0
        workspaceAccessState = .available
        hasCompletedInitialAccessCheck = false
        UserDefaults.standard.removeObject(forKey: Self.selectedWorkspaceDefaultsKey)
        clearWorkspaceContent()
    }

    private func finalizeHostedWorkspaceRevalidation(
        _ flight: HostedWorkspaceRevalidationFlight,
        didRefresh: Bool
    ) -> Bool {
        guard hostedWorkspaceRevalidationFlight?.id == flight.id,
              isCurrentWorkspaceLoad(accountGeneration: flight.accountGeneration)
        else {
            return false
        }
        hostedWorkspaceRevalidationFlight = nil

        guard hostedWorkspaceValidationRevision == flight.billingRevision else {
            return false
        }
        guard flight.authorizedWhile?() != false else {
            hostedWorkspaceValidationRevision = nil
            hostedWorkspaceRevalidationState = .idle
            verifiedTodayScope = nil
            return false
        }
        if didRefresh {
            hostedWorkspaceRevalidationState = .idle
            workspaceBootstrapState = .ready
            verifiedTodayScope = hasCompletedWorkspaceAccessValidation && selectedWorkspaceId > 0
                ? (workspaceSessionIdentity, selectedWorkspaceId, flight.billingRevision) : nil
            return true
        }

        verifiedTodayScope = nil
        if currentDefaultWorkspaceLimit != nil {
            hostedWorkspaceRevalidationState = .idle
            applyHostedWorkspaceAccessResolutionToWidget(.init(presentation: .workspaceLimitReached))
            return false
        }
        if let message = errorMessage {
            errorMessage = nil
            hostedWorkspaceRevalidationState = .failed(message: message)
            writeWidgetWorkspaceUnavailableSnapshot()
            return false
        }

        switch workspaceAccessState {
        case .available:
            hostedWorkspaceRevalidationState = .failed(
                message: "Kanban could not refresh the workspace. Try again."
            )
            writeWidgetWorkspaceUnavailableSnapshot()
        case .subscriptionRequired:
            hostedWorkspaceRevalidationState = .idle
            writeWidgetWorkspaceAccessRequiredSnapshot()
        case .billingUnavailable:
            hostedWorkspaceRevalidationState = .idle
            writeWidgetBillingUnavailableSnapshot()
        }
        return false
    }

    private func hostedWorkspaceRevalidationSucceeded(
        _ flight: HostedWorkspaceRevalidationFlight,
        didRefresh: Bool
    ) -> Bool {
        guard didRefresh,
              isAuthenticated,
              flight.authorizedWhile?() != false,
              isCurrentWorkspaceLoad(accountGeneration: flight.accountGeneration),
              hostedWorkspaceValidationRevision == flight.billingRevision,
              hostedWorkspaceRevalidationState == .idle,
              workspaceAccessState == .available
        else {
            return false
        }
        return true
    }

    private static func makeAuthService(_ configuration: AppConfiguration) -> AuthService {
        switch configuration.authMode {
        case .localDevelopment:
            configuration.localDevAuthEnabled
                ? LocalDevAuthService(userName: configuration.localDevUser)
                : KanbanSessionAuthService(configuration: configuration)
        case .microsoft, .apple, .google:
            KanbanSessionAuthService(configuration: configuration)
        }
    }

    private func installTerminalSessionHandler(on authService: AuthService) {
        let expectedAuthServiceGeneration = authServiceGeneration
        authService.setTerminalSessionHandler { [weak self] recovery in
            guard let self,
                  self.authServiceGeneration == expectedAuthServiceGeneration
            else {
                return
            }
            Task { @MainActor [weak self] in
                guard let self,
                      self.authServiceGeneration == expectedAuthServiceGeneration
                else {
                    return
                }
                await self.handleAccountAccessRecovery(recovery)
            }
        }
    }
}

private enum WorkspaceStoreError: LocalizedError {
    case noWorkspaceSelected

    var errorDescription: String? {
        switch self {
        case .noWorkspaceSelected:
            return "Select a workspace before continuing."
        }
    }
}

@MainActor
private final class OwnedAiBoardScopeAPI: TaskEditorCatalogAPIProviding {
    private let api: any TaskEditorCatalogAPIProviding
    private let workspaceID: Int
    private let ensureOwner: () throws -> Void

    init(api: any TaskEditorCatalogAPIProviding, workspaceID: Int, ensureOwner: @escaping () throws -> Void) {
        self.api = api
        self.workspaceID = workspaceID
        self.ensureOwner = ensureOwner
    }

    func getEditorBoardPage(workspaceID: Int, query: String, page: BoardPageRequest) async throws -> CollectionPageResponse<Board> {
        guard workspaceID == self.workspaceID else { throw CancellationError() }
        return try await read {
            try await api.getEditorBoardPage(workspaceID: workspaceID, query: query, page: page)
        }
    }

    func getEditorBoard(workspaceID: Int, boardID: Int) async throws -> Board {
        guard workspaceID == self.workspaceID else { throw CancellationError() }
        return try await read { try await api.getEditorBoard(workspaceID: workspaceID, boardID: boardID) }
    }

    private func read<Value: Sendable>(_ operation: () async throws -> Value) async throws -> Value {
        try ensureOwner()
        try Task.checkCancellation()
        do {
            let value = try await operation()
            try ensureOwner()
            try Task.checkCancellation()
            return value
        } catch {
            try ensureOwner()
            try Task.checkCancellation()
            throw error
        }
    }
}

@MainActor
private final class OwnedWorkspaceTagAPI: TaskEditorTagCatalogAPIProviding {
    private let api: any TaskEditorTagCatalogAPIProviding
    private let ensureOwner: () throws -> Void
    private let acknowledged: (Bool) async -> Void

    init(api: any TaskEditorTagCatalogAPIProviding, ensureOwner: @escaping () throws -> Void,
         acknowledged: @escaping (Bool) async -> Void) {
        self.api = api; self.ensureOwner = ensureOwner; self.acknowledged = acknowledged
    }

    func getEditorTagPage(workspaceID: Int, query: String, page: BoardPageRequest) async throws -> CollectionPageResponse<TaskTag> {
        try await read { try await api.getEditorTagPage(workspaceID: workspaceID, query: query, page: page) }
    }

    func getEditorTagSelection(workspaceID: Int, tags: String) async throws -> EditorTagSelection {
        try await read { try await api.getEditorTagSelection(workspaceID: workspaceID, tags: tags) }
    }

    func saveEditorTag(_ tag: TaskTag, workspaceID: Int) async throws -> TaskTag {
        try ensureOwner(); try Task.checkCancellation()
        let saved = try await api.saveEditorTag(tag, workspaceID: workspaceID)
        await acknowledged(false)
        return saved
    }

    func deleteEditorTag(tagID: Int, workspaceID: Int) async throws {
        try ensureOwner(); try Task.checkCancellation()
        try await api.deleteEditorTag(tagID: tagID, workspaceID: workspaceID)
        await acknowledged(true)
    }

    private func read<Value: Sendable>(_ operation: () async throws -> Value) async throws -> Value {
        try ensureOwner(); try Task.checkCancellation()
        do {
            let value = try await operation()
            try ensureOwner(); try Task.checkCancellation()
            return value
        } catch {
            try ensureOwner(); try Task.checkCancellation()
            throw error
        }
    }
}
