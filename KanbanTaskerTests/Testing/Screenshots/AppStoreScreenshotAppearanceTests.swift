#if DEBUG
import SwiftUI
import XCTest
@testable import KanbanTasker

final class AppStoreScreenshotAppearanceTests: XCTestCase {
    func testResolvesCanonicalLaunchArgumentValues() {
        for appearance in AppStoreScreenshotAppearance.allCases {
            XCTAssertEqual(
                AppStoreScreenshotAppearance.resolve(
                    arguments: [
                        "KanbanTasker",
                        AppStoreScreenshotAppearance.launchArgument,
                        appearance.rawValue
                    ],
                    environment: [:]
                ),
                appearance
            )
        }
    }

    func testLaunchArgumentTakesPrecedenceOverEnvironment() {
        XCTAssertEqual(
            AppStoreScreenshotAppearance.resolve(
                arguments: ["KanbanTasker", "--app-store-screenshot-appearance=dark"],
                environment: [AppStoreScreenshotAppearance.launchEnvironmentKey: "light"]
            ),
            .dark
        )
    }

    func testResolvesTrimmedCaseInsensitiveEnvironmentValue() {
        XCTAssertEqual(
            AppStoreScreenshotAppearance.resolve(
                arguments: ["KanbanTasker"],
                environment: [AppStoreScreenshotAppearance.launchEnvironmentKey: "  LIGHT  "]
            ),
            .light
        )
    }

    func testInvalidOrMissingAppearanceLeavesOrdinaryLaunchUnspecified() {
        XCTAssertNil(
            AppStoreScreenshotAppearance.resolve(arguments: ["KanbanTasker"], environment: [:])
        )
        XCTAssertNil(
            AppStoreScreenshotAppearance.resolve(
                arguments: [
                    "KanbanTasker",
                    AppStoreScreenshotAppearance.launchArgument,
                    "automatic"
                ],
                environment: [:]
            )
        )
    }

    func testAppearanceMapsToExpectedSwiftUIColorScheme() {
        XCTAssertEqual(AppStoreScreenshotAppearance.light.colorScheme, ColorScheme.light)
        XCTAssertEqual(AppStoreScreenshotAppearance.dark.colorScheme, ColorScheme.dark)
    }
}
#endif
