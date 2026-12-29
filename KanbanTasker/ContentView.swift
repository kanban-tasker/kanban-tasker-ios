//
//  ContentView.swift
//  KanbanTasker
//
//  Kanban Tasker
//

import SwiftUI
import GoogleSignIn
#if canImport(MSAL) && canImport(UIKit)
import MSAL
#endif

struct ContentView: View {
    @Environment(WorkspaceStore.self) private var store
    @Environment(BillingStore.self) private var billing
    @State private var subscriptionPresentation = SubscriptionPresentationCoordinator()
    var billingSessionIsReady = true

    var body: some View {
        Group {
            if !store.hasCompletedAuthRestore {
                SessionRestoreView(label: "Checking sign-in")
            } else if store.isSignedIn {
                if billingSessionIsReady {
                    AppShellView()
                } else {
                    SessionRestoreView(label: "Checking account")
                }
            } else {
                SignInView()
            }
        }
        .environment(subscriptionPresentation)
        .onOpenURL { url in
            handle(url)
        }
        .onChange(of: store.isSignedIn) { _, isSignedIn in
            if !isSignedIn {
                subscriptionPresentation.reset()
            }
        }
        .onChange(of: billing.commerceVisible) { _, visible in
            if !visible { subscriptionPresentation.reset() }
        }
        .onChange(of: store.configuration) {
            subscriptionPresentation.reset()
        }
    }

    private var hasCurrentHostedWorkspaceAccess: Bool {
        store.hostedWorkspaceAccessResolution(
            billingIsEnabled: billing.isEnabled,
            billingAccess: billing.workspaceAccess,
            billingIssue: billing.billingAvailabilityIssue,
            accountVerificationErrorMessage: billing.accountVerificationErrorMessage,
            billingRevision: billing.workspaceAccessRefreshRevision
        ).permitsWorkspaceOperations
    }

    private func handle(_ url: URL) {
        let options = store.configuration.signInOptions
        if options.allows(.google), GIDSignIn.sharedInstance.handle(url) {
            return
        }
        #if canImport(MSAL) && canImport(UIKit)
        if options.allows(.microsoft), MSALPublicClientApplication.handleMSALResponse(url, sourceApplication: nil) {
            return
        }
        #endif
        guard let deepLink = AppDeepLink(url: url) else { return }
        switch deepLink {
        case .billingPortalReturn:
            Task {
                await billing.refreshAfterBillingPortalReturn()
            }
        case .widgetToday:
            store.requestedAppPage = .today
        case let .widgetTask(taskId, workspaceId):
            Task {
                guard hasCurrentHostedWorkspaceAccess else {
                    store.requestedAppPage = .today
                    return
                }
                await store.openWidgetTask(taskId: taskId, workspaceId: workspaceId)
            }
        }
    }
}

private struct SessionRestoreView: View {
    var label: String

    var body: some View {
        ZStack {
            Color.black.ignoresSafeArea()
            ProgressView()
                .tint(.white)
                .accessibilityLabel(label)
        }
    }
}

enum AppDeepLink: Equatable {
    case billingPortalReturn
    case widgetToday
    case widgetTask(taskId: Int, workspaceId: Int?)

    init?(url: URL) {
        guard url.scheme?.caseInsensitiveCompare(WidgetLinkScheme.app) == .orderedSame else {
            return nil
        }
        let host = url.host?.lowercased()
        let path = url.path.lowercased()
        if !AppConfiguration.independent, host == "billing", path == "/portal/return" {
            self = .billingPortalReturn
            return
        }
        if host == "widget", path == "/today" {
            self = .widgetToday
            return
        }
        if host == "widget", path.hasPrefix("/task/") {
            let rawId = path.replacingOccurrences(of: "/task/", with: "")
            guard let taskId = Int(rawId) else { return nil }
            let components = URLComponents(url: url, resolvingAgainstBaseURL: false)
            let workspaceId = components?
                .queryItems?
                .first(where: { $0.name == "workspaceId" })?
                .value
                .flatMap(Int.init)
            self = .widgetTask(taskId: taskId, workspaceId: workspaceId)
            return
        }
        return nil
    }
}

#Preview {
    ContentView()
        .environment(WorkspaceStore())
        .environment(BillingStore())
        .environment(AnnouncementStore())
        .environment(WhatsNewStore())
        .environment(KoraPresentationCoordinator())
        .environment(WorkspaceAccessRefreshCoordinator())
}
