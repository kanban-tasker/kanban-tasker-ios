import Foundation
import SwiftUI
import UniformTypeIdentifiers

enum Priority: String, Codable, CaseIterable, Identifiable, Sendable {
    case none = "None"
    case low = "Low"
    case medium = "Medium"
    case high = "High"

    nonisolated var id: String { rawValue }

    nonisolated var rank: Int {
        switch self {
        case .high: 0
        case .medium: 1
        case .low: 2
        case .none: 3
        }
    }

    var color: Color {
        switch self {
        case .high: .red
        case .medium: .orange
        case .low: .green
        case .none: .secondary
        }
    }

    nonisolated static func normalized(_ value: String?) -> Priority {
        Priority(rawValue: value ?? "") ?? .none
    }
}

struct Workspace: Codable, Identifiable, Hashable, Sendable {
    var id: Int
    var name: String
    var description: String
    var slug: String
    var role: String
    var createdAt: Date?
    var archivedAt: Date?
    var boardCount: Int
    var listCount: Int

    static var blank: Workspace {
        Workspace(
            id: 0,
            name: "",
            description: "",
            slug: "",
            role: "Owner",
            createdAt: nil,
            archivedAt: nil,
            boardCount: 0,
            listCount: 0
        )
    }
}

struct UpdateWorkspaceRequest: Encodable, Equatable, Sendable {
    var name: String
    var description: String
}

struct WorkspaceDeletionImpact: Codable, Equatable, Sendable {
    var workspaceId: Int
    var workspaceName: String
    var archivedAt: Date?
    var memberCount: Int
    var boardCount: Int
    var taskCount: Int
    var listCount: Int
    var listItemCount: Int
    var attachmentCount: Int
    var attachmentBytes: Int64
    var aiConversationCount: Int
    var reminderCount: Int
}

enum WorkspaceExportState: String, Equatable, Sendable {
    case queued
    case processing
    case completed
    case failed
    case canceled
    case expired
    case unknown

    nonisolated static func normalized(_ value: String) -> WorkspaceExportState {
        WorkspaceExportState(rawValue: value.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()) ?? .unknown
    }
}

struct WorkspaceExportJob: Codable, Identifiable, Equatable, Sendable {
    var id: UUID
    var workspaceId: Int?
    var status: String
    var sizeBytes: Int64
    var errorCode: String?
    var errorMessage: String?
    var createdAt: Date
    var completedAt: Date?
    var expiresAt: Date

    nonisolated var state: WorkspaceExportState {
        WorkspaceExportState.normalized(status)
    }
}

struct WorkspaceExportDownloadLink: Codable, Equatable, Sendable {
    var url: URL
    var expiresAt: Date
    var fileName: String
}

enum UserFeedbackCategory: String, Codable, CaseIterable, Identifiable, Sendable {
    case bug = "bug"
    case featureRequest = "feature_request"
    case billingAccount = "billing_account"
    case questionHelp = "question_help"
    case other = "other"

    nonisolated func label(commerceVisible: Bool) -> String {
        self == .billingAccount && !commerceVisible ? "Account" : label
    }

    nonisolated var id: String { rawValue }

    nonisolated var label: String {
        switch self {
        case .bug: "Bug"
        case .featureRequest: "Feature request"
        case .billingAccount: "Billing/account"
        case .questionHelp: "Question/help"
        case .other: "Other"
        }
    }
}

struct SubmitUserFeedbackRequest: Encodable, Equatable, Sendable {
    var category: String
    var message: String
    var canContact: Bool
    var workspaceId: Int?
    var clientKind: String?
    var appVersion: String?
    var pageOrView: String?
    var osOrBrowser: String?
}

struct UserFeedback: Codable, Identifiable, Equatable, Sendable {
    var id: Int64
    var userProfileId: Int
    var workspaceId: Int?
    var category: String
    var message: String
    var canContact: Bool
    var contactEmail: String?
    var displayName: String?
    var clientKind: String?
    var appVersion: String?
    var pageOrView: String?
    var osOrBrowser: String?
    var planCode: String?
    var status: String
    var submissionState: String?
    var metadataJson: String?
    var attachments: [UserFeedbackAttachment]?
    var createdAt: Date
    var updatedAt: Date
}

enum AppAnnouncementSeverity: String, Codable, Sendable {
    case info
    case warning
    case critical

    static func normalized(_ value: String) -> AppAnnouncementSeverity {
        AppAnnouncementSeverity(rawValue: value.lowercased()) ?? .info
    }
}

struct AppAnnouncement: Codable, Identifiable, Equatable, Sendable {
    var id: Int64
    var title: String
    var body: String
    var severity: String
    var placement: String
    var audience: String
    var startsAt: Date
    var endsAt: Date?
    var dismissible: Bool
    var actionText: String?
    var actionUrl: String?
    var createdAt: Date
    var updatedAt: Date?

    var normalizedSeverity: AppAnnouncementSeverity {
        AppAnnouncementSeverity.normalized(severity)
    }

    var actionURL: URL? {
        guard let actionUrl,
              let url = URL(string: actionUrl),
              let scheme = url.scheme?.lowercased(),
              scheme == "https" || scheme == "http"
        else {
            return nil
        }
        return url
    }
}

nonisolated struct Board: Codable, Identifiable, Hashable, Sendable {
    var id: Int
    var workspaceId: Int? = nil
    var workspaceName: String? = nil
    var name: String
    var notes: String?
    var description: String?
    var createdAt: Date?
    var archivedAt: Date?
    var tasks: [KanbanTask]?
}

nonisolated struct KanbanColumn: Codable, Identifiable, Hashable, Sendable {
    var id: Int
    var boardId: Int
    var columnName: String
    var position: Int
    var maxTaskLimit: Int
    var width: Double?
    var colorHex: String?
    var isArchive: Bool?
    var isCompleted: Bool
    var isFuture: Bool?
}

