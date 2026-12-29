import Foundation
import Observation

@MainActor
@Observable
final class MicrosoftTodoStore {
    typealias Authenticator = @MainActor @Sendable (URL) async throws -> URL

    var status: MicrosoftTodoStatus?
    var lists: [MicrosoftTodoList] = []
    var tasks: [MicrosoftTodoTask] = []
    var selectedListId = "all"
    var query = ""
    var showCompleted = false
    var onlyToday = false
    var onlyImportant = false
    var onlyPlanned = false
    var selectedTaskIds: Set<String> = [] {
        didSet { if selectedTaskIds != oldValue { importSelectionGeneration &+= 1 } }
    }
    var selectedTask: MicrosoftTodoTask?
    var isLoading = false
    var isRefreshing = false
    private(set) var isLoadingConnection = false
    private(set) var isDisconnecting = false
    @ObservationIgnored private var connectionRead: (id: UUID, task: Task<MicrosoftTodoStatus, Error>)?
    @ObservationIgnored private var connectionRevision = 0
    var needsConnection = false
    var errorMessage: String?
    var statusMessage: String?
    var completionBusyIds: Set<String> = []
    private(set) var isConnecting = false
    private var cachedAt: Date?
    private var ownedImportOwner: String?
    private var ownedImportFlight: UUID?
    private var ownedImportUnknown: String?
    private var ownedImportReceipt: (operation: UUID, result: OwnedImportResult)?
    @ObservationIgnored private var importSelectionGeneration: UInt = 0

    enum OwnedImportResult {
        case acknowledged(succeeded: Int, failed: Int, message: String)
        case rejected(String)
        case unconfirmed(String)
        case superseded
    }

    func importOwnedTasks(_ submitted: [MicrosoftTodoTask], options: MicrosoftTodoAddOptions,
                          api: any KanbanAPIProviding, owner: String, operation: UUID,
                          ensureOwner: () throws -> Void) async -> OwnedImportResult {
        do { try ensureOwner(); try Task.checkCancellation() } catch { return .superseded }
        if ownedImportOwner != owner {
            ownedImportOwner = owner; ownedImportFlight = nil; ownedImportUnknown = nil; ownedImportReceipt = nil
        }
        if let receipt = ownedImportReceipt, receipt.operation == operation { return receipt.result }
        if let ownedImportUnknown { return .unconfirmed(ownedImportUnknown) }
        guard ownedImportFlight == nil, !submitted.isEmpty else { return .rejected("An import is already in progress.") }
        ownedImportFlight = operation
        let submittedSelection = importSelectionGeneration
        defer { if ownedImportOwner == owner, ownedImportFlight == operation { ownedImportFlight = nil } }
        do {
            try ensureOwner(); try Task.checkCancellation()
            let succeeded: Int, failed: Int, message: String
            if submitted.count == 1, let task = submitted.first {
                let saved = try await api.importMicrosoftTodoTask(listId: task.externalListId, taskId: task.externalTaskId, options: options)
                guard saved.id > 0, saved.workspaceId == nil || saved.workspaceId == options.workspaceId, saved.boardId == options.boardId,
                      saved.category.utf8.elementsEqual(options.columnName.utf8) else {
                    throw APIError.requestFailed(502, "The import acknowledgement could not be reconciled.")
                }
                succeeded = 1; failed = 0; message = "Imported \(task.title)."
            } else {
                let result = try await api.importMicrosoftTodoTasks(MicrosoftTodoBulkImportRequest(
                    tasks: submitted.map { MicrosoftTodoTaskReference(listId: $0.externalListId, taskId: $0.externalTaskId) }, options: options))
                guard result.succeeded >= 0, result.failed >= 0,
                      result.succeeded <= submitted.count, result.failed == submitted.count - result.succeeded else {
                    throw APIError.requestFailed(502, "The import acknowledgement could not be reconciled.")
                }
                succeeded = result.succeeded; failed = result.failed
                message = failed == 0 ? "Imported \(succeeded) Microsoft To Do tasks." : "Imported \(succeeded); \(failed) failed. The acknowledged batch will not be repeated automatically."
            }
            let receipt = OwnedImportResult.acknowledged(succeeded: succeeded, failed: failed, message: message)
            // A known receipt remains known even when its original presentation/account retires.
            if ownedImportOwner == owner { ownedImportReceipt = (operation, receipt) }
            do {
                try ensureOwner()
                statusMessage = message
                if failed == 0, importSelectionGeneration == submittedSelection { selectedTaskIds.subtract(submitted.map(\.stableId)) }
                else { errorMessage = message } // No per-reference success list exists; preserve unmet selection.
            } catch { }
            return receipt
        } catch {
            let status = (error as? APIError)?.statusCode
            let unknown = error is CancellationError || status == nil || status == 408 || status.map { $0 >= 500 } == true
            let message = unknown ? "The import was not confirmed. Your selection is retained. Do not repeat it: tasks may already have been created." : APIError.userFacingMessage(for: error)
            if ownedImportOwner == owner, unknown { ownedImportUnknown = message }
            do { try ensureOwner(); errorMessage = message } catch { }
            return unknown ? .unconfirmed(message) : .rejected(message)
        }
    }

