import Foundation

// Compiled into the app, watch and both widgets. A broken private include must
// fail the build instead of silently changing the installation or the StoreKit path.
#if KT_REQUIRE_INDEPENDENT && !BOARDS_COMMUNITY && !(DEBUG && KT_MOCK_STORE)
#error("The independent build requires its installation profile. Check your local xcconfig files.")
#endif
#if KT_REQUIRE_MANAGED && (!KT_NATIVE_MANAGED || BOARDS_COMMUNITY)
#error("The requested Apple installation profile is missing or incomplete. Check Profile.local.xcconfig.")
#endif
#if KT_NATIVE_MANAGED && (!KT_REQUIRE_MANAGED || BOARDS_COMMUNITY)
#error("Conflicting Apple installation profiles. Use a separate checkout for each installation.")
#endif

// The app, watch and their widget extensions must generate and accept the
// same installation's links, even when both editions are installed.
nonisolated enum WidgetLinkScheme {
    #if BOARDS_COMMUNITY
    static let app = "boards-apple"
    #else
    static let app = "kanbantasker"
    #endif
    static let watch = app + "-watch"
    static let today = URL(string: "\(app)://widget/today")!
}

enum WidgetAgendaSnapshotState: String, Codable, Equatable, Sendable {
    case ready
    case empty
    case checking
    case signedOut
    case locked
    case unavailable
}

struct WidgetAgendaSnapshot: Codable, Equatable, Sendable {
    #if KT_NATIVE_MANAGED
    static let appGroupIdentifier = (Bundle.main.object(forInfoDictionaryKey: "KTAppGroup") as? String) ?? ""
    #else
    static let appGroupIdentifier = "group.org.example.boards.community"
    #endif
    static let fileName = "today-agenda.json"

    var generatedAt: Date
    var state: WidgetAgendaSnapshotState
    var scopeLabel: String
    var selectedWorkspaceName: String?
    var message: String?
    var tasks: [WidgetTaskSnapshot]
    var totalTaskCount: Int? = nil
    var isServerOrdered: Bool? = nil

    var fullTaskCount: Int {
        max(totalTaskCount ?? tasks.count, tasks.count)
    }

    var orderedTaskRows: [WidgetTaskSnapshot] {
        isServerOrdered == true ? tasks : WidgetAgendaSnapshotStore.orderedTasks(tasks)
    }

    static var signedOut: WidgetAgendaSnapshot {
        WidgetAgendaSnapshot(
            generatedAt: Date(),
            state: .signedOut,
            scopeLabel: "Kanban Tasker",
            selectedWorkspaceName: nil,
            message: "Open Kanban Tasker to sign in.",
            tasks: []
        )
    }

    static func locked(message: String) -> WidgetAgendaSnapshot {
        WidgetAgendaSnapshot(
            generatedAt: Date(),
            state: .locked,
            scopeLabel: "Workspace access",
            selectedWorkspaceName: nil,
            message: message,
            tasks: []
        )
    }

    static func unavailable(message: String = "Open Kanban Tasker to refresh your agenda.") -> WidgetAgendaSnapshot {
        WidgetAgendaSnapshot(
            generatedAt: Date(),
            state: .unavailable,
            scopeLabel: "Today Agenda",
            selectedWorkspaceName: nil,
            message: message,
            tasks: []
        )
    }

    static func checking(message: String = "Workspace access is still being checked.") -> WidgetAgendaSnapshot {
        WidgetAgendaSnapshot(
            generatedAt: Date(),
            state: .checking,
            scopeLabel: "Workspace access",
            selectedWorkspaceName: nil,
            message: message,
            tasks: []
        )
    }
}

struct WidgetTaskSnapshot: Codable, Equatable, Identifiable, Sendable {
    var id: Int
    var workspaceId: Int?
    var workspaceName: String?
    var title: String
    var boardName: String?
    var columnName: String?
    var priority: String?
    var dueAt: Date?
    var startAt: Date?
    var endAt: Date?
    var checklistCount: Int?
    var completedChecklistCount: Int?
    var tags: [String]
    var taskDescription: String? = nil
    var checklistItems: [WidgetChecklistItemSnapshot]? = nil