struct KanbanTask: Codable, Identifiable, Hashable, Transferable, Sendable {
    static var transferRepresentation: some TransferRepresentation {
        CodableRepresentation(contentType: .kanbanTask)
    }

    var id: Int
    var boardId: Int
    var title: String
    var description: String?
    var category: String
    var positionKey: Int64
    var priority: String?
    var colorKey: String?
    var tags: String?
    var tagDisplay: [TagDisplay]? = nil
    var startAt: Date?
    var dueAt: Date?
    var endAt: Date?
    var finishedAt: Date?
    var archivedAt: Date?
    var reminderTime: String?
    var reminderOffsetMinutes: Int?
    var recurrenceKind: String?
    var recurrenceBehavior: String?
    var recurrenceInterval: Int?
    var recurrenceTargetColumn: String?
    var recurrenceSourceTaskId: Int?
    var isArchived: Bool?
    var steps: [TaskStep]?
    var checklistCount: Int?
    var completedChecklistCount: Int?
    var workspaceId: Int?
    var workspaceName: String?
    var boardName: String?
    var columnName: String?
    var activityEntries: [TaskActivityEntry]?

    // Preserve the server version verbatim; Date encoding can discard fractional precision.
    var updatedAt: String?

    var effectivePriority: Priority {
        Priority.normalized(colorKey ?? priority)
    }

    var tagList: [String] {
        TagFormatting.split(tags)
    }

    var isActive: Bool {
        isArchived != true
    }

    var effectiveChecklistCount: Int {
        checklistCount ?? steps?.count ?? 0
    }

    var effectiveCompletedChecklistCount: Int {
        let completed = completedChecklistCount ?? steps?.filter(\.isComplete).count ?? 0
        let total = effectiveChecklistCount
        guard total > 0 else { return 0 }
        return min(max(completed, 0), total)
    }

    static func blank(boardId: Int, columnName: String) -> KanbanTask {
        KanbanTask(
            id: 0,
            boardId: boardId,
            title: "",
            description: "",
            category: columnName,
            positionKey: 0,
            priority: Priority.none.rawValue,
            colorKey: Priority.none.rawValue,
            tags: "",
            startAt: nil,
            dueAt: nil,
            endAt: nil,
            finishedAt: nil,
            archivedAt: nil,
            reminderTime: nil,
            reminderOffsetMinutes: nil,
            recurrenceKind: nil,
            recurrenceBehavior: nil,
            recurrenceInterval: nil,
            recurrenceTargetColumn: nil,
            recurrenceSourceTaskId: nil,
            isArchived: false,
            steps: [],
            workspaceId: nil,
            workspaceName: nil,
            boardName: nil,
            columnName: nil,
            activityEntries: nil
        )
    }

    enum CodingKeys: String, CodingKey {
        case id
        case boardId
        case title
        case description
        case category
        case positionKey
        case columnIndex
        case priority
        case colorKey
        case tags
        case tagDisplay
        case startAt
        case dueAt
        case endAt
        case finishedAt
        case archivedAt
        case reminderTime
        case reminderOffsetMinutes
        case recurrenceKind
        case recurrenceBehavior
        case recurrenceInterval
        case recurrenceTargetColumn
        case recurrenceSourceTaskId
        case isArchived
        case steps
        case checklistCount
        case completedChecklistCount
        case workspaceId
        case workspaceName
        case boardName
        case columnName
        case activityEntries
        case updatedAt
    }