    var isUnavailable: Bool {
        status?.isAvailable == false && status?.requiresMicrosoftSignIn != true
    }

    var unavailableMessage: String {
        status?.message.nilIfBlank ?? errorMessage?.nilIfBlank ?? "Microsoft To Do connection is temporarily unavailable."
    }

    var accountName: String {
        status?.accountName.nilIfBlank
            ?? tasks.first?.accountName?.nilIfBlank
            ?? "Microsoft To Do"
    }

    var selectedTasks: [MicrosoftTodoTask] {
        tasks.filter { selectedTaskIds.contains($0.stableId) }
    }

    var filteredTasks: [MicrosoftTodoTask] {
        let trimmedQuery = query.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        return tasks.filter { task in
            if selectedListId != "all", task.externalListId != selectedListId { return false }
            if !showCompleted, task.isCompleted { return false }
            if onlyToday, !Self.isToday(task.dueAt) { return false }
            if onlyImportant, !task.isImportant { return false }
            if onlyPlanned, task.dueAt == nil && task.startAt == nil && task.reminderAt == nil { return false }
            if !trimmedQuery.isEmpty {
                let haystack = [
                    task.title,
                    task.body ?? "",
                    task.externalListName,
                    task.categories ?? ""
                ].joined(separator: " ").lowercased()
                if !haystack.contains(trimmedQuery) { return false }
            }
            return true
        }
        .sorted(by: Self.compareTasks)
    }

    var activeFilterCount: Int {
        var count = 0
        if selectedListId != "all" { count += 1 }
        if !query.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { count += 1 }
        if showCompleted { count += 1 }
        if onlyToday { count += 1 }
        if onlyImportant { count += 1 }
        if onlyPlanned { count += 1 }
        return count
    }

    func load(api: KanbanAPIProviding, force: Bool = false) async {
        guard force || cachedAt == nil || Date().timeIntervalSince(cachedAt ?? .distantPast) > 180 else { return }
        isLoading = tasks.isEmpty
        errorMessage = nil
        defer { isLoading = false }
        do {
            status = try await api.getMicrosoftTodoStatus()
            if isUnavailable {
                applyUnavailableStatus()
                return
            }
            needsConnection = status?.requiresMicrosoftSignIn == true || !(status?.isConnected ?? false)
            async let loadedLists = api.getMicrosoftTodoLists()
            async let loadedTasks = api.getMicrosoftTodoTasks()
            lists = try await loadedLists
            tasks = try await loadedTasks
            cachedAt = Date()
            selectedTask = reconcileSelectedTask()
            if tasks.isEmpty {
                await refresh(api: api)
            }
        } catch {
            handle(error)
        }
    }

    func refresh(api: KanbanAPIProviding) async {
        isRefreshing = true
        errorMessage = nil
        needsConnection = false
        defer { isRefreshing = false }
        do {
            if isUnavailable {
                await load(api: api, force: true)
                return
            }
            let snapshot = try await api.refreshMicrosoftTodo()
            apply(snapshot)
            statusMessage = "Updated \(snapshot.tasks.count) Microsoft To Do tasks."
        } catch {
            handle(error)
        }
    }

