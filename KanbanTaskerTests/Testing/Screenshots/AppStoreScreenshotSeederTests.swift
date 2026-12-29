#if DEBUG
import XCTest
@testable import KanbanTasker

@MainActor
final class AppStoreScreenshotSeederTests: XCTestCase {
    func testSeedDatesStayRelativeToTheCurrentLocalDay() throws {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = try XCTUnwrap(TimeZone(identifier: "America/Detroit"))
        let now = try XCTUnwrap(
            calendar.date(from: DateComponents(year: 2026, month: 8, day: 2, hour: 23, minute: 47))
        )

        let today = AppStoreScreenshotSeedDates.date(
            dayOffset: 0,
            hour: 11,
            now: now,
            calendar: calendar
        )
        let overdue = AppStoreScreenshotSeedDates.date(
            dayOffset: -1,
            hour: 15,
            now: now,
            calendar: calendar
        )
        let upcoming = AppStoreScreenshotSeedDates.date(
            dayOffset: 2,
            hour: 9,
            minute: 30,
            now: now,
            calendar: calendar
        )

        XCTAssertEqual(
            calendar.dateComponents([.year, .month, .day, .hour, .minute], from: today),
            DateComponents(year: 2026, month: 8, day: 2, hour: 11, minute: 0)
        )
        XCTAssertEqual(
            calendar.dateComponents([.year, .month, .day, .hour, .minute], from: overdue),
            DateComponents(year: 2026, month: 8, day: 1, hour: 15, minute: 0)
        )
        XCTAssertEqual(
            calendar.dateComponents([.year, .month, .day, .hour, .minute], from: upcoming),
            DateComponents(year: 2026, month: 8, day: 4, hour: 9, minute: 30)
        )
    }

    func testOwnershipMarkerIsAccountAndEnvironmentScoped() throws {
        let development = try XCTUnwrap(URL(string: "https://development.kanban.example"))
        let production = try XCTUnwrap(URL(string: "https://kanban.example"))

        let firstAccount = AppStoreScreenshotSeedOwnership.ownershipMarker(
            apiBaseURL: development,
            accountID: 101,
            accountName: "ignored@example.com"
        )
        let sameAccount = AppStoreScreenshotSeedOwnership.ownershipMarker(
            apiBaseURL: development,
            accountID: 101,
            accountName: "changed@example.com"
        )
        let secondAccount = AppStoreScreenshotSeedOwnership.ownershipMarker(
            apiBaseURL: development,
            accountID: 202,
            accountName: "ignored@example.com"
        )
        let otherEnvironment = AppStoreScreenshotSeedOwnership.ownershipMarker(
            apiBaseURL: production,
            accountID: 101,
            accountName: "ignored@example.com"
        )

        XCTAssertEqual(firstAccount, sameAccount)
        XCTAssertNotEqual(firstAccount, secondAccount)
        XCTAssertNotEqual(firstAccount, otherEnvironment)
        XCTAssertFalse(firstAccount.contains("101"))
        XCTAssertFalse(firstAccount.contains("example.com"))
    }

    func testUnmarkedSameNameWorkspaceIsNeverOwnedAndForcesUniqueName() throws {
        let marker = AppStoreScreenshotSeedOwnership.ownershipMarker(
            apiBaseURL: try XCTUnwrap(URL(string: "https://development.kanban.example")),
            accountID: 101,
            accountName: "ignored@example.com"
        )
        let unowned = workspace(id: 1, name: WorkspaceStore.appStoreDemoWorkspaceName, description: "Customer data")

        XCTAssertFalse(AppStoreScreenshotSeedOwnership.owns(unowned, marker: marker))
        XCTAssertEqual(
            AppStoreScreenshotSeedOwnership.availableWorkspaceName(among: [unowned]),
            "App Store Demo (Screenshots)"
        )
    }

    func testOwnedWorkspaceRequiresExactDurableMarkerAndCollisionNamesRemainUnique() throws {
        let marker = AppStoreScreenshotSeedOwnership.ownershipMarker(
            apiBaseURL: try XCTUnwrap(URL(string: "https://development.kanban.example")),
            accountID: 101,
            accountName: "ignored@example.com"
        )
        let owned = workspace(
            id: 7,
            name: "Renamed Demo",
            description: AppStoreScreenshotSeedOwnership.workspaceDescription(marker: marker)
        )
        let baseCollision = workspace(id: 1, name: "App Store Demo", description: "")
        let firstCollision = workspace(id: 2, name: "App Store Demo (Screenshots)", description: "")
        let secondCollision = workspace(id: 3, name: "App Store Demo (Screenshots 2)", description: "")
        let ownedID = owned.id

        XCTAssertTrue(AppStoreScreenshotSeedOwnership.owns(owned, marker: marker))
        XCTAssertFalse(
            AppStoreScreenshotSeedOwnership.owns(
                workspace(id: 8, name: "Fake", description: "prefix \(marker) suffix"),
                marker: marker
            )
        )
        XCTAssertEqual(
            AppStoreScreenshotSeedOwnership.availableWorkspaceName(
                among: [baseCollision, firstCollision, secondCollision, owned],
                excludingWorkspaceID: ownedID
            ),
            "App Store Demo (Screenshots 3)"
        )
    }

    private func workspace(id: Int, name: String, description: String) -> Workspace {
        Workspace(
            id: id,
            name: name,
            description: description,
            slug: "workspace-\(id)",
            role: "Owner",
            createdAt: nil,
            archivedAt: nil,
            boardCount: 0,
            listCount: 0
        )
    }
}
#endif