    init(
        id: Int,
        boardId: Int,
        title: String,
        description: String?,
        category: String,
        positionKey: Int64,
        priority: String?,
        colorKey: String?,
        tags: String?,
        startAt: Date?,
        dueAt: Date?,
        endAt: Date?,
        finishedAt: Date?,
        archivedAt: Date?,
        reminderTime: String?,
        reminderOffsetMinutes: Int?,
        recurrenceKind: String?,
        recurrenceBehavior: String?,
        recurrenceInterval: Int?,
        recurrenceTargetColumn: String?,
        recurrenceSourceTaskId: Int?,
        isArchived: Bool?,
        steps: [TaskStep]?,
        workspaceId: Int?,
        workspaceName: String?,
        boardName: String?,
        columnName: String?,
        activityEntries: [TaskActivityEntry]? = nil,
        checklistCount: Int? = nil,
        completedChecklistCount: Int? = nil,
        updatedAt: String? = nil
    ) {
        self.id = id
        self.boardId = boardId
        self.title = title
        self.description = description
        self.category = category
        self.positionKey = positionKey
        self.priority = priority
        self.colorKey = colorKey
        self.tags = tags
        self.startAt = startAt
        self.dueAt = dueAt
        self.endAt = endAt
        self.finishedAt = finishedAt
        self.archivedAt = archivedAt
        self.reminderTime = reminderTime
        self.reminderOffsetMinutes = reminderOffsetMinutes
        self.recurrenceKind = recurrenceKind
        self.recurrenceBehavior = recurrenceBehavior
        self.recurrenceInterval = recurrenceInterval
        self.recurrenceTargetColumn = recurrenceTargetColumn
        self.recurrenceSourceTaskId = recurrenceSourceTaskId
        self.isArchived = isArchived
        self.steps = steps
        self.checklistCount = checklistCount
        self.completedChecklistCount = completedChecklistCount
        self.workspaceId = workspaceId
        self.workspaceName = workspaceName
        self.boardName = boardName
        self.columnName = columnName
        self.activityEntries = activityEntries
        self.updatedAt = updatedAt
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        id = try container.decode(Int.self, forKey: .id)
        boardId = try container.decode(Int.self, forKey: .boardId)
        title = try container.decode(String.self, forKey: .title)
        description = try container.decodeIfPresent(String.self, forKey: .description)
        category = try container.decode(String.self, forKey: .category)
        if let key = try container.decodeIfPresent(Int64.self, forKey: .positionKey) {
            positionKey = key
        } else if let legacyIndex = try container.decodeIfPresent(Int.self, forKey: .columnIndex) {
            positionKey = Int64(legacyIndex)
        } else {
            positionKey = 0
        }
        priority = try container.decodeIfPresent(String.self, forKey: .priority)
        colorKey = try container.decodeIfPresent(String.self, forKey: .colorKey)
        tags = try container.decodeIfPresent(String.self, forKey: .tags)
        tagDisplay = try container.decodeIfPresent([TagDisplay].self, forKey: .tagDisplay)
        startAt = try container.decodeIfPresent(Date.self, forKey: .startAt)
        dueAt = try container.decodeIfPresent(Date.self, forKey: .dueAt)
        endAt = try container.decodeIfPresent(Date.self, forKey: .endAt)
        finishedAt = try container.decodeIfPresent(Date.self, forKey: .finishedAt)
        archivedAt = try container.decodeIfPresent(Date.self, forKey: .archivedAt)
        reminderTime = try container.decodeIfPresent(String.self, forKey: .reminderTime)
        if let decodedReminderOffset = try container.decodeIfPresent(Int.self, forKey: .reminderOffsetMinutes),
           decodedReminderOffset >= 0 {
            reminderOffsetMinutes = decodedReminderOffset
        } else {
            reminderOffsetMinutes = nil
        }
        recurrenceKind = try container.decodeIfPresent(String.self, forKey: .recurrenceKind)
        recurrenceBehavior = try container.decodeIfPresent(String.self, forKey: .recurrenceBehavior)
        recurrenceInterval = try container.decodeIfPresent(Int.self, forKey: .recurrenceInterval)
        recurrenceTargetColumn = try container.decodeIfPresent(String.self, forKey: .recurrenceTargetColumn)
        recurrenceSourceTaskId = try container.decodeIfPresent(Int.self, forKey: .recurrenceSourceTaskId)
        isArchived = try container.decodeIfPresent(Bool.self, forKey: .isArchived)
        steps = try container.decodeIfPresent([TaskStep].self, forKey: .steps)
        checklistCount = try container.decodeIfPresent(Int.self, forKey: .checklistCount)
        completedChecklistCount = try container.decodeIfPresent(Int.self, forKey: .completedChecklistCount)
        workspaceId = try container.decodeIfPresent(Int.self, forKey: .workspaceId)
        workspaceName = try container.decodeIfPresent(String.self, forKey: .workspaceName)
        boardName = try container.decodeIfPresent(String.self, forKey: .boardName)
        columnName = try container.decodeIfPresent(String.self, forKey: .columnName)
        activityEntries = try container.decodeIfPresent([TaskActivityEntry].self, forKey: .activityEntries)
        updatedAt = try container.decodeIfPresent(String.self, forKey: .updatedAt)
    }

    func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(id, forKey: .id)
        try container.encode(boardId, forKey: .boardId)
        try container.encode(title, forKey: .title)
        try container.encodeIfPresent(description, forKey: .description)
        try container.encode(category, forKey: .category)
        try container.encode(positionKey, forKey: .positionKey)
        try container.encodeIfPresent(priority, forKey: .priority)
        try container.encodeIfPresent(colorKey, forKey: .colorKey)
        try container.encodeIfPresent(tags, forKey: .tags)
        try container.encodeIfPresent(tagDisplay, forKey: .tagDisplay)
        try container.encodeIfPresent(startAt, forKey: .startAt)
        try container.encodeIfPresent(dueAt, forKey: .dueAt)
        try container.encodeIfPresent(endAt, forKey: .endAt)
        try container.encodeIfPresent(finishedAt, forKey: .finishedAt)
        try container.encodeIfPresent(archivedAt, forKey: .archivedAt)
        try container.encodeIfPresent(reminderTime, forKey: .reminderTime)
        try container.encode(reminderOffsetMinutes ?? -1, forKey: .reminderOffsetMinutes)
        try container.encodeIfPresent(recurrenceKind, forKey: .recurrenceKind)
        try container.encodeIfPresent(recurrenceBehavior, forKey: .recurrenceBehavior)
        try container.encodeIfPresent(recurrenceInterval, forKey: .recurrenceInterval)
        try container.encodeIfPresent(recurrenceTargetColumn, forKey: .recurrenceTargetColumn)
        try container.encodeIfPresent(recurrenceSourceTaskId, forKey: .recurrenceSourceTaskId)
        try container.encodeIfPresent(isArchived, forKey: .isArchived)
        try container.encodeIfPresent(steps, forKey: .steps)
        try container.encodeIfPresent(workspaceId, forKey: .workspaceId)
        try container.encodeIfPresent(workspaceName, forKey: .workspaceName)
        try container.encodeIfPresent(boardName, forKey: .boardName)
        try container.encodeIfPresent(columnName, forKey: .columnName)
        try container.encodeIfPresent(activityEntries, forKey: .activityEntries)
        try container.encodeIfPresent(updatedAt, forKey: .updatedAt)
    }
}

struct KanbanTaskDragPayload: Codable, Hashable, Identifiable, Transferable, Sendable {
    static var transferRepresentation: some TransferRepresentation {
        CodableRepresentation(contentType: .kanbanTaskDragPayload)
    }

    var workspaceId: Int?
    var boardId: Int
    var taskId: Int
    var sourceColumnId: Int

    var id: Self { self }
}

struct TaskDropPlacement: Hashable, Sendable {
    var destinationColumn: KanbanColumn
    var beforeTaskId: Int?
    var afterTaskId: Int?
}

