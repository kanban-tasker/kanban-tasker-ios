import XCTest
@testable import KanbanTasker

@MainActor
final class SchedulerPagingModelsTests: XCTestCase {
    func testNamedZoneAndNovemberBoundaryOffsetsAreSentTogether() throws {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "America/Detroit")!
        let query = try SchedulerPageQuery(scope: .current, workspaceID: 31,
            selectedDate: SchedulerFixture.date("2026-11-11T12:00:00Z"), mode: .month, calendar: calendar)
        let values = Dictionary(uniqueKeysWithValues: query.parameters().map { ($0.name, $0.value!) })
        XCTAssertEqual(values["timeZoneId"], "America/Detroit")
        XCTAssertEqual(values["from"], "2026-11-01T00:00:00-04:00")
        XCTAssertEqual(values["to"], "2026-12-01T00:00:00-05:00")
        calendar.timeZone = TimeZone(identifier: "America/Phoenix")!
        let other = try SchedulerPageQuery(scope: .current, workspaceID: 31,
            selectedDate: SchedulerFixture.date("2026-11-11T12:00:00Z"), mode: .month, calendar: calendar)
        XCTAssertNotEqual(query.identity, other.identity)
    }

    func testDayRangePreservesSpringAndFallOffsetsWithout730DayPreload() throws {
        var calendar = Calendar(identifier: .gregorian); calendar.timeZone = TimeZone(identifier: "America/New_York")!
        for (text, hours, startOffset, endOffset) in [("2026-03-08T12:00:00Z", 23.0, "-05:00", "-04:00"),
                                                      ("2026-11-01T12:00:00Z", 25.0, "-04:00", "-05:00")] {
            let query = try SchedulerPageQuery(scope: .current, workspaceID: 7, selectedDate: SchedulerFixture.date(text), mode: .day, calendar: calendar)
            XCTAssertEqual(query.to.timeIntervalSince(query.from), hours * 3600)
            let values = Dictionary(uniqueKeysWithValues: query.parameters().map { ($0.name, $0.value!) })
            XCTAssertTrue(values["from"]!.hasSuffix(startOffset)); XCTAssertTrue(values["to"]!.hasSuffix(endOffset))
            XCTAssertEqual(values["displayMode"], "All"); XCTAssertEqual(values["excludeCompleted"], "false")
        }
    }

    func testWeekAndMonthAreActualSelectedIntervalsAndAllScopeOmitsWorkspace() throws {
        var calendar = Calendar(identifier: .gregorian); calendar.timeZone = TimeZone(secondsFromGMT: 0)!
        for mode in [SchedulerMode.week, .month] {
            let query = try SchedulerPageQuery(scope: .all, workspaceID: 7, selectedDate: SchedulerFixture.date("2028-02-15T12:00:00Z"), mode: mode, calendar: calendar)
            XCTAssertEqual(query.to.timeIntervalSince(query.from), (mode == .week ? 7 : 29) * 86400)
            XCTAssertFalse(query.parameters().contains(where: { $0.name == "workspaceId" }))
            XCTAssertTrue(query.parameters().first(where: { $0.name == "from" })!.value!.hasPrefix("2028-02"))
        }
    }

    func testServerOccurrenceTimesAllDayAndOriginalTaskTimesRemainDistinct() throws {
        let json = SchedulerFixture.occurrenceJSON(51).replacingOccurrences(of: "\"isAllDay\":false", with: "\"isAllDay\":true")
        let occurrence = try SchedulerFixture.decode(SchedulerOccurrence.self, json)
        XCTAssertEqual(occurrence.id, 51); XCTAssertEqual(occurrence.occurrenceID, "occurrence-51")
        XCTAssertEqual(occurrence.taskId, 42); XCTAssertTrue(occurrence.isAllDay); XCTAssertTrue(occurrence.isRecurring)
        XCTAssertNotEqual(occurrence.taskStartAt, occurrence.startsAt)
        XCTAssertEqual(occurrence.recurrenceKind, "Weekly"); XCTAssertEqual(occurrence.kind, "WorkBlock")
    }

    func testIndependentOccurrenceIdentityDoesNotCollapseRepeatedTask() throws {
        let first = try SchedulerFixture.occurrence(1), second = try SchedulerFixture.occurrence(2)
        XCTAssertEqual(first.taskId, second.taskId)
        XCTAssertNotEqual(first.id, second.id); XCTAssertNotEqual(first.occurrenceID, second.occurrenceID)
    }

    func testCurrentScopeRequiresRealWorkspaceAndModeChangesOwnerIdentity() throws {
        XCTAssertThrowsError(try SchedulerPageQuery(scope: .current, workspaceID: 0, selectedDate: Date(), mode: .day))
        XCTAssertNotEqual(try SchedulerFixture.query(.day).identity, try SchedulerFixture.query(.month).identity)
    }
}

