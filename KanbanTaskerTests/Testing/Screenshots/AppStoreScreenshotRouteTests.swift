#if DEBUG
import XCTest
@testable import KanbanTasker

@MainActor
final class AppStoreScreenshotRouteTests: XCTestCase {
    func testResolvesEveryCanonicalLaunchValueFromProcessArguments() {
        for route in AppStoreScreenshotRoute.allCases {
            XCTAssertEqual(
                AppStoreScreenshotRoute.resolve(
                    arguments: ["KanbanTasker", AppStoreScreenshotRoute.launchArgument, route.rawValue],
                    environment: [:]
                ),
                route
            )
        }
    }

    func testProcessArgumentTakesPrecedenceOverEnvironment() {
        XCTAssertEqual(
            AppStoreScreenshotRoute.resolve(
                arguments: ["KanbanTasker", "--app-store-screenshot-route=task-details"],
                environment: [AppStoreScreenshotRoute.launchEnvironmentKey: "today"]
            ),
            .taskDetails
        )
    }

    func testResolvesEnvironmentAndFriendlyAliases() {
        XCTAssertEqual(
            AppStoreScreenshotRoute.resolve(
                arguments: ["KanbanTasker"],
                environment: [AppStoreScreenshotRoute.launchEnvironmentKey: "my_plate"]
            ),
            .myPlate
        )
        XCTAssertEqual(
            AppStoreScreenshotRoute.resolve(
                arguments: ["KanbanTasker", AppStoreScreenshotRoute.launchArgument, "board-detail"],
                environment: [:]
            ),
            .productLaunch
        )
        XCTAssertEqual(
            AppStoreScreenshotRoute.resolve(
                arguments: ["KanbanTasker", AppStoreScreenshotRoute.launchArgument, "ai-assistant"],
                environment: [:]
            ),
            .kora
        )
    }

    func testKoraFixtureUsesStableMessagesAndAuthorizedInMemoryBilling() {
        let overview = AppStoreScreenshotKoraFixture.billingOverview

        XCTAssertTrue(overview.entitlements?.hasWorkspaceAccess == true)
        XCTAssertTrue(overview.entitlements?.canUseAI == true)
        XCTAssertEqual(overview.aiCredits?.totalRemaining, AppStoreScreenshotKoraFixture.availableCredits)
        XCTAssertEqual(AppStoreScreenshotKoraFixture.messages.map(\.role), [.user, .assistant])
        XCTAssertEqual(AppStoreScreenshotKoraFixture.messages.count, 2)
    }

    func testInvalidOrMissingRouteLeavesOrdinaryLaunchUntouched() {
        XCTAssertNil(AppStoreScreenshotRoute.resolve(arguments: ["KanbanTasker"], environment: [:]))
        XCTAssertNil(
            AppStoreScreenshotRoute.resolve(
                arguments: ["KanbanTasker", AppStoreScreenshotRoute.launchArgument, "unknown"],
                environment: [:]
            )
        )
    }

    func testScreenshotReadinessRequiresAuthenticationAccessAndSelectedDemoWorkspaceInOrder() {
        var snapshot = screenshotReadinessSnapshot(
            isAuthenticated: false,
            hasWorkspaceAccess: false,
            isWorkspaceLoading: true,
            hasDemoWorkspace: false,
            isDemoWorkspaceSelected: false
        )

        XCTAssertEqual(
            AppStoreScreenshotRouteReadinessPolicy.missingRequirement(for: .today, snapshot: snapshot),
            .authentication
        )

        snapshot = screenshotReadinessSnapshot(
            isAuthenticated: true,
            hasWorkspaceAccess: false,
            isWorkspaceLoading: true,
            hasDemoWorkspace: false,
            isDemoWorkspaceSelected: false
        )
        XCTAssertEqual(
            AppStoreScreenshotRouteReadinessPolicy.missingRequirement(for: .today, snapshot: snapshot),
            .workspaceAccess
        )

        snapshot = screenshotReadinessSnapshot(
            isWorkspaceLoading: false,
            hasDemoWorkspace: true,
            isDemoWorkspaceSelected: false
        )
        XCTAssertEqual(
            AppStoreScreenshotRouteReadinessPolicy.missingRequirement(for: .today, snapshot: snapshot),
            .demoWorkspaceSelection
        )
    }

