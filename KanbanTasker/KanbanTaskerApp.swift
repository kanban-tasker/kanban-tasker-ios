//
//  KanbanTaskerApp.swift
//  KanbanTasker
//
//  Kanban Tasker
//

import SwiftUI
import Observation
import OSLog
#if os(iOS)
import UIKit
#endif

@main
struct KanbanTaskerApp: App {
    #if os(iOS)
    @UIApplicationDelegateAdaptor(PushNotificationAppDelegate.self) private var appDelegate
    #endif
    @Environment(\.scenePhase) private var scenePhase
    @State private var store: WorkspaceStore
    @State private var billingStore = BillingStore()
    @State private var pushNotificationManager = PushNotificationManager()
    @State private var announcementStore = AnnouncementStore()
    @State private var whatsNew = WhatsNewStore()
    @State private var koraCoordinator = KoraPresentationCoordinator()
    @State private var billingSessionLifecycle = BillingSessionLifecycle()
    @State private var workspaceAccessRefreshCoordinator = WorkspaceAccessRefreshCoordinator()
    #if os(iOS)
    private let phoneWatchAgendaCoordinator: PhoneWatchAgendaCoordinator
    #endif
    #if DEBUG
    private let appStoreScreenshotAppearance = AppStoreScreenshotAppearance.resolve()
    #endif

    init() {
        #if os(iOS)
        let watchCoordinator = PhoneWatchAgendaCoordinator()
        let workspaceStore = WorkspaceStore(widgetSnapshotWriter: watchCoordinator)
        watchCoordinator.onRefreshRequested = { [weak workspaceStore] in
            await workspaceStore?.refreshWidgetAgendaSnapshot()
        }
        phoneWatchAgendaCoordinator = watchCoordinator
        _store = State(initialValue: workspaceStore)
        watchCoordinator.activate()
        #else
        _store = State(initialValue: WorkspaceStore())
        #endif
    }

    var body: some Scene {
        WindowGroup {
            #if DEBUG
            if ProcessInfo.processInfo.arguments.contains("-WhatsNewPreview") {
                WhatsNewPreviewSettingsView()
                    .environment(whatsNew)
            } else {
                appContent
            }
            #else
            appContent
            #endif
        }
        #if os(macOS)
        .commands { MacWorkspaceCommands() }
        #endif
    }