    func connect(
        api: any MicrosoftTodoConnectionAPIProviding,
        authenticate: Authenticator
    ) async {
        guard !isConnecting else { return }
        isConnecting = true
        defer { isConnecting = false }
        errorMessage = nil
        guard !isUnavailable else {
            errorMessage = unavailableMessage
            return
        }
        var authenticationCompleted = false
        do {
            let returnURL = URL(string: "kanbantasker://microsoft-todo/connect")!
            let response = try await api.startMicrosoftTodoConnect(returnURL: returnURL)
            guard let authorizeURL = URL(string: response.authorizeUrl) else { throw APIError.invalidURL }
            let callback = try await authenticate(authorizeURL)
            if let message = Self.connectionReturnMessage(callback) {
                needsConnection = true
                errorMessage = message
                return
            }
            authenticationCompleted = true
            statusMessage = "Microsoft To Do connected."
            needsConnection = false
            let snapshot = try await api.refreshMicrosoftTodo()
            apply(snapshot)
            statusMessage = "Updated \(snapshot.tasks.count) Microsoft To Do tasks."
        } catch {
            if authenticationCompleted {
                handle(error)
                return
            }
            needsConnection = true
            if WebAuthenticationSessionPolicy.isCancellation(error) {
                return
            }
            errorMessage = APIError.userFacingMessage(for: error)
        }
    }

    /// Read-only cleanup access must not load tasks, refresh Graph, or connect.
    func loadConnectionStatus(api: KanbanAPIProviding) async {
        guard !isDisconnecting else { return }
        let revision = connectionRevision
        let flight: (id: UUID, task: Task<MicrosoftTodoStatus, Error>)
        if let existing = connectionRead {
            flight = existing
        } else {
            flight = (UUID(), Task { try await api.getMicrosoftTodoStatus() })
            connectionRead = flight
        }
        isLoadingConnection = true
        defer {
            if connectionRead?.id == flight.id {
                connectionRead = nil
                isLoadingConnection = false
            }
        }
        errorMessage = nil
        do {
            let result = try await flight.task.value
            try Task.checkCancellation()
            guard revision == connectionRevision else { return }
            status = result
            needsConnection = result.isConnected != true
        } catch {
            if !Task.isCancelled, revision == connectionRevision {
                errorMessage = APIError.userFacingMessage(for: error)
            }
        }
    }

    func disconnect(api: KanbanAPIProviding) async {
        guard !isDisconnecting else { return }
        connectionRevision += 1
        connectionRead?.task.cancel()
        connectionRead = nil
        isLoadingConnection = false
        isDisconnecting = true
        defer { isDisconnecting = false }
        errorMessage = nil
        do {
            status = try await api.disconnectMicrosoftTodo()
            lists = []
            tasks = []
            selectedTask = nil
            selectedTaskIds.removeAll()
            cachedAt = nil
            needsConnection = true
            statusMessage = status?.message.nilIfBlank ?? "Microsoft To Do disconnected."
        } catch {
            errorMessage = APIError.userFacingMessage(for: error)
        }
    }

    func toggleCompleted(_ task: MicrosoftTodoTask, api: KanbanAPIProviding, isCompleted: Bool) async {
        let key = task.stableId
        guard !completionBusyIds.contains(key) else { return }
        completionBusyIds.insert(key)
        let original = task
        upsert(task.withCompletion(isCompleted))
        defer { completionBusyIds.remove(key) }
        do {
            let updated = try await api.setMicrosoftTodoCompleted(
                listId: task.externalListId,
                taskId: task.externalTaskId,
                isCompleted: isCompleted
            )
            upsert(updated)
        } catch {
            upsert(original)
            errorMessage = APIError.userFacingMessage(for: error)
        }
    }

    func importTasks(_ tasksToImport: [MicrosoftTodoTask], options: MicrosoftTodoAddOptions, api: KanbanAPIProviding) async -> Bool {
        guard !tasksToImport.isEmpty else { return false }
        errorMessage = nil
        do {
            if tasksToImport.count == 1, let task = tasksToImport.first {
                _ = try await api.importMicrosoftTodoTask(
                    listId: task.externalListId,
                    taskId: task.externalTaskId,
                    options: options
                )
                statusMessage = "Imported \(task.title)."
            } else {
                let result = try await api.importMicrosoftTodoTasks(
                    MicrosoftTodoBulkImportRequest(
                        tasks: tasksToImport.map {
                            MicrosoftTodoTaskReference(listId: $0.externalListId, taskId: $0.externalTaskId)
                        },
                        options: options
                    )
                )
                statusMessage = result.failed == 0
                    ? "Imported \(result.succeeded) Microsoft To Do tasks."
                    : "Imported \(result.succeeded); \(result.failed) failed."
                if let first = result.messages.first, result.failed > 0 {
                    errorMessage = first
                }
            }
            selectedTaskIds.removeAll()
            return true
        } catch {
            handle(error)
            return false
        }
    }

