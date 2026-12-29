import Foundation

nonisolated enum SchedulerMode: String, CaseIterable, Identifiable, Sendable {
    case day = "Day", week = "Week", month = "Month"
    var id: String { rawValue }
    var component: Calendar.Component {
        switch self { case .day: .day; case .week: .weekOfYear; case .month: .month }
    }
}

/// A real visible interval with named-zone rules and explicit boundary instants.
nonisolated struct SchedulerPageQuery: Sendable {
    let scope: AgendaScope
    let workspaceID: Int?
    let from: Date
    let to: Date
    let timeZoneID: String
    let mode: SchedulerMode

    init(scope: AgendaScope, workspaceID: Int?, selectedDate: Date, mode: SchedulerMode,
         calendar: Calendar = .current) throws {
        guard let interval = calendar.dateInterval(of: mode.component, for: selectedDate),
              scope != .current || (workspaceID ?? 0) > 0 else {
            throw APIError.requestFailed(400, "This schedule selection is unavailable.")
        }
        self.scope = scope; self.workspaceID = scope == .current ? workspaceID : nil
        from = interval.start; to = interval.end; timeZoneID = calendar.timeZone.identifier; self.mode = mode
    }

    var identity: String { "\(scope.rawValue):\(workspaceID ?? 0):\(from.timeIntervalSince1970):\(to.timeIntervalSince1970):\(timeZoneID):\(mode.rawValue)" }
    var fromDate: String { CalendarPageQuery.dayKey(from, timeZone: TimeZone(identifier: timeZoneID)!) }
    var toDate: String { CalendarPageQuery.dayKey(to, timeZone: TimeZone(identifier: timeZoneID)!) }

    func parameters() -> [URLQueryItem] {
        let formatter = ISO8601DateFormatter()
        formatter.timeZone = TimeZone(identifier: timeZoneID)
        var result = [URLQueryItem(name: "scope", value: scope.rawValue),
            URLQueryItem(name: "timeZoneId", value: timeZoneID),
            URLQueryItem(name: "from", value: formatter.string(from: from)),
            URLQueryItem(name: "to", value: formatter.string(from: to)),
            URLQueryItem(name: "displayMode", value: "All"),
            URLQueryItem(name: "includeArchived", value: "false"),
            URLQueryItem(name: "excludeCompleted", value: "false")]
        if let workspaceID { result.append(URLQueryItem(name: "workspaceId", value: String(workspaceID))) }
        return result
    }
}

/// `id` is the projection-local seek ordinal. Legacy opaque strings may collide after recurrence clipping.
nonisolated struct SchedulerOccurrence: Decodable, Identifiable, Sendable {
    var tags: String? = nil
    var tagDisplay: [TagDisplay]? = nil
    let occurrenceID: String
    let projectionOrdinal: Int
    let sourceType: String
    let taskId: Int
    let boardId: Int
    let workspaceId: Int
    let title: String
    let workspaceName: String
    let boardName: String
    let columnName: String
    let priority: String
    let colorKey: String
    let kind: String
    let startsAt: Date
    let endsAt: Date
    let taskStartAt: Date?
    let taskDueAt: Date?
    let taskEndAt: Date?
    let isAllDay: Bool
    let isCompleted: Bool
    let isArchived: Bool
    let isRecurring: Bool
    let recurrenceKind: String
    let recurrenceInterval: Int
    var id: Int { projectionOrdinal }
    var contextText: String { "\(workspaceName) - \(boardName) - \(columnName)" }
    var effectivePriority: Priority { Priority.normalized(colorKey) }

    enum CodingKeys: String, CodingKey {
        case occurrenceID = "id"
        case tags, tagDisplay
        case projectionOrdinal, sourceType, taskId, boardId, workspaceId, title, workspaceName, boardName, columnName
        case priority, colorKey, kind, startsAt, endsAt, taskStartAt, taskDueAt, taskEndAt
        case isAllDay, isCompleted, isArchived, isRecurring, recurrenceKind, recurrenceInterval
    }
}

