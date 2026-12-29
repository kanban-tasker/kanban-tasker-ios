import Foundation

struct WatchAgendaEnvelope: Codable, Equatable, Sendable {
    static let currentSchemaVersion = 1
    static let maximumTaskCount = 20

    var schemaVersion: Int
    var phoneInstallationID: UUID
    var revision: UInt64
    var transferredAt: Date
    var totalTaskCount: Int
    var snapshot: WidgetAgendaSnapshot

    init(
        schemaVersion: Int = currentSchemaVersion,
        phoneInstallationID: UUID,
        revision: UInt64,
        transferredAt: Date = Date(),
        totalTaskCount: Int,
        snapshot: WidgetAgendaSnapshot
    ) {
        self.schemaVersion = schemaVersion
        self.phoneInstallationID = phoneInstallationID
        self.revision = revision
        self.transferredAt = transferredAt
        self.totalTaskCount = max(totalTaskCount, 0)
        self.snapshot = snapshot
    }

    var isSupported: Bool {
        schemaVersion == Self.currentSchemaVersion
    }

    static func bounded(
        snapshot: WidgetAgendaSnapshot,
        phoneInstallationID: UUID,
        revision: UInt64,
        transferredAt: Date = Date()
    ) -> WatchAgendaEnvelope {
        let ordered = snapshot.orderedTaskRows
        var boundedSnapshot = snapshot
        boundedSnapshot.tasks = Array(ordered.prefix(maximumTaskCount))
        return WatchAgendaEnvelope(
            phoneInstallationID: phoneInstallationID,
            revision: revision,
            transferredAt: transferredAt,
            totalTaskCount: snapshot.fullTaskCount,
            snapshot: boundedSnapshot
        )
    }
}

enum WatchAgendaEnvelopeCodec {
    nonisolated static let applicationContextKey = "watchAgendaEnvelope"
    nonisolated static let refreshRequestKey = "watchAgendaRefresh"
    nonisolated static let refreshAcceptedKey = "accepted"

    static func encode(_ envelope: WatchAgendaEnvelope) throws -> Data {
        try encoder.encode(envelope)
    }

    static func decode(_ data: Data) throws -> WatchAgendaEnvelope {
        try decoder.decode(WatchAgendaEnvelope.self, from: data)
    }

    static func applicationContext(for envelope: WatchAgendaEnvelope) throws -> [String: Any] {
        [applicationContextKey: try encode(envelope)]
    }

    static func envelope(from applicationContext: [String: Any]) throws -> WatchAgendaEnvelope? {
        guard let data = applicationContext[applicationContextKey] as? Data else {
            return nil
        }
        return try decode(data)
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
}

enum WatchAgendaEnvelopeAcceptance: Equatable, Sendable {
    case accepted
    case duplicate
    case stale
    case unsupported

    static func evaluate(
        incoming: WatchAgendaEnvelope,
        current: WatchAgendaEnvelope?
    ) -> WatchAgendaEnvelopeAcceptance {
        guard incoming.isSupported else {
            return .unsupported
        }
        guard let current else {
            return .accepted
        }
        guard incoming.phoneInstallationID == current.phoneInstallationID else {
            return .accepted
        }
        if incoming.revision == current.revision {
            return .duplicate
        }
        return incoming.revision > current.revision ? .accepted : .stale
    }
}

enum WatchAgendaEnvelopeStore {
    static let fileName = "watch-agenda.json"

    static func containerURL(fileManager: FileManager = .default) -> URL? {
        fileManager
            .containerURL(forSecurityApplicationGroupIdentifier: WidgetAgendaSnapshot.appGroupIdentifier)?
            .appendingPathComponent(fileName, isDirectory: false)
    }

    static func read(fileManager: FileManager = .default) throws -> WatchAgendaEnvelope? {
        guard let url = containerURL(fileManager: fileManager), fileManager.fileExists(atPath: url.path) else {
            return nil
        }
        return try WatchAgendaEnvelopeCodec.decode(Data(contentsOf: url))
    }

    static func write(_ envelope: WatchAgendaEnvelope, fileManager: FileManager = .default) throws {
        guard let url = containerURL(fileManager: fileManager) else {
            throw WidgetAgendaSnapshotStoreError.appGroupUnavailable
        }
        let data = try WatchAgendaEnvelopeCodec.encode(envelope)
        #if os(iOS) || os(watchOS)
        try data.write(to: url, options: [.atomic, .completeFileProtectionUnlessOpen])
        #else
        try data.write(to: url, options: [.atomic])
        #endif
    }
}

enum WatchAgendaTaskSection: Int, CaseIterable, Sendable {
    case overdue
    case today
    case upcoming

    var title: String {
        switch self {
        case .overdue: "Overdue"
        case .today: "Today"
        case .upcoming: "Upcoming"
        }
    }
}

enum WatchAgendaTaskGrouping {
    static func section(
        for task: WidgetTaskSnapshot,
        now: Date = Date(),
        calendar: Calendar = .current
    ) -> WatchAgendaTaskSection {
        guard let date = task.displayDate else {
            return .upcoming
        }
        if date < now, !calendar.isDate(date, inSameDayAs: now) {
            return .overdue
        }
        if calendar.isDate(date, inSameDayAs: now) {
            return .today
        }
        return .upcoming
    }

    static func grouped(
        _ tasks: [WidgetTaskSnapshot],
        now: Date = Date(),
        calendar: Calendar = .current,
        preservingOrder: Bool = false
    ) -> [WatchAgendaTaskSection: [WidgetTaskSnapshot]] {
        let ordered = preservingOrder ? tasks : WidgetAgendaSnapshotStore.orderedTasks(tasks, now: now, calendar: calendar)
        return Dictionary(grouping: ordered) {
            section(for: $0, now: now, calendar: calendar)
        }
    }
}

enum WatchAgendaRoute: Equatable, Sendable {
    case agenda
    case task(Int)

    static func parse(_ url: URL) -> WatchAgendaRoute? {
        guard url.scheme == WidgetLinkScheme.watch else { return nil }
        if url.host == "agenda" {
            return .agenda
        }
        guard url.host == "task",
              let id = Int(url.pathComponents.dropFirst().first ?? "")
        else {
            return nil
        }
        return .task(id)
    }

    var url: URL {
        switch self {
        case .agenda:
            URL(string: "\(WidgetLinkScheme.watch)://agenda")!
        case .task(let id):
            URL(string: "\(WidgetLinkScheme.watch)://task/\(id)")!
        }
    }
}
