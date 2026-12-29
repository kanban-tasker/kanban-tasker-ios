import Foundation

extension KanbanAPIClient {
    func getHomeAgendaSummary(_ query: HomePageQuery) async throws -> HomeAgendaSummary {
        var parameters = try query.parameters()
        if query.includeHomeBootstrap && query.collectionVersion == nil {
            parameters.append(URLQueryItem(name: "includeHomeBootstrap", value: "true"))
        }
        let summary: HomeAgendaSummary = try await readOwnedResponse("api/v1/agenda/today/summary",
            query: parameters, requiredCapabilities: ["today-home", "today-home-list-items", "today-home-before-anchors"])
        guard !summary.collectionVersion.isEmpty, summary.homeCounts.isValid,
              query.collectionVersion == nil || query.collectionVersion == summary.collectionVersion else {
            throw APIError.requestFailed(502, "Today counts could not be reconciled.")
        }
        if let pages = summary.homeBootstrap {
            guard query.includeHomeBootstrap, query.collectionVersion == nil,
                  bootstrapIsValid(pages, summary: summary, query: query) else {
                throw APIError.requestFailed(502, "Today pages could not be reconciled.")
            }
        }
        return summary
    }

    private func bootstrapIsValid(_ pages: HomeAgendaBootstrap, summary: HomeAgendaSummary, query: HomePageQuery) -> Bool {
        let counts = summary.homeCounts
        func complete<Item: Decodable & Identifiable>(_ page: CollectionPageResponse<Item>, _ count: Int) -> Bool where Item.ID == Int {
            page.items.count == count && page.totalCount == count && page.nextCursor == nil &&
                page.isAnchoredWindow != true && homePageIsValid(page, page: BoardPageRequest(), version: summary.collectionVersion)
        }
        guard complete(pages.listItems, counts.listItemsDueTodayCount),
              pages.listItems.items.allSatisfy({ $0.listId > 0 && ($0.workspaceId ?? 0) > 0 &&
                  (query.scope != .current || $0.workspaceId == query.workspaceID) }) else { return false }
        var rows = pages.listItems.items.count
        var union = Set<Int>()
        for section in HomeTaskSection.allCases {
            let page = pages.page(for: section)
            guard complete(page, counts.count(for: section)), page.items.allSatisfy({ $0.boardId > 0 &&
                ($0.workspaceId ?? 0) > 0 && (query.scope != .current || $0.workspaceId == query.workspaceID) }) else { return false }
            rows += page.items.count
            union.formUnion(page.items.map(\.id))
        }
        return rows <= 50 && union.count == counts.distinctTaskUnionCount
    }

    func getHomeTaskPage(section: HomeTaskSection, query: HomePageQuery,
                         page: BoardPageRequest) async throws -> CollectionPageResponse<KanbanTask> {
        guard page.pageSize <= 50 else { throw APIError.requestFailed(400, "This Today position is unavailable.") }
        let parameters = try query.parameters(requiresVersion: true)
            + page.query(anchorName: "anchorTaskId", beforeName: "beforeTaskId")
            + [URLQueryItem(name: "order", value: "DuePriority")]
        let result: CollectionPageResponse<KanbanTask> = try await readOwnedResponse("api/v1/agenda/\(section.rawValue)/tasks",
            query: parameters, requiredCapabilities: page.cursor == nil ? ["today-home", "today-home-before-anchors"] : [])
        guard homePageIsValid(result, page: page, version: query.collectionVersion), result.items.allSatisfy({
            $0.boardId > 0 && ($0.workspaceId ?? 0) > 0
                && (query.scope != .current || $0.workspaceId == query.workspaceID)
        }) else { throw APIError.requestFailed(502, "Today tasks could not be reconciled.") }
        return result
    }

    func getHomeListItemPage(query: HomePageQuery,
                             page: BoardPageRequest) async throws -> CollectionPageResponse<TaskListItem> {
        guard page.pageSize <= 50 else { throw APIError.requestFailed(400, "This Today position is unavailable.") }
        let parameters = try query.parameters(requiresVersion: true, includesTodayMode: false)
            + page.query(anchorName: "anchorItemId", beforeName: "beforeItemId")
        let result: CollectionPageResponse<TaskListItem> = try await readOwnedResponse("api/v1/agenda/today/list-items",
            query: parameters, requiredCapabilities: page.cursor == nil ? ["today-home", "today-home-list-items", "today-home-before-anchors"] : [])
        guard homePageIsValid(result, page: page, version: query.collectionVersion), result.items.allSatisfy({
            $0.listId > 0 && ($0.workspaceId ?? 0) > 0
                && (query.scope != .current || $0.workspaceId == query.workspaceID)
        }) else { throw APIError.requestFailed(502, "Today list items could not be reconciled.") }
        return result
    }

    private func homePageIsValid<Item: Decodable & Identifiable>(_ result: CollectionPageResponse<Item>,
        page: BoardPageRequest, version: String?) -> Bool where Item.ID == Int {
        result.collectionVersion == version && !result.collectionVersion.isEmpty
            && result.items.count <= page.pageSize && result.items.allSatisfy({ $0.id > 0 })
            && Set(result.items.map(\.id)).count == result.items.count
            && (result.nextCursor.map({ !$0.isEmpty && $0.count <= 4096 && $0 != page.cursor }) ?? true)
            && (!result.items.isEmpty || result.nextCursor == nil)
            && (page.cursor != nil || result.totalCount.map({ $0 >= result.items.count }) == true)
            && ((page.anchorID == nil && page.beforeID == nil) || result.isAnchoredWindow == true)
            && (page.cursor != nil || page.anchorID == nil || result.items.first?.id == page.anchorID)
            && (page.beforeID == nil || !result.items.contains(where: { $0.id == page.beforeID }))
    }
}