nonisolated struct SchedulerOccurrencePage: Decodable, Sendable {
    let items: [SchedulerOccurrence]
    let nextCursor: String?
    let collectionVersion: String
    let totalCount: Int?
    let isAnchoredWindow: Bool?
    let projectionId: UUID
    var tagDisplay: [TagDisplay]? = nil

    private enum CodingKeys: String, CodingKey {
        case items, nextCursor, collectionVersion, totalCount, isAnchoredWindow, projectionId, tagDisplay
    }

    init(items: [SchedulerOccurrence], nextCursor: String?, collectionVersion: String, totalCount: Int?,
         isAnchoredWindow: Bool?, projectionId: UUID, tagDisplay: [TagDisplay]? = nil) {
        self.items = items
        self.nextCursor = nextCursor
        self.collectionVersion = collectionVersion
        self.totalCount = totalCount
        self.isAnchoredWindow = isAnchoredWindow
        self.projectionId = projectionId
        self.tagDisplay = tagDisplay
    }

    init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        tagDisplay = try container.decodeIfPresent([TagDisplay].self, forKey: .tagDisplay)
        items = try TagDisplayHydration.items(container.decode([SchedulerOccurrence].self, forKey: .items), display: tagDisplay)
        nextCursor = try container.decodeIfPresent(String.self, forKey: .nextCursor)
        collectionVersion = try container.decode(String.self, forKey: .collectionVersion)
        totalCount = try container.decodeIfPresent(Int.self, forKey: .totalCount)
        isAnchoredWindow = try container.decodeIfPresent(Bool.self, forKey: .isAnchoredWindow)
        projectionId = try container.decode(UUID.self, forKey: .projectionId)
    }

    var windowPage: CollectionPageResponse<SchedulerOccurrence> {
        CollectionPageResponse(items: items, nextCursor: nextCursor, collectionVersion: collectionVersion,
                               totalCount: totalCount, isAnchoredWindow: isAnchoredWindow, tagDisplay: tagDisplay)
    }
}

nonisolated struct SchedulerPreparation: Decodable, Sendable {
    let projectionId: UUID
    let status: String
    let processedTaskCount: Int
    let occurrenceCount: Int
    let expiresAt: Date
    var retryAfter: TimeInterval? = nil
}

nonisolated enum SchedulerPageRead: Decodable, Sendable {
    case ready(SchedulerOccurrencePage)
    case preparing(SchedulerPreparation, retryAfter: TimeInterval)
    init(from decoder: any Decoder) throws {
        self = .ready(try SchedulerOccurrencePage(from: decoder))
    }
}

nonisolated struct SchedulerDaysSummary: Decodable, Sendable {
    struct Day: Decodable, Sendable { let date: String; let totalCount: Int }
    let projectionId: UUID
    let collectionVersion: String
    let days: [Day]
    func count(on date: String) -> Int { days.first(where: { $0.date == date })?.totalCount ?? 0 }
}

protocol SchedulerPagingAPIProviding {
    func getSchedulePage(_ query: SchedulerPageQuery, page: BoardPageRequest,
                         projectionID: UUID?, collectionVersion: String?) async throws -> SchedulerPageRead
    func getScheduleProjectionStatus(_ projectionID: UUID) async throws -> SchedulerPreparation
    func getScheduleDays(_ query: SchedulerPageQuery, projectionID: UUID) async throws -> SchedulerDaysSummary
    func getScheduleTask(_ taskID: Int, workspaceID: Int) async throws -> KanbanTask
}

extension SchedulerPagingAPIProviding {
    func getScheduleTask(_ taskID: Int, workspaceID: Int) async throws -> KanbanTask {
        throw APIError.requestFailed(501, "The scheduled task detail is unavailable on this API client.")
    }
}

extension KanbanAPIProviding {
    func getSchedulePage(_ query: SchedulerPageQuery, page: BoardPageRequest,
                         projectionID: UUID?, collectionVersion: String?) async throws -> SchedulerPageRead {
        throw APIError.requestFailed(501, "Bounded scheduling is unavailable on this API client.")
    }
    func getScheduleProjectionStatus(_ projectionID: UUID) async throws -> SchedulerPreparation {
        throw APIError.requestFailed(501, "Schedule preparation is unavailable on this API client.")
    }
    func getScheduleDays(_ query: SchedulerPageQuery, projectionID: UUID) async throws -> SchedulerDaysSummary {
        throw APIError.requestFailed(501, "Schedule counts are unavailable on this API client.")
    }
}