struct TaskActivityEntry: Codable, Identifiable, Hashable, Sendable {
    var id: Int
    var taskId: Int
    var authorUserProfileId: Int?
    var authorDisplayName: String
    var body: String
    var createdAt: Date
    var updatedAt: Date?
    var deletedAt: Date?
}

struct CreateTaskActivityEntryRequest: Encodable, Sendable {
    var body: String
}

struct UpdateTaskActivityEntryRequest: Encodable, Sendable {
    var body: String
}

struct TaskSaveRequest: Encodable, Sendable {
    var id: Int
    var updatedAt: String?
    var boardId: Int
    var title: String
    var description: String?
    var category: String
    var positionKey: Int64
    var priority: String?
    var colorKey: String?
    var tags: String?
    var startAt: Date?
    var dueAt: Date?
    var endAt: Date?
    var finishedAt: Date?
    var archivedAt: Date?
    var reminderOffsetMinutes: Int
    var recurrenceKind: String?
    var recurrenceBehavior: String?
    var recurrenceInterval: Int?
    var recurrenceTargetColumn: String?
    var recurrenceSourceTaskId: Int?
    var isArchived: Bool?

    init(task: KanbanTask) {
        id = task.id
        updatedAt = task.updatedAt
        boardId = task.boardId
        title = task.title
        description = task.description
        category = task.category
        positionKey = task.positionKey
        priority = task.priority
        colorKey = task.colorKey
        tags = task.tags
        startAt = task.startAt
        dueAt = task.dueAt
        endAt = task.endAt
        finishedAt = task.finishedAt
        archivedAt = task.archivedAt
        reminderOffsetMinutes = task.reminderOffsetMinutes ?? -1
        recurrenceKind = task.recurrenceKind
        recurrenceBehavior = task.recurrenceBehavior
        recurrenceInterval = task.recurrenceInterval
        recurrenceTargetColumn = task.recurrenceTargetColumn
        recurrenceSourceTaskId = task.recurrenceSourceTaskId
        isArchived = task.isArchived
    }
}

nonisolated struct TaskStep: Codable, Identifiable, Hashable, Sendable {
    var id: Int
    var taskId: Int
    var title: String
    var isComplete: Bool
    var position: Int
    var completedAt: Date?
}

nonisolated struct TaskTag: Codable, Identifiable, Hashable, Sendable {
    var id: Int
    var workspaceId: Int?
    var name: String
    var normalizedName: String?
    var colorHex: String
    var createdAt: Date?
    var updatedAt: Date?
}

struct TaskSearchOptions: Sendable {
    var query: String?
    var boardId: Int?
    var column: String?
    var priority: String?
    var includeArchived: Bool?
    var from: Date?
    var to: Date?
}

nonisolated struct TaskList: Codable, Identifiable, Hashable, Sendable {
    var id: Int
    var workspaceId: Int?
    var name: String
    var notes: String?
    var colorHex: String
    var iconKey: String
    var sortOrder: Int
    var createdAt: Date?
    var updatedAt: Date?
    var archivedAt: Date?
    var items: [TaskListItem]?

    static var blank: TaskList {
        TaskList(
            id: 0,
            workspaceId: nil,
            name: "",
            notes: "",
            colorHex: "#0C66E4",
            iconKey: "list.bullet",
            sortOrder: 0,
            createdAt: nil,
            updatedAt: nil,
            archivedAt: nil,
            items: nil
        )
    }
}

nonisolated struct TaskListItem: Codable, Identifiable, Hashable, Sendable {
    var tagDisplay: [TagDisplay]? = nil
    var id: Int
    var listId: Int
    var title: String
    var notes: String?
    var tags: String?
    var isCompleted: Bool
    var sortOrder: Int
    var dueAt: Date?
    var completedAt: Date?
    var createdAt: Date?
    var updatedAt: Date?
    var archivedAt: Date?
    var recurrenceKind: String
    var recurrenceInterval: Int
    var recurrenceSourceItemId: Int?
    var workspaceId: Int?
    var workspaceName: String?
    var listName: String?
    var list: TaskList?

    var tagList: [String] {
        TagFormatting.split(tags)
    }

    static func blank(listId: Int, sortOrder: Int = 0) -> TaskListItem {
        TaskListItem(
            id: 0,
            listId: listId,
            title: "",
            notes: "",
            tags: "",
            isCompleted: false,
            sortOrder: sortOrder,
            dueAt: nil,
            completedAt: nil,
            createdAt: nil,
            updatedAt: nil,
            archivedAt: nil,
            recurrenceKind: "None",
            recurrenceInterval: 1,
            recurrenceSourceItemId: nil,
            workspaceId: nil,
            workspaceName: nil,
            listName: nil,
            list: nil
        )
    }
}

enum AgendaScope: String, Codable, Sendable {
    case current
    case all
}

struct AgendaQuery: Sendable {
    var scope: AgendaScope
    var workspaceId: Int?
    var date: Date?
    var from: Date?
    var to: Date?
    var query: String?
    var priority: String?
    var includeArchived: Bool?
}

struct TodayAgenda: Codable, Hashable, Sendable {
    var dueToday: [KanbanTask]
    var overdue: [KanbanTask]
    var upcoming: [KanbanTask]
    var highPriority: [KanbanTask]
    var listItemsDueToday: [TaskListItem]
}

struct CalendarAgenda: Codable, Hashable, Sendable {
    var tasks: [KanbanTask]
}

struct MyPlateAgenda: Codable, Hashable, Sendable {
    var tasks: [KanbanTask]
    var boards: [Board]
}

struct TaskListItemSearchOptions: Sendable {
    var query: String? = nil
    var includeCompleted: Bool? = nil
    var includeArchived: Bool? = nil
    var from: Date? = nil
    var to: Date? = nil
}

struct ReorderListItemsRequest: Codable, Sendable {
    var orderedItemIds: [Int]
}

