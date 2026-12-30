import UniformTypeIdentifiers
import XCTest
@testable import KanbanTasker

final class AppleReleasePrivacyTests: XCTestCase {
    @MainActor
    func testLicenseReaderLoadsAllOfflineResources() throws {
        XCTAssertEqual(Set(SoftwareNotice.allCases.map(\.rawValue)),
                       ["LICENSE.txt", "THIRD_PARTY_LICENSES.txt", "THIRD_PARTY_NOTICES.md"])
        for notice in SoftwareNotice.allCases {
            let text = try XCTUnwrap(notice.contents(), "Missing bundle resource \(notice.rawValue)")
            XCTAssertFalse(text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
        }
        XCTAssertTrue(SoftwareNotice.project.contents()?.contains("Permission is hereby granted") == true)
        XCTAssertTrue(SoftwareNotice.dependencies.contents()?.contains("Copyright") == true)
    }

    @MainActor
    func testOperatorLinksAreExplicitAndNeverApplyToManagedBuilds() throws {
        let values = ["PRIVACY_URL": "https://operator.example.org/policy",
                      "TERMS_URL": "https://terms.example.org:8443/terms",
                      "SUPPORT_URL": "https://help.example.org/contact"]
        let links = OperatorServiceLinks(independent: true, info: values)
        XCTAssertEqual(links.privacy?.absoluteString, values["PRIVACY_URL"])
        XCTAssertEqual(links.terms?.absoluteString, values["TERMS_URL"])
        XCTAssertEqual(links.support?.absoluteString, values["SUPPORT_URL"])
        XCTAssertFalse(OperatorServiceLinks(independent: false, info: values).hasLinks)
        XCTAssertFalse(OperatorServiceLinks(independent: true, info: [:]).hasLinks)
        if !AppConfiguration.independent {
            XCTAssertFalse(OperatorServiceLinks.current.hasLinks)
            XCTAssertNotNil(ManagedServiceLinks.current)
        }
    }

    @MainActor
    func testOperatorLinksOmitInvalidAndReservedDestinationsIndividually() {
        for invalid in ["", "$(SUPPORT_URL)", "mailto:test@example.org", "boards-apple://auth",
                        "http://localhost/help", "/help", "https://user@example.org/path",
                        "https://example.org/help?data=x", "https://example.org/#test",
                        "https://example.org:65536/help", "https://.//help", "https://one two.example.org",
                        "https://CLOUD.KanbanTasker.app./help", "https://johnsontech.co/path"] {
            let links = OperatorServiceLinks(independent: true, info: [
                "SUPPORT_URL": invalid, "PRIVACY_URL": "https://notkanbantasker.app/privacy"
            ])
            XCTAssertNil(links.support, invalid)
            XCTAssertNil(links.terms)
            XCTAssertNotNil(links.privacy)
        }
    }

    @MainActor
    func testCompiledProfileMatchesWidgetGroupAndPurchaseAuthority() throws {
        let identifier = try XCTUnwrap(Bundle.main.bundleIdentifier)
        #if KT_REQUIRE_INDEPENDENT && BOARDS_COMMUNITY
        XCTAssertTrue(AppConfiguration.independent)
        XCTAssertEqual(WidgetAgendaSnapshot.appGroupIdentifier, "group." + identifier)
        XCTAssertTrue(AppConfiguration.current.billing.productIds.isEmpty)
        #elseif KT_REQUIRE_MANAGED && KT_NATIVE_MANAGED
        XCTAssertFalse(AppConfiguration.independent)
        XCTAssertEqual(WidgetAgendaSnapshot.appGroupIdentifier, "group." + identifier)
        XCTAssertFalse(AppConfiguration.bundledLocalDevAuthEnabled)
        XCTAssertTrue(AppConfiguration.current.billing.isEnabled)
        XCTAssertEqual(AppConfiguration.current.billing.mode, .appleBackend)
        XCTAssertFalse(AppConfiguration.current.billing.subscriptionProductIds.isEmpty)
        #endif
        XCTAssertFalse(identifier.isEmpty)
    }

    func testTaskTransferTypesMatchThisInstallation() throws {
        let declarations = try XCTUnwrap(Bundle.main.infoDictionary?["UTExportedTypeDeclarations"] as? [[String: Any]])
        let exported = Set(declarations.compactMap { ($0["UTTypeIdentifier"] as? String)?.lowercased() })
        let task = UTType.kanbanTask.identifier.lowercased()
        let drag = UTType.kanbanTaskDragPayload.identifier.lowercased()
        XCTAssertTrue(exported.contains(task))
        XCTAssertTrue(exported.contains(drag))
        let bundleID = try XCTUnwrap(Bundle.main.bundleIdentifier).lowercased()
        // The managed app has historically used the same task types across store versions.
        let prefix = bundleID == "com.johnsontech.kanbantasker" ? "johnsontech.kanbantasker" : bundleID
        XCTAssertEqual(task, prefix + ".task")
        XCTAssertEqual(drag, prefix + ".task-drag")
    }

    func testAppOwnsRequiredReasonManifestOutsideSDKResourceBundles() throws {
        let url = try XCTUnwrap(Bundle.main.url(forResource: "PrivacyInfo", withExtension: "xcprivacy"))
        let plist = try XCTUnwrap(PropertyListSerialization.propertyList(
            from: Data(contentsOf: url), format: nil
        ) as? [String: Any])
        let entries = try XCTUnwrap(plist["NSPrivacyAccessedAPITypes"] as? [[String: Any]])
        for (category, reason) in [("UserDefaults", "CA92.1"), ("SystemBootTime", "35F9.1")] {
            let entry = entries.first { $0["NSPrivacyAccessedAPIType"] as? String == "NSPrivacyAccessedAPICategory" + category }
            XCTAssertTrue((entry?["NSPrivacyAccessedAPITypeReasons"] as? [String])?.contains(reason) == true)
        }
        XCTAssertEqual(plist["NSPrivacyTracking"] as? Bool, false)
        let collected = try XCTUnwrap(plist["NSPrivacyCollectedDataTypes"] as? [[String: Any]])
        XCTAssertFalse(collected.isEmpty)
    }

    @MainActor
    func testOnlyManagedBuildOffersHostedLinks() {
        XCTAssertEqual(ManagedServiceLinks.current == nil, AppConfiguration.independent)
    }

    @MainActor
    func testFeedbackSettingsMatchTheInstallation() {
        let independent = FeedbackSettingsPresentation(links: nil)
        XCTAssertNil(independent.updatesURL)
        XCTAssertEqual(independent.footer.key, "Feedback goes to your server operator.")

        let managed = FeedbackSettingsPresentation(links: ManagedServiceLinks())
        XCTAssertEqual(managed.updatesURL?.absoluteString, "https://x.com/KanbanTasker")
        XCTAssertEqual(managed.footer.key, "Send product feedback to Kanban Tasker support or follow app updates.")

        let current = FeedbackSettingsPresentation()
        let expected = AppConfiguration.independent ? independent : managed
        XCTAssertEqual(current.updatesURL, expected.updatesURL)
        XCTAssertEqual(current.footer.key, expected.footer.key)
    }

    @MainActor
    func testCustomerLegalAndSupportLinksUseTheSamePublicDestinations() {
        let links = ManagedServiceLinks()
        XCTAssertEqual(links.privacy.absoluteString, "https://kanbantasker.app/privacy")
        XCTAssertEqual(links.terms.absoluteString, "https://kanbantasker.app/terms")
        XCTAssertEqual(links.license.absoluteString, "https://www.apple.com/legal/internet-services/itunes/dev/stdeula/")
        XCTAssertEqual(links.feedback.absoluteString, "mailto:support@kanbantasker.app?subject=Kanban%20Tasker%20feedback")
        XCTAssertEqual(links.deletion.absoluteString, "mailto:support@kanbantasker.app?subject=Account%20deletion%20help")
        XCTAssertEqual(links.purchase.absoluteString, "mailto:support@kanbantasker.app?subject=Apple%20purchase%20account%20help")
    }
}
