#if DEBUG
import Foundation
import SwiftUI

enum AppStoreScreenshotAppearance: String, CaseIterable, Sendable {
    case light
    case dark

    nonisolated static let launchArgument = "-AppStoreScreenshotAppearance"
    nonisolated static let launchEnvironmentKey = "KANBAN_APP_STORE_SCREENSHOT_APPEARANCE"

    nonisolated var colorScheme: ColorScheme {
        switch self {
        case .light: .light
        case .dark: .dark
        }
    }

    nonisolated static func resolve(
        arguments: [String] = ProcessInfo.processInfo.arguments,
        environment: [String: String] = ProcessInfo.processInfo.environment
    ) -> AppStoreScreenshotAppearance? {
        if let rawArgument = appearanceArgumentValue(in: arguments) {
            return appearance(from: rawArgument)
        }
        guard let rawEnvironmentValue = environment[launchEnvironmentKey] else {
            return nil
        }
        return appearance(from: rawEnvironmentValue)
    }

    nonisolated private static func appearanceArgumentValue(in arguments: [String]) -> String? {
        for (index, argument) in arguments.enumerated() {
            if argument == launchArgument || argument == "--app-store-screenshot-appearance" {
                guard arguments.indices.contains(index + 1) else { return "" }
                return arguments[index + 1]
            }

            for prefix in [
                "\(launchArgument)=",
                "--app-store-screenshot-appearance="
            ] where argument.hasPrefix(prefix) {
                return String(argument.dropFirst(prefix.count))
            }
        }
        return nil
    }

    nonisolated private static func appearance(from rawValue: String) -> AppStoreScreenshotAppearance? {
        AppStoreScreenshotAppearance(
            rawValue: rawValue.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        )
    }
}

enum AppStoreScreenshotRoute: String, CaseIterable, Sendable {
    case today
    case boards
    case productLaunch = "product-launch"
    case myPlate = "my-plate"
    case calendar
    case taskDetails = "task-details"
    case kora

    nonisolated static let launchArgument = "-AppStoreScreenshotRoute"
    nonisolated static let launchEnvironmentKey = "KANBAN_APP_STORE_SCREENSHOT_ROUTE"
    nonisolated static let productLaunchBoardName = "Product Launch"
    nonisolated static let representativeTaskTitle = "Capture App Store screenshots"

    nonisolated static func resolve(
        arguments: [String] = ProcessInfo.processInfo.arguments,
        environment: [String: String] = ProcessInfo.processInfo.environment
    ) -> AppStoreScreenshotRoute? {
        if let rawArgument = routeArgumentValue(in: arguments) {
            return route(from: rawArgument)
        }
        guard let rawEnvironmentValue = environment[launchEnvironmentKey] else {
            return nil
        }
        return route(from: rawEnvironmentValue)
    }

    nonisolated private static func routeArgumentValue(in arguments: [String]) -> String? {
        for (index, argument) in arguments.enumerated() {
            if argument == launchArgument || argument == "--app-store-screenshot-route" {
                guard arguments.indices.contains(index + 1) else { return "" }
                return arguments[index + 1]
            }

            for prefix in ["\(launchArgument)=", "--app-store-screenshot-route="] where argument.hasPrefix(prefix) {
                return String(argument.dropFirst(prefix.count))
            }
        }
        return nil
    }

    nonisolated private static func route(from rawValue: String) -> AppStoreScreenshotRoute? {
        let normalized = rawValue
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .lowercased()
            .replacingOccurrences(of: "_", with: "-")
            .replacingOccurrences(of: " ", with: "-")

        switch normalized {
        case "today": return .today
        case "boards": return .boards
        case "product-launch", "board", "board-detail": return .productLaunch
        case "my-plate", "plate": return .myPlate
        case "calendar": return .calendar
        case "task-details", "task", "task-detail": return .taskDetails
        case "kora", "ai", "ai-assistant": return .kora
        default: return nil
        }
    }
}

/// A small, deterministic preflight shared by still-image and preview capture
/// routes. Keeping readiness separate from route mutation prevents a capture
/// from partially navigating while authentication, workspace selection, or
/// the seeded demo records are still arriving.
struct AppStoreScreenshotRouteReadinessPolicy: Sendable {
    static let maximumAttempts = 150
    static let retryDelayMilliseconds = 100

