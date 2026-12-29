import XCTest
@testable import KanbanTasker

@MainActor
final class WhatsNewStoreTests: XCTestCase {
    private var defaults: UserDefaults!
    private var suite: String!

    override func setUp() async throws {
        try await super.setUp()
        suite = "WhatsNewTests.\(UUID().uuidString)"
        defaults = UserDefaults(suiteName: suite)!
    }

    override func tearDown() async throws {
        defaults.removePersistentDomain(forName: suite)
        defaults = nil
        try await super.tearDown()
    }

    private func release(_ id: String, automatic: Bool = true) -> WhatsNewRelease {
        .init(id: id, version: "1.1",
              showAutomatically: automatic, highlights: [])
    }

    private func establishBaseline() {
        _ = WhatsNewStore(defaults: defaults, release: release("previous", automatic: false))
    }

    func testMaintenanceReleaseIsSilentOnUpdateAndAvailableFromSettings() {
        establishBaseline()
        let maintenance = release("1.1.1-workspace", automatic: false)
        let store = WhatsNewStore(defaults: defaults, release: maintenance)
        store.considerAutomaticPresentation(isSafeToPresent: true)
        XCTAssertNil(store.presentedRelease)
        store.showFromSettings()
        XCTAssertEqual(store.presentedRelease, maintenance)
    }

    func testReleaseNotesMatchTheBuiltAppVersion() throws {
        let version = try XCTUnwrap(Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String)
        XCTAssertEqual(WhatsNewCatalog.current.version, version)
        XCTAssertFalse(WhatsNewCatalog.current.highlights.isEmpty)
    }

    func testWorkflowUpdateShowsOnceAfterMaintenanceReleaseAndRemainsInSettings() {
        _ = WhatsNewStore(defaults: defaults, release: release("1.1.1-workspace", automatic: false))
        let owner = UUID()
        let update = WhatsNewStore(defaults: defaults)
        update.considerAutomaticPresentation(isSafeToPresent: true, owner: owner)
        XCTAssertEqual(update.presentedRelease, WhatsNewCatalog.current)
        XCTAssertEqual(update.presentationOwner, owner)
        update.dismiss()

        let relaunch = WhatsNewStore(defaults: defaults)
        relaunch.considerAutomaticPresentation(isSafeToPresent: true)
        XCTAssertNil(relaunch.presentedRelease)
        relaunch.showFromSettings()
        XCTAssertEqual(relaunch.presentedRelease, WhatsNewCatalog.current)
    }

    func testWorkflowReleaseOnlyAdvertisesShortcutsOnMac() {
        let release = WhatsNewCatalog.current
        XCTAssertEqual(release.id, "1.2.0-workflows")
        XCTAssertTrue(release.showAutomatically)
        let ids = Set(release.highlights.map(\.id))
        XCTAssertEqual(ids.count, release.highlights.count)
        XCTAssertTrue(ids.isSuperset(of: ["scheduler", "all-day", "today", "first-board", "tasks", "lists"]))
        #if os(macOS)
        XCTAssertTrue(ids.contains("mac-shortcuts"))
        #else
        XCTAssertFalse(ids.contains("mac-shortcuts"))
        #endif
    }

    func testFreshInstallationAndFirstAdoptionAreSilent() {
        let store = WhatsNewStore(defaults: defaults, release: release("new"))
        store.considerAutomaticPresentation(isSafeToPresent: true)
        XCTAssertNil(store.presentedRelease)
        store.showFromSettings()
        XCTAssertNotNil(store.presentedRelease)
    }

    func testBuild19SilentBaselineDoesNotSuppressReleaseAnnouncement() {
        _ = WhatsNewStore(defaults: defaults, release: release("1.1.0-scheduler", automatic: false))
        let announcement = release("1.1.0-release")
        let store = WhatsNewStore(defaults: defaults, release: announcement)
        store.considerAutomaticPresentation(isSafeToPresent: true)
        XCTAssertEqual(store.presentedRelease, announcement)
        store.dismiss()
        let relaunched = WhatsNewStore(defaults: defaults, release: announcement)
        relaunched.considerAutomaticPresentation(isSafeToPresent: true)
        XCTAssertNil(relaunched.presentedRelease)
    }