    func toggleBulkSelection(_ task: MicrosoftTodoTask, isSelected: Bool) {
        if isSelected {
            selectedTaskIds.insert(task.stableId)
        } else {
            selectedTaskIds.remove(task.stableId)
        }
    }

    func clearSelection() {
        selectedTaskIds.removeAll()
    }

    private func apply(_ snapshot: MicrosoftTodoSnapshot) {
        status = MicrosoftTodoStatus(
            isAvailable: true,
            requiresMicrosoftSignIn: false,
            isConnected: true,
            accountName: snapshot.accountName,
            message: "Microsoft To Do is available.",
            code: nil,
            connectedAt: status?.connectedAt,
            lastRefreshAt: snapshot.summary.lastRefreshAt
        )
        lists = snapshot.lists
        tasks = snapshot.tasks
        cachedAt = Date()
        selectedTask = reconcileSelectedTask()
        selectedTaskIds = selectedTaskIds.filter { key in tasks.contains { $0.stableId == key } }
    }

    private func applyUnavailableStatus() {
        needsConnection = false
        lists = []
        tasks = []
        selectedTask = nil
        selectedTaskIds.removeAll()
        cachedAt = Date()
        errorMessage = nil
    }

    private func upsert(_ task: MicrosoftTodoTask) {
        if let index = tasks.firstIndex(where: { $0.stableId == task.stableId }) {
            tasks[index] = task
        } else {
            tasks.insert(task, at: 0)
        }
        if selectedTask?.stableId == task.stableId {
            selectedTask = task
        }
    }

    private func reconcileSelectedTask() -> MicrosoftTodoTask? {
        guard let selectedTask else { return nil }
        return tasks.first { $0.stableId == selectedTask.stableId }
    }

    private func handle(_ error: any Error) {
        if let apiError = error as? APIError, apiError.requiresMicrosoftTodoConsent {
            needsConnection = true
            errorMessage = nil
            return
        }
        if WebAuthenticationSessionPolicy.isCancellation(error) {
            return
        }
        errorMessage = APIError.userFacingMessage(for: error)
    }

    private static func compareTasks(_ left: MicrosoftTodoTask, _ right: MicrosoftTodoTask) -> Bool {
        switch (left.isCompleted, right.isCompleted) {
        case (false, true): return true
        case (true, false): return false
        default: break
        }
        let leftDate = left.dueAt ?? left.startAt ?? .distantFuture
        let rightDate = right.dueAt ?? right.startAt ?? .distantFuture
        if leftDate != rightDate { return leftDate < rightDate }
        if left.isImportant != right.isImportant { return left.isImportant }
        return left.title.localizedCaseInsensitiveCompare(right.title) == .orderedAscending
    }

    private static func isToday(_ date: Date?) -> Bool {
        guard let date else { return false }
        return Calendar.current.isDateInToday(date)
    }

    private static func connectionReturnMessage(_ url: URL) -> String? {
        guard let components = URLComponents(url: url, resolvingAgainstBaseURL: false) else { return nil }
        if components.queryItems?.contains(where: { $0.name == "todoConnected" && $0.value == "1" }) == true {
            return nil
        }
        guard let error = components.queryItems?.first(where: { $0.name == "todoError" })?.value else {
            return nil
        }
        switch error {
        case "connection_conflict":
            return "This Microsoft To Do account is already connected to another Kanban account."
        case "connect_failed":
            return "Microsoft To Do connection was canceled or failed. Try connecting again."
        default:
            return "Microsoft To Do connection could not be completed."
        }
    }
}

private extension MicrosoftTodoTask {
    func withCompletion(_ isCompleted: Bool) -> MicrosoftTodoTask {
        var next = self
        next.status = isCompleted ? "completed" : "notStarted"
        return next
    }
}

private extension String {
    var nilIfBlank: String? {
        let trimmed = trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : trimmed
    }
}