nonisolated enum SchedulerFixture {
    static let projection = UUID(uuidString: "11111111-1111-1111-1111-111111111111")!
    static let replacement = UUID(uuidString: "22222222-2222-2222-2222-222222222222")!
    static func date(_ value: String) -> Date { ISO8601DateFormatter().date(from: value)! }
    static func query(_ mode: SchedulerMode = .day, scope: AgendaScope = .current, workspace: Int = 7) throws -> SchedulerPageQuery {
        var calendar = Calendar(identifier: .gregorian); calendar.timeZone = TimeZone(secondsFromGMT: 0)!
        return try SchedulerPageQuery(scope: scope, workspaceID: workspace,
            selectedDate: date("2026-10-03T12:00:00Z"), mode: mode, calendar: calendar)
    }
    @MainActor static func decode<T: Decodable>(_ type: T.Type, _ json: String) throws -> T {
        let decoder = JSONDecoder(); decoder.dateDecodingStrategy = .iso8601WithFallback
        return try decoder.decode(type, from: Data(json.utf8))
    }
    @MainActor static func occurrence(_ id: Int) throws -> SchedulerOccurrence { try decode(SchedulerOccurrence.self, occurrenceJSON(id)) }
    static func occurrenceJSON(_ id: Int) -> String {
        #"{"id":"occurrence-\#(id)","projectionOrdinal":\#(id),"sourceType":"Task","taskId":42,"boardId":3,"workspaceId":7,"title":"Fixture","workspaceName":"Workspace","boardName":"Board","columnName":"Open","priority":"High","colorKey":"High","kind":"WorkBlock","startsAt":"2026-10-03T12:00:00Z","endsAt":"2026-10-03T13:00:00Z","taskStartAt":"2026-09-26T12:00:00Z","taskDueAt":"2026-09-26T14:00:00Z","taskEndAt":"2026-09-26T13:00:00Z","isAllDay":false,"isCompleted":false,"isArchived":false,"isRecurring":true,"recurrenceKind":"Weekly","recurrenceInterval":1}"#
    }
    static var statusJSON: String {
        #"{"projectionId":"11111111-1111-1111-1111-111111111111","status":"processing","processedTaskCount":100,"occurrenceCount":1000,"expiresAt":"2099-01-01T00:00:00Z"}"#
    }
    static func pageJSON(anchored: Bool = false) -> String {
        #"{"items":[\#(occurrenceJSON(51))],"nextCursor":null,"collectionVersion":"one","totalCount":1000,"isAnchoredWindow":\#(anchored),"projectionId":"11111111-1111-1111-1111-111111111111"}"#
    }
    static var capabilities: String {
        #"{"version":1,"defaultPageSize":50,"maxPageSize":100,"collections":["schedule","schedule-occurrence-ordinals","schedule-occurrence-anchors","schedule-occurrence-before-anchors","schedule-days","task-metadata"]}"#
    }
}