    struct Snapshot: Equatable, Sendable {
        let isAuthenticated: Bool
        let hasWorkspaceAccess: Bool
        let isWorkspaceLoading: Bool
        let hasDemoWorkspace: Bool
        let isDemoWorkspaceSelected: Bool
        let hasProductLaunchBoard: Bool
        let hasRepresentativeTask: Bool
    }

    enum MissingRequirement: String, Equatable, Sendable {
        case authentication
        case workspaceAccess = "workspace access"
        case workspaceLoad = "workspace load"
        case demoWorkspace = "App Store Demo workspace"
        case demoWorkspaceSelection = "App Store Demo workspace selection"
        case productLaunchBoard = "Product Launch board"
        case representativeTask = "representative task"
    }

    nonisolated static func missingRequirement(
        for route: AppStoreScreenshotRoute,
        snapshot: Snapshot
    ) -> MissingRequirement? {
        guard snapshot.isAuthenticated else { return .authentication }
        guard snapshot.hasWorkspaceAccess else { return .workspaceAccess }
        guard !snapshot.isWorkspaceLoading else { return .workspaceLoad }
        guard snapshot.hasDemoWorkspace else { return .demoWorkspace }
        guard snapshot.isDemoWorkspaceSelected else { return .demoWorkspaceSelection }

        // Every route is captured from the same completed fixture. Requiring
        // both records prevents simple pages from being marked ready while the
        // seeder has only created the workspace shell.
        guard snapshot.hasProductLaunchBoard else { return .productLaunchBoard }
        guard snapshot.hasRepresentativeTask else { return .representativeTask }
        return nil
    }
}

/// Deterministic Kora state used only by the explicit, loopback screenshot
/// route. Product captures should never depend on a paid account, consume AI
/// credits, or vary with a live model response. The shipping Kora view still
/// renders this fixture, so the capture exercises the real transcript layout.
enum AppStoreScreenshotKoraFixture {
    nonisolated static let availableCredits = 480

    static var messages: [AiChatMessage] {
        [
            AiChatMessage(
                id: UUID(uuidString: "00000000-0000-0000-0000-000000000101")!,
                role: .user,
                content: "What is putting the launch at risk today?",
                createdAt: Date(timeIntervalSince1970: 1_785_692_400)
            ),
            AiChatMessage(
                id: UUID(uuidString: "00000000-0000-0000-0000-000000000102")!,
                role: .assistant,
                content: """
                Three items need attention:

                **Resolve launch email deliverability** is overdue, while **Finalize launch day checklist** and **Approve launch homepage** are both due today.

                Finish deliverability first, then close the checklist and homepage approval before moving on to tomorrow's App Store screenshots.
                """,
                createdAt: Date(timeIntervalSince1970: 1_785_692_401)
            )
        ]
    }

    static var billingOverview: BillingOverview {
        BillingOverview(
            plans: [],
            status: nil,
            entitlements: BackendBillingEntitlements(
                productCode: "kanban_tasker",
                accountId: "app-store-screenshot-fixture",
                planCode: "personal_monthly",
                subscriptionStatus: "active",
                features: [
                    "workspace_access": .bool(true),
                    "ai_assistant": .bool(true)
                ]
            ),
            usageSummary: nil,
            storageUsage: nil,
            aiCredits: BillingAiCredits(
                aiEnabled: true,
                monthlyIncludedAmount: 500,
                monthlyIncludedRemaining: availableCredits,
                purchasedRemaining: 0,
                bonusRemaining: 0,
                otherRemaining: 0,
                used: 0,
                reserved: 0,
                totalRemaining: availableCredits,
                refreshesAt: nil
            )
        )
    }
}

/// Enables a deterministic, real-UI walkthrough for recording an App Store
/// App Preview. The mode is Debug-only and deliberately separate from the
/// screenshot route so normal launches, tests, and Release builds never start
/// an automated presentation.
enum AppStorePreviewMode: String, CaseIterable, Sendable {
    case iPhone = "iphone"