    func testEveryScreenshotRouteWaitsForCompleteSeedFixture() {
        let missingBoard = screenshotReadinessSnapshot(hasProductLaunchBoard: false)
        let missingTask = screenshotReadinessSnapshot(
            hasProductLaunchBoard: true,
            hasRepresentativeTask: false
        )
        let fixtureReady = screenshotReadinessSnapshot(
            hasProductLaunchBoard: true,
            hasRepresentativeTask: true
        )

        for route in AppStoreScreenshotRoute.allCases {
            XCTAssertEqual(
                AppStoreScreenshotRouteReadinessPolicy.missingRequirement(for: route, snapshot: missingBoard),
                .productLaunchBoard
            )
            XCTAssertEqual(
                AppStoreScreenshotRouteReadinessPolicy.missingRequirement(for: route, snapshot: missingTask),
                .representativeTask
            )
            XCTAssertNil(
                AppStoreScreenshotRouteReadinessPolicy.missingRequirement(for: route, snapshot: fixtureReady)
            )
        }
    }

    func testTaskDetailsWaitsForBoardThenRepresentativeTask() {
        XCTAssertEqual(
            AppStoreScreenshotRouteReadinessPolicy.missingRequirement(
                for: .taskDetails,
                snapshot: screenshotReadinessSnapshot(
                    hasProductLaunchBoard: false,
                    hasRepresentativeTask: false
                )
            ),
            .productLaunchBoard
        )
        XCTAssertEqual(
            AppStoreScreenshotRouteReadinessPolicy.missingRequirement(
                for: .taskDetails,
                snapshot: screenshotReadinessSnapshot(
                    hasProductLaunchBoard: true,
                    hasRepresentativeTask: false
                )
            ),
            .representativeTask
        )
        XCTAssertNil(
            AppStoreScreenshotRouteReadinessPolicy.missingRequirement(
                for: .taskDetails,
                snapshot: screenshotReadinessSnapshot(
                    hasProductLaunchBoard: true,
                    hasRepresentativeTask: true
                )
            )
        )
    }

    func testScreenshotReadinessRetryIsBounded() {
        XCTAssertEqual(AppStoreScreenshotRouteReadinessPolicy.maximumAttempts, 150)
        XCTAssertEqual(AppStoreScreenshotRouteReadinessPolicy.retryDelayMilliseconds, 100)
    }

    func testResolvesAppStorePreviewModeOnlyWhenExplicitlyRequested() {
        XCTAssertEqual(
            AppStorePreviewMode.resolve(
                arguments: ["KanbanTasker", AppStorePreviewMode.launchArgument, "iphone"],
                environment: [:]
            ),
            .iPhone
        )
        XCTAssertEqual(
            AppStorePreviewMode.resolve(
                arguments: ["KanbanTasker", "--app-store-preview-mode=ios"],
                environment: [:]
            ),
            .iPhone
        )
        XCTAssertEqual(
            AppStorePreviewMode.resolve(
                arguments: ["KanbanTasker"],
                environment: [AppStorePreviewMode.launchEnvironmentKey: "phone"]
            ),
            .iPhone
        )
        XCTAssertNil(AppStorePreviewMode.resolve(arguments: ["KanbanTasker"], environment: [:]))
        XCTAssertNil(
            AppStorePreviewMode.resolve(
                arguments: ["KanbanTasker", AppStorePreviewMode.launchArgument, "unknown"],
                environment: [:]
            )
        )
    }