struct ConvertListItemToTaskRequest: Codable, Sendable {
    var boardId: Int
    var columnName: String?
}

struct ConvertTaskToListItemRequest: Codable, Sendable {
    var taskId: Int
}

struct MoveTaskRequest: Codable, Sendable {
    var category: String
    var beforeTaskId: Int?
    var afterTaskId: Int?
    var clientMoveId: String
    var collectionVersion: String? = nil
    var effectiveColumnId: Int? = nil
    var columnGroup: String? = nil
}

struct TaskOrder: Codable, Hashable, Sendable {
    var id: Int
    var category: String
    var positionKey: Int64
}

struct MoveTaskResult: Codable, Hashable, Sendable {
    var task: KanbanTask
    var affectedTasks: [TaskOrder]
    var clientMoveId: String
    var collectionVersion: String?
    var requiresColumnRefresh: Bool

    init(task: KanbanTask, affectedTasks: [TaskOrder], clientMoveId: String,
        collectionVersion: String? = nil, requiresColumnRefresh: Bool = false) {
        self.task = task
        self.affectedTasks = affectedTasks
        self.clientMoveId = clientMoveId
        self.collectionVersion = collectionVersion
        self.requiresColumnRefresh = requiresColumnRefresh
    }

    private enum CodingKeys: String, CodingKey {
        case task, affectedTasks, clientMoveId, collectionVersion, requiresColumnRefresh
    }

    init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        task = try values.decode(KanbanTask.self, forKey: .task)
        affectedTasks = try values.decode([TaskOrder].self, forKey: .affectedTasks)
        clientMoveId = try values.decode(String.self, forKey: .clientMoveId)
        collectionVersion = try values.decodeIfPresent(String.self, forKey: .collectionVersion)
        requiresColumnRefresh = try values.decodeIfPresent(Bool.self, forKey: .requiresColumnRefresh) ?? false
    }
}

struct KanbanAuthSession: Codable, Hashable, Sendable {
    var accessToken: String
    var accessTokenExpiresAt: Date
    var refreshToken: String
    var refreshTokenExpiresAt: Date
    var user: KanbanAuthUser
}

struct KanbanAuthUser: Codable, Hashable, Sendable {
    var id: Int
    var currentIdentityId: Int? = nil
    var displayName: String
    var email: String
    var billingEmail: String?
    var billingDisplayName: String?
    var billingEmailUpdatedAt: Date?
    var identities: [UserIdentity]

    nonisolated var signInEmail: String {
        email.trimmingCharacters(in: .whitespacesAndNewlines).nilIfEmpty
            ?? mostRecentVerifiedIdentityEmail
            ?? displayName
    }

    nonisolated var preferredEmail: String {
        signInEmail
    }

    nonisolated var billingContactEmail: String? {
        billingEmail?.trimmingCharacters(in: .whitespacesAndNewlines).nilIfEmpty
            ?? email.trimmingCharacters(in: .whitespacesAndNewlines).nilIfEmpty
    }

    nonisolated var hasLinkedAppleIdentity: Bool {
        identities.contains {
            $0.provider.trimmingCharacters(in: .whitespacesAndNewlines).caseInsensitiveCompare("apple") == .orderedSame
        }
    }

    private nonisolated var mostRecentVerifiedIdentityEmail: String? {
        let verified = identities.compactMap { identity -> (email: String, lastUsedAt: Date?)? in
            guard identity.emailVerified, let email = identity.email?.trimmingCharacters(in: .whitespacesAndNewlines).nilIfEmpty else {
                return nil
            }
            return (email, identity.lastUsedAt)
        }
        return verified
            .sorted { lhs, rhs in
                switch (lhs.lastUsedAt, rhs.lastUsedAt) {
                case let (left?, right?):
                    return left > right
                case (_?, nil):
                    return true
                case (nil, _?):
                    return false
                case (nil, nil):
                    return false
                }
            }
            .first?
            .email
    }
}

struct UserIdentity: Codable, Identifiable, Hashable, Sendable {
    var id: Int
    var provider: String
    var issuer: String
    var subject: String
    var tenantId: String?
    var email: String?
    var emailVerified: Bool
    var displayName: String?
    var createdAt: Date?
    var lastUsedAt: Date?

    var providerDisplayName: String {
        switch provider.lowercased() {
        case "apple":
            return "Apple"
        case "microsoft", "microsoftentra", "microsoft_entra":
            return "Microsoft"
        default:
            return provider.replacingOccurrences(of: "_", with: " ").capitalized
        }
    }

    var displayEmail: String {
        email?.trimmingCharacters(in: .whitespacesAndNewlines).nilIfEmpty
            ?? displayName?.trimmingCharacters(in: .whitespacesAndNewlines).nilIfEmpty
            ?? "No email shared"
    }
}

struct AccountDeletionSummary: Codable, Hashable, Sendable {
    var canDelete: Bool
    var confirmationText: String
    var linkedIdentityCount: Int
    var connectedMicrosoftTodoCount: Int
    var workspaceCount: Int
    var soleMemberWorkspaceCount: Int
    var sharedWorkspaceCount: Int
    var boardCount: Int
    var taskCount: Int
    var listCount: Int
    var billingProvider: String?
    var billingManagementMode: String?
    var billingSubscriptionStatus: String?
    var billingCanCancelSubscription: Bool
    var billingRequiresExternalSubscriptionManagement: Bool
    var externalSubscriptionManagementMessage: String?
    var deletedData: [String]
    var retainedData: [String]

    nonisolated var isAppleManagedActiveSubscription: Bool {
        guard hasActiveBillingSubscription else { return false }
        return Self.isAppleManagedValue(billingProvider) || Self.isAppleManagedValue(billingManagementMode)
    }