    nonisolated static let launchArgument = "-AppStorePreviewMode"
    nonisolated static let launchEnvironmentKey = "KANBAN_APP_STORE_PREVIEW_MODE"

    nonisolated static func resolve(
        arguments: [String] = ProcessInfo.processInfo.arguments,
        environment: [String: String] = ProcessInfo.processInfo.environment
    ) -> AppStorePreviewMode? {
        if let rawArgument = argumentValue(in: arguments) {
            return mode(from: rawArgument)
        }
        guard let rawEnvironmentValue = environment[launchEnvironmentKey] else {
            return nil
        }
        return mode(from: rawEnvironmentValue)
    }

    nonisolated private static func argumentValue(in arguments: [String]) -> String? {
        for (index, argument) in arguments.enumerated() {
            if argument == launchArgument || argument == "--app-store-preview-mode" {
                guard arguments.indices.contains(index + 1) else { return "" }
                return arguments[index + 1]
            }

            for prefix in [
                "\(launchArgument)=",
                "--app-store-preview-mode="
            ] where argument.hasPrefix(prefix) {
                return String(argument.dropFirst(prefix.count))
            }
        }
        return nil
    }

    nonisolated private static func mode(from rawValue: String) -> AppStorePreviewMode? {
        let normalized = rawValue
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .lowercased()
            .replacingOccurrences(of: "_", with: "-")
            .replacingOccurrences(of: " ", with: "-")

        switch normalized {
        case "iphone", "ios", "phone": return .iPhone
        default: return nil
        }
    }
}

/// A narrowly scoped backend override for deterministic product captures.
///
/// The normal app and the isolated screenshot build share a bundle identifier,
/// so they also share `UserDefaults`. Product-shot automation must therefore
/// never persist its local API or authentication settings. This override is
/// accepted only in Debug, only alongside a valid screenshot route, and only
/// for a loopback API URL with bundled local-development authentication.
enum AppStoreScreenshotConfigurationOverride {
    nonisolated static let apiURLArgument = "-AppStoreScreenshotAPIURL"
    nonisolated static let apiURLEnvironmentKey = "KANBAN_APP_STORE_SCREENSHOT_API_URL"
    nonisolated static let userArgument = "-AppStoreScreenshotUser"
    nonisolated static let userEnvironmentKey = "KANBAN_APP_STORE_SCREENSHOT_USER"

    static func applyingIfRequested(
        to configuration: AppConfiguration,
        arguments: [String] = ProcessInfo.processInfo.arguments,
        environment: [String: String] = ProcessInfo.processInfo.environment
    ) -> AppConfiguration {
        guard AppStoreScreenshotRoute.resolve(arguments: arguments, environment: environment) != nil,
              let rawAPIURL = value(
                  for: apiURLArgument,
                  environmentKey: apiURLEnvironmentKey,
                  arguments: arguments,
                  environment: environment
              ),
              AppConfiguration.isLoopbackURL(rawAPIURL),
              let apiURL = URL(string: rawAPIURL)
        else {
            return configuration
        }

        var overridden = configuration
        overridden.apiBaseURL = apiURL
        overridden.localDevAuthEnabled = true
        overridden.authMode = .localDevelopment
        overridden.localDevUser = value(
            for: userArgument,
            environmentKey: userEnvironmentKey,
            arguments: arguments,
            environment: environment
        ) ?? "app-store-screenshots@kanbantasker.dev"
        overridden.billing = .disabled
        return overridden
    }

    nonisolated private static func value(
        for argumentName: String,
        environmentKey: String,
        arguments: [String],
        environment: [String: String]
    ) -> String? {
        for (index, argument) in arguments.enumerated() {
            if argument == argumentName {
                guard arguments.indices.contains(index + 1) else { return nil }
                return normalized(arguments[index + 1])
            }
            let prefix = "\(argumentName)="
            if argument.hasPrefix(prefix) {
                return normalized(String(argument.dropFirst(prefix.count)))
            }
        }
        return environment[environmentKey].flatMap(normalized)
    }

    nonisolated private static func normalized(_ value: String) -> String? {
        let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : trimmed
    }
}
#endif
