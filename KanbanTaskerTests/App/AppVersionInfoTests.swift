import XCTest
@testable import KanbanTasker

final class AppVersionInfoTests: XCTestCase {
    private let fullInfoDictionary: [String: Any] = [
        "CFBundleShortVersionString": "1.2.3",
        "CFBundleVersion": "45"
    ]

    func testDisplayValueUsesVersionAndBuild() {
        let display = AppVersionInfo.displayValue(infoDictionary: fullInfoDictionary)

        XCTAssertEqual(display, "1.2.3 (45)")
    }

    func testVersionDisplayValueUsesMarketingVersion() {
        XCTAssertEqual(AppVersionInfo.versionDisplayValue(infoDictionary: fullInfoDictionary), "1.2.3")
    }

    func testBuildDisplayValueUsesBundleVersion() {
        XCTAssertEqual(AppVersionInfo.buildDisplayValue(infoDictionary: fullInfoDictionary), "45")
    }

    func testDisplayValueOmitsMissingBuild() {
        let display = AppVersionInfo.displayValue(infoDictionary: [
            "CFBundleShortVersionString": "1.2.3"
        ])

        XCTAssertEqual(display, "1.2.3")
    }

    func testVersionDisplayValueFallsBackToUnknown() {
        XCTAssertEqual(AppVersionInfo.versionDisplayValue(infoDictionary: [:]), "Unknown")
    }

    func testBuildDisplayValueFallsBackToUnknown() {
        XCTAssertEqual(AppVersionInfo.buildDisplayValue(infoDictionary: [:]), "Unknown")
    }

    func testDisplayValueFallsBackToUnknown() {
        XCTAssertEqual(AppVersionInfo.displayValue(infoDictionary: [:]), "Unknown")
    }
}