    private var appContent: some View {
        ContentView(billingSessionIsReady: billingSessionLifecycle.isReadyForAuthenticatedContent)
            #if DEBUG
            .preferredColorScheme(appStoreScreenshotAppearance?.colorScheme)
            #endif
            .environment(store)
            .environment(billingStore)
            .environment(pushNotificationManager)
            .environment(announcementStore)
            .environment(whatsNew)
            .environment(koraCoordinator)
            .environment(workspaceAccessRefreshCoordinator)
            .task {
                await billingSessionLifecycle.runBootstrap {
                    let billingConfigurationRevision = billingSessionLifecycle.configureInitially(
                        billingStore,
                        configuration: store.configuration,
                        api: store.api
                    )
                    applyWidgetAgendaAccessGate()
                    pushNotificationManager.configure(api: store.api)
                    store.willSignOut = {
                        [pushNotificationManager, koraCoordinator] in
                        await pushNotificationManager.unregisterCurrentDevice()
                        koraCoordinator.reset()
                    }
                    store.didDeleteAccount = {
                        [pushNotificationManager, koraCoordinator] in
                        pushNotificationManager.clearLocalState()
                        koraCoordinator.reset()
                    }
                    #if os(iOS)
                    PushNotificationAppDelegate.pushManager = pushNotificationManager
                    PushNotificationAppDelegate.routingSession = { [store] in
                        guard store.hasCompletedAuthRestore else { return .restoring }
                        return store.isSignedIn ? .signedIn(store.accountSessionGeneration) : .signedOut
                    }
                    PushNotificationAppDelegate.notificationTaskHandler = { [store, billingStore] link in
                        if billingStore.isPerformingStoreKitOperation {
                            PushNotificationAppDelegate.deferForStoreKit()
                            return .deferUntilAccessResolves
                        }
                        let resolution = store.hostedWorkspaceAccessResolution(
                            billingIsEnabled: billingStore.isEnabled,
                            billingAccess: billingStore.workspaceAccess,
                            billingIssue: billingStore.billingAvailabilityIssue,
                            accountVerificationErrorMessage: billingStore.accountVerificationErrorMessage,
                            billingRevision: billingStore.workspaceAccessRefreshRevision
                        )
                        switch resolution.notificationTaskRoutingDecision {
                        case .deliver:
                            store.applyHostedWorkspaceAccessResolutionToWidget(resolution)
                            let generation = store.accountSessionGeneration
                            Task { @MainActor in
                                guard store.isSignedIn, store.accountSessionGeneration == generation else { return }
                                await store.openNotificationTask(
                                    taskId: link.taskId,
                                    workspaceId: link.workspaceId
                                )
                            }
                            return .deliver
                        case .deferUntilAccessResolves:
                            return .deferUntilAccessResolves
                        case .discard:
                            store.applyHostedWorkspaceAccessResolutionToWidget(resolution)
                            store.requestedAppPage = .today
                            return .discard
                        }
                    }
                    #endif
                    await store.restoreAuthenticationSession()
                    #if os(iOS)
                    // Resolve a cold-launch tap before Billing or push setup can suspend.
                    PushNotificationAppDelegate.retryPendingNotificationDelivery()
                    #endif
                    await billingSessionLifecycle.synchronize(
                        billingStore,
                        isAuthenticated: store.isSignedIn,
                        configurationRevision: billingConfigurationRevision
                    )
                    if store.isSignedIn {
                        startAnnouncementPolling()
                        await refreshWidgetAgendaForCurrentAccess()
                    } else {
                        announcementStore.clear()
                        store.writeCachedWidgetAgendaSnapshot()
                    }
                    #if os(iOS)
                    if store.isSignedIn {
                        PushNotificationAppDelegate.retryPendingNotificationDelivery()
                    } else {
                        PushNotificationAppDelegate.clearPendingNotificationDelivery()
                    }
                    #endif
                }
            }
            .onChange(of: scenePhase == .active, initial: true) { _, active in
                announcementStore.sceneActivityChanged(isActive: active)
            }
            .onChange(of: scenePhase) { _, phase in
                #if os(iOS)
                if phase != .active {
                    PushNotificationAppDelegate.invalidateForegroundReadiness()
                }
                #endif
                if phase == .background {
                    writeCachedWidgetAgendaForCurrentAccess()
                }
            }
            .onChange(of: store.isSignedIn) { _, isSignedIn in
                if !isSignedIn {
                    announcementStore.clear()
                    whatsNew.cancelPresentation()
                }
                workspaceAccessRefreshCoordinator.reset()
                billingSessionLifecycle.noteAuthenticationState(isSignedIn)
                #if os(iOS)
                if !isSignedIn {
                    PushNotificationAppDelegate.clearPendingNotificationDelivery()
                }
                #endif
                Task {
                    await billingSessionLifecycle.synchronize(
                        billingStore,
                        isAuthenticated: store.isSignedIn
                    )
                    if store.isSignedIn {
                        pushNotificationManager.configure(api: store.api)
                        startAnnouncementPolling()
                        await refreshWidgetAgendaForCurrentAccess()
                    } else {
                        pushNotificationManager.clearLocalState()
                        announcementStore.clear()
                        koraCoordinator.reset()
                    }
                    #if os(iOS)
                    if store.isSignedIn {
                        PushNotificationAppDelegate.retryPendingNotificationDelivery()
                    }
                    #endif
                }
            }
            .onChange(of: hostedWorkspaceAccessResolution) { _, resolution in
                store.applyHostedWorkspaceAccessResolutionToWidget(resolution)
                #if os(iOS)
                PushNotificationAppDelegate.retryPendingNotificationDelivery()
                #endif
            }
            .onChange(of: store.selectedWorkspaceId) { oldValue, newValue in
                guard oldValue != newValue else { return }
                koraCoordinator.reset()
            }
            .onChange(of: store.configuration) { _, _ in
                #if os(iOS)
                PushNotificationAppDelegate.clearPendingNotificationDelivery()
                #endif
                workspaceAccessRefreshCoordinator.reset()
                koraCoordinator.reset()
                guard let transition = billingSessionLifecycle.beginReconfiguration(
                    billingStore,
                    configuration: store.configuration,
                    api: store.api
                ) else {
                    return
                }
                applyWidgetAgendaAccessGate()
                pushNotificationManager.configure(api: store.api)
                announcementStore.clear()

                Task {
                    if transition.wasAuthenticated {
                        await store.restoreAuthenticationSession()
                    }
                    await billingSessionLifecycle.synchronize(
                        billingStore,
                        isAuthenticated: store.isSignedIn,
                        configurationRevision: transition.configurationRevision
                    )
                    billingSessionLifecycle.finishReconfiguration(transition)

                    if store.isSignedIn {
                        startAnnouncementPolling()
                        await refreshWidgetAgendaForCurrentAccess()
                    } else {
                        pushNotificationManager.clearLocalState()
                        announcementStore.clear()
                    }
                }
            }
    }

