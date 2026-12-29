#if os(iOS)
import SwiftUI
import Synchronization
import UIKit
import XCTest
@testable import KanbanTasker

@MainActor
final class MoreNavigationPresentationTests: XCTestCase {
    private nonisolated let receivedInvalidFrameIssue = Mutex(false)

    override func record(_ issue: XCTIssue) {
        if issue.compactDescription.contains("Invalid frame") {
            receivedInvalidFrameIssue.withLock { $0 = true }
        }
        super.record(issue)
    }

    func testMorePagesReuseOneStackAcrossRepeatedPushAndBack() async throws {
        continueAfterFailure = false
        var configuration = AppConfiguration.current
        configuration.apiBaseURL = URL(string: "https://more-navigation.invalid")!
        configuration.authMode = .localDevelopment
        let store = WorkspaceStore(configuration: configuration)
        let state = NavigationFixtureState()
        let view = MoreNavigationFixture(state: state)
            .environment(store)
            .environment(BillingStore(configuration: configuration))
            .environment(KoraPresentationCoordinator())
            .environment(SubscriptionPresentationCoordinator())
            .environment(WorkspaceAccessRefreshCoordinator())
            .environment(PushNotificationManager())
            .environment(AnnouncementStore())
            .environment(WhatsNewStore())
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let window = UIWindow(windowScene: scene)
        let host = UIHostingController(rootView: view)
        window.rootViewController = host
        window.makeKeyAndVisible()
        defer { window.isHidden = true; window.rootViewController = nil }
        try await settle()
        let navigation = try XCTUnwrap(navigationControllers(in: host).first)
        XCTAssertEqual(navigationControllers(in: host).count, 1)

        for _ in 0..<2 {
            for page in [AppPage.scheduler, .lists, .tags, .ai, .subscribe, .settings] {
                print("MORE_NAVIGATION_FIXTURE push \(page)")
                state.path.append(page)
                try await waitForNavigation(navigation, state: state, depth: 2)
                XCTAssertEqual(navigationControllers(in: host).count, 1,
                    "\(page) must not mount another stack inside More")
                XCTAssertEqual(navigation.viewControllers.count, 2, "\(page) must be pushed")
                // Exercise UIKit's native Back path, not just array removal.
                navigation.popViewController(animated: false)
                try await waitForNavigation(navigation, state: state, depth: 1)
                XCTAssertTrue(state.path.isEmpty, "Native Back must update the sole path owner")
                XCTAssertEqual(navigation.viewControllers.count, 1)
            }
            state.path.append(MoreWorkspaceDestination.workspaces)
            try await waitForNavigation(navigation, state: state, depth: 2)
            XCTAssertEqual(navigationControllers(in: host).count, 1)
            XCTAssertEqual(navigation.viewControllers.count, 2)
            navigation.popViewController(animated: false)
            try await waitForNavigation(navigation, state: state, depth: 1)
            XCTAssertTrue(state.path.isEmpty)
        }

        state.path = NavigationPath(SettingsNavigationState.phoneImportPath)
        try await waitForNavigation(navigation, state: state, depth: 3)
        XCTAssertEqual(navigation.viewControllers.count, 3, "Restored import retains its Settings parent")
        navigation.popViewController(animated: false)
        try await waitForNavigation(navigation, state: state, depth: 2)
        XCTAssertEqual(state.path.count, 1)
        XCTAssertEqual(navigation.viewControllers.count, 2)
        XCTAssertFalse(receivedInvalidFrameIssue.withLock { $0 },
            "Opening a page without text focus must not lay out an invalid keyboard accessory")
    }

    private func settle() async throws {
        try await Task.sleep(for: .milliseconds(400))
    }

    private func waitForNavigation(_ navigation: UINavigationController, state: NavigationFixtureState, depth: Int) async throws {
        // The native push must finish before requesting Back. A fixed sleep
        // raced the first Plans title/tab-bar transition on iOS 26.
        var stableSamples = 0
        for _ in 0..<80 {
            if state.path.count == depth - 1,
               navigation.viewControllers.count == depth, navigation.transitionCoordinator == nil,
               navigation.visibleViewController === navigation.topViewController {
                stableSamples += 1
                if stableSamples == 3 { return }
            } else { stableSamples = 0 }
            try await Task.sleep(for: .milliseconds(50))
        }
        XCTFail("Navigation did not settle at depth \(depth)")
    }

    private func navigationControllers(in controller: UIViewController) -> [UINavigationController] {
        ((controller as? UINavigationController).map { [$0] } ?? [])
            + controller.children.flatMap { navigationControllers(in: $0) }
    }
}

@MainActor @Observable
private final class NavigationFixtureState {
    var path = NavigationPath()
    nonisolated deinit {}
}

private struct MoreNavigationFixture: View {
    @Bindable var state: NavigationFixtureState
    var body: some View {
        MoreView(path: $state.path, workspaceAccessPresentation: .available, onBillingAccessChanged: {})
    }
}
#endif