    var displayDate: Date? {
        startAt ?? dueAt
    }

    var deepLinkURL: URL? {
        var components = URLComponents()
        components.scheme = WidgetLinkScheme.app
        components.host = "widget"
        components.path = "/task/\(id)"
        if let workspaceId {
            components.queryItems = [URLQueryItem(name: "workspaceId", value: "\(workspaceId)")]
        }
        return components.url
    }
}

nonisolated struct WidgetChecklistItemSnapshot: Codable, Equatable, Identifiable, Sendable {
    var id: Int
    var title: String
    var isComplete: Bool
    var position: Int
}

enum WidgetAgendaSnapshotStore {
    static func containerURL(fileManager: FileManager = .default) -> URL? {
        fileManager
            .containerURL(forSecurityApplicationGroupIdentifier: WidgetAgendaSnapshot.appGroupIdentifier)?
            .appendingPathComponent(WidgetAgendaSnapshot.fileName, isDirectory: false)
    }

    static func read(fileManager: FileManager = .default) throws -> WidgetAgendaSnapshot? {
        guard let url = containerURL(fileManager: fileManager), fileManager.fileExists(atPath: url.path) else {
            return nil
        }
        let data = try Data(contentsOf: url)
        return try decoder.decode(WidgetAgendaSnapshot.self, from: data)
    }

    static func write(_ snapshot: WidgetAgendaSnapshot, fileManager: FileManager = .default) throws {
        guard let url = containerURL(fileManager: fileManager) else {
            throw WidgetAgendaSnapshotStoreError.appGroupUnavailable
        }
        let data = try encoder.encode(snapshot)
        #if os(iOS) || os(watchOS)
        try data.write(to: url, options: [.atomic, .completeFileProtectionUnlessOpen])
        #else
        try data.write(to: url, options: [.atomic])
        #endif
    }

    static func orderedTasks(_ tasks: [WidgetTaskSnapshot], now: Date = Date(), calendar: Calendar = .current) -> [WidgetTaskSnapshot] {
        tasks.sorted { left, right in
            let leftDate = left.displayDate ?? .distantFuture
            let rightDate = right.displayDate ?? .distantFuture
            let leftRank = groupRank(for: leftDate, now: now, calendar: calendar)
            let rightRank = groupRank(for: rightDate, now: now, calendar: calendar)
            if leftRank != rightRank {
                return leftRank < rightRank
            }
            if leftDate != rightDate {
                return leftDate < rightDate
            }
            let leftPriority = priorityRank(left.priority)
            let rightPriority = priorityRank(right.priority)
            if leftPriority != rightPriority {
                return leftPriority < rightPriority
            }
            if left.title.localizedCaseInsensitiveCompare(right.title) != .orderedSame {
                return left.title.localizedCaseInsensitiveCompare(right.title) == .orderedAscending
            }
            return left.id < right.id
        }
    }

    private static let encoder: JSONEncoder = {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        return encoder
    }()

    private static let decoder: JSONDecoder = {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return decoder
    }()

    private static func groupRank(for date: Date, now: Date, calendar: Calendar) -> Int {
        if date < now {
            return 0
        }
        if calendar.isDate(date, inSameDayAs: now) {
            return 1
        }
        return 2
    }

    private static func priorityRank(_ priority: String?) -> Int {
        switch priority?.lowercased() {
        case "high": return 0
        case "medium": return 1
        case "low": return 2
        default: return 3
        }
    }
}

enum WidgetAgendaSnapshotStoreError: LocalizedError {
    case appGroupUnavailable

    var errorDescription: String? {
        switch self {
        case .appGroupUnavailable:
            return "The Kanban Tasker app group is unavailable."
        }
    }
}