    @MainActor
    private func startAnnouncementPolling() {
        guard store.hasCompletedAuthRestore, store.isSignedIn,
              billingSessionLifecycle.isReadyForAuthenticatedContent else { return }
        let account = store.accountSessionGeneration, user = store.authService.currentUser?.id
        let api = store.api, auth = store.authService
        announcementStore.configure(api: api, owner: store.workspaceSessionIdentity) { [weak store] in
            guard let store, store.hasCompletedAuthRestore, store.isSignedIn,
                  store.accountSessionGeneration == account, store.authService === auth,
                  auth.isAuthenticated, auth.currentUser?.id == user,
                  ObjectIdentifier(store.api as AnyObject) == ObjectIdentifier(api as AnyObject) else { return nil }
            // Unlinking a provider replaces credentials without signing the account out.
            return auth.sessionGeneration
        }
        announcementStore.startPolling()
    }

    @MainActor
    private var hostedWorkspaceAccessResolution: HostedWorkspaceAccessResolution {
        store.hostedWorkspaceAccessResolution(
            billingIsEnabled: billingStore.isEnabled,
            billingAccess: billingStore.workspaceAccess,
            billingIssue: billingStore.billingAvailabilityIssue,
            accountVerificationErrorMessage: billingStore.accountVerificationErrorMessage,
            billingRevision: billingStore.workspaceAccessRefreshRevision
        )
    }

    @MainActor
    private func refreshWidgetAgendaForCurrentAccess() async {
        let resolution = hostedWorkspaceAccessResolution
        store.applyHostedWorkspaceAccessResolutionToWidget(resolution)
        guard resolution.permitsWorkspaceOperations else { return }
        await store.refreshWidgetAgendaSnapshot()
    }

    @MainActor
    private func writeCachedWidgetAgendaForCurrentAccess() {
        let resolution = hostedWorkspaceAccessResolution
        store.applyHostedWorkspaceAccessResolutionToWidget(resolution)
        guard resolution.permitsWorkspaceOperations else { return }
        store.writeCachedWidgetAgendaSnapshot()
    }

    @MainActor
    private func applyWidgetAgendaAccessGate() {
        store.applyHostedWorkspaceAccessResolutionToWidget(
            hostedWorkspaceAccessResolution
        )
    }
}

@MainActor
@Observable
final class BillingSessionLifecycle {
    // Phase-only release diagnostics: no account identifiers, products, tokens,
    // payloads or backend errors. A missing completion identifies the pending
    // dependency if the intermittent account-checking stall recurs on hardware.
    private static let logger = Logger(
        subsystem: "com.johnsontech.kanbantasker", category: "BillingSessionLifecycle"
    )
    struct Reconfiguration: Equatable {
        let configurationRevision: UInt
        let wasAuthenticated: Bool
    }

    private struct Context: Equatable {
        let configurationRevision: UInt
        let authenticationRevision: UInt
        let isAuthenticated: Bool
    }

    private var bootstrapTask: Task<Void, Never>?
    private var hasCompletedBootstrap = false
    private var configuredApplication: AppConfiguration?
    private var configurationRevision: UInt = 0
    private var authenticationRevision: UInt = 0
    private var configuredSnapshotRevision: UInt?
    private var requestedContext: Context?
    private var latestAuthenticationState: Bool?
    private var sessionTask: Task<Void, Never>?
    // Owned, cancellable background recovery; never part of the shell readiness gate.
    private var recoveryTask: Task<Void, Never>?
    private var reconfiguration: Reconfiguration?
    private(set) var isReadyForAuthenticatedContent = false

    func runBootstrap(_ operation: @escaping @MainActor () async -> Void) async {
        if hasCompletedBootstrap {
            return
        }
        if let bootstrapTask {
            await bootstrapTask.value
            return
        }

        let task = Task { @MainActor in
            await operation()
        }
        bootstrapTask = task
        await task.value
        hasCompletedBootstrap = true
        bootstrapTask = nil
    }

    func noteAuthenticationState(_ isAuthenticated: Bool) {
        recoveryTask?.cancel()
        recoveryTask = nil
        authenticationRevision &+= 1
        latestAuthenticationState = isAuthenticated
        isReadyForAuthenticatedContent = false
    }

