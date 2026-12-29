import Foundation

nonisolated struct CalendarDayCount: Decodable, Sendable {
    let date: String
    let totalCount: Int
}

nonisolated struct CalendarDaysSummary: Decodable, Sendable {
    let days: [CalendarDayCount]
    let collectionVersion: String

    func count(on date: String) -> Int { days.first { $0.date == date }?.totalCount ?? 0 }
}

nonisolated struct CalendarPageQuery: Sendable {
    let scope: AgendaScope
    let workspaceID: Int?
    let fromDate: String
    let toDate: String
    let timeZoneID: String
    var collectionVersion: String? = nil

    // The day basis and zone determine membership before the server counts or pages.
    // Never reuse a summary, window or continuation across different projections.
    private static let dayBasis = "CivilDueDate"
    var projectionIdentity: String { "\(scope.rawValue):\(workspaceID ?? 0):\(timeZoneID):\(Self.dayBasis)" }
    var identity: String { "\(projectionIdentity):\(fromDate):\(toDate)" }

    // Match the server's .NET String.Length limit. Versions are opaque:
    // reject blank values without normalizing any accepted token.
    static func isValidVersion(_ value: String) -> Bool {
        value.utf16.count <= 256 && !value.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    func parameters() throws -> [URLQueryItem] {
        let formatter = Self.dayFormatter(timeZone: TimeZone(secondsFromGMT: 0)!)
        guard scope != .current || (workspaceID ?? 0) > 0,
              Self.isDayKey(fromDate), Self.isDayKey(toDate),
              let from = formatter.date(from: fromDate), let to = formatter.date(from: toDate),
              formatter.string(from: from) == fromDate, formatter.string(from: to) == toDate,
              to > from, to.timeIntervalSince(from) <= 366 * 86_400,
              collectionVersion.map(Self.isValidVersion) ?? true,
              TimeZone(identifier: timeZoneID) != nil else {
            throw APIError.requestFailed(400, "This calendar selection is unavailable.")
        }
        var result = [URLQueryItem(name: "scope", value: scope.rawValue),
                      URLQueryItem(name: "fromDate", value: fromDate), URLQueryItem(name: "toDate", value: toDate),
                      URLQueryItem(name: "timeZoneId", value: timeZoneID),
                      URLQueryItem(name: "sort", value: "raw-due-priority"),
                      URLQueryItem(name: "dayBasis", value: Self.dayBasis)]
        if scope == .current, let workspaceID {
            result.append(URLQueryItem(name: "workspaceId", value: String(workspaceID)))
        }
        if let collectionVersion { result.append(URLQueryItem(name: "collectionVersion", value: collectionVersion)) }
        return result
    }

    static func isDayKey(_ value: String) -> Bool {
        let formatter = dayFormatter(timeZone: TimeZone(secondsFromGMT: 0)!)
        guard value.count == 10, let year = Int(value.prefix(4)), (2...9997).contains(year),
              let date = formatter.date(from: value) else { return false }
        return formatter.string(from: date) == value
    }

    static func dayKey(_ date: Date, timeZone: TimeZone = .current) -> String {
        dayFormatter(timeZone: timeZone).string(from: date)
    }

    private static func dayFormatter(timeZone: TimeZone) -> DateFormatter {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.calendar = Calendar(identifier: .gregorian)
        formatter.timeZone = timeZone
        formatter.dateFormat = "yyyy-MM-dd"
        formatter.isLenient = false
        return formatter
    }
}

protocol CalendarPagingAPIProviding: Sendable {
    func getCalendarDaysSummary(_ query: CalendarPageQuery) async throws -> CalendarDaysSummary
    func getCalendarDayTaskPage(_ query: CalendarPageQuery, date: String,
                                page: BoardPageRequest) async throws -> CollectionPageResponse<KanbanTask>
}

extension CalendarPagingAPIProviding {
    func getCalendarDaysSummary(_ query: CalendarPageQuery) async throws -> CalendarDaysSummary {
        throw APIError.requestFailed(501, "Bounded Calendar is not supported by this API client.")
    }

    func getCalendarDayTaskPage(_ query: CalendarPageQuery, date: String,
                                page: BoardPageRequest) async throws -> CollectionPageResponse<KanbanTask> {
        throw APIError.requestFailed(501, "Reversible Calendar is not supported by this API client.")
    }
}