    nonisolated var isGooglePlayManagedActiveSubscription: Bool {
        guard hasActiveBillingSubscription else { return false }
        return Self.isGooglePlayManagedValue(billingProvider) || Self.isGooglePlayManagedValue(billingManagementMode)
    }

    nonisolated private var hasActiveBillingSubscription: Bool {
        guard let status = billingSubscriptionStatus?.trimmingCharacters(in: .whitespacesAndNewlines),
              !status.isEmpty else {
            return false
        }
        let normalized = status.lowercased()
        if normalized.contains("no active")
            || normalized.contains("not subscribed")
            || normalized.contains("inactive")
            || normalized.contains("expired")
            || normalized.contains("canceled")
            || normalized.contains("cancelled") {
            return false
        }
        return true
    }

    nonisolated private static func isAppleManagedValue(_ value: String?) -> Bool {
        guard let value = value?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(), !value.isEmpty else {
            return false
        }
        return value == "apple"
            || value == "ios"
            || value == "app_store"
            || value == "appstore"
            || value == "app store"
            || value.contains("apple")
            || value.contains("app_store")
            || value.contains("appstore")
            || value.contains("app store")
    }

    nonisolated private static func isGooglePlayManagedValue(_ value: String?) -> Bool {
        guard let value = value?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(), !value.isEmpty else {
            return false
        }
        return value == "google_play"
            || value == "googleplay"
            || value == "google play"
            || value == "play_store"
            || value == "play store"
    }
}

struct AccountDeletionRequest: Codable, Hashable, Sendable {
    var confirmation: String
    var appleAuthorizationCode: String?
    var appleAuthorizationCodeClient: String?
    var saveLocalFirst: Bool

    init(
        confirmation: String,
        appleAuthorizationCode: String? = nil,
        appleAuthorizationCodeClient: String? = nil,
        saveLocalFirst: Bool
    ) {
        self.confirmation = confirmation
        self.appleAuthorizationCode = appleAuthorizationCode
        self.appleAuthorizationCodeClient = appleAuthorizationCodeClient
            ?? (appleAuthorizationCode?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == false ? "ios" : nil)
        self.saveLocalFirst = saveLocalFirst
    }
}

struct AccountDeletionResult: Codable, Hashable, Sendable {
    var deleted: Bool
    var message: String?
    var billing: BillingAccountDeletionResult?
    var warnings: [String]
    var warningCodes: [String]? = nil

    nonisolated var completionNotice: String {
        let structuredWarningCodes = (warningCodes ?? []) + (billing?.warningCodes ?? [])
        let requiresManualAppleCleanup = structuredWarningCodes.contains { code in
            let normalized = code.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            return normalized == "apple_revoke_missing_authorization_code"
                || normalized == "apple_revoke_not_configured"
                || normalized == "apple_revoke_failed"
        }
        if requiresManualAppleCleanup {
            return "Account deleted, but Apple access could not be revoked automatically. "
                + "Remove Kanban Tasker manually from Sign in with Apple in your Apple Account settings."
        }

        let normalizedMessage = message?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        return normalizedMessage.isEmpty ? "Account deleted." : normalizedMessage
    }
}

struct BillingAccountDeletionResult: Codable, Hashable, Sendable {
    var productCode: String?
    var accountId: String?
    var deleted: Bool
    var contactAnonymized: Bool
    var canceledSubscriptions: [BillingCanceledSubscription]
    var warnings: [String]
    var warningCodes: [String]?
}

struct BillingCanceledSubscription: Codable, Hashable, Sendable {
    var provider: String?
    var providerSubscriptionId: String?
    var status: String?
}

struct ProviderAuthorizeURL: Codable, Hashable, Sendable {
    var authorizeUrl: String
}

struct IdentityReauthorizationGrant: Codable, Hashable, Sendable {
    var reauthorizationGrant: String
    var expiresAt: Date
    var verifiedIdentityId: Int
}

struct IdentityReauthorizationRequest: Codable, Hashable, Sendable {
    var accessToken: String
    var clientKind = "ios"
    var deviceName: String
}

struct IdentityUnlinkRequest: Codable, Hashable, Sendable {
    var reauthorizationGrant: String
    var clientKind = "ios"
    var deviceName: String
}

struct AuthSessionRequest: Codable, Hashable, Sendable {
    var clientKind = "ios"
    var deviceName: String
}

struct AppleNativeAuthRequest: Codable, Hashable, Sendable {
    var identityToken: String
    var authorizationCode: String?
    var nonce: String
    var clientKind = "ios"
    var deviceName: String
}

struct GoogleChallengeRequest: Codable, Hashable, Sendable {
    var purpose: String
    var clientKind = "ios"
    var deviceName: String
    var targetIdentityId: Int?
}

struct GoogleChallenge: Codable, Hashable, Sendable {
    var handle: String
    var nonce: String
    var purpose: String
    var expiresAt: Date
}

struct GoogleCredentialRequest: Codable, Hashable, Sendable {
    var challengeHandle: String
    var idToken: String? = nil
    var authorizationCode: String?
    var clientKind = "ios"
    var deviceName: String
}

struct IdentityLinkResponse: Codable, Hashable, Sendable {
    var user: KanbanAuthUser
    var result: String
}

struct AuthRefreshRequest: Codable, Hashable, Sendable {
    var refreshToken: String
    var clientKind = "ios"
    var deviceName: String
}

struct AuthLogoutRequest: Codable, Hashable, Sendable {
    var refreshToken: String
}

struct MicrosoftIdentityLinkRequest: Codable, Hashable, Sendable {
    var accessToken: String
}

struct ProviderConnectRequest: Codable, Hashable, Sendable {
    var returnUrl: String
    var clientKind = "ios"
}

struct BillingContactUpdateRequest: Codable, Hashable, Sendable {
    var email: String
}