    func configureInitially(
        _ billing: BillingStore,
        configuration: AppConfiguration,
        api: any KanbanAPIProviding
    ) -> UInt {
        configure(billing, configuration: configuration, api: api)
    }

    func beginReconfiguration(
        _ billing: BillingStore,
        configuration: AppConfiguration,
        api: any KanbanAPIProviding
    ) -> Reconfiguration? {
        guard configuredApplication != configuration else {
            return nil
        }
        let wasAuthenticated = requestedContext?.isAuthenticated ?? false
        let revision = configure(billing, configuration: configuration, api: api)
        let transition = Reconfiguration(
            configurationRevision: revision,
            wasAuthenticated: wasAuthenticated
        )
        reconfiguration = transition
        return transition
    }

    func finishReconfiguration(_ transition: Reconfiguration) {
        guard reconfiguration == transition else {
            return
        }
        reconfiguration = nil
    }

    func synchronize(
        _ billing: BillingStore,
        isAuthenticated: Bool,
        configurationRevision requestedRevision: UInt? = nil
    ) async {
        let revision = requestedRevision ?? configurationRevision
        guard revision == configurationRevision else {
            return
        }
        latestAuthenticationState = isAuthenticated

        let context = Context(
            configurationRevision: revision,
            authenticationRevision: authenticationRevision,
            isAuthenticated: isAuthenticated
        )
        if requestedContext == context {
            await sessionTask?.value
            return
        }

        requestedContext = context
        recoveryTask?.cancel()
        recoveryTask = nil
        isReadyForAuthenticatedContent = false
        if configuredSnapshotRevision == revision {
            configuredSnapshotRevision = nil
        } else {
            billing.resetAccountBillingSnapshot()
        }

        let precedingTask = sessionTask
        let task = Task { @MainActor [weak self, weak billing] in
            let started = ContinuousClock.now
            Self.logger.info("Account synchronization queued.")
            defer {
                let elapsed = started.duration(to: .now)
                Self.logger.info("Account synchronization ended after \(String(describing: elapsed), privacy: .public).")
            }
            await precedingTask?.value
            Self.logger.info("Previous account synchronization completed.")
            guard let self,
                  let billing,
                  self.configurationRevision == revision
            else {
                return
            }

            if !isAuthenticated {
                // A logout boundary must always invalidate transaction
                // verification, even when another account signs in before this
                // queued lifecycle task gets its turn.
                _ = await billing.prepareSessionAuthenticated(false)
                return
            }

            guard self.requestedContext == context else {
                return
            }
            Self.logger.info("Transaction account boundary started.")
            let needsRecovery = await billing.prepareSessionAuthenticated(isAuthenticated)
            Self.logger.info("Transaction account boundary completed.")

            guard self.requestedContext == context,
                  self.configurationRevision == revision,
                  self.authenticationRevision == context.authenticationRevision
            else {
                return
            }
            Self.logger.info("Account startup access check started.")
            await billing.resolveStartupAccess()
            Self.logger.info("Account startup access check completed.")
            guard self.requestedContext == context,
                  self.configurationRevision == revision
            else {
                return
            }
            self.isReadyForAuthenticatedContent = true
            if self.latestAuthenticationState == isAuthenticated {
                self.latestAuthenticationState = nil
            }
            guard needsRecovery else { return }
            // Backend access is already resolved (or has safe recovery UI). Keep
            // pending purchase recovery alive without blocking navigation/bootstrap.
            self.recoveryTask = Task { @MainActor [weak self, weak billing] in
                guard !Task.isCancelled, let self, let billing,
                      self.requestedContext == context else { return }
                Self.logger.info("Background StoreKit session recovery started.")
                let needsRefresh = await billing.recoverSessionTransactions()
                Self.logger.info("Background StoreKit session recovery completed.")
                guard !Task.isCancelled, needsRefresh,
                      self.requestedContext == context,
                      self.configurationRevision == revision,
                      self.authenticationRevision == context.authenticationRevision else { return }
                await billing.refreshAccountBilling(forceRefresh: true)
            }
        }
        sessionTask = task
        await task.value
    }

    private func configure(
        _ billing: BillingStore,
        configuration: AppConfiguration,
        api: any KanbanAPIProviding
    ) -> UInt {
        configurationRevision &+= 1
        recoveryTask?.cancel()
        recoveryTask = nil
        configuredApplication = configuration
        requestedContext = nil
        isReadyForAuthenticatedContent = false
        configuredSnapshotRevision = configurationRevision
        billing.configure(configuration, api: api)
        return configurationRevision
    }
}
