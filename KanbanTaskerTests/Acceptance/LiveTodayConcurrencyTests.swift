import XCTest
@testable import KanbanTasker

extension LivePagingAcceptanceTests {
    /// Read-only acceptance with the existing app-owned Development session.
    /// Reports request durations, never tokens, task contents or query strings.
    func testLiveTodayBoundedConcurrency() async throws {
        let (_, _, api) = try await context()
        let workspaces = try await api.getWorkspaceDiscoveryPage(query: "", archive: .active,
            page: BoardPageRequest(pageSize: 50))
        let workspace = try XCTUnwrap(workspaces.items.first)
        let traced = TodayReadTrace(api: api)
        let viewport = HomeAgendaViewport()
        defer { viewport.close() }

        for revision in 1...3 {
            let start = Date()
            await viewport.refresh(api: traced, scope: .current, workspaceID: workspace.id,
                timeZoneID: TimeZone.current.identifier, revision: revision,
                accountIdentity: "approved-development-acceptance")
            XCTAssertNil(viewport.errorMessage)
            let summary = try XCTUnwrap(viewport.summary)
            XCTAssertEqual(viewport.tasks.count, 4)
            for section in HomeTaskSection.allCases {
                XCTAssertEqual(viewport.tasks[section]?.totalCount, summary.homeCounts.count(for: section))
                XCTAssertEqual(viewport.tasks[section]?.collectionVersion, summary.collectionVersion)
            }
            XCTAssertEqual(viewport.listItems?.totalCount, summary.homeCounts.listItemsDueTodayCount)
            XCTAssertEqual(viewport.listItems?.collectionVersion, summary.collectionVersion)
            let uniqueTaskCount = Set(viewport.tasks.values.flatMap { $0.items.map(\.id) }).count
            print("LIVE_TODAY revision=\(revision) uniqueVisibleTasks=\(uniqueTaskCount)")
            print("LIVE_TODAY revision=\(revision) coordinatedLoadMs=\(Int(Date().timeIntervalSince(start) * 1_000))")
        }

        XCTAssertLessThanOrEqual(traced.peakSections, 3)
        XCTAssertGreaterThan(traced.peakSections, 1)
        XCTAssertEqual(traced.activeSections, 0)
        print("LIVE_TODAY peakConcurrentSections=\(traced.peakSections)")
    }
}

@MainActor
private final class TodayReadTrace: HomePagingAPIProviding {
    let api: KanbanAPIClient
    private(set) var activeSections = 0
    private(set) var peakSections = 0

    init(api: KanbanAPIClient) { self.api = api }

    func getHomeAgendaSummary(_ query: HomePageQuery) async throws -> HomeAgendaSummary {
        let start = Date()
        defer { report("summary", start: start) }
        return try await api.getHomeAgendaSummary(query)
    }

    func getHomeTaskPage(section: HomeTaskSection, query: HomePageQuery,
                         page: BoardPageRequest) async throws -> CollectionPageResponse<KanbanTask> {
        let start = beginSection()
        defer { activeSections -= 1; report(section.rawValue, start: start) }
        return try await api.getHomeTaskPage(section: section, query: query, page: page)
    }

    func getHomeListItemPage(query: HomePageQuery,
                             page: BoardPageRequest) async throws -> CollectionPageResponse<TaskListItem> {
        let start = beginSection()
        defer { activeSections -= 1; report("list", start: start) }
        return try await api.getHomeListItemPage(query: query, page: page)
    }

    private func beginSection() -> Date {
        activeSections += 1
        peakSections = max(peakSections, activeSections)
        return Date()
    }

    private func report(_ section: String, start: Date) {
        print("LIVE_TODAY section=\(section) elapsedMs=\(Int(Date().timeIntervalSince(start) * 1_000))")
    }
}