struct MicrosoftTodoStatus: Codable, Hashable, Sendable {
    var isAvailable: Bool
    var requiresMicrosoftSignIn: Bool
    var isConnected: Bool?
    var accountName: String
    var message: String
    var code: String?
    var connectedAt: Date?
    var lastRefreshAt: Date?
}

struct MicrosoftTodoList: Codable, Identifiable, Hashable, Sendable {
    var id: Int?
    var accountName: String?
    var externalListId: String
    var displayName: String
    var isSelected: Bool?
    var lastRefreshedAt: Date?

    var stableId: String { externalListId }
}

struct MicrosoftTodoTask: Codable, Identifiable, Hashable, Sendable {
    var id: Int?
    var accountName: String?
    var externalListId: String
    var externalListName: String
    var externalTaskId: String
    var eTag: String?
    var title: String
    var body: String?
    var importance: String
    var status: String
    var categories: String?
    var createdAt: Date?
    var lastModifiedAt: Date?
    var startAt: Date?
    var dueAt: Date?
    var reminderAt: Date?
    var isReminderOn: Bool
    var checklistCount: Int
    var completedChecklistCount: Int
    var lastRefreshedAt: Date?

    var stableId: String { "\(externalListId):\(externalTaskId)" }
    var isCompleted: Bool { status.lowercased() == "completed" }
    var isImportant: Bool { importance.lowercased() == "high" }
}

struct MicrosoftTodoSyncSummary: Codable, Hashable, Sendable {
    var accountName: String
    var lastRefreshAt: Date?
    var cachedTaskCount: Int
}

struct MicrosoftTodoSnapshot: Codable, Hashable, Sendable {
    var accountName: String
    var lists: [MicrosoftTodoList]
    var tasks: [MicrosoftTodoTask]
    var summary: MicrosoftTodoSyncSummary
}

struct MicrosoftTodoAddOptions: Codable, Hashable, Sendable {
    var workspaceId: Int
    var boardId: Int
    var columnName: String
    var priority: String
    var mapImportantToHigh: Bool
    var preserveDates: Bool
}

struct MicrosoftTodoCompletionRequest: Codable, Hashable, Sendable {
    var isCompleted: Bool
}

struct MicrosoftTodoTaskReference: Codable, Hashable, Sendable {
    var listId: String
    var taskId: String
}

struct MicrosoftTodoBulkImportRequest: Codable, Hashable, Sendable {
    var tasks: [MicrosoftTodoTaskReference]
    var options: MicrosoftTodoAddOptions
}

struct MicrosoftTodoBulkImportResult: Codable, Hashable, Sendable {
    var succeeded: Int
    var failed: Int
    var messages: [String]
}

typealias MicrosoftTodoBulkResult = MicrosoftTodoBulkImportResult

struct AiChatMessage: Codable, Identifiable, Hashable, Sendable {
    var id = UUID()
    var role: Role
    var content: String
    var createdAt = Date()
    var actions: [AiConversationAction] = []
    var chargedCredits: Int?

    init(
        id: UUID = UUID(),
        role: Role,
        content: String,
        createdAt: Date = Date(),
        actions: [AiConversationAction] = [],
        chargedCredits: Int? = nil
    ) {
        self.id = id
        self.role = role
        self.content = content
        self.createdAt = createdAt
        self.actions = actions
        self.chargedCredits = chargedCredits
    }

    enum Role: String, Codable, Sendable {
        case user
        case assistant
        case system
    }

    enum CodingKeys: String, CodingKey {
        case role
        case content
    }
}

struct AiChatRequest: Codable, Sendable {
    var messages: [AiChatMessage]
    var workspaceId: String?
    var boardId: String?
    var allowDestructiveActions: Bool
}

struct AiPendingAction: Codable, Identifiable, Hashable, Sendable {
    var id = UUID()
    var name: String
    var description: String
    var arguments: JSONValue?

    enum CodingKeys: String, CodingKey {
        case name
        case description
        case arguments
    }
}

struct AiToolResult: Codable, Hashable, Sendable {
    var name: String
    var success: Bool
    var content: String
    var data: JSONValue?
}

struct AiChatResponse: Codable, Hashable, Sendable {
    var assistantMessage: String
    var pendingActions: [AiPendingAction]?
    var toolResults: [AiToolResult]?
}

nonisolated struct AiConversationSummary: Codable, Identifiable, Hashable, Sendable {
    var id: Int64
    var workspaceId: Int
    var boardId: Int?
    var title: String
    var createdAt: Date
    var updatedAt: Date
    var lastMessageAt: Date
}

struct AiConversationDetail: Codable, Identifiable, Hashable, Sendable {
    var id: Int64
    var workspaceId: Int
    var boardId: Int?
    var title: String
    var createdAt: Date
    var updatedAt: Date
    var lastMessageAt: Date
    var messages: [AiConversationMessage]

    var summary: AiConversationSummary {
        AiConversationSummary(
            id: id,
            workspaceId: workspaceId,
            boardId: boardId,
            title: title,
            createdAt: createdAt,
            updatedAt: updatedAt,
            lastMessageAt: lastMessageAt
        )
    }
}