    func testCurrentReleaseKeepsUnknownFirstAdoptionSilentButAvailableInSettings() {
        let store = WhatsNewStore(defaults: defaults)
        store.considerAutomaticPresentation(isSafeToPresent: true)
        XCTAssertNil(store.presentedRelease)
        store.showFromSettings()
        XCTAssertEqual(store.presentedRelease, WhatsNewCatalog.current)
    }

    func testUpdateShowsOnceAndAcknowledgementSurvivesRelaunch() {
        establishBaseline()
        let entry = release("new")
        let store = WhatsNewStore(defaults: defaults, release: entry)
        store.considerAutomaticPresentation(isSafeToPresent: true)
        XCTAssertEqual(store.presentedRelease, entry)
        store.dismiss()
        store.considerAutomaticPresentation(isSafeToPresent: true)
        XCTAssertNil(store.presentedRelease)
        let relaunched = WhatsNewStore(defaults: defaults, release: entry)
        relaunched.considerAutomaticPresentation(isSafeToPresent: true)
        XCTAssertNil(relaunched.presentedRelease)
        relaunched.showFromSettings()
        XCTAssertEqual(relaunched.presentedRelease, entry)
    }

    func testUnsafeStartupDoesNotInterruptLaterButCanShowNextLaunch() {
        establishBaseline()
        let entry = release("new")
        let store = WhatsNewStore(defaults: defaults, release: entry)
        store.considerAutomaticPresentation(isSafeToPresent: false)
        store.considerAutomaticPresentation(isSafeToPresent: true)
        XCTAssertNil(store.presentedRelease)
        let relaunched = WhatsNewStore(defaults: defaults, release: entry)
        relaunched.considerAutomaticPresentation(isSafeToPresent: true)
        XCTAssertEqual(relaunched.presentedRelease, entry)
    }

    func testCancelledPresentationDoesNotAcknowledge() {
        establishBaseline()
        let entry = release("new")
        let store = WhatsNewStore(defaults: defaults, release: entry)
        store.considerAutomaticPresentation(isSafeToPresent: true)
        store.cancelPresentation()
        let relaunched = WhatsNewStore(defaults: defaults, release: entry)
        relaunched.considerAutomaticPresentation(isSafeToPresent: true)
        XCTAssertEqual(relaunched.presentedRelease, entry)
    }

    func testMaintenanceBuildDoesNotRepeatButNewAnnouncementDoes() {
        establishBaseline()
        let first = WhatsNewStore(defaults: defaults, release: release("first"))
        first.showFromSettings()
        first.dismiss()
        let maintenance = WhatsNewStore(defaults: defaults, release: release("first"))
        maintenance.considerAutomaticPresentation(isSafeToPresent: true)
        XCTAssertNil(maintenance.presentedRelease)
        let next = WhatsNewStore(defaults: defaults, release: release("next"))
        next.considerAutomaticPresentation(isSafeToPresent: true)
        XCTAssertEqual(next.presentedRelease?.id, "next")
    }

    func testSkippedReleasesOnlyShowLatestAndOldAcknowledgedReleaseStaysRead() {
        establishBaseline()
        let latest = WhatsNewStore(defaults: defaults, release: release("latest"))
        latest.considerAutomaticPresentation(isSafeToPresent: true)
        XCTAssertEqual(latest.presentedRelease?.id, "latest")
        latest.dismiss()
        let previous = WhatsNewStore(defaults: defaults, release: release("previous"))
        previous.considerAutomaticPresentation(isSafeToPresent: true)
        XCTAssertNil(previous.presentedRelease)
    }

    func testManualPresentationIsNotReplacedByAutomaticDecision() {
        establishBaseline()
        let store = WhatsNewStore(defaults: defaults, release: release("new"))
        store.showFromSettings()
        store.considerAutomaticPresentation(isSafeToPresent: true)
        XCTAssertEqual(store.presentedRelease?.id, "new")
        store.dismiss()
        XCTAssertNil(store.presentedRelease)
    }

    func testOnlyRequestingWindowOwnsPresentation() {
        establishBaseline()
        let store = WhatsNewStore(defaults: defaults, release: release("new"))
        let firstWindow = UUID()
        let secondWindow = UUID()
        store.showFromSettings(owner: firstWindow)
        store.showFromSettings(owner: secondWindow)
        XCTAssertEqual(store.presentationOwner, firstWindow)
        store.dismiss()
        store.showFromSettings(owner: secondWindow)
        XCTAssertEqual(store.presentationOwner, secondWindow)
        store.cancelPresentation()
        XCTAssertNil(store.presentationOwner)
    }
}