    func testScreenshotBackendOverrideIsEphemeralAndLoopbackOnly() {
        let original = configuration(localDevAuthEnabled: true)
        let overridden = AppStoreScreenshotConfigurationOverride.applyingIfRequested(
            to: original,
            arguments: [
                "KanbanTasker",
                AppStoreScreenshotRoute.launchArgument,
                "today",
                AppStoreScreenshotConfigurationOverride.apiURLArgument,
                "http://127.0.0.1:5003",
                AppStoreScreenshotConfigurationOverride.userArgument,
                "shots@example.test"
            ],
            environment: [:]
        )

        XCTAssertEqual(overridden.apiBaseURL.absoluteString, "http://127.0.0.1:5003")
        XCTAssertEqual(overridden.authMode, .localDevelopment)
        XCTAssertEqual(overridden.localDevUser, "shots@example.test")
        XCTAssertFalse(overridden.billing.isEnabled)
        XCTAssertEqual(original.apiBaseURL.absoluteString, "https://example.test")
        XCTAssertEqual(original.authMode, .microsoft)
    }

    func testScreenshotBackendOverrideCannotChangeOrdinaryOrNonLoopbackLaunches() {
        let original = configuration(localDevAuthEnabled: true)

        XCTAssertEqual(
            AppStoreScreenshotConfigurationOverride.applyingIfRequested(
                to: original,
                arguments: [
                    "KanbanTasker",
                    AppStoreScreenshotConfigurationOverride.apiURLArgument,
                    "http://127.0.0.1:5003"
                ],
                environment: [:]
            ),
            original
        )
        XCTAssertEqual(
            AppStoreScreenshotConfigurationOverride.applyingIfRequested(
                to: original,
                arguments: [
                    "KanbanTasker",
                    AppStoreScreenshotRoute.launchArgument,
                    "today",
                    AppStoreScreenshotConfigurationOverride.apiURLArgument,
                    "https://example.invalid"
                ],
                environment: [:]
            ),
            original
        )
    }

    func testScreenshotBackendOverrideCanEnableLocalAuthOnlyForExplicitDebugCapture() {
        let original = configuration(localDevAuthEnabled: false)
        let overridden = AppStoreScreenshotConfigurationOverride.applyingIfRequested(
            to: original,
            arguments: [
                "KanbanTasker",
                AppStoreScreenshotRoute.launchArgument,
                "calendar",
                AppStoreScreenshotConfigurationOverride.apiURLArgument,
                "http://localhost:5003"
            ],
            environment: [:]
        )

        XCTAssertTrue(overridden.localDevAuthEnabled)
        XCTAssertEqual(overridden.authMode, .localDevelopment)
        XCTAssertFalse(original.localDevAuthEnabled)
        XCTAssertEqual(original.authMode, .microsoft)
    }

    private func configuration(localDevAuthEnabled: Bool) -> AppConfiguration {
        AppConfiguration(
            apiBaseURL: URL(string: "https://example.test")!,
            authMode: .microsoft,
            localDevUser: "normal@example.test",
            microsoftClientId: "client",
            microsoftAuthorityURL: "https://login.example.test",
            microsoftRedirectURI: "example://auth",
            microsoftScopes: ["scope"],
            localDevAuthEnabled: localDevAuthEnabled,
            billing: BillingConfiguration(
                isEnabled: true,
                mode: .appleBackend,
                entitlementId: "workspace_access",
                subscriptionProductIds: [],
                creditProductIds: []
            )
        )
    }

    private func screenshotReadinessSnapshot(
        isAuthenticated: Bool = true,
        hasWorkspaceAccess: Bool = true,
        isWorkspaceLoading: Bool = false,
        hasDemoWorkspace: Bool = true,
        isDemoWorkspaceSelected: Bool = true,
        hasProductLaunchBoard: Bool = true,
        hasRepresentativeTask: Bool = true
    ) -> AppStoreScreenshotRouteReadinessPolicy.Snapshot {
        .init(
            isAuthenticated: isAuthenticated,
            hasWorkspaceAccess: hasWorkspaceAccess,
            isWorkspaceLoading: isWorkspaceLoading,
            hasDemoWorkspace: hasDemoWorkspace,
            isDemoWorkspaceSelected: isDemoWorkspaceSelected,
            hasProductLaunchBoard: hasProductLaunchBoard,
            hasRepresentativeTask: hasRepresentativeTask
        )
    }
}
#endif