nonisolated struct AiConversationMessage: Codable, Identifiable, Hashable, Sendable {
    var id: Int64
    var conversationId: Int64
    var role: AiChatMessage.Role
    var content: String
    var createdAt: Date
    var provider: String?
    var model: String?
    var inputTokens: Int?
    var outputTokens: Int?
    var totalTokens: Int?
    var estimatedCredits: Int?
    var chargedCredits: Int?
    var billingReservationId: String?
    var billingUsageEventId: String?
    var clientMessageId: String?
    var actions: [AiConversationAction]

    enum CodingKeys: String, CodingKey {
        case id
        case conversationId
        case role
        case content
        case createdAt
        case provider
        case model
        case inputTokens
        case outputTokens
        case totalTokens
        case estimatedCredits
        case chargedCredits
        case billingReservationId
        case billingUsageEventId
        case clientMessageId
        case actions
    }

    init(
        id: Int64,
        conversationId: Int64,
        role: AiChatMessage.Role,
        content: String,
        createdAt: Date,
        provider: String? = nil,
        model: String? = nil,
        inputTokens: Int? = nil,
        outputTokens: Int? = nil,
        totalTokens: Int? = nil,
        estimatedCredits: Int? = nil,
        chargedCredits: Int? = nil,
        billingReservationId: String? = nil,
        billingUsageEventId: String? = nil,
        clientMessageId: String? = nil,
        actions: [AiConversationAction] = []
    ) {
        self.id = id
        self.conversationId = conversationId
        self.role = role
        self.content = content
        self.createdAt = createdAt
        self.provider = provider
        self.model = model
        self.inputTokens = inputTokens
        self.outputTokens = outputTokens
        self.totalTokens = totalTokens
        self.estimatedCredits = estimatedCredits
        self.chargedCredits = chargedCredits
        self.billingReservationId = billingReservationId
        self.billingUsageEventId = billingUsageEventId
        self.clientMessageId = clientMessageId
        self.actions = actions
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        id = try container.decode(Int64.self, forKey: .id)
        conversationId = try container.decode(Int64.self, forKey: .conversationId)
        role = try container.decode(AiChatMessage.Role.self, forKey: .role)
        content = try container.decode(String.self, forKey: .content)
        createdAt = try container.decode(Date.self, forKey: .createdAt)
        provider = try container.decodeIfPresent(String.self, forKey: .provider)
        model = try container.decodeIfPresent(String.self, forKey: .model)
        inputTokens = try container.decodeIfPresent(Int.self, forKey: .inputTokens)
        outputTokens = try container.decodeIfPresent(Int.self, forKey: .outputTokens)
        totalTokens = try container.decodeIfPresent(Int.self, forKey: .totalTokens)
        estimatedCredits = try container.decodeIfPresent(Int.self, forKey: .estimatedCredits)
        chargedCredits = try container.decodeIfPresent(Int.self, forKey: .chargedCredits)
        billingReservationId = try container.decodeIfPresent(String.self, forKey: .billingReservationId)
        billingUsageEventId = try container.decodeIfPresent(String.self, forKey: .billingUsageEventId)
        clientMessageId = try container.decodeIfPresent(String.self, forKey: .clientMessageId)
        actions = try container.decodeIfPresent([AiConversationAction].self, forKey: .actions) ?? []
    }
}

nonisolated struct AiConversationAction: Codable, Identifiable, Hashable, Sendable {
    var id: Int64
    var conversationMessageId: Int64
    var name: String
    var description: String
    var arguments: JSONValue?
    var status: String
    var resultContent: String?
    var success: Bool?
    var isAutoApplied: Bool
    var createdAt: Date
    var appliedAt: Date?
}

struct CreateAiConversationRequest: Codable, Hashable, Sendable {
    var boardId: Int?
    var title: String?
}

nonisolated struct AiConversationContextMessage: Codable, Hashable, Sendable {
    var role: AiChatMessage.Role
    var content: String
}

struct SendAiConversationMessageRequest: Codable, Hashable, Sendable {
    var content: String
    var clientMessageId: String
    var boardId: Int?
    var contextMessages: [AiConversationContextMessage]
}

struct SendAiConversationMessageResponse: Codable, Hashable, Sendable {
    var conversation: AiConversationDetail
    var userMessage: AiConversationMessage
    var assistantMessage: AiConversationMessage
}

struct ExecuteAiConversationActionResponse: Codable, Hashable, Sendable {
    var action: AiConversationAction
    var result: AiConversationActionResult?
}

struct AiConversationActionResult: Codable, Hashable, Sendable {
    var success: Bool
    var content: String?
    var data: JSONValue?
}

nonisolated enum JSONValue: Codable, Hashable, Sendable {
    case string(String)
    case number(Double)
    case bool(Bool)
    case object([String: JSONValue])
    case array([JSONValue])
    case null

    init(from decoder: Decoder) throws {
        let container = try decoder.singleValueContainer()
        if container.decodeNil() {
            self = .null
        } else if let value = try? container.decode(Bool.self) {
            self = .bool(value)
        } else if let value = try? container.decode(Double.self) {
            self = .number(value)
        } else if let value = try? container.decode(String.self) {
            self = .string(value)
        } else if let value = try? container.decode([String: JSONValue].self) {
            self = .object(value)
        } else {
            self = .array(try container.decode([JSONValue].self))
        }
    }

    func encode(to encoder: Encoder) throws {
        var container = encoder.singleValueContainer()
        switch self {
        case .string(let value): try container.encode(value)
        case .number(let value): try container.encode(value)
        case .bool(let value): try container.encode(value)
        case .object(let value): try container.encode(value)
        case .array(let value): try container.encode(value)
        case .null: try container.encodeNil()
        }
    }
}

extension UTType {
    #if BOARDS_COMMUNITY
    // The independent project generator replaces the bundle prefix here and in Info.plist.
    nonisolated static let kanbanTask = UTType(exportedAs: "org.example.boards.community.task")
    nonisolated static let kanbanTaskDragPayload = UTType(exportedAs: "org.example.boards.community.task-drag")
    #else
    nonisolated static let kanbanTask = UTType(exportedAs: "johnsontech.KanbanTasker.task")
    nonisolated static let kanbanTaskDragPayload = UTType(exportedAs: "johnsontech.KanbanTasker.task-drag")
    #endif
}

private extension String {
    nonisolated var nilIfEmpty: String? {
        isEmpty ? nil : self
    }
}
