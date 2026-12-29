import Foundation

nonisolated enum HomeTaskSection: String, CaseIterable, Sendable {
    case dueToday = "today-due"
    case attention = "today-attention"
    case upcoming = "today-upcoming"
    case highPriority = "today-high"
}

nonisolated struct HomePageQuery: Sendable {
    var scope: AgendaScope
    var workspaceID: Int?
    var asOf: Date
    var timeZoneID: String
    var collectionVersion: String? = nil
    var includeHomeBootstrap = false

    var identity: String {
        "\(scope.rawValue):\(scope == .current ? workspaceID ?? 0 : 0):\(asOf.timeIntervalSince1970):\(timeZoneID)"
    }

    func parameters(requiresVersion: Bool = false, includesTodayMode: Bool = true) throws -> [URLQueryItem] {
        guard scope != .current || (workspaceID ?? 0) > 0,
              asOf.timeIntervalSince1970.isFinite, TimeZone(identifier: timeZoneID) != nil,
              !requiresVersion || collectionVersion?.isEmpty == false,
              collectionVersion.map({ !$0.isEmpty && $0.count <= 4096 }) ?? true else {
            throw APIError.requestFailed(400, "This selection is unavailable.")
        }
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        formatter.timeZone = TimeZone(secondsFromGMT: 0)
        var result = [URLQueryItem(name: "scope", value: scope.rawValue),
                      URLQueryItem(name: "asOf", value: formatter.string(from: asOf)),
                      URLQueryItem(name: "timeZoneId", value: timeZoneID)]
        if includesTodayMode { result.append(URLQueryItem(name: "todayMode", value: "Home")) }
        if scope == .current, let workspaceID {
            result.append(URLQueryItem(name: "workspaceId", value: String(workspaceID)))
        }
        if let collectionVersion { result.append(URLQueryItem(name: "collectionVersion", value: collectionVersion)) }
        return result
    }
}

nonisolated struct HomeAgendaCounts: Decodable, Sendable, Equatable {
    let dueTodayCount: Int
    let attentionCount: Int
    let upcomingCount: Int
    let highPriorityCount: Int
    let listItemsDueTodayCount: Int
    let distinctTaskUnionCount: Int
    let allFocusCount: Int

    func count(for section: HomeTaskSection) -> Int {
        switch section {
        case .dueToday: dueTodayCount
        case .attention: attentionCount
        case .upcoming: upcomingCount
        case .highPriority: highPriorityCount
        }
    }

    var isValid: Bool {
        let counts = HomeTaskSection.allCases.map { count(for: $0) }
        guard (counts + [listItemsDueTodayCount, distinctTaskUnionCount, allFocusCount]).allSatisfy({ $0 >= 0 }),
              counts.allSatisfy({ $0 <= distinctTaskUnionCount }) else { return false }
        let combined = distinctTaskUnionCount.addingReportingOverflow(listItemsDueTodayCount)
        let maximumUnion = counts.reduce((sum: 0, overflow: false)) { partial, count in
            let result = partial.sum.addingReportingOverflow(count)
            return (result.partialValue, partial.overflow || result.overflow)
        }
        return !combined.overflow && allFocusCount == combined.partialValue
            && (maximumUnion.overflow || distinctTaskUnionCount <= maximumUnion.sum)
    }
}

nonisolated struct HomeAgendaSummary: Decodable, Sendable {
    let homeCounts: HomeAgendaCounts
    let collectionVersion: String
    var homeBootstrap: HomeAgendaBootstrap? = nil
}

/// The server includes all five complete pages together, or omits them.
nonisolated struct HomeAgendaBootstrap: Decodable, Sendable {
    let dueToday: CollectionPageResponse<KanbanTask>
    let attention: CollectionPageResponse<KanbanTask>
    let upcoming: CollectionPageResponse<KanbanTask>
    let highPriority: CollectionPageResponse<KanbanTask>
    let listItems: CollectionPageResponse<TaskListItem>

    func page(for section: HomeTaskSection) -> CollectionPageResponse<KanbanTask> {
        switch section {
        case .dueToday: dueToday
        case .attention: attention
        case .upcoming: upcoming
        case .highPriority: highPriority
        }
    }
}

protocol HomePagingAPIProviding: Sendable {
    func getHomeAgendaSummary(_ query: HomePageQuery) async throws -> HomeAgendaSummary
    func getHomeTaskPage(section: HomeTaskSection, query: HomePageQuery,
                         page: BoardPageRequest) async throws -> CollectionPageResponse<KanbanTask>
    func getHomeListItemPage(query: HomePageQuery,
                             page: BoardPageRequest) async throws -> CollectionPageResponse<TaskListItem>
}

extension HomePagingAPIProviding {
    func getHomeAgendaSummary(_ query: HomePageQuery) async throws -> HomeAgendaSummary {
        throw APIError.requestFailed(501, "Bounded Today is not supported by this API client.")
    }
    func getHomeTaskPage(section: HomeTaskSection, query: HomePageQuery,
                         page: BoardPageRequest) async throws -> CollectionPageResponse<KanbanTask> {
        throw APIError.requestFailed(501, "Bounded Today tasks are not supported by this API client.")
    }
    func getHomeListItemPage(query: HomePageQuery,
                             page: BoardPageRequest) async throws -> CollectionPageResponse<TaskListItem> {
        throw APIError.requestFailed(501, "Bounded Today lists are not supported by this API client.")
    }
}
